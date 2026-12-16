#import "GUsingDockPagerConfig.h"
#import "GUsingDockPagerPreferences.h"
#import "GUsingDockPagerFolders.h"

@interface GUsingDockPagerConfig ()
@property (atomic, copy) NSDictionary *snapshot;
@property (nonatomic, strong) dispatch_queue_t reloadQueue;
@end

static void gusing_dockpager_preferencesDidChange(CFNotificationCenterRef center, void *observer,
                                          CFStringRef name, const void *object, CFDictionaryRef info) {
    GUsingDockPagerConfig *config = (__bridge GUsingDockPagerConfig *)observer;
    dispatch_async(config.reloadQueue, ^{
        [config gusing_dockpager_reload];
    });
}

// 原始 items（不做文件夹内容解析），用于在保留现有顺序的前提下追加。
// 从给定的一份快照里取，供「内存快照」和「刚读盘的最新值」两种来源共用。
static NSArray<NSDictionary *> *GP_rawItemsFrom(NSDictionary *snapshot) {
    id raw = snapshot[@"items"];
    if ([raw isKindOfClass:[NSArray class]]) {
        NSMutableArray *result = [NSMutableArray array];
        for (id entry in (NSArray *)raw) {
            if ([entry isKindOfClass:[NSDictionary class]]) [result addObject:entry];
        }
        return result;
    }
    // 老配置迁移：只有 apps 列表时先转成 items，避免追加把原有顺序丢掉。
    NSMutableArray *items = [NSMutableArray array];
    id apps = snapshot[@"apps"];
    if ([apps isKindOfClass:[NSArray class]]) {
        for (id bundleID in (NSArray *)apps) {
            if ([bundleID isKindOfClass:[NSString class]] && [bundleID length] > 0) {
                [items addObject:@{@"kind": @"app", @"id": bundleID}];
            }
        }
    }
    return items;
}

@implementation GUsingDockPagerConfig

+ (instancetype)gusing_dockpager_shared {
    static GUsingDockPagerConfig *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[self alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _reloadQueue = dispatch_queue_create("com.gusing.dockpager.preferences", DISPATCH_QUEUE_SERIAL);
        [self gusing_dockpager_reload];
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
            (__bridge const void *)self, gusing_dockpager_preferencesDidChange,
            (__bridge CFStringRef)GUsingDockPagerPreferencesChanged, NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately);
        // Close the window between the first read and observer registration.
        dispatch_async(_reloadQueue, ^{ [self gusing_dockpager_reload]; });
    }
    return self;
}

- (void)gusing_dockpager_reload {
    NSDictionary *previous = self.snapshot;
    NSDictionary *next = gusing_dockpager_readPreferences();
    self.snapshot = next;
    // 内容一模一样就别广播。
    //
    // 这里以前是无条件广播的，而广播的接收方（SpringBoard 侧）收到就会重新应用一遍，
    // 应用过程里任何一次写配置又会发 Darwin 通知回来 —— 于是「重新应用 → 写配置 →
    // 通知 → 重新应用」自激成环。实测日志里 1 秒刷了上百轮，主线程被占满，
    // watchdog 直接把 SpringBoard 杀掉。加这一行判断就够了。
    if (previous != nil && [previous isEqualToDictionary:next]) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:GUsingDockPagerPreferencesChanged object:self];
    });
}

- (id)gusing_dockpager_valueForKey:(NSString *)key defaultValue:(id)defaultValue {
    return self.snapshot[key] ?: defaultValue;
}

- (BOOL)gusing_dockpager_isEnabled {
    // 总开关回来了（设置面板最上面那一项）。缺键时默认开：
    // 老版本里被存过 NO 的用户，现在面板上有开关可以自己打开，不会再「装上没反应」。
    id value = [self gusing_dockpager_valueForKey:@"enabled" defaultValue:@(YES)];
    return [value isKindOfClass:[NSNumber class]] ? [value boolValue] : YES;
}

- (NSArray<NSString *> *)gusing_dockpager_bundleIDs {
    id value = [self gusing_dockpager_valueForKey:@"apps" defaultValue:@[]];
    NSMutableArray<NSString *> *result = [NSMutableArray array];
    if ([value isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)value) {
            if ([item isKindOfClass:[NSString class]] && [(NSString *)item length] > 0) {
                [result addObject:item];
            }
        }
    } else if ([value isKindOfClass:[NSString class]]) {
        // 兼容手动输入：按换行、逗号、制表符或空格分隔。
        NSCharacterSet *separators = [NSCharacterSet characterSetWithCharactersInString:@",\n\r\t "];
        for (NSString *item in [(NSString *)value componentsSeparatedByCharactersInSet:separators]) {
            if (item.length > 0) [result addObject:item];
        }
    }
    return result;
}

- (NSUInteger)gusing_dockpager_perPage {
    id value = [self gusing_dockpager_valueForKey:@"perPage" defaultValue:@(0)];
    if (![value isKindOfClass:[NSNumber class]]) return 0;
    NSInteger number = [value integerValue];
    return (number > 0 && number <= 8) ? (NSUInteger)number : 0;
}

- (BOOL)gusing_dockpager_showsPageDots {
    id value = [self gusing_dockpager_valueForKey:@"showDots" defaultValue:@(YES)];
    return [value isKindOfClass:[NSNumber class]] ? [value boolValue] : YES;
}

// 原生 Dock 模式：现在**恒为开**。
//
// 1.3.6 起自绘那条路彻底停用：用户要的是「真 App 图标」——
// 只有系统自己的 SBDockIconListView 才能给出长按菜单、文件夹、拖进拖出、
// 以及其它插件挂在图标上的功能。自绘无论怎么修都拿不到这些。
// 这里直接返回 YES，老配置里残留的 nativeDock=0 也不会再把用户带回贴图模式。
- (BOOL)gusing_dockpager_nativeDockMode {
    return YES;
}

// Dock 图标大小：0.80 ~ 1.20，默认 1.0（跟系统原生一样大）。
// 这是「图标本身」的缩放，和「一屏几个」是两件事：个数决定排布，这里决定图标画多大。
- (BOOL)gusing_dockpager_paging {
    // 多页 Dock 是本插件的核心行为：未配置时默认开启。
    // 用户要关闭时仍可在面板显式关闭；旧版本的默认 NO 会导致超过一页后
    // 系统按普通网格落成第二排，而且手势根本不会挂上。
    id value = [self gusing_dockpager_valueForKey:@"paging" defaultValue:@(YES)];
    return [value isKindOfClass:[NSNumber class]] ? [value boolValue] : YES;
}

- (CGFloat)gusing_dockpager_iconScale {
    id value = [self gusing_dockpager_valueForKey:@"iconScale" defaultValue:@(1.0)];
    CGFloat scale = [value isKindOfClass:[NSNumber class]] ? [value doubleValue] : 1.0;
    if (scale < 0.8) scale = 0.8;
    if (scale > 1.2) scale = 1.2;
    return scale;
}

static NSArray<NSString *> *gusing_dockpager_stringArray(id value) {    NSMutableArray<NSString *> *result = [NSMutableArray array];
    if (![value isKindOfClass:[NSArray class]]) return result;
    for (id item in (NSArray *)value) {
        if ([item isKindOfClass:[NSString class]] && [(NSString *)item length] > 0
            && ![result containsObject:item]) {
            [result addObject:item];
        }
    }
    return result;
}

- (NSArray<NSDictionary *> *)gusing_dockpager_items {
    NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
    id raw = self.snapshot[@"items"];

    if ([raw isKindOfClass:[NSArray class]]) {
        for (id entry in (NSArray *)raw) {
            if (![entry isKindOfClass:[NSDictionary class]]) continue;
            id kindValue = entry[@"kind"];
            NSString *kind = [kindValue isKindOfClass:[NSString class]] ? kindValue : @"app";
            id identValue = entry[@"id"];
            NSString *identifier = [identValue isKindOfClass:[NSString class]] ? identValue : nil;
            if (identifier.length == 0) continue;

            if ([kind isEqualToString:@"folder"]) {
                NSArray<NSString *> *stored = gusing_dockpager_stringArray(entry[@"apps"]);
                NSArray<NSString *> *live = gusing_dockpager_folderApps(identifier);
                NSArray<NSString *> *apps = live.count > 0 ? live : stored;
                if (apps.count == 0) continue;   // 解析不到就整条跳过，Dock 上不出现空壳

                NSString *name = gusing_dockpager_folderName(identifier);
                if (name.length == 0) {
                    id nameValue = entry[@"name"];
                    name = [nameValue isKindOfClass:[NSString class]] && [nameValue length] > 0
                         ? nameValue : @"文件夹";
                }
                [items addObject:@{@"kind": @"folder", @"id": identifier, @"name": name, @"apps": apps}];
            } else {
                [items addObject:@{@"kind": @"app", @"id": identifier, @"apps": @[identifier]}];
            }
        }
        return items;
    }

    // 兼容老配置：只有一个 apps 列表。
    for (NSString *bundleID in [self gusing_dockpager_bundleIDs]) {
        [items addObject:@{@"kind": @"app", @"id": bundleID, @"apps": @[bundleID]}];
    }
    return items;
}

- (NSArray<NSString *> *)gusing_dockpager_allBundleIDs {
    NSMutableArray<NSString *> *identifiers = [NSMutableArray array];
    for (NSDictionary *item in [self gusing_dockpager_items]) {
        for (NSString *bundleID in item[@"apps"]) {
            if (![identifiers containsObject:bundleID]) [identifiers addObject:bundleID];
        }
    }
    return identifiers;
}

- (BOOL)gusing_dockpager_hasFolderItems {
    id raw = self.snapshot[@"items"];
    if (![raw isKindOfClass:[NSArray class]]) return NO;
    for (id entry in (NSArray *)raw) {
        if (![entry isKindOfClass:[NSDictionary class]]) continue;
        id kind = entry[@"kind"];
        if ([kind isKindOfClass:[NSString class]] && [kind isEqualToString:@"folder"]) return YES;
    }
    return NO;
}

// 原始 items（不做文件夹内容解析），用于在保留现有顺序的前提下追加。
- (NSArray<NSDictionary *> *)gusing_dockpager_rawItems {
    return GP_rawItemsFrom(self.snapshot);
}

// 写操作一律以「盘上最新的那一份」为基准。
//
// 反例：移出失败要把条目写回去时，如果拿的是内存快照，而此时配置通知还没被处理，
// 快照里那条还在 —— 去重判断就会把写回当成「重复」直接返回 NO，条目从此消失，
// Dock 上看不见它、桌面也还没搬回去。这类「删了就没写回去」的坑必须从根上避开。
- (NSArray<NSDictionary *> *)gusing_dockpager_freshRawItems {
    return GP_rawItemsFrom(gusing_dockpager_readPreferences());
}

// 写回 items，并同步老字段 apps（只放单 App 条目），保证降级到旧代码时也能用。
- (BOOL)gusing_dockpager_writeRawItems:(NSArray<NSDictionary *> *)items {
    NSMutableArray *appIDs = [NSMutableArray array];
    for (NSDictionary *item in items) {
        id itemKind = item[@"kind"];
        id itemID = item[@"id"];
        BOOL isApp = ![itemKind isKindOfClass:[NSString class]] || [itemKind isEqualToString:@"app"];
        if (isApp && [itemID isKindOfClass:[NSString class]] && ![appIDs containsObject:itemID]) {
            [appIDs addObject:itemID];
        }
    }
    NSError *error = nil;
    if (!gusing_dockpager_writePreference(@"items", items, &error)) return NO;
    gusing_dockpager_writePreference(@"apps", appIDs, NULL);
    return YES;
}

- (BOOL)gusing_dockpager_appendItemOfKind:(NSString *)kind
                               identifier:(NSString *)identifier
                                     name:(NSString *)name
                                     apps:(NSArray<NSString *> *)apps {
    return [self gusing_dockpager_appendItemOfKind:kind
                                        identifier:identifier
                                              name:name
                                              apps:apps
                                            origin:nil];
}

- (BOOL)gusing_dockpager_appendItemOfKind:(NSString *)kind
                               identifier:(NSString *)identifier
                                     name:(NSString *)name
                                     apps:(NSArray<NSString *> *)apps
                                   origin:(NSDictionary *)origin {
    if (identifier.length == 0) return NO;
    NSString *safeKind = ([kind isKindOfClass:[NSString class]] && kind.length > 0) ? kind : @"app";

    // 以盘上最新的一份为基准：内存快照可能还没被配置通知刷新，
    // 用旧快照去去重会误判「已存在」，把该加的条目挡掉。
    NSMutableArray *items = [[self gusing_dockpager_freshRawItems] mutableCopy];
    for (NSDictionary *entry in items) {
        id existing = entry[@"id"];
        if ([existing isKindOfClass:[NSString class]] && [existing isEqualToString:identifier]) return NO;
    }

    NSMutableDictionary *entry = [NSMutableDictionary dictionary];
    entry[@"kind"] = safeKind;
    entry[@"id"] = identifier;
    // 记住它原来在桌面哪一页第几个：移出时优先放回原位。
    if ([origin isKindOfClass:[NSDictionary class]] && origin.count > 0) {
        entry[@"origin"] = origin;
    }
    if ([safeKind isEqualToString:@"folder"]) {
        if (name.length > 0) entry[@"name"] = name;
        if (apps.count > 0) entry[@"apps"] = apps;
    }
    [items addObject:entry];
    return [self gusing_dockpager_writeRawItems:items];
}

// 拖进 Dock 时记下的「原来在第几页第几个」，移出时用来回原位。
- (NSDictionary *)gusing_dockpager_originForIdentifier:(NSString *)identifier {
    if (identifier.length == 0) return nil;
    for (NSDictionary *entry in [self gusing_dockpager_rawItems]) {
        id existing = entry[@"id"];
        if (![existing isKindOfClass:[NSString class]] || ![existing isEqualToString:identifier]) continue;
        id origin = entry[@"origin"];
        if ([origin isKindOfClass:[NSDictionary class]]) return origin;
    }
    return nil;
}

// 读回某条完整条目（kind / name / apps）。移出失败要把条目写回去时用。
- (NSDictionary *)gusing_dockpager_itemForIdentifier:(NSString *)identifier {
    if (identifier.length == 0) return nil;
    for (NSDictionary *entry in [self gusing_dockpager_rawItems]) {
        id existing = entry[@"id"];
        if ([existing isKindOfClass:[NSString class]] && [existing isEqualToString:identifier]) {
            return entry;
        }
    }
    return nil;
}

- (NSInteger)gusing_dockpager_indexOfIdentifier:(NSString *)identifier {
    if (identifier.length == 0) return NSNotFound;
    NSArray<NSDictionary *> *items = [self gusing_dockpager_freshRawItems];
    for (NSUInteger i = 0; i < items.count; i++) {
        id existing = items[i][@"id"];
        if ([existing isKindOfClass:[NSString class]] && [existing isEqualToString:identifier]) {
            return (NSInteger)i;
        }
    }
    return NSNotFound;
}

- (BOOL)gusing_dockpager_reinsertItem:(NSDictionary *)item atIndex:(NSInteger)index {
    id identifier = item[@"id"];
    if (![item isKindOfClass:[NSDictionary class]] || ![identifier isKindOfClass:[NSString class]]
        || [identifier length] == 0) {
        return NO;
    }

    NSMutableArray *items = [NSMutableArray array];
    for (NSDictionary *entry in [self gusing_dockpager_freshRawItems]) {
        id existing = entry[@"id"];
        if ([existing isKindOfClass:[NSString class]] && [existing isEqualToString:identifier]) continue;
        [items addObject:entry];
    }
    NSUInteger at = (index == NSNotFound || index < 0) ? items.count : MIN((NSUInteger)index, items.count);
    [items insertObject:item atIndex:at];
    return [self gusing_dockpager_writeRawItems:items];
}

// 长按「从 Dock 移出」：只改配置，桌面上的图标一个都不动。
- (BOOL)gusing_dockpager_removeItemWithIdentifier:(NSString *)identifier {
    if (identifier.length == 0) return NO;

    NSMutableArray *items = [NSMutableArray array];
    BOOL found = NO;

    for (NSDictionary *entry in [self gusing_dockpager_freshRawItems]) {
        id existing = entry[@"id"];
        if ([existing isKindOfClass:[NSString class]] && [existing isEqualToString:identifier]) {
            found = YES;
            continue;
        }
        [items addObject:entry];
    }
    if (!found) return NO;

    return [self gusing_dockpager_writeRawItems:items];
}

// Dock 内拖动换位：按给定顺序整体重排。
//
// 传进来的是「显示出来的 id 顺序」，它和盘上的 items 未必一一对应
//（解析不出内容的文件夹条目会被显示层跳过），所以这里按 id 逐个挑，
// 挑不到的 id 直接忽略，顺序里没出现的条目按原相对顺序接在末尾 —— 不丢条目。
- (BOOL)gusing_dockpager_reorderItemsWithIdentifiers:(NSArray<NSString *> *)identifiers {
    if (![identifiers isKindOfClass:[NSArray class]] || identifiers.count == 0) return NO;

    NSArray<NSDictionary *> *raw = [self gusing_dockpager_freshRawItems];
    NSMutableDictionary<NSString *, NSDictionary *> *byIdentifier = [NSMutableDictionary dictionary];
    for (NSDictionary *entry in raw) {
        id identifier = entry[@"id"];
        if ([identifier isKindOfClass:[NSString class]] && [identifier length] > 0 && !byIdentifier[identifier]) {
            byIdentifier[identifier] = entry;
        }
    }

    NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
    NSMutableSet<NSString *> *used = [NSMutableSet set];
    for (id identifier in identifiers) {
        if (![identifier isKindOfClass:[NSString class]] || [identifier length] == 0) continue;
        if ([used containsObject:identifier]) continue;
        NSDictionary *entry = byIdentifier[identifier];
        if (!entry) continue;
        [items addObject:entry];
        [used addObject:identifier];
    }
    if (items.count == 0) return NO;

    // 保留没出现在顺序里的条目（显示层跳过的悬挂条目），不静默丢数据。
    for (NSDictionary *entry in raw) {
        id identifier = entry[@"id"];
        if ([identifier isKindOfClass:[NSString class]] && [used containsObject:identifier]) continue;
        [items addObject:entry];
    }

    if ([items isEqualToArray:raw]) return NO;
    return [self gusing_dockpager_writeRawItems:items];
}

// 换 id：保留条目原来的顺序、名字、apps 和 origin，只改 id 字段。
- (BOOL)gusing_dockpager_replaceItemIdentifier:(NSString *)oldID
                                withIdentifier:(NSString *)newID {
    if (oldID.length == 0 || newID.length == 0) return NO;
    if ([oldID isEqualToString:newID]) return NO;

    NSArray<NSDictionary *> *raw = [self gusing_dockpager_freshRawItems];
    for (NSDictionary *entry in raw) {
        id existing = entry[@"id"];
        if ([existing isKindOfClass:[NSString class]] && [existing isEqualToString:newID]) {
            return NO;   // 新 id 已经有条目，说明迁移过了
        }
    }

    NSMutableArray *items = [NSMutableArray array];
    BOOL found = NO;
    for (NSDictionary *entry in raw) {
        id existing = entry[@"id"];
        if ([existing isKindOfClass:[NSString class]] && [existing isEqualToString:oldID]) {
            NSMutableDictionary *copy = [entry mutableCopy];
            copy[@"id"] = newID;
            [items addObject:copy];
            found = YES;
            continue;
        }
        [items addObject:entry];
    }
    if (!found) return NO;

    return [self gusing_dockpager_writeRawItems:items];
}

- (void)dealloc {
    CFNotificationCenterRemoveEveryObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                            (__bridge const void *)self);
}

@end
