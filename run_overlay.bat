@echo off
rem game_subtitle_overlay - double-click to start
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0overlay.ps1"
if errorlevel 1 pause
