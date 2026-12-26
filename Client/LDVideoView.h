#import <Cocoa/Cocoa.h>
#import <AVFoundation/AVFoundation.h>
#import "../Shared/LanDeskProtocol.h"

NS_ASSUME_NONNULL_BEGIN

@class LDMetalRenderer;

@interface LDVideoView : NSView

@property (nonatomic, assign) CGSize remoteResolution;
@property (nonatomic, assign) BOOL mouseControlEnabled;
@property (nonatomic, assign) BOOL hideLocalCursor;
@property (nonatomic, assign) BOOL cursorPlaneActive;
@property (nonatomic, assign) BOOL fillScreen;
@property (nonatomic, readonly) BOOL usingHardwareDecode;
@property (nonatomic, readonly) BOOL hasRenderedFrame;
@property (nonatomic, readonly, copy) NSString *activeCodecName;
@property (nonatomic, strong, readonly, nullable) LDMetalRenderer *metalRenderer;

@property (nonatomic, copy, nullable) void (^onMousePayload)(LDMousePayload payload);
@property (nonatomic, copy, nullable) void (^onKeyPayload)(LDKeyPayload payload);
@property (nonatomic, copy, nullable) void (^onFilesDropped)(NSArray<NSURL *> *urls);
@property (nonatomic, copy, nullable) void (^onNeedKeyframe)(void);
@property (nonatomic, copy, nullable) void (^onStatsUpdated)(int fps, double mbps);
@property (nonatomic, copy, nullable) void (^onMouseNearTop)(BOOL nearTop);
@property (nonatomic, copy, nullable) void (^onToggleHud)(void);
@property (nonatomic, copy, nullable) void (^onCanvasClicked)(void);
@property (nonatomic, copy, nullable) void (^onMetalFallback)(void);
@property (nonatomic, copy, nullable) void (^onDecodeModeChanged)(BOOL usingHardware);

- (void)applyVideoConfig:(NSData *)configData;
- (void)enqueueVideoFrame:(NSData *)frameData isKeyframe:(BOOL)isKeyframe tsMs:(uint32_t)tsMs;
- (void)applyDirtyTileBGRA:(NSData *)bgraData x:(uint16_t)x y:(uint16_t)y width:(uint16_t)width height:(uint16_t)height;
- (void)applyCursorId:(uint32_t)cursorId
                width:(uint16_t)width
               height:(uint16_t)height
                 hotX:(uint16_t)hotX
                 hotY:(uint16_t)hotY
              visible:(BOOL)visible
                scale:(float)scale
             rgbaData:(nullable NSData *)rgbaData;
- (void)flushDecoder;
- (void)invalidateDecoderForRecovery;
- (void)teardownDecoder;
- (void)pauseStatsTimer;
- (void)resumeStatsTimer;
- (void)clearDisplay;
- (void)syncModifiersFromGrabber:(uint64_t)mods;
- (void)resetModifierState;

@end

NS_ASSUME_NONNULL_END
