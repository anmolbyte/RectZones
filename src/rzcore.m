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
        for (id key in sc) {
            id entry = sc[key];
            if ([key isKindOfClass:NSString.class] && [(NSString *)key length] > 0 &&
                [entry isKindOfClass:NSDictionary.class] &&
                [entry[@"key"] isKindOfClass:NSNumber.class] &&
                [entry[@"mods"] isKindOfClass:NSNumber.class]) {
                out[key] = @{@"key": entry[@"key"], @"mods": entry[@"mods"]};
            }
        }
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

NSString *RZSetupSanitizedFilename(NSString *name) {
    NSString *trimmed = [name stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!trimmed.length) return @"Untitled Setup";
    NSMutableString *clean = [NSMutableString stringWithCapacity:trimmed.length];
    NSCharacterSet *bad = [NSCharacterSet characterSetWithCharactersInString:@"/:\\"];
    for (NSUInteger i = 0; i < trimmed.length; i++) {
        unichar ch = [trimmed characterAtIndex:i];
        if ([bad characterIsMember:ch] || ch < 32) {
            [clean appendString:@"-"];
        } else {
            [clean appendFormat:@"%C", ch];
        }
    }
    NSCharacterSet *lead = [NSCharacterSet characterSetWithCharactersInString:@".- \t"];
    while (clean.length > 0 && [lead characterIsMember:[clean characterAtIndex:0]]) {
        [clean deleteCharactersInRange:NSMakeRange(0, 1)];
    }
    if (!clean.length) return @"Untitled Setup";
    if (clean.length > 64) return [clean substringToIndex:64];
    return clean;
}

NSDictionary *RZSetupDictionary(NSDictionary *baseConfig,
                                NSString *name,
                                NSString *deviceName,
                                NSInteger screenCount,
                                NSDate *savedAt) {
    NSMutableDictionary *out = [baseConfig isKindOfClass:NSDictionary.class]
        ? [baseConfig mutableCopy] : [NSMutableDictionary dictionary];
    out[@"meta"] = @{
        @"version": @1,
        @"name": RZSetupSanitizedFilename(name),
        @"device": deviceName.length ? deviceName : @"Mac",
        @"screens": @(MAX(1, screenCount)),
        @"savedAt": RZLogTimestamp(savedAt ?: NSDate.date)
    };
    return out;
}

NSDictionary *RZSetupMetadataFromConfig(NSDictionary *cfg) {
    NSDictionary *meta = RZConfigValue(cfg, @"meta", NSDictionary.class);
    NSString *name = [meta[@"name"] isKindOfClass:NSString.class] && [meta[@"name"] length]
        ? meta[@"name"] : @"Setup";
    NSString *device = [meta[@"device"] isKindOfClass:NSString.class] && [meta[@"device"] length]
        ? meta[@"device"] : @"Mac";
    NSInteger screens = [meta[@"screens"] isKindOfClass:NSNumber.class]
        ? MAX(1, [meta[@"screens"] integerValue]) : 1;
    NSString *savedAt = [meta[@"savedAt"] isKindOfClass:NSString.class]
        ? meta[@"savedAt"] : @"";
    NSArray *tmpls = RZTemplatesFromConfig(cfg);
    return @{
        @"name": name,
        @"device": device,
        @"screens": @(screens),
        @"savedAt": savedAt,
        @"templatesCount": @(tmpls.count)
    };
}

#pragma mark - Snapping

NSDictionary *RZDefaultSnappingConfig(void) {
    return @{
        @"portraitTop": @"topHalf",
        @"portraitBottom": @"bottomHalf",
        @"portraitLeft": @"leftHalf",
        @"portraitRight": @"rightHalf",
        @"portraitTL": @"quarters",
        @"portraitTR": @"quarters",
        @"portraitBL": @"quarters",
        @"portraitBR": @"quarters",

        @"landscapeTop": @"maximize",
        @"landscapeBottom": @"thirds",
        @"landscapeLeft": @"leftHalf",
        @"landscapeRight": @"rightHalf",
        @"landscapeTL": @"quarters",
        @"landscapeTR": @"quarters",
        @"landscapeBL": @"quarters",
        @"landscapeBR": @"quarters",

        @"cornerCustomWidth": @50,
        @"cornerCustomHeight": @50,
        @"snapDelayMs": @0,
        @"restoreOnUnsnap": @YES,
        @"previewStyle": @"translucent",
        @"previewColor": @"accent"
    };
}

NSString *RZSanitizePreviewStyle(id raw) {
    if (![raw isKindOfClass:NSString.class]) return @"translucent";
    NSString *s = [(NSString *)raw lowercaseString];
    if ([s isEqualToString:@"translucent"] || [s isEqualToString:@"subtle"] || [s isEqualToString:@"outline"]) {
        return s;
    }
    return @"translucent";
}

NSString *RZSanitizePreviewColor(id raw) {
    if (![raw isKindOfClass:NSString.class]) return @"accent";
    NSString *s = [[(NSString *)raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] uppercaseString];
    if ([s isEqualToString:@"ACCENT"]) return @"accent";
    if (s.length == 7 && [s hasPrefix:@"#"]) {
        for (NSUInteger i = 1; i < 7; i++) {
            unichar c = [s characterAtIndex:i];
            BOOL hex = (c >= '0' && c <= '9') || (c >= 'A' && c <= 'F');
            if (!hex) return @"accent";
        }
        return s;
    }
    return @"accent";
}

NSMutableDictionary *RZSanitizeCustomRect(id raw) {
    if (![raw isKindOfClass:NSDictionary.class]) return nil;
    NSDictionary *d = raw;
    if (![d[@"x"] isKindOfClass:NSNumber.class] || ![d[@"y"] isKindOfClass:NSNumber.class] ||
        ![d[@"w"] isKindOfClass:NSNumber.class] || ![d[@"h"] isKindOfClass:NSNumber.class]) {
        return nil;
    }
    double w = fmin(fmax([d[@"w"] doubleValue], 0.05), 1.0);
    double h = fmin(fmax([d[@"h"] doubleValue], 0.05), 1.0);
    double x = fmin(fmax([d[@"x"] doubleValue], 0.0), 1.0 - w);
    double y = fmin(fmax([d[@"y"] doubleValue], 0.0), 1.0 - h);
    return RZZone(x, y, w, h);
}

static NSMutableDictionary *RZSanitizeCustomRectsMap(id raw) {
    if (![raw isKindOfClass:NSDictionary.class]) return nil;
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    NSDictionary *d = raw;
    for (id key in d) {
        if (![key isKindOfClass:NSString.class] || ![(NSString *)key length]) continue;
        NSMutableDictionary *r = RZSanitizeCustomRect(d[key]);
        if (r) out[key] = r;
    }
    return out;
}

NSMutableDictionary *RZZoneForCustomOrAction(NSString *action, NSDictionary *customRect) {
    if (RZIsDisabledAction(action)) return nil;
    if ([action isEqualToString:@"custom"]) {
        NSMutableDictionary *san = RZSanitizeCustomRect(customRect);
        return san ?: RZZone(0, 0, 0.5, 0.5);
    }
    if ([action isEqualToString:@"maximize"])       return RZZone(0, 0, 1, 1);
    if ([action isEqualToString:@"leftHalf"])       return RZZone(0, 0, 0.5, 1);
    if ([action isEqualToString:@"rightHalf"])      return RZZone(0.5, 0, 0.5, 1);
    if ([action isEqualToString:@"topHalf"])        return RZZone(0, 0, 1, 0.5);
    if ([action isEqualToString:@"bottomHalf"])     return RZZone(0, 0.5, 1, 0.5);
    if ([action isEqualToString:@"leftThird"])      return RZZone(0, 0, 1.0 / 3.0, 1);
    if ([action isEqualToString:@"centerThird"])    return RZZone(1.0 / 3.0, 0, 1.0 / 3.0, 1);
    if ([action isEqualToString:@"rightThird"])     return RZZone(2.0 / 3.0, 0, 1.0 / 3.0, 1);
    if ([action isEqualToString:@"leftTwoThirds"])  return RZZone(0, 0, 2.0 / 3.0, 1);
    if ([action isEqualToString:@"rightTwoThirds"]) return RZZone(1.0 / 3.0, 0, 2.0 / 3.0, 1);
    if ([action isEqualToString:@"topThird"])       return RZZone(0, 0, 1, 1.0 / 3.0);
    if ([action isEqualToString:@"topTwoThirds"])   return RZZone(0, 0, 1, 2.0 / 3.0);
    if ([action isEqualToString:@"bottomThird"])    return RZZone(0, 2.0 / 3.0, 1, 1.0 / 3.0);
    if ([action isEqualToString:@"bottomTwoThirds"])return RZZone(0, 1.0 / 3.0, 1, 2.0 / 3.0);
    if ([action isEqualToString:@"tlQuarter"])      return RZZone(0, 0, 0.5, 0.5);
    if ([action isEqualToString:@"trQuarter"])      return RZZone(0.5, 0, 0.5, 0.5);
    if ([action isEqualToString:@"blQuarter"])      return RZZone(0, 0.5, 0.5, 0.5);
    if ([action isEqualToString:@"brQuarter"])      return RZZone(0.5, 0.5, 0.5, 0.5);
    return nil;
}

NSMutableArray<NSMutableDictionary *> *RZSanitizeEdgePoints(id raw) {
    NSMutableArray<NSMutableDictionary *> *out = [NSMutableArray array];
    if (![raw isKindOfClass:NSArray.class]) return out;
    NSUInteger idx = 0;
    for (id item in (NSArray *)raw) {
        idx++;
        if (![item isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *d = item;
        NSString *edge = [d[@"edge"] isKindOfClass:NSString.class] ? d[@"edge"] : nil;
        if (!edge || !([edge isEqualToString:@"top"] || [edge isEqualToString:@"bottom"] ||
                       [edge isEqualToString:@"left"] || [edge isEqualToString:@"right"])) {
            continue;
        }
        if (![d[@"start"] isKindOfClass:NSNumber.class] || ![d[@"end"] isKindOfClass:NSNumber.class]) {
            continue;
        }
        double s = fmin(fmax([d[@"start"] doubleValue], 0.0), 1.0);
        double e = fmin(fmax([d[@"end"] doubleValue], 0.0), 1.0);
        if (e < s) { double tmp = s; s = e; e = tmp; }
        if (e - s < 0.02) {
            e = fmin(1.0, s + 0.02);
            s = fmax(0.0, e - 0.02);
        }
        NSString *pid = ([d[@"id"] isKindOfClass:NSString.class] && [d[@"id"] length] > 0)
            ? d[@"id"] : [NSString stringWithFormat:@"ep%lu", (unsigned long)idx];
        NSString *action = ([d[@"action"] isKindOfClass:NSString.class] && [d[@"action"] length] > 0)
            ? d[@"action"] : @"custom";
        NSMutableDictionary *rect = RZSanitizeCustomRect(d[@"rect"])
            ?: RZZoneForCustomOrAction(action, nil)
            ?: RZZone(0, 0, 0.5, 1.0);

        NSMutableDictionary *clean = [@{
            @"id": pid,
            @"edge": edge,
            @"start": @(s),
            @"end": @(e),
            @"action": action,
            @"rect": rect
        } mutableCopy];
        [out addObject:clean];
    }
    return out;
}

NSMutableArray<NSMutableDictionary *> *RZDefaultThirdsEdgePointsForEdge(NSString *edge) {
    NSString *e = ([edge isEqualToString:@"top"] || [edge isEqualToString:@"bottom"]) ? edge : @"bottom";
    return [@[
        [@{@"id": [e stringByAppendingString:@"-1"], @"edge": e, @"start": @0.00, @"end": @0.20,
           @"action": @"leftThird", @"rect": RZZone(0, 0, 1.0 / 3.0, 1.0)} mutableCopy],
        [@{@"id": [e stringByAppendingString:@"-2"], @"edge": e, @"start": @0.20, @"end": @0.40,
           @"action": @"leftTwoThirds", @"rect": RZZone(0, 0, 2.0 / 3.0, 1.0)} mutableCopy],
        [@{@"id": [e stringByAppendingString:@"-3"], @"edge": e, @"start": @0.40, @"end": @0.60,
           @"action": @"centerThird", @"rect": RZZone(1.0 / 3.0, 0, 1.0 / 3.0, 1.0)} mutableCopy],
        [@{@"id": [e stringByAppendingString:@"-4"], @"edge": e, @"start": @0.60, @"end": @0.80,
           @"action": @"rightTwoThirds", @"rect": RZZone(1.0 / 3.0, 0, 2.0 / 3.0, 1.0)} mutableCopy],
        [@{@"id": [e stringByAppendingString:@"-5"], @"edge": e, @"start": @0.80, @"end": @1.00,
           @"action": @"rightThird", @"rect": RZZone(2.0 / 3.0, 0, 1.0 / 3.0, 1.0)} mutableCopy],
    ] mutableCopy];
}

NSArray<NSMutableDictionary *> *RZEffectiveEdgeBarsForEdge(NSString *edge,
                                                           BOOL isPortrait,
                                                           NSDictionary *snapConfig,
                                                           NSArray *templateZones) {
    if (!([edge isEqualToString:@"top"] || [edge isEqualToString:@"bottom"] ||
          [edge isEqualToString:@"left"] || [edge isEqualToString:@"right"])) {
        return @[];
    }
    NSDictionary *sc = snapConfig ?: RZDefaultSnappingConfig();
    if ([sc[@"edgePoints"] isKindOfClass:NSArray.class]) {
        NSMutableArray *explicit = [NSMutableArray array];
        for (id item in (NSArray *)sc[@"edgePoints"]) {
            if ([item isKindOfClass:NSDictionary.class] && [item[@"edge"] isEqualToString:edge]) {
                NSMutableDictionary *d = [item mutableCopy];
                d[@"synthetic"] = @NO;
                [explicit addObject:d];
            }
        }
        if (explicit.count > 0) {
            [explicit sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
                double sa = [a[@"start"] doubleValue], sb = [b[@"start"] doubleValue];
                if (sa < sb) return NSOrderedAscending;
                if (sa > sb) return NSOrderedDescending;
                return NSOrderedSame;
            }];
            return explicit;
        }
    }

    NSString *pfx = isPortrait ? @"portrait" : @"landscape";
    NSString *cap = [edge capitalizedString];
    NSString *action = sc[edge] ?: sc[[pfx stringByAppendingString:cap]];
    if (!action.length) {
        if ([edge isEqualToString:@"top"])         action = isPortrait ? @"topHalf" : @"maximize";
        else if ([edge isEqualToString:@"bottom"]) action = isPortrait ? @"bottomHalf" : @"thirds";
        else                                      action = [edge stringByAppendingString:@"Half"];
    }

    if (([edge isEqualToString:@"bottom"] || [edge isEqualToString:@"top"]) && [action isEqualToString:@"thirds"]) {
        NSMutableArray *thirds = RZDefaultThirdsEdgePointsForEdge(edge);
        for (NSMutableDictionary *d in thirds) d[@"synthetic"] = @YES;
        return thirds;
    }

    NSMutableDictionary *rect = RZZoneForArea(edge, isPortrait, sc, templateZones, 0.5)
        ?: RZZone(0, 0, 0.5, 1.0);
    return @[
        [@{
            @"id": [edge stringByAppendingString:@"-single"],
            @"edge": edge,
            @"start": @0.0,
            @"end": @1.0,
            @"action": action,
            @"rect": rect,
            @"synthetic": @YES
        } mutableCopy]
    ];
}

NSMutableDictionary *RZSnappingConfigFromConfig(NSDictionary *cfg) {
    NSMutableDictionary *out = [RZDefaultSnappingConfig() mutableCopy];
    NSDictionary *raw = RZConfigValue(cfg, @"snapping", NSDictionary.class);
    if (raw) {
        NSArray *strKeys = @[
            @"portraitTop", @"portraitBottom", @"portraitLeft", @"portraitRight",
            @"portraitTL", @"portraitTR", @"portraitBL", @"portraitBR",
            @"landscapeTop", @"landscapeBottom", @"landscapeLeft", @"landscapeRight",
            @"landscapeTL", @"landscapeTR", @"landscapeBL", @"landscapeBR",
            @"portraitCorners", @"landscapeCorners"
        ];
        for (NSString *key in strKeys) {
            id v = raw[key];
            if ([v isKindOfClass:NSString.class] && [(NSString *)v length] > 0) {
                out[key] = v;
            }
        }
        // Legacy migration for portraitCorners and landscapeCorners
        if (raw[@"portraitCorners"] && !raw[@"portraitTL"]) {
            out[@"portraitTL"] = raw[@"portraitCorners"];
            out[@"portraitTR"] = raw[@"portraitCorners"];
            out[@"portraitBL"] = raw[@"portraitCorners"];
            out[@"portraitBR"] = raw[@"portraitCorners"];
        }
        if (raw[@"landscapeCorners"] && !raw[@"landscapeTL"]) {
            out[@"landscapeTL"] = raw[@"landscapeCorners"];
            out[@"landscapeTR"] = raw[@"landscapeCorners"];
            out[@"landscapeBL"] = raw[@"landscapeCorners"];
            out[@"landscapeBR"] = raw[@"landscapeCorners"];
        }
        for (NSString *key in @[@"cornerCustomWidth", @"cornerCustomHeight"]) {
            id v = raw[key];
            if ([v isKindOfClass:NSNumber.class]) {
                NSInteger val = [(NSNumber *)v integerValue];
                if (val >= 10 && val <= 90) out[key] = @(val);
            }
        }
        id delayVal = raw[@"snapDelayMs"];
        if ([delayVal isKindOfClass:NSNumber.class]) {
            NSInteger val = [(NSNumber *)delayVal integerValue];
            if (val >= 0 && val <= 1000) out[@"snapDelayMs"] = @(val);
        }
        id rou = raw[@"restoreOnUnsnap"];
        if ([rou isKindOfClass:NSNumber.class]) {
            out[@"restoreOnUnsnap"] = @([(NSNumber *)rou boolValue]);
        }
        if (raw[@"previewStyle"]) {
            out[@"previewStyle"] = RZSanitizePreviewStyle(raw[@"previewStyle"]);
        }
        if (raw[@"previewColor"]) {
            out[@"previewColor"] = RZSanitizePreviewColor(raw[@"previewColor"]);
        }
        for (NSString *k in @[@"landscapeCustomRects", @"portraitCustomRects"]) {
            NSMutableDictionary *cr = RZSanitizeCustomRectsMap(raw[k]);
            if (cr.count > 0) out[k] = cr;
        }
        for (NSString *k in @[@"landscapeEdgePoints", @"portraitEdgePoints"]) {
            if ([raw[k] isKindOfClass:NSArray.class]) {
                out[k] = RZSanitizeEdgePoints(raw[k]);
            }
        }
        NSDictionary *rawOrient = RZConfigValue(raw, @"displayOrientations", NSDictionary.class);
        if (rawOrient) {
            NSMutableDictionary *validOrient = [NSMutableDictionary dictionary];
            for (NSString *dID in rawOrient) {
                if (![dID isKindOfClass:NSString.class] || !dID.length) continue;
                id v = rawOrient[dID];
                if ([v isKindOfClass:NSString.class] &&
                    ([v isEqualToString:@"landscape"] || [v isEqualToString:@"portrait"])) {
                    validOrient[dID] = v;
                }
            }
            if (validOrient.count > 0) out[@"displayOrientations"] = validOrient;
        }
        NSDictionary *rawDisplays = RZConfigValue(raw, @"displays", NSDictionary.class);
        if (rawDisplays) {
            NSMutableDictionary *validDisplays = [NSMutableDictionary dictionary];
            for (NSString *dID in rawDisplays) {
                if (![dID isKindOfClass:NSString.class] || !dID.length) continue;
                NSDictionary *dCfg = rawDisplays[dID];
                if (![dCfg isKindOfClass:NSDictionary.class]) continue;
                NSMutableDictionary *clean = [NSMutableDictionary dictionary];
                for (NSString *k in @[@"top", @"bottom", @"left", @"right", @"tl", @"tr", @"bl", @"br"]) {
                    id v = dCfg[k];
                    if ([v isKindOfClass:NSString.class] && [(NSString *)v length] > 0) {
                        clean[k] = v;
                    }
                }
                for (NSString *k in @[@"cornerCustomWidth", @"cornerCustomHeight"]) {
                    id v = dCfg[k];
                    if ([v isKindOfClass:NSNumber.class]) {
                        NSInteger val = [(NSNumber *)v integerValue];
                        if (val >= 10 && val <= 90) clean[k] = @(val);
                    }
                }
                id dDelay = dCfg[@"snapDelayMs"];
                if ([dDelay isKindOfClass:NSNumber.class]) {
                    NSInteger val = [(NSNumber *)dDelay integerValue];
                    if (val >= 0 && val <= 1000) clean[@"snapDelayMs"] = @(val);
                }
                NSMutableDictionary *dCR = RZSanitizeCustomRectsMap(dCfg[@"customRects"]);
                if (dCR.count > 0) clean[@"customRects"] = dCR;
                if ([dCfg[@"edgePoints"] isKindOfClass:NSArray.class]) {
                    clean[@"edgePoints"] = RZSanitizeEdgePoints(dCfg[@"edgePoints"]);
                }
                if (clean.count > 0) {
                    validDisplays[dID] = clean;
                }
            }
            if (validDisplays.count > 0) {
                out[@"displays"] = validDisplays;
            }
        }
    }
    return out;
}

BOOL RZEffectiveIsPortraitForDisplay(NSString *displayID,
                                     BOOL detectedPortrait,
                                     NSDictionary *snapConfig) {
    if (displayID.length && [snapConfig isKindOfClass:NSDictionary.class]) {
        NSDictionary *orient = snapConfig[@"displayOrientations"];
        if ([orient isKindOfClass:NSDictionary.class]) {
            id v = orient[displayID];
            if ([v isKindOfClass:NSString.class]) {
                if ([v isEqualToString:@"portrait"]) return YES;
                if ([v isEqualToString:@"landscape"]) return NO;
            }
        }
    }
    return detectedPortrait;
}

NSMutableDictionary *RZSnappingConfigForDisplay(NSString *displayID,
                                                BOOL isPortrait,
                                                NSDictionary *snapConfig) {
    NSDictionary *base = snapConfig ?: RZDefaultSnappingConfig();
    NSMutableDictionary *eff = [NSMutableDictionary dictionary];

    NSString *pfx = isPortrait ? @"portrait" : @"landscape";
    eff[@"top"]    = base[[pfx stringByAppendingString:@"Top"]]    ?: (isPortrait ? @"topHalf" : @"maximize");
    eff[@"bottom"] = base[[pfx stringByAppendingString:@"Bottom"]] ?: (isPortrait ? @"bottomHalf" : @"thirds");
    eff[@"left"]   = base[[pfx stringByAppendingString:@"Left"]]   ?: @"leftHalf";
    eff[@"right"]  = base[[pfx stringByAppendingString:@"Right"]]  ?: @"rightHalf";
    eff[@"tl"]     = base[[pfx stringByAppendingString:@"TL"]]     ?: @"quarters";
    eff[@"tr"]     = base[[pfx stringByAppendingString:@"TR"]]     ?: @"quarters";
    eff[@"bl"]     = base[[pfx stringByAppendingString:@"BL"]]     ?: @"quarters";
    eff[@"br"]     = base[[pfx stringByAppendingString:@"BR"]]     ?: @"quarters";
    eff[@"cornerCustomWidth"]  = base[@"cornerCustomWidth"]  ?: @50;
    eff[@"cornerCustomHeight"] = base[@"cornerCustomHeight"] ?: @50;
    eff[@"snapDelayMs"]        = base[@"snapDelayMs"]        ?: @0;
    eff[@"restoreOnUnsnap"]    = base[@"restoreOnUnsnap"]    ?: @YES;
    eff[@"isCustom"] = @NO;

    NSMutableDictionary *effCR = RZSanitizeCustomRectsMap(base[[pfx stringByAppendingString:@"CustomRects"]])
        ?: [NSMutableDictionary dictionary];
    NSMutableArray *effEP = [base[[pfx stringByAppendingString:@"EdgePoints"]] isKindOfClass:NSArray.class]
        ? RZSanitizeEdgePoints(base[[pfx stringByAppendingString:@"EdgePoints"]])
        : nil;

    if (displayID.length) {
        NSDictionary *displays = base[@"displays"];
        if ([displays isKindOfClass:NSDictionary.class]) {
            NSDictionary *dCfg = displays[displayID];
            if ([dCfg isKindOfClass:NSDictionary.class] && dCfg.count > 0) {
                eff[@"isCustom"] = @YES;
                for (NSString *k in @[@"top", @"bottom", @"left", @"right", @"tl", @"tr", @"bl", @"br"]) {
                    if (dCfg[k]) eff[k] = dCfg[k];
                }
                if (dCfg[@"cornerCustomWidth"])  eff[@"cornerCustomWidth"] = dCfg[@"cornerCustomWidth"];
                if (dCfg[@"cornerCustomHeight"]) eff[@"cornerCustomHeight"] = dCfg[@"cornerCustomHeight"];
                if (dCfg[@"snapDelayMs"])        eff[@"snapDelayMs"] = dCfg[@"snapDelayMs"];
                NSMutableDictionary *dCR = RZSanitizeCustomRectsMap(dCfg[@"customRects"]);
                if (dCR) [effCR addEntriesFromDictionary:dCR];
                if ([dCfg[@"edgePoints"] isKindOfClass:NSArray.class]) {
                    effEP = RZSanitizeEdgePoints(dCfg[@"edgePoints"]);
                }
            }
        }
    }

    if (effCR.count > 0) eff[@"customRects"] = effCR;
    if (effEP)           eff[@"edgePoints"]  = effEP;

    // Mirror to orientation keys so legacy callers/helpers find them seamlessly
    eff[[pfx stringByAppendingString:@"Top"]]    = eff[@"top"];
    eff[[pfx stringByAppendingString:@"Bottom"]] = eff[@"bottom"];
    eff[[pfx stringByAppendingString:@"Left"]]   = eff[@"left"];
    eff[[pfx stringByAppendingString:@"Right"]]  = eff[@"right"];
    eff[[pfx stringByAppendingString:@"TL"]]     = eff[@"tl"];
    eff[[pfx stringByAppendingString:@"TR"]]     = eff[@"tr"];
    eff[[pfx stringByAppendingString:@"BL"]]     = eff[@"bl"];
    eff[[pfx stringByAppendingString:@"BR"]]     = eff[@"br"];

    return eff;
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

BOOL RZIsDisabledAction(NSString *action) {
    if (!action) return NO;
    return [action isEqualToString:@"none"] ||
           [action isEqualToString:@"disabled"] ||
           [action isEqualToString:@"-"] ||
           [action isEqualToString:@"null"];
}

static NSMutableDictionary *RZCustomZoneForArea(NSString *area,
                                                NSDictionary *sc,
                                                double customW,
                                                double customH) {
    NSDictionary *crMap = [sc[@"customRects"] isKindOfClass:NSDictionary.class] ? sc[@"customRects"] : nil;
    NSMutableDictionary *explicit = crMap ? RZSanitizeCustomRect(crMap[area]) : nil;
    if (explicit) return explicit;

    if ([area isEqualToString:@"tl"])     return RZZone(0, 0, customW, customH);
    if ([area isEqualToString:@"tr"])     return RZZone(1.0 - customW, 0, customW, customH);
    if ([area isEqualToString:@"bl"])     return RZZone(0, 1.0 - customH, customW, customH);
    if ([area isEqualToString:@"br"])     return RZZone(1.0 - customW, 1.0 - customH, customW, customH);
    if ([area isEqualToString:@"left"])   return RZZone(0, 0, customW, 1.0);
    if ([area isEqualToString:@"right"])  return RZZone(1.0 - customW, 0, customW, 1.0);
    if ([area isEqualToString:@"top"])    return RZZone(0, 0, 1.0, customH);
    if ([area isEqualToString:@"bottom"]) return RZZone(0, 1.0 - customH, 1.0, customH);
    return RZZone(0, 0, 0.5, 0.5);
}

NSMutableDictionary *RZZoneForArea(NSString *area,
                                   BOOL isPortrait,
                                   NSDictionary *snapConfig,
                                   NSArray *templateZones,
                                   double pointerRatioX) {
    if (!area.length) return nil;
    NSDictionary *sc = snapConfig ?: RZDefaultSnappingConfig();

    double customW = [(NSNumber *)(sc[@"cornerCustomWidth"] ?: @50) doubleValue] / 100.0;
    double customH = [(NSNumber *)(sc[@"cornerCustomHeight"] ?: @50) doubleValue] / 100.0;
    if (customW < 0.10 || customW > 0.90) customW = 0.5;
    if (customH < 0.10 || customH > 0.90) customH = 0.5;

    if ([area isEqualToString:@"top"]) {
        NSString *action = sc[@"top"] ?: (isPortrait ? (sc[@"portraitTop"] ?: @"topHalf")
                                                     : (sc[@"landscapeTop"] ?: @"maximize"));
        if (RZIsDisabledAction(action))           return nil;
        if ([action isEqualToString:@"custom"])   return RZCustomZoneForArea(area, sc, customW, customH);
        if ([action isEqualToString:@"template"]) return RZTemplateZoneAtRatio(templateZones, pointerRatioX, 0.0);
        NSMutableDictionary *z = RZZoneForCustomOrAction(action, nil);
        return z ?: (isPortrait ? RZZone(0, 0, 1, 0.5) : RZZone(0, 0, 1, 1));
    }

    if ([area isEqualToString:@"bottom"]) {
        NSString *action = sc[@"bottom"] ?: (isPortrait ? (sc[@"portraitBottom"] ?: @"bottomHalf")
                                                        : (sc[@"landscapeBottom"] ?: @"thirds"));
        if (RZIsDisabledAction(action))           return nil;
        if ([action isEqualToString:@"custom"])   return RZCustomZoneForArea(area, sc, customW, customH);
        if ([action isEqualToString:@"template"]) return RZTemplateZoneAtRatio(templateZones, pointerRatioX, 1.0);
        NSMutableDictionary *z = RZZoneForCustomOrAction(action, nil);
        if (z) return z;
        if ([action isEqualToString:@"thirds"] || (!isPortrait && ![action isEqualToString:@"bottomHalf"])) {
            double rx = pointerRatioX;
            if (rx < 0.20)       return RZZone(0, 0, 1.0 / 3, 1);
            else if (rx < 0.40)  return RZZone(0, 0, 2.0 / 3, 1);
            else if (rx <= 0.60) return RZZone(1.0 / 3, 0, 1.0 / 3, 1);
            else if (rx < 0.80)  return RZZone(1.0 / 3, 0, 2.0 / 3, 1);
            else                 return RZZone(2.0 / 3, 0, 1.0 / 3, 1);
        }
        return RZZone(0, 0.5, 1, 0.5);
    }

    if ([area isEqualToString:@"left"]) {
        NSString *action = sc[@"left"] ?: (isPortrait ? (sc[@"portraitLeft"] ?: @"leftHalf")
                                                      : (sc[@"landscapeLeft"] ?: @"leftHalf"));
        if (RZIsDisabledAction(action))           return nil;
        if ([action isEqualToString:@"custom"])   return RZCustomZoneForArea(area, sc, customW, customH);
        if ([action isEqualToString:@"template"]) return RZTemplateZoneAtRatio(templateZones, 0.0, 0.5);
        return RZZoneForCustomOrAction(action, nil) ?: RZZone(0, 0, 0.5, 1);
    }

    if ([area isEqualToString:@"right"]) {
        NSString *action = sc[@"right"] ?: (isPortrait ? (sc[@"portraitRight"] ?: @"rightHalf")
                                                       : (sc[@"landscapeRight"] ?: @"rightHalf"));
        if (RZIsDisabledAction(action))           return nil;
        if ([action isEqualToString:@"custom"])   return RZCustomZoneForArea(area, sc, customW, customH);
        if ([action isEqualToString:@"template"]) return RZTemplateZoneAtRatio(templateZones, 1.0, 0.5);
        return RZZoneForCustomOrAction(action, nil) ?: RZZone(0.5, 0, 0.5, 1);
    }

    // Corners: tl, tr, bl, br
    NSString *key = nil;
    NSString *fallbackKey = isPortrait ? @"portraitCorners" : @"landscapeCorners";
    if ([area isEqualToString:@"tl"])      key = isPortrait ? @"portraitTL" : @"landscapeTL";
    else if ([area isEqualToString:@"tr"]) key = isPortrait ? @"portraitTR" : @"landscapeTR";
    else if ([area isEqualToString:@"bl"]) key = isPortrait ? @"portraitBL" : @"landscapeBL";
    else if ([area isEqualToString:@"br"]) key = isPortrait ? @"portraitBR" : @"landscapeBR";
    if (!key) return nil;

    NSString *action = sc[area] ?: sc[key] ?: sc[fallbackKey] ?: @"quarters";
    if (RZIsDisabledAction(action)) return nil;

    if ([action isEqualToString:@"custom"]) return RZCustomZoneForArea(area, sc, customW, customH);

    if ([action isEqualToString:@"halves"]) {
        if (isPortrait) {
            return ([area isEqualToString:@"tl"] || [area isEqualToString:@"tr"])
                ? RZZone(0, 0, 1, 0.5) : RZZone(0, 0.5, 1, 0.5);
        } else {
            return ([area isEqualToString:@"tl"] || [area isEqualToString:@"bl"])
                ? RZZone(0, 0, 0.5, 1) : RZZone(0.5, 0, 0.5, 1);
        }
    }

    if ([action isEqualToString:@"template"]) {
        if ([area isEqualToString:@"tl"])      return RZTemplateZoneAtRatio(templateZones, 0.0, 0.0);
        if ([area isEqualToString:@"tr"])      return RZTemplateZoneAtRatio(templateZones, 1.0, 0.0);
        if ([area isEqualToString:@"bl"])      return RZTemplateZoneAtRatio(templateZones, 0.0, 1.0);
        if ([area isEqualToString:@"br"])      return RZTemplateZoneAtRatio(templateZones, 1.0, 1.0);
    }

    NSMutableDictionary *std = RZZoneForCustomOrAction(action, nil);
    if (std) return std;

    // Default quarters
    if ([area isEqualToString:@"tl"])      return RZZone(0, 0, 0.5, 0.5);
    if ([area isEqualToString:@"tr"])      return RZZone(0.5, 0, 0.5, 0.5);
    if ([area isEqualToString:@"bl"])      return RZZone(0, 0.5, 0.5, 0.5);
    if ([area isEqualToString:@"br"])      return RZZone(0.5, 0.5, 0.5, 0.5);

    return nil;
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

    double rx = (ns.x - NSMinX(visibleFrame)) / MAX(NSWidth(visibleFrame), 1.0);
    double ry = (NSMaxY(visibleFrame) - ns.y) / MAX(NSHeight(visibleFrame), 1.0);
    rx = fmin(fmax(rx, 0.0), 1.0);
    ry = fmin(fmax(ry, 0.0), 1.0);

    // Custom edge snap points take precedence on that edge when defined
    BOOL isEdge = ([area isEqualToString:@"top"] || [area isEqualToString:@"bottom"] ||
                   [area isEqualToString:@"left"] || [area isEqualToString:@"right"]);
    if (isEdge && [snapConfig[@"edgePoints"] isKindOfClass:NSArray.class]) {
        NSMutableArray *matching = [NSMutableArray array];
        for (id item in snapConfig[@"edgePoints"]) {
            if ([item isKindOfClass:NSDictionary.class] && [item[@"edge"] isEqualToString:area]) {
                [matching addObject:item];
            }
        }
        if (matching.count > 0) {
            double t = ([area isEqualToString:@"top"] || [area isEqualToString:@"bottom"]) ? rx : ry;
            NSDictionary *best = nil;
            double bestDist = 1e9;
            for (NSDictionary *pt in matching) {
                double s = [pt[@"start"] doubleValue];
                double e = [pt[@"end"] doubleValue];
                if (t >= s - 0.001 && t <= e + 0.001) {
                    double dist = fabs(t - (s + e) * 0.5);
                    if (dist < bestDist) {
                        bestDist = dist;
                        best = pt;
                    }
                }
            }
            if (!best) return nil;
            NSDictionary *zone = RZZoneForCustomOrAction(best[@"action"] ?: @"custom", best[@"rect"]);
            if (!zone) return nil;
            NSString *ptID = best[@"id"] ?: @"pt";
            return @{@"zone": zone, @"kind": [NSString stringWithFormat:@"ep:%@", ptID]};
        }
    }

    NSDictionary *zone = RZZoneForArea(area, isPortrait, snapConfig, templateZones, rx);
    if (!zone) return nil;

    NSString *kind = area;
    if ([area isEqualToString:@"bottom"]) {
        NSDictionary *sc = snapConfig ?: RZDefaultSnappingConfig();
        NSString *bottomAction = sc[@"bottom"] ?: (isPortrait ? (sc[@"portraitBottom"] ?: @"bottomHalf")
                                                              : (sc[@"landscapeBottom"] ?: @"thirds"));
        if ([bottomAction isEqualToString:@"thirds"]) {
            if (rx < 0.20)       kind = @"b0";
            else if (rx < 0.40)  kind = @"b01";
            else if (rx <= 0.60) kind = @"b1";
            else if (rx < 0.80)  kind = @"b12";
            else                 kind = @"b2";
        }
    }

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

CGRect RZUnsnapRestoredFrame(CGSize restoredSize,
                             CGPoint cursor,
                             double grabRatioX,
                             double grabOffsetY,
                             double minTopY) {
    double r = fmin(fmax(0.0, grabRatioX), 1.0);
    double w = restoredSize.width;
    double h = restoredSize.height;
    double margin = fmin(24.0, w * 0.15);
    double anchorX = r * w;
    if (w > 2.0 * margin) {
        anchorX = fmin(fmax(margin, anchorX), w - margin);
    }
    double newX = round(cursor.x - anchorX);
    double newY = round(cursor.y - grabOffsetY);
    if (newY < minTopY) {
        newY = minTopY;
    }
    return CGRectMake(newX, newY, w, h);
}

static CGFloat RZAlignAxis(CGFloat tMin, CGFloat tLen, CGFloat aLen, CGFloat bMin, CGFloat bLen) {
    static const CGFloat kEdgeTol = 4.0;
    BOOL touchMin = (tMin - bMin) <= kEdgeTol;
    BOOL touchMax = ((bMin + bLen) - (tMin + tLen)) <= kEdgeTol;

    CGFloat pos;
    if (touchMin && !touchMax) {
        pos = tMin;
    } else if (touchMax && !touchMin) {
        pos = (tMin + tLen) - aLen;
    } else {
        pos = tMin + (tLen - aLen) * 0.5;
    }

    if (aLen <= bLen) {
        pos = fmin(fmax(pos, bMin), (bMin + bLen) - aLen);
    } else {
        pos = bMin;
    }
    return round(pos);
}

CGRect RZAlignedRectForConstrainedSize(CGRect target,
                                       CGSize actualSize,
                                       CGRect container) {
    if (actualSize.width <= 0 || actualSize.height <= 0 ||
        target.size.width <= 0 || target.size.height <= 0) {
        return target;
    }
    if (fabs(actualSize.width - target.size.width) <= 2.0 &&
        fabs(actualSize.height - target.size.height) <= 2.0) {
        return target;
    }
    CGRect b = (container.size.width > 0 && container.size.height > 0) ? container : target;
    CGFloat x = RZAlignAxis(target.origin.x, target.size.width,
                            actualSize.width, b.origin.x, b.size.width);
    CGFloat y = RZAlignAxis(target.origin.y, target.size.height,
                            actualSize.height, b.origin.y, b.size.height);
    return CGRectMake(x, y, actualSize.width, actualSize.height);
}
