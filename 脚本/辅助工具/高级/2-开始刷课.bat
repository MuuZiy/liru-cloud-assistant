@echo off
chcp 65001 >nul
setlocal DisableDelayedExpansion
cd /d "%~dp0..\.." || exit /b 1
if not exist "auto_course.ps1" exit /b 1
if not exist "课程结构.json" (
    echo 请先打开控制台，接管 Edge 后点「重新识别」。
    pause
    exit /b 2
)
echo 从当前讲直到结束。换课请先重新识别。
choice /c YN /n /m "Start? [Y/N] "
if not "%ERRORLEVEL%"=="1" exit /b 0
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%CD%\auto_course.ps1"
set RESULT=%ERRORLEVEL%
pause
exit /b %RESULT%
