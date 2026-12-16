#pragma once

#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import "GUsingDockPagerPaths.h"

static NSString * const GUsingDockPagerPreferencesDomain = @"com.gusing.dockpager";
static NSString * const GUsingDockPagerPreferencesChanged = @"com.gusing.dockpager.preferences-changed";
// 设置面板 → SpringBoard：请立刻重读桌面文件夹并重写快照。
static NSString * const GUsingDockPagerRefreshFolders = @"com.gusing.dockpager.refresh-folders";
// 面板 → SpringBoard：配置文件变了，请立刻重读并重新应用（与上面的通知等价，
// 单独留一个名字是为了日志里能分清「改了配置」和「重读文件夹」两种请求）。
static NSString * const GUsingDockPagerApplyNow = @"com.gusing.dockpager.apply-now";

// ---- Dock 内容：以图标模型为准，面板只提「请求」 ---------------------------
//
// 设置面板跑在 Settings 进程里，碰不到 SpringBoard 的图标模型，所以它不能直接
// 往 Dock 里加 / 删图标。改成「写请求 + 发通知」：
//
//   面板勾选 → 往 dockRequests 追加 { action: add|remove, id: bundleID } → 发 ApplyNow
//   SpringBoard 收到（或 2 秒轮询发现）→ 逐条搬模型 → 清空 dockRequests
//                                   → 把 Dock 的真实内容镜像进 dockSnapshot
//   面板读 dockSnapshot 决定开关是开还是关
//
// 关键点：**Dock 里到底有什么，只认图标模型**。配置只是模型的镜像，
// 不再反向驱动 Dock —— 否则用户手动拖进 / 拖出的图标会被配置覆盖回去，
// 表现就是「拖不进去」「拖出去又回来」。
static NSString * const GUsingDockPagerDockRequests = @"dockRequests";   // @[{action,id}]
static NSString * const GUsingDockPagerDockSnapshot = @"dockSnapshot";   // @[bundleID]

// 配置同时写两份：
//   1. cfprefsd 里的 com.gusing.dockpager 域（系统认可的路径，注销/重启都不会丢）
//   2. /var/mobile/Library/Preferences/com.gusing.dockpager.plist（直接文件读，不受缓存影响）
// 旧版本只写过文件，而面板偶尔只写进了 cfprefsd 的缓存，两边就分叉了：开关看着动了、
// 插件还是老状态，注销也没用。现在两份都写，读的时候按 rev 取新的那一份。
static NSString * const GUsingDockPagerPreferencesRevisionKey = @"rev";

static inline NSDictionary *gusing_dockpager_filePreferences(void) {
    NSString *path = gusing_dockpager_preferencesPath();
    if (path.length == 0) return @{};
    NSDictionary *values = [NSDictionary dictionaryWithContentsOfFile:path];
    return [values isKindOfClass:[NSDictionary class]] ? values : @{};
}

static inline NSDictionary *gusing_dockpager_cloudPreferences(void) {
    CFStringRef domain = (__bridge CFStringRef)GUsingDockPagerPreferencesDomain;
    // 先同步一次，让 cfprefsd 把别的进程刚写进去的值落下来（读别人的域不会报错）。
    CFPreferencesAppSynchronize(domain);
    CFDictionaryRef copied = CFPreferencesCopyMultiple(NULL, domain,
                                                       kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    if (!copied) return @{};
    NSDictionary *values = CFBridgingRelease(copied);
    return [values isKindOfClass:[NSDictionary class]] ? values : @{};
}

static inline NSDictionary *gusing_dockpager_readPreferences(void) {
    NSDictionary *file = gusing_dockpager_filePreferences();
    NSDictionary *cloud = gusing_dockpager_cloudPreferences();

    if (cloud.count == 0) return file.count > 0 ? file : @{};
    if (file.count == 0) return cloud;

    NSNumber *fileRevision = file[GUsingDockPagerPreferencesRevisionKey];
    NSNumber *cloudRevision = cloud[GUsingDockPagerPreferencesRevisionKey];
    BOOL cloudIsNewer = [cloudRevision isKindOfClass:[NSNumber class]]
        && (![fileRevision isKindOfClass:[NSNumber class]]
            || [cloudRevision doubleValue] > [fileRevision doubleValue]);

    NSMutableDictionary *merged = [(cloudIsNewer ? cloud : file) mutableCopy];
    // 补齐另一份里有、这一份里没有的键，避免任何一边缺字段时把设置「读丢」。
    NSDictionary *other = cloudIsNewer ? file : cloud;
    for (id key in other) {
        if (!merged[key]) merged[key] = other[key];
    }
    if (merged[GUsingDockPagerPreferencesRevisionKey]) {
        double a = [fileRevision doubleValue];
        double b = [cloudRevision doubleValue];
        merged[GUsingDockPagerPreferencesRevisionKey] = @(MAX(a, b));
    }
    return merged;
}

// 只有 PreferenceBundle 会写。返回 NO 时 error 里带原因，面板会弹出来。
static inline BOOL gusing_dockpager_writePreference(NSString *key, id value, NSError **error) {
    NSString *path = gusing_dockpager_preferencesPath();
    if (key.length == 0 || path.length == 0) {
        if (error) {
            *error = [NSError errorWithDomain:GUsingDockPagerPreferencesDomain code:1
                                    userInfo:@{NSLocalizedDescriptionKey: @"Invalid preference path or key"}];
        }
        return NO;
    }

    NSMutableDictionary *values = [gusing_dockpager_readPreferences() mutableCopy];
    if (!values) values = [NSMutableDictionary dictionary];
    if (value) values[key] = value;
    else [values removeObjectForKey:key];
    // 单调递增的版本号：两份存储谁新谁旧就靠它判断。
    double stamp = floor([[NSDate date] timeIntervalSince1970] * 1000.0);
    NSNumber *previous = values[GUsingDockPagerPreferencesRevisionKey];
    if ([previous isKindOfClass:[NSNumber class]] && [previous doubleValue] >= stamp) {
        stamp = [previous doubleValue] + 1.0;
    }
    values[GUsingDockPagerPreferencesRevisionKey] = @(stamp);

    // 1) cfprefsd：系统域，注销 / 重启 / 被别的进程读到都靠它。
    CFStringRef domain = (__bridge CFStringRef)GUsingDockPagerPreferencesDomain;
    CFPreferencesSetMultiple((__bridge CFDictionaryRef)values, NULL, domain,
                             kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    BOOL synchronized = CFPreferencesAppSynchronize(domain);

    // 2) 直接写文件：不依赖 cfprefsd 的缓存是否已经落地，读方（SpringBoard）永远能拿到。
    NSFileManager *manager = [NSFileManager defaultManager];
    if (![manager createDirectoryAtPath:[path stringByDeletingLastPathComponent]
            withIntermediateDirectories:YES attributes:nil error:error]) {
        return NO;
    }
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:values
                         format:NSPropertyListBinaryFormat_v1_0 options:0 error:error];
    BOOL wroteFile = data && [data writeToFile:path options:NSDataWritingAtomic error:error];

    if (!wroteFile && !synchronized) return NO;

    // 3) 广播：SpringBoard 收到就立刻重新应用（收不到也有轮询兜底）。
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge CFStringRef)GUsingDockPagerPreferencesChanged, NULL, NULL, true);
    return YES;
}
