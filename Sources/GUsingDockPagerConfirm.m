#import "GUsingDockPagerConfirm.h"
#import "GUsingDockPagerLog.h"
#import <objc/message.h>

// 卡片配色按 SpringBoard 深色模式取，避免在浅色壁纸上糊成一片。
static UIColor *gusing_dockpager_confirm_cardColor(void) {
    return [UIColor colorWithWhite:0.12 alpha:0.97];
}
static UIColor *gusing_dockpager_confirm_titleColor(void) {
    return [UIColor whiteColor];
}
static UIColor *gusing_dockpager_confirm_messageColor(void) {
    return [UIColor colorWithWhite:1.0 alpha:0.62];
}
static UIColor *gusing_dockpager_confirm_destructiveColor(void) {
    return [UIColor colorWithRed:1.0 green:0.35 blue:0.32 alpha:1.0];
}
static UIColor *gusing_dockpager_confirm_normalColor(void) {
    return [UIColor colorWithRed:0.36 green:0.66 blue:1.0 alpha:1.0];
}

#pragma mark - 退出图标编辑模式

static id gusing_dockpager_sbIconController(void) {
    Class controllerClass = NSClassFromString(@"SBIconController");
    if (!controllerClass) return nil;
    SEL shared = NSSelectorFromString(@"sharedInstance");
    if (![controllerClass respondsToSelector:shared]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)((id)controllerClass, shared);
}

static UIWindow *gusing_dockpager_confirmKeyWindow(void) {
    UIWindow *key = nil;
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window.isKeyWindow) { key = window; break; }
        }
        if (key) break;
    }
    if (key) return key;

    // 没有 key window 时退到「层级最高的可见窗口」，绝不自己造一个窗口：
    // 造新窗口会改动 SpringBoard 的 key window，容易把状态栏和键盘搞乱。
    UIWindow *candidate = nil;
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window.hidden || window.alpha < 0.01) continue;
            if (!candidate || window.windowLevel >= candidate.windowLevel) candidate = window;
        }
    }
    return candidate;
}

// 只碰「退出编辑」这一件事：先确认对方真的实现了 isEditing，
// 再按系统自己的签名调 setEditing:animated:，缺哪个就跳过，不做猜测。
static BOOL gusing_dockpager_endEditingOn(id target) {
    if (!target) return NO;
    SEL isEditingSelector = NSSelectorFromString(@"isEditing");
    if (![target respondsToSelector:isEditingSelector]) return NO;
    if (!((BOOL (*)(id, SEL))objc_msgSend)(target, isEditingSelector)) return YES;   // 本来就没在编辑

    SEL twoArgumentSelector = NSSelectorFromString(@"setEditing:animated:");
    if ([target respondsToSelector:twoArgumentSelector]) {
        ((void (*)(id, SEL, BOOL, BOOL))objc_msgSend)(target, twoArgumentSelector, NO, NO);
        return YES;
    }
    SEL oneArgumentSelector = NSSelectorFromString(@"setEditing:");
    if ([target respondsToSelector:oneArgumentSelector]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(target, oneArgumentSelector, NO);
        return YES;
    }
    return NO;
}

void gusing_dockpager_exitIconEditing(void) {
    @try {
        if (gusing_dockpager_endEditingOn(gusing_dockpager_sbIconController())) return;
        UIWindow *window = gusing_dockpager_confirmKeyWindow();
        UIViewController *root = window.rootViewController;
        if (gusing_dockpager_endEditingOn(root)) return;
        for (UIViewController *child in root.childViewControllers) {
            if (gusing_dockpager_endEditingOn(child)) return;
        }
    } @catch (NSException *exception) {
        gusing_dockpager_log(@"[DockPager] 退出编辑模式异常 %@", exception.name);
    }
}

#pragma mark - 确认卡片

@interface GUsingDockPagerConfirmPanel : UIView
@property (nonatomic, copy) void (^gusing_dockpager_handler)(void);
@property (nonatomic, copy) NSString *gusing_dockpager_title;
@property (nonatomic, copy) NSString *gusing_dockpager_message;
@property (nonatomic, copy) NSString *gusing_dockpager_confirmTitle;
@property (nonatomic, strong) UIView *gusing_dockpager_card;
@property (nonatomic, strong) UILabel *gusing_dockpager_titleLabel;
@property (nonatomic, strong) UILabel *gusing_dockpager_messageLabel;
@property (nonatomic, strong) UIButton *gusing_dockpager_confirmButton;
@property (nonatomic, strong) UIButton *gusing_dockpager_cancelButton;
@property (nonatomic, strong) UIView *gusing_dockpager_topSeparator;
@property (nonatomic, strong) UIView *gusing_dockpager_bottomSeparator;
- (void)gusing_dockpager_dismiss;
@end

static __weak GUsingDockPagerConfirmPanel *gusing_dockpager_visiblePanel = nil;

@implementation GUsingDockPagerConfirmPanel

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return nil;

    self.backgroundColor = [UIColor clearColor];
    self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;

    UIView *dim = [[UIView alloc] initWithFrame:self.bounds];
    dim.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.32];
    dim.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self addSubview:dim];
    // 点空白处 = 取消。整屏都被这层接住，不会有触摸漏到下面的桌面图标。
    [dim addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self
                                                                    action:@selector(gusing_dockpager_tappedOutside:)]];

    _gusing_dockpager_card = [[UIView alloc] initWithFrame:CGRectZero];
    _gusing_dockpager_card.backgroundColor = gusing_dockpager_confirm_cardColor();
    _gusing_dockpager_card.layer.cornerRadius = 18.0;
    _gusing_dockpager_card.layer.cornerCurve = kCACornerCurveContinuous;
    _gusing_dockpager_card.clipsToBounds = YES;
    [self addSubview:_gusing_dockpager_card];

    _gusing_dockpager_titleLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _gusing_dockpager_titleLabel.textColor = gusing_dockpager_confirm_titleColor();
    _gusing_dockpager_titleLabel.font = [UIFont systemFontOfSize:17.0 weight:UIFontWeightSemibold];
    _gusing_dockpager_titleLabel.textAlignment = NSTextAlignmentCenter;
    _gusing_dockpager_titleLabel.numberOfLines = 0;
    [_gusing_dockpager_card addSubview:_gusing_dockpager_titleLabel];

    _gusing_dockpager_messageLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    _gusing_dockpager_messageLabel.textColor = gusing_dockpager_confirm_messageColor();
    _gusing_dockpager_messageLabel.font = [UIFont systemFontOfSize:13.0];
    _gusing_dockpager_messageLabel.textAlignment = NSTextAlignmentCenter;
    _gusing_dockpager_messageLabel.numberOfLines = 0;
    [_gusing_dockpager_card addSubview:_gusing_dockpager_messageLabel];

    _gusing_dockpager_confirmButton = [self gusing_dockpager_buttonWithColor:gusing_dockpager_confirm_destructiveColor()];
    [_gusing_dockpager_confirmButton addTarget:self action:@selector(gusing_dockpager_confirmed:)
                              forControlEvents:UIControlEventTouchUpInside];
    [_gusing_dockpager_card addSubview:_gusing_dockpager_confirmButton];

    _gusing_dockpager_cancelButton = [self gusing_dockpager_buttonWithColor:gusing_dockpager_confirm_normalColor()];
    [_gusing_dockpager_cancelButton setTitle:@"取消" forState:UIControlStateNormal];
    [_gusing_dockpager_cancelButton addTarget:self action:@selector(gusing_dockpager_cancelled:)
                             forControlEvents:UIControlEventTouchUpInside];
    [_gusing_dockpager_card addSubview:_gusing_dockpager_cancelButton];

    // 两条 0.5pt 分隔线，和原生 alert 的分组感一致。只建一次，布局时只挪位置。
    _gusing_dockpager_topSeparator = [[UIView alloc] initWithFrame:CGRectZero];
    _gusing_dockpager_topSeparator.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.14];
    _gusing_dockpager_topSeparator.userInteractionEnabled = NO;
    [_gusing_dockpager_card addSubview:_gusing_dockpager_topSeparator];

    _gusing_dockpager_bottomSeparator = [[UIView alloc] initWithFrame:CGRectZero];
    _gusing_dockpager_bottomSeparator.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.14];
    _gusing_dockpager_bottomSeparator.userInteractionEnabled = NO;
    [_gusing_dockpager_card addSubview:_gusing_dockpager_bottomSeparator];

    return self;
}

- (UIButton *)gusing_dockpager_buttonWithColor:(UIColor *)color {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
    button.titleLabel.font = [UIFont systemFontOfSize:17.0 weight:UIFontWeightRegular];
    [button setTitleColor:color forState:UIControlStateNormal];
    [button setTitleColor:[color colorWithAlphaComponent:0.4] forState:UIControlStateHighlighted];
    return button;
}

- (void)gusing_dockpager_configureTitle:(NSString *)title
                                message:(NSString *)message
                           confirmTitle:(NSString *)confirmTitle {
    self.gusing_dockpager_title = [title copy];
    self.gusing_dockpager_message = [message copy];
    self.gusing_dockpager_confirmTitle = [confirmTitle copy];
    self.gusing_dockpager_titleLabel.text = title;
    self.gusing_dockpager_messageLabel.text = message;
    [self.gusing_dockpager_confirmButton setTitle:confirmTitle forState:UIControlStateNormal];
    [self setNeedsLayout];
}

- (void)layoutSubviews {
    [super layoutSubviews];

    CGFloat margin = 26.0;
    CGFloat cardWidth = MIN(292.0, CGRectGetWidth(self.bounds) - margin * 2.0);
    if (cardWidth < 200.0) cardWidth = MAX(180.0, CGRectGetWidth(self.bounds) - 16.0);
    CGFloat textWidth = cardWidth - 36.0;

    CGFloat titleHeight = [self.gusing_dockpager_titleLabel sizeThatFits:
                           CGSizeMake(textWidth, CGFLOAT_MAX)].height;
    CGFloat messageHeight = self.gusing_dockpager_message.length > 0
        ? [self.gusing_dockpager_messageLabel sizeThatFits:CGSizeMake(textWidth, CGFLOAT_MAX)].height
        : 0.0;

    CGFloat top = 20.0;
    self.gusing_dockpager_titleLabel.frame = CGRectMake(18.0, top, textWidth, titleHeight);
    top = CGRectGetMaxY(self.gusing_dockpager_titleLabel.frame);

    if (messageHeight > 0.0) {
        top += 7.0;
        self.gusing_dockpager_messageLabel.frame = CGRectMake(18.0, top, textWidth, messageHeight);
        top = CGRectGetMaxY(self.gusing_dockpager_messageLabel.frame);
    } else {
        self.gusing_dockpager_messageLabel.frame = CGRectZero;
    }
    top += 18.0;

    CGFloat buttonHeight = 45.0;
    self.gusing_dockpager_confirmButton.frame = CGRectMake(0.0, top, cardWidth, buttonHeight);
    self.gusing_dockpager_topSeparator.frame =
        CGRectMake(0.0, top, cardWidth, 0.5);
    top += buttonHeight;
    self.gusing_dockpager_cancelButton.frame = CGRectMake(0.0, top, cardWidth, buttonHeight);
    self.gusing_dockpager_bottomSeparator.frame =
        CGRectMake(0.0, top, cardWidth, 0.5);
    top += buttonHeight;

    self.gusing_dockpager_card.frame = CGRectMake(round((CGRectGetWidth(self.bounds) - cardWidth) / 2.0),
                                                  round((CGRectGetHeight(self.bounds) - top) / 2.0),
                                                  cardWidth, top);
}

- (void)gusing_dockpager_tappedOutside:(UITapGestureRecognizer *)recognizer {
    [self gusing_dockpager_dismiss];
}

- (void)gusing_dockpager_cancelled:(UIButton *)button {
    [self gusing_dockpager_dismiss];
}

- (void)gusing_dockpager_confirmed:(UIButton *)button {
    void (^handler)(void) = self.gusing_dockpager_handler;
    self.gusing_dockpager_handler = nil;
    [self gusing_dockpager_dismiss];
    if (handler) handler();
}

- (void)gusing_dockpager_dismiss {
    void (^cleanup)(void) = ^{
        [self removeFromSuperview];
        gusing_dockpager_exitIconEditing();
    };
    [UIView animateWithDuration:0.16 animations:^{
        self.alpha = 0.0;
        self.gusing_dockpager_card.transform = CGAffineTransformMakeScale(1.04, 1.04);
    } completion:^(__unused BOOL finished) {
        cleanup();
    }];
}

@end

#pragma mark - 对外入口

void gusing_dockpager_confirm(NSString *title,
                              NSString *message,
                              NSString *confirmTitle,
                              void (^handler)(void)) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            gusing_dockpager_confirm(title, message, confirmTitle, handler);
        });
        return;
    }
    if (gusing_dockpager_visiblePanel) {
        // 已经有一个在显示：先收掉，避免叠两层。
        [gusing_dockpager_visiblePanel removeFromSuperview];
        gusing_dockpager_visiblePanel = nil;
    }

    UIWindow *window = gusing_dockpager_confirmKeyWindow();
    if (!window) {
        gusing_dockpager_log(@"[DockPager] 找不到可用窗口，确认框没弹出");
        return;
    }

    GUsingDockPagerConfirmPanel *panel = [[GUsingDockPagerConfirmPanel alloc] initWithFrame:window.bounds];
    [panel gusing_dockpager_configureTitle:title message:message confirmTitle:confirmTitle];
    panel.gusing_dockpager_handler = handler;
    panel.alpha = 0.0;
    [window addSubview:panel];
    gusing_dockpager_visiblePanel = panel;

    [panel layoutIfNeeded];
    panel.gusing_dockpager_card.transform = CGAffineTransformMakeScale(1.08, 1.08);
    [UIView animateWithDuration:0.18
                          delay:0.0
         usingSpringWithDamping:0.92
          initialSpringVelocity:0.0
                        options:UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        panel.alpha = 1.0;
        panel.gusing_dockpager_card.transform = CGAffineTransformIdentity;
    } completion:nil];

    // 长按 Dock 图标时 SpringBoard 的编辑手势也会触发。这里在显示后的一小段时间里
    // 连收几次，把误入的抖动模式压下去（一次不够：系统可能在稍后一刻才进编辑）。
    for (NSNumber *delay in @[@(0.12), @(0.40), @(0.85), @(1.40)]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)([delay doubleValue] * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            gusing_dockpager_exitIconEditing();
        });
    }
}
