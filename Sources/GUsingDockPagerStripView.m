#import "GUsingDockPagerStripView.h"
#import "GUsingDockPagerIconTile.h"
#import "GUsingDockPagerFolderTile.h"
#import "GUsingDockPagerFolderPanel.h"
#import "GUsingDockPagerIconProvider.h"
#import "GUsingDockPagerFolders.h"
#import "GUsingDockPagerLog.h"
#import <objc/message.h>

// 长按拿起后，手指往上离开 Dock 这个距离，就算「拖出去移出」。
// 取 26pt：比换位时手抖的幅度大很多，又不需要真的拖到桌面上去。
static const CGFloat kGUsingDockPagerRemoveZone = 26.0;
// 拿起时图标放大一点，跟原生「拎起来」的观感一致。
static const CGFloat kGUsingDockPagerLiftScale = 1.14;

// 单行连续滚动：所有图标排在一条内容轨道上，松手后按惯性自然停下，
// 不做整页吸附。位置圆点退化为「当前是第几屏」的近似提示。

// UIScrollView 的默认实现：手指落在 UIControl 上时 touchesShouldCancelInContentView:
// 返回 NO，于是「按住图标再拖」根本不会启动滚动——表现就是“滑不动”。
// 我们的图标本来就是 UIControl，必须显式返回 YES，让滚动优先；
// 滚动一开始系统会给图标发 touchesCancelled，UIControl 自动取消跟踪，不会误开 App。
@interface GUsingDockPagerScrollView : UIScrollView
@end

@implementation GUsingDockPagerScrollView

- (BOOL)touchesShouldCancelInContentView:(UIView *)view {
    return YES;
}

@end

@interface GUsingDockPagerStripView () <UIScrollViewDelegate, UIDropInteractionDelegate>
@property (nonatomic, strong) UIScrollView *gusing_dockpager_scrollView;
@property (nonatomic, strong) UIView *gusing_dockpager_contentView;
@property (nonatomic, strong) UIPageControl *gusing_dockpager_pageControl;
@property (nonatomic, strong) NSMutableArray<UIControl *> *gusing_dockpager_tiles;
@property (nonatomic, copy) NSArray<NSDictionary *> *gusing_dockpager_items;
@property (nonatomic, assign) NSUInteger gusing_dockpager_perPage;
@property (nonatomic, assign) CGSize gusing_dockpager_iconSize;
@property (nonatomic, assign) CGFloat gusing_dockpager_step;
@property (nonatomic, assign) BOOL gusing_dockpager_showsPageDots;
@property (nonatomic, assign) GUsingDockPagerEffect gusing_dockpager_effect;
@property (nonatomic, assign) CGFloat gusing_dockpager_effectAngle;
@property (nonatomic, copy) NSString *gusing_dockpager_appliedKey;
@property (nonatomic, assign) CGFloat gusing_dockpager_leadingMargin;
@property (nonatomic, copy) GUsingDockPagerDropHandler gusing_dockpager_dropHandler;
@property (nonatomic, copy) GUsingDockPagerRemoveHandler gusing_dockpager_removeHandler;
@property (nonatomic, copy) GUsingDockPagerReorderHandler gusing_dockpager_reorderHandler;
@property (nonatomic, copy) GUsingDockPagerDraggedIconProvider gusing_dockpager_draggedIconProvider;
// 「一屏图标」所占的那段矩形（strip / 滚动视图坐标，x 从 0 起）。
// 图标只有落在这段里才算当前这一屏的，落在外面的按覆盖率淡掉。
@property (nonatomic, assign) CGRect gusing_dockpager_pageWindow;
// 覆盖率低于这个值就完全不等同于「在这一屏里」→ 直接不画。
// 值由布局算出来：静止在页首时相邻页图标正好露出的那一点点，一定要被吃掉。
@property (nonatomic, assign) CGFloat gusing_dockpager_hiddenCoverage;

// ---- 拖拽换位 / 拖出移出 ----
@property (nonatomic, strong) UILongPressGestureRecognizer *gusing_dockpager_dragPress;
@property (nonatomic, assign) BOOL gusing_dockpager_dragActive;    // 正拎着一个图标
@property (nonatomic, assign) BOOL gusing_dockpager_dragRemoving;  // 手指已经在「移出区」里
@property (nonatomic, assign) NSInteger gusing_dockpager_dragSource;  // 拎起来的那个在 tiles 里的下标
@property (nonatomic, assign) NSInteger gusing_dockpager_dragTarget;  // 松手后落到第几格
@property (nonatomic, assign) CGPoint gusing_dockpager_dragTouch;     // 最近一次手指位置（strip 坐标）
@property (nonatomic, assign) CGPoint gusing_dockpager_dragOffset;    // 手指落点到图标中心的偏移（拿起时不跳）
@property (nonatomic, assign) CGFloat gusing_dockpager_tileCenterY;   // 图标行的中心 y
@property (nonatomic, assign) BOOL gusing_dockpager_pendingOffsetValid;  // 重建后要还原的滚动位置
@property (nonatomic, assign) CGFloat gusing_dockpager_pendingOffsetX;
@property (nonatomic, strong) NSTimer *gusing_dockpager_edgeTimer;    // 拖到边缘时自动滚动
@property (nonatomic, strong) UILabel *gusing_dockpager_dragHint;     // 「松手移出 Dock」
- (CGFloat)gusing_dockpager_visibilityForTile:(UIControl *)tile offsetX:(CGFloat)offsetX;
@end

@implementation GUsingDockPagerStripView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.clipsToBounds = YES;
        self.gusing_dockpager_perPage = 4;
        self.gusing_dockpager_iconSize = CGSizeMake(60, 60);
        self.gusing_dockpager_step = 87;
        self.gusing_dockpager_effect = GUsingDockPagerEffectFlat;
        self.gusing_dockpager_effectAngle = 52.0;
        _gusing_dockpager_tiles = [NSMutableArray array];

        _gusing_dockpager_scrollView = [[GUsingDockPagerScrollView alloc] initWithFrame:self.bounds];
        _gusing_dockpager_scrollView.pagingEnabled = NO;
        _gusing_dockpager_scrollView.decelerationRate = UIScrollViewDecelerationRateNormal;
        _gusing_dockpager_scrollView.showsHorizontalScrollIndicator = NO;
        _gusing_dockpager_scrollView.showsVerticalScrollIndicator = NO;
        _gusing_dockpager_scrollView.alwaysBounceVertical = NO;
        _gusing_dockpager_scrollView.backgroundColor = [UIColor clearColor];
        _gusing_dockpager_scrollView.delegate = self;
        // 立即把按下事件交给图标，点按不再有 150ms 的拖动等待；
        // 拖动时由 canCancelContentTouches 取消网点，再加上图标自身的 12pt 位移容差，
        // 不会出现「滑一下就把 App 点开」。
        _gusing_dockpager_scrollView.delaysContentTouches = NO;
        _gusing_dockpager_scrollView.canCancelContentTouches = YES;
        _gusing_dockpager_scrollView.directionalLockEnabled = YES;
        [self addSubview:_gusing_dockpager_scrollView];

        _gusing_dockpager_contentView = [[UIView alloc] initWithFrame:CGRectZero];
        _gusing_dockpager_contentView.backgroundColor = [UIColor clearColor];
        [_gusing_dockpager_scrollView addSubview:_gusing_dockpager_contentView];

        _gusing_dockpager_pageControl = [[UIPageControl alloc] initWithFrame:CGRectZero];
        _gusing_dockpager_pageControl.userInteractionEnabled = NO;
        _gusing_dockpager_pageControl.pageIndicatorTintColor = [UIColor colorWithWhite:1.0 alpha:0.3];
        _gusing_dockpager_pageControl.currentPageIndicatorTintColor = [UIColor colorWithWhite:1.0 alpha:0.9];
        _gusing_dockpager_pageControl.hidden = YES;
        [self addSubview:_gusing_dockpager_pageControl];

        // 接收从桌面拖来的图标。用公开的 UIDropInteraction，
        // 只读取拖拽项里的 SBIcon 对象，不调任何「打开/修改布局」的私有接口。
        UIDropInteraction *drop = [[UIDropInteraction alloc] initWithDelegate:self];
        [self addInteraction:drop];

        // 长按图标 → 像原生一样把它「拎起来」，然后：
        //   · 左右拖       = 换位置（其它图标跟着让开，松手就落位）
        //   · 往上拖出 Dock = 从 Dock 移出（图标回到桌面原位）
        // 拖动本身由这里统一接管，不再走「长按弹确认框」那套。
        UILongPressGestureRecognizer *dragPress =
            [[UILongPressGestureRecognizer alloc] initWithTarget:self
                                                          action:@selector(gusing_dockpager_handleDragPress:)];
        // 0.3 秒必须比系统「长按桌面进编辑」更早触发：谁先满足条件谁拿走这一下触摸。
        // 系统要 0.5 秒左右，我们抢在前面，才不会被它抢成「进入抖动模式」。
        dragPress.minimumPressDuration = 0.3;
        dragPress.allowableMovement = 12.0;
        // 拿起后把这一下触摸从图标上掐掉，抬手不会误开 App。
        dragPress.cancelsTouchesInView = YES;
        [self addGestureRecognizer:dragPress];
        _gusing_dockpager_dragPress = dragPress;

    }
    return self;
}

- (void)gusing_dockpager_setDropHandler:(GUsingDockPagerDropHandler)handler {
    self.gusing_dockpager_dropHandler = handler;
}

- (void)gusing_dockpager_setRemoveHandler:(GUsingDockPagerRemoveHandler)handler {
    self.gusing_dockpager_removeHandler = handler;
}

- (void)gusing_dockpager_setReorderHandler:(GUsingDockPagerReorderHandler)handler {
    self.gusing_dockpager_reorderHandler = handler;
}

- (void)gusing_dockpager_setDraggedIconProvider:(GUsingDockPagerDraggedIconProvider)provider {
    self.gusing_dockpager_draggedIconProvider = provider;
}

// 一个条目都没有的时候整层透明：不做 hitTest，点按直接落到下面的原生 Dock。
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.gusing_dockpager_passthrough) return nil;
    return [super hitTest:point withEvent:event];
}

- (void)setGusing_dockpager_passthrough:(BOOL)passthrough {
    _gusing_dockpager_passthrough = passthrough;
    self.gusing_dockpager_scrollView.userInteractionEnabled = !passthrough;
    if (passthrough) self.gusing_dockpager_pageControl.hidden = YES;
}

#pragma mark - 长按拿起 / 拖动换位 / 拖出移出

// 长按命中 Dock 图标时，把上层（Dock 容器 / 桌面控制器 / 窗口）上的长按手势临时停掉。
// 这些手势属于 SpringBoard 的「长按桌面进编辑」，和我们的长按是同一个触摸：
// 不停掉的话，图标刚被拎起来桌面就进入抖动模式，图标左上角全冒出「−」，
// 抬手指还会命中桌面图标的删除按钮。
// 停 2 秒后无条件恢复，绝不会让「长按进编辑」永久失效。
static void gusing_dockpager_suspendEditingGestures(UIView *view,
                                                    UIGestureRecognizer *ours) {
    NSMutableArray<UIGestureRecognizer *> *suspended = [NSMutableArray array];
    UIView *current = view.superview;
    NSUInteger depth = 0;
    while (current && depth < 8) {
        for (UIGestureRecognizer *candidate in [current.gestureRecognizers copy]) {
            if (candidate == ours) continue;
            if (![candidate isKindOfClass:[UILongPressGestureRecognizer class]]) continue;
            if (!candidate.enabled) continue;
            UIGestureRecognizerState state = candidate.state;
            if (state != UIGestureRecognizerStatePossible
                && state != UIGestureRecognizerStateBegan) continue;
            candidate.enabled = NO;
            [suspended addObject:candidate];
        }
        current = current.superview;
        depth++;
    }
    if (suspended.count == 0) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        for (UIGestureRecognizer *candidate in suspended) candidate.enabled = YES;
    });
}

// 手指底下（或离得最近）的是第几个格子。用中心点距离算，不看 frame：
// 带 3D 变换时 frame 是外接矩形，会误判。
- (NSInteger)gusing_dockpager_tileIndexAtStripPoint:(CGPoint)point {
    if (self.gusing_dockpager_tiles.count == 0) return -1;
    CGPoint inContent = [self.gusing_dockpager_contentView convertPoint:point fromView:self];
    CGFloat best = CGFLOAT_MAX;
    NSInteger hit = -1;
    for (NSUInteger index = 0; index < self.gusing_dockpager_tiles.count; index++) {
        UIControl *tile = self.gusing_dockpager_tiles[index];
        CGFloat dx = tile.center.x - inContent.x;
        CGFloat dy = tile.center.y - inContent.y;
        CGFloat distance = sqrt(dx * dx + dy * dy);
        if (distance < best) { best = distance; hit = (NSInteger)index; }
    }
    if (hit < 0) return -1;
    if (best > self.gusing_dockpager_iconSize.width * 0.8) return -1;
    if ((NSUInteger)hit >= self.gusing_dockpager_items.count) return -1;
    return hit;
}

- (void)gusing_dockpager_handleDragPress:(UILongPressGestureRecognizer *)gesture {
    CGPoint point = [gesture locationInView:self];
    switch (gesture.state) {
        case UIGestureRecognizerStateBegan:
            [self gusing_dockpager_beginDragAtPoint:point];
            break;
        case UIGestureRecognizerStateChanged:
            if (self.gusing_dockpager_dragActive) [self gusing_dockpager_updateDragAtPoint:point];
            break;
        case UIGestureRecognizerStateEnded:
            if (self.gusing_dockpager_dragActive) [self gusing_dockpager_finishDragAtPoint:point];
            break;
        default:
            if (self.gusing_dockpager_dragActive) [self gusing_dockpager_cancelDrag];
            break;
    }
}

- (void)gusing_dockpager_beginDragAtPoint:(CGPoint)point {
    if (self.gusing_dockpager_passthrough) return;

    NSInteger hit = [self gusing_dockpager_tileIndexAtStripPoint:point];
    if (hit < 0) return;

    // 先把 SpringBoard 的长按编辑手势掐掉，再拎图标。
    gusing_dockpager_suspendEditingGestures(self, self.gusing_dockpager_dragPress);

    self.gusing_dockpager_dragActive = YES;
    self.gusing_dockpager_dragRemoving = NO;
    self.gusing_dockpager_dragSource = hit;
    self.gusing_dockpager_dragTarget = hit;
    self.gusing_dockpager_dragTouch = point;

    // 拖的时候不许滚动：否则一抬手整条 Dock 会先滑一段。
    self.gusing_dockpager_scrollView.scrollEnabled = NO;
    self.gusing_dockpager_scrollView.panGestureRecognizer.enabled = NO;

    UIControl *tile = self.gusing_dockpager_tiles[(NSUInteger)hit];
    [self.gusing_dockpager_contentView bringSubviewToFront:tile];
    tile.alpha = 1.0;
    // 从手指落点到图标中心的那一点偏移要记住，否则一拿起图标就「跳到手指正中」。
    CGPoint inContent = [self.gusing_dockpager_contentView convertPoint:point fromView:self];
    self.gusing_dockpager_dragOffset = CGPointMake(tile.center.x - inContent.x,
                                                   tile.center.y - inContent.y);
    if (self.gusing_dockpager_effect == GUsingDockPagerEffectFlat) {
        [UIView animateWithDuration:0.15
                              delay:0
                            options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction
                         animations:^{
            tile.transform = CGAffineTransformMakeScale(kGUsingDockPagerLiftScale, kGUsingDockPagerLiftScale);
        } completion:nil];
    }

    UIImpactFeedbackGenerator *feedback =
        [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
    [feedback impactOccurred];

    [self gusing_dockpager_updateDragAtPoint:point];
}

- (void)gusing_dockpager_updateDragAtPoint:(CGPoint)point {
    if (!self.gusing_dockpager_dragActive) return;
    self.gusing_dockpager_dragTouch = point;

    NSInteger source = self.gusing_dockpager_dragSource;
    if (source < 0 || (NSUInteger)source >= self.gusing_dockpager_tiles.count) return;

    // 1) 被拎起来的那个图标跟着手指走（content 坐标，滚动被锁住，所以两者只差一个固定偏移）。
    CGPoint inContent = [self.gusing_dockpager_contentView convertPoint:point fromView:self];
    CGPoint tileCenter = CGPointMake(inContent.x + self.gusing_dockpager_dragOffset.x,
                                     inContent.y + self.gusing_dockpager_dragOffset.y);
    UIControl *tile = self.gusing_dockpager_tiles[(NSUInteger)source];
    tile.center = tileCenter;

    // 2) 算它该落到第几格：按「图标中心」对应的格位四舍五入。
    NSUInteger count = self.gusing_dockpager_tiles.count;
    CGFloat step = MAX(1.0, self.gusing_dockpager_step);
    CGFloat startX = self.gusing_dockpager_leadingMargin;
    CGFloat iconWidth = self.gusing_dockpager_iconSize.width;
    NSInteger target = (NSInteger)llround((tileCenter.x - startX - iconWidth * 0.5) / step);
    if (target < 0) target = 0;
    if (target > (NSInteger)count - 1) target = (NSInteger)count - 1;

    // 3) 手指跑到 Dock 上方 → 进「移出区」。
    BOOL removing = (point.y < -kGUsingDockPagerRemoveZone);

    BOOL changed = (target != self.gusing_dockpager_dragTarget) || (removing != self.gusing_dockpager_dragRemoving);
    self.gusing_dockpager_dragTarget = target;
    if (removing != self.gusing_dockpager_dragRemoving) {
        self.gusing_dockpager_dragRemoving = removing;
        // 移出区的判定只有两档，变一次给一次轻反馈。
        UISelectionFeedbackGenerator *feedback = [[UISelectionFeedbackGenerator alloc] init];
        [feedback selectionChanged];
    }

    if (changed) [self gusing_dockpager_animateTilesForDrag];
    [self gusing_dockpager_updateDragHint];
    [self gusing_dockpager_updateDragClipping];
    [self gusing_dockpager_maybeAutoScroll];
}

- (void)gusing_dockpager_finishDragAtPoint:(CGPoint)point {
    if (!self.gusing_dockpager_dragActive) return;

    NSInteger source = self.gusing_dockpager_dragSource;
    NSInteger target = self.gusing_dockpager_dragTarget;
    BOOL removing = (point.y < -kGUsingDockPagerRemoveZone);

    NSArray<NSDictionary *> *items = self.gusing_dockpager_items;
    NSDictionary *draggedItem = ((NSUInteger)source < items.count) ? items[(NSUInteger)source] : nil;
    NSString *identifier = [draggedItem[@"id"] isKindOfClass:[NSString class]] ? draggedItem[@"id"] : nil;
    NSString *kind = [draggedItem[@"kind"] isKindOfClass:[NSString class]] ? draggedItem[@"kind"] : @"app";

    BOOL moved = !removing && identifier.length > 0 && target != source
                 && (NSUInteger)target < self.gusing_dockpager_tiles.count;

    // 回调之前先把手势状态复位，否则重建图标时会带着「拖动中」的标记。
    [self gusing_dockpager_endDragState];

    if (removing && identifier.length > 0) {
        // 拖出 Dock：淡掉，等宿主删配置；宿主没删成功再把图标放回来。
        UIControl *tile = ((NSUInteger)source < self.gusing_dockpager_tiles.count)
                        ? self.gusing_dockpager_tiles[(NSUInteger)source] : nil;
        __weak typeof(self) weakSelf = self;
        if (tile) {
            [UIView animateWithDuration:0.15 animations:^{
                tile.alpha = 0.0;
                tile.transform = CGAffineTransformMakeScale(0.8, 0.8);
            } completion:^(BOOL finished) {
                if (tile.superview == nil) return;   // 已经被重建掉了，说明移出成功
                // 没被重建 = 宿主拒绝移出，把图标放回原位。
                [UIView animateWithDuration:0.2 animations:^{
                    tile.alpha = 1.0;
                    tile.transform = CGAffineTransformIdentity;
                }];
                [weakSelf gusing_dockpager_settleTiles];
            }];
        }
        GUsingDockPagerRemoveHandler remove = self.gusing_dockpager_removeHandler;
        gusing_dockpager_log(@"[DockPager] 拖出 Dock：%@ %@", kind, identifier);
        if (remove) remove(kind, identifier);
        return;
    }

    if (!moved) {
        [self gusing_dockpager_settleTiles];
        return;
    }

    // 换位：本地先把顺序改好（图标立刻停在手指放开处），再交给宿主写盘。
    NSMutableArray<NSDictionary *> *reordered = [items mutableCopy];
    [reordered removeObjectAtIndex:(NSUInteger)source];
    NSInteger at = MIN(MAX(target, 0), (NSInteger)reordered.count);
    [reordered insertObject:draggedItem atIndex:(NSUInteger)at];

    NSMutableArray<NSString *> *order = [NSMutableArray array];
    for (NSDictionary *entry in reordered) {
        NSString *entryID = entry[@"id"];
        if ([entryID isKindOfClass:[NSString class]] && entryID.length > 0) [order addObject:entryID];
    }

    self.gusing_dockpager_items = reordered;
    UIControl *tile = self.gusing_dockpager_tiles[(NSUInteger)source];
    [self.gusing_dockpager_tiles removeObjectAtIndex:(NSUInteger)source];
    [self.gusing_dockpager_tiles insertObject:tile atIndex:(NSUInteger)at];

    [self gusing_dockpager_settleTiles];

    GUsingDockPagerReorderHandler reorder = self.gusing_dockpager_reorderHandler;
    gusing_dockpager_log(@"[DockPager] Dock 换位：%ld → %ld", (long)source, (long)at);
    if (reorder) reorder(order);
}

- (void)gusing_dockpager_cancelDrag {
    if (!self.gusing_dockpager_dragActive) return;
    [self gusing_dockpager_endDragState];
    [self gusing_dockpager_settleTiles];
}

// 收尾：复位所有拖动期状态（手势、滚动、裁剪、提示）。
- (void)gusing_dockpager_endDragState {
    self.gusing_dockpager_dragActive = NO;
    self.gusing_dockpager_dragRemoving = NO;
    self.gusing_dockpager_dragSource = -1;
    self.gusing_dockpager_dragTarget = -1;

    self.gusing_dockpager_scrollView.panGestureRecognizer.enabled = YES;
    self.gusing_dockpager_scrollView.scrollEnabled = YES;
    [self gusing_dockpager_stopEdgeTimer];
    [self gusing_dockpager_updateDragClipping];
    [self gusing_dockpager_updateDragHint];
}

// 拖出去的时候临时关掉裁剪，图标才能跟着手指跑出 Dock 上沿；
// 一旦拖回来立刻恢复，免得相邻页的图标露到外面。
- (void)gusing_dockpager_updateDragClipping {
    BOOL clip = !(self.gusing_dockpager_dragActive && self.gusing_dockpager_dragRemoving);
    if (self.clipsToBounds != clip) self.clipsToBounds = clip;
    if (self.gusing_dockpager_scrollView.clipsToBounds != clip) {
        self.gusing_dockpager_scrollView.clipsToBounds = clip;
    }
}

- (void)gusing_dockpager_updateDragHint {
    BOOL show = self.gusing_dockpager_dragActive && self.gusing_dockpager_dragRemoving;
    if (!show) {
        if (self.gusing_dockpager_dragHint) {
            UILabel *hint = self.gusing_dockpager_dragHint;
            [UIView animateWithDuration:0.12 animations:^{ hint.alpha = 0.0; }];
        }
        return;
    }

    if (!self.gusing_dockpager_dragHint) {
        UILabel *hint = [[UILabel alloc] initWithFrame:CGRectZero];
        hint.text = @"松手移出 Dock";
        hint.font = [UIFont systemFontOfSize:11.0 weight:UIFontWeightMedium];
        hint.textColor = [UIColor whiteColor];
        hint.textAlignment = NSTextAlignmentCenter;
        hint.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.55];
        hint.layer.cornerRadius = 9.0;
        hint.layer.masksToBounds = YES;
        hint.userInteractionEnabled = NO;
        hint.alpha = 0.0;
        [self addSubview:hint];
        self.gusing_dockpager_dragHint = hint;
    }
    UILabel *hint = self.gusing_dockpager_dragHint;
    CGFloat hintWidth = 88.0;
    hint.frame = CGRectMake(floor((CGRectGetWidth(self.bounds) - hintWidth) * 0.5), 1.0, hintWidth, 18.0);
    [UIView animateWithDuration:0.12 animations:^{ hint.alpha = 1.0; }];
}

// 拎起一个图标后，其余图标要按「它最终会落在第几格」让位：
// 把被拎起来的那个从序列里摘掉，剩下的重新排，第 target 格空出来。
- (NSInteger)gusing_dockpager_slotForTileIndex:(NSUInteger)index {
    if (!self.gusing_dockpager_dragActive) return (NSInteger)index;
    NSInteger source = self.gusing_dockpager_dragSource;
    NSInteger target = self.gusing_dockpager_dragTarget;
    NSInteger i = (NSInteger)index;
    if (i == source) return -1;             // 拖动中的那个由手指定位，不参与排布
    if (target < 0) return i;
    NSInteger before = (i < source) ? i : i - 1;
    return (before >= target) ? before + 1 : before;
}

- (void)gusing_dockpager_positionTiles {
    CGFloat startX = self.gusing_dockpager_leadingMargin;
    CGFloat step = self.gusing_dockpager_step;
    CGSize iconSize = self.gusing_dockpager_iconSize;
    CGFloat centerY = self.gusing_dockpager_tileCenterY;
    [self.gusing_dockpager_tiles enumerateObjectsUsingBlock:^(UIControl *tile, NSUInteger index, BOOL *stop) {
        tile.bounds = CGRectMake(0, 0, iconSize.width, iconSize.height);
        NSInteger slot = [self gusing_dockpager_slotForTileIndex:index];
        if (slot < 0) return;
        CGFloat x = startX + (CGFloat)slot * step + iconSize.width * 0.5;
        if (fabs(tile.center.x - x) > 0.05 || fabs(tile.center.y - centerY) > 0.05) {
            tile.center = CGPointMake(x, centerY);
        }
    }];
}

- (void)gusing_dockpager_animateTilesForDrag {
    [UIView animateWithDuration:0.18
                          delay:0
                        options:UIViewAnimationOptionCurveEaseOut
                             | UIViewAnimationOptionBeginFromCurrentState
                             | UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        [self gusing_dockpager_positionTiles];
    } completion:nil];
}

// 拖动结束后让所有图标回到正常排布（拖动状态已经复位，slot 就是下标本身）。
// 注意只复位 transform，不动 alpha：相邻页那些本来就该是透明的图标，
// 一旦在这里被拉成 1，会在收尾那 0.2 秒里从 Dock 两端闪一下。
- (void)gusing_dockpager_settleTiles {
    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:0.2
                          delay:0
                        options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        for (UIControl *tile in weakSelf.gusing_dockpager_tiles) {
            if (!CGAffineTransformIsIdentity(tile.transform)) tile.transform = CGAffineTransformIdentity;
        }
        [weakSelf gusing_dockpager_positionTiles];
    } completion:^(BOOL finished) {
        [weakSelf gusing_dockpager_applyEffect];
    }];
}

// 拖到 Dock 左右边缘时自动翻页：不然想把第 1 个拖到第 6 个就没法做。
- (void)gusing_dockpager_maybeAutoScroll {
    UIScrollView *scrollView = self.gusing_dockpager_scrollView;
    if (scrollView.contentSize.width <= CGRectGetWidth(scrollView.bounds) + 0.5) return;

    CGFloat x = self.gusing_dockpager_dragTouch.x;
    CGFloat width = CGRectGetWidth(scrollView.bounds);
    CGFloat edge = 28.0;
    CGFloat direction = 0.0;
    if (x < edge) direction = -1.0;
    else if (x > width - edge) direction = 1.0;

    if (direction == 0.0) {
        [self gusing_dockpager_stopEdgeTimer];
        return;
    }
    if (self.gusing_dockpager_edgeTimer) return;

    __weak typeof(self) weakSelf = self;
    self.gusing_dockpager_edgeTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 / 60.0
                                                                     repeats:YES
                                                                       block:^(NSTimer *timer) {
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.gusing_dockpager_dragActive) {
            [timer invalidate];
            return;
        }
        UIScrollView *scroll = strongSelf.gusing_dockpager_scrollView;
        CGFloat maxOffset = MAX(0.0, scroll.contentSize.width - CGRectGetWidth(scroll.bounds));
        CGFloat next = scroll.contentOffset.x + direction * 7.0;
        if (next < 0.0) next = 0.0;
        if (next > maxOffset) next = maxOffset;
        if (fabs(next - scroll.contentOffset.x) < 0.5) {
            [strongSelf gusing_dockpager_stopEdgeTimer];
            return;
        }
        scroll.contentOffset = CGPointMake(next, 0.0);
        [strongSelf gusing_dockpager_updateDragAtPoint:strongSelf.gusing_dockpager_dragTouch];
    }];
}

- (void)gusing_dockpager_stopEdgeTimer {
    if (!self.gusing_dockpager_edgeTimer) return;
    [self.gusing_dockpager_edgeTimer invalidate];
    self.gusing_dockpager_edgeTimer = nil;
}

#pragma mark - 拖入

// 拖拽项里带的通常是 SBIcon；个别版本给的是 SBIconView，退回取它的 -icon。
static id gusing_dockpager_iconFromDragItem(UIDragItem *item) {
    id object = item.localObject;
    if (!object) return nil;

    Class iconClass = NSClassFromString(@"SBIcon");
    if (iconClass && [object isKindOfClass:iconClass]) return object;

    SEL iconSelector = NSSelectorFromString(@"icon");
    if ([object respondsToSelector:iconSelector]) {
        id icon = ((id (*)(id, SEL))objc_msgSend)(object, iconSelector);
        if (iconClass && [icon isKindOfClass:iconClass]) return icon;
    }
    return nil;
}

static BOOL gusing_dockpager_isFolderIconObject(id icon) {
    if (!icon) return NO;
    Class folderIconClass = NSClassFromString(@"SBFolderIcon");
    if (folderIconClass && [icon isKindOfClass:folderIconClass]) return YES;
    return [NSStringFromClass([icon class]) containsString:@"FolderIcon"];
}

static NSString *gusing_dockpager_stringValue(id object, NSString *selectorName) {
    if (!object) return nil;
    SEL sel = NSSelectorFromString(selectorName);
    if (![object respondsToSelector:sel]) return nil;
    id value = ((id (*)(id, SEL))objc_msgSend)(object, sel);
    return [value isKindOfClass:[NSString class]] ? value : nil;
}

- (id)gusing_dockpager_iconFromSession:(id<UIDropSession>)session {
    for (UIDragItem *item in session.items) {
        id icon = gusing_dockpager_iconFromDragItem(item);
        if (icon) return icon;
    }
    // 拖拽项里没有 SBIcon（不同系统版本给的东西不一样）：
    // 问宿主「刚刚被拖起来的是哪个图标」，这条兜底是拖入能不能成功的关键。
    GUsingDockPagerDraggedIconProvider provider = self.gusing_dockpager_draggedIconProvider;
    return provider ? provider() : nil;
}

- (BOOL)dropInteraction:(UIDropInteraction *)interaction canHandleSession:(id<UIDropSession>)session {
    if (!self.gusing_dockpager_dropHandler) return NO;
    return [self gusing_dockpager_iconFromSession:session] != nil;
}

- (UIDropProposal *)dropInteraction:(UIDropInteraction *)interaction sessionDidUpdate:(id<UIDropSession>)session {
    return [[UIDropProposal alloc] initWithDropOperation:UIDropOperationCopy];
}

- (void)dropInteraction:(UIDropInteraction *)interaction performDrop:(id<UIDropSession>)session {
    id icon = [self gusing_dockpager_iconFromSession:session];
    if (!icon) return;

    NSString *name = gusing_dockpager_stringValue(icon, @"displayName");
    GUsingDockPagerDropHandler handler = self.gusing_dockpager_dropHandler;

    if (gusing_dockpager_isFolderIconObject(icon)) {
        // 用文件夹自己的 uniqueIdentifier 当 id。桌面上可以有多个都叫「文件夹」的文件夹，
        // 以前拿显示名当 id，拖 A 会在 Dock 里显示成 B（内容是后者，甚至被判成「已存在」）。
        NSString *folderID = gusing_dockpager_folderIdentityForIcon(icon);
        if (folderID.length == 0) folderID = name;
        if (folderID.length == 0) return;
        gusing_dockpager_log(@"[DockPager] 拖入文件夹「%@」id=%@", name, folderID);
        if (handler) handler(@"folder", folderID, name.length > 0 ? name : folderID);
        return;
    }

    NSString *bundleID = gusing_dockpager_stringValue(icon, @"applicationBundleIdentifier");
    if (bundleID.length == 0) bundleID = gusing_dockpager_stringValue(icon, @"leafIdentifier");
    if (bundleID.length == 0) return;

    gusing_dockpager_log(@"[DockPager] 拖入应用 %@", bundleID);
    if (handler) handler(@"app", bundleID, name ?: bundleID);
}

- (void)gusing_dockpager_updateWithItems:(NSArray<NSDictionary *> *)items
                                 perPage:(NSUInteger)perPage
                                iconSize:(CGSize)iconSize
                                    step:(CGFloat)step
                                showDots:(BOOL)showDots
                                  effect:(GUsingDockPagerEffect)effect
                             effectAngle:(CGFloat)effectAngle {
    NSUInteger safePerPage = perPage > 0 ? perPage : 4;
    CGSize safeSize = (iconSize.width > 1.0 && iconSize.height > 1.0) ? iconSize : CGSizeMake(60, 60);
    CGFloat safeStep = step > safeSize.width ? step : safeSize.width * 1.16;
    CGFloat safeAngle = (effectAngle >= 10.0 && effectAngle <= 85.0) ? effectAngle : 52.0;

    NSMutableArray<NSString *> *signatures = [NSMutableArray array];
    for (NSDictionary *item in items) {
        NSString *kind = item[@"kind"] ?: @"app";
        NSString *identifier = item[@"id"] ?: @"";
        NSArray *apps = item[@"apps"];
        // 文件夹要带上成员，否则「换了个 App 但数量没变」不会触发重建。
        [signatures addObject:[NSString stringWithFormat:@"%@:%@[%@]", kind, identifier,
                               [apps componentsJoinedByString:@","]]];
    }
    NSString *key = [NSString stringWithFormat:@"%@|%lu|%.1fx%.1f|%.1f|%lu|%.1f",
                     [signatures componentsJoinedByString:@","], (unsigned long)safePerPage,
                     safeSize.width, safeSize.height, safeStep, (unsigned long)effect, safeAngle];

    self.gusing_dockpager_items = items ?: @[];
    self.gusing_dockpager_perPage = safePerPage;
    self.gusing_dockpager_iconSize = safeSize;
    self.gusing_dockpager_step = safeStep;
    self.gusing_dockpager_showsPageDots = showDots;
    self.gusing_dockpager_effect = effect;
    self.gusing_dockpager_effectAngle = safeAngle;

    if (![key isEqualToString:self.gusing_dockpager_appliedKey ?: @""]) {
        self.gusing_dockpager_appliedKey = key;
        [self gusing_dockpager_rebuildTiles];
    }
    [self setNeedsLayout];
}

- (void)gusing_dockpager_rebuildTiles {
    // 换位、增删都会走到重建：把当前滚动位置记下来，建完再还原，
    // 否则「在第 3 屏换了个位置，整条 Dock 跳回第 1 屏」。
    CGFloat offsetX = self.gusing_dockpager_scrollView.contentOffset.x;
    self.gusing_dockpager_pendingOffsetX = offsetX;
    self.gusing_dockpager_pendingOffsetValid = (offsetX > 0.5);

    if (self.gusing_dockpager_dragActive) [self gusing_dockpager_endDragState];
    for (UIControl *tile in self.gusing_dockpager_tiles) [tile removeFromSuperview];
    [self.gusing_dockpager_tiles removeAllObjects];

    for (NSDictionary *item in self.gusing_dockpager_items) {
        NSString *kind = item[@"kind"] ?: @"app";
        UIControl *tile = nil;

        if ([kind isEqualToString:@"folder"]) {
            GUsingDockPagerFolderTile *folderTile =
                [GUsingDockPagerFolderTile gusing_dockpager_tileWithItem:item
                                                                 iconSize:self.gusing_dockpager_iconSize];
            [folderTile addTarget:self action:@selector(gusing_dockpager_folderTapped:)
                  forControlEvents:UIControlEventTouchUpInside];
            tile = folderTile;
        } else {
            GUsingDockPagerIconTile *appTile =
                [GUsingDockPagerIconTile gusing_dockpager_tileWithBundleID:item[@"id"]
                                                                  iconSize:self.gusing_dockpager_iconSize];
            [appTile addTarget:self action:@selector(gusing_dockpager_tileTapped:)
               forControlEvents:UIControlEventTouchUpInside];
            tile = appTile;
        }

        if (!tile) continue;
        [self.gusing_dockpager_contentView addSubview:tile];
        [self.gusing_dockpager_tiles addObject:tile];
    }

    self.gusing_dockpager_pageControl.currentPage = 0;
    [self setNeedsLayout];
}

// 点按的轻微回弹。3D 效果下千万不能写 view.transform——那会把 layer.transform
// 整个覆盖成 2D 缩放，图标当场「塌」回平面；这里改成在现有 3D 变换上叠一个缩放动画。
- (void)gusing_dockpager_bounceTile:(UIControl *)tile {
    if (self.gusing_dockpager_effect == GUsingDockPagerEffectFlat) {
        [UIView animateWithDuration:0.1 animations:^{
            tile.transform = CGAffineTransformMakeScale(0.9, 0.9);
        } completion:^(BOOL finished) {
            [UIView animateWithDuration:0.16 animations:^{
                tile.transform = CGAffineTransformIdentity;
            }];
        }];
        return;
    }

    CATransform3D base = tile.layer.transform;
    CABasicAnimation *pop = [CABasicAnimation animationWithKeyPath:@"transform"];
    pop.fromValue = [NSValue valueWithCATransform3D:CATransform3DScale(base, 0.92, 0.92, 1.0)];
    pop.toValue = [NSValue valueWithCATransform3D:base];
    pop.duration = 0.2;
    pop.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
    [tile.layer addAnimation:pop forKey:@"gusing_dockpager_pop"];
}

- (void)gusing_dockpager_tileTapped:(GUsingDockPagerIconTile *)tile {
    // 已经进入拖动 / 惯性阶段就不再算点击（手指抬起时的那一次回调会晚到）。
    if (self.gusing_dockpager_scrollView.isDragging
        || self.gusing_dockpager_scrollView.isDecelerating
        || tile.gusing_dockpager_dragCancelled) return;

    NSString *bundleID = tile.gusing_dockpager_bundleID;
    [self gusing_dockpager_bounceTile:tile];
    gusing_dockpager_log(@"[DockPager] 点击图标 %@", bundleID);
    gusing_dockpager_launch(bundleID);
}

- (void)gusing_dockpager_folderTapped:(GUsingDockPagerFolderTile *)tile {
    if (self.gusing_dockpager_scrollView.isDragging
        || self.gusing_dockpager_scrollView.isDecelerating
        || tile.gusing_dockpager_dragCancelled) return;

    // 先记下图标现在的位置（window 坐标），面板要按这个位置展开、关闭时收回来。
    UIWindow *window = self.window;
    CGRect fromRect = window ? [tile convertRect:tile.bounds toView:window] : CGRectNull;

    [self gusing_dockpager_bounceTile:tile];

    NSArray<NSString *> *apps = tile.gusing_dockpager_apps;
    NSString *name = tile.gusing_dockpager_folderName;
    gusing_dockpager_log(@"[DockPager] 点击文件夹 %@（%lu 个 App）", name, (unsigned long)apps.count);

    if (!window) {
        gusing_dockpager_log(@"[DockPager] 找不到窗口，文件夹面板未弹出");
        return;
    }
    [GUsingDockPagerFolderPanel gusing_dockpager_presentInView:window
                                                          title:name
                                                           apps:apps
                                                       iconSize:self.gusing_dockpager_iconSize
                                                       fromRect:fromRect];
}

// 把所有图标摆到一个水平圆柱面上，而不是各自在屏幕平面里乱转：
//   dx      = 图标中心到可视中心的横向距离（当成圆柱上的弧长）
//   R       = half / maxAngle（最外侧刚好转到设置里的最大角度）
//   θ       = dx / R
//   屏幕 x  = R * sin(θ)        —— 越靠边越向中间收，弧面感来自这里
//   深度 z  = R * (cos(θ) - 1)  —— 负值，越靠边越往里推，配合 m34 自然变小
// 最后 rotateY(θ)：右侧图标的右边缘向后、左侧的左边缘向后，两边一起「转过去」，
// 这才是视频里那种整体弯起来的效果（以前用 rotateZ 是在屏幕里原地打转，很丑）。
- (void)gusing_dockpager_applyEffect {
    // 拖动中不动特效：被拎起来的那个要保持在手指下，位置由拖动逻辑负责，
    // 这里一旦重算就会把它拽回格子里，也会把放大/淡出覆盖掉。
    if (self.gusing_dockpager_dragActive) return;

    NSArray<UIControl *> *tiles = self.gusing_dockpager_tiles;
    if (tiles.count == 0) return;

    CGFloat offsetX = self.gusing_dockpager_scrollView.contentOffset.x;

    if (self.gusing_dockpager_effect == GUsingDockPagerEffectFlat) {
        for (UIControl *tile in tiles) {
            if (!CATransform3DIsIdentity(tile.layer.transform)) {
                tile.layer.transform = CATransform3DIdentity;
            }
            if (tile.layer.zPosition != 0.0) tile.layer.zPosition = 0.0;
            // 平面模式没有弧面帮我们收边，只能按「属于这一屏的程度」自己淡：
            // 静止在页首时相邻页那半个图标会被判成 0 → 不画；拖动时平滑淡入。
            CGFloat visibility = [self gusing_dockpager_visibilityForTile:tile offsetX:offsetX];
            if (fabs(tile.alpha - visibility) > 0.01) tile.alpha = visibility;
            BOOL interactive = (visibility > 0.5);
            if (tile.userInteractionEnabled != interactive) tile.userInteractionEnabled = interactive;
        }
        return;
    }

    UIScrollView *scrollView = self.gusing_dockpager_scrollView;
    // 用滚动视图自己的宽度：滚动时它只占一屏图标那段，中心点必须按它算，
    // 否则弧面会以整条 Dock（含两侧留白）为对称轴，图标会歪向一边。
    CGFloat width = CGRectGetWidth(scrollView.bounds);
    if (width < 1.0) return;

    CGFloat centerX = scrollView.contentOffset.x + width * 0.5;
    CGFloat half = MAX(120.0, width * 0.5);
    CGFloat maxAngle = self.gusing_dockpager_effectAngle * M_PI / 180.0;
    if (maxAngle < 0.05) maxAngle = 0.05;
    CGFloat radius = half / maxAngle;
    // 透视距离跟着半径走：半径小（角度大）时透视更猛，图标收得更快，弧面更明显。
    CGFloat perspective = MAX(760.0, radius * 3.6);
    CGFloat angleLimit = 82.0 * M_PI / 180.0;

    BOOL drum = (self.gusing_dockpager_effect == GUsingDockPagerEffectDrum);

    for (UIControl *tile in tiles) {
        CGFloat dx = tile.center.x - centerX;
        CGFloat t = dx / half;
        if (t > 1.0) t = 1.0;
        if (t < -1.0) t = -1.0;

        // 滚筒只显示「正对观众」的前弧，越过屏幕边缘的图标直接不画：
        // 那些是上一屏的末一个 / 下一屏的头一个，被弧面向中间一收就露在 Dock 两端，
        // 变成一条竖着的窄缝，看着像是多出来半截图标。
        CGFloat edge = fabs(dx) / half;
        CGFloat visible = 1.0;
        if (drum) {
            if (edge >= 0.985) visible = 0.0;
            else if (edge > 0.88) visible = (0.985 - edge) / 0.105;
        }

        CGFloat theta = dx / radius;
        if (theta > angleLimit) theta = angleLimit;
        if (theta < -angleLimit) theta = -angleLimit;

        CGFloat shiftX = 0.0;
        CGFloat shiftZ = 0.0;

        if (drum) {
            shiftX = radius * sin(theta) - dx;          // 向中间收，形成弧面
            shiftZ = radius * (cos(theta) - 1.0);       // 往后推，越靠边越远
        } else {
            // 立体（CoverFlow）：只让图标转身，不做水平收敛，深度也浅一点。
            shiftX = 0.0;
            shiftZ = -fabs(sin(theta)) * self.gusing_dockpager_iconSize.width * 0.5;
        }

        CATransform3D projection = CATransform3DIdentity;
        projection.m34 = -1.0 / perspective;
        CATransform3D move = CATransform3DMakeTranslation(shiftX, 0.0, shiftZ);
        // θ 和 dx 同号：右侧图标右边缘向后，左侧图标左边缘向后，两边一起往外翻。
        CATransform3D turn = CATransform3DMakeRotation(theta, 0.0, 1.0, 0.0);
        // 先转再移（屏幕坐标里平移），透视放在最外层。
        tile.layer.transform = CATransform3DConcat(projection, CATransform3DConcat(move, turn));
        // 后退的图标压到兄弟视图下面，重叠时不会被错误地盖在上面。
        tile.layer.zPosition = shiftZ;

        // 转到侧面的图标压暗一点，强化「转过去」的层次感（不压太狠，否则在深色 Dock 上发闷）。
        CGFloat visibility = [self gusing_dockpager_visibilityForTile:tile offsetX:offsetX];
        tile.alpha = (1.0 - 0.24 * fabs(t)) * visible * visibility;
        // 边缘淡到看不见的那半个不接管触摸，免得摸到一条缝就打开了别的 App。
        tile.userInteractionEnabled = (visible > 0.08 && visibility > 0.5);
    }
}

- (void)layoutSubviews {
    [super layoutSubviews];

    CGRect bounds = self.bounds;

    NSUInteger count = self.gusing_dockpager_tiles.count;
    CGSize iconSize = self.gusing_dockpager_iconSize;
    CGFloat step = self.gusing_dockpager_step;
    CGFloat width = MAX(bounds.size.width, 1.0);
    CGFloat height = bounds.size.height;

    NSUInteger perPage = MAX((NSUInteger)1, self.gusing_dockpager_perPage);
    CGFloat pageWidth = (perPage - 1) * step + iconSize.width;   // 一屏的图标占位宽
    CGFloat contentWidth = count > 0 ? (count - 1) * step + iconSize.width : 0.0;
    BOOL scrollable = count > 0 && contentWidth > pageWidth + 0.5;

    // 滚动视图保持整条 Dock 宽。
    // 试过把它裁窄到「一屏图标」那一段：确实能把相邻页挡住，但连续滚动停在任意位置时，
    // 边界会从一个图标中间切过去，留下一条竖直硬边，很难看（1.0.30）。
    // 现在改成按图标算「属于这一屏的程度」，见下方 pageWindow 与 applyEffect。
    self.gusing_dockpager_scrollView.frame = bounds;

    CGFloat margin = MAX(0.0, (width - pageWidth) * 0.5);   // 与原生 Dock 的首尾留白
    CGFloat startX = scrollable ? margin : MAX(0.0, (width - contentWidth) * 0.5);
    self.gusing_dockpager_leadingMargin = startX;

    // 一屏图标所占的那一段。相邻页的图标会露在这一段外面（静止在页首时约十几 pt），
    // 之前用「渐变蒙版」盖，只能让它在留白区边缘变淡，永远还剩一层影子；
    // 改成按图标算覆盖率：露出不到一半的图标直接判为不属于这一屏，完全不画。
    self.gusing_dockpager_pageWindow = scrollable ? CGRectMake(margin, 0.0, pageWidth, height)
                                                  : CGRectZero;
    if (scrollable) {
        // 静止在页首时相邻页露出的宽度 = margin - (step - iconWidth)。
        // 阈值取它再加 3% 余量，保证「刚好露出十几 pt」的邻居正好被判成不可见。
        CGFloat gap = MAX(0.0, step - iconSize.width);
        CGFloat peek = MAX(0.0, margin - gap);
        CGFloat threshold = MIN(0.5, peek / MAX(1.0, iconSize.width) + 0.03);
        self.gusing_dockpager_hiddenCoverage = threshold;
    } else {
        self.gusing_dockpager_hiddenCoverage = 0.5;
    }

    BOOL showDots = self.gusing_dockpager_showsPageDots && scrollable;
    NSUInteger pageCount = scrollable ? (count + perPage - 1) / perPage : 1;
    if (pageCount < 1) pageCount = 1;

    CGFloat verticalOffset = showDots ? -5.0 : 0.0;
    CGFloat topY = (height - iconSize.height) * 0.5 + verticalOffset;

    self.gusing_dockpager_contentView.frame = CGRectMake(0, 0,
                                                         scrollable ? (startX * 2.0 + contentWidth) : width,
                                                         height);
    // 用 bounds + center 定位，不要用 frame：一旦图元带了 3D 变换，
    // frame 是变换后的外接矩形，再拿它赋值会把位置越掰越歪。
    self.gusing_dockpager_tileCenterY = topY + iconSize.height * 0.5;
    [self gusing_dockpager_positionTiles];
    [self gusing_dockpager_applyEffect];

    self.gusing_dockpager_scrollView.contentSize = self.gusing_dockpager_contentView.frame.size;
    // 拖动过程中不许滚动，否则抬手后 Dock 会自己滑一段。
    BOOL allowScroll = scrollable && !self.gusing_dockpager_dragActive;
    self.gusing_dockpager_scrollView.scrollEnabled = allowScroll;
    self.gusing_dockpager_scrollView.bounces = allowScroll;
    self.gusing_dockpager_scrollView.alwaysBounceHorizontal = allowScroll;
    if (!allowScroll && !self.gusing_dockpager_dragActive) {
        self.gusing_dockpager_scrollView.contentOffset = CGPointZero;
    }

    self.gusing_dockpager_pageControl.hidden = (!showDots || self.gusing_dockpager_passthrough);
    if (showDots) {
        self.gusing_dockpager_pageControl.numberOfPages = pageCount;
        self.gusing_dockpager_pageControl.frame = CGRectMake(0, height - 10.0, width, 10.0);
    }

    // 重建图标后把滚动位置还原（换位不该把用户从第 3 屏弹回第 1 屏）。
    // 放在最后做：contentSize 已经是新的了，越界会被自动夹回去。
    if (self.gusing_dockpager_pendingOffsetValid) {
        self.gusing_dockpager_pendingOffsetValid = NO;
        if (allowScroll) {
            CGFloat maxOffset = MAX(0.0, self.gusing_dockpager_scrollView.contentSize.width - width);
            CGFloat restored = MIN(MAX(0.0, self.gusing_dockpager_pendingOffsetX), maxOffset);
            self.gusing_dockpager_scrollView.contentOffset = CGPointMake(restored, 0.0);
        }
    }

    if (showDots) {
        self.gusing_dockpager_pageControl.currentPage = [self gusing_dockpager_pageForOffset:
                                                        self.gusing_dockpager_scrollView.contentOffset.x
                                                                                   pageCount:pageCount];
    }
}

// 「这个图标属于当前这一屏的程度」：按它落在页窗口里的比例算。
// 完全落在窗口内 = 1；露出一半 ≈ 0.5；只露出十几 pt（相邻页那个） = 0 → 不画。
// 拖动时它随覆盖率平滑淡入，不会突然蹦出来，也不会留下竖直的硬边。
- (CGFloat)gusing_dockpager_visibilityForTile:(UIControl *)tile offsetX:(CGFloat)offsetX {
    CGRect window = self.gusing_dockpager_pageWindow;
    if (window.size.width < 1.0) return 1.0;

    CGFloat tileWidth = CGRectGetWidth(tile.bounds);
    if (tileWidth < 1.0) return 1.0;
    CGFloat left = tile.center.x - tileWidth * 0.5 - offsetX;
    CGFloat right = left + tileWidth;
    CGFloat overlap = MIN(right, CGRectGetMaxX(window)) - MAX(left, CGRectGetMinX(window));
    if (overlap <= 0.0) return 0.0;

    CGFloat coverage = overlap / tileWidth;
    CGFloat hidden = self.gusing_dockpager_hiddenCoverage;
    if (coverage <= hidden) return 0.0;
    CGFloat span = MAX(0.2, 0.95 - hidden);     // 从「刚好藏住」到「完全显示」的过渡区间
    CGFloat v = (coverage - hidden) / span;
    if (v >= 1.0) return 1.0;
    return v * v * (3.0 - 2.0 * v);             // smoothstep，进出都柔和
}

// 连续滚动没有「页」的概念：按实际可滚距离均分给 pageCount 个圆点，
// 这样滑到底时圆点一定停在最后一颗（以前用 step×perPage 折算，
// 只剩一页可滚时永远停在第 1 颗）。
- (NSInteger)gusing_dockpager_pageForOffset:(CGFloat)offsetX pageCount:(NSUInteger)pageCount {
    if (pageCount <= 1) return 0;
    UIScrollView *scrollView = self.gusing_dockpager_scrollView;
    CGFloat maxOffset = scrollView.contentSize.width - CGRectGetWidth(scrollView.bounds);
    if (maxOffset < 1.0) return 0;

    CGFloat distance = maxOffset / (CGFloat)(pageCount - 1);
    if (distance < 1.0) distance = 1.0;
    NSInteger page = (NSInteger)llround(offsetX / distance);
    if (page < 0) page = 0;
    if (page > (NSInteger)pageCount - 1) page = (NSInteger)pageCount - 1;
    return page;
}

- (void)scrollViewWillBeginDragging:(UIScrollView *)scrollView {
    // 一旦开始拖动，所有正在跟手的高亮都作废：抬手时不会再触发点按。
    for (UIControl *tile in self.gusing_dockpager_tiles) {
        [tile cancelTrackingWithEvent:nil];
        tile.highlighted = NO;
    }
}

// 松手后吸附到最近的「整格」（一个 step），不是整页：
// 这样每次停下，屏幕上永远是整齐的 4 个图标，相邻页那个只在滑动过程中淡进来，
// 停下来又淡出去；不吸附的话会停在两个图标中间，两头各剩半个。
- (void)scrollViewWillEndDragging:(UIScrollView *)scrollView
                     withVelocity:(CGPoint)velocity
              targetContentOffset:(inout CGPoint *)targetContentOffset {
    CGFloat step = self.gusing_dockpager_step;
    if (step < 2.0 || self.gusing_dockpager_pageWindow.size.width < 1.0) return;

    CGFloat maxOffset = MAX(0.0, scrollView.contentSize.width - CGRectGetWidth(scrollView.bounds));
    CGFloat target = round(targetContentOffset->x / step) * step;
    if (target < 0.0) target = 0.0;
    if (target > maxOffset) target = maxOffset;
    targetContentOffset->x = target;
}

- (void)scrollViewDidScroll:(UIScrollView *)scrollView {
    // Dock 只有一行，禁止任何纵向位移（惯性斜拖时会出现）。
    CGPoint offset = scrollView.contentOffset;
    if (fabs(offset.y) > 0.1) {
        offset.y = 0;
        scrollView.contentOffset = offset;
    }
    // 滚动时每帧重算：3D 效果要算角度；平面模式也要算，因为相邻页图标
    // 是按「落在这一屏里的比例」淡进淡出的，静止时露出来的那半个要淡成 0。
    [self gusing_dockpager_applyEffect];
    if (self.gusing_dockpager_pageControl.hidden) return;
    self.gusing_dockpager_pageControl.currentPage = [self gusing_dockpager_pageForOffset:offset.x
                                                                              pageCount:(NSUInteger)MAX(1, self.gusing_dockpager_pageControl.numberOfPages)];
}

@end
