#import "GUsingDockPagerIconProvider.h"
#import "GUsingDockPagerPrivate.h"
#import "GUsingDockPagerLog.h"
#import <objc/message.h>
#import <QuartzCore/QuartzCore.h>

static NSCache<NSString *, UIImage *> *gusing_dockpager_iconCache(void) {
    static NSCache *cache;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cache = [[NSCache alloc] init];
        cache.countLimit = 256;
    });
    return cache;
}

static NSCache<NSString *, NSString *> *gusing_dockpager_nameCache(void) {
    static NSCache *cache;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cache = [[NSCache alloc] init];
        cache.countLimit = 256;
    });
    return cache;
}

// 记录“取过但拿不到图标”的键，否则 iconsReady 会永远为假。
static NSMutableSet<NSString *> *gusing_dockpager_iconAttempts(void) {
    static NSMutableSet *set;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        set = [NSMutableSet set];
    });
    return set;
}

static dispatch_queue_t gusing_dockpager_prefetchQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        queue = dispatch_queue_create("com.gusing.dockpager.iconprefetch", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

static NSString *gusing_dockpager_iconKey(NSString *bundleID, CGSize size) {
    return [NSString stringWithFormat:@"%@|%.0fx%.0f", bundleID, size.width, size.height];
}

static id gusing_dockpager_call(id target, NSString *selectorName, id argument) {
    SEL sel = NSSelectorFromString(selectorName);
    if (!target || ![target respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL, id))objc_msgSend)(target, sel, argument);
}

static id gusing_dockpager_call0(id target, NSString *selectorName) {
    SEL sel = NSSelectorFromString(selectorName);
    if (!target || ![target respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(target, sel);
}

static id gusing_dockpager_workspace(void) {
    Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
    if (!workspaceClass) return nil;
    SEL sel = NSSelectorFromString(@"defaultWorkspace");
    if (![workspaceClass respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(workspaceClass, sel);
}

static id gusing_dockpager_appProxy(NSString *bundleID) {
    if (bundleID.length == 0) return nil;
    return gusing_dockpager_call(gusing_dockpager_workspace(), @"applicationProxyForIdentifier:", bundleID);
}

#pragma mark - 应用包信息（不走 LaunchServices，纯文件读取）

static NSString *gusing_dockpager_stringValue(id object) {
    return [object isKindOfClass:[NSString class]] && [(NSString *)object length] > 0 ? object : nil;
}

static NSString *gusing_dockpager_bundlePath(NSString *bundleID) {
    id proxy = gusing_dockpager_appProxy(bundleID);
    if (!proxy) return nil;
    for (NSString *selector in @[@"bundleURL", @"resolvedBundleURL", @"bundleContainerURL", @"containerURL"]) {
        id value = gusing_dockpager_call0(proxy, selector);
        NSString *path = nil;
        if ([value isKindOfClass:[NSURL class]]) path = [(NSURL *)value path];
        else path = gusing_dockpager_stringValue(value);
        if (path.length > 0) return path;
    }
    return nil;
}

static NSDictionary *gusing_dockpager_bundleInfo(NSString *bundlePath) {
    if (bundlePath.length == 0) return nil;
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:
                          [bundlePath stringByAppendingPathComponent:@"Info.plist"]];
    return [info isKindOfClass:[NSDictionary class]] ? info : nil;
}

// SpringBoard 里 LaunchServices 偶尔拿不到 localizedName（返回 nil），
// 这时直接读应用包里的 Info.plist / 本地化 InfoPlist.strings，名称就一定有。
static NSString *gusing_dockpager_localizedNameFromBundle(NSString *bundleID, NSString *bundlePath) {
    NSDictionary *info = gusing_dockpager_bundleInfo(bundlePath);
    if (!info) return nil;

    NSMutableArray<NSString *> *languages = [NSMutableArray array];
    for (NSString *language in [NSLocale preferredLanguages]) {
        if (language.length == 0) continue;
        [languages addObject:language];
        NSString *base = [language componentsSeparatedByString:@"-"].firstObject;
        if (base.length > 0 && ![languages containsObject:base]) [languages addObject:base];
    }
    [languages addObject:@"Base"];

    for (NSString *language in languages) {
        NSString *stringsPath = [[bundlePath stringByAppendingPathComponent:
                                  [language stringByAppendingString:@".lproj"]]
                                 stringByAppendingPathComponent:@"InfoPlist.strings"];
        NSDictionary *strings = [NSDictionary dictionaryWithContentsOfFile:stringsPath];
        if (![strings isKindOfClass:[NSDictionary class]]) continue;
        NSString *name = gusing_dockpager_stringValue(strings[@"CFBundleDisplayName"]);
        if (!name) name = gusing_dockpager_stringValue(strings[@"CFBundleName"]);
        if (name) return name;
    }

    NSString *name = gusing_dockpager_stringValue(info[@"CFBundleDisplayName"]);
    if (!name) name = gusing_dockpager_stringValue(info[@"CFBundleName"]);
    return name;
}

// 图标兜底：直接从应用包里取编译好的 AppIcon PNG（部分系统上私有取图标接口会返回 nil）。
static UIImage *gusing_dockpager_bundleIconImage(NSString *bundleID, NSString *bundlePath) {
    NSDictionary *info = gusing_dockpager_bundleInfo(bundlePath);
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];

    NSDictionary *icons = info[@"CFBundleIcons"];
    if ([icons isKindOfClass:[NSDictionary class]]) {
        NSDictionary *primary = icons[@"CFBundlePrimaryIcon"];
        if ([primary isKindOfClass:[NSDictionary class]]) {
            NSArray *files = primary[@"CFBundleIconFiles"];
            if ([files isKindOfClass:[NSArray class]]) {
                // 数组里最后一个通常是最大尺寸。
                for (NSString *file in [files reverseObjectEnumerator]) {
                    if ([file isKindOfClass:[NSString class]] && file.length > 0) [candidates addObject:file];
                }
            }
            NSString *name = gusing_dockpager_stringValue(primary[@"CFBundleIconName"]);
            if (name) [candidates addObject:name];
        }
    }
    NSString *iconFile = gusing_dockpager_stringValue(info[@"CFBundleIconFile"]);
    if (iconFile) [candidates addObject:iconFile];
    [candidates addObject:@"AppIcon60x60"];

    for (NSString *name in candidates) {
        for (NSString *suffix in @[@"@3x.png", @"@2x.png", @".png", @""]) {
            NSString *file = [bundlePath stringByAppendingPathComponent:[name stringByAppendingString:suffix]];
            UIImage *image = [UIImage imageWithContentsOfFile:file];
            if (image) return image;
        }
    }
    return nil;
}

#pragma mark - 图标

static CGFloat gusing_dockpager_screenScale(void) {
    CGFloat scale = [UIScreen mainScreen].scale;
    return scale > 0.0 ? scale : 3.0;
}

static CGFloat gusing_dockpager_pixelWidth(UIImage *image) {
    return image ? image.size.width * image.scale : 0.0;
}

// 图标统一裁成系统圆角（比例为 iOS 图标实际圆角），避免私有接口返回直角原图。
// 显式按屏幕倍数渲染：不依赖 UIGraphicsImageRendererFormat 的默认 scale，
// 否则一旦拿到 1x 的格式，180px 的位图会被存成 60px，Dock 上再放大就发糊。
static UIImage *gusing_dockpager_maskedIcon(UIImage *image, CGSize size) {
    if (!image || size.width <= 1.0 || size.height <= 1.0) return image;
    CGFloat scale = gusing_dockpager_screenScale();

    UIGraphicsImageRendererFormat *format = [[UIGraphicsImageRendererFormat alloc] init];
    format.scale = scale;
    format.opaque = NO;

    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        CGContextRef cg = context.CGContext;
        // 源图正好是目标像素数时走高质量插值，缩放不明显失真。
        CGContextSetInterpolationQuality(cg, kCGInterpolationHigh);
        CGFloat radius = size.width * 0.2237;
        UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, 0, size.width, size.height)
                                                      cornerRadius:radius];
        [path addClip];
        [image drawInRect:CGRectMake(0, 0, size.width, size.height)];
    }];
}

// 每拿到一张就比一次：够「needed 像素」就立刻返回，避免为一个图标连发好几次 IPC。
// 以前是「谁先返回就用谁」——LS 的 iconDataForVariant 经常只给 60px 的小图，
// 画到 60pt（180px）就成了放大模糊，这正是 Dock 看着比原生糊的原因。
static UIImage *gusing_dockpager_considerIcon(UIImage *image, UIImage **largest, CGFloat needed) {
    if (!image) return nil;
    if (!*largest || gusing_dockpager_pixelWidth(image) > gusing_dockpager_pixelWidth(*largest)) {
        *largest = image;
    }
    return gusing_dockpager_pixelWidth(image) + 0.5 >= needed ? image : nil;
}

static UIImage *gusing_dockpager_bestRawIcon(NSString *bundleID, CGFloat needed) {
    CGFloat scale = gusing_dockpager_screenScale();
    UIImage *largest = nil;
    UIImage *hit = nil;

    // 1. SpringBoard 私有接口：直接按屏幕倍数要图，正常就是 180px 的原始图标。
    SEL sel = NSSelectorFromString(@"_applicationIconImageForBundleIdentifier:format:scale:");
    if ([UIImage respondsToSelector:sel]) {
        typedef UIImage *(*IconFn)(id, SEL, id, int, CGFloat);
        for (int format = 0; format <= 2; format++) {
            @try {
                hit = gusing_dockpager_considerIcon(
                    ((IconFn)objc_msgSend)([UIImage class], sel, bundleID, format, scale), &largest, needed);
            } @catch (NSException *exception) {
                gusing_dockpager_log(@"[DockPager] 私有图标接口 format %d 异常 %@", format, exception.name);
            }
            if (hit) return hit;
        }
    }

    // 2. LaunchServices 图标数据：变体越大通常越清晰，逐个试到够用为止。
    id proxy = gusing_dockpager_appProxy(bundleID);
    SEL dataSel = NSSelectorFromString(@"iconDataForVariant:");
    if (proxy && [proxy respondsToSelector:dataSel]) {
        for (int variant = 0; variant <= 3; variant++) {
            @try {
                NSData *data = ((id (*)(id, SEL, int))objc_msgSend)(proxy, dataSel, variant);
                if ([data isKindOfClass:[NSData class]]) {
                    hit = gusing_dockpager_considerIcon([UIImage imageWithData:data], &largest, needed);
                }
            } @catch (NSException *exception) {
                gusing_dockpager_log(@"[DockPager] 图标数据 variant %d 异常 %@", variant, exception.name);
            }
            if (hit) return hit;
        }
    }

    // 3. 应用包内的 AppIcon PNG（@3x 优先），整条链不依赖图标服务。
    hit = gusing_dockpager_considerIcon(
        gusing_dockpager_bundleIconImage(bundleID, gusing_dockpager_bundlePath(bundleID)), &largest, needed);
    if (hit) return hit;

    // 一张都不够大：退回最大的，至少不会比原来的链路更糊。
    return largest;
}

UIImage *gusing_dockpager_iconImage(NSString *bundleID, CGSize size) {
    if (bundleID.length == 0 || size.width <= 1.0) return nil;
    NSString *key = gusing_dockpager_iconKey(bundleID, size);
    UIImage *cached = [gusing_dockpager_iconCache() objectForKey:key];
    if (cached) return cached;

    CGFloat needed = size.width * gusing_dockpager_screenScale();
    UIImage *image = gusing_dockpager_bestRawIcon(bundleID, needed);
    if (image && gusing_dockpager_pixelWidth(image) + 0.5 < needed) {
        // 所有通道都只有小图：记一条日志，方便判断是哪个 App 的图标资源本身不够。
        gusing_dockpager_log(@"[DockPager] 图标分辨率不足 %@：源 %.0fpx / 需要 %.0fpx",
                             bundleID, gusing_dockpager_pixelWidth(image), needed);
    }
    image = gusing_dockpager_maskedIcon(image, size);
    if (image) [gusing_dockpager_iconCache() setObject:image forKey:key];
    @synchronized (gusing_dockpager_iconAttempts()) {
        [gusing_dockpager_iconAttempts() addObject:key];
    }
    return image;
}

// 只查缓存、绝不发 IPC：供主线程的文件夹缩略图与弹出面板使用。
UIImage *gusing_dockpager_cachedIcon(NSString *bundleID, CGSize size) {
    if (bundleID.length == 0 || size.width <= 1.0) return nil;
    return [gusing_dockpager_iconCache() objectForKey:gusing_dockpager_iconKey(bundleID, size)];
}

#pragma mark - 应用名

static NSString *gusing_dockpager_resolveAppName(NSString *bundleID) {
    id proxy = gusing_dockpager_appProxy(bundleID);
    NSString *name = gusing_dockpager_stringValue(gusing_dockpager_call0(proxy, @"localizedName"));
    if (!name) name = gusing_dockpager_stringValue(gusing_dockpager_call0(proxy, @"itemName"));
    if (name) return name;
    return gusing_dockpager_localizedNameFromBundle(bundleID, gusing_dockpager_bundlePath(bundleID));
}

// 空串 = 「查过了但没有」，避免把 bundle id 当成名字长期缓存下来（那会让面板永远显示 id）。
NSString *gusing_dockpager_cachedAppName(NSString *bundleID) {
    if (bundleID.length == 0) return nil;
    NSString *cached = [gusing_dockpager_nameCache() objectForKey:bundleID];
    return cached.length > 0 ? cached : nil;
}

NSString *gusing_dockpager_appName(NSString *bundleID) {
    if (bundleID.length == 0) return @"";
    NSString *cached = [gusing_dockpager_nameCache() objectForKey:bundleID];
    if (cached) return cached.length > 0 ? cached : bundleID;

    NSString *name = gusing_dockpager_resolveAppName(bundleID);
    [gusing_dockpager_nameCache() setObject:(name ?: @"") forKey:bundleID];
    return name ?: bundleID;
}

// 主线程专用：直接问 SpringBoard 的图标模型，拿到的就是桌面上显示的那个名字，
// 本地化、重命名（例如「设置」）都和原生完全一致。
NSString *gusing_dockpager_liveAppName(NSString *bundleID) {
    if (bundleID.length == 0) return nil;
    @try {
        Class controllerClass = NSClassFromString(@"SBIconController");
        if (!controllerClass) return nil;
        SEL sharedSel = NSSelectorFromString(@"sharedInstance");
        if (![controllerClass respondsToSelector:sharedSel]) return nil;
        id controller = ((id (*)(id, SEL))objc_msgSend)(controllerClass, sharedSel);
        id model = gusing_dockpager_call0(controller, @"iconModel");
        id icon = gusing_dockpager_call(model, @"applicationIconForBundleIdentifier:", bundleID);
        if (!icon) icon = gusing_dockpager_call(model, @"leafIconForIdentifier:", bundleID);
        NSString *name = gusing_dockpager_stringValue(gusing_dockpager_call0(icon, @"displayName"));
        if (name.length > 0) {
            [gusing_dockpager_nameCache() setObject:name forKey:bundleID];
            return name;
        }
    } @catch (NSException *exception) {
        gusing_dockpager_log(@"[DockPager] 取原生名称异常 %@: %@", bundleID, exception.name);
    }
    return nil;
}

void gusing_dockpager_cacheAppName(NSString *bundleID, NSString *name) {
    if (bundleID.length == 0 || name.length == 0) return;
    if ([name isEqualToString:bundleID]) return;   // 别把 id 当名字缓存
    [gusing_dockpager_nameCache() setObject:name forKey:bundleID];
}

BOOL gusing_dockpager_iconsReady(NSArray<NSString *> *bundleIDs, CGSize size) {
    if (bundleIDs.count == 0) return NO;
    for (NSString *bundleID in bundleIDs) {
        if (![gusing_dockpager_nameCache() objectForKey:bundleID]) return NO;
        NSString *key = gusing_dockpager_iconKey(bundleID, size);
        if ([gusing_dockpager_iconCache() objectForKey:key]) continue;
        @synchronized (gusing_dockpager_iconAttempts()) {
            if ([gusing_dockpager_iconAttempts() containsObject:key]) continue;
        }
        return NO;
    }
    return YES;
}

void gusing_dockpager_prefetchIcons(NSArray<NSString *> *bundleIDs, CGSize size, void (^completion)(void)) {
    NSArray *ids = [bundleIDs copy];
    dispatch_async(gusing_dockpager_prefetchQueue(), ^{
        @autoreleasepool {
            for (NSString *bundleID in ids) {
                @try {
                    gusing_dockpager_iconImage(bundleID, size);
                    gusing_dockpager_appName(bundleID);
                } @catch (NSException *exception) {
                    gusing_dockpager_log(@"预取 %@ 异常: %@", bundleID, exception.name);
                }
            }
        }
        if (completion) dispatch_async(dispatch_get_main_queue(), completion);
    });
}

void gusing_dockpager_loadAppInfo(NSArray<NSString *> *bundleIDs,
                                  CGSize size,
                                  void (^progress)(NSString *bundleID, UIImage *icon, NSString *name),
                                  void (^completion)(void)) {
    NSArray *ids = [bundleIDs copy];
    if (ids.count == 0) {
        if (completion) dispatch_async(dispatch_get_main_queue(), completion);
        return;
    }
    dispatch_async(gusing_dockpager_prefetchQueue(), ^{
        for (NSString *bundleID in ids) {
            @autoreleasepool {
                UIImage *icon = nil;
                NSString *name = nil;
                @try {
                    icon = gusing_dockpager_iconImage(bundleID, size);
                    name = gusing_dockpager_appName(bundleID);
                } @catch (NSException *exception) {
                    gusing_dockpager_log(@"[DockPager] 读取 %@ 异常: %@", bundleID, exception.name);
                }
                if (progress) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        progress(bundleID, icon, name);
                    });
                }
            }
        }
        if (completion) dispatch_async(dispatch_get_main_queue(), completion);
    });
}

#pragma mark - 启动

static NSString *gusing_dockpager_lastLaunchBundleID = nil;
static CFTimeInterval gusing_dockpager_lastLaunchTime = 0;

static dispatch_queue_t gusing_dockpager_launchQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        queue = dispatch_queue_create("com.gusing.dockpager.launch", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

// 走系统自己的「点图标启动」通道。
//
// 这是原生 Dock 点击走的同一条路：SpringBoard 会做图标抬起、App 缩放展开的转场，
// 也走正常的 launch 事务，所以别的插件（图标主题、启动动画、快捷菜单类）都能感知到。
//
// 老实现直接调 LSApplicationWorkspace -openApplicationWithBundleID:，那是「从后台/
// 从资源库拉起」的入口：没有 Dock 的启动动画不说，它还是同步 XPC，在 SpringBoard
// 主线程上调等于自己等自己 —— 真机日志实测卡 10011ms 才返回 NO（App 最终还是起来了，
// 但用户体感就是「点了半天没反应」）。
static BOOL gusing_dockpager_launchNatively(NSString *bundleID) {
    if (bundleID.length == 0) return NO;
    if (![NSThread isMainThread]) return NO;
    @try {
        Class controllerClass = NSClassFromString(@"SBIconController");
        if (!controllerClass) return NO;
        SEL sharedSel = NSSelectorFromString(@"sharedInstance");
        if (![controllerClass respondsToSelector:sharedSel]) return NO;
        id controller = ((id (*)(id, SEL))objc_msgSend)((id)controllerClass, sharedSel);
        if (!controller) return NO;

        // 找图标对象：launchIcon: 要的是 SBIcon，不是 bundle id。
        id model = ((id (*)(id, SEL))objc_msgSend)(controller, NSSelectorFromString(@"iconModel"));
        id icon = nil;
        for (NSString *name in @[@"applicationIconForBundleIdentifier:",
                                 @"expectedIconForDisplayIdentifier:",
                                 @"iconForIdentifier:",
                                 @"leafIconForIdentifier:"]) {
            SEL sel = NSSelectorFromString(name);
            if (![model respondsToSelector:sel]) continue;
            icon = ((id (*)(id, SEL, id))objc_msgSend)(model, sel, bundleID);
            if (icon) break;
        }
        if (!icon) return NO;

        // 方法名在版本间有差别，按顺序试；第一个能用的就够。
        struct { const char *name; int argc; } candidates[] = {
            {"launchIcon:", 1},
            {"launchIcon:animated:", 2},
            {"launchIcon:fromLocation:", 2},
            {"launchIcon:fromLocation:options:", 3},
        };
        for (NSUInteger i = 0; i < sizeof(candidates) / sizeof(candidates[0]); i++) {
            SEL sel = NSSelectorFromString(@(candidates[i].name));
            if (![controller respondsToSelector:sel]) continue;
            switch (candidates[i].argc) {
                case 1:
                    ((void (*)(id, SEL, id))objc_msgSend)(controller, sel, icon);
                    break;
                case 2:
                    // 第二个参数：bool / 枚举都当 0 传，语义是「默认、带动画」。
                    ((void (*)(id, SEL, id, long long))objc_msgSend)(controller, sel, icon, 0LL);
                    break;
                default:
                    ((void (*)(id, SEL, id, long long, long long))objc_msgSend)(controller, sel, icon, 0LL, 0LL);
                    break;
            }
            gusing_dockpager_log(@"[DockPager] 原生启动 %@（SBIconController -%@）",
                                 bundleID, @(candidates[i].name));
            return YES;
        }
        gusing_dockpager_log(@"[DockPager] SBIconController 上没有启动方法，退回 LaunchServices");
        return NO;
    } @catch (NSException *exception) {
        gusing_dockpager_log(@"[DockPager] 原生启动异常 %@: %@", exception.name, exception.reason);
        return NO;
    }
}

static void gusing_dockpager_launchNow(NSString *bundleID) {
    CFTimeInterval start = CACurrentMediaTime();

    @try {
        id workspace = gusing_dockpager_workspace();
        SEL open = NSSelectorFromString(@"openApplicationWithBundleID:");
        if (workspace && [workspace respondsToSelector:open]) {
            BOOL ok = ((BOOL (*)(id, SEL, id))objc_msgSend)(workspace, open, bundleID);
            gusing_dockpager_log(@"[DockPager] launch LS ok=%d 用时 %.0fms %@",
                                 ok, (CACurrentMediaTime() - start) * 1000.0, bundleID);
            return;
        }
        gusing_dockpager_log(@"[DockPager] 没有可用的启动通道: %@", bundleID);
    } @catch (NSException *exception) {
        gusing_dockpager_log(@"[DockPager] launch 异常 %@: %@ (%@)", bundleID, exception.name, exception.reason);
    }
}

void gusing_dockpager_launch(NSString *bundleID) {
    if (bundleID.length == 0) return;

    // 连点保护：同一次点击在 1.5s 内只处理一次，避免重复发起启动事务。
    CFTimeInterval now = CACurrentMediaTime();
    if ([gusing_dockpager_lastLaunchBundleID isEqualToString:bundleID]
        && now - gusing_dockpager_lastLaunchTime < 1.5) {
        return;
    }
    gusing_dockpager_lastLaunchBundleID = [bundleID copy];
    gusing_dockpager_lastLaunchTime = now;

    // 首选：系统原生的图标启动（有转场、别的插件也看得见）。
    // 必须在主线程调，所以放在后台队列之前先试一次。
    if ([NSThread isMainThread] && gusing_dockpager_launchNatively(bundleID)) {
        return;
    }

    // 兜底：LaunchServices。openApplicationWithBundleID: 是同步 XPC，
    // 在 SpringBoard 主线程上调等于自己等自己（真机实测卡满 10 秒超时），
    // 只能丢到后台队列去发。App 最终也能起来，只是没有转场、慢。
    dispatch_async(gusing_dockpager_launchQueue(), ^{
        @autoreleasepool {
            gusing_dockpager_launchNow(bundleID);
        }
    });
}
