@echo off
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0tools\build_windows.ps1"
if errorlevel 1 (
  echo BUILD FAILED - read the above diagnostics.
  pause
  exit /b 1
)
echo BUILD SUCCESS
pause
