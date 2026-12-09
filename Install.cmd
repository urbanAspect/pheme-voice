@echo off
rem Double-click to set up Pheme (mic/speakers forwarded to a Linux server over SSH)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0pheme.ps1" install
