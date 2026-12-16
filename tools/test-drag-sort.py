#!/usr/bin/env python3
"""1.7.73 让位算法自证：目标格严格单调、互不相同、恰好跳过 want。"""
fail = 0
checked = 0
for n in range(1, 33):                 # 图标总数（含被拖的那个）
    for want in range(n):              # 手指所在格
        # 除源外 N-1 个图标，按当前模型顺序 j = 0..N-2
        targets = [(j if j < want else j + 1) for j in range(n - 1)]
        checked += 1
        if len(set(targets)) != len(targets):
            print(f"FAIL n={n} want={want}: 目标格重复 {targets}"); fail += 1
        if targets != sorted(targets):
            print(f"FAIL n={n} want={want}: 目标格不单调 {targets}"); fail += 1
        if want in targets:
            print(f"FAIL n={n} want={want}: want 没被跳过 {targets}"); fail += 1
        if targets and (min(targets) < 0 or max(targets) > n - 1):
            print(f"FAIL n={n} want={want}: 目标格越界 {targets}"); fail += 1
        # 恰好覆盖 0..N-1 中除 want 外的全部
        if set(targets) != set(range(n)) - {want}:
            print(f"FAIL n={n} want={want}: 覆盖不全 {targets}"); fail += 1

# 坐标层面：同一帧 67 + target*74 + 37，任意两图标中心间距至少一格
for n in (5, 8, 9):
    for want in range(n):
        xs = [67 + t * 74 for t in [(j if j < want else j + 1) for j in range(n - 1)]]
        xs.sort()
        for a, b in zip(xs, xs[1:]):
            if b - a < 74 - 1e-9:
                print(f"FAIL 坐标 n={n} want={want}: 间距过近 {a}->{b}"); fail += 1

print(f"{'PASS' if fail == 0 else 'FAIL'}: {checked} 组 (N, want) 全部满足"
      f"「互不相同 / 单调 / 跳过一个 / 不越界 / 间距>=一格」")
raise SystemExit(1 if fail else 0)
