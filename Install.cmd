@echo off
setlocal
set "GPTBUBBLE_PWSH=C:\Program Files\PowerShell\7\pwsh.exe"
if not exist "%GPTBUBBLE_PWSH%" (
  echo PowerShell 7 is required. Install it, then run this file again.
  echo Run in a terminal: winget install --id Microsoft.PowerShell --exact
  echo Download: https://aka.ms/powershell-release?tag=stable
  pause
  exit /b 1
)
"%GPTBUBBLE_PWSH%" -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0Setup-GPTBubble.ps1"
set "GPTBUBBLE_RESULT=%ERRORLEVEL%"
pause
exit /b %GPTBUBBLE_RESULT%
