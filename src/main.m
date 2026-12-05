// RectZones — hold the trigger key while dragging a window and zones appear on
// screen; every zone you sweep over while the key is held joins the selection and
// the window fills their union on drop. Release the key before dropping to cancel.
// Templates are managed in the Settings window.
#import <Cocoa/Cocoa.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#import <ServiceManagement/ServiceManagement.h>
#import <dlfcn.h>

// Zone geometry, placement math, config encoding, and the log timestamp format.
// Kept free of AppKit and the filesystem so the test target can link it on its
// own — see src/rzcore.h.
#import "rzcore.h"

// Diagnostic log: /tmp/rectzones.log — see what actually happened when debugging.
// The timestamp format lives in rzcore.m so the test suite can pin it.
static void RZTrimLogFile(const char *path, size_t maxBytes, size_t keepBytes) {
    NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:@(path)];
    if (!fh) return;
    unsigned long long sz = [fh seekToEndOfFile];
    if (sz <= maxBytes) {
        [fh closeFile];
        return;
    }
    [fh seekToFileOffset:(sz - keepBytes)];
    NSData *tail = [fh readDataToEndOfFile];
    [fh closeFile];
    [tail writeToFile:@(path) atomically:YES];
}

static NSString *RZLogFilePath(void) {
    static NSString *path;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs"];
        [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        path = [dir stringByAppendingPathComponent:@"RectZones.log"];
    });
    return path;
}

static void RZLog(NSString *fmt, ...) {
    static NSLock *logLock;
    static FILE *logFile = NULL;
    static NSInteger logCount = 0;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        logLock = [NSLock new];
        RZTrimLogFile(RZLogFilePath().UTF8String, 512 * 1024, 128 * 1024);
    });
    va_list ap;
    va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    [logLock lock];
    if (++logCount >= 500) {
        logCount = 0;
        if (logFile) { fclose(logFile); logFile = NULL; }
        RZTrimLogFile(RZLogFilePath().UTF8String, 1024 * 1024, 192 * 1024);
    }
    if (!logFile) logFile = fopen(RZLogFilePath().UTF8String, "a");
    if (logFile) {
        fprintf(logFile, "%s %s\n", RZLogTimestamp(NSDate.date).UTF8String, s.UTF8String);
        fflush(logFile);
    }
    [logLock unlock];
}

#pragma mark - Model

// RZZone, RZTemplate, RZCopyZones and RZMakeTemplate now live in rzcore.

// The modifier values rzcore hardcodes must keep matching AppKit's. rzcore
// cannot import AppKit without dragging the UI into the test target, so the
// agreement is checked here, where both definitions are visible.
_Static_assert(RZModControl == NSEventModifierFlagControl, "RZModControl drifted from AppKit");
_Static_assert(RZModOption  == NSEventModifierFlagOption,  "RZModOption drifted from AppKit");

// Display identifier: stable across unplugging, port changes, and reboots.
// Uses CoreGraphics's persistent UUID derived from EDID/hardware identity;
// falls back to EDID vendor/model/serial or display name.
// Cached per CGDirectDisplayID and invalidated on display reconfiguration.
static NSMutableDictionary<NSNumber *, NSString *> *RZDisplayIDCache(NSLock **outLock) {
    static NSMutableDictionary<NSNumber *, NSString *> *cache;
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [NSMutableDictionary dictionary];
        lock = [NSLock new];
    });
    if (outLock) *outLock = lock;
    return cache;
}

static NSLock *RZScreenCacheLock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
}

static NSArray<NSScreen *> *gRZCachedScreens = nil;
static NSArray<NSValue *> *gRZCachedFrames = nil;
static CGFloat gRZCachedPrimaryHeight = 0;

static void RZInvalidateDisplayIDCache(void) {
    NSLock *lock = nil;
    NSMutableDictionary *cache = RZDisplayIDCache(&lock);
    [lock lock];
    [cache removeAllObjects];
    [lock unlock];

    NSLock *sLock = RZScreenCacheLock();
    [sLock lock];
    gRZCachedScreens = nil;
    gRZCachedFrames = nil;
    gRZCachedPrimaryHeight = 0;
    [sLock unlock];
}

static void RZEnsureScreenCacheLocked(void) {
    if (gRZCachedScreens) return;
    NSArray<NSScreen *> *screens = NSScreen.screens;
    NSMutableArray<NSValue *> *frames = [NSMutableArray arrayWithCapacity:screens.count];
    for (NSScreen *s in screens) [frames addObject:[NSValue valueWithRect:s.frame]];
    gRZCachedScreens = [screens copy];
    gRZCachedFrames = [frames copy];
    gRZCachedPrimaryHeight = screens.count ? NSMaxY(screens.firstObject.frame) : 0;
}

static NSString *RZDisplayIDForScreen(NSScreen *screen) {
    if (!screen) return @"";
    NSNumber *num = screen.deviceDescription[@"NSScreenNumber"];
    if (!num) return @"";
    NSLock *lock = nil;
    NSMutableDictionary<NSNumber *, NSString *> *cache = RZDisplayIDCache(&lock);
    [lock lock];
    NSString *cached = cache[num];
    [lock unlock];
    if (cached) return cached;

    CGDirectDisplayID did = (CGDirectDisplayID)num.unsignedIntValue;
    NSString *resolved = nil;
    CFUUIDRef uuidRef = CGDisplayCreateUUIDFromDisplayID(did);
    if (uuidRef) {
        CFStringRef str = CFUUIDCreateString(kCFAllocatorDefault, uuidRef);
        CFRelease(uuidRef);
        if (str) {
            NSString *s = CFBridgingRelease(str);
            if (s.length) resolved = s;
        }
    }
    if (!resolved.length) {
        uint32_t v = CGDisplayVendorNumber(did);
        uint32_t m = CGDisplayModelNumber(did);
        uint32_t s = CGDisplaySerialNumber(did);
        if (v || m || s) {
            resolved = [NSString stringWithFormat:@"EDID-%04x-%04x-%08x", v, m, s];
        } else {
            resolved = screen.localizedName.length ? screen.localizedName : [NSString stringWithFormat:@"display-%u", did];
        }
    }
    [lock lock];
    cache[num] = resolved;
    [lock unlock];
    return resolved;
}

static NSString *RZDisplayNameForScreen(NSScreen *screen, NSUInteger index) {
    if (!screen) return [NSString stringWithFormat:@"Display %lu", (unsigned long)(index + 1)];
    NSString *name = screen.localizedName;
    if (name.length) return name;
    return [NSString stringWithFormat:@"Display %lu", (unsigned long)(index + 1)];
}

#pragma mark - Launch at login

@interface RZLaunchAtLogin : NSObject
+ (BOOL)isEnabled;
+ (BOOL)setEnabled:(BOOL)enabled error:(NSError **)outError;
@end

@implementation RZLaunchAtLogin

+ (BOOL)isEnabled {
    if (@available(macOS 13.0, *)) {
        SMAppService *service = [SMAppService mainAppService];
        return service.status == SMAppServiceStatusEnabled;
    }
    return NO;
}

+ (BOOL)setEnabled:(BOOL)enabled error:(NSError **)outError {
    if (@available(macOS 13.0, *)) {
        SMAppService *service = [SMAppService mainAppService];
        if (enabled) {
            if (service.status == SMAppServiceStatusEnabled) return YES;
            return [service registerAndReturnError:outError];
        } else {
            if (service.status != SMAppServiceStatusEnabled) return YES;
            return [service unregisterAndReturnError:outError];
        }
    }
    return NO;
}

@end

static BOOL gRZStoreInitialized = NO;
static void RZCloudSyncScheduleAutoPush(NSDictionary *cfg);
static BOOL RZCloudSyncIsApplyingRemote(void);

@interface RZStore : NSObject
@property (nonatomic, strong) NSMutableArray<RZTemplate *> *templates;
@property (nonatomic, copy) NSString *activeUUID;
// Optional second choice, used only on displays taller than they are wide.
// nil means "same template everywhere", which is what every config written
// before this existed says, and what the app did.
@property (nonatomic, copy) NSString *activePortraitUUID;
// Per-display template overrides: display identifier string -> template UUID string.
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *displayTemplates;
@property (nonatomic, strong) NSMutableDictionary *snapping;
@property (nonatomic, copy) NSString *trigger; // cmd | alt | ctrl | fn | custom | none
@property (nonatomic) NSInteger customKey;     // key held down while trigger=custom
@property (nonatomic) NSInteger gap;           // placement gap (px, all four sides)
// action id → {key: keyCode, mods: NSEventModifierFlags}
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDictionary *> *shortcuts;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDictionary *> *snappingCache;
@property (nonatomic, strong) NSLock *cacheLock;
+ (instancetype)shared;
- (RZTemplate *)active;
- (RZTemplate *)activeForScreen:(NSScreen *)screen;
- (NSDictionary *)snappingForScreen:(NSScreen *)screen;
- (void)invalidateCaches;
- (NSDictionary *)currentConfigDictionary;
- (void)applyConfigDictionary:(NSDictionary *)cfg save:(BOOL)save;
- (void)save;
- (void)upsert:(RZTemplate *)t;
- (void)removeUUID:(NSString *)uuid;
- (void)setTemplateUUID:(NSString *)templateUUID forDisplayID:(NSString *)displayID;
- (NSString *)customTemplateUUIDForDisplayID:(NSString *)displayID;
- (NSInteger)snapDelayMs;
- (void)setSnapDelayMs:(NSInteger)ms;
- (double)snapDelayForScreen:(NSScreen *)screen;
- (BOOL)restoreOnUnsnap;
- (void)setRestoreOnUnsnap:(BOOL)v;
- (NSString *)previewStyle;
- (void)setPreviewStyle:(NSString *)style;
- (NSString *)previewColor;
- (void)setPreviewColor:(NSString *)color;
@end

@implementation RZStore

+ (instancetype)shared {
    static RZStore *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [RZStore new];
        s.cacheLock = [NSLock new];
        s.snappingCache = [NSMutableDictionary dictionary];
        [s load];
    });
    return s;
}

- (void)invalidateCaches {
    [self.cacheLock lock];
    [self.snappingCache removeAllObjects];
    [self.cacheLock unlock];
}

- (BOOL)restoreOnUnsnap {
    NSNumber *n = self.snapping[@"restoreOnUnsnap"];
    return n ? [n boolValue] : YES;
}

- (void)setRestoreOnUnsnap:(BOOL)v {
    self.snapping[@"restoreOnUnsnap"] = @(v);
    [self save];
}

- (NSInteger)snapDelayMs {
    NSNumber *n = self.snapping[@"snapDelayMs"];
    if (!n) return 0;
    return [n integerValue];
}

- (void)setSnapDelayMs:(NSInteger)ms {
    self.snapping[@"snapDelayMs"] = @(MAX(0, ms));
    [self save];
}

- (double)snapDelayForScreen:(NSScreen *)screen {
    NSDictionary *sc = [self snappingForScreen:screen];
    NSNumber *n = sc[@"snapDelayMs"] ?: self.snapping[@"snapDelayMs"];
    if (!n) return 0.0;
    return MAX(0.0, [n doubleValue] / 1000.0);
}

- (NSString *)previewStyle {
    return RZSanitizePreviewStyle(self.snapping[@"previewStyle"]);
}

- (void)setPreviewStyle:(NSString *)style {
    self.snapping[@"previewStyle"] = RZSanitizePreviewStyle(style);
    [self save];
}

- (NSString *)previewColor {
    return RZSanitizePreviewColor(self.snapping[@"previewColor"]);
}

- (void)setPreviewColor:(NSString *)color {
    self.snapping[@"previewColor"] = RZSanitizePreviewColor(color);
    [self save];
}

- (NSString *)path {
    NSString *dir = [NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES)[0]
                     stringByAppendingPathComponent:@"RectZones"];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return [dir stringByAppendingPathComponent:@"config.json"];
}

- (NSDictionary *)currentConfigDictionary {
    return RZConfigDictionary(self.templates, self.activeUUID, self.activePortraitUUID,
                              self.displayTemplates, self.trigger, self.customKey,
                              self.gap, self.shortcuts, self.snapping);
}

- (void)applyConfigDictionary:(NSDictionary *)cfg save:(BOOL)save {
    NSDictionary *d = [cfg isKindOfClass:NSDictionary.class] ? cfg : nil;
    self.templates  = RZTemplatesFromConfig(d);
    self.activeUUID = RZResolveActiveUUID(RZActiveUUIDFromConfig(d, NO), self.templates);
    // Not resolved against the template list: an unset portrait choice must stay
    // unset rather than being pinned to templates[0], which would silently turn
    // "same everywhere" into a second binding nobody asked for.
    NSString *portrait = RZActiveUUIDFromConfig(d, YES);
    self.activePortraitUUID = [portrait isEqualToString:self.activeUUID] ? nil
                            : ([self findUUID:portrait] ? portrait : nil);
    self.displayTemplates = RZDisplaysFromConfig(d);
    self.snapping   = RZSnappingConfigFromConfig(d);
    self.trigger    = RZTriggerFromConfig(d);
    self.customKey  = RZCustomKeyFromConfig(d);
    self.gap        = RZGapFromConfig(d);
    self.shortcuts  = RZShortcutsFromConfig(d);
    [self invalidateCaches];
    if (save) [self save];
}

// Reading the file is this class's job; making sense of what came out of it is
// rzcore's, so that a mangled config can be tested without one on disk.
- (void)load {
    NSString *p = [self path];
    BOOL exists = [NSFileManager.defaultManager fileExistsAtPath:p];
    NSData *data = exists ? [NSData dataWithContentsOfFile:p] : nil;
    NSError *err = nil;
    id parsed = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:&err] : nil;
    NSDictionary *cfg = [parsed isKindOfClass:NSDictionary.class] ? parsed : nil;
    if (exists && data.length && !cfg) {
        RZLog(@"config.json could not be parsed (%@); running on defaults without overwriting file",
              err.localizedDescription ?: @"invalid JSON");
    }
    // Only write initial defaults when no config file exists yet; otherwise preserve
    // config.json's modification timestamp so iCloud launch sync can compare dates.
    [self applyConfigDictionary:cfg save:!exists];
    gRZStoreInitialized = YES;
}

- (RZTemplate *)findUUID:(NSString *)uuid {
    for (RZTemplate *t in self.templates)
        if ([t.uuid isEqualToString:uuid]) return t;
    return nil;
}

- (RZTemplate *)active {
    return [self findUUID:self.activeUUID] ?: self.templates[0];
}

- (BOOL)isPortraitForDisplayID:(NSString *)dispID frame:(NSRect)frame {
    return RZEffectiveIsPortraitForDisplay(dispID, RZFrameIsPortrait(frame), self.snapping);
}

- (BOOL)isPortraitForScreen:(NSScreen *)screen {
    if (!screen) return NO;
    return [self isPortraitForDisplayID:RZDisplayIDForScreen(screen) frame:screen.frame];
}

// The template a given display should use. Checks per-display overrides first,
// then falls back to orientation default (portrait/landscape), then active.
- (RZTemplate *)activeForScreen:(NSScreen *)screen {
    if (screen) {
        NSString *dispID = RZDisplayIDForScreen(screen);
        BOOL isPort = [self isPortraitForDisplayID:dispID frame:screen.frame];
        NSString *uuid = RZTemplateUUIDForDisplay(dispID, isPort,
                                                  self.displayTemplates,
                                                  self.activeUUID,
                                                  self.activePortraitUUID);
        if (uuid.length) {
            RZTemplate *t = [self findUUID:uuid];
            if (t) return t;
        }
    }
    return [self active];
}

- (NSDictionary *)snappingForScreen:(NSScreen *)screen {
    NSString *dispID = screen ? RZDisplayIDForScreen(screen) : @"";
    BOOL isPortrait = screen ? [self isPortraitForDisplayID:dispID frame:screen.frame] : NO;
    NSString *key = [NSString stringWithFormat:@"%@|%d", dispID ?: @"", isPortrait];
    [self.cacheLock lock];
    NSDictionary *cached = self.snappingCache[key];
    [self.cacheLock unlock];
    if (cached) return cached;

    NSDictionary *computed = RZSnappingConfigForDisplay(dispID.length ? dispID : nil, isPortrait, self.snapping);
    if (computed) {
        [self.cacheLock lock];
        self.snappingCache[key] = computed;
        [self.cacheLock unlock];
    }
    return computed;
}

- (NSDictionary *)customSnappingForDisplayID:(NSString *)displayID {
    if (!displayID.length) return nil;
    NSDictionary *displays = self.snapping[@"displays"];
    if ([displays isKindOfClass:NSDictionary.class]) {
        return displays[displayID];
    }
    return nil;
}

- (void)setCustomSnapping:(NSDictionary *)custom forDisplayID:(NSString *)displayID {
    if (!displayID.length) return;
    NSMutableDictionary *displays = self.snapping[@"displays"];
    if (![displays isKindOfClass:NSMutableDictionary.class]) {
        displays = [NSMutableDictionary dictionary];
        self.snapping[@"displays"] = displays;
    }
    if (custom.count > 0) {
        displays[displayID] = [custom mutableCopy];
    } else {
        [displays removeObjectForKey:displayID];
    }
    [self save];
}

- (void)removeCustomSnappingForDisplayID:(NSString *)displayID {
    [self setCustomSnapping:nil forDisplayID:displayID];
}

- (void)save {
    [self invalidateCaches];
    NSDictionary *cfg = [self currentConfigDictionary];
    NSData *data = [NSJSONSerialization dataWithJSONObject:cfg options:NSJSONWritingPrettyPrinted error:nil];
    [data writeToFile:[self path] atomically:YES];
    if (gRZStoreInitialized && !RZCloudSyncIsApplyingRemote()) {
        RZCloudSyncScheduleAutoPush(cfg);
    }
}

- (void)upsert:(RZTemplate *)t {
    if (![self findUUID:t.uuid]) [self.templates addObject:t];
    [self save];
}

- (void)removeUUID:(NSString *)uuid {
    if (self.templates.count <= 1) return;
    RZTemplate *t = [self findUUID:uuid];
    if (t) [self.templates removeObject:t];
    if ([self.activeUUID isEqualToString:uuid]) self.activeUUID = self.templates[0].uuid;
    if ([self.activePortraitUUID isEqualToString:uuid]) self.activePortraitUUID = nil;
    NSMutableArray *toRemove = [NSMutableArray array];
    for (NSString *dID in self.displayTemplates) {
        if ([self.displayTemplates[dID] isEqualToString:uuid]) {
            [toRemove addObject:dID];
        }
    }
    for (NSString *dID in toRemove) {
        [self.displayTemplates removeObjectForKey:dID];
    }
    [self save];
}

- (void)setTemplateUUID:(NSString *)templateUUID forDisplayID:(NSString *)displayID {
    if (!displayID.length) return;
    if (templateUUID.length) {
        self.displayTemplates[displayID] = templateUUID;
    } else {
        [self.displayTemplates removeObjectForKey:displayID];
    }
    [self save];
}

- (NSString *)customTemplateUUIDForDisplayID:(NSString *)displayID {
    return displayID.length ? self.displayTemplates[displayID] : nil;
}

@end

// Trigger key: user-selectable (keyboard remaps mean ⌘ isn't the same physical key for everyone).
static CGEventFlags RZTriggerMask(void) {
    NSString *t = RZStore.shared.trigger;
    if ([t isEqualToString:@"none"])   return 0; // zone-grid drag trigger disabled
    if ([t isEqualToString:@"alt"])    return kCGEventFlagMaskAlternate;
    if ([t isEqualToString:@"ctrl"])   return kCGEventFlagMaskControl;
    if ([t isEqualToString:@"fn"])     return kCGEventFlagMaskSecondaryFn;
    if ([t isEqualToString:@"custom"]) return 0; // tracked via key code
    return kCGEventFlagMaskCommand;
}

#pragma mark - Coordinates
// CG/AX: origin at the primary screen's TOP-LEFT, y grows down. AppKit: BOTTOM-LEFT, y grows up.

static CGFloat RZPrimaryHeight(void) {
    NSLock *lock = RZScreenCacheLock();
    [lock lock];
    RZEnsureScreenCacheLocked();
    CGFloat h = gRZCachedPrimaryHeight;
    [lock unlock];
    return h;
}

// These wrappers are the seam: each one reads the live system state — screen
// geometry, the user's gap setting — and hands it to the pure function in rzcore
// that does the arithmetic. Call sites are unchanged, and the math is reachable
// from a test without a display.

static NSPoint RZNSFromCG(CGPoint p) {
    return RZNSPointFromCG(p, RZPrimaryHeight());
}

static CGRect RZCGFromNS(NSRect r) {
    return RZCGRectFromNS(r, RZPrimaryHeight());
}

static NSScreen *RZScreenAtCG(CGPoint p) {
    NSLock *lock = RZScreenCacheLock();
    [lock lock];
    RZEnsureScreenCacheLocked();
    NSArray<NSScreen *> *screens = gRZCachedScreens;
    NSArray<NSValue *> *frames = gRZCachedFrames;
    CGFloat ph = gRZCachedPrimaryHeight;
    [lock unlock];
    NSInteger i = RZScreenIndexAtPoint(RZNSPointFromCG(p, ph), frames);
    return i < 0 ? nil : screens[(NSUInteger)i];
}

#pragma mark - Accessibility Zoom

// The event tap reports where the pointer sits on the physical display. With
// Accessibility Zoom on, the display shows a magnified window of the screen, so that
// position is not the point the user sees under the pointer, and every zone used to be
// picked as if zoom were off (gotcha 6). macOS exposes the zoom geometry (window centre
// and factor, CG coordinates) only through a private SkyLight call, resolved here at
// runtime: if the symbol is missing or the call fails, the pointer is used as reported
// and the app behaves exactly as before. The arithmetic is RZZoomMapPoint in rzcore.m.
typedef int RZCGSConnectionID;
typedef RZCGSConnectionID (*RZCGSMainConnectionIDFn)(void);
typedef int (*RZCGSGetZoomParametersFn)(RZCGSConnectionID, CGPoint *, double *, bool *);

static BOOL RZZoomParameters(CGPoint *centre, double *factor) {
    static RZCGSMainConnectionIDFn mainConnection;
    static RZCGSGetZoomParametersFn getZoomParameters;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *skylight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY);
        void *handle = skylight ?: RTLD_DEFAULT;
        mainConnection = (RZCGSMainConnectionIDFn)dlsym(handle, "CGSMainConnectionID");
        getZoomParameters = (RZCGSGetZoomParametersFn)dlsym(handle, "CGSGetZoomParameters");
        RZLog(@"zoom geometry %s", (mainConnection && getZoomParameters)
              ? "available" : "unavailable: pointer used as reported while zoomed");
    });
    if (!mainConnection || !getZoomParameters || !UAZoomEnabled()) return NO;
    bool smoothed = false;
    if (getZoomParameters(mainConnection(), centre, factor, &smoothed) != 0) return NO;
    return *factor > 1.0001;
}

// The screen point under the pointer, zoomed or not (CG coordinates in and out).
static CGPoint RZPointerPoint(CGPoint glass) {
    CGPoint centre;
    double factor;
    if (!RZZoomParameters(&centre, &factor)) return glass;
    NSScreen *screen = RZScreenAtCG(glass) ?: NSScreen.screens.firstObject;
    return RZZoomMapPoint(glass, RZCGFromNS(screen.frame), centre, factor);
}

static NSRect RZPaddedNS(NSRect r) {
    return RZPadRect(r, (CGFloat)RZStore.shared.gap);
}

static NSRect RZZoneNSRect(NSDictionary *z, NSScreen *screen) {
    return RZZoneRectInFrame(z, screen.visibleFrame);
}

static NSInteger RZZoneIndexAtCG(CGPoint p, NSScreen *screen, NSArray *zones) {
    return RZZoneIndexAtPoint(RZNSFromCG(p), screen.visibleFrame, zones);
}

#pragma mark - Overlay

static NSColor *RZColorFromSpec(NSString *spec) {
    NSString *s = RZSanitizePreviewColor(spec);
    if (![s isEqualToString:@"accent"] && s.length == 7) {
        unsigned int rgb = 0;
        NSScanner *sc = [NSScanner scannerWithString:[s substringFromIndex:1]];
        if ([sc scanHexInt:&rgb]) {
            CGFloat r = ((rgb >> 16) & 0xFF) / 255.0;
            CGFloat g = ((rgb >> 8)  & 0xFF) / 255.0;
            CGFloat b = (rgb         & 0xFF) / 255.0;
            return [NSColor colorWithSRGBRed:r green:g blue:b alpha:1.0];
        }
    }
    return NSColor.controlAccentColor;
}

static NSString *RZHexFromColor(NSColor *color) {
    NSColor *rgb = [color colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
    if (!rgb) return @"accent";
    NSInteger r = MAX(0, MIN(255, (NSInteger)llround(rgb.redComponent * 255.0)));
    NSInteger g = MAX(0, MIN(255, (NSInteger)llround(rgb.greenComponent * 255.0)));
    NSInteger b = MAX(0, MIN(255, (NSInteger)llround(rgb.blueComponent * 255.0)));
    return [NSString stringWithFormat:@"#%02lX%02lX%02lX", (long)r, (long)g, (long)b];
}

// Draws a single snap preview footprint cleanly for both RZFootprintView and UI samples.
static void RZDrawPreviewBox(NSRect bounds, NSColor *accent, NSString *style, CGFloat radius) {
    BOOL isOutline = [style isEqualToString:@"outline"];
    BOOL isSubtle  = [style isEqualToString:@"subtle"];
    CGFloat lw = isSubtle ? 2.5 : 3.0;
    NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(bounds, lw * 0.5, lw * 0.5)
                                                      xRadius:radius yRadius:radius];
    if (!isOutline) {
        CGFloat fillAlpha = isSubtle ? 0.12 : 0.28;
        [[accent colorWithAlphaComponent:fillAlpha] setFill];
        [p fill];
    }
    [[accent colorWithAlphaComponent:(isSubtle ? 0.85 : 0.92)] setStroke];
    p.lineWidth = lw;
    [p stroke];
}

@interface RZZoneView : NSView
@property (nonatomic, strong) NSArray *zones;
@property (nonatomic) NSInteger hovered;
@property (nonatomic, strong) NSIndexSet *selected;
@property (nonatomic, strong) NSIndexSet *covered; // not selected but covered by the union
@property (nonatomic) CGFloat gap;                 // the user's placement gap, in points
@end

@implementation RZZoneView

- (void)drawRect:(NSRect)dirtyRect {
    NSSize sz = self.bounds.size;
    NSColor *accent = RZColorFromSpec(RZStore.shared.previewColor);
    NSString *style = RZStore.shared.previewStyle;
    BOOL isOutline = [style isEqualToString:@"outline"];
    BOOL isSubtle  = [style isEqualToString:@"subtle"];
    // The panel is sized to the screen's visibleFrame and this view fills it, so
    // view points and screen points are the same thing — verified, not assumed —
    // and the gap needs no conversion. If the panel ever stops matching the
    // visible frame, this is where it will silently go wrong.
    for (NSUInteger i = 0; i < self.zones.count; i++) {
        NSDictionary *z = self.zones[i];
        double zx = [z[@"x"] doubleValue], zy = [z[@"y"] doubleValue];
        double zw = [z[@"w"] doubleValue], zh = [z[@"h"] doubleValue];
        // Draw where the window will actually land: the same padding the
        // placement applies, not a fixed cosmetic inset. Previously this was a
        // hardcoded 5 pt regardless of the setting, so at gap 0 the preview
        // promised separation the placement did not deliver, and at gap 40 the
        // window came out visibly smaller than the shape that was highlighted.
        NSRect r = RZPadRect(NSMakeRect(zx * sz.width, (1 - zy - zh) * sz.height,
                                        zw * sz.width, zh * sz.height), self.gap);
        // At gap 0 the zones are genuinely adjacent. Nudge them apart by a hair so
        // neighbouring rounded corners do not overlap into a smudge — this is the
        // only place the preview is allowed to differ from the placement, it is
        // sub-pixel at any real size, and it costs nothing in accuracy.
        if (self.gap <= 0) r = NSInsetRect(r, 1, 1);
        NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:r xRadius:10 yRadius:10];
        BOOL isSel = [self.selected containsIndex:i];
        BOOL isCov = !isSel && [self.covered containsIndex:i];
        BOOL isHov = (NSInteger)i == self.hovered;
        if (!isOutline) {
            if (isSel)      [[accent colorWithAlphaComponent:(isSubtle ? 0.18 : 0.42)] setFill];
            else if (isCov) [[accent colorWithAlphaComponent:(isSubtle ? 0.13 : 0.33)] setFill];
            else if (isHov) [[accent colorWithAlphaComponent:(isSubtle ? 0.11 : 0.30)] setFill];
            else            [[[NSColor grayColor] colorWithAlphaComponent:(isSubtle ? 0.06 : 0.14)] setFill];
            [path fill];
        }
        if (isSel || isCov || isHov) {
            [[accent colorWithAlphaComponent:0.95] setStroke];
            path.lineWidth = isSel ? 3 : 2.5;
        } else {
            [[[NSColor grayColor] colorWithAlphaComponent:(isOutline ? 0.42 : 0.55)] setStroke];
            path.lineWidth = isOutline ? 1.0 : 1.5;
        }
        [path stroke];
    }
}

@end

// Footprint showing the single target rect during edge/corner snapping.
@interface RZFootprintView : NSView
@end

@implementation RZFootprintView
- (void)drawRect:(NSRect)dirtyRect {
    RZDrawPreviewBox(self.bounds,
                     RZColorFromSpec(RZStore.shared.previewColor),
                     RZStore.shared.previewStyle,
                     10.0);
}
@end

@interface RZFootprint : NSObject
@property (nonatomic, strong) NSPanel *panel;
+ (instancetype)shared;
- (void)showRect:(NSRect)nsRect;
- (void)hide;
@end

@implementation RZFootprint

+ (instancetype)shared {
    static RZFootprint *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [RZFootprint new]; });
    return s;
}

- (void)showRect:(NSRect)nsRect {
    if (!self.panel) {
        NSPanel *p = [[NSPanel alloc] initWithContentRect:nsRect
                                                styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                                  backing:NSBackingStoreBuffered
                                                    defer:NO];
        p.opaque = NO;
        p.backgroundColor = NSColor.clearColor;
        p.hasShadow = NO;
        p.ignoresMouseEvents = YES;
        p.level = NSStatusWindowLevel;
        p.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                               NSWindowCollectionBehaviorFullScreenAuxiliary |
                               NSWindowCollectionBehaviorTransient;
        p.contentView = [RZFootprintView new];
        self.panel = p;
    }
    self.panel.contentView.needsDisplay = YES;
    [self.panel setFrame:nsRect display:YES];
    [self.panel orderFrontRegardless];
}

- (void)hide {
    [self.panel orderOut:nil];
}

@end

@interface RZOverlay : NSObject
@property (nonatomic, strong) NSMutableArray<NSPanel *> *windows;
+ (instancetype)shared;
- (void)showZonesHoveredScreen:(NSScreen *)hovScreen
                       hovered:(NSInteger)hovered
                      selected:(NSDictionary<NSNumber *, NSIndexSet *> *)selected
                       covered:(NSDictionary<NSNumber *, NSIndexSet *> *)covered;
- (void)hide;
@end

@implementation RZOverlay

+ (instancetype)shared {
    static RZOverlay *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [RZOverlay new]; s.windows = [NSMutableArray array]; });
    return s;
}

- (void)showZonesHoveredScreen:(NSScreen *)hovScreen
                       hovered:(NSInteger)hovered
                      selected:(NSDictionary<NSNumber *, NSIndexSet *> *)selected
                       covered:(NSDictionary<NSNumber *, NSIndexSet *> *)covered {
    NSArray<NSScreen *> *screens = NSScreen.screens;
    if (self.windows.count != screens.count) {
        for (NSPanel *w in self.windows) [w orderOut:nil];
        [self.windows removeAllObjects];
        for (NSScreen *s in screens) {
            NSPanel *p = [[NSPanel alloc] initWithContentRect:s.visibleFrame
                                                    styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                                      backing:NSBackingStoreBuffered
                                                        defer:NO];
            p.opaque = NO;
            p.backgroundColor = NSColor.clearColor;
            p.hasShadow = NO;
            p.ignoresMouseEvents = YES;
            p.level = NSStatusWindowLevel;
            p.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                   NSWindowCollectionBehaviorFullScreenAuxiliary |
                                   NSWindowCollectionBehaviorTransient;
            p.contentView = [RZZoneView new];
            [self.windows addObject:p];
        }
    }
    for (NSUInteger i = 0; i < screens.count; i++) {
        NSScreen *s = screens[i];
        NSPanel *p = self.windows[i];
        [p setFrame:s.visibleFrame display:NO];
        RZZoneView *v = (RZZoneView *)p.contentView;
        // Each panel draws its own screen's template: with a portrait template
        // assigned, a landscape and a rotated display show different grids at the
        // same moment, and the overlay must agree with where the drop will land.
        v.zones = [RZStore.shared activeForScreen:s].zones;
        v.gap = (CGFloat)RZStore.shared.gap;
        v.hovered = (s == hovScreen) ? hovered : -1;
        v.selected = selected[@(i)] ?: [NSIndexSet indexSet];
        v.covered = covered[@(i)] ?: [NSIndexSet indexSet];
        v.needsDisplay = YES;
        [p orderFrontRegardless];
    }
}

- (void)hide {
    for (NSPanel *w in self.windows) [w orderOut:nil];
}

@end

#pragma mark - AX helpers

static AXUIElementRef RZSystemWide(void) {
    static AXUIElementRef sw;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sw = AXUIElementCreateSystemWide();
        if (sw) AXUIElementSetMessagingTimeout(sw, 0.2f);
    });
    return sw;
}

// Window at position; returned reference is retained, caller releases.
static AXUIElementRef RZWindowAt(CGPoint p) {
    AXUIElementRef el = NULL;
    if (AXUIElementCopyElementAtPosition(RZSystemWide(), (float)p.x, (float)p.y, &el) != kAXErrorSuccess || !el)
        return NULL;
    CFTypeRef win = NULL;
    if (AXUIElementCopyAttributeValue(el, CFSTR("AXWindow"), &win) == kAXErrorSuccess && win) {
        CFRelease(el);
        return (AXUIElementRef)win;
    }
    // Climb up until the role is AXWindow (deep Electron/Chromium/SwiftUI trees can exceed 12 levels)
    AXUIElementRef cur = el;
    for (int i = 0; i < 40 && cur; i++) {
        CFTypeRef role = NULL;
        if (AXUIElementCopyAttributeValue(cur, CFSTR("AXRole"), &role) == kAXErrorSuccess && role) {
            BOOL isWin = CFEqual(role, CFSTR("AXWindow"));
            BOOL isApp = CFEqual(role, CFSTR("AXApplication"));
            CFRelease(role);
            if (isWin) return cur;
            if (isApp) break;
        }
        CFTypeRef parent = NULL;
        if (AXUIElementCopyAttributeValue(cur, CFSTR("AXParent"), &parent) != kAXErrorSuccess || !parent) break;
        CFRelease(cur);
        cur = (AXUIElementRef)parent;
    }
    if (cur) CFRelease(cur);
    return NULL;
}

static BOOL RZWindowIsSnappable(AXUIElementRef win) {
    if (!win) return NO;
    CFTypeRef fs = NULL;
    if (AXUIElementCopyAttributeValue(win, CFSTR("AXFullScreen"), &fs) == kAXErrorSuccess && fs) {
        BOOL isFS = (CFGetTypeID(fs) == CFBooleanGetTypeID()) && CFBooleanGetValue((CFBooleanRef)fs);
        CFRelease(fs);
        if (isFS) return NO;
    }
    CFTypeRef sub = NULL;
    if (AXUIElementCopyAttributeValue(win, CFSTR("AXSubrole"), &sub) == kAXErrorSuccess && sub) {
        BOOL blocked = (CFGetTypeID(sub) == CFStringGetTypeID()) &&
            (CFEqual(sub, CFSTR("AXFloatingWindow")) ||
             CFEqual(sub, CFSTR("AXSystemFloatingWindow")) ||
             CFEqual(sub, CFSTR("AXSheet")) ||
             CFEqual(sub, CFSTR("AXDrawer")) ||
             CFEqual(sub, CFSTR("AXPopover")));
        CFRelease(sub);
        if (blocked) return NO;
    }
    return YES;
}

static BOOL RZWindowPos(AXUIElementRef win, CGPoint *out) {
    CFTypeRef ref = NULL;
    if (AXUIElementCopyAttributeValue(win, CFSTR("AXPosition"), &ref) != kAXErrorSuccess || !ref) return NO;
    BOOL ok = AXValueGetValue((AXValueRef)ref, kAXValueTypeCGPoint, out);
    CFRelease(ref);
    return ok;
}

static BOOL RZWindowFrameGet(AXUIElementRef win, CGRect *out) {
    CGPoint p;
    if (!RZWindowPos(win, &p)) return NO;
    CFTypeRef szRef = NULL;
    CGSize sz = CGSizeZero;
    if (AXUIElementCopyAttributeValue(win, CFSTR("AXSize"), &szRef) != kAXErrorSuccess || !szRef) return NO;
    BOOL ok = AXValueGetValue((AXValueRef)szRef, kAXValueTypeCGSize, &sz);
    CFRelease(szRef);
    if (!ok) return NO;
    *out = CGRectMake(p.x, p.y, sz.width, sz.height);
    return YES;
}

// Temporarily disable AXEnhancedUserInterface on the owning application
// while performing AX resize/move writes (e.g. Gecko/Electron apps).
static void RZWithAXWorkaround(AXUIElementRef win, float timeoutSec, void (^block)(void)) {
    if (!win || !block) return;
    AXUIElementSetMessagingTimeout(win, timeoutSec);

    pid_t pid = 0;
    AXUIElementRef appEl = NULL;
    BOOL wasEnhanced = NO;

    if (AXUIElementGetPid(win, &pid) == kAXErrorSuccess && pid > 0) {
        appEl = AXUIElementCreateApplication(pid);
        if (appEl) {
            AXUIElementSetMessagingTimeout(appEl, timeoutSec);
            CFTypeRef val = NULL;
            if (AXUIElementCopyAttributeValue(appEl, CFSTR("AXEnhancedUserInterface"), &val) == kAXErrorSuccess && val) {
                if (CFGetTypeID(val) == CFBooleanGetTypeID()) {
                    wasEnhanced = CFBooleanGetValue((CFBooleanRef)val);
                }
                CFRelease(val);
            }
            if (wasEnhanced) {
                AXUIElementSetAttributeValue(appEl, CFSTR("AXEnhancedUserInterface"), kCFBooleanFalse);
            }
        }
    }

    block();

    if (appEl) {
        if (wasEnhanced) {
            AXUIElementSetAttributeValue(appEl, CFSTR("AXEnhancedUserInterface"), kCFBooleanTrue);
        }
        CFRelease(appEl);
    }
}

static void RZSetWindowPosition(AXUIElementRef win, CGPoint pt) {
    RZWithAXWorkaround(win, 0.5f, ^{
        AXValueRef pv = AXValueCreate(kAXValueTypeCGPoint, &pt);
        if (pv) {
            AXUIElementSetAttributeValue(win, CFSTR("AXPosition"), pv);
            CFRelease(pv);
        }
    });
}

static BOOL RZWindowIsResizable(AXUIElementRef win) {
    Boolean settable = false;
    if (AXUIElementIsAttributeSettable(win, CFSTR("AXSize"), &settable) != kAXErrorSuccess) {
        return YES;
    }
    return settable ? YES : NO;
}

static void RZSetWindowSize(AXUIElementRef win, CGSize sz) {
    RZWithAXWorkaround(win, 0.5f, ^{
        AXValueRef sv = AXValueCreate(kAXValueTypeCGSize, &sz);
        if (sv) {
            AXUIElementSetAttributeValue(win, CFSTR("AXSize"), sv);
            CFRelease(sv);
        }
    });
}

static void RZSetWindowFrame(AXUIElementRef win, CGRect rect) {
    RZWithAXWorkaround(win, 0.8f, ^{
        CGPoint pt = rect.origin;
        CGSize sz = rect.size;
        AXValueRef pv = AXValueCreate(kAXValueTypeCGPoint, &pt);
        AXValueRef sv = AXValueCreate(kAXValueTypeCGSize, &sz);
        // Size -> Position -> Size prevents cross-display bounds/DPI clamping.
        if (sv) AXUIElementSetAttributeValue(win, CFSTR("AXSize"), sv);
        if (pv) AXUIElementSetAttributeValue(win, CFSTR("AXPosition"), pv);
        if (sv) AXUIElementSetAttributeValue(win, CFSTR("AXSize"), sv);
        // Only write position again if the resize shifted the origin.
        CGRect check = CGRectZero;
        if (pv && RZWindowFrameGet(win, &check) &&
            (fabs(check.origin.x - pt.x) > 1.5 || fabs(check.origin.y - pt.y) > 1.5)) {
            AXUIElementSetAttributeValue(win, CFSTR("AXPosition"), pv);
        }
        if (pv) CFRelease(pv);
        if (sv) CFRelease(sv);
    });
}

extern AXError _AXUIElementGetWindow(AXUIElementRef element, CGWindowID *outWindowID);

static CGWindowID RZWindowID(AXUIElementRef win) {
    if (!win) return 0;
    CGWindowID wid = 0;
    if (_AXUIElementGetWindow(win, &wid) == kAXErrorSuccess && wid != 0) {
        return wid;
    }
    return (CGWindowID)CFHash(win);
}

#pragma mark - Window History (pre-snap frames for unsnapping & restore)

@interface RZWindowRecord : NSObject
@property (nonatomic) CGRect restoreRect;
@property (nonatomic) CGRect snappedRect;
@property (nonatomic) CFAbsoluteTime timestamp;
@property (nonatomic) uint64_t snapGen;
@end

@implementation RZWindowRecord
@end

@interface RZWindowHistory : NSObject
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, RZWindowRecord *> *records;
@property (nonatomic) uint64_t nextGen;
+ (instancetype)shared;
- (uint64_t)recordPreSnapFrame:(CGRect)cur snappedFrame:(CGRect)target forWindow:(AXUIElementRef)win;
- (uint64_t)currentGenerationForWindow:(AXUIElementRef)win;
- (void)updateSettledSnappedFrame:(CGRect)actual forWindow:(AXUIElementRef)win generation:(uint64_t)gen;
- (RZWindowRecord *)recordForWindow:(AXUIElementRef)win;
- (void)setPendingUnsnapFrame:(CGRect)frame forWindow:(AXUIElementRef)win;
- (void)markUnsnappedForWindow:(AXUIElementRef)win;
- (void)removeRecordForWindow:(AXUIElementRef)win;
@end

@implementation RZWindowHistory

+ (instancetype)shared {
    static RZWindowHistory *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [RZWindowHistory new];
        s.records = [NSMutableDictionary dictionary];
    });
    return s;
}

- (uint64_t)recordPreSnapFrame:(CGRect)cur snappedFrame:(CGRect)target forWindow:(AXUIElementRef)win {
    CGWindowID wid = RZWindowID(win);
    if (!wid) return 0;
    uint64_t gen = ++self.nextGen;
    RZWindowRecord *rec = self.records[@(wid)];
    if (!rec) {
        rec = [RZWindowRecord new];
        rec.restoreRect = cur;
        rec.snappedRect = target;
        rec.snapGen = gen;
        rec.timestamp = CFAbsoluteTimeGetCurrent();
        self.records[@(wid)] = rec;
        RZLog(@"windowHistory: recorded pre=(%.0f,%.0f,%.0f,%.0f) snapped=(%.0f,%.0f,%.0f,%.0f) for wid=%u",
              cur.origin.x, cur.origin.y, cur.size.width, cur.size.height,
              target.origin.x, target.origin.y, target.size.width, target.size.height,
              (unsigned int)wid);
    } else {
        BOOL isSnappedSize = (rec.snappedRect.size.width > 0 &&
                              fabs(cur.size.width - rec.snappedRect.size.width) < 25.0 &&
                              fabs(cur.size.height - rec.snappedRect.size.height) < 25.0);
        if (!isSnappedSize && cur.size.width >= 100 && cur.size.height >= 100) {
            rec.restoreRect = cur;
            RZLog(@"windowHistory: updated restore=(%.0f,%.0f,%.0f,%.0f) snapped=(%.0f,%.0f,%.0f,%.0f) for wid=%u",
                  cur.origin.x, cur.origin.y, cur.size.width, cur.size.height,
                  target.origin.x, target.origin.y, target.size.width, target.size.height,
                  (unsigned int)wid);
        }
        rec.snappedRect = target;
        rec.snapGen = gen;
        rec.timestamp = CFAbsoluteTimeGetCurrent();
    }
    if (self.records.count > 100) {
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        NSMutableArray *stale = [NSMutableArray array];
        for (NSNumber *k in self.records) {
            if (now - self.records[k].timestamp > 86400.0) [stale addObject:k];
        }
        [self.records removeObjectsForKeys:stale];
    }
    return gen;
}

- (uint64_t)currentGenerationForWindow:(AXUIElementRef)win {
    CGWindowID wid = RZWindowID(win);
    if (!wid) return 0;
    return self.records[@(wid)].snapGen;
}

- (void)updateSettledSnappedFrame:(CGRect)actual forWindow:(AXUIElementRef)win generation:(uint64_t)gen {
    CGWindowID wid = RZWindowID(win);
    if (!wid) return;
    RZWindowRecord *rec = self.records[@(wid)];
    if (!rec || rec.snapGen != gen || rec.snappedRect.size.width <= 0) return;
    if (fabs(actual.size.width - rec.snappedRect.size.width) > 4.0 ||
        fabs(actual.size.height - rec.snappedRect.size.height) > 4.0 ||
        fabs(actual.origin.x - rec.snappedRect.origin.x) > 4.0 ||
        fabs(actual.origin.y - rec.snappedRect.origin.y) > 4.0) {
        rec.snappedRect = actual;
        rec.timestamp = CFAbsoluteTimeGetCurrent();
        RZLog(@"windowHistory: settled snapped=(%.0f,%.0f,%.0f,%.0f) for wid=%u",
              actual.origin.x, actual.origin.y, actual.size.width, actual.size.height, (unsigned int)wid);
    }
}

- (RZWindowRecord *)recordForWindow:(AXUIElementRef)win {
    CGWindowID wid = RZWindowID(win);
    if (!wid) return nil;
    return self.records[@(wid)];
}

- (void)setPendingUnsnapFrame:(CGRect)frame forWindow:(AXUIElementRef)win {
    CGWindowID wid = RZWindowID(win);
    if (!wid) return;
    RZWindowRecord *rec = self.records[@(wid)];
    if (rec) {
        rec.snappedRect = frame;
        rec.snapGen = ++self.nextGen;
        rec.timestamp = CFAbsoluteTimeGetCurrent();
    }
}

- (void)markUnsnappedForWindow:(AXUIElementRef)win {
    CGWindowID wid = RZWindowID(win);
    if (!wid) return;
    RZWindowRecord *rec = self.records[@(wid)];
    if (rec) {
        rec.snappedRect = CGRectZero;
        rec.snapGen = ++self.nextGen;
        rec.timestamp = CFAbsoluteTimeGetCurrent();
    }
}

- (void)removeRecordForWindow:(AXUIElementRef)win {
    CGWindowID wid = RZWindowID(win);
    if (!wid) return;
    [self.records removeObjectForKey:@(wid)];
}

@end

static CGRect RZSnapContainerCG(CGRect targetCG) {
    NSScreen *s = RZScreenAtCG(CGPointMake(CGRectGetMidX(targetCG), CGRectGetMidY(targetCG)))
               ?: NSScreen.screens.firstObject;
    return s ? RZCGFromNS(RZPaddedNS(s.visibleFrame)) : targetCG;
}

static CGRect RZAlignWindowIfConstrained(AXUIElementRef win, CGRect targetCG,
                                         CGRect currentFrame, CGRect containerCG,
                                         BOOL *didMove) {
    if (didMove) *didMove = NO;
    CGRect aligned = RZAlignedRectForConstrainedSize(targetCG, currentFrame.size, containerCG);
    if (fabs(aligned.origin.x - currentFrame.origin.x) > 1.5 ||
        fabs(aligned.origin.y - currentFrame.origin.y) > 1.5) {
        RZSetWindowPosition(win, aligned.origin);
        if (didMove) *didMove = YES;
        CGRect afterAlign = CGRectZero;
        return RZWindowFrameGet(win, &afterAlign) ? afterAlign : aligned;
    }
    return currentFrame;
}

// Snap a window and record both its pre-snap frame and its actual post-resize frame.
// Constrained windows (e.g. fixed-width System Settings) are centered/edge-aligned
// within the screen container so maximizing doesn't jam them to the left edge.
static void RZSnapWindowAndRecord(AXUIElementRef win, CGRect targetCG) {
    if (!win) return;
    CGRect preFrame = CGRectZero;
    BOOL hasPre = RZWindowFrameGet(win, &preFrame);
    BOOL resizable = RZWindowIsResizable(win);
    RZSetWindowFrame(win, targetCG);

    CGRect containerCG = RZSnapContainerCG(targetCG);
    CGRect actualFrame = CGRectZero;
    CGRect snapped = targetCG;
    BOOL sizeUnchanged = NO;
    if (RZWindowFrameGet(win, &actualFrame)) {
        sizeUnchanged = hasPre && resizable &&
            (fabs(actualFrame.size.width - preFrame.size.width) <= 2.0 &&
             fabs(actualFrame.size.height - preFrame.size.height) <= 2.0) &&
            (fabs(targetCG.size.width - preFrame.size.width) > 4.0 ||
             fabs(targetCG.size.height - preFrame.size.height) > 4.0);
        if (!sizeUnchanged) {
            BOOL moved = NO;
            snapped = RZAlignWindowIfConstrained(win, targetCG, actualFrame, containerCG, &moved);
            if (moved) {
                RZLog(@"snap align constrained: target=(%.0f,%.0f,%.0f,%.0f) actual=(%.0f,%.0f) -> (%.0f,%.0f)",
                      targetCG.origin.x, targetCG.origin.y, targetCG.size.width, targetCG.size.height,
                      actualFrame.size.width, actualFrame.size.height, snapped.origin.x, snapped.origin.y);
            }
        } else {
            snapped = actualFrame;
        }
    }

    if (hasPre) {
        uint64_t snapGen = [RZWindowHistory.shared recordPreSnapFrame:preFrame snappedFrame:snapped forWindow:win];
        if (!snapGen) return;
        CFRetain(win);
        int64_t delayMs = sizeUnchanged ? 75 : 150;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delayMs * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            if ((NSEvent.pressedMouseButtons & 1) == 0 &&
                [RZWindowHistory.shared currentGenerationForWindow:win] == snapGen) {
                CGRect settled = CGRectZero;
                if (RZWindowFrameGet(win, &settled)) {
                    BOOL stillUnresized = resizable &&
                        (fabs(settled.size.width - targetCG.size.width) > 4.0 ||
                         fabs(settled.size.height - targetCG.size.height) > 4.0) &&
                        (fabs(settled.size.width - preFrame.size.width) <= 2.0 &&
                         fabs(settled.size.height - preFrame.size.height) <= 2.0);
                    if (stillUnresized) {
                        RZLog(@"snap retry: resizable window ignored first AXSize, retrying frame");
                        RZSetWindowFrame(win, targetCG);
                        RZWindowFrameGet(win, &settled);
                    }
                    BOOL clamped = (fabs(settled.size.width - targetCG.size.width) > 2.0 ||
                                    fabs(settled.size.height - targetCG.size.height) > 2.0);
                    BOOL nearOrigin = (fabs(settled.origin.x - targetCG.origin.x) < 24.0 &&
                                       fabs(settled.origin.y - targetCG.origin.y) < 24.0);
                    if (clamped && (sizeUnchanged || nearOrigin)) {
                        settled = RZAlignWindowIfConstrained(win, targetCG, settled, containerCG, NULL);
                    }
                    [RZWindowHistory.shared updateSettledSnappedFrame:settled forWindow:win generation:snapGen];
                }
            }
            CFRelease(win);
        });
    }
}

#pragma mark - Drag monitor

@interface RZDrag : NSObject {
    CFMachPortRef _tap;
    CFRunLoopSourceRef _tapSource;
}
@property (nonatomic) CGEventMask activeMask;
@property (nonatomic) BOOL mouseDownFlag, dragging, triggerDown, overlayActive;
@property (nonatomic) BOOL logTrig;
@property (nonatomic) NSInteger logHover;
@property (nonatomic) BOOL windowMoving, titleGrab, loggedInactive, customDown, isResizing;
@property (nonatomic) BOOL unsnapDone;
@property (nonatomic) CGRect initialWindowRect;
@property (nonatomic) CGFloat grabOffsetY;
@property (nonatomic) CGFloat grabOffsetX;
@property (nonatomic) CGSize targetUnsnapSize;
@property (nonatomic) BOOL pendingDropUnsnap;
@property (nonatomic) uint64_t dragSessionGen;
@property (nonatomic) double grabRatioX;
@property (nonatomic) NSInteger acquireAttempts;
@property (nonatomic) CFAbsoluteTime lastAcquire;
@property (nonatomic) CFAbsoluteTime lastPosProbe;
// Edge/corner snapping (no trigger key)
@property (nonatomic, copy) NSString *snapKind;
@property (nonatomic) CFAbsoluteTime snapSince;
@property (nonatomic) BOOL snapActive;
@property (nonatomic) NSRect snapTarget;
@property (nonatomic) NSRect shownSnapRect;
@property (nonatomic) CGPoint downPos, windowStart, lastPointer;
@property (nonatomic) CFAbsoluteTime cancelGraceUntil;
@property (nonatomic) CGPoint cancelGracePos;
@property (nonatomic, strong) NSDictionary<NSNumber *, NSIndexSet *> *cancelSelection;
@property (nonatomic, strong) NSScreen *cancelHovScreen;
@property (nonatomic) NSInteger cancelHovIndex;
@property (nonatomic) AXUIElementRef window; // retained
@property (nonatomic, strong) NSScreen *hovScreen;
@property (nonatomic) NSInteger hovIndex;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSMutableIndexSet *> *selected;
+ (instancetype)shared;
- (void)start;
- (void)reloadEventTap;
- (void)clearCancelGrace;
- (void)endSessionPlacing:(BOOL)place;
- (BOOL)running;
@end

static CGEventRef RZTapCB(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *refcon);

@implementation RZDrag

+ (instancetype)shared {
    static RZDrag *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [RZDrag new];
        s.selected = [NSMutableDictionary dictionary];
        s.hovIndex = -1;
    });
    return s;
}

- (BOOL)running { return _tap != NULL; }

- (CGEventMask)desiredEventMask {
    CGEventMask mask = CGEventMaskBit(kCGEventLeftMouseDown) |
                       CGEventMaskBit(kCGEventLeftMouseDragged) |
                       CGEventMaskBit(kCGEventLeftMouseUp);
    NSString *trig = RZStore.shared.trigger;
    if ([trig isEqualToString:@"none"]) {
        return mask; // Zero keyboard or modifier wakeups when Zone Grids are disabled
    }
    if ([trig isEqualToString:@"custom"]) {
        return mask | CGEventMaskBit(kCGEventKeyDown) | CGEventMaskBit(kCGEventKeyUp);
    }
    return mask | CGEventMaskBit(kCGEventFlagsChanged);
}

- (void)stopTap {
    if (_tapSource) {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), _tapSource, kCFRunLoopCommonModes);
        CFRelease(_tapSource);
        _tapSource = NULL;
    }
    if (_tap) {
        CGEventTapEnable(_tap, false);
        CFMachPortInvalidate(_tap);
        CFRelease(_tap);
        _tap = NULL;
    }
    self.activeMask = 0;
}

- (void)start {
    if (_tap || !AXIsProcessTrusted()) return;
    CGEventMask mask = [self desiredEventMask];
    CFMachPortRef t = CGEventTapCreate(kCGHIDEventTap, kCGTailAppendEventTap, kCGEventTapOptionListenOnly,
                                       mask, RZTapCB, (__bridge void *)self);
    if (!t) return;
    CFRunLoopSourceRef src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, t, 0);
    if (src) {
        CFRunLoopAddSource(CFRunLoopGetMain(), src, kCFRunLoopCommonModes);
    }
    _tap = t;
    _tapSource = src;
    self.activeMask = mask;
    CGEventTapEnable(_tap, true);
    RZLog(@"event tap installed (mask=0x%llx trigger=%@)",
          (unsigned long long)mask, RZStore.shared.trigger);
}

- (void)reloadEventTap {
    if ([RZStore.shared.trigger isEqualToString:@"none"]) {
        self.triggerDown = NO;
        self.customDown = NO;
        self.logTrig = NO;
        [self clearCancelGrace];
        if (self.overlayActive) [self endSessionPlacing:NO];
    }
    if (!_tap) return;
    CGEventMask want = [self desiredEventMask];
    if (want == self.activeMask) return;
    [self stopTap];
    [self start];
}

- (void)dropWindowRef {
    if (self.window) { CFRelease(self.window); self.window = NULL; }
}

- (void)clearCancelGrace {
    self.cancelGraceUntil = 0;
    self.cancelSelection = nil;
    self.cancelHovScreen = nil;
    self.cancelHovIndex = -1;
}

- (void)resetStaleDragState {
    [self clearCancelGrace];
    self.dragSessionGen++;
    self.mouseDownFlag = NO;
    self.dragging = NO;
    self.windowMoving = NO;
    self.titleGrab = NO;
    self.isResizing = NO;
    self.unsnapDone = NO;
    self.pendingDropUnsnap = NO;
    self.targetUnsnapSize = CGSizeZero;
    [self.selected removeAllObjects];
    self.hovScreen = nil;
    self.hovIndex = -1;
    if (self.overlayActive) {
        self.overlayActive = NO;
        dispatch_async(dispatch_get_main_queue(), ^{ [RZOverlay.shared hide]; });
    }
    if (self.snapActive || self.snapKind) {
        [self clearSnap];
    }
    [self dropWindowRef];
}

- (BOOL)captureWindowAtPoint:(CGPoint)p {
    [self dropWindowRef];
    self.window = RZWindowAt(p);
    if (!self.window) {
        NSRunningApplication *app = NSWorkspace.sharedWorkspace.frontmostApplication;
        if (app) {
            AXUIElementRef appEl = AXUIElementCreateApplication(app.processIdentifier);
            if (appEl) {
                AXUIElementSetMessagingTimeout(appEl, 0.2f);
                CFTypeRef fw = NULL;
                if (AXUIElementCopyAttributeValue(appEl, CFSTR("AXFocusedWindow"), &fw) == kAXErrorSuccess && fw) {
                    CGRect fwRect = CGRectZero;
                    if (RZWindowFrameGet((AXUIElementRef)fw, &fwRect) && CGRectContainsPoint(fwRect, p)) {
                        self.window = (AXUIElementRef)fw;
                    } else {
                        CFRelease(fw);
                    }
                }
                CFRelease(appEl);
            }
        }
    }
    if (!self.window) return NO;
    AXUIElementSetMessagingTimeout(self.window, 0.2f);
    if (!RZWindowIsSnappable(self.window)) {
        [self dropWindowRef];
        return NO;
    }
    CGRect wf;
    if (!RZWindowFrameGet(self.window, &wf)) {
        [self dropWindowRef];
        return NO;
    }
    self.windowStart = wf.origin;
    self.initialWindowRect = wf;
    self.grabOffsetX = p.x - wf.origin.x;
    self.grabOffsetY = p.y - wf.origin.y;
    self.grabRatioX = (wf.size.width > 0)
        ? MIN(MAX(0.0, (p.x - wf.origin.x) / wf.size.width), 1.0)
        : 0.5;
    // Exclude a 5pt outer resize border so top/corner manual resizes never count
    // as titlebar drags, while covering unified toolbars like System Settings.
    CGFloat dy = p.y - wf.origin.y;
    CGFloat dx = p.x - wf.origin.x;
    self.titleGrab = (dy >= 5.0 && dy <= 48.0 && dx >= 5.0 && dx <= wf.size.width - 5.0);
    return YES;
}

- (void)handleType:(CGEventType)type event:(CGEventRef)event {
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        RZLog(@"event tap re-enabled (reason=%u)", (unsigned int)type);
        if (self.mouseDownFlag || self.overlayActive || self.snapActive) {
            [self resetStaleDragState];
        }
        if (_tap) CGEventTapEnable(_tap, true);
        return;
    }
    CGPoint p = CGEventGetLocation(event);
    // Only the button events drive placement; the zoom lookup is a window-server
    // round trip, so plain pointer motion is left alone.
    if (type == kCGEventLeftMouseDown || type == kCGEventLeftMouseDragged ||
        type == kCGEventLeftMouseUp) {
        p = RZPointerPoint(p);
        self.lastPointer = p;
    }

    // Modifier state is read from EVERY event: trusting flagsChanged alone
    // misses remapped keys (e.g. 🌐fn→⌘); mouse events always carry the
    // effective modifiers.
    CGEventFlags flags = CGEventGetFlags(event);
    NSString *trig = RZStore.shared.trigger;
    BOOL trigDisabled = [trig isEqualToString:@"none"];
    BOOL customTrigger = [trig isEqualToString:@"custom"];
    if (customTrigger && (type == kCGEventKeyDown || type == kCGEventKeyUp)) {
        NSInteger kc = (NSInteger)CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
        if (kc == RZStore.shared.customKey) {
            self.customDown = (type == kCGEventKeyDown);
        }
    }
    BOOL prevTrig = self.triggerDown;
    self.triggerDown = trigDisabled ? NO : (customTrigger ? self.customDown : ((flags & RZTriggerMask()) != 0));
    if (self.triggerDown != self.logTrig) {
        self.logTrig = self.triggerDown;
        if (self.mouseDownFlag && self.dragging) {
            RZLog(@"flags: trigger=%d (raw=0x%llx)", self.triggerDown, (unsigned long long)flags);
        }
    }
    if (!self.triggerDown && self.overlayActive) [self endSessionPlacing:NO];

    switch (type) {
        case kCGEventFlagsChanged:
        case kCGEventKeyDown:
        case kCGEventKeyUp:
            if (self.triggerDown != prevTrig && self.mouseDownFlag && self.dragging) {
                if (self.triggerDown) [self clearCancelGrace];
                [self updateWithMouse:self.lastPointer];
                [self updateSnapWithMouse:self.lastPointer];
            }
            break;
        case kCGEventLeftMouseDown:
            [self resetStaleDragState];
            self.mouseDownFlag = YES;
            self.downPos = p;
            self.lastPointer = p;
            self.initialWindowRect = CGRectZero;
            self.grabOffsetY = 0;
            self.grabOffsetX = 0;
            self.grabRatioX = 0.5;
            self.loggedInactive = NO;
            self.acquireAttempts = 0;
            self.lastAcquire = 0;
            self.lastPosProbe = 0;
            self.shownSnapRect = NSZeroRect;
            if ([self captureWindowAtPoint:p]) {
                if (self.triggerDown)
                    RZLog(@"mouseDown: window found pos=(%.0f,%.0f) titlebar=%d",
                          self.windowStart.x, self.windowStart.y, self.titleGrab);
            } else if (self.triggerDown) {
                RZLog(@"mouseDown: no window at cursor");
            }
            break;
        case kCGEventLeftMouseDragged: {
            if (!self.mouseDownFlag) break;
            if (!self.dragging && hypot(p.x - self.downPos.x, p.y - self.downPos.y) > 6)
                self.dragging = YES;
            if (!self.dragging) break;
            if (self.cancelGraceUntil > 0 &&
                (CFAbsoluteTimeGetCurrent() > self.cancelGraceUntil ||
                 hypot(p.x - self.cancelGracePos.x, p.y - self.cancelGracePos.y) > 10.0)) {
                [self clearCancelGrace];
            }
            // If the window wasn't acquired on mouseDown, keep retrying during
            // the drag (Rectangle's approach: 20 attempts, 0.1s apart)
            if (!self.window && self.acquireAttempts < 20) {
                CFAbsoluteTime nowT = CFAbsoluteTimeGetCurrent();
                if (nowT - self.lastAcquire > 0.1) {
                    self.lastAcquire = nowT;
                    self.acquireAttempts++;
                    if ([self captureWindowAtPoint:p]) {
                        RZLog(@"window acquired mid-drag (attempt %ld)",
                              (long)self.acquireAttempts);
                    }
                }
            }
            // Is the window actually moving? Continuous AX check when titlebar or trigger
            // is held; throttled to 20 Hz for non-titlebar drags (avoids AX IPC per pixel
            // during normal text selection / canvas dragging).
            // Throttle AXPosition polling (~60 Hz for titlebar/trigger drags, 20 Hz otherwise)
            if (!self.windowMoving && self.window) {
                CFAbsoluteTime nowT = CFAbsoluteTimeGetCurrent();
                double interval = (self.titleGrab || self.triggerDown) ? 0.016 : 0.05;
                if (nowT - self.lastPosProbe >= interval) {
                    self.lastPosProbe = nowT;
                    CGPoint now;
                    if (RZWindowPos(self.window, &now) &&
                        (fabs(now.x - self.windowStart.x) > 1 || fabs(now.y - self.windowStart.y) > 1)) {
                        self.windowMoving = YES;
                        RZLog(@"window is moving (AX confirmed)");
                    }
                }
            }

            // Restore pre-snap size when unsnapping (dragging away from a snapped edge).
            // Allow unified toolbars/draggable headers (>42px) whenever windowMoving is
            // confirmed and the window's size hasn't changed (not a manual border resize).
            if (self.windowMoving && !self.triggerDown && !self.isResizing &&
                !self.unsnapDone && [RZStore.shared restoreOnUnsnap] && self.window) {
                RZWindowRecord *rec = [RZWindowHistory.shared recordForWindow:self.window];
                if (rec && rec.restoreRect.size.width >= 100 && rec.restoreRect.size.height >= 100 &&
                    rec.snappedRect.size.width > 0) {
                    CGRect curSz = CGRectZero;
                    BOOL haveFrame = RZWindowFrameGet(self.window, &curSz);
                    if (haveFrame &&
                        (fabs(curSz.size.width - self.initialWindowRect.size.width) > 4.0 ||
                         fabs(curSz.size.height - self.initialWindowRect.size.height) > 4.0)) {
                        self.isResizing = YES;
                    }
                    BOOL moveNotResize = !self.isResizing && haveFrame;
                    BOOL isSnapped = (fabs(self.initialWindowRect.size.width - rec.snappedRect.size.width) <= 25.0 &&
                                      fabs(self.initialWindowRect.size.height - rec.snappedRect.size.height) <= 25.0);
                    BOOL sizeDiffers = (fabs(rec.restoreRect.size.width - self.initialWindowRect.size.width) > 20.0 ||
                                        fabs(rec.restoreRect.size.height - self.initialWindowRect.size.height) > 20.0);
                    if (!moveNotResize || !isSnapped) {
                        RZLog(@"unsnap skipped: move=%d snapped=%d init=(%.0f,%.0f) recSnap=(%.0f,%.0f) restore=(%.0f,%.0f)",
                              moveNotResize, isSnapped,
                              self.initialWindowRect.size.width, self.initialWindowRect.size.height,
                              rec.snappedRect.size.width, rec.snappedRect.size.height,
                              rec.restoreRect.size.width, rec.restoreRect.size.height);
                        self.unsnapDone = YES;
                    } else if (sizeDiffers) {
                        CGSize restoredSize = rec.restoreRect.size;
                        CGFloat rightMargin = MIN(32.0, restoredSize.width * 0.15);
                        BOOL grabFitsInRestored = (self.grabOffsetX <= restoredSize.width - rightMargin);

                        // Never call AXPosition mid-drag: WindowServer holds the active drag
                        // anchor and snaps the window back on the next mouse event.
                        CGSize dragSize = restoredSize;
                        if (!grabFitsInRestored) {
                            dragSize.width = MIN(self.initialWindowRect.size.width,
                                                 round(self.grabOffsetX + rightMargin));
                            self.pendingDropUnsnap = YES;
                        } else {
                            self.pendingDropUnsnap = NO;
                        }

                        self.initialWindowRect = CGRectMake(self.initialWindowRect.origin.x,
                                                            self.initialWindowRect.origin.y,
                                                            dragSize.width, dragSize.height);
                        self.targetUnsnapSize = restoredSize;
                        self.unsnapDone = YES;
                        if (self.pendingDropUnsnap) {
                            [RZWindowHistory.shared setPendingUnsnapFrame:self.initialWindowRect forWindow:self.window];
                        } else {
                            [RZWindowHistory.shared markUnsnappedForWindow:self.window];
                        }

                        AXUIElementRef unsnapWin = (AXUIElementRef)CFRetain(self.window);
                        uint64_t unsnapGen = self.dragSessionGen;
                        dispatch_async(dispatch_get_main_queue(), ^{
                            if (self.dragSessionGen == unsnapGen && self.mouseDownFlag) {
                                RZSetWindowSize(unsnapWin, dragSize);
                            }
                            CFRelease(unsnapWin);
                        });
                        RZLog(@"unsnap: grabX=%.0f fits=%d dragSize=(%.0f,%.0f) target=(%.0f,%.0f)",
                              self.grabOffsetX, grabFitsInRestored,
                              dragSize.width, dragSize.height,
                              restoredSize.width, restoredSize.height);
                    } else {
                        self.unsnapDone = YES;
                    }
                } else {
                    self.unsnapDone = YES;
                }
            }

            [self updateWithMouse:p];
            [self updateSnapWithMouse:p];
            break;
        }
        case kCGEventLeftMouseUp: {
            if (self.mouseDownFlag && self.dragging) {
                if (self.triggerDown) {
                    [self clearCancelGrace];
                    [self updateWithMouse:p];
                } else if (!self.overlayActive) {
                    if (!self.windowMoving && self.window && !self.isResizing) {
                        CGPoint now;
                        if (RZWindowPos(self.window, &now) &&
                            (fabs(now.x - self.windowStart.x) > 1 || fabs(now.y - self.windowStart.y) > 1)) {
                            self.windowMoving = YES;
                        }
                    }
                    [self updateSnapWithMouse:p];
                }
            }
            BOOL useGrace = (self.window != NULL && !self.overlayActive && !self.snapActive &&
                             self.cancelGraceUntil > 0 &&
                             CFAbsoluteTimeGetCurrent() <= self.cancelGraceUntil &&
                             hypot(p.x - self.cancelGracePos.x, p.y - self.cancelGracePos.y) <= 10.0);
            BOOL place = self.overlayActive || useGrace;
            BOOL snap = self.snapActive;
            if (useGrace) {
                if (self.cancelSelection) {
                    [self.selected removeAllObjects];
                    for (NSNumber *sid in self.cancelSelection) {
                        self.selected[sid] = [self.cancelSelection[sid] mutableCopy];
                    }
                }
                self.hovScreen = self.cancelHovScreen;
                self.hovIndex = self.cancelHovIndex;
                RZLog(@"grace drop: placing zone selection shortly after trigger release");
            }
            [self clearCancelGrace];
            self.mouseDownFlag = NO;
            self.dragging = NO;
            if (place) {
                self.pendingDropUnsnap = NO;
                self.targetUnsnapSize = CGSizeZero;
                [self clearSnap];
                [self endSessionPlacing:YES];
            } else if (snap) {
                self.pendingDropUnsnap = NO;
                self.targetUnsnapSize = CGSizeZero;
                [self placeSnap];
            } else {
                [self clearSnap];
                if (self.unsnapDone && self.window && self.targetUnsnapSize.width > 0) {
                    AXUIElementRef dropWin = self.window;
                    self.window = NULL;
                    CGSize wantSize = self.targetUnsnapSize;
                    BOOL needReanchor = self.pendingDropUnsnap;
                    double grabRatio = self.grabRatioX;
                    CGFloat grabY = self.grabOffsetY;
                    CGPoint dropP = p;
                    self.pendingDropUnsnap = NO;
                    self.targetUnsnapSize = CGSizeZero;

                    uint64_t gen = self.dragSessionGen;
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                        if (self.dragSessionGen == gen && (NSEvent.pressedMouseButtons & 1) == 0) {
                            CGRect cur = CGRectZero;
                            if (RZWindowFrameGet(dropWin, &cur)) {
                                BOOL sizeMismatch = (fabs(cur.size.width - wantSize.width) > 4.0 ||
                                                     fabs(cur.size.height - wantSize.height) > 4.0);
                                if (needReanchor) {
                                    NSScreen *scr = RZScreenAtCG(dropP) ?: NSScreen.screens.firstObject;
                                    double minTopY = scr ? RZCGFromNS(scr.visibleFrame).origin.y : 0.0;
                                    CGRect dst = RZUnsnapRestoredFrame(wantSize, dropP, grabRatio, grabY, minTopY);
                                    dst.origin.y = cur.origin.y;
                                    RZSetWindowFrame(dropWin, dst);
                                    [RZWindowHistory.shared markUnsnappedForWindow:dropWin];
                                } else if (sizeMismatch) {
                                    RZSetWindowSize(dropWin, wantSize);
                                }
                            }
                        }
                        CFRelease(dropWin);
                    });
                } else {
                    self.pendingDropUnsnap = NO;
                    self.targetUnsnapSize = CGSizeZero;
                    [self dropWindowRef];
                }
            }
            break;
        }
        default:
            break;
    }
}

- (void)updateWithMouse:(CGPoint)p {
    BOOL active = self.dragging && self.triggerDown && self.window &&
                  (self.windowMoving || self.titleGrab);
    if (!active) {
        if (self.dragging && self.triggerDown && !self.loggedInactive) {
            self.loggedInactive = YES;
            RZLog(@"session not started: window=%d moving=%d titlebar=%d",
                  self.window != NULL, self.windowMoving, self.titleGrab);
        }
        if (self.overlayActive && !self.triggerDown) [self endSessionPlacing:NO];
        return;
    }
    BOOL wasActive = self.overlayActive;
    NSScreen *prevScreen = self.hovScreen;
    NSInteger prevIndex = self.hovIndex;

    NSScreen *screen = RZScreenAtCG(p);
    RZTemplate *screenT = [RZStore.shared activeForScreen:screen];
    if (!wasActive) {
        RZLog(@"trigger drag started: screen '%@' (%@) using template '%@' (%lu zones)",
              screen.localizedName ?: @"Display",
              (screen && [RZStore.shared isPortraitForScreen:screen]) ? @"Portrait" : @"Landscape",
              screenT.name, (unsigned long)screenT.zones.count);
        CGPoint zoomCentre;
        double zoomFactor;
        if (RZZoomParameters(&zoomCentre, &zoomFactor)) {
            RZLog(@"zoom: factor=%.2f centre=(%.0f,%.0f) pointer=(%.0f,%.0f)",
                  zoomFactor, zoomCentre.x, zoomCentre.y, p.x, p.y);
        }
        self.logHover = -2;
        [self clearSnap];
    }
    self.overlayActive = YES;
    NSInteger idx = -1;
    if (screen) idx = RZZoneIndexAtCG(p, screen, screenT.zones);
    self.hovScreen = screen;
    self.hovIndex = idx;

    if (idx != self.logHover) {
        self.logHover = idx;
        RZLog(@"hover: zone=%ld", (long)idx);
    }

    BOOL selectionChanged = NO;
    if (screen && idx >= 0) {
        NSNumber *sid = @([NSScreen.screens indexOfObject:screen]);
        if (self.selected.count && !self.selected[sid]) {
            [self.selected removeAllObjects];
            selectionChanged = YES;
            RZLog(@"selection reset: moved to screen %@", sid);
        }
        NSMutableIndexSet *set = self.selected[sid] ?: [NSMutableIndexSet indexSet];
        if (![set containsIndex:(NSUInteger)idx]) {
            RZLog(@"added: zone=%ld", (long)idx);
            [set addIndex:(NSUInteger)idx];
            self.selected[sid] = set;
            selectionChanged = YES;
        }
    }

    if (wasActive && !selectionChanged && screen == prevScreen && idx == prevIndex) {
        return;
    }

    NSDictionary *sel = [self.selected copy];
    NSInteger hi = self.hovIndex;
    NSScreen *hs = self.hovScreen;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self.overlayActive) return;
        // Zones inside the selection's union rect also light up even when not
        // selected: with an L-shaped pick, the user sees the real coverage before dropping.
        NSMutableDictionary *covered = [NSMutableDictionary dictionary];
        NSArray<NSScreen *> *screens = NSScreen.screens;
        NSRect uni = NSZeroRect;
        BOOL has = NO;
        // Zones are resolved per screen: a selection can span displays, and with a
        // portrait template assigned those displays no longer share a grid.
        for (NSNumber *sid in sel) {
            NSUInteger si = sid.unsignedIntegerValue;
            if (si >= screens.count) continue;
            NSArray *sz = [RZStore.shared activeForScreen:screens[si]].zones;
            NSIndexSet *set = sel[sid];
            for (NSUInteger i = set.firstIndex; i != NSNotFound; i = [set indexGreaterThanIndex:i]) {
                if (i >= sz.count) continue;
                NSRect r = RZZoneNSRect(sz[i], screens[si]);
                uni = has ? NSUnionRect(uni, r) : r;
                has = YES;
            }
        }
        if (has) {
            NSRect probe = NSInsetRect(uni, 3, 3);
            for (NSUInteger si = 0; si < screens.count; si++) {
                NSArray *sz = [RZStore.shared activeForScreen:screens[si]].zones;
                NSMutableIndexSet *cov = [NSMutableIndexSet indexSet];
                for (NSUInteger i = 0; i < sz.count; i++) {
                    NSRect inter = NSIntersectionRect(RZZoneNSRect(sz[i], screens[si]), probe);
                    if (inter.size.width > 4 && inter.size.height > 4) [cov addIndex:i];
                }
                if (cov.count) covered[@(si)] = cov;
            }
        }
        [RZOverlay.shared showZonesHoveredScreen:hs hovered:hi selected:sel covered:covered];
    });
}

// Edge/corner snapping: while dragging without the trigger key, resting the
// cursor at a screen edge shows the target footprint after a short dwell;
// dropping places the window. Corners: quarters · top: maximize · bottom:
// thirds (two-thirds between bands) · sides: halves.
- (void)updateSnapWithMouse:(CGPoint)p {
    BOOL eligible = self.dragging && self.window && !self.overlayActive && !self.triggerDown &&
                    !self.isResizing && self.windowMoving;
    if (!eligible) {
        if (self.snapActive || self.snapKind) [self clearSnap];
        return;
    }
    NSScreen *screen = RZScreenAtCG(p);
    if (!screen) { [self clearSnap]; return; }

    NSPoint ns = RZNSFromCG(p);
    RZTemplate *activeT = [RZStore.shared activeForScreen:screen];
    NSDictionary *snapCfg = [RZStore.shared snappingForScreen:screen];
    NSDictionary *res = RZSnapZoneForPointer(ns,
                                             screen.frame,
                                             screen.visibleFrame,
                                             [RZStore.shared isPortraitForScreen:screen],
                                             snapCfg,
                                             activeT.zones);
    if (!res) { [self clearSnap]; return; }

    NSDictionary *zone = res[@"zone"];
    NSString *kind = res[@"kind"];
    NSTimeInterval snapDelay = [RZStore.shared snapDelayForScreen:screen];

    if (![kind isEqualToString:self.snapKind]) {
        CGRect curSz = CGRectZero;
        if (!self.unsnapDone && RZWindowFrameGet(self.window, &curSz) &&
            (fabs(curSz.size.width - self.initialWindowRect.size.width) > 4.0 ||
             fabs(curSz.size.height - self.initialWindowRect.size.height) > 4.0)) {
            self.isResizing = YES;
            [self clearSnap];
            return;
        }
        self.snapKind = kind;
        self.snapSince = CFAbsoluteTimeGetCurrent();
        if (snapDelay > 0.001) {
            if (self.snapActive) {
                self.snapActive = NO;
                self.shownSnapRect = NSZeroRect;
                dispatch_async(dispatch_get_main_queue(), ^{ [RZFootprint.shared hide]; });
            }
            uint64_t gen = self.dragSessionGen;
            CFAbsoluteTime since = self.snapSince;
            NSString *expectedKind = [kind copy];
            int64_t delayNs = (int64_t)((snapDelay + 0.005) * NSEC_PER_SEC);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delayNs), dispatch_get_main_queue(), ^{
                if (self.dragSessionGen == gen && self.mouseDownFlag && self.dragging &&
                    !self.overlayActive && !self.triggerDown &&
                    [self.snapKind isEqualToString:expectedKind] &&
                    fabs(self.snapSince - since) < 0.0001) {
                    [self updateSnapWithMouse:self.lastPointer];
                }
            });
        }
    }
    if (snapDelay > 0.001) {
        if (CFAbsoluteTimeGetCurrent() - self.snapSince < snapDelay) return;
    }

    NSRect target = RZZoneNSRect(zone, screen);
    NSRect padded = RZPaddedNS(target);
    BOOL sameTarget = self.snapActive && NSEqualRects(padded, self.shownSnapRect);
    self.snapTarget = target;
    if (!self.snapActive) RZLog(@"edge snap: %@", kind);
    self.snapActive = YES;
    if (!sameTarget) {
        self.shownSnapRect = padded;
        dispatch_async(dispatch_get_main_queue(), ^{
            // Show the padded rect — the one -placeSnap will actually use. These two
            // disagreed: the preview drew the bare zone while placement applied the
            // gap, so the window always landed smaller than the shape shown.
            if (self.snapActive && NSEqualRects(self.shownSnapRect, padded)) {
                [RZFootprint.shared showRect:padded];
            }
        });
    }
}

- (void)clearSnap {
    self.snapKind = nil;
    self.snapActive = NO;
    self.shownSnapRect = NSZeroRect;
    dispatch_async(dispatch_get_main_queue(), ^{
        [RZFootprint.shared hide];
    });
}

- (void)placeSnap {
    AXUIElementRef win = self.window;
    self.window = NULL;
    NSRect target = self.snapTarget;
    self.snapKind = nil;
    self.snapActive = NO;
    self.shownSnapRect = NSZeroRect;
    uint64_t gen = self.dragSessionGen;
    CGRect targetCG = RZCGFromNS(RZPaddedNS(target));
    dispatch_async(dispatch_get_main_queue(), ^{
        [RZFootprint.shared hide];
        if (!win) return;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
            if (self.dragSessionGen == gen && (NSEvent.pressedMouseButtons & 1) == 0) {
                RZLog(@"edge snap placed: %@", NSStringFromRect(target));
                RZSnapWindowAndRecord(win, targetCG);
            }
            CFRelease(win);
        });
    });
}

- (void)endSessionPlacing:(BOOL)place {
    AXUIElementRef win = NULL;
    NSDictionary *sel = [self.selected copy];
    NSScreen *hs = self.hovScreen;
    NSInteger hi = self.hovIndex;

    if (place || !self.mouseDownFlag) {
        win = self.window; // transfer ownership to the block
        self.window = NULL;
        self.windowMoving = NO;
    } else {
        self.cancelSelection = sel;
        self.cancelHovScreen = hs;
        self.cancelHovIndex = hi;
        self.cancelGracePos = self.lastPointer;
        self.cancelGraceUntil = CFAbsoluteTimeGetCurrent() + 0.12;
    }

    uint64_t gen = self.dragSessionGen;
    dispatch_async(dispatch_get_main_queue(), ^{
        [RZOverlay.shared hide];
        if (!place || !win) {
            if (win) CFRelease(win);
            return;
        }
        NSArray<NSScreen *> *screens = NSScreen.screens;
        NSRect uni = NSZeroRect;
        BOOL has = NO;
        for (NSNumber *sid in sel) {
            NSUInteger si = sid.unsignedIntegerValue;
            if (si >= screens.count) continue;
            NSArray *sz = [RZStore.shared activeForScreen:screens[si]].zones;
            NSIndexSet *set = sel[sid];
            for (NSUInteger i = set.firstIndex; i != NSNotFound; i = [set indexGreaterThanIndex:i]) {
                if (i >= sz.count) continue;
                NSRect r = RZZoneNSRect(sz[i], screens[si]);
                uni = has ? NSUnionRect(uni, r) : r;
                has = YES;
            }
        }
        if (!has && hs) {
            NSArray *hz = [RZStore.shared activeForScreen:hs].zones;
            if (hi >= 0 && hi < (NSInteger)hz.count) {
                uni = RZZoneNSRect(hz[hi], hs);
                has = YES;
            }
        }
        RZLog(@"dropped: place=%d selection=%@ target=%@", has,
              sel.count ? sel : @"(hover)", has ? NSStringFromRect(uni) : @"-");
        if (!has) {
            CFRelease(win);
            return;
        }
        CGRect targetCG = RZCGFromNS(RZPaddedNS(uni));
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
            if (self.dragSessionGen == gen && (NSEvent.pressedMouseButtons & 1) == 0) {
                RZSnapWindowAndRecord(win, targetCG);
            }
            CFRelease(win);
        });
    });
}

@end

static CGEventRef RZTapCB(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *refcon) {
    RZDrag *drag = (__bridge RZDrag *)refcon;
    [drag handleType:type event:event];
    return event;
}

#pragma mark - Shortcuts

// Actions: order is used in the UI and in hotkey ids.
static NSArray<NSArray *> *RZActions(void) {
    return @[
        @[@"maximize",  @"Maximize (fill visible area)"],
        @[@"almostMax", @"Almost maximize (~90%, centered)"],
        @[@"restore",   @"Restore (previous size / position)"],
        @[@"displayNext", @"Move to next display"],
        @[@"grid21", @"Half cell (2×1)"],
        @[@"grid31", @"Third cell (3×1)"],
        @[@"twoThirds", @"Two thirds (⅔ width)"],
        @[@"cornerHop", @"Corner hop (grow, shrink, next corner)"],
        @[@"grid41", @"Quarter column (4×1)"],
        @[@"grid14", @"Quarter row (1×4)"],
        @[@"grid22", @"Quarter cell (2×2)"],
        @[@"grid24", @"Eighth cell (2×4)"],
        @[@"grid32", @"Sixth cell (3×2)"],
        @[@"grid42", @"Eighth cell (4×2)"],
    ];
}

static NSString *RZKeyName(int keyCode) {
    static NSDictionary *names;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        names = @{@0: @"A", @1: @"S", @2: @"D", @3: @"F", @4: @"H", @5: @"G", @6: @"Z",
                  @7: @"X", @8: @"C", @9: @"V", @11: @"B", @12: @"Q", @13: @"W", @14: @"E",
                  @15: @"R", @16: @"Y", @17: @"T", @18: @"1", @19: @"2", @20: @"3", @21: @"4",
                  @22: @"6", @23: @"5", @24: @"=", @25: @"9", @26: @"7", @27: @"-", @28: @"8",
                  @29: @"0", @30: @"]", @31: @"O", @32: @"U", @33: @"[", @34: @"I", @35: @"P",
                  @36: @"↩", @37: @"L", @38: @"J", @39: @"'", @40: @"K", @41: @";", @42: @"\\",
                  @43: @",", @44: @"/", @45: @"N", @46: @"M", @47: @".", @48: @"⇥", @49: @"Space",
                  @50: @"`", @51: @"⌫", @53: @"⎋", @96: @"F5", @97: @"F6", @98: @"F7", @99: @"F3",
                  @100: @"F8", @101: @"F9", @103: @"F11", @109: @"F10", @111: @"F12",
                  @115: @"Home", @116: @"PgUp", @117: @"⌦", @118: @"F4", @119: @"End",
                  @120: @"F2", @121: @"PgDn", @122: @"F1", @123: @"←", @124: @"→",
                  @125: @"↓", @126: @"↑"};
    });
    return names[@(keyCode)] ?: [NSString stringWithFormat:@"key %d", keyCode];
}

static NSString *RZComboName(NSDictionary *combo) {
    if (!combo) return @"—";
    NSUInteger m = [combo[@"mods"] unsignedIntegerValue];
    NSMutableString *s = [NSMutableString string];
    if (m & NSEventModifierFlagControl)  [s appendString:@"⌃"];
    if (m & NSEventModifierFlagOption)   [s appendString:@"⌥"];
    if (m & NSEventModifierFlagShift)    [s appendString:@"⇧"];
    if (m & NSEventModifierFlagCommand)  [s appendString:@"⌘"];
    [s appendString:RZKeyName([combo[@"key"] intValue])];
    return s;
}

static UInt32 RZCarbonMods(NSUInteger nsMods) {
    UInt32 m = 0;
    if (nsMods & NSEventModifierFlagCommand) m |= cmdKey;
    if (nsMods & NSEventModifierFlagShift)   m |= shiftKey;
    if (nsMods & NSEventModifierFlagOption)  m |= optionKey;
    if (nsMods & NSEventModifierFlagControl) m |= controlKey;
    return m;
}

@interface RZHotkeys : NSObject
@property (nonatomic, strong) NSMutableArray *refs; // NSValue<EventHotKeyRef>
@property (nonatomic) AXUIElementRef lastWin;       // cycle memory (retained)
@property (nonatomic) NSInteger lastIndex;
@property (nonatomic, copy) NSString *lastAction;   // which cycle owns the memory (template/gridNN)
+ (instancetype)shared;
- (void)reload;
- (void)resetCycle;
@end

static OSStatus RZHotKeyHandler(EventHandlerCallRef next, EventRef event, void *userData);

@implementation RZHotkeys

+ (instancetype)shared {
    static RZHotkeys *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [RZHotkeys new];
        s.refs = [NSMutableArray array];
        s.lastIndex = -1;
        EventTypeSpec spec = {kEventClassKeyboard, kEventHotKeyPressed};
        InstallEventHandler(GetEventDispatcherTarget(), RZHotKeyHandler, 1, &spec, NULL, NULL);
    });
    return s;
}

- (void)reload {
    for (NSValue *v in self.refs) UnregisterEventHotKey(v.pointerValue);
    [self.refs removeAllObjects];

    NSArray *actions = RZActions();
    for (NSUInteger i = 0; i < actions.count; i++) {
        NSDictionary *combo = RZStore.shared.shortcuts[actions[i][0]];
        if (!combo) continue;
        EventHotKeyID hkid = {'RZHK', (UInt32)i};
        EventHotKeyRef ref = NULL;
        OSStatus st = RegisterEventHotKey([combo[@"key"] unsignedIntValue],
                                          RZCarbonMods([combo[@"mods"] unsignedIntegerValue]),
                                          hkid, GetEventDispatcherTarget(), 0, &ref);
        if (st == noErr && ref) [self.refs addObject:[NSValue valueWithPointer:ref]];
    }
}

- (void)resetCycle {
    if (self.lastWin) { CFRelease(self.lastWin); self.lastWin = NULL; }
    self.lastIndex = -1;
    self.lastAction = nil;
}

// Focused window of the frontmost app; returned retained.
- (AXUIElementRef)focusedWindow {
    NSRunningApplication *app = NSWorkspace.sharedWorkspace.frontmostApplication;
    if (!app) return NULL;
    AXUIElementRef appEl = AXUIElementCreateApplication(app.processIdentifier);
    if (!appEl) return NULL;
    AXUIElementSetMessagingTimeout(appEl, 0.5f);
    CFTypeRef win = NULL;
    AXUIElementCopyAttributeValue(appEl, CFSTR("AXFocusedWindow"), &win);
    CFRelease(appEl);
    if (win) AXUIElementSetMessagingTimeout((AXUIElementRef)win, 0.5f);
    return (AXUIElementRef)win;
}

// Screen containing the window (by its center); falls back to the primary screen.
- (NSScreen *)screenOf:(AXUIElementRef)win {
    CGPoint pos;
    CFTypeRef szRef = NULL;
    CGSize size = CGSizeZero;
    if (RZWindowPos(win, &pos) &&
        AXUIElementCopyAttributeValue(win, CFSTR("AXSize"), &szRef) == kAXErrorSuccess && szRef) {
        AXValueGetValue((AXValueRef)szRef, kAXValueTypeCGSize, &size);
        CFRelease(szRef);
        CGPoint center = CGPointMake(pos.x + size.width / 2, pos.y + size.height / 2);
        NSScreen *s = RZScreenAtCG(center);
        if (s) return s;
    }
    return NSScreen.screens.firstObject;
}

// Cycle within the given zone list: pressing again with the same window and the
// same scope advances to the next cell; a scope change restarts the cycle.
- (void)cycleWindow:(AXUIElementRef)win zones:(NSArray *)zones scope:(NSString *)scope forward:(BOOL)fwd {
    NSInteger n = (NSInteger)zones.count;
    if (n == 0) return;
    BOOL same = self.lastWin && CFEqual(self.lastWin, win) &&
                [scope isEqualToString:self.lastAction ?: @""];
    NSInteger idx = (same && self.lastIndex >= 0) ? (self.lastIndex + (fwd ? 1 : -1) + n) % n
                                                  : (fwd ? 0 : n - 1);
    NSScreen *screen = [self screenOf:win];
    CGRect targetCG = RZCGFromNS(RZPaddedNS(RZZoneNSRect(zones[idx], screen)));
    RZSnapWindowAndRecord(win, targetCG);
    if (self.lastWin) CFRelease(self.lastWin);
    self.lastWin = (AXUIElementRef)CFRetain(win);
    self.lastIndex = idx;
    self.lastAction = scope;
}

- (void)perform:(NSString *)actionID {
    AXUIElementRef win = [self focusedWindow];
    if (!win) return;

    if ([actionID isEqualToString:@"maximize"]) {
        NSScreen *screen = [self screenOf:win];
        CGRect targetCG = RZCGFromNS(RZPaddedNS(screen.visibleFrame));
        RZSnapWindowAndRecord(win, targetCG);
        [self resetCycle];
    } else if ([actionID isEqualToString:@"restore"]) {
        RZWindowRecord *rec = [RZWindowHistory.shared recordForWindow:win];
        if (rec && rec.restoreRect.size.width >= 50 && rec.restoreRect.size.height >= 50) {
            CGRect dst = rec.restoreRect;
            CGPoint mid = CGPointMake(CGRectGetMidX(dst), CGRectGetMidY(dst));
            if (!RZScreenAtCG(mid)) {
                NSScreen *fallback = [self screenOf:win] ?: NSScreen.screens.firstObject;
                if (fallback) {
                    CGRect vf = RZCGFromNS(fallback.visibleFrame);
                    dst.size.width = MIN(dst.size.width, vf.size.width);
                    dst.size.height = MIN(dst.size.height, vf.size.height);
                    dst.origin.x = MAX(vf.origin.x, MIN(dst.origin.x, CGRectGetMaxX(vf) - dst.size.width));
                    dst.origin.y = MAX(vf.origin.y, MIN(dst.origin.y, CGRectGetMaxY(vf) - dst.size.height));
                }
            }
            RZSetWindowFrame(win, dst);
            [RZWindowHistory.shared removeRecordForWindow:win];
            [self resetCycle];
        }
    } else if ([actionID isEqualToString:@"displayNext"]) {
        // Move the window to the next display, preserving its relative position
        NSArray<NSScreen *> *screens = NSScreen.screens;
        CGRect wf;
        if (screens.count > 1 && RZWindowFrameGet(win, &wf)) {
            NSScreen *cur = [self screenOf:win];
            NSUInteger ci = [screens indexOfObject:cur];
            NSScreen *next = screens[(ci + 1) % screens.count];
            CGRect cvf = RZCGFromNS(cur.visibleFrame);
            CGRect nvf = RZCGFromNS(next.visibleFrame);
            if (cvf.size.width > 0 && cvf.size.height > 0) {
                double rx = (wf.origin.x - cvf.origin.x) / cvf.size.width;
                double ry = (wf.origin.y - cvf.origin.y) / cvf.size.height;
                double rw = MIN(1.0, wf.size.width / cvf.size.width);
                double rh = MIN(1.0, wf.size.height / cvf.size.height);
                CGRect dst = CGRectMake(nvf.origin.x + rx * nvf.size.width,
                                        nvf.origin.y + ry * nvf.size.height,
                                        rw * nvf.size.width, rh * nvf.size.height);
                RZSetWindowFrame(win, dst);
                CGRect actualNext = CGRectZero;
                if (RZWindowFrameGet(win, &actualNext) &&
                    actualNext.size.width <= nvf.size.width &&
                    actualNext.size.height <= nvf.size.height) {
                    CGFloat clampedX = MIN(MAX(actualNext.origin.x, nvf.origin.x),
                                           CGRectGetMaxX(nvf) - actualNext.size.width);
                    CGFloat clampedY = MIN(MAX(actualNext.origin.y, nvf.origin.y),
                                           CGRectGetMaxY(nvf) - actualNext.size.height);
                    if (fabs(clampedX - actualNext.origin.x) > 1.5 ||
                        fabs(clampedY - actualNext.origin.y) > 1.5) {
                        RZSetWindowPosition(win, CGPointMake(clampedX, clampedY));
                    }
                }
                [RZWindowHistory.shared markUnsnappedForWindow:win];
            }
        }
        [self resetCycle];
    } else if ([actionID isEqualToString:@"almostMax"]) {
        // Almost maximize: ~90% of the visible area, centered
        NSScreen *screen = [self screenOf:win];
        NSRect vf = screen.visibleFrame;
        CGRect targetCG = RZCGFromNS(NSInsetRect(vf, vf.size.width * 0.05, vf.size.height * 0.05));
        RZSnapWindowAndRecord(win, targetCG);
        [self resetCycle];
    } else if ([actionID isEqualToString:@"cycleNext"] || [actionID isEqualToString:@"cyclePrev"]) {
        [self cycleWindow:win zones:[RZStore.shared activeForScreen:[self screenOf:win]].zones
                    scope:@"template" forward:[actionID isEqualToString:@"cycleNext"]];
    } else if ([actionID isEqualToString:@"twoThirds"]) {
        // ⅔ width, full height: cycles between left ⅔ and right ⅔
        NSArray *cells = @[RZZone(0, 0, 2.0 / 3, 1), RZZone(1.0 / 3, 0, 2.0 / 3, 1)];
        [self cycleWindow:win zones:cells scope:actionID forward:YES];
    } else if ([actionID isEqualToString:@"cornerHop"]) {
        // Corner hop, small to large: sixth (⅓×½) → quarter (½×½) → ⅔×½ →
        // 6 boxes of a 4×3 layout (¾×⅔); then the next corner (TL → TR → BL → BR).
        static NSArray *cells;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            double sizes[4][2] = {{1.0 / 3, .5}, {.5, .5}, {2.0 / 3, .5}, {3.0 / 4, 2.0 / 3}};
            int corners[4][2] = {{0, 0}, {1, 0}, {0, 1}, {1, 1}}; // (isRight, isBottom)
            NSMutableArray *a = [NSMutableArray array];
            for (int c = 0; c < 4; c++) {
                for (int s = 0; s < 4; s++) {
                    double w = sizes[s][0], h = sizes[s][1];
                    [a addObject:RZZone(corners[c][0] ? 1 - w : 0,
                                        corners[c][1] ? 1 - h : 0, w, h)];
                }
            }
            cells = a;
        });
        [self cycleWindow:win zones:cells scope:actionID forward:YES];
    } else if ([actionID hasPrefix:@"grid"] && actionID.length == 6) {
        // Fixed matrix cells (template-independent): each press moves to the next cell
        NSInteger cols = [[actionID substringWithRange:NSMakeRange(4, 1)] integerValue];
        NSInteger rows = [[actionID substringWithRange:NSMakeRange(5, 1)] integerValue];
        if (cols >= 1 && rows >= 1) {
            NSMutableArray *cells = [NSMutableArray array];
            for (NSInteger r = 0; r < rows; r++) {
                for (NSInteger col = 0; col < cols; col++) {
                    [cells addObject:RZZone((double)col / cols, (double)r / rows,
                                            1.0 / cols, 1.0 / rows)];
                }
            }
            [self cycleWindow:win zones:cells scope:actionID forward:YES];
        }
    } else if ([actionID hasPrefix:@"zone"]) {
        NSInteger idx = [[actionID substringFromIndex:4] integerValue] - 1;
        NSArray *zones = [RZStore.shared activeForScreen:[self screenOf:win]].zones;
        if (idx >= 0 && idx < (NSInteger)zones.count) {
            NSScreen *screen = [self screenOf:win];
            CGRect targetCG = RZCGFromNS(RZPaddedNS(RZZoneNSRect(zones[idx], screen)));
            RZSnapWindowAndRecord(win, targetCG);
            if (self.lastWin) CFRelease(self.lastWin);
            self.lastWin = (AXUIElementRef)CFRetain(win);
            self.lastIndex = idx;
            self.lastAction = @"template";
        }
    }
    CFRelease(win);
}

@end

static OSStatus RZHotKeyHandler(EventHandlerCallRef next, EventRef event, void *userData) {
    EventHotKeyID hkid;
    if (GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID, NULL,
                          sizeof(hkid), NULL, &hkid) != noErr || hkid.signature != 'RZHK')
        return eventNotHandledErr;
    NSArray *actions = RZActions();
    if (hkid.id < actions.count) {
        [RZHotkeys.shared perform:actions[hkid.id][0]];
    }
    return noErr;
}

#pragma mark - Flipped container view

@interface RZFlippedView : NSView
@end

@implementation RZFlippedView
- (BOOL)isFlipped { return YES; }
@end

#pragma mark - Template editor

@interface RZEditorCanvas : NSView
@property (nonatomic, strong) NSMutableArray<NSMutableDictionary *> *zones;
@property (nonatomic) NSInteger selectedZone;
@property (nonatomic) int mode; // 0 none, 1 move, 2 resize
@property (nonatomic) int rdx, rdy; // resize direction: -1 left/top, 1 right/bottom
@property (nonatomic) NSPoint dragStart;
@property (nonatomic, strong) NSDictionary *zoneStart;
@property (nonatomic, copy) void (^onChange)(void);
@end

@implementation RZEditorCanvas

- (BOOL)isFlipped { return YES; } // top-left origin: matches the zone model
- (BOOL)acceptsFirstResponder { return YES; }

- (NSRect)rectOf:(NSDictionary *)z {
    NSSize s = self.bounds.size;
    return NSMakeRect([z[@"x"] doubleValue] * s.width, [z[@"y"] doubleValue] * s.height,
                      [z[@"w"] doubleValue] * s.width, [z[@"h"] doubleValue] * s.height);
}

- (void)drawRect:(NSRect)dirtyRect {
    [NSColor.windowBackgroundColor setFill];
    NSRectFill(self.bounds);
    [NSColor.separatorColor setStroke];
    [[NSBezierPath bezierPathWithRect:NSInsetRect(self.bounds, .5, .5)] stroke];

    NSColor *accent = NSColor.controlAccentColor;
    for (NSUInteger i = 0; i < self.zones.count; i++) {
        NSRect r = NSInsetRect([self rectOf:self.zones[i]], 2, 2);
        NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:r xRadius:6 yRadius:6];
        BOOL sel = (NSInteger)i == self.selectedZone;
        [(sel ? [accent colorWithAlphaComponent:0.38] : [accent colorWithAlphaComponent:0.16]) setFill];
        [path fill];
        [(sel ? accent : [accent colorWithAlphaComponent:0.5]) setStroke];
        path.lineWidth = sel ? 2.5 : 1.5;
        [path stroke];

        NSString *label = [NSString stringWithFormat:@"%lu", i + 1];
        NSDictionary *attrs = @{NSFontAttributeName: [NSFont boldSystemFontOfSize:18],
                                NSForegroundColorAttributeName: [NSColor.labelColor colorWithAlphaComponent:0.6]};
        NSSize ls = [label sizeWithAttributes:attrs];
        [label drawAtPoint:NSMakePoint(NSMidX(r) - ls.width / 2, NSMidY(r) - ls.height / 2)
            withAttributes:attrs];
    }
}

- (void)mouseDown:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    self.dragStart = p;
    CGFloat margin = 8;

    // Hit-test the selected zone first, then the rest in order
    NSMutableArray *order = [NSMutableArray array];
    if (self.selectedZone >= 0 && self.selectedZone < (NSInteger)self.zones.count)
        [order addObject:@(self.selectedZone)];
    for (NSUInteger i = 0; i < self.zones.count; i++)
        if ((NSInteger)i != self.selectedZone) [order addObject:@(i)];

    for (NSNumber *ni in order) {
        NSUInteger i = ni.unsignedIntegerValue;
        NSRect r = [self rectOf:self.zones[i]];
        if (!NSPointInRect(p, NSInsetRect(r, -margin, -margin))) continue;
        self.selectedZone = (NSInteger)i;
        self.zoneStart = [self.zones[i] copy];
        NSRect inner = NSInsetRect(r, margin, margin);
        if (NSPointInRect(p, inner)) {
            self.mode = 1;
        } else {
            self.mode = 2;
            self.rdx = p.x < NSMinX(inner) ? -1 : (p.x > NSMaxX(inner) ? 1 : 0);
            self.rdy = p.y < NSMinY(inner) ? -1 : (p.y > NSMaxY(inner) ? 1 : 0);
        }
        self.needsDisplay = YES;
        return;
    }
    self.selectedZone = -1;
    self.mode = 0;
    self.needsDisplay = YES;
}


- (void)mouseDragged:(NSEvent *)event {
    if (self.selectedZone < 0 || self.selectedZone >= (NSInteger)self.zones.count || self.mode == 0) return;
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    double ddx = (p.x - self.dragStart.x) / self.bounds.size.width;
    double ddy = (p.y - self.dragStart.y) / self.bounds.size.height;
    double sx = [self.zoneStart[@"x"] doubleValue], sy = [self.zoneStart[@"y"] doubleValue];
    double sw = [self.zoneStart[@"w"] doubleValue], sh = [self.zoneStart[@"h"] doubleValue];
    double minS = 0.05;
    double x = sx, y = sy, w = sw, h = sh;

    if (self.mode == 1) {
        x = MIN(MAX(0, sx + ddx), 1 - w);
        y = MIN(MAX(0, sy + ddy), 1 - h);
    } else {
        if (self.rdx == -1) {
            double nx = MIN(MAX(0, sx + ddx), sx + sw - minS);
            w = sw + (sx - nx);
            x = nx;
        } else if (self.rdx == 1) {
            w = MIN(MAX(minS, sw + ddx), 1 - sx);
        }
        if (self.rdy == -1) {
            double ny = MIN(MAX(0, sy + ddy), sy + sh - minS);
            h = sh + (sy - ny);
            y = ny;
        } else if (self.rdy == 1) {
            h = MIN(MAX(minS, sh + ddy), 1 - sy);
        }
    }
    NSMutableDictionary *z = self.zones[self.selectedZone];
    z[@"x"] = @(RZSnap(x));
    z[@"y"] = @(RZSnap(y));
    z[@"w"] = @(RZSnap(w));
    z[@"h"] = @(RZSnap(h));
    self.needsDisplay = YES;
}

- (void)mouseUp:(NSEvent *)event {
    if (self.mode != 0 && self.onChange) self.onChange();
    self.mode = 0;
}

- (void)keyDown:(NSEvent *)event {
    if (event.keyCode == 51 && self.selectedZone >= 0 &&
        self.selectedZone < (NSInteger)self.zones.count) { // delete
        [self.zones removeObjectAtIndex:self.selectedZone];
        self.selectedZone = self.zones.count ? 0 : -1;
        self.needsDisplay = YES;
        if (self.onChange) self.onChange();
        return;
    }
    [super keyDown:event];
}

@end

@class RZApp;
static RZApp *gApp;

@interface RZMonitorsUI : NSObject
+ (instancetype)shared;
- (NSView *)viewRefreshed;
- (void)refresh;
- (void)selectDisplayID:(NSString *)dID;
@end

@interface RZGeneralUI : NSObject
+ (instancetype)shared;
- (NSView *)viewRefreshed;
- (void)refresh;
@end

@interface RZSettings : NSObject
+ (instancetype)shared;
- (void)open;
- (void)openToTab:(NSString *)tabID;
@end

@interface RZEditor : NSObject
@property (nonatomic, strong) NSView *view;
@property (nonatomic, strong) RZEditorCanvas *canvas;
@property (nonatomic, strong) NSPopUpButton *popup;
@property (nonatomic, strong) NSTextField *nameField;
@property (nonatomic, strong) NSTextField *colsField;
@property (nonatomic, strong) NSTextField *rowsField;
@property (nonatomic, strong) NSTextField *gapField;
@property (nonatomic, strong) NSPopUpButton *usePopup;
@property (nonatomic, strong) NSButton *saveButton;
@property (nonatomic, strong) RZTemplate *editing;
@property (nonatomic, strong) NSPopUpButton *triggerPopup;
@property (nonatomic, strong) NSButton *chooseKeyButton;
@property (nonatomic, strong) id keyMonitor;
+ (instancetype)shared;
- (NSView *)viewRefreshed;
- (void)cancelRecording;
@end

@interface RZApp : NSObject <NSApplicationDelegate>
@property (nonatomic, strong) NSStatusItem *statusItem;
@property (nonatomic, strong) NSTimer *permissionTimer;
- (void)rebuildMenu;
@end

static NSMenuItem *RZPopUpAddItem(NSPopUpButton *popup, NSString *title, id representedObject) {
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:(title ?: @"") action:nil keyEquivalent:@""];
    item.representedObject = representedObject;
    [popup.menu addItem:item];
    return item;
}

@implementation RZEditor

+ (instancetype)shared {
    static RZEditor *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [RZEditor new]; });
    return s;
}

- (NSButton *)button:(NSString *)title action:(SEL)sel {
    NSButton *b = [NSButton buttonWithTitle:title target:self action:sel];
    b.bezelStyle = NSBezelStyleRounded;
    return b;
}

- (NSView *)viewRefreshed {
    if (!self.view) [self build];
    self.editing = RZStore.shared.active;
    [self reloadPopup];
    [self loadEditing];
    // The gap is global, not part of a template, so it is filled here rather than in
    // loadEditing: reloading it on every template action wiped a value being typed.
    self.gapField.integerValue = RZStore.shared.gap;
    [self refreshTriggerControls];
    return self.view;
}

- (void)build {
    // Window height is computed cleanly while capping the grid canvas so all Settings tabs
    // share one balanced size without blank gaps beneath shorter tabs.
    CGFloat W0 = 920, pad0 = 22;
    NSSize vfs = NSScreen.screens.firstObject.visibleFrame.size;
    CGFloat maxCanvasH = 376;
    CGFloat cw0 = MIN(W0 - 2 * pad0, floor(maxCanvasH * (vfs.width / MAX(vfs.height, 1))));
    CGFloat ch0 = floor(cw0 * (vfs.height / MAX(vfs.width, 1)));
    CGFloat frameH = MAX(560, ch0 + 184);
    NSRect frame = NSMakeRect(0, 0, W0, frameH);
    NSView *c = [[RZFlippedView alloc] initWithFrame:frame];
    c.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;

    CGFloat W = frame.size.width, pad = pad0;

    CGFloat y = 12;
    NSTextField *trigDesc = [NSTextField labelWithString:@"Zone Grids (Optional): Hold a modifier key while dragging to reveal and sweep across this grid."];
    trigDesc.font = [NSFont systemFontOfSize:11];
    trigDesc.textColor = NSColor.secondaryLabelColor;
    trigDesc.frame = NSMakeRect(pad, y, W - 2 * pad, 16);
    [c addSubview:trigDesc];
    y += 18;

    NSTextField *trigLabel = [NSTextField labelWithString:@"Trigger Key:"];
    trigLabel.font = [NSFont boldSystemFontOfSize:12];
    trigLabel.frame = NSMakeRect(pad, y + 2, 85, 20);
    [c addSubview:trigLabel];

    self.triggerPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(pad + 85, y, 164, 26) pullsDown:NO];
    [self.triggerPopup addItemsWithTitles:@[@"⌘ Command", @"⌥ Option", @"⌃ Control", @"🌐 fn (Globe)", @"Custom key…", @"Disabled (Off)"]];
    self.triggerPopup.target = self;
    self.triggerPopup.action = @selector(triggerPopupChanged:);
    [c addSubview:self.triggerPopup];

    self.chooseKeyButton = [NSButton buttonWithTitle:@"Choose Key" target:self action:@selector(recordCustomKey:)];
    self.chooseKeyButton.bezelStyle = NSBezelStyleRounded;
    self.chooseKeyButton.frame = NSMakeRect(pad + 256, y - 1, 100, 26);
    self.chooseKeyButton.hidden = YES;
    [c addSubview:self.chooseKeyButton];

    y += 32;

    self.popup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(pad, y, 180, 26) pullsDown:NO];
    self.popup.target = self;
    self.popup.action = @selector(templatePicked);
    [c addSubview:self.popup];

    self.nameField = [[NSTextField alloc] initWithFrame:NSMakeRect(pad + 188, y + 1, 180, 24)];
    self.nameField.placeholderString = @"Template name";
    [c addSubview:self.nameField];

    CGFloat bx = pad + 376;
    for (NSArray *def in @[@[@"New Template", NSStringFromSelector(@selector(newTemplate))],
                           @[@"Duplicate", NSStringFromSelector(@selector(copyTemplate))],
                           @[@"Delete Template", NSStringFromSelector(@selector(deleteTemplate))]]) {
        NSButton *b = [self button:def[0] action:NSSelectorFromString(def[1])];
        [b sizeToFit];
        NSRect bf = b.frame;
        bf.origin = NSMakePoint(bx, y - 1);
        b.frame = bf;
        [c addSubview:b];
        bx += bf.size.width + 6;
    }

    // Canvas: aspect ratio of the main screen, centered at balanced max height
    CGFloat cw = cw0;
    CGFloat ch = ch0;
    CGFloat cx = floor((W - cw) / 2.0);
    self.canvas = [[RZEditorCanvas alloc] initWithFrame:NSMakeRect(cx, y + 36, cw, ch)];
    self.canvas.zones = [NSMutableArray array];
    self.canvas.selectedZone = -1;
    [c addSubview:self.canvas];

    CGFloat by = y + 36 + ch + 12;
    CGFloat bx2 = pad;
    for (NSArray *def in @[@[@"+ Zone", NSStringFromSelector(@selector(addZone))],
                           @[@"Delete Zone", NSStringFromSelector(@selector(removeZone))]]) {
        NSButton *b = [self button:def[0] action:NSSelectorFromString(def[1])];
        [b sizeToFit];
        NSRect bf = b.frame;
        bf.origin = NSMakePoint(bx2, by);
        b.frame = bf;
        [c addSubview:b];
        bx2 += bf.size.width + 8;
    }

    // Grid definition: enter columns × rows, build an evenly divided grid
    bx2 += 10;
    NSTextField *colLabel = [NSTextField labelWithString:@"Cols"];
    colLabel.frame = NSMakeRect(bx2, by + 5, 42, 18);
    [c addSubview:colLabel];
    bx2 += 44;
    self.colsField = [[NSTextField alloc] initWithFrame:NSMakeRect(bx2, by + 1, 34, 24)];
    self.colsField.stringValue = @"3";
    [c addSubview:self.colsField];
    bx2 += 40;
    NSTextField *rowLabel = [NSTextField labelWithString:@"Rows"];
    rowLabel.frame = NSMakeRect(bx2, by + 5, 36, 18);
    [c addSubview:rowLabel];
    bx2 += 38;
    self.rowsField = [[NSTextField alloc] initWithFrame:NSMakeRect(bx2, by + 1, 34, 24)];
    self.rowsField.stringValue = @"2";
    [c addSubview:self.rowsField];
    bx2 += 42;
    NSButton *gridBtn = [self button:@"Apply Grid" action:@selector(applyGrid)];
    [gridBtn sizeToFit];
    NSRect gf = gridBtn.frame;
    gf.origin = NSMakePoint(bx2, by);
    gridBtn.frame = gf;
    [c addSubview:gridBtn];
    bx2 += gf.size.width + 14;

    NSButton *saveBtn = [self button:@"Save & Use" action:@selector(saveTemplate)];
    saveBtn.keyEquivalent = @"\r";
    [saveBtn sizeToFit];
    NSRect sf = saveBtn.frame;
    sf.origin = NSMakePoint(bx2, by);
    saveBtn.frame = sf;
    [c addSubview:saveBtn];
    self.saveButton = saveBtn;
    bx2 += sf.size.width + 6;

    // Which displays this template applies to: orientation defaults or specific monitor overrides.
    self.usePopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(bx2, by, 150, 26) pullsDown:NO];
    [self.usePopup addItemsWithTitles:@[@"All displays", @"Landscape default", @"Portrait default"]];
    self.usePopup.toolTip = @"Which displays this template is used on when a window is dropped.";
    [c addSubview:self.usePopup];
    bx2 += 156;

    NSTextField *gapLabel = [NSTextField labelWithString:@"Gap"];
    gapLabel.frame = NSMakeRect(bx2, by + 5, 46, 18);
    [c addSubview:gapLabel];
    bx2 += 48;
    self.gapField = [[NSTextField alloc] initWithFrame:NSMakeRect(bx2, by + 1, 36, 24)];
    self.gapField.target = self;
    self.gapField.action = @selector(gapChanged);
    // A field built in code only fires its action on Return, and Return here belongs to
    // the default "Save & Use" button; nib-built fields also fire when editing ends. Ask
    // for that, then every way out of the field (click elsewhere, Save & Use, closing or
    // leaving the window) commits the typed value (gotcha 7).
    ((NSTextFieldCell *)self.gapField.cell).sendsActionOnEndEditing = YES;
    [c addSubview:self.gapField];
    bx2 += 40;
    NSTextField *pxLabel = [NSTextField labelWithString:@"px"];
    pxLabel.frame = NSMakeRect(bx2, by + 5, 22, 18);
    [c addSubview:pxLabel];

    __weak typeof(self) ws = self;
    self.canvas.onChange = ^{ [ws markDirty]; };

    NSTextField *help = [NSTextField wrappingLabelWithString:
        @"Drag zone: move · drag edge/corner: resize · click: select · delete key: remove zone. "
        @"Saving makes the template active; hold the trigger key while dragging a window to show zones. Sweep across zones to select several — release the key before dropping to cancel."];
    help.frame = NSMakeRect(pad, by + 34, W - 2 * pad, 36);
    help.font = [NSFont systemFontOfSize:11];
    help.textColor = NSColor.secondaryLabelColor;
    [c addSubview:help];

    self.view = c;
}

- (void)reloadPopup {
    [self.popup removeAllItems];
    NSInteger sel = 0, i = 0;
    for (RZTemplate *t in RZStore.shared.templates) {
        BOOL isActive = [t.uuid isEqualToString:RZStore.shared.activeUUID];
        // NSPopUpButton dedupes equal titles; add menu items directly to keep indexes stable
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:isActive ? [t.name stringByAppendingString:@"  ✓"] : t.name
                                                      action:nil keyEquivalent:@""];
        [self.popup.menu addItem:item];
        if ([t.uuid isEqualToString:self.editing.uuid]) sel = i;
        i++;
    }
    [self.popup selectItemAtIndex:sel];
}

- (void)loadEditing {
    self.nameField.stringValue = self.editing.name;
    self.canvas.zones = RZCopyZones(self.editing.zones);
    self.canvas.selectedZone = self.canvas.zones.count ? 0 : -1;
    self.canvas.needsDisplay = YES;
    [self clearDirty];
    [self syncUsePopup];
}

- (void)syncUsePopup {
    [self.usePopup removeAllItems];
    RZPopUpAddItem(self.usePopup, @"All displays", @"all");
    RZPopUpAddItem(self.usePopup, @"Landscape default", @"landscape");
    RZPopUpAddItem(self.usePopup, @"Portrait default", @"portrait");
    NSArray<NSScreen *> *screens = NSScreen.screens;
    if (screens.count > 0) {
        [self.usePopup.menu addItem:NSMenuItem.separatorItem];
        for (NSUInteger i = 0; i < screens.count; i++) {
            NSString *title = [NSString stringWithFormat:@"%@ only", RZDisplayNameForScreen(screens[i], i)];
            RZPopUpAddItem(self.usePopup, title, RZDisplayIDForScreen(screens[i]));
        }
    }
    NSString *uuid = self.editing.uuid;
    for (NSUInteger i = 0; i < screens.count; i++) {
        NSString *dID = RZDisplayIDForScreen(screens[i]);
        if ([[RZStore.shared customTemplateUUIDForDisplayID:dID] isEqualToString:uuid]) {
            [self.usePopup selectItemAtIndex:(NSInteger)(4 + i)];
            return;
        }
    }
    BOOL isLandscape = [RZStore.shared.activeUUID isEqualToString:uuid];
    BOOL isPortrait  = [RZStore.shared.activePortraitUUID isEqualToString:uuid];
    NSInteger idx = 0;
    if (isPortrait && !isLandscape)      idx = 2;
    else if (isLandscape && RZStore.shared.activePortraitUUID) idx = 1;
    [self.usePopup selectItemAtIndex:idx];
}

- (void)refreshIfLoaded {
    if (self.view) [self viewRefreshed];
}

- (void)markDirty {
    self.saveButton.title = @"● Save & Use";
}

- (void)clearDirty {
    self.saveButton.title = @"Save & Use";
}

- (void)gapChanged {
    NSInteger gap = MAX(0, MIN(40, self.gapField.integerValue));
    self.gapField.integerValue = gap; // echo the clamp back
    if (gap == RZStore.shared.gap) return;
    RZStore.shared.gap = gap;
    [RZStore.shared save];
    RZLog(@"gap set to %ld px", (long)gap);
}

- (void)triggerPopupChanged:(NSPopUpButton *)sender {
    NSArray *keys = @[@"cmd", @"alt", @"ctrl", @"fn", @"custom", @"none"];
    NSInteger idx = sender.indexOfSelectedItem;
    if (idx < 0 || idx >= (NSInteger)keys.count) return;
    NSString *k = keys[(NSUInteger)idx];
    if ([k isEqualToString:@"custom"]) {
        self.chooseKeyButton.hidden = NO;
        if (RZStore.shared.customKey <= 0) {
            [self recordCustomKey:self.chooseKeyButton];
            return;
        }
    } else {
        self.chooseKeyButton.hidden = YES;
    }
    RZStore.shared.trigger = k;
    [RZStore.shared save];
    [RZDrag.shared reloadEventTap];
}

- (void)recordCustomKey:(NSButton *)sender {
    sender.title = @"press a key…";
    if (self.keyMonitor) [NSEvent removeMonitor:self.keyMonitor];
    __weak typeof(self) ws = self;
    self.keyMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent *(NSEvent *e) {
        [ws captureCustomKey:e button:sender];
        return nil;
    }];
}

- (void)captureCustomKey:(NSEvent *)e button:(NSButton *)b {
    if (self.keyMonitor) { [NSEvent removeMonitor:self.keyMonitor]; self.keyMonitor = nil; }
    b.title = @"Choose Key";
    if (e.keyCode != 53) { // Escape = cancel
        RZStore.shared.customKey = e.keyCode;
        RZStore.shared.trigger = @"custom";
        [RZStore.shared save];
        [RZDrag.shared reloadEventTap];
    }
    [self refreshTriggerControls];
}

- (void)cancelRecording {
    if (self.keyMonitor) {
        [NSEvent removeMonitor:self.keyMonitor];
        self.keyMonitor = nil;
    }
    [self refreshTriggerControls];
}

- (void)refreshTriggerControls {
    NSArray *keys = @[@"cmd", @"alt", @"ctrl", @"fn", @"custom", @"none"];
    NSUInteger idx = [keys indexOfObject:RZStore.shared.trigger];
    if (idx == NSNotFound) idx = 0;
    [self.triggerPopup selectItemAtIndex:(NSInteger)idx];
    if ([RZStore.shared.trigger isEqualToString:@"custom"]) {
        self.chooseKeyButton.hidden = NO;
        self.chooseKeyButton.title = RZStore.shared.customKey > 0
            ? [NSString stringWithFormat:@"Key: %@", RZKeyName((int)RZStore.shared.customKey)]
            : @"Choose Key";
    } else {
        self.chooseKeyButton.hidden = YES;
    }
}

- (void)templatePicked {
    NSInteger i = self.popup.indexOfSelectedItem;
    if (i < 0 || i >= (NSInteger)RZStore.shared.templates.count) return;
    self.editing = RZStore.shared.templates[i];
    // Selecting a template makes it active, unless it is bound specifically to portrait
    // or a custom monitor override.
    BOOL isPortrait = [self.editing.uuid isEqualToString:RZStore.shared.activePortraitUUID];
    BOOL isCustomMonitor = NO;
    for (NSString *dID in RZStore.shared.displayTemplates) {
        if ([RZStore.shared.displayTemplates[dID] isEqualToString:self.editing.uuid]) {
            isCustomMonitor = YES;
            break;
        }
    }
    if (!isPortrait && !isCustomMonitor) {
        RZStore.shared.activeUUID = self.editing.uuid;
        [RZStore.shared save];
        [RZHotkeys.shared resetCycle];
    }
    [self reloadPopup];
    [self loadEditing];
}

- (void)newTemplate {
    self.editing = RZMakeTemplate(@"New Template", @[RZZone(.1, .1, .35, .6)]);
    [RZStore.shared upsert:self.editing];
    [self reloadPopup];
    [self loadEditing];
    [gApp rebuildMenu];
    [RZMonitorsUI.shared refresh];
}

- (void)copyTemplate {
    self.editing = RZMakeTemplate([self.editing.name stringByAppendingString:@" copy"],
                                  self.canvas.zones);
    [RZStore.shared upsert:self.editing];
    [self reloadPopup];
    [self loadEditing];
    [gApp rebuildMenu];
    [RZMonitorsUI.shared refresh];
}

- (void)deleteTemplate {
    [RZStore.shared removeUUID:self.editing.uuid];
    self.editing = RZStore.shared.active;
    [self reloadPopup];
    [self loadEditing];
    [gApp rebuildMenu];
    [RZMonitorsUI.shared refresh];
}

- (void)addZone {
    [self.canvas.zones addObject:RZZone(.3, .3, .4, .4)];
    self.canvas.selectedZone = (NSInteger)self.canvas.zones.count - 1;
    self.canvas.needsDisplay = YES;
    [self markDirty];
}

- (void)removeZone {
    NSInteger s = self.canvas.selectedZone;
    if (s >= 0 && s < (NSInteger)self.canvas.zones.count) {
        [self.canvas.zones removeObjectAtIndex:s];
        self.canvas.selectedZone = self.canvas.zones.count ? 0 : -1;
        self.canvas.needsDisplay = YES;
        [self markDirty];
    }
}

- (void)applyGrid {
    // No upper cap: zones are fractions of the screen, nothing downstream depends on
    // the count. The floor of 1 is what keeps 1.0 / cols from dividing by zero.
    NSInteger cols = MAX(1, self.colsField.integerValue);
    NSInteger rows = MAX(1, self.rowsField.integerValue);
    self.colsField.integerValue = cols;
    self.rowsField.integerValue = rows;
    [self.canvas.zones removeAllObjects];
    for (NSInteger r = 0; r < rows; r++) {
        for (NSInteger col = 0; col < cols; col++) {
            [self.canvas.zones addObject:RZZone((double)col / cols, (double)r / rows,
                                                1.0 / cols, 1.0 / rows)];
        }
    }
    self.canvas.selectedZone = 0;
    self.canvas.needsDisplay = YES;
    // Auto-name from the grid unless the user typed a custom name
    NSString *cur = self.nameField.stringValue;
    BOOL autoName = cur.length == 0 || [cur isEqualToString:@"New Template"] ||
        [cur rangeOfString:@"^\\d+×\\d+ (Grid)$" options:NSRegularExpressionSearch].location != NSNotFound;
    if (autoName) {
        self.nameField.stringValue = [NSString stringWithFormat:@"%ld×%ld Grid", (long)cols, (long)rows];
    }
    [self markDirty];
}

- (void)saveTemplate {
    [self.view.window makeFirstResponder:nil]; // Return lands here: commit a typed gap first
    if (!self.canvas.zones.count) return;
    self.editing.name = self.nameField.stringValue.length ? self.nameField.stringValue : @"Untitled";
    self.editing.zones = RZCopyZones(self.canvas.zones);
    [RZStore.shared upsert:self.editing];
    NSInteger sel = self.usePopup.indexOfSelectedItem;
    NSString *rep = self.usePopup.selectedItem.representedObject;
    if ([rep isEqualToString:@"landscape"]) {
        RZStore.shared.activeUUID = self.editing.uuid;
    } else if ([rep isEqualToString:@"portrait"]) {
        RZStore.shared.activePortraitUUID = self.editing.uuid;
    } else if (sel >= 4 && rep.length) {
        [RZStore.shared setTemplateUUID:self.editing.uuid forDisplayID:rep];
    } else { // all displays: one template everywhere, which clears all splits and monitor overrides
        RZStore.shared.activeUUID = self.editing.uuid;
        RZStore.shared.activePortraitUUID = nil;
        [RZStore.shared.displayTemplates removeAllObjects];
    }
    [RZStore.shared save];
    [RZHotkeys.shared resetCycle];
    RZLog(@"saved template '%@' (%lu zones) for useMode=%ld (active=%@)",
          self.editing.name, (unsigned long)self.editing.zones.count, (long)sel, RZStore.shared.activeUUID);
    [self reloadPopup];
    [self clearDirty];
    [self syncUsePopup];
    [gApp rebuildMenu];
    [RZMonitorsUI.shared refresh];
}

@end

#pragma mark - Shortcuts UI

// Mini preview for shortcut rows: grid with first cell filled, or a fill preview
// (cols=0) showing how much of the screen maximize/almost-maximize covers.
@interface RZMiniGridView : NSView
@property (nonatomic) NSInteger cols, rows;
@property (nonatomic) NSInteger fillSpan; // how many columns the first cell spans (default 1)
@property (nonatomic) CGFloat fillInset;  // used when cols=0
@property (nonatomic) BOOL arrowMode;     // two displays + arrow (move to next display)
@end

@implementation RZMiniGridView

- (void)drawRect:(NSRect)dirtyRect {
    NSRect b = NSInsetRect(self.bounds, 1, 1);
    if (self.arrowMode) {
        // two displays with an arrow: window moves to the next display
        CGFloat bw = b.size.width * 0.34;
        NSRect l = NSMakeRect(NSMinX(b), NSMinY(b) + 2, bw, b.size.height - 4);
        NSRect r = NSMakeRect(NSMaxX(b) - bw, NSMinY(b) + 2, bw, b.size.height - 4);
        [[NSColor.secondaryLabelColor colorWithAlphaComponent:0.7] setStroke];
        NSBezierPath *lb = [NSBezierPath bezierPathWithRect:l];
        lb.lineWidth = 1;
        [lb stroke];
        [[NSColor.controlAccentColor colorWithAlphaComponent:0.55] setFill];
        NSRectFillUsingOperation(NSInsetRect(r, 1, 1), NSCompositingOperationSourceOver);
        NSBezierPath *arrow = [NSBezierPath new];
        arrow.lineWidth = 1.5;
        CGFloat cy = NSMidY(b), ax0 = NSMaxX(l) + 2, ax1 = NSMinX(r) - 2;
        [arrow moveToPoint:NSMakePoint(ax0, cy)];
        [arrow lineToPoint:NSMakePoint(ax1, cy)];
        [arrow moveToPoint:NSMakePoint(ax1 - 3, cy + 3)];
        [arrow lineToPoint:NSMakePoint(ax1, cy)];
        [arrow lineToPoint:NSMakePoint(ax1 - 3, cy - 3)];
        [[NSColor.controlAccentColor colorWithAlphaComponent:0.9] setStroke];
        [arrow stroke];
        return;
    }
    if (self.cols < 1 || self.rows < 1) {
        [[NSColor.secondaryLabelColor colorWithAlphaComponent:0.7] setStroke];
        NSBezierPath *border = [NSBezierPath bezierPathWithRect:b];
        border.lineWidth = 1;
        [border stroke];
        [[NSColor.controlAccentColor colorWithAlphaComponent:0.55] setFill];
        NSRectFillUsingOperation(NSInsetRect(b, b.size.width * self.fillInset,
                                             b.size.height * self.fillInset),
                                 NSCompositingOperationSourceOver);
        return;
    }
    CGFloat cw = b.size.width / self.cols, ch = b.size.height / self.rows;
    NSInteger span = MAX(1, self.fillSpan);

    [[NSColor.controlAccentColor colorWithAlphaComponent:0.55] setFill];
    NSRectFillUsingOperation(NSMakeRect(NSMinX(b), NSMaxY(b) - ch, cw * span, ch), NSCompositingOperationSourceOver);

    [[NSColor.secondaryLabelColor colorWithAlphaComponent:0.7] setStroke];
    NSBezierPath *p = [NSBezierPath new];
    p.lineWidth = 1;
    [p appendBezierPathWithRect:b];
    for (NSInteger i = 1; i < self.cols; i++) {
        [p moveToPoint:NSMakePoint(NSMinX(b) + i * cw, NSMinY(b))];
        [p lineToPoint:NSMakePoint(NSMinX(b) + i * cw, NSMaxY(b))];
    }
    for (NSInteger j = 1; j < self.rows; j++) {
        [p moveToPoint:NSMakePoint(NSMinX(b), NSMinY(b) + j * ch)];
        [p lineToPoint:NSMakePoint(NSMaxX(b), NSMinY(b) + j * ch)];
    }
    [p stroke];
}

@end

@interface RZShortcutsUI : NSObject
@property (nonatomic, strong) NSView *view;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSButton *> *comboButtons;
@property (nonatomic, copy) NSString *recordingAction;
@property (nonatomic, strong) id keyMonitor;
+ (instancetype)shared;
- (NSView *)viewRefreshed;
- (void)cancelRecording;
@end

@implementation RZShortcutsUI

+ (instancetype)shared {
    static RZShortcutsUI *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [RZShortcutsUI new]; s.comboButtons = [NSMutableDictionary dictionary]; });
    return s;
}

- (NSView *)viewRefreshed {
    if (!self.view) [self build];
    [self refreshTitles];
    return self.view;
}

- (void)refreshIfLoaded {
    if (self.view) [self refreshTitles];
}

- (void)cancelRecording {
    if (self.keyMonitor) { [NSEvent removeMonitor:self.keyMonitor]; self.keyMonitor = nil; }
    self.recordingAction = nil;
    if (self.view) [self refreshTitles];
}

- (void)build {
    NSArray *actions = RZActions();
    CGFloat rowH = 31;
    const CGFloat width = 920;
    const CGFloat labelW = 290, miniW = 38, comboW = 150, clearW = 32;
    const CGFloat labelToMini = 8, miniToCombo = 10, comboToClear = 8;
    const CGFloat contentW = labelW + labelToMini + miniW + miniToCombo
                           + comboW + comboToClear + clearW;
    const CGFloat left    = round((width - contentW) / 2);
    const CGFloat miniX   = left + labelW + labelToMini;
    const CGFloat comboX  = miniX + miniW + miniToCombo;
    const CGFloat clearX  = comboX + comboW + comboToClear;

    NSView *c = [[RZFlippedView alloc] initWithFrame:NSMakeRect(0, 0, width, 560)];
    c.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;

    CGFloat y = 20;

    NSTextField *info = [NSTextField wrappingLabelWithString:
        @"Click a shortcut button, then press your key combo (⎋ to cancel). "
        @"Cycling: pressing the same combo again moves the window to the next cell of that grid."];
    info.font = [NSFont systemFontOfSize:11];
    info.textColor = NSColor.secondaryLabelColor;
    info.frame = NSMakeRect(left, y, contentW, 30);
    [c addSubview:info];
    y += 38;

    for (NSArray *a in actions) {
        NSString *aid = a[0];
        NSTextField *label = [NSTextField labelWithString:a[1]];
        label.frame = NSMakeRect(left, y + 5, labelW, 20);
        label.font = [NSFont systemFontOfSize:12];
        [c addSubview:label];

        if (([aid hasPrefix:@"grid"] && aid.length == 6) ||
            [aid isEqualToString:@"maximize"] || [aid isEqualToString:@"almostMax"] ||
            [aid isEqualToString:@"restore"] ||
            [aid isEqualToString:@"twoThirds"] || [aid isEqualToString:@"displayNext"] ||
            [aid isEqualToString:@"cornerHop"]) {
            RZMiniGridView *mini = [[RZMiniGridView alloc] initWithFrame:NSMakeRect(miniX, y + 2, miniW, 22)];
            if ([aid isEqualToString:@"displayNext"]) {
                mini.arrowMode = YES;
            } else if ([aid isEqualToString:@"cornerHop"]) {
                mini.cols = 2;
                mini.rows = 2;
            } else if ([aid hasPrefix:@"grid"]) {
                mini.cols = [[aid substringWithRange:NSMakeRange(4, 1)] integerValue];
                mini.rows = [[aid substringWithRange:NSMakeRange(5, 1)] integerValue];
            } else if ([aid isEqualToString:@"twoThirds"]) {
                mini.cols = 3;
                mini.rows = 1;
                mini.fillSpan = 2;
            } else if ([aid isEqualToString:@"restore"]) {
                mini.cols = 0;
                mini.fillInset = 0.25;
            } else {
                mini.cols = 0;
                mini.fillInset = [aid isEqualToString:@"maximize"] ? 0.04 : 0.15;
            }
            [c addSubview:mini];
        }

        NSButton *combo = [NSButton buttonWithTitle:@"—" target:self action:@selector(recordPressed:)];
        combo.bezelStyle = NSBezelStyleRounded;
        combo.frame = NSMakeRect(comboX, y, comboW, 26);
        combo.identifier = aid;
        [c addSubview:combo];
        self.comboButtons[aid] = combo;

        NSButton *clear = [NSButton buttonWithTitle:@"✕" target:self action:@selector(clearPressed:)];
        clear.bezelStyle = NSBezelStyleRounded;
        clear.frame = NSMakeRect(clearX, y, clearW, 26);
        clear.identifier = aid;
        [c addSubview:clear];

        y += rowH;
    }
    self.view = c;
}

- (void)refreshTitles {
    for (NSString *aid in self.comboButtons) {
        NSDictionary *combo = RZStore.shared.shortcuts[aid];
        NSString *t = [self.recordingAction isEqualToString:aid] ? @"press keys…" : RZComboName(combo);
        self.comboButtons[aid].title = t;
    }
}

- (void)recordPressed:(NSButton *)sender {
    self.recordingAction = sender.identifier;
    [self refreshTitles];
    if (self.keyMonitor) [NSEvent removeMonitor:self.keyMonitor];
    __weak typeof(self) ws = self;
    self.keyMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown
                                                            handler:^NSEvent *(NSEvent *e) {
        [ws captureEvent:e];
        return nil; // swallow the event
    }];
}

- (void)captureEvent:(NSEvent *)e {
    NSString *aid = self.recordingAction;
    if (!aid) return;
    if (self.keyMonitor) { [NSEvent removeMonitor:self.keyMonitor]; self.keyMonitor = nil; }
    self.recordingAction = nil;
    NSUInteger mods = e.modifierFlags &
        (NSEventModifierFlagCommand | NSEventModifierFlagShift |
         NSEventModifierFlagOption | NSEventModifierFlagControl);
    // Only a BARE ⎋ cancels; combos like ⌘⎋ are recorded
    if (e.keyCode != 53 || mods != 0) {
        RZStore.shared.shortcuts[aid] = @{@"key": @(e.keyCode), @"mods": @(mods)};
        [RZStore.shared save];
        [RZHotkeys.shared reload];
    }
    [self refreshTitles];
}

- (void)clearPressed:(NSButton *)sender {
    [RZStore.shared.shortcuts removeObjectForKey:sender.identifier];
    [RZStore.shared save];
    [RZHotkeys.shared reload];
    [self refreshTitles];
}

@end

#pragma mark - Monitors UI

typedef NS_ENUM(NSInteger, RZScreenDragMode) {
    RZScreenDragNone = 0,
    RZScreenDragEdgeHandle,
    RZScreenDragBoxHandle,
    RZScreenDragBoxMove,
    RZScreenDragBoxDraw
};

static NSString *RZShortSnapLabel(NSString *action, NSDictionary *rect) {
    if (RZIsDisabledAction(action)) return @"—";
    if ([action isEqualToString:@"maximize"])        return @"Max";
    if ([action isEqualToString:@"leftHalf"])        return @"L ½";
    if ([action isEqualToString:@"rightHalf"])       return @"R ½";
    if ([action isEqualToString:@"topHalf"])         return @"T ½";
    if ([action isEqualToString:@"bottomHalf"])      return @"B ½";
    if ([action isEqualToString:@"leftThird"])       return @"L ⅓";
    if ([action isEqualToString:@"centerThird"])     return @"C ⅓";
    if ([action isEqualToString:@"rightThird"])      return @"R ⅓";
    if ([action isEqualToString:@"leftTwoThirds"])   return @"L ⅔";
    if ([action isEqualToString:@"rightTwoThirds"])  return @"R ⅔";
    if ([action isEqualToString:@"topThird"])        return @"T ⅓";
    if ([action isEqualToString:@"topTwoThirds"])    return @"T ⅔";
    if ([action isEqualToString:@"bottomThird"])     return @"B ⅓";
    if ([action isEqualToString:@"bottomTwoThirds"]) return @"B ⅔";
    if ([action isEqualToString:@"quarters"])        return @"¼";
    if ([action isEqualToString:@"tlQuarter"])       return @"↖¼";
    if ([action isEqualToString:@"trQuarter"])       return @"↗¼";
    if ([action isEqualToString:@"blQuarter"])       return @"↙¼";
    if ([action isEqualToString:@"brQuarter"])       return @"↘¼";
    if ([action isEqualToString:@"halves"])          return @"½";
    if ([action isEqualToString:@"template"])        return @"Grid";
    if ([action isEqualToString:@"thirds"])          return @"⅓/⅔";
    if (rect) {
        NSInteger w = (NSInteger)llround([rect[@"w"] doubleValue] * 100.0);
        NSInteger h = (NSInteger)llround([rect[@"h"] doubleValue] * 100.0);
        return [NSString stringWithFormat:@"%ld×%ld", (long)w, (long)h];
    }
    return @"Cust";
}

@interface RZInteractiveScreenView : RZFlippedView
@property (nonatomic) BOOL isPortrait;
@property (nonatomic) CGFloat aspectRatio;
@property (nonatomic, copy) NSString *selectedArea;
@property (nonatomic, copy) NSString *hoveredArea;
@property (nonatomic, strong) NSTrackingArea *trackingArea;
@property (nonatomic, copy) void (^onAreaSelected)(NSString *area);
@property (nonatomic, copy) void (^onAreaHovered)(NSString *area);
@property (nonatomic, copy) void (^onAreaMenuRequested)(NSString *area, NSPoint location);
@property (nonatomic, copy) void (^onCustomRectDrawn)(NSString *area, NSRect normRect);
@property (nonatomic, copy) void (^onEdgeBarsChanged)(NSString *edge, NSArray<NSDictionary *> *bars, NSString *selectID);
@property (nonatomic, strong) NSDictionary *snapping;
@property (nonatomic, strong) NSArray *templateZones;

// Dragging state (footprint box or edge bar divider/endpoint)
@property (nonatomic) RZScreenDragMode dragMode;
@property (nonatomic) NSPoint dragStartPoint;
@property (nonatomic) NSRect dragInitialNormRect;
@property (nonatomic) NSRect liveDragRect;
@property (nonatomic) NSInteger dragBoxHandleIdx; // 0:TL 1:T 2:TR 3:R 4:BR 5:B 6:BL 7:L
@property (nonatomic, copy) NSString *dragEdge;
@property (nonatomic, strong) NSMutableArray<NSMutableDictionary *> *liveEdgeBars;
@property (nonatomic) NSInteger dragBarIdx;
@property (nonatomic) BOOL dragBarIsEnd;
@property (nonatomic) NSInteger dragPartnerBarIdx; // >=0 when dragging shared divider
@end

@implementation RZInteractiveScreenView

- (NSRect)bezelRect {
    if (self.isPortrait) {
        CGFloat ar = self.aspectRatio > 0.1 ? self.aspectRatio : (10.0 / 16.0);
        CGFloat h = 276;
        CGFloat w = MAX(152, MIN(228, floor(h * ar)));
        return NSMakeRect(floor(NSMidX(self.bounds) - w / 2.0), 6, w, h);
    } else {
        CGFloat ar = self.aspectRatio > 0.1 ? self.aspectRatio : (16.0 / 10.0);
        CGFloat w = 434;
        CGFloat h = MAX(196, MIN(272, floor(w / ar)));
        return NSMakeRect(floor(NSMidX(self.bounds) - w / 2.0), floor(MAX(4.0, (self.bounds.size.height - 28 - h) * 0.32)), w, h);
    }
}

- (NSRect)screenRectForBezel:(NSRect)b {
    return NSInsetRect(b, 7, 7);
}

- (NSRect)canvasRectForScreen:(NSRect)sr {
    return NSInsetRect(sr, 25, 25);
}

- (NSDictionary<NSString *, NSValue *> *)cornerRectsInScreen:(NSRect)sr {
    CGFloat pad = 3.5, cw = 27.0, ch = 21.0;
    return @{
        @"tl": [NSValue valueWithRect:NSMakeRect(NSMinX(sr) + pad, NSMinY(sr) + pad, cw, ch)],
        @"tr": [NSValue valueWithRect:NSMakeRect(NSMaxX(sr) - pad - cw, NSMinY(sr) + pad, cw, ch)],
        @"bl": [NSValue valueWithRect:NSMakeRect(NSMinX(sr) + pad, NSMaxY(sr) - pad - ch, cw, ch)],
        @"br": [NSValue valueWithRect:NSMakeRect(NSMaxX(sr) - pad - cw, NSMaxY(sr) - pad - ch, cw, ch)]
    };
}

- (NSArray<NSMutableDictionary *> *)barsForEdge:(NSString *)edge {
    if (self.dragMode == RZScreenDragEdgeHandle && [self.dragEdge isEqualToString:edge] && self.liveEdgeBars) {
        return self.liveEdgeBars;
    }
    return RZEffectiveEdgeBarsForEdge(edge, self.isPortrait, self.snapping, self.templateZones);
}

- (NSString *)selectionIDForBar:(NSDictionary *)bar edge:(NSString *)edge count:(NSUInteger)cnt {
    BOOL isSyn = [bar[@"synthetic"] boolValue];
    double s = [bar[@"start"] doubleValue], e = [bar[@"end"] doubleValue];
    if (cnt == 1 && isSyn && s < 0.001 && e > 0.999) {
        return edge;
    }
    return [@"pt:" stringByAppendingString:(bar[@"id"] ?: @"")];
}

- (NSRect)rectForBar:(NSDictionary *)bar edge:(NSString *)edge inScreen:(NSRect)sr {
    CGFloat pad = 3.5, barT = 15.0;
    CGFloat cornerX = 33.5, cornerY = 27.5;
    double s = [bar[@"start"] doubleValue];
    double e = [bar[@"end"] doubleValue];
    if ([edge isEqualToString:@"top"] || [edge isEqualToString:@"bottom"]) {
        CGFloat trackX = NSMinX(sr) + cornerX;
        CGFloat trackW = MAX(10.0, sr.size.width - 2.0 * cornerX);
        CGFloat y = [edge isEqualToString:@"top"] ? (NSMinY(sr) + pad) : (NSMaxY(sr) - pad - barT);
        return NSMakeRect(trackX + s * trackW, y, MAX(4.0, (e - s) * trackW), barT);
    } else {
        CGFloat trackY = NSMinY(sr) + cornerY;
        CGFloat trackH = MAX(10.0, sr.size.height - 2.0 * cornerY);
        CGFloat x = [edge isEqualToString:@"left"] ? (NSMinX(sr) + pad) : (NSMaxX(sr) - pad - barT);
        return NSMakeRect(x, trackY + s * trackH, barT, MAX(4.0, (e - s) * trackH));
    }
}

- (NSDictionary *)barAndEdgeMatchingSelection:(NSString *)sel {
    if (!sel.length) return nil;
    for (NSString *edge in @[@"top", @"bottom", @"left", @"right"]) {
        NSArray *bars = [self barsForEdge:edge];
        for (NSDictionary *b in bars) {
            NSString *bSel = [self selectionIDForBar:b edge:edge count:bars.count];
            if ([bSel isEqualToString:sel] || ([sel isEqualToString:edge] && bars.count == 1)) {
                return @{@"edge": edge, @"bar": b, @"bars": bars};
            }
        }
    }
    return nil;
}

- (NSDictionary *)previewZoneForSelection:(NSString *)sel {
    if (!sel.length) return nil;
    if ([sel hasPrefix:@"pt:"]) {
        NSDictionary *match = [self barAndEdgeMatchingSelection:sel];
        if (match) {
            NSDictionary *b = match[@"bar"];
            return RZZoneForCustomOrAction(b[@"action"] ?: @"custom", b[@"rect"]);
        }
        return nil;
    }
    return RZZoneForArea(sel, self.isPortrait, self.snapping, self.templateZones, 0.5);
}

- (NSArray<NSValue *> *)boxHandlePointsForFootprint:(NSRect)fp {
    return @[
        [NSValue valueWithPoint:NSMakePoint(NSMinX(fp), NSMinY(fp))], // 0 TL
        [NSValue valueWithPoint:NSMakePoint(NSMidX(fp), NSMinY(fp))], // 1 T
        [NSValue valueWithPoint:NSMakePoint(NSMaxX(fp), NSMinY(fp))], // 2 TR
        [NSValue valueWithPoint:NSMakePoint(NSMaxX(fp), NSMidY(fp))], // 3 R
        [NSValue valueWithPoint:NSMakePoint(NSMaxX(fp), NSMaxY(fp))], // 4 BR
        [NSValue valueWithPoint:NSMakePoint(NSMidX(fp), NSMaxY(fp))], // 5 B
        [NSValue valueWithPoint:NSMakePoint(NSMinX(fp), NSMaxY(fp))], // 6 BL
        [NSValue valueWithPoint:NSMakePoint(NSMinX(fp), NSMidY(fp))]  // 7 L
    ];
}

- (NSInteger)boxHandleAtPoint:(NSPoint)p forFootprint:(NSRect)fp {
    NSArray<NSValue *> *pts = [self boxHandlePointsForFootprint:fp];
    for (NSInteger i = 0; i < (NSInteger)pts.count; i++) {
        NSPoint hp = [pts[i] pointValue];
        if (hypot(p.x - hp.x, p.y - hp.y) <= 7.5) return i;
    }
    return -1;
}

- (BOOL)findEdgeHandleAtPoint:(NSPoint)p
                       outEdge:(NSString **)outEdge
                     outBarIdx:(NSInteger *)outIdx
                      outIsEnd:(BOOL *)outIsEnd
                 outPartnerIdx:(NSInteger *)outPartner {
    NSRect sr = [self screenRectForBezel:[self bezelRect]];
    for (NSString *edge in @[@"bottom", @"top", @"left", @"right"]) {
        NSArray *bars = [self barsForEdge:edge];
        BOOL horiz = ([edge isEqualToString:@"top"] || [edge isEqualToString:@"bottom"]);
        // Prefer shared dividers first so adjacent bands resize together smoothly
        for (NSUInteger i = 0; i + 1 < bars.count; i++) {
            double e1 = [bars[i][@"end"] doubleValue];
            double s2 = [bars[i + 1][@"start"] doubleValue];
            if (fabs(e1 - s2) <= 0.025) {
                NSRect br = [self rectForBar:bars[i] edge:edge inScreen:sr];
                NSPoint divPt = horiz ? NSMakePoint(NSMaxX(br), NSMidY(br)) : NSMakePoint(NSMidX(br), NSMaxY(br));
                CGFloat distAlong = horiz ? fabs(p.x - divPt.x) : fabs(p.y - divPt.y);
                CGFloat distPerp = horiz ? fabs(p.y - divPt.y) : fabs(p.x - divPt.x);
                if (distAlong <= 6.0 && distPerp <= 11.0) {
                    if (outEdge) *outEdge = edge;
                    if (outIdx) *outIdx = (NSInteger)i;
                    if (outIsEnd) *outIsEnd = YES;
                    if (outPartner) *outPartner = (NSInteger)(i + 1);
                    return YES;
                }
            }
        }
        for (NSUInteger i = 0; i < bars.count; i++) {
            NSRect br = [self rectForBar:bars[i] edge:edge inScreen:sr];
            for (int side = 0; side < 2; side++) {
                NSPoint ep = horiz
                    ? NSMakePoint(side ? NSMaxX(br) : NSMinX(br), NSMidY(br))
                    : NSMakePoint(NSMidX(br), side ? NSMaxY(br) : NSMinY(br));
                CGFloat distAlong = horiz ? fabs(p.x - ep.x) : fabs(p.y - ep.y);
                CGFloat distPerp = horiz ? fabs(p.y - ep.y) : fabs(p.x - ep.x);
                if (distAlong <= 6.0 && distPerp <= 11.0) {
                    if (outEdge) *outEdge = edge;
                    if (outIdx) *outIdx = (NSInteger)i;
                    if (outIsEnd) *outIsEnd = (side == 1);
                    if (outPartner) *outPartner = -1;
                    return YES;
                }
            }
        }
    }
    return NO;
}

- (NSString *)areaAtPoint:(NSPoint)p {
    NSRect sr = [self screenRectForBezel:[self bezelRect]];
    NSDictionary<NSString *, NSValue *> *corners = [self cornerRectsInScreen:sr];
    for (NSString *cid in corners) {
        NSRect cr = NSInsetRect([corners[cid] rectValue], -2, -2);
        if (NSPointInRect(p, cr)) return cid;
    }
    for (NSString *edge in @[@"top", @"bottom", @"left", @"right"]) {
        NSArray *bars = [self barsForEdge:edge];
        for (NSDictionary *b in bars) {
            NSRect br = NSInsetRect([self rectForBar:b edge:edge inScreen:sr], -2, -2);
            if (NSPointInRect(p, br)) {
                return [self selectionIDForBar:b edge:edge count:bars.count];
            }
        }
    }
    return nil;
}

- (void)resetCursorRects {
    [super resetCursorRects];
    [self addCursorRect:self.bounds cursor:NSCursor.arrowCursor];
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (self.trackingArea) [self removeTrackingArea:self.trackingArea];
    self.trackingArea = [[NSTrackingArea alloc] initWithRect:self.bounds
                                                     options:NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways
                                                       owner:self
                                                    userInfo:nil];
    [self addTrackingArea:self.trackingArea];
}

- (void)mouseMoved:(NSEvent *)event {
    if (self.dragMode != RZScreenDragNone) return;
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    NSRect sr = [self screenRectForBezel:[self bezelRect]];
    NSRect cr = [self canvasRectForScreen:sr];

    NSString *hEdge = nil;
    if ([self findEdgeHandleAtPoint:p outEdge:&hEdge outBarIdx:NULL outIsEnd:NULL outPartnerIdx:NULL]) {
        BOOL horiz = ([hEdge isEqualToString:@"top"] || [hEdge isEqualToString:@"bottom"]);
        [(horiz ? NSCursor.resizeLeftRightCursor : NSCursor.resizeUpDownCursor) set];
        return;
    }

    NSString *area = [self areaAtPoint:p];
    if (![area isEqualToString:self.hoveredArea]) {
        self.hoveredArea = area;
        [self setNeedsDisplay:YES];
        if (self.onAreaHovered) self.onAreaHovered(area);
    }
    if (area) {
        [NSCursor.pointingHandCursor set];
        return;
    }

    if (NSPointInRect(p, cr)) {
        NSDictionary *selZ = [self previewZoneForSelection:self.selectedArea];
        if (selZ) {
            NSRect fp = NSMakeRect(cr.origin.x + [selZ[@"x"] doubleValue] * cr.size.width,
                                   cr.origin.y + [selZ[@"y"] doubleValue] * cr.size.height,
                                   [selZ[@"w"] doubleValue] * cr.size.width,
                                   [selZ[@"h"] doubleValue] * cr.size.height);
            NSInteger hIdx = [self boxHandleAtPoint:p forFootprint:fp];
            if (hIdx >= 0) {
                [(hIdx == 1 || hIdx == 5 ? NSCursor.resizeUpDownCursor
                  : (hIdx == 3 || hIdx == 7 ? NSCursor.resizeLeftRightCursor : NSCursor.crosshairCursor)) set];
                return;
            }
            if (NSPointInRect(p, NSInsetRect(fp, 4, 4)) &&
                ([selZ[@"w"] doubleValue] < 0.99 || [selZ[@"h"] doubleValue] < 0.99)) {
                [NSCursor.openHandCursor set];
                return;
            }
        }
        [NSCursor.crosshairCursor set];
        return;
    }
    [NSCursor.arrowCursor set];
}

- (void)mouseExited:(NSEvent *)event {
    if (self.hoveredArea) {
        self.hoveredArea = nil;
        [self setNeedsDisplay:YES];
        if (self.onAreaHovered) self.onAreaHovered(nil);
    }
    [NSCursor.arrowCursor set];
}

- (NSColor *)paletteColorForIndex:(NSUInteger)idx {
    static NSArray<NSColor *> *colors;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        colors = @[
            [NSColor systemBlueColor],
            [NSColor systemIndigoColor],
            [NSColor systemTealColor],
            [NSColor systemOrangeColor],
            [NSColor systemPurpleColor],
            [NSColor systemGreenColor]
        ];
    });
    return colors[idx % colors.count];
}

- (void)drawRect:(NSRect)dirtyRect {
    NSRect bRect = [self bezelRect];
    NSRect sRect = [self screenRectForBezel:bRect];
    NSRect cRect = [self canvasRectForScreen:sRect];

    // Stand neck & base
    NSRect neckRect = NSMakeRect(floor(NSMidX(self.bounds) - 13), NSMaxY(bRect), 26, 20);
    NSRect baseRect = NSMakeRect(floor(NSMidX(self.bounds) - 48), NSMaxY(neckRect) - 2, 96, 8);
    [[NSColor colorWithCalibratedWhite:0.42 alpha:1.0] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:neckRect xRadius:2 yRadius:2] fill];
    [[NSColor colorWithCalibratedWhite:0.35 alpha:1.0] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:baseRect xRadius:4 yRadius:4] fill];

    // Bezel
    NSBezierPath *bezelPath = [NSBezierPath bezierPathWithRoundedRect:bRect xRadius:9 yRadius:9];
    [[NSColor colorWithCalibratedWhite:0.17 alpha:1.0] setFill];
    [bezelPath fill];
    [[NSColor colorWithCalibratedWhite:0.32 alpha:1.0] setStroke];
    bezelPath.lineWidth = 1.5;
    [bezelPath stroke];

    // Inner screen
    NSBezierPath *screenPath = [NSBezierPath bezierPathWithRoundedRect:sRect xRadius:5 yRadius:5];
    [[NSColor colorWithCalibratedWhite:0.06 alpha:1.0] setFill];
    [screenPath fill];
    [[NSColor colorWithCalibratedWhite:0.22 alpha:1.0] setStroke];
    screenPath.lineWidth = 1.0;
    [screenPath stroke];

    // Subtle inner window-drawing canvas outline & faint 2x2 grid guides
    [[NSColor colorWithCalibratedWhite:0.15 alpha:0.9] setStroke];
    NSBezierPath *canvasOutline = [NSBezierPath bezierPathWithRoundedRect:cRect xRadius:3 yRadius:3];
    canvasOutline.lineWidth = 1.0;
    [canvasOutline stroke];

    // Target window footprint preview inside canvasRect
    NSDictionary *previewZone = nil;
    BOOL editingBox = (self.dragMode == RZScreenDragBoxHandle ||
                       self.dragMode == RZScreenDragBoxMove ||
                       self.dragMode == RZScreenDragBoxDraw);
    BOOL isHoverPreview = NO;
    if (editingBox) {
        previewZone = RZZone(self.liveDragRect.origin.x, self.liveDragRect.origin.y,
                             self.liveDragRect.size.width, self.liveDragRect.size.height);
    } else if (self.hoveredArea.length) {
        previewZone = [self previewZoneForSelection:self.hoveredArea];
        isHoverPreview = YES;
    } else {
        previewZone = [self previewZoneForSelection:self.selectedArea];
    }

    if (previewZone) {
        double zx = [previewZone[@"x"] doubleValue];
        double zy = [previewZone[@"y"] doubleValue];
        double zw = [previewZone[@"w"] doubleValue];
        double zh = [previewZone[@"h"] doubleValue];
        NSRect fp = NSMakeRect(cRect.origin.x + zx * cRect.size.width,
                               cRect.origin.y + zy * cRect.size.height,
                               zw * cRect.size.width,
                               zh * cRect.size.height);
        NSBezierPath *fpPath = [NSBezierPath bezierPathWithRoundedRect:fp xRadius:3 yRadius:3];
        [[NSColor.controlAccentColor colorWithAlphaComponent:(editingBox ? 0.52 : 0.36)] setFill];
        [fpPath fill];
        [NSColor.controlAccentColor setStroke];
        fpPath.lineWidth = editingBox ? 2.0 : 1.5;
        [fpPath stroke];

        if (fp.size.width > 42 && fp.size.height > 20) {
            NSString *pct = [NSString stringWithFormat:@"%.0f%% × %.0f%%", zw * 100.0, zh * 100.0];
            NSDictionary *pAttrs = @{
                NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:10.5 weight:NSFontWeightSemibold],
                NSForegroundColorAttributeName: [NSColor.whiteColor colorWithAlphaComponent:0.95]
            };
            NSSize ps = [pct sizeWithAttributes:pAttrs];
            [pct drawAtPoint:NSMakePoint(NSMidX(fp) - ps.width / 2.0, NSMidY(fp) - ps.height / 2.0)
              withAttributes:pAttrs];
        }

        // Draw 8 resize knobs around the selected box
        if (!isHoverPreview) {
            for (NSValue *v in [self boxHandlePointsForFootprint:fp]) {
                NSPoint hp = [v pointValue];
                NSBezierPath *knob = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(hp.x - 4.0, hp.y - 4.0, 8, 8)];
                [NSColor.whiteColor setFill];
                [knob fill];
                [NSColor.controlAccentColor setStroke];
                knob.lineWidth = 1.0;
                [knob stroke];
            }
        }
    }

    // Draw Colored Edge Trigger Bars along Top, Bottom, Left, Right
    NSArray<NSString *> *edges = @[@"top", @"bottom", @"left", @"right"];
    NSDictionary *edgeColorOffsets = @{@"top": @0, @"left": @1, @"right": @2, @"bottom": @3};
    for (NSString *edge in edges) {
        NSArray *bars = [self barsForEdge:edge];
        BOOL horiz = ([edge isEqualToString:@"top"] || [edge isEqualToString:@"bottom"]);
        NSUInteger baseOff = [edgeColorOffsets[edge] unsignedIntegerValue];
        for (NSUInteger i = 0; i < bars.count; i++) {
            NSDictionary *b = bars[i];
            NSString *selID = [self selectionIDForBar:b edge:edge count:bars.count];
            BOOL isSel = [self.selectedArea isEqualToString:selID];
            BOOL isHov = [self.hoveredArea isEqualToString:selID];
            BOOL isDis = RZIsDisabledAction(b[@"action"]);
            NSRect br = [self rectForBar:b edge:edge inScreen:sRect];
            br = horiz ? NSInsetRect(br, 1.0, 0.0) : NSInsetRect(br, 0.0, 1.0);

            NSColor *baseCol = [self paletteColorForIndex:(bars.count > 1 ? i : baseOff)];
            NSBezierPath *bp = [NSBezierPath bezierPathWithRoundedRect:br xRadius:4 yRadius:4];
            if (isDis) {
                [[NSColor colorWithCalibratedWhite:0.16 alpha:0.9] setFill];
                [bp fill];
                [isSel ? NSColor.whiteColor : [NSColor colorWithCalibratedWhite:0.42 alpha:0.8] setStroke];
                bp.lineWidth = isSel ? 1.8 : 1.0;
                [bp stroke];
            } else {
                [[baseCol colorWithAlphaComponent:(isSel ? 0.92 : (isHov ? 0.78 : 0.58))] setFill];
                [bp fill];
                [isSel ? NSColor.whiteColor : [baseCol colorWithAlphaComponent:0.95] setStroke];
                bp.lineWidth = isSel ? 2.0 : 1.0;
                [bp stroke];
            }

            // Short label inside the bar
            NSString *lbl = horiz
                ? RZShortSnapLabel(b[@"action"], b[@"rect"])
                : (isDis ? @"—" : (bars.count > 1 ? [NSString stringWithFormat:@"%lu", (unsigned long)(i + 1)]
                                                 : ([edge isEqualToString:@"left"] ? @"←" : @"→")));
            if ((horiz && br.size.width >= 20) || (!horiz && br.size.height >= 16)) {
                NSDictionary *tAttrs = @{
                    NSFontAttributeName: [NSFont systemFontOfSize:(horiz ? 9.5 : 10.0) weight:NSFontWeightBold],
                    NSForegroundColorAttributeName: isDis
                        ? [NSColor colorWithCalibratedWhite:0.65 alpha:1.0]
                        : [NSColor.whiteColor colorWithAlphaComponent:0.96]
                };
                NSSize ts = [lbl sizeWithAttributes:tAttrs];
                if (ts.width <= br.size.width - 2 || !horiz) {
                    [lbl drawAtPoint:NSMakePoint(floor(NSMidX(br) - ts.width / 2.0),
                                                 floor(NSMidY(br) - ts.height / 2.0 - 0.5))
                      withAttributes:tAttrs];
                }
            }

            // Draw subtle grip ticks at start/end so users see handles are draggable
            if (horiz) {
                [[NSColor.whiteColor colorWithAlphaComponent:0.65] setFill];
                if (i == 0) NSRectFill(NSMakeRect(NSMinX(br) + 1.5, NSMinY(br) + 3.5, 1.5, br.size.height - 7.0));
                NSRectFill(NSMakeRect(NSMaxX(br) - 3.0, NSMinY(br) + 3.5, 1.5, br.size.height - 7.0));
            } else {
                [[NSColor.whiteColor colorWithAlphaComponent:0.65] setFill];
                if (i == 0) NSRectFill(NSMakeRect(NSMinX(br) + 3.5, NSMinY(br) + 1.5, br.size.width - 7.0, 1.5));
                NSRectFill(NSMakeRect(NSMinX(br) + 3.5, NSMaxY(br) - 3.0, br.size.width - 7.0, 1.5));
            }
        }
    }

    // Draw 4 Corner Pills (↖ ↗ ↙ ↘)
    NSDictionary<NSString *, NSValue *> *corners = [self cornerRectsInScreen:sRect];
    NSDictionary *cSyms = @{@"tl": @"↖", @"tr": @"↗", @"bl": @"↙", @"br": @"↘"};
    for (NSString *cid in @[@"tl", @"tr", @"bl", @"br"]) {
        NSRect cr = [corners[cid] rectValue];
        BOOL isSel = [self.selectedArea isEqualToString:cid];
        BOOL isHov = [self.hoveredArea isEqualToString:cid];
        NSDictionary *z = RZZoneForArea(cid, self.isPortrait, self.snapping, self.templateZones, 0.5);
        BOOL isDis = (z == nil);
        NSBezierPath *cp = [NSBezierPath bezierPathWithRoundedRect:cr xRadius:5 yRadius:5];
        if (isDis) {
            [[NSColor colorWithCalibratedWhite:0.15 alpha:0.9] setFill];
            [cp fill];
            [isSel ? NSColor.whiteColor : [NSColor colorWithCalibratedWhite:0.38 alpha:0.7] setStroke];
        } else {
            NSColor *col = [NSColor colorWithCalibratedRed:0.32 green:0.42 blue:0.62 alpha:1.0];
            [(isSel ? NSColor.controlAccentColor : (isHov ? [NSColor.controlAccentColor colorWithAlphaComponent:0.75] : col)) setFill];
            [cp fill];
            [isSel ? NSColor.whiteColor : [NSColor colorWithCalibratedWhite:0.7 alpha:0.6] setStroke];
        }
        cp.lineWidth = isSel ? 2.0 : 1.0;
        [cp stroke];

        NSString *sym = isDis ? @"—" : cSyms[cid];
        NSDictionary *attrs = @{
            NSFontAttributeName: [NSFont systemFontOfSize:10.5 weight:NSFontWeightBold],
            NSForegroundColorAttributeName: isDis ? [NSColor colorWithCalibratedWhite:0.55 alpha:1.0] : NSColor.whiteColor
        };
        NSSize ts = [sym sizeWithAttributes:attrs];
        [sym drawAtPoint:NSMakePoint(floor(NSMidX(cr) - ts.width / 2.0), floor(NSMidY(cr) - ts.height / 2.0 - 0.5))
          withAttributes:attrs];
    }

    // Live percentage indicator while dragging an edge divider
    if (self.dragMode == RZScreenDragEdgeHandle && self.liveEdgeBars && self.dragBarIdx >= 0 &&
        self.dragBarIdx < (NSInteger)self.liveEdgeBars.count) {
        NSDictionary *b = self.liveEdgeBars[self.dragBarIdx];
        NSString *txt = [NSString stringWithFormat:@"Band #%ld: %.0f%% – %.0f%%",
                         (long)(self.dragBarIdx + 1),
                         [b[@"start"] doubleValue] * 100.0,
                         [b[@"end"] doubleValue] * 100.0];
        NSDictionary *attrs = @{
            NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:10 weight:NSFontWeightSemibold],
            NSForegroundColorAttributeName: NSColor.whiteColor
        };
        NSSize ts = [txt sizeWithAttributes:attrs];
        NSRect pill = NSMakeRect(NSMidX(cRect) - ts.width / 2.0 - 8, NSMinY(cRect) + 6, ts.width + 16, ts.height + 6);
        [[NSColor.blackColor colorWithAlphaComponent:0.75] setFill];
        [[NSBezierPath bezierPathWithRoundedRect:pill xRadius:4 yRadius:4] fill];
        [txt drawAtPoint:NSMakePoint(pill.origin.x + 8, pill.origin.y + 3) withAttributes:attrs];
    }
}

- (void)mouseDown:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    self.dragStartPoint = p;
    self.dragMode = RZScreenDragNone;
    NSRect sr = [self screenRectForBezel:[self bezelRect]];
    NSRect cr = [self canvasRectForScreen:sr];

    // 1. Check edge bar handle / divider first
    NSString *hEdge = nil;
    NSInteger hIdx = -1, hPartner = -1;
    BOOL hIsEnd = NO;
    if ([self findEdgeHandleAtPoint:p outEdge:&hEdge outBarIdx:&hIdx outIsEnd:&hIsEnd outPartnerIdx:&hPartner]) {
        self.dragMode = RZScreenDragEdgeHandle;
        self.dragEdge = hEdge;
        self.liveEdgeBars = [[NSMutableArray alloc] init];
        for (NSDictionary *d in RZEffectiveEdgeBarsForEdge(hEdge, self.isPortrait, self.snapping, self.templateZones)) {
            NSMutableDictionary *m = [d mutableCopy];
            if ([m[@"rect"] isKindOfClass:NSDictionary.class]) m[@"rect"] = [m[@"rect"] mutableCopy];
            [self.liveEdgeBars addObject:m];
        }
        self.dragBarIdx = hIdx;
        self.dragBarIsEnd = hIsEnd;
        self.dragPartnerBarIdx = hPartner;
        if (hIdx >= 0 && hIdx < (NSInteger)self.liveEdgeBars.count) {
            self.selectedArea = [@"pt:" stringByAppendingString:(self.liveEdgeBars[hIdx][@"id"] ?: @"")];
            [self setNeedsDisplay:YES];
        }
        return;
    }

    // 2. Check clicking a corner pill or edge bar
    NSString *hitArea = [self areaAtPoint:p];
    if (hitArea) {
        self.selectedArea = hitArea;
        [self setNeedsDisplay:YES];
        if (self.onAreaSelected) self.onAreaSelected(hitArea);
        return;
    }

    // 3. Inside target window canvas: resize handle, move box, or draw new box
    if (NSPointInRect(p, cr)) {
        NSDictionary *selZ = [self previewZoneForSelection:self.selectedArea];
        if (selZ) {
            NSRect curNorm = NSMakeRect([selZ[@"x"] doubleValue], [selZ[@"y"] doubleValue],
                                        [selZ[@"w"] doubleValue], [selZ[@"h"] doubleValue]);
            NSRect fp = NSMakeRect(cr.origin.x + curNorm.origin.x * cr.size.width,
                                   cr.origin.y + curNorm.origin.y * cr.size.height,
                                   curNorm.size.width * cr.size.width,
                                   curNorm.size.height * cr.size.height);
            NSInteger bHandle = [self boxHandleAtPoint:p forFootprint:fp];
            if (bHandle >= 0) {
                self.dragMode = RZScreenDragBoxHandle;
                self.dragBoxHandleIdx = bHandle;
                self.dragInitialNormRect = curNorm;
                self.liveDragRect = curNorm;
                return;
            }
            if (!(event.modifierFlags & NSEventModifierFlagOption) &&
                NSPointInRect(p, NSInsetRect(fp, 4, 4)) &&
                (curNorm.size.width < 0.99 || curNorm.size.height < 0.99)) {
                self.dragMode = RZScreenDragBoxMove;
                self.dragInitialNormRect = curNorm;
                self.liveDragRect = curNorm;
                return;
            }
        }
        self.dragMode = RZScreenDragBoxDraw;
        double x0 = MIN(MAX((p.x - cr.origin.x) / cr.size.width, 0.0), 1.0);
        double y0 = MIN(MAX((p.y - cr.origin.y) / cr.size.height, 0.0), 1.0);
        self.liveDragRect = NSMakeRect(x0, y0, 0.05, 0.05);
    }
}

- (void)mouseDragged:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    NSRect sr = [self screenRectForBezel:[self bezelRect]];
    NSRect cr = [self canvasRectForScreen:sr];
    double step = (event.modifierFlags & NSEventModifierFlagOption) ? 100.0 : 20.0;

    if (self.dragMode == RZScreenDragEdgeHandle && self.liveEdgeBars && self.dragBarIdx >= 0 &&
        self.dragBarIdx < (NSInteger)self.liveEdgeBars.count) {
        BOOL horiz = ([self.dragEdge isEqualToString:@"top"] || [self.dragEdge isEqualToString:@"bottom"]);
        CGFloat cornerX = 33.5, cornerY = 27.5;
        CGFloat trackStart = horiz ? (NSMinX(sr) + cornerX) : (NSMinY(sr) + cornerY);
        CGFloat trackLen = MAX(10.0, horiz ? (sr.size.width - 2.0 * cornerX) : (sr.size.height - 2.0 * cornerY));
        double t = (((horiz ? p.x : p.y) - trackStart) / trackLen);
        t = round(MIN(MAX(t, 0.0), 1.0) * step) / step;

        NSMutableDictionary *bar = self.liveEdgeBars[self.dragBarIdx];
        if (self.dragPartnerBarIdx >= 0 && self.dragPartnerBarIdx < (NSInteger)self.liveEdgeBars.count) {
            NSMutableDictionary *partner = self.liveEdgeBars[self.dragPartnerBarIdx];
            double minT = [bar[@"start"] doubleValue] + 0.05;
            double maxT = [partner[@"end"] doubleValue] - 0.05;
            if (maxT >= minT) {
                t = MIN(MAX(t, minT), maxT);
                bar[@"end"] = @(t);
                partner[@"start"] = @(t);
            }
        } else if (self.dragBarIsEnd) {
            double minT = [bar[@"start"] doubleValue] + 0.05;
            double maxT = (self.dragBarIdx + 1 < (NSInteger)self.liveEdgeBars.count)
                ? [self.liveEdgeBars[self.dragBarIdx + 1][@"start"] doubleValue] : 1.0;
            t = MIN(MAX(t, minT), maxT);
            bar[@"end"] = @(t);
        } else {
            double minT = (self.dragBarIdx > 0)
                ? [self.liveEdgeBars[self.dragBarIdx - 1][@"end"] doubleValue] : 0.0;
            double maxT = [bar[@"end"] doubleValue] - 0.05;
            t = MIN(MAX(t, minT), maxT);
            bar[@"start"] = @(t);
        }
        [self setNeedsDisplay:YES];
        return;
    }

    if (self.dragMode == RZScreenDragBoxHandle) {
        double nx = MIN(MAX((p.x - cr.origin.x) / cr.size.width, 0.0), 1.0);
        double ny = MIN(MAX((p.y - cr.origin.y) / cr.size.height, 0.0), 1.0);
        nx = round(nx * step) / step;
        ny = round(ny * step) / step;
        double l = NSMinX(self.dragInitialNormRect), r = NSMaxX(self.dragInitialNormRect);
        double t = NSMinY(self.dragInitialNormRect), b = NSMaxY(self.dragInitialNormRect);
        NSInteger h = self.dragBoxHandleIdx;
        if (h == 0 || h == 6 || h == 7) l = MIN(nx, r - 0.05);
        if (h == 2 || h == 3 || h == 4) r = MAX(nx, l + 0.05);
        if (h == 0 || h == 1 || h == 2) t = MIN(ny, b - 0.05);
        if (h == 4 || h == 5 || h == 6) b = MAX(ny, t + 0.05);
        self.liveDragRect = NSMakeRect(l, t, MAX(0.05, r - l), MAX(0.05, b - t));
        [self setNeedsDisplay:YES];
        return;
    }

    if (self.dragMode == RZScreenDragBoxMove) {
        double dx = (p.x - self.dragStartPoint.x) / cr.size.width;
        double dy = (p.y - self.dragStartPoint.y) / cr.size.height;
        double w = self.dragInitialNormRect.size.width;
        double h = self.dragInitialNormRect.size.height;
        double nx = round(MIN(MAX(self.dragInitialNormRect.origin.x + dx, 0.0), 1.0 - w) * step) / step;
        double ny = round(MIN(MAX(self.dragInitialNormRect.origin.y + dy, 0.0), 1.0 - h) * step) / step;
        self.liveDragRect = NSMakeRect(nx, ny, w, h);
        [self setNeedsDisplay:YES];
        return;
    }

    if (self.dragMode == RZScreenDragBoxDraw && hypot(p.x - self.dragStartPoint.x, p.y - self.dragStartPoint.y) > 4.0) {
        double x0 = MIN(MAX((self.dragStartPoint.x - cr.origin.x) / cr.size.width, 0.0), 1.0);
        double y0 = MIN(MAX((self.dragStartPoint.y - cr.origin.y) / cr.size.height, 0.0), 1.0);
        double x1 = MIN(MAX((p.x - cr.origin.x) / cr.size.width, 0.0), 1.0);
        double y1 = MIN(MAX((p.y - cr.origin.y) / cr.size.height, 0.0), 1.0);
        double minX = round(MIN(x0, x1) * step) / step;
        double maxX = round(MAX(x0, x1) * step) / step;
        double minY = round(MIN(y0, y1) * step) / step;
        double maxY = round(MAX(y0, y1) * step) / step;
        double w = MAX(0.05, maxX - minX);
        double h = MAX(0.05, maxY - minY);
        if (minX + w > 1.0) minX = MAX(0.0, 1.0 - w);
        if (minY + h > 1.0) minY = MAX(0.0, 1.0 - h);
        self.liveDragRect = NSMakeRect(minX, minY, w, h);
        [self setNeedsDisplay:YES];
    }
}

- (void)mouseUp:(NSEvent *)event {
    RZScreenDragMode mode = self.dragMode;
    self.dragMode = RZScreenDragNone;

    if (mode == RZScreenDragEdgeHandle) {
        NSString *edge = self.dragEdge;
        NSArray *bars = [self.liveEdgeBars copy];
        NSString *selID = self.selectedArea;
        self.liveEdgeBars = nil;
        self.dragEdge = nil;
        if (self.onEdgeBarsChanged && edge.length && bars.count > 0) {
            self.onEdgeBarsChanged(edge, bars, selID);
        }
        [self setNeedsDisplay:YES];
        return;
    }

    if (mode == RZScreenDragBoxHandle || mode == RZScreenDragBoxMove ||
        (mode == RZScreenDragBoxDraw && hypot(
            [self convertPoint:event.locationInWindow fromView:nil].x - self.dragStartPoint.x,
            [self convertPoint:event.locationInWindow fromView:nil].y - self.dragStartPoint.y) > 4.0)) {
        NSString *targetSel = self.selectedArea.length ? self.selectedArea : @"top";
        if (self.onCustomRectDrawn) {
            self.onCustomRectDrawn(targetSel, self.liveDragRect);
        }
        [self setNeedsDisplay:YES];
    }
}

- (void)rightMouseDown:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    NSString *clicked = [self areaAtPoint:p];
    if (clicked) {
        self.selectedArea = clicked;
        [self setNeedsDisplay:YES];
        if (self.onAreaSelected) self.onAreaSelected(clicked);
        if (self.onAreaMenuRequested) self.onAreaMenuRequested(clicked, p);
    }
}

@end

#pragma mark - Monitors UI Controller

static NSArray<NSArray<NSString *> *> *RZOptionsForArea(NSString *area, BOOL isPortrait) {
    if ([area hasPrefix:@"pt:"]) {
        return @[
            @[@"Custom Rect (X, Y, W, H)…", @"custom"],
            @[@"Left Third (1/3)", @"leftThird"],
            @[@"Left Two-Thirds (2/3)", @"leftTwoThirds"],
            @[@"Center Third (1/3)", @"centerThird"],
            @[@"Right Two-Thirds (2/3)", @"rightTwoThirds"],
            @[@"Right Third (1/3)", @"rightThird"],
            @[@"Left Half", @"leftHalf"],
            @[@"Right Half", @"rightHalf"],
            @[@"Top Half", @"topHalf"],
            @[@"Bottom Half", @"bottomHalf"],
            @[@"Top Third (1/3)", @"topThird"],
            @[@"Top Two-Thirds (2/3)", @"topTwoThirds"],
            @[@"Bottom Third (1/3)", @"bottomThird"],
            @[@"Bottom Two-Thirds (2/3)", @"bottomTwoThirds"],
            @[@"Top-Left Quarter", @"tlQuarter"],
            @[@"Top-Right Quarter", @"trQuarter"],
            @[@"Bottom-Left Quarter", @"blQuarter"],
            @[@"Bottom-Right Quarter", @"brQuarter"],
            @[@"Maximize (Full Screen)", @"maximize"],
            @[@"— (Do Nothing)", @"none"]
        ];
    }
    if ([area isEqualToString:@"top"]) {
        if (isPortrait) {
            return @[
                @[@"Top Half (Default)", @"topHalf"],
                @[@"Maximize (Full Screen)", @"maximize"],
                @[@"Top Third (1/3)", @"topThird"],
                @[@"Top Two-Thirds (2/3)", @"topTwoThirds"],
                @[@"Follow Grid Template", @"template"],
                @[@"Custom Rect (X, Y, W, H)…", @"custom"],
                @[@"— (Do Nothing)", @"none"]
            ];
        } else {
            return @[
                @[@"Maximize (Default)", @"maximize"],
                @[@"Top Half", @"topHalf"],
                @[@"Top Third (1/3)", @"topThird"],
                @[@"Top Two-Thirds (2/3)", @"topTwoThirds"],
                @[@"Follow Grid Template", @"template"],
                @[@"Custom Rect (X, Y, W, H)…", @"custom"],
                @[@"— (Do Nothing)", @"none"]
            ];
        }
    } else if ([area isEqualToString:@"bottom"]) {
        if (isPortrait) {
            return @[
                @[@"Bottom Half (Default)", @"bottomHalf"],
                @[@"Horizontal Thirds", @"thirds"],
                @[@"Bottom Third (1/3)", @"bottomThird"],
                @[@"Bottom Two-Thirds (2/3)", @"bottomTwoThirds"],
                @[@"Follow Grid Template", @"template"],
                @[@"Custom Rect (X, Y, W, H)…", @"custom"],
                @[@"— (Do Nothing)", @"none"]
            ];
        } else {
            return @[
                @[@"Horizontal Thirds (Default)", @"thirds"],
                @[@"Bottom Half", @"bottomHalf"],
                @[@"Bottom Third (1/3)", @"bottomThird"],
                @[@"Bottom Two-Thirds (2/3)", @"bottomTwoThirds"],
                @[@"Follow Grid Template", @"template"],
                @[@"Custom Rect (X, Y, W, H)…", @"custom"],
                @[@"— (Do Nothing)", @"none"]
            ];
        }
    } else if ([area isEqualToString:@"left"]) {
        return @[
            @[@"Left Half (Default)", @"leftHalf"],
            @[@"Follow Grid Template", @"template"],
            @[@"Custom Rect (X, Y, W, H)…", @"custom"],
            @[@"— (Do Nothing)", @"none"]
        ];
    } else if ([area isEqualToString:@"right"]) {
        return @[
            @[@"Right Half (Default)", @"rightHalf"],
            @[@"Follow Grid Template", @"template"],
            @[@"Custom Rect (X, Y, W, H)…", @"custom"],
            @[@"— (Do Nothing)", @"none"]
        ];
    } else {
        // Corners: tl, tr, bl, br
        return @[
            @[@"Quarters (1/2 × 1/2)", @"quarters"],
            @[@"Top Half", @"topHalf"],
            @[@"Bottom Half", @"bottomHalf"],
            @[@"Left Half", @"leftHalf"],
            @[@"Right Half", @"rightHalf"],
            @[@"Maximize (Full Screen)", @"maximize"],
            @[@"Follow Grid Template", @"template"],
            @[@"Custom Rect (X, Y, W, H)…", @"custom"],
            @[@"— (Do Nothing)", @"none"]
        ];
    }
}

@interface RZMonitorsUI ()
@property (nonatomic, strong) NSView *view;
@property (nonatomic, strong) NSPopUpButton *targetPopup;
@property (nonatomic, strong) NSSegmentedControl *orientationSeg;
@property (nonatomic, strong) NSTextField *targetDescLabel;
@property (nonatomic, strong) NSButton *revertButton;
@property (nonatomic, strong) RZInteractiveScreenView *screenView;
@property (nonatomic, strong) NSTextField *statusLabel;

// Inspector
@property (nonatomic, strong) NSTextField *inspectorHeader;
@property (nonatomic, strong) NSPopUpButton *inspectorActionPopup;
@property (nonatomic, strong) NSTextField *inspectorDesc;
@property (nonatomic, strong) NSView *customRectContainer;
@property (nonatomic, strong) NSTextField *rectXField;
@property (nonatomic, strong) NSTextField *rectYField;
@property (nonatomic, strong) NSTextField *rectWField;
@property (nonatomic, strong) NSTextField *rectHField;

// Edge snap bands
@property (nonatomic, strong) NSView *edgeBandsContainer;
@property (nonatomic, strong) NSView *edgeInitRow;
@property (nonatomic, strong) NSButton *splitEdgeButton;
@property (nonatomic, strong) NSButton *splitThirdsButton;
@property (nonatomic, strong) NSView *edgePointRow;
@property (nonatomic, strong) NSTextField *epStartField;
@property (nonatomic, strong) NSTextField *epEndField;

// Presets
@property (nonatomic, strong) NSButton *presetHalvesButton;
@property (nonatomic, strong) NSButton *presetStandardButton;
@property (nonatomic, strong) NSButton *presetSideButton;

// Zone Grid (Optional ⌘-Drag)
@property (nonatomic, strong) NSPopUpButton *gridTemplatePopup;
@property (nonatomic, strong) NSButton *editGridsButton;

@property (nonatomic, copy) NSString *selectedDisplayID;
@property (nonatomic) BOOL isPortrait;
@end

@implementation RZMonitorsUI

+ (instancetype)shared {
    static RZMonitorsUI *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [RZMonitorsUI new]; });
    return s;
}

- (NSView *)viewRefreshed {
    if (!self.view) [self build];
    [self refresh];
    return self.view;
}

- (void)build {
    const CGFloat width = 920;
    NSView *c = [[RZFlippedView alloc] initWithFrame:NSMakeRect(0, 0, width, 560)];
    c.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;

    CGFloat padX = 22;
    CGFloat y = 14;

    // Header title & description
    NSTextField *title = [NSTextField labelWithString:@"Monitors & Window Snapping"];
    title.font = [NSFont boldSystemFontOfSize:14];
    title.frame = NSMakeRect(padX, y, width - 2 * padX, 20);
    [c addSubview:title];
    y += 22;

    NSTextField *desc = [NSTextField wrappingLabelWithString:
        @"Colored bars show active snap regions along each screen edge. Click any bar or corner to inspect or customize; drag bar handles along edges to resize trigger zones."];
    desc.font = [NSFont systemFontOfSize:11];
    desc.textColor = NSColor.secondaryLabelColor;
    desc.frame = NSMakeRect(padX, y, width - 2 * padX, 28);
    [c addSubview:desc];
    y += 32;

    // Target monitor selector row
    NSTextField *targetLbl = [NSTextField labelWithString:@"Monitor:"];
    targetLbl.font = [NSFont boldSystemFontOfSize:12];
    targetLbl.frame = NSMakeRect(padX, y + 2, 60, 20);
    [c addSubview:targetLbl];

    self.targetPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(padX + 62, y, 264, 26) pullsDown:NO];
    self.targetPopup.target = self;
    self.targetPopup.action = @selector(targetPopupChanged:);
    [c addSubview:self.targetPopup];

    self.orientationSeg = [NSSegmentedControl segmentedControlWithLabels:@[@"Auto", @"Landscape", @"Portrait"]
                                                            trackingMode:NSSegmentSwitchTrackingSelectOne
                                                                  target:self
                                                                  action:@selector(orientationSegChanged:)];
    self.orientationSeg.frame = NSMakeRect(padX + 332, y + 1, 192, 24);
    self.orientationSeg.font = [NSFont systemFontOfSize:11];
    self.orientationSeg.hidden = YES;
    [c addSubview:self.orientationSeg];

    self.revertButton = [NSButton buttonWithTitle:@"Revert to Default" target:self action:@selector(revertClicked:)];
    self.revertButton.bezelStyle = NSBezelStyleRounded;
    self.revertButton.frame = NSMakeRect(padX + 532, y - 1, 130, 26);
    self.revertButton.hidden = YES;
    [c addSubview:self.revertButton];
    y += 28;

    self.targetDescLabel = [NSTextField labelWithString:@""];
    self.targetDescLabel.font = [NSFont systemFontOfSize:11];
    self.targetDescLabel.textColor = NSColor.secondaryLabelColor;
    self.targetDescLabel.frame = NSMakeRect(padX, y, width - 2 * padX, 18);
    [c addSubview:self.targetDescLabel];
    y += 22;

    CGFloat contentTopY = y;

    // LEFT COLUMN: Enlarged Interactive Screen View
    CGFloat screenW = 456;
    CGFloat screenH = 316;
    self.screenView = [[RZInteractiveScreenView alloc] initWithFrame:NSMakeRect(padX, contentTopY, screenW, screenH)];
    __weak typeof(self) ws = self;
    self.screenView.onAreaSelected = ^(NSString *area) {
        [ws selectArea:area];
    };
    self.screenView.onAreaMenuRequested = ^(NSString *area, NSPoint location) {
        [ws showMenuForArea:area atPoint:location];
    };
    self.screenView.onCustomRectDrawn = ^(NSString *area, NSRect normRect) {
        [ws applyCustomRect:normRect forSelection:area];
    };
    self.screenView.onEdgeBarsChanged = ^(NSString *edge, NSArray<NSDictionary *> *bars, NSString *selectID) {
        [ws commitEdgeBars:bars forEdge:edge selectingID:selectID];
    };
    [c addSubview:self.screenView];

    self.statusLabel = [NSTextField labelWithString:@""];
    self.statusLabel.font = [NSFont systemFontOfSize:11];
    self.statusLabel.textColor = NSColor.secondaryLabelColor;
    self.statusLabel.alignment = NSTextAlignmentCenter;
    self.statusLabel.frame = NSMakeRect(padX, contentTopY + screenH + 6, screenW, 20);
    [c addSubview:self.statusLabel];

    NSTextField *dragTip = [NSTextField wrappingLabelWithString:
        @"Drag edge bar ends to move trigger zones · Drag handles inside the box (or draw a box) to set custom window size."];
    dragTip.font = [NSFont systemFontOfSize:10];
    dragTip.textColor = NSColor.tertiaryLabelColor;
    dragTip.alignment = NSTextAlignmentCenter;
    dragTip.frame = NSMakeRect(padX, contentTopY + screenH + 26, screenW, 30);
    [c addSubview:dragTip];

    // RIGHT COLUMN: Inspector Card, Presets, Zone Grid
    CGFloat rcX = padX + screenW + 24;
    CGFloat rcW = width - rcX - padX;
    CGFloat curY = contentTopY;

    // 1. Selected Area Inspector
    self.inspectorHeader = [NSTextField labelWithString:@"Selected: Top-Left Corner (↖)"];
    self.inspectorHeader.font = [NSFont boldSystemFontOfSize:13];
    self.inspectorHeader.frame = NSMakeRect(rcX, curY, rcW, 20);
    [c addSubview:self.inspectorHeader];
    curY += 26;

    NSTextField *actLbl = [NSTextField labelWithString:@"Snap Action:"];
    actLbl.font = [NSFont systemFontOfSize:12];
    actLbl.frame = NSMakeRect(rcX, curY + 2, 85, 20);
    [c addSubview:actLbl];

    self.inspectorActionPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(rcX + 88, curY, rcW - 88, 26) pullsDown:NO];
    self.inspectorActionPopup.target = self;
    self.inspectorActionPopup.action = @selector(inspectorActionChanged:);
    [c addSubview:self.inspectorActionPopup];
    curY += 28;

    self.inspectorDesc = [NSTextField labelWithString:@""];
    self.inspectorDesc.font = [NSFont systemFontOfSize:11];
    self.inspectorDesc.textColor = NSColor.controlAccentColor;
    self.inspectorDesc.frame = NSMakeRect(rcX, curY, rcW, 18);
    [c addSubview:self.inspectorDesc];
    curY += 22;

    NSTextField *(^makePctField)(NSView *, CGFloat, CGFloat, SEL) = ^NSTextField *(NSView *parent, CGFloat fx, CGFloat fw, SEL act) {
        NSTextField *f = [NSTextField textFieldWithString:@"0"];
        f.frame = NSMakeRect(fx, 0, fw, 22);
        f.alignment = NSTextAlignmentCenter;
        f.target = self;
        f.action = act;
        ((NSTextFieldCell *)f.cell).sendsActionOnEndEditing = YES;
        [parent addSubview:f];
        return f;
    };

    // Custom Rect container (X%, Y%, W%, H%)
    self.customRectContainer = [[RZFlippedView alloc] initWithFrame:NSMakeRect(rcX, curY, rcW, 26)];
    [c addSubview:self.customRectContainer];

    CGFloat csX = 0;
    NSArray *axisLabels = @[@"X:", @"Y:", @"W:", @"H:"];
    NSMutableArray<NSTextField *> *rectFields = [NSMutableArray array];
    for (NSUInteger i = 0; i < axisLabels.count; i++) {
        NSTextField *lbl = [NSTextField labelWithString:axisLabels[i]];
        lbl.font = [NSFont systemFontOfSize:11 weight:NSFontWeightMedium];
        lbl.frame = NSMakeRect(csX, 3, 18, 18);
        [self.customRectContainer addSubview:lbl];
        csX += 18;

        NSTextField *tf = makePctField(self.customRectContainer, csX, 42, @selector(customRectFieldsChanged));
        [rectFields addObject:tf];
        csX += 44;

        NSTextField *pct = [NSTextField labelWithString:@"%"];
        pct.font = [NSFont systemFontOfSize:11];
        pct.textColor = NSColor.secondaryLabelColor;
        pct.frame = NSMakeRect(csX, 3, 16, 18);
        [self.customRectContainer addSubview:pct];
        csX += 20;
    }
    self.rectXField = rectFields[0];
    self.rectYField = rectFields[1];
    self.rectWField = rectFields[2];
    self.rectHField = rectFields[3];
    self.customRectContainer.hidden = YES;
    curY += 30;

    // Edge Snap Bands container (split edge / edit selected band range)
    self.edgeBandsContainer = [[RZFlippedView alloc] initWithFrame:NSMakeRect(rcX, curY, rcW, 28)];
    [c addSubview:self.edgeBandsContainer];

    self.edgeInitRow = [[RZFlippedView alloc] initWithFrame:self.edgeBandsContainer.bounds];
    self.splitEdgeButton = [NSButton buttonWithTitle:@"+ Split Edge into Snap Points" target:self action:@selector(splitEdgeClicked:)];
    self.splitEdgeButton.bezelStyle = NSBezelStyleRounded;
    self.splitEdgeButton.frame = NSMakeRect(0, 1, 186, 24);
    [self.edgeInitRow addSubview:self.splitEdgeButton];

    self.splitThirdsButton = [NSButton buttonWithTitle:@"Customize 1/3 & 2/3 Bands…" target:self action:@selector(splitThirdsClicked:)];
    self.splitThirdsButton.bezelStyle = NSBezelStyleRounded;
    self.splitThirdsButton.frame = NSMakeRect(192, 1, 204, 24);
    [self.edgeInitRow addSubview:self.splitThirdsButton];
    [self.edgeBandsContainer addSubview:self.edgeInitRow];

    self.edgePointRow = [[RZFlippedView alloc] initWithFrame:self.edgeBandsContainer.bounds];
    NSTextField *epLbl = [NSTextField labelWithString:@"Edge Band:"];
    epLbl.font = [NSFont systemFontOfSize:11 weight:NSFontWeightMedium];
    epLbl.frame = NSMakeRect(0, 4, 64, 18);
    [self.edgePointRow addSubview:epLbl];

    self.epStartField = makePctField(self.edgePointRow, 66, 35, @selector(edgeBandRangeChanged));
    NSTextField *dash = [NSTextField labelWithString:@"–"];
    dash.frame = NSMakeRect(103, 4, 10, 18);
    [self.edgePointRow addSubview:dash];
    self.epEndField = makePctField(self.edgePointRow, 115, 35, @selector(edgeBandRangeChanged));
    NSTextField *epPct = [NSTextField labelWithString:@"%"];
    epPct.font = [NSFont systemFontOfSize:11];
    epPct.textColor = NSColor.secondaryLabelColor;
    epPct.frame = NSMakeRect(152, 4, 14, 18);
    [self.edgePointRow addSubview:epPct];

    NSButton *splitBtn = [NSButton buttonWithTitle:@"+ Split" target:self action:@selector(splitSelectedEdgePointClicked:)];
    splitBtn.bezelStyle = NSBezelStyleRounded;
    splitBtn.frame = NSMakeRect(170, 1, 62, 24);
    [self.edgePointRow addSubview:splitBtn];

    NSButton *delBtn = [NSButton buttonWithTitle:@"Delete" target:self action:@selector(deleteEdgePointClicked:)];
    delBtn.bezelStyle = NSBezelStyleRounded;
    delBtn.frame = NSMakeRect(236, 1, 66, 24);
    [self.edgePointRow addSubview:delBtn];

    NSButton *rstBtn = [NSButton buttonWithTitle:@"Reset Edge" target:self action:@selector(resetEdgePointsClicked:)];
    rstBtn.bezelStyle = NSBezelStyleRounded;
    rstBtn.frame = NSMakeRect(306, 1, 90, 24);
    [self.edgePointRow addSubview:rstBtn];
    [self.edgeBandsContainer addSubview:self.edgePointRow];

    self.edgeBandsContainer.hidden = YES;
    curY += 34;

    // Separator
    NSBox *sep1 = [[NSBox alloc] initWithFrame:NSMakeRect(rcX, curY, rcW, 1)];
    sep1.boxType = NSBoxSeparator;
    [c addSubview:sep1];
    curY += 14;

    // 2. Quick Presets
    NSTextField *presetTitle = [NSTextField labelWithString:@"Quick Presets (1-Click Setup)"];
    presetTitle.font = [NSFont boldSystemFontOfSize:12];
    presetTitle.frame = NSMakeRect(rcX, curY, rcW, 18);
    [c addSubview:presetTitle];
    curY += 24;

    self.presetHalvesButton = [NSButton buttonWithTitle:@"⬒  Top / Bottom Halves" target:self action:@selector(presetHalvesClicked:)];
    self.presetHalvesButton.bezelStyle = NSBezelStyleRounded;
    self.presetHalvesButton.frame = NSMakeRect(rcX, curY, 192, 26);
    self.presetHalvesButton.toolTip = @"Split monitor into Top Half and Bottom Half (ideal for vertical displays).";
    [c addSubview:self.presetHalvesButton];

    self.presetStandardButton = [NSButton buttonWithTitle:@"⊞  Quarters & Halves" target:self action:@selector(presetStandardClicked:)];
    self.presetStandardButton.bezelStyle = NSBezelStyleRounded;
    self.presetStandardButton.frame = NSMakeRect(rcX + 200, curY, 196, 26);
    self.presetStandardButton.toolTip = @"Classic snapping: Corners to quarters, sides to halves, top to maximize.";
    [c addSubview:self.presetStandardButton];
    curY += 32;

    self.presetSideButton = [NSButton buttonWithTitle:@"◫  Left / Right Halves" target:self action:@selector(presetSideClicked:)];
    self.presetSideButton.bezelStyle = NSBezelStyleRounded;
    self.presetSideButton.frame = NSMakeRect(rcX, curY, 192, 26);
    self.presetSideButton.toolTip = @"Side-by-side splitting across edges and corners.";
    [c addSubview:self.presetSideButton];
    curY += 40;

    // Separator
    NSBox *sep2 = [[NSBox alloc] initWithFrame:NSMakeRect(rcX, curY, rcW, 1)];
    sep2.boxType = NSBoxSeparator;
    [c addSubview:sep2];
    curY += 14;

    // 3. Zone Grid (Optional ⌘-Drag)
    NSTextField *gridHeader = [NSTextField labelWithString:@"Zone Grid (Optional ⌘-Drag)"];
    gridHeader.font = [NSFont boldSystemFontOfSize:12];
    gridHeader.frame = NSMakeRect(rcX, curY, rcW, 18);
    [c addSubview:gridHeader];
    curY += 24;

    NSTextField *tmplLbl = [NSTextField labelWithString:@"Grid:"];
    tmplLbl.font = [NSFont systemFontOfSize:12];
    tmplLbl.frame = NSMakeRect(rcX, curY + 2, 40, 20);
    [c addSubview:tmplLbl];

    self.gridTemplatePopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(rcX + 42, curY, rcW - 162, 26) pullsDown:NO];
    self.gridTemplatePopup.target = self;
    self.gridTemplatePopup.action = @selector(gridTemplateChanged:);
    [c addSubview:self.gridTemplatePopup];

    self.editGridsButton = [NSButton buttonWithTitle:@"Edit Grids…" target:self action:@selector(openGridEditor:)];
    self.editGridsButton.bezelStyle = NSBezelStyleRounded;
    self.editGridsButton.frame = NSMakeRect(rcX + rcW - 114, curY - 1, 114, 26);
    [c addSubview:self.editGridsButton];
    curY += 30;

    NSTextField *gridDesc = [NSTextField wrappingLabelWithString:
        @"Hold ⌘ while dragging a window to reveal this multi-cell grid instead of edge snapping."];
    gridDesc.font = [NSFont systemFontOfSize:10];
    gridDesc.textColor = NSColor.secondaryLabelColor;
    gridDesc.frame = NSMakeRect(rcX, curY, rcW, 28);
    [c addSubview:gridDesc];

    self.view = c;
}

- (void)reloadTargetPopup {
    [self.targetPopup removeAllItems];

    NSArray<NSScreen *> *screens = NSScreen.screens;
    if (screens.count > 0) {
        for (NSUInteger i = 0; i < screens.count; i++) {
            NSScreen *s = screens[i];
            NSString *dID = RZDisplayIDForScreen(s);
            BOOL isPort = [RZStore.shared isPortraitForScreen:s];
            BOOL hasCustom = ([RZStore.shared customSnappingForDisplayID:dID] != nil);
            NSString *dName = RZDisplayNameForScreen(s, i);
            NSString *title = [NSString stringWithFormat:@"%@  %@%@ (%@ · %.0f×%.0f)",
                               isPort ? @"📱" : @"🖥",
                               dName,
                               (s == screens.firstObject) ? @" · Main" : @"",
                               hasCustom ? @"Custom" : (isPort ? @"Portrait Default" : @"Landscape Default"),
                               s.frame.size.width, s.frame.size.height];
            RZPopUpAddItem(self.targetPopup, title, dID);
        }
        [self.targetPopup.menu addItem:NSMenuItem.separatorItem];
    }

    RZPopUpAddItem(self.targetPopup, @"🖥  Landscape Displays (Default)", @"landscape");
    RZPopUpAddItem(self.targetPopup, @"📱  Portrait Displays (Default)", @"portrait");

    NSInteger selIdx = 0;
    if (self.selectedDisplayID.length) {
        for (NSInteger i = 0; i < self.targetPopup.numberOfItems; i++) {
            NSMenuItem *item = [self.targetPopup itemAtIndex:i];
            if ([item.representedObject isKindOfClass:NSString.class] &&
                [item.representedObject isEqualToString:self.selectedDisplayID]) {
                selIdx = i;
                break;
            }
        }
    } else {
        for (NSInteger i = 0; i < self.targetPopup.numberOfItems; i++) {
            NSMenuItem *item = [self.targetPopup itemAtIndex:i];
            if ([item.representedObject isKindOfClass:NSString.class] &&
                [item.representedObject isEqualToString:self.isPortrait ? @"portrait" : @"landscape"]) {
                selIdx = i;
                break;
            }
        }
    }
    [self.targetPopup selectItemAtIndex:selIdx];
}

- (void)refresh {
    if (!self.view) return;
    [self reloadTargetPopup];

    BOOL isDisplay = (self.selectedDisplayID.length > 0);
    BOOL isPort = self.isPortrait;
    NSScreen *matchedScreen = nil;
    if (isDisplay) {
        for (NSScreen *s in NSScreen.screens) {
            if ([RZDisplayIDForScreen(s) isEqualToString:self.selectedDisplayID]) {
                matchedScreen = s;
                isPort = [RZStore.shared isPortraitForScreen:s];
                self.isPortrait = isPort;
                break;
            }
        }
    }

    NSDictionary *eff = RZSnappingConfigForDisplay(self.selectedDisplayID, isPort, RZStore.shared.snapping);
    BOOL isCustom = isDisplay && [eff[@"isCustom"] boolValue];

    self.orientationSeg.hidden = !isDisplay;
    if (isDisplay) {
        NSDictionary *orientMap = RZStore.shared.snapping[@"displayOrientations"];
        NSString *ov = [orientMap isKindOfClass:NSDictionary.class] ? orientMap[self.selectedDisplayID] : nil;
        if ([ov isEqualToString:@"landscape"]) self.orientationSeg.selectedSegment = 1;
        else if ([ov isEqualToString:@"portrait"]) self.orientationSeg.selectedSegment = 2;
        else self.orientationSeg.selectedSegment = 0;

        self.revertButton.hidden = !isCustom;
        if (isCustom) {
            self.targetDescLabel.stringValue = @"Custom window snapping active for this display. Settings only apply to this monitor.";
        } else {
            NSString *defName = isPort ? @"Portrait Default" : @"Landscape Default";
            self.targetDescLabel.stringValue = [NSString stringWithFormat:@"Inheriting %@. Click any corner or preset below to customize for this monitor.", defName];
        }
    } else {
        self.revertButton.hidden = YES;
        self.targetDescLabel.stringValue = isPort
            ? @"Default window snapping for all portrait (vertical) monitors without custom settings."
            : @"Default window snapping for all landscape monitors without custom settings.";
    }

    // Screen preview
    self.screenView.isPortrait = isPort;
    if (matchedScreen) {
        self.screenView.aspectRatio = matchedScreen.frame.size.width / MAX(matchedScreen.frame.size.height, 1);
    } else {
        self.screenView.aspectRatio = isPort ? (10.0 / 16.0) : (16.0 / 10.0);
    }
    self.screenView.snapping = eff;
    if (!self.screenView.selectedArea.length) {
        self.screenView.selectedArea = @"top";
    }

    if (matchedScreen) {
        self.screenView.templateZones = [RZStore.shared activeForScreen:matchedScreen].zones;
    } else {
        self.screenView.templateZones = isPort
            ? (RZStore.shared.activePortraitUUID ? [RZStore.shared findUUID:RZStore.shared.activePortraitUUID].zones : RZStore.shared.active.zones)
            : RZStore.shared.active.zones;
    }
    [self.screenView setNeedsDisplay:YES];
    [self updateStatusLabel];
    [self updateInspector];

    // Grid template popup
    [self.gridTemplatePopup removeAllItems];
    if (isDisplay) {
        RZTemplate *defT = isPort
            ? (RZStore.shared.activePortraitUUID ? [RZStore.shared findUUID:RZStore.shared.activePortraitUUID] : RZStore.shared.active)
            : RZStore.shared.active;
        NSString *defTitle = [NSString stringWithFormat:@"Default (%@)", defT ? defT.name : @"Halves"];
        RZPopUpAddItem(self.gridTemplatePopup, defTitle, nil);
        [self.gridTemplatePopup.menu addItem:NSMenuItem.separatorItem];

        NSString *customUUID = [RZStore.shared customTemplateUUIDForDisplayID:self.selectedDisplayID];
        NSInteger mSel = 0;
        for (NSUInteger ti = 0; ti < RZStore.shared.templates.count; ti++) {
            RZTemplate *t = RZStore.shared.templates[ti];
            RZPopUpAddItem(self.gridTemplatePopup, t.name, nil);
            if (customUUID && [t.uuid isEqualToString:customUUID]) {
                mSel = (NSInteger)(ti + 2);
            }
        }
        [self.gridTemplatePopup selectItemAtIndex:mSel];
    } else if (isPort) {
        NSString *activeName = RZStore.shared.active.name;
        RZPopUpAddItem(self.gridTemplatePopup, [NSString stringWithFormat:@"(Same as Landscape: %@)", activeName], nil);
        [self.gridTemplatePopup.menu addItem:NSMenuItem.separatorItem];
        NSInteger pSel = 0;
        for (NSUInteger ti = 0; ti < RZStore.shared.templates.count; ti++) {
            RZTemplate *t = RZStore.shared.templates[ti];
            RZPopUpAddItem(self.gridTemplatePopup, t.name, nil);
            if (RZStore.shared.activePortraitUUID && [t.uuid isEqualToString:RZStore.shared.activePortraitUUID]) {
                pSel = (NSInteger)(ti + 2);
            }
        }
        [self.gridTemplatePopup selectItemAtIndex:pSel];
    } else {
        NSInteger lSel = 0;
        for (NSUInteger ti = 0; ti < RZStore.shared.templates.count; ti++) {
            RZTemplate *t = RZStore.shared.templates[ti];
            RZPopUpAddItem(self.gridTemplatePopup, t.name, nil);
            if ([t.uuid isEqualToString:RZStore.shared.activeUUID]) lSel = (NSInteger)ti;
        }
        [self.gridTemplatePopup selectItemAtIndex:lSel];
    }
}

- (void)targetPopupChanged:(NSPopUpButton *)sender {
    id rep = sender.selectedItem.representedObject;
    if ([rep isKindOfClass:NSString.class]) {
        NSString *s = (NSString *)rep;
        if ([s isEqualToString:@"landscape"]) {
            self.selectedDisplayID = nil;
            self.isPortrait = NO;
        } else if ([s isEqualToString:@"portrait"]) {
            self.selectedDisplayID = nil;
            self.isPortrait = YES;
        } else {
            self.selectedDisplayID = s;
            for (NSScreen *scr in NSScreen.screens) {
                if ([RZDisplayIDForScreen(scr) isEqualToString:s]) {
                    self.isPortrait = [RZStore.shared isPortraitForScreen:scr];
                    break;
                }
            }
        }
    }
    [self refresh];
}

- (void)orientationSegChanged:(NSSegmentedControl *)sender {
    if (!self.selectedDisplayID.length) return;
    NSInteger seg = sender.selectedSegment;
    NSMutableDictionary *orient = [RZStore.shared.snapping[@"displayOrientations"] isKindOfClass:NSMutableDictionary.class]
        ? RZStore.shared.snapping[@"displayOrientations"]
        : ([RZStore.shared.snapping[@"displayOrientations"] isKindOfClass:NSDictionary.class]
            ? [RZStore.shared.snapping[@"displayOrientations"] mutableCopy]
            : [NSMutableDictionary dictionary]);
    if (seg == 1)      orient[self.selectedDisplayID] = @"landscape";
    else if (seg == 2) orient[self.selectedDisplayID] = @"portrait";
    else               [orient removeObjectForKey:self.selectedDisplayID];

    if (orient.count > 0) RZStore.shared.snapping[@"displayOrientations"] = orient;
    else                  [RZStore.shared.snapping removeObjectForKey:@"displayOrientations"];

    [RZStore.shared save];
    [RZHotkeys.shared resetCycle];
    [self refresh];
    [gApp rebuildMenu];
}

- (void)selectDisplayID:(NSString *)dID {
    self.selectedDisplayID = dID;
    for (NSScreen *s in NSScreen.screens) {
        if ([RZDisplayIDForScreen(s) isEqualToString:dID]) {
            self.isPortrait = [RZStore.shared isPortraitForScreen:s];
            break;
        }
    }
    if (!self.view) [self build];
    [self reloadTargetPopup];
    [self refresh];
}

- (void)revertClicked:(NSButton *)sender {
    if (!self.selectedDisplayID.length) return;
    [RZStore.shared removeCustomSnappingForDisplayID:self.selectedDisplayID];
    [self reloadTargetPopup];
    [self refresh];
}

- (void)selectArea:(NSString *)area {
    self.screenView.selectedArea = area;
    [self.screenView setNeedsDisplay:YES];
    [self updateStatusLabel];
    [self updateInspector];
}

- (NSString *)displayNameForStandardArea:(NSString *)area {
    NSDictionary *names = @{
        @"tl": @"Top-Left Corner (↖)",
        @"top": @"Top Edge (↑)",
        @"tr": @"Top-Right Corner (↗)",
        @"left": @"Left Edge (←)",
        @"right": @"Right Edge (→)",
        @"bl": @"Bottom-Left Corner (↙)",
        @"bottom": @"Bottom Edge (↓)",
        @"br": @"Bottom-Right Corner (↘)"
    };
    return names[area] ?: area;
}

- (NSDictionary *)findEdgePoint:(NSString *)sel inEff:(NSDictionary *)eff outIndex:(NSUInteger *)outIdx {
    if (![sel hasPrefix:@"pt:"]) return nil;
    NSString *pid = [sel substringFromIndex:3];
    for (NSString *edge in @[@"top", @"bottom", @"left", @"right"]) {
        NSArray *bars = RZEffectiveEdgeBarsForEdge(edge, self.isPortrait, eff, self.screenView.templateZones);
        for (NSUInteger i = 0; i < bars.count; i++) {
            NSDictionary *pt = bars[i];
            if ([pt[@"id"] isEqualToString:pid]) {
                if (outIdx) *outIdx = i + 1;
                return pt;
            }
        }
    }
    return nil;
}

- (void)mutateSnapping:(void (^)(NSMutableDictionary *target, BOOL isDisplay, NSString *pfx))block {
    NSString *pfx = self.isPortrait ? @"portrait" : @"landscape";
    if (self.selectedDisplayID.length) {
        NSMutableDictionary *custom = [[RZStore.shared customSnappingForDisplayID:self.selectedDisplayID] mutableCopy];
        if (!custom) {
            custom = [RZSnappingConfigForDisplay(nil, self.isPortrait, RZStore.shared.snapping) mutableCopy];
            [custom removeObjectForKey:@"displays"];
            [custom removeObjectForKey:@"isCustom"];
        }
        block(custom, YES, pfx);
        [RZStore.shared setCustomSnapping:custom forDisplayID:self.selectedDisplayID];
    } else {
        block(RZStore.shared.snapping, NO, pfx);
        [RZStore.shared save];
    }
}

- (NSMutableDictionary *)mutableCustomRectsInTarget:(NSMutableDictionary *)target isDisplay:(BOOL)isDisplay pfx:(NSString *)pfx {
    NSString *key = isDisplay ? @"customRects" : [pfx stringByAppendingString:@"CustomRects"];
    NSMutableDictionary *cr = [target[key] isKindOfClass:NSMutableDictionary.class]
        ? target[key]
        : ([target[key] isKindOfClass:NSDictionary.class] ? [target[key] mutableCopy] : [NSMutableDictionary dictionary]);
    target[key] = cr;
    return cr;
}

- (NSMutableArray<NSMutableDictionary *> *)mutableEdgePointsInTarget:(NSMutableDictionary *)target isDisplay:(BOOL)isDisplay pfx:(NSString *)pfx {
    NSString *key = isDisplay ? @"edgePoints" : [pfx stringByAppendingString:@"EdgePoints"];
    NSMutableArray *pts = RZSanitizeEdgePoints(target[key]);
    target[key] = pts;
    return pts;
}

- (NSMutableArray<NSMutableDictionary *> *)ensureMaterializedEdgePointsForPointID:(NSString *)pid
                                                                        inTarget:(NSMutableDictionary *)target
                                                                       isDisplay:(BOOL)isDisplay
                                                                             pfx:(NSString *)pfx
                                                                       effBefore:(NSDictionary *)effBefore {
    NSMutableArray *pts = [self mutableEdgePointsInTarget:target isDisplay:isDisplay pfx:pfx];
    for (NSDictionary *p in pts) {
        if ([p[@"id"] isEqualToString:pid]) return pts;
    }
    // If the point was a synthetic bar (e.g. "bottom-2" from Horizontal Thirds or "<edge>-single"),
    // materialize that edge's effective bars into explicit edgePoints so edits persist.
    for (NSString *edge in @[@"top", @"bottom", @"left", @"right"]) {
        NSArray *effBars = RZEffectiveEdgeBarsForEdge(edge, self.isPortrait, effBefore, self.screenView.templateZones);
        BOOL matchesEdge = NO;
        for (NSDictionary *b in effBars) {
            if ([b[@"id"] isEqualToString:pid]) { matchesEdge = YES; break; }
        }
        if (matchesEdge) {
            [pts filterUsingPredicate:[NSPredicate predicateWithFormat:@"edge != %@", edge]];
            for (NSDictionary *b in effBars) {
                NSMutableDictionary *copy = [b mutableCopy];
                [copy removeObjectForKey:@"synthetic"];
                if ([copy[@"rect"] isKindOfClass:NSDictionary.class]) {
                    copy[@"rect"] = [copy[@"rect"] mutableCopy];
                }
                [pts addObject:copy];
            }
            break;
        }
    }
    return pts;
}

- (void)commitEdgeBars:(NSArray<NSDictionary *> *)bars forEdge:(NSString *)edge selectingID:(NSString *)selectID {
    if (!edge.length || !bars.count) return;
    [self mutateSnapping:^(NSMutableDictionary *target, BOOL isDisplay, NSString *pfx) {
        NSMutableArray *pts = [self mutableEdgePointsInTarget:target isDisplay:isDisplay pfx:pfx];
        [pts filterUsingPredicate:[NSPredicate predicateWithFormat:@"edge != %@", edge]];
        for (NSDictionary *b in bars) {
            NSMutableDictionary *clean = [b mutableCopy];
            [clean removeObjectForKey:@"synthetic"];
            if ([clean[@"rect"] isKindOfClass:NSDictionary.class]) {
                clean[@"rect"] = [clean[@"rect"] mutableCopy];
            }
            [pts addObject:clean];
        }
    }];
    if (selectID.length) {
        self.screenView.selectedArea = selectID;
    }
    [self refresh];
}

- (void)updateStatusLabel {
    NSString *area = self.screenView.selectedArea ?: @"top";
    NSDictionary *eff = RZSnappingConfigForDisplay(self.selectedDisplayID, self.isPortrait, RZStore.shared.snapping);
    NSUInteger edgeNum = 0;
    NSDictionary *pt = [self findEdgePoint:area inEff:eff outIndex:&edgeNum];
    NSString *name = pt
        ? [NSString stringWithFormat:@"%@ Band #%lu", [pt[@"edge"] capitalizedString], (unsigned long)edgeNum]
        : [self displayNameForStandardArea:area];
    NSDictionary *z = pt
        ? RZZoneForCustomOrAction(pt[@"action"] ?: @"custom", pt[@"rect"])
        : RZZoneForArea(area, self.isPortrait, eff, self.screenView.templateZones, 0.5);
    NSString *dim = z ? [NSString stringWithFormat:@"%.0f%% × %.0f%%", [z[@"w"] doubleValue] * 100.0, [z[@"h"] doubleValue] * 100.0] : @"— (Disabled)";
    self.statusLabel.stringValue = [NSString stringWithFormat:@"Active: %@ · Footprint: %@", name, dim];
}

- (void)updateInspector {
    NSDictionary *eff = RZSnappingConfigForDisplay(self.selectedDisplayID, self.isPortrait, RZStore.shared.snapping);
    NSString *area = self.screenView.selectedArea ?: @"top";
    NSUInteger edgeNum = 0;
    NSDictionary *pt = [self findEdgePoint:area inEff:eff outIndex:&edgeNum];
    if ([area hasPrefix:@"pt:"] && !pt) {
        area = @"top";
        self.screenView.selectedArea = area;
    }

    if (pt) {
        self.inspectorHeader.stringValue = [NSString stringWithFormat:@"Selected: %@ Edge Point #%lu",
                                            [pt[@"edge"] capitalizedString], (unsigned long)edgeNum];
    } else {
        self.inspectorHeader.stringValue = [NSString stringWithFormat:@"Selected: %@", [self displayNameForStandardArea:area]];
    }

    NSString *currentVal = nil;
    if (pt) {
        currentVal = pt[@"action"] ?: @"custom";
    } else {
        currentVal = eff[area];
        if (!currentVal.length) {
            if ([area isEqualToString:@"top"]) currentVal = self.isPortrait ? @"topHalf" : @"maximize";
            else if ([area isEqualToString:@"bottom"]) currentVal = self.isPortrait ? @"bottomHalf" : @"thirds";
            else if ([area isEqualToString:@"left"] || [area isEqualToString:@"right"]) currentVal = [area stringByAppendingString:@"Half"];
            else currentVal = @"quarters";
        }
    }

    [self.inspectorActionPopup removeAllItems];
    NSArray<NSArray<NSString *> *> *opts = RZOptionsForArea(area, self.isPortrait);
    NSInteger selIdx = 0;
    for (NSUInteger i = 0; i < opts.count; i++) {
        [self.inspectorActionPopup addItemWithTitle:opts[i][0]];
        self.inspectorActionPopup.lastItem.representedObject = opts[i][1];
        if ([opts[i][1] isEqualToString:currentVal] ||
            ([opts[i][1] isEqualToString:@"none"] && RZIsDisabledAction(currentVal))) {
            selIdx = (NSInteger)i;
        }
    }
    [self.inspectorActionPopup selectItemAtIndex:selIdx];

    NSDictionary *z = pt
        ? RZZoneForCustomOrAction(currentVal, pt[@"rect"])
        : RZZoneForArea(area, self.isPortrait, eff, self.screenView.templateZones, 0.5);
    if (z) {
        self.inspectorDesc.stringValue = [NSString stringWithFormat:@"Tiles to %.0f%% × %.0f%% at (%.0f%%, %.0f%%).",
                                          [z[@"w"] doubleValue] * 100.0, [z[@"h"] doubleValue] * 100.0,
                                          [z[@"x"] doubleValue] * 100.0, [z[@"y"] doubleValue] * 100.0];
    } else {
        self.inspectorDesc.stringValue = @"Disabled: window will not snap when dragged here.";
    }

    BOOL showRect = (!RZIsDisabledAction(currentVal) && ([currentVal isEqualToString:@"custom"] || pt != nil));
    self.customRectContainer.hidden = !showRect;
    if (showRect && z) {
        self.rectXField.integerValue = (NSInteger)llround([z[@"x"] doubleValue] * 100.0);
        self.rectYField.integerValue = (NSInteger)llround([z[@"y"] doubleValue] * 100.0);
        self.rectWField.integerValue = (NSInteger)llround([z[@"w"] doubleValue] * 100.0);
        self.rectHField.integerValue = (NSInteger)llround([z[@"h"] doubleValue] * 100.0);
    }

    BOOL isEdge = ([area isEqualToString:@"top"] || [area isEqualToString:@"bottom"] ||
                   [area isEqualToString:@"left"] || [area isEqualToString:@"right"]);
    self.edgeBandsContainer.hidden = !(pt != nil || isEdge);
    if (pt) {
        self.edgeInitRow.hidden = YES;
        self.edgePointRow.hidden = NO;
        self.epStartField.integerValue = (NSInteger)llround([pt[@"start"] doubleValue] * 100.0);
        self.epEndField.integerValue = (NSInteger)llround([pt[@"end"] doubleValue] * 100.0);
    } else if (isEdge) {
        self.edgeInitRow.hidden = NO;
        self.edgePointRow.hidden = YES;
        self.splitThirdsButton.hidden = !([area isEqualToString:@"bottom"] || [area isEqualToString:@"top"]);
    }
}

- (void)inspectorActionChanged:(NSPopUpButton *)sender {
    NSString *area = self.screenView.selectedArea ?: @"top";
    NSString *val = sender.selectedItem.representedObject;
    if (area.length && val.length) {
        [self setAction:val forArea:area];
    }
}

- (void)showMenuForArea:(NSString *)area atPoint:(NSPoint)p {
    NSMenu *menu = [NSMenu new];
    menu.autoenablesItems = NO;

    NSDictionary *eff = RZSnappingConfigForDisplay(self.selectedDisplayID, self.isPortrait, RZStore.shared.snapping);
    NSDictionary *pt = [self findEdgePoint:area inEff:eff outIndex:NULL];
    NSString *currentVal = pt ? (pt[@"action"] ?: @"custom") : eff[area];
    if (!currentVal.length) {
        if ([area isEqualToString:@"top"]) currentVal = self.isPortrait ? @"topHalf" : @"maximize";
        else if ([area isEqualToString:@"bottom"]) currentVal = self.isPortrait ? @"bottomHalf" : @"thirds";
        else if ([area isEqualToString:@"left"] || [area isEqualToString:@"right"]) currentVal = [area stringByAppendingString:@"Half"];
        else currentVal = @"quarters";
    }

    NSArray<NSArray<NSString *> *> *opts = RZOptionsForArea(area, self.isPortrait);
    for (NSArray<NSString *> *opt in opts) {
        NSString *title = opt[0];
        NSString *val = opt[1];
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title action:@selector(contextMenuActionPicked:) keyEquivalent:@""];
        item.target = self;
        item.representedObject = @{@"area": area, @"val": val};
        if ([val isEqualToString:currentVal] ||
            ([val isEqualToString:@"none"] && RZIsDisabledAction(currentVal))) {
            item.state = NSControlStateValueOn;
        }
        [menu addItem:item];
    }

    [menu popUpMenuPositioningItem:nil atLocation:p inView:self.screenView];
}

- (void)contextMenuActionPicked:(NSMenuItem *)sender {
    NSDictionary *info = sender.representedObject;
    NSString *area = info[@"area"];
    NSString *val = info[@"val"];
    if (area.length && val.length) {
        [self setAction:val forArea:area];
    }
}

- (void)setAction:(NSString *)val forArea:(NSString *)area {
    if (!area.length || !val.length) return;

    NSDictionary *effBefore = RZSnappingConfigForDisplay(self.selectedDisplayID, self.isPortrait, RZStore.shared.snapping);
    [self mutateSnapping:^(NSMutableDictionary *target, BOOL isDisplay, NSString *pfx) {
        if ([area hasPrefix:@"pt:"]) {
            NSString *pid = [area substringFromIndex:3];
            NSMutableArray *pts = [self ensureMaterializedEdgePointsForPointID:pid
                                                                      inTarget:target
                                                                     isDisplay:isDisplay
                                                                           pfx:pfx
                                                                     effBefore:effBefore];
            for (NSMutableDictionary *pt in pts) {
                if ([pt[@"id"] isEqualToString:pid]) {
                    pt[@"action"] = val;
                    NSDictionary *presetRect = RZZoneForCustomOrAction(val, nil);
                    if (presetRect) pt[@"rect"] = presetRect;
                    break;
                }
            }
            return;
        }

        if (isDisplay) {
            target[area] = val;
        } else {
            NSDictionary *keyMap = @{
                @"tl": @"TL", @"tr": @"TR", @"bl": @"BL", @"br": @"BR",
                @"top": @"Top", @"bottom": @"Bottom", @"left": @"Left", @"right": @"Right"
            };
            NSString *suffix = keyMap[area];
            if (suffix) target[[pfx stringByAppendingString:suffix]] = val;
        }

        if ([val isEqualToString:@"custom"]) {
            NSMutableDictionary *cr = [self mutableCustomRectsInTarget:target isDisplay:isDisplay pfx:pfx];
            if (!cr[area]) {
                NSDictionary *seed = RZZoneForArea(area, self.isPortrait, effBefore, self.screenView.templateZones, 0.5)
                    ?: RZZone(0, 0, 0.5, 0.5);
                cr[area] = [seed mutableCopy];
            }
        }
    }];
    self.screenView.selectedArea = area;
    [self refresh];
}

- (void)applyCustomRect:(NSRect)normRect forSelection:(NSString *)area {
    if (!area.length) area = @"top";
    NSMutableDictionary *z = RZSanitizeCustomRect(RZZone(normRect.origin.x, normRect.origin.y,
                                                         normRect.size.width, normRect.size.height));
    if (!z) return;

    NSDictionary *effBefore = RZSnappingConfigForDisplay(self.selectedDisplayID, self.isPortrait, RZStore.shared.snapping);
    [self mutateSnapping:^(NSMutableDictionary *target, BOOL isDisplay, NSString *pfx) {
        if ([area hasPrefix:@"pt:"]) {
            NSString *pid = [area substringFromIndex:3];
            NSMutableArray *pts = [self ensureMaterializedEdgePointsForPointID:pid
                                                                      inTarget:target
                                                                     isDisplay:isDisplay
                                                                           pfx:pfx
                                                                     effBefore:effBefore];
            for (NSMutableDictionary *pt in pts) {
                if ([pt[@"id"] isEqualToString:pid]) {
                    pt[@"action"] = @"custom";
                    pt[@"rect"] = z;
                    break;
                }
            }
        } else {
            if (isDisplay) {
                target[area] = @"custom";
            } else {
                NSDictionary *keyMap = @{
                    @"tl": @"TL", @"tr": @"TR", @"bl": @"BL", @"br": @"BR",
                    @"top": @"Top", @"bottom": @"Bottom", @"left": @"Left", @"right": @"Right"
                };
                NSString *suffix = keyMap[area];
                if (suffix) target[[pfx stringByAppendingString:suffix]] = @"custom";
            }
            NSMutableDictionary *cr = [self mutableCustomRectsInTarget:target isDisplay:isDisplay pfx:pfx];
            cr[area] = z;
        }
    }];
    self.screenView.selectedArea = area;
    [self refresh];
}

- (void)customRectFieldsChanged {
    NSInteger w = MAX(5, MIN(100, self.rectWField.integerValue));
    NSInteger h = MAX(5, MIN(100, self.rectHField.integerValue));
    NSInteger x = MAX(0, MIN(100 - w, self.rectXField.integerValue));
    NSInteger y = MAX(0, MIN(100 - h, self.rectYField.integerValue));
    self.rectXField.integerValue = x;
    self.rectYField.integerValue = y;
    self.rectWField.integerValue = w;
    self.rectHField.integerValue = h;

    NSString *area = self.screenView.selectedArea ?: @"top";
    [self applyCustomRect:NSMakeRect(x / 100.0, y / 100.0, w / 100.0, h / 100.0) forSelection:area];
}

- (void)splitEdgeClicked:(NSButton *)sender {
    NSString *edge = self.screenView.selectedArea ?: @"bottom";
    if (!([edge isEqualToString:@"top"] || [edge isEqualToString:@"bottom"] ||
          [edge isEqualToString:@"left"] || [edge isEqualToString:@"right"])) {
        return;
    }
    NSDictionary *effBefore = RZSnappingConfigForDisplay(self.selectedDisplayID, self.isPortrait, RZStore.shared.snapping);
    NSDictionary *z1 = RZZoneForArea(edge, self.isPortrait, effBefore, self.screenView.templateZones, 0.25)
        ?: RZZone(0, 0, 0.5, 1.0);
    NSDictionary *z2 = ([edge isEqualToString:@"left"] ? RZZone(0, 0.5, 0.5, 0.5)
        : ([edge isEqualToString:@"right"] ? RZZone(0.5, 0.5, 0.5, 0.5)
        : RZZone(0.5, 0, 0.5, 1.0)));

    NSString *id1 = [NSString stringWithFormat:@"%@-%@", edge, [[NSUUID UUID].UUIDString substringToIndex:4]];
    NSString *id2 = [NSString stringWithFormat:@"%@-%@", edge, [[NSUUID UUID].UUIDString substringToIndex:4]];

    [self mutateSnapping:^(NSMutableDictionary *target, BOOL isDisplay, NSString *pfx) {
        NSMutableArray *pts = [self mutableEdgePointsInTarget:target isDisplay:isDisplay pfx:pfx];
        [pts filterUsingPredicate:[NSPredicate predicateWithFormat:@"edge != %@", edge]];
        [pts addObject:[@{@"id": id1, @"edge": edge, @"start": @0.0, @"end": @0.5,
                          @"action": @"custom", @"rect": [z1 mutableCopy]} mutableCopy]];
        [pts addObject:[@{@"id": id2, @"edge": edge, @"start": @0.5, @"end": @1.0,
                          @"action": @"custom", @"rect": [z2 mutableCopy]} mutableCopy]];
    }];
    self.screenView.selectedArea = [@"pt:" stringByAppendingString:id2];
    [self refresh];
}

- (void)splitThirdsClicked:(NSButton *)sender {
    NSString *edge = ([self.screenView.selectedArea isEqualToString:@"top"]) ? @"top" : @"bottom";
    NSMutableArray *thirdsPts = RZDefaultThirdsEdgePointsForEdge(edge);
    NSString *firstID = thirdsPts.firstObject[@"id"];
    [self mutateSnapping:^(NSMutableDictionary *target, BOOL isDisplay, NSString *pfx) {
        NSMutableArray *pts = [self mutableEdgePointsInTarget:target isDisplay:isDisplay pfx:pfx];
        [pts filterUsingPredicate:[NSPredicate predicateWithFormat:@"edge != %@", edge]];
        [pts addObjectsFromArray:thirdsPts];
    }];
    self.screenView.selectedArea = [@"pt:" stringByAppendingString:(firstID ?: @"bottom-1")];
    [self refresh];
}

- (void)splitSelectedEdgePointClicked:(NSButton *)sender {
    NSString *area = self.screenView.selectedArea;
    if (![area hasPrefix:@"pt:"]) return;
    NSString *pid = [area substringFromIndex:3];
    NSDictionary *effBefore = RZSnappingConfigForDisplay(self.selectedDisplayID, self.isPortrait, RZStore.shared.snapping);
    __block NSString *newSelID = nil;
    [self mutateSnapping:^(NSMutableDictionary *target, BOOL isDisplay, NSString *pfx) {
        NSMutableArray *pts = [self ensureMaterializedEdgePointsForPointID:pid
                                                                  inTarget:target
                                                                 isDisplay:isDisplay
                                                                       pfx:pfx
                                                                 effBefore:effBefore];
        for (NSUInteger i = 0; i < pts.count; i++) {
            NSMutableDictionary *pt = pts[i];
            if ([pt[@"id"] isEqualToString:pid]) {
                double s = [pt[@"start"] doubleValue];
                double e = [pt[@"end"] doubleValue];
                if (e - s < 0.08) break;
                double mid = round(((s + e) * 0.5) * 100.0) / 100.0;
                pt[@"end"] = @(mid);
                NSString *nid = [NSString stringWithFormat:@"%@-%@", pt[@"edge"],
                                 [[NSUUID UUID].UUIDString substringToIndex:4]];
                NSMutableDictionary *clone = [@{
                    @"id": nid,
                    @"edge": pt[@"edge"],
                    @"start": @(mid),
                    @"end": @(e),
                    @"action": pt[@"action"] ?: @"custom",
                    @"rect": [pt[@"rect"] mutableCopy] ?: RZZone(0, 0, 0.5, 0.5)
                } mutableCopy];
                [pts insertObject:clone atIndex:i + 1];
                newSelID = nid;
                break;
            }
        }
    }];
    if (newSelID) self.screenView.selectedArea = [@"pt:" stringByAppendingString:newSelID];
    [self refresh];
}

- (void)deleteEdgePointClicked:(NSButton *)sender {
    NSString *area = self.screenView.selectedArea;
    if (![area hasPrefix:@"pt:"]) return;
    NSString *pid = [area substringFromIndex:3];
    NSDictionary *effBefore = RZSnappingConfigForDisplay(self.selectedDisplayID, self.isPortrait, RZStore.shared.snapping);
    __block NSString *fallbackSel = @"top";
    [self mutateSnapping:^(NSMutableDictionary *target, BOOL isDisplay, NSString *pfx) {
        NSMutableArray *pts = [self ensureMaterializedEdgePointsForPointID:pid
                                                                  inTarget:target
                                                                 isDisplay:isDisplay
                                                                       pfx:pfx
                                                                 effBefore:effBefore];
        NSString *edge = nil;
        for (NSUInteger i = 0; i < pts.count; i++) {
            if ([pts[i][@"id"] isEqualToString:pid]) {
                edge = pts[i][@"edge"];
                [pts removeObjectAtIndex:i];
                break;
            }
        }
        if (edge) {
            fallbackSel = edge;
            for (NSDictionary *rem in pts) {
                if ([rem[@"edge"] isEqualToString:edge]) {
                    fallbackSel = [@"pt:" stringByAppendingString:rem[@"id"]];
                    break;
                }
            }
        }
    }];
    self.screenView.selectedArea = fallbackSel;
    [self refresh];
}

- (void)resetEdgePointsClicked:(NSButton *)sender {
    NSString *area = self.screenView.selectedArea;
    if (![area hasPrefix:@"pt:"]) return;
    NSDictionary *eff = RZSnappingConfigForDisplay(self.selectedDisplayID, self.isPortrait, RZStore.shared.snapping);
    NSDictionary *pt = [self findEdgePoint:area inEff:eff outIndex:NULL];
    NSString *edge = pt[@"edge"] ?: @"bottom";
    BOOL wasSynthetic = [pt[@"synthetic"] boolValue];
    [self mutateSnapping:^(NSMutableDictionary *target, BOOL isDisplay, NSString *pfx) {
        NSMutableArray *pts = [self mutableEdgePointsInTarget:target isDisplay:isDisplay pfx:pfx];
        [pts filterUsingPredicate:[NSPredicate predicateWithFormat:@"edge != %@", edge]];
        // If resetting synthetic thirds bands, collapse back to a single half bar on that edge
        if (wasSynthetic && ([edge isEqualToString:@"bottom"] || [edge isEqualToString:@"top"])) {
            NSString *val = [edge stringByAppendingString:@"Half"];
            if (isDisplay) target[edge] = val;
            else target[[pfx stringByAppendingString:[edge capitalizedString]]] = val;
        }
    }];
    self.screenView.selectedArea = edge;
    [self refresh];
}

- (void)edgeBandRangeChanged {
    NSString *area = self.screenView.selectedArea;
    if (![area hasPrefix:@"pt:"]) return;
    NSString *pid = [area substringFromIndex:3];
    NSInteger sPct = MAX(0, MIN(98, self.epStartField.integerValue));
    NSInteger ePct = MAX(sPct + 2, MIN(100, self.epEndField.integerValue));
    self.epStartField.integerValue = sPct;
    self.epEndField.integerValue = ePct;

    NSDictionary *effBefore = RZSnappingConfigForDisplay(self.selectedDisplayID, self.isPortrait, RZStore.shared.snapping);
    [self mutateSnapping:^(NSMutableDictionary *target, BOOL isDisplay, NSString *pfx) {
        NSMutableArray *pts = [self ensureMaterializedEdgePointsForPointID:pid
                                                                  inTarget:target
                                                                 isDisplay:isDisplay
                                                                       pfx:pfx
                                                                 effBefore:effBefore];
        for (NSMutableDictionary *pt in pts) {
            if ([pt[@"id"] isEqualToString:pid]) {
                pt[@"start"] = @(sPct / 100.0);
                pt[@"end"] = @(ePct / 100.0);
                break;
            }
        }
    }];
    [self refresh];
}

- (void)presetHalvesClicked:(NSButton *)sender {
    [self applyPresetNamed:@"halves"];
}

- (void)presetStandardClicked:(NSButton *)sender {
    [self applyPresetNamed:@"standard"];
}

- (void)presetSideClicked:(NSButton *)sender {
    [self applyPresetNamed:@"sideBySide"];
}

- (void)applyPresetNamed:(NSString *)presetName {
    NSDictionary *presetDict = nil;
    if ([presetName isEqualToString:@"halves"]) {
        presetDict = @{
            @"top": @"topHalf",
            @"bottom": @"bottomHalf",
            @"tl": @"topHalf",
            @"tr": @"topHalf",
            @"bl": @"bottomHalf",
            @"br": @"bottomHalf",
            @"left": @"leftHalf",
            @"right": @"rightHalf"
        };
    } else if ([presetName isEqualToString:@"standard"]) {
        presetDict = @{
            @"top": self.isPortrait ? @"topHalf" : @"maximize",
            @"bottom": self.isPortrait ? @"bottomHalf" : @"thirds",
            @"tl": @"quarters",
            @"tr": @"quarters",
            @"bl": @"quarters",
            @"br": @"quarters",
            @"left": @"leftHalf",
            @"right": @"rightHalf"
        };
    } else if ([presetName isEqualToString:@"sideBySide"]) {
        presetDict = @{
            @"top": @"maximize",
            @"bottom": @"bottomHalf",
            @"tl": @"leftHalf",
            @"tr": @"rightHalf",
            @"bl": @"leftHalf",
            @"br": @"rightHalf",
            @"left": @"leftHalf",
            @"right": @"rightHalf"
        };
    }
    if (!presetDict) return;

    [self mutateSnapping:^(NSMutableDictionary *target, BOOL isDisplay, NSString *pfx) {
        if (isDisplay) {
            for (NSString *k in presetDict) target[k] = presetDict[k];
            [target removeObjectForKey:@"customRects"];
            target[@"edgePoints"] = @[];
        } else {
            target[[pfx stringByAppendingString:@"Top"]]    = presetDict[@"top"];
            target[[pfx stringByAppendingString:@"Bottom"]] = presetDict[@"bottom"];
            target[[pfx stringByAppendingString:@"Left"]]   = presetDict[@"left"];
            target[[pfx stringByAppendingString:@"Right"]]  = presetDict[@"right"];
            target[[pfx stringByAppendingString:@"TL"]]     = presetDict[@"tl"];
            target[[pfx stringByAppendingString:@"TR"]]     = presetDict[@"tr"];
            target[[pfx stringByAppendingString:@"BL"]]     = presetDict[@"bl"];
            target[[pfx stringByAppendingString:@"BR"]]     = presetDict[@"br"];
            [target removeObjectForKey:[pfx stringByAppendingString:@"CustomRects"]];
            [target removeObjectForKey:[pfx stringByAppendingString:@"EdgePoints"]];
        }
    }];
    if ([self.screenView.selectedArea hasPrefix:@"pt:"]) {
        self.screenView.selectedArea = @"top";
    }
    [self refresh];
}

- (void)gridTemplateChanged:(NSPopUpButton *)sender {
    NSInteger idx = sender.indexOfSelectedItem;
    if (idx < 0) return;

    if (self.selectedDisplayID.length) {
        if (idx == 0) {
            [RZStore.shared setTemplateUUID:nil forDisplayID:self.selectedDisplayID];
        } else {
            NSInteger tIdx = idx - 2;
            if (tIdx >= 0 && tIdx < (NSInteger)RZStore.shared.templates.count) {
                NSString *u = RZStore.shared.templates[tIdx].uuid;
                [RZStore.shared setTemplateUUID:u forDisplayID:self.selectedDisplayID];
            }
        }
    } else {
        if (self.isPortrait) {
            if (idx == 0) {
                RZStore.shared.activePortraitUUID = nil;
            } else {
                NSInteger tIdx = idx - 2;
                if (tIdx >= 0 && tIdx < (NSInteger)RZStore.shared.templates.count) {
                    RZStore.shared.activePortraitUUID = RZStore.shared.templates[tIdx].uuid;
                }
            }
        } else {
            if (idx >= 0 && idx < (NSInteger)RZStore.shared.templates.count) {
                RZStore.shared.activeUUID = RZStore.shared.templates[idx].uuid;
            }
        }
    }
    [RZStore.shared save];
    [RZHotkeys.shared resetCycle];
    [self refresh];
    [gApp rebuildMenu];
}

- (void)openGridEditor:(id)sender {
    [RZSettings.shared openToTab:@"grids"];
}

@end

#pragma mark - iCloud Sync & Preferences

static NSString * const kRZCloudAutoSyncKey = @"RZCloudAutoSync";
static NSString * const kRZCloudLastSyncAtKey = @"RZCloudLastSyncAt";

static NSData *RZReadCoordinatedData(NSURL *url, NSError **outError) {
    if (!url) return nil;
    NSFileCoordinator *coord = [[NSFileCoordinator alloc] initWithFilePresenter:nil];
    __block NSData *result = nil;
    __block NSError *readErr = nil;
    NSError *coordErr = nil;
    [coord coordinateReadingItemAtURL:url options:NSFileCoordinatorReadingWithoutChanges error:&coordErr byAccessor:^(NSURL *newURL) {
        result = [NSData dataWithContentsOfURL:newURL options:0 error:&readErr];
    }];
    if (outError) *outError = coordErr ?: readErr;
    return result;
}

static BOOL RZWriteCoordinatedData(NSURL *url, NSData *data, NSError **outError) {
    if (!url || !data) return NO;
    NSFileCoordinator *coord = [[NSFileCoordinator alloc] initWithFilePresenter:nil];
    __block BOOL ok = NO;
    __block NSError *writeErr = nil;
    NSError *coordErr = nil;
    [coord coordinateWritingItemAtURL:url options:NSFileCoordinatorWritingForReplacing error:&coordErr byAccessor:^(NSURL *newURL) {
        ok = [data writeToURL:newURL options:NSDataWritingAtomic error:&writeErr];
    }];
    if (outError) *outError = coordErr ?: writeErr;
    return ok;
}

static NSString *RZCurrentDeviceName(void) {
    NSString *hn = NSProcessInfo.processInfo.hostName;
    if (!hn.length) return @"Mac";
    NSString *shortName = [[hn componentsSeparatedByString:@"."] firstObject];
    return shortName.length ? shortName : @"Mac";
}

/**
 * Syncs active RectZones settings automatically with the user's iCloud Drive
 * folder (`~/Library/Mobile Documents/com~apple~CloudDocs/RectZones/`) using
 * NSFileCoordinator so ad-hoc signed builds work without CloudKit entitlements.
 */
@interface RZCloudSync : NSObject
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic) NSInteger pushGen;
@property (nonatomic) BOOL applyingRemote;
+ (instancetype)shared;
- (BOOL)isAvailable;
- (NSURL *)cloudDriveRootURL;
- (NSURL *)rectZonesCloudDirURL;
- (NSURL *)activeConfigURL;
- (BOOL)isAutoSyncEnabled;
- (void)setAutoSyncEnabled:(BOOL)enabled;
- (NSString *)lastSyncTimestamp;
- (void)checkRemoteExistsWithCompletion:(void (^)(BOOL exists))completion;
- (void)pushActiveConfig:(NSDictionary *)cfg completion:(void (^)(BOOL ok, NSString *errorMsg))completion;
- (void)pullActiveConfigWithCompletion:(void (^)(BOOL ok, NSString *errorMsg))completion;
- (void)pullIfNewerOnLaunchWithCompletion:(void (^)(BOOL updated))completion;
- (void)scheduleAutoPushWithConfig:(NSDictionary *)cfg;
- (void)applyConfigAndRefreshUI:(NSDictionary *)cfg markRemote:(BOOL)markRemote;
@end

@implementation RZCloudSync

+ (instancetype)shared {
    static RZCloudSync *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        s = [RZCloudSync new];
        s.queue = dispatch_queue_create("app.rectzones.cloudsync", DISPATCH_QUEUE_SERIAL);
    });
    return s;
}

- (NSURL *)cloudDriveRootURL {
    NSString *p = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Mobile Documents/com~apple~CloudDocs"];
    return [NSURL fileURLWithPath:p isDirectory:YES];
}

- (NSURL *)rectZonesCloudDirURL {
    return [[self cloudDriveRootURL] URLByAppendingPathComponent:@"RectZones" isDirectory:YES];
}

- (NSURL *)activeConfigURL {
    return [[self rectZonesCloudDirURL] URLByAppendingPathComponent:@"active-config.json" isDirectory:NO];
}

- (BOOL)isAvailable {
    if (!NSFileManager.defaultManager.ubiquityIdentityToken) return NO;
    BOOL isDir = NO;
    return [NSFileManager.defaultManager fileExistsAtPath:[self cloudDriveRootURL].path isDirectory:&isDir] && isDir;
}

- (BOOL)isAutoSyncEnabled {
    return [[NSUserDefaults standardUserDefaults] boolForKey:kRZCloudAutoSyncKey];
}

- (void)setAutoSyncEnabled:(BOOL)enabled {
    [[NSUserDefaults standardUserDefaults] setBool:enabled forKey:kRZCloudAutoSyncKey];
}

- (NSString *)lastSyncTimestamp {
    return [[NSUserDefaults standardUserDefaults] stringForKey:kRZCloudLastSyncAtKey] ?: @"";
}

- (void)recordSyncTimestamp {
    [[NSUserDefaults standardUserDefaults] setObject:RZLogTimestamp(NSDate.date) forKey:kRZCloudLastSyncAtKey];
}

- (BOOL)ensureDirectory:(NSError **)outError {
    return [NSFileManager.defaultManager createDirectoryAtURL:[self rectZonesCloudDirURL]
                                  withIntermediateDirectories:YES attributes:nil error:outError];
}

- (BOOL)remoteConfigFilePresent {
    NSURL *url = [self activeConfigURL];
    if ([NSFileManager.defaultManager fileExistsAtPath:url.path]) return YES;
    NSURL *evicted = [[self rectZonesCloudDirURL] URLByAppendingPathComponent:@".active-config.json.icloud" isDirectory:NO];
    return [NSFileManager.defaultManager fileExistsAtPath:evicted.path];
}

- (void)applyConfigAndRefreshUI:(NSDictionary *)cfg markRemote:(BOOL)markRemote {
    if (![cfg isKindOfClass:NSDictionary.class]) return;
    void (^applyBlock)(void) = ^{
        self.applyingRemote = markRemote;
        [RZStore.shared applyConfigDictionary:cfg save:YES];
        self.applyingRemote = NO;
        [RZHotkeys.shared reload];
        [RZDrag.shared reloadEventTap];
        [RZMonitorsUI.shared refresh];
        [RZShortcutsUI.shared refreshIfLoaded];
        [RZEditor.shared refreshIfLoaded];
        [RZGeneralUI.shared refresh];
        [gApp rebuildMenu];
    };
    if (NSThread.isMainThread) {
        applyBlock();
    } else {
        dispatch_sync(dispatch_get_main_queue(), applyBlock);
    }
}

- (void)checkRemoteExistsWithCompletion:(void (^)(BOOL))completion {
    dispatch_async(self.queue, ^{
        BOOL exists = [self isAvailable] && [self remoteConfigFilePresent];
        if (exists) {
            [NSFileManager.defaultManager startDownloadingUbiquitousItemAtURL:[self activeConfigURL] error:nil];
        }
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(exists); });
    });
}

- (NSData *)serializedSyncDataForConfig:(NSDictionary *)cfg error:(NSError **)outError {
    NSDictionary *snapshot = cfg ?: [RZStore.shared currentConfigDictionary];
    NSString *device = RZCurrentDeviceName();
    NSInteger scCount = MAX(1, (NSInteger)NSScreen.screens.count);
    NSDictionary *wrapped = RZSetupDictionary(snapshot, @"RectZones Sync", device, scCount, NSDate.date);
    return [NSJSONSerialization dataWithJSONObject:wrapped options:NSJSONWritingPrettyPrinted error:outError];
}

- (void)pushSerializedData:(NSData *)data completion:(void (^)(BOOL, NSString *))completion {
    dispatch_async(self.queue, ^{
        if (![self isAvailable]) {
            if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, @"iCloud Drive is unavailable."); });
            return;
        }
        NSError *err = nil;
        if (![self ensureDirectory:&err]) {
            NSString *msg = err.localizedDescription ?: @"Could not create iCloud Drive folder.";
            if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, msg); });
            return;
        }
        BOOL ok = data ? RZWriteCoordinatedData([self activeConfigURL], data, &err) : NO;
        if (ok) {
            [self recordSyncTimestamp];
            RZLog(@"cloud: saved active-config.json to iCloud Drive");
        }
        NSString *msg = ok ? nil : (err.localizedDescription ?: @"Failed to save settings to iCloud Drive.");
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(ok, msg); });
    });
}

- (void)pushActiveConfig:(NSDictionary *)cfg completion:(void (^)(BOOL, NSString *))completion {
    NSError *serErr = nil;
    NSData *data = [self serializedSyncDataForConfig:cfg error:&serErr];
    if (!data) {
        NSString *msg = serErr.localizedDescription ?: @"Failed to serialize settings.";
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, msg); });
        return;
    }
    [self pushSerializedData:data completion:completion];
}

- (void)pullActiveConfigWithCompletion:(void (^)(BOOL, NSString *))completion {
    dispatch_async(self.queue, ^{
        if (![self isAvailable]) {
            if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, @"iCloud Drive is unavailable."); });
            return;
        }
        NSURL *url = [self activeConfigURL];
        if (![self remoteConfigFilePresent]) {
            if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, @"No saved settings found in iCloud Drive."); });
            return;
        }
        [NSFileManager.defaultManager startDownloadingUbiquitousItemAtURL:url error:nil];
        NSError *err = nil;
        NSData *data = RZReadCoordinatedData(url, &err);
        id parsed = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:&err] : nil;
        if (![parsed isKindOfClass:NSDictionary.class]) {
            NSString *msg = err.localizedDescription ?: @"Could not read iCloud Drive settings.";
            if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, msg); });
            return;
        }
        [self applyConfigAndRefreshUI:(NSDictionary *)parsed markRemote:YES];
        [self recordSyncTimestamp];
        RZLog(@"cloud: loaded active-config.json from iCloud Drive");
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(YES, nil); });
    });
}

- (void)pullIfNewerOnLaunchWithCompletion:(void (^)(BOOL))completion {
    if (![self isAutoSyncEnabled]) {
        if (completion) completion(NO);
        return;
    }
    NSString *localPath = [RZStore.shared path];
    dispatch_async(self.queue, ^{
        if (![self isAvailable] || ![self remoteConfigFilePresent]) {
            if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(NO); });
            return;
        }
        NSURL *url = [self activeConfigURL];
        [NSFileManager.defaultManager startDownloadingUbiquitousItemAtURL:url error:nil];
        NSFileCoordinator *coord = [[NSFileCoordinator alloc] initWithFilePresenter:nil];
        __block NSData *newerData = nil;
        NSError *coordErr = nil;
        [coord coordinateReadingItemAtURL:url options:NSFileCoordinatorReadingWithoutChanges error:&coordErr byAccessor:^(NSURL *newURL) {
            NSDictionary *cloudAttrs = [NSFileManager.defaultManager attributesOfItemAtPath:newURL.path error:nil];
            NSDictionary *localAttrs = [NSFileManager.defaultManager attributesOfItemAtPath:localPath error:nil];
            NSDate *cloudMod = cloudAttrs[NSFileModificationDate];
            NSDate *localMod = localAttrs[NSFileModificationDate];
            if (cloudMod && (!localMod || [cloudMod timeIntervalSinceDate:localMod] > 2.0)) {
                newerData = [NSData dataWithContentsOfURL:newURL options:0 error:nil];
            }
        }];
        id parsed = newerData ? [NSJSONSerialization JSONObjectWithData:newerData options:0 error:nil] : nil;
        if ([parsed isKindOfClass:NSDictionary.class]) {
            [self applyConfigAndRefreshUI:(NSDictionary *)parsed markRemote:YES];
            [self recordSyncTimestamp];
            RZLog(@"cloud: synced newer config from iCloud Drive");
            if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(YES); });
            return;
        }
        if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(NO); });
    });
}

- (void)scheduleAutoPushWithConfig:(NSDictionary *)cfg {
    if (![self isAutoSyncEnabled] || self.applyingRemote || !cfg) return;
    // Snapshot on the calling (main) thread so background writes never
    // enumerate live mutable RZStore collections.
    NSData *payload = [self serializedSyncDataForConfig:cfg error:nil];
    if (!payload) return;
    NSInteger gen = 0;
    @synchronized(self) {
        gen = ++self.pushGen;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), self.queue, ^{
        NSInteger latest = 0;
        @synchronized(self) { latest = self.pushGen; }
        if (gen != latest) return;
        [self pushSerializedData:payload completion:nil];
    });
}

@end

static void RZCloudSyncScheduleAutoPush(NSDictionary *cfg) {
    [RZCloudSync.shared scheduleAutoPushWithConfig:cfg];
}

static BOOL RZCloudSyncIsApplyingRemote(void) {
    return RZCloudSync.shared.applyingRemote;
}

/** Live sample swatch showing the active snap highlight color and overlay style. */
@interface RZPreviewHighlightSampleView : NSView
@property (nonatomic, copy) NSString *previewStyle;
@property (nonatomic, strong) NSColor *previewColor;
@end

@implementation RZPreviewHighlightSampleView
- (void)drawRect:(NSRect)dirtyRect {
    NSRect b = self.bounds;
    // Simulated desktop card
    NSBezierPath *bg = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(b, 0.5, 0.5) xRadius:8 yRadius:8];
    [[NSColor colorWithCalibratedRed:0.13 green:0.16 blue:0.22 alpha:1.0] setFill];
    [bg fill];
    [[[NSColor separatorColor] colorWithAlphaComponent:0.55] setStroke];
    bg.lineWidth = 1.0;
    [bg stroke];

    // Mock background app window underneath so user sees translucent vs outline clearly
    NSRect win = NSMakeRect(b.size.width * 0.28, b.size.height * 0.22, b.size.width * 0.52, b.size.height * 0.56);
    [[NSColor colorWithCalibratedWhite:0.93 alpha:0.92] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:win xRadius:5 yRadius:5] fill];
    NSRect bar = NSMakeRect(win.origin.x + 8, NSMaxY(win) - 12, win.size.width * 0.55, 4);
    [[NSColor colorWithCalibratedWhite:0.62 alpha:0.85] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:bar xRadius:2 yRadius:2] fill];

    // Half-screen snap preview highlight overlay
    NSRect fp = NSMakeRect(8, 8, floor((b.size.width - 16) * 0.52), b.size.height - 16);
    RZDrawPreviewBox(fp, self.previewColor ?: NSColor.controlAccentColor, self.previewStyle ?: @"translucent", 6.0);
}
@end

static NSArray<NSArray *> *RZHighlightColorPresets(void) {
    return @[
        @[@"System Accent (macOS)", @"accent"],
        @[@"Blue",     @"#0A84FF"],
        @[@"Purple",   @"#AF52DE"],
        @[@"Pink",     @"#FF375F"],
        @[@"Red",      @"#FF453A"],
        @[@"Orange",   @"#FF9F0A"],
        @[@"Yellow",   @"#FFD60A"],
        @[@"Green",    @"#30D158"],
        @[@"Teal",     @"#64D2FF"],
        @[@"Graphite", @"#8E8E93"],
    ];
}

/**
 * Settings tab for general preferences: iCloud sync, JSON import/export,
 * startup/snapping behavior, and snap preview highlight customization.
 */
@interface RZGeneralUI ()
@property (nonatomic, strong) NSView *view;
@property (nonatomic, strong) NSButton *saveToCloudCheckbox;
@property (nonatomic, strong) NSTextField *cloudStatusLabel;
@property (nonatomic, strong) NSButton *launchAtLoginCheckbox;
@property (nonatomic, strong) NSButton *restoreOnUnsnapCheckbox;
@property (nonatomic, strong) NSPopUpButton *snapDelayPopup;
@property (nonatomic, strong) NSPopUpButton *colorPresetPopup;
@property (nonatomic, strong) NSColorWell *colorWell;
@property (nonatomic, strong) NSSegmentedControl *styleSegmented;
@property (nonatomic, strong) NSTextField *styleDescLabel;
@property (nonatomic, strong) RZPreviewHighlightSampleView *sampleView;
@end

@implementation RZGeneralUI

+ (instancetype)shared {
    static RZGeneralUI *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [RZGeneralUI new]; });
    return s;
}

- (NSView *)viewRefreshed {
    if (!self.view) [self build];
    [self refresh];
    return self.view;
}

- (void)build {
    const CGFloat width = 920;
    const CGFloat height = 560;
    const CGFloat cardX = 110;
    const CGFloat cardW = width - 2 * cardX;

    NSView *c = [[RZFlippedView alloc] initWithFrame:NSMakeRect(0, 0, width, height)];
    c.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;

    CGFloat y = 20;
    NSTextField *title = [NSTextField labelWithString:@"General Settings"];
    title.font = [NSFont boldSystemFontOfSize:14];
    title.frame = NSMakeRect(cardX, y, cardW, 20);
    [c addSubview:title];
    y += 32;

    NSBox *(^makeCard)(CGFloat, CGFloat) = ^NSBox *(CGFloat cy, CGFloat ch) {
        NSBox *b = [[NSBox alloc] initWithFrame:NSMakeRect(cardX, cy, cardW, ch)];
        b.boxType = NSBoxCustom;
        b.cornerRadius = 10;
        b.borderWidth = 1;
        b.borderColor = [NSColor.separatorColor colorWithAlphaComponent:0.55];
        b.fillColor = [NSColor.controlBackgroundColor colorWithAlphaComponent:0.55];
        [c addSubview:b];
        return b;
    };

    // Card 1: Save to iCloud + Import / Export (single horizontal row)
    CGFloat c1Y = y, c1H = 60;
    makeCard(c1Y, c1H);

    self.saveToCloudCheckbox = [NSButton checkboxWithTitle:@"Save to iCloud"
                                                    target:self
                                                    action:@selector(saveToCloudToggled:)];
    self.saveToCloudCheckbox.font = [NSFont boldSystemFontOfSize:13];
    self.saveToCloudCheckbox.frame = NSMakeRect(cardX + 18, c1Y + 19, 140, 22);
    [c addSubview:self.saveToCloudCheckbox];

    self.cloudStatusLabel = [NSTextField labelWithString:@""];
    self.cloudStatusLabel.font = [NSFont systemFontOfSize:11];
    self.cloudStatusLabel.textColor = NSColor.secondaryLabelColor;
    self.cloudStatusLabel.frame = NSMakeRect(cardX + 162, c1Y + 21, cardW - 384, 18);
    [c addSubview:self.cloudStatusLabel];

    NSButton *importBtn = [NSButton buttonWithTitle:@"Import…" target:self action:@selector(importClicked:)];
    importBtn.bezelStyle = NSBezelStyleRounded;
    importBtn.frame = NSMakeRect(cardX + cardW - 210, c1Y + 16, 92, 28);
    [c addSubview:importBtn];

    NSButton *exportBtn = [NSButton buttonWithTitle:@"Export…" target:self action:@selector(exportClicked:)];
    exportBtn.bezelStyle = NSBezelStyleRounded;
    exportBtn.frame = NSMakeRect(cardX + cardW - 110, c1Y + 16, 92, 28);
    [c addSubview:exportBtn];
    y += c1H + 16;

    // Card 2: Startup & Snapping Behavior
    CGFloat c2Y = y, c2H = 152;
    makeCard(c2Y, c2H);

    NSTextField *behTitle = [NSTextField labelWithString:@"Startup & Snapping Behavior"];
    behTitle.font = [NSFont boldSystemFontOfSize:13];
    behTitle.frame = NSMakeRect(cardX + 18, c2Y + 16, cardW - 36, 18);
    [c addSubview:behTitle];

    self.launchAtLoginCheckbox = [NSButton checkboxWithTitle:@"Start on startup (Launch at login)"
                                                      target:self
                                                      action:@selector(launchAtLoginToggled:)];
    self.launchAtLoginCheckbox.frame = NSMakeRect(cardX + 18, c2Y + 46, 300, 20);
    [c addSubview:self.launchAtLoginCheckbox];

    self.restoreOnUnsnapCheckbox = [NSButton checkboxWithTitle:@"Restore size when unsnapped"
                                                        target:self
                                                        action:@selector(restoreOnUnsnapToggled:)];
    self.restoreOnUnsnapCheckbox.frame = NSMakeRect(cardX + 18, c2Y + 76, 300, 20);
    [c addSubview:self.restoreOnUnsnapCheckbox];

    NSTextField *delayLabel = [NSTextField labelWithString:@"Snap Delay:"];
    delayLabel.font = [NSFont systemFontOfSize:12];
    delayLabel.frame = NSMakeRect(cardX + 18, c2Y + 111, 88, 18);
    [c addSubview:delayLabel];

    self.snapDelayPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(cardX + 110, c2Y + 106, 240, 26) pullsDown:NO];
    self.snapDelayPopup.target = self;
    self.snapDelayPopup.action = @selector(snapDelayChanged:);
    [self.snapDelayPopup addItemWithTitle:@"0 ms (Zero Delay / Instant)"];
    self.snapDelayPopup.lastItem.representedObject = @0;
    [self.snapDelayPopup addItemWithTitle:@"50 ms (Fast)"];
    self.snapDelayPopup.lastItem.representedObject = @50;
    [self.snapDelayPopup addItemWithTitle:@"120 ms (Standard)"];
    self.snapDelayPopup.lastItem.representedObject = @120;
    [self.snapDelayPopup addItemWithTitle:@"250 ms (Deliberate)"];
    self.snapDelayPopup.lastItem.representedObject = @250;
    [c addSubview:self.snapDelayPopup];
    y += c2H + 16;

    // Card 3: Snap Preview Highlights
    CGFloat c3Y = y, c3H = 212;
    makeCard(c3Y, c3H);

    NSTextField *pvTitle = [NSTextField labelWithString:@"Snap Preview Highlights"];
    pvTitle.font = [NSFont boldSystemFontOfSize:13];
    pvTitle.frame = NSMakeRect(cardX + 18, c3Y + 16, cardW - 36, 18);
    [c addSubview:pvTitle];

    NSTextField *pvSub = [NSTextField wrappingLabelWithString:
        @"Defaults to your macOS Accent Color with a translucent tint. Switch to Outline Only to remove the translucent fill."];
    pvSub.font = [NSFont systemFontOfSize:11];
    pvSub.textColor = NSColor.secondaryLabelColor;
    pvSub.frame = NSMakeRect(cardX + 18, c3Y + 38, cardW - 36, 20);
    [c addSubview:pvSub];

    CGFloat leftW = cardW - 244;

    NSTextField *colLbl = [NSTextField labelWithString:@"Highlight Color:"];
    colLbl.font = [NSFont systemFontOfSize:12];
    colLbl.frame = NSMakeRect(cardX + 18, c3Y + 78, 108, 20);
    [c addSubview:colLbl];

    self.colorPresetPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(cardX + 128, c3Y + 74, leftW - 180, 26) pullsDown:NO];
    for (NSArray *pair in RZHighlightColorPresets()) {
        [self.colorPresetPopup addItemWithTitle:pair[0]];
        self.colorPresetPopup.lastItem.representedObject = pair[1];
    }
    [self.colorPresetPopup.menu addItem:NSMenuItem.separatorItem];
    [self.colorPresetPopup addItemWithTitle:@"Custom Color…"];
    self.colorPresetPopup.lastItem.representedObject = @"custom";
    self.colorPresetPopup.target = self;
    self.colorPresetPopup.action = @selector(colorPresetChanged:);
    [c addSubview:self.colorPresetPopup];

    self.colorWell = [[NSColorWell alloc] initWithFrame:NSMakeRect(cardX + leftW - 44, c3Y + 75, 44, 24)];
    self.colorWell.target = self;
    self.colorWell.action = @selector(colorWellChanged:);
    [c addSubview:self.colorWell];

    NSTextField *styLbl = [NSTextField labelWithString:@"Overlay Style:"];
    styLbl.font = [NSFont systemFontOfSize:12];
    styLbl.frame = NSMakeRect(cardX + 18, c3Y + 118, 108, 20);
    [c addSubview:styLbl];

    self.styleSegmented = [NSSegmentedControl segmentedControlWithLabels:@[@"Translucent", @"Subtle", @"Outline Only"]
                                                            trackingMode:NSSegmentSwitchTrackingSelectOne
                                                                  target:self
                                                                  action:@selector(previewStyleChanged:)];
    self.styleSegmented.frame = NSMakeRect(cardX + 128, c3Y + 114, leftW - 128, 26);
    [c addSubview:self.styleSegmented];

    self.styleDescLabel = [NSTextField wrappingLabelWithString:@""];
    self.styleDescLabel.font = [NSFont systemFontOfSize:11];
    self.styleDescLabel.textColor = NSColor.secondaryLabelColor;
    self.styleDescLabel.frame = NSMakeRect(cardX + 128, c3Y + 150, leftW - 128, 36);
    [c addSubview:self.styleDescLabel];

    self.sampleView = [[RZPreviewHighlightSampleView alloc] initWithFrame:NSMakeRect(cardX + cardW - 210, c3Y + 72, 190, 118)];
    [c addSubview:self.sampleView];

    self.view = c;
}

- (void)refresh {
    if (!self.view) return;
    BOOL avail = [RZCloudSync.shared isAvailable];
    BOOL autoSync = [RZCloudSync.shared isAutoSyncEnabled];
    self.saveToCloudCheckbox.enabled = avail;
    self.saveToCloudCheckbox.state = autoSync ? NSControlStateValueOn : NSControlStateValueOff;

    if (!avail) {
        self.cloudStatusLabel.stringValue = @"● iCloud Drive unavailable";
        self.cloudStatusLabel.textColor = NSColor.systemOrangeColor;
    } else if (autoSync) {
        self.cloudStatusLabel.stringValue = @"● Synced";
        self.cloudStatusLabel.textColor = NSColor.systemGreenColor;
    } else {
        self.cloudStatusLabel.stringValue = @"";
    }

    self.launchAtLoginCheckbox.state = [RZLaunchAtLogin isEnabled] ? NSControlStateValueOn : NSControlStateValueOff;
    self.restoreOnUnsnapCheckbox.state = [RZStore.shared restoreOnUnsnap] ? NSControlStateValueOn : NSControlStateValueOff;
    NSInteger currentMs = [RZStore.shared snapDelayMs];
    NSInteger selIdx = 0;
    for (NSInteger i = 0; i < self.snapDelayPopup.numberOfItems; i++) {
        NSMenuItem *item = [self.snapDelayPopup itemAtIndex:i];
        if ([item.representedObject isKindOfClass:NSNumber.class] &&
            [item.representedObject integerValue] == currentMs) {
            selIdx = i;
            break;
        }
    }
    [self.snapDelayPopup selectItemAtIndex:selIdx];

    NSString *colorSpec = [RZStore.shared previewColor];
    NSString *styleSpec = [RZStore.shared previewStyle];
    NSColor *resolved = RZColorFromSpec(colorSpec);

    NSInteger selPreset = -1;
    NSArray<NSArray *> *presets = RZHighlightColorPresets();
    for (NSUInteger i = 0; i < presets.count; i++) {
        if ([presets[i][1] caseInsensitiveCompare:colorSpec] == NSOrderedSame) {
            selPreset = (NSInteger)i;
            break;
        }
    }
    if (selPreset >= 0) {
        [self.colorPresetPopup selectItemAtIndex:selPreset];
    } else {
        [self.colorPresetPopup selectItemAtIndex:self.colorPresetPopup.numberOfItems - 1];
    }
    self.colorWell.color = resolved;

    NSInteger segIdx = 0;
    if ([styleSpec isEqualToString:@"subtle"]) {
        segIdx = 1;
        self.styleDescLabel.stringValue = @"Low-opacity fill with a thin border so the underlying window stays bright.";
    } else if ([styleSpec isEqualToString:@"outline"]) {
        segIdx = 2;
        self.styleDescLabel.stringValue = @"Border stroke only — skips full-area translucent overlay blending.";
    } else {
        segIdx = 0;
        self.styleDescLabel.stringValue = @"Standard translucent highlight fill with an opaque accent border.";
    }
    [self.styleSegmented setSelectedSegment:segIdx];

    self.sampleView.previewColor = resolved;
    self.sampleView.previewStyle = styleSpec;
    self.sampleView.needsDisplay = YES;
}

- (void)showCloudStatus:(NSString *)msg isError:(BOOL)isErr {
    self.cloudStatusLabel.stringValue = msg ?: @"";
    self.cloudStatusLabel.textColor = isErr ? NSColor.systemRedColor : NSColor.controlAccentColor;
}

- (void)launchAtLoginToggled:(NSButton *)sender {
    BOOL enable = (sender.state == NSControlStateValueOn);
    NSError *error = nil;
    BOOL ok = [RZLaunchAtLogin setEnabled:enable error:&error];
    if (!ok) {
        RZLog(@"Failed to change launch at login: %@", error);
        sender.state = [RZLaunchAtLogin isEnabled] ? NSControlStateValueOn : NSControlStateValueOff;
        if (error) {
            NSAlert *alert = [NSAlert new];
            alert.messageText = @"Could not update Login Items";
            alert.informativeText = error.localizedDescription ?: @"An error occurred while updating startup settings.";
            [alert runModal];
        }
    } else {
        RZLog(@"Launch at login set to: %d", enable);
    }
    if (gApp) [gApp rebuildMenu];
}

- (void)restoreOnUnsnapToggled:(NSButton *)sender {
    BOOL enable = (sender.state == NSControlStateValueOn);
    [RZStore.shared setRestoreOnUnsnap:enable];
    RZLog(@"Restore on unsnap set to: %d", enable);
}

- (void)snapDelayChanged:(NSPopUpButton *)sender {
    NSNumber *val = sender.selectedItem.representedObject;
    if ([val isKindOfClass:NSNumber.class]) {
        [RZStore.shared setSnapDelayMs:[val integerValue]];
        RZLog(@"Snap delay set to %ld ms", (long)[val integerValue]);
    }
}

- (void)saveToCloudToggled:(NSButton *)sender {
    BOOL wantOn = (sender.state == NSControlStateValueOn);
    if (!wantOn) {
        [RZCloudSync.shared setAutoSyncEnabled:NO];
        RZLog(@"cloud: Save to iCloud disabled");
        [self refresh];
        return;
    }

    __weak typeof(self) ws = self;
    sender.enabled = NO;
    [RZCloudSync.shared checkRemoteExistsWithCompletion:^(BOOL exists) {
        ws.saveToCloudCheckbox.enabled = [RZCloudSync.shared isAvailable];
        if (!exists) {
            [RZCloudSync.shared setAutoSyncEnabled:YES];
            [RZCloudSync.shared pushActiveConfig:nil completion:^(BOOL ok, NSString *err) {
                [ws refresh];
                if (!ok) [ws showCloudStatus:(err ?: @"Save failed") isError:YES];
            }];
            return;
        }
        NSAlert *alert = [NSAlert new];
        alert.messageText = @"Settings already exist in iCloud Drive";
        alert.informativeText = @"Load your saved iCloud Drive settings onto this Mac, or keep and upload this Mac's current settings?";
        [alert addButtonWithTitle:@"Load from iCloud"];
        [alert addButtonWithTitle:@"Use This Mac's Settings"];
        [alert addButtonWithTitle:@"Cancel"];
        NSModalResponse resp = [alert runModal];
        if (resp == NSAlertFirstButtonReturn) {
            [RZCloudSync.shared setAutoSyncEnabled:YES];
            [RZCloudSync.shared pullActiveConfigWithCompletion:^(BOOL ok, NSString *err) {
                [ws refresh];
                if (!ok) [ws showCloudStatus:(err ?: @"Load failed") isError:YES];
            }];
        } else if (resp == NSAlertSecondButtonReturn) {
            [RZCloudSync.shared setAutoSyncEnabled:YES];
            [RZCloudSync.shared pushActiveConfig:nil completion:^(BOOL ok, NSString *err) {
                [ws refresh];
                if (!ok) [ws showCloudStatus:(err ?: @"Save failed") isError:YES];
            }];
        } else {
            ws.saveToCloudCheckbox.state = NSControlStateValueOff;
            [ws refresh];
        }
    }];
}

- (void)colorPresetChanged:(NSPopUpButton *)sender {
    NSString *val = sender.selectedItem.representedObject;
    if (![val isKindOfClass:NSString.class]) return;
    if ([val isEqualToString:@"custom"]) {
        [self.colorWell activate:YES];
        return;
    }
    [RZStore.shared setPreviewColor:val];
    [self refresh];
}

- (void)colorWellChanged:(NSColorWell *)sender {
    NSString *hex = RZHexFromColor(sender.color);
    [RZStore.shared setPreviewColor:hex];
    [self refresh];
}

- (void)previewStyleChanged:(NSSegmentedControl *)sender {
    NSInteger idx = sender.selectedSegment;
    NSString *style = (idx == 1) ? @"subtle" : ((idx == 2) ? @"outline" : @"translucent");
    [RZStore.shared setPreviewStyle:style];
    [self refresh];
}

- (void)importClicked:(id)sender {
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.allowedContentTypes = @[];
    panel.allowsMultipleSelection = NO;
    panel.canChooseDirectories = NO;
    panel.message = @"Choose a RectZones setup (.json) file to import";
    if ([panel runModal] != NSModalResponseOK || !panel.URL) return;

    NSData *data = [NSData dataWithContentsOfURL:panel.URL];
    id parsed = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if (![parsed isKindOfClass:NSDictionary.class]) {
        [self showCloudStatus:@"● Invalid JSON file" isError:YES];
        return;
    }
    [RZCloudSync.shared applyConfigAndRefreshUI:(NSDictionary *)parsed markRemote:NO];
    [self refresh];
    [self showCloudStatus:@"● Imported" isError:NO];
}

- (void)exportClicked:(id)sender {
    NSSavePanel *panel = [NSSavePanel savePanel];
    panel.nameFieldStringValue = [RZSetupSanitizedFilename(RZCurrentDeviceName()) stringByAppendingString:@" RectZones.json"];
    panel.message = @"Export your RectZones settings to a JSON file";
    if ([panel runModal] != NSModalResponseOK || !panel.URL) return;

    NSString *baseName = [panel.URL.lastPathComponent stringByDeletingPathExtension];
    NSDictionary *setup = RZSetupDictionary([RZStore.shared currentConfigDictionary],
                                            baseName, RZCurrentDeviceName(),
                                            MAX(1, (NSInteger)NSScreen.screens.count), NSDate.date);
    NSData *data = [NSJSONSerialization dataWithJSONObject:setup options:NSJSONWritingPrettyPrinted error:nil];
    BOOL ok = data && [data writeToURL:panel.URL atomically:YES];
    [self showCloudStatus:(ok ? @"● Exported" : @"● Export failed") isError:!ok];
}

@end

#pragma mark - Settings window

@interface RZSettings () <NSWindowDelegate, NSTabViewDelegate>
@property (nonatomic, strong) NSWindow *window;
@property (nonatomic, strong) NSTabView *tabs;
+ (instancetype)shared;
- (void)open;
- (void)openToTab:(NSString *)tabID;
@end

@implementation RZSettings

+ (instancetype)shared {
    static RZSettings *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [RZSettings new]; });
    return s;
}

- (void)open {
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    if (!self.window) [self build];
    [self.tabs tabViewItemAtIndex:0].view = [RZMonitorsUI.shared viewRefreshed];
    [self.tabs tabViewItemAtIndex:1].view = [RZShortcutsUI.shared viewRefreshed];
    [self.tabs tabViewItemAtIndex:2].view = [RZEditor.shared viewRefreshed];
    [self.tabs tabViewItemAtIndex:3].view = [RZGeneralUI.shared viewRefreshed];
    [self.window center];
    [self.window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

- (void)openToTab:(NSString *)tabID {
    [self open];
    if (!tabID.length) return;
    if ([tabID isEqualToString:@"displays"] || [tabID isEqualToString:@"snapping"] || [tabID isEqualToString:@"monitors"]) {
        [self.tabs selectTabViewItemWithIdentifier:@"monitors"];
    } else if ([tabID isEqualToString:@"shortcuts"]) {
        [self.tabs selectTabViewItemWithIdentifier:@"shortcuts"];
    } else if ([tabID isEqualToString:@"templates"] || [tabID isEqualToString:@"trigger"] || [tabID isEqualToString:@"grids"]) {
        [self.tabs selectTabViewItemWithIdentifier:@"grids"];
    } else if ([tabID isEqualToString:@"general"] || [tabID isEqualToString:@"cloud"] || [tabID isEqualToString:@"icloud"] || [tabID isEqualToString:@"sync"]) {
        [self.tabs selectTabViewItemWithIdentifier:@"general"];
    }
}

- (void)build {
    NSView *monitorsView = [RZMonitorsUI.shared viewRefreshed];
    NSView *shortcutView = [RZShortcutsUI.shared viewRefreshed];
    NSView *editorView = [RZEditor.shared viewRefreshed];
    NSView *generalView = [RZGeneralUI.shared viewRefreshed];
    NSSize es = editorView.frame.size;
    CGFloat maxW = MAX(es.width, MAX(monitorsView.frame.size.width, MAX(shortcutView.frame.size.width, generalView.frame.size.width)));
    CGFloat maxH = MAX(es.height, MAX(monitorsView.frame.size.height, MAX(shortcutView.frame.size.height, generalView.frame.size.height)));
    NSRect frame = NSMakeRect(0, 0, maxW + 28, maxH + 60);
    NSWindow *w = [[NSWindow alloc] initWithContentRect:frame
                                              styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable
                                                backing:NSBackingStoreBuffered
                                                  defer:NO];
    w.title = @"RectZones — Settings";
    w.delegate = self;
    w.releasedWhenClosed = NO;

    NSView *cv = w.contentView;

    // Tabs
    NSRect tabFrame = NSMakeRect(10, 10, cv.bounds.size.width - 20, cv.bounds.size.height - 20);
    self.tabs = [[NSTabView alloc] initWithFrame:tabFrame];
    self.tabs.delegate = self;
    self.tabs.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;

    NSTabViewItem *t1 = [[NSTabViewItem alloc] initWithIdentifier:@"monitors"];
    t1.label = @"Monitors";
    t1.view = monitorsView;
    [self.tabs addTabViewItem:t1];

    NSTabViewItem *t2 = [[NSTabViewItem alloc] initWithIdentifier:@"shortcuts"];
    t2.label = @"Shortcuts";
    t2.view = shortcutView;
    [self.tabs addTabViewItem:t2];

    NSTabViewItem *t3 = [[NSTabViewItem alloc] initWithIdentifier:@"grids"];
    t3.label = @"Zone Grids";
    t3.view = editorView;
    [self.tabs addTabViewItem:t3];

    NSTabViewItem *t4 = [[NSTabViewItem alloc] initWithIdentifier:@"general"];
    t4.label = @"General";
    t4.view = generalView;
    [self.tabs addTabViewItem:t4];

    [cv addSubview:self.tabs];

    self.window = w;
}

- (void)tabView:(NSTabView *)tabView willSelectTabViewItem:(NSTabViewItem *)tabViewItem {
    [RZShortcutsUI.shared cancelRecording];
    [RZEditor.shared cancelRecording];
}

- (void)windowDidResignKey:(NSNotification *)notification {
    [notification.object makeFirstResponder:nil];
    [RZShortcutsUI.shared cancelRecording];
    [RZEditor.shared cancelRecording];
}

- (void)windowWillClose:(NSNotification *)notification {
    [notification.object makeFirstResponder:nil];
    [RZShortcutsUI.shared cancelRecording];
    [RZEditor.shared cancelRecording];
    if (NSColorPanel.sharedColorPanelExists) [NSColorPanel.sharedColorPanel orderOut:nil];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
}

@end

#pragma mark - Application

// Menu bar icon: a 3x2 zone grid, echoing the app icon, with the top-left cell
// filled. Drawn here rather than shipped as an asset so there is still no binary
// blob in the repository — tools/makeicon.m does the same for the app icon.
//
// A template image, not text. The old "▦" was a font glyph, so its weight was
// whatever the system font happened to give it and it never matched the icons
// beside it. Marking the image as a template hands light/dark, menu bar size and
// vibrancy to macOS.
static NSImage *RZMenuBarImage(BOOL trusted) {
    const CGFloat side = 18;
    NSImage *img = [NSImage imageWithSize:NSMakeSize(side, side) flipped:NO
                           drawingHandler:^BOOL(NSRect rect) {
        // The grid is the same size in both states. Resizing it to make room for
        // the badge made the icon visibly grow the moment permission was granted;
        // the badge is overlaid instead, so only the badge appears and disappears.
        // The canvas is fixed either way, which is what stops the item changing
        // width — the old two-glyph "▦⚠" was wider than every neighbour.
        NSRect grid = NSInsetRect(rect, 1.5, 2.5);
        const NSInteger cols = 3, rows = 2;
        const CGFloat gap = 1.4;
        CGFloat cw = (NSWidth(grid) - (cols - 1) * gap) / cols;
        CGFloat ch = (NSHeight(grid) - (rows - 1) * gap) / rows;

        [NSColor.blackColor set];
        for (NSInteger r = 0; r < rows; r++) {
            for (NSInteger c = 0; c < cols; c++) {
                NSRect cell = NSMakeRect(NSMinX(grid) + c * (cw + gap),
                                         NSMinY(grid) + r * (ch + gap), cw, ch);
                NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:cell
                                                                  xRadius:1 yRadius:1];
                // Top-left cell solid, the rest outlined: the same "one zone is
                // active" idea the app icon uses.
                if (r == rows - 1 && c == 0) {
                    [p fill];
                } else {
                    p.lineWidth = 1;
                    [p stroke];
                }
            }
        }

        if (!trusted) {
            // Badge in the bottom-right. Punched clear of the grid first so it
            // reads as sitting on top rather than merging into the cell behind
            // it — at 18 pt a solid shape touching a stroked one turns to mush.
            NSBezierPath *warn = [NSBezierPath bezierPath];
            [warn moveToPoint:NSMakePoint(side - 6.2, 0.0)];
            [warn lineToPoint:NSMakePoint(side - 0.2, 0.0)];
            [warn lineToPoint:NSMakePoint(side - 3.2, 5.2)];
            [warn closePath];

            // Clear a hairline around the triangle before drawing it, so it reads
            // as sitting on top of the grid. At 18 pt a solid shape touching a
            // stroked one turns to mush without the separation.
            [NSGraphicsContext currentContext].compositingOperation = NSCompositingOperationDestinationOut;
            NSBezierPath *knock = [warn copy];
            knock.lineWidth = 2.4;
            [knock stroke];
            [knock fill];
            [NSGraphicsContext currentContext].compositingOperation = NSCompositingOperationSourceOver;

            // Drawn rather than borrowed from a font so it keeps the same optical
            // weight as the grid it sits against.
            [NSColor.blackColor set];
            [warn fill];
        }
        return YES;
    }];
    img.template = YES;
    return img;
}

@implementation RZApp

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    // Single instance: stale copies used to hold the tap without seeing settings changes
    for (NSRunningApplication *ra in [NSRunningApplication
             runningApplicationsWithBundleIdentifier:NSBundle.mainBundle.bundleIdentifier]) {
        if (ra.processIdentifier != NSProcessInfo.processInfo.processIdentifier) {
            RZLog(@"terminating stale instance pid=%d", ra.processIdentifier);
            [ra forceTerminate];
        }
    }
    RZLog(@"launched pid=%d trusted=%d template=%@ trigger=%@",
          NSProcessInfo.processInfo.processIdentifier, AXIsProcessTrusted(),
          RZStore.shared.active.name, RZStore.shared.trigger);

    self.statusItem = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    [self setMenuBarTrusted:AXIsProcessTrusted()];
    [self rebuildMenu];

    // Trigger the system dialog if Accessibility permission is missing
    NSDictionary *opts = @{(__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES};
    AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts);

    [RZHotkeys.shared reload];
    [RZDrag.shared start];
    if (!RZDrag.shared.running) {
        __block NSInteger polls = 0;
        self.permissionTimer = [NSTimer scheduledTimerWithTimeInterval:2.5 repeats:YES block:^(NSTimer *t) {
            [RZDrag.shared start];
            if (RZDrag.shared.running) {
                [t invalidate];
                self.permissionTimer = nil;
                [self setMenuBarTrusted:YES];
                RZLog(@"permission granted, layer active");
                [self rebuildMenu];
            } else {
                [self setMenuBarTrusted:NO];
                if (++polls % 10 == 0) RZLog(@"still no permission (poll %ld)", (long)polls);
            }
        }];
    }

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(screenParametersChanged:)
                                                 name:NSApplicationDidChangeScreenParametersNotification
                                               object:nil];

    [RZCloudSync.shared pullIfNewerOnLaunchWithCompletion:^(BOOL updated) {
        if (updated) [RZGeneralUI.shared refresh];
    }];
}

- (void)applicationDidBecomeActive:(NSNotification *)notification {
    static CFAbsoluteTime lastCheck = 0;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - lastCheck < 5.0) return;
    lastCheck = now;
    [RZCloudSync.shared pullIfNewerOnLaunchWithCompletion:^(BOOL updated) {
        if (updated) [RZGeneralUI.shared refresh];
    }];
}

- (void)screenParametersChanged:(NSNotification *)notification {
    RZInvalidateDisplayIDCache();
    [RZStore.shared invalidateCaches];
    [self rebuildMenu];
    [RZOverlay.shared hide];
    [RZFootprint.shared hide];
    [RZMonitorsUI.shared refresh];
}

- (void)setMenuBarTrusted:(BOOL)trusted {
    self.statusItem.button.image = RZMenuBarImage(trusted);
    self.statusItem.button.title = @"";
    // VoiceOver and the Accessibility inspector get the state that the icon shows
    // graphically; a bare image would otherwise read as an unlabelled button.
    self.statusItem.button.accessibilityLabel =
        trusted ? @"RectZones" : @"RectZones — Accessibility permission needed";
}

- (void)rebuildMenu {
    NSMenu *menu = [NSMenu new];

    if (!AXIsProcessTrusted()) {
        NSMenuItem *warn = [[NSMenuItem alloc] initWithTitle:@"⚠︎ Waiting for Accessibility permission…"
                                                      action:@selector(openAXSettings) keyEquivalent:@""];
        warn.target = self;
        [menu addItem:warn];
        [menu addItem:NSMenuItem.separatorItem];
    }

    NSArray<NSScreen *> *screens = NSScreen.screens;
    if (screens.count > 0) {
        NSMenuItem *header = [[NSMenuItem alloc] initWithTitle:@"Displays" action:nil keyEquivalent:@""];
        header.enabled = NO;
        [menu addItem:header];
        for (NSUInteger i = 0; i < screens.count; i++) {
            NSScreen *s = screens[i];
            NSString *dName = RZDisplayNameForScreen(s, i);
            NSString *orient = [RZStore.shared isPortraitForScreen:s] ? @"Portrait" : @"Landscape";
            NSString *title = [NSString stringWithFormat:@"  %@ (%@)", dName, orient];
            NSMenuItem *dItem = [[NSMenuItem alloc] initWithTitle:title action:@selector(displayMenuItemClicked:) keyEquivalent:@""];
            dItem.target = self;
            dItem.representedObject = RZDisplayIDForScreen(s);
            [menu addItem:dItem];
        }
        [menu addItem:NSMenuItem.separatorItem];
    }

    NSMenuItem *launchItem = [[NSMenuItem alloc] initWithTitle:@"Start on Startup (Launch at Login)"
                                                        action:@selector(toggleLaunchAtLogin:)
                                                 keyEquivalent:@""];
    launchItem.target = self;
    launchItem.state = [RZLaunchAtLogin isEnabled] ? NSControlStateValueOn : NSControlStateValueOff;
    [menu addItem:launchItem];

    NSMenuItem *settings = [[NSMenuItem alloc] initWithTitle:@"Settings…"
                                                      action:@selector(openSettings) keyEquivalent:@","];
    settings.target = self;
    [menu addItem:settings];

    [menu addItem:NSMenuItem.separatorItem];
    [menu addItem:[[NSMenuItem alloc] initWithTitle:@"Quit" action:@selector(terminate:) keyEquivalent:@"q"]];

    self.statusItem.menu = menu;
}

- (void)toggleLaunchAtLogin:(NSMenuItem *)sender {
    BOOL wantOn = !(sender.state == NSControlStateValueOn);
    NSError *error = nil;
    BOOL ok = [RZLaunchAtLogin setEnabled:wantOn error:&error];
    if (ok) {
        sender.state = wantOn ? NSControlStateValueOn : NSControlStateValueOff;
        [RZGeneralUI.shared refresh];
    } else {
        RZLog(@"Failed to toggle launch at login: %@", error);
        if (error) {
            NSAlert *alert = [NSAlert new];
            alert.messageText = @"Could not update Login Items";
            alert.informativeText = error.localizedDescription ?: @"An error occurred while updating startup settings.";
            [alert runModal];
        }
    }
}

- (void)openSettings {
    [RZSettings.shared open];
}

- (void)displayMenuItemClicked:(NSMenuItem *)sender {
    NSString *dispID = sender.representedObject;
    [RZSettings.shared openToTab:@"monitors"];
    if (dispID.length) {
        [RZMonitorsUI.shared selectDisplayID:dispID];
    }
}

- (void)openAXSettings {
    NSURL *url = [NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"];
    [NSWorkspace.sharedWorkspace openURL:url];
}

@end

#ifndef RZ_SNAPSHOT
int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSApplication *app = NSApplication.sharedApplication;
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        gApp = [RZApp new];
        app.delegate = gApp;
        [app run];
    }
    return 0;
}
#endif

#ifdef RZ_SNAPSHOT
#pragma mark - README screenshot generator
// Renders the real UI views to PNG offscreen (for README/docs).
// Derleme: clang -DRZ_SNAPSHOT -fobjc-arc src/main.m src/rzcore.m -o /tmp/rz-snap \
//          -framework Cocoa -framework Carbon -framework ApplicationServices

@interface RZSettings (RZSnap)
- (NSView *)buildTriggerView;
@end

@interface RZSnapBG : NSView
@property (nonatomic) NSRect winRel; // temsili pencerenin oransal konumu (boşsa merkez)
@end

@implementation RZSnapBG
- (void)drawRect:(NSRect)dirtyRect {
    NSGradient *g = [[NSGradient alloc]
        initWithStartingColor:[NSColor colorWithCalibratedRed:0.36 green:0.43 blue:0.56 alpha:1]
                  endingColor:[NSColor colorWithCalibratedRed:0.17 green:0.21 blue:0.31 alpha:1]];
    [g drawInRect:self.bounds angle:-90];
    // mock window being dragged
    NSRect rel = NSIsEmptyRect(self.winRel) ? NSMakeRect(0.31, 0.27, 0.36, 0.42) : self.winRel;
    NSRect w = NSMakeRect(self.bounds.size.width * rel.origin.x,
                          self.bounds.size.height * rel.origin.y,
                          self.bounds.size.width * rel.size.width,
                          self.bounds.size.height * rel.size.height);
    [[NSColor colorWithCalibratedWhite:0.98 alpha:0.93] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:w xRadius:12 yRadius:12] fill];
    NSRect tb = NSMakeRect(w.origin.x, NSMaxY(w) - 34, w.size.width, 34);
    [[NSColor colorWithCalibratedWhite:0.88 alpha:1] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:tb xRadius:12 yRadius:12] fill];
    NSArray *lights = @[NSColor.systemRedColor, NSColor.systemYellowColor, NSColor.systemGreenColor];
    for (int i = 0; i < 3; i++) {
        [[lights[i] colorWithAlphaComponent:0.9] setFill];
        [[NSBezierPath bezierPathWithOvalInRect:
            NSMakeRect(tb.origin.x + 12 + i * 20, NSMidY(tb) - 6, 12, 12)] fill];
    }
}
@end

// Settings views are transparent; on a dark page their labels vanish.
// Wrap them on an opaque light card before rendering.
@interface RZSnapCard : NSView
@end

@implementation RZSnapCard
- (void)drawRect:(NSRect)dirtyRect {
    [[NSColor colorWithCalibratedWhite:0.96 alpha:1] setFill];
    NSRectFill(self.bounds);
}
@end

static void RZSnapWrite(NSView *v, NSString *path) {
    v.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
    NSWindow *w = [[NSWindow alloc] initWithContentRect:v.frame
                                              styleMask:NSWindowStyleMaskBorderless
                                                backing:NSBackingStoreBuffered defer:NO];
    w.contentView = v;
    NSBitmapImageRep *rep = [v bitmapImageRepForCachingDisplayInRect:v.bounds];
    [v cacheDisplayInRect:v.bounds toBitmapImageRep:rep];
    [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:path atomically:YES];
    fprintf(stdout, "wrote: %s\n", path.UTF8String);
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        NSString *out = argc > 1 ? @(argv[1]) : @"docs";
        [NSFileManager.defaultManager createDirectoryAtPath:out
                                withIntermediateDirectories:YES attributes:nil error:nil];

        // Hero shot: drag + zones + swept multi-zone selection preview
        NSRect hero = NSMakeRect(0, 0, 1200, 750);
        NSView *heroV = [[NSView alloc] initWithFrame:hero];
        [heroV addSubview:[[RZSnapBG alloc] initWithFrame:hero]];
        RZZoneView *zones = [[RZZoneView alloc] initWithFrame:hero];
        double u = 1.0 / 3.0;
        zones.zones = @[RZZone(0, 0, u, .5), RZZone(u, 0, u, .5), RZZone(2 * u, 0, u, .5),
                        RZZone(0, .5, u, .5), RZZone(u, .5, u, .5), RZZone(2 * u, .5, u, .5)];
        zones.hovered = 4;
        NSMutableIndexSet *sel = [NSMutableIndexSet indexSet];
        [sel addIndex:3];
        [sel addIndex:4];
        zones.selected = sel;
        zones.covered = [NSIndexSet indexSet];
        [heroV addSubview:zones];
        RZSnapWrite(heroV, [out stringByAppendingPathComponent:@"shot-zones.png"]);

        // Drag & snap: Left Wide şablonu, büyük bölge hover'da
        NSRect fs = NSMakeRect(0, 0, 1000, 625);
        NSView *dragV = [[NSView alloc] initWithFrame:fs];
        [dragV addSubview:[[RZSnapBG alloc] initWithFrame:fs]];
        RZZoneView *dragZones = [[RZZoneView alloc] initWithFrame:fs];
        dragZones.zones = @[RZZone(0, 0, .62, 1), RZZone(.62, 0, .38, .5), RZZone(.62, .5, .38, .5)];
        dragZones.hovered = 0;
        dragZones.selected = [NSIndexSet indexSet];
        dragZones.covered = [NSIndexSet indexSet];
        [dragV addSubview:dragZones];
        RZSnapWrite(dragV, [out stringByAppendingPathComponent:@"shot-drag.png"]);

        // Süpürme: 2×2'de L-seçim, dördüncü hücre kaplama önizlemesiyle yanıyor
        NSView *spanV = [[NSView alloc] initWithFrame:fs];
        [spanV addSubview:[[RZSnapBG alloc] initWithFrame:fs]];
        RZZoneView *spanZones = [[RZZoneView alloc] initWithFrame:fs];
        spanZones.zones = @[RZZone(0, 0, .5, .5), RZZone(.5, 0, .5, .5),
                            RZZone(0, .5, .5, .5), RZZone(.5, .5, .5, .5)];
        NSMutableIndexSet *spanSel = [NSMutableIndexSet indexSet];
        [spanSel addIndex:0];
        [spanSel addIndex:1];
        [spanSel addIndex:2];
        spanZones.selected = spanSel;
        spanZones.hovered = 2;
        spanZones.covered = [NSIndexSet indexSetWithIndex:3];
        [spanV addSubview:spanZones];
        RZSnapWrite(spanV, [out stringByAppendingPathComponent:@"shot-span.png"]);

        // Edge snap: köşeye ittirilen pencere + çeyrek footprint
        NSView *edgeV = [[NSView alloc] initWithFrame:fs];
        RZSnapBG *edgeBG = [[RZSnapBG alloc] initWithFrame:fs];
        edgeBG.winRel = NSMakeRect(0.05, 0.42, 0.34, 0.4);
        [edgeV addSubview:edgeBG];
        RZFootprintView *fp = [[RZFootprintView alloc] initWithFrame:
            NSMakeRect(0, fs.size.height * 0.5, fs.size.width * 0.5, fs.size.height * 0.5)];
        [edgeV addSubview:fp];
        RZSnapWrite(edgeV, [out stringByAppendingPathComponent:@"shot-edge.png"]);

        NSArray *panels = @[
            @[[RZMonitorsUI.shared viewRefreshed], @"shot-monitors.png"],
            @[[RZMonitorsUI.shared viewRefreshed], @"shot-displays.png"],
            @[[RZMonitorsUI.shared viewRefreshed], @"shot-snapping.png"],
            @[[RZShortcutsUI.shared viewRefreshed], @"shot-shortcuts.png"],
            @[[RZEditor.shared viewRefreshed], @"shot-grids.png"],
            @[[RZEditor.shared viewRefreshed], @"shot-editor.png"],
            @[[RZGeneralUI.shared viewRefreshed], @"shot-general.png"],
        ];
        for (NSArray *pair in panels) {
            NSView *v = pair[0];
            CGFloat pad = 20;
            RZSnapCard *card = [[RZSnapCard alloc] initWithFrame:
                NSMakeRect(0, 0, v.frame.size.width + 2 * pad, v.frame.size.height + 2 * pad)];
            v.frame = NSMakeRect(pad, pad, v.frame.size.width, v.frame.size.height);
            [card addSubview:v];
            RZSnapWrite(card, [out stringByAppendingPathComponent:pair[1]]);
        }
    }
    return 0;
}
#endif
