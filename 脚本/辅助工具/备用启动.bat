@echo off
setlocal DisableDelayedExpansion
chcp 65001 >nul
cd /d "%~dp0.." || exit /b 1
if not exist "webui.py" (
    echo 找不到 webui.py，请完整解压到新文件夹。
    pause
    exit /b 1
)
set "PY=runtime\python\pythonw.exe"
if not exist "%PY%" (
    where pythonw.exe >nul 2>nul
    if errorlevel 1 (
        echo 请安装 Python，或重新解压 Windows 包。
        pause
        exit /b 1
    )
    set "PY=pythonw.exe"
)
start "" "%PY%" -B -E -s -X utf8 "%CD%\webui.py"
exit /b %errorlevel%
