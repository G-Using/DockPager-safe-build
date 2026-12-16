#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""1.7.74 回归：用手指位置闸门 + 空档锁存，重放 1.7.73 真机报告里的那两段拖拽。

报告数据（22:38:28.5 ~ 22:38:29.6，iPhone15,3 / iOS 16.5，Dock 8 个图标、每页 5）：
    格位快照：8 格 / 首格 67.0 / 格宽 74.0 / 源第 5 格        → 源格 4、rowInset 30
    让位：手指 371.7 / want 4      （拖拽起点）
    让位：手指 128.7 / want 1      （手指往左拖到第 2 格）
     … 一路到 145.0 / want 1
    让位：手指 371.7 / want 4      ← 25ms 后又冒出起点坐标（会话回吐旧值）
结论：1.7.73 在最后一拍把 want 改回 4，等于源格 ⇒ 不落位 ⇒ 松手弹回原位。
"""
import math

PITCH = 74.0
ROW_INSET = 30.0          # 首格中心 67.0 = 30 + 0*74 + 37
COUNT = 8
SRC_SLOT = 4


def slot_center(slot):
    return ROW_INSET + slot * PITCH + PITCH * 0.5


def want_for(finger, count, previous):
    """GP_dragSlotForX 的等价实现（含 6% 迟滞）。"""
    if count <= 0:
        return -1
    best, best_d = 0, float("inf")
    for slot in range(count):
        d = abs(finger - slot_center(slot))
        if d < best_d:
            best_d, best = d, slot
    if previous is not None and 0 <= previous < count and previous != best:
        if best_d > abs(finger - slot_center(previous)) - PITCH * 0.06:
            return previous
    return best


class Gate:
    """GP_gateDragFinger 的等价实现。"""

    def __init__(self, enabled=True):
        self.enabled = enabled
        self.accepted = None
        self.at = None
        self.frozen = False
        self.blocked = 0

    def feed(self, candidate, t):
        if candidate is None:
            return self.accepted
        if not self.enabled:                 # 1.7.73 的行为：来什么用什么
            self.accepted, self.at = candidate, t
            return candidate
        if self.frozen and self.accepted is not None:
            return self.accepted
        if self.accepted is not None and self.at is not None:
            jump = abs(candidate - self.accepted)
            dt = t - self.at
            if jump > PITCH * 2.0 and dt < 0.12:
                self.blocked += 1
                return self.accepted
        self.accepted, self.at = candidate, t
        return candidate

    def freeze(self):
        self.frozen = True


# (相对毫秒, 手指 x, 来源) —— 取自真机报告的时间线
TIMELINE = [
    (0,    371.7, "拖拽起点"),
    (390,  371.7, "会话"),
    (480,  375.0, "会话"),
    (486,  372.7, "会话"),
    (894,  128.7, "触摸"),
    (902,  126.3, "触摸"),
    (911,  123.7, "触摸"),
    (919,  121.3, "触摸"),
    (928,  119.0, "触摸"),
    (935,  116.7, "触摸"),
    (943,  114.3, "触摸"),
    (961,  110.7, "触摸"),
    (978,  107.7, "触摸"),
    (994,  105.3, "触摸"),
    (1044, 103.0, "触摸"),
    (1189, 106.3, "触摸"),
    (1205, 111.0, "触摸"),
    (1218, 115.7, "触摸"),
    (1227, 118.0, "触摸"),
    (1244, 122.0, "触摸"),
    (1252, 124.3, "触摸"),
    (1269, 128.0, "触摸"),
    (1287, 132.0, "触摸"),
    (1303, 135.3, "触摸"),
    (1320, 139.0, "触摸"),
    (1336, 142.0, "触摸"),
    (1370, 145.0, "触摸"),
    (1395, 371.7, "会话回吐"),   # ← 1.7.73 就是被这一拍坑死的
]


def run(gated, freeze_at=1370):
    gate = Gate(enabled=gated)
    previous = None
    drop_want = None
    for ms, x, src in TIMELINE:
        t = ms / 1000.0
        finger = gate.feed(x, t)
        if gated and freeze_at is not None and ms == freeze_at:
            gate.freeze()
        want = want_for(finger, COUNT, previous)
        previous = want
        if want >= 0:
            drop_want = want
    return gate, drop_want


def main():
    ok = True

    gate_off, want_off = run(gated=False)
    gate_on, want_on = run(gated=True)

    print("1.7.73（无闸门）：落点 want =", want_off,
          "→", "不落位（want == 源格）" if want_off == SRC_SLOT else "落位")
    print("1.7.74（有闸门）：拦下脏值 %d 次，落点 want = %d → 落到第 %d 格"
          % (gate_on.blocked, want_on, want_on + 1))

    if want_off == SRC_SLOT:
        print("  ✓ 已复现 1.7.73 的「松手弹回原位」")
    else:
        print("  ✗ 没复现出 1.7.73 的问题，时间线或闸门口径不对")
        ok = False

    if want_on == 1:
        print("  ✓ 1.7.74 把落点锁在第 2 格（用户手指停的位置）"
              "（松手冻结生效：%s）" % ("是" if gate_on.frozen else "否"))
    else:
        print("  ✗ 1.7.74 落点仍不对：want =", want_on)
        ok = False

    # 场景 B：假设系统根本没把「手指抬起」这一个触摸事件发下来（冻结失效），
    # 只剩跳变闸门兜底 —— 也必须守住第 2 格。
    gate_b, want_b = run(gated=True, freeze_at=None)
    print("场景 B（只有跳变闸门，冻结没触发）：拦下脏值 %d 次，落点 want = %d"
          % (gate_b.blocked, want_b))
    if want_b == 1 and gate_b.blocked >= 1:
        print("  ✓ 单靠闸门也守住了落点")
    else:
        print("  ✗ 闸门没能兜住：want =", want_b, "拦下", gate_b.blocked)
        ok = False

    # 落位之后整排的中心：源进第 1 格，其余顺次让开，必须互不相同
    others = [s for s in range(COUNT) if s != SRC_SLOT]
    centers = []
    for j, orig in enumerate(others):
        centers.append(slot_center(j if j < want_on else j + 1))
    centers.append(slot_center(want_on))
    centers.sort()
    gaps = [round(b - a, 1) for a, b in zip(centers, centers[1:])]
    distinct = len(set(round(c, 1) for c in centers)) == COUNT
    print("  落位后 8 个中心：%s" % ", ".join("%.0f" % c for c in centers))
    print("  相邻间距：%s" % gaps)
    if distinct and min(gaps) >= 1.0:
        print("  ✓ 没有两个图标落在同一个中心（间距最小 %.1f）" % min(gaps))
    else:
        print("  ✗ 仍有重叠")
        ok = False

    print("\n结果：", "全部通过" if ok else "有失败")
    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
