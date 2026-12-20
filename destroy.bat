@echo off
setlocal
where pwsh.exe >nul 2>&1 && (set "PS_EXE=pwsh.exe") || (set "PS_EXE=powershell.exe")
%PS_EXE% -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\lifecycle.ps1" -Action destroy
exit /b %ERRORLEVEL%
