-- Roguetimer 0.4
-- Rogue timers for the Forever WoW 1.60 client (Interface 16001).
--
-- 0.3: a successful cast is no longer proof that a debuff landed. Expose Armor
-- (and Rupture / Garrote) casts are held as "pending" and only become timers once
-- the debuff is confirmed on the target. Expose Armor additionally gets an
-- engine-drawn overlay (Blizzard's CustomAuraContainerTemplate) that reads the real
-- aura itself, so it stays correct in combat and in dungeons where GUIDs, names and
-- aura data are secret values the addon cannot read.

-- Identify spells by ID where available; custom abilities can be matched by name.
-- finisher consumes combo points; scaled duration depends on combo points.
local DEFS = {
  { key = "SND", tex = "Ability_Rogue_SliceDice", spellIDs = { 5171, 6774 }, color = { 1.00, 0.85, 0.10 }, finisher = true, scaled = true, playerTimer = true },
  { key = "RUP", tex = "Ability_Rogue_Rupture", spellIDs = { 1943, 8639, 8640, 11273, 11274, 11275 }, color = { 1.00, 0.30, 0.30 }, finisher = true, scaled = true, verify = true },
  { key = "EXP", tex = "Ability_Warrior_Riposte", spellIDs = { 8647, 8649, 8650, 11197, 11198 }, color = { 0.45, 0.55, 0.80 }, finisher = true, scaled = true, verify = true, native = true },
  { key = "GAR", tex = "Ability_Rogue_Garrote", spellIDs = { 703, 8631, 8632, 8633, 11289, 11290, 26839, 26884 }, color = { 0.55, 0.05, 0.05 }, fixed = 18, finisher = true, defaultEnabled = false, verify = true },
  { key = "VEN", tex = "INV_Sword_31", spellName = "Shank", color = { 0.25, 0.82, 0.30 }, finisher = true, scaled = true, playerTimer = true },
}

local DEFAULTS = {
  width = 220,
  height = 18,
  spacing = 4,
  locked = true,
  backgroundOpacity = 90,
  fullWidthTimers = {},
  exposeFiveCPAlert = true,
  activeTimersOnly = false,
  showInactive = true,
  showIcons = true,
  showSnDEfficiency = true,
  nativeOverlay = true,   -- engine-drawn Expose Armor overlay; "/roguetimer native off" disables it
  colors = {},
}

local FB = {
  timers = {},      -- timers[targetName][key] = { start, dur }
  defByKey = {},
  bars = {},
  sndBonus = 0,
  sndTalentPoints = 0,
  hasBloodSplatter = false,
  hasVenomTalent = false,
  options = {},
  pendingCP = 0,
  pendingTarget = nil,
  lastTargetKey = nil,
  targetGeneration = 0,
  inBattleground = false,
  lastExposeKey = nil,
  debug = false,
  lastErrors = {},
  pending = {},     -- pending[defKey] = { time, key, def }: cast succeeded, debuff not confirmed yet
}
for _, d in ipairs(DEFS) do
  FB.defByKey[d.key] = d
  DEFAULTS.colors[d.key] = { d.color[1], d.color[2], d.color[3] }
  DEFAULTS.fullWidthTimers[d.key] = false
end

local function NormalizeBarOrder()
  local order, seen = {}, {}
  local savedOrder = type(RoguetimerDB.barOrder) == "table" and RoguetimerDB.barOrder or {}
  for _, key in ipairs(savedOrder) do
    if FB.defByKey[key] and not seen[key] then
      table.insert(order, key)
      seen[key] = true
    end
  end
  for _, def in ipairs(DEFS) do
    if not seen[def.key] then
      table.insert(order, def.key)
    end
  end
  RoguetimerDB.barOrder = order
end

local function GetOrderedDefinitions()
  local ordered = {}
  for _, key in ipairs(RoguetimerDB.barOrder) do
    table.insert(ordered, FB.defByKey[key])
  end
  return ordered
end

local function GetBarColor(key)
  local color = RoguetimerDB.colors and RoguetimerDB.colors[key]
  local fallback = DEFAULTS.colors[key]
  if type(color) ~= "table"
    or type(color[1]) ~= "number" or color[1] < 0 or color[1] > 1
    or type(color[2]) ~= "number" or color[2] < 0 or color[2] > 1
    or type(color[3]) ~= "number" or color[3] < 0 or color[3] > 1 then
    return fallback
  end
  return color
end

local function SetSolidColor(texture, red, green, blue, alpha)
  if type(texture.SetColorTexture) == "function" then
    local ok = pcall(texture.SetColorTexture, texture, red, green, blue, alpha)
    if ok then return end
  end
  texture:SetTexture(BAR_TEX)
  texture:SetVertexColor(red, green, blue, alpha)
end

local function GetTimerBackgroundAlpha()
  local opacity = RoguetimerDB and RoguetimerDB.backgroundOpacity
  if type(opacity) ~= "number" then opacity = DEFAULTS.backgroundOpacity end
  return math.max(0, math.min(100, opacity)) / 100
end

local function ApplyBarColor(bar)
  local color = GetBarColor(bar.def.key)
  if bar.bg then
    SetSolidColor(bar.bg, 0.035, 0.045, 0.06, 1)
    bar.bg:SetAlpha(GetTimerBackgroundAlpha())
  end
  SetSolidColor(bar.ghost, color[1], color[2], color[3], 0.35)
  SetSolidColor(bar.fill, color[1], color[2], color[3], 1)
  bar.fill:SetAlpha(1)
  if bar.ruptureCurrentFill then
    SetSolidColor(bar.ruptureCurrentFill, color[1], color[2], color[3], 1)
  end
  for _, layer in ipairs(bar.ruptureLayers or {}) do
    SetSolidColor(layer, color[1], color[2], color[3], layer.alpha or 0.55)
  end
  for _, layer in ipairs(bar.garroteLayers or {}) do
    SetSolidColor(layer, color[1], color[2], color[3], layer.alpha or 0.55)
  end
  local native = bar.native
  if native and native.full then
    if native.bg then
      pcall(native.bg.SetVertexColor, native.bg, 0.035, 0.045, 0.06, 1)
      pcall(native.bg.SetAlpha, native.bg, GetTimerBackgroundAlpha())
    end
    -- The visible colour lives on our own full-width texture; the engine-driven StatusBar on
    -- top is only a background-coloured mask. pcall: the frame is engine-managed, and an
    -- unchanged colour does not need repeating.
    local signature = color[1] .. "," .. color[2] .. "," .. color[3]
    if native.colorSignature ~= signature then
      native.colorSignature = signature
      pcall(native.full.SetVertexColor, native.full, color[1], color[2], color[3], 0.95)
    end
  end
end

local function DebugMessage(message)
  if FB.debug and DEFAULT_CHAT_FRAME and type(DEFAULT_CHAT_FRAME.AddMessage) == "function" then
    DEFAULT_CHAT_FRAME:AddMessage("|cffffcc00Roguetimer debug:|r " .. tostring(message))
  end
end

local function ReportApiError(api, err)
  local key = "api:" .. api
  if FB.lastErrors[key] then return end
  FB.lastErrors[key] = tostring(err)
  if DEFAULT_CHAT_FRAME and type(DEFAULT_CHAT_FRAME.AddMessage) == "function" then
    DEFAULT_CHAT_FRAME:AddMessage("Roguetimer: " .. api .. " failed: " .. tostring(err))
  end
end

local function RunWithDiagnostics(context, callback, ...)
  if not FB.debug then return callback(...) end
  local args = { ... }
  local unpackArgs = unpack or table.unpack
  local ok, result = xpcall(function()
    return callback(unpackArgs(args))
  end, function(err)
    local key = "script:" .. context .. ":" .. tostring(err)
    if not FB.lastErrors[key] then
      FB.lastErrors[key] = true
      local trace = type(debugstack) == "function" and debugstack(2, 8, 8) or tostring(err)
      if DEFAULT_CHAT_FRAME and type(DEFAULT_CHAT_FRAME.AddMessage) == "function" then
        DEFAULT_CHAT_FRAME:AddMessage("Roguetimer error [" .. context .. "]: "
          .. tostring(err) .. "\n" .. tostring(trace))
      end
    end
    return err
  end)
  if not ok then error(result, 0) end
  return result
end

local function DebugState()
  local timerCount = 0
  local errorCount = 0
  for _, targetTimers in pairs(FB.timers) do
    for _ in pairs(targetTimers) do timerCount = timerCount + 1 end
  end
  for _ in pairs(FB.lastErrors) do errorCount = errorCount + 1 end
  local target = "none"
  if type(UnitExists) == "function" then
    local existsOK, exists = pcall(UnitExists, "target")
    local existsIsSecret = type(issecretvalue) == "function" and issecretvalue(exists)
    if existsOK and not existsIsSecret and exists == true then
      if type(UnitName) == "function" then
        local nameOK, name = pcall(UnitName, "target")
        local nameIsSecret = type(issecretvalue) == "function" and issecretvalue(name)
        if nameOK and not nameIsSecret and type(name) == "string" then target = name end
      end
      if target == "none" then target = "unknown" end
    end
  end
  local instanceType = "unknown"
  if type(IsInInstance) == "function" then
    local ok, inInstance, kind = pcall(IsInInstance)
    local instanceIsSecret = type(issecretvalue) == "function" and issecretvalue(inInstance)
    local kindIsSecret = type(issecretvalue) == "function" and issecretvalue(kind)
    if ok and not instanceIsSecret then
      instanceType = inInstance == true and not kindIsSecret and (kind or "instance") or "world"
    end
  end
  if DEFAULT_CHAT_FRAME and type(DEFAULT_CHAT_FRAME.AddMessage) == "function" then
    DEFAULT_CHAT_FRAME:AddMessage(string.format(
      "Roguetimer: target=%s key=%s timers=%d instance=%s battleground=%s reportedErrors=%d",
      tostring(target), tostring(FB.lastTargetKey), timerCount,
      tostring(instanceType), tostring(FB.inBattleground), errorCount))
    for _, bar in ipairs(FB.bars) do
      local isShown = type(bar.IsShown) == "function" and bar:IsShown() or false
      DEFAULT_CHAT_FRAME:AddMessage(string.format("Roguetimer: %s shown=%s %s",
        tostring(bar.def.key), tostring(isShown), bar.debugTimerState or "timer[not-updated]"))
    end
  end
end

-- Finisher durations are calculated from combo points captured before the cast.
local function Duration(def, cp)
  cp = math.max(0, math.min(5, cp or 0))
  if def.key == "SND" then return (6 + 3 * cp) * (1 + FB.sndBonus)
  elseif def.key == "RUP" then return 6 + 2 * cp + (FB.hasBloodSplatter and 6 or 0)
  elseif def.key == "EXP" then return 30
  elseif def.key == "VEN" then return 6
  elseif def.key == "GAR" then return def.fixed + (FB.hasBloodSplatter and 9 or 0)
  else return def.fixed end
end

local function TimerFillWidth(value, scale, width)
  if type(value) ~= "number" or type(scale) ~= "number" or type(width) ~= "number"
    or scale <= 0 or width <= 0 or value <= 0 then
    return 0
  end
  if value > scale then value = scale end
  return value / scale * width
end

------------------------------------------------------------
-- Helpers
------------------------------------------------------------
local function IsSecretValue(value)
  return type(issecretvalue) == "function" and issecretvalue(value)
end

local function GetCP()
  if type(UnitPower) == "function" then
    local comboPointPower = Enum and Enum.PowerType and Enum.PowerType.ComboPoints or 4
    local ok, value = pcall(UnitPower, "player", comboPointPower)
    if ok then
      if not IsSecretValue(value) and type(value) == "number" then return value end
      return 0
    end
    ReportApiError("UnitPower", value)
  end
  if type(GetComboPoints) == "function" then
    local ok, value = pcall(GetComboPoints, "player", "target")
    if ok then
      if not IsSecretValue(value) and type(value) == "number" then return value end
    else
      ReportApiError("GetComboPoints", value)
    end
  end
  return 0
end

local function SafeUnitExists(unit)
  if type(UnitExists) ~= "function" then return false end
  local ok, exists = pcall(UnitExists, unit)
  if not ok then
    ReportApiError("UnitExists", exists)
    return false
  end
  if IsSecretValue(exists) then return false end
  return exists == true
end

local function UnitTimerKey(unit)
  if unit == "player" then return "player" end
  if type(UnitGUID) == "function" then
    local ok, guid = pcall(UnitGUID, unit)
    if not ok then
      ReportApiError("UnitGUID", guid)
    elseif not IsSecretValue(guid) and type(guid) == "string" and guid ~= "" then
      return guid
    end
  end
  if type(UnitName) == "function" then
    local ok, name = pcall(UnitName, unit)
    if ok and not IsSecretValue(name) and type(name) == "string" and name ~= "" then
      return "name:" .. name
    end
  end
  return "target:" .. FB.targetGeneration
end

local function IsInBattleground()
  if type(_G.IsInBattleground) == "function" then
    local ok, inBattleground = pcall(_G.IsInBattleground)
    if not ok then
      ReportApiError("IsInBattleground", inBattleground)
    elseif not IsSecretValue(inBattleground) then
      return inBattleground == true
    end
  end
  if type(IsInInstance) == "function" then
    local ok, inInstance, instanceType = pcall(IsInInstance)
    if not ok then
      ReportApiError("IsInInstance", inInstance)
    elseif not IsSecretValue(inInstance) and inInstance == true
      and not IsSecretValue(instanceType) then
      return instanceType == "pvp"
    end
  end
  return false
end


------------------------------------------------------------
-- Debuff confirmation
--
-- UNIT_SPELLCAST_SUCCEEDED only says the cast finished. It fires for casts that are then
-- dodged, parried, missed, resisted or hit an immune target, so it cannot start a timer
-- for a debuff by itself. Casts of `verify` spells wait here until the debuff shows up.
------------------------------------------------------------
local CONFIRM_WINDOW = 1.5   -- seconds to wait for the aura after the cast
local FRESH_SLACK = 0.75     -- the aura must have been applied no earlier than cast time minus this

-- Timer keys are GUIDs or names where the client shows them. Where it hides them
-- (dungeons, battlegrounds) UnitTimerKey falls back to "target:<n>", which changes on
-- every target swap and says nothing about which enemy it is.
local function IsStableKey(key)
  return type(key) == "string" and string.sub(key, 1, 7) ~= "target:"
end

-- While aura secrecy is active, UnitAura-family getters return a secret or nothing, so an
-- empty result is only evidence of "no debuff" when the client says aura data is readable.
-- Preferred sources, most exact first (all documented on the Warcraft Wiki):
--   C_Secrets.ShouldSpellAuraBeSecret(spellID)  - per spell; spells can be flagged never/always
--                                                 secret, and that overrides the restriction state
--   C_Secrets.ShouldAurasBeSecret()             - aura queries are secret right now
-- Fallback when neither exists: any aura-relevant restriction state (combat, encounter,
-- challenge mode, PvP match) or being in combat counts as untrusted. The "Map" restriction
-- does not make auras secret by itself, so it is skipped.
local function AuraReadsTrusted(def)
  if C_Secrets and def and type(C_Secrets.ShouldSpellAuraBeSecret) == "function" then
    local answered = false
    for _, id in ipairs(def.spellIDs or {}) do
      local ok, secret = pcall(C_Secrets.ShouldSpellAuraBeSecret, id)
      if ok and not IsSecretValue(secret) and type(secret) == "boolean" then
        answered = true
        if secret then return false end
      end
    end
    if answered then return true end
  end
  if C_Secrets and type(C_Secrets.ShouldAurasBeSecret) == "function" then
    local ok, secret = pcall(C_Secrets.ShouldAurasBeSecret)
    if ok and not IsSecretValue(secret) and type(secret) == "boolean" then return not secret end
  end
  for _, api in ipairs({ "InCombatLockdown", "UnitAffectingCombat" }) do
    local fn = _G[api]
    if type(fn) == "function" then
      local ok, value
      if api == "UnitAffectingCombat" then ok, value = pcall(fn, "player") else ok, value = pcall(fn) end
      if not ok or IsSecretValue(value) or value == true then return false end
    end
  end
  if C_RestrictedActions and type(C_RestrictedActions.GetAddOnRestrictionState) == "function"
    and Enum and type(Enum.AddOnRestrictionType) == "table" then
    for name, restrictionType in pairs(Enum.AddOnRestrictionType) do
      if name ~= "Map" then
        local ok, state = pcall(C_RestrictedActions.GetAddOnRestrictionState, restrictionType)
        if not ok or IsSecretValue(state) or (type(state) == "number" and state ~= 0) then
          return false
        end
      end
    end
  end
  return true
end

local function DefIDSet(def)
  if not def.idSet then
    def.idSet = {}
    for _, id in ipairs(def.spellIDs or {}) do def.idSet[id] = true end
  end
  return def.idSet
end

-- Returns "present", expirationTime, duration  |  "absent"  |  "unknown"
-- "unknown" means the client would not let us read it (secret value, error, no API).
local function ReadPlayerDebuff(def)
  if type(UnitExists) ~= "function" then return "unknown" end
  local existsOK, exists = pcall(UnitExists, "target")
  if not existsOK or IsSecretValue(exists) then return "unknown" end
  if exists ~= true then return "absent" end

  local bestExpiration, bestDuration
  local function Consider(aura)
    -- returns false when the aura's fields cannot be read
    if type(aura) ~= "table" then return false end
    -- A table can be flagged inaccessible to tainted code; indexing it raises an error.
    if type(canaccesstable) == "function" and not canaccesstable(aura) then return false end
    local expiration, duration, mine = aura.expirationTime, aura.duration, aura.isFromPlayerOrPlayerPet
    if IsSecretValue(expiration) or IsSecretValue(duration)
      or type(expiration) ~= "number" or type(duration) ~= "number" or duration <= 0 then
      return false
    end
    if not IsSecretValue(mine) and mine == false then return true end -- someone else's
    if not bestExpiration or expiration > bestExpiration then
      bestExpiration, bestDuration = expiration, duration
    end
    return true
  end

  if C_UnitAuras and type(C_UnitAuras.GetUnitAuraBySpellID) == "function" then
    for _, id in ipairs(def.spellIDs or {}) do
      local ok, aura = pcall(C_UnitAuras.GetUnitAuraBySpellID, "target", id)
      if not ok then ReportApiError("GetUnitAuraBySpellID", aura); return "unknown" end
      if IsSecretValue(aura) then return "unknown" end
      if aura ~= nil then
        local considered, readable = pcall(Consider, aura)
        if not considered or not readable then return "unknown" end
      end
    end
  elseif C_UnitAuras and type(C_UnitAuras.GetAuraDataByIndex) == "function" then
    local ids = DefIDSet(def)
    for index = 1, 40 do
      local ok, aura = pcall(C_UnitAuras.GetAuraDataByIndex, "target", index, "HARMFUL|PLAYER")
      if not ok then ReportApiError("GetAuraDataByIndex", aura); return "unknown" end
      if IsSecretValue(aura) then return "unknown" end
      if aura == nil then break end
      if type(aura) ~= "table" then return "unknown" end
      local spellId = aura.spellId
      if IsSecretValue(spellId) or type(spellId) ~= "number" then return "unknown" end
      if ids[spellId] then
        local considered, readable = pcall(Consider, aura)
        if not considered or not readable then return "unknown" end
      end
    end
  else
    return "unknown"
  end

  if bestExpiration then return "present", bestExpiration, bestDuration end
  return "absent"
end

local function CommitTimer(def, key, startTime, duration, source, unverified)
  FB.timers[key] = FB.timers[key] or {}
  FB.timers[key][def.key] = {
    start = startTime,
    dur = duration,
    source = source,
    unverified = unverified or nil,
  }
  if def.key == "EXP" then FB.lastExposeKey = key end
  DebugMessage(string.format("%s timer started on %s (%s): %.1fs",
    def.key, tostring(key), tostring(source), duration))
end

local function IsNativeActive(def)
  if not (def and def.native and RoguetimerDB.nativeOverlay ~= false
    and FB.nativeStatus and FB.nativeStatus[def.key]) then
    return false
  end
  local frame = FB.nativeStatus[def.key].frame
  if not frame then return false end
  local isVisible = frame.IsVisible or frame.IsShown
  if type(isVisible) ~= "function" then return false end
  local ok, shown = pcall(isVisible, frame)
  if not ok or IsSecretValue(shown) then return false end
  return shown == true
end

local ResolvePending
ResolvePending = function()
  if next(FB.pending) == nil then return end
  local now = GetTime()
  for defKey, pending in pairs(FB.pending) do
    local def = pending.def
    local trusted = AuraReadsTrusted(def)
    -- The aura is read from "target", so the pending cast is only checkable while the
    -- target is still the one it was cast on.
    if FB.lastTargetKey ~= pending.key then
      FB.pending[defKey] = nil
      DebugMessage(defKey .. " pending cast dropped: target changed before confirmation")
    else
      local state, expiration, duration = ReadPlayerDebuff(def)
      if state == "present" and expiration - duration >= pending.time - FRESH_SLACK then
        -- Real application time and real duration straight from the aura.
        CommitTimer(def, pending.key, expiration - duration, duration, "aura confirmed")
        RoguetimerDB.verifiedAuras[defKey] = true
        FB.pending[defKey] = nil
      else
        if state == "unknown"
          or (state == "absent" and (not trusted or not RoguetimerDB.verifiedAuras[defKey])) then
          -- Not evidence either way: restricted, secret, or never seen this aura readable yet.
          pending.unreadable = true
          if not pending.provisional and not IsNativeActive(def) then
            -- The aura cannot be read (combat / secret values), so waiting would only delay
            -- the bar by the whole confirm window. Start it right away from the cast time;
            -- a later readable aura replaces it with the real values, and a readable "absent"
            -- at the end of the window rolls it back.
            pending.provisional = true
            local existing = FB.timers[pending.key] and FB.timers[pending.key][defKey]
            pending.previous = existing and {
              start = existing.start, dur = existing.dur,
              source = existing.source, unverified = existing.unverified,
            } or false
            CommitTimer(def, pending.key, pending.time, Duration(def, pending.cp),
              "cast (provisional)", true)
          end
        end
        if now - pending.time > CONFIRM_WINDOW then
          FB.pending[defKey] = nil
          if pending.provisional then
            local disproved = state == "absent" and trusted and RoguetimerDB.verifiedAuras[defKey]
            if disproved then
              FB.timers[pending.key] = FB.timers[pending.key] or {}
              FB.timers[pending.key][defKey] = pending.previous or nil
              DebugMessage(defKey .. " provisional timer rolled back: no debuff appeared")
            end
          elseif pending.unreadable then
            -- The engine overlay shows the truth for the current target; adding a guess
            -- on top is what produced false Expose Armor timers.
            DebugMessage(defKey .. " unconfirmable by addon; engine overlay is authoritative")
          else
            DebugMessage(defKey .. " cast succeeded but no debuff appeared (miss, dodge, resist or immune)")
          end
        end
      end
    end
  end
end

local function TrackComboPoints()
  local targetKey
  if SafeUnitExists("target") then
    targetKey = UnitTimerKey("target")
  end
  FB.lastTargetKey = targetKey
  if targetKey ~= FB.pendingTarget then
    FB.pendingTarget = targetKey
    FB.pendingCP = 0
  end
  local cp = GetCP()
  if cp > 0 then FB.pendingCP = cp end
end

local function SpellName(spellID)
  if C_Spell and type(C_Spell.GetSpellInfo) == "function" then
    local ok, info = pcall(C_Spell.GetSpellInfo, spellID)
    if ok and type(info) == "table" and type(info.name) == "string" then
      return info.name
    elseif not ok then
      ReportApiError("C_Spell.GetSpellInfo", info)
    end
  end
  if type(GetSpellInfo) == "function" then
    local ok, name = pcall(GetSpellInfo, spellID)
    if ok then
      return name
    else
      ReportApiError("GetSpellInfo", name)
    end
  end
end

local function IsBloodSplatterTalent(name)
  if type(name) ~= "string" then return false end
  name = string.lower(name)
  return name == "blood spatter" or name == "blood splatter"
    or name == "bloot splatter"
end

local function IsSliceAndDiceTalent(name)
  return type(name) == "string"
    and string.lower(name) == "improved slice and dice"
end

local function ScanTalents()
  FB.sndBonus = 0
  FB.sndTalentPoints = 0
  FB.hasBloodSplatter = false
  FB.hasVenomTalent = false
  if type(GetNumTalents) == "function" and type(GetTalentInfo) == "function" then
    for tab = 1, 3 do
      local count = GetNumTalents(tab)
      if type(count) == "number" then
        for i = 1, count do
          local name, icon, _, _, rank = GetTalentInfo(tab, i)
          if (IsSliceAndDiceTalent(name)
            or (type(icon) == "string"
              and string.find(string.lower(icon), "ability_rogue_slicedice", 1, true)))
            and type(rank) == "number" then
            FB.sndTalentPoints = rank
          end
          if IsBloodSplatterTalent(name) and type(rank) == "number" and rank > 0 then
            FB.hasBloodSplatter = true
          end
          if type(name) == "string" and string.lower(name) == "venom"
            and type(rank) == "number" and rank > 0 then
            FB.hasVenomTalent = true
          end
        end
      end
    end
  end

  if C_ClassTalents and C_Traits
    and type(C_ClassTalents.GetActiveConfigID) == "function"
    and type(C_Traits.GetConfigInfo) == "function"
    and type(C_Traits.GetTreeNodes) == "function"
    and type(C_Traits.GetNodeInfo) == "function"
    and type(C_Traits.GetEntryInfo) == "function"
    and type(C_Traits.GetDefinitionInfo) == "function" then
    local talentSpellIDs = { [14165] = true, [14166] = true, [14167] = true }
    local bloodSplatterSpellIDs = { [1329256] = true }
    local venomSpellIDs = { [1329328] = true }
    local configID = C_ClassTalents.GetActiveConfigID()
    local function IsValidID(value)
      return type(value) == "number" and value >= 1 and value <= 2147483647
        and value == math.floor(value)
    end
    local function InspectTalentEntry(entryID, rank)
      if not IsValidID(entryID) then return end
      local entryInfo = C_Traits.GetEntryInfo(configID, entryID)
      local definitionInfo = entryInfo and IsValidID(entryInfo.definitionID)
        and C_Traits.GetDefinitionInfo(entryInfo.definitionID)
      local spellID = definitionInfo and definitionInfo.spellID
      local spellName = IsValidID(spellID) and SpellName(spellID)
      if definitionInfo and (talentSpellIDs[spellID] or IsSliceAndDiceTalent(spellName)) then
        FB.sndTalentPoints = math.max(FB.sndTalentPoints, rank)
      end
      if definitionInfo and rank > 0
        and (bloodSplatterSpellIDs[spellID] or IsBloodSplatterTalent(spellName)) then
        FB.hasBloodSplatter = true
      end
      if definitionInfo and rank > 0
        and (venomSpellIDs[spellID]
          or (type(spellName) == "string" and string.lower(spellName) == "venom")) then
        FB.hasVenomTalent = true
      end
    end
    local configInfo
    if IsValidID(configID) then
      configInfo = C_Traits.GetConfigInfo(configID)
    end
    for _, treeID in ipairs(configInfo and configInfo.treeIDs or {}) do
      if IsValidID(treeID) then
        for _, nodeID in ipairs(C_Traits.GetTreeNodes(treeID) or {}) do
          if IsValidID(nodeID) then
            local nodeInfo = C_Traits.GetNodeInfo(configID, nodeID)
            if nodeInfo and type(nodeInfo.ranksPurchased) == "number" then
              if IsValidID(nodeInfo.activeEntry) then
                InspectTalentEntry(nodeInfo.activeEntry, nodeInfo.ranksPurchased)
              end
              for _, entryID in ipairs(nodeInfo.entryIDsWithCommittedRanks or {}) do
                InspectTalentEntry(entryID, nodeInfo.ranksPurchased)
              end
            end
          end
        end
      end
    end
  end

  local isKnownSpell = IsPlayerSpell or IsSpellKnown
  if type(isKnownSpell) == "function" then
    local bloodOK, bloodKnown = pcall(isKnownSpell, 1329256)
    if bloodOK and bloodKnown == true then FB.hasBloodSplatter = true end
    local venomOK, venomKnown = pcall(isKnownSpell, 1329328)
    if venomOK and venomKnown == true then FB.hasVenomTalent = true end
  end
  FB.sndBonus = FB.sndTalentPoints * 0.15
end

local function TrackFinisherCast(unit, castGUID, spellID)
  if unit ~= "player" then return end
  -- A secret spell ID cannot be compared (that raises an error), so it cannot be identified.
  if IsSecretValue(spellID) then
    DebugMessage("player cast with a secret spell ID ignored")
    return
  end
  local def
  for _, candidate in ipairs(DEFS) do
    if candidate.finisher then
      for _, knownSpellID in ipairs(candidate.spellIDs or {}) do
        if spellID == knownSpellID then
          def = candidate
          break
        end
      end
    end
    if def then break end
  end
  if not def and type(spellID) == "number" then
    local spellName = SpellName(spellID)
    if type(spellName) == "string" then
      for _, candidate in ipairs(DEFS) do
        if candidate.spellName and string.lower(spellName) == string.lower(candidate.spellName) then
          def = candidate
          break
        end
      end
    end
  end
  if not def then return end

  local cp = FB.pendingCP
  if type(cp) ~= "number" or cp < 1 then cp = GetCP() end
  cp = math.max(1, math.min(5, cp or 1))
  local now = GetTime()
  local key
  if def.playerTimer then
    key = UnitTimerKey("player")
  else
    key = FB.lastTargetKey
  end
  if not key then return end

  if def.key == "SND" or def.key == "RUP" or def.key == "GAR" or def.key == "VEN" then
    ScanTalents()
  end
  if def.key == "VEN" and not FB.hasVenomTalent then
    DebugMessage("Shank cast ignored: Venom talent is not active")
    return
  end

  if def.verify and not def.playerTimer then
    -- Do not start (or reset) anything yet: the cast may still have missed. An existing
    -- timer keeps running until the new application is confirmed.
    FB.pending[def.key] = { time = now, key = key, cp = cp, def = def }
    FB.pendingCP = 0
    DebugMessage(string.format("%s cast succeeded on %s; waiting for the debuff to appear",
      def.key, tostring(key)))
    ResolvePending()
    return
  end

  local duration = Duration(def, cp)
  CommitTimer(def, key, now, duration, "UNIT_SPELLCAST_SUCCEEDED")
  FB.pendingCP = 0
  if FB.debug and DEFAULT_CHAT_FRAME and DEFAULT_CHAT_FRAME.AddMessage then
    local expiration = now + duration
    DEFAULT_CHAT_FRAME:AddMessage(string.format(
      "Roguetimer %s: castConfirmed=true comboPoints=%d talentPoints=%d duration=%.1f expiration=%.1f remaining=%.1f",
      def.key, cp, FB.sndTalentPoints, duration, expiration, math.max(0, expiration - GetTime())))
  end
end

------------------------------------------------------------
-- UI
------------------------------------------------------------
------------------------------------------------------------
-- Engine-drawn aura overlay
--
-- Blizzard_AuraContainer's CustomAuraContainerTemplate reads the target's auras inside the
-- engine and writes icon, duration bar and time text into the widgets we hand it. The addon
-- never sees a value, so this keeps working where aura data, GUIDs and names are secret
-- (combat, dungeons). Because the engine only shows an aura that really exists, a missed
-- Expose Armor can never show up here.
--
-- API shape (AddAuraSlot / SetIcon / SetDurationBar / SetDurationText) is taken from the
-- Warcraft Wiki's AuraContainer and AuraButton pages. candidateFilters.includeSpellIDs
-- (a set keyed by spell ID) comes from Blizzard_AuraContainerUtil.lua. The option tables of
-- SetDurationBar / SetDurationText are not documented, so every step is pcall'd and
-- reported by "/roguetimer native".
------------------------------------------------------------
FB.nativeStatus = {}

-- The engine appends a unit letter ("s") to the duration text and offers no option to drop it.
-- The text lives in a clipping frame and is pushed right by the width of one "s", so the
-- number ends exactly at the clip edge and the trailing "s" is cut off.
local function ApplyNativeTextOffset(native)
  if not (native and native.text and native.clip and native.measure) then return end
  local font = STANDARD_TEXT_FONT or "Fonts\\FRIZQT__.TTF"
  local size = math.max(8, RoguetimerDB.height - 6)
  pcall(native.text.SetFont, native.text, font, size, "OUTLINE")
  pcall(native.measure.SetFont, native.measure, font, size, "OUTLINE")
  pcall(native.measure.SetText, native.measure, "s")
  local ok, width = pcall(native.measure.GetStringWidth, native.measure)
  if not ok or type(width) ~= "number" then width = size * 0.5 end
  pcall(native.text.ClearAllPoints, native.text)
  pcall(native.text.SetPoint, native.text, "RIGHT", native.clip, "RIGHT", width + 1, 0)
end

local function LayoutNative(bar)
  local native = bar.native
  if not native then return end
  local W, H = RoguetimerDB.width, RoguetimerDB.height
  if native.container then
    pcall(native.container.SetSize, native.container, W, H)
    pcall(native.container.ClearAllPoints, native.container)
    pcall(native.container.SetPoint, native.container, "TOPLEFT", bar, "TOPLEFT", 0, 0)
  end
  if native.frame then
    pcall(native.frame.SetSize, native.frame, W, H)
    pcall(native.frame.ClearAllPoints, native.frame)
    pcall(native.frame.SetPoint, native.frame, "TOPLEFT", native.container or bar, "TOPLEFT", 0, 0)
  end
  -- Widgets handed to the aura button are engine-managed; touch them defensively.
  if native.icon then
    pcall(native.icon.SetWidth, native.icon, H)
    pcall(native.icon.SetHeight, native.icon, H)
    if RoguetimerDB.showIcons ~= false then pcall(native.icon.Show, native.icon)
    else pcall(native.icon.Hide, native.icon) end
  end
  ApplyNativeTextOffset(native)
end

local function InitNativeFrame(bar, status, frame, step)
  status.frame = frame

  status.bg = frame:CreateTexture(nil, "BACKGROUND")
  status.bg:SetTexture(BAR_TEX)
  status.bg:SetVertexColor(0.035, 0.045, 0.06, 0.9)
  status.bg:SetAllPoints(frame)

  -- The engine drives the duration bar with the ELAPSED time (empty -> full). We want the
  -- opposite (full on application, draining towards the left), so the engine bar is used as
  -- a mask: a full-width coloured texture sits underneath, and the engine bar is filled from
  -- the right in the background colour. Elapsed fraction e covers [1-e, 1], which leaves
  -- [0, 1-e] of the coloured texture visible = the remaining time, anchored left.
  status.full = frame:CreateTexture(nil, "ARTWORK")
  status.full:SetTexture(BAR_TEX)
  status.full:SetAllPoints(frame)

  status.bar = CreateFrame("StatusBar", nil, frame)
  status.bar:SetAllPoints(frame)
  status.bar:SetStatusBarTexture(BAR_TEX)
  status.bar:SetStatusBarColor(0.035, 0.045, 0.06, 1)  -- mask colour, never changes
  status.bar:SetMinMaxValues(0, 1)
  status.bar:SetValue(0)
  -- Must be set before the bar is handed to the engine; it owns the bar afterwards.
  step("SetReverseFill", pcall(status.bar.SetReverseFill, status.bar, true))

  status.icon = frame:CreateTexture(nil, "ARTWORK")
  status.icon:SetTexture("Interface\\Icons\\" .. bar.def.tex)
  status.icon:SetTexCoord(0.07, 0.93, 0.07, 0.93)
  status.icon:SetPoint("RIGHT", frame, "LEFT", -3, 0)

  status.clip = CreateFrame("Frame", nil, status.bar)
  status.clip:SetPoint("TOPLEFT", status.bar, "TOPLEFT", 0, 0)
  status.clip:SetPoint("BOTTOMRIGHT", status.bar, "BOTTOMRIGHT", -4, 0)
  pcall(status.clip.SetClipsChildren, status.clip, true)

  status.text = status.clip:CreateFontString(nil, "OVERLAY")
  status.text:SetJustifyH("RIGHT")
  status.text:SetPoint("RIGHT", status.clip, "RIGHT", 0, 0)
  status.measure = status.clip:CreateFontString(nil, "OVERLAY")
  status.measure:Hide()
  -- Font and offset are set before the text is handed to the engine, which owns it afterwards.
  ApplyNativeTextOffset(status)

  if type(frame.SetIcon) == "function" then
    step("SetIcon", pcall(frame.SetIcon, frame, status.icon))
  end
  if type(frame.SetDurationBar) == "function" then
    local ok, err = pcall(frame.SetDurationBar, frame, status.bar)
    if not ok then ok, err = pcall(frame.SetDurationBar, frame, status.bar, {}) end
    step("SetDurationBar", ok, err)
  end
  if type(frame.SetDurationText) == "function" then
    local ok, err = pcall(frame.SetDurationText, frame, status.text)
    if not ok then ok, err = pcall(frame.SetDurationText, frame, status.text, {}) end
    step("SetDurationText", ok, err)
  end
  LayoutNative(bar)
end

local function BuildNativeTracker(bar)
  local def = bar.def
  local status = { steps = {}, active = false }
  bar.native = status
  FB.nativeStatus[def.key] = status

  local function step(name, ok, err)
    table.insert(status.steps, name .. ": " .. (ok and "ok" or ("FAILED - " .. tostring(err))))
    return ok
  end

  if type(CreateFrame) ~= "function" then return end
  local ok, container = pcall(CreateFrame, "AuraContainer", nil, bar, "CustomAuraContainerTemplate")
  if not step("CreateFrame(AuraContainer)", ok and container ~= nil, container) then return end
  status.container = container
  pcall(container.SetEnabled, container, false)
  -- The template declares no size and a zero-sized container never renders.
  LayoutNative(bar)
  if not step("SetUnit(target)", pcall(container.SetUnit, container, "target")) then return end

  local slotOK, slotResult = pcall(container.AddAuraSlot, container, def.key, "HARMFUL|PLAYER", {
    -- Blizzard_AuraContainerUtil.DoesAuraPassCandidateFilters reads includeSpellIDs as a SET
    -- ([spellID] = true). Without it every HARMFUL|PLAYER debuff (Hemorrhage, Cheap Shot, ...)
    -- would take over this slot.
    candidateFilters = { includeSpellIDs = DefIDSet(def) },
    initializeFrame = function(frame)
      local initOK, initErr = pcall(InitNativeFrame, bar, status, frame, step)
      step("initializeFrame", initOK, initErr)
    end,
  })
  if not step("AddAuraSlot(HARMFUL|PLAYER)", slotOK, slotResult) then return end

  if not status.frame and type(slotResult) == "table" then
    -- initializeFrame was not called synchronously: configure the returned frame ourselves.
    local initOK, initErr = pcall(InitNativeFrame, bar, status, slotResult, step)
    step("configure returned slot frame", initOK, initErr)
  end
  local enabledOK, enabledErr = pcall(container.SetEnabled, container, true)
  step("SetEnabled(true)", enabledOK, enabledErr)
  status.active = enabledOK and status.frame ~= nil and status.bar ~= nil
  if RoguetimerDB.nativeOverlay == false then
    pcall(container.SetEnabled, container, false)
    pcall(container.Hide, container)
  end
  ApplyBarColor(bar)
end

local function SetNativeOverlayEnabled(enabled)
  RoguetimerDB.nativeOverlay = enabled and true or false
  for _, status in pairs(FB.nativeStatus) do
    if status.container then
      pcall(status.container.SetEnabled, status.container, enabled)
      pcall(status.container.SetShown, status.container, enabled)
    end
  end
end

local function Layout()
  local db = RoguetimerDB
  local W, H, S = db.width, db.height, db.spacing
  local iconOffset = H + 3
  FB.anchor:SetWidth(W + iconOffset)
  FB.anchor:SetHeight(#FB.bars * (H + S))
  for i, f in ipairs(FB.bars) do
    f:SetWidth(W); f:SetHeight(H)
    f:ClearAllPoints()
    f:SetPoint("TOPLEFT", FB.anchor, "TOPLEFT", iconOffset, -(i - 1) * (H + S))
    f.icon:SetWidth(H); f.icon:SetHeight(H)
    if db.showIcons ~= false then f.icon:Show() else f.icon:Hide() end
    f.ghost:SetHeight(H); f.fill:SetHeight(H)
    if f.ruptureCurrentFill then f.ruptureCurrentFill:SetHeight(H) end
    for _, layer in ipairs(f.ruptureLayers or {}) do
      layer:SetHeight(H)
    end
    f.text:SetFont(STANDARD_TEXT_FONT or "Fonts\\FRIZQT__.TTF", math.max(8, H - 6), "OUTLINE")
    if f.native then LayoutNative(f) end
  end
  FB.anchor:EnableMouse(not db.locked)
  if type(FB.anchor.RegisterForDrag) == "function" then
    FB.anchor:RegisterForDrag("LeftButton")
  end
  if db.locked then FB.anchor.tint:Hide() else FB.anchor.tint:Show() end
  for _, bar in ipairs(FB.bars) do
    bar:EnableMouse(not db.locked)
    if type(bar.RegisterForDrag) == "function" then
      bar:RegisterForDrag("LeftButton")
    end
  end
  FB.anchor:Show()
end

local UpdateBars

local function MoveBarOrder(key, direction)
  for index, orderedKey in ipairs(RoguetimerDB.barOrder) do
    if orderedKey == key then
      local targetIndex = index + direction
      if targetIndex < 1 or targetIndex > #RoguetimerDB.barOrder then return false end
      RoguetimerDB.barOrder[index], RoguetimerDB.barOrder[targetIndex] =
        RoguetimerDB.barOrder[targetIndex], RoguetimerDB.barOrder[index]
      local barsByKey = {}
      for _, bar in ipairs(FB.bars) do
        barsByKey[bar.def.key] = bar
      end
      FB.bars = {}
      for _, orderedDefinition in ipairs(GetOrderedDefinitions()) do
        table.insert(FB.bars, barsByKey[orderedDefinition.key])
      end
      Layout()
      UpdateBars()
      return true
    end
  end
  return false
end

local function BuildUI()
  local db = RoguetimerDB
  local a = CreateFrame("Frame", "RoguetimerAnchor", UIParent)
  FB.anchor = a
  a:SetMovable(true)
  a:SetClampedToScreen(true)
  if db.x and db.y then
    a:SetPoint("TOPLEFT", UIParent, "BOTTOMLEFT", db.x, db.y)
  else
    a:SetPoint("CENTER", UIParent, "CENTER", 0, -150)
  end
  a.tint = a:CreateTexture(nil, "BACKGROUND")
  a.tint:SetTexture(BAR_TEX)
  a.tint:SetVertexColor(0.2, 0.6, 1, 0.25)
  a.tint:SetAllPoints(a)
  if type(a.RegisterForDrag) == "function" then a:RegisterForDrag("LeftButton") end
  a:SetScript("OnDragStart", function()
    if not RoguetimerDB.locked then a:StartMoving() end
  end)
  local function SaveAnchorPosition()
    a:StopMovingOrSizing()
    local x, y = a:GetLeft(), a:GetTop()
    if x and y then
      RoguetimerDB.x, RoguetimerDB.y = x, y
      a:ClearAllPoints()
      a:SetPoint("TOPLEFT", UIParent, "BOTTOMLEFT", x, y)
    end
  end
  a:SetScript("OnDragStop", SaveAnchorPosition)

  for i, def in ipairs(GetOrderedDefinitions()) do
    local f = CreateFrame("Frame", nil, a)
    f.def = def
    if not f.bg then
      f.bg = f:CreateTexture(nil, "BACKGROUND")
      f.bg:SetTexture(BAR_TEX)
      f.bg:SetVertexColor(0.035, 0.045, 0.06, 0.9)
      f.bg:SetAllPoints(f)
    end
    f:SetScript("OnDragStart", function()
      if not RoguetimerDB.locked then a:StartMoving() end
    end)
    f:SetScript("OnDragStop", SaveAnchorPosition)
    f.ghost = f:CreateTexture(nil, "BORDER")
    f.ghost:SetTexture(BAR_TEX)
    f.ghost:SetPoint("TOPLEFT", f, "TOPLEFT", 0, 0)
    f.fill = f:CreateTexture(nil, "OVERLAY", nil, -1)
    f.fill:SetTexture(BAR_TEX)
    f.fill:SetPoint("TOPLEFT", f, "TOPLEFT", 0, 0)
    if def.key == "RUP" then
      f.ruptureLayers = {}
      f.ruptureCurrentFill = f:CreateTexture(nil, "OVERLAY", nil, -1)
      f.ruptureCurrentFill:SetTexture(BAR_TEX)
      f.ruptureCurrentFill:SetPoint("TOPLEFT", f, "TOPLEFT", 0, 0)
      f.ruptureCurrentFill:SetHeight(db.height)
      f.ruptureCurrentFill:Hide()
    elseif def.key == "GAR" then
      f.garroteLayers = {}
    elseif def.key == "EXP" then
      f.inactiveOverlay = f:CreateTexture(nil, "ARTWORK")
      f.inactiveOverlay:SetTexture(BAR_TEX)
      f.inactiveOverlay:SetVertexColor(0.55, 0.55, 0.55, 0.45)
      f.inactiveOverlay:SetAllPoints(f)
      f.inactiveOverlay:Hide()
    end
    f.icon = f:CreateTexture(nil, "ARTWORK")
    f.icon:SetTexture("Interface\\Icons\\" .. def.tex)
    f.icon:SetTexCoord(0.07, 0.93, 0.07, 0.93)
    f.icon:SetPoint("RIGHT", f, "LEFT", -3, 0)
    f.text = f:CreateFontString(nil, "OVERLAY")
    f.text:SetFont(STANDARD_TEXT_FONT or "Fonts\\FRIZQT__.TTF", 12, "OUTLINE")
    f.text:SetJustifyH("RIGHT")
    f.text:SetPoint("RIGHT", f, "RIGHT", -4, 0)
    f:Show()
    FB.bars[i] = f
    if def.native then BuildNativeTracker(f) end
    ApplyBarColor(f)
  end
  Layout()
  a:Show()
end

local function SetOptionText(region, text, size, color)
  region:SetFont(STANDARD_TEXT_FONT or "Fonts\\FRIZQT__.TTF", size or 12, "")
  region:SetText(text)
  if color then region:SetTextColor(color[1], color[2], color[3]) end
end

local function CreatePanelButton(parent, text, width, height)
  local button = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
  button:SetWidth(width)
  button:SetHeight(height)
  button:SetText(text)
  button.label = button:GetFontString()
  if button.label then
    button.label:SetFont(STANDARD_TEXT_FONT or "Fonts\\FRIZQT__.TTF", 12, "")
  end
  return button
end

local function CreateOptions()
  local panel = CreateFrame("Frame", "RoguetimerOptions", UIParent, "UIPanelDialogTemplate")
  FB.options = panel
  panel:SetWidth(560)
  panel:SetHeight(560)
  panel:SetFrameStrata("DIALOG")
  panel:SetClampedToScreen(true)
  panel:EnableMouse(true)
  panel:SetMovable(true)
  panel:RegisterForDrag("LeftButton")
  panel:SetScript("OnDragStart", function(self) self:StartMoving() end)
  panel:SetScript("OnDragStop", function(self) self:StopMovingOrSizing() end)
  panel:SetPoint("CENTER", UIParent, "CENTER", 0, 0)
  local titleBar = CreateFrame("Frame", nil, panel)
  titleBar:SetPoint("TOPLEFT", panel, "TOPLEFT", 16, -16)
  titleBar:SetPoint("TOPRIGHT", panel, "TOPRIGHT", -16, -16)
  titleBar:SetHeight(44)
  titleBar:EnableMouse(true)
  titleBar:RegisterForDrag("LeftButton")
  titleBar:SetScript("OnDragStart", function() panel:StartMoving() end)
  titleBar:SetScript("OnDragStop", function() panel:StopMovingOrSizing() end)
  local title = panel:CreateFontString(nil, "OVERLAY")
  title:SetPoint("LEFT", titleBar, "LEFT", 12, 0)
  SetOptionText(title, "Roguetimer", 14)
  local description = panel:CreateFontString(nil, "OVERLAY")
  description:SetPoint("LEFT", title, "RIGHT", 12, 0)
  SetOptionText(description, "Options", 14)
  local close = panel.CloseButton or _G.RoguetimerOptionsCloseButton
  if close then close:SetScript("OnClick", function() panel:Hide() end) end

  local function AddSectionHeading(text, y)
    local heading = panel:CreateFontString(nil, "OVERLAY")
    heading:SetPoint("TOPLEFT", panel, "TOPLEFT", 24, y)
    SetOptionText(heading, text, 12)
  end

  AddSectionHeading("TRACKED TIMERS", -56)
  local exposeAlertHeading = panel:CreateFontString(nil, "OVERLAY")
  exposeAlertHeading:SetPoint("TOPRIGHT", panel, "TOPRIGHT", -318, -56)
  SetOptionText(exposeAlertHeading, "5CP ALERT", 10)
  local fullWidthHeading = panel:CreateFontString(nil, "OVERLAY")
  fullWidthHeading:SetPoint("TOPRIGHT", panel, "TOPRIGHT", -266, -56)
  SetOptionText(fullWidthHeading, "FULL", 10)

  local trackedRows = {}
  local function RefreshTrackedRowPositions()
    for index, def in ipairs(GetOrderedDefinitions()) do
      local controls = trackedRows[def.key]
      local y = -72 - (index - 1) * 28
      controls.row:ClearAllPoints()
      controls.row:SetPoint("TOPLEFT", panel, "TOPLEFT", 20, y)
      controls.icon:ClearAllPoints()
      controls.icon:SetPoint("LEFT", controls.row, "RIGHT", 5, 0)
      controls.name:ClearAllPoints()
      controls.name:SetPoint("LEFT", controls.icon, "RIGHT", 6, 0)
      controls.rowOption:ClearAllPoints()
      controls.rowOption:SetPoint("TOPRIGHT", panel, "TOPRIGHT",
        def.key == "EXP" and -318 or -266, y + 1)
      controls.swatch:ClearAllPoints()
      controls.swatch:SetPoint("TOPRIGHT", panel, "TOPRIGHT", -87, y + 1)
      controls.reset:ClearAllPoints()
      controls.reset:SetPoint("TOPRIGHT", panel, "TOPRIGHT", -24, y + 1)
      controls.up:ClearAllPoints()
      controls.up:SetPoint("TOPRIGHT", panel, "TOPRIGHT", -177, y + 1)
      controls.down:ClearAllPoints()
      controls.down:SetPoint("LEFT", controls.up, "RIGHT", 2, 0)
    end
  end

  local function AddTrackedBarRow(def, index, label)
    local toggleIndex = (FB.toggleIndex or 0) + 1
    FB.toggleIndex = toggleIndex
    local rowName = "RoguetimerOptionToggle" .. toggleIndex
    local row = CreateFrame("CheckButton", rowName, panel, "InterfaceOptionsCheckButtonTemplate")
    local y = -72 - (index - 1) * 28
    row:SetSize(24, 24)
    row:SetPoint("TOPLEFT", panel, "TOPLEFT", 20, y)
    row:SetChecked(RoguetimerDB.bars[def.key] ~= false)
    local text = row.Text or row.text or _G[rowName .. "Text"]
    if text then
      text:SetText("")
      text:Hide()
    end
    row:SetScript("OnClick", function()
      RoguetimerDB.bars[def.key] = row:GetChecked() and true or false
      UpdateBars()
    end)

    local rowOption = CreateFrame("CheckButton", nil, panel, "InterfaceOptionsCheckButtonTemplate")
    rowOption:SetSize(24, 24)
    rowOption:SetPoint("TOPRIGHT", panel, "TOPRIGHT", def.key == "EXP" and -318 or -266, y + 1)
    if def.key == "EXP" then
      rowOption:SetChecked(RoguetimerDB.exposeFiveCPAlert)
    else
      rowOption:SetChecked(RoguetimerDB.fullWidthTimers[def.key])
    end
    local rowOptionText = rowOption.Text or rowOption.text
    if rowOptionText then rowOptionText:SetText(""); rowOptionText:Hide() end
    rowOption:SetScript("OnClick", function()
      if def.key == "EXP" then
        RoguetimerDB.exposeFiveCPAlert = rowOption:GetChecked() and true or false
      else
        RoguetimerDB.fullWidthTimers[def.key] = rowOption:GetChecked() and true or false
      end
      UpdateBars()
    end)
    rowOption:SetScript("OnEnter", function(self)
      if GameTooltip then
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:AddLine(def.key == "EXP" and "Animate the 5-CP Expose alert"
          or "Fill this timer to full width", 1, 0.82, 0.2)
        GameTooltip:Show()
      end
    end)
    rowOption:SetScript("OnLeave", function()
      if GameTooltip then GameTooltip:Hide() end
    end)

    local icon = panel:CreateTexture(nil, "ARTWORK")
    icon:SetSize(20, 20)
    icon:SetPoint("LEFT", row, "RIGHT", 5, 0)
    icon:SetTexture("Interface\\Icons\\" .. def.tex)
    icon:SetTexCoord(0.07, 0.93, 0.07, 0.93)

    local name = panel:CreateFontString(nil, "OVERLAY")
    name:SetPoint("LEFT", icon, "RIGHT", 6, 0)
    name:SetWidth(105)
    name:SetJustifyH("LEFT")
    SetOptionText(name, label, 12)

    local up = CreatePanelButton(panel, "Up", 40, 22)
    up:SetPoint("TOPRIGHT", panel, "TOPRIGHT", -177, y + 1)
    local down = CreatePanelButton(panel, "Down", 40, 22)
    down:SetPoint("LEFT", up, "RIGHT", 2, 0)

    local swatch = CreateFrame("Button", nil, panel)
    swatch:SetSize(36, 22)
    swatch:SetPoint("TOPRIGHT", panel, "TOPRIGHT", -87, y + 1)
    swatch.border = swatch:CreateTexture(nil, "BACKGROUND")
    swatch.border:SetTexture(BAR_TEX)
    swatch.border:SetVertexColor(0.06, 0.06, 0.06, 1)
    swatch.border:SetAllPoints(swatch)
    swatch.texture = swatch:CreateTexture(nil, "ARTWORK")
    swatch.texture:SetTexture(BAR_TEX)
    swatch.texture:SetDrawLayer("OVERLAY", 5)
    swatch.texture:SetPoint("TOPLEFT", swatch, "TOPLEFT", 3, -3)
    swatch.texture:SetPoint("BOTTOMRIGHT", swatch, "BOTTOMRIGHT", -3, 3)

    local reset = CreatePanelButton(panel, "Reset", 58, 22)
    reset:SetPoint("TOPRIGHT", panel, "TOPRIGHT", -24, y + 1)

    local function RefreshColor()
      local color = GetBarColor(def.key)
      SetSolidColor(swatch.texture, color[1], color[2], color[3], 1)
      swatch.texture:SetAlpha(1)
      UpdateBars()
    end
    local function SetColor(r, g, b)
      RoguetimerDB.colors[def.key] = {
        math.max(0, math.min(1, r)),
        math.max(0, math.min(1, g)),
        math.max(0, math.min(1, b)),
      }
      RefreshColor()
    end
    swatch:SetScript("OnClick", function()
      local picker = ColorPickerFrame
      if not picker then
        DEFAULT_CHAT_FRAME:AddMessage("Roguetimer: this client has no color picker.")
        return
      end
      local color = GetBarColor(def.key)
      local previous = { r = color[1], g = color[2], b = color[3] }
      local function RestoreColor(oldColor)
        if oldColor then SetColor(oldColor.r, oldColor.g, oldColor.b) end
      end
      if type(picker.SetupColorPickerAndShow) == "function" then
        picker:SetupColorPickerAndShow({
          r = color[1], g = color[2], b = color[3], hasOpacity = false,
          swatchFunc = function()
            local r, g, b = picker:GetColorRGB()
            SetColor(r, g, b)
          end,
          cancelFunc = RestoreColor,
        })
      else
        picker.hasOpacity = false
        picker.func = function()
          local r, g, b = picker:GetColorRGB()
          SetColor(r, g, b)
        end
        picker.cancelFunc = RestoreColor
        picker.previousValues = previous
        picker:SetColorRGB(color[1], color[2], color[3])
        picker:Show()
      end
    end)
    reset:SetScript("OnClick", function()
      local color = DEFAULTS.colors[def.key]
      SetColor(color[1], color[2], color[3])
    end)
    up:SetScript("OnClick", function()
      if MoveBarOrder(def.key, -1) then RefreshTrackedRowPositions() end
    end)
    down:SetScript("OnClick", function()
      if MoveBarOrder(def.key, 1) then RefreshTrackedRowPositions() end
    end)
    trackedRows[def.key] = {
      row = row,
      icon = icon,
      name = name,
      rowOption = rowOption,
      up = up,
      down = down,
      swatch = swatch,
      reset = reset,
    }
    RefreshColor()
  end

  for index, def in ipairs(GetOrderedDefinitions()) do
    AddTrackedBarRow(def, index, ({
      SND = "Slice and Dice",
      RUP = "Rupture",
      GAR = "Garrote",
      EXP = "Expose Armor",
      VEN = "Venom",
    })[def.key])
  end
  RefreshTrackedRowPositions()

  AddSectionHeading("DISPLAY & SIZE", -222)
  local function AddToggle(label, y, getValue, setValue, relayout)
    local toggleIndex = (FB.toggleIndex or 0) + 1
    FB.toggleIndex = toggleIndex
    local rowName = "RoguetimerOptionToggle" .. toggleIndex
    local row = CreateFrame("CheckButton", rowName, panel, "InterfaceOptionsCheckButtonTemplate")
    row:SetPoint("TOPLEFT", panel, "TOPLEFT", 20, y)
    row:SetChecked(getValue())
    local text = row.Text or row.text or _G[rowName .. "Text"]
    if text then
      text:SetText(label)
      text:SetFont(STANDARD_TEXT_FONT or "Fonts\\FRIZQT__.TTF", 12, "")
    else
      local labelText = row:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
      labelText:SetPoint("LEFT", row, "RIGHT", 2, 0)
      labelText:SetFont(STANDARD_TEXT_FONT or "Fonts\\FRIZQT__.TTF", 12, "")
      labelText:SetText(label)
    end
    local function Refresh()
      row:SetChecked(getValue())
    end
    row:SetScript("OnClick", function()
      setValue(row:GetChecked() and true or false)
      Refresh()
      if relayout then Layout() end
      UpdateBars()
    end)
    row.Refresh = Refresh
    Refresh()
    return row
  end

  AddToggle("Show icons beside bars", -250,
    function() return RoguetimerDB.showIcons end,
    function(value) RoguetimerDB.showIcons = value end,
    true)
  local sndEfficiencyToggle = AddToggle("Color SnD prediction by refresh efficiency", -275,
    function() return RoguetimerDB.showSnDEfficiency end,
    function(value) RoguetimerDB.showSnDEfficiency = value end)
  sndEfficiencyToggle:SetScript("OnEnter", function(self)
    if GameTooltip then
      GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
      GameTooltip:AddLine("SnD refresh-efficiency proxy", 1, 0.82, 0.2)
      GameTooltip:AddLine("Green means less current SnD time would be lost by refreshing.", 0.85, 0.88, 0.94)
      GameTooltip:AddLine("This estimates uptime opportunity cost, not actual DPS.", 0.85, 0.88, 0.94)
      GameTooltip:Show()
    end
  end)
  sndEfficiencyToggle:SetScript("OnLeave", function()
    if GameTooltip then GameTooltip:Hide() end
  end)

  AddSectionHeading("TIMERS", -311)
  AddToggle("Active timers only", -329,
    function() return RoguetimerDB.activeTimersOnly end,
    function(value) RoguetimerDB.activeTimersOnly = value end)

  local function AddSizeControl(label, y, key, minimum, maximum, step)
    step = step or 1
    local text = panel:CreateFontString(nil, "OVERLAY")
    text:SetPoint("TOPLEFT", panel, "TOPLEFT", 32, y)
    SetOptionText(text, label, 12)
    local value = CreateFrame("EditBox", nil, panel, "InputBoxTemplate")
    value:SetSize(48, 22)
    value:SetAutoFocus(false)
    value:SetNumeric(true)
    value:SetMaxLetters(3)
    value:SetJustifyH("CENTER")
    value:SetFont(STANDARD_TEXT_FONT or "Fonts\\FRIZQT__.TTF", 12, "")
    value:SetText(tostring(RoguetimerDB[key]))
    local minus = CreatePanelButton(panel, "-", 24, 22)
    local plus = CreatePanelButton(panel, "+", 24, 22)
    plus:SetPoint("TOPRIGHT", panel, "TOPRIGHT", -24, y + 1)
    value:SetPoint("RIGHT", plus, "LEFT", -6, 0)
    minus:SetPoint("RIGHT", value, "LEFT", -6, 0)

    local function CommitValue()
      local entered = tonumber(value:GetText())
      if not entered then
        value:SetText(tostring(RoguetimerDB[key]))
        return
      end
      local adjusted = math.max(minimum, math.min(maximum, math.floor(entered)))
      local changed = RoguetimerDB[key] ~= adjusted
      RoguetimerDB[key] = adjusted
      value:SetText(tostring(adjusted))
      if changed then
        Layout()
        UpdateBars()
      end
    end
    value:SetScript("OnEnterPressed", function(self)
      CommitValue()
      self:ClearFocus()
    end)
    value:SetScript("OnEditFocusLost", CommitValue)
    value:SetScript("OnEscapePressed", function(self)
      self:SetText(tostring(RoguetimerDB[key]))
      self:ClearFocus()
    end)

    local function Adjust(direction)
      RoguetimerDB[key] = math.max(minimum, math.min(maximum, RoguetimerDB[key] + direction * step))
      value:SetText(tostring(RoguetimerDB[key]))
      Layout()
      UpdateBars()
    end
    minus:SetScript("OnClick", function() Adjust(-1) end)
    plus:SetScript("OnClick", function() Adjust(1) end)
  end

  AddSizeControl("Bar width", -383, "width", 100, 420)
  AddSizeControl("Bar height", -410, "height", 12, 36)
  AddSizeControl("Timer background opacity (%)", -356, "backgroundOpacity", 0, 100, 5)

  AddSectionHeading("BAR POSITION", -448)
  local lock = CreatePanelButton(panel, "", 184, 26)
  lock:SetPoint("TOPLEFT", panel, "TOPLEFT", 26, -466)
  local function RefreshLock()
    lock:SetText(RoguetimerDB.locked and "Unlock Position" or "Lock Position")
  end
  lock:SetScript("OnClick", function()
    RoguetimerDB.locked = not RoguetimerDB.locked
    RefreshLock()
    Layout()
    UpdateBars()
  end)
  RefreshLock()

  local function SetAnchorPosition(x, y)
    RoguetimerDB.x, RoguetimerDB.y = x, y
    FB.anchor:ClearAllPoints()
    FB.anchor:SetPoint("TOPLEFT", UIParent, "BOTTOMLEFT", x, y)
  end

  local function CenterAnchor(axis)
    local screenWidth, screenHeight = UIParent:GetWidth(), UIParent:GetHeight()
    local anchorWidth, anchorHeight = FB.anchor:GetWidth(), FB.anchor:GetHeight()
    local x = FB.anchor:GetLeft() or (screenWidth - anchorWidth) / 2
    local y = FB.anchor:GetTop() or (screenHeight + anchorHeight) / 2 - 150
    if axis == "horizontal" then
      x = (screenWidth - anchorWidth) / 2
    else
      y = (screenHeight + anchorHeight) / 2
    end
    SetAnchorPosition(x, y)
  end

  local centerVertical = CreatePanelButton(panel, "Center Vertically", 184, 26)
  centerVertical:SetPoint("TOPLEFT", panel, "TOPLEFT", 26, -498)
  centerVertical:SetScript("OnClick", function() CenterAnchor("vertical") end)

  local centerHorizontal = CreatePanelButton(panel, "Center Horizontally", 184, 26)
  centerHorizontal:SetPoint("TOPRIGHT", panel, "TOPRIGHT", -26, -498)
  centerHorizontal:SetScript("OnClick", function() CenterAnchor("horizontal") end)

  local resetPosition = CreatePanelButton(panel, "Reset Position", 184, 26)
  resetPosition:SetPoint("TOPRIGHT", panel, "TOPRIGHT", -26, -466)
  resetPosition:SetScript("OnClick", function()
    RoguetimerDB.x, RoguetimerDB.y = nil, nil
    FB.anchor:ClearAllPoints()
    FB.anchor:SetPoint("CENTER", UIParent, "CENTER", 0, -100)
  end)
  panel:Hide()
  local function OpenOptions()
    panel:Show()
  end
  FB.openOptions = OpenOptions

  if Minimap then
    local button = CreateFrame("Button", "RoguetimerMinimapButton", Minimap)
    FB.minimapButton = button
    button:SetWidth(32)
    button:SetHeight(32)
    button:SetMovable(true)
    button:RegisterForDrag("LeftButton")
    button:SetFrameStrata("MEDIUM")
    if type(button.SetFrameLevel) == "function"
      and type(Minimap.GetFrameLevel) == "function" then
      button:SetFrameLevel(Minimap:GetFrameLevel() + 8)
    end
    if type(button.SetClampedToScreen) == "function" then
      button:SetClampedToScreen(true)
    end
    button.icon = button:CreateTexture(nil, "ARTWORK")
    button.icon:SetTexture("Interface\\Icons\\Ability_Warrior_Riposte")
    button.icon:SetWidth(20)
    button.icon:SetHeight(20)
    button.icon:SetPoint("CENTER", button, "CENTER", 0, 0)
    button.border = button:CreateTexture(nil, "OVERLAY")
    button.border:SetTexture("Interface\\Minimap\\MiniMap-TrackingBorder")
    button.border:SetWidth(54)
    button.border:SetHeight(54)
    button.border:SetPoint("TOPLEFT", button, "TOPLEFT", 0, 0)
    local function PositionMinimapButton(angle)
      angle = angle or RoguetimerDB.minimapAngle or 220
      RoguetimerDB.minimapAngle = angle
      local radians = angle * math.pi / 180
      local minimapWidth = type(Minimap.GetWidth) == "function" and Minimap:GetWidth() or 140
      local minimapHeight = type(Minimap.GetHeight) == "function" and Minimap:GetHeight() or minimapWidth
      local radiusX = minimapWidth / 2 + 5
      local radiusY = minimapHeight / 2 + 5
      local shape = type(GetMinimapShape) == "function" and GetMinimapShape() or "ROUND"
      local x, y
      if shape == "ROUND" then
        x, y = math.cos(radians) * radiusX, math.sin(radians) * radiusY
      else
        local diagonalX = math.sqrt(2 * radiusX * radiusX)
        local diagonalY = math.sqrt(2 * radiusY * radiusY)
        x = math.max(-radiusX, math.min(math.cos(radians) * diagonalX, radiusX))
        y = math.max(-radiusY, math.min(math.sin(radians) * diagonalY, radiusY))
      end
      button:ClearAllPoints()
      button:SetPoint("CENTER", Minimap, "CENTER",
        x, y)
    end
    local function UpdateMinimapButtonPosition()
      if type(GetCursorPosition) ~= "function"
        or type(Minimap.GetCenter) ~= "function"
        or type(Minimap.GetEffectiveScale) ~= "function" then
        return
      end

      local x, y = GetCursorPosition()
      local mx, my = Minimap:GetCenter()
      local scale = Minimap:GetEffectiveScale()
      if type(x) ~= "number" or type(y) ~= "number"
        or type(mx) ~= "number" or type(my) ~= "number"
        or type(scale) ~= "number" or scale <= 0 then
        return
      end
      local dx, dy = x / scale - mx, y / scale - my
      local angle
      if type(math.atan2) == "function" then
        angle = math.atan2(dy, dx) * 180 / math.pi
      elseif dx > 0 then
        angle = math.atan(dy / dx) * 180 / math.pi
      elseif dx < 0 then
        angle = math.atan(dy / dx) * 180 / math.pi + 180
      elseif dy > 0 then
        angle = 90
      else
        angle = -90
      end
      PositionMinimapButton(angle)
    end
    local dragging = false
    button:SetScript("OnDragStart", function()
      if type(InCombatLockdown) == "function" and InCombatLockdown() then
        DebugMessage("minimap button drag ignored during combat")
        return
      end
      dragging = true
    end)
    button:SetScript("OnUpdate", function()
      if dragging then
        if type(InCombatLockdown) == "function" and InCombatLockdown() then
          dragging = false
          return
        end
        UpdateMinimapButtonPosition()
      end
    end)
    button:SetScript("OnDragStop", function()
      if not dragging then return end
      dragging = false
      UpdateMinimapButtonPosition()
    end)
    PositionMinimapButton()
    button:SetScript("OnClick", function()
      OpenOptions()
    end)
    button:SetScript("OnEnter", function()
      if GameTooltip then
        GameTooltip:SetOwner(button, "ANCHOR_LEFT")
        GameTooltip:AddLine("Roguetimer", 1, 0.78, 0.32)
        GameTooltip:AddLine("Click to open options", 0.85, 0.88, 0.94)
        GameTooltip:Show()
      end
    end)
    button:SetScript("OnLeave", function()
      if GameTooltip then GameTooltip:Hide() end
    end)
  end
end

UpdateBars = function()
  local db = RoguetimerDB
  FB.anchor:Show()
  local now = GetTime()
  local W = db.width
  local cp = GetCP()
  local targetExists = SafeUnitExists("target")
  local targetIsDead = false
  if targetExists and type(UnitIsDeadOrGhost) == "function" then
    local ok, isDead = pcall(UnitIsDeadOrGhost, "target")
    if not ok then
      ReportApiError("UnitIsDeadOrGhost", isDead)
    elseif not IsSecretValue(isDead) and isDead == true then
      targetIsDead = true
    end
  end
  if targetExists and not targetIsDead and type(UnitIsDead) == "function" then
    local ok, isDead = pcall(UnitIsDead, "target")
    if not ok then
      ReportApiError("UnitIsDead", isDead)
    elseif not IsSecretValue(isDead) and isDead == true then
      targetIsDead = true
    end
  end
  local targetAlive = targetExists and not targetIsDead
  local targetKey = targetExists and UnitTimerKey("target") or nil
  local exposeKey = FB.lastExposeKey
  local exposeTimer = exposeKey and FB.timers[exposeKey] and FB.timers[exposeKey].EXP
  if exposeTimer and exposeTimer.start + exposeTimer.dur <= now then
    FB.timers[exposeKey].EXP = nil
    exposeTimer = nil
    FB.lastExposeKey = nil
  end
  if not exposeTimer then
    local newestStart = 0
    for unitKey, timers in pairs(FB.timers) do
      local timer = timers.EXP
      if timer and timer.start + timer.dur > now and timer.start > newestStart then
        newestStart = timer.start
        exposeKey, exposeTimer = unitKey, timer
      elseif timer then
        timers.EXP = nil
      end
    end
    FB.lastExposeKey = exposeKey
  end
  local activeRuptures = {}
  local activeGarrotes = {}
  local currentTargetRupture
  local currentTargetGarrote

  if targetExists and not targetAlive and targetKey and FB.timers[targetKey] then
    FB.timers[targetKey].RUP = nil
    FB.timers[targetKey].GAR = nil
    FB.timers[targetKey].EXP = nil
    if FB.lastExposeKey == targetKey then
      FB.lastExposeKey = nil
      exposeKey, exposeTimer = nil, nil
    end
  end

  if targetAlive and targetKey and FB.timers[targetKey] then
    currentTargetRupture = FB.timers[targetKey].RUP
    currentTargetGarrote = FB.timers[targetKey].GAR
  end

  for unitKey, timers in pairs(FB.timers) do
    local rupture = timers.RUP
    if rupture and rupture.start + rupture.dur > now then
      table.insert(activeRuptures, {
        key = unitKey,
        timer = rupture,
      })
    elseif rupture then
      timers.RUP = nil
    end
    local garrote = timers.GAR
    if garrote and garrote.start + garrote.dur > now then
      table.insert(activeGarrotes, { key = unitKey, timer = garrote })
    elseif garrote then
      timers.GAR = nil
    end
  end
  table.sort(activeRuptures, function(a, b)
    return tostring(a.key) < tostring(b.key)
  end)
  table.sort(activeGarrotes, function(a, b)
    return tostring(a.key) < tostring(b.key)
  end)

  for _, f in ipairs(FB.bars) do
    local def = f.def
    local remaining, ghost, activeDuration = 0, 0, 0
    local enabled = db.bars[def.key] ~= false
    local nativeActive = IsNativeActive(def)
    local fullWidth = db.fullWidthTimers[def.key] == true
    ApplyBarColor(f)

    if def.playerTimer then
      local playerKey = UnitTimerKey("player")
      if FB.timers[playerKey] and FB.timers[playerKey][def.key] then
        local timer = FB.timers[playerKey][def.key]
        remaining = math.max(0, timer.start + timer.dur - now)
        activeDuration = timer.dur
      end
    elseif def.key == "RUP" and currentTargetRupture then
      remaining = math.max(0, currentTargetRupture.start + currentTargetRupture.dur - now)
      activeDuration = currentTargetRupture.dur
    elseif def.key == "GAR" and currentTargetGarrote then
      remaining = math.max(0, currentTargetGarrote.start + currentTargetGarrote.dur - now)
      activeDuration = currentTargetGarrote.dur
    elseif def.key == "GAR" then
      for _, garrote in ipairs(activeGarrotes) do
        local garroteRemaining = garrote.timer.start + garrote.timer.dur - now
        if garroteRemaining > remaining then
          remaining = garroteRemaining
          activeDuration = garrote.timer.dur
        end
      end
    elseif def.key == "EXP" and exposeTimer then
      remaining = math.max(0, exposeTimer.start + exposeTimer.dur - now)
      activeDuration = exposeTimer.dur
      if nativeActive then
        -- The engine overlay is the truth for whatever is targeted. The addon's remembered
        -- timer is only drawn when we positively know the target is a different enemy.
        local otherTarget = (not targetKey)
          or (IsStableKey(targetKey) and IsStableKey(exposeKey) and targetKey ~= exposeKey)
        if not otherTarget then remaining = 0 end
      end
    elseif targetKey and FB.timers[targetKey] and FB.timers[targetKey][def.key] then
      local tm = FB.timers[targetKey][def.key]
      remaining = tm.start + tm.dur - now
      if remaining < 0 then remaining = 0 end
      activeDuration = tm.dur
    end
    if not db.activeTimersOnly and def.key ~= "GAR" and def.key ~= "VEN"
      and not nativeActive and targetAlive and (not def.finisher or cp > 0) then
      ghost = Duration(def, cp)
    end

    local visible = remaining > 0 or nativeActive
    if not db.activeTimersOnly then
      visible = true
    end
    if enabled and visible then
      f:Show()
      if f.bg then
        -- With "hide inactive bars" the engine-drawn background (which only exists while the
        -- debuff does) replaces the addon's always-visible one.
        if nativeActive and db.activeTimersOnly and db.locked then f.bg:Hide() else f.bg:Show() end
      end
      if f.inactiveOverlay then
        if remaining > 0 and targetKey ~= exposeKey then
          f.inactiveOverlay:Show()
        else
          f.inactiveOverlay:Hide()
        end
      end
      local barMaxTime = type(MAXTIME) == "number" and MAXTIME > 0 and MAXTIME or 30
      if def.key == "SND" then
        local sndMaxTime = Duration(def, 5)
        if type(sndMaxTime) == "number" and sndMaxTime > 0 then
          barMaxTime = sndMaxTime
        end
      end
      local ghostScale = barMaxTime
      local activeScale = barMaxTime
      if fullWidth and type(ghost) == "number" and ghost > 0 then
        ghostScale = ghost
      end
      if fullWidth and type(activeDuration) == "number" and activeDuration > 0 then
        activeScale = activeDuration
      end
      local gw = TimerFillWidth(ghost, ghostScale, W)
      local fw = activeDuration > 0
        and TimerFillWidth(remaining, activeScale, W) or 0
      f.debugTimerState = string.format("timer[rem=%s dur=%s scale=%s width=%s full=%s]",
        tostring(remaining), tostring(activeDuration), tostring(activeScale),
        tostring(fw), tostring(fullWidth))
      if def.key == "SND" then
        if db.showSnDEfficiency and ghost > 0 then
          local lostDuration = math.min(remaining, ghost)
          local efficiency = 1 - lostDuration / ghost
          f.ghost:SetVertexColor(1 - efficiency, efficiency, 0, 0.35)
        end
      elseif def.key == "EXP" then
        local color = GetBarColor(def.key)
        local brightness = cp >= 5 and 1 or 0.55
        local alpha = cp >= 5 and 0.35 or 0.14
        f.ghost:SetVertexColor(
          color[1] * brightness, color[2] * brightness, color[3] * brightness, alpha)
      end
      if gw >= 1 then f.ghost:SetWidth(gw); f.ghost:Show() else f.ghost:Hide() end
      if def.key == "RUP" then
        f.fill:Hide()
        if f.ruptureCurrentFill then
          if targetAlive and remaining > 0 then
            f.ruptureCurrentFill:SetWidth(fw)
            f.ruptureCurrentFill:Show()
          else
            f.ruptureCurrentFill:Hide()
          end
        end
        local layerIndex = 0
        for _, rupture in ipairs(activeRuptures) do
          if rupture.timer ~= currentTargetRupture then
            layerIndex = layerIndex + 1
            local layer = f.ruptureLayers[layerIndex]
            if not layer then
              layer = f:CreateTexture(nil, "OVERLAY", nil, -1)
              layer:SetTexture(BAR_TEX)
              layer:SetPoint("TOPLEFT", f, "TOPLEFT", 0, 0)
              layer:SetHeight(f:GetHeight())
              f.ruptureLayers[layerIndex] = layer
            end
            layer.alpha = 0.35 + ((layerIndex - 1) % 5) * 0.1
            local color = GetBarColor(def.key)
            layer:SetVertexColor(color[1], color[2], color[3], layer.alpha)
            local layerScale = fullWidth and rupture.timer.dur or MAXTIME
            local layerWidth = TimerFillWidth(
              rupture.timer.start + rupture.timer.dur - now, layerScale, W)
            if layerWidth > 0 then
              layer:SetWidth(layerWidth)
              layer:Show()
            else
              layer:Hide()
            end
          end
        end
        for i = layerIndex + 1, #f.ruptureLayers do
          f.ruptureLayers[i]:Hide()
        end
      elseif def.key == "GAR" then
        local visibleGarrotes = {}
        local primaryGarrote = currentTargetGarrote
        if not primaryGarrote and activeGarrotes[1] then
          primaryGarrote = activeGarrotes[1].timer
        end
        for _, garrote in ipairs(activeGarrotes) do
          if garrote.timer ~= primaryGarrote then
            table.insert(visibleGarrotes, garrote)
          end
        end
        local layerIndex = 0
        for _, garrote in ipairs(visibleGarrotes) do
          layerIndex = layerIndex + 1
          local layer = f.garroteLayers[layerIndex]
          if not layer then
            layer = f:CreateTexture(nil, "OVERLAY", nil, -1)
            layer:SetTexture(BAR_TEX)
            layer:SetPoint("TOPLEFT", f, "TOPLEFT", 0, 0)
            layer:SetHeight(f:GetHeight())
            f.garroteLayers[layerIndex] = layer
          end
          layer.alpha = 0.35 + ((layerIndex - 1) % 5) * 0.1
          local color = GetBarColor(def.key)
          layer:SetVertexColor(color[1], color[2], color[3], layer.alpha)
          local layerScale = fullWidth and garrote.timer.dur or MAXTIME
          local layerWidth = TimerFillWidth(
            garrote.timer.start + garrote.timer.dur - now, layerScale, W)
          if layerWidth > 0 then
            layer:SetWidth(layerWidth)
            layer:Show()
          else
            layer:Hide()
          end
        end
        for i = layerIndex + 1, #f.garroteLayers do
          f.garroteLayers[i]:Hide()
        end
        local primaryScale = primaryGarrote and fullWidth and primaryGarrote.dur or MAXTIME
        local currentWidth = primaryGarrote and TimerFillWidth(
          primaryGarrote.start + primaryGarrote.dur - now, primaryScale, W) or 0
        if primaryGarrote and currentWidth > 0 then
          f.fill:SetWidth(currentWidth)
          f.fill:Show()
        else
          f.fill:Hide()
        end
      elseif fw > 0 then
        f.fill:SetWidth(fw)
        f.fill:Show()
      else
        f.fill:Hide()
      end
      local displayed = remaining > 0 and remaining or ghost
      local exposePreview = def.key == "EXP" and remaining <= 0 and ghost > 0
      local exposeAlert = RoguetimerDB.exposeFiveCPAlert == true
      if exposePreview and cp >= 5 and exposeAlert then
        f.text:SetTextColor(1, 0.12, 0.12, 1)
        f.text:SetScale(1 + (math.sin(now * 5) + 1) * 0.04)
      else
        f.text:SetTextColor(1, 1, 1, 1)
        f.text:SetScale(1)
      end
      if displayed > 0 then
        if exposePreview then
          f.text:SetText(tostring(cp) .. (cp >= 5 and exposeAlert and "!" or ""))
        else
          f.text:SetText(string.format("%.1f", displayed))
        end
      else
        f.text:SetText("")
      end
    else
      if def.key == "RUP" then
        f.fill:Hide()
        if f.ruptureCurrentFill then f.ruptureCurrentFill:Hide() end
        for _, layer in ipairs(f.ruptureLayers or {}) do layer:Hide() end
      elseif def.key == "GAR" then
        f.fill:Hide()
        for _, layer in ipairs(f.garroteLayers or {}) do layer:Hide() end
      end
      f:Hide()
    end
  end
end

------------------------------------------------------------
-- Events / update loop
------------------------------------------------------------
local ev = CreateFrame("Frame", "RoguetimerEvents", UIParent)
local function RegisterEvent(name)
  local ok = pcall(ev.RegisterEvent, ev, name)
  if not ok and DEFAULT_CHAT_FRAME and DEFAULT_CHAT_FRAME.AddMessage then
    DEFAULT_CHAT_FRAME:AddMessage("Roguetimer: client does not support event " .. name)
  end
end
RegisterEvent("ADDON_LOADED")
RegisterEvent("PLAYER_ENTERING_WORLD")
RegisterEvent("PLAYER_TARGET_CHANGED")
RegisterEvent("ZONE_CHANGED_NEW_AREA")
RegisterEvent("UNIT_SPELLCAST_SUCCEEDED")
RegisterEvent("PLAYER_TALENT_UPDATE")
RegisterEvent("TRAIT_CONFIG_UPDATED")
do
  local registered = type(ev.RegisterUnitEvent) == "function"
    and pcall(ev.RegisterUnitEvent, ev, "UNIT_AURA", "target")
  if not registered then RegisterEvent("UNIT_AURA") end
end
do
  local registered = type(ev.RegisterUnitEvent) == "function"
    and pcall(ev.RegisterUnitEvent, ev, "UNIT_FLAGS", "target")
  if not registered then RegisterEvent("UNIT_FLAGS") end
end

local active = false

local function RefreshInstanceState()
  local inBattleground = IsInBattleground()
  if inBattleground ~= FB.inBattleground then
    FB.inBattleground = inBattleground
    DebugMessage("battleground state changed: " .. tostring(inBattleground))
  end
  TrackComboPoints()
  UpdateBars()
end

local function HandleEvent(self, e, a1, ...)
  e = e or event
  a1 = a1 or arg1
  if e == "ADDON_LOADED" then
    if a1 ~= "Roguetimer" then return end
    RoguetimerDB = RoguetimerDB or {}
    if ForeverBarsDB then
      for k, v in pairs(ForeverBarsDB) do
        if RoguetimerDB[k] == nil then RoguetimerDB[k] = v end
      end
    end
    ForeverBarsDB = nil
    if type(RoguetimerDB.colors) ~= "table" then RoguetimerDB.colors = {} end
    if type(RoguetimerDB.verifiedAuras) ~= "table" then RoguetimerDB.verifiedAuras = {} end
    if type(RoguetimerDB.settingsVersion) ~= "number" or RoguetimerDB.settingsVersion < 1 then
      RoguetimerDB.locked = DEFAULTS.locked
      RoguetimerDB.settingsVersion = 1
    end
    if RoguetimerDB.settingsVersion < 2 then
      RoguetimerDB.showInactive = DEFAULTS.showInactive
      RoguetimerDB.settingsVersion = 2
    end
    if RoguetimerDB.settingsVersion < 3 then
      RoguetimerDB.locked = DEFAULTS.locked
      RoguetimerDB.settingsVersion = 3
    end
    for k, v in pairs(DEFAULTS) do
      if k ~= "colors" and RoguetimerDB[k] == nil then RoguetimerDB[k] = v end
    end
    for _, def in ipairs(DEFS) do
      local color = RoguetimerDB.colors[def.key]
      if type(color) ~= "table"
        or type(color[1]) ~= "number" or color[1] < 0 or color[1] > 1
        or type(color[2]) ~= "number" or color[2] < 0 or color[2] > 1
        or type(color[3]) ~= "number" or color[3] < 0 or color[3] > 1 then
        RoguetimerDB.colors[def.key] = {
          DEFAULTS.colors[def.key][1],
          DEFAULTS.colors[def.key][2],
          DEFAULTS.colors[def.key][3],
        }
      end
    end
    if type(RoguetimerDB.width) ~= "number" then RoguetimerDB.width = DEFAULTS.width end
    if type(RoguetimerDB.height) ~= "number" then RoguetimerDB.height = DEFAULTS.height end
    if type(RoguetimerDB.spacing) ~= "number" then RoguetimerDB.spacing = DEFAULTS.spacing end
    RoguetimerDB.width = math.max(100, math.min(420, RoguetimerDB.width))
    RoguetimerDB.height = math.max(12, math.min(36, RoguetimerDB.height))
    RoguetimerDB.spacing = math.max(0, math.min(20, RoguetimerDB.spacing))
    if type(RoguetimerDB.backgroundOpacity) ~= "number" then
      RoguetimerDB.backgroundOpacity = DEFAULTS.backgroundOpacity
    end
    RoguetimerDB.backgroundOpacity = math.floor(math.max(0, math.min(100, RoguetimerDB.backgroundOpacity)))
    local savedFullWidth = RoguetimerDB.fullWidthTimers
    local fullWidthByBar = {}
    for _, def in ipairs(DEFS) do
      if type(savedFullWidth) == "table" and type(savedFullWidth[def.key]) == "boolean" then
        fullWidthByBar[def.key] = savedFullWidth[def.key]
      elseif type(savedFullWidth) == "boolean" then
        fullWidthByBar[def.key] = savedFullWidth
      else
        fullWidthByBar[def.key] = DEFAULTS.fullWidthTimers[def.key]
      end
    end
    RoguetimerDB.fullWidthTimers = fullWidthByBar
    if type(RoguetimerDB.exposeFiveCPAlert) ~= "boolean" then
      RoguetimerDB.exposeFiveCPAlert = DEFAULTS.exposeFiveCPAlert
    end
    if type(RoguetimerDB.activeTimersOnly) ~= "boolean" then
      RoguetimerDB.activeTimersOnly = DEFAULTS.activeTimersOnly
    end
    if type(RoguetimerDB.locked) ~= "boolean" then RoguetimerDB.locked = DEFAULTS.locked end
    if type(RoguetimerDB.showInactive) ~= "boolean" then RoguetimerDB.showInactive = DEFAULTS.showInactive end
    if type(RoguetimerDB.showIcons) ~= "boolean" then RoguetimerDB.showIcons = DEFAULTS.showIcons end
    if type(RoguetimerDB.showSnDEfficiency) ~= "boolean" then
      RoguetimerDB.showSnDEfficiency = DEFAULTS.showSnDEfficiency
    end
    if RoguetimerDB.settingsVersion < 4 then
      -- Keep bars at their old screen position when reserving space for hidden icons.
      if not RoguetimerDB.showIcons and type(RoguetimerDB.x) == "number" then
        RoguetimerDB.x = RoguetimerDB.x - RoguetimerDB.height - 3
      end
      RoguetimerDB.settingsVersion = 4
    end
    if RoguetimerDB.settingsVersion < 5 then
      local venomColor = RoguetimerDB.colors.VEN
      if type(venomColor) == "table"
        and venomColor[1] == 0.60 and venomColor[2] == 0.80 and venomColor[3] == 0.35 then
        RoguetimerDB.colors.VEN = {
          DEFAULTS.colors.VEN[1],
          DEFAULTS.colors.VEN[2],
          DEFAULTS.colors.VEN[3],
        }
      end
      RoguetimerDB.settingsVersion = 5
    end
    if RoguetimerDB.settingsVersion < 6 then
      if type(RoguetimerDB.bars) == "table" and RoguetimerDB.bars.VEN == false then
        RoguetimerDB.bars.VEN = true
      end
      RoguetimerDB.settingsVersion = 6
    end
    RoguetimerDB.showBackground = nil
    RoguetimerDB.backgroundAlpha = nil
    if type(RoguetimerDB.bars) ~= "table" then RoguetimerDB.bars = {} end
    for _, def in ipairs(DEFS) do
      if RoguetimerDB.bars[def.key] == nil then
        RoguetimerDB.bars[def.key] = def.defaultEnabled ~= false
      end
    end
    NormalizeBarOrder()
    local _, class = UnitClass("player")
    if class ~= "ROGUE" then return end
    active = true
    BuildUI()
    CreateOptions()
    ScanTalents()
    RefreshInstanceState()
  elseif not active then
    return
  elseif e == "PLAYER_ENTERING_WORLD" then
    ScanTalents()
    RefreshInstanceState()
  elseif e == "ZONE_CHANGED_NEW_AREA" then
    RefreshInstanceState()
  elseif e == "PLAYER_TARGET_CHANGED" then
    local previousTargetKey = FB.lastTargetKey
    if type(previousTargetKey) == "string"
      and string.sub(previousTargetKey, 1, 7) == "target:" then
      local previousTimers = FB.timers[previousTargetKey]
      if previousTimers then previousTimers.EXP = nil end
      if FB.lastExposeKey == previousTargetKey then FB.lastExposeKey = nil end
    end
    FB.targetGeneration = FB.targetGeneration + 1
    FB.pendingCP = 0
    FB.pendingTarget = nil
    if next(FB.pending) ~= nil then
      DebugMessage("pending cast dropped: target changed before confirmation")
    end
    FB.pending = {}
    TrackComboPoints()
    DebugMessage("target changed: " .. tostring(FB.lastTargetKey))
    UpdateBars()
  elseif e == "PLAYER_TALENT_UPDATE" or e == "TRAIT_CONFIG_UPDATED" then
    ScanTalents()
  elseif e == "UNIT_FLAGS" then
    if not IsSecretValue(a1) and a1 == "target" then UpdateBars() end
  elseif e == "UNIT_AURA" then
    if not IsSecretValue(a1) and a1 == "target" then ResolvePending() end
  elseif e == "UNIT_SPELLCAST_SUCCEEDED" then
    TrackFinisherCast(a1, ...)
  end
end

ev:SetScript("OnEvent", function(...)
  return RunWithDiagnostics("event", HandleEvent, ...)
end)

local function HandleUpdate(self, elapsed)
  if not active then return end
  FB.updateElapsed = (FB.updateElapsed or 0) + (elapsed or 0)
  if FB.updateElapsed < 0.1 then return end
  FB.updateElapsed = FB.updateElapsed % 0.1
  TrackComboPoints()
  ResolvePending()
  UpdateBars()
end

ev:SetScript("OnUpdate", function(...)
  return RunWithDiagnostics("update", HandleUpdate, ...)
end)

------------------------------------------------------------
-- Slash commands
SLASH_ROGUETIMER1 = "/roguetimer"
SlashCmdList["ROGUETIMER"] = function(msg)
  if not active then return end
  local db = RoguetimerDB
  msg = string.lower(msg or "")
  local _, _, cmd, val = string.find(msg, "^(%S*)%s*(%S*)$")
  if cmd == "" or cmd == "options" then
    FB.openOptions()
  elseif cmd == "unlock" then db.locked = false; Layout(); UpdateBars()
  elseif cmd == "lock" then db.locked = true; Layout(); UpdateBars()
  elseif cmd == "debug" then
    FB.debug = not FB.debug
    DEFAULT_CHAT_FRAME:AddMessage("Roguetimer diagnostics " .. (FB.debug and "enabled" or "disabled"))
    DebugState()
  elseif cmd == "status" then
    UpdateBars()
    DebugState()
  elseif cmd == "native" then
    local out = function(text) DEFAULT_CHAT_FRAME:AddMessage("Roguetimer: " .. text) end
    if val == "off" or val == "on" then
      SetNativeOverlayEnabled(val == "on")
      out("engine overlay " .. val .. (val == "off"
        and " - Expose Armor falls back to addon timers, marked ? when the debuff cannot be confirmed" or ""))
      return
    end
    out("engine overlay setting: " .. tostring(db.nativeOverlay ~= false))
    out("addon aura reads trusted right now (EXP): " .. tostring(AuraReadsTrusted(FB.defByKey.EXP)))
    if C_Secrets then
      local function Show(label, fn, ...)
        if type(fn) ~= "function" then out("  " .. label .. ": API missing"); return end
        local ok, value = pcall(fn, ...)
        out("  " .. label .. ": " .. (ok and (IsSecretValue(value) and "<secret>" or tostring(value))
          or ("error " .. tostring(value))))
      end
      Show("C_Secrets.ShouldAurasBeSecret()", C_Secrets.ShouldAurasBeSecret)
      Show("C_Secrets.ShouldSpellAuraBeSecret(Expose Armor)", C_Secrets.ShouldSpellAuraBeSecret, 11198)
      Show("C_Secrets.GetSpellAuraSecrecy(Expose Armor)", C_Secrets.GetSpellAuraSecrecy, 11198)
    else
      out("  C_Secrets namespace missing on this client")
    end
    local pendingCount = 0
    for _ in pairs(FB.pending) do pendingCount = pendingCount + 1 end
    out("pending casts: " .. pendingCount)
    for defKey, status in pairs(FB.nativeStatus) do
      out(defKey .. " engine overlay active=" .. tostring(status.active))
      for _, line in ipairs(status.steps) do out("  " .. line) end
    end
    local seen = {}
    for defKey in pairs(db.verifiedAuras or {}) do table.insert(seen, defKey) end
    out("debuffs confirmed readable at least once: " .. (#seen > 0 and table.concat(seen, ",") or "none"))
  elseif cmd == "width" and tonumber(val) then db.width = tonumber(val); Layout()
  elseif cmd == "height" and tonumber(val) then db.height = tonumber(val); Layout()
  elseif cmd == "reset" or cmd == "center" then
    db.x, db.y = nil, nil
    FB.anchor:ClearAllPoints()
    FB.anchor:SetPoint("CENTER", UIParent, "CENTER", 0, -100)
  else
    DEFAULT_CHAT_FRAME:AddMessage("Roguetimer: /roguetimer options | unlock | lock | debug | status | native [on|off] | width N | height N | center")
  end
end
