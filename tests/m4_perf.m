// SPDX-License-Identifier: BSD-2-Clause
// NativeXe M4 — unified GPU microbenchmark suite (m4_perf) for Intel Arc 130T (8086:7D51).
// Outputs human-readable table + optional JSON baseline & regression comparison.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <CommonCrypto/CommonDigest.h>
#include <IOKit/IOKitLib.h>
#include <dlfcn.h>
#include <mach/mach.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <time.h>

#include <algorithm>
#include <string>
#include <vector>

@interface NSObject (NXPerfInit)
- (instancetype)initWithAcceleratorPort:(mach_port_t)port;
@end

static uint64_t now_ns(void)
{
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

static uint64_t read_sysctl_u64(const char *name)
{
    uint64_t val = 0;
    size_t sz = sizeof(val);
    if (sysctlbyname(name, &val, &sz, NULL, 0) == 0) {
        if (sz == sizeof(uint32_t)) {
            uint32_t v32 = 0;
            memcpy(&v32, &val, sizeof(v32));
            return v32;
        }
        return val;
    }
    return 0;
}

static std::string file_sha256(const char *path)
{
    if (!path || !path[0]) return "";
    FILE *fp = fopen(path, "rb");
    if (!fp) return "";
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    unsigned char buf[65536];
    size_t n;
    while ((n = fread(buf, 1, sizeof(buf), fp)) > 0)
        CC_SHA256_Update(&ctx, buf, (CC_LONG)n);
    fclose(fp);
    unsigned char dig[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(dig, &ctx);
    char hex[CC_SHA256_DIGEST_LENGTH * 2 + 1];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++)
        snprintf(hex + i * 2, 3, "%02x", dig[i]);
    return std::string(hex);
}

struct Metric {
    std::string name;
    std::string unit;          // "us", "ms", "GB/s", "kdraws/s"
    bool lower_is_better;      // true for latency, false for throughput
    double p50;
    double p95;
    double max_v;
    double mean;
    double aux_rate;           // optional throughput (e.g. GB/s or kdraws/s)
    std::string aux_unit;
    int samples;
};

static Metric calc_stats(const std::string &name, const std::string &unit,
                         bool lower_is_better, std::vector<double> &vals,
                         double aux_bytes_or_count = 0.0,
                         const std::string &aux_unit = "")
{
    Metric m{};
    m.name = name;
    m.unit = unit;
    m.lower_is_better = lower_is_better;
    m.samples = (int)vals.size();
    if (vals.empty()) return m;
    std::sort(vals.begin(), vals.end());
    double sum = 0.0;
    for (double v : vals) sum += v;
    m.mean = sum / (double)vals.size();
    m.p50 = vals[vals.size() / 2];
    size_t p95i = (size_t)((double)(vals.size() - 1) * 0.95);
    m.p95 = vals[p95i];
    m.max_v = vals.back();
    if (aux_bytes_or_count > 0.0 && m.p50 > 0.0) {
        if (aux_unit == "GB/s") {
            /* vals are in us */
            double sec = m.p50 * 1e-6;
            m.aux_rate = (aux_bytes_or_count / 1e9) / sec;
            m.aux_unit = aux_unit;
        } else if (aux_unit == "kdraws/s") {
            double sec = m.p50 * 1e-6;
            m.aux_rate = (aux_bytes_or_count / 1e3) / sec;
            m.aux_unit = aux_unit;
        }
    }
    return m;
}

template <typename Fn>
static Metric bench_loop(const std::string &name, int warmup, int iters,
                         Fn &&fn, double aux_bytes_or_count = 0.0,
                         const std::string &aux_unit = "")
{
    for (int i = 0; i < warmup; i++) {
        @autoreleasepool {
            if (!fn()) {
                fprintf(stderr, "BENCH FAIL during warmup: %s\n", name.c_str());
                return Metric{name, "us", true, -1, -1, -1, -1, 0, "", 0};
            }
        }
    }
    std::vector<double> samples;
    samples.reserve((size_t)iters);
    for (int i = 0; i < iters; i++) {
        @autoreleasepool {
            uint64_t t0 = now_ns();
            if (!fn()) {
                fprintf(stderr, "BENCH FAIL during iter %d: %s\n", i, name.c_str());
                return Metric{name, "us", true, -1, -1, -1, -1, 0, "", 0};
            }
            uint64_t dt = now_ns() - t0;
            samples.push_back((double)dt / 1000.0);
        }
    }
    return calc_stats(name, "us", true, samples, aux_bytes_or_count, aux_unit);
}

static bool cb_ok(id<MTLCommandBuffer> cb)
{
    if (cb.status != MTLCommandBufferStatusCompleted) {
        fprintf(stderr, "command buffer error: status=%ld err=%s\n",
                (long)cb.status,
                cb.error ? cb.error.localizedDescription.UTF8String : "nil");
        return false;
    }
    return true;
}

static id<MTLRenderPipelineState> make_rps(id<MTLDevice> dev, id<MTLLibrary> lib,
                                           NSString *vsName, NSString *fsName,
                                           MTLPixelFormat fmt, BOOL blend)
{
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:vsName];
    pd.fragmentFunction = [lib newFunctionWithName:fsName];
    pd.colorAttachments[0].pixelFormat = fmt;
    if (blend) {
        pd.colorAttachments[0].blendingEnabled = YES;
        pd.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorOne;
        pd.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        pd.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
        pd.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    }
    NSError *err = nil;
    id<MTLRenderPipelineState> ps = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
    if (!ps) {
        fprintf(stderr, "RPS %s/%s failed: %s\n", vsName.UTF8String, fsName.UTF8String,
                err ? err.localizedDescription.UTF8String : "nil");
    }
    return ps;
}

static id<MTLTexture> make_tex(id<MTLDevice> dev, MTLPixelFormat fmt,
                               NSUInteger w, NSUInteger h,
                               MTLStorageMode storage, MTLTextureUsage usage)
{
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                                  width:w
                                                                                 height:h
                                                                              mipmapped:NO];
    td.storageMode = storage;
    td.usage = usage;
    return [dev newTextureWithDescriptor:td];
}

static NSDictionary *load_baseline_metrics(const char *path)
{
    NSData *d = [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:path]];
    if (!d) return nil;
    id obj = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    if (![obj isKindOfClass:[NSDictionary class]]) return nil;
    return obj[@"metrics"];
}

static NSString *json_from_results(id<MTLDevice> dev, const char *pluginPath,
                                   const std::string &sha256, int warmup, int iters,
                                   const std::vector<Metric> &metrics)
{
    NSMutableDictionary *mDict = [NSMutableDictionary dictionary];
    for (const auto &m : metrics) {
        NSMutableDictionary *entry = [NSMutableDictionary dictionaryWithDictionary:@{
            @"unit": [NSString stringWithUTF8String:m.unit.c_str()],
            @"lower_is_better": @(m.lower_is_better),
            @"p50": @(m.p50),
            @"p95": @(m.p95),
            @"max": @(m.max_v),
            @"mean": @(m.mean),
            @"samples": @(m.samples),
        }];
        if (!m.aux_unit.empty()) {
            entry[@"aux_rate"] = @(m.aux_rate);
            entry[@"aux_unit"] = [NSString stringWithUTF8String:m.aux_unit.c_str()];
        }
        mDict[[NSString stringWithUTF8String:m.name.c_str()]] = entry;
    }

    char ts[64];
    time_t now = time(NULL);
    struct tm tmv;
    localtime_r(&now, &tmv);
    strftime(ts, sizeof(ts), "%Y-%m-%dT%H:%M:%S%z", &tmv);

    NSDictionary *root = @{
        @"schema": @"nativexe-perf-v1",
        @"timestamp": [NSString stringWithUTF8String:ts],
        @"device": dev.name ?: @"unknown",
        @"plugin_path": pluginPath ? [NSString stringWithUTF8String:pluginPath] : @"system",
        @"plugin_sha256": [NSString stringWithUTF8String:sha256.c_str()],
        @"warmup": @(warmup),
        @"iters": @(iters),
        @"sysctl": @{
            @"debug.xegfx_stage": @(read_sysctl_u64("debug.xegfx_stage")),
            @"debug.nvaccel_iop_ok": @(read_sysctl_u64("debug.nvaccel_iop_ok")),
            @"debug.nvaccel_iop_zcflip": @(read_sysctl_u64("debug.nvaccel_iop_zcflip")),
            @"debug.nvaccel_iop_zc_flips": @(read_sysctl_u64("debug.nvaccel_iop_zc_flips")),
            @"debug.nvaccel_iop_fail": @(read_sysctl_u64("debug.nvaccel_iop_fail")),
            @"debug.nvaccel_iop_late": @(read_sysctl_u64("debug.nvaccel_iop_late")),
        },
        @"metrics": mDict,
    };

    NSData *data = [NSJSONSerialization dataWithJSONObject:root
                                                   options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys
                                                     error:nil];
    return data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
}

static void print_usage(const char *argv0)
{
    fprintf(stderr,
            "Usage: %s [--iters N] [--warmup N] [--quick] [--json OUT.json] [--compare BASE.json]\n",
            argv0);
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        int warmup = 5;
        int iters = 20;
        const char *jsonOut = NULL;
        const char *comparePath = NULL;

        for (int i = 1; i < argc; i++) {
            if (!strcmp(argv[i], "--iters") && i + 1 < argc) iters = atoi(argv[++i]);
            else if (!strcmp(argv[i], "--warmup") && i + 1 < argc) warmup = atoi(argv[++i]);
            else if (!strcmp(argv[i], "--quick")) { warmup = 2; iters = 8; }
            else if (!strcmp(argv[i], "--json") && i + 1 < argc) jsonOut = argv[++i];
            else if (!strcmp(argv[i], "--compare") && i + 1 < argc) comparePath = argv[++i];
            else if (!strcmp(argv[i], "--help") || !strcmp(argv[i], "-h")) {
                print_usage(argv[0]);
                return 0;
            } else {
                print_usage(argv[0]);
                return 2;
            }
        }
        if (iters < 3) iters = 3;
        if (warmup < 1) warmup = 1;

        const char *plugin = getenv("NX_TEST_PLUGIN");
        id<MTLDevice> dev = nil;
        std::string sha256;
        if (plugin && plugin[0]) {
            if (!dlopen(plugin, RTLD_NOW | RTLD_LOCAL)) {
                fprintf(stderr, "dlopen(%s) failed: %s\n", plugin, dlerror());
                return 1;
            }
            sha256 = file_sha256(plugin);
            io_service_t svc = IOServiceGetMatchingService(kIOMainPortDefault,
                                                           IOServiceMatching("NMXAccel"));
            if (!svc) {
                fprintf(stderr, "no NMXAccel service found\n");
                return 1;
            }
            Class cls = NSClassFromString(@"NXDevice");
            dev = [[cls alloc] initWithAcceleratorPort:svc];
            IOObjectRelease(svc);
        } else {
            dev = MTLCreateSystemDefaultDevice();
            sha256 = file_sha256("/Library/GPUBundles/NXMTLDriver.bundle/Contents/MacOS/NXMTLDriver");
        }
        if (!dev) {
            fprintf(stderr, "failed to create MTLDevice\n");
            return 1;
        }
        id<MTLCommandQueue> q = [dev newCommandQueue];
        if (!q) {
            fprintf(stderr, "failed to create MTLCommandQueue\n");
            return 1;
        }

        static NSString *const kBenchMSL =
            @"#include <metal_stdlib>\n"
             "using namespace metal;\n"
             "struct VOut { float4 pos [[position]]; float2 uv; };\n"
             "vertex VOut vs_tri(uint vid [[vertex_id]]) {\n"
             "  float2 p = float2((vid == 1) ? 3.0 : -1.0, (vid == 2) ? 3.0 : -1.0);\n"
             "  VOut o; o.pos = float4(p, 0.0, 1.0); o.uv = p * 0.5 + 0.5; return o;\n"
             "}\n"
             "fragment float4 fs_solid(VOut in [[stage_in]], constant float4 &col [[buffer(0)]]) {\n"
             "  return col;\n"
             "}\n"
             "fragment float4 fs_copy(VOut in [[stage_in]], texture2d<float> t [[texture(0)]]) {\n"
             "  return t.read(uint2(in.pos.xy));\n"
             "}\n"
             "fragment float4 fs_selfread(VOut in [[stage_in]], texture2d<float> t [[texture(0)]]) {\n"
             "  float4 dst = t.read(uint2(in.pos.xy));\n"
             "  return dst * 0.9 + float4(0.05, 0.02, 0.01, 0.1);\n"
             "}\n"
             "fragment float4 fs_blur9(VOut in [[stage_in]], texture2d<float> t [[texture(0)]]) {\n"
             "  constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);\n"
             "  float2 d = float2(1.0 / 2880.0, 1.0 / 1800.0) * 2.0;\n"
             "  float4 sum = t.sample(s, in.uv) * 0.2;\n"
             "  sum += t.sample(s, in.uv + float2( d.x,  0.0)) * 0.1;\n"
             "  sum += t.sample(s, in.uv + float2(-d.x,  0.0)) * 0.1;\n"
             "  sum += t.sample(s, in.uv + float2( 0.0,  d.y)) * 0.1;\n"
             "  sum += t.sample(s, in.uv + float2( 0.0, -d.y)) * 0.1;\n"
             "  sum += t.sample(s, in.uv + float2( d.x,  d.y)) * 0.1;\n"
             "  sum += t.sample(s, in.uv + float2(-d.x,  d.y)) * 0.1;\n"
             "  sum += t.sample(s, in.uv + float2( d.x, -d.y)) * 0.1;\n"
             "  sum += t.sample(s, in.uv + float2(-d.x, -d.y)) * 0.1;\n"
             "  return sum;\n"
             "}\n"
             "fragment float4 fs_r8_glyph(VOut in [[stage_in]], texture2d<float> t [[texture(0)]]) {\n"
             "  constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);\n"
             "  float cov = t.sample(s, in.uv).r;\n"
             "  return float4(cov, cov, cov, cov);\n"
             "}\n"
             "kernel void cs_fill_u4(device uint4 *out [[buffer(0)]], uint gid [[thread_position_in_grid]]) {\n"
             "  out[gid] = uint4(gid, gid ^ 0x55aa55aau, gid + 1u, 0xff000000u);\n"
             "}\n";

        NSError *err = nil;
        uint64_t comp0 = now_ns();
        id<MTLLibrary> lib = [dev newLibraryWithSource:kBenchMSL options:nil error:&err];
        double compile_ms_first = (double)(now_ns() - comp0) / 1e6;
        if (!lib) {
            fprintf(stderr, "library compile failed: %s\n",
                    err ? err.localizedDescription.UTF8String : "nil");
            return 1;
        }

        id<MTLRenderPipelineState> psSolid = make_rps(dev, lib, @"vs_tri", @"fs_solid",
                                                      MTLPixelFormatBGRA8Unorm, NO);
        id<MTLRenderPipelineState> psBlend = make_rps(dev, lib, @"vs_tri", @"fs_solid",
                                                      MTLPixelFormatBGRA8Unorm, YES);
        id<MTLRenderPipelineState> psCopy = make_rps(dev, lib, @"vs_tri", @"fs_copy",
                                                     MTLPixelFormatBGRA8Unorm, NO);
        id<MTLRenderPipelineState> psSelfRead = make_rps(dev, lib, @"vs_tri", @"fs_selfread",
                                                         MTLPixelFormatBGRA8Unorm, NO);
        id<MTLRenderPipelineState> psBlur9 = make_rps(dev, lib, @"vs_tri", @"fs_blur9",
                                                      MTLPixelFormatBGRA8Unorm, NO);
        id<MTLRenderPipelineState> psR8 = make_rps(dev, lib, @"vs_tri", @"fs_r8_glyph",
                                                   MTLPixelFormatBGRA8Unorm, YES);
        id<MTLComputePipelineState> cpsFill = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"cs_fill_u4"]
                                                                                 error:&err];
        if (!psSolid || !psBlend || !psCopy || !psSelfRead || !psBlur9 || !psR8 || !cpsFill) {
            fprintf(stderr, "pipeline creation failed\n");
            return 1;
        }

        const NSUInteger W = 2880, H = 1800;
        const double fullBytes = (double)W * (double)H * 4.0;
        MTLTextureUsage rtRead = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        id<MTLTexture> texLin = make_tex(dev, MTLPixelFormatBGRA8Unorm, W, H,
                                         MTLStorageModeShared, rtRead);
        id<MTLTexture> texT4A = make_tex(dev, MTLPixelFormatBGRA8Unorm, W, H,
                                         MTLStorageModePrivate, rtRead);
        id<MTLTexture> texT4B = make_tex(dev, MTLPixelFormatBGRA8Unorm, W, H,
                                         MTLStorageModePrivate, rtRead);
        id<MTLTexture> texSmall = make_tex(dev, MTLPixelFormatBGRA8Unorm, 64, 64,
                                           MTLStorageModePrivate, rtRead);
        id<MTLTexture> texR8 = make_tex(dev, MTLPixelFormatR8Unorm, 512, 512,
                                        MTLStorageModePrivate, MTLTextureUsageShaderRead);
        id<MTLTexture> texR8Dst = make_tex(dev, MTLPixelFormatBGRA8Unorm, 512, 512,
                                           MTLStorageModePrivate, rtRead);
        const NSUInteger compCount = 1024u * 1024u; // 1M uint4 = 16 MiB
        id<MTLBuffer> compBuf = [dev newBufferWithLength:compCount * 16u
                                                 options:MTLResourceStorageModeShared];
        std::vector<uint8_t> uploadBGRA((size_t)fullBytes, 0x55);
        std::vector<uint8_t> uploadR8(512u * 512u, 0x80);
        float solidColor[4] = {0.2f, 0.4f, 0.8f, 0.5f};

        std::vector<Metric> results;
        {
            Metric cm{};
            cm.name = "shader_lib_compile";
            cm.unit = "ms";
            cm.lower_is_better = true;
            cm.p50 = cm.p95 = cm.max_v = cm.mean = compile_ms_first;
            cm.samples = 1;
            results.push_back(cm);
        }

        /* 1. Empty 3D submit/wait round-trip latency */
        results.push_back(bench_loop("submit_empty_rt", warmup, iters, [&]() {
            id<MTLCommandBuffer> cb = [q commandBuffer];
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = texSmall;
            rp.colorAttachments[0].loadAction = MTLLoadActionClear;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            rp.colorAttachments[0].clearColor = MTLClearColorMake(0.1, 0.2, 0.3, 1.0);
            id<MTLRenderCommandEncoder> en = [cb renderCommandEncoderWithDescriptor:rp];
            [en endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            return cb_ok(cb);
        }));

        /* 2. Async pipelined submit throughput (16 CBs back-to-back) */
        results.push_back(bench_loop("submit_async_16cb", warmup, iters, [&]() {
            id<MTLCommandBuffer> last = nil;
            for (int k = 0; k < 16; k++) {
                id<MTLCommandBuffer> cb = [q commandBuffer];
                MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                rp.colorAttachments[0].texture = texSmall;
                rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                id<MTLRenderCommandEncoder> en = [cb renderCommandEncoderWithDescriptor:rp];
                [en setRenderPipelineState:psSolid];
                [en setFragmentBytes:solidColor length:sizeof(solidColor) atIndex:0];
                [en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [en endEncoding];
                [cb commit];
                last = cb;
            }
            [last waitUntilCompleted];
            return cb_ok(last);
        }));

        /* 3. Draw batch throughput (256 scissored draws in 1 encoder) */
        results.push_back(bench_loop("draw_batch_256", warmup, iters, [&]() {
            id<MTLCommandBuffer> cb = [q commandBuffer];
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = texT4A;
            rp.colorAttachments[0].loadAction = MTLLoadActionClear;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> en = [cb renderCommandEncoderWithDescriptor:rp];
            [en setRenderPipelineState:psSolid];
            [en setFragmentBytes:solidColor length:sizeof(solidColor) atIndex:0];
            for (NSUInteger i = 0; i < 256; i++) {
                MTLScissorRect sr = {(i % 32) * 16, (i / 32) * 16, 16, 16};
                [en setScissorRect:sr];
                [en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            }
            [en endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            return cb_ok(cb);
        }, 256.0, "kdraws/s"));

        /* 4. Full-screen 2880x1800 solid fill: Linear vs Tile4 */
        results.push_back(bench_loop("fill_2880x1800_lin", warmup, iters, [&]() {
            id<MTLCommandBuffer> cb = [q commandBuffer];
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = texLin;
            rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> en = [cb renderCommandEncoderWithDescriptor:rp];
            [en setRenderPipelineState:psSolid];
            [en setFragmentBytes:solidColor length:sizeof(solidColor) atIndex:0];
            [en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [en endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            return cb_ok(cb);
        }, fullBytes, "GB/s"));

        results.push_back(bench_loop("fill_2880x1800_t4", warmup, iters, [&]() {
            id<MTLCommandBuffer> cb = [q commandBuffer];
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = texT4A;
            rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> en = [cb renderCommandEncoderWithDescriptor:rp];
            [en setRenderPipelineState:psSolid];
            [en setFragmentBytes:solidColor length:sizeof(solidColor) atIndex:0];
            [en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [en endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            return cb_ok(cb);
        }, fullBytes, "GB/s"));

        /* 5. 4x overdraw alpha-blend on Tile4 */
        results.push_back(bench_loop("blend_4x_2880x1800_t4", warmup, iters, [&]() {
            id<MTLCommandBuffer> cb = [q commandBuffer];
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = texT4A;
            rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> en = [cb renderCommandEncoderWithDescriptor:rp];
            [en setRenderPipelineState:psBlend];
            [en setFragmentBytes:solidColor length:sizeof(solidColor) atIndex:0];
            for (int k = 0; k < 4; k++)
                [en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [en endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            return cb_ok(cb);
        }, fullBytes * 4.0 * 2.0 /* read+write */, "GB/s"));

        /* 6. 8x 1:1 self-read feedback loop (tracks Round 4 direct-self-read hot path) */
        results.push_back(bench_loop("selfread_8x_2880x1800_t4", warmup, iters, [&]() {
            id<MTLCommandBuffer> cb = [q commandBuffer];
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = texT4A;
            rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> en = [cb renderCommandEncoderWithDescriptor:rp];
            [en setRenderPipelineState:psSelfRead];
            [en setFragmentTexture:texT4A atIndex:0];
            for (int k = 0; k < 8; k++)
                [en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [en endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            return cb_ok(cb);
        }, fullBytes * 8.0 * 2.0, "GB/s"));

        /* 7. 4-pass 9-tap blur on 2880x1800 Tile4 (App panel / Control Center proxy) */
        results.push_back(bench_loop("blur_4pass_2880x1800_t4", warmup, iters, [&]() {
            id<MTLCommandBuffer> cb = [q commandBuffer];
            for (int p = 0; p < 4; p++) {
                id<MTLTexture> src = (p & 1) ? texT4B : texT4A;
                id<MTLTexture> dst = (p & 1) ? texT4A : texT4B;
                MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                rp.colorAttachments[0].texture = dst;
                rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
                rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                id<MTLRenderCommandEncoder> en = [cb renderCommandEncoderWithDescriptor:rp];
                [en setRenderPipelineState:psBlur9];
                [en setFragmentTexture:src atIndex:0];
                [en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [en endEncoding];
            }
            [cb commit];
            [cb waitUntilCompleted];
            return cb_ok(cb);
        }, fullBytes * 4.0 * 2.0, "GB/s"));

        /* 8. Linear -> Tile4 copy: I915_EXEC_BLT vs 3D copyPs */
        results.push_back(bench_loop("copy_blt_2880x1800_l2t", warmup, iters, [&]() {
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
            [bl copyFromTexture:texLin sourceSlice:0 sourceLevel:0
                   sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(W, H, 1)
                      toTexture:texT4A destinationSlice:0 destinationLevel:0
              destinationOrigin:MTLOriginMake(0, 0, 0)];
            [bl endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            return cb_ok(cb);
        }, fullBytes * 2.0, "GB/s"));

        results.push_back(bench_loop("copy_ps_2880x1800_l2t", warmup, iters, [&]() {
            id<MTLCommandBuffer> cb = [q commandBuffer];
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = texT4A;
            rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> en = [cb renderCommandEncoderWithDescriptor:rp];
            [en setRenderPipelineState:psCopy];
            [en setFragmentTexture:texLin atIndex:0];
            [en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [en endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            return cb_ok(cb);
        }, fullBytes * 2.0, "GB/s"));

        /* 9. CPU replaceRegion uploads (Linear BGRA, Tile4 BGRA, Tile4 R8 glyph atlas) */
        results.push_back(bench_loop("upload_2880x1800_lin", warmup, iters, [&]() {
            [texLin replaceRegion:MTLRegionMake2D(0, 0, W, H)
                      mipmapLevel:0
                        withBytes:uploadBGRA.data()
                      bytesPerRow:W * 4];
            return true;
        }, fullBytes, "GB/s"));

        results.push_back(bench_loop("upload_2880x1800_t4", warmup, iters, [&]() {
            [texT4A replaceRegion:MTLRegionMake2D(0, 0, W, H)
                      mipmapLevel:0
                        withBytes:uploadBGRA.data()
                      bytesPerRow:W * 4];
            return true;
        }, fullBytes, "GB/s"));

        results.push_back(bench_loop("r8_512_upload_and_blend", warmup, iters, [&]() {
            [texR8 replaceRegion:MTLRegionMake2D(0, 0, 512, 512)
                     mipmapLevel:0
                       withBytes:uploadR8.data()
                     bytesPerRow:512];
            id<MTLCommandBuffer> cb = [q commandBuffer];
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = texR8Dst;
            rp.colorAttachments[0].loadAction = MTLLoadActionClear;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> en = [cb renderCommandEncoderWithDescriptor:rp];
            [en setRenderPipelineState:psR8];
            [en setFragmentTexture:texR8 atIndex:0];
            [en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [en endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            return cb_ok(cb);
        }));

        /* 10. Compute kernel 16 MiB write bandwidth */
        results.push_back(bench_loop("compute_fill_16mb", warmup, iters, [&]() {
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
            [ce setComputePipelineState:cpsFill];
            [ce setBuffer:compBuf offset:0 atIndex:0];
            [ce dispatchThreads:MTLSizeMake(compCount, 1, 1)
          threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
            [ce endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            return cb_ok(cb);
        }, (double)compCount * 16.0, "GB/s"));

        /* Print summary table */
        NSDictionary *baseline = comparePath ? load_baseline_metrics(comparePath) : nil;
        int regressions = 0;

        printf("NativeXe m4_perf — device: %s | plugin: %s\n",
               dev.name.UTF8String,
               sha256.empty() ? "unknown" : sha256.substr(0, 16).c_str());
        printf("warmup=%d iters=%d | iop_ok=%llu zc_flips=%llu fail=%llu late=%llu\n\n",
               warmup, iters,
               (unsigned long long)read_sysctl_u64("debug.nvaccel_iop_ok"),
               (unsigned long long)read_sysctl_u64("debug.nvaccel_iop_zc_flips"),
               (unsigned long long)read_sysctl_u64("debug.nvaccel_iop_fail"),
               (unsigned long long)read_sysctl_u64("debug.nvaccel_iop_late"));

        printf("%-26s %10s %10s %10s %14s %s\n",
               "Benchmark", "p50", "p95", "max", "Throughput",
               baseline ? "vs Baseline" : "");
        printf("%-26s %10s %10s %10s %14s %s\n",
               "--------------------------", "----------", "----------", "----------",
               "--------------", baseline ? "----------------" : "");

        for (const auto &m : results) {
            char p50s[24], p95s[24], maxs[24], auxs[32];
            if (m.samples <= 0) {
                snprintf(p50s, sizeof(p50s), "FAIL");
                snprintf(p95s, sizeof(p95s), "-");
                snprintf(maxs, sizeof(maxs), "-");
                snprintf(auxs, sizeof(auxs), "-");
            } else {
                snprintf(p50s, sizeof(p50s), "%.1f %s", m.p50, m.unit.c_str());
                snprintf(p95s, sizeof(p95s), "%.1f %s", m.p95, m.unit.c_str());
                snprintf(maxs, sizeof(maxs), "%.1f %s", m.max_v, m.unit.c_str());
                if (!m.aux_unit.empty())
                    snprintf(auxs, sizeof(auxs), "%.2f %s", m.aux_rate, m.aux_unit.c_str());
                else
                    snprintf(auxs, sizeof(auxs), "-");
            }
            char cmp[64] = "";
            if (baseline && m.samples > 0) {
                NSDictionary *b = baseline[[NSString stringWithUTF8String:m.name.c_str()]];
                double bp50 = b ? [b[@"p50"] doubleValue] : 0.0;
                if (bp50 > 0.0) {
                    double pct = ((m.p50 - bp50) / bp50) * 100.0;
                    const char *tag = "OK";
                    if (m.lower_is_better) {
                        if (pct > 10.0) { tag = "REGRESS"; regressions++; }
                        else if (pct < -10.0) tag = "FASTER";
                    } else {
                        if (pct < -10.0) { tag = "REGRESS"; regressions++; }
                        else if (pct > 10.0) tag = "FASTER";
                    }
                    snprintf(cmp, sizeof(cmp), "%+.1f%% [%s]", pct, tag);
                }
            }
            printf("%-26s %10s %10s %10s %14s %s\n",
                   m.name.c_str(), p50s, p95s, maxs, auxs, cmp);
        }

        if (jsonOut && jsonOut[0]) {
            NSString *js = json_from_results(dev, plugin, sha256, warmup, iters, results);
            if (js) {
                NSError *werr = nil;
                if ([js writeToFile:[NSString stringWithUTF8String:jsonOut]
                         atomically:YES
                           encoding:NSUTF8StringEncoding
                              error:&werr]) {
                    printf("\nSaved JSON baseline: %s\n", jsonOut);
                } else {
                    fprintf(stderr, "failed to write %s: %s\n", jsonOut,
                            werr ? werr.localizedDescription.UTF8String : "nil");
                }
            }
        }

        if (baseline && regressions > 0) {
            printf("\nRESULT: %d regression(s) > 10%%\n", regressions);
            return 1;
        }
        printf("\nRESULT: PASS\n");
        return 0;
    }
}
