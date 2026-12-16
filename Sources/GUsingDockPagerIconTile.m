#import "GUsingDockPagerIconTile.h"
#import "GUsingDockPagerIconProvider.h"
#import "GUsingDockPagerNativeIcon.h"
#import "GUsingDockPagerTileControl.h"

@interface GUsingDockPagerIconTile ()
@property (nonatomic, copy, readwrite) NSString *gusing_dockpager_bundleID;
@property (nonatomic, strong) UIImageView *gusing_dockpager_imageView;
@property (nonatomic, strong) UILabel *gusing_dockpager_placeholder;
// 系统给的那个图标视图（SBIconView）。拿到就用它，拿不到才退回自己画的。
@property (nonatomic, strong) UIView *gusing_dockpager_nativeView;
@end

@implementation GUsingDockPagerIconTile

+ (instancetype)gusing_dockpager_tileWithBundleID:(NSString *)bundleID iconSize:(CGSize)iconSize {
    CGSize size = (iconSize.width > 1.0 && iconSize.height > 1.0) ? iconSize : CGSizeMake(60, 60);
    GUsingDockPagerIconTile *tile = [[self alloc] initWithFrame:CGRectMake(0, 0, size.width, size.height)];
    [tile gusing_dockpager_configureWithBundleID:bundleID iconSize:size];
    return tile;
}

- (void)gusing_dockpager_configureWithBundleID:(NSString *)bundleID iconSize:(CGSize)iconSize {
    _gusing_dockpager_bundleID = [bundleID copy];
    self.backgroundColor = [UIColor clearColor];
    self.isAccessibilityElement = YES;
    self.accessibilityTraits = UIAccessibilityTraitButton;
    NSString *name = gusing_dockpager_appName(bundleID);
    self.accessibilityLabel = name.length > 0 ? name : bundleID;

    // 优先要系统自己的图标视图：同一份图、同一套圆角与描边，和自己原本的 Dock 一模一样。
    //
    // 这里传 interactive:YES —— 让它保持「活着」：单击走系统自己的启动通道，
    // 长按/拖起的原生手势也在它身上（实测 SBIconView 自带 17 个手势 + 4 个交互，
    // delegate 为 nil 也能工作）。这样别的插件 hook SBIconView 时也能看到它，
    // 不再是「一张贴着图标的图」。
    UIView *nativeView = gusing_dockpager_nativeIconViewEx(@"app", bundleID, self.bounds.size, YES);
    if (nativeView) {
        _gusing_dockpager_nativeView = nativeView;
        [self addSubview:nativeView];
        return;
    }

    _gusing_dockpager_imageView = [[UIImageView alloc] initWithFrame:self.bounds];
    _gusing_dockpager_imageView.contentMode = UIViewContentModeScaleAspectFit;
    _gusing_dockpager_imageView.userInteractionEnabled = NO;
    _gusing_dockpager_imageView.image = gusing_dockpager_iconImage(bundleID, iconSize);
    [self addSubview:_gusing_dockpager_imageView];

    if (!_gusing_dockpager_imageView.image) {
        // 图标接口不可用时退化为首字母方块，保证 Dock 仍可点击。
        _gusing_dockpager_placeholder = [[UILabel alloc] initWithFrame:self.bounds];
        _gusing_dockpager_placeholder.text = name.length > 0 ? [name substringToIndex:1] : @"?";
        _gusing_dockpager_placeholder.font = [UIFont systemFontOfSize:iconSize.width * 0.45
                                                     weight:UIFontWeightMedium];
        _gusing_dockpager_placeholder.textColor = [UIColor whiteColor];
        _gusing_dockpager_placeholder.textAlignment = NSTextAlignmentCenter;
        _gusing_dockpager_placeholder.backgroundColor = [UIColor colorWithWhite:0.35 alpha:1.0];
        _gusing_dockpager_placeholder.layer.cornerRadius = iconSize.width * 0.2237;
        _gusing_dockpager_placeholder.layer.cornerCurve = kCACornerCurveContinuous;
        _gusing_dockpager_placeholder.clipsToBounds = YES;
        _gusing_dockpager_placeholder.userInteractionEnabled = NO;
        [self addSubview:_gusing_dockpager_placeholder];
    }
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    // 不要动 self.alpha：Dock 会用 alpha 表示「这个图标属于当前这一屏的程度」，
    // 两边抢同一个属性，滑到一半点一下再松手，淡到一半的图标会突然变实。
    // 高亮只把内容压暗就够了。
    CGFloat target = highlighted ? 0.55 : 1.0;
    [UIView animateWithDuration:0.12 delay:0 options:UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        self.gusing_dockpager_imageView.alpha = target;
        self.gusing_dockpager_placeholder.alpha = target;
        self.gusing_dockpager_nativeView.alpha = target;
    } completion:nil];
}

@end
