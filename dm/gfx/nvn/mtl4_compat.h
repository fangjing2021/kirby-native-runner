#pragma once
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#if __has_include(<MetalFX/MetalFX.h>)
#import <MetalFX/MetalFX.h>
#endif

#if defined(__IPHONE_26_0) || defined(__MAC_26_0)
#define DM_HAVE_MTL4_SDK 1
#else
#define DM_HAVE_MTL4_SDK 0
#endif

#if defined(__IPHONE_18_0) || defined(__MAC_15_0)
#define DM_HAVE_RESIDENCY_SDK 1
#else
#define DM_HAVE_RESIDENCY_SDK 0
#endif

#ifdef __cplusplus
extern "C" {
#endif

// Runtime Metal backend selector: 0 = Native Metal 4, 1 = Metal 3 Compatibility.
int dm_mtl3_mode(void);
void dm_set_mtl3_mode(int mtl3);

// Texture/sampler RID lookup & GPU virtual-address lookup used in Metal 3 mode.
void mtl_register_texture(id<MTLTexture> tex);
void mtl_register_sampler(id<MTLSamplerState> samp);
id<MTLTexture> mtl_lookup_texture(uint64_t rid);
id<MTLTexture> mtl_lookup_texture_by_tid(uint32_t tid);
id<MTLSamplerState> mtl_lookup_sampler(uint64_t rid);
id<MTLSamplerState> mtl_lookup_sampler_by_sid(uint32_t sid);
int mtl_gpu_to_buf(uint64_t gpu_addr, uint64_t len, void **buf, uint64_t *off);
void mtl_compat_tag_encoder(id enc, id cb);

#ifdef __cplusplus
}
#endif

// Portable barrier bitmasks mapped to genuine SDK Metal 4 enums inside @available(iOS 26, macOS 26, *).
enum {
    DM_STAGE_VERTEX   = 1u << 0,
    DM_STAGE_MESH     = 1u << 1,
    DM_STAGE_FRAGMENT = 1u << 2,
    DM_STAGE_DISPATCH = 1u << 3,
    DM_STAGE_BLIT     = 1u << 4,
    DM_STAGE_ALL      = 0xFFu,
};
enum {
    DM_VIS_NONE   = 0u,
    DM_VIS_DEVICE = 1u << 0,
    DM_VIS_ALIAS  = 1u << 1,
};

#if !DM_HAVE_MTL4_SDK
typedef NS_OPTIONS(NSUInteger, MTLStages) {
    MTLStageVertex   = (1UL << 0),
    MTLStageMesh     = (1UL << 1),
    MTLStageFragment = (1UL << 2),
    MTLStageDispatch = (1UL << 3),
    MTLStageBlit     = (1UL << 4),
    MTLStageAll      = 0xFFFFFFFF,
};
typedef uint64_t MTLGPUAddress;
typedef NS_OPTIONS(NSUInteger, MTL4VisibilityOptions) {
    MTL4VisibilityOptionNone          = 0,
    MTL4VisibilityOptionDevice        = 1 << 0,
    MTL4VisibilityOptionResourceAlias = 1 << 1,
};
typedef NS_ENUM(NSUInteger, MTL4TimestampGranularity) {
    MTL4TimestampGranularityRelaxed = 0,
};
#define MTLGPUFamilyMetal4 ((MTLGPUFamily)6001)
#define MTLPixelFormatUnspecialized ((MTLPixelFormat)999)
#define MTLColorWriteMaskUnspecialized ((MTLColorWriteMask)0xF)
#define MTLBlendFactorUnspecialized ((MTLBlendFactor)999)
#define MTLBlendOperationUnspecialized ((MTLBlendOperation)999)
#define MTL4CommandQueueErrorDomain @"MTL4CommandQueueErrorDomain"
#define MTL4CommandQueueErrorTimeout 1
#define MTL4CommandQueueErrorAccessRevoked 2
#define MTL4CommandQueueErrorNotPermitted 3
#define MTL4AlphaToCoverageStateDisabled 0
#define MTL4AlphaToCoverageStateEnabled 1
#define MTL4BlendStateDisabled 0
#define MTL4BlendStateEnabled 1
#define MTL4BlendStateUnspecialized 2
#define MTL4CounterHeapTypeTimestamp 0
#define MTL4PipelineDataSetSerializerConfigurationCaptureBinaries 0
typedef NSUInteger MTL4CompilerTaskOptions;
typedef struct { uint64_t timestamp; } MTL4TimestampHeapEntry;
typedef struct { NSUInteger mode; MTLRegion textureRegion; NSUInteger textureLevel; NSUInteger textureSlice; NSUInteger heapTileOffset; } MTL4UpdateSparseTextureMappingOperation;
#if !defined(__MAC_14_0) && !defined(__IPHONE_17_0)
#define MTLTextureUsageShaderAtomic ((MTLTextureUsage)(1UL << 5))
#endif
#endif

static inline int dm_ev_wait_ms(id<MTLSharedEvent> ev, uint64_t val, uint64_t ms) {
    if (!ev || ev.signaledValue >= val) return 1;
#if defined(__MAC_15_0) || defined(__IPHONE_18_0)
    if (@available(iOS 18.0, macOS 15.0, *)) return [ev waitUntilSignaledValue:val timeoutMS:ms];
#endif
    static MTLSharedEventListener *ls; static dispatch_once_t once;
    dispatch_once(&once, ^{ ls = [MTLSharedEventListener new]; });
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [ev notifyListener:ls atValue:val block:^(id<MTLSharedEvent> e, uint64_t v) { (void)e; (void)v; dispatch_semaphore_signal(sem); }];
    dispatch_time_t dl = (ms >= (uint64_t)INT64_MAX / 1000000ull)
        ? DISPATCH_TIME_FOREVER
        : dispatch_time(DISPATCH_TIME_NOW, (int64_t)(ms * 1000000ull));
    return dispatch_semaphore_wait(sem, dl) == 0;
}

// Prefixed Metal 3 compatibility classes (zero ObjC collision with system Metal.framework classes).
@interface DmCompatAllocator : NSObject
@property (readonly) NSUInteger allocatedSize;
- (void)reset;
@end

@interface DmCompatArgumentTable : NSObject
- (void)setAddress:(uint64_t)address atIndex:(NSUInteger)index;
- (void)setBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index;
- (void)setTexture:(MTLResourceID)texture atIndex:(NSUInteger)index;
- (void)setSamplerState:(MTLResourceID)sampler atIndex:(NSUInteger)index;
- (void)bindToRenderEncoder:(id)encoder stages:(MTLRenderStages)stages;
- (void)bindToComputeEncoder:(id)encoder;
+ (void)notifyEncoderEnded:(id)encoder;
+ (void)ensureArgsForEncoder:(id)encoder;
@end

typedef void (^DmCommitFeedbackBlock)(NSError *error, double gpuStart, double gpuEnd);

@interface DmCompatCommitOptions : NSObject {
@public
    NSMutableArray *_handlers;
}
- (void)addFeedbackHandlerBlock:(DmCommitFeedbackBlock)handler;
@end

@interface DmCompatComputeBlitEncoder : NSObject
- (instancetype)initWithCommandBuffer:(id<MTLCommandBuffer>)cb;
- (void)setComputePipelineState:(id<MTLComputePipelineState>)state;
- (void)setArgumentTable:(id)table;
- (void)endEncoding;
@end

// Dual-mode runtime dispatch helpers implemented in mtl4_compat.m.
id dm_alloc_new(id<MTLDevice> dev, NSString *label, NSError **err);
void dm_alloc_reset(id alloc);
uint64_t dm_alloc_size(id alloc);

id dm_arg_table_new(id<MTLDevice> dev, NSUInteger maxBuf, NSUInteger maxTex, NSUInteger maxSamp, NSError **err);
id dm_rp_new(void);

id dm_cb_new(id<MTLDevice> dev, id queue, id res);
void dm_cb_begin(id cb, id alloc);
void dm_cb_end(id cb);
id dm_cb_render_encoder(id cb, id rp);

id dm_commit_opts_new(void);
void dm_commit_opts_add(id opts, DmCommitFeedbackBlock block);
void dm_q_commit(id queue, id const *cbs, NSUInteger count, id opts);
void dm_q_add_residency(id queue, id res);
void dm_q_signal(id queue, id<MTLSharedEvent> ev, uint64_t val);
void dm_q_wait(id queue, id<MTLSharedEvent> ev, uint64_t val);
void dm_q_wait_drawable(id queue, id<CAMetalDrawable> dr);
void dm_q_signal_drawable(id queue, id<CAMetalDrawable> dr);

void dm_compat_bar_queue(id cb, id enc);
void dm_compat_bar_after(id cb, id enc);
void dm_compat_bar_encoder(id enc, unsigned afterStages, unsigned beforeStages);
void dm_mtl4_bar_queue(id enc, unsigned afterStages, unsigned beforeStages, unsigned visFlags);
void dm_mtl4_bar_after(id enc, unsigned afterStages, unsigned beforeQueueStages, unsigned visFlags);
void dm_mtl4_bar_encoder(id enc, unsigned afterStages, unsigned beforeStages, unsigned visFlags);

void dm_tbl_set_addr_real(id tbl, uint64_t gpu, NSUInteger idx);
void dm_tbl_set_tex_real(id tbl, uint64_t rid, NSUInteger idx);
void dm_tbl_set_samp_real(id tbl, uint64_t rid, NSUInteger idx);
void dm_r_set_table_real(id enc, id tbl, MTLRenderStages stages);
void dm_c_set_table_real(id enc, id tbl);
void dm_compat_ensure_args(id enc);
void dm_compat_notify_end(id enc);

void dm_compat_r_draw_ind(id enc, MTLPrimitiveType p, uint64_t ind);
void dm_compat_r_draw_idx(id enc, MTLPrimitiveType p, NSUInteger n, MTLIndexType t, uint64_t gpu, NSUInteger len, NSUInteger i, NSInteger bv, NSUInteger bi);
void dm_compat_r_draw_idx_ind(id enc, MTLPrimitiveType p, MTLIndexType t, uint64_t gpu, NSUInteger len, uint64_t ind);
void dm_compat_r_mesh_ind(id enc, uint64_t ind, MTLSize to, MTLSize tm);
void dm_compat_c_dispatch_ind(id enc, uint64_t ind, MTLSize t);
