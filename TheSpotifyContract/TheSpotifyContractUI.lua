-- Options window, minimap button and AddOn-compartment entry for The Spotify Contract.
local _, ns = ...
local ICON = "Interface\\AddOns\\TheSpotifyContract\\icon"
local ROW_H, ROWS_SHOWN = 26, 8

local frame

local function makeEdit(parent, width)
	local e = CreateFrame("EditBox", nil, parent, "InputBoxTemplate")
	e:SetSize(width, 20)
	e:SetAutoFocus(false)
	e:SetScript("OnEscapePressed", e.ClearFocus)
	e:SetScript("OnEnterPressed", e.ClearFocus)
	return e
end

local function build()
	frame = CreateFrame("Frame", "TheSpotifyContractOptions", UIParent, "BasicFrameTemplateWithInset")
	frame:SetSize(520, 492)
	frame:SetPoint("CENTER")
	frame:SetFrameStrata("DIALOG")
	frame:SetMovable(true)
	frame:EnableMouse(true)
	frame:RegisterForDrag("LeftButton")
	frame:SetScript("OnDragStart", frame.StartMoving)
	frame:SetScript("OnDragStop", frame.StopMovingOrSizing)
	tinsert(UISpecialFrames, frame:GetName())

	local title = frame.TitleText or frame:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
	title:SetText("The Spotify Contract")
	if not frame.TitleText then title:SetPoint("TOP", 0, -5) end

	local function check(y, key, label)
		local c = CreateFrame("CheckButton", nil, frame, "UICheckButtonTemplate")
		c:SetPoint("TOPLEFT", 14, y)
		local t = c.Text or c:CreateFontString(nil, "OVERLAY", "GameFontNormal")
		if not c.Text then t:SetPoint("LEFT", c, "RIGHT", 2, 0) end
		t:SetText(label)
		c:SetScript("OnClick", function(self)
			ns.db[key] = self:GetChecked() and true or false
			if key == "replyInGuild" then ns.db.guildBlocked = nil end  -- ticking it again gives guild chat another try
		end)
		c.key = key
		return c
	end
	local checks = {
		check(-32, "guildQueries", "Answer \"?\" questions in guild chat"),
		check(-56, "replyInGuild", "Reply to guild questions in guild chat (off: whisper the asker)"),
		check(-80, "dmQueries", "Answer \"?\" questions sent by whisper (hidden from your chat)"),
		check(-104, "showAddonMsgs", "Show addon messages in chat (dev monitor)"),
	}

	local head = frame:CreateFontString(nil, "OVERLAY", "GameFontNormal")
	head:SetPoint("TOPLEFT", 18, -144)
	head:SetText("Easter eggs: \"?Full Name\" in guild chat (or whisper) gets this reply")
	local nameHead = frame:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	nameHead:SetPoint("TOPLEFT", 24, -166)
	nameHead:SetText("Full name")
	local replyHead = frame:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	replyHead:SetPoint("TOPLEFT", 194, -166)
	replyHead:SetText("Reply")

	local scroll = CreateFrame("ScrollFrame", nil, frame, "UIPanelScrollFrameTemplate")
	scroll:SetPoint("TOPLEFT", 14, -180)
	scroll:SetSize(470, ROW_H * ROWS_SHOWN)
	local list = CreateFrame("Frame", nil, scroll)
	list:SetSize(470, 1)
	scroll:SetScrollChild(list)

	local rows = {}
	local refresh
	local function row(i)
		if rows[i] then return rows[i] end
		local r = CreateFrame("Frame", nil, list)
		r:SetSize(470, ROW_H)
		r:SetPoint("TOPLEFT", 0, -(i - 1) * ROW_H)
		r.name = makeEdit(r, 160)
		r.name:SetPoint("LEFT", 10, 0)
		r.reply = makeEdit(r, 230)
		r.reply:SetPoint("LEFT", r.name, "RIGHT", 10, 0)
		r.reply:SetMaxLetters(240)
		r.del = CreateFrame("Button", nil, r, "UIPanelCloseButton")
		r.del:SetSize(24, 24)
		r.del:SetPoint("LEFT", r.reply, "RIGHT", 4, 0)
		r.name:SetScript("OnTextChanged", function(self, user)
			if user then ns.db.eggs[r.index].name = self:GetText() end
		end)
		r.reply:SetScript("OnTextChanged", function(self, user)
			if user then ns.db.eggs[r.index].reply = self:GetText() end
		end)
		r.del:SetScript("OnClick", function()
			table.remove(ns.db.eggs, r.index)
			refresh()
		end)
		rows[i] = r
		return r
	end

	refresh = function()
		for _, c in ipairs(checks) do c:SetChecked(ns.db[c.key]) end
		local eggs = ns.db.eggs
		for i, e in ipairs(eggs) do
			local r = row(i)
			r.index = i
			r.name:SetText(e.name or "")
			r.reply:SetText(e.reply or "")
			r:Show()
		end
		for i = #eggs + 1, #rows do rows[i]:Hide() end
		list:SetHeight(math.max(1, #eggs * ROW_H))
	end
	frame.refresh = refresh

	local add = CreateFrame("Button", nil, frame, "UIPanelButtonTemplate")
	add:SetSize(110, 22)
	add:SetPoint("BOTTOMLEFT", 16, 14)
	add:SetText("Add name")
	add:SetScript("OnClick", function()
		table.insert(ns.db.eggs, { name = "", reply = "Priceless" })
		refresh()
		rows[#ns.db.eggs].name:SetFocus()
		scroll:SetVerticalScroll(scroll:GetVerticalScrollRange())
	end)

	local note = frame:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
	note:SetPoint("LEFT", add, "RIGHT", 12, 0)
	note:SetText("Matching ignores case. Saved as you type.")
end

function ns.openOptions()
	if not ns.db then return end
	if not frame then build() end
	if frame:IsShown() then frame:Hide() return end
	frame.refresh()
	frame:Show()
end

-- Minimap button, draggable around the minimap edge.
local function minimapButton()
	local db = ns.db
	local b = CreateFrame("Button", "TheSpotifyContractMinimapButton", Minimap)
	b:SetSize(31, 31)
	b:SetFrameStrata("MEDIUM")
	b:SetFrameLevel(8)
	b:RegisterForClicks("AnyUp")
	b:RegisterForDrag("LeftButton")
	b:SetHighlightTexture("Interface\\Minimap\\UI-Minimap-ZoomButton-Highlight")
	local icon = b:CreateTexture(nil, "BACKGROUND")
	icon:SetSize(20, 20)
	icon:SetPoint("TOPLEFT", 7, -5)
	icon:SetTexture(ICON)
	local border = b:CreateTexture(nil, "OVERLAY")
	border:SetSize(53, 53)
	border:SetPoint("TOPLEFT")
	border:SetTexture("Interface\\Minimap\\MiniMap-TrackingBorder")

	local function place()
		local a = math.rad(db.minimapAngle or 200)
		b:ClearAllPoints()
		b:SetPoint("CENTER", Minimap, "CENTER", math.cos(a) * 80, math.sin(a) * 80)
	end
	b:SetScript("OnDragStart", function(self)
		self:SetScript("OnUpdate", function()
			local mx, my = Minimap:GetCenter()
			local cx, cy = GetCursorPosition()
			local s = Minimap:GetEffectiveScale()
			db.minimapAngle = math.deg(math.atan2(cy / s - my, cx / s - mx))
			place()
		end)
	end)
	b:SetScript("OnDragStop", function(self) self:SetScript("OnUpdate", nil) end)
	b:SetScript("OnClick", ns.openOptions)
	b:SetScript("OnEnter", function(self)
		GameTooltip:SetOwner(self, "ANCHOR_LEFT")
		GameTooltip:AddLine("The Spotify Contract")
		GameTooltip:AddLine("Click for options. Drag to move.", 1, 1, 1)
		GameTooltip:Show()
	end)
	b:SetScript("OnLeave", GameTooltip_Hide)
	place()
end

local f = CreateFrame("Frame")
f:RegisterEvent("PLAYER_LOGIN")
f:SetScript("OnEvent", function()
	if not ns.db then return end
	minimapButton()
	if AddonCompartmentFrame and AddonCompartmentFrame.RegisterAddon then
		AddonCompartmentFrame:RegisterAddon({ text = "The Spotify Contract", icon = ICON, notCheckable = true,
			func = ns.openOptions })
	end
end)
