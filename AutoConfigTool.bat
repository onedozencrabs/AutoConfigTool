@echo off
fsutil dirty query %systemdrive% >nul 2>&1
if %errorlevel% neq 0 (
    echo This script must be run as Administrator.
    echo Right-click the file and choose "Run as administrator".
    pause
    exit /b 1
)

rem Install to C:\PCR\Scripts and run from there, so the log, task state and
rem any self-updates stay on this PC instead of wherever the .bat was launched.
set "ACT_DIR=C:\PCR\Scripts"
if not exist "%ACT_DIR%" mkdir "%ACT_DIR%"
if /i not "%~dp0"=="%ACT_DIR%\" (
    copy /y "%~dp0AutoConfigTool.ps1" "%ACT_DIR%\AutoConfigTool.ps1" >nul || (
        echo Couldn't copy AutoConfigTool.ps1 to %ACT_DIR%.
        pause
        exit /b 1
    )
    copy /y "%~dp0AutoConfigTool.bat" "%ACT_DIR%\AutoConfigTool.bat" >nul
    rem Bring along the task defaults file AutoConfigTool.ini kept next to the .bat
    if exist "%~dp0AutoConfigTool.ini" copy /y "%~dp0AutoConfigTool.ini" "%ACT_DIR%\AutoConfigTool.ini" >nul
)

rem With switches (e.g. /Install:All) run without the window, in this console.
rem AutoConfigTool.ps1 /? lists the switches.
if "%~1"=="" goto gui
pushd "%ACT_DIR%"
powershell -NoProfile -ExecutionPolicy Bypass -File "%ACT_DIR%\AutoConfigTool.ps1" %*
set "ACT_EXIT=%errorlevel%"
popd
exit /b %ACT_EXIT%

:gui
echo Starting up....
powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-Process powershell -Verb RunAs -WorkingDirectory '%ACT_DIR%' -ArgumentList '-NoProfile -ExecutionPolicy Bypass -File \"%ACT_DIR%\AutoConfigTool.ps1\"'"
