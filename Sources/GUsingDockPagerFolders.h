#pragma once

#import <Foundation/Foundation.h>

#ifdef __cplusplus
extern "C" {
#endif

// 桌面文件夹：只在 SpringBoard 进程内读取图标模型，纯内存遍历、不发 IPC。
// 枚举必须在后台队列做（gusing_dockpager_refreshFolders 内部保证），
// 主线程只做缓存查表。

// 缓存里是否已经成功枚举过。未成功时 Dock 不应尝试解析文件夹。
BOOL gusing_dockpager_foldersLoaded(void);

// 后台枚举桌面与 Dock 上的文件夹，写入快照文件（面板进程读它）；
// completion 一定回主线程。重复调用会合并，不会堆积任务。
void gusing_dockpager_refreshFolders(void (^completion)(void));

// 用缓存把 folderID 解析成里面的 App bundle id；未就绪返回 nil。
NSArray<NSString *> *gusing_dockpager_folderApps(NSString *folderID);
NSString *gusing_dockpager_folderName(NSString *folderID);

// 按快照里的 folderID 取回真正的 SBFolderIcon（真实 Dock 把文件夹搬进 Dock 时用）。
// 缓存里没有时会同步重扫一次，所以只能在主线程调用。
id gusing_dockpager_folderIconForID(NSString *folderID);

// 文件夹的稳定身份：SBFolder -uniqueIdentifier（UUID）。
//
// 以前用「显示名 + 同名序号」合成 id，但桌面上可以有好几个都叫「文件夹」的文件夹，
// 枚举顺序一变 id 就指向别的文件夹 —— 表现就是「拖进 A，Dock 里显示的是 B」。
// 唯一 id 不受顺序影响，这是文件夹能正确对应内容的唯一可靠办法。
NSString *gusing_dockpager_folderIdentityForIcon(id icon);

// 老配置里的名字型 id（如「文件夹#2」）→ 现在的唯一 id。
// 先按成员 App 集合精确匹配（最可靠），再退回按名字唯一命中。
NSString *gusing_dockpager_resolveFolderIdentity(NSString *identifier,
                                                NSString *name,
                                                NSArray<NSString *> *apps);

#ifdef __cplusplus
}
#endif
