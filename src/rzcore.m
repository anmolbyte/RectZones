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
        @"cornerCustomHeight": @50
    };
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
    eff[@"isCustom"] = @NO;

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
            }
        }
    }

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
        if ([action isEqualToString:@"topHalf"])       return RZZone(0, 0, 1, 0.5);
        if ([action isEqualToString:@"maximize"])      return RZZone(0, 0, 1, 1);
        if ([action isEqualToString:@"topThird"])      return RZZone(0, 0, 1, 1.0 / 3.0);
        if ([action isEqualToString:@"topTwoThirds"])  return RZZone(0, 0, 1, 2.0 / 3.0);
        if ([action isEqualToString:@"template"])      return RZTemplateZoneAtRatio(templateZones, 0.5, 0.0);
        return isPortrait ? RZZone(0, 0, 1, 0.5) : RZZone(0, 0, 1, 1);
    }

    if ([area isEqualToString:@"bottom"]) {
        NSString *action = sc[@"bottom"] ?: (isPortrait ? (sc[@"portraitBottom"] ?: @"bottomHalf")
                                                        : (sc[@"landscapeBottom"] ?: @"thirds"));
        if ([action isEqualToString:@"bottomHalf"])      return RZZone(0, 0.5, 1, 0.5);
        if ([action isEqualToString:@"bottomThird"])     return RZZone(0, 2.0 / 3.0, 1, 1.0 / 3.0);
        if ([action isEqualToString:@"bottomTwoThirds"]) return RZZone(0, 1.0 / 3.0, 1, 2.0 / 3.0);
        if ([action isEqualToString:@"template"])        return RZTemplateZoneAtRatio(templateZones, 0.5, 1.0);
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
        if ([action isEqualToString:@"template"]) return RZTemplateZoneAtRatio(templateZones, 0.0, 0.5);
        return RZZone(0, 0, 0.5, 1);
    }

    if ([area isEqualToString:@"right"]) {
        NSString *action = sc[@"right"] ?: (isPortrait ? (sc[@"portraitRight"] ?: @"rightHalf")
                                                       : (sc[@"landscapeRight"] ?: @"rightHalf"));
        if ([action isEqualToString:@"template"]) return RZTemplateZoneAtRatio(templateZones, 1.0, 0.5);
        return RZZone(0.5, 0, 0.5, 1);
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

    if ([action isEqualToString:@"topHalf"])       return RZZone(0, 0, 1, 0.5);
    if ([action isEqualToString:@"bottomHalf"])    return RZZone(0, 0.5, 1, 0.5);
    if ([action isEqualToString:@"leftHalf"])      return RZZone(0, 0, 0.5, 1);
    if ([action isEqualToString:@"rightHalf"])     return RZZone(0.5, 0, 0.5, 1);
    if ([action isEqualToString:@"maximize"])      return RZZone(0, 0, 1, 1);

    if ([action isEqualToString:@"halves"]) {
        if (isPortrait) {
            return ([area isEqualToString:@"tl"] || [area isEqualToString:@"tr"])
                ? RZZone(0, 0, 1, 0.5) : RZZone(0, 0.5, 1, 0.5);
        } else {
            return ([area isEqualToString:@"tl"] || [area isEqualToString:@"bl"])
                ? RZZone(0, 0, 0.5, 1) : RZZone(0.5, 0, 0.5, 1);
        }
    }

    if ([action isEqualToString:@"custom"]) {
        if ([area isEqualToString:@"tl"])      return RZZone(0, 0, customW, customH);
        if ([area isEqualToString:@"tr"])      return RZZone(1.0 - customW, 0, customW, customH);
        if ([area isEqualToString:@"bl"])      return RZZone(0, 1.0 - customH, customW, customH);
        if ([area isEqualToString:@"br"])      return RZZone(1.0 - customW, 1.0 - customH, customW, customH);
    }

    if ([action isEqualToString:@"template"]) {
        if ([area isEqualToString:@"tl"])      return RZTemplateZoneAtRatio(templateZones, 0.0, 0.0);
        if ([area isEqualToString:@"tr"])      return RZTemplateZoneAtRatio(templateZones, 1.0, 0.0);
        if ([area isEqualToString:@"bl"])      return RZTemplateZoneAtRatio(templateZones, 0.0, 1.0);
        if ([area isEqualToString:@"br"])      return RZTemplateZoneAtRatio(templateZones, 1.0, 1.0);
    }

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
    NSDictionary *zone = RZZoneForArea(area, isPortrait, snapConfig, templateZones, rx);
    if (!zone) return nil;

    NSString *kind = area;
    if ([area isEqualToString:@"bottom"] && !isPortrait) {
        if (rx < 0.20)       kind = @"b0";
        else if (rx < 0.40)  kind = @"b01";
        else if (rx <= 0.60) kind = @"b1";
        else if (rx < 0.80)  kind = @"b12";
        else                 kind = @"b2";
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
