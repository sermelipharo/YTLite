// YouRecap: a "Your Recap" entry in YouTube settings that opens the in-app
// Recap page (browse ID FErecap_landing) even when YouTube does not show the
// banner on the You tab. The page itself is still served by YouTube, so it can
// only show a Recap that exists for the signed-in account.
#import <objc/runtime.h>
#import <YouTubeHeader/YTCommandResponderEvent.h>
#import <YouTubeHeader/YTICommand.h>
#import <YouTubeHeader/YTIIcon.h>
#import <YouTubeHeader/YTSettingsGroupData.h>
#import <YouTubeHeader/YTSettingsSectionItem.h>
#import <YouTubeHeader/YTSettingsSectionItemManager.h>
#import <YouTubeHeader/YTSettingsViewController.h>
#import <YouTubeHeader/YTUIUtils.h>

static NSString *const kRecapBrowseID = @"FErecap_landing";
static const NSInteger YouRecapSection = 21061;

@interface YTAppSettingsPresentationData : NSObject
+ (NSArray <NSNumber *> *)settingsCategoryOrder;
@end

static BOOL IsRussian(void) {
    NSString *lang = NSLocale.preferredLanguages.firstObject ?: @"en";
    return [lang hasPrefix:@"ru"];
}
#define L(en, ru) (IsRussian() ? (ru) : (en))

static void OpenRecap(UIViewController *settings) {
    void (^open)(void) = ^{
        YTICommand *command = [%c(YTICommand) browseNavigationEndpointWithBrowseID:kRecapBrowseID];
        UIViewController *top = [%c(YTUIUtils) topViewControllerForPresenting];
        [[%c(YTCommandResponderEvent) eventWithCommand:command fromView:top.view entry:nil sendClick:NO firstResponder:top] send];
    };
    UIViewController *presenter = settings.navigationController.presentingViewController ?: settings.presentingViewController;
    if (presenter)
        [presenter dismissViewControllerAnimated:YES completion:open];
    else
        open();
}

@interface YTSettingsSectionItemManager (YouRecap)
- (void)updateYouRecapSectionWithEntry:(id)entry;
@end

%hook YTAppSettingsPresentationData
+ (NSArray <NSNumber *> *)settingsCategoryOrder {
    NSArray <NSNumber *> *order = %orig;
    NSUInteger insertIndex = [order indexOfObject:@(1)];
    if (insertIndex == NSNotFound || [order containsObject:@(YouRecapSection)]) return order;
    NSMutableArray <NSNumber *> *mutableOrder = order.mutableCopy;
    [mutableOrder insertObject:@(YouRecapSection) atIndex:insertIndex + 1];
    return mutableOrder.copy;
}
%end

%hook YTSettingsGroupData
- (NSArray <NSNumber *> *)orderedCategories {
    if (self.type != 1 || class_getClassMethod(objc_getClass("YTSettingsGroupData"), @selector(tweaks)))
        return %orig;
    NSMutableArray *categories = %orig.mutableCopy;
    if (![categories containsObject:@(YouRecapSection)])
        [categories insertObject:@(YouRecapSection) atIndex:0];
    return categories.copy;
}
%end

%hook YTSettingsSectionItemManager
%new(v@:@)
- (void)updateYouRecapSectionWithEntry:(id)entry {
    YTSettingsViewController *delegate = [self valueForKey:@"_dataDelegate"];
    YTSettingsSectionItem *open = [%c(YTSettingsSectionItem)
        itemWithTitle:L(@"Open Your Recap", @"Открыть итоги года")
        titleDescription:L(@"Opens the Recap page even if YouTube hides the banner on the You tab.",
                           @"Открывает страницу итогов, даже если YouTube не показывает баннер на вкладке «Вы».")
        accessibilityIdentifier:nil
        detailTextBlock:nil
        selectBlock:^BOOL (YTSettingsCell *cell, NSUInteger arg1) {
            OpenRecap(delegate);
            return YES;
        }];
    NSMutableArray *items = [NSMutableArray arrayWithObject:open];
    NSString *title = L(@"Your Recap", @"Итоги года");
    if ([delegate respondsToSelector:@selector(setSectionItems:forCategory:title:icon:titleDescription:headerHidden:)]) {
        YTIIcon *icon = [%c(YTIIcon) new];
        icon.iconType = YT_SPARKLE_FILLED;
        [delegate setSectionItems:items forCategory:YouRecapSection title:title icon:icon titleDescription:nil headerHidden:NO];
    } else
        [delegate setSectionItems:items forCategory:YouRecapSection title:title titleDescription:nil headerHidden:NO];
}

- (void)updateSectionForCategory:(NSUInteger)category withEntry:(id)entry {
    if (category == YouRecapSection) {
        [self updateYouRecapSectionWithEntry:entry];
        return;
    }
    %orig;
}
%end
