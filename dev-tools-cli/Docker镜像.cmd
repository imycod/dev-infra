@echo off
setlocal
chcp 65001 >nul
title Docker 镜像构建 / 导出
cd /d "%~dp0"
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0docker-image.ps1"
if errorlevel 1 (
  echo.
  echo 操作未完成。
  pause
)
endlocal
