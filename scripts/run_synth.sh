#!/usr/bin/env bash
#==============================================================================
# run_synth.sh —— Linux/macOS 等价的 Yosys 综合 + 锁存器扫描流程
# 用法: bash scripts/run_synth.sh
# 可用环境变量覆盖: YOSYS=/path/yosys bash scripts/run_synth.sh
#==============================================================================
set -euo pipefail
cd "$(dirname "$0")/.."

YOSYS="${YOSYS:-yosys}"
mkdir -p build

echo "[SYNTH] Running: yosys -s scripts/synth.ys"
"$YOSYS" -s scripts/synth.ys > build/yosys_log.txt 2>&1

echo "[SYNTH] Yosys check pass:"
grep -n 'Found and reported' build/yosys_log.txt

if ! grep -q 'Found and reported 0 problems' build/yosys_log.txt; then
  echo "[SYNTH] ERROR: yosys check reported problems" >&2
  exit 1
fi

echo "[SYNTH] Latch scan of build/dma_arbiter_synth.v ..."
if grep -qiE 'dlatch|latch' build/dma_arbiter_synth.v; then
  echo "[SYNTH] ERROR: latch-like cell/text found in netlist" >&2
  grep -inE 'dlatch|latch' build/dma_arbiter_synth.v | head
  exit 1
fi
echo "[SYNTH] No latch cells/text in netlist."

echo "[SYNTH] Flip-flop cells inferred:"
grep -E '\$_SDFF' build/yosys_log.txt | sort | uniq -c

echo "[SYNTH] SYNTHESIS OK: check clean, zero latches."
echo "[SYNTH] Netlist: build/dma_arbiter_synth.v"
echo "[SYNTH] Log:     build/yosys_log.txt"
