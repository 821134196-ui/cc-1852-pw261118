#!/usr/bin/env bash
#==============================================================================
# run_sim.sh —— Linux/macOS 等价的一键仿真流程(本机已用 Icarus 11.0 验证)。
# 用法: bash scripts/run_sim.sh
# 可用环境变量覆盖工具: IVERILOG=/path/iverilog VVP=/path/vvp bash scripts/run_sim.sh
#==============================================================================
set -euo pipefail
cd "$(dirname "$0")/.."

IVERILOG="${IVERILOG:-iverilog}"
VVP="${VVP:-vvp}"
PYTHON="${PYTHON:-python3}"

mkdir -p sim build

echo "[SIM] Compiling main self-checking testbench ..."
"$IVERILOG" -g2012 -Wall -o sim/tb_sim.vvp \
  rtl/dma_q2.v rtl/dma_arbiter.v tb/tb_cap7.v tb/tb_dma_arbiter.v

echo "[SIM] Running main testbench -> sim/sim_run.log ..."
"$VVP" sim/tb_sim.vvp > sim/sim_run.log 2>&1

echo "[SIM] Compiling dma_q2 directed unit test ..."
"$IVERILOG" -g2012 -Wall -o sim/tb_q2.vvp rtl/dma_q2.v tb/tb_q2.v

echo "[SIM] Running dma_q2 unit test -> sim/tb_q2.log ..."
"$VVP" sim/tb_q2.vvp > sim/tb_q2.log 2>&1

echo "[SIM] Running wait-cap policy model ..."
"$PYTHON" scripts/policy_model.py | tee sim/policy_model.log

echo
echo "[SIM] ---- key results ----"
grep -E '\[PHASE [ABCD]\].*(done|begin|held|switched|collided|complete)' sim/sim_run.log || true
grep -E '\[CAP7\] PASSED|===== TEST PASSED' sim/sim_run.log
grep -E '\[TB_Q2\] checks|===== TB_Q2 PASSED' sim/tb_q2.log
grep -E '^\[SUMMARY\]' sim/sim_run.log

# vvp 因 $finish 通常返回 0, 以 PASSED 标记作为真实判据
grep -q '===== TEST PASSED' sim/sim_run.log
grep -q '\[CAP7\] PASSED' sim/sim_run.log
grep -q '===== TB_Q2 PASSED' sim/tb_q2.log
! grep -q '\[ERROR' sim/sim_run.log || { echo "[SIM] unexpected [ERROR] lines"; exit 1; }

echo
echo "[SIM] ALL SIMULATIONS PASSED"
echo "[SIM] Waveforms: sim/dma_wave.vcd, sim/tb_q2_wave.vcd"
