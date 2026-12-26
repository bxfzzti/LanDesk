#import "LDShortcutGrabber.h"
#import <ApplicationServices/ApplicationServices.h>

@interface LDShortcutGrabber () {
    CFRunLoopSourceRef _runLoopSource;
}
@property (nonatomic, assign) CFMachPortRef eventTap;
@property (nonatomic, assign, readwrite) BOOL grabActive;
@property (nonatomic, strong) NSMutableSet<NSNumber *> *suppressedKeyUpCodes;
@end

static CGEventRef GrabEventCallback(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *refcon) {
    LDShortcutGrabber *grabber = (__bridge LDShortcutGrabber *)refcon;
    if (!grabber) return event;

    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        if (grabber.eventTap) {
            CGEventTapEnable(grabber.eventTap, true);
        }
        return event;
    }

    if (!grabber.grabActive || !NSApp.isActive || !grabber.targetWindow.isKeyWindow) {
        return event;
    }

    uint16_t keyCode = (uint16_t)CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
    CGEventFlags flags = CGEventGetFlags(event);

    // Local escape hatch: Ctrl + Option + Cmd + G (keyCode 5) toggles grab mode off
    BOOL isToggleHotkey = (type == kCGEventKeyDown) &&
                          (keyCode == 5) &&
                          ((flags & kCGEventFlagMaskControl) != 0) &&
                          ((flags & kCGEventFlagMaskAlternate) != 0) &&
                          ((flags & kCGEventFlagMaskCommand) != 0);
    if (isToggleHotkey) {
        [grabber.suppressedKeyUpCodes addObject:@(keyCode)];
        dispatch_async(dispatch_get_main_queue(), ^{
            [grabber setGrabEnabled:NO];
        });
        return NULL;
    }

    // Local HUD toggle: Ctrl + Option + Cmd + H (keyCode 4)
    BOOL isHudHotkey = (type == kCGEventKeyDown) &&
                       (keyCode == 4) &&
                       ((flags & kCGEventFlagMaskControl) != 0) &&
                       ((flags & kCGEventFlagMaskAlternate) != 0) &&
                       ((flags & kCGEventFlagMaskCommand) != 0);
    if (isHudHotkey) {
        [grabber.suppressedKeyUpCodes addObject:@(keyCode)];
        if (grabber.onToggleHudHotkey) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (grabber.onToggleHudHotkey) {
                    grabber.onToggleHudHotkey();
                }
            });
        }
        return NULL;
    }

    if (type == kCGEventKeyUp && [grabber.suppressedKeyUpCodes containsObject:@(keyCode)]) {
        [grabber.suppressedKeyUpCodes removeObject:@(keyCode)];
        return NULL;
    }
    if (type == kCGEventKeyDown) {
        [grabber.suppressedKeyUpCodes removeObject:@(keyCode)];
    }

    if (grabber.onKeyPayload) {
        LDKeyPayload k;
        if (type == kCGEventKeyDown) {
            k.subtype = LDKeyDown;
            k.isRepeat = (uint8_t)(CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat) != 0 ? 1 : 0);
        } else if (type == kCGEventKeyUp) {
            k.subtype = LDKeyUp;
            k.isRepeat = 0;
        } else if (type == kCGEventFlagsChanged) {
            k.subtype = LDKeyFlagsChanged;
            k.isRepeat = 0;
        } else {
            return event;
        }
        k.keyCode = keyCode;
        k.modifiers = (uint64_t)flags;
        if (type == kCGEventFlagsChanged && grabber.onFlagsSynced) {
            static const CGEventFlags kModMask = kCGEventFlagMaskAlphaShift |
                                                 kCGEventFlagMaskShift |
                                                 kCGEventFlagMaskControl |
                                                 kCGEventFlagMaskAlternate |
                                                 kCGEventFlagMaskCommand |
                                                 kCGEventFlagMaskSecondaryFn;
            uint32_t syncedMods = (uint32_t)(flags & kModMask);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (grabber.onFlagsSynced) {
                    grabber.onFlagsSynced(syncedMods);
                }
            });
        }
        grabber.onKeyPayload(k);
        return NULL; // Swallowed locally so Cmd+Tab / Cmd+Space go only to remote Mac mini
    }
    return event;
}

@implementation LDShortcutGrabber

- (instancetype)init {
    self = [super init];
    if (self) {
        _suppressedKeyUpCodes = [NSMutableSet set];
    }
    return self;
}

+ (BOOL)hasAccessibilityPermissionPrompting:(BOOL)prompt {
    if (!prompt) {
        return AXIsProcessTrusted();
    }
    NSDictionary *opts = @{ (__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES };
    return AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts);
}

- (void)dealloc {
    [self stop];
}

- (BOOL)setGrabEnabled:(BOOL)enabled {
    if (!enabled) {
        [self teardownTap];
        self.grabActive = NO;
        if (self.onGrabStateChanged) {
            self.onGrabStateChanged(NO, NO);
        }
        return YES;
    }

    if (![LDShortcutGrabber hasAccessibilityPermissionPrompting:YES]) {
        self.grabActive = NO;
        if (self.onGrabStateChanged) {
            self.onGrabStateChanged(NO, YES);
        }
        return NO;
    }

    if (!_eventTap) {
        CGEventMask mask = CGEventMaskBit(kCGEventKeyDown) |
                           CGEventMaskBit(kCGEventKeyUp) |
                           CGEventMaskBit(kCGEventFlagsChanged);
        _eventTap = CGEventTapCreate(
            kCGSessionEventTap,
            kCGHeadInsertEventTap,
            kCGEventTapOptionDefault,
            mask,
            GrabEventCallback,
            (__bridge void *)self
        );
        if (!_eventTap) {
            self.grabActive = NO;
            if (self.onGrabStateChanged) {
                self.onGrabStateChanged(NO, YES);
            }
            return NO;
        }
        _runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, _eventTap, 0);
        CFRunLoopAddSource(CFRunLoopGetMain(), _runLoopSource, kCFRunLoopCommonModes);
    }

    CGEventTapEnable(_eventTap, true);
    self.grabActive = YES;
    if (self.onGrabStateChanged) {
        self.onGrabStateChanged(YES, NO);
    }
    return YES;
}

- (void)stop {
    [self teardownTap];
    self.grabActive = NO;
}

- (void)teardownTap {
    [self.suppressedKeyUpCodes removeAllObjects];
    if (_eventTap) {
        CGEventTapEnable(_eventTap, false);
        if (_runLoopSource) {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), _runLoopSource, kCFRunLoopCommonModes);
            CFRelease(_runLoopSource);
            _runLoopSource = NULL;
        }
        CFRelease(_eventTap);
        _eventTap = NULL;
    }
}

@end
