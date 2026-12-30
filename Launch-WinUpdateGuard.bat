@echo off
rem WinUpdateGuard launcher v1.1.0 - asks for administrator rights and opens WinUpdateGuard.ps1
setlocal EnableExtensions DisableDelayedExpansion
title WinUpdateGuard

set "PS_EXE=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
set "WUG_BAT=%~f0"
set "WUG_SCRIPT=%~dp0WinUpdateGuard.ps1"

if not exist "%WUG_SCRIPT%" (
    echo [ERROR] WinUpdateGuard.ps1 must be in the same folder as this file.
    pause
    exit /b 1
)

rem Administrator check by universal SID, so it works in any Windows language
"%SystemRoot%\System32\whoami.exe" /groups 2>nul | "%SystemRoot%\System32\findstr.exe" /c:"S-1-16-12288" /c:"S-1-16-16384" >nul
if errorlevel 1 (
    if /i "%~1"=="ELEVATED" (
        echo [ERROR] Administrator rights were not granted.
        pause
        exit /b 1
    )
    echo Requesting administrator rights...
    "%PS_EXE%" -NoProfile -ExecutionPolicy Bypass -Command "$q=[char]34; try { Start-Process -FilePath $env:ComSpec -ArgumentList ('/c ' + $q + $q + $env:WUG_BAT + $q + ' ELEVATED' + $q) -Verb RunAs -ErrorAction Stop } catch { exit 1 }"
    if errorlevel 1 (
        echo [ERROR] WinUpdateGuard needs administrator rights and they were not granted.
        pause
    )
    exit /b
)

"%PS_EXE%" -NoProfile -ExecutionPolicy Bypass -File "%WUG_SCRIPT%"
if errorlevel 1 (
    echo.
    echo WinUpdateGuard closed with an error. The message is shown above.
    pause
)
exit /b
