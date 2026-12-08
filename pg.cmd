@echo off
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\pg.ps1" %*
exit /b %ERRORLEVEL%
