// YTPlusCompat: restores Objective-C methods that YouTube Plus 5.2b4 calls but
// newer YouTube builds no longer have, so the free 5.2b4 keeps working there.
// Plain runtime code (no hooking library); logs to Documents/ytplus-compat.log.
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <mach-o/dyld.h>
#import <mach-o/getsect.h>
#import <string.h>

static NSFileHandle *gLog;

static void CLog(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);
static void CLog(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"[YTPlusCompat] %@", s);
    if (!gLog) return;
    @synchronized (gLog) {
        [gLog writeData:[[NSString stringWithFormat:@"%@ %@\n", [NSDate date], s] dataUsingEncoding:NSUTF8StringEncoding]];
    }
}

static void OpenLog(void) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString *path = [docs stringByAppendingPathComponent:@"ytplus-compat.log"];
    // Append across launches; start over once the log grows past 256 KB.
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
    if (!attrs || attrs.fileSize > 256 * 1024)
        [[NSFileManager defaultManager] createFileAtPath:path contents:nil attributes:nil];
    gLog = [NSFileHandle fileHandleForWritingAtPath:path];
    [gLog seekToEndOfFile];
}

#pragma mark - Protobuf extension lookup

// GPBExtensionRegistry keeps CFDictionary<Class, CFDictionary<fieldNumber, GPBExtensionDescriptor>>.
static id FindExtensionInRegistry(id registry, NSString *singletonName) {
    if (!registry) return nil;
    Ivar ivar = class_getInstanceVariable(object_getClass(registry), "mutableClassMap_");
    if (!ivar) return nil;
    CFDictionaryRef map = *(CFDictionaryRef *)((uint8_t *)(__bridge void *)registry + ivar_getOffset(ivar));
    if (!map) return nil;
    __block id found = nil;
    [(__bridge NSDictionary *)map enumerateKeysAndObjectsUsingBlock:^(id cls, id inner, BOOL *stop) {
        if (![inner isKindOfClass:[NSDictionary class]]) return;
        for (id desc in [(NSDictionary *)inner allValues]) {
            if ([desc respondsToSelector:@selector(singletonName)] &&
                [[desc performSelector:@selector(singletonName)] isEqualToString:singletonName]) {
                found = desc; *stop = YES; return;
            }
        }
    }];
    return found;
}

// Finds the static GPBExtensionDescription in the main binary by the pointer to
// its singleton name and builds a descriptor from it.
static id DescriptorFromStaticDescription(NSString *singletonName) {
    const struct mach_header_64 *mh = (const struct mach_header_64 *)_dyld_get_image_header(0);
    unsigned long csSize = 0, dataSize = 0;
    const char *cs = (const char *)getsectiondata(mh, "__TEXT", "__cstring", &csSize);
    const uint8_t *data = getsectiondata(mh, "__DATA", "__data", &dataSize);
    if (!cs || !data) return nil;
    const char *name = singletonName.UTF8String;
    size_t len = strlen(name) + 1;
    const char *str = NULL;
    for (const char *p = cs; p + len <= cs + csSize; p += strlen(p) + 1) {
        if (memcmp(p, name, len) == 0) { str = p; break; }
    }
    if (!str) { CLog(@"%@: name not in __cstring", singletonName); return nil; }
    for (unsigned long off = 8; off + 8 <= dataSize; off += 8) {
        if (*(const char *const *)(data + off) != str) continue;
        void *desc = (void *)(data + off - 8); // singletonName is the 2nd field
        Class cls = objc_getClass("GPBExtensionDescriptor");
        SEL init = NSSelectorFromString(@"initWithSupportedExtensionDescription:");
        if (![cls instancesRespondToSelector:init]) { CLog(@"no %@", NSStringFromSelector(init)); return nil; }
        id d = ((id (*)(id, SEL, void *))objc_msgSend)([cls alloc], init, desc);
        CLog(@"%@: built from static description, field %u", singletonName,
             ((unsigned (*)(id, SEL))objc_msgSend)(d, @selector(fieldNumber)));
        return d;
    }
    CLog(@"%@: no description references the name", singletonName);
    return nil;
}

static id FindExtension(NSString *singletonName, const char *extendedClass, long long fieldNumber) {
    Class regClass = objc_getClass("GPBExtensionRegistry");
    id global = [regClass respondsToSelector:@selector(globalExtensionRegistry)]
        ? ((id (*)(id, SEL))objc_msgSend)(regClass, @selector(globalExtensionRegistry)) : nil;
    Class ext = objc_getClass(extendedClass);
    if (global && ext && [ext respondsToSelector:@selector(descriptor)]) {
        id msgDesc = ((id (*)(id, SEL))objc_msgSend)(ext, @selector(descriptor));
        id found = ((id (*)(id, SEL, id, long long))objc_msgSend)(global, NSSelectorFromString(@"extensionForDescriptor:fieldNumber:"), msgDesc, fieldNumber);
        if (found) { CLog(@"%@: from global registry (field %lld)", singletonName, fieldNumber); return found; }
    }
    id found = FindExtensionInRegistry(global, singletonName);
    if (found) { CLog(@"%@: found in global registry map", singletonName); return found; }
    return DescriptorFromStaticDescription(singletonName);
}

// Adds +[cls sel] returning the extension descriptor with the given singleton name.
static void AddExtensionAccessor(const char *clsName, NSString *selName, NSString *singletonName,
                                 const char *extendedClass, long long fieldNumber) {
    Class cls = objc_getClass(clsName);
    if (!cls) { CLog(@"skip +[%s %@]: class missing", clsName, selName); return; }
    SEL sel = NSSelectorFromString(selName);
    Class meta = object_getClass(cls);
    if (class_getClassMethod(cls, sel)) { CLog(@"+[%s %@] exists", clsName, selName); return; }
    __block id cached = nil;
    __block BOOL looked = NO;
    IMP imp = imp_implementationWithBlock(^id(id self) {
        @synchronized (meta) {
            if (!looked) { cached = FindExtension(singletonName, extendedClass, fieldNumber); looked = YES; }
        }
        return cached;
    });
    class_addMethod(meta, sel, imp, "@@:");
    CLog(@"added +[%s %@]", clsName, selName);
}

// Adds -[cls oldSel] forwarding to -[cls newSel] when only the new name exists.
static void AddRenamedInstanceMethod(const char *clsName, NSString *oldName, NSString *newName) {
    Class cls = objc_getClass(clsName);
    if (!cls) { CLog(@"skip -[%s %@]: class missing", clsName, oldName); return; }
    SEL oldSel = NSSelectorFromString(oldName), newSel = NSSelectorFromString(newName);
    if (class_getInstanceMethod(cls, oldSel)) { CLog(@"-[%s %@] exists", clsName, oldName); return; }
    Method m = class_getInstanceMethod(cls, newSel);
    if (!m) { CLog(@"skip -[%s %@]: no -%@ either", clsName, oldName, newName); return; }
    class_addMethod(cls, oldSel, method_getImplementation(m), method_getTypeEncoding(m));
    CLog(@"added -[%s %@] -> %@", clsName, oldName, newName);
}

// Calls a getter returning float or double and gives the value as double (-1 if missing).
static double NumberGetter(id obj, SEL sel) {
    Method m = obj ? class_getInstanceMethod(object_getClass(obj), sel) : NULL;
    if (!m) return -1;
    char t[4] = {0};
    method_getReturnType(m, t, sizeof t);
    if (t[0] == 'f') return ((float (*)(id, SEL))objc_msgSend)(obj, sel);
    if (t[0] == 'd') return ((double (*)(id, SEL))objc_msgSend)(obj, sel);
    return -1;
}

// -[YTSingleVideoController playbackRate] is gone in YouTube 21.x; the rate now lives in
// activePlaybackRateModel.activeRate. YT Plus asks for it when the speed changes.
static void AddSingleVideoPlaybackRate(void) {
    Class cls = objc_getClass("YTSingleVideoController");
    SEL sel = @selector(playbackRate);
    if (!cls) { CLog(@"skip -[YTSingleVideoController playbackRate]: class missing"); return; }
    if (class_getInstanceMethod(cls, sel)) { CLog(@"-[YTSingleVideoController playbackRate] exists"); return; }
    SEL modelSel = NSSelectorFromString(@"activePlaybackRateModel");
    SEL rateSel = NSSelectorFromString(@"activeRate");
    IMP imp = imp_implementationWithBlock(^float(id self) {
        id model = [self respondsToSelector:modelSel] ? ((id (*)(id, SEL))objc_msgSend)(self, modelSel) : nil;
        double rate = NumberGetter(model, rateSel);
        return rate > 0 ? (float)rate : 1.0f;
    });
    class_addMethod(cls, sel, imp, "f16@0:8");
    CLog(@"added -[YTSingleVideoController playbackRate] -> activePlaybackRateModel.activeRate");

    // The setter went the same way: YT Plus applies its default speed through it.
    SEL setSel = @selector(setPlaybackRate:);
    SEL setModelSel = NSSelectorFromString(@"setActivePlaybackRateModel:");
    Class modelCls = objc_getClass("YTActivePlaybackRateModel");
    SEL initSel = NSSelectorFromString(@"initWithRate:");
    Method init = modelCls ? class_getInstanceMethod(modelCls, initSel) : NULL;
    if (class_getInstanceMethod(cls, setSel)) { CLog(@"-[YTSingleVideoController setPlaybackRate:] exists"); return; }
    if (!init || !class_getInstanceMethod(cls, setModelSel)) { CLog(@"skip -[YTSingleVideoController setPlaybackRate:]: no rate model API"); return; }
    char argType[4] = {0};
    method_getArgumentType(init, 2, argType, sizeof argType);
    const char rateType = argType[0];
    IMP setImp = imp_implementationWithBlock(^(id self, float rate) {
        id model = [modelCls alloc];
        if (rateType == 'd') model = ((id (*)(id, SEL, double))objc_msgSend)(model, initSel, rate);
        else if (rateType == 'f') model = ((id (*)(id, SEL, float))objc_msgSend)(model, initSel, rate);
        else return;
        ((void (*)(id, SEL, id))objc_msgSend)(self, setModelSel, model);
    });
    class_addMethod(cls, setSel, setImp, "v20@0:8f16");
    CLog(@"added -[YTSingleVideoController setPlaybackRate:] -> setActivePlaybackRateModel: (initWithRate: takes '%s')", argType);
}

#pragma mark - Download manager

static id KVGet(id obj, NSString *key) {
    if (!obj || ![obj respondsToSelector:NSSelectorFromString(key)]) return nil;
    @try { return [obj valueForKey:key]; } @catch (__unused NSException *e) { return nil; }
}


// Finds the on-screen YTPlayerViewController among the view controllers of all windows.
// With onScreen, only a player whose view is in a window counts; otherwise any player
// with a video (e.g. while a menu sheet covers it or it is minimized).
static UIViewController *FindPlayerVC(UIViewController *vc, BOOL onScreen, int depth) {
    if (!vc || depth > 30) return nil;
    if ([NSStringFromClass([vc class]) isEqualToString:@"YTPlayerViewController"] && vc.isViewLoaded &&
        (onScreen ? vc.view.window != nil : KVGet(vc, @"contentVideoID") != nil)) return vc;
    for (UIViewController *child in vc.childViewControllers) { UIViewController *r = FindPlayerVC(child, onScreen, depth + 1); if (r) return r; }
    return FindPlayerVC(vc.presentedViewController, onScreen, depth + 1);
}

static UIViewController *ActivePlayerVC(void) {
    for (int pass = 0; pass < 2; pass++) {
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                UIViewController *r = FindPlayerVC(w.rootViewController, pass == 0, 0);
                if (r) return r;
            }
        }
    }
    return nil;
}

// When the user last lifted a finger; YouTube also runs download commands on its own
// (e.g. to prefetch offline state for feed cards), and those must not open anything.
static CFAbsoluteTime gLastTouch;
static void TrackTouches(void) {
    SEL sel = @selector(sendEvent:);
    Method m = class_getInstanceMethod([UIApplication class], sel);
    typedef void (*Orig)(id, SEL, UIEvent *);
    Orig orig = (Orig)method_getImplementation(m);
    method_setImplementation(m, imp_implementationWithBlock(^(id self, UIEvent *event) {
        if (event.type == UIEventTypeTouches)
            for (UITouch *t in event.allTouches) if (t.phase == UITouchPhaseEnded) gLastTouch = CFAbsoluteTimeGetCurrent();
        orig(self, sel, event);
    }));
}

// Stands in for YTPlayerViewController when YT Plus's sheet is opened for a video that
// is not playing: answers the player response itself and forwards everything else
// (presenting the sheet, responder chain) to a real view controller.
@interface YTPCDownloadPlayerProxy : NSProxy
- (instancetype)initWithTarget:(id)target response:(id)response videoID:(NSString *)videoID;
@end

@implementation YTPCDownloadPlayerProxy {
    id _target, _response;
    NSString *_videoID;
}
- (instancetype)initWithTarget:(id)target response:(id)response videoID:(NSString *)videoID {
    _target = target; _response = response; _videoID = videoID;
    return self;
}
- (id)playerResponse { return _response; }
- (id)contentPlayerResponse { return _response; }
- (NSString *)contentVideoID { return _videoID; }
- (NSString *)currentVideoID { return _videoID; }
- (id)activeVideo { return nil; }
- (BOOL)respondsToSelector:(SEL)sel {
    if (sel == @selector(playerResponse) || sel == @selector(contentPlayerResponse) || sel == @selector(contentVideoID) ||
        sel == @selector(currentVideoID) || sel == @selector(activeVideo)) return YES;
    return [_target respondsToSelector:sel];
}
- (NSMethodSignature *)methodSignatureForSelector:(SEL)sel { return [_target methodSignatureForSelector:sel]; }
- (void)forwardInvocation:(NSInvocation *)inv { [inv invokeWithTarget:_target]; }
@end

// YouTube loads a video's player response with a request built by YTPlayerRequestFactoryImpl
// and sent by YTPlayerService. Both are created by YouTube's (Swift) injector when the
// first video plays; keep the instances to load responses for videos that do not play.
static __weak id gPlayerRequestFactory, gPlayerService;
static void CaptureInit(const char *clsName, SEL sel, __weak id *slot) {
    Class cls = objc_getClass(clsName);
    Method m = cls ? class_getInstanceMethod(cls, sel) : NULL;
    if (!m) { CLog(@"skip capture: no -[%s %@]", clsName, NSStringFromSelector(sel)); return; }
    IMP orig = method_getImplementation(m);
    const char *types = method_getTypeEncoding(m);
    unsigned args = method_getNumberOfArguments(m) - 2;
    IMP imp = NULL;
    if (args == 0) imp = imp_implementationWithBlock(^id(id self) { id o = ((id (*)(id, SEL))orig)(self, sel); *slot = o; return o; });
    else if (args == 3) imp = imp_implementationWithBlock(^id(id self, id a, id b, id c) { id o = ((id (*)(id, SEL, id, id, id))orig)(self, sel, a, b, c); *slot = o; return o; });
    if (imp) method_setImplementation(m, imp);
    CLog(@"capture -[%s %@]: %@", clsName, NSStringFromSelector(sel), imp ? @"hooked" : [NSString stringWithFormat:@"unsupported (%s)", types]);
}

static void CapturePlayerServices(void) {
    CaptureInit("YTPlayerRequestFactoryImpl", @selector(init), &gPlayerRequestFactory);
    CaptureInit("YTPlayerRequestFactoryImpl", NSSelectorFromString(@"initWithInnerTubeConfig:playerServiceConfig:playbackContextDecorators:"), &gPlayerRequestFactory);
    CaptureInit("YTPlayerService", @selector(init), &gPlayerService);
}

static void ShowSheet(UIViewController *playerVC, UIView *anchor) {
    // Diagnostics: does the player response carry direct stream URLs?
    id streaming = KVGet(KVGet(KVGet(playerVC, @"playerResponse"), @"playerData"), @"streamingData");
    NSUInteger total = 0, withURL = 0;
    for (id f in KVGet(streaming, @"adaptiveFormatsArray")) { total++; if ([KVGet(f, @"url") length]) withURL++; }
    CLog(@"download sheet: %lu adaptive formats, %lu with url, sabr url %d", (unsigned long)total, (unsigned long)withURL,
         [KVGet(streaming, @"serverAbrStreamingURL") length] > 0 || [KVGet(streaming, @"serverAbrStreamingUrl") length] > 0);
    Class helper = objc_getClass("DownloadMenuHelper");
    SEL show = NSSelectorFromString(@"showDownloadSheet:withSender:");
    if (![helper respondsToSelector:show]) { CLog(@"download: no DownloadMenuHelper"); return; }
    ((void (*)(id, SEL, id, id))objc_msgSend)(helper, show, playerVC, anchor ?: playerVC.view);
}

static void OpenThenShowSheet(NSString *videoID);

// Fetches the player response for a video that is not playing and shows the sheet with it.
static void FetchThenShowSheet(NSString *videoID) {
    id factory = gPlayerRequestFactory, service = gPlayerService;
    SEL build = NSSelectorFromString(@"innerTubeRequestForPlayerWithVideoID:playlistID:playlistIndex:playbackContext:forOffline:loggingContext:playerParams:proofOfOriginToken:");
    SEL wrap = NSSelectorFromString(@"requestForPlayerWithPlayerRequest:URLRequestProperties:");
    SEL send = NSSelectorFromString(@"makePlayerRequest:responseBlock:errorBlock:");
    if (![factory respondsToSelector:build] || ![factory respondsToSelector:wrap] || ![service respondsToSelector:send]) {
        CLog(@"download %@: no player request factory/service (%@, %@), opening the video", videoID, factory, service);
        OpenThenShowSheet(videoID);
        return;
    }
    id inner = ((id (*)(id, SEL, id, id, NSInteger, id, BOOL, id, id, id))objc_msgSend)(factory, build, videoID, nil, 0, nil, NO, nil, nil, nil);
    id request = inner ? ((id (*)(id, SEL, id, id))objc_msgSend)(factory, wrap, inner, nil) : nil;
    if (!request) { CLog(@"download %@: could not build the player request, opening the video", videoID); OpenThenShowSheet(videoID); return; }
    void (^done)(id) = ^(id response) {
        dispatch_async(dispatch_get_main_queue(), ^{
            id data = KVGet(response, @"playerData");
            NSUInteger formats = [KVGet(KVGet(data, @"streamingData"), @"adaptiveFormatsArray") count];
            CLog(@"download %@: fetched <%@>, %lu formats", videoID, NSStringFromClass([response class]), (unsigned long)formats);
            if (!formats) { OpenThenShowSheet(videoID); return; }
            UIViewController *top = ((id (*)(id, SEL))objc_msgSend)(objc_getClass("YTUIUtils"), NSSelectorFromString(@"topViewControllerForPresenting"));
            static YTPCDownloadPlayerProxy *proxy; // the sheet may hold its parent weakly
            proxy = [[YTPCDownloadPlayerProxy alloc] initWithTarget:(ActivePlayerVC() ?: top) response:response videoID:videoID];
            ShowSheet((UIViewController *)proxy, top.view);
        });
    };
    void (^failed)(NSError *) = ^(NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            CLog(@"download %@: player request failed (%@), opening the video", videoID, error.localizedDescription);
            OpenThenShowSheet(videoID);
        });
    };
    ((void (*)(id, SEL, id, id, id))objc_msgSend)(service, send, request, done, failed);
}

// Opens the video, waits until its player response is in, then shows the sheet.
static void OpenThenShowSheet(NSString *videoID) {
    id command = ((id (*)(id, SEL, id))objc_msgSend)(objc_getClass("YTICommand"), NSSelectorFromString(@"watchNavigationEndpointWithVideoID:"), videoID);
    UIViewController *top = ((id (*)(id, SEL))objc_msgSend)(objc_getClass("YTUIUtils"), NSSelectorFromString(@"topViewControllerForPresenting"));
    id event = ((id (*)(id, SEL, id, id, id, BOOL, id))objc_msgSend)(objc_getClass("YTCommandResponderEvent"),
        NSSelectorFromString(@"eventWithCommand:fromView:entry:sendClick:firstResponder:"), command, top.view, nil, NO, top);
    ((void (*)(id, SEL))objc_msgSend)(event, NSSelectorFromString(@"send"));
    __block int tries = 0;
    __block void (^poll)(void);
    void (^check)(void) = ^{
        UIViewController *playerVC = ActivePlayerVC();
        if ([KVGet(playerVC, @"contentVideoID") isEqualToString:videoID] && KVGet(playerVC, @"contentPlayerResponse")) {
            CLog(@"download %@: opened the video, showing YT Plus sheet", videoID);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ ShowSheet(playerVC, nil); });
            poll = nil;
        } else if (++tries < 40) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), poll);
        } else {
            CLog(@"download %@: video did not load in time", videoID);
            poll = nil;
        }
    };
    poll = check;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), poll);
}

// YT Plus's Download manager hooks the old "Download" button under the player
// (id.ui.add_to.offline.button). YouTube 21.x moved Download into menus, which send an
// offlineVideoEndpoint command instead. Catch that command when the user tapped it and
// open YT Plus's download sheet; for a video that is not playing, open it first (YT Plus
// downloads from the player's formats).
static BOOL OpenYTPlusDownloadSheet(id command, id fromView, id sender) {
    NSUserDefaults *prefs = [[NSUserDefaults alloc] initWithSuiteName:@"com.dvntm.ytlite"];
    if (![prefs boolForKey:@"downloadManager"]) return NO;
    // The endpoint is a protobuf extension of the command; read its fields from the
    // command's text form (the extension accessor is not always resolvable).
    NSString *desc = [command description];
    NSString *videoID = nil;
    NSRange r = [desc rangeOfString:@"video_id: \""];
    if (r.location != NSNotFound) {
        NSUInteger start = NSMaxRange(r);
        NSRange end = [desc rangeOfString:@"\"" options:0 range:NSMakeRange(start, desc.length - start)];
        if (end.location != NSNotFound) videoID = [desc substringWithRange:NSMakeRange(start, end.location - start)];
    }
    // Removing or refreshing a download uses the same endpoint with another action.
    BOOL add = [desc containsString:@"ACTION_ADD"] || ![desc containsString:@"action:"];
    BOOL tapped = CFAbsoluteTimeGetCurrent() - gLastTouch < 1.5;
    UIViewController *playerVC = ActivePlayerVC();
    NSString *playing = KVGet(playerVC, @"contentVideoID");
    NSString *action = nil;
    NSRange ar = [desc rangeOfString:@"action: "];
    if (ar.location != NSNotFound) {
        NSUInteger st = NSMaxRange(ar);
        NSRange e = [desc rangeOfCharacterFromSet:NSCharacterSet.whitespaceAndNewlineCharacterSet options:0 range:NSMakeRange(st, desc.length - st)];
        action = [desc substringWithRange:NSMakeRange(st, (e.location == NSNotFound ? desc.length : e.location) - st)];
    }
    CLog(@"download %@ (playing %@, action %@, tapped %d) from <%@>", videoID, playing, action, tapped, NSStringFromClass([sender class]));
    if (!add || !tapped || !videoID.length) return NO;
    // One tap can run the command twice; handle it once.
    static NSString *lastID; static CFAbsoluteTime lastAt;
    if ([lastID isEqualToString:videoID] && CFAbsoluteTimeGetCurrent() - lastAt < 2) return YES;
    lastID = videoID; lastAt = CFAbsoluteTimeGetCurrent();
    UIView *anchor = [fromView isKindOfClass:[UIView class]] ? fromView : nil;
    if ([videoID isEqualToString:playing]) {
        dispatch_async(dispatch_get_main_queue(), ^{ ShowSheet(playerVC, anchor); });
        CLog(@"download %@: showing YT Plus sheet", videoID);
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{ FetchThenShowSheet(videoID); });
    }
    return YES;
}

static void HookDownloadCommand(void) {
    Class cls = objc_getClass("YTOfflineVideoEndpointCommandHandlerImpl");
    SEL sel4 = NSSelectorFromString(@"executeWithCommand:entry:fromView:sender:");
    Method m4 = cls ? class_getInstanceMethod(cls, sel4) : NULL;
    if (!m4) { CLog(@"skip download hook: no -[YTOfflineVideoEndpointCommandHandlerImpl executeWithCommand:entry:fromView:sender:]"); return; }
    typedef void (*Orig4)(id, SEL, id, id, id, id);
    Orig4 orig4 = (Orig4)method_getImplementation(m4);
    method_setImplementation(m4, imp_implementationWithBlock(^(id self, id command, id entry, id fromView, id sender) {
        if (!OpenYTPlusDownloadSheet(command, fromView, sender)) orig4(self, sel4, command, entry, fromView, sender);
    }));
    SEL sel5 = NSSelectorFromString(@"executeWithCommand:entry:fromView:sender:completionBlock:");
    Method m5 = class_getInstanceMethod(cls, sel5);
    if (m5) {
        typedef void (*Orig5)(id, SEL, id, id, id, id, id);
        Orig5 orig5 = (Orig5)method_getImplementation(m5);
        method_setImplementation(m5, imp_implementationWithBlock(^(id self, id command, id entry, id fromView, id sender, id completion) {
            if (!OpenYTPlusDownloadSheet(command, fromView, sender)) orig5(self, sel5, command, entry, fromView, sender, completion);
        }));
    }
    CLog(@"hooked offlineVideoEndpoint for YT Plus download manager");
}

// YouTube 21.x draws the progress bar with YTPlayerBarProgressDecorationView (the old
// YTPlayerBarRectangleDecorationView is still compiled in but unused), so YT Plus's
// SponsorBlock segments never get drawn. Call its decorator from the new view too.
static void DrawSegmentsOnNewPlayerBar(void) {
    Class cls = objc_getClass("YTPlayerBarProgressDecorationView");
    SEL sel = @selector(drawRect:);
    Method m = cls ? class_getInstanceMethod(cls, sel) : NULL;
    if (!m) { CLog(@"skip segments: no -[YTPlayerBarProgressDecorationView drawRect:]"); return; }
    typedef void (*DrawRect)(id, SEL, CGRect);
    DrawRect orig = (DrawRect)method_getImplementation(m);
    SEL drawSel = NSSelectorFromString(@"drawSegmentsDecorationView:");
    __block int logged = 0;
    method_setImplementation(m, imp_implementationWithBlock(^(id self, CGRect rect) {
        orig(self, sel, rect);
        Class decorator = objc_getClass("SBPlayerDecorator");
        if (![decorator respondsToSelector:drawSel]) return;
        ((void (*)(id, SEL, id))objc_msgSend)(decorator, drawSel, self);
        if (logged++ == 0) CLog(@"drew SponsorBlock segments on YTPlayerBarProgressDecorationView");
    }));
    CLog(@"hooked -[YTPlayerBarProgressDecorationView drawRect:] for segments");
}

__attribute__((constructor)) static void YTPlusCompatInit(void) {
    @autoreleasepool {
        OpenLog();
        CLog(@"YTPlusCompat loaded, YouTube %@",
             [NSBundle mainBundle].infoDictionary[@"CFBundleShortVersionString"]);
        // Message-scoped extension of YTICommand (field 90650344); the accessor was
        // dead-stripped in YouTube 21.x but the extension itself is still there.
        AddExtensionAccessor("YTIShareEntityEndpoint", @"shareEntityEndpoint",
                             @"YTIShareEntityEndpoint_shareEntityEndpoint", "YTICommand", 90650344);
        // Renamed to contentPlayerResponse in YouTube 21.x; YT Plus calls it on video open.
        AddRenamedInstanceMethod("YTPlayerViewController", @"playerResponse", @"contentPlayerResponse");
        AddSingleVideoPlaybackRate();
        DrawSegmentsOnNewPlayerBar();
        TrackTouches();
        CapturePlayerServices();
        HookDownloadCommand();
    }
}
