#import <UIKit/UIKit.h>
#import <SpringBoard/SBIconListView.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import "GUsingDockPagerConfig.h"
#import "GUsingDockPagerPrivate.h"
#import "GUsingDockPagerPreferences.h"
#import "GUsingDockPagerStripView.h"
#import "GUsingDockPagerIconProvider.h"
#import "GUsingDockPagerFolders.h"
#import "GUsingDockPagerIconMover.h"
#import "GUsingDockPagerNativeIcon.h"
#import "GUsingDockPagerNativeDock.h"
#import "GUsingDockPagerIconState.h"
#import "GUsingDockPagerLog.h"

static char kGUsingDockPagerStripKey;   // 只在 SBDockView 上挂一个分页条实例
static char kGUsingDockPagerHidListKey; // 记录我们是否隐藏过原生图标列表
static char kGUsingDockPagerHidViewKey; // 打在「被我们藏起来」的那一个列表上，恢复时按它找
static __weak UIView *gusing_dockpager_lastDockView;
static __weak UIView *gusing_dockpager_hiddenListView;
static BOOL gusing_dockpager_installing = NO;   // 防重入：布局级联期间不嵌套改视图
static BOOL gusing_dockpager_scheduled = NO;    // 合并同一个 runloop 内的多次请求
static BOOL gusing_dockpager_prefetching = NO;  // 后台预取进行中
static BOOL gusing_dockpager_foldersRequested = NO;  // 桌面文件夹读取请求已发出
static NSString *gusing_dockpager_lastLoggedState;
static NSString *gusing_dockpager_lastPreferencesStamp;   // 配置文件指纹，用来做轮询兜底

// 最近一次被「拖起来」的桌面图标。
// UIDropSession.items 里的 localObject 在部分系统版本上不是 SBIcon，
// 所以在图标被拖起来的那一刻先记一笔，落点时用它兜底 —— 这是拖入能不能成功的关键。
static id gusing_dockpager_draggedIcon = nil;
static NSTimeInterval gusing_dockpager_draggedIconStamp = 0;

static id gusing_dockpager_recentDraggedIcon(void) {
    if (!gusing_dockpager_draggedIcon) return nil;
    NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
    if (now - gusing_dockpager_draggedIconStamp > 20.0) {   // 太久了，多半是上一次拖动的残留
        gusing_dockpager_draggedIcon = nil;
        return nil;
    }
    return gusing_dockpager_draggedIcon;
}

static void gusing_dockpager_schedule(UIView *dockView);

// 桌面文件夹只读一次模型；读取期间 Dock 保持当前状态，就绪后再接管。
static void gusing_dockpager_requestFoldersForce(BOOL force) {
    if (gusing_dockpager_foldersRequested && !force) return;
    gusing_dockpager_foldersRequested = YES;
    gusing_dockpager_log(@"[DockPager] 读取桌面文件夹…");
    gusing_dockpager_refreshFolders(^{
        gusing_dockpager_foldersRequested = NO;
        gusing_dockpager_schedule(gusing_dockpager_lastDockView);
    });
}

static void gusing_dockpager_requestFolders(void) {
    gusing_dockpager_requestFoldersForce(NO);
}

// 设置面板点「立即重新读取」时发来的跨进程请求。
static void gusing_dockpager_refreshFoldersNotification(CFNotificationCenterRef center, void *observer,
                                                         CFStringRef name, const void *object,
                                                         CFDictionaryRef info) {
    dispatch_async(dispatch_get_main_queue(), ^{
        gusing_dockpager_log(@"[DockPager] 收到面板刷新请求");
        gusing_dockpager_requestFoldersForce(YES);
    });
}

// 桌面文件夹内容会变（增删 App、改名），隔一段时间在后台重读一次，
// 读的是内存模型、不阻塞主线程，所以 Dock 不会被打断。
static void gusing_dockpager_maybeRefreshFolders(void) {
    static NSTimeInterval lastRefresh = 0;
    NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
    if (lastRefresh > 0 && now - lastRefresh < 120.0) return;
    lastRefresh = now;
    gusing_dockpager_requestFolders();
}

// 1.2.10 及更早版本拿「显示名(+#序号)」当文件夹 id。桌面上有好几个都叫「文件夹」的
// 文件夹时，枚举顺序一变 id 就指向别人 —— 拖 A 进 Dock，显示的却是 B 的内容；
// 更糟的是同名 id 还会被判成「已存在」，于是根本加不进去。
//
// 这里把老 id 迁移成 SBFolder 的 uniqueIdentifier。迁移只认「成员 App 集合完全一致」，
// 唯一命中才改；对不上就原样留着（用户移出再拖一次即可），绝不乱猜。
static void gusing_dockpager_migrateFolderIdentifiers(void) {
    static BOOL done = NO;
    if (done || !gusing_dockpager_foldersLoaded()) return;
    done = YES;

    @try {
        GUsingDockPagerConfig *cfg = [GUsingDockPagerConfig gusing_dockpager_shared];
        NSMutableArray<NSString *> *changed = [NSMutableArray array];

        for (NSDictionary *item in [cfg gusing_dockpager_items]) {
            if (![item[@"kind"] isEqualToString:@"folder"]) continue;
            NSString *oldID = item[@"id"];
            if (![oldID isKindOfClass:[NSString class]] || oldID.length == 0) continue;

            NSArray *apps = [item[@"apps"] isKindOfClass:[NSArray class]] ? item[@"apps"] : nil;
            id name = item[@"name"];
            NSString *newID = gusing_dockpager_resolveFolderIdentity(oldID,
                                                                    [name isKindOfClass:[NSString class]] ? name : nil,
                                                                    apps);
            if (newID.length == 0 || [newID isEqualToString:oldID]) continue;

            if ([cfg gusing_dockpager_replaceItemIdentifier:oldID withIdentifier:newID]) {
                [changed addObject:[NSString stringWithFormat:@"%@ → %@", oldID, newID]];
            }
        }

        if (changed.count > 0) {
            [cfg gusing_dockpager_reload];
            gusing_dockpager_log(@"[DockPager] 文件夹 id 迁移到唯一标识：%@",
                                 [changed componentsJoinedByString:@", "]);
        }
    } @catch (NSException *exception) {
        gusing_dockpager_log(@"[DockPager] 迁移文件夹 id 异常 %@: %@", exception.name, exception.reason);
    }
}

// 安全模式：**带冷却时间**，不再是永久开关。
//
// 1.4.1 及以前这里是一个 BOOL，一旦被置 YES 就整个 SpringBoard 生命周期都不接管 Dock。
// 后果非常隐蔽，也正好是用户这次撞上的：
//   · 装包 / 调试期间连着注销几次，启动循环保护误判 → safeMode = YES；
//   · 之后每次「立即应用」都在 applyNow 开头静默 return（logState 只打一次）；
//   · Dock 一直是原生 4 个，dockRequests 永远没人消费，
//     但设置面板把未消费的请求当「已生效」显示 → 「显示已添加，Dock 里没有」。
// 现在改成「冷却到某个时刻」，到点自动恢复；用户主动改设置时还会立刻解除。
static NSTimeInterval gusing_dockpager_safeModeUntil = 0;
static NSTimeInterval gusing_dockpager_installingSince = 0;

static BOOL gusing_dockpager_inSafeMode(void) {
    if (gusing_dockpager_safeModeUntil <= 0) return NO;
    if ([[NSProcessInfo processInfo] systemUptime] < gusing_dockpager_safeModeUntil) return YES;
    gusing_dockpager_safeModeUntil = 0;   // 冷却结束，自动恢复接管
    return NO;
}

static void gusing_dockpager_enterSafeMode(NSTimeInterval seconds) {
    gusing_dockpager_safeModeUntil = [[NSProcessInfo processInfo] systemUptime] + seconds;
}

static void gusing_dockpager_clearSafeMode(void) {
    gusing_dockpager_safeModeUntil = 0;
}

// 启动循环保护：180 秒内连续启动 3 次，判定上一次把 SpringBoard 弄挂了，
// 本次完全不接管 Dock，保证系统能正常进桌面。
static void gusing_dockpager_checkBootLoop(void) {
    @try {
        NSString *path = @"/var/mobile/Library/Logs/DockPager.boots";
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        // 真正的崩溃循环是几秒一次；手动注销/装包测试往往也连着来几次。
        // 窗口缩到 60 秒，阈值 3 次，只用来兜「无限重启」这种最坏情况。
        const NSTimeInterval window = 60.0;
        NSMutableArray<NSNumber *> *stamps = [NSMutableArray array];
        id saved = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:path] ?: [NSData data]
                                                   options:0 error:NULL];
        if ([saved isKindOfClass:[NSArray class]]) {
            for (id item in (NSArray *)saved) {
                if ([item isKindOfClass:[NSNumber class]] && now - [item doubleValue] < window) {
                    [stamps addObject:item];
                }
            }
        }
        [stamps addObject:@(now)];
        // 真正的崩溃循环是「几秒一次、连续不断」；手动注销/装包测试虽然也连着来，
        // 但间隔通常十几秒以上。所以除了次数，还要求首尾跨度足够短才算。
        NSTimeInterval span = stamps.count >= 3
            ? now - [[stamps objectAtIndex:stamps.count - 3] doubleValue] : 0;
        if (stamps.count >= 3 && span < 20.0) {
            // 只暂停 2 分钟，别把「本次不接管」变成「以后都不接管」。
            gusing_dockpager_enterSafeMode(120.0);
            [stamps removeAllObjects];   // 清空计数：下次正常启动自动恢复
            gusing_dockpager_log(@"[DockPager] 20 秒内连续启动 3 次，暂停接管 Dock 2 分钟（会自动恢复）");
        }
        NSData *data = [NSJSONSerialization dataWithJSONObject:stamps options:0 error:NULL];
        [data writeToFile:path atomically:YES];
    } @catch (__unused NSException *exception) {
    }
}

static id gusing_dockpager_send(id target, NSString *selectorName) {
    SEL sel = NSSelectorFromString(selectorName);
    if (!target || ![target respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(target, sel);
}

// iconListView 的 getter 名在各系统版本略有差异，最后退化到按类名递归查找。
static UIView *gusing_dockpager_findIconListView(UIView *root) {
    if (!root) return nil;
    for (NSString *name in @[@"iconListView", @"_iconListView", @"dockListView"]) {
        id candidate = gusing_dockpager_send(root, name);
        if ([candidate isKindOfClass:[UIView class]]) return candidate;
    }
    for (UIView *subview in root.subviews) {
        if ([NSStringFromClass([subview class]) containsString:@"IconListView"]) return subview;
        UIView *found = gusing_dockpager_findIconListView(subview);
        if (found) return found;
    }
    return nil;
}

// 首次接管时，先把系统 Dock 上现有的那几个图标搬进配置。
// 否则装完插件 Dock 会突然变成空的，用户第一眼看到的就是「东西全没了」。
// 之后的所有内容都由用户自己拖进来 / 长按移出，这里只做一次。
static NSArray<NSDictionary *> *gusing_dockpager_nativeDockItems(void) {
    NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
    @try {
        Class controllerClass = NSClassFromString(@"SBIconController");
        id controller = gusing_dockpager_send((id)controllerClass, @"sharedInstance");
        id rootFolder = gusing_dockpager_send(controller, @"rootFolder");
        id dock = gusing_dockpager_send(rootFolder, @"dock");
        id icons = gusing_dockpager_send(dock, @"icons");
        if (![icons isKindOfClass:[NSArray class]]) return items;

        for (id icon in (NSArray *)icons) {
            // 文件夹图标不算：它的标识不是 bundle id，交给用户自己拖进来。
            if ([NSStringFromClass([icon class]) containsString:@"FolderIcon"]) continue;
            NSString *bundleID = gusing_dockpager_send(icon, @"applicationBundleIdentifier");
            if (![bundleID isKindOfClass:[NSString class]] || bundleID.length == 0) {
                bundleID = gusing_dockpager_send(icon, @"leafIdentifier");
            }
            if (![bundleID isKindOfClass:[NSString class]] || ![bundleID containsString:@"."]) continue;
            BOOL duplicated = NO;
            for (NSDictionary *existing in items) {
                if ([existing[@"id"] isEqualToString:bundleID]) { duplicated = YES; break; }
            }
            if (!duplicated) [items addObject:@{@"kind": @"app", @"id": bundleID}];
        }
    } @catch (__unused NSException *exception) {
    }
    return items;
}

static void gusing_dockpager_seedIfNeeded(void) {
    @try {
        NSDictionary *prefs = gusing_dockpager_readPreferences();
        if ([prefs[@"seeded"] respondsToSelector:@selector(boolValue)] && [prefs[@"seeded"] boolValue]) return;

        NSArray<NSDictionary *> *current = prefs[@"items"];
        BOOL hadItems = [current isKindOfClass:[NSArray class]] && current.count > 0;
        if (hadItems) {
            // 老版本升级上来的：Dock 内容已经在配置里了，只补个标记，别重复搬。
            gusing_dockpager_writePreference(@"seeded", @(YES), NULL);
            return;
        }

        NSArray<NSDictionary *> *items = gusing_dockpager_nativeDockItems();
        if (items.count == 0) {
            // 图标模型可能还没就绪（刚开机），这次不写标记，下次再试。
            gusing_dockpager_log(@"[DockPager] 暂时读不到系统 Dock 图标，稍后再试");
            return;
        }

        NSMutableArray<NSString *> *appIDs = [NSMutableArray array];
        for (NSDictionary *item in items) [appIDs addObject:item[@"id"]];
        gusing_dockpager_writePreference(@"items", items, NULL);
        gusing_dockpager_writePreference(@"apps", appIDs, NULL);
        // 只搬这一次：用户之后把 Dock 清空了，也不会被重新塞回去。
        gusing_dockpager_writePreference(@"seeded", @(YES), NULL);
        gusing_dockpager_log(@"[DockPager] 首次接管：把系统 Dock 上的 %lu 个图标搬进插件配置",
                             (unsigned long)items.count);
    } @catch (__unused NSException *exception) {
    }
}

// 早期版本（1.2.1/1.2.2）真的把图标搬进了 Dock 的列表模型，而自绘 Dock 又不显示它，
// 于是有一批 App 卡在「Dock 里、但看不见；桌面上也没有」的中间状态，
// 用户只能去 App 资源库里重新拖回桌面。这里在启动后补救一次：
// 凡是「在 Dock 模型里、不在任何桌面页、也不在当前 Dock 配置里」的，一律搬回桌面。
// 读不到模型（刚开机）就下次再试。
static void gusing_dockpager_rescueStrandedIcons(void) {
    static BOOL done = NO;
    if (done) return;
    @try {
        // 现在 Dock 容量由 IconState 的启动一致性钩子在系统检查前放宽，
        // 这里绝不能再按「当前 getter 读到 4」把多出的图标搬回桌面。
        // 启动早期 getter 读到原生 4 是正常的；旧代码正是在注销后把第 5 个
        // 及以上全部搬走，表现为「注销后 Dock 里的图标全回桌面」。

        // 1.4.1 起 Dock 内容只认图标模型，所以「孤儿」的判定也以模型为准：
        // 模型里有的都留着。以前用配置判 —— 配置是异步镜像来的，那一刻往往还没更新，
        // 于是刚拖进 Dock 的图标会被当成孤儿搬回桌面，用户看到的就是「拖不进去」。
        NSArray<NSString *> *keep = gusing_dockpager_dockModelBundleIDs() ?: @[];
        NSUInteger rescued = gusing_dockpager_rescueOrphansFromDock(keep);
        if (rescued > 0) {
            done = YES;
            gusing_dockpager_log(@"[DockPager] 已把 %lu 个搁浅在 Dock 里的图标放回桌面",
                                 (unsigned long)rescued);
        }
        // 压回桌面 / 救回来的图标还需要再走一遍「从主屏幕移除」，
        // 否则它们会直接显示在桌面上（配置里明明写着在 Dock）。
        if (done && gusing_dockpager_lastDockView) {
            gusing_dockpager_schedule(gusing_dockpager_lastDockView);
        }
    } @catch (__unused NSException *exception) {
    }
}

// 总开关是新加回来的。老版本里可能残留 enabled = NO（当时面板上没有开关可改），
// 升级上来会表现成「装上没反应」。这里一次性把它打开，之后由用户自己控制。
static void gusing_dockpager_migrateEnableSwitchIfNeeded(void) {
    @try {
        NSDictionary *prefs = gusing_dockpager_readPreferences();
        id migrated = prefs[@"switchMigrated"];
        if ([migrated respondsToSelector:@selector(boolValue)] && [migrated boolValue]) return;
        gusing_dockpager_writePreference(@"enabled", @(YES), NULL);
        gusing_dockpager_writePreference(@"switchMigrated", @(YES), NULL);
        gusing_dockpager_log(@"[DockPager] 已把总开关迁移为「开」");
    } @catch (__unused NSException *exception) {
    }
}

// 1.3.4：原生 Dock 成为唯一推荐路径。
//
// 自绘那条路（用我们自己的图标条 + 遮住系统列表）在用户那儿是明确的失败：
// 「不是原生的 App」「无法呼出其他插件的功能」「拖不进去也拖不出来」。
// 老配置里 nativeDock 可能被早期版本或排查过程写成了 0，升级上来会继续跑自绘，
// 看起来就是「还是假图标」。这里一次性把它改成开，用户之后仍可在设置里关。
static void gusing_dockpager_migrateToNativeDockIfNeeded(void) {
    @try {
        NSDictionary *prefs = gusing_dockpager_readPreferences();
        id migrated = prefs[@"nativeModeMigrated"];
        if ([migrated respondsToSelector:@selector(boolValue)] && [migrated boolValue]) return;
        gusing_dockpager_writePreference(@"nativeDock", @(YES), NULL);
        gusing_dockpager_writePreference(@"nativeModeMigrated", @(YES), NULL);
        gusing_dockpager_log(@"[DockPager] 已切换到原生 Dock 模式（设置里可改）");
    } @catch (__unused NSException *exception) {
    }
}

// 1.2.4 起，Dock 内容只靠「从桌面拖进来 / 长按移出」，不再保留历史累积的清单。
// 所以升级后做一次性重置：配置里的 items 直接换成系统 Dock 现在这几个图标
// （iPhone 上就是最初的那 4 个），用户再一个个手动拖进来。
// 只做一次：写 nativeDockReset 标记，之后清空 Dock 也不会被自动塞回去。
static void gusing_dockpager_resetToNativeDockIfNeeded(void) {
    @try {
        NSDictionary *prefs = gusing_dockpager_readPreferences();
        id done = prefs[@"nativeDockReset"];
        if ([done respondsToSelector:@selector(boolValue)] && [done boolValue]) return;

        NSArray<NSDictionary *> *native = gusing_dockpager_nativeDockItems();
        if (native.count == 0) {
            // 图标模型还没就绪（刚开机）：这次不写标记，下次启动再试。
            gusing_dockpager_log(@"[DockPager] 重置 Dock：暂时读不到系统 Dock 图标，稍后再试");
            return;
        }

        // Dock 在 iPhone 上一屏就是 4 个；多出来的（早期版本试过真搬移，可能塞进去过）
        // 一并丢掉，只保留最左边那 4 个，跟「初始状态」一致。
        NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
        NSMutableArray<NSString *> *appIDs = [NSMutableArray array];
        for (NSDictionary *item in native) {
            if (items.count >= 4) break;
            [items addObject:item];
            [appIDs addObject:item[@"id"]];
        }

        gusing_dockpager_writePreference(@"items", items, NULL);
        gusing_dockpager_writePreference(@"apps", appIDs, NULL);
        gusing_dockpager_writePreference(@"seeded", @(YES), NULL);
        gusing_dockpager_writePreference(@"nativeDockReset", @(YES), NULL);
        gusing_dockpager_log(@"[DockPager] 已把 Dock 重置为系统初始的 %lu 个图标（其余请手动拖入）",
                             (unsigned long)items.count);
    } @catch (__unused NSException *exception) {
    }
}

// 用原生 Dock 图标的实际尺寸与间距，避免不同机型上排布对不齐。
static void gusing_dockpager_metrics(UIView *listView, CGSize *iconSize, CGFloat *step, NSUInteger *capacity) {    *iconSize = CGSizeMake(60, 60);
    *step = 87.0;
    *capacity = 4;

    NSArray *iconViews = nil;
    id value = gusing_dockpager_send(listView, @"iconViews");
    if ([value isKindOfClass:[NSArray class]]) iconViews = value;

    if (iconViews.count > 0) {
        UIView *first = iconViews.firstObject;
        if ([first isKindOfClass:[UIView class]]) {
            CGSize size = first.bounds.size;
            if (size.width > 10.0 && size.height > 10.0) *iconSize = size;
            if (iconViews.count > 1) {
                UIView *second = iconViews[1];
                if ([second isKindOfClass:[UIView class]]) {
                    CGFloat distance = CGRectGetMidX(second.frame) - CGRectGetMidX(first.frame);
                    if (distance > size.width) *step = distance;
                }
            } else {
                *step = size.width * 1.45;
            }
        }
    }

    CGFloat usableWidth = CGRectGetWidth(listView.bounds);
    if (usableWidth > (*iconSize).width && *step > (*iconSize).width) {
        NSUInteger fitting = (NSUInteger)floor((usableWidth - (*iconSize).width) / *step) + 1;
        *capacity = MAX((NSUInteger)1, MIN(fitting, (NSUInteger)8));
    }
}

// 按用户选定的「一屏显示几个」反算图标尺寸和间距，让 N 个图标**均匀铺满** Dock 的可用宽度。
// 这是原生 Dock / 桌面网格的排法：把 N 个图标等分整条宽度，首尾留同样的边，
// 因此 4 个时的列位置和上面桌面网格的 4 列基本对齐，也不会有第 5 个从边上露出来。
// 图标本身不放大：N 小的时候保持原生尺寸，只是间距拉开；N 大到放不下时才等比缩小。
static void gusing_dockpager_fitMetrics(CGSize *iconSize, CGFloat *step,
                                        NSUInteger perPage, CGFloat usableWidth, CGFloat scale) {
    if (perPage < 2 || usableWidth <= 1.0) return;

    CGFloat nativeIcon = (*iconSize).width;
    CGFloat nativeHeight = (*iconSize).height;
    if (nativeIcon <= 1.0) return;

    if (scale < 0.7) scale = 0.7;
    if (scale > 1.2) scale = 1.2;

    // 原生 Dock 的「间距 / 图标宽度」，只用来判断图标要不要缩小。
    CGFloat gapRatio = (*step > nativeIcon) ? (*step / nativeIcon - 1.0) : 0.233;
    if (gapRatio < 0.12) gapRatio = 0.12;
    if (gapRatio > 0.45) gapRatio = 0.45;

    // 左右各留一点边距，别让图标贴到 Dock 的圆角上。
    CGFloat inset = 12.0;
    CGFloat available = usableWidth - inset * 2.0;
    if (available <= nativeIcon) return;

    // 0) 最重要的一条：**先用原生的图标大小和原生间距排**。
    //    4 个图标在原生 Dock 里不是「摊满整排」，而是图标还是 60pt、间距还是 87pt，
    //    整块居中放着，两侧留白更宽。以前这里一律按宽度均分，4 个就会被拉成
    //    「图标 80 + 间距 100」，和原生完全两个样子，所以先判断放不放得下。
    //    只有 6 个这种原生排不下的情况，才退到下面按宽度缩。
    CGFloat scaledIcon = floor(nativeIcon * scale);
    CGFloat scaledStep = floor((*step) * scale);
    if (scaledIcon < 24.0) scaledIcon = 24.0;
    if (scaledStep < scaledIcon * 1.05) scaledStep = floor(scaledIcon * 1.05);
    CGFloat scaledContent = scaledIcon + (CGFloat)(perPage - 1) * scaledStep;
    if (scaledContent <= available) {
        CGFloat ratio = scaledIcon / nativeIcon;
        *iconSize = CGSizeMake(scaledIcon, floor(nativeHeight * ratio));
        *step = scaledStep;
        return;
    }

    // 1) 原生排不下（比如 6 个）：按「刚好放下 N 个」重新算图标尺寸
    CGFloat fitIcon = available / ((CGFloat)perPage + gapRatio * (CGFloat)(perPage - 1));
    if (fitIcon > nativeIcon) fitIcon = nativeIcon;

    // 2) 再乘用户自己调的缩放；调大后间距相应收窄，仍然正好放下 N 个。
    CGFloat icon = fitIcon * scale;
    CGFloat maxIcon = available / ((CGFloat)(perPage - 1) * 1.06 + 1.0);
    if (icon > maxIcon) icon = maxIcon;     // 别把图标挤到一起
    if (icon < 24.0) icon = 24.0;
    icon = floor(icon);

    // 3) 间距由宽度反算：N 个图标从左边距铺到右边距，左右对称、间距全等。
    CGFloat gap = (available - icon) / (CGFloat)(perPage - 1);
    if (gap < icon * 1.05) gap = icon * 1.05;

    CGFloat ratio = icon / nativeIcon;
    CGFloat height = nativeHeight * ratio;
    if (height < 1.0) height = icon;

    *iconSize = CGSizeMake(icon, floor(height));
    *step = floor(gap);
}

static NSUInteger gusing_dockpager_folderCount(NSArray<NSDictionary *> *items) {
    NSUInteger count = 0;
    for (NSDictionary *item in items) {
        if ([item[@"kind"] isEqualToString:@"folder"]) count++;
    }
    return count;
}

// 只在状态真的变化时写日志，避免每次 Dock 布局都落盘。
static void gusing_dockpager_logState(NSString *state) {
    if ([state isEqualToString:gusing_dockpager_lastLoggedState ?: @""]) return;
    gusing_dockpager_lastLoggedState = state;
    gusing_dockpager_log(@"[DockPager] %@", state);
}

// 把「被我们藏起来」的图标列表全部还原。按标记找，不猜类名、不依赖 getter，
// 这样即使 SBDockView 换了列表实例，也不会出现「关掉插件后 Dock 空着、怎么注销都不回来」。
static void gusing_dockpager_restoreHiddenLists(UIView *root) {
    if (!root) return;
    if (objc_getAssociatedObject(root, &kGUsingDockPagerHidViewKey)) {
        root.hidden = NO;
        objc_setAssociatedObject(root, &kGUsingDockPagerHidViewKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    for (UIView *subview in root.subviews) {
        gusing_dockpager_restoreHiddenLists(subview);
    }
}

// 关掉插件时把「在 Dock」的 App 放回桌面。
//
// 1.2.14 起「进 Dock」有两种落地方式：真搬进 Dock 模型，或者从主屏幕移除
//（图标进 App 资源库）。两种都会让桌面少了那几个 App，所以关闭插件时必须还原，
// 否则用户关了开关，桌面上还是缺图标。
//
// 1.2.17：这条路径改成「一次性」，并且交给 IconMover 的 restoreNativeDock 统一处理。
// 老实现是每次 Dock 布局都跑一遍（限频 10 秒、最多 6 轮），而 restoreIconToDesktop
// 会顺手把图标从 Dock 模型里摘掉 —— 用户关了插件往原生 Dock 里拖图标，十几秒后又被
// 扔回桌面，看着就是「Dock 回不去了」。现在关开关只还原一次，且 Dock 里已有的不动。
static BOOL gusing_dockpager_restoredAfterDisable = NO;

// 上一次应用时「在 Dock 里」的 App 集合。用来发现「这次配置里少了谁」，
// 少了的那几个要放回桌面（拖出去的、在设置里关掉的都算）。
static NSMutableSet<NSString *> *gusing_dockpager_lastDockAppIDs = nil;

static void gusing_dockpager_restoreRemovedApps(GUsingDockPagerConfig *config,
                                               NSArray<NSString *> *appIDs) {
    NSSet<NSString *> *current = [NSSet setWithArray:appIDs ?: @[]];
    if (!gusing_dockpager_lastDockAppIDs) {
        gusing_dockpager_lastDockAppIDs = [current mutableCopy];
        return;
    }
    NSMutableSet<NSString *> *removed = [gusing_dockpager_lastDockAppIDs mutableCopy];
    [removed minusSet:current];
    gusing_dockpager_lastDockAppIDs = [current mutableCopy];
    for (NSString *bundleID in removed) {
        if (bundleID.length == 0) continue;
        // 还在桌面上就不用管；只有「两边都没有」才是真的需要还原。
        if (gusing_dockpager_isIconOnDesktop(bundleID)) continue;
        NSDictionary *origin = [config gusing_dockpager_originForIdentifier:bundleID];
        if (gusing_dockpager_restoreIconToDesktop(bundleID, origin)) {
            gusing_dockpager_log(@"[DockPager] %@ 已从 Dock 移出，图标放回桌面", bundleID);
        }
    }
}

static void gusing_dockpager_teardown(UIView *dockView, UIView *listView) {
    GUsingDockPagerStripView *strip = objc_getAssociatedObject(dockView, &kGUsingDockPagerStripKey);
    if (strip) {
        [strip removeFromSuperview];
        objc_setAssociatedObject(dockView, &kGUsingDockPagerStripKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    // 三种来源都试一遍：调用方给的列表、上次记下的列表、整棵子树按标记扫。
    if (listView) gusing_dockpager_restoreHiddenLists(listView);
    gusing_dockpager_restoreHiddenLists(gusing_dockpager_hiddenListView);
    gusing_dockpager_restoreHiddenLists(dockView);
    gusing_dockpager_hiddenListView = nil;
    objc_setAssociatedObject(dockView, &kGUsingDockPagerHidListKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // 列表被藏起来的这段时间，系统不会给它排图标。只把 hidden 关回去会看到一个
    // 空 Dock —— 用户点「关闭」时「Dock 直接消失」就是这么来的。必须强制重排一次。
    gusing_dockpager_relayoutDockIconViews(dockView);
    // 关掉插件时，之前为了「进了 Dock 桌面就不显示」而藏起来的桌面图标也要放出来，
    // 否则关了插件桌面上还是缺几个 App。
    gusing_dockpager_unhideAllDesktopIcons();
    gusing_dockpager_logState(@"已恢复原生 Dock");
}

// 1.3.0 原生模式。
//
// 和 1.2.x 的根本区别：不再自绘图标、不再把 SBDockIconListView 藏起来、
// 也不再手动隐藏桌面图标。Dock 里显示的就是系统自己的图标视图，
// 所以长按菜单、文件夹、拖拽、其它插件的 hook 全部照常工作。
//
// ---- 1.4.1：Dock 里放什么，只认图标模型 ---------------------------------
//
// 1.4.0 是「配置 → 模型」单向驱动：配置里写谁就往 Dock 里搬谁。这条路的两个硬伤
// 用户都撞上了：
//   · 手动往 Dock 拖的图标不在配置里，20 秒后一次全量对齐又把它搬回桌面
//     —— 表现就是「拖不进去」；
//   · 想加第 5 个的时候 Dock 的格子还是 4 格，模型直接拒收。
// 现在反过来：**图标模型是唯一真相**。
//   · 拖进 / 拖出交给系统自己改模型，我们一个字节都不拦；
//   · 设置里勾选 = 往 dockRequests 写一条请求，这里消费后搬模型；
//   · 每次布局把模型的真实内容镜像进配置（dockSnapshot），设置面板照它显示勾选状态。
static NSString *gusing_dockpager_nativeMirrorSignature = nil;
// 最近一次「消费面板请求」的时刻。镜像回写 items 时要避开这个时间窗，
// 否则用户刚勾上的 App 还没搬完，就会被「Dock 里现在没有」的快照把勾选抹掉。
static NSTimeInterval GP_lastRequestAt = 0;

// 当前该给 Dock 多大容量（定义在 installNative 前面，这里先声明给 consume 用）。
static NSUInteger gusing_dockpager_dockCapacityTarget(void);

static NSArray<NSString *> *gusing_dockpager_nativeDockAppIDs(void) {
    @try {
        NSArray *ids = gusing_dockpager_dockModelBundleIDs();
        if ([ids isKindOfClass:[NSArray class]]) return ids;
    } @catch (__unused NSException *exception) {
    }
    return @[];
}

// 把 Dock 的真实内容镜像回配置。设置面板读 dockSnapshot 决定开关状态，
// 所以这一步是「面板和 Dock 对得上」的唯一保证。
//
// 不带时间限频：上面那条 signature 比较已经很便宜，真正的写盘只发生在内容变了之后，
// 而那种时候正是「必须立刻写」的时候（比如刚勾选完搬完一个）。
static void gusing_dockpager_mirrorDockContent(NSArray<NSString *> *appIDs) {
    // 1.7.60：拖拽/排序中系统会给出「7 个、8 个」这种中间态（被拖的那个被临时摘出列表，
    // 换成一个占位图标）。这时候写配置会通过跨进程通知触发「配置变化，重新应用」，
    // 在手指底下把整排重排 —— 用户看到的就是「挪动排序会乱、不好摆放」。
    // 直接让开：signature 不更新，松手后的下一趟布局会再镜像一次。
    if (gusing_dockpager_native_dock_isDragging()) return;
    NSString *signature = [appIDs componentsJoinedByString:@"|"];
    if ([signature isEqualToString:(gusing_dockpager_nativeMirrorSignature ?: @"")]) return;

    // 内容确实变了才往下走。写配置会 bump rev、触发面板与自己的轮询，
    // 每次都写就会变成「布局 → 写盘 → 轮询 → 布局」的自激。
    NSDictionary *prefs = gusing_dockpager_readPreferences();
    NSArray *snapshot = prefs[GUsingDockPagerDockSnapshot];
    BOOL sameSnapshot = [snapshot isKindOfClass:[NSArray class]] && [snapshot isEqualToArray:appIDs];

    NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
    for (NSString *bundleID in appIDs) {
        if (bundleID.length > 0) [items addObject:@{@"kind": @"app", @"id": bundleID}];
    }
    id rawItems = prefs[@"items"];
    BOOL sameItems = ([rawItems isKindOfClass:[NSArray class]] && [(NSArray *)rawItems count] == items.count);
    if (sameItems) {
        for (NSUInteger index = 0; index < items.count; index++) {
            id entry = ((NSArray *)rawItems)[index];
            if (![entry isKindOfClass:[NSDictionary class]]) { sameItems = NO; break; }
            id kind = entry[@"kind"];
            if ([kind isKindOfClass:[NSString class]] && ![kind isEqualToString:@"app"]) { sameItems = NO; break; }
            id identifier = entry[@"id"];
            if (![identifier isEqual:items[index][@"id"]]) { sameItems = NO; break; }
        }
    }

    gusing_dockpager_nativeMirrorSignature = signature;
    if (sameSnapshot && sameItems) return;

    gusing_dockpager_writePreference(GUsingDockPagerDockSnapshot, appIDs, NULL);

    // items / apps 是「用户勾选的清单」，面板自己写。这里只在**确实没有用户请求**
    // 的时候才回写（用来同步「桌面拖进 / 拖出 Dock」这种系统侧改动），
    // 否则刚勾上还没搬完的那一条会被真实 Dock 的内容覆盖掉 —— 就是「勾了退出再进又没了」。
    NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
    BOOL recentRequest = (GP_lastRequestAt > 0) && (now - GP_lastRequestAt < 12.0);
    if (recentRequest) {
        gusing_dockpager_log(@"[DockPager] 最近有面板请求，暂不回写勾选清单（只更新真实快照）");
        return;
    }

    gusing_dockpager_writePreference(@"items", items, NULL);
    gusing_dockpager_writePreference(@"apps", appIDs, NULL);
    gusing_dockpager_log(@"[DockPager] 已把 Dock 的真实内容镜像进配置：%lu 个 App",
                         (unsigned long)appIDs.count);
}

// 从窗口树里找 Dock 容器。apply 链被限流、被安全模式挡、或者刚好没收到布局回调时，
// 定时器靠它自己动手，保证「设置里勾了」最终一定会落到模型上。
static UIView *gusing_dockpager_findDockContainer(void) {
    Class dockClass = objc_getClass("SBDockView");
    if (!dockClass) return nil;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    // 这里在 SpringBoard 内部，UIWindowScene 那套要求拿到具体 scene，反而更脆弱。
    NSArray<UIWindow *> *windows = UIApplication.sharedApplication.windows;
#pragma clang diagnostic pop
    for (UIWindow *window in windows) {
        if (window.isHidden || window.alpha < 0.01) continue;
        NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:window];
        NSUInteger guard = 0;
        while (queue.count > 0 && guard < 6000) {
            UIView *view = queue.firstObject;
            [queue removeObjectAtIndex:0];
            guard++;
            if ([view isKindOfClass:dockClass]) return view;
            for (UIView *sub in view.subviews) [queue addObject:sub];
        }
    }
    return nil;
}

// 消费设置面板写下的「加 / 移」请求。返回真正搬动的个数。
//
// 1.4.2 起改成「搬成功才清那一条」：
//   · 以前是先把整个队列清空再搬，搬失败请求就永久消失了，面板下一轮读快照
//     又看不到变化 —— 用户看到的就是「勾了、显示已添加、Dock 没动」；
//   · 现在失败的条目留在队列里，定时器每 2 秒重试；超过 60 秒的旧条目丢弃，
//     免得一条永远搬不动的请求把日志刷爆。
// 把「搬不进去」的 App 记下来，供设置面板显示「搬入失败」。
//
// 为什么要落盘：面板只能看到两样东西 —— 勾选清单（items）和 Dock 真实快照
// （dockSnapshot）。两者不一致时它没法区分「正在搬」和「搬不动」，
// 于是一直显示「正在搬入 Dock…」，用户等一分钟也等不到结果。
static void gusing_dockpager_noteDockFailures(NSArray<NSString *> *failedIDs,
                                              NSArray<NSString *> *okIDs) {
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    NSMutableArray<NSDictionary *> *list = [NSMutableArray array];

    @try {
        NSDictionary *prefs = gusing_dockpager_readPreferences();
        id old = prefs[@"dockFailed"];
        if ([old isKindOfClass:[NSArray class]]) {
            for (id entry in (NSArray *)old) {
                if (![entry isKindOfClass:[NSDictionary class]]) continue;
                id ident = entry[@"id"];
                if (![ident isKindOfClass:[NSString class]] || [ident length] == 0) continue;
                if ([okIDs containsObject:ident]) continue;      // 这次搬成了，清掉旧失败
                id stamp = entry[@"ts"];
                // 10 分钟前的失败不再提示（用户可能已经自己处理过了）。
                if ([stamp isKindOfClass:[NSNumber class]] && now - [stamp doubleValue] > 600.0) continue;
                [list addObject:entry];
            }
        }
    } @catch (__unused NSException *exception) {
    }

    for (NSString *ident in failedIDs ?: @[]) {
        // 同一条失败重试过几次就以最新原因为准：先删旧的，再追加新的。
        NSMutableArray<NSDictionary *> *kept = [NSMutableArray array];
        for (NSDictionary *entry in list) {
            if ([entry[@"id"] isEqual:ident]) continue;
            [kept addObject:entry];
        }
        [list setArray:kept];

        // 失败原因一起落盘：面板上直接显示「为什么没搬进去」，
        // 用户截图就能定位是容量、模型拒收还是找不到图标。
        NSString *reason = gusing_dockpager_moveFailureReason(ident);
        NSMutableDictionary *record = [@{@"id": ident, @"ts": @(now)} mutableCopy];
        if (reason.length > 0) record[@"reason"] = reason;
        [list addObject:record];
    }

    gusing_dockpager_writePreference(@"dockFailed", list, NULL);
}

// 把一行 Dock 状态写进配置，面板底部会原样显示 ——「容量 4 还是 12」这种
// 关键信息不用翻日志，用户截个图就能确认。
static void gusing_dockpager_updateDockDiag(void) {
    static NSString *lastDiag = nil;
    NSString *diag = gusing_dockpager_dockDiagnostics();
    NSString *layout = gusing_dockpager_native_dock_layoutDiag();
    if (layout.length > 0) {
        diag = diag.length > 0 ? [NSString stringWithFormat:@"%@ · %@", diag, layout] : layout;
    }
    if (diag.length == 0) return;
    if ([diag isEqualToString:(lastDiag ?: @"")]) return;
    lastDiag = diag;
    gusing_dockpager_writePreference(@"dockDiag", diag, NULL);
}

static NSUInteger gusing_dockpager_consumeDockRequests(UIView *dockView) {
    NSDictionary *prefs = gusing_dockpager_readPreferences();
    id raw = prefs[GUsingDockPagerDockRequests];
    if (![raw isKindOfClass:[NSArray class]] || [(NSArray *)raw count] == 0) return 0;

    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    NSMutableArray<NSString *> *addIDs = [NSMutableArray array];
    NSMutableArray<NSString *> *removeIDs = [NSMutableArray array];
    NSMutableArray<NSDictionary *> *entries = [NSMutableArray array];   // 保留原条目（含 ts）
    for (id entry in (NSArray *)raw) {
        if (![entry isKindOfClass:[NSDictionary class]]) continue;
        id identifier = entry[@"id"];
        if (![identifier isKindOfClass:[NSString class]] || [(NSString *)identifier length] == 0) continue;
        id action = entry[@"action"];
        id stamp = entry[@"ts"];
        // 超过 60 秒还在队列里 = 这条搬不动，丢掉，别无限重试。
        if ([stamp isKindOfClass:[NSNumber class]] && now - [stamp doubleValue] > 60.0) {
            gusing_dockpager_log(@"[DockPager] 丢弃过期请求 %@（60 秒未生效）", identifier);
            continue;
        }
        // 老版本写下的请求没有 ts：补一个，让它在 60 秒后自然过期，
        // 而不是每 2 秒重试到天荒地老。
        NSMutableDictionary *normalized = [entry mutableCopy];
        if (![stamp isKindOfClass:[NSNumber class]]) normalized[@"ts"] = @(now);
        [entries addObject:normalized];
        if ([action isEqualToString:@"add"]) {
            if (![addIDs containsObject:identifier]) [addIDs addObject:identifier];
        } else if ([action isEqualToString:@"remove"]) {
            if (![removeIDs containsObject:identifier]) [removeIDs addObject:identifier];
        }
    }
    if (entries.count == 0) {
        gusing_dockpager_writePreference(GUsingDockPagerDockRequests, @[], NULL);
        return 0;
    }

    NSArray<NSString *> *current = gusing_dockpager_nativeDockAppIDs();

    // 只保留真正需要动的：已经在 Dock 的「加」、本来就不在 Dock 的「移」都不用碰。
    for (NSString *bundleID in [addIDs copy]) {
        if ([current containsObject:bundleID]) [addIDs removeObject:bundleID];
    }
    for (NSString *bundleID in [removeIDs copy]) {
        if (![current containsObject:bundleID]) [removeIDs removeObject:bundleID];
    }

    NSUInteger moved = 0;
    NSMutableArray<NSString *> *failed = [NSMutableArray array];
    NSArray<NSString *> *after = current;
    if (addIDs.count > 0 || removeIDs.count > 0) {
        // 记下「刚刚在为用户搬图标」，镜像回写勾选清单时避开这 12 秒。
        GP_lastRequestAt = [[NSProcessInfo processInfo] systemUptime];
        // 「Dock 显示个数」就是 Dock 的硬上限：选 4 就放 4 个，选 6 就放 6 个。
        //
        // 不能像 1.5.5 那样「现有 + 要加的 + 余量」往上顶：容量顶上去、格子跟着放大、
        // IconState 就会存下更多条 —— 而设置里选的是 4，开机按 4 列排版，
        // 那天又是同一个 abort。超出的勾选在这里就拦下并写清原因。
        NSUInteger target = 4;
        @try {
            NSUInteger perPage = [[GUsingDockPagerConfig gusing_dockpager_shared] gusing_dockpager_perPage];
            if (perPage >= 4 && perPage <= 6) target = perPage;
        } @catch (__unused NSException *exception) {
        }
        // 失败保护：开机那条「检查前先对格子」的钩子没装上，就绝不允许超过 4 个。
        // 装不上还放 5、6 个进来，下次开机系统照旧 abort —— 那才是真正没法救的循环。
        if (target > 4 && !gusing_dockpager_iconStateHooksActive()) {
            target = 4;
            gusing_dockpager_log(@"[DockPager] 开机格子钩子未生效，本次按 4 个处理");
        }
        NSUInteger room = target > current.count ? target - current.count : 0;
        if (addIDs.count > room) {
            for (NSUInteger i = room; i < addIDs.count; i++) {
                gusing_dockpager_noteMoveFailureReason(addIDs[i],
                                                       @"超过「Dock 显示个数」，先把上限调大");
                gusing_dockpager_log(@"[DockPager] %@ 超出显示个数上限 %lu，本次不搬",
                                     addIDs[i], (unsigned long)target);
            }
            [addIDs removeObjectsInRange:NSMakeRange(room, addIDs.count - room)];
        }
        NSUInteger capacity = gusing_dockpager_dockCapacityTarget();
        gusing_dockpager_setDesiredDockCapacity(capacity);
        gusing_dockpager_installDockCapacityHook();
        // 先对格子、再搬：iOS 16 按格子落位，格子还是 4 个就插不进第 5 个。
        gusing_dockpager_syncDockGridSize();
        gusing_dockpager_relaxDockCapacityNow();   // 把容量真正写进列表模型（不只看 getter）

        if (addIDs.count > 0) {
            // 先把格子临时放宽，否则 insertIcon 会被「没有空格」拒掉
            // —— 这正是「拖不进第 5 个」在设置面板里的同一个根因。
            gusing_dockpager_native_dock_set_extra_slots(dockView, addIDs.count);
            moved += gusing_dockpager_native_dock_sync_apps(addIDs, @[], capacity);
            gusing_dockpager_native_dock_set_extra_slots(dockView, 0);
        }
        if (removeIDs.count > 0) {
            moved += gusing_dockpager_native_dock_sync_apps(@[], removeIDs, capacity);
        }

        // 回读模型，判断每一条到底成没成。
        after = gusing_dockpager_nativeDockAppIDs();
        for (NSString *bundleID in addIDs) {
            if (![after containsObject:bundleID]) [failed addObject:bundleID];
        }
        for (NSString *bundleID in removeIDs) {
            if ([after containsObject:bundleID]) [failed addObject:bundleID];
        }

        gusing_dockpager_relayoutDesktopIconViews();
        gusing_dockpager_native_dock_relayout(dockView);

        // 把成败写进配置：面板据此显示「搬入失败」而不是永远「正在搬入」。
        NSMutableArray<NSString *> *succeeded = [NSMutableArray array];
        for (NSString *bundleID in addIDs) {
            if ([after containsObject:bundleID]) [succeeded addObject:bundleID];
        }
        for (NSString *bundleID in removeIDs) {
            if (![after containsObject:bundleID]) [succeeded addObject:bundleID];
        }
        gusing_dockpager_noteDockFailures(failed, succeeded);
        gusing_dockpager_updateDockDiag();

        gusing_dockpager_log(@"[DockPager] 面板请求：加 %lu 个 / 移 %lu 个 → 实际搬动 %lu 个%@",
                             (unsigned long)addIDs.count, (unsigned long)removeIDs.count,
                             (unsigned long)moved,
                             failed.count > 0
                                 ? [NSString stringWithFormat:@"，未成功 %lu 个（2 秒后重试）",
                                                             (unsigned long)failed.count]
                                 : @"");
    }

    // 把还需要的条目写回去：**以搬完之后的模型为准**判断哪条已经达成。
    // 只看 addIDs 是不够的 —— 搬成功的条目仍留在 addIDs 里，会被误判成「没成」而无限重试。
    //
    // 1.6.1：加「最多试 3 次」。
    // 以前搬不动就一直 2 秒重试到 60 秒（最多 30 次），每次都会真的去插一下图标、
    // 再被系统拨回去 —— 屏幕上就是图标反复乱跳。搬不动就是搬不动，记下原因停手。
    NSMutableArray<NSDictionary *> *remaining = [NSMutableArray array];
    for (NSDictionary *entry in entries) {
        id identifier = entry[@"id"];
        id action = entry[@"action"];
        BOOL done = NO;
        if ([action isEqualToString:@"add"]) done = [after containsObject:identifier];
        else if ([action isEqualToString:@"remove"]) done = ![after containsObject:identifier];
        if (done) continue;

        NSInteger tries = 1;
        id stamp = entry[@"tries"];
        if ([stamp isKindOfClass:[NSNumber class]]) tries = [stamp integerValue] + 1;
        if (tries >= 3) {
            gusing_dockpager_log(@"[DockPager] %@ 连试 %ld 次仍不生效，停止重试（避免图标反复跳动）",
                                 identifier, (long)tries);
            continue;
        }
        NSMutableDictionary *next = [entry mutableCopy];
        next[@"tries"] = @(tries);
        [remaining addObject:next];
    }
    if (![remaining isEqualToArray:entries]) {
        gusing_dockpager_writePreference(GUsingDockPagerDockRequests, remaining, NULL);
    }
    return moved;
}

// 当前该给 Dock 多大容量（＝ 模型最多能装几个图标）。
//
// 1.7.2 修的正是这里：以前容量 = max(perPage, 已用数)，而 perPage 就是
// 「一页摆几个」（4/5/6）。于是用户把显示个数设成 6，容量就永远是 6 ——
// 拖第 7 个时系统判定「Dock 已满」直接把图标弹回桌面，看到的结论就是
// 「只能 6 个，再往上加不进去」（2026-11-18 录屏 IMG_6181）。
//
// 容量和「一页摆几个」是两件事：一页 6 个只是**怎么摆**，模型能装多少是另一回事。
//   · 开了翻页 → 12（两页 × 6，正好是我们允许的最大整排）；
//   · 没开翻页 → 10（一行最多 10 个，再多就点不准了，见 GP_MAX_COLUMNS）；
// 两种情况都必须 ≥ 已用数：容量比图标少，下次开机一致性检查就会越界 abort。
static NSUInteger gusing_dockpager_dockCapacityTarget(void) {
    NSUInteger perPage = 4;
    @try {
        NSUInteger configured = [[GUsingDockPagerConfig gusing_dockpager_shared] gusing_dockpager_perPage];
        if (configured >= 4 && configured <= 6) perPage = configured;
    } @catch (__unused NSException *exception) {
        perPage = 4;
    }
    // 失败保护：开机「对格子」的钩子没装上，就绝不允许超过 4 个 ——
    // 装不上还放 5、6 个进来，下次开机系统照旧 abort。
    if (perPage > 4 && !gusing_dockpager_iconStateHooksActive()) perPage = 4;

    BOOL paging = NO;
    @try {
        paging = [[GUsingDockPagerConfig gusing_dockpager_shared] gusing_dockpager_paging];
    } @catch (__unused NSException *exception) {
        paging = NO;
    }

    // 容量和「一页摆几个」是两件事：一页 6 个只是**怎么摆**，模型能装多少是另一回事。
    //   · 开了翻页 → 18（三页 × 6）；
    //   · 没开翻页 → 10（一行最多 10 个，再多就点不准了，见 GP_MAX_COLUMNS）；
    // 两种情况都必须 ≥ 已用数：容量比图标少，下次开机一致性检查就会越界 abort。
    // 注意：只在真正要写容量时算，**绝不在 %ctor 阶段调用**（那时系统还没读 IconState，
    // 提前摸模型会把 1.7.7/1.7.8 那种整机卡死引回来）。
    NSUInteger capacity = gusing_dockpager_capacityTargetForUsedCount(
        gusing_dockpager_nativeDockAppIDs().count, paging);
    if (capacity < perPage) capacity = perPage;
    return capacity;
}

static void gusing_dockpager_installNative(UIView *dockView) {
    // 先装布局，再动容量和模型：布局没装成（还留着原生 4 格）时动了也排不开。
    BOOL installed = gusing_dockpager_native_dock_install(dockView);
    BOOL active = gusing_dockpager_native_dock_active();
    if (!installed) gusing_dockpager_logState(@"原生 Dock：装配失败");
    if (!active) return;

    NSArray<NSString *> *before = gusing_dockpager_nativeDockAppIDs();

    // 1) 设置面板的勾选 / 取消勾选。
    @try {
        gusing_dockpager_consumeDockRequests(dockView);
    } @catch (NSException *exception) {
        gusing_dockpager_log(@"[DockPager] 处理面板请求异常 %@: %@", exception.name, exception.reason);
    }

    // 2) 容量：按「翻页 12 / 单页 10」给，绝不按一页个数给 ——
    //    按一页个数给就是「只能 6 个」的根因（见上面的 helper）。
    NSArray<NSString *> *current = gusing_dockpager_nativeDockAppIDs();
    gusing_dockpager_setDesiredDockCapacity(gusing_dockpager_dockCapacityTarget());
    gusing_dockpager_installDockCapacityHook();
    gusing_dockpager_syncDockGridSize();
    // 只 hook getter 不够：模型内部可能拿自己的 ivar 判越界，压根不问 getter。
    // 这一步把容量直接 set 进模型（有 setter 才生效），拖第 7 个才不会被判「已满」。
    gusing_dockpager_relaxDockCapacityNow();
    // 只 hook getter 不够：模型内部可能拿自己的 ivar 判越界，压根不问 getter。
    // 这一步把容量直接 set 进模型（有 setter 才生效），拖第 7 个才不会被判「已满」。
    gusing_dockpager_relaxDockCapacityNow();

    // 1.6.1：**不再**把超出「显示个数」的图标自动搬回桌面。
    //
    // 这段原来是「Dock 里多于设定值就 trim」—— 但它挂在 installNative 上，而
    // installNative 每次 Dock 重排都会跑。搬移过程中 Dock 会短暂多出一个图标，
    // 于是下一帧就被判超限、当场搬回桌面；用户看到的就是图标自己乱窜、
    // 桌面页还会多出一行（2026-11-17 录屏）。
    //
    // 现在只做一件事：把列数放宽到装得下（图标等比例缩小），谁也不动。
    // 想减少 Dock 内容，回面板关掉对应的开关即可。

    // 3) 把真实内容镜像回配置，面板据此显示勾选状态。
    gusing_dockpager_mirrorDockContent(current);

    // 4) 图标数变了就重排一次：新图标要按新列数落位。
    if (current.count != before.count) gusing_dockpager_native_dock_relayout(dockView);
    // 诊断随重排刷新（面板底部会显示「N 列 · 图标 xx · 视图 n 个」）。
    gusing_dockpager_updateDockDiag();

    // 5) 1.5.2：不再套翻页容器，这里只负责把 1.5.1 可能残留的容器拆干净。
    @try {
        gusing_dockpager_native_dock_apply_paging(dockView);
    } @catch (NSException *exception) {
        gusing_dockpager_log(@"[DockPager] 清理翻页容器异常 %@: %@", exception.name, exception.reason);
    }
}

static void gusing_dockpager_installUnsafe(UIView *dockView) {
    GUsingDockPagerConfig *config = [GUsingDockPagerConfig gusing_dockpager_shared];

    if (![config gusing_dockpager_isEnabled]) {
        // 关闭状态：**只还原一次**。老实现每次 Dock 布局都跑一遍「放回桌面」，
        // 而那条路径会顺手把图标从 Dock 模型里摘掉 —— 用户关了插件、亲手往原生 Dock
        // 拖图标，过十几秒又被打回桌面，于是「原生 Dock 回不去了」。
        if (!gusing_dockpager_restoredAfterDisable) {
            // 刚开机时图标模型可能还没就绪，这时别写标记，下一次 Dock 布局再试，
            // 否则一次「读不到模型」就把还原机会用掉了。
            if (gusing_dockpager_dockListModel()) {
                gusing_dockpager_restoredAfterDisable = YES;
                gusing_dockpager_unhideAllDesktopIcons();
                // 关闭显示功能不应依据旧items清单搬动系统Dock图标。
                // 启动时配置暂时不可用也可能走到这里，必须保持模型内容不变。
                gusing_dockpager_log(@"[DockPager] 插件关闭：只恢复视图，保留Dock模型内容");
            }
        }
        // 原生模式：先把列表视图从我们的滚动容器里搬回去、还原系统布局，
        // 否则 Dock 会一直停在被裁剪的状态。
        if (gusing_dockpager_native_dock_active()) {
            gusing_dockpager_native_dock_teardown(dockView);
        }
        // 没接管过就直接返回，关闭状态不碰 Dock 任何视图。
        // 判断里带上「有没有藏过列表」：只要藏过就必须还原，否则关掉插件后
        // Dock 会一直空着，怎么注销都不回来。
        if (!objc_getAssociatedObject(dockView, &kGUsingDockPagerStripKey) && !gusing_dockpager_hiddenListView) return;
        gusing_dockpager_teardown(dockView, gusing_dockpager_findIconListView(dockView));
        return;
    }

    // 重新打开插件：下一次关闭还要再还原一遍。
    gusing_dockpager_restoredAfterDisable = NO;

    // 1.3.0：原生 Dock 模式（默认）。图标就是系统自己的视图，不再自绘。
    if ([config gusing_dockpager_nativeDockMode]) {
        gusing_dockpager_installNative(dockView);
        return;
    }

    // 文件夹里的 App 要先从图标模型读出来，否则条目会被判成空、整条被丢掉。
    if ([config gusing_dockpager_hasFolderItems]) {
        if (!gusing_dockpager_foldersLoaded()) {
            gusing_dockpager_requestFolders();
            return;
        }
        gusing_dockpager_maybeRefreshFolders();
        gusing_dockpager_migrateFolderIdentifiers();
    }

    NSArray<NSDictionary *> *items = [config gusing_dockpager_items];
    NSArray<NSString *> *bundleIDs = [config gusing_dockpager_allBundleIDs];

    // 一个条目都没有：不再拆掉整层（那样就没地方接住拖进来的图标了），
    // 改成装一层「透明接收区」——点按照常落到下面的原生 Dock，把图标拖到这块区域就能加进来。
    BOOL isEmpty = (items.count == 0);

    // 1) 先把 Dock 的容量放宽到「配置条目数 + 余量」。
    //    系统默认只给 4 个；不放宽就真搬不进去（硬插会留下越界断言 → 安全模式）。
    gusing_dockpager_setDesiredDockCapacity(gusing_dockpager_dockCapacityTarget());

    // 2) 配置里说「在 Dock」的 App：用**模型层「从主屏幕移除」**让它们离开桌面。
    //
    //    为什么不再往 Dock 的列表模型里塞：那个列表上限是 4，塞到 5、6 个以后，
    //    只要插件没加载（安全模式）或被卸载，SpringBoard 启动时按 IconState 恢复
    //    就会往满列表里插 → 越界断言 → 又是无限安全模式。用户已经被这个坑过两次，
    //    自绘 Dock 又不看原生列表，所以这条路整条停用。
    //
    //    现在等同于系统自己的「长按 App → 移除 App → 从主屏幕移除」：
    //      · 桌面从模型里就没有它了 → 后面的图标自动补位，新 App 不会隔着空格；
    //      · 那一格在模型里真的是空的 → 拖别的图标过去只是普通落位，不会建文件夹；
    //      · 不存在「视图复用后又冒出来」的幽灵图标，不用等翻页才消失。
    //    代价：图标会落到 App 资源库，关掉插件时我们会自动放回桌面。
    NSMutableArray<NSString *> *appIDs = [NSMutableArray array];
    for (NSDictionary *item in items) {
        if (![item[@"kind"] isEqualToString:@"app"]) continue;
        id itemID = item[@"id"];
        if ([itemID isKindOfClass:[NSString class]] && [itemID length] > 0) [appIDs addObject:itemID];
    }
    if (appIDs.count > 0) {
        gusing_dockpager_syncAppsOutOfDesktop(appIDs);
    }
    // 2b) 反过来：配置里「已经没有了」的 App 要回到桌面。
    //     不管是拖出 Dock 还是设置里手动关掉的，都要还原 —— 它当初是被
    //     「从主屏幕移除」搬进 App 资源库的，只删配置的话桌面上会永远少一个 App。
    gusing_dockpager_restoreRemovedApps(config, appIDs);

    // 3) 最后一层兜底：只有模型层没做成、图标确实还挂在桌面上时才隐藏视图。
    //    正常情况下这个集合是空的。
    if (!isEmpty) {
        // App 用 bundle id、文件夹用 SBFolder 的 uniqueIdentifier，两者都进「桌面该藏」集合。
        NSMutableArray<NSString *> *hiddenIDs = [NSMutableArray array];
        for (NSDictionary *item in items) {
            id itemID = item[@"id"];
            if (![itemID isKindOfClass:[NSString class]] || [itemID length] == 0) continue;
            if (gusing_dockpager_isIconOnDesktop(itemID)) [hiddenIDs addObject:itemID];
        }
        gusing_dockpager_syncHiddenIcons(hiddenIDs);
    } else {
        gusing_dockpager_syncHiddenIcons(@[]);
    }

    UIView *listView = gusing_dockpager_findIconListView(dockView);
    if (!listView) {
        gusing_dockpager_logState(@"找不到 Dock 图标列表，跳过");
        return;
    }

    CGSize iconSize = CGSizeZero;
    CGFloat step = 0;
    NSUInteger capacity = 0;
    gusing_dockpager_metrics(listView, &iconSize, &step, &capacity);

    NSUInteger requested = [config gusing_dockpager_perPage];
    NSUInteger perPage = requested > 0 ? requested : capacity;

    // 选了 4/5/6（且和原生容量不同）就按 Dock 实际宽度重新排：N 个图标均匀铺满。
    // 图标大小另有设置项（80%~120%），在这里一起乘进去。
    CGFloat iconScale = [config gusing_dockpager_iconScale];
    BOOL needsScale = fabs(iconScale - 1.0) > 0.001;
    if ((requested > 0 && requested != capacity) || needsScale) {
        gusing_dockpager_fitMetrics(&iconSize, &step, perPage,
                                    CGRectGetWidth(listView.bounds), iconScale);
    }

    CGRect frame = [listView convertRect:listView.bounds toView:dockView];
    if (frame.size.width < 1.0 || frame.size.height < 1.0) return;

    // 图标与应用名都要走 LaunchServices / 图标服务 IPC。主线程同步取会卡住转场，
    // 所以先判缓存：没准备好就后台预取，Dock 这段时间保持原生。
    if (!isEmpty && !gusing_dockpager_iconsReady(bundleIDs, iconSize)) {
        if (!gusing_dockpager_prefetching) {
            gusing_dockpager_prefetching = YES;
            gusing_dockpager_log(@"[DockPager] 预取 %lu 个图标（Dock 暂时保持原生）",
                                 (unsigned long)bundleIDs.count);
            gusing_dockpager_prefetchIcons(bundleIDs, iconSize, ^{
                gusing_dockpager_prefetching = NO;
                gusing_dockpager_schedule(gusing_dockpager_lastDockView);
            });
        }
        return;
    }

    GUsingDockPagerStripView *strip = objc_getAssociatedObject(dockView, &kGUsingDockPagerStripKey);
    if (!strip) {
        strip = [[GUsingDockPagerStripView alloc] initWithFrame:frame];
        strip.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        // 从桌面把 App / 文件夹拖进来：写配置后立刻重新应用。
        __weak UIView *weakDock = dockView;
        // 拖拽项里没有 SBIcon 时，用「刚刚拖起来的是谁」兜底。
        [strip gusing_dockpager_setDraggedIconProvider:^id{
            return gusing_dockpager_recentDraggedIcon();
        }];
        [strip gusing_dockpager_setDropHandler:^(NSString *kind, NSString *identifier, NSString *name) {
            // 拖起来的那一刻记下的 SBIcon 只用来兜底识别身份，搬移走 bundle id 现查
            // （图标状态一旦重载，旧实例就对不上了）。
            gusing_dockpager_draggedIcon = nil;
            if (identifier.length == 0) return;
            GUsingDockPagerConfig *cfg = [GUsingDockPagerConfig gusing_dockpager_shared];

            NSArray<NSString *> *folderApps = nil;
            if ([kind isEqualToString:@"folder"]) {
                folderApps = gusing_dockpager_folderApps(identifier);
                if (folderApps.count == 0) {
                    // 快照里还没有这个文件夹：现场再读一次模型（纯内存，约 20ms）。
                    gusing_dockpager_refreshFolders(nil);
                    folderApps = gusing_dockpager_folderApps(identifier);
                }
                if (folderApps.count == 0) {
                    gusing_dockpager_log(@"[DockPager] 文件夹「%@」读不到内容，未加入", identifier);
                    return;
                }
            }

            // 搬走之前先记住它原来在第几页第几格 —— 移出时才能放回原位。
            NSDictionary *origin = [kind isEqualToString:@"app"]
                ? gusing_dockpager_originForBundle(identifier) : nil;

            BOOL added = [cfg gusing_dockpager_appendItemOfKind:kind
                                                     identifier:identifier
                                                           name:name
                                                           apps:folderApps
                                                         origin:origin];
            gusing_dockpager_log(@"[DockPager] 拖入 %@ %@ → %@", kind, identifier,
                                 added ? @"已加入 Dock" : @"已存在，忽略");
            if (added) {
                [cfg gusing_dockpager_reload];
                UIView *dock = weakDock;
                if (dock) gusing_dockpager_schedule(dock);

                if ([kind isEqualToString:@"app"]) {
                    // 拖进来之后要让桌面那个消失。走模型层「从主屏幕移除」：
                    // 图标从桌面页上真正消失（留在 App 资源库），后面的图标补位，
                    // 那一格在模型里是空的 —— 拖别的图标过去不会变成文件夹。
                    //
                    // 先立刻把桌面上的图标视图藏掉，不等模型那条链路：
                    // 改模型 + 系统重建图标视图要一两帧到几百毫秒，这段时间桌面还留着
                    // 原图标，用户体感就是「松手后要等 1-2 秒它才消失」。
                    // 隐藏只影响这一个视图；随后模型层移除成功，整格会真正空出来并补位。
                    gusing_dockpager_hideDesktopIcon(identifier, YES);
                    dispatch_async(dispatch_get_main_queue(), ^{
                        BOOL handled = gusing_dockpager_removeAppFromDesktop(identifier, origin);
                        if (handled) {
                            // 图标已经不在模型里了，隐藏标记只是占位，清掉即可。
                            gusing_dockpager_hideDesktopIcon(identifier, NO);
                            gusing_dockpager_log(@"[DockPager] %@ 已从主屏幕移除（留在 App 资源库，桌面自动补位）",
                                                 identifier);
                        } else {
                            // 模型层不动得了（图标对象取不到 / 模型拒绝）→ 只能隐藏视图。
                            // 这条会留空格，日志里标出来，方便后面继续修。
                            gusing_dockpager_hideDesktopIcon(identifier, YES);
                            gusing_dockpager_log(@"[DockPager] %@ 模型层移除失败，退回视图隐藏（会留空格）",
                                                 identifier);
                        }
                        UIView *again = weakDock;
                        if (again) gusing_dockpager_schedule(again);
                    });
                } else {
                    // 文件夹：SBFolderIcon 背后是一整棵子图标树，搬模型的风险远高于 App
                    //（历史事故：桌面文件夹直接消失）。这一版先只做视图隐藏，
                    // 用 SBFolder 的 uniqueIdentifier 匹配，同名文件夹不会串。
                    gusing_dockpager_hideDesktopIcon(identifier, YES);
                    gusing_dockpager_log(@"[DockPager] 文件夹 %@ 已加入 Dock，桌面图标已隐藏", identifier);
                    UIView *again = weakDock;
                    if (again) gusing_dockpager_schedule(again);
                }
            }
        }];
        // 长按图标 → 像原生一样拎起来拖动：
        //   · 左右拖 = 换位置（松手落位，写配置顺序）
        //   · 往上拖出 Dock = 从 Dock 移出（删配置，桌面图标原样回来）
        [strip gusing_dockpager_setReorderHandler:^(NSArray<NSString *> *orderedIdentifiers) {
            GUsingDockPagerConfig *cfg = [GUsingDockPagerConfig gusing_dockpager_shared];
            BOOL moved = [cfg gusing_dockpager_reorderItemsWithIdentifiers:orderedIdentifiers];
            gusing_dockpager_log(@"[DockPager] Dock 换位 %@", moved ? @"已保存" : @"顺序未变");
            if (!moved) return;
            [cfg gusing_dockpager_reload];
            UIView *dock = weakDock;
            if (dock) gusing_dockpager_schedule(dock);
        }];
        [strip gusing_dockpager_setRemoveHandler:^(NSString *kind, NSString *identifier) {
            GUsingDockPagerConfig *cfg = [GUsingDockPagerConfig gusing_dockpager_shared];
            // 先把条目和它的原位置记下来：万一放不回桌面，要原样写回去。
            NSDictionary *item = [cfg gusing_dockpager_itemForIdentifier:identifier];
            NSInteger index = [cfg gusing_dockpager_indexOfIdentifier:identifier];
            NSDictionary *origin = [cfg gusing_dockpager_originForIdentifier:identifier];

            BOOL removed = [cfg gusing_dockpager_removeItemWithIdentifier:identifier];
            gusing_dockpager_log(@"[DockPager] 移出 %@ %@ → %@", kind, identifier,
                                 removed ? @"已移出" : @"配置里没有，忽略");
            if (!removed) return;

            // App：真移出 —— 从 Dock 模型摘掉，再放回原来那一页那一格。
            // 文件夹没进模型，撤销隐藏即可。
            BOOL restored = YES;
            if ([kind isEqualToString:@"app"]) {
                restored = gusing_dockpager_restoreIconToDesktop(identifier, origin);
            }
            if (restored) {
                gusing_dockpager_hideDesktopIcon(identifier, NO);
                [cfg gusing_dockpager_reload];
            } else {
                // 放不回桌面：条目原样写回 Dock，图标留在 Dock 里 —— 绝不让它悬空。
                if (item) [cfg gusing_dockpager_reinsertItem:item atIndex:index];
                [cfg gusing_dockpager_reload];
                gusing_dockpager_log(@"[DockPager] %@ 放不回桌面，已把条目写回 Dock", identifier);
            }
            UIView *dock = weakDock;
            if (dock) gusing_dockpager_schedule(dock);
        }];
        [dockView insertSubview:strip aboveSubview:listView];
        objc_setAssociatedObject(dockView, &kGUsingDockPagerStripKey, strip, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        gusing_dockpager_log(@"[DockPager] 接管 Dock：%lu 个条目（其中 %lu 个文件夹），每页 %lu，图标 %.0fx%.0f 间距 %.0f，列表 %@，Dock %@ 手势 %lu 裁剪 %@",
                             (unsigned long)items.count, (unsigned long)gusing_dockpager_folderCount(items),
                             (unsigned long)perPage,
                             iconSize.width, iconSize.height, step,
                             NSStringFromClass([listView class]),
                             NSStringFromClass([dockView class]),
                             (unsigned long)dockView.gestureRecognizers.count,
                             dockView.clipsToBounds ? @"是" : @"否");
    } else if (strip.superview != dockView) {
        [strip removeFromSuperview];
        [dockView insertSubview:strip aboveSubview:listView];
    }

    strip.hidden = NO;
    strip.gusing_dockpager_passthrough = isEmpty;
    if (!CGRectEqualToRect(strip.frame, frame)) strip.frame = frame;
    [strip gusing_dockpager_updateWithItems:items
                                    perPage:perPage
                                   iconSize:iconSize
                                       step:step
                                   showDots:[config gusing_dockpager_showsPageDots]
                                     effect:GUsingDockPagerEffectFlat
                                effectAngle:0.0];

    if (isEmpty) {
        // 空 Dock：原生那 4 个照常显示、照常能点，这一层只负责接住拖进来的图标。
        if (listView.hidden || gusing_dockpager_hiddenListView) {
            gusing_dockpager_restoreHiddenLists(listView);
            gusing_dockpager_restoreHiddenLists(gusing_dockpager_hiddenListView);
            gusing_dockpager_hiddenListView = nil;
        }
        objc_setAssociatedObject(dockView, &kGUsingDockPagerHidListKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }

    // 原生列表仍在布局，只是不显示，保证 Dock 背景与系统手势不受影响。
    if (!listView.hidden) {
        listView.hidden = YES;
        // 打标记：恢复时按标记找，不依赖任何私有 getter。
        objc_setAssociatedObject(listView, &kGUsingDockPagerHidViewKey, @(YES),
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    objc_setAssociatedObject(dockView, &kGUsingDockPagerHidListKey, @(YES), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    gusing_dockpager_hiddenListView = listView;
}

static void gusing_dockpager_applyNow(UIView *dockView);

// Dock 布局里只登记请求，真正的视图改动放到下一个主线程回合，避免在宿主布局中改层级。
static void gusing_dockpager_schedule(UIView *dockView) {
    if (!dockView) return;
    gusing_dockpager_lastDockView = dockView;
    if (gusing_dockpager_scheduled) return;
    gusing_dockpager_scheduled = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        gusing_dockpager_scheduled = NO;
        UIView *view = gusing_dockpager_lastDockView;
        if (view) gusing_dockpager_applyNow(view);
    });
}

static void gusing_dockpager_applyNow(UIView *dockView) {
    // 自激循环的硬保险：正常情况 2 秒内最多应用两三次。一旦刹不住（历史 bug 里
    // 出现过 1 秒上百轮，主线程被占满 → watchdog 杀 SpringBoard → 安全模式），
    // 这里直接放弃本次接管，宁可 Dock 少一页也不能把系统拖死。
    static NSTimeInterval windowStart = 0;
    static NSUInteger windowCount = 0;
    NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
    // bounds滚动会触发逐帧布局，不能把60/120Hz的正常布局当作自激。
    // 图标落位在afterLayout完成，这里的模型/设置同步最多每0.25秒一次。
    static NSTimeInterval lastApply = 0;
    if (lastApply > 0 && now - lastApply < 0.25) {
        static BOOL trailingScheduled = NO;
        if (!trailingScheduled) {
            trailingScheduled = YES;
            NSTimeInterval delay = MAX(0.01, 0.25 - (now - lastApply));
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                trailingScheduled = NO;
                UIView *view = gusing_dockpager_lastDockView;
                if (view) gusing_dockpager_applyNow(view);
            });
        }
        return;
    }
    lastApply = now;
    if (windowStart <= 0 || now - windowStart > 5.0) {
        windowStart = now;
        windowCount = 0;
    }
    windowCount++;
    if (windowCount > 60) {
        gusing_dockpager_enterSafeMode(90.0);
        gusing_dockpager_log(@"[DockPager] 5 秒内应用了 %lu 次，判定为自激，暂停接管 90 秒（会自动恢复）",
                             (unsigned long)windowCount);
        return;
    }

    // 卡死保护：正常一次 install 只有几十毫秒。若标志位超过 8 秒还没复位，
    // 说明上一次被异常/死锁打断在半路，硬着头皮放行这一次，否则 Dock 会永远不再更新。
    if (gusing_dockpager_installing && now - gusing_dockpager_installingSince < 8.0) return;
    if (gusing_dockpager_inSafeMode()) {
        gusing_dockpager_logState(@"安全模式：冷却中，暂不接管 Dock");
        return;
    }
    if (!dockView) {
        gusing_dockpager_logState(@"拿不到 Dock 容器视图，等下一轮");
        return;
    }
    gusing_dockpager_installing = YES;
    gusing_dockpager_installingSince = now;
    @try {
        gusing_dockpager_installUnsafe(dockView);
    } @catch (NSException *exception) {
        // 任何异常都就地恢复到原生 Dock，绝不让它冒到 SpringBoard。
        gusing_dockpager_log(@"[DockPager] install 异常 %@: %@", exception.name, exception.reason);
        @try {
            gusing_dockpager_teardown(dockView, gusing_dockpager_findIconListView(dockView));
        } @catch (__unused NSException *ignored) {
        }
    } @finally {
        gusing_dockpager_installing = NO;
    }
}

// 配置文件的「指纹」：修改时间 + 大小。面板写完盘它就变，用来做通知丢失时的兜底。
static NSString *gusing_dockpager_preferencesStamp(void) {    NSString *path = gusing_dockpager_preferencesPath();
    if (path.length == 0) return @"";
    NSDictionary *attributes = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:NULL];
    if (!attributes) return @"";
    NSDate *modified = attributes[NSFileModificationDate];
    return [NSString stringWithFormat:@"%.0f-%.0f",
            [modified timeIntervalSince1970],
            (double)[attributes[NSFileSize] unsignedLongLongValue]];
}

// 配置刚变时视图层级可能还在重建（切开关、刚装包），一次拿不到图标列表很常见。
// 连打几次就能自己恢复，不用让用户注销。
static void gusing_dockpager_applyWithRetries(void) {
    gusing_dockpager_schedule(gusing_dockpager_lastDockView);
    for (NSNumber *delay in @[@0.4, @1.2, @2.6]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)([delay doubleValue] * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            gusing_dockpager_schedule(gusing_dockpager_lastDockView);
        });
    }
}

// 通知没收到时（跨进程通知偶发丢失）每 2 秒比对一次文件指纹，保证设置一定生效。
static void gusing_dockpager_pollPreferences(void) {
    @try {
        NSString *stamp = gusing_dockpager_preferencesStamp();
        if (gusing_dockpager_lastPreferencesStamp == nil) {
            gusing_dockpager_lastPreferencesStamp = stamp;
            return;
        }
        if ([stamp isEqualToString:gusing_dockpager_lastPreferencesStamp]) return;
        gusing_dockpager_lastPreferencesStamp = stamp;
        gusing_dockpager_log(@"[DockPager] 轮询发现配置变化，重读");
        [[GUsingDockPagerConfig gusing_dockpager_shared] gusing_dockpager_reload];
        gusing_dockpager_applyWithRetries();
    } @catch (__unused NSException *exception) {
    }
}

// 面板上的「立即应用到 Dock」：不依赖任何缓存，重读配置 + 重读文件夹 + 重试应用。
static void gusing_dockpager_applyNowNotification(CFNotificationCenterRef center, void *observer,
                                                  CFStringRef name, const void *object,
                                                  CFDictionaryRef info) {
    dispatch_async(dispatch_get_main_queue(), ^{
        gusing_dockpager_log(@"[DockPager] 收到面板「立即应用」请求");
        // 用户刚刚亲手改了设置 —— 无条件解除冷却，给他一次立即生效的机会。
        // 真要是又自激，90 秒后会重新冷却，不会把系统拖死。
        gusing_dockpager_clearSafeMode();
        [[GUsingDockPagerConfig gusing_dockpager_shared] gusing_dockpager_reload];
        // 原生模式不看桌面文件夹（图标就是系统自己的视图），这里不再重读：
        // 每次「立即应用」都扫 9 个文件夹纯属浪费，还会顺带触发更多布局回调。
        gusing_dockpager_applyWithRetries();
    });
}

%hook SBDockView

- (void)layoutSubviews {
    // 1.7.49：第一趟布局之前就把接管立起来。
    //
    // 以前只在 %orig 之后 schedule，等 applyNow 异步跑完才装钩子 —— 那一趟已经
    // 按系统自己的几何排完、画到屏幕上了，下一趟才被我们改回来，中间就是
    // 用户说的「注销后错位一下」。这里在第一趟布局里先接管（只装钩子、记账，
    // 不重排），这一趟读到的列数/尺寸就已经是我们的了。
    @try {
        gusing_dockpager_native_dock_bootstrap(self);
    } @catch (__unused NSException *exception) {
    }
    %orig;
    gusing_dockpager_schedule(self);
}

%end

// 兜底：个别系统版本由图标列表自己布局，此时从列表向上找 Dock 容器。
// 原生模式下列表已经被搬进我们的裁剪容器里，此时 superview 不是 Dock，
// 不能再往上 schedule —— 否则会把滚动容器当成 Dock 反复「安装」。
%hook SBDockIconListView

- (void)layoutSubviews {
    // 1.7.40：先对列数，再让系统排图标。
    // 顺序反过来（%orig 之后再补）就是「先折行、再挪回来」—— 中间那一帧就是
    // 用户截图里的「第一行 4 个 + 左下角半个图标」。
    @try {
        gusing_dockpager_native_dock_prepareLayout(self);
    } @catch (__unused NSException *exception) {
    }
    %orig;
    // 翻页模式下每趟布局都把「显示窗口」写回当前偏移。
    // 不做这一步系统会把 bounds.origin 归零，用户在 Dock 上拖动的瞬间就被拽回第 0 页，
    // 这就是 1.7.0「松手才翻页、拖的时候不动」的真因。
    @try {
        gusing_dockpager_native_dock_afterLayout(self);
    } @catch (__unused NSException *exception) {
    }
    UIView *parent = self.superview;
    if (!parent) return;
    if ([NSStringFromClass([parent class]) containsString:@"Dock"]) {
        gusing_dockpager_schedule(parent);
    }
}

%end

%hook SBIconListView

- (void)layoutSubviews {
    %orig;
    UIView *container = ((UIView *)self).superview;
    if (container && [NSStringFromClass([container class]) containsString:@"Dock"]) {
        gusing_dockpager_schedule(container);
    }
}

// 每一页排完图标之后，把「该藏」名单重新套一遍。
// 拖动图标、翻页、退出编辑模式都会走到这里，新造/复用的视图就都会被重新藏好，
// 桌面上不会再出现和 Dock 重复的图标（最多闪一帧）。
- (void)layoutIconsNow {
    // 1.7.40：插入了第 N 个图标时，系统会直接调它排一遍，不一定重新问 provider。
    // 在 %orig 之前把列数对齐，这一趟排出来就是对的（不会再折到第二行）。
    @try {
        Class dockListClass = objc_getClass("SBDockIconListView");
        if (dockListClass && [(id)self isKindOfClass:dockListClass]) {
            gusing_dockpager_native_dock_prepareLayout((UIView *)self);
        }
    } @catch (__unused NSException *exception) {
    }
    %orig;
    @try {
        gusing_dockpager_reapplyHiddenStates();
        Class dockListClass = objc_getClass("SBDockIconListView");
        if (dockListClass && [(id)self isKindOfClass:dockListClass]) {
            gusing_dockpager_native_dock_afterLayout((UIView *)self);
        }
    } @catch (__unused NSException *exception) {
    }
}

%end

// 图标被真正「拖起来」的那一刻记下它。
// UIDropSession 里在部分系统版本上只有一个图标快照、没有 SBIcon，
// 没有这一笔就没法知道用户拖的是哪个 App —— 这是拖入功能的关键补充。
%hook SBIconView

- (id)dragInteraction:(id)interaction itemsForBeginningSession:(id)session {
    id items = %orig;
    @try {
        id icon = gusing_dockpager_send((id)self, @"icon");
        if (icon) {
            gusing_dockpager_draggedIcon = icon;
            gusing_dockpager_draggedIconStamp = [[NSProcessInfo processInfo] systemUptime];
        }
        // 不管 items 是否为空，进入 drag session 就登记：
        // 拖拽期间 Dock 不能被翻页手势带着滚（桌面 App 不在 Dock 列表里，
        // 只靠 isDragging 判不到），松手后由会话结束回调恢复原偏移。
        gusing_dockpager_native_dock_note_drag_source((UIView *)self);
        // 1.7.70：会话留着，拖动期间要问它「手指现在压在哪」（locationInView:）。
        gusing_dockpager_native_dock_note_drag_session(session);
    } @catch (__unused NSException *exception) {
    }
    return items;
}

// 桌面图标视图是懒创建的：只靠启动那一遍扫描，后面才翻到的页会漏。
// 视图每次拿到（或换到）图标时都套用一次「该不该隐藏」，这样任何一页翻出来都对。
- (void)setIcon:(id)icon {
    %orig;
    @try {
        gusing_dockpager_applyHiddenStateToIconView((id)self);
    } @catch (__unused NSException *exception) {
    }
}

// 桌面上「该藏」的图标：视图一进窗口就套一次隐藏状态。
//
// 图标视图会被系统复用、拖动/换页/退出编辑模式时整页重建，新视图上没有我们的标记。
// 只靠 setIcon: 兜不住（复用路径不一定再调它），于是用户拖动一下图标，桌面上就
// 冒出和 Dock 里一模一样的图标 —— 那个「重复图标」就是这么来的。
- (void)didMoveToWindow {
    %orig;
    @try {
        if (((UIView *)self).window) gusing_dockpager_applyHiddenStateToIconView((id)self);
    } @catch (__unused NSException *exception) {
    }
}

// Dock 分页条里的图标：只允许「点按」，其余原生手势（长按菜单、拖起、拖动）
// 一律不让它开始。
//
// 原因：那一格是活的 SBIconView，它自己也有长按/拖起。跟分页条的
// 「长按 0.3 秒拎起来 → 左右换位 / 往上拖出」抢同一个触摸，结果就是
// 用户按住 Dock 图标往上拖 —— 系统先起了自己的拖拽会话，图标没进分页条的
// 拖动状态，抬手什么也不会发生。用户的话是「Dock 的图标无法手动移动」。
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)recognizer {
    BOOL allowed = %orig;
    @try {
        if (recognizer && gusing_dockpager_isDockTileIconView((id)self)) {
            NSString *name = NSStringFromClass([recognizer class]);
            if (![name containsString:@"Tap"]) return NO;
        }
    } @catch (__unused NSException *exception) {
    }
    return allowed;
}

%end

// 救命的兜底：把系统「图标模型一致性检查」抛出来的异常接住。
//
// 崩溃现场（都是用户实测抓到的真栈）：
//   NSInternalInconsistencyException | Bad proposed index for bestIndex: 25, count: 24
//     -[SBIconListModel bestGridCellIndexForInsertingIcon:atGridCellIndex:gridCellInfo:]
//     -[SBFolder insertIcon:atGridPath:options:]
//     -[SBHIconModel addIcon:toDesignatedLocationInRootFolder:options:...]
//     -[SBHIconModel checkModelConsistencyInRootFolder:listGridCellInfoOptions:]   ← 这里抛的
//     -[SBHIconModel layout] → -[SBIconManager setIconModel:] → -[SBIconController init]
//
// 起因是模型里存在「不在任何列表里」的孤儿图标（1.2.x 把图标搬进/搬出 Dock 留下的），
// 系统启动时按它记的格子号往列表里塞，格子号超过该页容量就抛异常。异常没人接 →
// abort → SpringBoard 起不来 → ElleKit 判失败 → 安全模式。**卸载/重装插件都躲不掉**，
// 因为它发生在系统自己的代码里。
//
// 我们在这个方法外面套一层 @try/@catch：吞掉异常 + 把孤儿图标塞到有空位的页，
// SpringBoard 就能正常进桌面。这是「插件自己在场时自愈」的唯一时机 ——
// 比任何事后修复都早，也比让用户清图标状态（丢布局）温和。
// Dock 容量：系统把 Dock 列表的上限写死成 4 个（iPhone 的 maxNumberOfIcons）。
//
// 这正是 1.2.x 无限安全模式的根因：图标真塞进去了、容量还是 4，下次启动的一致性
// 检查就会越界断言（Bad proposed index for bestIndex: 25, count: 24）→ abort。
// AppTools 的「底栏布局」也是同一个套路：先把上限放开，再改 SBDockView 的行列，
// Dock 才真的装得下更多图标。
//
// 这里只放宽 Dock 这一个列表，桌面各页（每页 24 格）原样不动。
// 具体上限由 apply 按配置条目数实时设置，IconMover 侧搬移前还会再校验一次。
//
// 注意：**没有 %group / %init**。Logos 那套要求 %ctor 执行时 SBIconListModel 已经
// 加载好，可 SpringBoardHome 未必那么早 —— 拿不到类就整组跳过，之后容量永远还是 4，
// 真搬移被闸门挡死，用户看到的就是「幽灵图标 + 空格」。改成 IconMover 里的
// gusing_dockpager_installDockCapacityHook()：用 method_setImplementation 运行时装，
// 类什么时候在就什么时候装，还能反复重试。

%group GUsingDockPagerModelGuard

%hook SBHIconModel

- (void)checkModelConsistencyInRootFolder:(id)folder
                  listGridCellInfoOptions:(unsigned long long)options {
    @try {
        %orig;
    } @catch (NSException *exception) {
        gusing_dockpager_log(@"[DockPager] 图标一致性检查抛异常，已拦下：%@",
                             exception.reason ?: exception.name);
        @try {
            NSUInteger moved = gusing_dockpager_placeOrphanIconsInRootFolder(folder);
            gusing_dockpager_log(@"[DockPager] 已把 %lu 个孤儿图标放回桌面页",
                                 (unsigned long)moved);
        } @catch (NSException *inner) {
            gusing_dockpager_log(@"[DockPager] 收孤儿图标又抛异常：%@", inner.reason);
        }
    }
}

%end

%end

// 参考 MultiPageDock：把系统 Drop 生命周期作为拖动真值来源。
// 不替换 UIKit/Responder 基类方法，仅在 SpringBoard 拖放 delegate 上观测会话，
// 用 session.locationInView: 驱动原生 Dock 边缘翻页，并在 exit/end 明确清理。
%group GUsingDockPagerDropWatcher
%hook SBIconListViewDraggingDestinationDelegate

- (id)dropInteraction:(id)interaction sessionDidUpdate:(id)session {
    id proposal = %orig;
    // 从会话所在的 delegate 读取列表，避免每次 update 扫整个 SpringBoard window 树。
    UIView *listView = nil;
    id candidate = gusing_dockpager_send(self, @"iconListView");
    if ([candidate isKindOfClass:[UIView class]]) listView = candidate;
    if (!listView) {
        id dock = gusing_dockpager_lastDockView ?: gusing_dockpager_findDockContainer();
        if (dock) listView = gusing_dockpager_findIconListView(dock);
    }
    if (!listView) {
        id sourceList = gusing_dockpager_send(self, @"_iconListView");
        if ([sourceList isKindOfClass:[UIView class]]) listView = sourceList;
    }
    if (!listView) return proposal;
    @try {
        gusing_dockpager_native_dock_note_drop_session(session);
        gusing_dockpager_native_dock_note_drop_update(session, listView);
    } @catch (NSException *exception) {
        gusing_dockpager_log(@"[DockPager] drop session update 异常 %@: %@", exception.name, exception.reason);
    }
    return proposal;
}

- (void)dropInteraction:(id)interaction sessionDidExit:(id)session {
    @try {
        gusing_dockpager_native_dock_note_drop_exit(session);
    } @catch (__unused NSException *exception) {
    }
    %orig;
}

- (void)dropInteraction:(id)interaction sessionDidEnd:(id)session {
    @try {
        gusing_dockpager_native_dock_note_drop_end(session);
    } @catch (__unused NSException *exception) {
    }
    %orig;
}

%end

%end

%ctor {
    @autoreleasepool {
        // 用了 %group 之后，未分组的 hook 要显式初始化，否则它们不会被装上。
        %init(_ungrouped);
        if (objc_getClass("SBIconListViewDraggingDestinationDelegate")
            && objc_getClass("SBIconListViewDraggingDestination")) {
            %init(GUsingDockPagerDropWatcher);
        }
        // 在系统读取 IconState 之前给足容量，而不是等 Dock 视图出现才放宽。
        // 否则恢复持久化 Dock 时仍按4格接收，超出的图标会被系统放回桌面。
        //
        // 这里只读设置里的开关、写固定容量。**绝不能在这里查询 SBIconController /
        // Dock 模型**：SystemBoot 阶段图标模型还没读盘，提前摸它会让系统在钩子
        // 没装齐的情况下开始布局，1.7.7 / 1.7.8 整机卡死就是这个原因。
        BOOL ctorPaging = YES;
        @try {
            ctorPaging = [[GUsingDockPagerConfig gusing_dockpager_shared] gusing_dockpager_paging];
        } @catch (__unused NSException *exception) {
            ctorPaging = YES;
        }
        gusing_dockpager_setDesiredDockCapacity(gusing_dockpager_capacityTargetForUsedCount(0, ctorPaging));
        gusing_dockpager_installDockCapacityHook();
        // 第二优先：装「图标一致性检查」的兜底。这一步也必须在 SBIconController 初始化之前，
        // 因为崩溃就发生在它初始化时的 layout 里（%ctor 比它早，正好赶得上）。
        // SpringBoard 静态链接了 SpringBoardHome，%ctor 执行时 SBHIconModel 已经存在。
        %init(GUsingDockPagerModelGuard);

        // 1.6.0：开机第一件事就是把「Dock 格子 ↔ 图标状态」的钩子装上。
        // 顺序很重要 —— 系统是在 SBIconController 初始化时读 IconState 并做一致性检查的，
        // 钩子晚一步，就会重演 1.5.5 的「4 格塞 6 个图标 → abort → 无限安全模式」。
        gusing_dockpager_installIconStateHooks();
        // SpringBoardHome 偶尔比 %ctor 晚一点加载完，前 2 秒每 50ms 补试一次，
        // 装上了就不再试（不会一直空转）。
        for (NSUInteger attempt = 1; attempt <= 40; attempt++) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                         (int64_t)(attempt * 50ull * NSEC_PER_MSEC)),
                           dispatch_get_main_queue(), ^{
                if (!gusing_dockpager_iconStateHooksActive()) {
                    gusing_dockpager_installIconStateHooks();
                }
            });
        }
        // 在动任何图标模型之前先备份一次桌面布局。
        gusing_dockpager_prepareIconStateBackup();
        // 读取方只加载快照，不写默认值。
        [GUsingDockPagerConfig gusing_dockpager_shared];
        gusing_dockpager_checkBootLoop();
        // 上一次启动把 SpringBoard 搞挂了（20 秒内连起 3 次才会判到）：这一次无论如何
        // 先把磁盘上的 Dock 条目收进 4 个 —— 系统能起来，才有下一次机会。
        // 只在判定到启动循环时动手，平时一个字节都不碰。
        if (gusing_dockpager_inSafeMode()) {
            gusing_dockpager_repairIconStateOnDisk(4);
        }
        gusing_dockpager_log(@"[DockPager] 已加载，系统 %@，安全模式 %@",
                             [[UIDevice currentDevice] systemVersion],
                             gusing_dockpager_inSafeMode() ? @"是" : @"否");
        // 活过 3 分钟说明这次没把 SpringBoard 搞挂，清掉启动计数。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(180 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [[NSData data] writeToFile:@"/var/mobile/Library/Logs/DockPager.boots" atomically:YES];
        });
        // 启动后先补一次「首次接管」：把系统 Dock 现有的图标写进配置，
        // 再去读桌面文件夹快照（拖文件夹进来时要用）。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            gusing_dockpager_migrateEnableSwitchIfNeeded();
            gusing_dockpager_migrateToNativeDockIfNeeded();
            gusing_dockpager_resetToNativeDockIfNeeded();
            gusing_dockpager_seedIfNeeded();
            // 1.7.49：趁 Dock 视图还没建出来，先把布局接管位和写入拦截立好。
            // 这样系统第一次向 provider 要 Dock 布局、第一次排图标时，
            // 拿到的就已经是我们的列数和间距 —— 注销后不会先闪一个原生排版。
            // 只装钩子，不查模型（%ctor 里那种过早摸图标模型的坑这里不会有：
            // 走到这里时 SBIconController 早就初始化完了）。
            gusing_dockpager_native_dock_bootstrap(NULL);
            gusing_dockpager_log(@"[DockPager] Dock 容量上限 %lu（系统原生 4）；App 进 Dock 走模型层「从主屏幕移除」",
                                 (unsigned long)gusing_dockpager_dockCapacityNow());
            [[GUsingDockPagerConfig gusing_dockpager_shared] gusing_dockpager_reload];
            gusing_dockpager_requestFolders();
            gusing_dockpager_applyWithRetries();
            gusing_dockpager_rescueStrandedIcons();
            // 先清幽灵（同一 App 同时躺在 Dock 与桌面页），再走正常同步。
            NSUInteger deduped = gusing_dockpager_dedupeDockDuplicates();
            if (deduped > 0) {
                gusing_dockpager_log(@"[DockPager] 启动清理：%lu 个重复图标已从桌面摘掉",
                                     (unsigned long)deduped);
            }
        });
        // 刚开机时图标模型可能还没准备好，10 秒后再补一次「首次接管」。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            NSDictionary *prefs = gusing_dockpager_readPreferences();
            if ([prefs[@"seeded"] respondsToSelector:@selector(boolValue)] && [prefs[@"seeded"] boolValue]) return;
            gusing_dockpager_seedIfNeeded();
            [[GUsingDockPagerConfig gusing_dockpager_shared] gusing_dockpager_reload];
            gusing_dockpager_applyWithRetries();
            gusing_dockpager_rescueStrandedIcons();
        });
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL,
            gusing_dockpager_refreshFoldersNotification,
            (__bridge CFStringRef)GUsingDockPagerRefreshFolders, NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately);
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL,
            gusing_dockpager_applyNowNotification,
            (__bridge CFStringRef)GUsingDockPagerApplyNow, NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately);
        [[NSNotificationCenter defaultCenter] addObserverForName:GUsingDockPagerPreferencesChanged
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(__unused NSNotification *note) {
            gusing_dockpager_lastPreferencesStamp = gusing_dockpager_preferencesStamp();
            // 1.7.60：正在拖/排序时不要重排。设置面板或镜像写盘撞上这一下，
            // 就是「排序中整排自己跳一下」，用户没法把图标放到想放的位置。
            if (gusing_dockpager_native_dock_isDragging()) {
                gusing_dockpager_log(@"[DockPager] 拖拽中收到配置变化，1.2 秒后再应用");
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    gusing_dockpager_applyWithRetries();
                });
                return;
            }
            gusing_dockpager_log(@"[DockPager] 配置变化，重新应用");
            // 原生模式不需要文件夹内容；以前这里每次重读 9 个文件夹，
            // 既慢又会让 Dock 反复重排（自激的来源之一）。
            gusing_dockpager_applyWithRetries();
        }];
        // 兜底轮询：跨进程通知偶尔会丢，2 秒一次比对文件指纹，代价只有一次 stat。
        gusing_dockpager_lastPreferencesStamp = gusing_dockpager_preferencesStamp();
        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                        dispatch_get_main_queue());
        if (timer) {
            dispatch_source_set_timer(timer,
                                      dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                                      (uint64_t)(2 * NSEC_PER_SEC),
                                      (uint64_t)(NSEC_PER_SEC / 2));
            dispatch_source_set_event_handler(timer, ^{
                gusing_dockpager_pollPreferences();
            });
            dispatch_resume(timer);
        }

        // 面板请求的独立执行通道：完全不依赖 Dock 布局回调，也不受 apply 限流影响。
        // 之前请求只能靠 Dock 重排时顺带消费，一旦 apply 被限流/安全模式挡住，
        // 勾选就永远不落地（用户这次撞的就是这个）。现在最迟 2 秒一定执行一次。
        dispatch_source_t requestTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                                                dispatch_get_main_queue());
        if (requestTimer) {
            dispatch_source_set_timer(requestTimer,
                                      dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                                      (uint64_t)(2 * NSEC_PER_SEC),
                                      (uint64_t)(NSEC_PER_SEC / 2));
            dispatch_source_set_event_handler(requestTimer, ^{
                @try {
                    if (![[GUsingDockPagerConfig gusing_dockpager_shared] gusing_dockpager_isEnabled]) return;

                    // 类加载晚了的话在这里补装（幂等，装上了就不再做任何事）。
                    if (!gusing_dockpager_iconStateHooksActive()) {
                        gusing_dockpager_installIconStateHooks();
                    }

                    NSDictionary *prefs = gusing_dockpager_readPreferences();
                    id requests = prefs[GUsingDockPagerDockRequests];
                    if (![requests isKindOfClass:[NSArray class]] || [(NSArray *)requests count] == 0) return;
                    UIView *dock = gusing_dockpager_lastDockView ?: gusing_dockpager_findDockContainer();
                    if (!dock) return;
                    // 先确保布局接管在位：否则图标搬进模型、视图还按原生 4 列排，
                    // 第 5 个就变成「模型里有、屏幕上没有」。
                    gusing_dockpager_native_dock_install(dock);
                    NSUInteger moved = gusing_dockpager_consumeDockRequests(dock);
                    if (moved > 0) {
                        // 搬完把模型真实内容镜像回配置，面板上的开关状态就能立刻对上。
                        gusing_dockpager_mirrorDockContent(gusing_dockpager_nativeDockAppIDs());
                    }
                } @catch (NSException *exception) {
                    gusing_dockpager_log(@"[DockPager] 请求定时器异常 %@: %@",
                                         exception.name, exception.reason);
                }
            });
            dispatch_resume(requestTimer);
        }
    }
}
