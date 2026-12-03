#import "mtl4_compat.h"
#include "nvn_mtl.h"
#import <objc/runtime.h>
#import <os/lock.h>
#include <stdatomic.h>

static _Atomic int g_dm_mtl3 = 0;

int dm_mtl3_mode(void) {
    return atomic_load_explicit(&g_dm_mtl3, memory_order_relaxed);
}

void dm_set_mtl3_mode(int mtl3) {
    atomic_store_explicit(&g_dm_mtl3, mtl3 ? 1 : 0, memory_order_relaxed);
}

@implementation DmCompatAllocator
- (NSUInteger)allocatedSize { return 0; }
- (void)reset {}
@end

@implementation DmCompatCommitOptions
- (instancetype)init {
    if ((self = [super init])) {
        _handlers = [NSMutableArray array];
    }
    return self;
}
- (void)addFeedbackHandlerBlock:(DmCommitFeedbackBlock)handler {
    if (handler) {
        if (!_handlers) _handlers = [NSMutableArray array];
        [_handlers addObject:[handler copy]];
    }
}
@end

@interface DmRecTableIvarHolder : NSObject { @public id real; } @end
@implementation DmRecTableIvarHolder @end

static inline DmCompatArgumentTable *unwrap_compat_table(id obj) {
    if (!obj) return nil;
    if ([obj isKindOfClass:[DmCompatArgumentTable class]]) return (DmCompatArgumentTable *)obj;
    const char *cname = object_getClassName(obj);
    if (cname && strcmp(cname, "DmRecTable") == 0) {
        id real = ((DmRecTableIvarHolder *)obj)->real;
        if ([real isKindOfClass:[DmCompatArgumentTable class]]) return (DmCompatArgumentTable *)real;
    }
    return nil;
}

static os_unfair_lock s_tex_lock = OS_UNFAIR_LOCK_INIT;
static os_unfair_lock s_samp_lock = OS_UNFAIR_LOCK_INIT;
static NSMapTable *s_rid_textures = nil;
static NSMapTable *s_rid_samplers = nil;

void mtl_register_texture(id<MTLTexture> tex) {
    if (!dm_mtl3_mode() || !tex) return;
    uint64_t rid = tex.gpuResourceID._impl;
    if (!rid) return;
    @autoreleasepool {
        os_unfair_lock_lock(&s_tex_lock);
        if (!s_rid_textures) s_rid_textures = [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsOpaqueMemory | NSPointerFunctionsIntegerPersonality valueOptions:NSPointerFunctionsWeakMemory];
        [s_rid_textures setObject:tex forKey:(__bridge id)(void *)(uintptr_t)rid];
        os_unfair_lock_unlock(&s_tex_lock);
    }
}

void mtl_register_sampler(id<MTLSamplerState> samp) {
    if (!dm_mtl3_mode() || !samp) return;
    uint64_t rid = samp.gpuResourceID._impl;
    if (!rid) return;
    @autoreleasepool {
        os_unfair_lock_lock(&s_samp_lock);
        if (!s_rid_samplers) s_rid_samplers = [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsOpaqueMemory | NSPointerFunctionsIntegerPersonality valueOptions:NSPointerFunctionsWeakMemory];
        [s_rid_samplers setObject:samp forKey:(__bridge id)(void *)(uintptr_t)rid];
        os_unfair_lock_unlock(&s_samp_lock);
    }
}

id<MTLTexture> mtl_lookup_texture(uint64_t rid) {
    if (!rid) return nil;
    id<MTLTexture> tex = nil;
    @autoreleasepool {
        os_unfair_lock_lock(&s_tex_lock);
        tex = s_rid_textures ? [s_rid_textures objectForKey:(__bridge id)(void *)(uintptr_t)rid] : nil;
        os_unfair_lock_unlock(&s_tex_lock);
    }
    return tex;
}

id<MTLSamplerState> mtl_lookup_sampler(uint64_t rid) {
    if (!rid) return nil;
    id<MTLSamplerState> samp = nil;
    @autoreleasepool {
        os_unfair_lock_lock(&s_samp_lock);
        samp = s_rid_samplers ? [s_rid_samplers objectForKey:(__bridge id)(void *)(uintptr_t)rid] : nil;
        os_unfair_lock_unlock(&s_samp_lock);
    }
    return samp;
}

static __unsafe_unretained DmCompatArgumentTable *s_all_tables[64];
static int s_all_tables_count = 0;
static os_unfair_lock s_tables_lock = OS_UNFAIR_LOCK_INIT;

static __thread __unsafe_unretained DmCompatArgumentTable *s_active_vt = nil;
static __thread __unsafe_unretained DmCompatArgumentTable *s_active_ft = nil;
static __thread __unsafe_unretained DmCompatArgumentTable *s_active_mt = nil;
static __thread __unsafe_unretained DmCompatArgumentTable *s_active_ot = nil;
static __thread __unsafe_unretained DmCompatArgumentTable *s_active_ct = nil;

@implementation DmCompatArgumentTable {
    uint64_t _addresses[32];
    id<MTLBuffer> _buffers[32];
    NSUInteger _offsets[32];
    uint32_t _valid_mask;
    uint32_t _dirty_mask;
    id<MTLTexture> _textures[32];
    uint32_t _texture_valid_mask;
    uint32_t _texture_dirty_mask;
    id<MTLSamplerState> _samplers[32];
    uint32_t _sampler_valid_mask;
    uint32_t _sampler_dirty_mask;
    __unsafe_unretained id _encoder;
    MTLRenderStages _render_stages;
    BOOL _is_compute;
}

- (instancetype)init {
    if ((self = [super init])) {
        id<MTLBuffer> db = mtl_dummy_buf();
        id<MTLTexture> dt = mtl_dummy_tex(0, 0);
        id<MTLSamplerState> ds = mtl_dummy_samp();
        for (int i = 0; i < 32; i++) {
            _buffers[i] = db;
            _offsets[i] = 0;
            _textures[i] = dt;
            _samplers[i] = ds;
        }
        _valid_mask = 0xffffffffu;
        _texture_valid_mask = 0xffffffffu;
        _sampler_valid_mask = 0xffffffffu;
        _dirty_mask = 0xffffffffu;
        _texture_dirty_mask = 0xffffffffu;
        _sampler_dirty_mask = 0xffffffffu;
        os_unfair_lock_lock(&s_tables_lock);
        if (s_all_tables_count < 64) {
            s_all_tables[s_all_tables_count++] = self;
        }
        os_unfair_lock_unlock(&s_tables_lock);
    }
    return self;
}

- (void)dealloc {
    os_unfair_lock_lock(&s_tables_lock);
    for (int i = 0; i < s_all_tables_count; i++) {
        if (s_all_tables[i] == self) {
            s_all_tables[i] = s_all_tables[--s_all_tables_count];
            break;
        }
    }
    os_unfair_lock_unlock(&s_tables_lock);
}

static char kCompatVtKey;
static char kCompatFtKey;
static char kCompatMtKey;
static char kCompatOtKey;
static char kCompatCtKey;

+ (void)ensureArgsForEncoder:(id)encoder {
    if (!encoder || ![encoder conformsToProtocol:@protocol(MTLCommandEncoder)]) return;
    if ([encoder respondsToSelector:@selector(setVertexTexture:atIndex:)]) {
        DmCompatArgumentTable *vt = objc_getAssociatedObject(encoder, &kCompatVtKey);
        DmCompatArgumentTable *ft = objc_getAssociatedObject(encoder, &kCompatFtKey);
        DmCompatArgumentTable *mt = objc_getAssociatedObject(encoder, &kCompatMtKey);
        DmCompatArgumentTable *ot = objc_getAssociatedObject(encoder, &kCompatOtKey);
        if (!vt) vt = s_active_vt;
        if (!ft) ft = s_active_ft;
        DmCompatArgumentTable *tables[4] = {vt, ft, mt ?: s_active_mt, ot ?: s_active_ot};
        for (int i = 0; i < 4; i++) {
            DmCompatArgumentTable *t = tables[i];
            if (t && (t->_encoder != encoder || t->_dirty_mask || t->_texture_dirty_mask || t->_sampler_dirty_mask)) {
                [t applyDirtyToEncoder:encoder];
            }
        }
    } else if ([encoder respondsToSelector:@selector(setTexture:atIndex:)]) {
        DmCompatArgumentTable *ct = objc_getAssociatedObject(encoder, &kCompatCtKey);
        if (!ct) ct = s_active_ct;
        if (ct && (ct->_encoder != encoder || ct->_dirty_mask || ct->_texture_dirty_mask || ct->_sampler_dirty_mask)) {
            [ct applyDirtyToEncoder:encoder];
        }
    }
}

+ (void)notifyEncoderEnded:(id)encoder {
    if (!encoder || ![encoder conformsToProtocol:@protocol(MTLCommandEncoder)]) return;
    os_unfair_lock_lock(&s_tables_lock);
    for (int i = 0; i < s_all_tables_count; i++) {
        DmCompatArgumentTable *t = s_all_tables[i];
        if (t && t->_encoder == encoder) {
            t->_encoder = nil;
        }
    }
    if (s_active_vt && s_active_vt->_encoder == nil) s_active_vt = nil;
    if (s_active_ft && s_active_ft->_encoder == nil) s_active_ft = nil;
    if (s_active_mt && s_active_mt->_encoder == nil) s_active_mt = nil;
    if (s_active_ot && s_active_ot->_encoder == nil) s_active_ot = nil;
    if (s_active_ct && s_active_ct->_encoder == nil) s_active_ct = nil;
    os_unfair_lock_unlock(&s_tables_lock);
}

static inline void compat_bind_buf(id encoder, BOOL isCompute, MTLRenderStages stages, id<MTLBuffer> buf, NSUInteger off, NSUInteger idx) {
    if (isCompute) {
        if ([encoder respondsToSelector:@selector(setBuffer:offset:atIndex:)]) {
            [(id<MTLComputeCommandEncoder>)encoder setBuffer:buf offset:off atIndex:idx];
        }
        return;
    }
    if ((stages & MTLRenderStageVertex) && [encoder respondsToSelector:@selector(setVertexBuffer:offset:atIndex:)]) {
        [(id<MTLRenderCommandEncoder>)encoder setVertexBuffer:buf offset:off atIndex:idx];
    }
    if ((stages & MTLRenderStageFragment) && [encoder respondsToSelector:@selector(setFragmentBuffer:offset:atIndex:)]) {
        [(id<MTLRenderCommandEncoder>)encoder setFragmentBuffer:buf offset:off atIndex:idx];
    }
    if ((stages & MTLRenderStageMesh) && [encoder respondsToSelector:@selector(setMeshBuffer:offset:atIndex:)]) {
        [(id<MTLRenderCommandEncoder>)encoder setMeshBuffer:buf offset:off atIndex:idx];
    }
    if ((stages & MTLRenderStageObject) && [encoder respondsToSelector:@selector(setObjectBuffer:offset:atIndex:)]) {
        [(id<MTLRenderCommandEncoder>)encoder setObjectBuffer:buf offset:off atIndex:idx];
    }
}

static inline void compat_bind_tex(id encoder, BOOL isCompute, MTLRenderStages stages, id<MTLTexture> tex, NSUInteger idx) {
    if (isCompute) {
        if ([encoder conformsToProtocol:@protocol(MTLComputeCommandEncoder)]) {
            [(id<MTLComputeCommandEncoder>)encoder setTexture:tex atIndex:idx];
        }
        return;
    }
    if ((stages & MTLRenderStageVertex) && [encoder respondsToSelector:@selector(setVertexTexture:atIndex:)]) {
        [(id<MTLRenderCommandEncoder>)encoder setVertexTexture:tex atIndex:idx];
    }
    if ((stages & MTLRenderStageFragment) && [encoder respondsToSelector:@selector(setFragmentTexture:atIndex:)]) {
        [(id<MTLRenderCommandEncoder>)encoder setFragmentTexture:tex atIndex:idx];
    }
    if ((stages & MTLRenderStageMesh) && [encoder respondsToSelector:@selector(setMeshTexture:atIndex:)]) {
        [(id<MTLRenderCommandEncoder>)encoder setMeshTexture:tex atIndex:idx];
    }
    if ((stages & MTLRenderStageObject) && [encoder respondsToSelector:@selector(setObjectTexture:atIndex:)]) {
        [(id<MTLRenderCommandEncoder>)encoder setObjectTexture:tex atIndex:idx];
    }
}

static inline void compat_bind_samp(id encoder, BOOL isCompute, MTLRenderStages stages, id<MTLSamplerState> samp, NSUInteger idx) {
    if (isCompute) {
        if ([encoder respondsToSelector:@selector(setSamplerState:atIndex:)]) {
            [(id<MTLComputeCommandEncoder>)encoder setSamplerState:samp atIndex:idx];
        }
        return;
    }
    if ((stages & MTLRenderStageVertex) && [encoder respondsToSelector:@selector(setVertexSamplerState:atIndex:)]) {
        [(id<MTLRenderCommandEncoder>)encoder setVertexSamplerState:samp atIndex:idx];
    }
    if ((stages & MTLRenderStageFragment) && [encoder respondsToSelector:@selector(setFragmentSamplerState:atIndex:)]) {
        [(id<MTLRenderCommandEncoder>)encoder setFragmentSamplerState:samp atIndex:idx];
    }
    if ((stages & MTLRenderStageMesh) && [encoder respondsToSelector:@selector(setMeshSamplerState:atIndex:)]) {
        [(id<MTLRenderCommandEncoder>)encoder setMeshSamplerState:samp atIndex:idx];
    }
    if ((stages & MTLRenderStageObject) && [encoder respondsToSelector:@selector(setObjectSamplerState:atIndex:)]) {
        [(id<MTLRenderCommandEncoder>)encoder setObjectSamplerState:samp atIndex:idx];
    }
}

- (void)applyToIndex:(NSUInteger)index {
    if (index >= 32) return;
    id enc = _encoder;
    if (!enc || !(_valid_mask & (1u << index))) return;
    id<MTLBuffer> buf = _buffers[index] ? _buffers[index] : mtl_dummy_buf();
    NSUInteger off = _offsets[index];
    if (!buf) buf = mtl_dummy_buf();
    if (buf) {
        if (off >= buf.length) off = 0;
        off &= ~3u;
    }
    compat_bind_buf(enc, _is_compute, _render_stages, buf, off, index);
    _dirty_mask &= ~(1u << index);
}

- (void)applyTextureToIndex:(NSUInteger)index {
    if (index >= 32) return;
    id enc = _encoder;
    if (!enc || !(_texture_valid_mask & (1u << index))) return;
    id<MTLTexture> tex = _textures[index] ? _textures[index] : mtl_dummy_tex(0, 0);
    if (!tex) return;
    compat_bind_tex(enc, _is_compute, _render_stages, tex, index);
    _texture_dirty_mask &= ~(1u << index);
}

- (void)applySamplerToIndex:(NSUInteger)index {
    if (index >= 32) return;
    id enc = _encoder;
    if (!enc || !(_sampler_valid_mask & (1u << index))) return;
    id<MTLSamplerState> samp = _samplers[index] ? _samplers[index] : mtl_dummy_samp();
    if (!samp) return;
    compat_bind_samp(enc, _is_compute, _render_stages, samp, index);
    _sampler_dirty_mask &= ~(1u << index);
}

- (void)applyAllToEncoder:(id)encoder {
    if (!encoder) return;
    _encoder = encoder;
    _dirty_mask = 0;
    _texture_dirty_mask = 0;
    _sampler_dirty_mask = 0;
    id<MTLBuffer> d = mtl_dummy_buf();
    for (NSUInteger i = 0; i < 32; i++) {
        if (_valid_mask & (1u << i)) {
            id<MTLBuffer> buf = _buffers[i] ? _buffers[i] : d;
            NSUInteger off = _offsets[i];
            if (!buf) buf = d;
            if (buf) {
                if (off >= buf.length) off = 0;
                off &= ~3u;
                compat_bind_buf(encoder, _is_compute, _render_stages, buf, off, i);
            }
        }
        if (_texture_valid_mask & (1u << i)) {
            id<MTLTexture> tex = _textures[i] ? _textures[i] : mtl_dummy_tex(0, 0);
            if (tex) compat_bind_tex(encoder, _is_compute, _render_stages, tex, i);
        }
        if (_sampler_valid_mask & (1u << i)) {
            id<MTLSamplerState> samp = _samplers[i] ? _samplers[i] : mtl_dummy_samp();
            if (samp) compat_bind_samp(encoder, _is_compute, _render_stages, samp, i);
        }
    }
}

- (void)applyDirtyToEncoder:(id)encoder {
    if (!encoder) return;
    if (_encoder != encoder) {
        [self applyAllToEncoder:encoder];
        return;
    }
    if (_dirty_mask) {
        uint32_t mask = _dirty_mask;
        _dirty_mask = 0;
        id<MTLBuffer> d = mtl_dummy_buf();
        for (NSUInteger i = 0; i < 32; i++) {
            if ((mask & (1u << i)) && (_valid_mask & (1u << i))) {
                id<MTLBuffer> buf = _buffers[i] ? _buffers[i] : d;
                NSUInteger off = _offsets[i];
                if (!buf) buf = d;
                if (buf) {
                    if (off >= buf.length) off = 0;
                    off &= ~3u;
                    compat_bind_buf(encoder, _is_compute, _render_stages, buf, off, i);
                }
            }
        }
    }
    if (_texture_dirty_mask) {
        uint32_t mask = _texture_dirty_mask;
        _texture_dirty_mask = 0;
        for (NSUInteger i = 0; i < 32; i++) {
            if ((mask & (1u << i)) && (_texture_valid_mask & (1u << i))) {
                id<MTLTexture> tex = _textures[i] ? _textures[i] : mtl_dummy_tex(0, 0);
                if (tex) compat_bind_tex(encoder, _is_compute, _render_stages, tex, i);
            }
        }
    }
    if (_sampler_dirty_mask) {
        uint32_t mask = _sampler_dirty_mask;
        _sampler_dirty_mask = 0;
        for (NSUInteger i = 0; i < 32; i++) {
            if ((mask & (1u << i)) && (_sampler_valid_mask & (1u << i))) {
                id<MTLSamplerState> samp = _samplers[i] ? _samplers[i] : mtl_dummy_samp();
                if (samp) compat_bind_samp(encoder, _is_compute, _render_stages, samp, i);
            }
        }
    }
}

- (void)setAddress:(uint64_t)address atIndex:(NSUInteger)index {
    if (index >= 32) return;
    _addresses[index] = address;
    _dirty_mask |= (1u << index);
    if (address) {
        void *b = NULL;
        uint64_t off = 0;
        if ((mtl_gpu_to_buf(address, 1, &b, &off) || mtl_addr(address, 1, &b, &off)) && b) {
            id<MTLBuffer> mbuf = (__bridge id<MTLBuffer>)b;
            if (off < mbuf.length) {
                _buffers[index] = mbuf;
                _offsets[index] = (NSUInteger)(off & ~3u);
            } else {
                _buffers[index] = mtl_dummy_buf();
                _offsets[index] = 0;
            }
        } else {
            _buffers[index] = mtl_dummy_buf();
            _offsets[index] = 0;
        }
    } else {
        _buffers[index] = mtl_dummy_buf();
        _offsets[index] = 0;
    }
    _valid_mask |= (1u << index);
    [self applyToIndex:index];
}

- (void)setBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index {
    if (index >= 32) return;
    id<MTLBuffer> mbuf = buffer ? buffer : mtl_dummy_buf();
    NSUInteger off = (buffer && offset < buffer.length) ? (offset & ~3u) : 0;
    _addresses[index] = buffer ? (buffer.gpuAddress + off) : 0;
    _buffers[index] = mbuf;
    _offsets[index] = off;
    _valid_mask |= (1u << index);
    _dirty_mask |= (1u << index);
    [self applyToIndex:index];
}

- (void)setTexture:(MTLResourceID)texture atIndex:(NSUInteger)index {
    if (index >= 32) return;
    id<MTLTexture> tex = nil;
    if (texture._impl) {
        tex = mtl_lookup_texture(texture._impl);
        if (!tex && texture._impl < 65536) {
            tex = mtl_lookup_texture_by_tid((uint32_t)texture._impl);
        }
    }
    if (!tex) tex = mtl_dummy_tex(0, 0);
    _textures[index] = tex;
    _texture_valid_mask |= (1u << index);
    _texture_dirty_mask |= (1u << index);
    [self applyTextureToIndex:index];
}

- (void)setSamplerState:(MTLResourceID)sampler atIndex:(NSUInteger)index {
    if (index >= 32) return;
    id<MTLSamplerState> samp = nil;
    if (sampler._impl) {
        samp = mtl_lookup_sampler(sampler._impl);
        if (!samp && sampler._impl < 65536) {
            samp = mtl_lookup_sampler_by_sid((uint32_t)sampler._impl);
        }
    }
    if (!samp) samp = mtl_dummy_samp();
    _samplers[index] = samp;
    _sampler_valid_mask |= (1u << index);
    _sampler_dirty_mask |= (1u << index);
    [self applySamplerToIndex:index];
}

- (void)bindToRenderEncoder:(id)encoder stages:(MTLRenderStages)stages {
    _render_stages = (_encoder == encoder) ? (_render_stages | stages) : stages;
    _encoder = encoder;
    _is_compute = NO;
    if (stages & MTLRenderStageVertex) {
        s_active_vt = self;
        if (encoder) objc_setAssociatedObject(encoder, &kCompatVtKey, self, OBJC_ASSOCIATION_ASSIGN);
    }
    if (stages & MTLRenderStageFragment) {
        s_active_ft = self;
        if (encoder) objc_setAssociatedObject(encoder, &kCompatFtKey, self, OBJC_ASSOCIATION_ASSIGN);
    }
    if (stages & MTLRenderStageMesh) {
        s_active_mt = self;
        if (encoder) objc_setAssociatedObject(encoder, &kCompatMtKey, self, OBJC_ASSOCIATION_ASSIGN);
    }
    if (stages & MTLRenderStageObject) {
        s_active_ot = self;
        if (encoder) objc_setAssociatedObject(encoder, &kCompatOtKey, self, OBJC_ASSOCIATION_ASSIGN);
    }
    [self applyAllToEncoder:encoder];
}

- (void)bindToComputeEncoder:(id)encoder {
    _encoder = encoder;
    _is_compute = YES;
    _render_stages = 0;
    s_active_ct = self;
    if (encoder) objc_setAssociatedObject(encoder, &kCompatCtKey, self, OBJC_ASSOCIATION_ASSIGN);
    [self applyAllToEncoder:encoder];
}
@end

@interface DmCbFenceTracker : NSObject {
@public
    id<MTLDevice> _dev;
    NSMutableArray<id<MTLFence>> *_fences;
    int _nextUpdateIdx;
    int _readyWaitIdx;
    BOOL _hasUpdate;
    void *_lastUpdatingEncoder;
    void *_lastWaitingEncoder;
}
- (instancetype)initWithDevice:(id<MTLDevice>)dev;
- (id<MTLFence>)allocUpdateFenceOnDevice:(id<MTLDevice>)dev;
- (id<MTLFence>)currentWaitFence;
@end

@implementation DmCbFenceTracker
- (instancetype)initWithDevice:(id<MTLDevice>)dev {
    if ((self = [super init])) {
        _dev = dev;
        _fences = [NSMutableArray arrayWithCapacity:32];
        for (int i = 0; i < 32; i++) {
            id<MTLFence> f = [dev newFence];
            if (f) [_fences addObject:f];
        }
        _nextUpdateIdx = 0;
        _readyWaitIdx = -1;
        _hasUpdate = NO;
        _lastUpdatingEncoder = NULL;
        _lastWaitingEncoder = NULL;
    }
    return self;
}

- (id<MTLFence>)allocUpdateFenceOnDevice:(id<MTLDevice>)dev {
    if (!_dev && dev) _dev = dev;
    if (_nextUpdateIdx >= (int)_fences.count) {
        id<MTLDevice> d = _dev ? _dev : dev;
        id<MTLFence> f = d ? [d newFence] : nil;
        if (f) [_fences addObject:f];
        else if (_fences.count > 0) return _fences[_fences.count - 1];
        else return nil;
    }
    int uIdx = _nextUpdateIdx++;
    _readyWaitIdx = uIdx;
    return _fences[uIdx];
}

- (id<MTLFence>)currentWaitFence {
    if (_readyWaitIdx >= 0 && _readyWaitIdx < (int)_fences.count) {
        return _fences[_readyWaitIdx];
    }
    return nil;
}
@end

static char kFenceKey;
static char kEncCbKey;

void mtl_compat_tag_encoder(id enc, id cb) {
    if (!dm_mtl3_mode()) return;
    if (enc && cb) objc_setAssociatedObject(enc, &kEncCbKey, cb, OBJC_ASSOCIATION_ASSIGN);
}

static inline id encoder_cb(id enc, id explicitCb) {
    id cb = enc ? objc_getAssociatedObject(enc, &kEncCbKey) : nil;
    if (!cb) cb = explicitCb;
    if (!cb && enc && [enc respondsToSelector:@selector(commandBuffer)]) cb = [(id)enc commandBuffer];
    return cb;
}

@implementation DmCompatComputeBlitEncoder {
    id<MTLCommandBuffer> _cb;
    id<MTLComputeCommandEncoder> _compute;
    id<MTLBlitCommandEncoder> _blit;
    id<MTLFence> _handoffFence;
    id<MTLFence> _pendingWaitFence;
    id _argTable;
    DmCompatArgumentTable *_boundTable;
    id<MTLComputePipelineState> _pso;
    NSString *_label;
    BOOL _ended;
    BOOL _handoffPending;
}

- (instancetype)initWithCommandBuffer:(id<MTLCommandBuffer>)cb {
    if ((self = [super init])) {
        _cb = cb;
    }
    return self;
}

- (id<MTLDevice>)device { return _cb.device; }
- (id<MTLCommandBuffer>)commandBuffer { return _cb; }
- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)label {
    _label = [label copy];
    if (_compute) _compute.label = label;
    if (_blit) _blit.label = label;
}

- (void)ensureBlit {
    if (_ended || _blit) return;
    if (_compute) {
        if (!_handoffFence) _handoffFence = [_cb.device newFence];
        if (_handoffFence) {
            [_compute updateFence:_handoffFence];
            _handoffPending = YES;
        }
        [_compute endEncoding];
        _compute = nil;
    }
    _blit = [_cb blitCommandEncoder];
    if (_label) _blit.label = _label;
    if (_handoffPending && _handoffFence) {
        [_blit waitForFence:_handoffFence];
        _handoffPending = NO;
    }
    if (_pendingWaitFence) {
        [_blit waitForFence:_pendingWaitFence];
        _pendingWaitFence = nil;
    }
}

- (void)ensureCompute {
    if (_ended || _compute) return;
    if (_blit) {
        if (!_handoffFence) _handoffFence = [_cb.device newFence];
        if (_handoffFence) {
            [_blit updateFence:_handoffFence];
            _handoffPending = YES;
        }
        [_blit endEncoding];
        _blit = nil;
    }
    _compute = [_cb computeCommandEncoder];
    if (_label) _compute.label = _label;
    if (_handoffPending && _handoffFence) {
        [_compute waitForFence:_handoffFence];
        _handoffPending = NO;
    }
    if (_pendingWaitFence) {
        [_compute waitForFence:_pendingWaitFence];
        _pendingWaitFence = nil;
    }
    if (_pso) [_compute setComputePipelineState:_pso];
    if (_boundTable) [_boundTable bindToComputeEncoder:_compute];
}

- (void)setComputePipelineState:(id<MTLComputePipelineState>)state {
    _pso = state;
    if (_compute) [_compute setComputePipelineState:state];
}

- (void)setArgumentTable:(id)table {
    _argTable = table;
    DmCompatArgumentTable *t = unwrap_compat_table(table);
    _boundTable = t;
    if (_compute && t) [t bindToComputeEncoder:_compute];
}

- (void)setBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index {
    [self ensureCompute];
    [_compute setBuffer:buffer offset:offset atIndex:index];
}

- (void)setTexture:(id<MTLTexture>)texture atIndex:(NSUInteger)index {
    [self ensureCompute];
    [_compute setTexture:texture atIndex:index];
}

- (void)setSamplerState:(id<MTLSamplerState>)sampler atIndex:(NSUInteger)index {
    [self ensureCompute];
    [_compute setSamplerState:sampler atIndex:index];
}

- (void)dispatchThreadgroups:(MTLSize)threadgroupsPerGrid threadsPerThreadgroup:(MTLSize)threadsPerThreadgroup {
    [self ensureCompute];
    [DmCompatArgumentTable ensureArgsForEncoder:_compute];
    [_compute dispatchThreadgroups:threadgroupsPerGrid threadsPerThreadgroup:threadsPerThreadgroup];
}

- (void)dispatchThreadgroupsWithIndirectBuffer:(id<MTLBuffer>)indirectBuffer indirectBufferOffset:(NSUInteger)indirectBufferOffset threadsPerThreadgroup:(MTLSize)threadsPerThreadgroup {
    [self ensureCompute];
    [DmCompatArgumentTable ensureArgsForEncoder:_compute];
    [_compute dispatchThreadgroupsWithIndirectBuffer:indirectBuffer indirectBufferOffset:indirectBufferOffset threadsPerThreadgroup:threadsPerThreadgroup];
}

- (void)endEncoding {
    if (_ended) return;
    _ended = YES;
    if (_compute) { [_compute endEncoding]; _compute = nil; }
    if (_blit) { [_blit endEncoding]; _blit = nil; }
    [DmCompatArgumentTable notifyEncoderEnded:self];
}
@end

#if DM_HAVE_MTL4_SDK
static inline MTLStages dm_to_mtl_stages(unsigned m) API_AVAILABLE(ios(26.0), macos(26.0)) {
    if ((m & DM_STAGE_ALL) == DM_STAGE_ALL) return MTLStageAll;
    MTLStages s = 0;
    if (m & DM_STAGE_VERTEX) s |= MTLStageVertex;
    if (m & DM_STAGE_MESH) s |= MTLStageMesh;
    if (m & DM_STAGE_FRAGMENT) s |= MTLStageFragment;
    if (m & DM_STAGE_DISPATCH) s |= MTLStageDispatch;
    if (m & DM_STAGE_BLIT) s |= MTLStageBlit;
    return s;
}
static inline MTL4VisibilityOptions dm_to_mtl4_vis(unsigned v) API_AVAILABLE(ios(26.0), macos(26.0)) {
    MTL4VisibilityOptions o = MTL4VisibilityOptionNone;
    if (v & DM_VIS_DEVICE) o |= MTL4VisibilityOptionDevice;
    if (v & DM_VIS_ALIAS) o |= MTL4VisibilityOptionResourceAlias;
    return o;
}
#endif

id dm_alloc_new(id<MTLDevice> dev, NSString *label, NSError **err) {
    if (dm_mtl3_mode()) {
        (void)dev; (void)label; (void)err;
        return [DmCompatAllocator new];
    }
#if DM_HAVE_MTL4_SDK
    if (@available(iOS 26.0, macOS 26.0, *)) {
        MTL4CommandAllocatorDescriptor *ad = [MTL4CommandAllocatorDescriptor new];
        if (label) ad.label = label;
        return [dev newCommandAllocatorWithDescriptor:ad error:err];
    }
#endif
    return nil;
}

void dm_alloc_reset(id alloc) {
    if (!alloc || dm_mtl3_mode()) return;
#if DM_HAVE_MTL4_SDK
    if (@available(iOS 26.0, macOS 26.0, *)) {
        [(id<MTL4CommandAllocator>)alloc reset];
    }
#endif
}

uint64_t dm_alloc_size(id alloc) {
    if (!alloc || dm_mtl3_mode()) return 0;
#if DM_HAVE_MTL4_SDK
    if (@available(iOS 26.0, macOS 26.0, *)) {
        return [(id<MTL4CommandAllocator>)alloc allocatedSize];
    }
#endif
    return 0;
}

id dm_arg_table_new(id<MTLDevice> dev, NSUInteger maxBuf, NSUInteger maxTex, NSUInteger maxSamp, NSError **err) {
    if (dm_mtl3_mode()) {
        (void)dev; (void)maxBuf; (void)maxTex; (void)maxSamp; (void)err;
        return [DmCompatArgumentTable new];
    }
#if DM_HAVE_MTL4_SDK
    if (@available(iOS 26.0, macOS 26.0, *)) {
        MTL4ArgumentTableDescriptor *d = [MTL4ArgumentTableDescriptor new];
        d.maxBufferBindCount = maxBuf;
        d.maxTextureBindCount = maxTex;
        d.maxSamplerStateBindCount = maxSamp;
        return [dev newArgumentTableWithDescriptor:d error:err];
    }
#endif
    return nil;
}

id dm_rp_new(void) {
    if (dm_mtl3_mode()) return [MTLRenderPassDescriptor new];
#if DM_HAVE_MTL4_SDK
    if (@available(iOS 26.0, macOS 26.0, *)) {
        return [MTL4RenderPassDescriptor new];
    }
#endif
    return [MTLRenderPassDescriptor new];
}

id dm_cb_new(id<MTLDevice> dev, id queue, id res) {
    if (dm_mtl3_mode()) {
        id<MTLCommandBuffer> cb = [(id<MTLCommandQueue>)queue commandBuffer];
#if DM_HAVE_RESIDENCY_SDK
        if (@available(iOS 18.0, macOS 15.0, *)) {
            if (res && [cb respondsToSelector:@selector(useResidencySet:)]) {
                [cb useResidencySet:(id<MTLResidencySet>)res];
            }
        }
#else
        (void)res;
#endif
        return cb;
    }
#if DM_HAVE_MTL4_SDK
    if (@available(iOS 26.0, macOS 26.0, *)) {
        id<MTL4CommandBuffer> cb = [dev newCommandBuffer];
        if (res && [cb respondsToSelector:@selector(useResidencySet:)]) {
            [(id<MTLCommandBuffer>)cb useResidencySet:(id<MTLResidencySet>)res];
        }
        return cb;
    }
#endif
    (void)dev; (void)queue; (void)res;
    return nil;
}

void dm_cb_begin(id cb, id alloc) {
    if (!cb || dm_mtl3_mode()) return;
#if DM_HAVE_MTL4_SDK
    if (@available(iOS 26.0, macOS 26.0, *)) {
        [(id<MTL4CommandBuffer>)cb beginCommandBufferWithAllocator:(id<MTL4CommandAllocator>)alloc];
    }
#else
    (void)alloc;
#endif
}

void dm_cb_end(id cb) {
    if (!cb || dm_mtl3_mode()) return;
#if DM_HAVE_MTL4_SDK
    if (@available(iOS 26.0, macOS 26.0, *)) {
        [(id<MTL4CommandBuffer>)cb endCommandBuffer];
    }
#endif
}

id dm_cb_render_encoder(id cb, id rp) {
    if (!cb) return nil;
    if (dm_mtl3_mode()) {
        id<MTLRenderCommandEncoder> enc = [(id<MTLCommandBuffer>)cb renderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)rp];
        mtl_compat_tag_encoder(enc, cb);
        return enc;
    }
#if DM_HAVE_MTL4_SDK
    if (@available(iOS 26.0, macOS 26.0, *)) {
        return [(id<MTL4CommandBuffer>)cb renderCommandEncoderWithDescriptor:(MTL4RenderPassDescriptor *)rp];
    }
#endif
    return nil;
}

id dm_commit_opts_new(void) {
    if (dm_mtl3_mode()) return [DmCompatCommitOptions new];
#if DM_HAVE_MTL4_SDK
    if (@available(iOS 26.0, macOS 26.0, *)) {
        return [MTL4CommitOptions new];
    }
#endif
    return nil;
}

void dm_commit_opts_add(id opts, DmCommitFeedbackBlock block) {
    if (!opts || !block) return;
    if (dm_mtl3_mode()) {
        [(DmCompatCommitOptions *)opts addFeedbackHandlerBlock:block];
        return;
    }
#if DM_HAVE_MTL4_SDK
    if (@available(iOS 26.0, macOS 26.0, *)) {
        DmCommitFeedbackBlock copyBlock = [block copy];
        [(MTL4CommitOptions *)opts addFeedbackHandler:^(id<MTL4CommitFeedback> f) {
            copyBlock(f.error, f.GPUStartTime, f.GPUEndTime);
        }];
    }
#endif
}

void dm_q_commit(id queue, id const *cbs, NSUInteger count, id opts) {
    if (dm_mtl3_mode()) {
        NSArray *handlers = nil;
        if (opts && [opts isKindOfClass:[DmCompatCommitOptions class]]) {
            DmCompatCommitOptions *opt = (DmCompatCommitOptions *)opts;
            if (opt->_handlers.count > 0) handlers = [opt->_handlers copy];
        }
        BOOL dispatched = NO;
        for (NSUInteger i = 0; i < count; i++) {
            id<MTLCommandBuffer> b = (id<MTLCommandBuffer>)cbs[i];
            if (!b) continue;
            BOOL isLast = (i + 1 == count);
            BOOL hasHandlers = (isLast && handlers.count > 0);
            if (hasHandlers) dispatched = YES;
            [b addCompletedHandler:^(id<MTLCommandBuffer> cb) {
                if (cb.status == MTLCommandBufferStatusError || cb.error) {
                    fprintf(stderr, "[mtl3-cb-err] command buffer %p error (status=%ld): %s\n",
                            (__bridge void *)cb, (long)cb.status,
                            cb.error ? cb.error.localizedDescription.UTF8String : "unknown error");
                }
                if (hasHandlers) {
                    @autoreleasepool {
                        for (DmCommitFeedbackBlock h in handlers) {
                            h(cb.error, cb.GPUStartTime, cb.GPUEndTime);
                        }
                    }
                }
            }];
            [b commit];
        }
        if (handlers.count > 0 && !dispatched) {
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
                @autoreleasepool {
                    for (DmCommitFeedbackBlock h in handlers) h(nil, 0.0, 0.0);
                }
            });
        }
        return;
    }
#if DM_HAVE_MTL4_SDK
    if (@available(iOS 26.0, macOS 26.0, *)) {
        if (opts) {
            [(id<MTL4CommandQueue>)queue commit:(id<MTL4CommandBuffer> const *)cbs count:count options:(MTL4CommitOptions *)opts];
        } else {
            [(id<MTL4CommandQueue>)queue commit:(id<MTL4CommandBuffer> const *)cbs count:count];
        }
    }
#endif
}

void dm_q_add_residency(id queue, id res) {
    if (!queue || !res) return;
    if (dm_mtl3_mode()) {
#if DM_HAVE_RESIDENCY_SDK
        if (@available(iOS 18.0, macOS 15.0, *)) {
            if ([queue respondsToSelector:@selector(addResidencySet:)]) {
                [(id<MTLCommandQueue>)queue addResidencySet:(id<MTLResidencySet>)res];
            }
        }
#endif
        return;
    }
#if DM_HAVE_MTL4_SDK
    if (@available(iOS 26.0, macOS 26.0, *)) {
        if ([queue respondsToSelector:@selector(addResidencySet:)]) {
            [(id<MTL4CommandQueue>)queue addResidencySet:(id<MTLResidencySet>)res];
        }
    }
#endif
}

void dm_q_signal(id queue, id<MTLSharedEvent> ev, uint64_t val) {
    if (!queue || !ev) return;
    if (dm_mtl3_mode()) {
        @autoreleasepool {
            id<MTLCommandBuffer> cb = [(id<MTLCommandQueue>)queue commandBuffer];
            if (cb) {
                [cb encodeSignalEvent:ev value:val];
                [cb commit];
                return;
            }
        }
        ev.signaledValue = val;
        return;
    }
#if DM_HAVE_MTL4_SDK
    if (@available(iOS 26.0, macOS 26.0, *)) {
        [(id<MTL4CommandQueue>)queue signalEvent:ev value:val];
    }
#endif
}

void dm_q_wait(id queue, id<MTLSharedEvent> ev, uint64_t val) {
    if (!queue || !ev) return;
    if (dm_mtl3_mode()) {
        @autoreleasepool {
            id<MTLCommandBuffer> cb = [(id<MTLCommandQueue>)queue commandBuffer];
            if (cb) {
                [cb encodeWaitForEvent:ev value:val];
                [cb commit];
            }
        }
        return;
    }
#if DM_HAVE_MTL4_SDK
    if (@available(iOS 26.0, macOS 26.0, *)) {
        [(id<MTL4CommandQueue>)queue waitForEvent:ev value:val];
    }
#endif
}

void dm_q_wait_drawable(id queue, id<CAMetalDrawable> dr) {
    if (!queue || !dr || dm_mtl3_mode()) return;
#if DM_HAVE_MTL4_SDK
    if (@available(iOS 26.0, macOS 26.0, *)) {
        [(id<MTL4CommandQueue>)queue waitForDrawable:dr];
    }
#endif
}

void dm_q_signal_drawable(id queue, id<CAMetalDrawable> dr) {
    if (!queue || !dr || dm_mtl3_mode()) return;
#if DM_HAVE_MTL4_SDK
    if (@available(iOS 26.0, macOS 26.0, *)) {
        [(id<MTL4CommandQueue>)queue signalDrawable:dr];
    }
#endif
}

void dm_compat_bar_queue(id explicitCb, id enc) {
    if (!enc) return;
    id cb = encoder_cb(enc, explicitCb);
    if (!cb) return;
    DmCbFenceTracker *tracker = objc_getAssociatedObject(cb, &kFenceKey);
    if (!tracker || !tracker->_hasUpdate || tracker->_readyWaitIdx < 0) return;
    if (tracker->_lastUpdatingEncoder == (__bridge void *)enc) return;
    if (tracker->_lastWaitingEncoder == (__bridge void *)enc) return;
    id<MTLFence> f = [tracker currentWaitFence];
    if (!f) return;
    if ([enc respondsToSelector:@selector(waitForFence:beforeStages:)]) {
        [(id<MTLRenderCommandEncoder>)enc waitForFence:f beforeStages:MTLRenderStageVertex | MTLRenderStageObject | MTLRenderStageMesh | MTLRenderStageFragment];
    } else if ([enc respondsToSelector:@selector(waitForFence:)]) {
        [(id<MTLComputeCommandEncoder>)enc waitForFence:f];
    } else {
        return;
    }
    tracker->_lastWaitingEncoder = (__bridge void *)enc;
}

void dm_compat_bar_after(id explicitCb, id enc) {
    if (!enc) return;
    id cb = encoder_cb(enc, explicitCb);
    if (!cb) return;
    DmCbFenceTracker *tracker = objc_getAssociatedObject(cb, &kFenceKey);
    if (!tracker && [cb respondsToSelector:@selector(device)]) {
        id dev = [cb device];
        if (dev) {
            tracker = [[DmCbFenceTracker alloc] initWithDevice:dev];
            if (tracker) objc_setAssociatedObject(cb, &kFenceKey, tracker, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
    if (!tracker) return;
    if (tracker->_hasUpdate && tracker->_lastUpdatingEncoder == (__bridge void *)enc) return;
    id dev = [cb respondsToSelector:@selector(device)] ? [cb device] : nil;
    id<MTLFence> f = [tracker allocUpdateFenceOnDevice:dev];
    if (!f) return;
    if ([enc respondsToSelector:@selector(updateFence:afterStages:)]) {
        [(id<MTLRenderCommandEncoder>)enc updateFence:f afterStages:MTLRenderStageFragment];
    } else if ([enc respondsToSelector:@selector(updateFence:)]) {
        [(id<MTLComputeCommandEncoder>)enc updateFence:f];
    } else {
        return;
    }
    tracker->_hasUpdate = YES;
    tracker->_lastUpdatingEncoder = (__bridge void *)enc;
    tracker->_lastWaitingEncoder = NULL;
}

void dm_compat_bar_encoder(id enc, unsigned afterStages, unsigned beforeStages) {
    if (!enc) return;
    if ([enc respondsToSelector:@selector(memoryBarrierWithScope:afterStages:beforeStages:)]) {
        MTLRenderStages a = 0, b = 0;
        if (afterStages & DM_STAGE_VERTEX) a |= MTLRenderStageVertex;
        if (afterStages & DM_STAGE_FRAGMENT) a |= MTLRenderStageFragment;
        if (beforeStages & DM_STAGE_VERTEX) b |= MTLRenderStageVertex;
        if (beforeStages & DM_STAGE_FRAGMENT) b |= MTLRenderStageFragment;
        if (!a) a = MTLRenderStageFragment;
        if (!b) b = MTLRenderStageVertex;
        [(id<MTLRenderCommandEncoder>)enc memoryBarrierWithScope:MTLBarrierScopeBuffers | MTLBarrierScopeTextures afterStages:a beforeStages:b];
    } else if ([enc respondsToSelector:@selector(memoryBarrierWithScope:)]) {
        [(id<MTLComputeCommandEncoder>)enc memoryBarrierWithScope:MTLBarrierScopeBuffers | MTLBarrierScopeTextures];
    }
}

void dm_mtl4_bar_queue(id enc, unsigned afterStages, unsigned beforeStages, unsigned visFlags) {
    if (!enc) return;
#if DM_HAVE_MTL4_SDK
    if (@available(iOS 26.0, macOS 26.0, *)) {
        [(id<MTL4CommandEncoder>)enc barrierAfterQueueStages:dm_to_mtl_stages(afterStages)
                                                beforeStages:dm_to_mtl_stages(beforeStages)
                                           visibilityOptions:dm_to_mtl4_vis(visFlags)];
    }
#else
    (void)afterStages; (void)beforeStages; (void)visFlags;
#endif
}

void dm_mtl4_bar_after(id enc, unsigned afterStages, unsigned beforeQueueStages, unsigned visFlags) {
    if (!enc) return;
#if DM_HAVE_MTL4_SDK
    if (@available(iOS 26.0, macOS 26.0, *)) {
        [(id<MTL4CommandEncoder>)enc barrierAfterStages:dm_to_mtl_stages(afterStages)
                                       beforeQueueStages:dm_to_mtl_stages(beforeQueueStages)
                                       visibilityOptions:dm_to_mtl4_vis(visFlags)];
    }
#else
    (void)afterStages; (void)beforeQueueStages; (void)visFlags;
#endif
}

void dm_mtl4_bar_encoder(id enc, unsigned afterStages, unsigned beforeStages, unsigned visFlags) {
    if (!enc) return;
#if DM_HAVE_MTL4_SDK
    if (@available(iOS 26.0, macOS 26.0, *)) {
        [(id<MTL4CommandEncoder>)enc barrierAfterEncoderStages:dm_to_mtl_stages(afterStages)
                                           beforeEncoderStages:dm_to_mtl_stages(beforeStages)
                                             visibilityOptions:dm_to_mtl4_vis(visFlags)];
    }
#else
    (void)afterStages; (void)beforeStages; (void)visFlags;
#endif
}

void dm_tbl_set_addr_real(id tbl, uint64_t gpu, NSUInteger idx) {
    if (!tbl) return;
    if (dm_mtl3_mode()) {
        [(DmCompatArgumentTable *)tbl setAddress:gpu atIndex:idx];
        return;
    }
#if DM_HAVE_MTL4_SDK
    if (@available(iOS 26.0, macOS 26.0, *)) {
        [(id<MTL4ArgumentTable>)tbl setAddress:gpu atIndex:idx];
    }
#endif
}

void dm_tbl_set_tex_real(id tbl, uint64_t rid, NSUInteger idx) {
    if (!tbl) return;
    if (dm_mtl3_mode()) {
        [(DmCompatArgumentTable *)tbl setTexture:(MTLResourceID){rid} atIndex:idx];
        return;
    }
#if DM_HAVE_MTL4_SDK
    if (@available(iOS 26.0, macOS 26.0, *)) {
        [(id<MTL4ArgumentTable>)tbl setTexture:(MTLResourceID){rid} atIndex:idx];
    }
#endif
}

void dm_tbl_set_samp_real(id tbl, uint64_t rid, NSUInteger idx) {
    if (!tbl) return;
    if (dm_mtl3_mode()) {
        [(DmCompatArgumentTable *)tbl setSamplerState:(MTLResourceID){rid} atIndex:idx];
        return;
    }
#if DM_HAVE_MTL4_SDK
    if (@available(iOS 26.0, macOS 26.0, *)) {
        [(id<MTL4ArgumentTable>)tbl setSamplerState:(MTLResourceID){rid} atIndex:idx];
    }
#endif
}

void dm_r_set_table_real(id enc, id tbl, MTLRenderStages stages) {
    if (!enc) return;
    if (dm_mtl3_mode()) {
        DmCompatArgumentTable *t = unwrap_compat_table(tbl);
        if (t) [t bindToRenderEncoder:enc stages:stages];
        return;
    }
#if DM_HAVE_MTL4_SDK
    if (@available(iOS 26.0, macOS 26.0, *)) {
        [(id<MTL4RenderCommandEncoder>)enc setArgumentTable:(id<MTL4ArgumentTable>)tbl atStages:stages];
    }
#endif
}

void dm_c_set_table_real(id enc, id tbl) {
    if (!enc) return;
    if (dm_mtl3_mode()) {
        DmCompatArgumentTable *t = unwrap_compat_table(tbl);
        if (t) [t bindToComputeEncoder:enc];
        return;
    }
#if DM_HAVE_MTL4_SDK
    if (@available(iOS 26.0, macOS 26.0, *)) {
        [(id<MTL4ComputeCommandEncoder>)enc setArgumentTable:(id<MTL4ArgumentTable>)tbl];
    }
#endif
}

void dm_compat_ensure_args(id enc) {
    if (dm_mtl3_mode() && enc) [DmCompatArgumentTable ensureArgsForEncoder:enc];
}

void dm_compat_notify_end(id enc) {
    if (dm_mtl3_mode() && enc) [DmCompatArgumentTable notifyEncoderEnded:enc];
}

void dm_compat_r_draw_ind(id enc, MTLPrimitiveType p, uint64_t ind) {
    if (!enc || !ind) return;
    [DmCompatArgumentTable ensureArgsForEncoder:enc];
    void *ind_buf = NULL;
    uint64_t ind_off = 0;
    if ((mtl_gpu_to_buf(ind, 16, &ind_buf, &ind_off) || mtl_addr(ind, 16, &ind_buf, &ind_off)) && ind_buf) {
        id<MTLBuffer> mbuf = (__bridge id<MTLBuffer>)ind_buf;
        if (ind_off + 16 <= mbuf.length && (ind_off & 3) == 0) {
            [(id<MTLRenderCommandEncoder>)enc drawPrimitives:p indirectBuffer:mbuf indirectBufferOffset:ind_off];
        }
    }
}

void dm_compat_r_draw_idx(id enc, MTLPrimitiveType p, NSUInteger n, MTLIndexType t, uint64_t gpu, NSUInteger len, NSUInteger i, NSInteger bv, NSUInteger bi) {
    if (!enc || !n || !gpu || !len || !i) return;
    [DmCompatArgumentTable ensureArgsForEncoder:enc];
    void *buf = NULL;
    uint64_t off = 0;
    NSUInteger isz = (t == MTLIndexTypeUInt16 ? 2 : 4);
    NSUInteger min_len = n * isz;
    if ((mtl_gpu_to_buf(gpu, len, &buf, &off) || mtl_gpu_to_buf(gpu, min_len, &buf, &off) || mtl_addr(gpu, len, &buf, &off) || mtl_addr(gpu, min_len, &buf, &off)) && buf) {
        id<MTLBuffer> mbuf = (__bridge id<MTLBuffer>)buf;
        if ((off % isz) == 0 && off + min_len <= mbuf.length) {
            [(id<MTLRenderCommandEncoder>)enc drawIndexedPrimitives:p indexCount:n indexType:t indexBuffer:mbuf indexBufferOffset:off instanceCount:i baseVertex:bv baseInstance:bi];
        }
    }
}

void dm_compat_r_draw_idx_ind(id enc, MTLPrimitiveType p, MTLIndexType t, uint64_t gpu, NSUInteger len, uint64_t ind) {
    if (!enc || !gpu || !len || !ind) return;
    [DmCompatArgumentTable ensureArgsForEncoder:enc];
    void *ibuf = NULL, *ind_buf = NULL;
    uint64_t ioff = 0, ind_off = 0;
    NSUInteger isz = (t == MTLIndexTypeUInt16 ? 2 : 4);
    if ((mtl_gpu_to_buf(gpu, len, &ibuf, &ioff) || mtl_gpu_to_buf(gpu, 1, &ibuf, &ioff) || mtl_addr(gpu, len, &ibuf, &ioff) || mtl_addr(gpu, 1, &ibuf, &ioff)) && ibuf &&
        (mtl_gpu_to_buf(ind, 20, &ind_buf, &ind_off) || mtl_addr(ind, 20, &ind_buf, &ind_off)) && ind_buf) {
        id<MTLBuffer> mibuf = (__bridge id<MTLBuffer>)ibuf;
        id<MTLBuffer> mind_buf = (__bridge id<MTLBuffer>)ind_buf;
        if ((ioff % isz) == 0 && (ind_off & 3) == 0 && ind_off + 20 <= mind_buf.length) {
            [(id<MTLRenderCommandEncoder>)enc drawIndexedPrimitives:p indexType:t indexBuffer:mibuf indexBufferOffset:ioff indirectBuffer:mind_buf indirectBufferOffset:ind_off];
        }
    }
}

void dm_compat_r_mesh_ind(id enc, uint64_t ind, MTLSize to, MTLSize tm) {
    if (!enc || !ind) return;
    [DmCompatArgumentTable ensureArgsForEncoder:enc];
    void *ind_buf = NULL;
    uint64_t ind_off = 0;
    if ((mtl_gpu_to_buf(ind, 16, &ind_buf, &ind_off) || mtl_addr(ind, 16, &ind_buf, &ind_off)) && ind_buf) {
        id<MTLBuffer> mbuf = (__bridge id<MTLBuffer>)ind_buf;
        if (ind_off + 16 <= mbuf.length && (ind_off & 3) == 0) {
            [(id<MTLRenderCommandEncoder>)enc drawMeshThreadgroupsWithIndirectBuffer:mbuf indirectBufferOffset:ind_off threadsPerObjectThreadgroup:to threadsPerMeshThreadgroup:tm];
        }
    }
}

void dm_compat_c_dispatch_ind(id enc, uint64_t ind, MTLSize t) {
    if (!enc || !ind) return;
    [DmCompatArgumentTable ensureArgsForEncoder:enc];
    void *ind_buf = NULL;
    uint64_t ind_off = 0;
    if ((mtl_gpu_to_buf(ind, 12, &ind_buf, &ind_off) || mtl_addr(ind, 12, &ind_buf, &ind_off)) && ind_buf) {
        id<MTLBuffer> mbuf = (__bridge id<MTLBuffer>)ind_buf;
        if (ind_off + 12 <= mbuf.length && (ind_off & 3) == 0) {
            [(id<MTLComputeCommandEncoder>)enc dispatchThreadgroupsWithIndirectBuffer:mbuf indirectBufferOffset:ind_off threadsPerThreadgroup:t];
        }
    }
}
