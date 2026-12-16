#import "GUsingDockPagerGridController.h"
#import "GUsingDockPagerPreferences.h"
#import <UIKit/UIKit.h>

static NSString * const kGUsingDockPagerGridColumnsKey = @"folderColumns";
static NSString * const kGUsingDockPagerGridRowsKey = @"folderRows";

// 选项范围和 GUsingDockPagerConfig 里的夹取范围保持一致，
// 这样面板上永远不会出现「选了但实际不生效」的项。
@interface GUsingDockPagerGridController () <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) UITableView *gusing_dockpager_tableView;
@property (nonatomic, copy) NSArray<NSNumber *> *gusing_dockpager_columns;
@property (nonatomic, copy) NSArray<NSNumber *> *gusing_dockpager_rows;
@end

@implementation GUsingDockPagerGridController

- (void)loadView {
    self.view = [[UIView alloc] initWithFrame:CGRectZero];
    self.view.backgroundColor = [UIColor clearColor];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"面板网格";
    _gusing_dockpager_columns = @[@3, @4, @5];
    _gusing_dockpager_rows = @[@2, @3, @4, @5];

    _gusing_dockpager_tableView = [[UITableView alloc] initWithFrame:CGRectZero
                                                               style:UITableViewStyleInsetGrouped];
    _gusing_dockpager_tableView.dataSource = self;
    _gusing_dockpager_tableView.delegate = self;
    _gusing_dockpager_tableView.rowHeight = 46.0;
    [self.view addSubview:_gusing_dockpager_tableView];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.gusing_dockpager_tableView reloadData];
}

- (void)viewWillLayoutSubviews {
    [super viewWillLayoutSubviews];
    self.gusing_dockpager_tableView.frame = self.view.bounds;
}

#pragma mark - 取值

- (NSInteger)gusing_dockpager_valueForKey:(NSString *)key fallback:(NSInteger)fallback {
    id value = gusing_dockpager_readPreferences()[key];
    return [value isKindOfClass:[NSNumber class]] ? [value integerValue] : fallback;
}

#pragma mark - 列表

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 2;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return section == 0 ? (NSInteger)self.gusing_dockpager_columns.count
                        : (NSInteger)self.gusing_dockpager_rows.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return section == 0 ? @"每行图标数" : @"每页行数";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section != 1) return nil;
    return @"默认 3 列 × 3 行。此设置应用于桌面和 Dock 的系统原生文件夹；"
            "一页放不下时左右翻页。屏小的机器建议 3~4 行，行数太多格子会变小。";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *identifier = @"GUsingDockPagerGridCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:identifier];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:identifier];
    }
    NSArray<NSNumber *> *values = indexPath.section == 0 ? self.gusing_dockpager_columns
                                                         : self.gusing_dockpager_rows;
    NSInteger value = [values[indexPath.row] integerValue];
    NSInteger current = indexPath.section == 0
        ? [self gusing_dockpager_valueForKey:kGUsingDockPagerGridColumnsKey fallback:3]
        : [self gusing_dockpager_valueForKey:kGUsingDockPagerGridRowsKey fallback:3];

    cell.textLabel.text = indexPath.section == 0
        ? [NSString stringWithFormat:@"%ld 个", (long)value]
        : [NSString stringWithFormat:@"%ld 行", (long)value];
    cell.accessoryType = (value == current) ? UITableViewCellAccessoryCheckmark
                                            : UITableViewCellAccessoryNone;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];

    NSArray<NSNumber *> *values = indexPath.section == 0 ? self.gusing_dockpager_columns
                                                         : self.gusing_dockpager_rows;
    NSInteger value = [values[indexPath.row] integerValue];
    NSString *key = indexPath.section == 0 ? kGUsingDockPagerGridColumnsKey
                                           : kGUsingDockPagerGridRowsKey;

    NSError *error = nil;
    if (!gusing_dockpager_writePreference(key, @(value), &error)) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"设置未保存"
            message:error.localizedDescription ?: @"请检查配置文件路径和写入权限。"
            preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    [tableView reloadData];
}

@end
