@echo off
rem ===========================================================================
rem sim_run.bat
rem   Build and run the self-checking DMA arbiter testbenches with
rem   Icarus Verilog on Windows.
rem
rem Usage:
rem   scripts\sim_run.bat          compile + run all simulations
rem   scripts\sim_run.bat wave     ... and open sim\dma_wave.vcd in GTKWave
rem
rem Requirements: iverilog.exe and vvp.exe on PATH
rem   (Icarus Verilog for Windows installer adds them to PATH).
rem Optional overrides:
rem   set IVERILOG=C:\iverilog\bin\iverilog.exe
rem   set VVP=C:\iverilog\bin\vvp.exe
rem
rem Note: the testbench ends with $finish and vvp itself returns 0 even when
rem   a checker fails, so success is decided by the PASSED markers below.
rem ===========================================================================
setlocal
cd /d "%~dp0.."

if "%IVERILOG%"=="" set "IVERILOG=iverilog"
if "%VVP%"==""      set "VVP=vvp"

if not exist sim   mkdir sim
if not exist build mkdir build

echo [SIM] === Compiling main self-checking testbench ===
"%IVERILOG%" -g2012 -Wall -o sim\tb_sim.vvp rtl\dma_q2.v rtl\dma_arbiter.v tb\tb_cap7.v tb\tb_dma_arbiter.v
if errorlevel 1 (
  echo [SIM] COMPILE FAILED: main testbench
  exit /b 1
)

echo [SIM] === Running main testbench -^> sim\sim_run.log ===
"%VVP%" sim\tb_sim.vvp > sim\sim_run.log 2>&1

echo [SIM] === Compiling dma_q2 directed unit test ===
"%IVERILOG%" -g2012 -Wall -o sim\tb_q2.vvp rtl\dma_q2.v tb\tb_q2.v
if errorlevel 1 (
  echo [SIM] COMPILE FAILED: tb_q2
  exit /b 1
)

echo [SIM] === Running dma_q2 unit test -^> sim\tb_q2.log ===
"%VVP%" sim\tb_q2.vvp > sim\tb_q2.log 2>&1

echo.
echo [SIM] ---- key results from sim\sim_run.log ----
findstr /C:"[PHASE A] done" /C:"[PHASE B] done" /C:"[PHASE C]" /C:"[PHASE D]" /C:"[SUMMARY]" sim\sim_run.log
findstr /C:"[CAP7] PASSED" sim\sim_run.log
findstr /C:"===== TEST PASSED" sim\sim_run.log
echo [SIM] ---- dma_q2 unit test ----
findstr /C:"[TB_Q2] checks" /C:"===== TB_Q2 PASSED" sim\tb_q2.log

set "RC=0"
findstr /C:"===== TEST PASSED" sim\sim_run.log >nul
if errorlevel 1 set "RC=1"
findstr /C:"[CAP7] PASSED" sim\sim_run.log >nul
if errorlevel 1 set "RC=1"
findstr /C:"===== TB_Q2 PASSED" sim\tb_q2.log >nul
if errorlevel 1 set "RC=1"

if not "%RC%"=="0" (
  echo.
  echo [SIM] ============================================================
  echo [SIM] SIMULATION FAILED - inspect sim\sim_run.log and sim\tb_q2.log
  echo [SIM] ----- last 40 lines of sim\sim_run.log -----
  powershell -NoProfile -ExecutionPolicy Bypass -Command "Get-Content -Tail 40 sim\sim_run.log"
  echo [SIM] ============================================================
  exit /b 1
)

echo.
echo [SIM] ALL SIMULATIONS PASSED
echo [SIM] Waveforms: sim\dma_wave.vcd  (main TB, all phases)
echo [SIM]              sim\tb_q2_wave.vcd (queue unit test)
if /I "%~1"=="wave" (
  echo [SIM] Launching GTKWave with sim\dma_wave.vcd ...
  start "" gtkwave sim\dma_wave.vcd
)
endlocal
exit /b 0
