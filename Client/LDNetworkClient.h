#import <Foundation/Foundation.h>
#import <Network/Network.h>
#import "../Shared/LanDeskProtocol.h"

NS_ASSUME_NONNULL_BEGIN

@interface LDDiscoveredHost : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, strong) nw_endpoint_t endpoint;
@end

@interface LDNetworkClient : NSObject

@property (nonatomic, readonly) BOOL isConnected;
@property (nonatomic, readonly) BOOL isAuthenticated;
@property (nonatomic, readonly) BOOL usingUDPTransport;
@property (nonatomic, readonly) uint64_t udpFecRecovered;
@property (nonatomic, readonly) uint64_t udpDroppedFrames;
@property (nonatomic, readonly) uint64_t dirtyTilesReceived;
@property (nonatomic, assign) int clientPixelWidth;
@property (nonatomic, assign) int clientPixelHeight;
@property (nonatomic, assign) double clientScaleFactor;
@property (nonatomic, assign) double clientPhysicalWidthMm;
@property (nonatomic, assign) double clientPhysicalHeightMm;
@property (nonatomic, assign) int requestedMaxCaptureWidth;
@property (nonatomic, assign) BOOL trustThisDevice;
@property (nonatomic, assign) BOOL disableHEVC;
@property (nonatomic, assign) BOOL disableMetal;

@property (nonatomic, copy, nullable) void (^onHostsChanged)(NSArray<LDDiscoveredHost *> *hosts);
@property (nonatomic, copy, nullable) void (^onWelcome)(NSDictionary *info);
@property (nonatomic, copy, nullable) void (^onDisconnected)(NSString * _Nullable reason);
@property (nonatomic, copy, nullable) void (^onVideoConfig)(NSData *configData);
@property (nonatomic, copy, nullable) void (^onVideoFrame)(NSData *frameData, BOOL isKeyframe, uint32_t tsMs);
@property (nonatomic, copy, nullable) void (^onAudioPCM)(NSData *pcmData, uint32_t tsMs);
@property (nonatomic, copy, nullable) void (^onAudioAAC)(NSData *aacFrame, uint16_t seq);
@property (nonatomic, copy, nullable) void (^onCursorShape)(uint32_t cursorId, uint16_t width, uint16_t height, uint16_t hotX, uint16_t hotY, BOOL visible, float scale, NSData * _Nullable rgbaData);
@property (nonatomic, copy, nullable) void (^onDirtyTile)(uint16_t x, uint16_t y, uint16_t width, uint16_t height, BOOL isRefinement, NSData *bgraData);
@property (nonatomic, copy, nullable) void (^onClipboard)(uint8_t kind, NSData *content);
@property (nonatomic, copy, nullable) void (^onLatencyMs)(double rttMs);
@property (nonatomic, copy, nullable) void (^onControlJSON)(NSDictionary *obj);
@property (nonatomic, copy, nullable) void (^onTransportModeChanged)(BOOL usingUDP);

- (void)startBrowsing;
- (void)stopBrowsing;

- (void)connectToEndpoint:(nw_endpoint_t)endpoint
                      pin:(NSString *)pin
              bitrateMbps:(int)bitrateMbps
                      fps:(int)fps
             audioEnabled:(BOOL)audioEnabled;

- (void)connectToHost:(NSString *)host
                 port:(uint16_t)port
                  pin:(NSString *)pin
          bitrateMbps:(int)bitrateMbps
                  fps:(int)fps
         audioEnabled:(BOOL)audioEnabled;

- (void)disconnect;

- (void)sendMouse:(const LDMousePayload *)mouse;
- (void)sendKey:(const LDKeyPayload *)key;
- (void)sendClipboardKind:(uint8_t)kind content:(NSData *)content;
- (void)sendControlJSON:(NSDictionary *)obj;
- (void)requestKeyframeThrottled;
- (void)dispatchOnVideoQueue:(dispatch_block_t)block;

- (void)sendFileAtURL:(NSURL *)url
             progress:(nullable void (^)(NSString *fileName, double fraction))progressBlock
           completion:(nullable void (^)(BOOL ok, NSString *message))completionBlock;

@end

NS_ASSUME_NONNULL_END
