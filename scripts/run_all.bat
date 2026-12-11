@echo off
rem ===========================================================================
rem run_all.bat - Run simulation checks and Yosys synthesis in one go.
rem Usage: scripts\run_all.bat [wave]
rem ===========================================================================
setlocal
call "%~dp0sim_run.bat" %*
if errorlevel 1 (
  echo [ALL] Simulation failed; skipping synthesis.
  exit /b 1
)
call "%~dp0synth_run.bat"
if errorlevel 1 (
  echo [ALL] Synthesis/latch check failed.
  exit /b 1
)
echo [ALL] All delivered checks passed (simulation + synthesis).
endlocal
exit /b 0
