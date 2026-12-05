@echo off
rem The Spotify Contract: download the latest auction house prices from the Reprise site.
rem Double-click this, then type /reload in game.
cd /d "%~dp0"
curl.exe -fsS --max-time 60 -o WebData.lua.new https://reprise.wubcord.app/api/addon.lua || goto fail
findstr /x /c:"]] }" WebData.lua.new >nul || goto fail
move /y WebData.lua.new WebData.lua >nul
echo Prices updated. Type /reload in game to load them.
timeout /t 5 >nul
exit /b 0
:fail
del WebData.lua.new 2>nul
echo Could not download the prices. Your old prices are kept. Try again later.
pause
exit /b 1
