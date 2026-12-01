// YTPlusCompat: restores Objective-C methods that YouTube Plus 5.2b4 calls but
// newer YouTube builds no longer have, so the free 5.2b4 keeps working there.
// Plain runtime code (no hooking library); logs to Documents/ytplus-compat.log.
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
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
    [[NSFileManager defaultManager] createFileAtPath:path contents:nil attributes:nil];
    gLog = [NSFileHandle fileHandleForWritingAtPath:path];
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
    }
}
