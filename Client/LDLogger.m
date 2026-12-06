#import "LDLogger.h"

static const unsigned long long kLDMaxLogBytes = 512ULL * 1024ULL;

static NSObject *LDLogLock(void) {
    static NSObject *lockObj = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        lockObj = [[NSObject alloc] init];
    });
    return lockObj;
}

static BOOL LDLogIsDisabled(void) {
    static BOOL disabled = NO;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *name = NSProcessInfo.processInfo.processName ?: @"";
        disabled = [name isEqualToString:@"LoopbackTest"];
    });
    return disabled;
}

static NSString *LDLogFilePath(void) {
    static NSString *path = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSArray<NSString *> *dirs = NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES);
        NSString *lib = dirs.firstObject ?: [NSHomeDirectory() stringByAppendingPathComponent:@"Library"];
        NSString *logsDir = [lib stringByAppendingPathComponent:@"Logs"];
        path = [logsDir stringByAppendingPathComponent:@"LanDeskClient.log"];
    });
    return path;
}

static NSDateFormatter *LDLogDateFormatter(void) {
    static NSDateFormatter *fmt = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        fmt = [[NSDateFormatter alloc] init];
        fmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        fmt.dateFormat = @"yyyy-MM-dd HH:mm:ss.SSS";
    });
    return fmt;
}

static void LDLogWrite(NSString *level, NSString *msg) {
    if (LDLogIsDisabled()) return;
    @synchronized(LDLogLock()) {
        NSString *path = LDLogFilePath();
        NSString *dir = [path stringByDeletingLastPathComponent];
        NSFileManager *fm = NSFileManager.defaultManager;
        if (![fm fileExistsAtPath:dir]) {
            [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        }

        NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
        unsigned long long size = [attrs[NSFileSize] unsignedLongLongValue];
        if (size >= kLDMaxLogBytes) {
            NSString *backup = [path stringByAppendingString:@".1"];
            [fm removeItemAtPath:backup error:nil];
            [fm moveItemAtPath:path toPath:backup error:nil];
        }

        NSString *ts = [LDLogDateFormatter() stringFromDate:[NSDate date]];
        NSString *line = [NSString stringWithFormat:@"%@ [Client][%@] %@\n", ts, level, msg];
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        if (!data) return;

        if (![fm fileExistsAtPath:path]) {
            [fm createFileAtPath:path contents:data attributes:nil];
            return;
        }
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
        if (fh) {
            [fh seekToEndOfFile];
            [fh writeData:data];
            [fh closeFile];
        }
    }
}

void LDLogInfo(NSString *fmt, ...) {
    va_list args;
    va_start(args, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    LDLogWrite(@"INFO", msg);
}

void LDLogError(NSString *fmt, ...) {
    va_list args;
    va_start(args, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    NSLog(@"LanDeskClient: %@", msg);
    LDLogWrite(@"ERROR", msg);
}
