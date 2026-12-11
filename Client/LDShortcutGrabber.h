#import <Cocoa/Cocoa.h>
#import "../Shared/LanDeskProtocol.h"

NS_ASSUME_NONNULL_BEGIN

@interface LDShortcutGrabber : NSObject

@property (nonatomic, weak, nullable) NSWindow *targetWindow;
@property (nonatomic, readonly) BOOL grabActive;
@property (nonatomic, copy, nullable) void (^onKeyPayload)(LDKeyPayload payload);
@property (nonatomic, copy, nullable) void (^onFlagsSynced)(uint32_t modifiers);
@property (nonatomic, copy, nullable) void (^onGrabStateChanged)(BOOL active, BOOL needsPermission);
@property (nonatomic, copy, nullable) void (^onToggleHudHotkey)(void);

+ (BOOL)hasAccessibilityPermissionPrompting:(BOOL)prompt;
- (BOOL)setGrabEnabled:(BOOL)enabled;
- (void)stop;

@end

NS_ASSUME_NONNULL_END
