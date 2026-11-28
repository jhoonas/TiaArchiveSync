@echo off
rem Removes the scheduled task. Nothing else is deleted.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Install-Task.ps1" -Remove
