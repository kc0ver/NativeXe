// SPDX-License-Identifier: BSD-2-Clause
// NativeXe M4 — Async CPU/GPU overwrite race regression test.
// Verifies that replaceRegion:, didModifyRange:, and non-userptr host buffer
// resync drain any in-flight command buffer referencing the same resource.
//
//   NX_TEST_PLUGIN=<NXMTLDriver> m4_cpu_gpu_sync_test

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <IOKit/IOKitLib.h>
#include <dlfcn.h>
#include <objc/message.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static id<MTLDevice> open_device(void)
{
    const char *plugin = getenv("NX_TEST_PLUGIN");
    if (plugin && *plugin) {
        if (!dlopen(plugin, RTLD_NOW | RTLD_LOCAL)) {
            fprintf(stderr, "dlopen: %s\n", dlerror());
            return nil;
        }
        Class cls = NSClassFromString(@"NXDevice");
        io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("NMXAccel"));
        if (!cls || !svc)
            return nil;
        id<MTLDevice> dev = ((id (*)(id, SEL, mach_port_t))objc_msgSend)(
            [cls alloc], NSSelectorFromString(@"initWithAcceleratorPort:"), svc);
        IOObjectRelease(svc);
        return dev;
    }
    return MTLCreateSystemDefaultDevice();
}

static int test_replace_region_overwrite(id<MTLDevice> dev, id<MTLCommandQueue> q)
{
    NSError *err = nil;
    NSString *src =
        @"#include <metal_stdlib>\n"
         "using namespace metal;\n"
         "struct V { float4 pos [[position]]; };\n"
         "vertex V vs(uint vid [[vertex_id]]) {\n"
         "    float2 p = float2((vid == 1) ? 3.0 : -1.0, (vid == 2) ? 3.0 : -1.0);\n"
         "    V o; o.pos = float4(p, 0.0, 1.0); return o;\n"
         "}\n"
         "fragment float4 fs(V in [[stage_in]], texture2d<float> t [[texture(0)]]) {\n"
         "    return t.read(uint2(in.pos.xy) & uint2(511, 511), 0);\n"
         "}\n";
    id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&err];
    if (!lib) { fprintf(stderr, "FAIL: lib: %s\n", err.localizedDescription.UTF8String); return 1; }
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [lib newFunctionWithName:@"vs"];
    d.fragmentFunction = [lib newFunctionWithName:@"fs"];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    id<MTLRenderPipelineState> ps = [dev newRenderPipelineStateWithDescriptor:d error:&err];
    if (!ps) { fprintf(stderr, "FAIL: pso: %s\n", err.localizedDescription.UTF8String); return 1; }

    MTLTextureDescriptor *ad = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                  width:512 height:512 mipmapped:NO];
    ad.storageMode = MTLStorageModeManaged;
    ad.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> atlas = [dev newTextureWithDescriptor:ad];

    NSMutableArray<id<MTLTexture>> *rts = [NSMutableArray new];
    for (int i = 0; i < 8; i++) {
        MTLTextureDescriptor *rd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                      width:512 height:512 mipmapped:NO];
        rd.storageMode = MTLStorageModeShared;
        rd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        [rts addObject:[dev newTextureWithDescriptor:rd]];
    }

    uint32_t *buf = (uint32_t *)malloc(512 * 512 * 4);
    uint32_t *out = (uint32_t *)malloc(512 * 512 * 4);
    for (int i = 0; i < 8; i++) {
        uint32_t c = 0xff000000u | (uint32_t)((i + 1) * 0x111111u);
        for (int p = 0; p < 512 * 512; p++) buf[p] = c;
        [atlas replaceRegion:MTLRegionMake2D(0, 0, 512, 512) mipmapLevel:0 withBytes:buf bytesPerRow:512 * 4];
        id<MTLCommandBuffer> cb = [q commandBuffer];
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = rts[i];
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
        [enc setRenderPipelineState:ps];
        [enc setFragmentTexture:atlas atIndex:0];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [enc endEncoding];
        [cb commit];
    }
    id<MTLCommandBuffer> syncCb = [q commandBuffer];
    [syncCb commit];
    [syncCb waitUntilCompleted];

    int fails = 0;
    for (int i = 0; i < 8; i++) {
        uint32_t exp = 0xff000000u | (uint32_t)((i + 1) * 0x111111u);
        [rts[i] getBytes:out bytesPerRow:512 * 4 fromRegion:MTLRegionMake2D(0, 0, 512, 512) mipmapLevel:0];
        int bad = 0;
        for (int p = 0; p < 512 * 512; p++) if (out[p] != exp) bad++;
        if (bad) {
            fprintf(stderr, "FAIL: replaceRegion rt[%d] bad=%d/262144 got=0x%08x exp=0x%08x\n",
                    i, bad, out[0], exp);
            fails++;
        }
    }
    free(buf);
    free(out);
    if (!fails) printf("replaceRegion async sync: PASS (8/8)\n");
    return fails;
}

static int test_did_modify_overwrite(id<MTLDevice> dev, id<MTLCommandQueue> q)
{
    NSError *err = nil;
    NSString *src =
        @"#include <metal_stdlib>\n"
         "using namespace metal;\n"
         "struct V { float4 pos [[position]]; float4 col; };\n"
         "vertex V vs(uint vid [[vertex_id]], constant float4 *col [[buffer(0)]]) {\n"
         "    float2 p = float2((vid == 1) ? 3.0 : -1.0, (vid == 2) ? 3.0 : -1.0);\n"
         "    V o; o.pos = float4(p, 0.0, 1.0); o.col = col[0]; return o;\n"
         "}\n"
         "fragment float4 fs(V in [[stage_in]]) { return in.col; }\n";
    id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&err];
    if (!lib) { fprintf(stderr, "FAIL: lib2: %s\n", err.localizedDescription.UTF8String); return 1; }
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [lib newFunctionWithName:@"vs"];
    d.fragmentFunction = [lib newFunctionWithName:@"fs"];
    d.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    id<MTLRenderPipelineState> ps = [dev newRenderPipelineStateWithDescriptor:d error:&err];
    if (!ps) { fprintf(stderr, "FAIL: pso2: %s\n", err.localizedDescription.UTF8String); return 1; }

    void *rawHost = NULL;
    if (posix_memalign(&rawHost, 4096, 4096) != 0) return 1;
    void *host = (uint8_t *)rawHost + 16; /* unaligned -> WB staging path exercising didModifyRange: */
    id<MTLBuffer> buf = [dev newBufferWithBytesNoCopy:host length:2048
                                              options:MTLResourceStorageModeManaged deallocator:nil];
    NSMutableArray<id<MTLTexture>> *rts = [NSMutableArray new];
    for (int i = 0; i < 8; i++) {
        MTLTextureDescriptor *rd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                      width:64 height:64 mipmapped:NO];
        rd.storageMode = MTLStorageModeShared;
        rd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        [rts addObject:[dev newTextureWithDescriptor:rd]];
    }
    for (int i = 0; i < 8; i++) {
        float *fp = (float *)host;
        fp[0] = (float)(i + 1) / 8.0f; fp[1] = 0.0f; fp[2] = 0.0f; fp[3] = 1.0f;
        [buf didModifyRange:NSMakeRange(0, 16)];
        id<MTLCommandBuffer> cb = [q commandBuffer];
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = rts[i];
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
        [enc setRenderPipelineState:ps];
        [enc setVertexBuffer:buf offset:0 atIndex:0];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [enc endEncoding];
        [cb commit];
    }
    id<MTLCommandBuffer> s = [q commandBuffer];
    [s commit];
    [s waitUntilCompleted];

    int fails = 0;
    uint32_t out[64 * 64];
    for (int i = 0; i < 8; i++) {
        [rts[i] getBytes:out bytesPerRow:64 * 4 fromRegion:MTLRegionMake2D(0, 0, 64, 64) mipmapLevel:0];
        uint8_t expR = (uint8_t)((float)(i + 1) / 8.0f * 255.0f + 0.5f);
        uint8_t gotR = (uint8_t)(out[0] & 0xff);
        if (abs((int)gotR - (int)expR) > 2) {
            fprintf(stderr, "FAIL: didModifyRange rt[%d] gotR=%u expR=%u\n", i, gotR, expR);
            fails++;
        }
    }
    free(rawHost);
    if (!fails) printf("didModifyRange async sync: PASS (8/8)\n");
    return fails;
}

int main(void)
{
    @autoreleasepool {
        id<MTLDevice> dev = open_device();
        if (!dev) { fprintf(stderr, "no device\n"); return 2; }
        id<MTLCommandQueue> q = [dev newCommandQueue];
        int fails = 0;
        fails += test_replace_region_overwrite(dev, q);
        fails += test_did_modify_overwrite(dev, q);
        if (fails) {
            fprintf(stderr, "m4_cpu_gpu_sync_test: %d FAILURE(S)\n", fails);
            return 1;
        }
        puts("m4_cpu_gpu_sync_test: PASS");
        return 0;
    }
}
