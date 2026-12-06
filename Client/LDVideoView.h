#import <Cocoa/Cocoa.h>
#import <AVFoundation/AVFoundation.h>
#import "../Shared/LanDeskProtocol.h"

NS_ASSUME_NONNULL_BEGIN

@interface LDVideoView : NSView

@property (nonatomic, assign) CGSize remoteResolution;
@property (nonatomic, assign) BOOL mouseControlEnabled;
@property (nonatomic, assign) BOOL hideLocalCursor;
@property (nonatomic, assign) BOOL fillScreen;
@property (nonatomic, readonly) BOOL usingHardwareDecode;

@property (nonatomic, copy, nullable) void (^onMousePayload)(LDMousePayload payload);
@property (nonatomic, copy, nullable) void (^onKeyPayload)(LDKeyPayload payload);
@property (nonatomic, copy, nullable) void (^onFilesDropped)(NSArray<NSURL *> *urls);
@property (nonatomic, copy, nullable) void (^onNeedKeyframe)(void);
@property (nonatomic, copy, nullable) void (^onStatsUpdated)(int fps, double mbps);
@property (nonatomic, copy, nullable) void (^onMouseNearTop)(BOOL nearTop);
@property (nonatomic, copy, nullable) void (^onDecodeModeChanged)(BOOL usingHardware);

- (void)applyVideoConfig:(NSData *)configData;
- (void)enqueueVideoFrame:(NSData *)frameData isKeyframe:(BOOL)isKeyframe tsMs:(uint32_t)tsMs;
- (void)flushDecoder;
- (void)invalidateDecoderForRecovery;
- (void)resetModifierState;

@end

NS_ASSUME_NONNULL_END
