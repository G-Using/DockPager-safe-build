#pragma once

#import <Foundation/Foundation.h>

// DockPager 自带诊断（1.7.44）
//
// 目的：真机「偶尔放入 App 时错位」这种一闪而过的问题，光看静态截图定不了位。
// 这里做两件事：
//   1) 环形缓冲：把 Dock 每次布局、每次插入、每次坐标改写都记在内存里（最近 600 条）；
//   2) 飞行记录：一旦有新图标插入，按 100ms 采样所有 Dock 图标位置 2.5 秒，
//      采样结束（或中途）发现几何不对，立刻把「状态快照 + 最近事件」写成一个报告文件。
//
// 报告固定落在（两处都写，哪边能取到用哪边）：
//   /var/mobile/Library/Logs/DockPager诊断报告.txt        ← 始终是最新一份
//   /var/mobile/Media/DockPager诊断报告.txt
// 另有带时间戳的历史报告 DockPager诊断-YYYYMMDD-HHMMSS.txt，最多保留 5 份。

void gusing_dockpager_diag_event(NSString *format, ...);

// 有新图标落进 Dock 时调用：开始 2.5 秒高频采样。
void gusing_dockpager_diag_begin_flight(NSString *reason);

// afterLayout 里每趟调用（内部自己限频：5 秒刷一次实时报告、1 秒查一次手动触发）。
void gusing_dockpager_diag_tick(void);

// 立刻出一份带时间戳的报告（reason 写进报告头）。
void gusing_dockpager_diag_dump(NSString *reason);

// 由 NativeDock 提供：当前 Dock 的完整状态文本。
NSString *gusing_dockpager_native_dock_stateReport(void);
// 由 NativeDock 提供：所有 Dock 图标的紧凑坐标行（采样用）。
NSString *gusing_dockpager_native_dock_iconsCompactLine(void);
// 由 NativeDock 提供：几何是否错位；错位时通过 reason 返回原因。
BOOL gusing_dockpager_native_dock_geometryIsOff(NSString **reason);
