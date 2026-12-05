#import <Cocoa/Cocoa.h>
#import <CommonCrypto/CommonDigest.h>
#include <unistd.h>
#import "../Shared/LanDeskProtocol.h"
#import "../Client/LDNetworkClient.h"
#import "../Client/LDVideoView.h"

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
        .scrollFlags = 0x00010402u,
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
    assertTrue(mOut.scrollFlags == 0x00010402u, "mouse scrollFlags matches");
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

static void testVideoViewTrackpadEvents(void) {
    [NSApplication sharedApplication];
    LDVideoView *view = [[LDVideoView alloc] initWithFrame:NSMakeRect(0, 0, 1280, 800)];
    view.remoteResolution = CGSizeMake(2560, 1600);

    __block BOOL gotScroll = NO;
    __block LDMousePayload scrollPayload;
    memset(&scrollPayload, 0, sizeof(scrollPayload));
    __block BOOL gotMove = NO;
    __block LDMousePayload movePayload;
    memset(&movePayload, 0, sizeof(movePayload));

    view.onMousePayload = ^(LDMousePayload p) {
        if (p.subtype == LDMouseScroll) {
            gotScroll = YES;
            scrollPayload = p;
        } else if (p.subtype == LDMouseMove) {
            gotMove = YES;
            movePayload = p;
        }
    };

    // 1. Synthesize real CGEvent scroll wheel with continuous pixel phase (NSEventPhaseChanged = 4 -> CGScrollPhaseChanged = 2)
    CGEventRef cgSc = CGEventCreateScrollWheelEvent2(NULL, kCGScrollEventUnitPixel, 2, -18, 6, 0);
    CGEventSetIntegerValueField(cgSc, kCGScrollWheelEventIsContinuous, 1);
    CGEventSetIntegerValueField(cgSc, kCGScrollWheelEventScrollPhase, kCGScrollPhaseChanged);
    NSEvent *scEvent = [NSEvent eventWithCGEvent:cgSc];
    CFRelease(cgSc);
    assertTrue(scEvent != nil, "synthetic scroll NSEvent created");

    @try {
        [view scrollWheel:scEvent];
    } @catch (NSException *ex) {
        fprintf(stderr, "FAIL: scrollWheel threw %s: %s\n", ex.name.UTF8String, ex.reason.UTF8String);
        exit(1);
    }
    assertTrue(gotScroll, "scrollWheel must emit LDMouseScroll payload");
    assertTrue(scrollPayload.subtype == LDMouseScroll, "scroll subtype is LDMouseScroll");
    assertTrue(fabsf(scrollPayload.deltaY) > 0.1f, "scroll deltaY non-zero");
    uint32_t mappedPhase = scrollPayload.scrollFlags & 0xFFu;
    BOOL precise = ((scrollPayload.scrollFlags >> 16) & 0x1u) != 0;
    assertTrue(mappedPhase == 2u, "NSEventPhaseChanged must map to kCGScrollPhaseChanged (2), not Ended (4)");
    assertTrue(precise, "trackpad scroll must preserve precise bit");

    // 2. Mouse move event
    NSEvent *mvEvent = [NSEvent mouseEventWithType:NSEventTypeMouseMoved
                                          location:NSMakePoint(640, 400)
                                     modifierFlags:0
                                         timestamp:0
                                      windowNumber:0
                                           context:nil
                                       eventNumber:1
                                        clickCount:0
                                          pressure:0];
    @try {
        [view mouseMoved:mvEvent];
    } @catch (NSException *ex) {
        fprintf(stderr, "FAIL: mouseMoved threw %s: %s\n", ex.name.UTF8String, ex.reason.UTF8String);
        exit(1);
    }
    assertTrue(gotMove && movePayload.subtype == LDMouseMove, "mouseMoved must emit LDMouseMove payload");
    printf("PASS: Trackpad scrollWheel & mouseMoved regression checks\n");
}

int main(int argc, const char * argv[]) {
    @autoreleasepool {
        alarm(25);
        testProtocolPackUnpack();
        testVideoViewTrackpadEvents();

        assertTrue(argc >= 3, "Usage: LoopbackTest <port> <pin>");
        uint16_t port = (uint16_t)atoi(argv[1]);
        NSString *goodPin = [NSString stringWithUTF8String:argv[2]];

        // 1. Wrong PIN must be rejected cleanly
        {
            LDNetworkClient *badClient = [[LDNetworkClient alloc] init];
            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            __block BOOL gotWelcome = NO;
            __block BOOL accepted = YES;
            badClient.onWelcome = ^(NSDictionary *info) {
                gotWelcome = YES;
                accepted = [info[@"ok"] boolValue];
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
            [badClient disconnect];
            printf("PASS: Wrong PIN rejected cleanly\n");
        }

        // 2. Correct PIN -> Welcome + Ping RTT + Clipboard + 512KB File SHA-256 round-trip
        LDNetworkClient *client = [[LDNetworkClient alloc] init];
        dispatch_semaphore_t welcomeSem = dispatch_semaphore_create(0);
        dispatch_semaphore_t rttSem = dispatch_semaphore_create(0);
        dispatch_semaphore_t clipSem = dispatch_semaphore_create(0);
        dispatch_semaphore_t fileSem = dispatch_semaphore_create(0);

        __block BOOL welcomeOK = NO;
        __block double measuredRtt = -1.0;
        __block NSString *echoedClip = nil;
        __block BOOL fileOK = NO;
        __block NSString *savedName = nil;

        client.onWelcome = ^(NSDictionary *info) {
            welcomeOK = [info[@"ok"] boolValue];
            dispatch_semaphore_signal(welcomeSem);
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
        assertTrue(welcomeOK, "correct PIN accepted");
        printf("PASS: Correct PIN accepted\n");

        // Wait for Ping/Pong RTT
        while (dispatch_semaphore_wait(rttSem, DISPATCH_TIME_NOW) != 0) {
            assertTrue([NSDate date].timeIntervalSince1970 < deadline.timeIntervalSince1970, "timeout waiting pong RTT");
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
        }
        assertTrue(measuredRtt >= 0 && measuredRtt < 100.0, "loopback RTT < 100ms");
        printf("PASS: Ping/Pong RTT = %.2f ms\n", measuredRtt);

        // Clipboard round-trip
        NSString *clipStr = @"LanDesk v2 TLS loopback clipboard test ✓";
        [client sendClipboardKind:LDClipboardText content:[clipStr dataUsingEncoding:NSUTF8StringEncoding]];
        while (dispatch_semaphore_wait(clipSem, DISPATCH_TIME_NOW) != 0) {
            assertTrue([NSDate date].timeIntervalSince1970 < deadline.timeIntervalSince1970, "timeout waiting clipboard echo");
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
        }
        assertTrue([echoedClip isEqualToString:clipStr], "clipboard content matches");
        printf("PASS: Clipboard round-trip verified\n");

        // 512 KB file transfer SHA-256 verification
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

        // Cleanup temporary test artifacts
        [[NSFileManager defaultManager] removeItemAtPath:srcPath error:nil];
        [[NSFileManager defaultManager] removeItemAtPath:destPath error:nil];
        [client disconnect];

        printf("PASS: 512 KB File Transfer SHA-256 verified (%s)\n", savedName.UTF8String);
        printf("ALL_LOOPBACK_TESTS_PASSED\n");
    }
    return 0;
}
