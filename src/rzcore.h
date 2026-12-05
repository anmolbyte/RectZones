// RectZones core: the parts of the app that are just arithmetic and data.
//
// Zone geometry, placement math, config encoding, and the diagnostic log's
// timestamp formatting live here. Nothing in this file may touch the screen, the
// window server, the filesystem, the user's settings, or AppKit — every input
// arrives as an argument. That restriction is the whole point: it is what lets a
// test target link this file and exercise the math with no display, no running
// app, and no Accessibility grant.
//
// If a function here starts needing NSScreen, RZStore, or a file path, it has
// stopped being core logic and belongs back in main.m, with the system state
// passed in as a parameter instead.
//
// Foundation only — NSRect/NSPoint come from NSGeometry, CGRect/CGPoint from
// CoreGraphics underneath it. Do not import Cocoa or AppKit.

#import <Foundation/Foundation.h>

#pragma mark - Model

// Zone: relative to the screen's visible area (0-1), origin TOP-LEFT.
NSMutableDictionary *RZZone(double x, double y, double w, double h);

@interface RZTemplate : NSObject
@property (nonatomic, copy) NSString *uuid;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, strong) NSMutableArray<NSMutableDictionary *> *zones;
@end

// Deep (mutable) copy of zone dictionaries. valueForKey: on an array of
// NSDictionary does a dictionary lookup, so an explicit loop is required.
NSMutableArray<NSMutableDictionary *> *RZCopyZones(NSArray *zones);

RZTemplate *RZMakeTemplate(NSString *name, NSArray *zones);

// The templates a fresh install starts with.
NSArray<RZTemplate *> *RZPresetTemplates(void);

// Editor grid quantisation: two decimal places.
double RZSnap(double v);

#pragma mark - Coordinates

// CG/AX: origin at the primary screen's TOP-LEFT, y grows down.
// AppKit:  origin at the primary screen's BOTTOM-LEFT, y grows up.
// primaryHeight is NSMaxY of the primary screen's frame; the caller reads it
// from NSScreen so that the conversion itself stays testable.
NSPoint RZNSPointFromCG(CGPoint p, CGFloat primaryHeight);
CGRect  RZCGRectFromNS(NSRect r, CGFloat primaryHeight);

#pragma mark - Placement

// Placement gap: insets the target rect on all sides (like Rectangle's gaps).
// Skipped when the rect is too small to survive the inset.
NSRect RZPadRect(NSRect r, CGFloat gap);

// The zone's AppKit rect within a screen's visible frame.
NSRect RZZoneRectInFrame(NSDictionary *zone, NSRect visibleFrame);

// Index of the zone under an AppKit point, or -1. The point is clamped into the
// visible frame first: zones span visibleFrame but the cursor roams the whole
// screen, so a cursor in the menu bar or over the Dock would otherwise match
// nothing at exactly the moment the user is aiming for an edge.
NSInteger RZZoneIndexAtPoint(NSPoint p, NSRect visibleFrame, NSArray *zones);

// Index of the screen containing an AppKit point, or -1. frames holds each
// screen's full frame as an NSValue, in NSScreen.screens order.
//
// Falls back to an inclusive test on the max edges after the strict one fails:
// a cursor shoved to the top row arrives as CG y == 0, which converts to exactly
// NSMaxY(frame), and NSPointInRect treats the max edge as OUTSIDE — so the top
// row of the screen used to resolve to no screen at all. The other three edges
// clamp to width-1 / height-1 and never hit the exclusive bound.
NSInteger RZScreenIndexAtPoint(NSPoint p, NSArray<NSValue *> *frames);

#pragma mark - Config

// AppKit's NSEventModifierFlagControl / NSEventModifierFlagOption. Duplicated as
// plain numbers so this file need not import AppKit; main.m asserts at compile
// time that they still agree. An enum rather than `extern const` because only a
// constant expression can be checked by _Static_assert.
enum : NSUInteger {
    RZModControl = 1UL << 18,
    RZModOption  = 1UL << 19,
};

// Defaults: ⌃⌥↩ maximize, ⌃⌥→ sixths cycle.
NSDictionary *RZDefaultShortcuts(void);

// Decoding a config dictionary. Every one of these tolerates nil, a missing key,
// or a value of the wrong type — a truncated or hand-edited config.json must
// leave the app running on defaults rather than taking it down at launch.
NSMutableArray<RZTemplate *> *RZTemplatesFromConfig(NSDictionary *cfg);
NSString            *RZTriggerFromConfig(NSDictionary *cfg);   // default "cmd"
NSInteger            RZCustomKeyFromConfig(NSDictionary *cfg);  // default 0
NSInteger            RZGapFromConfig(NSDictionary *cfg);        // default 8
NSMutableDictionary *RZShortcutsFromConfig(NSDictionary *cfg);

// Picks wanted if it names a live template, else the first one.
NSString *RZResolveActiveUUID(NSString *wanted, NSArray<RZTemplate *> *templates);

#pragma mark - Orientation

// A display is portrait when it is taller than it is wide. Square counts as
// landscape: it is the status quo, and there is nothing to gain from treating an
// exactly-square display as the special case.
//
// Zones are ratios, so a landscape template is not *wrong* on a rotated display —
// it is just useless. Three columns on a 1080x1920 panel are 360 pt wide and
// 1920 tall, which is geometrically faithful and holds no real window.
BOOL RZFrameIsPortrait(NSRect frame);

// The template chosen for a display of this orientation.
//
// Portrait falls back to the landscape choice when no portrait template has been
// picked, so a config written before this existed behaves exactly as it did — one
// template for every screen — until someone deliberately assigns a second one.
NSString *RZActiveUUIDFromConfig(NSDictionary *cfg, BOOL portrait);

#pragma mark - Displays

// Per-display template overrides: display identifier string -> template UUID string.
NSMutableDictionary<NSString *, NSString *> *RZDisplaysFromConfig(NSDictionary *cfg);

// Resolves the template UUID to use for a given display.
// Checks in order:
// 1. Explicit display override in displayTemplates
// 2. activePortraitUUID if the display is portrait
// 3. activeUUID (landscape default)
NSString *RZTemplateUUIDForDisplay(NSString *displayID,
                                   BOOL isPortrait,
                                   NSDictionary<NSString *, NSString *> *displayTemplates,
                                   NSString *activeUUID,
                                   NSString *activePortraitUUID);

// Encoding, ready for NSJSONSerialization. activePortraitUUID may be nil, which
// is how "no separate portrait template" is represented — the key is then absent
// rather than duplicating the landscape choice, so the file stays readable by an
// older build. displayTemplates may also be nil or empty (absent from dict).
// snapping holds edge/corner snap preferences (absent if nil or empty).
NSDictionary *RZConfigDictionary(NSArray<RZTemplate *> *templates,
                                 NSString *activeUUID,
                                 NSString *activePortraitUUID,
                                 NSDictionary<NSString *, NSString *> *displayTemplates,
                                 NSString *trigger,
                                 NSInteger customKey,
                                 NSInteger gap,
                                 NSDictionary *shortcuts,
                                 NSDictionary *snapping);

// Cloud/Setup export helpers: wraps RZConfigDictionary with benign metadata
// (name, device, screen count, savedAt) that older decoders safely ignore.
NSString *RZSetupSanitizedFilename(NSString *name);
NSDictionary *RZSetupDictionary(NSDictionary *baseConfig,
                                NSString *name,
                                NSString *deviceName,
                                NSInteger screenCount,
                                NSDate *savedAt);
NSDictionary *RZSetupMetadataFromConfig(NSDictionary *cfg);

#pragma mark - Snapping

// Defaults: portrait top/bottom snap to halves, landscape top to maximize,
// landscape bottom to thirds, corners to quarters.
NSDictionary *RZDefaultSnappingConfig(void);
NSMutableDictionary *RZSnappingConfigFromConfig(NSDictionary *cfg);
BOOL RZIsDisabledAction(NSString *action);
NSString *RZSanitizePreviewStyle(id raw);
NSString *RZSanitizePreviewColor(id raw);

// Sanitizes a normalized zone dictionary {x, y, w, h} in [0..1] (min size 5%).
NSMutableDictionary *RZSanitizeCustomRect(id raw);

// Sanitizes a custom edge snap points array into mutable dictionaries.
NSMutableArray<NSMutableDictionary *> *RZSanitizeEdgePoints(id raw);

// Resolves a zone dictionary from an action string (or customRect when action == @"custom").
NSMutableDictionary *RZZoneForCustomOrAction(NSString *action, NSDictionary *customRect);

// Builds editable edge snap points matching the 5 default Horizontal Thirds bands on edge.
NSMutableArray<NSMutableDictionary *> *RZDefaultThirdsEdgePointsForEdge(NSString *edge);

// Returns effective visual/editable trigger bars for an edge (explicit edgePoints if any,
// otherwise the 5 Horizontal Thirds bands when edge=="bottom" && action=="thirds",
// or a single 0..1 bar representing the edge's single action).
NSArray<NSMutableDictionary *> *RZEffectiveEdgeBarsForEdge(NSString *edge,
                                                           BOOL isPortrait,
                                                           NSDictionary *snapConfig,
                                                           NSArray *templateZones);

// Finds the zone in a template that covers or is closest to normalized ratio (rx, ry).
NSMutableDictionary *RZTemplateZoneAtRatio(NSArray *zones, double rx, double ry);

// Resolves effective snapping configuration for a given displayID.
// Returns YES if displayID should be treated as portrait, honoring any explicit
// override in snapConfig[@"displayOrientations"] ("portrait" / "landscape")
// before falling back to detectedPortrait.
BOOL RZEffectiveIsPortraitForDisplay(NSString *displayID,
                                     BOOL detectedPortrait,
                                     NSDictionary *snapConfig);

// If displayID has an entry in snapConfig[@"displays"], its settings override
// the orientation defaults (portrait* or landscape*).
NSMutableDictionary *RZSnappingConfigForDisplay(NSString *displayID,
                                                BOOL isPortrait,
                                                NSDictionary *snapConfig);

// Resolves the normalized zone (0-1) for a specific screen area (tl, tr, bl, br, top, bottom, left, right).
// pointerRatioX (0-1) is used when bottom thirds are active (pass 0.5 if not from mouse position).
NSMutableDictionary *RZZoneForArea(NSString *area,
                                   BOOL isPortrait,
                                   NSDictionary *snapConfig,
                                   NSArray *templateZones,
                                   double pointerRatioX);

// Resolves edge & corner snapping for a dragged window.
// Returns a dictionary with keys @"zone" (NSDictionary) and @"kind" (NSString),
// or nil if the pointer is not within any snap threshold.
NSDictionary *RZSnapZoneForPointer(NSPoint ns,
                                   NSRect frame,
                                   NSRect visibleFrame,
                                   BOOL isPortrait,
                                   NSDictionary *snapConfig,
                                   NSArray *templateZones);

// Computes the restored CG frame when unsnapping a dragged window so the cursor
// remains at the same proportional horizontal position (grabRatioX) and vertical
// title-bar offset (grabOffsetY), clamped vertically so top >= minTopY.
CGRect RZUnsnapRestoredFrame(CGSize restoredSize,
                             CGPoint cursor,
                             double grabRatioX,
                             double grabOffsetY,
                             double minTopY);

// Computes an adjusted CG frame when an app enforces minimum/maximum/fixed
// window dimensions (actualSize != target.size). Full-span or centered targets
// center the constrained window instead of pinning it to target.origin (so
// maximizing System Settings centers it horizontally rather than slamming it
// to the left edge); edge-touching targets hug their respective edge, and
// oversized windows are clamped within container when they fit.
CGRect RZAlignedRectForConstrainedSize(CGRect target,
                                       CGSize actualSize,
                                       CGRect container);

#pragma mark - Diagnostics

// The prefix on every diagnostic log line: ISO 8601, local time, milliseconds and a
// numeric UTC offset — 2026-08-31T17:42:03.481+02:00. Always 29 characters. The date
// arrives as an argument so the format can be pinned by a test.
NSString *RZLogTimestamp(NSDate *date);

#pragma mark - Accessibility Zoom

// The screen point the user sees under the pointer while Accessibility Zoom is on.
// `glass` is where the event tap says the pointer is, which with Zoom on is a position
// on the physical display, not on the screen the user is looking at: the display shows
// a window of the screen magnified `factor` times around `centre`. All points and the
// display rect are CG coordinates (top-left origin). The result is clamped to the
// display, since the magnified window never leaves it. `factor` <= 1 (or an empty
// display) returns `glass` unchanged, so callers can pass whatever the system reports.
NSPoint RZZoomMapPoint(NSPoint glass, NSRect display, NSPoint centre, double factor);
