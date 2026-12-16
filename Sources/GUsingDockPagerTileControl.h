#pragma once

#import <UIKit/UIKit.h>

// 所有 Dock 图标格的基类，只做一件事：把「滑动」和「点按」分开。
//
// Dock 的图标放在横向 UIScrollView 里，而 UIScrollView 只有在手指移动超过它的
// 手势阈值后才会接管触摸。于是在 Dock 上滑动时，手指常常已经移动了十几像素、
// 滚动却还没开始，UIControl 就发出了 TouchUpInside —— 表现为「滑着滑着 App 被点开了」。
//
// 这里给每次点按加一个 12pt 的位移容差：超过就自己取消跟踪，手势交还给滚动视图。
@interface GUsingDockPagerTileControl : UIControl

// 供外层判断这次点按是否已经变成拖动。
@property (nonatomic, assign, readonly) BOOL gusing_dockpager_dragCancelled;

@end
