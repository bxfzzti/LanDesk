#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

@interface LDVirtualDisplayController : NSObject

@property (nonatomic, readonly) CGDirectDisplayID activeDisplayID;

+ (BOOL)isSupported;

/// Creates (or replaces) a HiDPI 16:10 virtual display and returns its CGDirectDisplayID (0 on failure).
- (CGDirectDisplayID)enableWithWidth:(NSUInteger)width
                              height:(NSUInteger)height
                         refreshRate:(double)refreshRate
                               hiDPI:(BOOL)hiDPI
                                name:(NSString *)name;

/// Tears down the active virtual display cleanly.
- (void)disable;

@end

NS_ASSUME_NONNULL_END
