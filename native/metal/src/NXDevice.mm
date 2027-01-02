// SPDX-License-Identifier: BSD-2-Clause
// NativeXe — NXDevice / NXLibrary / NXFunction / NXComputePipelineState（M1 compute）。

#import "NXMetal.h"

#include "air_to_nir/air_to_nir_cabi.h"

#import <CommonCrypto/CommonDigest.h>
#import <IOKit/IOKitLib.h>
#import <os/log.h>
#include <objc/message.h>
#include <objc/runtime.h>

#include <algorithm>
#include <atomic>
#include <dlfcn.h>
#include <errno.h>
#include <fnmatch.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <map>
#include <sys/mman.h>
#include <sys/sysctl.h>
#include <math.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <vector>

int nx_log_enabled(void)
{
    static int cached = -1;
    if (cached < 0) {
        const char *v = getenv("NX_LOG");
        cached = (v && *v && strcmp(v, "0") != 0) ? 1 : 0;
    }
    return cached;
}

void nx_log_msg(const char *fmt, ...)
{
    if (!nx_log_enabled())
        return;
    va_list ap;
    va_start(ap, fmt);
    fprintf(stderr, "NativeXe: ");
    vfprintf(stderr, fmt, ap);
    fputc('\n', stderr);
    va_end(ap);
}

void nx_oslog_msg(const char *fmt, ...)
{
    char buf[512];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);
    os_log(OS_LOG_DEFAULT, "NativeXe: %{public}s", buf);
}

id nx_fail(NSError **out, NSString *msg)
{
    nx_log_msg("error: %s", msg.UTF8String ?: "?");
    nx_oslog_msg("error: %s", msg.UTF8String ?: "?");
    if (out)
        *out = nx_make_error(msg);
    return nil;
}

static bool nx_accel_armed(mach_port_t accelPort)
{
    int v = 0;
    size_t n = sizeof(v);
    int e1 = 0;
    if (sysctlbyname("debug.xegfx_stage", &v, &n, NULL, 0) == 0) {
        if (v >= 7)
            return true;
    } else {
        e1 = errno;
    }
    v = 0;
    n = sizeof(v);
    int e2 = 0;
    if (sysctlbyname("debug.nvaccelfb", &v, &n, NULL, 0) == 0) {
        if (v != 0)
            return true;
    } else {
        e2 = errno;
    }
    /* Seatbelt GPU 沙盒会拦截 debug.* sysctl (EPERM/EACCES)；
     * 回退检查 NMXAccel 的 IOGLBundleName 属性（仅在 onCountGrewLocked 与 armed 同步设置）。 */
    if (e1 == EPERM || e1 == EACCES || e2 == EPERM || e2 == EACCES) {
        io_service_t svc = (io_service_t)accelPort;
        bool owned = false;
        if (svc == IO_OBJECT_NULL) {
            svc = IOServiceGetMatchingService(kIOMainPortDefault,
                                              IOServiceMatching("NMXAccel"));
            owned = (svc != IO_OBJECT_NULL);
        }
        if (svc != IO_OBJECT_NULL) {
            CFTypeRef prop = IORegistryEntryCreateCFProperty(
                svc, CFSTR("IOGLBundleName"), kCFAllocatorDefault, 0);
            if (owned)
                IOObjectRelease(svc);
            if (prop) {
                CFRelease(prop);
                return true;
            }
        }
    }
    return false;
}

static bool nx_process_allowed(const char *me, mach_port_t accelPort)
{
    /* 进程内加载测试插件时放行（NX_TEST_PLUGIN 由测试 harness 设置）。 */
    if (getenv("NX_TEST_PLUGIN"))
        return true;
    if (!me || !*me)
        return false;
    FILE *f = fopen("/Library/GPUBundles/nvmtl-allow.txt", "r");
    if (!f)
        f = fopen("/Library/Extensions/nvmtl-allow.txt", "r");
    if (!f) {
        int err = errno;
        nx_log_msg("allow-list unreadable (errno=%d): no device for %s", err, me);
        nx_oslog_msg("allow-list unreadable (errno=%d): no device for %s", err, me);
        return false;
    }
    char line[256];
    bool allowed = false;
    const bool armed = nx_accel_armed(accelPort);
    while (fgets(line, sizeof(line), f)) {
        char *nl = strpbrk(line, "\r\n");
        if (nl)
            *nl = '\0';
        char *p = line;
        while (*p == ' ' || *p == '\t')
            p++;
        if (!*p || *p == '#')
            continue;
        bool deny = false;
        if (*p == '-' || *p == '+') {
            deny = (*p == '-');
            p++;
            while (*p == ' ' || *p == '\t')
                p++;
        }
        bool armed_only = false;
        if (*p == '!') {
            armed_only = true;
            p++;
            while (*p == ' ' || *p == '\t')
                p++;
        }
        if (fnmatch(p, me, 0) != 0)
            continue;
        if (deny) {
            allowed = false;
            break;
        }
        if (armed_only && !armed) {
            nx_log_msg("'%s' is armed-only and accelerator is not armed: no device", me);
            nx_oslog_msg("'%s' is armed-only and accelerator is not armed: no device", me);
            allowed = false;
            break;
        }
        allowed = true;
        break;
    }
    fclose(f);
    if (!allowed) {
        nx_log_msg("not allow-listed: no device for %s", me);
        nx_oslog_msg("not allow-listed: no device for %s", me);
    } else {
        nx_oslog_msg("allow-listed: device for %s", me);
    }
    return allowed;
}

@interface MTLIOAccelDevice (NXRegistryID)
- (uint64_t)registryID;
@end

// ---- Pipeline Reflection（供 AppleMetalOpenGLRenderer / RenderBox 等查询 uniform buffer / texture / sampler 绑定槽）----
@interface NXStructMember : NSObject {
@public
    NSString *_name;
    NSUInteger _offset;
    MTLDataType _dataType;
    NSUInteger _argumentIndex;
}
@end

@implementation NXStructMember
+ (BOOL)resolveInstanceMethod:(SEL)sel { return nx_install_catchall_stub(self, sel) || [super resolveInstanceMethod:sel]; }
- (BOOL)isKindOfClass:(Class)aClass { return [super isKindOfClass:aClass] || aClass == [MTLStructMember class]; }
- (NSString *)name { return _name ?: @""; }
- (NSUInteger)offset { return _offset; }
- (MTLDataType)dataType { return _dataType; }
- (NSUInteger)argumentIndex { return _argumentIndex; }
- (MTLStructType *)structType { return nil; }
- (MTLArrayType *)arrayType { return nil; }
- (MTLTextureReferenceType *)textureReferenceType { return nil; }
- (MTLPointerType *)pointerType { return nil; }
@end

@interface NXStructType : NSObject {
@public
    NSArray<NXStructMember *> *_members;
}
@end

@implementation NXStructType
+ (BOOL)resolveInstanceMethod:(SEL)sel { return nx_install_catchall_stub(self, sel) || [super resolveInstanceMethod:sel]; }
- (BOOL)isKindOfClass:(Class)aClass { return [super isKindOfClass:aClass] || aClass == [MTLStructType class] || aClass == [MTLType class]; }
- (MTLDataType)dataType { return MTLDataTypeStruct; }
- (NSArray<MTLStructMember *> *)members { return (NSArray<MTLStructMember *> *)(_members ?: @[]); }
- (MTLStructMember *)memberByName:(NSString *)name
{
    for (NXStructMember *m in _members) {
        if ([m->_name isEqualToString:name])
            return (MTLStructMember *)m;
    }
    return nil;
}
@end

@interface NXArgument : NSObject {
@public
    NSString *_name;
    MTLArgumentType _type;
    MTLArgumentAccess _access;
    NSUInteger _index;
    BOOL _active;
    NSUInteger _arrayLength;
    NSUInteger _bufferAlignment;
    NSUInteger _bufferDataSize;
    MTLDataType _bufferDataType;
    NXStructType *_bufferStructType;
    MTLTextureType _textureType;
    MTLDataType _textureDataType;
    BOOL _isDepthTexture;
}
@end

@implementation NXArgument
+ (BOOL)resolveInstanceMethod:(SEL)sel { return nx_install_catchall_stub(self, sel) || [super resolveInstanceMethod:sel]; }
- (BOOL)isKindOfClass:(Class)aClass { return [super isKindOfClass:aClass] || aClass == [MTLArgument class]; }
- (NSString *)name { return _name ?: @""; }
- (MTLArgumentType)type { return _type; }
- (MTLArgumentAccess)access { return _access; }
- (NSUInteger)index { return _index; }
- (BOOL)isActive { return _active; }
- (BOOL)active { return _active; }
- (BOOL)isUsed { return _active; }
- (BOOL)used { return _active; }
- (BOOL)isArgument { return YES; }
- (NSUInteger)arrayLength { return _arrayLength; }
- (NSUInteger)bufferAlignment { return _bufferAlignment; }
- (NSUInteger)bufferDataSize { return _bufferDataSize; }
- (MTLDataType)bufferDataType { return _bufferDataType; }
- (MTLStructType *)bufferStructType { return (MTLStructType *)_bufferStructType; }
- (MTLPointerType *)bufferPointerType { return nil; }
- (NSUInteger)threadgroupMemoryAlignment { return _bufferAlignment; }
- (NSUInteger)threadgroupMemoryDataSize { return _bufferDataSize; }
- (MTLTextureType)textureType { return _textureType; }
- (MTLDataType)textureDataType { return _textureDataType; }
- (BOOL)isDepthTexture { return _isDepthTexture; }
@end

@interface NXRenderPipelineReflection : NSObject {
@public
    NSArray<NXArgument *> *_vertexArguments;
    NSArray<NXArgument *> *_fragmentArguments;
}
@end

@implementation NXRenderPipelineReflection
+ (BOOL)resolveInstanceMethod:(SEL)sel { return nx_install_catchall_stub(self, sel) || [super resolveInstanceMethod:sel]; }
- (BOOL)isKindOfClass:(Class)aClass { return [super isKindOfClass:aClass] || aClass == [MTLRenderPipelineReflection class]; }
- (NSArray<MTLArgument *> *)vertexArguments { return (NSArray<MTLArgument *> *)(_vertexArguments ?: @[]); }
- (NSArray<MTLArgument *> *)fragmentArguments { return (NSArray<MTLArgument *> *)(_fragmentArguments ?: @[]); }
- (NSArray<id<MTLBinding>> *)vertexBindings { return (NSArray<id<MTLBinding>> *)(_vertexArguments ?: @[]); }
- (NSArray<id<MTLBinding>> *)fragmentBindings { return (NSArray<id<MTLBinding>> *)(_fragmentArguments ?: @[]); }
- (NSArray<MTLArgument *> *)tileArguments { return @[]; }
- (NSArray<id<MTLBinding>> *)tileBindings { return @[]; }
- (NSArray<id<MTLBinding>> *)objectBindings { return @[]; }
- (NSArray<id<MTLBinding>> *)meshBindings { return @[]; }
@end

@interface NXComputePipelineReflection : NSObject {
@public
    NSArray<NXArgument *> *_arguments;
}
@end

@implementation NXComputePipelineReflection
+ (BOOL)resolveInstanceMethod:(SEL)sel { return nx_install_catchall_stub(self, sel) || [super resolveInstanceMethod:sel]; }
- (BOOL)isKindOfClass:(Class)aClass { return [super isKindOfClass:aClass] || aClass == [MTLComputePipelineReflection class]; }
- (NSArray<MTLArgument *> *)arguments { return (NSArray<MTLArgument *> *)(_arguments ?: @[]); }
- (NSArray<id<MTLBinding>> *)bindings { return (NSArray<id<MTLBinding>> *)(_arguments ?: @[]); }
@end

static MTLDataType nx_mtl_data_type_from_air(const char *tn, BOOL isTexture)
{
    if (!tn || !*tn)
        return isTexture ? MTLDataTypeFloat : MTLDataTypeStruct;
    if (isTexture) {
        if (strstr(tn, "<half") || strstr(tn, "half")) return MTLDataTypeHalf;
        if (strstr(tn, "<uint") || strstr(tn, "uint")) return MTLDataTypeUInt;
        if (strstr(tn, "<int")  || strstr(tn, "int"))  return MTLDataTypeInt;
        if (strstr(tn, "<ushort")) return MTLDataTypeUShort;
        if (strstr(tn, "<short"))  return MTLDataTypeShort;
        return MTLDataTypeFloat;
    }
    if (strstr(tn, "float4x4")) return MTLDataTypeFloat4x4;
    if (strstr(tn, "float4x3")) return MTLDataTypeFloat4x3;
    if (strstr(tn, "float3x4")) return MTLDataTypeFloat3x4;
    if (strstr(tn, "float3x3")) return MTLDataTypeFloat3x3;
    if (strstr(tn, "float2x2")) return MTLDataTypeFloat2x2;
    if (strstr(tn, "float4"))   return MTLDataTypeFloat4;
    if (strstr(tn, "float3"))   return MTLDataTypeFloat3;
    if (strstr(tn, "float2"))   return MTLDataTypeFloat2;
    if (strstr(tn, "float"))    return MTLDataTypeFloat;
    if (strstr(tn, "half4"))    return MTLDataTypeHalf4;
    if (strstr(tn, "half3"))    return MTLDataTypeHalf3;
    if (strstr(tn, "half2"))    return MTLDataTypeHalf2;
    if (strstr(tn, "half"))     return MTLDataTypeHalf;
    if (strstr(tn, "uint4"))    return MTLDataTypeUInt4;
    if (strstr(tn, "uint3"))    return MTLDataTypeUInt3;
    if (strstr(tn, "uint2"))    return MTLDataTypeUInt2;
    if (strstr(tn, "uint"))     return MTLDataTypeUInt;
    if (strstr(tn, "int4"))     return MTLDataTypeInt4;
    if (strstr(tn, "int3"))     return MTLDataTypeInt3;
    if (strstr(tn, "int2"))     return MTLDataTypeInt2;
    if (strstr(tn, "int"))      return MTLDataTypeInt;
    if (strstr(tn, "ushort"))   return MTLDataTypeUShort;
    if (strstr(tn, "short"))    return MTLDataTypeShort;
    if (strstr(tn, "uchar"))    return MTLDataTypeUChar;
    if (strstr(tn, "char"))     return MTLDataTypeChar;
    if (strstr(tn, "bool"))     return MTLDataTypeBool;
    return MTLDataTypeStruct;
}

static MTLTextureType nx_mtl_tex_type_from_air(uint32_t dim, uint32_t isArray)
{
    switch (dim) {
    case 1: return isArray ? MTLTextureType1DArray : MTLTextureType1D;
    case 2: return isArray ? MTLTextureType2DArray : MTLTextureType2D;
    case 3: return MTLTextureType3D;
    case 4: return isArray ? MTLTextureTypeCubeArray : MTLTextureTypeCube;
    case 5: return MTLTextureTypeTextureBuffer;
    case 6: return isArray ? MTLTextureType2DMultisampleArray : MTLTextureType2DMultisample;
    default: return MTLTextureType2D;
    }
}

static NSArray<NXArgument *> *nx_build_arguments_for_function(NXFunction *fn)
{
    if (!fn || !fn->_library || !fn->_library->_module)
        return @[];
    size_t memberTotal = 0;
    const size_t n = nx_air_function_arguments(fn->_library->_module, fn->_index,
                                               NULL, 0, NULL, 0, &memberTotal);
    if (n == 0)
        return @[];
    std::vector<nx_air_arg_info> raw(n);
    std::vector<nx_air_struct_member_info> members(memberTotal);
    nx_air_function_arguments(fn->_library->_module, fn->_index,
                              raw.data(), raw.size(),
                              members.empty() ? NULL : members.data(), members.size(),
                              NULL);
    NSMutableArray<NXArgument *> *out = [NSMutableArray arrayWithCapacity:n];
    for (size_t i = 0; i < n; i++) {
        const nx_air_arg_info &a = raw[i];
        NXArgument *obj = [NXArgument new];
        obj->_name = a.name[0] ? [NSString stringWithUTF8String:a.name] : @"";
        obj->_type = (MTLArgumentType)a.kind;
        obj->_access = (MTLArgumentAccess)a.access;
        obj->_index = a.index;
        obj->_active = a.active != 0;
        obj->_arrayLength = a.array_length ? a.array_length : 1;
        obj->_bufferAlignment = a.buffer_align ? a.buffer_align : 1;
        obj->_bufferDataSize = a.buffer_size;
        if (a.kind == NX_AIR_ARG_TEXTURE) {
            obj->_textureType = nx_mtl_tex_type_from_air(a.tex_dim, a.tex_array);
            obj->_textureDataType = nx_mtl_data_type_from_air(a.type_name, YES);
            obj->_isDepthTexture = a.tex_depth != 0;
            obj->_bufferDataType = MTLDataTypeNone;
        } else if (a.kind == NX_AIR_ARG_BUFFER || a.kind == NX_AIR_ARG_THREADGROUP_MEM) {
            obj->_bufferDataType = a.member_count
                ? MTLDataTypeStruct
                : nx_mtl_data_type_from_air(a.type_name, NO);
            if (a.member_count && a.member_start + a.member_count <= members.size()) {
                NSMutableArray<NXStructMember *> *marr = [NSMutableArray arrayWithCapacity:a.member_count];
                for (uint32_t m = 0; m < a.member_count; m++) {
                    const nx_air_struct_member_info &mi = members[a.member_start + m];
                    NXStructMember *sm = [NXStructMember new];
                    sm->_name = mi.name[0] ? [NSString stringWithUTF8String:mi.name] : @"";
                    sm->_offset = mi.offset;
                    sm->_dataType = nx_mtl_data_type_from_air(mi.type_name, NO);
                    sm->_argumentIndex = m;
                    [marr addObject:sm];
                }
                NXStructType *st = [NXStructType new];
                st->_members = marr;
                obj->_bufferStructType = st;
            }
        } else {
            obj->_bufferDataType = MTLDataTypeNone;
        }
        [out addObject:obj];
    }
    return out;
}

@implementation NXDevice

+ (BOOL)resolveInstanceMethod:(SEL)sel
{
    if (nx_install_protocol_stub(self, @protocol(MTLDevice), sel))
        return YES;
    if (nx_install_catchall_stub(self, sel))
        return YES;
    return [super resolveInstanceMethod:sel];
}

+ (void)load
{
    os_log(OS_LOG_DEFAULT, "NativeXe: NXDevice +load (pid %d)", getpid());
}

- (instancetype)initWithAcceleratorPort:(mach_port_t)port
{
    self = [super initWithAcceleratorPort:port];
    if (!self)
        return nil;
    if (!nx_process_allowed(getprogname(), port))
        return nil;
    _accelPort = port;
    nx_devinfo_init_arc130t(&_devinfo);

    char err[256] = {};
    _dev = nx_device_open(NULL, err, sizeof(err));
    if (!_dev) {
        nx_log_msg("initWithAcceleratorPort: backend open failed: %s", err);
        nx_oslog_msg("backend open failed for %s: %s", getprogname() ?: "?", err);
        return nil;
    }
    _urbSizeKb = nx_device_urb_size_kb(_dev);
    nx_log_msg("device ready: Intel Arc 130T (NativeXe), chipset 0x%04x, URB %u KiB",
               0x7d51, _urbSizeKb);
    _execQueue = dispatch_queue_create("org.nativexe.exec", DISPATCH_QUEUE_SERIAL);
    _waitQueue = dispatch_queue_create("org.nativexe.wait", DISPATCH_QUEUE_SERIAL);
    dispatch_queue_set_specific(_execQueue, (__bridge void *)_execQueue, (__bridge void *)_execQueue, NULL);
    dispatch_queue_set_specific(_waitQueue, (__bridge void *)_waitQueue, (__bridge void *)_waitQueue, NULL);
    for (uint32_t s = 0; s < NX_RENDER_SCRATCH_SLOTS; s++)
        _renderSlotFree[s] = dispatch_semaphore_create(1);
    for (uint32_t s = 0; s < NX_COMPUTE_SCRATCH_SLOTS; s++)
        _computeSlotFree[s] = dispatch_semaphore_create(1);
    _defaultMocs = nx_mocs_default(&_devinfo);
    // Hardware timeline syncobj wait is enabled by default (XeGfx.kext _idr_preload
    // preemption_level 1 panic is fixed in M4 Track 1); set NX_USE_TIMELINE=0 to fall back to GEM_WAIT.
    const char *useTl = getenv("NX_USE_TIMELINE");
    if ((!useTl || strcmp(useTl, "0") != 0) && nx_device_has_timeline(_dev)) {
        char terr[128] = {};
        _renderTimeline = nx_timeline_create(_dev, 0, terr, sizeof(terr));
        if (!_renderTimeline)
            nx_oslog_msg("timeline syncobj unavailable (%s), using GEM_WAIT", terr);
    }
    _clearPipelineCacheLock = OS_UNFAIR_LOCK_INIT;
    _rtSurfCacheLock = OS_UNFAIR_LOCK_INIT;
    _shmSurfCacheLock = OS_UNFAIR_LOCK_INIT;
    // Metal validates descriptors against the inherited limit table.
    if ([MTLIOAccelDevice instancesRespondToSelector:@selector(initLimits)])
        [super initLimits];
    return self;
}

- (void)nx_drainWaitQueue
{
    if (_waitQueue && dispatch_get_specific((__bridge void *)_waitQueue) != (__bridge void *)_waitQueue)
        dispatch_sync(_waitQueue, ^{});
}

- (void)nx_drainAllQueues
{
    if (_execQueue && dispatch_get_specific((__bridge void *)_execQueue) != (__bridge void *)_execQueue)
        dispatch_sync(_execQueue, ^{});
    [self nx_drainWaitQueue];
}

- (void)dealloc
{
    if (_execQueue)
        dispatch_sync(_execQueue, ^{});
    if (_waitQueue)
        dispatch_sync(_waitQueue, ^{});
    _copyPipeline = nil;
    _snapshotCache = nil;
    NSMutableArray *oldSurf = nil;
    os_unfair_lock_lock(&_rtSurfCacheLock);
    oldSurf = _rtSurfCache;
    _rtSurfCache = nil;
    _rtSurfCacheBytes = 0;
    os_unfair_lock_unlock(&_rtSurfCacheLock);
    oldSurf = nil;
    NSMutableArray *oldShm = nil;
    nx_bo *freeBOs[NX_SHM_FREE_MAX] = {};
    size_t nFree = 0;
    os_unfair_lock_lock(&_shmSurfCacheLock);
    oldShm = _shmSurfCache;
    _shmSurfCache = nil;
    _shmSurfCacheBytes = 0;
    nFree = _shmFreeCount <= NX_SHM_FREE_MAX ? _shmFreeCount : NX_SHM_FREE_MAX;
    for (size_t i = 0; i < nFree; i++) {
        freeBOs[i] = _shmFreeBOs[i];
        _shmFreeBOs[i] = NULL;
    }
    _shmFreeCount = 0;
    _shmFreeBytes = 0;
    os_unfair_lock_unlock(&_shmSurfCacheLock);
    oldShm = nil;
    for (size_t i = 0; i < nFree; i++) {
        if (freeBOs[i] && _dev)
            nx_bo_free(_dev, freeBOs[i]);
    }
    for (uint32_t s = 0; s < NX_RENDER_SCRATCH_SLOTS; s++) {
        if (_renderCmdBuf[s]) {
            nx_cmd_destroy(_renderCmdBuf[s]);
            _renderCmdBuf[s] = NULL;
        }
        if (_renderBatchBO[s] && _dev) {
            nx_bo_free(_dev, _renderBatchBO[s]);
            _renderBatchBO[s] = NULL;
        }
        if (_renderStateBO[s] && _dev) {
            nx_bo_free(_dev, _renderStateBO[s]);
            _renderStateBO[s] = NULL;
            _renderStateMap[s] = NULL;
        }
    }
    if (_computeCmdBuf) {
        nx_cmd_destroy(_computeCmdBuf);
        _computeCmdBuf = NULL;
    }
    for (uint32_t s = 0; s < NX_COMPUTE_SCRATCH_SLOTS; s++) {
        if (_computeBatchBO[s] && _dev) {
            nx_bo_free(_dev, _computeBatchBO[s]);
            _computeBatchBO[s] = NULL;
        }
        if (_computeBytesBO[s] && _dev) {
            nx_bo_free(_dev, _computeBytesBO[s]);
            _computeBytesBO[s] = NULL;
            _computeBytesMap[s] = NULL;
        }
        if (_computeTableBO[s] && _dev) {
            nx_bo_free(_dev, _computeTableBO[s]);
            _computeTableBO[s] = NULL;
            _computeTableMap[s] = NULL;
        }
        if (_computeStateBO[s] && _dev) {
            nx_bo_free(_dev, _computeStateBO[s]);
            _computeStateBO[s] = NULL;
            _computeStateMap[s] = NULL;
        }
    }
    if (_renderTimeline && _dev) {
        nx_timeline_destroy(_dev, _renderTimeline);
        _renderTimeline = NULL;
    }
    if (_dev)
        nx_device_close(_dev);
    _dev = NULL;
}

- (NXTexture *)nx_snapshotTextureForFormat:(MTLPixelFormat)fmt
                                     width:(NSUInteger)width
                                    height:(NSUInteger)height
                                    levels:(NSUInteger)levels
{
    if (!_snapshotCache)
        _snapshotCache = [NSMutableArray new];
    for (NSUInteger i = 0; i < _snapshotCache.count; i++) {
        NXTexture *t = _snapshotCache[i];
        if (t->_pixelFormat == fmt && t->_width == width && t->_height == height &&
            t.mipmapLevelCount == levels) {
            if (i > 0) {
                [_snapshotCache removeObjectAtIndex:i];
                [_snapshotCache insertObject:t atIndex:0];
            }
            return t;
        }
    }
    MTLTextureDescriptor *desc = nil;
    if (levels > 1) {
        desc = [[MTLTextureDescriptor alloc] init];
        desc.textureType = MTLTextureType2D;
        desc.pixelFormat = fmt;
        desc.width = width;
        desc.height = height;
        desc.depth = 1;
        desc.mipmapLevelCount = levels;
        desc.sampleCount = 1;
        desc.arrayLength = 1;
        desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        desc.storageMode = MTLStorageModeShared;
    } else {
        desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                  width:width
                                                                 height:height
                                                              mipmapped:NO];
        desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        if (fmt != MTLPixelFormatRG16Uint)
            desc.storageMode = MTLStorageModePrivate;
    }
    NXTexture *t = [[NXTexture alloc] initWithDevice:self descriptor:desc zeroFill:NO];
    if (!t)
        return nil;
    if (_snapshotCache.count >= 32)
        [_snapshotCache removeLastObject];
    [_snapshotCache insertObject:t atIndex:0];
    return t;
}

- (BOOL)nx_ensureRenderScratchSlot:(uint32_t)slot batchBytes:(size_t)batchBytes error:(NSError **)err
{
    if (slot >= NX_RENDER_SCRATCH_SLOTS) {
        nx_fail(err, @"NativeXe: invalid render scratch slot");
        return NO;
    }
    char berr[256] = {};
    if (!_renderStateBO[slot]) {
        _renderStateBO[slot] = nx_bo_alloc(_dev, (size_t)NX_RENDER_STATE_SLICES * NX_CMD_RENDER_SLICE_STRIDE,
                                           berr, sizeof(berr));
        if (!_renderStateBO[slot]) {
            nx_fail(err, [NSString stringWithFormat:@"NativeXe: state pool BO alloc: %s", berr]);
            return NO;
        }
        _renderStateMap[slot] = nx_bo_map(_renderStateBO[slot]);
        if (!_renderStateMap[slot]) {
            nx_bo_free(_dev, _renderStateBO[slot]);
            _renderStateBO[slot] = NULL;
            nx_fail(err, @"NativeXe: state pool BO map failed");
            return NO;
        }
    }
    const size_t wantBatch = batchBytes > (128u << 10) ? ((batchBytes + 4095u) & ~(size_t)4095u) : (128u << 10);
    if (!_renderBatchBO[slot] || nx_bo_size(_renderBatchBO[slot]) < wantBatch) {
        nx_bo *nb = nx_bo_alloc(_dev, wantBatch, berr, sizeof(berr));
        if (!nb) {
            nx_fail(err, [NSString stringWithFormat:@"NativeXe: batch pool BO alloc: %s", berr]);
            return NO;
        }
        if (!nx_bo_map(nb)) {
            nx_bo_free(_dev, nb);
            nx_fail(err, @"NativeXe: batch pool BO map failed");
            return NO;
        }
        if (_renderBatchBO[slot])
            nx_bo_free(_dev, _renderBatchBO[slot]);
        _renderBatchBO[slot] = nb;
    }
    return YES;
}

- (BOOL)nx_ensureComputeScratchSlot:(uint32_t)slot
                          needState:(BOOL)needState
                          needTable:(BOOL)needTable
                          needBytes:(BOOL)needBytes
                         batchBytes:(size_t)batchBytes
                              error:(NSError **)err
{
    if (!_dev || slot >= NX_COMPUTE_SCRATCH_SLOTS) {
        nx_fail(err, @"NativeXe: no backend device");
        return NO;
    }
    char berr[256] = {};
    auto ensure_bo = [&](nx_bo **slotBO, void **slotMap, size_t size, const char *what) -> BOOL {
        if (*slotBO && nx_bo_size(*slotBO) >= size && (!slotMap || *slotMap))
            return YES;
        nx_bo *nb = nx_bo_alloc(_dev, size, berr, sizeof(berr));
        if (!nb) {
            nx_fail(err, [NSString stringWithFormat:@"NativeXe: compute %s BO alloc: %s", what, berr]);
            return NO;
        }
        void *mp = nx_bo_map(nb);
        if (!mp) {
            nx_bo_free(_dev, nb);
            nx_fail(err, [NSString stringWithFormat:@"NativeXe: compute %s BO map failed", what]);
            return NO;
        }
        if (*slotBO)
            nx_bo_free(_dev, *slotBO);
        *slotBO = nb;
        if (slotMap)
            *slotMap = mp;
        return YES;
    };
    if (needState && !ensure_bo(&_computeStateBO[slot], &_computeStateMap[slot], NX_CMD_STATE_MEM_SIZE, "state"))
        return NO;
    if (needTable && !ensure_bo(&_computeTableBO[slot], &_computeTableMap[slot], 32768u, "table"))
        return NO;
    if (needBytes && !ensure_bo(&_computeBytesBO[slot], &_computeBytesMap[slot], 65536u, "bytes"))
        return NO;
    if (batchBytes > 0) {
        const size_t wantBatch = batchBytes > 16384u ? ((batchBytes + 4095u) & ~(size_t)4095u) : 16384u;
        if (!ensure_bo(&_computeBatchBO[slot], NULL, wantBatch, "batch"))
            return NO;
    }
    if (!_computeCmdBuf) {
        _computeCmdBuf = nx_cmd_create(256);
        if (!_computeCmdBuf) {
            nx_fail(err, @"NativeXe: nx_cmd_create failed");
            return NO;
        }
    }
    return YES;
}

- (NXRenderPipelineState *)nx_copyPipelineWithError:(NSError **)err
{
    if (_copyPipeline)
        return _copyPipeline;
    static NSString *const kCopySrc =
        @"#include <metal_stdlib>\n"
         "using namespace metal;\n"
         "struct NxCopyOut { float4 pos [[position]]; };\n"
         "vertex NxCopyOut nx_copy_vs(uint vid [[vertex_id]]) {\n"
         "    float2 p = float2((vid == 1) ? 3.0 : -1.0, (vid == 2) ? 3.0 : -1.0);\n"
         "    NxCopyOut o; o.pos = float4(p, 0.0, 1.0); return o;\n"
         "}\n"
         "fragment float4 nx_copy_fs(NxCopyOut in [[stage_in]], texture2d<float> t [[texture(0)]]) {\n"
         "    return t.read(uint2(in.pos.xy));\n"
         "}\n";
    NSError *e = nil;
    id<MTLLibrary> lib = [self newLibraryWithSource:kCopySrc options:nil error:&e];
    if (!lib)
        return nx_fail(err, [NSString stringWithFormat:@"NativeXe: copy shader compile failed: %@",
                             e ? e.localizedDescription : @"?"]);
    id<MTLFunction> vf = [lib newFunctionWithName:@"nx_copy_vs"];
    id<MTLFunction> ff = [lib newFunctionWithName:@"nx_copy_fs"];
    if (![vf isKindOfClass:[NXFunction class]] || ![ff isKindOfClass:[NXFunction class]])
        return nx_fail(err, @"NativeXe: copy library missing entry points");
    MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
    desc.vertexFunction = vf;
    desc.fragmentFunction = ff;
    desc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    id<MTLRenderPipelineState> state = [self newRenderPipelineStateWithDescriptor:desc error:err];
    if (!state)
        return nil;
    NXRenderPipelineState *ps = (NXRenderPipelineState *)state;
    ps->_label = @"NativeXe snapshot copy";
    _copyPipeline = ps;
    return ps;
}

- (NXRenderPipelineState *)nx_resolvePipelineWithSampleCount:(NSUInteger)sampleCount
                                                 colorFormat:(MTLPixelFormat)colorFormat
                                                       error:(NSError **)err
{
    if (sampleCount != 2 && sampleCount != 4)
        return nx_fail(err, @"NativeXe: unsupported MSAA resolve sample count");
    if (!nx_mtl_format_renderable(colorFormat))
        return nx_fail(err, @"NativeXe: unsupported MSAA resolve color format");
    if (!_resolvePipelines)
        _resolvePipelines = [NSMutableDictionary new];
    NSNumber *key = @(((uint64_t)sampleCount << 32) | (uint64_t)colorFormat);
    NXRenderPipelineState *cached = _resolvePipelines[key];
    if (cached)
        return cached;
    NSString *src = [NSString stringWithFormat:
        @"#include <metal_stdlib>\n"
         "using namespace metal;\n"
         "struct NxResOut { float4 pos [[position]]; };\n"
         "vertex NxResOut nx_res_vs(uint vid [[vertex_id]]) {\n"
         "    float2 p = float2((vid == 1) ? 3.0 : -1.0, (vid == 2) ? 3.0 : -1.0);\n"
         "    NxResOut o; o.pos = float4(p, 0.0, 1.0); return o;\n"
         "}\n"
         "fragment float4 nx_res_fs(NxResOut in [[stage_in]], texture2d_ms<float> t [[texture(0)]]) {\n"
         "    uint2 coord = uint2(in.pos.xy);\n"
         "    float4 acc = float4(0.0);\n"
         "    for (uint s = 0; s < %luu; s++)\n"
         "        acc += t.read(coord, s);\n"
         "    return acc * (1.0 / %lu.0);\n"
         "}\n", (unsigned long)sampleCount, (unsigned long)sampleCount];
    NSError *e = nil;
    id<MTLLibrary> lib = [self newLibraryWithSource:src options:nil error:&e];
    if (!lib)
        return nx_fail(err, [NSString stringWithFormat:@"NativeXe: MSAA resolve shader compile failed: %@",
                             e ? e.localizedDescription : @"?"]);
    id<MTLFunction> vf = [lib newFunctionWithName:@"nx_res_vs"];
    id<MTLFunction> ff = [lib newFunctionWithName:@"nx_res_fs"];
    if (![vf isKindOfClass:[NXFunction class]] || ![ff isKindOfClass:[NXFunction class]])
        return nx_fail(err, @"NativeXe: MSAA resolve library missing entry points");
    MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
    desc.vertexFunction = vf;
    desc.fragmentFunction = ff;
    desc.colorAttachments[0].pixelFormat = colorFormat;
    id<MTLRenderPipelineState> state = [self newRenderPipelineStateWithDescriptor:desc error:err];
    if (!state)
        return nil;
    NXRenderPipelineState *ps = (NXRenderPipelineState *)state;
    ps->_label = [NSString stringWithFormat:@"NativeXe MSAA x%lu resolve", (unsigned long)sampleCount];
    _resolvePipelines[key] = ps;
    return ps;
}

- (NXTexture *)nx_dsResolveDummyTextureWithWidth:(NSUInteger)width
                                          height:(NSUInteger)height
{
    if (!width || !height)
        return nil;
    if (!_dsResolveDummyTextures)
        _dsResolveDummyTextures = [NSMutableDictionary new];
    NSNumber *key = @(((uint64_t)width << 32) | (uint64_t)height);
    NXTexture *cached = _dsResolveDummyTextures[key];
    if (cached)
        return cached;
    if (_dsResolveDummyTextures.count >= 4)
        [_dsResolveDummyTextures removeAllObjects];
    MTLTextureDescriptor *dd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                  width:width
                                                                                 height:height
                                                                              mipmapped:NO];
    dd.storageMode = MTLStorageModePrivate;
    dd.usage = MTLTextureUsageRenderTarget;
    NXTexture *tex = [[NXTexture alloc] initWithDevice:self descriptor:dd zeroFill:NO];
    if (!tex)
        return nil;
    _dsResolveDummyTextures[key] = tex;
    return tex;
}

- (NXRenderPipelineState *)nx_depthStencilResolvePipelineWithSampleCount:(NSUInteger)sampleCount
                                                             depthFormat:(MTLPixelFormat)depthFormat
                                                             depthFilter:(NSUInteger)depthFilter
                                                           stencilFormat:(MTLPixelFormat)stencilFormat
                                                           stencilFilter:(NSUInteger)stencilFilter
                                                     sampleDepthForIndex:(BOOL)sampleDepthForIndex
                                                                   error:(NSError **)err
{
    if (sampleCount != 2 && sampleCount != 4)
        return nx_fail(err, @"NativeXe: unsupported D/S MSAA resolve sample count");
    const bool doDepth = (depthFormat != MTLPixelFormatInvalid);
    const bool doStencil = (stencilFormat != MTLPixelFormatInvalid);
    if (!doDepth && !doStencil)
        return nx_fail(err, @"NativeXe: D/S MSAA resolve has no attachment format");
    if (depthFilter > MTLMultisampleDepthResolveFilterMax)
        depthFilter = MTLMultisampleDepthResolveFilterSample0;
    if (stencilFilter > MTLMultisampleStencilResolveFilterDepthResolvedSample)
        stencilFilter = MTLMultisampleStencilResolveFilterSample0;
    const bool needDepthTexForStencil = doStencil && !doDepth &&
        stencilFilter == MTLMultisampleStencilResolveFilterDepthResolvedSample &&
        sampleDepthForIndex && depthFilter != MTLMultisampleDepthResolveFilterSample0;
    if (!_dsResolvePipelines)
        _dsResolvePipelines = [NSMutableDictionary new];
    const uint64_t k = ((uint64_t)(sampleCount & 0x7u) << 32) |
                       ((uint64_t)(depthFormat & 0x3FFu) << 20) |
                       ((uint64_t)(stencilFormat & 0x3FFu) << 10) |
                       ((uint64_t)(depthFilter & 0x3u) << 4) |
                       ((uint64_t)(stencilFilter & 0x3u) << 1) |
                       (needDepthTexForStencil ? 1ull : 0ull);
    NSNumber *key = @(k);
    NXRenderPipelineState *cached = _dsResolvePipelines[key];
    if (cached)
        return cached;

    NSString *src = nil;
    if (doDepth && doStencil) {
        const char *cmp = (depthFilter == MTLMultisampleDepthResolveFilterMin) ? "v < d"
                        : (depthFilter == MTLMultisampleDepthResolveFilterMax) ? "v > d" : "false";
        const char *pickStencil = (stencilFilter == MTLMultisampleStencilResolveFilterDepthResolvedSample &&
                                   depthFilter != MTLMultisampleDepthResolveFilterSample0)
                                ? "best" : "0u";
        src = [NSString stringWithFormat:
            @"#include <metal_stdlib>\n"
             "using namespace metal;\n"
             "struct NxDResV { float4 pos [[position]]; };\n"
             "struct NxDResF { float depth [[depth(any)]]; uint stencil [[stencil]]; };\n"
             "vertex NxDResV nx_dsres_vs(uint vid [[vertex_id]]) {\n"
             "    float2 p = float2((vid == 1) ? 3.0 : -1.0, (vid == 2) ? 3.0 : -1.0);\n"
             "    NxDResV o; o.pos = float4(p, 0.0, 1.0); return o;\n"
             "}\n"
             "fragment NxDResF nx_dsres_fs(NxDResV in [[stage_in]],\n"
             "                             texture2d_ms<float> td [[texture(0)]],\n"
             "                             texture2d_ms<uint> ts [[texture(1)]]) {\n"
             "    uint2 coord = uint2(in.pos.xy);\n"
             "    float d = td.read(coord, 0u).x;\n"
             "    uint best = 0u;\n"
             "    for (uint s = 1u; s < %luu; s++) {\n"
             "        float v = td.read(coord, s).x;\n"
             "        if (%s) { d = v; best = s; }\n"
             "    }\n"
             "    NxDResF o;\n"
             "    o.depth = d;\n"
             "    o.stencil = ts.read(coord, %s).x;\n"
             "    return o;\n"
             "}\n", (unsigned long)sampleCount, cmp, pickStencil];
    } else if (doDepth) {
        const char *cmp = (depthFilter == MTLMultisampleDepthResolveFilterMin) ? "v < d"
                        : (depthFilter == MTLMultisampleDepthResolveFilterMax) ? "v > d" : "false";
        src = [NSString stringWithFormat:
            @"#include <metal_stdlib>\n"
             "using namespace metal;\n"
             "struct NxDResV { float4 pos [[position]]; };\n"
             "struct NxDResF { float depth [[depth(any)]]; };\n"
             "vertex NxDResV nx_dsres_vs(uint vid [[vertex_id]]) {\n"
             "    float2 p = float2((vid == 1) ? 3.0 : -1.0, (vid == 2) ? 3.0 : -1.0);\n"
             "    NxDResV o; o.pos = float4(p, 0.0, 1.0); return o;\n"
             "}\n"
             "fragment NxDResF nx_dsres_fs(NxDResV in [[stage_in]],\n"
             "                             texture2d_ms<float> td [[texture(0)]]) {\n"
             "    uint2 coord = uint2(in.pos.xy);\n"
             "    float d = td.read(coord, 0u).x;\n"
             "    for (uint s = 1u; s < %luu; s++) {\n"
             "        float v = td.read(coord, s).x;\n"
             "        if (%s) d = v;\n"
             "    }\n"
             "    NxDResF o; o.depth = d; return o;\n"
             "}\n", (unsigned long)sampleCount, cmp];
    } else if (needDepthTexForStencil) {
        const char *cmp = (depthFilter == MTLMultisampleDepthResolveFilterMin) ? "v < d" : "v > d";
        src = [NSString stringWithFormat:
            @"#include <metal_stdlib>\n"
             "using namespace metal;\n"
             "struct NxDResV { float4 pos [[position]]; };\n"
             "struct NxDResF { uint stencil [[stencil]]; };\n"
             "vertex NxDResV nx_dsres_vs(uint vid [[vertex_id]]) {\n"
             "    float2 p = float2((vid == 1) ? 3.0 : -1.0, (vid == 2) ? 3.0 : -1.0);\n"
             "    NxDResV o; o.pos = float4(p, 0.0, 1.0); return o;\n"
             "}\n"
             "fragment NxDResF nx_dsres_fs(NxDResV in [[stage_in]],\n"
             "                             texture2d_ms<uint> ts [[texture(0)]],\n"
             "                             texture2d_ms<float> td [[texture(1)]]) {\n"
             "    uint2 coord = uint2(in.pos.xy);\n"
             "    float d = td.read(coord, 0u).x;\n"
             "    uint best = 0u;\n"
             "    for (uint s = 1u; s < %luu; s++) {\n"
             "        float v = td.read(coord, s).x;\n"
             "        if (%s) { d = v; best = s; }\n"
             "    }\n"
             "    NxDResF o; o.stencil = ts.read(coord, best).x; return o;\n"
             "}\n", (unsigned long)sampleCount, cmp];
    } else {
        src = @"#include <metal_stdlib>\n"
               "using namespace metal;\n"
               "struct NxDResV { float4 pos [[position]]; };\n"
               "struct NxDResF { uint stencil [[stencil]]; };\n"
               "vertex NxDResV nx_dsres_vs(uint vid [[vertex_id]]) {\n"
               "    float2 p = float2((vid == 1) ? 3.0 : -1.0, (vid == 2) ? 3.0 : -1.0);\n"
               "    NxDResV o; o.pos = float4(p, 0.0, 1.0); return o;\n"
               "}\n"
               "fragment NxDResF nx_dsres_fs(NxDResV in [[stage_in]],\n"
               "                             texture2d_ms<uint> ts [[texture(0)]]) {\n"
               "    uint2 coord = uint2(in.pos.xy);\n"
               "    NxDResF o; o.stencil = ts.read(coord, 0u).x; return o;\n"
               "}\n";
    }
    NSError *e = nil;
    id<MTLLibrary> lib = [self newLibraryWithSource:src options:nil error:&e];
    if (!lib)
        return nx_fail(err, [NSString stringWithFormat:@"NativeXe: D/S MSAA resolve shader compile failed: %@",
                             e ? e.localizedDescription : @"?"]);
    id<MTLFunction> vf = [lib newFunctionWithName:@"nx_dsres_vs"];
    id<MTLFunction> ff = [lib newFunctionWithName:@"nx_dsres_fs"];
    if (![vf isKindOfClass:[NXFunction class]] || ![ff isKindOfClass:[NXFunction class]])
        return nx_fail(err, @"NativeXe: D/S MSAA resolve library missing entry points");
    MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
    desc.vertexFunction = vf;
    desc.fragmentFunction = ff;
    desc.colorAttachments[0].pixelFormat = MTLPixelFormatInvalid;
    desc.depthAttachmentPixelFormat = doDepth ? depthFormat : MTLPixelFormatInvalid;
    desc.stencilAttachmentPixelFormat = doStencil ? stencilFormat : MTLPixelFormatInvalid;
    id<MTLRenderPipelineState> state = [self newRenderPipelineStateWithDescriptor:desc error:err];
    if (!state)
        return nil;
    NXRenderPipelineState *ps = (NXRenderPipelineState *)state;
    ps->_label = [NSString stringWithFormat:@"NativeXe D/S MSAA x%lu resolve", (unsigned long)sampleCount];
    _dsResolvePipelines[key] = ps;
    return ps;
}

- (NSString *)name { return @"Intel Arc 130T (NativeXe)"; }
- (NSString *)vendorName { return @"Intel"; }
- (NSUInteger)gpuCoreCount { return _devinfo.xe_cores ? (NSUInteger)_devinfo.xe_cores : 8; }
- (uint64_t)registryID
{
    uint64_t rid = [super registryID];
    if (!rid && _accelPort)
        IORegistryEntryGetRegistryEntryID(_accelPort, &rid);
    return rid;
}
- (BOOL)isLowPower { return NO; }
- (BOOL)isHeadless { return NO; }
- (BOOL)hasUnifiedMemory { return YES; }
- (uint64_t)recommendedMaxWorkingSetSize { return (uint64_t)8 << 30; }
- (NSUInteger)maxBufferLength { return (NSUInteger)1 << 32; }
- (MTLSize)maxThreadsPerThreadgroup { return MTLSizeMake(1024, 1024, 64); }
- (MTLReadWriteTextureTier)readWriteTextureSupport { return MTLReadWriteTextureTier1; }
- (MTLArgumentBuffersTier)argumentBuffersSupport { return MTLArgumentBuffersTier1; }
- (BOOL)isDepth24Stencil8PixelFormatSupported { return YES; }
- (BOOL)isRemovable { return NO; }

- (BOOL)supportsTextureSampleCount:(NSUInteger)sampleCount { return sampleCount == 1 || sampleCount == 2 || sampleCount == 4; }
- (BOOL)supportsSampleCount:(NSUInteger)sampleCount { return sampleCount == 1 || sampleCount == 2 || sampleCount == 4; }

- (BOOL)supportsFamily:(MTLGPUFamily)gpuFamily
{
    switch (gpuFamily) {
    case MTLGPUFamilyCommon1:
    case MTLGPUFamilyCommon2:
    case MTLGPUFamilyCommon3:
    case MTLGPUFamilyMac2:
        return YES;
    default:
        return NO;
    }
}

- (BOOL)supportsFeatureSet:(MTLFeatureSet)featureSet
{
    return featureSet <= MTLFeatureSet_macOS_GPUFamily1_v4;
}

- (id<MTLCommandQueue>)newCommandQueue
{
    NXCommandQueue *q = [NXCommandQueue new];
    q->_device = self;
    return q;
}

- (id<MTLCommandQueue>)newCommandQueueWithMaxCommandBufferCount:(NSUInteger)maxCount
{
    (void)maxCount;
    return [self newCommandQueue];
}

- (id<MTLCommandQueue>)newCommandQueueWithDescriptor:(MTLCommandQueueDescriptor *)descriptor
{
    (void)descriptor;
    return [self newCommandQueue];
}

- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options
{
    if (!_dev || length == 0)
        return nil;
    return [[NXBuffer alloc] initWithDevice:self length:length options:options];
}

- (id<MTLBuffer>)newBufferWithBytes:(const void *)pointer length:(NSUInteger)length
                            options:(MTLResourceOptions)options
{
    id<MTLBuffer> b = [self newBufferWithLength:length options:options];
    if (b && pointer)
        memcpy([b contents], pointer, length);
    return b;
}

static bool nx_nocopy_userptr_enabled(void)
{
    static std::atomic<uint64_t> last_chk{0};
    static std::atomic<int> enabled{1};
    const uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t prev = last_chk.load(std::memory_order_relaxed);
    if (now - prev > 1000000000ull &&
        last_chk.compare_exchange_strong(prev, now, std::memory_order_relaxed)) {
        enabled.store(access("/Library/XeGfx/nonocopyup", F_OK) != 0 ? 1 : 0, std::memory_order_relaxed);
    }
    return enabled.load(std::memory_order_relaxed) != 0;
}

enum NxVmRangeKind {
    NX_VM_RANGE_FALLBACK = 0,
    NX_VM_RANGE_READONLY = 1,
    NX_VM_RANGE_WRITABLE_ANON = 2,
};

static NxVmRangeKind nx_classify_vm_range(void *pointer, size_t pageSize)
{
    mach_vm_address_t cur = (mach_vm_address_t)(uintptr_t)pointer;
    const mach_vm_address_t end = cur + (mach_vm_size_t)pageSize;
    if (end <= cur)
        return NX_VM_RANGE_FALLBACK;
    bool anyWritable = false;
    bool allWritableAnon = true;
    bool allReadOnlyPrivateFile = true;
    while (cur < end) {
        mach_vm_address_t raddr = cur;
        mach_vm_size_t rsize = 0;
        natural_t depth = 1;
        vm_region_submap_info_data_64_t info{};
        mach_msg_type_number_t count = VM_REGION_SUBMAP_INFO_COUNT_64;
        kern_return_t kr = mach_vm_region_recurse(mach_task_self(), &raddr, &rsize, &depth,
                                                  (vm_region_recurse_info_t)&info, &count);
        if (kr != KERN_SUCCESS || rsize == 0 || raddr > cur)
            return NX_VM_RANGE_FALLBACK;
        if (!(info.protection & VM_PROT_READ))
            return NX_VM_RANGE_FALLBACK;
        const bool writable = (info.protection & VM_PROT_WRITE) != 0;
        if (writable)
            anyWritable = true;
        if (!writable || info.external_pager != 0 ||
            info.share_mode == SM_COW || info.share_mode == SM_EMPTY) {
            allWritableAnon = false;
        }
        /* 仅私有/COW 只读文件映射（静态壁纸/.car 资源）才可标为不可变；
         * 跨进程共享内存（如 CABackingStore/CARenderImage）在 WindowServer 侧通常为
         * VM_PROT_READ + SM_SHARED/SM_TRUESHARED/SM_SHARED_ALIAS 或匿名对象（external_pager==0），
         * 客户端进程仍在持续写入，必须保持 _hostImmutable=NO 以按帧同步最新像素。 */
        if (writable || info.external_pager == 0 ||
            (info.share_mode != SM_PRIVATE && info.share_mode != SM_COW)) {
            allReadOnlyPrivateFile = false;
        }
        const mach_vm_address_t next = raddr + rsize;
        if (next <= cur)
            return NX_VM_RANGE_FALLBACK;
        cur = next;
    }
    if (!anyWritable)
        return allReadOnlyPrivateFile ? NX_VM_RANGE_READONLY : NX_VM_RANGE_FALLBACK;
    return allWritableAnon ? NX_VM_RANGE_WRITABLE_ANON : NX_VM_RANGE_FALLBACK;
}

- (id<MTLBuffer>)newBufferWithBytesNoCopy:(void *)pointer length:(NSUInteger)length
                                  options:(MTLResourceOptions)options
                              deallocator:(void (^)(void *, NSUInteger))deallocator
{
    if (!_dev || length == 0)
        return nil;
    // 主线 1 已根治 GEM_USERPTR 的 pmap_recycle_page；但 WindowServer 会对只读 mmap 资产
    // （VM_PROT_READ 无写权限）调用 newBufferWithBytesNoCopy:，若直接走可写 GEM_USERPTR
    // 会在 EXECBUFFER2 时触发 xg_vm_x_hold_user prepare 0x2 (KERN_PROTECTION_FAILURE / EFAULT)。
    // 用 mach_vm_region_recurse 分类：
    //   1. 可写匿名页对齐区 -> GEM_USERPTR 零拷贝（0 memcpy / 0 memcmp，支持 /Library/XeGfx/nonocopyup 热关）；
    //   2. 纯只读区（!VM_PROT_WRITE）-> 一次性拷贝到 WB BO 并标 _hostImmutable=YES（0 memcmp）；
    //   3. 其他（非对齐/COW/external_pager）-> WB 映射 staging BO（比旧 WC 快 ~100x）。
    const bool pageAligned = pointer && (((uintptr_t)pointer & 4095u) == 0);
    const size_t pageSize = ((size_t)length + 4095u) & ~(size_t)4095u;
    const NxVmRangeKind vmKind = (pageAligned && pageSize >= (size_t)length)
        ? nx_classify_vm_range(pointer, pageSize) : NX_VM_RANGE_FALLBACK;

    if (vmKind == NX_VM_RANGE_WRITABLE_ANON && nx_nocopy_userptr_enabled()) {
        const size_t npages = pageSize / 4096u;
        char svec[256];
        char *vec = npages <= sizeof(svec) ? svec : (char *)calloc(npages, 1);
        if (vec) {
            const int mc = mincore(pointer, pageSize, vec);
            if (vec != svec)
                free(vec);
            if (mc == 0) {
                char uerr[256] = {};
                nx_bo *ubo = nx_bo_import_host(_dev, pointer, pageSize, uerr, sizeof(uerr));
                if (ubo) {
                    NXBuffer *b = [NXBuffer new];
                    if (b) {
                        b->_device = self;
                        b->_bo = ubo;
                        b->_length = length;
                        b->_options = options;
                        b->_hostPtr = pointer;
                        b->_hostLen = length;
                        b->_hostUserptr = YES;
                        b->_hostImmutable = NO;
                        if (deallocator)
                            b->_hostDealloc = [deallocator copy];
                        static unsigned s_up_log = 0;
                        if (s_up_log < 12) {
                            s_up_log++;
                            nx_oslog_msg("nocopy-buf(userptr): len=%lu ptr=%p dealloc=%d opt=0x%lx",
                                         (unsigned long)length, pointer, deallocator != nil,
                                         (unsigned long)options);
                        }
                        return b;
                    }
                    nx_bo_free(_dev, ubo);
                }
            }
        }
    }

    char err[256] = {};
    nx_bo *sbo = nx_bo_alloc(_dev, length, err, sizeof(err));
    if (!sbo) {
        nx_log_msg("nocopy buffer alloc %lu failed: %s", (unsigned long)length, err);
        return nil;
    }
    void *m = nx_bo_map_wb(sbo);
    if (!m)
        m = nx_bo_map(sbo);
    if (!m) {
        nx_bo_free(_dev, sbo);
        return nil;
    }
    if (pointer)
        memcpy(m, pointer, length);
    NXBuffer *b = [NXBuffer new];
    if (!b) {
        nx_bo_free(_dev, sbo);
        return nil;
    }
    b->_device = self;
    b->_bo = sbo;
    b->_length = length;
    b->_options = options;
    if (pointer) {
        b->_hostPtr = pointer;
        b->_hostLen = length;
        b->_hostUserptr = NO;
        b->_hostImmutable = (vmKind == NX_VM_RANGE_READONLY) ? YES : NO;
        if (deallocator)
            b->_hostDealloc = [deallocator copy];
    }
    static unsigned s_nc_log = 0;
    if (s_nc_log < 12) {
        s_nc_log++;
        nx_oslog_msg("nocopy-buf(%s): len=%lu ptr=%p dealloc=%d opt=0x%lx",
                     b->_hostImmutable ? "ro-wb" : "wb-stage",
                     (unsigned long)length, pointer, deallocator != nil, (unsigned long)options);
    }
    return b;
}

- (id<MTLLibrary>)nx_newLibraryWithData:(NSData *)bytes error:(NSError **)err
{
    return [self nx_newLibraryWithData:bytes sourcePath:nil error:err];
}

- (id<MTLLibrary>)nx_newLibraryWithData:(NSData *)bytes sourcePath:(NSString *)sourcePath error:(NSError **)err
{
    if (!bytes || bytes.length < 4)
        return nx_fail(err, @"NativeXe: empty metallib");
    char e[512] = {};
    nx_air_module *m = nx_air_parse(bytes.bytes, bytes.length, e, sizeof(e));
    if (!m)
        return nx_fail(err, [NSString stringWithFormat:@"NativeXe: AIR parse failed: %s", e]);
    NXLibrary *lib = [NXLibrary new];
    lib->_device = self;
    lib->_module = m;
    lib->_data = [bytes copy];
    lib->_sourcePath = [sourcePath copy];
    nx_log_msg("library: %zu functions from %lu bytes", nx_air_function_count(m),
               (unsigned long)bytes.length);
    return lib;
}

- (id<MTLLibrary>)newLibraryWithData:(dispatch_data_t)data error:(NSError **)err
{
    NSData *bytes = [NSData dataWithData:(NSData *)data];
    return [self nx_newLibraryWithData:bytes sourcePath:nil error:err];
}

- (id<MTLLibrary>)newLibraryWithURL:(NSURL *)url error:(NSError **)err
{
    NSData *bytes = url.isFileURL
        ? [NSData dataWithContentsOfURL:url options:NSDataReadingMappedIfSafe error:NULL]
        : [NSData dataWithContentsOfFile:url.path options:NSDataReadingMappedIfSafe error:NULL];
    if (!bytes)
        return nx_fail(err, [NSString stringWithFormat:@"NativeXe: cannot read %@", url]);
    return [self nx_newLibraryWithData:bytes sourcePath:(url.isFileURL ? url.path : nil) error:err];
}

- (id<MTLLibrary>)newLibraryWithFile:(NSString *)filepath error:(NSError **)err
{
    NSData *bytes = [NSData dataWithContentsOfFile:filepath options:NSDataReadingMappedIfSafe error:NULL];
    if (!bytes)
        return nx_fail(err, [NSString stringWithFormat:@"NativeXe: cannot read %@", filepath]);
    return [self nx_newLibraryWithData:bytes sourcePath:filepath error:err];
}

- (id<MTLLibrary>)nx_newLibraryFromAppleLibrary:(id)apple context:(const char *)ctx error:(NSError **)err
{
    SEL sel = sel_registerName("libraryDataContents");
    NSData *mtlb = nil;
    if ([apple respondsToSelector:sel]) {
        id raw = ((id (*)(id, SEL))objc_msgSend)(apple, sel);
        if ([raw isKindOfClass:[NSData class]] && ((NSData *)raw).length >= 4)
            mtlb = (NSData *)raw;
    }
    if (mtlb) {
        NSError *parseErr = nil;
        id<MTLLibrary> lib = [self nx_newLibraryWithData:mtlb sourcePath:nil error:&parseErr];
        if (lib)
            return lib;
        const uint8_t *b = (const uint8_t *)mtlb.bytes;
        char hex[96] = {};
        int pos = 0;
        for (NSUInteger i = 0; i < mtlb.length && i < 24 && pos < (int)sizeof(hex) - 4; i++)
            pos += snprintf(hex + pos, sizeof(hex) - pos, "%02x ", b ? b[i] : 0u);
        nx_oslog_msg("%s: libraryDataContents (%s, %lu B, [%s]) parse failed: %s; trying serializeToURL",
                     ctx, object_getClassName(mtlb), (unsigned long)mtlb.length, hex,
                     parseErr ? (parseErr.localizedDescription.UTF8String ?: "?") : "?");
        /* Fallback: ask Apple's MTLLibrary to serialize a canonical MTLB container. */
        SEL serSel = sel_registerName("serializeToURL:error:");
        if ([apple respondsToSelector:serSel]) {
            NSString *tmpName = [NSString stringWithFormat:@"nx_lib_%d_%@.metallib",
                                 getpid(), [[NSUUID UUID] UUIDString]];
            NSURL *tmpURL = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:tmpName]];
            NSError *serErr = nil;
            BOOL ok = ((BOOL (*)(id, SEL, NSURL *, NSError **))objc_msgSend)(apple, serSel, tmpURL, &serErr);
            NSData *serData = ok ? [NSData dataWithContentsOfURL:tmpURL] : nil;
            [[NSFileManager defaultManager] removeItemAtURL:tmpURL error:nil];
            if (serData && serData.length >= 4) {
                NSError *serParseErr = nil;
                id<MTLLibrary> serLib = [self nx_newLibraryWithData:serData sourcePath:nil error:&serParseErr];
                if (serLib)
                    return serLib;
                if (err)
                    *err = serParseErr ?: parseErr;
                return nil;
            }
            nx_oslog_msg("%s: serializeToURL fallback failed (ok=%d err=%s)",
                         ctx, ok ? 1 : 0, serErr ? (serErr.localizedDescription.UTF8String ?: "?") : "nil");
        }
        if (err)
            *err = parseErr;
        return nil;
    }
    if (![apple respondsToSelector:sel])
        return nx_fail(err, [NSString stringWithFormat:@"NativeXe: %s has no libraryDataContents", ctx]);
    return nx_fail(err, [NSString stringWithFormat:@"NativeXe: %s is not a metallib", ctx]);
}

- (id<MTLLibrary>)newLibraryWithSource:(NSString *)source options:(MTLCompileOptions *)options
                                 error:(NSError **)err
{
    if (err)
        *err = nil;
    if (!source)
        return nx_fail(err, @"NativeXe: nil source");
    /* 用 MTLIOAccelDevice（super）的系统 Metal 编译器把 MSL 编成 MTLB 容器，
     * 再取出 libraryDataContents 交给 AIR→NIR。与上游 plugin/NVMTLDevice.m 同法。 */
    struct objc_super sup = { self, class_getSuperclass(object_getClass(self)) };
    NSError *super_err = nil;
    id apple = ((id (*)(struct objc_super *, SEL, id, id, NSError **))objc_msgSendSuper)(
        &sup, @selector(newLibraryWithSource:options:error:), source, options, &super_err);
    if (!apple) {
        if (err && super_err) {
            *err = super_err;
            return nil;
        }
        return nx_fail(err, super_err ? super_err.localizedDescription
                                      : @"NativeXe: system Metal source compiler failed");
    }
    return [self nx_newLibraryFromAppleLibrary:apple context:"compiler result" error:err];
}

- (void)newLibraryWithSource:(NSString *)source options:(MTLCompileOptions *)options
           completionHandler:(MTLNewLibraryCompletionHandler)completionHandler
{
    NSString *srcCopy = [source copy];
    MTLCompileOptions *optCopy = [options copy];
    MTLNewLibraryCompletionHandler cb = [completionHandler copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *e = nil;
        id<MTLLibrary> lib = [self newLibraryWithSource:srcCopy options:optCopy error:&e];
        if (cb)
            cb(lib, e);
    });
}

/* CoreImage（含 iconservicesagent / WindowServer / Spotlight）在 Tahoe 上会调用
 * newLibraryWithStitchedDescriptor:error:。直接掉进 _MTLDevice 会在
 * createStitchingScriptHash 处空指针 SIGSEGV（传入的是 NXFunction 而非 Apple 对象）。
 * 与 newLibraryWithSource:options:error: 同法：先把描述符里的 NXFunction 换成
 * super 的同名 Apple 函数，交给 Apple 拼接器生成 MTLB，再取出 libraryDataContents
 * 交给 AIR→NIR。 */
- (id<MTLLibrary>)nx_appleTwinOfLibrary:(NXLibrary *)lib
{
    if (![lib isKindOfClass:[NXLibrary class]])
        return nil;
    @synchronized (lib) {
        if (lib->_appleTwinTried)
            return lib->_appleTwin;
        lib->_appleTwinTried = YES;
        Class base = class_getSuperclass(object_getClass(self));
        if (!base)
            return nil;
        struct objc_super sup = { self, base };
        if (lib->_sourcePath.length &&
            class_respondsToSelector(base, @selector(newLibraryWithURL:error:))) {
            NSError *ue = nil;
            NSURL *url = [NSURL fileURLWithPath:lib->_sourcePath];
            id apple = ((id (*)(struct objc_super *, SEL, NSURL *, NSError **))objc_msgSendSuper)(
                &sup, @selector(newLibraryWithURL:error:), url, &ue);
            if (apple) {
                lib->_appleTwin = apple;
                return apple;
            }
        }
        NSData *raw = lib->_data;
        if (!raw.length || !class_respondsToSelector(base, @selector(newLibraryWithData:error:)))
            return nil;
        dispatch_data_t dd = dispatch_data_create(raw.bytes, raw.length,
                                                  dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0),
                                                  DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        NSError *de = nil;
        id apple = ((id (*)(struct objc_super *, SEL, dispatch_data_t, NSError **))objc_msgSendSuper)(
            &sup, @selector(newLibraryWithData:error:), dd, &de);
        if (apple) {
            lib->_appleTwin = apple;
            return apple;
        }
        nx_oslog_msg("stitch: apple twin failed for %lu B library: %s",
                     (unsigned long)raw.length,
                     de ? (de.localizedDescription.UTF8String ?: "?") : "nil");
        return nil;
    }
}

- (NSArray *)nx_appleFunctionsFor:(NSArray *)fns swapped:(NSUInteger *)swappedOut error:(NSError **)err
{
    if (err)
        *err = nil;
    if (swappedOut)
        *swappedOut = 0;
    NSMutableArray *subbed = [NSMutableArray arrayWithCapacity:fns.count];
    NSUInteger swapped = 0;
    for (id f in fns) {
        if (![f isKindOfClass:[NXFunction class]]) {
            [subbed addObject:f];
            continue;
        }
        NXFunction *ours = (NXFunction *)f;
        id appleLib = [self nx_appleTwinOfLibrary:ours->_library];
        if (!appleLib) {
            return nx_fail(err, [NSString stringWithFormat:
                @"NativeXe: stitch could not build Apple twin for '%@'", ours->_name ?: @"?"]);
        }
        id appleFn = nil;
        NSError *fe = nil;
        if (ours->_constantValues &&
            [appleLib respondsToSelector:@selector(newFunctionWithName:constantValues:error:)]) {
            appleFn = [appleLib newFunctionWithName:ours->_name
                                    constantValues:ours->_constantValues
                                             error:&fe];
        } else {
            appleFn = [appleLib newFunctionWithName:ours->_name];
        }
        if (!appleFn) {
            return nx_fail(err, [NSString stringWithFormat:
                @"NativeXe: stitch Apple twin missing '%@': %@",
                ours->_name ?: @"?", fe ? fe.localizedDescription : @"not found"]);
        }
        [subbed addObject:appleFn];
        swapped++;
    }
    if (swappedOut)
        *swappedOut = swapped;
    return subbed;
}

- (id<MTLLibrary>)newLibraryWithStitchedDescriptor:(MTLStitchedLibraryDescriptor *)descriptor
                                             error:(NSError **)err
{
    if (err)
        *err = nil;
    if (access("/Library/XeGfx/nostitch", F_OK) == 0)
        return nx_fail(err, @"NativeXe: stitched libraries disabled by /Library/XeGfx/nostitch");
    if (!descriptor)
        return nx_fail(err, @"NativeXe: nil stitched library descriptor");
    Class base = class_getSuperclass(object_getClass(self));
    if (!base || !class_respondsToSelector(base, @selector(newLibraryWithStitchedDescriptor:error:)))
        return nx_fail(err, @"NativeXe: base class has no stitched library compiler");

    id sendDesc = descriptor;
    NSArray *fns = [descriptor respondsToSelector:@selector(functions)]
        ? [descriptor functions] : nil;
    if (fns.count) {
        NSUInteger swapped = 0;
        NSArray *subbed = [self nx_appleFunctionsFor:fns swapped:&swapped error:err];
        if (!subbed)
            return nil;
        if (swapped) {
            id copy = [descriptor conformsToProtocol:@protocol(NSCopying)]
                ? [(id<NSCopying>)descriptor copyWithZone:NULL] : nil;
            if (!copy || ![copy respondsToSelector:@selector(setFunctions:)])
                return nx_fail(err, @"NativeXe: cannot copy stitched descriptor");
            ((void (*)(id, SEL, NSArray *))objc_msgSend)(copy, @selector(setFunctions:), subbed);
            sendDesc = copy;
        }
    }

    struct objc_super sup = { self, base };
    NSError *super_err = nil;
    id apple = ((id (*)(struct objc_super *, SEL, id, NSError **))objc_msgSendSuper)(
        &sup, @selector(newLibraryWithStitchedDescriptor:error:), sendDesc, &super_err);
    if (!apple) {
        if (err && super_err) {
            *err = super_err;
            return nil;
        }
        return nx_fail(err, super_err ? super_err.localizedDescription
                                      : @"NativeXe: Apple stitched library compiler failed");
    }
    id<MTLLibrary> stitchedLib = [self nx_newLibraryFromAppleLibrary:apple context:"stitched result" error:err];
    if (!stitchedLib)
        return nil;
    static uint32_t s_stitch_logs = 0;
    if (__atomic_fetch_add(&s_stitch_logs, 1, __ATOMIC_RELAXED) < 16) {
        NSArray *graphs = [descriptor respondsToSelector:@selector(functionGraphs)]
            ? [descriptor functionGraphs] : nil;
        NXLibrary *nl = (NXLibrary *)stitchedLib;
        nx_oslog_msg("stitch ok: %lu graph(s), %lu fn(s) -> %lu B metallib",
                     (unsigned long)graphs.count, (unsigned long)fns.count,
                     (unsigned long)nl->_data.length);
    }
    return stitchedLib;
}

- (void)newLibraryWithStitchedDescriptor:(MTLStitchedLibraryDescriptor *)descriptor
                       completionHandler:(MTLNewLibraryCompletionHandler)completionHandler
{
    MTLStitchedLibraryDescriptor *descCopy = [descriptor copy];
    MTLNewLibraryCompletionHandler cb = [completionHandler copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *e = nil;
        id<MTLLibrary> lib = [self newLibraryWithStitchedDescriptor:descCopy error:&e];
        if (cb)
            cb(lib, e);
    });
}

- (id<MTLLibrary>)newLibraryWithStitchedDescriptorSPI:(id)descriptor error:(NSError **)err
{
    return [self newLibraryWithStitchedDescriptor:(MTLStitchedLibraryDescriptor *)descriptor error:err];
}

- (id<MTLLibrary>)newLibraryWithStitchedDescriptor:(id)descriptor
                          destinationBinaryArchive:(id)archive
                                             error:(NSError **)err
{
    (void)archive;
    return [self newLibraryWithStitchedDescriptor:(MTLStitchedLibraryDescriptor *)descriptor error:err];
}

/* RenderBox（iconservicesagent / Spotlight）在 newDefaultLibraryWithBundle: 成功后会尝试加载
 * precompiled binary archive；落进 _MTLBinaryArchive 会触发
 * +[MTLLoader sliceIDForDevice:legacyDriverVersion:airntDriverVersion:] SIGABRT。 */
- (id<MTLBinaryArchive>)newBinaryArchiveWithDescriptor:(MTLBinaryArchiveDescriptor *)descriptor
                                                 error:(NSError **)err
{
    (void)descriptor;
    if (err) {
        *err = [NSError errorWithDomain:@"NXErrorDomain" code:1
                               userInfo:@{ NSLocalizedDescriptionKey:
                                   @"NativeXe: binary archives not supported" }];
    }
    return nil;
}

static NSData *nx_glir_to_air_bitcode(const void *glir, size_t size)
{
    if (!glir || size < 4)
        return nil;
    using fn_ctx_create_t = void *(*)(void);
    using fn_ctx_dispose_t = void (*)(void *);
    using fn_mod_dispose_t = void (*)(void *);
    using fn_write_bc_t = void *(*)(void *);
    using fn_buf_start_t = const char *(*)(void *);
    using fn_buf_size_t = size_t (*)(void *);
    using fn_buf_dispose_t = void (*)(void *);
    using fn_glvm_init_t = void (*)(void);
    using fn_glvm_gen_t = void *(*)(void *, const void *, size_t);

    static struct {
        bool ready;
        fn_ctx_create_t ctx_create;
        fn_ctx_dispose_t ctx_dispose;
        fn_mod_dispose_t mod_dispose;
        fn_write_bc_t write_bc;
        fn_buf_start_t buf_start;
        fn_buf_size_t buf_size;
        fn_buf_dispose_t buf_dispose;
        fn_glvm_gen_t glvm_gen;
    } s_glvm = {};
    static dispatch_once_t s_once;
    dispatch_once(&s_once, ^{
        void *llvm = dlopen("/System/Library/PrivateFrameworks/GPUCompiler.framework/Versions/32023/Libraries/libLLVM.dylib",
                            RTLD_LAZY | RTLD_LOCAL);
        void *glvm = dlopen("/System/Library/Frameworks/OpenGL.framework/Versions/A/Libraries/libGLVMPlugin32023.dylib",
                            RTLD_LAZY | RTLD_LOCAL);
        if (!llvm || !glvm) {
            nx_oslog_msg("glir->air: dlopen failed (llvm=%p glvm=%p)", llvm, glvm);
            return;
        }
        s_glvm.ctx_create  = (fn_ctx_create_t)dlsym(llvm, "LLVMContextCreate");
        s_glvm.ctx_dispose = (fn_ctx_dispose_t)dlsym(llvm, "LLVMContextDispose");
        s_glvm.mod_dispose = (fn_mod_dispose_t)dlsym(llvm, "LLVMDisposeModule");
        s_glvm.write_bc    = (fn_write_bc_t)dlsym(llvm, "LLVMWriteBitcodeToMemoryBuffer");
        s_glvm.buf_start   = (fn_buf_start_t)dlsym(llvm, "LLVMGetBufferStart");
        s_glvm.buf_size    = (fn_buf_size_t)dlsym(llvm, "LLVMGetBufferSize");
        s_glvm.buf_dispose = (fn_buf_dispose_t)dlsym(llvm, "LLVMDisposeMemoryBuffer");
        auto glvm_init     = (fn_glvm_init_t)dlsym(glvm, "oglCodeGenServiceInitialize");
        s_glvm.glvm_gen    = (fn_glvm_gen_t)dlsym(glvm, "oglCodeGenServiceGenerateIR");
        if (s_glvm.ctx_create && s_glvm.ctx_dispose && s_glvm.mod_dispose &&
            s_glvm.write_bc && s_glvm.buf_start && s_glvm.buf_size &&
            s_glvm.buf_dispose && s_glvm.glvm_gen) {
            if (glvm_init)
                glvm_init();
            s_glvm.ready = true;
        } else {
            nx_oslog_msg("glir->air: missing dlsym in libLLVM/libGLVMPlugin32023");
        }
    });
    if (!s_glvm.ready)
        return nil;

    static os_unfair_lock s_glvm_lock = OS_UNFAIR_LOCK_INIT;
    os_unfair_lock_lock(&s_glvm_lock);
    NSData *out = nil;
    void *ctx = s_glvm.ctx_create();
    if (ctx) {
        void *mod = s_glvm.glvm_gen(ctx, glir, size);
        if (mod) {
            void *buf = s_glvm.write_bc(mod);
            if (buf) {
                const char *ptr = s_glvm.buf_start(buf);
                const size_t len = s_glvm.buf_size(buf);
                if (ptr && len >= 4)
                    out = [NSData dataWithBytes:ptr length:len];
                s_glvm.buf_dispose(buf);
            }
            s_glvm.mod_dispose(mod);
        }
        s_glvm.ctx_dispose(ctx);
    }
    os_unfair_lock_unlock(&s_glvm_lock);
    return out;
}

- (NXFunction *)nx_resolveFunction:(id<MTLFunction>)fn error:(NSError **)err
{
    if (!fn)
        return nil;
    if ([fn isKindOfClass:[NXFunction class]]) {
        if (fn.device != self)
            return nil;
        return (NXFunction *)fn;
    }
    if (fn.device != self)
        return nil;
    /* Apple 私有 SPI（如 AppleMetalOpenGLRenderer 调用 _MTLDevice 的 newFunctionWithGLIR:）
     * 会直接返回 _MTLFunctionInternal（其 device == self），从中提取 bitcodeData 包装成
     * NXFunction 并按对象关联缓存，供后续 AIR->NIR 编译与 stage cache 复用。 */
    static char kNXWrappedFunctionKey = 0;
    @synchronized (fn) {
        NXFunction *cached = objc_getAssociatedObject(fn, &kNXWrappedFunctionKey);
        if (cached)
            return cached;

        id raw = nil;
        SEL bcSel = sel_registerName("bitcodeData");
        SEL bciSel = sel_registerName("bitcodeDataInternal");
        if ([fn respondsToSelector:bcSel])
            raw = ((id (*)(id, SEL))objc_msgSend)(fn, bcSel);
        if (!raw && [fn respondsToSelector:bciSel])
            raw = ((id (*)(id, SEL))objc_msgSend)(fn, bciSel);
        if (!raw || ![raw isKindOfClass:[NSData class]]) {
            static uint32_t s_nb_log = 0;
            if (__atomic_fetch_add(&s_nb_log, 1, __ATOMIC_RELAXED) < 16)
                nx_oslog_msg("wrap-fn: '%s' (%s) has no bitcodeData (raw=%s)",
                             fn.name.UTF8String ?: "?", object_getClassName(fn),
                             raw ? object_getClassName(raw) : "nil");
            return nil;
        }
        NSData *bytes = [NSData dataWithData:(NSData *)raw];
        if (bytes.length < 4)
            return nil;

        uint32_t magic = 0;
        memcpy(&magic, bytes.bytes, sizeof(magic));
        if (magic <= 4u) {
            NSData *airData = nx_glir_to_air_bitcode(bytes.bytes, bytes.length);
            if (!airData || airData.length < 4) {
                static uint32_t s_gf_log = 0;
                if (__atomic_fetch_add(&s_gf_log, 1, __ATOMIC_RELAXED) < 16)
                    nx_oslog_msg("wrap-fn: GLIR->AIR failed for '%s' (magic=%u, %lu B)",
                                 fn.name.UTF8String ?: "?", magic, (unsigned long)bytes.length);
                return nil;
            }
            static uint32_t s_gok_log = 0;
            if (__atomic_fetch_add(&s_gok_log, 1, __ATOMIC_RELAXED) < 16)
                nx_oslog_msg("wrap-fn: GLIR (magic=%u, %lu B) -> AIR bitcode (%lu B)",
                             magic, (unsigned long)bytes.length, (unsigned long)airData.length);
            bytes = airData;
        }

        nx_air_stage st = NX_AIR_STAGE_KERNEL;
        switch (fn.functionType) {
        case MTLFunctionTypeVertex:   st = NX_AIR_STAGE_VERTEX;   break;
        case MTLFunctionTypeFragment: st = NX_AIR_STAGE_FRAGMENT; break;
        case MTLFunctionTypeKernel:   st = NX_AIR_STAGE_KERNEL;   break;
        default:
            nx_oslog_msg("wrap-fn: '%s' unsupported functionType=%lu",
                         fn.name.UTF8String ?: "?", (unsigned long)fn.functionType);
            return nil;
        }

        char e[512] = {};
        nx_air_module *m = NULL;
        if (memcmp(bytes.bytes, "MTLB", 4) == 0)
            m = nx_air_parse(bytes.bytes, bytes.length, e, sizeof(e));
        else
            m = nx_air_parse_bitcode(bytes.bytes, bytes.length,
                                     fn.name.UTF8String ?: "__main", st, e, sizeof(e));
        if (!m) {
            static uint32_t s_pe_log = 0;
            if (__atomic_fetch_add(&s_pe_log, 1, __ATOMIC_RELAXED) < 16) {
                const uint8_t *b = (const uint8_t *)bytes.bytes;
                nx_oslog_msg("wrap-fn: '%s' (%s, %lu B, magic=%02x%02x%02x%02x) parse failed: %s",
                             fn.name.UTF8String ?: "?", object_getClassName(fn),
                             (unsigned long)bytes.length,
                             b[0], b[1], b[2], b[3], e);
            }
            if (err)
                *err = nx_make_error([NSString stringWithFormat:@"NativeXe: wrap function bitcode failed: %s", e]);
            return nil;
        }

        NXLibrary *lib = [NXLibrary new];
        lib->_device = self;
        lib->_module = m;
        lib->_data = bytes;
        NXFunction *wrapped = [NXFunction new];
        wrapped->_library = lib;
        wrapped->_index = 0;
        wrapped->_name = [fn.name copy] ?: @"__main";
        wrapped->_type = fn.functionType;
        objc_setAssociatedObject(fn, &kNXWrappedFunctionKey, wrapped, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

        static uint32_t s_ok_log = 0;
        if (__atomic_fetch_add(&s_ok_log, 1, __ATOMIC_RELAXED) < 16)
            nx_oslog_msg("wrap-fn: wrapped '%s' (%s, type=%lu, %lu B) -> NXFunction",
                         wrapped->_name.UTF8String ?: "?", object_getClassName(fn),
                         (unsigned long)wrapped->_type, (unsigned long)bytes.length);
        return wrapped;
    }
}

- (id<MTLComputePipelineState>)newComputePipelineStateWithFunction:(id<MTLFunction>)computeFunction
                                                              error:(NSError **)err
{
    NXFunction *cf = [self nx_resolveFunction:computeFunction error:err];
    if (!cf)
        return (err && *err) ? nil : nx_fail(err, @"NativeXe: function is not from this device");
    NXComputePipelineState *ps = [NXComputePipelineState new];
    ps->_function = cf;
    ps->_device = self;
    const uint32_t default_ls[3] = { 64, 1, 1 };
    if ([ps nx_ensureCompiledForLocalSize:default_ls error:err] != 0)
        return nil;
    return ps;
}

- (id<MTLComputePipelineState>)newComputePipelineStateWithFunction:(id<MTLFunction>)computeFunction
                                                             options:(MTLPipelineOption)options
                                                          reflection:(MTLAutoreleasedComputePipelineReflection *)reflection
                                                               error:(NSError **)err
{
    (void)options;
    id<MTLComputePipelineState> ps = [self newComputePipelineStateWithFunction:computeFunction error:err];
    if (reflection) {
        if (ps) {
            NXFunction *cf = [self nx_resolveFunction:computeFunction error:NULL];
            NXComputePipelineReflection *refl = [NXComputePipelineReflection new];
            refl->_arguments = nx_build_arguments_for_function(cf);
            *reflection = (MTLComputePipelineReflection *)refl;
        } else {
            *reflection = nil;
        }
    }
    return ps;
}

- (void)newComputePipelineStateWithFunction:(id<MTLFunction>)computeFunction
                          completionHandler:(MTLNewComputePipelineStateCompletionHandler)completionHandler
{
    MTLNewComputePipelineStateCompletionHandler cb = [completionHandler copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *e = nil;
        id<MTLComputePipelineState> ps = [self newComputePipelineStateWithFunction:computeFunction error:&e];
        if (cb)
            cb(ps, e);
    });
}

- (void)newComputePipelineStateWithFunction:(id<MTLFunction>)computeFunction
                                    options:(MTLPipelineOption)options
                          completionHandler:(MTLNewComputePipelineStateWithReflectionCompletionHandler)completionHandler
{
    MTLNewComputePipelineStateWithReflectionCompletionHandler cb = [completionHandler copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *e = nil;
        MTLComputePipelineReflection *refl = nil;
        id<MTLComputePipelineState> ps = [self newComputePipelineStateWithFunction:computeFunction
                                                                           options:options
                                                                        reflection:&refl
                                                                             error:&e];
        if (cb)
            cb(ps, refl, e);
    });
}

- (id<MTLComputePipelineState>)newComputePipelineStateWithDescriptor:(MTLComputePipelineDescriptor *)descriptor
                                                               error:(NSError **)err
{
    /* QuartzCore CA::OGL::MetalContext::get_compute_pipeline（compute_average_luma 等）
     * 直接调 2 参数版本；不实现会落进 _MTLDevice 父类实现静默返回 nil 且 *err=nil。 */
    return [self newComputePipelineStateWithDescriptor:descriptor
                                               options:MTLPipelineOptionNone
                                            reflection:NULL
                                                 error:err];
}

- (void)newComputePipelineStateWithDescriptor:(MTLComputePipelineDescriptor *)descriptor
                            completionHandler:(MTLNewComputePipelineStateCompletionHandler)completionHandler
{
    MTLComputePipelineDescriptor *descCopy = [descriptor copy];
    MTLNewComputePipelineStateCompletionHandler cb = [completionHandler copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *e = nil;
        id<MTLComputePipelineState> ps = [self newComputePipelineStateWithDescriptor:descCopy error:&e];
        if (cb)
            cb(ps, e);
    });
}

- (id<MTLComputePipelineState>)newComputePipelineStateWithDescriptor:(MTLComputePipelineDescriptor *)descriptor
                                                              options:(MTLPipelineOption)options
                                                           reflection:(MTLAutoreleasedComputePipelineReflection *)reflection
                                                                error:(NSError **)err
{
    /* MPS (SkyLight desktop_window_effects_update) 走 descriptor 版本；不实现会落进
     * MTLIOAccelDevice 父类实现返回 nil 并在 MPS 断言崩溃。 */
    if (!descriptor || !descriptor.computeFunction) {
        if (reflection)
            *reflection = nil;
        return nx_fail(err, @"NativeXe: compute pipeline descriptor has no function");
    }
    return [self newComputePipelineStateWithFunction:descriptor.computeFunction
                                             options:options
                                          reflection:reflection
                                               error:err];
}

- (void)newComputePipelineStateWithDescriptor:(MTLComputePipelineDescriptor *)descriptor
                                      options:(MTLPipelineOption)options
                            completionHandler:(MTLNewComputePipelineStateWithReflectionCompletionHandler)completionHandler
{
    MTLComputePipelineDescriptor *descCopy = [descriptor copy];
    MTLNewComputePipelineStateWithReflectionCompletionHandler cb = [completionHandler copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *e = nil;
        MTLComputePipelineReflection *refl = nil;
        id<MTLComputePipelineState> ps = [self newComputePipelineStateWithDescriptor:descCopy
                                                                              options:options
                                                                           reflection:&refl
                                                                                error:&e];
        if (cb)
            cb(ps, refl, e);
    });
}

// ---- MTLDevice 私有 SPI：系统 Metal 编译器（_MTLGetMTLCompilerLLVMVersionForDevice）
// 会查询这些选择器；值按 Arc 130T（Xe-LPG+）如实填写，M1 只用到编译必要的部分。 ----
- (NSUInteger)featureProfile { return 10002; }
- (NSUInteger)doubleFPConfig { return 0; }
- (NSUInteger)singleFPConfig { return 0; }
- (NSUInteger)halfFPConfig { return 0; }
- (NSUInteger)getTimestampFrequency { return 1000000000ULL; }
- (BOOL)metalAssertionsEnabled { return NO; }
- (void)setMetalAssertionsEnabled:(BOOL)enabled { (void)enabled; }
- (NSUInteger)minimumTextureBufferAlignmentForPixelFormat:(MTLPixelFormat)format { (void)format; return 256; }
- (MTLSize)tileSizeWithTextureType:(MTLTextureType)type pixelFormat:(MTLPixelFormat)format
                       sampleCount:(NSUInteger)samples
{
    (void)type; (void)format; (void)samples;
    return MTLSizeMake(32, 32, 1);
}
- (MTLSize)sparseTileSizeWithTextureType:(MTLTextureType)type pixelFormat:(MTLPixelFormat)format
                             sampleCount:(NSUInteger)samples
{
    (void)type; (void)format; (void)samples;
    return MTLSizeMake(32, 32, 1);
}
- (MTLSize)sparseTileSizeWithTextureType:(MTLTextureType)type pixelFormat:(MTLPixelFormat)format
                             sampleCount:(NSUInteger)samples sparsePageSize:(MTLSparsePageSize)pageSize
{
    (void)type; (void)format; (void)samples; (void)pageSize;
    return MTLSizeMake(32, 32, 1);
}
- (BOOL)areRasterOrderGroupsSupported { return NO; }
- (BOOL)supports32BitFloatFiltering { return YES; }
- (uint64_t)maxTransferRate { return 0; }
- (MTLDeviceLocation)location { return MTLDeviceLocationBuiltIn; }
- (NSUInteger)locationNumber { return 0; }
- (NSUInteger)resourcePatchingTypeForResourceType:(NSUInteger)type { (void)type; return 0; }
- (void)reserveResourceIndicesForResourceType:(NSUInteger)type indices:(NSUInteger *)indices
                                   indexCount:(NSUInteger)count
{
    (void)type; (void)indices; (void)count;
}
- (void)receive:(id)obj { (void)obj; }

- (id)newDefaultLibrary
{
    return [self newDefaultLibraryWithBundle:[NSBundle mainBundle] error:NULL];
}

- (id)newDefaultLibraryWithBundle:(NSBundle *)bundle error:(NSError **)err
{
    if (err)
        *err = nil;
    if (!bundle)
        return nx_fail(err, @"NativeXe: nil bundle for default library");
    NSURL *url = [bundle URLForResource:@"default" withExtension:@"metallib"];
    if (!url && bundle.resourceURL) {
        NSURL *fallback = [bundle.resourceURL URLByAppendingPathComponent:@"default.metallib"];
        if ([[NSFileManager defaultManager] fileExistsAtPath:fallback.path])
            url = fallback;
    }
    if (!url)
        return nx_fail(err, [NSString stringWithFormat:@"NativeXe: no default.metallib in %@", bundle.bundlePath ?: @"?"]);
    return [self newLibraryWithURL:url error:err];
}
- (id)newTextureWithDescriptor:(MTLTextureDescriptor *)descriptor
{
    NXTexture *t = [[NXTexture alloc] initWithDevice:self descriptor:descriptor];
    if (!t)
        nx_oslog_msg("newTextureWithDescriptor failed: fmt=%lu %lux%lu depth=%lu mip=%lu "
                     "type=%lu usage=0x%lx storage=%lu sample=%lu array=%lu",
                     (unsigned long)descriptor.pixelFormat,
                     (unsigned long)descriptor.width, (unsigned long)descriptor.height,
                     (unsigned long)descriptor.depth,
                     (unsigned long)descriptor.mipmapLevelCount,
                     (unsigned long)descriptor.textureType,
                     (unsigned long)descriptor.usage,
                     (unsigned long)descriptor.storageMode,
                     (unsigned long)descriptor.sampleCount,
                     (unsigned long)descriptor.arrayLength);
    return t;
}
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)descriptor
                                 iosurface:(IOSurfaceRef)surface
                                     plane:(NSUInteger)plane
{
    NXTexture *t = [[NXTexture alloc] initWithDevice:self descriptor:descriptor
                                           iosurface:surface plane:plane];
    if (!t)
        nx_oslog_msg("newTextureWithDescriptor:iosurface:plane: failed: fmt=%lu %lux%lu "
                     "mip=%lu type=%lu usage=0x%lx plane=%lu surface=%lux%lu bpr=%zu alloc=%zu",
                     (unsigned long)descriptor.pixelFormat,
                     (unsigned long)descriptor.width, (unsigned long)descriptor.height,
                     (unsigned long)descriptor.mipmapLevelCount,
                     (unsigned long)descriptor.textureType,
                     (unsigned long)descriptor.usage, (unsigned long)plane,
                     surface ? IOSurfaceGetWidth(surface) : (size_t)0,
                     surface ? IOSurfaceGetHeight(surface) : (size_t)0,
                     surface ? IOSurfaceGetBytesPerRow(surface) : (size_t)0,
                     surface ? IOSurfaceGetAllocSize(surface) : (size_t)0);
    return t;
}

- (MTLSizeAndAlign)heapTextureSizeAndAlignWithDescriptor:(MTLTextureDescriptor *)desc
{
    /* 简易线性估算：MPS/SkyLight 的窗口特效会先查询 heap 尺寸。 */
    NSUInteger bpp = nx_mtl_format_bpp(desc.pixelFormat);
    if (!bpp)
        bpp = 4;
    NSUInteger w = desc.width ? desc.width : 1, h = desc.height ? desc.height : 1;
    NSUInteger d = desc.depth ? desc.depth : 1;
    NSUInteger layers = desc.arrayLength ? desc.arrayLength : 1;
    NSUInteger levels = desc.mipmapLevelCount ? desc.mipmapLevelCount : 1;
    NSUInteger row = w * bpp;
    row = (row + 255) & ~(NSUInteger)255;
    NSUInteger size = row;
    if (__builtin_mul_overflow(size, h, &size) || __builtin_mul_overflow(size, d, &size) ||
        __builtin_mul_overflow(size, layers, &size))
        size = 64ull << 20;
    if (levels > 1) {
        /* 所有 mip 级近似 4/3 基础级大小。 */
        if (__builtin_mul_overflow(size, (NSUInteger)4, &size))
            size = 64ull << 20;
        else
            size = (size / 3 + 4095) & ~(NSUInteger)4095;
    }
    size = (size + 4095) & ~(NSUInteger)4095;
    MTLSizeAndAlign r = { size ? size : 4096, 4096 };
    return r;
}

- (MTLSizeAndAlign)heapBufferSizeAndAlignWithLength:(NSUInteger)length
                                            options:(MTLResourceOptions)options
{
    (void)options;
    NSUInteger sz = (length + 4095) & ~(NSUInteger)4095;
    MTLSizeAndAlign r = { sz ? sz : 4096, 4096 };
    return r;
}

- (id<MTLHeap>)newHeapWithDescriptor:(MTLHeapDescriptor *)descriptor
{
    if (!descriptor || descriptor.size == 0)
        return nil;
    NXHeap *h = [NXHeap new];
    if (!h)
        return nil;
    h->_device = self;
    h->_size = (descriptor.size + 4095) & ~(NSUInteger)4095;
    h->_storageMode = descriptor.storageMode;
    h->_cpuCacheMode = descriptor.cpuCacheMode;
    h->_hazardTrackingMode = descriptor.hazardTrackingMode;
    h->_type = descriptor.type;
    return h;
}
- (id<MTLFence>)newFence
{
    NXFence *fence = [NXFence new];
    fence->_device = self;
    return fence;
}

- (id<MTLEvent>)newEvent
{
    NXSharedEvent *ev = [NXSharedEvent new];
    ev->_device = self;
    return ev;
}

- (id<MTLSharedEvent>)newSharedEvent
{
    NXSharedEvent *ev = [NXSharedEvent new];
    ev->_device = self;
    return ev;
}

- (id<MTLSharedEvent>)newSharedEventWithHandle:(MTLSharedEventHandle *)handle error:(NSError **)err
{
    (void)handle;
    return nx_fail(err, @"NativeXe: shared event handles are not supported");
}

- (id<MTLSamplerState>)newSamplerStateWithDescriptor:(MTLSamplerDescriptor *)descriptor
{
    if (!descriptor || descriptor.minFilter > MTLSamplerMinMagFilterLinear ||
        descriptor.magFilter > MTLSamplerMinMagFilterLinear ||
        descriptor.mipFilter > MTLSamplerMipFilterLinear ||
        descriptor.sAddressMode > MTLSamplerAddressModeClampToBorderColor ||
        descriptor.tAddressMode > MTLSamplerAddressModeClampToBorderColor ||
        descriptor.rAddressMode > MTLSamplerAddressModeClampToBorderColor ||
        descriptor.maxAnisotropy < 1 || descriptor.maxAnisotropy > 16 ||
        descriptor.borderColor > MTLSamplerBorderColorOpaqueWhite ||
        descriptor.compareFunction > MTLCompareFunctionAlways ||
        descriptor.reductionMode != MTLSamplerReductionModeWeightedAverage) {
        static uint32_t s_slog = 0;
        if (descriptor && __atomic_fetch_add(&s_slog, 1, __ATOMIC_RELAXED) < 32) {
            nx_oslog_msg("sampler-fail: min=%lu mag=%lu mip=%lu addr=%lu/%lu/%lu aniso=%lu border=%lu cmp=%lu red=%lu arg=%d",
                         (unsigned long)descriptor.minFilter, (unsigned long)descriptor.magFilter,
                         (unsigned long)descriptor.mipFilter, (unsigned long)descriptor.sAddressMode,
                         (unsigned long)descriptor.tAddressMode, (unsigned long)descriptor.rAddressMode,
                         (unsigned long)descriptor.maxAnisotropy, (unsigned long)descriptor.borderColor,
                         (unsigned long)descriptor.compareFunction, (unsigned long)descriptor.reductionMode,
                         (int)descriptor.supportArgumentBuffers);
        }
        return nil;
    }
    const double lodMin = descriptor.lodMinClamp;
    const double lodMax = descriptor.lodMaxClamp;
    const double lodBias = descriptor.lodBias;
    if (!isfinite(lodMin) || !isfinite(lodMax) || !isfinite(lodBias) ||
        lodMin < 0 || lodMax < lodMin)
        return nil;
    auto clampd = [](double v, double lo, double hi) {
        return (float)(v < lo ? lo : v > hi ? hi : v);
    };
    NXSamplerState *sampler = [NXSamplerState new];
    sampler->_device = self;
    sampler->_label = [descriptor.label copy];
    sampler->_normalized = descriptor.normalizedCoordinates ? YES : NO;
    sampler->_minLinear = descriptor.minFilter == MTLSamplerMinMagFilterLinear;
    sampler->_magLinear = descriptor.magFilter == MTLSamplerMinMagFilterLinear;
    sampler->_mipFilter = (uint8_t)descriptor.mipFilter;
    sampler->_address[0] = (uint8_t)descriptor.sAddressMode;
    sampler->_address[1] = (uint8_t)descriptor.tAddressMode;
    sampler->_address[2] = (uint8_t)descriptor.rAddressMode;
    sampler->_borderColor = (uint8_t)descriptor.borderColor;
    sampler->_maxAnisotropy = (uint8_t)descriptor.maxAnisotropy;
    sampler->_compareFunction = (uint8_t)descriptor.compareFunction;
    sampler->_lodMin = clampd(lodMin, 0.0, 14.0);
    sampler->_lodMax = std::max(sampler->_lodMin, clampd(lodMax, 0.0, 14.0));
    sampler->_lodBias = clampd(lodBias, -16.0, 15.996);
    return sampler;
}

static id nx_pso_fail(NSError **err, NSString *msg)
{
    static uint32_t s_plog = 0;
    if (__atomic_fetch_add(&s_plog, 1, __ATOMIC_RELAXED) < 64)
        nx_oslog_msg("pso-fail: %s", msg.UTF8String ?: "?");
    return nx_fail(err, msg);
}

static bool nx_mtl_vertex_format(MTLVertexFormat fmt, nx_cmd_vertex_format *out, NSUInteger *size)
{
    switch (fmt) {
    case MTLVertexFormatUChar:               *out = NX_VERTEX_UCHAR1; *size = 1; return true;
    case MTLVertexFormatUChar2:              *out = NX_VERTEX_UCHAR2; *size = 2; return true;
    case MTLVertexFormatUChar3:              *out = NX_VERTEX_UCHAR3; *size = 3; return true;
    case MTLVertexFormatUChar4:              *out = NX_VERTEX_UCHAR4; *size = 4; return true;
    case MTLVertexFormatChar:                *out = NX_VERTEX_CHAR1; *size = 1; return true;
    case MTLVertexFormatChar2:               *out = NX_VERTEX_CHAR2; *size = 2; return true;
    case MTLVertexFormatChar3:               *out = NX_VERTEX_CHAR3; *size = 3; return true;
    case MTLVertexFormatChar4:               *out = NX_VERTEX_CHAR4; *size = 4; return true;
    case MTLVertexFormatUCharNormalized:     *out = NX_VERTEX_UCHAR1_NORMALIZED; *size = 1; return true;
    case MTLVertexFormatUChar2Normalized:    *out = NX_VERTEX_UCHAR2_NORMALIZED; *size = 2; return true;
    case MTLVertexFormatUChar3Normalized:    *out = NX_VERTEX_UCHAR3_NORMALIZED; *size = 3; return true;
    case MTLVertexFormatUChar4Normalized:    *out = NX_VERTEX_UCHAR4_NORMALIZED; *size = 4; return true;
    case MTLVertexFormatCharNormalized:      *out = NX_VERTEX_CHAR1_NORMALIZED; *size = 1; return true;
    case MTLVertexFormatChar2Normalized:     *out = NX_VERTEX_CHAR2_NORMALIZED; *size = 2; return true;
    case MTLVertexFormatChar3Normalized:     *out = NX_VERTEX_CHAR3_NORMALIZED; *size = 3; return true;
    case MTLVertexFormatChar4Normalized:     *out = NX_VERTEX_CHAR4_NORMALIZED; *size = 4; return true;
    case MTLVertexFormatUChar4Normalized_BGRA: *out = NX_VERTEX_UCHAR4_NORMALIZED_BGRA; *size = 4; return true;
    case MTLVertexFormatUShort:              *out = NX_VERTEX_USHORT1; *size = 2; return true;
    case MTLVertexFormatUShort2:             *out = NX_VERTEX_USHORT2; *size = 4; return true;
    case MTLVertexFormatUShort3:             *out = NX_VERTEX_USHORT3; *size = 6; return true;
    case MTLVertexFormatUShort4:             *out = NX_VERTEX_USHORT4; *size = 8; return true;
    case MTLVertexFormatShort:               *out = NX_VERTEX_SHORT1; *size = 2; return true;
    case MTLVertexFormatShort2:              *out = NX_VERTEX_SHORT2; *size = 4; return true;
    case MTLVertexFormatShort3:              *out = NX_VERTEX_SHORT3; *size = 6; return true;
    case MTLVertexFormatShort4:              *out = NX_VERTEX_SHORT4; *size = 8; return true;
    case MTLVertexFormatUShortNormalized:    *out = NX_VERTEX_USHORT1_NORMALIZED; *size = 2; return true;
    case MTLVertexFormatUShort2Normalized:   *out = NX_VERTEX_USHORT2_NORMALIZED; *size = 4; return true;
    case MTLVertexFormatUShort3Normalized:   *out = NX_VERTEX_USHORT3_NORMALIZED; *size = 6; return true;
    case MTLVertexFormatUShort4Normalized:   *out = NX_VERTEX_USHORT4_NORMALIZED; *size = 8; return true;
    case MTLVertexFormatShortNormalized:     *out = NX_VERTEX_SHORT1_NORMALIZED; *size = 2; return true;
    case MTLVertexFormatShort2Normalized:    *out = NX_VERTEX_SHORT2_NORMALIZED; *size = 4; return true;
    case MTLVertexFormatShort3Normalized:    *out = NX_VERTEX_SHORT3_NORMALIZED; *size = 6; return true;
    case MTLVertexFormatShort4Normalized:    *out = NX_VERTEX_SHORT4_NORMALIZED; *size = 8; return true;
    case MTLVertexFormatHalf:                *out = NX_VERTEX_HALF1; *size = 2; return true;
    case MTLVertexFormatHalf2:               *out = NX_VERTEX_HALF2; *size = 4; return true;
    case MTLVertexFormatHalf3:               *out = NX_VERTEX_HALF3; *size = 6; return true;
    case MTLVertexFormatHalf4:               *out = NX_VERTEX_HALF4; *size = 8; return true;
    case MTLVertexFormatFloat:               *out = NX_VERTEX_FLOAT1; *size = 4; return true;
    case MTLVertexFormatFloat2:              *out = NX_VERTEX_FLOAT2; *size = 8; return true;
    case MTLVertexFormatFloat3:              *out = NX_VERTEX_FLOAT3; *size = 12; return true;
    case MTLVertexFormatFloat4:              *out = NX_VERTEX_FLOAT4; *size = 16; return true;
    case MTLVertexFormatInt:                 *out = NX_VERTEX_INT1; *size = 4; return true;
    case MTLVertexFormatInt2:                *out = NX_VERTEX_INT2; *size = 8; return true;
    case MTLVertexFormatInt3:                *out = NX_VERTEX_INT3; *size = 12; return true;
    case MTLVertexFormatInt4:                *out = NX_VERTEX_INT4; *size = 16; return true;
    case MTLVertexFormatUInt:                *out = NX_VERTEX_UINT1; *size = 4; return true;
    case MTLVertexFormatUInt2:               *out = NX_VERTEX_UINT2; *size = 8; return true;
    case MTLVertexFormatUInt3:               *out = NX_VERTEX_UINT3; *size = 12; return true;
    case MTLVertexFormatUInt4:               *out = NX_VERTEX_UINT4; *size = 16; return true;
    case MTLVertexFormatInt1010102Normalized:  *out = NX_VERTEX_INT1010102_NORMALIZED; *size = 4; return true;
    case MTLVertexFormatUInt1010102Normalized: *out = NX_VERTEX_UINT1010102_NORMALIZED; *size = 4; return true;
    case MTLVertexFormatFloatRG11B10:        *out = NX_VERTEX_FLOAT_RG11B10; *size = 4; return true;
    default: return false;
    }
}
static bool nx_blend_factor(MTLBlendFactor factor, bool source, nx_cmd_blend_factor *out)
{
    constexpr nx_cmd_blend_factor factors[] = {
        NX_BLEND_ZERO, NX_BLEND_ONE, NX_BLEND_SRC_COLOR, NX_BLEND_INV_SRC_COLOR,
        NX_BLEND_SRC_ALPHA, NX_BLEND_INV_SRC_ALPHA, NX_BLEND_DST_COLOR, NX_BLEND_INV_DST_COLOR,
        NX_BLEND_DST_ALPHA, NX_BLEND_INV_DST_ALPHA, NX_BLEND_SRC_ALPHA_SATURATE,
        NX_BLEND_CONST_COLOR, NX_BLEND_INV_CONST_COLOR, NX_BLEND_CONST_ALPHA, NX_BLEND_INV_CONST_ALPHA,
        NX_BLEND_SRC1_COLOR, NX_BLEND_INV_SRC1_COLOR, NX_BLEND_SRC1_ALPHA, NX_BLEND_INV_SRC1_ALPHA
    };
    static_assert(sizeof(factors) / sizeof(*factors) == MTLBlendFactorOneMinusSource1Alpha + 1);
    if (factor == MTLBlendFactorUnspecialized) {
        *out = source ? NX_BLEND_ONE : NX_BLEND_ZERO;
        return true;
    }
    if (factor >= sizeof(factors) / sizeof(*factors) ||
        (!source && factor == MTLBlendFactorSourceAlphaSaturated))
        return false;
    *out = factors[factor];
    return true;
}

static bool nx_blend_attachment(MTLRenderPipelineColorAttachmentDescriptor *ca, nx_cmd_blend *blend)
{
    const MTLColorWriteMask mask = ca.writeMask == MTLColorWriteMaskUnspecialized
        ? MTLColorWriteMaskAll : ca.writeMask;
    if (mask & ~MTLColorWriteMaskAll)
        return false;
    blend->disable_mask = (!(mask & MTLColorWriteMaskRed) << 0) |
                          (!(mask & MTLColorWriteMaskGreen) << 1) |
                          (!(mask & MTLColorWriteMaskBlue) << 2) |
                          (!(mask & MTLColorWriteMaskAlpha) << 3);
    blend->enabled = ca.blendingEnabled;
    if (!blend->enabled)
        return true;
    constexpr nx_cmd_blend_op ops[] = {
        NX_BLEND_ADD, NX_BLEND_SUBTRACT, NX_BLEND_REVERSE_SUBTRACT,
        NX_BLEND_MIN, NX_BLEND_MAX, NX_BLEND_ADD
    };
    static_assert(sizeof(ops) / sizeof(*ops) == MTLBlendOperationUnspecialized + 1);
    if (ca.rgbBlendOperation >= sizeof(ops) / sizeof(*ops) ||
        ca.alphaBlendOperation >= sizeof(ops) / sizeof(*ops))
        return false;
    blend->rgb_op = ops[ca.rgbBlendOperation];
    blend->alpha_op = ops[ca.alphaBlendOperation];
    return nx_blend_factor(ca.sourceRGBBlendFactor, true, &blend->src_rgb) &&
           nx_blend_factor(ca.destinationRGBBlendFactor, false, &blend->dst_rgb) &&
           nx_blend_factor(ca.sourceAlphaBlendFactor, true, &blend->src_alpha) &&
           nx_blend_factor(ca.destinationAlphaBlendFactor, false, &blend->dst_alpha);
}

- (id<MTLRenderPipelineState>)newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)descriptor
                                                              error:(NSError **)err
{
    if (!descriptor)
        return nx_fail(err, @"NativeXe: nil render pipeline descriptor");
    id<MTLFunction> rawVf = descriptor.vertexFunction;
    id<MTLFunction> rawFf = descriptor.fragmentFunction;
    NXFunction *vf = [self nx_resolveFunction:rawVf error:err];
    NXFunction *ff = rawFf ? [self nx_resolveFunction:rawFf error:err] : nil;
    if (!rawFf && vf) {
        /* 仅写深度/模板的管线（如 RenderBox path_edges_vertex）或 rasterizationEnabled=NO：
         * 合成并缓存一个无副作用的空片元函数，让管线顺利编译执行。 */
        static NSMutableDictionary<NSValue *, id<MTLFunction>> *s_empty_fs = nil;
        static os_unfair_lock s_empty_fs_lock = OS_UNFAIR_LOCK_INIT;
        os_unfair_lock_lock(&s_empty_fs_lock);
        if (!s_empty_fs)
            s_empty_fs = [NSMutableDictionary new];
        NSValue *devKey = [NSValue valueWithPointer:(__bridge const void *)self];
        id<MTLFunction> cached = s_empty_fs[devKey];
        os_unfair_lock_unlock(&s_empty_fs_lock);
        if (!cached) {
            NSError *ee = nil;
            NSString *src = @"#include <metal_stdlib>\nusing namespace metal;\n"
                             "fragment float4 nx_empty_fs() { return float4(0.0); }\n";
            id<MTLLibrary> elib = [self newLibraryWithSource:src options:nil error:&ee];
            cached = elib ? [elib newFunctionWithName:@"nx_empty_fs"] : nil;
            if (cached) {
                os_unfair_lock_lock(&s_empty_fs_lock);
                s_empty_fs[devKey] = cached;
                os_unfair_lock_unlock(&s_empty_fs_lock);
            }
        }
        ff = [cached isKindOfClass:[NXFunction class]] ? (NXFunction *)cached : nil;
    }
    if (!vf || !ff) {
        static uint32_t s_flog = 0;
        if (__atomic_fetch_add(&s_flog, 1, __ATOMIC_RELAXED) < 16) {
            nx_oslog_msg("foreign-fn: vf=%s(%s dev=%p) ff=%s(%s dev=%p) self=%p",
                         rawVf ? (rawVf.name.UTF8String ?: "?") : "nil",
                         rawVf ? class_getName([rawVf class]) : "-",
                         rawVf ? (__bridge void *)rawVf.device : NULL,
                         rawFf ? (rawFf.name.UTF8String ?: "?") : "nil",
                         rawFf ? class_getName([rawFf class]) : "-",
                         rawFf ? (__bridge void *)rawFf.device : NULL,
                         (__bridge void *)self);
        }
        return (err && *err) ? nil : nx_fail(err, @"NativeXe: vertex/fragment function is not from this device");
    }
    MTLRenderPipelineColorAttachmentDescriptor *ca = descriptor.colorAttachments[0];
    MTLPixelFormat fmt = ca ? ca.pixelFormat : MTLPixelFormatInvalid;
    const MTLPixelFormat depthFmt = descriptor.depthAttachmentPixelFormat;
    const MTLPixelFormat stencilFmt = descriptor.stencilAttachmentPixelFormat;
    const bool noColorTarget = (fmt == MTLPixelFormatInvalid);
    const bool rasterDisabled = !descriptor.rasterizationEnabled;
    if (noColorTarget) {
        if (!rasterDisabled && depthFmt == MTLPixelFormatInvalid && stencilFmt == MTLPixelFormatInvalid)
            return nx_pso_fail(err, @"NativeXe: render pipeline has no color, depth, or stencil format");
        fmt = MTLPixelFormatBGRA8Unorm;
    } else if (!nx_mtl_format_renderable(fmt)) {
        return nx_pso_fail(err, [NSString stringWithFormat:@"NativeXe: unsupported pipeline color format %lu",
                                 (unsigned long)fmt]);
    }
    const NSUInteger rasterSamples = descriptor.rasterSampleCount ? descriptor.rasterSampleCount : 1;
    if (rasterSamples != 1 && rasterSamples != 2 && rasterSamples != 4)
        return nx_pso_fail(err, [NSString stringWithFormat:@"NativeXe: unsupported rasterSampleCount %lu",
                                 (unsigned long)rasterSamples]);
    const bool depthOk = depthFmt == MTLPixelFormatInvalid ||
                         depthFmt == MTLPixelFormatDepth32Float ||
                         depthFmt == MTLPixelFormatDepth16Unorm ||
                         depthFmt == MTLPixelFormatDepth32Float_Stencil8 ||
                         depthFmt == MTLPixelFormatDepth24Unorm_Stencil8;
    const bool stencilOk = stencilFmt == MTLPixelFormatInvalid ||
                           stencilFmt == MTLPixelFormatStencil8 ||
                           stencilFmt == MTLPixelFormatDepth32Float_Stencil8 ||
                           stencilFmt == MTLPixelFormatDepth24Unorm_Stencil8;
    const bool depthCombined = depthFmt == MTLPixelFormatDepth32Float_Stencil8 ||
                               depthFmt == MTLPixelFormatDepth24Unorm_Stencil8;
    const bool stencilCombined = stencilFmt == MTLPixelFormatDepth32Float_Stencil8 ||
                                 stencilFmt == MTLPixelFormatDepth24Unorm_Stencil8;
    if (!depthOk || !stencilOk ||
        (depthCombined && stencilFmt != MTLPixelFormatInvalid && depthFmt != stencilFmt) ||
        (stencilCombined && depthFmt != MTLPixelFormatInvalid && depthFmt != stencilFmt))
        return nx_pso_fail(err, [NSString stringWithFormat:@"NativeXe: unsupported or mismatched depth=%lu/stencil=%lu format",
                                 (unsigned long)depthFmt, (unsigned long)stencilFmt]);
    MTLRenderPipelineColorAttachmentDescriptor *ca1 = descriptor.colorAttachments[1];
    const bool hasActiveCA1 = ca1 && ca1.pixelFormat != MTLPixelFormatInvalid &&
                              ca1.writeMask != MTLColorWriteMaskNone;
    if (hasActiveCA1 && !nx_mtl_format_renderable(ca1.pixelFormat))
        return nx_fail(err, [NSString stringWithFormat:@"NativeXe: unsupported pipeline color[1] format %lu",
                             (unsigned long)ca1.pixelFormat]);
    for (NSUInteger i = 2; i < NX_MAX_COLOR_TARGETS; i++) {
        MTLRenderPipelineColorAttachmentDescriptor *extra = descriptor.colorAttachments[i];
        const bool active = extra && extra.pixelFormat != MTLPixelFormatInvalid &&
                            extra.writeMask != MTLColorWriteMaskNone;
        if (active && !nx_mtl_format_renderable(extra.pixelFormat))
            return nx_fail(err, [NSString stringWithFormat:@"NativeXe: unsupported pipeline color[%lu] format %lu",
                                 (unsigned long)i, (unsigned long)extra.pixelFormat]);
    }

    NXRenderPipelineState *ps = [NXRenderPipelineState new];
    if (noColorTarget) {
        ps->_blend.disable_mask = 0xf;
    } else if (!nx_blend_attachment(ca, &ps->_blend)) {
        static uint32_t s_blog = 0;
        if (__atomic_fetch_add(&s_blog, 1, __ATOMIC_RELAXED) < 16)
            nx_oslog_msg("bad-blend[0]: fmt=%lu mask=0x%lx en=%d op=%lu/%lu rgb=%lu,%lu a=%lu,%lu",
                         (unsigned long)fmt, (unsigned long)ca.writeMask, (int)ca.blendingEnabled,
                         (unsigned long)ca.rgbBlendOperation, (unsigned long)ca.alphaBlendOperation,
                         (unsigned long)ca.sourceRGBBlendFactor, (unsigned long)ca.destinationRGBBlendFactor,
                         (unsigned long)ca.sourceAlphaBlendFactor, (unsigned long)ca.destinationAlphaBlendFactor);
        return nx_fail(err, @"NativeXe: unsupported color write mask or blend configuration");
    }
    if (hasActiveCA1) {
        if (!nx_blend_attachment(ca1, &ps->_blend1)) {
            static uint32_t s_blog1 = 0;
            if (__atomic_fetch_add(&s_blog1, 1, __ATOMIC_RELAXED) < 16)
                nx_oslog_msg("bad-blend[1]: fmt=%lu mask=0x%lx en=%d op=%lu/%lu rgb=%lu,%lu a=%lu,%lu",
                             (unsigned long)ca1.pixelFormat, (unsigned long)ca1.writeMask, (int)ca1.blendingEnabled,
                             (unsigned long)ca1.rgbBlendOperation, (unsigned long)ca1.alphaBlendOperation,
                             (unsigned long)ca1.sourceRGBBlendFactor, (unsigned long)ca1.destinationRGBBlendFactor,
                             (unsigned long)ca1.sourceAlphaBlendFactor, (unsigned long)ca1.destinationAlphaBlendFactor);
            return nx_fail(err, @"NativeXe: unsupported color[1] write mask or blend configuration");
        }
        ps->_pixelFormat1 = ca1.pixelFormat;
    } else {
        ps->_blend1.disable_mask = 0xf;
        ps->_pixelFormat1 = MTLPixelFormatInvalid;
    }
    for (NSUInteger i = 2; i < NX_MAX_COLOR_TARGETS; i++) {
        MTLRenderPipelineColorAttachmentDescriptor *extra = descriptor.colorAttachments[i];
        const bool active = extra && extra.pixelFormat != MTLPixelFormatInvalid &&
                            extra.writeMask != MTLColorWriteMaskNone;
        if (active) {
            if (!nx_blend_attachment(extra, &ps->_blendExtra[i]))
                return nx_fail(err, [NSString stringWithFormat:
                    @"NativeXe: unsupported color[%lu] write mask or blend configuration",
                    (unsigned long)i]);
            ps->_pixelFormatExtra[i] = extra.pixelFormat;
        } else {
            ps->_blendExtra[i].disable_mask = 0xf;
            ps->_pixelFormatExtra[i] = MTLPixelFormatInvalid;
        }
    }
    ps->_device = self;
    ps->_rasterSampleCount = rasterSamples;
    ps->_alphaToCoverage = descriptor.alphaToCoverageEnabled ? YES : NO;
    ps->_alphaToOne = descriptor.alphaToOneEnabled ? YES : NO;
    ps->_rasterizationDisabled = rasterDisabled ? YES : NO;
    ps->_vertexFunction = (NXFunction *)vf;
    ps->_fragmentFunction = (NXFunction *)ff;
    {
        MTLLinkedFunctions *vl = descriptor.vertexLinkedFunctions;
        MTLLinkedFunctions *fl = descriptor.fragmentLinkedFunctions;
        NSMutableArray *va = [NSMutableArray array], *fa = [NSMutableArray array];
        for (id f in vl.functions) [va addObject:f];
        for (id f in vl.privateFunctions) [va addObject:f];
        for (NSArray *g in vl.groups.allValues)
            if ([g isKindOfClass:[NSArray class]]) [va addObjectsFromArray:g];
        for (id f in fl.functions) [fa addObject:f];
        for (id f in fl.privateFunctions) [fa addObject:f];
        for (NSArray *g in fl.groups.allValues)
            if ([g isKindOfClass:[NSArray class]]) [fa addObjectsFromArray:g];
        for (NSArray *arr in @[va, fa]) {
            for (id f in arr) {
                if (![f isKindOfClass:[NXFunction class]])
                    nx_oslog_msg("render pipeline: linked function '%s' is %s (not NXFunction)",
                                 [[f name] UTF8String] ?: "?", class_getName([f class]));
            }
        }
        ps->_vertexLinked = va.count ? [va copy] : nil;
        ps->_fragmentLinked = fa.count ? [fa copy] : nil;
    }
    ps->_pixelFormat = fmt;
    ps->_depthFormat = depthFmt;
    ps->_stencilFormat = stencilFmt;
    ps->_label = [descriptor.label copy];
    if ([ps nx_compileWithError:err] != 0) {
        static uint32_t s_clog = 0;
        if (__atomic_fetch_add(&s_clog, 1, __ATOMIC_RELAXED) < 64) {
            nx_oslog_msg("pso-compile-fail: vf=%s ff=%s err=%s",
                         vf.name.UTF8String ?: "?", ff.name.UTF8String ?: "?",
                         (err && *err) ? ((*err).localizedDescription.UTF8String ?: "?") : "-");
        }
        return nil;
    }
    if ((ps->_fs_bin.ps.computed_depth_mode || ps->_fs_bin.ps.computed_stencil) &&
        ((ps->_fs_bin.ps.computed_depth_mode && depthFmt == MTLPixelFormatInvalid) ||
         (ps->_fs_bin.ps.computed_stencil && stencilFmt == MTLPixelFormatInvalid))) {
        return nx_pso_fail(err, @"NativeXe: fragment shader writes depth/stencil without a matching attachment format");
    }
    const nx_vs_meta &vsm = ps->_vs_bin.vs;
    if (vsm.input_count) {
        MTLVertexDescriptor *vertex = descriptor.vertexDescriptor;
        if (!vertex || vsm.input_count > NX_CMD_MAX_VERTEX_ATTRIBUTES)
            return nx_pso_fail(err, @"NativeXe: missing vertex descriptor or too many vertex inputs");
        ps->_vertexBufferCount = 0;
        for (unsigned slot = 0; slot < vsm.input_count; slot++) {
            const unsigned loc = vsm.input_metal_index[slot];
            MTLVertexAttributeDescriptor *attr = vertex.attributes[loc];
            if (!attr)
                return nx_pso_fail(err, [NSString stringWithFormat:
                    @"NativeXe: missing vertex attribute descriptor at %u", loc]);
            const NSUInteger bufferIndex = attr.bufferIndex;
            if (bufferIndex >= NX_MAX_RENDER_BUFFERS)
                return nx_pso_fail(err, [NSString stringWithFormat:
                    @"NativeXe: vertex input buffer index %lu out of range at attribute %u",
                    (unsigned long)bufferIndex, loc]);
            uint32_t vbSlot = UINT32_MAX;
            for (uint32_t bi = 0; bi < ps->_vertexBufferCount; bi++) {
                if (ps->_vertexBufferMetalIndices[bi] == bufferIndex) {
                    vbSlot = bi;
                    break;
                }
            }
            if (vbSlot == UINT32_MAX) {
                if (ps->_vertexBufferCount >= NX_CMD_MAX_VERTEX_BUFFERS)
                    return nx_pso_fail(err, @"NativeXe: too many vertex buffers");
                MTLVertexBufferLayoutDescriptor *layout = vertex.layouts[bufferIndex];
                const BOOL constantStep = layout && layout.stepFunction == MTLVertexStepFunctionConstant &&
                                          layout.stepRate == 0;
                const BOOL perVertex = layout && layout.stepFunction == MTLVertexStepFunctionPerVertex &&
                                       layout.stepRate == 1;
                const BOOL perInstance = layout && layout.stepFunction == MTLVertexStepFunctionPerInstance &&
                                         layout.stepRate >= 1 && layout.stepRate <= 0x7fffffffu;
                if (!layout || (!constantStep && !perVertex && !perInstance) ||
                    (!constantStep && layout.stride == 0) || layout.stride > 4095)
                    return nx_pso_fail(err, [NSString stringWithFormat:
                        @"NativeXe: unsupported vertex layout at buffer(%lu): stride=%lu step=%lu rate=%lu (attr=%u fmt=%lu off=%lu)",
                        (unsigned long)bufferIndex, (unsigned long)layout.stride,
                        (unsigned long)layout.stepFunction, (unsigned long)layout.stepRate,
                        loc, (unsigned long)attr.format, (unsigned long)attr.offset]);
                vbSlot = ps->_vertexBufferCount++;
                ps->_vertexBufferMetalIndices[vbSlot] = bufferIndex;
                ps->_vertexBufferStrides[vbSlot] = constantStep ? 0u : (uint32_t)layout.stride;
                ps->_vertexBufferStepRates[vbSlot] = perInstance ? (uint32_t)layout.stepRate : 0u;
            }
            nx_cmd_vertex_format format;
            NSUInteger size = 0;
            if (!nx_mtl_vertex_format(attr.format, &format, &size)) {
                return nx_pso_fail(err, [NSString stringWithFormat:
                    @"NativeXe: unsupported vertex format %lu at attribute %u (buf=%lu off=%lu)",
                    (unsigned long)attr.format, loc, (unsigned long)bufferIndex, (unsigned long)attr.offset]);
            }
            const uint32_t stride = ps->_vertexBufferStrides[vbSlot];
            if (attr.offset > 2047 || (stride > 0 && attr.offset + size > stride))
                return nx_pso_fail(err, [NSString stringWithFormat:
                    @"NativeXe: unsupported vertex attribute layout at %u: buf=%lu fmt=%lu off=%lu size=%lu stride=%u",
                    loc, (unsigned long)bufferIndex, (unsigned long)attr.format,
                    (unsigned long)attr.offset, (unsigned long)size, stride]);
            ps->_vertexAttributes[loc] = { (uint32_t)attr.offset, format, (uint8_t)vbSlot };
        }
    }
    return ps;
}

- (id<MTLRenderPipelineState>)newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)descriptor
                                                           options:(MTLPipelineOption)options
                                                        reflection:(MTLAutoreleasedRenderPipelineReflection *)reflection
                                                             error:(NSError **)err
{
    /* RenderBox / AppleMetalOpenGLRenderer (GLDRendererMetal) 走 4 参数版本：
     * GLDRendererMetal 通过 reflection.vertexArguments / fragmentArguments 获取
     * programUniformBufferMtlIndex 与 texture/sampler 槽位，返回 nil 会导致所有 uniform buffer 均未绑定。 */
    (void)options;
    id<MTLRenderPipelineState> ps = [self newRenderPipelineStateWithDescriptor:descriptor error:err];
    if (reflection) {
        if (ps) {
            NXFunction *vf = [self nx_resolveFunction:descriptor.vertexFunction error:NULL];
            NXFunction *ff = descriptor.fragmentFunction
                ? [self nx_resolveFunction:descriptor.fragmentFunction error:NULL]
                : nil;
            NXRenderPipelineReflection *refl = [NXRenderPipelineReflection new];
            refl->_vertexArguments = nx_build_arguments_for_function(vf);
            refl->_fragmentArguments = nx_build_arguments_for_function(ff);
            *reflection = (MTLRenderPipelineReflection *)refl;
            static int s_reflLogged = 0;
            if (s_reflLogged < 8) {
                s_reflLogged++;
                NSMutableString *vs = [NSMutableString new];
                for (NXArgument *a in refl->_vertexArguments)
                    [vs appendFormat:@"%@(%lu:%lu sz=%lu act=%d) ",
                     a->_name, (unsigned long)a->_type, (unsigned long)a->_index,
                     (unsigned long)a->_bufferDataSize, a->_active ? 1 : 0];
                NSMutableString *fs = [NSMutableString new];
                for (NXArgument *a in refl->_fragmentArguments)
                    [fs appendFormat:@"%@(%lu:%lu sz=%lu act=%d) ",
                     a->_name, (unsigned long)a->_type, (unsigned long)a->_index,
                     (unsigned long)a->_bufferDataSize, a->_active ? 1 : 0];
                nx_oslog_msg("refl-render #%d: vs=[%s] fs=[%s]",
                             s_reflLogged, vs.UTF8String, fs.UTF8String);
            }
        } else {
            *reflection = nil;
        }
    }
    return ps;
}

- (void)newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)descriptor
                           completionHandler:(MTLNewRenderPipelineStateCompletionHandler)completionHandler
{
    MTLRenderPipelineDescriptor *descCopy = [descriptor copy];
    MTLNewRenderPipelineStateCompletionHandler cb = [completionHandler copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *e = nil;
        id<MTLRenderPipelineState> ps = [self newRenderPipelineStateWithDescriptor:descCopy error:&e];
        if (cb)
            cb(ps, e);
    });
}

- (void)newRenderPipelineStateWithDescriptor:(MTLRenderPipelineDescriptor *)descriptor
                                     options:(MTLPipelineOption)options
                           completionHandler:(MTLNewRenderPipelineStateWithReflectionCompletionHandler)completionHandler
{
    MTLRenderPipelineDescriptor *descCopy = [descriptor copy];
    MTLNewRenderPipelineStateWithReflectionCompletionHandler cb = [completionHandler copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *e = nil;
        MTLRenderPipelineReflection *refl = nil;
        id<MTLRenderPipelineState> ps = [self newRenderPipelineStateWithDescriptor:descCopy
                                                                           options:options
                                                                        reflection:&refl
                                                                             error:&e];
        if (cb)
            cb(ps, refl, e);
    });
}

- (NXRenderPipelineState *)nx_clearPipelineWithColorFormat:(MTLPixelFormat)colorFormat
                                                writeColor:(BOOL)writeColor
                                                     color:(MTLClearColor)color
                                               depthFormat:(MTLPixelFormat)depthFormat
                                                writeDepth:(BOOL)writeDepth
                                                clearDepth:(float)depthValue
                                             stencilFormat:(MTLPixelFormat)stencilFormat
                                              writeStencil:(BOOL)writeStencil
                                            clearStencil:(uint8_t)stencilValue
                                                     error:(NSError **)err
{
    if (!nx_mtl_format_renderable(colorFormat))
        return nx_fail(err, @"NativeXe: unsupported clear format");
    if ((writeDepth && depthFormat == MTLPixelFormatInvalid) ||
        (writeStencil && stencilFormat == MTLPixelFormatInvalid))
        return nx_fail(err, @"NativeXe: clear writes an absent depth/stencil attachment");

    const float c[4] = { (float)color.red, (float)color.green,
                         (float)color.blue, (float)color.alpha };
    (void)c;
    (void)depthValue;
    (void)stencilValue;
    struct ClearFastKey {
        uint64_t colorFmt, depthFmt, stencilFmt;
        uint8_t flags;
        bool operator==(const ClearFastKey &o) const {
            return colorFmt == o.colorFmt && depthFmt == o.depthFmt &&
                   stencilFmt == o.stencilFmt && flags == o.flags;
        }
    };
    const ClearFastKey fkey = {
        (uint64_t)colorFormat, (uint64_t)depthFormat, (uint64_t)stencilFormat,
        (uint8_t)((writeColor ? 1u : 0u) | (writeDepth ? 2u : 0u) | (writeStencil ? 4u : 0u))
    };
    static struct {
        NXDevice *dev;
        ClearFastKey key;
        __unsafe_unretained NXRenderPipelineState *ps;
    } fast[16] = {};
    static unsigned nextSlot = 0;
    os_unfair_lock_lock(&_clearPipelineCacheLock);
    for (unsigned i = 0; i < 16; i++) {
        if (fast[i].dev == self && fast[i].ps && fast[i].key == fkey) {
            NXRenderPipelineState *hit = fast[i].ps;
            os_unfair_lock_unlock(&_clearPipelineCacheLock);
            return hit;
        }
    }
    os_unfair_lock_unlock(&_clearPipelineCacheLock);
    NSString *key = [NSString stringWithFormat:@"%lu:%d:%lu:%d:%lu:%d",
                     (unsigned long)colorFormat, writeColor ? 1 : 0,
                     (unsigned long)depthFormat, writeDepth ? 1 : 0,
                     (unsigned long)stencilFormat, writeStencil ? 1 : 0];
    os_unfair_lock_lock(&_clearPipelineCacheLock);
    NXRenderPipelineState *cached = _clearPipelineCache ? _clearPipelineCache[key] : nil;
    if (cached) {
        fast[nextSlot++ & 15u] = { self, fkey, cached };
        os_unfair_lock_unlock(&_clearPipelineCacheLock);
        return cached;
    }
    os_unfair_lock_unlock(&_clearPipelineCacheLock);

    NSMutableString *src = [NSMutableString stringWithFormat:
        @"#include <metal_stdlib>\n"
         "using namespace metal;\n"
         "struct NxClearParams { float4 color; float depth; uint stencil; uint2 _pad; };\n"
         "struct NxClearVsOut { float4 pos [[position]]; };\n"
         "vertex NxClearVsOut nx_clear_vs(uint vid [[vertex_id]]) {\n"
         "    float2 p = float2((vid == 1) ? 3.0 : -1.0, (vid == 2) ? 3.0 : -1.0);\n"
         "    NxClearVsOut o; o.pos = float4(p, 0.0, 1.0); return o;\n"
         "}\n"];
    if (!writeDepth && !writeStencil) {
        [src appendString:@"fragment float4 nx_clear_fs(constant NxClearParams &p [[buffer(0)]]) {\n"
                           "    return p.color;\n"
                           "}\n"];
    } else {
        [src appendString:@"struct NxClearOut { float4 color [[color(0)]];"];
        if (writeDepth)
            [src appendString:@" float depth [[depth(any)]];"];
        if (writeStencil)
            [src appendString:@" uint stencil [[stencil]];"];
        [src appendString:@" };\n"];
        [src appendString:@"fragment NxClearOut nx_clear_fs(constant NxClearParams &p [[buffer(0)]]) {\n"
                           "    NxClearOut o; o.color = p.color;"];
        if (writeDepth)
            [src appendString:@" o.depth = p.depth;"];
        if (writeStencil)
            [src appendString:@" o.stencil = p.stencil;"];
        [src appendString:@" return o;\n}\n"];
    }

    NSError *e = nil;
    id<MTLLibrary> lib = [self newLibraryWithSource:src options:nil error:&e];
    if (!lib)
        return nx_fail(err, [NSString stringWithFormat:@"NativeXe: clear shader compile failed: %@",
                             e ? e.localizedDescription : @"?"]);
    id<MTLFunction> vf = [lib newFunctionWithName:@"nx_clear_vs"];
    id<MTLFunction> ff = [lib newFunctionWithName:@"nx_clear_fs"];
    if (![vf isKindOfClass:[NXFunction class]] || ![ff isKindOfClass:[NXFunction class]])
        return nx_fail(err, @"NativeXe: clear library missing entry points");

    MTLRenderPipelineDescriptor *desc = [MTLRenderPipelineDescriptor new];
    desc.vertexFunction = vf;
    desc.fragmentFunction = ff;
    desc.colorAttachments[0].pixelFormat = colorFormat;
    if (!writeColor)
        desc.colorAttachments[0].writeMask = 0;
    desc.depthAttachmentPixelFormat = depthFormat;
    desc.stencilAttachmentPixelFormat = stencilFormat;
    id<MTLRenderPipelineState> state = [self newRenderPipelineStateWithDescriptor:desc error:err];
    if (!state)
        return nil;
    NXRenderPipelineState *ps = (NXRenderPipelineState *)state;
    ps->_label = @"NativeXe clear";
    os_unfair_lock_lock(&_clearPipelineCacheLock);
    if (!_clearPipelineCache)
        _clearPipelineCache = [NSMutableDictionary new];
    NXRenderPipelineState *existing = _clearPipelineCache[key];
    if (existing) {
        ps = existing;
    } else {
        _clearPipelineCache[key] = ps;
    }
    fast[nextSlot++ & 7u] = { self, fkey, ps };
    os_unfair_lock_unlock(&_clearPipelineCacheLock);
    return ps;
}

- (id<MTLDepthStencilState>)newDepthStencilStateWithDescriptor:(MTLDepthStencilDescriptor *)descriptor
{
    if (!descriptor)
        return nil;
    auto map_stencil = [](MTLStencilDescriptor *src, nx_cmd_stencil_face *dst) {
        if (!src)
            return false;
        dst->compare = (uint8_t)src.stencilCompareFunction;
        dst->fail = (uint8_t)src.stencilFailureOperation;
        dst->depth_fail = (uint8_t)src.depthFailureOperation;
        dst->pass = (uint8_t)src.depthStencilPassOperation;
        dst->read_mask = (uint8_t)(src.readMask & 0xffu);
        dst->write_mask = (uint8_t)(src.writeMask & 0xffu);
        return dst->compare < NX_CMP_COUNT && dst->fail < NX_STENCIL_OP_COUNT &&
               dst->depth_fail < NX_STENCIL_OP_COUNT && dst->pass < NX_STENCIL_OP_COUNT;
    };
    NXDepthStencilState *ds = [NXDepthStencilState new];
    ds->_device = self;
    ds->_label = [descriptor.label copy];
    ds->_depth_compare = (uint8_t)descriptor.depthCompareFunction;
    ds->_depth_write = descriptor.depthWriteEnabled ? YES : NO;
    MTLStencilDescriptor *front = descriptor.frontFaceStencil;
    MTLStencilDescriptor *back = descriptor.backFaceStencil;
    nx_cmd_stencil_face f{}, b{};
    if (!map_stencil(front, &f) || !map_stencil(back, &b) ||
        ds->_depth_compare >= NX_CMP_COUNT)
        return nil;
    ds->_front = f;
    ds->_back = b;
    ds->_double_sided = !(front == back ||
        (f.compare == b.compare && f.fail == b.fail && f.depth_fail == b.depth_fail &&
         f.pass == b.pass && f.read_mask == b.read_mask && f.write_mask == b.write_mask));
    return ds;
}

@end

struct NXArgSlot {
    uint32_t index;
    uint32_t offset;
    uint32_t elemSize;
    uint32_t arrayLength;
};

static void nx_arg_type_size_align(MTLDataType dt, uint32_t *outSize, uint32_t *outAlign)
{
    switch (dt) {
    case MTLDataTypeBool:
    case MTLDataTypeChar:
    case MTLDataTypeUChar:
        *outSize = 1; *outAlign = 1; return;
    case MTLDataTypeBool2:
    case MTLDataTypeChar2:
    case MTLDataTypeUChar2:
    case MTLDataTypeShort:
    case MTLDataTypeUShort:
    case MTLDataTypeHalf:
        *outSize = 2; *outAlign = 2; return;
    case MTLDataTypeBool3:
    case MTLDataTypeChar3:
    case MTLDataTypeUChar3:
    case MTLDataTypeBool4:
    case MTLDataTypeChar4:
    case MTLDataTypeUChar4:
    case MTLDataTypeShort2:
    case MTLDataTypeUShort2:
    case MTLDataTypeHalf2:
    case MTLDataTypeInt:
    case MTLDataTypeUInt:
    case MTLDataTypeFloat:
        *outSize = 4; *outAlign = 4; return;
    case MTLDataTypeShort3:
    case MTLDataTypeUShort3:
    case MTLDataTypeHalf3:
    case MTLDataTypeShort4:
    case MTLDataTypeUShort4:
    case MTLDataTypeHalf4:
    case MTLDataTypeInt2:
    case MTLDataTypeUInt2:
    case MTLDataTypeFloat2:
    case MTLDataTypeLong:
    case MTLDataTypeULong:
        *outSize = 8; *outAlign = 8; return;
    case MTLDataTypeInt3:
    case MTLDataTypeUInt3:
    case MTLDataTypeFloat3:
    case MTLDataTypeInt4:
    case MTLDataTypeUInt4:
    case MTLDataTypeFloat4:
    case MTLDataTypeLong2:
    case MTLDataTypeULong2:
        *outSize = 16; *outAlign = 16; return;
    case MTLDataTypeFloat2x2:
        *outSize = 16; *outAlign = 8; return;
    case MTLDataTypeFloat3x3:
        *outSize = 48; *outAlign = 16; return;
    case MTLDataTypeFloat4x4:
        *outSize = 64; *outAlign = 16; return;
    case MTLDataTypeTexture:
    case MTLDataTypeSampler:
    case MTLDataTypePointer:
    case MTLDataTypeRenderPipeline:
    case MTLDataTypeComputePipeline:
    case MTLDataTypeIndirectCommandBuffer:
    case MTLDataTypeVisibleFunctionTable:
    case MTLDataTypeIntersectionFunctionTable:
    case MTLDataTypePrimitiveAccelerationStructure:
    case MTLDataTypeInstanceAccelerationStructure:
    default:
        *outSize = 8; *outAlign = 8; return;
    }
}

@interface NXArgumentEncoder : NSObject <MTLArgumentEncoder> {
@public
    NXDevice *_device;
    NSString *_label;
    std::vector<NXArgSlot> _slots;
    NSUInteger _encodedLength;
    NSUInteger _alignment;
    NXBuffer *_argBuffer;
    NSUInteger _argOffset;
}
@end

@implementation NXArgumentEncoder

+ (BOOL)resolveInstanceMethod:(SEL)sel
{
    if (nx_install_protocol_stub(self, @protocol(MTLArgumentEncoder), sel))
        return YES;
    if (nx_install_catchall_stub(self, sel))
        return YES;
    return [super resolveInstanceMethod:sel];
}

- (id<MTLDevice>)device { return _device; }
- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)label { _label = [label copy]; }
- (NSUInteger)encodedLength { return _encodedLength; }
- (NSUInteger)alignment { return _alignment; }

- (uint8_t *)nx_slotPtrAtIndex:(NSUInteger)index
{
    if (!_argBuffer)
        return NULL;
    uint8_t *base = (uint8_t *)[_argBuffer contents];
    if (!base)
        return NULL;
    for (const auto &s : _slots) {
        if (index >= s.index && index < s.index + s.arrayLength) {
            size_t off = _argOffset + s.offset + (size_t)(index - s.index) * s.elemSize;
            if (off + s.elemSize <= _argBuffer->_length)
                return base + off;
            return NULL;
        }
    }
    return NULL;
}

- (void)setArgumentBuffer:(id<MTLBuffer>)argumentBuffer offset:(NSUInteger)offset
{
    _argBuffer = [argumentBuffer isKindOfClass:[NXBuffer class]] ? (NXBuffer *)argumentBuffer : nil;
    _argOffset = offset;
}

- (void)setArgumentBuffer:(id<MTLBuffer>)argumentBuffer
              startOffset:(NSUInteger)startOffset
             arrayElement:(NSUInteger)arrayElement
{
    [self setArgumentBuffer:argumentBuffer offset:startOffset + arrayElement * _encodedLength];
}

- (void)setBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index
{
    if (_argBuffer) {
        NXBuffer *nb = [buffer isKindOfClass:[NXBuffer class]] ? (NXBuffer *)buffer : nil;
        [_argBuffer nx_setArgBufEntryAtOffset:_argOffset
                                         slot:index
                                         kind:NX_ARGBUF_BUFFER
                                     resource:nb
                                 bufferOffset:offset];
    }
    uint8_t *p = [self nx_slotPtrAtIndex:index];
    if (!p)
        return;
    uint64_t va = 0;
    if ([buffer isKindOfClass:[NXBuffer class]]) {
        NXBuffer *nb = (NXBuffer *)buffer;
        if (nb->_bo)
            va = nx_bo_gpu_addr(nb->_bo) + offset;
    }
    memcpy(p, &va, sizeof(va));
}

- (void)setBuffers:(const id<MTLBuffer> __nullable [__nonnull])buffers offsets:(const NSUInteger [__nonnull])offsets withRange:(NSRange)range
{
    for (NSUInteger i = 0; i < range.length; i++)
        [self setBuffer:buffers[i] offset:offsets[i] atIndex:range.location + i];
}

- (void)setTexture:(id<MTLTexture>)texture atIndex:(NSUInteger)index
{
    if (_argBuffer) {
        NXTexture *nt = [texture isKindOfClass:[NXTexture class]] ? (NXTexture *)texture : nil;
        [_argBuffer nx_setArgBufEntryAtOffset:_argOffset
                                         slot:index
                                         kind:NX_ARGBUF_TEXTURE
                                     resource:nt
                                 bufferOffset:0];
    }
    uint8_t *p = [self nx_slotPtrAtIndex:index];
    if (!p)
        return;
    uint64_t val = 0;
    if ([texture isKindOfClass:[NXTexture class]]) {
        NXTexture *nt = (NXTexture *)texture;
        val = nt->_bo ? nx_bo_gpu_addr(nt->_bo) : (uint64_t)(uintptr_t)nt;
    }
    memcpy(p, &val, sizeof(val));
}

- (void)setTextures:(const id<MTLTexture> __nullable [__nonnull])textures withRange:(NSRange)range
{
    for (NSUInteger i = 0; i < range.length; i++)
        [self setTexture:textures[i] atIndex:range.location + i];
}

- (void)setSamplerState:(id<MTLSamplerState>)sampler atIndex:(NSUInteger)index
{
    if (_argBuffer) {
        NXSamplerState *ns = [sampler isKindOfClass:[NXSamplerState class]] ? (NXSamplerState *)sampler : nil;
        [_argBuffer nx_setArgBufEntryAtOffset:_argOffset
                                         slot:index
                                         kind:NX_ARGBUF_SAMPLER
                                     resource:ns
                                 bufferOffset:0];
    }
    uint8_t *p = [self nx_slotPtrAtIndex:index];
    if (!p)
        return;
    uint64_t val = (uint64_t)(uintptr_t)sampler;
    memcpy(p, &val, sizeof(val));
}

- (void)setSamplerStates:(const id<MTLSamplerState> __nullable [__nonnull])samplers withRange:(NSRange)range
{
    for (NSUInteger i = 0; i < range.length; i++)
        [self setSamplerState:samplers[i] atIndex:range.location + i];
}

- (void *)constantDataAtIndex:(NSUInteger)index
{
    return [self nx_slotPtrAtIndex:index];
}

- (void)setRenderPipelineState:(id<MTLRenderPipelineState>)pipeline atIndex:(NSUInteger)index
{
    uint8_t *p = [self nx_slotPtrAtIndex:index];
    if (!p)
        return;
    uint64_t val = (uint64_t)(uintptr_t)pipeline;
    memcpy(p, &val, sizeof(val));
}

- (void)setRenderPipelineStates:(const id<MTLRenderPipelineState> __nullable [__nonnull])pipelines withRange:(NSRange)range
{
    for (NSUInteger i = 0; i < range.length; i++)
        [self setRenderPipelineState:pipelines[i] atIndex:range.location + i];
}

- (void)setComputePipelineState:(id<MTLComputePipelineState>)pipeline atIndex:(NSUInteger)index
{
    uint8_t *p = [self nx_slotPtrAtIndex:index];
    if (!p)
        return;
    uint64_t val = (uint64_t)(uintptr_t)pipeline;
    memcpy(p, &val, sizeof(val));
}

- (void)setComputePipelineStates:(const id<MTLComputePipelineState> __nullable [__nonnull])pipelines withRange:(NSRange)range
{
    for (NSUInteger i = 0; i < range.length; i++)
        [self setComputePipelineState:pipelines[i] atIndex:range.location + i];
}

- (void)setIndirectCommandBuffer:(id<MTLIndirectCommandBuffer>)indirectCommandBuffer atIndex:(NSUInteger)index
{
    uint8_t *p = [self nx_slotPtrAtIndex:index];
    if (!p)
        return;
    uint64_t val = (uint64_t)(uintptr_t)indirectCommandBuffer;
    memcpy(p, &val, sizeof(val));
}

- (void)setIndirectCommandBuffers:(const id<MTLIndirectCommandBuffer> __nullable [__nonnull])buffers withRange:(NSRange)range
{
    for (NSUInteger i = 0; i < range.length; i++)
        [self setIndirectCommandBuffer:buffers[i] atIndex:range.location + i];
}

- (id<MTLArgumentEncoder>)newArgumentEncoderForBufferAtIndex:(NSUInteger)index
{
    (void)index;
    return nil;
}

@end

@implementation NXDevice (NXArgumentEncoder)

- (id<MTLArgumentEncoder>)newArgumentEncoderWithArguments:(NSArray<MTLArgumentDescriptor *> *)arguments
{
    return [self newArgumentEncoderWithArguments:arguments structType:NULL];
}

- (id<MTLArgumentEncoder>)newArgumentEncoderWithArguments:(NSArray<MTLArgumentDescriptor *> *)arguments
                                               structType:(MTLStructType * _Nullable * _Nullable)structType
{
    if (structType)
        *structType = nil;
    if (!arguments || arguments.count == 0)
        return nil;

    NSArray<MTLArgumentDescriptor *> *sorted = [arguments sortedArrayUsingComparator:
        ^NSComparisonResult(MTLArgumentDescriptor *a, MTLArgumentDescriptor *b) {
            if (a.index < b.index) return NSOrderedAscending;
            if (a.index > b.index) return NSOrderedDescending;
            return NSOrderedSame;
        }];

    NXArgumentEncoder *enc = [NXArgumentEncoder new];
    enc->_device = self;
    uint32_t curOff = 0;
    uint32_t maxAlign = 8;
    enc->_slots.reserve(sorted.count);
    for (MTLArgumentDescriptor *d in sorted) {
        uint32_t sz = 8, al = 8;
        nx_arg_type_size_align(d.dataType, &sz, &al);
        if (al > maxAlign)
            maxAlign = al;
        curOff = (curOff + al - 1u) & ~(al - 1u);
        uint32_t cnt = d.arrayLength > 0 ? (uint32_t)d.arrayLength : 1u;
        enc->_slots.push_back(NXArgSlot{
            (uint32_t)d.index,
            curOff,
            sz,
            cnt,
        });
        curOff += sz * cnt;
    }
    if (curOff == 0)
        curOff = maxAlign;
    curOff = (curOff + maxAlign - 1u) & ~(maxAlign - 1u);
    enc->_encodedLength = curOff;
    enc->_alignment = maxAlign;
    nx_log_msg("newArgumentEncoderWithArguments: count=%lu len=%lu align=%lu",
               (unsigned long)arguments.count,
               (unsigned long)enc->_encodedLength,
               (unsigned long)enc->_alignment);
    return enc;
}

@end

@implementation NXFence

+ (BOOL)resolveInstanceMethod:(SEL)sel
{
    if (nx_install_protocol_stub(self, @protocol(MTLFence), sel))
        return YES;
    if (nx_install_catchall_stub(self, sel))
        return YES;
    return [super resolveInstanceMethod:sel];
}

- (id<MTLDevice>)device { return _device; }
- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)label { _label = [label copy]; }

@end

@implementation NXDepthStencilState

+ (BOOL)resolveInstanceMethod:(SEL)sel
{
    if (nx_install_protocol_stub(self, @protocol(MTLDepthStencilState), sel))
        return YES;
    if (nx_install_catchall_stub(self, sel))
        return YES;
    return [super resolveInstanceMethod:sel];
}

- (id<MTLDevice>)device { return _device; }
- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)label { _label = [label copy]; }

@end

static bool nx_fc_type_info(NSUInteger dataType, uint32_t *outType, uint32_t *outSize)
{
    struct Family {
        NSUInteger base;
        uint32_t fc_base;
        uint32_t elem_bytes;
    };
    static const Family families[] = {
        { MTLDataTypeBool,   1, 1 },
        { MTLDataTypeChar,   2, 1 },
        { MTLDataTypeUChar,  3, 1 },
        { MTLDataTypeShort,  4, 2 },
        { MTLDataTypeUShort, 5, 2 },
        { MTLDataTypeInt,    6, 4 },
        { MTLDataTypeUInt,   7, 4 },
        { MTLDataTypeFloat,  8, 4 },
        { MTLDataTypeHalf,   9, 2 },
        { MTLDataTypeLong,  10, 8 },
        { MTLDataTypeULong, 11, 8 },
    };
    for (const Family &f : families) {
        if (dataType >= f.base && dataType <= f.base + 3) {
            const uint32_t comps = (uint32_t)(dataType - f.base) + 1;
            *outType = f.fc_base | (comps > 1 ? (comps << 8) : 0);
            *outSize = f.elem_bytes * comps;
            return true;
        }
    }
    return false;
}

static NSArray *nx_copy_private_constant_array(id cv, NSString *methodName)
{
    SEL sel = NSSelectorFromString(methodName);
    if (!cv || ![cv respondsToSelector:sel])
        return nil;
    id (*fn)(id, SEL) = (id (*)(id, SEL))(void *)[cv methodForSelector:sel];
    id result = fn(cv, sel);
    return (NSArray *)CFBridgingRelease((__bridge CFTypeRef)result);
}

static bool nx_fc_read_element(id v, uint32_t *index, uint32_t *type, uint32_t *size,
                               uint8_t *data, NSString **name)
{
    const uint8_t *base = (const uint8_t *)(__bridge void *)v;
    Ivar it = class_getInstanceVariable([v class], "_dataType");
    Ivar idata = class_getInstanceVariable([v class], "_data");
    if (!it || !idata) {
        nx_oslog_msg("function constant: class %s has no _dataType/_data ivars",
                     class_getName([v class]));
        return false;
    }
    const NSUInteger dataType = *(const NSUInteger *)(base + ivar_getOffset(it));
    const void *payload = *(const void *const *)(base + ivar_getOffset(idata));
    uint32_t fcType = 0, byteSize = 0;
    if (!payload || !nx_fc_type_info(dataType, &fcType, &byteSize) ||
        byteSize > 32) {
        nx_oslog_msg("function constant: unsupported element (dataType=%lu payload=%p)",
                     (unsigned long)dataType, payload);
        return false;
    }
    if (name) {
        Ivar ni = class_getInstanceVariable([v class], "_name");
        if (!ni)
            return false;
        id n = object_getIvar(v, ni);
        if (![n isKindOfClass:[NSString class]])
            return false;
        *name = (NSString *)n;
    } else {
        Ivar ii = class_getInstanceVariable([v class], "_index");
        if (!ii)
            return false;
        *index = (uint32_t)*(const NSUInteger *)(base + ivar_getOffset(ii));
    }
    *type = fcType;
    *size = byteSize;
    memcpy(data, payload, byteSize);
    return true;
}

static int nx_function_set_constants(NXFunction *fn, MTLFunctionConstantValues *cv,
                                     NSError **err)
{
    if (!cv)
        return 0;
    nx_air_module *mod = fn->_library ? fn->_library->_module : NULL;
    const size_t count = nx_air_function_constant_list(mod, fn->_index, NULL, 0);
    size_t alloc_count = count ? count : 64;
    std::vector<nx_air_func_constant_info> infos(alloc_count);
    const size_t got = nx_air_function_constant_list(mod, fn->_index, infos.data(), infos.size());
    infos.resize(got);

    nx_log_msg("function '%s': %zu declared constant(s), named=%lu indexed=%lu",
                 fn->_name.UTF8String ?: "?", count,
                 (unsigned long)[nx_copy_private_constant_array(cv, @"newNamedConstantArray") count],
                 (unsigned long)[nx_copy_private_constant_array(cv, @"newIndexedConstantArray") count]);
    fn->_constantValues = [cv copy];
    NSMutableDictionary<NSString *, NSNumber *> *names = [NSMutableDictionary dictionary];
    for (const nx_air_func_constant_info &info : infos) {
        if (info.name[0])
            names[[NSString stringWithUTF8String:info.name]] = @(info.index);
    }

    std::map<uint32_t, nx_air_func_constant> values;
    NSArray *named = nx_copy_private_constant_array(cv, @"newNamedConstantArray");
    for (id v in named) {
        uint32_t type = 0, size = 0;
        uint8_t data[32] = {};
        NSString *name = nil;
        if (!nx_fc_read_element(v, NULL, &type, &size, data, &name)) {
            nx_fail(err, @"NativeXe: unsupported named function constant type");
            return -EINVAL;
        }
        NSNumber *idx = names[name];
        if (!idx)
            continue;
        nx_air_func_constant fc{};
        fc.index = (uint32_t)idx.unsignedIntValue;
        fc.type = type;
        fc.size = size;
        memcpy(fc.data, data, size);
        values[fc.index] = fc;
    }
    NSArray *indexed = nx_copy_private_constant_array(cv, @"newIndexedConstantArray");
    for (id v in indexed) {
        uint32_t index = 0, type = 0, size = 0;
        uint8_t data[32] = {};
        if (!nx_fc_read_element(v, &index, &type, &size, data, NULL)) {
            nx_fail(err, @"NativeXe: unsupported indexed function constant type");
            return -EINVAL;
        }
        nx_air_func_constant fc{};
        fc.index = index;
        fc.type = type;
        fc.size = size;
        memcpy(fc.data, data, size);
        values[index] = fc;
    }

    if (!values.empty()) {
        NSMutableData *blob = [NSMutableData dataWithLength:values.size() * sizeof(nx_air_func_constant)];
        nx_air_func_constant *dst = (nx_air_func_constant *)blob.mutableBytes;
        size_t n = 0;
        for (const auto &entry : values)
            dst[n++] = entry.second;
        fn->_funcConstants = [blob copy];
        fn->_funcConstantCount = (uint32_t)values.size();
        nx_log_msg("function '%s': %u function constant(s)", fn->_name.UTF8String,
                   fn->_funcConstantCount);
    }
    return 0;
}

@implementation NXLibrary

+ (BOOL)resolveInstanceMethod:(SEL)sel
{
    if (nx_install_protocol_stub(self, @protocol(MTLLibrary), sel))
        return YES;
    if (nx_install_catchall_stub(self, sel))
        return YES;
    return [super resolveInstanceMethod:sel];
}

- (void)dealloc
{
    if (_module)
        nx_air_module_destroy(_module);
    _module = NULL;
}

- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)label { _label = [label copy]; }
- (id<MTLDevice>)device { return _device; }
- (MTLLibraryType)type { return MTLLibraryTypeExecutable; }
- (MTLLanguageVersion)languageVersion { return MTLLanguageVersion2_4; }

- (const uint8_t *)nx_dataHash
{
    @synchronized (self) {
        if (!_dataHashed) {
            CC_SHA256_CTX ctx;
            CC_SHA256_Init(&ctx);
            const uint8_t *p = (const uint8_t *)_data.bytes;
            size_t rem = (size_t)_data.length;
            constexpr size_t kChunk = 64u << 20;
            while (rem > 0) {
                const size_t n = rem > kChunk ? kChunk : rem;
                CC_SHA256_Update(&ctx, p, (CC_LONG)n);
                p += n;
                rem -= n;
            }
            CC_SHA256_Final(_dataHash, &ctx);
            _dataHashed = YES;
        }
    }
    return _dataHash;
}

- (NSArray<NSString *> *)functionNames
{
    size_t n = nx_air_function_count(_module);
    NSMutableArray<NSString *> *a = [NSMutableArray arrayWithCapacity:n];
    for (size_t i = 0; i < n; i++) {
        const char *s = nx_air_function_name(_module, i);
        if (s)
            [a addObject:[NSString stringWithUTF8String:s]];
    }
    return a;
}

- (NSArray<NSString *> *)externFunctionNames
{
    return @[];
}

- (id<MTLFunction>)newFunctionWithName:(NSString *)functionName
{
    if (!functionName)
        return nil;
    size_t n = nx_air_function_count(_module);
    for (size_t i = 0; i < n; i++) {
        const char *s = nx_air_function_name(_module, i);
        if (!s || strcmp(s, functionName.UTF8String) != 0)
            continue;
        NXFunction *fn = [NXFunction new];
        fn->_library = self;
        fn->_index = i;
        fn->_name = [functionName copy];
        nx_air_stage st = nx_air_function_stage(_module, i);
        fn->_type = (st == NX_AIR_STAGE_VERTEX) ? MTLFunctionTypeVertex
                 : (st == NX_AIR_STAGE_FRAGMENT) ? MTLFunctionTypeFragment
                                                 : MTLFunctionTypeKernel;
        return fn;
    }
    return nil;
}

- (id<MTLFunction>)newFunctionWithName:(NSString *)name constantValues:(MTLFunctionConstantValues *)constantValues
                                 error:(NSError **)err
{
    if (err)
        *err = nil;
    id<MTLFunction> fn = [self newFunctionWithName:name];
    if (!fn) {
        nx_log_msg("newFunctionWithName:constantValues: '%s' not found in library",
                   name.UTF8String ?: "?");
        if (err) {
            *err = [NSError errorWithDomain:@"NXErrorDomain" code:1
                                   userInfo:@{ NSLocalizedDescriptionKey:
                                       [NSString stringWithFormat:@"function not found: %@", name] }];
        }
        return nil;
    }
    if (nx_function_set_constants((NXFunction *)fn, constantValues, err) != 0) {
        nx_oslog_msg("newFunctionWithName:constantValues: '%s' constant extraction failed",
                     name.UTF8String ?: "?");
        return nil;
    }
    nx_log_msg("newFunctionWithName:constantValues: '%s' -> %u constant(s)",
               name.UTF8String ?: "?", ((NXFunction *)fn)->_funcConstantCount);
    return fn;
}

- (id<MTLFunction>)newFunctionWithDescriptor:(id)descriptor error:(NSError **)err
{
    if (err)
        *err = nil;
    if (!descriptor)
        return nx_fail(err, @"NativeXe: nil function descriptor");
    NSString *name = [descriptor respondsToSelector:@selector(name)] ? [descriptor name] : nil;
    id cv = [descriptor respondsToSelector:@selector(constantValues)] ? [descriptor constantValues] : nil;
    NSString *specialized = [descriptor respondsToSelector:@selector(specializedName)]
        ? [descriptor specializedName] : nil;
    nx_log_msg("newFunctionWithDescriptor: class=%s name=%s specialized=%s constants=%d",
               class_getName([descriptor class]), name.UTF8String ?: "?",
               specialized.UTF8String ?: "-", cv != nil);
    if (![name isKindOfClass:[NSString class]] || !name.length)
        return nx_fail(err, @"NativeXe: function descriptor has no name");
    id<MTLFunction> fn = nil;
    if (cv)
        fn = [self newFunctionWithName:name constantValues:(MTLFunctionConstantValues *)cv error:err];
    else {
        fn = [self newFunctionWithName:name];
        if (!fn)
            return nx_fail(err, [NSString stringWithFormat:@"function not found: %@", name]);
    }
    if (fn && [specialized isKindOfClass:[NSString class]] && specialized.length)
        ((NXFunction *)fn)->_specializedName = [specialized copy];
    return fn;
}

- (void)newFunctionWithDescriptor:(id)descriptor
                completionHandler:(void (^)(id<MTLFunction> function, NSError *error))completionHandler
{
    NSError *e = nil;
    id<MTLFunction> fn = [self newFunctionWithDescriptor:descriptor error:&e];
    if (completionHandler) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            completionHandler(fn, e);
        });
    }
}

- (void)newFunctionWithName:(NSString *)name constantValues:(MTLFunctionConstantValues *)constantValues
          completionHandler:(void (^)(id<MTLFunction> function, NSError *error))completionHandler
{
    NSError *e = nil;
    id<MTLFunction> fn = [self newFunctionWithName:name constantValues:constantValues error:&e];
    if (completionHandler) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            completionHandler(fn, e);
        });
    }
}

@end

@implementation NXFunction

+ (BOOL)resolveInstanceMethod:(SEL)sel
{
    if (nx_install_protocol_stub(self, @protocol(MTLFunction), sel))
        return YES;
    if (nx_install_catchall_stub(self, sel))
        return YES;
    return [super resolveInstanceMethod:sel];
}

- (NSString *)name { return _name; }
- (MTLFunctionType)functionType { return _type; }
- (NSString *)label { return _label ?: _name; }
- (void)setLabel:(NSString *)label { _label = [label copy]; }
- (NSString *)specializedName { return _specializedName; }
- (MTLFunctionOptions)options { return MTLFunctionOptionNone; }
- (id<MTLDevice>)device { return _library->_device; }
- (NSArray *)functionConstants { return @[]; }
- (NSUInteger)functionConstantCount { return 0; }
- (const void *)bitCodeHash
{
    @synchronized (self) {
        if (!_bcHashed) {
            CC_SHA256_CTX ctx;
            CC_SHA256_Init(&ctx);
            if (_name.length) {
                NSData *nd = [_name dataUsingEncoding:NSUTF8StringEncoding];
                if (nd.length)
                    CC_SHA256_Update(&ctx, nd.bytes, (CC_LONG)nd.length);
            }
            if (_library) {
                const uint8_t *libHash = [_library nx_dataHash];
                CC_SHA256_Update(&ctx, libHash, 32);
            }
            if (_funcConstants.length)
                CC_SHA256_Update(&ctx, _funcConstants.bytes, (CC_LONG)_funcConstants.length);
            CC_SHA256_Final(_bcHash, &ctx);
            _bcHashed = YES;
        }
    }
    return _bcHash;
}

- (id<MTLArgumentEncoder>)newArgumentEncoderWithBufferIndex:(NSUInteger)bufferIndex
{
    return [self newArgumentEncoderWithBufferIndex:bufferIndex reflection:NULL];
}

- (id<MTLArgumentEncoder>)newArgumentEncoderWithBufferIndex:(NSUInteger)bufferIndex
                                                 reflection:(MTLAutoreleasedArgument *)reflection
{
    if (reflection)
        *reflection = nil;
    nx_log_msg("NXFunction newArgumentEncoderWithBufferIndex:%lu fn=%s (unimplemented)",
               (unsigned long)bufferIndex, _name.UTF8String ?: "?");
    return nil;
}

@end

@interface NXEventNotification : NSObject {
@public
    MTLSharedEventListener *_listener;
    uint64_t _value;
    MTLSharedEventNotificationBlock _block;
    BOOL _fired;
}
@end
@implementation NXEventNotification
@end

@implementation NXSharedEvent

- (instancetype)init
{
    self = [super init];
    if (self) {
        _cond = [NSCondition new];
        _notifications = [NSMutableArray new];
    }
    return self;
}

- (id<MTLDevice>)device { return _device; }
- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)label { _label = [label copy]; }

- (uint64_t)signaledValue
{
    [_cond lock];
    uint64_t v = _signaledValue;
    [_cond unlock];
    return v;
}

- (void)setSignaledValue:(uint64_t)value
{
    [self nx_setSignaledValue:value];
}

- (void)nx_setSignaledValue:(uint64_t)value
{
    NSMutableArray *fire = nil;
    uint64_t sigVal = 0;
    [_cond lock];
    if (value > _signaledValue)
        _signaledValue = value;
    sigVal = _signaledValue;
    for (NXEventNotification *n in _notifications) {
        if (!n->_fired && _signaledValue >= n->_value) {
            n->_fired = YES;
            if (!fire)
                fire = [NSMutableArray array];
            [fire addObject:n];
        }
    }
    [_cond broadcast];
    [_cond unlock];
    for (NXEventNotification *n in fire) {
        MTLSharedEventListener *listener = n->_listener;
        dispatch_queue_t q = listener ? listener.dispatchQueue : dispatch_get_main_queue();
        MTLSharedEventNotificationBlock blk = n->_block;
        dispatch_async(q, ^{
            blk(self, sigVal);
        });
    }
}

- (void)notifyListener:(MTLSharedEventListener *)listener atValue:(uint64_t)value
                 block:(MTLSharedEventNotificationBlock)block
{
    if (!block)
        return;
    NXEventNotification *n = [NXEventNotification new];
    n->_listener = listener;
    n->_value = value;
    n->_block = [block copy];
    BOOL fire_now = NO;
    [_cond lock];
    if (_signaledValue >= value) {
        n->_fired = YES;
        fire_now = YES;
    } else {
        [_notifications addObject:n];
    }
    [_cond unlock];
    if (fire_now) {
        dispatch_queue_t q = listener ? listener.dispatchQueue : dispatch_get_main_queue();
        dispatch_async(q, ^{
            block(self, value);
        });
    }
}

- (BOOL)waitUntilSignaledValue:(uint64_t)value timeoutMS:(uint64_t)milliseconds
{
    [_cond lock];
    if (milliseconds == 0) {
        while (_signaledValue < value)
            [_cond wait];
        [_cond unlock];
        return YES;
    }
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:(NSTimeInterval)milliseconds / 1000.0];
    while (_signaledValue < value) {
        if (![_cond waitUntilDate:deadline])
            break;
    }
    BOOL ok = _signaledValue >= value;
    [_cond unlock];
    return ok;
}

- (MTLSharedEventHandle *)newSharedEventHandle
{
    return nil;
}

@end

struct nx_compute_variant {
    uint32_t local_size[3];
    nx_shader_bin bin;
    nx_bo *code_bo;
    nx_cmd_sampler inline_samplers[NX_MAX_RENDER_SAMPLERS];
};

@implementation NXComputePipelineState

+ (BOOL)resolveInstanceMethod:(SEL)sel
{
    if (nx_install_protocol_stub(self, @protocol(MTLComputePipelineState), sel))
        return YES;
    if (nx_install_catchall_stub(self, sel))
        return YES;
    return [super resolveInstanceMethod:sel];
}

- (void)dealloc
{
    if (_variants) {
        auto *vec = (std::vector<nx_compute_variant> *)_variants;
        for (auto &v : *vec) {
            if (v.code_bo && _device && _device->_dev)
                nx_bo_free(_device->_dev, v.code_bo);
            nx_shader_bin_destroy(&v.bin);
        }
        delete vec;
        _variants = NULL;
    }
    _code_bo = NULL;
    _compiled = NO;
    memset(&_bin, 0, sizeof(_bin));
}

- (int)nx_ensureCompiledForLocalSize:(const uint32_t *)ls error:(NSError **)err
{
    const uint32_t nls[3] = {
        ls[0] ? ls[0] : 1u,
        ls[1] ? ls[1] : 1u,
        ls[2] ? ls[2] : 1u,
    };

    os_unfair_lock_lock(&_variantsLock);
    if (_compiled && _local_size[0] == nls[0] && _local_size[1] == nls[1] && _local_size[2] == nls[2]) {
        os_unfair_lock_unlock(&_variantsLock);
        return 0;
    }
    if (_variants) {
        auto *vec = (std::vector<nx_compute_variant> *)_variants;
        for (const auto &v : *vec) {
            if (v.local_size[0] == nls[0] && v.local_size[1] == nls[1] && v.local_size[2] == nls[2]) {
                _bin = v.bin;
                _code_bo = v.code_bo;
                memcpy(_inlineSamplers, v.inline_samplers, sizeof(_inlineSamplers));
                for (int d = 0; d < 3; d++)
                    _local_size[d] = nls[d];
                _compiled = YES;
                os_unfair_lock_unlock(&_variantsLock);
                return 0;
            }
        }
    }
    os_unfair_lock_unlock(&_variantsLock);

    if (!_function || !_function->_library || !_function->_library->_module || !_device || !_device->_dev) {
        nx_fail(err, @"NativeXe: pipeline has no function/device");
        return -EINVAL;
    }

    nx_air_options o{};
    NmAirInlineSamplerInfo inlineInfo[NX_AIR_MAX_INLINE_SAMPLERS] = {};
    o.inline_samplers = inlineInfo;
    for (int d = 0; d < 3; d++)
        o.local_size[d] = nls[d];
    if (_function->_funcConstantCount && _function->_funcConstants) {
        o.func_constants = (const nx_air_func_constant *)_function->_funcConstants.bytes;
        o.func_constant_count = _function->_funcConstantCount;
    }

    const struct nir_shader_compiler_options *nir_opts = nx_compile_nir_options(NX_AIR_STAGE_KERNEL);
    if (!nir_opts) {
        nx_fail(err, @"NativeXe: nx_compile_nir_options failed");
        return -ENODEV;
    }
    char e[512] = {};
    struct nir_shader *nir = nx_air_to_nir_ex(_function->_library->_module, _function->_index,
                                              nir_opts, &o, e, sizeof(e));
    if (!nir) {
        nx_oslog_msg("compile '%s' (compute) AIR->NIR failed: %s",
                     _function->_name.UTF8String ?: "?", e);
        nx_fail(err, [NSString stringWithFormat:@"NativeXe: AIR->NIR: %s", e]);
        return -EINVAL;
    }

    nx_shader_bin newbin{};
    int ret = nx_compile(NX_AIR_STAGE_KERNEL, &_device->_devinfo, nir, &newbin, e, sizeof(e));
    nx_nir_destroy(nir);
    if (ret != 0) {
        nx_oslog_msg("compile '%s' (compute) NIR->Xe failed: %s",
                     _function->_name.UTF8String ?: "?", e);
        nx_fail(err, [NSString stringWithFormat:@"NativeXe: NIR->Xe: %s", e]);
        return ret;
    }

    nx_cmd_sampler newInline[NX_MAX_RENDER_SAMPLERS] = {};
    for (unsigned i = 0; i < NX_AIR_MAX_INLINE_SAMPLERS; i++) {
        const unsigned slot = newbin.inline_sampler_slots[i];
        if (slot == 0xff)
            continue;
        if (slot >= NX_MAX_RENDER_SAMPLERS || !nx_inline_sampler(inlineInfo[i], &newInline[slot])) {
            nx_shader_bin_destroy(&newbin);
            nx_fail(err, [NSString stringWithFormat:@"NativeXe: unsupported compute inline sampler %u", i]);
            return -ENOTSUP;
        }
    }

    nx_bo *newbo = nx_bo_alloc(_device->_dev, newbin.size, e, sizeof(e));
    if (!newbo) {
        nx_shader_bin_destroy(&newbin);
        nx_fail(err, [NSString stringWithFormat:@"NativeXe: code BO alloc: %s", e]);
        return -ENOMEM;
    }
    void *p = nx_bo_map(newbo);
    if (!p) {
        nx_bo_free(_device->_dev, newbo);
        nx_shader_bin_destroy(&newbin);
        nx_fail(err, @"NativeXe: code BO map failed");
        return -EIO;
    }
    memcpy(p, newbin.code, newbin.size);
    __sync_synchronize();

    size_t variantCount = 0;
    os_unfair_lock_lock(&_variantsLock);
    if (!_variants)
        _variants = new std::vector<nx_compute_variant>();
    auto *vec = (std::vector<nx_compute_variant> *)_variants;
    bool found = false;
    for (const auto &v : *vec) {
        if (v.local_size[0] == nls[0] && v.local_size[1] == nls[1] && v.local_size[2] == nls[2]) {
            _bin = v.bin;
            _code_bo = v.code_bo;
            memcpy(_inlineSamplers, v.inline_samplers, sizeof(_inlineSamplers));
            for (int d = 0; d < 3; d++)
                _local_size[d] = nls[d];
            _compiled = YES;
            found = true;
            break;
        }
    }
    if (!found) {
        nx_compute_variant entry{};
        for (int d = 0; d < 3; d++)
            entry.local_size[d] = nls[d];
        entry.bin = newbin;
        entry.code_bo = newbo;
        memcpy(entry.inline_samplers, newInline, sizeof(entry.inline_samplers));
        vec->push_back(entry);
        variantCount = vec->size();
        _bin = newbin;
        _code_bo = newbo;
        memcpy(_inlineSamplers, newInline, sizeof(_inlineSamplers));
        for (int d = 0; d < 3; d++)
            _local_size[d] = nls[d];
        _compiled = YES;
    }
    os_unfair_lock_unlock(&_variantsLock);

    if (found) {
        nx_bo_free(_device->_dev, newbo);
        nx_shader_bin_destroy(&newbin);
        return 0;
    }

    if (variantCount == 16 || variantCount == 64) {
        nx_oslog_msg("compute-variants '%s': count=%zu latest_ls=%ux%ux%u",
                     _function->_name.UTF8String ?: "?", variantCount,
                     nls[0], nls[1], nls[2]);
    }
    nx_log_msg("pipeline '%s': %zu bytes, simd=%u threads=%u grf=%u slm=%u ls=%ux%ux%u code_va=0x%llx (variants=%zu)",
               _function->_name.UTF8String, _bin.size, _bin.simd, _bin.threads, _bin.reg_count,
               _bin.slm_size, _local_size[0], _local_size[1], _local_size[2],
               (unsigned long long)nx_bo_gpu_addr(_code_bo), variantCount);
    return 0;
}

- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)label { _label = [label copy]; }
- (id<MTLDevice>)device { return _device; }
- (NSUInteger)maxTotalThreadsPerThreadgroup { return _compiled && _bin.max_threads ? _bin.max_threads : 1024; }
- (NSUInteger)threadExecutionWidth { return _compiled && _bin.simd ? _bin.simd : 16; }
- (NSUInteger)staticThreadgroupMemoryLength { return _compiled ? _bin.slm_size : 0; }
- (NSUInteger)imageblockMemoryLengthForDimensions:(MTLSize)dim { (void)dim; return 0; }
- (BOOL)isGuarded { return NO; }

@end

@implementation NXHeap

+ (BOOL)resolveInstanceMethod:(SEL)sel
{
    if (nx_install_protocol_stub(self, @protocol(MTLHeap), sel))
        return YES;
    if (nx_install_catchall_stub(self, sel))
        return YES;
    return [super resolveInstanceMethod:sel];
}

- (id<MTLDevice>)device { return _device; }
- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)label { _label = [label copy]; }
- (MTLStorageMode)storageMode { return _storageMode; }
- (MTLCPUCacheMode)cpuCacheMode { return _cpuCacheMode; }
- (MTLHazardTrackingMode)hazardTrackingMode { return _hazardTrackingMode; }
- (MTLResourceOptions)resourceOptions
{
    return ((NSUInteger)_storageMode << MTLResourceStorageModeShift) |
           ((NSUInteger)_cpuCacheMode << MTLResourceCPUCacheModeShift) |
           ((NSUInteger)_hazardTrackingMode << MTLResourceHazardTrackingModeShift);
}
- (MTLHeapType)type { return _type; }
- (NSUInteger)size { return _size; }
- (NSUInteger)usedSize { return _usedSize; }
- (NSUInteger)currentAllocatedSize { return _size; }
- (NSUInteger)maxAvailableSizeWithAlignment:(NSUInteger)alignment
{
    NSUInteger a = alignment ? alignment : 1;
    NSUInteger rem = _usedSize < _size ? (_size - _usedSize) : 0;
    return rem & ~(a - 1);
}
- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)state
{
    (void)state;
    return MTLPurgeableStateNonVolatile;
}
- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options
{
    return [self newBufferWithLength:length options:options offset:0];
}
- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)length
                             options:(MTLResourceOptions)options
                              offset:(NSUInteger)offset
{
    if (!_device || length == 0)
        return nil;
    id<MTLBuffer> buf = [_device newBufferWithLength:length options:options];
    if (!buf)
        return nil;
    NXBuffer *nb = (NXBuffer *)buf;
    nb->_heap = self;
    nb->_heapOffset = offset;
    NSUInteger al = (length + 4095) & ~(NSUInteger)4095;
    if (_usedSize + al <= _size)
        _usedSize += al;
    return buf;
}
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)desc
{
    return [self newTextureWithDescriptor:desc offset:0];
}
- (id<MTLTexture>)newTextureWithDescriptor:(MTLTextureDescriptor *)desc offset:(NSUInteger)offset
{
    if (!_device || !desc)
        return nil;
    id<MTLTexture> tex = [_device newTextureWithDescriptor:desc];
    if (!tex)
        return nil;
    NXTexture *nt = (NXTexture *)tex;
    nt->_heap = self;
    nt->_heapOffset = offset;
    MTLSizeAndAlign sa = [_device heapTextureSizeAndAlignWithDescriptor:desc];
    if (_usedSize + sa.size <= _size)
        _usedSize += sa.size;
    return tex;
}

@end
