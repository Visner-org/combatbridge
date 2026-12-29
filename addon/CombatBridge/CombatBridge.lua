-----------------------------------------------------------------------------------------------
-- CombatBridge: a damage meter for WildStar. Meter only: it sends nothing out of the game.
-----------------------------------------------------------------------------------------------

require "Window"
require "GameLib"
require "Unit"
require "CombatFloater"

local CombatBridge = {}

local VERSION = "0.1.4" -- also in toc.xml and backend/__init__.py
-- A line only you see. Print() would show it red, as [Debug]; the game's own replies are light blue
local function say(text)
    local ok = ChatSystemLib and ChatSystemLib.ChatChannel_Command and pcall(function()
        ChatSystemLib.PostOnChannel(ChatSystemLib.ChatChannel_Command, text, "")
    end)
    if not ok and Print then Print(text) end
end

local METER_MAX_ROWS = 20
local METER_ROW_H    = 22
local METER_BAR_MIN_W = 16
local METER_MENU_H   = 25
local METER_MENU_MAX = 8
local REPORT_ROWS     = 5
local REPORT_WAIT_SEC = 5
local METER_ROW_GAP  = 2
local METER_IDLE_SEC = 6.0
local METER_LULL_SEC = 60.0 -- a quiet spell this long doesn't end a fight while you're still in combat
local CAST_FRESH_SEC  = 0.3 -- a cast seen this recently was still going when the stun landed
local STUN_HIT_SEC    = 0.5
local SAME_STOP_SEC   = 1.0 -- one stopped cast can be reported more than once
local FOE_FORGET_SEC  = 10.0
local METER_OFFSETS  = { -330, -150, -36, 150 } -- same as MeterForm in the XML

-- WildStar's own class colors (ClassWarrior and so on), slightly see-through
local CLASS_BAR_COLORS = {
    [1] = "e6fe2f30", -- Warrior
    [2] = "e6f3c239", -- Engineer
    [3] = "e601bfe0", -- Esper
    [4] = "e644ee53", -- Medic
    [5] = "e64640e8", -- Stalker
    [6] = "e6e47b41", -- Spellslinger
}

-- Crowd control that stops a cast. Roots, snares, taunts and the like don't.
local STOPS_CASTS = {}
for _, name in ipairs({ "Stun", "Sleep", "Silence", "Polymorph", "Fear", "Hold", "Knockdown", "Disorient", "Disable",
    "Blind", "Knockback", "Pushback", "Pull", "PositionSwitch", "Interrupt", "Subdue" }) do
    local eState = Unit and Unit.CodeEnumCCState and Unit.CodeEnumCCState[name]
    if eState then STOPS_CASTS[eState] = true end
end

local function clampInt(v, minV, maxV)
    if type(v) ~= "number" or v ~= v then
        return minV
    end
    v = math.floor(v + 0.5)
    if v < minV then return minV end
    if v > maxV then return maxV end
    return v
end

-- The first n bytes, without cutting an accented letter in half
local function cutText(str, n)
    if #str <= n then return str end
    while n > 0 and string.byte(str, n + 1) >= 128 and string.byte(str, n + 1) < 192 do n = n - 1 end
    return string.sub(str, 1, n)
end

local function isPlayerOrPet(unit)
    if not unit then return false, false end
    if unit.IsThePlayer and unit:IsThePlayer() then
        return true, false
    end
    if unit.GetUnitOwner then
        local owner = unit:GetUnitOwner()
        if owner and owner.IsThePlayer and owner:IsThePlayer() then
            return true, true
        end
    end
    return false, false
end

-- Who an event landed on: isPlayer, isPlayersPet. A pet being hit or killed is not the player.
local function targetIsPlayer(unit)
    local mine, isPet = isPlayerOrPet(unit)
    return mine and not isPet, isPet
end

local function mapClassId(classId)
    if not GameLib or not GameLib.CodeEnumClass then return 0 end
    local c = GameLib.CodeEnumClass
    if classId == c.Warrior then return 1 end
    if classId == c.Engineer then return 2 end
    if classId == c.Esper then return 3 end
    if classId == c.Medic then return 4 end
    if classId == c.Stalker then return 5 end
    if classId == c.Spellslinger then return 6 end
    return 0
end

local function getSpellName(spl)
    if spl and spl.GetName then
        local name = spl:GetName()
        if name and #name > 0 then
            return name
        end
    end
    return "Unknown"
end

local function getUnitName(unit)
    if unit and unit.GetName then
        local name = unit:GetName()
        if name and #name > 0 then
            return name
        end
    end
    return "Environment"
end

local function isPlayerGroupOrPet(unit)
    if not unit then return false, nil, false end
    if unit.IsThePlayer and unit:IsThePlayer() then
        return true, unit, false
    end
    if unit.IsInYourGroup and unit:IsInYourGroup() then
        return true, unit, false
    end
    if unit.GetUnitOwner then
        local owner = unit:GetUnitOwner()
        if owner then
            if (owner.IsThePlayer and owner:IsThePlayer()) or (owner.IsInYourGroup and owner:IsInYourGroup()) then
                return true, owner, true
            end
        end
    end
    return false, nil, false
end

local function gameNow()
    return GameLib and GameLib.GetGameTime and GameLib.GetGameTime() or 0
end

local function unitKey(unit)
    return unit.GetId and unit:GetId() or unit
end

local function formatCompact(n)
    if not n or n <= 0 then return "0" end
    if n >= 1000000 then
        return string.format("%.2fM", n / 1000000.0)
    elseif n >= 10000 then
        return string.format("%.1fk", n / 1000.0)
    elseif n >= 1000 then
        return string.format("%.2fk", n / 1000.0)
    end
    return tostring(math.floor(n + 0.5))
end

-- "1. Name", with the name shortened until it fits in this many pixels
local function fitName(prefix, name, font, room)
    local text, len = prefix .. name, #name
    while len > 1 and Apollo.GetTextWidth(font, text) > room do
        len = len - 1
        text = prefix .. cutText(name, len) .. "."
    end
    return text
end

-----------------------------------------------------------------------------------------------
-- Addon Lifecycle
-----------------------------------------------------------------------------------------------

function CombatBridge:new(o)
    o = o or {}
    setmetatable(o, self)
    self.__index = self
    o.nTickMs = 50
    -- In-game Damage Meter state
    o.bMeterVisible = true
    o.strMeterMode = "dps" -- dps | skills | hps | taken | armor
    o.tMeterOffsets = nil
    o.bMeterLocked = false
    o.tMeterRows = {}
    o.tStunSpells = {} -- "who:spell" seen stunning or breaking armor
    o.nTicksSinceMeter = 0
    o.tMeter = nil
    return o
end

function CombatBridge:Init()
    Apollo.RegisterAddon(self, false, "", {})
end

function CombatBridge:OnLoad()
    -- Our own rounded bars; without them the meter keeps the plain ones from the XML
    self.bBarSprites = pcall(Apollo.LoadSprites, "CombatBridgeSprites.xml", "CombatBridgeSprites")
    self.xmlDoc = XmlDoc.CreateFromFile("CombatBridge.xml")
    self.xmlDoc:RegisterCallback("OnDocLoaded", self)
end

function CombatBridge:OnSave(eType)
    if eType ~= GameLib.CodeEnumAddonSaveLevel.Account then
        return nil
    end
    local offsets = self.tMeterOffsets
    if self.wndMeter then
        local l, t, r, b = self.wndMeter:GetAnchorOffsets()
        offsets = { l, t, r, b }
    end
    return {
        bMeterVisible = self.bMeterVisible,
        strMeterMode = self.strMeterMode,
        tMeterOffsets = offsets,
        bMeterLocked = self.bMeterLocked,
    }
end

function CombatBridge:OnRestore(eType, tSavedData)
    if eType ~= GameLib.CodeEnumAddonSaveLevel.Account or not tSavedData then
        return
    end
    if type(tSavedData.bMeterVisible) == "boolean" then self.bMeterVisible = tSavedData.bMeterVisible end
    if type(tSavedData.bMeterLocked) == "boolean" then self.bMeterLocked = tSavedData.bMeterLocked end
    if type(tSavedData.strMeterMode) == "string" then self.strMeterMode = tSavedData.strMeterMode end
    if type(tSavedData.tMeterOffsets) == "table" and #tSavedData.tMeterOffsets == 4 then
        self.tMeterOffsets = tSavedData.tMeterOffsets
    end
end

function CombatBridge:OnDocLoaded()
    if not self.xmlDoc or not self.xmlDoc:IsLoaded() then
        return
    end

    self:InitMeterUI()
    self:ResetMeterEncounter()

    -- Hook WildStar CombatLog events
    Apollo.RegisterEventHandler("CombatLogDamage",        "OnCombatLogDamage", self)
    Apollo.RegisterEventHandler("CombatLogHeal",          "OnCombatLogHeal", self)
    -- The game reports these separately; without them a good part of the damage is missing
    Apollo.RegisterEventHandler("CombatLogMultiHit",        "OnCombatLogDamage", self)
    Apollo.RegisterEventHandler("CombatLogReflect",         "OnCombatLogDamage", self)
    Apollo.RegisterEventHandler("CombatLogDamageShields",   "OnCombatLogDamageShields", self)
    Apollo.RegisterEventHandler("CombatLogMultiHitShields", "OnCombatLogDamageShields", self)
    Apollo.RegisterEventHandler("CombatLogTransference",    "OnCombatLogTransference", self)
    Apollo.RegisterEventHandler("CombatLogFallingDamage",   "OnCombatLogFallingDamage", self)
    Apollo.RegisterEventHandler("CombatLogDeflect",         "OnCombatLogDeflect", self)
    Apollo.RegisterEventHandler("CombatLogMultiHeal",       "OnCombatLogHeal", self)
    Apollo.RegisterEventHandler("CombatLogLifeSteal",       "OnCombatLogLifeSteal", self)
    Apollo.RegisterEventHandler("CombatLogInterrupted",   "OnCombatLogInterrupted", self)
    Apollo.RegisterEventHandler("CombatLogCCState",       "OnCombatLogCCState", self)
    Apollo.RegisterEventHandler("UnitEnteredCombat",      "OnUnitEnteredCombat", self)
    Apollo.RegisterSlashCommand("cb", "OnSlashCommand", self)
    Apollo.RegisterSlashCommand("combatbridge", "OnSlashCommand", self)

    Apollo.RegisterEventHandler("CombatBridge_ToggleMeter",     "ToggleMeter", self)
    Apollo.RegisterEventHandler("InterfaceMenuListHasLoaded",   "AddToGameMenu", self)
    self:AddToGameMenu()

    self:RestartTimer()
    say("[CombatBridge] Damage meter ready" .. ". Type /cb for commands.")
end

-----------------------------------------------------------------------------------------------
-- In-Game Damage Meter UI & Tracking
-----------------------------------------------------------------------------------------------

function CombatBridge:InitMeterUI()
    self.wndMeter = Apollo.LoadForm(self.xmlDoc, "MeterForm", nil, self)
    if not self.wndMeter then return end

    if self.tMeterOffsets then
        self.wndMeter:SetAnchorOffsets(
            self.tMeterOffsets[1], self.tMeterOffsets[2],
            self.tMeterOffsets[3], self.tMeterOffsets[4]
        )
    end

    self.wndMeter:SetSizingMinimum(270, 180)
    self.wndMeter:SetSizingMaximum(600, 600)

    self.wndMeterRowList = self.wndMeter:FindChild("RowList")
    self.wndMeterEmpty   = self.wndMeter:FindChild("EmptyLabel")
    self.wndMeterTitle   = self.wndMeter:FindChild("HeaderTitle")
    self.wndMeterTotal   = self.wndMeter:FindChild("HeaderTotal")
    self.wndMeterFooter  = self.wndMeter:FindChild("FooterText")
    self.tMeterTabs = {
        dps    = self.wndMeter:FindChild("TabDps"),
        skills = self.wndMeter:FindChild("TabSkills"),
        hps    = self.wndMeter:FindChild("TabHps"),
        taken  = self.wndMeter:FindChild("TabTaken"),
        armor  = self.wndMeter:FindChild("TabArmor"),
    }

    self.tMeterRows = {}
    for i = 1, METER_MAX_ROWS do
        local row = Apollo.LoadForm(self.xmlDoc, "MeterRowTemplate", self.wndMeterRowList, self)
        local y0 = (i - 1) * (METER_ROW_H + METER_ROW_GAP)
        row:SetAnchorPoints(0, 0, 1, 0)
        row:SetAnchorOffsets(0, y0, 0, y0 + METER_ROW_H)
        row:Show(false)
        self.tMeterRows[i] = {
            wnd   = row,
            fill  = row:FindChild("BarFill"),
            left  = row:FindChild("LeftText"),
            right = row:FindChild("RightText"),
        }
        if self.bBarSprites then
            row:SetSprite("CombatBridgeSprites:BarGroove")
            self.tMeterRows[i].fill:SetSprite("CombatBridgeSprites:BarFill")
            row:FindChild("BarShine"):SetSprite("CombatBridgeSprites:BarShine")
        end
    end

    self.wndMeterMenu = Apollo.LoadForm(self.xmlDoc, "MeterMenu", nil, self)
    self.tMenuButtons = {}
    for i = 1, METER_MENU_MAX do
        local btn = Apollo.LoadForm(self.xmlDoc, "MenuItemTemplate", self.wndMeterMenu:FindChild("MenuItems"), self)
        btn:SetAnchorOffsets(0, (i - 1) * METER_MENU_H, 0, i * METER_MENU_H)
        btn:SetData(i)
        self.tMenuButtons[i] = btn
    end
    self.wndConfirm = Apollo.LoadForm(self.xmlDoc, "ReportConfirm", nil, self)
    self:SetMeterLocked(self.bMeterLocked)
    self:SetMeterMode(self.strMeterMode)
    self.wndMeter:Show(self.bMeterVisible)
    self:BringMeterBack()
end

-- A smaller screen than last time can leave the meter where it can't be reached
function CombatBridge:BringMeterBack()
    local screen = Apollo.GetDisplaySize()
    local l, t, r = self.wndMeter:GetRect()
    if not screen or not l or not t or not r then return end
    local w = math.max(screen.nWidth or 0, screen.nRawWidth or 0)
    local h = math.max(screen.nHeight or 0, screen.nRawHeight or 0)
    if w <= 0 or h <= 0 then return end
    if r < 40 or l > w - 40 or t < -20 or t > h - 20 then self:ResetMeterPosition() end
end

function CombatBridge:ResetMeterPosition()
    if not self.wndMeter then return end
    self.wndMeter:SetAnchorOffsets(unpack(METER_OFFSETS))
    if self.tMeter then self:RefreshMeterUI() end
end

function CombatBridge:ResetMeterEncounter()
    self.tMeter = {
        startedAt   = nil,
        lastEventAt = nil,
        dmgByUnit   = {},
        healByUnit  = {},
        takenByUnit = {},
        mySkills    = {},
        myDmgHits   = 0,
        myDmgCrits  = 0,
        myInterrupts = 0,
        myArmor     = 0,
        controlByUnit = {}, -- armor broken and casts stopped
        dirty       = true,
    }
    self.tFoes = {}       -- enemies your group is hitting, and what they're casting
    self:RefreshMeterUI()
end

function CombatBridge:EnsureMeterEncounter(now)
    if not self.tMeter then
        self:ResetMeterEncounter()
    end
    if self.tMeter.lastEventAt and not self:MeterFightGoesOn(now) then
        self:ResetMeterEncounter()
    end
    if not self.tMeter.startedAt then
        self.tMeter.startedAt = now
        self.tMeter.fightId = math.floor(now) % 65536
    end
    self.tMeter.lastEventAt = now
    self.tMeter.dirty = true
    local player = GameLib.GetPlayerUnit()
    self.tMeter.bInCombat = player and player:IsInCombat() or false
end

-- A boss phase with nothing to hit is still the same fight, as long as you never left combat
function CombatBridge:MeterFightGoesOn(now)
    local m = self.tMeter
    if not m or not m.lastEventAt then return false end
    return (now - m.lastEventAt) <= (m.bInCombat and METER_LULL_SEC or METER_IDLE_SEC)
end

-- Heals only start or extend a fight while you're in combat. Topping up afterwards must not
-- wipe the fight you just finished.
function CombatBridge:MeterAcceptsHeal(now)
    local player = GameLib.GetPlayerUnit()
    if player and player:IsInCombat() then
        self:EnsureMeterEncounter(now)
        return true
    end
    local m = self.tMeter
    if m then m.bInCombat = false end
    if self:MeterFightGoesOn(now) then
        m.dirty = true
        return true
    end
    return false
end

function CombatBridge:RecordMeterEntry(tbl, key, amount, classId, isCrit)
    local entry = tbl[key]
    if not entry then
        entry = { name = key, total = 0, hits = 0, crits = 0, classId = classId or 0 }
        tbl[key] = entry
    end
    entry.total = entry.total + amount
    entry.hits  = entry.hits + 1
    if isCrit then entry.crits = entry.crits + 1 end
    if classId and classId > 0 then entry.classId = classId end
end

function CombatBridge:RecordControl(owner, armor, interrupts)
    self:EnsureMeterEncounter(gameNow())
    local m, name = self.tMeter, getUnitName(owner)
    local entry = m.controlByUnit[name]
    if not entry then
        entry = { name = name, total = 0, hits = 0, crits = 0, armor = 0, interrupts = 0, classId = 0 }
        m.controlByUnit[name] = entry
    end
    entry.armor = entry.armor + armor
    entry.interrupts = entry.interrupts + interrupts
    entry.total = entry.armor + entry.interrupts
    local cid = owner.GetClassId and mapClassId(owner:GetClassId()) or 0
    if cid > 0 then entry.classId = cid end
    if owner.IsThePlayer and owner:IsThePlayer() then
        m.myArmor = m.myArmor + armor
        m.myInterrupts = m.myInterrupts + interrupts
    end
end

function CombatBridge:UpdateMeterTabStyles()
    if not self.tMeterTabs then return end
    for mode, btn in pairs(self.tMeterTabs) do
        if btn then btn:SetCheck(mode == self.strMeterMode) end
    end
end

function CombatBridge:SetMeterMode(mode)
    if self.bSettingTabs then return end -- in case SetCheck counts as a click
    self.strMeterMode = mode
    self.bSettingTabs = true
    self:UpdateMeterTabStyles()
    self.bSettingTabs = false
    if self.tMeter then self.tMeter.dirty = true end
    self:RefreshMeterUI()
end

function CombatBridge:OnMeterTabDps()    self:SetMeterMode("dps") end
function CombatBridge:OnMeterTabSkills() self:SetMeterMode("skills") end
function CombatBridge:OnMeterTabHps()    self:SetMeterMode("hps") end
function CombatBridge:OnMeterTabTaken()  self:SetMeterMode("taken") end
function CombatBridge:OnMeterTabArmor()  self:SetMeterMode("armor") end
function CombatBridge:OnMeterResetBtn()  self:ResetMeterEncounter() end
function CombatBridge:OnMeterCloseBtn()
    self.bMeterVisible = false
    if self.wndMeter then self.wndMeter:Show(false) end
    say("[CombatBridge] Meter hidden. To show it again, click CombatBridge in the game's main menu or type /cb meter.")
end

-- Locked: can't be dragged or resized. Tabs, buttons and the right-click menu still work.
function CombatBridge:SetMeterLocked(locked)
    self.bMeterLocked = locked
    if self.wndMeter then
        self.wndMeter:SetStyle("Moveable", not locked)
        self.wndMeter:SetStyle("Sizable", not locked)
    end
end

function CombatBridge:ToggleMeter()
    self.bMeterVisible = not self.bMeterVisible
    if self.wndMeter then
        self.wndMeter:Show(self.bMeterVisible)
        if self.bMeterVisible then
            self:BringMeterBack()
            self:RefreshMeterUI()
        end
    end
end

-- Puts CombatBridge in the game's own menu, with the other windows
function CombatBridge:AddToGameMenu()
    Event_FireGenericEvent("InterfaceMenuList_NewAddOn", "CombatBridge",
        { "CombatBridge_ToggleMeter", "", self.bBarSprites and "CombatBridgeSprites:MenuIcon" or "" })
end

-- Each line is { text, function, stays open }. A line without a function is grayed out.
function CombatBridge:FillMeterMenu(fnLines)
    self.fnMenuLines = fnLines
    self.tMenuLines = fnLines(self)
    for i, btn in ipairs(self.tMenuButtons) do
        local line = self.tMenuLines[i]
        btn:Show(line ~= nil)
        if line then
            btn:SetText(line[1])
            btn:Enable(line[2] ~= nil)
        end
    end
    self.wndMeterMenu:Move(self.nMenuX, self.nMenuY, self.wndMeterMenu:GetWidth(), self:MenuHeight())
end

function CombatBridge:MenuHeight() return 60 + #self.tMenuLines * METER_MENU_H end

function CombatBridge:OpenMeterMenu(fnLines)
    if not self.wndMeterMenu then return end
    self.tMenuLines = fnLines(self)
    self.wndMeterMenu:Invoke()
    -- At the mouse, but never past the right or bottom of the screen
    local mouse, screen = Apollo.GetMouse(), Apollo.GetDisplaySize()
    self.nMenuX, self.nMenuY = mouse.x - 24, mouse.y - 24
    if screen then
        self.nMenuX = math.max(0, math.min(self.nMenuX, screen.nWidth - self.wndMeterMenu:GetWidth()))
        self.nMenuY = math.max(0, math.min(self.nMenuY, screen.nHeight - self:MenuHeight()))
    end
    self:FillMeterMenu(fnLines)
end

function CombatBridge:OnMeterMenuItem(wndHandler, wndControl)
    if wndHandler ~= wndControl then return end
    local line = self.tMenuLines and self.tMenuLines[wndHandler:GetData()]
    if not line or not line[2] then return end
    if not line[3] then self.wndMeterMenu:Close() end
    line[2](self)
    if line[3] then self:FillMeterMenu(self.fnMenuLines) end
end

function CombatBridge:OnMeterMouseUp(wndHandler, wndControl, eMouseButton)
    if eMouseButton == GameLib.CodeEnumInputMouse.Right then self:OpenMeterMenu(self.OptionLines) end
end

function CombatBridge:OnMeterMenuBtn()   self:OpenMeterMenu(self.OptionLines) end
function CombatBridge:OnMeterReportBtn() self:OpenMeterMenu(self.ReportLines) end

function CombatBridge:OptionLines()
    local lines = {
        { self.bMeterLocked and "Unlock window" or "Lock window", function() self:SetMeterLocked(not self.bMeterLocked) end },
        { "Reset size and position", self.ResetMeterPosition },
        { "Show a test fight", self.InjectTestBurst },
    }
    lines[#lines + 1] = { "Hide meter", self.OnMeterCloseBtn }
    return lines
end

-----------------------------------------------------------------------------------------------
-- Posting the open tab to chat
-----------------------------------------------------------------------------------------------

local function findChannel(eType)
    if not eType then return nil end
    for _, channel in pairs(ChatSystemLib.GetChannels() or {}) do
        if channel:GetType() == eType then return channel end
    end
end

function CombatBridge:ReportLines()
    local inGroup = GroupLib and GroupLib.InGroup()
    local inInstance = inGroup and GroupLib.InInstance and GroupLib.InInstance()
    local function to(label, eType, allowed)
        local channel = allowed and findChannel(eType)
        return { label, channel and function() self:AskToPost(label, channel) end or nil }
    end
    return {
        to("Post to guild chat", ChatSystemLib.ChatChannel_Guild, true),
        to("Post to group chat", inInstance and ChatSystemLib.ChatChannel_Instance or ChatSystemLib.ChatChannel_Party, inGroup),
        to("Say to players nearby", ChatSystemLib.ChatChannel_Say, true),
        { "Show only to me", self.ShowReport },
    }
end

function CombatBridge:ReportText()
    local items, grandTotal, dur, modeLabel = self:MeterView()
    if #items == 0 then return nil end
    if self.strMeterMode == "skills" then
        local player = GameLib.GetPlayerUnit()
        modeLabel = player and getUnitName(player) .. "'s top skills" or "My top skills"
    end
    local lines = { string.format("CombatBridge: %s%s, %.0fs", self.tMeter.bTest and "TEST FIGHT, " or "", modeLabel, dur)
        .. (self.strMeterMode == "armor" and "" or string.format(", %s total", formatCompact(grandTotal))) }
    for i = 1, math.min(REPORT_ROWS, #items) do
        lines[#lines + 1] = string.format("%d. %s  %s", i, items[i].name, self:MeterRowText(items[i], grandTotal, dur))
    end
    return lines
end

function CombatBridge:ReportOrSayWhy()
    local lines = self:ReportText()
    if not lines then say("[CombatBridge] Nothing to report yet: the open tab is empty.") end
    return lines
end

function CombatBridge:ShowReport()
    for _, line in ipairs(self:ReportOrSayWhy() or {}) do say(line) end
end

-- Nothing is posted from here: only the Post button in the window does that
function CombatBridge:AskToPost(label, channel)
    local lines = self:ReportOrSayWhy()
    if not lines or not self.wndConfirm then return end
    self.tPendingReport = { channel = channel, lines = lines }
    self.wndConfirm:FindChild("ConfirmTitle"):SetText(label .. "?")
    self.wndConfirm:FindChild("ConfirmText"):SetText(table.concat(lines, "\n"))
    self.wndConfirm:Invoke()
end

function CombatBridge:OnConfirmCancel()
    self.tPendingReport = nil
    self.wndConfirm:Close()
end

function CombatBridge:OnConfirmPost()
    local report = self.tPendingReport
    self:OnConfirmCancel()
    if not report then return end
    local now = GameLib.GetGameTime()
    if self.nLastReport and now - self.nLastReport < REPORT_WAIT_SEC then
        say("[CombatBridge] Just posted. Wait a few seconds before posting again.")
        return
    end
    self.nLastReport = now
    for _, line in ipairs(report.lines) do report.channel:Send(line) end
end

function CombatBridge:MeterDuration()
    local m = self.tMeter
    local now = gameNow()
    local dur = 1.0
    if m.startedAt and m.lastEventAt then
        local endT = m.lastEventAt
        if (m.bInCombat or (now - m.lastEventAt) < 4.0) and self:MeterFightGoesOn(now) and now > endT then
            endT = now
        end
        dur = math.max(1.0, endT - m.startedAt)
    end
    return dur
end

-- What the open tab shows: the rows, biggest first, their total, the fight's length and the title
function CombatBridge:MeterView()
    local m = self.tMeter
    local dur = self:MeterDuration()

    local sourceTbl, modeLabel, defaultColor
    if self.strMeterMode == "skills" then
        sourceTbl, modeLabel, defaultColor = m.mySkills, "My skills", CLASS_BAR_COLORS[3]
    elseif self.strMeterMode == "hps" then
        sourceTbl, modeLabel, defaultColor = m.healByUnit, "Healing", CLASS_BAR_COLORS[4]
    elseif self.strMeterMode == "taken" then
        sourceTbl, modeLabel, defaultColor = m.takenByUnit, "Damage taken", CLASS_BAR_COLORS[1]
    elseif self.strMeterMode == "armor" then
        sourceTbl, modeLabel, defaultColor = m.controlByUnit, "Armor broken", CLASS_BAR_COLORS[3]
    else
        sourceTbl, modeLabel, defaultColor = m.dmgByUnit, "Damage", CLASS_BAR_COLORS[3]
    end

    local items = {}
    local grandTotal = 0
    for _, entry in pairs(sourceTbl) do
        if entry.total > 0 then
            items[#items + 1] = entry
            grandTotal = grandTotal + entry.total
        end
    end
    table.sort(items, function(a, b) return a.total > b.total end)
    return items, grandTotal, dur, modeLabel, defaultColor
end

-- "246/s  (56%)", for skills "18.9k  (50%, 71% crit)", for armor "3 armor, 1 interrupt"
function CombatBridge:MeterRowText(entry, grandTotal, dur)
    local sharePct = grandTotal > 0 and math.floor((entry.total * 100.0 / grandTotal) + 0.5) or 0
    if self.strMeterMode == "skills" then
        local critP = entry.hits > 0 and math.floor((entry.crits * 100.0 / entry.hits) + 0.5) or 0
        return string.format("%s  (%d%%, %d%% crit)", formatCompact(entry.total), sharePct, critP)
    end
    if self.strMeterMode == "armor" then
        return string.format("%d armor, %d %s", entry.armor, entry.interrupts,
            entry.interrupts == 1 and "interrupt" or "interrupts")
    end
    return string.format("%s/s  (%d%%)", formatCompact(entry.total / dur), sharePct)
end

function CombatBridge:RefreshMeterUI()
    if not self.wndMeter or not self.bMeterVisible or not self.tMeter then return end

    local m = self.tMeter
    local items, grandTotal, dur, modeLabel, defaultColor = self:MeterView()

    if self.wndMeterTitle then
        self.wndMeterTitle:SetText(modeLabel)
    end
    if self.wndMeterTotal then
        self.wndMeterTotal:SetText(#items > 0 and self.strMeterMode ~= "armor" and formatCompact(grandTotal / dur) .. "/s" or "")
    end

    local topVal = (#items > 0 and items[1].total > 0) and items[1].total or 1
    local hasRows = (#items > 0)
    if self.wndMeterEmpty then
        self.wndMeterEmpty:Show(not hasRows)
    end

    -- As many rows as the window has room for, so resizing it shows more or fewer
    local fits = math.floor((self.wndMeterRowList:GetHeight() + METER_ROW_GAP) / (METER_ROW_H + METER_ROW_GAP))
    -- Never narrower than the bar's two rounded ends
    local rowW = math.max(1, self.wndMeterRowList:GetWidth() or 1)
    local minPct = math.min(1.0, (METER_BAR_MIN_W + 2) / rowW)
    local font = self.strMeterMode == "skills" and "CRB_Header10_O" or "CRB_Header11_O" -- skills have more to say
    for i = 1, METER_MAX_ROWS do
        local row = self.tMeterRows[i]
        local entry = i <= fits and items[i] or nil
        if row and entry then
            local pctOfTop = math.max(minPct, math.min(1.0, entry.total / topVal))
            row.fill:SetAnchorPoints(0, 0, pctOfTop, 1)
            row.fill:SetAnchorOffsets(1, 1, -1, -1)
            local barColor = defaultColor
            if (self.strMeterMode == "dps" or self.strMeterMode == "armor") and entry.classId and CLASS_BAR_COLORS[entry.classId] then
                barColor = CLASS_BAR_COLORS[entry.classId]
            end
            row.fill:SetBGColor(barColor)

            local rightStr = self:MeterRowText(entry, grandTotal, dur)
            row.left:SetFont(font)
            row.right:SetFont(font)
            row.right:SetText(rightStr)
            row.left:SetText(fitName(string.format("%d. ", i), entry.name, font,
                rowW - 22 - Apollo.GetTextWidth(font, rightStr)))
            row.wnd:Show(true)
        elseif row then
            row.wnd:Show(false)
        end
    end

    if self.wndMeterFooter then
        local critPct = m.myDmgHits > 0 and math.floor((m.myDmgCrits * 100.0 / m.myDmgHits) + 0.5) or 0
        local start = string.format("%.0fs  |  %s total  |  %d%% crit  |  ",
            m.startedAt and dur or 0, formatCompact(grandTotal), critPct)
        local text = start .. string.format("%d interrupts  |  %d armor broken", m.myInterrupts, m.myArmor)
        if Apollo.GetTextWidth("CRB_InterfaceSmall", text) > (self.wndMeterFooter:GetWidth() or 0) then
            text = start .. string.format("%d int  |  %d armor", m.myInterrupts, m.myArmor)
        end
        self.wndMeterFooter:SetText(text)
    end

    m.dirty = false
end

function CombatBridge:RestartTimer()
    if self.timer then
        self.timer:Stop()
    end
    self.timer = ApolloTimer.Create(self.nTickMs / 1000.0, true, "OnTick", self)
end

function CombatBridge:OnTick()
    -- Refresh in-game damage meter ~4 times per second when visible
    self.nTicksSinceMeter = self.nTicksSinceMeter + 1
    local meterInterval = math.max(2, math.floor(250 / self.nTickMs))
    if self.nTicksSinceMeter >= meterInterval then
        self.nTicksSinceMeter = 0
        local m = self.tMeter
        if self.bMeterVisible and m then
            -- The clock only runs during a fight; one last redraw when it stops
            local now = GameLib and GameLib.GetGameTime and GameLib.GetGameTime() or 0
            local running = m.lastEventAt and self:MeterFightGoesOn(now) or false
            if m.dirty or running or m.bWasRunning then self:RefreshMeterUI() end
            m.bWasRunning = running
        end
    end

    self:WatchCasts()
end

-----------------------------------------------------------------------------------------------
-- WildStar CombatLog Event Handlers
-----------------------------------------------------------------------------------------------

function CombatBridge:OnCombatLogDamage(tEventArgs, bAllShield)
    if not tEventArgs then return end

    local rawDmg = (tEventArgs.nDamageAmount or 0) + (tEventArgs.nShield or 0)
    local cr = GameLib.CodeEnumCombatResult
    local isCrit = (cr and tEventArgs.eCombatResult == cr.Critical) and true or false
    local spellName = tEventArgs.strSpellName or getSpellName(tEventArgs.splCallingSpell)

    local srcIsPlayer, srcIsPet = isPlayerOrPet(tEventArgs.unitCaster)
    local tgtIsPlayer, tgtIsPet = targetIsPlayer(tEventArgs.unitTarget)

    -- Record into in-game damage meter (tracks you + party/raid members)
    local srcInGroup, srcOwner, _ = isPlayerGroupOrPet(tEventArgs.unitCaster)
    local tgtInGroup, tgtOwner, tgtGroupPet = isPlayerGroupOrPet(tEventArgs.unitTarget)
    if rawDmg > 0 and (srcInGroup or tgtInGroup) then
        local now = GameLib and GameLib.GetGameTime and GameLib.GetGameTime() or 0
        self:EnsureMeterEncounter(now)
        if srcInGroup and not tgtInGroup and srcOwner then
            local cid = srcOwner.GetClassId and mapClassId(srcOwner:GetClassId()) or 0
            self:RecordMeterEntry(self.tMeter.dmgByUnit, getUnitName(srcOwner), rawDmg, cid, isCrit)
            local foe = self:NoteFoe(tEventArgs.unitTarget)
            if foe and self.tStunSpells[getUnitName(srcOwner) .. ":" .. spellName] then
                foe.stunBy, foe.stunUnit, foe.stunAt = srcOwner, tEventArgs.unitCaster, now
                if foe.openAt and now - foe.openAt <= STUN_HIT_SEC then self:CountOpening(foe) end
            end
            if srcIsPlayer then
                self:RecordMeterEntry(self.tMeter.mySkills, spellName, rawDmg, cid, isCrit)
                self.tMeter.myDmgHits = self.tMeter.myDmgHits + 1
                if isCrit then self.tMeter.myDmgCrits = self.tMeter.myDmgCrits + 1 end
            end
        end
        if tgtInGroup and tgtOwner and not tgtGroupPet then
            local cid = tgtOwner.GetClassId and mapClassId(tgtOwner:GetClassId()) or 0
            self:RecordMeterEntry(self.tMeter.takenByUnit, getUnitName(tgtOwner), rawDmg, cid, isCrit)
        end
    end

end

function CombatBridge:OnCombatLogDamageShields(tEventArgs)
    self:OnCombatLogDamage(tEventArgs, true)
end

-- Damage that also heals, like some Stalker skills
function CombatBridge:OnCombatLogTransference(tEventArgs)
    if not tEventArgs then return end
    self:OnCombatLogDamage(tEventArgs)
    if type(tEventArgs.tHealData) ~= "table" then return end
    local vital = GameLib.CodeEnumVital
    for _, tHeal in ipairs(tEventArgs.tHealData) do
        -- It can also give back focus and the like, which isn't healing
        local eVital = tHeal.eVitalType
        if not vital or eVital == nil or eVital == vital.Health or eVital == vital.ShieldCapacity then
            self:OnCombatLogHeal({
                unitCaster = tEventArgs.unitCaster, unitTarget = tHeal.unitHealed or tEventArgs.unitCaster,
                nHealAmount = tHeal.nHealAmount, nOverheal = tHeal.nOverheal,
                eCombatResult = tEventArgs.eCombatResult, splCallingSpell = tEventArgs.splCallingSpell,
            })
        end
    end
end

-- Here unitCaster is the one who fell. A tumble outside combat isn't a fight.
function CombatBridge:OnCombatLogFallingDamage(tEventArgs)
    local unit = tEventArgs and tEventArgs.unitCaster
    if not unit or not (unit.IsInCombat and unit:IsInCombat()) then return end
    self:OnCombatLogDamage({
        unitTarget = unit, nDamageAmount = tEventArgs.nDamageAmount or tEventArgs.nAmount,
        eDamageType = GameLib.CodeEnumDamageType and GameLib.CodeEnumDamageType.Fall,
        strSpellName = "Falling", bTargetKilled = tEventArgs.bTargetKilled,
    })
end

function CombatBridge:OnCombatLogDeflect(tEventArgs)
    if not tEventArgs then return end
    self:OnCombatLogDamage({
        unitCaster = tEventArgs.unitCaster, unitTarget = tEventArgs.unitTarget,
        splCallingSpell = tEventArgs.splCallingSpell,
        eCombatResult = GameLib.CodeEnumCombatResult and GameLib.CodeEnumCombatResult.Deflect,
    })
end

function CombatBridge:OnCombatLogLifeSteal(tEventArgs)
    if not tEventArgs then return end
    self:OnCombatLogHeal({
        unitCaster = tEventArgs.unitCaster, unitTarget = tEventArgs.unitCaster,
        nHealAmount = tEventArgs.nHealthStolen, strSpellName = "Life steal",
    })
end

function CombatBridge:OnCombatLogHeal(tEventArgs)
    if not tEventArgs then return end

    local healAmt  = tEventArgs.nHealAmount or 0
    local overheal = tEventArgs.nOverheal or 0
    local cr = GameLib.CodeEnumCombatResult
    local isCrit = (cr and tEventArgs.eCombatResult == cr.Critical) and true or false

    local srcInGroup, srcOwner, _ = isPlayerGroupOrPet(tEventArgs.unitCaster)
    local now = GameLib and GameLib.GetGameTime and GameLib.GetGameTime() or 0
    if healAmt > 0 and srcInGroup and srcOwner and self:MeterAcceptsHeal(now) then
        local cid = srcOwner.GetClassId and mapClassId(srcOwner:GetClassId()) or 0
        self:RecordMeterEntry(self.tMeter.healByUnit, getUnitName(srcOwner), healAmt, cid, isCrit)
    end

end

function CombatBridge:NoteFoe(unit)
    if not unit then return nil end
    local key = unitKey(unit)
    local foe = self.tFoes[key] or {}
    self.tFoes[key] = foe
    foe.unit, foe.at = unit, gameNow()
    return foe
end

-- By the time we hear about a stun, the cast it stopped can be gone already. So remember what each enemy
-- was casting a moment ago.
function CombatBridge:WatchCasts()
    local now = gameNow()
    for key, foe in pairs(self.tFoes or {}) do
        local unit = foe.unit
        if now - foe.at > FOE_FORGET_SEC or (unit.IsValid and not unit:IsValid()) then
            self.tFoes[key] = nil
        elseif unit.ShouldShowCastBar and unit:ShouldShowCastBar() then
            foe.cast, foe.castAt = unit:GetCastName(), now
            foe.castLeft = ((unit:GetCastDuration() or 0) - (unit:GetCastElapsed() or 0)) / 1000
        end
    end
end

-- What the enemy is casting, or was until just now. A cast that had run out by itself doesn't count.
function CombatBridge:CastOf(unit)
    if unit.ShouldShowCastBar and unit:ShouldShowCastBar() then return unit:GetCastName() end
    local foe = self.tFoes[unitKey(unit)]
    local ago = foe and foe.castAt and gameNow() - foe.castAt
    if ago and ago <= CAST_FRESH_SEC and foe.castLeft > ago + 0.05 then return foe.cast end
end

-- Your group stopped an enemy's cast
function CombatBridge:CountInterrupt(unitCaster, owner, unitTarget, spellName)
    local now = gameNow()
    self:RecordControl(owner, 0, 0) -- first, because it can start a new fight
    local foe = self:NoteFoe(unitTarget)
    if foe.stoppedAt and now - foe.stoppedAt < SAME_STOP_SEC then return end
    foe.stoppedAt, foe.castAt = now, nil
    self:RecordControl(owner, 0, 1)
end

-- An enemy's Moment of Opportunity, and the hit that caused it
function CombatBridge:CountOpening(foe)
    foe.openAt = nil
    self:CountInterrupt(foe.stunUnit, foe.stunBy, foe.unit,
        foe.castAt and gameNow() - foe.castAt <= SAME_STOP_SEC and foe.cast or "Unknown")
end

function CombatBridge:OnCombatLogInterrupted(tEventArgs)
    if not tEventArgs then return end
    local caster, target = tEventArgs.unitCaster, tEventArgs.unitTarget
    local srcInGroup, srcOwner = isPlayerGroupOrPet(caster)
    local tgtInGroup = isPlayerGroupOrPet(target)
    if srcInGroup and tgtInGroup then return end -- you stopped your own cast
    local spellName = getSpellName(tEventArgs.splCallingSpell or tEventArgs.splInterruptingSpell)
    if srcInGroup and target then
        self:CountInterrupt(caster, srcOwner, target, spellName)
    end
end

-- Some servers never report an interrupt, so work it out:
--  * a stun that landed on an enemy in the middle of a cast stopped that cast;
--  * an enemy that can't be stunned only shows its Moment of Opportunity (it turns vulnerable). That
--    belongs to whoever hit it with a spell that breaks armor. That hit can be reported just before or after.
function CombatBridge:OnCombatLogCCState(tEventArgs)
    if not tEventArgs or tEventArgs.bRemoved then return end
    local caster, target = tEventArgs.unitCaster, tEventArgs.unitTarget
    local srcInGroup, srcOwner = isPlayerGroupOrPet(caster)
    local tgtInGroup = isPlayerGroupOrPet(target)
    local iaHit = tEventArgs.nInterruptArmorHit or 0
    local spellName = getSpellName(tEventArgs.splCallingSpell)

    if target and srcInGroup and not tgtInGroup then
        if iaHit > 0 then self:RecordControl(srcOwner, iaHit, 0) end
        if iaHit > 0 or STOPS_CASTS[tEventArgs.eState] then
            self.tStunSpells[getUnitName(srcOwner) .. ":" .. spellName] = true
        end
        local results = CombatFloater and CombatFloater.CodeEnumCCStateApplyRulesResult
        local landed = iaHit <= 0 and results and tEventArgs.eResult == results.Ok
        if landed and STOPS_CASTS[tEventArgs.eState] then
            local cast = self:CastOf(target)
            if cast then self:CountInterrupt(caster, srcOwner, target, cast) end
        end
    elseif target and not srcInGroup and not tgtInGroup and Unit and Unit.CodeEnumCCState
        and tEventArgs.eState == Unit.CodeEnumCCState.Vulnerability then
        local foe = self.tFoes[unitKey(target)]
        if foe then
            foe.openAt = gameNow()
            if foe.stunAt and gameNow() - foe.stunAt <= STUN_HIT_SEC then self:CountOpening(foe) end
        end
    end

end

function CombatBridge:OnUnitEnteredCombat(unit, bInCombat)
    if unit and unit.IsThePlayer and unit:IsThePlayer() then
        local m = self.tMeter
        if m and m.lastEventAt then
            local now = GameLib and GameLib.GetGameTime and GameLib.GetGameTime() or 0
            -- Combat after a gap is a new fight; the first hit often lands just before this event
            m.bInCombat = bInCombat and self:MeterFightGoesOn(now) or false
        end
    end
end

-----------------------------------------------------------------------------------------------
-- Slash Commands (/cb)
-----------------------------------------------------------------------------------------------

function CombatBridge:InjectTestBurst()
    -- Fills the meter with a made-up fight, so you can see it in town
    local now = GameLib and GameLib.GetGameTime and GameLib.GetGameTime() or 0
    self:ResetMeterEncounter()
    self:EnsureMeterEncounter(now)
    self.tMeter.startedAt = now - 8.0
    self.tMeter.bTest = true
    local player = GameLib and GameLib.GetPlayerUnit and GameLib.GetPlayerUnit()
    local myName = player and getUnitName(player) or "You"
    local myClass = player and player.GetClassId and mapClassId(player:GetClassId()) or 6
    self:RecordMeterEntry(self.tMeter.dmgByUnit, myName, 37910, myClass, true)
    self:RecordMeterEntry(self.tMeter.dmgByUnit, "Stalker Ally", 29400, 5, false)
    self:RecordMeterEntry(self.tMeter.mySkills, "Assassinate", 18940, myClass, true)
    self:RecordMeterEntry(self.tMeter.mySkills, "Charged Shot", 14850, myClass, true)
    self:RecordMeterEntry(self.tMeter.mySkills, "Quick Draw", 4120, myClass, false)
    self:RecordMeterEntry(self.tMeter.healByUnit, "Medic Ally", 5420, 4, true)
    self:RecordMeterEntry(self.tMeter.takenByUnit, myName, 11050, myClass, false)
    self.tMeter.myDmgHits = 3
    self.tMeter.myDmgCrits = 2
    self.tMeter.myInterrupts = 1
    self.tMeter.myArmor = 3
    self.tMeter.controlByUnit = {
        [myName] = { name = myName, total = 4, hits = 0, crits = 0, armor = 3, interrupts = 1, classId = myClass },
        ["Stalker Ally"] = { name = "Stalker Ally", total = 2, hits = 0, crits = 0, armor = 2, interrupts = 0, classId = 5 },
    }
    self:RefreshMeterUI()

    say("[CombatBridge] Made-up fight shown in the meter" .. ".")
end

function CombatBridge:OnSlashCommand(strCmd, strArgs)
    local args = {}
    for w in string.gmatch(strArgs or "", "%S+") do
        args[#args + 1] = string.lower(w)
    end

    local sub = args[1]
    if not sub or sub == "status" then
        say("[CombatBridge " .. VERSION .. "] meter " .. (self.bMeterVisible and "shown" or "hidden") .. ".")
        say("Commands: /cb meter | /cb lock | /cb reset | /cb reset position | /cb test")
    elseif sub == "meter" then
        self:ToggleMeter()
        say("[CombatBridge] In-game meter " .. (self.bMeterVisible and "SHOWN" or "HIDDEN"))
    elseif sub == "reset" and args[2] == "position" then
        self:ResetMeterPosition()
        say("[CombatBridge] In-game meter moved back to its first position.")
    elseif sub == "reset" then
        self:ResetMeterEncounter()
        say("[CombatBridge] In-game meter reset.")
    elseif sub == "lock" then
        self:SetMeterLocked(not self.bMeterLocked)
        say("[CombatBridge] In-game meter " .. (self.bMeterLocked and "locked" or "unlocked"))
    elseif sub == "test" then
        self:InjectTestBurst()
    else
        say("[CombatBridge] Unknown option. Type /cb to see them all.")
    end
end

local CombatBridgeInst = CombatBridge:new()
CombatBridgeInst:Init()
