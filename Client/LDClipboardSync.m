#import "LDClipboardSync.h"
#import <CommonCrypto/CommonDigest.h>

@interface LDClipboardSync ()
@property (nonatomic, strong, nullable) NSTimer *timer;
@property (nonatomic, assign) NSInteger lastChangeCount;
@property (nonatomic, copy) NSString *lastDigestHex;
@end

@implementation LDClipboardSync

- (instancetype)init {
    self = [super init];
    if (self) {
        _enabled = YES;
        _lastDigestHex = @"";
    }
    return self;
}

- (void)dealloc {
    [self stop];
}

- (void)start {
    [self stop];
    self.lastDigestHex = @"";
    self.lastChangeCount = NSPasteboard.generalPasteboard.changeCount;
    __weak typeof(self) weakSelf = self;
    self.timer = [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *timer) {
        [weakSelf poll];
    }];
    self.timer.tolerance = 0.25;
}

- (void)stop {
    [self.timer invalidate];
    self.timer = nil;
}

- (void)applyRemoteKind:(uint8_t)kind content:(NSData *)content {
    if (!self.enabled || content.length == 0) return;
    NSString *digest = [self sha256Hex:content kind:kind];
    if ([digest isEqualToString:self.lastDigestHex]) return;

    NSPasteboard *pb = NSPasteboard.generalPasteboard;
    if (kind == LDClipboardText) {
        NSString *str = [[NSString alloc] initWithData:content encoding:NSUTF8StringEncoding];
        if (!str) return;
        self.lastDigestHex = digest;
        [pb clearContents];
        [pb setString:str forType:NSPasteboardTypeString];
        self.lastChangeCount = pb.changeCount;
    } else if (kind == LDClipboardPNG) {
        self.lastDigestHex = digest;
        [pb clearContents];
        [pb setData:content forType:NSPasteboardTypePNG];
        self.lastChangeCount = pb.changeCount;
    }
}

- (void)poll {
    if (!self.enabled || !self.onLocalChange) return;
    NSPasteboard *pb = NSPasteboard.generalPasteboard;
    NSInteger cc = pb.changeCount;
    if (cc == self.lastChangeCount) return;
    self.lastChangeCount = cc;

    NSString *str = [pb stringForType:NSPasteboardTypeString];
    if (str.length > 0) {
        NSData *data = [str dataUsingEncoding:NSUTF8StringEncoding];
        if (data.length > 0 && data.length <= 2 * 1024 * 1024) {
            NSString *digest = [self sha256Hex:data kind:LDClipboardText];
            if (![digest isEqualToString:self.lastDigestHex]) {
                self.lastDigestHex = digest;
                self.onLocalChange(LDClipboardText, data);
            }
            return;
        }
    }

    NSData *png = [pb dataForType:NSPasteboardTypePNG];
    if (png.length > 0 && png.length <= 10 * 1024 * 1024) {
        NSString *digest = [self sha256Hex:png kind:LDClipboardPNG];
        if (![digest isEqualToString:self.lastDigestHex]) {
            self.lastDigestHex = digest;
            self.onLocalChange(LDClipboardPNG, png);
        }
        return;
    }

    // Unsupported pasteboard content (e.g. Finder file / TIFF): clear digest so copying previous text again syncs
    self.lastDigestHex = @"";
}

- (NSString *)sha256Hex:(NSData *)data kind:(uint8_t)kind {
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    CC_SHA256_Update(&ctx, &kind, 1);
    CC_SHA256_Update(&ctx, data.bytes, (CC_LONG)data.length);
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &ctx);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        [hex appendFormat:@"%02x", digest[i]];
    }
    return hex;
}

@end
