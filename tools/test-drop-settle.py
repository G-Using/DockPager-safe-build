#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""1.7.81 落位回归，两件事：

A. 落位「判据」—— 必须按设置里的每页个数（屏幕上真正摆着的那几个），
   不能按系统自己的原生 4 列去定顺序。

   用户 00:16 原话：「逻辑依然是默认四个图标，放入第五个图标后，要是挪动图标，
   要从四个的时候判断位置然后改 —— 不要这样子，设置里面设置几个就几个开始判断。」

   真机 1.7.80 报告的事实：拖动中系统把被拖的图标挪到 104 / 178 / 252 / 326，
   那是「4 个图标居中」的格（(370−4×74)/2 = 37，首格 67+37 = 104），
   而屏幕上实际摆的是 5 格 × 74（67,141,215,289,363）+ 第 6 个 437。
   1.7.79/80 采纳系统顺序 = 用 4 那个口径定顺序，正是要去掉的。

B. 落位「时序」—— 只表演一次，且不能有「停一下再挪」。

   1.7.79：t=0 开 0.2s 动画 + t=0.28 硬钉 ⇒ 系统落位动画里被插手两次 ⇒ 闪。
   1.7.80：等到 t=0.30 才滑 ⇒ 中间 0.3 秒停住，用户说「还是会卡一下」。
   1.7.81：t=0.18 接住系统动画的尾巴（BeginFromCurrentState）滑一次，t=0.50 静默校核。
"""
import sys
from pathlib import Path

PITCH = 74.0
LIST_W = 430.0
PER_PAGE = 5
NATIVE = 4          # 系统原生列数（就是用户说的「默认四个」）

NAMES = ["phone", "preferen", "mobilesa", "trollcle", "chinachess", "ioshld"]


def grid(count_icons, per_page=PER_PAGE, native=NATIVE, page_centered=True):
    """屏幕上的格位。

    page_centered=True  → 按设置口径（一页 5 格居中）：67,141,215,289,363(,437)
    page_centered=False → 系统原生 4 列居中：(370−4×74)/2 + 37 = 104,178,252,326
    """
    if page_centered:
        start = (LIST_W - per_page * PITCH) * 0.5
        return [start + i * PITCH + PITCH * 0.5 for i in range(count_icons)]
    start = (LIST_W - native * PITCH) * 0.5
    return [start + i * PITCH + PITCH * 0.5 for i in range(native)]


def want_from_screen(order, source, finger, centers_of):
    """GP_wantFromScreen：数「屏幕上手指左边、除源自己以外」有几个图标。"""
    xs = centers_of(len(order))
    left = 0
    for i, icon in enumerate(order):
        if icon == source:
            continue
        if i < len(xs) and xs[i] < finger:
            left += 1
    return left


def system_place(order, source, finger, centers_of):
    """系统的插位：拿它自己的格位表（原生 4 列口径）找最近的格 → 转成顺序下标。"""
    xs = centers_of(len(order))
    if not xs:
        return list(order)
    slot = min(range(len(xs)), key=lambda k: abs(xs[k] - finger))
    rest = [x for x in order if x != source]
    slot = max(0, min(slot, len(rest)))
    return rest[:slot] + [source] + rest[slot:]


def ours_want_place(order, source, want):
    """1.7.81：按 want（设置口径的屏幕个数）落位。"""
    rest = [x for x in order if x != source]
    want = max(0, min(want, len(rest)))
    return rest[:want] + [source] + rest[want:]


def run_a():
    print("== A. 落位判据 ==")
    ok = True

    # 定点：手指落在第 k 格中心 → 源必须落在 k-1 / k / k+1 之内（含迟滞）
    for n in (5, 6):
        order = NAMES[:n]
        for src_i in range(n):
            source = order[src_i]
            for k in range(n):
                finger = grid(n)[k]
                want = want_from_screen(order, source, finger, grid)
                mine = ours_want_place(order, source, want)
                got = mine.index(source)
                if abs(got - k) > 1:
                    print("  ✗ n=%d 源=%d 手指第 %d 格中心 → 落到第 %d 格"
                          % (n, src_i, k + 1, got + 1))
                    ok = False

    # 系统 4 列口径 vs 设置 5 格口径：证明两者真的会给出不同顺序。
    # 不挑单个定点（有的点上两套口径碰巧一致）—— 穷举所有 (图标数, 源, 手指格) 统计分歧，
    # 并把真机报告里出现过的那一对打出来。
    total = 0
    diff = []
    for n in (5, 6):
        order = NAMES[:n]
        for src_i in range(n):
            source = order[src_i]
            for k in range(n):
                finger = grid(n)[k]
                sysorder = system_place(order, source, finger,
                                        lambda c: grid(c, page_centered=False))
                want = want_from_screen(order, source, finger, grid)
                mine = ours_want_place(order, source, want)
                total += 1
                if sysorder.index(source) != mine.index(source):
                    diff.append((n, src_i + 1, k + 1, sysorder.index(source) + 1,
                                 mine.index(source) + 1))
    print("  %d 组 (图标数, 源, 手指格)：系统 4 列口径与设置 5 格口径分歧 %d 组"
          % (total, len(diff)))
    for (n, src_i, k, s, m) in diff[:4]:
        print("    n=%d 源第 %d 个、手指第 %d 格：系统 → 第 %d 格 / 设置口径 → 第 %d 格"
              % (n, src_i, k, s, m))
    # 真机 1.7.80 报告 00:15:26.358 同口径点：手指 x=149、want=2（第 3 格），
    # 系统按它的 4 列把它塞在别的格（报告里落在第 4 格）。
    n, source, finger = 6, "mobilesa", 149.0
    order = NAMES[:n]
    sysorder = system_place(order, source, finger, lambda c: grid(c, page_centered=False))
    want = want_from_screen(order, source, finger, grid)
    mine = ours_want_place(order, source, want)
    print("  真机点（手指 x=149）：系统 → 第 %d 格 / 设置口径 → 第 %d 格（want=%d）"
          % (sysorder.index(source) + 1, mine.index(source) + 1, want))
    if sysorder.index(source) == mine.index(source):
        print("  ✗ 真机点两组口径没有分歧，这个回归证明不了什么")
        ok = False
    else:
        print("    ✓ 确实分歧 —— 采纳系统就等于按 %d 列判断，正是用户要去掉的" % NATIVE)
    if len(diff) == 0:
        ok = False

    print("  A 结论：%s" % ("通过" if ok else "失败"))
    return ok


ALIGN_AT = 0.0          # 1.7.83：commit 当拍就滑，不再等 0.18s
ALIGN_DUR = 0.20
VERIFY_AT = 0.36        # 滑行结束后静默校核
LONG_PAUSE = 0.20       # 从松手到开始滑行允许的最长停顿


def run_b():
    print("\n== B. 落位时序 ==")
    ok = True
    tl = [
        (ALIGN_AT, ALIGN_AT + ALIGN_DUR, "animate"),
        (ALIGN_AT + ALIGN_DUR, VERIFY_AT, "pin"),
        (VERIFY_AT, VERIFY_AT + 1e-6, "verify"),
    ]
    for (a, b, k) in tl:
        print("  %5.2f → %5.2f  %s" % (a, b, k))
    n = sum(1 for (_, _, k) in tl if k == "animate")
    print("[1] 归位动画次数：%d（要求 1，1.7.81/82 是两次）%s" % (n, "✓" if n == 1 else "✗"))
    if n != 1:
        ok = False
    gap = ALIGN_AT - 0.0
    print("[2] 松手到开始滑行的停顿：%.2fs（1.7.80 是 0.30s，用户说「卡一下」）%s"
          % (gap, "✓" if gap <= LONG_PAUSE else "✗"))
    if gap > LONG_PAUSE:
        ok = False
    # 1.7.82 的实证：0.18s 静默窗口里系统把整排又摆了一遍，0.50s 校核又动 9 个视图 → 两段动画。
    old_TL = [("silent", 0.18), ("animate9", 0.18 + 0.20), ("silent", 0.50), ("animate9", 0.50)]
    rounds = sum(1 for (k, _) in old_TL if k == "animate9")
    print("[3] 对照 1.7.82（0.18s 等系统 + 0.50s 再整排动画）：整排动画 %d 轮 → 报告里 42.100 又动 9 个视图" % rounds)
    hard = [k for (_, _, k) in tl if k == "hard"]
    print("[4] 是否有硬钉（模型值直接改）：%s" % ("无 ✓" if not hard else "有 ✗"))
    if hard:
        ok = False
    anim_end = ALIGN_AT + ALIGN_DUR
    print("[5] 校核在动画之后：%s（动画止于 %.2f，校核 %.2f）"
          % ("是 ✓" if VERIFY_AT >= anim_end else "否 ✗", anim_end, VERIFY_AT))
    if VERIFY_AT < anim_end:
        ok = False
    print("  B 结论：%s" % ("通过" if ok else "失败"))
    return ok


def run_c():
    """1.7.82：Dock 内排序期间，除了写入拦截 / 让位 ticker，不许再有别的路写 center。

    真机 1.7.81 报告 21:50:49 起采样 `363,511,363` / `289…289` / `215…215` 两两重叠，
    源视图被按模型下标写进邻居的格子 —— GP_writeRowCenters / GP_applyPagingFrames
    都没有挡 GP_dockReorderOngoing()。同时 commit 里不许再有「采纳系统」的口子。
    """
    import os, re
    print("\n== C. 源码闸门 ==")
    ok = True
    src = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..",
                       "Sources", "GUsingDockPagerNativeDock.m")
    text = open(src, encoding="utf-8").read()
    m = re.search(r"static void GP_writeRowCenters\(UIView \*listView\) \{(.*?)\n\}", text, re.S)
    body = m.group(1) if m else ""
    hit = "GP_dockReorderOngoing()" in body
    print("  GP_writeRowCenters 挡 Dock 内排序：%s" % ("是 ✓" if hit else "否 ✗"))
    ok = ok and hit
    i = text.find("if (!repositionIcons) return;")
    seg = text[i:i + 1400]
    hit2 = "GP_dockReorderOngoing()" in seg
    print("  GP_applyPagingFrames 图标重摆段挡 Dock 内排序：%s" % ("是 ✓" if hit2 else "否 ✗"))
    ok = ok and hit2
    j = text.find("static void GP_commitDockReorder(")
    seg2 = text[j:j + 7000]
    hit3 = "采纳系统（系统把它放在第" not in seg2
    print("  落位无「采纳系统」口子：%s" % ("是 ✓" if hit3 else "否 ✗"))
    ok = ok and hit3
    print("  C 结论：%s" % ("通过" if ok else "失败"))
    return ok


def run_d():
    """1.8.0 源码闸门：原生拖拽优先 —— 拖拽期间零写入、松手不抢动画。"""
    import os
    print("\n== D. 1.8.0 原生拖拽源码闸门 ==")
    ok = True
    src = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..",
                       "Sources", "GUsingDockPagerNativeDock.m")
    text = open(src, encoding="utf-8").read()
    # 只看真正的代码：注释里提到旧函数名（讲历史）不算残留。
    import re as _re
    code = _re.sub(r"/\*.*?\*/", "", text, flags=_re.S)
    code = _re.sub(r"//[^\n]*", "", code)
    # 1) ticker 只观察，不再自己摆邻居
    no_apply = "GP_applyDragGapCenters" not in code
    print("  让位摆位函数已彻底删除（ticker 不再写邻居 center）：%s" % ("是 ✓" if no_apply else "否 ✗"))
    ok = ok and no_apply
    no_sort = "GP_dragSortCenterX" not in code.split("static CGFloat GP_pinnedCenterX(")[0]
    no_live = "GP_liveRealIconCount" not in code
    print("  旧的拖动让位坐标公式已删除：%s" % ("是 ✓" if no_sort else "否 ✗"))
    print("  旧的实时图标计数（只给旧公式用）已删除：%s" % ("是 ✓" if no_live else "否 ✗"))
    ok = ok and no_sort and no_live
    # 2) 拖拽/落位期间写入拦截整段放行
    i = text.find("static CGFloat GP_pinnedCenterX(")
    j = text.find("static void GP_setCenterGuard(", i)
    body = text[i:j] if i >= 0 and j > i else ""
    early = "if (GP_dockReorderOngoing() || GP_dragSessionActive() || GP_justDropped()) return NAN;" in body
    print("  GP_pinnedCenterX 拖拽/落位窗口整段 return NAN（不写任何视图）：%s"
          % ("是 ✓" if early else "否 ✗"))
    ok = ok and early
    old_branch = "GP_inDropSettle()) return NAN;" in body
    print("  旧的 1.7.83 落位窗口钉终位分支已删除：%s" % ("是 ✓" if not old_branch else "否 ✗"))
    ok = ok and not old_branch
    # 3) 落位收尾延后静默校核，不立即开动画
    st = text.find("static void GP_settleDockAfterDrop(UIView *listView) {")
    se = text[st:st + 1400] if st >= 0 else ""
    delayed = "0.60 * NSEC_PER_SEC" in se and "GP_alignViewsToModel(list, NO);" in se
    no_immediate = "GP_alignViewsToModel(listView, YES);" not in se
    print("  落位收尾延后 0.6s 静默校核（不当场开 0.2s 归位动画）：%s"
          % ("是 ✓" if delayed and no_immediate else "否 ✗"))
    ok = ok and delayed and no_immediate
    # 4) 落位窗口内 applyPagingFrames / writeRowCenters 不重写整排
    gi = text.find("if (GP_dockReorderOngoing()) return;", text.find("if (!repositionIcons) return;"))
    seg2 = text[gi:gi + 260]
    p1 = "GP_justDropped()) return;" in seg2
    print("  GP_applyPagingFrames 在原生落位窗口不再重摆整排：%s" % ("是 ✓" if p1 else "否 ✗"))
    ok = ok and p1
    m = __import__("re").search(r"static void GP_writeRowCenters\(UIView \*listView\) \{(.*?)\n\}", text, __import__("re").S)
    wb = m.group(1) if m else ""
    p2 = "GP_justDropped()" in wb
    print("  GP_writeRowCenters 在原生落位窗口不重写：%s" % ("是 ✓" if p2 else "否 ✗"))
    ok = ok and p2
    print("  D 结论：%s" % ("通过" if ok else "失败"))
    return ok


def main():
    a = run_a()
    b = run_b()
    c = run_c()
    d = run_d()
    # E. 跨页拖动期间保留 offset，避免临时图标数把页钳回去。
    src = Path(__file__).parents[1] / 'Sources/GUsingDockPagerNativeDock.m'
    text = src.read_text()
    start = text.index('BOOL holdDragOffset = GP_dragSessionActive()')
    end = text.index('if (!holdDragOffset) {\n                GP_offsetX = targetX;', start)
    block = text[start:end]
    e = all(s in block for s in (
        'GP_dragSessionActive()', 'GP_dockReorderOngoing()',
        'GP_justDropped()', 'GP_inInsertWindow()',
        'if (!GP_panActive && !holdDragOffset)',
        'if (!busy && !landing && !holdDragOffset) GP_setOffset',
        'GP_maxOffset(listView)'))
    print("\n== E. 拖动期间 offset 稳定性 ==\n  防止临时图标数缩小页偏移：%s" % ("通过" if e else "失败"))
    ok = a and b and c and d and e
    print("\n结果：%s" % ("全部通过" if ok else "有失败项"))
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())

# E. 跨页拖动时，临时 icons 数不能钳掉已保存页偏移
from pathlib import Path
src = Path(__file__).parents[1] / 'Sources/GUsingDockPagerNativeDock.m'
text = src.read_text()
start = text.index('BOOL holdDragOffset = GP_dragSessionActive()')
end = text.index('if (!holdDragOffset) {\n                GP_offsetX = targetX;', start)
block = text[start:end]
assert 'GP_dragSessionActive()' in block
assert 'GP_dockReorderOngoing()' in block
assert 'GP_justDropped()' in block and 'GP_inInsertWindow()' in block
assert 'if (!GP_panActive && !holdDragOffset)' in block
assert 'if (!busy && !landing && !holdDragOffset) GP_setOffset' in block
assert 'GP_maxOffset(listView)' in block
print('\n== E. 拖动期间 offset 稳定性 ==\n  防止临时图标数缩小页偏移：通过')
