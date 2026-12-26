#import "LDVideoView.h"
#import "LDMetalRenderer.h"
#import "LDLogger.h"
#import <CoreMedia/CoreMedia.h>
#import <VideoToolbox/VideoToolbox.h>
#import <CoreVideo/CoreVideo.h>
#import <IOSurface/IOSurface.h>
#import <QuartzCore/QuartzCore.h>
#import <stdatomic.h>

@interface LDDecodeCallbackBox : NSObject
@property (nonatomic, weak, nullable) LDVideoView *view;
@property (nonatomic, assign) uint32_t generation;
@end

@implementation LDDecodeCallbackBox
@end

@interface LDVideoView () {
    LDMousePayload _pendingMotion;
}
@property (nonatomic, strong) CALayer *videoLayer;
@property (nonatomic, strong, readwrite, nullable) LDMetalRenderer *metalRenderer;
@property (nonatomic, assign) BOOL useMetal;
@property (nonatomic, strong) NSTextField *dropOverlay;
@property (nonatomic, strong) NSTrackingArea *trackingArea;
@property (nonatomic, weak, nullable) NSWindow *observedWindow;
@property (nonatomic, strong) NSLock *sessionLifecycleLock;
@property (nonatomic, strong) NSMutableSet<NSNumber *> *releasedCmdKeyCodes;

@property (nonatomic, assign) CMVideoFormatDescriptionRef formatDesc;
@property (nonatomic, assign) VTDecompressionSessionRef decodeSession;
@property (nonatomic, assign) uint32_t decodeSessionGen;
@property (nonatomic, assign) void *decodeCallbackRefCon;
@property (nonatomic, assign) CVImageBufferRef pendingPixelBuffer;
@property (nonatomic, assign) BOOL presentScheduled;
@property (nonatomic, assign) int consecutiveDecodeErrors;
@property (nonatomic, assign) atomic_int frameCounter;
@property (nonatomic, assign) atomic_uint_fast64_t byteCounter;
@property (nonatomic, strong, nullable) NSTimer *statsTimer;
@property (nonatomic, assign) NSTimeInterval lastKeyframeRequestAt;
@property (nonatomic, assign) CFTimeInterval lastMotionSentAt;
@property (nonatomic, assign) BOOL hasPendingMotion;
@property (nonatomic, assign) BOOL motionFlushScheduled;
@property (nonatomic, assign) CGFloat magnifyAccum;
@property (nonatomic, assign) BOOL mouseInside;
@property (nonatomic, assign) BOOL cursorHiddenByView;
@property (nonatomic, assign, readwrite) BOOL usingHardwareDecode;
@property (nonatomic, copy, readwrite) NSString *activeCodecName;
@property (nonatomic, assign) uint64_t lastSentModifiers;

@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSCursor *> *cursorCache;
@property (nonatomic, strong) NSMutableArray<NSNumber *> *cursorCacheOrder;
@property (nonatomic, strong, nullable) NSCursor *activeRemoteCursor;
@property (nonatomic, assign) BOOL remoteCursorVisible;

- (void)presentDecodedImageBuffer:(CVImageBufferRef)imageBuffer generation:(uint32_t)gen;
- (void)handleAsyncDecodeError:(OSStatus)status generation:(uint32_t)gen;
@end

static void LDBlockBufferFreeData(void *refCon, void *doomedMemoryBlock, size_t sizeInBytes) {
    (void)doomedMemoryBlock;
    (void)sizeInBytes;
    if (refCon) {
        CFRelease(refCon);
    }
}

static void LDDecodeOutputCallback(
    void *decompressionOutputRefCon,
    void *sourceFrameRefCon,
    OSStatus status,
    VTDecodeInfoFlags infoFlags,
    CVImageBufferRef imageBuffer,
    CMTime presentationTimeStamp,
    CMTime presentationDuration
) {
    (void)infoFlags;
    (void)presentationTimeStamp;
    (void)presentationDuration;
    if (sourceFrameRefCon != NULL) {
        *(BOOL *)sourceFrameRefCon = YES;
    }
    LDDecodeCallbackBox *box = (__bridge LDDecodeCallbackBox *)decompressionOutputRefCon;
    LDVideoView *view = box ? box.view : nil;
    if (!view) return;
    if (status != noErr || !imageBuffer) {
        [view handleAsyncDecodeError:status generation:box.generation];
        return;
    }
    [view presentDecodedImageBuffer:imageBuffer generation:box.generation];
}

@implementation LDVideoView

- (BOOL)hasRenderedFrame {
    if (self.useMetal && self.metalRenderer) {
        return self.metalRenderer.hasRenderedFrame;
    }
    return self.videoLayer.contents != nil;
}

- (instancetype)initWithFrame:(NSRect)frameRect {
    self = [super initWithFrame:frameRect];
    if (self) {
        _remoteResolution = CGSizeMake(1920, 1080);
        _mouseControlEnabled = YES;
        _activeCodecName = @"H264";
        _remoteCursorVisible = YES;
        _cursorCache = [NSMutableDictionary dictionary];
        _cursorCacheOrder = [NSMutableArray array];
        _sessionLifecycleLock = [[NSLock alloc] init];
        _releasedCmdKeyCodes = [NSMutableSet set];

        self.focusRingType = NSFocusRingTypeNone;
        self.allowedTouchTypes = NSTouchTypeMaskIndirect;
        self.wantsLayer = YES;
        self.layer = [CALayer layer];
        self.layer.opaque = YES;
        self.layer.backgroundColor = NSColor.blackColor.CGColor;

        _videoLayer = [CALayer layer];
        _videoLayer.opaque = YES;
        _videoLayer.contentsGravity = kCAGravityResizeAspect;
        _videoLayer.backgroundColor = NSColor.blackColor.CGColor;
        _videoLayer.magnificationFilter = kCAFilterLinear;
        _videoLayer.minificationFilter = kCAFilterTrilinear;

        _metalRenderer = [[LDMetalRenderer alloc] init];
        _useMetal = _metalRenderer.isAvailable;
        if (_useMetal) {
            [self.layer addSublayer:_metalRenderer.metalLayer];
        } else {
            [self.layer addSublayer:_videoLayer];
        }

        __weak typeof(self) weakRenderSelf = self;
        _metalRenderer.onRenderFailure = ^{
            [weakRenderSelf triggerMetalFallback];
        };

        _dropOverlay = [NSTextField labelWithString:@"松开鼠标，直接把文件传到远程 Mac（下载/LanDesk Transfers）"];
        _dropOverlay.font = [NSFont systemFontOfSize:16 weight:NSFontWeightSemibold];
        _dropOverlay.textColor = NSColor.whiteColor;
        _dropOverlay.alignment = NSTextAlignmentCenter;
        _dropOverlay.wantsLayer = YES;
        _dropOverlay.layer.backgroundColor = [NSColor colorWithCalibratedRed:0.08 green:0.30 blue:0.75 alpha:0.82].CGColor;
        _dropOverlay.layer.cornerRadius = 14;
        _dropOverlay.hidden = YES;
        [self addSubview:_dropOverlay];

        [self registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
        [self resumeStatsTimer];
    }
    return self;
}

- (void)pauseStatsTimer {
    if (self.statsTimer) {
        [self.statsTimer invalidate];
        self.statsTimer = nil;
    }
    atomic_store(&_frameCounter, 0);
    atomic_store(&_byteCounter, 0);
}

- (void)resumeStatsTimer {
    if (self.statsTimer) return;
    __weak typeof(self) weakSelf = self;
    NSTimer *timer = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *t) {
        (void)t;
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        int fps = atomic_exchange(&self->_frameCounter, 0);
        uint64_t bytes = atomic_exchange(&self->_byteCounter, 0);
        double mbps = (double)bytes * 8.0 / 1000000.0;
        if (self.onStatsUpdated) {
            self.onStatsUpdated(fps, mbps);
        }
    }];
    timer.tolerance = 0.2;
    self.statsTimer = timer;
}

- (void)teardownDecoder {
    [self.sessionLifecycleLock lock];
    VTDecompressionSessionRef oldSess = NULL;
    void *oldRefCon = NULL;
    @synchronized(self) {
        oldSess = self.decodeSession;
        self.decodeSession = NULL;
        oldRefCon = self.decodeCallbackRefCon;
        self.decodeCallbackRefCon = NULL;
        self.decodeSessionGen += 1;
        self.consecutiveDecodeErrors = 0;
    }
    [self disposeDecodeSession:oldSess callbackRefCon:oldRefCon];
    [self.sessionLifecycleLock unlock];
}

- (void)dealloc {
    [self forceUnhideCursor];
    [_statsTimer invalidate];
    _statsTimer = nil;
    if (_observedWindow) {
        [NSNotificationCenter.defaultCenter removeObserver:self name:NSWindowDidChangeOcclusionStateNotification object:_observedWindow];
        [NSNotificationCenter.defaultCenter removeObserver:self name:NSWindowDidMiniaturizeNotification object:_observedWindow];
        [NSNotificationCenter.defaultCenter removeObserver:self name:NSWindowDidDeminiaturizeNotification object:_observedWindow];
        _observedWindow = nil;
    }
    VTDecompressionSessionRef oldSess = _decodeSession;
    _decodeSession = NULL;
    void *oldRefCon = _decodeCallbackRefCon;
    _decodeCallbackRefCon = NULL;
    [self disposeDecodeSession:oldSess callbackRefCon:oldRefCon];
    @synchronized(self) {
        if (_pendingPixelBuffer) {
            CVPixelBufferRelease(_pendingPixelBuffer);
            _pendingPixelBuffer = NULL;
        }
        _presentScheduled = NO;
        if (_formatDesc) {
            CFRelease(_formatDesc);
            _formatDesc = NULL;
        }
    }
}

- (void)viewWillMoveToWindow:(NSWindow *)newWindow {
    [super viewWillMoveToWindow:newWindow];
    if (!newWindow) {
        self.mouseInside = NO;
        [self forceUnhideCursor];
    }
}

- (void)setFillScreen:(BOOL)fillScreen {
    _fillScreen = fillScreen;
    if (self.useMetal && self.metalRenderer) {
        self.metalRenderer.fillScreen = fillScreen;
    } else {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        self.videoLayer.contentsGravity = fillScreen ? kCAGravityResize : kCAGravityResizeAspect;
        [CATransaction commit];
    }
}

- (void)setHideLocalCursor:(BOOL)hideLocalCursor {
    _hideLocalCursor = hideLocalCursor;
    [self syncCursorVisibility];
}

- (void)setCursorPlaneActive:(BOOL)cursorPlaneActive {
    _cursorPlaneActive = cursorPlaneActive;
    [self syncCursorVisibility];
    if (self.window) {
        [self.window invalidateCursorRectsForView:self];
    }
}

- (void)forceUnhideCursor {
    if (self.cursorHiddenByView) {
        [NSCursor unhide];
        self.cursorHiddenByView = NO;
    }
}

- (void)syncCursorVisibility {
    BOOL shouldHide = NO;
    if (self.cursorPlaneActive) {
        shouldHide = !self.remoteCursorVisible && self.mouseInside && (self.window != nil) && self.window.isKeyWindow;
    } else {
        shouldHide = self.hideLocalCursor && self.mouseInside && (self.window != nil) && self.window.isKeyWindow;
    }
    if (shouldHide && !self.cursorHiddenByView) {
        [NSCursor hide];
        self.cursorHiddenByView = YES;
    } else if (!shouldHide && self.cursorHiddenByView) {
        [NSCursor unhide];
        self.cursorHiddenByView = NO;
    }
}

- (void)mouseEntered:(NSEvent *)event {
    self.mouseInside = YES;
    [self syncCursorVisibility];
    if (self.cursorPlaneActive && self.activeRemoteCursor && self.window.isKeyWindow) {
        [self.activeRemoteCursor set];
    }
}

- (void)mouseExited:(NSEvent *)event {
    self.mouseInside = NO;
    [self forceUnhideCursor];
    [NSCursor.arrowCursor set];
}

- (void)resetCursorRects {
    if (self.cursorPlaneActive && self.activeRemoteCursor) {
        [self addCursorRect:self.bounds cursor:self.activeRemoteCursor];
    } else {
        [super resetCursorRects];
    }
}

- (void)cursorUpdate:(NSEvent *)event {
    if (self.cursorPlaneActive && self.activeRemoteCursor && self.mouseInside) {
        [self.activeRemoteCursor set];
    } else {
        [super cursorUpdate:event];
    }
}

- (void)applyCursorId:(uint32_t)cursorId
                width:(uint16_t)width
               height:(uint16_t)height
                 hotX:(uint16_t)hotX
                 hotY:(uint16_t)hotY
              visible:(BOOL)visible
                scale:(float)scale
             rgbaData:(nullable NSData *)rgbaData {
    self.remoteCursorVisible = visible;
    [self syncCursorVisibility];
    if (cursorId == 0) return;

    NSNumber *key = @(cursorId);
    NSCursor *cur = self.cursorCache[key];
    if (cur) {
        [self.cursorCacheOrder removeObject:key];
        [self.cursorCacheOrder addObject:key];
    } else if (rgbaData.length >= (NSUInteger)width * height * 4 && width > 0 && height > 0) {
        float useScale = (scale >= 0.5f && scale <= 4.0f) ? scale : 1.0f;
        NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL
                                                                        pixelsWide:width
                                                                        pixelsHigh:height
                                                                     bitsPerSample:8
                                                                   samplesPerPixel:4
                                                                          hasAlpha:YES
                                                                          isPlanar:NO
                                                                    colorSpaceName:NSCalibratedRGBColorSpace
                                                                      bitmapFormat:0
                                                                       bytesPerRow:width * 4
                                                                      bitsPerPixel:32];
        if (rep && rep.bitmapData) {
            memcpy(rep.bitmapData, rgbaData.bytes, (size_t)width * (size_t)height * 4);
            NSImage *img = [[NSImage alloc] initWithSize:NSMakeSize((CGFloat)width / useScale, (CGFloat)height / useScale)];
            [img addRepresentation:rep];
            NSPoint hs = NSMakePoint((CGFloat)hotX / useScale, (CGFloat)hotY / useScale);
            cur = [[NSCursor alloc] initWithImage:img hotSpot:hs];
            if (cur) {
                self.cursorCache[key] = cur;
                [self.cursorCacheOrder removeObject:key];
                [self.cursorCacheOrder addObject:key];
                while (self.cursorCacheOrder.count > 64) {
                    NSNumber *oldest = self.cursorCacheOrder.firstObject;
                    [self.cursorCacheOrder removeObjectAtIndex:0];
                    [self.cursorCache removeObjectForKey:oldest];
                }
            }
        }
    }

    if (cur) {
        self.activeRemoteCursor = cur;
        if (self.cursorPlaneActive && self.window) {
            [self.window invalidateCursorRectsForView:self];
            if (self.mouseInside && self.window.isKeyWindow && visible) {
                [cur set];
            }
        }
    }
}

- (BOOL)acceptsFirstResponder {
    return YES;
}

- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    return YES;
}

- (void)resetModifierState {
    self.lastSentModifiers = 0;
    [self.releasedCmdKeyCodes removeAllObjects];
}

- (void)syncModifiersFromGrabber:(uint64_t)mods {
    self.lastSentModifiers = mods;
}

- (void)clearDisplay {
    @synchronized(self) {
        if (self.pendingPixelBuffer) {
            CVPixelBufferRelease(self.pendingPixelBuffer);
            self.pendingPixelBuffer = NULL;
        }
        self.presentScheduled = NO;
    }
    [self.metalRenderer clearFrame];
    dispatch_async(dispatch_get_main_queue(), ^{
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        self.videoLayer.contents = nil;
        [CATransaction commit];
    });
}

- (BOOL)resignFirstResponder {
    if (self.lastSentModifiers != 0 && self.onKeyPayload) {
        self.lastSentModifiers = 0;
        LDKeyPayload k = { .subtype = LDKeyFlagsChanged, .isRepeat = 0, .keyCode = 0, .modifiers = 0 };
        self.onKeyPayload(k);
    }
    return [super resignFirstResponder];
}

- (void)updateOcclusionState {
    NSWindow *w = self.window;
    BOOL occluded = (w != nil) && (((w.occlusionState & NSWindowOcclusionStateVisible) == 0) || w.isMiniaturized);
    self.metalRenderer.windowOccluded = occluded;
}

- (void)handleWindowOcclusionChanged:(NSNotification *)note {
    (void)note;
    [self updateOcclusionState];
}

- (void)viewDidMoveToWindow {
    [super viewDidMoveToWindow];
    if (self.observedWindow && self.observedWindow != self.window) {
        [NSNotificationCenter.defaultCenter removeObserver:self name:NSWindowDidChangeOcclusionStateNotification object:self.observedWindow];
        [NSNotificationCenter.defaultCenter removeObserver:self name:NSWindowDidMiniaturizeNotification object:self.observedWindow];
        [NSNotificationCenter.defaultCenter removeObserver:self name:NSWindowDidDeminiaturizeNotification object:self.observedWindow];
        self.observedWindow = nil;
    }
    if (self.window && self.observedWindow != self.window) {
        self.observedWindow = self.window;
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(handleWindowOcclusionChanged:) name:NSWindowDidChangeOcclusionStateNotification object:self.window];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(handleWindowOcclusionChanged:) name:NSWindowDidMiniaturizeNotification object:self.window];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(handleWindowOcclusionChanged:) name:NSWindowDidDeminiaturizeNotification object:self.window];
    }
    [self updateOcclusionState];
    [self updateLayerScale];
}

- (void)viewDidChangeBackingProperties {
    [super viewDidChangeBackingProperties];
    [self updateLayerScale];
}

- (void)updateLayerScale {
    CGFloat scale = self.window ? self.window.backingScaleFactor : (NSScreen.mainScreen ? NSScreen.mainScreen.backingScaleFactor : 2.0);
    if (scale < 1.0) scale = 1.0;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.layer.contentsScale = scale;
    self.videoLayer.contentsScale = scale;
    [CATransaction commit];
    if (self.useMetal && self.metalRenderer) {
        [self.metalRenderer updateDrawableSize:self.bounds.size scale:scale];
    }
}

- (void)layout {
    [super layout];
    CGFloat scale = self.window ? self.window.backingScaleFactor : (NSScreen.mainScreen ? NSScreen.mainScreen.backingScaleFactor : 2.0);
    if (scale < 1.0) scale = 1.0;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.videoLayer.frame = self.bounds;
    if (self.useMetal && self.metalRenderer) {
        self.metalRenderer.metalLayer.frame = self.bounds;
    }
    [CATransaction commit];
    if (self.useMetal && self.metalRenderer) {
        [self.metalRenderer updateDrawableSize:self.bounds.size scale:scale];
    }

    NSRect b = self.bounds;
    CGFloat w = MIN(520, b.size.width - 60);
    self.dropOverlay.frame = NSMakeRect((b.size.width - w) * 0.5, (b.size.height - 48) * 0.5, w, 48);
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (self.trackingArea) {
        [self removeTrackingArea:self.trackingArea];
    }
    NSTrackingAreaOptions opts = NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited | NSTrackingCursorUpdate | NSTrackingActiveAlways | NSTrackingInVisibleRect;
    self.trackingArea = [[NSTrackingArea alloc] initWithRect:self.bounds options:opts owner:self userInfo:nil];
    [self addTrackingArea:self.trackingArea];
}

#pragma mark - Zero-Copy VTDecompressionSession -> NV12 Metal / IOSurface Renderer

- (void)disposeDecodeSession:(nullable VTDecompressionSessionRef)sess callbackRefCon:(nullable void *)refCon {
    if (sess) {
        VTDecompressionSessionWaitForAsynchronousFrames(sess);
        VTDecompressionSessionInvalidate(sess);
        CFRelease(sess);
    }
    if (refCon) {
        CFRelease(refCon);
    }
}

- (void)fallbackToCALayerLocked {
    if (!self.useMetal) return;
    self.useMetal = NO;
    dispatch_async(dispatch_get_main_queue(), ^{
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        [self.metalRenderer.metalLayer removeFromSuperlayer];
        if (!self.videoLayer.superlayer) {
            self.videoLayer.frame = self.bounds;
            self.videoLayer.contentsGravity = self.fillScreen ? kCAGravityResize : kCAGravityResizeAspect;
            [self.layer insertSublayer:self.videoLayer atIndex:0];
        }
        [CATransaction commit];
        if (self.onMetalFallback) {
            self.onMetalFallback();
        }
    });
}

- (void)triggerMetalFallback {
    [self.sessionLifecycleLock lock];
    BOOL didSwitch = NO;
    CMVideoFormatDescriptionRef fmt = NULL;
    @synchronized(self) {
        if (self.useMetal) {
            [self fallbackToCALayerLocked];
            didSwitch = YES;
            if (self.formatDesc) {
                fmt = (CMVideoFormatDescriptionRef)CFRetain(self.formatDesc);
            }
        }
    }
    if (didSwitch && fmt) {
        [self replaceDecodeSessionUnlockedWithFormat:fmt];
        CFRelease(fmt);
    }
    [self.sessionLifecycleLock unlock];
    if (didSwitch) {
        [self requestKeyframeThrottled];
    }
}

// Caller MUST hold self.sessionLifecycleLock and MUST NOT hold @synchronized(self)
- (BOOL)replaceDecodeSessionUnlockedWithFormat:(CMVideoFormatDescriptionRef)desc {
    if (!desc) return NO;

    VTDecompressionSessionRef oldSess = NULL;
    void *oldRefCon = NULL;
    uint32_t newGen = 0;
    BOOL wantMetal = NO;
    @synchronized(self) {
        oldSess = self.decodeSession;
        self.decodeSession = NULL;
        oldRefCon = self.decodeCallbackRefCon;
        self.decodeCallbackRefCon = NULL;
        self.decodeSessionGen += 1;
        newGen = self.decodeSessionGen;
        wantMetal = self.useMetal;
    }
    [self disposeDecodeSession:oldSess callbackRefCon:oldRefCon];

    NSDictionary *decoderSpec = @{
        (__bridge NSString *)kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: @YES
    };
    OSType outPixFmt = wantMetal
        ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        : kCVPixelFormatType_32BGRA;
    NSMutableDictionary *destAttrs = [@{
        (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(outPixFmt),
        (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{}
    } mutableCopy];
    if (wantMetal) {
        destAttrs[(__bridge NSString *)kCVPixelBufferMetalCompatibilityKey] = @YES;
    }

    LDDecodeCallbackBox *box = [[LDDecodeCallbackBox alloc] init];
    box.view = self;
    box.generation = newGen;
    void *newRefCon = (void *)CFBridgingRetain(box);

    VTDecompressionOutputCallbackRecord cb = {
        .decompressionOutputCallback = LDDecodeOutputCallback,
        .decompressionOutputRefCon = newRefCon
    };
    VTDecompressionSessionRef sess = NULL;
    OSStatus cst = VTDecompressionSessionCreate(
        kCFAllocatorDefault,
        desc,
        (__bridge CFDictionaryRef)decoderSpec,
        (__bridge CFDictionaryRef)destAttrs,
        &cb,
        &sess
    );
    if ((cst != noErr || !sess) && wantMetal) {
        LDLogError(@"VTDecompressionSessionCreate with Metal/NV12 failed (%d); falling back to 32BGRA + CALayer", (int)cst);
        @synchronized(self) {
            [self fallbackToCALayerLocked];
        }
        NSDictionary *bgraAttrs = @{
            (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
            (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{}
        };
        sess = NULL;
        cst = VTDecompressionSessionCreate(
            kCFAllocatorDefault,
            desc,
            (__bridge CFDictionaryRef)decoderSpec,
            (__bridge CFDictionaryRef)bgraAttrs,
            &cb,
            &sess
        );
    }
    if (cst == noErr && sess) {
        VTSessionSetProperty(sess, kVTDecompressionPropertyKey_RealTime, kCFBooleanTrue);
        CFBooleanRef hwProp = NULL;
        BOOL hw = NO;
        if (VTSessionCopyProperty(sess, kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder, kCFAllocatorDefault, &hwProp) == noErr && hwProp) {
            hw = (hwProp == kCFBooleanTrue);
            CFRelease(hwProp);
        }
        CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(desc);
        FourCharCode subType = CMFormatDescriptionGetMediaSubType(desc);
        NSString *cName = (subType == kCMVideoCodecType_HEVC) ? @"HEVC" : @"H264";
        BOOL nowMetal = NO;
        @synchronized(self) {
            self.usingHardwareDecode = hw;
            self.decodeSession = sess;
            self.decodeCallbackRefCon = newRefCon;
            self.consecutiveDecodeErrors = 0;
            self.activeCodecName = cName;
            nowMetal = self.useMetal;
        }
        LDLogInfo(@"Created VTDecompressionSession codec=%@ dims=%dx%d hw=%d metal=%d",
                  cName, dims.width, dims.height, hw, nowMetal);
        if (self.onDecodeModeChanged) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (self.onDecodeModeChanged) {
                    self.onDecodeModeChanged(hw);
                }
            });
        }
        return YES;
    }
    CFRelease(newRefCon);
    LDLogError(@"VTDecompressionSessionCreate failed: %d", (int)cst);
    return NO;
}

- (void)applyVideoConfig:(NSData *)configData {
    const uint8_t *bytes = (const uint8_t *)configData.bytes;
    NSUInteger len = configData.length;
    if (len < 6) return;

    CMVideoFormatDescriptionRef newDesc = NULL;
    OSStatus st = -1;

    if (bytes[0] == 0x02 && len >= 9) {
        // Tagged HEVC: [0x02][2B vpsLen][vps][2B spsLen][sps][2B ppsLen][pps]
        NSUInteger off = 1;
        if (off + 2 > len) return;
        uint16_t vpsLen = ld_get_u16(bytes + off); off += 2;
        if (off + vpsLen + 2 > len) return;
        const uint8_t *vpsPtr = bytes + off; off += vpsLen;

        uint16_t spsLen = ld_get_u16(bytes + off); off += 2;
        if (off + spsLen + 2 > len) return;
        const uint8_t *spsPtr = bytes + off; off += spsLen;

        uint16_t ppsLen = ld_get_u16(bytes + off); off += 2;
        if (off + ppsLen > len) return;
        const uint8_t *ppsPtr = bytes + off;

        const uint8_t *paramSets[3] = { vpsPtr, spsPtr, ppsPtr };
        size_t paramSizes[3] = { vpsLen, spsLen, ppsLen };
        st = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
            kCFAllocatorDefault, 3, paramSets, paramSizes, 4, NULL, &newDesc);
    } else {
        // Legacy H.264: [2B spsLen][sps][2B ppsLen][pps]
        uint16_t spsLen = ld_get_u16(bytes);
        if (2 + spsLen + 2 > len) return;
        const uint8_t *spsPtr = bytes + 2;

        uint16_t ppsLen = ld_get_u16(bytes + 2 + spsLen);
        if (4 + spsLen + ppsLen > len) return;
        const uint8_t *ppsPtr = bytes + 4 + spsLen;

        const uint8_t *paramSets[2] = { spsPtr, ppsPtr };
        size_t paramSizes[2] = { spsLen, ppsLen };
        st = CMVideoFormatDescriptionCreateFromH264ParameterSets(
            kCFAllocatorDefault, 2, paramSets, paramSizes, 4, &newDesc);
    }

    if (st != noErr || !newDesc) return;

    CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(newDesc);

    [self.sessionLifecycleLock lock];
    BOOL canAccept = NO;
    @synchronized(self) {
        if (self.decodeSession && VTDecompressionSessionCanAcceptFormatDescription(self.decodeSession, newDesc)) {
            if (self.formatDesc) CFRelease(self.formatDesc);
            self.formatDesc = newDesc;
            self.consecutiveDecodeErrors = 0;
            canAccept = YES;
        } else {
            if (self.formatDesc) {
                CFRelease(self.formatDesc);
            }
            self.formatDesc = (CMVideoFormatDescriptionRef)CFRetain(newDesc);
        }
    }
    if (!canAccept) {
        [self replaceDecodeSessionUnlockedWithFormat:newDesc];
        CFRelease(newDesc);
    }
    [self.sessionLifecycleLock unlock];

    if (dims.width > 0 && dims.height > 0) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self.remoteResolution = CGSizeMake(dims.width, dims.height);
        });
    }
}

- (void)invalidateDecoderForRecovery {
    LDLogInfo(@"Invalidating and recreating VTDecompressionSession for recovery");
    [self.sessionLifecycleLock lock];
    VTDecompressionSessionRef oldSess = NULL;
    void *oldRefCon = NULL;
    CMVideoFormatDescriptionRef fmt = NULL;
    @synchronized(self) {
        oldSess = self.decodeSession;
        self.decodeSession = NULL;
        oldRefCon = self.decodeCallbackRefCon;
        self.decodeCallbackRefCon = NULL;
        self.decodeSessionGen += 1;
        self.consecutiveDecodeErrors = 0;
        if (self.formatDesc) {
            fmt = (CMVideoFormatDescriptionRef)CFRetain(self.formatDesc);
        }
    }
    [self disposeDecodeSession:oldSess callbackRefCon:oldRefCon];
    if (fmt) {
        [self replaceDecodeSessionUnlockedWithFormat:fmt];
        CFRelease(fmt);
    }
    [self.sessionLifecycleLock unlock];
    [self requestKeyframeThrottled];
}

- (void)enqueueVideoFrame:(NSData *)frameData isKeyframe:(BOOL)isKeyframe tsMs:(uint32_t)tsMs {
    CMVideoFormatDescriptionRef fmt = NULL;
    VTDecompressionSessionRef sess = NULL;
    uint32_t sessGen = 0;
    BOOL asyncDecode = NO;
    @synchronized(self) {
        if (self.formatDesc) fmt = (CMVideoFormatDescriptionRef)CFRetain(self.formatDesc);
        if (self.decodeSession) sess = (VTDecompressionSessionRef)CFRetain(self.decodeSession);
        sessGen = self.decodeSessionGen;
        asyncDecode = self.useMetal;
    }

    if (!fmt || !sess || !frameData.length) {
        if (fmt) CFRelease(fmt);
        if (sess) CFRelease(sess);
        [self requestKeyframeThrottled];
        return;
    }

    CFTypeRef retained = CFBridgingRetain(frameData);
    CMBlockBufferCustomBlockSource blockSrc = {
        .version = kCMBlockBufferCustomBlockSourceVersion,
        .AllocateBlock = NULL,
        .FreeBlock = LDBlockBufferFreeData,
        .refCon = (void *)retained
    };

    CMBlockBufferRef blockBuf = NULL;
    OSStatus st = CMBlockBufferCreateWithMemoryBlock(
        kCFAllocatorDefault,
        (void *)frameData.bytes,
        frameData.length,
        kCFAllocatorNull,
        &blockSrc,
        0,
        frameData.length,
        0,
        &blockBuf
    );
    if (st != kCMBlockBufferNoErr || !blockBuf) {
        CFRelease(retained);
        CFRelease(fmt);
        CFRelease(sess);
        return;
    }

    CMSampleBufferRef sampleBuf = NULL;
    CMSampleTimingInfo timing = {
        .duration = kCMTimeInvalid,
        .presentationTimeStamp = CMTimeMake((int64_t)tsMs, 1000),
        .decodeTimeStamp = kCMTimeInvalid
    };
    size_t sampleSize = frameData.length;
    st = CMSampleBufferCreateReady(
        kCFAllocatorDefault,
        blockBuf,
        fmt,
        1,
        1,
        &timing,
        1,
        &sampleSize,
        &sampleBuf
    );
    CFRelease(blockBuf);
    CFRelease(fmt);

    if (st != noErr || !sampleBuf) {
        CFRelease(sess);
        return;
    }

    VTDecodeFrameFlags decFlags = asyncDecode ? kVTDecodeFrame_EnableAsynchronousDecompression : 0;
    BOOL syncCallbackRan = NO;
    void *sourceRefCon = asyncDecode ? NULL : (void *)&syncCallbackRan;
    OSStatus decStatus = VTDecompressionSessionDecodeFrame(sess, sampleBuf, decFlags, sourceRefCon, NULL);
    CFRelease(sampleBuf);
    CFRelease(sess);

    if (decStatus != noErr) {
        if (syncCallbackRan) {
            return;
        }
        int streak = 0;
        BOOL sameSession = NO;
        @synchronized(self) {
            if (self.decodeSessionGen == sessGen) {
                sameSession = YES;
                self.consecutiveDecodeErrors += 1;
                streak = self.consecutiveDecodeErrors;
            }
        }
        if (!sameSession) {
            return;
        }
        LDLogError(@"VTDecompressionSessionDecodeFrame error=%d streak=%d key=%d len=%lu",
                   (int)decStatus, streak, isKeyframe, (unsigned long)frameData.length);
        if (decStatus == kVTInvalidSessionErr || decStatus == kVTVideoDecoderMalfunctionErr || streak >= 3) {
            [self invalidateDecoderForRecovery];
        } else {
            [self requestKeyframeThrottled];
        }
        return;
    }

    atomic_fetch_add(&self->_byteCounter, (uint64_t)frameData.length);
}

- (void)handleAsyncDecodeError:(OSStatus)status generation:(uint32_t)gen {
    int streak = 0;
    BOOL sameSession = NO;
    @synchronized(self) {
        if (self.decodeSessionGen == gen) {
            sameSession = YES;
            self.consecutiveDecodeErrors += 1;
            streak = self.consecutiveDecodeErrors;
        }
    }
    if (!sameSession) {
        return;
    }
    LDLogError(@"VTDecompression async output error=%d streak=%d", (int)status, streak);
    if (status == kVTInvalidSessionErr || status == kVTVideoDecoderMalfunctionErr || streak >= 3) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            [weakSelf invalidateDecoderForRecovery];
        });
    } else {
        [self requestKeyframeThrottled];
    }
}

- (void)presentDecodedImageBuffer:(CVImageBufferRef)imageBuffer generation:(uint32_t)gen {
    @synchronized(self) {
        if (self.decodeSessionGen != gen) {
            return;
        }
        self.consecutiveDecodeErrors = 0;
    }
    atomic_fetch_add(&self->_frameCounter, 1);

    if (self.useMetal && self.metalRenderer) {
        [self.metalRenderer renderPixelBuffer:imageBuffer];
        return;
    }

    BOOL scheduleMain = NO;
    @synchronized(self) {
        if (self.pendingPixelBuffer) {
            CVPixelBufferRelease(self.pendingPixelBuffer);
        }
        CVPixelBufferRetain(imageBuffer);
        self.pendingPixelBuffer = imageBuffer;
        if (!self.presentScheduled) {
            self.presentScheduled = YES;
            scheduleMain = YES;
        }
    }
    if (!scheduleMain) return;

    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        CVImageBufferRef bufToShow = NULL;
        @synchronized(self) {
            bufToShow = self.pendingPixelBuffer;
            self.pendingPixelBuffer = NULL;
            self.presentScheduled = NO;
        }
        if (bufToShow) {
            IOSurfaceRef surf = CVPixelBufferGetIOSurface(bufToShow);
            if (surf) {
                [CATransaction begin];
                [CATransaction setDisableActions:YES];
                self.videoLayer.contents = (__bridge id)surf;
                [CATransaction commit];
            } else {
                CGImageRef cgImg = NULL;
                if (VTCreateCGImageFromCVPixelBuffer(bufToShow, NULL, &cgImg) == noErr && cgImg) {
                    [CATransaction begin];
                    [CATransaction setDisableActions:YES];
                    self.videoLayer.contents = (__bridge id)cgImg;
                    [CATransaction commit];
                    CGImageRelease(cgImg);
                }
            }
            CVPixelBufferRelease(bufToShow);
        }
    });
}

- (void)applyDirtyTileBGRA:(NSData *)bgraData x:(uint16_t)x y:(uint16_t)y width:(uint16_t)width height:(uint16_t)height {
    if (self.useMetal && self.metalRenderer) {
        [self.metalRenderer applyDirtyTileBGRA:bgraData x:x y:y width:width height:height];
    }
}

- (void)flushDecoder {
    [self requestKeyframeThrottled];
}

- (void)requestKeyframeThrottled {
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    if (now - self.lastKeyframeRequestAt > 0.15 && self.onNeedKeyframe) {
        self.lastKeyframeRequestAt = now;
        self.onNeedKeyframe();
    }
}

#pragma mark - Coordinate Mapping (Aspect-Fit / Fill -> Remote Top-Left Norm 0..1)

- (NSRect)fittedVideoRect {
    NSRect b = self.bounds;
    if (self.fillScreen || b.size.width <= 0 || b.size.height <= 0) {
        return b;
    }
    CGFloat rw = MAX(1.0, self.remoteResolution.width);
    CGFloat rh = MAX(1.0, self.remoteResolution.height);

    CGFloat scale = MIN(b.size.width / rw, b.size.height / rh);
    CGFloat w = rw * scale;
    CGFloat h = rh * scale;
    CGFloat x = (b.size.width - w) * 0.5;
    CGFloat y = (b.size.height - h) * 0.5;
    return NSMakeRect(x, y, w, h);
}

static uint32_t ld_map_scroll_phase(NSEventPhase phase) {
    if (phase & NSEventPhaseBegan)      return 1u;   // kCGScrollPhaseBegan
    if (phase & NSEventPhaseChanged)    return 2u;   // kCGScrollPhaseChanged
    if (phase & NSEventPhaseStationary) return 2u;   // kCGScrollPhaseChanged
    if (phase & NSEventPhaseEnded)      return 4u;   // kCGScrollPhaseEnded
    if (phase & NSEventPhaseCancelled)  return 8u;   // kCGScrollPhaseCancelled
    if (phase & NSEventPhaseMayBegin)   return 128u; // kCGScrollPhaseMayBegin
    return 0u;
}

static uint32_t ld_map_momentum_phase(NSEventPhase phase) {
    if (phase & NSEventPhaseBegan)      return 1u;   // kCGMomentumScrollPhaseBegin
    if (phase & NSEventPhaseChanged)    return 2u;   // kCGMomentumScrollPhaseContinue
    if (phase & NSEventPhaseStationary) return 2u;   // kCGMomentumScrollPhaseContinue
    if (phase & NSEventPhaseEnded)      return 3u;   // kCGMomentumScrollPhaseEnd
    if (phase & NSEventPhaseCancelled)  return 3u;   // kCGMomentumScrollPhaseEnd
    return 0u;
}

- (void)sendMouseEvent:(NSEvent *)event subtype:(LDMouseSubtype)subtype {
    if (!self.mouseControlEnabled || !self.onMousePayload) return;
    NSPoint loc = [self convertPoint:event.locationInWindow fromView:nil];

    NSRect vr = [self fittedVideoRect];
    if (vr.size.width <= 0 || vr.size.height <= 0) return;

    if (subtype == LDMouseLeftDown || subtype == LDMouseRightDown || subtype == LDMouseOtherDown || subtype == LDMouseScroll) {
        uint64_t liveMods = [self maskedModifiers:event.modifierFlags];
        if (liveMods != self.lastSentModifiers && self.onKeyPayload) {
            self.lastSentModifiers = liveMods;
            LDKeyPayload syncKey = { .subtype = LDKeyFlagsChanged, .isRepeat = 0, .keyCode = 0, .modifiers = liveMods };
            self.onKeyPayload(syncKey);
        }
    }

    float nx = (float)((loc.x - vr.origin.x) / vr.size.width);
    float ny = (float)(1.0 - (loc.y - vr.origin.y) / vr.size.height);
    if (nx < 0.0f) nx = 0.0f;
    if (nx > 1.0f) nx = 1.0f;
    if (ny < 0.0f) ny = 0.0f;
    if (ny > 1.0f) ny = 1.0f;

    LDMousePayload p;
    memset(&p, 0, sizeof(p));
    p.subtype = (uint8_t)subtype;
    if (subtype == LDMouseScroll) {
        BOOL precise = event.hasPreciseScrollingDeltas;
        CGFloat mul = precise ? 1.0 : 12.0;
        p.deltaX = (float)(event.scrollingDeltaX * mul);
        p.deltaY = (float)(event.scrollingDeltaY * mul);
        uint32_t ph = ld_map_scroll_phase(event.phase);
        uint32_t mph = ld_map_momentum_phase(event.momentumPhase);
        p.scrollFlags = (ph & 0xFFu) | ((mph & 0xFFu) << 8) | (precise ? (1u << 16) : 0u);
        if (p.deltaX == 0.0f && p.deltaY == 0.0f && ph == 0u && mph == 0u) {
            return;
        }
    } else if (subtype != LDMouseMove) {
        p.clickCount = (uint8_t)MIN(3, MAX(1, event.clickCount));
        p.buttonNumber = (uint16_t)event.buttonNumber;
    }
    p.normX = nx;
    p.normY = ny;

    // Trailing-edge ~125 Hz coalescing for high-frequency Move/Drag so final resting point is never dropped
    BOOL isMotion = (subtype == LDMouseMove || subtype == LDMouseLeftDrag || subtype == LDMouseRightDrag || subtype == LDMouseOtherDrag);
    if (isMotion) {
        CFTimeInterval now = CACurrentMediaTime();
        CFTimeInterval elapsed = now - self.lastMotionSentAt;
        if (elapsed >= 0.008 && !self.motionFlushScheduled) {
            self.lastMotionSentAt = now;
            self.hasPendingMotion = NO;
            self.onMousePayload(p);
            return;
        }
        _pendingMotion = p;
        self.hasPendingMotion = YES;
        if (!self.motionFlushScheduled) {
            self.motionFlushScheduled = YES;
            NSTimeInterval delay = MAX(0.001, 0.008 - elapsed);
            __weak typeof(self) weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) self = weakSelf;
                if (!self) return;
                self.motionFlushScheduled = NO;
                if (self.hasPendingMotion && self.mouseControlEnabled && self.onMousePayload) {
                    LDMousePayload latest = self->_pendingMotion;
                    self.hasPendingMotion = NO;
                    self.lastMotionSentAt = CACurrentMediaTime();
                    self.onMousePayload(latest);
                }
            });
        }
        return;
    }

    // Non-motion event already carries latest pointer position; discard queued stale motion only
    self.hasPendingMotion = NO;
    self.onMousePayload(p);
}

- (void)sendRemoteKeyCombo:(uint16_t)keyCode modifiers:(NSEventModifierFlags)flags {
    if (!self.onKeyPayload) return;
    uint64_t mods = [self maskedModifiers:flags];
    LDKeyPayload down = { .subtype = LDKeyDown, .isRepeat = 0, .keyCode = keyCode, .modifiers = mods };
    self.onKeyPayload(down);
    LDKeyPayload up = { .subtype = LDKeyUp, .isRepeat = 0, .keyCode = keyCode, .modifiers = mods };
    self.onKeyPayload(up);
}

- (void)mouseMoved:(NSEvent *)event       { [self sendMouseEvent:event subtype:LDMouseMove]; }
- (void)mouseDown:(NSEvent *)event        { [self.window makeFirstResponder:self]; if (self.onCanvasClicked) self.onCanvasClicked(); [self sendMouseEvent:event subtype:LDMouseLeftDown]; }
- (void)mouseUp:(NSEvent *)event          { [self sendMouseEvent:event subtype:LDMouseLeftUp]; }
- (void)mouseDragged:(NSEvent *)event     { [self sendMouseEvent:event subtype:LDMouseLeftDrag]; }
- (void)rightMouseDown:(NSEvent *)event   { [self.window makeFirstResponder:self]; if (self.onCanvasClicked) self.onCanvasClicked(); [self sendMouseEvent:event subtype:LDMouseRightDown]; }
- (void)rightMouseUp:(NSEvent *)event     { [self sendMouseEvent:event subtype:LDMouseRightUp]; }
- (void)rightMouseDragged:(NSEvent *)event{ [self sendMouseEvent:event subtype:LDMouseRightDrag]; }
- (void)otherMouseDown:(NSEvent *)event   { [self sendMouseEvent:event subtype:LDMouseOtherDown]; }
- (void)otherMouseUp:(NSEvent *)event     { [self sendMouseEvent:event subtype:LDMouseOtherUp]; }
- (void)otherMouseDragged:(NSEvent *)event{ [self sendMouseEvent:event subtype:LDMouseOtherDrag]; }
- (void)scrollWheel:(NSEvent *)event      { [self sendMouseEvent:event subtype:LDMouseScroll]; }

- (void)magnifyWithEvent:(NSEvent *)event {
    self.magnifyAccum += event.magnification;
    if (self.magnifyAccum >= 0.18) {
        [self sendRemoteKeyCombo:24 modifiers:NSEventModifierFlagCommand]; // Cmd + '='
        self.magnifyAccum = 0.0;
    } else if (self.magnifyAccum <= -0.18) {
        [self sendRemoteKeyCombo:27 modifiers:NSEventModifierFlagCommand]; // Cmd + '-'
        self.magnifyAccum = 0.0;
    }
    if (event.phase == NSEventPhaseEnded || event.phase == NSEventPhaseCancelled) {
        self.magnifyAccum = 0.0;
    }
}

- (void)swipeWithEvent:(NSEvent *)event {
    if (event.deltaX > 0.0) {
        [self sendRemoteKeyCombo:33 modifiers:NSEventModifierFlagCommand]; // Cmd + '['
    } else if (event.deltaX < 0.0) {
        [self sendRemoteKeyCombo:30 modifiers:NSEventModifierFlagCommand]; // Cmd + ']'
    }
}

#pragma mark - Standard Keyboard Events (when Grab Mode is off)

- (uint64_t)maskedModifiers:(NSEventModifierFlags)flags {
    NSEventModifierFlags mask = NSEventModifierFlagCapsLock |
                                NSEventModifierFlagShift |
                                NSEventModifierFlagControl |
                                NSEventModifierFlagOption |
                                NSEventModifierFlagCommand |
                                NSEventModifierFlagFunction;
    return (uint64_t)(flags & mask);
}

- (BOOL)performKeyEquivalent:(NSEvent *)event {
    if (self.window.isKeyWindow) {
        NSEventModifierFlags needed = NSEventModifierFlagControl | NSEventModifierFlagOption | NSEventModifierFlagCommand;
        if (event.keyCode == 4 && (event.modifierFlags & needed) == needed) {
            [self.releasedCmdKeyCodes addObject:@(event.keyCode)];
            if (self.onToggleHud) {
                self.onToggleHud();
            }
            return YES;
        }
        if (self.onKeyPayload && (event.modifierFlags & NSEventModifierFlagCommand) != 0) {
            uint64_t mods = [self maskedModifiers:event.modifierFlags];
            [self.releasedCmdKeyCodes addObject:@(event.keyCode)];
            LDKeyPayload down = { .subtype = LDKeyDown, .isRepeat = event.isARepeat ? 1 : 0, .keyCode = event.keyCode, .modifiers = mods };
            self.onKeyPayload(down);
            LDKeyPayload up = { .subtype = LDKeyUp, .isRepeat = 0, .keyCode = event.keyCode, .modifiers = mods };
            self.onKeyPayload(up);
            return YES;
        }
    }
    return [super performKeyEquivalent:event];
}

- (void)keyDown:(NSEvent *)event {
    [self.releasedCmdKeyCodes removeObject:@(event.keyCode)];
    if (!self.onKeyPayload) return;
    LDKeyPayload k;
    k.subtype = LDKeyDown;
    k.isRepeat = event.isARepeat ? 1 : 0;
    k.keyCode = event.keyCode;
    k.modifiers = [self maskedModifiers:event.modifierFlags];
    self.onKeyPayload(k);
}

- (void)keyUp:(NSEvent *)event {
    if ([self.releasedCmdKeyCodes containsObject:@(event.keyCode)]) {
        [self.releasedCmdKeyCodes removeObject:@(event.keyCode)];
        return;
    }
    if (!self.onKeyPayload) return;
    LDKeyPayload k;
    k.subtype = LDKeyUp;
    k.isRepeat = 0;
    k.keyCode = event.keyCode;
    k.modifiers = [self maskedModifiers:event.modifierFlags];
    self.onKeyPayload(k);
}

- (void)flagsChanged:(NSEvent *)event {
    if (!self.onKeyPayload) return;
    LDKeyPayload k;
    k.subtype = LDKeyFlagsChanged;
    k.isRepeat = 0;
    k.keyCode = event.keyCode;
    k.modifiers = [self maskedModifiers:event.modifierFlags];
    self.lastSentModifiers = k.modifiers;
    self.onKeyPayload(k);
}

#pragma mark - Drag & Drop File Transfer

- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender {
    NSArray<NSURL *> *urls = [sender.draggingPasteboard readObjectsForClasses:@[[NSURL class]]
                                                                      options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    if (urls.count > 0) {
        self.dropOverlay.hidden = NO;
        return NSDragOperationCopy;
    }
    return NSDragOperationNone;
}

- (void)draggingExited:(id<NSDraggingInfo>)sender {
    self.dropOverlay.hidden = YES;
}

- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    self.dropOverlay.hidden = YES;
    NSArray<NSURL *> *urls = [sender.draggingPasteboard readObjectsForClasses:@[[NSURL class]]
                                                                      options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    if (urls.count > 0 && self.onFilesDropped) {
        self.onFilesDropped(urls);
        return YES;
    }
    return NO;
}

@end
