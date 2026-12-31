// SPDX-License-Identifier: BSD-2-Clause
// NativeXe — NXCommandQueue（设备级串行提交队列）。

#import "NXMetal.h"

@implementation NXCommandQueue

+ (BOOL)resolveInstanceMethod:(SEL)sel
{
    if (nx_install_protocol_stub(self, @protocol(MTLCommandQueue), sel))
        return YES;
    if (nx_install_catchall_stub(self, sel))
        return YES;
    return [super resolveInstanceMethod:sel];
}

- (instancetype)init
{
    self = [super init];
    if (self) {
        _gpuPriority = 1; /* MTLGPUPriorityNormal */
        _bgGpuPriority = 3; /* MTLGPUPriorityLow */
        _executionEnabled = YES;
    }
    return self;
}

- (id<MTLDevice>)device { return _device; }
- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)label { _label = [label copy]; }

/* MTLCommandQueueSPI 优先级、队列与执行状态属性（统一内存串行提交队列）。 */
- (NSUInteger)getGPUPriority { return _gpuPriority; }
- (BOOL)setGPUPriority:(NSUInteger)priority
{
    _gpuPriority = priority;
    _gpuPriorityOffset = 0;
    return YES;
}
- (BOOL)setGPUPriority:(NSUInteger)priority offset:(uint16_t)offset
{
    _gpuPriority = priority;
    _gpuPriorityOffset = offset;
    return YES;
}
- (NSUInteger)getBackgroundGPUPriority { return _bgGpuPriority; }
- (BOOL)setBackgroundGPUPriority:(NSUInteger)priority
{
    _bgGpuPriority = priority;
    _bgGpuPriorityOffset = 0;
    return YES;
}
- (BOOL)setBackgroundGPUPriority:(NSUInteger)priority offset:(uint16_t)offset
{
    _bgGpuPriority = priority;
    _bgGpuPriorityOffset = offset;
    return YES;
}
- (int)backgroundTrackingPID { return _backgroundTrackingPID; }
- (void)setBackgroundTrackingPID:(int)pid { _backgroundTrackingPID = pid; }
- (BOOL)isProfilingEnabled { return _profilingEnabled; }
- (void)setProfilingEnabled:(BOOL)enabled { _profilingEnabled = enabled; }
- (BOOL)executionEnabled { return _executionEnabled; }
- (void)setExecutionEnabled:(BOOL)enabled { _executionEnabled = enabled; }
- (BOOL)skipRender { return _skipRender; }
- (void)setSkipRender:(BOOL)skip { _skipRender = skip; }
- (BOOL)commitSynchronously { return _commitSynchronously; }
- (void)setCommitSynchronously:(BOOL)sync { _commitSynchronously = sync; }
- (dispatch_queue_t)submissionQueue { return _submissionQueue; }
- (void)setSubmissionQueue:(dispatch_queue_t)queue { _submissionQueue = queue; }
- (dispatch_queue_t)completionQueue { return _completionQueue; }
- (void)setCompletionQueue:(dispatch_queue_t)queue { _completionQueue = queue; }
- (dispatch_queue_t)commitQueue { return _commitQueue; }
- (void)setCommitQueue:(dispatch_queue_t)queue { _commitQueue = queue; }
- (NSUInteger)maxCommandBufferCount { return 64; }
- (NSUInteger)qosLevel { return 0; }
- (BOOL)disableCrossQueueHazardTracking { return NO; }
- (void)finish
{
    if (_device)
        [_device nx_drainAllQueues];
}

- (id<MTLCommandBuffer>)commandBuffer
{
    NXCommandBuffer *cb = [NXCommandBuffer new];
    cb->_queue = self;
    cb->_device = _device;
    cb->_encoders = [NSMutableArray new];
    cb->_status = MTLCommandBufferStatusNotEnqueued;
    cb->_retainedReferences = YES;
    return cb;
}

- (id<MTLCommandBuffer>)commandBufferWithDescriptor:(MTLCommandBufferDescriptor *)descriptor
{
    NXCommandBuffer *cb = (NXCommandBuffer *)[self commandBuffer];
    if (descriptor) {
        cb->_retainedReferences = descriptor.retainedReferences;
    }
    return cb;
}

- (id<MTLCommandBuffer>)commandBufferWithUnretainedReferences
{
    NXCommandBuffer *cb = (NXCommandBuffer *)[self commandBuffer];
    cb->_retainedReferences = NO;
    return cb;
}

- (void)insertDebugCaptureBoundary
{
}

@end
