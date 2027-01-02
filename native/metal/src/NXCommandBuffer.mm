// SPDX-License-Identifier: BSD-2-Clause
// NativeXe — NXBuffer / NXComputeCommandEncoder / NXCommandBuffer。
//
// commit 的一次提交等价于：
//   AIR -> NIR -> nx_compile -> Xe code BO
//   nx_cmd_emit_compute（InlineData 填 buffer 的 GPU VA）-> EXECBUFFER2(softpin) -> GEM_WAIT
// commit 异步返回：设备级串行队列上执行 nx_run（Scheduled -> 执行各 encoder -> Completed/Error），
// waitUntilCompleted 返回时结果已在 CPU 映射里可见。

#import "NXMetal.h"

#include "nx_cmd.h"

#include <IOSurface/IOSurface.h>
#include <atomic>
#include <errno.h>
#include <os/lock.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <utility>
#include <vector>

namespace {

std::atomic<int> g_nx_ws_marks_on{-1};
std::atomic<uint64_t> g_nx_ws_marks_checked{0};
os_unfair_lock g_nx_ws_mark_lock = OS_UNFAIR_LOCK_INIT;
NSCountedSet<NSNumber *> *g_nx_ws_pending_holds = nil;

bool nx_ws_kernel_waits(void)
{
    static int disabled = -1;
    if (disabled < 0) {
        const char *off = getenv("NX_WS_NO_MARK");
        disabled = (off && *off && strcmp(off, "0") != 0) ? 1 : 0;
    }
    if (disabled)
        return false;
    const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    const int cur = g_nx_ws_marks_on.load(std::memory_order_relaxed);
    const uint64_t last = g_nx_ws_marks_checked.load(std::memory_order_relaxed);
    if (cur < 0 || now - last > 1000000000ull) {
        /* 能力探测：内核 'XGDR' selector 1 仅对显示合成器在 surface_gpu_on=1 时返回 0，
         * 其他进程或关闭时返回 -ENOTSUP，无需按进程名特判。 */
        const int on = (nx_ws_surface_mark(0, 0) == 0) ? 1 : 0;
        if (on == 1)
            nx_ca_pacing_activate();
        const int prev = g_nx_ws_marks_on.exchange(on, std::memory_order_relaxed);
        if (prev != on && (prev >= 0 || on == 1)) {
            nx_oslog_msg("wsmark: %s",
                         on ? "enabled (swap waits in XeGfxAccel via XGDR selector 1)"
                            : "disabled (waiting for each composite)");
        }
        g_nx_ws_marks_checked.store(now, std::memory_order_relaxed);
        return on == 1;
    }
    return cur == 1;
}

void nx_ws_mark_pending(NXCommandBuffer *cb)
{
    if (!cb || !cb->_encoders.count)
        return;
    NSMutableSet<NSNumber *> *ids = nil;
    for (id enc in cb->_encoders) {
        if ([enc isKindOfClass:[NXRenderCommandEncoder class]]) {
            NXRenderCommandEncoder *re = (NXRenderCommandEncoder *)enc;
            NXTexture *cts[NX_MAX_COLOR_TARGETS] = { re->_colorTexture, re->_colorTexture1 };
            for (NSUInteger ci = 2; ci < NX_MAX_COLOR_TARGETS; ci++)
                cts[ci] = re->_colorTextureExtra[ci];
            for (NSUInteger k = 0; k < NX_MAX_COLOR_TARGETS; k++) {
                NXTexture *ct = cts[k];
                if (ct && ct->_surface) {
                    const uint32_t sid = IOSurfaceGetID(ct->_surface);
                    if (sid) {
                        if (!ids)
                            ids = [NSMutableSet new];
                        [ids addObject:@(sid)];
                    }
                }
            }
        } else if ([enc isKindOfClass:[NXBlitCommandEncoder class]]) {
            NSSet<NSNumber *> *wids = ((NXBlitCommandEncoder *)enc)->_writtenSurfaceIDs;
            if (wids.count) {
                if (!ids)
                    ids = [NSMutableSet new];
                [ids unionSet:wids];
            }
        }
    }
    if (!ids.count)
        return;
    NSArray<NSNumber *> *list = ids.allObjects;
    os_unfair_lock_lock(&g_nx_ws_mark_lock);
    if (!g_nx_ws_pending_holds)
        g_nx_ws_pending_holds = [NSCountedSet new];
    for (NSNumber *n in list) {
        [g_nx_ws_pending_holds addObject:n];
        (void)nx_ws_surface_mark(n.unsignedIntValue, 1);
    }
    os_unfair_lock_unlock(&g_nx_ws_mark_lock);
    cb->_wsMarkedSurfaces = list;
}

void nx_ws_mark_ready(NXCommandBuffer *cb)
{
    if (!cb || !cb->_wsMarkedSurfaces.count)
        return;
    NSArray<NSNumber *> *list = cb->_wsMarkedSurfaces;
    cb->_wsMarkedSurfaces = nil;
    os_unfair_lock_lock(&g_nx_ws_mark_lock);
    for (NSNumber *n in list) {
        [g_nx_ws_pending_holds removeObject:n];
        if ([g_nx_ws_pending_holds countForObject:n] == 0)
            (void)nx_ws_surface_mark(n.unsignedIntValue, 0);
    }
    os_unfair_lock_unlock(&g_nx_ws_mark_lock);
}

static bool nx_cb_vram_tag_enabled(void)
{
    static std::atomic<uint64_t> last_chk{0};
    static std::atomic<int> enabled{1};
    const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t prev = last_chk.load(std::memory_order_relaxed);
    if (now - prev > 1000000000ull &&
        last_chk.compare_exchange_strong(prev, now, std::memory_order_relaxed)) {
        enabled.store(access("/Library/XeGfx/novramtag", F_OK) != 0 ? 1 : 0, std::memory_order_relaxed);
    }
    return enabled.load(std::memory_order_relaxed) != 0;
}

static void nx_vram_tag_publish(NXCommandBuffer *cb)
{
    if (!cb || !cb->_device || !cb->_device->_dev || !cb->_encoders.count ||
        cb->_wsKernelWaits || !nx_cb_vram_tag_enabled())
        return;
    auto publish_tex = [&](NXTexture *ct) {
        if (!ct || !ct->_surface || !ct->_bo)
            return;
        if (ct->_surfaceBO && (ct->_surfaceBO->_isFlink || ct->_surfaceBO->_isShmem))
            return;
        if (ct->_surfaceBO && ct->_surfaceBO->_vramTagPublished)
            return;
        const uint32_t sid = IOSurfaceGetID(ct->_surface);
        if (!sid || ct->_bufferOffset >= 4096u)
            return;
        uint32_t flink = 0;
        char ferr[128] = {};
        if (nx_bo_flink(cb->_device->_dev, ct->_bo, &flink, ferr, sizeof(ferr)) != 0 || flink == 0)
            return;
        struct nx_vram_tag tag{};
        tag.magic = NX_VRAM_TAG_MAGIC;
        tag.flink = flink;
        tag.surface_id = sid;
        tag.seed = IOSurfaceGetSeed(ct->_surface);
        tag.width = (uint32_t)ct->_width;
        tag.height = (uint32_t)ct->_height;
        tag.bpr = (uint32_t)ct->_bytesPerRow;
        tag.fmt = (uint32_t)ct->_pixelFormat;
        tag.plane = (uint32_t)ct->_surfacePlane;
        tag.offset = (uint32_t)ct->_bufferOffset;
        CFDataRef data = CFDataCreate(kCFAllocatorDefault, (const UInt8 *)&tag, sizeof(tag));
        if (data) {
            IOSurfaceSetValue(ct->_surface, CFSTR("NXVramTag"), data);
            CFRelease(data);
            if (ct->_surfaceBO)
                ct->_surfaceBO->_vramTagPublished = YES;
        }
    };
    for (id enc in cb->_encoders) {
        if ([enc isKindOfClass:[NXRenderCommandEncoder class]]) {
            NXRenderCommandEncoder *re = (NXRenderCommandEncoder *)enc;
            publish_tex(re->_colorTexture);
            publish_tex(re->_colorTexture1);
            for (NSUInteger ci = 2; ci < NX_MAX_COLOR_TARGETS; ci++)
                publish_tex(re->_colorTextureExtra[ci]);
        } else if ([enc isKindOfClass:[NXBlitCommandEncoder class]]) {
            NXBlitCommandEncoder *be = (NXBlitCommandEncoder *)enc;
            for (NXTexture *t in be->_writtenTextures)
                publish_tex(t);
        }
    }
}

static bool nx_cb_has_event_wait(NXCommandBuffer *cb)
{
    if (!cb || !cb->_encoders.count)
        return false;
    for (id enc in cb->_encoders) {
        if ([enc isKindOfClass:[NXEventOp class]] && !((NXEventOp *)enc)->_signal)
            return true;
    }
    return false;
}

static bool nx_cb_has_event_signal(NXCommandBuffer *cb)
{
    if (!cb || !cb->_encoders.count)
        return false;
    for (id enc in cb->_encoders) {
        if ([enc isKindOfClass:[NXEventOp class]] && ((NXEventOp *)enc)->_signal)
            return true;
    }
    return false;
}

static bool nx_cb_writes_iosurface_for_commit(NXCommandBuffer *cb)
{
    if (!cb || !cb->_encoders.count || cb->_wsKernelWaits)
        return false;
    bool writesSurface = false;
    for (id enc in cb->_encoders) {
        if ([enc isKindOfClass:[NXEventOp class]]) {
            if (!((NXEventOp *)enc)->_signal)
                return false; /* 避免等待尚未由调用方触发的 MTLSharedEvent 导致死锁 */
            continue;
        }
        if ([enc isKindOfClass:[NXRenderCommandEncoder class]]) {
            NXRenderCommandEncoder *re = (NXRenderCommandEncoder *)enc;
            if ((re->_colorTexture && re->_colorTexture->_surface) ||
                (re->_colorTexture1 && re->_colorTexture1->_surface)) {
                writesSurface = true;
            } else {
                for (NSUInteger ci = 2; ci < NX_MAX_COLOR_TARGETS; ci++) {
                    if (re->_colorTextureExtra[ci] && re->_colorTextureExtra[ci]->_surface) {
                        writesSurface = true;
                        break;
                    }
                }
            }
        } else if ([enc isKindOfClass:[NXBlitCommandEncoder class]]) {
            NXBlitCommandEncoder *be = (NXBlitCommandEncoder *)enc;
            if (be->_writtenSurfaceIDs.count > 0)
                writesSurface = true;
        } else if ([enc isKindOfClass:[NXComputeCommandEncoder class]]) {
            NXComputeCommandEncoder *ce = (NXComputeCommandEncoder *)enc;
            for (NXComputeDispatch *d in ce->_dispatches) {
                for (unsigned s = 0; s < NX_MAX_COMPUTE_TEXTURES; s++) {
                    if ([d->_textures[s] isKindOfClass:[NXTexture class]] &&
                        ((NXTexture *)d->_textures[s])->_surface) {
                        writesSurface = true;
                        break;
                    }
                }
                if (writesSurface)
                    break;
            }
        }
    }
    return writesSurface;
}

static bool nx_cb_needs_sync_completion(NXCommandBuffer *cb)
{
    if (!cb || !cb->_encoders.count)
        return false;
    if (nx_cb_writes_iosurface_for_commit(cb))
        return true;
    for (id enc in cb->_encoders) {
        if ([enc isKindOfClass:[NXEventOp class]])
            return true;
    }
    return false;
}

static void nx_cb_track_inflight(NXCommandBuffer *cb)
{
    if (!cb || !cb->_encoders.count)
        return;
    NSMutableArray *list = [NSMutableArray new];
    NSMutableArray *wbufs = nil;
    auto add_res = [&](id res) {
        if (!res)
            return;
        if ([res isKindOfClass:[NXTexture class]]) {
            for (NXTexture *t = (NXTexture *)res; t; t = t->_parentTexture) {
                if ([list indexOfObjectIdenticalTo:t] == NSNotFound) {
                    [list addObject:t];
                    __atomic_fetch_add(&t->_inFlightUses, 1, __ATOMIC_RELEASE);
                }
                if (t->_buffer && [list indexOfObjectIdenticalTo:t->_buffer] == NSNotFound) {
                    [list addObject:t->_buffer];
                    __atomic_fetch_add(&t->_buffer->_inFlightUses, 1, __ATOMIC_RELEASE);
                }
            }
        } else if ([res isKindOfClass:[NXBuffer class]]) {
            NXBuffer *b = (NXBuffer *)res;
            if ([list indexOfObjectIdenticalTo:b] == NSNotFound) {
                [list addObject:b];
                __atomic_fetch_add(&b->_inFlightUses, 1, __ATOMIC_RELEASE);
            }
        } else if ([list indexOfObjectIdenticalTo:res] == NSNotFound) {
            [list addObject:res];
        }
    };
    auto add_write_buf = [&](NXBuffer *b) {
        if (!b)
            return;
        if (!wbufs)
            wbufs = [NSMutableArray new];
        if ([wbufs indexOfObjectIdenticalTo:b] == NSNotFound) {
            [wbufs addObject:b];
            __atomic_fetch_add(&b->_inFlightGpuWrites, 1, __ATOMIC_RELEASE);
        }
    };
    for (id enc in cb->_encoders) {
        if ([enc isKindOfClass:[NXRenderCommandEncoder class]]) {
            NXRenderCommandEncoder *re = (NXRenderCommandEncoder *)enc;
            add_res(re->_colorTexture);
            add_res(re->_colorTexture1);
            for (NSUInteger ci = 2; ci < NX_MAX_COLOR_TARGETS; ci++)
                add_res(re->_colorTextureExtra[ci]);
            add_res(re->_depthTexture);
            add_res(re->_stencilTexture);
            add_res(re->_depthResolveTexture);
            add_res(re->_stencilResolveTexture);
            add_res(re->_resolveTexture);
            for (NSUInteger ci = 1; ci < NX_MAX_COLOR_TARGETS; ci++)
                add_res(re->_resolveTextureExtra[ci]);
            for (unsigned i = 0; i < re->_numDraws; i++) {
                const nx_mtl_draw &dr = re->_draws[i];
                add_res(dr.pipeline);
                if (dr.indexed)
                    add_res(dr.indexBuffer);
                if (dr.indirectBuffer)
                    add_res(dr.indirectBuffer);
                for (unsigned s = 0; s < NX_MAX_RENDER_BUFFERS; s++) {
                    add_res(dr.vertexBuffers[s].buffer);
                    add_res(dr.fragmentBuffers[s].buffer);
                }
                for (unsigned s = 0; s < NX_MAX_RENDER_TEXTURES; s++) {
                    add_res(dr.vertexTextures[s]);
                    add_res(dr.fragmentTextures[s]);
                }
            }
        } else if ([enc isKindOfClass:[NXComputeCommandEncoder class]]) {
            NXComputeCommandEncoder *ce = (NXComputeCommandEncoder *)enc;
            for (NXComputeDispatch *d in ce->_dispatches) {
                for (unsigned s = 0; s < 32; s++) {
                    add_res(d->_buffers[s]);
                    add_write_buf(d->_buffers[s]);
                }
                for (unsigned s = 0; s < NX_MAX_COMPUTE_TEXTURES; s++)
                    add_res(d->_textures[s]);
            }
        } else if ([enc isKindOfClass:[NXBlitCommandEncoder class]]) {
            NXBlitCommandEncoder *be = (NXBlitCommandEncoder *)enc;
            for (id r in be->_trackedResources)
                add_res(r);
            for (NXBuffer *b in be->_trackedWriteBuffers)
                add_write_buf(b);
        }
    }
    if (list.count)
        cb->_inFlightResources = list;
    if (wbufs.count)
        cb->_inFlightWriteBuffers = wbufs;
}

static void nx_cb_release_inflight(NXCommandBuffer *cb)
{
    if (!cb)
        return;
    if (cb->_inFlightWriteBuffers.count) {
        NSMutableArray *wbufs = cb->_inFlightWriteBuffers;
        cb->_inFlightWriteBuffers = nil;
        for (NXBuffer *b in wbufs)
            __atomic_fetch_sub(&b->_inFlightGpuWrites, 1, __ATOMIC_RELEASE);
    }
    if (!cb->_inFlightResources.count)
        return;
    NSMutableArray *list = cb->_inFlightResources;
    cb->_inFlightResources = nil;
    for (id res in list) {
        if ([res isKindOfClass:[NXTexture class]])
            __atomic_fetch_sub(&((NXTexture *)res)->_inFlightUses, 1, __ATOMIC_RELEASE);
        else if ([res isKindOfClass:[NXBuffer class]])
            __atomic_fetch_sub(&((NXBuffer *)res)->_inFlightUses, 1, __ATOMIC_RELEASE);
    }
}

} // namespace

@implementation NXBuffer

+ (BOOL)resolveInstanceMethod:(SEL)sel
{
    if (nx_install_protocol_stub(self, @protocol(MTLBuffer), sel) ||
        nx_install_protocol_stub(self, @protocol(MTLResource), sel))
        return YES;
    if (nx_install_catchall_stub(self, sel))
        return YES;
    return [super resolveInstanceMethod:sel];
}

- (instancetype)initWithDevice:(NXDevice *)dev length:(NSUInteger)length
                       options:(MTLResourceOptions)options
{
    self = [super init];
    if (!self)
        return nil;
    _device = dev;
    _length = length;
    _options = options;
    char err[256] = {};
    _bo = nx_bo_alloc(dev->_dev, length, err, sizeof(err));
    if (!_bo) {
        nx_log_msg("buffer alloc %lu failed: %s", (unsigned long)length, err);
        return nil;
    }
    if (!nx_bo_map(_bo)) {
        nx_log_msg("buffer map %lu failed", (unsigned long)length);
        nx_bo_free(dev->_dev, _bo);
        _bo = NULL;
        return nil;
    }
    return self;
}

- (void)dealloc
{
    if (_argBufEntries) {
        auto *vec = static_cast<std::vector<nx_argbuf_entry> *>(_argBufEntries);
        delete vec;
        _argBufEntries = NULL;
    }
    if (_bo && _device && _device->_dev)
        nx_bo_free(_device->_dev, _bo);
    _bo = NULL;
    if (_hostDealloc) {
        void (^d)(void *, NSUInteger) = _hostDealloc;
        _hostDealloc = nil;
        void *p = _hostPtr;
        NSUInteger l = _hostLen;
        _hostPtr = NULL;
        _hostLen = 0;
        d(p, l);
    }
}

- (void)nx_setArgBufEntryAtOffset:(NSUInteger)argOffset
                             slot:(NSUInteger)slot
                             kind:(nx_argbuf_entry_kind)kind
                         resource:(id)resource
                     bufferOffset:(NSUInteger)bufOffset
{
    os_unfair_lock_lock(&_argBufLock);
    auto *vec = static_cast<std::vector<nx_argbuf_entry> *>(_argBufEntries);
    if (!vec) {
        if (!resource) {
            os_unfair_lock_unlock(&_argBufLock);
            return;
        }
        vec = new std::vector<nx_argbuf_entry>();
        _argBufEntries = vec;
    }
    for (auto it = vec->begin(); it != vec->end(); ++it) {
        if (it->argOffset == argOffset && it->slotIndex == slot && it->kind == kind) {
            if (!resource) {
                vec->erase(it);
                __atomic_store_n(&_hasArgBufEntries, !vec->empty(), __ATOMIC_RELEASE);
            } else {
                it->resource = resource;
                it->bufferOffset = bufOffset;
            }
            os_unfair_lock_unlock(&_argBufLock);
            return;
        }
    }
    if (resource) {
        nx_argbuf_entry e{};
        e.argOffset = argOffset;
        e.slotIndex = slot;
        e.kind = kind;
        e.resource = resource;
        e.bufferOffset = bufOffset;
        vec->push_back(std::move(e));
        __atomic_store_n(&_hasArgBufEntries, YES, __ATOMIC_RELEASE);
    }
    os_unfair_lock_unlock(&_argBufLock);
}

- (void)nx_snapshotArgBufEntriesAtOffset:(NSUInteger)argOffset into:(void *)outVec
{
    if (!__atomic_load_n(&_hasArgBufEntries, __ATOMIC_ACQUIRE) || !outVec)
        return;
    auto *dst = static_cast<std::vector<nx_argbuf_entry> *>(outVec);
    os_unfair_lock_lock(&_argBufLock);
    auto *vec = static_cast<std::vector<nx_argbuf_entry> *>(_argBufEntries);
    if (vec) {
        for (const auto &e : *vec) {
            if (e.argOffset == argOffset)
                dst->push_back(e);
        }
    }
    os_unfair_lock_unlock(&_argBufLock);
}

- (void)nx_syncFromHost:(const char *)reason
{
    if (!_hostPtr || !_hostLen || !_bo || _hostUserptr || _hostImmutable || _hostExplicitSync)
        return;
    /* Called on _execQueue while an earlier command buffer may still be reading
     * this buffer on _waitQueue; drain _waitQueue only when another CB holds it. */
    if (__atomic_load_n(&_inFlightUses, __ATOMIC_ACQUIRE) > 1 && _device)
        [_device nx_drainWaitQueue];
    void *m = nx_bo_map_wb(_bo);
    if (!m)
        m = nx_bo_map(_bo);
    if (!m)
        return;
    if (memcmp(m, _hostPtr, _hostLen) != 0) {
        static unsigned s_rs = 0;
        if (s_rs < 16) {
            s_rs++;
            nx_oslog_msg("nocopy-resync(%s): len=%lu ptr=%p",
                         reason ?: "?", (unsigned long)_hostLen, _hostPtr);
        }
        memcpy(m, _hostPtr, _hostLen);
    }
}

- (void *)contents { return _hostPtr ? _hostPtr : (_bo ? nx_bo_map(_bo) : NULL); }
- (NSUInteger)length { return _length; }
- (id<MTLDevice>)device { return _device; }
- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)label { _label = [label copy]; }
- (MTLResourceOptions)resourceOptions { return _options; }
- (MTLStorageMode)storageMode
{
    return (MTLStorageMode)((_options >> MTLResourceStorageModeShift) & 0xF);
}
- (MTLCPUCacheMode)cpuCacheMode { return MTLCPUCacheModeDefaultCache; }
- (MTLHazardTrackingMode)hazardTrackingMode
{
    return (MTLHazardTrackingMode)((_options >> MTLResourceHazardTrackingModeShift) & 0x3);
}
- (NSUInteger)allocatedSize { return _bo ? nx_bo_size(_bo) : 0; }
- (id<MTLHeap>)heap { return _heap; }
- (NSUInteger)heapOffset { return _heapOffset; }
- (NSUInteger)protectionOptions { return _protectionOptions; }
- (void)setProtectionOptions:(NSUInteger)options { _protectionOptions = options; }
- (int)responsibleProcess { return _responsibleProcess; }
- (void)setResponsibleProcess:(int)pid { _responsibleProcess = pid; }
- (void)didModifyRange:(NSRange)range
{
    if (!_hostPtr || !_hostLen || !_bo || _hostUserptr ||
        range.location >= _hostLen || range.length == 0)
        return;
    __atomic_store_n(&_hostExplicitSync, YES, __ATOMIC_RELEASE);
    if (__atomic_load_n(&_inFlightUses, __ATOMIC_ACQUIRE) > 0 && _device)
        [_device nx_drainAllQueues];
    const NSUInteger maxLen = _hostLen - range.location;
    const NSUInteger len = range.length < maxLen ? range.length : maxLen;
    void *m = nx_bo_map_wb(_bo);
    if (!m)
        m = nx_bo_map(_bo);
    if (m)
        memcpy((uint8_t *)m + range.location, (const uint8_t *)_hostPtr + range.location, len);
}
- (void)makeAliasable {}
- (BOOL)isAliasable { return NO; }
- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)state { (void)state; return MTLPurgeableStateNonVolatile; }
- (id<MTLTexture>)newTiledTextureWithDescriptor:(MTLTextureDescriptor *)descriptor
                                           offset:(NSUInteger)offset
                                      bytesPerRow:(NSUInteger)bytesPerRow
{
    id<MTLTexture> t = [self newTextureWithDescriptor:descriptor offset:offset bytesPerRow:bytesPerRow];
    if (t || !descriptor)
        return t;
    void *base = [self contents];
    const NSUInteger bpp = nx_mtl_format_bpp(descriptor.pixelFormat);
    NSUInteger rowBytes = 0, lastRow = 0, imageBytes = 0;
    const bool boundsOk = base &&
                          descriptor.textureType == MTLTextureType2D &&
                          descriptor.width > 0 && descriptor.height > 0 &&
                          bpp > 0 &&
                          !__builtin_mul_overflow(descriptor.width, bpp, &rowBytes) &&
                          bytesPerRow >= rowBytes &&
                          !__builtin_mul_overflow(descriptor.height - 1, bytesPerRow, &lastRow) &&
                          !__builtin_add_overflow(lastRow, rowBytes, &imageBytes) &&
                          offset <= _length && imageBytes <= _length - offset;
    if (!boundsOk) {
        static unsigned s_reject = 0;
        if (s_reject < 4) {
            s_reject++;
            nx_oslog_msg("newTiledTextureWithDescriptor: rejected (fmt=%lu %lux%lu bpr=%lu off=%lu len=%lu "
                         "type=%lu mips=%lu usage=0x%lx) -> nil",
                         (unsigned long)descriptor.pixelFormat,
                         (unsigned long)descriptor.width, (unsigned long)descriptor.height,
                         (unsigned long)bytesPerRow, (unsigned long)offset, (unsigned long)_length,
                         (unsigned long)descriptor.textureType,
                         (unsigned long)descriptor.mipmapLevelCount,
                         (unsigned long)descriptor.usage);
        }
        return nil;
    }
    MTLTextureDescriptor *cd = [descriptor copy];
    cd.storageMode = MTLStorageModeShared;
    id<MTLTexture> copy = [[self device] newTextureWithDescriptor:cd];
    if (copy) {
        [copy replaceRegion:MTLRegionMake2D(0, 0, descriptor.width, descriptor.height)
                mipmapLevel:0
                  withBytes:(uint8_t *)base + offset
                bytesPerRow:bytesPerRow];
    }
    static unsigned s_fb = 0;
    if (s_fb < 4) {
        s_fb++;
        nx_oslog_msg("newTiledTextureWithDescriptor: linear view refused (fmt=%lu %lux%lu bpr=%lu off=%lu "
                     "len=%lu mips=%lu usage=0x%lx) -> %s",
                     (unsigned long)descriptor.pixelFormat,
                     (unsigned long)descriptor.width, (unsigned long)descriptor.height,
                     (unsigned long)bytesPerRow, (unsigned long)offset, (unsigned long)_length,
                     (unsigned long)descriptor.mipmapLevelCount, (unsigned long)descriptor.usage,
                     copy ? "copied shared texture" : "nil");
    }
    return copy;
}

- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)descriptor offset:(NSUInteger)offset
                              bytesPerRow:(NSUInteger)bytesPerRow
{
    NSUInteger bytesPerImage;
    if (__builtin_mul_overflow(bytesPerRow, descriptor.height, &bytesPerImage))
        return nil;
    return [self newLinearTextureWithDescriptor:descriptor offset:offset
                                     bytesPerRow:bytesPerRow bytesPerImage:bytesPerImage];
}

- (id<MTLTexture>)newLinearTextureWithDescriptor:(MTLTextureDescriptor *)descriptor
                                           offset:(NSUInteger)offset
                                      bytesPerRow:(NSUInteger)bytesPerRow
                                    bytesPerImage:(NSUInteger)bytesPerImage
{
    NXTexture *t = [[NXTexture alloc] initWithBuffer:self descriptor:descriptor offset:offset
                                          bytesPerRow:bytesPerRow bytesPerImage:bytesPerImage];
    if (!t)
        nx_oslog_msg("newLinearTexture failed: fmt=%lu %lux%lu bpr=%lu bpi=%lu off=%lu len=%lu "
                     "type=%lu mip=%lu usage=0x%lx",
                     (unsigned long)descriptor.pixelFormat,
                     (unsigned long)descriptor.width, (unsigned long)descriptor.height,
                     (unsigned long)bytesPerRow, (unsigned long)bytesPerImage,
                     (unsigned long)offset, (unsigned long)_length,
                     (unsigned long)descriptor.textureType,
                     (unsigned long)descriptor.mipmapLevelCount,
                     (unsigned long)descriptor.usage);
    return t;
}

@end

@implementation NXEventOp
@end

@implementation NXComputeDispatch
@end

@implementation NXComputeCommandEncoder

+ (BOOL)resolveInstanceMethod:(SEL)sel
{
    if (nx_install_protocol_stub(self, @protocol(MTLComputeCommandEncoder), sel) ||
        nx_install_protocol_stub(self, @protocol(MTLCommandEncoder), sel))
        return YES;
    if (nx_install_catchall_stub(self, sel))
        return YES;
    return [super resolveInstanceMethod:sel];
}

- (instancetype)init
{
    self = [super init];
    if (self) {
        _dispatchType = MTLDispatchTypeSerial;
    }
    return self;
}

- (id<MTLDevice>)device { return _device; }
- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)label { _label = [label copy]; }
- (MTLDispatchType)dispatchType { return _dispatchType; }

- (void)setComputePipelineState:(id<MTLComputePipelineState>)state
{
    _pipeline = [state isKindOfClass:[NXComputePipelineState class]] ? (NXComputePipelineState *)state : nil;
}

- (void)setBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index
{
    nx_log_msg("compute setBuffer[%lu] = %s (%lu bytes) offset=%lu",
               (unsigned long)index, buffer ? "buf" : "nil",
               (unsigned long)buffer.length, (unsigned long)offset);
    if (index >= 32)
        return;
    _buffers[index] = [buffer isKindOfClass:[NXBuffer class]] ? (NXBuffer *)buffer : nil;
    _offsets[index] = offset;
    _hasBytes[index] = NO;
    _bytesLen[index] = 0;
}

- (void)setTexture:(id<MTLTexture>)texture atIndex:(NSUInteger)index
{
    if (index >= NX_MAX_COMPUTE_TEXTURES) {
        nx_oslog_msg("compute setTexture: index %lu >= %u ignored",
                     (unsigned long)index, (unsigned)NX_MAX_COMPUTE_TEXTURES);
        return;
    }
    nx_log_msg("compute setTexture[%lu] = %s (%lux%lu fmt=%lu)",
               (unsigned long)index, texture ? "tex" : "nil",
               (unsigned long)texture.width, (unsigned long)texture.height,
               (unsigned long)texture.pixelFormat);
    _textures[index] = texture;
}

- (void)setSamplerState:(id<MTLSamplerState>)sampler atIndex:(NSUInteger)index
{
    if (index >= NX_MAX_RENDER_SAMPLERS) {
        nx_oslog_msg("compute setSamplerState: index %lu >= %u ignored",
                     (unsigned long)index, (unsigned)NX_MAX_RENDER_SAMPLERS);
        return;
    }
    nx_log_msg("compute setSamplerState[%lu] = %s", (unsigned long)index, sampler ? "samp" : "nil");
    _samplers[index] = sampler;
}

- (void)setBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)index
{
    if (index < 32)
        _offsets[index] = offset;
}

- (void)setBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index
{
    nx_log_msg("compute setBytes[%lu] len=%lu", (unsigned long)index, (unsigned long)length);
    if (index >= 8 || !bytes || length > 4096) {
        nx_log_msg("compute setBytes[%lu] rejected (len=%lu > 4096 or bad index/bytes)",
                   (unsigned long)index, (unsigned long)length);
        return;
    }
    if (length <= NX_COMPUTE_INLINE_BYTES) {
        if (length > 0)
            memcpy(_bytesInline[index], bytes, length);
        _bytesOverflow[index] = nil;
    } else {
        _bytesOverflow[index] = [NSData dataWithBytes:bytes length:length];
    }
    _bytesLen[index] = (uint32_t)length;
    _hasBytes[index] = YES;
    _buffers[index] = nil;
}

- (void)setThreadgroupMemoryLength:(NSUInteger)length atIndex:(NSUInteger)index
{
    if (index < 32)
        _tgMemBytes[index] = (uint32_t)length;
}

- (void)nx_captureDispatch
{
    NXComputeDispatch *d = [NXComputeDispatch new];
    d->_pipeline = _pipeline;
    for (int i = 0; i < 32; i++) {
        d->_buffers[i] = _buffers[i];
        d->_hasBytes[i] = _hasBytes[i];
    }
    for (unsigned i = 0; i < NX_MAX_COMPUTE_TEXTURES; i++)
        d->_textures[i] = _textures[i];
    for (unsigned i = 0; i < NX_MAX_RENDER_SAMPLERS; i++)
        d->_samplers[i] = _samplers[i];
    memcpy(d->_offsets, _offsets, sizeof(_offsets));
    for (unsigned i = 0; i < 8; i++) {
        if (_hasBytes[i] && _bytesLen[i] > 0) {
            if (_bytesLen[i] <= NX_COMPUTE_INLINE_BYTES) {
                memcpy(d->_bytesInline[i], _bytesInline[i], _bytesLen[i]);
            } else {
                d->_bytesOverflow[i] = _bytesOverflow[i];
            }
        }
    }
    memcpy(d->_bytesLen, _bytesLen, sizeof(_bytesLen));
    memcpy(d->_local_size, _local_size, sizeof(_local_size));
    memcpy(d->_num_groups, _num_groups, sizeof(_num_groups));
    memcpy(d->_tgMemBytes, _tgMemBytes, sizeof(_tgMemBytes));
    if (!_dispatches)
        _dispatches = [NSMutableArray new];
    [_dispatches addObject:d];
}

- (void)dispatchThreads:(MTLSize)threadsPerGrid threadsPerThreadgroup:(MTLSize)threadsPerThreadgroup
{
    _dispatchThreads = YES;
    _local_size[0] = (uint32_t)threadsPerThreadgroup.width;
    _local_size[1] = (uint32_t)threadsPerThreadgroup.height;
    _local_size[2] = (uint32_t)threadsPerThreadgroup.depth;
    for (int d = 0; d < 3; d++) {
        uint64_t grid = d == 0 ? threadsPerGrid.width
                      : d == 1 ? threadsPerGrid.height : threadsPerGrid.depth;
        uint64_t ls = _local_size[d] ? _local_size[d] : 1u;
        uint64_t g = (grid + ls - 1u) / ls;
        _num_groups[d] = g ? (uint32_t)g : 1u;
    }
    _haveDispatch = YES;
    [self nx_captureDispatch];
}

- (void)dispatchThreadgroups:(MTLSize)threadgroupsPerGrid threadsPerThreadgroup:(MTLSize)threadsPerThreadgroup
{
    _dispatchThreads = NO;
    _local_size[0] = (uint32_t)threadsPerThreadgroup.width;
    _local_size[1] = (uint32_t)threadsPerThreadgroup.height;
    _local_size[2] = (uint32_t)threadsPerThreadgroup.depth;
    _num_groups[0] = (uint32_t)(threadgroupsPerGrid.width ? threadgroupsPerGrid.width : 1);
    _num_groups[1] = (uint32_t)(threadgroupsPerGrid.height ? threadgroupsPerGrid.height : 1);
    _num_groups[2] = (uint32_t)(threadgroupsPerGrid.depth ? threadgroupsPerGrid.depth : 1);
    _haveDispatch = YES;
    [self nx_captureDispatch];
}

- (void)dispatchThreadgroups:(MTLSize)threadgroupsPerGrid threadsPerThreadgroup:(MTLSize)threadsPerThreadgroup
                       barrier:(BOOL)barrier
{
    (void)barrier;
    [self dispatchThreadgroups:threadgroupsPerGrid threadsPerThreadgroup:threadsPerThreadgroup];
}

- (void)endEncoding { _ended = YES; }
- (void)memoryBarrier { }
- (void)updateFence:(id<MTLFence>)fence { (void)fence; }
- (void)waitForFence:(id<MTLFence>)fence { (void)fence; }
- (void)updateFence:(id<MTLFence>)fence afterStages:(MTLBarrierScope)stages { (void)fence; (void)stages; }
- (void)waitForFence:(id<MTLFence>)fence beforeStages:(MTLBarrierScope)stages { (void)fence; (void)stages; }
- (void)useResource:(id<MTLResource>)resource usage:(MTLResourceUsage)usage { (void)resource; (void)usage; }
- (void)setImageblockWidth:(NSUInteger)width height:(NSUInteger)height { (void)width; (void)height; }

- (int)nx_executeWithError:(NSError **)err
{
    if (_dispatches.count == 0) {
        /* Metal 2 规范：空 compute encoder 为合法 no-op（例如仅用于 fence/barrier 或未编码 dispatch 的回退），
         * 不可返回错误污染整个 command buffer。 */
        nx_log_msg("compute encoder without dispatch (no-op)");
        return 0;
    }
    {
        static uint64_t s_comp_enc = 0, s_comp_disp = 0, s_comp_max = 0;
        const uint64_t cnt = (uint64_t)_dispatches.count;
        const uint64_t enc = __atomic_add_fetch(&s_comp_enc, 1, __ATOMIC_RELAXED);
        const uint64_t tot = __atomic_add_fetch(&s_comp_disp, cnt, __ATOMIC_RELAXED);
        if (cnt > s_comp_max)
            s_comp_max = cnt;
        if (enc == 200 || (enc > 0 && (enc % 1000) == 0))
            nx_oslog_msg("compute-enc-stat: enc=%llu disp=%llu max_per_enc=%llu",
                         (unsigned long long)enc, (unsigned long long)tot, (unsigned long long)s_comp_max);
    }
    /* 将同 encoder 内连续的无纹理/采样器（buffer-only，如 GL fixIndexBuffer）dispatch
     * 合并到单次 EXECBUFFER2 + 单次 timeline_wait 中，消除每帧数十次 ioctl 与 ring 拥塞。 */
    constexpr size_t kMaxBatchBos = 256;
    constexpr size_t kTableCap = 32768u;
    constexpr size_t kBytesCap = 65536u;
    nx_bo *bos[kMaxBatchBos];
    size_t n_bos = 0;
    NXDevice *batchDev = nil;
    uint32_t batchSlot = 0;
    bool batchOpen = false;
    size_t tableOff = 0;
    size_t bytesOff = 0;
    uint64_t lastCodeAddr = 0;

    auto add_batch_bo = [&](nx_bo *bo) -> bool {
        for (size_t j = 0; j < n_bos; j++) {
            if (bos[j] == bo)
                return true;
        }
        if (n_bos + 1 >= kMaxBatchBos)
            return false;
        bos[n_bos++] = bo;
        return true;
    };

    auto abort_batch = [&]() {
        if (batchOpen && batchDev) {
            dispatch_semaphore_signal(batchDev->_computeSlotFree[batchSlot]);
            batchOpen = false;
        }
    };

    auto flush_batch = [&]() -> int {
        if (!batchOpen)
            return 0;
        nx_cmd_buf *cb = batchDev->_computeCmdBuf;
        int fret = 0;
        if (((nx_cmd_len(cb) + 1) & 1))
            fret = nx_cmd_noop(cb, 1);
        if (fret == 0)
            fret = nx_cmd_batch_end(cb);
        if (fret != 0) {
            abort_batch();
            nx_fail(err, [NSString stringWithFormat:@"NativeXe: batched compute emit failed (%d)", fret]);
            return fret;
        }
        const size_t n_dw = nx_cmd_len(cb);
        const size_t batch_bytes = n_dw * sizeof(uint32_t);
        if (![batchDev nx_ensureComputeScratchSlot:batchSlot
                                         needState:NO
                                         needTable:NO
                                         needBytes:NO
                                        batchBytes:batch_bytes
                                             error:err]) {
            abort_batch();
            return -ENOMEM;
        }
        nx_bo *batchBO = batchDev->_computeBatchBO[batchSlot];
        bos[n_bos++] = batchBO;
        nx_submit sub{};
        sub.cmd = nx_cmd_data(cb);
        sub.cmd_dwords = n_dw;
        sub.bos = bos;
        sub.n_bos = n_bos;
        sub.ring = NX_RING_RENDER;
        char berr[256] = {};
        if (batchDev->_waitQueue) {
            uint32_t handle = 0;
            uint64_t tl_seq = 0;
            if (batchDev->_renderTimeline) {
                tl_seq = ++batchDev->_renderTimelineSeq;
                sub.signal_timeline = batchDev->_renderTimeline;
                sub.signal_value = tl_seq;
            }
            __sync_synchronize();
            fret = nx_submit_async(batchDev->_dev, &sub, &handle, berr, sizeof(berr));
            if (fret != 0) {
                abort_batch();
                nx_fail(err, [NSString stringWithFormat:@"NativeXe: batched compute submit failed: %s", berr]);
                return fret;
            }
            NXDevice *wdev = batchDev;
            const uint32_t wslot = batchSlot;
            const size_t w_dw = n_dw;
            const size_t w_bos = n_bos;
            batchOpen = false;
            dispatch_async(wdev->_waitQueue, ^{
                char werr[128] = {};
                uint64_t wus = 0;
                int wr = (tl_seq && wdev->_renderTimeline)
                    ? nx_timeline_wait(wdev->_dev, wdev->_renderTimeline, tl_seq, 5000000000ull, &wus, werr, sizeof(werr))
                    : nx_wait_handle(wdev->_dev, handle, &wus, werr, sizeof(werr));
                if (wr != 0) {
                    nx_oslog_msg("hang-compute-dump(batched): seq=%llu dw=%zu bos=%zu err=%s",
                                 (unsigned long long)tl_seq, w_dw, w_bos, werr);
                }
                dispatch_semaphore_signal(wdev->_computeSlotFree[wslot]);
            });
            return 0;
        }
        __sync_synchronize();
        fret = nx_submit_exec(batchDev->_dev, &sub, berr, sizeof(berr));
        abort_batch();
        if (fret != 0) {
            nx_fail(err, [NSString stringWithFormat:@"NativeXe: batched compute submit failed: %s", berr]);
            return fret;
        }
        return 0;
    };

    for (NXComputeDispatch *d in _dispatches) {
        NXComputePipelineState *pipe = d->_pipeline;
        NXDevice *dev = pipe ? pipe->_device : nil;
        if (!pipe || !dev || !dev->_dev) {
            abort_batch();
            nx_fail(err, @"NativeXe: compute encoder without pipeline or backend device");
            return -EINVAL;
        }
        int ret = [pipe nx_ensureCompiledForLocalSize:d->_local_size error:err];
        if (ret != 0) {
            abort_batch();
            return ret;
        }
        const nx_shader_bin bin = pipe->_bin;
        nx_bo *code_bo = pipe->_code_bo;
        const BOOL needState = (bin.surface_count || bin.sampler_used_mask) ? YES : NO;
        if (needState) {
            ret = flush_batch();
            if (ret != 0)
                return ret;
            _pipeline = pipe;
            for (int i = 0; i < 32; i++) {
                _buffers[i] = d->_buffers[i];
                _hasBytes[i] = d->_hasBytes[i];
            }
            for (unsigned i = 0; i < NX_MAX_COMPUTE_TEXTURES; i++)
                _textures[i] = d->_textures[i];
            for (unsigned i = 0; i < NX_MAX_RENDER_SAMPLERS; i++)
                _samplers[i] = d->_samplers[i];
            memcpy(_offsets, d->_offsets, sizeof(_offsets));
            for (unsigned i = 0; i < 8; i++) {
                if (d->_hasBytes[i] && d->_bytesLen[i] > 0) {
                    if (d->_bytesLen[i] <= NX_COMPUTE_INLINE_BYTES) {
                        memcpy(_bytesInline[i], d->_bytesInline[i], d->_bytesLen[i]);
                        _bytesOverflow[i] = nil;
                    } else {
                        _bytesOverflow[i] = d->_bytesOverflow[i];
                    }
                } else {
                    _bytesOverflow[i] = nil;
                }
            }
            memcpy(_bytesLen, d->_bytesLen, sizeof(_bytesLen));
            memcpy(_local_size, d->_local_size, sizeof(_local_size));
            memcpy(_num_groups, d->_num_groups, sizeof(_num_groups));
            memcpy(_tgMemBytes, d->_tgMemBytes, sizeof(_tgMemBytes));
            _haveDispatch = YES;
            ret = [self nx_executeOneWithError:err];
            if (ret != 0)
                return ret;
            continue;
        }

        const BOOL needTable = bin.uses_buffer_table ? YES : NO;
        const unsigned maxBytesCheck = needTable ? 8u : 4u;
        size_t dispBytesNeed = 0;
        for (unsigned i = 0; i < maxBytesCheck; i++) {
            if (d->_hasBytes[i]) {
                const size_t sz = d->_bytesLen[i] ? ((size_t)d->_bytesLen[i] + 63u) & ~(size_t)63u : 64u;
                dispBytesNeed += sz;
            }
        }
        const size_t dispTableNeed = needTable ? 256u : 0u;
        if (batchOpen && (batchDev != dev ||
                          tableOff + dispTableNeed > kTableCap ||
                          bytesOff + dispBytesNeed > kBytesCap ||
                          n_bos + 36 >= kMaxBatchBos)) {
            ret = flush_batch();
            if (ret != 0)
                return ret;
        }
        if (!batchOpen) {
            batchDev = dev;
            batchSlot = dev->_computeNextSlot++ % NX_COMPUTE_SCRATCH_SLOTS;
            dispatch_semaphore_wait(dev->_computeSlotFree[batchSlot], DISPATCH_TIME_FOREVER);
            batchOpen = true;
            n_bos = 0;
            tableOff = 0;
            bytesOff = 0;
            lastCodeAddr = 0;
            if (![dev nx_ensureComputeScratchSlot:batchSlot
                                        needState:NO
                                        needTable:needTable
                                        needBytes:(dispBytesNeed > 0)
                                       batchBytes:0
                                            error:err]) {
                abort_batch();
                return -ENOMEM;
            }
            nx_cmd_reset(dev->_computeCmdBuf);
        } else if (needTable || dispBytesNeed > 0) {
            if (![dev nx_ensureComputeScratchSlot:batchSlot
                                        needState:NO
                                        needTable:needTable
                                        needBytes:(dispBytesNeed > 0)
                                       batchBytes:0
                                            error:err]) {
                abort_batch();
                return -ENOMEM;
            }
        }

        nx_cmd_compute cs{};
        cs.code_addr = nx_bo_gpu_addr(code_bo);
        cs.code_size = bin.size;
        cs.simd = bin.simd;
        cs.threads = bin.threads;
        cs.right_mask = bin.right_mask;
        for (int dim = 0; dim < 3; dim++) {
            cs.local_size[dim] = d->_local_size[dim] ? d->_local_size[dim] : 1u;
            cs.num_groups[dim] = d->_num_groups[dim] ? d->_num_groups[dim] : 1u;
        }
        cs.max_threads = bin.max_threads;
        cs.generate_local_id = bin.generate_local_id;
        cs.walk_order = bin.walk_order;
        cs.mocs = dev->_defaultMocs ? dev->_defaultMocs : nx_mocs_default(&dev->_devinfo);
        uint32_t dyn_slm = 0;
        for (unsigned i = 0; i < 32; i++)
            dyn_slm += d->_tgMemBytes[i];
        cs.slm_bytes = bin.slm_size > dyn_slm ? bin.slm_size : dyn_slm;
        cs.uses_barrier = bin.uses_barrier;

        if (!add_batch_bo(code_bo)) {
            abort_batch();
            nx_fail(err, @"NativeXe: too many BOs in compute batch");
            return -ENOMEM;
        }

        auto stage_bytes = [&](unsigned i, nx_bo **out_bo, uint64_t *out_off) -> int {
            if (i >= 8)
                return -EINVAL;
            const size_t sz = d->_bytesLen[i] ? ((size_t)d->_bytesLen[i] + 63u) & ~(size_t)63u : 64u;
            uint8_t *dst = (uint8_t *)dev->_computeBytesMap[batchSlot] + bytesOff;
            if (d->_bytesLen[i]) {
                const void *src = (d->_bytesLen[i] <= NX_COMPUTE_INLINE_BYTES)
                                      ? (const void *)d->_bytesInline[i]
                                      : d->_bytesOverflow[i].bytes;
                if (src)
                    memcpy(dst, src, d->_bytesLen[i]);
            }
            *out_bo = dev->_computeBytesBO[batchSlot];
            *out_off = (uint64_t)bytesOff;
            bytesOff += sz;
            return 0;
        };

        if (needTable) {
            uint64_t *table = (uint64_t *)((uint8_t *)dev->_computeTableMap[batchSlot] + tableOff);
            memset(table, 0, 256);
            for (unsigned i = 0; i < 32; i++) {
                nx_bo *src_bo = NULL;
                uint64_t src_off = 0;
                if (d->_hasBytes[i]) {
                    if (stage_bytes(i, &src_bo, &src_off) != 0) {
                        abort_batch();
                        nx_fail(err, [NSString stringWithFormat:@"NativeXe: compute setBytes index %u out of range", i]);
                        return -ENOTSUP;
                    }
                } else if (d->_buffers[i]) {
                    src_bo = d->_buffers[i]->_bo;
                    src_off = d->_offsets[i];
                }
                if (!src_bo)
                    continue;
                table[i] = nx_bo_gpu_addr(src_bo) + src_off;
                if (!add_batch_bo(src_bo)) {
                    abort_batch();
                    nx_fail(err, @"NativeXe: too many BOs in compute batch");
                    return -ENOMEM;
                }
            }
            const uint64_t tva = nx_bo_gpu_addr(dev->_computeTableBO[batchSlot]) + (uint64_t)tableOff;
            tableOff += 256u;
            cs.inline_data[0] = (uint32_t)tva;
            cs.inline_data[1] = (uint32_t)(tva >> 32);
            if (bin.uses_num_workgroups) {
                cs.inline_data[2] = cs.num_groups[0];
                cs.inline_data[3] = cs.num_groups[1];
                cs.inline_data[4] = cs.num_groups[2];
                cs.inline_dwords = 5;
            } else {
                cs.inline_dwords = 2;
            }
            if (!add_batch_bo(dev->_computeTableBO[batchSlot])) {
                abort_batch();
                nx_fail(err, @"NativeXe: too many BOs in compute batch");
                return -ENOMEM;
            }
        } else {
            for (unsigned i = 0; i < 8; i++) {
                nx_bo *src_bo = NULL;
                uint64_t src_off = 0;
                if (d->_hasBytes[i]) {
                    if (i >= 4) {
                        abort_batch();
                        nx_fail(err, [NSString stringWithFormat:@"NativeXe: M1 inline data supports 4 buffers (got setBytes index %u)", i]);
                        return -ENOTSUP;
                    }
                    if (stage_bytes(i, &src_bo, &src_off) != 0) {
                        abort_batch();
                        return -EINVAL;
                    }
                } else if (d->_buffers[i]) {
                    if (i >= 4) {
                        abort_batch();
                        nx_fail(err, [NSString stringWithFormat:@"NativeXe: M1 inline data supports 4 buffers (got index %u)", i]);
                        return -ENOTSUP;
                    }
                    src_bo = d->_buffers[i]->_bo;
                    src_off = d->_offsets[i];
                }
                if (!src_bo)
                    continue;
                const uint64_t va = nx_bo_gpu_addr(src_bo) + src_off;
                cs.inline_data[2 * i] = (uint32_t)va;
                cs.inline_data[2 * i + 1] = (uint32_t)(va >> 32);
                if (2 * (i + 1) > cs.inline_dwords)
                    cs.inline_dwords = 2 * (i + 1);
                if (!add_batch_bo(src_bo)) {
                    abort_batch();
                    nx_fail(err, @"NativeXe: too many BOs in compute batch");
                    return -ENOMEM;
                }
            }
        }

        if (lastCodeAddr == cs.code_addr)
            ret = nx_cmd_emit_compute_next(dev->_computeCmdBuf, &cs);
        else
            ret = nx_cmd_emit_compute(dev->_computeCmdBuf, &cs);
        if (ret != 0) {
            abort_batch();
            nx_fail(err, [NSString stringWithFormat:@"NativeXe: command emit failed (%d)", ret]);
            return ret;
        }
        lastCodeAddr = cs.code_addr;
    }
    return flush_batch();
}

- (int)nx_executeOneWithError:(NSError **)err
{
    if (!_pipeline || !_haveDispatch) {
        nx_fail(err, @"NativeXe: compute encoder without pipeline or dispatch");
        return -EINVAL;
    }
    NXDevice *dev = _pipeline->_device;
    if (!dev || !dev->_dev) {
        nx_fail(err, @"NativeXe: no backend device");
        return -ENODEV;
    }

    int ret = [_pipeline nx_ensureCompiledForLocalSize:_local_size error:err];
    if (ret != 0)
        return ret;
    const nx_shader_bin &bin = _pipeline->_bin;

    const BOOL needState = (bin.surface_count || bin.sampler_used_mask) ? YES : NO;
    const BOOL needTable = bin.uses_buffer_table ? YES : NO;
    BOOL needBytes = NO;
    const unsigned maxBytesCheck = bin.uses_buffer_table ? 8u : 4u;
    for (unsigned i = 0; i < maxBytesCheck; i++) {
        if (_hasBytes[i]) {
            needBytes = YES;
            break;
        }
    }
    const uint32_t slot = dev->_computeNextSlot++ % NX_COMPUTE_SCRATCH_SLOTS;
    dispatch_semaphore_wait(dev->_computeSlotFree[slot], DISPATCH_TIME_FOREVER);
    struct NXComputeSlotGuard {
        dispatch_semaphore_t sem;
        bool armed;
        ~NXComputeSlotGuard() {
            if (armed && sem)
                dispatch_semaphore_signal(sem);
        }
    } slotGuard{ dev->_computeSlotFree[slot], true };

    if (![dev nx_ensureComputeScratchSlot:slot
                                needState:needState
                                needTable:needTable
                                needBytes:needBytes
                               batchBytes:0
                                    error:err])
        return -ENOMEM;

    nx_cmd_buf *cb = dev->_computeCmdBuf;
    nx_cmd_reset(cb);

    nx_cmd_compute cs{};
    cs.code_addr = nx_bo_gpu_addr(_pipeline->_code_bo);
    cs.code_size = bin.size;
    cs.simd = bin.simd;
    cs.threads = bin.threads;
    cs.right_mask = bin.right_mask;
    for (int d = 0; d < 3; d++) {
        cs.local_size[d] = _local_size[d] ? _local_size[d] : 1u;
        cs.num_groups[d] = _num_groups[d] ? _num_groups[d] : 1u;
    }
    cs.max_threads = bin.max_threads;
    cs.generate_local_id = bin.generate_local_id;
    cs.walk_order = bin.walk_order;
    cs.mocs = dev->_defaultMocs ? dev->_defaultMocs : nx_mocs_default(&dev->_devinfo);
    uint32_t dyn_slm = 0;
    for (unsigned i = 0; i < 32; i++)
        dyn_slm += _tgMemBytes[i];
    cs.slm_bytes = bin.slm_size > dyn_slm ? bin.slm_size : dyn_slm;
    cs.uses_barrier = bin.uses_barrier;

    constexpr size_t kMaxComputeBos = 128;
    nx_bo *bos[kMaxComputeBos];
    size_t n_bos = 0;
    auto add_compute_bo = [&](nx_bo *bo) -> int {
        for (size_t j = 0; j < n_bos; j++) {
            if (bos[j] == bo)
                return 0;
        }
        if (n_bos + 1 >= kMaxComputeBos) {
            nx_fail(err, @"NativeXe: too many BOs in compute dispatch");
            return -ENOMEM;
        }
        bos[n_bos++] = bo;
        return 0;
    };
    bos[n_bos++] = _pipeline->_code_bo;

    /* MPS/SkyLight 计算内核的纹理与采样器绑定：填 surface state + 绑定表 + sampler。 */
    nx_cmd_render_target tex_targets[NX_MAX_COMPUTE_TEXTURES] = {};
    nx_cmd_sampler sampler_cfg[NX_MAX_RENDER_SAMPLERS] = {};
    if (needState) {
        for (unsigned slot = 0; slot < NX_MAX_RENDER_TEXTURES; slot++) {
            const uint8_t bti = bin.texture_bti[slot];
            if (!bti)
                continue;
            if (slot >= NX_MAX_COMPUTE_TEXTURES) {
                nx_fail(err, [NSString stringWithFormat:
                              @"NativeXe: compute texture slot %u exceeds %u",
                              slot, (unsigned)NX_MAX_COMPUTE_TEXTURES]);
                return -ENOTSUP;
            }
            id<MTLTexture> t = _textures[slot];
            if (![t isKindOfClass:[NXTexture class]] || t.device != dev) {
                nx_fail(err, [NSString stringWithFormat:
                              @"NativeXe: missing compute texture at index %u", slot]);
                return -EINVAL;
            }
            NXTexture *tex = (NXTexture *)t;
            if (tex->_buffer && tex->_buffer->_hostPtr)
                [tex->_buffer nx_syncFromHost:"ctex"];
            nx_cmd_render_target &st = tex_targets[slot];
            st.addr = nx_bo_gpu_addr(tex->_bo);
            st.width = (uint32_t)tex->_width;
            st.height = (uint32_t)tex->_height;
            st.pitch = (uint32_t)tex->_bytesPerRow;
            st.format = nx_mtl_cmd_format(tex->_pixelFormat);
            st.mocs = 0;
            st.dim_1d = tex->_textureType == MTLTextureType1DArray ? 1u : 0u;
            st.array_len = (uint32_t)(tex->_arrayLength ? tex->_arrayLength : 1);
            st.levels = (uint32_t)tex.mipmapLevelCount;
            st.tiled = tex->_tiled ? 1u : 0u;
            if (tex->_hasCustomSwizzle) {
                st.has_swizzle = 1;
                st.swizzle[0] = (uint8_t)tex->_swizzle.red;
                st.swizzle[1] = (uint8_t)tex->_swizzle.green;
                st.swizzle[2] = (uint8_t)tex->_swizzle.blue;
                st.swizzle[3] = (uint8_t)tex->_swizzle.alpha;
            }
            if (tex->_textureType == MTLTextureType3D)
                st.volume_depth = (uint32_t)tex->_depth;
            if (tex->_buffer || tex->_bufferOffset) {
                st.offset = tex->_bufferOffset;
                st.buffer_size = nx_bo_size(tex->_bo);
            }
            if (add_compute_bo(tex->_bo) != 0)
                return -ENOMEM;
        }
        for (unsigned slot = 0; slot < NX_MAX_RENDER_SAMPLERS; slot++) {
            if (!(bin.sampler_used_mask & (1u << slot)))
                continue;
            if (_pipeline->_inlineSamplers[slot].present) {
                sampler_cfg[slot] = _pipeline->_inlineSamplers[slot];
            } else if ([_samplers[slot] isKindOfClass:[NXSamplerState class]]) {
                sampler_cfg[slot] = nx_cmd_sampler_from_mtl((NXSamplerState *)_samplers[slot]);
            } else {
                nx_fail(err, [NSString stringWithFormat:
                              @"NativeXe: missing compute sampler at index %u", slot]);
                return -EINVAL;
            }
        }
        cs.state_map = (uint8_t *)dev->_computeStateMap[slot];
        cs.state_addr = nx_bo_gpu_addr(dev->_computeStateBO[slot]);
        cs.pci_device = dev->_devinfo.pci_device;
        cs.textures = tex_targets;
        cs.texture_bti = bin.texture_bti;
        cs.samplers = sampler_cfg;
        if (add_compute_bo(dev->_computeStateBO[slot]) != 0)
            return -ENOMEM;
    }

    auto stage_inline_bytes = [&](unsigned i, nx_bo **out_bo, uint64_t *out_off) -> int {
        if (i >= 8)
            return -EINVAL;
        uint8_t *dst = (uint8_t *)dev->_computeBytesMap[slot] + (size_t)i * 4096u;
        if (_bytesLen[i]) {
            const void *src = (_bytesLen[i] <= NX_COMPUTE_INLINE_BYTES)
                                  ? (const void *)_bytesInline[i]
                                  : _bytesOverflow[i].bytes;
            if (src)
                memcpy(dst, src, _bytesLen[i]);
        }
        *out_bo = dev->_computeBytesBO[slot];
        *out_off = (uint64_t)i * 4096ull;
        return 0;
    };

    if (needTable) {
        /* buffer 槽 >= 4：InlineData[0..1] 指向 32 项的 GPU VA 指针表。 */
        uint64_t *table = (uint64_t *)dev->_computeTableMap[slot];
        memset(table, 0, 8 * 32);
        for (unsigned i = 0; i < 32; i++) {
            nx_bo *src_bo = NULL;
            uint64_t src_off = 0;
            if (_hasBytes[i]) {
                if (stage_inline_bytes(i, &src_bo, &src_off) != 0) {
                    nx_fail(err, [NSString stringWithFormat:
                                  @"NativeXe: compute setBytes index %u out of range", i]);
                    return -ENOTSUP;
                }
            } else if (_buffers[i]) {
                src_bo = _buffers[i]->_bo;
                src_off = _offsets[i];
            }
            if (!src_bo)
                continue;
            table[i] = nx_bo_gpu_addr(src_bo) + src_off;
            if (add_compute_bo(src_bo) != 0)
                return -ENOMEM;
        }
        __sync_synchronize();
        const uint64_t tva = nx_bo_gpu_addr(dev->_computeTableBO[slot]);
        cs.inline_data[0] = (uint32_t)tva;
        cs.inline_data[1] = (uint32_t)(tva >> 32);
        if (bin.uses_num_workgroups) {
            cs.inline_data[2] = cs.num_groups[0];
            cs.inline_data[3] = cs.num_groups[1];
            cs.inline_data[4] = cs.num_groups[2];
            cs.inline_dwords = 5;
        } else {
            cs.inline_dwords = 2;
        }
        if (add_compute_bo(dev->_computeTableBO[slot]) != 0)
            return -ENOMEM;
    } else {
        for (unsigned i = 0; i < 8; i++) {
            nx_bo *src_bo = NULL;
            uint64_t src_off = 0;
            if (_hasBytes[i]) {
                if (i >= 4) {
                    nx_fail(err, [NSString stringWithFormat:
                                  @"NativeXe: M1 inline data supports 4 buffers (got setBytes index %u)", i]);
                    return -ENOTSUP;
                }
                if (stage_inline_bytes(i, &src_bo, &src_off) != 0)
                    return -EINVAL;
            } else if (_buffers[i]) {
                if (i >= 4) {
                    nx_fail(err, [NSString stringWithFormat:
                                  @"NativeXe: M1 inline data supports 4 buffers (got index %u)", i]);
                    return -ENOTSUP;
                }
                src_bo = _buffers[i]->_bo;
                src_off = _offsets[i];
            }
            if (!src_bo)
                continue;
            uint64_t va = nx_bo_gpu_addr(src_bo) + src_off;
            cs.inline_data[2 * i] = (uint32_t)va;
            cs.inline_data[2 * i + 1] = (uint32_t)(va >> 32);
            if (2 * (i + 1) > cs.inline_dwords)
                cs.inline_dwords = 2 * (i + 1);
            if (add_compute_bo(src_bo) != 0)
                return -ENOMEM;
        }
    }
    if (needBytes)
        __sync_synchronize();

    ret = nx_cmd_emit_compute(cb, &cs);
    if (ret == 0 && ((nx_cmd_len(cb) + 1) & 1))
        ret = nx_cmd_noop(cb, 1);
    if (ret == 0)
        ret = nx_cmd_batch_end(cb);
    if (ret != 0) {
        nx_fail(err, [NSString stringWithFormat:@"NativeXe: command emit failed (%d)", ret]);
        return ret;
    }

    const size_t n_dw = nx_cmd_len(cb);
    const size_t batch_bytes = n_dw * sizeof(uint32_t);
    if (![dev nx_ensureComputeScratchSlot:slot
                                needState:NO
                                needTable:NO
                                needBytes:NO
                               batchBytes:batch_bytes
                                    error:err])
        return -ENOMEM;
    nx_bo *batch = dev->_computeBatchBO[slot];
    bos[n_bos++] = batch;   // i915 约定：batch 必须是对象表最后一项

    nx_submit sub{};
    sub.cmd = nx_cmd_data(cb);
    sub.cmd_dwords = n_dw;
    sub.bos = bos;
    sub.n_bos = n_bos;
    sub.ring = NX_RING_RENDER;

    if (nx_log_enabled()) {
        nx_log_msg("submit: ring=render groups=%ux%ux%u ls=%ux%ux%u cmd=%zu dwords bos=%zu",
                   cs.num_groups[0], cs.num_groups[1], cs.num_groups[2],
                   cs.local_size[0], cs.local_size[1], cs.local_size[2], n_dw, n_bos);
        for (size_t i = 0; i < n_bos; i++) {
            nx_log_msg("  bo[%zu] va=0x%llx size=%zu%s", i,
                       (unsigned long long)nx_bo_gpu_addr(bos[i]), nx_bo_size(bos[i]),
                       i + 1 == n_bos ? " (batch)" : "");
        }
        for (unsigned i = 0; i < 4; i++) {
            if (_buffers[i])
                nx_log_msg("  bind[%u] va=0x%llx offset=%lu",
                           i, (unsigned long long)nx_bo_gpu_addr(_buffers[i]->_bo),
                           (unsigned long)_offsets[i]);
        }
    }

    char berr[256] = {};
    if (dev->_waitQueue) {
        uint32_t handle = 0;
        uint64_t tl_seq = 0;
        if (dev->_renderTimeline) {
            tl_seq = ++dev->_renderTimelineSeq;
            sub.signal_timeline = dev->_renderTimeline;
            sub.signal_value = tl_seq;
        }
        __sync_synchronize();
        ret = nx_submit_async(dev->_dev, &sub, &handle, berr, sizeof(berr));
        if (ret != 0) {
            nx_fail(err, [NSString stringWithFormat:@"NativeXe: submit failed: %s", berr]);
            return ret;
        }
        slotGuard.armed = false;
        dispatch_async(dev->_waitQueue, ^{
            char werr[128] = {};
            uint64_t wus = 0;
            int wr = (tl_seq && dev->_renderTimeline)
                ? nx_timeline_wait(dev->_dev, dev->_renderTimeline, tl_seq, 5000000000ull, &wus, werr, sizeof(werr))
                : nx_wait_handle(dev->_dev, handle, &wus, werr, sizeof(werr));
            if (wr != 0) {
                nx_oslog_msg("hang-compute-dump(single): seq=%llu err=%s",
                             (unsigned long long)tl_seq, werr);
            }
            dispatch_semaphore_signal(dev->_computeSlotFree[slot]);
        });
        nx_log_msg("submit: async compute slot=%u tl=%llu", slot, (unsigned long long)tl_seq);
        return 0;
    }

    ret = nx_submit_exec(dev->_dev, &sub, berr, sizeof(berr));
    if (ret != 0) {
        nx_fail(err, [NSString stringWithFormat:@"NativeXe: submit failed: %s", berr]);
        return ret;
    }
    nx_log_msg("submit: done (fence GEM_WAIT ok)");
    return 0;
}

@end

@implementation NXCommandBuffer

+ (BOOL)resolveInstanceMethod:(SEL)sel
{
    if (nx_install_protocol_stub(self, @protocol(MTLCommandBuffer), sel))
        return YES;
    if (nx_install_catchall_stub(self, sel))
        return YES;
    return [super resolveInstanceMethod:sel];
}

- (instancetype)init
{
    self = [super init];
    if (self) {
        _userDictionary = [NSMutableDictionary new];
        _scheduledHandlers = [NSMutableArray new];
        _completedHandlers = [NSMutableArray new];
        _cond = [NSCondition new];
        _status = MTLCommandBufferStatusNotEnqueued;
    }
    return self;
}

- (void)dealloc
{
    nx_cb_release_inflight(self);
    nx_ws_mark_ready(self);
}

- (id<MTLDevice>)device { return _device; }
- (id<MTLCommandQueue>)commandQueue { return _queue; }
- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)label { _label = [label copy]; }
- (BOOL)retainedReferences { return _retainedReferences; }
- (NSUInteger)protectionOptions { return _protectionOptions; }
- (void)setProtectionOptions:(NSUInteger)options { _protectionOptions = options; }
- (MTLCommandBufferStatus)status
{
    [_cond lock];
    MTLCommandBufferStatus s = _status;
    [_cond unlock];
    return s;
}
- (NSError *)error
{
    [_cond lock];
    NSError *e = _error;
    [_cond unlock];
    return e;
}
- (NSMutableDictionary *)userDictionary
{
    if (!_userDictionary)
        _userDictionary = [NSMutableDictionary new];
    return _userDictionary;
}
- (NSTimeInterval)kernelStartTime { return _kernelStartTime; }
- (NSTimeInterval)kernelEndTime { return _kernelEndTime; }
- (NSTimeInterval)GPUStartTime { return _gpuStartTime; }
- (NSTimeInterval)GPUEndTime { return _gpuEndTime; }

- (id<MTLComputeCommandEncoder>)computeCommandEncoder
{
    if (self.status >= MTLCommandBufferStatusCommitted)
        return nil;
    NXComputeCommandEncoder *e = [NXComputeCommandEncoder new];
    e->_device = _device;
    e->_dispatchType = MTLDispatchTypeSerial;
    if (!_encoders)
        _encoders = [NSMutableArray new];
    [_encoders addObject:e];
    return e;
}

- (id<MTLComputeCommandEncoder>)computeCommandEncoderWithDispatchType:(MTLDispatchType)dispatchType
{
    NXComputeCommandEncoder *e = (NXComputeCommandEncoder *)[self computeCommandEncoder];
    e->_dispatchType = dispatchType;
    return e;
}

- (id<MTLComputeCommandEncoder>)computeCommandEncoderWithDescriptor:(MTLComputePassDescriptor *)descriptor
{
    (void)descriptor;
    return [self computeCommandEncoder];
}

- (id<MTLRenderCommandEncoder>)renderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)renderPassDescriptor
{
    if (!renderPassDescriptor) {
        _error = nx_make_error(@"NativeXe: nil render pass descriptor");
        return nil;
    }
    MTLRenderPassColorAttachmentDescriptor *ca = renderPassDescriptor.colorAttachments[0];
    id<MTLTexture> tex = ca ? ca.texture : nil;
    BOOL noColorAttachment = NO;
    NXTexture *color = nil;
    if (!tex) {
        /* Depth/stencil-only 或空 render pass（ANGLE WebGL 常见）：分配一个同尺寸/采样数的
         * 内部 dummy BGRA8 颜色目标，并将 load/store 设为 DontCare，draw 时屏蔽颜色写掩码。 */
        MTLRenderPassDepthAttachmentDescriptor *da0 = renderPassDescriptor.depthAttachment;
        MTLRenderPassStencilAttachmentDescriptor *sa0 = renderPassDescriptor.stencilAttachment;
        id<MTLTexture> refTex = (da0 && da0.texture) ? da0.texture : (sa0 ? sa0.texture : nil);
        NSUInteger dw = 1, dh = 1, dsamp = 1;
        if ([refTex isKindOfClass:[NXTexture class]]) {
            NXTexture *rt0 = (NXTexture *)refTex;
            dw = rt0->_width ? rt0->_width : 1;
            dh = rt0->_height ? rt0->_height : 1;
            dsamp = rt0.sampleCount ? rt0.sampleCount : 1;
        }
        MTLTextureDescriptor *dd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                      width:dw
                                                                                     height:dh
                                                                                  mipmapped:NO];
        if (dsamp > 1) {
            dd.textureType = MTLTextureType2DMultisample;
            dd.sampleCount = dsamp;
        }
        dd.storageMode = MTLStorageModePrivate;
        dd.usage = MTLTextureUsageRenderTarget;
        color = [[NXTexture alloc] initWithDevice:_device descriptor:dd zeroFill:NO];
        if (!color) {
            NSString *msg = @"NativeXe: failed to allocate dummy color attachment for depth-only pass";
            nx_log_msg("%s", msg.UTF8String);
            _error = nx_make_error(msg);
            return nil;
        }
        noColorAttachment = YES;
    } else if (![tex isKindOfClass:[NXTexture class]]) {
        NSString *msg = @"NativeXe: render pass color attachment 0 is not an NXTexture";
        nx_log_msg("%s", msg.UTF8String);
        _error = nx_make_error(msg);
        return nil;
    } else {
        color = (NXTexture *)tex;
        if (color->_textureType == MTLTextureType2DArray || color->_textureType == MTLTextureTypeCube) {
            id<MTLTexture> sliceView = [color newTextureViewWithPixelFormat:color->_pixelFormat
                                                                textureType:MTLTextureType2D
                                                                     levels:NSMakeRange(0, color.mipmapLevelCount)
                                                                     slices:NSMakeRange(ca.slice, 1)];
            if ([sliceView isKindOfClass:[NXTexture class]])
                color = (NXTexture *)sliceView;
        }
    }
    NXTexture *color1 = nil;
    NXTexture *depth = nil;
    NXTexture *stencil = nil;
    auto fail_msg = ^id(NSString *msg) {
        nx_log_msg("%s", msg.UTF8String);
        _error = nx_make_error(msg);
        return nil;
    };
    MTLRenderPassColorAttachmentDescriptor *ca1 = renderPassDescriptor.colorAttachments[1];
    if (ca1 && ca1.texture) {
        if (![ca1.texture isKindOfClass:[NXTexture class]] || ca1.texture.device != _device)
            return fail_msg(@"NativeXe: render pass color attachment 1 is not an NXTexture of this device");
        color1 = (NXTexture *)ca1.texture;
        if (ca1.level >= color1.mipmapLevelCount)
            return fail_msg(@"NativeXe: color attachment 1 level out of range");
    }
    NXTexture *colorExtra[NX_MAX_COLOR_TARGETS] = {};
    MTLRenderPassColorAttachmentDescriptor *caExtra[NX_MAX_COLOR_TARGETS] = {};
    for (NSUInteger ci = 2; ci < NX_MAX_COLOR_TARGETS; ci++) {
        MTLRenderPassColorAttachmentDescriptor *cai = renderPassDescriptor.colorAttachments[ci];
        if (cai && cai.texture) {
            if (![cai.texture isKindOfClass:[NXTexture class]] || cai.texture.device != _device)
                return fail_msg([NSString stringWithFormat:
                    @"NativeXe: render pass color attachment %lu is not an NXTexture of this device",
                    (unsigned long)ci]);
            NXTexture *ct = (NXTexture *)cai.texture;
            if (cai.level >= ct.mipmapLevelCount)
                return fail_msg([NSString stringWithFormat:
                    @"NativeXe: color attachment %lu level out of range", (unsigned long)ci]);
            colorExtra[ci] = ct;
            caExtra[ci] = cai;
        }
    }
    if (color->_device != _device)
        return fail_msg(@"NativeXe: color attachment belongs to another device");
    if (ca.slice || ca.depthPlane) {
        /* 当前只支持 2D 单切片颜色目标（3D/数组 RT 创建阶段已被拒绝）；此时 slice/depthPlane
         * 无实际分片含义，WindowServer 会传入非零值，按 level 0/slice 0 处理并记录一次。 */
        static bool slice_logged = false;
        if (!slice_logged) {
            slice_logged = true;
            nx_oslog_msg("render pass color attachment slice=%lu depthPlane=%lu level=%lu on 2D texture",
                         (unsigned long)ca.slice, (unsigned long)ca.depthPlane, (unsigned long)ca.level);
        }
    }
    if (ca.level >= color.mipmapLevelCount)
        return fail_msg([NSString stringWithFormat:
            @"NativeXe: color attachment level %lu out of range (levels=%lu)",
            (unsigned long)ca.level, (unsigned long)color.mipmapLevelCount]);
    MTLRenderPassDepthAttachmentDescriptor *da = renderPassDescriptor.depthAttachment;
    MTLRenderPassStencilAttachmentDescriptor *sa = renderPassDescriptor.stencilAttachment;
    id<MTLTexture> dtex = da ? da.texture : nil;
    id<MTLTexture> stex = sa ? sa.texture : nil;
    if (dtex) {
        if (![dtex isKindOfClass:[NXTexture class]] || dtex.device != _device)
            return fail_msg(@"NativeXe: depth attachment is not an NXTexture of this device");
        depth = (NXTexture *)dtex;
        const MTLPixelFormat f = depth->_pixelFormat;
        if (f != MTLPixelFormatDepth32Float && f != MTLPixelFormatDepth16Unorm &&
            f != MTLPixelFormatDepth32Float_Stencil8 && f != MTLPixelFormatDepth24Unorm_Stencil8)
            return fail_msg(@"NativeXe: unsupported depth attachment pixel format");
        if (depth->_width != color->_width || depth->_height != color->_height)
            return fail_msg(@"NativeXe: depth attachment size differs from color attachment");
        if (da.level || da.slice || da.depthPlane)
            return fail_msg(@"NativeXe: non-zero depth attachment level/slice/depth plane");
    }
    if (stex) {
        if (![stex isKindOfClass:[NXTexture class]] || stex.device != _device)
            return fail_msg(@"NativeXe: stencil attachment is not an NXTexture of this device");
        stencil = (NXTexture *)stex;
        const MTLPixelFormat f = stencil->_pixelFormat;
        if (f != MTLPixelFormatStencil8 && f != MTLPixelFormatDepth32Float_Stencil8 &&
            f != MTLPixelFormatDepth24Unorm_Stencil8)
            return fail_msg(@"NativeXe: unsupported stencil attachment pixel format");
        if (stencil->_width != color->_width || stencil->_height != color->_height)
            return fail_msg(@"NativeXe: stencil attachment size differs from color attachment");
        if (sa.level || sa.slice || sa.depthPlane)
            return fail_msg(@"NativeXe: non-zero stencil attachment level/slice/depth plane");
    }
    const bool depthCombined = depth && (depth->_pixelFormat == MTLPixelFormatDepth32Float_Stencil8 ||
                                         depth->_pixelFormat == MTLPixelFormatDepth24Unorm_Stencil8);
    const bool stencilCombined = stencil && (stencil->_pixelFormat == MTLPixelFormatDepth32Float_Stencil8 ||
                                             stencil->_pixelFormat == MTLPixelFormatDepth24Unorm_Stencil8);
    if ((depthCombined || stencilCombined) && depth && stencil && depth != stencil)
        return fail_msg(@"NativeXe: combined depth/stencil format requires the same texture on both attachments");
    const MTLLoadAction depthLoad = da ? da.loadAction : MTLLoadActionDontCare;
    const MTLLoadAction stencilLoad = sa ? sa.loadAction : MTLLoadActionDontCare;
    if (depthLoad > MTLLoadActionClear || stencilLoad > MTLLoadActionClear)
        return fail_msg(@"NativeXe: unsupported depth/stencil load action");
    if (da && depth && da.storeAction > MTLStoreActionCustomSampleDepthStore)
        return fail_msg(@"NativeXe: unsupported depth store action");
    if (sa && stencil && sa.storeAction > MTLStoreActionCustomSampleDepthStore)
        return fail_msg(@"NativeXe: unsupported stencil store action");

    NXRenderCommandEncoder *e = [NXRenderCommandEncoder new];
    e->_device = _device;
    e->_colorTexture = color;
    e->_noColorAttachment = noColorAttachment;
    e->_colorLevel = noColorAttachment ? 0 : ca.level;
    e->_colorSlice = (noColorAttachment || color->_parentTexture != nil) ? 0 : ca.slice;
    e->_colorDepthPlane = noColorAttachment ? 0 : ca.depthPlane;
    if (!noColorAttachment &&
        (ca.storeAction == MTLStoreActionMultisampleResolve ||
         ca.storeAction == MTLStoreActionStoreAndMultisampleResolve) &&
        [ca.resolveTexture isKindOfClass:[NXTexture class]] &&
        ca.resolveTexture.device == _device) {
        e->_resolveTexture = (NXTexture *)ca.resolveTexture;
        e->_resolveLevel = ca.resolveLevel;
        e->_resolveSlice = ca.resolveSlice;
    }
    e->_colorTexture1 = color1;
    e->_colorLevel1 = color1 ? ca1.level : 0;
    if (color1 &&
        (ca1.storeAction == MTLStoreActionMultisampleResolve ||
         ca1.storeAction == MTLStoreActionStoreAndMultisampleResolve) &&
        [ca1.resolveTexture isKindOfClass:[NXTexture class]] &&
        ca1.resolveTexture.device == _device) {
        e->_resolveTextureExtra[1] = (NXTexture *)ca1.resolveTexture;
        e->_resolveLevelExtra[1] = ca1.resolveLevel;
        e->_resolveSliceExtra[1] = ca1.resolveSlice;
    }
    for (NSUInteger ci = 2; ci < NX_MAX_COLOR_TARGETS; ci++) {
        e->_colorTextureExtra[ci] = colorExtra[ci];
        e->_colorLevelExtra[ci] = colorExtra[ci] ? caExtra[ci].level : 0;
        e->_loadActionExtra[ci] = colorExtra[ci] ? caExtra[ci].loadAction : MTLLoadActionDontCare;
        e->_storeActionExtra[ci] = colorExtra[ci] ? caExtra[ci].storeAction : MTLStoreActionDontCare;
        e->_clearColorExtra[ci] = colorExtra[ci] ? caExtra[ci].clearColor : MTLClearColorMake(0, 0, 0, 0);
        if (colorExtra[ci] &&
            (caExtra[ci].storeAction == MTLStoreActionMultisampleResolve ||
             caExtra[ci].storeAction == MTLStoreActionStoreAndMultisampleResolve) &&
            [caExtra[ci].resolveTexture isKindOfClass:[NXTexture class]] &&
            caExtra[ci].resolveTexture.device == _device) {
            e->_resolveTextureExtra[ci] = (NXTexture *)caExtra[ci].resolveTexture;
            e->_resolveLevelExtra[ci] = caExtra[ci].resolveLevel;
            e->_resolveSliceExtra[ci] = caExtra[ci].resolveSlice;
        }
    }
    e->_depthTexture = depth;
    e->_stencilTexture = stencil;
    if (da && depth &&
        (da.storeAction == MTLStoreActionMultisampleResolve ||
         da.storeAction == MTLStoreActionStoreAndMultisampleResolve) &&
        [da.resolveTexture isKindOfClass:[NXTexture class]] &&
        da.resolveTexture.device == _device) {
        e->_depthResolveTexture = (NXTexture *)da.resolveTexture;
        e->_depthResolveLevel = da.resolveLevel;
        e->_depthResolveSlice = da.resolveSlice;
        e->_depthResolveFilter = (NSUInteger)da.depthResolveFilter;
    }
    if (sa && stencil &&
        (sa.storeAction == MTLStoreActionMultisampleResolve ||
         sa.storeAction == MTLStoreActionStoreAndMultisampleResolve) &&
        [sa.resolveTexture isKindOfClass:[NXTexture class]] &&
        sa.resolveTexture.device == _device) {
        e->_stencilResolveTexture = (NXTexture *)sa.resolveTexture;
        e->_stencilResolveLevel = sa.resolveLevel;
        e->_stencilResolveSlice = sa.resolveSlice;
        e->_stencilResolveFilter = (NSUInteger)sa.stencilResolveFilter;
    }
    e->_loadAction = noColorAttachment ? MTLLoadActionDontCare : ca.loadAction;
    e->_storeAction = noColorAttachment ? MTLStoreActionDontCare : ca.storeAction;
    e->_loadAction1 = color1 ? ca1.loadAction : MTLLoadActionDontCare;
    e->_storeAction1 = color1 ? ca1.storeAction : MTLStoreActionDontCare;
    e->_depthLoadAction = da ? da.loadAction : MTLLoadActionDontCare;
    e->_depthStoreAction = da ? da.storeAction : MTLStoreActionDontCare;
    e->_stencilLoadAction = sa ? sa.loadAction : MTLLoadActionDontCare;
    e->_stencilStoreAction = sa ? sa.storeAction : MTLStoreActionDontCare;
    e->_clearColor = ca.clearColor;
    e->_clearColor1 = color1 ? ca1.clearColor : MTLClearColorMake(0, 0, 0, 0);
    e->_clearDepth = da ? da.clearDepth : 1.0;
    e->_clearStencil = sa ? sa.clearStencil : 0;
    e->_stencilRefFront = 0;
    e->_stencilRefBack = 0;
    e->_depthBoundsEnable = NO;
    e->_depthMinBound = 0.0f;
    e->_depthMaxBound = 1.0f;
    e->_haveViewport = NO;
    e->_numDraws = 0;
    if (!_encoders)
        _encoders = [NSMutableArray new];
    [_encoders addObject:e];
    return e;
}

- (id<MTLBlitCommandEncoder>)blitCommandEncoder
{
    if (self.status >= MTLCommandBufferStatusCommitted)
        return nil;
    NXBlitCommandEncoder *encoder = [NXBlitCommandEncoder new];
    encoder->_device = _device;
    if (!_encoders)
        _encoders = [NSMutableArray new];
    [_encoders addObject:encoder];
    return encoder;
}
- (id<MTLBlitCommandEncoder>)blitCommandEncoderWithDescriptor:(MTLBlitPassDescriptor *)descriptor
{
    (void)descriptor;
    return [self blitCommandEncoder];
}
- (id<MTLRenderCommandEncoder>)renderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)descriptor
                                                           label:(NSString *)label
{
    id<MTLRenderCommandEncoder> encoder = [self renderCommandEncoderWithDescriptor:descriptor];
    encoder.label = label;
    return encoder;
}

- (void)enqueue
{
    [_cond lock];
    if (_status == MTLCommandBufferStatusNotEnqueued)
        _status = MTLCommandBufferStatusEnqueued;
    [_cond unlock];
}

- (void)commit
{
    NXDevice *dev = nil;
    bool has_error = false;
    [_cond lock];
    if (_status >= MTLCommandBufferStatusCommitted) {
        [_cond unlock];
        return;
    }
    _status = MTLCommandBufferStatusCommitted;
    _kernelStartTime = (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9;
    dev = _device;
    has_error = (_error != nil);
    const bool kernel_waits = !has_error && dev && dev->_execQueue && nx_ws_kernel_waits();
    _wsKernelWaits = kernel_waits ? YES : NO;
    [_cond unlock];
    if (!dev || !dev->_execQueue) {
        nx_cb_track_inflight(self);
        [self nx_run];   /* 没有设备执行队列时退回同步执行 */
        return;
    }
    nx_cb_track_inflight(self);
    if (kernel_waits)
        nx_ws_mark_pending(self);
    dispatch_async(dev->_execQueue, ^{
        [self nx_run];
    });
    // I-119 跨进程 IOSurface 同步：非 WindowServer 客户端向 IOSurface 写入后，
    // CoreAnimation / RenderBox 常通过标准 commit（而非 commitAndWaitUntilSubmitted）提交并立即发 CATransaction；
    // NativeXe 跨进程无内核 IOSurface fence，需在 commit 返回前等 GPU 完成并发布 NXVramTag。
    if (!kernel_waits && !has_error && nx_cb_writes_iosurface_for_commit(self)) {
        const bool onExec = dispatch_get_specific((__bridge void *)dev->_execQueue) == (__bridge void *)dev->_execQueue;
        const bool onWait = dev->_waitQueue &&
            dispatch_get_specific((__bridge void *)dev->_waitQueue) == (__bridge void *)dev->_waitQueue;
        if (!onExec && !onWait) {
            static int s_force_sync = -1;
            if (s_force_sync < 0) {
                const char *v = getenv("NX_SYNC_IOSURFACE_COMMIT");
                s_force_sync = (v && *v && strcmp(v, "0") != 0) ? 1 : 0;
            }
            /* 带 MTLSharedEvent signal 的客户端（Dawn/Skia Graphite 等）已用显式 fence 同步：
             * 等 Scheduled（EXECBUFFER2 已提交到 i915 且 NXVramTag 已发布）即可返回，
             * 让 CPU 编码下一批与 GPU 执行并行，同时保持跨进程 flink dma_resv 顺序。 */
            if (!s_force_sync && nx_cb_has_event_signal(self))
                [self waitUntilScheduled];
            else
                [self waitUntilCompleted];
        }
    }
}

- (void)encodeSignalEvent:(id<MTLEvent>)event value:(uint64_t)value
{
    if (!event)
        return;
    NXEventOp *op = [NXEventOp new];
    op->_event = event;
    op->_value = value;
    op->_signal = YES;
    if (!_encoders)
        _encoders = [NSMutableArray new];
    [_encoders addObject:op];
}

- (void)encodeWaitForEvent:(id<MTLEvent>)event value:(uint64_t)value
{
    if (!event)
        return;
    NXEventOp *op = [NXEventOp new];
    op->_event = event;
    op->_value = value;
    op->_signal = NO;
    if (!_encoders)
        _encoders = [NSMutableArray new];
    [_encoders addObject:op];
}

- (void)commitAndContinue { [self commit]; }
- (void)commitAndHold { [self commit]; }

- (BOOL)commitAndWaitUntilSubmitted
{
    [self commit];
    // 1) 显示合成器（_wsKernelWaits=YES）：commit 已通过 'XGDR' selector 1 标记目标 IOSurface，
    //    由 XeGfxAccel 异步翻页线程等 ready，主线程只等 Scheduled。
    // 2) 非合成器客户端的纯内部离屏 render pass（不写 IOSurface，如 RenderBox 多 pass 图标渲染）：
    //    同样只等 Scheduled，允许 CPU 编码下一 pass 与 GPU 执行重叠；
    //    写 IOSurface / compute / blit / event 时仍等 Completed，保证跨进程可见性（I-119）与 NXVramTag 发布。
    if (_wsKernelWaits || !nx_cb_needs_sync_completion(self))
        [self waitUntilScheduled];
    else
        [self waitUntilCompleted];
    return self.status != MTLCommandBufferStatusError;
}

- (void)waitUntilScheduled
{
    [_cond lock];
    while (_status < MTLCommandBufferStatusScheduled)
        [_cond wait];
    [_cond unlock];
}

- (void)waitUntilCompleted
{
    [_cond lock];
    while (_status != MTLCommandBufferStatusCompleted && _status != MTLCommandBufferStatusError)
        [_cond wait];
    [_cond unlock];
}

/* 在设备级提交队列 _execQueue 上执行：Scheduled -> 构建并提交（EXECBUFFER2），
 * 纯渲染末尾批次异步移交串行完成队列 _waitQueue 执行 GEM_WAIT / wsmark ready / Completed。 */
- (void)nx_run
{
    auto notifyScheduled = ^{
        NSArray *scheduled = nil;
        [_cond lock];
        if (_status < MTLCommandBufferStatusScheduled) {
            _status = MTLCommandBufferStatusScheduled;
            scheduled = [_scheduledHandlers copy];
            [_scheduledHandlers removeAllObjects];
            [_cond broadcast];
        }
        [_cond unlock];
        for (MTLCommandBufferHandler handler in scheduled)
            handler(self);
    };
    const bool earlyScheduled = nx_cb_has_event_wait(self);
    if (earlyScheduled)
        notifyScheduled();

    NSError *err = nil;
    nx_render_async_wait asyncWait = {};
    NSArray<NXEventOp *> *trailingSignals = nil;
    int ret = [self nx_executeEncoders:&asyncWait trailingSignals:&trailingSignals error:&err];
    if (ret == 0)
        nx_vram_tag_publish(self);
    if (!earlyScheduled)
        notifyScheduled();

    /* _encoders 在 nx_executeEncoders + nx_vram_tag_publish 后不再被读取；
     * 离线到并发后台队列释放，避免串行 _waitQueue 为大量 encoder/draw/dispatch 的 dealloc 买单。 */
    NSMutableArray *deadEncoders = _encoders;
    _encoders = nil;
    if (deadEncoders.count > 0) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            (void)deadEncoders;
        });
    }

    dispatch_block_t finish = ^{
        int finalRet = ret;
        NSError *finalErr = err;
        if (finalRet == 0 && asyncWait.valid) {
            NSError *werr = nil;
            int wr = nx_render_async_wait_complete(&asyncWait, &werr);
            if (wr != 0) {
                finalRet = wr;
                finalErr = werr;
            }
        }
        if (finalRet == 0) {
            for (NXEventOp *op in trailingSignals) {
                if ([op->_event isKindOfClass:[NXSharedEvent class]])
                    [(NXSharedEvent *)op->_event nx_setSignaledValue:op->_value];
            }
            _gpuEndTime = (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9;
        }
        nx_ws_mark_ready(self);
        nx_cb_release_inflight(self);

        NSArray *completed = nil;
        [_cond lock];
        if (finalRet != 0)
            _error = finalErr ?: nx_make_error([NSString stringWithFormat:@"NativeXe: submit failed (%d)", finalRet]);
        _status = finalRet == 0 ? MTLCommandBufferStatusCompleted : MTLCommandBufferStatusError;
        _kernelEndTime = (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9;
        completed = [_completedHandlers copy];
        [_completedHandlers removeAllObjects];
        [_cond unlock];
        /* 先跑完完成回调再唤醒 waitUntilCompleted：等待返回时 handler 已经执行过。 */
        for (MTLCommandBufferHandler handler in completed)
            handler(self);
        [_cond lock];
        [_cond broadcast];
        [_cond unlock];
    };
    if (_device && _device->_waitQueue)
        dispatch_async(_device->_waitQueue, finish);
    else
        finish();
}

- (int)nx_executeEncoders:(nx_render_async_wait *)outAsyncWait
          trailingSignals:(NSArray<NXEventOp *> **)outTrailingSignals
                    error:(NSError **)outErr
{
    if (outAsyncWait)
        *outAsyncWait = {};
    if (outTrailingSignals)
        *outTrailingSignals = nil;
    /* encoder 创建阶段失败（例如 texture 不是 NXTexture）已经记下错误：
     * 不能让 command buffer 静默走到 Completed。 */
    if (_error) {
        if (outErr)
            *outErr = _error;
        return -1;
    }
    _gpuStartTime = (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9;
    NSError *err = nil;
    nx_render_batch renderBatch = {};
    bool haveRenderBatch = false;
    bool cbSubmittedGpu = false;
    bool cbSubmittedComputeOrBlt = false;
    auto flushRenderBatchSync = [&]() -> int {
        if (!haveRenderBatch)
            return 0;
        int fr = nx_render_batch_flush(&renderBatch, &err);
        nx_render_batch_end(&renderBatch);
        haveRenderBatch = false;
        return fr;
    };
    const NSUInteger encCount = _encoders.count;
    for (NSUInteger idx = 0; idx < encCount; idx++) {
        id enc = _encoders[idx];
        int ret;
        if ([enc isKindOfClass:[NXRenderCommandEncoder class]]) {
            if (!haveRenderBatch) {
                ret = nx_render_batch_begin(_device, &renderBatch, &err);
                if (ret != 0) {
                    if (outErr)
                        *outErr = err ?: nx_make_error([NSString stringWithFormat:@"NativeXe: submit failed (%d)", ret]);
                    return ret;
                }
                haveRenderBatch = true;
            }
            ret = [(NXRenderCommandEncoder *)enc nx_executeWithBatch:&renderBatch error:&err];
            if (ret != 0) {
                nx_render_batch_end(&renderBatch);
                haveRenderBatch = false;
                if (outErr)
                    *outErr = err ?: nx_make_error([NSString stringWithFormat:@"NativeXe: submit failed (%d)", ret]);
                return ret;
            }
            continue;
        }
        /* 空 Blit encoder（如仅含 synchronizeResource: 的 no-op）无需同步 flush/drain GPU。 */
        if ([enc isKindOfClass:[NXBlitCommandEncoder class]]) {
            NXBlitCommandEncoder *be = (NXBlitCommandEncoder *)enc;
            if (!be->_error && be->_ended && be->_operations.count == 0)
                continue;
        }
        /* 已满足的 encodeWaitForEvent: 无需同步 flush/drain GPU。 */
        if ([enc isKindOfClass:[NXEventOp class]]) {
            NXEventOp *op = (NXEventOp *)enc;
            if (!op->_signal && [op->_event isKindOfClass:[NXSharedEvent class]] &&
                ((NXSharedEvent *)op->_event).signaledValue >= op->_value)
                continue;
        }
        /* 尾随全部是 encodeSignalEvent: 时，不阻塞 _execQueue 做同步 GEM_WAIT，
         * 将 render batch 异步提交并把 signal 移交 _waitQueue 在 GPU 完成后触发。 */
        if (haveRenderBatch && outAsyncWait && outTrailingSignals &&
            _device && _device->_waitQueue &&
            [enc isKindOfClass:[NXEventOp class]] && ((NXEventOp *)enc)->_signal) {
            bool allTrailingSignals = true;
            for (NSUInteger j = idx + 1; j < encCount; j++) {
                id nxt = _encoders[j];
                if (![nxt isKindOfClass:[NXEventOp class]] || !((NXEventOp *)nxt)->_signal) {
                    allTrailingSignals = false;
                    break;
                }
            }
            if (allTrailingSignals) {
                NSMutableArray<NXEventOp *> *sigs = [NSMutableArray arrayWithCapacity:(encCount - idx)];
                for (NSUInteger j = idx; j < encCount; j++)
                    [sigs addObject:(NXEventOp *)_encoders[j]];
                *outTrailingSignals = sigs;
                break;
            }
        }
        /* Compute 与 Render 共用同一条 i915 NX_RING_RENDER (RCS0) 环且按上下文 FIFO 执行；
         * Blit 走 GPU BLT (BCS0) 时也由 i915 dma_resv 自动跨环同步，仅在 CPU 回退真正碰到在途资源时才 drain：
         * 因此遇到 Compute 或 Blit encoder 时均将挂起的 render batch 异步提交并移交 _waitQueue，
         * 彻底消除 render/compute/blit 交错时的同步 GEM_WAIT 与 GPU 管线气泡。 */
        if (([enc isKindOfClass:[NXComputeCommandEncoder class]] ||
             [enc isKindOfClass:[NXBlitCommandEncoder class]]) &&
            _device && _device->_waitQueue) {
            if (haveRenderBatch) {
                if (renderBatch.pending) {
                    nx_render_async_wait midWait = {};
                    int fr = nx_render_batch_flush_async(&renderBatch, &midWait, &err);
                    nx_render_batch_end(&renderBatch);
                    haveRenderBatch = false;
                    if (fr != 0) {
                        if (outErr)
                            *outErr = err ?: nx_make_error([NSString stringWithFormat:@"NativeXe: submit failed (%d)", fr]);
                        return fr;
                    }
                    cbSubmittedGpu = true;
                    dispatch_async(_device->_waitQueue, ^{
                        nx_render_async_wait_complete(&midWait, NULL);
                    });
                } else {
                    nx_render_batch_end(&renderBatch);
                    haveRenderBatch = false;
                }
            }
            if ([enc isKindOfClass:[NXComputeCommandEncoder class]]) {
                ret = [(NXComputeCommandEncoder *)enc nx_executeWithError:&err];
                if (ret == 0) {
                    cbSubmittedGpu = true;
                    cbSubmittedComputeOrBlt = true;
                }
            } else {
                NXBlitCommandEncoder *be = (NXBlitCommandEncoder *)enc;
                be->_priorGpuWork = cbSubmittedGpu ? YES : NO;
                be->_priorComputeOrBlt = cbSubmittedComputeOrBlt ? YES : NO;
                be->_drainedGpu = NO;
                ret = [be nx_executeWithError:&err];
                if (ret == 0) {
                    cbSubmittedGpu = be->_priorGpuWork ? true : false;
                    cbSubmittedComputeOrBlt = be->_priorComputeOrBlt ? true : false;
                }
            }
            if (ret != 0) {
                if (outErr)
                    *outErr = err ?: nx_make_error([NSString stringWithFormat:@"NativeXe: submit failed (%d)", ret]);
                return ret;
            }
            continue;
        }
        ret = flushRenderBatchSync();
        if (ret != 0) {
            if (outErr)
                *outErr = err ?: nx_make_error([NSString stringWithFormat:@"NativeXe: submit failed (%d)", ret]);
            return ret;
        }
        /* CPU blit / event（以及无 _waitQueue 回退时的 compute）前排空更早异步提交的 batch。 */
        [_device nx_drainWaitQueue];
        if ([enc isKindOfClass:[NXComputeCommandEncoder class]])
            ret = [(NXComputeCommandEncoder *)enc nx_executeWithError:&err];
        else if ([enc isKindOfClass:[NXBlitCommandEncoder class]])
            ret = [(NXBlitCommandEncoder *)enc nx_executeWithError:&err];
        else if ([enc isKindOfClass:[NXEventOp class]]) {
            NXEventOp *op = (NXEventOp *)enc;
            if ([op->_event isKindOfClass:[NXSharedEvent class]]) {
                NXSharedEvent *sev = (NXSharedEvent *)op->_event;
                if (op->_signal) {
                    [sev nx_setSignaledValue:op->_value];
                } else {
                    BOOL ok = [sev waitUntilSignaledValue:op->_value timeoutMS:5000];
                    if (!ok)
                        nx_oslog_msg("encodeWaitForEvent timeout: value=%llu current=%llu",
                                     (unsigned long long)op->_value,
                                     (unsigned long long)sev.signaledValue);
                }
            }
            continue;
        }
        else
            continue;
        if (ret != 0) {
            if (outErr)
                *outErr = err ?: nx_make_error([NSString stringWithFormat:@"NativeXe: submit failed (%d)", ret]);
            return ret;
        }
    }
    if (haveRenderBatch) {
        if (renderBatch.pending && outAsyncWait && _device && _device->_waitQueue) {
            int fr = nx_render_batch_flush_async(&renderBatch, outAsyncWait, &err);
            if (fr != 0) {
                nx_render_batch_end(&renderBatch);
                if (outErr)
                    *outErr = err ?: nx_make_error([NSString stringWithFormat:@"NativeXe: submit failed (%d)", fr]);
                return fr;
            }
        } else {
            int fr = flushRenderBatchSync();
            if (fr != 0) {
                if (outErr)
                    *outErr = err ?: nx_make_error([NSString stringWithFormat:@"NativeXe: submit failed (%d)", fr]);
                return fr;
            }
        }
    }
    return 0;
}

- (void)addCompletedHandler:(MTLCommandBufferHandler)block
{
    if (!block)
        return;
    MTLCommandBufferHandler handler = [block copy];
    BOOL call_now = NO;
    [_cond lock];
    if (_status == MTLCommandBufferStatusCompleted || _status == MTLCommandBufferStatusError)
        call_now = YES;
    else
        [_completedHandlers addObject:handler];
    [_cond unlock];
    if (call_now)
        handler(self);
}

- (void)addScheduledHandler:(MTLCommandBufferHandler)block
{
    if (!block)
        return;
    MTLCommandBufferHandler handler = [block copy];
    BOOL call_now = NO;
    [_cond lock];
    if (_status >= MTLCommandBufferStatusScheduled)
        call_now = YES;
    else
        [_scheduledHandlers addObject:handler];
    [_cond unlock];
    if (call_now)
        handler(self);
}

@end
