#pragma once

#import <Preferences/PSViewController.h>

// Dock 一屏显示几个：4 / 5 / 6，另加「自动」跟随系统容量。
// 和面板网格一样自己实现列表页（PSListItemsCell 在第三方面板里点不动），
// 点一下立即写配置并广播，SpringBoard 收到后重算图标尺寸重新排。
@interface GUsingDockPagerDockCountController : PSViewController
@end
