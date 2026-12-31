// SPDX-License-Identifier: BSD-2-Clause
// NativeXe M4 Track 3: Cluster 4 SPIs, 8-RT MRT (color(0)+color(7)), and multi-format generateMipmaps.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <IOKit/IOKitLib.h>
#import <dlfcn.h>
#import <math.h>
#import <objc/message.h>
#import <stdint.h>
#import <stdio.h>
#import <stdlib.h>

static id<MTLDevice> nx_open_test_device(void)
{
    const char *plugin = getenv("NX_TEST_PLUGIN");
    if (plugin && *plugin) {
        if (!dlopen(plugin, RTLD_NOW | RTLD_LOCAL)) {
            fprintf(stderr, "dlopen(%s) failed: %s\n", plugin, dlerror() ?: "?");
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

static int test_cluster4_spis(id<MTLDevice> dev, id<MTLCommandQueue> q)
{
    if ([dev respondsToSelector:sel_registerName("gpuCoreCount")]) {
        NSUInteger cores = ((NSUInteger (*)(id, SEL))objc_msgSend)(dev, sel_registerName("gpuCoreCount"));
        if (cores == 0) {
            fprintf(stderr, "SPI: gpuCoreCount returned 0\n");
            return 1;
        }
    } else {
        fprintf(stderr, "SPI: missing gpuCoreCount\n");
        return 1;
    }

    MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
    hd.size = 64 * 1024;
    hd.storageMode = MTLStorageModeShared;
    id<MTLHeap> heap = [dev newHeapWithDescriptor:hd];
    if (!heap || heap.size < 64 * 1024) {
        fprintf(stderr, "SPI: newHeapWithDescriptor failed\n");
        return 1;
    }
    id<MTLBuffer> hbuf = [heap newBufferWithLength:4096 options:MTLResourceStorageModeShared];
    if (!hbuf || hbuf.heap != heap || heap.usedSize == 0) {
        fprintf(stderr, "SPI: heap newBufferWithLength failed\n");
        return 1;
    }

    BOOL ok = ((BOOL (*)(id, SEL, NSUInteger))objc_msgSend)(q, sel_registerName("setGPUPriority:"), 2);
    NSUInteger prio = ((NSUInteger (*)(id, SEL))objc_msgSend)(q, sel_registerName("getGPUPriority"));
    if (!ok || prio != 2) {
        fprintf(stderr, "SPI: setGPUPriority/getGPUPriority mismatch (ok=%d prio=%lu)\n",
                (int)ok, (unsigned long)prio);
        return 1;
    }
    BOOL bok = ((BOOL (*)(id, SEL, NSUInteger))objc_msgSend)(q, sel_registerName("setBackgroundGPUPriority:"), 1);
    NSUInteger bprio = ((NSUInteger (*)(id, SEL))objc_msgSend)(q, sel_registerName("getBackgroundGPUPriority"));
    if (!bok || bprio != 1) {
        fprintf(stderr, "SPI: setBackgroundGPUPriority mismatch\n");
        return 1;
    }
    dispatch_queue_t dq = dispatch_queue_create("nx.test.spi", DISPATCH_QUEUE_SERIAL);
    ((void (*)(id, SEL, dispatch_queue_t))objc_msgSend)(q, sel_registerName("setSubmissionQueue:"), dq);
    ((void (*)(id, SEL, dispatch_queue_t))objc_msgSend)(q, sel_registerName("setCompletionQueue:"), dq);
    ((void (*)(id, SEL))objc_msgSend)(q, sel_registerName("finish"));

    id<MTLCommandBuffer> cb = [q commandBuffer];
    ((void (*)(id, SEL, NSUInteger))objc_msgSend)(cb, sel_registerName("setProtectionOptions:"), 0x3);
    NSUInteger cbProt = ((NSUInteger (*)(id, SEL))objc_msgSend)(cb, sel_registerName("protectionOptions"));
    if (cbProt != 0x3) {
        fprintf(stderr, "SPI: commandBuffer protectionOptions mismatch (%lu)\n", (unsigned long)cbProt);
        return 1;
    }
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                  width:16 height:16 mipmapped:NO];
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    id<MTLTexture> tex = [dev newTextureWithDescriptor:td];
    ((void (*)(id, SEL, NSUInteger))objc_msgSend)(tex, sel_registerName("setProtectionOptions:"), 0x5);
    NSUInteger tProt = ((NSUInteger (*)(id, SEL))objc_msgSend)(tex, sel_registerName("protectionOptions"));
    NSUInteger tLen = ((NSUInteger (*)(id, SEL))objc_msgSend)(tex, sel_registerName("length"));
    ((void (*)(id, SEL, int))objc_msgSend)(tex, sel_registerName("setResponsibleProcess:"), 1234);
    int tPid = ((int (*)(id, SEL))objc_msgSend)(tex, sel_registerName("responsibleProcess"));
    BOOL wrDone = ((BOOL (*)(id, SEL))objc_msgSend)(tex, sel_registerName("isWriteComplete"));
    ((void (*)(id, SEL))objc_msgSend)(tex, sel_registerName("waitUntilComplete"));
    if (tProt != 0x5 || tLen == 0 || tPid != 1234 || !wrDone) {
        fprintf(stderr, "SPI: texture SPI mismatch (prot=%lu len=%lu pid=%d wr=%d)\n",
                (unsigned long)tProt, (unsigned long)tLen, tPid, (int)wrDone);
        return 1;
    }
    printf("cluster4 SPIs: PASS\n");
    return 0;
}

static int test_mrt8_color7(id<MTLDevice> dev, id<MTLCommandQueue> q)
{
    NSString *src =
        @"#include <metal_stdlib>\n"
         "using namespace metal;\n"
         "struct MRTOut { float4 c0 [[color(0)]]; float4 c7 [[color(7)]]; };\n"
         "vertex float4 vs_main(uint vid [[vertex_id]]) {\n"
         "  float2 p[3] = { float2(-1,-1), float2(3,-1), float2(-1,3) };\n"
         "  return float4(p[vid], 0.0, 1.0);\n"
         "}\n"
         "fragment MRTOut fs_main() {\n"
         "  MRTOut o;\n"
         "  o.c0 = float4(1.0, 0.0, 0.0, 1.0);\n"
         "  o.c7 = float4(0.0, 1.0, 0.0, 1.0);\n"
         "  return o;\n"
         "}\n";
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&err];
    if (!lib) {
        fprintf(stderr, "MRT8: newLibraryWithSource failed: %s\n", err.localizedDescription.UTF8String ?: "?");
        return 1;
    }
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"vs_main"];
    pd.fragmentFunction = [lib newFunctionWithName:@"fs_main"];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    pd.colorAttachments[7].pixelFormat = MTLPixelFormatRGBA8Unorm;
    id<MTLRenderPipelineState> pso = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
    if (!pso) {
        fprintf(stderr, "MRT8: newRenderPipelineStateWithDescriptor failed: %s\n",
                err.localizedDescription.UTF8String ?: "?");
        return 1;
    }

    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                  width:16 height:16 mipmapped:NO];
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> rt0 = [dev newTextureWithDescriptor:td];
    id<MTLTexture> rt7 = [dev newTextureWithDescriptor:td];
    uint32_t zero[16 * 16] = {};
    [rt0 replaceRegion:MTLRegionMake2D(0, 0, 16, 16) mipmapLevel:0 withBytes:zero bytesPerRow:64];
    [rt7 replaceRegion:MTLRegionMake2D(0, 0, 16, 16) mipmapLevel:0 withBytes:zero bytesPerRow:64];

    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = rt0;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
    rp.colorAttachments[7].texture = rt7;
    rp.colorAttachments[7].loadAction = MTLLoadActionLoad;
    rp.colorAttachments[7].storeAction = MTLStoreActionStore;

    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
    [enc setRenderPipelineState:pso];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    if (cb.status != MTLCommandBufferStatusCompleted) {
        fprintf(stderr, "MRT8: render failed: %s\n", cb.error.localizedDescription.UTF8String ?: "?");
        return 1;
    }
    uint8_t p0[4] = {}, p7[4] = {};
    [rt0 getBytes:p0 bytesPerRow:64 fromRegion:MTLRegionMake2D(8, 8, 1, 1) mipmapLevel:0];
    [rt7 getBytes:p7 bytesPerRow:64 fromRegion:MTLRegionMake2D(8, 8, 1, 1) mipmapLevel:0];
    if (p0[0] != 255 || p0[1] != 0 || p0[2] != 0 || p0[3] != 255 ||
        p7[0] != 0 || p7[1] != 255 || p7[2] != 0 || p7[3] != 255) {
        fprintf(stderr, "MRT8: pixel mismatch rt0=(%u,%u,%u,%u) rt7=(%u,%u,%u,%u)\n",
                p0[0], p0[1], p0[2], p0[3], p7[0], p7[1], p7[2], p7[3]);
        return 1;
    }
    printf("MRT8 color(0)+color(7): PASS\n");
    return 0;
}

static int test_multiformat_mipmaps(id<MTLDevice> dev, id<MTLCommandQueue> q)
{
    {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                                      width:4 height:4 mipmapped:YES];
        td.storageMode = MTLStorageModeShared;
        td.usage = MTLTextureUsageShaderRead;
        id<MTLTexture> tex = [dev newTextureWithDescriptor:td];
        __fp16 data[16][4];
        for (int i = 0; i < 16; i++) {
            data[i][0] = (__fp16)2.0f;
            data[i][1] = (__fp16)0.5f;
            data[i][2] = (__fp16)1.0f;
            data[i][3] = (__fp16)1.0f;
        }
        [tex replaceRegion:MTLRegionMake2D(0, 0, 4, 4) mipmapLevel:0 withBytes:data bytesPerRow:4 * 8];
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit generateMipmapsForTexture:tex];
        [blit endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        if (cb.status != MTLCommandBufferStatusCompleted) {
            fprintf(stderr, "mipmap RGBA16Float failed: %s\n", cb.error.localizedDescription.UTF8String ?: "?");
            return 1;
        }
        __fp16 out[4] = {};
        [tex getBytes:out bytesPerRow:8 fromRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:2];
        if (fabsf((float)out[0] - 2.0f) > 0.02f || fabsf((float)out[1] - 0.5f) > 0.02f) {
            fprintf(stderr, "mipmap RGBA16Float mismatch: (%.2f, %.2f)\n", (float)out[0], (float)out[1]);
            return 1;
        }
    }
    const MTLPixelFormat fmts[] = {
        MTLPixelFormatBGRA8Unorm_sRGB,
        MTLPixelFormatR8Unorm,
        MTLPixelFormatBGR10A2Unorm,
        MTLPixelFormatRGBA16Unorm,
    };
    for (size_t i = 0; i < sizeof(fmts) / sizeof(fmts[0]); i++) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmts[i]
                                                                                      width:4 height:4 mipmapped:YES];
        td.storageMode = MTLStorageModeShared;
        td.usage = MTLTextureUsageShaderRead;
        id<MTLTexture> tex = [dev newTextureWithDescriptor:td];
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        [blit generateMipmapsForTexture:tex];
        [blit endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        if (cb.status != MTLCommandBufferStatusCompleted) {
            fprintf(stderr, "mipmap fmt=%lu failed: %s\n",
                    (unsigned long)fmts[i], cb.error.localizedDescription.UTF8String ?: "?");
            return 1;
        }
    }
    printf("multiformat generateMipmaps: PASS\n");
    return 0;
}

int main(void)
{
    @autoreleasepool {
        id<MTLDevice> dev = nx_open_test_device();
        if (!dev) {
            fprintf(stderr, "failed to open MTLDevice\n");
            return 1;
        }
        id<MTLCommandQueue> q = [dev newCommandQueue];
        if (test_cluster4_spis(dev, q) != 0)
            return 1;
        if (test_mrt8_color7(dev, q) != 0)
            return 1;
        if (test_multiformat_mipmaps(dev, q) != 0)
            return 1;
        printf("m4_spi_mrt_mipmap_test: PASS\n");
    }
    return 0;
}
