#!/bin/sh
# The Spotify Contract: download the latest auction house prices from the Reprise site.
# Mac: double-click this file. Linux: run  sh update-prices.command   Then type /reload in game.
cd "$(dirname "$0")" || exit 1
if curl -fsS --max-time 60 -o WebData.lua.new https://reprise.wubcord.app/api/addon.lua && tail -n1 WebData.lua.new | grep -qx ']] }'; then
  mv -f WebData.lua.new WebData.lua && echo "Prices updated. Type /reload in game to load them."
else
  rm -f WebData.lua.new; echo "Could not download the prices. Your old prices are kept. Try again later."; exit 1
fi
