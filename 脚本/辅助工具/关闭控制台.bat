@echo off
chcp 65001 >nul
setlocal DisableDelayedExpansion
cd /d "%~dp0.." || exit /b 1
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%CD%\管理进程.ps1" -Action close
set RESULT=%ERRORLEVEL%
REM Owned adapters exit when their parent console exits.
pause
exit /b %RESULT%
