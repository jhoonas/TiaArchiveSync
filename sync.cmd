@echo off
rem Runs TiaArchiveSync once in this window. Options: -List, -Backfill, -Reexport, -Project <name>, -BatchSize <n>
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0TiaArchiveSync.ps1" %*
