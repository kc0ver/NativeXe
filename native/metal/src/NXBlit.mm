// SPDX-License-Identifier: BSD-2-Clause
// Linear CPU blits executed in command-buffer order between synchronous GPU submissions.

#import "NXMetal.h"

#include "nx_backend.h"
#include "nx_cmd.h"

#include <IOSurface/IOSurface.h>
#include <algorithm>
#include <errno.h>
#include <math.h>
#include <string.h>

namespace {

struct NXBlitSpan {
    NXBuffer *buffer;
    NXTexture *texture;
    NSUInteger offset;
    NSUInteger pitch;
    uint32_t originXByte;
    uint32_t originY;
    bool tiled;

    uint8_t *address() const
    {
        void *base = buffer ? [buffer contents] : [texture nx_ensureCpuMap];
        return static_cast<uint8_t *>(base) + offset;
    }
};

bool nx_blit_range_fits(NSUInteger length, NSUInteger offset, NSUInteger pitch,
                        NSUInteger rowBytes, NSUInteger rows)
{
    NSUInteger lastRow, end;
    return pitch >= rowBytes && !__builtin_mul_overflow(rows - 1, pitch, &lastRow) &&
           !__builtin_add_overflow(offset, lastRow, &end) &&
           !__builtin_add_overflow(end, rowBytes, &end) && end <= length;
}

bool nx_blit_buffer(NXDevice *device, id<MTLBuffer> resource, NSUInteger offset,
                     NSUInteger pitch, NSUInteger rowBytes, NSUInteger rows, NXBlitSpan *span)
{
    if (![resource isKindOfClass:[NXBuffer class]] || resource.device != device)
        return false;
    NXBuffer *buffer = (NXBuffer *)resource;
    if (rows == 1 && pitch == 0)
        pitch = rowBytes;
    if (!nx_blit_range_fits(buffer->_length, offset, pitch, rowBytes, rows))
        return false;
    *span = {buffer, nil, offset, pitch, 0, 0, false};
    return true;
}

bool nx_blit_texture(NXDevice *device, id<MTLTexture> resource, NSUInteger slice, NSUInteger level,
                      MTLOrigin origin, MTLSize size, NXBlitSpan *span)
{
    if (![resource isKindOfClass:[NXTexture class]] || resource.device != device ||
        origin.z || size.depth != 1)
        return false;
    NXTexture *texture = (NXTexture *)resource;
    const NSUInteger maxSlices = (texture->_textureType == MTLTextureTypeCube)
                                     ? 6
                                     : (texture->_arrayLength ? texture->_arrayLength : 1);
    if ((!texture->_cpu && !texture->_bo) || level >= texture.mipmapLevelCount ||
        slice >= maxSlices)
        return false;
    const nx_cmd_texture_level &lv = texture->_levels[level];
    const NSUInteger bpp = texture->_bpp ? texture->_bpp : 4;
    if (origin.x > lv.width || size.width > lv.width - origin.x ||
        origin.y > lv.height || size.height > lv.height - origin.y)
        return false;
    NSUInteger rowBytes, x, y, sliceBytes, sliceOff, end, offset;
    const NSUInteger pitch = lv.pitch;
    const bool isCube = (texture->_textureType == MTLTextureTypeCube);
    if (__builtin_mul_overflow(size.width, bpp, &rowBytes) ||
        __builtin_mul_overflow(origin.x, bpp, &x) ||
        __builtin_mul_overflow(origin.y, pitch, &y) ||
        (!isCube && __builtin_mul_overflow((NSUInteger)lv.height, pitch, &sliceBytes)) ||
        (isCube && ((sliceBytes = texture->_volumeSlicePitch) == 0)) ||
        __builtin_mul_overflow(slice, sliceBytes, &sliceOff) ||
        __builtin_add_overflow(sliceOff, (NSUInteger)lv.offset, &sliceOff) ||
        __builtin_add_overflow(x, rowBytes, &end) || end > pitch ||
        __builtin_add_overflow(sliceOff, y, &offset) ||
        __builtin_add_overflow(offset, x, &offset) ||
        !nx_blit_range_fits(texture->_allocSize, offset, pitch, rowBytes, size.height))
        return false;
    if (texture->_tiled) {
        *span = {nil, texture, 0, pitch, (uint32_t)x, (uint32_t)origin.y, true};
        return true;
    }
    *span = {nil, texture, offset, pitch, (uint32_t)x, (uint32_t)origin.y, false};
    return true;
}

} // namespace

typedef void (^NXBlitOperation)(void);

@implementation NXBlitCommandEncoder

+ (BOOL)resolveInstanceMethod:(SEL)selector
{
    if (nx_install_protocol_stub(self, @protocol(MTLBlitCommandEncoder), selector) ||
        nx_install_protocol_stub(self, @protocol(MTLCommandEncoder), selector))
        return YES;
    if (nx_install_catchall_stub(self, selector))
        return YES;
    return [super resolveInstanceMethod:selector];
}

- (id<MTLDevice>)device { return _device; }
- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)label { _label = [label copy]; }
- (void)endEncoding { _ended = YES; }
- (void)updateFence:(id<MTLFence>)fence { (void)fence; }
- (void)waitForFence:(id<MTLFence>)fence { (void)fence; }
- (void)memoryBarrier { }

- (void)nx_recordOperation:(NXBlitOperation)operation
{
    if (_ended || _error)
        return;
    if (!_operations)
        _operations = [NSMutableArray new];
    [_operations addObject:[operation copy]];
}

- (void)nx_recordWrittenTexture:(NXTexture *)tex
{
    if (!tex || !tex->_surface)
        return;
    const uint32_t sid = IOSurfaceGetID(tex->_surface);
    if (!sid)
        return;
    if (!_writtenSurfaceIDs)
        _writtenSurfaceIDs = [NSMutableSet new];
    if (![_writtenSurfaceIDs containsObject:@(sid)]) {
        [_writtenSurfaceIDs addObject:@(sid)];
        if (!_writtenTextures)
            _writtenTextures = [NSMutableArray new];
        [_writtenTextures addObject:tex];
    }
}

- (void)nx_drainBeforeCpuAccess:(id)a other:(id)b
{
    if (_drainedGpu || !_device)
        return;
    bool needDrain = _priorGpuWork ? true : false;
    auto resInFlight = [](id r) -> bool {
        if (!r)
            return false;
        if ([r isKindOfClass:[NXTexture class]])
            return __atomic_load_n(&((NXTexture *)r)->_inFlightUses, __ATOMIC_ACQUIRE) > 1;
        if ([r isKindOfClass:[NXBuffer class]])
            return __atomic_load_n(&((NXBuffer *)r)->_inFlightUses, __ATOMIC_ACQUIRE) > 1;
        return false;
    };
    if (!needDrain && (resInFlight(a) || resInFlight(b)))
        needDrain = true;
    if (needDrain) {
        [_device nx_drainWaitQueue];
        _drainedGpu = YES;
        _priorGpuWork = NO;
    }
}

- (void)nx_trackResource:(id)res
{
    if (!res)
        return;
    if (!_trackedResources)
        _trackedResources = [NSMutableArray new];
    if (![_trackedResources containsObject:res])
        [_trackedResources addObject:res];
}

- (void)nx_trackWriteBuffer:(NXBuffer *)buf
{
    if (!buf)
        return;
    if (!_trackedWriteBuffers)
        _trackedWriteBuffers = [NSMutableArray new];
    if ([_trackedWriteBuffers indexOfObjectIdenticalTo:buf] == NSNotFound)
        [_trackedWriteBuffers addObject:buf];
}

- (void)nx_recordCopyFrom:(const NXBlitSpan &)source to:(const NXBlitSpan &)destination
                rowBytes:(NSUInteger)rowBytes rows:(NSUInteger)rows
{
    [self nx_trackResource:source.texture];
    [self nx_trackResource:source.buffer];
    [self nx_trackResource:destination.texture];
    [self nx_trackResource:destination.buffer];
    if (destination.buffer)
        [self nx_trackWriteBuffer:destination.buffer];
    if (destination.texture)
        [self nx_recordWrittenTexture:destination.texture];
    const NXBlitSpan sourceSpan = source;
    const NXBlitSpan destinationSpan = destination;
    [self nx_recordOperation:^{
        /* 大尺寸拷贝（>= 64 KiB、不同 BO）优先走专用 Copy/BLT 引擎
         * （I915_EXEC_BLT / GFX125_XY_BLOCK_COPY_BLT），覆盖：
         * 1) Texture <-> Texture（Linear/Tile4 任意组合）
         * 2) Buffer  <-> Texture（glTexSubImage2D / readback）
         * 3) Buffer  <-> Buffer（线性块拷 + <4KB 尾部 CPU 补齐）
         * 彻底避免 CPU 从 WC 映射 BO 做 memmove 读取的性能灾难。 */
        nx_bo *srcBO = sourceSpan.buffer ? sourceSpan.buffer->_bo
                     : (sourceSpan.texture ? sourceSpan.texture->_bo : NULL);
        nx_bo *dstBO = destinationSpan.buffer ? destinationSpan.buffer->_bo
                     : (destinationSpan.texture ? destinationSpan.texture->_bo : NULL);
        const NSUInteger totalBytes = rowBytes * rows;
        auto spanInFlight = [](const NXBlitSpan &sp) -> bool {
            if (sp.texture)
                return __atomic_load_n(&sp.texture->_inFlightUses, __ATOMIC_ACQUIRE) > 1;
            if (sp.buffer)
                return __atomic_load_n(&sp.buffer->_inFlightUses, __ATOMIC_ACQUIRE) > 1;
            return false;
        };
        /* 只要任一资源在途或本 CB 已有前序 GPU 提交，回退 CPU 路径必然触发
         * nx_drainBeforeCpuAccess -> nx_drainWaitQueue（毫秒级全管线停顿）；
         * 此时无论拷贝多小都优先走异步 GPU BLT，彻底消除列表滚动等频繁小纹理上传时的停顿。 */
        const bool avoidDrain = _priorGpuWork || spanInFlight(sourceSpan) || spanInFlight(destinationSpan);
        if (srcBO && dstBO && srcBO != dstBO && (totalBytes >= (4u << 10) || avoidDrain) &&
            _device && _device->_dev) {
            auto run_blt_copy_with_src = [&](nx_bo *effSrcBO, uint32_t preSlot, bool hasPreSlot,
                                             const nx_cmd_blt_copy_params &bp) -> bool {
                uint32_t slot = preSlot;
                if (!hasPreSlot) {
                    slot = _device->_computeNextSlot++ % NX_COMPUTE_SCRATCH_SLOTS;
                    dispatch_semaphore_wait(_device->_computeSlotFree[slot], DISPATCH_TIME_FOREVER);
                }
                struct NXBltSlotGuard {
                    dispatch_semaphore_t sem;
                    bool armed;
                    ~NXBltSlotGuard() {
                        if (armed && sem)
                            dispatch_semaphore_signal(sem);
                    }
                } slotGuard{ _device->_computeSlotFree[slot], !hasPreSlot };

                if (![_device nx_ensureComputeScratchSlot:slot
                                                needState:NO
                                                needTable:NO
                                                needBytes:NO
                                               batchBytes:4096
                                                    error:NULL])
                    return false;
                nx_cmd_buf *cb = _device->_computeCmdBuf;
                nx_bo *batch = _device->_computeBatchBO[slot];
                nx_cmd_reset(cb);
                if (!cb || !batch || nx_cmd_blt_copy(cb, &bp) != 0 || nx_cmd_blt_end(cb) != 0)
                    return false;
                __sync_synchronize();
                nx_bo *bos[3] = { effSrcBO, dstBO, batch };
                uint8_t wr[3] = { 0, 1, 0 };
                nx_submit sub{};
                sub.ring = NX_RING_COPY;
                sub.cmd = nx_cmd_data(cb);
                sub.cmd_dwords = nx_cmd_len(cb);
                sub.bos = bos;
                sub.n_bos = 3;
                sub.has_write_mask = 1;
                sub.bo_writable = wr;
                char berr[128] = {};
                if (_device->_waitQueue) {
                    uint32_t handle = 0;
                    const int r = nx_submit_async(_device->_dev, &sub, &handle, berr, sizeof(berr));
                    if (r == 0) {
                        slotGuard.armed = false;
                        _priorGpuWork = YES;
                        _priorComputeOrBlt = YES;
                        _drainedGpu = NO;
                        NXDevice *dev = _device;
                        dispatch_async(dev->_waitQueue, ^{
                            char werr[128] = {};
                            uint64_t wus = 0;
                            nx_wait_handle(dev->_dev, handle, &wus, werr, sizeof(werr));
                            dispatch_semaphore_signal(dev->_computeSlotFree[slot]);
                        });
                        return true;
                    }
                    nx_oslog_msg("blt-copy async fallback to CPU (%s)", berr);
                    return false;
                }
                const int r = nx_submit_exec(_device->_dev, &sub, berr, sizeof(berr));
                if (r == 0)
                    return true;
                nx_oslog_msg("blt-copy fallback to CPU (%s)", berr);
                return false;
            };
            auto run_blt_copy = [&](const nx_cmd_blt_copy_params &bp) -> bool {
                return run_blt_copy_with_src(srcBO, 0, false, bp);
            };

            const bool texOkSrc = !sourceSpan.texture ||
                (!sourceSpan.texture->_bufferOffset &&
                 sourceSpan.texture.mipmapLevelCount == 1 &&
                 sourceSpan.texture->_arrayLength <= 1);
            const bool texOkDst = !destinationSpan.texture ||
                (!destinationSpan.texture->_bufferOffset &&
                 destinationSpan.texture.mipmapLevelCount == 1 &&
                 destinationSpan.texture->_arrayLength <= 1);

            if (sourceSpan.texture && destinationSpan.texture && texOkSrc && texOkDst &&
                sourceSpan.texture->_pixelFormat == destinationSpan.texture->_pixelFormat) {
                const uint32_t bpp = sourceSpan.texture->_bpp ? sourceSpan.texture->_bpp : 4u;
                const bool sameSurf = sourceSpan.texture->_surface && destinationSpan.texture->_surface &&
                    IOSurfaceGetID(sourceSpan.texture->_surface) == IOSurfaceGetID(destinationSpan.texture->_surface);
                if (!sameSurf && (rowBytes % bpp) == 0 && (sourceSpan.originXByte % bpp) == 0 &&
                    (destinationSpan.originXByte % bpp) == 0) {
                    if (sourceSpan.texture->_buffer && sourceSpan.texture->_buffer->_hostPtr)
                        [sourceSpan.texture->_buffer nx_syncFromHost:"blt"];
                    nx_cmd_blt_copy_params bp{};
                    bp.src.addr = nx_bo_gpu_addr(srcBO);
                    bp.src.width = (uint32_t)sourceSpan.texture->_width;
                    bp.src.height = (uint32_t)sourceSpan.texture->_height;
                    bp.src.pitch = (uint32_t)sourceSpan.pitch;
                    bp.src.tiled = sourceSpan.tiled ? 1u : 0u;
                    bp.dst.addr = nx_bo_gpu_addr(dstBO);
                    bp.dst.width = (uint32_t)destinationSpan.texture->_width;
                    bp.dst.height = (uint32_t)destinationSpan.texture->_height;
                    bp.dst.pitch = (uint32_t)destinationSpan.pitch;
                    bp.dst.tiled = destinationSpan.tiled ? 1u : 0u;
                    bp.src_x = sourceSpan.originXByte / bpp;
                    bp.src_y = sourceSpan.originY;
                    bp.dst_x = destinationSpan.originXByte / bpp;
                    bp.dst_y = destinationSpan.originY;
                    bp.width = (uint32_t)(rowBytes / bpp);
                    bp.height = (uint32_t)rows;
                    bp.bpp = bpp;
                    if (run_blt_copy(bp))
                        return;
                }
            } else if ((sourceSpan.buffer && destinationSpan.texture && texOkDst) ||
                       (sourceSpan.texture && destinationSpan.buffer && texOkSrc)) {
                NXTexture *tex = sourceSpan.texture ? sourceSpan.texture : destinationSpan.texture;
                NXBuffer *buf = sourceSpan.buffer ? sourceSpan.buffer : destinationSpan.buffer;
                const NXBlitSpan &bufSpan = sourceSpan.buffer ? sourceSpan : destinationSpan;
                const NXBlitSpan &texSpan = sourceSpan.texture ? sourceSpan : destinationSpan;
                const uint32_t bpp = tex->_bpp ? tex->_bpp : 4u;
                const uint64_t bufAddr = nx_bo_gpu_addr(buf->_bo) + bufSpan.offset;
                if ((bufAddr & 63ull) == 0 && (bufSpan.pitch % bpp) == 0 && (bufSpan.pitch & 3u) == 0 &&
                    (rowBytes % bpp) == 0 && (texSpan.originXByte % bpp) == 0 &&
                    bufSpan.pitch <= 262140u && rows <= 32767u && (rowBytes / bpp) <= 32767u) {
                    if (sourceSpan.buffer && sourceSpan.buffer->_hostPtr)
                        [sourceSpan.buffer nx_syncFromHost:"blt"];
                    else if (sourceSpan.texture && sourceSpan.texture->_buffer && sourceSpan.texture->_buffer->_hostPtr)
                        [sourceSpan.texture->_buffer nx_syncFromHost:"blt"];
                    nx_cmd_blt_copy_params bp{};
                    nx_cmd_blt_surface bs{};
                    bs.addr = bufAddr;
                    bs.width = (uint32_t)(bufSpan.pitch / bpp);
                    bs.height = (uint32_t)rows;
                    bs.pitch = (uint32_t)bufSpan.pitch;
                    bs.tiled = 0;
                    nx_cmd_blt_surface ts{};
                    ts.addr = nx_bo_gpu_addr(tex->_bo);
                    ts.width = (uint32_t)tex->_width;
                    ts.height = (uint32_t)tex->_height;
                    ts.pitch = (uint32_t)texSpan.pitch;
                    ts.tiled = texSpan.tiled ? 1u : 0u;
                    if (sourceSpan.buffer) {
                        bp.src = bs;
                        bp.dst = ts;
                        bp.src_x = 0;
                        bp.src_y = 0;
                        bp.dst_x = texSpan.originXByte / bpp;
                        bp.dst_y = texSpan.originY;
                    } else {
                        bp.src = ts;
                        bp.dst = bs;
                        bp.src_x = texSpan.originXByte / bpp;
                        bp.src_y = texSpan.originY;
                        bp.dst_x = 0;
                        bp.dst_y = 0;
                    }
                    bp.width = (uint32_t)(rowBytes / bpp);
                    bp.height = (uint32_t)rows;
                    bp.bpp = bpp;
                    if (run_blt_copy(bp))
                        return;
                } else if (sourceSpan.buffer && destinationSpan.texture && texOkDst &&
                           __atomic_load_n(&buf->_inFlightGpuWrites, __ATOMIC_ACQUIRE) == 0 &&
                           (rowBytes % bpp) == 0 && (texSpan.originXByte % bpp) == 0 &&
                           rows <= 32767u && (rowBytes / bpp) <= 32767u) {
                    /* 非 64B 基址或非 4B 行距对齐的 buf->tex（常见于 glTexSubImage2D 上传 R8/A8 字形或图标）：
                     * 只要没有任何在途 GPU 写入 src 缓冲（允许跨多 CB 共享只读 staging ring buffer），
                     * 按 64B 对齐行距拷入 64 KiB 暂存 BO 分带异步 GPU BLT，
                     * 全程不触碰在途 dst 纹理的 CPU 映射，零 drain 完成上传。 */
                    const uint32_t alignedPitch = (uint32_t)((rowBytes + 63u) & ~(NSUInteger)63u);
                    if (alignedPitch > 0 && alignedPitch <= 65536u && alignedPitch <= 262140u) {
                        if (sourceSpan.buffer->_hostPtr)
                            [sourceSpan.buffer nx_syncFromHost:"blt"];
                        uint8_t *src = sourceSpan.address();
                        const NSUInteger maxBandRows = 65536u / alignedPitch;
                        NSUInteger doneRows = 0;
                        bool allOk = true;
                        while (doneRows < rows) {
                            const NSUInteger bandRows = std::min(rows - doneRows, maxBandRows);
                            const uint32_t slot = _device->_computeNextSlot++ % NX_COMPUTE_SCRATCH_SLOTS;
                            dispatch_semaphore_wait(_device->_computeSlotFree[slot], DISPATCH_TIME_FOREVER);
                            if (![_device nx_ensureComputeScratchSlot:slot
                                                            needState:NO
                                                            needTable:NO
                                                            needBytes:YES
                                                           batchBytes:4096
                                                                error:NULL]) {
                                dispatch_semaphore_signal(_device->_computeSlotFree[slot]);
                                allOk = false;
                                break;
                            }
                            uint8_t *stageDst = (uint8_t *)_device->_computeBytesMap[slot];
                            for (NSUInteger r = 0; r < bandRows; r++) {
                                memcpy(stageDst + r * alignedPitch,
                                       src + (doneRows + r) * bufSpan.pitch,
                                       rowBytes);
                            }
                            nx_cmd_blt_copy_params bp{};
                            bp.src.addr = nx_bo_gpu_addr(_device->_computeBytesBO[slot]);
                            bp.src.width = alignedPitch / bpp;
                            bp.src.height = (uint32_t)bandRows;
                            bp.src.pitch = alignedPitch;
                            bp.src.tiled = 0;
                            bp.dst.addr = nx_bo_gpu_addr(tex->_bo);
                            bp.dst.width = (uint32_t)tex->_width;
                            bp.dst.height = (uint32_t)tex->_height;
                            bp.dst.pitch = (uint32_t)texSpan.pitch;
                            bp.dst.tiled = texSpan.tiled ? 1u : 0u;
                            bp.src_x = 0;
                            bp.src_y = 0;
                            bp.dst_x = texSpan.originXByte / bpp;
                            bp.dst_y = texSpan.originY + (uint32_t)doneRows;
                            bp.width = (uint32_t)(rowBytes / bpp);
                            bp.height = (uint32_t)bandRows;
                            bp.bpp = bpp;
                            if (!run_blt_copy_with_src(_device->_computeBytesBO[slot], slot, true, bp)) {
                                dispatch_semaphore_signal(_device->_computeSlotFree[slot]);
                                allOk = false;
                                break;
                            }
                            doneRows += bandRows;
                        }
                        if (allOk)
                            return;
                    }
                }
            } else if (sourceSpan.buffer && destinationSpan.buffer && rows == 1) {
                const uint64_t sAddr = nx_bo_gpu_addr(srcBO) + sourceSpan.offset;
                const uint64_t dAddr = nx_bo_gpu_addr(dstBO) + destinationSpan.offset;
                constexpr uint32_t kRowBytes = 4096u;
                const uint64_t fullRows = rowBytes / kRowBytes;
                if ((sAddr & 63ull) == 0 && (dAddr & 63ull) == 0 &&
                    fullRows >= 1u && fullRows <= 32767u) {
                    if (sourceSpan.buffer->_hostPtr)
                        [sourceSpan.buffer nx_syncFromHost:"blt"];
                    nx_cmd_blt_copy_params bp{};
                    bp.src.addr = sAddr;
                    bp.src.width = kRowBytes / 4u;
                    bp.src.height = (uint32_t)fullRows;
                    bp.src.pitch = kRowBytes;
                    bp.src.tiled = 0;
                    bp.dst.addr = dAddr;
                    bp.dst.width = kRowBytes / 4u;
                    bp.dst.height = (uint32_t)fullRows;
                    bp.dst.pitch = kRowBytes;
                    bp.dst.tiled = 0;
                    bp.width = kRowBytes / 4u;
                    bp.height = (uint32_t)fullRows;
                    bp.bpp = 4u;
                    if (run_blt_copy(bp)) {
                        const NSUInteger copied = (NSUInteger)fullRows * kRowBytes;
                        if (copied < rowBytes) {
                            [self nx_drainBeforeCpuAccess:sourceSpan.buffer other:destinationSpan.buffer];
                            uint8_t *src = sourceSpan.address();
                            uint8_t *dst = destinationSpan.address();
                            memmove(dst + copied, src + copied, rowBytes - copied);
                        }
                        return;
                    }
                }
            }
        }
        [self nx_drainBeforeCpuAccess:(sourceSpan.texture ?: (id)sourceSpan.buffer)
                                other:(destinationSpan.texture ?: (id)destinationSpan.buffer)];
        uint8_t *src = sourceSpan.address();
        uint8_t *dst = destinationSpan.address();
        if (totalBytes >= (16u << 10)) {
            static uint32_t s_cpu_blit_log = 0;
            if (__atomic_fetch_add(&s_cpu_blit_log, 1, __ATOMIC_RELAXED) < 12) {
                nx_oslog_msg("cpu-blit #%u: %s->%s bytes=%lu (%lux%lu) tiled=%d->%d off=%lu->%lu pitch=%lu->%lu",
                             s_cpu_blit_log,
                             sourceSpan.buffer ? "buf" : "tex",
                             destinationSpan.buffer ? "buf" : "tex",
                             (unsigned long)totalBytes, (unsigned long)rowBytes, (unsigned long)rows,
                             sourceSpan.tiled ? 1 : 0, destinationSpan.tiled ? 1 : 0,
                             (unsigned long)sourceSpan.offset, (unsigned long)destinationSpan.offset,
                             (unsigned long)sourceSpan.pitch, (unsigned long)destinationSpan.pitch);
            }
        }
        if (sourceSpan.tiled || destinationSpan.tiled) {
            if (sourceSpan.tiled && !destinationSpan.tiled) {
                nx_tile4_copy_tiled_to_linear(dst, (uint32_t)destinationSpan.pitch,
                                              src, (uint32_t)sourceSpan.pitch,
                                              sourceSpan.originXByte, sourceSpan.originY,
                                              (uint32_t)rowBytes, (uint32_t)rows);
            } else if (!sourceSpan.tiled && destinationSpan.tiled) {
                nx_tile4_copy_linear_to_tiled(dst, (uint32_t)destinationSpan.pitch,
                                              src, (uint32_t)sourceSpan.pitch,
                                              destinationSpan.originXByte, destinationSpan.originY,
                                              (uint32_t)rowBytes, (uint32_t)rows);
            } else {
                const bool sameTex = sourceSpan.texture == destinationSpan.texture;
                uint8_t *tmp = sameTex ? (uint8_t *)malloc(rowBytes * rows) : nullptr;
                if (tmp) {
                    nx_tile4_copy_tiled_to_linear(tmp, (uint32_t)rowBytes,
                                                  src, (uint32_t)sourceSpan.pitch,
                                                  sourceSpan.originXByte, sourceSpan.originY,
                                                  (uint32_t)rowBytes, (uint32_t)rows);
                    nx_tile4_copy_linear_to_tiled(dst, (uint32_t)destinationSpan.pitch,
                                                  tmp, (uint32_t)rowBytes,
                                                  destinationSpan.originXByte, destinationSpan.originY,
                                                  (uint32_t)rowBytes, (uint32_t)rows);
                    free(tmp);
                } else {
                    for (NSUInteger r = 0; r < rows; r++) {
                        uint8_t rowBuf[4096];
                        for (NSUInteger x = 0; x < rowBytes; x += sizeof(rowBuf)) {
                            const uint32_t n = (uint32_t)std::min<NSUInteger>(rowBytes - x, sizeof(rowBuf));
                            nx_tile4_copy_tiled_to_linear(rowBuf, n, src, (uint32_t)sourceSpan.pitch,
                                                          sourceSpan.originXByte + (uint32_t)x,
                                                          sourceSpan.originY + (uint32_t)r, n, 1);
                            nx_tile4_copy_linear_to_tiled(dst, (uint32_t)destinationSpan.pitch, rowBuf, n,
                                                          destinationSpan.originXByte + (uint32_t)x,
                                                          destinationSpan.originY + (uint32_t)r, n, 1);
                        }
                    }
                }
            }
            return;
        }
        const bool sameTexture = sourceSpan.texture &&
            (sourceSpan.texture == destinationSpan.texture ||
             (destinationSpan.texture && sourceSpan.texture->_surface && destinationSpan.texture->_surface &&
              IOSurfaceGetID(sourceSpan.texture->_surface) == IOSurfaceGetID(destinationSpan.texture->_surface)));
        for (NSUInteger i = 0; i < rows; i++) {
            const NSUInteger row = sameTexture && destinationSpan.offset > sourceSpan.offset ? rows - 1 - i : i;
            memmove(dst + row * destinationSpan.pitch, src + row * sourceSpan.pitch, rowBytes);
        }
    }];
}

- (void)fillBuffer:(id<MTLBuffer>)resource range:(NSRange)range value:(uint8_t)value
{
    NXBlitSpan span{};
    if (!nx_blit_buffer(_device, resource, range.location, range.length, range.length, 1, &span)) {
        _error = nx_make_error(@"NativeXe: invalid blit fill buffer or range");
        return;
    }
    [self nx_trackResource:resource];
    if ([resource isKindOfClass:[NXBuffer class]])
        [self nx_trackWriteBuffer:(NXBuffer *)resource];
    [self nx_recordOperation:^{
        [self nx_drainBeforeCpuAccess:resource other:nil];
        memset(span.address(), value, range.length);
    }];
}

- (void)copyFromBuffer:(id<MTLBuffer>)source sourceOffset:(NSUInteger)sourceOffset
             toBuffer:(id<MTLBuffer>)destination destinationOffset:(NSUInteger)destinationOffset
                 size:(NSUInteger)size
{
    NXBlitSpan src{}, dst{};
    if (!nx_blit_buffer(_device, source, sourceOffset, size, size, 1, &src) ||
        !nx_blit_buffer(_device, destination, destinationOffset, size, size, 1, &dst)) {
        _error = nx_make_error(@"NativeXe: invalid blit buffer copy range");
        return;
    }
    [self nx_recordCopyFrom:src to:dst rowBytes:size rows:1];
}

- (void)copyFromTexture:(id<MTLTexture>)source sourceSlice:(NSUInteger)sourceSlice
            sourceLevel:(NSUInteger)sourceLevel sourceOrigin:(MTLOrigin)sourceOrigin
             sourceSize:(MTLSize)size toTexture:(id<MTLTexture>)destination
       destinationSlice:(NSUInteger)destinationSlice destinationLevel:(NSUInteger)destinationLevel
      destinationOrigin:(MTLOrigin)destinationOrigin
{
    if (!size.width || !size.height)
        return;
    if ([source isKindOfClass:[NXTexture class]] && [destination isKindOfClass:[NXTexture class]] &&
        source.device == _device && destination.device == _device) {
        NXTexture *srcTex = (NXTexture *)source;
        NXTexture *dstTex = (NXTexture *)destination;
        const bool isDepthOrMsaa =
            (nx_mtl_format_bpp(source.pixelFormat) == 0) ||
            srcTex->_sampleCount > 1 || dstTex->_sampleCount > 1;
        if (isDepthOrMsaa &&
            srcTex->_pixelFormat == dstTex->_pixelFormat &&
            srcTex->_sampleCount == dstTex->_sampleCount &&
            srcTex->_width == dstTex->_width && srcTex->_height == dstTex->_height &&
            sourceSlice == 0 && destinationSlice == 0 &&
            sourceLevel == 0 && destinationLevel == 0 &&
            sourceOrigin.x == 0 && sourceOrigin.y == 0 && sourceOrigin.z == 0 &&
            destinationOrigin.x == 0 && destinationOrigin.y == 0 && destinationOrigin.z == 0 &&
            size.width == srcTex->_width && size.height == srcTex->_height && size.depth == 1) {
            [self nx_trackResource:srcTex];
            [self nx_trackResource:dstTex];
            [self nx_recordWrittenTexture:dstTex];
            [self nx_recordOperation:^{
                [self nx_drainBeforeCpuAccess:srcTex other:dstTex];
                if (srcTex->_bo && dstTex->_bo) {
                    void *s = srcTex->_cpu ? srcTex->_cpu : nx_bo_map(srcTex->_bo);
                    void *d = dstTex->_cpu ? dstTex->_cpu : nx_bo_map(dstTex->_bo);
                    const size_t n = std::min(nx_bo_size(srcTex->_bo), nx_bo_size(dstTex->_bo));
                    if (s && d && n)
                        memcpy(d, s, n);
                }
                if (srcTex->_stencil_bo && dstTex->_stencil_bo) {
                    void *s = nx_bo_map(srcTex->_stencil_bo);
                    void *d = nx_bo_map(dstTex->_stencil_bo);
                    const size_t n = std::min(nx_bo_size(srcTex->_stencil_bo), nx_bo_size(dstTex->_stencil_bo));
                    if (s && d && n)
                        memcpy(d, s, n);
                }
            }];
            return;
        }
    }
    NXBlitSpan src{}, dst{};
    const NSUInteger srcBpp = nx_mtl_format_bpp(source.pixelFormat);
    const NSUInteger dstBpp = nx_mtl_format_bpp(destination.pixelFormat);
    const bool srcOk = srcBpp && nx_blit_texture(_device, source, sourceSlice, sourceLevel, sourceOrigin, size, &src);
    const bool dstOk = dstBpp && nx_blit_texture(_device, destination, destinationSlice, destinationLevel, destinationOrigin, size, &dst);
    if (!srcOk || !dstOk || srcBpp != dstBpp) {
        NXTexture *st = [source isKindOfClass:[NXTexture class]] ? (NXTexture *)source : nil;
        NXTexture *dt = [destination isKindOfClass:[NXTexture class]] ? (NXTexture *)destination : nil;
        nx_oslog_msg("blit tex copy rejected: src=(fmt=%lu %lux%lu smp=%lu lv=%lu sl=%lu tiled=%d cpu=%d ok=%d) "
                     "dst=(fmt=%lu %lux%lu smp=%lu lv=%lu sl=%lu tiled=%d cpu=%d ok=%d) "
                     "so=(%lu,%lu,%lu) do=(%lu,%lu,%lu) sz=(%lu,%lu,%lu)",
                     (unsigned long)source.pixelFormat, (unsigned long)source.width, (unsigned long)source.height,
                     (unsigned long)(st ? st->_sampleCount : 0), (unsigned long)sourceLevel, (unsigned long)sourceSlice,
                     st ? (int)st->_tiled : -1, st ? (st->_cpu != nullptr) : -1, (int)srcOk,
                     (unsigned long)destination.pixelFormat, (unsigned long)destination.width, (unsigned long)destination.height,
                     (unsigned long)(dt ? dt->_sampleCount : 0), (unsigned long)destinationLevel, (unsigned long)destinationSlice,
                     dt ? (int)dt->_tiled : -1, dt ? (dt->_cpu != nullptr) : -1, (int)dstOk,
                     (unsigned long)sourceOrigin.x, (unsigned long)sourceOrigin.y, (unsigned long)sourceOrigin.z,
                     (unsigned long)destinationOrigin.x, (unsigned long)destinationOrigin.y, (unsigned long)destinationOrigin.z,
                     (unsigned long)size.width, (unsigned long)size.height, (unsigned long)size.depth);
        _error = nx_make_error([NSString stringWithFormat:
            @"NativeXe: invalid blit texture copy region or format (sfmt=%lu dfmt=%lu s=%lux%lu d=%lux%lu sz=%lux%lu sok=%d dok=%d)",
            (unsigned long)source.pixelFormat, (unsigned long)destination.pixelFormat,
            (unsigned long)source.width, (unsigned long)source.height,
            (unsigned long)destination.width, (unsigned long)destination.height,
            (unsigned long)size.width, (unsigned long)size.height, (int)srcOk, (int)dstOk]);
        return;
    }
    [self nx_recordCopyFrom:src to:dst rowBytes:size.width * srcBpp rows:size.height];
}

- (void)copyFromTexture:(id<MTLTexture>)source sourceSlice:(NSUInteger)sourceSlice
            sourceLevel:(NSUInteger)sourceLevel toTexture:(id<MTLTexture>)destination
       destinationSlice:(NSUInteger)destinationSlice destinationLevel:(NSUInteger)destinationLevel
             sliceCount:(NSUInteger)sliceCount levelCount:(NSUInteger)levelCount
{
    const NSUInteger srcBpp = nx_mtl_format_bpp(source.pixelFormat);
    const NSUInteger dstBpp = nx_mtl_format_bpp(destination.pixelFormat);
    const bool fmtOk = (source.pixelFormat == destination.pixelFormat) || (srcBpp && srcBpp == dstBpp);
    if (!sliceCount || !levelCount || !fmtOk) {
        _error = nx_make_error(@"NativeXe: invalid blit whole-texture copy count or format");
        return;
    }
    for (NSUInteger level = 0; level < levelCount; level++) {
        const NSUInteger srcLevel = sourceLevel + level;
        const NSUInteger dstLevel = destinationLevel + level;
        if (srcLevel >= source.mipmapLevelCount || dstLevel >= destination.mipmapLevelCount) {
            _error = nx_make_error(@"NativeXe: blit whole-texture copy level out of range");
            return;
        }
        const NSUInteger sw = source.width >> srcLevel ? source.width >> srcLevel : 1;
        const NSUInteger sh = source.height >> srcLevel ? source.height >> srcLevel : 1;
        const NSUInteger dw = destination.width >> dstLevel ? destination.width >> dstLevel : 1;
        const NSUInteger dh = destination.height >> dstLevel ? destination.height >> dstLevel : 1;
        if (sw != dw || sh != dh) {
            _error = nx_make_error(@"NativeXe: blit whole-texture copy size mismatch");
            return;
        }
        for (NSUInteger slice = 0; slice < sliceCount; slice++) {
            [self copyFromTexture:source sourceSlice:sourceSlice + slice sourceLevel:srcLevel
                     sourceOrigin:MTLOriginMake(0, 0, 0)
                       sourceSize:MTLSizeMake(sw, sh, 1) toTexture:destination
                 destinationSlice:destinationSlice + slice destinationLevel:dstLevel
                destinationOrigin:MTLOriginMake(0, 0, 0)];
            if (_error)
                return;
        }
    }
}

- (void)copyFromTexture:(id<MTLTexture>)source toTexture:(id<MTLTexture>)destination
{
    [self copyFromTexture:source sourceSlice:0 sourceLevel:0 toTexture:destination
         destinationSlice:0 destinationLevel:0 sliceCount:1 levelCount:1];
}

- (void)copyFromBuffer:(id<MTLBuffer>)source sourceOffset:(NSUInteger)offset
     sourceBytesPerRow:(NSUInteger)pitch sourceBytesPerImage:(NSUInteger)imagePitch sourceSize:(MTLSize)size
             toTexture:(id<MTLTexture>)destination destinationSlice:(NSUInteger)slice
      destinationLevel:(NSUInteger)level destinationOrigin:(MTLOrigin)origin options:(MTLBlitOption)options
{
    (void)imagePitch; /* The 2D subset transfers one image. */
    if (!size.width || !size.height)
        return;
    NXBlitSpan src{}, dst{};
    const NSUInteger bpp = nx_mtl_format_bpp(destination.pixelFormat);
    if (options != MTLBlitOptionNone || !bpp ||
        !nx_blit_texture(_device, destination, slice, level, origin, size, &dst) ||
        !nx_blit_buffer(_device, source, offset, pitch, size.width * bpp, size.height, &src)) {
        static uint32_t s_blit_fail_log = 0;
        if (__atomic_fetch_add(&s_blit_fail_log, 1, __ATOMIC_RELAXED) < 12) {
            nx_oslog_msg("blit-b2t-fail: opt=%lu bpp=%lu bufLen=%lu off=%lu pitch=%lu sz=%lux%lux%lu dstType=%lu fmt=%lu dst=%lux%lu mips=%lu sl=%lu lv=%lu org=%lu,%lu,%lu",
                         (unsigned long)options, (unsigned long)bpp,
                         (unsigned long)source.length, (unsigned long)offset, (unsigned long)pitch,
                         (unsigned long)size.width, (unsigned long)size.height, (unsigned long)size.depth,
                         (unsigned long)destination.textureType, (unsigned long)destination.pixelFormat,
                         (unsigned long)destination.width, (unsigned long)destination.height,
                         (unsigned long)destination.mipmapLevelCount,
                         (unsigned long)slice, (unsigned long)level,
                         (unsigned long)origin.x, (unsigned long)origin.y, (unsigned long)origin.z);
        }
        _error = nx_make_error(@"NativeXe: invalid blit buffer-to-texture copy");
        return;
    }
    [self nx_recordCopyFrom:src to:dst rowBytes:size.width * bpp rows:size.height];
}

- (void)copyFromBuffer:(id<MTLBuffer>)source sourceOffset:(NSUInteger)offset
     sourceBytesPerRow:(NSUInteger)pitch sourceBytesPerImage:(NSUInteger)imagePitch sourceSize:(MTLSize)size
             toTexture:(id<MTLTexture>)destination destinationSlice:(NSUInteger)slice
      destinationLevel:(NSUInteger)level destinationOrigin:(MTLOrigin)origin
{
    [self copyFromBuffer:source sourceOffset:offset sourceBytesPerRow:pitch sourceBytesPerImage:imagePitch
              sourceSize:size toTexture:destination destinationSlice:slice destinationLevel:level
       destinationOrigin:origin options:MTLBlitOptionNone];
}

- (void)copyFromTexture:(id<MTLTexture>)source sourceSlice:(NSUInteger)slice sourceLevel:(NSUInteger)level
           sourceOrigin:(MTLOrigin)origin sourceSize:(MTLSize)size toBuffer:(id<MTLBuffer>)destination
      destinationOffset:(NSUInteger)offset destinationBytesPerRow:(NSUInteger)pitch
destinationBytesPerImage:(NSUInteger)imagePitch options:(MTLBlitOption)options
{
    (void)imagePitch;
    if (!size.width || !size.height)
        return;
    NXBlitSpan src{}, dst{};
    const NSUInteger bpp = nx_mtl_format_bpp(source.pixelFormat);
    if (options != MTLBlitOptionNone || !bpp ||
        !nx_blit_texture(_device, source, slice, level, origin, size, &src) ||
        !nx_blit_buffer(_device, destination, offset, pitch, size.width * bpp, size.height, &dst)) {
        _error = nx_make_error(@"NativeXe: invalid blit texture-to-buffer copy");
        return;
    }
    [self nx_recordCopyFrom:src to:dst rowBytes:size.width * bpp rows:size.height];
}

- (void)copyFromTexture:(id<MTLTexture>)source sourceSlice:(NSUInteger)slice sourceLevel:(NSUInteger)level
           sourceOrigin:(MTLOrigin)origin sourceSize:(MTLSize)size toBuffer:(id<MTLBuffer>)destination
      destinationOffset:(NSUInteger)offset destinationBytesPerRow:(NSUInteger)pitch
destinationBytesPerImage:(NSUInteger)imagePitch
{
    [self copyFromTexture:source sourceSlice:slice sourceLevel:level sourceOrigin:origin sourceSize:size
                 toBuffer:destination destinationOffset:offset destinationBytesPerRow:pitch
 destinationBytesPerImage:imagePitch options:MTLBlitOptionNone];
}

static inline float nx_srgb_to_linear_u8(uint8_t v)
{
    const float c = (float)v * (1.0f / 255.0f);
    return c <= 0.04045f ? c * (1.0f / 12.92f) : powf((c + 0.055f) * (1.0f / 1.055f), 2.4f);
}

static inline uint8_t nx_linear_to_srgb_u8(float c)
{
    if (!(c > 0.0f))
        return 0;
    if (c >= 1.0f)
        return 255;
    const float s = c <= 0.0031308f ? c * 12.92f : 1.055f * powf(c, 1.0f / 2.4f) - 0.055f;
    const int iv = (int)(s * 255.0f + 0.5f);
    return (uint8_t)(iv < 0 ? 0 : (iv > 255 ? 255 : iv));
}

static bool nx_mipmap_format_supported(MTLPixelFormat fmt)
{
    switch (fmt) {
    case MTLPixelFormatR8Unorm:
    case MTLPixelFormatA8Unorm:
    case MTLPixelFormatRG8Unorm:
    case MTLPixelFormatRGBA8Unorm:
    case MTLPixelFormatBGRA8Unorm:
    case MTLPixelFormatRGBA8Unorm_sRGB:
    case MTLPixelFormatBGRA8Unorm_sRGB:
    case MTLPixelFormatR16Unorm:
    case MTLPixelFormatRG16Unorm:
    case MTLPixelFormatRGBA16Unorm:
    case MTLPixelFormatR16Float:
    case MTLPixelFormatRG16Float:
    case MTLPixelFormatRGBA16Float:
    case MTLPixelFormatR32Float:
    case MTLPixelFormatRG32Float:
    case MTLPixelFormatRGBA32Float:
    case MTLPixelFormatRGB10A2Unorm:
    case MTLPixelFormatBGR10A2Unorm:
        return true;
    default:
        return false;
    }
}

static void nx_mipmap_box_filter_pixel(MTLPixelFormat fmt,
                                       const uint8_t *a, const uint8_t *b,
                                       const uint8_t *c, const uint8_t *d,
                                       uint8_t *out)
{
    switch (fmt) {
    case MTLPixelFormatR8Unorm:
    case MTLPixelFormatA8Unorm:
        out[0] = (uint8_t)((a[0] + b[0] + c[0] + d[0] + 2) >> 2);
        return;
    case MTLPixelFormatRG8Unorm:
        for (unsigned ch = 0; ch < 2; ch++)
            out[ch] = (uint8_t)((a[ch] + b[ch] + c[ch] + d[ch] + 2) >> 2);
        return;
    case MTLPixelFormatRGBA8Unorm:
    case MTLPixelFormatBGRA8Unorm:
        for (unsigned ch = 0; ch < 4; ch++)
            out[ch] = (uint8_t)((a[ch] + b[ch] + c[ch] + d[ch] + 2) >> 2);
        return;
    case MTLPixelFormatRGBA8Unorm_sRGB:
    case MTLPixelFormatBGRA8Unorm_sRGB:
        for (unsigned ch = 0; ch < 3; ch++) {
            const float avg = 0.25f * (nx_srgb_to_linear_u8(a[ch]) + nx_srgb_to_linear_u8(b[ch]) +
                                       nx_srgb_to_linear_u8(c[ch]) + nx_srgb_to_linear_u8(d[ch]));
            out[ch] = nx_linear_to_srgb_u8(avg);
        }
        out[3] = (uint8_t)((a[3] + b[3] + c[3] + d[3] + 2) >> 2);
        return;
    case MTLPixelFormatR16Unorm:
    case MTLPixelFormatRG16Unorm:
    case MTLPixelFormatRGBA16Unorm: {
        const unsigned chs = fmt == MTLPixelFormatR16Unorm ? 1u
                           : (fmt == MTLPixelFormatRG16Unorm ? 2u : 4u);
        const uint16_t *pa = (const uint16_t *)a, *pb = (const uint16_t *)b;
        const uint16_t *pc = (const uint16_t *)c, *pd = (const uint16_t *)d;
        uint16_t *po = (uint16_t *)out;
        for (unsigned ch = 0; ch < chs; ch++)
            po[ch] = (uint16_t)(((uint32_t)pa[ch] + pb[ch] + pc[ch] + pd[ch] + 2u) >> 2);
        return;
    }
    case MTLPixelFormatR16Float:
    case MTLPixelFormatRG16Float:
    case MTLPixelFormatRGBA16Float: {
        const unsigned chs = fmt == MTLPixelFormatR16Float ? 1u
                           : (fmt == MTLPixelFormatRG16Float ? 2u : 4u);
        const __fp16 *pa = (const __fp16 *)a, *pb = (const __fp16 *)b;
        const __fp16 *pc = (const __fp16 *)c, *pd = (const __fp16 *)d;
        __fp16 *po = (__fp16 *)out;
        for (unsigned ch = 0; ch < chs; ch++)
            po[ch] = (__fp16)(0.25f * ((float)pa[ch] + (float)pb[ch] + (float)pc[ch] + (float)pd[ch]));
        return;
    }
    case MTLPixelFormatR32Float:
    case MTLPixelFormatRG32Float:
    case MTLPixelFormatRGBA32Float: {
        const unsigned chs = fmt == MTLPixelFormatR32Float ? 1u
                           : (fmt == MTLPixelFormatRG32Float ? 2u : 4u);
        const float *pa = (const float *)a, *pb = (const float *)b;
        const float *pc = (const float *)c, *pd = (const float *)d;
        float *po = (float *)out;
        for (unsigned ch = 0; ch < chs; ch++)
            po[ch] = 0.25f * (pa[ch] + pb[ch] + pc[ch] + pd[ch]);
        return;
    }
    case MTLPixelFormatRGB10A2Unorm:
    case MTLPixelFormatBGR10A2Unorm: {
        uint32_t va, vb, vc, vd;
        memcpy(&va, a, 4); memcpy(&vb, b, 4); memcpy(&vc, c, 4); memcpy(&vd, d, 4);
        const uint32_t c0 = (((va & 0x3ffu) + (vb & 0x3ffu) + (vc & 0x3ffu) + (vd & 0x3ffu) + 2u) >> 2) & 0x3ffu;
        const uint32_t c1 = ((((va >> 10) & 0x3ffu) + ((vb >> 10) & 0x3ffu) + ((vc >> 10) & 0x3ffu) + ((vd >> 10) & 0x3ffu) + 2u) >> 2) & 0x3ffu;
        const uint32_t c2 = ((((va >> 20) & 0x3ffu) + ((vb >> 20) & 0x3ffu) + ((vc >> 20) & 0x3ffu) + ((vd >> 20) & 0x3ffu) + 2u) >> 2) & 0x3ffu;
        const uint32_t c3 = ((((va >> 30) & 0x3u) + ((vb >> 30) & 0x3u) + ((vc >> 30) & 0x3u) + ((vd >> 30) & 0x3u) + 2u) >> 2) & 0x3u;
        const uint32_t vo = c0 | (c1 << 10) | (c2 << 20) | (c3 << 30);
        memcpy(out, &vo, 4);
        return;
    }
    default:
        return;
    }
}

- (void)generateMipmapsForTexture:(id<MTLTexture>)texture
{
    if (![texture isKindOfClass:[NXTexture class]] || texture.device != _device) {
        _error = nx_make_error(@"NativeXe: invalid blit generateMipmaps texture");
        return;
    }
    NXTexture *t = (NXTexture *)texture;
    if (t->_mipmapLevels <= 1 || ![t nx_ensureCpuMap] || !nx_mipmap_format_supported(t->_pixelFormat)) {
        nx_oslog_msg("generateMipmaps unsupported: fmt=%lu levels=%lu cpu=%d",
                     (unsigned long)t->_pixelFormat, (unsigned long)t->_mipmapLevels,
                     t->_cpu != NULL);
        _error = nx_make_error(@"NativeXe: generateMipmaps requires a mipmapped filterable color texture");
        return;
    }
    [self nx_recordWrittenTexture:t];
    [self nx_trackResource:t];
    [self nx_recordOperation:^{
        [self nx_drainBeforeCpuAccess:t other:nil];
        const MTLPixelFormat fmt = t->_pixelFormat;
        const uint32_t bpp = t->_bpp ? t->_bpp : 4u;
        const NSUInteger slices = t->_arrayLength ? t->_arrayLength : 1u;
        for (NSUInteger slice = 0; slice < slices; slice++) {
            for (NSUInteger level = 1; level < t->_mipmapLevels; level++) {
                const nx_cmd_texture_level &src = t->_levels[level - 1];
                const nx_cmd_texture_level &dst = t->_levels[level];
                const NSUInteger srcSliceOff = slice * (NSUInteger)src.height * src.pitch;
                const NSUInteger dstSliceOff = slice * (NSUInteger)dst.height * dst.pitch;
                const uint8_t *sp = (const uint8_t *)t->_cpu + src.offset + srcSliceOff;
                uint8_t *dp = (uint8_t *)t->_cpu + dst.offset + dstSliceOff;
                for (uint32_t y = 0; y < dst.height; y++) {
                    const uint32_t y0 = y * 2 < src.height ? y * 2 : src.height - 1;
                    const uint32_t y1 = y * 2 + 1 < src.height ? y * 2 + 1 : src.height - 1;
                    for (uint32_t x = 0; x < dst.width; x++) {
                        const uint32_t x0 = x * 2 < src.width ? x * 2 : src.width - 1;
                        const uint32_t x1 = x * 2 + 1 < src.width ? x * 2 + 1 : src.width - 1;
                        const uint8_t *a = sp + (NSUInteger)y0 * src.pitch + (NSUInteger)x0 * bpp;
                        const uint8_t *b = sp + (NSUInteger)y0 * src.pitch + (NSUInteger)x1 * bpp;
                        const uint8_t *c = sp + (NSUInteger)y1 * src.pitch + (NSUInteger)x0 * bpp;
                        const uint8_t *d = sp + (NSUInteger)y1 * src.pitch + (NSUInteger)x1 * bpp;
                        uint8_t *out = dp + (NSUInteger)y * dst.pitch + (NSUInteger)x * bpp;
                        nx_mipmap_box_filter_pixel(fmt, a, b, c, d, out);
                    }
                }
            }
        }
    }];
}

- (void)synchronizeResource:(id<MTLResource>)resource
{
    if (resource.device != _device)
        _error = nx_make_error(@"NativeXe: cannot synchronize a resource from another device");
    /* Earlier GPU submissions have already completed and flushed their writes. */
}

- (void)synchronizeTexture:(id<MTLTexture>)texture slice:(NSUInteger)slice level:(NSUInteger)level
{
    if (level || (texture && slice >= (texture.arrayLength ? texture.arrayLength : 1)))
        _error = nx_make_error(@"NativeXe: invalid blit synchronization slice or level");
    else
        [self synchronizeResource:texture];
}

- (int)nx_executeWithError:(NSError **)err
{
    if (_error || !_ended) {
        if (err)
            *err = _error ?: nx_make_error(@"NativeXe: blit encoder was not ended");
        return -EINVAL;
    }
    for (NXBlitOperation operation in _operations)
        operation();
    __sync_synchronize();
    return 0;
}

@end
