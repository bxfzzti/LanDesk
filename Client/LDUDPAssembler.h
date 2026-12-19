#import <Foundation/Foundation.h>
#import "../Shared/LanDeskUDP.h"

NS_ASSUME_NONNULL_BEGIN

@interface LDUDPAssembler : NSObject

@property (nonatomic, assign, readonly) uint32_t lastDeliveredFrameId;
@property (nonatomic, assign, readonly) uint32_t highestSeenFrameId;
@property (nonatomic, assign, readonly) uint64_t fecRecoveredPackets;
@property (nonatomic, assign, readonly) uint64_t droppedFrames;
@property (nonatomic, assign) BOOL waitingForKeyframe;
@property (nonatomic, assign) BOOL independentFrames;

- (void)reset;
- (void)noteExternalKeyframeDelivered;
- (BOOL)hasActiveRecoveryWork;
- (BOOL)expireStaleSlotsAtNow:(CFTimeInterval)now;

- (nullable NSData *)ingestHeader:(const LDUdpHeader *)hdr
                          payload:(nullable const uint8_t *)payload
                    outIsKeyframe:(BOOL *)outIsKey
                   outTimestampMs:(uint32_t *)outTsMs
                  outNeedKeyframe:(BOOL *)outNeedKeyframe;

- (nullable NSData *)popNextReadyFrameOutIsKeyframe:(BOOL *)outIsKey
                                    outTimestampMs:(uint32_t *)outTsMs;

@end

NS_ASSUME_NONNULL_END
