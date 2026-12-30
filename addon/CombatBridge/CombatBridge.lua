-----------------------------------------------------------------------------------------------
-- CombatBridge: a damage meter for WildStar. Meter only: it sends nothing out of the game.
-----------------------------------------------------------------------------------------------

require "Window"
require "GameLib"
require "Unit"
require "CombatFloater"

local CombatBridge = {}

local VERSION = "0.2.0" -- also in toc.xml and backend/__init__.py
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
local METER_MENU_MAX = 12
local HISTORY_MAX    = 8  -- past fights kept until the game reloads
local RECAP_HITS     = 5  -- hits shown after you die
local RECAP_SEC      = 10 -- and how far back they can be
local AGGRO_SEC      = 2.0
local FADE_AFTER_SEC = 5  -- out of combat this long before windows fade
local FADED          = 0.3
local MAX_WINDOWS    = 6
local GROUP_ROWS     = 5 -- a full group
local METER_CHROME_H = 68 -- the window's height besides its rows: header and bottom line, as in the XML
local NEXT_ALPHA     = { [100] = 75, [75] = 50, [50] = 25, [25] = 0, [0] = 100 } -- the background, in percent
local SNAP_PART      = 0.10 -- edges closer than this share of the window's width or height jump together
local SNAP_GAP       = 4  -- what's left between two windows
local SNAP_TICKS     = 6  -- still for this many ticks: the drag is over, or paused
local THREAT_PLACES  = 5 -- the game lists this many on your target
local ON_YOU_COLOR   = "e6fe2f30"
local ELSEWHERE_COLOR = "99556b80"
local METER_VIEWS    = { { "dps", "Damage" }, { "skills", "My skills" }, { "hps", "Healing" },
    { "taken", "Damage taken" }, { "threat", "Threat" }, { "armor", "Armor broken" }, { "death", "Last death" } }
local METER_MODES    = {}
for _, view in ipairs(METER_VIEWS) do METER_MODES[view[1]] = true end
local NEW_MODES      = { "threat", "dps", "hps", "taken", "skills", "armor" } -- a new window opens the first not showing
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
    o.tWindows = {} -- each: wnd, mode (dps | skills | hps | taken | threat | armor), locked, rows
    o.tSavedWindows = nil
    o.tClosed = {} -- windows closed since the game loaded, newest last
    o.tHistory = {} -- finished fights, newest first
    o.tRecentHits = {} -- on you, for the death recap
    o.tDeath = nil
    o.bAggroFlash = true
    o.bFade = false -- windows fade out of combat
    o.tThreat = nil -- your target's threat list, as the game sends it
    o.tEnemies = {} -- enemies that may be fighting you or your group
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
    local windows = self.tSavedWindows
    if #self.tWindows > 0 then
        windows = {}
        for i, win in ipairs(self.tWindows) do
            local l, t, r, b = win.wnd:GetAnchorOffsets()
            windows[i] = { mode = win.mode, locked = win.locked, alpha = win.alpha, offsets = { l, t, r, b } }
        end
    end
    return {
        bMeterVisible = self.bMeterVisible,
        bAggroFlash = self.bAggroFlash,
        bFade = self.bFade,
        tWindows = windows,
    }
end

function CombatBridge:OnRestore(eType, tSavedData)
    if eType ~= GameLib.CodeEnumAddonSaveLevel.Account or not tSavedData then
        return
    end
    if type(tSavedData.bMeterVisible) == "boolean" then self.bMeterVisible = tSavedData.bMeterVisible end
    self:RestoreWindows(tSavedData)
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
    Apollo.RegisterEventHandler("TargetThreatListUpdated", "OnTargetThreatListUpdated", self)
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

function CombatBridge:RestoreWindows(tSavedData)
    if type(tSavedData.bAggroFlash) == "boolean" then self.bAggroFlash = tSavedData.bAggroFlash end
    if type(tSavedData.bFade) == "boolean" then self.bFade = tSavedData.bFade end
    local saved = tSavedData.tWindows
    if type(saved) ~= "table" then -- settings from before there could be several windows
        saved = { { mode = tSavedData.strMeterMode, locked = tSavedData.bMeterLocked, offsets = tSavedData.tMeterOffsets } }
    end
    local windows = {}
    for i = 1, MAX_WINDOWS do
        local s = saved[i]
        if type(s) == "table" then
            local offsets = type(s.offsets) == "table" and #s.offsets == 4 and s.offsets or nil
            windows[#windows + 1] = { mode = s.mode, locked = s.locked == true, alpha = s.alpha, offsets = offsets }
        end
    end
    if #windows > 0 then self.tSavedWindows = windows end
end

function CombatBridge:InitMeterUI()
    self.wndMeterMenu = Apollo.LoadForm(self.xmlDoc, "MeterMenu", nil, self)
    self.tMenuButtons = {}
    for i = 1, METER_MENU_MAX do
        local btn = Apollo.LoadForm(self.xmlDoc, "MenuItemTemplate", self.wndMeterMenu:FindChild("MenuItems"), self)
        btn:SetAnchorOffsets(0, (i - 1) * METER_MENU_H, 0, i * METER_MENU_H)
        btn:SetData(i)
        self.tMenuButtons[i] = btn
    end
    self.wndConfirm = Apollo.LoadForm(self.xmlDoc, "ReportConfirm", nil, self)

    self.tWindows = {}
    for _, saved in ipairs(self.tSavedWindows or { {} }) do self:NewMeterWindow(saved) end
    for _, win in ipairs(self.tWindows) do self:BringMeterBack(win) end
end

function CombatBridge:NewMeterWindow(saved)
    local wnd = Apollo.LoadForm(self.xmlDoc, "MeterForm", nil, self)
    if not wnd then return end
    local win = { wnd = wnd, mode = METER_MODES[saved.mode] and saved.mode or "dps", rows = {} }
    if saved.offsets then wnd:SetAnchorOffsets(unpack(saved.offsets)) end

    wnd:SetSizingMinimum(270, 180)
    wnd:SetSizingMaximum(600, 600)

    win.rowList = wnd:FindChild("RowList")
    win.empty   = wnd:FindChild("EmptyLabel")
    win.title   = wnd:FindChild("HeaderTitle")
    win.total   = wnd:FindChild("HeaderTotal")
    win.footer  = wnd:FindChild("FooterText")
    win.glow    = wnd:FindChild("SnapGlow")
    win.aggro   = wnd:FindChild("AggroGlow")
    win.frame   = wnd:FindChild("Frame")
    -- So a click knows which window it came from
    wnd:SetData(win)
    for name, sprite in pairs({ ReportBtn = "CombatBridgeSprites:IconSpeaker", ResetBtn = "CombatBridgeSprites:IconReset",
        MenuBtn = "CombatBridgeSprites:IconGear",
        LockBtn = "" }) do
        local btn = wnd:FindChild(name)
        btn:SetData(win)
        if self.bBarSprites then
            btn:FindChild("Icon"):SetSprite(sprite)
        else
            btn:SetText(string.sub(name, 1, 1))
        end
    end

    for i = 1, METER_MAX_ROWS do
        local row = Apollo.LoadForm(self.xmlDoc, "MeterRowTemplate", win.rowList, self)
        local data = { win = win } -- and the name the row is showing
        row:SetData(data)
        local y0 = (i - 1) * (METER_ROW_H + METER_ROW_GAP)
        row:SetAnchorPoints(0, 0, 1, 0)
        row:SetAnchorOffsets(0, y0, 0, y0 + METER_ROW_H)
        row:Show(false)
        win.rows[i] = {
            wnd   = row,
            data  = data,
            fill  = row:FindChild("BarFill"),
            left  = row:FindChild("LeftText"),
            right = row:FindChild("RightText"),
        }
        if self.bBarSprites then
            row:SetSprite("CombatBridgeSprites:BarGroove")
            win.rows[i].fill:SetSprite("CombatBridgeSprites:BarFill")
            row:FindChild("BarShine"):SetSprite("CombatBridgeSprites:BarShine")
        end
    end

    self.tWindows[#self.tWindows + 1] = win
    win.lockBtn = wnd:FindChild("LockBtn")
    self:SetMeterLocked(win, saved.locked == true)
    self:SetMeterAlpha(win, NEXT_ALPHA[saved.alpha] and saved.alpha or 100)
    wnd:Show(self.bMeterVisible)
    self:SetMeterMode(win, win.mode)
    return win
end

-- Next to the window it was opened from, showing something else
function CombatBridge:AddMeterWindow(from)
    from = from or self.tWindows[#self.tWindows]
    if not from or #self.tWindows >= MAX_WINDOWS then
        say("[CombatBridge] " .. MAX_WINDOWS .. " windows is the most.")
        return
    end
    local shown = {}
    for _, win in ipairs(self.tWindows) do shown[win.mode] = true end
    local mode = "dps"
    for _, m in ipairs(NEW_MODES) do
        if not shown[m] then mode = m break end
    end

    local l, t, r, b = from.wnd:GetAnchorOffsets()
    local step = r - l + SNAP_GAP
    if not self.bMeterVisible then self:ToggleMeter() end
    local win = self:NewMeterWindow({ mode = mode, alpha = from.alpha, offsets = { l - step, t, r - step, b } })
    if win and self:IsOffScreen(win) then win.wnd:SetAnchorOffsets(l + 30, t + 30, r + 30, b + 30) end
    return win
end

function CombatBridge:RemoveMeterWindow(win)
    for i, other in ipairs(self.tWindows) do
        if other == win then
            local l, t, r, b = win.wnd:GetAnchorOffsets()
            self.tClosed[#self.tClosed + 1] = { mode = win.mode, locked = win.locked, alpha = win.alpha, offsets = { l, t, r, b } }
            table.remove(self.tWindows, i)
            win.wnd:Destroy()
            if self.tMenuWindow == win then self.tMenuWindow = nil end
            return
        end
    end
end

-- Makes the window just tall enough for this many bars; its top stays where it is
function CombatBridge:FitRows(win, rows)
    local l, t, r = win.wnd:GetAnchorOffsets()
    win.wnd:SetAnchorOffsets(l, t, r, t + METER_CHROME_H + rows * (METER_ROW_H + METER_ROW_GAP) - METER_ROW_GAP)
    win.rest = nil -- not a drag, so nothing to snap
    self:RefreshMeterUI()
end

-- Brings back the window closed last, as it was and where it was
function CombatBridge:UndoClose()
    local saved = self.tClosed[#self.tClosed]
    if not saved then
        if not self.bMeterVisible then return self:ToggleMeter() end
        say("[CombatBridge] No closed window to bring back.")
    elseif #self.tWindows >= MAX_WINDOWS then
        say("[CombatBridge] " .. MAX_WINDOWS .. " windows is the most.")
    else
        table.remove(self.tClosed)
        if not self.bMeterVisible then self:ToggleMeter() end
        local win = self:NewMeterWindow(saved)
        if win then self:BringMeterBack(win) end
    end
end

-- A click on someone's row opens their skills; another click goes back
function CombatBridge:OnMeterRowUp(wndHandler, wndControl, eMouseButton)
    local data = wndHandler:GetData()
    local win = data.win
    if eMouseButton == GameLib.CodeEnumInputMouse.Right then return self:OnMeterMouseUp(win.wnd, win.wnd, eMouseButton) end
    if eMouseButton ~= GameLib.CodeEnumInputMouse.Left then return end
    if win.unit then
        win.unit = nil
    elseif self.tMeter.skills[win.mode] then
        win.unit = data.name
    end
    self:RefreshMeterUI()
end

-- The window a click came from
function CombatBridge:WindowOf(wndHandler)
    local data = wndHandler and wndHandler:GetData()
    return type(data) == "table" and data or self.tWindows[1]
end

function CombatBridge:IsOffScreen(win)
    local screen = Apollo.GetDisplaySize()
    local l, t, r = win.wnd:GetRect()
    if not screen or not l or not t or not r then return false end
    local w = math.max(screen.nWidth or 0, screen.nRawWidth or 0)
    local h = math.max(screen.nHeight or 0, screen.nRawHeight or 0)
    if w <= 0 or h <= 0 then return false end
    return r < 40 or l > w - 40 or t < -20 or t > h - 20
end

-- A smaller screen than last time can leave a window where it can't be reached
function CombatBridge:BringMeterBack(win)
    if self:IsOffScreen(win) then self:ResetMeterPosition(win) end
end

-- Back to the first position; other windows line up to the left of it
function CombatBridge:ResetMeterPosition(win)
    for i, other in ipairs(self.tWindows) do
        if other == win then
            local l, t, r, b = unpack(METER_OFFSETS)
            local step = (i - 1) * (r - l + SNAP_GAP)
            win.wnd:SetAnchorOffsets(l - step, t, r - step, b)
        end
    end
    if self.tMeter then self:RefreshMeterUI() end
end

-- Keeps a finished fight, named after the enemy that took the most
function CombatBridge:ArchiveFight(m)
    if not m or not m.startedAt or m.bTest then return end
    if not (next(m.dmgByUnit) or next(m.takenByUnit) or next(m.healByUnit)) then return end
    m.dur = math.max(1.0, m.lastEventAt - m.startedAt)
    local most = 0
    m.name = "Fight"
    for name, amount in pairs(m.foeDamage) do
        if amount > most then m.name, most = name, amount end
    end
    table.insert(self.tHistory, 1, m)
    local dropped = table.remove(self.tHistory, HISTORY_MAX + 1)
    for _, win in ipairs(self.tWindows) do
        if dropped and win.fight == dropped then win.fight, win.unit = nil, nil end
    end
end

function CombatBridge:ResetMeterEncounter()
    self:ArchiveFight(self.tMeter)
    for _, win in ipairs(self.tWindows) do
        if not win.fight then win.unit = nil end
    end
    self.tMeter = {
        startedAt   = nil,
        lastEventAt = nil,
        dmgByUnit   = {},
        healByUnit  = {},
        takenByUnit = {},
        mySkills    = {},
        skills      = { dps = {}, hps = {}, taken = {} }, -- by who, for a click on their row
        foeDamage   = {},
        myDmgHits   = 0,
        myDmgCrits  = 0,
        myInterrupts = 0,
        myArmor     = 0,
        controlByUnit = {}, -- armor broken and casts stopped
        dirty       = true,
    }
    self.tTestEnemies = nil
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

function CombatBridge:RecordSkill(view, who, spell, amount, isCrit)
    local all = self.tMeter.skills[view]
    all[who] = all[who] or {}
    self:RecordMeterEntry(all[who], spell, amount, 0, isCrit)
end

function CombatBridge:NoteDeath(now)
    local rows = {}
    for i = #self.tRecentHits, 1, -1 do
        local hit = self.tRecentHits[i]
        if now - hit.at <= RECAP_SEC then
            rows[#rows + 1] = { name = hit.spell .. " (" .. hit.actor .. ")", total = hit.amount, hits = 1, crits = 0,
                onMe = #rows == 0, text = string.format("%s  -%.1fs", formatCompact(hit.amount), now - hit.at) }
        end
    end
    self.tRecentHits = {}
    if #rows == 0 then return end
    self.tDeath = rows
    say("[CombatBridge] Killed by " .. rows[1].name .. ". Gear menu > Last death shows the last hits.")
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

function CombatBridge:SetMeterMode(win, mode)
    if not win then return end
    win.mode, win.unit = mode, nil
    if mode == "threat" or mode == "death" then win.fight = nil end
    if self.tMeter then self.tMeter.dirty = true end
    self:RefreshMeterUI()
end

function CombatBridge:OnMeterResetBtn()
    for _, win in ipairs(self.tWindows) do win.fight, win.unit = nil, nil end
    self:ResetMeterEncounter()
end

function CombatBridge:HideMeter()
    self.bMeterVisible = false
    for _, win in ipairs(self.tWindows) do win.wnd:Show(false) end
    say("[CombatBridge] Meter hidden. To show it again, click CombatBridge in the game's main menu or type /cb meter.")
end

-- Locked: can't be dragged or resized. Buttons and the right-click menu still work.
function CombatBridge:SetMeterLocked(win, locked)
    win.locked = locked
    win.wnd:SetStyle("Moveable", not locked)
    win.wnd:SetStyle("Sizable", not locked)
    if self.bBarSprites then
        win.lockBtn:FindChild("Icon"):SetSprite(locked and "CombatBridgeSprites:IconLocked" or "CombatBridgeSprites:IconUnlocked")
    else
        win.lockBtn:SetText(locked and "L" or "U")
    end
end

function CombatBridge:OnMeterLockBtn(wndHandler)
    local win = self:WindowOf(wndHandler)
    self:SetMeterLocked(win, not win.locked)
end

-- How solid the window's background is; the text and bars stay as they are
function CombatBridge:SetMeterAlpha(win, percent)
    win.alpha = percent
    win.frame:SetOpacity(percent / 100)
end

function CombatBridge:ToggleMeter()
    self.bMeterVisible = not self.bMeterVisible
    for _, win in ipairs(self.tWindows) do
        win.wnd:Show(self.bMeterVisible)
        if self.bMeterVisible then self:BringMeterBack(win) end
    end
    if self.bMeterVisible then self:RefreshMeterUI() end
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
    if eMouseButton ~= GameLib.CodeEnumInputMouse.Right then return end
    -- A right-click in a fight is meant for the game; the gear still opens the menu
    local player = GameLib.GetPlayerUnit()
    if player and player:IsInCombat() then return end
    self.tMenuWindow = self:WindowOf(wndHandler)
    self:OpenMeterMenu(self.OptionLines)
end

function CombatBridge:OnMeterMenuBtn(wndHandler)
    self.tMenuWindow = self:WindowOf(wndHandler)
    self:OpenMeterMenu(self.OptionLines)
end

function CombatBridge:OnMeterReportBtn(wndHandler)
    self.tMenuWindow = self:WindowOf(wndHandler)
    self:OpenMeterMenu(self.ReportLines)
end

-- The gear (and right-click) menu: what the window shows, and the windows themselves
function CombatBridge:OptionLines()
    local win = self.tMenuWindow or self.tWindows[1]
    local lines = {}
    for _, view in ipairs(METER_VIEWS) do
        lines[#lines + 1] = { (win.mode == view[1] and "> " or "    ") .. view[2], function() self:SetMeterMode(win, view[1]) end }
    end
    lines[#lines + 1] = { "Past fights...", #self.tHistory > 0 and function() self.fnMenuLines = self.PastLines end or nil, true }
    lines[#lines + 1] = { "Fit " .. GROUP_ROWS .. " bars", function() self:FitRows(win, GROUP_ROWS) end }
    lines[#lines + 1] = { "New window", #self.tWindows < MAX_WINDOWS and function() self:AddMeterWindow(win) end or nil }
    lines[#lines + 1] = { "Close this window", #self.tWindows > 1 and function() self:RemoveMeterWindow(win) end or nil }
    lines[#lines + 1] = { "More options...", function() self.fnMenuLines = self.MoreLines end, true }
    return lines
end

function CombatBridge:PastLines()
    local win = self.tMenuWindow or self.tWindows[1]
    local function show(fight)
        return function()
            if win.mode == "threat" or win.mode == "death" then self:SetMeterMode(win, "dps") end
            win.fight, win.unit = fight, nil
            self:RefreshMeterUI()
        end
    end
    local lines = { { (win.fight and "    " or "> ") .. "Current fight", show(nil) } }
    for _, fight in ipairs(self.tHistory) do
        lines[#lines + 1] = { string.format("%s%s  %.0fs", win.fight == fight and "> " or "    ", cutText(fight.name, 22), fight.dur),
            show(fight) }
    end
    lines[#lines + 1] = { "< Back", function() self.fnMenuLines = self.OptionLines end, true }
    return lines
end

function CombatBridge:MoreLines()
    local win = self.tMenuWindow or self.tWindows[1]
    local lines = {
        { "Reset size and position", function() self:ResetMeterPosition(win) end },
        { "Background: " .. win.alpha .. "%", function() self:SetMeterAlpha(win, NEXT_ALPHA[win.alpha]) end, true },
        { "Aggro flash: " .. (self.bAggroFlash and "on" or "off"), function() self.bAggroFlash = not self.bAggroFlash end, true },
        { "Fade out of combat: " .. (self.bFade and "on" or "off"), function() self.bFade = not self.bFade end, true },
        { "Show a test fight", self.InjectTestBurst },
    }
    lines[#lines + 1] = { "Hide meter", self.HideMeter }
    lines[#lines + 1] = { "< Back", function() self.fnMenuLines = self.OptionLines end, true }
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
    local win = self.tMenuWindow or self.tWindows[1]
    local mode = win and win.mode or "dps"
    local items, grandTotal, dur, modeLabel = self:MeterView(mode, win)
    if #items == 0 then return nil end
    local m = win and win.fight or self.tMeter
    local drilled = win and win.unit and m.skills[mode]
    if drilled or (win and win.fight) then
        for _, view in ipairs(METER_VIEWS) do
            if view[1] == mode then modeLabel = view[2] end
        end
        if drilled then modeLabel = win.unit .. "'s " .. string.lower(modeLabel) end
        if win.fight then modeLabel = modeLabel .. " (" .. m.name .. ")" end
    end
    if mode == "skills" then
        local player = GameLib.GetPlayerUnit()
        modeLabel = player and getUnitName(player) .. "'s top skills" or "My top skills"
    end
    local lines
    if mode == "death" then
        lines = { "CombatBridge: The last hits before I died" }
    elseif mode == "threat" then -- a moment's standing, so no fight length or total
        lines = { string.format("CombatBridge: %sThreat, %d on me", self.tTestEnemies and "TEST FIGHT, " or "", grandTotal) }
    else
        lines = { string.format("CombatBridge: %s%s, %.0fs", m.bTest and "TEST FIGHT, " or "", modeLabel, dur)
            .. (mode == "armor" and "" or string.format(", %s total", formatCompact(grandTotal))) }
    end
    for i = 1, math.min(REPORT_ROWS, #items) do
        lines[#lines + 1] = string.format("%d. %s  %s", i, items[i].name, self:MeterRowText(drilled and "skills" or mode, items[i], grandTotal, dur))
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

function CombatBridge:MeterDuration(m)
    m = m or self.tMeter
    if m.dur then return m.dur end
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

-----------------------------------------------------------------------------------------------
-- Snapping: a window dropped or resized near another lines up with it
-----------------------------------------------------------------------------------------------

-- The smallest move that puts an edge at `pos` on one of the others' lines, if any is close enough.
-- `low` and `high` are the window's edges along the other direction, so far-apart windows are left alone.
local function snapBy(others, edges, low, high, axis, reach, nearby)
    local best
    for _, o in ipairs(others) do
        local oLow, oHigh, oStart, oEnd
        if axis == "x" then oLow, oHigh, oStart, oEnd = o[2], o[4], o[1], o[3]
        else oLow, oHigh, oStart, oEnd = o[1], o[3], o[2], o[4] end
        if low <= oHigh + nearby and high >= oLow - nearby then
            for _, edge in ipairs(edges) do
                -- beside it (with the gap), or flush with the same side
                local lines = edge.isStart and { oEnd + SNAP_GAP, oStart } or { oStart - SNAP_GAP, oEnd }
                for _, line in ipairs(lines) do
                    local d = line - edge.pos
                    if math.abs(d) <= reach and (not best or math.abs(d) < math.abs(best)) then best = d end
                end
            end
        end
    end
    return best or 0
end

-- `now` and `was` are { left, top, right, bottom }. A move shifts the whole window; a resize only the
-- edges that were dragged.
function CombatBridge:SnapOffsets(win, now, was)
    local others = {}
    for _, other in ipairs(self.tWindows) do
        if other ~= win then others[#others + 1] = { other.wnd:GetAnchorOffsets() } end
    end
    local l, t, r, b = unpack(now)
    local rx, ry = (r - l) * SNAP_PART, (b - t) * SNAP_PART
    if r - l == was[3] - was[1] and b - t == was[4] - was[2] then
        local dx = snapBy(others, { { pos = l, isStart = true }, { pos = r } }, t, b, "x", rx, ry)
        local dy = snapBy(others, { { pos = t, isStart = true }, { pos = b } }, l + dx, r + dx, "y", ry, rx)
        return l + dx, t + dy, r + dx, b + dy
    end
    if l ~= was[1] then l = l + snapBy(others, { { pos = l, isStart = true } }, t, b, "x", rx, ry) end
    if r ~= was[3] then r = r + snapBy(others, { { pos = r } }, t, b, "x", rx, ry) end
    if t ~= was[2] then t = t + snapBy(others, { { pos = t, isStart = true } }, l, r, "y", ry, rx) end
    if b ~= was[4] then b = b + snapBy(others, { { pos = b } }, l, r, "y", ry, rx) end
    return l, t, r, b
end

local function sameOffsets(a, b)
    return a[1] == b[1] and a[2] == b[2] and a[3] == b[3] and a[4] == b[4]
end

-- Lights the window that's about to snap, and the ones it would end up against
function CombatBridge:ShowSnapGlow(win, l, t, r, b)
    local lit = {}
    if win then
        lit[win] = true
        for _, other in ipairs(self.tWindows) do
            local ol, ot, orr, ob = other.wnd:GetAnchorOffsets()
            if l <= orr + SNAP_GAP and r >= ol - SNAP_GAP and t <= ob + SNAP_GAP and b >= ot - SNAP_GAP then
                lit[other] = true
            end
        end
    end
    self.nGlowTicks = (self.nGlowTicks or 0) + 1
    local pulse = 0.75 + 0.25 * math.sin(self.nGlowTicks * 0.5)
    for _, other in ipairs(self.tWindows) do
        other.glow:Show(lit[other] == true)
        if lit[other] then other.glow:SetOpacity(pulse) end
    end
end

-- Called every tick: once a window that moved has sat still, snap it
function CombatBridge:SnapWindows()
    if not self.bMeterVisible then return end
    local glowing
    for _, win in ipairs(self.tWindows) do
        local now = { win.wnd:GetAnchorOffsets() }
        if not win.rest then
            win.rest, win.seen = now, now
        else
            if not sameOffsets(now, win.seen) then win.seen, win.still = now, 0 end
            if not sameOffsets(now, win.rest) then
                local l, t, r, b = self:SnapOffsets(win, now, win.rest)
                win.still = win.still + 1
                if win.still > SNAP_TICKS then
                    win.wnd:SetAnchorOffsets(l, t, r, b)
                    win.rest = { l, t, r, b }
                    win.seen = win.rest
                    if self.tMeter then self.tMeter.dirty = true end
                elseif not sameOffsets(now, { l, t, r, b }) then
                    glowing = { win, l, t, r, b }
                end
            end
        end
    end
    self:ShowSnapGlow(unpack(glowing or {}))
end

-----------------------------------------------------------------------------------------------
-- Threat: the enemies fighting you or your group, and who each one is attacking. The game only
-- sends threat numbers for the one you target.
-----------------------------------------------------------------------------------------------

-- `fought`: hits have gone between it and your group, so it's listed whoever it turns on
function CombatBridge:NoteEnemy(unit, fought)
    if not unit or isPlayerGroupOrPet(unit) or (unit.GetType and unit:GetType() == "Player") then return end
    local key = unitKey(unit)
    local enemy = self.tEnemies[key] or { key = key }
    self.tEnemies[key] = enemy
    enemy.unit, enemy.at = unit, gameNow()
    enemy.fought = enemy.fought or fought
end

-- One row for each, the ones on you first. They keep their order, so rows don't jump about.
function CombatBridge:ThreatRows()
    if self.tTestEnemies then return self.tTestEnemies end
    local rows, now = {}, gameNow()
    for key, enemy in pairs(self.tEnemies) do
        local unit = enemy.unit
        local gone = (unit.IsValid and not unit:IsValid()) or (unit.IsDead and unit:IsDead())
        local fighting = not gone and unit:IsInCombat()
        if gone or (not fighting and now - enemy.at > FOE_FORGET_SEC) then
            self.tEnemies[key] = nil
        elseif fighting then
            local victim = unit.GetTarget and unit:GetTarget()
            local ours = victim and isPlayerGroupOrPet(victim)
            if enemy.fought or ours then
                local onMe = victim and victim.IsThePlayer and victim:IsThePlayer() or false
                local text = onMe and "on you" or victim and "on " .. getUnitName(victim) or ""
                if victim then
                    if onMe and enemy.wasElsewhere then self.nAggroAt = now end
                    enemy.wasElsewhere = not onMe
                end
                local share = self:MyShare(key)
                if share then text = string.format("%s  (%d%%)", text, share) end
                local max = unit.GetMaxHealth and unit:GetMaxHealth() or 0
                rows[#rows + 1] = { key = key, name = getUnitName(unit), onMe = onMe, text = text,
                    health = max > 0 and (unit:GetHealth() or 0) / max or 1 }
            end
        end
    end
    table.sort(rows, function(a, b)
        if a.onMe ~= b.onMe then return a.onMe end
        return tostring(a.key) < tostring(b.key)
    end)
    return rows
end

-- Your threat on your target as a percentage of the highest, if that's the enemy asked about
function CombatBridge:MyShare(key)
    local threat = self.tThreat
    if not threat or threat.key ~= key then return nil end
    for _, row in ipairs(threat.rows) do
        if row.isMe then return math.floor(row.total * 100.0 / threat.rows[1].total + 0.5) end
    end
    return 0
end

-- Arguments come in pairs: a unit and its threat, then the next
function CombatBridge:OnTargetThreatListUpdated(...)
    local player = GameLib.GetPlayerUnit()
    local target = player and player:GetTarget()
    local rows, mine = {}, false
    for i = 1, THREAT_PLACES * 2, 2 do
        local unit, value = select(i, ...)
        if unit and value and value > 0 then
            local isMine, isPet = isPlayerOrPet(unit)
            mine = mine or isMine
            rows[#rows + 1] = { total = value, isMe = isMine and not isPet }
        end
    end
    table.sort(rows, function(a, b) return a.total > b.total end)
    self.tThreat = target and #rows > 0 and { key = unitKey(target), rows = rows } or nil
    if target and mine then self:NoteEnemy(target, true) end
    if self.tMeter then self.tMeter.dirty = true end
end

-- Forgets the list once you target something else, or it dies
function CombatBridge:CheckThreatTarget()
    local threat = self.tThreat
    if not threat then return end
    local player = GameLib.GetPlayerUnit()
    local target = player and player:GetTarget()
    if not target or unitKey(target) ~= threat.key or target:IsDead() then
        self.tThreat = nil
        if self.tMeter then self.tMeter.dirty = true end
    end
end

-- Threat windows flash red for a moment when an enemy turns on you
function CombatBridge:ShowAggroGlow()
    local lit = self.bAggroFlash and self.nAggroAt and gameNow() - self.nAggroAt < AGGRO_SEC
    for _, win in ipairs(self.tWindows) do
        local on = lit and win.mode == "threat" or false
        win.aggro:Show(on)
        if on then win.aggro:SetOpacity(0.6 + 0.4 * math.sin(gameNow() * 12)) end
    end
end

-- Out of combat the windows fade, unless the mouse is on them
function CombatBridge:UpdateFade()
    local faded = false
    if self.bFade then
        local player = GameLib.GetPlayerUnit()
        if player and player:IsInCombat() then
            self.nCalmAt = nil
        else
            self.nCalmAt = self.nCalmAt or gameNow()
            faded = gameNow() - self.nCalmAt >= FADE_AFTER_SEC
        end
    end
    for _, win in ipairs(self.tWindows) do
        local opacity = faded and not win.wnd:ContainsMouse() and FADED or 1
        if opacity ~= win.opacity then
            win.opacity = opacity
            win.wnd:SetOpacity(opacity)
        end
    end
end

function CombatBridge:ShowsThreat()
    for _, win in ipairs(self.tWindows) do
        if win.mode == "threat" then return true end
    end
    return false
end

-- What a tab shows: the rows, biggest first, their total, the fight's length and the title
function CombatBridge:MeterView(mode, win)
    local m = win and win.fight or self.tMeter
    local dur = self:MeterDuration(m)

    if mode == "threat" then -- enemies, not totals; the second value counts the ones on you
        local rows, onMe = self:ThreatRows(), 0
        for _, row in ipairs(rows) do
            if row.onMe then onMe = onMe + 1 end
        end
        return rows, onMe, dur, "Threat", ELSEWHERE_COLOR
    end

    if mode == "death" then -- newest first, not biggest
        return self.tDeath or {}, 0, dur, "Last death", ELSEWHERE_COLOR
    end

    local sourceTbl, modeLabel, defaultColor
    if mode == "skills" then
        sourceTbl, modeLabel, defaultColor = m.mySkills, "My skills", CLASS_BAR_COLORS[3]
    elseif mode == "hps" then
        sourceTbl, modeLabel, defaultColor = m.healByUnit, "Healing", CLASS_BAR_COLORS[4]
    elseif mode == "taken" then
        sourceTbl, modeLabel, defaultColor = m.takenByUnit, "Damage taken", CLASS_BAR_COLORS[1]
    elseif mode == "armor" then
        sourceTbl, modeLabel, defaultColor = m.controlByUnit, "Armor broken", CLASS_BAR_COLORS[3]
    else
        sourceTbl, modeLabel, defaultColor = m.dmgByUnit, "Damage", CLASS_BAR_COLORS[3]
    end

    if win and win.fight then modeLabel = "Past: " .. modeLabel end
    if win and win.unit and m.skills[mode] then
        sourceTbl, modeLabel = m.skills[mode][win.unit] or {}, "< " .. win.unit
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

-- "246/s  (56%)", for skills "18.9k  (50%, 71% crit)", for threat "on you  (85%)",
-- for armor "3 armor, 1 interrupt"
function CombatBridge:MeterRowText(mode, entry, grandTotal, dur)
    if mode == "threat" or mode == "death" then return entry.text end
    local sharePct = grandTotal > 0 and math.floor((entry.total * 100.0 / grandTotal) + 0.5) or 0
    if mode == "skills" then
        local critP = entry.hits > 0 and math.floor((entry.crits * 100.0 / entry.hits) + 0.5) or 0
        return string.format("%s  (%d%%, %d%% crit)", formatCompact(entry.total), sharePct, critP)
    end
    if mode == "armor" then
        return string.format("%d armor, %d %s", entry.armor, entry.interrupts,
            entry.interrupts == 1 and "interrupt" or "interrupts")
    end
    return string.format("%s/s  (%d%%)", formatCompact(entry.total / dur), sharePct)
end

function CombatBridge:RefreshMeterUI()
    if not self.bMeterVisible or not self.tMeter then return end
    for _, win in ipairs(self.tWindows) do self:RefreshWindow(win) end
    self.tMeter.dirty = false
end

function CombatBridge:RefreshWindow(win)
    local m, mode = win.fight or self.tMeter, win.mode
    local drilled = win.unit and m.skills[mode]
    local items, grandTotal, dur, modeLabel, defaultColor = self:MeterView(mode, win)

    if drilled then modeLabel = fitName("< ", win.unit, "CRB_HeaderTiny", (win.wnd:GetWidth() or 0) - 130) end
    win.title:SetText(modeLabel)
    local total = ""
    if mode == "threat" then
        total = grandTotal > 0 and grandTotal .. " on you" or ""
    elseif #items > 0 and mode ~= "armor" and mode ~= "death" then
        total = formatCompact(grandTotal / dur) .. "/s"
    end
    win.total:SetText(total)

    local topVal = 1
    for _, item in ipairs(items) do
        if mode ~= "threat" and item.total > topVal then topVal = item.total end
    end
    win.empty:Show(#items == 0)
    win.empty:SetText(mode == "threat" and "No enemies fighting you" or mode == "death" and "You haven't died"
        or drilled and "Nothing from them yet" or "Waiting for combat")

    -- As many rows as the window has room for, so resizing it shows more or fewer
    local fits = math.floor((win.rowList:GetHeight() + METER_ROW_GAP) / (METER_ROW_H + METER_ROW_GAP))
    -- Never narrower than the bar's two rounded ends
    local rowW = math.max(1, win.rowList:GetWidth() or 1)
    local minPct = math.min(1.0, (METER_BAR_MIN_W + 2) / rowW)
    local rowMode = drilled and "skills" or mode
    local font = rowMode == "skills" and "CRB_Header10_O" or "CRB_Header11_O" -- skills have more to say
    local classColors = rowMode == "dps" or rowMode == "armor"
    for i = 1, METER_MAX_ROWS do
        local row = win.rows[i]
        local entry = i <= fits and items[i] or nil
        if row and entry then
            local pctOfTop = math.max(minPct, math.min(1.0, mode == "threat" and entry.health or entry.total / topVal))
            row.fill:SetAnchorPoints(0, 0, pctOfTop, 1)
            row.fill:SetAnchorOffsets(1, 1, -1, -1)
            row.fill:SetBGColor(entry.onMe and ON_YOU_COLOR or classColors and CLASS_BAR_COLORS[entry.classId] or defaultColor)

            row.data.name = entry.name
            local rightStr = self:MeterRowText(rowMode, entry, grandTotal, dur)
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

    if mode == "threat" then
        win.footer:SetText("Bar: enemy health  |  %: your target")
    elseif mode == "death" then
        win.footer:SetText(self.tDeath and "The last hits before you died" or "")
    elseif drilled then
        win.footer:SetText("Click a row to go back")
    elseif win.fight then
        win.footer:SetText(string.format("%s  |  %.0fs  |  %s total", m.name, dur, formatCompact(grandTotal)))
    else
        local critPct = m.myDmgHits > 0 and math.floor((m.myDmgCrits * 100.0 / m.myDmgHits) + 0.5) or 0
        local start = string.format("%.0fs  |  %s total  |  %d%% crit  |  ",
            m.startedAt and dur or 0, formatCompact(grandTotal), critPct)
        local text = start .. string.format("%d interrupts  |  %d armor broken", m.myInterrupts, m.myArmor)
        if Apollo.GetTextWidth("CRB_InterfaceSmall", text) > (win.footer:GetWidth() or 0) then
            text = start .. string.format("%d int  |  %d armor", m.myInterrupts, m.myArmor)
        end
        win.footer:SetText(text)
    end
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
        self:CheckThreatTarget()
        local m = self.tMeter
        if self.bMeterVisible and m then
            -- The clock only runs during a fight; one last redraw when it stops
            local now = GameLib and GameLib.GetGameTime and GameLib.GetGameTime() or 0
            local running = m.lastEventAt and self:MeterFightGoesOn(now) or false
            if m.dirty or running or m.bWasRunning or self:ShowsThreat() then self:RefreshMeterUI() end
            m.bWasRunning = running
        end
    end

    self:SnapWindows()
    self:ShowAggroGlow()
    self:UpdateFade()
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
    if tgtIsPlayer and rawDmg > 0 then
        local hits = self.tRecentHits
        hits[#hits + 1] = { spell = spellName, actor = getUnitName(tEventArgs.unitCaster), amount = rawDmg, at = gameNow() }
        if #hits > RECAP_HITS then table.remove(hits, 1) end
    end
    if tgtIsPlayer and tEventArgs.bTargetKilled then self:NoteDeath(gameNow()) end
    if srcInGroup and not tgtInGroup then self:NoteEnemy(tEventArgs.unitTarget, true) end
    if tgtInGroup and not srcInGroup then self:NoteEnemy(tEventArgs.unitCaster, true) end
    if rawDmg > 0 and (srcInGroup or tgtInGroup) then
        local now = GameLib and GameLib.GetGameTime and GameLib.GetGameTime() or 0
        self:EnsureMeterEncounter(now)
        if srcInGroup and not tgtInGroup and srcOwner then
            local cid = srcOwner.GetClassId and mapClassId(srcOwner:GetClassId()) or 0
            self:RecordMeterEntry(self.tMeter.dmgByUnit, getUnitName(srcOwner), rawDmg, cid, isCrit)
            self:RecordSkill("dps", getUnitName(srcOwner), spellName, rawDmg, isCrit)
            local foeName = getUnitName(tEventArgs.unitTarget)
            self.tMeter.foeDamage[foeName] = (self.tMeter.foeDamage[foeName] or 0) + rawDmg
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
            self:RecordSkill("taken", getUnitName(tgtOwner), spellName, rawDmg, isCrit)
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
        self:RecordSkill("hps", getUnitName(srcOwner), tEventArgs.strSpellName or getSpellName(tEventArgs.splCallingSpell),
            healAmt, isCrit)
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
    if bInCombat then self:NoteEnemy(unit) end
    -- A fight starting closes the meter's menu and report box, so they're not in your way
    if bInCombat and unit and unit.IsThePlayer and unit:IsThePlayer() then
        if self.wndMeterMenu then self.wndMeterMenu:Close() end
        if self.wndConfirm then self:OnConfirmCancel() end
    end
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
    self.tMeter.skills.dps[myName] = self.tMeter.mySkills -- so a click on your row has something to show
    self.tMeter.myDmgHits = 3
    self.tMeter.myDmgCrits = 2
    self.tMeter.myInterrupts = 1
    self.tMeter.myArmor = 3
    self.tMeter.controlByUnit = {
        [myName] = { name = myName, total = 4, hits = 0, crits = 0, armor = 3, interrupts = 1, classId = myClass },
        ["Stalker Ally"] = { name = "Stalker Ally", total = 2, hits = 0, crits = 0, armor = 2, interrupts = 0, classId = 5 },
    }
    self.tTestEnemies = {
        { name = "Ohmna", onMe = true, text = "on you  (100%)", health = 0.7 },
        { name = "Ravenous Skeech", onMe = false, text = "on Stalker Ally", health = 0.45 },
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
        say("Commands: /cb meter | /cb window | /cb undo | /cb lock | /cb reset | /cb reset position | /cb test")
    elseif sub == "meter" then
        self:ToggleMeter()
        say("[CombatBridge] In-game meter " .. (self.bMeterVisible and "SHOWN" or "HIDDEN"))
    elseif sub == "window" then
        self:AddMeterWindow()
    elseif sub == "undo" then
        self:UndoClose()
    elseif sub == "reset" and args[2] == "position" then
        for _, win in ipairs(self.tWindows) do self:ResetMeterPosition(win) end
        say("[CombatBridge] In-game meter moved back to its first position.")
    elseif sub == "reset" then
        self:ResetMeterEncounter()
        say("[CombatBridge] In-game meter reset.")
    elseif sub == "lock" then
        local locked = not (self.tWindows[1] and self.tWindows[1].locked)
        for _, win in ipairs(self.tWindows) do self:SetMeterLocked(win, locked) end
        say("[CombatBridge] In-game meter " .. (locked and "locked" or "unlocked"))
    elseif sub == "test" then
        self:InjectTestBurst()
    else
        say("[CombatBridge] Unknown option. Type /cb to see them all.")
    end
end

local CombatBridgeInst = CombatBridge:new()
CombatBridgeInst:Init()
