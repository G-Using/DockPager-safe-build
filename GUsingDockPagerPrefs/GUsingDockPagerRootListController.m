#import "GUsingDockPagerRootListController.h"
#import "GUsingDockPagerPreferences.h"
#import <Preferences/PSSpecifier.h>
#import <UIKit/UIKit.h>

// 设置面板管理 Dock 容量与左右翻页。
//
// 1.7.1：删掉「勾选 Dock 里的 App」—— 那个页面靠插件替用户搬图标，实测搬不进去，
// 而且搬的过程会让图标乱跳。现在 Dock 内容完全交回系统：长按拖进去、长按移出，
// 插件只负责「装得下 + 能翻页」。
@implementation GUsingDockPagerRootListController

- (NSMutableArray *)specifiers {
    if (!_specifiers) {
        NSMutableArray *items = [[self loadSpecifiersFromPlistName:@"GUsingDockPagerRoot"
                                                           target:self] mutableCopy];

        for (PSSpecifier *item in items) {
            id label = [item propertyForKey:@"label"];
            if (![label isKindOfClass:[NSString class]]) continue;
            if ([label isEqualToString:@"Dock"]) {
                // 不点进去也能看到现在一屏几个，顺带写清怎么加、怎么删。
                [item setProperty:[self gusing_dockpager_displayDescription] forKey:@"footerText"];
            } else if ([label isEqualToString:@"关于我们"]) {
                [item setProperty:[NSString stringWithFormat:
                        @"软件源：%@\n点下面「复制源地址」，再到 Sileo →「软件源」→ 右上角 + → 粘贴添加。",
                        GUsingDockPagerRepositoryURL]
                        forKey:@"footerText"];
            }
        }

        // 1.7.65：诊断报告「点一下就复制」。
        //
        // 以前只能让用户去 /var/mobile/Library/Logs 里翻 txt，太难了。
        // 现在面板里一个按钮：发通知让 SpringBoard 当场生成最新报告 → 复制进系统剪贴板，
        // 用户回聊天窗口粘贴即可。
        // 顺序很关键：按钮归属它前面最近的那个分组，所以「复制源地址」必须先加，
        // 然后才是「诊断」分组 —— 否则两个按钮会一起掉进「诊断」里，
        // 「关于我们」就剩一个空分组。
        [self gusing_dockpager_addButton:@"复制源地址" action:@selector(gusing_dockpager_copyRepository:) to:items];

        PSSpecifier *diagGroup = [PSSpecifier groupSpecifierWithName:@"诊断"];
        [diagGroup setProperty:@"Dock 显示不对时，点下面「复制诊断报告」，"
                  @"然后直接粘贴到聊天窗口发给我。\n"
                  @"报告里有：插件版本、系统与机型、你的设置、当前几何（页宽 / 每格格宽 / 列数 / 偏移）、"
                  @"每个图标的坐标与偏差、最近 400 行事件。"
                  forKey:@"footerText"];
        [items addObject:diagGroup];
        [self gusing_dockpager_addButton:@"复制诊断报告" action:@selector(gusing_dockpager_copyDiagnostics:) to:items];
        _specifiers = items;
    }
    return _specifiers;
}

- (NSString *)gusing_dockpager_displayDescription {
    NSDictionary *prefs = gusing_dockpager_readPreferences();

    NSInteger count = 0;
    id snapshot = prefs[GUsingDockPagerDockSnapshot];
    if ([snapshot isKindOfClass:[NSArray class]]) count = (NSInteger)[(NSArray *)snapshot count];

    return [NSString stringWithFormat:
            @"Dock 里现在是 %ld 个 App。\n"
            @"加 App：长按桌面图标，直接拖进 Dock 松手 —— 和系统原生一样，插件不插手。\n"
            @"减 App：长按 Dock 里的图标 → 「移除 App」→「从 Dock 移除」。\n"
            @"插件只做两件事：让 Dock 装得下（不再卡在第 4 个），以及左右滑动翻页。\n"
            @"「Dock 显示个数」= 一页摆几个（4 / 5 / 6）。打开下面的翻页开关后，"
            @"超出一页的 App 会进第 2、3 页，在 Dock 上左右滑动就能看到。\n"
            @"改完 2 秒内生效，不用注销。",
            (long)count];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // 从「Dock 显示个数」返回时脚注要显示新的个数，所以每次出现都重建一次。
    _specifiers = nil;
    [self reloadSpecifiers];
}

- (void)gusing_dockpager_addButton:(NSString *)title action:(SEL)action to:(NSMutableArray *)items {
    PSSpecifier *item = [PSSpecifier preferenceSpecifierNamed:title target:self
                          set:nil get:nil detail:nil cell:PSButtonCell edit:nil];
    item.buttonAction = action;
    [items addObject:item];
}

- (id)readPreferenceValue:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    if (key.length == 0) return nil;
    return gusing_dockpager_readPreferences()[key] ?: [specifier propertyForKey:@"default"];
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    if (key.length == 0) return;
    NSError *error = nil;
    if (!gusing_dockpager_writePreference(key, value, &error)) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"设置未保存"
            message:error.localizedDescription ?: @"请检查配置文件路径和写入权限。"
            preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        [self reloadSpecifiers];
        return;
    }
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [weakSelf reloadSpecifiers];
    });
}

- (NSArray<NSString *> *)gusing_dockpager_reportPaths {
    return @[
        @"/var/mobile/Library/Preferences/com.gusing.dockpager.report.txt",
        @"/var/jb/var/mobile/Library/Preferences/com.gusing.dockpager.report.txt",
        @"/var/mobile/Library/Logs/DockPager诊断报告.txt",
        @"/var/jb/var/mobile/Library/Logs/DockPager诊断报告.txt",
        @"/var/mobile/Media/DockPager诊断报告.txt",
    ];
}

- (NSString *)gusing_dockpager_latestReport {
    NSString *best = nil;
    NSDate *bestDate = nil;
    for (NSString *path in [self gusing_dockpager_reportPaths]) {
        NSDictionary *attributes = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:NULL];
        if (!attributes) continue;
        NSString *text = [NSString stringWithContentsOfFile:path
                                                   encoding:NSUTF8StringEncoding error:NULL];
        if (text.length == 0) continue;
        NSDate *date = attributes[NSFileModificationDate] ?: [NSDate distantPast];
        if (!bestDate || [date compare:bestDate] == NSOrderedDescending) {
            best = text;
            bestDate = date;
        }
    }
    return best;
}

- (void)gusing_dockpager_copyDiagnostics:(id)sender {
    // 1. 请 SpringBoard 当场生成一份最新的（它写完会顺手写进面板能读的那份文件）；
    //    正常 0.3 秒内完成，这里等 0.9 秒再读，兜住慢一拍的情况。
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR("com.gusing.dockpager.copy-report"),
                                         NULL, NULL, true);

    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.9 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        NSString *report = [weakSelf gusing_dockpager_latestReport];
        if (report.length == 0) {
            UIAlertController *alert = [UIAlertController
                alertControllerWithTitle:@"还没有报告"
                message:@"插件还没生成过诊断报告。\n先回桌面，在 Dock 上左右滑一下（或拖动一个图标），再回来点一次。"
                preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"好"
                                                      style:UIAlertActionStyleDefault handler:nil]];
            [weakSelf presentViewController:alert animated:YES completion:nil];
            return;
        }

        [UIPasteboard generalPasteboard].string = report;

        NSUInteger bytes = [report lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
        NSUInteger lines = [[report componentsSeparatedByString:@"\n"] count];
        NSString *version = @"?";
        for (NSString *line in [report componentsSeparatedByString:@"\n"]) {
            if ([line hasPrefix:@"插件版本:"]) {
                version = [[line substringFromIndex:5]
                    stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
                break;
            }
        }
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"诊断报告已复制"
            message:[NSString stringWithFormat:
                     @"版本 %@，%lu 行，%.1f KB。\n\n"
                     @"回到聊天窗口，长按输入框点「粘贴」，直接发给我就行。",
                     version, (unsigned long)lines, bytes / 1024.0]
            preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好"
                                                  style:UIAlertActionStyleDefault handler:nil]];
        [weakSelf presentViewController:alert animated:YES completion:nil];
    });
}

- (void)gusing_dockpager_copyRepository:(id)sender {
    UIPasteboard *pasteboard = [UIPasteboard generalPasteboard];
    pasteboard.string = GUsingDockPagerRepositoryURL;

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"已复制源地址"
        message:[NSString stringWithFormat:@"%@\n\n打开 Sileo →「软件源」→ 右上角 + → 粘贴后点「添加源」。", GUsingDockPagerRepositoryURL]
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end
