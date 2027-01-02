// SPDX-License-Identifier: BSD-2-Clause
// NativeXe M4: live-GPU probe for R8Unorm (2048x2048) glyph-atlas paths used by Electron/Skia (Trae).

#import "include/nx_test_device.h"
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static NSString *const kSrc =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct VOut { float4 pos [[position]]; float2 uv [[user(locn0)]]; };\n"
     "vertex VOut vs_quad(uint vid [[vertex_id]]) {\n"
     "    float2 p = float2((vid == 1) ? 3.0 : -1.0, (vid == 2) ? 3.0 : -1.0);\n"
     "    float2 uv = float2((vid == 1) ? 2.0 : 0.0, (vid == 2) ? 2.0 : 0.0);\n"
     "    return { float4(p, 0.0, 1.0), uv };\n"
     "}\n"
     "fragment float4 fs_fill_r8(VOut in [[stage_in]]) {\n"
     "    return float4(0.75, 0.0, 0.0, 1.0);\n"
     "}\n"
     "fragment float4 fs_glyph_sample(VOut in [[stage_in]],\n"
     "                                texture2d<float> atlas [[texture(0)]],\n"
     "                                sampler smp [[sampler(0)]]) {\n"
     "    float a = atlas.sample(smp, in.uv).r;\n"
     "    return float4(a, a, a, a);\n"
     "}\n";

static int check_r8_upload_and_sample(id<MTLDevice> dev, id<MTLCommandQueue> q,
                                      id<MTLRenderPipelineState> fillR8,
                                      id<MTLRenderPipelineState> sampleGlyph,
                                      id<MTLSamplerState> smp,
                                      BOOL managedRT, const char *label)
{
    int fails = 0;
    const NSUInteger W = 2048, H = 2048;
    const NSUInteger subW = 64, subH = 64;
    const NSUInteger ox = 128, oy = 64;

    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
                                                                                  width:W height:H mipmapped:NO];
    td.storageMode = MTLStorageModeManaged;
    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite |
               (managedRT ? MTLTextureUsageRenderTarget : 0);
    id<MTLTexture> atlas = [dev newTextureWithDescriptor:td];
    if (!atlas) {
        printf("[%s] FAIL: newTextureWithDescriptor(2048x2048 R8Unorm) nil\n", label);
        return 1;
    }

    uint8_t src[subW * subH];
    uint8_t dst[subW * subH];
    for (NSUInteger y = 0; y < subH; y++)
        for (NSUInteger x = 0; x < subW; x++)
            src[y * subW + x] = (uint8_t)(16 + ((x + y) & 0x7f));

    /* A: replaceRegion -> getBytes */
    memset(dst, 0, sizeof(dst));
    [atlas replaceRegion:MTLRegionMake2D(ox, oy, subW, subH) mipmapLevel:0 withBytes:src bytesPerRow:subW];
    [atlas getBytes:dst bytesPerRow:subW fromRegion:MTLRegionMake2D(ox, oy, subW, subH) mipmapLevel:0];
    int diffA = 0;
    for (size_t i = 0; i < sizeof(src); i++) if (dst[i] != src[i]) diffA++;
    printf("[%s] A replaceRegion->getBytes: diff=%d/%zu first=%u(exp %u)\n",
           label, diffA, sizeof(src), dst[0], src[0]);
    if (diffA) fails++;

    /* B: GPU blit copyFromBuffer -> texture (2048x2048 subrect 64x64 = 4096 B, triggers XY_BLOCK_COPY_BLT) */
    uint8_t srcB[subW * subH];
    for (NSUInteger y = 0; y < subH; y++)
        for (NSUInteger x = 0; x < subW; x++)
            srcB[y * subW + x] = (uint8_t)0xC8; /* ~200/255 = 0.784 */
    id<MTLBuffer> buf = [dev newBufferWithBytes:srcB length:sizeof(srcB) options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
    [be copyFromBuffer:buf sourceOffset:0 sourceBytesPerRow:subW sourceBytesPerImage:sizeof(srcB)
            sourceSize:MTLSizeMake(subW, subH, 1)
             toTexture:atlas destinationSlice:0 destinationLevel:0
     destinationOrigin:MTLOriginMake(ox, oy, 0)];
    [be endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    if (cb.status != MTLCommandBufferStatusCompleted) {
        printf("[%s] B FAIL: blit cb status=%lu err=%s\n", label, (unsigned long)cb.status,
               cb.error.localizedDescription.UTF8String ?: "-");
        return fails + 1;
    }
    memset(dst, 0, sizeof(dst));
    [atlas getBytes:dst bytesPerRow:subW fromRegion:MTLRegionMake2D(ox, oy, subW, subH) mipmapLevel:0];
    int diffB = 0;
    for (size_t i = 0; i < sizeof(srcB); i++) if (dst[i] != srcB[i]) diffB++;
    printf("[%s] B blitBuf->R8->getBytes: diff=%d/%zu first=%u(exp %u)\n",
           label, diffB, sizeof(srcB), dst[0], srcB[0]);
    if (diffB) fails++;

    /* C: sample full 64x64 R8Unorm atlas region via render pass (BGRA8Unorm + ONE/INV_SRC_ALPHA) */
    MTLTextureDescriptor *sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
                                                                                  width:subW height:subH mipmapped:NO];
    sd.storageMode = MTLStorageModeManaged;
    sd.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    id<MTLTexture> smallAtlas = [dev newTextureWithDescriptor:sd];
    id<MTLCommandBuffer> cbC = [q commandBuffer];
    id<MTLBlitCommandEncoder> beC = [cbC blitCommandEncoder];
    [beC copyFromBuffer:buf sourceOffset:0 sourceBytesPerRow:subW sourceBytesPerImage:sizeof(srcB)
             sourceSize:MTLSizeMake(subW, subH, 1)
              toTexture:smallAtlas destinationSlice:0 destinationLevel:0
      destinationOrigin:MTLOriginMake(0, 0, 0)];
    [beC endEncoding];

    MTLTextureDescriptor *outD = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                    width:subW height:subH mipmapped:NO];
    outD.storageMode = MTLStorageModeManaged;
    outD.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> outTex = [dev newTextureWithDescriptor:outD];

    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = outTex;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> re = [cbC renderCommandEncoderWithDescriptor:rp];
    [re setRenderPipelineState:sampleGlyph];
    [re setFragmentTexture:smallAtlas atIndex:0];
    [re setFragmentSamplerState:smp atIndex:0];
    [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [re endEncoding];
    [cbC commit];
    [cbC waitUntilCompleted];
    uint8_t outPx[subW * subH * 4] = {};
    [outTex getBytes:outPx bytesPerRow:subW * 4 fromRegion:MTLRegionMake2D(0, 0, subW, subH) mipmapLevel:0];
    const uint8_t px0_b = outPx[0], px0_g = outPx[1], px0_r = outPx[2], px0_a = outPx[3];
    const bool okC = (cbC.status == MTLCommandBufferStatusCompleted) && (abs((int)px0_r - 200) <= 4);
    printf("[%s] C blitBuf->R8->sample(BGRA8,blend): px0=(%u,%u,%u,%u) exp~=(200,200,200,255) %s\n",
           label, px0_r, px0_g, px0_b, px0_a, okC ? "OK" : "FAIL");
    if (!okC) fails++;

    /* D: render directly into R8Unorm (cfmt=10) -> sample into BGRA8Unorm */
    if (managedRT) {
        id<MTLCommandBuffer> cbD = [q commandBuffer];
        MTLRenderPassDescriptor *rpR = [MTLRenderPassDescriptor renderPassDescriptor];
        rpR.colorAttachments[0].texture = smallAtlas;
        rpR.colorAttachments[0].loadAction = MTLLoadActionClear;
        rpR.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 0.0);
        rpR.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> reR = [cbD renderCommandEncoderWithDescriptor:rpR];
        [reR setRenderPipelineState:fillR8];
        [reR drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [reR endEncoding];

        MTLRenderPassDescriptor *rpO = [MTLRenderPassDescriptor renderPassDescriptor];
        rpO.colorAttachments[0].texture = outTex;
        rpO.colorAttachments[0].loadAction = MTLLoadActionClear;
        rpO.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);
        rpO.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> reO = [cbD renderCommandEncoderWithDescriptor:rpO];
        [reO setRenderPipelineState:sampleGlyph];
        [reO setFragmentTexture:smallAtlas atIndex:0];
        [reO setFragmentSamplerState:smp atIndex:0];
        [reO drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [reO endEncoding];
        [cbD commit];
        [cbD waitUntilCompleted];
        uint8_t r8Check[subW * subH] = {};
        [smallAtlas getBytes:r8Check bytesPerRow:subW fromRegion:MTLRegionMake2D(0, 0, subW, subH) mipmapLevel:0];
        memset(outPx, 0, sizeof(outPx));
        [outTex getBytes:outPx bytesPerRow:subW * 4 fromRegion:MTLRegionMake2D(0, 0, subW, subH) mipmapLevel:0];
        const bool okD = (cbD.status == MTLCommandBufferStatusCompleted) &&
                         (abs((int)r8Check[0] - 191) <= 4) &&
                         (abs((int)outPx[2] - 191) <= 4);
        printf("[%s] D render(R8)->sample(BGRA8,blend): r8[0]=%u(exp~191) out0=(%u,%u,%u,%u) %s\n",
               label, r8Check[0], outPx[2], outPx[1], outPx[0], outPx[3], okD ? "OK" : "FAIL");
        if (!okD) fails++;
    }
    return fails;
}

int main(void)
{
    @autoreleasepool {
        id<MTLDevice> dev = nx_test_device();
        if (!dev) { fprintf(stderr, "no NativeXe device\n"); return 2; }
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:kSrc options:nil error:&err];
        if (!lib) { fprintf(stderr, "lib: %s\n", err.localizedDescription.UTF8String); return 1; }
        id<MTLFunction> vs = [lib newFunctionWithName:@"vs_quad"];
        id<MTLFunction> fsFill = [lib newFunctionWithName:@"fs_fill_r8"];
        id<MTLFunction> fsGlyph = [lib newFunctionWithName:@"fs_glyph_sample"];

        MTLRenderPipelineDescriptor *pdF = [MTLRenderPipelineDescriptor new];
        pdF.vertexFunction = vs;
        pdF.fragmentFunction = fsFill;
        pdF.colorAttachments[0].pixelFormat = MTLPixelFormatR8Unorm;
        id<MTLRenderPipelineState> fillR8 = [dev newRenderPipelineStateWithDescriptor:pdF error:&err];
        if (!fillR8) { fprintf(stderr, "fillR8: %s\n", err.localizedDescription.UTF8String); return 1; }

        MTLRenderPipelineDescriptor *pdG = [MTLRenderPipelineDescriptor new];
        pdG.vertexFunction = vs;
        pdG.fragmentFunction = fsGlyph;
        pdG.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
        pdG.colorAttachments[0].blendingEnabled = YES;
        pdG.colorAttachments[0].rgbBlendOperation = MTLBlendOperationAdd;
        pdG.colorAttachments[0].alphaBlendOperation = MTLBlendOperationAdd;
        pdG.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorOne;
        pdG.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        pdG.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
        pdG.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        id<MTLRenderPipelineState> sampleGlyph = [dev newRenderPipelineStateWithDescriptor:pdG error:&err];
        if (!sampleGlyph) { fprintf(stderr, "sampleGlyph: %s\n", err.localizedDescription.UTF8String); return 1; }

        MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
        sd.minFilter = MTLSamplerMinMagFilterLinear;
        sd.magFilter = MTLSamplerMinMagFilterLinear;
        sd.sAddressMode = MTLSamplerAddressModeClampToEdge;
        sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
        id<MTLSamplerState> smp = [dev newSamplerStateWithDescriptor:sd];
        id<MTLCommandQueue> q = [dev newCommandQueue];

        int fails = 0;
        fails += check_r8_upload_and_sample(dev, q, fillR8, sampleGlyph, smp, YES, "R8-RT(Tile4)");
        fails += check_r8_upload_and_sample(dev, q, fillR8, sampleGlyph, smp, NO,  "R8-Linear");
        printf("m4_r8_glyph_probe: %s (fails=%d)\n", fails ? "FAIL" : "PASS", fails);
        return fails ? 1 : 0;
    }
}
