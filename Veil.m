// VeilHidden: hides Instagram DMs whose text starts with a prefix.
// Standalone dylib (no Substrate, no Theos): plain Objective-C runtime method replacement,
// so it loads under LiveContainer or any injector, next to Sparkle, and survives Sparkle updates.
//
// Verified against Instagram 457.0.0: IGDirectThreadViewListAdapterDataSource,
// -objectsForListAdapter:, IGDirectMessageCellViewModel, IGDirectPublishedMessage, _text_string
// all exist in the binary. The exact view-model nesting is discovered at runtime.
//
// Normal mode: matching messages are dropped from the open chat's list, and any inbox preview
// that starts with the prefix is blanked. Nothing marks that anything is hidden.
// Reveal: hold two fingers on the screen for ~1 second (haptic only). Reopen the chat to apply.
// Reveal ends when the app backgrounds or restarts.

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

// Change the prefix by editing this line and rebuilding.
#define VEIL_DEFAULT_PREFIX @"HIDDEN.TEST"
static NSString *const kVeilPrefixKey = @"veil_prefix";   // optional override via NSUserDefaults
static NSString *const kVeilOffKey = @"veil_disabled";

static BOOL gRevealed = NO;
static BOOL gThreadHooked = NO;
static BOOL gInboxHooked = NO;
static IMP gOrigThread = NULL;
static IMP gOrigInbox = NULL;

#pragma mark - Config

static NSString *VeilPrefix(void) {
    NSString *p = [[NSUserDefaults standardUserDefaults] stringForKey:kVeilPrefixKey];
    return p.length ? p : VEIL_DEFAULT_PREFIX;
}

static BOOL VeilActive(void) {
    if ([[NSUserDefaults standardUserDefaults] boolForKey:kVeilOffKey]) return NO;
    if (gRevealed) return NO;
    // If Sparkle's own "reveal hidden chats" is on, show hidden messages too.
    static BOOL (*sparkle)(void);
    static dispatch_once_t once;
    dispatch_once(&once, ^{ sparkle = (BOOL (*)(void))dlsym(RTLD_DEFAULT, "SPKDirectHiddenChatsRevealed"); });
    if (sparkle && sparkle()) return NO;
    return YES;
}

static BOOL VeilTextHasPrefix(id value) {
    NSString *s = [value isKindOfClass:[NSAttributedString class]] ? [(NSAttributedString *)value string] : value;
    if (![s isKindOfClass:[NSString class]] || s.length == 0) return NO;
    NSString *t = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return [t rangeOfString:VeilPrefix() options:NSAnchoredSearch | NSCaseInsensitiveSearch].location != NSNotFound;
}

#pragma mark - Object graph search

static BOOL VeilClassNameIsRelevant(id obj) {
    const char *n = class_getName(object_getClass(obj));
    return n && (strstr(n, "IGDirect") || strstr(n, "IGDM") || strstr(n, "Message"));
}

static id VeilIvar(id obj, Ivar iv) {
    @try { return object_getIvar(obj, iv); } @catch (__unused id e) { return nil; }
}

/// Returns YES if `obj` (or something it holds, a few levels down) is a message whose text
/// starts with the prefix. Bounded by depth and a node budget so a list pass stays cheap.
static BOOL VeilNodeIsHidden(id obj, int depth, NSHashTable *seen, int *budget) {
    if (!obj || depth < 0 || (*budget)-- <= 0) return NO;
    if ([obj isKindOfClass:[NSString class]] || [obj isKindOfClass:[NSNumber class]] ||
        [obj isKindOfClass:[UIView class]] || [obj isKindOfClass:[UIViewController class]] ||
        [obj isKindOfClass:[NSDate class]] || [obj isKindOfClass:[NSData class]] || [obj isKindOfClass:[NSURL class]])
        return NO;
    if ([seen containsObject:obj]) return NO;
    [seen addObject:obj];

    if ([obj isKindOfClass:[NSArray class]]) {
        NSUInteger i = 0;
        for (id item in (NSArray *)obj) {
            if (i++ >= 24) break;
            if (VeilNodeIsHidden(item, depth - 1, seen, budget)) return YES;
        }
        return NO;
    }
    if (!VeilClassNameIsRelevant(obj)) return NO;

    for (Class c = object_getClass(obj); c && c != [NSObject class]; c = class_getSuperclass(c)) {
        unsigned n = 0;
        Ivar *ivars = class_copyIvarList(c, &n);
        for (unsigned i = 0; i < n; i++) {
            const char *enc = ivar_getTypeEncoding(ivars[i]);
            if (!enc || enc[0] != '@') continue;
            const char *name = ivar_getName(ivars[i]);
            id v = VeilIvar(obj, ivars[i]);
            if (!v) continue;
            if (name && strcmp(name, "_text_string") == 0) {
                BOOL hit = VeilTextHasPrefix(v);
                free(ivars);
                return hit;
            }
            if (VeilNodeIsHidden(v, depth - 1, seen, budget)) { free(ivars); return YES; }
        }
        free(ivars);
    }
    return NO;
}

static BOOL VeilObjectIsHidden(id obj) {
    static NSMapTable *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMapTable weakToStrongObjectsMapTable]; });
    NSNumber *cached = [cache objectForKey:obj];
    if (cached) return cached.boolValue;
    NSHashTable *seen = [NSHashTable hashTableWithOptions:NSPointerFunctionsObjectPointerPersonality];
    int budget = 120;
    BOOL hidden = VeilNodeIsHidden(obj, 5, seen, &budget);
    [cache setObject:@(hidden) forKey:obj];
    return hidden;
}

/// Inbox rows can't be removed (the chat stays visible), but their preview text can be blanked.
static void VeilScrubPreview(id obj, int depth, NSHashTable *seen) {
    if (!obj || depth < 0 || [seen containsObject:obj]) return;
    if ([obj isKindOfClass:[NSString class]] || [obj isKindOfClass:[NSNumber class]] || [obj isKindOfClass:[UIView class]]) return;
    [seen addObject:obj];
    if (!VeilClassNameIsRelevant(obj)) return;
    for (Class c = object_getClass(obj); c && c != [NSObject class]; c = class_getSuperclass(c)) {
        unsigned n = 0;
        Ivar *ivars = class_copyIvarList(c, &n);
        for (unsigned i = 0; i < n; i++) {
            const char *enc = ivar_getTypeEncoding(ivars[i]);
            if (!enc || enc[0] != '@') continue;
            id v = VeilIvar(obj, ivars[i]);
            if (!v) continue;
            if (VeilTextHasPrefix(v)) {
                @try { object_setIvar(obj, ivars[i], [v isKindOfClass:[NSAttributedString class]] ? [[NSAttributedString alloc] initWithString:@""] : @""); }
                @catch (__unused id e) {}
            } else {
                VeilScrubPreview(v, depth - 1, seen);
            }
        }
        free(ivars);
    }
}

#pragma mark - Replacement implementations

static id veil_thread_objects(id self, SEL _cmd, id adapter) {
    id result = ((id (*)(id, SEL, id))gOrigThread)(self, _cmd, adapter);
    if (!VeilActive() || ![result isKindOfClass:[NSArray class]]) return result;
    @try {
        NSMutableArray *kept = [NSMutableArray arrayWithCapacity:[(NSArray *)result count]];
        for (id o in (NSArray *)result) if (!VeilObjectIsHidden(o)) [kept addObject:o];
        return kept.count == [(NSArray *)result count] ? result : kept;
    } @catch (__unused id e) { return result; }
}

static id veil_inbox_objects(id self, SEL _cmd, id adapter) {
    id result = ((id (*)(id, SEL, id))gOrigInbox)(self, _cmd, adapter);
    if (!VeilActive() || ![result isKindOfClass:[NSArray class]]) return result;
    @try {
        for (id o in (NSArray *)result) {
            NSHashTable *seen = [NSHashTable hashTableWithOptions:NSPointerFunctionsObjectPointerPersonality];
            VeilScrubPreview(o, 3, seen);
        }
    } @catch (__unused id e) {}
    return result;
}

#pragma mark - Installation

static Class VeilClass(NSString *bare) {
    Class c = NSClassFromString([NSString stringWithFormat:@"%@.%@", bare, bare]); // Swift "Module.Class"
    if (!c) c = NSClassFromString(bare);
    if (!c) c = objc_getClass([NSString stringWithFormat:@"_TtC%lu%@%lu%@", (unsigned long)bare.length, bare, (unsigned long)bare.length, bare].UTF8String);
    return c;
}

static BOOL VeilReplace(Class cls, SEL sel, IMP replacement, IMP *orig) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return NO;
    *orig = method_getImplementation(m);
    class_replaceMethod(cls, sel, replacement, method_getTypeEncoding(m));
    return YES;
}

static void VeilTryInstall(void) {
    SEL sel = NSSelectorFromString(@"objectsForListAdapter:");
    if (!gThreadHooked) {
        Class c = VeilClass(@"IGDirectThreadViewListAdapterDataSource");
        if (c) gThreadHooked = VeilReplace(c, sel, (IMP)veil_thread_objects, &gOrigThread);
    }
    if (!gInboxHooked) {
        Class c = VeilClass(@"IGDirectInboxListAdapterDataSource");
        if (c) gInboxHooked = VeilReplace(c, sel, (IMP)veil_inbox_objects, &gOrigInbox);
    }
}

static void VeilToggleReveal(UILongPressGestureRecognizer *g) {
    if (g.state != UIGestureRecognizerStateBegan) return;
    gRevealed = !gRevealed;
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
}

static void VeilAttachGesture(void) {
    UIWindow *win = nil;
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if ([s isKindOfClass:[UIWindowScene class]]) {
            for (UIWindow *w in ((UIWindowScene *)s).windows) if (w.isKeyWindow) win = w;
        }
    }
    if (!win) return;
    static const void *kKey = &kKey;
    if (objc_getAssociatedObject(win, kKey)) return;
    UILongPressGestureRecognizer *g = [[UILongPressGestureRecognizer alloc] init];
    g.numberOfTouchesRequired = 2;
    g.minimumPressDuration = 1.0;
    g.cancelsTouchesInView = NO;
    // Block-based target via a tiny helper object so no extra class is needed.
    Class helper = objc_allocateClassPair([NSObject class], "VeilGestureTarget", 0);
    if (helper) {
        class_addMethod(helper, @selector(fire:), imp_implementationWithBlock(^(__unused id _self, UILongPressGestureRecognizer *r) { VeilToggleReveal(r); }), "v@:@");
        objc_registerClassPair(helper);
    } else {
        helper = NSClassFromString(@"VeilGestureTarget");
    }
    id target = [[helper alloc] init];
    [g addTarget:target action:@selector(fire:)];
    objc_setAssociatedObject(g, kKey, target, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [win addGestureRecognizer:g];
    objc_setAssociatedObject(win, kKey, g, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

__attribute__((constructor)) static void VeilInit(void) {
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:nil usingBlock:^(__unused NSNotification *n) { gRevealed = NO; }];
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:nil usingBlock:^(__unused NSNotification *n) { VeilAttachGesture(); }];

    // Swift classes can register after the dylib loads, so retry for a while.
    dispatch_async(dispatch_get_main_queue(), ^{
        __block int tries = 0;
        [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *t) {
            VeilTryInstall();
            VeilAttachGesture();
            if (gThreadHooked && gInboxHooked) { [t invalidate]; return; }
            if (++tries >= 45) {
                [t invalidate];
                if (!gThreadHooked) {
                    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Veil"
                        message:@"Couldn't find Instagram's message list, so hiding is off. Tell the developer your Instagram version."
                        preferredStyle:UIAlertControllerStyleAlert];
                    [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
                    [UIApplication.sharedApplication.keyWindow.rootViewController presentViewController:a animated:YES completion:nil];
                }
            }
        }];
    });
}
