@echo off
setlocal EnableExtensions
cd /d "%~dp0"

rem ---------------------------------------------------------------
rem  Imports BaGG-CodeSigning.cer into trusted stores on this PC.
rem  Needed so Windows does not show "Unknown publisher".
rem  Run as administrator.
rem ---------------------------------------------------------------

net session >nul 2>&1
if not "%errorlevel%"=="0" (
    echo Requesting administrator rights...
    powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
    exit /b
)

if not exist "%~dp0BaGG-CodeSigning.cer" (
    echo Nuzhen fayl BaGG-CodeSigning.cer ryadom s etim bat.
    pause
    exit /b 1
)

certutil -addstore -f Root "%~dp0BaGG-CodeSigning.cer"
certutil -addstore -f TrustedPublisher "%~dp0BaGG-CodeSigning.cer"

echo.
echo Gotovo. Teper podpis schitaetsya doverennoy.
pause >nul
