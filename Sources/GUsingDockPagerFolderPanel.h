#pragma once

#import <UIKit/UIKit.h>

// Dock 文件夹点开后的浮层：把里面的 App 排成网格，点哪个就启动哪个。
// 不使用 SBIconController 的「打开原生文件夹」私有接口，避免把 SpringBoard 打崩。
@interface GUsingDockPagerFolderPanel : UIView

// iconSize 必须传 Dock 正在用的图标尺寸，面板只查图标缓存，绝不在主线程发 IPC。
+ (void)gusing_dockpager_presentInView:(UIView *)hostView
                                 title:(NSString *)title
                                  apps:(NSArray<NSString *> *)apps
                              iconSize:(CGSize)iconSize;

// fromRect：Dock 上那个文件夹图标在 hostView 坐标系里的位置。
// 有它就按原生那样「从图标展开 / 收回图标」，没有就退化成淡入淡出。
+ (void)gusing_dockpager_presentInView:(UIView *)hostView
                                 title:(NSString *)title
                                  apps:(NSArray<NSString *> *)apps
                              iconSize:(CGSize)iconSize
                              fromRect:(CGRect)fromRect;

@end
