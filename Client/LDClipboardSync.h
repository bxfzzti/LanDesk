#import <Cocoa/Cocoa.h>
#import "../Shared/LanDeskProtocol.h"

NS_ASSUME_NONNULL_BEGIN

@interface LDClipboardSync : NSObject

@property (nonatomic, assign) BOOL enabled;
@property (nonatomic, copy, nullable) void (^onLocalChange)(uint8_t kind, NSData *content);

- (void)start;
- (void)stop;
- (void)applyRemoteKind:(uint8_t)kind content:(NSData *)content;

@end

NS_ASSUME_NONNULL_END
