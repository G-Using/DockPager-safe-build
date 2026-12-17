#pragma once

#import <UIKit/UIKit.h>

#ifdef __cplusplus
extern "C" {
#endif

// 原生 Dock 模式：不自绘图标，也不包滚动容器，直接用系统的 SBDockIconListView。
//
// 依据（逆向 Atria 1.4.1 + 真机实测）：
//   · Dock 的网格来自 SBHDefaultIconListLayoutProvider -layoutForIconLocation:
//     返回的 SBIconListGridLayoutConfiguration —— 就地改它的
//     numberOfPortraitColumns / numberOfPortraitRows / iconImageInfo 即可；
//   · 列数一旦超过原生 4，就必须让 automaticallyAdjustsLayoutMetricsToFit 返回 NO，
//     否则系统按容器宽度把列数压回 4；
//   · 图标尺寸要走 SBIconListView -iconImageInfoForGridSizeClass: 下发，
//     只改配置的话已经存在的图标视图不会跟着变。
//
// 本版只改布局配置，一个视图都不碰：不建容器、不搬父视图、不改 frame/bounds。
// 因此长按菜单、文件夹、拖进拖出、其它插件的 hook 全部走系统原本的代码。

// 装配（幂等）。返回 YES 表示已接管。
BOOL gusing_dockpager_native_dock_install(UIView *dockView);

// 首帧前置接管（1.7.49）。
//
// 在 Dock **第一次** layoutSubviews 的 %orig 之前调用（dockView 传 Dock 容器；
// 传 nil 表示只把钩子/接管位立起来，等 Dock 视图出现再算几何）。
//
// 和 install 的区别：这里只装钩子、量页宽、算页数/间距、记好账面几何，
// **不重排、不搬图标、不挂手势** —— 布局正在进行中，改视图树只会制造新的错位。
// 目的是让第一趟布局读到的列数/尺寸/坐标就已经是我们的，屏幕上第一帧即最终帧，
// 不再出现「注销后先按原生排一遍、闪一下再被改回来」。
BOOL gusing_dockpager_native_dock_bootstrap(UIView *dockView);

// 还原成系统原生 Dock（幂等）。
void gusing_dockpager_native_dock_teardown(UIView *dockView);

// 布局后重新套用一次（系统会反复把列表视图的尺寸改回去）。
void gusing_dockpager_native_dock_relayout(UIView *dockView);

// 维护「一页 N 个 + 横向翻页」的容器（幂等，每次 Dock 布局后调用都安全）。
//
// 只有页数 > 1 时才真的把 SBDockIconListView 放进一个 pagingEnabled 的滚动容器；
// 只有一页时会把容器拆掉，回到和系统原生完全一致的样子。返回当前页数。
NSUInteger gusing_dockpager_native_dock_apply_paging(UIView *dockView);

// 当前是否处于原生接管状态。
BOOL gusing_dockpager_native_dock_active(void);

// 拖拽/排序是否正在进行（含 Dock 内部排序）。
// 排序中间态里列表里只有 7~8 个真实图标 + 1 个占位，此时任何「镜像配置 / 重新应用」
// 都会在手指底下重排整排，必须让开。
BOOL gusing_dockpager_native_dock_isDragging(void);

// 桌面上是不是正开着文件夹（或文件夹的缩放转场还没结束）。
//
// 打开文件夹时系统会给整个桌面做一次缩放转场，Dock 也在同一份坐标系里被缩放，
// 而这段动画挂在文件夹控制器自己的容器上 —— 不在 Dock 的祖先链里，
// GP_hasAnimatingAncestor 完全看不到。这时候写 center/bounds 会把坐标留在缩放空间里，
// 收起文件夹后 Dock 就是「图标变大、整排比屏幕宽、两头被切掉、底板不见了」。
BOOL gusing_dockpager_folder_is_open(void);

// 系统**开始排图标之前**调用（layoutSubviews / layoutIconsNow 的 %orig 之前）。
//
// 目的只有一个：核对「当前图标数 → 应有列数」。系统插入/删除图标时不一定重新问
// provider，会继续用列表视图缓存的那份旧布局；列数少一个，多出来的图标就折到第二行，
// 被 Dock 裁掉一半（2026-12-08 截图 IMG_6860：第一行 4 个 + 左下角半个图标）。
// 在这里同步重建并 setLayout:，折行那一刻就不会出现。
void gusing_dockpager_native_dock_prepareLayout(UIView *listView);

// 系统每次 layoutSubviews 之后调用（Hooks 里的 SBDockIconListView 钩子）。
// 翻页模式下把「显示窗口」的偏移写回去 —— 系统布局会把 bounds.origin 归零，
// 不写回去的话拖动时窗口会被拽回第 0 页，手感就是「拖不动、松手才跳」。
void gusing_dockpager_native_dock_afterLayout(UIView *listView);

// 系统开始拖某个图标（桌面 App / 文件夹 / Dock 图标）时调用。
// 拖拽期间暂停翻页与重排：否则横向拖动会把整排 Dock 滚走，松手后看起来就是「错位」。
// 结束由源视图的 isDragging 变回 NO 自动判定，不需要额外的 delegate 方法。
void gusing_dockpager_native_dock_note_drag_source(UIView *source);

// 1.7.70：把系统那个 UIDragSession 交进来，用来**问真实的手指位置**
// （-[UIDragSession locationInView:]）。
// 为什么必须问系统：被拎起来的图标中心不等于手指（iOS 会把它抬起来、放大、
// 还带一点跟随延迟），拿它当手指位置会让「压在第几格」整体偏半格 ——
// 用户看到的就是空档开在隔壁、拎起来的图标压在第二个图标身上。
void gusing_dockpager_native_dock_note_drag_session(id session);

// SpringBoard 原生 Drop session 生命周期。只观测 Dock 内的 drop session；
// update 用 locationInView: 更新 Dock 页状态并在边缘停留时自动翻页。
void gusing_dockpager_native_dock_note_drop_session(id session);
void gusing_dockpager_native_dock_note_drop_update(id session, UIView *listView);
void gusing_dockpager_native_dock_note_drop_exit(id session);
void gusing_dockpager_native_dock_note_drop_end(id session);

// 最近一次重排的布局诊断（「类名 · N 列 · 图标 xx · 视图 n 个」），
// 面板底部会显示 —— 用户截图就能确认列数和图标尺寸对不对，不用连电脑看日志。
NSString *gusing_dockpager_native_dock_layoutDiag(void);

// 系统原生 Dock 的列数（用于还原与容量判断）。
NSUInteger gusing_dockpager_native_dock_default_columns(void);

// 额外预留几个空位（默认 0）。
//
// 为什么需要：Dock 列表模型的格子数 = 列数 × 行数。4 个图标就是 4 格，
// 想再塞第 5 个时模型会判定「没有空格」把插入拒掉（拖拽时表现为图标弹回桌面）。
// 所以在搬图标之前先把列数临时放宽 slots 个，让它有空位可落，搬完立刻调 0 收回 ——
// 只在搬的那一瞬间多出来的格子，用户看不到，Dock 平时保持正中。
// 传 dockView 是为了直接改「正在用的那份布局」，不依赖 provider 被重新调用。
void gusing_dockpager_native_dock_set_extra_slots(UIView *dockView, NSUInteger slots);

// 把配置里的 App 真正搬进 / 搬出 Dock 模型（移动语义，不会留副本）。
// capacity 为 Dock 期望容纳的总数（超过原生列数时由布局负责排开）。
//
// removedIDs 只放「上一次配置里有、这一次配置里没有」的 App —— 那是用户主动移出的。
// 绝不能把「Dock 里有但配置里没有」的一律搬走：用户手动往原生 Dock 拖的图标
// 不在配置里，那样会被我们反复打回桌面（1.2.17 就是这么坏的）。
NSUInteger gusing_dockpager_native_dock_sync_apps(NSArray<NSString *> *bundleIDs,
                                                  NSArray<NSString *> *removedIDs,
                                                  NSUInteger capacity);

#ifdef __cplusplus
}
#endif
