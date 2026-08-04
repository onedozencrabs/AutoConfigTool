@echo off
fsutil dirty query %systemdrive% >nul 2>&1
if %errorlevel% neq 0 (
    echo This script must be run as Administrator.
    echo Right-click the file and choose "Run as administrator".
    pause
    exit /b 1
)
if not exist "C:\PCR" mkdir "C:\PCR"
if not exist "C:\PCR\Scripts" mkdir "C:\PCR\Scripts"
xcopy "%~dp0AutoConfigTool.*" C:\PCR\Scripts /e /i /y

echo Starting up....
powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-Process powershell -Verb RunAs -ArgumentList '-NoProfile -ExecutionPolicy Bypass -File \"%~dp0AutoConfigTool.ps1\"'"