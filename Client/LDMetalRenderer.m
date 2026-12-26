#import "LDMetalRenderer.h"
#import "LDLogger.h"
#import <os/lock.h>
#import <stdatomic.h>

static NSString *const kLDMetalShaderSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"\n"
"struct VSOut {\n"
"    float4 pos [[position]];\n"
"    float2 uv;\n"
"};\n"
"\n"
"struct PresentUniforms {\n"
"    float2 scale;\n"
"};\n"
"\n"
"vertex VSOut ld_fullscreen_vs(uint vid [[vertex_id]]) {\n"
"    const float2 pos[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };\n"
"    const float2 uv[3]  = { float2(0.0, 1.0),  float2(2.0, 1.0),  float2(0.0, -1.0) };\n"
"    VSOut o;\n"
"    o.pos = float4(pos[vid], 0.0, 1.0);\n"
"    o.uv = uv[vid];\n"
"    return o;\n"
"}\n"
"\n"
"vertex VSOut ld_present_vs(uint vid [[vertex_id]], constant PresentUniforms &u [[buffer(0)]]) {\n"
"    const float2 pos[4] = { float2(-1.0, -1.0), float2(1.0, -1.0), float2(-1.0, 1.0), float2(1.0, 1.0) };\n"
"    const float2 uv[4]  = { float2(0.0, 1.0),   float2(1.0, 1.0),  float2(0.0, 0.0),  float2(1.0, 0.0) };\n"
"    VSOut o;\n"
"    o.pos = float4(pos[vid] * u.scale, 0.0, 1.0);\n"
"    o.uv = uv[vid];\n"
"    return o;\n"
"}\n"
"\n"
"// ITU-R BT.709 Video-Range [16..235, 16..240] NV12 -> sRGB\n"
"fragment half4 ld_nv12_to_bgra_fs(VSOut in [[stage_in]],\n"
"                                   texture2d<float> texY [[texture(0)]],\n"
"                                   texture2d<float> texUV [[texture(1)]]) {\n"
"    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);\n"
"    float ySample = texY.sample(s, in.uv).r;\n"
"    float2 uvSample = texUV.sample(s, in.uv).rg;\n"
"    float y  = (ySample - 16.0 / 255.0) * (255.0 / 219.0);\n"
"    float cb = (uvSample.x - 128.0 / 255.0) * (255.0 / 224.0);\n"
"    float cr = (uvSample.y - 128.0 / 255.0) * (255.0 / 224.0);\n"
"    float r = clamp(y + 1.57480 * cr, 0.0, 1.0);\n"
"    float g = clamp(y - 0.187324 * cb - 0.468124 * cr, 0.0, 1.0);\n"
"    float b = clamp(y + 1.85560 * cb, 0.0, 1.0);\n"
"    return half4(half(r), half(g), half(b), half(1.0));\n"
"}\n"
"\n"
"fragment half4 ld_present_fs(VSOut in [[stage_in]], texture2d<half> canvasTex [[texture(0)]]) {\n"
"    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);\n"
"    return canvasTex.sample(s, in.uv);\n"
"}\n";

typedef struct {
    float scaleX;
    float scaleY;
} LDPresentUniforms;

@interface LDMetalRenderer () {
    os_unfair_lock _lock;
    CVImageBufferRef _pendingBuffer;
    CVImageBufferRef _lastNV12Buffer;
    BOOL _canvasNeedsNV12Sync;
    BOOL _renderScheduled;
    atomic_bool _hasRendered;
    atomic_bool _windowOccludedAtomic;
    atomic_uint_fast64_t _canvasW;
    atomic_uint_fast64_t _canvasH;
    CGSize _drawablePx;
    int _textureCacheFailStreak;
    BOOL _notifiedRenderFailure;
}
@property (nonatomic, strong, readwrite) CAMetalLayer *metalLayer;
@property (nonatomic, assign, readwrite) BOOL isAvailable;
@property (nonatomic, strong, nullable) id<MTLDevice> device;
@property (nonatomic, strong, nullable) id<MTLCommandQueue> commandQueue;
@property (nonatomic, strong, nullable) id<MTLRenderPipelineState> nv12Pipeline;
@property (nonatomic, strong, nullable) id<MTLRenderPipelineState> nv12DirectPipeline;
@property (nonatomic, strong, nullable) id<MTLRenderPipelineState> presentPipeline;
@property (nonatomic, strong, nullable) id<MTLTexture> canvasTexture;
@property (nonatomic, assign) CVMetalTextureCacheRef textureCache;
@property (nonatomic, strong) dispatch_queue_t renderQueue;
@end

@implementation LDMetalRenderer

- (BOOL)hasRenderedFrame {
    return atomic_load(&_hasRendered);
}

- (NSUInteger)canvasWidth {
    return (NSUInteger)atomic_load(&_canvasW);
}

- (NSUInteger)canvasHeight {
    return (NSUInteger)atomic_load(&_canvasH);
}

+ (nullable id<MTLDevice>)preferredMetalDevice {
    NSArray<id<MTLDevice>> *devices = MTLCopyAllDevices();
    id<MTLDevice> firstNonHeadless = nil;
    for (id<MTLDevice> dev in devices) {
        if (dev.isHeadless) continue;
        if (dev.isLowPower) {
            return dev;
        }
        if (!firstNonHeadless) {
            firstNonHeadless = dev;
        }
    }
    if (firstNonHeadless) return firstNonHeadless;
    return MTLCreateSystemDefaultDevice();
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _pendingBuffer = NULL;
        _renderScheduled = NO;
        _drawablePx = CGSizeMake(1280, 800);
        atomic_init(&_hasRendered, false);
        atomic_init(&_windowOccludedAtomic, false);
        atomic_init(&_canvasW, 0);
        atomic_init(&_canvasH, 0);

        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
        _renderQueue = dispatch_queue_create("com.landesk.client.metal", attr);

        _metalLayer = [CAMetalLayer layer];
        _metalLayer.opaque = YES;
        _metalLayer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        _metalLayer.framebufferOnly = YES;
        _metalLayer.presentsWithTransaction = NO;
        _metalLayer.allowsNextDrawableTimeout = YES;
        CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        if (srgb) {
            _metalLayer.colorspace = srgb;
            CGColorSpaceRelease(srgb);
        }

        id<MTLDevice> dev = [LDMetalRenderer preferredMetalDevice];
        if (dev && [self setupMetalWithDevice:dev]) {
            _device = dev;
            _metalLayer.device = dev;
            _isAvailable = YES;
            LDLogInfo(@"LDMetalRenderer initialized on GPU: %@", dev.name);
        } else {
            _isAvailable = NO;
            LDLogInfo(@"LDMetalRenderer unavailable; falling back to CALayer");
        }
    }
    return self;
}

- (void)dealloc {
    os_unfair_lock_lock(&_lock);
    if (_pendingBuffer) {
        CVPixelBufferRelease(_pendingBuffer);
        _pendingBuffer = NULL;
    }
    os_unfair_lock_unlock(&_lock);

    if (_lastNV12Buffer) {
        CVPixelBufferRelease(_lastNV12Buffer);
        _lastNV12Buffer = NULL;
    }

    if (_textureCache) {
        CFRelease(_textureCache);
        _textureCache = NULL;
    }
}

- (BOOL)setupMetalWithDevice:(id<MTLDevice>)dev {
    id<MTLCommandQueue> cq = [dev newCommandQueue];
    if (!cq) return NO;

    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:kLDMetalShaderSource options:nil error:&err];
    if (!lib) {
        LDLogError(@"Metal shader compile failed: %@", err.localizedDescription);
        return NO;
    }

    id<MTLFunction> fsVs = [lib newFunctionWithName:@"ld_fullscreen_vs"];
    id<MTLFunction> pVs = [lib newFunctionWithName:@"ld_present_vs"];
    id<MTLFunction> nvFs = [lib newFunctionWithName:@"ld_nv12_to_bgra_fs"];
    id<MTLFunction> pFs = [lib newFunctionWithName:@"ld_present_fs"];
    if (!fsVs || !pVs || !nvFs || !pFs) return NO;

    MTLRenderPipelineDescriptor *nvDesc = [[MTLRenderPipelineDescriptor alloc] init];
    nvDesc.vertexFunction = fsVs;
    nvDesc.fragmentFunction = nvFs;
    nvDesc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    id<MTLRenderPipelineState> nvPipe = [dev newRenderPipelineStateWithDescriptor:nvDesc error:&err];
    if (!nvPipe) {
        LDLogError(@"Metal NV12 pipeline failed: %@", err.localizedDescription);
        return NO;
    }

    MTLRenderPipelineDescriptor *nvDirectDesc = [[MTLRenderPipelineDescriptor alloc] init];
    nvDirectDesc.vertexFunction = pVs;
    nvDirectDesc.fragmentFunction = nvFs;
    nvDirectDesc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    id<MTLRenderPipelineState> nvDirectPipe = [dev newRenderPipelineStateWithDescriptor:nvDirectDesc error:&err];
    if (!nvDirectPipe) {
        LDLogError(@"Metal NV12 direct pipeline failed: %@", err.localizedDescription);
        return NO;
    }

    MTLRenderPipelineDescriptor *pDesc = [[MTLRenderPipelineDescriptor alloc] init];
    pDesc.vertexFunction = pVs;
    pDesc.fragmentFunction = pFs;
    pDesc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    id<MTLRenderPipelineState> pPipe = [dev newRenderPipelineStateWithDescriptor:pDesc error:&err];
    if (!pPipe) {
        LDLogError(@"Metal present pipeline failed: %@", err.localizedDescription);
        return NO;
    }

    CVMetalTextureCacheRef cache = NULL;
    CVReturn cr = CVMetalTextureCacheCreate(kCFAllocatorDefault, NULL, dev, NULL, &cache);
    if (cr != kCVReturnSuccess || !cache) {
        LDLogError(@"CVMetalTextureCacheCreate failed: %d", (int)cr);
        return NO;
    }

    self.commandQueue = cq;
    self.nv12Pipeline = nvPipe;
    self.nv12DirectPipeline = nvDirectPipe;
    self.presentPipeline = pPipe;
    self.textureCache = cache;
    return YES;
}

- (void)setFillScreen:(BOOL)fillScreen {
    _fillScreen = fillScreen;
    dispatch_async(self.renderQueue, ^{
        [self presentCanvasLocked];
    });
}

- (BOOL)windowOccluded {
    return atomic_load(&_windowOccludedAtomic);
}

- (void)setWindowOccluded:(BOOL)windowOccluded {
    BOOL wasOccluded = atomic_exchange(&_windowOccludedAtomic, windowOccluded);
    if (wasOccluded && !windowOccluded) {
        dispatch_async(self.renderQueue, ^{
            [self presentCanvasLocked];
        });
    }
}

- (void)updateDrawableSize:(CGSize)boundsSize scale:(CGFloat)scale {
    if (scale < 1.0) scale = 1.0;
    CGFloat pw = MAX(1.0, boundsSize.width * scale);
    CGFloat ph = MAX(1.0, boundsSize.height * scale);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.metalLayer.contentsScale = scale;
    self.metalLayer.drawableSize = CGSizeMake(pw, ph);
    [CATransaction commit];

    os_unfair_lock_lock(&_lock);
    _drawablePx = CGSizeMake(pw, ph);
    os_unfair_lock_unlock(&_lock);

    dispatch_async(self.renderQueue, ^{
        [self presentCanvasLocked];
    });
}

- (void)clearFrame {
    os_unfair_lock_lock(&_lock);
    if (_pendingBuffer) {
        CVPixelBufferRelease(_pendingBuffer);
        _pendingBuffer = NULL;
    }
    os_unfair_lock_unlock(&_lock);
    atomic_store(&_hasRendered, false);
    dispatch_async(self.renderQueue, ^{
        self.canvasTexture = nil;
        if (self->_lastNV12Buffer) {
            CVPixelBufferRelease(self->_lastNV12Buffer);
            self->_lastNV12Buffer = NULL;
        }
        self->_canvasNeedsNV12Sync = NO;
        self->_textureCacheFailStreak = 0;
        self->_notifiedRenderFailure = NO;
        atomic_store(&self->_canvasW, 0);
        atomic_store(&self->_canvasH, 0);
        if (self.textureCache) {
            CVMetalTextureCacheFlush(self.textureCache, 0);
        }
        if (!self.windowOccluded && self.commandQueue) {
            id<CAMetalDrawable> drawable = [self.metalLayer nextDrawable];
            if (drawable) {
                id<MTLCommandBuffer> cmd = [self.commandQueue commandBuffer];
                MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                rp.colorAttachments[0].texture = drawable.texture;
                rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                rp.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);
                rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rp];
                [enc endEncoding];
                [cmd presentDrawable:drawable];
                [cmd commit];
            }
        }
    });
}

- (void)renderPixelBuffer:(CVImageBufferRef)pixelBuffer {
    if (!self.isAvailable || !pixelBuffer) return;

    BOOL schedule = NO;
    os_unfair_lock_lock(&_lock);
    if (_pendingBuffer) {
        CVPixelBufferRelease(_pendingBuffer);
    }
    CVPixelBufferRetain(pixelBuffer);
    _pendingBuffer = pixelBuffer;
    if (!_renderScheduled) {
        _renderScheduled = YES;
        schedule = YES;
    }
    os_unfair_lock_unlock(&_lock);

    if (!schedule) return;

    __weak typeof(self) weakSelf = self;
    dispatch_async(self.renderQueue, ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;

        while (true) {
            CVImageBufferRef buf = NULL;
            os_unfair_lock_lock(&self->_lock);
            buf = self->_pendingBuffer;
            self->_pendingBuffer = NULL;
            if (!buf) {
                self->_renderScheduled = NO;
                os_unfair_lock_unlock(&self->_lock);
                break;
            }
            os_unfair_lock_unlock(&self->_lock);

            [self encodeAndPresentPixelBuffer:buf];
            CVPixelBufferRelease(buf);
        }
    });
}

- (BOOL)ensureCanvasTextureWidth:(size_t)w height:(size_t)h {
    if (w == 0 || h == 0) return NO;
    if (self.canvasTexture && self.canvasTexture.width == w && self.canvasTexture.height == h) {
        return YES;
    }
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                width:w
                                                                               height:h
                                                                            mipmapped:NO];
    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    td.storageMode = MTLStorageModePrivate;
    id<MTLTexture> tex = [self.device newTextureWithDescriptor:td];
    if (!tex) return NO;
    self.canvasTexture = tex;
    atomic_store(&_canvasW, (uint64_t)w);
    atomic_store(&_canvasH, (uint64_t)h);
    return YES;
}

- (BOOL)blitBGRAData:(const void *)bytes
         bytesPerRow:(NSUInteger)bpr
                   x:(NSUInteger)x
                   y:(NSUInteger)y
               width:(NSUInteger)w
              height:(NSUInteger)h {
    id<MTLTexture> tex = self.canvasTexture;
    if (!tex || !bytes || w == 0 || h == 0 || bpr < w * 4) return NO;
    if (x + w > tex.width || y + h > tex.height) return NO;

    NSUInteger bufLen = bpr * h;
    id<MTLBuffer> staging = [self.device newBufferWithBytes:bytes length:bufLen options:MTLResourceStorageModeShared];
    if (!staging) return NO;

    id<MTLCommandBuffer> cmd = [self.commandQueue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cmd blitCommandEncoder];
    [blit copyFromBuffer:staging
            sourceOffset:0
       sourceBytesPerRow:bpr
     sourceBytesPerImage:bufLen
              sourceSize:MTLSizeMake(w, h, 1)
               toTexture:tex
        destinationSlice:0
        destinationLevel:0
       destinationOrigin:MTLOriginMake(x, y, 0)];
    [blit endEncoding];
    [cmd commit];
    return YES;
}

- (BOOL)wrapNV12PixelBuffer:(CVImageBufferRef)pb
                    yTexOut:(CVMetalTextureRef *)yOut
                   uvTexOut:(CVMetalTextureRef *)uvOut {
    size_t w = CVPixelBufferGetWidth(pb);
    size_t h = CVPixelBufferGetHeight(pb);
    if (w == 0 || h == 0 || !self.textureCache) return NO;

    CVMetalTextureCacheFlush(self.textureCache, 0);
    CVMetalTextureRef yTexRef = NULL;
    CVMetalTextureRef uvTexRef = NULL;
    CVReturn yRes = CVMetalTextureCacheCreateTextureFromImage(
        kCFAllocatorDefault, self.textureCache, pb, NULL, MTLPixelFormatR8Unorm, w, h, 0, &yTexRef);
    CVReturn uvRes = CVMetalTextureCacheCreateTextureFromImage(
        kCFAllocatorDefault, self.textureCache, pb, NULL, MTLPixelFormatRG8Unorm, w / 2, h / 2, 1, &uvTexRef);

    if (yRes != kCVReturnSuccess || uvRes != kCVReturnSuccess || !yTexRef || !uvTexRef) {
        if (yTexRef) CFRelease(yTexRef);
        if (uvTexRef) CFRelease(uvTexRef);
        CVMetalTextureCacheFlush(self.textureCache, 0);
        _textureCacheFailStreak += 1;
        if (_textureCacheFailStreak >= 5 && !_notifiedRenderFailure) {
            _notifiedRenderFailure = YES;
            LDLogError(@"CVMetalTextureCache repeatedly failed (%d/%d); triggering CALayer fallback", (int)yRes, (int)uvRes);
            void (^cb)(void) = self.onRenderFailure;
            if (cb) {
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                    cb();
                });
            }
        }
        return NO;
    }
    _textureCacheFailStreak = 0;
    *yOut = yTexRef;
    *uvOut = uvTexRef;
    return YES;
}

- (void)materializeLastNV12ToCanvasLocked {
    if (!_canvasNeedsNV12Sync || !_lastNV12Buffer || !self.canvasTexture) return;
    CVMetalTextureRef yTexRef = NULL;
    CVMetalTextureRef uvTexRef = NULL;
    if (![self wrapNV12PixelBuffer:_lastNV12Buffer yTexOut:&yTexRef uvTexOut:&uvTexRef]) {
        return;
    }

    id<MTLTexture> yTex = CVMetalTextureGetTexture(yTexRef);
    id<MTLTexture> uvTex = CVMetalTextureGetTexture(uvTexRef);
    id<MTLCommandBuffer> cmd = [self.commandQueue commandBuffer];
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = self.canvasTexture;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;

    id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rp];
    [enc setRenderPipelineState:self.nv12Pipeline];
    [enc setFragmentTexture:yTex atIndex:0];
    [enc setFragmentTexture:uvTex atIndex:1];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc endEncoding];

    CVImageBufferRef pbRetained = _lastNV12Buffer;
    CVPixelBufferRetain(pbRetained);
    [cmd addCompletedHandler:^(id<MTLCommandBuffer> cb) {
        (void)cb;
        CFRelease(yTexRef);
        CFRelease(uvTexRef);
        CVPixelBufferRelease(pbRetained);
    }];
    [cmd commit];
    _canvasNeedsNV12Sync = NO;
}

- (void)encodeAndPresentPixelBuffer:(CVImageBufferRef)pb {
    size_t w = CVPixelBufferGetWidth(pb);
    size_t h = CVPixelBufferGetHeight(pb);
    if (![self ensureCanvasTextureWidth:w height:h]) return;

    OSType fmt = CVPixelBufferGetPixelFormatType(pb);
    if (fmt == kCVPixelFormatType_32BGRA) {
        if (_lastNV12Buffer) {
            CVPixelBufferRelease(_lastNV12Buffer);
            _lastNV12Buffer = NULL;
        }
        _canvasNeedsNV12Sync = NO;
        CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
        void *base = CVPixelBufferGetBaseAddress(pb);
        size_t bpr = CVPixelBufferGetBytesPerRow(pb);
        BOOL uploaded = NO;
        if (base) {
            uploaded = [self blitBGRAData:base bytesPerRow:bpr x:0 y:0 width:w height:h];
        }
        CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
        if (uploaded) {
            _textureCacheFailStreak = 0;
            atomic_store(&_hasRendered, true);
            [self presentCanvasLocked];
        }
        return;
    }

    if (_lastNV12Buffer != pb) {
        if (_lastNV12Buffer) {
            CVPixelBufferRelease(_lastNV12Buffer);
        }
        CVPixelBufferRetain(pb);
        _lastNV12Buffer = pb;
    }
    _canvasNeedsNV12Sync = YES;

    if (self.windowOccluded) {
        return;
    }

    CVMetalTextureRef yTexRef = NULL;
    CVMetalTextureRef uvTexRef = NULL;
    if (![self wrapNV12PixelBuffer:pb yTexOut:&yTexRef uvTexOut:&uvTexRef]) {
        return;
    }

    id<MTLTexture> yTex = CVMetalTextureGetTexture(yTexRef);
    id<MTLTexture> uvTex = CVMetalTextureGetTexture(uvTexRef);

    id<CAMetalDrawable> drawable = [self.metalLayer nextDrawable];
    if (drawable && self.nv12DirectPipeline) {
        os_unfair_lock_lock(&_lock);
        CGSize dPx = _drawablePx;
        os_unfair_lock_unlock(&_lock);

        float dw = MAX(1.0f, (float)(drawable.texture.width > 0 ? drawable.texture.width : dPx.width));
        float dh = MAX(1.0f, (float)(drawable.texture.height > 0 ? drawable.texture.height : dPx.height));
        LDPresentUniforms u = { 1.0f, 1.0f };
        if (!self.fillScreen && w > 0 && h > 0) {
            float viewAspect = dw / dh;
            float texAspect = (float)w / (float)h;
            if (viewAspect > texAspect) {
                u.scaleX = texAspect / viewAspect;
                u.scaleY = 1.0f;
            } else {
                u.scaleX = 1.0f;
                u.scaleY = viewAspect / texAspect;
            }
        }

        id<MTLCommandBuffer> cmd = [self.commandQueue commandBuffer];
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = drawable.texture;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;

        id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rp];
        [enc setRenderPipelineState:self.nv12DirectPipeline];
        [enc setVertexBytes:&u length:sizeof(u) atIndex:0];
        [enc setFragmentTexture:yTex atIndex:0];
        [enc setFragmentTexture:uvTex atIndex:1];
        [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        [enc endEncoding];

        CVPixelBufferRetain(pb);
        [cmd addCompletedHandler:^(id<MTLCommandBuffer> cb) {
            (void)cb;
            CFRelease(yTexRef);
            CFRelease(uvTexRef);
            CVPixelBufferRelease(pb);
        }];
        [cmd presentDrawable:drawable];
        [cmd commit];
        atomic_store(&_hasRendered, true);
        return;
    }

    // Offscreen / headless canvas fallback
    id<MTLCommandBuffer> cmd = [self.commandQueue commandBuffer];
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = self.canvasTexture;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;

    id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rp];
    [enc setRenderPipelineState:self.nv12Pipeline];
    [enc setFragmentTexture:yTex atIndex:0];
    [enc setFragmentTexture:uvTex atIndex:1];
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc endEncoding];

    CVPixelBufferRetain(pb);
    [cmd addCompletedHandler:^(id<MTLCommandBuffer> cb) {
        (void)cb;
        CFRelease(yTexRef);
        CFRelease(uvTexRef);
        CVPixelBufferRelease(pb);
    }];
    [cmd commit];
    _canvasNeedsNV12Sync = NO;
    atomic_store(&_hasRendered, true);
}

- (void)applyDirtyTileBGRA:(NSData *)bgraData x:(uint16_t)x y:(uint16_t)y width:(uint16_t)width height:(uint16_t)height {
    if (!self.isAvailable || width == 0 || height == 0 || bgraData.length < (size_t)width * height * 4) return;
    dispatch_async(self.renderQueue, ^{
        [self materializeLastNV12ToCanvasLocked];
        if ([self blitBGRAData:bgraData.bytes bytesPerRow:(NSUInteger)width * 4 x:x y:y width:width height:height]) {
            atomic_store(&self->_hasRendered, true);
            [self presentCanvasLocked];
        }
    });
}

- (void)presentCanvasLocked {
    if (!self.canvasTexture || self.windowOccluded) return;
    [self materializeLastNV12ToCanvasLocked];
    id<CAMetalDrawable> drawable = [self.metalLayer nextDrawable];
    if (!drawable) return;

    os_unfair_lock_lock(&_lock);
    CGSize dPx = _drawablePx;
    os_unfair_lock_unlock(&_lock);

    float dw = MAX(1.0f, (float)(drawable.texture.width > 0 ? drawable.texture.width : dPx.width));
    float dh = MAX(1.0f, (float)(drawable.texture.height > 0 ? drawable.texture.height : dPx.height));
    float tw = (float)self.canvasTexture.width;
    float th = (float)self.canvasTexture.height;

    LDPresentUniforms u = { 1.0f, 1.0f };
    if (!self.fillScreen && tw > 0 && th > 0) {
        float viewAspect = dw / dh;
        float texAspect = tw / th;
        if (viewAspect > texAspect) {
            u.scaleX = texAspect / viewAspect;
            u.scaleY = 1.0f;
        } else {
            u.scaleX = 1.0f;
            u.scaleY = viewAspect / texAspect;
        }
    }

    id<MTLCommandBuffer> cmd = [self.commandQueue commandBuffer];
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = drawable.texture;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;

    id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rp];
    [enc setRenderPipelineState:self.presentPipeline];
    [enc setVertexBytes:&u length:sizeof(u) atIndex:0];
    [enc setFragmentTexture:self.canvasTexture atIndex:0];
    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    [enc endEncoding];

    [cmd presentDrawable:drawable];
    [cmd commit];
}

@end
