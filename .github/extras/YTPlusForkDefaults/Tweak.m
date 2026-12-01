// Fork-only defaults for YouTube Plus (com.dvntm.ytlite).
// Applied once per settings domain, so the user can still change them later
// in YouTube Plus settings. A "Reset settings" clears the marker and the
// fork defaults are applied again on the next launch.
#import <Foundation/Foundation.h>

static NSString *const kSuiteName = @"com.dvntm.ytlite";
static NSString *const kMarkerKey = @"YTPlusFork.DefaultsApplied.v1";

__attribute__((constructor)) static void YTPlusForkDefaultsInit(void) {
    @autoreleasepool {
        NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:kSuiteName];
        if ([defaults boolForKey:kMarkerKey]) return;

        // Donation reminder: off by default.
        [defaults setBool:YES forKey:@"NoDonationReminder"];

        [defaults setBool:YES forKey:kMarkerKey];
    }
}
