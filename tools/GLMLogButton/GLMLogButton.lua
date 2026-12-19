-- GLM Log Button
-- LOG button: left-click toggle combat logging, right-click toggle auto mode.
-- LOOT button: click to enable/disable loot recording. Stopping pops up the
-- recorded loot as copyable CSV text, so no /reload is needed.
-- Slash: /glmlog on | off | auto | loot | loot export | loot clear
-- Auto mode starts logging when you enter a dungeon/raid and stops when you leave.

local DB
local startedByAuto = false
local stopTimer = nil

local function Print(msg)
    print("|cff33ff99GLM Log:|r " .. msg)
end

local function IsLogging()
    return LoggingCombat()
end

local function EnsureAdvanced()
    if GetCVar("advancedCombatLogging") ~= "1" then
        SetCVar("advancedCombatLogging", "1")
        Print("Advanced Combat Logging turned ON (needed for full analysis).")
    end
end

local button = CreateFrame("Button", "GLMLogButtonFrame", UIParent, "BackdropTemplate")
button:SetSize(86, 30)
button:SetMovable(true)
button:EnableMouse(true)
button:RegisterForDrag("LeftButton")
button:RegisterForClicks("LeftButtonUp", "RightButtonUp")
button:SetBackdrop({
    bgFile = "Interface\\Buttons\\WHITE8x8",
    edgeFile = "Interface\\Buttons\\WHITE8x8",
    edgeSize = 1,
})
button:SetBackdropColor(0, 0, 0, 0.65)
button:SetBackdropBorderColor(1, 1, 1, 0.5)
local label = button:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
label:SetPoint("CENTER")
local justDragged = false
button:SetScript("OnDragStart", function(self)
    justDragged = true
    self:StartMoving()
end)
button:SetScript("OnDragStop", function(self)
    self:StopMovingOrSizing()
    local point, _, relPoint, x, y = self:GetPoint()
    DB.point, DB.relPoint, DB.x, DB.y = point, relPoint, x, y
end)

local lootLabel
local function Refresh()
    if lootLabel and DB then
        lootLabel:SetText(DB.lootOn and "|cff33ff99● LOOT REC|r" or "LOOT OFF")
    end
    if IsLogging() then
        label:SetText("|cffff3333● REC|r LOG ON")
        button:SetBackdropBorderColor(1, 0.2, 0.2, 1)
    else
        label:SetText("LOG OFF" .. (DB and DB.auto and " (auto)" or ""))
        button:SetBackdropBorderColor(1, 1, 1, 0.5)
    end
end

local function StartLogging(byAuto)
    EnsureAdvanced()
    if not IsLogging() then
        LoggingCombat(true)
        startedByAuto = byAuto and true or false
        Print("Combat logging ON" .. (byAuto and " (auto)" or "") .. ". File: Logs/WoWCombatLog.txt")
    end
    Refresh()
end

local function StopLogging()
    if IsLogging() then
        LoggingCombat(false)
        Print("Combat logging OFF. Run the companion watcher / upload the log to the platform.")
    end
    startedByAuto = false
    Refresh()
end

button:SetScript("OnClick", function(self, mouseButton)
    if justDragged then justDragged = false; return end -- a drag is not a click
    if mouseButton == "RightButton" then
        DB.auto = not DB.auto
        Print("Auto mode " .. (DB.auto and "ON: logging starts in dungeons/raids." or "OFF."))
        Refresh()
    else
        if IsLogging() then StopLogging() else StartLogging(false) end
    end
end)
button:SetScript("OnEnter", function(self)
    GameTooltip:SetOwner(self, "ANCHOR_TOP")
    GameTooltip:SetText("GLM Log Button")
    GameTooltip:AddLine("Left-click: start/stop combat log", 1, 1, 1)
    GameTooltip:AddLine("Right-click: auto mode on/off", 1, 1, 1)
    GameTooltip:AddLine("Drag: move button", 1, 1, 1)
    GameTooltip:Show()
end)
button:SetScript("OnLeave", function() GameTooltip:Hide() end)

local function InInstance()
    local inInstance, instanceType = IsInInstance()
    return inInstance and (instanceType == "party" or instanceType == "raid")
end

-- Loot automation: record rare+ loot received by anyone in the group while
-- in a dungeon/raid, from the loot chat messages. Entries land in
-- Stopping recording with the LOOT button pops the entries up as copyable
-- CSV (no /reload needed). They also persist in SavedVariables for the
-- companion script as a backup route.
-- Each entry: time|zone|player|itemID|itemName|quality
local function RecordLoot(msg)
    if not DB or not DB.lootOn or not InInstance() then return end
    local itemLink = msg:match("(|c%x+|Hitem:.-|h%[.-%]|h|r)")
    if not itemLink then return end
    local itemID = tonumber(itemLink:match("Hitem:(%d+)"))
    local itemName = itemLink:match("%[(.-)%]")
    local _, _, quality = GetItemInfo(itemID or 0)
    if quality and quality < 3 then return end -- rare and above only
    local player = msg:match("^([^%s]+) receives loot:") or msg:match("^([^%s]+) receive loot:")
    if msg:match("^You receive") then player = UnitName("player") end
    if not player then return end
    DB.loot = DB.loot or {}
    local zone = GetRealZoneText() or ""
    table.insert(DB.loot, string.format("%s|%s|%s|%d|%s|%d",
        date("%Y-%m-%d %H:%M:%S"), zone, player, itemID or 0, itemName or "?", quality or -1))
    Print("Loot recorded: " .. player .. " - " .. (itemName or "?"))
end


-- Export popup: copyable CSV, no /reload needed.
local exportFrame = CreateFrame("Frame", "GLMLogExportFrame", UIParent, "BackdropTemplate")
exportFrame:SetSize(560, 320)
exportFrame:SetPoint("CENTER")
exportFrame:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8x8", edgeFile = "Interface\\Buttons\\WHITE8x8", edgeSize = 1 })
exportFrame:SetBackdropColor(0, 0, 0, 0.9)
exportFrame:SetMovable(true); exportFrame:EnableMouse(true); exportFrame:RegisterForDrag("LeftButton")
exportFrame:SetScript("OnDragStart", function(self) self:StartMoving() end)
exportFrame:SetScript("OnDragStop", function(self) self:StopMovingOrSizing() end)
local exportTitle = exportFrame:CreateFontString(nil, "OVERLAY", "GameFontNormal")
exportTitle:SetPoint("TOP", 0, -10)
exportTitle:SetText("GLM Loot Export - Ctrl+C to copy, paste into the platform")
local exportBox = CreateFrame("EditBox", nil, exportFrame)
exportBox:SetMultiLine(true)
exportBox:SetFontObject("ChatFontNormal")
exportBox:SetPoint("TOPLEFT", 12, -36)
exportBox:SetPoint("BOTTOMRIGHT", -12, 40)
exportBox:SetAutoFocus(false)
local closeBtn = CreateFrame("Button", nil, exportFrame, "UIPanelButtonTemplate")
closeBtn:SetSize(90, 24); closeBtn:SetPoint("BOTTOM", 0, 8); closeBtn:SetText("Close")
closeBtn:SetScript("OnClick", function() exportFrame:Hide() end)
exportFrame:Hide()

local function ShowLootExport()
    local lines = { "datetime,zone,player,item_id,item_name,quality" }
    for _, e in ipairs(DB.loot or {}) do
        local dt, zone, player, id, name, q = e:match("^(.-)|(.-)|(.-)|(.-)|(.-)|(.-)$")
        table.insert(lines, string.format('"%s","%s","%s",%s,"%s",%s', dt, zone, player, id, name, q))
    end
    exportBox:SetText(table.concat(lines, "\n"))
    exportFrame:Show()
    exportBox:SetFocus()
    exportBox:HighlightText()
end

-- LOOT button under the LOG button: click enables/disables loot recording.
local lootButton = CreateFrame("Button", "GLMLogLootButtonFrame", UIParent, "BackdropTemplate")
lootButton:SetSize(86, 30)
lootButton:SetPoint("TOP", button, "BOTTOM", 0, -2)
lootButton:RegisterForClicks("LeftButtonUp", "RightButtonUp")
lootButton:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8x8", edgeFile = "Interface\\Buttons\\WHITE8x8", edgeSize = 1 })
lootButton:SetBackdropColor(0, 0, 0, 0.65)
lootButton:SetBackdropBorderColor(1, 1, 1, 0.5)
lootLabel = lootButton:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
lootLabel:SetPoint("CENTER")
lootButton:SetScript("OnClick", function(self, mouseButton)
    if mouseButton == "RightButton" then
        ShowLootExport()
        return
    end
    DB.lootOn = not DB.lootOn
    if DB.lootOn then
        Print("Loot recording ON. Rare+ group loot in dungeons/raids will be recorded.")
    else
        local n = DB.loot and #DB.loot or 0
        Print("Loot recording OFF. " .. n .. " entries - copy them from the popup.")
        if n > 0 then ShowLootExport() end
    end
    Refresh()
end)
lootButton:SetScript("OnEnter", function(self)
    GameTooltip:SetOwner(self, "ANCHOR_TOP")
    GameTooltip:SetText("GLM Loot Recording")
    GameTooltip:AddLine("Click: enable/disable loot recording", 1, 1, 1)
    GameTooltip:AddLine("Stopping pops up copyable CSV - no /reload", 1, 1, 1)
    GameTooltip:AddLine("Right-click: show export popup again", 1, 1, 1)
    GameTooltip:Show()
end)
lootButton:SetScript("OnLeave", function() GameTooltip:Hide() end)

local frame = CreateFrame("Frame")
frame:RegisterEvent("ADDON_LOADED")
frame:RegisterEvent("PLAYER_ENTERING_WORLD")
frame:RegisterEvent("ZONE_CHANGED_NEW_AREA")
frame:RegisterEvent("CHAT_MSG_LOOT")
frame:SetScript("OnEvent", function(self, event, arg1)
    if event == "CHAT_MSG_LOOT" then
        RecordLoot(arg1 or "")
    elseif event == "ADDON_LOADED" and arg1 == "GLMLogButton" then
        GLMLogButtonDB = GLMLogButtonDB or { auto = true, lootOn = true, point = "CENTER", relPoint = "CENTER", x = 0, y = 220 }
        DB = GLMLogButtonDB
        if DB.lootOn == nil then DB.lootOn = true end
        button:SetPoint(DB.point or "CENTER", UIParent, DB.relPoint or "CENTER", DB.x or 0, DB.y or 220)
        Refresh()
        Print("Loaded. Left-click the LOG button, or /glmlog. Auto mode is " .. (DB.auto and "ON." or "OFF."))
    elseif DB and DB.auto then
        if InInstance() then
            if stopTimer then stopTimer:Cancel(); stopTimer = nil end
            StartLogging(true)
        elseif startedByAuto and IsLogging() then
            -- linger a few seconds so closing events land in the log
            if stopTimer then stopTimer:Cancel() end
            stopTimer = C_Timer.NewTimer(5, function() StopLogging() end)
        end
    end
end)

SLASH_GLMLOG1 = "/glmlog"
SlashCmdList["GLMLOG"] = function(msg)
    msg = (msg or ""):lower():gsub("^%s+", ""):gsub("%s+$", "")
    if msg == "on" then
        StartLogging(false)
    elseif msg == "off" then
        StopLogging()
    elseif msg == "auto" then
        DB.auto = not DB.auto
        Print("Auto mode " .. (DB.auto and "ON." or "OFF."))
        Refresh()
    elseif msg == "loot" then
        local n = DB.loot and #DB.loot or 0
        Print(n .. " loot entries recorded. Click LOOT to stop and copy, or /glmlog loot export.")
    elseif msg == "loot export" then
        ShowLootExport()
    elseif msg == "loot clear" then
        DB.loot = {}
        Print("Loot entries cleared.")
    else
        Print("Logging is " .. (IsLogging() and "ON" or "OFF") .. ", auto mode " .. (DB.auto and "ON" or "OFF") .. ". Commands: /glmlog on|off|auto")
        Refresh()
    end
end
