@echo off
rem ===========================================================================
rem synth_run.bat
rem   Synthesize dma_arbiter (with dma_q2) using Yosys and verify that the
rem   gate netlist contains no latches and that Yosys "check" is clean.
rem
rem Usage:
rem   scripts\synth_run.bat
rem
rem Requirements: yosys.exe on PATH (Yosys 0.2x for Windows).
rem Optional override:
rem   set YOSYS=C:\yosys\bin\yosys.exe
rem
rem Outputs:
rem   build\dma_arbiter_synth.v   flattened gate netlist
rem   build\yosys_log.txt        full synthesis log
rem ===========================================================================
setlocal
cd /d "%~dp0.."

if "%YOSYS%"=="" set "YOSYS=yosys"

if not exist build mkdir build

echo [SYNTH] Running: yosys -s scripts/synth.ys
"%YOSYS%" -s scripts/synth.ys > build\yosys_log.txt 2>&1
if errorlevel 1 (
  echo [SYNTH] Yosys exited with an error - see build\yosys_log.txt
  exit /b 1
)

echo [SYNTH] Checking Yosys check-pass result ...
findstr /C:"Found and reported 0 problems" build\yosys_log.txt >nul
if errorlevel 1 (
  echo [SYNTH] Yosys "check" reported problems - see build\yosys_log.txt
  exit /b 1
)

echo [SYNTH] Scanning build\dma_arbiter_synth.v for latch cells/text ...
findstr /I /C:"latch" build\dma_arbiter_synth.v
if not errorlevel 1 (
  echo [SYNTH] LATCH-LIKE TEXT FOUND IN NETLIST - design is NOT latch-free
  exit /b 1
)

echo [SYNTH] Latch scan clean (no DLATCH/LATCH in netlist).
echo [SYNTH] Cell statistics from log:
findstr /C:"Number of cells" build\yosys_log.txt
findstr /C:"$_SDFF" build\yosys_log.txt
echo.
echo [SYNTH] SYNTHESIS OK: check clean, zero latches.
echo [SYNTH] Netlist : build\dma_arbiter_synth.v
echo [SYNTH] Log     : build\yosys_log.txt
endlocal
exit /b 0
