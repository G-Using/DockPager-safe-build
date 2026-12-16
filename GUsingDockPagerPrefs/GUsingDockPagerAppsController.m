#import "GUsingDockPagerAppsController.h"
#import "GUsingDockPagerPreferences.h"
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>

static NSString * const kGUsingDockPagerAppsItemsKey = @"items";
static NSString * const kGUsingDockPagerAppsLegacyKey = @"apps";   // 老配置：纯 bundle id 数组
static char kGUsingDockPagerSwitchAppKey;                          // UISwitch → bundle id

// 三个分组：已在 Dock / 可以加入（App）/ 从文件夹加入。
// 用显式枚举 + sections 数组，避免「Dock 组为空时整张表的 section 编号漂移」。
typedef NS_ENUM(NSInteger, GPAppsSection) {
    GPAppsSectionDock = 0,
    GPAppsSectionAddable = 1,
    GPAppsSectionFolders = 2,
};

// 桌面文件夹快照：SpringBoard 写，这里只读。roothide 与 rootless 的路径不一样，
// 两个都试一下（设置面板是沙盒进程，不能 import 主工程的 jbroot 宏）。
static NSDictionary *GP_foldersSnapshot(void) {
    NSArray<NSString *> *candidates = @[
        @"/var/mobile/Library/Preferences/com.gusing.dockpager.folders.plist",
        @"/var/jb/var/mobile/Library/Preferences/com.gusing.dockpager.folders.plist",
    ];
    for (NSString *path in candidates) {
        if (![[NSFileManager defaultManager] fileExistsAtPath:path]) continue;
        NSDictionary *values = [NSDictionary dictionaryWithContentsOfFile:path];
        if ([values isKindOfClass:[NSDictionary class]]) return values;
    }
    return nil;
}

@interface GUsingDockPagerAppsController () <UITableViewDataSource, UITableViewDelegate, UISearchBarDelegate>
@property (nonatomic, strong) UITableView *gusing_dockpager_tableView;
@property (nonatomic, strong) UISearchBar *gusing_dockpager_searchBar;
@property (nonatomic, copy) NSString *gusing_dockpager_query;                          // 搜索词
@property (nonatomic, copy) NSArray<NSDictionary *> *gusing_dockpager_installed;  // @{id, name}
@property (nonatomic, copy) NSArray<NSString *> *gusing_dockpager_dockIDs;        // 勾选的（= 期望）
@property (nonatomic, copy) NSArray<NSString *> *gusing_dockpager_applied;        // Dock 真实有的
@property (nonatomic, copy) NSArray<NSDictionary *> *gusing_dockpager_addable;    // 还没加入的
@property (nonatomic, copy) NSArray<NSString *> *gusing_dockpager_visibleDockIDs; // 过滤后
@property (nonatomic, copy) NSArray<NSDictionary *> *gusing_dockpager_visibleAddable;
@property (nonatomic, copy) NSArray<NSString *> *gusing_dockpager_failedIDs;      // 搬不进去的
@property (nonatomic, copy) NSDictionary *gusing_dockpager_failureReasons;        // id → 原因
@property (nonatomic, copy) NSArray<NSDictionary *> *gusing_dockpager_folders;    // @{id,name,apps}
@property (nonatomic, assign) BOOL gusing_dockpager_foldersLoaded;
@property (nonatomic, copy) NSArray<NSNumber *> *gusing_dockpager_sections;       // GPAppsSection
@property (nonatomic, copy) NSString *gusing_dockpager_dockDiag;
@property (nonatomic, strong) NSTimer *gusing_dockpager_refreshTimer;
- (NSString *)gusing_dockpager_nameForBundleID:(NSString *)bundleID;
@end

@implementation GUsingDockPagerAppsController

#pragma mark - LaunchServices

// 取字符串属性：LSApplicationProxy 的属性名在各系统版本上没变过，但仍然先预检，
// 缺失就当没有，绝不对 Settings 进程抛 unrecognized selector。
static NSString *GP_stringValue(id object, NSString *selectorName) {
    if (!object || selectorName.length == 0) return nil;
    SEL selector = sel_registerName(selectorName.UTF8String);
    if (![object respondsToSelector:selector]) return nil;
    id value = ((id (*)(id, SEL))objc_msgSend)(object, selector);
    return [value isKindOfClass:[NSString class]] ? value : nil;
}

static BOOL GP_boolValue(id object, NSString *selectorName) {
    if (!object || selectorName.length == 0) return NO;
    SEL selector = sel_registerName(selectorName.UTF8String);
    if (![object respondsToSelector:selector]) return NO;
    return ((BOOL (*)(id, SEL))objc_msgSend)(object, selector);
}

// 已安装的 App 列表（bundle id + 显示名），按名字排序。
static NSArray<NSDictionary *> *GP_installedApplications(void) {
    NSMutableArray<NSDictionary *> *result = [NSMutableArray array];
    Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
    if (workspaceClass) {
        id workspace = ((id (*)(id, SEL))objc_msgSend)((id)workspaceClass,
                                                       sel_registerName("defaultWorkspace"));
        // 两个入口都试：不同系统版本 / 不同沙箱状态下，能用的那个不一样。
        NSArray<NSString *> *selectors = @[@"allApplications", @"allInstalledApplications"];
        for (NSString *selectorName in selectors) {
            SEL allSelector = sel_registerName(selectorName.UTF8String);
            if (!workspace || ![workspace respondsToSelector:allSelector]) continue;
            id applications = ((id (*)(id, SEL))objc_msgSend)(workspace, allSelector);
            if (![applications isKindOfClass:[NSArray class]]) continue;
            NSMutableSet<NSString *> *seen = [NSMutableSet set];
            for (id proxy in (NSArray *)applications) {
                NSString *bundleID = GP_stringValue(proxy, @"applicationIdentifier");
                if (bundleID.length == 0 || [seen containsObject:bundleID]) continue;
                if (GP_boolValue(proxy, @"isHidden")) continue;
                NSString *name = GP_stringValue(proxy, @"localizedName")
                    ?: GP_stringValue(proxy, @"itemName");
                if (name.length == 0) continue;
                [seen addObject:bundleID];
                [result addObject:@{@"id": bundleID, @"name": name}];
            }
            if (result.count > 0) break;
        }
    }
    [result sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [(NSString *)a[@"name"] localizedStandardCompare:(NSString *)b[@"name"]];
    }];
    return result;
}

#pragma mark - 生命周期

- (void)loadView {
    self.view = [[UIView alloc] initWithFrame:CGRectZero];
    self.view.backgroundColor = [UIColor clearColor];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Dock 里的 App";

    _gusing_dockpager_query = @"";

    _gusing_dockpager_tableView = [[UITableView alloc] initWithFrame:CGRectZero
                                                               style:UITableViewStyleInsetGrouped];
    _gusing_dockpager_tableView.dataSource = self;
    _gusing_dockpager_tableView.delegate = self;
    _gusing_dockpager_tableView.rowHeight = 46.0;
    _gusing_dockpager_tableView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    [self.view addSubview:_gusing_dockpager_tableView];

    // 搜索框：一个 App 一个 bundle id，三百多个条目靠滑太慢。
    // 支持按显示名（中文/英文都行，系统给的是本地化名字）或 bundle id 搜。
    _gusing_dockpager_searchBar = [[UISearchBar alloc] initWithFrame:CGRectMake(0, 0, 320, 44)];
    _gusing_dockpager_searchBar.delegate = self;
    _gusing_dockpager_searchBar.placeholder = @"搜索名称或 bundle id";
    _gusing_dockpager_searchBar.searchBarStyle = UISearchBarStyleMinimal;
    _gusing_dockpager_searchBar.autocapitalizationType = UITextAutocapitalizationTypeNone;
    _gusing_dockpager_searchBar.autocorrectionType = UITextAutocorrectionTypeNo;
    _gusing_dockpager_searchBar.returnKeyType = UIReturnKeyDone;
    _gusing_dockpager_tableView.tableHeaderView = _gusing_dockpager_searchBar;

    _gusing_dockpager_installed = GP_installedApplications();
    [self gusing_dockpager_reloadModel];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self gusing_dockpager_reloadModel];
    [self.gusing_dockpager_tableView reloadData];
}

// SpringBoard 搬完图标会把 Dock 的真实内容回写进配置。面板停在这儿的时候
// 定时对一下，搬成功 / 搬失败的最终状态就能自己纠正过来，不用退出去再进。
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    __weak typeof(self) weakSelf = self;
    [self.gusing_dockpager_refreshTimer invalidate];
    self.gusing_dockpager_refreshTimer =
        [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:YES block:^(NSTimer *timer) {
            [weakSelf gusing_dockpager_reloadModel];
            [weakSelf.gusing_dockpager_tableView reloadData];
        }];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.gusing_dockpager_refreshTimer invalidate];
    self.gusing_dockpager_refreshTimer = nil;
}

- (void)viewWillLayoutSubviews {
    [super viewWillLayoutSubviews];
    self.gusing_dockpager_tableView.frame = self.view.bounds;

    // 搜索框要跟着面板宽度走。只有宽度真的变了才重设 header ——
    // 每次都赋值 tableHeaderView 会把表格拖进「布局 → 重设 → 布局」的空转。
    UISearchBar *bar = self.gusing_dockpager_searchBar;
    CGFloat width = self.view.bounds.size.width;
    if (bar && fabs(bar.frame.size.width - width) > 0.5) {
        bar.frame = CGRectMake(0, 0, width, 44.0);
        self.gusing_dockpager_tableView.tableHeaderView = bar;
    }
}

#pragma mark - 配置读写

// 面板里显示的「已在 Dock」= 用户勾选的清单（items），不是 SpringBoard 回写的快照。
//
// 为什么改成这样：以前只读 dockSnapshot，而快照是「Dock 现在真实有什么」。
// 只要搬移晚一步或者失败一次，下一次重新进这个页面勾选就全没了 ——
// 用户看到的就是「勾上、退出、再进来又变成没勾」。
// 现在勾选状态由面板自己持久化（勾 = 写进 items），快照只用来判断「生效了没有」，
// 没生效的行会多显示一句提示，而不是把开关悄悄打回去。
- (NSArray<NSString *> *)gusing_dockpager_desiredBundleIDs:(NSDictionary *)prefs {
    NSMutableArray<NSString *> *ids = [NSMutableArray array];

    id raw = prefs[kGUsingDockPagerAppsItemsKey];
    if ([raw isKindOfClass:[NSArray class]]) {
        for (id entry in (NSArray *)raw) {
            if (![entry isKindOfClass:[NSDictionary class]]) continue;
            id kind = entry[@"kind"];
            if ([kind isKindOfClass:[NSString class]] && ![kind isEqualToString:@"app"]) continue;
            id identifier = entry[@"id"];
            if ([identifier isKindOfClass:[NSString class]] && [(NSString *)identifier length] > 0
                && ![ids containsObject:identifier]) {
                [ids addObject:identifier];
            }
        }
    }
    if (ids.count > 0) return ids;

    id apps = prefs[kGUsingDockPagerAppsLegacyKey];
    if ([apps isKindOfClass:[NSArray class]]) {
        for (id entry in (NSArray *)apps) {
            if ([entry isKindOfClass:[NSString class]] && [(NSString *)entry length] > 0
                && ![ids containsObject:entry]) {
                [ids addObject:entry];
            }
        }
    }
    if (ids.count > 0) return ids;

    // 一次都没写过 items（刚装完）：退回 Dock 的真实内容，至少不让面板一打开就是空的。
    return [self gusing_dockpager_snapshotBundleIDs:prefs];
}

// Dock 的真实内容（SpringBoard 每次排完 Dock 回写）。只用来判断「生效了没有」。
- (NSArray<NSString *> *)gusing_dockpager_snapshotBundleIDs:(NSDictionary *)prefs {
    NSMutableArray<NSString *> *ids = [NSMutableArray array];
    id snapshot = prefs[GUsingDockPagerDockSnapshot];
    if ([snapshot isKindOfClass:[NSArray class]]) {
        for (id entry in (NSArray *)snapshot) {
            if ([entry isKindOfClass:[NSString class]] && [(NSString *)entry length] > 0
                && ![ids containsObject:entry]) {
                [ids addObject:entry];
            }
        }
    }
    return ids;
}

// 把勾选结果写回配置。这是「退出再进来勾选还在」的唯一依据。
- (BOOL)gusing_dockpager_writeDesiredBundleIDs:(NSArray<NSString *> *)bundleIDs {
    NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
    for (NSString *bundleID in bundleIDs) {
        if (bundleID.length > 0) [items addObject:@{@"kind": @"app", @"id": bundleID}];
    }
    NSError *error = nil;
    if (!gusing_dockpager_writePreference(kGUsingDockPagerAppsItemsKey, items, &error)) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"没有保存成功"
            message:error.localizedDescription ?: @"请检查配置文件路径和写入权限。"
            preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return NO;
    }
    gusing_dockpager_writePreference(kGUsingDockPagerAppsLegacyKey, bundleIDs, NULL);
    return YES;
}

// 搜索匹配：显示名或 bundle id 里含这个词就算命中（不区分大小写）。
// 用 rangeOfString 而不是 hasPrefix，这样搜「微信」能搜到「微信读书」，
// 搜「taobao」能直接定位 com.taobao.taobao。
static BOOL GP_matchesQuery(NSString *name, NSString *bundleID, NSString *query) {
    if (query.length == 0) return YES;
    NSRange range = NSMakeRange(0, 0);
    if (name.length > 0) {
        range = [name rangeOfString:query options:NSCaseInsensitiveSearch];
        if (range.location != NSNotFound) return YES;
    }
    if (bundleID.length > 0) {
        range = [bundleID rangeOfString:query options:NSCaseInsensitiveSearch];
        if (range.location != NSNotFound) return YES;
    }
    return NO;
}

- (void)gusing_dockpager_reloadModel {
    NSDictionary *prefs = gusing_dockpager_readPreferences();
    self.gusing_dockpager_dockIDs = [self gusing_dockpager_desiredBundleIDs:prefs];
    self.gusing_dockpager_applied = [self gusing_dockpager_snapshotBundleIDs:prefs];

    // 搬不进去的 App（SpringBoard 侧写进来的），用来把「正在搬入」和「搬不动」分开。
    // 1.5.5 起连原因一起显示，用户截图就能看出卡在哪一环。
    NSMutableArray<NSString *> *failed = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSString *> *reasons = [NSMutableDictionary dictionary];
    id failures = prefs[@"dockFailed"];
    if ([failures isKindOfClass:[NSArray class]]) {
        for (id entry in (NSArray *)failures) {
            if (![entry isKindOfClass:[NSDictionary class]]) continue;
            id identifier = entry[@"id"];
            if (![identifier isKindOfClass:[NSString class]] || [(NSString *)identifier length] == 0) continue;
            if (![failed containsObject:identifier]) [failed addObject:identifier];
            id reason = entry[@"reason"];
            if ([reason isKindOfClass:[NSString class]] && [(NSString *)reason length] > 0) {
                reasons[identifier] = reason;
            }
        }
    }
    self.gusing_dockpager_failedIDs = failed;
    self.gusing_dockpager_failureReasons = reasons;

    id diag = prefs[@"dockDiag"];
    self.gusing_dockpager_dockDiag = [diag isKindOfClass:[NSString class]] ? diag : nil;

    // 桌面文件夹：只读 SpringBoard 写的快照（设置面板碰不到图标模型）。
    NSArray *folderList = GP_foldersSnapshot()[@"folders"];
    if ([folderList isKindOfClass:[NSArray class]]) {
        NSMutableArray<NSDictionary *> *folders = [NSMutableArray array];
        for (id entry in folderList) {
            if (![entry isKindOfClass:[NSDictionary class]]) continue;
            id folderID = entry[@"id"];
            if (![folderID isKindOfClass:[NSString class]] || [(NSString *)folderID length] == 0) continue;
            NSArray *apps = [entry[@"apps"] isKindOfClass:[NSArray class]] ? entry[@"apps"] : @[];
            if (apps.count == 0) continue;
            NSString *name = [entry[@"name"] isKindOfClass:[NSString class]] ? entry[@"name"] : @"文件夹";
            [folders addObject:@{@"id": folderID, @"name": name, @"apps": apps}];
        }
        self.gusing_dockpager_folders = folders;
        self.gusing_dockpager_foldersLoaded = YES;
    } else {
        self.gusing_dockpager_folders = @[];
        self.gusing_dockpager_foldersLoaded = NO;
    }

    NSMutableArray<NSDictionary *> *addable = [NSMutableArray array];
    for (NSDictionary *app in self.gusing_dockpager_installed) {
        if ([self.gusing_dockpager_dockIDs containsObject:app[@"id"]]) continue;
        [addable addObject:app];
    }
    self.gusing_dockpager_addable = addable;

    NSString *query = self.gusing_dockpager_query ?: @"";
    if (query.length == 0) {
        self.gusing_dockpager_visibleDockIDs = self.gusing_dockpager_dockIDs;
        self.gusing_dockpager_visibleAddable = addable;
    } else {
        NSMutableArray<NSString *> *visibleDock = [NSMutableArray array];
        for (NSString *bundleID in self.gusing_dockpager_dockIDs) {
            if (GP_matchesQuery([self gusing_dockpager_nameForBundleID:bundleID], bundleID, query)) {
                [visibleDock addObject:bundleID];
            }
        }
        NSMutableArray<NSDictionary *> *visibleAddable = [NSMutableArray array];
        for (NSDictionary *app in addable) {
            if (GP_matchesQuery(app[@"name"], app[@"id"], query)) [visibleAddable addObject:app];
        }
        self.gusing_dockpager_visibleDockIDs = visibleDock;
        self.gusing_dockpager_visibleAddable = visibleAddable;
    }

    // 组成表格分组。Dock 组为空就不出现（省掉一个空标题）；
    // 搜索时不显示文件夹组（文件夹是「整体加入」，和单个 App 的搜索无关）。
    NSMutableArray<NSNumber *> *sections = [NSMutableArray array];
    if (self.gusing_dockpager_visibleDockIDs.count > 0) {
        [sections addObject:@(GPAppsSectionDock)];
    }
    [sections addObject:@(GPAppsSectionAddable)];
    if (query.length == 0) [sections addObject:@(GPAppsSectionFolders)];
    self.gusing_dockpager_sections = sections;
}

- (GPAppsSection)gusing_dockpager_sectionTypeForIndex:(NSInteger)index {
    if (index < 0 || index >= (NSInteger)self.gusing_dockpager_sections.count) return GPAppsSectionAddable;
    return (GPAppsSection)[self.gusing_dockpager_sections[index] integerValue];
}

#pragma mark - 搜索

- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)searchText {
    self.gusing_dockpager_query = searchText ?: @"";
    [self gusing_dockpager_reloadModel];
    [self.gusing_dockpager_tableView reloadData];
}

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar {
    [searchBar resignFirstResponder];
}

- (void)searchBarCancelButtonClicked:(UISearchBar *)searchBar {
    searchBar.text = @"";
    self.gusing_dockpager_query = @"";
    [searchBar resignFirstResponder];
    [self gusing_dockpager_reloadModel];
    [self.gusing_dockpager_tableView reloadData];
}

- (NSString *)gusing_dockpager_nameForBundleID:(NSString *)bundleID {
    for (NSDictionary *app in self.gusing_dockpager_installed) {
        if ([app[@"id"] isEqualToString:bundleID]) return app[@"name"];
    }
    return bundleID;
}

- (void)gusing_dockpager_enqueueAction:(NSString *)action forBundleID:(NSString *)bundleID {
    if (action.length == 0 || bundleID.length == 0) return;

    NSDictionary *prefs = gusing_dockpager_readPreferences();
    NSMutableArray<NSDictionary *> *requests = [NSMutableArray array];
    if ([prefs[GUsingDockPagerDockRequests] isKindOfClass:[NSArray class]]) {
        for (id entry in (NSArray *)prefs[GUsingDockPagerDockRequests]) {
            if (![entry isKindOfClass:[NSDictionary class]]) continue;
            id existing = entry[@"id"];
            // 同一个 App 只留最后一条请求：连点两下开关不会积压成 add + remove。
            if ([existing isKindOfClass:[NSString class]] && [existing isEqualToString:bundleID]) continue;
            [requests addObject:entry];
        }
    }
    [requests addObject:@{@"action": action,
                          @"id": bundleID,
                          @"ts": @([[NSDate date] timeIntervalSince1970])}];

    NSError *error = nil;
    if (!gusing_dockpager_writePreference(GUsingDockPagerDockRequests, requests, &error)) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"没有保存成功"
            message:error.localizedDescription ?: @"请检查配置文件路径和写入权限。"
            preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    // 写配置本身已经发过「配置变了」，这里再单独催一次「立即应用」：
    // SpringBoard 那边一收到就搬模型，不用等 2 秒轮询。
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge CFStringRef)GUsingDockPagerApplyNow, NULL, NULL, true);
}

#pragma mark - 文件夹整体加入

// 一次写多条 add 请求（一个文件夹里的 App 一起加）。
- (void)gusing_dockpager_enqueueAddForBundleIDs:(NSArray<NSString *> *)bundleIDs {
    if (bundleIDs.count == 0) return;
    NSDictionary *prefs = gusing_dockpager_readPreferences();
    NSMutableArray<NSDictionary *> *requests = [NSMutableArray array];
    if ([prefs[GUsingDockPagerDockRequests] isKindOfClass:[NSArray class]]) {
        for (id entry in (NSArray *)prefs[GUsingDockPagerDockRequests]) {
            if (![entry isKindOfClass:[NSDictionary class]]) continue;
            id existing = entry[@"id"];
            // 同一批 App 只留最新一条请求，避免 add / remove 叠在一起。
            if ([existing isKindOfClass:[NSString class]] && [bundleIDs containsObject:existing]) continue;
            [requests addObject:entry];
        }
    }
    NSTimeInterval stamp = [[NSDate date] timeIntervalSince1970];
    for (NSString *bundleID in bundleIDs) {
        [requests addObject:@{@"action": @"add", @"id": bundleID, @"ts": @(stamp)}];
    }

    NSError *error = nil;
    if (!gusing_dockpager_writePreference(GUsingDockPagerDockRequests, requests, &error)) {
        [self gusing_dockpager_showAlertWithTitle:@"没有保存成功"
                                          message:error.localizedDescription ?: @"请检查配置文件路径和写入权限。"];
        return;
    }
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge CFStringRef)GUsingDockPagerApplyNow, NULL, NULL, true);
}

- (void)gusing_dockpager_showAlertWithTitle:(NSString *)title message:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                  message:message
                                                           preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

// 把一个文件夹里的 App 全部加进 Dock（已在 Dock 里的跳过）。
- (void)gusing_dockpager_addFolderAtIndex:(NSInteger)row {
    if (row < 0 || row >= (NSInteger)self.gusing_dockpager_folders.count) return;
    NSDictionary *folder = self.gusing_dockpager_folders[row];
    NSArray *apps = folder[@"apps"];

    NSMutableArray<NSString *> *toAdd = [NSMutableArray array];
    for (NSString *bundleID in apps) {
        if (![bundleID isKindOfClass:[NSString class]] || bundleID.length == 0) continue;
        if ([self.gusing_dockpager_dockIDs containsObject:bundleID]) continue;
        if ([toAdd containsObject:bundleID]) continue;
        [toAdd addObject:bundleID];
    }
    if (toAdd.count == 0) {
        [self gusing_dockpager_showAlertWithTitle:@"没有需要加的 App"
                                          message:[NSString stringWithFormat:
                                                   @"「%@」里的 App 都已经在 Dock 里了。", folder[@"name"]]];
        return;
    }

    // 勾选清单先落盘：退出面板再进来，这些 App 仍然显示为已勾选，
    // 不会被「Dock 里还没有」的口径把开关打回去。
    NSMutableArray<NSString *> *desired = [self.gusing_dockpager_dockIDs mutableCopy];
    for (NSString *bundleID in toAdd) {
        if (![desired containsObject:bundleID]) [desired addObject:bundleID];
    }
    if (![self gusing_dockpager_writeDesiredBundleIDs:desired]) return;
    self.gusing_dockpager_dockIDs = desired;

    [self gusing_dockpager_enqueueAddForBundleIDs:toAdd];
    [self gusing_dockpager_reloadModel];
    [self.gusing_dockpager_tableView reloadData];

    NSUInteger skipped = apps.count - toAdd.count;
    NSString *message = skipped > 0
        ? [NSString stringWithFormat:@"「%@」里 %lu 个 App 已请求加入 Dock，%lu 个本来就在里面。\n最迟 2 秒落位，搬不动的会在上面标红并写出原因。",
           folder[@"name"], (unsigned long)toAdd.count, (unsigned long)skipped]
        : [NSString stringWithFormat:@"「%@」里 %lu 个 App 已请求加入 Dock，最迟 2 秒落位。",
           folder[@"name"], (unsigned long)toAdd.count];
    [self gusing_dockpager_showAlertWithTitle:@"已加入请求" message:message];
}

// 让 SpringBoard 重新扫一遍桌面文件夹、重写快照，然后重新读一次。
- (void)gusing_dockpager_refreshFolders {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge CFStringRef)GUsingDockPagerRefreshFolders, NULL, NULL, true);
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [weakSelf gusing_dockpager_reloadModel];
        [weakSelf.gusing_dockpager_tableView reloadData];
    });
}

#pragma mark - 开关

- (void)gusing_dockpager_switchChanged:(UISwitch *)sender {
    NSString *bundleID = objc_getAssociatedObject(sender, &kGUsingDockPagerSwitchAppKey);
    if (bundleID.length == 0) return;

    // 先落盘「用户想要什么」。这一步和 SpringBoard 有没有搬成功无关 ——
    // 以前只写请求不写清单，请求一被丢弃，退出再进来勾选就全没了。
    BOOL on = sender.isOn;
    NSMutableArray<NSString *> *desired = [self.gusing_dockpager_dockIDs mutableCopy];
    if (on) {
        if (![desired containsObject:bundleID]) [desired addObject:bundleID];
    } else {
        [desired removeObject:bundleID];
    }
    if ([self gusing_dockpager_writeDesiredBundleIDs:desired]) {
        self.gusing_dockpager_dockIDs = desired;
    }

    [self gusing_dockpager_enqueueAction:(on ? @"add" : @"remove") forBundleID:bundleID];

    // 等开关动画走完再重排：加进去的条目会从「可添加」挪到「已在 Dock」。
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [weakSelf gusing_dockpager_reloadModel];
        [weakSelf.gusing_dockpager_tableView reloadData];
    });
}

#pragma mark - UITableView

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return (NSInteger)self.gusing_dockpager_sections.count;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch ([self gusing_dockpager_sectionTypeForIndex:section]) {
        case GPAppsSectionDock:
            return self.gusing_dockpager_visibleDockIDs.count;
        case GPAppsSectionFolders:
            // 最后一行固定是「重新读取桌面文件夹」。
            return self.gusing_dockpager_folders.count + 1;
        case GPAppsSectionAddable:
        default:
            // 搜索时没匹配就是 0 行，别硬塞一行占位（那个「全部都在 Dock 里」的
            // 占位提示只在没有搜索词时才有意义）。
            if (self.gusing_dockpager_query.length > 0) {
                return self.gusing_dockpager_visibleAddable.count;
            }
            return MAX((NSInteger)self.gusing_dockpager_visibleAddable.count, 1);
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch ([self gusing_dockpager_sectionTypeForIndex:section]) {
        case GPAppsSectionDock:
            return [NSString stringWithFormat:@"已在 Dock（%lu）",
                    (unsigned long)self.gusing_dockpager_visibleDockIDs.count];
        case GPAppsSectionFolders:
            return [NSString stringWithFormat:@"从文件夹加入（%lu）",
                    (unsigned long)self.gusing_dockpager_folders.count];
        case GPAppsSectionAddable:
        default:
            if (self.gusing_dockpager_query.length > 0) {
                return [NSString stringWithFormat:@"搜索结果（%lu）",
                        (unsigned long)self.gusing_dockpager_visibleAddable.count];
            }
            return [NSString stringWithFormat:@"可以加入（%lu）",
                    (unsigned long)self.gusing_dockpager_visibleAddable.count];
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    switch ([self gusing_dockpager_sectionTypeForIndex:section]) {
        case GPAppsSectionDock:
            return @"关掉某一项 = 从这个 Dock 里移出，App 会回到桌面。"
                    "标红的条目表示这次没搬动，后面会写出具体原因，关掉再打开一次会重试。";
        case GPAppsSectionFolders:
            return @"点一个文件夹 = 把里面的 App 一次性加进 Dock（已经在 Dock 里的会自动跳过）。"
                    "文件夹列表由桌面实时快照得来，刚改过桌面就点最后一行重新读取。";
        case GPAppsSectionAddable:
        default: {
            NSMutableString *text = [NSMutableString stringWithString:
                @"打开某一项 = 加进 Dock，最迟 2 秒落地，不用注销。\n"
                @"搜索框支持 App 名称（中文/英文）和 bundle id 片段。\n"
                @"这里列的是 App；条目多了会自动排成一行、图标等比例缩小。"];
            if (self.gusing_dockpager_dockDiag.length > 0) {
                [text appendFormat:@"\nDock 状态：%@", self.gusing_dockpager_dockDiag];
            }
            return text;
        }
    }
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    GPAppsSection type = [self gusing_dockpager_sectionTypeForIndex:indexPath.section];
    if (type == GPAppsSectionFolders) {
        return [self gusing_dockpager_folderCellForRow:indexPath.row];
    }

    static NSString *identifier = @"GUsingDockPagerAppCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:identifier];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                      reuseIdentifier:identifier];
        UISwitch *toggle = [[UISwitch alloc] initWithFrame:CGRectZero];
        [toggle addTarget:self action:@selector(gusing_dockpager_switchChanged:)
         forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = toggle;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
        cell.detailTextLabel.font = [UIFont systemFontOfSize:11.0];
    }

    UISwitch *toggle = (UISwitch *)cell.accessoryView;
    objc_setAssociatedObject(toggle, &kGUsingDockPagerSwitchAppKey, nil,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    if (type == GPAppsSectionDock) {
        NSString *bundleID = self.gusing_dockpager_visibleDockIDs[indexPath.row];
        cell.textLabel.text = [self gusing_dockpager_nameForBundleID:bundleID];
        // 勾着但 Dock 里还没有 → 分清「正在搬」和「搬不动」，搬不动的写出原因。
        // 以前一律写「正在搬入 Dock…」，搬不动的时候也这么写，看起来像永远在搬。
        if ([self.gusing_dockpager_applied containsObject:bundleID]) {
            cell.detailTextLabel.text = bundleID;
            cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
        } else if ([self.gusing_dockpager_failedIDs containsObject:bundleID]) {
            NSString *reason = self.gusing_dockpager_failureReasons[bundleID];
            cell.detailTextLabel.text = reason.length > 0
                ? [NSString stringWithFormat:@"%@ · 没搬进：%@", bundleID, reason]
                : [NSString stringWithFormat:@"%@ · 没搬进 Dock，关掉再打开重试", bundleID];
            cell.detailTextLabel.textColor = [UIColor systemRedColor];
        } else {
            cell.detailTextLabel.text = [NSString stringWithFormat:@"%@ · 正在搬入 Dock…", bundleID];
            cell.detailTextLabel.textColor = [UIColor systemOrangeColor];
        }
        toggle.on = YES;
        toggle.enabled = YES;
        toggle.hidden = NO;
        objc_setAssociatedObject(toggle, &kGUsingDockPagerSwitchAppKey, bundleID,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } else {
        toggle.on = NO;
        toggle.hidden = NO;
        cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];   // 复用时要还原颜色
        if (self.gusing_dockpager_visibleAddable.count == 0) {
            if (self.gusing_dockpager_query.length > 0) {
                cell.textLabel.text = @"没有匹配的 App";
                cell.detailTextLabel.text = @"换个名字或 bundle id 片段试试";
            } else {
                cell.textLabel.text = self.gusing_dockpager_installed.count == 0
                    ? @"读取不到已安装的 App" : @"全部 App 都已经在 Dock 里了";
                cell.detailTextLabel.text = self.gusing_dockpager_installed.count == 0
                    ? @"锁屏后重开设置再试一次" : @"";
            }
            toggle.enabled = NO;
            toggle.hidden = YES;
            return cell;
        }
        toggle.enabled = YES;
        toggle.hidden = NO;
        NSDictionary *app = self.gusing_dockpager_visibleAddable[indexPath.row];
        cell.textLabel.text = app[@"name"];
        cell.detailTextLabel.text = app[@"id"];
        objc_setAssociatedObject(toggle, &kGUsingDockPagerSwitchAppKey, app[@"id"],
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return cell;
}

// 文件夹那一组：每个文件夹一行，最后一行是「重新读取」。
- (UITableViewCell *)gusing_dockpager_folderCellForRow:(NSInteger)row {
    static NSString *identifier = @"GUsingDockPagerFolderCell";
    UITableViewCell *cell = [self.gusing_dockpager_tableView dequeueReusableCellWithIdentifier:identifier];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                      reuseIdentifier:identifier];
        cell.textLabel.font = [UIFont systemFontOfSize:16.0];
        cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
        cell.detailTextLabel.font = [UIFont systemFontOfSize:11.0];
    }

    if (row >= (NSInteger)self.gusing_dockpager_folders.count) {
        cell.textLabel.text = self.gusing_dockpager_foldersLoaded
            ? @"重新读取桌面文件夹" : @"读取桌面文件夹";
        cell.detailTextLabel.text = self.gusing_dockpager_foldersLoaded
            ? @"在桌面上新建 / 改名过文件夹之后点这里"
            : @"点一下，让 SpringBoard 把桌面文件夹快照写过来";
        cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
        cell.accessoryView = nil;
        cell.accessoryType = UITableViewCellAccessoryNone;
        return cell;
    }

    NSDictionary *folder = self.gusing_dockpager_folders[row];
    NSArray *apps = folder[@"apps"];
    NSUInteger pending = 0;
    for (NSString *bundleID in apps) {
        if (![self.gusing_dockpager_dockIDs containsObject:bundleID]) pending++;
    }
    cell.textLabel.text = folder[@"name"];
    if (pending == 0) {
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%lu 个 App · 都已在 Dock 里",
                                     (unsigned long)apps.count];
    } else if (pending < apps.count) {
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%lu 个 App · 其中 %lu 个还没在 Dock 里",
                                     (unsigned long)apps.count, (unsigned long)pending];
    } else {
        cell.detailTextLabel.text = [NSString stringWithFormat:@"%lu 个 App · 点一下全部加进 Dock",
                                     (unsigned long)apps.count];
    }
    cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if ([self gusing_dockpager_sectionTypeForIndex:indexPath.section] != GPAppsSectionFolders) return;

    if (indexPath.row >= (NSInteger)self.gusing_dockpager_folders.count) {
        [self gusing_dockpager_refreshFolders];
        return;
    }
    [self gusing_dockpager_addFolderAtIndex:indexPath.row];
}

@end
