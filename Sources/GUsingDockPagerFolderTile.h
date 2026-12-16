#pragma once

#import "GUsingDockPagerTileControl.h"

// Dock 上的文件夹格：外观按九宫格缩略图渲染，点击弹出面板（不打开系统原生文件夹）。
@interface GUsingDockPagerFolderTile : GUsingDockPagerTileControl

@property (nonatomic, copy, readonly) NSString *gusing_dockpager_folderID;
@property (nonatomic, copy, readonly) NSString *gusing_dockpager_folderName;
@property (nonatomic, copy, readonly) NSArray<NSString *> *gusing_dockpager_apps;

+ (instancetype)gusing_dockpager_tileWithItem:(NSDictionary *)item iconSize:(CGSize)iconSize;

@end
