#import "VirtualDisplayBridge.h"
#import <objc/runtime.h>
#import <objc/message.h>
#include <unistd.h>

@interface LDVirtualDisplayController ()
@property (nonatomic, strong, nullable) id virtualDisplay;
@property (nonatomic, assign, readwrite) CGDirectDisplayID activeDisplayID;
@property (nonatomic, assign) NSUInteger activeWidth;
@property (nonatomic, assign) NSUInteger activeHeight;
@property (nonatomic, assign) BOOL activeHiDPI;
@property (nonatomic, strong) dispatch_queue_t displayQueue;
@property (nonatomic, strong) NSMutableArray<NSNumber *> *mirroredDisplays;
@end

@implementation LDVirtualDisplayController

+ (BOOL)isSupported {
    return NSClassFromString(@"CGVirtualDisplay") != nil &&
           NSClassFromString(@"CGVirtualDisplayDescriptor") != nil &&
           NSClassFromString(@"CGVirtualDisplayMode") != nil &&
           NSClassFromString(@"CGVirtualDisplaySettings") != nil;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _displayQueue = dispatch_queue_create("com.landesk.virtualdisplay", DISPATCH_QUEUE_SERIAL);
        _mirroredDisplays = [NSMutableArray array];
    }
    return self;
}

- (void)dealloc {
    [self disable];
}

- (CGDirectDisplayID)enableWithWidth:(NSUInteger)width
                              height:(NSUInteger)height
                         refreshRate:(double)refreshRate
                               hiDPI:(BOOL)hiDPI
                                name:(NSString *)name {
    @synchronized(self) {
        if (![LDVirtualDisplayController isSupported]) {
            return 0;
        }

        if (self.virtualDisplay != nil &&
            self.activeDisplayID != 0 &&
            CGDisplayIsActive(self.activeDisplayID) &&
            self.activeWidth == width &&
            self.activeHeight == height &&
            self.activeHiDPI == hiDPI) {
            return self.activeDisplayID;
        }

        [self disable];

        Class descCls = NSClassFromString(@"CGVirtualDisplayDescriptor");
        Class modeCls = NSClassFromString(@"CGVirtualDisplayMode");
        Class settingsCls = NSClassFromString(@"CGVirtualDisplaySettings");
        Class dispCls = NSClassFromString(@"CGVirtualDisplay");

        id descriptor = [[descCls alloc] init];
        if (!descriptor) return 0;

        ((void (*)(id, SEL, dispatch_queue_t))objc_msgSend)(descriptor, @selector(setQueue:), self.displayQueue);
        ((void (*)(id, SEL, NSString *))objc_msgSend)(descriptor, @selector(setName:), name ?: @"LanDesk Virtual");

        NSUInteger pixelW = hiDPI ? width * 2 : width;
        NSUInteger pixelH = hiDPI ? height * 2 : height;
        if (pixelW > 3840) pixelW = width;
        if (pixelH > 2400) pixelH = height;

        // If caller passed raw HiDPI pixel dims (width >= 2000), use logical width/2 x height/2 mode + pixelW x pixelH maxPixels
        NSUInteger logicalW = width;
        NSUInteger logicalH = height;
        if (hiDPI && width >= 2000) {
            logicalW = (width / 2) & ~1u;
            logicalH = (height / 2) & ~1u;
            pixelW = width;
            pixelH = height;
        }

        double mmWidth = 331.0;
        double mmHeight = (pixelW > 0) ? (mmWidth * ((double)pixelH / (double)pixelW)) : 207.0;

        ((void (*)(id, SEL, unsigned int))objc_msgSend)(descriptor, @selector(setMaxPixelsWide:), (unsigned int)pixelW);
        ((void (*)(id, SEL, unsigned int))objc_msgSend)(descriptor, @selector(setMaxPixelsHigh:), (unsigned int)pixelH);
        ((void (*)(id, SEL, CGSize))objc_msgSend)(descriptor, @selector(setSizeInMillimeters:), CGSizeMake(mmWidth, mmHeight));
        ((void (*)(id, SEL, unsigned int))objc_msgSend)(descriptor, @selector(setVendorID:), 0x4C44u);
        ((void (*)(id, SEL, unsigned int))objc_msgSend)(descriptor, @selector(setProductID:), 0x1610u);
        ((void (*)(id, SEL, unsigned int))objc_msgSend)(descriptor, @selector(setSerialNum:), 0x0001u);
        ((void (*)(id, SEL, CGPoint))objc_msgSend)(descriptor, @selector(setRedPrimary:), CGPointMake(0.6400, 0.3300));
        ((void (*)(id, SEL, CGPoint))objc_msgSend)(descriptor, @selector(setGreenPrimary:), CGPointMake(0.3000, 0.6000));
        ((void (*)(id, SEL, CGPoint))objc_msgSend)(descriptor, @selector(setBluePrimary:), CGPointMake(0.1500, 0.0600));
        ((void (*)(id, SEL, CGPoint))objc_msgSend)(descriptor, @selector(setWhitePoint:), CGPointMake(0.3127, 0.3290));

        id display = ((id (*)(id, SEL, id))objc_msgSend)([dispCls alloc], @selector(initWithDescriptor:), descriptor);
        if (!display) return 0;

        id modeMain = ((id (*)(id, SEL, unsigned int, unsigned int, double))objc_msgSend)(
            [modeCls alloc],
            @selector(initWithWidth:height:refreshRate:),
            (unsigned int)logicalW,
            (unsigned int)logicalH,
            refreshRate
        );
        id modeNative = ((id (*)(id, SEL, unsigned int, unsigned int, double))objc_msgSend)(
            [modeCls alloc],
            @selector(initWithWidth:height:refreshRate:),
            (unsigned int)pixelW,
            (unsigned int)pixelH,
            refreshRate
        );

        NSMutableArray *modes = [NSMutableArray array];
        if (modeMain) [modes addObject:modeMain];
        if (modeNative && (pixelW != logicalW || pixelH != logicalH)) [modes addObject:modeNative];

        id settings = [[settingsCls alloc] init];
        ((void (*)(id, SEL, unsigned int))objc_msgSend)(settings, @selector(setHiDPI:), hiDPI ? 1u : 0u);
        ((void (*)(id, SEL, NSArray *))objc_msgSend)(settings, @selector(setModes:), modes);

        BOOL applied = ((BOOL (*)(id, SEL, id))objc_msgSend)(display, @selector(applySettings:), settings);
        if (!applied) {
            return 0;
        }

        CGDirectDisplayID did = ((CGDirectDisplayID (*)(id, SEL))objc_msgSend)(display, @selector(displayID));
        self.virtualDisplay = display;
        self.activeDisplayID = did;
        self.activeWidth = width;
        self.activeHeight = height;
        self.activeHiDPI = hiDPI;

        // Wait briefly for WindowServer to register the virtual display, then mirror physical displays onto it
        // so the main desktop, Dock, and all open app windows move seamlessly onto the 16:10 canvas.
        if (did != 0) {
            usleep(300000);
            CGDirectDisplayID activeIDs[16];
            uint32_t count = 0;
            if (CGGetActiveDisplayList(16, activeIDs, &count) == kCGErrorSuccess) {
                CGDisplayConfigRef cfg = NULL;
                if (CGBeginDisplayConfiguration(&cfg) == kCGErrorSuccess && cfg != NULL) {
                    BOOL changed = NO;
                    for (uint32_t i = 0; i < count; i++) {
                        CGDirectDisplayID other = activeIDs[i];
                        if (other != did) {
                            CGConfigureDisplayMirrorOfDisplay(cfg, other, did);
                            [self.mirroredDisplays addObject:@(other)];
                            changed = YES;
                        }
                    }
                    if (changed) {
                        CGError err = CGCompleteDisplayConfiguration(cfg, kCGConfigureForSession);
                        if (err != kCGErrorSuccess) {
                            [self.mirroredDisplays removeAllObjects];
                        }
                    } else {
                        CGCancelDisplayConfiguration(cfg);
                    }
                }
            }
        }

        return did;
    }
}

- (void)disable {
    @synchronized(self) {
        if (self.mirroredDisplays.count > 0) {
            CGDisplayConfigRef cfg = NULL;
            if (CGBeginDisplayConfiguration(&cfg) == kCGErrorSuccess && cfg != NULL) {
                for (NSNumber *num in self.mirroredDisplays) {
                    CGDirectDisplayID physID = (CGDirectDisplayID)num.unsignedIntValue;
                    CGConfigureDisplayMirrorOfDisplay(cfg, physID, kCGNullDirectDisplay);
                }
                CGCompleteDisplayConfiguration(cfg, kCGConfigureForSession);
            }
            [self.mirroredDisplays removeAllObjects];
        }
        self.virtualDisplay = nil;
        self.activeDisplayID = 0;
        self.activeWidth = 0;
        self.activeHeight = 0;
        self.activeHiDPI = NO;
    }
}

@end
