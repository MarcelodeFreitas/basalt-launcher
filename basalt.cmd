@echo off
setlocal
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0basalt.ps1" %*
exit /b %errorlevel%
