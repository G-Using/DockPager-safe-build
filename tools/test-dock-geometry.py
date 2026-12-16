#!/usr/bin/env python3
"""Compile the production geometry and capacity helpers with minimal stubs."""
import pathlib
import re
import subprocess
import tempfile

root = pathlib.Path(__file__).resolve().parents[1]
source = (root / "Sources/GUsingDockPagerNativeDock.m").read_text()
header = (root / "Sources/GUsingDockPagerIconMover.h").read_text()


def function(text, name):
    match = re.search(r"static (?:inline )?[^\n;]+\b" + name + r"\([^;]*?\)\s*\{", text)
    if not match:
        raise AssertionError("Missing production function: " + name)
    start, pos, depth = match.start(), match.end(), 1
    while depth:
        depth += (text[pos] == "{") - (text[pos] == "}")
        pos += 1
    return text[start:pos]


metrics = re.search(r"typedef struct \{[^}]*\} GPDockMetrics;", source).group()
defines = "\n".join(re.findall(r"^#define GP_(?:ICON_MIN|ICON_MAX|GAP_MAX|INSET|MAX_COLUMNS|REORDER_MIN_SLOT)\s+[^\n]+", source, re.M))
inset = re.search(r"CGFloat inset = (metrics->[^;]+);", function(source, "GP_applyMetrics")).group(1)
capacity = "\n".join(re.findall(r"^#define GUSING_DOCKPAGER_[^\n]+", header, re.M))
capacity += "\n" + function(header, "gusing_dockpager_capacityTargetForUsedCount")

code = r'''
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#include <math.h>
#include <assert.h>
#include <stdio.h>
@interface UIView : NSObject
@property CGRect bounds;
@property BOOL window;
@property (weak) UIView *superview;
@end
@implementation UIView
@end
@interface UIScreen : NSObject
+ (instancetype)mainScreen;
@property CGRect bounds;
@end
@implementation UIScreen
+ (instancetype)mainScreen { static id screen; if (!screen) { screen = [self new]; [screen setBounds:CGRectMake(0, 0, 393, 852)]; } return screen; }
@end
static BOOL GP_hasAnimatingAncestor(UIView *view) { return NO; }
@interface GUsingDockPagerConfig : NSObject
+ (instancetype)gusing_dockpager_shared;
- (CGFloat)gusing_dockpager_iconScale;
@end
@implementation GUsingDockPagerConfig
+ (instancetype)gusing_dockpager_shared { static id config; if (!config) config = [self new]; return config; }
- (CGFloat)gusing_dockpager_iconScale { return 1.0; }
@end
static NSUInteger GP_nativeColumns = 4, GP_extraSlots = 0, GP_pagesTotal = 1, testCount = 0;
static __unsafe_unretained UIView *GP_dockListView = nil;   // 1.8.0：origin 要问宿主列表宽度
static BOOL GP_pagingOn = YES;
static BOOL GP_reorderCompressed = NO;   // 1.7.59 排序压缩模式
static CGFloat GP_pitch = 0, GP_pageWidth = 0, GP_offsetX = 0;
static CGFloat GP_visualWidth = 0, GP_bgWidthCached = 0;
static void *GP_bgWidthOwner = NULL;
static NSUInteger GP_dockIconCount(void) { return testCount; }
static void gusing_dockpager_log(NSString *format, ...) { (void)format; }
static CGFloat GP_pageStride(UIView *view) { return GP_pageWidth; }
// 1.7.51：GP_visualDockWidth 现在优先问圆角底板宽度；测试里没有视图树，
// 让它直接返回 0，走原来的「容器/age 自身宽度」分支即可。
static CGFloat GP_dockUsableWidth(UIView *view) { return 0; }
'''
code += "\n" + defines + "\n" + capacity + "\n" + metrics + "\n"
for name in ("GP_metricsForCount", "GP_perPageIsHardLimit", "GP_pagedColumns", "GP_pitchFor", "GP_clipNeededForCount", "GP_pagesForCount", "GP_metricsForDock", "GP_maxOffset", "GP_minPlausiblePageWidth", "GP_widthIsListItself", "GP_visualDockWidth", "GP_snapOffset"):
    code += function(source, name) + "\n"
code += "static CGFloat insetFor(const GPDockMetrics *metrics) { return " + inset + "; }\n"
code += r'''
static void near(CGFloat a, CGFloat b) {
    if (fabs(a - b) >= 0.00001) {
        fprintf(stderr, "FAIL: got %.4f expected %.4f (count=%lu pitch=%.4f limit=%.4f)\n",
                (double)a, (double)b, (unsigned long)testCount, (double)GP_pitch,
                (double)GP_maxOffset(nil));
        assert(0);
    }
}
static CGFloat settle(CGFloat offset, CGFloat pitch, CGFloat limit) {
    return GP_snapOffset(offset, 0.0, pitch, limit);
}
// 1.8.0：origin 期望值的独立口径（照抄 GP_metricsForDock 里的钳位规则）。
static CGFloat expectedOrigin(CGFloat hostW, CGFloat pageWidth) {
    CGFloat origin = 0.0;
    if (hostW > 100.0 && pageWidth > 100.0) {
        origin = (hostW - pageWidth) * 0.5;
        if (origin < 0.5) origin = 0.0;
        if (origin > 100.0) origin = 0.0;
    }
    return origin;
}
static CGFloat hostWidthNow(void) {
    CGFloat hostW = 0.0;
    if (GP_dockListView) hostW = GP_dockListView.bounds.size.width;
    if (!(hostW > 100.0)) hostW = UIScreen.mainScreen.bounds.size.width;
    return hostW;
}
int main(void) { @autoreleasepool {
    unsigned cases = 0;
    // 真机宿主列表宽 430（Dock 列表整条），底板可视宽由循环里的 widths 决定。
    UIView *hostList = [UIView new]; hostList.bounds = CGRectMake(0, 0, 430, 90);
    GP_dockListView = hostList;
    CGFloat widths[] = {267, 320, 375, 393, 430};
    for (unsigned w = 0; w < 5; w++) for (NSUInteger p = 4; p <= 6; p++) {
        GP_pageWidth = widths[w]; GP_pitch = GP_pageWidth / p;
        for (testCount = 0; testCount <= 32; testCount++) {
            GPDockMetrics m = GP_metricsForDock(testCount, p, GP_pageWidth);
            GP_pagesTotal = m.pages;
            CGFloat limit = GP_maxOffset(nil);
            // 1.7.37 平移：最右偏移 = 图标数×pitch - 页宽（最后一格右对齐）。
            // 旧不变量是 (页数-1)×页宽（整页翻页），用户 2026-12-08 要求回到平移。
            near(limit, m.pages > 1 ? (CGFloat)testCount * GP_pitch - GP_pageWidth : 0);
            if (m.paged) {
                near(m.icon + m.gap, GP_pitch);
                // 1.8.0：度量里直接写入屏幕真正要的格 —— inset = origin + gap/2、
                // listWidth = columns×pitch + 2×origin，系统原生算出来就是屏幕格。
                CGFloat origin = expectedOrigin(hostWidthNow(), GP_pageWidth);
                near(insetFor(&m), origin + m.gap / 2.0);
                near(m.listWidth, (CGFloat)m.columns * GP_pitch + 2.0 * origin);
                // 系统公式复算：第 0 个中心 = inset + icon/2 = origin + pitch/2，
                // 相邻间距 = (W − 2×inset − columns×icon)/(columns−1) = gap。
                near(insetFor(&m) + m.icon / 2.0, origin + GP_pitch / 2.0);
                {
                    CGFloat sysGap = (m.listWidth - 2.0 * insetFor(&m) - (CGFloat)m.columns * m.icon)
                                   / (CGFloat)(m.columns - 1);
                    near(m.icon + sysGap, GP_pitch);
                    // 第 k 格中心必须落在 67/141/215… 这套屏幕上（= origin + pitch/2 + k×pitch）。
                    for (NSUInteger k = 0; k < m.columns; k++) {
                        near(insetFor(&m) + m.icon / 2.0 + (CGFloat)k * (m.icon + sysGap),
                             origin + GP_pitch / 2.0 + (CGFloat)k * GP_pitch);
                    }
                }
                // 1.7.35：多页时列数必须**正好等于图标数**。
                //
                // 旧不变量是 columns = 整页数 × perPage，为了让内容宽是页宽整数倍。
                // 但真机实测（frida，2026-12-08）：7 个图标 / 10 列 / 容器 430 时，
                // 系统把整排按容器宽居中 → 首格 -43（第一个 App 被顶出屏幕）；
                // 我们事后补坐标、系统下一轮又居中，中间那一下就是「闪」。
                // 列数 == 图标数时系统判「排满」，首格恒为 pitch/2，中间状态不存在。
                assert(m.columns == GP_pagedColumns(testCount, p));
                assert(m.columns >= testCount);
                if (m.pages > 1) {
                    assert(m.columns == (testCount > p ? testCount : p));
                } else {
                    assert(m.columns == m.pages * p);
                }
                assert(m.pages == MAX((testCount + p - 1) / p, (NSUInteger)1));
                // 1.8.0：交给系统的宽度 = columns×pitch + 2×origin（不是 columns×pitch）。
                near(m.listWidth, (CGFloat)m.columns * GP_pitch
                                  + 2.0 * expectedOrigin(hostWidthNow(), GP_pageWidth));
                if (testCount > p) {
                    // 平移：任何位置都吸附到最近的整格（pitch 的整数倍），
                    // 所以能停在任意一个 App 上，而不是一次翻一整页。
                    for (CGFloat probe = -GP_pageWidth; probe <= limit + GP_pageWidth; probe += 13.0) {
                        CGFloat out = settle(probe, GP_pitch, limit);
                        assert(out >= -0.001 && out <= limit + 0.001);
                        assert(fabs(out / GP_pitch - round(out / GP_pitch)) < 0.001);
                    }
                    // 快划（速度 900）按 0.16s 投影至少前进一格，落点仍在格线上。
                    CGFloat flick = GP_snapOffset(0.0, 900.0, GP_pitch, limit);
                    assert(flick >= MIN(GP_pitch, limit) - 0.001);
                    assert(fabs(flick / GP_pitch - round(flick / GP_pitch)) < 0.001);
                }
            }
            near(settle(-1000, GP_pitch, limit), 0);
            near(settle(limit + 1000, GP_pitch, limit), limit);
            cases++;
        }
    }
    // 1.7.16 关键不变量：Dock 显示 5 个时，4 个图标和 5 个图标的布局参数必须一模一样，
    // 否则拖入第 5 个会在 drop 事务里换布局对象 —— 那就是整页图标闪一下的根因。
    //
    // 1.7.53：恢复「有图标就锁 perPage 列」。图标尺寸只由设置的数量决定，
    // 4/5/6 个永远一样大；不足一页的那几个由系统居中（左右留白相等）。
    // 1.7.50 曾改成「不满一页按实际数量均分」，结果是 5 个时图标变大、整排还被
    // 钉回左侧（IMG_6967），所以撤回。
    {
        GP_pagingOn = YES; GP_pageWidth = 393; GP_pitch = 393.0 / 5.0;
        GPDockMetrics four = GP_metricsForDock(4, 5, GP_pageWidth);
        GPDockMetrics five = GP_metricsForDock(5, 5, GP_pageWidth);
        assert(four.paged && five.paged);
        assert(four.columns == 5 && five.columns == 5);
        assert(four.pages == 1 && five.pages == 1);
        // 1.8.0：host 430 / 板宽 393 → origin 18.5，列表宽 = 5×78.6 + 2×18.5 = 430。
        near(four.listWidth, 430.0);
        assert(four.icon == five.icon);              // 图标尺寸不随实际数量变
        assert(four.listWidth == five.listWidth);
        // 只剩 1~3 个也一样锁 5 列（系统居中）。
        assert(GP_metricsForDock(1, 5, GP_pageWidth).columns == 5);
        assert(GP_metricsForDock(3, 5, GP_pageWidth).columns == 5);
        // 6 个：进入第二页。1.7.35 起列数 = 实际图标数（6），
        // 系统因此判「这一行排满」，首格固定 pitch/2；旧的 10 列会让系统
        // 判「没排满」而把整排居中（首格 -43，第一个 App 顶出屏幕）。
        assert(GP_metricsForDock(6, 5, GP_pageWidth).columns == 6);
        assert(GP_metricsForDock(6, 5, GP_pageWidth).pages == 2);
        assert(GP_metricsForDock(9, 5, GP_pageWidth).columns == 9);
        assert(GP_metricsForDock(11, 5, GP_pageWidth).columns == 11);
        assert(GP_metricsForDock(11, 5, GP_pageWidth).pages == 3);
        // 1.7.59：Dock 内拖动排序时，系统会插一个占位图标（5 个真实 → 6 个）。
        // 必须压进同一页，且内容宽 == 页宽；否则 pages 变 2、最后一个图标跑出屏幕。
        GP_reorderCompressed = YES;
        {
            GPDockMetrics ro = GP_metricsForDock(6, 5, GP_pageWidth);
            assert(ro.paged && ro.pages == 1 && ro.columns == 6);
            assert(fabs(ro.listWidth - GP_pageWidth) < 0.01);
            assert(ro.icon > 0.0 && ro.icon < GP_pageWidth / 6.0 + 0.01);
            GPDockMetrics ro5 = GP_metricsForDock(5, 5, GP_pageWidth);
            assert(ro5.pages == 1 && ro5.columns == 5);
        }
        // 1.7.60：**跨页**排序也要压。用户实际场景是 9 个图标 / 每页 5 个：
        // 1.7.59 只压「本来一页装得下」的，跨页时压缩没生效（日志「压缩一页=0」），
        // 排序还是两页那套几何 —— 看不见目标格、占位图标一进来整排横跳。
        {
            GPDockMetrics ro9 = GP_metricsForDock(9, 5, 393);
            assert(ro9.paged && ro9.pages == 1 && ro9.columns == 9);
            near(ro9.listWidth, 393);
            GPDockMetrics ro10 = GP_metricsForDock(10, 5, 393);   // 9 真 + 1 占位
            assert(ro10.paged && ro10.pages == 1 && ro10.columns == 10);
            assert(ro10.icon >= 26.0 && ro10.icon <= GP_ICON_MAX);
            near(ro10.icon + ro10.gap, 393.0 / 10.0);
            // 370 宽底板最多 11 格（370/33）。12 格放不下就宁可不压，退回分页。
            GPDockMetrics ro11 = GP_metricsForDock(11, 5, 370);
            assert(ro11.paged && ro11.pages == 1 && ro11.columns == 11);
            assert(ro11.icon >= 26.0);
            near(ro11.icon + ro11.gap, 370.0 / 11.0);
            GPDockMetrics no = GP_metricsForDock(12, 5, 370);
            assert(no.pages == 3 && no.columns == 12);
        }
        GP_reorderCompressed = NO;
        // 1.7.21 关键不变量：交给系统的「算间距用宽度」必须让系统算回来的每格
        // 正好等于 GP_pitch（= 页宽 / perPage）。
        //
        // 系统拿这份宽度后先扣左右内边距（各 gap/2），再在 columns 个图标间均分：
        //   gap_sys = (listWidth - 2*inset - columns*icon) / (columns - 1)
        //   pitch_sys = icon + gap_sys
        // 1.7.20 及以前 listWidth = pitch*columns - gap，等于把内边距扣了两遍，
        // 真机（430 宽 / 6 图标）上算出来 81.6，整排 470pt 溢出 Dock —— 用户截图 IMG_6498。
        {
            GP_pagingOn = YES;
            for (NSUInteger deviceWidth = 320; deviceWidth <= 440; deviceWidth += 10) {
                for (NSUInteger per = 4; per <= 6; per++) {
                    GP_pageWidth = (CGFloat)deviceWidth;
                    GP_pitch = GP_pageWidth / (CGFloat)per;
                    for (NSUInteger n = per; n <= per + 4; n++) {
                        GPDockMetrics m = GP_metricsForDock(n, per, GP_pageWidth);
                        if (!m.paged || m.icon <= 0 || m.gap <= 0) continue;
                        CGFloat origin = expectedOrigin(hostWidthNow(), GP_pageWidth);
                        CGFloat inset = insetFor(&m);
                        near(inset, origin + m.gap * 0.5);
                        CGFloat inner = m.listWidth - 2 * inset;
                        CGFloat gapSys = (inner - (CGFloat)m.columns * m.icon) / (CGFloat)(m.columns - 1);
                        if (fabs((m.icon + gapSys) - GP_pitch) > 0.51) {
                            fprintf(stderr, "FAIL: 系统算回每格 %.3f，期望 %.3f（%lu 图标 / %lu 列 / 宽 %.1f）\n",
                                    (double)(m.icon + gapSys), (double)GP_pitch,
                                    (unsigned long)n, (unsigned long)m.columns, (double)m.listWidth);
                            assert(0);
                        }
                        // 1.8.0：列表总宽 = columns 个格子 + 两侧 origin；
                        // 多出来的那部分正好被更大的 inset 抵消，系统摆出来和屏幕一致。
                        near(m.listWidth, (CGFloat)m.columns * GP_pitch + 2.0 * origin);
                        near(inset + m.icon / 2.0, origin + GP_pitch / 2.0);
                    }
                }
            }
        }
        // 翻页关掉时，一页装得下也必须稳定；超过一页必须仍然分页。
        //
        // 1.7.24 之前这里断言的是「翻页关闭 + 6 个图标 → 走单页均分」，结果是
        // 6/8 个图标被塞进一屏：图标缩小、内边距归零，单页分支的 listWidth
        // 又少给内边距，系统算出负间距 → 折成两行 → 第一行 y<0 → 整排搬到 Dock 上方。
        // 现在「Dock 显示个数」是硬约束：只要超过，分页就必须成立，
        // 开关只决定手势。用户原话：「放入设置后多一个的 app 就开始乱了，
        // 最后只显示半截，滑动都不行了」（录屏 IMG_6540 / 截图 IMG_6541）。
        GP_pagingOn = NO;
        // 1.7.53：翻页关掉也一样 —— 不满一页仍固定 5 列（图标尺寸恒定，系统居中）。
        assert(GP_metricsForDock(4, 5, GP_pageWidth).paged);
        assert(GP_metricsForDock(4, 5, GP_pageWidth).columns == 5);
        assert(GP_metricsForDock(6, 5, GP_pageWidth).paged);
        assert(GP_metricsForDock(6, 5, GP_pageWidth).columns == 6);
        assert(GP_metricsForDock(6, 5, GP_pageWidth).pages == 2);
        assert(GP_metricsForDock(8, 5, GP_pageWidth).paged);
        assert(GP_metricsForDock(8, 5, GP_pageWidth).pages == 2);
        GP_pagingOn = YES;
    }
    // 1.7.24 关键不变量：**单页分支**喂给系统的「算间距宽度」也必须让系统算回正间距。
    //
    // 系统拿 listWidth 后先扣左右内边距，再在 columns 个图标之间均分：
    //   spacing = (listWidth - 2*inset - columns*icon) / (columns - 1)
    // 1.7.21~1.7.24 这里给的是 inner（已扣过 70），系统又扣一遍 →
    //   430 宽 / 8 个图标 → 给 360 → (360-70-8×40)/7 = -4.3 → 负间距
    // 负间距在系统眼里就是「排不下」，整排折成两行；两行垂直居中后第一行 y<0，
    // 摆位代码照抄这个 y，把 8 个图标都搬到 Dock 上方 —— 用户看到的
    // 「最后只显示半截、滑都滑不动」（录屏 IMG_6540 / 截图 IMG_6541）。
    // 这条断言把「spacing 必须等于我们自己算的 gap」锁死，任何一侧再少给内边距都会挂。
    {
        GP_pagingOn = NO;
        for (NSUInteger n = 0; n <= 12; n++) {
            for (NSUInteger per = 0; per <= 4; per++) {
                GP_pageWidth = 430;
                GPDockMetrics m = GP_metricsForDock(n, per, GP_pageWidth);
                if (m.paged) continue;
                if (m.columns < 2) continue;
                CGFloat spacing = (m.listWidth - 2 * insetFor(&m) - (CGFloat)m.columns * m.icon)
                                / (CGFloat)(m.columns - 1);
                assert(spacing > -0.01);
                assert(fabs(spacing - m.gap) < 0.01);
            }
        }
        GP_pagingOn = YES;
    }
    // 容量策略：翻页 18 格（6 × 3 页），不再是 12；且永远不少于已用数。
    assert(gusing_dockpager_capacityTargetForUsedCount(0, YES) == 18);
    assert(gusing_dockpager_capacityTargetForUsedCount(1, YES) == 18);
    assert(gusing_dockpager_capacityTargetForUsedCount(12, YES) == 18);
    assert(gusing_dockpager_capacityTargetForUsedCount(13, YES) == 18);
    assert(gusing_dockpager_capacityTargetForUsedCount(17, YES) == 18);
    assert(gusing_dockpager_capacityTargetForUsedCount(18, YES) == 18);
    assert(gusing_dockpager_capacityTargetForUsedCount(19, YES) == 19);
    assert(gusing_dockpager_capacityTargetForUsedCount(0, NO) == 10);
    assert(gusing_dockpager_capacityTargetForUsedCount(9, NO) == 10);
    assert(gusing_dockpager_capacityTargetForUsedCount(10, NO) == 10);
    assert(gusing_dockpager_capacityTargetForUsedCount(11, NO) == 11);
    for (NSUInteger used = 0; used <= 200; used++) {
        NSUInteger target = gusing_dockpager_capacityTargetForUsedCount(used, YES);
        assert(target >= used);
        assert(target >= 18);
    }
    // 1.7.35：预留槽位（GP_extraSlots）不再参与列数。
    // 列数一旦大于真实图标数，系统就会把「没排满」的那排按容器宽居中
    // （真机实测首格 -43，第一个 App 顶出屏幕，随后又被自愈补回 = 用户看到的「闪」）。
    // 所以多页时列数恒等于真实图标数；预留只影响单页/原生分支。
    GP_extraSlots = 7; GP_pageWidth = 375;
    for (NSUInteger n = 5; n <= 7; n++) {
        NSUInteger expect = (n > 5) ? n : 5;
        assert(GP_metricsForDock(n, 5, 375).columns == expect);
    }
    GP_extraSlots = 0;
    // 页宽取 Dock 容器宽度，绝不再用列表自身的内容宽度（1.7.7 整机卡死的根因）。
    UIView *view = [UIView new]; view.window = YES;
    UIView *dock = [UIView new]; dock.bounds = CGRectMake(0, 0, 361, 90);
    view.superview = dock;
    view.bounds = CGRectMake(0, 0, 900, 90); near(GP_visualDockWidth(view), 361);
    dock.bounds = CGRectMake(0, 0, 5000, 90); near(GP_visualDockWidth(view), 393);
    view.superview = nil; view.bounds = CGRectMake(0, 0, 375, 90); near(GP_visualDockWidth(view), 375);
    view.bounds = CGRectMake(0, 0, NAN, 90); near(GP_visualDockWidth(view), 0);
    GP_pagingOn = NO; testCount = 9; GP_pagesTotal = 2; near(GP_maxOffset(nil), 0);
    // 1.7.56：裁剪判据 = 图标数 > 每页个数（整数事实，与间距口径无关）。
    // 「设置 6 个、只放 5 个」和「刚好 6 个」都必须判「不裁」——
    // 就是 IMG_6974 里那条把第一个图标切一半的硬竖线。
    assert(GP_clipNeededForCount(5, 6, 370, 430) == NO);
    assert(GP_clipNeededForCount(6, 6, 370, 430) == NO);
    assert(GP_clipNeededForCount(7, 6, 370, 430) == YES);
    assert(GP_clipNeededForCount(4, 4, 370, 430) == NO);
    assert(GP_clipNeededForCount(5, 4, 370, 430) == YES);
    assert(GP_clipNeededForCount(0, 6, 370, 430) == NO);
    assert(GP_clipNeededForCount(5, 0, 370, 430) == YES);   // perPage 缺失 → 按原生 4 列
    assert(GP_clipNeededForCount(5, 6, 430, 430) == NO);    // 列表不是整屏宽 → 没有可裁的窗口
    // 1.7.57：页数必须按**当前图标数**现算 —— 拖出图标后账面值不刷新，
    // 整排就会被当成「还有第二页」，第一个图标被切掉/隐藏（IMG_6975 / IMG_6976）。
    assert(GP_pagesForCount(5, 6) == 1);
    assert(GP_pagesForCount(6, 6) == 1);
    assert(GP_pagesForCount(7, 6) == 2);
    assert(GP_pagesForCount(12, 6) == 2);
    assert(GP_pagesForCount(13, 6) == 3);
    assert(GP_pagesForCount(4, 5) == 1);
    assert(GP_pagesForCount(5, 5) == 1);
    assert(GP_pagesForCount(6, 5) == 2);
    assert(GP_pagesForCount(0, 6) == 1);
    assert(GP_pagesForCount(5, 0) == 2);   // perPage 缺失 → 按原生 4 列算
    // 1.8.0：真机数字复现 —— host 430 / 底板 370 / 每页 5 → 系统原生摆出 67/141/215/289/363。
    {
        GP_pagingOn = YES; GP_reorderCompressed = NO; GP_extraSlots = 0;
        GP_dockListView.bounds = CGRectMake(0, 0, 430, 90);
        GP_pageWidth = 370; GP_pitch = 370.0 / 5.0;
        GPDockMetrics m = GP_metricsForDock(5, 5, 370);
        assert(m.paged && m.columns == 5 && m.pages == 1);
        near(m.inset, 35.0);                 // origin 30 + gap/2 (gap=10)
        near(m.listWidth, 430.0);            // 5×74 + 2×30
        near(m.icon, 64.0);
        near(m.gap, 10.0);
        CGFloat first = m.inset + m.icon / 2.0;
        near(first, 67.0);
        CGFloat sysGap = (m.listWidth - 2.0 * m.inset - (CGFloat)m.columns * m.icon)
                       / (CGFloat)(m.columns - 1);
        near(m.icon + sysGap, 74.0);
        for (NSUInteger k = 0; k < 5; k++) near(first + (CGFloat)k * 74.0, 67.0 + 74.0 * (CGFloat)k);
        // 多页也是同一套起格（9 个图标 → 9 列，第 k 格仍是 67 + 74k）。
        GPDockMetrics nine = GP_metricsForDock(9, 5, 370);
        assert(nine.paged && nine.columns == 9 && nine.pages == 2);
        near(nine.inset, 35.0);
        near(nine.listWidth, 9.0 * 74.0 + 60.0);
        near(nine.inset + nine.icon / 2.0, 67.0);
        // 宿主列表没拿到（nil）→ 退回屏幕宽 393；origin =（393−370)/2 = 11.5。
        GP_dockListView = nil;
        GPDockMetrics fb = GP_metricsForDock(5, 5, 370);
        near(fb.inset, 11.5 + 5.0);
        near(fb.listWidth, 5.0 * 74.0 + 23.0);
        near(fb.inset + fb.icon / 2.0, 11.5 + 37.0);
        // 宿主异常值：过宽（origin > 100）/ 比底板还窄（origin < 0.5）→ 都退回不偏移。
        UIView *weird = [UIView new]; GP_dockListView = weird;
        weird.bounds = CGRectMake(0, 0, 600, 90);
        GPDockMetrics wide = GP_metricsForDock(5, 5, 370);
        near(wide.inset, 5.0);
        near(wide.listWidth, 5.0 * 74.0);
        weird.bounds = CGRectMake(0, 0, 360, 90);
        GPDockMetrics narrow = GP_metricsForDock(5, 5, 370);
        near(narrow.inset, 5.0);
        near(narrow.listWidth, 5.0 * 74.0);
        // 0 宽 / 异常宽度列表 → 退回屏幕宽（393）。
        GP_dockListView = weird;
        weird.bounds = CGRectMake(0, 0, 0, 90);
        GPDockMetrics zero = GP_metricsForDock(5, 5, 370);
        near(zero.inset, 11.5 + 5.0);
        // 非有限宽度也退回屏幕宽。
        weird.bounds = CGRectMake(0, 0, NAN, 90);
        GPDockMetrics nan = GP_metricsForDock(5, 5, 370);
        near(nan.inset, 11.5 + 5.0);
        GP_dockListView = hostList;
        GP_dockListView.bounds = CGRectMake(0, 0, 430, 90);
    }
    printf("PASS: %u geometry cases (up to 32 icons); capacity policy 18/10 with no 12 cap; snap/tail/reservation/viewport checks; 1.8.0 native-grid metrics 67/141/215…\n", cases);
} return 0; }
'''
with tempfile.TemporaryDirectory(prefix="dockpager-geometry-") as temp:
    path = pathlib.Path(temp)
    (path / "test.m").write_text(code)
    subprocess.run(["xcrun", "clang", "-fobjc-arc", "-framework", "Foundation",
                    "-framework", "CoreGraphics", str(path / "test.m"),
                    "-o", str(path / "test")], check=True)
    proc = subprocess.run([str(path / "test")], capture_output=True, text=True)
    print(proc.stdout.strip())
    if proc.returncode != 0:
        print(proc.stdout)
        print(proc.stderr)
        raise subprocess.CalledProcessError(proc.returncode, proc.args)
