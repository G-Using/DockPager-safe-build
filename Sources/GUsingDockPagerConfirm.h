#pragma once

#import <UIKit/UIKit.h>

#ifdef __cplusplus
extern "C" {
#endif

// 自绘确认框：整屏半透明遮罩 + 居中卡片，用来替代 UIAlertController。
//
// 为什么不用系统 alert：
//   1) UIAlertController 只盖住自己那块区域，遮罩下面还是桌面。长按 Dock 图标时
//      SpringBoard 自己的「长按桌面进编辑」手势也会收到这次触摸，桌面进了抖动模式，
//      手指抬起的位置正好压在某张桌面图标左上角的「−」上 —— 点「从 Dock 移出」
//      就变成了「弹出卸载 App 确认框」。
//   2) 整屏自绘层把这一下完全接住：点按钮就是点按钮，点空白就是取消，
//      不会再漏到下面的桌面图标上。
void gusing_dockpager_confirm(NSString *title,
                              NSString *message,
                              NSString *confirmTitle,
                              void (^handler)(void));

// 把桌面从「图标抖动（编辑）」模式里退出来。
// 长按 Dock 图标时，SpringBoard 的编辑手势和我们的长按会同时触发，
// 所以展示确认框前后都要主动收一次，否则用户会看到桌面图标在抖。
void gusing_dockpager_exitIconEditing(void);

#ifdef __cplusplus
}
#endif
