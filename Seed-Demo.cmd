@echo off
setlocal

set "SCRIPT_DIR=%~dp0"
set "GIT_BASH="

if exist "%ProgramFiles%\Git\bin\bash.exe" set "GIT_BASH=%ProgramFiles%\Git\bin\bash.exe"
if not defined GIT_BASH if exist "%ProgramFiles(x86)%\Git\bin\bash.exe" set "GIT_BASH=%ProgramFiles(x86)%\Git\bin\bash.exe"
if not defined GIT_BASH if exist "%LocalAppData%\Programs\Git\bin\bash.exe" set "GIT_BASH=%LocalAppData%\Programs\Git\bin\bash.exe"

if not defined GIT_BASH (
  echo No se encontro Git Bash. Instala Git para Windows y vuelve a intentarlo.
  echo Tambien puedes ejecutar manualmente:
  echo   "C:\Program Files\Git\bin\bash.exe" "%SCRIPT_DIR%Seed-Demo.sh"
  exit /b 1
)

"%GIT_BASH%" "%SCRIPT_DIR%Seed-Demo.sh" %*
exit /b %ERRORLEVEL%
