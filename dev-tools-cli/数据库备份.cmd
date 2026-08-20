@echo off
setlocal
chcp 65001 >nul
title 数据库备份 / 清空
cd /d "%~dp0"
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0db-backup.ps1"
if errorlevel 1 (
  echo.
  echo 操作未完成。
)
endlocal
