#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <math.h>
#import <unistd.h>
#import <spawn.h>
#import <sys/sysctl.h>
#import <os/log.h>
#import "ApelinBootstrap.h"

extern char **environ;

// Preferences.framework is a private framework in the dyld shared cache. The SDK
// ships a Preferences.tbd stub under System/Library/PrivateFrameworks; the build
// adds it to the framework search path. We declare only what this bundle uses.
//
// The real PSListController keeps the specifier array in its `_specifiers` ivar
// and its table rendering reads that ivar; returning rows from -specifiers
// without storing them there leaves the page an empty black table. We do not
// declare the ivar here (a local declaration would assume the wrong layout and
// the compiler would place subclass ivars inside the real object); instead we
// look the ivar up at runtime and read/write it with object_getIvar /
// object_setIvar.
//
// The app picker below is deliberately NOT a PSListController. It derives from
// PSViewController (so Preferences can push it) but owns a plain UITableView,
// which gives us search, scope switching and per-row icons without fighting
// PSListController's specifier model — and removes the whole class of
// `_specifiers` layout bugs from the picker.

#define GM_DOMAIN_STR "com.ckbso19.gameunmute"

// PSTableCellType constants
enum {
    PSGroupCell = 0,
    PSLinkCell = 1,
    PSLinkListCell = 2,
    PSListItemCell = 3,
    PSTitleValueCell = 4,
    PSSliderCell = 5,
    PSSwitchCell = 6,
};

@interface PSSpecifier : NSObject
+ (instancetype)preferenceSpecifierNamed:(NSString *)name
                                  target:(id)target
                                     set:(SEL)set
                                     get:(SEL)get
                                  detail:(Class)detail
                                    cell:(int)cell
                                    edit:(Class)edit;
+ (instancetype)groupSpecifierWithName:(NSString *)name;
- (void)setProperty:(id)value forKey:(NSString *)key;
- (id)propertyForKey:(NSString *)key;
@end

@interface PSListController : UIViewController
@end

// Base class Preferences uses for every page it pushes. Nested detail classes
// must derive from it: Preferences calls -setParentController: / -setSpecifier:
// and -initForContentSize: on pushed controllers, which a plain
// UITableViewController does not implement.
@interface PSViewController : UIViewController
@end

@interface PSListController (GameUnmutePrivate)
- (NSArray *)loadSpecifiersFromPlistName:(NSString *)name target:(id)target;
- (void)reloadSpecifiers;
@end

// LaunchServices' installed-app registry, present in the dyld shared cache at
// run time (no SDK .tbd exports it). Reached via NSClassFromString.
@interface LSApplicationProxy : NSObject
- (NSString *)bundleIdentifier;
- (NSString *)localizedName;
- (NSString *)applicationType;
- (NSArray *)appTags;
- (NSString *)applicationCategoryType;
- (NSDictionary *)iTunesMetadata;
- (NSURL *)bundleURL;
@end

@interface LSApplicationWorkspace : NSObject
+ (instancetype)defaultWorkspace;
- (NSArray *)allInstalledApplications;
@end

// Private UIKit selector used by roothide/Bootstrap and Theos private headers to
// fetch a home-screen icon for an arbitrary bundle id. format 10 is the modern
// variant; if it returns nil we fall back to the older formats.
@interface UIImage (GameUnmuteIcons)
+ (UIImage *)_applicationIconImageForBundleIdentifier:(NSString *)bundleID
                                              format:(int)format
                                               scale:(CGFloat)scale;
@end

// ---- preference helpers ----

static id gmGetPref(NSString *key) {
    CFPropertyListRef v = CFPreferencesCopyAppValue((__bridge CFStringRef)key,
                                                    CFSTR(GM_DOMAIN_STR));
    return v ? CFBridgingRelease(v) : nil;
}

static void gmSetPref(NSString *key, id value) {
    CFPreferencesSetAppValue((__bridge CFStringRef)key,
                             (__bridge CFPropertyListRef)value,
                             CFSTR(GM_DOMAIN_STR));
    CFPreferencesAppSynchronize(CFSTR(GM_DOMAIN_STR));
}

static NSString *gmMode(void) {
    id m = gmGetPref(@"mode");
    return [m isKindOfClass:[NSString class]] ? m : @"games";
}

static NSDictionary *gmApps(void) {
    id d = gmGetPref(@"apps");
    return [d isKindOfClass:[NSDictionary class]] ? d : @{};
}

// ---- game detection ----

// No single signal covers every install. App Store games carry iTunesMetadata
// (genreId 6014 / 7001-7019); some carry the "game" launch tag; only a minority
// set LSApplicationCategoryType. Sideloaded IPAs (TrollStore / LiveContainer /
// Esign) usually carry none of these, which is exactly why the whitelist mode
// exists. Returning NO here is the safe direction: a missed game simply does not
// get unmuted until the user turns it on manually.
// File markers for engines that ship plainly visible inside the bundle. On
// jailbroken devices most App Store / sideloaded games carry no iTunesMetadata
// and no appTags, so a directory probe is often the only signal we have.
// Every marker below is specific enough to not hit ordinary apps.
static BOOL gmPathExists(NSString *path) {
    return path.length > 0 && [[NSFileManager defaultManager] fileExistsAtPath:path];
}

static BOOL gmBundleLooksLikeGame(id proxy) {
    NSURL *burl = nil;
    @try { burl = [proxy performSelector:@selector(bundleURL)]; } @catch (__unused NSException *e) {}
    if (![burl isKindOfClass:[NSURL class]]) return NO;
    NSString *root = burl.path;
    if (root.length == 0) return NO;
    if (gmPathExists([root stringByAppendingPathComponent:@"ue4commandline.txt"]) ||
        (gmPathExists([root stringByAppendingPathComponent:@"cookeddata"]) &&
         gmPathExists([root stringByAppendingPathComponent:@"engine/content"]))) {
        return YES;
    }
    if (gmPathExists([root stringByAppendingPathComponent:@"Data/data.unity3d"])) {
        return YES;
    }
    if (gmPathExists([root stringByAppendingPathComponent:@"StardewValley.dll"]) ||
        gmPathExists([root stringByAppendingPathComponent:@"MonoGame.Framework.dll"])) {
        return YES;
    }
    // Bundle identifiers of well-known games (real-world names vary a lot and
    // often look like ordinary company domains).
    NSString *bid = nil;
    @try { bid = [proxy performSelector:@selector(bundleIdentifier)]; } @catch (__unused NSException *e) {}
    if ([bid isKindOfClass:[NSString class]]) {
        NSString *lower = bid.lowercaseString;
        if ([lower hasSuffix:@".stardewvalley"] ||
            [lower rangeOfString:@"stardewvalley"].location != NSNotFound ||
            ([lower rangeOfString:@"nrc"].location != NSNotFound && [lower hasPrefix:@"com.tencent."])) {
            return YES;
        }
    }
    return NO;
}

static BOOL gmProxyIsGame(id proxy) {
    @try {
        id tags = [proxy performSelector:@selector(appTags)];
        if ([tags isKindOfClass:[NSArray class]] && [tags containsObject:@"game"]) {
            return YES;
        }
    } @catch (__unused NSException *e) {}

    @try {
        id cat = [proxy performSelector:@selector(applicationCategoryType)];
        if ([cat isKindOfClass:[NSString class]] && [cat rangeOfString:@"games"].location != NSNotFound) {
            return YES;
        }
    } @catch (__unused NSException *e) {}

    @try {
        id meta = [proxy performSelector:@selector(iTunesMetadata)];
        if ([meta isKindOfClass:[NSDictionary class]]) {
            id gid = meta[@"genreId"];
            if (gid != nil) {
                NSInteger g = [gid integerValue];
                if (g == 6014 || (g >= 7001 && g <= 7019)) return YES;
            }
            id genres = meta[@"genres"];
            if ([genres isKindOfClass:[NSArray class]]) {
                for (id genre in genres) {
                    if ([[genre description] rangeOfString:@"Games" options:NSCaseInsensitiveSearch].location != NSNotFound) {
                        return YES;
                    }
                }
            }
        }
    } @catch (__unused NSException *e) {}

    @try {
        id burl = [proxy performSelector:@selector(bundleURL)];
        if ([burl isKindOfClass:[NSURL class]]) {
            NSBundle *b = [NSBundle bundleWithURL:burl];
            NSString *t = [b objectForInfoDictionaryKey:@"LSApplicationCategoryType"];
            if ([t isKindOfClass:[NSString class]] && [t rangeOfString:@"games"].location != NSNotFound) {
                return YES;
            }
        }
    } @catch (__unused NSException *e) {}

    // Last resort: look for engine files inside the bundle.
    if (gmBundleLooksLikeGame(proxy)) return YES;

    return NO;
}

static NSArray *gmAllInstalled(void) {
    Class wsClass = NSClassFromString(@"LSApplicationWorkspace");
    id workspace = wsClass ? [wsClass performSelector:@selector(defaultWorkspace)] : nil;
    NSArray *installed = workspace ? [workspace performSelector:@selector(allInstalledApplications)] : nil;
    return [installed isKindOfClass:[NSArray class]] ? installed : @[];
}

// Sideloaded apps (e.g. an App Store game installed via a third-party IPA
// store) are reported by LaunchServices as applicationType "System", not
// "User".  Those still belong in the app list: anything whose bundle lives in
// a /private/var/containers/Bundle/Application/<UUID>/ container is a real
// app, while Apple's built-in apps live under /Applications.  The container
// path also excludes the jailbreak's own bootstrap apps (under .jbroot-).
static BOOL gmIsUserApp(id proxy) {
    @try {
        NSString *type = [proxy performSelector:@selector(applicationType)];
        if ([type isEqualToString:@"User"]) return YES;
    } @catch (__unused NSException *e) {}
    // A handful of real user apps (sideloaded IPAs, and on some iOS builds
    // built-in apps like Clock or Notes stored in user containers) come back
    // as "System" while their bundle lives in /private/var/containers/Bundle/
    // Application/<UUID>/.  Include those, but skip Apple's own apps and the
    // jailbreak bootstrap's apps.
    NSURL *u = nil;
    @try { u = [proxy performSelector:@selector(bundleURL)]; } @catch (__unused NSException *e) {}
    if ([u isKindOfClass:[NSURL class]]) {
        NSString *p = u.path;
        if ([p hasPrefix:@"/private/var/containers/Bundle/Application/"] &&
            [p rangeOfString:@"/.jbroot-"].location == NSNotFound) {
            NSString *bid = nil;
            @try { bid = [proxy performSelector:@selector(bundleIdentifier)]; } @catch (__unused NSException *e) {}
            if ([bid isKindOfClass:[NSString class]] && ![bid hasPrefix:@"com.apple."]) {
                return YES;
            }
        }
    }
    return NO;
}

// Scan installed apps and write the detected game bundle ids into the `games`
// preference so the tweak can consult it cheaply. Always write — even an empty
// array — because the tweak treats "key present" as "Settings has scanned";
// an empty array then correctly means "no games found", not "unknown".
static NSArray *gmRefreshGames(void) {
    NSMutableArray *games = [NSMutableArray array];
    for (id proxy in gmAllInstalled()) {
        NSString *bid = nil;
        @try { bid = [proxy performSelector:@selector(bundleIdentifier)]; } @catch (__unused NSException *e) {}
        if (![bid isKindOfClass:[NSString class]] || bid.length == 0) continue;
        if (gmProxyIsGame(proxy)) [games addObject:bid];
    }
    gmSetPref(@"games", games);
    return games;
}

// bundle id -> bundle URL. Cached: building it walks every installed app once,
// where the old gmBundleURLForID walked all apps per row (O(apps²), a visible
// hang on devices with a few hundred apps). loadApps() resets it on entry.
static NSDictionary *gmURLCache = nil;

static NSObject *gmURLCacheLock(void) {
    static NSObject *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [[NSObject alloc] init]; });
    return lock;
}

static void gmResetURLCache(void) {
    @synchronized(gmURLCacheLock()) {
        gmURLCache = nil;
    }
}

static NSURL *gmBundleURLForID(NSString *bundleID) {
    if (!bundleID) return nil;
    @synchronized(gmURLCacheLock()) {
        if (!gmURLCache) {
            NSMutableDictionary *map = [NSMutableDictionary dictionary];
            for (id proxy in gmAllInstalled()) {
                NSString *bid = nil;
                id u = nil;
                @try { bid = [proxy performSelector:@selector(bundleIdentifier)]; } @catch (__unused NSException *e) {}
                @try { u = [proxy performSelector:@selector(bundleURL)]; } @catch (__unused NSException *e) {}
                if ([bid isKindOfClass:[NSString class]] && bid.length > 0 && [u isKindOfClass:[NSURL class]]) {
                    map[bid] = u;
                }
            }
            gmURLCache = [map copy];
        }
        return gmURLCache[bundleID];
    }
}

// Read an icon bitmap from the app bundle's own files. Asset catalogs store
// pre-rendered PNGs, so AppIcon60x60@2x.png / AppIcon60x60@3x.png covers most
// modern apps; older ones use Icon.png / Icon@2x.png.
static UIImage *gmBundleIconFromDisk(NSString *bundleID) {
    NSURL *url = gmBundleURLForID(bundleID);
    if (!url) return nil;
    NSBundle *b = [NSBundle bundleWithURL:url];
    if (!b) return nil;
    NSString *path = [b pathForResource:@"AppIcon60x60@3x" ofType:@"png"];
    if (!path) path = [b pathForResource:@"AppIcon60x60@2x" ofType:@"png"];
    if (!path) path = [b pathForResource:@"AppIcon60x60" ofType:@"png"];
    if (!path) path = [b pathForResource:@"AppIcons60x60@2x" ofType:@"png"];
    if (!path) path = [b pathForResource:@"Icon@3x" ofType:@"png"];
    if (!path) path = [b pathForResource:@"Icon@2x" ofType:@"png"];
    if (!path) path = [b pathForResource:@"Icon" ofType:@"png"];
    if (!path) path = [b pathForResource:@"icon@3x" ofType:@"png"];
    if (!path) path = [b pathForResource:@"icon@2x" ofType:@"png"];
    if (!path) path = [b pathForResource:@"icon" ofType:@"png"];
    return path ? [UIImage imageWithContentsOfFile:path] : nil;
}

// ---- root page (plist-driven) ----

static Ivar specifiersIvar(void) {
    return class_getInstanceVariable([PSListController class], "_specifiers");
}

// Private system classes used to ask SpringBoard to relaunch cleanly (the same
// SBSRelaunchAction path sbreload uses) without sbreload's 2-second PID poll
// and launchd fallback, which stops backboardd as well and resets brightness.
@interface NSObject (GameUnmuteRelaunch)
+ (id)actionWithReason:(NSString *)reason options:(NSUInteger)options targetURL:(NSURL *)url;
- (void)sendActions:(NSSet *)actions withResult:(id)result;
@end

// Find a running process by its short name (p_comm). Returns -1 when sysctl is
// unavailable in this sandbox.
static pid_t gmFindPIDNamed(const char *name) {
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0 };
    size_t len = 0;
    if (sysctl(mib, 4, NULL, &len, NULL, 0) != 0 || len == 0) return -1;
    struct kinfo_proc *procs = malloc(len);
    if (!procs) return -1;
    if (sysctl(mib, 4, procs, &len, NULL, 0) != 0) {
        free(procs);
        return -1;
    }
    pid_t result = -1;
    size_t count = len / sizeof(struct kinfo_proc);
    for (size_t i = 0; i < count; i++) {
        if (strcmp(procs[i].kp_proc.p_comm, name) == 0) {
            result = procs[i].kp_proc.p_pid;
            break;
        }
    }
    free(procs);
    return result;
}

@interface GameUnmuteRootListController : PSListController
// Strong owner for the specifier array. object_setIvar does not retain, so if
// we only poked the ivar the autoreleased array from loadSpecifiersFromPlistName
// could die under the table's feet. Holding it here guarantees its lifetime.
@property (nonatomic, strong) NSArray *ownedSpecifiers;
@end

@implementation GameUnmuteRootListController

- (void)viewDidLoad {
    [super viewDidLoad];
    // Top-right "注销" button: restart SpringBoard so a freshly installed
    // tweak picks up its new dylib without leaving Settings.
    UIBarButtonItem *respringItem =
        [[UIBarButtonItem alloc] initWithTitle:@"注销"
                                         style:UIBarButtonItemStylePlain
                                        target:self
                                        action:@selector(gmConfirmRespring)];
    self.navigationItem.rightBarButtonItem = respringItem;

    // Seed the `games` list as soon as the user opens Settings, so "只对游戏生效"
    // works without first visiting the app picker. Run on the main queue after
    // the page is up: LaunchServices proxy queries are what Settings itself does
    // on the main thread, and the @try keeps a surprise exception from taking
    // Settings down while the page loads.
    // Scan off the main thread: LaunchServices queries + bundle probes walk every
    // installed app (~100 ms) and would stall the push animation of this page.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @try {
            gmRefreshGames();
        } @catch (__unused NSException *e) {}
    });
}

- (void)gmConfirmRespring {
    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:@"注销"
                                            message:@"将重启 SpringBoard 主屏幕，未保存的界面状态会重置。是否继续？"
                                     preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消"
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"注销"
                                              style:UIAlertActionStyleDestructive
                                            handler:^(__unused UIAlertAction *action) {
        [self gmDoRespring];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

// Restart SpringBoard. First ask launchd to restart it (kickstart): this takes
// under a second and leaves backboardd running, so display brightness stays
// put. If SpringBoard has not been replaced within 1.5 s (launchctl missing or
// blocked), fall back to SBSRelaunchAction and then to the bootstrap's
// sbreload / FBSSystemService. The display brightness is saved just before the
// relaunch and restored by the tweak when SpringBoard starts again, because a
// backboardd respawn resets backlight to full brightness. Called only after
// the user confirms in the alert above.
- (void)gmDoRespring {
    static os_log_t log;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ log = os_log_create("com.ckbso19.gameunmute", "prefs"); });

    CGFloat brightness = UIScreen.mainScreen.brightness;
    if (brightness > 0.001) {
        gmSetPref(@"gmPendingBrightness", @(brightness));
        gmSetPref(@"gmPendingBrightnessUntil",
                  @([[NSDate date] timeIntervalSince1970] + 25.0));
    }
    os_log(log, "respring: brightness=%.3f", (double)brightness);

    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *launchctl = nil;
    NSString *boot = ApelinBootstrapPath(@"/usr/bin/launchctl");
    if (boot.length && [fm isExecutableFileAtPath:boot]) launchctl = boot;
    if (!launchctl && [fm isExecutableFileAtPath:@"/usr/bin/launchctl"]) {
        launchctl = @"/usr/bin/launchctl";
    }
    if (launchctl) {
        pid_t sbBefore = gmFindPIDNamed("SpringBoard");
        pid_t pid = 0;
        char *argv[] = {
            (char *)launchctl.UTF8String,
            (char *)"kickstart", (char *)"-k",
            (char *)"user/foreground/com.apple.SpringBoard", NULL
        };
        int rc = posix_spawn(&pid, launchctl.UTF8String, NULL, NULL, argv, environ);
        os_log(log, "respring: launchctl rc=%d pid=%d sbBefore=%d",
               rc, pid, sbBefore);
        if (rc == 0) {
            NSTimeInterval started = [[NSDate date] timeIntervalSince1970];
            __weak typeof(self) weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
                pid_t sbAfter = gmFindPIDNamed("SpringBoard");
                BOOL replaced = (sbBefore > 0 && sbAfter > 0 && sbAfter != sbBefore);
                BOOL stillHere = (UIApplication.sharedApplication.applicationState
                                  == UIApplicationStateActive);
                os_log(log, "respring: after 1.5s sbAfter=%d replaced=%d active=%d dt=%.1f",
                       sbAfter, replaced, stillHere, now - started);
                // A blocked block (Settings suspended during the respring) runs
                // much later, after the relaunch has already happened.
                if (now - started > 4.0) return;
                if (!replaced && stillHere) [weakSelf gmFallbackRespring];
            });
            return;
        }
        os_log(log, "respring: launchctl spawn failed rc=%d, falling back", rc);
    } else {
        os_log(log, "respring: launchctl not found, falling back");
    }
    [self gmFallbackRespring];
}

- (void)gmFallbackRespring {
    static os_log_t log;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ log = os_log_create("com.ckbso19.gameunmute", "prefs"); });

    dlopen("/System/Library/PrivateFrameworks/FrontBoardServices.framework/FrontBoardServices", RTLD_NOW);
    dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices", RTLD_NOW);
    Class actionClass = NSClassFromString(@"SBSRelaunchAction");
    Class serviceClass = NSClassFromString(@"FBSSystemService");
    if (actionClass && serviceClass) {
        @try {
            id action = [(id)actionClass actionWithReason:@"respring" options:5 targetURL:nil];
            id service = [(id)serviceClass performSelector:@selector(sharedService)];
            if (action && service) {
                [service sendActions:[NSSet setWithObject:action] withResult:nil];
                os_log(log, "respring: SBSRelaunchAction sent");
                return;
            }
        } @catch (__unused NSException *e) {
            os_log(log, "respring: SBSRelaunchAction threw");
        }
    }
    os_log(log, "respring: SBSRelaunchAction unavailable, falling back");

    NSString *sbreload = nil;
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    NSString *boot = ApelinBootstrapPath(@"/usr/bin/sbreload");
    if (boot) [candidates addObject:boot];
    [candidates addObjectsFromArray:@[ @"/usr/bin/sbreload", @"/var/jb/usr/bin/sbreload" ]];
    NSString *bp = [[NSBundle bundleForClass:[self class]] bundlePath];
    NSArray<NSString *> *spellings = @[ bp ?: @"", [bp stringByResolvingSymlinksInPath] ?: @"" ];
    for (NSString *spelling in spellings) {
        NSArray<NSString *> *parts = [spelling componentsSeparatedByString:@"/"];
        for (NSUInteger i = 0; i < parts.count; i++) {
            if ([parts[i] hasPrefix:@".jbroot-"]) {
                NSString *root = [[parts subarrayWithRange:NSMakeRange(0, i + 1)] componentsJoinedByString:@"/"];
                [candidates addObject:[root stringByAppendingString:@"/usr/bin/sbreload"]];
                break;
            }
        }
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *name in [fm contentsOfDirectoryAtPath:@"/private/var/containers/Bundle/Application" error:NULL]) {
        if ([name hasPrefix:@".jbroot-"]) {
            [candidates addObject:[NSString stringWithFormat:
                @"/private/var/containers/Bundle/Application/%@/usr/bin/sbreload", name]];
        }
    }
    for (NSString *candidate in candidates) {
        if (candidate.length && [fm isExecutableFileAtPath:candidate]) {
            sbreload = candidate;
            break;
        }
    }
    os_log(log, "respring: bundlePath=%{public}@ chosen=%{public}@",
           bp ?: @"(nil)", sbreload ?: @"(none)");
    if (sbreload) {
        os_log(log, "respring: spawning %{public}@", sbreload);
        pid_t pid = 0;
        char *argv[] = { (char *)sbreload.UTF8String, NULL };
        int rc = posix_spawn(&pid, sbreload.UTF8String, NULL, NULL, argv, environ);
        if (rc == 0) return;
        os_log(log, "respring: posix_spawn failed rc=%d, trying FBSSystemService", rc);
    } else {
        os_log(log, "respring: sbreload not found, trying FBSSystemService");
    }

    Class fbsClass = NSClassFromString(@"FBSSystemService");
    id service = fbsClass ? [fbsClass performSelector:@selector(sharedService)] : nil;
    SEL sel = @selector(terminateApplication:forReason:andReport:withDescription:);
    if (service && [service respondsToSelector:sel]) {
        @try {
            NSMethodSignature *sig = [service methodSignatureForSelector:sel];
            NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
            [inv setTarget:service];
            [inv setSelector:sel];
            NSString *bundle = @"com.apple.SpringBoard";
            [inv setArgument:&bundle atIndex:2];
            [inv invoke];
            os_log(log, "respring: FBSSystemService invoked");
            return;
        } @catch (__unused NSException *e) {
            os_log(log, "respring: FBSSystemService threw");
        }
    }
}

- (NSArray *)specifiers {
    Ivar iv = specifiersIvar();
    NSArray *specifiers = iv ? object_getIvar(self, iv) : nil;
    if (!specifiers) {
        specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
        if (specifiers) {
            self.ownedSpecifiers = specifiers;
            if (iv) object_setIvar(self, iv, specifiers);
        }
    }
    return specifiers;
}

@end

// ---- app picker: games / all, searchable, with icons ----

@interface GameUnmuteAppCell : UITableViewCell
@property (nonatomic, strong) UISwitch *toggle;
@property (nonatomic, strong) UIImageView *appIconView;
@property (nonatomic, strong) UILabel *nameLabel;
@property (nonatomic, strong) UILabel *bundleLabel;
@property (nonatomic, copy) NSString *bundleID;
@property (nonatomic, assign) BOOL isGame;
@end

@implementation GameUnmuteAppCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithStyle:UITableViewCellStyleDefault reuseIdentifier:reuseIdentifier];
    if (self) {
        _toggle = [[UISwitch alloc] init];
        self.accessoryView = _toggle;
        // Tapping the row only flips the switch; it should never look like a
        // selected table cell.
        self.selectionStyle = UITableViewCellSelectionStyleNone;

        // Own views instead of the built-in imageView / textLabel: the
        // subtitle-style cell reserves a variable-width text column and a wide
        // gutter around the icon that cannot be made tight enough.
        _appIconView = [[UIImageView alloc] init];
        _appIconView.contentMode = UIViewContentModeScaleAspectFit;
        _appIconView.layer.cornerRadius = 8;
        _appIconView.clipsToBounds = YES;
        _appIconView.backgroundColor = [UIColor tertiarySystemFillColor];
        [self.contentView addSubview:_appIconView];

        _nameLabel = [[UILabel alloc] init];
        _nameLabel.font = [UIFont systemFontOfSize:16];
        _nameLabel.textColor = [UIColor labelColor];
        _nameLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        [self.contentView addSubview:_nameLabel];

        _bundleLabel = [[UILabel alloc] init];
        _bundleLabel.font = [UIFont systemFontOfSize:12];
        _bundleLabel.textColor = [UIColor secondaryLabelColor];
        _bundleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        [self.contentView addSubview:_bundleLabel];

        self.separatorInset = UIEdgeInsetsMake(0, 60, 0, 16);
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    // Keep the two text rows as one block vertically centred in the content
    // rect, and centre the icon against that same block so icon and text block
    // share a midline.
    CGFloat cellH = self.contentView.bounds.size.height;
    CGFloat iconSide = 34;
    CGFloat iconX = 8;
    CGFloat nameH = 20;
    CGFloat bundleH = 16;
    CGFloat rowGap = 3;
    CGFloat blockH = nameH + rowGap + bundleH;
    CGFloat textTop = (cellH - blockH) / 2;
    // Keep the icon-to-text gap roomy (about twice the earlier tight value).
    CGFloat textX = iconX + iconSide + 18;
    CGFloat rightInset = 8;
    CGFloat textW = MAX(0, self.contentView.bounds.size.width - textX - rightInset);
    self.nameLabel.frame = CGRectMake(textX, textTop, textW, nameH);
    self.bundleLabel.frame = CGRectMake(textX, textTop + nameH + rowGap, textW, bundleH);
    self.appIconView.frame = CGRectMake(iconX, (cellH - iconSide) / 2, iconSide, iconSide);
}

@end

@interface GameUnmuteAppListController : PSViewController <UITableViewDataSource, UITableViewDelegate, UISearchBarDelegate>
// Two tables (游戏 / 全部) live in the view hierarchy at once under a shared
// fixed header (search bar + segmented control). The inactive table is kept
// pre-laid-out at alpha 0, so switching scope only slides/fades a ready table
// over the old one — the header itself never moves or redraws.
@property (nonatomic, strong) UITableView *gameTable;
@property (nonatomic, strong) UITableView *allTable;
@property (nonatomic, strong) UIView *headerView;
@property (nonatomic, strong) UISearchBar *searchBar;
@property (nonatomic, strong) UISegmentedControl *scopeControl;
@property (nonatomic, assign) NSInteger selectedScope;  // 0 游戏, 1 全部
@property (nonatomic, assign) BOOL gameTableDirty;
@property (nonatomic, assign) BOOL allTableDirty;
@property (nonatomic, assign) NSUInteger transitionGeneration;
@property (nonatomic, assign) NSUInteger filterGeneration;
@property (nonatomic, strong) NSArray *allRows;      // all apps: @{name,bundle,game}
@property (nonatomic, strong) NSArray *gameDisplay;  // display rows for games
@property (nonatomic, strong) NSArray *otherDisplay; // display rows for other apps
@property (nonatomic, copy) NSString *filterText;    // text the filtered caches match
@property (nonatomic, strong) NSArray *filteredGames;
@property (nonatomic, strong) NSArray *filteredOthers;
@property (nonatomic, copy) NSString *cachedMode;
@property (nonatomic, copy) NSDictionary *cachedApps;
@property (nonatomic, strong) NSMutableDictionary *iconCache; // main thread only
@property (nonatomic, strong) NSMutableSet *iconsInFlight;    // main thread only
@property (nonatomic, strong) dispatch_queue_t iconQueue;
@property (nonatomic, assign) NSUInteger dataGeneration;
@property (nonatomic, assign) NSUInteger scanGeneration;
@end

static BOOL gmRowMatchesText(NSDictionary *row, NSString *text) {
    if (text.length == 0) return YES;
    if ([row[@"name"] rangeOfString:text options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
    if ([row[@"bundle"] rangeOfString:text options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
    return NO;
}

static char kGMBundleKey;

// Icons persist across page entries so reopening 应用列表 is instant.
static NSMutableDictionary *gmSharedIconCache(void) {
    static NSMutableDictionary *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMutableDictionary dictionary]; });
    return cache;
}

@implementation GameUnmuteAppListController

- (instancetype)init {
    return [super init];
}

- (void)loadView {
    // Build our own view rather than trusting PSViewController's default.
    UIView *v = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 480)];
    v.backgroundColor = [UIColor systemGroupedBackgroundColor];
    self.view = v;
}

- (UITableView *)makeAppTable {
    UITableView *tv = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStyleInsetGrouped];
    tv.dataSource = self;
    tv.delegate = self;
    tv.rowHeight = 64;
    tv.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    tv.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    tv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    return tv;
}

- (UISearchBar *)makeSearchBar {
    UISearchBar *bar = [[UISearchBar alloc] init];
    bar.delegate = self;
    bar.placeholder = @"搜索应用";
    // Drop UISearchBar's own background strip: in dark mode it draws light
    // hairlines above and below the field on top of the grouped background.
    bar.backgroundImage = [[UIImage alloc] init];
    bar.backgroundColor = [UIColor clearColor];
    bar.opaque = NO;
    // No built-in scope buttons: UISearchBar's own scope strip makes the search
    // field first responder on touch (15+ ms to resign) and runs its own slide
    // animation. We use a plain UISegmentedControl in the same spot instead.
    bar.showsScopeBar = NO;
    bar.searchFieldBackgroundPositionAdjustment = UIOffsetZero;
    bar.autocapitalizationType = UITextAutocapitalizationTypeNone;
    bar.autocorrectionType = UITextAutocorrectionTypeNo;
    bar.spellCheckingType = UITextSpellCheckingTypeNo;
    [bar sizeToFit];
    return bar;
}

- (UISegmentedControl *)makeScopeControl {
    UISegmentedControl *seg = [[UISegmentedControl alloc] initWithItems:@[ @"游戏", @"全部" ]];
    seg.selectedSegmentIndex = self.selectedScope;
    seg.apportionsSegmentWidthsByContent = NO;
    [seg addTarget:self action:@selector(scopeChanged:) forControlEvents:UIControlEventValueChanged];
    return seg;
}

// Header = plain search bar on top, segmented scope control below it; total
// height stays 96 pt. It is a fixed sibling of the two tables, not part of
// either table, so switching scopes leaves it untouched.
static const CGFloat kGMHeaderHeight = 96.0;

- (void)layoutHeaderBar:(UISearchBar *)bar scope:(UISegmentedControl *)seg width:(CGFloat)w {
    if (!bar || !seg || w <= 0) return;
    [bar sizeToFit];
    CGFloat barH = MAX(44.0, bar.frame.size.height);
    CGFloat segTop = MAX(barH, 56.0);
    CGFloat segH = 32.0;
    CGFloat segW = MIN(247.0, w - 48.0);
    bar.frame = CGRectMake(0, 0, w, barH);
    seg.frame = CGRectMake(round((w - segW) / 2.0), segTop, segW, segH);
}

- (UITableView *)activeTable {
    return (self.selectedScope == 0) ? self.gameTable : self.allTable;
}

- (UITableView *)inactiveTable {
    return (self.selectedScope == 0) ? self.allTable : self.gameTable;
}

- (UISearchBar *)activeSearchBar {
    return self.searchBar;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"应用列表";
    self.selectedScope = [gmMode() isEqualToString:@"whitelist"] ? 1 : 0;
    self.iconCache = gmSharedIconCache();
    self.iconsInFlight = [NSMutableSet set];
    self.iconQueue = dispatch_queue_create("com.ckbso19.gameunmute.icons", DISPATCH_QUEUE_CONCURRENT);

    self.headerView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, kGMHeaderHeight)];
    // Match the inset-grouped table background: a clear header showed the
    // white view background as a strip above and below the search field.
    self.headerView.backgroundColor = [UIColor systemGroupedBackgroundColor];
    self.searchBar = [self makeSearchBar];
    self.scopeControl = [self makeScopeControl];
    [self.headerView addSubview:self.searchBar];
    [self.headerView addSubview:self.scopeControl];

    self.gameTable = [self makeAppTable];
    self.allTable = [self makeAppTable];

    [self.view addSubview:self.gameTable];
    [self.view addSubview:self.allTable];
    [self.view addSubview:self.headerView];
    UITableView *active = [self activeTable];
    UITableView *hidden = [self inactiveTable];
    active.alpha = 1.0;
    active.userInteractionEnabled = YES;
    hidden.alpha = 0.0;
    hidden.userInteractionEnabled = NO;

    [self loadApps];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // Keep the search field out of the way: no keyboard, no auto scroll.
    UITableView *active = [self activeTable];
    active.contentOffset = CGPointZero;
    UISearchBar *bar = self.searchBar;
    if (bar.searchTextField.isFirstResponder) [bar endEditing:YES];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat w = self.view.bounds.size.width, h = self.view.bounds.size.height;
    if (w <= 0 || h <= 0) return;
    CGFloat top = self.view.safeAreaInsets.top;
    CGFloat bottom = self.view.safeAreaInsets.bottom;
    CGRect hf = CGRectMake(0, top, w, kGMHeaderHeight);
    if (!CGRectEqualToRect(self.headerView.frame, hf)) {
        self.headerView.frame = hf;
        [self layoutHeaderBar:self.searchBar scope:self.scopeControl width:w];
    }
    CGRect tf = CGRectMake(0, top + kGMHeaderHeight, w, MAX(0, h - top - kGMHeaderHeight - bottom));
    if (!CGRectEqualToRect(self.gameTable.frame, tf)) self.gameTable.frame = tf;
    if (!CGRectEqualToRect(self.allTable.frame, tf)) self.allTable.frame = tf;
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    // Re-assert after layout so a stale first-responder can't leave the keyboard
    // up on entry (checked first, so this costs nothing when nothing is focused).
    UISearchBar *bar = self.searchBar;
    if (bar.searchTextField.isFirstResponder) [bar endEditing:YES];
}

- (void)loadApps {
    NSUInteger scanGen = ++self.scanGeneration;
    __weak GameUnmuteAppListController *weakSelf = self;
    // Scanning LaunchServices + probing every bundle takes ~100 ms; doing it on
    // the main thread stalled the push animation into this page.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        CFAbsoluteTime tScan0 = CFAbsoluteTimeGetCurrent();
        gmResetURLCache();
        NSMutableArray *rows = [NSMutableArray array];
        NSMutableArray *games = [NSMutableArray array];
        @try {
            for (id proxy in gmAllInstalled()) {
                if (!gmIsUserApp(proxy)) continue;
                NSString *bid = nil, *name = nil;
                @try { bid = [proxy performSelector:@selector(bundleIdentifier)]; } @catch (__unused NSException *e) {}
                @try { name = [proxy performSelector:@selector(localizedName)]; } @catch (__unused NSException *e) {}
                if (![bid isKindOfClass:[NSString class]] || bid.length == 0) continue;
                if (![name isKindOfClass:[NSString class]] || name.length == 0) name = bid;
                BOOL isGame = gmProxyIsGame(proxy);
                if (isGame) [games addObject:bid];
                [rows addObject:@{ @"name": name, @"bundle": bid, @"game": @(isGame) }];
            }
        } @catch (__unused NSException *e) {}
        CFAbsoluteTime tScan1 = CFAbsoluteTimeGetCurrent();
        static os_log_t log;
        static dispatch_once_t once;
        dispatch_once(&once, ^{ log = os_log_create("com.ckbso19.gameunmute", "prefs"); });
        os_log(log, "perf loadApps scan=%.2fms apps=%lu", (tScan1 - tScan0) * 1000.0, (unsigned long)rows.count);
        [rows sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return [a[@"name"] localizedCaseInsensitiveCompare:b[@"name"]];
        }];
        // Always write, even empty: the tweak reads "key present" as "scanned".
        @try { gmSetPref(@"games", [games copy]); } @catch (__unused NSException *e) {}

        // Per-scope display lists are built once per scan, so switching scope
        // only swaps which pre-built table is visible.
        NSMutableArray *gameList = [NSMutableArray arrayWithCapacity:games.count];
        NSMutableArray *otherList = [NSMutableArray arrayWithCapacity:rows.count];
        [rows enumerateObjectsUsingBlock:^(NSDictionary *row, NSUInteger i, __unused BOOL *stop) {
            NSDictionary *out = @{ @"name": row[@"name"], @"bundle": row[@"bundle"],
                                   @"game": row[@"game"], @"index": @(i) };
            if ([row[@"game"] boolValue]) [gameList addObject:out];
            else [otherList addObject:out];
        }];
        NSArray *gameDisplay = [gameList copy];
        NSArray *otherDisplay = [otherList copy];
        NSArray *allRows = [rows copy];

        dispatch_async(dispatch_get_main_queue(), ^{
            GameUnmuteAppListController *strongSelf = weakSelf;
            if (!strongSelf || strongSelf.scanGeneration != scanGen) return;
            strongSelf.allRows = allRows;
            strongSelf.gameDisplay = gameDisplay;
            strongSelf.otherDisplay = otherDisplay;
            strongSelf.filteredGames = gameDisplay;
            strongSelf.filteredOthers = otherDisplay;
            strongSelf.filterText = nil; // recompute against the current bar text
            strongSelf.cachedMode = nil;
            strongSelf.cachedApps = nil;
            strongSelf.dataGeneration += 1;
            [strongSelf applySearchFilter];
            // Warm every icon in the background right away (off the main
            // thread), so scrolling 全部 never waits on a first-time load.
            [strongSelf prefetchAllIcons];
            // Populate the visible scope now; leave the hidden table for idle
            // time so the scan result never collides with the push animation.
            UITableView *active = [strongSelf activeTable];
            [active reloadData];
            if (active == strongSelf.gameTable) {
                strongSelf.gameTableDirty = NO;
                strongSelf.allTableDirty = YES;
            } else {
                strongSelf.allTableDirty = NO;
                strongSelf.gameTableDirty = YES;
            }
            [strongSelf scheduleIdleWork:strongSelf.dataGeneration];
        });
    });
}

- (void)prefetchAllIcons {
    NSMutableOrderedSet *seen = [NSMutableOrderedSet orderedSet];
    for (NSDictionary *row in self.gameDisplay ?: @[]) {
        if (row[@"bundle"]) [seen addObject:row[@"bundle"]];
    }
    for (NSDictionary *row in self.otherDisplay ?: @[]) {
        if (row[@"bundle"]) [seen addObject:row[@"bundle"]];
    }
    for (NSString *bid in seen) [self requestIconForBundle:bid];
}

// Runs half a second after the scan lands and the push animation is done:
// builds the hidden table's cells so the later scope switch is a pure fade
// with no layout work.
- (void)scheduleIdleWork:(NSUInteger)generation {
    __weak GameUnmuteAppListController *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        GameUnmuteAppListController *strongSelf = weakSelf;
        if (!strongSelf || strongSelf.dataGeneration != generation) return;
        UITableView *hidden = [strongSelf inactiveTable];
        BOOL dirty = (hidden == strongSelf.gameTable) ? strongSelf.gameTableDirty : strongSelf.allTableDirty;
        if (dirty) {
            [strongSelf syncToggleStatesInTable:hidden];
            [hidden reloadData];
            [hidden layoutIfNeeded];
            if (hidden == strongSelf.gameTable) strongSelf.gameTableDirty = NO;
            else strongSelf.allTableDirty = NO;
        }
    });
}

// Per-table section arrays from the already-filtered caches. O(1).
- (NSArray *)sectionsForTable:(UITableView *)tableView {
    NSArray *g = self.filteredGames ?: @[];
    if (tableView == self.gameTable) return @[ g ];
    NSArray *o = self.filteredOthers ?: @[];
    return @[ g, o ];
}

// Recompute the filtered caches for the current search text. Called only when
// the search text changes, never on a scope switch.
- (void)applySearchFilter {
    NSString *text = [self activeSearchBar].text ?: @"";
    if (self.filterText && [text isEqualToString:self.filterText]) return;
    self.filterText = [text copy];
    if (text.length == 0) {
        self.filteredGames = self.gameDisplay ?: @[];
        self.filteredOthers = self.otherDisplay ?: @[];
        return;
    }
    NSMutableArray *fg = [NSMutableArray array];
    NSMutableArray *fo = [NSMutableArray array];
    for (NSDictionary *row in self.gameDisplay) {
        if (gmRowMatchesText(row, text)) [fg addObject:row];
    }
    for (NSDictionary *row in self.otherDisplay) {
        if (gmRowMatchesText(row, text)) [fo addObject:row];
    }
    self.filteredGames = [fg copy];
    self.filteredOthers = [fo copy];
}

- (NSArray *)rowsForTable:(UITableView *)tableView section:(NSInteger)section {
    NSArray *secs = [self sectionsForTable:tableView];
    return (section >= 0 && section < (NSInteger)secs.count) ? secs[section] : @[];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    NSArray *secs = [self sectionsForTable:tableView];
    return secs ? (NSInteger)secs.count : 1;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if ([self rowsForTable:tableView section:section].count == 0) return nil;
    if (tableView == self.gameTable) return @"游戏（默认生效）";
    return section == 0 ? @"游戏（默认生效）" : @"其他应用（默认关闭，打开才生效）";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section != 0) return nil;
    if (![gmMode() isEqualToString:@"whitelist"]) return nil;
    return @"当前为「仅白名单」模式：只有打开开关的应用才会生效。";
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return [self rowsForTable:tableView section:section].count;
}

// Runs off the main thread: private UIImage selector first, bundle files as a
// fallback. Any nil result is cached as NSNull by the caller.
static UIImage *gmLoadIconForBundle(NSString *bundleID, CGFloat scale) {
    UIImage *img = nil;
    @try { img = [UIImage _applicationIconImageForBundleIdentifier:bundleID format:10 scale:scale]; } @catch (__unused NSException *e) {}
    if (!img) { @try { img = [UIImage _applicationIconImageForBundleIdentifier:bundleID format:2 scale:scale]; } @catch (__unused NSException *e) {} }
    if (!img) { @try { img = [UIImage _applicationIconImageForBundleIdentifier:bundleID format:1 scale:scale]; } @catch (__unused NSException *e) {} }
    if (!img) { @try { img = [UIImage _applicationIconImageForBundleIdentifier:bundleID format:0 scale:scale]; } @catch (__unused NSException *e) {} }
    if (!img) img = gmBundleIconFromDisk(bundleID);
    return img;
}

- (void)applyIcon:(UIImage *)img toVisibleCellsForBundle:(NSString *)bundleID {
    NSArray *tables = @[ self.gameTable, self.allTable ];
    for (UITableView *tv in tables) {
        for (UITableViewCell *c in tv.visibleCells) {
            if (![c isKindOfClass:[GameUnmuteAppCell class]]) continue;
            GameUnmuteAppCell *appCell = (GameUnmuteAppCell *)c;
            if ([appCell.bundleID isEqualToString:bundleID]) {
                appCell.appIconView.image = img;
            }
        }
    }
}

- (void)requestIconForBundle:(NSString *)bundleID {
    if (bundleID.length == 0) return;
    if (self.iconCache[bundleID] || [self.iconsInFlight containsObject:bundleID]) return;
    [self.iconsInFlight addObject:bundleID];
    CGFloat scale = [UIScreen mainScreen].scale;
    dispatch_async(self.iconQueue, ^{
        UIImage *img = gmLoadIconForBundle(bundleID, scale);
        dispatch_async(dispatch_get_main_queue(), ^{
            [self.iconsInFlight removeObject:bundleID];
            self.iconCache[bundleID] = img ?: (id)[NSNull null];
            if (img) [self applyIcon:img toVisibleCellsForBundle:bundleID];
        });
    });
}

- (UIImage *)iconForBundle:(NSString *)bundleID {
    if (bundleID.length == 0) return nil;
    id cached = self.iconCache[bundleID];
    if (cached == [NSNull null]) return nil;
    if (cached) return (UIImage *)cached;
    // Never block the cell/transition on a synchronous LaunchServices lookup.
    [self requestIconForBundle:bundleID];
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    GameUnmuteAppCell *cell = [tableView dequeueReusableCellWithIdentifier:@"app"];
    if (!cell) cell = [[GameUnmuteAppCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"app"];

    NSDictionary *row = [self rowsForTable:tableView section:indexPath.section][indexPath.row];
    NSString *bid = row[@"bundle"];
    NSString *name = row[@"name"];
    BOOL isGame = [row[@"game"] boolValue];

    cell.bundleID = bid;
    cell.isGame = isGame;
    cell.nameLabel.text = name;
    cell.bundleLabel.text = bid;
    cell.appIconView.image = [self iconForBundle:bid];

    // Read the two preference values once per pass and keep them cached; a
    // CFPreferences read per cell was measurable while scrolling.
    if (!self.cachedMode) self.cachedMode = gmMode() ?: @"games";
    if (!self.cachedApps) self.cachedApps = gmApps() ?: @{};
    NSString *mode = self.cachedMode;
    NSDictionary *apps = self.cachedApps;
    BOOL value;
    if ([apps[bid] isKindOfClass:[NSNumber class]]) value = [apps[bid] boolValue];
    else if ([mode isEqualToString:@"whitelist"]) value = NO;
    else value = isGame;

    cell.toggle.tag = [row[@"index"] integerValue];
    objc_setAssociatedObject(cell.toggle, &kGMBundleKey, bid, OBJC_ASSOCIATION_COPY_NONATOMIC);
    cell.toggle.on = value;
    [cell.toggle removeTarget:self action:@selector(toggleChanged:) forControlEvents:UIControlEventValueChanged];
    [cell.toggle addTarget:self action:@selector(toggleChanged:) forControlEvents:UIControlEventValueChanged];
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:NO];
}

- (void)updateTogglesForBundle:(NSString *)bid on:(BOOL)on {
    for (UITableView *tv in @[ self.gameTable, self.allTable ]) {
        for (UITableViewCell *c in tv.visibleCells) {
            if (![c isKindOfClass:[GameUnmuteAppCell class]]) continue;
            GameUnmuteAppCell *appCell = (GameUnmuteAppCell *)c;
            if ([appCell.bundleID isEqualToString:bid] && appCell.toggle.on != on) {
                appCell.toggle.on = on;
            }
        }
    }
}

// Re-read switch states from the cached preference snapshot for already-built
// cells (the hidden scope table keeps its cells around between switches).
- (void)syncToggleStatesInTable:(UITableView *)tv {
    if (!self.cachedMode) self.cachedMode = gmMode() ?: @"games";
    if (!self.cachedApps) self.cachedApps = gmApps() ?: @{};
    NSString *mode = self.cachedMode;
    NSDictionary *apps = self.cachedApps;
    for (UITableViewCell *c in tv.visibleCells) {
        if (![c isKindOfClass:[GameUnmuteAppCell class]]) continue;
        GameUnmuteAppCell *cell = (GameUnmuteAppCell *)c;
        NSString *bid = cell.bundleID;
        if (bid.length == 0) continue;
        BOOL value;
        if ([apps[bid] isKindOfClass:[NSNumber class]]) value = [apps[bid] boolValue];
        else if ([mode isEqualToString:@"whitelist"]) value = NO;
        else value = cell.isGame;
        if (cell.toggle.on != value) cell.toggle.on = value;
    }
}

- (void)toggleChanged:(UISwitch *)sender {
    NSString *bid = objc_getAssociatedObject(sender, &kGMBundleKey);
    if (![bid isKindOfClass:[NSString class]] || bid.length == 0) {
        NSInteger index = sender.tag;
        if (index < 0 || index >= (NSInteger)self.allRows.count) return;
        bid = self.allRows[index][@"bundle"];
    }
    NSMutableDictionary *d = [gmApps() mutableCopy] ?: [NSMutableDictionary dictionary];
    d[bid] = sender.on ? @YES : @NO;
    gmSetPref(@"apps", d);
    self.cachedApps = [d copy];
    // The same app can be built in the other scope's table too; keep its switch
    // in step so switching scopes never shows a stale value.
    [self updateTogglesForBundle:bid on:sender.on];
}

- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)searchText {
    [self applySearchFilter];
    UITableView *active = [self activeTable];
    [active reloadData];
    if (active == self.gameTable) {
        self.gameTableDirty = NO;
        self.allTableDirty = YES;
    } else {
        self.allTableDirty = NO;
        self.gameTableDirty = YES;
    }
    // Rebuild the hidden table once the user stops typing rather than on every
    // keystroke, so typing itself stays light.
    self.filterGeneration += 1;
    NSUInteger gen = self.filterGeneration;
    __weak GameUnmuteAppListController *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        GameUnmuteAppListController *strongSelf = weakSelf;
        if (!strongSelf || strongSelf.filterGeneration != gen) return;
        UITableView *hidden = [strongSelf inactiveTable];
        BOOL dirty = (hidden == strongSelf.gameTable) ? strongSelf.gameTableDirty : strongSelf.allTableDirty;
        if (!dirty) return;
        [strongSelf syncToggleStatesInTable:hidden];
        [hidden reloadData];
        [hidden layoutIfNeeded];
        if (hidden == strongSelf.gameTable) strongSelf.gameTableDirty = NO;
        else strongSelf.allTableDirty = NO;
    });
}

- (void)scopeChanged:(UISegmentedControl *)sender {
    NSInteger newScope = sender.selectedSegmentIndex;
    if (newScope < 0 || newScope > 1 || newScope == self.selectedScope) return;
    CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
    NSInteger oldScope = self.selectedScope;
    UITableView *oldTable = [self activeTable];
    self.selectedScope = newScope;
    UITableView *newTable = [self activeTable];

    // Dismiss the keyboard only when it is actually up, one run-loop turn later
    // so the tap handling itself stays short and the slide starts immediately.
    if (self.searchBar.searchTextField.isFirstResponder) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self.searchBar endEditing:YES];
        });
    }

    BOOL dirty = (newTable == self.gameTable) ? self.gameTableDirty : self.allTableDirty;
    if (dirty) {
        // Only happens if the user switches before the idle prebuild ran.
        [newTable reloadData];
        [newTable layoutIfNeeded];
        if (newTable == self.gameTable) self.gameTableDirty = NO;
        else self.allTableDirty = NO;
    }
    // Refresh switch states from the cached snapshot without rebuilding cells.
    [self syncToggleStatesInTable:newTable];
    [self transitionFromTable:oldTable toTable:newTable direction:(newScope > oldScope ? 1 : -1)];
    static os_log_t log;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ log = os_log_create("com.ckbso19.gameunmute", "prefs"); });
    os_log(log, "perf scopeChanged scope=%ld dirty=%d pre=%.2fms",
           (long)newScope, dirty ? 1 : 0, (CFAbsoluteTimeGetCurrent() - t0) * 1000.0);
}

// Dissolve the ready table in place over the old one. The new table is opaque
// and on top with no movement, so fading it in cannot wash out to the
// background; the old table stays opaque underneath until the fade ends (no
// cross-dissolve flash), and the shared header never moves.
- (void)transitionFromTable:(UITableView *)oldTable toTable:(UITableView *)newTable direction:(__unused NSInteger)dir {
    self.transitionGeneration += 1;
    NSUInteger gen = self.transitionGeneration;
    // Finish any in-flight transition immediately so both tables start clean.
    [oldTable.layer removeAllAnimations];
    [newTable.layer removeAllAnimations];
    oldTable.alpha = 1.0;
    newTable.alpha = 0.0;

    newTable.userInteractionEnabled = YES;
    oldTable.userInteractionEnabled = NO;
    [self.view insertSubview:newTable aboveSubview:oldTable];
    [self.view bringSubviewToFront:self.headerView];

    if (UIAccessibilityIsReduceMotionEnabled()) {
        newTable.alpha = 1.0;
        oldTable.alpha = 0.0;
        return;
    }
    __weak GameUnmuteAppListController *weakSelf = self;
    [UIView animateWithDuration:0.22 delay:0.0
                        options:UIViewAnimationOptionCurveEaseInOut | UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        newTable.alpha = 1.0;
    } completion:^(__unused BOOL finished) {
        GameUnmuteAppListController *strongSelf = weakSelf;
        if (!strongSelf || strongSelf.transitionGeneration != gen) return;
        UITableView *active = [strongSelf activeTable];
        strongSelf.gameTable.alpha = (strongSelf.gameTable == active) ? 1.0 : 0.0;
        strongSelf.allTable.alpha = (strongSelf.allTable == active) ? 1.0 : 0.0;
        if (oldTable != active) {
            oldTable.alpha = 0.0;
            oldTable.userInteractionEnabled = NO;
        }
        newTable.userInteractionEnabled = YES;
    }];
}

- (BOOL)scrollViewShouldScrollToTop:(UIScrollView *)scrollView {
    if (self.searchBar.searchTextField.isFirstResponder) [self.searchBar endEditing:YES];
    return YES;
}

@end
