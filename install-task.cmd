@echo off
rem Creates the scheduled task that runs TiaArchiveSync every 10 minutes (no window).
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Install-Task.ps1" %*
