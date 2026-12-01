// YTPlusCompat: restores Objective-C methods that YouTube Plus 5.2b4 calls but
// newer YouTube builds no longer have, so the free 5.2b4 keeps working there.
// Plain runtime code (no hooking library); logs to Documents/ytplus-compat.log.
#import <Foundation/Foundation.h>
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

__attribute__((constructor)) static void YTPlusCompatInit(void) {
    @autoreleasepool {
        OpenLog();
        CLog(@"YTPlusCompat loaded, YouTube %@",
             [NSBundle mainBundle].infoDictionary[@"CFBundleShortVersionString"]);
        // Message-scoped extension of YTICommand (field 90650344); the accessor was
        // dead-stripped in YouTube 21.x but the extension itself is still there.
        AddExtensionAccessor("YTIShareEntityEndpoint", @"shareEntityEndpoint",
                             @"YTIShareEntityEndpoint_shareEntityEndpoint", "YTICommand", 90650344);
    }
}
