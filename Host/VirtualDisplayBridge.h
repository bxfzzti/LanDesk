#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

@interface LDVirtualDisplayController : NSObject

@property (nonatomic, readonly) CGDirectDisplayID activeDisplayID;

+ (BOOL)isSupported;

/// Creates (or replaces) a HiDPI virtual display and returns its CGDirectDisplayID (0 on failure).
- (CGDirectDisplayID)enableWithWidth:(NSUInteger)width
                              height:(NSUInteger)height
                         refreshRate:(double)refreshRate
                               hiDPI:(BOOL)hiDPI
                                name:(NSString *)name;

/// Creates (or replaces) a virtual display with explicit physical dimensions in millimeters (<= 0 falls back to PPI heuristic).
- (CGDirectDisplayID)enableWithWidth:(NSUInteger)width
                              height:(NSUInteger)height
                         refreshRate:(double)refreshRate
                               hiDPI:(BOOL)hiDPI
                     physicalWidthMm:(double)physicalWidthMm
                    physicalHeightMm:(double)physicalHeightMm
                                name:(NSString *)name;

/// Tears down the active virtual display cleanly.
- (void)disable;

@end

NS_ASSUME_NONNULL_END
