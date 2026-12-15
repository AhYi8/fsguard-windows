@echo off
setlocal
net session >nul 2>&1
if %errorlevel% neq 0 (
  echo [FsGuard] Requesting administrator privileges...
  powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "Start-Process -FilePath '%~f0' -ArgumentList '%*' -Verb RunAs"
  exit /b %errorlevel%
)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0uninstall.ps1" %*
set "RC=%ERRORLEVEL%"
echo %CMDCMDLINE% | findstr /i "/c" >nul
if %errorlevel% equ 0 (
  echo.
  pause
)
exit /b %RC%
