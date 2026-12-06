@echo off
chcp 65001 >nul
title T&T Mobile Bridge PC (127.0.0.1:47890)
cd /d "%~dp0"
echo ========================================================================
echo   T^&T MOBILE - BRIDGE PC SERVICE (Android Flash / FOTA / Odin / ADB)
echo ========================================================================
echo.
echo Dang khoi dong dich vu ket noi Web T^&T Mobile tai http://127.0.0.1:47890 ...
echo (Giu cua so nay mo hoac thu nho xuong thanh taskbar trong luc su dung)
echo.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0TT-Mobile-Bridge.ps1"
if errorlevel 1 (
  echo.
  echo [LOI] Bridge PC bi dung dot ngot. Xem thong bao o tren.
  pause
)
