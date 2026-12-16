#import "GUsingDockPagerPanelController.h"
#import "GUsingDockPagerPreferences.h"
#import <UIKit/UIKit.h>

static NSString * const kGUsingDockPagerMaskAlphaKey = @"folderMaskAlpha";
static NSString * const kGUsingDockPagerPanelOffsetKey = @"folderPanelOffset";

// 默认值和 GUsingDockPagerConfig / 展开面板里的兜底保持一致：半透明、略微偏下。
static const CGFloat kGUsingDockPagerDefaultMaskAlpha = 0.50;
static const CGFloat kGUsingDockPagerDefaultPanelOffset = 16.0;

@interface GUsingDockPagerPanelController () <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) UITableView *gusing_dockpager_tableView;
@property (nonatomic, strong) UISlider *gusing_dockpager_alphaSlider;
@property (nonatomic, strong) UISlider *gusing_dockpager_offsetSlider;
@property (nonatomic, weak) UITableViewCell *gusing_dockpager_alphaCell;
@property (nonatomic, weak) UITableViewCell *gusing_dockpager_offsetCell;
@end

@implementation GUsingDockPagerPanelController

- (void)loadView {
    self.view = [[UIView alloc] initWithFrame:CGRectZero];
    self.view.backgroundColor = [UIColor clearColor];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"面板外观";

    _gusing_dockpager_tableView = [[UITableView alloc] initWithFrame:CGRectZero
                                                               style:UITableViewStyleInsetGrouped];
    _gusing_dockpager_tableView.dataSource = self;
    _gusing_dockpager_tableView.delegate = self;
    _gusing_dockpager_tableView.rowHeight = 52.0;
    [self.view addSubview:_gusing_dockpager_tableView];

    _gusing_dockpager_alphaSlider = [[UISlider alloc] initWithFrame:CGRectMake(0, 0, 168, 32)];
    _gusing_dockpager_alphaSlider.minimumValue = 0.0;
    _gusing_dockpager_alphaSlider.maximumValue = 1.0;
    _gusing_dockpager_alphaSlider.continuous = YES;
    _gusing_dockpager_alphaSlider.value = [self gusing_dockpager_maskAlpha];
    [_gusing_dockpager_alphaSlider addTarget:self action:@selector(gusing_dockpager_alphaChanged:)
                            forControlEvents:UIControlEventValueChanged];
    [_gusing_dockpager_alphaSlider addTarget:self action:@selector(gusing_dockpager_alphaCommitted:)
                            forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside];

    _gusing_dockpager_offsetSlider = [[UISlider alloc] initWithFrame:CGRectMake(0, 0, 168, 32)];
    _gusing_dockpager_offsetSlider.minimumValue = -100.0;
    _gusing_dockpager_offsetSlider.maximumValue = 100.0;
    _gusing_dockpager_offsetSlider.continuous = YES;
    _gusing_dockpager_offsetSlider.value = [self gusing_dockpager_panelOffset];
    [_gusing_dockpager_offsetSlider addTarget:self action:@selector(gusing_dockpager_offsetChanged:)
                             forControlEvents:UIControlEventValueChanged];
    [_gusing_dockpager_offsetSlider addTarget:self action:@selector(gusing_dockpager_offsetCommitted:)
                             forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.gusing_dockpager_alphaSlider.value = [self gusing_dockpager_maskAlpha];
    self.gusing_dockpager_offsetSlider.value = [self gusing_dockpager_panelOffset];
    [self.gusing_dockpager_tableView reloadData];
}

- (void)viewWillLayoutSubviews {
    [super viewWillLayoutSubviews];
    self.gusing_dockpager_tableView.frame = self.view.bounds;
}

#pragma mark - 取值 / 存值

- (CGFloat)gusing_dockpager_maskAlpha {
    id value = gusing_dockpager_readPreferences()[kGUsingDockPagerMaskAlphaKey];
    CGFloat alpha = [value isKindOfClass:[NSNumber class]] ? [value doubleValue]
                                                          : kGUsingDockPagerDefaultMaskAlpha;
    return MIN(1.0, MAX(0.0, alpha));
}

- (CGFloat)gusing_dockpager_panelOffset {
    id value = gusing_dockpager_readPreferences()[kGUsingDockPagerPanelOffsetKey];
    CGFloat offset = [value isKindOfClass:[NSNumber class]] ? [value doubleValue]
                                                           : kGUsingDockPagerDefaultPanelOffset;
    return MIN(100.0, MAX(-100.0, offset));
}

- (BOOL)gusing_dockpager_write:(id)value forKey:(NSString *)key {
    NSError *error = nil;
    if (gusing_dockpager_writePreference(key, value, &error)) return YES;

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"设置未保存"
        message:error.localizedDescription ?: @"请检查配置文件路径和写入权限。"
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
    return NO;
}

#pragma mark - 文案

- (NSString *)gusing_dockpager_alphaText:(CGFloat)alpha {
    return [NSString stringWithFormat:@"背景暗度 %ld%%", (long)lround(alpha * 100.0)];
}

- (NSString *)gusing_dockpager_offsetText:(CGFloat)offset {
    NSInteger value = (NSInteger)lround(offset);
    NSString *hint = @"居中";
    if (value < 0) hint = @"偏上";
    if (value > 0) hint = @"偏下";
    return [NSString stringWithFormat:@"展开位置 %@%ld（%@）",
            value > 0 ? @"+" : @"", (long)value, hint];
}

#pragma mark - 列表

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 2;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return 1;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return section == 0 ? @"背景" : @"展开位置";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) {
        return @"0% 完全透明（直接看到桌面壁纸，图标和名字可能看不清），100% 完全不透明（纯黑底），"
                "中间值既能透出桌面、又能保证文字清楚。默认 50%。";
    }
    return @"按整屏上下位置调：-100 贴屏幕最顶部，0 屏幕正中间，+100 贴屏幕最底部，默认 +16（轻微偏下）。"
            "格子太大或行数太多时，会自动收在屏幕内，不会顶出边界。";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *identifier = @"GUsingDockPagerSliderCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:identifier];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:identifier];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    }
    cell.accessoryType = UITableViewCellAccessoryNone;

    if (indexPath.section == 0) {
        cell.textLabel.text = [self gusing_dockpager_alphaText:[self gusing_dockpager_maskAlpha]];
        cell.accessoryView = self.gusing_dockpager_alphaSlider;
        self.gusing_dockpager_alphaCell = cell;
    } else {
        cell.textLabel.text = [self gusing_dockpager_offsetText:[self gusing_dockpager_panelOffset]];
        cell.accessoryView = self.gusing_dockpager_offsetSlider;
        self.gusing_dockpager_offsetCell = cell;
    }
    return cell;
}

#pragma mark - 滑杆

- (void)gusing_dockpager_alphaChanged:(UISlider *)slider {
    // 拖动中只改文字，松手才写盘，避免每个百分点都写一次配置。
    self.gusing_dockpager_alphaCell.textLabel.text =
        [self gusing_dockpager_alphaText:slider.value];
}

- (void)gusing_dockpager_alphaCommitted:(UISlider *)slider {
    CGFloat value = round(slider.value * 100.0) / 100.0;   // 存到 1%
    slider.value = value;
    self.gusing_dockpager_alphaCell.textLabel.text = [self gusing_dockpager_alphaText:value];
    [self gusing_dockpager_write:@(value) forKey:kGUsingDockPagerMaskAlphaKey];
}

- (void)gusing_dockpager_offsetChanged:(UISlider *)slider {
    self.gusing_dockpager_offsetCell.textLabel.text =
        [self gusing_dockpager_offsetText:slider.value];
}

- (void)gusing_dockpager_offsetCommitted:(UISlider *)slider {
    CGFloat value = round(slider.value);   // 位置取整，-100 ~ 100
    slider.value = value;
    self.gusing_dockpager_offsetCell.textLabel.text = [self gusing_dockpager_offsetText:value];
    [self gusing_dockpager_write:@(value) forKey:kGUsingDockPagerPanelOffsetKey];
}

@end
