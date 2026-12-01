// YouRecap: a "Your Recap" section in YouTube settings that opens the in-app
// Recap page (browse ID FErecap_landing) even when YouTube does not show the
// banner on the You tab. The page itself is still served by YouTube, so it can
// only show a Recap that exists for the signed-in account.
//
// Plain Objective-C runtime (no Logos), so it also builds with bare clang.
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

static NSString *const kRecapBrowseID = @"FErecap_landing";
static const NSInteger kSection = 21061;

static BOOL IsRussian(void) {
    return [NSLocale.preferredLanguages.firstObject ?: @"en" hasPrefix:@"ru"];
}
#define L(en, ru) (IsRussian() ? (ru) : (en))

#define MSG(ret, ...) ((ret (*)(__VA_ARGS__))objc_msgSend)

static IMP Swizzle(Class cls, SEL sel, IMP imp) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) { NSLog(@"[YouRecap] missing %s %@", class_getName(cls), NSStringFromSelector(sel)); return NULL; }
    return method_setImplementation(m, imp);
}

#pragma mark - Opening the page

static void OpenRecap(UIViewController *settings) {
    void (^open)(void) = ^{
        Class cmdClass = objc_getClass("YTICommand");
        id command = MSG(id, id, SEL, NSString *)(cmdClass, NSSelectorFromString(@"browseNavigationEndpointWithBrowseID:"), kRecapBrowseID);
        UIViewController *top = MSG(id, id, SEL)(objc_getClass("YTUIUtils"), NSSelectorFromString(@"topViewControllerForPresenting"));
        id event = MSG(id, id, SEL, id, UIView *, id, BOOL, id)(objc_getClass("YTCommandResponderEvent"),
            NSSelectorFromString(@"eventWithCommand:fromView:entry:sendClick:firstResponder:"), command, top.view, nil, NO, top);
        MSG(void, id, SEL)(event, NSSelectorFromString(@"send"));
    };
    UIViewController *presenter = settings.navigationController.presentingViewController ?: settings.presentingViewController;
    if (presenter) [presenter dismissViewControllerAnimated:YES completion:open];
    else open();
}

#pragma mark - Settings section

static void (*origUpdateSection)(id, SEL, NSUInteger, id);
static void UpdateSection(id self, SEL _cmd, NSUInteger category, id entry) {
    if (category != kSection) { origUpdateSection(self, _cmd, category, entry); return; }
    UIViewController *delegate = [self valueForKey:@"_dataDelegate"];
    Class itemClass = objc_getClass("YTSettingsSectionItem");
    BOOL (^select)(id, NSUInteger) = ^BOOL(id cell, NSUInteger arg) { OpenRecap(delegate); return YES; };
    id item = MSG(id, id, SEL, NSString *, NSString *, NSString *, id, id)(itemClass,
        NSSelectorFromString(@"itemWithTitle:titleDescription:accessibilityIdentifier:detailTextBlock:selectBlock:"),
        L(@"Open Your Recap", @"Открыть итоги года"),
        L(@"Opens the Recap page even if YouTube hides the banner on the You tab.",
          @"Открывает страницу итогов, даже если YouTube не показывает баннер на вкладке «Вы»."),
        nil, nil, select);
    NSMutableArray *items = [NSMutableArray arrayWithObject:item];
    NSString *title = L(@"Your Recap", @"Итоги года");
    SEL withIcon = NSSelectorFromString(@"setSectionItems:forCategory:title:icon:titleDescription:headerHidden:");
    if ([delegate respondsToSelector:withIcon]) {
        id icon = [objc_getClass("YTIIcon") new];
        [icon setValue:@(950) forKey:@"iconType"]; // YT_SPARKLE_FILLED
        MSG(void, id, SEL, id, NSInteger, NSString *, id, NSString *, BOOL)(delegate, withIcon, items, kSection, title, icon, nil, NO);
    } else {
        MSG(void, id, SEL, id, NSInteger, NSString *, NSString *, BOOL)(delegate,
            NSSelectorFromString(@"setSectionItems:forCategory:title:titleDescription:headerHidden:"), items, kSection, title, nil, NO);
    }
}

#pragma mark - Where the section appears

// With YouGroupSettings, the "Tweaks" group lists only categories from its
// +[YTSettingsGroupData tweaks] array, so register there.
static BOOL RegisterWithYouGroupSettings(void) {
    Class group = objc_getClass("YTSettingsGroupData");
    if (!class_getClassMethod(group, NSSelectorFromString(@"tweaks"))) return NO;
    NSMutableArray *tweaks = MSG(id, id, SEL)(group, NSSelectorFromString(@"tweaks"));
    if ([tweaks isKindOfClass:[NSMutableArray class]] && ![tweaks containsObject:@(kSection)])
        [tweaks addObject:@(kSection)];
    return YES;
}

static NSArray *(*origCategoryOrder)(id, SEL);
static NSArray *CategoryOrder(id self, SEL _cmd) {
    NSArray *order = origCategoryOrder(self, _cmd);
    if (RegisterWithYouGroupSettings() || [order containsObject:@(kSection)]) return order;
    NSUInteger i = [order indexOfObject:@(1)];
    if (i == NSNotFound) return order;
    NSMutableArray *m = order.mutableCopy;
    [m insertObject:@(kSection) atIndex:i + 1];
    return m.copy;
}

static NSArray *(*origOrderedCategories)(id, SEL);
static NSArray *OrderedCategories(id self, SEL _cmd) {
    NSArray *cats = origOrderedCategories(self, _cmd);
    if (RegisterWithYouGroupSettings()) return cats;
    if (MSG(NSUInteger, id, SEL)(self, NSSelectorFromString(@"type")) != 1 || [cats containsObject:@(kSection)]) return cats;
    NSMutableArray *m = cats.mutableCopy;
    [m insertObject:@(kSection) atIndex:0];
    return m.copy;
}

__attribute__((constructor)) static void YouRecapInit(void) {
    origUpdateSection = (void *)Swizzle(objc_getClass("YTSettingsSectionItemManager"),
                                        NSSelectorFromString(@"updateSectionForCategory:withEntry:"), (IMP)UpdateSection);
    origOrderedCategories = (void *)Swizzle(objc_getClass("YTSettingsGroupData"),
                                            NSSelectorFromString(@"orderedCategories"), (IMP)OrderedCategories);
    origCategoryOrder = (void *)Swizzle(object_getClass(objc_getClass("YTAppSettingsPresentationData")),
                                        NSSelectorFromString(@"settingsCategoryOrder"), (IMP)CategoryOrder);
    // Other tweaks' constructors may run after ours; register once everything is loaded.
    dispatch_async(dispatch_get_main_queue(), ^{ RegisterWithYouGroupSettings(); });
}
