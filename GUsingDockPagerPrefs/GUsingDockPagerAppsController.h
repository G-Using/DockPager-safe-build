#pragma once

#import <Preferences/PSViewController.h>

// 「Dock 里的 App」：勾选哪些 App 出现在 Dock（1.4.1 起这是加 App 的主入口）。
//
// 为什么不再以拖拽为主：原生 Dock 的格子数由系统布局决定，拖第 5 个图标时
// 系统判定「没位置」会直接把它弹回桌面，用户看到的就是「拖不进去」。
// 这里改走图标模型：勾选 → 写一条请求 → SpringBoard 收到后把图标从桌面页
// 真搬到 Dock（和系统自己搬图标走的是同一条路），不受拖拽落位判定影响。
//
// 列表里的「已在 Dock」不是配置，而是 SpringBoard 回写的 Dock 真实快照，
// 所以面板显示的永远是 Dock 里实际有的东西。
@interface GUsingDockPagerAppsController : PSViewController
@end
