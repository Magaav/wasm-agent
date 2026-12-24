@echo off
setlocal
if "%~1"=="" goto tui
if /I "%~1"=="chat" if "%~2"=="" goto tui
if /I "%~1"=="setup" if /I not "%~2"=="fonts" if /I not "%~2"=="terminal" goto managed
if /I "%~1"=="doctor" if /I not "%~2"=="terminal" goto managed
if /I "%~1"=="ui" goto managed
if /I "%~1"=="connect" goto managed
if /I "%~1"=="disconnect" goto managed
"%~dp0..\wa.exe" %*
exit /b %ERRORLEVEL%
:tui
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0..\scripts\first-run.ps1" tui
exit /b %ERRORLEVEL%
:managed
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0..\scripts\first-run.ps1" %*
exit /b %ERRORLEVEL%
