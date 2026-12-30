@echo off
chcp 65001 >nul
setlocal DisableDelayedExpansion
cd /d "%~dp0..\.." || exit /b 1
echo 请在 Edge 中确认本人发起的调试连接。
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%CD%\auto_course.ps1" -AttachEdge
set RESULT=%ERRORLEVEL%
if "%RESULT%"=="0" echo 已接管。首次使用或换课，请在控制台点「重新识别」。
pause
exit /b %RESULT%
