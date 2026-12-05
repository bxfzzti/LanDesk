#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface LDAudioPlayer : NSObject

@property (nonatomic, assign) BOOL muted;

- (void)start;
- (void)stop;
- (void)enqueueInt16StereoPCM:(NSData *)pcmData;

@end

NS_ASSUME_NONNULL_END
