@echo off
title VOLT
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "try { Get-ChildItem -LiteralPath '%~dp0' -File | Unblock-File } catch {}"
powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File "%~dp0VOLT.ps1"
if errorlevel 1 pause
