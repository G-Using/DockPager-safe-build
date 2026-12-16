#!/usr/bin/env python3
# 1.7.76 回归：让位（屏幕空档）与落位（模型下标）必须是同一套格号
#
# 背景：1.7.73~1.7.75 用「模型数组下标」当格号，而真机报告 23:02:29 那次
# 手指按在 x=213（屏幕上第 3 格）、源视图下标却是 1 —— 差一格。
# 于是「want == 源格」被算成「往右挪一格」，松手自己跳一格（用户说的错位/卡住）。
#
# 现在格号只有一个来源：拖动开始按 center.x 拍的屏幕上从左到右的顺序。
# 这份脚本把这个不变量穷举一遍：
#   ① 让位：每个邻居拿到的目标格互不相同、且正好是「除 want 以外的所有格」；
#   ② 落位：把源插到 want 之后，每个图标在模型里的下标 == 让位时算给它的目标格。
# 只要 ② 成立，「所见即所得」就是数学上的恒等式，不需要系统配合。

def gap_targets(n, s, want):
    """让位：n 个图标（源排第 s），手指压第 want 格 → 每个图标的目标格（源返回 None）。"""
    out = {}
    for j in range(n):
        if j == s:
            continue
        r = j if j < s else j - 1          # 除源以外排第几
        t = r if r < want else r + 1       # want 那一格空出来
        out[j] = t
    return out


def commit_order(n, s, want):
    """落位：把源从开始顺序里摘出来插到 want —— 返回新顺序（元素用原始排名表示）。"""
    order = list(range(n))
    order.pop(s)
    order.insert(want, s)
    return order


def main():
    ok = True
    total = 0
    for n in range(2, 9):
        for s in range(n):
            for want in range(n):
                total += 1
                targets = gap_targets(n, s, want)
                # ① 互不相同，且正好是除 want 以外的每格
                if sorted(targets.values()) != [k for k in range(n) if k != want]:
                    print(f"✗ 让位不成立 N={n} 源={s} want={want} -> {targets}")
                    ok = False
                    continue
                # ② 落位后每个图标的下标 == 让位给它的目标格
                order = commit_order(n, s, want)
                if order[want] != s:
                    print(f"✗ 源没落在 want：N={n} 源={s} want={want} -> {order}")
                    ok = False
                    continue
                for j, t in targets.items():
                    if order[t] != j:
                        print(f"✗ 屏幕空档与模型下标不一致：N={n} 源={s} want={want} "
                              f"图标{j} 目标格{t} 实际落在 {order.index(j)}")
                        ok = False
                        break
    # 定点：真机那份报告（6 个图标、源在第 3 格、手指压第 3 格）必须一动都不动
    fixed = commit_order(6, 2, 2)
    if fixed != list(range(6)):
        print(f"✗ 定点 A 失败：want == 源格 却动了 -> {fixed}")
        ok = False
    # 定点：源在第 3 格拖到第 6 格（往右 3 格）
    fixed = commit_order(6, 2, 5)
    if fixed != [0, 1, 3, 4, 5, 2]:
        print(f"✗ 定点 B 失败：-> {fixed}")
        ok = False
    # 定点：源在第 6 格拖到第 1 格（往左到头）
    fixed = commit_order(6, 5, 0)
    if fixed != [5, 0, 1, 2, 3, 4]:
        print(f"✗ 定点 C 失败：-> {fixed}")
        ok = False

    print(f"{'✓' if ok else '✗'} 共 {total} 组穷举 + 3 个定点用例")
    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
