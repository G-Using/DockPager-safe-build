#pragma once

#import <Foundation/Foundation.h>

@interface GUsingDockPagerConfig : NSObject
+ (instancetype)gusing_dockpager_shared;
- (BOOL)gusing_dockpager_isEnabled;
- (id)gusing_dockpager_valueForKey:(NSString *)key defaultValue:(id)defaultValue;
- (void)gusing_dockpager_reload;

// Dock 分页用到的类型化取值，缺键或类型不符时返回业务默认值。
- (NSArray<NSString *> *)gusing_dockpager_bundleIDs;
- (NSUInteger)gusing_dockpager_perPage;
- (BOOL)gusing_dockpager_showsPageDots;
// 原生 Dock 模式：直接用系统的 SBDockIconListView 显示图标（默认开）。
// 关掉才回到旧的「自绘图标 + 隐藏桌面图标」那条路（仅作兼容保留）。
- (BOOL)gusing_dockpager_nativeDockMode;
// Dock 图标大小：0.80 ~ 1.20，默认 1.0。
- (CGFloat)gusing_dockpager_iconScale;
// Dock 左右滑动翻页（实验，默认关）：一页 = 「Dock 显示个数」个图标，多了左右滑。
- (BOOL)gusing_dockpager_paging;

// Dock 条目（应用 + 文件夹），按配置顺序返回，元素形如：
//   { kind: "app",    id: bundleID, apps: [bundleID] }
//   { kind: "folder", id: 文件夹标识, name: 显示名, apps: [里面的 App] }
// 文件夹内容每次实时从缓存解析，解析不到时退回配置里存的快照。
- (NSArray<NSDictionary *> *)gusing_dockpager_items;
// 所有需要预取图标的 bundle id（含文件夹里的 App）。
- (NSArray<NSString *> *)gusing_dockpager_allBundleIDs;
// 配置里是否存在文件夹条目（用来决定是否需要先读取桌面文件夹）。
- (BOOL)gusing_dockpager_hasFolderItems;

// 往 Dock 末尾追加一条（拖拽用）。已存在同 id 时返回 NO。
// 写盘后由调用方负责重新应用，Dock 会通过配置通知自行刷新。
- (BOOL)gusing_dockpager_appendItemOfKind:(NSString *)kind
                               identifier:(NSString *)identifier
                                     name:(NSString *)name
                                     apps:(NSArray<NSString *> *)apps;

// 同上，additional 里可以带 origin（{ list: 页序号, index: 页内位置 }），
// 用于「从 Dock 移出」时把图标放回原来那一页的位置。
- (BOOL)gusing_dockpager_appendItemOfKind:(NSString *)kind
                               identifier:(NSString *)identifier
                                     name:(NSString *)name
                                     apps:(NSArray<NSString *> *)apps
                                   origin:(NSDictionary *)origin;

// 读回某条目记录的原位置；没有记录返回 nil。
- (NSDictionary *)gusing_dockpager_originForIdentifier:(NSString *)identifier;

// 读回某条完整条目（kind / name / apps）；移出失败要把条目原样写回去时用。
- (NSDictionary *)gusing_dockpager_itemForIdentifier:(NSString *)identifier;

// 某条在 items 里的下标；不存在返回 NSNotFound。移出前记一下，失败时好放回原顺序。
- (NSInteger)gusing_dockpager_indexOfIdentifier:(NSString *)identifier;

// 把一条**原始**条目原样写回（先删同 id 的旧条目，再插到 index 位置）。
// 专给「移出失败、条目必须留回 Dock」用 —— 不能走 appendItemOfKind:，
// 那条路遇到 id 已存在会直接返回 NO：内存快照还没被配置通知刷新时，
// 条目明明已经删了也会被当成「重复」，于是写不回去，Dock 上就凭空少一个。
- (BOOL)gusing_dockpager_reinsertItem:(NSDictionary *)item atIndex:(NSInteger)index;

// 长按「从 Dock 移出」用。只删配置，桌面上的图标一个都不动。
- (BOOL)gusing_dockpager_removeItemWithIdentifier:(NSString *)identifier;

// Dock 内拖动换位：按给定的 id 顺序整体重排 items。
// 只认「显示出来的那些 id」：顺序里缺的条目原样留在末尾，绝不丢数据。
// 顺序没变化时返回 NO（不用重复写盘）。
- (BOOL)gusing_dockpager_reorderItemsWithIdentifiers:(NSArray<NSString *> *)identifiers;

// 把一个条目的 id 换成新 id（文件夹从「名字型 id」迁移到 SBFolder 的 uniqueIdentifier）。
// 旧 id 不存在、或新 id 已经有条目（迁移过了）都返回 NO。
- (BOOL)gusing_dockpager_replaceItemIdentifier:(NSString *)oldID
                                withIdentifier:(NSString *)newID;
@end
