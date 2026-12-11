@echo off
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0analyze-log.ps1" %*
pause

