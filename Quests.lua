-- A minimal quest tracker in place of Blizzard's: watched quests grouped by the
-- quest log's zone headers (the zone you are in first), one focused quest in a
-- box at the top with a progress bar, and per-quest Focus and Untrack buttons
-- that appear when you hover a quest.
--
-- Click a quest: open it in the quest log. Right-click: Focus / Untrack menu.
-- Click a zone: fold it. Drag the "Quests" header to move the tracker.
--
-- Written for the Forever client's modern quest API (C_QuestLog.GetInfo and
-- friends); every call goes through Call() so a missing function is skipped
-- rather than raised.

local ADDON_NAME, ns = ...
local Quests = {}
ns.Quests = Quests

local WIDTH = 270
local PAD = 12          -- panel edge to content
local ZONE_TEXT_X = 14  -- a zone's name, after its fold arrow
local INDENT = 18       -- quests under a zone: 4px further in than the zone's name, so zones stand apart
local HEADER_H = 24
local ACTIONS_W = 38    -- width of the two hover buttons (they sit over the title's end)
local FONT = "Fonts\\ARIALN.TTF" -- Arial Narrow: a clean sans that ships with the game
local FONT_BUMP = 2     -- Arial Narrow reads smaller than Friz Quadrata at the same size
local QUEST_GAP = 4     -- space between quests
local ITEM_SIZE, ITEM_SIZE_COMPACT = 20, 16
local ITEM_GAP = 6      -- between a quest's item button and its text
local WHITE = "Interface\\Buttons\\WHITE8X8"
local READY_ICON = "Interface\\RaidFrame\\ReadyCheck-Ready"
local READY_TEXT = type(QUEST_WATCH_QUEST_READY) == "string" and QUEST_WATCH_QUEST_READY or "Ready for turn-in"

local LEVEL_W = 20     -- compact layout: the level column before each title

local C = {
    -- Light enough to read straight on the game world, with no background behind.
    gold        = { 1.00, 0.78, 0.32 },
    zone        = { 0.94, 0.76, 0.42 },
    muted       = { 0.66, 0.69, 0.74 },
    text        = { 0.82, 0.85, 0.89 },
    title       = { 1.00, 1.00, 1.00 },
    count       = { 0.94, 0.95, 0.97 },
    tag         = { 0.64, 0.67, 0.72 },
    done        = { 0.45, 0.90, 0.48 },
    focusBg     = { 0.14, 0.12, 0.06, 0.95 },
    focusBorder = { 0.60, 0.48, 0.18, 0.55 },
    barBg       = { 1, 1, 1, 0.08 },
    button      = { 1, 1, 1, 0.06 },
    buttonHover = { 1, 1, 1, 0.18 },
}

-- Quest level colours, by how far the quest is from your level.
local DIFF = {
    red    = { 1.00, 0.28, 0.28 },
    orange = { 1.00, 0.55, 0.25 },
    yellow = { 1.00, 0.82, 0.10 },
    green  = { 0.38, 0.82, 0.38 },
    grey   = { 0.55, 0.55, 0.55 },
}

local panel, body, focusBox, focusClose, actions, countText, collapseButton
local rows, used = {}, 0
local titleRows = {}    -- questID -> its title row, for placing the hover buttons
local hoverQuest
local covered           -- the compact title row whose status the hover buttons cover
local zoneButton        -- "Track only this zone", on the zone header under the mouse
local hoverZoneRow
local itemRequests = {} -- { row = title row, q = quest } for each shown quest with an item to use

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

local function Pass(ok, ...)
    if ok then return ... end
end

local function Call(fn, ...)
    if type(fn) ~= "function" then return nil end
    return Pass(pcall(fn, ...))
end

local function Hex(c)
    return ("|cff%02x%02x%02x"):format(math.floor(c[1] * 255 + 0.5), math.floor(c[2] * 255 + 0.5), math.floor(c[3] * 255 + 0.5))
end

local function CharKey()
    return UnitName("player") .. "-" .. GetRealmName()
end

local function DB() return ns.db.quests end

local function FocusID() return DB().focus[CharKey()] end

local function Difficulty(level)
    local diff = level - (UnitLevel("player") or 1)
    if diff >= 5 then return DIFF.red end
    if diff >= 3 then return DIFF.orange end
    if diff >= -2 then return DIFF.yellow end
    local green = Call(GetQuestGreenRange) or Call(UnitQuestTrivialLevelRange, "player") or 8
    if -diff <= green then return DIFF.green end
    return DIFF.grey
end

local function IsWatched(id)
    local api = C_QuestLog
    if api.GetQuestWatchType then return Call(api.GetQuestWatchType, id) ~= nil end
    if api.IsQuestWatched then return Call(api.IsQuestWatched, id) and true or false end
    return true
end

-- Who a talk-to quest sends you to, for the compact layout's "» Tabetha":
-- "Speak with Tabetha in Dustwallow Marsh." -> Tabetha,
-- "Deliver the cask to Mardrack Greenwell at ..." -> Mardrack,
-- "... and locate Sergeant Danneth." -> Danneth. Nil when nothing fits.
local TITLES = {}
for word in ([[Sergeant Captain Lieutenant Commander General Lord Lady King Queen Prince Princess
    High Grand Arch Overlord Warlord Marshal Field Private Corporal Scout Sentinel Apothecary
    Archmage Magistrate Mayor Elder Chief Chieftain Brother Sister Father Mother Master Ambassador
    Baron Baroness Doctor Keeper Warden Priestess Thane Admiral Deathguard Watcher Ranger Farmer]]):gmatch("%a+") do
    TITLES[word] = true
end
local TO_WHOM = {
    "[Ss]peak with ([^%.,;]+)", "[Ss]peak to ([^%.,;]+)", "[Tt]alk to ([^%.,;]+)", "[Tt]alk with ([^%.,;]+)",
    "[Ll]ocate ([^%.,;]+)", "[Rr]eport to ([^%.,;]+)", "[Dd]eliver .- to ([^%.,;]+)",
    "[Bb]ring .- to ([^%.,;]+)", "[Tt]ake .- to ([^%.,;]+)", "[Rr]eturn to ([^%.,;]+)", "[Ff]ind ([^%.,;]+)",
}

local function Recipient(text)
    if type(text) ~= "string" then return nil end
    for _, pattern in ipairs(TO_WHOM) do
        local phrase = text:match(pattern)
        if phrase then
            for word in phrase:gmatch("%S+") do
                word = word:gsub("[^%w'%-]", "")
                if not word:match("^%u") then break end   -- the name ends at the first lower-case word
                if not TITLES[word] then return word end
            end
        end
    end
    return nil
end

---------------------------------------------------------------------------
-- Reading the quest log
---------------------------------------------------------------------------

-- "0/12 Zanzil's Mixture" (modern) or "Zanzil's Mixture: 0/12" (classic) -> name and count.
local function Objectives(id)
    local list = {}
    local objectives = Call(C_QuestLog.GetQuestObjectives, id)
    if type(objectives) ~= "table" then return list end
    for _, o in ipairs(objectives) do
        local text = type(o.text) == "string" and o.text or ""
        local have, need = o.numFulfilled, o.numRequired
        local count
        if o.type == "progressbar" then
            local pct = Call(GetQuestProgressBarPercent, id)
            if type(pct) == "number" then
                count = math.floor(pct) .. "%"
                have, need = pct, 100
            end
        elseif type(need) == "number" and need > 0 then
            count = (have or 0) .. "/" .. need
        end
        local name = text:gsub("^%s*%d+%s*/%s*%d+%s*", ""):gsub("%s*:%s*%d+%s*/%s*%d+%s*$", "")
        if name == "" then name = text end
        if name ~= "" or count then
            list[#list + 1] = { text = name, count = count, done = o.finished and true or false, have = have, need = need }
        end
    end
    return list
end

local function BuildQuest(info, index, zone)
    local id = info.questID
    local q = {
        id = id,
        zone = zone,
        title = info.title or ("Quest " .. id),
        level = info.level or 0,
        objectives = Objectives(id),
    }
    local tag = Call(C_QuestLog.GetQuestTagInfo, id)
    if type(tag) == "table" and type(tag.tagName) == "string" and tag.tagName ~= "" then q.tag = tag.tagName end
    q.complete = Call(C_QuestLog.IsComplete, id) and true or false
    q.index = index
    -- The item the quest has you use (Yeh'kinya's Bramble and the like).
    local link, texture, charges, showWhenComplete = Call(GetQuestLogSpecialItemInfo, index)
    if type(link) == "string" and texture and (not q.complete or showWhenComplete) then
        q.item = { link = link, texture = texture, charges = charges }
    end
    if #q.objectives == 0 then
        local _, objectivesText = Call(GetQuestLogQuestText, index)
        q.text = objectivesText
    end
    return q
end

-- splitFocus: the focused quest goes in data.focus (the focus box) rather than
-- in its zone; the compact layout keeps it in its zone, marked.
local function Collect(splitFocus)
    local api = C_QuestLog
    local entries, numQuests = Call(api.GetNumQuestLogEntries)
    if not entries then return nil end
    local data = {
        groups = {},
        total = 0,
        numQuests = numQuests or 0,
        max = Call(api.GetMaxNumQuestsCanAccept) or MAX_QUESTLOG_QUESTS or 20,
    }
    local focusID = FocusID()
    local byZone = {}
    local zone = OTHER or "Other"
    for index = 1, entries do
        local info = Call(api.GetInfo, index)
        if type(info) == "table" then
            if info.isHeader then
                zone = info.title or zone
            elseif type(info.questID) == "number" and info.questID > 0
                and not info.isHidden and not info.isTask and not info.isBounty then
                local id = info.questID
                if id == focusID or IsWatched(id) then
                    local q = BuildQuest(info, index, zone)
                    q.focused = id == focusID
                    data.total = data.total + 1
                    if q.focused then data.hasFocus = true end
                    if q.focused and splitFocus then
                        data.focus = q
                    else
                        local group = byZone[zone]
                        if not group then
                            group = { zone = zone, quests = {} }
                            byZone[zone] = group
                            data.groups[#data.groups + 1] = group
                        end
                        group.quests[#group.quests + 1] = q
                    end
                end
            end
        end
    end
    -- A focused quest that has left the log (turned in, abandoned) stops being the focus.
    if focusID and not data.hasFocus then DB().focus[CharKey()] = nil end
    -- The zone you are in comes first.
    local here = Call(GetRealZoneText)
    for i, group in ipairs(data.groups) do
        if group.zone == here and i > 1 then
            table.remove(data.groups, i)
            table.insert(data.groups, 1, group)
            break
        end
    end
    return data
end

---------------------------------------------------------------------------
-- Actions
---------------------------------------------------------------------------

local Schedule

local function SetFocus(id)
    DB().focus[CharKey()] = id
    -- Also the game's own super-track, so the map and the waypoint arrow follow it.
    if C_SuperTrack and C_SuperTrack.SetSuperTrackedQuestID then
        Call(C_SuperTrack.SetSuperTrackedQuestID, id or 0)
    end
    Schedule()
end

local function ToggleFocus(id)
    SetFocus(FocusID() ~= id and id or nil)
end

local function Untrack(id)
    if id == FocusID() then SetFocus(nil) end
    if C_QuestLog.RemoveQuestWatch then Call(C_QuestLog.RemoveQuestWatch, id) end
    Schedule()
end

local function OpenQuest(id)
    if QuestMapFrame_OpenToQuestDetails then
        Call(QuestMapFrame_OpenToQuestDetails, id)
    elseif ToggleQuestLog then
        Call(ToggleQuestLog)
    end
end

-- Walks every real quest in the log with the zone header it sits under.
local function EachQuest(fn)
    local api = C_QuestLog
    local entries = Call(api.GetNumQuestLogEntries)
    if not entries then return end
    local zone = OTHER or "Other"
    for index = 1, entries do
        local info = Call(api.GetInfo, index)
        if type(info) == "table" then
            if info.isHeader then
                zone = info.title or zone
            elseif type(info.questID) == "number" and info.questID > 0
                and not info.isHidden and not info.isTask and not info.isBounty then
                fn(info.questID, zone)
            end
        end
    end
end

-- Tracks every quest in this zone and untracks all the others. A focused
-- quest elsewhere stops being the focus.
local function TrackOnlyZone(zone)
    local focus = FocusID()
    local clearFocus = false
    EachQuest(function(id, questZone)
        local watched = IsWatched(id)
        if questZone == zone then
            if not watched then Call(C_QuestLog.AddQuestWatch, id) end
        else
            if watched then Call(C_QuestLog.RemoveQuestWatch, id) end
            if id == focus then clearFocus = true end
        end
    end)
    DB().zones[zone] = nil -- and show it unfolded
    if clearFocus then SetFocus(nil) else Schedule() end
end

local function TrackAll()
    EachQuest(function(id)
        if not IsWatched(id) then Call(C_QuestLog.AddQuestWatch, id) end
    end)
    Schedule()
end

-- Untracks every quest in this zone; the zone then leaves the tracker. A
-- focused quest in it stops being the focus.
local function UntrackZone(zone)
    local focus = FocusID()
    local clearFocus = false
    EachQuest(function(id, questZone)
        if questZone == zone then
            if IsWatched(id) then Call(C_QuestLog.RemoveQuestWatch, id) end
            if id == focus then clearFocus = true end
        end
    end)
    if clearFocus then SetFocus(nil) else Schedule() end
end

local function ShowZoneMenu(owner, zone)
    if not (MenuUtil and MenuUtil.CreateContextMenu) then return end
    MenuUtil.CreateContextMenu(owner, function(_, root)
        root:CreateButton("Track only this zone", function() TrackOnlyZone(zone) end)
        root:CreateButton("Untrack this zone", function() UntrackZone(zone) end)
        root:CreateButton("Track all quests", TrackAll)
    end)
end

local function ShowMenu(owner, id)
    if not (MenuUtil and MenuUtil.CreateContextMenu) then return end
    MenuUtil.CreateContextMenu(owner, function(_, root)
        root:CreateButton(FocusID() == id and "Remove focus" or "Focus", function() ToggleFocus(id) end)
        root:CreateButton("Untrack", function() Untrack(id) end)
        root:CreateButton("Show in quest log", function() OpenQuest(id) end)
    end)
end

---------------------------------------------------------------------------
-- Drawing helpers: lines, small icon buttons
---------------------------------------------------------------------------

local function Line(frame, x1, y1, x2, y2, color, thickness)
    local line = frame:CreateLine(nil, "ARTWORK")
    line:SetThickness(thickness or 1.5)
    line:SetColorTexture(color[1], color[2], color[3], color[4] or 1)
    line:SetStartPoint("TOPLEFT", frame, x1, y1)
    line:SetEndPoint("TOPLEFT", frame, x2, y2)
    return line
end

local function SmallButton(parent, size, tooltip)
    local b = CreateFrame("Button", nil, parent)
    b:SetSize(size, size)
    b.bg = b:CreateTexture(nil, "BACKGROUND")
    b.bg:SetAllPoints()
    b.bg:SetColorTexture(unpack(C.button))
    b:SetScript("OnEnter", function(self)
        self.bg:SetColorTexture(unpack(C.buttonHover))
        local text = type(tooltip) == "function" and tooltip(self) or tooltip
        if text then
            GameTooltip:SetOwner(self, "ANCHOR_TOP")
            GameTooltip:SetText(text)
            GameTooltip:Show()
        end
    end)
    b:SetScript("OnLeave", function(self)
        self.bg:SetColorTexture(unpack(C.button))
        GameTooltip:Hide()
    end)
    return b
end

-- An X across a square button.
local function DrawCross(b, size, color)
    local i = 4
    b.lines = {
        Line(b, i, -i, size - i, -(size - i), color),
        Line(b, size - i, -i, i, -(size - i), color),
    }
end

-- A crosshair: four ticks and a dot.
local function DrawCrosshair(b, size, color)
    local m = size / 2
    b.lines = {
        Line(b, 2, -m, m - 2, -m, color),
        Line(b, m + 2, -m, size - 2, -m, color),
        Line(b, m, -2, m, -(m - 2), color),
        Line(b, m, -(m + 2), m, -(size - 2), color),
    }
    local dot = b:CreateTexture(nil, "ARTWORK")
    dot:SetTexture(WHITE)
    dot:SetSize(2, 2)
    dot:SetPoint("CENTER")
    b.lines[#b.lines + 1] = dot
end

local function TintLines(b, color)
    for _, l in ipairs(b.lines) do
        if l.SetColorTexture and l:GetObjectType() == "Line" then
            l:SetColorTexture(color[1], color[2], color[3], 1)
        else
            l:SetVertexColor(color[1], color[2], color[3], 1)
        end
    end
end

---------------------------------------------------------------------------
-- Hover buttons (Focus, Untrack) on the quest under the mouse
---------------------------------------------------------------------------

local function UpdateHover()
    if not actions then return end
    local over
    if actions:IsShown() and actions:IsMouseOver() then over = hoverQuest end
    if not over then
        for i = 1, used do
            local row = rows[i]
            if row.questID and row:IsVisible() and row:IsMouseOver() then
                over = row.questID
                break
            end
        end
    end
    hoverQuest = over
    local row = over and titleRows[over]
    -- A compact line's badge and status sit where the buttons go: hidden while hovered.
    if covered and covered ~= row then
        covered.right:SetAlpha(1)
        covered.badge:SetAlpha(1)
        covered = nil
    end
    if row and row.compact then
        row.right:SetAlpha(0)
        row.badge:SetAlpha(0)
        covered = row
    end
    if row then
        actions:ClearAllPoints()
        actions:SetPoint("TOPRIGHT", row, "TOPRIGHT", 0, 1)
        TintLines(actions.focus, over == FocusID() and C.gold or C.muted)
        actions:Show()
    else
        actions:Hide()
    end

    -- The zone header under the mouse gets its button where the count was.
    local zoneRow
    if zoneButton:IsShown() and zoneButton:IsMouseOver() then zoneRow = hoverZoneRow end
    if not zoneRow then
        for i = 1, used do
            local r = rows[i]
            if r.kind == "zone" and r:IsVisible() and r:IsMouseOver() then
                zoneRow = r
                break
            end
        end
    end
    if hoverZoneRow and hoverZoneRow ~= zoneRow then hoverZoneRow.right:SetAlpha(1) end
    hoverZoneRow = zoneRow
    if zoneRow then
        zoneRow.right:SetAlpha(0)
        zoneButton:ClearAllPoints()
        zoneButton:SetPoint("RIGHT", zoneRow, "RIGHT", 0, 0)
        zoneButton:Show()
    else
        zoneButton:Hide()
    end
end

local function ScheduleHover() C_Timer.After(0, UpdateHover) end

-- Compact lines leave out objective text, so their tooltip has all of it.
local function ShowQuestTip(row)
    local q = row.tip
    if not q then return end
    GameTooltip:SetOwner(row, "ANCHOR_LEFT")
    GameTooltip:SetText(q.title, 1, 1, 1)
    if q.tag then GameTooltip:AddLine(q.tag, C.tag[1], C.tag[2], C.tag[3]) end
    if q.complete and #q.objectives > 0 then
        GameTooltip:AddLine(READY_TEXT, C.done[1], C.done[2], C.done[3])
    elseif #q.objectives > 0 then
        for _, o in ipairs(q.objectives) do
            GameTooltip:AddDoubleLine(o.text, o.count or "", C.text[1], C.text[2], C.text[3], C.count[1], C.count[2], C.count[3])
        end
    elseif type(q.text) == "string" and q.text ~= "" then
        GameTooltip:AddLine(q.text, C.text[1], C.text[2], C.text[3], true)
    end
    GameTooltip:AddLine("Click: quest log.  Right-click: menu.", 0.5, 0.5, 0.5)
    GameTooltip:Show()
end

local function OnRowEnter(row)
    ScheduleHover()
    ShowQuestTip(row)
end

local function OnRowLeave(row)
    ScheduleHover()
    if row.tip then GameTooltip:Hide() end
end

---------------------------------------------------------------------------
-- Rows: pooled buttons with a left text, a right-aligned count, an optional
-- icon or chevron, or a progress bar.
---------------------------------------------------------------------------

local function OnRowClick(row, button)
    if row.kind == "zone" and button == "RightButton" then
        ShowZoneMenu(row, row.zone)
    elseif row.kind == "zone" then
        local zones = DB().zones
        zones[row.zone] = not zones[row.zone] or nil
        Quests.Refresh()
    elseif row.questID then
        if button == "RightButton" then ShowMenu(row, row.questID) else OpenQuest(row.questID) end
    end
end

local function NewRow()
    local row = CreateFrame("Button", nil, body)
    row:SetFrameLevel(body:GetFrameLevel() + 3)
    row:RegisterForClicks("LeftButtonUp", "RightButtonUp")
    row.left = row:CreateFontString(nil, "OVERLAY")
    row.right = row:CreateFontString(nil, "OVERLAY")
    for _, fs in ipairs({ row.left, row.right }) do
        fs:SetFont(FONT, 11 + FONT_BUMP, "")
        fs:SetShadowOffset(1, -1)
        fs:SetShadowColor(0, 0, 0, 1)
        fs:SetJustifyV("TOP")
    end
    row.left:SetJustifyH("LEFT")
    row.left:SetWordWrap(true)
    row.right:SetJustifyH("RIGHT")
    row.right:SetWordWrap(false)
    row.icon = row:CreateTexture(nil, "ARTWORK")
    row.barBg = row:CreateTexture(nil, "ARTWORK")
    row.barBg:SetTexture(WHITE)
    row.bar = row:CreateTexture(nil, "OVERLAY")
    row.bar:SetTexture(WHITE)
    row.chevron = { row:CreateLine(nil, "ARTWORK"), row:CreateLine(nil, "ARTWORK") }
    for _, l in ipairs(row.chevron) do
        l:SetThickness(1.5)
        l:SetColorTexture(C.zone[1], C.zone[2], C.zone[3], 1)
    end
    -- Compact layout: level column, tag badge ("E", "D"), focus marker.
    row.level = row:CreateFontString(nil, "OVERLAY")
    row.level:SetFont(FONT, 11 + FONT_BUMP, "")
    row.level:SetShadowOffset(1, -1)
    row.level:SetShadowColor(0, 0, 0, 1)
    row.level:SetJustifyH("LEFT")
    row.level:SetWordWrap(false)
    row.badge = CreateFrame("Frame", nil, row, "BackdropTemplate")
    row.badge:SetSize(12, 12)
    row.badge:SetBackdrop({ bgFile = WHITE, edgeFile = WHITE, edgeSize = 1 })
    row.badge:SetBackdropColor(1, 1, 1, 0.05)
    row.badge:SetBackdropBorderColor(1, 1, 1, 0.25)
    row.badge.text = row.badge:CreateFontString(nil, "OVERLAY")
    row.badge.text:SetFont(FONT, 8 + FONT_BUMP, "")
    row.badge.text:SetPoint("CENTER", 0, 0)
    row.badge.text:SetTextColor(unpack(C.count))
    row.marker = row:CreateTexture(nil, "ARTWORK")
    row.marker:SetTexture(WHITE)
    row.marker:SetVertexColor(unpack(C.gold))

    row:SetScript("OnClick", OnRowClick)
    row:SetScript("OnEnter", OnRowEnter)
    row:SetScript("OnLeave", OnRowLeave)
    return row
end

local function Acquire()
    used = used + 1
    local row = rows[used]
    if not row then
        row = NewRow()
        rows[used] = row
    end
    row.kind, row.questID, row.zone, row.tip, row.compact = nil, nil, nil, nil, nil
    row.icon:Hide()
    row.barBg:Hide()
    row.bar:Hide()
    row.right:Hide()
    row.right:SetAlpha(1)
    row.level:Hide()
    row.badge:Hide()
    row.badge:SetAlpha(1)
    row.marker:Hide()
    row.left:Show()
    row.left:SetWordWrap(true)
    row.left:SetText("")
    for _, l in ipairs(row.chevron) do l:Hide() end
    row:Show()
    return row
end

-- Open: a "v". Folded: a ">".
local function PlaceChevron(row, open)
    local a, b = row.chevron[1], row.chevron[2]
    if open then
        a:SetStartPoint("TOPLEFT", row, 1, -3); a:SetEndPoint("TOPLEFT", row, 5, -7)
        b:SetStartPoint("TOPLEFT", row, 5, -7); b:SetEndPoint("TOPLEFT", row, 9, -3)
    else
        a:SetStartPoint("TOPLEFT", row, 3, -1); a:SetEndPoint("TOPLEFT", row, 7, -5)
        b:SetStartPoint("TOPLEFT", row, 7, -5); b:SetEndPoint("TOPLEFT", row, 3, -9)
    end
    a:Show(); b:Show()
end

-- Lays one text row out at y (from the body's top) and returns it with its height.
-- o: left, right, size, color, rightColor, icon, iconSize, chevron (true open /
-- false folded), reserve (room kept free at the right), inset (right padding),
-- maxLines, kind, questID, zone.
local function Fill(y, indent, o)
    local row = Acquire()
    row.kind, row.questID, row.zone = o.kind, o.questID, o.zone
    local width = WIDTH - PAD * 2 - indent - (o.inset or 0)
    row:ClearAllPoints()
    row:SetPoint("TOPLEFT", body, "TOPLEFT", PAD + indent, -y)
    row:SetWidth(width)

    local x = 0
    if o.chevron ~= nil then
        PlaceChevron(row, o.chevron)
        x = ZONE_TEXT_X
    end
    local iconSize = o.iconSize or 12
    if o.icon then
        row.icon:SetTexture(o.icon)
        row.icon:SetSize(iconSize, iconSize)
        row.icon:ClearAllPoints()
        row.icon:SetPoint("TOPLEFT", 0, 0)
        row.icon:Show()
        x = iconSize + 4
    end

    local size = o.size or 11
    local rightWidth = 0
    if o.right and o.right ~= "" then
        local fs = row.right
        fs:SetFont(FONT, size + FONT_BUMP, "")
        fs:SetTextColor(unpack(o.rightColor or C.count))
        fs:SetWidth(0)
        fs:SetText(o.right)
        rightWidth = math.ceil(fs.GetUnboundedStringWidth and fs:GetUnboundedStringWidth() or fs:GetStringWidth()) + 2
        fs:ClearAllPoints()
        fs:SetPoint("TOPRIGHT", 0, 0)
        fs:SetWidth(rightWidth)
        fs:Show()
        rightWidth = rightWidth + 8
    end

    local fs = row.left
    fs:SetFont(FONT, size + FONT_BUMP, "")
    fs:SetTextColor(unpack(o.color or C.text))
    fs:ClearAllPoints()
    fs:SetPoint("TOPLEFT", x, 0)
    fs:SetWidth(math.max(20, width - x - rightWidth - (o.reserve or 0)))
    if fs.SetMaxLines then fs:SetMaxLines(o.maxLines or 0) end
    fs:SetText(o.left or "")

    local h = math.max(fs:GetStringHeight() or size, rightWidth > 0 and row.right:GetStringHeight() or 0, o.icon and iconSize or 0)
    row:SetHeight(h)
    return row, h
end

local function Bar(y, indent, inset, pct, questID)
    local row = Acquire()
    row.kind, row.questID = "bar", questID
    row.left:Hide()
    local width = WIDTH - PAD * 2 - indent - inset
    row:ClearAllPoints()
    row:SetPoint("TOPLEFT", body, "TOPLEFT", PAD + indent, -y)
    row:SetSize(width, 3)
    row.barBg:ClearAllPoints()
    row.barBg:SetAllPoints()
    row.barBg:SetVertexColor(unpack(C.barBg))
    row.barBg:Show()
    row.bar:ClearAllPoints()
    row.bar:SetPoint("TOPLEFT")
    row.bar:SetPoint("BOTTOMLEFT")
    row.bar:SetWidth(math.max(1, width * math.min(1, math.max(0, pct))))
    row.bar:SetVertexColor(unpack(C.gold))
    row.bar:SetShown(pct > 0)
    return y + 3
end

local function Progress(q)
    if q.complete then return 1 end
    local sum, n = 0, 0
    for _, o in ipairs(q.objectives) do
        if type(o.need) == "number" and o.need > 0 then
            sum = sum + math.min(1, (o.have or 0) / o.need)
            n = n + 1
        elseif o.done then
            sum, n = sum + 1, n + 1
        end
    end
    return n > 0 and sum / n or 0
end

-- The objective that only repeats the quest's title ("Ancient Egg" under The
-- Ancient Egg): its count goes on the title line and its own line is left out.
-- Returns its index, or nil.
local function Plain(s)
    -- "The Ancient Egg" and "Ancient Egg" count as the same.
    s = (s or ""):lower():gsub("^%s+", ""):gsub("%s+$", "")
    s = s:gsub("^the%s+", ""):gsub("^an?%s+", "")
    return s
end

local function TitleObjective(q)
    if q.complete then return nil end
    local title = Plain(q.title)
    for i, o in ipairs(q.objectives) do
        if o.count and Plain(o.text) == title then return i end
    end
    return nil
end

-- One quest: its title line, then objectives, "Ready for turn-in" or its
-- objective text when it has no counted objectives. A quest with an item to
-- use keeps a column free at its right for the item's button, centred on its
-- lines. inset: the container's own right padding. Returns the next y.
local function DrawQuest(q, y, indent, inset)
    local room = q.item and (ITEM_SIZE + ITEM_GAP) or 0
    local textInset = inset + room
    local title = q.title
    if q.level > 0 then title = Hex(Difficulty(q.level)) .. "[" .. q.level .. "]|r " .. title end
    if q.tag then title = title .. " " .. Hex(C.tag) .. q.tag .. "|r" end
    local skip = TitleObjective(q)
    local onTitle = skip and q.objectives[skip]
    local row, h = Fill(y, indent, { kind = "title", questID = q.id, left = title, size = 12,
        color = C.title, inset = textInset,
        right = onTitle and onTitle.count, rightColor = onTitle and (onTitle.done and C.done or C.count) })
    titleRows[q.id] = row
    local first, last = row, row
    y = y + h + 1

    if #q.objectives == 0 then
        if type(q.text) == "string" and q.text ~= "" then
            row, h = Fill(y, indent, { questID = q.id, left = q.text, color = C.muted, maxLines = 3, inset = textInset })
            last = row
            y = y + h + 1
        end
    elseif q.complete then
        row, h = Fill(y, indent, { questID = q.id, left = READY_TEXT, color = C.done,
            icon = READY_ICON, iconSize = 11, inset = textInset })
        last = row
        y = y + h + 1
    else
        for i, o in ipairs(q.objectives) do
            if i ~= skip then
                row, h = Fill(y, indent, { questID = q.id, left = o.text, right = o.count,
                    color = o.done and C.muted or C.text, rightColor = o.done and C.done or C.count, inset = textInset })
                last = row
                y = y + h + 1
            end
        end
    end
    if q.item then
        itemRequests[#itemRequests + 1] = { first = first, last = last, q = q, inset = inset, size = ITEM_SIZE }
    end
    return y
end

-- Compact layout: one line per quest, "40  Title  [E] 0/12". The right side is
-- the one objective's count, "turn in" when done, "» Name" for a talk-to
-- quest; quests with several objectives list them below in small text. The
-- focused quest stays in its zone with a gold bar at its left. Returns the next y.
local function DrawQuestCompact(q, y, indent)
    local row = Acquire()
    row.kind, row.questID, row.tip, row.compact = "title", q.id, q, true
    titleRows[q.id] = row
    local first, last = row, row
    local room = q.item and (ITEM_SIZE_COMPACT + ITEM_GAP) or 0
    local width = WIDTH - PAD * 2 - indent - room
    local h = 16
    row:ClearAllPoints()
    row:SetPoint("TOPLEFT", body, "TOPLEFT", PAD + indent, -y)
    row:SetSize(width, h)

    local n = #q.objectives
    -- With several objectives, one that repeats the title has its count on the
    -- quest's line (as a single objective always does) and no line of its own.
    local skip = n > 1 and TitleObjective(q) or nil
    local status, statusColor
    if n == 0 then
        local who = Recipient(q.text)
        if who then status, statusColor = "» " .. who, C.muted end
    elseif q.complete then
        status, statusColor = "|T" .. READY_ICON .. ":10:10:0:-1|t turn in", C.done
    elseif (n == 1 and q.objectives[1].count) or skip then
        local o = q.objectives[skip or 1]
        status, statusColor = o.count, o.done and C.done or C.count
    end

    local right = 0
    if status then
        local fs = row.right
        fs:SetFont(FONT, 11 + FONT_BUMP, "")
        fs:SetTextColor(unpack(statusColor))
        fs:SetWidth(0)
        fs:SetText(status)
        right = math.ceil(fs.GetUnboundedStringWidth and fs:GetUnboundedStringWidth() or fs:GetStringWidth()) + 2
        fs:ClearAllPoints()
        fs:SetPoint("TOPRIGHT", 0, 0)
        fs:SetWidth(right)
        fs:Show()
    end
    if q.tag then
        local badge = row.badge
        badge.text:SetText(q.tag:sub(1, 1):upper())
        badge:ClearAllPoints()
        badge:SetPoint("TOPRIGHT", row, "TOPRIGHT", -(right > 0 and right + 5 or 0), 0)
        badge:Show()
        right = right + (right > 0 and 5 or 0) + 12
    end

    local x = 0
    if q.level > 0 then
        row.level:SetText(tostring(q.level))
        row.level:SetTextColor(unpack(Difficulty(q.level)))
        row.level:ClearAllPoints()
        row.level:SetPoint("TOPLEFT", 0, 0)
        row.level:SetWidth(LEVEL_W)
        row.level:Show()
        x = LEVEL_W
    end

    -- One line: a long title ends in "..." rather than wrapping.
    local fs = row.left
    fs:SetFont(FONT, 11 + FONT_BUMP, "")
    fs:SetTextColor(unpack(C.title))
    fs:SetWordWrap(false)
    if fs.SetMaxLines then fs:SetMaxLines(1) end
    fs:ClearAllPoints()
    fs:SetPoint("TOPLEFT", x, 0)
    fs:SetWidth(math.max(20, width - x - right - (right > 0 and 6 or 0)))
    fs:SetText(q.title)

    if q.focused then
        row.marker:ClearAllPoints()
        row.marker:SetPoint("TOPLEFT", row, "TOPLEFT", -7, 1)
        row.marker:SetSize(2, h + 1)
        row.marker:Show()
    end
    y = y + h + 2

    if n > 1 and not q.complete then
        for i, o in ipairs(q.objectives) do
            if i ~= skip then
                local orow, oh = Fill(y, indent + x, { questID = q.id, left = o.text, right = o.count, size = 10,
                    color = o.done and C.muted or C.text, rightColor = o.done and C.done or C.muted, inset = room })
                last = orow
                y = y + oh + 1
            end
        end
        y = y + 2
    end
    if q.item then
        itemRequests[#itemRequests + 1] = { first = first, last = last, q = q, inset = 0, size = ITEM_SIZE_COMPACT }
    end
    return y
end

---------------------------------------------------------------------------
-- Quest items: a button at the right of the quest, inside the tracker, that
-- uses the item (click it, like the item in your bags). These are secure
-- buttons, which the game lets addons set up, move, show and hide only out of
-- combat: a change during combat waits for it to end. Using them in combat works.
---------------------------------------------------------------------------

local itemButtons = {}
local itemsPending

local function UpdateCooldown(b)
    local start, duration, enable
    if b.index then start, duration, enable = Call(GetQuestLogSpecialItemCooldown, b.index) end
    if start and duration and duration > 0 and enable ~= 0 and enable ~= false then
        b.cooldown:SetCooldown(start, duration)
    elseif b.cooldown.Clear then
        b.cooldown:Clear()
    else
        b.cooldown:Hide()
    end
end

local function ItemButton(i)
    local b = itemButtons[i]
    if b then return b end
    b = CreateFrame("Button", "LuzennaForeverQuestItem" .. i, UIParent, "SecureActionButtonTemplate")
    b:RegisterForClicks("AnyUp", "AnyDown")
    b:SetFrameStrata("MEDIUM")
    local border = b:CreateTexture(nil, "BACKGROUND")
    border:SetPoint("TOPLEFT", -1, 1)
    border:SetPoint("BOTTOMRIGHT", 1, -1)
    border:SetColorTexture(0, 0, 0, 0.9)
    b.icon = b:CreateTexture(nil, "ARTWORK")
    b.icon:SetAllPoints()
    b.icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
    b.count = b:CreateFontString(nil, "OVERLAY")
    b.count:SetFont(FONT, 10 + FONT_BUMP, "OUTLINE")
    b.count:SetPoint("BOTTOMRIGHT", -1, 1)
    b.cooldown = CreateFrame("Cooldown", nil, b, "CooldownFrameTemplate")
    b.cooldown:SetAllPoints()
    b:SetHighlightTexture("Interface\\Buttons\\ButtonHilight-Square", "ADD")
    b:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_LEFT")
        if self.index and GameTooltip.SetQuestLogSpecialItem then
            GameTooltip:SetQuestLogSpecialItem(self.index)
        elseif self.link then
            GameTooltip:SetHyperlink(self.link)
        end
        GameTooltip:Show()
    end)
    b:SetScript("OnLeave", function() GameTooltip:Hide() end)
    itemButtons[i] = b
    return b
end

function Quests.LayoutItems(retried)
    if InCombatLockdown() then itemsPending = true; return end
    itemsPending = false
    local shown = panel and panel:IsShown()
    local left = shown and panel:GetLeft()
    local n, unresolved = 0, shown and not left and #itemRequests > 0
    if left then
        for _, request in ipairs(itemRequests) do
            local top, bottom = request.first:GetTop(), request.last:GetBottom()
            if top and bottom then
                n = n + 1
                local b, item, size = ItemButton(n), request.q.item, request.size
                -- Centred on the quest's lines; on a tall quest, kept near its title.
                local y = math.max((top + bottom) / 2, top - size / 2 - 8)
                b:SetSize(size, size)
                b:ClearAllPoints()
                b:SetPoint("RIGHT", UIParent, "BOTTOMLEFT", left + WIDTH - PAD - request.inset, y)
                b.index, b.link = request.q.index, item.link
                b:SetAttribute("type", "item")
                b:SetAttribute("item", item.link:match("item:%d+") or item.link)
                b.icon:SetTexture(item.texture)
                b.count:SetText(type(item.charges) == "number" and item.charges > 1 and tostring(item.charges) or "")
                UpdateCooldown(b)
                b:Show()
            else
                unresolved = true
            end
        end
    end
    for i = n + 1, #itemButtons do
        itemButtons[i]:Hide()
        itemButtons[i].index = nil
    end
    -- Rows laid out this very frame may not have a position yet: try again next frame.
    if unresolved and not retried then
        C_Timer.After(0, function() Quests.LayoutItems(true) end)
    end
end

function Quests.UpdateItemCooldowns()
    for _, b in ipairs(itemButtons) do
        if b:IsShown() then UpdateCooldown(b) end
    end
end

---------------------------------------------------------------------------
-- Refresh
---------------------------------------------------------------------------

local function SetCollapseIcon(collapsed)
    collapseButton.vertical:SetShown(collapsed and true or false)
end

function Quests.Refresh()
    if not panel then return end
    local db = DB()
    wipe(itemRequests)
    if not db.enabled then panel:Hide(); Quests.LayoutItems(); return end
    local compact = db.compact
    local data = Collect(not compact)
    if not data or data.total == 0 then panel:Hide(); Quests.LayoutItems(); return end

    countText:SetText(compact and tostring(data.numQuests) or (data.numQuests .. "/" .. data.max))
    SetCollapseIcon(db.collapsed)
    used = 0
    wipe(titleRows)
    focusBox:Hide()
    focusClose:Hide()

    local y = 0
    if not db.collapsed then
        y = 2
        local q = data.focus
        if q then
            local top = y
            y = y + 8
            local _, h = Fill(y, 8, { kind = "focus", questID = q.id, left = "FOCUS - " .. q.zone:upper(),
                size = 10, color = C.gold, reserve = 14, inset = 8 })
            y = y + h + 6
            y = DrawQuest(q, y, 8, 8)
            if #q.objectives > 0 then
                y = Bar(y + 3, 8, 8, Progress(q), q.id)
            end
            y = y + 9
            focusBox:ClearAllPoints()
            focusBox:SetPoint("TOPLEFT", body, "TOPLEFT", PAD, -top)
            focusBox:SetSize(WIDTH - PAD * 2, y - top)
            focusBox:Show()
            focusClose:Show()
            y = y + 10
        end

        for _, group in ipairs(data.groups) do
            local folded = db.zones[group.zone]
            local _, h = Fill(y, 0, { kind = "zone", zone = group.zone, left = group.zone:upper(),
                size = 10, color = C.zone,
                rightColor = C.muted, chevron = not folded })
            y = y + h + 3
            if not folded then
                for _, q in ipairs(group.quests) do
                    if compact then
                        y = DrawQuestCompact(q, y, INDENT)
                    else
                        y = DrawQuest(q, y, INDENT, 0) + QUEST_GAP
                    end
                end
            end
            y = y + (compact and 4 or 3)
        end
    end

    for i = used + 1, #rows do rows[i]:Hide() end
    body:SetHeight(math.max(1, y))
    body:SetShown(not db.collapsed)
    panel:SetHeight(HEADER_H + (db.collapsed and 0 or (y + 2)))
    panel:Show()
    UpdateHover()
    Quests.LayoutItems()
end

local pending
Schedule = function()
    if pending then return end
    pending = true
    C_Timer.After(0.1, function()
        pending = false
        Quests.Refresh()
    end)
end

---------------------------------------------------------------------------
-- Blizzard's tracker, hidden while ours is on. The game shows it again on its
-- own (after a loading screen it puts it back in its place on the screen, and
-- shows it), so it is hidden again every time it is shown, rather than once.
-- In combat it can't be hidden (it holds secure quest-item buttons): it is
-- made invisible and hidden for real when combat ends.
---------------------------------------------------------------------------

local BLIZZARD = { "ObjectiveTrackerFrame", "QuestWatchFrame", "WatchFrame" }
local hooked = {}
local blizzardPending

local function WantHidden()
    return ns.db and DB().enabled and DB().hideBlizzard
end

local function Suppress(f)
    if not WantHidden() then return end
    f:SetAlpha(0)
    if InCombatLockdown() then
        blizzardPending = true
    elseif f:IsShown() then
        f:Hide()
    end
end

function Quests.ApplyBlizzard()
    blizzardPending = false
    local hide = WantHidden()
    for _, name in ipairs(BLIZZARD) do
        local f = _G[name]
        if f then
            if not hooked[f] then
                hooked[f] = true
                f:HookScript("OnShow", Suppress)
            end
            if hide then
                Suppress(f)
            else
                f:SetAlpha(1)
                if not f:IsShown() then
                    if InCombatLockdown() then blizzardPending = true else f:Show() end
                end
            end
        end
    end
end

---------------------------------------------------------------------------
-- Frames
---------------------------------------------------------------------------

local function ApplyPosition()
    local db = DB()
    panel:ClearAllPoints()
    if db.x and db.y then
        panel:SetPoint("TOPLEFT", UIParent, "BOTTOMLEFT", db.x, db.y)
    else
        panel:SetPoint("TOPRIGHT", UIParent, "TOPRIGHT", -90, -250)
    end
end

-- Saved as the top-left corner, so the tracker grows downward from where you put it.
local function SavePosition()
    local db = DB()
    db.x, db.y = panel:GetLeft(), panel:GetTop()
end

function Quests.ResetPosition()
    local db = DB()
    db.x, db.y = nil, nil
    if panel then ApplyPosition() end
end

local function Create()
    panel = CreateFrame("Frame", "LuzennaForeverQuestTracker", UIParent, "BackdropTemplate")
    panel:SetWidth(WIDTH)
    panel:SetHeight(HEADER_H)
    panel:SetFrameStrata("LOW")
    panel:SetMovable(true)
    panel:SetClampedToScreen(true)
    panel:SetBackdrop({ bgFile = WHITE, edgeFile = WHITE, edgeSize = 1 })

    -- Header: "Quests 15/20", drag to move, "-" to fold everything.
    local header = CreateFrame("Frame", nil, panel)
    header:SetPoint("TOPLEFT")
    header:SetPoint("TOPRIGHT")
    header:SetHeight(HEADER_H)
    header:EnableMouse(true)
    header:RegisterForDrag("LeftButton")
    header:SetScript("OnDragStart", function() panel:StartMoving() end)
    header:SetScript("OnDragStop", function()
        panel:StopMovingOrSizing()
        SavePosition()
        ApplyPosition()
        Quests.LayoutItems() -- the item buttons follow the tracker
    end)

    local title = header:CreateFontString(nil, "OVERLAY")
    title:SetFont(FONT, 13 + FONT_BUMP, "")
    title:SetShadowOffset(1, -1)
    title:SetTextColor(unpack(C.gold))
    title:SetPoint("LEFT", PAD, -1)
    title:SetText(QUESTS_LABEL or "Quests")

    countText = header:CreateFontString(nil, "OVERLAY")
    countText:SetFont(FONT, 10 + FONT_BUMP, "")
    countText:SetTextColor(unpack(C.muted))
    countText:SetPoint("BOTTOMLEFT", title, "BOTTOMRIGHT", 6, 1)

    collapseButton = CreateFrame("Button", nil, header)
    collapseButton:SetSize(16, 16)
    collapseButton:SetPoint("RIGHT", -8, -1)
    Line(collapseButton, 4, -8, 12, -8, C.muted)
    collapseButton.vertical = Line(collapseButton, 8, -4, 8, -12, C.muted)
    collapseButton:SetScript("OnClick", function()
        DB().collapsed = not DB().collapsed
        Quests.Refresh()
    end)

    body = CreateFrame("Frame", nil, panel)
    body:SetPoint("TOPLEFT", header, "BOTTOMLEFT")
    body:SetWidth(WIDTH)
    body:SetHeight(1)

    focusBox = CreateFrame("Frame", nil, body, "BackdropTemplate")
    focusBox:SetFrameLevel(body:GetFrameLevel() + 1)
    focusBox:SetBackdrop({ bgFile = WHITE, edgeFile = WHITE, edgeSize = 1 })
    focusBox:SetBackdropColor(unpack(C.focusBg))
    focusBox:SetBackdropBorderColor(unpack(C.focusBorder))
    focusBox:Hide()

    focusClose = SmallButton(body, 14, "Remove focus")
    focusClose:SetFrameLevel(body:GetFrameLevel() + 6)
    focusClose:SetPoint("TOPRIGHT", focusBox, "TOPRIGHT", -5, -6)
    focusClose.bg:SetColorTexture(0, 0, 0, 0)
    focusClose:SetScript("OnLeave", function(self) self.bg:SetColorTexture(0, 0, 0, 0); GameTooltip:Hide() end)
    DrawCross(focusClose, 14, C.muted)
    focusClose:SetScript("OnClick", function() SetFocus(nil) end)

    -- The hover buttons: Focus (crosshair) and Untrack (X).
    actions = CreateFrame("Frame", nil, body)
    actions:SetSize(ACTIONS_W - 2, 16)
    actions:SetFrameLevel(body:GetFrameLevel() + 6)
    actions:Hide()
    actions:SetScript("OnLeave", ScheduleHover)
    -- A dark backing, since the buttons sit over the end of the title's text.
    local backing = actions:CreateTexture(nil, "BACKGROUND")
    backing:SetPoint("TOPLEFT", -3, 2)
    backing:SetPoint("BOTTOMRIGHT", 2, -2)
    backing:SetColorTexture(0.05, 0.06, 0.08, 0.92)

    actions.untrack = SmallButton(actions, 16, "Untrack")
    actions.untrack:SetPoint("RIGHT")
    DrawCross(actions.untrack, 16, C.muted)
    actions.untrack:SetScript("OnClick", function() if hoverQuest then Untrack(hoverQuest) end end)

    actions.focus = SmallButton(actions, 16, function() return hoverQuest == FocusID() and "Remove focus" or "Focus" end)
    actions.focus:SetPoint("RIGHT", actions.untrack, "LEFT", -2, 0)
    DrawCrosshair(actions.focus, 16, C.muted)
    actions.focus:SetScript("OnClick", function() if hoverQuest then ToggleFocus(hoverQuest) end end)

    -- On a zone header: track only this zone (a funnel).
    zoneButton = SmallButton(body, 14, "Track only this zone\n|cff999999Untracks the quests in every other zone.|r")
    zoneButton:SetFrameLevel(body:GetFrameLevel() + 6)
    zoneButton:Hide()
    Line(zoneButton, 3, -4, 11, -4, C.muted)
    Line(zoneButton, 3, -4, 6, -8, C.muted)
    Line(zoneButton, 11, -4, 8, -8, C.muted)
    Line(zoneButton, 6, -8, 8, -8, C.muted)
    Line(zoneButton, 7, -8, 7, -11, C.muted, 2)
    zoneButton:SetScript("OnClick", function()
        if hoverZoneRow and hoverZoneRow.zone then TrackOnlyZone(hoverZoneRow.zone) end
    end)

    for _, b in ipairs({ actions.untrack, actions.focus, zoneButton }) do
        b:HookScript("OnLeave", ScheduleHover)
    end

    ApplyPosition()
    Quests.ApplyBackground()
end

---------------------------------------------------------------------------
-- Background colour and opacity (settings). At 0% there is no background or
-- border at all; the border fades in with the background.
---------------------------------------------------------------------------

function Quests.ApplyBackground()
    if not panel then return end
    local db = DB()
    local c, alpha = db.bg, db.bgAlpha or 0
    panel:SetBackdropColor(c.r, c.g, c.b, alpha)
    panel:SetBackdropBorderColor(1, 1, 1, math.min(0.07, alpha * 0.08))
end

function Quests.PickBackgroundColor()
    local c = DB().bg
    local before = { r = c.r, g = c.g, b = c.b }
    local function Set(r, g, b)
        c.r, c.g, c.b = r, g, b
        Quests.ApplyBackground()
    end
    local function OnChange() Set(ColorPickerFrame:GetColorRGB()) end
    local function OnCancel() Set(before.r, before.g, before.b) end
    if ColorPickerFrame.SetupColorPickerAndShow then
        ColorPickerFrame:SetupColorPickerAndShow({
            r = c.r, g = c.g, b = c.b, hasOpacity = false,
            swatchFunc = OnChange, cancelFunc = OnCancel,
        })
    else
        ColorPickerFrame.hasOpacity = false
        ColorPickerFrame.func = OnChange
        ColorPickerFrame.cancelFunc = OnCancel
        ColorPickerFrame:SetColorRGB(c.r, c.g, c.b)
        ShowUIPanel(ColorPickerFrame)
    end
    if (DB().bgAlpha or 0) == 0 then
        print("|cff66ccffLuzennaForever:|r the background opacity is 0%, so raise it to see the colour.")
    end
end

---------------------------------------------------------------------------
-- Init (called by Core at login)
---------------------------------------------------------------------------

function Quests.Apply()
    if not panel then return end
    Quests.ApplyBlizzard()
    Quests.Refresh()
end

function Quests.Init()
    if not (C_QuestLog and C_QuestLog.GetInfo and C_QuestLog.GetNumQuestLogEntries) then
        print("|cffff8800LuzennaForever:|r this client has no C_QuestLog.GetInfo; the quest tracker is off.")
        return
    end
    Create()

    local events = CreateFrame("Frame")
    for _, event in ipairs({
        "QUEST_LOG_UPDATE", "QUEST_WATCH_LIST_CHANGED", "QUEST_ACCEPTED", "QUEST_REMOVED",
        "QUEST_TURNED_IN", "PLAYER_LEVEL_UP", "ZONE_CHANGED_NEW_AREA", "PLAYER_REGEN_ENABLED",
        "PLAYER_ENTERING_WORLD", "LOADING_SCREEN_DISABLED", "BAG_UPDATE_COOLDOWN", "BAG_UPDATE_DELAYED",
    }) do
        pcall(events.RegisterEvent, events, event)
    end
    pcall(events.RegisterUnitEvent, events, "UNIT_QUEST_LOG_CHANGED", "player")
    events:SetScript("OnEvent", function(_, event)
        if event == "PLAYER_REGEN_ENABLED" then
            if blizzardPending then Quests.ApplyBlizzard() end
            if itemsPending then Quests.LayoutItems() end
            return
        end
        if event == "BAG_UPDATE_COOLDOWN" then
            Quests.UpdateItemCooldowns()
            return
        end
        if event == "PLAYER_ENTERING_WORLD" or event == "LOADING_SCREEN_DISABLED" then
            -- After a boat, portal or instance: hide the game's tracker again, now and
            -- once more a moment later, after the game has finished laying the screen out.
            Quests.ApplyBlizzard()
            C_Timer.After(1, Quests.ApplyBlizzard)
        end
        Schedule()
    end)

    Quests.ApplyBlizzard()
    Quests.Refresh()
end
