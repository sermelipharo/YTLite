// YTSkipContentWarning: skips YouTube's "This video may be inappropriate for some users"
// screen by telling YouTube the user already confirmed it once. YouTube then sends
// contentCheckOk/racyCheckOk with its player and watch-next requests. This is the same
// flag YouTube stores after tapping "I understand and wish to proceed". Age-restricted
// videos that need a signed-in adult account are not affected.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>

static void AlwaysYes(const char *clsName, const char *selName) {
    Class cls = objc_getClass(clsName);
    SEL sel = sel_registerName(selName);
    Method m = cls ? class_getInstanceMethod(cls, sel) : NULL;
    if (!m) { NSLog(@"[YTSkipContentWarning] no -[%s %s]", clsName, selName); return; }
    method_setImplementation(m, imp_implementationWithBlock(^BOOL(__unused id self) { return YES; }));
}

__attribute__((constructor)) static void YTSkipContentWarningInit(void) {
    AlwaysYes("YTUserDefaults", "isAdultContentConfirmed");
    AlwaysYes("YTSettingsImpl", "isAdultContentConfirmed");
    AlwaysYes("YTInnerTubeConfig", "isAdultContentConfirmed");
    AlwaysYes("YTPlayerRequestFactoryImpl", "adultContentConfirmed");
    AlwaysYes("YTWatchService", "adultContentConfirmed");
}
