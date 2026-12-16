#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""1.7.81 落位策略回归 —— 「按设置里的个数判断，不按系统的原生 4 列」。

三代结论，别再走回头路：

  1.7.75~1.7.78：无条件按「开始顺序 + 我们的 want」重建。
     但 want 当时用原生 4 列网格公式算，迟一档，经常 want == 源格
     ⇒ 把系统在拖动中做对的那一下原样撤销 ⇒「只有第一次能挪」。
  1.7.79/80：改成「系统动过模型就采纳」。
     但系统插位用的是它自己的原生 4 列，不是屏幕上按设置摆的 5 格
     ⇒ 用户 00:16 说的「还是从四个的时候判断位置」。
  1.7.81：want 用「屏幕上数手指左边有几个图标」（设置口径），按 want 落位；
     但留了一个「want == 源格 → 采纳系统」的口子。
  1.7.82：口子也堵上 —— 真机 1.7.81 报告里它把图标乱扔：
     源第 2 格 want 1、系统放第 4 格 → 采纳 → 跳右两格；源第 5 格 → 系统放第 3 格 → 跳左两格。
     系统那个「第 N 格」就是 4 列口径的产物。
   最终规则只剩一句：**目标恒等于 want**；
     系统已经在那就不动，不在就搬过去（包括 want == 源格 → 搬回原位）；
     want < 0（快照没拍到）→ 系统动过就采纳，否则跳过。
"""
import sys

ICON = "ABCDEFGH"


def order(n):
    return list(ICON[:n])


def put(o, source, slot):
    """把 source 从 o 里摘出来插到 slot。"""
    r = [x for x in o if x != source]
    slot = max(0, min(slot, len(r)))
    return r[:slot] + [source] + r[slot:]


def commit(start, now, source, want, src):
    """1.7.81 GP_commitDockReorder 决策，返回 (分支, 最终顺序)。"""
    if want < 0:
        if now is not None and start is not None and len(now) == len(start) and now != start:
            return "没拿到 want，采纳系统", list(now)
        return "跳过", list(now if now else start)
    where = now.index(source) if (now and source in now) else -1
    if where == want:
        return "系统已放对", list(now)
    return "按 want 搬", put(now, source, want)


def main():
    ok = True

    print("A. want 越过邻居、系统按 4 列放错 —— 必须按设置口径改到 want")
    total = fixed = kept = 0
    for n in range(2, 9):
        start = order(n)
        for src in range(n):
            source = start[src]
            for want in range(n):
                if want == src:
                    continue
                for sys_to in range(n):
                    now = put(start, source, sys_to)
                    axis, final = commit(start, now, source, want, src)
                    total += 1
                    pos = final.index(source)
                    if pos == want and axis == "按 want 搬":
                        fixed += 1
                    elif pos == sys_to and axis == "系统已放对":
                        kept += 1
                    else:
                        print("  ✗ n=%d 源第%d格 want 第%d格 系统放第%d格 → %s %s"
                              % (n, src + 1, want + 1, sys_to + 1, axis, "".join(final)))
                        ok = False
    print("  %d 组：按 want 纠正 %d 组 / 系统本就放对不动 %d 组" % (total, fixed, kept))
    if fixed == 0:
        print("  ✗ 一组都没纠正，策略没生效")
        ok = False

    print("\nB. 对照组：旧 1.7.79 策略（动过模型就采纳）在同一批输入上被系统带偏多少")
    biased = old_total = 0
    for n in range(2, 9):
        start = order(n)
        for src in range(n):
            source = start[src]
            for want in range(n):
                if want == src:
                    continue
                for sys_to in range(n):
                    if sys_to == want or sys_to == src:
                        continue
                    now = put(start, source, sys_to)
                    old_total += 1
                    if now.index(source) != want:
                        biased += 1
    print("  %d 组里旧策略停在系统 4 列位置 %d 组（%.0f%%）—— 就是「老从四个判断」"
          % (old_total, biased, 100.0 * biased / old_total))
    if biased == 0:
        print("  ✗ 没复现出旧策略的带偏，检查模拟")
        ok = False

    print("\nC. want == 源格（手指没越过邻居）—— 系统挪走了也要搬回原位，不采纳它")
    bad = moved_back = 0
    for n in range(2, 9):
        start = order(n)
        for src in range(n):
            source = start[src]
            for sys_to in range(n):
                if sys_to == src:
                    continue
                now = put(start, source, sys_to)
                axis, final = commit(start, now, source, src, src)
                if final == start and axis == "按 want 搬":
                    moved_back += 1
                else:
                    bad += 1
                    if bad <= 3:
                        print("  ✗ n=%d 源第%d格 系统放第%d格 → %s %s"
                              % (n, src + 1, sys_to + 1, axis, "".join(final)))
    print("  %d 组全部搬回原位：%s" % (moved_back, "是 ✓" if bad == 0 else "否 ✗ %d 组错" % bad))
    if bad or moved_back == 0:
        ok = False

    print("\nC2. 真机 1.7.81 报告里的四个乱跳点")
    for (n, src, want, sys_to) in [(8, 1, 1, 3), (8, 4, 4, 2),
                                   (8, 1, 1, 5), (9, 2, 2, 6)]:
        start = order(n)
        source = start[src]
        now = put(start, source, sys_to)
        axis, final = commit(start, now, source, want, src)
        good = (final.index(source) == want)
        print("  n=%d 源第%d格 want 第%d格 系统放第%d格 → 落第%d格 %s"
              % (n, src + 1, want + 1, sys_to + 1, final.index(source) + 1,
                 "✓" if good else "✗"))
        if not good:
            ok = False

    print("\nD. 幂等：按 want 落好之后再来一次，不会再动")
    bad = 0
    for n in range(2, 9):
        for src in range(n):
            source = order(n)[src]
            for want in range(n):
                if want == src:
                    continue
                now = put(order(n), source, want)
                axis, final = commit(order(n), now, source, want, src)
                if axis != "系统已放对" or final != now:
                    bad += 1
    if bad == 0:
        print("  ✓ 收敛")
    else:
        print("  ✗ %d 组不收敛" % bad)
        ok = False

    print("\nE. want < 0（快照没拍到）—— 系统动过就采纳，没动就跳过")
    for n in range(2, 9):
        start = order(n)
        moved = put(start, start[0], n - 1)
        axis, final = commit(start, moved, start[0], -1, 0)
        if axis != "没拿到 want，采纳系统" or final != moved:
            ok = False
            print("  ✗ n=%d 系统动过却没采纳" % n)
        axis2, final2 = commit(start, list(start), start[0], -1, 0)
        if axis2 != "跳过" or final2 != start:
            ok = False
            print("  ✗ n=%d 系统没动却没跳过" % n)
    print("  ✓ 分支正确")

    print("\n" + ("全部通过" if ok else "有失败"))
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
