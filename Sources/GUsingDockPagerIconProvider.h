#pragma once

#import <UIKit/UIKit.h>

#ifdef __cplusplus
extern "C" {
#endif

// 图标 / 应用名 / 启动，全部对未知 selector 做运行期预检。
UIImage *gusing_dockpager_iconImage(NSString *bundleID, CGSize size);
NSString *gusing_dockpager_appName(NSString *bundleID);
void gusing_dockpager_launch(NSString *bundleID);

// 只读缓存，未命中返回 nil。绝不发 IPC，主线程可以放心调用。
UIImage *gusing_dockpager_cachedIcon(NSString *bundleID, CGSize size);
NSString *gusing_dockpager_cachedAppName(NSString *bundleID);

// 主线程专用：从 SpringBoard 图标模型取「桌面上显示的那个名字」，与原生完全一致
// （本地化、改名都能跟上）。只是一次内存查表，不发 IPC。取不到返回 nil。
NSString *gusing_dockpager_liveAppName(NSString *bundleID);

// 直接写入名称缓存。文件夹枚举时顺手把每个子图标的 -displayName 存进来，
// 这样即使 LaunchServices 在 SpringBoard 里彻底失效，名字也一定是对的。
void gusing_dockpager_cacheAppName(NSString *bundleID, NSString *name);

// 图标与应用名都要走 LaunchServices / 图标服务 IPC，不能在 Dock 布局里同步取。
// 先判 iconsReady，未就绪就 prefetch（后台队列），完成回调一定回主线程。
BOOL gusing_dockpager_iconsReady(NSArray<NSString *> *bundleIDs, CGSize size);
void gusing_dockpager_prefetchIcons(NSArray<NSString *> *bundleIDs, CGSize size, void (^completion)(void));

// 逐条异步加载（图标 + 名称），每取到一条就回主线程一次，供文件夹弹层这类
// 「按需展开、不能卡主线程」的界面边加载边刷新。回调一定在主线程。
void gusing_dockpager_loadAppInfo(NSArray<NSString *> *bundleIDs,
                                  CGSize size,
                                  void (^progress)(NSString *bundleID, UIImage *icon, NSString *name),
                                  void (^completion)(void));

#ifdef __cplusplus
}
#endif
