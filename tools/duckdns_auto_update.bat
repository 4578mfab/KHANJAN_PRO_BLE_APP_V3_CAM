@echo off
setlocal EnableExtensions

set "CURL=C:\curl\curl.exe"
set "REPO=4578mfab/KHANJAN_PRO_BLE_APP_V2_TEST"
set "WORKFLOW=duckdns-update.yml"
set "TEMP_JSON=%TEMP%\khanjan_duckdns_dispatch.json"
set "STATUS_FILE=%TEMP%\khanjan_http_status.txt"
set "RESPONSE_FILE=%TEMP%\khanjan_github_response.txt"

if not exist "%CURL%" (
  echo ERROR: curl not found at C:\curl\curl.exe
  exit /b 1
)

if "%KHANJAN_GITHUB_TOKEN%"=="" (
  echo ERROR: KHANJAN_GITHUB_TOKEN is not set.
  echo Add it as a Windows user environment variable.
  exit /b 1
)

echo Reading current public IPv4...
set "HOME_IP="
for /f "usebackq delims=" %%I in (`"%CURL%" -4 -fsS --connect-timeout 10 --max-time 20 https://api.ipify.org`) do set "HOME_IP=%%I"

if "%HOME_IP%"=="" (
  echo ERROR: Could not read the public IPv4 address.
  exit /b 1
)

echo {"ref":"main","inputs":{"home_ip":"%HOME_IP%"}}>"%TEMP_JSON%"
echo Current public IPv4: %HOME_IP%
echo Sending update request to GitHub...

"%CURL%" -4 -sS --connect-timeout 15 --max-time 30 -o "%RESPONSE_FILE%" -w "%%{http_code}" -X POST ^
  -H "Accept: application/vnd.github+json" ^
  -H "Authorization: Bearer %KHANJAN_GITHUB_TOKEN%" ^
  -H "X-GitHub-Api-Version: 2022-11-28" ^
  -H "Content-Type: application/json" ^
  "https://api.github.com/repos/%REPO%/actions/workflows/%WORKFLOW%/dispatches" ^
  --data-binary "@%TEMP_JSON%" > "%STATUS_FILE%"
set "CURL_RESULT=%ERRORLEVEL%"

if not "%CURL_RESULT%"=="0" (
  echo ERROR: Could not contact GitHub.
  type "%RESPONSE_FILE%"
  del "%TEMP_JSON%" >nul 2>&1
  exit /b 1
)

set /p "HTTP_CODE="<"%STATUS_FILE%"
if not "%HTTP_CODE%"=="204" (
  echo ERROR: GitHub did not accept the request. HTTP %HTTP_CODE%
  type "%RESPONSE_FILE%"
  del "%TEMP_JSON%" >nul 2>&1
  exit /b 1
)

echo SUCCESS: GitHub accepted the request.
echo The remote workflow will now update DuckDNS.
del "%TEMP_JSON%" >nul 2>&1
exit /b 0
