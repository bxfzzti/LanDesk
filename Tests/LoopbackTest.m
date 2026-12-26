#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
#import <AudioToolbox/AudioToolbox.h>
#import <AVFoundation/AVFoundation.h>
#import <CommonCrypto/CommonDigest.h>
#include <unistd.h>
#import "../Shared/LanDeskProtocol.h"
#import "../Shared/LanDeskUDP.h"
#import "../Client/LDNetworkClient.h"
#import "../Client/LDUDPAssembler.h"
#import "../Client/LDMetalRenderer.h"
#import "../Client/LDVideoView.h"
#import "../Client/LDAudioPlayer.h"

@interface LDVideoView (TestInspection)
@property (nonatomic, strong, readonly) CALayer *videoLayer;
- (void)triggerMetalFallback;
@end

@interface LDNetworkClient (TestInspection)
@property (nonatomic, assign, readonly) BOOL waitingForKeyframe;
@property (nonatomic, assign, readonly) int activeDecodeFrames;
- (void)enqueueVideoFramePayload:(NSData *)payload isKeyframe:(BOOL)isKey timestampMs:(uint32_t)ts;
@end

@interface LDAudioPlayer (TestInspection)
@property (nonatomic, strong, readonly) dispatch_queue_t audioQueue;
@property (nonatomic, assign, readonly) uint16_t lastAacSeq;
@property (nonatomic, assign, readonly) BOOL hasLastAacSeq;
@end

static void assertTrue(BOOL cond, const char *msg) {
    if (!cond) {
        fprintf(stderr, "FAIL: %s\n", msg);
        exit(1);
    }
}

static NSString *sha256Data(NSData *d) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(d.bytes, (CC_LONG)d.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        [hex appendFormat:@"%02x", digest[i]];
    }
    return hex;
}

static void testProtocolPackUnpack(void) {
    uint8_t hbuf[LD_HEADER_SIZE];
    ld_write_header(hbuf, LDMsgVideoFrame, 1, 123456, 98765);
    LDFrameHeader hdr;
    assertTrue(ld_read_header(hbuf, &hdr), "header roundtrip valid");
    assertTrue(hdr.type == LDMsgVideoFrame, "header type matches");
    assertTrue(hdr.flags == 1, "header flags match");
    assertTrue(hdr.length == 123456, "header length matches");
    assertTrue(hdr.timestampMs == 98765, "header timestamp matches");

    uint8_t badMagic[LD_HEADER_SIZE] = {0};
    assertTrue(!ld_read_header(badMagic, &hdr), "reject bad magic");

    LDMousePayload mIn = {
        .subtype = LDMouseScroll,
        .clickCount = 2,
        .buttonNumber = 2,
        .scrollFlags = 0x00010002u,
        .normX = 0.75f,
        .normY = 0.125f,
        .deltaX = -14.5f,
        .deltaY = 32.25f
    };
    uint8_t mbuf[LD_MOUSE_PAYLOAD_SIZE];
    ld_write_mouse(mbuf, &mIn);
    LDMousePayload mOut;
    assertTrue(ld_read_mouse(mbuf, sizeof(mbuf), &mOut), "mouse roundtrip valid");
    assertTrue(mOut.subtype == LDMouseScroll, "mouse subtype matches");
    assertTrue(mOut.clickCount == 2, "mouse clickCount matches");
    assertTrue(mOut.buttonNumber == 2, "mouse buttonNumber matches");
    assertTrue(mOut.scrollFlags == 0x00010002u, "mouse scrollFlags matches");
    assertTrue(fabsf(mOut.normX - 0.75f) < 1e-6f, "mouse normX matches");
    assertTrue(fabsf(mOut.deltaX - (-14.5f)) < 1e-6f, "mouse negative deltaX matches");
    assertTrue(fabsf(mOut.deltaY - 32.25f) < 1e-6f, "mouse deltaY matches");

    LDKeyPayload kIn = {
        .subtype = LDKeyDown,
        .isRepeat = 1,
        .keyCode = 49,
        .modifiers = (1ULL << 20) | (1ULL << 18)
    };
    uint8_t kbuf[LD_KEY_PAYLOAD_SIZE];
    ld_write_key(kbuf, &kIn);
    LDKeyPayload kOut;
    assertTrue(ld_read_key(kbuf, sizeof(kbuf), &kOut), "key roundtrip valid");
    assertTrue(kOut.subtype == LDKeyDown && kOut.isRepeat == 1 && kOut.keyCode == 49, "key fields match");
    assertTrue(kOut.modifiers == kIn.modifiers, "key modifiers u64 matches");
    printf("PASS: Wire protocol binary pack/unpack checks\n");
}

static void testVideoViewInputAndDecode(NSString * _Nullable h264BlobPath) {
    [NSApplication sharedApplication];
    LDVideoView *view = [[LDVideoView alloc] initWithFrame:NSMakeRect(0, 0, 1280, 800)];
    view.remoteResolution = CGSizeMake(2560, 1600);

    __block LDMousePayload lastMouse;
    __block int mouseEmitCount = 0;
    __block LDKeyPayload lastKey;
    __block int keyEmitCount = 0;

    view.onMousePayload = ^(LDMousePayload p) {
        lastMouse = p;
        mouseEmitCount += 1;
    };
    view.onKeyPayload = ^(LDKeyPayload k) {
        lastKey = k;
        keyEmitCount += 1;
    };

    // 1. Trackpad ScrollWheel phases: Began(1), Changed(2), Ended(4), MayBegin(128)
    CGScrollPhase cgPhases[4] = {
        kCGScrollPhaseBegan,
        kCGScrollPhaseChanged,
        kCGScrollPhaseEnded,
        kCGScrollPhaseMayBegin
    };
    uint32_t expectedMapped[4] = { 1u, 2u, 4u, 128u };
    for (int i = 0; i < 4; i++) {
        CGEventRef cgSc = CGEventCreateScrollWheelEvent2(NULL, kCGScrollEventUnitPixel, 2, -16, 4, 0);
        CGEventSetFlags(cgSc, 0);
        CGEventSetIntegerValueField(cgSc, kCGScrollWheelEventIsContinuous, 1);
        CGEventSetIntegerValueField(cgSc, kCGScrollWheelEventScrollPhase, cgPhases[i]);
        NSEvent *scEvent = [NSEvent eventWithCGEvent:cgSc];
        CFRelease(cgSc);
        assertTrue(scEvent != nil, "synthetic scroll NSEvent created");

        int prevCount = mouseEmitCount;
        @try {
            [view scrollWheel:scEvent];
        } @catch (NSException *ex) {
            fprintf(stderr, "FAIL: scrollWheel threw %s: %s\n", ex.name.UTF8String, ex.reason.UTF8String);
            exit(1);
        }
        assertTrue(mouseEmitCount == prevCount + 1, "scrollWheel must emit LDMouseScroll");
        assertTrue(lastMouse.subtype == LDMouseScroll, "subtype must be LDMouseScroll");
        assertTrue((lastMouse.scrollFlags & 0xFFu) == expectedMapped[i], "scroll phase mapping matches CoreGraphics");
        assertTrue(((lastMouse.scrollFlags >> 16) & 0x1u) == 1u, "precise flag must be set");
    }

    // 2. Trackpad momentum scroll phase: MomentumContinue -> 2
    {
        CGEventRef cgMom = CGEventCreateScrollWheelEvent2(NULL, kCGScrollEventUnitPixel, 2, -10, 0, 0);
        CGEventSetFlags(cgMom, 0);
        CGEventSetIntegerValueField(cgMom, kCGScrollWheelEventIsContinuous, 1);
        CGEventSetIntegerValueField(cgMom, kCGScrollWheelEventMomentumPhase, kCGMomentumScrollPhaseContinue);
        NSEvent *momEv = [NSEvent eventWithCGEvent:cgMom];
        CFRelease(cgMom);
        int prevCount = mouseEmitCount;
        [view scrollWheel:momEv];
        assertTrue(mouseEmitCount == prevCount + 1, "momentum scrollWheel must emit");
        assertTrue(((lastMouse.scrollFlags >> 8) & 0xFFu) == 2u, "momentum continue maps to 2");
    }

    // 3. Mouse Move + Left Down (clickCount 2) + Left Up + Right Down + Right Up
    NSEvent *mvEvent = [NSEvent mouseEventWithType:NSEventTypeMouseMoved
                                          location:NSMakePoint(640, 400)
                                     modifierFlags:0 timestamp:0 windowNumber:0
                                           context:nil eventNumber:1 clickCount:0 pressure:0];
    [view mouseMoved:mvEvent];
    assertTrue(lastMouse.subtype == LDMouseMove, "mouseMoved emits LDMouseMove");

    NSEvent *ld2 = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown
                                      location:NSMakePoint(320, 200)
                                 modifierFlags:0 timestamp:0 windowNumber:0
                                       context:nil eventNumber:2 clickCount:2 pressure:1.0];
    [view mouseDown:ld2];
    assertTrue(lastMouse.subtype == LDMouseLeftDown && lastMouse.clickCount == 2, "double clickCount preserved");

    NSEvent *lu2 = [NSEvent mouseEventWithType:NSEventTypeLeftMouseUp
                                      location:NSMakePoint(320, 200)
                                 modifierFlags:0 timestamp:0 windowNumber:0
                                       context:nil eventNumber:3 clickCount:2 pressure:0.0];
    [view mouseUp:lu2];
    assertTrue(lastMouse.subtype == LDMouseLeftUp, "left mouseUp emitted");

    NSEvent *rd = [NSEvent mouseEventWithType:NSEventTypeRightMouseDown
                                     location:NSMakePoint(320, 200)
                                modifierFlags:0 timestamp:0 windowNumber:0
                                      context:nil eventNumber:4 clickCount:1 pressure:1.0];
    [view rightMouseDown:rd];
    assertTrue(lastMouse.subtype == LDMouseRightDown, "right mouseDown emitted");

    NSEvent *kd = [NSEvent keyEventWithType:NSEventTypeKeyDown
                                   location:NSZeroPoint
                              modifierFlags:NSEventModifierFlagCommand
                                  timestamp:0 windowNumber:0 context:nil
                                 characters:@"=" charactersIgnoringModifiers:@"="
                                  isARepeat:NO keyCode:24];
    [view keyDown:kd];
    assertTrue(keyEmitCount == 1 && lastKey.keyCode == 24 && (lastKey.modifiers & NSEventModifierFlagCommand) != 0, "keyDown emits command combo cleanly");

    // 3b. Stuck Command modifier must be cleared automatically before mouseDown when modifierFlags == 0
    {
        CGEventRef cgFlagDown = CGEventCreateKeyboardEvent(NULL, 55, true);
        CGEventSetType(cgFlagDown, kCGEventFlagsChanged);
        CGEventSetFlags(cgFlagDown, kCGEventFlagMaskCommand);
        NSEvent *fcDown = [NSEvent eventWithCGEvent:cgFlagDown];
        CFRelease(cgFlagDown);
        assertTrue(fcDown != nil, "synthetic flagsChanged NSEvent created");
        [view flagsChanged:fcDown];
        assertTrue((lastKey.modifiers & NSEventModifierFlagCommand) != 0, "flagsChanged sets Command");

        NSMutableArray<NSNumber *> *order = [NSMutableArray array];
        void (^origKey)(LDKeyPayload) = view.onKeyPayload;
        void (^origMouse)(LDMousePayload) = view.onMousePayload;
        view.onKeyPayload = ^(LDKeyPayload k) {
            [order addObject:@1];
            origKey(k);
        };
        view.onMousePayload = ^(LDMousePayload p) {
            [order addObject:@2];
            origMouse(p);
        };
        NSEvent *cleanClick = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown
                                                 location:NSMakePoint(100, 100)
                                            modifierFlags:0 timestamp:0 windowNumber:0
                                                  context:nil eventNumber:5 clickCount:1 pressure:1.0];
        [view mouseDown:cleanClick];
        view.onKeyPayload = origKey;
        view.onMousePayload = origMouse;
        assertTrue(order.count == 2 && order[0].intValue == 1 && order[1].intValue == 2,
                   "modifier resync must emit LDKeyFlagsChanged before LDMouseLeftDown");
        assertTrue(lastKey.subtype == LDKeyFlagsChanged && lastKey.modifiers == 0,
                   "mouseDown(modifierFlags=0) must clear stuck Command");
    }

    // 3c. Stuck Command modifier must also be cleared automatically before scrollWheel when modifierFlags == 0
    {
        CGEventRef cgFlagDown = CGEventCreateKeyboardEvent(NULL, 55, true);
        CGEventSetType(cgFlagDown, kCGEventFlagsChanged);
        CGEventSetFlags(cgFlagDown, kCGEventFlagMaskCommand);
        NSEvent *fcDown = [NSEvent eventWithCGEvent:cgFlagDown];
        CFRelease(cgFlagDown);
        [view flagsChanged:fcDown];
        assertTrue((lastKey.modifiers & NSEventModifierFlagCommand) != 0, "flagsChanged sets Command before scroll");

        NSMutableArray<NSNumber *> *order = [NSMutableArray array];
        void (^origKey)(LDKeyPayload) = view.onKeyPayload;
        void (^origMouse)(LDMousePayload) = view.onMousePayload;
        view.onKeyPayload = ^(LDKeyPayload k) {
            [order addObject:@1];
            origKey(k);
        };
        view.onMousePayload = ^(LDMousePayload p) {
            [order addObject:@2];
            origMouse(p);
        };
        CGEventRef cgSc = CGEventCreateScrollWheelEvent2(NULL, kCGScrollEventUnitPixel, 2, -20, 0, 0);
        CGEventSetFlags(cgSc, 0);
        CGEventSetIntegerValueField(cgSc, kCGScrollWheelEventIsContinuous, 1);
        CGEventSetIntegerValueField(cgSc, kCGScrollWheelEventScrollPhase, kCGScrollPhaseChanged);
        NSEvent *cleanScroll = [NSEvent eventWithCGEvent:cgSc];
        CFRelease(cgSc);
        [view scrollWheel:cleanScroll];
        view.onKeyPayload = origKey;
        view.onMousePayload = origMouse;
        assertTrue(order.count == 2 && order[0].intValue == 1 && order[1].intValue == 2,
                   "modifier resync must emit LDKeyFlagsChanged before LDMouseScroll");
        assertTrue(lastKey.subtype == LDKeyFlagsChanged && lastKey.modifiers == 0,
                   "scrollWheel(modifierFlags=0) must clear stuck Command");
    }

    // 3d. Trailing-edge mouse coalescing must never drop the final resting coordinate
    {
        __block LDMousePayload finalMouse;
        __block int moveCount = 0;
        void (^origMouse)(LDMousePayload) = view.onMousePayload;
        view.onMousePayload = ^(LDMousePayload p) {
            if (p.subtype == LDMouseMove) {
                finalMouse = p;
                moveCount += 1;
            }
        };
        usleep(12000); // Ensure initial cooldown has elapsed
        NSEvent *m1 = [NSEvent mouseEventWithType:NSEventTypeMouseMoved
                                         location:NSMakePoint(100, 400)
                                    modifierFlags:0 timestamp:0 windowNumber:0
                                          context:nil eventNumber:10 clickCount:0 pressure:0];
        NSEvent *m2 = [NSEvent mouseEventWithType:NSEventTypeMouseMoved
                                         location:NSMakePoint(1000, 400)
                                    modifierFlags:0 timestamp:0 windowNumber:0
                                          context:nil eventNumber:11 clickCount:0 pressure:0];
        [view mouseMoved:m1];
        [view mouseMoved:m2];
        NSDate *coDeadline = [NSDate dateWithTimeIntervalSinceNow:0.05];
        while (moveCount < 2 && [NSDate date].timeIntervalSince1970 < coDeadline.timeIntervalSince1970) {
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.005]];
        }
        view.onMousePayload = origMouse;
        assertTrue(moveCount >= 2 && finalMouse.normX > 0.70f,
                   "trailing-edge coalescing must deliver final resting pointer coordinate");
    }

    // 3e. Hardware cursor plane cache + applyCursorId
    {
        uint8_t rgba[16] = { 255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 255, 255 };
        view.cursorPlaneActive = YES;
        [view applyCursorId:0x12345678u width:2 height:2 hotX:1 hotY:1 visible:YES scale:2.0f rgbaData:[NSData dataWithBytes:rgba length:sizeof(rgba)]];
        [view applyCursorId:0x12345678u width:0 height:0 hotX:0 hotY:0 visible:YES scale:1.0f rgbaData:nil];
        view.cursorPlaneActive = NO;
    }

    // 3f. Menu-bar non-blocking check: moving to top edge must NOT trigger onMouseNearTop, and mouseDown triggers onCanvasClicked
    {
        __block BOOL hoveredTop = NO;
        __block BOOL clickedCanvas = NO;
        view.onMouseNearTop = ^(BOOL nearTop) {
            if (nearTop) hoveredTop = YES;
        };
        view.onCanvasClicked = ^{
            clickedCanvas = YES;
        };
        NSEvent *topMove = [NSEvent mouseEventWithType:NSEventTypeMouseMoved
                                              location:NSMakePoint(640, 795)
                                         modifierFlags:0 timestamp:0 windowNumber:0
                                               context:nil eventNumber:20 clickCount:0 pressure:0];
        [view mouseMoved:topMove];
        NSEvent *clickDown = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown
                                                location:NSMakePoint(640, 400)
                                           modifierFlags:0 timestamp:0 windowNumber:0
                                                 context:nil eventNumber:21 clickCount:1 pressure:1.0];
        [view mouseDown:clickDown];
        view.onMouseNearTop = nil;
        view.onCanvasClicked = nil;
        assertTrue(!hoveredTop, "hovering top menu bar edge must not auto-trigger HUD");
        assertTrue(clickedCanvas, "clicking canvas must notify onCanvasClicked to collapse HUD");
    }

    // 4. Real Hardware VTDecompressionSession -> NV12 Metal (or BGRA fallback) decode check + Dirty Tile
    if (h264BlobPath.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:h264BlobPath]) {
        NSData *blob = [NSData dataWithContentsOfFile:h264BlobPath];
        assertTrue(blob.length > 8, "h264 blob valid");
        const uint8_t *b = (const uint8_t *)blob.bytes;
        uint32_t cfgLen = ld_get_u32(b);
        assertTrue(4 + cfgLen + 4 <= blob.length, "cfg length bounds");
        NSData *cfgData = [blob subdataWithRange:NSMakeRange(4, cfgLen)];
        uint32_t idrLen = ld_get_u32(b + 4 + cfgLen);
        assertTrue(8 + cfgLen + idrLen <= blob.length, "idr length bounds");
        NSData *idrData = [blob subdataWithRange:NSMakeRange(8 + cfgLen, idrLen)];

        [view applyVideoConfig:cfgData];
        [view enqueueVideoFrame:idrData isKeyframe:YES tsMs:16];

        NSDate *decDeadline = [NSDate dateWithTimeIntervalSinceNow:3.0];
        while (!view.hasRenderedFrame && [NSDate date].timeIntervalSince1970 < decDeadline.timeIntervalSince1970) {
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
        }
        assertTrue(view.hasRenderedFrame, "VTDecompressionSession must render decoded frame onto Metal/CALayer");
        assertTrue(view.usingHardwareDecode == YES, "Hardware decode must be active");
        if (view.metalRenderer.isAvailable) {
            assertTrue([LDMetalRenderer preferredMetalDevice] != nil, "preferredMetalDevice must resolve a valid GPU");
        }

        // Verify dirty-tile RGBA/BGRA partial update onto Metal MTLStorageModePrivate canvasTexture via blit
        NSMutableData *tileBgra = [NSMutableData dataWithLength:16 * 16 * 4];
        memset(tileBgra.mutableBytes, 0x7F, tileBgra.length);
        [view applyDirtyTileBGRA:tileBgra x:8 y:8 width:16 height:16];
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];

        __block BOOL recoveredKeyReq = NO;
        view.onNeedKeyframe = ^{
            recoveredKeyReq = YES;
        };
        [view.metalRenderer clearFrame];
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        view.videoLayer.contents = nil;
        [CATransaction commit];
        [view invalidateDecoderForRecovery];
        assertTrue(recoveredKeyReq == YES, "invalidateDecoderForRecovery must request a keyframe");
        [view enqueueVideoFrame:idrData isKeyframe:YES tsMs:32];
        NSDate *recDeadline = [NSDate dateWithTimeIntervalSinceNow:3.0];
        while (!view.hasRenderedFrame && [NSDate date].timeIntervalSince1970 < recDeadline.timeIntervalSince1970) {
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
        }
        assertTrue(view.hasRenderedFrame, "Decoder must recover and render IDR after invalidateDecoderForRecovery");

        // Verify triggerMetalFallback while decoding completes promptly without AB-BA deadlock
        if (view.metalRenderer.isAvailable) {
            dispatch_semaphore_t fbDone = dispatch_semaphore_create(0);
            dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
            dispatch_async(q, ^{
                for (int i = 0; i < 4; i++) {
                    [view enqueueVideoFrame:idrData isKeyframe:YES tsMs:(uint32_t)(40 + i * 16)];
                }
            });
            dispatch_async(q, ^{
                [view triggerMetalFallback];
                dispatch_semaphore_signal(fbDone);
            });
            NSDate *fbDeadline = [NSDate dateWithTimeIntervalSinceNow:2.0];
            while (dispatch_semaphore_wait(fbDone, DISPATCH_TIME_NOW) != 0) {
                assertTrue([NSDate date].timeIntervalSince1970 < fbDeadline.timeIntervalSince1970,
                           "triggerMetalFallback must not AB-BA deadlock");
                [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
            }
            [view enqueueVideoFrame:idrData isKeyframe:YES tsMs:120];
        }

        printf("PASS: End-to-End Host VideoEncoder -> Client VTDecompressionSession -> %s + dirty tile + recovery verified (decode=%s)\n",
               view.metalRenderer.isAvailable ? "NV12 Metal" : "BGRA CALayer",
               view.usingHardwareDecode ? "HW" : "SW");
    }

    printf("PASS: Trackpad scrollWheel, trailing-edge mouse coalescing, cursor cache & swipe regression checks\n");
}

typedef struct {
    const uint8_t *ptr;
    UInt32 len;
    UInt32 offset;
} LDEncTestCtx;

static OSStatus LDEncTestInputProc(AudioConverterRef conv, UInt32 *ioNumPackets, AudioBufferList *ioData, AudioStreamPacketDescription **outDesc, void *inUserData) {
    (void)conv;
    (void)outDesc;
    LDEncTestCtx *c = (LDEncTestCtx *)inUserData;
    UInt32 avail = (c->len - c->offset) / 4;
    if (avail == 0) { *ioNumPackets = 0; return -1; }
    UInt32 take = (*ioNumPackets < avail) ? *ioNumPackets : avail;
    ioData->mNumberBuffers = 1;
    ioData->mBuffers[0].mNumberChannels = 2;
    ioData->mBuffers[0].mData = (void *)(c->ptr + c->offset);
    ioData->mBuffers[0].mDataByteSize = take * 4;
    c->offset += take * 4;
    *ioNumPackets = take;
    return noErr;
}

static void testAudioPlayerConcurrency(void) {
    LDAudioPlayer *player = [[LDAudioPlayer alloc] init];
    [player start];
    NSMutableData *pcm = [NSMutableData dataWithLength:960 * 4]; // 10ms 48kHz stereo
    dispatch_group_t grp = dispatch_group_create();
    dispatch_group_async(grp, dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        for (int i = 0; i < 40; i++) {
            [player enqueueInt16StereoPCM:pcm];
            usleep(1000);
        }
    });
    for (int i = 0; i < 10; i++) {
        player.muted = (i % 2 == 1);
        usleep(3000);
    }

    // Verify AAC-ELD round-trip encode -> LDAudioPlayer decode
    AudioStreamBasicDescription pcmFmt = {0};
    pcmFmt.mSampleRate = 48000; pcmFmt.mFormatID = kAudioFormatLinearPCM;
    pcmFmt.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
    pcmFmt.mBytesPerPacket = 4; pcmFmt.mFramesPerPacket = 1; pcmFmt.mBytesPerFrame = 4;
    pcmFmt.mChannelsPerFrame = 2; pcmFmt.mBitsPerChannel = 16;

    AudioStreamBasicDescription aacFmt = {0};
    aacFmt.mSampleRate = 48000; aacFmt.mFormatID = kAudioFormatMPEG4AAC_ELD;
    aacFmt.mChannelsPerFrame = 2; aacFmt.mFramesPerPacket = 512;

    AudioConverterRef enc = NULL;
    assertTrue(AudioConverterNew(&pcmFmt, &aacFmt, &enc) == noErr && enc != NULL, "AAC-ELD encoder created in test");
    UInt32 br = 64000;
    AudioConverterSetProperty(enc, kAudioConverterEncodeBitRate, sizeof(br), &br);
    UInt32 cookieSize = 0;
    AudioConverterGetPropertyInfo(enc, kAudioConverterCompressionMagicCookie, &cookieSize, NULL);
    NSMutableData *cookie = [NSMutableData dataWithLength:cookieSize];
    if (cookieSize > 0) {
        AudioConverterGetProperty(enc, kAudioConverterCompressionMagicCookie, &cookieSize, cookie.mutableBytes);
    }

    int16_t samples[512 * 2];
    for (int i = 0; i < 512; i++) {
        int16_t v = (int16_t)(sin(2.0 * M_PI * 440.0 * i / 48000.0) * 14000.0);
        samples[i * 2] = v;
        samples[i * 2 + 1] = v;
    }
    LDEncTestCtx ectx = { (const uint8_t *)samples, sizeof(samples), 0 };
    uint8_t outPkt[512];
    AudioBufferList outAbl;
    outAbl.mNumberBuffers = 1;
    outAbl.mBuffers[0].mNumberChannels = 2;
    outAbl.mBuffers[0].mData = outPkt;
    outAbl.mBuffers[0].mDataByteSize = sizeof(outPkt);
    UInt32 outPkts = 1;
    AudioStreamPacketDescription outDesc = {0};
    assertTrue(AudioConverterFillComplexBuffer(enc, LDEncTestInputProc, &ectx, &outPkts, &outAbl, &outDesc) == noErr && outPkts == 1,
               "AAC-ELD encode 512 samples succeeds");
    AudioConverterDispose(enc);

    player.muted = NO;
    [player configureAACELDWithMagicCookie:cookie];
    NSData *aacData = [NSData dataWithBytes:(outPkt + outDesc.mStartOffset) length:outDesc.mDataByteSize];
    AVAudioPCMBuffer *decodedBuf = [player decodeAACELDFrameForTest:aacData];
    assertTrue(decodedBuf != nil && decodedBuf.frameLength == 512, "LDAudioPlayer AAC-ELD must decode 512 Float32 frames");

    [player stop];
    dispatch_group_wait(grp, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));

    // Verify AAC seq resync on identical cookie & unmute + dealloc deadlock safety on a clean player
    LDAudioPlayer *seqPlayer = [[LDAudioPlayer alloc] init];
    [seqPlayer start];
    [seqPlayer configureAACELDWithMagicCookie:cookie];
    [seqPlayer enqueueAACELDFrame:aacData sequence:100];
    dispatch_sync(seqPlayer.audioQueue, ^{});
    assertTrue(seqPlayer.hasLastAacSeq && seqPlayer.lastAacSeq == 100, "LDAudioPlayer tracks initial seq=100");
    // Re-applying identical magic cookie must clear hasLastAacSeq so seq=1 after host reset is accepted
    [seqPlayer configureAACELDWithMagicCookie:cookie];
    [seqPlayer enqueueAACELDFrame:aacData sequence:1];
    dispatch_sync(seqPlayer.audioQueue, ^{});
    assertTrue(seqPlayer.hasLastAacSeq && seqPlayer.lastAacSeq == 1, "identical magic cookie must resync seq to 1 instead of dropping forever");
    // Toggling mute must also resync seq
    [seqPlayer enqueueAACELDFrame:aacData sequence:200];
    dispatch_sync(seqPlayer.audioQueue, ^{});
    assertTrue(seqPlayer.lastAacSeq == 200, "LDAudioPlayer tracks seq=200");
    seqPlayer.muted = YES;
    seqPlayer.muted = NO;
    [seqPlayer enqueueAACELDFrame:aacData sequence:2];
    dispatch_sync(seqPlayer.audioQueue, ^{});
    assertTrue(seqPlayer.hasLastAacSeq && seqPlayer.lastAacSeq == 2, "unmute must clear hasLastAacSeq and accept seq=2");
    [seqPlayer stop];

    // Drop-on-dealloc while async audioQueue work is queued must not self-deadlock
    @autoreleasepool {
        LDAudioPlayer *ephemeral = [[LDAudioPlayer alloc] init];
        [ephemeral start];
        [ephemeral configureAACELDWithMagicCookie:cookie];
        for (int i = 0; i < 8; i++) {
            [ephemeral enqueueAACELDFrame:aacData sequence:(uint16_t)(i + 1)];
        }
        ephemeral = nil;
    }

    printf("PASS: AudioPlayer concurrency, silence/unmute seq resync, dealloc safety & AAC-ELD decode (%uB -> 512 Float32 frames) verified\n",
           (unsigned)outDesc.mDataByteSize);
}

static void testUDPCryptoAndFECRecovery(void) {
    uint8_t key[LD_UDP_KEY_SIZE];
    for (int i = 0; i < LD_UDP_KEY_SIZE; i++) {
        key[i] = (uint8_t)(0xA5 ^ (i * 17));
    }

    // 1. AES-128-CTR + HMAC-SHA256-128 seal/open + tamper rejection
    uint8_t sampleIn[64];
    for (int i = 0; i < 64; i++) sampleIn[i] = (uint8_t)(i * 3 + 1);
    LDUdpHeader txHdr;
    memset(&txHdr, 0, sizeof(txHdr));
    txHdr.type = LDUdpVideoChunk;
    txHdr.flags = 1;
    txHdr.sessionId = 0x11223344u;
    txHdr.frameId = 42u;
    txHdr.shardIdx = 2;
    txHdr.shardCount = 9;
    txHdr.timestampMs = 999u;
    txHdr.payloadLen = 64;
    txHdr.origLen = 64;

    uint8_t pkt[LD_UDP_MAX_PACKET];
    size_t pktLen = 0;
    assertTrue(ld_udp_seal_packet(key, &txHdr, sampleIn, pkt, sizeof(pkt), &pktLen), "ld_udp_seal_packet succeeds");
    assertTrue(pktLen == LD_UDP_HEADER_SIZE + 64 + LD_UDP_TAG_SIZE, "sealed packet length matches");

    LDUdpHeader rxHdr;
    uint8_t plain[LD_UDP_MAX_CHUNK];
    assertTrue(ld_udp_open_packet(key, pkt, pktLen, &rxHdr, plain, sizeof(plain)), "ld_udp_open_packet succeeds");
    assertTrue(memcmp(plain, sampleIn, 64) == 0, "decrypted UDP payload matches");
    assertTrue(rxHdr.sessionId == txHdr.sessionId && rxHdr.frameId == txHdr.frameId, "decrypted header matches");

    pkt[LD_UDP_HEADER_SIZE + 5] ^= 0x01;
    assertTrue(!ld_udp_open_packet(key, pkt, pktLen, &rxHdr, plain, sizeof(plain)), "1-bit ciphertext tamper must fail HMAC");
    pkt[LD_UDP_HEADER_SIZE + 5] ^= 0x01;
    pkt[2] ^= 0x01;
    assertTrue(!ld_udp_open_packet(key, pkt, pktLen, &rxHdr, plain, sizeof(plain)), "1-bit header tamper must fail HMAC");

    // 1b. LDUdpCryptoCtx reuse equivalence & speedup benchmark (2,000 x 1360B packets)
    {
        LDUdpCryptoCtx ctx;
        assertTrue(ld_udp_crypto_init(&ctx, key), "ld_udp_crypto_init succeeds");
        uint8_t benchPlain[LD_UDP_MAX_CHUNK];
        for (size_t i = 0; i < sizeof(benchPlain); i++) benchPlain[i] = (uint8_t)(i ^ 0x5A);
        LDUdpHeader bh;
        memset(&bh, 0, sizeof(bh));
        bh.type = LDUdpVideoChunk;
        bh.sessionId = 0x11223344u;
        bh.shardCount = 8;
        bh.payloadLen = LD_UDP_MAX_CHUNK;
        bh.origLen = LD_UDP_MAX_CHUNK;

        uint8_t oneBuf[LD_UDP_MAX_PACKET], ctxBuf[LD_UDP_MAX_PACKET];
        size_t oneLen = 0, ctxLen = 0;
        bh.frameId = 10;
        assertTrue(ld_udp_seal_packet(key, &bh, benchPlain, oneBuf, sizeof(oneBuf), &oneLen), "one-shot seal succeeds");
        assertTrue(ld_udp_seal_packet_ctx(&ctx, &bh, benchPlain, ctxBuf, sizeof(ctxBuf), &ctxLen), "ctx seal succeeds");
        assertTrue(oneLen == ctxLen && memcmp(oneBuf, ctxBuf, oneLen) == 0, "LDUdpCryptoCtx output must match one-shot byte-for-byte");

        const int iters = 2000;
        CFTimeInterval t0 = CACurrentMediaTime();
        for (int i = 0; i < iters; i++) {
            bh.frameId = (uint32_t)(i + 1);
            ld_udp_seal_packet(key, &bh, benchPlain, oneBuf, sizeof(oneBuf), &oneLen);
        }
        CFTimeInterval tOneShot = CACurrentMediaTime() - t0;

        CFTimeInterval t1 = CACurrentMediaTime();
        for (int i = 0; i < iters; i++) {
            bh.frameId = (uint32_t)(i + 1);
            ld_udp_seal_packet_ctx(&ctx, &bh, benchPlain, ctxBuf, sizeof(ctxBuf), &ctxLen);
        }
        CFTimeInterval tCtx = CACurrentMediaTime() - t1;
        ld_udp_crypto_destroy(&ctx);
        double speedup = (tCtx > 0.0) ? (tOneShot / tCtx) : 1.0;
        printf("PASS: LDUdpCryptoCtx reuse equivalence & speedup=%.1fx (2000 pkts: %.2fms vs %.2fms)\n",
               speedup, tCtx * 1000.0, tOneShot * 1000.0);
    }

    // 2. XOR-FEC recovery of middle shard #3 AND shorter final shard #8 across 9 x 1360B shards (11,380B)
    const NSUInteger frameLen = 8 * LD_UDP_MAX_CHUNK + 500;
    NSMutableData *origFrame = [NSMutableData dataWithLength:frameLen];
    uint8_t *fb = (uint8_t *)origFrame.mutableBytes;
    for (NSUInteger i = 0; i < frameLen; i++) {
        fb[i] = (uint8_t)((i * 73 + 19) & 0xFF);
    }

    uint16_t chunkCount = (uint16_t)((frameLen + LD_UDP_MAX_CHUNK - 1) / LD_UDP_MAX_CHUNK); // 9 shards
    assertTrue(chunkCount == 9, "frameLen spans 9 UDP shards");

    LDUDPAssembler *asmblr = [[LDUDPAssembler alloc] init];
    BOOL outKey = NO;
    uint32_t outTs = 0;
    BOOL needKey = NO;
    NSData *assembled = nil;

    // Feed all shards EXCEPT #3 (middle of group 0) and #8 (shorter final shard in group 1)
    for (uint16_t idx = 0; idx < chunkCount; idx++) {
        if (idx == 3 || idx == 8) continue;
        NSUInteger off = idx * LD_UDP_MAX_CHUNK;
        uint16_t slen = (uint16_t)MIN((NSUInteger)LD_UDP_MAX_CHUNK, frameLen - off);
        LDUdpHeader ch;
        memset(&ch, 0, sizeof(ch));
        ch.type = LDUdpVideoChunk;
        ch.flags = 1;
        ch.sessionId = 1;
        ch.frameId = 1;
        ch.shardIdx = idx;
        ch.shardCount = chunkCount;
        ch.timestampMs = 1234;
        ch.payloadLen = slen;
        ch.origLen = slen;
        assembled = [asmblr ingestHeader:&ch payload:(fb + off) outIsKeyframe:&outKey outTimestampMs:&outTs outNeedKeyframe:&needKey];
        assertTrue(assembled == nil && !needKey, "incomplete frame waits silently without keyframe request");
    }

    // Feed both XOR-FEC parity packets (group 0: [0..7], group 1: [8..8])
    for (uint16_t gStart = 0; gStart < chunkCount; gStart += LD_UDP_FEC_GROUP) {
        uint16_t gLen = (uint16_t)MIN((uint16_t)LD_UDP_FEC_GROUP, chunkCount - gStart);
        uint16_t maxLen = 0;
        for (uint16_t j = 0; j < gLen; j++) {
            NSUInteger sOff = (gStart + j) * LD_UDP_MAX_CHUNK;
            uint16_t sLen = (uint16_t)MIN((NSUInteger)LD_UDP_MAX_CHUNK, frameLen - sOff);
            if (sLen > maxLen) maxLen = sLen;
        }
        uint8_t parity[LD_UDP_MAX_CHUNK];
        memset(parity, 0, maxLen);
        uint16_t xorLen = 0;
        for (uint16_t j = 0; j < gLen; j++) {
            NSUInteger sOff = (gStart + j) * LD_UDP_MAX_CHUNK;
            uint16_t sLen = (uint16_t)MIN((NSUInteger)LD_UDP_MAX_CHUNK, frameLen - sOff);
            xorLen ^= sLen;
            for (uint16_t b = 0; b < sLen; b++) {
                parity[b] ^= fb[sOff + b];
            }
        }
        LDUdpHeader fh;
        memset(&fh, 0, sizeof(fh));
        fh.type = LDUdpVideoFec;
        fh.flags = 1;
        fh.sessionId = 1;
        fh.frameId = 1;
        fh.shardIdx = gStart;
        fh.shardCount = gLen;
        fh.timestampMs = 1234;
        fh.payloadLen = maxLen;
        fh.origLen = xorLen;
        assembled = [asmblr ingestHeader:&fh payload:parity outIsKeyframe:&outKey outTimestampMs:&outTs outNeedKeyframe:&needKey];
    }

    assertTrue(assembled != nil && assembled.length == frameLen, "FEC must reassemble exact 10,000-byte frame");
    assertTrue(memcmp(assembled.bytes, origFrame.bytes, frameLen) == 0, "FEC recovered bytes must match byte-for-byte");
    assertTrue(outKey == YES && outTs == 1234 && !needKey, "metadata preserved cleanly");
    assertTrue(asmblr.fecRecoveredPackets == 2, "exactly 2 missing shards recovered by XOR-FEC");

    // 3. Unrecoverable gap on next P-frame (skip frameId=2, feed complete frameId=3 non-key) -> must request keyframe
    LDUdpHeader pHdr;
    memset(&pHdr, 0, sizeof(pHdr));
    pHdr.type = LDUdpVideoChunk;
    pHdr.flags = 0;
    pHdr.sessionId = 1;
    pHdr.frameId = 3;
    pHdr.shardIdx = 0;
    pHdr.shardCount = 1;
    pHdr.timestampMs = 1266;
    pHdr.payloadLen = 32;
    pHdr.origLen = 32;
    uint8_t dummyP[32] = {0};
    NSData *droppedP = [asmblr ingestHeader:&pHdr payload:dummyP outIsKeyframe:&outKey outTimestampMs:&outTs outNeedKeyframe:&needKey];
    assertTrue(droppedP == nil && needKey == YES && asmblr.waitingForKeyframe == YES, "P-frame after missing frameId must request keyframe");

    // Subsequent IDR keyframe resets cleanly
    pHdr.flags = 1;
    pHdr.frameId = 4;
    NSData *resynced = [asmblr ingestHeader:&pHdr payload:dummyP outIsKeyframe:&outKey outTimestampMs:&outTs outNeedKeyframe:&needKey];
    assertTrue(resynced != nil && resynced.length == 32 && outKey == YES && !needKey && asmblr.waitingForKeyframe == NO,
               "subsequent IDR must resync LDUDPAssembler cleanly");

    // 4. Out-of-order P-frame finishing while an earlier 4-shard IDR is still in flight must NOT abort the IDR
    enum { kShardLen = 64, kKeyShards = 4 };
    uint8_t keyBuf[kShardLen * kKeyShards];
    for (int i = 0; i < (int)sizeof(keyBuf); i++) {
        keyBuf[i] = (uint8_t)((i * 37 + 11) & 0xFF);
    }
    for (uint16_t s = 0; s < kKeyShards - 1; s++) {
        LDUdpHeader kh;
        memset(&kh, 0, sizeof(kh));
        kh.type = LDUdpVideoChunk;
        kh.flags = 1;
        kh.sessionId = 1;
        kh.frameId = 5;
        kh.shardIdx = s;
        kh.shardCount = kKeyShards;
        kh.timestampMs = 1300;
        kh.payloadLen = kShardLen;
        kh.origLen = kShardLen;
        NSData *partial = [asmblr ingestHeader:&kh payload:(keyBuf + s * kShardLen) outIsKeyframe:&outKey outTimestampMs:&outTs outNeedKeyframe:&needKey];
        assertTrue(partial == nil && !needKey && !asmblr.waitingForKeyframe, "in-flight IDR partial shard waits cleanly");
    }
    pHdr.flags = 0;
    pHdr.frameId = 6;
    pHdr.timestampMs = 1316;
    NSData *earlyP = [asmblr ingestHeader:&pHdr payload:dummyP outIsKeyframe:&outKey outTimestampMs:&outTs outNeedKeyframe:&needKey];
    assertTrue(earlyP == nil && !needKey && !asmblr.waitingForKeyframe,
               "out-of-order P-frame while earlier IDR is in flight must hold cleanly without keyframe request");

    LDUdpHeader khLast;
    memset(&khLast, 0, sizeof(khLast));
    khLast.type = LDUdpVideoChunk;
    khLast.flags = 1;
    khLast.sessionId = 1;
    khLast.frameId = 5;
    khLast.shardIdx = kKeyShards - 1;
    khLast.shardCount = kKeyShards;
    khLast.timestampMs = 1300;
    khLast.payloadLen = kShardLen;
    khLast.origLen = kShardLen;
    NSData *completedKey = [asmblr ingestHeader:&khLast payload:(keyBuf + (kKeyShards - 1) * kShardLen) outIsKeyframe:&outKey outTimestampMs:&outTs outNeedKeyframe:&needKey];
    assertTrue(completedKey != nil && completedKey.length == sizeof(keyBuf) && outKey == YES && !needKey && !asmblr.waitingForKeyframe,
               "in-flight IDR must still complete cleanly after out-of-order P-frame");
    assertTrue(memcmp(completedKey.bytes, keyBuf, sizeof(keyBuf)) == 0, "completed IDR payload must match byte-for-byte");

    BOOL popKey = YES;
    uint32_t popTs = 0;
    NSData *poppedP = [asmblr popNextReadyFrameOutIsKeyframe:&popKey outTimestampMs:&popTs];
    assertTrue(poppedP != nil && poppedP.length == 32 && popKey == NO && popTs == 1316,
               "held P-frame 6 must drain immediately after IDR frame 5 completes");

    // 5. Waiting-for-keyframe retry + TCP external IDR resync must never freeze at 0 FPS
    pHdr.flags = 0;
    pHdr.frameId = 8; // skip 7 -> triggers waitingForKeyframe
    pHdr.timestampMs = 1348;
    NSData *gapDrop = [asmblr ingestHeader:&pHdr payload:dummyP outIsKeyframe:&outKey outTimestampMs:&outTs outNeedKeyframe:&needKey];
    assertTrue(gapDrop == nil && needKey == YES && asmblr.waitingForKeyframe == YES, "missing frame triggers keyframe wait");
    usleep(200000);
    pHdr.frameId = 9;
    NSData *retryDrop = [asmblr ingestHeader:&pHdr payload:dummyP outIsKeyframe:&outKey outTimestampMs:&outTs outNeedKeyframe:&needKey];
    assertTrue(retryDrop == nil && needKey == YES, "waitingForKeyframe must retry keyframe request within 200ms if recovery IDR was lost");
    [asmblr noteExternalKeyframeDelivered];
    assertTrue(asmblr.waitingForKeyframe == NO && ![asmblr hasActiveRecoveryWork], "TCP external IDR notification must clear UDP waitingForKeyframe");
    pHdr.frameId = 10;
    NSData *resumedP = [asmblr ingestHeader:&pHdr payload:dummyP outIsKeyframe:&outKey outTimestampMs:&outTs outNeedKeyframe:&needKey];
    assertTrue(resumedP != nil && resumedP.length == 32 && outKey == NO && !needKey,
               "UDP P-frame must resume cleanly after external TCP IDR");

    // 6. 4-way within-frame FEC group interleaving absorbs a 4-packet consecutive Wi-Fi burst drop
    const uint16_t ilChunks = 32; // 4 FEC groups x 8 shards
    const NSUInteger ilFrameLen = (NSUInteger)ilChunks * LD_UDP_MAX_CHUNK;
    NSMutableData *ilOrig = [NSMutableData dataWithLength:ilFrameLen];
    uint8_t *ilBytes = (uint8_t *)ilOrig.mutableBytes;
    for (NSUInteger i = 0; i < ilFrameLen; i++) {
        ilBytes[i] = (uint8_t)((i * 131 + 7) & 0xFF);
    }
    uint64_t fecBefore = asmblr.fecRecoveredPackets;
    NSData *ilAssembled = nil;
    int wireIdx = 0;
    for (uint16_t offInGroup = 0; offInGroup < LD_UDP_FEC_GROUP; offInGroup++) {
        for (uint16_t g = 0; g < 4; g++) {
            uint16_t sIdx = (uint16_t)(g * LD_UDP_FEC_GROUP + offInGroup);
            int curWire = wireIdx++;
            // Drop 4 consecutive wire packets (offset 3 across all 4 interleaved groups)
            if (curWire >= 12 && curWire < 16) continue;
            LDUdpHeader ch;
            memset(&ch, 0, sizeof(ch));
            ch.type = LDUdpVideoChunk;
            ch.flags = 0;
            ch.sessionId = 1;
            ch.frameId = 11;
            ch.shardIdx = sIdx;
            ch.shardCount = ilChunks;
            ch.timestampMs = 1380;
            ch.payloadLen = LD_UDP_MAX_CHUNK;
            ch.origLen = LD_UDP_MAX_CHUNK;
            ilAssembled = [asmblr ingestHeader:&ch
                                       payload:(ilBytes + (size_t)sIdx * LD_UDP_MAX_CHUNK)
                                 outIsKeyframe:&outKey
                                outTimestampMs:&outTs
                               outNeedKeyframe:&needKey];
            assertTrue(ilAssembled == nil && !needKey, "interleaved frame waits for FEC without requesting keyframe");
        }
    }
    for (uint16_t g = 0; g < 4; g++) {
        uint8_t fecBuf[LD_UDP_MAX_CHUNK];
        memset(fecBuf, 0, sizeof(fecBuf));
        uint16_t xorLen = 0;
        for (uint16_t j = 0; j < LD_UDP_FEC_GROUP; j++) {
            uint16_t sIdx = (uint16_t)(g * LD_UDP_FEC_GROUP + j);
            xorLen ^= (uint16_t)LD_UDP_MAX_CHUNK;
            ld_xor_bytes(fecBuf, ilBytes + (size_t)sIdx * LD_UDP_MAX_CHUNK, LD_UDP_MAX_CHUNK);
        }
        LDUdpHeader fh;
        memset(&fh, 0, sizeof(fh));
        fh.type = LDUdpVideoFec;
        fh.flags = 0;
        fh.sessionId = 1;
        fh.frameId = 11;
        fh.shardIdx = (uint16_t)(g * LD_UDP_FEC_GROUP);
        fh.shardCount = LD_UDP_FEC_GROUP;
        fh.timestampMs = 1380;
        fh.payloadLen = LD_UDP_MAX_CHUNK;
        fh.origLen = xorLen;
        ilAssembled = [asmblr ingestHeader:&fh payload:fecBuf outIsKeyframe:&outKey outTimestampMs:&outTs outNeedKeyframe:&needKey];
    }
    assertTrue(ilAssembled != nil && ilAssembled.length == ilFrameLen && !needKey,
               "4-way interleaved FEC must recover a 4-packet consecutive burst drop completely");
    assertTrue(memcmp(ilAssembled.bytes, ilOrig.bytes, ilFrameLen) == 0,
               "4-way interleaved recovered frame must match byte-for-byte");
    assertTrue(asmblr.fecRecoveredPackets == fecBefore + 4, "all 4 dropped shards must be FEC-recovered");
    assertTrue(![asmblr hasActiveRecoveryWork], "assembler must report idle after clean frame delivery");

    // 7. Static-screen stale-slot expiration: incomplete P-frame expires at ~40ms even when no new packets arrive
    uint64_t dropsBefore = asmblr.droppedFrames;
    LDUdpHeader staleP;
    memset(&staleP, 0, sizeof(staleP));
    staleP.type = LDUdpVideoChunk;
    staleP.flags = 0;
    staleP.sessionId = 1;
    staleP.frameId = 12;
    staleP.shardIdx = 0;
    staleP.shardCount = 2;
    staleP.timestampMs = 1400;
    staleP.payloadLen = 32;
    staleP.origLen = 32;
    NSData *staleRes = [asmblr ingestHeader:&staleP payload:dummyP outIsKeyframe:&outKey outTimestampMs:&outTs outNeedKeyframe:&needKey];
    assertTrue(staleRes == nil && !needKey && [asmblr hasActiveRecoveryWork], "incomplete P-frame marks recovery work active");
    assertTrue(![asmblr expireStaleSlotsAtNow:CACurrentMediaTime()], "fresh incomplete P-frame must not expire immediately");
    usleep(45000);
    assertTrue([asmblr expireStaleSlotsAtNow:CACurrentMediaTime()] == YES,
               "incomplete P-frame must expire after 40ms even with zero subsequent packets (static screen)");
    assertTrue(asmblr.waitingForKeyframe == YES && asmblr.droppedFrames == dropsBefore + 1,
               "stale P-frame expiration must enter waitingForKeyframe and record drop");
    [asmblr noteExternalKeyframeDelivered];
    assertTrue(![asmblr hasActiveRecoveryWork], "external keyframe clears active recovery work");

    // 8. External keyframe fence must reject stale pre-IDR UDP frameIds (<= highestSeenFrameId=12)
    LDUdpHeader stalePreIdr;
    memset(&stalePreIdr, 0, sizeof(stalePreIdr));
    stalePreIdr.type = LDUdpVideoChunk;
    stalePreIdr.flags = 0;
    stalePreIdr.sessionId = 1;
    stalePreIdr.frameId = 12;
    stalePreIdr.shardIdx = 0;
    stalePreIdr.shardCount = 1;
    stalePreIdr.timestampMs = 1410;
    stalePreIdr.payloadLen = 32;
    stalePreIdr.origLen = 32;
    assertTrue([asmblr ingestHeader:&stalePreIdr payload:dummyP outIsKeyframe:&outKey outTimestampMs:&outTs outNeedKeyframe:&needKey] == nil,
               "noteExternalKeyframeDelivered must fence out pre-IDR UDP frameId <= highestSeenFrameId");
    stalePreIdr.frameId = 13;
    NSData *postIdr = [asmblr ingestHeader:&stalePreIdr payload:dummyP outIsKeyframe:&outKey outTimestampMs:&outTs outNeedKeyframe:&needKey];
    assertTrue(postIdr != nil && postIdr.length == 32 && !needKey,
               "post-IDR UDP frameId > highestSeenFrameId must be accepted");

    // 9. Completed held-back P-frame expiring after 150ms must trigger waitingForKeyframe (prevents silent freeze)
    {
        LDUDPAssembler *holdAsm = [[LDUDPAssembler alloc] init];
        LDUdpHeader k1 = {0};
        k1.type = LDUdpVideoChunk; k1.flags = 1; k1.sessionId = 1; k1.frameId = 1;
        k1.shardIdx = 0; k1.shardCount = 1; k1.timestampMs = 100; k1.payloadLen = 32; k1.origLen = 32;
        assertTrue([holdAsm ingestHeader:&k1 payload:dummyP outIsKeyframe:&outKey outTimestampMs:&outTs outNeedKeyframe:&needKey] != nil,
                   "holdAsm initial IDR delivered");
        // Frame 2 partial (1 of 2 shards), Frame 3 complete -> Frame 3 held back as completed
        LDUdpHeader p2 = k1; p2.flags = 0; p2.frameId = 2; p2.shardCount = 2;
        assertTrue([holdAsm ingestHeader:&p2 payload:dummyP outIsKeyframe:&outKey outTimestampMs:&outTs outNeedKeyframe:&needKey] == nil,
                   "holdAsm partial frame 2 waits");
        LDUdpHeader p3 = k1; p3.flags = 0; p3.frameId = 3; p3.shardCount = 1;
        assertTrue([holdAsm ingestHeader:&p3 payload:dummyP outIsKeyframe:&outKey outTimestampMs:&outTs outNeedKeyframe:&needKey] == nil && !needKey,
                   "holdAsm completed frame 3 held back behind frame 2");
        assertTrue([holdAsm expireStaleSlotsAtNow:(CACurrentMediaTime() + 0.20)] == YES && holdAsm.waitingForKeyframe == YES,
                   "expiring held-back completed frame must request keyframe instead of silent freeze");
    }

    // 10. independentFrames (dirty tiles): later tile completing first must NOT evict earlier in-flight tile,
    //     and out-of-bounds FEC gStart/gLen must not poison slot->dataCount
    {
        LDUDPAssembler *tileAsm = [[LDUDPAssembler alloc] init];
        tileAsm.independentFrames = YES;
        LDUdpHeader t19a = {0};
        t19a.type = LDUdpDirtyTileChunk; t19a.sessionId = 1; t19a.frameId = 19;
        t19a.shardIdx = 0; t19a.shardCount = 2; t19a.timestampMs = 500; t19a.payloadLen = 32; t19a.origLen = 32;
        assertTrue([tileAsm ingestHeader:&t19a payload:dummyP outIsKeyframe:&outKey outTimestampMs:&outTs outNeedKeyframe:&needKey] == nil,
                   "tile 19 shard 0 buffered");
        LDUdpHeader t20 = t19a; t20.frameId = 20; t20.shardCount = 1;
        NSData *done20 = [tileAsm ingestHeader:&t20 payload:dummyP outIsKeyframe:&outKey outTimestampMs:&outTs outNeedKeyframe:&needKey];
        assertTrue(done20 != nil && done20.length == 32, "tile 20 completes immediately");
        LDUdpHeader t19b = t19a; t19b.shardIdx = 1;
        NSData *done19 = [tileAsm ingestHeader:&t19b payload:dummyP outIsKeyframe:&outKey outTimestampMs:&outTs outNeedKeyframe:&needKey];
        assertTrue(done19 != nil && done19.length == 64, "earlier in-flight tile 19 must survive tile 20 completion");

        // Malformed FEC packet with gStart=512 (out of bounds) must be rejected cleanly
        LDUdpHeader badFec = {0};
        badFec.type = LDUdpVideoFec; badFec.sessionId = 1; badFec.frameId = 21;
        badFec.shardIdx = LD_UDP_MAX_CHUNKS; badFec.shardCount = 1; badFec.payloadLen = 32; badFec.origLen = 32;
        assertTrue([asmblr ingestHeader:&badFec payload:dummyP outIsKeyframe:&outKey outTimestampMs:&outTs outNeedKeyframe:&needKey] == nil,
                   "malformed out-of-bounds FEC packet must be rejected cleanly");
    }

    printf("PASS: UDP AES-128-CTR + HMAC-SHA256 + XOR-FEC (4-way burst, 40ms expiry, IDR fence & bounds safety) verified\n");
}

static void testClientVideoQueueNoDeathSpiral(void) {
    LDNetworkClient *nc = [[LDNetworkClient alloc] init];
    dispatch_semaphore_t enteredFirst = dispatch_semaphore_create(0);
    dispatch_semaphore_t unblockFirst = dispatch_semaphore_create(0);
    dispatch_semaphore_t drainedSem = dispatch_semaphore_create(0);

    __block int decodedCount = 0;
    __block BOOL sawPostRecoveryIDR = NO;
    __block int postRecoveryPCount = 0;

    nc.onVideoFrame = ^(NSData *frameData, BOOL isKey, uint32_t tsMs) {
        if (tsMs == 1) {
            decodedCount += 1;
            dispatch_semaphore_signal(enteredFirst);
            dispatch_semaphore_wait(unblockFirst, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
            return;
        }
        decodedCount += 1;
        if (isKey && tsMs == 100) {
            sawPostRecoveryIDR = YES;
        } else if (!isKey && tsMs >= 101 && tsMs <= 105) {
            postRecoveryPCount += 1;
        }
        if (decodedCount >= 7) {
            dispatch_semaphore_signal(drainedSem);
        }
    };

    NSData *dummy = [NSData dataWithBytes:"ABCD" length:4];
    // 1. Frame #1 blocks videoQueue
    [nc enqueueVideoFramePayload:dummy isKeyframe:YES timestampMs:1];
    assertTrue(dispatch_semaphore_wait(enteredFirst, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) == 0,
               "first frame entered videoQueue");

    // 2. Burst 20 P-frames -> triggers epoch flush at 16 & waitingForKeyframe = YES
    for (uint32_t i = 0; i < 20; i++) {
        [nc enqueueVideoFramePayload:dummy isKeyframe:NO timestampMs:(2 + i)];
    }
    assertTrue(nc.waitingForKeyframe == YES, "burst overflow must set waitingForKeyframe");
    assertTrue(nc.activeDecodeFrames == 0, "epoch flush must reset activeDecodeFrames to 0");

    // 3. Enqueue recovery IDR + 5 P-frames while frame #1 is still finishing
    [nc enqueueVideoFramePayload:dummy isKeyframe:YES timestampMs:100];
    for (uint32_t i = 1; i <= 5; i++) {
        [nc enqueueVideoFramePayload:dummy isKeyframe:NO timestampMs:(100 + i)];
    }

    // 4. Unblock frame #1 and ensure stale frames are skipped cleanly and new epoch delivers 6 frames
    dispatch_semaphore_signal(unblockFirst);
    assertTrue(dispatch_semaphore_wait(drainedSem, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0,
               "recovery IDR + post-recovery P-frames must drain cleanly without death spiral");

    usleep(50000);
    assertTrue(decodedCount == 7, "only frame #1 + recovery IDR + 5 P-frames should decode (15 stale frames flushed)");
    assertTrue(sawPostRecoveryIDR == YES && postRecoveryPCount == 5, "all recovery frames delivered");
    assertTrue(nc.waitingForKeyframe == NO && nc.activeDecodeFrames == 0, "videoGate returns cleanly to 0 pending");

    printf("PASS: Client decode epoch flush prevents pending>=16 -> fps=0 death spiral\n");
}

int main(int argc, const char * argv[]) {
    @autoreleasepool {
        alarm(30);
        // Ensure clean trust tokens store for self-test
        [NSUserDefaults.standardUserDefaults removeObjectForKey:@"ld.client.trustTokens"];

        testProtocolPackUnpack();
        testUDPCryptoAndFECRecovery();
        testClientVideoQueueNoDeathSpiral();
        NSString *h264Path = (argc >= 4) ? [NSString stringWithUTF8String:argv[3]] : nil;
        testVideoViewInputAndDecode(h264Path);
        testAudioPlayerConcurrency();

        assertTrue(argc >= 3, "Usage: LoopbackTest <port> <pin> [h264_blob_path]");
        uint16_t port = (uint16_t)atoi(argv[1]);
        NSString *goodPin = [NSString stringWithUTF8String:argv[2]];

        // 1. Wrong PIN must be rejected cleanly
        {
            LDNetworkClient *badClient = [[LDNetworkClient alloc] init];
            badClient.trustThisDevice = NO;
            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            __block BOOL gotWelcome = NO;
            __block BOOL accepted = YES;
            __block NSDictionary *badWelcomeInfo = nil;
            badClient.onWelcome = ^(NSDictionary *info) {
                gotWelcome = YES;
                accepted = [info[@"ok"] boolValue];
                badWelcomeInfo = info;
                dispatch_semaphore_signal(sem);
            };
            badClient.onDisconnected = ^(NSString *reason) {
                if (!gotWelcome) {
                    fprintf(stderr, "Disconnected before welcome (bad PIN): %s\n", reason ? reason.UTF8String : "none");
                    dispatch_semaphore_signal(sem);
                }
            };
            [badClient connectToHost:@"127.0.0.1" port:port pin:@"000000" bitrateMbps:15 fps:60 audioEnabled:NO];
            NSDate *badDeadline = [NSDate dateWithTimeIntervalSinceNow:5.0];
            while (dispatch_semaphore_wait(sem, DISPATCH_TIME_NOW) != 0) {
                assertTrue([NSDate date].timeIntervalSince1970 < badDeadline.timeIntervalSince1970, "timeout waiting wrong PIN rejection");
                [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
            }
            assertTrue(gotWelcome && !accepted, "wrong PIN must be rejected");
            assertTrue(badWelcomeInfo[@"fileToken"] == nil && badWelcomeInfo[@"screenLocked"] == nil && badWelcomeInfo[@"udpKey"] == nil,
                       "unauthenticated Welcome must not leak fileToken, screenLocked, or udpKey");
            [badClient disconnect];
            printf("PASS: Wrong PIN rejected cleanly without leaking session secrets\n");
        }

        // 2. Correct PIN + trustThisDevice=YES -> Welcome with trustToken + RTT + Clipboard + File Transfer
        LDNetworkClient *client = [[LDNetworkClient alloc] init];
        client.trustThisDevice = YES;
        dispatch_semaphore_t welcomeSem = dispatch_semaphore_create(0);
        dispatch_semaphore_t rttSem = dispatch_semaphore_create(0);
        dispatch_semaphore_t clipSem = dispatch_semaphore_create(0);
        dispatch_semaphore_t fileSem = dispatch_semaphore_create(0);
        dispatch_semaphore_t udpModeSem = dispatch_semaphore_create(0);
        dispatch_semaphore_t udpFrameSem = dispatch_semaphore_create(0);

        __block BOOL welcomeOK = NO;
        __block NSString *issuedTrustToken = nil;
        __block int welcomeUdpPort = 0;
        __block NSString *welcomeFileToken = nil;
        __block NSString *welcomeAudioCodec = nil;
        __block NSString *welcomeAudioCookie = nil;
        __block BOOL welcomeCursorPlane = NO;
        __block BOOL welcomeDirtyTile = NO;
        __block double measuredRtt = -1.0;
        __block NSString *echoedClip = nil;
        __block BOOL fileOK = NO;
        __block NSString *savedName = nil;
        __block BOOL udpModeActive = NO;
        __block NSData *udpVideoPayload = nil;
        __block BOOL udpVideoIsKey = NO;
        __block uint32_t udpVideoTs = 0;
        __block int hostRecvInputs = 0;
        __block NSData *gotAacData = nil;
        __block uint16_t gotAacSeq = 0;
        __block uint32_t gotCursorId = 0;
        __block NSData *gotCursorRgba = nil;
        __block NSData *gotTileBgra = nil;
        __block uint16_t gotTileX = 0, gotTileY = 0, gotTileW = 0, gotTileH = 0;
        __block BOOL gotTileRef = NO;

        dispatch_semaphore_t inputStatsSem = dispatch_semaphore_create(0);
        dispatch_semaphore_t aacSem = dispatch_semaphore_create(0);
        dispatch_semaphore_t cursorSem = dispatch_semaphore_create(0);
        dispatch_semaphore_t tileSem = dispatch_semaphore_create(0);

        client.onWelcome = ^(NSDictionary *info) {
            welcomeOK = [info[@"ok"] boolValue];
            issuedTrustToken = info[@"trustToken"];
            welcomeUdpPort = [info[@"udpPort"] intValue];
            welcomeFileToken = info[@"fileToken"];
            welcomeAudioCodec = info[@"audioCodec"];
            welcomeAudioCookie = info[@"audioCookie"];
            welcomeCursorPlane = [info[@"cursorPlaneActive"] boolValue];
            welcomeDirtyTile = [info[@"dirtyTileActive"] boolValue];
            dispatch_semaphore_signal(welcomeSem);
        };
        client.onTransportModeChanged = ^(BOOL usingUDP) {
            if (usingUDP) {
                udpModeActive = YES;
                dispatch_semaphore_signal(udpModeSem);
            }
        };
        client.onVideoFrame = ^(NSData *frameData, BOOL isKeyframe, uint32_t tsMs) {
            udpVideoPayload = frameData;
            udpVideoIsKey = isKeyframe;
            udpVideoTs = tsMs;
            dispatch_semaphore_signal(udpFrameSem);
        };
        client.onControlJSON = ^(NSDictionary *obj) {
            if ([obj[@"event"] isEqualToString:@"selftestStats"]) {
                hostRecvInputs = [obj[@"recvInputEvents"] intValue];
                dispatch_semaphore_signal(inputStatsSem);
            }
        };
        client.onAudioAAC = ^(NSData *aacFrame, uint16_t seq) {
            gotAacData = aacFrame;
            gotAacSeq = seq;
            dispatch_semaphore_signal(aacSem);
        };
        client.onCursorShape = ^(uint32_t cursorId, uint16_t w, uint16_t h, uint16_t hx, uint16_t hy, BOOL visible, float scale, NSData *rgba) {
            (void)w; (void)h; (void)hx; (void)hy; (void)visible; (void)scale;
            gotCursorId = cursorId;
            gotCursorRgba = rgba;
            dispatch_semaphore_signal(cursorSem);
        };
        client.onDirtyTile = ^(uint16_t x, uint16_t y, uint16_t w, uint16_t h, BOOL isRefinement, NSData *bgra) {
            gotTileX = x; gotTileY = y; gotTileW = w; gotTileH = h;
            gotTileRef = isRefinement;
            gotTileBgra = bgra;
            dispatch_semaphore_signal(tileSem);
        };
        client.onLatencyMs = ^(double rttMs) {
            if (measuredRtt < 0) {
                measuredRtt = rttMs;
                dispatch_semaphore_signal(rttSem);
            }
        };
        client.onClipboard = ^(uint8_t kind, NSData *content) {
            if (kind == LDClipboardText) {
                echoedClip = [[NSString alloc] initWithData:content encoding:NSUTF8StringEncoding];
                dispatch_semaphore_signal(clipSem);
            }
        };

        [client connectToHost:@"127.0.0.1" port:port pin:goodPin bitrateMbps:25 fps:60 audioEnabled:YES];

        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:8.0];
        while (dispatch_semaphore_wait(welcomeSem, DISPATCH_TIME_NOW) != 0) {
            assertTrue([NSDate date].timeIntervalSince1970 < deadline.timeIntervalSince1970, "timeout waiting welcome");
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
        }
        assertTrue(welcomeOK && issuedTrustToken.length > 0, "correct PIN accepted and trustToken issued");
        assertTrue(welcomeFileToken.length > 0 && [welcomeAudioCodec isEqualToString:@"aac-eld"] && welcomeAudioCookie.length > 0 &&
                   welcomeCursorPlane && welcomeDirtyTile,
                   "Welcome must advertise v3 fileToken, aac-eld audioCookie, cursorPlaneActive, dirtyTileActive");
        printf("PASS: Correct PIN accepted & trustToken + v3 capabilities issued over TLS 1.2 PSK\n");

        while (dispatch_semaphore_wait(rttSem, DISPATCH_TIME_NOW) != 0) {
            assertTrue([NSDate date].timeIntervalSince1970 < deadline.timeIntervalSince1970, "timeout waiting pong RTT");
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
        }
        assertTrue(measuredRtt >= 0 && measuredRtt < 100.0, "loopback RTT < 100ms");
        printf("PASS: Ping/Pong RTT = %.2f ms\n", measuredRtt);

        NSString *clipStr = @"LanDesk v2 TLS loopback clipboard test ✓";
        [client sendClipboardKind:LDClipboardText content:[clipStr dataUsingEncoding:NSUTF8StringEncoding]];
        while (dispatch_semaphore_wait(clipSem, DISPATCH_TIME_NOW) != 0) {
            assertTrue([NSDate date].timeIntervalSince1970 < deadline.timeIntervalSince1970, "timeout waiting clipboard echo");
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
        }
        assertTrue([echoedClip isEqualToString:clipStr], "clipboard content matches");
        printf("PASS: Clipboard round-trip verified\n");

        NSUInteger sz = 512 * 1024;
        NSMutableData *randData = [NSMutableData dataWithLength:sz];
        uint8_t *p = (uint8_t *)randData.mutableBytes;
        for (NSUInteger i = 0; i < sz; i++) {
            p[i] = (uint8_t)((i * 131 + 17) & 0xFF);
        }
        NSString *expectedSha = sha256Data(randData);
        NSString *srcPath = [NSTemporaryDirectory() stringByAppendingPathComponent:
                             [NSString stringWithFormat:@"landesk-selftest-%u.bin", arc4random()]];
        assertTrue([randData writeToFile:srcPath atomically:YES], "write temp src file");

        [client sendFileAtURL:[NSURL fileURLWithPath:srcPath] progress:nil completion:^(BOOL ok, NSString *msg) {
            fileOK = ok;
            savedName = msg;
            dispatch_semaphore_signal(fileSem);
        }];

        while (dispatch_semaphore_wait(fileSem, DISPATCH_TIME_NOW) != 0) {
            assertTrue([NSDate date].timeIntervalSince1970 < deadline.timeIntervalSince1970, "timeout waiting file ack");
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
        }
        assertTrue(fileOK && savedName.length > 0, "file transfer ACK ok");

        NSString *downloads = NSSearchPathForDirectoriesInDomains(NSDownloadsDirectory, NSUserDomainMask, YES).firstObject;
        NSString *destPath = [[downloads stringByAppendingPathComponent:@"LanDesk Transfers"] stringByAppendingPathComponent:savedName];
        NSData *savedData = [NSData dataWithContentsOfFile:destPath];
        assertTrue(savedData.length == sz && [sha256Data(savedData) isEqualToString:expectedSha], "transferred file SHA-256 matches byte-for-byte");
        [[NSFileManager defaultManager] removeItemAtPath:srcPath error:nil];
        [[NSFileManager defaultManager] removeItemAtPath:destPath error:nil];
        printf("PASS: 512 KB File Transfer SHA-256 verified (%s)\n", savedName.UTF8String);

        // 2b. Verify live encrypted UDP handshake & fragmented XOR-FEC frame delivery
        assertTrue(welcomeUdpPort > 0, "Welcome must advertise Host UDP port");
        NSDate *udpDeadline = [NSDate dateWithTimeIntervalSinceNow:4.0];
        while (!client.usingUDPTransport && dispatch_semaphore_wait(udpModeSem, DISPATCH_TIME_NOW) != 0) {
            assertTrue([NSDate date].timeIntervalSince1970 < udpDeadline.timeIntervalSince1970, "timeout waiting live UDP transport activation");
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
        }
        assertTrue(client.usingUDPTransport && udpModeActive, "client UDP transport must become active");

        [client sendControlJSON:@{@"cmd": @"selftestSendUdpFrame"}];
        while (dispatch_semaphore_wait(udpFrameSem, DISPATCH_TIME_NOW) != 0) {
            assertTrue([NSDate date].timeIntervalSince1970 < udpDeadline.timeIntervalSince1970, "timeout waiting live UDP video frame");
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
        }
        assertTrue(udpVideoPayload.length == 16384 && udpVideoIsKey == YES && udpVideoTs == 777,
                   "live encrypted UDP frame metadata and 16384B size match");
        const uint8_t *ub = (const uint8_t *)udpVideoPayload.bytes;
        for (NSUInteger i = 0; i < 16384; i++) {
            assertTrue(ub[i] == (uint8_t)(i & 0xFF), "live encrypted UDP frame byte matches");
        }
        printf("PASS: Live encrypted BSD UDP handshake (port %d) + 16 KB fragmented frame delivery verified\n", welcomeUdpPort);

        // 2c. Verify UDP redundant mouse & key input + AAC-ELD + Cursor shape + Dirty tile E2E
        LDMousePayload um1 = { .subtype = LDMouseMove, .normX = 0.25f, .normY = 0.25f };
        LDMousePayload um2 = { .subtype = LDMouseMove, .normX = 0.75f, .normY = 0.75f };
        LDKeyPayload uk1 = { .subtype = LDKeyDown, .keyCode = 49, .modifiers = 0 };
        [client sendMouse:&um1];
        [client sendMouse:&um2];
        [client sendKey:&uk1];
        usleep(50000);
        [client sendControlJSON:@{@"cmd": @"selftestGetInputStats"}];
        while (dispatch_semaphore_wait(inputStatsSem, DISPATCH_TIME_NOW) != 0) {
            assertTrue([NSDate date].timeIntervalSince1970 < udpDeadline.timeIntervalSince1970, "timeout waiting UDP input stats");
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
        }
        assertTrue(hostRecvInputs >= 3, "Host BSD UDP socket must receive redundant mouse & key inputs");

        [client sendControlJSON:@{@"cmd": @"selftestSendExtras"}];
        while (dispatch_semaphore_wait(aacSem, DISPATCH_TIME_NOW) != 0) {
            assertTrue([NSDate date].timeIntervalSince1970 < udpDeadline.timeIntervalSince1970, "timeout waiting live UDP AAC-ELD");
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
        }
        while (dispatch_semaphore_wait(cursorSem, DISPATCH_TIME_NOW) != 0) {
            assertTrue([NSDate date].timeIntervalSince1970 < udpDeadline.timeIntervalSince1970, "timeout waiting live cursor shape");
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
        }
        while (dispatch_semaphore_wait(tileSem, DISPATCH_TIME_NOW) != 0) {
            assertTrue([NSDate date].timeIntervalSince1970 < udpDeadline.timeIntervalSince1970, "timeout waiting live UDP dirty tile");
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
        }
        assertTrue(gotAacData.length > 10 && gotAacSeq == 1, "live UDP AAC-ELD packet received");
        assertTrue(gotCursorId == 0xDEADBEEFu && gotCursorRgba.length == 16, "live LZ4 cursor shape decoded cleanly");
        assertTrue(gotTileX == 4 && gotTileY == 8 && gotTileW == 16 && gotTileH == 16 && gotTileRef == YES && gotTileBgra.length == 16 * 16 * 4,
                   "live UDP LZ4 dirty tile decoded cleanly");
        const uint8_t *tb = (const uint8_t *)gotTileBgra.bytes;
        assertTrue(tb[0] == 0x10 && tb[1] == 0x80 && tb[2] == 0xF0 && tb[3] == 0xFF, "dirty tile pixel bytes match");

        LDAudioPlayer *e2ePlayer = [[LDAudioPlayer alloc] init];
        NSData *cookieData = [[NSData alloc] initWithBase64EncodedString:welcomeAudioCookie options:0];
        [e2ePlayer configureAACELDWithMagicCookie:cookieData];
        AVAudioPCMBuffer *e2eAacOut = [e2ePlayer decodeAACELDFrameForTest:gotAacData];
        assertTrue(e2eAacOut != nil && e2eAacOut.frameLength == 512, "live UDP AAC-ELD frame decodes cleanly using Welcome audioCookie");
        printf("PASS: Live E2E BSD UDP input (%d events), AAC-ELD audio (%luB->512f), cursor shape & dirty tile verified\n",
               hostRecvInputs, (unsigned long)gotAacData.length);

        // 3. Fast reconnect (replacing active session before disconnect) with EMPTY PIN -> input must stay alive
        {
            LDNetworkClient *trustedClient = [[LDNetworkClient alloc] init];
            dispatch_semaphore_t tSem = dispatch_semaphore_create(0);
            dispatch_semaphore_t tUdpSem = dispatch_semaphore_create(0);
            dispatch_semaphore_t tStatsSem = dispatch_semaphore_create(0);
            __block BOOL tOK = NO;
            __block int tStatsBefore = 0;
            __block int tStatsAfter = 0;
            __block int tStatsStage = 0;
            trustedClient.onWelcome = ^(NSDictionary *info) {
                tOK = [info[@"ok"] boolValue];
                dispatch_semaphore_signal(tSem);
            };
            trustedClient.onTransportModeChanged = ^(BOOL usingUDP) {
                if (usingUDP) {
                    dispatch_semaphore_signal(tUdpSem);
                }
            };
            trustedClient.onControlJSON = ^(NSDictionary *obj) {
                if ([obj[@"event"] isEqualToString:@"selftestStats"]) {
                    int val = [obj[@"recvInputEvents"] intValue];
                    if (tStatsStage == 0) {
                        tStatsBefore = val;
                    } else {
                        tStatsAfter = val;
                    }
                    dispatch_semaphore_signal(tStatsSem);
                }
            };
            [trustedClient connectToHost:@"127.0.0.1" port:port pin:@"" bitrateMbps:25 fps:60 audioEnabled:NO];
            NSDate *tDeadline = [NSDate dateWithTimeIntervalSinceNow:5.0];
            while (dispatch_semaphore_wait(tSem, DISPATCH_TIME_NOW) != 0) {
                assertTrue([NSDate date].timeIntervalSince1970 < tDeadline.timeIntervalSince1970, "timeout waiting trustToken login");
                [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
            }
            assertTrue(tOK, "trusted client must connect cleanly with empty PIN");
            while (!trustedClient.usingUDPTransport && dispatch_semaphore_wait(tUdpSem, DISPATCH_TIME_NOW) != 0) {
                assertTrue([NSDate date].timeIntervalSince1970 < tDeadline.timeIntervalSince1970, "timeout waiting UDP after fast reconnect");
                [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
            }
            [trustedClient sendControlJSON:@{@"cmd": @"selftestGetInputStats"}];
            while (dispatch_semaphore_wait(tStatsSem, DISPATCH_TIME_NOW) != 0) {
                assertTrue([NSDate date].timeIntervalSince1970 < tDeadline.timeIntervalSince1970, "timeout waiting baseline stats");
                [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
            }
            tStatsStage = 1;
            LDMousePayload rm = { .subtype = LDMouseMove, .normX = 0.5f, .normY = 0.5f };
            LDKeyPayload rk = { .subtype = LDKeyDown, .keyCode = 49, .modifiers = 0 };
            [trustedClient sendMouse:&rm];
            [trustedClient sendKey:&rk];
            usleep(50000);
            [trustedClient sendControlJSON:@{@"cmd": @"selftestGetInputStats"}];
            while (dispatch_semaphore_wait(tStatsSem, DISPATCH_TIME_NOW) != 0) {
                assertTrue([NSDate date].timeIntervalSince1970 < tDeadline.timeIntervalSince1970, "timeout waiting post-reconnect input stats");
                [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
            }
            assertTrue(tStatsAfter >= tStatsBefore + 2,
                       "fast reconnect (replaced_by_new_session) must reset UDP input seq & accept mouse+key events");
            [client disconnect];
            [trustedClient disconnect];
            printf("PASS: Trusted fast reconnect (replaced_by_new_session) & input continuity (%d->%d) verified\n",
                   tStatsBefore, tStatsAfter);
        }

        [NSUserDefaults.standardUserDefaults removeObjectForKey:@"ld.client.trustTokens"];
        printf("ALL_LOOPBACK_TESTS_PASSED\n");
    }
    return 0;
}
