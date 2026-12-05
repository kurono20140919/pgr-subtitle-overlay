@echo off
rem game_subtitle_overlay - double-click to start
rem v77: asks once for administrator rights. The game runs as administrator, and Windows lets only programs with
rem the same rights see the mouse clicks in it (the small turning mark after a click needs them).
rem "No" in that window: starts as before, without administrator rights (everything works but the click mark).
if /i "%~1"=="elevated" goto run
fltmc >nul 2>&1
if not errorlevel 1 goto run
powershell -NoProfile -Command "try { Start-Process -FilePath '%~f0' -ArgumentList 'elevated' -Verb RunAs -ErrorAction Stop; exit 0 } catch { exit 1 }"
if not errorlevel 1 exit /b
:run
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0overlay.ps1"
if errorlevel 1 pause
