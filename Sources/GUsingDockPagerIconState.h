#pragma once

#import <Foundation/Foundation.h>

#ifdef __cplusplus
extern "C" {
#endif

// ---- Dock 格子数 / 图标状态：把「磁盘上的 IconState」和「内存里的格子」当一个事务
//
// 1.5.5 用 setGridSize: 在运行时把 Dock 格子从 4 放宽到 6，图标确实进去了，
// 但 IconState 里因此存了 6 条记录；下次开机列表按布局重建、格子回到 4，
// 系统的一致性检查
//   -[SBHIconModel checkModelConsistencyInRootFolder:listGridCellInfoOptions:]
// 往 4 个格子里塞 6 个图标 → bestGridCellIndexForInsertingIcon: 断言 → abort
// → 无限安全模式（2026-11-17 22:57 连崩三次）。
//
// 修法照 Atria 的做法（见 Atria.dylib 里的 _atriaUpdateModelGridSizes、
// 以及它挂在 SBDefaultIconModelStore 上的 load/saveCurrentIconState）：
// 在系统做检查**之前**就把 Dock 的格子数改成和实际图标数一致，而不是等它
// 抛异常再兜。检查通过 = 不崩；格子够 = 图标留得住。

// 幂等安装：给 -[SBHIconModel checkModelConsistencyInRootFolder:listGridCellInfoOptions:]
// 和 -[SBDefaultIconModelStore saveCurrentIconState:error:] 挂钩。
// 类还没加载时返回 NO，调用方可以稍后重试（不要用 Logos 的 %init：
// %ctor 时 SpringBoardHome 可能还没加载，那一次就白装了）。
BOOL gusing_dockpager_installIconStateHooks(void);

// 上面这组钩子是否已经生效（至少一致性检查那一条装上了）。
BOOL gusing_dockpager_iconStateHooksActive(void);

// 把 Dock 列表的格子数对齐到「max(配置个数, 现有图标数)」，行数固定 1。
// 只放宽、从不收窄，绝不把格子压到已用图标数之下。返回 YES 表示格子够用。
BOOL gusing_dockpager_syncDockGridSize(void);

// 现在 Dock 列表有几列（读不到返回 0）。
NSUInteger gusing_dockpager_dockGridColumns(void);

// 最后一道保险：直接改磁盘上的 IconState.plist，把 Dock 条目裁到 limit 个。
//
// 只在「已经确认上一次启动把 SpringBoard 搞挂了」时调用（启动循环保护触发）。
// 场景：钩子没赶上、或插件被禁用/卸载，而 Dock 里还留着 5、6 个图标 ——
// 系统会拿 4 个格子去排 6 个图标然后 abort，那是死循环，插件再怎么兜也没用，
// 只能在这之前把文件本身改回可排版本。改之前会留一份 .dockpager.bak。
BOOL gusing_dockpager_repairIconStateOnDisk(NSUInteger limit);

#ifdef __cplusplus
}
#endif
