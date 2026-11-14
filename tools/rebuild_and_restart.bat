@echo off
:: MimicXI: stop the map server + website, rebuild xi_map, start both again.
:: Double-click this file. See rebuild_and_restart.ps1 for what it does.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0rebuild_and_restart.ps1"
echo.
echo Finished - this window closes in 60 seconds.
timeout /t 60 >nul
