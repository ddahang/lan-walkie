@echo off
chcp 65001 >nul
cd /d "%~dp0"
if "%~1"=="" (
  echo 启动局域网对讲机基站...
  echo 口令将在窗口内显示（不传参则随机生成）
  node server.js
) else (
  echo 启动局域网对讲机基站，口令: %~1
  node server.js %~1
)
pause
