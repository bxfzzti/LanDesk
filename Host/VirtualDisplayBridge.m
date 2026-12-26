#import "VirtualDisplayBridge.h"
#import <objc/runtime.h>
#include <unistd.h>

@protocol LDPrivateCGVirtualDisplayDescriptor <NSObject>
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, assign) unsigned int maxPixelsWide;
@property (nonatomic, assign) unsigned int maxPixelsHigh;
@property (nonatomic, assign) CGSize sizeInMillimeters;
@property (nonatomic, assign) unsigned int vendorID;
@property (nonatomic, assign) unsigned int productID;
@property (nonatomic, assign) unsigned int serialNum;
@property (nonatomic, assign) CGPoint redPrimary;
@property (nonatomic, assign) CGPoint greenPrimary;
@property (nonatomic, assign) CGPoint bluePrimary;
@property (nonatomic, assign) CGPoint whitePoint;
@end

@protocol LDPrivateCGVirtualDisplayMode <NSObject>
- (nullable instancetype)initWithWidth:(unsigned int)width height:(unsigned int)height refreshRate:(double)refreshRate;
@end

@protocol LDPrivateCGVirtualDisplaySettings <NSObject>
@property (nonatomic, assign) unsigned int hiDPI;
@property (nonatomic, copy) NSArray *modes;
@end

@protocol LDPrivateCGVirtualDisplay <NSObject>
- (nullable instancetype)initWithDescriptor:(id)descriptor;
- (BOOL)applySettings:(id)settings;
@property (nonatomic, readonly) CGDirectDisplayID displayID;
@end

@interface LDVirtualDisplayController ()
@property (nonatomic, strong, nullable) id virtualDisplay;
@property (nonatomic, assign, readwrite) CGDirectDisplayID activeDisplayID;
@property (nonatomic, assign) NSUInteger activeWidth;
@property (nonatomic, assign) NSUInteger activeHeight;
@property (nonatomic, assign) BOOL activeHiDPI;
@property (nonatomic, assign) NSUInteger activePhysWmm;
@property (nonatomic, assign) NSUInteger activePhysHmm;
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

- (nullable CGDisplayModeRef)copyBestModeForDisplay:(CGDirectDisplayID)did
                                         logicalW:(NSUInteger)logicalW
                                         logicalH:(NSUInteger)logicalH
                                           pixelW:(NSUInteger)pixelW
                                           pixelH:(NSUInteger)pixelH
                                      refreshRate:(double)refreshRate CF_RETURNS_RETAINED {
    if (did == 0) return NULL;
    NSDictionary *opts = @{ (__bridge NSString *)kCGDisplayShowDuplicateLowResolutionModes: @YES };
    CFArrayRef modes = CGDisplayCopyAllDisplayModes(did, (__bridge CFDictionaryRef)opts);
    if (!modes) return NULL;

    CGDisplayModeRef exactBest = NULL;
    CGDisplayModeRef pixelFallback = NULL;
    CFIndex count = CFArrayGetCount(modes);
    for (CFIndex i = 0; i < count; i++) {
        CGDisplayModeRef m = (CGDisplayModeRef)CFArrayGetValueAtIndex(modes, i);
        size_t mw = CGDisplayModeGetWidth(m);
        size_t mh = CGDisplayModeGetHeight(m);
        size_t pw = CGDisplayModeGetPixelWidth(m);
        size_t ph = CGDisplayModeGetPixelHeight(m);
        double hz = CGDisplayModeGetRefreshRate(m);

        if (mw == logicalW && mh == logicalH && pw == pixelW && ph == pixelH) {
            if (!exactBest || fabs(hz - refreshRate) < 1.5) {
                exactBest = m;
                if (fabs(hz - refreshRate) < 1.5) {
                    break;
                }
            }
        } else if (!pixelFallback && pw == pixelW && ph == pixelH) {
            pixelFallback = m;
        }
    }

    CGDisplayModeRef chosen = exactBest ? exactBest : pixelFallback;
    if (chosen) {
        CGDisplayModeRetain(chosen);
    }
    CFRelease(modes);
    return chosen;
}

- (void)applyMode:(CGDisplayModeRef)targetMode toDisplay:(CGDirectDisplayID)did {
    if (!targetMode || did == 0) return;
    CGDisplayConfigRef cfg = NULL;
    if (CGBeginDisplayConfiguration(&cfg) == kCGErrorSuccess && cfg != NULL) {
        CGError err = CGConfigureDisplayWithDisplayMode(cfg, did, targetMode, NULL);
        if (err == kCGErrorSuccess) {
            CGCompleteDisplayConfiguration(cfg, kCGConfigureForSession);
        } else {
            CGCancelDisplayConfiguration(cfg);
        }
    }
}

- (CGDirectDisplayID)enableWithWidth:(NSUInteger)width
                              height:(NSUInteger)height
                         refreshRate:(double)refreshRate
                               hiDPI:(BOOL)hiDPI
                                name:(NSString *)name {
    return [self enableWithWidth:width
                          height:height
                     refreshRate:refreshRate
                           hiDPI:hiDPI
                 physicalWidthMm:0.0
                physicalHeightMm:0.0
                            name:name];
}

- (CGDirectDisplayID)enableWithWidth:(NSUInteger)width
                              height:(NSUInteger)height
                         refreshRate:(double)refreshRate
                               hiDPI:(BOOL)hiDPI
                     physicalWidthMm:(double)physicalWidthMm
                    physicalHeightMm:(double)physicalHeightMm
                                name:(NSString *)name {
    @synchronized(self) {
        if (![LDVirtualDisplayController isSupported]) {
            return 0;
        }

        NSUInteger pixelW = hiDPI ? width * 2 : width;
        NSUInteger pixelH = hiDPI ? height * 2 : height;
        if (pixelW > 3840 || pixelH > 2400) {
            pixelW = width;
            pixelH = height;
        }

        // If caller passed raw HiDPI pixel dims (width >= 2000), use logical width/2 x height/2 mode + pixelW x pixelH maxPixels
        NSUInteger logicalW = width;
        NSUInteger logicalH = height;
        if (hiDPI && width >= 2000) {
            logicalW = (width / 2) & ~1u;
            logicalH = (height / 2) & ~1u;
            pixelW = width;
            pixelH = height;
        }

        double mmWidth = 0.0;
        double mmHeight = 0.0;
        if (physicalWidthMm >= 120.0 && physicalWidthMm <= 2000.0 &&
            physicalHeightMm >= 80.0 && physicalHeightMm <= 1500.0) {
            mmWidth = physicalWidthMm;
            mmHeight = physicalHeightMm;
        } else {
            double ppi = hiDPI ? 227.0 : (pixelW <= 1600 ? 127.5 : 110.0);
            mmWidth = (pixelW > 0) ? (((double)pixelW / ppi) * 25.4) : 286.4;
            mmHeight = (pixelH > 0) ? (((double)pixelH / ppi) * 25.4) : 179.0;
        }
        NSUInteger reqPhysW = (NSUInteger)llround(mmWidth);
        NSUInteger reqPhysH = (NSUInteger)llround(mmHeight);

        if (self.virtualDisplay != nil &&
            self.activeDisplayID != 0 &&
            CGDisplayIsActive(self.activeDisplayID) &&
            self.activeWidth == width &&
            self.activeHeight == height &&
            self.activeHiDPI == hiDPI &&
            self.activePhysWmm == reqPhysW &&
            self.activePhysHmm == reqPhysH) {
            CGDisplayModeRef curMode = CGDisplayCopyDisplayMode(self.activeDisplayID);
            BOOL modeMatches = NO;
            if (curMode) {
                modeMatches = (CGDisplayModeGetWidth(curMode) == logicalW &&
                               CGDisplayModeGetHeight(curMode) == logicalH &&
                               CGDisplayModeGetPixelWidth(curMode) == pixelW &&
                               CGDisplayModeGetPixelHeight(curMode) == pixelH);
                CGDisplayModeRelease(curMode);
            }
            if (modeMatches) {
                return self.activeDisplayID;
            }
        }

        [self disable];

        Class descCls = NSClassFromString(@"CGVirtualDisplayDescriptor");
        Class modeCls = NSClassFromString(@"CGVirtualDisplayMode");
        Class settingsCls = NSClassFromString(@"CGVirtualDisplaySettings");
        Class dispCls = NSClassFromString(@"CGVirtualDisplay");

        id<LDPrivateCGVirtualDisplayDescriptor> descriptor = [[descCls alloc] init];
        if (!descriptor) return 0;

        descriptor.queue = self.displayQueue;
        descriptor.name = name ?: @"LanDesk Virtual";

        descriptor.maxPixelsWide = (unsigned int)pixelW;
        descriptor.maxPixelsHigh = (unsigned int)pixelH;
        descriptor.sizeInMillimeters = CGSizeMake(mmWidth, mmHeight);
        descriptor.vendorID = 0x4C44u;
        descriptor.productID = 0x1610u;
        descriptor.serialNum = 0x0001u;
        descriptor.redPrimary = CGPointMake(0.6400, 0.3300);
        descriptor.greenPrimary = CGPointMake(0.3000, 0.6000);
        descriptor.bluePrimary = CGPointMake(0.1500, 0.0600);
        descriptor.whitePoint = CGPointMake(0.3127, 0.3290);

        id<LDPrivateCGVirtualDisplay> display = [(id<LDPrivateCGVirtualDisplay>)[dispCls alloc] initWithDescriptor:descriptor];
        if (!display) return 0;

        id<LDPrivateCGVirtualDisplayMode> modeMain = [(id<LDPrivateCGVirtualDisplayMode>)[modeCls alloc] initWithWidth:(unsigned int)logicalW
                                                                                                              height:(unsigned int)logicalH
                                                                                                         refreshRate:refreshRate];
        id<LDPrivateCGVirtualDisplayMode> modeNative = [(id<LDPrivateCGVirtualDisplayMode>)[modeCls alloc] initWithWidth:(unsigned int)pixelW
                                                                                                                height:(unsigned int)pixelH
                                                                                                           refreshRate:refreshRate];

        NSMutableArray *modes = [NSMutableArray array];
        if (modeMain) [modes addObject:modeMain];
        if (modeNative && (pixelW != logicalW || pixelH != logicalH)) [modes addObject:modeNative];

        id<LDPrivateCGVirtualDisplaySettings> settings = [[settingsCls alloc] init];
        if (!settings) return 0;
        settings.hiDPI = hiDPI ? 1u : 0u;
        settings.modes = modes;

        BOOL applied = [display applySettings:settings];
        if (!applied) {
            return 0;
        }

        CGDirectDisplayID did = display.displayID;
        self.virtualDisplay = display;
        self.activeDisplayID = did;
        self.activeWidth = width;
        self.activeHeight = height;
        self.activeHiDPI = hiDPI;
        self.activePhysWmm = reqPhysW;
        self.activePhysHmm = reqPhysH;

        // Wait briefly for WindowServer to register the virtual display, then mirror physical displays onto it
        // so the main desktop, Dock, and all open app windows move seamlessly onto the 16:10 canvas.
        if (did != 0) {
            usleep(300000);
            CGDisplayModeRef targetMode = [self copyBestModeForDisplay:did
                                                              logicalW:logicalW
                                                              logicalH:logicalH
                                                                pixelW:pixelW
                                                                pixelH:pixelH
                                                           refreshRate:refreshRate];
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
                    if (targetMode != NULL) {
                        if (CGConfigureDisplayWithDisplayMode(cfg, did, targetMode, NULL) == kCGErrorSuccess) {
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
            if (targetMode != NULL) {
                BOOL okMode = NO;
                CGDisplayModeRef afterMode = CGDisplayCopyDisplayMode(did);
                if (afterMode) {
                    okMode = (CGDisplayModeGetWidth(afterMode) == logicalW &&
                              CGDisplayModeGetHeight(afterMode) == logicalH &&
                              CGDisplayModeGetPixelWidth(afterMode) == pixelW &&
                              CGDisplayModeGetPixelHeight(afterMode) == pixelH);
                    CGDisplayModeRelease(afterMode);
                }
                if (!okMode) {
                    usleep(100000);
                    [self applyMode:targetMode toDisplay:did];
                }
                CGDisplayModeRelease(targetMode);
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
        self.activePhysWmm = 0;
        self.activePhysHmm = 0;
    }
}

@end
