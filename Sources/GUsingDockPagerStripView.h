#pragma once

#import <UIKit/UIKit.h>

// 从桌面把 App / 文件夹拖进 Dock 时回调。
// kind 为 "app" 或 "folder"；identifier 是 bundle id 或文件夹标识；name 是显示名。
typedef void (^GUsingDockPagerDropHandler)(NSString *kind, NSString *identifier, NSString *name);

// 把 Dock 上的图标「拖出 Dock」（长按拿起后往上拖再松手）时回调，参数同上。
typedef void (^GUsingDockPagerRemoveHandler)(NSString *kind, NSString *identifier);

// Dock 内拖动换位：长按拿起 → 左右拖到目标格 → 松手。
// orderedIdentifiers 是拖完之后的完整顺序（与配置里 items 的 id 一一对应），
// 宿主按这个顺序整体写盘即可，不用猜「从几到几」。
typedef void (^GUsingDockPagerReorderHandler)(NSArray<NSString *> *orderedIdentifiers);

// 拖拽项里取不到 SBIcon 时的兜底：由宿主告诉我们「刚刚被拖起来的是哪个图标」。
typedef id (^GUsingDockPagerDraggedIconProvider)(void);

// Dock 内的图标条：覆盖原生 SBDockIconListView 的显示区域，
// 把应用和文件夹按配置顺序排在一条轨道上，单行连续横向滚动（不吸附、不翻页）。
@interface GUsingDockPagerStripView : UIView

// 滑动效果（设置里可选）：
//   0 = 平面（原生观感，不做任何 3D 变换）
//   1 = 滚筒（整排图标贴在横向弧面上：中间正对，两侧向里转过去并略往后推，近大远小）
//   2 = 立体（图标自身绕纵轴转身，不做弧面收敛，类似 CoverFlow）

typedef NS_ENUM(NSUInteger, GUsingDockPagerEffect) {
    GUsingDockPagerEffectFlat = 0,
    GUsingDockPagerEffectDrum = 1,
    GUsingDockPagerEffectCover = 2,
};

// items 元素形如 { kind: "app"|"folder", id, name, apps }。
// effectAngle 是最外侧图标的最大旋转角度（度），平面效果时忽略。
- (void)gusing_dockpager_updateWithItems:(NSArray<NSDictionary *> *)items
                                 perPage:(NSUInteger)perPage
                                iconSize:(CGSize)iconSize
                                    step:(CGFloat)step
                                showDots:(BOOL)showDots
                                  effect:(GUsingDockPagerEffect)effect
                             effectAngle:(CGFloat)effectAngle;

// 接收从桌面拖来的图标；传 nil 关闭拖入。
- (void)gusing_dockpager_setDropHandler:(GUsingDockPagerDropHandler)handler;
// 拖出 Dock 移出（长按拿起后往上拖）；传 nil 关闭该手势。
- (void)gusing_dockpager_setRemoveHandler:(GUsingDockPagerRemoveHandler)handler;
// Dock 内拖动换位；传 nil 就只剩「拖出移出」，不能换位置。
- (void)gusing_dockpager_setReorderHandler:(GUsingDockPagerReorderHandler)handler;
// 拖拽项里没有 SBIcon 时，用这个 block 问「刚拖起来的是谁」。
- (void)gusing_dockpager_setDraggedIconProvider:(GUsingDockPagerDraggedIconProvider)provider;

// DOCK 里一个条目都没有时用：整层变成「透明接收区」，不接管点按，
// 下面的原生 Dock 照常可点，但把图标拖到这块区域仍然能加进 Dock。
@property (nonatomic, assign) BOOL gusing_dockpager_passthrough;

@end
