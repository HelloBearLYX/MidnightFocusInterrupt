local ADDON_NAME, addon = ...
local L = LibStub("AceLocale-3.0"):GetLocale(ADDON_NAME)

---@class FocusInterrupt
---@field frame frame frame for FocusInterrupt cast bar
---@field active boolean if the FocusInterrupt active
---@field interruptID integer interrupt id
---@field lastKickTime C_Timer? timer for the last kick check
---@field subInterrupt integer? if there is a second interrupt
---@field timer C_Timer? timer to handle interrupt fade out
---@field cooldownColor ColorMixin? color for interrupt on cooldown cast
---@field interruptibleColor ColorMixin? color for interruptible cast
---@field notInterruptibleColor ColorMixin? color for NOT interruptible cast
---@field interruptedColor ColorMixin? color for interrupted fade time
---@field mainKickCooldown number? cooldown for the main interrupt
---@field modName string module name for db access
local FocusInterrupt = {
    modName = "FocusInterrupt",
    frame = CreateFrame("Frame", ADDON_NAME .. "_FocusInterrupt", UIParent),
    bars = {},
    kickIcon = nil,
    warlockEventFrame = nil,
    lastPet = nil, -- for Demo Warlock, to record the last interrupt used, as the interruptID is switched by pet summoned
}

-- MARK: Constants
local UNKNOWN_SPELL_TEXTURE = 134400
local SPARK_WIDTH = 2
local INTERRUPT_BY_CLASS = {
    DEATHKNIGHT = {DEFAULT = {spellID = 47528, cooldown = 15}}, -- Mind Freeze
    DEMONHUNTER = {DEFAULT = {spellID = 183752, cooldown = 15}}, -- Disrupt
    DRUID = {BALANCE = {spellID = 78675, cooldown = 60}, DEFAULT = {spellID = 106839, cooldown = 15}},
    EVOKER = {DEFAULT = {spellID = 351338, cooldown = 24}}, -- Quell
    HUNTER = {DEFAULT = {spellID = 147362, cooldown = 24}, SURVIVAL = {spellID = 187707, cooldown = 15}},
    MAGE = {DEFAULT = {spellID = 2139, cooldown = 24}}, -- Counterspell
    MONK = {DEFAULT = {spellID = 116705, cooldown = 15}}, -- Spear Hand Strike
    PALADIN = {DEFAULT = {spellID = 96231, cooldown = 15}, PROTECTION_SUB = {spellID = 31935, cooldown = 15}}, -- Rebuke
    PRIEST = {DEFAULT = {spellID = 15487, cooldown = 30}}, -- Silence
    ROGUE = {DEFAULT = {spellID = 1766, cooldown = 15}}, -- Kick
    SHAMAN = {DEFAULT = {spellID = 57994, cooldown = 15}}, -- Wind Shear
    WARLOCK = {DEFAULT = {spellID = 119910, cooldown = 24}, DEMONOLOGY = {spellID = 119914, cooldown = 30}, DEMONOLOGY_SUB = {spellID = 132409, cooldown = 60}, GRIMOIRE = {spellID = 1276467, cooldown = 120}},
    WARRIOR = {DEFAULT = {spellID = 6552, cooldown = 15}, PROTECTION_SUB = {spellID = 386071, cooldown = 60}}, -- Pummel
}
local WARLOCK_PET_SUMMON = {
    [30146] = {spellID = INTERRUPT_BY_CLASS["WARLOCK"]["DEMONOLOGY"].spellID, cooldown = INTERRUPT_BY_CLASS["WARLOCK"]["DEMONOLOGY"].cooldown}, -- Felguard
    [691] = {spellID = INTERRUPT_BY_CLASS["WARLOCK"]["DEFAULT"].spellID, cooldown = INTERRUPT_BY_CLASS["WARLOCK"]["DEFAULT"].cooldown}, -- Felhunter
}
local WARLOCK_PET_PLAYER = {
    [19647] = 119910, -- Felhunter
    [119914] = 119914, -- Felguard
}
local FOCUS_MACRO_NAME = "HBT_SetFocus"
local FOCUS_MACRO_ICON = "ability_hunter_mastermarksman"
local FOCUS_MACRO_BODY = "/clearfocus\n/focus [@mouseover,exists][]\n/tm [@mouseover,exists][] %d"

-- MARK: Create KickIcon

---Create a single icon(border + texture) frame parented to the kick icon container
local function CreateKickIconTexture(container)
    local icon = CreateFrame("Frame", nil, container)
    icon.border = CreateFrame("Frame", nil, icon, "BackdropTemplate")
    icon.border:SetAllPoints()
    icon.border:SetBackdrop({edgeFile = "Interface\\Buttons\\WHITE8x8", edgeSize = 1, insets = {left = 1, right = 1, top = 1, bottom = 1}})
    icon.border:SetBackdropBorderColor(0, 0, 0, 1)
    icon.icon = icon:CreateTexture(nil, "ARTWORK")
    icon.icon:SetAllPoints()

    return icon
end

---Create the kick icon container holding both the main and sub icon frames, so dragging the container moves both
local function CreateKickIcon(self)
    local container = CreateFrame("Frame", nil, self.frame)
    container.active = false
    container:Hide()

    container.mainIcon = CreateKickIconTexture(container)
    container.subIcon = CreateKickIconTexture(container)
    container.subIcon:Hide()

    return container
end

-- MARK: Initialize

---Initialize(Constructor)
---@return FocusInterrupt FocusInterrupt a FocusInterrupt object
function FocusInterrupt:Initialize()
    self.bars.focus = self:CreateBar()
    self.bars.focus.active = false

    if addon.db[self.modName]["EnabledTargetBar"] then
        self.bars.target = self:CreateBar()
        self.bars.target.active = false
    end

    -- always create the kick icons, whether they are in use is tracked via .active instead of their existence
    self.kickIcon = CreateKickIcon(self)

    return self
end

-- private methods

-- MARK: Focus Macro

---Create/update the "SetFocus_HBT" macro so its raid mark number matches the configured kick mark
---@param self FocusInterrupt self
local function UpdateFocusMacro(self)
    local body = FOCUS_MACRO_BODY:format(addon.db[self.modName]["KickMark"])
    local index = GetMacroIndexByName(FOCUS_MACRO_NAME)
    if index and index > 0 then
        EditMacro(index, FOCUS_MACRO_NAME, FOCUS_MACRO_ICON, body)
    elseif GetNumMacros() >= 120 then
        addon.Utility:print(L["GeneralMacroSlotsFull"] .. FOCUS_MACRO_NAME)
    else
        CreateMacro(FOCUS_MACRO_NAME, FOCUS_MACRO_ICON, body)
    end
end

-- MARK: Kick Mark Handler
local function NotifyKickMark(self)
    if not addon.db[self.modName]["EnabledMarkNotification"] then return end

    local mark = string.format("{rt%d}", addon.db[self.modName]["KickMark"])
    local msg = L["KickMarkMessage"]:format(mark)

    if IsInGroup() and not IsInRaid() then
        C_ChatInfo.SendChatMessage(msg, "PARTY")
    end
end

-- MARK: Get Demo Warlock ID
local function SetDemoWarlockInterrupt(self, unit, spellID)
    if unit == "player" and WARLOCK_PET_SUMMON[spellID] then
        self.interruptID = WARLOCK_PET_SUMMON[spellID].spellID
        self.mainKickCooldown = WARLOCK_PET_SUMMON[spellID].cooldown
        self.lastPet = spellID
    end
end

local function InitializeDemoWarlockInterruptIDSwitch(self)
    -- 12.1 since some Demo Warlock use the regular warlock interrupt
    -- need to switch the interrupt id according to the pet uses
    -- use "UNIT_SPELLCAST_SUCCEEDED" of "player" to determine which interruptID is
    -- however, another event frame is needed for this, as the focus/target frame is always registered with "focus" or "target"
    self.warlockEventFrame = CreateFrame("Frame", nil, self.frame)
    self.warlockEventFrame:RegisterUnitEvent("UNIT_SPELLCAST_SUCCEEDED", "player")
    self.warlockEventFrame:SetScript("OnEvent", function(_, _, ...)
        local unit, _, spellID = ...
        SetDemoWarlockInterrupt(self, unit, spellID)
    end)

    -- defaultly the last pet is Felguard
    -- if the player is first time to switch to Demo Warlock/enter the world
    -- defaultly, set the lastPet to Felguard, as it is the most common pet for Demo Warlock
    -- otherwise, use the lastPet to determine the interruptID
    if not self.lastPet then
        -- check pet family if possible
        local petFamily
        if UnitExists("pet") then
            petFamily = UnitCreatureFamily("pet")
        end

        if petFamily == L["PetFamily"]["Felhunter"] then
            SetDemoWarlockInterrupt(self, "player", 691) -- Felhunter
        else
            SetDemoWarlockInterrupt(self, "player", 30146) -- Felguard
        end
    end

    return WARLOCK_PET_SUMMON[self.lastPet].spellID, WARLOCK_PET_SUMMON[self.lastPet].cooldown
end

-- MARK: Get Interrupt ID

---Get interruptID depending on class and spec of the player
---@param self FocusInterrupt self
---@return integer interruptID the interrupt spell ID
local function GetInterruptSpellID(self)
    local interruptSpellID = INTERRUPT_BY_CLASS[addon.states["playerClass"]].DEFAULT.spellID
    local mainKickCooldown = INTERRUPT_BY_CLASS[addon.states["playerClass"]].DEFAULT.cooldown
    if self.subInterrupt then
        self.subInterrupt = nil
    end

    if addon.states["playerSpec"] == 266 then -- demonology warlock
        -- 12.05 the GRIMOIRE and subInterrupt was removed from demo warlock, temperarily keep the code but diasable this function
        -- self.subInterrupt = INTERRUPT_BY_CLASS[addon.states["playerClass"]].DEMONOLOGY_SUB

        -- then initialize the event frame to switch interruptID according to the pet summoned
        -- it also automatically set the self.interruptID
        interruptSpellID, mainKickCooldown = InitializeDemoWarlockInterruptIDSwitch(self)
    elseif addon.states["playerSpec"] == 102 then -- balance druid
        interruptSpellID = INTERRUPT_BY_CLASS[addon.states["playerClass"]].BALANCE.spellID
        mainKickCooldown = INTERRUPT_BY_CLASS[addon.states["playerClass"]].BALANCE.cooldown
    elseif addon.states["playerSpec"] == 255 then -- survival hunter
        interruptSpellID = INTERRUPT_BY_CLASS[addon.states["playerClass"]].SURVIVAL.spellID
        mainKickCooldown = INTERRUPT_BY_CLASS[addon.states["playerClass"]].SURVIVAL.cooldown
    elseif addon.states["playerSpec"] == 66 then -- protection paladin
        self.subInterrupt = INTERRUPT_BY_CLASS[addon.states["playerClass"]].PROTECTION_SUB.spellID
        mainKickCooldown = INTERRUPT_BY_CLASS[addon.states["playerClass"]].PROTECTION_SUB.cooldown
    elseif addon.states["playerSpec"] == 73 then -- protection warrior
        self.subInterrupt = INTERRUPT_BY_CLASS[addon.states["playerClass"]].PROTECTION_SUB.spellID
        mainKickCooldown = INTERRUPT_BY_CLASS[addon.states["playerClass"]].PROTECTION_SUB.cooldown
    end

    return interruptSpellID, mainKickCooldown
end

-- MARK: Get Bar Color

---Set statusBar color for the cast
---@param self FocusInterrupt self
---@param interrupted boolean is cast interrupted already(never use secret-value)
---@param notInterruptible boolean is Not-interruptible cast
---@param isInterruptReady boolean is Interrupt ready
---@param subInterruptReady boolean? is subInterrupt ready(optional)
local function GetBarColor(self, interrupted, notInterruptible, isInterruptReady, subInterruptReady)
    local color = self.interruptibleColor
    if interrupted then
        color = C_CurveUtil.EvaluateColorFromBoolean(interrupted, self.interruptedColor, self.interruptibleColor)
        return color
    end

    color = C_CurveUtil.EvaluateColorFromBoolean(isInterruptReady, color, self.cooldownColor)

    if self.subInterrupt then
        color = C_CurveUtil.EvaluateColorFromBoolean(subInterruptReady, self.interruptibleColor, color)
    end

    color = C_CurveUtil.EvaluateColorFromBoolean(notInterruptible, self.notInterruptibleColor, color)

    return color
end

-- MARK: Activate Components

local function ActivateComponent(self, active, unit)
    if active then
        self.bars[unit]:Show()
    else
        self.bars[unit]:Hide()
    end

    if active and self.kickIcon.active then
        self.kickIcon:Show()
    else
        self.kickIcon:Hide()
    end
end

---Get Interrupter from GUID
---@param guid string GUID for the interrupter
---@return string name name of the interrupter
---@return string class class of the interrupter
local function GetInterrupter(guid)
    local name, class
    name = UnitNameFromGUID(guid) -- server is trimmed automatically
    _, class = GetPlayerInfoByGUID(guid)
    
    return name, class
end

-- MARK: Update Kick Icons Style

---Update kick icons, make sure icons are instantialized before use this
---@param self FocusInterrupt self
local function UpdateKickIconsStyle(self)
    local anchorFrom, anchorTo = addon.Utility:GetGrowAnchors(addon.db[self.modName]["KickIconGrow"])
    local iconSize = addon.db[self.modName]["KickIconSize"]
    local zoom = addon.db[self.modName]["focusIconZoom"]
    local isVertical = addon.db[self.modName]["KickIconGrow"] == "UP" or addon.db[self.modName]["KickIconGrow"] == "DOWN"

    -- the container needs room for both icons along the grow axis only when the sub icon is in use
    local width = (not isVertical and self.subInterrupt) and iconSize * 2 or iconSize
    local height = (isVertical and self.subInterrupt) and iconSize * 2 or iconSize

    -- set size of the kick icon container based on grow
    self.kickIcon:SetSize(width, height)
    self.kickIcon:ClearAllPoints()
    self.kickIcon:SetPoint("CENTER", UIParent, "CENTER", addon.db[self.modName]["KickIconX"], addon.db[self.modName]["KickIconY"])

    self.kickIcon.mainIcon:SetSize(iconSize, iconSize)
    self.kickIcon.mainIcon:ClearAllPoints()
    self.kickIcon.mainIcon:SetPoint(anchorFrom, self.kickIcon, anchorFrom, 0, 0)
    self.kickIcon.mainIcon.icon:SetTexCoord(zoom, 1 - zoom, zoom, 1 - zoom)

    self.kickIcon.subIcon:SetSize(iconSize, iconSize)
    self.kickIcon.subIcon:ClearAllPoints()
    self.kickIcon.subIcon:SetPoint(anchorFrom, self.kickIcon.mainIcon, anchorTo, 0, 0)
    self.kickIcon.subIcon.icon:SetTexCoord(zoom, 1 - zoom, zoom, 1 - zoom)
end

--MARK: Update Kick Icons

---Set Interrupt Icons if needed
---@param self FocusInterrupt self
---@param interrupted boolean if the cast is already interrupted
---@param notInterruptible boolean if the cast is not-interruptible
---@param isInterruptReady boolean if the interrupt ready
---@param subInterruptReady boolean? if the sub-interrupt ready
local function UpdateKickIcons(self, interrupted, notInterruptible, isInterruptReady, subInterruptReady)
    if not self.kickIcon.active then return end

    local mainIcon, subIcon = self.kickIcon.mainIcon, self.kickIcon.subIcon

    if interrupted then -- if interrupted already, just hide both icons
        mainIcon:SetAlphaFromBoolean(interrupted, 0, 255)
        if self.subInterrupt then
            subIcon:SetAlphaFromBoolean(interrupted, 0, 255)
        end
        return
    end

    mainIcon:SetAlphaFromBoolean(isInterruptReady)
    mainIcon:SetAlphaFromBoolean(notInterruptible, 0, mainIcon:GetAlpha())

    if self.subInterrupt then
        subIcon:SetAlphaFromBoolean(subInterruptReady)
        subIcon:SetAlphaFromBoolean(notInterruptible, 0, subIcon:GetAlpha())
    end
end

-- MARK: Interrupt Handle

---Interrupt Handler
---@param self FocusInterrupt self
---@param unit string the unit being interrupted
---@param guid string GUID for the interrupter
local function InterruptHandler(self, unit, guid)
    local interrupter, class = GetInterrupter(guid)

    if addon.db[self.modName]["ShowInterrupter"] then
        self.bars[unit].spellText:SetText(L["Interrupted"] .. ": " .. C_ClassColor.GetClassColor(class or "WARLOCK"):WrapTextInColorCode(interrupter))
        self.bars[unit].targetText:SetText("")
    else
        self.bars[unit].spellText:SetText(L["Interrupted"])
        self.bars[unit].targetText:SetText("")
    end
    local color = GetBarColor(self, true, false, false, false) -- change color to interrupted color
    self.bars[unit].statusBar:GetStatusBarTexture():SetVertexColor(color:GetRGBA())

    UpdateKickIcons(self, true, false, false, false) -- hide interrupt icons
    self.bars[unit].active = false

    if self.bars[unit].timer then
        self.bars[unit].timer:Cancel()
    end

    self.bars[unit].timer = C_Timer.NewTimer(addon.db[self.modName]["InterruptedFadeTime"], function ()
        self.bars[unit].timer = nil
        ActivateComponent(self, false, unit)
    end)

    -- play a successful interrupt sound
    -- local sound = addon.LSM:Fetch("sound", addon.db[self.modName]["InterruptedSound"])
    -- if sound and not addon.db[self.modName]["Mute"] then
    --     PlaySoundFile(sound, addon.db[self.modName]["SoundChannel"] or "Master")
    -- end
end

-- MARK: Get Interrupt Ready

---Get if the interrupt is ready for use
---@param self FocusInterrupt self
---@param isSubInterrupt boolean if the interrupt to be checked is sub-interrupt
---@return boolean if the interrupt is ready, if sub-interrupt is not enabled, only return false for sub-interrupt
local function IsInterruptReady(self, isSubInterrupt)
    if isSubInterrupt then
        if not self.subInterrupt then
            return false
        end

        -- 12.0 Demo warlock dual-interrupt was removed, so this part is disabled for now
        -- if addon.states["playerSpec"] == 266 then -- demonology warlock
        --     if not C_SpellBook.IsSpellInSpellBook(self.subInterrupt) then
        --         return C_SpellBook.IsSpellInSpellBook(INTERRUPT_BY_CLASS["WARLOCK"]["GRIMOIRE"])
        --     end
        -- end

        -- 12.05 new API can ignore GCD
        return C_Spell.GetSpellCooldownDuration(self.subInterrupt, true):IsZero()
    else
        return C_Spell.GetSpellCooldownDuration(self.interruptID, true):IsZero()
    end
end

-- MARK: OnUpdate

---Handle Casts by passed information
---@param self FocusInterrupt self
---@param unit string the unit being handled
---@param duration LuaDurationObject Blizzard's LuaDurationObject
---@param isChannel boolean if the cast is a channel cast
local function OnUpdate(self, unit, duration, isChannel, notInterruptible)
    -- after 3.2, self.active is still significant to halt update, but control it in RegisterEvent instead of handler
    if not self.bars[unit].active then
        return
    end

    -- get remaining time by cast types
    local remaining
    if isChannel then
        remaining = duration:GetRemainingDuration()
    else
        remaining = duration:GetElapsedDuration()
    end

    -- update statusBar)
    self.bars[unit].statusBar:SetValue(remaining)
    
    -- update time text
    -- considering remove total duration text
    if addon.db[self.modName]["ShowTotalTime"] then
        self.bars[unit].timeText:SetText(string.format("%.1f/%.1f", duration:GetRemainingDuration(), duration:GetTotalDuration()))
    else
        self.bars[unit].timeText:SetText(string.format("%.1f", duration:GetRemainingDuration()))
    end

    -- general interrupt cooldown check
    local isInterruptReady = IsInterruptReady(self, false)

    -- for Demonology Warlocks/Two interrupts specs
    -- since the GRIMOIRE is also a kick, this part can only used for Demo Warlock so far. Prot Paladin cannot use this as GCD issue(IsZero includes GCD)
    local subInterruptReady = IsInterruptReady(self, true)

    -- handle colors for the statusBar
    -- after 3.2 use color constrol instead of overlays
    local color = GetBarColor(self, false, notInterruptible, isInterruptReady, subInterruptReady)
    self.bars[unit].statusBar:GetStatusBarTexture():SetVertexColor(color:GetRGBA())

    -- handle interrupt icons
    UpdateKickIcons(self, false, notInterruptible, isInterruptReady, subInterruptReady)

    -- Hidden-Control
        -- As secret-value cannot compute, even compare between secret-values are not allowed
        -- use func(bool, trueVal, falseVal) to replace not/and/or
        -- NOT: reverse the values, then
            -- func(bool, trueVal = falseVal, falseVal = trueVal)
        -- AND: any false is false -> need currentVal = value after first bool execution, then
            -- func(bool, trueVal = trueVal, falseVal = falseVal) + func(bool, trueVal = currentVal, falseVal = falseVal)
        -- OR: any true is true -> need currentVal = value after first bool execution, then
            -- func(bool, trueVal = trueVal, falseVal = falseVal) + func(bool, trueVal = trueVal, falseVal = currentVal)
    if addon.db[self.modName]["CooldownHide"] then
        -- func(isInterruptReady or subInterruptReady, show, hide)
            -- func = Region:SetAlphaFromBoolean(bool, trueVal, falseVal)
            -- show = 255
            -- hide = 0
            -- currentVal = frame:GetAlpha()
        self.bars[unit]:SetAlphaFromBoolean(isInterruptReady) -- func(isInterruptReady, show, hide)
        if self.subInterrupt then
            self.bars[unit]:SetAlphaFromBoolean(subInterruptReady, 255, self.bars[unit]:GetAlpha()) -- func(subInterruptReady, show, currentVal)
        end
    end

    if addon.db[self.modName]["NotInterruptibleHide"] then
        -- func(any(InterruptReady) and not notInterruptible, show hide)
            -- any(InterruptReady) is above, then func(not notInterruptible, currentVal, hide)
            -- then, func(notInterruptible, hide, currentVal)
        self.bars[unit]:SetAlphaFromBoolean(notInterruptible, 0, self.bars[unit]:GetAlpha())
    end
end

-- MARK: Update InterruptID

---Determine whether the kick icons should be active and set their textures, the icon frames themselves always exist
---@param self FocusInterrupt self
local function LoadInterruptIcon(self)
    -- if show kick icon and (not only demo warlock or (only demo warlock and spec is demo)) -> show kick icon
    if addon.db[self.modName]["ShowKickIcons"] and (not addon.db[self.modName]["ShowDemoWarlockOnly"] or (addon.db[self.modName]["ShowDemoWarlockOnly"] and self.subInterrupt)) then
        self.kickIcon.active = true
        self.kickIcon.mainIcon.icon:SetTexture(C_Spell.GetSpellInfo(self.interruptID).iconID or UNKNOWN_SPELL_TEXTURE) -- set main kick icon texture

        if self.subInterrupt then -- if demo warlock/protection sub-interrupt, also load the sub icon
            self.kickIcon.subIcon:Show()
            self.kickIcon.subIcon.icon:SetTexture(C_Spell.GetSpellInfo(self.subInterrupt).iconID or UNKNOWN_SPELL_TEXTURE) -- set sub kick icon texture
        else
            self.kickIcon.subIcon:Hide()
        end
    else
        self.kickIcon:Hide()
        self.kickIcon.active = false
        self.kickIcon.subIcon:Hide()
    end

    UpdateKickIconsStyle(self) -- the container's size depends on whether the sub icon is in use
end

---Update FocusInterrupt's interruptID
---@param self FocusInterrupt self
local function UpdateInterruptId(self)
    self.interruptID, self.mainKickCooldown = GetInterruptSpellID(self)

    LoadInterruptIcon(self)
end

---Handle Kick Spark
---@param self FocusInterrupt self
---@param unit string the unit being handled
---@param isChannel boolean if the cast is a channel cast
---@param duration LuaDurationObject Blizzard's LuaDurationObject
local function HandleKickSpark(self, unit, isChannel, duration)
    if not self.kickCooldown then return end

    local bar = self.bars[unit]
    -- set the kick spark
    bar.sparkStatusBar:SetMinMaxValues(0, duration:GetTotalDuration())
    -- TODO: Since Blizzard currently only allow white-listed duration can be passed to the status bar, must maintain the main kick cooldown in this module manually
    -- fortunately, the kick failure check has the player cast event tracked, so track the hard-coded main kick cooldown accordingly
    -- now, the data(hard-coded main kick cooldown) is used to maintain the status bar manually, may need to update the cooldown data if any changes
    -- leave this part a TODO for the possibility if Blizzard changes their retarded mind
    local cooldown = self.kickCooldown -- C_Spell.GetSpellCooldownDuration(self.interruptID, true)
    bar.sparkStatusBar:SetValue(cooldown:GetRemainingDuration())
    bar.sparkStatusBar:SetAlphaFromBoolean(cooldown:IsZero(), 0, 255)
    -- channel cast are left to right, but built-in api does not privide a way to reverse the status bar
    -- so, only reverse the status fill and re-anchor the spark texture to left instead of right
    if isChannel then
        bar.sparkStatusBar:SetReverseFill(true)
        bar.sparkStatusBar.texture:ClearAllPoints()
        bar.sparkStatusBar.texture:SetPoint("CENTER", bar.sparkStatusBar:GetStatusBarTexture(), "LEFT", 0, 0)
    else
        bar.sparkStatusBar:SetReverseFill(false)
        bar.sparkStatusBar.texture:ClearAllPoints()
        bar.sparkStatusBar.texture:SetPoint("CENTER", bar.sparkStatusBar:GetStatusBarTexture(), "RIGHT", 0, 0)
    end
end

-- MARK: Handler

---Handler for FocusInterrupt
---@param self FocusInterrupt self
---@param unit string the unit to handle
local function Handler(self, unit)
    if addon.db[self.modName][unit .. "HideFriendly"] and UnitIsFriend("player", unit) then
        self.bars[unit].active = false
        ActivateComponent(self, false, unit)
        return
    end

    -- auto detemine isChannel and handle focus change situation
    -- check if this cast is a channel cast -> check if it is a cast
    local name, _, texture, _, _, _, notInterruptible, _ = UnitChannelInfo(unit)
    local isChannel = false
    if name then -- channel cast
        isChannel = true
    else -- NOT channel
        name, _, texture, _, _, _, _, notInterruptible, _ =  UnitCastingInfo(unit)
    end
    
    if not name then -- not a cast (for switching focus to a new unit)
        -- if the new focus is not casting, halt it 
        self.bars[unit].active = false
        ActivateComponent(self, false, unit)
        return
    end

    -- get duration according to cast types
    local duration
    if isChannel then
        duration = UnitChannelDuration(unit)
    else
        duration = UnitCastingDuration(unit)
    end

    -- handle target
    -- channel target is not naturally provided through API, a complicated way is to use focus's target but involves more events and too much excessive information
    local target = UnitSpellTargetName(unit) -- only attempt to get non-channel cast target
    if target then
        local targetNameTrimed = target
        if not issecretvalue(target) then
            targetNameTrimed = (select(1, UnitName(target))) or target -- trim server name for formatting if possible
        end

        self.bars[unit].spellText:SetText(name)
        self.bars[unit].targetText:SetText(C_ClassColor.GetClassColor(UnitSpellTargetClass(unit) or "PRIEST"):WrapTextInColorCode(targetNameTrimed))
    else
        self.bars[unit].spellText:SetText(name)
        self.bars[unit].targetText:SetText("")
    end

    -- handle icon
    self.bars[unit].icon:SetTexture(texture or UNKNOWN_SPELL_TEXTURE)

    -- set the max time earlier for performance
    self.bars[unit].statusBar:SetMinMaxValues(0, duration:GetTotalDuration())

    -- handle kick spark
    -- since new duration object API adjusted, temperarily use pcall to handle potential errors
    HandleKickSpark(self, unit, isChannel, duration)

    -- still use "OnUpdate", as there are many things we need to keep real-time update
    -- attempted to restrict the refresh rate(update interval), but a smooth function is highly demanded for it -> temperarily gave it up
    self.bars[unit]:SetScript("OnUpdate", function (_, _)
        OnUpdate(self, unit, duration, isChannel, notInterruptible)
    end)

    -- use alpha hiden instead of Hide() to prevent bugs on any hooked script or potential future hooked script
    self.bars[unit]:SetAlphaFromBoolean(addon.db[self.modName]["Hidden"], 0, 255)

    -- Play sound for any cast(since "UNIT_SPELLCAST_INTERRUPTIBLE" event is not activated by Blizzard yet, delete this snippet if the event gets activated in the future)
    local soundFile = addon.LSM:Fetch("sound", addon.db[self.modName]["SoundMedia"])
    if not addon.db[self.modName]["Mute"] and soundFile then
        PlaySoundFile(soundFile, addon.db[self.modName]["SoundChannel"])
    end

    ActivateComponent(self, true, unit) -- show components if they are hidden by settings
end

-- MARK: Update Bar Style

---Update style of a bar
---@param self FocusInterrupt self
---@param unit string unit key for the bar to be updated style
local function UpdateBarStyle(self, unit)
    local bar = self.bars[unit]
    -- frame strata level for the bar
    bar:SetFrameStrata(addon.db[self.modName]["FrameStrata"] or "HIGH")
    -- basic size and position of bar
    bar:SetSize(addon.db[self.modName][unit .. "Width"], addon.db[self.modName][unit .. "Height"])
    bar:SetPoint("CENTER", UIParent, "CENTER", addon.db[self.modName][unit .. "X"], addon.db[self.modName][unit .. "Y"])

    -- background is kind of Blizzard's texture, only color and alpha are customizable
    self.bars[unit].background:SetColorTexture(0, 0, 0, addon.db[self.modName][unit .. "BackgroundAlpha"])

    -- icon zoom and size
    local icon = self.bars[unit].icon
    icon:SetTexCoord( -- prevent Blizzard's raw icons' border and fill all space with texture
        addon.db[self.modName][unit .. "IconZoom"],
        1 - addon.db[self.modName][unit .. "IconZoom"],
        addon.db[self.modName][unit .. "IconZoom"],
        1 - addon.db[self.modName][unit .. "IconZoom"]
    )
    icon:SetSize(addon.db[self.modName][unit .. "Height"], addon.db[self.modName][unit .. "Height"]) -- keep icon has the same height as bar and keep it a cube

    -- bar texture and size
    -- after 3.2, only keep one status bar instead of 3(1 bar + 2 overlays)
    local totalWidth = addon.db[self.modName][unit .. "Width"] - addon.db[self.modName][unit .. "Height"]
    local totalHeight = addon.db[self.modName][unit .. "Height"]
    local statusBar = self.bars[unit].statusBar
    statusBar:SetStatusBarTexture(addon.LSM:Fetch("statusbar", addon.db[self.modName][unit .. "Texture"]))
    statusBar:SetSize(totalWidth, totalHeight)
    statusBar:GetStatusBarTexture():SetVertexColor(self.interruptibleColor:GetRGBA())
    local sparkColor = CreateColor(addon.Utility:HexToRGB(addon.db[self.modName]["SparkColor"]))
    local sparkWidth = addon.db[self.modName]["SparkWidth"] or SPARK_WIDTH
    statusBar.spark:SetSize(sparkWidth, totalHeight)
    statusBar.spark:SetColorTexture(sparkColor:GetRGBA())
    if addon.db[self.modName]["Spark"] then
        statusBar.spark:SetPoint("CENTER", statusBar:GetStatusBarTexture(), "RIGHT", 0, 0)
    else
        statusBar.spark:ClearAllPoints()
    end

    -- font/text positions
    local realLength = addon.db[self.modName][unit .. "Width"] - addon.db[self.modName][unit .. "Height"]
    -- spell text
    local spellText = self.bars[unit].spellText
    spellText:SetFont(
        addon.LSM:Fetch("font", addon.db[self.modName][unit .. "Font"]) or addon.DEFAULTS.font,
        addon.db[self.modName][unit .. "FontSize"],
        "OUTLINE"
    )
    spellText:SetPoint("LEFT", self.bars[unit], "LEFT", addon.db[self.modName][unit .. "Height"], 0)
    spellText:SetSize(addon.db[self.modName]["SpellProportion"] * realLength, addon.db[self.modName][unit .. "FontSize"]) -- how much propotion of space is allowd
    -- target text
    local targetText = self.bars[unit].targetText
    targetText:SetFont(
        addon.LSM:Fetch("font", addon.db[self.modName][unit .. "Font"]) or addon.DEFAULTS.font,
        addon.db[self.modName][unit .. "FontSize"],
        "OUTLINE"
    )

    targetText:SetSize(addon.db[self.modName]["TargetProportion"] * realLength, addon.db[self.modName][unit .. "FontSize"]) -- how much propotion of space is allowd
    if addon.db[self.modName]["ShowTarget"] then
        targetText:Show()
    else
        targetText:Hide()
    end

    -- time text
    local timeText = self.bars[unit].timeText
    timeText:SetFont(
        addon.LSM:Fetch("font", addon.db[self.modName][unit .. "Font"]) or addon.DEFAULTS.font,
        addon.db[self.modName][unit .. "FontSize"],
        "OUTLINE"
    )
    timeText:SetSize(addon.db[self.modName]["TimeProportion"] * realLength, addon.db[self.modName][unit .. "FontSize"]) -- how much propotion of space is allowd

    -- kick sparks
    local spark = self.bars[unit].sparkStatusBar
    spark:SetSize(totalWidth, totalHeight)
    spark:SetPoint("RIGHT", statusBar, "RIGHT")
    spark.texture:SetColorTexture(sparkColor:GetRGBA())
    spark.texture:SetSize(sparkWidth, totalHeight)
    if addon.db[self.modName]["KickSpark"] then
        spark.texture:SetPoint("CENTER", spark:GetStatusBarTexture(), "RIGHT", 0, 0)
    else
        spark.texture:ClearAllPoints()
    end
end

--- Handle the start of a cast
---@param self table the FocusInterrupt instance
---@param ... any the event arguments
local function StartCastHandle(self, ...)
    local unit = select(1, ...)
    if self.bars[unit].timer then -- if the interrupted fade Timer is still there, we should immediately halt it and handle new cast
        self.bars[unit].timer:Cancel()
        self.bars[unit].timer = nil
    end
    self.bars[unit].active = true
    Handler(self, unit)
end

--- Handle the stop of a cast
---@param self table the FocusInterrupt instance
---@param ... any the event arguments
local function StopCastHandle(self, ...)
    local unit = select(1, ...)
    if not self.bars[unit].timer then -- since the stop-cast events also triggered after the interrupted-events, must avoid stop-cast events override the interrupted-events
        self.bars[unit].active = false
        ActivateComponent(self, false, unit)
    end
end

--- Handle an interrupted cast
---@param self table the FocusInterrupt instance
---@param ... any the event arguments
local function InterruptedHandle(self, ...)
    local unit, _, _, guid = ... -- if guid != null -> some one interrupted it
    if guid then -- handle interrupted
        InterruptHandler(self, unit, guid)
    else -- potential a normal stop cast
        StopCastHandle(self, ...)
    end
end

--- Handle the failed interrupt check
--- @param self table the FocusInterrupt instance
--- @param ... any the event arguments
local function FailedInterruptCheck(self, ...)
    local spellID = select(3, ...)
    -- a special case for warlock is that player's spellID is different from the pet's spellID with UNIT_SPELLCAST_SUCCEEDED
    -- therefore, must use WARLOCK_PET_PLAYER to check if the spellID belongs to the player's pet
    local mainInterruptPlayerID, subInterruptPlayerID
    if addon.states.playerClass == "WARLOCK" then
        mainInterruptPlayerID = WARLOCK_PET_PLAYER[self.interruptID]
        subInterruptPlayerID =  self.subInterrupt and WARLOCK_PET_PLAYER[self.subInterrupt] or nil
    else
        mainInterruptPlayerID = self.interruptID
        subInterruptPlayerID = self.subInterrupt
    end

    -- apply a secret value check to the spellID to ensure it is valid
    if issecretvalue(spellID) then return end
    -- also check sub-interrupt if it exists
    if spellID == mainInterruptPlayerID or (subInterruptPlayerID and spellID == subInterruptPlayerID) then
        -- a kick is only successful if it is used during an active cast
        -- need to check whether the focus/target exists or not
        -- use UnitIsVisible to check if the focus/target exists instead of UnitExists()
        -- since UnitExists() returns true even if the unit is out of range as long as the focus hasn't been cleared
        local focusActive = true
        local targetActive = true
        -- instead of check all bars, check "focus" and "target" in order to prioritize them for failed interrupt detection
        -- actually, self.bars only contains "focus" and "target" bars, so checking these two units is sufficient

        -- check focus
        if  self.bars["focus"] and UnitIsVisible("focus") then -- check both whether the focus bar exists and the focus unit exists
            focusActive = self.bars["focus"].active
        end
        -- check target
        -- first check, whether the target bar exists, since the target bar may not been initialized
        -- in other words, only check the target unit if the target bar exists
        if  self.bars["target"] then
            if UnitIsVisible("target") then
                targetActive = self.bars["target"].active
            end
        else
            targetActive = false
        end

        local playFailedInterruptSound = not focusActive and not targetActive
        if playFailedInterruptSound then
            -- play the failed interrupt sound if applicable
            local sound = addon.LSM:Fetch("sound", addon.db[self.modName]["FailKickSound"])
            if sound and not addon.db[self.modName]["Mute"] then
                PlaySoundFile(sound, addon.db[self.modName]["SoundChannel"] or "Master")
            end
        end
    end
end

--- Update the interrupt ID
---@param self table the FocusInterrupt instance
local function UpdateID(self)
    UpdateInterruptId(self)
end

-- public methods
-- MARK: Create Bar

---Create a FocusInterrupt Bar
---@return frame bar the created FocusInterrupt Bar
function FocusInterrupt:CreateBar()
    local bar = CreateFrame("Frame", nil, self.frame)
    bar:Hide()

    bar.background = bar:CreateTexture(nil, "BACKGROUND")
    bar.background:SetAllPoints()

    bar.border = CreateFrame("Frame", nil, bar, "BackdropTemplate")
    bar.border:SetAllPoints()
    bar.border:SetBackdrop({edgeFile = "Interface\\Buttons\\WHITE8x8", edgeSize = 1, insets = {left = 1, right = 1, top = 1, bottom = 1}})
    bar.border:SetFrameLevel(bar:GetFrameLevel() + 10)
    bar.border:SetBackdropBorderColor(0, 0, 0, 1)

    bar.icon = bar:CreateTexture(nil, "ARTWORK")
    bar.icon:SetPoint("LEFT", bar, "LEFT", 0, 0)

    bar.statusBar = CreateFrame("StatusBar", nil, bar)
    bar.statusBar:SetMinMaxValues(0, 1)
    bar.statusBar:SetValue(0)
    bar.statusBar:SetPoint("RIGHT", bar, "RIGHT")
    bar.statusBar.spark = bar.statusBar:CreateTexture(nil, "OVERLAY")

    -- frame which takes texts
    bar.textFrame = CreateFrame("Frame", nil, bar)
    bar.textFrame:SetAllPoints()
    bar.textFrame:SetFrameLevel(bar:GetFrameLevel() + 10)
    -- set spell text
    bar.spellText = bar.textFrame:CreateFontString(nil, "OVERLAY")
    bar.spellText:SetJustifyH("LEFT")
    bar.spellText:SetTextColor(1, 1, 1, 1)
    -- set target text
    bar.targetText = bar.textFrame:CreateFontString(nil, "OVERLAY")
    bar.targetText:SetJustifyH("LEFT")
    bar.targetText:SetPoint("LEFT", bar.spellText, "RIGHT", 0, 0)
    -- set time text
    bar.timeText = bar.textFrame:CreateFontString(nil, "OVERLAY")
    bar.timeText:SetJustifyH("RIGHT")
    bar.timeText:SetTextColor(1, 1, 1, 1)
    bar.timeText:SetPoint("RIGHT", bar, "RIGHT", 0, 0)

    -- set kick spark
    bar.sparkStatusBar = CreateFrame("StatusBar", nil, bar)
    bar.sparkStatusBar:SetStatusBarTexture("Interface\\Buttons\\WHITE8x8")
    bar.sparkStatusBar:GetStatusBarTexture():SetAlpha(0)
    bar.sparkStatusBar.texture = bar.sparkStatusBar:CreateTexture(nil, "OVERLAY")
    -- ensure the kick spark does not draw outside its bounds
    -- since the secret values cannot be compared, just clip the children elements out of bounds
    bar.sparkStatusBar:SetClipsChildren(true)

    return bar
end

-- MARK: UpdateStyle

---Update style settings and render them in-game for FocusInterrupt
function FocusInterrupt:UpdateStyle()
    -- color settings
    -- after 3.2, by accessing texture's color instead of SetStatusBarColor() to use secret-value to decide color instead of overlays manipulations
    self.cooldownColor = CreateColorFromHexString(addon.db[self.modName]["CooldownColor"])
    self.interruptibleColor = CreateColorFromHexString(addon.db[self.modName]["InterruptibleColor"])
    self.notInterruptibleColor = CreateColorFromHexString(addon.db[self.modName]["NotInterruptibleColor"])
    self.interruptedColor = CreateColorFromHexString(addon.db[self.modName]["InterruptedColor"])

    for unit, _ in pairs(self.bars) do
        UpdateBarStyle(self, unit)
    end

    UpdateKickIconsStyle(self) -- the kick icons always exist, only style (size/position) needs refreshing here

    if not self.macroLoaded then -- only sync the focus macro once, further updates go through UpdateFocusMacro directly
        self:UpdateFocusMacro()
        self.macroLoaded = true
    end
end

-- MARK: Update Focus Macro

---Public accessor to sync the "SetFocus_HBT" macro with the configured kick mark
function FocusInterrupt:UpdateFocusMacro()
    UpdateFocusMacro(self)
end

function FocusInterrupt:ToggleMarkNotification(value)
    if value then
        if not self.frame:IsEventRegistered("READY_CHECK") then
            addon.core:RegisterEvent("READY_CHECK", self.frame, self.modName)
            self.frame:SetScript("OnEvent", function(_, event, ...)
                if event == "READY_CHECK" then
                    NotifyKickMark(self)
                end
            end)
        end
    else
        if self.frame:IsEventRegistered("READY_CHECK") then
            addon.core:UnregisterEvent("READY_CHECK", self.frame, self.modName)
            self.frame:SetScript("OnEvent", nil)
        end
    end
end

-- MARK: Test

---Test Mode for FocusInterrupt
---@param on boolean turn the Test mode on or off
function FocusInterrupt:Test(on)
    local function TestBar(unit)
        -- generate a demo cast bar
        self.bars[unit].active = true
        local name, target = "TestSpell", "Target"
        self.bars[unit].spellText:SetText(name)
        self.bars[unit].targetText:SetText(C_ClassColor.GetClassColor("WARLOCK"):WrapTextInColorCode(target))
        
        self.bars[unit].icon:SetTexture(UNKNOWN_SPELL_TEXTURE)
        self.bars[unit].statusBar:SetMinMaxValues(0, 30)
        local testDuration = C_DurationUtil.CreateDuration() -- use a Blizzard LuaDurationObject to test
        testDuration:SetTimeFromStart(GetTime(), 30)
        UpdateInterruptId(self)

        addon.Utility:ShowEditFrame(self.bars[unit], addon.db[self.modName], unit .. "X", unit .. "Y", nil, L["FocusInterruptSettings"], self.modName, function() -- drag for re-positioning and capable of running test mode simultaneously
            OnUpdate(self, unit, testDuration, false, false)
        end)

        ActivateComponent(self, true, unit)
    end

    if on then
        for unit, _ in pairs(self.bars) do
            TestBar(unit)
        end

        if addon.db[self.modName]["ShowKickIcons"] then
            self.kickIcon:Show() -- always preview the drag handle in test mode, regardless of ShowKickIcons
            addon.Utility:ShowEditFrame(self.kickIcon, addon.db[self.modName], "KickIconX", "KickIconY", nil, L["InterruptIconsSettings"], self.modName)
        end
    else
        for unit, _ in pairs(self.bars) do
            self.bars[unit].active = false
            ActivateComponent(self, false, unit)
            addon.Utility:HideEditFrame(self.bars[unit])
        end

        if addon.db[self.modName]["ShowKickIcons"] then
            addon.Utility:HideEditFrame(self.kickIcon)
        end
        if addon.db[self.modName]["ShowKickIcons"] then
            if not self.kickIcon.active then -- revert to its real state if the icons are actually disabled
                self.kickIcon:Hide()
            end
        end
    end
end

--MARK: Register Event

---Register events for FocusInterrupt on EventsHandler
function FocusInterrupt:RegisterEvents() -- for cast-start events
    local function BarOnEvent(_, event, ...)
        if event == "UNIT_SPELLCAST_START" or event == "UNIT_SPELLCAST_CHANNEL_START" then
            StartCastHandle(self, ...)
        elseif event == "UNIT_SPELLCAST_STOP" or event == "UNIT_SPELLCAST_FAILED" then
            StopCastHandle(self, ...)
        elseif event == "UNIT_SPELLCAST_INTERRUPTED" or event == "UNIT_SPELLCAST_CHANNEL_STOP" then
            InterruptedHandle(self, ...)
        elseif event == "UNIT_SPELLCAST_INTERRUPTIBLE" then
            -- only play sound
            local soundFile = addon.LSM:Fetch("sound", addon.db[self.modName]["SoundMedia"])
            if not addon.db[self.modName]["Mute"] and soundFile then
                PlaySoundFile(soundFile, addon.db[self.modName]["SoundChannel"])
            end
        elseif event == "PLAYER_FOCUS_CHANGED" then -- only hooked on focus bar
            if self.bars.focus.timer then
                self.bars.focus.timer:Cancel()
                self.bars.focus.timer = nil
            end

            self.bars.focus.active = true
            Handler(self, "focus")
        elseif event == "PLAYER_TARGET_CHANGED" then -- only hooked on target bar if target bar exist
            if self.bars.target.timer then
                self.bars.target.timer:Cancel()
                self.bars.target.timer = nil
            end

            self.bars.target.active = true
            Handler(self, "target")
        end
    end

    -- Register unit spellcast events for each bar
    for unit, bar in pairs(self.bars) do
        -- active cast
        addon.core:RegisterEvent("UNIT_SPELLCAST_START", bar, self.modName, unit)
        addon.core:RegisterEvent("UNIT_SPELLCAST_CHANNEL_START", bar, self.modName, unit)
        -- stop cast
        addon.core:RegisterEvent("UNIT_SPELLCAST_STOP", bar, self.modName, unit)
        addon.core:RegisterEvent("UNIT_SPELLCAST_FAILED", bar, self.modName, unit)
        -- interrupted/stop cast
        addon.core:RegisterEvent("UNIT_SPELLCAST_INTERRUPTED", bar, self.modName, unit)
        addon.core:RegisterEvent("UNIT_SPELLCAST_CHANNEL_STOP", bar, self.modName, unit)
        -- UNIT_SPELLCAST_INTERRUPTIBLE for cast sound only
        -- However, it seems Blizzard has not really activated this event so far, keep the relevant code but commented out for now
        -- addon.core:RegisterEvent("UNIT_SPELLCAST_INTERRUPTIBLE", bar, self.modName, unit)

        -- switch focus/target events
        if unit == "focus" then
            addon.core:RegisterEvent("PLAYER_FOCUS_CHANGED", bar, self.modName)
        elseif unit == "target" then
            addon.core:RegisterEvent("PLAYER_TARGET_CHANGED", bar, self.modName)
        end
    end
    -- switch spec
    addon.core:RegisterStateMonitor("playerSpec", self.modName, function() UpdateID(self) end)

    -- hook to events
    -- bar events
    for _, bar in pairs(self.bars) do
        bar:SetScript("OnEvent", BarOnEvent)
    end

    -- General event registrations
    -- if fail kick sound alert is enabled
    if addon.db[self.modName].FailKickSound and (addon.db[self.modName].FailKickSound ~= "" or addon.db[self.modName].FailKickSound ~= "None") then
        addon.core:RegisterEvent("UNIT_SPELLCAST_SUCCEEDED", self.frame, self.modName, "player")
    end
    -- if mark notification is enabled
    if addon.db[self.modName].EnabledMarkNotification then
        addon.core:RegisterEvent("READY_CHECK", self.frame, self.modName)
    end
    self.frame:SetScript("OnEvent", function(_, event, ...)
        if event == "READY_CHECK" then
            NotifyKickMark(self)
        elseif event == "UNIT_SPELLCAST_SUCCEEDED" then
            FailedInterruptCheck(self, ...)
            local spellID = select(3, ...)
            if spellID == self.interruptID then
                if not self.kickCooldown then
                    self.kickCooldown = C_DurationUtil.CreateDuration()
                end
                self.kickCooldown:SetTimeFromStart(GetTime(), self.mainKickCooldown or 15)
            end
        end
    end)
end

---Unregister events
function FocusInterrupt:UnregisterEvents()
    for unit, bar in pairs(self.bars) do
        addon.core:UnregisterEvent("UNIT_SPELLCAST_START", bar, self.modName, unit)
        addon.core:UnregisterEvent("UNIT_SPELLCAST_CHANNEL_START", bar, self.modName, unit)
        addon.core:UnregisterEvent("UNIT_SPELLCAST_STOP", bar, self.modName, unit)
        addon.core:UnregisterEvent("UNIT_SPELLCAST_FAILED", bar, self.modName, unit)
        addon.core:UnregisterEvent("UNIT_SPELLCAST_INTERRUPTED", bar, self.modName, unit)
        addon.core:UnregisterEvent("UNIT_SPELLCAST_CHANNEL_STOP", bar, self.modName, unit)
        addon.core:UnregisterEvent("UNIT_SPELLCAST_INTERRUPTIBLE", bar, self.modName, unit)
    end
    addon.core:UnregisterEvent("PLAYER_FOCUS_CHANGED", self.bars.focus, self.modName)
    if self.bars.target then
        addon.core:UnregisterEvent("PLAYER_TARGET_CHANGED", self.bars.target, self.modName)
    end
    addon.core:UnregisterStateMonitor("playerSpec", self.modName)
    addon.core:UnregisterEvent("READY_CHECK", self.frame, self.modName)
    addon.core:UnregisterEvent("UNIT_SPELLCAST_SUCCEEDED", self.frame, self.modName, "player")
end

-- MARK: Register Module
addon.core:RegisterModule(FocusInterrupt.modName, L["FocusInterruptSettings"], function() return FocusInterrupt:Initialize() end)