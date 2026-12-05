#import <Cocoa/Cocoa.h>
#import "LDAppDelegate.h"

int main(int argc, const char * argv[]) {
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        LDAppDelegate *delegate = [[LDAppDelegate alloc] init];
        app.delegate = delegate;
        [app run];
    }
    return 0;
}
