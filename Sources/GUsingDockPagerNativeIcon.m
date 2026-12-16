#import "GUsingDockPagerNativeIcon.h"
#import "GUsingDockPagerFolders.h"
#import "GUsingDockPagerLog.h"
#import <objc/message.h>
#import <objc/runtime.h>

// 目标：Dock 上显示的是「系统自己画的那个图标」，不是我们截图缩放的仿制品。
//
// iOS 14 起 SBIconView 不再接受 initWithFrame:，必须先用
// SBIconViewConfiguration +configurationWithIcon: 造配置，再 initWithConfiguration:。
// 这里两条路都试，任何一步失败都返回 nil，调用方退回自绘图标 ——
// 绝不因为造不出原生图标就让 Dock 空掉。

static id gusing_dockpager_nativeCall0(id target, NSString *selectorName) {
    if (!target) return nil;
    SEL sel = NSSelectorFromString(selectorName);
    if (![target respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(target, sel);
}

static id gusing_dockpager_nativeCall1(id target, NSString *selectorName, id argument) {
    if (!target) return nil;
    SEL sel = NSSelectorFromString(selectorName);
    if (![target respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL, id))objc_msgSend)(target, sel, argument);
}

static void gusing_dockpager_nativeSet(id target, NSString *selectorName, id argument) {
    if (!target) return;
    SEL sel = NSSelectorFromString(selectorName);
    if (![target respondsToSelector:sel]) return;
    ((void (*)(id, SEL, id))objc_msgSend)(target, sel, argument);
}

// 0 = 还没试过，1 = 能造，-1 = 这个系统上造不出来（下面就不再反复试了）。
static int gusing_dockpager_nativeIconState = 0;

static id gusing_dockpager_nativeIconController(void) {
    Class controllerClass = NSClassFromString(@"SBIconController");
    if (!controllerClass) return nil;
    return gusing_dockpager_nativeCall0((id)controllerClass, @"sharedInstance");
}

static id gusing_dockpager_nativeIconModel(void) {
    return gusing_dockpager_nativeCall0(gusing_dockpager_nativeIconController(), @"iconModel");
}

// 找出图标对象：App 走 bundle id，文件夹走快照 id（Folders 模块里存了 SBFolderIcon）。
static id gusing_dockpager_nativeIconObject(NSString *kind, NSString *identifier) {
    if (identifier.length == 0) return nil;
    @try {
        if ([kind isEqualToString:@"folder"]) {
            return gusing_dockpager_folderIconForID(identifier);
        }
        id model = gusing_dockpager_nativeIconModel();
        id icon = gusing_dockpager_nativeCall1(model, @"applicationIconForBundleIdentifier:", identifier);
        if (!icon) icon = gusing_dockpager_nativeCall1(model, @"leafIconForIdentifier:", identifier);
        if (!icon) icon = gusing_dockpager_nativeCall1(model, @"iconForIdentifier:", identifier);
        return icon;
    } @catch (NSException *exception) {
        gusing_dockpager_log(@"[DockPager] 取图标对象异常 %@: %@", identifier, exception.name);
        return nil;
    }
}

// SBIconView 里真正画图的那层，类名在 iOS 14~16 一直是 SBIconImageView。
// 造完马上确认它存在：不存在说明这个系统不吃我们这套造法，
// 那就别把空壳塞进 Dock（会表现为「图标是空白的」）。
static BOOL gusing_dockpager_hasIconImageLayer(UIView *view, NSUInteger depth) {
    if (!view || depth > 4) return NO;
    if ([NSStringFromClass([view class]) containsString:@"IconImage"]) return YES;
    for (UIView *subview in view.subviews) {
        if (gusing_dockpager_hasIconImageLayer(subview, depth + 1)) return YES;
    }
    return NO;
}

// Dock 上的图标本来就不带名字。SBIconView 默认会画一行 App 名，
// 那会把这 60pt 的格子挤小，所以先把名字那层藏掉再判断。
static void gusing_dockpager_hideLabels(UIView *view, NSUInteger depth) {
    if (!view || depth > 3) return;
    for (UIView *subview in [view.subviews copy]) {
        if ([subview isKindOfClass:[UILabel class]]
            || [NSStringFromClass([subview class]) containsString:@"Label"]) {
            subview.hidden = YES;
            continue;
        }
        gusing_dockpager_hideLabels(subview, depth + 1);
    }
}

// 「这层真的画出东西了吗」。造出来的空壳（没有图、或图还没加载）
// 一律不要 —— 宁可退回自绘图标，也不能让 Dock 上出现空白格。
static BOOL gusing_dockpager_hasVisiblePixels(UIView *view) {
    if (CGRectGetWidth(view.bounds) < 2.0 || CGRectGetHeight(view.bounds) < 2.0) return NO;

    CGRect bounds = view.bounds;
    CGSize size = CGSizeMake(32.0, 32.0);
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.opaque = NO;
    format.scale = 1.0;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
    UIImage *snapshot = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        CGContextRef cg = context.CGContext;
        CGContextTranslateCTM(cg, 0.0, size.height);
        CGContextScaleCTM(cg, size.width / bounds.size.width, -size.height / bounds.size.height);
        [view.layer renderInContext:cg];
    }];
    CGImageRef image = snapshot.CGImage;
    if (!image) return NO;

    CFDataRef data = CGDataProviderCopyData(CGImageGetDataProvider(image));
    if (!data) return NO;
    const UInt8 *bytes = CFDataGetBytePtr(data);
    CFIndex length = CFDataGetLength(data);
    NSUInteger total = 0;
    NSUInteger visible = 0;
    for (CFIndex index = 0; index + 3 < length; index += 4) {
        total++;
        if (bytes[index + 3] > 20) visible++;
    }
    CFRelease(data);
    // 5% 以上不透明就算「画出来了」：图标的圆角外面是透明的，不会占满。
    return total > 0 && ((double)visible / (double)total) > 0.05;
}

// ---- 借系统自己的图标视图工厂 --------------------------------------------
//
// 实测（frida 连真机抓的）：
//   SBIconView 自带 17 个手势（SBIconTapGestureRecognizer / UILongPressGestureRecognizer /
//   _UIDragLiftGestureRecognizer …）和 4 个交互（SBIconDragInteraction /
//   UIContextMenuInteraction / UIPointerInteraction / _UIClickPresentationInteraction），
//   delegate 为 nil 也照常工作 —— 点按、长按菜单、拖起全是它内建的。
//
// 但光用 initWithFrame: + setIcon: 造出来的 SBIconView 常常「有壳没图」：
// 图标图层要等列表那边的 layout/metrics 到位才画。系统自己造 Dock 图标走的是
//   SBIconListView -makeIconView + -configureIconView:forIcon:
// 这条路出来的视图是现成可用的（圆角、描边、缩放、暗色处理都对）。
//
// 拿哪个 listView 不重要 —— 只是当工厂用，造出来的视图不会挂到它上面。
// 优先 Dock 的 SBDockIconListView：尺寸和 Dock 图标完全一致。
static __unsafe_unretained id g_iconFactoryListView = nil;
static NSTimeInterval g_iconFactoryStamp = 0;

// iOS 15 起 UIApplication.windows 被弃用（工程开着 -Werror），统一从场景里取。
static NSArray<UIWindow *> *gusing_dockpager_allWindows(void) {
    NSMutableArray<UIWindow *> *windows = [NSMutableArray array];
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            [windows addObjectsFromArray:((UIWindowScene *)scene).windows];
        }
    }
    if (windows.count == 0) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        [windows addObjectsFromArray:[UIApplication sharedApplication].windows];
#pragma clang diagnostic pop
    }
    return windows;
}

static id gusing_dockpager_iconFactory(void) {
    NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];
    if (g_iconFactoryListView && now - g_iconFactoryStamp < 30.0) return g_iconFactoryListView;
    g_iconFactoryStamp = now;
    g_iconFactoryListView = nil;

    Class dockListClass = NSClassFromString(@"SBDockIconListView");
    Class listClass = NSClassFromString(@"SBIconListView");
    id fallback = nil;
    @try {
        for (UIWindow *window in gusing_dockpager_allWindows()) {
            if (window.hidden || window.alpha < 0.01) continue;
            NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:window];
            NSUInteger guard = 0;
            while (queue.count > 0 && guard < 4000) {
                UIView *view = queue.firstObject;
                [queue removeObjectAtIndex:0];
                guard++;
                if (dockListClass && [view isKindOfClass:dockListClass]) {
                    g_iconFactoryListView = view;
                    return view;
                }
                if (listClass && [view isKindOfClass:listClass] && !fallback) fallback = view;
                for (UIView *sub in [view.subviews copy]) [queue addObject:sub];
            }
        }
    } @catch (__unused NSException *exception) {
    }
    g_iconFactoryListView = fallback;
    return fallback;
}

static UIView *gusing_dockpager_makeIconViewViaFactory(id icon) {
    id listView = gusing_dockpager_iconFactory();
    if (!listView) return nil;

    id view = gusing_dockpager_nativeCall0(listView, @"makeIconView");
    if (!view) return nil;

    SEL configure = NSSelectorFromString(@"configureIconView:forIcon:");
    if ([listView respondsToSelector:configure]) {
        ((void (*)(id, SEL, id, id))objc_msgSend)(listView, configure, view, icon);
    }
    if (!gusing_dockpager_nativeCall0(view, @"icon")) {
        gusing_dockpager_nativeSet(view, @"setIcon:", icon);
    }
    // 有些版本 makeIconView 会顺手把它挂到列表上；我们要拿去自己摆，先摘下来，
    // 免得同一张视图被两个父视图抢。
    if ([view isKindOfClass:[UIView class]] && ((UIView *)view).superview) {
        [((UIView *)view) removeFromSuperview];
    }
    return view;
}

// 让这张图标「活过来」：开交互，并让系统把它自己那套手势/交互装齐。
// 不调 addGesturesAndInteractionsIfNecessary 的话，SBIconView 就是一张不会动的图。
static void gusing_dockpager_activateIconView(UIView *view) {
    if (!view) return;
    SEL enable = NSSelectorFromString(@"setUserInteractionEnabled:");
    if ([view respondsToSelector:enable]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(view, enable, YES);
    }
    SEL install = NSSelectorFromString(@"addGesturesAndInteractionsIfNecessary");
    if ([view respondsToSelector:install]) {
        @try {
            ((void (*)(id, SEL))objc_msgSend)(view, install);
        } @catch (NSException *exception) {
            gusing_dockpager_log(@"[DockPager] 装原生手势异常 %@", exception.name);
        }
    }
}

static UIView *gusing_dockpager_makeIconView(id icon) {
    Class viewClass = NSClassFromString(@"SBIconView");
    if (!viewClass || !icon) return nil;

    // 首选：借系统的工厂造一张现成能画的图标视图。
    UIView *factoryView = nil;
    @try {
        factoryView = gusing_dockpager_makeIconViewViaFactory(icon);
    } @catch (NSException *exception) {
        gusing_dockpager_log(@"[DockPager] 工厂造图标异常 %@", exception.name);
        factoryView = nil;
    }
    if (factoryView) {
        gusing_dockpager_hideLabels(factoryView, 0);
        [factoryView layoutIfNeeded];
        if (gusing_dockpager_hasIconImageLayer(factoryView, 0)) return factoryView;
        gusing_dockpager_log(@"[DockPager] 工厂造出的图标没有图层，改手动造");
    }

    Class configurationClass = NSClassFromString(@"SBIconViewConfiguration");
    id configuration = nil;
    if (configurationClass) {
        configuration = gusing_dockpager_nativeCall1((id)configurationClass,
                                                     @"configurationWithIcon:", icon);
    }

    id view = nil;
    if (configuration) {
        SEL initSelector = NSSelectorFromString(@"initWithConfiguration:");
        if ([viewClass instancesRespondToSelector:initSelector]) {
            // alloc 返回 +1，这里拿到的也是 +1；ARC 只当它是 +0，
            // 于是每次重建会多留一个引用。图标视图数量很少（换配置才重建），
            // 用一个可控的小泄漏换「不用手写 objc_release」的确定性，值。
            view = ((id (*)(id, SEL, id))objc_msgSend)([viewClass alloc], initSelector, configuration);
        }
    }

    if (!view) {
        SEL frameSelector = NSSelectorFromString(@"initWithFrame:");
        if ([viewClass instancesRespondToSelector:frameSelector]) {
            CGRect frame = CGRectMake(0, 0, 60, 60);
            view = ((id (*)(id, SEL, CGRect))objc_msgSend)([viewClass alloc], frameSelector, frame);
            gusing_dockpager_nativeSet(view, @"setIcon:", icon);
        }
    }

    if (!view) return nil;
    if (!gusing_dockpager_nativeCall0(view, @"icon")) {
        gusing_dockpager_nativeSet(view, @"setIcon:", icon);
    }
    gusing_dockpager_hideLabels(view, 0);
    [view layoutIfNeeded];
    if (!gusing_dockpager_hasIconImageLayer(view, 0)) return nil;
    // 有那一层但没画东西（图还没加载 / 这个系统不给独立视图出图）：
    // 也算失败，退回自绘图标，绝不能让 Dock 上出现空白格。
    if (!gusing_dockpager_hasVisiblePixels(view)) return nil;
    return view;
}

UIView *gusing_dockpager_nativeIconView(NSString *kind, NSString *identifier, CGSize box) {
    return gusing_dockpager_nativeIconViewEx(kind, identifier, box, NO);
}

// 这张视图是不是「我们 Dock 分页条里的那一格」。
//
// 用途有两处，都跟「别把自己人当成桌面图标」有关：
//   1. 隐藏桌面图标时会遍历所有 SBIconView，Dock 里这几个不能被误藏；
//   2. Dock 里这格的 SBIconView 不允许自己起长按/拖起（会跟分页条的上移拖出打架）。
static char kGUsingDockPagerTileIconKey;

BOOL gusing_dockpager_isDockTileIconView(id view) {
    if (!view) return NO;
    return objc_getAssociatedObject(view, &kGUsingDockPagerTileIconKey) != nil;
}

UIView *gusing_dockpager_nativeIconViewEx(NSString *kind, NSString *identifier,
                                          CGSize box, BOOL interactive) {
    if (![NSThread isMainThread]) return nil;
    if (gusing_dockpager_nativeIconState < 0) return nil;

    id icon = gusing_dockpager_nativeIconObject(kind, identifier);
    if (!icon) return nil;   // 单个条目取不到图标：不算「造不出来」，别污染探测结果

    UIView *view = nil;
    @try {
        view = gusing_dockpager_makeIconView(icon);
    } @catch (NSException *exception) {
        gusing_dockpager_log(@"[DockPager] 造原生图标异常 %@: %@", identifier, exception.name);
        view = nil;
    }

    if (!view) {
        if (gusing_dockpager_nativeIconState == 0) {
            gusing_dockpager_nativeIconState = -1;
            gusing_dockpager_log(@"[DockPager] 这个系统造不出原生图标视图，改用自绘图标");
        }
        return nil;
    }
    if (gusing_dockpager_nativeIconState == 0) {
        gusing_dockpager_nativeIconState = 1;
        gusing_dockpager_log(@"[DockPager] 原生图标视图可用（%@）", NSStringFromClass([view class]));
    }

    // 原生图标按 Dock 的标准尺寸 60pt 出图，这里只做等比缩放去适配一格的大小：
    // 不缩放位图，缩放的是图层，所以放 5 / 6 个时仍然清晰。
    CGFloat natural = 60.0;
    view.backgroundColor = [UIColor clearColor];

    if (interactive) {
        // 交互模式下**不能**用 transform 缩放：图层一旦带变换，视图坐标也跟着变，
        // 手指落下去的命中点会整体偏移（视觉上图标在 A 处，点 B 处才响应）。
        // 直接按格子尺寸设 bounds，让系统按这个尺寸自己布局。
        CGFloat side = (box.width > 1.0 && box.height > 1.0) ? MIN(box.width, box.height) : natural;
        view.bounds = CGRectMake(0, 0, side, side);
        view.center = CGPointMake(box.width > 1.0 ? box.width * 0.5 : side * 0.5,
                                  box.height > 1.0 ? box.height * 0.5 : side * 0.5);
        view.transform = CGAffineTransformIdentity;
        gusing_dockpager_activateIconView(view);
        // 打上「这是我们 Dock 的一格」的标记，供手势过滤与隐藏逻辑识别。
        objc_setAssociatedObject(view, &kGUsingDockPagerTileIconKey, @(YES),
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [view layoutIfNeeded];
        return view;
    }

    CGFloat scale = 1.0;
    if (box.width > 1.0) scale = box.width / natural;
    if (scale < 0.5) scale = 0.5;
    if (scale > 1.4) scale = 1.4;

    view.bounds = CGRectMake(0, 0, natural, natural);
    view.center = CGPointMake(box.width > 1.0 ? box.width * 0.5 : natural * 0.5,
                              box.height > 1.0 ? box.height * 0.5 : natural * 0.5);
    view.transform = CGAffineTransformMakeScale(scale, scale);
    // 手势交给外层的 UIControl：点按、长按都是我们自己的逻辑，
    // 免得 SBIconView 在没有图标列表的情况下自己接手势接出问题。
    view.userInteractionEnabled = NO;
    return view;
}
