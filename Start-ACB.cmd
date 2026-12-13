@echo off
setlocal
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Start-ACB.ps1" %*
set "RC=%ERRORLEVEL%"
echo %CMDCMDLINE% | findstr /i /l /c:"%~f0" >nul
if not errorlevel 1 pause
exit /b %RC%
