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
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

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
    return !gRevealed;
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

static void VeilShowGoose(BOOL walk);
static void VeilHonk(UIView *near, NSString *word);
static NSString *VeilHonkWord(void);
static void VeilGooseParade(void);

#pragma mark - Store

static NSString *const kSeen = @"veil_seen";     // chat title -> last seen time
static NSString *const kHid = @"veil_hidden";    // chat title -> @1
static NSString *const kMe = @"veil_me";

static NSDictionary *VeilLoad(NSString *k) {
    NSDictionary *d = [[NSUserDefaults standardUserDefaults] dictionaryForKey:k];
    return d ?: @{};
}
static void VeilSaveDict(NSString *k, NSDictionary *d) { [[NSUserDefaults standardUserDefaults] setObject:d forKey:k]; }

static NSString *VeilRecPath(void) {
    NSString *dir = [NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject stringByAppendingPathComponent:@"Veil"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return [dir stringByAppendingPathComponent:@"recovered.json"];
}
static NSArray *VeilLoadRecovered(void) {
    NSData *d = [NSData dataWithContentsOfFile:VeilRecPath()];
    id j = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
    return [j isKindOfClass:[NSArray class]] ? j : @[];
}
static void VeilSaveRecovered(NSArray *a) {
    NSData *d = [NSJSONSerialization dataWithJSONObject:a options:0 error:nil];
    if (d) [d writeToFile:VeilRecPath() atomically:YES];
}

#pragma mark - Inbox titles

static NSString *VeilTitleOf(id obj, int depth, NSHashTable *seen) {
    if (!obj || depth < 0 || [seen containsObject:obj]) return nil;
    if ([obj isKindOfClass:[NSString class]] || [obj isKindOfClass:[NSNumber class]] || [obj isKindOfClass:[UIView class]]) return nil;
    [seen addObject:obj];
    if (!VeilClassNameIsRelevant(obj)) return nil;
    for (Class c = object_getClass(obj); c && c != [NSObject class]; c = class_getSuperclass(c)) {
        unsigned n = 0;
        Ivar *ivars = class_copyIvarList(c, &n);
        for (unsigned i = 0; i < n; i++) {
            const char *enc = ivar_getTypeEncoding(ivars[i]);
            if (!enc || enc[0] != '@') continue;
            const char *name = ivar_getName(ivars[i]);
            id v = VeilIvar(obj, ivars[i]);
            if (!v) continue;
            if ([v isKindOfClass:[NSString class]]) {
                NSString *s = v;
                if (name && (strcasestr(name, "title") || strcasestr(name, "name")) && !strcasestr(name, "image") && !strcasestr(name, "font") &&
                    s.length > 0 && s.length < 80 && ![s hasPrefix:@"http"]) { free(ivars); return s; }
            } else {
                NSString *r = VeilTitleOf(v, depth - 1, seen);
                if (r) { free(ivars); return r; }
            }
        }
        free(ivars);
    }
    return nil;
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
    if (![result isKindOfClass:[NSArray class]]) return result;
    @try {
        BOOL active = VeilActive();
        NSDictionary *hid = VeilLoad(kHid);
        NSMutableDictionary *seenMap = [VeilLoad(kSeen) mutableCopy];
        BOOL changed = NO;
        NSMutableArray *kept = [NSMutableArray array];
        for (id o in (NSArray *)result) {
            NSHashTable *tab = [NSHashTable hashTableWithOptions:NSPointerFunctionsObjectPointerPersonality];
            NSString *title = VeilTitleOf(o, 3, tab);
            if (title) {
                if (!seenMap[title] || [[NSDate date] timeIntervalSince1970] - [seenMap[title] doubleValue] > 60) {
                    seenMap[title] = @([[NSDate date] timeIntervalSince1970]); changed = YES;
                }
                if (active && hid[title]) continue;   // hidden chat: drop the row completely
            }
            if (active) {
                NSHashTable *t2 = [NSHashTable hashTableWithOptions:NSPointerFunctionsObjectPointerPersonality];
                VeilScrubPreview(o, 3, t2);
            }
            [kept addObject:o];
        }
        if (changed) VeilSaveDict(kSeen, seenMap);
        return kept;
    } @catch (__unused id e) { return result; }
}

#pragma mark - Installation

static Class VeilClass(NSString *bare) {
    Class c = NSClassFromString([NSString stringWithFormat:@"%@.%@", bare, bare]);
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

static UIWindow *VeilKeyWindow(void) {
    UIWindow *win = nil;
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if ([s isKindOfClass:[UIWindowScene class]]) {
            for (UIWindow *w in ((UIWindowScene *)s).windows) if (w.isKeyWindow) win = w;
        }
    }
    return win;
}

static UIViewController *VeilTopVC(void) {
    UIViewController *vc = VeilKeyWindow().rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    return vc;
}

#pragma mark - Helpers

typedef void (^VeilBlk)(void);
typedef void (^VeilTog)(BOOL);

@interface VeilTarget : NSObject <UIGestureRecognizerDelegate>
@property (nonatomic, copy) void (^block)(id sender);
+ (instancetype)with:(void (^)(id sender))b;
- (void)fire:(id)sender;
@end
@implementation VeilTarget
+ (instancetype)with:(void (^)(id))b { VeilTarget *t = [VeilTarget new]; t.block = b; return t; }
- (void)fire:(id)sender { if (self.block) self.block(sender); }
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)a shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)b { return YES; }
@end

static NSString *VeilFix(NSString *s) {
    if (![s isKindOfClass:[NSString class]]) return @"";
    NSData *d = [s dataUsingEncoding:NSISOLatin1StringEncoding allowLossyConversion:NO];
    NSString *r = d ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : nil;
    return r ?: s;
}

static UIColor *VeilAvatarColor(NSString *s) {
    return [UIColor colorWithHue:(double)(s.hash % 360) / 360.0 saturation:0.55 brightness:0.85 alpha:1];
}

#pragma mark - Export import

static NSArray *VeilParseExport(NSURL *root, NSString **meOut) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableDictionary<NSString *, NSMutableDictionary *> *byDir = [NSMutableDictionary dictionary];
    NSMutableDictionary *senders = [NSMutableDictionary dictionary];
    NSDirectoryEnumerator *en = [fm enumeratorAtURL:root includingPropertiesForKeys:nil options:0 errorHandler:nil];
    for (NSURL *u in en) {
        NSString *name = u.lastPathComponent;
        if (![name hasPrefix:@"message_"] || ![name hasSuffix:@".json"]) continue;
        NSString *p = u.path;
        if ([p rangeOfString:@"/inbox/"].location == NSNotFound && [p rangeOfString:@"/archived_threads/"].location == NSNotFound) continue;
        NSData *d = [NSData dataWithContentsOfURL:u];
        id j = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
        if (![j isKindOfClass:[NSDictionary class]]) continue;
        NSString *dir = [p stringByDeletingLastPathComponent];
        NSMutableDictionary *entry = byDir[dir];
        if (!entry) {
            entry = [@{ @"title": VeilFix(j[@"title"]), @"msgs": [NSMutableArray array] } mutableCopy];
            byDir[dir] = entry;
        }
        for (NSDictionary *m in j[@"messages"]) {
            if (![m isKindOfClass:[NSDictionary class]]) continue;
            NSString *sender = VeilFix(m[@"sender_name"]);
            NSString *text = [m[@"content"] isKindOfClass:[NSString class]] ? VeilFix(m[@"content"]) : nil;
            if (!text.length) {
                if (m[@"photos"]) text = @"📷 Photo";
                else if (m[@"videos"]) text = @"🎥 Video";
                else if (m[@"audio_files"]) text = @"🎤 Voice message";
                else if (m[@"sticker"]) text = @"Sticker";
                else if ([m[@"share"] isKindOfClass:[NSDictionary class]] && m[@"share"][@"link"]) text = m[@"share"][@"link"];
                else text = @"[attachment]";
            }
            [entry[@"msgs"] addObject:@{ @"s": sender, @"t": text, @"ts": m[@"timestamp_ms"] ?: @0 }];
            senders[sender] = @([senders[sender] intValue] + 1);
        }
    }
    NSMutableArray *out = [NSMutableArray array];
    for (NSMutableDictionary *e in byDir.allValues) {
        NSArray *sorted = [e[@"msgs"] sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return [a[@"ts"] compare:b[@"ts"]];
        }];
        if (sorted.count) [out addObject:@{ @"title": e[@"title"], @"msgs": sorted }];
    }
    [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [[b[@"msgs"] lastObject][@"ts"] compare:[a[@"msgs"] lastObject][@"ts"]];
    }];
    NSString *me = nil; int best = 0;
    for (NSString *k in senders) if ([senders[k] intValue] > best) { best = [senders[k] intValue]; me = k; }
    if (meOut) *meOut = me;
    return out;
}

#pragma mark - Cells

@interface VeilCell : UITableViewCell
@property (nonatomic, strong) UILabel *avatar, *titleL, *subL;
@property (nonatomic, strong) UISwitch *sw;
@property (nonatomic, copy) VeilTog onToggle;
- (void)configTitle:(NSString *)t sub:(NSString *)s hasSwitch:(BOOL)hs on:(BOOL)on check:(BOOL)check;
@end
@implementation VeilCell
- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)rid {
    self = [super initWithStyle:UITableViewCellStyleDefault reuseIdentifier:rid];
    self.backgroundColor = [UIColor colorWithWhite:1 alpha:0.07];
    self.selectionStyle = UITableViewCellSelectionStyleNone;
    _avatar = [UILabel new]; _avatar.translatesAutoresizingMaskIntoConstraints = NO;
    _avatar.textAlignment = NSTextAlignmentCenter; _avatar.textColor = UIColor.whiteColor;
    _avatar.font = [UIFont systemFontOfSize:18 weight:UIFontWeightBold];
    _avatar.layer.cornerRadius = 22; _avatar.clipsToBounds = YES;
    _titleL = [UILabel new]; _titleL.translatesAutoresizingMaskIntoConstraints = NO;
    _titleL.textColor = UIColor.whiteColor; _titleL.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    _subL = [UILabel new]; _subL.translatesAutoresizingMaskIntoConstraints = NO;
    _subL.textColor = [UIColor colorWithWhite:1 alpha:0.55]; _subL.font = [UIFont systemFontOfSize:13];
    [self.contentView addSubview:_avatar]; [self.contentView addSubview:_titleL]; [self.contentView addSubview:_subL];
    [NSLayoutConstraint activateConstraints:@[
        [_avatar.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:16],
        [_avatar.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
        [_avatar.widthAnchor constraintEqualToConstant:44], [_avatar.heightAnchor constraintEqualToConstant:44],
        [_titleL.leadingAnchor constraintEqualToAnchor:_avatar.trailingAnchor constant:12],
        [_titleL.trailingAnchor constraintLessThanOrEqualToAnchor:self.contentView.trailingAnchor constant:-8],
        [_titleL.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:13],
        [_subL.leadingAnchor constraintEqualToAnchor:_titleL.leadingAnchor],
        [_subL.trailingAnchor constraintLessThanOrEqualToAnchor:self.contentView.trailingAnchor constant:-8],
        [_subL.topAnchor constraintEqualToAnchor:_titleL.bottomAnchor constant:2],
        [_subL.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-13],
    ]];
    _sw = [UISwitch new]; _sw.onTintColor = [UIColor colorWithRed:0.86 green:0.22 blue:0.55 alpha:1];
    [_sw addTarget:self action:@selector(swChanged:) forControlEvents:UIControlEventValueChanged];
    return self;
}
- (void)swChanged:(UISwitch *)s {
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleSoft] impactOccurred];
    [self setRing:s.isOn];
    if (self.onToggle) self.onToggle(s.isOn);
}
- (void)setRing:(BOOL)on {
    self.avatar.layer.borderWidth = on ? 2.5 : 0;
    self.avatar.layer.borderColor = [UIColor colorWithRed:0.93 green:0.29 blue:0.55 alpha:1].CGColor;
    self.avatar.alpha = on ? 0.75 : 1;
}
- (void)setHighlighted:(BOOL)h animated:(BOOL)a {
    [super setHighlighted:h animated:a];
    [UIView animateWithDuration:0.18 animations:^{ self.contentView.transform = h ? CGAffineTransformMakeScale(0.97, 0.97) : CGAffineTransformIdentity; }];
}
- (void)configTitle:(NSString *)t sub:(NSString *)s hasSwitch:(BOOL)hs on:(BOOL)on check:(BOOL)check {
    self.titleL.text = t; self.subL.text = s;
    self.avatar.text = t.length ? [[t substringToIndex:1] uppercaseString] : @"?";
    self.avatar.backgroundColor = VeilAvatarColor(t);
    self.accessoryView = hs ? self.sw : nil;
    self.accessoryType = check ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    self.tintColor = UIColor.whiteColor;
    if (hs) self.sw.on = on;
    [self setRing:hs && on];
}
@end

@interface VeilBubble : UITableViewCell
@property (nonatomic, strong) UIView *bubble;
@property (nonatomic, strong) UILabel *textL, *metaL;
@property (nonatomic, strong) NSLayoutConstraint *leftC, *rightC;
@end
@implementation VeilBubble
- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)rid {
    self = [super initWithStyle:UITableViewCellStyleDefault reuseIdentifier:rid];
    self.backgroundColor = UIColor.clearColor; self.selectionStyle = UITableViewCellSelectionStyleNone;
    _metaL = [UILabel new]; _metaL.translatesAutoresizingMaskIntoConstraints = NO;
    _metaL.font = [UIFont systemFontOfSize:11]; _metaL.textColor = [UIColor colorWithWhite:1 alpha:0.45];
    _bubble = [UIView new]; _bubble.translatesAutoresizingMaskIntoConstraints = NO; _bubble.layer.cornerRadius = 20; _bubble.layer.cornerCurve = kCACornerCurveContinuous;
    _textL = [UILabel new]; _textL.translatesAutoresizingMaskIntoConstraints = NO;
    _textL.numberOfLines = 0; _textL.textColor = UIColor.whiteColor; _textL.font = [UIFont systemFontOfSize:15.5];
    [self.contentView addSubview:_metaL]; [self.contentView addSubview:_bubble]; [_bubble addSubview:_textL];
    _leftC = [_bubble.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:12];
    _rightC = [_bubble.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-12];
    [NSLayoutConstraint activateConstraints:@[
        [_metaL.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:16],
        [_metaL.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-16],
        [_metaL.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:6],
        [_bubble.topAnchor constraintEqualToAnchor:_metaL.bottomAnchor constant:2],
        [_bubble.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-2],
        [_bubble.widthAnchor constraintLessThanOrEqualToAnchor:self.contentView.widthAnchor multiplier:0.76],
        [_textL.topAnchor constraintEqualToAnchor:_bubble.topAnchor constant:9],
        [_textL.bottomAnchor constraintEqualToAnchor:_bubble.bottomAnchor constant:-9],
        [_textL.leadingAnchor constraintEqualToAnchor:_bubble.leadingAnchor constant:13],
        [_textL.trailingAnchor constraintEqualToAnchor:_bubble.trailingAnchor constant:-13],
    ]];
    return self;
}
- (void)setText:(NSString *)t meta:(NSString *)m mine:(BOOL)mine {
    self.textL.text = t; self.metaL.text = m;
    self.metaL.textAlignment = mine ? NSTextAlignmentRight : NSTextAlignmentLeft;
    self.bubble.backgroundColor = mine ? [UIColor colorWithRed:0.42 green:0.25 blue:0.95 alpha:1] : [UIColor colorWithWhite:1 alpha:0.14];
    self.leftC.active = !mine; self.rightC.active = mine;
}
@end

#pragma mark - Recovered chat viewer

@interface VeilChatVC : UIViewController <UITableViewDataSource, UITableViewDelegate, UISearchBarDelegate>
@property (nonatomic, strong) NSDictionary *chat;
@property (nonatomic, strong) NSArray *shown;
@property (nonatomic, strong) UITableView *table;
@end
@implementation VeilChatVC
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = self.chat[@"title"];
    self.view.backgroundColor = [UIColor colorWithWhite:0.04 alpha:1];
    __weak VeilChatVC *ws = self;
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone primaryAction:[UIAction actionWithHandler:^(UIAction *a) { [ws dismissViewControllerAnimated:YES completion:nil]; }]];
    self.table = [[UITableView alloc] initWithFrame:self.view.bounds style:UITableViewStylePlain];
    self.table.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.table.backgroundColor = UIColor.clearColor; self.table.separatorStyle = UITableViewCellSeparatorStyleNone;
    self.table.dataSource = self; self.table.delegate = self;
    self.table.rowHeight = UITableViewAutomaticDimension; self.table.estimatedRowHeight = 60;
    UISearchBar *sb = [[UISearchBar alloc] initWithFrame:CGRectMake(0, 0, 320, 52)];
    sb.searchBarStyle = UISearchBarStyleMinimal; sb.barStyle = UIBarStyleBlack; sb.placeholder = @"Search this chat"; sb.delegate = self;
    self.table.tableHeaderView = sb;
    [self.view addSubview:self.table];
    self.shown = self.chat[@"msgs"];
    [self.table reloadData];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (ws.shown.count) [ws.table scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:ws.shown.count - 1 inSection:0] atScrollPosition:UITableViewScrollPositionBottom animated:NO];
    });
}
- (void)searchBar:(UISearchBar *)sb textDidChange:(NSString *)q {
    NSArray *all = self.chat[@"msgs"];
    self.shown = q.length ? [all filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"t CONTAINS[cd] %@", q]] : all;
    [self.table reloadData];
}
- (void)searchBarSearchButtonClicked:(UISearchBar *)sb { [sb resignFirstResponder]; }
- (NSInteger)tableView:(UITableView *)t numberOfRowsInSection:(NSInteger)s { return self.shown.count; }
- (UITableViewCell *)tableView:(UITableView *)t cellForRowAtIndexPath:(NSIndexPath *)ip {
    VeilBubble *c = [t dequeueReusableCellWithIdentifier:@"b"] ?: [[VeilBubble alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"b"];
    NSDictionary *m = self.shown[ip.row];
    static NSDateFormatter *f; static dispatch_once_t once;
    dispatch_once(&once, ^{ f = [NSDateFormatter new]; f.dateFormat = @"MMM d, h:mm a"; });
    NSDate *d = [NSDate dateWithTimeIntervalSince1970:[m[@"ts"] doubleValue] / 1000.0];
    NSString *me = [[NSUserDefaults standardUserDefaults] stringForKey:kMe];
    BOOL mine = [m[@"s"] isEqualToString:me];
    [c setText:m[@"t"] meta:[NSString stringWithFormat:@"%@ · %@", mine ? @"You" : m[@"s"], [f stringFromDate:d]] mine:mine];
    return c;
}
@end

#pragma mark - Manager

static BOOL gManagerOpen = NO;

@interface VeilManagerVC : UIViewController <UITableViewDataSource, UITableViewDelegate, UISearchBarDelegate, UIDocumentPickerDelegate>
@property (nonatomic, strong) UITableView *table;
@property (nonatomic, strong) UISegmentedControl *seg;
@property (nonatomic, strong) UISearchBar *search;
@property (nonatomic, strong) NSArray<NSDictionary *> *sections;
@property (nonatomic, copy) NSString *filter;
@property (nonatomic, strong) NSArray *available;
@property (nonatomic, strong) NSMutableSet *picked;
@property (nonatomic, copy) NSString *importNote;
@end

static NSDictionary *VRow(NSString *t, NSString *s, VeilBlk tap) {
    return @{ @"t": t ?: @"", @"s": s ?: @"", @"tap": [tap copy] ?: [NSNull null] };
}

@implementation VeilManagerVC
- (void)viewDidLoad {
    [super viewDidLoad];
    gManagerOpen = YES;
    self.picked = [NSMutableSet set];
    self.view.backgroundColor = UIColor.blackColor;
    Class glass = NSClassFromString(@"UIGlassEffect");
    UIVisualEffect *eff = glass ? [[glass alloc] init] : [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterialDark];
    UIVisualEffectView *bg = [[UIVisualEffectView alloc] initWithEffect:eff];
    bg.frame = self.view.bounds; bg.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:bg];
    UIView *tint = [[UIView alloc] initWithFrame:self.view.bounds];
    tint.autoresizingMask = bg.autoresizingMask; tint.backgroundColor = [UIColor colorWithRed:0.07 green:0.03 blue:0.16 alpha:0.62];
    tint.userInteractionEnabled = NO; [self.view addSubview:tint];

    UILabel *title = [UILabel new]; title.translatesAutoresizingMaskIntoConstraints = NO;
    title.text = @"Veil"; title.textColor = UIColor.whiteColor; title.font = [UIFont systemFontOfSize:34 weight:UIFontWeightHeavy];
    title.userInteractionEnabled = YES;
    UITapGestureRecognizer *five = [UITapGestureRecognizer new]; five.numberOfTapsRequired = 5;
    VeilTarget *ft = [VeilTarget with:^(id s) { VeilGooseParade(); }];
    [five addTarget:ft action:@selector(fire:)]; objc_setAssociatedObject(title, "ft", ft, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [title addGestureRecognizer:five];
    UILabel *subtitle = [UILabel new]; subtitle.translatesAutoresizingMaskIntoConstraints = NO;
    NSArray *tags = @[@"your private layer", @"guarded by a goose", @"nothing to see here", @"what happens in Veil stays in Veil"];
    subtitle.text = tags[arc4random_uniform((uint32_t)tags.count)];
    subtitle.textColor = [UIColor colorWithWhite:1 alpha:0.5]; subtitle.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    UILabel *mascot = [UILabel new]; mascot.translatesAutoresizingMaskIntoConstraints = NO;
    mascot.text = @"\U0001FABF"; mascot.font = [UIFont systemFontOfSize:26]; mascot.userInteractionEnabled = YES;
    UITapGestureRecognizer *mt = [UITapGestureRecognizer new];
    __weak UILabel *wm = mascot;
    VeilTarget *mtt = [VeilTarget with:^(id s) {
        VeilHonk(wm, VeilHonkWord());
        [UIView animateWithDuration:0.12 animations:^{ wm.transform = CGAffineTransformMakeRotation(-0.35); } completion:^(BOOL f) {
            [UIView animateWithDuration:0.35 delay:0 usingSpringWithDamping:0.3 initialSpringVelocity:1 options:0 animations:^{ wm.transform = CGAffineTransformIdentity; } completion:nil]; }];
    }];
    [mt addTarget:mtt action:@selector(fire:)]; objc_setAssociatedObject(mascot, "t", mtt, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [mascot addGestureRecognizer:mt];
    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem]; close.translatesAutoresizingMaskIntoConstraints = NO;
    [close setImage:[UIImage systemImageNamed:@"xmark.circle.fill"] forState:UIControlStateNormal];
    close.tintColor = [UIColor colorWithWhite:1 alpha:0.6];
    __weak VeilManagerVC *ws = self;
    [close addAction:[UIAction actionWithHandler:^(UIAction *a) { [ws dismissViewControllerAnimated:YES completion:nil]; }] forControlEvents:UIControlEventTouchUpInside];
    self.seg = [[UISegmentedControl alloc] initWithItems:@[@"Chats", @"Hidden", @"Recover", @"Settings"]];
    self.seg.translatesAutoresizingMaskIntoConstraints = NO; self.seg.selectedSegmentIndex = 0;
    self.seg.selectedSegmentTintColor = [UIColor colorWithWhite:1 alpha:0.22];
    [self.seg setTitleTextAttributes:@{ NSForegroundColorAttributeName: UIColor.whiteColor } forState:UIControlStateNormal];
    [self.seg setTitleTextAttributes:@{ NSForegroundColorAttributeName: UIColor.whiteColor } forState:UIControlStateSelected];
    [self.seg addAction:[UIAction actionWithHandler:^(UIAction *a) { ws.filter = nil; ws.search.text = nil; [[UISelectionFeedbackGenerator new] selectionChanged]; [ws rebuild];
        [ws.table.layer addAnimation:[CATransition animation] forKey:nil]; }] forControlEvents:UIControlEventValueChanged];

    self.table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleInsetGrouped];
    self.table.translatesAutoresizingMaskIntoConstraints = NO; self.table.backgroundColor = UIColor.clearColor;
    self.table.separatorColor = [UIColor colorWithWhite:1 alpha:0.08];
    self.table.dataSource = self; self.table.delegate = self; self.table.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    self.search = [[UISearchBar alloc] initWithFrame:CGRectMake(0, 0, 320, 52)];
    self.search.searchBarStyle = UISearchBarStyleMinimal; self.search.barStyle = UIBarStyleBlack; self.search.delegate = self; self.search.placeholder = @"Search chats";

    [self.view addSubview:title]; [self.view addSubview:subtitle]; [self.view addSubview:mascot]; [self.view addSubview:close]; [self.view addSubview:self.seg]; [self.view addSubview:self.table];
    UILayoutGuide *g = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [title.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:20], [title.topAnchor constraintEqualToAnchor:g.topAnchor constant:10],
        [close.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-16], [close.centerYAnchor constraintEqualToAnchor:title.centerYAnchor],
        [close.widthAnchor constraintEqualToConstant:34], [close.heightAnchor constraintEqualToConstant:34],
        [mascot.leadingAnchor constraintEqualToAnchor:title.trailingAnchor constant:6], [mascot.centerYAnchor constraintEqualToAnchor:title.centerYAnchor],
        [subtitle.leadingAnchor constraintEqualToAnchor:title.leadingAnchor], [subtitle.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:0],
        [self.seg.topAnchor constraintEqualToAnchor:subtitle.bottomAnchor constant:14],
        [self.seg.heightAnchor constraintEqualToConstant:36],
        [self.seg.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:16], [self.seg.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-16],
        [self.table.topAnchor constraintEqualToAnchor:self.seg.bottomAnchor constant:6],
        [self.table.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor], [self.table.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.table.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];
    [self rebuild];
}
- (void)viewDidDisappear:(BOOL)animated { [super viewDidDisappear:animated]; gManagerOpen = NO; }

- (NSString *)rel:(NSNumber *)ts {
    static NSRelativeDateTimeFormatter *f; static dispatch_once_t once;
    dispatch_once(&once, ^{ f = [NSRelativeDateTimeFormatter new]; f.unitsStyle = NSRelativeDateTimeFormatterUnitsStyleAbbreviated; });
    return [f localizedStringForDate:[NSDate dateWithTimeIntervalSince1970:ts.doubleValue] relativeToDate:[NSDate date]];
}

- (void)rebuild {
    __weak VeilManagerVC *ws = self;
    NSInteger idx = self.seg.selectedSegmentIndex;
    NSMutableArray *secs = [NSMutableArray array];
    self.table.tableHeaderView = (idx <= 1) ? self.search : nil;
    if (idx == 0 || idx == 1) {
        NSDictionary *seen = VeilLoad(kSeen), *hid = VeilLoad(kHid);
        NSMutableSet *keys = [NSMutableSet setWithArray:seen.allKeys];
        if (idx == 1) { keys = [NSMutableSet setWithArray:hid.allKeys]; }
        NSArray *sorted = [keys.allObjects sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
            return [seen[b] ?: @0 compare:seen[a] ?: @0];
        }];
        NSMutableArray *rows = [NSMutableArray array];
        for (NSString *k in sorted) {
            if (self.filter.length && [k rangeOfString:self.filter options:NSCaseInsensitiveSearch].location == NSNotFound) continue;
            NSString *sub = seen[k] ? [NSString stringWithFormat:@"Last seen in inbox %@", [self rel:seen[k]]] : @"Hidden";
            [rows addObject:@{ @"t": k, @"s": sub, @"sw": @YES, @"on": @(hid[k] != nil),
                @"toggle": [^(BOOL on) {
                    NSMutableDictionary *h = [VeilLoad(kHid) mutableCopy];
                    if (on) h[k] = @1; else [h removeObjectForKey:k];
                    VeilSaveDict(kHid, h);
                    if (idx == 1 && !on) dispatch_async(dispatch_get_main_queue(), ^{ [ws rebuild]; });
                } copy] }];
        }
        if (!rows.count) [rows addObject:VRow(idx == 0 ? @"No chats loaded yet" : @"Nothing hidden", idx == 0 ? @"Open your Instagram inbox once, then come back here." : @"Turn a chat on in the Chats tab to hide it.", nil)];
        [secs addObject:@{ @"h": idx == 0 ? @"Switch on to hide a chat" : @"Hidden chats (switch off to bring back)", @"rows": rows }];
    } else if (idx == 2) {
        NSMutableArray *top = [NSMutableArray array];
        [top addObject:VRow(@"Choose export folder", self.importNote ?: @"Unzip your Instagram JSON export in Files first, then pick the folder.", ^{
            UIDocumentPickerViewController *p = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeFolder]];
            p.delegate = ws; [ws presentViewController:p animated:YES completion:nil];
        })];
        [secs addObject:@{ @"h": @"Import", @"rows": top }];
        if (self.available.count) {
            NSMutableArray *rows = [NSMutableArray array];
            for (NSDictionary *c in self.available) {
                NSString *name = c[@"title"]; NSUInteger n = [c[@"msgs"] count];
                BOOL on = [self.picked containsObject:name];
                [rows addObject:@{ @"t": name.length ? name : @"(no name)", @"s": [NSString stringWithFormat:@"%lu messages", (unsigned long)n], @"check": @(on),
                    @"tap": [^{ if ([ws.picked containsObject:name]) [ws.picked removeObject:name]; else [ws.picked addObject:name]; [ws rebuild]; } copy] }];
            }
            [rows addObject:VRow([NSString stringWithFormat:@"Save %lu selected", (unsigned long)self.picked.count], @"Stored privately on this phone", ^{
                NSMutableDictionary *byTitle = [NSMutableDictionary dictionary];
                for (NSDictionary *c in VeilLoadRecovered()) byTitle[c[@"title"]] = c;
                for (NSDictionary *c in ws.available) if ([ws.picked containsObject:c[@"title"]]) byTitle[c[@"title"]] = c;
                VeilSaveRecovered(byTitle.allValues);
                [ws.picked removeAllObjects]; ws.available = nil; ws.importNote = @"Saved. Pick the folder again to add more chats.";
                [ws rebuild];
            })];
            [secs addObject:@{ @"h": @"Tap chats to recover", @"rows": rows }];
        }
        NSMutableArray *saved = [NSMutableArray array];
        for (NSDictionary *c in VeilLoadRecovered()) {
            NSString *t = c[@"title"];
            [saved addObject:VRow(t.length ? t : @"(no name)", [NSString stringWithFormat:@"%lu messages · tap to open", (unsigned long)[c[@"msgs"] count]], ^{
                VeilChatVC *v = [VeilChatVC new]; v.chat = c;
                UINavigationController *nc = [[UINavigationController alloc] initWithRootViewController:v];
                nc.overrideUserInterfaceStyle = UIUserInterfaceStyleDark; nc.modalPresentationStyle = UIModalPresentationPageSheet;
                [ws presentViewController:nc animated:YES completion:nil];
            })];
        }
        if (saved.count) [secs addObject:@{ @"h": @"Recovered chats", @"rows": saved }];
    } else {
        NSMutableArray *rows = [NSMutableArray array];
        [rows addObject:@{ @"t": @"Hidden mode", @"s": gRevealed ? @"Showing hidden stuff" : @"Hidden stuff is invisible", @"sw": @YES, @"on": @(gRevealed),
            @"toggle": [^(BOOL on) { gRevealed = on; } copy] }];
        [rows addObject:VRow([NSString stringWithFormat:@"Prefix: %@", VeilPrefix()], @"Messages starting with this are hidden. Tap to change.", ^{
            UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Hide prefix" message:nil preferredStyle:UIAlertControllerStyleAlert];
            [a addTextFieldWithConfigurationHandler:^(UITextField *tf) { tf.text = VeilPrefix(); }];
            [a addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
            [a addAction:[UIAlertAction actionWithTitle:@"Save" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
                NSString *v = [a.textFields.firstObject.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
                [[NSUserDefaults standardUserDefaults] setObject:v forKey:kVeilPrefixKey]; [ws rebuild];
            }]];
            [ws presentViewController:a animated:YES completion:nil];
        })];
        [secs addObject:@{ @"h": @"Settings", @"rows": rows }];
        NSMutableArray *health = [NSMutableArray array];
        [health addObject:VRow(@"Chat hook", gThreadHooked ? @"Found" : @"Not found - chat hiding is off", nil)];
        [health addObject:VRow(@"Inbox hook", gInboxHooked ? @"Found" : @"Not found - inbox hiding is off", nil)];
        [health addObject:VRow(@"Chats seen", [NSString stringWithFormat:@"%lu (if 0, open your inbox)", (unsigned long)VeilLoad(kSeen).count], nil)];
        [health addObject:VRow(@"Recovered chats", [NSString stringWithFormat:@"%lu saved", (unsigned long)VeilLoadRecovered().count], nil)];
        [secs addObject:@{ @"h": @"Health", @"rows": health }];
    }
    self.sections = secs;
    [self.table reloadData];
}

- (void)searchBar:(UISearchBar *)sb textDidChange:(NSString *)q {
    self.filter = q; [self rebuild];
    if ([q.lowercaseString isEqualToString:@"goose"] || [q.lowercaseString isEqualToString:@"honk"]) VeilShowGoose(YES);
}
- (void)searchBarSearchButtonClicked:(UISearchBar *)sb { [sb resignFirstResponder]; }

- (void)documentPicker:(UIDocumentPickerViewController *)c didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *u = urls.firstObject; if (!u) return;
    self.importNote = @"Reading export...";
    [self rebuild];
    __weak VeilManagerVC *ws = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL scoped = [u startAccessingSecurityScopedResource];
        NSString *me = nil;
        NSArray *chats = VeilParseExport(u, &me);
        if (scoped) [u stopAccessingSecurityScopedResource];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (me) [[NSUserDefaults standardUserDefaults] setObject:me forKey:kMe];
            ws.available = chats; [ws.picked removeAllObjects];
            ws.importNote = chats.count ? [NSString stringWithFormat:@"Found %lu chats. Pick which to recover.", (unsigned long)chats.count] : @"No chats found. Is this the JSON export folder?";
            [ws rebuild];
        });
    });
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)t { return self.sections.count; }
- (NSInteger)tableView:(UITableView *)t numberOfRowsInSection:(NSInteger)s { return [self.sections[s][@"rows"] count]; }
- (NSString *)tableView:(UITableView *)t titleForHeaderInSection:(NSInteger)s { return self.sections[s][@"h"]; }
- (UIView *)tableView:(UITableView *)t viewForHeaderInSection:(NSInteger)s {
    UIView *v = [UIView new];
    UILabel *l = [UILabel new]; l.translatesAutoresizingMaskIntoConstraints = NO;
    l.attributedText = [[NSAttributedString alloc] initWithString:[self.sections[s][@"h"] uppercaseString] attributes:@{
        NSFontAttributeName: [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold], NSKernAttributeName: @0.8,
        NSForegroundColorAttributeName: [UIColor colorWithWhite:1 alpha:0.5] }];
    [v addSubview:l];
    [NSLayoutConstraint activateConstraints:@[[l.leadingAnchor constraintEqualToAnchor:v.leadingAnchor constant:22], [l.bottomAnchor constraintEqualToAnchor:v.bottomAnchor constant:-7]]];
    return v;
}
- (CGFloat)tableView:(UITableView *)t heightForHeaderInSection:(NSInteger)s { return 40; }
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.table.alpha = 0; self.table.transform = CGAffineTransformMakeTranslation(0, 40);
    [UIView animateWithDuration:0.55 delay:0.05 usingSpringWithDamping:0.85 initialSpringVelocity:0.4 options:0 animations:^{
        self.table.alpha = 1; self.table.transform = CGAffineTransformIdentity; } completion:nil];
}
- (UITableViewCell *)tableView:(UITableView *)t cellForRowAtIndexPath:(NSIndexPath *)ip {
    VeilCell *c = [t dequeueReusableCellWithIdentifier:@"c"] ?: [[VeilCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"c"];
    NSDictionary *r = self.sections[ip.section][@"rows"][ip.row];
    [c configTitle:r[@"t"] sub:r[@"s"] hasSwitch:[r[@"sw"] boolValue] on:[r[@"on"] boolValue] check:[r[@"check"] boolValue]];
    c.onToggle = r[@"toggle"];
    return c;
}
- (void)tableView:(UITableView *)t didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [t deselectRowAtIndexPath:ip animated:YES];
    id tap = self.sections[ip.section][@"rows"][ip.row][@"tap"];
    if (tap && tap != [NSNull null]) ((VeilBlk)tap)();
}
@end

static void VeilOpenManager(void) {
    if (gManagerOpen) return;
    UIViewController *top = VeilTopVC(); if (!top) return;
    VeilManagerVC *m = [VeilManagerVC new];
    m.modalPresentationStyle = UIModalPresentationOverFullScreen;
    m.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    m.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    [top presentViewController:m animated:YES completion:nil];
}

#pragma mark - Goose

static void VeilShowGoose(BOOL walk);
static void VeilHonk(UIView *near, NSString *word) {
    UIWindow *w = VeilKeyWindow(); if (!w || !near.superview) return;
    UILabel *b = [UILabel new];
    b.text = [NSString stringWithFormat:@"  %@  ", word]; b.font = [UIFont systemFontOfSize:15 weight:UIFontWeightHeavy];
    b.textColor = UIColor.blackColor; b.backgroundColor = UIColor.whiteColor; b.layer.cornerRadius = 12; b.clipsToBounds = YES;
    [b sizeToFit]; b.frame = CGRectMake(0, 0, b.bounds.size.width, 26);
    CGPoint c = [near.superview convertPoint:near.center toView:w];
    b.center = CGPointMake(c.x, c.y - 52); b.alpha = 0; b.transform = CGAffineTransformMakeScale(0.4, 0.4);
    [w addSubview:b];
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleRigid] impactOccurred];
    [UIView animateWithDuration:0.35 delay:0 usingSpringWithDamping:0.5 initialSpringVelocity:1 options:0 animations:^{ b.alpha = 1; b.transform = CGAffineTransformIdentity; } completion:^(BOOL f) {
        [UIView animateWithDuration:0.4 delay:0.9 options:0 animations:^{ b.alpha = 0; b.center = CGPointMake(b.center.x, b.center.y - 20); } completion:^(BOOL g) { [b removeFromSuperview]; }];
    }];
}
static NSString *VeilHonkWord(void) {
    NSArray *w = @[@"HONK", @"honk?", @"HONK HONK", @"hjonk", @"*judges you*", @"this chat is mine now", @"HONK!!"];
    return w[arc4random_uniform((uint32_t)w.count)];
}
static void VeilGooseParade(void) {
    for (int i = 0; i < 5; i++)
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(i * 0.55 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ VeilShowGoose(YES); });
}

static void VeilShowGoose(BOOL walk) {
    UIWindow *w = VeilKeyWindow(); if (!w) return;
    if (!walk) [[w viewWithTag:7731] removeFromSuperview];
    UILabel *g = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 70, 70)];
    g.tag = walk ? 7732 : 7731; g.text = @"\U0001FABF"; g.font = [UIFont systemFontOfSize:54]; g.textAlignment = NSTextAlignmentCenter;
    g.userInteractionEnabled = YES;
    __weak UILabel *wg = g;
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] init]; tap.numberOfTapsRequired = 3;
    VeilTarget *tt = [VeilTarget with:^(id s) { [wg removeFromSuperview]; VeilOpenManager(); }];
    [tap addTarget:tt action:@selector(fire:)];
    objc_setAssociatedObject(g, "tt", tt, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [g addGestureRecognizer:tap];
    UITapGestureRecognizer *one = [[UITapGestureRecognizer alloc] init];
    VeilTarget *ot = [VeilTarget with:^(id s) { VeilHonk(wg, VeilHonkWord()); }];
    [one addTarget:ot action:@selector(fire:)];
    [one requireGestureRecognizerToFail:tap];
    objc_setAssociatedObject(g, "ot", ot, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [g addGestureRecognizer:one];
    if (walk && arc4random_uniform(30) == 0) {   // rare golden goose
        g.layer.shadowColor = [UIColor colorWithRed:1 green:0.8 blue:0.2 alpha:1].CGColor;
        g.layer.shadowRadius = 14; g.layer.shadowOpacity = 1; g.layer.shadowOffset = CGSizeZero;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ VeilHonk(wg, @"\u2728 golden honk \u2728"); });
    }
    CGFloat W = w.bounds.size.width, H = w.bounds.size.height;
    if (walk) {
        BOOL ltr = arc4random_uniform(2) == 0;
        CGFloat y = H * (0.3 + 0.45 * (arc4random_uniform(1000) / 1000.0));
        CGFloat x0 = ltr ? -50 : W + 50, x1 = ltr ? W + 50 : -50;
        g.center = CGPointMake(x0, y);
        if (!ltr) g.transform = CGAffineTransformMakeScale(-1, 1);
        [w addSubview:g];
        CABasicAnimation *a = [CABasicAnimation animationWithKeyPath:@"transform.rotation.z"];
        a.fromValue = @(-0.16); a.toValue = @(0.16); a.duration = 0.28; a.autoreverses = YES; a.repeatCount = HUGE_VALF; a.additive = YES;
        [g.layer addAnimation:a forKey:@"waddle"];
        CFTimeInterval start = CACurrentMediaTime(), dur = 11.0;
        VeilTarget *dt = [VeilTarget with:^(id link) {
            UILabel *gg = wg;
            double p = (CACurrentMediaTime() - start) / dur;
            if (!gg || !gg.superview || p >= 1) { [gg removeFromSuperview]; [(CADisplayLink *)link invalidate]; return; }
            gg.center = CGPointMake(x0 + (x1 - x0) * p, y + sin(p * 40) * 5);
        }];
        CADisplayLink *dl = [CADisplayLink displayLinkWithTarget:dt selector:@selector(fire:)];
        [dl addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    } else {
        g.center = CGPointMake(W / 2, H * 0.6); g.alpha = 0; g.transform = CGAffineTransformMakeScale(0.3, 0.3);
        [w addSubview:g];
        [UIView animateWithDuration:0.5 delay:0 usingSpringWithDamping:0.6 initialSpringVelocity:0.8 options:0 animations:^{ wg.alpha = 1; wg.transform = CGAffineTransformIdentity; } completion:nil];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(7 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            UILabel *gg = wg; if (!gg) return;
            [UIView animateWithDuration:0.4 animations:^{ gg.alpha = 0; } completion:^(BOOL f) { [gg removeFromSuperview]; }];
        });
    }
}

#pragma mark - Gestures

static void VeilToggleReveal(void) {
    gRevealed = !gRevealed;
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
}

static void VeilAddGR(UIWindow *win, UIGestureRecognizer *g, void (^fn)(UIGestureRecognizer *)) {
    __weak UIGestureRecognizer *wg = g;
    VeilTarget *t = [VeilTarget with:^(id s) {
        UIGestureRecognizer *r = wg; if (!r) return;
        if ([r isKindOfClass:[UILongPressGestureRecognizer class]] && r.state != UIGestureRecognizerStateBegan) return;
        if ([r isKindOfClass:[UITapGestureRecognizer class]] && r.state != UIGestureRecognizerStateRecognized) return;
        fn(r);
    }];
    g.delegate = t; g.cancelsTouchesInView = NO;
    [g addTarget:t action:@selector(fire:)];
    objc_setAssociatedObject(g, "t", t, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [win addGestureRecognizer:g];
}

static void VeilAttachGestures(void) {
    UIWindow *win = VeilKeyWindow();
    if (!win || objc_getAssociatedObject(win, "veil")) return;
    objc_setAssociatedObject(win, "veil", @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    UILongPressGestureRecognizer *two = [UILongPressGestureRecognizer new];
    two.numberOfTouchesRequired = 2; two.minimumPressDuration = 1.0;
    VeilAddGR(win, two, ^(UIGestureRecognizer *r) { VeilToggleReveal(); });
    UILongPressGestureRecognizer *three = [UILongPressGestureRecognizer new];
    three.numberOfTouchesRequired = 3; three.minimumPressDuration = 1.0;
    VeilAddGR(win, three, ^(UIGestureRecognizer *r) {
        [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
        VeilShowGoose(NO);
    });
    UITapGestureRecognizer *six = [UITapGestureRecognizer new];
    six.numberOfTouchesRequired = 2; six.numberOfTapsRequired = 6;
    VeilAddGR(win, six, ^(UIGestureRecognizer *r) { VeilShowGoose(YES); });
}

__attribute__((constructor)) static void VeilInit(void) {
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:nil usingBlock:^(__unused NSNotification *n) { gRevealed = NO; }];
    [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:nil usingBlock:^(__unused NSNotification *n) { VeilAttachGestures(); }];
    dispatch_async(dispatch_get_main_queue(), ^{
        __block int tries = 0;
        [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *t) {
            VeilTryInstall();
            VeilAttachGestures();
            if (gThreadHooked && gInboxHooked) { [t invalidate]; return; }
            if (++tries >= 45) {
                [t invalidate];
                if (!gThreadHooked) {
                    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"Veil"
                        message:@"Couldn't find Instagram's message list, so hiding is off. Tell the developer your Instagram version."
                        preferredStyle:UIAlertControllerStyleAlert];
                    [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
                    [VeilTopVC() presentViewController:a animated:YES completion:nil];
                }
            }
        }];
        // The goose wanders by now and then.
        [NSTimer scheduledTimerWithTimeInterval:40 repeats:YES block:^(NSTimer *t) {
            if (UIApplication.sharedApplication.applicationState == UIApplicationStateActive && !gManagerOpen && arc4random_uniform(100) < 12)
                VeilShowGoose(YES);
        }];
    });
}
