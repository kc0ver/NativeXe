// SPDX-License-Identifier: BSD-2-Clause
// NativeXe M4 Track 2 — Unified IOSurface/flink zero-copy, NoCopy GEM_USERPTR,
// multi-draw indexed batch without per-draw VF stall, and async pipeline compile test.

#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>
#import <IOSurface/IOSurface.h>
#import <Metal/Metal.h>

#include <dlfcn.h>
#include <objc/message.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

static int g_fails = 0;

static void check(bool cond, const char *name)
{
    if (!cond) {
        fprintf(stderr, "FAIL: %s\n", name);
        g_fails++;
    }
}

static id<MTLDevice> create_test_device(void)
{
    const char *plugin = getenv("NX_TEST_PLUGIN");
    if (plugin && *plugin) {
        void *h = dlopen(plugin, RTLD_NOW | RTLD_LOCAL);
        if (!h) {
            fprintf(stderr, "dlopen(%s) failed: %s\n", plugin, dlerror());
            return nil;
        }
        Class cls = NSClassFromString(@"NXDevice");
        if (!cls) {
            fprintf(stderr, "NXDevice class not found\n");
            return nil;
        }
        io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault,
                                                       IOServiceMatching("NMXAccel"));
        if (!svc) {
            fprintf(stderr, "NMXAccel service not found\n");
            return nil;
        }
        id<MTLDevice> dev = ((id (*)(id, SEL, unsigned int))objc_msgSend)(
            [cls alloc], sel_registerName("initWithAcceleratorPort:"), svc);
        IOObjectRelease(svc);
        return dev;
    }
    return MTLCreateSystemDefaultDevice();
}

static IOSurfaceRef create_bgra_surface(uint32_t w, uint32_t h)
{
    uint32_t bpr = (w * 4u + 63u) & ~63u;
    NSDictionary *props = @{
        (id)kIOSurfaceWidth: @(w),
        (id)kIOSurfaceHeight: @(h),
        (id)kIOSurfaceBytesPerElement: @4,
        (id)kIOSurfaceBytesPerRow: @(bpr),
        (id)kIOSurfaceAllocSize: @(bpr * h),
        (id)kIOSurfacePixelFormat: @((uint32_t)'BGRA'),
    };
    return IOSurfaceCreate((__bridge CFDictionaryRef)props);
}

static const char *kShaders = R"(
#include <metal_stdlib>
using namespace metal;

struct VIn {
    float2 pos [[attribute(0)]];
    float4 col [[attribute(1)]];
};
struct VOut {
    float4 pos [[position]];
    float4 col;
};
vertex VOut vs_idx(VIn in [[stage_in]]) {
    VOut o;
    o.pos = float4(in.pos, 0.0, 1.0);
    o.col = in.col;
    return o;
}
fragment float4 fs_col(VOut in [[stage_in]]) {
    return in.col;
}

struct TexVOut {
    float4 pos [[position]];
    float2 uv;
};
vertex TexVOut vs_fsq(uint vid [[vertex_id]]) {
    float2 p[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
    float2 u[3] = { float2(0.0, 1.0), float2(2.0, 1.0), float2(0.0, -1.0) };
    TexVOut o;
    o.pos = float4(p[vid], 0.0, 1.0);
    o.uv = u[vid];
    return o;
}
fragment float4 fs_sample(TexVOut in [[stage_in]], texture2d<float> t [[texture(0)]]) {
    constexpr sampler s(filter::nearest, address::clamp_to_edge);
    return t.sample(s, in.uv);
}
)";

struct Vtx { float x, y, r, g, b, a; };

int main(void)
{
    @autoreleasepool {
        id<MTLDevice> devA = create_test_device();
        id<MTLDevice> devB = create_test_device();
        check(devA != nil && devB != nil, "create two NXDevice instances");
        if (!devA || !devB)
            return 1;

        NSError *err = nil;
        id<MTLLibrary> libA = [devA newLibraryWithSource:@(kShaders) options:nil error:&err];
        id<MTLLibrary> libB = [devB newLibraryWithSource:@(kShaders) options:nil error:&err];
        check(libA != nil && libB != nil, "compile test shader library");
        if (!libA || !libB) {
            fprintf(stderr, "lib err: %s\n", err.localizedDescription.UTF8String ?: "?");
            return 1;
        }

        /* 1) Module D: async newRenderPipelineStateWithDescriptor:completionHandler: */
        MTLRenderPipelineDescriptor *sampDesc = [MTLRenderPipelineDescriptor new];
        sampDesc.vertexFunction = [libB newFunctionWithName:@"vs_fsq"];
        sampDesc.fragmentFunction = [libB newFunctionWithName:@"fs_sample"];
        sampDesc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;

        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        __block id<MTLRenderPipelineState> sampPSB = nil;
        __block NSError *asyncErr = nil;
        [devB newRenderPipelineStateWithDescriptor:sampDesc
                                 completionHandler:^(id<MTLRenderPipelineState> ps, NSError *e) {
            sampPSB = ps;
            asyncErr = e;
            dispatch_semaphore_signal(sem);
        }];
        /* Mutate descriptor immediately to verify copy safety on caller thread. */
        sampDesc.colorAttachments[0].pixelFormat = MTLPixelFormatInvalid;
        long w = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 10LL * NSEC_PER_SEC));
        check(w == 0 && sampPSB != nil && asyncErr == nil,
              "Module D: async newRenderPipelineStateWithDescriptor:completionHandler:");

        /* 2) Module A: unified rtSurfCache + NXVramTag(NXV2) + flink zero-copy across devices */
        IOSurfaceRef surf = create_bgra_surface(64, 64);
        check(surf != NULL, "create 64x64 IOSurface");
        MTLTextureDescriptor *rtDesc =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                               width:64 height:64 mipmapped:NO];
        rtDesc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        rtDesc.storageMode = MTLStorageModeShared;

        id<MTLCommandQueue> qA = [devA newCommandQueue];
        id<MTLCommandQueue> qB = [devB newCommandQueue];
        {
            id<MTLTexture> rtTex = [devA newTextureWithDescriptor:rtDesc iosurface:surf plane:0];
            check(rtTex != nil, "devA create RT IOSurface texture");
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor new];
            rp.colorAttachments[0].texture = rtTex;
            rp.colorAttachments[0].loadAction = MTLLoadActionClear;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            rp.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 1.0, 0.0, 1.0); /* green */
            id<MTLCommandBuffer> cb = [qA commandBuffer];
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
            [enc endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            check(cb.status == MTLCommandBufferStatusCompleted, "devA clear green completed");
        }
        /* Verify NXVramTag NXV2 was published and persists even after rtTex is released (cached in rtSurfCache). */
        CFTypeRef rawTag = IOSurfaceCopyValue(surf, CFSTR("NXVramTag"));
        check(rawTag != NULL && CFGetTypeID(rawTag) == CFDataGetTypeID() &&
              CFDataGetLength((CFDataRef)rawTag) == 40,
              "Module A: NXVramTag NXV2 (40B) published on IOSurface");
        uint32_t tagWords[10] = {};
        if (rawTag && CFGetTypeID(rawTag) == CFDataGetTypeID() &&
            CFDataGetLength((CFDataRef)rawTag) == 40) {
            CFDataGetBytes((CFDataRef)rawTag, CFRangeMake(0, 40), (UInt8 *)tagWords);
        }
        if (rawTag)
            CFRelease(rawTag);
        check(tagWords[0] == 0x4e585632u && tagWords[1] != 0 && tagWords[2] == IOSurfaceGetID(surf),
              "Module A: NXVramTag magic=NXV2, flink!=0, surface_id matches");

        /* Simulate CAMetalLayer seed bump + second GPU draw (blue) into same IOSurface */
        IOSurfaceLock(surf, 0, NULL);
        IOSurfaceUnlock(surf, 0, NULL);
        {
            id<MTLTexture> rtTex2 = [devA newTextureWithDescriptor:rtDesc iosurface:surf plane:0];
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor new];
            rp.colorAttachments[0].texture = rtTex2;
            rp.colorAttachments[0].loadAction = MTLLoadActionClear;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            rp.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 1.0, 1.0); /* blue */
            id<MTLCommandBuffer> cb = [qA commandBuffer];
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
            [enc endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
        }
        /* Consumer devB imports read-only IOSurface (hits flink zero-copy even though seed changed!) */
        MTLTextureDescriptor *roDesc =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                               width:64 height:64 mipmapped:NO];
        roDesc.usage = MTLTextureUsageShaderRead;
        roDesc.storageMode = MTLStorageModeShared;
        id<MTLTexture> roTexB = [devB newTextureWithDescriptor:roDesc iosurface:surf plane:0];
        id<MTLTexture> outTexB = [devB newTextureWithDescriptor:rtDesc];
        check(roTexB != nil && outTexB != nil, "devB import read-only IOSurface via flink");
        {
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor new];
            rp.colorAttachments[0].texture = outTexB;
            rp.colorAttachments[0].loadAction = MTLLoadActionClear;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            rp.colorAttachments[0].clearColor = MTLClearColorMake(1.0, 0.0, 0.0, 1.0);
            id<MTLCommandBuffer> cb = [qB commandBuffer];
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
            [enc setRenderPipelineState:sampPSB];
            [enc setFragmentTexture:roTexB atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            check(cb.status == MTLCommandBufferStatusCompleted, "devB sample flink IOSurface completed");
        }
        uint32_t px[64 * 64] = {};
        [outTexB getBytes:px bytesPerRow:64 * 4 fromRegion:MTLRegionMake2D(0, 0, 64, 64) mipmapLevel:0];
        int badFlink = 0;
        for (int i = 0; i < 64 * 64; i++)
            if (px[i] != 0xff0000ffu) badFlink++;
        check(badFlink == 0, "Module A: flink zero-copy consumer readback 4096/4096 blue pixels");

        /* 3) Module B: newBufferWithBytesNoCopy GEM_USERPTR zero-copy + live host mutation + deallocator */
        const size_t ncSize = 64 * 64 * 4; /* 16 KiB, page-aligned */
        void *hostMem = NULL;
        check(posix_memalign(&hostMem, 4096, ncSize) == 0 && hostMem != NULL, "posix_memalign 16KiB");
        uint32_t *hp = (uint32_t *)hostMem;
        for (int i = 0; i < 64 * 64; i++) hp[i] = 0xffff0000u; /* red in BGRA = 0xffff0000 */
        __block bool deallocCalled = false;
        @autoreleasepool {
            id<MTLBuffer> ncBuf = [devB newBufferWithBytesNoCopy:hostMem
                                                          length:ncSize
                                                         options:MTLResourceStorageModeManaged
                                                     deallocator:^(void *p, NSUInteger l) {
                (void)l;
                free(p);
                deallocCalled = true;
            }];
            check(ncBuf != nil && [ncBuf contents] == hostMem,
                  "Module B: newBufferWithBytesNoCopy returns hostPtr directly");
            /* Mutate host memory WITHOUT calling didModifyRange: — zero-copy GEM_USERPTR sees it directly! */
            for (int i = 0; i < 64 * 64; i++) hp[i] = 0xff00ff00u; /* green in BGRA = 0xff00ff00 */
            id<MTLTexture> ncTex = [ncBuf newTextureWithDescriptor:roDesc offset:0 bytesPerRow:64 * 4];
            check(ncTex != nil, "Module B: texture view over nocopy buffer");
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor new];
            rp.colorAttachments[0].texture = outTexB;
            rp.colorAttachments[0].loadAction = MTLLoadActionClear;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            rp.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);
            id<MTLCommandBuffer> cb = [qB commandBuffer];
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
            [enc setRenderPipelineState:sampPSB];
            [enc setFragmentTexture:ncTex atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            check(cb.status == MTLCommandBufferStatusCompleted, "Module B: nocopy draw completed");
        }
        check(deallocCalled, "Module B: nocopy buffer deallocator called after release");
        memset(px, 0, sizeof(px));
        [outTexB getBytes:px bytesPerRow:64 * 4 fromRegion:MTLRegionMake2D(0, 0, 64, 64) mipmapLevel:0];
        int badNoCopy = 0;
        for (int i = 0; i < 64 * 64; i++)
            if (px[i] != 0xff00ff00u) badNoCopy++;
        check(badNoCopy == 0, "Module B: nocopy zero-copy live-mutated readback 4096/4096 green pixels");

        /* 3b) Module B guard: read-only mmap (PROT_READ, reproduces WindowServer 0x113cf4000 prepare 0x2) */
        void *roMem = mmap(NULL, ncSize, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
        check(roMem != MAP_FAILED, "mmap 16KiB for read-only nocopy test");
        if (roMem != MAP_FAILED) {
            uint32_t *rp = (uint32_t *)roMem;
            for (int i = 0; i < 64 * 64; i++) rp[i] = 0xffff00ffu; /* magenta in BGRA */
            check(mprotect(roMem, ncSize, PROT_READ) == 0, "mprotect PROT_READ");
            id<MTLBuffer> roBuf = [devB newBufferWithBytesNoCopy:roMem
                                                          length:ncSize
                                                         options:MTLResourceStorageModeManaged
                                                     deallocator:nil];
            id<MTLTexture> roNcTex = [roBuf newTextureWithDescriptor:roDesc offset:0 bytesPerRow:64 * 4];
            check(roBuf != nil && roNcTex != nil, "Module B: read-only nocopy buffer & texture created");
            MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor new];
            rpd.colorAttachments[0].texture = outTexB;
            rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
            rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
            rpd.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);
            id<MTLCommandBuffer> cbRo = [qB commandBuffer];
            id<MTLRenderCommandEncoder> encRo = [cbRo renderCommandEncoderWithDescriptor:rpd];
            [encRo setRenderPipelineState:sampPSB];
            [encRo setFragmentTexture:roNcTex atIndex:0];
            [encRo drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [encRo endEncoding];
            [cbRo commit];
            [cbRo waitUntilCompleted];
            check(cbRo.status == MTLCommandBufferStatusCompleted,
                  "Module B: read-only nocopy draw completed (0 EFAULT)");
            memset(px, 0, sizeof(px));
            [outTexB getBytes:px bytesPerRow:64 * 4 fromRegion:MTLRegionMake2D(0, 0, 64, 64) mipmapLevel:0];
            int badRo = 0;
            for (int i = 0; i < 64 * 64; i++)
                if (px[i] != 0xffff00ffu) badRo++;
            check(badRo == 0, "Module B: read-only nocopy readback 4096/4096 magenta pixels");
            roNcTex = nil;
            roBuf = nil;
            munmap(roMem, ncSize);
        }

        /* 4) Module C: 32 consecutive indexed draws in one batch (SKIP_VF_STALL) */
        MTLVertexDescriptor *vd = [MTLVertexDescriptor new];
        vd.attributes[0].format = MTLVertexFormatFloat2;
        vd.attributes[0].offset = 0;
        vd.attributes[0].bufferIndex = 0;
        vd.attributes[1].format = MTLVertexFormatFloat4;
        vd.attributes[1].offset = 8;
        vd.attributes[1].bufferIndex = 0;
        vd.layouts[0].stride = sizeof(Vtx);
        vd.layouts[0].stepFunction = MTLVertexStepFunctionPerVertex;

        MTLRenderPipelineDescriptor *idxDesc = [MTLRenderPipelineDescriptor new];
        idxDesc.vertexFunction = [libA newFunctionWithName:@"vs_idx"];
        idxDesc.fragmentFunction = [libA newFunctionWithName:@"fs_col"];
        idxDesc.vertexDescriptor = vd;
        idxDesc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        id<MTLRenderPipelineState> idxPS = [devA newRenderPipelineStateWithDescriptor:idxDesc error:&err];
        check(idxPS != nil, "Module C: compile indexed draw pipeline");

        id<MTLTexture> gridTex = [devA newTextureWithDescriptor:rtDesc];
        /* 8x4 grid of 8x16 tiles = 32 separate indexed draws with distinct VBs and IBs */
        id<MTLCommandBuffer> cbC = [qA commandBuffer];
        MTLRenderPassDescriptor *rpC = [MTLRenderPassDescriptor new];
        rpC.colorAttachments[0].texture = gridTex;
        rpC.colorAttachments[0].loadAction = MTLLoadActionClear;
        rpC.colorAttachments[0].storeAction = MTLStoreActionStore;
        rpC.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
        id<MTLRenderCommandEncoder> encC = [cbC renderCommandEncoderWithDescriptor:rpC];
        [encC setRenderPipelineState:idxPS];
        for (int tile = 0; tile < 32; tile++) {
            int tx = tile % 8, ty = tile / 4;
            tx = tile % 8; ty = tile / 8;
            float x0 = -1.0f + tx * 0.25f, x1 = x0 + 0.25f;
            float y0 = 1.0f - (ty + 1) * 0.5f, y1 = y0 + 0.5f;
            float r = (float)((tile * 7 + 16) & 0xff) / 255.0f;
            float g = (float)((tile * 13 + 32) & 0xff) / 255.0f;
            float b = (float)((tile * 19 + 48) & 0xff) / 255.0f;
            Vtx v[4] = {
                {x0, y0, r, g, b, 1.0f}, {x1, y0, r, g, b, 1.0f},
                {x1, y1, r, g, b, 1.0f}, {x0, y1, r, g, b, 1.0f},
            };
            uint16_t idx[6] = {0, 1, 2, 0, 2, 3};
            id<MTLBuffer> vb = [devA newBufferWithBytes:v length:sizeof(v) options:MTLResourceStorageModeShared];
            id<MTLBuffer> ib = [devA newBufferWithBytes:idx length:sizeof(idx) options:MTLResourceStorageModeShared];
            [encC setVertexBuffer:vb offset:0 atIndex:0];
            [encC drawIndexedPrimitives:MTLPrimitiveTypeTriangle
                             indexCount:6
                              indexType:MTLIndexTypeUInt16
                            indexBuffer:ib
                      indexBufferOffset:0];
        }
        [encC endEncoding];
        [cbC commit];
        [cbC waitUntilCompleted];
        check(cbC.status == MTLCommandBufferStatusCompleted, "Module C: 32 indexed draws completed");
        memset(px, 0, sizeof(px));
        [gridTex getBytes:px bytesPerRow:64 * 4 fromRegion:MTLRegionMake2D(0, 0, 64, 64) mipmapLevel:0];
        int badTiles = 0;
        for (int tile = 0; tile < 32; tile++) {
            int tx = tile % 8, ty = tile / 8;
            int cx = tx * 8 + 4, cy = ty * 16 + 8;
            uint32_t got = px[cy * 64 + cx];
            uint8_t eb = (uint8_t)((tile * 19 + 48) & 0xff);
            uint8_t eg = (uint8_t)((tile * 13 + 32) & 0xff);
            uint8_t er = (uint8_t)((tile * 7 + 16) & 0xff);
            uint8_t gb = got & 0xff, gg = (got >> 8) & 0xff, gr = (got >> 16) & 0xff;
            if (abs((int)gr - (int)er) > 2 || abs((int)gg - (int)eg) > 2 || abs((int)gb - (int)eb) > 2)
                badTiles++;
        }
        check(badTiles == 0, "Module C: all 32 indexed draw tiles match exact color (0 VF corruption)");

        CFRelease(surf);
        if (g_fails) {
            fprintf(stderr, "m4_unified_mem_test: %d FAILURE(S)\n", g_fails);
            return 1;
        }
        puts("m4_unified_mem_test: PASS");
        return 0;
    }
}
