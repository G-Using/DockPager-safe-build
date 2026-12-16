#import "GUsingDockPagerIconMover.h"
#import "GUsingDockPagerIconState.h"
#import "GUsingDockPagerConfig.h"
#import "GUsingDockPagerLog.h"
#import "GUsingDockPagerNativeIcon.h"
#import <objc/runtime.h>
#import <objc/message.h>
#import <UIKit/UIKit.h>

// ---- 安全的私有 API 调用 -------------------------------------------------
// 一律先 respondsToSelector 预检：iOS 各版本这些私有方法名变过好几次，
// 不存在时只是「这条路走不通」，绝对不能向 SpringBoard 抛 unrecognized selector。

static id GP_send(id target, NSString *name) {
    if (!target) return nil;
    SEL sel = NSSelectorFromString(name);
    if (![target respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(target, sel);
}

// 返回 BOOL 的调用一律改用下面的 void 版本 + 回读模型校验：
// 这些私有方法在 iOS 16 上有的返回 BOOL、有的是 void，按 BOOL 接只会拿到寄存器垃圾。

static id GP_idObjIdx(id target, NSString *name, id arg, NSUInteger index) {
    if (!target || !arg) return nil;
    SEL sel = NSSelectorFromString(name);
    if (![target respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL, id, NSUInteger))objc_msgSend)(target, sel, arg, index);
}

static id GP_idObjIdxOptions(id target, NSString *name, id arg, NSUInteger index, NSUInteger options) {
    if (!target || !arg) return nil;
    SEL sel = NSSelectorFromString(name);
    if (![target respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL, id, NSUInteger, NSUInteger))objc_msgSend)(target, sel, arg, index, options);
}

static id GP_idObj(id target, NSString *name, id arg) {
    if (!target || !arg) return nil;
    SEL sel = NSSelectorFromString(name);
    if (![target respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL, id))objc_msgSend)(target, sel, arg);
}

static id GP_idObjOptions(id target, NSString *name, id arg, NSUInteger options) {
    if (!target || !arg) return nil;
    SEL sel = NSSelectorFromString(name);
    if (![target respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL, id, NSUInteger))objc_msgSend)(target, sel, arg, options);
}

static id GP_idObjIdxIdx(id target, NSString *name, id arg, NSUInteger index, NSUInteger options) {
    if (!target || !arg) return nil;
    SEL sel = NSSelectorFromString(name);
    if (![target respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL, id, NSUInteger, NSUInteger))objc_msgSend)(target, sel, arg, index, options);
}

static void GP_voidObjOptions(id target, NSString *name, id arg, NSUInteger options) {
    if (!target || !arg) return;
    SEL sel = NSSelectorFromString(name);
    if (![target respondsToSelector:sel]) return;
    ((void (*)(id, SEL, id, NSUInteger))objc_msgSend)(target, sel, arg, options);
}

static void GP_voidObj(id target, NSString *name, id arg) {
    if (!target || !arg) return;
    SEL sel = NSSelectorFromString(name);
    if (![target respondsToSelector:sel]) return;
    ((void (*)(id, SEL, id))objc_msgSend)(target, sel, arg);
}

static void GP_void(id target, NSString *name) {
    if (!target) return;
    SEL sel = NSSelectorFromString(name);
    if (![target respondsToSelector:sel]) return;
    ((void (*)(id, SEL))objc_msgSend)(target, sel);
}

// 模型层的 addIcon:toListModel: 之类，返回值在 iOS 16 上时而是 BOOL、时而根本没有
// （void），按 BOOL 接只会拿到寄存器里的垃圾，把「其实搬成功了」误判成失败。
// 所以一律用 void 签名去调，成败只靠「调完之后重新读模型」来判断。
static void GP_callVoid2(id target, NSString *name, id arg1, id arg2) {
    if (!target || !arg1 || !arg2) return;
    SEL sel = NSSelectorFromString(name);
    if (![target respondsToSelector:sel]) return;
    ((void (*)(id, SEL, id, id))objc_msgSend)(target, sel, arg1, arg2);
}

static void GP_callVoid3(id target, NSString *name, id arg1, id arg2, NSUInteger value) {
    if (!target || !arg1 || !arg2) return;
    SEL sel = NSSelectorFromString(name);
    if (![target respondsToSelector:sel]) return;
    ((void (*)(id, SEL, id, id, NSUInteger))objc_msgSend)(target, sel, arg1, arg2, value);
}

static void GP_callVoid4(id target, NSString *name, id arg1, id arg2,
                         NSUInteger value1, NSUInteger value2) {
    if (!target || !arg1 || !arg2) return;
    SEL sel = NSSelectorFromString(name);
    if (![target respondsToSelector:sel]) return;
    ((void (*)(id, SEL, id, id, NSUInteger, NSUInteger))objc_msgSend)(target, sel, arg1, arg2, value1, value2);
}

static id GP_iconController(void);   // 定义在后面，先用后声明
static BOOL GP_finishDockMove(id icon, id dockModel);   // 同上
static NSInteger GP_iconRegistration(id icon);          // 同上（1 已登记 / 0 未登记 / -1 判断不了）
static BOOL GP_removeFromDockModel(id icon);            // 同上
static BOOL GP_addIconToDesktopPages(id icon, NSDictionary *origin);   // 同上
static void GP_forceDockModelCapacity(id dockModel, NSUInteger capacity);   // 同上
static void GP_noteMoveFailure(NSString *bundleID, NSString *reason);       // 同上
static NSUInteger GP_dockCapacity(id dockModel);                            // 同上

static NSArray *GP_icons(id listModel) {
    id value = GP_send(listModel, @"icons");
    return [value isKindOfClass:[NSArray class]] ? value : nil;
}

// 图标是否仍被 SBIconModel 登记着。搬完自检用：
// 列表里有、但 model.allIcons 里没有 = 孤儿预备役，下次启动一致性检查可能直接断言。
// 查不到 allIcons 就当「无法判定」，返回 YES，不误撤。
static BOOL GP_iconRegisteredInModel(id icon) {
    if (!icon) return NO;
    @try {
        id model = GP_send(GP_iconController(), @"model");
        NSArray *all = GP_send(model, @"allIcons");
        if (![all isKindOfClass:[NSArray class]]) return YES;
        return [all containsObject:icon];
    } @catch (__unused NSException *exception) {
        return YES;
    }
}

// 在某个列表模型里按 bundle id 找「模型里真正装着的那一个」图标实例。
//
// 为什么不能只用 expectedIconForDisplayIdentifier: 拿到的那个：图标状态被重载
// （saveIconState、Dock 内数目变化之后都可能发生）时，模型里会换成新的 SBIcon，
// 这时拿旧实例去做 containsObject: / removeIcon: 都是空转 —— 第 2 个移出没反应
// 很大程度就是这个原因。搬动一定要操作列表里那一个。
static id GP_iconInListByLeaf(id listModel, NSString *bundleID) {
    if (!listModel || bundleID.length == 0) return nil;
    for (id icon in GP_icons(listModel)) {
        NSString *leaf = GP_send(icon, @"leafIdentifier");
        if ([leaf isKindOfClass:[NSString class]] && [leaf isEqualToString:bundleID]) return icon;
    }
    return nil;
}

static id GP_rootFolder(void);   // 定义在后面，先用后声明

// 递归收集「桌面所有页 + 所有文件夹里」的列表模型。
//
// 之前只扫 rootFolder.lists —— 桌面页都在里面，但**文件夹里的 App 不在**。
// 日志里「搬移失败：图标不在任何列表里」就是这些：用户在设置里挑的 App
// 很可能躺在某个文件夹里，插件却认为它不存在，于是永远搬不进 Dock。
static NSArray *GP_allListsDeep(void) {
    NSMutableArray *out = [NSMutableArray array];
    NSMutableArray *folders = [NSMutableArray array];
    id root = GP_rootFolder();
    if (!root) return out;
    [folders addObject:root];

    NSUInteger guard = 0;
    while (folders.count > 0 && guard < 200) {
        guard++;
        id folder = folders.firstObject;
        [folders removeObjectAtIndex:0];
        NSArray *lists = GP_send(folder, @"lists");
        if (![lists isKindOfClass:[NSArray class]]) continue;
        for (id list in lists) {
            [out addObject:list];
            for (id icon in GP_icons(list)) {
                if (![NSStringFromClass([icon class]) containsString:@"Folder"]) continue;
                id sub = GP_send(icon, @"folder");
                if (sub && sub != folder) [folders addObject:sub];
            }
        }
    }
    return out;
}

// 在整棵图标树里按 bundle id 找模型里真正装着的那一个实例。
static id GP_iconInAnyListByLeaf(NSString *bundleID) {
    if (bundleID.length == 0) return nil;
    for (id list in GP_allListsDeep()) {
        id icon = GP_iconInListByLeaf(list, bundleID);
        if (icon) return icon;
    }
    return nil;
}

// ---- 取模型 --------------------------------------------------------------

static id GP_iconForBundle(NSString *bundleID);   // 定义在后面，先用后声明
static BOOL GP_folderIsUserDesktopFolder(id folder, id dockModel);   // 同上
static BOOL GP_iconHasHome(id icon);                                 // 同上

static id GP_iconController(void) {
    Class cls = NSClassFromString(@"SBIconController");
    return GP_send((id)cls, @"sharedInstance");
}

static id GP_rootFolder(void) {
    return GP_send(GP_iconController(), @"rootFolder");
}

static __unsafe_unretained id g_dockModel = nil;
static NSTimeInterval g_dockModelStamp = 0;

// Dock 容量（真搬移的前提）。0 表示还没设置，按 18 算。
// 上限 18：翻页 6 格 × 3 页。再大意义不大，Dock 列表越大系统布局负担越重。
static NSUInteger g_desiredDockCapacity = 0;
static BOOL g_dockCapacityHookActive = NO;

void gusing_dockpager_setDesiredDockCapacity(NSUInteger capacity) {
    // 1.6.0 起容量不再是「敢不敢」的问题，而是「格子对齐了没有」的问题。
    //
    // 1.5.5 的教训：运行时把格子从 4 放宽到 6、图标插进去、IconState 存了 6 条，
    // 下次开机列表按布局重建、格子回到 4，一致性检查
    //   -[SBHIconModel checkModelConsistencyInRootFolder:listGridCellInfoOptions:]
    // 往 4 个格子里塞 6 个 → bestGridCellIndexForInsertingIcon: 断言 → abort
    // → 无限安全模式（2026-11-17 22:57 连崩三次）。
    //
    // 现在由 GUsingDockPagerIconState 在**那次检查之前**把 Dock 格子对齐到图标数
    // （Atria 的 _atriaUpdateModelGridSizes 同一套路），所以这里可以正常记录目标容量。
    // 1.7.6 以前封 12，正好卡死「12 个就放不进去」。改为 18（6 格 × 3 页）。
    if (capacity < 4) capacity = 4;
    if (capacity > 18) capacity = 18;
    g_desiredDockCapacity = capacity;
}

NSUInteger gusing_dockpager_desiredDockCapacity(void) {
    // 没设置过就是 4（系统原生）。设置面板里选 5/6 才会更大。
    return g_desiredDockCapacity >= 4 ? g_desiredDockCapacity : 4;
}

void gusing_dockpager_noteDockCapacityHook(BOOL active) {
    g_dockCapacityHookActive = active;
}

// Dock 的图标列表模型。路线按可靠性从高到低：
//   1. SBRootFolder.dock（SBDockIconListView）的 -model
//   2. SBIconController -model（SBIconModel）上的 listModelForDock
//   3. rootFolder.lists 里类名带 Dock 的那个 list model
id gusing_dockpager_dockListModel(void) {
    @try {
        id dock = GP_send(GP_rootFolder(), @"dock");
        if (dock) {
            // iOS 16 上 rootFolder.dock 本身就可能是那个 SBIconListModel
            // （它自带 icons / insertIcon:atIndex:），此时再问它要 -model 是拿不到的，
            // 老代码就卡在这一步，整条搬移路径直接断了。
            NSString *cls = NSStringFromClass([dock class]);
            if ([cls containsString:@"ListModel"]) return dock;

            id model = GP_send(dock, @"model");
            if (model) return model;
        }

        id iconModel = GP_send(GP_iconController(), @"model");
        for (NSString *name in @[@"listModelForDock", @"dockListModel"]) {
            id candidate = GP_send(iconModel, name);
            if (candidate) return candidate;
        }

        // 最后一招：rootFolder.lists 里找。Dock 的那个列表模型在部分版本上就是
        // 最后一个元素，或者类名带 Dock。
        // 注意这里只认「列表模型」类名，不能拿 SBDockIconListView 顶替 ——
        // 往 view 上 insertIcon 是 UI 层行为，改不到模型，还可能留副作用。
        NSArray *lists = GP_send(GP_rootFolder(), @"lists");
        if ([lists isKindOfClass:[NSArray class]]) {
            for (id item in lists) {
                NSString *cls = NSStringFromClass([item class]);
                if ([cls containsString:@"Dock"] && [cls containsString:@"ListModel"]) return item;
            }
        }
    } @catch (__unused NSException *exception) {
    }
    return nil;
}

// 给 hook 的热路径用：不重新走一遍模型查找，只跟缓存比。缓存 30 秒过期，
// 这样 Dock 视图被重建后也能自己跟上。
BOOL gusing_dockpager_isDockListModel(id model) {
    if (!model) return NO;
    if (g_dockModel && model == g_dockModel) return YES;   // 热路径：命中就直接返回
    // 缓存还有效、而且明确是**别的**对象 → 直接判否。
    // 不然后面每问一次桌面页的列表都得把 Dock 模型重新查一遍，
    // 而 isFull / allowsAddingIcon: 在一次布局里会被问几百次。
    NSTimeInterval probe = [[NSProcessInfo processInfo] systemUptime];
    if (g_dockModel && g_dockModelStamp > 0 && probe - g_dockModelStamp < 30.0) return NO;

    // 没命中或缓存过期才去查模型。查询本身会走几个 respondsToSelector，
    // 所以这里加防重入 + 失败退避，避免在图标模型初始化期间被反复调用。
    static BOOL resolving = NO;
    static NSTimeInterval retryAfter = 0;
    NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
    if (resolving || now < retryAfter) return NO;

    resolving = YES;
    @try {
        id fresh = gusing_dockpager_dockListModel();
        if (fresh) {
            g_dockModel = fresh;
            g_dockModelStamp = now;
            return model == fresh;
        }
        retryAfter = now + 5.0;
    } @catch (__unused NSException *exception) {
        retryAfter = now + 5.0;
    } @finally {
        resolving = NO;
    }
    return NO;
}

// ---- Dock 容量钩子（运行时安装）-------------------------------------------
//
// 之前靠 Logos 的 %init 在 %ctor 里装。问题是 %ctor 跑的时候 SpringBoardHome
// 可能还没加载，objc_getClass("SBIconListModel") 拿到 nil 就整组跳过，而且
// 之后再也没有第二次机会 —— 容量一直是 4，真搬移永远被闸门挡住，
// 用户看到的现象就是「拖进 Dock 了，但桌面上还留着幽灵图标」。
//
// 改成 method_setImplementation：类在就装，随时可以重复调用（幂等）。
//
// 1.5.5：钩子从「只钩 SBIconListModel」扩到**所有** *IconListModel 类。
//
// 原因：Dock 用的列表模型在 iOS 16.5 上是一个子类（SBDockIconListModel 一族）。
// 子类如果自己实现了 maxNumberOfIcons / isFull / allowsAddingIcon:，那么
// method_setImplementation 打在基类 SBIconListModel 上根本不会被调用 ——
// 容量读出来还是 4，第 5 个图标永远插不进去。日志里「加 6 个 → 只成功 4 个」
// 就是它。现在按类逐个 hook（只 hook 真正实现了这个方法的类，
// 避免同一个 IMP 被钩两次），命中 Dock 模型时返回放宽后的容量。
typedef struct {
    char cls[64];
    char sel[48];
    IMP  imp;
} GPHookEntry;

static GPHookEntry g_hookEntries[64];
static size_t g_hookEntryCount = 0;

static IMP g_origRootMaxIconCountForDock = NULL;
static IMP g_origModelMaxIconCountForDock = NULL;

// 这个 IMP 是从哪个类的实现上扒下来的：按「实际类 → 父类」顺序找，
// 第一个命中我们 hook 过的类的那个，就是当前正在跑的实现。
static IMP GP_originalImplementationFor(id self, SEL _cmd) {
    if (!self || !_cmd) return NULL;
    for (Class cls = object_getClass(self); cls; cls = class_getSuperclass(cls)) {
        const char *name = class_getName(cls);
        if (!name) continue;
        for (size_t i = 0; i < g_hookEntryCount; i++) {
            if (strcmp(g_hookEntries[i].cls, name) != 0) continue;
            if (!sel_isEqual(sel_registerName(g_hookEntries[i].sel), _cmd)) continue;
            return g_hookEntries[i].imp;
        }
    }
    return NULL;
}

static BOOL GP_rememberHook(const char *clsName, const char *selName, IMP original) {
    if (!clsName || !selName || !original) return NO;
    if (g_hookEntryCount >= sizeof(g_hookEntries) / sizeof(g_hookEntries[0])) return NO;
    GPHookEntry *entry = &g_hookEntries[g_hookEntryCount++];
    snprintf(entry->cls, sizeof(entry->cls), "%s", clsName);
    snprintf(entry->sel, sizeof(entry->sel), "%s", selName);
    entry->imp = original;
    return YES;
}

static unsigned long long GP_capacityOverride(id self, unsigned long long native) {
    @try {
        if (gusing_dockpager_isDockListModel(self)) {
            unsigned long long want = (unsigned long long)gusing_dockpager_desiredDockCapacity();
            if (want > native) return want;
        }
    } @catch (__unused NSException *exception) {
    }
    return native;
}

// 列表模型的容量 getter（名字在 iOS 15~16 上就这几种）。
static unsigned long long GP_hookListModelCapacity(id self, SEL _cmd) {
    unsigned long long native = 0;
    IMP original = GP_originalImplementationFor(self, _cmd);
    if (original) native = ((unsigned long long (*)(id, SEL))original)(self, _cmd);
    return GP_capacityOverride(self, native);
}

// 「满了没有」。Dock 模型按放宽后的容量算，其它列表原样返回。
static BOOL GP_hookListModelIsFull(id self, SEL _cmd) {
    IMP original = GP_originalImplementationFor(self, _cmd);
    BOOL native = original ? ((BOOL (*)(id, SEL))original)(self, _cmd) : NO;
    @try {
        if (gusing_dockpager_isDockListModel(self)) {
            NSUInteger used = [GP_icons(self) count];
            return used >= gusing_dockpager_desiredDockCapacity();
        }
    } @catch (__unused NSException *exception) {
    }
    return native;
}

// 「允不允许把这个图标加进来」。这是 insertIcon 之前的最后一道闸门。
static BOOL GP_hookListModelAllowsAdding(id self, SEL _cmd, id icon) {
    IMP original = GP_originalImplementationFor(self, _cmd);
    BOOL native = original ? ((BOOL (*)(id, SEL, id))original)(self, _cmd, icon) : YES;
    @try {
        if (gusing_dockpager_isDockListModel(self)) {
            NSUInteger used = [GP_icons(self) count];
            if (used < gusing_dockpager_desiredDockCapacity()) return YES;
            return native;
        }
    } @catch (__unused NSException *exception) {
    }
    return native;
}

// 把所有 *IconListModel 类上的容量相关方法都挂上（幂等，装过的跳过）。
static NSUInteger GP_installListModelHooks(void) {
    static NSMutableSet<NSString *> *installed = nil;
    if (!installed) installed = [NSMutableSet set];

    int count = objc_getClassList(NULL, 0);
    if (count <= 0) return 0;
    Class *classes = (Class *)malloc(sizeof(Class) * (size_t)count);
    if (!classes) return 0;
    count = objc_getClassList(classes, count);

    NSUInteger hooked = 0;
    for (int i = 0; i < count; i++) {
        Class cls = classes[i];
        const char *name = class_getName(cls);
        if (!name || !strstr(name, "IconListModel")) continue;

        unsigned int methodCount = 0;
        Method *methods = class_copyMethodList(cls, &methodCount);
        if (!methods) continue;
        for (unsigned int m = 0; m < methodCount; m++) {
            const char *selName = sel_getName(method_getName(methods[m]));
            if (!selName) continue;
            IMP hook = NULL;
            if (strcmp(selName, "maxNumberOfIcons") == 0
                || strcmp(selName, "maxIconCount") == 0
                || strcmp(selName, "iconCountLimit") == 0
                || strcmp(selName, "maximumNumberOfIcons") == 0) {
                hook = (IMP)GP_hookListModelCapacity;
            } else if (strcmp(selName, "isFull") == 0) {
                hook = (IMP)GP_hookListModelIsFull;
            } else if (strcmp(selName, "allowsAddingIcon:") == 0) {
                hook = (IMP)GP_hookListModelAllowsAdding;
            }
            if (!hook) continue;

            NSString *key = [NSString stringWithFormat:@"%s-%s", name, selName];
            if ([installed containsObject:key]) continue;

            IMP previous = method_setImplementation(methods[m], hook);
            if (!previous) continue;
            if (!GP_rememberHook(name, selName, previous)) {
                method_setImplementation(methods[m], previous);
                continue;
            }
            [installed addObject:key];
            hooked++;
            gusing_dockpager_log(@"[DockPager] Dock 容量钩子已装：%s -%s", name, selName);
        }
        free(methods);
    }
    free(classes);
    return hooked;
}

// SBRootFolder / SBHIconModel 上的 -maxIconCountForDock 才是「能不能再往 Dock 放一个」
// 的真正闸门（实测原生返回 4）。只放宽 SBIconListModel -maxNumberOfIcons 是不够的：
// 用户把第 5 个 App 拖到 Dock 时，系统先问 rootFolder 的 maxIconCountForDock，
// 拿到 4、发现已经满了，直接把图标弹回桌面 —— 这就是「拉 app 拖不进 Dock」。
// 这两个 getter 只服务于 Dock，放宽它们不会影响桌面各页的容量。
static unsigned long long GP_rootCapacityOverride(id self, SEL _cmd, IMP original) {
    unsigned long long native = original
        ? ((unsigned long long (*)(id, SEL))original)(self, _cmd) : 0;
    @try {
        unsigned long long want = (unsigned long long)gusing_dockpager_desiredDockCapacity();
        if (want > native) return want;
    } @catch (__unused NSException *exception) {
    }
    return native;
}

static unsigned long long GP_hookRootMaxIconCountForDock(id self, SEL _cmd) {
    return GP_rootCapacityOverride(self, _cmd, g_origRootMaxIconCountForDock);
}

static unsigned long long GP_hookModelMaxIconCountForDock(id self, SEL _cmd) {
    return GP_rootCapacityOverride(self, _cmd, g_origModelMaxIconCountForDock);
}

// 幂等安装。类可能在 %ctor 之后才加载，所以调用方每次进来都可以再试一遍。
BOOL gusing_dockpager_installDockCapacityHook(void) {
    static BOOL installedListModels = NO;
    if (!installedListModels) {
        NSUInteger hooked = GP_installListModelHooks();
        if (hooked > 0) installedListModels = YES;
    }

    // 「还能不能往 Dock 里放」的另一个闸门。漏了这两个，用户的第 5 个图标就拖不进来。
    if (!g_origRootMaxIconCountForDock || !g_origModelMaxIconCountForDock) {
        struct { const char *clsName; const char *name; IMP hook; IMP *slot; } dockGates[] = {
            { "SBRootFolder", "maxIconCountForDock", (IMP)GP_hookRootMaxIconCountForDock,
              &g_origRootMaxIconCountForDock },
            { "SBHIconModel", "maxIconCountForDock", (IMP)GP_hookModelMaxIconCountForDock,
              &g_origModelMaxIconCountForDock },
        };
        for (size_t i = 0; i < sizeof(dockGates) / sizeof(dockGates[0]); i++) {
            if (*dockGates[i].slot) continue;
            Class gateCls = objc_getClass(dockGates[i].clsName);
            if (!gateCls) continue;
            Method method = class_getInstanceMethod(gateCls, sel_registerName(dockGates[i].name));
            if (!method) continue;
            IMP previous = method_setImplementation(method, dockGates[i].hook);
            if (!previous) continue;
            *dockGates[i].slot = previous;
            gusing_dockpager_log(@"[DockPager] Dock 容量钩子已装：%s -%s",
                                 dockGates[i].clsName, dockGates[i].name);
        }
    }

    if (!installedListModels) return NO;
    gusing_dockpager_noteDockCapacityHook(YES);
    return YES;
}

// 找「这个图标现在住在哪个列表里」。桌面各页、文件夹内页、Dock 都可能是它的家。
static id GP_listModelContaining(id icon) {
    if (!icon) return nil;
    @try {
        for (id listModel in GP_allListsDeep()) {
            if ([GP_icons(listModel) containsObject:icon]) return listModel;
        }
        id rootFolder = GP_rootFolder();
        if (rootFolder && [GP_icons(rootFolder) containsObject:icon]) return rootFolder;
    } @catch (__unused NSException *exception) {
    }
    return nil;
}

// 改模型之前先把当前布局备份一份。只备份一次（第一次动手之前的那个状态），
// 万一模型被改坏，还能从这个文件恢复，不至于把用户的桌面布局整套弄丢。
static void GP_backupIconStateIfNeeded(void) {
    static BOOL checked = NO;
    if (checked) return;
    checked = YES;
    @try {
        NSString *src = @"/var/mobile/Library/SpringBoard/IconState.plist";
        NSString *dst = @"/var/mobile/Library/Logs/DockPager.IconState.before.plist";
        NSFileManager *fm = [NSFileManager defaultManager];
        if ([fm fileExistsAtPath:dst]) return;
        if (![fm fileExistsAtPath:src]) return;
        [fm createDirectoryAtPath:@"/var/mobile/Library/Logs" withIntermediateDirectories:YES attributes:nil error:NULL];
        [fm copyItemAtPath:src toPath:dst error:NULL];
        gusing_dockpager_log(@"[DockPager] 已备份改动前的桌面布局到 %@", dst);
    } @catch (__unused NSException *exception) {
    }
}

void gusing_dockpager_prepareIconStateBackup(void) {
    GP_backupIconStateIfNeeded();
}

static void GP_saveIconState(void) {
    // 落盘之前先确保「动手之前」的布局有备份。
    GP_backupIconStateIfNeeded();
    @try {
        id iconModel = GP_send(GP_iconController(), @"model");
        for (NSString *name in @[@"saveIconState", @"persistIconState", @"saveIconStateAndWait"]) {
            if ([iconModel respondsToSelector:NSSelectorFromString(name)]) {
                GP_void(iconModel, name);
                return;
            }
        }
        // 有的版本挂在 controller 自己身上
        for (NSString *name in @[@"saveIconState", @"persistIconState"]) {
            if ([GP_iconController() respondsToSelector:NSSelectorFromString(name)]) {
                GP_void(GP_iconController(), name);
                return;
            }
        }
    } @catch (__unused NSException *exception) {
    }
}

// ---- 搬动 ----------------------------------------------------------------

// 真搬动。返回 YES 表示模型里已经改好。
static BOOL GP_moveToDock(id icon) {
    if (!icon) return NO;

    // 文件夹图标一律不碰模型。一个 SBFolderIcon 后面挂着整棵子图标树，
    // 把它从一个列表搬到另一个列表会牵动所有子图标的位置，之前就是这么把
    // 桌面上的文件夹弄没的。文件夹只在配置层记录，视觉上由自绘层显示。
    if ([NSStringFromClass([icon class]) containsString:@"Folder"]) return NO;

    id dockModel = gusing_dockpager_dockListModel();
    if (!dockModel) {
        gusing_dockpager_log(@"[DockPager] 搬移失败：拿不到 Dock 列表模型");
        GP_noteMoveFailure(GP_send(icon, @"leafIdentifier"), @"拿不到 Dock 列表模型");
        return NO;
    }
    if ([GP_icons(dockModel) containsObject:icon]) return YES;   // 已经在 Dock 里

    // 先「把容量真的写进去」再判闸门。
    //
    // 只 hook getter 有时不够：列表模型内部可能拿自己的 ivar 判越界，压根不问 getter。
    // 这一步把放宽后的容量直接 set 进模型（有 setter 才做），下面再回读校验。
    {
        // 容量现在固定 4（见 setDesiredDockCapacity）：这里不再按「现有 + 2」放大，
        // 否则 canMoveIntoDock 会放行第 5 个，下次开机就崩。
        GP_forceDockModelCapacity(dockModel, gusing_dockpager_desiredDockCapacity());
    }

    // 安全阀：容量没被放开就绝不往 Dock 里插。
    // 1.2.x 的安全模式就是「插进去了、但容量还是 4」——下次启动一致性检查越界断言。
    // 这里读的是模型 getter（hook 之后的值），所以能真正验证钩子生效没有。
    if (!gusing_dockpager_canMoveIntoDock()) {
        // 这条日志以前没有，于是「勾了但一直搬不进去」在日志里完全看不出原因。
        static NSTimeInterval lastCapacityLog = 0;
        NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
        NSUInteger capacity = gusing_dockpager_dockCapacityNow();
        NSUInteger used = [GP_icons(dockModel) count];
        if (now - lastCapacityLog > 5.0) {
            lastCapacityLog = now;
            gusing_dockpager_log(@"[DockPager] 搬移被拒：Dock 容量没放开（模型读到 %lu，已用 %lu，期望 %lu，模型类 %@）",
                                 (unsigned long)capacity, (unsigned long)used,
                                 (unsigned long)gusing_dockpager_desiredDockCapacity(),
                                 NSStringFromClass([dockModel class]));
        }
        GP_noteMoveFailure(GP_send(icon, @"leafIdentifier"),
                           [NSString stringWithFormat:@"Dock 容量没放开（%lu/%lu）",
                            (unsigned long)used, (unsigned long)capacity]);
        return NO;
    }

    id srcModel = GP_listModelContaining(icon);
    if (!srcModel) {
        // 拖拽开始时抓到的那个实例可能已经过期（图标状态重载过），换成当前模型里的
        // 那一个再试一次。不换的话这里会直接判「不在任何列表里」，拖进去就不会真的搬。
        NSString *leaf = GP_send(icon, @"leafIdentifier");
        id fresh = GP_iconInAnyListByLeaf(leaf) ?: GP_iconForBundle(leaf);
        if (fresh && fresh != icon) {
            id freshModel = GP_listModelContaining(fresh);
            if (freshModel) {
                icon = fresh;
                srcModel = freshModel;
            }
        }
    }
    if (srcModel == dockModel) return YES;   // 已经在 Dock 里

    // 图标不在任何列表里 ≠ 不能搬。
    //
    // 从 App 资源库「搜索」里看到的 App、或者被用户「从主屏幕移除」过的 App，
    // 模型里有它的 SBIcon，但它不属于任何一个桌面页列表 —— GP_listModelContaining
    // 返回 nil。以前这里直接 return NO，于是设置面板里勾上这种 App 会永远停在
    // 「正在搬入 Dock…」：请求一直被拒，60 秒后丢弃，界面回到未生效。
    //
    // 1.5.5：光「允许孤儿插入」还不够。实测这种图标插进 Dock 的数组之后，
    // 系统下一次同步图标状态时又把它丢掉（它不在 IconState 的任何一页里），
    // 表现就是「勾上 → 过一会儿又变回失败」。所以先走系统自己的
    // 「从 App 资源库加到主屏幕」那条路（SBRootFolder -addIcon:toListAtIndex:options:），
    // 让它先成为某个桌面页的正式居民，再按普通图标搬进 Dock。
    BOOL orphanIcon = (srcModel == nil);
    if (orphanIcon) {
        NSString *leaf = GP_send(icon, @"leafIdentifier");
        gusing_dockpager_log(@"[DockPager] %@ 不在任何桌面页（只在 App 资源库），先放回桌面再加进 Dock",
                             leaf ?: @"?");
        if (GP_addIconToDesktopPages(icon, nil)) {
            id fresh = GP_iconInAnyListByLeaf(leaf) ?: icon;
            id freshModel = GP_listModelContaining(fresh);
            if (freshModel && freshModel != dockModel) {
                icon = fresh;
                srcModel = freshModel;
                orphanIcon = NO;
                gusing_dockpager_log(@"[DockPager] %@ 已成为桌面页正式图标，继续搬进 Dock", leaf ?: @"?");
            }
        }
        if (orphanIcon) {
            gusing_dockpager_log(@"[DockPager] %@ 放回桌面页也失败，仍按孤儿图标插入 Dock",
                                 leaf ?: @"?");
        }
    }

    NSUInteger srcBefore = [GP_icons(srcModel) count];
    NSUInteger dockBefore = [GP_icons(dockModel) count];

    // 只走 SBIconModel 层的「添加 / 移动」。
    //
    // 为什么不能用 list model 裸插（insertIcon:atIndex:）：它只是把对象塞进那个数组，
    // SBIconModel 那边并没有登记这个新位置 —— 一旦 saveIconState 或下次启动恢复布局，
    // 这个图标就成了「不在任何列表里」的孤儿，系统一致性检查会按它记的格子号往页里塞，
    // 那页满了就断言（Bad proposed index for bestIndex: 25, count: 24）→ abort → 安全模式。
    // 1.2.x 那次无限安全模式就是这么来的。
    //
    // 所以这里宁可不搬（调用方退回第二优先方案），也绝不走裸插那条路。
    //
    // 每一步都用 void 签名调、再回读模型判断成败：这些方法的返回值在 iOS 16 上不稳定
    // （有的版本返回 BOOL，有的干脆是 void），按 BOOL 接会把成功误判成失败，
    // 于是永远走不到真搬移，用户看到的就是「幽灵图标 + 空格」。
    id iconModel = GP_send(GP_iconController(), @"model");
    NSArray<NSArray *> *attempts = @[
        @[@"addIcon:toListModel:", @2],
        @[@"moveIcon:toListModel:", @2],
        @[@"addIcon:toListModel:options:", @3],
        @[@"moveIcon:toListModel:options:", @3],
        @[@"addIcon:toListModel:atIndex:options:", @4],
        @[@"moveIcon:toListModel:atIndex:options:", @4],
    ];
    for (NSArray *attempt in attempts) {
        NSString *name = attempt[0];
        NSInteger argc = [attempt[1] integerValue];
        if (![iconModel respondsToSelector:NSSelectorFromString(name)]) continue;
        switch (argc) {
            case 2:  GP_callVoid2(iconModel, name, icon, dockModel); break;
            case 3:  GP_callVoid3(iconModel, name, icon, dockModel, 0); break;
            default: GP_callVoid4(iconModel, name, icon, dockModel, dockBefore, 0); break;
        }
        if (![GP_icons(dockModel) containsObject:icon]) continue;   // 没搬进去，试下一种
        if ([GP_icons(srcModel) containsObject:icon]) {
            GP_voidObj(srcModel, @"removeIcon:", icon);
            if ([GP_icons(srcModel) count] == srcBefore) {
                GP_voidObjOptions(srcModel, @"removeIcon:options:", icon, 0);
            }
        }
        if (!GP_finishDockMove(icon, dockModel)) {
            GP_noteMoveFailure(GP_send(icon, @"leafIdentifier"), @"搬进去又被系统撤回（模型没登记）");
            return NO;
        }
        gusing_dockpager_log(@"[DockPager] 已把 %@ 真正搬进 Dock（%@）",
                             GP_send(icon, @"leafIdentifier") ?: @"?", name);
        return YES;
    }

    // 最后一条路：SBIconListModel -insertIcon:atIndex:。
    //
    // SBIconModel 上根本没有 addIcon:toListModel: 这一族方法（frida 实测只有
    // addIcon: / addApplication: / removeIcon:），上面那串 attempt 在这台机器上
    // 全部 respondsToSelector: == NO，于是「真搬进 Dock」永远失败 ——
    // 配置里手动加的 App 一个都进不去，Dock 永远只剩系统那 4 个。
    //
    // insertIcon:atIndex: 是跨列表移动语义（实测：源页 −1、Dock +1），桌面不会留副本。
    // 裸插的风险（saveIconState 后变孤儿）由 GP_finishDockMove 里两道自检兜住：
    // 模型 allIcons 里没登记就立刻撤回，源页没摘干净也立刻回滚。
    if ([dockModel respondsToSelector:NSSelectorFromString(@"insertIcon:atIndex:")]) {
        @try {
            GP_idObjIdx(dockModel, @"insertIcon:atIndex:", icon, dockBefore);
        } @catch (__unused NSException *exception) {
        }
        if (![GP_icons(dockModel) containsObject:icon]) {
            // 换带 options 的版本再试一次（有的系统版本只实现了这一个）。
            @try {
                GP_idObjIdxOptions(dockModel, @"insertIcon:atIndex:options:", icon, dockBefore, 0);
            } @catch (__unused NSException *exception) {
            }
        }
        if (![GP_icons(dockModel) containsObject:icon]) {
            // 最后再试「无下标追加」，以及插到 0 号位 ——
            // 某些版本的边界判断只认「末尾 / 开头」两个位置。
            @try {
                GP_idObj(dockModel, @"addIcon:", icon);
            } @catch (__unused NSException *exception) {
            }
        }
        if (![GP_icons(dockModel) containsObject:icon]) {
            @try {
                GP_idObjIdx(dockModel, @"insertIcon:atIndex:", icon, 0);
            } @catch (__unused NSException *exception) {
            }
        }
        if ([GP_icons(dockModel) containsObject:icon]) {
            if ([GP_icons(srcModel) containsObject:icon]) {
                GP_voidObj(srcModel, @"removeIcon:", icon);
                if ([GP_icons(srcModel) containsObject:icon]) {
                    GP_voidObjOptions(srcModel, @"removeIcon:options:", icon, 0);
                }
            }
            if (![GP_icons(srcModel) containsObject:icon] && GP_finishDockMove(icon, dockModel)) {
                gusing_dockpager_log(@"[DockPager] 已把 %@ 搬进 Dock（insertIcon:atIndex:）",
                                     GP_send(icon, @"leafIdentifier") ?: @"?");
                return YES;
            }
            // 走到这里说明自检没过：把 Dock 那份撤掉，别留下两处都有的幽灵。
            GP_removeFromDockModel(icon);
            if (![GP_icons(srcModel) containsObject:icon]) {
                GP_addIconToDesktopPages(icon, nil);
            }
            GP_noteMoveFailure(GP_send(icon, @"leafIdentifier"), @"搬进去又被系统撤回（模型没登记）");
            return NO;
        }
        GP_noteMoveFailure(GP_send(icon, @"leafIdentifier"),
                           [NSString stringWithFormat:@"Dock 模型拒收（%lu/%lu，%@）",
                            (unsigned long)[GP_icons(dockModel) count],
                            (unsigned long)gusing_dockpager_dockCapacityNow(),
                            NSStringFromClass([dockModel class])]);
    } else {
        GP_noteMoveFailure(GP_send(icon, @"leafIdentifier"), @"Dock 模型没有可用插入接口");
    }

    gusing_dockpager_log(@"[DockPager] 搬移失败：Dock 模型没接受这个图标（容量 %lu，已用 %lu，模型类 %@）",
                         (unsigned long)gusing_dockpager_dockCapacityNow(),
                         (unsigned long)[GP_icons(dockModel) count],
                         NSStringFromClass([dockModel class]));
    return NO;
}

BOOL gusing_dockpager_moveIconToDock(id icon) {
    if (!icon) return NO;
    NSString *leaf = GP_send(icon, @"leafIdentifier");
    gusing_dockpager_clearMoveFailureReason(leaf);
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            @try {
                GP_moveToDock(icon);
            } @catch (__unused NSException *exception) {
            }
        });
        return YES;   // 已经排队，调用方按「成功」处理
    }
    @try {
        return GP_moveToDock(icon);
    } @catch (NSException *exception) {
        gusing_dockpager_log(@"[DockPager] 搬入 Dock 异常 %@: %@", exception.name, exception.reason);
        GP_noteMoveFailure(leaf, [NSString stringWithFormat:@"异常：%@", exception.name]);
        return NO;
    }
}

static id GP_iconForBundle(NSString *bundleID) {
    if (bundleID.length == 0) return nil;
    @try {
        // 多试几个名字：不同版本/不同状态下（比如刚被移出主屏幕、只留在资源库里）
        // 能取到图标的入口不一样，少试一个就可能直接判定「拿不到图标」而放弃搬移。
        NSArray<NSString *> *names = @[@"expectedIconForDisplayIdentifier:",
                                       @"iconForIdentifier:",
                                       @"leafIconForIdentifier:",
                                       @"iconForBundleIdentifier:"];
        // 注意：这里绝不能对 SBIconModel 调 copy —— 它没实现 copyWithZone:，
        // 会直接抛异常把 SpringBoard 带走。只做 nil 判断。
        NSMutableArray *hosts = [NSMutableArray array];
        id iconModel = GP_send(GP_iconController(), @"model");
        if (iconModel) [hosts addObject:iconModel];
        id controller = GP_iconController();
        if (controller) [hosts addObject:controller];
        for (id host in hosts) {
            for (NSString *name in names) {
                SEL sel = NSSelectorFromString(name);
                if (![host respondsToSelector:sel]) continue;
                id icon = ((id (*)(id, SEL, id))objc_msgSend)(host, sel, bundleID);
                if (icon) return icon;
            }
        }

        // 最后兜底：把模型里的叶子图标全捞出来，按 leafIdentifier 比对。
        //
        // 为什么需要这条：图标被「从主屏幕移除」后只剩在 App 资源库里，
        // 上面几个按 id 取图标的入口在这台机器上会返回 nil。
        //
        // 真机实测（iOS 16.5）：SBIconModel 上**根本没有 `allIcons`**，
        // `respondsToSelector:` 直接是 NO —— 老代码那条兜底一直是空的，
        // 找不到图标就静默返回，表现就是「勾上去永远搬不进」。
        // 真正能用的是 `leafIcons`（返回 NSSet，200 个），以及 `leafIconForIdentifier:`。
        NSArray *pool = nil;
        id leaves = GP_send(iconModel, @"leafIcons");
        if ([leaves isKindOfClass:[NSSet class]]) {
            pool = [(NSSet *)leaves allObjects];
        } else if ([leaves isKindOfClass:[NSArray class]]) {
            pool = leaves;
        }
        if (!pool) {
            id legacy = GP_send(iconModel, @"allIcons");   // 别的系统版本可能只有这个
            if ([legacy isKindOfClass:[NSArray class]]) pool = legacy;
            else if ([legacy isKindOfClass:[NSSet class]]) pool = [(NSSet *)legacy allObjects];
        }
        if (pool) {
            for (id candidate in pool) {
                NSString *leaf = GP_send(candidate, @"leafIdentifier");
                if ([leaf isKindOfClass:[NSString class]] && [leaf isEqualToString:bundleID]) {
                    return candidate;
                }
            }
        }
    } @catch (__unused NSException *exception) {
    }
    return nil;
}

BOOL gusing_dockpager_moveBundleToDock(NSString *bundleID) {
    if (bundleID.length == 0) return NO;
    id icon = GP_iconForBundle(bundleID);
    if (!icon) {
        // 以前这里直接 return NO，日志里一个字都没有 —— 面板上就是「一直在搬入」。
        gusing_dockpager_log(@"[DockPager] 找不到 %@ 的图标对象，这次没法搬", bundleID);
        GP_noteMoveFailure(bundleID, @"拿不到图标对象");
        return NO;
    }
    return gusing_dockpager_moveIconToDock(icon);
}

BOOL gusing_dockpager_moveBundleOutOfDock(NSString *bundleID) {
    // 统一走 restoreIconToDesktop：那里有完整的「先摘 Dock、再放回桌面页、失败退回」
    // 流程和校验，这里不再维护第二套实现。
    return gusing_dockpager_restoreIconToDesktop(bundleID, nil);
}

// ---- 位置记忆 + 放回桌面 --------------------------------------------------
//
// 背景：1.2.1/1.2.2 确实把图标从桌面页摘下来插进了 Dock 的列表模型。1.2.4 起
// Dock 又是自绘层（真正的 Dock 列表被 hidden 盖住），那些图标就看不见了 ——
// 所以要移出时，必须把它从 Dock 模型搬回**某一页桌面**，而且得搬得对。
//
// 1.2.5 用的是「先在 SBIconListModel 上 removeIcon:，再 addIcon:」这一套，
// 实测在 16.5 上不成立：
//   * SBIconModel 的 -removeIcon: 是「从主屏幕移除」的语义（等于丢进 App 资源库），
//     图标一旦被它摘掉，就不再属于任何列表；
//   * 之后对 SBIconListModel 裸插 insertIcon:atIndex: 只会把对象塞进数组，
//     SBIconModel 并不认这个位置，界面不会画出来 —— 结果就是「配置里没了、
//     桌面也没有、只剩资源库里有」。
//
// 现在改成：先外科式地从 Dock 模型摘（只碰 Dock 那一个 list，绝不动 SBIconModel），
// 再用 SBRootFolder 自己的 -addIcon:toListAtIndex:options: 放回桌面页 ——
// 那一套是「从资源库拖回主屏幕」时系统自己走的路径，会同时登记模型和列表。
// 每一步都校验，放不回去就把图标塞回 Dock，绝不让它悬空。

// 图标现在住在哪一页第几个；不在桌面页（在 Dock / 文件夹里 / 取不到）返回 nil。
NSDictionary *gusing_dockpager_iconOrigin(id icon) {
    if (!icon) return nil;
    @try {
        id dockModel = gusing_dockpager_dockListModel();
        NSArray *lists = GP_send(GP_rootFolder(), @"lists");
        if (![lists isKindOfClass:[NSArray class]]) return nil;
        for (NSUInteger listIndex = 0; listIndex < lists.count; listIndex++) {
            id listModel = lists[listIndex];
            if (dockModel && listModel == dockModel) continue;
            NSArray *icons = GP_icons(listModel);
            NSUInteger iconIndex = [icons indexOfObject:icon];
            if (iconIndex != NSNotFound) {
                return @{ @"list": @(listIndex), @"index": @(iconIndex) };
            }
        }
    } @catch (__unused NSException *exception) {
    }
    return nil;
}

static BOOL GP_iconOnDesktopPage(id icon, id dockModel) {
    NSArray *lists = GP_send(GP_rootFolder(), @"lists");
    if (![lists isKindOfClass:[NSArray class]]) return NO;
    for (id listModel in lists) {
        if (dockModel && listModel == dockModel) continue;
        if ([GP_icons(listModel) containsObject:icon]) return YES;
    }
    return NO;
}

// 只从 Dock 那一个列表里摘掉图标。绝不调用 SBIconModel -removeIcon:
// （那是「从主屏幕移除、丢进资源库」的语义，一调图标就彻底没了）。
static BOOL GP_removeFromDockModel(id icon) {
    id dockModel = gusing_dockpager_dockListModel();
    if (!dockModel || !icon) return NO;
    if (![GP_icons(dockModel) containsObject:icon]) return YES;   // 本来就不在

    GP_voidObj(dockModel, @"removeIcon:", icon);
    if (![GP_icons(dockModel) containsObject:icon]) return YES;

    GP_voidObjOptions(dockModel, @"removeIcon:options:", icon, 0);
    if (![GP_icons(dockModel) containsObject:icon]) return YES;

    // 到此为止，别再往下试了。
    //
    // 老代码在这里还会调 removeIconFromOtherPositionsInHierarchy:forInsertingAtIndex:
    // removeIfAlreadyContained:YES —— 那是「从整个层级里把它抹掉」的语义，会连
    // 主屏幕页上的那一份一起摘掉（等价于丢进 App 资源库）。它正是「第 2 个移出后
    // 图标凭空消失」的元凶：抹掉之后任何 addIcon 都插不回去，而数组判断又会误判成功。
    //
    // 摘不掉就留着 —— 最多 Dock 原生列表里多一份看不见的副本（原生列表本来就被我们
    // 盖住了），下次对齐时会被清掉。宁可多一份，也不能少一份。
    return NO;
}

// 把图标放到桌面页上。返回 YES 表示「已确认某一页里有它」。
//
// 第一原则是「一定能看见」，第二才是「回到原来的位置」：
//   1. 有原位置且那一页还有空位 → 在原格直接插进去（1.2.7 实测这条能正常画出来，
//      顺序也正好复原，不会把后面的图标往后推一格）；
//   2. 原格插不进 → 用 SBRootFolder 的 -addIcon:toListAtIndex:options: 追加到该页 ——
//      这正是「从 App 资源库拖回主屏幕」时系统走的那条路，会同时更新列表和模型登记，
//      然后尽量把图标挪回原格；
//   3. 原页满了（或没有原页）→ 找第一个还有空位的页追加，绝不往满页硬塞 ——
//      往满页追加会触发溢出整理，整张桌面从第 1 页往后串一格；
//   4. 都不行才让 folder 自己挑位置，最后退到裸插兜底。
static BOOL GP_addIconToDesktopPages(id icon, NSDictionary *origin) {
    if (!icon) return NO;
    id rootFolder = GP_rootFolder();
    if (!rootFolder) return NO;
    id dockModel = gusing_dockpager_dockListModel();
    if (GP_iconOnDesktopPage(icon, dockModel)) return YES;

    NSArray *lists = GP_send(rootFolder, @"lists");
    if (![lists isKindOfClass:[NSArray class]]) return NO;

    NSUInteger targetList = NSNotFound;
    NSUInteger targetIndex = 0;
    if ([origin[@"list"] isKindOfClass:[NSNumber class]]) {
        NSUInteger candidate = [origin[@"list"] unsignedIntegerValue];
        if (candidate < lists.count) {
            id list = lists[candidate];
            if (!(dockModel && list == dockModel)) targetList = candidate;
        }
    }
    if ([origin[@"index"] isKindOfClass:[NSNumber class]]) {
        targetIndex = [origin[@"index"] unsignedIntegerValue];
    }

    // 页是否还有空位（拿不到 maxNumberOfIcons 就按 24 算）。
    SEL maxSel = NSSelectorFromString(@"maxNumberOfIcons");
    BOOL (^pageHasRoom)(id) = ^BOOL(id page) {
        NSUInteger count = [GP_icons(page) count];
        unsigned long long capacity = 24;
        if ([page respondsToSelector:maxSel]) {
            capacity = ((unsigned long long (*)(id, SEL))objc_msgSend)(page, maxSel);
        }
        return capacity == 0 || count < capacity;
    };

    // 往指定页放一份。两条路：
    //   a) 原格精确插入（1.2.7 实测这条能画出来，而且顺序正好复原）
    //   b) 系统 addIcon:toListAtIndex:options: 追加，再把图标挪回原格
    BOOL (^placeOnPage)(NSUInteger) = ^BOOL(NSUInteger listIndex) {
        if (listIndex >= lists.count) return NO;
        id page = lists[listIndex];
        if (dockModel && page == dockModel) return NO;
        if (!pageHasRoom(page)) return NO;

        // 不再用 list model 裸插（insertIcon:atIndex:）：
        // 裸插不会让 SBIconModel 登记这个位置，saveIconState 之后图标就成了孤儿，
        // 下次启动的一致性检查可能直接断言。统一走下面的系统 addIcon:toListAtIndex:，
        // 追加成功后再用 moveIcon:toIndex: 挪回原来那一格 —— 位置一样精确，模型还一致。

        @try {
            if (!GP_idObjIdxIdx(rootFolder, @"addIcon:toListAtIndex:options:", icon, listIndex, 0)) {
                return NO;
            }
        } @catch (__unused NSException *exception) {
            return NO;
        }
        if (!GP_iconOnDesktopPage(icon, dockModel)) return NO;

        // 已经在这一页里了，再把它挪到原来那一格。挪不动就留在页末 —— 位置略变但看得见。
        NSUInteger current = [GP_icons(page) indexOfObject:icon];
        if (listIndex == targetList && current != NSNotFound && current != targetIndex) {
            NSUInteger at = MIN(targetIndex, [GP_icons(page) count] - 1);
            @try {
                if (!GP_idObjIdx(page, @"moveIcon:toIndex:", icon, at)) {
                    GP_idObjIdxOptions(page, @"moveIcon:toIndex:options:", icon, at, 0);
                }
            } @catch (__unused NSException *exception) {
            }
        }
        gusing_dockpager_log(@"[DockPager] %@ 已放回第 %lu 页（第 %lu 格）",
                             GP_send(icon, @"leafIdentifier") ?: @"?",
                             (unsigned long)listIndex,
                             (unsigned long)[GP_icons(page) indexOfObject:icon]);
        return YES;
    };

    // 1) 优先回到原来那一页。
    if (targetList != NSNotFound && placeOnPage(targetList)) return YES;

    // 2) 原页放不下（或没有原页）：找第一个还有空位的页追加。
    for (NSUInteger i = 0; i < lists.count; i++) {
        if (i == targetList) continue;
        id page = lists[i];
        if (dockModel && page == dockModel) continue;
        if (!pageHasRoom(page)) continue;
        if (placeOnPage(i)) return YES;
    }

    // 3) 让 folder 自己挑位置。
    @try {
        if (GP_idObjOptions(rootFolder, @"addIcon:options:", icon, 0)
            && GP_iconOnDesktopPage(icon, dockModel)) return YES;
    } @catch (__unused NSException *exception) {
    }
    @try {
        if (GP_idObj(rootFolder, @"addIcon:", icon)
            && GP_iconOnDesktopPage(icon, dockModel)) return YES;
    } @catch (__unused NSException *exception) {
    }

    // 4) 都不行就认输，不再做 list model 裸插。
    //    裸插的后果是「界面看得见、模型不认」，下次启动就成孤儿图标 ——
    //    宁可返回 NO 让调用方把条目写回 Dock（图标留在 Dock 里看得见），
    //    也绝不给系统留一个会断言的隐患。
    return GP_iconOnDesktopPage(icon, dockModel);
}

// 放不回去时的最后手段：把图标塞回 Dock 模型，至少它还在「Dock 里」，
// 下一次布局/补救还能再搬一次，不会变成只有 App 资源库里才找得到。
//
// 同样只走 SBIconModel 层：list model 的 addIcon: 只是往数组里塞，模型不认这个位置，
// 下次启动恢复布局时它就是孤儿图标（安全模式的来源）。塞不进去就返回 NO，
// 让调用方记日志 —— 宁可它留在原处，也不制造孤儿。
static BOOL GP_putBackIntoDockModel(id icon) {
    id dockModel = gusing_dockpager_dockListModel();
    if (!dockModel || !icon) return NO;
    if ([GP_icons(dockModel) containsObject:icon]) return YES;

    // 1.2.19 修正：SBIconModel -addIcon:toListModel: 在 iOS 16 上**根本不存在**
    //（frida 实测 SBIconModel 只有 addIcon: / removeIcon: / loadAllIcons）。
    // 这条兜底一直是空转，所以「关掉插件后图标回 Dock」永远做不到。
    // 真正能把图标从桌面「移」进 Dock 的是 list model 的 -insertIcon:atIndex:：
    // 实测它是移动 —— 源页面数量 -1、Dock +1，两边模型一致，不留副本。
    NSUInteger index = [GP_icons(dockModel) count];
    @try {
        GP_idObjIdx(dockModel, @"insertIcon:atIndex:", icon, index);
        if ([GP_icons(dockModel) containsObject:icon]) return YES;
    } @catch (__unused NSException *exception) {
    }
    @try {
        GP_idObjIdxOptions(dockModel, @"insertIcon:atIndex:options:", icon, index, 0);
        if ([GP_icons(dockModel) containsObject:icon]) return YES;
    } @catch (__unused NSException *exception) {
    }

    // 老版本（或某些系统真的实现了这个方法）才会走到这里。
    id iconModel = GP_send(GP_iconController(), @"model");
    if (iconModel && [iconModel respondsToSelector:NSSelectorFromString(@"addIcon:toListModel:")]) {
        @try {
            GP_callVoid2(iconModel, @"addIcon:toListModel:", icon, dockModel);
        } @catch (__unused NSException *exception) {
        }
    }
    return [GP_icons(dockModel) containsObject:icon];
}

// 按 bundle id 现查「它现在在第几页第几格」。拖入时如果没拿到 SBIcon 对象，
// 用这个在拖放当下补记一次原位置（此时图标还在桌面上）。
NSDictionary *gusing_dockpager_originForBundle(NSString *bundleID) {
    if (bundleID.length == 0) return nil;
    return gusing_dockpager_iconOrigin(GP_iconForBundle(bundleID));
}

BOOL gusing_dockpager_restoreIconToDesktop(NSString *bundleID, NSDictionary *origin) {
    if (bundleID.length == 0) return NO;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            gusing_dockpager_restoreIconToDesktop(bundleID, origin);
        });
        return YES;
    }
    @try {
        id dockModel = gusing_dockpager_dockListModel();

        // 先取「Dock 列表里真正装着的那一个实例」。图标状态重载之后，
        // expectedIconForDisplayIdentifier: 给的对象可能已经不是列表里的那一个，
        // 拿它去 containsObject: / removeIcon: 全是空转 —— 表现为「点了移出没反应」。
        id icon = GP_iconInListByLeaf(dockModel, bundleID);
        BOOL inDock = (icon != nil);
        if (!icon) icon = GP_iconForBundle(bundleID);
        if (!icon) {
            gusing_dockpager_log(@"[DockPager] 移出 %@：取不到图标对象，只能靠显隐兜底", bundleID);
            return NO;
        }

        BOOL onPage = GP_iconOnDesktopPage(icon, dockModel);

        // 之前被「从主屏幕移除」过的图标：模型里已经没有登记它，直接往页面插会被拒。
        // 先把它登记回 SBIconModel（这就是「从 App 资源库加回主屏幕」的底层），
        // 再走正常的落位流程。
        if (!onPage && GP_iconRegistration(icon) == 0) {
            id iconModel = GP_send(GP_iconController(), @"model");
            GP_voidObj(iconModel, @"addIcon:", icon);
            if (GP_iconRegistration(icon) != 1) {
                GP_voidObjOptions(iconModel, @"addIcon:options:", icon, 0);
            }
            onPage = GP_iconOnDesktopPage(icon, dockModel);
            gusing_dockpager_log(@"[DockPager] 移出 %@：先登记回图标模型 → %@", bundleID,
                                 onPage ? @"已自动落到桌面" : @"未落位，继续手工落位");
        }

        // 住在「桌面上的用户文件夹」里的 App：它本来就不占桌面格子（在文件夹里显示），
        // 别为了「移出」再往页面加一份副本（会变成「文件夹里一个、桌面上又一个」）。
        //
        // 注意必须区分文件夹的归属：被「从主屏幕移除」的 App 挂在 **App 资源库** 那个
        // folder 上，它同样有 -folder。老代码一律当成「在文件夹里」直接返回，
        // 于是从 Dock 拖出去什么都不会发生 —— 用户说的「拉不回桌面」就是这个。
        if (!onPage) {
            id folder = GP_send(icon, @"folder");
            if (folder && GP_folderIsUserDesktopFolder(folder, dockModel)) {
                gusing_dockpager_log(@"[DockPager] 移出 %@：它在桌面文件夹里，不需要放回桌面", bundleID);
                return YES;
            }
        }

        // 已经在桌面页上：只清 Dock 里的重复副本。副本清不掉不算失败 ——
        // 用户要的是「桌面看得见」，那一份已经在桌面上了。
        if (onPage) {
            BOOL cleaned = YES;
            if (inDock) cleaned = GP_removeFromDockModel(icon);
            GP_saveIconState();
            gusing_dockpager_log(@"[DockPager] 移出 %@：本来就在桌面%@", bundleID,
                                 cleaned ? @"" : @"（Dock 副本没摘掉，重复但可见）");
            gusing_dockpager_relayoutDesktopIconViews();
            return YES;
        }

        // ---- 关键顺序：先往桌面插一份，成功之后再摘 Dock 那一份 ----
        //
        // 反过来（先摘后插）会有一段「Dock 里已经没了、桌面还没插上」的空窗，
        // 只要插入这一步失败，图标就两边都没有 —— 也就是「移出后直接消失」。
        // 先插后摘，最差的结果是「桌面和 Dock 副本同时存在」，而 Dock 原生列表
        // 本来就被自绘层盖着，用户根本看不到那份副本。
        BOOL placed = GP_addIconToDesktopPages(icon, origin);
        if (placed) {
            BOOL cleaned = YES;
            if (inDock) cleaned = GP_removeFromDockModel(icon);
            GP_saveIconState();
            gusing_dockpager_log(@"[DockPager] 移出 %@：%@%@", bundleID,
                                 ([origin[@"list"] isKindOfClass:[NSNumber class]]
                                  ? @"已插回桌面原位置" : @"已放回桌面"),
                                 cleaned ? @"" : @"（Dock 副本稍后清理）");
            gusing_dockpager_relayoutDesktopIconViews();
            return YES;
        }

        // ---- 第一轮失败：改成「先摘 Dock、再插桌面」，再试一次 ----
        if (inDock) {
            GP_removeFromDockModel(icon);
            if (GP_addIconToDesktopPages(icon, origin)) {
                GP_saveIconState();
                gusing_dockpager_log(@"[DockPager] 移出 %@：摘 Dock 后放回桌面成功", bundleID);
                gusing_dockpager_relayoutDesktopIconViews();
                return YES;
            }
        }

        // 走到这里说明桌面插不进去。如果它已经被登记进模型、却不在任何列表里，
        // 那就是孤儿图标 —— 立刻用「找空页安置」兜底，绝不能带着它返回。
        if (GP_iconRegistration(icon) == 1 && !GP_iconOnDesktopPage(icon, dockModel)) {
            gusing_dockpager_placeOrphanIconsInRootFolder(GP_rootFolder());
            if (GP_iconOnDesktopPage(icon, dockModel)) {
                GP_saveIconState();
                gusing_dockpager_relayoutDesktopIconViews();
                gusing_dockpager_log(@"[DockPager] 移出 %@：由孤儿兜底放回桌面", bundleID);
                return YES;
            }
        }

        // ---- 还是不行：Dock 那一份必须留着/塞回去，绝不让它悬空 ----
        BOOL backToDock = YES;
        if (!(dockModel && [GP_icons(dockModel) containsObject:icon])) {
            backToDock = GP_putBackIntoDockModel(icon);
        }
        gusing_dockpager_log(@"[DockPager] 移出 %@ 失败：桌面插不进去（%@），图标留在 Dock 里稍后重试",
                             bundleID, backToDock ? @"已退回 Dock" : @"退回 Dock 也失败");
        return NO;
    } @catch (NSException *exception) {
        gusing_dockpager_log(@"[DockPager] 移出 %@ 异常 %@: %@", bundleID,
                             exception.name, exception.reason);
        return NO;
    }
}

// ---- 搁浅图标的补救 ------------------------------------------------------
//
// Dock 的列表模型里现在还装着哪些 App（bundle id 列表）。
NSArray<NSString *> *gusing_dockpager_dockModelBundleIDs(void) {
    NSMutableArray<NSString *> *result = [NSMutableArray array];
    @try {
        id dockModel = gusing_dockpager_dockListModel();
        NSArray *icons = GP_icons(dockModel);
        for (id icon in icons) {
            if ([NSStringFromClass([icon class]) containsString:@"Folder"]) continue;
            NSString *leaf = GP_send(icon, @"leafIdentifier");
            if ([leaf isKindOfClass:[NSString class]] && leaf.length > 0) {
                [result addObject:leaf];
            }
        }
    } @catch (__unused NSException *exception) {
    }
    return result;
}

// 补救：把「在 Dock 模型里、又不在任何桌面页、也不在当前 Dock 配置里」的图标
// 全部搬回桌面。这些就是 1.2.1/1.2.2 真搬移之后搁浅的 App —— 自绘 Dock 不显示它们，
// 真正的 Dock 列表又被盖住，用户只能去 App 资源库里重新拖回桌面。
// keepBundleIDs 传当前 Dock 配置里的 id，出现在里面的说明是「用户要它待在 Dock」的。
NSUInteger gusing_dockpager_rescueOrphansFromDock(NSArray<NSString *> *keepBundleIDs) {
    if (![NSThread isMainThread]) return 0;
    NSUInteger rescued = 0;
    @try {
        id dockModel = gusing_dockpager_dockListModel();
        if (!dockModel) return 0;
        NSSet *keep = [NSSet setWithArray:keepBundleIDs ?: @[]];
        NSArray<NSString *> *ids = gusing_dockpager_dockModelBundleIDs();
        for (NSString *bundleID in ids) {
            if ([keep containsObject:bundleID]) continue;
            id icon = GP_iconInListByLeaf(dockModel, bundleID) ?: GP_iconForBundle(bundleID);
            if (!icon) continue;

            if (GP_iconOnDesktopPage(icon, dockModel)) {
                // 桌面上已经有一份了：这是移出时「先插桌面、后摘 Dock」留下的残留副本
                // （摘除那一步偶尔会不生效）。清掉它，Dock 的图标模型才跟配置一致。
                if (GP_removeFromDockModel(icon)) {
                    gusing_dockpager_log(@"[DockPager] 已清掉 %@ 在 Dock 里的残留副本", bundleID);
                }
                continue;
            }

            GP_removeFromDockModel(icon);
            if (GP_addIconToDesktopPages(icon, nil)) {
                rescued++;
                gusing_dockpager_log(@"[DockPager] 已把搁浅在 Dock 里的 %@ 放回桌面", bundleID);
            } else {
                // 搬不动就先塞回 Dock，别把它从「Dock 里」也弄丢了。
                GP_putBackIntoDockModel(icon);
                gusing_dockpager_log(@"[DockPager] %@ 搁浅在 Dock 里，暂时放不回桌面（已退回）", bundleID);
            }
        }
        if (rescued > 0) GP_saveIconState();
    } @catch (NSException *exception) {
        gusing_dockpager_log(@"[DockPager] 补救搁浅图标异常 %@: %@", exception.name, exception.reason);
    }
    return rescued;
}

// ---- 老配置对齐 ----------------------------------------------------------

NSUInteger gusing_dockpager_syncAppsToDockReporting(NSArray<NSString *> *bundleIDs,
                                                    NSMutableArray<NSString *> *movedOut) {
    if (bundleIDs.count == 0) return 0;
    if (![NSThread isMainThread]) return 0;   // 只从布局完成后的主线程调用

    // 同一批 id 60 秒内只做一次：Dock 每次布局都会走到这里，
    // 不设频就会变成「每次布局都伸手改图标模型」。
    static NSString *lastSignature = nil;
    static NSTimeInterval lastStamp = 0;
    NSString *signature = [bundleIDs componentsJoinedByString:@"|"];
    NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
    if ([signature isEqualToString:lastSignature ?: @""] && now - lastStamp < 60.0) return 0;
    lastSignature = signature;
    lastStamp = now;

    @try {
        id dockModel = gusing_dockpager_dockListModel();
        if (!dockModel) return 0;
        NSArray *dockIcons = GP_icons(dockModel);

        NSUInteger count = 0;
        for (NSString *bundleID in bundleIDs) {
            if (bundleID.length == 0) continue;
            id icon = GP_iconForBundle(bundleID);
            if (!icon) continue;
            if ([dockIcons containsObject:icon]) continue;   // 已经在 Dock，不用动
            if (count >= 12) break;                          // 一次别改太多，留点余地
            if (GP_moveToDock(icon)) {
                count++;
                [movedOut addObject:bundleID];
                dockIcons = GP_icons(dockModel) ?: dockIcons;
            }
        }
        if (count > 0) {
            gusing_dockpager_log(@"[DockPager] 对齐配置：把 %lu 个还在桌面的图标真搬进 Dock",
                                 (unsigned long)count);
        }
        return count;
    } @catch (NSException *exception) {
        gusing_dockpager_log(@"[DockPager] 对齐配置异常 %@: %@", exception.name, exception.reason);
        return 0;
    }
}

NSUInteger gusing_dockpager_syncAppsToDock(NSArray<NSString *> *bundleIDs) {
    return gusing_dockpager_syncAppsToDockReporting(bundleIDs, nil);
}

// ---- 兜底：模型搬不动时，至少把桌面上的那个图标视图藏起来 ----------------
//
// 注意：hidden 是 UIView 上的状态，不落盘，重启/respring 后自然恢复。
// 但我们自己「藏过谁」要额外记一份：视图可能被 SBIconView 复用换成别的图标，
// 只靠 associated object 会漏掉，撤销隐藏时就可能把图标留在隐藏状态（看起来像消失）。
static char kGUsingDockPagerHiddenViewKey;

static NSMutableSet<NSString *> *GP_hiddenIconIDs(void) {
    static NSMutableSet<NSString *> *set;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        set = [NSMutableSet set];
    });
    return set;
}

static void GP_applyHiddenStateToView(UIView *view, BOOL hidden, BOOL ours) {
    if (!view) return;
    if (hidden) {
        objc_setAssociatedObject(view, &kGUsingDockPagerHiddenViewKey, @(YES),
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        view.hidden = YES;
        return;
    }
    // 只撤销我们自己藏的那份：用户手动隐藏的图标不动。
    if (ours || objc_getAssociatedObject(view, &kGUsingDockPagerHiddenViewKey)) {
        view.hidden = NO;
        view.alpha = 1.0;
        objc_setAssociatedObject(view, &kGUsingDockPagerHiddenViewKey, nil,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [view setNeedsLayout];
    }
}

// 图标的稳定身份：App 用 bundle id，文件夹用 SBFolder -uniqueIdentifier（定义见下）。
NSString *gusing_dockpager_iconIdentity(id icon);

// 从某棵视图树往下找「属于这个 bundle id 的图标视图」，逐个处理。
// iconViewMap 只包含已经实例化过的视图，翻到别的页时才创建 —— 所以撤销隐藏
// 这一步必须再扫一遍真实视图树，否则会有漏网的（典型现象：图标在别的页上还是空的）。
static void GP_walkViewsForIcon(UIView *root, NSString *bundleID, BOOL hidden, BOOL ours,
                                NSUInteger depth) {
    if (!root || depth > 8) return;
    for (UIView *view in [root.subviews copy]) {
        if ([view respondsToSelector:@selector(icon)]) {
            id icon = ((id (*)(id, SEL))objc_msgSend)(view, @selector(icon));
            NSString *identity = gusing_dockpager_iconIdentity(icon);
            if ([identity isKindOfClass:[NSString class]] && [identity isEqualToString:bundleID]) {
                GP_applyHiddenStateToView(view, hidden, ours);
            }
        }
        GP_walkViewsForIcon(view, bundleID, hidden, ours, depth + 1);
    }
}

// 关掉插件时用：把这个会话里藏过的桌面图标全部放出来。
// ---- 隐藏（唯一允许的「进 Dock」手段）--------------------------------------
//
// 为什么只隐藏：Dock 的列表模型天生只装 4 个（maxNumberOfIcons）。把图标真搬进去，
// 插件一旦没加载（安全模式）或被卸载，SpringBoard 启动时做一致性检查会往已满列表里
// 插图标 → SBIconListModel -bestGridCellIndexForInsertingIcon: 断言 → abort → 安全模式。
// 隐藏只改视图状态，不落盘、不改模型：卸载/重启后视图重建，图标自然回到桌面。

BOOL gusing_dockpager_isIconHidden(NSString *bundleID) {
    return bundleID.length > 0 && [GP_hiddenIconIDs() containsObject:bundleID];
}

// 图标的稳定身份：App 用 bundle id，文件夹用 SBFolder -uniqueIdentifier。
//
// 文件夹必须用唯一 id：用户的桌面上可以有多个都叫「文件夹」的文件夹，
// 拿 leafIdentifier / 显示名比对会指向另一个文件夹，表现就是「移出 A，消失的是 B」。
NSString *gusing_dockpager_iconIdentity(id icon) {
    if (!icon) return nil;
    id folder = GP_send(icon, @"folder");
    if (folder) {
        id uid = GP_send(folder, @"uniqueIdentifier");
        if ([uid isKindOfClass:[NSString class]] && [(NSString *)uid length] > 0) return uid;
    }
    id leaf = GP_send(icon, @"leafIdentifier");
    return [leaf isKindOfClass:[NSString class]] ? leaf : nil;
}

// 视图每次拿到/换到图标时调用：该藏的藏，换了别的图标就把我们藏的放出来。
// 视图是复用的，所以「我们藏过」这个标记要在换图标时清掉，否则会误藏别人。
void gusing_dockpager_applyHiddenStateToIconView(id view) {
    if (![view isKindOfClass:[UIView class]]) return;
    // Dock 分页条里的那一格也是 SBIconView，而且它对应的 App 通常正好在「该藏」名单里。
    // 不跳过的话，任何一次重排都会把我们自己的 Dock 图标藏掉（表现为 Dock 少一个）。
    if (gusing_dockpager_isDockTileIconView(view)) return;
    id icon = GP_send(view, @"icon");
    NSString *identity = gusing_dockpager_iconIdentity(icon);
    if (identity.length == 0) return;

    BOOL shouldHide = [GP_hiddenIconIDs() containsObject:identity];
    BOOL weHid = objc_getAssociatedObject(view, &kGUsingDockPagerHiddenViewKey) != nil;
    if (shouldHide) {
        if (weHid && ((UIView *)view).hidden) return;   // 已经是藏着的，别重复动
        GP_applyHiddenStateToView((UIView *)view, YES, YES);
    } else if (weHid) {
        GP_applyHiddenStateToView((UIView *)view, NO, YES);
    }
}

// 把「该藏」名单重新套到所有已经存在的图标视图上。
//
// 这是「桌面突然冒出和 Dock 一模一样的图标」的解药：图标视图会被系统复用、
// 拖动/换页/退出编辑模式时整页都会重建，新视图上没有我们的标记，隐藏就丢了。
// 只要每次布局之后再扫一遍，重复图标最多闪一帧，不会留下来。
void gusing_dockpager_reapplyHiddenStates(void) {
    if (![NSThread isMainThread]) return;
    if (GP_hiddenIconIDs().count == 0) return;

    NSMutableArray<UIWindow *> *windows = [NSMutableArray array];
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            [windows addObjectsFromArray:((UIWindowScene *)scene).windows];
        }
    }
    if (windows.count == 0) {
        for (id scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            [windows addObjectsFromArray:((UIWindowScene *)scene).windows];
        }
        if (windows.count == 0) return;
    }

    for (UIWindow *window in windows) {
        NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:window];
        NSUInteger guard = 0;
        while (queue.count > 0 && guard < 4000) {
            UIView *view = queue.firstObject;
            [queue removeObjectAtIndex:0];
            guard++;
            NSString *className = NSStringFromClass([view class]);
            if ([className containsString:@"IconView"]) {
                @try {
                    gusing_dockpager_applyHiddenStateToIconView(view);
                } @catch (__unused NSException *exception) {
                }
            }
            for (UIView *sub in [view.subviews copy]) [queue addObject:sub];
        }
    }
}

// 以配置为准同步「该藏哪些」：配置里有 → 藏；之前藏过但已经不在配置里 → 放出来。
void gusing_dockpager_syncHiddenIcons(NSArray<NSString *> *bundleIDs) {
    if (bundleIDs == nil) bundleIDs = @[];
    @try {
        NSSet *want = [NSSet setWithArray:bundleIDs];
        NSArray *previous = [GP_hiddenIconIDs() allObjects];

        [GP_hiddenIconIDs() removeAllObjects];
        for (NSString *bundleID in bundleIDs) {
            if (bundleID.length > 0) [GP_hiddenIconIDs() addObject:bundleID];
        }

        // 先放开不再需要的（hideDesktopIcon 的 hidden=NO 会把它从集合里删掉，
        // 所以上面先重建集合、这里只处理「曾经藏过、现在不要了」的那些）。
        for (NSString *bundleID in previous) {
            if ([want containsObject:bundleID]) continue;
            gusing_dockpager_hideDesktopIcon(bundleID, NO);
        }
        // 再逐页扫一遍把所有该藏的藏起来（懒加载的页由 setIcon: 那边兜住）。
        for (NSString *bundleID in bundleIDs) {
            if (bundleID.length == 0) continue;
            gusing_dockpager_hideDesktopIcon(bundleID, YES);
        }
    } @catch (__unused NSException *exception) {
    }
}

// 把 Dock 的列表模型压回系统原生容量（iPhone 上是 4 个）。
// 只出不进：多出来的图标搬回桌面页，绝不往 Dock 里插任何东西。
// 这是给 1.2.x 升上来的用户兜底的 —— 他们 Dock 模型里可能还留着 5、6 个。
NSUInteger gusing_dockpager_trimDockModelTo(NSUInteger limit) {
    if (![NSThread isMainThread]) return 0;
    if (limit < 4) limit = 4;
    // 上限必须 ≥ 写格子时允许的最大列数（GUsingDockPagerIconState 里是 40），
    // 否则「格子放到 18、这里封 12」会把第 13～18 个图标当成多余搬回桌面。
    if (limit > 40) limit = 40;
    NSUInteger moved = 0;
    @try {
        id dockModel = gusing_dockpager_dockListModel();
        if (!dockModel) return 0;

        // 注意：不要读模型自己的 -maxNumberOfIcons 来当上限 —— 那个 getter 被我们
        // hook 过，读到的是「目标容量」，拿它作判断等于自己跟自己比。
        NSArray *icons = GP_icons(dockModel);
        if (icons.count <= limit) return 0;

        // 从后往前摘，避免下标在摘的过程中变化。
        for (NSUInteger i = icons.count; i > limit; i--) {
            id icon = icons[i - 1];
            NSString *leaf = GP_send(icon, @"leafIdentifier");
            GP_removeFromDockModel(icon);
            if (GP_addIconToDesktopPages(icon, nil)) {
                moved++;
            } else {
                GP_putBackIntoDockModel(icon);   // 放不回去就先留在 Dock，下次再来
            }
            gusing_dockpager_log(@"[DockPager] Dock 容量回归：%@ %@", leaf ?: @"?",
                                 moved > 0 ? @"已搬回桌面" : @"搬不动，暂留 Dock");
        }
        if (moved > 0) GP_saveIconState();
    } @catch (NSException *exception) {
        gusing_dockpager_log(@"[DockPager] 压回 Dock 容量异常 %@: %@", exception.name, exception.reason);
    }
    return moved;
}

// 系统原生容量（iPhone 上 4 个）。老的调用点都走这个，语义不变。
NSUInteger gusing_dockpager_trimDockModelToNative(void) {
    return gusing_dockpager_trimDockModelTo(4);
}

void gusing_dockpager_unhideAllDesktopIcons(void) {
    for (NSString *bundleID in [GP_hiddenIconIDs() allObjects]) {
        gusing_dockpager_hideDesktopIcon(bundleID, NO);
    }
}

// ---- 第二优先方案：模型层「从主屏幕移除」-----------------------------------
//
// 和视图隐藏的区别，全在这三步里：
//   * 摘模型 → 那一格没了，后面的图标自动补位，新装的 App 不会隔着空格；
//   * 摘模型 → 那一格在系统眼里是空的，把别的图标拖过去只是普通落位，不会建文件夹；
//   * 摘模型 → 不存在「视图被复用后又冒出来」的幽灵图标，不用等翻页。
//
// 安全性：走的是系统自己「长按图标 → 移除 App → 从主屏幕移除」那条路，
// 图标留在 App 资源库，不在任何列表里、也不在 model.allIcons 里 —— 不是孤儿。
// 万一这个版本的 -removeIcon: 只摘列表不摘登记（那就是孤儿了），这里会立刻
// 把它塞回桌面页并判失败，绝不把隐患留给下次启动。

// 三态：1 = 仍被 SBIconModel 登记，0 = 已不在模型里，-1 = 判断不了。
static NSInteger GP_iconRegistration(id icon) {
    if (!icon) return 0;
    @try {
        id model = GP_send(GP_iconController(), @"model");
        NSArray *all = GP_send(model, @"allIcons");
        if (![all isKindOfClass:[NSArray class]]) return -1;
        return [all containsObject:icon] ? 1 : 0;
    } @catch (__unused NSException *exception) {
        return -1;
    }
}

// 这个图标现在还有没有「家」：在某个文件夹里，或挂在某个列表上。
//
// 为什么不用 allIcons 判断孤儿：iOS 14 起「从主屏幕移除」的 App 会进 App 资源库，
// 它**照样**登记在 SBIconModel 的 allIcons 里（资源库也要显示它），只是不在桌面页。
// 把这种状态当孤儿放回桌面，正是「拖进 Dock 后桌面图标 1-2 秒才消失」
//（判定失败 → 退回视图隐藏）和「从 Dock 拉不回桌面」（它其实还在桌面模型里）的根因。
// 真正的孤儿只有一种：登记了、却不在任何列表、也不在任何文件夹里。
static BOOL GP_iconHasHome(id icon) {
    if (!icon) return NO;
    @try {
        if (GP_send(icon, @"folder")) return YES;
        id dockModel = gusing_dockpager_dockListModel();
        if (dockModel && [GP_icons(dockModel) containsObject:icon]) return YES;
        NSArray *lists = GP_send(GP_rootFolder(), @"lists");
        if (![lists isKindOfClass:[NSArray class]]) return NO;
        for (id list in lists) {
            if ([GP_icons(list) containsObject:icon]) return YES;
        }
    } @catch (__unused NSException *exception) {
        return YES;   // 判断不了就当有家，宁可少动也别把图标搬来搬去
    }
    return NO;
}

// 这个 folder 是不是「桌面上的用户文件夹」（Dock 里的文件夹、App 资源库都不算）。
// 判据：folder 自己的 folderIcon 挂在某一页桌面上。
static BOOL GP_folderIsUserDesktopFolder(id folder, id dockModel) {
    if (!folder) return NO;
    @try {
        id folderIcon = GP_send(folder, @"folderIcon");
        if (!folderIcon) return NO;
        NSArray *lists = GP_send(GP_rootFolder(), @"lists");
        if (![lists isKindOfClass:[NSArray class]]) return NO;
        for (id page in lists) {
            if (dockModel && page == dockModel) continue;
            if ([GP_icons(page) containsObject:folderIcon]) return YES;
        }
    } @catch (__unused NSException *exception) {
        return NO;
    }
    return NO;
}

// 按 bundle id 找「桌面页上活着的那个实例」。Dock 页与文件夹里的不算。
static id GP_desktopIconForBundle(NSString *bundleID, id dockModel) {
    if (bundleID.length == 0) return nil;
    NSArray *lists = GP_send(GP_rootFolder(), @"lists");
    if (![lists isKindOfClass:[NSArray class]]) return nil;
    for (id page in lists) {
        if (dockModel && page == dockModel) continue;
        id icon = GP_iconInListByLeaf(page, bundleID);
        if (icon) return icon;
    }
    return nil;
}

// 强制桌面图标列表重新排版。
//
// 模型改完（从主屏幕移除 / 放回桌面）之后，如果不主动排一次，旧的 SBIconView
// 会继续挂在原来的位置 —— 这就是「幽灵图标」，要等用户左右翻页、视图被复用重建
// 才会消失。所以这里**立刻**排一次（松手当帧就把旧视图吃掉），0.1 秒后再补一次
//（系统自己的模型变更通知这时才跑完，可能又按旧状态排了一遍）。
static void GP_relayoutDesktopIconViewsNow(void) {
    @try {
        Class listViewClass = NSClassFromString(@"SBIconListView");
        if (!listViewClass) return;
        NSMutableArray<UIWindow *> *windows = [NSMutableArray array];
        if (@available(iOS 13.0, *)) {
            for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
                if (![scene isKindOfClass:[UIWindowScene class]]) continue;
                UIWindowScene *windowScene = (UIWindowScene *)scene;
                [windows addObjectsFromArray:windowScene.windows];
            }
        }
        for (UIWindow *window in windows) {
            if (window.hidden || window.alpha < 0.01) continue;
            // 广度优先：找到 SBIconListView 就重排，层级很浅，最多几层就到。
            NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:window];
            NSUInteger guard = 0;
            while (queue.count > 0 && guard < 2000) {
                UIView *view = queue.firstObject;
                [queue removeObjectAtIndex:0];
                guard++;
                if ([view isKindOfClass:listViewClass]) {
                    [view setNeedsLayout];
                    GP_void(view, @"layoutIconsNow");
                    continue;
                }
                for (UIView *sub in [view.subviews copy]) [queue addObject:sub];
            }
        }
    } @catch (__unused NSException *exception) {
    }
}

void gusing_dockpager_relayoutDesktopIconViews(void) {
    if (![NSThread isMainThread]) return;
    GP_relayoutDesktopIconViewsNow();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        GP_relayoutDesktopIconViewsNow();
    });
}

// 开机自愈：同一个 SBIcon 对象如果既在 Dock 里、又在某个桌面页里，
// 把桌面那份摘掉。这是用户已经攒下来的「幽灵图标」的清理入口 ——
// 以前版本搬移失败时会留下这种双份状态，重装插件并不会自动变干净。
NSUInteger gusing_dockpager_dedupeDockDuplicates(void) {
    if (![NSThread isMainThread]) return 0;
    NSUInteger removed = 0;
    @try {
        id dockModel = gusing_dockpager_dockListModel();
        if (!dockModel) return 0;
        NSArray *dockIcons = GP_icons(dockModel);
        if (dockIcons.count == 0) return 0;

        NSArray *lists = GP_send(GP_rootFolder(), @"lists");
        if (![lists isKindOfClass:[NSArray class]]) return 0;

        for (id list in (NSArray *)lists) {
            if (list == dockModel) continue;
            NSArray *icons = GP_icons(list);
            if (![icons isKindOfClass:[NSArray class]]) continue;
            for (id icon in [icons copy]) {
                if (![dockIcons containsObject:icon]) continue;
                GP_voidObj(list, @"removeIcon:", icon);
                if ([GP_icons(list) containsObject:icon]) {
                    GP_voidObjOptions(list, @"removeIcon:options:", icon, 0);
                }
                if (![GP_icons(list) containsObject:icon]) {
                    removed++;
                    gusing_dockpager_log(@"[DockPager] 幽灵清理：%@ 已从桌面页摘掉",
                                         GP_send(icon, @"leafIdentifier") ?: @"?");
                }
            }
        }
        if (removed > 0) {
            GP_saveIconState();
            GP_relayoutDesktopIconViewsNow();
        }
    } @catch (__unused NSException *exception) {
    }
    return removed;
}

// Dock 的图标列表（原生那条）被我们藏起来之后，系统就不再给它排图标了。
// 关开关时把 hidden 关回去还必须强制排一次，否则看到的是一个空 Dock ——
// 用户点「关闭」直接「Dock 消失」就是这么来的。
void gusing_dockpager_relayoutDockIconViews(UIView *dockView) {
    if (![NSThread isMainThread]) return;
    Class listViewClass = NSClassFromString(@"SBIconListView");
    if (!listViewClass) return;
    UIView *root = dockView;
    if (!root) {
        // 没给 Dock 就从窗口里找 SBDockView。
        Class dockClass = NSClassFromString(@"SBDockView");
        NSMutableArray<UIWindow *> *allWindows = [NSMutableArray array];
        if (@available(iOS 13.0, *)) {
            for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
                if (![scene isKindOfClass:[UIWindowScene class]]) continue;
                [allWindows addObjectsFromArray:((UIWindowScene *)scene).windows];
            }
        }
        for (UIWindow *window in allWindows) {
            if (!dockClass) break;
            if ([window isKindOfClass:dockClass]) { root = window; break; }
        }
    }
    @try {
        NSMutableArray<UIView *> *queue = [NSMutableArray array];
        if (root) [queue addObject:root];
        NSUInteger guard = 0;
        while (queue.count > 0 && guard < 400) {
            UIView *view = queue.firstObject;
            [queue removeObjectAtIndex:0];
            guard++;
            if ([view isKindOfClass:listViewClass]) {
                [view setNeedsLayout];
                GP_void(view, @"layoutIconsNow");
            }
            for (UIView *sub in [view.subviews copy]) [queue addObject:sub];
        }
    } @catch (__unused NSException *exception) {
    }
}

BOOL gusing_dockpager_removeAppFromDesktop(NSString *bundleID, NSDictionary *origin) {
    if (bundleID.length == 0) return NO;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            gusing_dockpager_removeAppFromDesktop(bundleID, origin);
        });
        return YES;
    }
    @try {
        id dockModel = gusing_dockpager_dockListModel();
        id icon = GP_desktopIconForBundle(bundleID, dockModel);
        if (!icon) {
            // 桌面上已经没有它了：要么本来就在资源库，要么前一次已经摘掉。
            return YES;
        }
        if (!origin) origin = gusing_dockpager_iconOrigin(icon);

        id iconModel = GP_send(GP_iconController(), @"model");
        GP_voidObj(iconModel, @"removeIcon:", icon);
        if (GP_desktopIconForBundle(bundleID, dockModel)) {
            GP_voidObjOptions(iconModel, @"removeIcon:options:", icon, 0);
        }

        BOOL stillOnDesktop = (GP_desktopIconForBundle(bundleID, dockModel) != nil);
        NSInteger registration = GP_iconRegistration(icon);
        if (stillOnDesktop) {
            gusing_dockpager_log(@"[DockPager] 主屏幕移除失败：%@ 还在桌面页上，保持原样", bundleID);
            return NO;
        }
        // 列表里已经没有了。剩下的问题只有一个：它会不会变成孤儿图标。
        //
        // 「从主屏幕移除」在 iOS 14+ 的语义是把图标交给 App 资源库 —— 它仍然登记在
        // allIcons 里，也仍然挂在资源库那个 folder 上。这是系统的正常状态，不是孤儿。
        // 只有当它既不在任何列表、也不在任何文件夹里，才是真孤儿（下次启动一致性检查
        // 会按旧格号往满页里插 → 断言 → 安全模式）。那种情况立刻放回桌面并判失败。
        if (registration == 1 && !GP_iconHasHome(icon)) {
            GP_addIconToDesktopPages(icon, origin);
            gusing_dockpager_log(@"[DockPager] 主屏幕移除不安全（模型登记但无家可归），已放回桌面：%@", bundleID);
            return NO;
        }

        GP_saveIconState();
        gusing_dockpager_relayoutDesktopIconViews();
        gusing_dockpager_log(@"[DockPager] 已从主屏幕移除 %@（图标保留在 App 资源库，桌面自动补位）", bundleID);
        return YES;
    } @catch (NSException *exception) {
        gusing_dockpager_log(@"[DockPager] 主屏幕移除异常 %@: %@", exception.name, exception.reason);
        return NO;
    }
}

NSUInteger gusing_dockpager_syncAppsOutOfDesktop(NSArray<NSString *> *bundleIDs) {
    if (bundleIDs.count == 0) return 0;
    if (![NSThread isMainThread]) return 0;

    // 只做一个很短的防抖：apply 在一次 Dock 布局里可能被连着调好几次。
    // 不能像老代码那样限 60 秒 —— 启动时「把老版本超量 Dock 压回桌面」之后再调这里，
    // 会被 60 秒的窗口吃掉，压回桌面的图标就一直留在桌面上。
    static NSTimeInterval lastStamp = 0;
    NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
    if (now - lastStamp < 1.5) return 0;
    lastStamp = now;

    NSUInteger count = 0;
    for (NSString *bundleID in bundleIDs) {
        if (bundleID.length == 0) continue;
        if (!gusing_dockpager_isIconOnDesktop(bundleID)) continue;   // 已经不在了
        if (count >= 12) break;
        if (gusing_dockpager_removeAppFromDesktop(bundleID, nil)) count++;
    }
    if (count > 0) {
        gusing_dockpager_log(@"[DockPager] 对齐配置：已把 %lu 个仍在桌面的图标从主屏幕移除",
                             (unsigned long)count);
    }
    return count;
}

// 把「在模型里、却不在任何列表里」的图标（孤儿图标）随便找一页有空位的放回去。
//
// 为什么需要它：SBIconModel 启动时会跑 checkModelConsistencyInRootFolder，发现孤儿图标
// 就按它记着的格子号往列表里插；格子号一旦超出该页容量（典型是 24 格塞第 25 个），
// 系统直接抛 NSInternalInconsistencyException → 没人接 → abort → ElleKit 判失败进安全模式。
// 老版本 1.2.x 把图标搬进/搬出 Dock 时留下过这种孤儿，用户就被锁在安全模式里。
//
// 这里在异常被拦下之后调用：给每个孤儿找一个还有空位的页，正常插进去，模型就一致了。
// 全程逐个 @try，插不进去就跳过 —— 宁可少放一个，也绝不能再抛异常。
NSUInteger gusing_dockpager_placeOrphanIconsInRootFolder(id rootFolder) {
    if (!rootFolder) return 0;
    NSUInteger placed = 0;
    @try {
        id model = GP_send(rootFolder, @"iconModel");
        id allIcons = model ? GP_send(model, @"allIcons") : nil;
        if (![allIcons isKindOfClass:[NSArray class]]) allIcons = GP_send(rootFolder, @"icons");
        if (![allIcons isKindOfClass:[NSArray class]]) return 0;

        NSArray *lists = GP_send(rootFolder, @"lists");
        if (![lists isKindOfClass:[NSArray class]]) return 0;

        // 收集「已经在某个列表里」的图标。
        NSMutableSet *known = [NSMutableSet set];
        for (id listModel in lists) {
            NSArray *icons = GP_icons(listModel);
            if (icons) [known addObjectsFromArray:icons];
        }

        SEL maxSel = NSSelectorFromString(@"maxNumberOfIcons");
        for (id icon in (NSArray *)allIcons) {
            if ([known containsObject:icon]) continue;
            if ([icon isKindOfClass:[NSArray class]]) continue;   // 文件夹自身不搬
            NSString *leaf = GP_send(icon, @"leafIdentifier");
            if (![leaf isKindOfClass:[NSString class]]) continue;   // 只救真实图标

            BOOL done = NO;
            for (id page in lists) {
                NSArray *pageIcons = GP_icons(page);
                if (!pageIcons) continue;
                unsigned long long capacity = 24;
                if ([page respondsToSelector:maxSel]) {
                    capacity = ((unsigned long long (*)(id, SEL))objc_msgSend)(page, maxSel);
                }
                if (capacity > 0 && pageIcons.count >= capacity) continue;
                @try {
                    if (GP_idObjIdxOptions(page, @"insertIcon:atIndex:options:", icon,
                                           pageIcons.count, 0)) {
                        done = [GP_icons(page) containsObject:icon];
                    }
                } @catch (__unused NSException *exception) {
                    done = NO;
                }
                if (done) break;
            }
            if (done) {
                placed++;
                gusing_dockpager_log(@"[DockPager] 孤儿图标 %@ 已放回桌面页", leaf);
            } else {
                gusing_dockpager_log(@"[DockPager] 孤儿图标 %@ 找不到空位，先挂着", leaf);
            }
        }
        // 这里**不能**调 GP_saveIconState：那个函数会去拿 SBIconController sharedInstance，
        // 而我们此刻正处在 SBIconController 的初始化过程中（异常就是从它的 layout 里抛出来的），
        // 重入 sharedInstance 很可能拿到半成品或者直接死锁。落盘交给系统自己后面的正常流程。
    } @catch (NSException *exception) {
        gusing_dockpager_log(@"[DockPager] 收孤儿图标异常 %@: %@", exception.name, exception.reason);
    }
    return placed;
}

void gusing_dockpager_hideDesktopIcon(NSString *bundleID, BOOL hidden) {
    if (bundleID.length == 0) return;
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            gusing_dockpager_hideDesktopIcon(bundleID, hidden);
        });
        return;
    }
    @try {
        BOOL ours = [GP_hiddenIconIDs() containsObject:bundleID];
        if (hidden) {
            [GP_hiddenIconIDs() addObject:bundleID];
        } else {
            [GP_hiddenIconIDs() removeObject:bundleID];
        }

        id iconViewMap = GP_send(GP_iconController(), @"iconViewMap");
        id views = GP_send(iconViewMap, @"allIconViews");
        if ([views isKindOfClass:[NSArray class]]) {
            for (id view in (NSArray *)views) {
                if (![view isKindOfClass:[UIView class]]) continue;
                id icon = GP_send(view, @"icon");
                if (!icon) continue;
                NSString *identity = gusing_dockpager_iconIdentity(icon);
                if (![identity isKindOfClass:[NSString class]] || ![identity isEqualToString:bundleID]) continue;
                GP_applyHiddenStateToView((UIView *)view, hidden, ours);
            }
        }

        // 再扫一遍真实界面：iconViewMap 里的实例可能已经过期（图标状态重载过），
        // 而且翻页后才创建的图标视图根本不在 map 里。隐藏和放开两个方向都要扫，
        // 否则「藏」会在某次重建后失效 → 桌面冒出和 Dock 重复的图标。
        UIWindow *keyWindow = nil;
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *window in ((UIWindowScene *)scene).windows) {
                if (window.isKeyWindow) { keyWindow = window; break; }
            }
            if (keyWindow) break;
        }
        GP_walkViewsForIcon(keyWindow.rootViewController.view ?: keyWindow,
                            bundleID, hidden, ours, 0);
    } @catch (__unused NSException *exception) {
    }
}

// 搬完自检 + 落盘。返回 NO 表示这一搬不成立，调用方必须当成「没搬成」。
//
// 两道检查都是为了不制造孤儿图标（1.2.x 无限安全模式的唯一来源）：
//   1. 图标必须真的在那个 Dock 列表里；
//   2. SBIconModel 必须仍然登记着它 —— 列表里有、模型没登记 = 重启后就成了孤儿。
// 第 2 条不过就当场撤回（从 Dock 摘掉、放回桌面页），退回视图隐藏。
static BOOL GP_finishDockMove(id icon, id dockModel) {
    if (!icon || !dockModel) return NO;
    if (![GP_icons(dockModel) containsObject:icon]) {
        gusing_dockpager_log(@"[DockPager] 搬移自检：图标没进 Dock 列表，当作未搬");
        return NO;
    }
    if (!GP_iconRegisteredInModel(icon)) {
        GP_removeFromDockModel(icon);
        GP_addIconToDesktopPages(icon, nil);
        gusing_dockpager_log(@"[DockPager] 搬移自检：模型未登记，已撤回并退回第二方案");
        return NO;
    }
    // 最后一道去重：同一个 SBIcon 对象只允许待在 Dock 一个列表里。
    //
    // 这一步是「幽灵图标」的最后一道闸门。insertIcon: 在不同版本上可能表现为
    // 「移动」（源页自动摘除）也可能是「复制」（源页还留着）；只要源页没摘干净，
    // 桌面上就会同时出现一个和 Dock 一模一样的图标，点它还没反应。
    // 前面对 removeIcon: 的调用都不校验结果，这里统一按「实际数组内容」复查。
    @try {
        NSArray *lists = GP_send(GP_rootFolder(), @"lists");
        if ([lists isKindOfClass:[NSArray class]]) {
            for (id list in (NSArray *)lists) {
                if (list == dockModel) continue;
                if (![GP_icons(list) containsObject:icon]) continue;
                GP_voidObj(list, @"removeIcon:", icon);
                if ([GP_icons(list) containsObject:icon]) {
                    GP_voidObjOptions(list, @"removeIcon:options:", icon, 0);
                }
                if ([GP_icons(list) containsObject:icon]) {
                    gusing_dockpager_log(@"[DockPager] 幽灵图标：%@ 仍留在另一列表里，摘不掉",
                                         GP_send(icon, @"leafIdentifier") ?: @"?");
                }
            }
        }
    } @catch (__unused NSException *exception) {
    }

    GP_saveIconState();
    // 模型改了但视图没排：那一刻桌面上还会残留旧图标（幽灵），必须主动重排。
    gusing_dockpager_relayoutDesktopIconViews();
    return YES;
}

// ---- 搬移失败原因（给设置面板显示）----------------------------------------
//
// 以前面板只知道「Dock 里没有它」，分不清「正在搬」「被容量挡住」「模型拒收」。
// 这里把每一次尝试的具体原因按 bundle id 记下来，面板照原样显示，
// 用户截图就能直接看出是哪一环断了。
static NSMutableDictionary<NSString *, NSString *> *GP_moveFailureStore(void) {
    static NSMutableDictionary *store;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        store = [NSMutableDictionary dictionary];
    });
    return store;
}

static void GP_noteMoveFailure(NSString *bundleID, NSString *reason) {
    if (bundleID.length == 0 || reason.length == 0) return;
    @try {
        GP_moveFailureStore()[bundleID] = reason;
    } @catch (__unused NSException *exception) {
    }
}

NSString *gusing_dockpager_moveFailureReason(NSString *bundleID) {
    if (bundleID.length == 0) return nil;
    return GP_moveFailureStore()[bundleID];
}

void gusing_dockpager_clearMoveFailureReason(NSString *bundleID) {
    if (bundleID.length == 0) return;
    @try {
        [GP_moveFailureStore() removeObjectForKey:bundleID];
    } @catch (__unused NSException *exception) {
    }
}

// 给面板/请求消费方用：搬不动的时候把原因写进去，设置页直接显示红字。
void gusing_dockpager_noteMoveFailureReason(NSString *bundleID, NSString *reason) {
    GP_noteMoveFailure(bundleID, reason);
}

NSUInteger gusing_dockpager_relaxDockCapacityNow(void) {
    @try {
        id dockModel = gusing_dockpager_dockListModel();
        if (!dockModel) return 0;
        // 顺手把「哪个对象是 Dock 模型」的缓存刷新掉：
        // Dock 视图重建后列表模型可能换成新对象，缓存不更新的话
        // 容量 getter 钩子会对新对象失效（读回来还是 4）。
        g_dockModel = dockModel;
        g_dockModelStamp = [[NSProcessInfo processInfo] systemUptime];
        GP_forceDockModelCapacity(dockModel, gusing_dockpager_desiredDockCapacity());
        return GP_dockCapacity(dockModel);
    } @catch (__unused NSException *exception) {
        return 0;
    }
}

// 一行诊断串，写进配置让面板显示：模型类名 / 容量 / 已用。
NSString *gusing_dockpager_dockDiagnostics(void) {
    @try {
        id dockModel = gusing_dockpager_dockListModel();
        if (!dockModel) return @"读不到 Dock 列表模型";
        return [NSString stringWithFormat:@"%@ · 容量 %lu · 已用 %lu",
                NSStringFromClass([dockModel class]),
                (unsigned long)GP_dockCapacity(dockModel),
                (unsigned long)[GP_icons(dockModel) count]];
    } @catch (__unused NSException *exception) {
        return @"读 Dock 状态时异常";
    }
}

// ---- 容量闸门 ------------------------------------------------------------
//
// 读模型自己的 getter，拿到的是 hook 之后的值 —— 也就是说这里能直接验证
// 「容量确实被放开了」，而不是相信「我们已经装了 hook」。
// 这一步是整个真搬移的安全阀：读回来还是 4 就绝不插图标。
static NSUInteger GP_dockCapacity(id dockModel) {
    if (!dockModel) return 0;
    for (NSString *name in @[@"maxNumberOfIcons", @"maxIconCount",
                             @"maximumNumberOfIcons", @"iconCapacity"]) {
        SEL sel = NSSelectorFromString(name);
        if (![dockModel respondsToSelector:sel]) continue;
        unsigned long long value = ((unsigned long long (*)(id, SEL))objc_msgSend)(dockModel, sel);
        if (value > 0) return (NSUInteger)value;
    }
    return 0;
}

// 把放宽后的容量**真正写进** Dock 列表模型（不是只靠 getter 钩子）。
//
// 列表模型内部可能拿自己的 ivar 判越界：这时候 hook -maxNumberOfIcons 返回 12
// 也没用，insertIcon 还是会被拒。所以有 setter 就直接 set 进去。
// 只在确实存在 setter 时调，并且传的值一定 ≥ 已用数，绝不把上限压到已用之下。
static void GP_forceDockModelCapacity(id dockModel, NSUInteger capacity) {
    if (!dockModel || capacity == 0) return;
    @try {
        NSUInteger used = [GP_icons(dockModel) count];
        if (capacity < used) capacity = used;
        unsigned long long value = (unsigned long long)capacity;
        for (NSString *name in @[@"setMaxNumberOfIcons:", @"setMaxIconCount:",
                                 @"setMaximumNumberOfIcons:", @"setIconCountLimit:"]) {
            SEL sel = NSSelectorFromString(name);
            if (![dockModel respondsToSelector:sel]) continue;
            @try {
                ((void (*)(id, SEL, unsigned long long))objc_msgSend)(dockModel, sel, value);
            } @catch (__unused NSException *exception) {
            }
        }
        // 只放开 maxNumberOfIcons 没用：iOS 16 按**格子**落位，格子不够就把溢出的挤掉。
        // 这一步必须跟容量写在同一个地方，少一个就会出现「容量 6、实际 4」。
        gusing_dockpager_syncDockGridSize();
    } @catch (__unused NSException *exception) {
    }
}

BOOL gusing_dockpager_canMoveIntoDock(void) {
    if (![NSThread isMainThread]) return NO;
    // 自愈：%ctor 那会儿类可能还没加载，这里每次进来都试着补装一次（幂等）。
    if (!g_dockCapacityHookActive) gusing_dockpager_installDockCapacityHook();
    if (!g_dockCapacityHookActive) return NO;
    @try {
        id dockModel = gusing_dockpager_dockListModel();
        if (!dockModel) return NO;
        // 插之前先把格子放大到目标列数：iOS 16 按格子落位，格子不够插了也白插。
        gusing_dockpager_syncDockGridSize();
        NSUInteger capacity = GP_dockCapacity(dockModel);
        NSUInteger used = [GP_icons(dockModel) count];
        if (capacity == 0) {
            // 读不到容量：钩子是装上了（有方法可 hook），但 getter 名字不认识。
            // 这种情况仍然允许尝试 —— 列表模型自己会拒绝越界插入，最差是「插不进去」，
            // 不会留下孤儿图标。以前这里一律判死，结果真搬移永远用不上。
            static BOOL loggedNoGetter = NO;
            if (!loggedNoGetter) {
                loggedNoGetter = YES;
                gusing_dockpager_log(@"[DockPager] 读不到 Dock 容量 getter，按「允许尝试、失败即回退」处理");
            }
            return YES;
        }
        if (capacity <= 4) {   // 钩子装了但没生效（还是系统原生的 4）
            static BOOL logged = NO;
            if (!logged) {
                logged = YES;
                gusing_dockpager_log(@"[DockPager] Dock 容量仍是 %lu，真搬移暂不可用，改走主屏幕移除",
                                     (unsigned long)capacity);
            }
            return NO;
        }
        return used < capacity;
    } @catch (__unused NSException *exception) {
        return NO;
    }
}

NSUInteger gusing_dockpager_dockCapacityNow(void) {
    @try {
        return GP_dockCapacity(gusing_dockpager_dockListModel());
    } @catch (__unused NSException *exception) {
        return 0;
    }
}

// 这个 id 的图标现在还在桌面页上吗（Dock 不算）。App 比 bundle id，// 文件夹比 SBFolder 的 uniqueIdentifier —— 和配置里存的 id 是同一套规则。
// 只从「桌面各页」里摘掉图标，Dock 那一份原样留着。
// 用在「同一个图标既在 Dock 又在桌面页」的去重上：那两份里桌面那一份是我们造的副产物。
static BOOL GP_removeFromDesktopPages(id icon, id dockModel) {
    if (!icon) return NO;
    NSArray *lists = GP_send(GP_rootFolder(), @"lists");
    if (![lists isKindOfClass:[NSArray class]]) return NO;
    BOOL removed = NO;
    for (id page in (NSArray *)lists) {
        if (dockModel && page == dockModel) continue;
        if (![GP_icons(page) containsObject:icon]) continue;
        GP_voidObj(page, @"removeIcon:", icon);
        if (![GP_icons(page) containsObject:icon]) {
            removed = YES;
        } else {
            GP_voidObjOptions(page, @"removeIcon:options:", icon, 0);
            if (![GP_icons(page) containsObject:icon]) removed = YES;
        }
    }
    return removed;
}

// 把我们自己藏过的图标视图（带标记的那些）全部放出来。不依赖 bundle id 集合：
// 集合可能已经被清空，但视图上的 hidden 还留着 —— 那正是「原生 Dock 少一个图标」的来源。
static void GP_unhideAllMarkedViews(UIView *root, NSUInteger depth) {
    if (!root || depth > 10) return;
    for (UIView *view in [root.subviews copy]) {
        if (objc_getAssociatedObject(view, &kGUsingDockPagerHiddenViewKey)) {
            GP_applyHiddenStateToView(view, NO, NO);
        }
        GP_unhideAllMarkedViews(view, depth + 1);
    }
}

// 卸掉 Dock 容量钩子：maxNumberOfIcons 回到系统原生值（iPhone 上是 4）。
// 关掉插件后必须卸，否则原生 Dock 的「能装几个」还是我们放宽过的那个数，
// 用户往上拖图标时系统的溢出规则跟原生对不上（第 4 个一放，全都被挤回桌面）。
void gusing_dockpager_uninstallDockCapacityHook(void) {
    @try {
        // 逐个把 hook 换回原实现（1.5.5 起钩子可能挂在多个类上）。
        for (size_t i = 0; i < g_hookEntryCount; i++) {
            Class cls = objc_getClass(g_hookEntries[i].cls);
            if (!cls) continue;
            Method method = class_getInstanceMethod(cls, sel_registerName(g_hookEntries[i].sel));
            if (method) method_setImplementation(method, g_hookEntries[i].imp);
        }
        g_hookEntryCount = 0;

        Class rootCls = objc_getClass("SBRootFolder");
        if (rootCls && g_origRootMaxIconCountForDock) {
            Method method = class_getInstanceMethod(rootCls, sel_registerName("maxIconCountForDock"));
            if (method) method_setImplementation(method, g_origRootMaxIconCountForDock);
            g_origRootMaxIconCountForDock = NULL;
        }
        Class modelCls = objc_getClass("SBHIconModel");
        if (modelCls && g_origModelMaxIconCountForDock) {
            Method method = class_getInstanceMethod(modelCls, sel_registerName("maxIconCountForDock"));
            if (method) method_setImplementation(method, g_origModelMaxIconCountForDock);
            g_origModelMaxIconCountForDock = NULL;
        }
    } @catch (__unused NSException *exception) {
    }
    gusing_dockpager_noteDockCapacityHook(NO);
    gusing_dockpager_log(@"[DockPager] Dock 容量钩子已卸掉，恢复系统原生上限");
}

// 关闭插件时的「还原原生 Dock」。幂等，可以重复调用。
//
// 1.2.19 之前这里错得最狠的一步是：只看「Dock 模型里有没有」，而我们的 Dock
// 条目其实都被「从主屏幕移除」搬进了 App 资源库（模型里没有它们），于是这一段
// 把它们统统当成「两边都没有」，全部放回桌面 —— 用户关掉插件、再注销一次，
// 就看到 Dock 变空、四个图标全躺在最后一页上。
//
// 现在的顺序是：
//   1. 卸容量钩子（maxNumberOfIcons 回到系统原生值）；
//   2. 把被我们藏过的视图全部放出来；
//   3. 去重（同一个图标同时躺在 Dock 和桌面页 → 摘掉桌面那份，Dock 那份留着）；
//   4. **把配置里的 App 搬回 Dock 模型**，只补到原生 4 格 —— 关掉插件后
//      它们本来就该在 Dock 里，而不是被扔到桌面；
//   5. 超出 4 格的 Dock 图标搬回桌面；
//   6. 剩下「两边都没有」的才放回桌面；
//   7. 落盘 + 重排。
NSUInteger gusing_dockpager_restoreNativeDock(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            gusing_dockpager_restoreNativeDock();
        });
        return 0;
    }

    NSUInteger fixed = 0;
    @try {
        id dockModel = gusing_dockpager_dockListModel();
        if (!dockModel) {
            gusing_dockpager_log(@"[DockPager] 还原原生 Dock：暂时拿不到 Dock 模型，下次再试");
            return fixed;
        }

        // 1) 容量钩子先卸掉，后面读到的才是系统原生上限。
        gusing_dockpager_uninstallDockCapacityHook();

        // 2) 我们自己藏过的视图全部放出来（Dock 里少一个、桌面缺图标都靠这一步）。
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *window in ((UIWindowScene *)scene).windows) {
                GP_unhideAllMarkedViews(window, 0);
            }
        }
        gusing_dockpager_unhideAllDesktopIcons();

        // 原生 Dock 一屏放 4 个（maxNumberOfIcons 在这台机器上会读成 5，
        // 那是「模型上限」，不是「看见几个」；按 4 还原才和系统默认一致）。
        NSUInteger limit = 4;
        SEL maxSel = NSSelectorFromString(@"maxNumberOfIcons");
        if ([dockModel respondsToSelector:maxSel]) {
            unsigned long long native = ((unsigned long long (*)(id, SEL))objc_msgSend)(dockModel, maxSel);
            if (native > 0 && native < 32) limit = MIN((NSUInteger)native, (NSUInteger)4);
        }

        // 3) 去重：Dock 里有的图标，桌面页上的副本摘掉。
        for (id icon in [GP_icons(dockModel) copy]) {
            if (GP_iconOnDesktopPage(icon, dockModel)) {
                if (GP_removeFromDesktopPages(icon, dockModel)) {
                    fixed++;
                    gusing_dockpager_log(@"[DockPager] 还原：%@ 的桌面重复副本已摘掉（Dock 那份保留）",
                                         GP_send(icon, @"leafIdentifier") ?: @"?");
                }
            }
        }

        // 4) 配置里的 App 搬回 Dock —— 这是「关掉插件 Dock 变空」的正解。
        GUsingDockPagerConfig *config = [GUsingDockPagerConfig gusing_dockpager_shared];
        for (NSDictionary *item in [config gusing_dockpager_items]) {
            if (![item[@"kind"] isEqualToString:@"app"]) continue;
            id itemID = item[@"id"];
            if (![itemID isKindOfClass:[NSString class]] || [(NSString *)itemID length] == 0) continue;
            NSString *bundleID = (NSString *)itemID;
            if ([GP_icons(dockModel) count] >= limit) break;
            if (GP_iconInListByLeaf(dockModel, bundleID)) continue;   // 已经在 Dock 里

            id icon = GP_iconForBundle(bundleID);
            if (icon && GP_putBackIntoDockModel(icon)) {
                fixed++;
                gusing_dockpager_log(@"[DockPager] 还原：%@ 已搬回原生 Dock", bundleID);
                continue;
            }
            // 塞不进 Dock（图标取不到 / 模型拒绝）：至少保证它在桌面上看得见。
            if (!gusing_dockpager_isIconOnDesktop(bundleID)) {
                if (gusing_dockpager_restoreIconToDesktop(bundleID,
                        [config gusing_dockpager_originForIdentifier:bundleID])) {
                    fixed++;
                    gusing_dockpager_log(@"[DockPager] 还原：%@ 放回桌面", bundleID);
                }
            }
        }

        // 5) Dock 超过原生格数（老版本真搬移塞进去的第 5、6 个）→ 搬回桌面。
        fixed += gusing_dockpager_trimDockModelToNative();

        // 6) 仍然「两边都没有」的配置 App → 放回桌面。
        NSSet<NSString *> *dockIDs = [NSSet setWithArray:gusing_dockpager_dockModelBundleIDs()];
        for (NSDictionary *item in [config gusing_dockpager_items]) {
            if (![item[@"kind"] isEqualToString:@"app"]) continue;
            id itemID = item[@"id"];
            if (![itemID isKindOfClass:[NSString class]] || [(NSString *)itemID length] == 0) continue;
            if ([dockIDs containsObject:itemID]) continue;
            if (gusing_dockpager_isIconOnDesktop(itemID)) continue;
            if (gusing_dockpager_restoreIconToDesktop(itemID,
                    [config gusing_dockpager_originForIdentifier:itemID])) {
                fixed++;
            }
        }

        GP_saveIconState();
        gusing_dockpager_relayoutDockIconViews(nil);
        gusing_dockpager_relayoutDesktopIconViews();
    } @catch (NSException *exception) {
        gusing_dockpager_log(@"[DockPager] 还原原生 Dock 异常 %@: %@", exception.name, exception.reason);
    }
    return fixed;
}

BOOL gusing_dockpager_isIconOnDesktop(NSString *identifier) {    if (identifier.length == 0) return NO;
    if (![NSThread isMainThread]) return NO;
    @try {
        id dockModel = gusing_dockpager_dockListModel();
        NSArray *lists = GP_send(GP_rootFolder(), @"lists");
        if (![lists isKindOfClass:[NSArray class]]) return NO;
        for (id listModel in (NSArray *)lists) {
            if (dockModel && listModel == dockModel) continue;
            NSArray *pageIcons = GP_icons(listModel);
            if (![pageIcons isKindOfClass:[NSArray class]]) continue;
            for (id icon in pageIcons) {
                NSString *identity = gusing_dockpager_iconIdentity(icon);
                if ([identity isKindOfClass:[NSString class]] && [identity isEqualToString:identifier]) {
                    return YES;
                }
            }
        }
    } @catch (__unused NSException *exception) {
    }
    return NO;
}

