#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@class AVAudioPCMBuffer;

@interface LDAudioPlayer : NSObject

@property (nonatomic, assign) BOOL muted;

- (void)start;
- (void)stop;
- (void)enqueueInt16StereoPCM:(NSData *)pcmData;
- (void)configureAACELDWithMagicCookie:(NSData *)cookie;
- (void)enqueueAACELDFrame:(NSData *)aacData sequence:(uint16_t)seq;
- (nullable AVAudioPCMBuffer *)decodeAACELDFrameForTest:(NSData *)aacData;

@end

NS_ASSUME_NONNULL_END
