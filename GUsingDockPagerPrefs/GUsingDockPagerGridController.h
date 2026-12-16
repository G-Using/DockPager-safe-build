#pragma once

#import <Preferences/PSViewController.h>

// 文件夹面板网格：列数 / 行数。
// 第三方 PreferenceBundle 里 PSListItemsCell 不会自动挂上 PSListItemsController，
// 所以这里自己写一个纯 UIKit 的列表页，点一下立即写配置。
@interface GUsingDockPagerGridController : PSViewController
@end
