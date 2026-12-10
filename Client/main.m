#import <Cocoa/Cocoa.h>
#import "LDAppDelegate.h"
#import "LDLogger.h"

static void LDUncaughtExceptionHandler(NSException *ex) {
    LDLogError(@"UNCAUGHT EXCEPTION: %@ | reason=%@ | stack=%@",
               ex.name, ex.reason, ex.callStackSymbols);
}

int main(int argc, const char * argv[]) {
    NSSetUncaughtExceptionHandler(&LDUncaughtExceptionHandler);
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        LDAppDelegate *delegate = [[LDAppDelegate alloc] init];
        app.delegate = delegate;
        [app run];
    }
    return 0;
}
