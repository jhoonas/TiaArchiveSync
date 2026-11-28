@echo off
rem Copies the current TiaPortalExport build for TiaArchiveSync (see Update-Exporter.ps1).
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0Update-Exporter.ps1" %*
