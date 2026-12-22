@echo off
chcp 65001 >nul
title Gemini Harness
cd /d "%~dp0"
powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Minimized -File "%~dp0server.ps1"
if errorlevel 1 pause
