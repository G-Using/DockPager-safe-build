#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""1.7.75 回归：按「拖动开始顺序 + want」重建模型顺序。

背景（用户 2026-12-14 22:52 报告）：7 次拖拽全部落在「第 N 格 = 源格（原地不动）」，
手指只挪了 20~30pt，按 74pt 的格子确实不该换位，可屏幕上却乱了 ——
是系统自己按原生 4 列算插入下标、动过模型顺序。

1.7.75：拖动开始把模型顺序拍一份 GP_dragOrder0，松手时按「开始顺序 + want」重建：
  · want 变了 → 插到那格；
  · want 没变 → 重建结果 == 原顺序，顺手把系统乱插的那一下还原。

这里用一个假模型（moveIcon:toIndex: = 先摘出再插入，和 UIKit 的 NSMutableArray 语义一样）
穷举 N=3..8、所有 (源格, want) 组合，验证重建后的顺序一定等于期望顺序，
并且验证「want == 源格」时确实还原成开始顺序（哪怕系统已经乱插过）。
"""


class FakeModel:
    def __init__(self, icons):
        self.icons = list(icons)
        self.steps = 0

    def index_of(self, icon):
        return self.icons.index(icon) if icon in self.icons else None

    def real_index_to_model_index(self, real):
        n = 0
        for i, icon in enumerate(self.icons):
            if n == real:
                return i
            n += 1
        return None

    def move(self, icon, index):
        """等价 moveIcon:toIndex:（先摘出再插入）。"""
        self.steps += 1
        self.icons.remove(icon)
        index = max(0, min(index, len(self.icons)))
        self.icons.insert(index, icon)

    def apply_desired(self, desired):
        """GP_applyDockOrder 的等价实现（含「差一位补一次」的补偿）。"""
        for i, want in enumerate(desired):
            at = self.index_of(want)
            if at is None:
                continue
            target = self.real_index_to_model_index(i)
            if target is None or at == target:
                continue
            asked = target
            for _ in range(2):
                self.move(want, asked)
                after = self.index_of(want)
                if after is None or after == asked:
                    break
                diff = asked - after
                if diff < -1 or diff > 1:
                    break
                asked = max(0, asked + diff)


def desired_order(order0, src_icon, want):
    order = [x for x in order0 if x != src_icon]
    want = max(0, min(want, len(order)))
    order.insert(want, src_icon)
    return order


def main():
    ok = True
    total = 0
    for n in range(3, 9):
        order0 = ["A%d" % i for i in range(n)]
        for src in range(n):
            src_icon = order0[src]
            for want in range(n):
                total += 1
                want_order = desired_order(order0, src_icon, want)

                model = FakeModel(order0)
                model.apply_desired(want_order)
                if model.icons != want_order:
                    print("  ✗ N=%d 源=%d want=%d：得到 %s，期望 %s"
                          % (n, src, want, model.icons, want_order))
                    ok = False

    print("重建顺序：%d 组 (N, 源, want) 全部对齐" % total if ok else "重建顺序：有失败")

    # 场景：want == 源格，而系统已经乱插过一通 —— 必须还原成开始顺序
    order0 = list("ABCDE")
    model = FakeModel(order0)
    model.move("E", 0)            # 系统按 4 列乱插一通
    model.move("B", 4)
    print("系统乱插后：", model.icons)
    model.apply_desired(desired_order(order0, "C", 2))   # 源 C 在 2 号格，want 也是 2
    if model.icons == order0:
        print("  ✓ want == 源格 → 还原成开始顺序 %s" % model.icons)
    else:
        print("  ✗ 没还原：%s" % model.icons)
        ok = False

    # 场景：源往左挪两格
    model = FakeModel(order0)
    model.apply_desired(desired_order(order0, "D", 1))
    if model.icons == ["A", "D", "B", "C", "E"]:
        print("  ✓ 源 D 拖到第 2 格 → %s" % model.icons)
    else:
        print("  ✗ 往左拖结果不对：%s" % model.icons)
        ok = False

    print("\n结果：", "全部通过" if ok else "有失败")
    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
