#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <os/log.h>
#import <dlfcn.h>
#import <string.h>
#ifndef GM_STANDALONE
#import "ApelinBootstrap.h"
#endif

// Declared locally: this device ships ellekit's libsubstrate compatibility layer
// (libsubstrate.dylib -> libellekit.dylib) which exports MSHookMessageEx and
// MSHookFunction, but no substrate.h header is installed.
#ifndef GM_STANDALONE
extern void MSHookMessageEx(Class cls, SEL name, IMP imp, IMP *result);
extern void MSHookFunction(void *symbol, void *hook, void **old);
#endif

// GM_STANDALONE is injected by TrollFools into a game without any substrate
// guarantee (especially on non-jailbroken TrollStore devices). Hook Objective-C
// methods with the runtime itself and skip the legacy AudioSession C hooks, so
// the dylib has no undefined substrate symbols and loads in any process.
#ifdef GM_STANDALONE
static void gmHookMessage(Class cls, SEL name, IMP imp, IMP *result) {
    Method m = class_getInstanceMethod(cls, name);
    if (!m) {
        if (result) *result = NULL;
        return;
    }
    IMP old = method_getImplementation(m);
    if (result) *result = old;
    method_setImplementation(m, imp);
}
#else
#define gmHookMessage MSHookMessageEx
#endif

#define GM_DOMAIN @"com.ckbso19.gameunmute"

static void (*origSetCategoryError)(id, SEL, NSString *, NSError **);
static void (*origSetCategoryOptionsError)(id, SEL, NSString *, AVAudioSessionCategoryOptions, NSError **);
static void (*origSetCategoryModeOptionsError)(id, SEL, NSString *, NSString *, AVAudioSessionCategoryOptions, NSError **);
static void (*origSetCategoryModePolicyOptionsError)(id, SEL, NSString *, NSString *, AVAudioSessionRouteSharingPolicy, AVAudioSessionCategoryOptions, NSError **);
static BOOL (*origSetActiveError)(id, SEL, BOOL, NSError **);
static BOOL (*origSetActiveOptionsError)(id, SEL, BOOL, AVAudioSessionSetActiveOptions, NSError **);
static void (*origSetAllowsPictureInPicturePlayback)(id, SEL, BOOL);
static void (*origSetCanStartPictureInPictureAutomaticallyFromInline)(id, SEL, BOOL);
static void (*origSetPiPShouldStartWhenEnteringBackground)(id, SEL, BOOL);

#ifndef GM_STANDALONE
// Legacy AudioSession C API (AudioToolbox), used by old SDL / FMOD / OpenAL /
// Unity engines. Declared locally so we don't need the deprecated header.
typedef int32_t gmOSStatus;
typedef uint32_t gmAudioSessionPropertyID;

enum {
    kGMPropAudioCategory = 0x63617465,        // 'cate'
    kGMPropOverrideMixWithOthers = 0x6D697877, // 'mixw'
    kGMCatAmbientSound = 0x616D6269,          // 'ambi'
    kGMCatSoloAmbientSound = 0x736F6C61,       // 'sola'
    kGMCatMediaPlayback = 0x6D656470,          // 'medp'
};

static gmOSStatus (*origAudioSessionSetProperty)(gmAudioSessionPropertyID, uint32_t, const void *);
static gmOSStatus (*origAudioSessionSetActive)(uint8_t);
static gmOSStatus (*origAudioSessionSetActiveWithFlags)(uint8_t, uint32_t);
static gmOSStatus (*fnAudioSessionGetProperty)(gmAudioSessionPropertyID, uint32_t *, void *);
#endif

static os_log_t gmLog(void) {
    static os_log_t log;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ log = os_log_create("com.ckbso19.gameunmute", "load"); });
    return log;
}

#ifndef GM_STANDALONE
static NSString *gmProcessBundleID(void) {
    static NSString *bundleID;
    static BOOL looked = NO;
    if (!looked) {
        looked = YES;
        bundleID = [[NSBundle mainBundle] bundleIdentifier];
    }
    return bundleID;
}

// On roothide, Settings stores tweak preferences in the bootstrap's own
// /var/mobile/Library/Preferences, while a sandboxed Game's CFPreferences reads
// the system mobile preferences, where this domain does not exist. CFPreferences
// alone therefore returns nil inside the game and every key falls back to its
// default (enabled = YES), even after the switch was turned off. Try
// cfprefsd first (fresh values in Settings / unsandboxed hosts), then read the
// plist directly under the bootstrap root (and the plain system path for
// rootless / setups that keep it there).
static CFPropertyListRef gmCopyPrefFromFiles(void) {
    NSString *rel = [NSString stringWithFormat:@"/var/mobile/Library/Preferences/%@.plist", GM_DOMAIN];
    NSString *bootstrap = ApelinBootstrapPath(rel);
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    if (bootstrap) [paths addObject:bootstrap];
    [paths addObject:rel];
    for (NSString *path in paths) {
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (!data) continue;
        id plist = [NSPropertyListSerialization propertyListWithData:data
                                                            options:NSPropertyListImmutable
                                                              format:NULL
                                                               error:NULL];
        if ([plist isKindOfClass:[NSDictionary class]]) {
            return (CFPropertyListRef)CFBridgingRetain(plist);
        }
    }
    return NULL;
}

static CFPropertyListRef gmCopyPrefValue(CFStringRef key) {
    CFPropertyListRef v = CFPreferencesCopyAppValue(key, CFSTR("com.ckbso19.gameunmute"));
    if (v) return v;
    CFPropertyListRef dict = gmCopyPrefFromFiles();
    if (!dict) return NULL;
    CFPropertyListRef value = NULL;
    if (CFGetTypeID(dict) == CFDictionaryGetTypeID()) {
        CFTypeRef raw = CFDictionaryGetValue((CFDictionaryRef)dict, key);
        if (raw) value = CFRetain(raw);
    }
    CFRelease(dict);
    return value;
}

static BOOL gmBoolValue(CFTypeRef v, BOOL fallback) {
    if (!v) return fallback;
    CFTypeID t = CFGetTypeID(v);
    if (t == CFBooleanGetTypeID()) {
        return CFBooleanGetValue((CFBooleanRef)v) ? YES : NO;
    }
    if (t == CFNumberGetTypeID()) {
        int n = 0;
        CFNumberGetValue((CFNumberRef)v, kCFNumberIntType, &n);
        return n != 0;
    }
    if (t == CFStringGetTypeID()) {
        return CFStringCompare((CFStringRef)v, CFSTR("true"), kCFCompareCaseInsensitive) == kCFCompareEqualTo
            || CFStringCompare((CFStringRef)v, CFSTR("1"), kCFCompareCaseInsensitive) == kCFCompareEqualTo;
    }
    return fallback;
}

// `mode` selects how the per-app table is interpreted:
//   "games"     (default) : games listed in the `games` array are unmuted,
//                           everything else is left alone.
//   "whitelist"           : only apps explicitly set to YES in `apps` are
//                           unmuted; anything else is left alone.
//   "all"                 : every app is unmuted.
static NSString *gmMode(void) {
    // Not cached: cfprefsd serves this from memory, and the user may flip modes
    // in Settings while the game is still running.
    CFPropertyListRef v = gmCopyPrefValue(CFSTR("mode"));
    NSString *mode = nil;
    if (v && CFGetTypeID(v) == CFStringGetTypeID()) {
        mode = [NSString stringWithString:(__bridge NSString *)v];
    }
    if (v) CFRelease(v);
    return mode ?: @"games";
}

// Explicit per-app switch from the app list. Returns @YES/@NO when the key is
// present, or nil when the user has never touched that row.
static NSNumber *gmAppOverride(NSString *bundleID) {
    if (!bundleID) return nil;
    CFPropertyListRef dict = gmCopyPrefValue(CFSTR("apps"));
    if (!dict) return nil;
    NSNumber *result = nil;
    if (CFGetTypeID(dict) == CFDictionaryGetTypeID()) {
        CFTypeRef v = CFDictionaryGetValue((CFDictionaryRef)dict, (__bridge CFStringRef)bundleID);
        if (v && CFGetTypeID(v) == CFBooleanGetTypeID()) {
            result = @(CFBooleanGetValue((CFBooleanRef)v));
        }
    }
    CFRelease(dict);
    return result;
}

static BOOL gmBundleIsDetectedGame(NSString *bundleID) {
    if (!bundleID) return NO;
    CFPropertyListRef arr = gmCopyPrefValue(CFSTR("games"));
    if (!arr) return NO;
    BOOL found = NO;
    if (CFGetTypeID(arr) == CFArrayGetTypeID()) {
        CFIndex n = CFArrayGetCount((CFArrayRef)arr);
        for (CFIndex i = 0; i < n; i++) {
            CFTypeRef v = CFArrayGetValueAtIndex((CFArrayRef)arr, i);
            if (v && CFGetTypeID(v) == CFStringGetTypeID() &&
                CFStringCompare((CFStringRef)v, (__bridge CFStringRef)bundleID, 0) == kCFCompareEqualTo) {
                found = YES;
                break;
            }
        }
    }
    CFRelease(arr);
    return found;
}

static BOOL gmEnabled(void) {
    CFPropertyListRef v = gmCopyPrefValue(CFSTR("enabled"));
    BOOL enabled = gmBoolValue(v, YES); // default on, matching Root.plist's default
    if (v) CFRelease(v);
    return enabled;
}

static BOOL gmShouldUnmute(void) {
    if (!gmEnabled()) return NO;
    NSString *bid = gmProcessBundleID();
    if (!bid) return NO;

    // An explicit row toggle always wins, in any mode.
    NSNumber *override = gmAppOverride(bid);
    if (override) return [override boolValue];

    NSString *mode = gmMode();
    if ([mode isEqualToString:@"all"]) return YES;
    if ([mode isEqualToString:@"whitelist"]) return NO; // unlisted = off

    // "games": trust the detected list. The key's *presence* is the signal that
    // Settings has scanned at least once — an empty array means "scanned, found
    // no games" (common for sideloaded IPAs) and must stay closed, otherwise
    // "只对游戏生效" would silently become "对所有应用生效". Only a missing key
    // (Settings never opened) falls back to YES so the switch still does
    // something on first install.
    CFPropertyListRef arr = gmCopyPrefValue(CFSTR("games"));
    if (!arr) return YES;
    CFRelease(arr);
    return gmBundleIsDetectedGame(bid);
}
#else
// Standalone injection build: no Settings pane, no preference domain to
// consult; every process the dylib is injected into is unmuted.
static BOOL gmEnabled(void) { return YES; }
static BOOL gmShouldUnmute(void) { return YES; }
#endif

// Set while the app is in the background. The Playback upgrade is only meant
// for the time the game is on screen: with `UIBackgroundModes` = audio (most
// games declare it), an active Playback session lets the app keep running in
// the background, and iOS's automatic picture-in-picture kicks in as soon as
// the category is Playback (NRC does exactly this). Downgrade back to the
// passive category the game asked for when it leaves the screen, so it
// suspends and no PiP window appears.
static BOOL gmInBackground = NO;
static BOOL gmDidUpgrade = NO;
static NSString *gmOriginalCategory = nil;
// YES while the current Playback session exists only because GameUnmute
// upgraded a passive Ambient/SoloAmbient session. In that case background
// audio and the automatic PiP that comes with it are our side effect, so
// AVKit's PiP hooks suppress them. If the app itself selects a non-passive
// category, this clears and its own PiP / background-audio behaviour is kept.
static BOOL gmSuppressPiP = NO;
static BOOL gmLoggedPiPSuppress = NO;

static BOOL gmShouldSuppressPiP(void) {
    return gmSuppressPiP && gmEnabled() && gmShouldUnmute();
}

static void gmRecordUpgrade(NSString *category) {
    if (!gmDidUpgrade) {
        gmDidUpgrade = YES;
        gmOriginalCategory = [category copy];
    }
}

static BOOL gmActiveUnmute(void) {
    return !gmInBackground && gmShouldUnmute();
}

static BOOL gmCategoryIsPassive(NSString *category) {
    return [category isEqualToString:AVAudioSessionCategoryAmbient] ||
           [category isEqualToString:AVAudioSessionCategorySoloAmbient];
}

static NSString *unmutedCategory(NSString *category) {
    if (!gmActiveUnmute()) return category;
    if (gmCategoryIsPassive(category)) {
        gmSuppressPiP = YES;
        gmRecordUpgrade(category);
        return AVAudioSessionCategoryPlayback;
    }
    // The app explicitly chose a non-passive category (Playback,
    // PlayAndRecord, ...). Stop treating the session as ours so we neither
    // undo it on background nor block its own PiP behaviour.
    if (gmSuppressPiP) {
        os_log(gmLog(), "app-category cat=%{public}@ -> allow-background", category);
    }
    gmSuppressPiP = NO;
    gmDidUpgrade = NO;
    gmOriginalCategory = nil;
    return category;
}

// Playback alone would interrupt background music; MixWithOthers keeps other
// audio alive while the game stays audible over the silent switch.
static AVAudioSessionCategoryOptions gmMergedOptions(NSString *category, AVAudioSessionCategoryOptions options) {
    if (gmCategoryIsPassive(category)) {
        if (gmActiveUnmute()) return options | AVAudioSessionCategoryOptionMixWithOthers;
    }
    return options;
}

static void hookedSetCategoryError(id self, SEL _cmd, NSString *category, NSError **outError) {
    origSetCategoryError(self, _cmd, unmutedCategory(category), outError);
}

static void hookedSetCategoryOptionsError(id self, SEL _cmd, NSString *category, AVAudioSessionCategoryOptions options, NSError **outError) {
    origSetCategoryOptionsError(self, _cmd, unmutedCategory(category), gmMergedOptions(category, options), outError);
}

static void hookedSetCategoryModeOptionsError(id self, SEL _cmd, NSString *category, NSString *mode, AVAudioSessionCategoryOptions options, NSError **outError) {
    origSetCategoryModeOptionsError(self, _cmd, unmutedCategory(category), mode, gmMergedOptions(category, options), outError);
}

static void hookedSetCategoryModePolicyOptionsError(id self, SEL _cmd, NSString *category, NSString *mode, AVAudioSessionRouteSharingPolicy policy, AVAudioSessionCategoryOptions options, NSError **outError) {
    origSetCategoryModePolicyOptionsError(self, _cmd, unmutedCategory(category), mode, policy, gmMergedOptions(category, options), outError);
}

// Games that never call any setCategory: at launch they sit at the system
// default SoloAmbient. When they (or AVAudioPlayer / AVAudioEngine on their
// behalf) call setActive:YES, upgrade the session to Playback first. Only
// touches Ambient/SoloAmbient, so PlayAndRecord / Record / already-Playback
// sessions are left alone.
static void gmPrepareSessionBeforeActivation(id session) {
    if (!gmActiveUnmute()) return;
    if (![session respondsToSelector:@selector(category)]) return;
    AVAudioSession *s = (AVAudioSession *)session;
    NSString *category = nil;
    AVAudioSessionCategoryOptions opts = 0;
    @try {
        category = s.category;
        opts = s.categoryOptions;
    } @catch (__unused NSException *e) { return; }
    if (![category isKindOfClass:[NSString class]] || !gmCategoryIsPassive(category)) return;
    opts |= AVAudioSessionCategoryOptionMixWithOthers;
    if (origSetCategoryOptionsError) {
        gmSuppressPiP = YES;
        gmRecordUpgrade(category);
        NSError *err = nil;
        origSetCategoryOptionsError(session, @selector(setCategory:withOptions:error:),
                                    AVAudioSessionCategoryPlayback, opts, &err);
        os_log(gmLog(), "force-before-activate cat=%{public}@ err=%{public}@", category, err);
    }
}

static BOOL hookedSetActiveError(id self, SEL _cmd, BOOL active, NSError **outError) {
    if (active) gmPrepareSessionBeforeActivation(self);
    return origSetActiveError(self, _cmd, active, outError);
}

static BOOL hookedSetActiveOptionsError(id self, SEL _cmd, BOOL active, AVAudioSessionSetActiveOptions options, NSError **outError) {
    if (active) gmPrepareSessionBeforeActivation(self);
    return origSetActiveOptionsError(self, _cmd, active, options, outError);
}

// Called on app launch / foreground: if this process should be unmuted and is
// still sitting on the default Ambient/SoloAmbient, switch it to Playback now,
// so even a game that never calls setCategory gets sound with the mute switch
// on (its later setActive / AVAudioPlayer playback then runs as Playback).
static void gmForcePlaybackIfPassive(void) {
    if (!gmActiveUnmute()) return;
    Class cls = NSClassFromString(@"AVAudioSession");
    if (!cls) return;
    AVAudioSession *session = nil;
    NSString *category = nil;
    AVAudioSessionCategoryOptions opts = 0;
    @try {
        session = (AVAudioSession *)[cls performSelector:@selector(sharedInstance)];
        category = session.category;
        opts = session.categoryOptions;
    } @catch (__unused NSException *e) { return; }
    if (!session) return;
    if (![category isKindOfClass:[NSString class]] || !gmCategoryIsPassive(category)) return;
    opts |= AVAudioSessionCategoryOptionMixWithOthers;
    if (origSetCategoryOptionsError) {
        gmSuppressPiP = YES;
        gmRecordUpgrade(category);
        NSError *err = nil;
        origSetCategoryOptionsError(session, @selector(setCategory:withOptions:error:),
                                    AVAudioSessionCategoryPlayback, opts, &err);
        os_log(gmLog(), "force-on-foreground cat=%{public}@ err=%{public}@", category, err);
    }
}

// Called when the app enters the background. Undo our upgrade so the audio
// session goes back to the passive category the game originally uses: the
// system then suspends the app instead of keeping it alive (and auto-PiP does
// not start).
static void gmRestoreOnBackground(void) {
    gmInBackground = YES;
    if (!gmDidUpgrade) return;
    gmDidUpgrade = NO;
    NSString *original = gmOriginalCategory ?: AVAudioSessionCategoryAmbient;
    gmOriginalCategory = nil;
    Class cls = NSClassFromString(@"AVAudioSession");
    if (!cls) return;
    AVAudioSession *session = nil;
    @try {
        session = (AVAudioSession *)[cls performSelector:@selector(sharedInstance)];
    } @catch (__unused NSException *e) { return; }
    if (!session) return;
    if (origSetCategoryOptionsError) {
        NSError *err = nil;
        origSetCategoryOptionsError(session, @selector(setCategory:withOptions:error:),
                                    original, 0, &err);
        os_log(gmLog(), "restore-on-background cat=%{public}@ err=%{public}@", original, err);
    }
    if (origSetActiveOptionsError) {
        NSError *err = nil;
        origSetActiveOptionsError(session, @selector(setActive:withOptions:error:),
                                  NO, AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation, &err);
        os_log(gmLog(), "deactivate-on-background err=%{public}@", err);
    }
}

#ifndef GM_STANDALONE
// ---- legacy AudioSession C API hooks ----

static void gmLegacyClearOwnership(void) {
    if (gmSuppressPiP) {
        os_log(gmLog(), "app-legacy-category -> allow-background");
    }
    gmSuppressPiP = NO;
    gmDidUpgrade = NO;
    gmOriginalCategory = nil;
}

static void gmLegacyApplyPlayback(gmOSStatus *outStatus, NSString *original, BOOL record) {
    if (record) {
        gmSuppressPiP = YES;
        gmRecordUpgrade(original);
    } else {
        gmSuppressPiP = YES;
    }
    uint32_t playback = kGMCatMediaPlayback;
    gmOSStatus st = origAudioSessionSetProperty(kGMPropAudioCategory, sizeof(playback), &playback);
    uint32_t one = 1;
    origAudioSessionSetProperty(kGMPropOverrideMixWithOthers, sizeof(one), &one);
    if (outStatus) *outStatus = st;
}

static gmOSStatus hookedAudioSessionSetProperty(gmAudioSessionPropertyID prop, uint32_t size, const void *data) {
    if (gmActiveUnmute() && data) {
        if (prop == kGMPropAudioCategory && size == sizeof(uint32_t)) {
            uint32_t cat = 0;
            memcpy(&cat, data, sizeof(cat));
            if (cat == kGMCatAmbientSound || cat == kGMCatSoloAmbientSound) {
                NSString *orig = (cat == kGMCatAmbientSound) ? AVAudioSessionCategoryAmbient : AVAudioSessionCategorySoloAmbient;
                gmOSStatus st = 0;
                gmLegacyApplyPlayback(&st, orig, YES);
                return st;
            }
            // The app itself asked for a non-passive legacy category.
            gmLegacyClearOwnership();
        } else if (prop == kGMPropOverrideMixWithOthers && size == sizeof(uint32_t)) {
            uint32_t flag = 0;
            memcpy(&flag, data, sizeof(flag));
            if (flag == 0) {
                uint32_t one = 1;
                return origAudioSessionSetProperty(prop, sizeof(one), &one);
            }
        }
    }
    return origAudioSessionSetProperty(prop, size, data);
}

static void gmLegacyEnsureIfPassive(void) {
    if (!gmActiveUnmute() || !fnAudioSessionGetProperty || !origAudioSessionSetProperty) return;
    uint32_t size = sizeof(uint32_t);
    uint32_t cat = 0;
    if (fnAudioSessionGetProperty(kGMPropAudioCategory, &size, &cat) != 0) return;
    if (cat == kGMCatAmbientSound || cat == kGMCatSoloAmbientSound) {
        NSString *orig = (cat == kGMCatAmbientSound) ? AVAudioSessionCategoryAmbient : AVAudioSessionCategorySoloAmbient;
        gmLegacyApplyPlayback(NULL, orig, YES);
    }
}

static gmOSStatus hookedAudioSessionSetActive(uint8_t active) {
    if (active) gmLegacyEnsureIfPassive();
    return origAudioSessionSetActive(active);
}

static gmOSStatus hookedAudioSessionSetActiveWithFlags(uint8_t active, uint32_t flags) {
    if (active) gmLegacyEnsureIfPassive();
    return origAudioSessionSetActiveWithFlags(active, flags);
}

static void gmInstallLegacyHooks(void) {
    void *sym = dlsym(RTLD_DEFAULT, "AudioSessionSetProperty");
    if (sym) MSHookFunction(sym, (void *)hookedAudioSessionSetProperty, (void **)&origAudioSessionSetProperty);

    fnAudioSessionGetProperty = (gmOSStatus (*)(gmAudioSessionPropertyID, uint32_t *, void *))
        dlsym(RTLD_DEFAULT, "AudioSessionGetProperty");

    sym = dlsym(RTLD_DEFAULT, "AudioSessionSetActive");
    if (sym) MSHookFunction(sym, (void *)hookedAudioSessionSetActive, (void **)&origAudioSessionSetActive);

    sym = dlsym(RTLD_DEFAULT, "AudioSessionSetActiveWithFlags");
    if (sym) MSHookFunction(sym, (void *)hookedAudioSessionSetActiveWithFlags, (void **)&origAudioSessionSetActiveWithFlags);
}
#endif

// ---- Picture-in-Picture hooks ----
// NRC (and other engines) play an AVPlayerViewController video. With the
// session forced to Playback + the game's `audio` background mode, AVKit
// marks PiP as automatically startable on entering background, so iOS shows
// a PiP window as soon as the game is backgrounded. That only became possible
// because GameUnmute upgraded a passive session; when the session is ours,
// turn AVKit's PiP flags off so the game just suspends in the background.
static void hookedSetAllowsPictureInPicturePlayback(id self, SEL _cmd, BOOL allows) {
    if (gmShouldSuppressPiP()) {
        if (!gmLoggedPiPSuppress) {
            gmLoggedPiPSuppress = YES;
            os_log(gmLog(), "suppress-pip allows=%d", allows);
        }
        allows = NO;
    }
    if (origSetAllowsPictureInPicturePlayback) origSetAllowsPictureInPicturePlayback(self, _cmd, allows);
}

static void hookedSetCanStartPictureInPictureAutomaticallyFromInline(id self, SEL _cmd, BOOL canStart) {
    if (gmShouldSuppressPiP()) {
        canStart = NO;
    }
    if (origSetCanStartPictureInPictureAutomaticallyFromInline) {
        origSetCanStartPictureInPictureAutomaticallyFromInline(self, _cmd, canStart);
    }
}

static void hookedSetPiPShouldStartWhenEnteringBackground(id self, SEL _cmd, BOOL shouldStart) {
    if (gmShouldSuppressPiP()) {
        if (shouldStart) {
            os_log(gmLog(), "suppress-pip entering-background YES->NO");
        }
        shouldStart = NO;
    }
    if (origSetPiPShouldStartWhenEnteringBackground) {
        origSetPiPShouldStartWhenEnteringBackground(self, _cmd, shouldStart);
    }
}

static void gmInstallPiPHooks(void) {
    if (!gmShouldUnmute()) return;
    // AVKit (and PGPictureInPictureProxy inside it) is in the dyld shared
    // cache and may not be loaded yet at constructor time.
    dlopen("/System/Library/Frameworks/AVKit.framework/AVKit", RTLD_LAZY);

    Class controller = objc_getClass("AVPictureInPictureController");
    if (controller) {
        SEL s1 = @selector(setAllowsPictureInPicturePlayback:);
        if (class_getInstanceMethod(controller, s1)) {
            gmHookMessage(controller, s1, (IMP)hookedSetAllowsPictureInPicturePlayback,
                            (IMP *)&origSetAllowsPictureInPicturePlayback);
        }
        SEL s2 = @selector(setCanStartPictureInPictureAutomaticallyFromInline:);
        if (class_getInstanceMethod(controller, s2)) {
            gmHookMessage(controller, s2, (IMP)hookedSetCanStartPictureInPictureAutomaticallyFromInline,
                            (IMP *)&origSetCanStartPictureInPictureAutomaticallyFromInline);
        }
    }
    Class proxy = objc_getClass("PGPictureInPictureProxy");
    if (proxy) {
        SEL s3 = NSSelectorFromString(@"setPictureInPictureShouldStartWhenEnteringBackground:");
        if (class_getInstanceMethod(proxy, s3)) {
            gmHookMessage(proxy, s3, (IMP)hookedSetPiPShouldStartWhenEnteringBackground,
                            (IMP *)&origSetPiPShouldStartWhenEnteringBackground);
        }
    }
    os_log(gmLog(), "pip hooks controller=%d proxy=%d", controller != NULL, proxy != NULL);
}

#ifndef GM_STANDALONE
// ---- pending brightness restore ----
// Settings saves the current brightness into the preference domain right
// before a respring. If SpringBoard comes back and the saved value is still
// fresh, put it back: a backboardd restart otherwise resets the backlight to
// full brightness. The keys are cleared once handled, so a normal launch never
// touches brightness. Runs only in SpringBoard's own process.
static void gmRestorePendingBrightnessIfNeeded(void) {
    CFPropertyListRef untilV = gmCopyPrefValue(CFSTR("gmPendingBrightnessUntil"));
    CFPropertyListRef brightV = gmCopyPrefValue(CFSTR("gmPendingBrightness"));
    double until = 0, val = 0;
    if (untilV && CFGetTypeID(untilV) == CFNumberGetTypeID()) {
        CFNumberGetValue((CFNumberRef)untilV, kCFNumberDoubleType, &until);
    }
    if (brightV && CFGetTypeID(brightV) == CFNumberGetTypeID()) {
        CFNumberGetValue((CFNumberRef)brightV, kCFNumberDoubleType, &val);
    }
    if (untilV) CFRelease(untilV);
    if (brightV) CFRelease(brightV);
    CFPreferencesSetAppValue(CFSTR("gmPendingBrightness"), NULL, (__bridge CFStringRef)GM_DOMAIN);
    CFPreferencesSetAppValue(CFSTR("gmPendingBrightnessUntil"), NULL, (__bridge CFStringRef)GM_DOMAIN);
    CFPreferencesAppSynchronize((__bridge CFStringRef)GM_DOMAIN);
    if (val <= 0.001 || val > 1.0) return;
    if (until <= [[NSDate date] timeIntervalSince1970]) return;
    os_log(gmLog(), "restore-brightness val=%.3f", val);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        void *bks = dlopen("/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices", RTLD_NOW);
        int (*setBrightness)(float, int) = NULL;
        if (bks) {
            setBrightness = (int (*)(float, int))dlsym(RTLD_DEFAULT, "BKSDisplayBrightnessSet");
        }
        if (setBrightness) setBrightness((float)val, 0);
        UIScreen *screen = [UIScreen mainScreen];
        if (screen) screen.brightness = val;
        os_log(gmLog(), "restore-brightness applied %.3f setB=%d", val, setBrightness != NULL);
    });
}
#endif

__attribute__((constructor)) static void GameUnmuteInit(void) {
    os_log_t log = gmLog();
#ifdef GM_STANDALONE
    os_log(log, "ApelinLoaded %{public}@ standalone", @APELIN_BUILD_ID);
#else
    os_log(log, "ApelinLoaded %{public}@", @APELIN_BUILD_ID);
    if ([NSProcessInfo.processInfo.processName isEqualToString:@"SpringBoard"]) {
        gmRestorePendingBrightnessIfNeeded();
    }
    CFPropertyListRef diskPrefs = gmCopyPrefFromFiles();
    BOOL prefsFile = diskPrefs != NULL;
    if (diskPrefs) CFRelease(diskPrefs);
    os_log(log, "enabled=%d active=%d prefsFile=%d bundle=%{public}@",
           gmEnabled(), gmShouldUnmute(), prefsFile, gmProcessBundleID());
#endif

    Class cls = objc_getClass("AVAudioSession");
    if (cls) {
        gmHookMessage(cls, @selector(setCategory:error:),
                        (IMP)hookedSetCategoryError, (IMP *)&origSetCategoryError);
        gmHookMessage(cls, @selector(setCategory:withOptions:error:),
                        (IMP)hookedSetCategoryOptionsError, (IMP *)&origSetCategoryOptionsError);
        gmHookMessage(cls, @selector(setCategory:mode:options:error:),
                        (IMP)hookedSetCategoryModeOptionsError, (IMP *)&origSetCategoryModeOptionsError);
        gmHookMessage(cls, @selector(setCategory:mode:routeSharingPolicy:options:error:),
                        (IMP)hookedSetCategoryModePolicyOptionsError, (IMP *)&origSetCategoryModePolicyOptionsError);
        gmHookMessage(cls, @selector(setActive:error:),
                        (IMP)hookedSetActiveError, (IMP *)&origSetActiveError);
        gmHookMessage(cls, @selector(setActive:withOptions:error:),
                        (IMP)hookedSetActiveOptionsError, (IMP *)&origSetActiveOptionsError);
    }

#ifndef GM_STANDALONE
    gmInstallLegacyHooks();
    os_log(log, "legacy hook=%d getprop=%d", origAudioSessionSetProperty != NULL, fnAudioSessionGetProperty != NULL);
#endif
    gmInstallPiPHooks();

    // Apps and games launch with the system default SoloAmbient until/unless
    // they call setCategory:. Upgrade on launch and every return to foreground;
    // the main queue matches where AVAudioSession expects to be driven.
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserverForName:UIApplicationDidFinishLaunchingNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(__unused NSNotification *note) {
        gmForcePlaybackIfPassive();
    }];
    [nc addObserverForName:UIApplicationDidBecomeActiveNotification
                    object:nil
                     queue:nil
                usingBlock:^(__unused NSNotification *note) {
        gmInBackground = NO;
        gmForcePlaybackIfPassive();
    }];
    [nc addObserverForName:UIApplicationDidEnterBackgroundNotification
                    object:nil
                     queue:nil
                usingBlock:^(__unused NSNotification *note) {
        gmRestoreOnBackground();
    }];
}
