#pragma once

#import <Foundation/Foundation.h>

#ifdef __cplusplus
extern "C" {
#endif

// 真正把图标在系统的「桌面页 ↔ Dock」之间搬动。
//
// 为什么需要它：自绘的图标条只是显示层，图标仍然住在桌面页里，
// 所以拖进 Dock 之后桌面上还留着一个 —— 用户看到的是「假 Dock」。
// 这里直接改 SpringBoard 图标模型（SBIconListModel），把图标从它所在的那一页
// 摘下来、插进 Dock 的列表，桌面自然就不显示了，重启也记得住。
//
// 全部操作都在主线程同步执行，并且：
//   * 每个 selector 先 respondsToSelector 预检，不存在就换下一条路；
//   * 先插入、后摘除，任何一步失败都回滚，绝不出现「两处都没有」；
//   * 整体 @try/@catch，异常只记日志，不影响 SpringBoard。
//
// 返回 YES 表示模型已经改好（桌面图标会消失）；NO 表示这条路走不通，
// 调用方应该退回「只写配置」的老行为。

// 把一个 SBIcon（桌面图标视图的 icon 属性）搬进 Dock。
// 文件夹图标不会搬：它背后是一整棵子图标树，搬动会连带改掉里面所有图标的位置。
BOOL gusing_dockpager_moveIconToDock(id icon);

// 启动时调一次：在任何人动图标模型之前，把当前桌面布局备份一份。
// 备份路径 /var/mobile/Library/Logs/DockPager.IconState.before.plist，只备份一次。
void gusing_dockpager_prepareIconStateBackup(void);

// 按 bundle id 找图标并搬进 Dock（拿不到 SBIcon 对象时的备用入口）。
BOOL gusing_dockpager_moveBundleToDock(NSString *bundleID);

// 把 Dock 里的某个图标搬回桌面页。只在「确实搬进过 Dock」时才需要。
BOOL gusing_dockpager_moveBundleOutOfDock(NSString *bundleID);

// 记下图标现在住在哪一页第几个：{ list: 页序号, index: 页内下标 }。
// 桌面上的返回 nil（在 Dock 里 / 在文件夹里 / 取不到都算 nil）。
NSDictionary *gusing_dockpager_iconOrigin(id icon);

// 「从 Dock 移出」的主路径：把图标从 Dock 的列表模型里摘掉，再放回桌面页。
// origin 是当初拖进 Dock 时记下的位置（可为 nil）；有就尽量回到原位，
// 没有就交给 SBIconModel 自己找位置。
// 返回 YES 表示已经确认「Dock 里没有它，且桌面某一页里有它」。
BOOL gusing_dockpager_restoreIconToDesktop(NSString *bundleID, NSDictionary *origin);

// 按 bundle id 现查图标现在在第几页第几格（拖入时补记原位置用）。
NSDictionary *gusing_dockpager_originForBundle(NSString *bundleID);

// Dock 模型里现在装着哪些 App 的 bundle id（不含文件夹）。
NSArray<NSString *> *gusing_dockpager_dockModelBundleIDs(void);

// 补救搁浅图标：把「在 Dock 模型里、又不在任何桌面页、且不在 keepBundleIDs 里」
// 的图标全部搬回桌面页。这些是早期「真搬移」版本留下的孤儿图标 ——
// 自绘 Dock 不显示它们、真 Dock 列表又被盖住，用户只能在 App 资源库里找回。
// 必须在主线程调用；返回救回来的个数。
NSUInteger gusing_dockpager_rescueOrphansFromDock(NSArray<NSString *> *keepBundleIDs);

// 一次性对齐：把「配置里已经在 Dock、但实际还躺在桌面上」的 App 搬进 Dock。
// 用于升级上来的老配置（以前拖进去只是写配置，桌面没动），以及重启后模型被打回原位的情况。
// 内部限频：同一批 bundle id 60 秒内只做一次，避免每次 Dock 布局都改图标模型。
// 返回真正搬动的个数。
NSUInteger gusing_dockpager_syncAppsToDock(NSArray<NSString *> *bundleIDs);

// 同上，另外把「这次真正搬成功的 id」追加到 moved 里 —— 调用方据此决定还要不要隐藏。
NSUInteger gusing_dockpager_syncAppsToDockReporting(NSArray<NSString *> *bundleIDs,
                                                    NSMutableArray<NSString *> *moved);

// Dock 的图标列表模型（SBIconListModel）；拿不到返回 nil。
id gusing_dockpager_dockListModel(void);

// 给 maxIconCount 的 hook 用：不取模型，只跟缓存比对，可以高频调用。
BOOL gusing_dockpager_isDockListModel(id model);

// 关掉插件时调用：把这个会话里藏过的桌面图标全部恢复显示。
void gusing_dockpager_unhideAllDesktopIcons(void);

// ---- Dock 容量：真搬移的前提 ----------------------------------------------
//
// 系统把 Dock 列表的上限写死成 4 个（iPhone 的 maxNumberOfIcons）。1.2.x 把第 5 个
// 图标塞进去之后，插件一旦没加载（安全模式）或被卸载，SpringBoard 启动时的一致性检查
// 就会往已满的列表插图标 → SBIconListModel -bestGridCellIndexForInsertingIcon: 断言
// → abort → 安全模式。
//
// 结论不是「不能搬」，而是「搬之前必须先把容量放开」：AppTools 的底栏布局也是先
// 放宽 maxNumberOfIcons、再改 Dock 行列，Dock 才能真的装下更多图标。这里对应的是
// Hooks 里 GUsingDockPagerDockCapacity 那组 hook。

// 希望 Dock 能容纳多少个图标（由配置条目数算，含余量）。默认 18。
void gusing_dockpager_setDesiredDockCapacity(NSUInteger capacity);
NSUInteger gusing_dockpager_desiredDockCapacity(void);

// 容量策略（唯一一份，启动、设置面板、布局回调都用它）：
//   · 翻页：18 格 = 6 格 × 3 页；
//   · 不翻页：10 格（一行最多 10 个，再多就点不准）。
// 两种都必须 ≥ 已用数 —— 容量比图标少，下次开机一致性检查就会越界 abort。
// 纯计算，不碰任何系统对象，可以安全地在 %ctor 里调用。
#define GUSING_DOCKPAGER_PAGED_CAPACITY 18
#define GUSING_DOCKPAGER_SINGLE_PAGE_CAPACITY 10

static inline NSUInteger gusing_dockpager_capacityTargetForUsedCount(NSUInteger used, BOOL paging) {
    NSUInteger capacity = paging ? GUSING_DOCKPAGER_PAGED_CAPACITY : GUSING_DOCKPAGER_SINGLE_PAGE_CAPACITY;
    return used > capacity ? used : capacity;
}

// %ctor 里装好容量 hook 之后置位；没置位就说明这条路不可用，一律不搬模型。
void gusing_dockpager_noteDockCapacityHook(BOOL active);

// 运行时安装 Dock 容量钩子（可重复调用，成功一次就生效）。
//
// 为什么不用 Logos 的 %init：%ctor 执行时 SpringBoardHome 未必已经加载完，
// objc_getClass("SBIconListModel") 可能是 nil，那一次 %init 就白装了 —— 之后
// 容量一直是 4，真搬移被闸门挡掉，用户看到的就全是「只隐藏」的幽灵图标。
// 所以改成 method_setImplementation，哪个时刻类在就哪个时刻装，且能被反复调用。
BOOL gusing_dockpager_installDockCapacityHook(void);

// 现在把图标搬进 Dock 安全吗：钩子生效 + Dock 容量确实被放开 + 还有空格。
// 任何一条不满足都返回 NO，调用方必须退回「只写配置」的老行为。
BOOL gusing_dockpager_canMoveIntoDock(void);

// 卸掉 Dock 容量钩子，让 maxNumberOfIcons 回到系统原生值（4）。
// 关闭插件时必须调 —— 否则原生 Dock 的有效上限还是我们放宽后的数，溢出行为跟原生不一致。
void gusing_dockpager_uninstallDockCapacityHook(void);

// 关闭插件时把 Dock 还原成系统原生状态（幂等，可重复调用，建议每次「关」只调一次）。
// 做的事：卸容量钩子 → 去掉「Dock 和桌面页各一份」的重复副本（保留 Dock 那份）
// → 压回原生容量 → 只在插件里出现、模型两边都没有的 App 放回桌面 → 重排 + 落盘。
// Dock 模型里本来就有的图标一律不碰。
NSUInteger gusing_dockpager_restoreNativeDock(void);

// Dock 列表现在的容量上限（读模型 getter，hook 之后的值）。诊断日志用。
NSUInteger gusing_dockpager_dockCapacityNow(void);

// 立刻把「放宽后的容量」写进 Dock 列表模型（有 setter 才生效），返回写完之后读到的容量。
// 只 hook getter 不够时靠它：模型内部可能拿自己的 ivar 判越界。
NSUInteger gusing_dockpager_relaxDockCapacityNow(void);

// 最近一次「把某个 App 搬进 Dock」失败的具体原因（中文，直接给设置面板显示）。
// 成功搬入时会清掉。
NSString *gusing_dockpager_moveFailureReason(NSString *bundleID);
void gusing_dockpager_clearMoveFailureReason(NSString *bundleID);

// 一行 Dock 诊断：模型类名 · 容量 · 已用。写进配置给面板显示。
NSString *gusing_dockpager_dockDiagnostics(void);

// 这个 id 的图标现在是否还躺在桌面某一页（含文件夹图标，按唯一 id 比对）。
// 搬移成功后它就不在桌面了；隐藏兜底只处理「还在桌面」的那些。
BOOL gusing_dockpager_isIconOnDesktop(NSString *identifier);

// ---- 第二优先方案：模型层「从主屏幕移除」-----------------------------------
//
// 真搬进 Dock 走不通时（容量钩子装不上 / 模型拒绝插入），以前是「把图标视图
// hidden 掉」。那个做法有三个必然的坏结果，1.2.13 全撞上了：
//   1. 图标还在模型里占着格子 → 桌面留空格，后面的图标不补位，新装的 App
//      隔着空格往后排；
//   2. 视图是懒加载/复用的 → 藏过的图标视图换个页又冒出来（幽灵图标），
//      要左右滑几次才消失；
//   3. 那个格子在模型里仍然「有图标」 → 把别的图标拖过去，系统判定两图重叠，
//      直接建一个文件夹。
//
// 现在改成走系统自己的「从主屏幕移除」语义（长按图标 → 移除 App → 从主屏幕移除）：
// 从 SBIconModel 上摘掉，图标仍留在 App 资源库里。模型干净、没有空格、也不会有
// 幽灵图标；拖别的图标过去只是一次普通落位，不会建文件夹。
//
// origin 是拖进 Dock 时记下的第几页第几格，移出时按它放回原位。
// 返回 YES 表示模型里已经确认没有它了。
BOOL gusing_dockpager_removeAppFromDesktop(NSString *bundleID, NSDictionary *origin);

// 起动/布局时对齐：配置里在 Dock、却还躺在桌面上的 App 先试真搬，搬不动再走
// 「从主屏幕移除」。同一批 id 60 秒内只做一次。
NSUInteger gusing_dockpager_syncAppsOutOfDesktop(NSArray<NSString *> *bundleIDs);

// 模型改完之后让桌面图标列表重排一遍。不加这一步，改完的当帧仍会残留旧的
// 图标视图（看起来就是「幽灵图标」），要等翻页把视图回收掉才消失。
void gusing_dockpager_relayoutDesktopIconViews(void);

// 开机自愈：同一个图标如果既在 Dock 又在桌面页，把桌面那份摘掉。
// 专门清理旧版本搬移失败留下的「幽灵图标」。返回清掉的个数。
NSUInteger gusing_dockpager_dedupeDockDuplicates(void);

// 让 Dock 的原生图标列表重排一次。关掉插件、把藏起来的列表放出来时必须调，
// 否则列表是空的（隐藏期间系统不给它排图标）。dockView 传 SBDockView 实例。
void gusing_dockpager_relayoutDockIconViews(id dockView);

// ---- 「进 Dock」的兜底：只隐藏视图，不动图标模型 ----------------------------
//
// 真搬移失败（容量钩子没生效、模型拒绝插入等）时才用它：桌面图标视觉上消失，
// 但模型没动，卸载/重启后图标自动回到桌面，不会留下脏状态。
// 注意它**会留空位** —— 图标还在模型里占着格子，所以只在真搬移失败时用。

// 这个 bundle id 的桌面图标现在该不该藏。
BOOL gusing_dockpager_isIconHidden(NSString *bundleID);

// 图标视图拿到/换到图标时调用；视图会被复用，所以换图标时要能把旧的隐藏放出来。
void gusing_dockpager_applyHiddenStateToIconView(id view);

// 以配置为准同步：配置里的藏，不在配置里的放出来。
void gusing_dockpager_syncHiddenIcons(NSArray<NSString *> *bundleIDs);

// 把「该藏」名单重新套一遍到现有图标视图上（布局之后调用）。
// 视图会被复用/重建，不重套就会出现「桌面又冒出和 Dock 重复的图标」。
void gusing_dockpager_reapplyHiddenStates(void);

// 把 Dock 的列表模型压回系统原生容量（iPhone 上 4 个），多出来的搬回桌面页。
// 只出不进，用于修复 1.2.x 留下的「Dock 里 5、6 个图标」。
NSUInteger gusing_dockpager_trimDockModelToNative(void);

// 同上，但可以指定上限（4~12）。开机时发现「图标数 > 格子数」用它救急：
// 宁可少两个图标，也不能让系统一致性检查 abort。
NSUInteger gusing_dockpager_trimDockModelTo(NSUInteger limit);

// 记下「某个 App 为什么没搬进 Dock」，设置面板直接显示这行字。
void gusing_dockpager_noteMoveFailureReason(NSString *bundleID, NSString *reason);

// 桌面所有图标视图的类名过滤用：把某个 bundle id 的桌面图标视图藏起来。
// 模型搬动失败时的兜底，视觉上先让桌面「空出来」。
void gusing_dockpager_hideDesktopIcon(NSString *bundleID, BOOL hidden);

// 把「在模型里、却不在任何列表里」的孤儿图标放回有空位的桌面页。
// 用在系统一致性检查抛异常之后：那些图标正是「某页塞不下第 25 个」的源头。
NSUInteger gusing_dockpager_placeOrphanIconsInRootFolder(id rootFolder);

#ifdef __cplusplus
}
#endif
