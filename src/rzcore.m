// See rzcore.h for what may and may not live in this file.

#import "rzcore.h"

#pragma mark - Model

NSMutableDictionary *RZZone(double x, double y, double w, double h) {
    return [@{@"x": @(x), @"y": @(y), @"w": @(w), @"h": @(h)} mutableCopy];
}

@implementation RZTemplate
@end

NSMutableArray<NSMutableDictionary *> *RZCopyZones(NSArray *zones) {
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:zones.count];
    for (NSDictionary *z in zones) [out addObject:[z mutableCopy]];
    return out;
}

RZTemplate *RZMakeTemplate(NSString *name, NSArray *zones) {
    RZTemplate *t = [RZTemplate new];
    t.uuid = [[NSUUID UUID] UUIDString];
    t.name = name;
    t.zones = RZCopyZones(zones);
    return t;
}

NSArray<RZTemplate *> *RZPresetTemplates(void) {
    double u = 1.0 / 3.0;
    return @[
        RZMakeTemplate(@"Halves", @[RZZone(0, 0, .5, 1), RZZone(.5, 0, .5, 1)]),
        RZMakeTemplate(@"Three Columns", @[RZZone(0, 0, u, 1), RZZone(u, 0, u, 1), RZZone(2 * u, 0, u, 1)]),
        RZMakeTemplate(@"2×2", @[RZZone(0, 0, .5, .5), RZZone(.5, 0, .5, .5),
                                 RZZone(0, .5, .5, .5), RZZone(.5, .5, .5, .5)]),
        RZMakeTemplate(@"Left Wide", @[RZZone(0, 0, .62, 1), RZZone(.62, 0, .38, .5), RZZone(.62, .5, .38, .5)]),
        RZMakeTemplate(@"Sixths (3×2)", @[RZZone(0, 0, u, .5), RZZone(u, 0, u, .5), RZZone(2 * u, 0, u, .5),
                                          RZZone(0, .5, u, .5), RZZone(u, .5, u, .5), RZZone(2 * u, .5, u, .5)]),
    ];
}

double RZSnap(double v) { return round(v * 100) / 100; }

#pragma mark - Coordinates

NSPoint RZNSPointFromCG(CGPoint p, CGFloat primaryHeight) {
    return NSMakePoint(p.x, primaryHeight - p.y);
}

CGRect RZCGRectFromNS(NSRect r, CGFloat primaryHeight) {
    return CGRectMake(NSMinX(r), primaryHeight - NSMaxY(r), NSWidth(r), NSHeight(r));
}

#pragma mark - Placement

NSRect RZPadRect(NSRect r, CGFloat gap) {
    if (gap > 0 && r.size.width > 3 * gap && r.size.height > 3 * gap) {
        return NSInsetRect(r, gap, gap);
    }
    return r;
}

NSRect RZZoneRectInFrame(NSDictionary *zone, NSRect vf) {
    double zx = [zone[@"x"] doubleValue], zy = [zone[@"y"] doubleValue];
    double zw = [zone[@"w"] doubleValue], zh = [zone[@"h"] doubleValue];
    return NSMakeRect(NSMinX(vf) + zx * NSWidth(vf),
                      NSMinY(vf) + (1 - zy - zh) * NSHeight(vf),
                      zw * NSWidth(vf), zh * NSHeight(vf));
}

NSInteger RZZoneIndexAtPoint(NSPoint p, NSRect vf, NSArray *zones) {
    if (NSWidth(vf) <= 0 || NSHeight(vf) <= 0) return -1;
    double rx = (p.x - NSMinX(vf)) / NSWidth(vf);
    double ry = (NSMaxY(vf) - p.y) / NSHeight(vf); // ratio from top
    rx = fmin(fmax(rx, 0.0), 1.0);
    ry = fmin(fmax(ry, 0.0), 1.0);
    for (NSUInteger i = 0; i < zones.count; i++) {
        NSDictionary *z = zones[i];
        double zx = [z[@"x"] doubleValue], zy = [z[@"y"] doubleValue];
        double zw = [z[@"w"] doubleValue], zh = [z[@"h"] doubleValue];
        if (rx >= zx && rx <= zx + zw && ry >= zy && ry <= zy + zh) return (NSInteger)i;
    }
    return -1;
}

NSInteger RZScreenIndexAtPoint(NSPoint p, NSArray<NSValue *> *frames) {
    for (NSUInteger i = 0; i < frames.count; i++) {
        if (NSPointInRect(p, frames[i].rectValue)) return (NSInteger)i;
    }
    // Strict containment already had its pass, so no screen that owns the point
    // loses it by retrying with the max edges included.
    for (NSUInteger i = 0; i < frames.count; i++) {
        NSRect f = frames[i].rectValue;
        if (p.x >= NSMinX(f) && p.x <= NSMaxX(f) &&
            p.y >= NSMinY(f) && p.y <= NSMaxY(f)) return (NSInteger)i;
    }
    return -1;
}

#pragma mark - Config

NSDictionary *RZDefaultShortcuts(void) {
    NSUInteger co = RZModControl | RZModOption;
    return @{@"maximize": @{@"key": @36,  @"mods": @(co)},
             @"grid32":   @{@"key": @124, @"mods": @(co)}};
}

// A config value is only usable if it is present AND the type we expect. An
// NSNull or a nested object reaching -integerValue is an unrecognised selector,
// i.e. a launch crash driven by the contents of a file the user can edit.
static id RZConfigValue(NSDictionary *cfg, NSString *key, Class expected) {
    if (![cfg isKindOfClass:NSDictionary.class]) return nil;
    id v = cfg[key];
    return [v isKindOfClass:expected] ? v : nil;
}

NSMutableArray<RZTemplate *> *RZTemplatesFromConfig(NSDictionary *cfg) {
    NSMutableArray<RZTemplate *> *out = [NSMutableArray array];
    NSArray *raw = RZConfigValue(cfg, @"templates", NSArray.class);
    for (id entry in raw) {
        if (![entry isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *td = entry;
        RZTemplate *t = [RZTemplate new];
        NSString *uuid = [td[@"uuid"] isKindOfClass:NSString.class] ? td[@"uuid"] : nil;
        NSString *name = [td[@"name"] isKindOfClass:NSString.class] ? td[@"name"] : nil;
        t.uuid = uuid ?: [[NSUUID UUID] UUIDString];
        t.name = name ?: @"Untitled";
        t.zones = [NSMutableArray array];
        if ([td[@"zones"] isKindOfClass:NSArray.class]) {
            for (id z in td[@"zones"]) {
                if ([z isKindOfClass:NSDictionary.class]) [t.zones addObject:[z mutableCopy]];
            }
        }
        // A template with no zones is unusable and would strand the user on an
        // empty overlay, so it is dropped rather than repaired.
        if (t.zones.count) [out addObject:t];
    }
    if (!out.count) [out addObjectsFromArray:RZPresetTemplates()];
    return out;
}

NSString *RZTriggerFromConfig(NSDictionary *cfg) {
    return RZConfigValue(cfg, @"trigger", NSString.class) ?: @"cmd";
}

NSInteger RZCustomKeyFromConfig(NSDictionary *cfg) {
    return [(NSNumber *)RZConfigValue(cfg, @"customKey", NSNumber.class) integerValue];
}

NSInteger RZGapFromConfig(NSDictionary *cfg) {
    NSNumber *g = RZConfigValue(cfg, @"gap", NSNumber.class);
    return g ? g.integerValue : 8;
}

NSMutableDictionary *RZShortcutsFromConfig(NSDictionary *cfg) {
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    NSDictionary *sc = RZConfigValue(cfg, @"shortcuts", NSDictionary.class);
    if (sc) {
        [out addEntriesFromDictionary:sc];
    } else {
        [out addEntriesFromDictionary:RZDefaultShortcuts()];
    }
    return out;
}

NSString *RZResolveActiveUUID(NSString *wanted, NSArray<RZTemplate *> *templates) {
    if (!templates.count) return nil;
    for (RZTemplate *t in templates) {
        if (wanted && [t.uuid isEqualToString:wanted]) return wanted;
    }
    return templates[0].uuid;
}

BOOL RZFrameIsPortrait(NSRect frame) {
    return NSHeight(frame) > NSWidth(frame);
}

NSString *RZActiveUUIDFromConfig(NSDictionary *cfg, BOOL portrait) {
    NSString *landscape = RZConfigValue(cfg, @"active", NSString.class);
    if (!portrait) return landscape;
    return RZConfigValue(cfg, @"activePortrait", NSString.class) ?: landscape;
}

#pragma mark - Displays

NSMutableDictionary<NSString *, NSString *> *RZDisplaysFromConfig(NSDictionary *cfg) {
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    NSDictionary *raw = RZConfigValue(cfg, @"displays", NSDictionary.class);
    if (raw) {
        for (id k in raw) {
            id v = raw[k];
            if ([k isKindOfClass:NSString.class] && [v isKindOfClass:NSString.class] &&
                [(NSString *)k length] > 0 && [(NSString *)v length] > 0) {
                out[k] = v;
            }
        }
    }
    return out;
}

NSString *RZTemplateUUIDForDisplay(NSString *displayID,
                                   BOOL isPortrait,
                                   NSDictionary<NSString *, NSString *> *displayTemplates,
                                   NSString *activeUUID,
                                   NSString *activePortraitUUID) {
    if (displayID.length && displayTemplates) {
        NSString *custom = displayTemplates[displayID];
        if ([custom isKindOfClass:NSString.class] && custom.length) return custom;
    }
    if (isPortrait && activePortraitUUID.length) return activePortraitUUID;
    return activeUUID;
}

NSDictionary *RZConfigDictionary(NSArray<RZTemplate *> *templates,
                                 NSString *activeUUID,
                                 NSString *activePortraitUUID,
                                 NSDictionary<NSString *, NSString *> *displayTemplates,
                                 NSString *trigger,
                                 NSInteger customKey,
                                 NSInteger gap,
                                 NSDictionary *shortcuts,
                                 NSDictionary *snapping) {
    NSMutableArray *ts = [NSMutableArray array];
    for (RZTemplate *t in templates) {
        if (!t.uuid || !t.name || !t.zones) continue;
        [ts addObject:@{@"uuid": t.uuid, @"name": t.name, @"zones": t.zones}];
    }
    NSMutableDictionary *out = [NSMutableDictionary dictionaryWithDictionary:@{
             @"templates": ts,
             @"active": activeUUID ?: @"",
             @"trigger": trigger ?: @"cmd",
             @"customKey": @(customKey),
             @"gap": @(gap),
             @"shortcuts": shortcuts ?: @{}}];
    // Absent rather than mirrored: "no portrait template" is a real state, and an
    // older build reading this file must not see a key it will not understand.
    if (activePortraitUUID.length) out[@"activePortrait"] = activePortraitUUID;
    if (displayTemplates.count) out[@"displays"] = displayTemplates;
    if (snapping.count) out[@"snapping"] = snapping;
    return out;
}

#pragma mark - Snapping

NSDictionary *RZDefaultSnappingConfig(void) {
    return @{
        @"portraitTop": @"topHalf",
        @"portraitBottom": @"bottomHalf",
        @"portraitCorners": @"quarters",
        @"landscapeTop": @"maximize",
        @"landscapeBottom": @"thirds",
        @"landscapeCorners": @"quarters",
        @"cornerCustomWidth": @50,
        @"cornerCustomHeight": @50
    };
}

NSMutableDictionary *RZSnappingConfigFromConfig(NSDictionary *cfg) {
    NSMutableDictionary *out = [RZDefaultSnappingConfig() mutableCopy];
    NSDictionary *raw = RZConfigValue(cfg, @"snapping", NSDictionary.class);
    if (raw) {
        for (NSString *key in @[@"portraitTop", @"portraitBottom", @"portraitCorners",
                                @"landscapeTop", @"landscapeBottom", @"landscapeCorners"]) {
            id v = raw[key];
            if ([v isKindOfClass:NSString.class] && [(NSString *)v length] > 0) {
                out[key] = v;
            }
        }
        for (NSString *key in @[@"cornerCustomWidth", @"cornerCustomHeight"]) {
            id v = raw[key];
            if ([v isKindOfClass:NSNumber.class]) {
                NSInteger val = [(NSNumber *)v integerValue];
                if (val >= 10 && val <= 90) out[key] = @(val);
            }
        }
    }
    return out;
}

NSMutableDictionary *RZTemplateZoneAtRatio(NSArray *zones, double rx, double ry) {
    if (!zones.count) return nil;
    for (id item in zones) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *z = item;
        double x = [z[@"x"] doubleValue], y = [z[@"y"] doubleValue];
        double w = [z[@"w"] doubleValue], h = [z[@"h"] doubleValue];
        if (rx >= x && rx <= x + w && ry >= y && ry <= y + h) {
            return [z mutableCopy];
        }
    }
    NSDictionary *best = nil;
    double bestDist = 1e9;
    for (id item in zones) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *z = item;
        double cx = [z[@"x"] doubleValue] + [z[@"w"] doubleValue] / 2.0;
        double cy = [z[@"y"] doubleValue] + [z[@"h"] doubleValue] / 2.0;
        double dist = hypot(rx - cx, ry - cy);
        if (dist < bestDist) {
            bestDist = dist;
            best = z;
        }
    }
    return best ? [best mutableCopy] : nil;
}

NSDictionary *RZSnapZoneForPointer(NSPoint ns,
                                   NSRect frame,
                                   NSRect visibleFrame,
                                   BOOL isPortrait,
                                   NSDictionary *snapConfig,
                                   NSArray *templateZones) {
    CGFloat m = 16.0;
    CGFloat menuH = NSMaxY(frame) - NSMaxY(visibleFrame);
    CGFloat topM = menuH + m;
    CGFloat topCornerM = menuH + 34.0; // title-strip depth

    BOOL left = (ns.x - NSMinX(frame)) <= m;
    BOOL right = (NSMaxX(frame) - ns.x) <= m;
    BOOL top = (NSMaxY(frame) - ns.y) <= topM;
    BOOL topCorner = (NSMaxY(frame) - ns.y) <= topCornerM;
    BOOL bottom = (ns.y - NSMinY(frame)) <= m;

    NSString *area = nil;
    if (topCorner && left)         area = @"tl";
    else if (topCorner && right)   area = @"tr";
    else if (bottom && left)       area = @"bl";
    else if (bottom && right)      area = @"br";
    else if (top)                  area = @"top";
    else if (bottom)               area = @"bottom";
    else if (left)                 area = @"left";
    else if (right)                area = @"right";

    if (!area) return nil;

    NSDictionary *sc = snapConfig ?: RZDefaultSnappingConfig();
    NSString *pTop = sc[@"portraitTop"] ?: @"topHalf";
    NSString *pBottom = sc[@"portraitBottom"] ?: @"bottomHalf";
    NSString *pCorners = sc[@"portraitCorners"] ?: @"quarters";
    NSString *lTop = sc[@"landscapeTop"] ?: @"maximize";
    NSString *lBottom = sc[@"landscapeBottom"] ?: @"thirds";
    NSString *lCorners = sc[@"landscapeCorners"] ?: @"quarters";

    double customW = [(NSNumber *)(sc[@"cornerCustomWidth"] ?: @50) doubleValue] / 100.0;
    double customH = [(NSNumber *)(sc[@"cornerCustomHeight"] ?: @50) doubleValue] / 100.0;
    if (customW < 0.10 || customW > 0.90) customW = 0.5;
    if (customH < 0.10 || customH > 0.90) customH = 0.5;

    NSDictionary *zone = nil;
    NSString *kind = area;

    if ([area isEqualToString:@"top"]) {
        NSString *action = isPortrait ? pTop : lTop;
        if ([action isEqualToString:@"topHalf"]) {
            zone = RZZone(0, 0, 1, 0.5);
        } else if ([action isEqualToString:@"maximize"]) {
            zone = RZZone(0, 0, 1, 1);
        } else if ([action isEqualToString:@"topThird"]) {
            zone = RZZone(0, 0, 1, 1.0 / 3.0);
        } else if ([action isEqualToString:@"topTwoThirds"]) {
            zone = RZZone(0, 0, 1, 2.0 / 3.0);
        } else if ([action isEqualToString:@"template"]) {
            zone = RZTemplateZoneAtRatio(templateZones, 0.5, 0.0);
        }
        if (!zone) zone = isPortrait ? RZZone(0, 0, 1, 0.5) : RZZone(0, 0, 1, 1);
    } else if ([area isEqualToString:@"bottom"]) {
        NSString *action = isPortrait ? pBottom : lBottom;
        if ([action isEqualToString:@"bottomHalf"]) {
            zone = RZZone(0, 0.5, 1, 0.5);
        } else if ([action isEqualToString:@"bottomThird"]) {
            zone = RZZone(0, 2.0 / 3.0, 1, 1.0 / 3.0);
        } else if ([action isEqualToString:@"bottomTwoThirds"]) {
            zone = RZZone(0, 1.0 / 3.0, 1, 2.0 / 3.0);
        } else if ([action isEqualToString:@"template"]) {
            zone = RZTemplateZoneAtRatio(templateZones, 0.5, 1.0);
        } else {
            // "thirds" or default for landscape
            double rx = (ns.x - NSMinX(visibleFrame)) / MAX(NSWidth(visibleFrame), 1.0);
            if (rx < 0.20)       { zone = RZZone(0, 0, 1.0 / 3, 1);       kind = @"b0"; }
            else if (rx < 0.40)  { zone = RZZone(0, 0, 2.0 / 3, 1);       kind = @"b01"; }
            else if (rx <= 0.60) { zone = RZZone(1.0 / 3, 0, 1.0 / 3, 1); kind = @"b1"; }
            else if (rx < 0.80)  { zone = RZZone(1.0 / 3, 0, 2.0 / 3, 1); kind = @"b12"; }
            else                 { zone = RZZone(2.0 / 3, 0, 1.0 / 3, 1); kind = @"b2"; }
        }
        if (!zone) zone = isPortrait ? RZZone(0, 0.5, 1, 0.5) : RZZone(0, 0, 1, 1);
    } else if ([area isEqualToString:@"left"]) {
        NSString *action = isPortrait ? pCorners : lCorners;
        if ([action isEqualToString:@"template"]) {
            zone = RZTemplateZoneAtRatio(templateZones, 0.0, 0.5);
        }
        if (!zone) zone = RZZone(0, 0, 0.5, 1);
    } else if ([area isEqualToString:@"right"]) {
        NSString *action = isPortrait ? pCorners : lCorners;
        if ([action isEqualToString:@"template"]) {
            zone = RZTemplateZoneAtRatio(templateZones, 1.0, 0.5);
        }
        if (!zone) zone = RZZone(0.5, 0, 0.5, 1);
    } else {
        // Corners: tl, tr, bl, br
        NSString *action = isPortrait ? pCorners : lCorners;
        if ([action isEqualToString:@"halves"]) {
            if (isPortrait) {
                // Top half for top corners, bottom half for bottom corners
                if ([area isEqualToString:@"tl"] || [area isEqualToString:@"tr"]) {
                    zone = RZZone(0, 0, 1, 0.5);
                } else {
                    zone = RZZone(0, 0.5, 1, 0.5);
                }
            } else {
                // Left half for left corners, right half for right corners
                if ([area isEqualToString:@"tl"] || [area isEqualToString:@"bl"]) {
                    zone = RZZone(0, 0, 0.5, 1);
                } else {
                    zone = RZZone(0.5, 0, 0.5, 1);
                }
            }
        } else if ([action isEqualToString:@"custom"]) {
            if ([area isEqualToString:@"tl"])      zone = RZZone(0, 0, customW, customH);
            else if ([area isEqualToString:@"tr"]) zone = RZZone(1.0 - customW, 0, customW, customH);
            else if ([area isEqualToString:@"bl"]) zone = RZZone(0, 1.0 - customH, customW, customH);
            else if ([area isEqualToString:@"br"]) zone = RZZone(1.0 - customW, 1.0 - customH, customW, customH);
        } else if ([action isEqualToString:@"template"]) {
            if ([area isEqualToString:@"tl"])      zone = RZTemplateZoneAtRatio(templateZones, 0.0, 0.0);
            else if ([area isEqualToString:@"tr"]) zone = RZTemplateZoneAtRatio(templateZones, 1.0, 0.0);
            else if ([area isEqualToString:@"bl"]) zone = RZTemplateZoneAtRatio(templateZones, 0.0, 1.0);
            else if ([area isEqualToString:@"br"]) zone = RZTemplateZoneAtRatio(templateZones, 1.0, 1.0);
        }
        if (!zone) {
            // Default quarters
            if ([area isEqualToString:@"tl"])      zone = RZZone(0, 0, 0.5, 0.5);
            else if ([area isEqualToString:@"tr"]) zone = RZZone(0.5, 0, 0.5, 0.5);
            else if ([area isEqualToString:@"bl"]) zone = RZZone(0, 0.5, 0.5, 0.5);
            else if ([area isEqualToString:@"br"]) zone = RZZone(0.5, 0.5, 0.5, 0.5);
        }
    }

    if (!zone) return nil;
    return @{@"zone": zone, @"kind": kind};
}

#pragma mark - Diagnostics

NSString *RZLogTimestamp(NSDate *date) {
    static NSDateFormatter *df;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        df = [NSDateFormatter new];
        // Pinned: a user's 12-hour or non-Gregorian locale must not reshape a line
        // that gets read by a grep and pasted into a bug report.
        df.locale   = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        df.calendar = [NSCalendar calendarWithIdentifier:NSCalendarIdentifierGregorian];
        // Auto-updating, so a DST change or travel mid-session is reflected without
        // rebuilding the formatter.
        df.timeZone = NSTimeZone.localTimeZone;
        // xxx, not ZZZZZ: ZZZZZ collapses a zero offset to "Z" and the stamp stops
        // being a constant 29 columns on a UTC machine.
        df.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss.SSSxxx";
    });
    return [df stringFromDate:date];
}

#pragma mark - Accessibility Zoom

NSPoint RZZoomMapPoint(NSPoint glass, NSRect display, NSPoint centre, double factor) {
    if (!(factor > 1.0001) || NSWidth(display) <= 0 || NSHeight(display) <= 0) return glass;
    // The display's own centre is the fixed point of the magnification, so the offset
    // from it shrinks by the factor and lands relative to the zoom window's centre.
    NSPoint p = NSMakePoint(centre.x + (glass.x - NSMidX(display)) / factor,
                            centre.y + (glass.y - NSMidY(display)) / factor);
    p.x = fmin(fmax(p.x, NSMinX(display)), NSMaxX(display));
    p.y = fmin(fmax(p.y, NSMinY(display)), NSMaxY(display));
    return p;
}
