@echo off
chcp 65001 >nul
rem Encoding: UTF-8 (code page 65001)
rem ============================================================
rem  Helium portable self-updater (loader)
rem  A thin batch entry that delegates everything to update.ps1
rem  (Windows PowerShell 5.1, built into Windows 10/11).
rem
rem  Usage:
rem    update.cmd [--check-only] [https://github.com/owner/repo]
rem    update.cmd owner/repo
rem  Options:
rem    --check-only  only query the latest release, no download/no change
rem  Set HUP_NO_PAUSE=1 for unattended/automated invocation.
rem
rem  Self-update contract: cmd.exe reads a running batch file line by line
rem  at saved byte offsets, so overwriting this file while it runs makes cmd
rem  execute garbage. update.ps1 therefore never touches update.cmd while
rem  this loader runs; it leaves update.cmd.new instead. The parenthesized
rem  block at the very end is parsed in one go before it runs: it moves
rem  update.cmd.new over this file, pauses, and leaves with exit /b without
rem  reading another line. Keep every statement after :finish inside it.
rem  Installed copies only take a newer updater when $UPDATER_REVISION in
rem  update.ps1 grows, so bump it whenever this file or update.ps1 changes.
rem ============================================================
setlocal EnableExtensions
set "PS_EXE=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if not exist "%PS_EXE%" set "PS_EXE=powershell.exe"

set "HUP_SCRIPT_DIR=%~dp0"
rem Tells update.ps1 which loader is running, so it stages update.cmd.new.
set "HUP_CMD_SELF=%~f0"
set "HUP_CMD_ARGS=%*"
set "HUP_ENGINE=%~dp0update.ps1"
if not exist "%HUP_ENGINE%" (
  echo [error] update.ps1 未找到，请确认便携目录包含 update.cmd 和 update.ps1。 1>&2
  set "HUP_EXIT_CODE=6"
  goto :finish
)

set "ARGS=%*"
if /i "%ARGS%"=="--check-only" set "ARGS=-CheckOnly"
"%PS_EXE%" -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%HUP_ENGINE%" %ARGS%
set "HUP_EXIT_CODE=%ERRORLEVEL%"

:finish
rem Apply a pending update.cmd.new, then pause (unless HUP_NO_PAUSE=1) so
rem double-click users can read the result, then return the updater exit
rem code without terminating the caller's cmd.exe.
(
  if exist "%~dp0update.cmd.new" (
    move /y "%~dp0update.cmd.new" "%~f0" >nul 2>&1
    if errorlevel 1 (
      echo [!] update.cmd.new 替换失败，请手动把它改名为 update.cmd。 1>&2
    ) else (
      echo [更新器] update.cmd 已更新为新版本。
    )
  )
  if /i not "%HUP_NO_PAUSE%"=="1" pause
  exit /b %HUP_EXIT_CODE%
)
