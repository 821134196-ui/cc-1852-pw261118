# 四路 DMA 客户端共享写入口仲裁器 —— 可综合 RTL + 自检 Testbench 交付包

四个 DMA 客户端共享一个写授权端口，每客户端 **2 个待发槽位**，**只有队首参与仲裁**。
本包交付：

- 可综合 Verilog-2001 RTL（入队/深度-2 队列 + 四客户端仲裁/整版换表/老化上限/背压保持/撤销）；
- 三套自检 testbench（顶层全场景、精确 7 次边界子测试、队列定向回归）；
- 纯本地 Python 等待上限策略模型（可复算保证）；
- Windows 一键脚本（`.bat`）与 Linux 等价脚本、Yosys 综合脚本；
- 本环境（Linux + Icarus 11.0 + Yosys 0.23 + Python 3.11）的实测通过记录。

全部激励由**计数器/指定节拍**产生，请求号为**每路本地单调号**；监视器只从握手累计；
**无预录波形、无厂商 IP、无需联网、未安装任何工具**。

---

## 1. 目录结构

```
workspace/
├── README.md                     本说明
├── rtl/
│   ├── dma_q2.v                  单客户端深度-2 队列（入队/移位/任意槽撤销/队首锁定）
│   └── dma_arbiter.v            顶层：4×dma_q2 + 优先级表 + 仲裁器 + 保持 FSM + 计数/RR
├── tb/
│   ├── tb_dma_arbiter.v         顶层自检 TB：A/B/C/D 四验收波形 + 参考模型 + 规则复算
│   ├── tb_cap7.v                 独立例化 AGE_TRIG=7 的 DUT，精确"7 次让过后服务"边界测试
│   └── tb_q2.v                   dma_q2 定向单元测试（23 项检查，含同拍 pop+push 回归）
├── scripts/
│   ├── sim_run.bat               【Windows】编译并运行全部仿真，grep PASSED 标记判据
│   ├── synth_run.bat            【Windows】Yosys 综合 + check + 网表锁存扫描
│   ├── run_all.bat               【Windows】依次跑仿真 + 综合（可带 wave 参数）
│   ├── run_sim.sh                【Linux】等价一键仿真（本环境已实跑通过）
│   ├── run_synth.sh              【Linux】等价综合 + 锁存扫描（本环境已实跑通过）
│   ├── synth.ys                  Yosys 脚本（read_verilog → synth -flatten → check → stat → write）
│   └── policy_model.py           等待上限策略周期模型 + 60 种子/对抗场景自检（stdlib only）
├── sim/                          仿真产物（.vvp/.vcd/.log，可由脚本重建）
└── build/                        综合产物（dma_arbiter_synth.v / yosys_log.txt）
```

> `sim/`、`build/` 下的产物已在 `.gitignore` 中按类型忽略；源码与脚本全部入库即可交付。

---

## 2. 需求逐条对照

| 需求 | 实现位置 | 验证方式 |
|---|---|---|
| 四客户端共享一个写 grant 端口，每路两个 pending 槽，仅队首仲裁 | `rtl/dma_q2.v`（`v0/v1`，`head_*` 只接槽0）；`rtl/dma_arbiter.v` generate 4 例 | 全部 TB；`tb_q2` 23 项 |
| 可综合的入队与授权模块 | 两个 RTL 文件均为可综合同步 RTL，无 initial/延迟（TB 除外） | Yosys `synth -flatten` 通过，0 锁存 |
| 优先级表**整版原子切换** | `tbl_commit` 单拍，时序块中 `for k` 同沿锁存整个 `tbl_prio[4*PW]` | Phase C 在背压保持中换表，`tbl_out` 整版更新并比对 |
| 已入队请求**沿用接收时优先级**（每请求快照） | 入队握手时 `dma_q2.enq_prio = prio_tbl[c]`，快照存入槽位 `pr0/pr1`；换表只改 `prio_tbl` | Phase C：换表后保持中的 c2 请求仍是快照 `prio=2`（新表 c2=0），回执 `prio=2` |
| 撤销只能移除**尚未发出授权**的请求；撤销与授权同拍相撞必须输给授权 | 队首锁定窗口 `head_locked` = 本拍组合赢家或保持寄存器持有；`rm0` 含 `!head_locked`；同拍撞授权时 `cancel_will_remove=0`、`cancel_removed=0` | Phase C 撞保持授权 `removed=0`；Phase D-D1 撞当拍授权 `removed=0`；`tb_q2` locked 用例 |
| 下游 `grant_ready` 低时，已发出授权载荷保持不变、直到被接收；保持期间仲裁冻结 | `grant_hold/hold_c/hold_id/hold_prio` 保持寄存器；grant mux 在 hold 期间只输出保持寄存器；FSM 等 ready | Phase C：拉低 ready → 锁存 → 换表/撤销期间载荷不变 → 拉高后同一次授权完成且仅一次 |
| 每个请求**最多授权一次**（逐项回执） | 授权握手即从队列弹出；TB 用 `{client,id}` 台账 `grant_seen[1024]` 查重、`enq_seen` 查未入队 | 全程 0 重复/0 幽灵回执；终账 `enq − cancel_ok = grant`，参考 FIFO 全部排空 |
| 最高快照优先级优先；同级轮转 RR | 组合仲裁器：先老化通道，否则取 `max(head_prio)`，再按 `rot_scan(rr_ptr,i)=(rr_ptr+1+i) mod 4` 扫描 | 监视器每一个直接授权周期用 DUT 状态独立复算规则并比对（本跑 0 处不符） |
| 连续等待队首最多让其他客户端成功授权 **7** 次；允许提前服务低优先级队首 | `pass_cnt` 队首 tenure 计数；默认 `AGE_TRIG=5` 提前老化；老化者取最大计数、同计数轮转；硬上限 7 | `policy_model.py` 证明默认配置 worst=7/0 违规；TB 每拍 `#2` 比对计数并查 `>7`；Phase B 真实 RTL 测得同步低队列服务点 **5/6/7**；`tb_cap7` 字面阈值 7 边界精确通过 |
| 验收波形 (a) 持续竞争 | Phase A：四路各 16 个单调号并发洪泛 | 64 入队 / 64 授权，18 次老化授权，0 错误 |
| (b) 多个低优先级请求同时到达 | Phase B：c1/c2/c3 在**同一下降沿**各发一个低号，c0 保持 valid 高速竞争 | 三个低请求回执齐全，服务让过数 `5/6/7`，3 次老化授权 |
| (c) 背压期间换表 | Phase C：指定拍拉低 ready、入队 c2；保持后 `bC+8` 整版换表 | 表更新、载荷快照不变、最终一次回执 |
| (d) 撤销撞授权 | Phase C 撞**保持中**授权（拒）；Phase D-D1 撞**当拍握手**授权（拒）；D-D2 同拍撤销另一队首（成） | 两次碰撞 `removed=0`；D2 `c=2 id=020 removed=1`，终账平衡 |
| Yosys 综合不产生锁存器 | 统一赋值/默认值覆盖所有组合 reg；时序块只在时钟沿更新 | 网表中 `latch/dlatch` 匹配数 **0**；Yosys `check` 三次 `Found and reported 0 problems`；统计只有 `$_SDFF*` 触发器 |
| 四路只送本地单调请求号、计数器制造竞争、撤销/换表/背压撞指定拍、监视器从握手累计让过数、无预录波形/厂商 IP | 见 `tb_dma_arbiter.v` 任务与 `stim_main` | 代码即证据；日志含 beat 锚点 |

---

## 3. 仲裁与"等待上限 7"策略

### 3.1 状态与计数

- 每个客户端队列有 `v0/id0/pr0`（队首）与 `v1/id1/pr1`（次槽）。
- `pass_cnt[c]`：**当前队首**连续等待期间，其他客户端完成的 grant 握手数。
  - 本客户端队首被授权消费 → 清零（次槽上移成为新队首，重新计 tenure）；
  - 本客户端队首被成功撤销 → 清零；
  - 其他客户端每完成一次授权且本客户端旧队首当拍有效 → +1（饱和）。
- `rr_ptr`：最近一次完成授权的客户端；同优先级轮转扫描从 `rr_ptr+1` 开始。

### 3.2 每拍选择顺序（与 RTL `always @*` 完全一致）

1. **老化通道**：在所有 `head_vld[c] && pass_cnt[c] >= AGE_TRIG` 的队首中，
   按轮转顺序扫描，取 `pass_cnt` **最大**者（严格大于才替换 → 同计数取轮转最前者）。
2. **常规通道**：没有老化队首时，取队首**快照优先级**最大者；同优先级按轮转扫描取第一个。
3. grant 通道：无保持时 `grant_valid=win_v` 且载荷来自胜出队首；
   `grant_valid && grant_ready` 同拍握手即完成并弹出。

默认参数 `AGE_TRIG=5`（`STARVE_LIMIT=7` 仅作 TB 核对阈值）。

### 3.3 为什么不是"严格等到第 7 次才轮转"

周期模型（`scripts/policy_model.py`，与 RTL 同规则）对 60 个随机种子
（含 25% 背压、2% 撤销、三次随机整版换表、计数器洪泛）加一个对抗性
"c1/c2/c3 低优先级同拍到达 + c0 高优先级持续占用"场景，实测：

```
policy=cap7_rr   AGE_TRIG=7  worst_passes_at_service=9  violations=177   # 严格第7次RR: 会破上限
policy=aged_max  AGE_TRIG=6  worst_passes_at_service=8  violations=8     # 余量不足
policy=aged_max  AGE_TRIG=5  worst_passes_at_service=7  violations=0     # 交付配置: 恰好在7内
policy=aged_max  AGE_TRIG=4  worst_passes_at_service=6  violations=0     # 更早服务
POLICY CHECK PASS: shipped configuration aged_max/AGE_TRIG=5 never exceeds 7 bypasses (worst=7).
```

同步低优先级队列同时在第 5 拍老化后，max-count + 轮转排空会形成
`5 → 6 → 7` 的级联：最先被扫到的低队首以 5 次让过服务，下一个在当拍
他人授权后计数变 6，最后一个变 7 并立即被老化通道选中——**硬上限 7 被真实触到但不被越过**，
且符合题目"允许提前服务低优先级队首，不要求等到第七次才改变顺序"。
该级联已在真实 RTL 仿真的 Phase B 中实测到（日志 `served pass counts c1/c2/c3 = 5/6/7`）。

`tb_cap7` 则用 `AGE_TRIG=7` 的独立 DUT 实例做**字面边界**定向测试：
高优先级三路持续洪泛，星客 c3/id77 在高流量建立后入队，记录到的序列为

```
post-mark grant sequence:
  #0=c2/id31 #1=c0/id11 #2=c1/id22 #3=c2/id32 #4=c0/id12 #5=c1/id23
  #6=c2/id33 #7=c3/id77
[CAP7] PASSED: exactly 7 high-priority bypass grants then c3/id77 served (pass=7)
```

---

## 4. 接口与时序约定（摘要）

`dma_arbiter` 主要端口（完整定义见 `rtl/dma_arbiter.v`）：

- 表：`tbl_commit`（单拍选通）、`tbl_prio[4*PW-1:0]`（第 c 项在 `[c*PW +: PW]`）、`tbl_out`；
  复位默认全 3，TB 复位后立即整版提交。
- 入队：`enq_valid[3:0] / enq_ready[3:0]`（每路 ready = 该路次槽空），
  `enq_id[4*ID_W-1:0]`（第 c 路在 `[c*ID_W +: ID_W]`）；`enq_prio` 由 DUT
  内部当前表项快照，外部无需提供。
- 撤销：`cancel_valid` 单拍 + `cancel_client[1:0]` + `cancel_id[7:0]`；
  `cancel_ack` 为下一拍寄存应答，`cancel_removed` 表示本命令是否真的移除；
  `cancel_will_remove` 是与寄存结果同源的组合判定，供监视器同拍核对。
- 授权：`grant_valid / grant_ready` valid/ready 握手；`grant_client / grant_id / grant_prio`
  在有效期间稳定（背压时由保持寄存器保证）。
- 观测：`head_vld[3:0]`、`aged[3:0]`、`pass_cnt_out[4*8-1:0]`、
  `head_id_out`、`head_prio_out`、`grant_hold_dbg`。

时序约定：TB 统一在**下降沿**驱动激励、在**上升沿**采样 DUT；监视器在上升沿
active 区按"旧队首集合"记账，`#2` 后再做 NBA 落定比对，避免同沿入队/授权的竞争误判。

---

## 5. 自检 Testbench 如何工作

### 5.1 `tb_dma_arbiter.v`（顶层，实例化 `tb_cap7`）

- 时钟 10 ns 周期；`beat` 在下降沿计数，所有指定拍激励用 `wait_beat(B)` 锚定；
  看门狗 2 ms 超时打印 `WATCHDOG` 并结束。
- **参考模型**：每路一个 128 深 FIFO `mq_id`；监视器按 enq 握手追加、按 grant
  握手核对队首 ID 后弹出、按 cancel 按 ID 删除（并回报是否删的是队首）。
- **回执台账**：`enq_seen[c*256+id]`、`grant_seen[c*256+id]`，检查
  "未入队却授权"、"同一请求授权两次"。
- **让过计数镜像**：严格按 RTL 优先级（被服务清零 / 队首撤销清零且不增 /
  否则旧 `head_vld=1` 才 +1）维护 `mon_pass`；每次 grant 记录该队首服务前
  的 `serv_pass[c]`；任何计数 >7 立即报错。
- **规则复算** `check_rule`：每次直接授权（非保持完成）用 DUT 状态输出独立
  计算老化最大计数+轮转、或最高优先级+轮转，与实际 `grant_client` 比对。
- **落定比对**：每个上升沿 `#2` 比较 4 个 `pass_cnt_out` 与 `mon_pass`，
  检查硬件计数 ≤7、`dut.rr_ptr` 跟随最近授权客户端。
- 四个阶段（详见文件头注释与 `stim_main`）：
  - **A 持续竞争**：表 `(c0,c1,c2,c3)=(2,0,3,1)`，fork 四路 `gen_client(c,16)`；
  - **B 同时低到达**：表 `(3,0,0,0)`，`flood_hold(0,70)` 保持 c0 valid 的计数器
    洪泛，`burst_lows` 在同一下降沿发送 c1/c2/c3 低号；
  - **C 背压+换表+撤保持**：表 `(1,1,2,1)`，`grant_ready=0`，入队 c2/id（快照 2），
    保持建立后在 `bC+8` 提交 `(3,3,0,3)`，`bC+14` 撤销该保持授权（必须失败），
    `bC+22` 恢复 ready；
  - **D 撞授权**：表全 1（纯轮转），`fill_all_two` 制造 8 项积压；
    `bD+2` 对当拍赢家发起撤销（授权优先，`removed=0`）；`bD+4` 撤销另一个
    非赢家队首（成功，`removed=1`）。
- 汇总判定：等待 `main_done && cap7_done`，核对
  `enq_total - cancel_ok_total == grant_total` 且四路参考模型排空；
  无错误则打印 `===== TEST PASSED: ... =====`。

### 5.2 `tb_cap7.v`（精确边界子测试）

独立例化 `dma_arbiter`（`AGE_TRIG=7`），自带监视器与 `{client,id}` 去重台账。
先启动 c0/c1/c2 三个后台单调洪泛，等三路高队首稳定后再入队星客 c3/id77，
以当时 `g_count` 为 mark；检查 mark 后前 7 次授权全部来自 c0–c2 且三者都出现
（真实轮转），第 8 次恰为 c3/id77，且 c3 被服务当拍更新前 `pass_cnt[3]==7`，
全程计数不超过 7、无重复回执。

### 5.3 `tb_q2.v`（队列单元回归）

23 项检查覆盖复位、入队顺序/快照、满 ready、次槽撤销、队首撤销上移、
**同拍 grant_take+push 不丢项（本次修复的真实 bug 回归）**、
**同拍 cancel-head+push**、locked 拒撤、两槽移位与排空。
该测试曾对修复前的旧队列实现跑出 3 个错误（两个碰撞回归点 + 级联），
对修复后 RTL 全部通过。

---

## 6. Windows 仿真命令

### 方式一：一键脚本（推荐）

在包根目录（`README.md` 所在目录）打开 **cmd** 或 **PowerShell**：

```bat
scripts\sim_run.bat
```

需要波形并自动启动 GTKWave：

```bat
scripts\sim_run.bat wave
```

脚本会：编译主 TB 与 `tb_q2` → 运行并写 `sim\sim_run.log`、`sim\tb_q2.log`
→ 打印关键阶段行 → 用 `findstr` 核对三个 PASSED 标记，失败时打印日志尾部并返回
退出码 1。若 Icarus 不在 PATH，可先指定：

```bat
set IVERILOG=C:\iverilog\bin\iverilog.exe
set VVP=C:\iverilog\bin\vvp.exe
scripts\sim_run.bat
```

### 方式二：手动命令（cmd / PowerShell 通用）

```bat
mkdir sim 2>nul

iverilog -g2012 -Wall -o sim\tb_sim.vvp rtl\dma_q2.v rtl\dma_arbiter.v tb\tb_cap7.v tb\tb_dma_arbiter.v
vvp sim\tb_sim.vvp > sim\sim_run.log 2>&1

iverilog -g2012 -Wall -o sim\tb_q2.vvp rtl\dma_q2.v tb\tb_q2.v
vvp sim\tb_q2.vvp > sim\tb_q2.log 2>&1

python scripts\policy_model.py
```

> 注意：testbench 结尾调用 `$finish`，`vvp` 进程退出码通常为 0，**请以日志中的
> `===== TEST PASSED` / `[CAP7] PASSED` / `===== TB_Q2 PASSED` 为准**
> （`.bat` 已自动处理）。PowerShell 中若 `python` 不可用可试 `py scripts\policy_model.py`；
> 策略模型只用于设计期佐证，不影响 RTL 仿真判据。

### 期望结果（本交付随包参数的参考实测）

`sim\sim_run.log` 关键行：

```
[CAP7 ] post-mark grant sequence: #0=c2/id31 #1=c0/id11 #2=c1/id22 ... #6=c2/id33 #7=c3/id77
[CAP7] PASSED: exactly 7 high-priority bypass grants then c3/id77 served (pass=7)
[PHASE A] done: enq=64 grant=64 aged_grants=18 beat=77
[PHASE B] done: ... served pass counts c1/c2/c3 = 5/6/7; new aged grants=3 beat=154
[PHASE C] table switched at beat=170; held grant still uses receive-time prio=2
[PHASE C] cancel collided with held grant ... -> removed=0 (expected 0)
[CANCEL] beat=199 removed non-winning head c=2 id=020 -> removed=1
[SUMMARY] enq_handshakes=143 grant_handshakes=142 cancel_removed=1
===== TEST PASSED: all scenarios, cap checks and receipts OK =====
```

`sim\tb_q2.log`：

```
[TB_Q2] checks=23 errors=0
===== TB_Q2 PASSED: dma_q2 directed corner checks OK =====
```

日志中 `[ERROR` 行数应为 **0**（可用 `findstr /C:"[ERROR" sim\sim_run.log` 自查，无输出即干净）。

---

## 7. Windows 综合命令（Yosys，无锁存器）

一键：

```bat
scripts\synth_run.bat
```

或手动：

```bat
mkdir build
yosys -s scripts\synth.ys > build\yosys_log.txt 2>&1

findstr /C:"Found and reported 0 problems" build\yosys_log.txt
findstr /I /C:"latch" build\dma_arbiter_synth.v
```

第二条 `findstr` **无任何输出**（返回码 1）即网表不含 latch 字样/单元；
`synth_run.bat` 已把这两步做成自动判据并在发现 latch 时返回 1。

`scripts\synth.ys` 内容：

```tcl
read_verilog -sv rtl/dma_q2.v
read_verilog -sv rtl/dma_arbiter.v
synth -top dma_arbiter -flatten
check
stat
write_verilog -noexpr build/dma_arbiter_synth.v
```

> RTL 是纯 Verilog-2001 写法；`read_verilog -sv` 对普通 Verilog 完全兼容，
> 也可改成 `read_verilog`。综合目标顶层为 `dma_arbiter`（内部已例化 4 个 `dma_q2`）。

也可一条命令全跑：`scripts\run_all.bat`。

### 本环境实测综合证据（Yosys 0.23）

- `check` 三次均 `Found and reported 0 problems.`；
- `build/dma_arbiter_synth.v`（9919 行）中 `grep -iE 'dlatch|latch'` 匹配数 **0**；
  Yosys `PROC_DLATCH` 对组合仲裁信号逐个打印 `No latch inferred ...`；
- 单元统计 1499 cells，时序单元仅：
  `$_SDFF_PN0_` ×91、`$_SDFFE_PN0P_` ×14、`$_SDFFE_PN1P_` ×8、`$_SDFFE_PP0P_` ×32，
  其余全为 `$_AND_/$_OR_/$_MUX_/...` 组合门；
- 仅有两条良性警告：`Replacing memory \prio_tbl / \pass_cnt with list of registers`
  （非综合存储的 unpacked 数组被展开为触发器，符合预期）。

---

## 8. 波形查看

仿真自动 dump（仅输出，不作输入）：

- 主全场景波形：`sim\dma_wave.vcd`（含 DUT、tb_cap7 与全部内部状态）；
- 队列单元波形：`sim\tb_q2_wave.vcd`。

安装 GTKWave 后：

```bat
gtkwave sim\dma_wave.vcd
```

或 `scripts\sim_run.bat wave` 自动打开主波形。重点观察：
Phase C 的 `grant_hold/hold_id/hold_prio` 在换表前后保持；
Phase B 的 `pass_cnt_out[1..3]` 走到 5/6/7；
Phase D 撤销脉冲与 `cancel_removed` 的同拍关系。

---

## 9. 本机（Linux）实际执行的命令与结果

交付前在 `/workspace` 下用本机已有工具完成（未安装任何软件、未调用 Docker/WSL 工具）：

```bash
# 主仿真
iverilog -g2012 -Wall -o sim/tb_sim.vvp \
  rtl/dma_q2.v rtl/dma_arbiter.v tb/tb_cap7.v tb/tb_dma_arbiter.v
vvp sim/tb_sim.vvp > sim/sim_run.log 2>&1

# 队列单元
iverilog -g2012 -Wall -o sim/tb_q2.vvp rtl/dma_q2.v tb/tb_q2.v
vvp sim/tb_q2.vvp > sim/tb_q2.log 2>&1

# 策略模型
python3 scripts/policy_model.py

# 综合 + 锁存扫描
yosys -s scripts/synth.ys > build/yosys_log.txt 2>&1
grep -iE 'dlatch|latch' build/dma_arbiter_synth.v   # 无匹配
```

或直接 `bash scripts/run_sim.sh`、`bash scripts/run_synth.sh`（均已实跑返回 0）。

工具版本：`iverilog`/`vvp` 11.0、`yosys` 0.23、`python3` 3.11.2。
编译仅有 Icarus 对 `always @*` 敏感列表含整个 unpacked 数组的良性提示。

### 调试中发现并修复的真实 RTL 缺陷（已回归锁定）

首版 `dma_q2` 的时序块在"队首同拍被 `grant_take`/`rm0` 消费、且新请求同拍
入队到仅有队首的队列"时，先执行队首移位/清空分支、跳过了 `push && push_to_head`
写入，又因 `push_to_head=1` 关闭了槽1写入，导致**本次入队握手成功但请求丢失**
（整仿表现为 90 入队 / 81 授权、参考 FIFO 失配）。已改为**统一下一状态块**：
先用局部临时量按"默认保持 → 处理次槽撤销 → 队首移除并上移 → 入队填空槽"
顺序计算，最后统一 NBA 赋值；`tb_q2` 两个同拍碰撞用例对旧实现必失败、对新实现通过。

---

## 10. 未验证 / 环境限制说明（如实声明）

- 本交付的功能与综合验证在 **Linux 原生 Icarus/Yosys** 上完成；
  `scripts\*.bat` 按 Windows 版 Icarus/Yosys 的标准用法编写且为纯 ASCII，
  但**未在真实 Windows 上执行**（当前会话工具集不提供 Windows cmd 执行途径，
  且按要求未调用 Docker/WSL 作为工具）。在 Windows 上若 `iverilog/vvp/yosys`
  已加入 PATH，`scripts\sim_run.bat` 与 `scripts\synth_run.bat` 可直接使用；
  如安装路径特殊，用脚本顶部的 `IVERILOG/VVP/YOSYS` 环境变量覆盖。
- 本机未安装 `gtkwave`、`verilator`、`make`：未使用它们；VCD 已生成，
  GUI 波形查看需在装有 GTKWave 的机器上进行（本环境未验证 GUI）。
- 未做 FPGA 厂商工具（Vivado/Quartus）综合与时序分析；RTL 刻意使用
  Verilog-2001 可综合子集与简单同步设计，Yosys 门级结果无锁存，
  但目标器件的时序/资源需在对应工具中另行评估。
- 所有激励号、节拍、偏移均为 TB 内确定性常量，仿真可重复；无随机种子依赖
  （`policy_model.py` 的随机 campaign 仅用于设计期策略论证，不参与 RTL 判据）。
