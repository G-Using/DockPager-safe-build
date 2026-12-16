#pragma once

#import "GUsingDockPagerTileControl.h"

// 单个 Dock 图标格：只负责显示与点击，启动逻辑在 GUsingDockPagerIconProvider。
@interface GUsingDockPagerIconTile : GUsingDockPagerTileControl

@property (nonatomic, copy, readonly) NSString *gusing_dockpager_bundleID;

// 用带前缀的工厂方法，避免自定义初始化器落在 init 家族里破坏 ARC 的 self 赋值规则。
+ (instancetype)gusing_dockpager_tileWithBundleID:(NSString *)bundleID iconSize:(CGSize)iconSize;

@end
