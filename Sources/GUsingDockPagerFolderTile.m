#import "GUsingDockPagerFolderTile.h"
#import "GUsingDockPagerIconProvider.h"
#import "GUsingDockPagerNativeIcon.h"
#import "GUsingDockPagerTileControl.h"

// 文件夹缩略图：外框 + 最多 9 个小图标，全部用已缓存的整尺寸图标缩绘，
// 不再为「小尺寸」额外发一次取图标 IPC。
static NSCache<NSString *, UIImage *> *gusing_dockpager_folderImageCache(void) {
    static NSCache *cache;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cache = [[NSCache alloc] init];
        cache.countLimit = 32;
    });
    return cache;
}

static UIImage *gusing_dockpager_folderImage(NSString *folderID,
                                            NSArray<NSString *> *apps,
                                            CGSize size,
                                            CGSize iconSize) {
    if (size.width < 1.0 || size.height < 1.0) return nil;

    NSString *key = [NSString stringWithFormat:@"%@|%@|%.0fx%.0f",
                     folderID ?: @"", [(apps ?: @[]) componentsJoinedByString:@","], size.width, size.height];
    UIImage *cached = [gusing_dockpager_folderImageCache() objectForKey:key];
    if (cached) return cached;

    CGFloat side = size.width;
    CGFloat radius = side * 0.2237;
    CGFloat inset = side * 0.115;
    CGFloat gap = side * 0.052;
    CGFloat cell = (side - inset * 2.0 - gap * 2.0) / 3.0;
    CGFloat cellRadius = cell * 0.2237;

    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.opaque = NO;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:format];
    UIImage *image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        CGContextRef cg = context.CGContext;

        // 半透明底板，和系统文件夹图标的观感接近，深浅壁纸下都能看清。
        UIBezierPath *background = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, 0, side, size.height)
                                                            cornerRadius:radius];
        [[UIColor colorWithWhite:0.42 alpha:0.55] setFill];
        [background fill];

        NSUInteger limit = MIN(apps.count, (NSUInteger)9);
        for (NSUInteger index = 0; index < limit; index++) {
            NSUInteger row = index / 3;
            NSUInteger column = index % 3;
            CGRect rect = CGRectMake(inset + column * (cell + gap), inset + row * (cell + gap), cell, cell);
            UIBezierPath *clip = [UIBezierPath bezierPathWithRoundedRect:rect cornerRadius:cellRadius];

            UIImage *icon = gusing_dockpager_cachedIcon(apps[index], iconSize);
            if (icon) {
                CGContextSaveGState(cg);
                [clip addClip];
                [icon drawInRect:rect];
                CGContextRestoreGState(cg);
            } else {
                [[UIColor colorWithWhite:0.62 alpha:0.9] setFill];
                [clip fill];
            }
        }
    }];

    if (image) [gusing_dockpager_folderImageCache() setObject:image forKey:key];
    return image;
}

@interface GUsingDockPagerFolderTile ()
@property (nonatomic, copy, readwrite) NSString *gusing_dockpager_folderID;
@property (nonatomic, copy, readwrite) NSString *gusing_dockpager_folderName;
@property (nonatomic, copy, readwrite) NSArray<NSString *> *gusing_dockpager_apps;
@property (nonatomic, strong) UIImageView *gusing_dockpager_imageView;
@property (nonatomic, assign) CGSize gusing_dockpager_iconSize;
// 系统给的那个文件夹图标视图（SBFolderIcon 的 SBIconView），里面就是原生九宫格。
@property (nonatomic, strong) UIView *gusing_dockpager_nativeView;
@end

@implementation GUsingDockPagerFolderTile

+ (instancetype)gusing_dockpager_tileWithItem:(NSDictionary *)item iconSize:(CGSize)iconSize {
    CGSize size = (iconSize.width > 1.0 && iconSize.height > 1.0) ? iconSize : CGSizeMake(60, 60);
    GUsingDockPagerFolderTile *tile = [[self alloc] initWithFrame:CGRectMake(0, 0, size.width, size.height)];
    [tile gusing_dockpager_configureWithItem:item iconSize:size];
    return tile;
}

- (void)gusing_dockpager_configureWithItem:(NSDictionary *)item iconSize:(CGSize)iconSize {
    _gusing_dockpager_folderID = [item[@"id"] copy];
    _gusing_dockpager_folderName = [item[@"name"] copy] ?: @"文件夹";
    _gusing_dockpager_apps = [item[@"apps"] copy] ?: @[];
    _gusing_dockpager_iconSize = iconSize;

    self.backgroundColor = [UIColor clearColor];
    self.isAccessibilityElement = YES;
    self.accessibilityTraits = UIAccessibilityTraitButton;
    self.accessibilityLabel = [NSString stringWithFormat:@"%@，文件夹，%lu 个应用",
                               _gusing_dockpager_folderName, (unsigned long)_gusing_dockpager_apps.count];

    // 优先用系统原生的文件夹图标（它自己把里面的 App 画成九宫格），
    // 造不出来时再退回自己缩绘的那张。
    UIView *nativeView = gusing_dockpager_nativeIconView(@"folder", _gusing_dockpager_folderID, iconSize);
    if (nativeView) {
        _gusing_dockpager_nativeView = nativeView;
        [self addSubview:nativeView];
        return;
    }

    _gusing_dockpager_imageView = [[UIImageView alloc] initWithFrame:self.bounds];
    _gusing_dockpager_imageView.contentMode = UIViewContentModeScaleAspectFit;
    _gusing_dockpager_imageView.userInteractionEnabled = NO;
    _gusing_dockpager_imageView.image = gusing_dockpager_folderImage(_gusing_dockpager_folderID,
                                                                     _gusing_dockpager_apps,
                                                                     iconSize, iconSize);
    [self addSubview:_gusing_dockpager_imageView];

    [self gusing_dockpager_scheduleThumbnailRefresh];
}

// 缩略图只读缓存，缓存冷的时候里面是灰块。这里补一次后台加载，
// 取到后重画九宫格，Dock 上的文件夹图标就会从灰块变成真实小图标。
- (void)gusing_dockpager_scheduleThumbnailRefresh {
    NSArray<NSString *> *apps = self.gusing_dockpager_apps;
    if (apps.count == 0) return;

    BOOL missing = NO;
    NSUInteger limit = MIN(apps.count, (NSUInteger)9);
    for (NSUInteger index = 0; index < limit; index++) {
        if (!gusing_dockpager_cachedIcon(apps[index], self.gusing_dockpager_iconSize)) {
            missing = YES;
            break;
        }
    }
    if (!missing) return;

    __weak typeof(self) weakSelf = self;
    gusing_dockpager_loadAppInfo(apps, self.gusing_dockpager_iconSize, nil, ^{
        GUsingDockPagerFolderTile *tile = weakSelf;
        if (!tile) return;
        [gusing_dockpager_folderImageCache() removeAllObjects];
        tile.gusing_dockpager_imageView.image = gusing_dockpager_folderImage(tile.gusing_dockpager_folderID,
                                                                            tile.gusing_dockpager_apps,
                                                                            tile.gusing_dockpager_iconSize,
                                                                            tile.gusing_dockpager_iconSize);
    });
}


- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    // 同上：self.alpha 留给 Dock 做「属于这一屏的程度」，高亮只压暗缩略图。
    CGFloat target = highlighted ? 0.55 : 1.0;
    [UIView animateWithDuration:0.12 delay:0 options:UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        self.gusing_dockpager_imageView.alpha = target;
        self.gusing_dockpager_nativeView.alpha = target;
    } completion:nil];
}

@end
