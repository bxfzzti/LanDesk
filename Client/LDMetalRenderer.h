#import <Cocoa/Cocoa.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreVideo/CoreVideo.h>

NS_ASSUME_NONNULL_BEGIN

@interface LDMetalRenderer : NSObject

@property (nonatomic, strong, readonly) CAMetalLayer *metalLayer;
@property (nonatomic, assign, readonly) BOOL isAvailable;
@property (nonatomic, assign, readonly) BOOL hasRenderedFrame;
@property (nonatomic, assign, readonly) NSUInteger canvasWidth;
@property (nonatomic, assign, readonly) NSUInteger canvasHeight;
@property (nonatomic, assign) BOOL fillScreen;
@property (atomic, assign) BOOL windowOccluded;
@property (nonatomic, copy, nullable) void (^onRenderFailure)(void);

+ (nullable id<MTLDevice>)preferredMetalDevice;
- (instancetype)init;
- (void)updateDrawableSize:(CGSize)boundsSize scale:(CGFloat)scale;
- (void)renderPixelBuffer:(CVImageBufferRef)pixelBuffer;
- (void)applyDirtyTileBGRA:(NSData *)bgraData x:(uint16_t)x y:(uint16_t)y width:(uint16_t)width height:(uint16_t)height;
- (void)clearFrame;

@end

NS_ASSUME_NONNULL_END
