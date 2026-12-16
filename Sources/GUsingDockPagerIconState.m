#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import "GUsingDockPagerIconState.h"
#import "GUsingDockPagerIconMover.h"
#import "GUsingDockPagerConfig.h"
#import "GUsingDockPagerLog.h"

// SBHIconGridSize = { uint16 columns; uint16 rows; }，按值传递时在 arm64 上
// 就是一个 4 字节的整数（真机读回 4x1 = 0x00010004）。
typedef struct {
    uint16_t columns;
    uint16_t rows;
} GPDockGridSize;

static BOOL g_stateHooksActive = NO;
static BOOL g_insideSave = NO;      // 防重入：我们的保全逻辑自己会触发落盘

// ---- 读格子 ---------------------------------------------------------------

static uint32_t GP_gridRawOf(id model) {
    if (!model) return 0;
    SEL sel = NSSelectorFromString(@"gridSize");
    if (![model respondsToSelector:sel]) return 0;
    @try {
        return ((uint32_t (*)(id, SEL))objc_msgSend)(model, sel);
    } @catch (__unused NSException *exception) {
        return 0;
    }
}

static NSUInteger GP_gridColumnsOf(id model) {
    uint32_t raw = GP_gridRawOf(model);
    return raw ? (NSUInteger)(raw & 0xFFFF) : 0;
}

static NSUInteger GP_iconCountOf(id model) {
    if (!model) return 0;
    SEL sel = NSSelectorFromString(@"icons");
    if (![model respondsToSelector:sel]) return 0;
    @try {
        id icons = ((id (*)(id, SEL))objc_msgSend)(model, sel);
        if ([icons respondsToSelector:@selector(count)]) {
            return ((NSUInteger (*)(id, SEL))objc_msgSend)(icons, @selector(count));
        }
    } @catch (__unused NSException *exception) {
    }
    return 0;
}

// 只在「方法确实存在」时发消息，绝不硬调。
static id GP_obj(id target, NSString *name) {
    if (!target) return nil;
    SEL sel = NSSelectorFromString(name);
    if (![target respondsToSelector:sel]) return nil;
    @try {
        return ((id (*)(id, SEL))objc_msgSend)(target, sel);
    } @catch (__unused NSException *exception) {
        return nil;
    }
}

// ---- 写格子 ---------------------------------------------------------------
//
// 两条路都留着：
//   1. 有 -setGridSize: 就直接调（这台机器上存在，1.5.5 运行时实测有效）；
//   2. 没有就走 KVC 写 _gridSize ivar —— Atria 就是这么干的（它二进制里有
//      "{SBHIconGridSize=ss}" 这个类型编码和 setValue:forKey:，却没有 setGridSize:）。
static BOOL GP_setGridOf(id model, NSUInteger columns, NSUInteger rows) {
    if (!model) return NO;
    if (columns < 1) columns = 1;
    // 这不是容量策略，只是写格子时的绝对防呆闸：容量策略在
    // gusing_dockpager_setDesiredDockCapacity 里（18）。这里留出余量，
    // 好让「只放宽不收窄」在模型里已有更多图标时真能写进去，避免开机 abort。
    if (columns > 40) columns = 40;
    if (rows < 1) rows = 1;
    uint32_t raw = (uint32_t)(columns & 0xFFFF) | ((uint32_t)(rows & 0xFFFF) << 16);

    SEL sel = NSSelectorFromString(@"setGridSize:");
    if ([model respondsToSelector:sel]) {
        @try {
            ((void (*)(id, SEL, uint32_t))objc_msgSend)(model, sel, raw);
            return YES;
        } @catch (__unused NSException *exception) {
        }
    }

    @try {
        GPDockGridSize size = { (uint16_t)columns, (uint16_t)rows };
        NSValue *value = [NSValue valueWithBytes:&size objCType:"{SBHIconGridSize=ss}"];
        [model setValue:value forKey:@"gridSize"];
        return YES;
    } @catch (__unused NSException *exception) {
        return NO;
    }
}

// 从 rootFolder 直接拿 Dock 的列表模型。
// 开机做一致性检查的那一刻，SBIconController 可能还在初始化，
// 全局查找（gusing_dockpager_dockListModel）不一定走得通 —— 但检查函数的
// 第一个参数就是 rootFolder，从它身上拿 dock 是稳的。
static id GP_dockModelFromFolder(id folder) {
    id dock = GP_obj(folder, @"dock");
    if (!dock) return nil;
    NSString *cls = NSStringFromClass([dock class]);
    if ([cls rangeOfString:@"ListModel"].location != NSNotFound) return dock;
    return GP_obj(dock, @"model");
}

static BOOL GP_syncGridForDock(id dock) {
    if (!dock) return NO;

    NSUInteger used = GP_iconCountOf(dock);
    NSUInteger want = gusing_dockpager_desiredDockCapacity();
    if (want < 4) want = 4;
    if (want > 18) want = 18;
    // 只放宽、不收窄：格子比图标少就是下次开机 abort 的种子。
    // 万一模型里已经躺着超过策略上限的图标（旧版本留下的），格子必须跟着它，
    // 宁可这一排挤一点，也不能少格子。
    if (want < used) want = used;

    NSUInteger current = GP_gridColumnsOf(dock);
    if (current >= want) return YES;

    BOOL ok = GP_setGridOf(dock, want, 1);
    if (ok) {
        gusing_dockpager_log(@"[DockPager] Dock 格子 %lux1 → %lux1（已用 %lu 个）",
                             (unsigned long)current, (unsigned long)want,
                             (unsigned long)used);
    } else {
        gusing_dockpager_log(@"[DockPager] Dock 格子放宽失败（%lu → %lu），模型可能没有格子接口",
                             (unsigned long)current, (unsigned long)want);
    }
    return ok;
}

NSUInteger gusing_dockpager_dockGridColumns(void) {
    return GP_gridColumnsOf(gusing_dockpager_dockListModel());
}

BOOL gusing_dockpager_syncDockGridSize(void) {
    @try {
        return GP_syncGridForDock(gusing_dockpager_dockListModel());
    } @catch (NSException *exception) {
        gusing_dockpager_log(@"[DockPager] 对齐 Dock 格子异常 %@: %@", exception.name, exception.reason);
        return NO;
    }
}

// ---- 启动一致性检查：先对格子，再让系统查 --------------------------------

static void (*g_origCheckConsistency)(id, SEL, id, unsigned long long) = NULL;

static void GP_hookCheckConsistency(id self, SEL _cmd, id folder, unsigned long long options) {
    @try {
        // 关键顺序：系统还没开始往格子里塞图标，先把格子放大到装得下。
        // 这一步就是 Atria 的 _atriaUpdateModelGridSizes 在开机时要干的事。
        id dock = GP_dockModelFromFolder(folder) ?: gusing_dockpager_dockListModel();
        GP_syncGridForDock(dock);

        NSUInteger used = GP_iconCountOf(dock);
        NSUInteger columns = GP_gridColumnsOf(dock);
        if (dock && columns > 0 && used > columns) {
            // 格子怎么都放大不了（模型换了接口）：宁可把多出来的搬回桌面，
            // 也绝不能让系统带着 6 个图标去排 4 个格子 —— 那是 abort。
            gusing_dockpager_log(@"[DockPager] 开机发现 Dock 超格（%lu 个图标 / %lu 格），先搬回桌面",
                                 (unsigned long)used, (unsigned long)columns);
            gusing_dockpager_trimDockModelTo(columns);
        }
    } @catch (NSException *exception) {
        gusing_dockpager_log(@"[DockPager] 开机对格子异常 %@: %@", exception.name, exception.reason);
    }

    if (!g_origCheckConsistency) return;
    @try {
        g_origCheckConsistency(self, _cmd, folder, options);
    } @catch (NSException *exception) {
        // 格子已经对过了还抛，说明不是 Dock 的问题（多半是桌面某页塞太多）。
        // 这里仍然兜住，不让一次异常把 SpringBoard 带走。
        gusing_dockpager_log(@"[DockPager] 一致性检查仍抛异常（已拦下）：%@", exception.reason);
    }
}

// ---- 落盘：关插件/卸载之前把 Dock 收干净 ----------------------------------

static BOOL (*g_origSaveIconState)(id, SEL, id, NSError **) = NULL;

static BOOL GP_hookSaveIconState(id self, SEL _cmd, id state, NSError **error) {
    // 落盘通常在后台队列上跑。图标模型不是线程安全的，在后台改它会把 SpringBoard
    // 直接写崩 —— 这里只做「主线程上顺手补一下」，后台调用一律原样放行。
    // 关插件时的收尾不靠这里：-gusing_dockpager_restoreNativeDock 本身就在主线程做。
    if (!g_insideSave && [NSThread isMainThread]) {
        g_insideSave = YES;
        @try {
            // 1.6.1：只对齐格子，**不动图标**。
            //
            // 以前这里是「插件关掉就把 Dock 压回 4 个再落盘」。问题是 isEnabled
            // 在启动早期可能一时读到 NO，而落盘很频繁 —— 一次误判就会把用户的图标
            // 搬回桌面，下一帧又搬回来，屏幕上是「图标自己乱窜」。
            // 现在无论如何都只放宽格子：格子 ≥ 图标数，下次开机就排得开；
            // 真要卸插件，%ctor 里的启动循环检测会把磁盘上的 IconState 收干净。
            gusing_dockpager_syncDockGridSize();
        } @catch (NSException *exception) {
            gusing_dockpager_log(@"[DockPager] 落盘前保全异常 %@: %@", exception.name, exception.reason);
        }
        g_insideSave = NO;
    }
    return g_origSaveIconState ? g_origSaveIconState(self, _cmd, state, error) : YES;
}

// ---- 最后一道保险：直接修磁盘上的 IconState.plist -------------------------
//
// 为什么需要动文件：一致性检查跑在系统自己初始化图标模型的时候，钩子要是没赶上
// （类没加载完 / 插件被禁用 / 已经卸载），那就没有任何运行时手段能拦。
// 而「Dock 里 6 个图标 + 4 个格子」是死循环：每次开机都崩，插件再也没有机会跑第二次。
// 唯一能跳出循环的办法，就是在系统读文件之前把文件本身改回能排的版本。
BOOL gusing_dockpager_repairIconStateOnDisk(NSUInteger limit) {
    if (limit < 4) limit = 4;
    if (limit > 12) limit = 12;
    @try {
        NSString *path = @"/var/mobile/Library/SpringBoard/IconState.plist";
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:path]) {
            gusing_dockpager_log(@"[DockPager] 找不到 %@，无法修", path);
            return NO;
        }
        NSMutableDictionary *plist = [NSMutableDictionary dictionaryWithContentsOfFile:path];
        if (!plist) return NO;

        id dock = plist[@"dock"];
        if (![dock isKindOfClass:[NSArray class]]) {
            gusing_dockpager_log(@"[DockPager] IconState 里没有 dock 数组，跳过");
            return NO;
        }
        NSArray *items = (NSArray *)dock;
        if (items.count <= limit) return NO;

        NSString *backup = [path stringByAppendingString:@".dockpager.bak"];
        if (![fm fileExistsAtPath:backup]) {
            [fm copyItemAtPath:path toPath:backup error:NULL];
        }
        plist[@"dock"] = [items subarrayWithRange:NSMakeRange(0, limit)];
        BOOL ok = [plist writeToFile:path atomically:YES];
        gusing_dockpager_log(@"[DockPager] 磁盘救急：Dock %lu → %lu 个（%@），备份 %@",
                             (unsigned long)items.count, (unsigned long)limit,
                             ok ? @"已写入" : @"写入失败", backup);
        return ok;
    } @catch (NSException *exception) {
        gusing_dockpager_log(@"[DockPager] 修 IconState 异常 %@: %@", exception.name, exception.reason);
        return NO;
    }
}

// ---- 安装 -----------------------------------------------------------------

BOOL gusing_dockpager_iconStateHooksActive(void) {
    return g_stateHooksActive;
}

BOOL gusing_dockpager_installIconStateHooks(void) {
    static BOOL consistencyDone = NO;
    static BOOL saveDone = NO;
    static BOOL loggedMissing = NO;

    if (!consistencyDone) {
        Class modelCls = objc_getClass("SBHIconModel");
        if (modelCls) {
            Method method = class_getInstanceMethod(
                modelCls,
                sel_registerName("checkModelConsistencyInRootFolder:listGridCellInfoOptions:"));
            if (method && method_getNumberOfArguments(method) == 4) {
                const char *types = method_getTypeEncoding(method);
                if (types && types[0] == 'v') {
                    g_origCheckConsistency = (void *)method_getImplementation(method);
                    method_setImplementation(method, (IMP)GP_hookCheckConsistency);
                    consistencyDone = YES;
                    gusing_dockpager_log(@"[DockPager] 启动一致性钩子已装（检查前先对 Dock 格子）");
                } else {
                    gusing_dockpager_log(@"[DockPager] 一致性检查签名不符，跳过：%s", types ?: "?");
                }
            }
        }
    }

    if (!saveDone) {
        Class storeCls = objc_getClass("SBDefaultIconModelStore");
        if (storeCls) {
            Method method = class_getInstanceMethod(storeCls,
                                                    sel_registerName("saveCurrentIconState:error:"));
            if (method && method_getNumberOfArguments(method) == 4) {
                const char *types = method_getTypeEncoding(method);
                if (types && (types[0] == 'B' || types[0] == 'v')) {
                    g_origSaveIconState = (void *)method_getImplementation(method);
                    method_setImplementation(method, (IMP)GP_hookSaveIconState);
                    saveDone = YES;
                    gusing_dockpager_log(@"[DockPager] 图标状态落盘钩子已装");
                } else {
                    gusing_dockpager_log(@"[DockPager] 落盘钩子签名不符，跳过：%s", types ?: "?");
                }
            }
        }
    }

    if (!consistencyDone && !loggedMissing) {
        loggedMissing = YES;
        gusing_dockpager_log(@"[DockPager] 还没拿到 SBHIconModel，稍后重试装一致性钩子");
    }

    g_stateHooksActive = consistencyDone;
    return consistencyDone;
}
