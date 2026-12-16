#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
1.7.77 回归：残留错位不得传染，反复拖动必须收敛。

真机 1.7.76 报告 23:17 段的现象：
  第一次拖 → 排序重建成功（用户说"第一次有用"）
  巡检发现错位：第 3 个 x=141.0，应为 215.0      ← 视图没归位
  下一次拖动开始 → 按 center.x 拍"屏幕顺序" → 把 x=141 那个当成第 2 格
  排序重建：第 3 格（源第 3 格）改 1 步          ← want == 源格却改了顺序
  ……每拖一次搅一次，最后要回桌面才恢复

本脚本模拟这套循环，对比两种落位基准：
  A. 屏幕顺序（1.7.76）—— 应复现"越拖越乱"
  B. 模型顺序 + 拖动前对齐视图（1.7.77）—— 必须恒等收敛
"""

PITCH = 74.0
INSET = 30.0


def center(slot):
    return INSET + slot * PITCH + PITCH * 0.5


def capture_screen_order(order, offsets):
    """按视图的 center.x 排序得到「屏幕顺序」（order[i] 的视图被挪到 offsets[i]）。"""
    pairs = sorted(zip(order, offsets), key=lambda p: p[1])
    return [name for name, _ in pairs]


def source_slot_on_screen(order, source, offsets):
    screen = capture_screen_order(order, offsets)
    return screen.index(source)


def desired_order(base, source, want):
    order = list(base)
    order.remove(source)
    order.insert(max(0, min(want, len(order))), source)
    return order


def run(model_screen_order, align, drags, residual_bug=True):
    """
    model_screen_order: 初始模型顺序（也是初始屏幕顺序）
    align: True = 每次拖动开始前按模型顺序钉回视图（1.7.77）
    drags: [(source, want), ...] 每次拖动的源图标与手指落点格号
    residual_bug: True = 模拟系统 relayout 不归位（每次落位后第 3 个视图偏到第 2 格）
    """
    model = list(model_screen_order)
    offsets = [center(i) for i in range(len(model))]
    history = []

    for source, want in drags:
        if source not in model:
            continue
        if align:
            # 1.7.77：按模型顺序钉回格位 → 屏幕顺序恒等于模型顺序
            offsets = [center(i) for i in range(len(model))]
        s = source_slot_on_screen(model, source, offsets)

        if not align:
            # 1.7.76：落位基准 = 屏幕顺序（带着残留错位）
            base = capture_screen_order(model, offsets)
        else:
            base = list(model)

        # 落位判据和真机一致：GP_ordersEqual(当前模型, 期望顺序)
        # 期望顺序 = 基准顺序把源摘出来插到 want 那一格。
        want_order = desired_order(base, source, want)
        if want_order == model:
            # 「顺序本来就对，不动」分支 —— 但仍要把视图钉回去
            if align:
                offsets = [center(i) for i in range(len(model))]
            history.append(("不动", list(model)))
            continue

        model = want_order
        history.append(("重建", list(model)))

        # 落位后系统 relayout；模拟它没把视图放回格位。
        # 真机那次是 `第 3 个 x=141.0，应为 215.0` —— 第 3 个视图和第 2 个**叠在同一个 x**上。
        # 重叠时按 center.x 排序谁在前是不确定的（取决于 subview 顺序），这里取最坏情况：
        # 被错位的那个排到前一位。
        offsets = [center(i) for i in range(len(model))]
        if residual_bug and len(offsets) >= 3:
            offsets[2] = center(1) - 0.5    # 第 3 个停在第 2 格，且压在前一个身上
        if align:
            offsets = [center(i) for i in range(len(model))]   # 1.7.77：立刻钉回

    return model, history


def main():
    ok = True
    print("=" * 66)
    print("1.7.77 回归：残留错位不得传染")
    print("=" * 66)

    base = ["A", "B", "C", "D", "E"]

    # --- 场景 1：真移动一次（产生残留错位），之后反复「拖了但没换格」-------
    # 真机上用户就是这么试的：先挪成功一次，然后因为屏幕上看着乱，再拖一下想修 ——
    # 结果越修越乱。1.7.76 每次都判「顺序不对」→ 改一步 → 视图再错位 → 下次再改……
    # 第一次真挪到第 4 格，之后 5 次都是「拖同一个图标、停在同一个格」= 不该再动
    drags = [("C", 3), ("C", 3), ("C", 3), ("C", 3), ("C", 3), ("C", 3)]
    final76, hist76 = run(base, align=False, drags=drags)
    final77, hist77 = run(base, align=True, drags=drags)

    changed76 = [h for h in hist76 if h[0] == "重建"]
    changed77 = [h for h in hist77 if h[0] == "重建"]
    print("场景 1  成功挪一次后，再连续 5 次「拖了但没换格」")
    print("  1.7.76 判「要重建」次数：%d（其中 %d 次是徒劳改动）" % (len(changed76), len(changed76) - 1))
    print("  1.7.77 判「要重建」次数：%d" % len(changed77))
    if len(changed77) == 1:
        print("  ✓ 1.7.77 只在第一次真移动时重建，之后全判「不动」")
    else:
        print("  ✗ 1.7.77 重建次数异常：", len(changed77))
        ok = False
    if len(changed76) <= 1:
        print("  （注：模拟没复现出 1.7.76 的病，检查 residual_bug 设定）")
    else:
        print("  ✓ 复现出 1.7.76 的病：%d 次徒劳重建（用户看到的「越拖越乱」）"
              % (len(changed76) - 1))
    print("  1.7.76 最终顺序：%s" % ",".join(final76))
    print("  1.7.77 最终顺序：%s" % ",".join(final77))
    if final77 != ["A", "B", "D", "C", "E"]:
        print("  ✗ 1.7.77 最终顺序不对（期望 A,B,D,C,E —— C 落到第 4 格）")
        ok = False
    else:
        print("  ✓ 1.7.77 最终顺序正确且稳定")

    # --- 场景 2：往复拖动必须回到原样 -------------------------------------
    print("\n场景 2  右移一格再左移回来（C→第4格，再 C→第3格）")
    final, hist = run(base, align=True, drags=[("C", 3), ("C", 2)])
    print("  结果：%s" % ",".join(final))
    if final == base:
        print("  ✓ 回到原顺序")
    else:
        print("  ✗ 没回到原顺序（期望 %s）" % ",".join(base))
        ok = False

    # --- 场景 3：一串不同拖动，模型与屏幕必须始终一致 ----------------------
    print("\n场景 3  一串随机拖动（20 次），每步核对「屏幕顺序 == 模型顺序」")
    import random
    rng = random.Random(20261214)
    model = list(base)
    offsets = [center(i) for i in range(len(model))]
    bad = 0
    for step in range(20):
        # 1.7.77 每次开始前钉位
        offsets = [center(i) for i in range(len(model))]
        src = rng.choice(model)
        want = rng.randrange(len(model))
        if capture_screen_order(model, offsets) != model:
            bad += 1
        model = desired_order(model, src, want)
        offsets = [center(i) for i in range(len(model))]
        if capture_screen_order(model, offsets) != model:
            bad += 1
    print("  屏幕/模型不一致次数：%d" % bad)
    if bad == 0:
        print("  ✓ 20 次拖动全程一致")
    else:
        print("  ✗ 出现不一致，align 没生效")
        ok = False

    # --- 场景 4：钉位公式本身（跨页时 center 必须单调且间隔一格）-----------
    print("\n场景 4  钉位公式：N=1..8，center 必须严格递增且间隔 = pitch")
    for n in range(1, 9):
        xs = [center(i) for i in range(n)]
        for i in range(1, n):
            if abs((xs[i] - xs[i - 1]) - PITCH) > 0.001:
                print("  ✗ N=%d 第 %d 格间隔 %.2f" % (n, i + 1, xs[i] - xs[i - 1]))
                ok = False
                break
        else:
            continue
        break
    else:
        print("  ✓ 1~8 个图标全部严格等距（首格 67.0）")

    print("\n" + ("=" * 66))
    print("全部通过" if ok else "有失败项")
    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
