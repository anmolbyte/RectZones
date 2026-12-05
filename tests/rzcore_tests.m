// Tests for src/rzcore.m — the pure half of RectZones.
//
// Deliberately dependency-free: no XCTest, no SwiftPM, no Xcode project. This is
// a plain executable built by the same clang invocation as the app, so it runs
// anywhere the app builds, needs no display and no Accessibility grant, and
// leaves the reproducible app build untouched. `./test.sh` builds and runs it;
// a non-zero exit means something failed.

#import "rzcore.h"

#pragma mark - Harness

static int gChecks = 0, gFails = 0;
static const char *gGroup = "";

static void group(const char *name) { gGroup = name; }

static void ok(BOOL cond, const char *what) {
    gChecks++;
    if (!cond) { gFails++; fprintf(stderr, "FAIL  [%s] %s\n", gGroup, what); }
}

static void eqd(double got, double want, const char *what) {
    gChecks++;
    // Ratio math on screen sizes; anything looser would hide real drift.
    if (fabs(got - want) > 1e-9) {
        gFails++;
        fprintf(stderr, "FAIL  [%s] %s: got %.10f want %.10f\n", gGroup, what, got, want);
    }
}

static void eqi(NSInteger got, NSInteger want, const char *what) {
    gChecks++;
    if (got != want) {
        gFails++;
        fprintf(stderr, "FAIL  [%s] %s: got %ld want %ld\n", gGroup, what, (long)got, (long)want);
    }
}

static void eqs(NSString *got, NSString *want, const char *what) {
    gChecks++;
    if (![got isEqualToString:want]) {
        gFails++;
        fprintf(stderr, "FAIL  [%s] %s: got %s want %s\n",
                gGroup, what, got.UTF8String, want.UTF8String);
    }
}

static void eqrect(NSRect got, NSRect want, const char *what) {
    gChecks++;
    if (fabs(got.origin.x - want.origin.x) > 1e-9 || fabs(got.origin.y - want.origin.y) > 1e-9 ||
        fabs(got.size.width - want.size.width) > 1e-9 || fabs(got.size.height - want.size.height) > 1e-9) {
        gFails++;
        fprintf(stderr, "FAIL  [%s] %s:\n        got  {%g %g %g %g}\n        want {%g %g %g %g}\n",
                gGroup, what, got.origin.x, got.origin.y, got.size.width, got.size.height,
                want.origin.x, want.origin.y, want.size.width, want.size.height);
    }
}

static NSArray<NSValue *> *frames(NSRect a) { return @[[NSValue valueWithRect:a]]; }
static NSArray<NSValue *> *frames2(NSRect a, NSRect b) {
    return @[[NSValue valueWithRect:a], [NSValue valueWithRect:b]];
}

#pragma mark - Zone geometry

static void test_zone_rects(void) {
    group("zone geometry");
    NSRect vf = NSMakeRect(0, 0, 1000, 800);

    // Zones are ratios with a TOP-LEFT origin; AppKit rects have a BOTTOM-LEFT
    // origin, so a zone at y=0 must come back at the TOP of the frame.
    eqrect(RZZoneRectInFrame(RZZone(0, 0, .5, 1), vf), NSMakeRect(0, 0, 500, 800), "left half");
    eqrect(RZZoneRectInFrame(RZZone(.5, 0, .5, 1), vf), NSMakeRect(500, 0, 500, 800), "right half");
    eqrect(RZZoneRectInFrame(RZZone(0, 0, .5, .5), vf), NSMakeRect(0, 400, 500, 400), "top-left quarter sits high");
    eqrect(RZZoneRectInFrame(RZZone(0, .5, .5, .5), vf), NSMakeRect(0, 0, 500, 400), "bottom-left quarter sits low");
    eqrect(RZZoneRectInFrame(RZZone(0, 0, 1, 1), vf), vf, "full-screen zone equals the frame");

    // Thirds: the preset uses 1/3, which is not representable in binary. The
    // three columns must still tile the frame without a seam or an overlap.
    double u = 1.0 / 3.0;
    NSRect c0 = RZZoneRectInFrame(RZZone(0, 0, u, 1), vf);
    NSRect c1 = RZZoneRectInFrame(RZZone(u, 0, u, 1), vf);
    NSRect c2 = RZZoneRectInFrame(RZZone(2 * u, 0, u, 1), vf);
    eqd(NSMinX(c0), 0, "first third starts at the left edge");
    eqd(NSMaxX(c0), NSMinX(c1), "no seam between first and second third");
    eqd(NSMaxX(c1), NSMinX(c2), "no seam between second and third third");
    eqd(NSMaxX(c2), 1000, "third third ends at the right edge");

    // A screen that is not at the origin: the menu bar and Dock inset the visible
    // frame, and a second display can sit at a negative origin.
    NSRect off = NSMakeRect(-1920, 25, 1920, 1055);
    eqrect(RZZoneRectInFrame(RZZone(0, 0, 1, 1), off), off, "offset frame maps identically");
    eqrect(RZZoneRectInFrame(RZZone(.5, 0, .5, .5), off),
           NSMakeRect(-960, 25 + 1055.0 / 2, 960, 1055.0 / 2), "offset top-right quarter");

    // Fractional point sizes: scaled displays produce non-integer visible frames.
    NSRect frac = NSMakeRect(0, 0, 1512.5, 944.5);
    eqd(NSWidth(RZZoneRectInFrame(RZZone(0, 0, .5, 1), frac)), 1512.5 / 2, "half of a fractional width");
    eqd(NSMaxY(RZZoneRectInFrame(RZZone(0, 0, 1, 1), frac)), 944.5, "fractional frame keeps its top edge");

    group("zone geometry / degenerate");
    NSRect zero = NSMakeRect(0, 0, 0, 0);
    eqrect(RZZoneRectInFrame(RZZone(0, 0, 1, 1), zero), zero, "zero-size frame yields a zero rect");
    // A zone wider than the frame is a config the editor cannot produce but a
    // hand-edited file can. It should scale, not trap.
    eqd(NSWidth(RZZoneRectInFrame(RZZone(0, 0, 2, 1), vf)), 2000, "oversized zone scales rather than clamping");
    eqd(NSWidth(RZZoneRectInFrame(RZZone(0, 0, -1, 1), vf)), -1000, "negative width passes through as-is");
    // Missing keys read as 0 through -doubleValue; the result must be a zero rect
    // rather than garbage.
    eqrect(RZZoneRectInFrame(@{}, vf), NSMakeRect(0, 800, 0, 0), "empty zone dictionary is inert");
}

#pragma mark - Hit testing

static void test_zone_hit(void) {
    group("zone hit testing");
    NSRect vf = NSMakeRect(0, 0, 1000, 800);
    NSArray *halves = @[RZZone(0, 0, .5, 1), RZZone(.5, 0, .5, 1)];

    eqi(RZZoneIndexAtPoint(NSMakePoint(100, 400), vf, halves), 0, "left half");
    eqi(RZZoneIndexAtPoint(NSMakePoint(900, 400), vf, halves), 1, "right half");

    NSArray *quad = @[RZZone(0, 0, .5, .5), RZZone(.5, 0, .5, .5),
                      RZZone(0, .5, .5, .5), RZZone(.5, .5, .5, .5)];
    // AppKit y grows up, zone y grows down: a high y is the TOP row.
    eqi(RZZoneIndexAtPoint(NSMakePoint(250, 700), vf, quad), 0, "top-left quadrant");
    eqi(RZZoneIndexAtPoint(NSMakePoint(750, 700), vf, quad), 1, "top-right quadrant");
    eqi(RZZoneIndexAtPoint(NSMakePoint(250, 100), vf, quad), 2, "bottom-left quadrant");
    eqi(RZZoneIndexAtPoint(NSMakePoint(750, 100), vf, quad), 3, "bottom-right quadrant");

    group("zone hit testing / out of bounds");
    // Zones span the visible frame but the cursor roams the whole screen. Above
    // the frame is the menu bar, below is the Dock; both must clamp into the
    // nearest row instead of matching nothing — this is exactly where a user
    // aiming at a top corner ends up.
    eqi(RZZoneIndexAtPoint(NSMakePoint(250, 5000), vf, quad), 0, "far above clamps to the top row");
    eqi(RZZoneIndexAtPoint(NSMakePoint(250, -5000), vf, quad), 2, "far below clamps to the bottom row");
    eqi(RZZoneIndexAtPoint(NSMakePoint(-5000, 700), vf, quad), 0, "far left clamps to the left column");
    eqi(RZZoneIndexAtPoint(NSMakePoint(5000, 700), vf, quad), 1, "far right clamps to the right column");

    eqi(RZZoneIndexAtPoint(NSMakePoint(10, 10), NSMakeRect(0, 0, 0, 800), halves), -1, "zero-width frame matches nothing");
    eqi(RZZoneIndexAtPoint(NSMakePoint(10, 10), NSMakeRect(0, 0, 1000, 0), halves), -1, "zero-height frame matches nothing");
    eqi(RZZoneIndexAtPoint(NSMakePoint(10, 10), NSMakeRect(0, 0, -100, 800), halves), -1, "negative frame matches nothing");
    eqi(RZZoneIndexAtPoint(NSMakePoint(500, 400), vf, @[]), -1, "no zones matches nothing");

    // A template covering only part of the screen leaves a genuine gap; the
    // clamp must not invent a match there.
    NSArray *partial = @[RZZone(0, 0, .25, .25)];
    eqi(RZZoneIndexAtPoint(NSMakePoint(500, 400), vf, partial), -1, "point in an uncovered gap matches nothing");
}

#pragma mark - Screen resolution

static void test_screen_hit(void) {
    group("screen hit testing");
    NSRect main_ = NSMakeRect(0, 0, 1920, 1080);
    NSRect left  = NSMakeRect(-1920, 0, 1920, 1080);

    eqi(RZScreenIndexAtPoint(NSMakePoint(10, 10), frames(main_)), 0, "point inside the only screen");
    eqi(RZScreenIndexAtPoint(NSMakePoint(-10, 500), frames2(main_, left)), 1, "point on the second display");
    eqi(RZScreenIndexAtPoint(NSMakePoint(500, 500), frames2(main_, left)), 0, "point on the primary display");
    eqi(RZScreenIndexAtPoint(NSMakePoint(0, 0), @[]), -1, "no screens at all");

    // The regression this fallback exists for: a cursor shoved to the top row
    // arrives as CG y == 0, which converts to exactly NSMaxY(frame). NSPointInRect
    // treats the max edge as OUTSIDE, so the top row of the screen used to resolve
    // to no screen — killing the overlay precisely where the user aims for a top
    // corner. The inclusive retry must recover it.
    eqi(RZScreenIndexAtPoint(NSMakePoint(500, 1080), frames(main_)), 0, "top edge (CG y==0) still finds its screen");
    eqi(RZScreenIndexAtPoint(NSMakePoint(1920, 500), frames(main_)), 0, "right edge still finds its screen");
    eqi(RZScreenIndexAtPoint(NSMakePoint(1920, 1080), frames(main_)), 0, "top-right corner still finds its screen");
    eqi(RZScreenIndexAtPoint(NSMakePoint(9999, 9999), frames(main_)), -1, "a point on no screen is still unmatched");

    // Strict containment gets its full pass first, so an interior point never
    // loses to a neighbour that merely touches it edge-on.
    eqi(RZScreenIndexAtPoint(NSMakePoint(0, 500), frames2(left, main_)), 1,
        "shared edge goes to the screen that strictly contains the point");
}

#pragma mark - Coordinates and padding

static void test_coordinates(void) {
    group("coordinate conversion");
    CGFloat h = 1080;
    NSPoint p = RZNSPointFromCG(CGPointMake(100, 0), h);
    eqd(p.y, 1080, "CG top maps to AppKit top");
    eqd(RZNSPointFromCG(CGPointMake(100, 1080), h).y, 0, "CG bottom maps to AppKit bottom");
    eqd(p.x, 100, "x is unchanged");

    // Round trip: a rect converted out and back must land where it started.
    NSRect r = NSMakeRect(10, 20, 300, 400);
    CGRect cg = RZCGRectFromNS(r, h);
    eqd(cg.origin.y, 1080 - 420, "CG y is measured from the top of the primary screen");
    NSPoint back = RZNSPointFromCG(CGPointMake(cg.origin.x, cg.origin.y), h);
    eqd(back.y, NSMaxY(r), "converting back recovers the top edge");
    eqd(cg.size.width, 300, "width survives conversion");
    eqd(cg.size.height, 400, "height survives conversion");

    group("placement gap");
    NSRect big = NSMakeRect(0, 0, 1000, 800);
    eqrect(RZPadRect(big, 8), NSMakeRect(8, 8, 984, 784), "gap insets all four sides");
    eqrect(RZPadRect(big, 0), big, "zero gap is a no-op");
    eqrect(RZPadRect(big, -5), big, "negative gap is ignored");
    // A gap must never consume the window it is padding.
    eqrect(RZPadRect(NSMakeRect(0, 0, 20, 20), 8), NSMakeRect(0, 0, 20, 20), "gap skipped when the rect is too small");
    eqrect(RZPadRect(NSMakeRect(0, 0, 25, 20), 8), NSMakeRect(0, 0, 25, 20), "gap skipped when only one side would survive");
    eqrect(RZPadRect(NSMakeRect(0, 0, 0, 0), 8), NSMakeRect(0, 0, 0, 0), "zero rect is left alone");
    eqrect(RZPadRect(NSMakeRect(0, 0, -100, -100), 8), NSMakeRect(0, 0, -100, -100), "negative rect is left alone");

    group("editor snap");
    eqd(RZSnap(0.333333333), 0.33, "snaps to two decimals");
    eqd(RZSnap(0.335), 0.34, "rounds half up");
    eqd(RZSnap(0), 0, "zero stays zero");
    eqd(RZSnap(1), 1, "one stays one");
    eqd(RZSnap(-0.126), -0.13, "negatives round away from zero");
}

#pragma mark - Config

static void test_config(void) {
    group("config defaults");
    eqi((NSInteger)RZTemplatesFromConfig(nil).count, 5, "nil config yields the presets");
    ok([RZTriggerFromConfig(nil) isEqualToString:@"cmd"], "trigger defaults to cmd");
    eqi(RZGapFromConfig(nil), 8, "gap defaults to 8");
    eqi(RZCustomKeyFromConfig(nil), 0, "customKey defaults to 0");
    eqi((NSInteger)RZShortcutsFromConfig(nil).count, 2, "two default shortcuts");

    // An explicit 0 is a real setting, not an absent one.
    eqi(RZGapFromConfig(@{@"gap": @0}), 0, "explicit gap 0 survives");
    eqi(RZGapFromConfig(@{@"gap": @24}), 24, "explicit gap is read");
    ok([RZTriggerFromConfig(@{@"trigger": @"fn"}) isEqualToString:@"fn"], "explicit trigger is read");
    ok([RZTriggerFromConfig(@{@"trigger": @"none"}) isEqualToString:@"none"], "disabled trigger is preserved");

    group("config round trip");
    NSDictionary *cfg = RZConfigDictionary(RZPresetTemplates(), @"abc", nil, nil, @"alt", 7, 12, RZDefaultShortcuts(), nil);
    ok([NSJSONSerialization isValidJSONObject:cfg], "encoded config is serialisable");
    eqi((NSInteger)[cfg[@"templates"] count], 5, "all templates encoded");
    ok([cfg[@"trigger"] isEqualToString:@"alt"], "trigger encoded");
    eqi([cfg[@"gap"] integerValue], 12, "gap encoded");
    eqi([cfg[@"customKey"] integerValue], 7, "customKey encoded");

    // Encode then decode must be lossless for the fields the app relies on.
    NSMutableArray<RZTemplate *> *back = RZTemplatesFromConfig(cfg);
    eqi((NSInteger)back.count, 5, "decode recovers every template");
    eqi(RZGapFromConfig(cfg), 12, "decode recovers the gap");
    ok([RZTriggerFromConfig(cfg) isEqualToString:@"alt"], "decode recovers the trigger");
    eqi((NSInteger)back[0].zones.count, 2, "Halves still has two zones after a round trip");

    group("config corruption");
    // config.json is a plain file in Application Support that a user is free to
    // edit or truncate. None of this may take the app down at launch — the old
    // inline decoder sent whatever JSON held straight to -integerValue.
    NSDictionary *junk[] = {
        @{},
        @{@"templates": @"not-an-array"},
        @{@"templates": @[@"nope", @42, @{}]},
        @{@"gap": [NSNull null], @"trigger": @99, @"customKey": @"seven", @"shortcuts": @[]},
        @{@"templates": @[@{@"zones": @[]}]},
        @{@"templates": @[@{@"uuid": @7, @"name": @[], @"zones": @[@{@"x": @0, @"y": @0, @"w": @1, @"h": @1}]}]},
    };
    for (int i = 0; i < 6; i++) {
        NSDictionary *g = junk[i];
        ok(RZTemplatesFromConfig(g).count > 0, "corrupt config still yields usable templates");
        ok(RZTriggerFromConfig(g) != nil, "corrupt config still yields a trigger");
        RZGapFromConfig(g);
        RZCustomKeyFromConfig(g);
        ok(RZShortcutsFromConfig(g) != nil, "corrupt config still yields shortcuts");
    }
    // A zone-less template is unusable — it would strand the user on an empty
    // overlay — so it must be dropped rather than carried through. When dropping
    // it empties the list, the presets take over.
    NSMutableArray<RZTemplate *> *emptied = RZTemplatesFromConfig(@{@"templates": @[@{@"name": @"Ghost", @"zones": @[]}]});
    eqi((NSInteger)emptied.count, 5, "a template with no zones is dropped and the presets fill in");
    for (RZTemplate *t in emptied) ok(t.zones.count > 0, "no surviving template is zone-less");

    // Dropping the empty one must not take valid siblings with it.
    NSDictionary *mixed = @{@"templates": @[@{@"name": @"Ghost", @"zones": @[]},
                                            @{@"name": @"Real", @"zones": @[@{@"x": @0, @"y": @0, @"w": @1, @"h": @1}]}]};
    NSMutableArray<RZTemplate *> *kept = RZTemplatesFromConfig(mixed);
    eqi((NSInteger)kept.count, 1, "only the zone-less template is dropped");
    ok([kept[0].name isEqualToString:@"Real"], "the valid sibling survives");

    // Wrong-typed uuid/name are replaced, but the valid zones are kept.
    NSMutableArray<RZTemplate *> *repaired = RZTemplatesFromConfig(junk[5]);
    eqi((NSInteger)repaired.count, 1, "template with junk metadata but real zones is kept");
    ok([repaired[0].name isEqualToString:@"Untitled"], "junk name replaced with a placeholder");
    ok(repaired[0].uuid.length > 0, "junk uuid replaced with a generated one");

    group("active template resolution");
    NSMutableArray<RZTemplate *> *ts = RZTemplatesFromConfig(nil);
    ok([RZResolveActiveUUID(ts[2].uuid, ts) isEqualToString:ts[2].uuid], "a live uuid is kept");
    ok([RZResolveActiveUUID(@"missing", ts) isEqualToString:ts[0].uuid], "a dangling uuid falls back to the first");
    ok([RZResolveActiveUUID(nil, ts) isEqualToString:ts[0].uuid], "no uuid falls back to the first");
    ok(RZResolveActiveUUID(@"anything", @[]) == nil, "no templates yields nil rather than a crash");

    group("orientation");
    ok(!RZFrameIsPortrait(NSMakeRect(0, 0, 2560, 1607)), "a wide display is landscape");
    ok(RZFrameIsPortrait(NSMakeRect(2560, 0, 1080, 1920)), "a rotated display is portrait");
    ok(!RZFrameIsPortrait(NSMakeRect(0, 0, 1000, 1000)), "square counts as landscape, not a third case");
    ok(!RZFrameIsPortrait(NSMakeRect(-1920, 25, 1920, 1055)), "orientation ignores where the screen sits");
    ok(RZFrameIsPortrait(NSMakeRect(0, 0, 0, 10)), "a degenerate frame still answers rather than trapping");

    group("per-orientation template selection");
    // A config written before this feature existed has only "active". Both
    // orientations must resolve to it, so nothing changes for anyone who has not
    // asked for a portrait template.
    NSDictionary *legacy = @{@"active": @"aaa"};
    ok([RZActiveUUIDFromConfig(legacy, NO) isEqualToString:@"aaa"], "old config: landscape uses the single choice");
    ok([RZActiveUUIDFromConfig(legacy, YES) isEqualToString:@"aaa"], "old config: portrait uses it too");

    NSDictionary *split = @{@"active": @"aaa", @"activePortrait": @"bbb"};
    ok([RZActiveUUIDFromConfig(split, NO) isEqualToString:@"aaa"], "split config: landscape");
    ok([RZActiveUUIDFromConfig(split, YES) isEqualToString:@"bbb"], "split config: portrait");

    // Wrong types must not take the app down, and must not invent a binding.
    ok(RZActiveUUIDFromConfig(@{@"active": @42, @"activePortrait": @[]}, YES) == nil,
       "garbage in both fields yields no choice rather than a crash");
    ok([RZActiveUUIDFromConfig(@{@"active": @"aaa", @"activePortrait": @7}, YES) isEqualToString:@"aaa"],
       "a garbage portrait field falls back to landscape");
    ok(RZActiveUUIDFromConfig(nil, YES) == nil, "no config yields no choice");

    group("per-orientation encoding");
    NSArray<RZTemplate *> *ps = RZPresetTemplates();
    // Absent, not mirrored: an older build must not meet a key it cannot read,
    // and "no portrait template" has to survive a round trip as absent.
    NSDictionary *noSplit = RZConfigDictionary(ps, @"aaa", nil, nil, @"cmd", 0, 8, RZDefaultShortcuts(), nil);
    ok(noSplit[@"activePortrait"] == nil, "no portrait template writes no key at all");
    ok([RZActiveUUIDFromConfig(noSplit, YES) isEqualToString:@"aaa"], "and still reads back as one template everywhere");

    NSDictionary *withSplit = RZConfigDictionary(ps, @"aaa", @"bbb", nil, @"cmd", 0, 8, RZDefaultShortcuts(), nil);
    ok([withSplit[@"activePortrait"] isEqualToString:@"bbb"], "a portrait template is written");
    ok([RZActiveUUIDFromConfig(withSplit, YES) isEqualToString:@"bbb"], "and reads back");
    ok([RZActiveUUIDFromConfig(withSplit, NO) isEqualToString:@"aaa"], "without disturbing landscape");
    ok([NSJSONSerialization isValidJSONObject:withSplit], "still serialisable");
    ok(RZConfigDictionary(ps, @"aaa", @"", nil, @"cmd", 0, 8, nil, nil)[@"activePortrait"] == nil,
       "an empty portrait uuid is treated as unset, not written as an empty string");

    group("per-display template selection");
    NSDictionary *dt = @{@"disp-1": @"custom-1", @"disp-2": @"custom-2"};
    ok([RZTemplateUUIDForDisplay(@"disp-1", NO, dt, @"land", @"port") isEqualToString:@"custom-1"],
       "custom display override takes precedence on landscape display");
    ok([RZTemplateUUIDForDisplay(@"disp-1", YES, dt, @"land", @"port") isEqualToString:@"custom-1"],
       "custom display override takes precedence on portrait display");
    ok([RZTemplateUUIDForDisplay(@"disp-other", NO, dt, @"land", @"port") isEqualToString:@"land"],
       "unbound display uses landscape default when landscape");
    ok([RZTemplateUUIDForDisplay(@"disp-other", YES, dt, @"land", @"port") isEqualToString:@"port"],
       "unbound display uses portrait default when portrait");
    ok([RZTemplateUUIDForDisplay(@"disp-other", YES, dt, @"land", nil) isEqualToString:@"land"],
       "portrait display falls back to landscape when portrait default unset");
    ok([RZTemplateUUIDForDisplay(nil, NO, dt, @"land", @"port") isEqualToString:@"land"],
       "nil display uses orientation default");
    ok([RZTemplateUUIDForDisplay(nil, YES, dt, @"land", @"port") isEqualToString:@"port"],
       "nil display on portrait uses portrait default");

    group("per-display config decoding");
    ok(RZDisplaysFromConfig(nil).count == 0, "nil config yields empty displays dict");
    ok(RZDisplaysFromConfig(@{}).count == 0, "empty config yields empty displays dict");
    ok(RZDisplaysFromConfig(@{@"displays": @"junk"}).count == 0, "non-dict displays yields empty");
    NSDictionary *corruptDisp = @{@"displays": @{@"d1": @123, @456: @"t1", @"d2": @"t2", @"d3": @""}};
    NSDictionary *cleaned = RZDisplaysFromConfig(corruptDisp);
    eqi((NSInteger)cleaned.count, 1, "only valid string-string pairs survive");
    ok([cleaned[@"d2"] isEqualToString:@"t2"], "valid entry recovered");

    group("per-display encoding");
    NSDictionary *noDisp = RZConfigDictionary(ps, @"aaa", nil, nil, @"cmd", 0, 8, RZDefaultShortcuts(), nil);
    ok(noDisp[@"displays"] == nil, "nil displays writes no key");
    NSDictionary *emptyDisp = RZConfigDictionary(ps, @"aaa", nil, @{}, @"cmd", 0, 8, RZDefaultShortcuts(), nil);
    ok(emptyDisp[@"displays"] == nil, "empty displays writes no key");
    NSDictionary *withDisp = RZConfigDictionary(ps, @"aaa", nil, @{@"disp-uuid": @"tmpl-uuid"}, @"cmd", 0, 8, RZDefaultShortcuts(), nil);
    ok(withDisp[@"displays"] != nil, "displays dictionary written");
    ok([withDisp[@"displays"][@"disp-uuid"] isEqualToString:@"tmpl-uuid"], "displays mapping preserved");
    ok([NSJSONSerialization isValidJSONObject:withDisp], "withDisp is valid JSON");

    group("snapping config and zone resolution");
    NSDictionary *defSnap = RZDefaultSnappingConfig();
    ok([defSnap[@"portraitTop"] isEqualToString:@"topHalf"], "portrait top defaults to topHalf");
    ok([defSnap[@"portraitBottom"] isEqualToString:@"bottomHalf"], "portrait bottom defaults to bottomHalf");
    ok([defSnap[@"landscapeTop"] isEqualToString:@"maximize"], "landscape top defaults to maximize");
    ok([defSnap[@"landscapeBottom"] isEqualToString:@"thirds"], "landscape bottom defaults to thirds");
    eqi([defSnap[@"cornerCustomWidth"] integerValue], 50, "custom corner width defaults to 50");
    eqi([defSnap[@"snapDelayMs"] integerValue], 0, "snap delay defaults to 0 ms (instant)");
    ok([defSnap[@"restoreOnUnsnap"] boolValue], "restore on unsnap defaults to YES");

    NSDictionary *snapCfgRound = RZConfigDictionary(ps, @"aaa", nil, nil, @"cmd", 0, 8, nil, defSnap);
    ok(snapCfgRound[@"snapping"] != nil, "snapping dictionary encoded");
    ok([snapCfgRound[@"snapping"][@"portraitTop"] isEqualToString:@"topHalf"], "snapping preserved in config");
    eqi([snapCfgRound[@"snapping"][@"snapDelayMs"] integerValue], 0, "snap delay encoded in config");
    ok([snapCfgRound[@"snapping"][@"restoreOnUnsnap"] boolValue], "restore on unsnap encoded in config");

    // Decoding corrupt or custom snapping configs
    ok(RZSnappingConfigFromConfig(nil).count == RZDefaultSnappingConfig().count, "nil config gets defaults");
    ok(RZSnappingConfigFromConfig(@{}).count == RZDefaultSnappingConfig().count, "empty config gets defaults");
    NSDictionary *customSnapIn = @{@"snapping": @{@"portraitTop": @"maximize", @"portraitTL": @"topHalf", @"cornerCustomWidth": @35, @"cornerCustomHeight": @150, @"snapDelayMs": @120, @"restoreOnUnsnap": @NO}};
    NSDictionary *customDecoded = RZSnappingConfigFromConfig(customSnapIn);
    ok([customDecoded[@"portraitTop"] isEqualToString:@"maximize"], "custom portraitTop recovered");
    ok([customDecoded[@"portraitTL"] isEqualToString:@"topHalf"], "custom portraitTL recovered");
    eqi([customDecoded[@"cornerCustomWidth"] integerValue], 35, "valid custom corner width recovered");
    eqi([customDecoded[@"cornerCustomHeight"] integerValue], 50, "out-of-range corner height clamped to default");
    eqi([customDecoded[@"snapDelayMs"] integerValue], 120, "custom snap delay recovered");
    ok(![customDecoded[@"restoreOnUnsnap"] boolValue], "custom restore on unsnap recovered");

    // Legacy migration check: portraitCorners -> individual corners
    NSDictionary *legacySnap = @{@"snapping": @{@"portraitCorners": @"halves"}};
    NSDictionary *legacyDecoded = RZSnappingConfigFromConfig(legacySnap);
    ok([legacyDecoded[@"portraitTL"] isEqualToString:@"halves"], "legacy portraitCorners sets portraitTL");
    ok([legacyDecoded[@"portraitBR"] isEqualToString:@"halves"], "legacy portraitCorners sets portraitBR");

    // Template zone ratio lookup
    NSArray *halvesZones = @[RZZone(0, 0, 0.5, 1), RZZone(0.5, 0, 0.5, 1)];
    NSDictionary *tzLeft = RZTemplateZoneAtRatio(halvesZones, 0.0, 0.0);
    eqd([tzLeft[@"w"] doubleValue], 0.5, "left half found at (0, 0)");
    eqd([tzLeft[@"x"] doubleValue], 0.0, "left half origin x is 0");
    NSDictionary *tzRight = RZTemplateZoneAtRatio(halvesZones, 1.0, 0.5);
    eqd([tzRight[@"x"] doubleValue], 0.5, "right half found at (1, 0.5)");
    ok(RZTemplateZoneAtRatio(@[], 0.5, 0.5) == nil, "empty template returns nil");

    // Pointer zone snapping on Portrait display (1080x1920)
    NSRect portFrame = NSMakeRect(0, 0, 1080, 1920);
    NSRect portVis = NSMakeRect(0, 0, 1080, 1895); // 25px menu bar
    // Slamming to top edge
    NSDictionary *snapTopPort = RZSnapZoneForPointer(NSMakePoint(540, 1910), portFrame, portVis, YES, nil, halvesZones);
    ok(snapTopPort != nil, "top slam detected on portrait");
    ok([snapTopPort[@"kind"] isEqualToString:@"top"], "kind is top");
    eqd([snapTopPort[@"zone"][@"h"] doubleValue], 0.5, "portrait top slam defaults to TOP HALF (h=0.5)");
    eqd([snapTopPort[@"zone"][@"y"] doubleValue], 0.0, "portrait top slam defaults to TOP HALF (y=0)");
    eqd([snapTopPort[@"zone"][@"w"] doubleValue], 1.0, "portrait top slam spans full width (w=1.0)");

    // Slamming to bottom edge
    NSDictionary *snapBotPort = RZSnapZoneForPointer(NSMakePoint(540, 5), portFrame, portVis, YES, nil, halvesZones);
    ok(snapBotPort != nil, "bottom slam detected on portrait");
    ok([snapBotPort[@"kind"] isEqualToString:@"bottom"], "kind is bottom");
    eqd([snapBotPort[@"zone"][@"h"] doubleValue], 0.5, "portrait bottom slam defaults to BOTTOM HALF (h=0.5)");
    eqd([snapBotPort[@"zone"][@"y"] doubleValue], 0.5, "portrait bottom slam starts at y=0.5");

    // Corners on portrait default to quarters
    NSDictionary *snapTLPort = RZSnapZoneForPointer(NSMakePoint(5, 1900), portFrame, portVis, YES, nil, halvesZones);
    ok(snapTLPort != nil, "top-left corner detected on portrait");
    ok([snapTLPort[@"kind"] isEqualToString:@"tl"], "kind is tl");
    eqd([snapTLPort[@"zone"][@"w"] doubleValue], 0.5, "corner width is 0.5");
    eqd([snapTLPort[@"zone"][@"h"] doubleValue], 0.5, "corner height is 0.5");

    // Individual corner selection test: Top-Left -> Top Half, Top-Right -> Top Half
    NSDictionary *indivCornerSnap = @{
        @"portraitTL": @"topHalf",
        @"portraitTR": @"topHalf",
        @"portraitBL": @"bottomHalf",
        @"portraitBR": @"bottomHalf"
    };
    NSDictionary *indivTL = RZSnapZoneForPointer(NSMakePoint(5, 1900), portFrame, portVis, YES, indivCornerSnap, halvesZones);
    eqd([indivTL[@"zone"][@"w"] doubleValue], 1.0, "individual TL corner snaps to Top Half width");
    eqd([indivTL[@"zone"][@"h"] doubleValue], 0.5, "individual TL corner snaps to Top Half height");
    NSDictionary *indivBR = RZSnapZoneForPointer(NSMakePoint(1075, 5), portFrame, portVis, YES, indivCornerSnap, halvesZones);
    eqd([indivBR[@"zone"][@"w"] doubleValue], 1.0, "individual BR corner snaps to Bottom Half width");
    eqd([indivBR[@"zone"][@"y"] doubleValue], 0.5, "individual BR corner snaps to Bottom Half y");

    // Direct RZZoneForArea lookup
    NSDictionary *zTLHalf = RZZoneForArea(@"tl", YES, indivCornerSnap, halvesZones, 0.5);
    eqd([zTLHalf[@"h"] doubleValue], 0.5, "RZZoneForArea returns top half for TL");
    NSDictionary *zTRHalf = RZZoneForArea(@"tr", YES, indivCornerSnap, halvesZones, 0.5);
    eqd([zTRHalf[@"h"] doubleValue], 0.5, "RZZoneForArea returns top half for TR");
    NSDictionary *zBLHalf = RZZoneForArea(@"bl", YES, indivCornerSnap, halvesZones, 0.5);
    eqd([zBLHalf[@"y"] doubleValue], 0.5, "RZZoneForArea returns bottom half for BL");

    // Pointer zone snapping on Landscape display (2304x1296)
    NSRect landFrame = NSMakeRect(0, 0, 2304, 1296);
    NSRect landVis = NSMakeRect(0, 0, 2304, 1266);
    NSDictionary *snapTopLand = RZSnapZoneForPointer(NSMakePoint(1152, 1290), landFrame, landVis, NO, nil, halvesZones);
    ok(snapTopLand != nil, "top slam detected on landscape");
    eqd([snapTopLand[@"zone"][@"w"] doubleValue], 1.0, "landscape top slam maximizes (w=1.0)");
    eqd([snapTopLand[@"zone"][@"h"] doubleValue], 1.0, "landscape top slam maximizes (h=1.0)");

    // Custom corner size tweak: 40% width, 60% height
    NSDictionary *customCornerSnap = @{@"landscapeCorners": @"custom", @"cornerCustomWidth": @40, @"cornerCustomHeight": @60};
    NSDictionary *snapTLCustom = RZSnapZoneForPointer(NSMakePoint(5, 1280), landFrame, landVis, NO, customCornerSnap, halvesZones);
    ok(snapTLCustom != nil, "custom corner detected");
    eqd([snapTLCustom[@"zone"][@"w"] doubleValue], 0.4, "custom corner width 0.4");
    eqd([snapTLCustom[@"zone"][@"h"] doubleValue], 0.6, "custom corner height 0.6");

    // Halves corner mode on portrait
    NSDictionary *halvesCornerSnap = @{@"portraitCorners": @"halves"};
    NSDictionary *snapTLHalves = RZSnapZoneForPointer(NSMakePoint(5, 1900), portFrame, portVis, YES, halvesCornerSnap, halvesZones);
    eqd([snapTLHalves[@"zone"][@"w"] doubleValue], 1.0, "halves corner mode on portrait gives top half width");
    eqd([snapTLHalves[@"zone"][@"h"] doubleValue], 0.5, "halves corner mode on portrait gives top half height");

    // Snap to active template mode
    NSDictionary *tmplSnap = @{@"portraitTop": @"template"};
    NSArray *threeRows = @[RZZone(0, 0, 1, 1.0/3.0), RZZone(0, 1.0/3.0, 1, 1.0/3.0), RZZone(0, 2.0/3.0, 1, 1.0/3.0)];
    NSDictionary *snapTopTmpl = RZSnapZoneForPointer(NSMakePoint(540, 1910), portFrame, portVis, YES, tmplSnap, threeRows);
    eqd([snapTopTmpl[@"zone"][@"h"] doubleValue], 1.0/3.0, "template mode snaps to top row of three-row template");

    // Per-display snapping configuration tests
    group("per-display snapping configuration");
    NSDictionary *effLandDef = RZSnappingConfigForDisplay(nil, NO, nil);
    ok(![effLandDef[@"isCustom"] boolValue], "default display has isCustom == NO");
    ok([effLandDef[@"top"] isEqualToString:@"maximize"], "default landscape top is maximize");
    ok([effLandDef[@"bottom"] isEqualToString:@"thirds"], "default landscape bottom is thirds");

    NSDictionary *effPortDef = RZSnappingConfigForDisplay(nil, YES, nil);
    ok(![effPortDef[@"isCustom"] boolValue], "default portrait display has isCustom == NO");
    ok([effPortDef[@"top"] isEqualToString:@"topHalf"], "default portrait top is topHalf");
    ok([effPortDef[@"bottom"] isEqualToString:@"bottomHalf"], "default portrait bottom is bottomHalf");

    NSDictionary *cfgWithDispSnap = @{
        @"landscapeTop": @"maximize",
        @"displays": @{
            @"monitor-ultrawide": @{
                @"top": @"topHalf",
                @"tl": @"leftHalf",
                @"tr": @"rightHalf",
                @"cornerCustomWidth": @30,
                @"cornerCustomHeight": @70
            }
        }
    };

    // monitor-ultrawide has custom overrides
    NSDictionary *effCustom = RZSnappingConfigForDisplay(@"monitor-ultrawide", NO, cfgWithDispSnap);
    ok([effCustom[@"isCustom"] boolValue], "monitor-ultrawide resolves isCustom == YES");
    ok([effCustom[@"top"] isEqualToString:@"topHalf"], "custom top override took effect (topHalf)");
    ok([effCustom[@"tl"] isEqualToString:@"leftHalf"], "custom tl override took effect (leftHalf)");
    ok([effCustom[@"tr"] isEqualToString:@"rightHalf"], "custom tr override took effect (rightHalf)");
    eqi([effCustom[@"cornerCustomWidth"] integerValue], 30, "custom corner width 30%");
    eqi([effCustom[@"cornerCustomHeight"] integerValue], 70, "custom corner height 70%");
    ok([effCustom[@"bottom"] isEqualToString:@"thirds"], "omitted bottom key falls back to orientation default");

    // Other monitor on same setup gets standard landscape default
    NSDictionary *effOther = RZSnappingConfigForDisplay(@"monitor-other", NO, cfgWithDispSnap);
    ok(![effOther[@"isCustom"] boolValue], "other monitor resolves isCustom == NO");
    ok([effOther[@"top"] isEqualToString:@"maximize"], "other monitor gets default maximize");

    // RZZoneForArea with per-display effective config
    NSDictionary *zCustTop = RZZoneForArea(@"top", NO, effCustom, halvesZones, 0.5);
    eqd([zCustTop[@"h"] doubleValue], 0.5, "per-display top snap is top half");
    NSDictionary *zCustTL = RZZoneForArea(@"tl", NO, effCustom, halvesZones, 0.5);
    eqd([zCustTL[@"w"] doubleValue], 0.5, "per-display TL snap is left half width");
    eqd([zCustTL[@"h"] doubleValue], 1.0, "per-display TL snap is full height");

    // Disabled / "none" / "-" actions for corners and edges
    group("disabled / null snap actions");
    ok(RZIsDisabledAction(@"none"), "RZIsDisabledAction recognizes 'none'");
    ok(RZIsDisabledAction(@"-"), "RZIsDisabledAction recognizes '-'");
    ok(RZIsDisabledAction(@"disabled"), "RZIsDisabledAction recognizes 'disabled'");
    ok(RZIsDisabledAction(@"null"), "RZIsDisabledAction recognizes 'null'");
    ok(!RZIsDisabledAction(@"quarters"), "RZIsDisabledAction rejects 'quarters'");
    ok(!RZIsDisabledAction(nil), "RZIsDisabledAction rejects nil");

    NSDictionary *cfgWithDisabled = @{
        @"portraitTL": @"none",
        @"portraitBottom": @"-",
        @"landscapeTR": @"disabled",
        @"landscapeTop": @"none",
        @"displays": @{
            @"disp-nocorners": @{
                @"tl": @"none",
                @"tr": @"-",
                @"bottom": @"none"
            }
        }
    };

    // Portrait tests with disabled corner and edge
    ok(RZZoneForArea(@"tl", YES, cfgWithDisabled, halvesZones, 0.5) == nil, "RZZoneForArea returns nil for disabled portrait TL");
    ok(RZZoneForArea(@"bottom", YES, cfgWithDisabled, halvesZones, 0.5) == nil, "RZZoneForArea returns nil for disabled portrait bottom");
    ok(RZZoneForArea(@"tr", YES, cfgWithDisabled, halvesZones, 0.5) != nil, "enabled portrait TR still returns zone");

    // Landscape tests with disabled corner and top
    ok(RZZoneForArea(@"tr", NO, cfgWithDisabled, halvesZones, 0.5) == nil, "RZZoneForArea returns nil for disabled landscape TR");
    ok(RZZoneForArea(@"top", NO, cfgWithDisabled, halvesZones, 0.5) == nil, "RZZoneForArea returns nil for disabled landscape top");

    // Pointer snapping with disabled zones returns nil
    NSDictionary *snapDisTL = RZSnapZoneForPointer(NSMakePoint(5, 1900), portFrame, portVis, YES, cfgWithDisabled, halvesZones);
    ok(snapDisTL == nil, "RZSnapZoneForPointer returns nil when slamming into disabled TL corner");
    NSDictionary *snapDisBottom = RZSnapZoneForPointer(NSMakePoint(540, 5), portFrame, portVis, YES, cfgWithDisabled, halvesZones);
    ok(snapDisBottom == nil, "RZSnapZoneForPointer returns nil when slamming into disabled bottom edge");

    // Per-display custom config with disabled corners
    NSDictionary *effNoCorners = RZSnappingConfigForDisplay(@"disp-nocorners", NO, cfgWithDisabled);
    ok(RZZoneForArea(@"tl", NO, effNoCorners, halvesZones, 0.5) == nil, "custom display disabled tl returns nil");
    ok(RZZoneForArea(@"tr", NO, effNoCorners, halvesZones, 0.5) == nil, "custom display disabled tr returns nil");
    ok(RZZoneForArea(@"bottom", NO, effNoCorners, halvesZones, 0.5) == nil, "custom display disabled bottom returns nil");
    ok(RZZoneForArea(@"bl", NO, effNoCorners, halvesZones, 0.5) != nil, "custom display unconfigured bl still returns default");

    NSDictionary *snapCustomNoCorners = RZSnapZoneForPointer(NSMakePoint(5, 1280), landFrame, landVis, NO, effNoCorners, halvesZones);
    ok(snapCustomNoCorners == nil, "RZSnapZoneForPointer returns nil on custom display with disabled TL");

    // Serialization & round-trip of displays dictionary in snapping
    NSDictionary *encodedFull = RZConfigDictionary(ps, @"aaa", nil, nil, @"cmd", 0, 8, nil, cfgWithDispSnap);
    ok(encodedFull[@"snapping"][@"displays"] != nil, "displays dictionary encoded in snapping");
    NSDictionary *decodedFull = RZSnappingConfigFromConfig(encodedFull);
    ok(decodedFull[@"displays"][@"monitor-ultrawide"] != nil, "displays dictionary preserved in RZSnappingConfigFromConfig");
    ok([decodedFull[@"displays"][@"monitor-ultrawide"][@"top"] isEqualToString:@"topHalf"], "custom display top action preserved");

    group("zone model");
    NSArray *orig = @[RZZone(0, 0, .5, 1)];
    NSMutableArray *copy = RZCopyZones(orig);
    copy[0][@"x"] = @(0.9);
    eqd([orig[0][@"x"] doubleValue], 0, "copying zones is deep, not shared");
    eqi((NSInteger)RZCopyZones(@[]).count, 0, "copying an empty zone list is fine");

    RZTemplate *a = RZMakeTemplate(@"A", orig);
    RZTemplate *b = RZMakeTemplate(@"A", orig);
    ok(![a.uuid isEqualToString:b.uuid], "each template gets its own uuid");
    eqi((NSInteger)RZPresetTemplates().count, 5, "five presets ship");
}

#pragma mark - Log timestamp

static void test_log_timestamp(void) {
    group("log timestamp");

    // A fixed instant, quantised to the millisecond so a round-trip through the
    // formatter (SSS precision) has nothing to lose.
    NSDate *d1 = [NSDate dateWithTimeIntervalSince1970:1798651323.481];
    NSString *s1 = RZLogTimestamp(d1);

    // Shape: this is what catches a "ZZZZZ" regression, where a zero UTC offset
    // collapses to "Z" and the stamp stops being a constant width on a UTC runner.
    eqi((NSInteger)s1.length, 29, "timestamp is always 29 characters");
    ok(s1.length == 29 && [s1 characterAtIndex:4]  == '-', "dash after year");
    ok(s1.length == 29 && [s1 characterAtIndex:7]  == '-', "dash after month");
    ok(s1.length == 29 && [s1 characterAtIndex:10] == 'T', "T separates date and time");
    ok(s1.length == 29 && [s1 characterAtIndex:13] == ':', "colon after hour");
    ok(s1.length == 29 && [s1 characterAtIndex:16] == ':', "colon after minute");
    ok(s1.length == 29 && [s1 characterAtIndex:19] == '.', "dot before milliseconds");
    unichar sign = s1.length == 29 ? [s1 characterAtIndex:23] : 0;
    ok(sign == '+' || sign == '-', "offset sign at index 23, never a bare Z");
    ok(s1.length == 29 && [s1 characterAtIndex:26] == ':', "colon inside the offset");

    // Round-trip: parse the stamp back with an independently built formatter using
    // the same pattern, and confirm it names the same instant to the millisecond.
    // This is what proves the value is correct rather than merely well-shaped, on
    // any machine's timezone (including a UTC CI runner).
    NSDateFormatter *parser = [NSDateFormatter new];
    parser.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    parser.calendar = [NSCalendar calendarWithIdentifier:NSCalendarIdentifierGregorian];
    parser.timeZone = NSTimeZone.localTimeZone;
    parser.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss.SSSxxx";
    NSDate *roundTripped = [parser dateFromString:s1];
    ok(roundTripped != nil, "the stamp round-trips through its own format");
    ok(fabs(roundTripped.timeIntervalSince1970 - d1.timeIntervalSince1970) < 1e-3,
       "round-tripped instant matches the input to the millisecond");

    // A day apart must differ in the date portion -- the whole point of this change.
    NSDate *d2 = [d1 dateByAddingTimeInterval:86400];
    NSString *date1 = [s1 substringToIndex:10];
    NSString *date2 = [RZLogTimestamp(d2) substringToIndex:10];
    ok(![date1 isEqualToString:date2], "a day apart produces a different date prefix");

    // Determinism: the cached formatter must not be mutable state that drifts
    // between calls.
    eqs(RZLogTimestamp(d1), s1, "formatting the same instant twice is identical");
}

#pragma mark - Accessibility Zoom

static void test_zoom_map(void) {
    group("zoom map");
    NSRect d = NSMakeRect(0, 0, 3024, 1964); // CG coordinates, top-left origin

    // Off, or nonsense: the glass point passes through untouched.
    NSPoint g = NSMakePoint(100, 200);
    NSPoint r = RZZoomMapPoint(g, d, NSMakePoint(1512, 982), 1.0);
    eqd(r.x, 100, "factor 1 is identity (x)");
    eqd(r.y, 200, "factor 1 is identity (y)");
    r = RZZoomMapPoint(g, d, NSMakePoint(1512, 982), 0);
    eqd(r.x, 100, "factor 0 is identity");
    r = RZZoomMapPoint(g, NSZeroRect, NSMakePoint(1512, 982), 2);
    eqd(r.y, 200, "empty display is identity");

    // Zoomed 2x around the display centre: the glass corners see the quarter points.
    NSPoint c = NSMakePoint(1512, 982);
    r = RZZoomMapPoint(NSMakePoint(0, 0), d, c, 2);
    eqd(r.x, 756, "top-left of the glass shows x = 1/4");
    eqd(r.y, 491, "top-left of the glass shows y = 1/4");
    r = RZZoomMapPoint(NSMakePoint(3024, 1964), d, c, 2);
    eqd(r.x, 2268, "bottom-right of the glass shows x = 3/4");
    eqd(r.y, 1473, "bottom-right of the glass shows y = 3/4");
    r = RZZoomMapPoint(c, d, c, 2);
    eqd(r.x, 1512, "glass centre shows the zoom centre (x)");
    eqd(r.y, 982, "glass centre shows the zoom centre (y)");

    // Measured on a 3024x1964 display: with the pointer at the top edge the window
    // server reports the centre 1964/(2*2.88) = 341 px below the top. The rounded
    // centre overshoots the edge by a fraction of a pixel; the clamp absorbs it.
    r = RZZoomMapPoint(NSMakePoint(1512, 0), d, NSMakePoint(1512, 340), 2.88);
    eqd(r.y, 0, "top edge of the glass is the top edge of the screen");
    eqd(r.x, 1512, "x is untouched by a y clamp");
    r = RZZoomMapPoint(NSMakePoint(3024, 1104), d, NSMakePoint(2280, 1104), 2.032);
    eqd(r.x, 3024, "right edge of the glass is the right edge of the screen");

    // A display that is not at the CG origin maps within its own frame.
    NSRect d2 = NSMakeRect(3024, 0, 1920, 1080);
    r = RZZoomMapPoint(NSMakePoint(3024, 0), d2, NSMakePoint(3984, 540), 2);
    eqd(r.x, 3504, "second display: its own centre is the fixed point (x)");
    eqd(r.y, 270, "second display: its own centre is the fixed point (y)");
}

static void test_unsnap_restore(void) {
    group("unsnap placement");

    CGSize sz = CGSizeMake(1200, 880);

    // Grabbed in the exact center (ratio 0.5): cursor stays centered on restored bar
    CGRect f = RZUnsnapRestoredFrame(sz, CGPointMake(1152, 110), 0.5, 15, 30);
    eqd(f.origin.x, 552, "center grab places left at cursor - w/2");
    eqd(f.origin.y, 95, "y keeps grab offset below cursor");
    eqd(f.size.width, 1200, "width matches restored size");
    eqd(f.size.height, 880, "height matches restored size");

    // Grabbed 75% to the right on a maximized window -> stays at 75% (900px in), not crammed to 32px corner
    f = RZUnsnapRestoredFrame(sz, CGPointMake(1700, 110), 0.75, 15, 30);
    eqd(f.origin.x, 800, "75% grab keeps cursor at 75% across restored width");

    // Left-half snapped window pulled far right (cursor=1250): follows cursor instead of snapping back to 0
    f = RZUnsnapRestoredFrame(sz, CGPointMake(1250, 110), 0.5, 15, 30);
    eqd(f.origin.x, 650, "narrow snapped window pulled right follows cursor");

    // Extreme edge grabs stay safely inside [margin, w - margin]
    f = RZUnsnapRestoredFrame(sz, CGPointMake(1000, 110), 0.0, 15, 30);
    eqd(f.origin.x, 976, "left-edge grab clamped inside 24px margin");
    f = RZUnsnapRestoredFrame(sz, CGPointMake(1000, 110), 1.0, 15, 30);
    eqd(f.origin.x, -176, "right-edge grab clamped inside 24px margin");

    // Menu bar clamp on Y
    f = RZUnsnapRestoredFrame(sz, CGPointMake(500, 20), 0.5, 15, 30);
    eqd(f.origin.y, 30, "top edge clamped to menu bar minTopY");
}

static void test_custom_rects_and_edge_points(void) {
    group("custom rects & edge points");

    NSRect landFrame = NSMakeRect(0, 0, 2560, 1440);
    NSRect landVis = NSMakeRect(0, 0, 2560, 1415);

    // 1. Arbitrary custom rects per hotspot (edges & corners)
    NSMutableDictionary *rawSnap = [@{
        @"landscapeLeft": @"custom",
        @"landscapeTL": @"custom",
        @"landscapeCustomRects": @{
            @"left": @{@"x": @0.0, @"y": @0.1, @"w": @0.4, @"h": @0.8},
            @"tl":   @{@"x": @0.1, @"y": @0.1, @"w": @0.3, @"h": @0.3}
        },
        @"displays": @{
            @"disp-1": @{
                @"right": @"custom",
                @"customRects": @{
                    @"right": @{@"x": @0.65, @"y": @0.0, @"w": @0.35, @"h": @1.0}
                }
            }
        }
    } mutableCopy];

    NSDictionary *encoded = RZConfigDictionary(RZPresetTemplates(), @"aaa", nil, nil, @"cmd", 0, 8, nil, rawSnap);
    NSMutableDictionary *decoded = RZSnappingConfigFromConfig(encoded);
    NSDictionary *effDef = RZSnappingConfigForDisplay(nil, NO, decoded);
    NSDictionary *zLeft = RZZoneForArea(@"left", NO, effDef, nil, 0.5);
    eqd([zLeft[@"x"] doubleValue], 0.0, "custom left rect x");
    eqd([zLeft[@"y"] doubleValue], 0.1, "custom left rect y");
    eqd([zLeft[@"w"] doubleValue], 0.4, "custom left rect w");
    eqd([zLeft[@"h"] doubleValue], 0.8, "custom left rect h");

    NSDictionary *zTL = RZZoneForArea(@"tl", NO, effDef, nil, 0.5);
    eqd([zTL[@"x"] doubleValue], 0.1, "custom tl floating box x");
    eqd([zTL[@"w"] doubleValue], 0.3, "custom tl floating box w");

    // Per-display override inherits default custom left AND applies custom right
    NSDictionary *effD1 = RZSnappingConfigForDisplay(@"disp-1", NO, decoded);
    NSDictionary *d1Right = RZZoneForArea(@"right", NO, effD1, nil, 0.5);
    eqd([d1Right[@"x"] doubleValue], 0.65, "per-display custom right x");
    eqd([d1Right[@"w"] doubleValue], 0.35, "per-display custom right w");

    // 2. Custom edge snap points (customize 1/3 & 2/3 bottom bands, plus left edge points)
    NSMutableArray *pts = RZDefaultThirdsEdgePointsForEdge(@"bottom");
    eqi((NSInteger)pts.count, 5, "default thirds seeds 5 editable bottom points");
    // Disable leftTwoThirds (band 2) and resize centerThird (band 3) to custom rect
    pts[1][@"action"] = @"none";
    pts[2][@"action"] = @"custom";
    pts[2][@"rect"] = RZZone(0.25, 0.0, 0.50, 1.0);
    // Also add 2 points on left edge: top half -> TL quarter, bottom half -> custom
    [pts addObject:[@{@"id": @"l-top", @"edge": @"left", @"start": @0.0, @"end": @0.5,
                      @"action": @"tlQuarter", @"rect": RZZone(0, 0, 0.5, 0.5)} mutableCopy]];
    [pts addObject:[@{@"id": @"l-bot", @"edge": @"left", @"start": @0.5, @"end": @1.0,
                      @"action": @"custom", @"rect": RZZone(0, 0.4, 0.6, 0.6)} mutableCopy]];

    NSMutableDictionary *epSnap = [@{
        @"landscapeEdgePoints": pts,
        @"displays": @{
            @"disp-clear": @{
                @"bottom": @"bottomHalf",
                @"edgePoints": @[]
            }
        }
    } mutableCopy];
    NSDictionary *epDecoded = RZSnappingConfigFromConfig(@{@"snapping": epSnap});
    NSDictionary *effEP = RZSnappingConfigForDisplay(nil, NO, epDecoded);

    // Pointer at x=30% along bottom (inside disabled 20%-40% band) -> nil!
    NSDictionary *hitDis = RZSnapZoneForPointer(NSMakePoint(0.30 * 2560, 5), landFrame, landVis, NO, effEP, nil);
    ok(hitDis == nil, "disabled custom bottom edge point returns nil");

    // Pointer at x=50% along bottom -> custom 25%..75% center box!
    NSDictionary *hitCtr = RZSnapZoneForPointer(NSMakePoint(0.50 * 2560, 5), landFrame, landVis, NO, effEP, nil);
    ok(hitCtr != nil, "active custom bottom edge point hits");
    eqd([hitCtr[@"zone"][@"x"] doubleValue], 0.25, "custom bottom band x=0.25");
    eqd([hitCtr[@"zone"][@"w"] doubleValue], 0.50, "custom bottom band w=0.50");

    // Pointer on left edge at top 25% (AppKit y=1100 on 1415 vis -> top-down ry ~ 0.22)
    NSDictionary *hitLTop = RZSnapZoneForPointer(NSMakePoint(5, 1100), landFrame, landVis, NO, effEP, nil);
    ok(hitLTop != nil && [hitLTop[@"kind"] isEqualToString:@"ep:l-top"], "left upper edge hits l-top");
    eqd([hitLTop[@"zone"][@"h"] doubleValue], 0.5, "l-top height is 0.5");

    // Display with explicit empty edgePoints overrides orientation default and uses bottomHalf
    NSDictionary *effClear = RZSnappingConfigForDisplay(@"disp-clear", NO, epDecoded);
    NSDictionary *hitClear = RZSnapZoneForPointer(NSMakePoint(0.50 * 2560, 5), landFrame, landVis, NO, effClear, nil);
    ok(hitClear != nil, "display with cleared edgePoints falls back to bottomHalf");
    eqd([hitClear[@"zone"][@"h"] doubleValue], 0.5, "cleared edgePoints bottomHalf height is 0.5");

    // Effective edge bars helper returns 5 synthetic bars on default landscape bottom
    NSDictionary *defEff = RZSnappingConfigForDisplay(nil, NO, nil);
    NSArray *defBotBars = RZEffectiveEdgeBarsForEdge(@"bottom", NO, defEff, nil);
    eqi((NSInteger)defBotBars.count, 5, "default landscape bottom yields 5 visual/editable bars");
    ok([defBotBars[1][@"synthetic"] boolValue], "synthetic flag set for uncustomized thirds");
    eqd([defBotBars[1][@"start"] doubleValue], 0.20, "second thirds bar starts at 0.20");
    eqd([defBotBars[1][@"end"] doubleValue], 0.40, "second thirds bar ends at 0.40");

    NSArray *defLeftBars = RZEffectiveEdgeBarsForEdge(@"left", NO, defEff, nil);
    eqi((NSInteger)defLeftBars.count, 1, "default left edge yields 1 full-span bar");
    eqd([defLeftBars[0][@"start"] doubleValue], 0.0, "single left bar starts at 0.0");
    eqd([defLeftBars[0][@"end"] doubleValue], 1.0, "single left bar ends at 1.0");
}

static void test_cloud_setups(void) {
    group("cloud setup serialization");

    eqs(RZSetupSanitizedFilename(@"  /Work: Desk.. "), @"Work- Desk..", "sanitizes path separators cleanly");
    eqs(RZSetupSanitizedFilename(@"..hidden"), @"hidden", "strips leading dots");
    eqs(RZSetupSanitizedFilename(@"   "), @"Untitled Setup", "blank name defaults cleanly");

    NSArray<RZTemplate *> *ps = RZPresetTemplates();
    NSMutableDictionary *snap = [RZDefaultSnappingConfig() mutableCopy];
    snap[@"landscapeEdgePoints"] = RZDefaultThirdsEdgePointsForEdge(@"bottom");
    NSDictionary *base = RZConfigDictionary(ps, ps[0].uuid, nil, @{@"disp1": ps[1].uuid},
                                            @"cmd", 0, 8, @{@"maximize": @{@"key": @36, @"mods": @1}}, snap);
    NSDate *dt = [NSDate dateWithTimeIntervalSince1970:1700000000];
    NSDictionary *setup = RZSetupDictionary(base, @"Studio Desk", @"MacBook Pro", 2, dt);

    NSData *json = [NSJSONSerialization dataWithJSONObject:setup options:0 error:nil];
    ok(json != nil, "setup serializes cleanly to JSON");
    NSDictionary *parsed = [NSJSONSerialization JSONObjectWithData:json options:0 error:nil];
    NSDictionary *meta = RZSetupMetadataFromConfig(parsed);
    eqs(meta[@"name"], @"Studio Desk", "metadata name round-trips");
    eqs(meta[@"device"], @"MacBook Pro", "metadata device round-trips");
    eqi([meta[@"screens"] integerValue], 2, "metadata screen count round-trips");
    eqi([meta[@"templatesCount"] integerValue], 5, "template count parsed");

    NSDictionary *decodedSnap = RZSnappingConfigFromConfig(parsed);
    eqi((NSInteger)[decodedSnap[@"landscapeEdgePoints"] count], 5, "edgePoints survive setup export/import");
    eqs(decodedSnap[@"previewStyle"], @"translucent", "default preview style is translucent");
    eqs(decodedSnap[@"previewColor"], @"accent", "default preview color is accent");
    NSDictionary *corruptMeta = RZSetupMetadataFromConfig(@{@"meta": @"bad"});
    eqs(corruptMeta[@"name"], @"Setup", "corrupt metadata recovers cleanly");

    group("snap preview preferences");
    eqs(RZSanitizePreviewStyle(@"outline"), @"outline", "accepts outline preview style");
    eqs(RZSanitizePreviewStyle(@"SUBTLE"), @"subtle", "normalizes preview style case");
    eqs(RZSanitizePreviewStyle(@"bogus"), @"translucent", "rejects unknown preview style");
    eqs(RZSanitizePreviewColor(@"#0a84ff"), @"#0A84FF", "normalizes hex color");
    eqs(RZSanitizePreviewColor(@"#123"), @"accent", "rejects short hex");
    eqs(RZSanitizePreviewColor(@"#ZZZZZZ"), @"accent", "rejects non-hex digits");
    NSDictionary *customPrevCfg = RZSnappingConfigFromConfig(@{
        @"snapping": @{@"previewStyle": @"outline", @"previewColor": @"#ff5500"}
    });
    eqs(customPrevCfg[@"previewStyle"], @"outline", "round-trips previewStyle");
    eqs(customPrevCfg[@"previewColor"], @"#FF5500", "round-trips previewColor");
}

static void test_constrained_alignment(void) {
    group("constrained window alignment");

    CGRect container = CGRectMake(0, 30, 2304, 1266);

    // 1. Unconstrained window stays at exact target frame
    CGRect maxTarget = container;
    CGRect exact = RZAlignedRectForConstrainedSize(maxTarget, CGSizeMake(2304, 1266), container);
    eqd(exact.origin.x, 0, "unconstrained maximize x=0");
    eqd(exact.origin.y, 30, "unconstrained maximize y=30");

    // 2. System Settings (width clamped to 723, height fills) maximized centers horizontally
    CGRect sysSettingsMax = RZAlignedRectForConstrainedSize(maxTarget, CGSizeMake(723, 1266), container);
    eqd(sysSettingsMax.origin.x, 791, "constrained maximize centers horizontally");
    eqd(sysSettingsMax.origin.y, 30, "constrained maximize keeps y=30 when height matches");
    eqd(sysSettingsMax.size.width, 723, "constrained maximize preserves actual width");

    // 3. Fixed-size window (760x540) maximized centers in both axes
    CGRect fixedMax = RZAlignedRectForConstrainedSize(maxTarget, CGSizeMake(760, 540), container);
    eqd(fixedMax.origin.x, 772, "fixed-size maximize centers x");
    eqd(fixedMax.origin.y, 393, "fixed-size maximize centers y");

    // 4. Right half with narrower fixed-width hugs right edge instead of leaving gap
    CGRect rightHalf = CGRectMake(1152, 30, 1152, 1266);
    CGRect rightNarrow = RZAlignedRectForConstrainedSize(rightHalf, CGSizeMake(723, 1266), container);
    eqd(rightNarrow.origin.x, 2304 - 723, "right half aligns constrained width to right edge");
    eqd(rightNarrow.origin.y, 30, "right half keeps y=30");

    // 5. Left half hugs left edge and centers vertically if height is smaller
    CGRect leftHalf = CGRectMake(0, 30, 1152, 1266);
    CGRect leftFixed = RZAlignedRectForConstrainedSize(leftHalf, CGSizeMake(600, 500), container);
    eqd(leftFixed.origin.x, 0, "left half hugs left edge");
    eqd(leftFixed.origin.y, 30 + (1266 - 500) / 2.0, "left half centers fixed height");

    // 6. Top half centers horizontally and hugs top edge
    CGRect topHalf = CGRectMake(0, 30, 2304, 633);
    CGRect topFixed = RZAlignedRectForConstrainedSize(topHalf, CGSizeMake(760, 400), container);
    eqd(topFixed.origin.x, 772, "top half centers constrained width");
    eqd(topFixed.origin.y, 30, "top half hugs top edge");

    // 7. Bottom-right corner with window taller/wider than target hugs bottom-right and stays inside screen
    CGRect brQuarter = CGRectMake(1152, 663, 1152, 633);
    CGRect brMinSize = RZAlignedRectForConstrainedSize(brQuarter, CGSizeMake(760, 700), container);
    eqd(brMinSize.origin.x, 2304 - 760, "bottom-right hugs right edge");
    eqd(brMinSize.origin.y, 1296 - 700, "bottom-right tall min-height shifts up to stay inside container");

    // 8. Center third and almost maximize center constrained windows
    CGRect centerThird = CGRectMake(768, 30, 768, 1266);
    CGRect ctrAligned = RZAlignedRectForConstrainedSize(centerThird, CGSizeMake(723, 1266), container);
    eqd(ctrAligned.origin.x, 791, "center third centers narrower window");

    CGRect paddedContainer = CGRectMake(8, 38, 2288, 1250);
    CGRect paddedLeftHalf = CGRectMake(8, 38, 1136, 1250);
    CGRect padLeft = RZAlignedRectForConstrainedSize(paddedLeftHalf, CGSizeMake(723, 1250), paddedContainer);
    eqd(padLeft.origin.x, 8, "padded left half keeps left gap");
}

#pragma mark -

static void test_display_orientation_override(void) {
    NSDictionary *cfg = @{
        @"displayOrientations": @{
            @"disp-1": @"portrait",
            @"disp-2": @"landscape",
            @"disp-bad": @"invalid"
        }
    };
    ok(!RZEffectiveIsPortraitForDisplay(@"disp-auto", NO, cfg), "auto falls back to detected NO");
    ok(RZEffectiveIsPortraitForDisplay(@"disp-auto", YES, cfg), "auto falls back to detected YES");
    ok(RZEffectiveIsPortraitForDisplay(@"disp-1", NO, cfg), "portrait override wins over detected NO");
    ok(!RZEffectiveIsPortraitForDisplay(@"disp-2", YES, cfg), "landscape override wins over detected YES");
    ok(!RZEffectiveIsPortraitForDisplay(@"disp-bad", NO, cfg), "invalid override falls back to detected");

    NSDictionary *norm = RZSnappingConfigFromConfig(@{@"snapping": cfg});
    NSDictionary *normOrient = norm[@"displayOrientations"];
    ok(normOrient.count == 2, "normalization keeps valid displayOrientations and drops invalid");
    ok([normOrient[@"disp-1"] isEqualToString:@"portrait"], "disp-1 preserved");
    ok([normOrient[@"disp-2"] isEqualToString:@"landscape"], "disp-2 preserved");
}

int main(void) {
    @autoreleasepool {
        test_zone_rects();
        test_zone_hit();
        test_screen_hit();
        test_coordinates();
        test_config();
        test_log_timestamp();
        test_zoom_map();
        test_unsnap_restore();
        test_custom_rects_and_edge_points();
        test_cloud_setups();
        test_constrained_alignment();
        test_display_orientation_override();

        printf("\n%d checks, %d failed\n", gChecks, gFails);
        if (gFails) { printf("FAILED\n"); return 1; }
        printf("PASSED\n");
        return 0;
    }
}
