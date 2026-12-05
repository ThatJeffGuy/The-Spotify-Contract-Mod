-- Multi-client simulator for The Spotify Contract (Lua 5.1).
-- lua5.1 test/sim.lua TheSpotifyContract/TheSpotifyContract.lua <WebData.lua>
local ADDON_FILE, WEB_FILE, THROTTLE = arg[1], arg[2], arg[3] or "prefix"  -- server throttle: "prefix" (per prefix) or "global"
local now = 1796500000
local timers, seq = {}, 0
local function schedule(at, fn) seq = seq + 1; timers[#timers + 1] = { at = at, seq = seq, fn = fn } end
local function runUntil(t)
	while true do
		table.sort(timers, function(a, b) if a.at ~= b.at then return a.at < b.at end return a.seq < b.seq end)
		local x = timers[1]
		if not x or x.at > t then break end
		table.remove(timers, 1); now = x.at; x.fn()
	end
	now = t
end
local clients, msgs = {}, 0
local function strsplit(d, s, n)
	local out, pos = {}, 1
	while true do
		if n and #out == n - 1 then out[#out + 1] = s:sub(pos) break end
		local i = s:find(d, pos, true)
		if not i then out[#out + 1] = s:sub(pos) break end
		out[#out + 1] = s:sub(pos, i - 1); pos = i + 1
	end
	return unpack(out)
end
local say
local function newClient(first, last, db, webPath)
	local c = { name = first .. "-" .. last, combat = false, instance = false, log = {} }
	local env = setmetatable({}, { __index = _G })
	c.env = env
	env.time = function(tt) return tt and os.time(tt) or now end
	env.date = function(f, t) return os.date(f, t or now) end
	env.print = function(s) c.log[#c.log + 1] = s end
	env.strsplit = strsplit
	env.C_Timer = {
		After = function(d, fn) schedule(now + d, fn) end,
		NewTimer = function(d, fn) local h = { c = false }; schedule(now + d, function() if not h.c then fn() end end); function h:Cancel() self.c = true end; return h end,
		NewTicker = function(d, fn) local h = { c = false }; local function tick() if h.c then return end; fn(); schedule(now + d, tick) end; schedule(now + d, tick); function h:Cancel() self.c = true end; return h end,
	}
	env.CreateFrame = function() return { RegisterEvent = function() end, SetScript = function(_, _, f) c.onEvent = f end } end
	env.C_ChatInfo = {
		RegisterAddonMessagePrefix = function() end,
		SendAddonMessage = function(prefix, msg, channel, dest)
			assert(#msg <= 255, "message too long: " .. #msg)
			-- WoW-style allowance: 10 messages, +1 per second, per prefix or shared
			c.buckets = c.buckets or {}
			local key = THROTTLE == "global" and "all" or prefix
			local b = c.buckets[key] or { n = 10, t = now }
			b.n, b.t = math.min(10, b.n + (now - b.t)), now
			c.buckets[key] = b
			if b.n < 1 then c.refused = (c.refused or 0) + 1; return 3 end
			b.n = b.n - 1
			msgs = msgs + 1
			for _, o in ipairs(clients) do
				if o ~= c and o.online and (channel == "GUILD" or o.name == dest) then
					schedule(now + 0.2 + math.random() * 0.5, function() if o.online then o.onEvent(nil, "CHAT_MSG_ADDON", prefix, msg, channel, c.name) end end)
				end
			end
		end,
		SendChatMessage = function(msg, kind, _, to) say("%s whispers %s: %s", c.name, tostring(to), msg) end,
	}
	env.IsInGuild = function() return true end
	env.Enum = { SendAddonMessageResult = { Success = 0, AddonMessageThrottle = 3, ChannelThrottle = 8 } }
	env.IsInInstance = function() return c.instance end
	env.InCombatLockdown = function() return c.combat end
	env.UnitAffectingCombat = function() return c.combat end
	env.UnitFullName = function() return first, last end
	env.UnitName = function() return first end
	env.UnitFactionGroup = function() return "Horde" end
	env.GetNumGuildMembers = function() return 0 end
	env.ChatFrame_AddMessageEventFilter = function() end
	env.SlashCmdList = {}
	env.C_Item = { GetItemInfoInstant = function(id) return id, nil, nil, nil, nil, 7, id % 5 end }
	env.TheSpotifyContractDB = db
	if webPath then setfenv(assert(loadfile(webPath)), env)() end
	local chunk = assert(loadfile(ADDON_FILE)); setfenv(chunk, env); chunk("TheSpotifyContract")
	c.onEvent(nil, "ADDON_LOADED", "TheSpotifyContract")
	c.online = true
	c.onEvent(nil, "PLAYER_LOGIN")
	return c
end
local function login(c) clients[#clients + 1] = c; return c end
local function reload(c, webPath)  -- /reload: same saved data, files re-read
	for i, o in ipairs(clients) do if o == c then table.remove(clients, i) end end
	c.online = false
	return login(newClient(c.name:match("^(.-)%-"), c.name:match("%-(.*)$"), c.env.TheSpotifyContractDB, webPath))
end
local function count(c, h, pred) local n = 0; for id, it in pairs(c.env.TheSpotifyContractDB.houses[h].items) do if not pred or pred(id, it) then n = n + 1 end end; return n end
local function setCombat(c, v) c.combat = v; c.onEvent(nil, v and "PLAYER_REGEN_DISABLED" or "PLAYER_REGEN_ENABLED") end
local function setInstance(c, v) c.instance = v; c.onEvent(nil, "PLAYER_ENTERING_WORLD") end
function say(...) io.write(string.format(...), "\n") end
local kinds = {}
local realSend


-- web file 1 = the real export; web file 2 = same with 1 h newer timestamps and 300 Horde prices changed
local src = io.open(WEB_FILE):read("*a")
local t1 = tonumber(src:match("t = (%d+)"))
local snap1 = tonumber(src:match("\n%a|%d+|(%d+)|"))
local changedIds, k = {}, 0
local f2 = src:gsub("t = %d+", "t = " .. (t1 + 3600)):gsub("(\n)(%a)|(%d+)|(%d+)|(%d+)|", function(nl, h, id, t, low)
	local nlow = low
	if h == "H" and k < 300 and tonumber(low) > 0 then k = k + 1; changedIds[tonumber(id)] = tonumber(low) + 7; nlow = tostring(tonumber(low) + 7) end
	return nl .. h .. "|" .. id .. "|" .. (tonumber(t) + 3600) .. "|" .. nlow .. "|"
end)
local web2 = os.tmpname(); local fh = io.open(web2, "w"); fh:write(f2); fh:close()
now = snap1 + 600

-- 1) Joe has the website file, Bree is brand new (no zip), Cat installed from the zip (same file)
local joe = login(newClient("Joe", "Roegan", nil, WEB_FILE))
local bree = login(newClient("Bree", "Newbie", nil, nil))
local zip1 = os.tmpname(); local z1 = io.open(zip1, "w"); z1:write((src:gsub("t = (%d+),", "t = %1, zip = true,"))); z1:close()
local cat = login(newClient("Cat", "Zipper", nil, zip1))
local start = now
say("loaded: Joe H=%d N=%d, Bree H=%d, Cat H=%d", count(joe, "H"), count(joe, "N"), count(bree, "H"), count(cat, "H"))
runUntil(now + 3600)
local bH, bN = count(bree, "H"), count(bree, "N")
say("after 60 min: Bree H=%d/%d N=%d/%d, messages %d", bH, count(joe, "H"), bN, count(joe, "N"), msgs)
local withAvg, id0 = 0, nil
for id, days in pairs(bree.env.TheSpotifyContractDB.houses.H.hist) do local n = 0; for _ in pairs(days) do n = n + 1 end; if n >= 2 then withAvg = withAvg + 1; id0 = id0 or id end end
say("Bree items with 2+ days of history: %d", withAvg)
local done
for _, l in ipairs({}) do end
assert(bH == count(joe, "H") and bN == count(joe, "N"), "Bree incomplete")
local catMsgsBefore = msgs

-- 2) Joe /reloads with a newer file (300 Horde price changes). Cat goes into combat mid-transfer, Bree into a dungeon.
msgs = 0
joe = reload(joe, web2)
runUntil(now + 40); setCombat(cat, true)
runUntil(now + 60); setInstance(bree, true)
runUntil(now + 120); setCombat(cat, false)
runUntil(now + 300); setInstance(bree, false)
runUntil(now + 1800)
local function ok(c) local good = 0; for id, v in pairs(changedIds) do local it = c.env.TheSpotifyContractDB.houses.H.items[id]; if it and it.low == v then good = good + 1 end end; return good end
say("delta: Joe %d/300, Cat %d/300 (was in combat), Bree %d/300 (was in a dungeon), messages %d", ok(joe), ok(cat), ok(bree), msgs)
assert(ok(cat) == 300 and ok(bree) == 300, "delta not delivered")
for _, l in ipairs(joe.log) do say("Joe chat: %s", l) end

-- 3) later logins: Eve installed from the zip (file 1, an hour old), Dan has no prices at all
local function timeToSync(c, target)
	local t0, m0 = now, msgs
	for _ = 1, 360 do
		runUntil(now + 10)
		if count(c, "H") >= target.H and count(c, "N") >= target.N and ok(c) == 300 then return now - t0, msgs - m0 end
	end
	return nil, msgs - m0
end
local want = { H = count(joe, "H"), N = count(joe, "N") }
msgs = 0
local zipf = os.tmpname(); local zh = io.open(zipf, "w"); zh:write((src:gsub("t = (%d+),", "t = %1, zip = true,"))); zh:close()
local eve = login(newClient("Eve", "Zipper", nil, zipf))
local t0, m0 = now, msgs
runUntil(now + 120)
say("Eve after 2 min: %d messages to her, has %d of 300 newer prices (expected 0: skipped catch-up)", msgs - m0, ok(eve))
local secs, m = nil, msgs - m0
say("Eve (zip, 1 h old): synced in %s s, %d messages (zip installs skip the catch-up; the 300 come from the next update)", tostring(secs), m)
local dan = login(newClient("Dan", "Empty", nil, nil))
secs, m = timeToSync(dan, want)
local bad, checked = 0, 0
for _, h in ipairs({ "H", "N" }) do
	for id, a in pairs(joe.env.TheSpotifyContractDB.houses[h].items) do
		local b = dan.env.TheSpotifyContractDB.houses[h].items[id]
		checked = checked + 1
		if not b or b.low ~= a.low or b.med ~= a.med or b.qty ~= a.qty or b.n ~= a.n then bad = bad + 1 end
	end
end
say("Dan vs Joe: %d items compared, %d different", checked, bad)
assert(bad == 0, "packed transfer changed values")
say("refused by the throttle: Joe %d, Cat %d, Bree %d, Eve %d", joe.refused or 0, cat.refused or 0, bree.refused or 0, eve.refused or 0)
say("Dan (no prices): fully synced in %s s (%.1f min), %d messages", tostring(secs), (secs or 0) / 60, m)
-- 4) guild question answered from synced data (everyone but Dan offline so Dan answers)
for _, o in ipairs({ joe, bree, cat, eve }) do o.online = false end
dan.onEvent(nil, "CHAT_MSG_GUILD", "? |cffffffff|Hitem:2589::::::::60:::::::|h[Linen Cloth]|h|r", "Someone-Asks")
runUntil(now + 10)
dan.onEvent(nil, "CHAT_MSG_GUILD", "? pvp |cffffffff|Hitem:2589::::::::60:::::::|h[Linen Cloth]|h|r", "Someone-Asks")
runUntil(now + 10)
os.remove(web2)
say("ALL OK")
