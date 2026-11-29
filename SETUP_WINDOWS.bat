@echo off
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0tools\setup_windows.ps1"
if errorlevel 1 (
  echo SETUP FAILED - read the diagnostics above.
  pause
  exit /b 1
)
echo SETUP COMPLETE - run BUILD_WINDOWS.bat next.
pause
