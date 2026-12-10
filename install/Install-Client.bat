@echo off
setlocal EnableExtensions
cd /d "%~dp0"

net session >nul 2>&1
if not "%errorlevel%"=="0" (
    echo Requesting administrator rights...
    powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
    exit /b
)

echo ============================================
echo  RustDesk + Tailscale: CLIENT setup
echo  PC: %COMPUTERNAME%
echo ============================================
echo.

powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Install-RemoteStack.ps1" -Mode Client -ConfigPath "%~dp0config.ps1" %*

echo.
echo Finished. Press any key to close.
pause >nul
