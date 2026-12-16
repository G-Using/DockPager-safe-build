#import "GUsingDockPagerFolders.h"
#import "GUsingDockPagerIconProvider.h"
#import "GUsingDockPagerPaths.h"
#import "GUsingDockPagerLog.h"
#import <objc/message.h>
#import <objc/runtime.h>

// 全部走运行期派发并逐个 respondsToSelector 预检：图标模型是私有 API，
// 任何未预检的 msgSend 都可能抛 unrecognized selector 把 SpringBoard 打进安全模式。

static id gusing_dockpager_call0(id target, NSString *selectorName) {
    if (!target) return nil;
    SEL sel = NSSelectorFromString(selectorName);
    if (![target respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(target, sel);
}

static NSArray *gusing_dockpager_array(id target, NSString *selectorName) {
    id value = gusing_dockpager_call0(target, selectorName);
    return [value isKindOfClass:[NSArray class]] ? value : nil;
}

static NSMutableDictionary<NSString *, NSArray<NSString *> *> *gusing_dockpager_appsCache(void) {
    static NSMutableDictionary *cache;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cache = [NSMutableDictionary dictionary];
    });
    return cache;
}

static NSMutableDictionary<NSString *, NSString *> *gusing_dockpager_nameCache(void) {
    static NSMutableDictionary *cache;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cache = [NSMutableDictionary dictionary];
    });
    return cache;
}

static BOOL gusing_dockpager_loaded = NO;
static BOOL gusing_dockpager_refreshing = NO;

// 刷新进行中又来了新请求：把这批回调攒起来，等当前这一轮结束后一起执行，
// 否则调用方会永远等不到回调（比如面板点了「立即重新读取」）。
static NSMutableArray *gusing_dockpager_pendingCompletions(void) {
    static NSMutableArray *pending;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        pending = [NSMutableArray array];
    });
    return pending;
}

#pragma mark - 图标模型遍历

// 文件夹里的叶子图标：applicationBundleIdentifier → leafIdentifier → application.bundleIdentifier。
static NSString *gusing_dockpager_iconBundleID(id icon) {
    for (NSString *name in @[@"applicationBundleIdentifier", @"leafIdentifier"]) {
        id value = gusing_dockpager_call0(icon, name);
        if ([value isKindOfClass:[NSString class]] && [(NSString *)value containsString:@"."]) {
            return value;
        }
    }
    id application = gusing_dockpager_call0(icon, @"application");
    id bundleID = gusing_dockpager_call0(application, @"bundleIdentifier");
    if ([bundleID isKindOfClass:[NSString class]] && [(NSString *)bundleID length] > 0) {
        return bundleID;
    }
    return nil;
}

// 只认类：SBFolderIcon。
//
// 千万别再拿 respondsToSelector:@selector(folder) 当判据 —— -folder 是 SBIcon 上的
// 父节点访问器，SBApplicationIcon 一样有（返回它所在的那一页），于是每个 App 都会被
// 当成文件夹，进而子图标又全被判成文件夹跳过，最终枚举结果为 0 个。
static BOOL gusing_dockpager_isFolderIcon(id icon) {
    if (!icon) return NO;
    Class folderIconClass = NSClassFromString(@"SBFolderIcon");
    if (folderIconClass && [icon isKindOfClass:folderIconClass]) return YES;
    return [NSStringFromClass([icon class]) containsString:@"FolderIcon"];
}

// 把一个容器（SBFolder / SBIconListModel / 根文件夹）里的图标全部摊平。
static void gusing_dockpager_collectIcons(id node, NSMutableArray *out, NSUInteger depth) {
    if (!node || depth > 2) return;
    for (NSString *name in @[@"allIcons", @"icons"]) {
        NSArray *icons = gusing_dockpager_array(node, name);
        if (icons.count > 0) {
            [out addObjectsFromArray:icons];
            return;
        }
    }
    for (id list in gusing_dockpager_array(node, @"lists")) {
        gusing_dockpager_collectIcons(list, out, depth + 1);
    }
}

static NSMutableDictionary<NSString *, id> *gusing_dockpager_iconCache(void) {
    static NSMutableDictionary *cache;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cache = [NSMutableDictionary dictionary];
    });
    return cache;
}

// 文件夹的身份：优先 SBFolder -uniqueIdentifier（UUID，跨重启稳定）。
// 取不到才退回 leafIdentifier，最后退回显示名 —— 三者依次降级，绝不留空。
static NSString *gusing_dockpager_identityFor(id icon, id folder) {
    id uid = gusing_dockpager_call0(folder, @"uniqueIdentifier");
    if ([uid isKindOfClass:[NSString class]] && [(NSString *)uid length] > 0) return uid;

    id leaf = gusing_dockpager_call0(icon, @"leafIdentifier");
    if ([leaf isKindOfClass:[NSString class]] && [(NSString *)leaf length] > 0) return leaf;

    id name = gusing_dockpager_call0(icon, @"displayName");
    if ([name isKindOfClass:[NSString class]] && [(NSString *)name length] > 0) return name;

    name = gusing_dockpager_call0(folder, @"displayName");
    return [name isKindOfClass:[NSString class]] ? name : nil;
}

NSString *gusing_dockpager_folderIdentityForIcon(id icon) {
    if (!icon) return nil;
    id folder = gusing_dockpager_call0(icon, @"folder");
    if (!folder) return nil;
    return gusing_dockpager_identityFor(icon, folder);
}

static NSArray<NSDictionary *> *gusing_dockpager_enumerateFolders(NSMutableDictionary *iconsOut) {
    Class controllerClass = NSClassFromString(@"SBIconController");
    if (!controllerClass) return @[];
    id controller = gusing_dockpager_call0((id)controllerClass, @"sharedInstance");
    id rootFolder = gusing_dockpager_call0(controller, @"rootFolder");
    if (!rootFolder) return @[];

    // 桌面各页 + Dock。Dock 上也可能是文件夹，一起收。
    NSMutableArray *icons = [NSMutableArray array];
    for (id list in gusing_dockpager_array(rootFolder, @"lists")) {
        NSArray *pageIcons = gusing_dockpager_array(list, @"icons");
        if (pageIcons.count > 0) [icons addObjectsFromArray:pageIcons];
    }
    NSArray *dockIcons = gusing_dockpager_array(gusing_dockpager_call0(rootFolder, @"dock"), @"icons");
    if (dockIcons.count > 0) [icons addObjectsFromArray:dockIcons];

    // 兜底：某些版本 rootFolder.lists 只给出「当前页」，第二页上的文件夹会漏掉。
    // 这时直接问图标模型要全部叶子图标（纯内存，不阻塞）。
    if (icons.count == 0) {
        id model = gusing_dockpager_call0(controller, @"iconModel");
        for (NSString *name in @[@"leafIcons", @"allIcons", @"icons"]) {
            NSArray *all = gusing_dockpager_array(model, name);
            if (all.count > 0) {
                [icons addObjectsFromArray:all];
                break;
            }
        }
    }

    NSMutableArray<NSDictionary *> *folders = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSNumber *> *nameHits = [NSMutableDictionary dictionary];
    NSMutableSet *seenFolders = [NSMutableSet set];   // 同一个文件夹别被两处枚举成两条
    NSMutableSet<NSString *> *usedIDs = [NSMutableSet set];

    for (id icon in icons) {
        if (!gusing_dockpager_isFolderIcon(icon)) continue;
        id folder = gusing_dockpager_call0(icon, @"folder");
        if (!folder) continue;
        NSValue *address = [NSValue valueWithNonretainedObject:folder];
        if ([seenFolders containsObject:address]) continue;
        [seenFolders addObject:address];

        NSString *name = gusing_dockpager_call0(icon, @"displayName");
        if (![name isKindOfClass:[NSString class]] || name.length == 0) {
            name = gusing_dockpager_call0(folder, @"displayName");
        }
        if (![name isKindOfClass:[NSString class]] || name.length == 0) name = @"文件夹";

        NSMutableArray *children = [NSMutableArray array];
        gusing_dockpager_collectIcons(folder, children, 0);

        NSMutableArray<NSString *> *apps = [NSMutableArray array];
        for (id child in children) {
            if (gusing_dockpager_isFolderIcon(child)) continue;   // 暂不展开嵌套文件夹
            NSString *bundleID = gusing_dockpager_iconBundleID(child);
            if (bundleID.length > 0 && ![apps containsObject:bundleID]) [apps addObject:bundleID];

            // 顺手把图标自己的 -displayName 存进名字缓存。这就是桌面上的名字，
            // 比 LaunchServices 更可靠（SpringBoard 里 LS 的 localizedName 经常是 nil）。
            NSString *childName = gusing_dockpager_call0(child, @"displayName");
            if ([childName isKindOfClass:[NSString class]] && childName.length > 0) {
                gusing_dockpager_cacheAppName(bundleID, childName);
            }
        }
        if (apps.count == 0) continue;

        // 身份优先用文件夹自己的 uniqueIdentifier（UUID）：桌面上可以有多个同名
        // 「文件夹」，用「名字 + 出现顺序」编号会随枚举顺序漂移，表现就是拖 A 却显示 B。
        NSString *folderID = gusing_dockpager_identityFor(icon, folder);
        if (folderID.length == 0) {
            // 极老系统没有 uniqueIdentifier：退回名字，并仍然做同名编号。
            NSUInteger hit = [nameHits[name] unsignedIntegerValue];
            nameHits[name] = @(hit + 1);
            folderID = hit == 0 ? name
                                : [NSString stringWithFormat:@"%@#%lu", name, (unsigned long)(hit + 1)];
        }
        // 万一两个文件夹报了同一个身份（不该发生），加后缀区分，避免互相覆盖。
        while ([usedIDs containsObject:folderID]) {
            folderID = [folderID stringByAppendingString:@"#"];
        }
        [usedIDs addObject:folderID];

        [folders addObject:@{@"id": folderID, @"name": name, @"apps": apps}];
        // 快照只写 id/name/apps；图标对象另存一份，真实 Dock 要把文件夹搬进 Dock 时用。
        if (iconsOut && icon) iconsOut[folderID] = icon;
        gusing_dockpager_log(@"[DockPager] 文件夹「%@」→ %lu 个 App", folderID, (unsigned long)apps.count);
    }

    if (folders.count == 0) {
        gusing_dockpager_log(@"[DockPager] 扫描 %lu 个图标，未发现 SBFolderIcon（桌面没有文件夹？）",
                             (unsigned long)icons.count);
    }
    return folders;
}

#pragma mark - 快照

static void gusing_dockpager_writeSnapshot(NSArray<NSDictionary *> *folders) {
    @try {
        NSString *path = gusing_dockpager_foldersSnapshotPath();
        if (path.length == 0) return;
        NSDictionary *snapshot = @{@"folders": folders ?: @[],
                                   @"updated": @([[NSDate date] timeIntervalSince1970])};
        NSData *data = [NSPropertyListSerialization dataWithPropertyList:snapshot
                            format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
        if (!data) return;
        // 内容没变就不写盘，避免每次 Dock 布局都产生 IO。
        NSData *existing = [NSData dataWithContentsOfFile:path];
        if (existing && [existing isEqualToData:data]) return;

        NSString *directory = [path stringByDeletingLastPathComponent];
        [[NSFileManager defaultManager] createDirectoryAtPath:directory
                                 withIntermediateDirectories:YES attributes:nil error:NULL];
        [data writeToFile:path atomically:YES];
    } @catch (__unused NSException *exception) {
    }
}

#pragma mark - 对外

BOOL gusing_dockpager_foldersLoaded(void) {
    @synchronized (gusing_dockpager_appsCache()) {
        return gusing_dockpager_loaded;
    }
}

void gusing_dockpager_refreshFolders(void (^completion)(void)) {
    // 图标模型不是线程安全的：只在主线程遍历（纯内存，实测 75 个图标约 20ms），
    // 但用 refreshing 标志合并同一时间窗内的重复请求，不叠加。
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            gusing_dockpager_refreshFolders(completion);
        });
        return;
    }

    @synchronized (gusing_dockpager_appsCache()) {
        if (gusing_dockpager_refreshing) {
            if (completion) [gusing_dockpager_pendingCompletions() addObject:[completion copy]];
            return;
        }
        gusing_dockpager_refreshing = YES;
    }

    NSArray<NSDictionary *> *folders = nil;
    NSMutableDictionary *icons = [NSMutableDictionary dictionary];
    @try {
        folders = gusing_dockpager_enumerateFolders(icons);
    } @catch (NSException *exception) {
        gusing_dockpager_log(@"[DockPager] 枚举文件夹异常 %@: %@", exception.name, exception.reason);
        folders = nil;
    }

    if (folders) {
        NSMutableDictionary *appsMap = [NSMutableDictionary dictionary];
        NSMutableDictionary *nameMap = [NSMutableDictionary dictionary];
        for (NSDictionary *folder in folders) {
            NSString *folderID = folder[@"id"];
            if (folderID.length == 0) continue;
            appsMap[folderID] = folder[@"apps"] ?: @[];
            nameMap[folderID] = folder[@"name"] ?: folderID;
        }
        @synchronized (gusing_dockpager_appsCache()) {
            [gusing_dockpager_appsCache() setDictionary:appsMap];
            [gusing_dockpager_nameCache() setDictionary:nameMap];
            [gusing_dockpager_iconCache() setDictionary:icons];
            gusing_dockpager_loaded = YES;
        }
        gusing_dockpager_writeSnapshot(folders);
        gusing_dockpager_log(@"[DockPager] 读取到 %lu 个桌面文件夹", (unsigned long)folders.count);
    } else {
        // 枚举失败也标记为「已尝试过」：配置里存了快照，Dock 可以照常渲染，
        // 不能因为异常让 Dock 一直卡在「等文件夹」的状态里反复重试。
        @synchronized (gusing_dockpager_appsCache()) {
            gusing_dockpager_loaded = YES;
        }
    }

    NSArray *pending = nil;
    @synchronized (gusing_dockpager_appsCache()) {
        gusing_dockpager_refreshing = NO;
        pending = [gusing_dockpager_pendingCompletions() copy];
        [gusing_dockpager_pendingCompletions() removeAllObjects];
    }
    if (completion) completion();
    for (void (^callback)(void) in pending) callback();
}

NSArray<NSString *> *gusing_dockpager_folderApps(NSString *folderID) {
    if (folderID.length == 0) return nil;
    @synchronized (gusing_dockpager_appsCache()) {
        return gusing_dockpager_appsCache()[folderID];
    }
}

NSString *gusing_dockpager_folderName(NSString *folderID) {
    if (folderID.length == 0) return nil;
    @synchronized (gusing_dockpager_appsCache()) {
        return gusing_dockpager_nameCache()[folderID];
    }
}

// 老配置里的名字型 id（「文件夹#2」这种）→ 现在的唯一 id。
//
// 匹配顺序：
//   1. 缓存里已经有这个 id → 原样返回（新配置走这条，零成本）；
//   2. 按成员 App 集合精确匹配，唯一命中才用（同名文件夹也能区分开）；
//   3. 按名字匹配，唯一命中才用。
// 全都对不上就返回 nil，让调用方把它当成「文件夹已经不在了」处理。
NSString *gusing_dockpager_resolveFolderIdentity(NSString *identifier,
                                                NSString *name,
                                                NSArray<NSString *> *apps) {
    if (identifier.length == 0) return nil;

    @synchronized (gusing_dockpager_appsCache()) {
        NSDictionary<NSString *, NSArray *> *cache = gusing_dockpager_appsCache();
        if (cache[identifier]) return identifier;

        NSSet *want = [NSSet setWithArray:apps ?: @[]];
        if (want.count > 0) {
            NSString *matched = nil;
            NSUInteger hits = 0;
            for (NSString *fid in cache) {
                NSArray *live = cache[fid] ?: @[];
                if ([[NSSet setWithArray:live] isEqualToSet:want]) {
                    matched = fid;
                    hits++;
                }
            }
            if (hits == 1) return matched;
        }

        if (name.length > 0) {
            NSDictionary<NSString *, NSString *> *names = gusing_dockpager_nameCache();
            NSString *matched = nil;
            NSUInteger hits = 0;
            for (NSString *fid in names) {
                if (![names[fid] isEqualToString:name]) continue;
                if (!cache[fid]) continue;
                matched = fid;
                hits++;
            }
            if (hits == 1) return matched;
        }
    }
    return nil;
}

// 快照里的文件夹 id 是「显示名 + 同名序号」合成出来的，不是 SBFolderIcon 的
// uniqueIdentifier。所以这里用同一套枚举规则回查图标对象，保证 id 对得上。
id gusing_dockpager_folderIconForID(NSString *folderID) {
    if (folderID.length == 0) return nil;

    @synchronized (gusing_dockpager_appsCache()) {
        id cached = gusing_dockpager_iconCache()[folderID];
        if (cached) return cached;
    }
    // 枚举必须走主线程；真实 Dock 的同步本来就在主线程执行。
    if (![NSThread isMainThread]) return nil;

    gusing_dockpager_refreshFolders(nil);

    @synchronized (gusing_dockpager_appsCache()) {
        return gusing_dockpager_iconCache()[folderID];
    }
}
