#!/usr/bin/env python3
#==============================================================================
# policy_model.py —— 仲裁等待上限策略的周期级参考模型(设计期验证, 非仿真TB)
#
# 与 rtl/dma_arbiter.v 的调度规则一一对应:
#   * pass_cnt[c] = 当前队首在其 tenure 内被其他客户端成功授权让过的次数;
#   * 老化队首(pass_cnt >= AGE_TRIG)优先; 多个老化者取 pass_cnt 最大,
#     同计数按 (rr_ptr+1, ..., rr_ptr+4) 轮转扫描顺序取最先者;
#   * 无老化者时取队首快照优先级最高者, 同级按同一轮转扫描;
#   * 授权握手后被服务队首计数清零、rr 跟随被服务客户端; 其余有队首者 +1;
#   * 下游停收(ready=0)时授权进入 hold, 期间不推进仲裁/计数。
#
# 本脚本用 60 个随机种子(含背压/撤销/随机换表/计数器洪泛)加一个对抗性
# "三路低优先级同时到达 + 单路高优先级持续竞争" 队列, 核对硬上限 7。
#
# 结论(本机 python3 实测):
#   cap7_rr (严格等到第 7 次才轮转, AGE_TRIG=7 的 RR 变体): worst=9, 违规;
#   aged_max AGE_TRIG=6: worst=8, 违规;
#   aged_max AGE_TRIG=5 (RTL 默认): worst=7, 0 违规  <-- 交付配置
#   aged_max AGE_TRIG=4: worst=6, 0 违规(更早服务, 余量更大)
#
# 运行:  python3 scripts/policy_model.py        (Windows: py scripts\policy_model.py)
# 仅用标准库; 不安装任何东西。
#==============================================================================
import random
import sys

CAP = 7
N = 4


def run(seed, policy="aged_max", trig=5, cycles=2000, stall_prob=0.25,
        cancel_prob=0.02, sync_low=False):
    """返回 (服务时最大让过次数, 违规列表, 完成授权数)。"""
    rnd = random.Random(seed)
    table = [3, 0, 0, 0] if sync_low else [rnd.randrange(3) for _ in range(N)]
    queues = [[], [], [], []]          # 每项 {"id": int, "prio": 0..3}
    next_id = [1] * N
    pcnt = [0] * N
    rr = 0
    hold = None                       # (client, id, prio)
    max_seen_at_service = 0
    violations = []
    granted = 0

    for cyc in range(cycles):
        # 整版优先级表原子切换(仅影响之后的新入队; 模型入队时快照 table[c])
        if cyc in (300, 900, 1500):
            table = [rnd.randrange(3) for _ in range(N)]

        # 计数器驱动的持续竞争流量(每路最多 2 槽)
        for c in range(N):
            if len(queues[c]) < 2 and rnd.random() < 0.85:
                queues[c].append({"id": next_id[c], "prio": table[c]})
                next_id[c] += 1

        # 验收场景 (b): 多个低优先级请求同一拍到达 c1/c2/c3
        if sync_low and cyc == 50:
            for c in (1, 2, 3):
                queues[c] = [{"id": 100 + c, "prio": 0}]
                next_id[c] = 200 + c

        # 随机撤销(只删未发出授权的项; hold 中的队首受保护)
        if rnd.random() < cancel_prob:
            c = rnd.randrange(N)
            if queues[c]:
                idx = rnd.randrange(len(queues[c]))
                if not (hold is not None and hold[0] == c and idx == 0):
                    removed_head = (idx == 0)
                    del queues[c][idx]
                    if removed_head:
                        pcnt[c] = 0

        ready = rnd.random() > stall_prob

        # --- 仲裁(与 RTL always @* 同序) ---
        if hold is not None:
            g_c, g_id, g_prio = hold
            gv = True
        else:
            heads = [c for c in range(N) if queues[c]]
            if not heads:
                gv = False
            else:
                order = [(rr + 1 + i) % N for i in range(N)]
                aged = [c for c in heads if pcnt[c] >= trig]
                if policy == "cap7_rr":
                    # 对照策略: 只有达到硬上限 7 的队首才优先, 否则纯优先级+RR
                    pool = [c for c in heads if pcnt[c] >= CAP]
                    if pool:
                        win = next(c for c in order if c in pool)
                    else:
                        best = max(queues[c][0]["prio"] for c in heads)
                        win = next(c for c in order
                                   if c in heads and queues[c][0]["prio"] == best)
                elif policy == "aged_max":
                    if aged:
                        # 最大 pass 优先; 严格大于替换 => 同计数保留轮转最前者
                        bestc, bestk = None, -1
                        for c in order:
                            if c in aged and pcnt[c] > bestk:
                                bestk = pcnt[c]
                                bestc = c
                        win = bestc
                    else:
                        best = max(queues[c][0]["prio"] for c in heads)
                        win = next(c for c in order
                                   if c in heads and queues[c][0]["prio"] == best)
                else:
                    raise ValueError(policy)
                g_c = win
                g_id = queues[g_c][0]["id"]
                g_prio = queues[g_c][0]["prio"]
                gv = True

        # --- 握手 / 保持 ---
        if gv and ready:
            n_at = pcnt[g_c]
            max_seen_at_service = max(max_seen_at_service, n_at)
            if n_at > CAP:
                violations.append((cyc, g_c, g_id, n_at))
            granted += 1
            queues[g_c].pop(0)
            pcnt[g_c] = 0
            rr = g_c
            for c in range(N):
                if c != g_c and queues[c]:
                    pcnt[c] += 1
            hold = None
        elif gv and not ready:
            if hold is None:
                hold = (g_c, g_id, g_prio)
            # 已锁存则保持同一载荷, 仲裁冻结
        # else: 无请求

    return max_seen_at_service, violations, granted


def campaign(policy, trig, seeds=60):
    worst, violations, total_grants = 0, [], 0
    for seed in range(seeds):
        w, v, ng = run(seed, policy=policy, trig=trig)
        worst = max(worst, w)
        violations.extend(v)
        total_grants += ng
    # 对抗性同步低优先级队列
    w, v, ng = run(12345, policy=policy, trig=trig, cycles=1200,
                   stall_prob=0.0, cancel_prob=0.0, sync_low=True)
    worst = max(worst, w)
    violations.extend(v)
    total_grants += ng
    return worst, violations, total_grants


def main():
    print("== DMA arbiter wait-cap policy model (CAP=%d, N=%d) ==" % (CAP, N))
    results = {}
    for policy, trig in [("cap7_rr", 7), ("aged_max", 6),
                         ("aged_max", 5), ("aged_max", 4)]:
        worst, viol, ng = campaign(policy, trig)
        results[(policy, trig)] = (worst, len(viol))
        print("policy=%-9s AGE_TRIG=%d  worst_passes_at_service=%d  "
              "violations=%d  (grants modeled)" % (policy, trig, worst, len(viol)))
        for x in viol[:5]:
            print("   VIOL cyc=%d c=%d id=%d passes=%d" % x)

    worst5, viol5 = results[("aged_max", 5)]
    ok = (worst5 <= CAP and not viol5)
    print("")
    if ok:
        print("POLICY CHECK PASS: shipped configuration aged_max/AGE_TRIG=5 "
              "never exceeds %d bypasses (worst=%d)." % (CAP, worst5))
        return 0
    print("POLICY CHECK FAIL: shipped configuration violates the cap "
          "(worst=%d violations=%d)." % (worst5, len(viol5)))
    return 1


if __name__ == "__main__":
    sys.exit(main())
