#pragma once

#import <Foundation/Foundation.h>

#ifdef __cplusplus
extern "C" {
#endif

// 只在离散事件（安装、点击、异常）写一行，不在 layout 高频路径里调用。
// 日志固定写在 /var/mobile/Library/Logs/DockPager.log，方便用 Filza 直接取。
void gusing_dockpager_log(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);

#ifdef __cplusplus
}
#endif
