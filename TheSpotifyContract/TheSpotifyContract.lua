--[[
  The Spotify Contract
  Guild price checks for World of Warcraft Forever.

  Author:   Jeff Wilton (ThatJeffGuy on GitHub)
  In game:  Joe Roegan, Horde
  Project:  https://github.com/ThatJeffGuy/The-Spotify-Contract-Mod
  Version:  2.4.4
  License:  MIT
]]

local ADDON, ns = ...
ns = ns or {}
local TRIGGER = "?"
-- Price data goes out on several prefixes at once ("lanes"). If the game throttles per prefix this multiplies
-- the speed; the moment it reports a throttle we drop a lane and resend the refused message. 3 lanes of
-- ~240 bytes/s stays under the 800 bytes/s that ChatThrottleLib treats as safe.
local LANES = { "TSC2", "TSC2b", "TSC2c" }
local LANE_OK = { TSC2 = 1, TSC2b = 2, TSC2c = 3 }
local lanes = #LANES
local CHUNK = 240
local SEND_INTERVAL = 1.0
local ALLIANCE_WORD = "ally"  -- "?ally [item]" asks for Alliance prices; another word here works next to ally (lowercase letters only)
local HOUSES = { "H", "N" }
local NEUTRAL_ZONES = { [1434] = true, [1446] = true, [1452] = true }

local db
local me, meShort
local sentMessages = {}
local pendingAnswers = {}
local sending
local queue = {}
local peers = {}
local online
local incoming = {}
local guildSentAt = {}
local stats = { sent = 0, sentBytes = 0, recv = 0, recvBytes = 0, ignored = 0, throttled = 0, failed = 0, laneRecv = { 0, 0, 0 } }
local missed = false
local askedOnce = false
local pendingWeb

local B36 = "0123456789abcdefghijklmnopqrstuvwxyz"
local function b36(n)
	n = math.floor(tonumber(n) or 0)
	if n <= 0 then return "0" end
	local s = ""
	while n > 0 do
		local d = n % 36
		s = B36:sub(d + 1, d + 1) .. s
		n = math.floor(n / 36)
	end
	return s
end
local function unb36(s) return tonumber(s or "", 36) end

-- Packed numbers for price data: printable characters except "|", split into 46 "more digits follow"
-- and 46 "last digit" characters, so numbers need no separators (about half the size of base-36 + commas).
local VB, VC, VF, VD = 46, {}, {}, {}
do
	local k = 0
	for c = 33, 126 do
		if c ~= 124 and k < 2 * VB then
			if k < VB then VC[k] = string.char(c) else VF[k - VB] = string.char(c) end
			VD[c] = { k % VB, k >= VB }
			k = k + 1
		end
	end
end
local function vput(out, n)
	n = math.floor(math.max(0, tonumber(n) or 0))
	while n >= VB do
		out[#out + 1] = VC[n % VB]
		n = math.floor(n / VB)
	end
	out[#out + 1] = VF[n]
end
local function vread(s)
	local nums, v, mul = {}, 0, 1
	for i = 1, #s do
		local d = VD[s:byte(i)]
		if not d then return nums end
		v, mul = v + d[1] * mul, mul * VB
		if d[2] then nums[#nums + 1], v, mul = v, 0, 1 end
	end
	return nums
end

local function fullName(name)
	return (tostring(name):gsub("%-", " "))
end

local function chatName(name)
	return (tostring(name):gsub(" ", "-"))
end

local function isMe(name)
	return name == me or name == meShort
end

local function ago(t)
	local d = math.max(0, time() - t)
	if d < 3600 then return ("%dm ago"):format(math.floor(d / 60)) end
	if d < 86400 then return ("%dh ago"):format(math.floor(d / 3600)) end
	return ("%dd ago"):format(math.floor(d / 86400))
end

local function hash(s)
	local h = 5381
	for i = 1, #s do h = (h * 33 + s:byte(i)) % 4294967296 end
	return b36(h)
end

-- toGuild: answer in guild chat (db.replyInGuild) instead of whispering the asker.
-- The game refuses addon posts to guild chat while the guild is linked to Discord, and only says so through
-- ADDON_ACTION_BLOCKED: then the answer is whispered, and later ones too until the option is ticked again.
local guildPosts = {}
local function whisper(msg, player, toGuild)
	toGuild = toGuild and not ns.db.guildBlocked
	local channel = toGuild and "GUILD" or "WHISPER"

	sentMessages[msg] = true
	sentMessages[(msg:gsub("||", "|"))] = true

	if toGuild then
		local post = { msg, player }
		guildPosts[post] = true
		C_Timer.After(2, function() guildPosts[post] = nil end)
		-- not through ChatThrottleLib: a queued send could be blamed on another addon
		local send = C_ChatInfo.SendChatMessage or SendChatMessage
		send(msg, channel)
	elseif ChatThrottleLib then
		ChatThrottleLib:SendChatMessage("ALERT", "TheSpotifyContract", msg, channel, nil, player)
	else
		(C_ChatInfo.SendChatMessage or SendChatMessage)(msg, channel, nil, player)
	end
end

local function onBlocked(addon)
	if addon ~= ADDON or not next(guildPosts) then return end
	ns.db.guildBlocked = true
	local posts = guildPosts
	guildPosts = {}
	for post in pairs(posts) do whisper(post[1], post[2]) end
	print("|cff33ff99The Spotify Contract|r: the game doesn't let addons post in your guild's chat (it does this when the guild is linked to Discord). Answers are whispered instead.")
end

-- Dev monitor: with db.showAddonMsgs on, every addon message we send or receive is printed.
local function devShow(dir, lane, who, msg)
	if not (ns.db and ns.db.showAddonMsgs) then return end
	if #msg > 120 then msg = msg:sub(1, 120) .. "..." end
	DEFAULT_CHAT_FRAME:AddMessage(("|cff33ff99TSC|r %s %s %s: %s"):format(dir, LANES[lane or 1], who, (msg:gsub("|", "||"))))
end

-- Returns "ok", "throttled" (the game refused it: resend later) or nil when not in a guild.
local function addonSend(msg, prio, target, lane)
	if not IsInGuild() then return end
	local prefix = LANES[lane or 1]
	local channel, dest = "GUILD", nil
	if target then channel, dest = "WHISPER", chatName(target) end
	if ChatThrottleLib then
		ChatThrottleLib:SendAddonMessage(prio or "BULK", prefix, msg, channel, dest)
	else
		local r = C_ChatInfo.SendAddonMessage(prefix, msg, channel, dest)
		local E = Enum and Enum.SendAddonMessageResult
		if r == false or (type(r) == "number" and r ~= (E and E.Success or 0)) then
			if r == false or (E and (r == E.AddonMessageThrottle or r == E.ChannelThrottle)) then return "throttled" end
			stats.failed = stats.failed + 1
		end
	end
	stats.sent, stats.sentBytes = stats.sent + 1, stats.sentBytes + #msg
	devShow("|cffffcc00out|r", lane, target or "guild", msg)
	return "ok"
end

local function hasAuctioneer()
	return AucAdvanced and AucAdvanced.API and AucAdvanced.Scan and AucAdvanced.Const
end

local function factionName()
	return (UnitFactionGroup and UnitFactionGroup("player")) or "Faction"
end

local function houseName(h)
	return h == "N" and "Neutral" or factionName()
end

local function currentHouse()
	local R = AucAdvanced and AucAdvanced.Resources
	if R and R.IsNeutralZone ~= nil then return R.IsNeutralZone and "N" or "H" end
	if not (C_Map and C_Map.GetBestMapForUnit and C_Map.GetMapInfo) then return nil end
	local id = C_Map.GetBestMapForUnit("player")
	while id do
		if NEUTRAL_ZONES[id] then return "N" end
		local info = C_Map.GetMapInfo(id)
		if not info then break end
		if info.mapType and info.mapType <= 3 then return "H" end
		id = info.parentMapID
	end
	return id and "H" or nil
end

local function inCombat()
	return (InCombatLockdown and InCombatLockdown()) or (UnitAffectingCombat and UnitAffectingCombat("player"))
end

local function inInstance()
	local inside = IsInInstance and IsInInstance()
	return inside and true or false
end

local function eligible()
	return not inCombat() and not inInstance()
end

local function peerEligible(name)
	local p = peers[name]
	if not (p and p.ok) then return false end
	if online and not online[name] then return false end
	return true
end

local function anyPeerEligible()
	for name in pairs(peers) do
		if peerEligible(name) then return true end
	end
	return false
end

local function anyPeerCalm()
	for name, p in pairs(peers) do
		if not p.fight and (not online or online[name]) then return true end
	end
	return false
end

local function refreshRoster()
	if not (IsInGuild() and GetNumGuildMembers and GetGuildRosterInfo) then return end
	local n = GetNumGuildMembers()
	if not n or n == 0 then return end
	local set = {}
	for i = 1, n do
		local name, _, _, _, _, _, _, _, isOnline = GetGuildRosterInfo(i)
		if name and isOnline then set[fullName(name)] = true end
	end
	online = set
end

local categoryOf = {}
local function category(id)
	local c = categoryOf[id]
	if c == nil then
		local info = (C_Item and C_Item.GetItemInfoInstant) or GetItemInfoInstant
		local classID, subID
		if info then classID, subID = select(6, info(id)) end
		c = (classID and subID) and (classID .. ":" .. subID) or false
		categoryOf[id] = c
	end
	return c or nil
end

local function newHouse()
	return { items = {}, scans = {}, hist = {}, newest = 0, lastSent = 0 }
end

local HIST_DAYS = 3   -- days in the "3-day avg" and in each synced entry (wire format: keep at 3)
local KEEP_DAYS = 30  -- days of history kept in SavedVariables
local function dayKey(t) return date("%Y%m%d", t) end

-- An item's history is one string, "20261230=<price>,<time>[m];" per day (m: a median, not a lowest price).
-- A table per day took ten times the memory.
local function packDay(d, v, t, isMed) return ("%s=%.0f,%.0f%s;"):format(d, v, t, isMed and "m" or "") end

local function dayPrice(days, d)
	local v, t, m = days:match(d .. "=(%d+),(%d+)(m?);")
	return tonumber(v), tonumber(t), m == "m"
end

local function recordDay(house, id, t, low, med)
	local v = (med and med > 0) and med or low
	if not v or v <= 0 then return end
	local days, d = house.hist[id] or "", dayKey(t)
	local curV, curT, curMed = dayPrice(days, d)
	local isMed = med ~= nil and med > 0
	if not curV then
		house.hist[id] = days .. packDay(d, v, t, isMed)
	elseif (isMed and not curMed) or (isMed == curMed and t >= curT) then
		house.hist[id] = days:gsub(d .. "=[^;]*;", packDay(d, v, t, isMed), 1)
	end
end

local function average3(house, id)
	local days = house.hist[id]
	if not days then return nil end
	local sum, n = 0, 0
	for i = 0, HIST_DAYS - 1 do
		local v = dayPrice(days, dayKey(time() - i * 86400))
		if v then sum, n = sum + v, n + 1 end
	end
	return n > 0 and sum / n or nil
end

local function packHistory(house)  -- up to 2.3.0 every day was a table
	for id, days in pairs(house.hist) do
		if type(days) == "table" then
			local out = {}
			for d, e in pairs(days) do out[#out + 1] = packDay(d, e.v, e.t or 0, e.m) end
			house.hist[id] = table.concat(out)
		end
	end
end

local function pruneHistory(house)
	local drop = {}
	setmetatable(drop, { __index = function() return "" end })
	for i = 0, KEEP_DAYS - 1 do drop[dayKey(time() - i * 86400)] = false end  -- false: gsub leaves it as it is
	for id, days in pairs(house.hist) do
		local kept = days:gsub("(%d+)=[^;]*;", drop)
		house.hist[id] = kept ~= "" and kept or nil
	end
end

local function initDB()
	TheSpotifyContractDB = TheSpotifyContractDB or {}
	db = TheSpotifyContractDB
	db.houses = db.houses or {}
	for _, h in ipairs(HOUSES) do
		local house = db.houses[h] or newHouse()
		db.houses[h] = house
		house.hist = house.hist or {}
		house.scans.web = nil
		packHistory(house)
		pruneHistory(house)
	end
	db.syncedUntil = db.syncedUntil or 0
	if db.dmQueries == nil then db.dmQueries = false end
	if db.guildQueries == nil then db.guildQueries = true end
	if db.replyInGuild == nil then db.replyInGuild = false end
	if db.showAddonMsgs == nil then db.showAddonMsgs = false end
	db.eggs = db.eggs or { { name = "Joe Roegan", reply = "Priceless" } }
	ns.db = db
end

local function newestAll()
	local n = 0
	for _, h in ipairs(HOUSES) do if db.houses[h].newest > n then n = db.houses[h].newest end end
	return n
end

local function merge(h, id, t, low, qty, n, by, med)
	local house = db.houses[h]
	if not (house and id and t and low and qty and n) then return end
	if t > time() + 3600 or qty < 0 or n < 0 or n > qty then return end
	local cur = house.items[id]
	if not cur or t > cur.t or (t == cur.t and by == cur.by) then
		house.items[id] = { t = t, low = low, qty = qty, n = n, by = by, med = (med and med > 0) and med or nil }
	end
	if qty > 0 then recordDay(house, id, t, low, med) end
	if t > house.newest then house.newest = t end
	if by == "web" and t > (house.webT or 0) then house.webT = t end
end

-- Alliance prices and item names stay in the website's text and are looked up when asked: not saved, not synced.
local allianceFeed, nameFeed

local webForAtr  -- item ids of a fresh live feed, for Auctionator

local function loadWebData()
	local w = TheSpotifyContractWeb
	TheSpotifyContractWeb = nil
	if type(w) ~= "table" or type(w.t) ~= "number" or type(w.data) ~= "string" then return end
	allianceFeed, nameFeed = w.alliance and "\n" .. w.alliance, w.names and w.names:lower()
	if (db.webT or 0) >= w.t then return end
	local pat = "(%a)|(%d+)|(%d+)|(%d+)|(%d+)|(%d+)|(%d+)|([%d=,]*)"
	local count, changed, listed, newest = 0, {}, {}, nil
	for h, id, t, low, qty, n, med, days in w.data:gmatch(pat) do
		local house = db.houses[h]
		if house then
			id, t, low, qty, med = tonumber(id), tonumber(t), tonumber(low), tonumber(qty), tonumber(med)
			if h == "H" and qty > 0 then listed[#listed + 1] = id end
			local cur = house.items[id]
			if not newest or t > newest then newest = t end
			if cur and t > cur.t and cur.low == low and (cur.med or 0) == med and (cur.qty > 0) == (qty > 0) then
				-- same price as before: keep its old time so catch-ups don't resend it; the reply's age comes from house.webT
				cur.qty, cur.n = qty, math.min(tonumber(n), qty)
				recordDay(house, id, t, low, med)
				if t > (house.webT or 0) then house.webT = t end
			else
				if not cur or t > cur.t then changed[#changed + 1] = { h, id } end
				merge(h, id, t, low, qty, tonumber(n), "web", med)
			end
			for y, m, d, v in days:gmatch("(%d%d%d%d)(%d%d)(%d%d)=(%d+)") do
				local dt = time({ year = tonumber(y), month = tonumber(m), day = tonumber(d), hour = 23 })
				recordDay(house, id, math.min(dt, t), tonumber(v), tonumber(v))
			end
			count = count + 1
		end
	end
	db.webT = w.t
	-- A zip (site download or nightly release) is the starting point: skip the catch-up of everything that changed
	-- since it was built; the hourly updates refresh those prices as they change. Saves a long first sync.
	local upTo = w.zip and math.max(newest or 0, time()) or newest
	if upTo and upTo > db.syncedUntil then db.syncedUntil = upTo end
	if not w.zip and time() - w.t < 86400 then webForAtr = listed end
	if not w.zip then pendingWeb = changed end  -- a zip download is everyone's starting point, only the live feed is news
	for _, h in ipairs(HOUSES) do pruneHistory(db.houses[h]) end
	print(("|cff33ff99The Spotify Contract|r: loaded %d prices from the website (%s)."):format(count, date("%b %d %H:%M", w.t)))
end

local function weightedMedian(listings)
	if #listings == 0 then return nil end
	table.sort(listings, function(a, b) return a[1] < b[1] end)
	local total = 0
	for _, l in ipairs(listings) do total = total + l[2] end
	local half, run = total / 2, 0
	for _, l in ipairs(listings) do
		run = run + l[2]
		if run >= half then return math.floor(l[1]) end
	end
end

local ENTRY_NUMS = 7  -- id gap, low, qty, n, med, then the two previous days' medians
local function encodeEntry(h, id, prevId)
	local house = db.houses[h]
	local it = house.items[id]
	local e = {}
	vput(e, id - (prevId or 0))
	vput(e, it.low)
	vput(e, it.qty)
	vput(e, it.n)
	vput(e, it.med or 0)
	local days = house.hist[id] or ""
	for i = 1, HIST_DAYS - 1 do
		vput(e, dayPrice(days, dayKey(it.t - i * 86400)) or 0)
	end
	return table.concat(e)
end

local function sortRefs(refs)
	table.sort(refs, function(a, b)
		local x, y = db.houses[a[1]].items[a[2]], db.houses[b[1]].items[b[2]]
		if x.t ~= y.t then return x.t < y.t end
		if x.by ~= y.by then return x.by < y.by end
		if a[1] ~= b[1] then return a[1] < b[1] end
		return a[2] < b[2]
	end)
	return refs
end

local function sendQueueBusy()
	local bulk = ChatThrottleLib and ChatThrottleLib.Prio and ChatThrottleLib.Prio.BULK
	return bulk and bulk.Ring and bulk.Ring.pos
end

local function canMove(s)
	if not eligible() then return false, "you're in combat or in an instance" end
	if s.target then
		if not peerEligible(s.target) then return false, s.target .. " is busy (combat or instance)" end
	elseif not anyPeerEligible() then
		return false, "no other members with the addon are free right now"
	end
	if sendQueueBusy() then return false, "waiting for the send queue" end
	return true
end

local function nextChunk(lane)
	if not sending then return end

	if not canMove(sending) then
		for i, other in ipairs(queue) do
			if canMove(other) then
				queue[i] = sending
				sending = other
				break
			end
		end
	end
	local s = sending
	if not canMove(s) then return end
	if s.pos > #s.refs then
		if s.complete and s.last then
			addonSend(("E|%s|%s|%s"):format(b36(s.last.t), s.last.by, s.last.h), "BULK", s.target)
		end
		sending = table.remove(queue, 1)
		return
	end

	local h0, id0 = s.refs[s.pos][1], s.refs[s.pos][2]
	local first = db.houses[h0].items[id0]
	local t, by = first.t, first.by
	if not s.last or t >= s.last.t then s.last = { t = t, by = by, h = h0 } end
	local saved, savedLast = s.pos, s.last
	local parts, len, prev = {}, 0, 0
	while s.pos <= #s.refs do
		local h, id = s.refs[s.pos][1], s.refs[s.pos][2]
		local it = db.houses[h].items[id]
		if h ~= h0 or it.t ~= t or it.by ~= by then break end
		local e = encodeEntry(h, id, prev)
		if len + #e > CHUNK - 12 - #by then break end
		parts[#parts + 1] = e
		len, prev = len + #e, id
		s.pos = s.pos + 1
		if not s.target then guildSentAt[h .. id] = time() end
	end
	local r = addonSend(("%s|%s|%s|%s|%s"):format(s.kind or "D", b36(t), by, h0, table.concat(parts)), "BULK", s.target, lane)
	if r == "throttled" then
		s.pos, s.last = saved, savedLast
		return "throttled"
	end
end

local transferTicker

local function startTransfer(refs, label, complete, target, kind)
	if #refs == 0 or not IsInGuild() then return end
	local s = { refs = sortRefs(refs), pos = 1, label = label, complete = complete, target = target, kind = kind }
	if sending then queue[#queue + 1] = s else sending = s end
	transferTicker = transferTicker or C_Timer.NewTicker(SEND_INTERVAL, function()
		for lane = 1, lanes do
			if nextChunk(lane) == "throttled" then
				stats.throttled = stats.throttled + 1
				if lanes > 1 then lanes = lanes - 1 end
				return
			end
			-- finish a transfer's data this second, send its end marker next second (lanes may arrive out of order)
			if not sending or sending.pos > #sending.refs then return end
		end
	end)
end

local function auctioneerKey(h)
	local R = AucAdvanced.Resources
	return R and (h == "N" and R.ServerKeyNeutral or R.ServerKeyHome)
end

local building
local function shareAuctioneerHouse(h)
	local house = db.houses[h]
	local key = auctioneerKey(h)
	if not key then return false end
	local st = AucAdvanced.Scan.GetScanStats and AucAdvanced.Scan.GetScanStats(key)
	local t = st and st.LastScan
	if not t or t <= house.lastSent then return false end
	local SD = AucAdvanced.Modules and AucAdvanced.Modules.Util and AucAdvanced.Modules.Util.ScanData
	local scandata = SD and SD.GetScanData and SD.GetScanData(key)
	local image = scandata and scandata.image
	if not image then return false end

	building = h
	local C = AucAdvanced.Const
	local unseen = C.FLAG_UNSEEN or 0
	local sum, pos = {}, 1
	local ids = {}
	local ticker
	ticker = C_Timer.NewTicker(0.05, function()
		if inCombat() then return end

		if pos <= #image then
			local stop = math.min(#image, pos + 4999)
			for i = pos, stop do
				local a = image[i]
				local flag = a[C.FLAG] or 0
				if unseen == 0 or bit.band(flag, unseen) ~= unseen then
					local id, n = a[C.ITEMID], a[C.COUNT] or 1
					if id and n > 0 then
						local s = sum[id]
						if not s then
							s = { qty = 0, n = 0, list = {} }
							sum[id] = s
							ids[#ids + 1] = id
						end
						s.qty, s.n = s.qty + n, s.n + 1
						local each = (a[C.BUYOUT] or 0) / n
						if each > 0 then
							if not s.low or each < s.low then s.low = each end
							s.list[#s.list + 1] = { each, n }
						end
					end
				end
			end
			pos = stop + 1
			return
		end
		for _, id in ipairs(ids) do
			local s = sum[id]
			merge(h, id, t, math.floor(s.low or 0), s.qty, s.n, me, weightedMedian(s.list))
		end
		do
			ticker:Cancel()
			building = nil
			house.lastSent = t
			house.scans[me] = t
			local refs = {}
			for _, id in ipairs(ids) do refs[#refs + 1] = { h, id } end
			startTransfer(refs, ("Auctioneer %s AH scan"):format(houseName(h)), true)
		end
	end)
	return true
end

local function shareOwnScan()
	if building or not hasAuctioneer() or inCombat() then return end
	for _, h in ipairs(HOUSES) do
		if shareAuctioneerHouse(h) then return end
	end
end

local atrSigs
local atrPending

local function atrItemId(key)
	return tonumber(key) or tonumber(tostring(key):match("^g:(%d+)"))
end

local function atrFullSummary(h, t, raw)
	local sum = {}
	for _, row in ipairs(raw) do
		if row.itemKey and row.itemKey.itemID then
			local id, qty = row.itemKey.itemID, row.totalQuantity or 0
			if qty > 0 then
				local s = sum[id]
				if not s then s = { qty = 0, n = 0, list = {} } sum[id] = s end
				s.qty = s.qty + qty
				local low = row.minPrice or 0
				if low > 0 and (not s.low or low < s.low) then s.low = low end
			end
		end
		local info = row.replicateInfo
		local qty, buyout, id = info and info[3], info and info[10], info and info[17]
		if id and qty and qty > 0 then
			local s = sum[id]
			if not s then s = { qty = 0, n = 0, list = {} } sum[id] = s end
			s.qty, s.n = s.qty + qty, s.n + 1
			local each = (buyout or 0) / qty
			if each > 0 then
				if not s.low or each < s.low then s.low = each end
				s.list[#s.list + 1] = { each, qty }
			end
		end
	end
	local refs = {}
	for id, s in pairs(sum) do
		local med = weightedMedian(s.list)
		merge(h, id, t, math.floor(s.low or 0), s.qty, s.n, me, med)
		refs[#refs + 1] = { h, id }
	end
	return refs
end

local function shareAuctionator(full, raw)
	local A = Auctionator and Auctionator.Database
	local D = A and A.db
	local day0 = Auctionator and Auctionator.Constants and Auctionator.Constants.SCAN_DAY_0
	if type(D) ~= "table" or not day0 then return end
	local h = currentHouse()
	local day = tostring(math.floor((time() - day0) / 86400))
	local t = time()
	local agg, changed = {}, {}
	local first = atrSigs == nil
	atrSigs = atrSigs or {}
	for key, e in pairs(D) do
		local id = atrItemId(key)
		if id and type(e) == "table" and type(e.h) == "table" and (e.h[day] or (e.l and e.l[day])) then
			local qty = (e.a and e.a[day]) or 0
			local sig = (e.m or 0) .. ":" .. qty
			if not first and atrSigs[key] ~= sig then changed[id] = true end
			atrSigs[key] = sig
			local g = agg[id]
			if not g then g = { qty = 0 } agg[id] = g end
			if (e.m or 0) > 0 and (not g.low or e.m < g.low) then g.low = e.m end
			g.qty = g.qty + qty
		end
	end
	if not h then return end
	if full and type(raw) == "table" then
		db.houses[h].scans[me] = t
		startTransfer(atrFullSummary(h, t, raw), ("Auctionator %s AH scan"):format(houseName(h)), true)
		return
	end
	if first then return end
	local refs = {}
	for id in pairs(changed) do
		local g = agg[id]
		merge(h, id, t, math.floor(g.low or 0), g.qty, 0, me)
		refs[#refs + 1] = { h, id }
	end
	startTransfer(refs, ("Auctionator %s AH update"):format(houseName(h)), false)
end

-- The live feed also fills Auctionator, so nobody has to scan. Before the first look at its prices (atrSigs):
-- after that every change counts as an own scan and goes to the guild.
local function fillAuctionator()
	local A = Auctionator and Auctionator.Database
	if atrSigs or not webForAtr or not (A and A.SetPrice) or UnitFactionGroup("player") ~= "Horde" then return end
	for _, id in ipairs(webForAtr) do
		local it = db.houses.H.items[id]  -- the feed's price, or a newer scan
		if it and it.low > 0 and it.qty > 0 then A:SetPrice(tostring(id), it.low, it.qty) end
	end
	webForAtr = nil
end

local function hookAuctionator()
	if not (Auctionator and Auctionator.API and Auctionator.API.v1) then return end
	local bus = Auctionator.EventBus
	local fullEv = Auctionator.FullScan and Auctionator.FullScan.Events and Auctionator.FullScan.Events.ScanComplete
	local incEv = Auctionator.IncrementalScan and Auctionator.IncrementalScan.Events and Auctionator.IncrementalScan.Events.PricesProcessed
	local raw
	local function run()

		if inCombat() then C_Timer.After(5, run) return end
		local k, r = atrPending, raw
		atrPending, raw = nil, nil
		shareAuctionator(k == "full", r)
	end
	local function later(kind, data)

		if kind == "full" then raw = data end
		if atrPending == "full" then return end
		local wasPending = atrPending
		atrPending = kind
		if not wasPending then C_Timer.After(3, run) end
	end
	if bus and bus.Register and fullEv then
		bus:Register({ ReceiveEvent = function(_, _, data) later("full", data) end }, { fullEv })
		if incEv then bus:Register({ ReceiveEvent = function() later("update") end }, { incEv }) end

		local browseFull = Auctionator.IncrementalScan and Auctionator.IncrementalScan.Events
			and Auctionator.IncrementalScan.Events.ScanComplete
		if browseFull then bus:Register({ ReceiveEvent = function(_, _, data) later("full", data) end }, { browseFull }) end
	else
		pcall(Auctionator.API.v1.RegisterForDBUpdate, "TheSpotifyContract", function() later("update") end)
	end

	C_Timer.After(5, function() fillAuctionator() if not inCombat() and not atrSigs then shareAuctionator(false) end end)
end

local function refsNewerThan(since, cat)
	local refs = {}
	for _, h in ipairs(HOUSES) do
		for id, it in pairs(db.houses[h].items) do
			if it.t > since and (not cat or category(id) == cat) then refs[#refs + 1] = { h, id } end
		end
	end
	return refs
end

local serving = {}
local function onCatchUpRequest(requester, since)
	if serving[requester] or not eligible() or not peerEligible(requester) or newestAll() <= since then return end

	local snapshot = {}
	for _, r in ipairs(refsNewerThan(since)) do
		if db.houses[r[1]].items[r[2]].by ~= requester then snapshot[#snapshot + 1] = r end
	end
	if #snapshot == 0 then return end

	local asked = peers[requester] and peers[requester].okSince or time()
	local claim = {}
	serving[requester] = claim
	C_Timer.After(2 + math.random() * 4, function()
		if claim.cancelled or not eligible() then serving[requester] = nil return end
		claim.claimed = true
		addonSend(("C|%s|%s|%s"):format(requester, b36(since), b36(newestAll())), "NORMAL")
		local function serve()
			if building then return C_Timer.After(5, serve) end
			serving[requester] = nil
			if claim.cancelled then return end

			local queued = {}
			for _, tr in ipairs({ sending, unpack(queue) }) do
				if tr and not tr.target then
					for i = tr.pos, #tr.refs do queued[tr.refs[i][1] .. tr.refs[i][2]] = true end
				end
			end
			local refs = {}
			for _, r in ipairs(snapshot) do
				local k = r[1] .. r[2]
				if not queued[k] and (guildSentAt[k] or 0) < asked then refs[#refs + 1] = r end
			end
			startTransfer(refs, "catch-up for " .. requester, true, requester)
			for _, h in ipairs(HOUSES) do
				local wt = db.houses[h].webT
				if wt and wt > since then addonSend(("E|%s|web|%s"):format(b36(wt), h), "BULK", requester) end
			end
		end
		C_Timer.After(1.5, serve)
	end)
end

local catOffers = {}
local function onCategoryRequest(key, id, since)
	if catOffers[key] or inCombat() then return end
	local cat = category(id)
	if not cat then return end
	local offers = {}
	catOffers[key] = offers
	local refs = refsNewerThan(since, cat)
	local ask, max = 0, 0
	for _, r in ipairs(refs) do
		local t = db.houses[r[1]].items[r[2]].t
		if t > max then max = t end
		if r[2] == id and t > ask then ask = t end
	end
	if #refs > 0 then
		C_Timer.After(0.05 + math.random() * 0.35, function()
			if inCombat() then return end
			offers[me] = { ask, max }
			addonSend(("KO|%s|%s|%s"):format(key, b36(ask), b36(max)), "ALERT")
		end)
	end
	C_Timer.After(1, function()
		catOffers[key] = nil
		local best, bo
		for name, o in pairs(offers) do
			if not bo or o[1] > bo[1] or (o[1] == bo[1] and (o[2] > bo[2] or (o[2] == bo[2] and name < best))) then
				best, bo = name, o
			end
		end
		if best ~= me or inCombat() then return end
		for _, h in ipairs(HOUSES) do
			local it = db.houses[h].items[id]
			if it and it.t > since then
				addonSend(("F|%s|%s|%s|%s"):format(b36(it.t), it.by, h, encodeEntry(h, id)), "ALERT")
			end
		end
		local rest = {}
		for _, r in ipairs(refs) do if r[2] ~= id then rest[#rest + 1] = r end end
		startTransfer(rest, "category " .. cat, false, nil, "F")
	end)
end

local function requestCatchUp()
	if not eligible() then return end
	askedOnce, missed = true, false
	addonSend("R|" .. b36(db.syncedUntil), "NORMAL")
end

local function markMissed(t)
	stats.ignored = stats.ignored + 1
	missed = true
	if t and t - 1 < db.syncedUntil then db.syncedUntil = t - 1 end
end

local function mergeEntries(h, t, by, body)
	local house = db.houses[h]
	local v, id = vread(body or ""), 0
	for i = 1, #v - ENTRY_NUMS + 1, ENTRY_NUMS do
		id = id + v[i]
		merge(h, id, t, v[i + 1], v[i + 2], v[i + 3], by, v[i + 4])
		for k = 1, HIST_DAYS - 1 do
			local d = v[i + 4 + k]
			if d > 0 then recordDay(house, id, t - k * 86400, d, d) end
		end
	end
end

local function onAddonMessage(prefix, msg, channel, sender)
	local lane = LANE_OK[prefix]
	if not lane or type(msg) ~= "string" then return end
	if channel ~= "GUILD" and channel ~= "WHISPER" then return end
	if issecretvalue and (issecretvalue(msg) or issecretvalue(sender)) then return end
	local from = fullName(sender)
	if not isMe(from) then devShow("|cff66ccffin|r", lane, from, msg) end
	local kind, a, b, c, d = strsplit("|", msg, 5)

	if kind == "Q" then
		local p = pendingAnswers[a]
		if p and not isMe(from) then

			if not p.claimed or from < me then p.cancelled = true end
		end
		return
	end
	if isMe(from) then return end
	stats.recv, stats.recvBytes = stats.recv + 1, stats.recvBytes + #msg
	stats.laneRecv[lane] = stats.laneRecv[lane] + 1
	peers[from] = peers[from] or { ok = false }
	peers[from].t = time()

	if kind == "S" then
		if a == "1" and not peers[from].ok then peers[from].okSince = time() end
		peers[from].ok = a == "1"
		peers[from].fight = b == "1"
	elseif kind == "H" then
		C_Timer.After(1 + math.random() * 3, function()
			addonSend(("S|%s|%s"):format(eligible() and "1" or "0", inCombat() and "1" or "0"), "NORMAL")
		end)
	elseif kind == "D" then
		local t = unb36(a)
		if not t or not b or b == "" or not db.houses[c] then return end
		local key = c .. "|" .. b .. "|" .. a
		if not eligible() then
			markMissed(t)
			incoming[key] = { ok = false }
			return
		end
		incoming[key] = incoming[key] or { ok = true }
		mergeEntries(c, t, b, d)
	elseif kind == "F" then
		local t = unb36(a)
		if not t or not b or b == "" or not db.houses[c] then return end
		if not eligible() then markMissed(t) return end
		mergeEntries(c, t, b, d)
	elseif kind == "E" then
		local t, house = unb36(a), db.houses[c]
		local key = (c or "") .. "|" .. (b or "") .. "|" .. (a or "")
		local inc = incoming[key]
		incoming[key] = nil

		if b == "web" and t and house and (not inc or inc.ok) and eligible() and t <= time() + 3600 then
			if t > (house.webT or 0) then house.webT = t end
		elseif t and house and b and b ~= "web" and inc and inc.ok and eligible() and t <= time() + 3600 and t > (house.scans[b] or 0) then
			house.scans[b] = t
		end
	elseif kind == "R" then
		onCatchUpRequest(from, unb36(a) or 0)
	elseif kind == "C" then
		-- several members offered to serve a catch-up: the one with the newest data serves it
		local claim = serving[a]
		if claim then
			local theirs, mine = unb36(c) or 0, newestAll()
			if theirs > mine or (theirs == mine and (not claim.claimed or from < me)) then claim.cancelled = true end
		end
	elseif kind == "K" then
		local id = unb36(b)
		if a and id then onCategoryRequest(a, id, unb36(c) or 0) end
	elseif kind == "KO" then
		local offers = catOffers[a]
		if offers then offers[from] = { unb36(b) or 0, unb36(c) or 0 } end
	end
end

local function getItems(text)
	local items = {}
	for link in text:gmatch("|c[^|]+|Hitem:[^|]+|h%[.-%]|h|r") do
		items[#items + 1] = { link = link, id = tonumber(link:match("|Hitem:(%d+)")) }
	end
	return items
end

local function houseByWord(word)
	return word == "pvp" and "N" or (word == "ally" or word == ALLIANCE_WORD) and "A" or nil
end

local function allianceItem(id)
	if not allianceFeed then return end
	local t, low, qty, days = allianceFeed:match("\n" .. id .. "|(%d+)|(%d+)|(%d+)|%d+|%d+|([%d=,]*)")
	if not t then return end
	local sum, n = 0, 0
	for v in days:gmatch("=(%d+)") do sum, n = sum + v, n + 1 end
	return { t = tonumber(t), low = tonumber(low), qty = tonumber(qty) }, n > 0 and sum / n or nil
end

-- "mithril ore" → its item id. Whole names only, so ordinary "?" chat stays unanswered.
-- Some names belong to several items: take the one with the most up in the asked house.
local function idByName(name, h)
	if not nameFeed or name == "" or name:find("[|\n]") then return end
	local best, most
	local from = 1
	while true do
		local s, e = nameFeed:find("|" .. name .. "\n", from, true)
		if not s then return best end
		local id = tonumber(nameFeed:sub(math.max(1, s - 12), s - 1):match("(%d+)$"))
		local it
		if h == "A" then it = allianceItem(id) else it = db.houses[h].items[id] end
		local qty = it and it.qty or -1
		if not best or qty > most then best, most = id, qty end
		from = e
	end
end

local function bigCoins(money)
	money = math.floor(tonumber(money) or 0)
	local g, sv, c = math.floor(money / 10000), math.floor(money % 10000 / 100), money % 100
	local out = {}
	if g > 0 then out[#out + 1] = g .. "G" end
	if sv > 0 then out[#out + 1] = sv .. "S" end
	if c > 0 or #out == 0 then out[#out + 1] = c .. "C" end
	return table.concat(out, " ")
end

local function age(t)
	local m = math.floor(math.max(0, time() - t) / 60)
	if m < 120 then return m .. (m == 1 and " minute" or " minutes") end
	if m < 2880 then return math.floor(m / 60) .. " hours" end
	return math.floor(m / 1440) .. " days"
end

local itemInfo = (C_Item and C_Item.GetItemInfo) or GetItemInfo

local function answer(item, player, h, toGuild)
	local id, link = item.id, item.link
	if not link then
		link = itemInfo and select(2, itemInfo(id))
		if not link and not item.waited then  -- not in the game's cache yet: that call asked the server for it
			item.waited = true
			return C_Timer.After(1, function() answer(item, player, h, toGuild) end)
		end
		link = link or "[" .. item.name .. "]"
	end
	local house = db.houses[h]
	local label = h == "N" and "Neutral AH" or h == "A" and "Alliance" or factionName()
	local it, avg
	if h == "A" then it, avg = allianceItem(id) else it, avg = house.items[id], average3(house, id) end
	local parts = { link }
	parts[#parts + 1] = avg and ("%s: 3-day avg %s"):format(label, bigCoins(avg)) or (label .. ": no data yet")
	if it then
		local newest = 0
		if house then for _, t in pairs(house.scans) do if t > newest then newest = t end end end
		local seen = it.by == "web" and (house.webT or it.t) or it.t
		if seen >= newest and it.qty > 0 and it.low > 0 then
			parts[#parts + 1] = ("Lowest %s (%d up)"):format(bigCoins(it.low), it.qty)
			parts[#parts + 1] = ("Data is %s old."):format(age(seen))
		else
			parts[#parts + 1] = "None up now"
			parts[#parts + 1] = ("Data is %s old."):format(age(math.max(newest, seen)))
		end
	end

	whisper(table.concat(parts, " || "), player, toGuild)
end

local function normName(s)
	return (s:lower():gsub("%-", " "):gsub("%s+", " "):match("^%s*(.-)%s*$"))
end

-- "?Joe Roegan" (any case, space after "?" optional, "-" works as the space) → that name's configured reply.
local function eggReply(text)
	if not db or text:sub(1, 1) ~= TRIGGER or text:find("|H", 1, true) then return end
	local asked = normName(text:sub(2))
	if asked == "" then return end
	for _, e in ipairs(db.eggs) do
		if e.name and e.reply and e.reply ~= "" and normName(e.name) == asked then
			return (e.reply:gsub("|", "||"))
		end
	end
end

-- What a "?" message asks for: items (with house) or an easter-egg reply. nil if it is not a question.
local function parseQuestion(text, player)
	if issecretvalue and (issecretvalue(text) or issecretvalue(player)) then return end
	if type(text) ~= "string" or type(player) ~= "string" then return end
	text = text:match("^%s*(.-)$")
	local egg = eggReply(text)
	if egg then return { egg = egg } end
	if text:sub(1, 1) ~= TRIGGER then return end
	local asked = text:sub(2):lower():match("^%s*(.-)%s*$")
	if text:find("|Hitem:", 1, true) then
		local items = getItems(text)
		if #items == 0 then return end
		local h = houseByWord(asked:match("^%a*"))
		if not h and text:find("^%?%a+%s*|c") then return end  -- "?word [item]" with a word we don't know: not our question
		return { items = items, h = h or "H" }
	end
	local h, id = "H", idByName(asked, "H")
	if not id then
		local word, rest = asked:match("^(%a+)%s+(.+)$")
		h = houseByWord(word)
		if not h then return end
		asked = rest
		id = idByName(asked, h)
	end
	return id and { items = { { id = id, name = asked } }, h = h } or nil
end

local function isDMQuestion(text, player)
	return db and db.dmQueries and parseQuestion(text, player) ~= nil
end

-- Whispered questions reach only us, so no claim round with other members: answer straight away.
local function onWhisper(text, player)
	if not (db and db.dmQueries) then return end
	local q = parseQuestion(text, player)
	if not q then return end
	if q.egg then return whisper(q.egg, player) end
	for _, item in ipairs(q.items) do answer(item, player, q.h) end
end

local function onGuildChat(text, player)
	if not (db and db.guildQueries) then return end
	local q = parseQuestion(text, player)
	if not q then return end
	text = text:match("^%s*(.-)$")
	local h, items = q.h, q.items or {}

	local key = hash(player .. "\1" .. text)
	local p = {}
	pendingAnswers[key] = p
	if h == "A" and not allianceFeed then return end  -- leave it to a member who has the data
	local wait = eligible() and (0.2 + math.random() * 0.6) or (1.5 + math.random())
	C_Timer.After(wait, function()
		if p.cancelled then pendingAnswers[key] = nil return end
		p.claimed = true
		addonSend("Q|" .. key, "ALERT")
		C_Timer.After(0.7, function()
			pendingAnswers[key] = nil
			if p.cancelled then return end
			local function reply()
				local g = db.replyInGuild
				if q.egg then return whisper(q.egg, player, g) end
				for _, item in ipairs(items) do answer(item, player, h, g) end
			end
			if q.egg or h == "A" or inCombat() or not anyPeerCalm() then return reply() end

			local asked = {}
			for i, item in ipairs(items) do
				local id = item.id
				local cat = id and category(id)
				if cat and not asked[cat] then
					asked[cat] = true
					addonSend(("K|%s|%s|%s"):format(key .. i, b36(id), b36(db.syncedUntil)), "ALERT")

					onCategoryRequest(key .. i, id, db.syncedUntil)
				end
			end
			if next(asked) then C_Timer.After(2, reply) else reply() end
		end)
	end)
end

SLASH_THESPOTIFYCONTRACT1 = "/tsc"
SlashCmdList.THESPOTIFYCONTRACT = function(msg)
	if (msg or ""):lower():match("^%s*config") and ns.openOptions then return ns.openOptions() end
	print("|cff33ff99The Spotify Contract|r")
	for _, h in ipairs(HOUSES) do
		local house = db.houses[h]
		local n = 0
		for _ in pairs(house.items) do n = n + 1 end
		print(("  %s AH: %d items, newest data %s"):format(houseName(h), n,
			house.newest > 0 and (date("%b %d %H:%M", house.newest) .. " (" .. ago(house.newest) .. ")") or "none"))
		for who, t in pairs(house.scans) do print(("    scanner %s: %s (%s)"):format(who, date("%b %d %H:%M", t), ago(t))) end
	end
	print("  you: " .. (eligible() and "syncing" or (inCombat() and "in combat, sync paused" or "in an instance, sync paused")))
	for _, h in ipairs(HOUSES) do
		local wt = db.houses[h].webT
		if wt then print(("  website prices, %s AH: %s (%s)"):format(houseName(h), date("%b %d %H:%M", wt), ago(wt))) end
	end
	local ok = {}
	for name in pairs(peers) do if peerEligible(name) then ok[#ok + 1] = name end end
	table.sort(ok)
	print(("  members free to sync: %s"):format(#ok > 0 and table.concat(ok, ", ") or "none"))
	if building then print(("  summarising your latest Auctioneer %s AH scan..."):format(houseName(building))) end
	if sending then
		local moving, why = canMove(sending)
		print(("  sending %s: %d/%d items%s"):format(sending.label, sending.pos - 1, #sending.refs,
			moving and "" or (" (paused: " .. why .. ")")))
		if #queue > 0 then print(("  %d more transfer(s) queued"):format(#queue)) end
	end
	print(("  send lanes: %d of %d (throttled %d times%s)"):format(lanes, #LANES, stats.throttled,
		stats.failed > 0 and (", " .. stats.failed .. " other send errors") or ""))
	print(("  received per lane: %s"):format(table.concat(stats.laneRecv, " / ")))
	print(("  this session: sent %d messages (%.1f KB), received %d (%.1f KB), skipped %d while not syncing"):format(
		stats.sent, stats.sentBytes / 1024, stats.recv, stats.recvBytes / 1024, stats.ignored))
end

local function hideSent(_, _, msg)
	if issecretvalue and issecretvalue(msg) then return end
	if sentMessages[msg] then
		sentMessages[msg] = nil
		sentMessages[(msg:gsub("||", "|"))] = nil
		return true
	end
end
local addFilter = (ChatFrameUtil and ChatFrameUtil.AddMessageEventFilter) or ChatFrame_AddMessageEventFilter
addFilter("CHAT_MSG_WHISPER_INFORM", hideSent)
-- With DM questions on, the incoming "?" whispers are hidden too; our answers already are (hideSent).
addFilter("CHAT_MSG_WHISPER", function(_, _, msg, player)
	if isDMQuestion(msg, player) then return true end
end)

local lastAnnounced, lastFight
local announceTimer
local function eligibilityChanged()
	if announceTimer then return end
	announceTimer = C_Timer.NewTimer(2, function()
		announceTimer = nil
		local now, fight = eligible() and true or false, inCombat() and true or false
		if now == lastAnnounced and fight == lastFight then return end
		local became = now and not lastAnnounced
		lastAnnounced, lastFight = now, fight
		addonSend(("S|%s|%s"):format(now and "1" or "0", fight and "1" or "0"), "NORMAL")
		if became and (missed or not askedOnce) then C_Timer.After(2, requestCatchUp) end
	end)
end

local function tickSynced()
	if not eligible() or missed then return end
	local upTo = time()
	for key in pairs(incoming) do
		local t = unb36(key:match("|([^|]+)$"))
		if t and t - 1 < upTo then upTo = t - 1 end
	end
	if upTo > db.syncedUntil then db.syncedUntil = upTo end
end

local frame = CreateFrame("Frame")
for _, e in ipairs({ "ADDON_LOADED", "PLAYER_LOGIN", "CHAT_MSG_GUILD", "CHAT_MSG_ADDON", "CHAT_MSG_WHISPER", "ADDON_ACTION_BLOCKED", "ADDON_ACTION_FORBIDDEN",
	"PLAYER_ENTERING_WORLD", "PLAYER_REGEN_DISABLED", "PLAYER_REGEN_ENABLED", "GUILD_ROSTER_UPDATE" }) do
	frame:RegisterEvent(e)
end
frame:SetScript("OnEvent", function(_, event, ...)
	if event == "ADDON_LOADED" then
		if ... == ADDON then initDB() loadWebData() end
	elseif event == "PLAYER_LOGIN" then
		local first, second = UnitFullName("player")
		meShort = first or UnitName("player")
		me = (second and second ~= "") and (meShort .. " " .. second) or meShort
		for _, p in ipairs(LANES) do C_ChatInfo.RegisterAddonMessagePrefix(p) end
		C_Timer.After(15, function()
			addonSend("H", "NORMAL")
			eligibilityChanged()
		end)
		C_Timer.NewTicker(30, tickSynced)
		C_Timer.NewTicker(60, function()
			if C_GuildInfo and C_GuildInfo.GuildRoster then C_GuildInfo.GuildRoster() end
		end)
		C_Timer.NewTicker(15, shareOwnScan)
		C_Timer.After(20, function()
			for _, h in ipairs(HOUSES) do
				local refs = {}
				for _, r in ipairs(pendingWeb or {}) do if r[1] == h then refs[#refs + 1] = r end end
				if #refs > 0 then
					startTransfer(refs, ("website prices, %s AH"):format(houseName(h)), true)
				elseif pendingWeb and db.houses[h].webT then
					addonSend(("E|%s|web|%s"):format(b36(db.houses[h].webT), h), "BULK")  -- nothing changed, still fresh
				end
			end
			pendingWeb = nil
		end)
		hookAuctionator()
	elseif event == "PLAYER_ENTERING_WORLD" or event == "PLAYER_REGEN_DISABLED" or event == "PLAYER_REGEN_ENABLED" then
		if me then eligibilityChanged() end
	elseif event == "GUILD_ROSTER_UPDATE" then
		refreshRoster()
	elseif event == "ADDON_ACTION_BLOCKED" or event == "ADDON_ACTION_FORBIDDEN" then
		onBlocked(...)
	elseif event == "CHAT_MSG_GUILD" then
		local text, player = ...
		onGuildChat(text, player)
	elseif event == "CHAT_MSG_WHISPER" then
		local text, player = ...
		onWhisper(text, player)
	elseif event == "CHAT_MSG_ADDON" then
		onAddonMessage(...)
	end
end)
