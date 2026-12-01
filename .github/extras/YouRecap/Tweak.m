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

#pragma mark - Watch history export (for a self-made recap)

// The OAuth and visitor headers the app sends to the YouTube API (youtubei). Memory only.
static NSString *gAuth, *gVisitor;

static BOOL IsYouTubeAPI(NSURL *url) {
    NSString *host = url.host.lowercaseString;
    return [url.path containsString:@"/youtubei/"] &&
        ([host hasSuffix:@"youtubei.googleapis.com"] || [host hasSuffix:@"youtube.com"]);
}

static void (*origSetValue)(id, SEL, NSString *, NSString *);
static void CaptureSetValue(NSMutableURLRequest *self, SEL _cmd, NSString *value, NSString *field) {
    origSetValue(self, _cmd, value, field);
    if (!value || !field || !IsYouTubeAPI(self.URL)) return;
    NSString *lower = field.lowercaseString;
    if ([lower isEqualToString:@"authorization"] && [value hasPrefix:@"Bearer "]) gAuth = value;
    else if ([lower isEqualToString:@"x-goog-visitor-id"]) gVisitor = value;
}

static NSString *ExportDir(void);
// The active channel travels in the protobuf body as context(1).user(3).onBehalfOfUser(3).
static NSString *gOnBehalfOf;

static BOOL ReadVarint(const uint8_t **p, const uint8_t *end, uint64_t *out) {
    uint64_t v = 0; int shift = 0;
    while (*p < end && shift < 64) {
        uint8_t b = *(*p)++;
        v |= (uint64_t)(b & 0x7f) << shift;
        if (!(b & 0x80)) { *out = v; return YES; }
        shift += 7;
    }
    return NO;
}

// Finds the first length-delimited field `num` in [p, end); returns its bytes.
static BOOL FindField(const uint8_t *p, const uint8_t *end, uint32_t num, const uint8_t **outP, size_t *outLen) {
    while (p < end) {
        uint64_t key, len;
        if (!ReadVarint(&p, end, &key)) return NO;
        switch (key & 7) {
            case 0: if (!ReadVarint(&p, end, &len)) return NO; break;
            case 1: p += 8; break;
            case 5: p += 4; break;
            case 2:
                if (!ReadVarint(&p, end, &len) || len > (uint64_t)(end - p)) return NO;
                if ((key >> 3) == num) { *outP = p; *outLen = (size_t)len; return YES; }
                p += len; break;
            default: return NO;
        }
    }
    return NO;
}

static void (*origSetBody)(id, SEL, NSData *);
static void CaptureSetBody(NSMutableURLRequest *self, SEL _cmd, NSData *body) {
    origSetBody(self, _cmd, body);
    if (body.length < 4 || !IsYouTubeAPI(self.URL)) return;
    if ([[self valueForHTTPHeaderField:@"Content-Encoding"] containsString:@"gzip"]) return;
    const uint8_t *p = body.bytes, *end = p + body.length, *ctx, *user, *obo;
    size_t ctxLen, userLen, oboLen;
    if (!FindField(p, end, 1, &ctx, &ctxLen)) return;
    if (!FindField(ctx, ctx + ctxLen, 3, &user, &userLen)) { gOnBehalfOf = nil; return; }
    if (!FindField(user, user + userLen, 3, &obo, &oboLen)) { gOnBehalfOf = nil; return; }
    NSString *v = [[NSString alloc] initWithBytes:obo length:oboLen encoding:NSUTF8StringEncoding];
    if (v.length) gOnBehalfOf = v;
}

static NSString *ExportDir(void) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    return [docs stringByAppendingPathComponent:@"recap-history"];
}

static void ExportLog(NSString *line) {
    NSString *path = [ExportDir() stringByAppendingPathComponent:@"log.txt"];
    NSFileHandle *h = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!h) { [[NSFileManager defaultManager] createFileAtPath:path contents:nil attributes:nil]; h = [NSFileHandle fileHandleForWritingAtPath:path]; }
    [h seekToEndOfFile];
    [h writeData:[[NSString stringWithFormat:@"%@ %@\n", [NSDate date], line] dataUsingEncoding:NSUTF8StringEncoding]];
    [h closeFile];
}

static void FindContinuation(id obj, NSString **out) {
    if ([obj isKindOfClass:[NSDictionary class]]) {
        NSDictionary *d = obj;
        id cc = d[@"continuationCommand"];
        if ([cc isKindOfClass:[NSDictionary class]] && [cc[@"token"] isKindOfClass:[NSString class]]) *out = cc[@"token"];
        id nc = d[@"nextContinuationData"];
        if ([nc isKindOfClass:[NSDictionary class]] && [nc[@"continuation"] isKindOfClass:[NSString class]]) *out = nc[@"continuation"];
        for (id v in d.allValues) FindContinuation(v, out);
    } else if ([obj isKindOfClass:[NSArray class]]) {
        for (id v in obj) FindContinuation(v, out);
    }
}

static NSDictionary *ClientContext(NSString *name) {
    NSString *lang = [NSLocale.preferredLanguages.firstObject componentsSeparatedByString:@"-"].firstObject ?: @"en";
    NSString *gl = [NSLocale.currentLocale objectForKey:NSLocaleCountryCode] ?: @"US";
    NSDictionary *versions = @{@"WEB": @"2.20261125.01.00", @"MWEB": @"2.20261125.01.00", @"TVHTML5": @"7.20261125.19.00"};
    return @{@"client": @{@"clientName": name, @"clientVersion": versions[name], @"hl": lang, @"gl": gl}};
}

// Returns parsed JSON or nil; sync, call off the main thread.
static NSDictionary *Browse(NSString *client, NSDictionary *extra, NSInteger *status) {
    NSMutableDictionary *body = [extra mutableCopy];
    NSMutableDictionary *context = [ClientContext(client) mutableCopy];
    if (gOnBehalfOf) context[@"user"] = @{@"onBehalfOfUser": gOnBehalfOf};
    body[@"context"] = context;
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://www.youtube.com/youtubei/v1/browse?prettyPrint=false"]];
    req.HTTPMethod = @"POST";
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    // Set every header after creation so other tweaks' request hooks cannot change them.
    NSMutableDictionary *headers = [@{@"Content-Type": @"application/json", @"Authorization": gAuth ?: @"",
                                      @"User-Agent": @"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15",
                                      @"Origin": @"https://www.youtube.com", @"X-Origin": @"https://www.youtube.com"} mutableCopy];
    if (gVisitor) headers[@"X-Goog-Visitor-Id"] = gVisitor;
    req.allHTTPHeaderFields = headers;
    __block NSData *data = nil; __block NSInteger code = 0;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        data = d; code = [(NSHTTPURLResponse *)r statusCode];
        if (e) ExportLog([NSString stringWithFormat:@"%@ error %@", client, e.localizedDescription]);
        dispatch_semaphore_signal(sem);
    }] resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC));
    if (status) *status = code;
    if (code != 200) {
        NSString *snippet = data ? [[NSString alloc] initWithData:[data subdataWithRange:NSMakeRange(0, MIN(data.length, 300))] encoding:NSUTF8StringEncoding] : @"";
        ExportLog([NSString stringWithFormat:@"%@ HTTP %ld %@", client, (long)code, snippet]);
        return nil;
    }
    return [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
}

static void ExportHistory(UIViewController *presenter, NSInteger maxPages) {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:L(@"Collecting history", @"Собираю историю")
                                                                   message:@"…" preferredStyle:UIAlertControllerStyleAlert];
    __block BOOL cancelled = NO;
    [alert addAction:[UIAlertAction actionWithTitle:L(@"Stop", @"Остановить") style:UIAlertActionStyleCancel handler:^(UIAlertAction *a) { cancelled = YES; }]];
    [presenter presentViewController:alert animated:YES completion:nil];
    void (^status)(NSString *) = ^(NSString *m) { dispatch_async(dispatch_get_main_queue(), ^{ alert.message = m; }); };

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        [fm removeItemAtPath:ExportDir() error:nil];
        [fm createDirectoryAtPath:ExportDir() withIntermediateDirectories:YES attributes:nil error:nil];
        ExportLog([NSString stringWithFormat:@"start, auth %@, visitor %@, channel %@", gAuth ? @"captured" : @"MISSING",
                   gVisitor ? @"yes" : @"no", gOnBehalfOf ? @"brand (onBehalfOfUser)" : @"default"]);
        NSString *client = nil; NSDictionary *page = nil; NSInteger code = 0;
        for (NSString *c in @[@"WEB", @"MWEB", @"TVHTML5"]) {
            page = Browse(c, @{@"browseId": @"FEhistory"}, &code);
            ExportLog([NSString stringWithFormat:@"try %@ -> %ld", c, (long)code]);
            if (page) { client = c; break; }
        }
        NSInteger n = 0;
        while (page && !cancelled && n < maxPages) {
            n++;
            NSData *raw = [NSJSONSerialization dataWithJSONObject:page options:0 error:nil];
            [raw writeToFile:[ExportDir() stringByAppendingPathComponent:[NSString stringWithFormat:@"page-%04ld.json", (long)n]] atomically:YES];
            status([NSString stringWithFormat:L(@"Page %ld (%@)", @"Страница %ld (%@)"), (long)n, client]);
            NSString *token = nil; FindContinuation(page, &token);
            if (!token) { ExportLog(@"no continuation, done"); break; }
            page = Browse(client, @{@"continuation": token}, &code);
        }
        ExportLog([NSString stringWithFormat:@"finished: %ld pages via %@%@", (long)n, client ?: @"-", cancelled ? @" (stopped)" : @""]);
        dispatch_async(dispatch_get_main_queue(), ^{
            alert.title = L(@"Done", @"Готово");
            alert.message = [NSString stringWithFormat:L(@"%ld pages saved", @"Сохранено страниц: %ld"), (long)n];
        });
    });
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
    BOOL (^collect)(id, NSUInteger) = ^BOOL(id cell, NSUInteger arg) { ExportHistory(delegate, 5000); return YES; };
    id collectItem = MSG(id, id, SEL, NSString *, NSString *, NSString *, id, id)(itemClass,
        NSSelectorFromString(@"itemWithTitle:titleDescription:accessibilityIdentifier:detailTextBlock:selectBlock:"),
        L(@"Collect watch history", @"Собрать историю просмотров"),
        L(@"Saves your watch history to the app's Documents for a self-made recap.",
          @"Сохраняет историю просмотров в Documents приложения для своего рекапа."),
        nil, nil, collect);
    NSMutableArray *items = [NSMutableArray arrayWithObjects:item, collectItem, nil];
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
    origSetValue = (void *)Swizzle([NSMutableURLRequest class], @selector(setValue:forHTTPHeaderField:), (IMP)CaptureSetValue);
    origSetBody = (void *)Swizzle([NSMutableURLRequest class], @selector(setHTTPBody:), (IMP)CaptureSetBody);
    // Other tweaks' constructors may run after ours; register once everything is loaded.
    dispatch_async(dispatch_get_main_queue(), ^{ RegisterWithYouGroupSettings(); });
}
