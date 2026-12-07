#import "LDVideoView.h"
#import "LDLogger.h"
#import <CoreMedia/CoreMedia.h>
#import <VideoToolbox/VideoToolbox.h>
#import <CoreVideo/CoreVideo.h>
#import <IOSurface/IOSurface.h>
#import <QuartzCore/QuartzCore.h>
#import <stdatomic.h>

@interface LDVideoView ()
@property (nonatomic, strong) CALayer *videoLayer;
@property (nonatomic, strong) NSTextField *dropOverlay;
@property (nonatomic, strong) NSTrackingArea *trackingArea;

@property (nonatomic, assign) CMVideoFormatDescriptionRef formatDesc;
@property (nonatomic, assign) VTDecompressionSessionRef decodeSession;
@property (nonatomic, assign) CVImageBufferRef pendingPixelBuffer;
@property (nonatomic, assign) BOOL presentScheduled;
@property (nonatomic, assign) int consecutiveDecodeErrors;
@property (nonatomic, assign) atomic_int frameCounter;
@property (nonatomic, assign) atomic_uint_fast64_t byteCounter;
@property (nonatomic, strong) NSTimer *statsTimer;
@property (nonatomic, assign) NSTimeInterval lastKeyframeRequestAt;
@property (nonatomic, assign) CFTimeInterval lastMotionSentAt;
@property (nonatomic, assign) CGFloat magnifyAccum;
@property (nonatomic, assign) BOOL mouseInside;
@property (nonatomic, assign) BOOL cursorHiddenByView;
@property (nonatomic, assign, readwrite) BOOL usingHardwareDecode;
@property (nonatomic, assign) uint64_t lastSentModifiers;

- (void)presentDecodedImageBuffer:(CVImageBufferRef)imageBuffer;
@end

static void LDDecodeOutputCallback(
    void *decompressionOutputRefCon,
    void *sourceFrameRefCon,
    OSStatus status,
    VTDecodeInfoFlags infoFlags,
    CVImageBufferRef imageBuffer,
    CMTime presentationTimeStamp,
    CMTime presentationDuration
) {
    if (status != noErr || !imageBuffer) return;
    LDVideoView *view = (__bridge LDVideoView *)decompressionOutputRefCon;
    if (!view) return;
    [view presentDecodedImageBuffer:imageBuffer];
}

@implementation LDVideoView

- (instancetype)initWithFrame:(NSRect)frameRect {
    self = [super initWithFrame:frameRect];
    if (self) {
        _remoteResolution = CGSizeMake(1920, 1080);
        _mouseControlEnabled = YES;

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
        [self.layer addSublayer:_videoLayer];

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

        __weak typeof(self) weakSelf = self;
        _statsTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *timer) {
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            int fps = atomic_exchange(&self->_frameCounter, 0);
            uint64_t bytes = atomic_exchange(&self->_byteCounter, 0);
            double mbps = (double)bytes * 8.0 / 1000000.0;
            if (self.onStatsUpdated) {
                self.onStatsUpdated(fps, mbps);
            }
        }];
        _statsTimer.tolerance = 0.2;
    }
    return self;
}

- (void)dealloc {
    [self forceUnhideCursor];
    [_statsTimer invalidate];
    @synchronized(self) {
        if (_pendingPixelBuffer) {
            CVPixelBufferRelease(_pendingPixelBuffer);
            _pendingPixelBuffer = NULL;
        }
        _presentScheduled = NO;
        if (_decodeSession) {
            VTDecompressionSessionInvalidate(_decodeSession);
            CFRelease(_decodeSession);
            _decodeSession = NULL;
        }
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
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.videoLayer.contentsGravity = fillScreen ? kCAGravityResize : kCAGravityResizeAspect;
    [CATransaction commit];
}

- (void)setHideLocalCursor:(BOOL)hideLocalCursor {
    _hideLocalCursor = hideLocalCursor;
    [self syncCursorVisibility];
}

- (void)forceUnhideCursor {
    if (self.cursorHiddenByView) {
        [NSCursor unhide];
        self.cursorHiddenByView = NO;
    }
}

- (void)syncCursorVisibility {
    BOOL shouldHide = self.hideLocalCursor && self.mouseInside && (self.window != nil) && self.window.isKeyWindow;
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
}

- (void)mouseExited:(NSEvent *)event {
    self.mouseInside = NO;
    [self forceUnhideCursor];
}

- (BOOL)acceptsFirstResponder {
    return YES;
}

- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    return YES;
}

- (void)resetModifierState {
    self.lastSentModifiers = 0;
}

- (BOOL)resignFirstResponder {
    if (self.lastSentModifiers != 0 && self.onKeyPayload) {
        self.lastSentModifiers = 0;
        LDKeyPayload k = { .subtype = LDKeyFlagsChanged, .isRepeat = 0, .keyCode = 0, .modifiers = 0 };
        self.onKeyPayload(k);
    }
    return [super resignFirstResponder];
}

- (void)viewDidMoveToWindow {
    [super viewDidMoveToWindow];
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
}

- (void)layout {
    [super layout];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.videoLayer.frame = self.bounds;
    [CATransaction commit];

    NSRect b = self.bounds;
    CGFloat w = MIN(520, b.size.width - 60);
    self.dropOverlay.frame = NSMakeRect((b.size.width - w) * 0.5, (b.size.height - 48) * 0.5, w, 48);
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (self.trackingArea) {
        [self removeTrackingArea:self.trackingArea];
    }
    NSTrackingAreaOptions opts = NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways | NSTrackingInVisibleRect;
    self.trackingArea = [[NSTrackingArea alloc] initWithRect:self.bounds options:opts owner:self userInfo:nil];
    [self addTrackingArea:self.trackingArea];
}

#pragma mark - Zero-Buffer VTDecompressionSession -> IOSurface Renderer

- (BOOL)recreateDecodeSessionLockedWithFormat:(CMVideoFormatDescriptionRef)desc {
    if (!desc) return NO;
    if (self.decodeSession) {
        VTDecompressionSessionInvalidate(self.decodeSession);
        CFRelease(self.decodeSession);
        self.decodeSession = NULL;
    }

    NSDictionary *decoderSpec = @{
        (__bridge NSString *)kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: @YES
    };
    NSDictionary *destAttrs = @{
        (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
        (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{}
    };
    VTDecompressionOutputCallbackRecord cb = {
        .decompressionOutputCallback = LDDecodeOutputCallback,
        .decompressionOutputRefCon = (__bridge void *)self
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
    if (cst == noErr && sess) {
        VTSessionSetProperty(sess, kVTDecompressionPropertyKey_RealTime, kCFBooleanTrue);
        CFBooleanRef hwProp = NULL;
        BOOL hw = NO;
        if (VTSessionCopyProperty(sess, kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder, kCFAllocatorDefault, &hwProp) == noErr && hwProp) {
            hw = (hwProp == kCFBooleanTrue);
            CFRelease(hwProp);
        }
        self.usingHardwareDecode = hw;
        self.decodeSession = sess;
        self.consecutiveDecodeErrors = 0;
        CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(desc);
        LDLogInfo(@"Created VTDecompressionSession dims=%dx%d hw=%d", dims.width, dims.height, hw);
        if (self.onDecodeModeChanged) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (self.onDecodeModeChanged) {
                    self.onDecodeModeChanged(hw);
                }
            });
        }
        return YES;
    }
    LDLogError(@"VTDecompressionSessionCreate failed: %d", (int)cst);
    return NO;
}

- (void)applyVideoConfig:(NSData *)configData {
    const uint8_t *bytes = (const uint8_t *)configData.bytes;
    NSUInteger len = configData.length;
    if (len < 6) return;

    uint16_t spsLen = ld_get_u16(bytes);
    if (2 + spsLen + 2 > len) return;
    const uint8_t *spsPtr = bytes + 2;

    uint16_t ppsLen = ld_get_u16(bytes + 2 + spsLen);
    if (4 + spsLen + ppsLen > len) return;
    const uint8_t *ppsPtr = bytes + 4 + spsLen;

    const uint8_t *paramSets[2] = { spsPtr, ppsPtr };
    size_t paramSizes[2] = { spsLen, ppsLen };
    CMVideoFormatDescriptionRef newDesc = NULL;
    OSStatus st = CMVideoFormatDescriptionCreateFromH264ParameterSets(
        kCFAllocatorDefault,
        2,
        paramSets,
        paramSizes,
        4,
        &newDesc
    );
    if (st != noErr || !newDesc) return;

    @synchronized(self) {
        if (self.decodeSession && VTDecompressionSessionCanAcceptFormatDescription(self.decodeSession, newDesc)) {
            if (self.formatDesc) CFRelease(self.formatDesc);
            self.formatDesc = newDesc;
            self.consecutiveDecodeErrors = 0;
        } else {
            if (self.formatDesc) {
                CFRelease(self.formatDesc);
            }
            self.formatDesc = newDesc;
            [self recreateDecodeSessionLockedWithFormat:newDesc];
        }
    }

    CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(newDesc);
    if (dims.width > 0 && dims.height > 0) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self.remoteResolution = CGSizeMake(dims.width, dims.height);
        });
    }
}

- (void)invalidateDecoderForRecovery {
    LDLogInfo(@"Invalidating and recreating VTDecompressionSession for recovery");
    @synchronized(self) {
        if (self.decodeSession) {
            VTDecompressionSessionInvalidate(self.decodeSession);
            CFRelease(self.decodeSession);
            self.decodeSession = NULL;
        }
        self.consecutiveDecodeErrors = 0;
        if (self.formatDesc) {
            [self recreateDecodeSessionLockedWithFormat:self.formatDesc];
        }
    }
    [self requestKeyframeThrottled];
}

- (void)enqueueVideoFrame:(NSData *)frameData isKeyframe:(BOOL)isKeyframe tsMs:(uint32_t)tsMs {
    CMVideoFormatDescriptionRef fmt = NULL;
    VTDecompressionSessionRef sess = NULL;
    @synchronized(self) {
        if (self.formatDesc) fmt = (CMVideoFormatDescriptionRef)CFRetain(self.formatDesc);
        if (self.decodeSession) sess = (VTDecompressionSessionRef)CFRetain(self.decodeSession);
    }

    if (!fmt || !sess || !frameData.length) {
        if (fmt) CFRelease(fmt);
        if (sess) CFRelease(sess);
        [self requestKeyframeThrottled];
        return;
    }

    void *copied = malloc(frameData.length);
    if (!copied) {
        CFRelease(fmt);
        CFRelease(sess);
        return;
    }
    memcpy(copied, frameData.bytes, frameData.length);

    CMBlockBufferRef blockBuf = NULL;
    OSStatus st = CMBlockBufferCreateWithMemoryBlock(
        kCFAllocatorDefault,
        copied,
        frameData.length,
        kCFAllocatorDefault,
        NULL,
        0,
        frameData.length,
        0,
        &blockBuf
    );
    if (st != kCMBlockBufferNoErr || !blockBuf) {
        free(copied);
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

    // Synchronous hardware decode with zero frame queue accumulation
    OSStatus decStatus = VTDecompressionSessionDecodeFrame(sess, sampleBuf, 0, NULL, NULL);
    CFRelease(sampleBuf);
    CFRelease(sess);

    if (decStatus != noErr) {
        int streak = 0;
        @synchronized(self) {
            self.consecutiveDecodeErrors += 1;
            streak = self.consecutiveDecodeErrors;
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

    @synchronized(self) {
        self.consecutiveDecodeErrors = 0;
    }
    atomic_fetch_add(&self->_frameCounter, 1);
    atomic_fetch_add(&self->_byteCounter, (uint64_t)frameData.length);
}

- (void)presentDecodedImageBuffer:(CVImageBufferRef)imageBuffer {
    if (!CVPixelBufferGetIOSurface(imageBuffer)) return;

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
            }
            CVPixelBufferRelease(bufToShow);
        }
    });
}

- (void)flushDecoder {
    [self requestKeyframeThrottled];
}

- (void)requestKeyframeThrottled {
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    if (now - self.lastKeyframeRequestAt > 0.35 && self.onNeedKeyframe) {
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

    if (subtype == LDMouseMove && self.onMouseNearTop) {
        BOOL nearTop = (self.bounds.size.height - loc.y) <= 68.0;
        self.onMouseNearTop(nearTop);
    }

    // Coalesce high-frequency move/drag events to ~125 Hz (8ms) while keeping Down/Up/Scroll instantaneous
    BOOL isMotion = (subtype == LDMouseMove || subtype == LDMouseLeftDrag || subtype == LDMouseRightDrag || subtype == LDMouseOtherDrag);
    if (isMotion) {
        CFTimeInterval now = CACurrentMediaTime();
        if (now - self.lastMotionSentAt < 0.008) {
            return;
        }
        self.lastMotionSentAt = now;
    }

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
        // NOTE: Only button/drag NSEvents support -clickCount / -buttonNumber (reading clickCount on ScrollWheel throws!)
        p.clickCount = (uint8_t)MIN(3, MAX(1, event.clickCount));
        p.buttonNumber = (uint16_t)event.buttonNumber;
    }
    p.normX = nx;
    p.normY = ny;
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
- (void)mouseDown:(NSEvent *)event        { [self.window makeFirstResponder:self]; [self sendMouseEvent:event subtype:LDMouseLeftDown]; }
- (void)mouseUp:(NSEvent *)event          { [self sendMouseEvent:event subtype:LDMouseLeftUp]; }
- (void)mouseDragged:(NSEvent *)event     { [self sendMouseEvent:event subtype:LDMouseLeftDrag]; }
- (void)rightMouseDown:(NSEvent *)event   { [self.window makeFirstResponder:self]; [self sendMouseEvent:event subtype:LDMouseRightDown]; }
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
    if (self.window.isKeyWindow && self.onKeyPayload) {
        // Forward Cmd+... combos (e.g., Cmd+C/V/A/Z/X/S) directly to remote Mac mini
        if ((event.modifierFlags & NSEventModifierFlagCommand) != 0) {
            uint64_t mods = [self maskedModifiers:event.modifierFlags];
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
    if (!self.onKeyPayload) return;
    LDKeyPayload k;
    k.subtype = LDKeyDown;
    k.isRepeat = event.isARepeat ? 1 : 0;
    k.keyCode = event.keyCode;
    k.modifiers = [self maskedModifiers:event.modifierFlags];
    self.onKeyPayload(k);
}

- (void)keyUp:(NSEvent *)event {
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
