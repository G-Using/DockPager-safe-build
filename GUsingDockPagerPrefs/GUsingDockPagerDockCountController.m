#import "GUsingDockPagerDockCountController.h"
#import "GUsingDockPagerPreferences.h"
#import <UIKit/UIKit.h>

// 0 表示「自动」：交给 SpringBoard 按原生容量算，插件不动图标尺寸。
static NSString * const kGUsingDockPagerDockCountKey = @"perPage";
// 图标大小：0.80 ~ 1.20，1.0 就是系统原生大小。
static NSString * const kGUsingDockPagerIconScaleKey = @"iconScale";

@interface GUsingDockPagerDockCountController () <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) UITableView *gusing_dockpager_tableView;
@property (nonatomic, copy) NSArray<NSNumber *> *gusing_dockpager_options;
@property (nonatomic, strong) UISlider *gusing_dockpager_iconSlider;
@property (nonatomic, weak) UITableViewCell *gusing_dockpager_iconCell;
@end

@implementation GUsingDockPagerDockCountController

- (void)loadView {
    self.view = [[UIView alloc] initWithFrame:CGRectZero];
    self.view.backgroundColor = [UIColor clearColor];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Dock 显示个数";
    // 4 / 5 / 6 三档。
    //
    // 1.5.6 之前这里只给 4：iOS 16 的 Dock 列表模型原生 4 个格子（SBHIconGridSize {4,1}），
    // 运行时把第 5 个硬塞进去、IconState 存下 5 条，下次开机系统按 4 个格子做一致性检查
    // → 越界 abort → 无限安全模式。
    //
    // 1.6.0 起按 Atria 的做法把这件事做成事务：开机做检查**之前**先对齐 Dock 格子
    // （见 GUsingDockPagerIconState.m），所以 5、6 可以正常给了。
    _gusing_dockpager_options = @[@4, @5, @6];

    _gusing_dockpager_tableView = [[UITableView alloc] initWithFrame:CGRectZero
                                                               style:UITableViewStyleInsetGrouped];
    _gusing_dockpager_tableView.dataSource = self;
    _gusing_dockpager_tableView.delegate = self;
    _gusing_dockpager_tableView.rowHeight = 46.0;
    [self.view addSubview:_gusing_dockpager_tableView];

    // 图标大小滑杆：80% ~ 120%，5% 一跳。
    _gusing_dockpager_iconSlider = [[UISlider alloc] initWithFrame:CGRectMake(0, 0, 168, 32)];
    _gusing_dockpager_iconSlider.minimumValue = 0.8f;
    _gusing_dockpager_iconSlider.maximumValue = 1.2f;
    _gusing_dockpager_iconSlider.continuous = YES;
    _gusing_dockpager_iconSlider.value = [self gusing_dockpager_iconScale];
    [_gusing_dockpager_iconSlider addTarget:self action:@selector(gusing_dockpager_iconSizeChanged:)
                           forControlEvents:UIControlEventValueChanged];
    [_gusing_dockpager_iconSlider addTarget:self action:@selector(gusing_dockpager_iconSizeCommitted:)
                           forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.gusing_dockpager_iconSlider.value = [self gusing_dockpager_iconScale];
    [self.gusing_dockpager_tableView reloadData];
}

- (void)viewWillLayoutSubviews {
    [super viewWillLayoutSubviews];
    self.gusing_dockpager_tableView.frame = self.view.bounds;
}

#pragma mark - 取值

// 没设过（或设了非法值）就按「自动」处理，和插件里的默认行为一致。
- (NSInteger)gusing_dockpager_currentCount {
    id value = gusing_dockpager_readPreferences()[kGUsingDockPagerDockCountKey];
    NSInteger number = [value isKindOfClass:[NSNumber class]] ? [value integerValue] : 0;
    return (number >= 3 && number <= 8) ? number : 0;
}

- (CGFloat)gusing_dockpager_iconScale {
    id value = gusing_dockpager_readPreferences()[kGUsingDockPagerIconScaleKey];
    CGFloat scale = [value isKindOfClass:[NSNumber class]] ? [value doubleValue] : 1.0;
    if (scale < 0.8) scale = 0.8;
    if (scale > 1.2) scale = 1.2;
    return scale;
}

- (NSString *)gusing_dockpager_iconScaleText:(CGFloat)scale {
    return [NSString stringWithFormat:@"图标大小 %ld%%", (long)lround(scale * 100.0)];
}

#pragma mark - 列表

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 2;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return section == 0 ? (NSInteger)self.gusing_dockpager_options.count : 1;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return section == 0 ? @"Dock 一屏显示几个" : @"图标大小";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        return @"这是 Dock 一页放几个：选 5 就能放进第 5 个，选 6 能放进 6 个。\n"
                "打开「Dock 左右滑动翻页」后，超过这个数量的 App 会进第二页，"
                "在 Dock 上左右滑动查看，图标大小不再随数量缩小。\n"
                "没开翻页时 Dock 只排一行：图标变多按数量等比例缩小（最小 30pt），不会换行、不会叠在一起。\n"
                "加 App 直接长按桌面图标拖进 Dock；移出就长按 Dock 图标 →「移除 App」。插件不替你搬图标。\n"
                "改完不用注销，2 秒内生效。";
    }
    return @"100% 是系统原生大小，80% 更小巧、120% 更醒目（5% 一跳）。"
            "拖动松手才保存；调到 120% 时图标会稍微靠拢、间距自动收窄，仍然保证不互相压住。";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *countIdentifier = @"GUsingDockPagerDockCountCell";
    static NSString *iconIdentifier = @"GUsingDockPagerIconScaleCell";

    if (indexPath.section == 1) {
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:iconIdentifier];
        if (!cell) {
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault
                                          reuseIdentifier:iconIdentifier];
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
        }
        cell.textLabel.text = [self gusing_dockpager_iconScaleText:[self gusing_dockpager_iconScale]];
        cell.accessoryView = self.gusing_dockpager_iconSlider;
        self.gusing_dockpager_iconCell = cell;
        return cell;
    }

    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:countIdentifier];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault
                                      reuseIdentifier:countIdentifier];
    }
    NSInteger value = [self.gusing_dockpager_options[indexPath.row] integerValue];
    NSInteger current = [self gusing_dockpager_currentCount];

    if (value == 0) {
        cell.textLabel.text = @"自动（跟随系统）";
    } else {
        cell.textLabel.text = [NSString stringWithFormat:@"%ld 个", (long)value];
    }
    cell.accessoryType = (value == current) ? UITableViewCellAccessoryCheckmark
                                            : UITableViewCellAccessoryNone;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section != 0) return;

    NSInteger value = [self.gusing_dockpager_options[indexPath.row] integerValue];
    NSError *error = nil;
    if (!gusing_dockpager_writePreference(kGUsingDockPagerDockCountKey, @(value), &error)) {
        [self gusing_dockpager_showWriteError:error];
        return;
    }
    [tableView reloadData];
}

#pragma mark - 图标大小滑杆

// 拖动中只改文字，松手才写盘，避免每 1% 写一次配置。
- (void)gusing_dockpager_iconSizeChanged:(UISlider *)slider {
    self.gusing_dockpager_iconCell.textLabel.text =
        [self gusing_dockpager_iconScaleText:slider.value];
}

- (void)gusing_dockpager_iconSizeCommitted:(UISlider *)slider {
    // 取整到 5%：0.80 / 0.85 / … / 1.20
    CGFloat value = round(slider.value * 20.0) / 20.0;
    if (value < 0.8) value = 0.8;
    if (value > 1.2) value = 1.2;
    slider.value = value;
    self.gusing_dockpager_iconCell.textLabel.text = [self gusing_dockpager_iconScaleText:value];

    NSError *error = nil;
    if (!gusing_dockpager_writePreference(kGUsingDockPagerIconScaleKey, @(value), &error)) {
        [self gusing_dockpager_showWriteError:error];
    }
}

- (void)gusing_dockpager_showWriteError:(NSError *)error {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"设置未保存"
        message:error.localizedDescription ?: @"请检查配置文件路径和写入权限。"
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end
