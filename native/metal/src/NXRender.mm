// SPDX-License-Identifier: BSD-2-Clause
// NativeXe — NXRenderPipelineState / NXRenderCommandEncoder（M2：单 color attachment 3D）。

#import "NXMetal.h"

#include "nx_cmd.h"
#include "air_to_nir/air_to_nir_cabi.h"

#include <CommonCrypto/CommonDigest.h>
#include <algorithm>
#include <errno.h>
#include <fcntl.h>
#include <os/lock.h>
#include <math.h>
#include <new>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include <vector>

namespace {

NXBuffer *nx_render_buffer(NXDevice *device, id<MTLBuffer> buffer)
{
    return [buffer isKindOfClass:[NXBuffer class]] && buffer.device == device
        ? (NXBuffer *)buffer : nil;
}

NXBuffer *nx_render_bytes(NXDevice *device, const void *bytes, NSUInteger length)
{
    if (!bytes || !length || length > 4096)
        return nil;
    return (NXBuffer *)[device newBufferWithBytes:bytes length:length options:MTLResourceStorageModeShared];
}

void nx_add_render_bo(nx_bo **bos, size_t *count, nx_bo *bo)
{
    const size_t n = *count;
    if (n && bos[n - 1] == bo)
        return;
    if (std::find(bos, bos + n, bo) == bos + n)
        bos[(*count)++] = bo;
}

static NXBuffer *nx_zero_constant_buffer(NXDevice *device)
{
    static NXBuffer *s_zero = nil;
    static NXDevice *s_dev = nil;
    static os_unfair_lock s_lock = OS_UNFAIR_LOCK_INIT;
    os_unfair_lock_lock(&s_lock);
    if (!s_zero || s_dev != device) {
        s_zero = (NXBuffer *)[device newBufferWithLength:65536 options:MTLResourceStorageModeShared];
        if (s_zero && s_zero.contents)
            memset(s_zero.contents, 0, 65536);
        s_dev = device;
    }
    NXBuffer *ret = s_zero;
    os_unfair_lock_unlock(&s_lock);
    return ret;
}

bool nx_validate_render_constants(const nx_shader_bin &shader, const nx_mtl_buffer_binding *bindings,
                                  NSString *stage, NSString *vsName, NSString *fsName, NSError **err)
{
    (void)err;
    for (unsigned slot = 0; slot < NX_MAX_RENDER_BUFFERS; slot++) {
        const uint32_t required = shader.constant_min_size[slot];
        if (!required)
            continue;
        NXBuffer *buffer = bindings[slot].buffer;
        const NSUInteger offset = bindings[slot].offset;
        if (!buffer || (offset & 3u) || offset > buffer->_length ||
            required > buffer->_length - offset) {
            static uint32_t s_miss = 0;
            if (__atomic_fetch_add(&s_miss, 1, __ATOMIC_RELAXED) < 16) {
                uint32_t mask = 0;
                for (unsigned b = 0; b < NX_MAX_RENDER_BUFFERS && b < 32; b++)
                    if (bindings[b].buffer)
                        mask |= (1u << b);
                nx_oslog_msg("const-buf-missing: stage=%s slot=%u need=%u buf=%p off=%lu len=%lu bound=0x%x vs=%s fs=%s",
                             stage.UTF8String ?: "?", slot, required, (__bridge void *)buffer,
                             (unsigned long)offset, buffer ? (unsigned long)buffer->_length : 0ul,
                             mask, vsName.UTF8String ?: "?", fsName.UTF8String ?: "?");
            }
        }
    }
    return true;
}

void nx_bind_render_constants(NXDevice *device, const nx_shader_bin &shader,
                              const nx_mtl_buffer_binding *bindings,
                              nx_cmd_constant_buffer *constants, nx_bo **bos, size_t *count)
{
    for (unsigned slot = 0; slot < NX_MAX_RENDER_BUFFERS; slot++) {
        const uint32_t required = shader.constant_min_size[slot];
        if (!required)
            continue;
        NXBuffer *buffer = bindings[slot].buffer;
        NSUInteger offset = bindings[slot].offset;
        if (!buffer || (offset & 3u) || offset > buffer->_length ||
            required > buffer->_length - offset) {
            buffer = nx_zero_constant_buffer(device);
            offset = 0;
            if (!buffer)
                continue;
        }
        const uint32_t size = (uint32_t)std::min<NSUInteger>(buffer->_length - offset, NX_RENDER_CONSTANT_MAX_SIZE);
        constants[slot] = {nx_bo_gpu_addr(buffer->_bo) + offset, size,
                           shader.constant_bti[slot]};
        nx_add_render_bo(bos, count, buffer->_bo);
    }
}


} // namespace

@interface NXFunction (NXStageCacheBitCodeHash)
- (const void *)bitCodeHash;
@end

namespace {

struct NXStageCacheKey {
    uint8_t bc_hash[32];
    uint32_t func_index;
    uint8_t stage;
    uint8_t want_inline;
    uint8_t active_rt_mask;
    bool operator==(const NXStageCacheKey &o) const {
        return func_index == o.func_index && stage == o.stage &&
               want_inline == o.want_inline && active_rt_mask == o.active_rt_mask &&
               memcmp(bc_hash, o.bc_hash, sizeof(bc_hash)) == 0;
    }
};

struct NXStageCacheEntry {
    NXStageCacheKey key;
    nx_shader_bin bin;
    nx_air_varying_names varying_names;
    nx_cmd_sampler inline_samplers[NX_MAX_RENDER_SAMPLERS];
    uint64_t self_pixel_mask;
    uint64_t txf_only_mask;
    uint64_t last_use;
};

static os_unfair_lock g_nx_stage_cache_lock = OS_UNFAIR_LOCK_INIT;
static std::vector<NXStageCacheEntry> g_nx_stage_cache;
static uint64_t g_nx_stage_cache_clock = 0;
static uint64_t g_nx_stage_cache_hits = 0;
static uint64_t g_nx_stage_cache_disk_hits = 0;
static uint64_t g_nx_stage_cache_misses = 0;

/* L1.5 persistent stage cache (NXST-v1): skips AIR->NIR + nir_serialize + fork()
 * on cold process startup for unchanged (metallib, func, constants, stage, rt_mask). */
static constexpr uint32_t kNxStageDiskMagic = 0x5453584eu; /* "NXST" */
static constexpr uint32_t kNxStageDiskVersion = 1u;
static constexpr uint32_t kNxStageDiskMaxCode = 16u << 20;

struct NxStageDiskHeader {
    uint32_t magic;
    uint32_t version;
    uint8_t key[32];
    uint32_t bin_size;
    uint32_t sampler_struct_size;
    uint32_t code_size;
    uint32_t sampler_count;
    uint32_t varying_count;
    uint32_t reserved;
    uint64_t self_pixel_mask;
    uint64_t txf_only_mask;
};

struct NxStageDiskSampler {
    uint8_t slot;
    uint8_t pad[3];
    nx_cmd_sampler sampler;
};

struct NxStageDiskVarying {
    uint8_t idx;
    char name[128];
};

static bool nx_stage_disk_read_all(int fd, void *buf, size_t len)
{
    uint8_t *p = (uint8_t *)buf;
    while (len > 0) {
        ssize_t n = read(fd, p, len);
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) return false;
        p += n;
        len -= (size_t)n;
    }
    return true;
}

static bool nx_stage_disk_write_all(int fd, const void *buf, size_t len)
{
    const uint8_t *p = (const uint8_t *)buf;
    while (len > 0) {
        ssize_t n = write(fd, p, len);
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) return false;
        p += n;
        len -= (size_t)n;
    }
    return true;
}

static bool nx_stage_disk_dir(char *out, size_t outlen)
{
    char base[512];
    if (!nx_compile_cache_dir(base, sizeof(base)))
        return false;
    if (snprintf(out, outlen, "%s/stage", base) >= (int)outlen)
        return false;
    if (mkdir(out, 0700) != 0 && errno != EEXIST)
        return false;
    struct stat st{};
    if (lstat(out, &st) != 0 || !S_ISDIR(st.st_mode) || st.st_uid != geteuid())
        return false;
    return access(out, R_OK | W_OK | X_OK) == 0;
}

static bool nx_stage_disk_key_path(const nx_devinfo *devinfo, const NXStageCacheKey &ck,
                                   uint8_t out_key[32], char *out_path, size_t pathlen)
{
    if (!devinfo)
        return false;
    char dir[576];
    if (!nx_stage_disk_dir(dir, sizeof(dir)))
        return false;
    static const char kTag[] = "NXST-v1|mesa-26.2.5";
    const uint32_t meta[6] = {
        (uint32_t)sizeof(nx_shader_bin),
        (uint32_t)sizeof(nx_cmd_sampler),
        (uint32_t)sizeof(nx_air_varying_names),
        devinfo->pci_vendor,
        devinfo->pci_device,
        devinfo->graphics_ver,
    };
    const uint32_t kmeta[4] = { ck.func_index, ck.stage, ck.want_inline, ck.active_rt_mask };
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    CC_SHA256_Update(&ctx, kTag, (CC_LONG)sizeof(kTag));
    CC_SHA256_Update(&ctx, meta, (CC_LONG)sizeof(meta));
    CC_SHA256_Update(&ctx, ck.bc_hash, (CC_LONG)sizeof(ck.bc_hash));
    CC_SHA256_Update(&ctx, kmeta, (CC_LONG)sizeof(kmeta));
    CC_SHA256_Final(out_key, &ctx);

    static const char kHex[] = "0123456789abcdef";
    char hex[65];
    for (int i = 0; i < 32; i++) {
        hex[i * 2] = kHex[out_key[i] >> 4];
        hex[i * 2 + 1] = kHex[out_key[i] & 0x0f];
    }
    hex[64] = '\0';
    return snprintf(out_path, pathlen, "%s/%s.nxs", dir, hex) < (int)pathlen;
}

static bool nx_stage_disk_load(const char *path, const uint8_t key[32],
                               nx_shader_bin *out_bin,
                               nx_cmd_sampler *inlineSamplers,
                               nx_air_varying_names *varyingNames,
                               uint64_t *out_self_pixel_mask,
                               uint64_t *out_txf_only_mask)
{
    const int fd = open(path, O_RDONLY | O_NOFOLLOW);
    if (fd < 0)
        return false;
    struct stat st{};
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_uid != geteuid()) {
        close(fd);
        return false;
    }
    NxStageDiskHeader hdr{};
    if (!nx_stage_disk_read_all(fd, &hdr, sizeof(hdr)) ||
        hdr.magic != kNxStageDiskMagic ||
        hdr.version != kNxStageDiskVersion ||
        hdr.bin_size != sizeof(nx_shader_bin) ||
        hdr.sampler_struct_size != sizeof(nx_cmd_sampler) ||
        hdr.code_size == 0 || (hdr.code_size & 3u) ||
        hdr.code_size > kNxStageDiskMaxCode ||
        hdr.sampler_count > NX_AIR_MAX_INLINE_SAMPLERS ||
        hdr.varying_count > 32u ||
        memcmp(hdr.key, key, 32) != 0) {
        close(fd);
        return false;
    }
    const off_t expectSize = (off_t)(sizeof(hdr) + sizeof(nx_shader_bin) + hdr.code_size +
                                     (size_t)hdr.sampler_count * sizeof(NxStageDiskSampler) +
                                     (size_t)hdr.varying_count * sizeof(NxStageDiskVarying));
    if (st.st_size != expectSize) {
        close(fd);
        return false;
    }
    nx_shader_bin bin{};
    if (!nx_stage_disk_read_all(fd, &bin, sizeof(bin))) {
        close(fd);
        return false;
    }
    uint8_t *code = (uint8_t *)malloc(hdr.code_size);
    if (!code || !nx_stage_disk_read_all(fd, code, hdr.code_size)) {
        free(code);
        close(fd);
        return false;
    }
    if (inlineSamplers)
        memset(inlineSamplers, 0, sizeof(nx_cmd_sampler) * NX_MAX_RENDER_SAMPLERS);
    for (uint32_t i = 0; i < hdr.sampler_count; i++) {
        NxStageDiskSampler ds{};
        if (!nx_stage_disk_read_all(fd, &ds, sizeof(ds)) || ds.slot >= NX_MAX_RENDER_SAMPLERS) {
            free(code);
            close(fd);
            return false;
        }
        if (inlineSamplers)
            inlineSamplers[ds.slot] = ds.sampler;
    }
    if (varyingNames)
        memset(varyingNames, 0, sizeof(*varyingNames));
    for (uint32_t i = 0; i < hdr.varying_count; i++) {
        NxStageDiskVarying dv{};
        if (!nx_stage_disk_read_all(fd, &dv, sizeof(dv)) || dv.idx >= 32u) {
            free(code);
            close(fd);
            return false;
        }
        if (varyingNames) {
            memcpy(varyingNames->names[dv.idx], dv.name, sizeof(dv.name));
            varyingNames->names[dv.idx][sizeof(varyingNames->names[dv.idx]) - 1] = '\0';
        }
    }
    close(fd);
    bin.code = code;
    bin.size = hdr.code_size;
    *out_bin = bin;
    if (out_self_pixel_mask) *out_self_pixel_mask = hdr.self_pixel_mask;
    if (out_txf_only_mask) *out_txf_only_mask = hdr.txf_only_mask;
    return true;
}

static void nx_stage_disk_store(const char *path, const uint8_t key[32],
                                const nx_shader_bin &bin,
                                const nx_cmd_sampler *inlineSamplers,
                                const nx_air_varying_names *varyingNames,
                                uint64_t self_pixel_mask,
                                uint64_t txf_only_mask)
{
    if (!bin.code || !bin.size || (bin.size & 3u) || bin.size > kNxStageDiskMaxCode)
        return;
    NxStageDiskSampler samplers[NX_AIR_MAX_INLINE_SAMPLERS];
    uint32_t nSamplers = 0;
    if (inlineSamplers) {
        for (unsigned i = 0; i < NX_AIR_MAX_INLINE_SAMPLERS; i++) {
            const unsigned slot = bin.inline_sampler_slots[i];
            if (slot < NX_MAX_RENDER_SAMPLERS) {
                samplers[nSamplers].slot = (uint8_t)slot;
                memset(samplers[nSamplers].pad, 0, sizeof(samplers[nSamplers].pad));
                samplers[nSamplers].sampler = inlineSamplers[slot];
                nSamplers++;
            }
        }
    }
    NxStageDiskVarying varyings[32];
    uint32_t nVaryings = 0;
    if (varyingNames) {
        for (uint32_t i = 0; i < 32u; i++) {
            if (varyingNames->names[i][0]) {
                varyings[nVaryings].idx = (uint8_t)i;
                memcpy(varyings[nVaryings].name, varyingNames->names[i], 128u);
                varyings[nVaryings].name[127] = '\0';
                nVaryings++;
            }
        }
    }
    char tmp[704];
    if (snprintf(tmp, sizeof(tmp), "%s.tmp.%d.%llu", path, (int)getpid(),
                 (unsigned long long)(uintptr_t)pthread_self()) >= (int)sizeof(tmp))
        return;
    const int fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
    if (fd < 0)
        return;
    NxStageDiskHeader hdr{};
    hdr.magic = kNxStageDiskMagic;
    hdr.version = kNxStageDiskVersion;
    memcpy(hdr.key, key, 32);
    hdr.bin_size = (uint32_t)sizeof(nx_shader_bin);
    hdr.sampler_struct_size = (uint32_t)sizeof(nx_cmd_sampler);
    hdr.code_size = (uint32_t)bin.size;
    hdr.sampler_count = nSamplers;
    hdr.varying_count = nVaryings;
    hdr.self_pixel_mask = self_pixel_mask;
    hdr.txf_only_mask = txf_only_mask;
    nx_shader_bin stored = bin;
    stored.code = NULL;
    const bool ok = nx_stage_disk_write_all(fd, &hdr, sizeof(hdr)) &&
                    nx_stage_disk_write_all(fd, &stored, sizeof(stored)) &&
                    nx_stage_disk_write_all(fd, bin.code, bin.size) &&
                    (!nSamplers || nx_stage_disk_write_all(fd, samplers, (size_t)nSamplers * sizeof(samplers[0]))) &&
                    (!nVaryings || nx_stage_disk_write_all(fd, varyings, (size_t)nVaryings * sizeof(varyings[0])));
    close(fd);
    if (ok)
        (void)rename(tmp, path);
    else
        (void)unlink(tmp);
}

static bool nx_stage_cache_lookup(const NXStageCacheKey &key,
                                  nx_shader_bin *out_bin,
                                  nx_cmd_sampler *inlineSamplers,
                                  nx_air_varying_names *varyingNames,
                                  uint64_t *out_self_pixel_mask,
                                  uint64_t *out_txf_only_mask)
{
    bool found = false;
    uint64_t hits = 0, misses = 0;
    size_t sz = 0;
    os_unfair_lock_lock(&g_nx_stage_cache_lock);
    for (auto &e : g_nx_stage_cache) {
        if (e.key == key) {
            uint8_t *copy = (uint8_t *)malloc(e.bin.size);
            if (copy) {
                memcpy(copy, e.bin.code, e.bin.size);
                *out_bin = e.bin;
                out_bin->code = copy;
                if (inlineSamplers) {
                    for (unsigned i = 0; i < NX_AIR_MAX_INLINE_SAMPLERS; i++) {
                        const unsigned slot = e.bin.inline_sampler_slots[i];
                        if (slot < NX_MAX_RENDER_SAMPLERS)
                            inlineSamplers[slot] = e.inline_samplers[slot];
                    }
                }
                if (varyingNames)
                    *varyingNames = e.varying_names;
                if (out_self_pixel_mask)
                    *out_self_pixel_mask = e.self_pixel_mask;
                if (out_txf_only_mask)
                    *out_txf_only_mask = e.txf_only_mask;
                e.last_use = ++g_nx_stage_cache_clock;
                found = true;
            }
            break;
        }
    }
    if (found)
        g_nx_stage_cache_hits++;
    else
        g_nx_stage_cache_misses++;
    hits = g_nx_stage_cache_hits;
    misses = g_nx_stage_cache_misses;
    sz = g_nx_stage_cache.size();
    os_unfair_lock_unlock(&g_nx_stage_cache_lock);
    const uint64_t tot = hits + misses;
    if (tot && (tot % 50 == 0)) {
        uint64_t dhits = __atomic_load_n(&g_nx_stage_cache_disk_hits, __ATOMIC_RELAXED);
        nx_oslog_msg("stage-cache-stat: hits=%llu misses=%llu (%.1f%%) entries=%zu disk=%llu",
                     (unsigned long long)hits, (unsigned long long)misses,
                     100.0 * (double)hits / (double)tot, sz,
                     (unsigned long long)dhits);
    }
    return found;
}

static void nx_stage_cache_insert(const NXStageCacheKey &key,
                                  const nx_shader_bin &bin,
                                  const nx_cmd_sampler *inlineSamplers,
                                  const nx_air_varying_names *varyingNames,
                                  uint64_t self_pixel_mask,
                                  uint64_t txf_only_mask)
{
    if (!bin.code || !bin.size)
        return;
    uint8_t *copy = (uint8_t *)malloc(bin.size);
    if (!copy)
        return;
    memcpy(copy, bin.code, bin.size);
    NXStageCacheEntry entry = {};
    entry.key = key;
    entry.bin = bin;
    entry.bin.code = copy;
    if (varyingNames)
        entry.varying_names = *varyingNames;
    if (inlineSamplers) {
        for (unsigned i = 0; i < NX_AIR_MAX_INLINE_SAMPLERS; i++) {
            const unsigned slot = bin.inline_sampler_slots[i];
            if (slot < NX_MAX_RENDER_SAMPLERS)
                entry.inline_samplers[slot] = inlineSamplers[slot];
        }
    }
    entry.self_pixel_mask = self_pixel_mask;
    entry.txf_only_mask = txf_only_mask;

    os_unfair_lock_lock(&g_nx_stage_cache_lock);
    entry.last_use = ++g_nx_stage_cache_clock;
    for (auto &e : g_nx_stage_cache) {
        if (e.key == key) {
            e.last_use = entry.last_use;
            os_unfair_lock_unlock(&g_nx_stage_cache_lock);
            free(copy);
            return;
        }
    }
    constexpr size_t kMaxEntries = 512;
    if (g_nx_stage_cache.size() >= kMaxEntries) {
        size_t victim = 0;
        for (size_t i = 1; i < g_nx_stage_cache.size(); i++) {
            if (g_nx_stage_cache[i].last_use < g_nx_stage_cache[victim].last_use)
                victim = i;
        }
        nx_shader_bin_destroy(&g_nx_stage_cache[victim].bin);
        g_nx_stage_cache[victim] = entry;
    } else {
        g_nx_stage_cache.push_back(entry);
    }
    os_unfair_lock_unlock(&g_nx_stage_cache_lock);
}

int nx_pipeline_compile_stage(NXDevice *dev, NXFunction *fn, nx_air_stage stage,
                              nx_shader_bin *out_bin, nx_bo **out_bo,
                              nx_cmd_sampler *inlineSamplers,
                              nx_air_varying_names *varyingNames,
                              NSError **err, NSArray *linked = nil,
                              uint64_t *out_self_pixel_mask = nullptr,
                              uint64_t *out_txf_only_mask = nullptr,
                              uint8_t activeRtMask = 0)
{
    if (!fn || !fn->_library || !fn->_library->_module) {
        nx_fail(err, @"NativeXe: render pipeline function has no library");
        return -EINVAL;
    }
    char e[512] = {};
    const bool cacheable = (!linked || linked.count == 0);
    NXStageCacheKey cacheKey = {};
    uint8_t diskKey[32] = {};
    char diskPath[704] = {};
    bool haveDiskKey = false;
    if (cacheable) {
        const void *h = [fn bitCodeHash];
        if (h)
            memcpy(cacheKey.bc_hash, h, sizeof(cacheKey.bc_hash));
        cacheKey.func_index = (uint32_t)fn->_index;
        cacheKey.stage = (uint8_t)stage;
        cacheKey.want_inline = inlineSamplers ? 1u : 0u;
        cacheKey.active_rt_mask = (stage == NX_AIR_STAGE_FRAGMENT) ? activeRtMask : 0u;
        nx_shader_bin cachedBin = {};
        if (nx_stage_cache_lookup(cacheKey, &cachedBin, inlineSamplers, varyingNames,
                                  out_self_pixel_mask, out_txf_only_mask)) {
            nx_bo *bo = nx_bo_alloc(dev->_dev, cachedBin.size, e, sizeof(e));
            if (!bo) {
                nx_shader_bin_destroy(&cachedBin);
                nx_fail(err, [NSString stringWithFormat:@"NativeXe: code BO alloc: %s", e]);
                return -ENOMEM;
            }
            void *p = nx_bo_map(bo);
            if (!p) {
                nx_bo_free(dev->_dev, bo);
                nx_shader_bin_destroy(&cachedBin);
                nx_fail(err, @"NativeXe: code BO map failed");
                return -EIO;
            }
            memcpy(p, cachedBin.code, cachedBin.size);
            __sync_synchronize();
            *out_bin = cachedBin;
            *out_bo = bo;
            return 0;
        }
        haveDiskKey = nx_stage_disk_key_path(&dev->_devinfo, cacheKey, diskKey, diskPath, sizeof(diskPath));
        uint64_t dSelfMask = 0, dTxfMask = 0;
        if (haveDiskKey && nx_stage_disk_load(diskPath, diskKey, &cachedBin,
                                              inlineSamplers, varyingNames,
                                              &dSelfMask, &dTxfMask)) {
            __atomic_fetch_add(&g_nx_stage_cache_disk_hits, 1, __ATOMIC_RELAXED);
            nx_stage_cache_insert(cacheKey, cachedBin, inlineSamplers, varyingNames,
                                  dSelfMask, dTxfMask);
            if (out_self_pixel_mask) *out_self_pixel_mask = dSelfMask;
            if (out_txf_only_mask) *out_txf_only_mask = dTxfMask;
            nx_bo *bo = nx_bo_alloc(dev->_dev, cachedBin.size, e, sizeof(e));
            if (!bo) {
                nx_shader_bin_destroy(&cachedBin);
                nx_fail(err, [NSString stringWithFormat:@"NativeXe: code BO alloc: %s", e]);
                return -ENOMEM;
            }
            void *p = nx_bo_map(bo);
            if (!p) {
                nx_bo_free(dev->_dev, bo);
                nx_shader_bin_destroy(&cachedBin);
                nx_fail(err, @"NativeXe: code BO map failed");
                return -EIO;
            }
            memcpy(p, cachedBin.code, cachedBin.size);
            __sync_synchronize();
            *out_bin = cachedBin;
            *out_bo = bo;
            return 0;
        }
    }
    const struct nir_shader_compiler_options *opts = nx_compile_nir_options(stage);
    if (!opts) {
        nx_fail(err, @"NativeXe: nx_compile_nir_options failed");
        return -ENODEV;
    }
    nx_air_options aopts = {};
    NmAirInlineSamplerInfo inlineInfo[NX_AIR_MAX_INLINE_SAMPLERS] = {};
    aopts.inline_samplers = inlineSamplers ? inlineInfo : nullptr;
    aopts.varying_names = varyingNames;
    if (fn->_funcConstantCount && fn->_funcConstants) {
        aopts.func_constants = (const nx_air_func_constant *)fn->_funcConstants.bytes;
        aopts.func_constant_count = fn->_funcConstantCount;
    }
    std::vector<nx_air_linked_fn> linkedFns;
    for (id l in linked) {
        if (![l isKindOfClass:[NXFunction class]])
            continue;
        NXFunction *lf = (NXFunction *)l;
        if (!lf->_library || !lf->_library->_module || !lf->_name)
            continue;
        nx_air_linked_fn e{};
        NSString *sym = lf->_specializedName.length ? lf->_specializedName : lf->_name;
        e.symbol = sym.UTF8String;
        e.module = lf->_library->_module;
        e.index = lf->_index;
        if (lf->_funcConstantCount && lf->_funcConstants) {
            e.func_constants = (const nx_air_func_constant *)lf->_funcConstants.bytes;
            e.func_constant_count = lf->_funcConstantCount;
        }
        linkedFns.push_back(e);
    }
    if (!linkedFns.empty()) {
        aopts.linked = linkedFns.data();
        aopts.linked_count = (uint32_t)linkedFns.size();
    }
    struct nir_shader *nir = nx_air_to_nir_ex(fn->_library->_module, fn->_index,
                                              opts, &aopts, e, sizeof(e));
    if (!nir) {
        nx_oslog_msg("compile '%s' stage=%d AIR->NIR failed: %s",
                     fn->_name.UTF8String ?: "?", (int)stage, e);
        nx_fail(err, [NSString stringWithFormat:@"NativeXe: AIR->NIR: %s", e]);
        return -EINVAL;
    }

    if (stage == NX_AIR_STAGE_FRAGMENT && activeRtMask)
        nx_nir_prune_fs_outputs(nir, activeRtMask);

    nx_shader_bin bin = {};
    nx_devinfo devinfo = dev->_devinfo;
    const uint64_t t_c0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    int ret = nx_compile(stage, &devinfo, nir, &bin, e, sizeof(e));
    const uint64_t c_ms = (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t_c0) / 1000000ull;
    if (c_ms >= 200ull) {
        nx_oslog_msg("slow-compile: '%s' spec=%s stage=%d ret=%d took=%llums sz=%zu",
                     fn->_name.UTF8String ?: "?",
                     fn->_specializedName.UTF8String ?: "-",
                     (int)stage, ret, (unsigned long long)c_ms, bin.size);
    }
    uint64_t selfPixelMask = 0, txfOnlyMask = 0;
    if (stage == NX_AIR_STAGE_FRAGMENT && ret == 0)
        nx_nir_analyze_fs_tex(nir, &selfPixelMask, &txfOnlyMask);
    if (out_self_pixel_mask)
        *out_self_pixel_mask = selfPixelMask;
    if (out_txf_only_mask)
        *out_txf_only_mask = txfOnlyMask;
    nx_nir_destroy(nir);
    if (ret != 0) {
        nx_oslog_msg("compile '%s' stage=%d NIR->Xe failed: %s",
                     fn->_name.UTF8String ?: "?", (int)stage, e);
        nx_fail(err, [NSString stringWithFormat:@"NativeXe: NIR->Xe: %s", e]);
        return ret;
    }

    if (inlineSamplers) {
        for (unsigned i = 0; i < NX_AIR_MAX_INLINE_SAMPLERS; i++) {
            const unsigned slot = bin.inline_sampler_slots[i];
            if (slot == 0xff)
                continue;
            if (!nx_inline_sampler(inlineInfo[i], &inlineSamplers[slot])) {
                nx_shader_bin_destroy(&bin);
                nx_fail(err, [NSString stringWithFormat:
                    @"NativeXe: unsupported inline sampler %u (raw 0x%llx)", i,
                    (unsigned long long)inlineInfo[i].raw_state[0]]);
                return -ENOTSUP;
            }
        }
    }

    if (cacheable) {
        nx_stage_cache_insert(cacheKey, bin, inlineSamplers, varyingNames,
                              selfPixelMask, txfOnlyMask);
        if (haveDiskKey)
            nx_stage_disk_store(diskPath, diskKey, bin, inlineSamplers, varyingNames,
                                selfPixelMask, txfOnlyMask);
    }

    nx_bo *bo = nx_bo_alloc(dev->_dev, bin.size, e, sizeof(e));
    if (!bo) {
        nx_shader_bin_destroy(&bin);
        nx_fail(err, [NSString stringWithFormat:@"NativeXe: code BO alloc: %s", e]);
        return -ENOMEM;
    }
    void *p = nx_bo_map(bo);
    if (!p) {
        nx_bo_free(dev->_dev, bo);
        nx_shader_bin_destroy(&bin);
        nx_fail(err, @"NativeXe: code BO map failed");
        return -EIO;
    }
    memcpy(p, bin.code, bin.size);
    __sync_synchronize();

    *out_bin = bin;
    *out_bo = bo;
    return 0;
}

uint32_t nx_render_cmd_format(MTLPixelFormat fmt)
{
    return nx_mtl_cmd_format(fmt);
}

uint32_t nx_render_depth_sampled_format(MTLPixelFormat fmt)
{
    switch (fmt) {
    case MTLPixelFormatDepth32Float:
    case MTLPixelFormatDepth32Float_Stencil8:
        return NX_CMD_TEX_R32F;
    case MTLPixelFormatDepth16Unorm:
        return NX_CMD_FMT_R16_UNORM;
    case MTLPixelFormatDepth24Unorm_Stencil8:
        return NX_CMD_FMT_R24_UNORM_X8;
    default:
        return 0;
    }
}

uint32_t nx_render_ds_format(MTLPixelFormat depthFmt, MTLPixelFormat stencilFmt)
{
    if (depthFmt == MTLPixelFormatDepth32Float_Stencil8)
        return stencilFmt == MTLPixelFormatDepth32Float_Stencil8 ? NX_CMD_DS_DEPTH32_FLOAT_STENCIL8 : 0;
    if (depthFmt == MTLPixelFormatDepth24Unorm_Stencil8)
        return stencilFmt == MTLPixelFormatDepth24Unorm_Stencil8 ? NX_CMD_DS_DEPTH24_UNORM_STENCIL8 : 0;
    if (depthFmt == MTLPixelFormatDepth32Float)
        return stencilFmt == MTLPixelFormatInvalid ? NX_CMD_DS_DEPTH32_FLOAT
             : stencilFmt == MTLPixelFormatStencil8 ? NX_CMD_DS_DEPTH32_FLOAT_STENCIL8 : 0;
    if (depthFmt == MTLPixelFormatDepth16Unorm)
        return stencilFmt == MTLPixelFormatInvalid ? NX_CMD_DS_DEPTH16_UNORM
             : stencilFmt == MTLPixelFormatStencil8 ? NX_CMD_DS_DEPTH16_UNORM_STENCIL8 : 0;
    if (depthFmt == MTLPixelFormatInvalid && stencilFmt == MTLPixelFormatStencil8)
        return NX_CMD_DS_STENCIL8;
    return 0;
}

} // namespace

bool nx_inline_sampler(const NmAirInlineSamplerInfo &in, nx_cmd_sampler *out)
{
    constexpr uint8_t address[] = {
        NX_ADDR_CLAMP_TO_BORDER, NX_ADDR_CLAMP_TO_EDGE, NX_ADDR_REPEAT, NX_ADDR_MIRROR_REPEAT,
    };
    /* air_to_nir_cabi.h: 8=none, 0=never, 1=less, 2=leq, 3=gt, 4=geq, 5=eq, 6=neq, 7=always */
    constexpr uint8_t kInlineCmpToMtl[9] = {
        NX_CMP_NEVER,    /* 0: never */
        NX_CMP_LESS,     /* 1: less */
        NX_CMP_LEQUAL,   /* 2: less_equal */
        NX_CMP_GREATER,  /* 3: greater */
        NX_CMP_GEQUAL,   /* 4: greater_equal */
        NX_CMP_EQUAL,    /* 5: equal */
        NX_CMP_NOTEQUAL, /* 6: not_equal */
        NX_CMP_ALWAYS,   /* 7: always */
        NX_CMP_NEVER,    /* 8: none */
    };
    if (in.address_s >= std::size(address) || in.address_t >= std::size(address) ||
        in.address_r >= std::size(address) || in.min_filter > 1 || in.mag_filter > 1 ||
        in.mip_filter > 2 || in.max_anisotropy < 1 || in.max_anisotropy > 16 ||
        in.border_color > NX_BORDER_OPAQUE_WHITE || in.compare_func > 8 ||
        isnan(in.lod_min) || isnan(in.lod_max))
        return false;
    out->present = 1;
    out->normalized = !in.unnormalized_coords;
    out->min_linear = in.min_filter;
    out->mag_linear = in.mag_filter;
    out->mip_filter = in.mip_filter;
    out->address_u = address[in.address_s];
    out->address_v = address[in.address_t];
    out->address_w = address[in.address_r];
    out->border_color = in.border_color;
    out->max_anisotropy = in.max_anisotropy;
    out->compare_func = kInlineCmpToMtl[in.compare_func];
    out->lod_min = std::clamp(in.lod_min, 0.0f, 14.0f);
    out->lod_max = std::clamp(in.lod_max, out->lod_min, 14.0f);
    return true;
}

nx_cmd_sampler nx_cmd_sampler_from_mtl(NXSamplerState *s)
{
    nx_cmd_sampler c{};
    c.present = 1;
    if (!s) {
        c.normalized = 1;
        c.address_u = NX_ADDR_CLAMP_TO_EDGE;
        c.address_v = NX_ADDR_CLAMP_TO_EDGE;
        c.address_w = NX_ADDR_CLAMP_TO_EDGE;
        c.max_anisotropy = 1;
        c.lod_max = 14.0f;
        return c;
    }
    c.normalized = s->_normalized ? 1 : 0;
    c.min_linear = s->_minLinear ? 1 : 0;
    c.mag_linear = s->_magLinear ? 1 : 0;
    c.mip_filter = s->_mipFilter;
    c.address_u = s->_address[0];
    c.address_v = s->_address[1];
    c.address_w = s->_address[2];
    c.border_color = s->_borderColor;
    c.max_anisotropy = s->_maxAnisotropy;
    c.compare_func = s->_compareFunction;
    c.lod_min = s->_lodMin;
    c.lod_max = s->_lodMax;
    c.lod_bias = s->_lodBias;
    return c;
}

@implementation NXSamplerState
- (id<MTLDevice>)device { return _device; }
- (NSString *)label { return _label; }
@end

@implementation NXRenderPipelineState

+ (BOOL)resolveInstanceMethod:(SEL)sel
{
    if (nx_install_protocol_stub(self, @protocol(MTLRenderPipelineState), sel))
        return YES;
    if (nx_install_catchall_stub(self, sel))
        return YES;
    return [super resolveInstanceMethod:sel];
}

- (int)nx_compileWithError:(NSError **)err
{
    if (_compiled)
        return 0;
    if (!_vertexFunction || !_fragmentFunction || !_device || !_device->_dev) {
        nx_fail(err, @"NativeXe: render pipeline has no functions/device");
        return -EINVAL;
    }

    nx_air_varying_names vsNames = {};
    nx_air_varying_names fsNames = {};
    int ret = nx_pipeline_compile_stage(_device, _vertexFunction, NX_AIR_STAGE_VERTEX,
                                        &_vs_bin, &_vs_bo, nullptr, &vsNames, err, _vertexLinked);
    if (ret != 0)
        return ret;
    uint8_t activeRtMask = 0x1u;
    if (_pixelFormat1 != MTLPixelFormatInvalid)
        activeRtMask |= (1u << 1);
    for (NSUInteger ci = 2; ci < NX_MAX_COLOR_TARGETS; ci++) {
        if (_pixelFormatExtra[ci] != MTLPixelFormatInvalid)
            activeRtMask |= (uint8_t)(1u << ci);
    }
    ret = nx_pipeline_compile_stage(_device, _fragmentFunction, NX_AIR_STAGE_FRAGMENT,
                                    &_fs_bin, &_fs_bo, _inlineSamplers, &fsNames, err, _fragmentLinked,
                                    &_fsSelfPixelTexMask, &_fsTxfOnlyTexMask, activeRtMask);
    if (ret != 0) {
        if (_vs_bo) {
            nx_bo_free(_device->_dev, _vs_bo);
            _vs_bo = NULL;
        }
        nx_shader_bin_destroy(&_vs_bin);
        return ret;
    }
    /* 按 [[user(...)]] 名称重新链接 FS 输入与 VS 输出槽位，避免 VS 含未引用/插入的
     * varying 时（如 ANGLE/Skia 文本管线）按序号错配并读到 URB 未初始化值。 */
    for (unsigned i = 0; i < _fs_bin.ps.num_varying_inputs && i < NX_MAX_VARYING_SOURCES; i++) {
        if (_fs_bin.ps.point_coord_inputs & (1u << i))
            continue;
        const unsigned loc = _fs_bin.ps.varying_locations[i];
        if (!loc || loc > NX_MAX_USER_VARYINGS)
            continue;
        const char *fname = fsNames.names[loc - 1];
        if (!fname[0])
            continue;
        unsigned matched = NX_MAX_USER_VARYINGS;
        for (unsigned j = 0; j < NX_MAX_USER_VARYINGS; j++) {
            if (_vs_bin.vs.varying_slots[j] >= 3 && vsNames.names[j][0] &&
                strcmp(vsNames.names[j], fname) == 0) {
                matched = j;
                break;
            }
        }
        if (matched < NX_MAX_USER_VARYINGS) {
            if (matched + 1 != loc)
                _fs_bin.ps.varying_locations[i] = (uint8_t)(matched + 1);
        } else {
            static uint32_t s_miss_log = 0;
            if (__atomic_fetch_add(&s_miss_log, 1, __ATOMIC_RELAXED) < 16)
                nx_oslog_msg("varying-miss: in[%u] '%s' (fs_var=%u) not found in VS outputs",
                             i, fname, loc - 1);
        }
    }
    _fsTexHi = 0;
    for (unsigned i = 0; i < NX_MAX_RENDER_TEXTURES; i++) {
        if (_fs_bin.texture_bti[i])
            _fsTexHi = (uint16_t)(i + 1);
    }
    _vsTexHi = 0;
    for (unsigned i = 0; i < NX_MAX_RENDER_TEXTURES; i++) {
        if (_vs_bin.texture_bti[i])
            _vsTexHi = (uint16_t)(i + 1);
    }
    _compiled = YES;
    nx_log_msg("render pipeline: vs=%zuB ps=%zuB vs_va=0x%llx ps_va=0x%llx",
               _vs_bin.size, _fs_bin.size,
               (unsigned long long)nx_bo_gpu_addr(_vs_bo),
               (unsigned long long)nx_bo_gpu_addr(_fs_bo));
    return 0;
}

- (void)dealloc
{
    if (_vs_bo && _device && _device->_dev)
        nx_bo_free(_device->_dev, _vs_bo);
    if (_fs_bo && _device && _device->_dev)
        nx_bo_free(_device->_dev, _fs_bo);
    _vs_bo = NULL;
    _fs_bo = NULL;
    nx_shader_bin_destroy(&_vs_bin);
    nx_shader_bin_destroy(&_fs_bin);
    _compiled = NO;
}

- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)label { _label = [label copy]; }
- (id<MTLDevice>)device { return _device; }
- (MTLRenderPipelineReflection *)reflection { return nil; }

@end

@implementation NXRenderCommandEncoder

+ (BOOL)resolveInstanceMethod:(SEL)sel
{
    if (nx_install_protocol_stub(self, @protocol(MTLRenderCommandEncoder), sel) ||
        nx_install_protocol_stub(self, @protocol(MTLCommandEncoder), sel))
        return YES;
    if (nx_install_catchall_stub(self, sel))
        return YES;
    return [super resolveInstanceMethod:sel];
}

- (id<MTLDevice>)device { return _device; }
- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)label { _label = [label copy]; }

- (void)setRenderPipelineState:(id<MTLRenderPipelineState>)pipeline
{
    _pipeline = [pipeline isKindOfClass:[NXRenderPipelineState class]]
        ? (NXRenderPipelineState *)pipeline : nil;
}

- (void)setViewport:(MTLViewport)viewport
{
    _viewport = viewport;
    _haveViewport = YES;
}

- (void)setScissorRect:(MTLScissorRect)rect
{
    _scissor = rect;
    _haveScissor = YES;
}

- (void)dealloc
{
    if (_draws) {
        for (unsigned i = 0; i < _numDraws; i++)
            _draws[i].~nx_mtl_draw();
        free(_draws);
        _draws = nullptr;
        _drawsCap = 0;
        _numDraws = 0;
    }
}

- (nx_mtl_draw *)nx_addDraw:(MTLPrimitiveType)primitiveType
                      count:(NSUInteger)vertexCount instances:(NSUInteger)instanceCount
{
    if (_ended || vertexCount == 0 || instanceCount == 0)
        return nullptr;
    if (_numDraws >= 2048) {
        static unsigned s_drop = 0;
        if (s_drop < 16) {
            s_drop++;
            nx_oslog_msg("draw-drop: encoder exceeded 2048 draws (dropped #%u)", s_drop);
        }
        return nullptr;
    }
    if (_numDraws == 64) {
        static uint64_t s_gt64 = 0;
        s_gt64++;
        if (s_gt64 <= 16 || (s_gt64 % 100) == 0) {
            nx_oslog_msg("draw-gt64: encoder reached >64 draws (count=%llu label=%s)",
                         (unsigned long long)s_gt64, _label.UTF8String ?: "?");
        }
    }
    if (_numDraws == _drawsCap) {
        const unsigned newCap = _drawsCap ? std::min(_drawsCap * 2u, 2048u) : 32u;
        auto *buf = static_cast<nx_mtl_draw *>(malloc((size_t)newCap * sizeof(nx_mtl_draw)));
        if (!buf)
            return nullptr;
        /* Transfer strong ObjC pointer ownership bitwise (zero retain/release churn). */
        if (_draws && _numDraws)
            memcpy((void *)buf, (const void *)_draws, (size_t)_numDraws * sizeof(nx_mtl_draw));
        free(_draws);
        _draws = buf;
        _drawsCap = newCap;
    }
    nx_mtl_draw *dp = &_draws[_numDraws++];
    new (dp) nx_mtl_draw{};
    nx_mtl_draw &d = *dp;
    d.primitiveType = primitiveType;
    d.vertexCount = vertexCount;
    d.instanceCount = instanceCount;
    d.pipeline = _pipeline;
    for (unsigned i = 0; i < _vertexBufHi; i++) {
        if (_vertexBuffers[i].buffer)
            d.vertexBuffers[i] = _vertexBuffers[i];
    }
    for (unsigned i = 0; i < _fragBufHi; i++) {
        if (_fragmentBuffers[i].buffer)
            d.fragmentBuffers[i] = _fragmentBuffers[i];
    }
    for (unsigned i = 0; i < _vertexTexHi; i++) {
        if (_vertexTextures[i])
            d.vertexTextures[i] = _vertexTextures[i];
    }
    for (unsigned i = 0; i < _fragTexHi; i++) {
        if (_fragmentTextures[i])
            d.fragmentTextures[i] = _fragmentTextures[i];
    }
    for (unsigned i = 0; i < _vertexSampHi; i++) {
        if (_vertexSamplers[i])
            d.vertexSamplers[i] = _vertexSamplers[i];
        d.haveVertexSamplerLod[i] = _haveVertexSamplerLod[i];
        d.vertexSamplerLodMin[i] = _vertexSamplerLodMin[i];
        d.vertexSamplerLodMax[i] = _vertexSamplerLodMax[i];
    }
    for (unsigned i = 0; i < _fragSampHi; i++) {
        if (_fragmentSamplers[i])
            d.fragmentSamplers[i] = _fragmentSamplers[i];
        d.haveSamplerLod[i] = _haveSamplerLod[i];
        d.samplerLodMin[i] = _samplerLodMin[i];
        d.samplerLodMax[i] = _samplerLodMax[i];
    }
    d.vertexTexHi = _vertexTexHi;
    d.fragTexHi = _fragTexHi;
    d.vertexBufHi = _vertexBufHi;
    d.fragBufHi = _fragBufHi;
    /* Tier-1 Argument Buffer 解包：air-to-nir (!tier2_argbuf) 将 argument buffer
     * 内各字段 [[id(N)]] 降级为离散 metal_index=N，此处把绑定的 argument buffer 影子表展开。 */
    for (unsigned i = 0; i < _vertexBufHi; i++) {
        NXBuffer *vb = _vertexBuffers[i].buffer;
        if (vb && __atomic_load_n(&vb->_hasArgBufEntries, __ATOMIC_ACQUIRE)) {
            std::vector<nx_argbuf_entry> entries;
            [vb nx_snapshotArgBufEntriesAtOffset:_vertexBuffers[i].offset into:&entries];
            for (const auto &e : entries) {
                if (e.kind == NX_ARGBUF_BUFFER && e.slotIndex < NX_MAX_RENDER_BUFFERS &&
                    [e.resource isKindOfClass:[NXBuffer class]]) {
                    d.vertexBuffers[e.slotIndex] = {(NXBuffer *)e.resource, e.bufferOffset};
                    if (e.slotIndex + 1 > d.vertexBufHi) d.vertexBufHi = (uint8_t)(e.slotIndex + 1);
                } else if (e.kind == NX_ARGBUF_TEXTURE && e.slotIndex < NX_MAX_RENDER_TEXTURES &&
                           [e.resource isKindOfClass:[NXTexture class]]) {
                    d.vertexTextures[e.slotIndex] = (NXTexture *)e.resource;
                    if (e.slotIndex + 1 > d.vertexTexHi) d.vertexTexHi = (uint16_t)(e.slotIndex + 1);
                } else if (e.kind == NX_ARGBUF_SAMPLER && e.slotIndex < NX_MAX_RENDER_SAMPLERS &&
                           [e.resource isKindOfClass:[NXSamplerState class]]) {
                    d.vertexSamplers[e.slotIndex] = (NXSamplerState *)e.resource;
                }
            }
        }
    }
    for (unsigned i = 0; i < _fragBufHi; i++) {
        NXBuffer *fb = _fragmentBuffers[i].buffer;
        if (fb && __atomic_load_n(&fb->_hasArgBufEntries, __ATOMIC_ACQUIRE)) {
            std::vector<nx_argbuf_entry> entries;
            [fb nx_snapshotArgBufEntriesAtOffset:_fragmentBuffers[i].offset into:&entries];
            for (const auto &e : entries) {
                if (e.kind == NX_ARGBUF_BUFFER && e.slotIndex < NX_MAX_RENDER_BUFFERS &&
                    [e.resource isKindOfClass:[NXBuffer class]]) {
                    d.fragmentBuffers[e.slotIndex] = {(NXBuffer *)e.resource, e.bufferOffset};
                    if (e.slotIndex + 1 > d.fragBufHi) d.fragBufHi = (uint8_t)(e.slotIndex + 1);
                } else if (e.kind == NX_ARGBUF_TEXTURE && e.slotIndex < NX_MAX_RENDER_TEXTURES &&
                           [e.resource isKindOfClass:[NXTexture class]]) {
                    d.fragmentTextures[e.slotIndex] = (NXTexture *)e.resource;
                    if (e.slotIndex + 1 > d.fragTexHi) d.fragTexHi = (uint16_t)(e.slotIndex + 1);
                } else if (e.kind == NX_ARGBUF_SAMPLER && e.slotIndex < NX_MAX_RENDER_SAMPLERS &&
                           [e.resource isKindOfClass:[NXSamplerState class]]) {
                    d.fragmentSamplers[e.slotIndex] = (NXSamplerState *)e.resource;
                }
            }
        }
    }
    d.depthState = _depthStencilState;
    d.stencilRefFront = _stencilRefFront;
    d.stencilRefBack = _stencilRefBack;
    d.depthBoundsEnable = _depthBoundsEnable;
    d.depthMinBound = _depthMinBound;
    d.depthMaxBound = _depthMaxBound;
    d.barrierBefore = _pendingBarrier;
    _pendingBarrier = NO;
    d.texBarrierBefore = _pendingTexBarrier;
    _pendingTexBarrier = NO;
    d.viewport = _viewport;
    d.haveViewport = _haveViewport;
    d.scissor = _scissor;
    d.haveScissor = _haveScissor;
    d.cullMode = (uint8_t)_cullMode;
    d.frontWinding = (uint8_t)_frontWinding;
    d.triangleFillMode = (uint8_t)_triangleFillMode;
    d.depthClipMode = (uint8_t)_depthClipMode;
    d.depthBiasEnable = _depthBiasEnable;
    d.depthBias = _depthBias;
    d.depthBiasSlope = _depthBiasSlope;
    d.depthBiasClamp = _depthBiasClamp;
    memcpy(d.blendColor, _blendColor, sizeof(d.blendColor));
    return &d;
}

- (void)setCullMode:(MTLCullMode)cullMode { _cullMode = cullMode; }
- (void)setFrontFacingWinding:(MTLWinding)frontFacingWinding { _frontWinding = frontFacingWinding; }
- (void)setTriangleFillMode:(MTLTriangleFillMode)fillMode { _triangleFillMode = fillMode; }
- (void)setDepthClipMode:(MTLDepthClipMode)depthClipMode { _depthClipMode = depthClipMode; }
- (void)setDepthBias:(float)depthBias slopeScale:(float)slopeScale clamp:(float)clamp
{
    _depthBias = depthBias;
    _depthBiasSlope = slopeScale;
    _depthBiasClamp = clamp;
    _depthBiasEnable = (depthBias != 0.0f || slopeScale != 0.0f || clamp != 0.0f);
}

- (void)setBlendColorRed:(float)red green:(float)green blue:(float)blue alpha:(float)alpha
{
    _blendColor[0] = red;
    _blendColor[1] = green;
    _blendColor[2] = blue;
    _blendColor[3] = alpha;
}

- (void)setDepthStencilState:(id<MTLDepthStencilState>)depthStencilState
{
    _depthStencilState = [depthStencilState isKindOfClass:[NXDepthStencilState class]] &&
        depthStencilState.device == _device
        ? (NXDepthStencilState *)depthStencilState : nil;
}

- (void)updateFence:(id<MTLFence>)fence afterStages:(MTLRenderStages)stages
{
    if (fence && ![fence isKindOfClass:[NXFence class]])
        nx_log_msg("warning: ignoring foreign fence %p", fence);
    (void)stages;
}

- (void)waitForFence:(id<MTLFence>)fence beforeStages:(MTLRenderStages)stages
{
    if (fence && ![fence isKindOfClass:[NXFence class]])
        nx_log_msg("warning: ignoring foreign fence %p", fence);
    (void)stages;
}

- (void)memoryBarrierWithScope:(MTLBarrierScope)scope
                   afterStages:(MTLRenderStages)after
                  beforeStages:(MTLRenderStages)before
{
    (void)after;
    (void)before;
    if (scope == MTLBarrierScopeRenderTargets)
        _pendingTexBarrier = YES;
    else
        _pendingBarrier = YES;
}

- (void)memoryBarrierWithResources:(const id<MTLResource> __nonnull[__nonnull])resources
                             count:(NSUInteger)count
                       afterStages:(MTLRenderStages)after
                      beforeStages:(MTLRenderStages)before
{
    (void)resources;
    (void)count;
    (void)after;
    (void)before;
    _pendingBarrier = YES;
}

- (void)textureBarrier
{
    _pendingTexBarrier = YES;
}

- (void)setStencilReferenceValue:(uint32_t)referenceValue
{
    _stencilRefFront = (uint8_t)(referenceValue & 0xffu);
    _stencilRefBack = (uint8_t)(referenceValue & 0xffu);
}

- (void)setStencilFrontReferenceValue:(uint32_t)frontReferenceValue
                   backReferenceValue:(uint32_t)backReferenceValue
{
    _stencilRefFront = (uint8_t)(frontReferenceValue & 0xffu);
    _stencilRefBack = (uint8_t)(backReferenceValue & 0xffu);
}

- (void)setDepthTestMinBound:(float)minBound maxBound:(float)maxBound
{
    _depthMinBound = minBound;
    _depthMaxBound = maxBound;
    _depthBoundsEnable = (minBound != 0.0f || maxBound != 1.0f);
}

- (void)drawPrimitives:(MTLPrimitiveType)primitiveType
           vertexStart:(NSUInteger)vertexStart vertexCount:(NSUInteger)vertexCount
         instanceCount:(NSUInteger)instanceCount baseInstance:(NSUInteger)baseInstance
{
    if (nx_mtl_draw *d = [self nx_addDraw:primitiveType count:vertexCount instances:instanceCount]) {
        d->vertexStart = vertexStart;
        d->baseInstance = baseInstance;
    }
}

- (void)drawPrimitives:(MTLPrimitiveType)primitiveType
           vertexStart:(NSUInteger)vertexStart vertexCount:(NSUInteger)vertexCount
         instanceCount:(NSUInteger)instanceCount
{
    [self drawPrimitives:primitiveType vertexStart:vertexStart vertexCount:vertexCount
           instanceCount:instanceCount baseInstance:0];
}

- (void)drawIndexedPrimitives:(MTLPrimitiveType)primitiveType indexCount:(NSUInteger)indexCount
                    indexType:(MTLIndexType)indexType indexBuffer:(id<MTLBuffer>)indexBuffer
            indexBufferOffset:(NSUInteger)offset instanceCount:(NSUInteger)instanceCount
                   baseVertex:(NSInteger)baseVertex baseInstance:(NSUInteger)baseInstance
{
    nx_mtl_draw *d = [self nx_addDraw:primitiveType count:indexCount instances:instanceCount];
    if (!d)
        return;
    d->indexed = YES;
    d->indexBuffer = nx_render_buffer(_device, indexBuffer);
    d->indexOffset = offset;
    d->indexSize = indexType == MTLIndexTypeUInt16 ? 2 : indexType == MTLIndexTypeUInt32 ? 4 : 0;
    d->baseVertex = baseVertex;
    d->baseInstance = baseInstance;
}

- (void)drawIndexedPrimitives:(MTLPrimitiveType)primitiveType indexCount:(NSUInteger)indexCount
                    indexType:(MTLIndexType)indexType indexBuffer:(id<MTLBuffer>)indexBuffer
            indexBufferOffset:(NSUInteger)offset instanceCount:(NSUInteger)instanceCount
{
    [self drawIndexedPrimitives:primitiveType indexCount:indexCount indexType:indexType
                    indexBuffer:indexBuffer indexBufferOffset:offset instanceCount:instanceCount
                     baseVertex:0 baseInstance:0];
}

- (void)drawIndexedPrimitives:(MTLPrimitiveType)primitiveType indexCount:(NSUInteger)indexCount
                    indexType:(MTLIndexType)indexType indexBuffer:(id<MTLBuffer>)indexBuffer
            indexBufferOffset:(NSUInteger)offset
{
    [self drawIndexedPrimitives:primitiveType indexCount:indexCount indexType:indexType
                    indexBuffer:indexBuffer indexBufferOffset:offset instanceCount:1];
}

- (void)drawPrimitives:(MTLPrimitiveType)primitiveType
           vertexStart:(NSUInteger)vertexStart
           vertexCount:(NSUInteger)vertexCount
{
    [self drawPrimitives:primitiveType vertexStart:vertexStart vertexCount:vertexCount
           instanceCount:1];
}

- (void)drawPrimitives:(MTLPrimitiveType)primitiveType
        indirectBuffer:(id<MTLBuffer>)indirectBuffer
  indirectBufferOffset:(NSUInteger)indirectBufferOffset
{
    NXBuffer *ib = nx_render_buffer(_device, indirectBuffer);
    if (!ib)
        return;
    if (nx_mtl_draw *d = [self nx_addDraw:primitiveType count:1 instances:1]) {
        d->vertexCount = 0;
        d->instanceCount = 0;
        d->indirectBuffer = ib;
        d->indirectOffset = indirectBufferOffset;
    }
}

- (void)drawIndexedPrimitives:(MTLPrimitiveType)primitiveType
                    indexType:(MTLIndexType)indexType
                  indexBuffer:(id<MTLBuffer>)indexBuffer
            indexBufferOffset:(NSUInteger)indexBufferOffset
               indirectBuffer:(id<MTLBuffer>)indirectBuffer
         indirectBufferOffset:(NSUInteger)indirectBufferOffset
{
    NXBuffer *ind = nx_render_buffer(_device, indirectBuffer);
    if (!ind)
        return;
    if (nx_mtl_draw *d = [self nx_addDraw:primitiveType count:1 instances:1]) {
        d->vertexCount = 0;
        d->instanceCount = 0;
        d->indexed = YES;
        d->indexBuffer = nx_render_buffer(_device, indexBuffer);
        d->indexOffset = indexBufferOffset;
        d->indexSize = indexType == MTLIndexTypeUInt16 ? 2 : indexType == MTLIndexTypeUInt32 ? 4 : 0;
        d->indirectBuffer = ind;
        d->indirectOffset = indirectBufferOffset;
    }
}

- (void)endEncoding { _ended = YES; }

- (void)setVertexBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index
{
    if (index < NX_MAX_RENDER_BUFFERS) {
        NXBuffer *nb = nx_render_buffer(_device, buffer);
        _vertexBuffers[index] = {nb, offset};
        if (nb && index + 1 > _vertexBufHi)
            _vertexBufHi = (uint8_t)(index + 1);
    }
}
- (void)setVertexBuffers:(const id<MTLBuffer> __unsafe_unretained *)buffers
                 offsets:(const NSUInteger *)offsets
               withRange:(NSRange)range
{
    for (NSUInteger i = 0; i < range.length; i++) {
        const NSUInteger idx = range.location + i;
        if (idx < NX_MAX_RENDER_BUFFERS) {
            NXBuffer *nb = buffers ? nx_render_buffer(_device, buffers[i]) : nil;
            _vertexBuffers[idx] = {nb, offsets ? offsets[i] : 0};
            if (nb && idx + 1 > _vertexBufHi)
                _vertexBufHi = (uint8_t)(idx + 1);
        }
    }
}
- (void)setVertexBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)index
{
    if (index < NX_MAX_RENDER_BUFFERS)
        _vertexBuffers[index].offset = offset;
}
- (nx_mtl_buffer_binding)nx_allocInlineBytes:(const void *)bytes length:(NSUInteger)length
{
    if (!bytes || !length || length > 4096)
        return {nil, 0};
    const NSUInteger aligned = (length + 255u) & ~(NSUInteger)255u;
    constexpr NSUInteger kChunkSize = 65536u;
    if (!_inlineBytesBuf || _inlineBytesOffset + aligned > _inlineBytesBuf->_length) {
        _inlineBytesBuf = (NXBuffer *)[_device newBufferWithLength:kChunkSize
                                                           options:MTLResourceStorageModeShared];
        _inlineBytesOffset = 0;
        if (!_inlineBytesBuf)
            return {nx_render_bytes(_device, bytes, length), 0};
    }
    const NSUInteger off = _inlineBytesOffset;
    void *dst = _inlineBytesBuf.contents;
    if (!dst)
        return {nx_render_bytes(_device, bytes, length), 0};
    memcpy((uint8_t *)dst + off, bytes, length);
    _inlineBytesOffset = off + aligned;
    return {_inlineBytesBuf, off};
}
- (void)setVertexBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index
{
    if (index < NX_MAX_RENDER_BUFFERS) {
        nx_mtl_buffer_binding b = [self nx_allocInlineBytes:bytes length:length];
        _vertexBuffers[index] = b;
        if (b.buffer && index + 1 > _vertexBufHi)
            _vertexBufHi = (uint8_t)(index + 1);
    }
}
- (void)setVertexBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset
        attributeStride:(NSUInteger)stride atIndex:(NSUInteger)index
{
    (void)stride;
    [self setVertexBuffer:buffer offset:offset atIndex:index];
}
- (void)setVertexBuffers:(const id<MTLBuffer> __unsafe_unretained *)buffers
                 offsets:(const NSUInteger *)offsets
        attributeStrides:(const NSUInteger *)strides
               withRange:(NSRange)range
{
    (void)strides;
    [self setVertexBuffers:buffers offsets:offsets withRange:range];
}
- (void)setVertexBufferOffset:(NSUInteger)offset
              attributeStride:(NSUInteger)stride
                      atIndex:(NSUInteger)index
{
    (void)stride;
    [self setVertexBufferOffset:offset atIndex:index];
}
- (void)setVertexBytes:(const void *)bytes length:(NSUInteger)length
       attributeStride:(NSUInteger)stride atIndex:(NSUInteger)index
{
    (void)stride;
    [self setVertexBytes:bytes length:length atIndex:index];
}
- (void)setFragmentBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index
{
    if (index < NX_MAX_RENDER_BUFFERS) {
        NXBuffer *nb = nx_render_buffer(_device, buffer);
        _fragmentBuffers[index] = {nb, offset};
        if (nb && index + 1 > _fragBufHi)
            _fragBufHi = (uint8_t)(index + 1);
    }
}
- (void)setFragmentBuffers:(const id<MTLBuffer> __unsafe_unretained *)buffers
                   offsets:(const NSUInteger *)offsets
                 withRange:(NSRange)range
{
    for (NSUInteger i = 0; i < range.length; i++) {
        const NSUInteger idx = range.location + i;
        if (idx < NX_MAX_RENDER_BUFFERS) {
            NXBuffer *nb = buffers ? nx_render_buffer(_device, buffers[i]) : nil;
            _fragmentBuffers[idx] = {nb, offsets ? offsets[i] : 0};
            if (nb && idx + 1 > _fragBufHi)
                _fragBufHi = (uint8_t)(idx + 1);
        }
    }
}
- (void)setFragmentBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)index
{
    if (index < NX_MAX_RENDER_BUFFERS)
        _fragmentBuffers[index].offset = offset;
}
- (void)setFragmentBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index
{
    if (index < NX_MAX_RENDER_BUFFERS) {
        nx_mtl_buffer_binding b = [self nx_allocInlineBytes:bytes length:length];
        _fragmentBuffers[index] = b;
        if (b.buffer && index + 1 > _fragBufHi)
            _fragBufHi = (uint8_t)(index + 1);
    }
}
- (void)setFragmentTexture:(id<MTLTexture>)texture atIndex:(NSUInteger)index
{
    if (index < NX_MAX_RENDER_TEXTURES) {
        NXTexture *nt = [texture isKindOfClass:[NXTexture class]] &&
            texture.device == _device ? (NXTexture *)texture : nil;
        _fragmentTextures[index] = nt;
        if (nt && index + 1 > _fragTexHi)
            _fragTexHi = (uint16_t)(index + 1);
    }
}
- (void)setFragmentTextures:(const id<MTLTexture> __unsafe_unretained *)textures
                  withRange:(NSRange)range
{
    for (NSUInteger i = 0; i < range.length; i++) {
        const NSUInteger idx = range.location + i;
        if (idx < NX_MAX_RENDER_TEXTURES) {
            id<MTLTexture> tex = textures ? textures[i] : nil;
            NXTexture *nt = [tex isKindOfClass:[NXTexture class]] &&
                tex.device == _device ? (NXTexture *)tex : nil;
            _fragmentTextures[idx] = nt;
            if (nt && idx + 1 > _fragTexHi)
                _fragTexHi = (uint16_t)(idx + 1);
        }
    }
}
- (void)setVertexTexture:(id<MTLTexture>)texture atIndex:(NSUInteger)index
{
    if (index < NX_MAX_RENDER_TEXTURES) {
        NXTexture *nt = [texture isKindOfClass:[NXTexture class]] &&
            texture.device == _device ? (NXTexture *)texture : nil;
        _vertexTextures[index] = nt;
        if (nt && index + 1 > _vertexTexHi)
            _vertexTexHi = (uint16_t)(index + 1);
    }
}
- (void)setVertexTextures:(const id<MTLTexture> __unsafe_unretained *)textures
                withRange:(NSRange)range
{
    for (NSUInteger i = 0; i < range.length; i++) {
        const NSUInteger idx = range.location + i;
        if (idx < NX_MAX_RENDER_TEXTURES) {
            id<MTLTexture> tex = textures ? textures[i] : nil;
            NXTexture *nt = [tex isKindOfClass:[NXTexture class]] &&
                tex.device == _device ? (NXTexture *)tex : nil;
            _vertexTextures[idx] = nt;
            if (nt && idx + 1 > _vertexTexHi)
                _vertexTexHi = (uint16_t)(idx + 1);
        }
    }
}
- (void)setFragmentSamplerState:(id<MTLSamplerState>)sampler atIndex:(NSUInteger)index
{
    if (index < NX_MAX_RENDER_SAMPLERS) {
        NXSamplerState *ns = [sampler isKindOfClass:[NXSamplerState class]] &&
            sampler.device == _device ? (NXSamplerState *)sampler : nil;
        _fragmentSamplers[index] = ns;
        _haveSamplerLod[index] = false;
        if (ns && index + 1 > _fragSampHi)
            _fragSampHi = (uint8_t)(index + 1);
    }
}
- (void)setFragmentSamplerStates:(const id<MTLSamplerState> __unsafe_unretained *)samplers
                       withRange:(NSRange)range
{
    for (NSUInteger i = 0; i < range.length; i++) {
        const NSUInteger idx = range.location + i;
        if (idx < NX_MAX_RENDER_SAMPLERS) {
            id<MTLSamplerState> s = samplers ? samplers[i] : nil;
            NXSamplerState *ns = [s isKindOfClass:[NXSamplerState class]] &&
                s.device == _device ? (NXSamplerState *)s : nil;
            _fragmentSamplers[idx] = ns;
            _haveSamplerLod[idx] = false;
            if (ns && idx + 1 > _fragSampHi)
                _fragSampHi = (uint8_t)(idx + 1);
        }
    }
}
- (void)setFragmentSamplerState:(id<MTLSamplerState>)sampler
                    lodMinClamp:(float)lodMinClamp
                    lodMaxClamp:(float)lodMaxClamp
                        atIndex:(NSUInteger)index
{
    if (index < NX_MAX_RENDER_SAMPLERS) {
        NXSamplerState *ns = [sampler isKindOfClass:[NXSamplerState class]] &&
            sampler.device == _device ? (NXSamplerState *)sampler : nil;
        _fragmentSamplers[index] = ns;
        _haveSamplerLod[index] = true;
        _samplerLodMin[index] = lodMinClamp;
        _samplerLodMax[index] = lodMaxClamp;
        if (index + 1 > _fragSampHi)
            _fragSampHi = (uint8_t)(index + 1);
    }
}
- (void)setFragmentSamplerStates:(const id<MTLSamplerState> __unsafe_unretained *)samplers
                    lodMinClamps:(const float *)lodMinClamps
                    lodMaxClamps:(const float *)lodMaxClamps
                       withRange:(NSRange)range
{
    for (NSUInteger i = 0; i < range.length; i++) {
        const NSUInteger idx = range.location + i;
        if (idx < NX_MAX_RENDER_SAMPLERS) {
            id<MTLSamplerState> s = samplers ? samplers[i] : nil;
            NXSamplerState *ns = [s isKindOfClass:[NXSamplerState class]] &&
                s.device == _device ? (NXSamplerState *)s : nil;
            _fragmentSamplers[idx] = ns;
            _haveSamplerLod[idx] = true;
            _samplerLodMin[idx] = lodMinClamps ? lodMinClamps[i] : 0.0f;
            _samplerLodMax[idx] = lodMaxClamps ? lodMaxClamps[i] : 14.0f;
            if (idx + 1 > _fragSampHi)
                _fragSampHi = (uint8_t)(idx + 1);
        }
    }
}
- (void)setVertexSamplerState:(id<MTLSamplerState>)sampler atIndex:(NSUInteger)index
{
    if (index < NX_MAX_RENDER_SAMPLERS) {
        NXSamplerState *ns = [sampler isKindOfClass:[NXSamplerState class]] &&
            sampler.device == _device ? (NXSamplerState *)sampler : nil;
        _vertexSamplers[index] = ns;
        _haveVertexSamplerLod[index] = false;
        if (ns && index + 1 > _vertexSampHi)
            _vertexSampHi = (uint8_t)(index + 1);
    }
}
- (void)setVertexSamplerStates:(const id<MTLSamplerState> __unsafe_unretained *)samplers
                     withRange:(NSRange)range
{
    for (NSUInteger i = 0; i < range.length; i++) {
        const NSUInteger idx = range.location + i;
        if (idx < NX_MAX_RENDER_SAMPLERS) {
            id<MTLSamplerState> s = samplers ? samplers[i] : nil;
            NXSamplerState *ns = [s isKindOfClass:[NXSamplerState class]] &&
                s.device == _device ? (NXSamplerState *)s : nil;
            _vertexSamplers[idx] = ns;
            _haveVertexSamplerLod[idx] = false;
            if (ns && idx + 1 > _vertexSampHi)
                _vertexSampHi = (uint8_t)(idx + 1);
        }
    }
}
- (void)setVertexSamplerStates:(const id<MTLSamplerState> __unsafe_unretained *)samplers
                  lodMinClamps:(const float *)lodMinClamps
                  lodMaxClamps:(const float *)lodMaxClamps
                     withRange:(NSRange)range
{
    for (NSUInteger i = 0; i < range.length; i++) {
        const NSUInteger idx = range.location + i;
        if (idx < NX_MAX_RENDER_SAMPLERS) {
            id<MTLSamplerState> s = samplers ? samplers[i] : nil;
            NXSamplerState *ns = [s isKindOfClass:[NXSamplerState class]] &&
                s.device == _device ? (NXSamplerState *)s : nil;
            _vertexSamplers[idx] = ns;
            _haveVertexSamplerLod[idx] = true;
            _vertexSamplerLodMin[idx] = lodMinClamps ? lodMinClamps[i] : 0.0f;
            _vertexSamplerLodMax[idx] = lodMaxClamps ? lodMaxClamps[i] : 14.0f;
            if (idx + 1 > _vertexSampHi)
                _vertexSampHi = (uint8_t)(idx + 1);
        }
    }
}

static os_unfair_lock g_nx_batch_stat_lock = OS_UNFAIR_LOCK_INIT;

struct nx_batch_metrics {
    uint32_t draws;
    uint32_t bos;
    uint32_t reason;
    uint32_t fresh_up_n;
    uint32_t fresh_up_kb;
    uint32_t cached_up_n;
    uint32_t cached_up_kb;
    uint32_t urb_skip;
    uint32_t urb_emit;
    uint32_t lin_kpix;
    uint32_t tile_kpix;
    uint32_t copy_draws;
    uint32_t copy_kpix;
    uint32_t copy_skips;
    uint32_t direct_self_reads;
    uint32_t rt_sc_draws;
    uint32_t rt_tot_draws;
    const char *top_ps;
    uint32_t top_ps_kpix;
    uint32_t top_ps_draws;
    uint64_t dt_us;
    uint64_t enc_us;
    uint64_t exec_us;
    uint64_t q_us;
    uint64_t wait_us;
};

static void nx_record_batch_stat(const nx_batch_metrics &m)
{
    struct HeavyEntry {
        char name[48];
        uint32_t count;
        uint64_t kpix;
    };
    os_unfair_lock_lock(&g_nx_batch_stat_lock);
    static uint64_t s_n = 0, s_draws = 0, s_bos = 0, s_us = 0, s_enc = 0, s_exec = 0, s_q = 0, s_wait = 0, s_max_us = 0;
    static uint64_t s_fup_n = 0, s_fup_kb = 0, s_cup_n = 0, s_cup_kb = 0, s_urb_skip = 0, s_urb_emit = 0;
    static uint64_t s_lin_kpix = 0, s_tile_kpix = 0, s_copy_draws = 0, s_copy_kpix = 0, s_copy_skips = 0, s_dir_reads = 0;
    static uint32_t s_r[4] = {};
    static uint64_t s_hv_n = 0, s_hv_wait = 0, s_hv_lin = 0, s_hv_tile = 0, s_hv_copy = 0, s_hv_ckpix = 0, s_hv_cskip = 0, s_hv_dir = 0;
    static uint64_t s_hv_rt_sc = 0, s_hv_rt_tot = 0;
    static HeavyEntry s_hv[8] = {};
    static unsigned s_hv_entries = 0;

    s_n++; s_draws += m.draws; s_bos += m.bos; s_us += m.dt_us;
    s_enc += m.enc_us; s_exec += m.exec_us; s_q += m.q_us; s_wait += m.wait_us;
    s_fup_n += m.fresh_up_n; s_fup_kb += m.fresh_up_kb;
    s_cup_n += m.cached_up_n; s_cup_kb += m.cached_up_kb;
    s_urb_skip += m.urb_skip; s_urb_emit += m.urb_emit;
    s_lin_kpix += m.lin_kpix; s_tile_kpix += m.tile_kpix;
    s_copy_draws += m.copy_draws; s_copy_kpix += m.copy_kpix; s_copy_skips += m.copy_skips;
    s_dir_reads += m.direct_self_reads;
    if (m.dt_us > s_max_us) s_max_us = m.dt_us;
    if (m.reason < 4) s_r[m.reason]++;

    bool emit_hv = false;
    uint64_t hv_n = 0, hv_wait = 0, hv_lin = 0, hv_tile = 0, hv_copy = 0, hv_ckpix = 0, hv_cskip = 0, hv_dir = 0;
    uint64_t hv_rt_sc = 0, hv_rt_tot = 0;
    HeavyEntry hv_snap[8] = {};
    unsigned hv_entries = 0;
    if (m.wait_us >= 3000) {
        s_hv_n++;
        s_hv_wait += m.wait_us;
        s_hv_lin += m.lin_kpix;
        s_hv_tile += m.tile_kpix;
        s_hv_copy += m.copy_draws;
        s_hv_ckpix += m.copy_kpix;
        s_hv_cskip += m.copy_skips;
        s_hv_dir += m.direct_self_reads;
        s_hv_rt_sc += m.rt_sc_draws;
        s_hv_rt_tot += m.rt_tot_draws;
        const char *nm = (m.top_ps && m.top_ps[0]) ? m.top_ps : "?";
        unsigned slot = s_hv_entries;
        for (unsigned i = 0; i < s_hv_entries; i++) {
            if (strcmp(s_hv[i].name, nm) == 0) { slot = i; break; }
        }
        if (slot < 8) {
            if (slot == s_hv_entries) {
                strncpy(s_hv[slot].name, nm, sizeof(s_hv[slot].name) - 1);
                s_hv[slot].name[sizeof(s_hv[slot].name) - 1] = '\0';
                s_hv[slot].count = 0;
                s_hv[slot].kpix = 0;
                s_hv_entries++;
            }
            s_hv[slot].count++;
            s_hv[slot].kpix += m.top_ps_kpix;
        }
        if (s_hv_n == 50) {
            emit_hv = true;
            hv_n = s_hv_n; hv_wait = s_hv_wait; hv_lin = s_hv_lin; hv_tile = s_hv_tile;
            hv_copy = s_hv_copy; hv_ckpix = s_hv_ckpix; hv_cskip = s_hv_cskip; hv_dir = s_hv_dir;
            hv_rt_sc = s_hv_rt_sc; hv_rt_tot = s_hv_rt_tot;
            hv_entries = s_hv_entries;
            memcpy(hv_snap, s_hv, sizeof(hv_snap));
            s_hv_n = s_hv_wait = s_hv_lin = s_hv_tile = s_hv_copy = s_hv_ckpix = s_hv_cskip = s_hv_dir = 0;
            s_hv_rt_sc = s_hv_rt_tot = 0;
            s_hv_entries = 0;
            memset(s_hv, 0, sizeof(s_hv));
        }
    }

    bool emit = (s_n == 200);
    uint64_t o_n = s_n, o_draws = s_draws, o_bos = s_bos, o_us = s_us;
    uint64_t o_enc = s_enc, o_exec = s_exec, o_q = s_q, o_wait = s_wait, o_max = s_max_us;
    uint64_t o_fup_n = s_fup_n, o_fup_kb = s_fup_kb, o_cup_n = s_cup_n, o_cup_kb = s_cup_kb;
    uint64_t o_urb_skip = s_urb_skip, o_urb_emit = s_urb_emit;
    uint64_t o_lin_kpix = s_lin_kpix, o_tile_kpix = s_tile_kpix;
    uint64_t o_copy_draws = s_copy_draws, o_copy_kpix = s_copy_kpix, o_copy_skips = s_copy_skips, o_dir_reads = s_dir_reads;
    uint32_t o_r[4] = { s_r[0], s_r[1], s_r[2], s_r[3] };
    if (emit) {
        s_n = s_draws = s_bos = s_us = s_enc = s_exec = s_q = s_wait = s_max_us = 0;
        s_fup_n = s_fup_kb = s_cup_n = s_cup_kb = s_urb_skip = s_urb_emit = 0;
        s_lin_kpix = s_tile_kpix = s_copy_draws = s_copy_kpix = s_copy_skips = s_dir_reads = 0;
        memset(s_r, 0, sizeof(s_r));
    }
    os_unfair_lock_unlock(&g_nx_batch_stat_lock);
    if (emit) {
        const uint64_t urb_tot = o_urb_skip + o_urb_emit;
        const double urb_pct = urb_tot ? (100.0 * (double)o_urb_skip / (double)urb_tot) : 0.0;
        nx_oslog_msg("batch-stat: n=%llu d=%.1f bo=%.1f avg=%llu(enc=%llu exec=%llu q=%llu wait=%llu) max=%llu "
                     "urb=%.0f%% px=%.1f/%.1fM cp=%.1f(%.1fM sk=%.1f dir=%.1f) upF=%.1f(%.1fMB) upC=%.1f(%.1fMB) r=%u/%u/%u/%u",
                     (unsigned long long)o_n, (double)o_draws / (double)o_n,
                     (double)o_bos / (double)o_n,
                     (unsigned long long)(o_us / o_n),
                     (unsigned long long)(o_enc / o_n),
                     (unsigned long long)(o_exec / o_n),
                     (unsigned long long)(o_q / o_n),
                     (unsigned long long)(o_wait / o_n),
                     (unsigned long long)o_max, urb_pct,
                     (double)o_lin_kpix / (double)o_n / 1024.0,
                     (double)o_tile_kpix / (double)o_n / 1024.0,
                     (double)o_copy_draws / (double)o_n,
                     (double)o_copy_kpix / (double)o_n / 1024.0,
                     (double)o_copy_skips / (double)o_n,
                     (double)o_dir_reads / (double)o_n,
                     (double)o_fup_n / (double)o_n, (double)o_fup_kb / (double)o_n / 1024.0,
                     (double)o_cup_n / (double)o_n, (double)o_cup_kb / (double)o_n / 1024.0,
                     o_r[0], o_r[1], o_r[2], o_r[3]);
    }
    if (emit_hv) {
        for (unsigned i = 0; i < hv_entries; i++) {
            for (unsigned j = i + 1; j < hv_entries; j++) {
                if (hv_snap[j].count > hv_snap[i].count) {
                    HeavyEntry tmp = hv_snap[i]; hv_snap[i] = hv_snap[j]; hv_snap[j] = tmp;
                }
            }
        }
        char topBuf[220] = {};
        size_t pos = 0;
        const unsigned lim = hv_entries < 3 ? hv_entries : 3;
        for (unsigned i = 0; i < lim && pos + 8 < sizeof(topBuf); i++) {
            pos += (size_t)snprintf(topBuf + pos, sizeof(topBuf) - pos, "%s%s:%u(%.1fM)",
                                    i ? ", " : "", hv_snap[i].name, hv_snap[i].count,
                                    (double)hv_snap[i].kpix / (double)hv_snap[i].count / 1024.0);
        }
        nx_oslog_msg("wait-top: n=%llu avg_wait=%lluus px=%.1f/%.1fM cp=%.1f(%.1fM sk=%.1f dir=%.1f sc=%llu/%llu) top=[%s]",
                     (unsigned long long)hv_n, (unsigned long long)(hv_wait / hv_n),
                     (double)hv_lin / (double)hv_n / 1024.0,
                     (double)hv_tile / (double)hv_n / 1024.0,
                     (double)hv_copy / (double)hv_n,
                     (double)hv_ckpix / (double)hv_n / 1024.0,
                     (double)hv_cskip / (double)hv_n,
                     (double)hv_dir / (double)hv_n,
                     (unsigned long long)hv_rt_sc, (unsigned long long)hv_rt_tot, topBuf);
    }
}

int nx_render_batch_begin(NXDevice *dev, nx_render_batch *b, NSError **err)
{
    if (!dev || !dev->_dev || !b) {
        nx_fail(err, @"NativeXe: invalid render batch device");
        return -EINVAL;
    }
    if (!dev->_urbSizeKb) {
        nx_fail(err, @"NativeXe: GuC HWCONFIG did not report the render URB size");
        return -ENODEV;
    }
    /* Prefer already-allocated idle slots so light/sync processes don't eagerly
     * allocate all 16 x 4 MiB WC state pools (64 MiB + 16x ~30 ms cold stalls).
     * Still scales seamlessly up to NX_RENDER_SCRATCH_SLOTS under concurrency. */
    uint32_t slot = UINT32_MAX;
    for (uint32_t s = 0; s < NX_RENDER_SCRATCH_SLOTS; s++) {
        if (!__atomic_load_n(&dev->_renderStateBO[s], __ATOMIC_ACQUIRE))
            continue;
        if (dispatch_semaphore_wait(dev->_renderSlotFree[s], DISPATCH_TIME_NOW) == 0) {
            slot = s;
            break;
        }
    }
    if (slot == UINT32_MAX) {
        for (uint32_t s = 0; s < NX_RENDER_SCRATCH_SLOTS; s++) {
            if (__atomic_load_n(&dev->_renderStateBO[s], __ATOMIC_ACQUIRE))
                continue;
            if (dispatch_semaphore_wait(dev->_renderSlotFree[s], DISPATCH_TIME_NOW) == 0) {
                slot = s;
                break;
            }
        }
    }
    if (slot == UINT32_MAX) {
        slot = dev->_renderNextSlot++ % NX_RENDER_SCRATCH_SLOTS;
        dispatch_semaphore_wait(dev->_renderSlotFree[slot], DISPATCH_TIME_FOREVER);
    }
    if (![dev nx_ensureRenderScratchSlot:slot batchBytes:(64u << 10) error:err]) {
        dispatch_semaphore_signal(dev->_renderSlotFree[slot]);
        return -ENOMEM;
    }
    if (!dev->_renderCmdBuf[slot])
        dev->_renderCmdBuf[slot] = nx_cmd_create(8192);
    if (!dev->_renderCmdBuf[slot]) {
        dispatch_semaphore_signal(dev->_renderSlotFree[slot]);
        nx_fail(err, @"NativeXe: nx_cmd_create failed");
        return -ENOMEM;
    }
    b->dev = dev;
    b->cb = dev->_renderCmdBuf[slot];
    b->state_bo = dev->_renderStateBO[slot];
    b->state_base_map = static_cast<uint8_t *>(dev->_renderStateMap[slot]);
    b->state_base_addr = nx_bo_gpu_addr(b->state_bo);
    b->slot = slot;
    b->slot_held = true;
    nx_render_batch_reset(b);
    return 0;
}

void nx_render_batch_reset(nx_render_batch *b)
{
    if (!b || !b->cb)
        return;
    nx_cmd_reset(b->cb);
    b->bos[0] = b->state_bo;
    b->bo_writable[0] = 1; /* kOffScratch (Wa_14016712196 / SBA pre-flush PostSync) */
    b->bo_read[0] = 0;
    b->bo_up_kind[0] = 0;
    b->bo_sid[0] = 0;
    b->n_bos = 1;
    b->slice = 0;
    b->pending = 0;
    b->urb_skip = 0;
    b->urb_emit = 0;
    b->lin_kpix = 0;
    b->tile_kpix = 0;
    b->copy_draws = 0;
    b->copy_kpix = 0;
    b->copy_skips = 0;
    b->direct_self_reads = 0;
    b->rt_sc_draws = 0;
    b->rt_tot_draws = 0;
    b->ps_n = 0;
    b->enc_ns = 0;
    b->instr_base = 0;
    b->instr_pages = 0;
    b->last_vs_urb_size = 0;
    b->state_win = 0;
    b->dbg_max_vc = 0;
    b->dbg_max_ic = 0;
    b->dbg_rt_w = 0;
    b->dbg_rt_h = 0;
    b->dbg_rt_fmt = 0;
    b->dbg_ds_fmt = 0;
    b->dbg_flags = 0;
    b->dbg_topo_mask = 0;
    b->dbg_last_vs[0] = '\0';
    b->dbg_last_fs[0] = '\0';
    b->dbg_draw_n = 0;
    b->urb_valid = false;
    b->sba_valid = false;
    for (unsigned i = 0; i < NX_BATCH_SNAP_SLOTS; i++) {
        b->snaps[i].valid = false;
        b->snaps[i].color_bo = NULL;
        b->snaps[i].color_sid = 0;
        b->snaps[i].color_level = 0;
        b->snaps[i].tex_bo = NULL;
        b->snaps[i].w = 0;
        b->snaps[i].h = 0;
        b->snap_lru[i] = 0;
    }
    b->snap_clock = 0;
}

void nx_render_batch_end(nx_render_batch *b)
{
    if (!b)
        return;
    nx_render_batch_reset(b);
    if (b->slot_held && b->dev) {
        dispatch_semaphore_signal(b->dev->_renderSlotFree[b->slot]);
        b->slot_held = false;
    }
}

static uint32_t g_nx_flush_reason = 0; /* 0=end, 1=bos, 2=slice, 3=snap */

int nx_render_batch_flush_async(nx_render_batch *b, nx_render_async_wait *outWait, NSError **err)
{
    if (outWait)
        *outWait = {};
    if (!b || !b->pending)
        return 0;
    if (nx_cmd_render_end(b->cb) != 0) {
        nx_fail(err, @"NativeXe: render end flush failed");
        return -ENOMEM;
    }
    if (((nx_cmd_len(b->cb) + 1) & 1) && nx_cmd_noop(b->cb, 1) != 0) {
        nx_fail(err, @"NativeXe: render command noop failed");
        return -ENOMEM;
    }
    if (nx_cmd_batch_end(b->cb) != 0) {
        nx_fail(err, @"NativeXe: render command batch end failed");
        return -ENOMEM;
    }
    const size_t n_dw = nx_cmd_len(b->cb);
    if (![b->dev nx_ensureRenderScratchSlot:b->slot batchBytes:n_dw * sizeof(uint32_t) error:err])
        return -ENOMEM;
    const size_t batch_idx = b->n_bos++;
    b->bos[batch_idx] = b->dev->_renderBatchBO[b->slot];
    b->bo_writable[batch_idx] = 0;
    nx_submit sub = {};
    sub.cmd = nx_cmd_data(b->cb);
    sub.cmd_dwords = n_dw;
    sub.bos = b->bos;
    sub.n_bos = b->n_bos;
    sub.ring = NX_RING_RENDER;
    sub.has_write_mask = 1;
    sub.bo_writable = b->bo_writable;
    uint64_t exec_us = 0;
    sub.exec_us = &exec_us;
    nx_log_msg("render batch flush async: slot=%u %u draws, %zu dwords, %zu BOs",
               b->slot, b->pending, n_dw, b->n_bos);
    const uint32_t f_draws = b->pending;
    const uint32_t f_bos = (uint32_t)b->n_bos;
    const uint32_t f_reason = g_nx_flush_reason;
    const uint32_t f_urb_skip = b->urb_skip;
    const uint32_t f_urb_emit = b->urb_emit;
    const uint32_t f_lin_kpix = b->lin_kpix;
    const uint32_t f_tile_kpix = b->tile_kpix;
    const uint32_t f_copy_draws = b->copy_draws;
    const uint32_t f_copy_kpix = b->copy_kpix;
    const uint32_t f_copy_skips = b->copy_skips;
    const uint32_t f_direct_self_reads = b->direct_self_reads;
    const uint32_t f_rt_sc_draws = b->rt_sc_draws;
    const uint32_t f_rt_tot_draws = b->rt_tot_draws;
    const char *f_top_ps = "";
    uint32_t f_top_kpix = 0, f_top_draws = 0;
    for (unsigned i = 0; i < b->ps_n; i++) {
        if (b->ps_kpix[i] > f_top_kpix) {
            f_top_kpix = b->ps_kpix[i];
            f_top_draws = b->ps_draws[i];
            f_top_ps = b->ps_names[i] ?: "";
        }
    }
    const uint64_t f_enc_us = b->enc_ns / 1000ull;
    uint32_t f_up_n = 0, f_up_kb = 0, c_up_n = 0, c_up_kb = 0;
    for (size_t k = 0; k < b->n_bos - 1; k++) {
        if (b->bo_up_kind[k] == 1) {
            f_up_n++;
            f_up_kb += (uint32_t)(nx_bo_size(b->bos[k]) >> 10);
        } else if (b->bo_up_kind[k] == 2) {
            c_up_n++;
            c_up_kb += (uint32_t)(nx_bo_size(b->bos[k]) >> 10);
        }
    }
    g_nx_flush_reason = 0;
    char berr[256] = {};
    const uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint32_t handle = 0;
    uint64_t tl_seq = 0;
    if (outWait && b->dev->_renderTimeline) {
        tl_seq = ++b->dev->_renderTimelineSeq;
        sub.signal_timeline = b->dev->_renderTimeline;
        sub.signal_value = tl_seq;
    }
    __sync_synchronize();
    int r = nx_submit_async(b->dev->_dev, &sub, &handle, berr, sizeof(berr));
    const uint64_t t_sub_done = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (r != 0) {
        nx_render_batch_reset(b);
        nx_fail(err, [NSString stringWithFormat:@"NativeXe: render submit failed: %s", berr]);
        return r;
    }
    if (outWait) {
        outWait->dev = b->dev;
        outWait->slot = b->slot;
        outWait->batch_handle = handle;
        outWait->timeline_seq = tl_seq;
        outWait->draws = f_draws;
        outWait->bos = f_bos;
        outWait->reason = f_reason;
        outWait->fresh_up_n = f_up_n;
        outWait->fresh_up_kb = f_up_kb;
        outWait->cached_up_n = c_up_n;
        outWait->cached_up_kb = c_up_kb;
        outWait->urb_skip = f_urb_skip;
        outWait->urb_emit = f_urb_emit;
        outWait->lin_kpix = f_lin_kpix;
        outWait->tile_kpix = f_tile_kpix;
        outWait->copy_draws = f_copy_draws;
        outWait->copy_kpix = f_copy_kpix;
        outWait->copy_skips = f_copy_skips;
        outWait->direct_self_reads = f_direct_self_reads;
        outWait->rt_sc_draws = f_rt_sc_draws;
        outWait->rt_tot_draws = f_rt_tot_draws;
        strncpy(outWait->top_ps, f_top_ps, sizeof(outWait->top_ps) - 1);
        outWait->top_ps[sizeof(outWait->top_ps) - 1] = '\0';
        outWait->top_ps_kpix = f_top_kpix;
        outWait->top_ps_draws = f_top_draws;
        outWait->enc_us = f_enc_us;
        outWait->exec_us = exec_us;
        outWait->t0_ns = t0;
        outWait->submit_done_ns = t_sub_done;
        outWait->dbg_batch_dw = (uint32_t)n_dw;
        outWait->dbg_max_vc = b->dbg_max_vc;
        outWait->dbg_max_ic = b->dbg_max_ic;
        outWait->dbg_rt_w = b->dbg_rt_w;
        outWait->dbg_rt_h = b->dbg_rt_h;
        outWait->dbg_rt_fmt = b->dbg_rt_fmt;
        outWait->dbg_ds_fmt = b->dbg_ds_fmt;
        outWait->dbg_flags = b->dbg_flags;
        outWait->dbg_topo_mask = b->dbg_topo_mask;
        memcpy(outWait->dbg_last_vs, b->dbg_last_vs, sizeof(outWait->dbg_last_vs));
        memcpy(outWait->dbg_last_fs, b->dbg_last_fs, sizeof(outWait->dbg_last_fs));
        outWait->dbg_draw_n = b->dbg_draw_n;
        if (b->dbg_draw_n)
            memcpy(outWait->dbg_draws, b->dbg_draws,
                   b->dbg_draw_n * sizeof(outWait->dbg_draws[0]));
        outWait->valid = true;
        b->slot_held = false; /* 所有权转移给 _waitQueue，完成 GEM_WAIT 后释放槽位 */
        b->pending = 0;
    } else {
        const uint32_t f_max_vc = b->dbg_max_vc, f_max_ic = b->dbg_max_ic;
        const uint32_t f_rt_w = b->dbg_rt_w, f_rt_h = b->dbg_rt_h;
        const uint32_t f_rt_fmt = b->dbg_rt_fmt, f_ds_fmt = b->dbg_ds_fmt;
        const uint32_t f_dbg_flags = b->dbg_flags, f_topo_mask = b->dbg_topo_mask;
        char f_last_vs[32], f_last_fs[32];
        memcpy(f_last_vs, b->dbg_last_vs, sizeof(f_last_vs));
        memcpy(f_last_fs, b->dbg_last_fs, sizeof(f_last_fs));
        uint64_t wait_us = 0;
        r = nx_wait_handle(b->dev->_dev, handle, &wait_us, berr, sizeof(berr));
        const uint64_t dt_us = (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0) / 1000ull;
        nx_batch_metrics m = { f_draws, f_bos, f_reason, f_up_n, f_up_kb, c_up_n, c_up_kb,
                               f_urb_skip, f_urb_emit, f_lin_kpix, f_tile_kpix,
                               f_copy_draws, f_copy_kpix, f_copy_skips, f_direct_self_reads,
                               f_rt_sc_draws, f_rt_tot_draws,
                               f_top_ps, f_top_kpix, f_top_draws,
                               dt_us, f_enc_us, exec_us, 0, wait_us };
        nx_record_batch_stat(m);
        nx_render_batch_reset(b);
        if (r != 0) {
            nx_oslog_msg("hang-render-dump(sync): draws=%u bos=%u dw=%zu top=%s last=%s/%s rt=%ux%u(fmt=%u) ds=%u max_vc=%u max_ic=%u flags=0x%x topo=0x%x r=%u",
                         f_draws, f_bos, n_dw, f_top_ps, f_last_vs, f_last_fs,
                         f_rt_w, f_rt_h, f_rt_fmt, f_ds_fmt, f_max_vc, f_max_ic,
                         f_dbg_flags, f_topo_mask, f_reason);
            nx_fail(err, [NSString stringWithFormat:@"NativeXe: render wait failed: %s", berr]);
        }
    }
    return r;
}

int nx_render_async_wait_complete(const nx_render_async_wait *w, NSError **err)
{
    if (!w || !w->valid || !w->dev)
        return 0;
    char berr[256] = {};
    uint64_t wait_us = 0;
    const uint64_t t_wstart = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    const uint64_t q_us = t_wstart > w->submit_done_ns ? (t_wstart - w->submit_done_ns) / 1000ull : 0;
    int r = (w->timeline_seq && w->dev->_renderTimeline)
        ? nx_timeline_wait(w->dev->_dev, w->dev->_renderTimeline, w->timeline_seq,
                           5000000000ull, &wait_us, berr, sizeof(berr))
        : nx_wait_handle(w->dev->_dev, w->batch_handle, &wait_us, berr, sizeof(berr));
    const uint64_t dt_us = (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - w->t0_ns) / 1000ull;
    dispatch_semaphore_signal(w->dev->_renderSlotFree[w->slot]);
    nx_batch_metrics m = { w->draws, w->bos, w->reason, w->fresh_up_n, w->fresh_up_kb,
                           w->cached_up_n, w->cached_up_kb, w->urb_skip, w->urb_emit,
                           w->lin_kpix, w->tile_kpix, w->copy_draws, w->copy_kpix, w->copy_skips,
                           w->direct_self_reads, w->rt_sc_draws, w->rt_tot_draws,
                           w->top_ps, w->top_ps_kpix, w->top_ps_draws,
                           dt_us, w->enc_us, w->exec_us, q_us, wait_us };
    nx_record_batch_stat(m);
    if (r != 0) {
        nx_oslog_msg("hang-render-dump: seq=%llu draws=%u bos=%u dw=%u top=%s last=%s/%s rt=%ux%u(fmt=%u) ds=%u max_vc=%u max_ic=%u flags=0x%x topo=0x%x r=%u",
                     (unsigned long long)w->timeline_seq, w->draws, w->bos, w->dbg_batch_dw,
                     w->top_ps, w->dbg_last_vs, w->dbg_last_fs,
                     w->dbg_rt_w, w->dbg_rt_h, w->dbg_rt_fmt, w->dbg_ds_fmt,
                     w->dbg_max_vc, w->dbg_max_ic, w->dbg_flags, w->dbg_topo_mask, w->reason);
        auto log_draw = [&](uint32_t di) {
            if (di >= w->dbg_draw_n || di >= 256u)
                return;
            const auto &dr = w->dbg_draws[di];
            nx_oslog_msg("hang-draw[%u]: vsz=%u fsz=%u in=%u var=%u disp=0x%x vc=%u ic=%u idx=%u vb=%u rt=%ux%u(f%u) ds=f%u/0x%x tex=0x%x vcb=0x%x pcb=0x%x bf=0x%x",
                         di, dr.vs_size, dr.fs_size, dr.vs_in, dr.ps_var, dr.ps_disp,
                         dr.vc, dr.ic, dr.idx_sz, dr.vb_cnt,
                         dr.rt_w, dr.rt_h, dr.rt_fmt, dr.ds_fmt, dr.ds_bits,
                         dr.tex_mask, dr.vcb_mask, dr.pcb_mask, dr.batch_flags);
        };
        const uint32_t head_n = w->dbg_draw_n < 8u ? w->dbg_draw_n : 8u;
        for (uint32_t di = 0; di < head_n; di++)
            log_draw(di);
        if (w->dbg_draw_n > head_n) {
            const uint32_t lo = w->dbg_draw_n > head_n + 4u ? (w->dbg_draw_n - 4u) : head_n;
            for (uint32_t di = lo; di < w->dbg_draw_n; di++)
                log_draw(di);
        }
        nx_fail(err, [NSString stringWithFormat:@"NativeXe: render wait failed: %s", berr]);
    }
    return r;
}

int nx_render_batch_flush(nx_render_batch *b, NSError **err)
{
    return nx_render_batch_flush_async(b, NULL, err);
}

- (int)nx_executeWithError:(NSError **)err
{
    nx_render_batch b = {};
    int r = nx_render_batch_begin(_device, &b, err);
    if (r != 0)
        return r;
    r = [self nx_executeWithBatch:&b error:err];
    if (r == 0)
        r = nx_render_batch_flush(&b, err);
    nx_render_batch_end(&b);
    return r;
}

- (int)nx_executeWithBatch:(nx_render_batch *)batch error:(NSError **)err
{
    if (!_device || !_device->_dev || !_colorTexture || !_colorTexture->_bo) {
        nx_fail(err, @"NativeXe: render encoder has no color texture/device");
        return -EINVAL;
    }
    const MTLPixelFormat colorFmt = _colorTexture->_pixelFormat;
    if (!nx_mtl_format_renderable(colorFmt)) {
        nx_fail(err, @"NativeXe: unsupported render target pixel format");
        return -ENOTSUP;
    }

    NXDevice *dev = _device;
    nx_cmd_render_target rt = {};
    rt.addr = nx_bo_gpu_addr(_colorTexture->_bo);
    rt.width = (uint32_t)_colorTexture->_width;
    rt.height = (uint32_t)_colorTexture->_height;
    rt.pitch = (uint32_t)_colorTexture->_bytesPerRow;
    rt.format = nx_render_cmd_format(colorFmt);
    rt.mocs = 0;
    rt.levels = (uint32_t)_colorTexture.mipmapLevelCount;
    rt.tiled = _colorTexture->_tiled ? 1u : 0u;
    rt.samples = (uint32_t)_colorTexture.sampleCount;
    if (_colorTexture->_buffer || _colorTexture->_bufferOffset) {
        rt.offset = _colorTexture->_bufferOffset;
        rt.buffer_size = nx_bo_size(_colorTexture->_bo);
    }
    if (_colorLevel) {
        /* WindowServer/QuartzCore 会按 render pass 的 level 渲染到 2D 纹理的 mip 级
         * （如 blur/downsample 链）；按 ISL linear mip 布局取该级的尺寸/行距/偏移。 */
        if (_colorTexture->_buffer || _colorLevel >= _colorTexture.mipmapLevelCount) {
            nx_fail(err, @"NativeXe: invalid render target mip level");
            return -EINVAL;
        }
        const nx_cmd_texture_level &lv = _colorTexture->_levels[_colorLevel];
        if (!lv.width || !lv.height || !lv.pitch || !lv.offset) {
            nx_fail(err, @"NativeXe: missing render target mip level layout");
            return -EINVAL;
        }
        rt.width = lv.width;
        rt.height = lv.height;
        rt.pitch = lv.pitch;
        rt.offset = lv.offset;
        rt.buffer_size = nx_bo_size(_colorTexture->_bo);
        rt.levels = 1;
    }

    const MTLPixelFormat passDepthFmt = _depthTexture ? _depthTexture->_pixelFormat
                                                      : MTLPixelFormatInvalid;
    MTLPixelFormat passStencilFmt = MTLPixelFormatInvalid;
    if (passDepthFmt == MTLPixelFormatDepth32Float_Stencil8 ||
        passDepthFmt == MTLPixelFormatDepth24Unorm_Stencil8) {
        passStencilFmt = passDepthFmt;
    } else if (_stencilTexture) {
        passStencilFmt = _stencilTexture->_pixelFormat;
    }
    const bool hasDepth = _depthTexture != nil;
    const bool hasStencil = passStencilFmt != MTLPixelFormatInvalid;
    nx_bo *depthBo = hasDepth ? _depthTexture->_bo : NULL;
    nx_bo *stencilBo = NULL;
    if (hasStencil) {
        if (passDepthFmt == MTLPixelFormatDepth32Float_Stencil8 ||
            passDepthFmt == MTLPixelFormatDepth24Unorm_Stencil8)
            stencilBo = _depthTexture->_stencil_bo;
        else
            stencilBo = _stencilTexture->_stencil_bo ? _stencilTexture->_stencil_bo
                                                     : _stencilTexture->_bo;
    }
    const uint32_t dsFormat = nx_render_ds_format(passDepthFmt, passStencilFmt);
    if ((hasDepth && !depthBo) || (hasStencil && !stencilBo) ||
        ((hasDepth || hasStencil) && !dsFormat)) {
        nx_fail(err, @"NativeXe: invalid depth/stencil attachments");
        return -EINVAL;
    }

    const bool clearColor = _loadAction == MTLLoadActionClear;
    const bool hasRT1 = _colorTexture1 && _colorTexture1->_bo &&
                        nx_mtl_format_renderable(_colorTexture1->_pixelFormat);
    nx_cmd_render_target rt1 = {};
    if (hasRT1) {
        rt1.addr = nx_bo_gpu_addr(_colorTexture1->_bo);
        rt1.width = (uint32_t)_colorTexture1->_width;
        rt1.height = (uint32_t)_colorTexture1->_height;
        rt1.pitch = (uint32_t)_colorTexture1->_bytesPerRow;
        rt1.format = nx_render_cmd_format(_colorTexture1->_pixelFormat);
        rt1.mocs = 0;
        rt1.levels = (uint32_t)_colorTexture1.mipmapLevelCount;
        rt1.tiled = _colorTexture1->_tiled ? 1u : 0u;
        if (_colorTexture1->_buffer || _colorTexture1->_bufferOffset) {
            rt1.offset = _colorTexture1->_bufferOffset;
            rt1.buffer_size = nx_bo_size(_colorTexture1->_bo);
        }
        if (_colorLevel1 && !_colorTexture1->_buffer && _colorLevel1 < _colorTexture1.mipmapLevelCount) {
            const nx_cmd_texture_level &lv1 = _colorTexture1->_levels[_colorLevel1];
            if (lv1.width && lv1.height && lv1.pitch && lv1.offset) {
                rt1.width = lv1.width;
                rt1.height = lv1.height;
                rt1.pitch = lv1.pitch;
                rt1.offset = lv1.offset;
                rt1.buffer_size = nx_bo_size(_colorTexture1->_bo);
                rt1.levels = 1;
            }
        }
    }
    const bool clearColor1 = hasRT1 && _loadAction1 == MTLLoadActionClear;
    bool hasRTExtra[NX_MAX_COLOR_TARGETS] = {};
    nx_cmd_render_target rtExtra[NX_MAX_COLOR_TARGETS] = {};
    for (NSUInteger ci = 2; ci < NX_MAX_COLOR_TARGETS; ci++) {
        NXTexture *ct = _colorTextureExtra[ci];
        if (!ct || !ct->_bo || !nx_mtl_format_renderable(ct->_pixelFormat))
            continue;
        hasRTExtra[ci] = true;
        nx_cmd_render_target &rti = rtExtra[ci];
        rti.addr = nx_bo_gpu_addr(ct->_bo);
        rti.width = (uint32_t)ct->_width;
        rti.height = (uint32_t)ct->_height;
        rti.pitch = (uint32_t)ct->_bytesPerRow;
        rti.format = nx_render_cmd_format(ct->_pixelFormat);
        rti.mocs = 0;
        rti.levels = (uint32_t)ct.mipmapLevelCount;
        rti.tiled = ct->_tiled ? 1u : 0u;
        if (ct->_buffer || ct->_bufferOffset) {
            rti.offset = ct->_bufferOffset;
            rti.buffer_size = nx_bo_size(ct->_bo);
        }
        const NSUInteger lvIdx = _colorLevelExtra[ci];
        if (lvIdx && !ct->_buffer && lvIdx < ct.mipmapLevelCount) {
            const nx_cmd_texture_level &lvi = ct->_levels[lvIdx];
            if (lvi.width && lvi.height && lvi.pitch && lvi.offset) {
                rti.width = lvi.width;
                rti.height = lvi.height;
                rti.pitch = lvi.pitch;
                rti.offset = lvi.offset;
                rti.buffer_size = nx_bo_size(ct->_bo);
                rti.levels = 1;
            }
        }
    }
    const bool clearDepth = hasDepth && _depthLoadAction == MTLLoadActionClear;
    const bool clearStencil = hasStencil && _stencilLoadAction == MTLLoadActionClear;
    float clearDepthValue = (float)_clearDepth;
    if (clearDepth) {
        if (clearDepthValue != clearDepthValue) {
            nx_fail(err, @"NativeXe: invalid depth clear value");
            return -EINVAL;
        }
        if (clearDepthValue < 0.0f) clearDepthValue = 0.0f;
        if (clearDepthValue > 1.0f) clearDepthValue = 1.0f;
    }
    const uint8_t clearStencilValue = (uint8_t)(_clearStencil & 0xffu);

    int ret = 0;

    struct Job {
        __unsafe_unretained NXRenderPipelineState *ps;
        uint32_t x, y, w, h;
        BOOL have_float_vp;
        float vp_x, vp_y, vp_w, vp_h, vp_znear, vp_zfar;
        uint32_t vertex_count, instance_count, first_vertex;
        uint32_t vertex_buffer_count;
        __unsafe_unretained NXBuffer *vertex_buffers[NX_CMD_MAX_VERTEX_BUFFERS];
        NSUInteger vertex_offsets[NX_CMD_MAX_VERTEX_BUFFERS];
        __unsafe_unretained NXTexture *textures[NX_MAX_RENDER_TEXTURES];
        __unsafe_unretained NXTexture *vs_textures[NX_MAX_RENDER_TEXTURES];
        bool reads_target;
        bool direct_self_read;
        bool target_txf_only;
        bool writes_rt1;
        bool reads_rt1;
        __unsafe_unretained NXSamplerState *samplers[NX_MAX_RENDER_SAMPLERS];
        __unsafe_unretained NXSamplerState *vs_samplers[NX_MAX_RENDER_SAMPLERS];
        const nx_mtl_draw *draw;
        __unsafe_unretained NXDepthStencilState *depth_state;
        uint8_t stencil_ref_front, stencil_ref_back;
        BOOL scissor_enable;
        MTLScissorRect scissor;
        BOOL bounds_enable;
        float bounds_min, bounds_max;
        BOOL clear_write_depth, clear_write_stencil;
        uint8_t clear_stencil;
        float clear_color[4];
        float clear_depth;
        BOOL barrier_before;
        BOOL tex_barrier_before;
        uint8_t clear_rt_idx; /* 0 = normal draw / RT0+DS clear, 1..7 = extra RT clear */
    };
    Job stackJobs[72];
    struct HeapJobsGuard {
        Job *ptr = nullptr;
        ~HeapJobsGuard() { free(ptr); }
    } heapJobsGuard;
    Job *jobs = stackJobs;
    if (_numDraws + NX_MAX_COLOR_TARGETS > 72u) {
        heapJobsGuard.ptr = static_cast<Job *>(calloc((size_t)_numDraws + NX_MAX_COLOR_TARGETS, sizeof(Job)));
        if (!heapJobsGuard.ptr) {
            nx_fail(err, @"NativeXe: out of memory for render jobs");
            return -ENOMEM;
        }
        jobs = heapJobsGuard.ptr;
    }
    unsigned njobs = 0;
    NXTexture *targetSnapshot = nil;

    if (clearColor || clearDepth || clearStencil) {
        NXRenderPipelineState *cps = [dev nx_clearPipelineWithColorFormat:colorFmt
                                                               writeColor:clearColor
                                                                    color:_clearColor
                                                              depthFormat:passDepthFmt
                                                               writeDepth:clearDepth
                                                               clearDepth:clearDepthValue
                                                            stencilFormat:passStencilFmt
                                                             writeStencil:clearStencil
                                                           clearStencil:clearStencilValue
                                                                    error:err];
        if (!cps)
            return -EINVAL;
        Job clearJob{};
        clearJob.ps = cps;
        clearJob.w = rt.width;
        clearJob.h = rt.height;
        clearJob.vertex_count = 3;
        clearJob.instance_count = 1;
        clearJob.clear_write_depth = clearDepth;
        clearJob.clear_write_stencil = clearStencil;
        clearJob.clear_stencil = clearStencilValue;
        clearJob.clear_color[0] = (float)_clearColor.red;
        clearJob.clear_color[1] = (float)_clearColor.green;
        clearJob.clear_color[2] = (float)_clearColor.blue;
        clearJob.clear_color[3] = (float)_clearColor.alpha;
        clearJob.clear_depth = clearDepthValue;
        jobs[njobs++] = clearJob;
    }
    for (NSUInteger ci = 1; ci < NX_MAX_COLOR_TARGETS; ci++) {
        const bool isRT1 = (ci == 1);
        const bool hasC = isRT1 ? hasRT1 : hasRTExtra[ci];
        const MTLLoadAction la = isRT1 ? _loadAction1 : _loadActionExtra[ci];
        if (!hasC || la != MTLLoadActionClear)
            continue;
        NXTexture *ct = isRT1 ? _colorTexture1 : _colorTextureExtra[ci];
        const MTLClearColor cc = isRT1 ? _clearColor1 : _clearColorExtra[ci];
        const nx_cmd_render_target &crt = isRT1 ? rt1 : rtExtra[ci];
        NXRenderPipelineState *cpsi = [dev nx_clearPipelineWithColorFormat:ct->_pixelFormat
                                                                writeColor:YES
                                                                     color:cc
                                                               depthFormat:MTLPixelFormatInvalid
                                                                writeDepth:NO
                                                                clearDepth:0.0f
                                                             stencilFormat:MTLPixelFormatInvalid
                                                              writeStencil:NO
                                                              clearStencil:0
                                                                     error:err];
        if (!cpsi)
            return -EINVAL;
        Job clearJobI{};
        clearJobI.ps = cpsi;
        clearJobI.w = crt.width;
        clearJobI.h = crt.height;
        clearJobI.vertex_count = 3;
        clearJobI.instance_count = 1;
        clearJobI.clear_rt_idx = (uint8_t)ci;
        clearJobI.clear_color[0] = (float)cc.red;
        clearJobI.clear_color[1] = (float)cc.green;
        clearJobI.clear_color[2] = (float)cc.blue;
        clearJobI.clear_color[3] = (float)cc.alpha;
        jobs[njobs++] = clearJobI;
    }

    auto direct_self_read_enabled = []() -> bool {
        static std::atomic<uint64_t> s_last{0};
        static std::atomic<int> s_on{1};
        const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        uint64_t prev = s_last.load(std::memory_order_relaxed);
        if (now - prev > 1000000000ull &&
            s_last.compare_exchange_strong(prev, now, std::memory_order_relaxed)) {
            s_on.store(access("/Library/XeGfx/nodirectselfread", F_OK) != 0 ? 1 : 0, std::memory_order_relaxed);
        }
        return s_on.load(std::memory_order_relaxed) != 0;
    };
    const bool useDirectSelfRead = direct_self_read_enabled() &&
                                   _colorLevel == 0 && _colorTexture.mipmapLevelCount == 1;

    for (unsigned i = 0; i < _numDraws; i++) {
        const nx_mtl_draw &dr = _draws[i];
        NXRenderPipelineState *ps = dr.pipeline;
        if (!ps || ps->_device != dev || ps->_pixelFormat != colorFmt) {
            nx_fail(err, [NSString stringWithFormat:
                @"NativeXe: draw pipeline must match the device and color attachment format (ps=%p devMatch=%d psFmt=%lu colorFmt=%lu)",
                ps, ps ? (ps->_device == dev) : 0,
                ps ? (unsigned long)ps->_pixelFormat : 0ul, (unsigned long)colorFmt]);
            return -EINVAL;
        }
        if (ps->_pixelFormat1 != MTLPixelFormatInvalid &&
            (!hasRT1 || ps->_pixelFormat1 != _colorTexture1->_pixelFormat)) {
            nx_fail(err, @"NativeXe: draw pipeline color[1] format does not match render pass attachment 1");
            return -EINVAL;
        }
        for (NSUInteger ci = 2; ci < NX_MAX_COLOR_TARGETS; ci++) {
            if (ps->_pixelFormatExtra[ci] != MTLPixelFormatInvalid &&
                (!hasRTExtra[ci] || ps->_pixelFormatExtra[ci] != _colorTextureExtra[ci]->_pixelFormat)) {
                nx_fail(err, [NSString stringWithFormat:
                    @"NativeXe: draw pipeline color[%lu] format does not match render pass attachment %lu",
                    (unsigned long)ci, (unsigned long)ci]);
                return -EINVAL;
            }
        }
        const bool depthMatch = (ps->_depthFormat == passDepthFmt) ||
                                (ps->_depthFormat == MTLPixelFormatInvalid && !_depthTexture);
        const bool stencilMatch = (ps->_stencilFormat == passStencilFmt) ||
                                  (ps->_stencilFormat == MTLPixelFormatInvalid && !_stencilTexture);
        if (!depthMatch || !stencilMatch) {
            nx_fail(err, @"NativeXe: draw pipeline depth/stencil attachment format does not match the render pass");
            return -EINVAL;
        }
        const bool isIndirect = (dr.indirectBuffer != nil);
        if (!isIndirect && (dr.vertexCount == 0 || dr.instanceCount == 0))
            continue;   /* Metal 的零顶点/零实例 draw 是 no-op */
        if (!(dr.primitiveType == MTLPrimitiveTypeTriangle ||
              dr.primitiveType == MTLPrimitiveTypeTriangleStrip ||
              dr.primitiveType == MTLPrimitiveTypeLine ||
              dr.primitiveType == MTLPrimitiveTypeLineStrip ||
              dr.primitiveType == MTLPrimitiveTypePoint) ||
            (!isIndirect &&
             (dr.vertexStart > UINT32_MAX || dr.vertexCount > UINT32_MAX ||
              dr.vertexStart > UINT32_MAX - (dr.vertexCount - 1) ||
              dr.instanceCount > UINT32_MAX || dr.baseInstance > UINT32_MAX ||
              dr.baseInstance > UINT32_MAX - (dr.instanceCount - 1) ||
              dr.baseVertex < INT32_MIN || dr.baseVertex > INT32_MAX))) {
            nx_fail(err, [NSString stringWithFormat:
                @"NativeXe: unsupported draw parameters (prim=%d vstart=%u vcount=%u icount=%u binst=%u bvert=%d)",
                (int)dr.primitiveType, (unsigned)dr.vertexStart, (unsigned)dr.vertexCount,
                (unsigned)dr.instanceCount, (unsigned)dr.baseInstance, (int)dr.baseVertex]);
            return -ENOTSUP;
        }
        if (isIndirect) {
            const NSUInteger argSize = dr.indexed ? 20 : 16;
            if ((dr.indirectOffset & 3) != 0 || dr.indirectOffset > dr.indirectBuffer->_length ||
                argSize > dr.indirectBuffer->_length - dr.indirectOffset) {
                nx_fail(err, @"NativeXe: invalid indirect draw buffer alignment or range");
                return -EINVAL;
            }
        }
        if (dr.depthState && dr.depthState->_device != dev) {
            nx_fail(err, @"NativeXe: depth/stencil state belongs to another device");
            return -EINVAL;
        }
        if (dr.depthBoundsEnable &&
            (!hasDepth || !(dr.depthMinBound >= 0.0f) || !(dr.depthMaxBound <= 1.0f) ||
             !(dr.depthMinBound <= dr.depthMaxBound))) {
            nx_fail(err, @"NativeXe: invalid depth test bounds or missing depth attachment");
            return -EINVAL;
        }
        if (dr.indexed) {
            NXBuffer *indices = dr.indexBuffer;
            if (!indices || !dr.indexSize || (dr.indexOffset % dr.indexSize) ||
                dr.indexOffset > indices->_length ||
                (isIndirect && dr.indexOffset == indices->_length) ||
                (!isIndirect &&
                 (dr.vertexCount > (indices->_length - dr.indexOffset) / dr.indexSize ||
                  dr.vertexCount > UINT32_MAX / dr.indexSize))) {
                nx_fail(err, @"NativeXe: invalid index buffer, type, alignment or range");
                return -EINVAL;
            }
        }
        if ([ps nx_compileWithError:err] != 0)
            return -EINVAL;
        if (!nx_validate_render_constants(ps->_vs_bin, dr.vertexBuffers, @"vertex",
                                          ps->_vertexFunction->_name, ps->_fragmentFunction->_name, err) ||
            !nx_validate_render_constants(ps->_fs_bin, dr.fragmentBuffers, @"fragment",
                                          ps->_vertexFunction->_name, ps->_fragmentFunction->_name, err))
            return -EINVAL;
        NXBuffer *vbPtrs[NX_CMD_MAX_VERTEX_BUFFERS] = {};
        NSUInteger vbOffsets[NX_CMD_MAX_VERTEX_BUFFERS] = {};
        for (uint32_t bi = 0; bi < ps->_vertexBufferCount; bi++) {
            const NSUInteger metalIdx = ps->_vertexBufferMetalIndices[bi];
            const nx_mtl_buffer_binding &vertexBinding = dr.vertexBuffers[metalIdx];
            NXBuffer *vertex = vertexBinding.buffer;
            if (!vertex || vertexBinding.offset >= vertex->_length ||
                vertex->_length - vertexBinding.offset > UINT32_MAX) {
                nx_fail(err, [NSString stringWithFormat:
                    @"NativeXe: missing or invalid vertex buffer at index %lu",
                    (unsigned long)metalIdx]);
                return -EINVAL;
            }
            vbPtrs[bi] = vertex;
            vbOffsets[bi] = vertexBinding.offset;
        }
        bool readsTarget = false;
        bool allTargetSelfPixel = true;
        bool allTargetTxfOnly = true;
        for (unsigned slot = 0; slot < ps->_fsTexHi; slot++) {
            if (!ps->_fs_bin.texture_bti[slot])
                continue;
            NXTexture *texture = dr.fragmentTextures[slot];
            const bool fmt_ok = texture &&
                (nx_mtl_format_supported(texture->_pixelFormat) ||
                 nx_render_depth_sampled_format(texture->_pixelFormat) != 0);
            const unsigned dimension = ps->_fs_bin.texture_dimension[slot];
            const bool type_ok = texture &&
                ((dimension == 1 && texture->_textureType == MTLTextureType1DArray &&
                  texture->_pixelFormat == MTLPixelFormatR32Float) ||
                 (dimension == 2 && (texture->_textureType == MTLTextureType2D ||
                                     texture->_textureType == MTLTextureType2DMultisample)) ||
                 (dimension == 3 && texture->_textureType == MTLTextureType3D) ||
                 (dimension == 4 && texture->_textureType == MTLTextureTypeCube) ||
                 (dimension == 5 && texture->_textureType == MTLTextureTypeTextureBuffer));
            const bool sharesTargetBuffer = texture && texture->_buffer && _colorTexture->_buffer &&
                texture->_bo == _colorTexture->_bo &&
                texture->_bufferOffset < _colorTexture->_bufferOffset + _colorTexture->_allocSize &&
                _colorTexture->_bufferOffset < texture->_bufferOffset + texture->_allocSize;
            const uint32_t tex_sid = (texture && texture->_surface) ? IOSurfaceGetID(texture->_surface) : 0;
            const uint32_t rt_sid = _colorTexture->_surface ? IOSurfaceGetID(_colorTexture->_surface) : 0;
            const bool aliasesTarget = sharesTargetBuffer || texture == _colorTexture ||
                (texture && texture->_surface && _colorTexture->_surface &&
                 (texture->_surface == _colorTexture->_surface ||
                  (tex_sid != 0 && tex_sid == rt_sid)));
            const bool same_geom = texture && texture->_pixelFormat == colorFmt &&
                texture->_width == _colorTexture->_width && texture->_height == _colorTexture->_height &&
                texture->_bytesPerRow == _colorTexture->_bytesPerRow;
            const bool canSnapshot = aliasesTarget && texture &&
                ((texture->_bo && _colorTexture->_bo && texture->_bo == _colorTexture->_bo) ||
                 (texture->_cpu && _colorTexture->_cpu && texture->_cpu == _colorTexture->_cpu)) &&
                same_geom &&
                (texture.mipmapLevelCount == 1 ||
                 (_colorLevel == 0 && texture == _colorTexture &&
                  texture.mipmapLevelCount == _colorTexture.mipmapLevelCount));
            /* 渲染到 mip 级时采样同一张纹理（blur/downsample 链读上一级）：测试层按完整
             * mip 链建 sampled surface state（基址为 level 0），无需快照。 */
            const bool self_mip_sample = aliasesTarget && texture == _colorTexture && _colorLevel > 0;
            if (!texture || !type_ok || !fmt_ok || (aliasesTarget && !canSnapshot && !self_mip_sample) ||
                !(texture->_usage == MTLTextureUsageUnknown ||
                  (texture->_usage & MTLTextureUsageShaderRead)) ||
                texture == _depthTexture || texture == _stencilTexture) {
                nx_fail(err, [NSString stringWithFormat:
                    @"NativeXe: missing or invalid fragment texture at index %u: present=%d expectedDim=%u type=%lu "
                     "format=%lu usage=0x%lx aliasesTarget=%d level=%lu mips=%lu %lux%lu",
                     slot, texture != nil, dimension,
                    (unsigned long)texture.textureType, (unsigned long)texture.pixelFormat,
                    (unsigned long)texture.usage, aliasesTarget, (unsigned long)_colorLevel,
                    (unsigned long)texture.mipmapLevelCount,
                    (unsigned long)texture.width, (unsigned long)texture.height]);
                return -EINVAL;
            }
            if (!self_mip_sample && aliasesTarget) {
                readsTarget = true;
                if (slot >= 64u || texture->_bo != _colorTexture->_bo ||
                    !(ps->_fsSelfPixelTexMask & (1ull << slot)))
                    allTargetSelfPixel = false;
                if (slot >= 64u || !(ps->_fsTxfOnlyTexMask & (1ull << slot)))
                    allTargetTxfOnly = false;
            }
        }
        for (unsigned slot = 0; slot < ps->_vsTexHi; slot++) {
            if (!ps->_vs_bin.texture_bti[slot])
                continue;
            NXTexture *texture = dr.vertexTextures[slot];
            const bool fmt_ok = texture &&
                (nx_mtl_format_supported(texture->_pixelFormat) ||
                 nx_render_depth_sampled_format(texture->_pixelFormat) != 0);
            const unsigned dimension = ps->_vs_bin.texture_dimension[slot];
            const bool type_ok = texture &&
                ((dimension == 1 && texture->_textureType == MTLTextureType1DArray &&
                  texture->_pixelFormat == MTLPixelFormatR32Float) ||
                 (dimension == 2 && (texture->_textureType == MTLTextureType2D ||
                                     texture->_textureType == MTLTextureType2DMultisample)) ||
                 (dimension == 3 && texture->_textureType == MTLTextureType3D) ||
                 (dimension == 4 && texture->_textureType == MTLTextureTypeCube) ||
                 (dimension == 5 && texture->_textureType == MTLTextureTypeTextureBuffer));
            if (!texture || !type_ok || !fmt_ok) {
                nx_fail(err, [NSString stringWithFormat:
                    @"NativeXe: missing or invalid vertex texture at index %u: present=%d expectedDim=%u type=%lu fmt=%lu",
                    slot, texture != nil, dimension,
                    (unsigned long)texture.textureType, (unsigned long)texture.pixelFormat]);
                return -EINVAL;
            }
        }
        for (unsigned slot = 0; slot < NX_MAX_RENDER_SAMPLERS; slot++) {
            if (!(ps->_fs_bin.sampler_used_mask & (1u << slot)) || ps->_inlineSamplers[slot].present)
                continue;
            NXSamplerState *sampler = dr.fragmentSamplers[slot];
            if (sampler && sampler->_device != dev) {
                nx_fail(err, [NSString stringWithFormat:
                    @"NativeXe: missing or invalid fragment sampler at index %u", slot]);
                return -EINVAL;
            }
        }
        double ox = 0.0, oy = 0.0, ow = (double)rt.width, oh = (double)rt.height;
        double zn = 0.0, zf = 1.0;
        if (dr.haveViewport) {
            ox = dr.viewport.originX;
            oy = dr.viewport.originY;
            ow = dr.viewport.width;
            oh = dr.viewport.height;
            zn = dr.viewport.znear;
            zf = dr.viewport.zfar;
            if (!isfinite(ox) || !isfinite(oy) || !isfinite(ow) || !isfinite(oh) ||
                !isfinite(zn) || !isfinite(zf)) {
                nx_fail(err, [NSString stringWithFormat:
                    @"NativeXe: invalid viewport (%.2f,%.2f %.2fx%.2f z=[%.2f,%.2f] rt=%ux%u)",
                    ox, oy, ow, oh, zn, zf, rt.width, rt.height]);
                return -EINVAL;
            }
        }
        /* 支持负高度/负宽度 viewport（如 AppleMetalOpenGLRenderer 用 originY=H, height=-H 做 Y-flip）。 */
        const double xlo = ow >= 0.0 ? ox : (ox + ow);
        const double xhi = ow >= 0.0 ? (ox + ow) : ox;
        const double ylo = oh >= 0.0 ? oy : (oy + oh);
        const double yhi = oh >= 0.0 ? (oy + oh) : oy;
        const double x0d = xlo < 0.0 ? 0.0 : xlo;
        const double y0d = ylo < 0.0 ? 0.0 : ylo;
        const double x1d = xhi > (double)rt.width ? (double)rt.width : xhi;
        const double y1d = yhi > (double)rt.height ? (double)rt.height : yhi;
        if (ow == 0.0 || oh == 0.0 || x1d <= x0d || y1d <= y0d)
            continue;
        uint32_t vx = (uint32_t)floor(x0d);
        uint32_t vy = (uint32_t)floor(y0d);
        uint32_t vx1 = (uint32_t)ceil(x1d);
        uint32_t vy1 = (uint32_t)ceil(y1d);
        if (vx >= rt.width || vy >= rt.height || vx1 <= vx || vy1 <= vy)
            continue;
        if (vx1 > rt.width) vx1 = rt.width;
        if (vy1 > rt.height) vy1 = rt.height;
        uint32_t vw = vx1 - vx;
        uint32_t vh = vy1 - vy;
        Job j{};
        j.ps = ps;
        j.x = vx; j.y = vy; j.w = vw; j.h = vh;
        j.have_float_vp = dr.haveViewport;
        j.vp_x = (float)ox; j.vp_y = (float)oy;
        j.vp_w = (float)ow; j.vp_h = (float)oh;
        j.vp_znear = (float)zn; j.vp_zfar = (float)zf;
        j.vertex_count = (uint32_t)dr.vertexCount;
        j.instance_count = (uint32_t)dr.instanceCount;
        j.first_vertex = (uint32_t)dr.vertexStart;
        j.vertex_buffer_count = ps->_vertexBufferCount;
        for (uint32_t bi = 0; bi < ps->_vertexBufferCount; bi++) {
            j.vertex_buffers[bi] = vbPtrs[bi];
            j.vertex_offsets[bi] = vbOffsets[bi];
        }
        const bool directSelfRead = readsTarget && allTargetSelfPixel && useDirectSelfRead;
        if (readsTarget && !directSelfRead && !targetSnapshot) {
            targetSnapshot = [dev nx_snapshotTextureForFormat:colorFmt
                                                        width:rt.width
                                                       height:rt.height
                                                       levels:_colorTexture.mipmapLevelCount];
            if (!targetSnapshot) {
                nx_fail(err, @"NativeXe: failed to allocate render-target snapshot");
                return -ENOMEM;
            }
            _snapshotUsed = targetSnapshot;
        }
        j.reads_target = readsTarget;
        j.direct_self_read = directSelfRead;
        j.target_txf_only = readsTarget && allTargetTxfOnly;
        j.writes_rt1 = hasRT1 && (ps->_fs_bin.ps.color_target_count >= 2);
        bool readsRT1 = false;
        const unsigned fsTexCopy = std::max<unsigned>(dr.fragTexHi, ps->_fsTexHi);
        for (unsigned slot = 0; slot < fsTexCopy; slot++) {
            NXTexture *tex = dr.fragmentTextures[slot];
            if (hasRT1 && ps->_fs_bin.texture_bti[slot] && tex && tex->_bo == _colorTexture1->_bo)
                readsRT1 = true;
            j.textures[slot] = readsTarget && !directSelfRead && tex &&
                                   ((tex->_bo && tex->_bo == _colorTexture->_bo) ||
                                    (tex->_cpu && tex->_cpu == _colorTexture->_cpu)) &&
                                   !(tex == _colorTexture && _colorLevel > 0)
                ? targetSnapshot : tex;
        }
        j.reads_rt1 = readsRT1;
        const unsigned vsTexCopy = std::max<unsigned>(dr.vertexTexHi, ps->_vsTexHi);
        for (unsigned slot = 0; slot < vsTexCopy; slot++)
            j.vs_textures[slot] = dr.vertexTextures[slot];
        for (unsigned slot = 0; slot < NX_MAX_RENDER_SAMPLERS; slot++) {
            j.samplers[slot] = dr.fragmentSamplers[slot];
            j.vs_samplers[slot] = dr.vertexSamplers[slot];
        }
        j.draw = &dr;
        j.depth_state = dr.depthState;
        j.scissor_enable = dr.haveScissor;
        j.scissor = dr.scissor;
        j.stencil_ref_front = dr.stencilRefFront;
        j.stencil_ref_back = dr.stencilRefBack;
        j.bounds_enable = dr.depthBoundsEnable;
        j.bounds_min = dr.depthMinBound;
        j.bounds_max = dr.depthMaxBound;
        j.barrier_before = dr.barrierBefore;
        j.tex_barrier_before = dr.texBarrierBefore;
        jobs[njobs++] = j;
    }

    if (!njobs)
        return 0;
    if (!batch || !batch->cb || batch->dev != dev) {
        nx_fail(err, @"NativeXe: invalid render batch");
        return -EINVAL;
    }
    nx_cmd_buf *cb = batch->cb;
    uint8_t *state_base_map = batch->state_base_map;
    const uint64_t state_base_addr = batch->state_base_addr;
    const uint32_t pci_device = dev->_devinfo.pci_device;
    const uint32_t urb_size_kb = dev->_urbSizeKb;
    /* gen125 PointertoPSBindingTable / PointertoVSBindingTable 仅编码偏移 bit [5..20]（2 MiB 窗口），
     * 故把 4 MiB（512 切片）状态池划分为 2 MiB 窗口；跨窗口时仅重发 SBA/BTPA，避免中途同步 flush。 */
    constexpr uint32_t kWinBytes = (2u << 20);
    constexpr uint32_t kSlicesPerWin = kWinBytes / NX_CMD_RENDER_SLICE_STRIDE;
    static_assert(kWinBytes % NX_CMD_RENDER_SLICE_STRIDE == 0, "state window not aligned to slice");
    static_assert((uint64_t)NX_RENDER_STATE_SLICES * NX_CMD_RENDER_SLICE_STRIDE % kWinBytes == 0,
                  "state pool must be multiple of 2 MiB window");
    auto apply_state_slice = [&](nx_cmd_state_mem &st, size_t slice_idx) {
        const uint32_t win = (uint32_t)(slice_idx / kSlicesPerWin);
        const uint32_t in_win = (uint32_t)(slice_idx % kSlicesPerWin);
        const uint32_t win_off = win * kWinBytes;
        const uint32_t in_off = in_win * NX_CMD_RENDER_SLICE_STRIDE;
        if (batch->sba_valid && batch->state_win != win)
            batch->sba_valid = false;
        batch->state_win = win;
        st.map = state_base_map + win_off + in_off;
        st.gpu_addr = state_base_addr + win_off + in_off;
        st.pool_gpu_addr = state_base_addr + win_off;
        st.pool_size = kWinBytes;
        st.pool_offset = in_off;
    };

    const uint64_t t_enc0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    auto add_batch_bo = [&](nx_bo *bo, bool writable, bool readable = true, uint32_t sid = 0, uint8_t up_kind = 0) {
        for (size_t k = 0; k < batch->n_bos; k++) {
            if (batch->bos[k] == bo) {
                if (writable)
                    batch->bo_writable[k] = 1;
                if (readable)
                    batch->bo_read[k] = 1;
                if (sid && !batch->bo_sid[k])
                    batch->bo_sid[k] = sid;
                if (up_kind && !batch->bo_up_kind[k])
                    batch->bo_up_kind[k] = up_kind;
                return;
            }
        }
        batch->bo_writable[batch->n_bos] = writable ? 1 : 0;
        batch->bo_read[batch->n_bos] = readable ? 1 : 0;
        batch->bo_up_kind[batch->n_bos] = up_kind;
        batch->bo_sid[batch->n_bos] = sid;
        batch->bos[batch->n_bos++] = bo;
    };
    auto flush_batch = [&](uint32_t reason) -> int {
        g_nx_flush_reason = reason;
        return nx_render_batch_flush(batch, err);
    };
    auto ensure_instr_range = [&](unsigned from_j, uint64_t vs_a, size_t vs_sz,
                                  uint64_t ps_a, size_t ps_sz) {
        const uint64_t vs_e = vs_a + vs_sz;
        const uint64_t ps_e = ps_a + ps_sz;
        const uint64_t cur_min = vs_a < ps_a ? vs_a : ps_a;
        const uint64_t cur_max = vs_e > ps_e ? vs_e : ps_e;
        if (batch->sba_valid && batch->instr_base && batch->instr_pages) {
            const uint64_t pend = batch->instr_base + (uint64_t)batch->instr_pages * 4096ull;
            if (cur_min >= batch->instr_base && cur_max <= pend)
                return;
        }
        uint64_t lo = cur_min;
        uint64_t hi = cur_max;
        if (NXRenderPipelineState *cps = _device->_copyPipeline) {
            if (cps->_vs_bo && cps->_fs_bo) {
                const uint64_t cva = nx_bo_gpu_addr(cps->_vs_bo), cve = cva + cps->_vs_bin.size;
                const uint64_t cpa = nx_bo_gpu_addr(cps->_fs_bo), cpe = cpa + cps->_fs_bin.size;
                const uint64_t clo = std::min(lo, std::min(cva, cpa));
                const uint64_t chi = std::max(hi, std::max(cve, cpe));
                if (chi - clo <= (2048ull << 20)) { lo = clo; hi = chi; }
            }
        }
        for (unsigned k = from_j; k < njobs; k++) {
            const NXRenderPipelineState *kp = jobs[k].ps;
            if (!kp || !kp->_vs_bo || !kp->_fs_bo)
                continue;
            const uint64_t kva = nx_bo_gpu_addr(kp->_vs_bo), kve = kva + kp->_vs_bin.size;
            const uint64_t kpa = nx_bo_gpu_addr(kp->_fs_bo), kpe = kpa + kp->_fs_bin.size;
            const uint64_t nlo = std::min(lo, std::min(kva, kpa));
            const uint64_t nhi = std::max(hi, std::max(kve, kpe));
            if (nhi - nlo <= (2048ull << 20)) { lo = nlo; hi = nhi; }
        }
        lo &= ~4095ull;
        batch->instr_base = lo;
        batch->instr_pages = (uint32_t)((hi - lo + 4095ull) / 4096ull);
        batch->sba_valid = false;
    };

    if (batch->pending && (batch->slice >= NX_RENDER_STATE_SLICES || batch->n_bos >= NX_RENDER_BATCH_MAX_BOS - 8)) {
        ret = flush_batch(batch->slice >= NX_RENDER_STATE_SLICES ? 2u : 1u);
        if (ret != 0)
            return ret;
    }
    const uint32_t color_sid = _colorTexture->_surface ? IOSurfaceGetID(_colorTexture->_surface) : 0;
    if (batch->pending) {
        auto bo_was_written = [&](nx_bo *bo, uint32_t sid = 0) -> bool {
            for (size_t k = 0; k < batch->n_bos; k++)
                if (batch->bo_writable[k] &&
                    (batch->bos[k] == bo || (sid != 0 && batch->bo_sid[k] == sid)))
                    return true;
            return false;
        };
        auto bo_was_read = [&](nx_bo *bo, uint32_t sid = 0) -> bool {
            for (size_t k = 0; k < batch->n_bos; k++)
                if (batch->bo_read[k] &&
                    (batch->bos[k] == bo || (sid != 0 && batch->bo_sid[k] == sid)))
                    return true;
            return false;
        };
        bool need_barrier = jobs[0].barrier_before || jobs[0].tex_barrier_before ||
                            bo_was_read(_colorTexture->_bo, color_sid) ||
                            (hasRT1 && (bo_was_read(_colorTexture1->_bo) || bo_was_written(_colorTexture1->_bo))) ||
                            (hasDepth && bo_was_read(depthBo)) ||
                            (hasStencil && bo_was_read(stencilBo));
        for (unsigned j = 0; j < njobs && !need_barrier; j++) {
            const Job &jb = jobs[j];
            if (jb.reads_target && bo_was_written(_colorTexture->_bo, color_sid))
                need_barrier = true;
            if (jb.reads_rt1 && bo_was_written(_colorTexture1->_bo))
                need_barrier = true;
            for (uint32_t bi = 0; bi < jb.vertex_buffer_count && !need_barrier; bi++) {
                if (jb.vertex_buffers[bi] && bo_was_written(jb.vertex_buffers[bi]->_bo))
                    need_barrier = true;
            }
            const unsigned barrierTexHi = jb.draw
                ? std::max<unsigned>(jb.draw->fragTexHi, jb.ps ? jb.ps->_fsTexHi : 0u)
                : (jb.ps ? jb.ps->_fsTexHi : NX_MAX_RENDER_TEXTURES);
            for (unsigned s = 0; s < barrierTexHi && !need_barrier; s++) {
                if (jb.textures[s]) {
                    const uint32_t tsid = jb.textures[s]->_surface ? IOSurfaceGetID(jb.textures[s]->_surface) : 0;
                    if (bo_was_written(jb.textures[s]->_bo, tsid))
                        need_barrier = true;
                }
            }
            if (!need_barrier && jb.draw) {
                if (jb.draw->indexed && jb.draw->indexBuffer && bo_was_written(jb.draw->indexBuffer->_bo))
                    need_barrier = true;
                if (jb.draw->indirectBuffer && bo_was_written(jb.draw->indirectBuffer->_bo))
                    need_barrier = true;
                for (unsigned s = 0; s < jb.draw->vertexBufHi && !need_barrier; s++) {
                    if (jb.draw->vertexBuffers[s].buffer && bo_was_written(jb.draw->vertexBuffers[s].buffer->_bo))
                        need_barrier = true;
                }
                for (unsigned s = 0; s < jb.draw->fragBufHi && !need_barrier; s++) {
                    if (jb.draw->fragmentBuffers[s].buffer && bo_was_written(jb.draw->fragmentBuffers[s].buffer->_bo))
                        need_barrier = true;
                }
            }
        }
        if (need_barrier) {
            if (nx_cmd_render_barrier(cb) != 0) {
                nx_fail(err, @"NativeXe: render encoder barrier failed");
                return -ENOMEM;
            }
        }
    }
    const uint8_t color_up_kind = _colorTexture->_surface
        ? (_colorTexture->_surfaceBO ? (_colorTexture->_surfaceBO->_isShmem ? 0u : 2u) : 1u) : 0u;
    if (_colorTexture->_buffer && _colorTexture->_buffer->_hostPtr)
        [_colorTexture->_buffer nx_syncFromHost:"rt"];
    add_batch_bo(_colorTexture->_bo, true, false, color_sid, color_up_kind);

    auto dirty_copy_enabled = []() -> bool {
        static uint64_t s_last = 0;
        static bool s_on = true;
        const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        if (now - s_last > 1000000000ull) {
            s_last = now;
            s_on = (access("/Library/XeGfx/nodirtycopy", F_OK) != 0);
        }
        return s_on;
    };
    auto dirty_list_enabled = []() -> bool {
        static uint64_t s_last = 0;
        static bool s_on = true;
        const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        if (now - s_last > 1000000000ull) {
            s_last = now;
            s_on = (access("/Library/XeGfx/nodirtylist", F_OK) != 0);
        }
        return s_on;
    };
    auto lazy_snap_enabled = []() -> bool {
        static uint64_t s_last = 0;
        static bool s_on = true;
        const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        if (now - s_last > 1000000000ull) {
            s_last = now;
            s_on = (access("/Library/XeGfx/nolazysnap", F_OK) != 0);
        }
        return s_on;
    };
    auto batch_snap_enabled = []() -> bool {
        static uint64_t s_last = 0;
        static bool s_on = true;
        const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        if (now - s_last > 1000000000ull) {
            s_last = now;
            s_on = (access("/Library/XeGfx/nobatchsnap", F_OK) != 0);
        }
        return s_on;
    };
    auto skip_vf_stall_enabled = []() -> bool {
        static std::atomic<uint64_t> s_last{0};
        static std::atomic<int> s_on{1};
        const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        uint64_t prev = s_last.load(std::memory_order_relaxed);
        if (now - prev > 1000000000ull &&
            s_last.compare_exchange_strong(prev, now, std::memory_order_relaxed)) {
            s_on.store(access("/Library/XeGfx/vfstall", F_OK) != 0 ? 1 : 0, std::memory_order_relaxed);
        }
        return s_on.load(std::memory_order_relaxed) != 0;
    };
    auto snap_coalesce_enabled = []() -> bool {
        static std::atomic<uint64_t> s_last{0};
        static std::atomic<int> s_on{1};
        const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        uint64_t prev = s_last.load(std::memory_order_relaxed);
        if (now - prev > 1000000000ull &&
            s_last.compare_exchange_strong(prev, now, std::memory_order_relaxed)) {
            s_on.store(access("/Library/XeGfx/nocoalesce", F_OK) != 0 ? 1 : 0, std::memory_order_relaxed);
        }
        return s_on.load(std::memory_order_relaxed) != 0;
    };
    const bool skipVfStall = skip_vf_stall_enabled();
    const bool useDirtyCopy = dirty_copy_enabled();
    const bool useDirtyList = useDirtyCopy && dirty_list_enabled();
    constexpr uint32_t kSnapTileShift = 6u; /* 64x64 像素瓦片 */
    constexpr uint32_t kSnapPad = 64u;      /* 允许读取目标自身周围 <= 64px 的滤镜/模糊 */
    const bool useLazySnap = useDirtyCopy && rt.width > 0 && rt.height > 0 &&
                             rt.width <= 4096u && rt.height <= 4096u &&
                             lazy_snap_enabled();
    const bool useBatchSnap = useLazySnap && batch_snap_enabled();
    const bool useSnapCoalesce = useLazySnap && snap_coalesce_enabled();
    uint8_t coalescedStack[72]{};
    struct HeapCoalesceGuard {
        uint8_t *ptr = nullptr;
        ~HeapCoalesceGuard() { free(ptr); }
    } heapCoalesceGuard;
    uint8_t *jobCoalesced = coalescedStack;
    if (useSnapCoalesce && njobs > 72) {
        heapCoalesceGuard.ptr = static_cast<uint8_t *>(calloc(njobs, 1));
        if (heapCoalesceGuard.ptr)
            jobCoalesced = heapCoalesceGuard.ptr;
    }
    const bool canCoalesceArray = useSnapCoalesce && (njobs <= 72 || heapCoalesceGuard.ptr != nullptr);
    auto job_clip_rect = [&](const Job &jb, uint32_t &ox0, uint32_t &oy0, uint32_t &ox1, uint32_t &oy1) -> bool {
        uint32_t x0 = jb.x, y0 = jb.y;
        uint32_t x1 = std::min<uint32_t>(rt.width, jb.x + jb.w);
        uint32_t y1 = std::min<uint32_t>(rt.height, jb.y + jb.h);
        if (jb.scissor_enable) {
            const uint32_t sx0 = (uint32_t)jb.scissor.x;
            const uint32_t sy0 = (uint32_t)jb.scissor.y;
            const uint32_t sx1 = (uint32_t)std::min<uint64_t>(rt.width, (uint64_t)jb.scissor.x + jb.scissor.width);
            const uint32_t sy1 = (uint32_t)std::min<uint64_t>(rt.height, (uint64_t)jb.scissor.y + jb.scissor.height);
            x0 = std::max(x0, sx0);
            y0 = std::max(y0, sy0);
            x1 = std::min(x1, sx1);
            y1 = std::min(y1, sy1);
        }
        ox0 = x0; oy0 = y0; ox1 = x1; oy1 = y1;
        return x1 > x0 && y1 > y0;
    };
    auto job_snap_pad = [&](const Job &jb) -> uint32_t {
        if (!useSnapCoalesce || !jb.ps)
            return kSnapPad;
        /* 目标别名槽本身仅走 txf（或全着色器无任何 sampler）无需 ±64px 模糊邻域，取 2px 保护边。 */
        if (jb.target_txf_only)
            return 2u;
        if (jb.ps->_fs_bin.sampler_used_mask == 0) {
            bool anyInline = false;
            for (unsigned s = 0; s < NX_MAX_RENDER_SAMPLERS; s++) {
                if (jb.ps->_inlineSamplers[s].present) { anyInline = true; break; }
            }
            if (!anyInline)
                return 2u;
        }
        return kSnapPad;
    };
    const uint32_t snapTilesX = useLazySnap ? ((rt.width + (1u << kSnapTileShift) - 1u) >> kSnapTileShift) : 0u;
    const uint32_t snapTilesY = useLazySnap ? ((rt.height + (1u << kSnapTileShift) - 1u) >> kSnapTileShift) : 0u;
    const uint32_t flushTilesX = (rt.width > 0 && rt.width <= 4096u) ? ((rt.width + (1u << kSnapTileShift) - 1u) >> kSnapTileShift) : 0u;
    const uint32_t flushTilesY = (rt.height > 0 && rt.height <= 4096u) ? ((rt.height + (1u << kSnapTileShift) - 1u) >> kSnapTileShift) : 0u;
    auto tile_mask = [](uint32_t tx0, uint32_t tx1) -> uint64_t {
        const uint32_t n = tx1 - tx0 + 1u;
        return (n >= 64u ? ~0ull : ((1ull << n) - 1ull)) << tx0;
    };
    int matchedSnapSlot = -1;
    if (useBatchSnap) {
        for (int si = 0; si < NX_BATCH_SNAP_SLOTS; si++) {
            auto &e = batch->snaps[si];
            if (e.valid && e.color_bo == _colorTexture->_bo &&
                e.color_sid == color_sid && e.color_level == _colorLevel &&
                e.w == rt.width && e.h == rt.height) {
                if (!targetSnapshot || e.tex_bo == targetSnapshot->_bo) {
                    matchedSnapSlot = si;
                } else {
                    e.valid = false; /* 同一 RT 换了不同 snapshot BO，作废旧条目 */
                }
                break;
            }
        }
    }
    const bool batchSnapHit = matchedSnapSlot >= 0;
    uint64_t dirtyRow[64]{};
    if (useLazySnap) {
        if (batchSnapHit) {
            memcpy(dirtyRow, batch->snaps[matchedSnapSlot].dirty, sizeof(dirtyRow));
        } else {
            const uint64_t fullRow = tile_mask(0, snapTilesX - 1u);
            for (uint32_t ty = 0; ty < snapTilesY; ty++)
                dirtyRow[ty] = fullRow;
        }
    }
    bool snapGpuSynced = false;
    bool snapCpuFallback = false;
    bool colorDirtySinceFlush = false;
    uint64_t flushDirtyRow[64]{};
    bool flushDirtyFull = false;
    auto clear_flush_dirty = [&]() {
        memset(flushDirtyRow, 0, sizeof(flushDirtyRow));
        flushDirtyFull = false;
        colorDirtySinceFlush = false;
    };
    auto mark_flush_dirty = [&](uint32_t rx0, uint32_t ry0, uint32_t rx1, uint32_t ry1) {
        if (rx1 <= rx0 || ry1 <= ry0)
            return;
        if (flushTilesX && flushTilesY) {
            const uint32_t tx0 = rx0 >> kSnapTileShift;
            const uint32_t tx1 = std::min<uint32_t>(flushTilesX - 1u, (rx1 - 1u) >> kSnapTileShift);
            const uint32_t ty0 = ry0 >> kSnapTileShift;
            const uint32_t ty1 = std::min<uint32_t>(flushTilesY - 1u, (ry1 - 1u) >> kSnapTileShift);
            const uint64_t m = tile_mask(tx0, tx1);
            for (uint32_t ty = ty0; ty <= ty1; ty++)
                flushDirtyRow[ty] |= m;
        } else {
            flushDirtyFull = true;
        }
        colorDirtySinceFlush = true;
    };
    auto flush_dirty_overlaps = [&](uint32_t rx0, uint32_t ry0, uint32_t rx1, uint32_t ry1) -> bool {
        if (!colorDirtySinceFlush)
            return false;
        if (flushDirtyFull || !flushTilesX || !flushTilesY)
            return true;
        if (rx1 <= rx0 || ry1 <= ry0)
            return false;
        const uint32_t tx0 = rx0 >> kSnapTileShift;
        const uint32_t tx1 = std::min<uint32_t>(flushTilesX - 1u, (rx1 - 1u) >> kSnapTileShift);
        const uint32_t ty0 = ry0 >> kSnapTileShift;
        const uint32_t ty1 = std::min<uint32_t>(flushTilesY - 1u, (ry1 - 1u) >> kSnapTileShift);
        const uint64_t m = tile_mask(tx0, tx1);
        for (uint32_t ty = ty0; ty <= ty1; ty++) {
            if (flushDirtyRow[ty] & m)
                return true;
        }
        return false;
    };
    const unsigned initialFlushes = batch->pending;
    (void)initialFlushes;
    nx_bo *lastSnapTexBo = batchSnapHit ? batch->snaps[matchedSnapSlot].tex_bo : NULL;
    bool snapValid = false;
    struct NxDirtyRect { uint32_t x0, y0, x1, y1; };
    struct NxTileRect { uint32_t tx0, ty0, tx1, ty1; };
    constexpr unsigned kMaxDirtyRects = 8;
    NxDirtyRect dirtyRects[kMaxDirtyRects]{};
    unsigned nDirty = 0;
    auto add_dirty_rect = [&](uint32_t rx0, uint32_t ry0, uint32_t rx1, uint32_t ry1) {
        if (rx1 <= rx0 || ry1 <= ry0)
            return;
        if (useLazySnap) {
            const uint32_t px0 = rx0 > 2u ? (rx0 - 2u) : 0u;
            const uint32_t py0 = ry0 > 2u ? (ry0 - 2u) : 0u;
            const uint32_t px1 = std::min<uint32_t>(rt.width, rx1 + 2u);
            const uint32_t py1 = std::min<uint32_t>(rt.height, ry1 + 2u);
            if (px1 > px0 && py1 > py0) {
                const uint32_t tx0 = px0 >> kSnapTileShift;
                const uint32_t tx1 = std::min<uint32_t>(snapTilesX - 1u, (px1 - 1u) >> kSnapTileShift);
                const uint32_t ty0 = py0 >> kSnapTileShift;
                const uint32_t ty1 = std::min<uint32_t>(snapTilesY - 1u, (py1 - 1u) >> kSnapTileShift);
                const uint64_t m = tile_mask(tx0, tx1);
                for (uint32_t ty = ty0; ty <= ty1; ty++)
                    dirtyRow[ty] |= m;
            }
            return;
        }
        if (!useDirtyList) {
            if (nDirty == 0) {
                dirtyRects[0] = { rx0, ry0, rx1, ry1 };
                nDirty = 1;
            } else {
                dirtyRects[0].x0 = std::min(dirtyRects[0].x0, rx0);
                dirtyRects[0].y0 = std::min(dirtyRects[0].y0, ry0);
                dirtyRects[0].x1 = std::max(dirtyRects[0].x1, rx1);
                dirtyRects[0].y1 = std::max(dirtyRects[0].y1, ry1);
            }
            return;
        }
        /* 若与已有脏区相交或相邻（<= 4px），直接合并。 */
        for (unsigned i = 0; i < nDirty; i++) {
            NxDirtyRect &r = dirtyRects[i];
            if (rx0 <= r.x1 + 4u && r.x0 <= rx1 + 4u &&
                ry0 <= r.y1 + 4u && r.y0 <= ry1 + 4u) {
                r.x0 = std::min(r.x0, rx0);
                r.y0 = std::min(r.y0, ry0);
                r.x1 = std::max(r.x1, rx1);
                r.y1 = std::max(r.y1, ry1);
                return;
            }
        }
        if (nDirty < kMaxDirtyRects) {
            dirtyRects[nDirty++] = { rx0, ry0, rx1, ry1 };
            return;
        }
        /* 已满：合并面积增量最小的一对（含新矩形）。 */
        auto rect_area = [](uint32_t x0, uint32_t y0, uint32_t x1, uint32_t y1) -> uint64_t {
            return (uint64_t)(x1 - x0) * (uint64_t)(y1 - y0);
        };
        uint64_t bestGrow = UINT64_MAX;
        int bestA = -1, bestB = -1;
        for (unsigned i = 0; i < nDirty; i++) {
            const uint32_t nx0 = std::min(dirtyRects[i].x0, rx0), ny0 = std::min(dirtyRects[i].y0, ry0);
            const uint32_t nx1 = std::max(dirtyRects[i].x1, rx1), ny1 = std::max(dirtyRects[i].y1, ry1);
            const uint64_t grow = rect_area(nx0, ny0, nx1, ny1) -
                                  rect_area(dirtyRects[i].x0, dirtyRects[i].y0, dirtyRects[i].x1, dirtyRects[i].y1) -
                                  rect_area(rx0, ry0, rx1, ry1);
            if (grow < bestGrow) { bestGrow = grow; bestA = (int)i; bestB = -1; }
            for (unsigned k = i + 1; k < nDirty; k++) {
                const uint32_t mx0 = std::min(dirtyRects[i].x0, dirtyRects[k].x0);
                const uint32_t my0 = std::min(dirtyRects[i].y0, dirtyRects[k].y0);
                const uint32_t mx1 = std::max(dirtyRects[i].x1, dirtyRects[k].x1);
                const uint32_t my1 = std::max(dirtyRects[i].y1, dirtyRects[k].y1);
                const uint64_t g2 = rect_area(mx0, my0, mx1, my1) -
                                    rect_area(dirtyRects[i].x0, dirtyRects[i].y0, dirtyRects[i].x1, dirtyRects[i].y1) -
                                    rect_area(dirtyRects[k].x0, dirtyRects[k].y0, dirtyRects[k].x1, dirtyRects[k].y1);
                if (g2 < bestGrow) { bestGrow = g2; bestA = (int)i; bestB = (int)k; }
            }
        }
        if (bestB < 0) {
            NxDirtyRect &r = dirtyRects[bestA];
            r.x0 = std::min(r.x0, rx0); r.y0 = std::min(r.y0, ry0);
            r.x1 = std::max(r.x1, rx1); r.y1 = std::max(r.y1, ry1);
        } else {
            NxDirtyRect &a = dirtyRects[bestA], &b = dirtyRects[bestB];
            a.x0 = std::min(a.x0, b.x0); a.y0 = std::min(a.y0, b.y0);
            a.x1 = std::max(a.x1, b.x1); a.y1 = std::max(a.y1, b.y1);
            dirtyRects[bestB] = { rx0, ry0, rx1, ry1 };
        }
    };

    uint32_t enc_max_vs_urb = 1u;
    for (unsigned k = 0; k < njobs; k++) {
        if (!jobs[k].ps)
            continue;
        const uint32_t u = jobs[k].ps->_vs_bin.vs.urb_entry_size
            ? jobs[k].ps->_vs_bin.vs.urb_entry_size : 1u;
        if (u > enc_max_vs_urb)
            enc_max_vs_urb = u;
    }

    bool has_prev_draw = false;
    struct PrevDrawGuard {
        nx_cmd_draw_3d *ptr = nullptr;
        ~PrevDrawGuard() { free(ptr); }
    } prevDrawGuard;
    if (njobs > 1)
        prevDrawGuard.ptr = static_cast<nx_cmd_draw_3d *>(calloc(1, sizeof(nx_cmd_draw_3d)));
    auto clear_prim_fields = [](nx_cmd_draw_3d &k) {
        k.state = nullptr;
        k.vertex_count = 0;
        k.instance_count = 0;
        k.base_instance = 0;
        k.first_vertex = 0;
        k.topology = 0;
        k.batch_flags = 0;
        k.indirect_addr = 0;
        k.indices.base_vertex = 0;
    };
    uint64_t prev_instr_base = 0;
    uint32_t prev_instr_pages = 0;
    uint32_t prev_batch_pending = 0;
    bool prev_end_no_stall = false;
    bool prev_ds_valid = false;
    uint32_t prev_ds_format = 0;
    uint64_t prev_ds_depth_addr = 0;
    uint64_t prev_ds_stencil_addr = 0;
    uint32_t prev_ds_w = 0, prev_ds_h = 0, prev_ds_samples = 0;
    bool prev_raster_disabled = false;

    for (unsigned j = 0; j < njobs && ret == 0; j++) {
        const Job &job = jobs[j];
        if (job.reads_target) {
            batch->rt_tot_draws++;
            if (job.scissor_enable)
                batch->rt_sc_draws++;
            if (job.direct_self_read) {
                /* 零拷贝原位自读（Attachment Feedback Loop / Metal textureBarrier 契约）：
                 * NIR 已证实所有别名 RT 纹理槽仅执行 2D txf(uint2(gl_FragCoord.xy), lod=0)，
                 * 无需分配 targetSnapshot 或发射 copyPs，仅当本次绘制裁剪区与未刷新的 RT 写瓦片
                 * 重叠时才发射最小 RT+Tile+CS_STALL + TexInv flush（对齐 Mesa iris_texture_barrier）。 */
                uint32_t dx0 = 0, dy0 = 0, dx1 = 0, dy1 = 0;
                const bool dHasClip = job_clip_rect(job, dx0, dy0, dx1, dy1);
                if (batch->pending && dHasClip && flush_dirty_overlaps(dx0, dy0, dx1, dy1)) {
                    ret = nx_cmd_render_color_flush(cb);
                    if (ret != 0) {
                        nx_fail(err, @"NativeXe: direct self-read color flush failed");
                        break;
                    }
                    clear_flush_dirty();
                }
                batch->direct_self_reads++;
            } else {
            const NSUInteger mipLevels = _colorTexture.mipmapLevelCount;
            /* 仅单级 RT 走 GPU 内批 copyPs；多级 mip 保持 CPU 精确拷贝。
             * 回归增量 dirty-rect copyPs（m3-fix48 已证明旧残影/闪烁/加深源于 64-draw 静默截断，
             * 非 dirty-rect）；可通过 /Library/XeGfx/nodirtycopy 1 秒热关退回全屏拷贝。 */
            const bool canGpuCopy = targetSnapshot &&
                mipLevels == 1 &&
                targetSnapshot.mipmapLevelCount == 1 &&
                _colorLevel == 0 &&
                colorFmt != MTLPixelFormatRG16Uint;
            NXRenderPipelineState *copyPs = canGpuCopy ? [dev nx_copyPipelineWithError:NULL] : nil;
            if (copyPs) {
                NxDirtyRect copyRects[kMaxDirtyRects]{};
                NxTileRect copyTiles[kMaxDirtyRects]{};
                unsigned nCopy = 0;
                bool doScissor = false;
                if (useLazySnap) {
                    if (canCoalesceArray && jobCoalesced[j]) {
                        /* 已被更早同背景前瞻快照合并覆盖且期间无像素重叠写：零拷贝、零刷新。 */
                        batch->copy_skips++;
                    } else {
                        /* 计算当前 reads_target 绘制实际需要同步的目标区域（viewport ∩ scissor ± pad）。 */
                        uint32_t nx0 = 0, ny0 = 0, nx1 = 0, ny1 = 0;
                        const bool hasClip = job_clip_rect(job, nx0, ny0, nx1, ny1);
                        uint64_t copyMask[64]{};
                        bool anyDirty = false;
                        if (hasClip) {
                            const uint32_t pad = job_snap_pad(job);
                            const uint32_t rx0 = nx0 > pad ? (nx0 - pad) : 0u;
                            const uint32_t ry0 = ny0 > pad ? (ny0 - pad) : 0u;
                            const uint32_t rx1 = std::min<uint32_t>(rt.width, nx1 + pad);
                            const uint32_t ry1 = std::min<uint32_t>(rt.height, ny1 + pad);
                            const uint32_t ntx0 = rx0 >> kSnapTileShift;
                            const uint32_t ntx1 = std::min<uint32_t>(snapTilesX - 1u, (rx1 - 1u) >> kSnapTileShift);
                            const uint32_t nty0 = ry0 >> kSnapTileShift;
                            const uint32_t nty1 = std::min<uint32_t>(snapTilesY - 1u, (ry1 - 1u) >> kSnapTileShift);
                            const uint64_t xMask = tile_mask(ntx0, ntx1);
                            for (uint32_t ty = nty0; ty <= nty1; ty++) {
                                const uint64_t m = dirtyRow[ty] & xMask;
                                if (m) {
                                    copyMask[ty] = m;
                                    anyDirty = true;
                                }
                            }
                            /* 像素级前瞻快照合并：若当前绘制需快照，向后扫描与 j..k-1 写矩形无任何像素重叠的
                             * 后续 reads_target 绘制，把它们所需的当前脏瓦片一并拷入 targetSnapshot，
                             * 将连续 N 次独立快照+2N 次管线停顿合并为 1 次快照+2 次刷新。 */
                            if (anyDirty && canCoalesceArray && j + 1u < njobs) {
                                constexpr unsigned kMaxLookahead = 64;
                                NxDirtyRect writtenAhead[kMaxLookahead]{};
                                unsigned nWritten = 0;
                                if (job.ps && job.ps->_blend.disable_mask != 0xf && !job.clear_rt_idx)
                                    writtenAhead[nWritten++] = { nx0, ny0, nx1, ny1 };
                                for (unsigned k = j + 1u; k < njobs && (k - j) <= kMaxLookahead; k++) {
                                    const Job &jk = jobs[k];
                                    if (jk.clear_rt_idx || jk.writes_rt1 || jk.barrier_before || jk.tex_barrier_before)
                                        break;
                                    uint32_t kx0 = 0, ky0 = 0, kx1 = 0, ky1 = 0;
                                    const bool kHasClip = job_clip_rect(jk, kx0, ky0, kx1, ky1);
                                    if (jk.reads_target && !jk.direct_self_read) {
                                        if (!kHasClip) {
                                            jobCoalesced[k] = 1;
                                            continue;
                                        }
                                        const uint32_t kpad = job_snap_pad(jk);
                                        const uint32_t krx0 = kx0 > kpad ? (kx0 - kpad) : 0u;
                                        const uint32_t kry0 = ky0 > kpad ? (ky0 - kpad) : 0u;
                                        const uint32_t krx1 = std::min<uint32_t>(rt.width, kx1 + kpad);
                                        const uint32_t kry1 = std::min<uint32_t>(rt.height, ky1 + kpad);
                                        bool overlaps = false;
                                        for (unsigned wi = 0; wi < nWritten; wi++) {
                                            const NxDirtyRect &w = writtenAhead[wi];
                                            if (krx0 < w.x1 && w.x0 < krx1 && kry0 < w.y1 && w.y0 < kry1) {
                                                overlaps = true;
                                                break;
                                            }
                                        }
                                        if (overlaps)
                                            break;
                                        jobCoalesced[k] = 1;
                                        const uint32_t ktx0 = krx0 >> kSnapTileShift;
                                        const uint32_t ktx1 = std::min<uint32_t>(snapTilesX - 1u, (krx1 - 1u) >> kSnapTileShift);
                                        const uint32_t kty0 = kry0 >> kSnapTileShift;
                                        const uint32_t kty1 = std::min<uint32_t>(snapTilesY - 1u, (kry1 - 1u) >> kSnapTileShift);
                                        const uint64_t kxMask = tile_mask(ktx0, ktx1);
                                        for (uint32_t ty = kty0; ty <= kty1; ty++)
                                            copyMask[ty] |= (dirtyRow[ty] & kxMask);
                                    }
                                    if (kHasClip && jk.ps && jk.ps->_blend.disable_mask != 0xf && !jk.clear_rt_idx) {
                                        if (nWritten >= kMaxLookahead)
                                            break;
                                        writtenAhead[nWritten++] = { kx0, ky0, kx1, ky1 };
                                    }
                                }
                            }
                            if (anyDirty) {
                                for (uint32_t ty = 0; ty < snapTilesY; ty++) {
                                    uint64_t rem = copyMask[ty];
                                    while (rem) {
                                        /* 按连续 bit run 切分，避免同行左右两端脏块合并后重拷整条空白横带。 */
                                        const uint32_t rtx0 = (uint32_t)__builtin_ctzll(rem);
                                        const uint64_t shifted = rem >> rtx0;
                                        const uint32_t runLen = (shifted == ~0ull) ? (64u - rtx0) : (uint32_t)__builtin_ctzll(~shifted);
                                        const uint32_t rtx1 = rtx0 + runLen - 1u;
                                        rem &= (runLen >= 64u) ? 0ull : ~(((1ull << runLen) - 1ull) << rtx0);

                                        bool merged = false;
                                        for (int ci = (int)nCopy - 1; ci >= 0; ci--) {
                                            NxTileRect &prev = copyTiles[ci];
                                            if (prev.ty1 + 1u != ty)
                                                continue;
                                            const bool same = (prev.tx0 == rtx0 && prev.tx1 == rtx1);
                                            const bool close = (rtx0 <= prev.tx1 + 1u && prev.tx0 <= rtx1 + 1u);
                                            const uint32_t ux0 = std::min(prev.tx0, rtx0);
                                            const uint32_t ux1 = std::max(prev.tx1, rtx1);
                                            const uint32_t newSpan = ux1 - ux0 + 1u;
                                            const uint32_t prevSpan = prev.tx1 - prev.tx0 + 1u;
                                            if (same || (close && newSpan <= prevSpan + 2u)) {
                                                prev.tx0 = ux0;
                                                prev.tx1 = ux1;
                                                prev.ty1 = ty;
                                                merged = true;
                                                break;
                                            }
                                        }
                                        if (merged)
                                            continue;
                                        if (nCopy < kMaxDirtyRects) {
                                            copyTiles[nCopy++] = { rtx0, ty, rtx1, ty };
                                        } else {
                                            /* 达到上限时合并到面积增量最小的矩形，避免盲目拉通整行。 */
                                            unsigned best = kMaxDirtyRects - 1u;
                                            uint32_t bestDelta = UINT32_MAX;
                                            for (unsigned ci = 0; ci < kMaxDirtyRects; ci++) {
                                                const NxTileRect &cand = copyTiles[ci];
                                                const uint32_t ux0 = std::min(cand.tx0, rtx0);
                                                const uint32_t ux1 = std::max(cand.tx1, rtx1);
                                                const uint32_t uy0 = cand.ty0;
                                                const uint32_t uy1 = ty;
                                                const uint32_t oldA = (cand.tx1 - cand.tx0 + 1u) * (cand.ty1 - cand.ty0 + 1u);
                                                const uint32_t newA = (ux1 - ux0 + 1u) * (uy1 - uy0 + 1u);
                                                const uint32_t delta = newA > oldA ? (newA - oldA) : 0u;
                                                if (delta < bestDelta) {
                                                    bestDelta = delta;
                                                    best = ci;
                                                }
                                            }
                                            NxTileRect &dst = copyTiles[best];
                                            dst.tx0 = std::min(dst.tx0, rtx0);
                                            dst.tx1 = std::max(dst.tx1, rtx1);
                                            dst.ty1 = ty;
                                        }
                                    }
                                }
                                for (unsigned i = 0; i < nCopy; i++) {
                                    const uint32_t sx = copyTiles[i].tx0 << kSnapTileShift;
                                    const uint32_t sy = copyTiles[i].ty0 << kSnapTileShift;
                                    const uint32_t ex = std::min<uint32_t>(rt.width, (copyTiles[i].tx1 + 1u) << kSnapTileShift);
                                    const uint32_t ey = std::min<uint32_t>(rt.height, (copyTiles[i].ty1 + 1u) << kSnapTileShift);
                                    copyRects[i] = { sx, sy, ex, ey };
                                }
                            }
                        }
                        if (nCopy == 0) {
                            batch->copy_skips++;
                        } else {
                            doScissor = !(nCopy == 1 && copyRects[0].x0 == 0 && copyRects[0].y0 == 0 &&
                                          copyRects[0].x1 == rt.width && copyRects[0].y1 == rt.height);
                        }
                    }
                } else if (useDirtyCopy && snapValid && nDirty == 0) {
                    batch->copy_skips++;
                } else {
                    doScissor = useDirtyCopy && snapValid && nDirty > 0;
                    nCopy = 1;
                    if (doScissor) {
                        uint64_t sumArea = 0;
                        uint32_t bx0 = rt.width, by0 = rt.height, bx1 = 0, by1 = 0;
                        unsigned outN = 0;
                        for (unsigned i = 0; i < nDirty; i++) {
                            const uint32_t sx = dirtyRects[i].x0 > 2u ? (dirtyRects[i].x0 - 2u) : 0u;
                            const uint32_t sy = dirtyRects[i].y0 > 2u ? (dirtyRects[i].y0 - 2u) : 0u;
                            const uint32_t ex = std::min<uint32_t>(rt.width, dirtyRects[i].x1 + 2u);
                            const uint32_t ey = std::min<uint32_t>(rt.height, dirtyRects[i].y1 + 2u);
                            if (ex <= sx || ey <= sy)
                                continue;
                            copyRects[outN++] = { sx, sy, ex, ey };
                            sumArea += (uint64_t)(ex - sx) * (uint64_t)(ey - sy);
                            bx0 = std::min(bx0, sx); by0 = std::min(by0, sy);
                            bx1 = std::max(bx1, ex); by1 = std::max(by1, ey);
                        }
                        if (outN == 0) {
                            nCopy = 0;
                        } else if (outN > 1 && useDirtyList) {
                            const uint64_t bboxArea = (uint64_t)(bx1 - bx0) * (uint64_t)(by1 - by0);
                            if (sumArea * 10ull < bboxArea * 7ull) {
                                nCopy = outN;
                            } else {
                                copyRects[0] = { bx0, by0, bx1, by1 };
                                nCopy = 1;
                            }
                        } else {
                            copyRects[0] = { bx0, by0, bx1, by1 };
                            nCopy = 1;
                        }
                    } else {
                        copyRects[0] = { 0, 0, rt.width, rt.height };
                        nCopy = 1;
                    }
                }
                if (nCopy > 0) {
                    /* 仅当真正需要拷贝且此前有未刷新的 Color RT 写入时，才发射最小 RT+Tile+CS_STALL+TexInv flush。
                     * 若 nCopy == 0（snapshot 命中跳过），零拷贝且零管线停顿。 */
                    if (colorDirtySinceFlush && batch->pending) {
                        ret = nx_cmd_render_color_flush(cb);
                        if (ret != 0) {
                            nx_fail(err, @"NativeXe: pre-snapshot color flush failed");
                            break;
                        }
                        clear_flush_dirty();
                    }
                    /* 若两个不同 RT 复用了 _snapshotCache 中同一张 targetSnapshot BO，作废对方条目防止串读。 */
                    if (useBatchSnap && targetSnapshot) {
                        for (int si = 0; si < NX_BATCH_SNAP_SLOTS; si++) {
                            auto &e = batch->snaps[si];
                            if (e.valid && e.tex_bo == targetSnapshot->_bo &&
                                !(e.color_bo == _colorTexture->_bo && e.color_sid == color_sid &&
                                  e.color_level == _colorLevel && e.w == rt.width && e.h == rt.height)) {
                                e.valid = false;
                            }
                        }
                    }
                    uint32_t copyFmt = rt.format;
                    if (copyFmt == NX_CMD_FMT_BGRA8_SRGB) copyFmt = NX_CMD_RT_BGRA8;
                    else if (copyFmt == NX_CMD_FMT_RGBA8_SRGB) copyFmt = NX_CMD_RT_RGBA8;
                    const uint64_t cvs = nx_bo_gpu_addr(copyPs->_vs_bo);
                    const uint64_t cps_a = nx_bo_gpu_addr(copyPs->_fs_bo);
                    const uint32_t copy_vs_urb = copyPs->_vs_bin.vs.urb_entry_size ? copyPs->_vs_bin.vs.urb_entry_size : 1u;
                    for (unsigned ci = 0; ci < nCopy && ret == 0; ci++) {
                        const uint32_t sx = copyRects[ci].x0, sy = copyRects[ci].y0;
                        const uint32_t sw = copyRects[ci].x1 - sx, sh = copyRects[ci].y1 - sy;
                        size_t extra = 0;
                        nx_bo *copy_bos[4] = { _colorTexture->_bo, targetSnapshot->_bo, copyPs->_vs_bo, copyPs->_fs_bo };
                        for (int k = 0; k < 4; k++) {
                            if (std::find(batch->bos, batch->bos + batch->n_bos, copy_bos[k]) == batch->bos + batch->n_bos)
                                extra++;
                        }
                        if (batch->pending &&
                            (batch->slice >= NX_RENDER_STATE_SLICES ||
                             batch->n_bos + extra >= NX_RENDER_BATCH_MAX_BOS - 1)) {
                            ret = flush_batch(batch->slice >= NX_RENDER_STATE_SLICES ? 2u : 1u);
                            if (ret != 0)
                                break;
                            clear_flush_dirty();
                        }
                        add_batch_bo(_colorTexture->_bo, true, false, color_sid, color_up_kind);
                        add_batch_bo(targetSnapshot->_bo, true);
                        add_batch_bo(copyPs->_vs_bo, false);
                        add_batch_bo(copyPs->_fs_bo, false);
                        nx_cmd_state_mem cstate = {};
                        cstate.pci_device = pci_device;
                        cstate.urb_size_kb = urb_size_kb;
                        apply_state_slice(cstate, batch->slice);
                        ensure_instr_range(j, cvs, copyPs->_vs_bin.size, cps_a, copyPs->_fs_bin.size);
                        cstate.instr_base = batch->instr_base;
                        cstate.instr_pages = batch->instr_pages;
                        nx_cmd_draw_3d cd = {};
                        cd.state = &cstate;
                        cd.rt.addr = nx_bo_gpu_addr(targetSnapshot->_bo);
                        cd.rt.width = rt.width;
                        cd.rt.height = rt.height;
                        cd.rt.pitch = (uint32_t)targetSnapshot->_bytesPerRow;
                        cd.rt.format = copyFmt;
                        cd.rt.levels = 1;
                        cd.rt.tiled = targetSnapshot->_tiled ? 1u : 0u;
                        nx_cmd_render_target &st = cd.sampled_textures[0];
                        st = rt;
                        st.format = copyFmt;
                        st.levels = 1;
                        cd.width = rt.width;
                        cd.height = rt.height;
                        if (doScissor) {
                            cd.have_scissor = 1;
                            cd.scissor_x = sx;
                            cd.scissor_y = sy;
                            cd.scissor_width = sw;
                            cd.scissor_height = sh;
                        }
                        cd.pipe.vs_addr = cvs;
                        cd.pipe.vs_size = copyPs->_vs_bin.size;
                        cd.pipe.vs = copyPs->_vs_bin.vs;
                        cd.pipe.ps_addr = cps_a;
                        cd.pipe.ps_size = copyPs->_fs_bin.size;
                        cd.pipe.ps = copyPs->_fs_bin.ps;
                        cd.vertex_count = 3;
                        cd.instance_count = 1;
                        cd.flip_y = 1;
                        const bool copy_skip_urb = batch->urb_valid && batch->last_vs_urb_size == copy_vs_urb;
                        cd.batch_flags = NX_CMD_DRAW_NO_FABRIC_FLUSH |
                            (batch->pending ? NX_CMD_DRAW_NO_PIPELINE_SELECT : 0u) |
                            (batch->sba_valid ? NX_CMD_DRAW_SKIP_SBA_BTPA : 0u) |
                            (copy_skip_urb ? NX_CMD_DRAW_SKIP_URB_ALLOC : 0u) |
                            ((ci + 1u < nCopy) ? NX_CMD_DRAW_NO_END_STALL : NX_CMD_DRAW_COLOR_ONLY_FLUSH);
                        cd.texture_bti[0] = copyPs->_fs_bin.texture_bti[0];
                        ret = nx_cmd_render_draw(cb, &cd);
                        if (ret != 0) {
                            nx_fail(err, [NSString stringWithFormat:@"NativeXe: snapshot GPU copy emit failed (%d)", ret]);
                            break;
                        }
                        const uint32_t ckpix = (uint32_t)(((uint64_t)sw * (uint64_t)sh + 512ull) >> 10);
                        if (cd.rt.tiled) batch->tile_kpix += ckpix; else batch->lin_kpix += ckpix;
                        batch->copy_draws++;
                        batch->copy_kpix += ckpix;
                        if (useLazySnap) {
                            const uint64_t cm = tile_mask(copyTiles[ci].tx0, copyTiles[ci].tx1);
                            for (uint32_t ty = copyTiles[ci].ty0; ty <= copyTiles[ci].ty1; ty++)
                                dirtyRow[ty] &= ~cm;
                        }
                        batch->last_vs_urb_size = copy_vs_urb;
                        batch->urb_valid = true;
                        batch->sba_valid = true;
                        batch->pending++;
                        batch->slice++;
                    }
                    snapValid = true;
                    nDirty = 0;
                    if (useBatchSnap && targetSnapshot) {
                        snapGpuSynced = true;
                        lastSnapTexBo = targetSnapshot->_bo;
                    }
                } else if (useBatchSnap && targetSnapshot && nCopy == 0 && batchSnapHit) {
                    snapGpuSynced = true;
                    lastSnapTexBo = targetSnapshot->_bo;
                }
            } else {
                static uint64_t s_snap_seen[8];
                static unsigned s_snap_n = 0;
                const uint64_t skey = ((uint64_t)(colorFmt & 0xffff) << 32) |
                                      ((uint64_t)(_colorTexture.mipmapLevelCount & 0xff) << 24) |
                                      ((uint64_t)(_colorLevel & 0xff) << 16) |
                                      ((uint64_t)(targetSnapshot ? targetSnapshot.mipmapLevelCount & 0xff : 0) << 8) |
                                      (uint64_t)(_colorTexture->_tiled ? 1u : 0u);
                bool seen = false;
                for (unsigned k = 0; k < s_snap_n; k++)
                    if (s_snap_seen[k] == skey) { seen = true; break; }
                if (!seen && s_snap_n < 8) {
                    s_snap_seen[s_snap_n++] = skey;
                    nx_oslog_msg("snap-fb: %lux%lu fmt=%lu srcMip=%lu dstMip=%lu lv=%lu tiled=%d/%d copyPs=%d",
                                 (unsigned long)rt.width, (unsigned long)rt.height,
                                 (unsigned long)colorFmt,
                                 (unsigned long)_colorTexture.mipmapLevelCount,
                                 (unsigned long)(targetSnapshot ? targetSnapshot.mipmapLevelCount : 0),
                                 (unsigned long)_colorLevel,
                                 (int)_colorTexture->_tiled,
                                 (int)(targetSnapshot ? targetSnapshot->_tiled : 0),
                                 copyPs != nil);
                }
                ret = flush_batch(3u);
                if (ret != 0)
                    break;
                clear_flush_dirty();
                [dev nx_drainWaitQueue];
                // All preceding jobs have completed their flush and GEM_WAIT.
                const auto *src = (const uint8_t *)[_colorTexture nx_ensureCpuMap] +
                                  (_colorTexture->_buffer ? 0 : rt.offset);
                auto *dst = (uint8_t *)[targetSnapshot nx_ensureCpuMap];
                const size_t rowBytes = (size_t)rt.width * _colorTexture->_bpp;
                if (targetSnapshot.mipmapLevelCount > 1 &&
                    _colorTexture.mipmapLevelCount == targetSnapshot.mipmapLevelCount) {
                    for (NSUInteger l = 0; l < targetSnapshot.mipmapLevelCount; l++) {
                        const nx_cmd_texture_level &sl = _colorTexture->_levels[l];
                        const nx_cmd_texture_level &dl = targetSnapshot->_levels[l];
                        const size_t rb = (size_t)dl.width * _colorTexture->_bpp;
                        for (uint32_t y = 0; y < dl.height; y++)
                            memcpy(dst + dl.offset + (size_t)y * dl.pitch,
                                   (const uint8_t *)_colorTexture->_cpu + sl.offset + (size_t)y * sl.pitch,
                                   rb);
                    }
                } else if (targetSnapshot->_tiled && !_colorTexture->_tiled) {
                    nx_tile4_copy_linear_to_tiled(dst, (uint32_t)targetSnapshot->_bytesPerRow,
                                                  src, rt.pitch, 0, 0,
                                                  (uint32_t)rowBytes, rt.height);
                } else if (_colorTexture->_tiled && !targetSnapshot->_tiled) {
                    nx_tile4_copy_tiled_to_linear(dst, (uint32_t)targetSnapshot->_bytesPerRow,
                                                  src, rt.pitch, 0, 0,
                                                  (uint32_t)rowBytes, rt.height);
                } else if (_colorTexture->_tiled && targetSnapshot->_tiled &&
                           rt.pitch == targetSnapshot->_bytesPerRow) {
                    const size_t copyBytes = std::min(nx_bo_size(_colorTexture->_bo),
                                                      nx_bo_size(targetSnapshot->_bo));
                    memcpy(dst, src, copyBytes);
                } else if (_colorTexture->_tiled && targetSnapshot->_tiled) {
                    for (uint32_t y = 0; y < rt.height; y++) {
                        uint8_t rowBuf[4096];
                        for (size_t x = 0; x < rowBytes; x += sizeof(rowBuf)) {
                            const uint32_t n = (uint32_t)std::min<size_t>(rowBytes - x, sizeof(rowBuf));
                            nx_tile4_copy_tiled_to_linear(rowBuf, n, src, rt.pitch,
                                                          (uint32_t)x, y, n, 1);
                            nx_tile4_copy_linear_to_tiled(dst, (uint32_t)targetSnapshot->_bytesPerRow,
                                                          rowBuf, n, (uint32_t)x, y, n, 1);
                        }
                    }
                } else {
                    for (uint32_t y = 0; y < rt.height; y++)
                        memcpy(dst + y * targetSnapshot->_bytesPerRow,
                               src + y * rt.pitch, rowBytes);
                }
                snapValid = true;
                nDirty = 0;
                snapCpuFallback = true;
                if (useLazySnap)
                    memset(dirtyRow, 0, sizeof(dirtyRow));
            }
            }
        }
        if (batch->pending && (batch->slice >= NX_RENDER_STATE_SLICES || batch->n_bos >= NX_RENDER_BATCH_MAX_BOS - 6)) {
            ret = flush_batch(batch->slice >= NX_RENDER_STATE_SLICES ? 2u : 1u);
            if (ret != 0)
                break;
            clear_flush_dirty();
        }
        const uint64_t jvs = nx_bo_gpu_addr(job.ps->_vs_bo);
        const uint64_t jps = nx_bo_gpu_addr(job.ps->_fs_bo);
        nx_cmd_state_mem state = {};
        state.pci_device = pci_device;
        state.urb_size_kb = urb_size_kb;
        nx_cmd_draw_3d d = {};
        d.state = &state;
        const bool isExtraClear = (job.clear_rt_idx != 0);
        d.rt = (job.clear_rt_idx == 1) ? rt1
             : (job.clear_rt_idx >= 2) ? rtExtra[job.clear_rt_idx] : rt;
        const bool useMRT1 = !isExtraClear && job.draw &&
                             job.ps->_fs_bin.ps.color_target_count >= 2 && hasRT1;
        if (useMRT1) {
            d.has_rt1 = 1;
            d.rt1 = rt1;
            d.blend1 = job.ps->_blend1;
        }
        uint32_t extraRtMask = 0;
        if (!isExtraClear && job.draw && job.ps->_fs_bin.ps.color_target_count > 2) {
            for (NSUInteger ci = 2; ci < NX_MAX_COLOR_TARGETS && ci < job.ps->_fs_bin.ps.color_target_count; ci++) {
                if (!hasRTExtra[ci])
                    continue;
                extraRtMask |= (1u << ci);
                d.extra_rts[ci] = rtExtra[ci];
                d.extra_blends[ci] = job.ps->_blendExtra[ci];
            }
        }
        d.extra_rt_mask = extraRtMask;
        d.pipe.vs_addr = nx_bo_gpu_addr(job.ps->_vs_bo);
        d.pipe.vs_size = job.ps->_vs_bin.size;
        d.pipe.vs = job.ps->_vs_bin.vs;
        d.pipe.ps_addr = nx_bo_gpu_addr(job.ps->_fs_bo);
        d.pipe.ps_size = job.ps->_fs_bin.size;
        d.pipe.ps = job.ps->_fs_bin.ps;
        d.x = job.x; d.y = job.y; d.width = job.w; d.height = job.h;
        if (job.have_float_vp) {
            d.have_float_vp = 1;
            d.vp_x = job.vp_x; d.vp_y = job.vp_y;
            d.vp_w = job.vp_w; d.vp_h = job.vp_h;
            d.vp_znear = job.vp_znear; d.vp_zfar = job.vp_zfar;
        }
        d.vertex_count = job.vertex_count;
        d.instance_count = job.instance_count;
        d.first_vertex = job.first_vertex;
        d.topology = NX_CMD_TOPO_TRI_LIST;
        if (job.draw) {
            switch (job.draw->primitiveType) {
            case MTLPrimitiveTypePoint: d.topology = NX_CMD_TOPO_POINT_LIST; break;
            case MTLPrimitiveTypeLine: d.topology = NX_CMD_TOPO_LINE_LIST; break;
            case MTLPrimitiveTypeLineStrip: d.topology = NX_CMD_TOPO_LINE_STRIP; break;
            case MTLPrimitiveTypeTriangle: d.topology = NX_CMD_TOPO_TRI_LIST; break;
            case MTLPrimitiveTypeTriangleStrip: d.topology = NX_CMD_TOPO_TRI_STRIP; break;
            default: break;
            }
        }
        d.flip_y = 1;
        if (job.scissor_enable) {
            uint32_t sx = job.scissor.x, sy = job.scissor.y;
            uint32_t sw = job.scissor.width, sh = job.scissor.height;
            if (!sw || !sh || sx >= rt.width || sy >= rt.height)
                continue;
            if (sw > rt.width - sx) sw = rt.width - sx;
            if (sh > rt.height - sy) sh = rt.height - sy;
            d.have_scissor = 1;
            d.scissor_x = sx;
            d.scissor_y = sy;
            d.scissor_width = sw;
            d.scissor_height = sh;
        }
        d.blend = job.ps->_blend;
        if (_noColorAttachment)
            d.blend.disable_mask = 0xf;
        d.alpha_to_coverage = job.ps->_alphaToCoverage ? 1u : 0u;
        d.alpha_to_one = job.ps->_alphaToOne ? 1u : 0u;
        d.rasterization_disabled = job.ps->_rasterizationDisabled ? 1u : 0u;
        if (job.draw) {
            d.cull_mode = job.draw->cullMode;
            d.front_ccw = job.draw->frontWinding;
            d.fill_lines = job.draw->triangleFillMode;
            d.depth_clip_disable = (job.draw->depthClipMode == MTLDepthClipModeClamp) ? 1u : 0u;
            d.depth_bias_enable = job.draw->depthBiasEnable ? 1u : 0u;
            d.depth_bias = job.draw->depthBias;
            d.depth_bias_slope = job.draw->depthBiasSlope;
            d.depth_bias_clamp = job.draw->depthBiasClamp;
        }
        nx_bo *job_bos[128] = {};
        size_t job_nbos = 0;
        nx_add_render_bo(job_bos, &job_nbos, job.ps->_vs_bo);
        nx_add_render_bo(job_bos, &job_nbos, job.ps->_fs_bo);
        if (useMRT1)
            nx_add_render_bo(job_bos, &job_nbos, _colorTexture1->_bo);
        for (NSUInteger ci = 2; ci < NX_MAX_COLOR_TARGETS; ci++) {
            if (extraRtMask & (1u << ci))
                nx_add_render_bo(job_bos, &job_nbos, _colorTextureExtra[ci]->_bo);
        }
        if (dsFormat && !isExtraClear) {
            d.ds.format = dsFormat;
            d.ds.has_depth = hasDepth ? 1u : 0u;
            d.ds.has_stencil = hasStencil ? 1u : 0u;
            d.ds.width = rt.width;
            d.ds.height = rt.height;
            d.ds.samples = (uint32_t)(_depthTexture ? _depthTexture.sampleCount
                                                    : (_stencilTexture ? _stencilTexture.sampleCount : 1));
            if (hasDepth)
                d.ds.depth_addr = nx_bo_gpu_addr(depthBo);
            if (hasStencil)
                d.ds.stencil_addr = nx_bo_gpu_addr(stencilBo);
            if (!job.draw) {
                d.ds.depth_compare = NX_CMP_ALWAYS;
                if (job.clear_write_depth) {
                    d.ds.depth_test = 1;
                    d.ds.depth_write = 1;
                }
                if (job.clear_write_stencil) {
                    nx_cmd_stencil_face face{};
                    face.compare = NX_CMP_ALWAYS;
                    face.fail = NX_STENCIL_REPLACE;
                    face.depth_fail = NX_STENCIL_REPLACE;
                    face.pass = NX_STENCIL_REPLACE;
                    face.read_mask = 0xff;
                    face.write_mask = 0xff;
                    d.ds.stencil_test = 1;
                    d.ds.stencil_write = 1;
                    d.ds.double_sided = 0;
                    d.ds.front = face;
                    d.ds.back = face;
                    d.ds.ref_front = job.clear_stencil;
                    d.ds.ref_back = job.clear_stencil;
                }
            } else {
                NXDepthStencilState *st = job.depth_state;
                d.ds.depth_test = hasDepth ? 1 : 0;
                d.ds.depth_write = (hasDepth && st && st->_depth_write) ? 1 : 0;
                d.ds.depth_compare = (hasDepth && st) ? st->_depth_compare : NX_CMP_ALWAYS;
                if (hasStencil) {
                    nx_cmd_stencil_face f{};
                    if (st) {
                        f = st->_front;
                    } else {
                        f.compare = NX_CMP_ALWAYS;
                        f.fail = NX_STENCIL_KEEP;
                        f.depth_fail = NX_STENCIL_KEEP;
                        f.pass = NX_STENCIL_KEEP;
                        f.read_mask = 0xff;
                        f.write_mask = 0xff;
                    }
                    const bool dsided = st && st->_double_sided;
                    const nx_cmd_stencil_face b = dsided ? st->_back : f;
                    d.ds.front = f;
                    d.ds.back = b;
                    d.ds.double_sided = dsided ? 1u : 0u;
                    d.ds.stencil_test = 1;
                    const bool writes =
                        (f.fail != NX_STENCIL_KEEP || f.depth_fail != NX_STENCIL_KEEP ||
                         f.pass != NX_STENCIL_KEEP ||
                         (dsided && (b.fail != NX_STENCIL_KEEP || b.depth_fail != NX_STENCIL_KEEP ||
                                     b.pass != NX_STENCIL_KEEP))) &&
                        (f.write_mask != 0 || (dsided && b.write_mask != 0));
                    d.ds.stencil_write = writes ? 1u : 0u;
                    d.ds.ref_front = job.stencil_ref_front;
                    d.ds.ref_back = job.stencil_ref_back;
                }
                if (hasDepth && job.bounds_enable) {
                    d.ds.bounds_enable = 1;
                    d.ds.bounds_min = job.bounds_min;
                    d.ds.bounds_max = job.bounds_max;
                }
            }
            if (hasDepth)
                nx_add_render_bo(job_bos, &job_nbos, depthBo);
            if (hasStencil)
                nx_add_render_bo(job_bos, &job_nbos, stencilBo);
        }
        if (job.vertex_buffer_count) {
            d.vertex_buffer_count = job.vertex_buffer_count;
            for (uint32_t bi = 0; bi < job.vertex_buffer_count; bi++) {
                NXBuffer *vb = job.vertex_buffers[bi];
                if (vb->_hostPtr)
                    [vb nx_syncFromHost:"vb"];
                d.vertex_buffers[bi] = {nx_bo_gpu_addr(vb->_bo) + job.vertex_offsets[bi],
                                        (uint32_t)(vb->_length - job.vertex_offsets[bi]),
                                        job.ps->_vertexBufferStrides[bi],
                                        job.ps->_vertexBufferStepRates[bi]};
                nx_add_render_bo(job_bos, &job_nbos, vb->_bo);
            }
            for (unsigned i = 0; i < job.ps->_vs_bin.vs.input_count; i++)
                d.attributes[i] = job.ps->_vertexAttributes[job.ps->_vs_bin.vs.input_metal_index[i]];
        }
        nx_bo *tex_meta_bo[32];
        uint32_t tex_meta_sid[32];
        uint8_t tex_meta_up[32];
        unsigned tex_meta_n = 0;
        if (job.draw) {
            for (unsigned slot = 0; slot < job.ps->_fsTexHi; slot++) {
                const uint8_t bti = job.ps->_fs_bin.texture_bti[slot];
                if (!bti)
                    continue;
                NXTexture *tex = job.textures[slot];
                if (tex->_buffer && tex->_buffer->_hostPtr)
                    [tex->_buffer nx_syncFromHost:"tex"];
                nx_cmd_render_target &st = d.sampled_textures[slot];
                st.addr = nx_bo_gpu_addr(tex->_bo);
                st.width = (uint32_t)tex->_width;
                st.height = (uint32_t)tex->_height;
                st.pitch = (uint32_t)tex->_bytesPerRow;
                st.format = nx_render_cmd_format(tex->_pixelFormat);
                if (!st.format) {
                    st.format = nx_render_depth_sampled_format(tex->_pixelFormat);
                    st.is_depth = st.format ? 1u : 0u;
                }
                st.mocs = 0;
                st.dim_1d = tex->_textureType == MTLTextureType1DArray ? 1u : 0u;
                st.array_len = (uint32_t)(tex->_arrayLength ? tex->_arrayLength : 1);
                st.levels = (uint32_t)tex.mipmapLevelCount;
                st.tiled = tex->_tiled ? 1u : 0u;
                st.samples = (uint32_t)tex.sampleCount;
                if (tex->_hasCustomSwizzle) {
                    st.has_swizzle = 1;
                    st.swizzle[0] = (uint8_t)tex->_swizzle.red;
                    st.swizzle[1] = (uint8_t)tex->_swizzle.green;
                    st.swizzle[2] = (uint8_t)tex->_swizzle.blue;
                    st.swizzle[3] = (uint8_t)tex->_swizzle.alpha;
                }
                if (tex->_textureType == MTLTextureType3D)
                    st.volume_depth = (uint32_t)tex->_depth;
                if (tex->_textureType == MTLTextureTypeCube) {
                    st.is_cube = 1u;
                    st.array_len = 6u;
                }
                if (tex->_textureType == MTLTextureTypeTextureBuffer)
                    st.is_buffer = 1u;
                if (tex->_buffer || tex->_bufferOffset) {
                    st.offset = tex->_bufferOffset;
                    st.buffer_size = nx_bo_size(tex->_bo);
                }
                d.texture_bti[slot] = bti;
                if (tex->_surface && tex_meta_n < 32) {
                    tex_meta_bo[tex_meta_n] = tex->_bo;
                    tex_meta_sid[tex_meta_n] = IOSurfaceGetID(tex->_surface);
                    tex_meta_up[tex_meta_n] = tex->_surfaceBO
                        ? (tex->_surfaceBO->_isShmem ? 0u : 2u) : 1u;
                    tex_meta_n++;
                }
                nx_add_render_bo(job_bos, &job_nbos, tex->_bo);
            }
            for (unsigned slot = 0; slot < job.ps->_vsTexHi; slot++) {
                const uint8_t bti = job.ps->_vs_bin.texture_bti[slot];
                if (!bti)
                    continue;
                NXTexture *tex = job.vs_textures[slot];
                if (tex->_buffer && tex->_buffer->_hostPtr)
                    [tex->_buffer nx_syncFromHost:"vstex"];
                nx_cmd_render_target &st = d.vs_sampled_textures[slot];
                st.addr = nx_bo_gpu_addr(tex->_bo);
                st.width = (uint32_t)tex->_width;
                st.height = (uint32_t)tex->_height;
                st.pitch = (uint32_t)tex->_bytesPerRow;
                st.format = nx_render_cmd_format(tex->_pixelFormat);
                if (!st.format) {
                    st.format = nx_render_depth_sampled_format(tex->_pixelFormat);
                    st.is_depth = st.format ? 1u : 0u;
                }
                st.mocs = 0;
                st.dim_1d = tex->_textureType == MTLTextureType1DArray ? 1u : 0u;
                st.array_len = (uint32_t)(tex->_arrayLength ? tex->_arrayLength : 1);
                st.levels = (uint32_t)tex.mipmapLevelCount;
                st.tiled = tex->_tiled ? 1u : 0u;
                st.samples = (uint32_t)tex.sampleCount;
                if (tex->_hasCustomSwizzle) {
                    st.has_swizzle = 1;
                    st.swizzle[0] = (uint8_t)tex->_swizzle.red;
                    st.swizzle[1] = (uint8_t)tex->_swizzle.green;
                    st.swizzle[2] = (uint8_t)tex->_swizzle.blue;
                    st.swizzle[3] = (uint8_t)tex->_swizzle.alpha;
                }
                if (tex->_textureType == MTLTextureType3D)
                    st.volume_depth = (uint32_t)tex->_depth;
                if (tex->_textureType == MTLTextureTypeCube) {
                    st.is_cube = 1u;
                    st.array_len = 6u;
                }
                if (tex->_textureType == MTLTextureTypeTextureBuffer)
                    st.is_buffer = 1u;
                if (tex->_buffer || tex->_bufferOffset) {
                    st.offset = tex->_bufferOffset;
                    st.buffer_size = nx_bo_size(tex->_bo);
                }
                d.vs_texture_bti[slot] = bti;
                nx_add_render_bo(job_bos, &job_nbos, tex->_bo);
            }
            for (unsigned slot = 0; slot < NX_MAX_RENDER_SAMPLERS; slot++) {
                if (!(job.ps->_vs_bin.sampler_used_mask & (1u << slot)))
                    continue;
                nx_cmd_sampler s = nx_cmd_sampler_from_mtl(job.vs_samplers[slot]);
                if (job.draw && job.draw->haveVertexSamplerLod[slot]) {
                    float lo = isfinite(job.draw->vertexSamplerLodMin[slot]) ? job.draw->vertexSamplerLodMin[slot] : 0.0f;
                    float hi = isfinite(job.draw->vertexSamplerLodMax[slot]) ? job.draw->vertexSamplerLodMax[slot] : 14.0f;
                    if (lo < 0.0f) lo = 0.0f;
                    if (lo > 14.0f) lo = 14.0f;
                    if (hi < lo) hi = lo;
                    if (hi > 14.0f) hi = 14.0f;
                    s.lod_min = lo;
                    s.lod_max = hi;
                }
                d.vs_samplers[slot] = s;
            }
            for (unsigned slot = 0; slot < NX_MAX_RENDER_SAMPLERS; slot++) {
                if (!(job.ps->_fs_bin.sampler_used_mask & (1u << slot)))
                    continue;
                if (job.ps->_inlineSamplers[slot].present) {
                    d.samplers[slot] = job.ps->_inlineSamplers[slot];
                } else {
                    nx_cmd_sampler s = nx_cmd_sampler_from_mtl(job.samplers[slot]);
                    if (job.draw && job.draw->haveSamplerLod[slot]) {
                        float lo = isfinite(job.draw->samplerLodMin[slot]) ? job.draw->samplerLodMin[slot] : 0.0f;
                        float hi = isfinite(job.draw->samplerLodMax[slot]) ? job.draw->samplerLodMax[slot] : 14.0f;
                        if (lo < 0.0f) lo = 0.0f;
                        if (lo > 14.0f) lo = 14.0f;
                        if (hi < lo) hi = lo;
                        if (hi > 14.0f) hi = 14.0f;
                        s.lod_min = lo;
                        s.lod_max = hi;
                    }
                    d.samplers[slot] = s;
                }
            }
            memcpy(d.blend_color, job.draw->blendColor, sizeof(d.blend_color));
            d.base_instance = (uint32_t)job.draw->baseInstance;
            if (job.draw->indexed) {
                const nx_mtl_draw &draw = *job.draw;
                if (draw.indexBuffer && draw.indexBuffer->_hostPtr)
                    [draw.indexBuffer nx_syncFromHost:"ib"];
                nx_bo *indices = draw.indexBuffer->_bo;
                const uint64_t avail = draw.indexBuffer->_length - draw.indexOffset;
                const uint32_t ib_size = (uint32_t)(avail > UINT32_MAX ? UINT32_MAX : avail);
                d.indices = {nx_bo_gpu_addr(indices) + draw.indexOffset,
                             ib_size,
                             (uint32_t)draw.indexSize,
                             (int32_t)draw.baseVertex};
                nx_add_render_bo(job_bos, &job_nbos, indices);
            }
            if (job.draw->indirectBuffer) {
                NXBuffer *ind = job.draw->indirectBuffer;
                if (ind->_hostPtr)
                    [ind nx_syncFromHost:"indirect"];
                d.indirect_addr = nx_bo_gpu_addr(ind->_bo) + job.draw->indirectOffset;
                nx_add_render_bo(job_bos, &job_nbos, ind->_bo);
                static uint32_t s_ind_log = 0;
                if (s_ind_log < 8) {
                    s_ind_log++;
                    nx_oslog_msg("indirect-draw #%u: indexed=%d isz=%u ib_sz=%u ind_off=%lu addr=0x%llx",
                                 s_ind_log, (int)job.draw->indexed, (unsigned)d.indices.index_size,
                                 (unsigned)d.indices.size, (unsigned long)job.draw->indirectOffset,
                                 (unsigned long long)d.indirect_addr);
                }
            }
            for (unsigned s = 0; s < NX_MAX_RENDER_BUFFERS; s++) {
                if (job.draw->vertexBuffers[s].buffer && job.draw->vertexBuffers[s].buffer->_hostPtr)
                    [job.draw->vertexBuffers[s].buffer nx_syncFromHost:"vcb"];
                if (job.draw->fragmentBuffers[s].buffer && job.draw->fragmentBuffers[s].buffer->_hostPtr)
                    [job.draw->fragmentBuffers[s].buffer nx_syncFromHost:"fcb"];
            }
            nx_bind_render_constants(_device, job.ps->_vs_bin, job.draw->vertexBuffers, d.vs_constants,
                                     job_bos, &job_nbos);
            nx_bind_render_constants(_device, job.ps->_fs_bin, job.draw->fragmentBuffers, d.ps_constants,
                                     job_bos, &job_nbos);
        }
        if (batch->pending) {
            size_t extra = std::find(batch->bos, batch->bos + batch->n_bos, _colorTexture->_bo)
                == batch->bos + batch->n_bos ? 1 : 0;
            for (size_t k = 0; k < job_nbos; k++) {
                if (std::find(batch->bos, batch->bos + batch->n_bos, job_bos[k]) == batch->bos + batch->n_bos)
                    extra++;
            }
            if (batch->n_bos + extra >= NX_RENDER_BATCH_MAX_BOS - 1) {
                ret = flush_batch(1u);
                if (ret != 0)
                    break;
                clear_flush_dirty();
            }
        }
        if (job.clear_rt_idx == 1)
            add_batch_bo(_colorTexture1->_bo, true, false, 0, 0);
        else if (job.clear_rt_idx >= 2)
            add_batch_bo(_colorTextureExtra[job.clear_rt_idx]->_bo, true, false, 0, 0);
        else
            add_batch_bo(_colorTexture->_bo, true, false, color_sid, color_up_kind);
        for (size_t k = 0; k < job_nbos; k++) {
            bool writable = (hasDepth && !isExtraClear && job_bos[k] == depthBo) ||
                            (hasStencil && !isExtraClear && job_bos[k] == stencilBo) ||
                            (useMRT1 && job_bos[k] == _colorTexture1->_bo);
            if (!writable && extraRtMask) {
                for (NSUInteger ci = 2; ci < NX_MAX_COLOR_TARGETS; ci++) {
                    if ((extraRtMask & (1u << ci)) && job_bos[k] == _colorTextureExtra[ci]->_bo) {
                        writable = true;
                        break;
                    }
                }
            }
            uint32_t jsid = 0;
            uint8_t jup = 0;
            if (!writable && tex_meta_n) {
                for (unsigned s = 0; s < tex_meta_n; s++) {
                    if (tex_meta_bo[s] == job_bos[k]) {
                        jsid = tex_meta_sid[s];
                        jup = tex_meta_up[s];
                        break;
                    }
                }
            }
            add_batch_bo(job_bos[k], writable, !writable, jsid, jup);
        }
        if (batch->n_bos >= NX_RENDER_BATCH_MAX_BOS - 1) {
            ret = -ENOMEM;
            nx_fail(err, @"NativeXe: too many BOs in render job");
            break;
        }

        ensure_instr_range(j, jvs, job.ps->_vs_bin.size, jps, job.ps->_fs_bin.size);
        state.instr_base = batch->instr_base;
        state.instr_pages = batch->instr_pages;
        const uint32_t vs_urb = d.pipe.vs.urb_entry_size ? d.pipe.vs.urb_entry_size : 1u;
        /* 单调水位：只要已分配的 VS URB 槽位 >= 本次绘制需求，就不缩小重配，
         * 且首笔即按本 encoder 内最大 vs_urb 分配，彻底消除相邻绘制在 1/2 之间交替导致的频繁 URB 停顿。 */
        const uint32_t eff_vs_urb = (batch->urb_valid && batch->last_vs_urb_size >= vs_urb)
            ? batch->last_vs_urb_size
            : (vs_urb > enc_max_vs_urb ? vs_urb : enc_max_vs_urb);
        d.pipe.vs.urb_entry_size = eff_vs_urb;
        const bool skip_urb = batch->urb_valid && batch->last_vs_urb_size == eff_vs_urb;
        /* reads_target 的预刷新由 direct_self_read（按 flushDirtyRow 瓦片按需发射）或 copyPs（nCopy > 0）
         * 精确控制；textureBarrier 仅对非 direct_self_read 的下一笔发射轻量 COLOR_ONLY_FLUSH（有深度写时升为完整 flush）。 */
        const bool next_tex_barrier = (j + 1 < njobs) && jobs[j + 1].tex_barrier_before;
        const bool next_needs_full_flush = isExtraClear || useMRT1 ||
            ((j + 1 < njobs) && (jobs[j + 1].reads_rt1 ||
                                 jobs[j + 1].writes_rt1 || jobs[j + 1].barrier_before)) ||
            (hasStencil && d.ds.stencil_write) ||
            (next_tex_barrier && !jobs[j + 1].direct_self_read && hasDepth && d.ds.depth_write);
        const bool next_needs_color_flush = !next_needs_full_flush &&
            next_tex_barrier && !jobs[j + 1].direct_self_read;
        const uint32_t end_flush_flag = next_needs_full_flush ? 0u
            : (next_needs_color_flush ? NX_CMD_DRAW_COLOR_ONLY_FLUSH : NX_CMD_DRAW_NO_END_STALL);
        auto no_batch_opt_enabled = []() -> bool {
            static uint64_t s_last = 0;
            static bool s_on = false;
            const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            if (now - s_last > 1000000000ull) {
                s_last = now;
                s_on = (access("/Library/XeGfx/nobatchopt", F_OK) == 0);
            }
            return s_on;
        };
        auto always_end_flush_enabled = []() -> bool {
            static uint64_t s_last = 0;
            static bool s_on = false;
            const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            if (now - s_last > 1000000000ull) {
                s_last = now;
                s_on = (access("/Library/XeGfx/alwaysendflush", F_OK) == 0);
            }
            return s_on;
        };
        const bool noBatchOpt = no_batch_opt_enabled();
        const bool alwaysEndFlush = always_end_flush_enabled();

        bool reuse_state = false;
        bool reuse_scissor = false;
        if (has_prev_draw && prevDrawGuard.ptr && job.draw && !noBatchOpt && prev_end_no_stall &&
            batch->pending > 0 && batch->pending == prev_batch_pending &&
            batch->sba_valid && skip_urb && batch->slice > 0 &&
            batch->instr_base == prev_instr_base && batch->instr_pages == prev_instr_pages &&
            !job.barrier_before && !job.tex_barrier_before &&
            !job.reads_target && !isExtraClear) {
            const nx_cmd_state_mem *saved_state = d.state;
            const uint32_t saved_vc = d.vertex_count;
            const uint32_t saved_ic = d.instance_count;
            const uint32_t saved_bi = d.base_instance;
            const uint32_t saved_fv = d.first_vertex;
            const uint32_t saved_topo = d.topology;
            const uint32_t saved_bf = d.batch_flags;
            const uint64_t saved_ind = d.indirect_addr;
            const int32_t saved_bv = d.indices.base_vertex;
            clear_prim_fields(d);
            if (memcmp(&d, prevDrawGuard.ptr, sizeof(d)) == 0) {
                reuse_state = true;
            } else if (d.have_scissor == prevDrawGuard.ptr->have_scissor) {
                const uint32_t s_sx = d.scissor_x, s_sy = d.scissor_y;
                const uint32_t s_sw = d.scissor_width, s_sh = d.scissor_height;
                d.scissor_x = prevDrawGuard.ptr->scissor_x;
                d.scissor_y = prevDrawGuard.ptr->scissor_y;
                d.scissor_width = prevDrawGuard.ptr->scissor_width;
                d.scissor_height = prevDrawGuard.ptr->scissor_height;
                if (memcmp(&d, prevDrawGuard.ptr, sizeof(d)) == 0) {
                    reuse_state = true;
                    reuse_scissor = true;
                }
                d.scissor_x = s_sx;
                d.scissor_y = s_sy;
                d.scissor_width = s_sw;
                d.scissor_height = s_sh;
            }
            d.state = saved_state;
            d.vertex_count = saved_vc;
            d.instance_count = saved_ic;
            d.base_instance = saved_bi;
            d.first_vertex = saved_fv;
            d.topology = saved_topo;
            d.batch_flags = saved_bf;
            d.indirect_addr = saved_ind;
            d.indices.base_vertex = saved_bv;
        }
        apply_state_slice(state, (reuse_state && !reuse_scissor) ? (batch->slice - 1u) : batch->slice);
        if (!job.draw && job.ps->_fs_bin.constant_bti[0]) {
            constexpr uint32_t kOffClearParams = 0x1C00u;
            struct NxClearParams {
                float color[4];
                float depth;
                uint32_t stencil;
                uint32_t pad[2];
            } cp = {
                { job.clear_color[0], job.clear_color[1], job.clear_color[2], job.clear_color[3] },
                job.clear_depth,
                (uint32_t)job.clear_stencil,
                { 0u, 0u }
            };
            memcpy(static_cast<uint8_t *>(state.map) + kOffClearParams, &cp, sizeof(cp));
            d.ps_constants[0] = { state.gpu_addr + kOffClearParams, (uint32_t)sizeof(cp),
                                  job.ps->_fs_bin.constant_bti[0] };
        }

        const bool skip_ds_buf = prev_ds_valid && !noBatchOpt &&
            batch->pending > 0 && batch->pending == prev_batch_pending &&
            d.ds.format == prev_ds_format &&
            d.ds.depth_addr == prev_ds_depth_addr &&
            d.ds.stencil_addr == prev_ds_stencil_addr &&
            d.ds.width == prev_ds_w &&
            d.ds.height == prev_ds_h &&
            d.ds.samples == prev_ds_samples;

        const bool force_streamout = batch->pending &&
            ((d.rasterization_disabled != 0) != prev_raster_disabled);
        if (noBatchOpt) {
            d.batch_flags = job.direct_self_read ? NX_CMD_DRAW_ALLOW_SELF_READ : 0u;
        } else {
            d.batch_flags = NX_CMD_DRAW_NO_FABRIC_FLUSH |
                (batch->pending ? NX_CMD_DRAW_NO_PIPELINE_SELECT : 0u) |
                (force_streamout ? NX_CMD_DRAW_FORCE_STREAMOUT : 0u) |
                (batch->sba_valid ? NX_CMD_DRAW_SKIP_SBA_BTPA : 0u) |
                (skip_urb ? NX_CMD_DRAW_SKIP_URB_ALLOC : 0u) |
                (skipVfStall ? NX_CMD_DRAW_SKIP_VF_STALL : 0u) |
                (job.direct_self_read ? NX_CMD_DRAW_ALLOW_SELF_READ : 0u) |
                (reuse_state ? NX_CMD_DRAW_REUSE_STATE : 0u) |
                (reuse_scissor ? NX_CMD_DRAW_REUSE_STATE_SCISSOR : 0u) |
                (skip_ds_buf ? NX_CMD_DRAW_SKIP_DS_BUF : 0u) |
                (alwaysEndFlush ? 0u : end_flush_flag);
        }
        ret = nx_cmd_render_draw(cb, &d);
        if (ret != 0) {
            char rerr[160] = {};
            nx_cmd_render_last_error(rerr, sizeof(rerr));
            nx_oslog_msg("render emit fail ret=%d [%s] rt=%ux%u fmt=%u pitch=%u vc=%u ic=%u fv=%u bi=%u "
                         "idx=%u/%u@%llx sc=%u(%u,%u %ux%u) vb=%u(s0=%u sz0=%u sr0=%u s1=%u sz1=%u sr1=%u) in=%u ds=%u/%ux%u",
                         ret, rerr, d.rt.width, d.rt.height, d.rt.format, d.rt.pitch,
                         d.vertex_count, d.instance_count, d.first_vertex, d.base_instance,
                         d.indices.index_size, d.indices.size, (unsigned long long)d.indices.addr,
                         d.have_scissor, d.scissor_x, d.scissor_y, d.scissor_width, d.scissor_height,
                         d.vertex_buffer_count,
                         d.vertex_buffers[0].stride, d.vertex_buffers[0].size, d.vertex_buffers[0].step_rate,
                         d.vertex_buffers[1].stride, d.vertex_buffers[1].size, d.vertex_buffers[1].step_rate,
                         d.pipe.vs.input_count, d.ds.format, d.ds.width, d.ds.height);
            nx_fail(err, [NSString stringWithFormat:@"NativeXe: render command emit failed (%d: %s)", ret, rerr]);
            break;
        }
        if (skip_urb) batch->urb_skip++; else batch->urb_emit++;
        if (d.vertex_count > batch->dbg_max_vc) batch->dbg_max_vc = d.vertex_count;
        if (d.instance_count > batch->dbg_max_ic) batch->dbg_max_ic = d.instance_count;
        batch->dbg_rt_w = d.rt.width;
        batch->dbg_rt_h = d.rt.height;
        batch->dbg_rt_fmt = d.rt.format;
        if (d.ds.format) batch->dbg_ds_fmt = d.ds.format;
        if (d.indices.index_size) batch->dbg_flags |= 1u;
        if (d.indirect_addr) batch->dbg_flags |= 2u;
        if (reuse_state) batch->dbg_flags |= 4u;
        if (skip_ds_buf) batch->dbg_flags |= 8u;
        if (d.rt.tiled) batch->dbg_flags |= 16u;
        if (d.have_scissor) batch->dbg_flags |= 32u;
        if (!job.draw) batch->dbg_flags |= 64u;
        if (d.fill_lines) batch->dbg_flags |= 128u;
        if (useMRT1 || extraRtMask) batch->dbg_flags |= 256u;
        if (d.topology < 32u) batch->dbg_topo_mask |= (1u << d.topology);
        if (batch->dbg_draw_n < 256u) {
            auto &dr = batch->dbg_draws[batch->dbg_draw_n++];
            dr.vs_size = d.pipe.vs_size;
            dr.fs_size = d.pipe.ps_size;
            dr.vc = d.vertex_count;
            dr.ic = d.instance_count;
            uint32_t tm = 0, vm = 0, pm = 0;
            for (unsigned s = 0; s < NX_MAX_RENDER_TEXTURES && s < 32; s++)
                if (d.sampled_textures[s].addr) tm |= (1u << s);
            for (unsigned s = 0; s < NX_MAX_RENDER_BUFFERS && s < 32; s++) {
                if (d.vs_constants[s].addr) vm |= (1u << s);
                if (d.ps_constants[s].addr) pm |= (1u << s);
            }
            dr.tex_mask = tm;
            dr.vcb_mask = vm;
            dr.pcb_mask = pm;
            dr.batch_flags = d.batch_flags;
            dr.rt_w = (uint16_t)d.rt.width;
            dr.rt_h = (uint16_t)d.rt.height;
            dr.rt_fmt = (uint8_t)d.rt.format;
            dr.ds_fmt = (uint8_t)d.ds.format;
            dr.ds_bits = (uint8_t)((d.ds.depth_test ? 1u : 0u) |
                                   (d.ds.depth_write ? 2u : 0u) |
                                   (d.ds.stencil_test ? 4u : 0u) |
                                   (d.ds.stencil_write ? 8u : 0u) |
                                   (skip_ds_buf ? 16u : 0u) |
                                   (!job.draw ? 32u : 0u) |
                                   (d.rt.tiled ? 64u : 0u) |
                                   (d.have_scissor ? 128u : 0u));
            dr.idx_sz = (uint8_t)d.indices.index_size;
            dr.vb_cnt = (uint8_t)d.vertex_buffer_count;
            dr.ps_disp = (uint8_t)((d.pipe.ps.dispatch_8 ? 1u : 0u) |
                                   (d.pipe.ps.dispatch_16 ? 2u : 0u) |
                                   (d.pipe.ps.dispatch_32 ? 4u : 0u) |
                                   (d.pipe.ps.dispatch_multi ? 8u : 0u) |
                                   (d.pipe.ps.uses_kill ? 16u : 0u) |
                                   (d.pipe.ps.computed_depth_mode ? 32u : 0u));
            dr.ps_var = (uint8_t)d.pipe.ps.num_varying_inputs;
            dr.vs_in = (uint8_t)d.pipe.vs.input_count;
        }
        {
            const char *vnm = (job.ps->_vertexFunction && job.ps->_vertexFunction->_name)
                ? job.ps->_vertexFunction->_name.UTF8String : "-";
            const char *fnm = (job.ps->_fragmentFunction && job.ps->_fragmentFunction->_name)
                ? job.ps->_fragmentFunction->_name.UTF8String : "-";
            strncpy(batch->dbg_last_vs, vnm, sizeof(batch->dbg_last_vs) - 1);
            batch->dbg_last_vs[sizeof(batch->dbg_last_vs) - 1] = '\0';
            strncpy(batch->dbg_last_fs, fnm, sizeof(batch->dbg_last_fs) - 1);
            batch->dbg_last_fs[sizeof(batch->dbg_last_fs) - 1] = '\0';
        }
        {
            /* 实际裁剪区域（viewport 与 scissor 交集），同时用于像素统计和增量快照脏区累积。 */
            uint32_t rx0 = d.x, ry0 = d.y, rx1 = d.x + d.width, ry1 = d.y + d.height;
            if (d.have_scissor) {
                if (d.scissor_x > rx0) rx0 = d.scissor_x;
                if (d.scissor_y > ry0) ry0 = d.scissor_y;
                const uint32_t sx1 = d.scissor_x + d.scissor_width;
                const uint32_t sy1 = d.scissor_y + d.scissor_height;
                if (sx1 < rx1) rx1 = sx1;
                if (sy1 < ry1) ry1 = sy1;
            }
            const uint32_t rw = rx1 > rx0 ? (rx1 - rx0) : 0u;
            const uint32_t rh = ry1 > ry0 ? (ry1 - ry0) : 0u;
            if (rw > 0 && rh > 0 && d.blend.disable_mask != 0xf && !isExtraClear) {
                add_dirty_rect(rx0, ry0, rx1, ry1);
                if (next_needs_full_flush || next_needs_color_flush)
                    clear_flush_dirty();
                else
                    mark_flush_dirty(rx0, ry0, rx1, ry1);
            } else if (next_needs_full_flush || next_needs_color_flush) {
                clear_flush_dirty();
            }
            const uint32_t dkpix = (uint32_t)(((uint64_t)rw * (uint64_t)rh + 512ull) >> 10);
            if (rt.tiled) batch->tile_kpix += dkpix; else batch->lin_kpix += dkpix;
            const char *pname = (job.ps->_fragmentFunction && job.ps->_fragmentFunction->_name)
                ? job.ps->_fragmentFunction->_name.UTF8String
                : (job.ps->_label ? job.ps->_label.UTF8String : "clear");
            if (job.draw && pname) {
                static os_unfair_lock s_ps_lock = OS_UNFAIR_LOCK_INIT;
                static uint64_t s_ps_keys[192];
                static unsigned s_ps_n = 0;
                const char *spec = (job.ps->_fragmentFunction && job.ps->_fragmentFunction->_specializedName)
                    ? job.ps->_fragmentFunction->_specializedName.UTF8String : "-";
                int tslot = -1;
                NSUInteger tfmt = MTLPixelFormatInvalid;
                uint32_t tcnt = 0;
                for (unsigned s = 0; s < NX_MAX_RENDER_TEXTURES; s++) {
                    if (job.ps->_fs_bin.texture_bti[s] && job.textures[s]) {
                        if (tslot < 0) {
                            tslot = (int)s;
                            tfmt = job.textures[s]->_pixelFormat;
                        }
                        tcnt++;
                    }
                }
                uint64_t h = 14695981039346656037ull;
                for (const unsigned char *p = (const unsigned char *)pname; *p; p++)
                    h = (h ^ *p) * 1099511628211ull;
                for (const unsigned char *p = (const unsigned char *)spec; *p; p++)
                    h = (h ^ *p) * 1099511628211ull;
                h ^= ((uint64_t)d.blend.enabled << 40) |
                     ((uint64_t)d.blend.disable_mask << 32) |
                     ((uint64_t)(d.blend.rgb_op & 7) << 28) |
                     ((uint64_t)(d.blend.alpha_op & 7) << 24) |
                     ((uint64_t)(d.blend.src_rgb & 15) << 20) |
                     ((uint64_t)(d.blend.dst_rgb & 15) << 16) |
                     ((uint64_t)(d.blend.src_alpha & 15) << 12) |
                     ((uint64_t)(d.blend.dst_alpha & 15) << 8) |
                     ((uint64_t)(tcnt & 15) << 4) |
                     ((uint64_t)(job.reads_target ? 1u : 0u));
                h = (h * 1099511628211ull) ^ (uint64_t)colorFmt;
                h = (h * 1099511628211ull) ^ (uint64_t)tfmt;
                bool logPs = false;
                os_unfair_lock_lock(&s_ps_lock);
                bool seen = false;
                for (unsigned k = 0; k < s_ps_n; k++) {
                    if (s_ps_keys[k] == h) { seen = true; break; }
                }
                if (!seen && s_ps_n < 192) {
                    s_ps_keys[s_ps_n++] = h;
                    logPs = true;
                }
                os_unfair_lock_unlock(&s_ps_lock);
                if (logPs) {
                    nx_oslog_msg("pipe-stat: ps=%s spec=%s bl=%u op=%u/%u rgb=%u,%u a=%u,%u mask=0x%x "
                                 "cfmt=%lu rt_t=%d t%d=%lu tn=%u rd=%d",
                                 pname, spec, (unsigned)d.blend.enabled,
                                 (unsigned)d.blend.rgb_op, (unsigned)d.blend.alpha_op,
                                 (unsigned)d.blend.src_rgb, (unsigned)d.blend.dst_rgb,
                                 (unsigned)d.blend.src_alpha, (unsigned)d.blend.dst_alpha,
                                 (unsigned)d.blend.disable_mask, (unsigned long)colorFmt,
                                 (int)rt.tiled, tslot, (unsigned long)tfmt, tcnt,
                                 (int)job.reads_target);
                }
            }
            if (pname) {
                unsigned pi = batch->ps_n;
                for (unsigned k = 0; k < batch->ps_n; k++) {
                    if (batch->ps_names[k] == pname || strcmp(batch->ps_names[k], pname) == 0) {
                        pi = k; break;
                    }
                }
                if (pi < 8) {
                    if (pi == batch->ps_n) {
                        batch->ps_names[pi] = pname;
                        batch->ps_kpix[pi] = 0;
                        batch->ps_draws[pi] = 0;
                        batch->ps_n++;
                    }
                    batch->ps_kpix[pi] += dkpix;
                    batch->ps_draws[pi]++;
                }
            }
        }
        batch->last_vs_urb_size = eff_vs_urb;
        batch->urb_valid = true;
        batch->sba_valid = true;
        batch->pending++;
        if (!reuse_state || reuse_scissor) {
            batch->slice++;
            prev_ds_valid = true;
            prev_ds_format = d.ds.format;
            prev_ds_depth_addr = d.ds.depth_addr;
            prev_ds_stencil_addr = d.ds.stencil_addr;
            prev_ds_w = d.ds.width;
            prev_ds_h = d.ds.height;
            prev_ds_samples = d.ds.samples;
            if (prevDrawGuard.ptr && job.draw) {
                memcpy(prevDrawGuard.ptr, &d, sizeof(d));
                clear_prim_fields(*prevDrawGuard.ptr);
                prev_instr_base = batch->instr_base;
                prev_instr_pages = batch->instr_pages;
                has_prev_draw = true;
            } else {
                has_prev_draw = false;
            }
        }
        prev_batch_pending = batch->pending;
        prev_raster_disabled = (d.rasterization_disabled != 0);
        prev_end_no_stall = (!noBatchOpt && !alwaysEndFlush && end_flush_flag == NX_CMD_DRAW_NO_END_STALL);
    }

    if (ret == 0 && useBatchSnap && !snapCpuFallback && (snapGpuSynced || batchSnapHit) && lastSnapTexBo) {
        int dstSlot = -1;
        for (int si = 0; si < NX_BATCH_SNAP_SLOTS; si++) {
            auto &e = batch->snaps[si];
            if (e.valid && e.color_bo == _colorTexture->_bo &&
                e.color_sid == color_sid && e.color_level == _colorLevel &&
                e.w == rt.width && e.h == rt.height) {
                dstSlot = si;
                break;
            }
        }
        if (dstSlot < 0) {
            uint32_t oldest = UINT32_MAX;
            for (int si = 0; si < NX_BATCH_SNAP_SLOTS; si++) {
                if (!batch->snaps[si].valid) {
                    dstSlot = si;
                    break;
                }
                if (batch->snap_lru[si] < oldest) {
                    oldest = batch->snap_lru[si];
                    dstSlot = si;
                }
            }
        }
        if (dstSlot >= 0) {
            auto &e = batch->snaps[dstSlot];
            e.valid = true;
            e.color_bo = _colorTexture->_bo;
            e.color_sid = color_sid;
            e.color_level = _colorLevel;
            e.tex_bo = lastSnapTexBo;
            e.w = rt.width;
            e.h = rt.height;
            memcpy(e.dirty, dirtyRow, sizeof(dirtyRow));
            batch->snap_lru[dstSlot] = ++batch->snap_clock;
        }
    }
    for (NSUInteger ri = 0; ri < NX_MAX_COLOR_TARGETS && ret == 0; ri++) {
        NXTexture *srcTex = (ri == 0) ? _colorTexture : (ri == 1 ? _colorTexture1 : _colorTextureExtra[ri]);
        const MTLStoreAction sa = (ri == 0) ? _storeAction : (ri == 1 ? _storeAction1 : _storeActionExtra[ri]);
        NXTexture *resTex = (ri == 0) ? _resolveTexture : _resolveTextureExtra[ri];
        const NSUInteger resLv = (ri == 0) ? _resolveLevel : _resolveLevelExtra[ri];
        if (!srcTex || !resTex ||
            (sa != MTLStoreActionMultisampleResolve &&
             sa != MTLStoreActionStoreAndMultisampleResolve) ||
            srcTex.sampleCount <= 1)
            continue;
        const nx_cmd_render_target &srcRt = (ri == 0) ? rt : (ri == 1 ? rt1 : rtExtra[ri]);
        NXRenderPipelineState *resPs = [dev nx_resolvePipelineWithSampleCount:srcTex.sampleCount
                                                                  colorFormat:resTex->_pixelFormat
                                                                        error:err];
        if (!resPs) {
            ret = -ENOTSUP;
            break;
        }
        if (batch->pending &&
            (batch->slice >= NX_RENDER_STATE_SLICES ||
             batch->n_bos >= NX_RENDER_BATCH_MAX_BOS - 6)) {
            ret = flush_batch(batch->slice >= NX_RENDER_STATE_SLICES ? 2u : 1u);
            if (ret == 0)
                clear_flush_dirty();
        }
        if (ret != 0)
            break;
        if (batch->pending)
            nx_cmd_render_color_flush(batch->cb);
        const uint64_t rvs = nx_bo_gpu_addr(resPs->_vs_bo);
        const uint64_t rps = nx_bo_gpu_addr(resPs->_fs_bo);
        const uint32_t rvs_urb = resPs->_vs_bin.vs.urb_entry_size ? resPs->_vs_bin.vs.urb_entry_size : 1u;
        add_batch_bo(srcTex->_bo, false);
        add_batch_bo(resTex->_bo, true);
        add_batch_bo(resPs->_vs_bo, false);
        add_batch_bo(resPs->_fs_bo, false);
        nx_cmd_state_mem rstate = {};
        rstate.pci_device = pci_device;
        rstate.urb_size_kb = urb_size_kb;
        apply_state_slice(rstate, batch->slice);
        ensure_instr_range(0, rvs, resPs->_vs_bin.size, rps, resPs->_fs_bin.size);
        rstate.instr_base = batch->instr_base;
        rstate.instr_pages = batch->instr_pages;
        nx_cmd_draw_3d rd = {};
        rd.state = &rstate;
        rd.rt.addr = nx_bo_gpu_addr(resTex->_bo);
        rd.rt.width = (uint32_t)resTex->_width;
        rd.rt.height = (uint32_t)resTex->_height;
        rd.rt.pitch = (uint32_t)resTex->_bytesPerRow;
        rd.rt.format = nx_render_cmd_format(resTex->_pixelFormat);
        rd.rt.levels = 1;
        rd.rt.tiled = resTex->_tiled ? 1u : 0u;
        rd.rt.samples = 1;
        if (resLv && resLv < resTex.mipmapLevelCount) {
            const nx_cmd_texture_level &rlv = resTex->_levels[resLv];
            if (rlv.width && rlv.height && rlv.pitch && rlv.offset) {
                rd.rt.width = rlv.width;
                rd.rt.height = rlv.height;
                rd.rt.pitch = rlv.pitch;
                rd.rt.offset = rlv.offset;
            }
        }
        rd.sampled_textures[0] = srcRt;
        rd.sampled_textures[0].levels = 1;
        rd.width = rd.rt.width;
        rd.height = rd.rt.height;
        rd.pipe.vs_addr = rvs;
        rd.pipe.vs_size = resPs->_vs_bin.size;
        rd.pipe.vs = resPs->_vs_bin.vs;
        rd.pipe.ps_addr = rps;
        rd.pipe.ps_size = resPs->_fs_bin.size;
        rd.pipe.ps = resPs->_fs_bin.ps;
        rd.vertex_count = 3;
        rd.instance_count = 1;
        rd.flip_y = 1;
        const bool res_skip_urb = batch->urb_valid && batch->last_vs_urb_size == rvs_urb;
        rd.batch_flags = NX_CMD_DRAW_NO_FABRIC_FLUSH |
            (batch->pending ? NX_CMD_DRAW_NO_PIPELINE_SELECT : 0u) |
            (batch->sba_valid ? NX_CMD_DRAW_SKIP_SBA_BTPA : 0u) |
            (res_skip_urb ? NX_CMD_DRAW_SKIP_URB_ALLOC : 0u) |
            NX_CMD_DRAW_COLOR_ONLY_FLUSH;
        rd.texture_bti[0] = resPs->_fs_bin.texture_bti[0];
        ret = nx_cmd_render_draw(batch->cb, &rd);
        if (ret == 0) {
            batch->last_vs_urb_size = rvs_urb;
            batch->urb_valid = true;
            batch->sba_valid = true;
            batch->pending++;
            batch->slice++;
        } else {
            char rerr[256] = {};
            nx_cmd_render_last_error(rerr, sizeof(rerr));
            nx_fail(err, [NSString stringWithFormat:@"NativeXe: MSAA resolve[%lu] draw failed: %s",
                          (unsigned long)ri, rerr[0] ? rerr : "unknown"]);
        }
    }
    if (ret == 0) {
        const bool doDepthRes = _depthTexture && _depthResolveTexture &&
            (_depthStoreAction == MTLStoreActionMultisampleResolve ||
             _depthStoreAction == MTLStoreActionStoreAndMultisampleResolve) &&
            _depthTexture.sampleCount > 1 && _depthTexture->_bo && _depthResolveTexture->_bo;
        NXTexture *srcStencilTex = _stencilTexture ? _stencilTexture
            : ((passDepthFmt == MTLPixelFormatDepth32Float_Stencil8 ||
                passDepthFmt == MTLPixelFormatDepth24Unorm_Stencil8) ? _depthTexture : nil);
        nx_bo *srcStencilBo = srcStencilTex
            ? (srcStencilTex->_stencil_bo ? srcStencilTex->_stencil_bo : srcStencilTex->_bo) : NULL;
        nx_bo *resStencilBo = _stencilResolveTexture
            ? (_stencilResolveTexture->_stencil_bo ? _stencilResolveTexture->_stencil_bo
                                                   : _stencilResolveTexture->_bo) : NULL;
        const bool doStencilRes = srcStencilTex && _stencilResolveTexture &&
            (_stencilStoreAction == MTLStoreActionMultisampleResolve ||
             _stencilStoreAction == MTLStoreActionStoreAndMultisampleResolve) &&
            srcStencilTex.sampleCount > 1 && srcStencilBo && resStencilBo;

        auto emit_ds_resolve = [&](bool depthOn, bool stencilOn) -> int {
            NXTexture *targetTex = depthOn ? _depthResolveTexture : _stencilResolveTexture;
            const NSUInteger samples = depthOn ? _depthTexture.sampleCount : srcStencilTex.sampleCount;
            const MTLPixelFormat dFmt = depthOn ? _depthResolveTexture->_pixelFormat : MTLPixelFormatInvalid;
            const MTLPixelFormat sFmt = stencilOn ? _stencilResolveTexture->_pixelFormat : MTLPixelFormatInvalid;
            const BOOL sampleDepthForIdx = stencilOn && !depthOn &&
                _stencilResolveFilter == MTLMultisampleStencilResolveFilterDepthResolvedSample &&
                doDepthRes && _depthResolveFilter != MTLMultisampleDepthResolveFilterSample0 &&
                _depthTexture.sampleCount == srcStencilTex.sampleCount;
            NXRenderPipelineState *resPs = [dev nx_depthStencilResolvePipelineWithSampleCount:samples
                                                                                  depthFormat:dFmt
                                                                                  depthFilter:_depthResolveFilter
                                                                                stencilFormat:sFmt
                                                                                stencilFilter:_stencilResolveFilter
                                                                          sampleDepthForIndex:sampleDepthForIdx
                                                                                        error:err];
            if (!resPs)
                return -ENOTSUP;
            NXTexture *dummy = [dev nx_dsResolveDummyTextureWithWidth:targetTex->_width
                                                              height:targetTex->_height];
            if (!dummy || !dummy->_bo) {
                nx_fail(err, @"NativeXe: failed to allocate dummy RT for D/S MSAA resolve");
                return -ENOMEM;
            }
            if (batch->pending &&
                (batch->slice >= NX_RENDER_STATE_SLICES ||
                 batch->n_bos >= NX_RENDER_BATCH_MAX_BOS - 8)) {
                int fr = flush_batch(batch->slice >= NX_RENDER_STATE_SLICES ? 2u : 1u);
                if (fr != 0)
                    return fr;
                clear_flush_dirty();
            }
            if (batch->pending)
                nx_cmd_render_barrier(batch->cb);
            const uint64_t rvs = nx_bo_gpu_addr(resPs->_vs_bo);
            const uint64_t rps = nx_bo_gpu_addr(resPs->_fs_bo);
            const uint32_t rvs_urb = resPs->_vs_bin.vs.urb_entry_size ? resPs->_vs_bin.vs.urb_entry_size : 1u;
            add_batch_bo(dummy->_bo, true);
            add_batch_bo(resPs->_vs_bo, false);
            add_batch_bo(resPs->_fs_bo, false);
            if (depthOn) {
                add_batch_bo(_depthTexture->_bo, false);
                add_batch_bo(_depthResolveTexture->_bo, true);
                if (_depthResolveTexture->_stencil_bo)
                    add_batch_bo(_depthResolveTexture->_stencil_bo, stencilOn);
            }
            if (stencilOn) {
                add_batch_bo(srcStencilBo, false);
                add_batch_bo(resStencilBo, true);
                if (sampleDepthForIdx)
                    add_batch_bo(_depthTexture->_bo, false);
            }
            nx_cmd_state_mem rstate = {};
            rstate.pci_device = pci_device;
            rstate.urb_size_kb = urb_size_kb;
            apply_state_slice(rstate, batch->slice);
            ensure_instr_range(0, rvs, resPs->_vs_bin.size, rps, resPs->_fs_bin.size);
            rstate.instr_base = batch->instr_base;
            rstate.instr_pages = batch->instr_pages;
            nx_cmd_draw_3d rd = {};
            rd.state = &rstate;
            rd.rt.addr = nx_bo_gpu_addr(dummy->_bo);
            rd.rt.width = (uint32_t)dummy->_width;
            rd.rt.height = (uint32_t)dummy->_height;
            rd.rt.pitch = (uint32_t)dummy->_bytesPerRow;
            rd.rt.format = nx_render_cmd_format(dummy->_pixelFormat);
            rd.rt.levels = 1;
            rd.rt.tiled = dummy->_tiled ? 1u : 0u;
            rd.rt.samples = 1;
            rd.blend.disable_mask = 0xf;
            rd.width = rd.rt.width;
            rd.height = rd.rt.height;
            rd.pipe.vs_addr = rvs;
            rd.pipe.vs_size = resPs->_vs_bin.size;
            rd.pipe.vs = resPs->_vs_bin.vs;
            rd.pipe.ps_addr = rps;
            rd.pipe.ps_size = resPs->_fs_bin.size;
            rd.pipe.ps = resPs->_fs_bin.ps;
            rd.vertex_count = 3;
            rd.instance_count = 1;
            rd.flip_y = 1;

            auto fill_src_depth = [&](nx_cmd_render_target &st) {
                st.addr = nx_bo_gpu_addr(_depthTexture->_bo);
                st.width = (uint32_t)_depthTexture->_width;
                st.height = (uint32_t)_depthTexture->_height;
                st.pitch = (uint32_t)_depthTexture->_bytesPerRow;
                st.format = nx_render_depth_sampled_format(_depthTexture->_pixelFormat);
                st.levels = 1;
                st.tiled = 1;
                st.samples = (uint32_t)_depthTexture.sampleCount;
                st.is_depth = 1;
            };
            auto fill_src_stencil = [&](nx_cmd_render_target &st) {
                st.addr = nx_bo_gpu_addr(srcStencilBo);
                st.width = (uint32_t)srcStencilTex->_width;
                st.height = (uint32_t)srcStencilTex->_height;
                st.pitch = (uint32_t)srcStencilTex->_stencilBytesPerRow;
                st.format = NX_CMD_FMT_R8_UINT;
                st.levels = 1;
                st.tiled = 1;
                st.samples = (uint32_t)srcStencilTex.sampleCount;
                st.is_stencil = 1;
            };

            if (depthOn && stencilOn) {
                const uint32_t dfmt = nx_render_ds_format(dFmt, dFmt);
                rd.ds.format = dfmt;
                rd.ds.has_depth = 1;
                rd.ds.has_stencil = 1;
                rd.ds.depth_addr = nx_bo_gpu_addr(_depthResolveTexture->_bo);
                rd.ds.stencil_addr = nx_bo_gpu_addr(resStencilBo);
                fill_src_depth(rd.sampled_textures[0]);
                fill_src_stencil(rd.sampled_textures[1]);
                rd.texture_bti[0] = resPs->_fs_bin.texture_bti[0];
                rd.texture_bti[1] = resPs->_fs_bin.texture_bti[1];
            } else if (depthOn) {
                const bool resCombined = (dFmt == MTLPixelFormatDepth32Float_Stencil8 ||
                                          dFmt == MTLPixelFormatDepth24Unorm_Stencil8);
                rd.ds.format = nx_render_ds_format(dFmt, resCombined ? dFmt : MTLPixelFormatInvalid);
                rd.ds.has_depth = 1;
                rd.ds.has_stencil = resCombined ? 1u : 0u;
                rd.ds.depth_addr = nx_bo_gpu_addr(_depthResolveTexture->_bo);
                rd.ds.stencil_addr = resCombined ? nx_bo_gpu_addr(_depthResolveTexture->_stencil_bo) : 0;
                fill_src_depth(rd.sampled_textures[0]);
                rd.texture_bti[0] = resPs->_fs_bin.texture_bti[0];
            } else {
                rd.ds.format = NX_CMD_DS_STENCIL8;
                rd.ds.has_depth = 0;
                rd.ds.has_stencil = 1;
                rd.ds.stencil_addr = nx_bo_gpu_addr(resStencilBo);
                fill_src_stencil(rd.sampled_textures[0]);
                rd.texture_bti[0] = resPs->_fs_bin.texture_bti[0];
                if (sampleDepthForIdx) {
                    fill_src_depth(rd.sampled_textures[1]);
                    rd.texture_bti[1] = resPs->_fs_bin.texture_bti[1];
                }
            }
            rd.ds.width = rd.rt.width;
            rd.ds.height = rd.rt.height;
            rd.ds.samples = 1;
            if (depthOn) {
                rd.ds.depth_test = 1;
                rd.ds.depth_write = 1;
                rd.ds.depth_compare = NX_CMP_ALWAYS;
            }
            if (stencilOn) {
                nx_cmd_stencil_face face{};
                face.compare = NX_CMP_ALWAYS;
                face.fail = NX_STENCIL_KEEP;
                face.depth_fail = NX_STENCIL_KEEP;
                face.pass = NX_STENCIL_REPLACE;
                face.read_mask = 0xff;
                face.write_mask = 0xff;
                rd.ds.stencil_test = 1;
                rd.ds.stencil_write = 1;
                rd.ds.front = face;
                rd.ds.back = face;
            }
            const bool res_skip_urb = batch->urb_valid && batch->last_vs_urb_size == rvs_urb;
            rd.batch_flags = NX_CMD_DRAW_NO_FABRIC_FLUSH |
                (batch->pending ? NX_CMD_DRAW_NO_PIPELINE_SELECT : 0u) |
                (batch->sba_valid ? NX_CMD_DRAW_SKIP_SBA_BTPA : 0u) |
                (res_skip_urb ? NX_CMD_DRAW_SKIP_URB_ALLOC : 0u);
            int r = nx_cmd_render_draw(batch->cb, &rd);
            if (r == 0) {
                batch->last_vs_urb_size = rvs_urb;
                batch->urb_valid = true;
                batch->sba_valid = true;
                batch->pending++;
                batch->slice++;
            } else {
                char rerr[256] = {};
                nx_cmd_render_last_error(rerr, sizeof(rerr));
                nx_fail(err, [NSString stringWithFormat:@"NativeXe: D/S MSAA resolve draw failed: %s",
                              rerr[0] ? rerr : "unknown"]);
            }
            return r;
        };

        const bool combinedDSRes = doDepthRes && doStencilRes &&
            _depthResolveTexture == _stencilResolveTexture &&
            _depthTexture == srcStencilTex &&
            (_depthResolveTexture->_pixelFormat == MTLPixelFormatDepth32Float_Stencil8 ||
             _depthResolveTexture->_pixelFormat == MTLPixelFormatDepth24Unorm_Stencil8);
        if (combinedDSRes) {
            ret = emit_ds_resolve(true, true);
        } else {
            if (doDepthRes)
                ret = emit_ds_resolve(true, false);
            if (ret == 0 && doStencilRes)
                ret = emit_ds_resolve(false, true);
        }
    }
    batch->enc_ns += (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t_enc0);
    return ret;
}

- (void)setColorStoreAction:(MTLStoreAction)action atIndex:(NSUInteger)colorAttachmentIndex
{
    if (colorAttachmentIndex == 0)
        _storeAction = action;
    else if (colorAttachmentIndex == 1)
        _storeAction1 = action;
    else if (colorAttachmentIndex < NX_MAX_COLOR_TARGETS)
        _storeActionExtra[colorAttachmentIndex] = action;
}

- (void)setDepthStoreAction:(MTLStoreAction)action
{
    _depthStoreAction = action;
}

- (void)setStencilStoreAction:(MTLStoreAction)action
{
    _stencilStoreAction = action;
}

- (void)setColorResolveTexture:(id<MTLTexture>)texture
                         slice:(NSUInteger)slice
                    depthPlane:(NSUInteger)depthPlane
                         level:(NSUInteger)level
                       yInvert:(BOOL)yInvert
                       atIndex:(NSUInteger)colorAttachmentIndex
{
    (void)depthPlane;
    (void)yInvert;
    if (colorAttachmentIndex >= NX_MAX_COLOR_TARGETS ||
        ![texture isKindOfClass:[NXTexture class]] ||
        texture.device != _device)
        return;
    if (colorAttachmentIndex == 0) {
        _resolveTexture = (NXTexture *)texture;
        _resolveLevel = level;
        _resolveSlice = slice;
    } else {
        _resolveTextureExtra[colorAttachmentIndex] = (NXTexture *)texture;
        _resolveLevelExtra[colorAttachmentIndex] = level;
        _resolveSliceExtra[colorAttachmentIndex] = slice;
    }
}

- (void)setDepthResolveTexture:(id<MTLTexture>)texture
                         slice:(NSUInteger)slice
                    depthPlane:(NSUInteger)depthPlane
                         level:(NSUInteger)level
                       yInvert:(BOOL)yInvert
{
    (void)depthPlane;
    (void)yInvert;
    if (![texture isKindOfClass:[NXTexture class]] || texture.device != _device) {
        _depthResolveTexture = nil;
        return;
    }
    _depthResolveTexture = (NXTexture *)texture;
    _depthResolveLevel = level;
    _depthResolveSlice = slice;
}

- (void)setStencilResolveTexture:(id<MTLTexture>)texture
                           slice:(NSUInteger)slice
                      depthPlane:(NSUInteger)depthPlane
                           level:(NSUInteger)level
                         yInvert:(BOOL)yInvert
{
    (void)depthPlane;
    (void)yInvert;
    if (![texture isKindOfClass:[NXTexture class]] || texture.device != _device) {
        _stencilResolveTexture = nil;
        return;
    }
    _stencilResolveTexture = (NXTexture *)texture;
    _stencilResolveLevel = level;
    _stencilResolveSlice = slice;
}

- (void)setViewports:(const MTLViewport *)viewports count:(NSUInteger)count
{
    if (viewports && count > 0)
        [self setViewport:viewports[0]];
}

- (void)setScissorRects:(const MTLScissorRect *)scissorRects count:(NSUInteger)count
{
    if (scissorRects && count > 0)
        [self setScissorRect:scissorRects[0]];
}

- (void)setVertexSamplerState:(id<MTLSamplerState>)sampler
                  lodMinClamp:(float)lodMinClamp
                  lodMaxClamp:(float)lodMaxClamp
                      atIndex:(NSUInteger)index
{
    if (index < NX_MAX_RENDER_SAMPLERS) {
        _vertexSamplers[index] = [sampler isKindOfClass:[NXSamplerState class]] &&
            sampler.device == _device ? (NXSamplerState *)sampler : nil;
        _haveVertexSamplerLod[index] = true;
        _vertexSamplerLodMin[index] = lodMinClamp;
        _vertexSamplerLodMax[index] = lodMaxClamp;
    }
}

@end
