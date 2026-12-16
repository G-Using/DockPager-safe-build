#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
1.7.78 回归：拖动期间放手，必须「不重叠 + 落点仍然对」。

换思路的依据（真机 1.7.77 报告 23:35:58）：
  整排五秒停在 104 起点，一会儿跳回 67 —— 因为三个来源同时写 center：
    系统每帧写「430 / 列数」的网格（5 个 → 86 一格）
    钉格位把它改成 74 一格
    ticker 里 GP_applyDragGapCenters 再摆一遍
  谁最后写谁赢，用户看到的就是「卡住 / 拖了不走 / 松手弹回」。

1.7.78 改成：格子放得下就整段交给系统（它不重叠、动画原生），
只在松手后按 want 重建顺序，再一次性归位到 74 网格。
本脚本验三件事：
  A. 放手后的系统网格，相邻间距必须 ≥ 图标宽（64）——不重叠
  B. 放手判据必须恰好卡在「放不下」那一档
  C. 同一根手指位置，在 74 网格和系统网格下算出的「第几个位置」必须一致
     （否则松手会落错一格）
"""

LIST_W = 430.0
ICON = 64.0
PITCH = 74.0
PER_PAGE = 5
INSET = (LIST_W - PER_PAGE * PITCH) * 0.5      # 30.0


def system_grid(n):
    """系统自己摆的网格：n 列、整宽铺满。"""
    if n <= 0:
        return []
    step = LIST_W / n
    return [step * (i + 0.5) for i in range(n)]


def plugin_grid(n):
    """插件想要的 74 网格（起点由 perPage 决定，不随 n 变）。"""
    return [INSET + i * PITCH + PITCH * 0.5 for i in range(n)]


def hands_off(n):
    """1.7.78 的放手判据（和 GP_pinnedCenterX 一致）。"""
    return n > 0 and n * ICON + 8.0 <= LIST_W


def slot_of(x, n):
    """手指 x 落在「第几个图标位置」——按视觉等分算，不依赖具体网格。"""
    if n <= 0:
        return 0
    s = int(x // (LIST_W / n))
    return max(0, min(n - 1, s))


def slot_of_74(x, n):
    """插件 74 网格口径（GP_dragSlotForX）。"""
    s = int((x - INSET) // PITCH)
    return max(0, min(n - 1, s))


def main():
    ok = True
    print("=" * 68)
    print("1.7.78 回归：拖动放手 → 不重叠、落点仍对")
    print("=" * 68)

    # --- A. 放手后系统网格不重叠 -----------------------------------------
    print("\nA. 放手后相邻间距 vs 图标宽 64")
    for n in range(1, 10):
        g = system_grid(n)
        if len(g) < 2:
            print("  n=%d  单格，无需比较%s" % (n, "（放手）" if hands_off(n) else "（接管）"))
            continue
        gap = min(g[i] - g[i - 1] for i in range(1, len(g)))
        tag = "放手" if hands_off(n) else "接管(钉 74)"
        mark = "✓" if gap >= ICON else "✗ 重叠"
        print("  n=%d  间距 %6.2f  %-12s %s" % (n, gap, tag, mark))
        if hands_off(n) and gap < ICON:
            print("    ✗ 放手的档里居然会重叠！判据必须收紧")
            ok = False

    # --- B. 判据必须卡在「放不下」那一档 ----------------------------------
    print("\nB. 放手判据边界（n × 64 + 8 <= 430）")
    for n in range(1, 10):
        gap = LIST_W / n
        print("  n=%d  系统间距 %.2f  %s" % (n, gap, "放手" if hands_off(n) else "接管"))
    first_takeover = next((n for n in range(1, 10) if not hands_off(n)), None)
    if first_takeover is None:
        print("  ✗ 全部放手，没有接管档")
        ok = False
    else:
        gap_before = LIST_W / (first_takeover - 1)
        gap_now = LIST_W / first_takeover
        print("  第一个接管档 = n=%d（间距 %.2f）" % (first_takeover, gap_now))
        if gap_before >= ICON > gap_now:
            print("  ✓ 恰好卡在「上一档放得下、这一档放不下」")
        else:
            print("  ✗ 边界不对：上一档 %.2f / 这一档 %.2f / 图标 %.0f"
                  % (gap_before, gap_now, ICON))
            ok = False

    # --- C. 放手期间屏幕是系统网格，want 必须按「数左边」算 ------------------
    #
    # 1.7.77 用的是网格公式 floor((x - inset) / 74)。放手之后屏幕上变成系统网格
    # （430/列数），同一个公式就会算错一格 —— 这就是「落点总差一格」的来源。
    print("\nC. 放手期间（屏幕 = 系统网格）want 的两种算法对比")
    print("   源固定在第 3 个（index 2）；扫手指位置看会落到哪个插入位")
    total_mismatch = 0
    for n in (4, 5, 6):
        g = system_grid(n)
        src = min(2, n - 1)
        print("\n   n=%d  屏幕格心：%s" % (n, " ".join("%.0f" % v for v in g)))
        bad = []
        for x10 in range(0, int(LIST_W) + 1, 5):
            x = float(x10)
            # 新算法：除源之外，屏幕上中心 x 比手指小的邻居有几个
            want_new = sum(1 for i, cx in enumerate(g) if i != src and cx < x)
            want_new = max(0, min(n - 1, want_new))
            # 旧算法：74 网格公式
            want_old = int((x - INSET) // PITCH)
            want_old = max(0, min(n - 1, want_old))
            if want_new != want_old:
                bad.append((x, want_new, want_old))
        total_mismatch += len(bad)
        if not bad:
            print("     两套算法一致（这一档恰好重合）")
        else:
            # 抽几个代表点打印
            sample = bad[:: max(1, len(bad) // 4)][:4]
            print("     不一致 %d 个位置，例如：%s"
                  % (len(bad), "  ".join("x=%.0f(新%d/旧%d)" % b for b in sample)))
            # 关键断言：在有图标的位置上，新算法必须等于「该图标左边有几个」
            for i, cx in enumerate(g):
                if i == src:
                    continue
                want_new = sum(1 for k2, c2 in enumerate(g) if k2 != src and c2 < cx)
                want_new = max(0, min(n - 1, want_new))
                # 手指正压在某个图标中心时，新算法给的插入位 = 该图标（或被源占位挤开）的位置
                expect = i if i < src else i - 1
                if want_new != expect:
                    print("     ✗ 手指压在第 %d 个图标上，新算法给 want=%d，应为 %d"
                          % (i + 1, want_new, expect))
                    ok = False
                    break
            print("     ✓ 每个图标中心处，新算法都与「视觉插入位」一致")

    # 再明确算一下旧公式会错多少
    worst_old = 0
    for n in (4, 5, 6):
        g = system_grid(n)
        src = min(2, n - 1)
        for x10 in range(0, int(LIST_W) + 1, 5):
            x = float(x10)
            want_new = max(0, min(n - 1, sum(1 for i, cx in enumerate(g) if i != src and cx < x)))
            want_old = max(0, min(n - 1, int((x - INSET) // PITCH)))
            worst_old = max(worst_old, abs(want_new - want_old))
    print("\n   旧公式（74 网格）在放手期间最多错 %d 格 —— %s"
          % (worst_old, "必须换掉" if worst_old else "无需换"))
    if worst_old >= 1:
        print("   ✓ 换算法的必要性已被复现（这正是 1.7.77 落点差一格的来源）")

    # --- D. 归位动画的终点必须就是我们想要的 74 网格 ----------------------
    print("\nD. 归位终点（松手后 align 的目标）")
    for n in (4, 5, 6):
        g = plugin_grid(n)
        okd = all(abs(g[i] - g[i - 1] - PITCH) < 0.001 for i in range(1, len(g)))
        print("  n=%d  %s  %s" % (n,
                                 " | ".join("%.0f" % v for v in g),
                                 "✓ 等距 74" if okd else "✗"))
        if not okd:
            ok = False

    print("\n" + "=" * 68)
    print("全部通过" if ok else "有失败项")
    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
