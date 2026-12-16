#pragma once

#import <UIKit/UIKit.h>

#ifdef __cplusplus
extern "C" {
#endif

// 直接向 SpringBoard 要「真正的图标视图」（SBIconView），放在 Dock 上显示。
// 这样 Dock 里是系统自己的图标：同一份图、同一套圆角与描边、同一套暗色/着色处理，
// 不是我们截图缩放出来的仿制品。
//
// kind：@"app"（identifier 是 bundle id）或 @"folder"（identifier 是快照里的文件夹 id）。
// box ：这一格要占多大（Dock 一屏放 6 个时会被压缩），返回值已经按它缩好、居中。
//
// 任何一步拿不到（系统版本不认这个 API、图标模型里没有这个 id）都返回 nil，
// 调用方必须退回自绘图标；第一次失败后会记住，不再反复试。
UIView *gusing_dockpager_nativeIconView(NSString *kind, NSString *identifier, CGSize box);

// 同上，但要求这个图标视图「自己是活的」：
//   - userInteractionEnabled = YES
//   - 调 addGesturesAndInteractionsIfNecessary，把系统那套手势和交互装齐
//     （SBIconTapGestureRecognizer / UILongPressGestureRecognizer /
//       SBIconDragInteraction / UIContextMenuInteraction）
// 实测这些能力全部内建在 SBIconView 上，delegate 为 nil 也照常工作。
// 代价是：单击不再经过外层 UIControl，而是直接走系统自己的启动通道 ——
// 这正是「和其它插件/原生行为一致」所需要的。
UIView *gusing_dockpager_nativeIconViewEx(NSString *kind, NSString *identifier,
                                          CGSize box, BOOL interactive);

// 这张 SBIconView 是不是我们 Dock 分页条里的那一格（interactive 模式才会打标记）。
// 隐藏桌面图标时要跳过它；它自己的长按/拖起手势也要被拦掉，否则会跟
// 分页条的「长按拎起 → 左右换位 / 上移拖出」抢同一个触摸。
BOOL gusing_dockpager_isDockTileIconView(id view);

#ifdef __cplusplus
}
#endif
