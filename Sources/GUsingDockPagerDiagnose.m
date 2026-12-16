#import "GUsingDockPagerDiagnose.h"
#import "GUsingDockPagerConfig.h"
#import "GUsingDockPagerLog.h"
#import "GUsingDockPagerVersion.h"

#import <sys/utsname.h>
#import <UIKit/UIKit.h>
#import <string.h>

// ---------------------------------------------------------------------------
// 1.7.44 自带诊断
//
// 设计原则：
//   · 全程 @try/@catch + @synchronized，任何一步失败都只影响报告，绝不把异常
//     带回 SpringBoard（这条比报告本身重要）；
//   · 报告是纯文本，键值行固定格式，我可以直接用脚本解析；
//   · 只在主线程写文件，单份 ~40KB，5 秒一次，不会拖慢主屏。
// ---------------------------------------------------------------------------

static NSMutableArray<NSString *> *GPDiagRing = nil;
static const NSUInteger GPDiagRingCap = 600;
static id GPDiagLock = nil;
static NSDateFormatter *GPDiagClock = nil;
static NSTimeInterval GPDiagLastLiveWrite = 0;
static NSTimeInterval GPDiagLastManualCheck = 0;
static NSUInteger GPDiagFlightToken = 0;
static BOOL GPDiagDumpedThisFlight = NO;

static id GPDiagLockObject(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        GPDiagLock = [[NSObject alloc] init];
    });
    return GPDiagLock;
}

static NSMutableArray<NSString *> *GPDiagBuffer(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        GPDiagRing = [NSMutableArray arrayWithCapacity:GPDiagRingCap];
    });
    return GPDiagRing;
}

static NSDateFormatter *GPDiagClockFormatter(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        GPDiagClock = [[NSDateFormatter alloc] init];
        GPDiagClock.dateFormat = @"HH:mm:ss.SSS";
    });
    return GPDiagClock;
}

static NSString *GPDiagLogDirectory(void) {
    return @"/var/mobile/Library/Logs";
}

static NSString *GPDiagLivePath(void) {
    return [GPDiagLogDirectory() stringByAppendingPathComponent:@"DockPager诊断报告.txt"];
}

static NSString *GPDiagMediaPath(void) {
    return @"/var/mobile/Media/DockPager诊断报告.txt";
}

// 1.7.65：**设置面板能读到的那一份**。
//
// 设置面板（Preferences 进程）读不到 /var/mobile/Library/Logs，但它本来就在读
// /var/mobile/Library/Preferences 下的配置 plist，这个目录一定可读。
// 所以每次生成报告时顺手往那儿写一份纯文本，面板点「复制诊断报告」直接拿这份。
static NSArray<NSString *> *GPDiagSharedCopyCandidates(void) {
    return @[
        @"/var/mobile/Library/Preferences/com.gusing.dockpager.report.txt",
        @"/var/jb/var/mobile/Library/Preferences/com.gusing.dockpager.report.txt",
    ];
}

static void GPDiagWriteSharedCopy(NSData *data) {
    if (data.length == 0) return;
    for (NSString *path in GPDiagSharedCopyCandidates()) {
        NSString *directory = [path stringByDeletingLastPathComponent];
        NSFileManager *manager = [NSFileManager defaultManager];
        BOOL isDir = NO;
        if (!([manager fileExistsAtPath:directory isDirectory:&isDir] && isDir)) continue;
        if ([data writeToFile:path atomically:YES]) return;
    }
}

static NSString *GPDiagManualTriggerPath(void) {
    return [GPDiagLogDirectory() stringByAppendingPathComponent:@"DockPager.dump"];
}

static void GPDiagEnsureDirectory(NSString *directory) {
    NSFileManager *manager = [NSFileManager defaultManager];
    BOOL isDirectory = NO;
    if ([manager fileExistsAtPath:directory isDirectory:&isDirectory] && isDirectory) return;
    [manager createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:NULL];
}

static NSString *GPDiagDeviceLine(void) {
    NSString *system = [NSString stringWithFormat:@"%@ %@",
                        [[NSProcessInfo processInfo] operatingSystemVersionString] ?: @"?",
                        @""];
    struct utsname info;
    NSString *machine = @"?";
    if (uname(&info) == 0) machine = [NSString stringWithUTF8String:info.machine] ?: @"?";
    return [NSString stringWithFormat:@"系统: %@ / %@", system, machine];
}

static NSString *GPDiagSettingsLine(void) {
    @try {
        GUsingDockPagerConfig *config = [GUsingDockPagerConfig gusing_dockpager_shared];
        return [NSString stringWithFormat:
                @"设置: 启用=%@ 每页=%lu 图标=%.2f× 翻页=%@ 原生Dock=%@",
                [config gusing_dockpager_isEnabled] ? @"YES" : @"NO",
                (unsigned long)[config gusing_dockpager_perPage],
                (double)[config gusing_dockpager_iconScale],
                [config gusing_dockpager_paging] ? @"ON" : @"OFF",
                [config gusing_dockpager_nativeDockMode] ? @"ON" : @"OFF"];
    } @catch (__unused NSException *exception) {
        return @"设置: 读取失败";
    }
}

void gusing_dockpager_diag_event(NSString *format, ...) {
    if (format.length == 0) return;
    @try {
        va_list args;
        va_start(args, format);
        NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
        va_end(args);
        if (message.length == 0) return;
        NSString *line = [NSString stringWithFormat:@"%@ %@",
                          [GPDiagClockFormatter() stringFromDate:[NSDate date]], message];
        @synchronized (GPDiagLockObject()) {
            NSMutableArray<NSString *> *ring = GPDiagBuffer();
            [ring addObject:line];
            if (ring.count > GPDiagRingCap) {
                [ring removeObjectsInRange:NSMakeRange(0, ring.count - GPDiagRingCap)];
            }
        }
    } @catch (__unused NSException *exception) {
    }
}

static NSString *GPDiagBufferText(NSUInteger limit) {
    @synchronized (GPDiagLockObject()) {
        NSMutableArray<NSString *> *ring = GPDiagBuffer();
        NSUInteger count = ring.count;
        NSUInteger from = count > limit ? count - limit : 0;
        NSMutableString *text = [NSMutableString stringWithCapacity:count * 80];
        for (NSUInteger i = from; i < count; i++) {
            [text appendString:ring[i]];
            [text appendString:@"\n"];
        }
        return text;
    }
}

static void GPDiagPruneOldReports(void) {
    @try {
        NSFileManager *manager = [NSFileManager defaultManager];
        NSArray<NSString *> *names = [manager contentsOfDirectoryAtPath:GPDiagLogDirectory() error:NULL];
        NSMutableArray<NSString *> *matches = [NSMutableArray array];
        for (NSString *name in names) {
            if ([name hasPrefix:@"DockPager诊断-"] && [name hasSuffix:@".txt"]) {
                [matches addObject:name];
            }
        }
        if (matches.count <= 5) return;
        [matches sortUsingSelector:@selector(compare:)];
        for (NSUInteger i = 0; i + 5 < matches.count; i++) {
            [manager removeItemAtPath:[GPDiagLogDirectory() stringByAppendingPathComponent:matches[i]]
                                error:NULL];
        }
    } @catch (__unused NSException *exception) {
    }
}

void gusing_dockpager_diag_dump(NSString *reason) {
    @try {
        NSDateFormatter *stamp = [[NSDateFormatter alloc] init];
        stamp.dateFormat = @"yyyyMMdd-HHmmss";
        NSString *stampText = [stamp stringFromDate:[NSDate date]];
        NSDateFormatter *human = [[NSDateFormatter alloc] init];
        human.dateFormat = @"yyyy-MM-dd HH:mm:ss";
        NSString *nowText = [human stringFromDate:[NSDate date]];

        NSMutableString *report = [NSMutableString string];
        [report appendString:@"========== DockPager 诊断报告 ==========\n"];
        [report appendFormat:@"生成时间: %@\n", nowText];
        [report appendFormat:@"触发原因: %@\n", reason.length > 0 ? reason : @"未注明"];
        [report appendFormat:@"插件版本: %@\n", GP_DOCKPAGER_VERSION];
        [report appendFormat:@"%@\n", GPDiagDeviceLine()];
        [report appendFormat:@"%@\n", GPDiagSettingsLine()];
        [report appendString:@"\n---------- 当前状态 ----------\n"];
        NSString *state = gusing_dockpager_native_dock_stateReport();
        [report appendString:state.length > 0 ? state : @"（状态快照为空：Dock 可能还没接管）\n"];
        [report appendString:@"\n---------- 最近事件 ----------\n"];
        [report appendString:GPDiagBufferText(400)];
        [report appendString:@"========== 报告结束 ==========\n"];

        NSData *data = [report dataUsingEncoding:NSUTF8StringEncoding];
        GPDiagEnsureDirectory(GPDiagLogDirectory());

        NSString *livePath = GPDiagLivePath();
        [data writeToFile:livePath atomically:YES];

        NSString *stampedPath = [GPDiagLogDirectory()
            stringByAppendingPathComponent:[NSString stringWithFormat:@"DockPager诊断-%@.txt", stampText]];
        [data writeToFile:stampedPath atomically:YES];

        // Media 分区：Filza / 文件类工具默认就能看到，方便直接分享出去。
        @try {
            [data writeToFile:GPDiagMediaPath() atomically:YES];
        } @catch (__unused NSException *exception) {
        }

        // 1.7.65：设置面板专用的那一份（面板点「复制诊断报告」就是读它）。
        @try {
            GPDiagWriteSharedCopy(data);
        } @catch (__unused NSException *exception) {
        }

        GPDiagPruneOldReports();
        gusing_dockpager_log(@"[DockPager] 诊断报告已生成：%@（%lu 字节）",
                             stampedPath, (unsigned long)data.length);
    } @catch (__unused NSException *exception) {
    }
}

static void GPDiagWriteLiveReport(void) {
    @try {
        NSDateFormatter *human = [[NSDateFormatter alloc] init];
        human.dateFormat = @"yyyy-MM-dd HH:mm:ss";
        NSMutableString *report = [NSMutableString string];
        [report appendString:@"========== DockPager 实时状态 ==========\n"];
        [report appendFormat:@"更新时间: %@\n", [human stringFromDate:[NSDate date]]];
        [report appendFormat:@"插件版本: %@\n", GP_DOCKPAGER_VERSION];
        [report appendFormat:@"%@\n", GPDiagDeviceLine()];
        [report appendFormat:@"%@\n", GPDiagSettingsLine()];
        [report appendString:@"\n"];
        NSString *state = gusing_dockpager_native_dock_stateReport();
        [report appendString:state.length > 0 ? state : @"（Dock 还没接管）\n"];
        [report appendString:@"\n---------- 最近事件 ----------\n"];
        [report appendString:GPDiagBufferText(200)];

        NSData *data = [report dataUsingEncoding:NSUTF8StringEncoding];
        GPDiagEnsureDirectory(GPDiagLogDirectory());
        [data writeToFile:GPDiagLivePath() atomically:YES];
        // 1.7.65：15 秒刷新的实时报告也同步给设置面板那一份，
        // 面板点「复制诊断报告」时永远不会拿到过期文件。
        GPDiagWriteSharedCopy(data);
    } @catch (__unused NSException *exception) {
    }
}

static void GPDiagEvaluateFlight(NSUInteger token, NSString *phase) {
    if (token != GPDiagFlightToken) return;
    if (GPDiagDumpedThisFlight) return;
    @try {
        NSString *reason = nil;
        if (gusing_dockpager_native_dock_geometryIsOff(&reason)) {
            GPDiagDumpedThisFlight = YES;
            gusing_dockpager_diag_event(@"✗ 检测到错位（%@）：%@", phase, reason ?: @"未注明");
            gusing_dockpager_diag_dump([NSString stringWithFormat:@"自动检测：%@，%@",
                                        reason ?: @"几何异常", phase]);
        }
    } @catch (__unused NSException *exception) {
    }
}

void gusing_dockpager_diag_begin_flight(NSString *reason) {
    @try {
        NSUInteger token = ++GPDiagFlightToken;
        GPDiagDumpedThisFlight = NO;
        gusing_dockpager_diag_event(@"▶ 开始采样：%@", reason.length > 0 ? reason : @"插入");
        // 2.5 秒，每 100ms 一次：足以覆盖「落位动画 + 系统补偿布局」整个过程。
        for (NSUInteger step = 1; step <= 25; step++) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * step * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                @try {
                    if (token != GPDiagFlightToken) return;
                    NSString *icons = gusing_dockpager_native_dock_iconsCompactLine();
                    gusing_dockpager_diag_event(@"  t=%0.1fs %@", 0.1 * step,
                                                icons.length > 0 ? icons : @"（没有图标）");
                    GPDiagEvaluateFlight(token, step < 25 ? @"采样中" : @"采样结束");
                } @catch (__unused NSException *exception) {
                }
            });
        }
    } @catch (__unused NSException *exception) {
    }
}

// 1.7.65：设置面板「复制诊断报告」的落地点。
//
// 面板跑在 Settings 进程里，拿不到 SpringBoard 的内存状态，所以由面板发一个
// Darwin 通知过来，这里当场生成一份**最新**报告，写盘 + 复制到系统剪贴板。
// 用户回聊天窗口直接粘贴就行，不用再去找文件、也不用开 Filza。
void gusing_dockpager_diag_copy_report(void) {
    @try {
        gusing_dockpager_diag_dump(@"设置面板请求复制");
        NSData *data = nil;
        for (NSString *path in GPDiagSharedCopyCandidates()) {
            data = [NSData dataWithContentsOfFile:path];
            if (data.length > 0) break;
        }
        if (data.length == 0) data = [NSData dataWithContentsOfFile:GPDiagLivePath()];
        if (data.length == 0) {
            gusing_dockpager_log(@"[DockPager] 复制诊断报告失败：报告文件还没生成");
            return;
        }
        NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (text.length == 0) return;
        [UIPasteboard generalPasteboard].string = text;
        gusing_dockpager_log(@"[DockPager] 诊断报告已复制到剪贴板（%lu 字节）",
                             (unsigned long)data.length);
    } @catch (__unused NSException *exception) {
    }
}

// 面板 → SpringBoard：请生成一份最新报告并复制到剪贴板。
static NSString * const GPDiagCopyRequestNotification = @"com.gusing.dockpager.copy-report";

static void GPDiagCopyRequestCallback(CFNotificationCenterRef center, void *observer,
                                      CFStringRef name, const void *object,
                                      CFDictionaryRef userInfo) {
    (void)center; (void)observer; (void)name; (void)object; (void)userInfo;
    dispatch_async(dispatch_get_main_queue(), ^{
        gusing_dockpager_diag_copy_report();
    });
}

__attribute__((constructor))
static void GPDiagInstallCopyObserver(void) {
    @try {
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                        NULL,
                                        GPDiagCopyRequestCallback,
                                        (__bridge CFStringRef)GPDiagCopyRequestNotification,
                                        NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);
    } @catch (__unused NSException *exception) {
    }
}

void gusing_dockpager_diag_tick(void) {
    @try {
        NSTimeInterval now = [[NSProcessInfo processInfo] systemUptime];

        // 手动触发：在 Filza 里新建一个空文件 DockPager.dump，1 秒内就会出报告。
        if (now - GPDiagLastManualCheck >= 1.0) {
            GPDiagLastManualCheck = now;
            NSFileManager *manager = [NSFileManager defaultManager];
            NSString *trigger = GPDiagManualTriggerPath();
            if ([manager fileExistsAtPath:trigger]) {
                [manager removeItemAtPath:trigger error:NULL];
                gusing_dockpager_diag_dump(@"手动触发（DockPager.dump）");
            }
        }

        // 实时报告：15 秒一刷（别一直写盘），随时取到的都是「最近十几秒」的状态。
        if (now - GPDiagLastLiveWrite >= 15.0) {
            GPDiagLastLiveWrite = now;
            GPDiagWriteLiveReport();
        }

        // 没插入也可能错位（翻页、注销后、开合文件夹）—— 2 秒体检一次。
        static NSTimeInterval lastCheck = 0;
        if (now - lastCheck >= 2.0) {
            lastCheck = now;
            NSString *reason = nil;
            if (gusing_dockpager_native_dock_geometryIsOff(&reason)) {
                gusing_dockpager_diag_event(@"✗ 巡检发现错位：%@", reason ?: @"未注明");
                gusing_dockpager_diag_dump([NSString stringWithFormat:@"自动巡检：%@", reason ?: @"几何异常"]);
            }
        }
    } @catch (__unused NSException *exception) {
    }
}
