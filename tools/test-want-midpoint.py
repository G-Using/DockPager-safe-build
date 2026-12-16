#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""1.7.84 want 判定回归 —— 「格位中线」取代「数左侧邻居」，修「图标挪不动」。

1.7.78~1.7.83 的 GP_wantFromScreen：
  want = 屏幕上除源之外、center.x < finger 的邻居个数
源在 215（第 3 格）时，右边邻居站在 289：
  手指 252.7 → 只数到 67,141 → want 2（越过两格中线 252 了还是 2）
  手指 266.0 → 仍然是 2
  松手落位 = want = 2 = 源格 → 原地弹回
真机 1.7.83 报告（22:50:21~22:50:33）7 次拖拽全部这样，用户：「图标都挪不动了」。

1.7.84：want = 离手指最近的格（格心 67,141,215,289,…）+ 6% 格宽迟滞。
跨过相邻两格中线（252）空档就跟着移，手感跟系统原生拖拽一致。
"""
import os

PITCH = 74.0
INSET = 30.0
N = 9
CENTERS = [INSET + k * PITCH + PITCH * 0.5 for k in range(N)]  # 67,141,...,659
HYST = PITCH * 0.06


def old_want(src, finger):
    """1.7.78~1.7.83：数除源之外 center.x < finger 的邻居。"""
    left = sum(1 for k in range(N) if k != src and CENTERS[k] < finger)
    return max(0, min(N - 1, left))


def sliding_want(src, fingers, start=None):
    """1.7.84：GP_dragSlotForX（最近格 + 6% 迟滞），逐帧模拟。"""
    prev = start if start is not None else src
    out = []
    for finger in fingers:
        best, best_dist = 0, float("inf")
        for k in range(N):
            dist = abs(finger - CENTERS[k])
            if dist < best_dist:
                best, best_dist = k, dist
        if prev != best and 0 <= prev < N:
            prev_dist = abs(finger - CENTERS[prev])
            if best_dist > prev_dist - HYST:
                best = prev
        prev = best
        out.append(best)
    return out


def put(source, slot):
    rest = [i for i in range(N) if i != source]
    slot = max(0, min(slot, len(rest)))
    return rest[:slot] + [source] + rest[slot:]


def moved_slot(src, fingers):
    w = sliding_want(src, fingers)[-1]
    order = put(src, w)
    return order.index(src), w


def main():
    ok = True

    print("A. 1.7.83 报告拖拽 #1（源第 3 格=215；手指 199→266，跨过中线 252）")
    src = 2
    fingers = [199.0, 201.3, 204.0, 206.7, 211.0, 215.7, 218.3,
               252.7, 255.3, 257.7, 261.3, 264.7, 266.0]
    old_seq = [old_want(src, f) for f in fingers]
    new_seq = sliding_want(src, fingers)
    print("  旧：want 序列 %s" % old_seq)
    print("  新：want 序列 %s" % new_seq)
    old_pos, _ = moved_slot(src, fingers[:-1]) if old_seq[-1] == src else (src, old_seq[-1])
    new_pos, new_w = moved_slot(src, fingers)
    print("  旧规则落位：第 %d 格（源第 %d 格）%s" % (old_seq[-1] + 1, src + 1,
                                            "← 原地弹回" if old_seq[-1] == src else ""))
    print("  新规则落位：第 %d 格（want=%d）" % (new_pos + 1, new_w))
    a1 = old_seq[-1] == src
    a2 = new_seq[-1] == 3 and new_pos == 3
    a3 = new_seq[7] == 2 and new_seq[8] == 3  # 252.7 还在迟滞里；255.3 换格
    print("  [1] 旧规则复现「拖到 266 仍原地」：%s" % ("是 ✓" if a1 else "否 ✗"))
    print("  [2] 新规则在越过中线后换到第 4 格：%s" % ("是 ✓" if a2 else "否 ✗"))
    print("  [3] 迟滞下 252.7 仍守旧格、255.3 才换：%s" % ("是 ✓" if a3 else "否 ✗"))
    ok = ok and a1 and a2 and a3

    print("\nB. 1.7.83 报告其余 6 次拖拽（手指都在半格以内，应保持原格不误动）")
    cases = [
        (3, [294.3, 291.7, 288.3, 285.3, 281.7, 276.7]),
        (4, [361.7, 356.3, 353.7, 349.7, 343.7]),
        (3, [279.0, 281.7, 278.7, 276.0, 273.0, 268.3, 263.0]),
        (2, [207.3, 213.0, 221.0, 224.7]),
        (2, [208.3, 211.0, 215.7, 219.0, 222.0]),
        (3, [291.3, 294.3, 291.3, 288.7, 285.0, 280.0, 274.0]),
    ]
    for src, fingers in cases:
        pos, w = moved_slot(src, fingers)
        good = (pos == src)
        print("  源第 %d 格 手指 %.1f→%.1f → 落第 %d 格 %s"
              % (src + 1, fingers[0], fingers[-1], pos + 1, "✓" if good else "✗"))
        ok = ok and good

    print("\nC. 全格扫描：跨过中线即换格，单调不回头，格心正对准")
    bad = 0
    for src in range(N):
        prev = None
        for x10 in range(10, 720, 2):
            x = x10 * 0.1
            w = sliding_want(src, [x], start=src)[0]
            if prev is not None and w < prev:
                print("  ✗ 源=%d x=%.1f want 回退 %d→%d" % (src, x, prev, w))
                bad += 1
                break
            if prev is not None and w - prev > 1:
                print("  ✗ 源=%d x=%.1f want 跳格 %d→%d" % (src, x, prev, w))
                bad += 1
                break
            prev = w
    if bad == 0:
        print("  9 个源格 × 全宽度扫描：单调、每次最多进 1 格 ✓")
    else:
        ok = False
    # 跨中线换格：从源格出发，手指到 C[k] + 0.55*pitch 时 want 必须 > k
    miss = []
    for src in range(N):
        for k in range(N - 1):
            x = CENTERS[k] + PITCH * 0.55
            # 从 src 开始，先走到 k 附近再越线
            seq = sliding_want(src, [CENTERS[k], x])
            if seq[-1] <= k:
                miss.append((src, k, seq[-1]))
    print("  跨中线换格：%s" % ("全部通过 ✓" if not miss else "失败 ✗ %s" % miss[:4]))
    ok = ok and not miss
    # 格心正对准：从相邻格出发，手指压在某格中心 → want 就是那格
    off = []
    for src in range(N):
        for k in range(N):
            seq = sliding_want(src, [CENTERS[k]])
            if seq[0] != k:
                off.append((src, k, seq[0]))
    print("  手指压第 k 格中心 → want=k：%s" % ("全部通过 ✓" if not off else "失败 ✗ %s" % off[:4]))
    ok = ok and not off

    print("\nD. 迟滞：中线附近 ±2pt 抖动不来回跳")
    jitter = [251.0, 253.0, 251.0, 253.0, 251.0, 253.0]
    for start in (2, 3):
        seq = sliding_want(2, jitter, start=start)
        stable = all(v == start for v in seq)
        print("  起始 want=%d → %s %s" % (start, seq, "稳 ✓" if stable else "抖 ✗"))
        ok = ok and stable
    seq2 = sliding_want(2, [251.0, 255.0, 251.0, 255.0], start=2)
    print("  251→255 往返（跨过迟滞带）→ %s %s"
          % (seq2, "正常切换 ✓" if seq2 == [2, 3, 3, 3] else "✗"))
    ok = ok and seq2 == [2, 3, 3, 3]

    print("\nE. 源码闸门")
    src_path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..",
                            "Sources", "GUsingDockPagerNativeDock.m")
    text = open(src_path, encoding="utf-8").read()
    i = text.find("static NSInteger GP_wantFromScreen(UIView *listView, CGFloat finger, NSInteger previous) {")
    j = text.find("\nstatic void GP_captureVisualOrder", i)
    body = text[i:j] if i >= 0 and j > i else ""
    gate1 = "GP_dragSlotForX(finger, total, start, GP_pitch, previous)" in body
    print("  GP_wantFromScreen 走 GP_dragSlotForX（格中线+迟滞）：%s" % ("是 ✓" if gate1 else "否 ✗"))
    ok = ok and gate1
    gate2 = "static NSInteger GP_wantFromScreen(CGFloat finger);" not in text
    # 1.8.0 起让位摆位公式已删，want 只剩 refreshDragGap 一个调用点（观察用，不再写坐标）。
    gate3 = "GP_wantFromScreen(listView, finger, previousWant)" in text
    print("  旧单参函数声明已删除：%s" % ("是 ✓" if gate2 else "否 ✗"))
    print("  调用点传 listView 与 previous：%s" % ("是 ✓" if gate3 else "否 ✗"))
    ok = ok and gate2 and gate3
    gate5 = "GP_wantFromScreen(finger)" not in text.replace(
        "GP_wantFromScreen(UIView *listView, CGFloat finger, NSInteger previous)", "")
    print("  没有残留旧单参调用：%s" % ("是 ✓" if gate5 else "否 ✗"))
    ok = ok and gate5
    print("  E 结论：%s" % ("通过" if (gate1 and gate2 and gate3 and gate5) else "失败"))
    ok = ok and gate1 and gate2 and gate3 and gate5

    print("\n结果：%s" % ("全部通过" if ok else "存在失败"))
    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
