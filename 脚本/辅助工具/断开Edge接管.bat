@echo off
chcp 65001 >nul
setlocal DisableDelayedExpansion
cd /d "%~dp0.." || exit /b 1
title 砺儒云课堂 - 断开 Edge 接管
echo 请先停止任务。本操作只断开接管，不关闭 Edge 或删除浏览器资料。
set "PY=%CD%\runtime\python\python.exe"
if not exist "%PY%" set "PY=python"
"%PY%" -X utf8 "%CD%\edge_attach.py" --disconnect
set "RESULT=%errorlevel%"
pause
exit /b %RESULT%
