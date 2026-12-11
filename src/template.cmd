@echo off
setlocal DisableDelayedExpansion
chcp 65001 >nul
set "ENSKO_R8_SELF=%~f0"
set "ENSKO_R8_ACTION="
set "ENSKO_R8_OFFLINE="
set "ENSKO_R8_LATEST_URL="
set "ENSKO_R8_GAME="
set "ENSKO_R8_MANIFEST="
set "ENSKO_R8_TEST="
set "ENSKO_R8_NO_ELEVATION="
set "ENSKO_R8_EXPORT="
set "ENS_KO_NO_PAUSE="
rem License and source: run this CMD with -ExportSource "C:\folder".
:R8_ARGS
if "%~1"=="" goto R8_RUN
if /i "%~1"=="-Install" goto R8_INSTALL
if /i "%~1"=="-Restore" goto R8_RESTORE
if /i "%~1"=="-Locate" goto R8_LOCATE
if /i "%~1"=="-Offline" goto R8_OFFLINE
if /i "%~1"=="-NoPause" goto R8_NOPAUSE
if /i "%~1"=="-NoElevation" goto R8_NOELEVATION
if /i "%~1"=="-TestOnly" goto R8_TEST
if /i "%~1"=="-GameDirectory" goto R8_GAME
if /i "%~1"=="-SteamManifestPath" goto R8_MANIFEST
if /i "%~1"=="-LatestUrl" goto R8_LATEST_URL
if /i "%~1"=="-ExportSource" goto R8_EXPORT
echo Unsupported option: %~1
exit /b 2
:R8_INSTALL
set "ENSKO_R8_ACTION=Install"
shift
goto R8_ARGS
:R8_RESTORE
set "ENSKO_R8_ACTION=Restore"
shift
goto R8_ARGS
:R8_LOCATE
set "ENSKO_R8_ACTION=Locate"
shift
goto R8_ARGS
:R8_OFFLINE
set "ENSKO_R8_OFFLINE=1"
shift
goto R8_ARGS
:R8_NOPAUSE
set "ENS_KO_NO_PAUSE=1"
shift
goto R8_ARGS
:R8_NOELEVATION
set "ENSKO_R8_NO_ELEVATION=1"
shift
goto R8_ARGS
:R8_TEST
set "ENSKO_R8_TEST=1"
shift
goto R8_ARGS
:R8_GAME
if "%~2"=="" goto R8_MISSING
set "ENSKO_R8_GAME=%~2"
shift
shift
goto R8_ARGS
:R8_MANIFEST
if "%~2"=="" goto R8_MISSING
set "ENSKO_R8_MANIFEST=%~2"
shift
shift
goto R8_ARGS
:R8_LATEST_URL
if "%~2"=="" goto R8_MISSING
set "ENSKO_R8_LATEST_URL=%~2"
shift
shift
goto R8_ARGS
:R8_EXPORT
if "%~2"=="" goto R8_MISSING
set "ENSKO_R8_ACTION=Export"
set "ENSKO_R8_EXPORT=%~2"
shift
shift
goto R8_ARGS
:R8_MISSING
echo A required path or URL argument is missing.
exit /b 2
:R8_RUN
set "ENSKO_PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if exist "%SystemRoot%\Sysnative\WindowsPowerShell\v1.0\powershell.exe" set "ENSKO_PS=%SystemRoot%\Sysnative\WindowsPowerShell\v1.0\powershell.exe"
"%ENSKO_PS%" -NoProfile -ExecutionPolicy Bypass -Command "& ([ScriptBlock]::Create([Text.Encoding]::Unicode.GetString([Convert]::FromBase64String('__INLINE_PS_B64__')))); exit $LASTEXITCODE"
set "ENSKO_R8_RESULT=%ERRORLEVEL%"
if "%ENS_KO_NO_PAUSE%"=="1" goto R8_EXIT
if /i "%ENSKO_R8_ACTION%"=="Locate" goto R8_EXIT
echo.
pause
:R8_EXIT
exit /b %ENSKO_R8_RESULT%
:R8_BOOTSTRAP_BEGIN
__BOOTSTRAP_B64__
:R8_BOOTSTRAP_END
:R8_PAYLOAD_BEGIN
__PAYLOAD_B64__
:R8_PAYLOAD_END
