#pragma once

#import <Foundation/Foundation.h>

#ifdef THEOS_PACKAGE_SCHEME_ROOTHIDE
#import <roothide.h>
#else
#import <rootless.h>
#endif

static inline NSString *gusing_dockpager_resourcePath(NSString *rootfsPath) {
#ifdef THEOS_PACKAGE_SCHEME_ROOTHIDE
    return jbroot(rootfsPath);
#else
    return ROOT_PATH_NS_VAR(rootfsPath);
#endif
}

// 桌面文件夹快照：SpringBoard 写、设置面板读，两个进程必须看到同一个路径。
// 放在 Preferences 目录而不是 Application Support：设置面板是沙盒进程，
// 只有 /var/mobile/Library/Preferences 是它稳定可读的公共位置。
static inline NSString *gusing_dockpager_foldersSnapshotPath(void) {
    NSString *path = @"/var/mobile/Library/Preferences/com.gusing.dockpager.folders.plist";
#ifdef THEOS_PACKAGE_SCHEME_ROOTHIDE
    return jbroot(path);
#else
    return path;
#endif
}

// 旧位置的只读回退，用于兼容已经写过快照的版本。
static inline NSString *gusing_dockpager_legacyFoldersSnapshotPath(void) {
    NSString *path = @"/var/mobile/Library/Application Support/DockPager/folders.plist";
#ifdef THEOS_PACKAGE_SCHEME_ROOTHIDE
    return jbroot(path);
#else
    return path;
#endif
}

static inline NSString *gusing_dockpager_preferencesPath(void) {
    NSString *path = @"/var/mobile/Library/Preferences/com.gusing.dockpager.plist";
#ifdef THEOS_PACKAGE_SCHEME_ROOTHIDE
    return jbroot(path);
#else
    // Mobile user preferences do not use the rootless installation prefix.
    return path;
#endif
}
