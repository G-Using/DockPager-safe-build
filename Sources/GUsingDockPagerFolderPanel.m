#import "GUsingDockPagerFolderPanel.h"
#import "GUsingDockPagerIconProvider.h"
#import "GUsingDockPagerLog.h"

// 视觉上对齐系统原生「打开文件夹」：整屏深色蒙版（不做毛玻璃透视），
// 正方形格子、原生大小的图标 + 白色应用名，底部居中分页圆点。
static const CGFloat kGUsingDockPagerGridSideMargin = 22.0;
// 原生桌面/文件夹里的图标就是 60pt 左右；放到 78 会把 180px 的源图拉大，看着发糊。
static const CGFloat kGUsingDockPagerIconMaxSide = 60.0;
static const CGFloat kGUsingDockPagerLabelHeight = 15.0;

#pragma mark - 单元格

@interface GUsingDockPagerFolderPanelCell : UIControl
@property (nonatomic, copy) NSString *gusing_dockpager_bundleID;
+ (instancetype)gusing_dockpager_cellWithBundleID:(NSString *)bundleID
                                         iconSize:(CGSize)iconSize
                                             name:(NSString *)name
                                             icon:(UIImage *)icon;
- (void)gusing_dockpager_applyIcon:(UIImage *)icon;
- (void)gusing_dockpager_applyName:(NSString *)name;
@end

@interface GUsingDockPagerFolderPanelCell ()
@property (nonatomic, strong) UIImageView *gusing_dockpager_iconView;
@property (nonatomic, strong) UIView *gusing_dockpager_placeholder;
@property (nonatomic, strong) UILabel *gusing_dockpager_placeholderLabel;
@property (nonatomic, strong) UILabel *gusing_dockpager_label;
@property (nonatomic, assign) CGFloat gusing_dockpager_iconSide;
@end

@implementation GUsingDockPagerFolderPanelCell

+ (instancetype)gusing_dockpager_cellWithBundleID:(NSString *)bundleID
                                         iconSize:(CGSize)iconSize
                                             name:(NSString *)name
                                             icon:(UIImage *)icon {
    GUsingDockPagerFolderPanelCell *cell = [[self alloc] initWithFrame:CGRectZero];
    [cell gusing_dockpager_configureWithBundleID:bundleID iconSize:iconSize name:name icon:icon];
    return cell;
}

- (void)gusing_dockpager_configureWithBundleID:(NSString *)bundleID
                                      iconSize:(CGSize)iconSize
                                          name:(NSString *)name
                                          icon:(UIImage *)icon {
    _gusing_dockpager_bundleID = [bundleID copy];
    _gusing_dockpager_iconSide = MAX(iconSize.width, 8.0);
    self.isAccessibilityElement = YES;
    self.accessibilityTraits = UIAccessibilityTraitButton;

    _gusing_dockpager_iconView = [[UIImageView alloc] initWithFrame:CGRectZero];
    _gusing_dockpager_iconView.contentMode = UIViewContentModeScaleAspectFit;
    _gusing_dockpager_iconView.userInteractionEnabled = NO;
    _gusing_dockpager_iconView.image = icon;
    [self addSubview:_gusing_dockpager_iconView];

    // 图标还没取回来时先显示半透明灰块 + 首字，不会出现一整块空白。
    _gusing_dockpager_placeholder = [[UIView alloc] initWithFrame:CGRectZero];
    _gusing_dockpager_placeholder.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.14];
    _gusing_dockpager_placeholder.layer.cornerRadius = _gusing_dockpager_iconSide * 0.2237;
    _gusing_dockpager_placeholder.layer.cornerCurve = kCACornerCurveContinuous;
    _gusing_dockpager_placeholder.clipsToBounds = YES;
    _gusing_dockpager_placeholder.userInteractionEnabled = NO;
    _gusing_dockpager_placeholder.hidden = (icon != nil);
    [self addSubview:_gusing_dockpager_placeholder];

    _gusing_dockpager_placeholderLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _gusing_dockpager_placeholderLabel.font = [UIFont systemFontOfSize:_gusing_dockpager_iconSide * 0.36
                                                               weight:UIFontWeightMedium];
    _gusing_dockpager_placeholderLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.65];
    _gusing_dockpager_placeholderLabel.textAlignment = NSTextAlignmentCenter;
    _gusing_dockpager_placeholderLabel.userInteractionEnabled = NO;
    [_gusing_dockpager_placeholder addSubview:_gusing_dockpager_placeholderLabel];

    _gusing_dockpager_label = [[UILabel alloc] initWithFrame:CGRectZero];
    _gusing_dockpager_label.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightRegular];
    // 原生文件夹里应用名是白色（底色是暗图），不用语义色。
    _gusing_dockpager_label.textColor = [UIColor colorWithWhite:1.0 alpha:0.96];
    _gusing_dockpager_label.textAlignment = NSTextAlignmentCenter;
    _gusing_dockpager_label.lineBreakMode = NSLineBreakByTruncatingTail;
    _gusing_dockpager_label.userInteractionEnabled = NO;
    // 原生图标下的名字带一点阴影，压在亮色壁纸/图标上也读得清。
    _gusing_dockpager_label.layer.shadowColor = [UIColor blackColor].CGColor;
    _gusing_dockpager_label.layer.shadowOpacity = 0.45;
    _gusing_dockpager_label.layer.shadowRadius = 1.5;
    _gusing_dockpager_label.layer.shadowOffset = CGSizeMake(0, 0.5);
    [self addSubview:_gusing_dockpager_label];

    [self gusing_dockpager_applyName:name];
    [self gusing_dockpager_applyIcon:icon];
}

- (void)gusing_dockpager_applyIcon:(UIImage *)icon {
    if (!icon) return;
    self.gusing_dockpager_iconView.image = icon;
    self.gusing_dockpager_placeholder.hidden = YES;
}

- (void)gusing_dockpager_applyName:(NSString *)name {
    NSString *text = name.length > 0 ? name : self.gusing_dockpager_bundleID;
    // 万一还是解析不到名字，bundle id 用中间截断才看得出是哪个。
    BOOL isBundleID = [text isEqualToString:self.gusing_dockpager_bundleID];
    self.gusing_dockpager_label.lineBreakMode = isBundleID ? NSLineBreakByTruncatingMiddle
                                                           : NSLineBreakByTruncatingTail;
    self.gusing_dockpager_label.text = text;
    self.accessibilityLabel = text;
    self.gusing_dockpager_placeholderLabel.text = text.length > 0 ? [text substringToIndex:1] : @"?";
}

- (void)layoutSubviews {
    [super layoutSubviews];
    // 格子是正方形：图标 + 名字整体在格内居中偏上，横向居中。
    CGFloat iconSide = MIN(self.gusing_dockpager_iconSide,
                           MIN(CGRectGetWidth(self.bounds),
                               CGRectGetHeight(self.bounds) - kGUsingDockPagerLabelHeight - 4.0));
    iconSide = MAX(iconSide, 8.0);
    CGFloat contentHeight = iconSide + 4.0 + kGUsingDockPagerLabelHeight;
    CGFloat top = MAX(0.0, (CGRectGetHeight(self.bounds) - contentHeight) * 0.5 - 2.0);
    CGFloat left = (CGRectGetWidth(self.bounds) - iconSide) * 0.5;
    self.gusing_dockpager_iconView.frame = CGRectMake(left, top, iconSide, iconSide);
    self.gusing_dockpager_placeholder.frame = self.gusing_dockpager_iconView.frame;
    self.gusing_dockpager_placeholderLabel.frame = self.gusing_dockpager_placeholder.bounds;
    self.gusing_dockpager_label.frame = CGRectMake(0, top + iconSide + 4.0,
                                                   CGRectGetWidth(self.bounds), kGUsingDockPagerLabelHeight);
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    self.alpha = highlighted ? 0.55 : 1.0;
}

@end

#pragma mark - 面板

@interface GUsingDockPagerFolderPanel () <UIScrollViewDelegate>
@property (nonatomic, strong) UIView *gusing_dockpager_mask;
@property (nonatomic, strong) UIControl *gusing_dockpager_dismissControl;
@property (nonatomic, strong) UIScrollView *gusing_dockpager_pagesView;
@property (nonatomic, strong) UIPageControl *gusing_dockpager_pageControl;
@property (nonatomic, copy) NSArray<GUsingDockPagerFolderPanelCell *> *gusing_dockpager_cells;
@property (nonatomic, copy) NSArray<UIView *> *gusing_dockpager_pages;
@property (nonatomic, strong) NSDictionary<NSString *, NSArray<GUsingDockPagerFolderPanelCell *> *> *gusing_dockpager_cellsByID;
@property (nonatomic, assign) CGFloat gusing_dockpager_iconSide;
@property (nonatomic, assign) NSUInteger gusing_dockpager_columns;
@property (nonatomic, assign) NSUInteger gusing_dockpager_rows;
@property (nonatomic, assign) NSUInteger gusing_dockpager_pageCount;
@property (nonatomic, assign) BOOL gusing_dockpager_dismissing;
// Dock 上文件夹图标的位置（hostView 坐标系），用来做原生那样的展开 / 收回动画。
@property (nonatomic, assign) CGRect gusing_dockpager_sourceRect;
@end

@implementation GUsingDockPagerFolderPanel

+ (void)gusing_dockpager_presentInView:(UIView *)hostView
                                 title:(NSString *)title
                                  apps:(NSArray<NSString *> *)apps
                              iconSize:(CGSize)iconSize {
    [self gusing_dockpager_presentInView:hostView
                                   title:title
                                    apps:apps
                                iconSize:iconSize
                                fromRect:CGRectNull];
}

+ (void)gusing_dockpager_presentInView:(UIView *)hostView
                                 title:(NSString *)title
                                  apps:(NSArray<NSString *> *)apps
                              iconSize:(CGSize)iconSize
                              fromRect:(CGRect)fromRect {
    if (!hostView || apps.count == 0) return;
    @try {
        GUsingDockPagerFolderPanel *panel = [[self alloc] initWithFrame:hostView.bounds];
        panel.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        panel.gusing_dockpager_sourceRect = fromRect;
        [panel gusing_dockpager_buildWithTitle:title apps:apps iconSize:iconSize];
        [hostView addSubview:panel];
        // 先把网格摆好，展开动画才能准确地从文件夹图标那里起步。
        [panel layoutIfNeeded];

        [panel gusing_dockpager_animateIn];
        [panel gusing_dockpager_startLoadingApps:apps];
    } @catch (NSException *exception) {
        gusing_dockpager_log(@"[DockPager] 文件夹面板异常 %@: %@", exception.name, exception.reason);
    }
}

// 原生打开文件夹：背景（蒙版）淡入，网格从 Dock 上那个文件夹图标的位置放大铺开，
// 格子里的小图标延迟一点点依次冒出，不是整块淡入。
- (void)gusing_dockpager_animateIn {
    self.gusing_dockpager_mask.alpha = 0.0;
    self.gusing_dockpager_pagesView.transform = [self gusing_dockpager_sourceTransform];

    NSUInteger index = 0;
    for (GUsingDockPagerFolderPanelCell *cell in self.gusing_dockpager_cells) {
        CGFloat delay = 0.05 + MIN(index * 0.014, 0.12);
        [UIView animateWithDuration:0.24 delay:delay
                            options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
            cell.alpha = 1.0;
            cell.transform = CGAffineTransformIdentity;
        } completion:nil];
        index++;
    }

    [UIView animateWithDuration:0.20 delay:0
                        options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        self.gusing_dockpager_mask.alpha = 1.0;
    } completion:nil];

    [UIView animateWithDuration:0.34 delay:0
                        options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        self.gusing_dockpager_pagesView.transform = CGAffineTransformIdentity;
    } completion:nil];
}

// 网格「缩回文件夹图标」用的变换：把网格中心挪到图标中心，并按图标宽度等比缩小。
- (CGAffineTransform)gusing_dockpager_sourceTransform {
    CGRect grid = self.gusing_dockpager_pagesView.frame;
    CGRect source = self.gusing_dockpager_sourceRect;
    if (CGRectIsNull(source) || CGRectIsEmpty(source) || grid.size.width < 1.0) {
        return CGAffineTransformMakeScale(0.92, 0.92);
    }
    CGFloat scale = MAX(0.06, CGRectGetWidth(source) / CGRectGetWidth(grid));
    CGPoint gridCenter = CGPointMake(CGRectGetMidX(grid), CGRectGetMidY(grid));
    CGPoint sourceCenter = CGPointMake(CGRectGetMidX(source), CGRectGetMidY(source));
    CGAffineTransform transform = CGAffineTransformMakeTranslation(sourceCenter.x - gridCenter.x,
                                                                  sourceCenter.y - gridCenter.y);
    return CGAffineTransformScale(transform, scale, scale);
}

- (void)gusing_dockpager_buildWithTitle:(NSString *)title
                                   apps:(NSArray<NSString *> *)apps
                               iconSize:(CGSize)iconSize {
    self.backgroundColor = [UIColor clearColor];
    self.accessibilityViewIsModal = YES;
    _gusing_dockpager_cells = @[];
    _gusing_dockpager_pages = @[];
    __unused NSString *folderTitle = title.length > 0 ? title : @"文件夹";

    // 固定为原有默认网格；超过一页时仍可横向翻页。
    _gusing_dockpager_columns = 3;
    _gusing_dockpager_rows = 3;

    // 面板里的图标和原生一样大（60pt），按列宽再收一点，避免在窄屏上溢出。
    // 取图和布局都用这个尺寸，不会拿小图去撑大格子，图标不发糊。
    CGFloat gridSide = MAX(160.0, CGRectGetWidth(self.bounds) - kGUsingDockPagerGridSideMargin * 2.0);
    CGFloat cellWidth = gridSide / (CGFloat)MAX((NSUInteger)1, _gusing_dockpager_columns);
    CGFloat iconSide = MIN(kGUsingDockPagerIconMaxSide, MAX(40.0, cellWidth - 24.0));
    _gusing_dockpager_iconSide = iconSide;

    // 保留原有半透明深色蒙版外观，不再读取用户设置。
    CGFloat maskAlpha = 0.5;
    _gusing_dockpager_mask = [[UIView alloc] initWithFrame:self.bounds];
    _gusing_dockpager_mask.backgroundColor = [UIColor colorWithWhite:0.06 alpha:maskAlpha];
    _gusing_dockpager_mask.userInteractionEnabled = NO;
    _gusing_dockpager_mask.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self addSubview:_gusing_dockpager_mask];

    // 点空白处收起（图标在更上层，不会误触）。
    _gusing_dockpager_dismissControl = [[UIControl alloc] initWithFrame:self.bounds];
    _gusing_dockpager_dismissControl.backgroundColor = [UIColor clearColor];
    _gusing_dockpager_dismissControl.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [_gusing_dockpager_dismissControl addTarget:self action:@selector(gusing_dockpager_dismiss)
                              forControlEvents:UIControlEventTouchUpInside];
    [self addSubview:_gusing_dockpager_dismissControl];

    _gusing_dockpager_pagesView = [[UIScrollView alloc] initWithFrame:CGRectZero];
    _gusing_dockpager_pagesView.pagingEnabled = YES;
    _gusing_dockpager_pagesView.showsHorizontalScrollIndicator = NO;
    _gusing_dockpager_pagesView.showsVerticalScrollIndicator = NO;
    _gusing_dockpager_pagesView.alwaysBounceVertical = NO;
    _gusing_dockpager_pagesView.alwaysBounceHorizontal = NO;
    _gusing_dockpager_pagesView.backgroundColor = [UIColor clearColor];
    _gusing_dockpager_pagesView.delegate = self;
    [self addSubview:_gusing_dockpager_pagesView];

    _gusing_dockpager_pageControl = [[UIPageControl alloc] initWithFrame:CGRectZero];
    _gusing_dockpager_pageControl.userInteractionEnabled = NO;
    _gusing_dockpager_pageControl.pageIndicatorTintColor = [UIColor colorWithWhite:1.0 alpha:0.3];
    _gusing_dockpager_pageControl.currentPageIndicatorTintColor = [UIColor colorWithWhite:1.0 alpha:0.95];
    _gusing_dockpager_pageControl.hidden = YES;
    [self addSubview:_gusing_dockpager_pageControl];

    NSUInteger perPage = MAX((NSUInteger)1, _gusing_dockpager_columns * _gusing_dockpager_rows);
    _gusing_dockpager_pageCount = MAX((NSUInteger)1, (apps.count + perPage - 1) / perPage);

    NSMutableArray<UIView *> *pages = [NSMutableArray array];
    for (NSUInteger page = 0; page < _gusing_dockpager_pageCount; page++) {
        UIView *pageView = [[UIView alloc] initWithFrame:CGRectZero];
        pageView.backgroundColor = [UIColor clearColor];
        [_gusing_dockpager_pagesView addSubview:pageView];
        [pages addObject:pageView];
    }
    _gusing_dockpager_pages = pages;

    NSMutableArray *cells = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSMutableArray<GUsingDockPagerFolderPanelCell *> *> *byID =
        [NSMutableDictionary dictionary];
    CGSize panelIconSize = CGSizeMake(iconSide, iconSide);
    [apps enumerateObjectsUsingBlock:^(NSString *bundleID, NSUInteger index, BOOL *stop) {
        NSUInteger pageIndex = index / perPage;
        if (pageIndex >= pages.count) return;
        // 先用缓存乐观显示（有就立刻出图/出名），剩下的交给后台加载补。
        NSString *name = gusing_dockpager_cachedAppName(bundleID);
        UIImage *icon = gusing_dockpager_cachedIcon(bundleID, panelIconSize);
        GUsingDockPagerFolderPanelCell *cell =
            [GUsingDockPagerFolderPanelCell gusing_dockpager_cellWithBundleID:bundleID
                                                                     iconSize:panelIconSize
                                                                         name:name
                                                                         icon:icon];
        [cell addTarget:self action:@selector(gusing_dockpager_cellTapped:)
       forControlEvents:UIControlEventTouchUpInside];
        // 先藏起来，等展开动画里逐个冒出（避免第一帧整块闪一下）。
        cell.alpha = 0.0;
        cell.transform = CGAffineTransformMakeScale(0.55, 0.55);
        [pages[pageIndex] addSubview:cell];
        [cells addObject:cell];

        NSMutableArray *list = byID[bundleID];
        if (!list) {
            list = [NSMutableArray array];
            byID[bundleID] = list;
        }
        [list addObject:cell];
    }];
    _gusing_dockpager_cells = cells;
    _gusing_dockpager_cellsByID = byID;

    [self setNeedsLayout];
}

// 面板刚弹出来就立刻做异步加载：图标 + 名称都走后台队列，取到一条刷一条。
- (void)gusing_dockpager_startLoadingApps:(NSArray<NSString *> *)apps {
    if (apps.count == 0) return;
    __weak typeof(self) weakSelf = self;
    CGSize size = CGSizeMake(_gusing_dockpager_iconSide, _gusing_dockpager_iconSide);

    // 先用 SpringBoard 图标模型把名字补齐（桌面上的真实名字），这一步是纯内存查表。
    for (NSString *bundleID in _gusing_dockpager_cellsByID) {
        if (gusing_dockpager_cachedAppName(bundleID).length > 0) continue;
        NSString *live = gusing_dockpager_liveAppName(bundleID);
        if (live.length == 0) continue;
        for (GUsingDockPagerFolderPanelCell *cell in _gusing_dockpager_cellsByID[bundleID]) {
            [cell gusing_dockpager_applyName:live];
        }
    }

    gusing_dockpager_loadAppInfo(apps, size, ^(NSString *bundleID, UIImage *icon, NSString *name) {
        GUsingDockPagerFolderPanel *panel = weakSelf;
        if (!panel) return;
        for (GUsingDockPagerFolderPanelCell *cell in panel.gusing_dockpager_cellsByID[bundleID]) {
            if (icon) [cell gusing_dockpager_applyIcon:icon];
            if (name.length > 0 && ![name isEqualToString:bundleID]) {
                [cell gusing_dockpager_applyName:name];
            }
        }
    }, ^{
        [weakSelf gusing_dockpager_finishLoadingNames];
    });
}

- (void)gusing_dockpager_finishLoadingNames {
    if (self.gusing_dockpager_dismissing) return;
    for (NSString *bundleID in self.gusing_dockpager_cellsByID) {
        NSString *name = gusing_dockpager_cachedAppName(bundleID);
        if (name.length == 0) name = gusing_dockpager_liveAppName(bundleID);
        if (name.length == 0) continue;
        for (GUsingDockPagerFolderPanelCell *cell in self.gusing_dockpager_cellsByID[bundleID]) {
            [cell gusing_dockpager_applyName:name];
        }
    }
    [self setNeedsLayout];
}

- (void)layoutSubviews {
    [super layoutSubviews];

    CGRect bounds = self.bounds;
    CGFloat margin = kGUsingDockPagerGridSideMargin;
    CGFloat gridWidth = MAX(160.0, bounds.size.width - margin * 2.0);

    NSUInteger columns = MAX((NSUInteger)1, self.gusing_dockpager_columns);
    NSUInteger rows = MAX((NSUInteger)1, self.gusing_dockpager_rows);

    // 每一格都是正方形：3 列 × 3 行时整块内容区正好是正方形（和原生一样）。
    CGFloat cellSide = gridWidth / (CGFloat)columns;
    CGFloat topInset = MAX(self.safeAreaInsets.top, 20.0) + 10.0;
    CGFloat bottomReserve = 96.0;   // 给底部分页圆点留位置
    CGFloat usableHeight = MAX(180.0, bounds.size.height - topInset - bottomReserve);
    if (cellSide * (CGFloat)rows > usableHeight) {
        // 行数太多（比如 4 行、5 行）时整体等比缩小，不顶出屏幕。
        cellSide = usableHeight / (CGFloat)rows;
    }
    CGFloat gridSide = cellSide * (CGFloat)columns;
    CGFloat gridHeight = cellSide * (CGFloat)rows;

    CGFloat iconSide = MIN(self.gusing_dockpager_iconSide > 1.0
                               ? self.gusing_dockpager_iconSide
                               : kGUsingDockPagerIconMaxSide,
                           MAX(34.0, cellSide - 24.0));
    if (iconSide < self.gusing_dockpager_iconSide) self.gusing_dockpager_iconSide = iconSide;

    self.gusing_dockpager_mask.frame = bounds;
    self.gusing_dockpager_dismissControl.frame = bounds;

    // 固定使用原有默认位置，仍按屏幕边界校正，避免网格被裁切。
    CGFloat offset = 16.0;
    CGFloat screenHeight = CGRectGetHeight(bounds);
    CGFloat centerY = screenHeight * 0.5 * (1.0 + offset / 100.0);
    CGFloat top = centerY - gridHeight * 0.5;
    CGFloat maxTop = screenHeight - bottomReserve - gridHeight;
    if (top > maxTop) top = maxTop;
    if (top < topInset) top = topInset;
    self.gusing_dockpager_pagesView.frame =
        CGRectMake((bounds.size.width - gridSide) * 0.5, top, gridSide, gridHeight);
    self.gusing_dockpager_pagesView.contentSize =
        CGSizeMake(gridSide * (CGFloat)self.gusing_dockpager_pageCount, gridHeight);

    BOOL showsDots = self.gusing_dockpager_pageCount > 1;
    self.gusing_dockpager_pageControl.hidden = !showsDots;
    if (showsDots) {
        self.gusing_dockpager_pageControl.numberOfPages = self.gusing_dockpager_pageCount;
        self.gusing_dockpager_pageControl.frame = CGRectMake(0, bounds.size.height - 72.0,
                                                             bounds.size.width, 28.0);
    }

    [self.gusing_dockpager_pages enumerateObjectsUsingBlock:^(UIView *pageView, NSUInteger pageIndex, BOOL *stop) {
        pageView.frame = CGRectMake(gridSide * (CGFloat)pageIndex, 0, gridSide, gridHeight);
    }];

    [self.gusing_dockpager_cells enumerateObjectsUsingBlock:^(GUsingDockPagerFolderPanelCell *cell,
                                                              NSUInteger index, BOOL *stop) {
        NSUInteger perPage = columns * rows;
        NSUInteger pageIndex = perPage == 0 ? 0 : index / perPage;
        if (pageIndex >= self.gusing_dockpager_pages.count) return;
        NSUInteger slot = index % perPage;
        NSUInteger row = slot / columns;
        NSUInteger column = slot % columns;
        cell.frame = CGRectMake(column * cellSide, row * cellSide, cellSide, cellSide);
        UIView *pageView = self.gusing_dockpager_pages[pageIndex];
        if (cell.superview != pageView) [pageView addSubview:cell];
    }];
}

- (void)scrollViewDidScroll:(UIScrollView *)scrollView {
    if (self.gusing_dockpager_pageCount <= 1) return;
    CGFloat width = CGRectGetWidth(self.gusing_dockpager_pagesView.bounds);
    if (width < 1.0) return;
    NSInteger page = (NSInteger)llround(scrollView.contentOffset.x / width);
    if (page < 0) page = 0;
    if (page > (NSInteger)self.gusing_dockpager_pageCount - 1) page = (NSInteger)self.gusing_dockpager_pageCount - 1;
    self.gusing_dockpager_pageControl.currentPage = page;
}

- (void)gusing_dockpager_cellTapped:(GUsingDockPagerFolderPanelCell *)cell {
    NSString *bundleID = [cell.gusing_dockpager_bundleID copy];
    gusing_dockpager_log(@"[DockPager] 文件夹内点击 %@", bundleID);
    [self gusing_dockpager_dismissThen:^{
        gusing_dockpager_launch(bundleID);
    }];
}

- (void)gusing_dockpager_dismiss {
    [self gusing_dockpager_dismissThen:nil];
}

- (void)gusing_dockpager_dismissThen:(void (^)(void))completion {
    if (self.gusing_dockpager_dismissing) return;
    self.gusing_dockpager_dismissing = YES;

    // 原生关闭：蒙版先快速淡掉，网格收回到文件夹图标的位置，然后移除。
    [UIView animateWithDuration:0.18 delay:0
                        options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        self.gusing_dockpager_mask.alpha = 0.0;
        self.gusing_dockpager_pageControl.alpha = 0.0;
    } completion:nil];

    [UIView animateWithDuration:0.26 delay:0.02
                        options:UIViewAnimationOptionCurveEaseIn | UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        self.gusing_dockpager_pagesView.transform = [self gusing_dockpager_sourceTransform];
        self.gusing_dockpager_pagesView.alpha = 0.0;
    } completion:^(BOOL finished) {
        [self removeFromSuperview];
        if (completion) completion();
    }];
}

@end
