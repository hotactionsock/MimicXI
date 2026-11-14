-----------------------------------
-- FATE System Engine
-- Global namespace: xi.fate
-- State is keyed by (zoneID, eventIdx) to support multiple concurrent FATEs per zone.
-----------------------------------
require('scripts/globals/npc_util')

xi      = xi      or {}
xi.fate = xi.fate or {}

-----------------------------------
-- Settings
-----------------------------------
xi.fate.settings =
{
    -- Master switch. false = no FATE starts anywhere, and any FATE that is
    -- running is shut down quietly (no callout, no chest) the next time its
    -- zone ticks. Set back to true to turn FATEs on again.
    ENABLED          = false, -- off while the world bots are being worked on

    CHEST_DURATION   = 300,   -- seconds chest persists after resolution
    SCHEDULER_PERIOD = 60,    -- minimum seconds between scheduler ticks per zone
    DEFAULT_CHANCE   = 0.15,  -- default per-tick spawn probability
    DEFAULT_COOLDOWN = 600,   -- default seconds between FATEs in a zone

    -- Boss max HP is a function of the FATE's level ONLY - the base mob a boss clones
    -- (its job/family/template) contributes nothing to HP. Anchors are { level, HP } for a
    -- 1-star boss at the 1-player baseline; levels in between are linearly interpolated.
    BOSS_HP_BY_LEVEL =
    {
        {  1,   150 },
        { 10,  1100 },
        { 20,  3000 },
        { 30,  5500 },
        { 40,  8000 },
        { 50, 11000 },
        { 60, 14500 },
        { 75, 20000 },
        { 99, 32000 },
    },

    -- HP multiplier per boss star rating (def.bossStars, default 1). Applied on top of the
    -- level table. Player-count and dynamic-difficulty scaling stack on top of this.
    BOSS_STAR_HP_MULT = { [1] = 1, [2] = 3, [3] = 8 },

    -- Defaults for events that opt into a kill trigger (def.killTrigger = true, or a table
    -- overriding any of these). The event stops rolling the random spawn chance. Instead, while
    -- it is idle (off cooldown), each OTHER FATE that activates in the zone has `chance` to carry
    -- ONE `name` mob at that FATE's level; killing `kills` of them (zone-wide) fires the event's
    -- pre-announce. templateZoneId is resolved lazily (see getTriggerCfg) so this table doesn't
    -- depend on xi.zone being loaded yet.
    KILL_TRIGGER =
    {
        name           = 'Damselfly',
        templateName   = 'Damselfly',
        templateZone   = 'VALKURM_DUNES',  -- key into xi.zone; Damselfly's template lives in Valkurm Dunes' mobs.yaml
        kills          = 25,               -- kills (any players, whole zone) needed to fire the event
        chance         = 0.10,             -- per host FATE activation
    },
}

-- NOTE: every runtime registry below uses `or {}` on purpose. The file watcher hot-reloads this
-- file on save, and resetting these to {} at that point wipes the zone event definitions, entry
-- NPCs and mob entities while pre-announce/respawn timers and server-var state are still live -
-- pending FATEs then silently never fire (timers can't find their event def).
-- Zone event definitions - populated by fate_zones/ files
xi.fate.zones = xi.fate.zones or {}

-- In-memory participant registry: [zoneID][eventIdx] = { [playerID] = true }
xi.fate.participants = xi.fate.participants or {}

-- Players who have the FATETracker addon: [playerID] = true
-- Populated by !fateaddon register; cleared on zone-out / logout.
xi.fate.addonUsers = xi.fate.addonUsers or {}

-- Entry NPC entity references: [zoneID][eventIdx] = entity
xi.fate.entryNPCs = xi.fate.entryNPCs or {}

-- Chest NPC entity references: [zoneID][eventIdx] = entity
xi.fate.chestNPCs = xi.fate.chestNPCs or {}

-- Mob entity references: [zoneID][eventIdx] = { {entity, spawnPt}, ... }
xi.fate.mobEntities = xi.fate.mobEntities or {}

-- Scheduler rate limiter: [zoneID] = last tick unix timestamp
xi.fate.lastTick = xi.fate.lastTick or {}

-- Leash rate limiter: [zoneID] = last leash check unix timestamp
xi.fate.lastLeashTick = xi.fate.lastLeashTick or {}

-- Superboss tombstone data (in-memory, lives as long as the tombstone NPC): [eventID] = data table
xi.fate.tombstones = xi.fate.tombstones or {}

-- Collection-point NPC entity references: [zoneID][eventIdx] = { npc, npc, ... }
xi.fate.collectNPCs = xi.fate.collectNPCs or {}

-- Defense target NPC entity references: [zoneID][eventIdx] = { npc, npc, npc }
xi.fate.defenseTargetNPCs = xi.fate.defenseTargetNPCs or {}

-- Kill-trigger carrier mobs: [zoneID] = { gatedIdx = <trigger event>, cfg = <settings>, hosts = { [hostEventIdx] = { entity = mob } } }
xi.fate.triggerMobs = xi.fate.triggerMobs or {}


-----------------------------------
-- Internal constants
-----------------------------------
local STATE_IDLE     = 0
local STATE_ACTIVE   = 1
local STATE_COOLDOWN = 2
local STATE_PENDING  = 3  -- boss event selected, pre-announce timers running

local SCORE_MELEE   = 2
local SCORE_MAGIC   = 3
local SCORE_WS      = 5
local SCORE_ABILITY = 4
local SCORE_KILL    = 5

local BRONZE_THRESHOLD = 10
local SILVER_THRESHOLD = 40
local GOLD_THRESHOLD   = 100

local FATE_AREA_ID_BASE = 100

-----------------------------------
-- Server / char variable key helpers - all keyed by (zoneID, eventIdx)
-----------------------------------
local function stateKey(zoneID, eventIdx)    return string.format("[FATE][%d][%d]State",       zoneID, eventIdx) end
local function startKey(zoneID, eventIdx)    return string.format("[FATE][%d][%d]StartTime",   zoneID, eventIdx) end
local function killKey(zoneID, eventIdx)     return string.format("[FATE][%d][%d]KillCount",   zoneID, eventIdx) end
local function cooldownKey(zoneID, eventIdx) return string.format("[FATE][%d][%d]CooldownEnd", zoneID, eventIdx) end
local function victoryKey(zoneID, eventIdx)  return string.format("[FATE][%d][%d]Victory",     zoneID, eventIdx) end
local function regKey(zoneID, eventIdx)      return string.format("[FATE][%d][%d]Registered",  zoneID, eventIdx) end
local function scoreKey(zoneID, eventIdx)    return string.format("[FATE][%d][%d]Score",       zoneID, eventIdx) end
local function bandKey(zoneID, eventIdx)     return string.format("[FATE][%d][%d]Band",        zoneID, eventIdx) end
local function lootedKey(zoneID, eventIdx)   return string.format("[FATE][%d][%d]Looted",      zoneID, eventIdx) end
local function progressKey(id)               return string.format("[FATE][%d]Progress",        id) end  -- per-zone cumulative
local function scaleKey(zoneID, eventIdx)    return string.format("[FATE][%d][%d]ScaleN",      zoneID, eventIdx) end

local MAX_LOOT_SLOTS = 5
local function lootCountKey(zoneID, eventIdx)      return string.format("[FATE][%d][%d]LootN",   zoneID, eventIdx) end
local function lootIdxKey(zoneID, eventIdx)        return string.format("[FATE][%d][%d]LootIdx",  zoneID, eventIdx) end
local function lootSlotKey(zoneID, eventIdx, slot) return string.format("[FATE][%d][%d]Loot%d",   zoneID, eventIdx, slot) end

-----------------------------------
-- Superboss server-variable keys
-----------------------------------
local function sbGlobalCoolKey(id)   return string.format("[SBOSS][%s]LastKill",      id)       end  -- server var
local function sbPrereqKey(id)       return string.format("[FATE][%s]LastComplete",   id)       end  -- server var, also set for regular FATE bosses
local function sbEnrageStartKey(z,i) return string.format("[SBOSS][%d][%d]EnrStart",  z, i)    end  -- server var, 0 = not started
local function sbEnragedKey(z,i)     return string.format("[SBOSS][%d][%d]Enraged",   z, i)    end  -- server var
local function sbWaveKey(z,i)        return string.format("[SBOSS][%d][%d]Wave",       z, i)    end  -- volatile, current wave index
local function sbRageKey(z,i)        return string.format("[SBOSS][%d][%d]Rage",       z, i)    end  -- volatile, rage stack count
local function sbPersonalCoolKey(id) return string.format("[SBOSS][%s]Personal",      id)      end  -- char var, last loot timestamp

local function momentumKey(z)        return string.format("[FATE][%d]Streak",          z)        end  -- server var, consecutive victories
local function triggerKillsKey(z, i) return string.format("[FATE][%d][%d]TriggerKills", z, i)   end  -- server var, carrier-mob kills toward the kill trigger
local function dynDiffKey(z, i)      return string.format("[FATE][%d][%d]DynDiff",     z, i)     end  -- server var, dynamic difficulty tier
local function collectCountKey(z, i) return string.format("[FATE][%d][%d]CollectN",    z, i)     end  -- char var, personal collection count

-----------------------------------
-- Scaling
-- hpPct / dmgPct passed directly to HP_SCALE and BASE_DAMAGE_MULTIPLIER mob mods.
-- HP_SCALE: (value/100) * base maxHP.  100=1x, 150=1.5x, 200=2x.
-- BASE_DAMAGE_MULTIPLIER: (value/100) * base damage.  100=1x, 115=1.15x.
-----------------------------------
local SCALE_CAP = 6  -- clamp participant count so scaling doesn't spiral

xi.fate.getScaleN = function(zoneID, eventIdx)
    return math.max(1, math.min(SCALE_CAP, GetServerVariable(scaleKey(zoneID, eventIdx))))
end

-- Returns the EXP bonus multiplier (0.0–0.30) from the zone's consecutive-victory streak.
xi.fate.getMomentumBonus = function(zoneID)
    local streak = GetServerVariable(momentumKey(zoneID))
    if     streak >= 8 then return 0.30
    elseif streak >= 5 then return 0.20
    elseif streak >= 3 then return 0.10
    else                     return 0
    end
end

-----------------------------------
-- State queries
-----------------------------------
xi.fate.isActive = function(zoneID, eventIdx)
    return GetServerVariable(stateKey(zoneID, eventIdx)) == STATE_ACTIVE
end

-- Returns the eventDef table for a given slot (direct lookup, no server var needed).
xi.fate.getEventDef = function(zoneID, eventIdx)
    local zoneData = xi.fate.zones[zoneID]
    if not zoneData then return nil end
    return zoneData.events[eventIdx]
end

xi.fate.getLevel = function(zoneID, eventIdx)
    local def = xi.fate.getEventDef(zoneID, eventIdx)
    return def and def.level or 0
end

xi.fate.getRemaining = function(zoneID, eventIdx)
    local def = xi.fate.getEventDef(zoneID, eventIdx)
    if not def then return 0 end
    local elapsed = GetSystemTime() - GetServerVariable(startKey(zoneID, eventIdx))
    return math.max(0, def.duration - elapsed)
end

-----------------------------------
-- Job weight table
-----------------------------------
xi.fate.jobWeights =
{
    [xi.job.WAR] = { melee = 2.0, ws = 2.0, magic = 0.5, ability = 1.0, heal = 0.3 },
    [xi.job.MNK] = { melee = 2.5, ws = 2.0, magic = 0.3, ability = 1.5, heal = 0.3 },
    [xi.job.WHM] = { melee = 0.3, ws = 0.5, magic = 1.5, ability = 1.5, heal = 3.0 },
    [xi.job.BLM] = { melee = 0.2, ws = 0.5, magic = 3.0, ability = 1.0, heal = 0.2 },
    [xi.job.RDM] = { melee = 0.8, ws = 1.0, magic = 2.0, ability = 1.5, heal = 1.5 },
    [xi.job.THF] = { melee = 1.5, ws = 2.5, magic = 0.5, ability = 2.0, heal = 0.2 },
    [xi.job.PLD] = { melee = 1.5, ws = 1.5, magic = 0.8, ability = 1.5, heal = 0.5 },
    [xi.job.DRK] = { melee = 1.8, ws = 2.0, magic = 1.0, ability = 1.5, heal = 0.2 },
    [xi.job.BST] = { melee = 1.0, ws = 1.0, magic = 0.5, ability = 2.0, heal = 0.3 },
    [xi.job.BRD] = { melee = 0.5, ws = 0.8, magic = 1.0, ability = 2.5, heal = 1.0 },
    [xi.job.RNG] = { melee = 1.0, ws = 2.5, magic = 0.5, ability = 1.5, heal = 0.2 },
    [xi.job.SAM] = { melee = 1.8, ws = 2.5, magic = 0.3, ability = 1.5, heal = 0.2 },
    [xi.job.NIN] = { melee = 1.8, ws = 2.0, magic = 1.0, ability = 2.0, heal = 0.2 },
    [xi.job.DRG] = { melee = 2.0, ws = 2.0, magic = 0.3, ability = 1.5, heal = 0.3 },
    [xi.job.SMN] = { melee = 0.3, ws = 0.5, magic = 2.5, ability = 2.0, heal = 0.5 },
    [xi.job.BLU] = { melee = 1.5, ws = 1.5, magic = 2.0, ability = 1.5, heal = 0.5 },
    [xi.job.COR] = { melee = 0.8, ws = 1.5, magic = 0.5, ability = 2.5, heal = 0.3 },
    [xi.job.PUP] = { melee = 1.0, ws = 1.5, magic = 0.5, ability = 2.5, heal = 0.3 },
    [xi.job.DNC] = { melee = 1.8, ws = 1.8, magic = 0.3, ability = 2.0, heal = 1.0 },
    [xi.job.SCH] = { melee = 0.3, ws = 0.5, magic = 2.5, ability = 2.0, heal = 2.0 },
    [xi.job.GEO] = { melee = 0.3, ws = 0.5, magic = 2.0, ability = 2.5, heal = 0.5 },
    [xi.job.RUN] = { melee = 1.5, ws = 1.5, magic = 1.0, ability = 2.0, heal = 0.5 },
}

local defaultWeights = { melee = 1.0, ws = 1.0, magic = 1.0, ability = 1.0, heal = 1.0 }

local function getWeight(player, actionType)
    local w = xi.fate.jobWeights[player:getMainJob()] or defaultWeights
    return w[actionType] or 1.0
end

-----------------------------------
-- Contribution scoring
-----------------------------------
xi.fate.addScore = function(player, zoneID, eventIdx, actionType, basePoints)
    if not xi.fate.isActive(zoneID, eventIdx) then return end
    if player:getCharVar(regKey(zoneID, eventIdx)) == 0 then return end
    local points = math.max(1, math.floor(basePoints * getWeight(player, actionType)))
    player:incrementCharVar(scoreKey(zoneID, eventIdx), points)
end

-- Resolves the PC who should get FATE credit for an action. Own actions credit
-- the actor directly; a trust or pet's actions credit its summoning master, so
-- players who lean on their trusts/pets aren't shut out of Gold-tier scoring.
local function creditedPlayer(entity)
    if not entity then return nil end
    if entity:isPC() then return entity end
    if entity:isTrust() or entity:isPet() then
        local master = entity:getMaster()
        if master and master:isPC() then
            return master
        end
    end
    return nil
end

xi.fate.onMagic   = function(caster, spell, zoneID, eventIdx)
    local credited = creditedPlayer(caster)
    if credited then xi.fate.addScore(credited, zoneID, eventIdx, "magic", SCORE_MAGIC) end
end
xi.fate.onAbility = function(player, ability, zoneID, eventIdx)
    local credited = creditedPlayer(player)
    if credited then xi.fate.addScore(credited, zoneID, eventIdx, "ability", SCORE_ABILITY) end
end
xi.fate.onWS      = function(player, wsID, zoneID, eventIdx)
    local credited = creditedPlayer(player)
    if credited then xi.fate.addScore(credited, zoneID, eventIdx, "ws", SCORE_WS) end
end
-- Fires once per combat AI tick while a FATE mob is engaged (see onMobFight
-- below) - was a no-op despite SCORE_MELEE and every job's "melee" weight in
-- xi.fate.jobWeights already being defined for exactly this. Left unwired,
-- basic melee swings (most jobs' primary damage source, and often ALL of a
-- solo fight's damage) earned zero score - only weaponskills/magic/abilities/
-- the kill did, capping a melee-heavy solo player's score in the low teens
-- regardless of how much of the mob's HP they actually accounted for.
xi.fate.onMelee   = function(target, zoneID, eventIdx)
    local credited = creditedPlayer(target)
    if credited then xi.fate.addScore(credited, zoneID, eventIdx, "melee", SCORE_MELEE) end
end

-- Calls a named function from a FATE mob's zone script, if one exists.
-- Dynamic entities are named "DE_<prefix><base>" so we strip the DE_ prefix
-- and any leading non-ASCII byte to derive the canonical script name, then
-- look it up in xi.zones[zoneName].mobs[scriptName].
xi.fate.callMobScript = function(mob, zoneID, funcName, ...)
    local zoneDef = xi.fate.zones[zoneID]
    if not zoneDef then return end
    local mobName = mob:getName()
    if mobName:sub(1, 3) ~= "DE_" then return end
    mobName = mobName:sub(4)
    if #mobName > 0 and string.byte(mobName, 1) > 127 then
        mobName = mobName:sub(2)
    end
    mobName = mobName:gsub(" ", "_")
    local scriptFunc = xi.zones and
                       xi.zones[zoneDef.zoneName] and
                       xi.zones[zoneDef.zoneName].mobs and
                       xi.zones[zoneDef.zoneName].mobs[mobName] and
                       xi.zones[zoneDef.zoneName].mobs[mobName][funcName]
    if scriptFunc then
        scriptFunc(...)
    end
end

xi.fate.calcBand = function(score)
    if score >= GOLD_THRESHOLD   then return 3 end
    if score >= SILVER_THRESHOLD then return 2 end
    if score >= BRONZE_THRESHOLD then return 1 end
    return 0
end

-----------------------------------
-- Registration
-----------------------------------
xi.fate.register = function(player, zoneID, eventIdx)
    if player:getCharVar(regKey(zoneID, eventIdx)) == 1 then return false end
    player:setCharVar(regKey(zoneID, eventIdx), 1)
    xi.fate.participants[zoneID]                              = xi.fate.participants[zoneID] or {}
    xi.fate.participants[zoneID][eventIdx]                    = xi.fate.participants[zoneID][eventIdx] or {}
    xi.fate.participants[zoneID][eventIdx][player:getID()]    = true

    -- Persistent participation tracking
    player:incrementCharVar('[FATE]Participated', 1)
    player:incrementCharVar(string.format('[FATE][%d]Participated', zoneID), 1)
    if player:getCharVar('[FATE]FirstDate') == 0 then
        player:setCharVar('[FATE]FirstDate', GetSystemTime())
    end

    xi.fate.applySync(player, zoneID, eventIdx)
    xi.fate.sendEventSync(player, zoneID, eventIdx)
    return true
end

xi.fate.findRegisteredPlayer = function(zoneID, eventIdx)
    local pool = xi.fate.participants[zoneID] and xi.fate.participants[zoneID][eventIdx]
    for playerID in pairs(pool or {}) do
        if PlayerHasValidSession(playerID) then
            local p = GetPlayerByID(playerID)
            if p then return p end
        end
    end
    return nil
end

-----------------------------------
-- Level sync
-----------------------------------

-- Snapshots the player's currently-summoned trusts (real Trust Magic + mimics) so they
-- can be resummoned right after a FATE-driven level sync. LEVEL_RESTRICTION's onEffectGain
-- (scripts/effects/level_restriction.lua) unconditionally clears all trusts on gain - that's
-- shared machinery also used by zone caps, Garrison, Expeditionary Force, and quests, so we
-- don't touch it. Instead FATE captures/restores around its own addStatusEffect calls, which
-- keeps every other LEVEL_RESTRICTION source (where losing trusts is the intended behavior)
-- untouched.
local function snapshotTrusts(player)
    local snapshot = {}
    for _, trust in pairs(player:getOwnTrusts()) do
        local mimicCharId = trust:getMimicSourceCharId()
        if mimicCharId ~= 0 then
            table.insert(snapshot, { mimic = mimicCharId })
        else
            table.insert(snapshot, { trustID = trust:getTrustID() })
        end
    end
    return snapshot
end

local function restoreTrusts(player, snapshot)
    for _, entry in ipairs(snapshot) do
        if entry.mimic then
            -- resummonMimicTrust bypasses the player-facing engaged/eligibility gate:
            -- this is restoring state the player already held a moment ago, not a new
            -- player-initiated summon, and mid-fight is exactly when this needs to work.
            player:resummonMimicTrust(entry.mimic)
        elseif entry.trustID and entry.trustID ~= 0 then
            player:spawnTrust(entry.trustID)
        end
    end
end

xi.fate.applySync = function(player, zoneID, eventIdx)
    local def = xi.fate.getEventDef(zoneID, eventIdx)
    if def and def.noSync then return end  -- superboss: open to all levels, no restriction
    local level = xi.fate.getLevel(zoneID, eventIdx)
    -- Use >= so players signing up exactly at the cap are also restricted.
    -- If they were already at level N the restriction has no effect on stats,
    -- but it prevents the engine from letting them play above N if they gain EXP mid-fight.
    if level > 0 and player:getMainLvl() >= level then
        local trusts = snapshotTrusts(player)
        local gained = player:addStatusEffect(xi.effect.LEVEL_RESTRICTION, { power = level, origin = player })
        if gained then
            restoreTrusts(player, trusts)
        end
    end
end

xi.fate.removeSync = function(player)
    if player:hasStatusEffect(xi.effect.LEVEL_RESTRICTION) then
        player:delStatusEffect(xi.effect.LEVEL_RESTRICTION)
        player:printToPlayer("Your level is no longer restricted.", xi.msg.channel.SYSTEM_3)
    end
end

xi.fate.checkSyncOnZoneIn = function(player)
    local zoneID   = player:getZoneID()
    local zoneData = xi.fate.zones[zoneID]
    if not zoneData then return end
    for eventIdx = 1, #zoneData.events do
        if xi.fate.isActive(zoneID, eventIdx) and player:getCharVar(regKey(zoneID, eventIdx)) == 1 then
            xi.fate.applySync(player, zoneID, eventIdx)
            return
        end
    end
end

-----------------------------------
-- Trigger area callbacks
-----------------------------------
xi.fate.onAreaEnter = function(player, triggerArea, zoneID)
    local zoneData = xi.fate.zones[zoneID]
    if not zoneData then return end
    local areaID = triggerArea:getTriggerAreaID()
    for eventIdx, eventDef in ipairs(zoneData.events) do
        if eventDef.triggerAreaID == areaID then
            if xi.fate.isActive(zoneID, eventIdx) then
                -- Only re-apply sync for players who already signed up (e.g. left and returned).
                -- New players must sign up via the herald NPC; do NOT auto-register here.
                if player:getCharVar(regKey(zoneID, eventIdx)) == 1 then
                    xi.fate.applySync(player, zoneID, eventIdx)
                end
            end
            return
        end
    end
end

xi.fate.onAreaLeave = function(player, triggerArea, zoneID)
    local zoneData = xi.fate.zones[zoneID]
    if not zoneData then return end
    local areaID = triggerArea:getTriggerAreaID()
    for _, eventDef in ipairs(zoneData.events) do
        if eventDef.triggerAreaID == areaID then
            xi.fate.removeSync(player)
            return
        end
    end
end

xi.fate.isInArea = function(player, zoneID, eventIdx)
    local def = xi.fate.getEventDef(zoneID, eventIdx)
    if not def then return false end
    local dx = player:getXPos() - def.area[1]
    local dz = player:getZPos() - def.area[3]
    return (dx * dx + dz * dz) <= (def.area[4] * def.area[4])
end

-- Broadcast msg only to players involved in this FATE: anyone standing inside
-- the FATE's area radius, plus any registered participant wherever they are.
-- Use this instead of a zone:getPlayers() loop for messages that only concern
-- the fight itself (e.g. defense-target status), not the whole zone.
--
-- Defend/supply FATEs are the exception: their mobs path across a large swath of
-- the zone, so their area check would catch players doing an unrelated nearby
-- FATE. Those go to registered sign-ups only.
xi.fate.messageArea = function(zone, zoneID, eventIdx, msg)
    local def            = xi.fate.getEventDef(zoneID, eventIdx)
    local registeredOnly = def and def.objective and def.objective.type == "defend"

    for _, player in pairs(zone:getPlayers()) do
        if player:getCharVar(regKey(zoneID, eventIdx)) == 1
            or (not registeredOnly and xi.fate.isInArea(player, zoneID, eventIdx))
        then
            player:printToPlayer(msg, xi.msg.channel.SYSTEM_3)
        end
    end
end

-----------------------------------
-- Addon user registry
-----------------------------------
xi.fate.registerAddonUser = function(player)
    xi.fate.addonUsers[player:getID()] = true
    xi.fate.sendAddonSync(player, player:getZoneID())
end

xi.fate.unregisterAddonUser = function(playerID)
    xi.fate.addonUsers[playerID] = nil
end

-- Sends FSYNC|eventIdx to every registered addon user currently in zoneID.
xi.fate.broadcastEventSync = function(zoneID, eventIdx)
    for charID in pairs(xi.fate.addonUsers) do
        local target = GetPlayerByID(charID)
        if target and target:getZoneID() == zoneID then
            xi.fate.sendEventSync(target, zoneID, eventIdx)
        end
    end
end

-----------------------------------
-- Addon sync (FATETracker Ashita4 addon)
-- Sends a machine-readable FSYNC| line to the player via SYSTEM_3.
-- The addon intercepts and blocks these before they reach the chat window.
-- Wire format: FSYNC|zoneID|eventIdx|state|remaining|kills|target|registered|band
-----------------------------------
local function buildFSYNCMsg(player, zoneID, eventIdx)
    local def   = xi.fate.getEventDef(zoneID, eventIdx)
    if not def then return nil end
    local state = GetServerVariable(stateKey(zoneID, eventIdx))
    local kills = GetVolatileServerVariable(killKey(zoneID, eventIdx))
    local target = def.objective and def.objective.count or 0
    local reg    = player:getCharVar(regKey(zoneID, eventIdx))
    local band   = player:getCharVar(bandKey(zoneID, eventIdx))
    local remaining = 0
    if state == STATE_ACTIVE then
        remaining = xi.fate.getRemaining(zoneID, eventIdx)
    elseif state == STATE_COOLDOWN then
        remaining = math.max(0, GetServerVariable(cooldownKey(zoneID, eventIdx)) - GetSystemTime())
    end
    return string.format('FSYNC|%d|%d|%d|%d|%d|%d|%d|%d',
        zoneID, eventIdx, state, remaining, kills, target, reg, band)
end

xi.fate.sendEventSync = function(player, zoneID, eventIdx)
    local msg = buildFSYNCMsg(player, zoneID, eventIdx)
    if msg then
        player:printToPlayer(msg, xi.msg.channel.SYSTEM_3)
    end
end

xi.fate.sendAddonSync = function(player, zoneID)
    local zoneData = xi.fate.zones[zoneID]
    if not zoneData then return end
    for eventIdx = 1, #zoneData.events do
        xi.fate.sendEventSync(player, zoneID, eventIdx)
    end
end

-- Sends FDEFZ + one FDEF per event to a single player.
-- Wire formats:
--   FDEFZ|zoneID|zoneName
--   FDEF|zoneID|eventIdx|level|chainOnly|entryX|entryY|entryZ|name
xi.fate.sendAddonDef = function(player, zoneID)
    local zoneData = xi.fate.zones[zoneID]
    if not zoneData then return end
    player:printToPlayer(string.format('FDEFZ|%d|%s', zoneID, zoneData.zoneName), xi.msg.channel.SYSTEM_3)
    for eventIdx, def in ipairs(zoneData.events) do
        player:printToPlayer(string.format('FDEF|%d|%d|%d|%d|%.3f|%.3f|%.3f|%s',
            zoneID, eventIdx, def.level, def.chainOnly and 1 or 0,
            def.entryPos[1], def.entryPos[2], def.entryPos[3], def.name),
            xi.msg.channel.SYSTEM_3)
    end
end

-----------------------------------
-- Notification
-----------------------------------
xi.fate.notify = function(zone, eventDef, zoneID, eventIdx)
    local n         = xi.fate.getScaleN(zoneID, eventIdx)
    local scaleStr  = n > 1 and string.format(" [%dp scale]", n) or ""
    local stars   = eventDef.superboss and 5 or ((eventDef.isBoss or eventDef.bossStars) and (eventDef.bossStars or 1) or 0)
    local bossStr = stars > 0 and (string.rep(string.char(0x81, 0x9A), stars) .. " ") or ""
    local posStr = eventDef.mapPos and string.format(" at (%s)", eventDef.mapPos) or ""
    local msg = string.format("[FATE] %s%s (Lv%d)%s has begun! Approach the marker%s to participate.", bossStr, eventDef.name, eventDef.level, scaleStr, posStr)
    for _, player in pairs(zone:getPlayers()) do
        player:printToPlayer(msg, xi.msg.channel.SYSTEM_3)
    end
    SetVolatileServerVariable(string.format("[FATE][%d][%d]Notify", zoneID, eventIdx), GetSystemTime())
end

-----------------------------------
-- Mob entity name helper
-----------------------------------
local function mobEntityName(eventID, groupIdx, mobIdx)
    return string.format("FATE_%s_%d_%d", eventID, groupIdx, mobIdx)
end

-----------------------------------
-- Mob management
-----------------------------------
xi.fate.spawnMobs = function(zoneID, eventIdx)
    local mobs = xi.fate.mobEntities[zoneID] and xi.fate.mobEntities[zoneID][eventIdx]
    if not mobs then return end
    local def = xi.fate.getEventDef(zoneID, eventIdx)
    if not def then return end
    local n      = xi.fate.getScaleN(zoneID, eventIdx)
    local hpPct  = 100 + (n - 1) * 50
    local dmgPct = 100 + (n - 1) * 15

    -- Star-based HP is applied to the boss's max HP directly (see getBossMaxHP), so only
    -- damage scales through here.
    -- (bossStars also works on a non-isBoss event, e.g. a chain link that spawns a starred boss.)
    if def.isBoss or def.bossStars then
        local stars = def.bossStars or 1
        if stars == 2 then
            dmgPct = math.floor(dmgPct * 1.9)
        elseif stars >= 3 then
            dmgPct = math.floor(dmgPct * 2.5)
        end
    end

    if def.dynamicDifficulty then
        local tier = GetServerVariable(dynDiffKey(zoneID, eventIdx))
        if tier > 0 then
            hpPct  = math.min(hpPct  + tier * 20, 400)
            dmgPct = math.min(dmgPct + tier * 15, 300)
        end
    end

    -- Re-randomize shared spawn point assignments each activation so mob placement
    -- varies between runs of the same event.
    if def.sharedSpawnPoints and #def.sharedSpawnPoints > 0 then
        local pool = {}
        for _, pt in ipairs(def.sharedSpawnPoints) do
            pool[#pool + 1] = pt
        end
        for j = #pool, 2, -1 do
            local k = math.random(j)
            pool[j], pool[k] = pool[k], pool[j]
        end
        for mobIdx, entry in ipairs(mobs) do
            entry.spawnPt = pool[((mobIdx - 1) % #pool) + 1]
        end
    end

    for _, entry in ipairs(mobs) do
        xi.fate.spawnMobEntry(entry, hpPct, dmgPct, eventIdx, zoneID, def)
    end
end

-- Base (1-star, 1-player) boss HP for a FATE level, from settings.BOSS_HP_BY_LEVEL.
xi.fate.getBossBaseHP = function(level)
    local anchors = xi.fate.settings.BOSS_HP_BY_LEVEL
    local first   = anchors[1]
    local last    = anchors[#anchors]
    if level <= first[1] then return first[2] end
    if level >= last[1]  then return last[2]  end
    for i = 2, #anchors do
        local lo, hi = anchors[i - 1], anchors[i]
        if level <= hi[1] then
            return lo[2] + (hi[2] - lo[2]) * (level - lo[1]) / (hi[1] - lo[1])
        end
    end
    return last[2]
end

-- Max HP for a boss entry, or nil for non-boss entries (which keep the native mob HP).
-- HP comes from the FATE's level and star rating, never from the cloned base mob.
-- entry.targetHP, if set, replaces the level table as the 1-star/1-player baseline
-- (superbosses use this; stars don't apply to them). hpPct carries player-count and
-- dynamic-difficulty scaling.
xi.fate.getBossMaxHP = function(entry, def, hpPct)
    if not entry.isBoss then return nil end

    local base     = entry.targetHP or xi.fate.getBossBaseHP(def.level)
    local starMult = 1
    if not def.superboss then
        local mults = xi.fate.settings.BOSS_STAR_HP_MULT
        starMult = mults[math.min(def.bossStars or 1, #mults)] or 1
    end

    return math.max(1, math.floor(base * starMult * hpPct / 100))
end

-- Re-applies a boss entry's level/star-based max HP. Needed after every spawn()/setMobLevel(),
-- which recompute max HP from the base mob's job and level.
xi.fate.applyBossHP = function(mob, entry)
    if entry and entry.bossMaxHP then
        mob:setMaxHP(entry.bossMaxHP)
    end
end

xi.fate.findMobEntry = function(mob, zoneID, eventIdx)
    local entries = xi.fate.mobEntities[zoneID] and xi.fate.mobEntities[zoneID][eventIdx]
    for _, entry in ipairs(entries or {}) do
        if entry.entity:getID() == mob:getID() then return entry end
    end
    return nil
end

-- Spawn a single mob entry with the given scaling percentages.
-- Shared by spawnMobs (regular FATEs) and spawnWave (superboss waves).
xi.fate.spawnMobEntry = function(entry, hpPct, dmgPct, eventIdx, zoneID, def)
    local mob = entry.entity
    if not mob or mob:isSpawned() then return end

    -- targetHP/targetDmg express desired stats at 1-player 1-star baseline;
    -- hpPct/dmgPct (which already fold in star multipliers and player count)
    -- are applied on top so scaling behaves identically to the multiplier path.
    local hpScale, dmgScale
    if entry.targetHP and entry.nativeHP and entry.nativeHP > 0 then
        hpScale = math.max(1, math.floor(entry.targetHP * hpPct / entry.nativeHP))
    else
        hpScale = hpPct * (entry.hpMultiplier or 1)
    end
    if entry.targetDmg then
        dmgScale = math.max(1, math.floor(entry.targetDmg * dmgPct / 100))
    else
        dmgScale = dmgPct * (entry.dmgMultiplier or 1)
    end

    mob:setMobMod(xi.mobMod.HP_SCALE,               hpScale)
    mob:setMobMod(xi.mobMod.BASE_DAMAGE_MULTIPLIER, dmgScale)
    mob:setSpawn(entry.spawnPt[1], entry.spawnPt[2], entry.spawnPt[3], entry.spawnPt[4] or 0)
    mob:setDropID(0)
    -- DisallowRespawn(id, false) sets m_AllowRespawn = true (the parameter is
    -- inverted from what it looks like) - that opts this mob into the engine's
    -- OWN native respawn-after-death handling (CDespawnState registers it with
    -- the zone's spawnHandler whenever m_AllowRespawn is true), racing against
    -- and bypassing every bit of FATE's own respawn logic below: it ignores
    -- xi.fate.isActive entirely (mobs kept coming back after the FATE ended)
    -- and its native respawn resets state without restoring fateEventIdx/
    -- fateZoneID, so kills off a natively-respawned mob never reach onKill.
    -- FATE mobs must stay on m_AllowRespawn = false for their entire lifetime
    -- (set once in initFATEEvent) - never call DisallowRespawn(id, false) here.
    mob:spawn()
    mob:setLocalVar("fateEventIdx", eventIdx)
    mob:setLocalVar("fateZoneID",   zoneID)
    mob:setMobLevel(def.level)
    entry.bossMaxHP = xi.fate.getBossMaxHP(entry, def, hpPct)
    xi.fate.applyBossHP(mob, entry)
    mob:setLocalVar("NO_CASKET", 1)
    mob:setCallForHelpBlocked(true)
    mob:setHP(mob:getMaxHP())
    mob:updateHealth()

    if entry.isBoss and def.superboss then
        mob:setLocalVar("sbIsBoss", 1)
        mob:setLocalVar("sbPhase", 0)
    end
end

-- Spawn all mob entries belonging to a specific wave index.
-- Called by activate() for wave 1 and by checkWaveCleared() for subsequent waves.
xi.fate.spawnWave = function(zoneID, eventIdx, waveIdx)
    local entries = xi.fate.mobEntities[zoneID] and xi.fate.mobEntities[zoneID][eventIdx]
    local def     = xi.fate.getEventDef(zoneID, eventIdx)
    if not entries or not def then return end

    SetVolatileServerVariable(sbWaveKey(zoneID, eventIdx), waveIdx)

    local waves = def.waves
    if waves and waves[waveIdx] and waves[waveIdx].announcement then
        local zone = GetZone(zoneID)
        if zone then
            local msg = "[FATE] " .. waves[waveIdx].announcement
            if def.superboss then
                -- Superbosses are big zone events: wave flavour stays zone-wide.
                for _, p in pairs(zone:getPlayers()) do
                    p:printToPlayer(msg, xi.msg.channel.SYSTEM_3)
                end
            else
                xi.fate.messageArea(zone, zoneID, eventIdx, msg)
            end
        end
    end

    local n      = xi.fate.getScaleN(zoneID, eventIdx)
    local hpPct  = 100 + (n - 1) * 50
    local dmgPct = 100 + (n - 1) * 15

    for _, entry in ipairs(entries) do
        if entry.waveIdx == waveIdx then
            xi.fate.spawnMobEntry(entry, hpPct, dmgPct, eventIdx, zoneID, def)
        end
    end

    -- For defend FATEs, path each newly spawned mob to its nearest alive target.
    if def.objective and def.objective.type == "defend" then
        local dTargets = xi.fate.defenseTargetNPCs[zoneID] and xi.fate.defenseTargetNPCs[zoneID][eventIdx]
        if dTargets then
            for _, entry in ipairs(entries) do
                if entry.waveIdx == waveIdx then
                    entry.entity:timer(200, function(mob)
                        if not mob:isSpawned() then return end
                        local nearest, nearestDistSq = nil, math.huge
                        for _, t in ipairs(dTargets) do
                            if t:getLocalVar("defHP") > 0 then
                                local dx = mob:getXPos() - t:getXPos()
                                local dz = mob:getZPos() - t:getZPos()
                                local d  = dx * dx + dz * dz
                                if d < nearestDistSq then
                                    nearestDistSq = d
                                    nearest = t
                                end
                            end
                        end
                        if nearest then
                            mob:pathTo(nearest:getXPos(), nearest:getYPos(), nearest:getZPos())
                        end
                    end)
                end
            end
        end
    end
end

-- Called when all non-boss mobs of waveIdx are dead; advances to the next wave.
xi.fate.checkWaveCleared = function(zoneID, eventIdx, waveIdx)
    if not waveIdx then return end
    local entries = xi.fate.mobEntities[zoneID] and xi.fate.mobEntities[zoneID][eventIdx]
    if not entries then return end
    for _, entry in ipairs(entries) do
        if entry.waveIdx == waveIdx and not entry.isBoss and entry.entity:isSpawned() then
            return  -- wave still has live mobs
        end
    end
    local def = xi.fate.getEventDef(zoneID, eventIdx)
    if def and def.waves and waveIdx < #def.waves then
        xi.fate.spawnWave(zoneID, eventIdx, waveIdx + 1)
    end
end


xi.fate.sweepMobs = function(zoneID, eventIdx)
    local mobs = xi.fate.mobEntities[zoneID] and xi.fate.mobEntities[zoneID][eventIdx]
    if not mobs then return end
    for _, entry in ipairs(mobs) do
        local mob = entry.entity
        if mob and mob:isSpawned() then
            DisallowRespawn(mob:getID(), true)
            DespawnMob(mob:getID())
        end
    end
end

xi.fate.leashMobs = function(zoneID)
    local zoneData = xi.fate.zones[zoneID]
    if not zoneData then return end

    for eventIdx, def in ipairs(zoneData.events) do
        if not xi.fate.isActive(zoneID, eventIdx) then goto continue end

        local mobs = xi.fate.mobEntities[zoneID] and xi.fate.mobEntities[zoneID][eventIdx]
        if not mobs then goto continue end

        local area = def.area
        local r2   = area[4] * area[4]

        for _, entry in ipairs(mobs) do
            local mob = entry.entity
            if mob and mob:isSpawned() then
                local dx = mob:getXPos() - area[1]
                local dz = mob:getZPos() - area[3]
                local outOfLeash = (dx * dx + dz * dz) > r2

                if outOfLeash then
                    local sp = entry.spawnPt
                    DisallowRespawn(mob:getID(), true)
                    DespawnMob(mob:getID())
                    mob:setSpawn(sp[1], sp[2], sp[3], sp[4] or 0)
                    mob:timer(3000, function(m)
                        local zID = m:getLocalVar("fateZoneID")
                        local i   = m:getLocalVar("fateEventIdx")
                        if not xi.fate.isActive(zID, i) then return end
                        -- Not DisallowRespawn(id, false) - see spawnMobEntry's comment.
                        -- That sets m_AllowRespawn = true and hands this mob to the
                        -- engine's native respawn handler instead of keeping it under
                        -- FATE control.
                        m:spawn()
                        xi.fate.applyBossHP(m, xi.fate.findMobEntry(m, zID, i))
                        m:setHP(m:getMaxHP())
                        m:updateHealth()
                    end)
                end
            end
        end

        ::continue::
    end
end

-- Actually applies a quickRespawn - factored out so the timer below can
-- retry it once without duplicating the whole respawn body.
xi.fate.finishQuickRespawn = function(m)
    local zID = m:getLocalVar("fateZoneID")
    local i   = m:getLocalVar("fateEventIdx")
    if not xi.fate.isActive(zID, i) then return end
    local def = xi.fate.getEventDef(zID, i)
    m:spawn()
    m:setLocalVar("fateEventIdx", i)
    m:setLocalVar("fateZoneID",   zID)
    m:setDropID(0)
    m:setLocalVar("NO_CASKET", 1)
    m:setCallForHelpBlocked(true)
    -- Do NOT call DisallowRespawn(id, false) here - see the comment in
    -- spawnMobEntry. It sets m_AllowRespawn = true, opting this mob into the
    -- engine's native respawn-after-death handling, which ignores
    -- xi.fate.isActive and doesn't restore fateEventIdx/fateZoneID - exactly
    -- what caused mobs to keep respawning after the FATE ended and stop
    -- crediting kills. FATE mobs must stay on m_AllowRespawn = false always.
    if def then m:setMobLevel(def.level) end
    xi.fate.applyBossHP(m, xi.fate.findMobEntry(m, zID, i))
    m:setHP(m:getMaxHP())
    m:updateHealth()
end

-- Quickly respawn a mob at a random spawn point in its event pool.
-- Used for non-counting kills so the FATE pool stays full for registered players.
xi.fate.quickRespawn = function(mob, zoneID, eventIdx)
    local entries = xi.fate.mobEntities[zoneID] and xi.fate.mobEntities[zoneID][eventIdx]
    if entries and #entries > 0 then
        local pt = entries[math.random(#entries)].spawnPt
        mob:setSpawn(pt[1], pt[2], pt[3], pt[4] or 0)
    end
    mob:timer(20000, function(m)
        if not xi.fate.isActive(m:getLocalVar("fateZoneID"), m:getLocalVar("fateEventIdx")) then return end

        -- The engine occasionally still reports the mob as spawned this soon
        -- after death (its corpse/despawn transition hasn't finished) - spawn()
        -- silently no-ops when that happens ("SpawnMob: ... is already
        -- spawned" in the map log), which used to mean the mob just never
        -- came back and the FATE permanently ran short of live targets. One
        -- short retry covers that race instead of losing the mob for good.
        if m:isSpawned() then
            m:timer(5000, function(m2) xi.fate.finishQuickRespawn(m2) end)
            return
        end

        xi.fate.finishQuickRespawn(m)
    end)
end

xi.fate.onKill = function(mob, player, zoneID, eventIdx)
    if not xi.fate.isActive(zoneID, eventIdx) then return end

    local def = xi.fate.getEventDef(zoneID, eventIdx)
    if not def then return end

    -- EXP is credited by the engine before onMobDeath fires, so check here
    -- for any participant who just levelled up over the FATE cap and lock them.
    local fateLevel = def.level
    if fateLevel > 0 then
        local pool = xi.fate.participants[zoneID] and xi.fate.participants[zoneID][eventIdx]
        for playerID in pairs(pool or {}) do
            if PlayerHasValidSession(playerID) then
                local p = GetPlayerByID(playerID)
                if p and p:getMainLvl() >= fateLevel and not p:hasStatusEffect(xi.effect.LEVEL_RESTRICTION) then
                    local trusts = snapshotTrusts(p)
                    local gained = p:addStatusEffect(xi.effect.LEVEL_RESTRICTION, { power = fateLevel, origin = p })
                    if gained then
                        restoreTrusts(p, trusts)
                    end
                    p:printToPlayer(
                        string.format("[FATE] Your level has been restricted to %d for this FATE.", fateLevel),
                        xi.msg.channel.SYSTEM_3
                    )
                end
            end
        end
    end

    local kills = GetVolatileServerVariable(killKey(zoneID, eventIdx)) + 1
    SetVolatileServerVariable(killKey(zoneID, eventIdx), kills)

    xi.fate.addScore(player, zoneID, eventIdx, "ws", SCORE_KILL)

    local target = def.objective.count
    xi.fate.broadcastEventSync(zoneID, eventIdx)
    local zone   = GetZone(zoneID)
    if zone then
        local prev = kills - 1
        for _, pct in ipairs({ 25, 50, 75 }) do
            local threshold = math.max(1, math.floor(target * pct / 100))
            if prev < threshold and kills >= threshold then
                xi.fate.messageArea(zone, zoneID, eventIdx,
                    string.format("[FATE] %s - %d%% complete! (%d/%d)", def.name, pct, kills, target))
                break
            end
        end
    end

    -- Collect FATEs run for their full duration regardless of mob kills.
    local objType = def.objective and def.objective.type or "kill"
    if kills >= target and objType ~= "collect" then
        xi.fate.resolve(zoneID, eventIdx, true)
    end
end

-----------------------------------
-- Collection FATE handler
-----------------------------------
xi.fate.onCollect = function(player, npc, zoneID, eventIdx)
    if not xi.fate.isActive(zoneID, eventIdx) then return end
    if npc:getLocalVar("fateCollected") == 1 then return end

    local def = xi.fate.getEventDef(zoneID, eventIdx)
    if not def then return end

    -- Auto-register on first interaction (collect FATEs are open-world).
    if player:getCharVar(regKey(zoneID, eventIdx)) ~= 1 then
        xi.fate.register(player, zoneID, eventIdx)
    end

    -- Mark this point as taken; it will respawn after 15 seconds.
    npc:setLocalVar("fateCollected", 1)
    npc:setStatus(xi.status.DISAPPEAR)

    -- Give the collection item directly to the player.
    if def.collectItem then
        if player:getFreeSlotsCount() > 0 then
            npcUtil.giveItem(player, def.collectItem)
        else
            player:printToPlayer("[FATE] Your inventory is full - collection item lost!", xi.msg.channel.SYSTEM_3)
        end
    end

    -- Track each player's personal collection count (determines their tier at resolution).
    player:incrementCharVar(collectCountKey(zoneID, eventIdx), 1)
    local personal = player:getCharVar(collectCountKey(zoneID, eventIdx))

    xi.fate.addScore(player, zoneID, eventIdx, "ws", SCORE_KILL)
    xi.fate.broadcastEventSync(zoneID, eventIdx)

    -- Show this player their personal progress and current tier standing.
    local tiers = def.collectTiers or { gold = 10, silver = 5, bronze = 1 }
    local tier
    if     personal >= tiers.gold   then tier = "Gold"
    elseif personal >= tiers.silver then tier = "Silver"
    elseif personal >= tiers.bronze then tier = "Bronze"
    end
    if tier then
        player:printToPlayer(
            string.format("[FATE] %s recovered - %d collected. Tier: %s!", def.collectName or "Item", personal, tier),
            xi.msg.channel.SYSTEM_3)
    else
        player:printToPlayer(
            string.format("[FATE] %s recovered - %d collected. Reach %d for Bronze.",
                def.collectName or "Item", personal, tiers.bronze),
            xi.msg.channel.SYSTEM_3)
    end

    -- Respawn this collection point after 15 seconds (if FATE still active).
    npc:timer(15000, function(n)
        local zID = n:getLocalVar("fateZoneID")
        local i   = n:getLocalVar("fateEventIdx")
        if xi.fate.isActive(zID, i) then
            n:setLocalVar("fateCollected", 0)
            n:setStatus(xi.status.NORMAL)
        end
    end)
end

-----------------------------------
-- Loot chest
-----------------------------------
xi.fate.openChest = function(player, npc)
    local zoneID   = player:getZoneID()
    local eventIdx = npc:getLocalVar("fateEventIdx")

    if npc:getLocalVar("fateActive") ~= 1 then
        player:printToPlayer("There is nothing here for you.", xi.msg.channel.SYSTEM_3)
        return
    end

    if player:getCharVar(regKey(zoneID, eventIdx)) == 0 then
        player:printToPlayer("You did not participate in this FATE.", xi.msg.channel.SYSTEM_3)
        return
    end

    if player:getCharVar(lootedKey(zoneID, eventIdx)) == 1 then
        player:printToPlayer("You have already claimed your reward.", xi.msg.channel.SYSTEM_3)
        return
    end

    local def = xi.fate.getEventDef(zoneID, eventIdx)
    if not def then return end

    -- Superboss personal kill cooldown: participation and EXP are still awarded but loot is gated.
    if def.superboss and def.killCooldown then
        local lastKill = player:getCharVar(sbPersonalCoolKey(def.id))
        if lastKill > 0 and GetSystemTime() - lastKill < def.killCooldown then
            local days = math.ceil((def.killCooldown - (GetSystemTime() - lastKill)) / 86400)
            player:printToPlayer(string.format("[FATE] You may not claim spoils from %s again for %d day(s).", def.name, days), xi.msg.channel.SYSTEM_3)
            return
        end
    end

    npc:setAnimation(xi.animation.OPEN_DOOR)

    -- Items are rolled exactly once on first open and stored in char vars.
    -- Re-opens after a full inventory resume from the next pending slot.
    local stored = player:getCharVar(lootCountKey(zoneID, eventIdx))
    if stored == 0 then
        local band    = player:getCharVar(bandKey(zoneID, eventIdx))
        local victory = npc:getLocalVar("fateVictory") == 1
        local rolled  = {}

        if def.loot then
            local pools = victory and def.loot.victory or def.loot.fail
            if pools then
                for _, itemID in ipairs(pools.guaranteed or {}) do
                    if itemID and itemID ~= 0 then
                        table.insert(rolled, itemID)
                    end
                end
                local mults     = xi.mimic.bonus.getMultipliers()
                local dropBase  = math.floor(mults.drop)
                local dropFrac  = mults.drop - dropBase
                local function rollInto(pool)
                    for _, entry in ipairs(pool) do
                        if entry[1] and entry[1] ~= 0 then
                            local passes = dropBase + (math.random() < dropFrac and 1 or 0)
                            for _ = 1, passes do
                                if math.random(1, 1000) <= entry[2] then
                                    table.insert(rolled, entry[1])
                                end
                            end
                        end
                    end
                end
                if band >= 1 then rollInto(pools.bronze or {}) end
                if band >= 2 then rollInto(pools.silver or {}) end
                if band >= 3 then rollInto(pools.gold   or {}) end

                -- Merge regional loot on top of per-event loot - boss FATEs only,
                -- and at most one item total regardless of band or drop-rate
                -- bonuses (regional items are rare/very rare/extremely rare by
                -- design, not a second independent loot table to roll repeatedly).
                if victory and band >= 1 and def.isBoss then
                    local zoneData = xi.fate.zones[zoneID]
                    local regionPool = zoneData and zoneData.region and xi.fate.regions and xi.fate.regions[zoneData.region]
                    if regionPool and regionPool.loot and regionPool.loot.victory then
                        local rp = regionPool.loot.victory
                        local candidates = {}
                        local function addCandidates(pool)
                            for _, entry in ipairs(pool or {}) do
                                if entry[1] and entry[1] ~= 0 then
                                    table.insert(candidates, entry)
                                end
                            end
                        end
                        if band >= 1 then addCandidates(rp.bronze) end
                        if band >= 2 then addCandidates(rp.silver) end
                        if band >= 3 then addCandidates(rp.gold)   end

                        local totalWeight = 0
                        for _, entry in ipairs(candidates) do
                            totalWeight = totalWeight + entry[2]
                        end
                        if totalWeight > 0 then
                            -- Single roll out of 1000 (same scale as every other
                            -- loot table) - the unused remainder is an implicit
                            -- "no regional item this time" outcome.
                            local roll = math.random(1, 1000)
                            if roll <= totalWeight then
                                local cumulative = 0
                                for _, entry in ipairs(candidates) do
                                    cumulative = cumulative + entry[2]
                                    if roll <= cumulative then
                                        table.insert(rolled, entry[1])
                                        break
                                    end
                                end
                            end
                        end
                    end
                end

                if #rolled == 0 then
                    local fallback
                    if     band >= 3 and pools.gold   and #pools.gold   > 0 then fallback = pools.gold
                    elseif band >= 2 and pools.silver and #pools.silver > 0 then fallback = pools.silver
                    elseif                pools.bronze and #pools.bronze > 0 then fallback = pools.bronze
                    end
                    if fallback then
                        local entry = fallback[math.random(#fallback)]
                        if entry[1] and entry[1] ~= 0 then
                            table.insert(rolled, entry[1])
                        end
                    end
                end
            end
        end

        if #rolled == 0 then
            player:setCharVar(lootedKey(zoneID, eventIdx), 1)
            player:printToPlayer("This chest is empty. Better luck next time!", xi.msg.channel.SYSTEM_3)
            return
        end

        stored = math.min(#rolled, MAX_LOOT_SLOTS)
        for s = 1, stored do
            player:setCharVar(lootSlotKey(zoneID, eventIdx, s), rolled[s])
        end
        player:setCharVar(lootCountKey(zoneID, eventIdx), stored)
        player:setCharVar(lootIdxKey(zoneID, eventIdx),   1)
    end

    local nextSlot = math.max(1, player:getCharVar(lootIdxKey(zoneID, eventIdx)))
    for s = nextSlot, stored do
        local itemID = player:getCharVar(lootSlotKey(zoneID, eventIdx, s))
        if itemID ~= 0 then
            -- Silent give + msg 98 (0x0029, param=item, value=qty) instead of the zone
            -- ITEM_OBTAINED text (0x002A, per-zone ID) so XIUI's item toast picks it up.
            if npcUtil.giveItem(player, itemID, { silent = true }) then
                player:messageBasic(xi.msg.basic.ITEM_YOU_OBTAIN_FROM, itemID, 1, npc)
            else
                local ID = zones[player:getZoneID()]
                if ID and ID.text.ITEM_CANNOT_BE_OBTAINED then
                    player:messageSpecial(ID.text.ITEM_CANNOT_BE_OBTAINED, itemID)
                end
                return
            end
        end
        player:setCharVar(lootIdxKey(zoneID, eventIdx), s + 1)
    end

    player:setCharVar(lootedKey(zoneID, eventIdx), 1)
    if def.superboss and def.killCooldown then
        player:setCharVar(sbPersonalCoolKey(def.id), GetSystemTime())
    end
end

xi.fate.spawnChest = function(zone, eventDef, zoneID, eventIdx, victory)
    local chest = xi.fate.chestNPCs[zoneID] and xi.fate.chestNPCs[zoneID][eventIdx]
    if not chest then return end

    chest:setLocalVar("fateEventIdx", eventIdx)
    chest:setLocalVar("fateActive",   1)
    chest:setLocalVar("fateVictory",  victory and 1 or 0)
    chest:setPos(eventDef.entryPos[1], eventDef.entryPos[2], eventDef.entryPos[3], 0)
    chest:setStatus(xi.status.NORMAL)

    chest:timer(xi.fate.settings.CHEST_DURATION * 1000, function(c)
        c:setLocalVar("fateActive", 0)
        c:setStatus(xi.status.DISAPPEAR)
    end)
end

-----------------------------------
-- Resolution
-----------------------------------
local function assignBandsAndRewards(zoneID, eventIdx, eventDef, victory)
    if not eventDef.rewards then return end
    local pools = victory and eventDef.rewards.victory or eventDef.rewards.fail
    if not pools then return end

    local pool = xi.fate.participants[zoneID] and xi.fate.participants[zoneID][eventIdx]
    for playerID in pairs(pool or {}) do
        if PlayerHasValidSession(playerID) then
            local player = GetPlayerByID(playerID)
            if player then
                local band
                local score = 0
                if eventDef.objective and eventDef.objective.type == "collect" then
                    -- Collect FATEs: band is determined by each player's personal item count.
                    local count  = player:getCharVar(collectCountKey(zoneID, eventIdx))
                    local tiers  = eventDef.collectTiers or { gold = 10, silver = 5, bronze = 1 }
                    if     count >= tiers.gold   then band = 3
                    elseif count >= tiers.silver then band = 2
                    elseif count >= tiers.bronze then band = 1
                    else                              band = 0
                    end
                    score = count
                else
                    score = player:getCharVar(scoreKey(zoneID, eventIdx)) or 0
                    band = xi.fate.calcBand(score)
                end
                player:setCharVar(bandKey(zoneID, eventIdx), band)

                local tierNames = { "Bronze", "Silver", "Gold" }
                if band > 0 then
                    player:printToPlayer(string.format("[FATE] %s - %s tier! (%d pts)", eventDef.name, tierNames[band], score), xi.msg.channel.SYSTEM_3)

                    local exp = 0
                    if     band == 3 and pools.gold   then exp = pools.gold.exp   or 0
                    elseif band == 2 and pools.silver then exp = pools.silver.exp or 0
                    elseif pools.bronze               then exp = pools.bronze.exp or 0
                    end
                    if exp > 0 then
                        local mults    = xi.mimic.bonus.getMultipliers()
                        local momentum = xi.fate.getMomentumBonus(zoneID)
                        player:addExp(math.floor(exp * mults.exp * (1 + momentum)))
                    end
                end

                if victory and band > 0 then
                    player:incrementCharVar(progressKey(zoneID), eventDef.progressVal or 1)

                    -- Persistent band/completion tracking
                    local bandVarNames = { '[FATE]Bronze', '[FATE]Silver', '[FATE]Gold' }
                    player:incrementCharVar(bandVarNames[band], 1)
                    local bestKey = string.format('[FATE][%d]BestBand', zoneID)
                    if band > player:getCharVar(bestKey) then
                        player:setCharVar(bestKey, band)
                    end

                    -- Regional vendor weekly FATE tally.
                    local region = (xi.fate.zones[zoneID] or {}).region
                    if region and xi.fate.vendor and xi.fate.vendor.onFateComplete then
                        xi.fate.vendor.onFateComplete(player, region)
                    end
                end
            end
        end
    end
end

xi.fate.resolve = function(zoneID, eventIdx, victory, silent)
    if not xi.fate.isActive(zoneID, eventIdx) then return end

    local zone = GetZone(zoneID)
    if not zone then return end

    local def = xi.fate.getEventDef(zoneID, eventIdx)
    if not def then return end

    SetServerVariable(stateKey(zoneID, eventIdx),  STATE_COOLDOWN)
    SetServerVariable(victoryKey(zoneID, eventIdx), victory and 1 or 0)

    xi.fate.sweepMobs(zoneID, eventIdx)
    xi.fate.despawnTriggerMob(zoneID, eventIdx)

    local entry = xi.fate.entryNPCs[zoneID] and xi.fate.entryNPCs[zoneID][eventIdx]
    if entry then entry:setStatus(xi.status.DISAPPEAR) end

    if not silent then
        local outcomeMsg = victory and "FATE complete! A chest has appeared." or "FATE failed."
        local resolveMsg = string.format("[FATE] %s - %s", def.name, outcomeMsg)
        if def.superboss then
            -- Superbosses are big zone events: the outcome stays zone-wide.
            for _, player in pairs(zone:getPlayers()) do
                player:printToPlayer(resolveMsg, xi.msg.channel.SYSTEM_3)
            end
        else
            xi.fate.messageArea(zone, zoneID, eventIdx, resolveMsg)
        end
        for _, player in pairs(zone:getPlayers()) do
            if player:getCharVar(regKey(zoneID, eventIdx)) == 1 then
                xi.fate.removeSync(player)
            end
        end
        assignBandsAndRewards(zoneID, eventIdx, def, victory)
        xi.fate.spawnChest(zone, def, zoneID, eventIdx, victory)
    else
        for _, player in pairs(zone:getPlayers()) do
            if player:getCharVar(regKey(zoneID, eventIdx)) == 1 then
                xi.fate.removeSync(player)
            end
        end
    end

    -- Record completion timestamp so superboss prereq checks can verify recency.
    if victory then
        SetServerVariable(sbPrereqKey(def.id), GetSystemTime())
    end

    if def.superboss then
        -- Stamp global kill cooldown so this superboss can't re-trigger for globalCooldown seconds.
        if victory then
            SetServerVariable(sbGlobalCoolKey(def.id), GetSystemTime())
        end
        -- Clear runtime state.
        SetServerVariable(sbEnrageStartKey(zoneID, eventIdx),  0)
        SetServerVariable(sbEnragedKey(zoneID, eventIdx),      0)
        SetVolatileServerVariable(sbRageKey(zoneID, eventIdx), 0)
        SetVolatileServerVariable(sbWaveKey(zoneID, eventIdx), 0)
        -- World-state callbacks.
        if victory and def.onVictory then
            def.onVictory(zoneID)
        elseif not victory and def.onFailure then
            def.onFailure(zoneID)
        end
        -- Participation trophy: every registered player gets this item regardless of score band.
        if def.participationItem then
            local pool = xi.fate.participants[zoneID] and xi.fate.participants[zoneID][eventIdx]
            for playerID in pairs(pool or {}) do
                if PlayerHasValidSession(playerID) then
                    local p = GetPlayerByID(playerID)
                    if p then npcUtil.giveItem(p, def.participationItem) end
                end
            end
        end
    end

    -- Defense FATE: clear wave tracker and hide target NPCs on resolution.
    if def.objective and def.objective.type == "defend" then
        SetVolatileServerVariable(sbWaveKey(zoneID, eventIdx), 0)
        local dTargets = xi.fate.defenseTargetNPCs[zoneID] and xi.fate.defenseTargetNPCs[zoneID][eventIdx]
        if dTargets then
            for _, t in ipairs(dTargets) do
                t:setStatus(xi.status.DISAPPEAR)
            end
        end
    end

    -- Collect FATE: hide any uncollected NPCs and reset their state.
    if def.objective and def.objective.type == "collect" then
        local cnpcs = xi.fate.collectNPCs[zoneID] and xi.fate.collectNPCs[zoneID][eventIdx]
        if cnpcs then
            for _, c in ipairs(cnpcs) do
                c:setStatus(xi.status.DISAPPEAR)
                c:setLocalVar("fateCollected", 0)
            end
        end
    end

    -- Zone momentum: consecutive victories stack an EXP bonus; any failure resets the streak.
    if not def.chainOnly then
        if victory then
            local streak = GetServerVariable(momentumKey(zoneID)) + 1
            SetServerVariable(momentumKey(zoneID), streak)
            local bonus = xi.fate.getMomentumBonus(zoneID)
            if streak == 3 or streak == 5 or streak == 8 then
                local pct = math.floor(bonus * 100)
                xi.fate.messageArea(zone, zoneID, eventIdx,
                    string.format("[FATE] Zone momentum! %d consecutive victories - +%d%% EXP bonus now active.", streak, pct))
            end
        else
            if GetServerVariable(momentumKey(zoneID)) > 0 then
                SetServerVariable(momentumKey(zoneID), 0)
                xi.fate.messageArea(zone, zoneID, eventIdx, "[FATE] Zone momentum lost - win streak broken.")
            end
        end
    end

    -- Dynamic difficulty: fast clears increase the difficulty tier; slow/failed clears reset it.
    if def.dynamicDifficulty then
        if victory then
            local elapsed  = GetSystemTime() - GetServerVariable(startKey(zoneID, eventIdx))
            local halfDur  = math.floor((def.duration or 600) / 2)
            if elapsed < halfDur then
                local tier = GetServerVariable(dynDiffKey(zoneID, eventIdx)) + 1
                SetServerVariable(dynDiffKey(zoneID, eventIdx), tier)
                if tier >= 2 then
                    xi.fate.messageArea(zone, zoneID, eventIdx,
                        string.format("[FATE] The enemy has adapted. Difficulty increases (tier %d).", tier))
                end
            else
                SetServerVariable(dynDiffKey(zoneID, eventIdx), 0)
            end
        else
            SetServerVariable(dynDiffKey(zoneID, eventIdx), 0)
        end
    end

    local zoneData = xi.fate.zones[zoneID]
    local cooldown = def.minCooldown or (zoneData and zoneData.minCooldown) or xi.fate.settings.DEFAULT_COOLDOWN
    SetServerVariable(cooldownKey(zoneID, eventIdx), GetSystemTime() + cooldown)

    -- Persist participant count for next spawn's scaling (victory keeps count, failure resets to 1)
    do
        local pool = xi.fate.participants[zoneID] and xi.fate.participants[zoneID][eventIdx]
        local count = 0
        for _ in pairs(pool or {}) do count = count + 1 end
        SetServerVariable(scaleKey(zoneID, eventIdx), victory and math.max(1, count) or 1)
    end

    xi.fate.participants[zoneID]           = xi.fate.participants[zoneID] or {}
    xi.fate.participants[zoneID][eventIdx] = {}

    -- A kill-triggered event has to be earned again from scratch next time.
    SetServerVariable(triggerKillsKey(zoneID, eventIdx), 0)

    xi.fate.broadcastEventSync(zoneID, eventIdx)

    if victory and def.chainOnWin then
        if entry then
            entry:timer(30000, function(npc)
                local i   = npc:getLocalVar("fateEventIdx")
                local zID = npc:getLocalVar("fateZoneID")
                local chainDef = xi.fate.getEventDef(zID, i)
                if chainDef and chainDef.chainOnWin then
                    xi.fate.activateByID(zID, chainDef.chainOnWin)
                end
            end)
        end
    end
end

-----------------------------------
-- Boss pre-announce (10-min lead-up)
-----------------------------------
xi.fate.preannounce = function(zone, eventDef, zoneID, eventIdx)
    if not xi.fate.settings.ENABLED then return end -- FATEs switched off

    SetServerVariable(stateKey(zoneID, eventIdx), STATE_PENDING)

    local isSuperBoss = eventDef.superboss == true

    -- Pre-announce warnings are always zone-wide, superboss included.
    local function broadcastMsg(msg)
        for _, player in pairs(zone:getPlayers()) do
            player:printToPlayer(msg, xi.msg.channel.SYSTEM_3)
        end
    end

    local warnings = eventDef.bossWarnings or {}
    local msg1 = warnings[1] or (isSuperBoss and "[FATE] ★★★★★ An ancient terror awakens. All adventurers - prepare yourselves." or "[FATE] A powerful creature stirs...")
    broadcastMsg(msg1)


    local entry = xi.fate.entryNPCs[zoneID] and xi.fate.entryNPCs[zoneID][eventIdx]
    if not entry then
        xi.fate.activate(zone, eventDef, zoneID, eventIdx)
        return
    end

    entry:timer(300000, function(e)
        local zID = e:getLocalVar("fateZoneID")
        local i   = e:getLocalVar("fateEventIdx")
        if GetServerVariable(stateKey(zID, i)) ~= STATE_PENDING then return end
        local z   = GetZone(zID)
        local def = xi.fate.getEventDef(zID, i)
        if not z or not def then return end

        local isSuper2 = def.superboss == true
        local function broadcastMsg2(msg)
            for _, player in pairs(z:getPlayers()) do
                player:printToPlayer(msg, xi.msg.channel.SYSTEM_3)
            end
        end

        local w    = def.bossWarnings or {}
        local msg2 = w[2] or (isSuper2 and "[FATE] ★★★★★ The ground trembles. This is your final warning." or "[FATE] The creature draws near...")
        broadcastMsg2(msg2)

        if (def.bossStars or 1) >= 3 or isSuper2 then
            -- 3-star bosses get an extra 5-minute warning step (15-min total lead).
            e:timer(300000, function(e2)
                local zID2 = e2:getLocalVar("fateZoneID")
                local i2   = e2:getLocalVar("fateEventIdx")
                if GetServerVariable(stateKey(zID2, i2)) ~= STATE_PENDING then return end
                local z2   = GetZone(zID2)
                local def2 = xi.fate.getEventDef(zID2, i2)
                if not z2 or not def2 then return end
                local w2      = def2.bossWarnings or {}
                local isSuper3 = def2.superboss == true
                local msg3    = w2[3] or (isSuper3 and "[FATE] ★★★★★ Its arrival is imminent. Rally now." or "[FATE] An overwhelming presence descends upon you...")
                for _, player in pairs(z2:getPlayers()) do
                    player:printToPlayer(msg3, xi.msg.channel.SYSTEM_3)
                end
                e2:timer(300000, function(e3)
                    local zID3 = e3:getLocalVar("fateZoneID")
                    local i3   = e3:getLocalVar("fateEventIdx")
                    if GetServerVariable(stateKey(zID3, i3)) ~= STATE_PENDING then return end
                    local z3   = GetZone(zID3)
                    local def3 = xi.fate.getEventDef(zID3, i3)
                    if not z3 or not def3 then return end
                    xi.fate.activate(z3, def3, zID3, i3)
                end)
            end)
        else
            e:timer(300000, function(e2)
                local zID2 = e2:getLocalVar("fateZoneID")
                local i2   = e2:getLocalVar("fateEventIdx")
                if GetServerVariable(stateKey(zID2, i2)) ~= STATE_PENDING then return end
                local z2   = GetZone(zID2)
                local def2 = xi.fate.getEventDef(zID2, i2)
                if not z2 or not def2 then return end
                xi.fate.activate(z2, def2, zID2, i2)
            end)
        end
    end)
end

-----------------------------------
-- Activation
-----------------------------------
xi.fate.activateByID = function(zoneID, eventID)
    local zoneData = xi.fate.zones[zoneID]
    if not zoneData then return end
    for eventIdx, def in ipairs(zoneData.events) do
        if def.id == eventID then
            local zone = GetZone(zoneID)
            if zone then xi.fate.activate(zone, def, zoneID, eventIdx) end
            return
        end
    end
end

xi.fate.activate = function(zone, eventDef, zoneID, eventIdx)
    if not xi.fate.settings.ENABLED then return end -- FATEs switched off

    ClearCharVarFromAll(regKey(zoneID, eventIdx))
    ClearCharVarFromAll(scoreKey(zoneID, eventIdx))
    ClearCharVarFromAll(bandKey(zoneID, eventIdx))
    ClearCharVarFromAll(lootedKey(zoneID, eventIdx))
    ClearCharVarFromAll(lootCountKey(zoneID, eventIdx))
    ClearCharVarFromAll(lootIdxKey(zoneID, eventIdx))
    ClearCharVarFromAll(collectCountKey(zoneID, eventIdx))
    for s = 1, MAX_LOOT_SLOTS do
        ClearCharVarFromAll(lootSlotKey(zoneID, eventIdx, s))
    end

    xi.fate.participants[zoneID]           = xi.fate.participants[zoneID] or {}
    xi.fate.participants[zoneID][eventIdx] = {}

    SetServerVariable(stateKey(zoneID, eventIdx), STATE_ACTIVE)
    SetServerVariable(startKey(zoneID, eventIdx), GetSystemTime())
    SetVolatileServerVariable(killKey(zoneID, eventIdx), 0)

    if eventDef.superboss then
        -- Reset all superboss runtime state.
        SetServerVariable(sbEnrageStartKey(zoneID, eventIdx),  0)
        SetServerVariable(sbEnragedKey(zoneID, eventIdx),      0)
        SetVolatileServerVariable(sbRageKey(zoneID, eventIdx), 0)
        SetVolatileServerVariable(sbWaveKey(zoneID, eventIdx), 0)
        -- Auto-register every player currently in the zone.
        for _, p in pairs(zone:getPlayers()) do
            xi.fate.register(p, zoneID, eventIdx)
        end
        -- Superboss activation announcement: zone-wide (only onVictory is server-wide).
        if eventDef.worldBroadcast then
            for _, p in pairs(zone:getPlayers()) do
                p:printToPlayer(eventDef.worldBroadcast, xi.msg.channel.SYSTEM_3)
            end
        end
        -- Kick off wave 1 instead of the normal flat spawn.
        xi.fate.spawnWave(zoneID, eventIdx, 1)
    elseif eventDef.objective and eventDef.objective.type == "defend" then
        -- Show and reset defense target NPCs.
        local dTargets = xi.fate.defenseTargetNPCs[zoneID] and xi.fate.defenseTargetNPCs[zoneID][eventIdx]
        if dTargets and eventDef.defenseTargets then
            for tIdx, t in ipairs(dTargets) do
                local tDef  = eventDef.defenseTargets[tIdx]
                local maxHP = tDef and tDef.hp or 100
                t:setLocalVar("defHP",    maxHP)
                t:setLocalVar("defMaxHP", maxHP)
                t:setStatus(xi.status.NORMAL)
            end
        end
        -- Defense FATEs use time-gated waves; spawn wave 1 now and let tickDefenseFATEs handle the rest.
        SetVolatileServerVariable(sbWaveKey(zoneID, eventIdx), 1)
        xi.fate.spawnWave(zoneID, eventIdx, 1)
    elseif eventDef.objective and eventDef.objective.type == "collect" then
        -- Reveal all collection-point NPCs.
        local cnpcs = xi.fate.collectNPCs[zoneID] and xi.fate.collectNPCs[zoneID][eventIdx]
        if cnpcs then
            for _, c in ipairs(cnpcs) do
                c:setLocalVar("fateCollected", 0)
                c:setStatus(xi.status.NORMAL)
            end
        end
        -- Spawn optional atmosphere/guard mobs if defined alongside the collect points.
        if eventDef.mobs then
            xi.fate.spawnMobs(zoneID, eventIdx)
        end
    else
        xi.fate.spawnMobs(zoneID, eventIdx)
    end

    -- While a kill-triggered event in this zone is waiting on its window, this FATE may carry one
    -- of its trigger mobs.
    xi.fate.rollTriggerMob(zone, eventDef, zoneID, eventIdx)

    local entry = xi.fate.entryNPCs[zoneID] and xi.fate.entryNPCs[zoneID][eventIdx]
    if entry then
        entry:setPos(eventDef.entryPos[1], eventDef.entryPos[2], eventDef.entryPos[3], eventDef.entryPos[4] or 0)
        entry:setStatus(xi.status.NORMAL)
        entry:timer(eventDef.duration * 1000, function(npc)
            local i   = npc:getLocalVar("fateEventIdx")
            local zID = npc:getLocalVar("fateZoneID")
            if xi.fate.isActive(zID, i) then
                local d         = xi.fate.getEventDef(zID, i)
                local isCollect = d and d.objective and d.objective.type == "collect"
                xi.fate.resolve(zID, i, isCollect == true)
            end
        end)
    end

    xi.fate.notify(zone, eventDef, zoneID, eventIdx)
    xi.fate.broadcastEventSync(zoneID, eventIdx)
end

-----------------------------------
-- Superboss system
-----------------------------------

-- Broadcast a message to every player currently in any registered FATE zone.
xi.fate.broadcastToFateZones = function(message)
    for zID in pairs(xi.fate.zones) do
        local z = GetZone(zID)
        if z then
            for _, p in pairs(z:getPlayers()) do
                p:printToPlayer(message, xi.msg.channel.SYSTEM_3)
            end
        end
    end
end

-- Auto-register players who zone in while a superboss is active.
xi.fate.superbossCheckZoneIn = function(player, zoneID)
    local zoneData = xi.fate.zones[zoneID]
    if not zoneData then return end
    for eventIdx, def in ipairs(zoneData.events) do
        if def.superboss and xi.fate.isActive(zoneID, eventIdx) then
            xi.fate.register(player, zoneID, eventIdx)
        end
    end
end

-- Returns the eventIdx of any currently active superboss in this zone, or nil.
xi.fate.getActiveSuperbossIdx = function(zoneID)
    local zoneData = xi.fate.zones[zoneID]
    if not zoneData then return nil end
    for eventIdx, def in ipairs(zoneData.events) do
        if def.superboss and xi.fate.isActive(zoneID, eventIdx) then
            return eventIdx
        end
    end
    return nil
end

-- Returns true if the superboss event is eligible to activate (cooldown clear, all prereqs met).
xi.fate.superbossEligible = function(zoneID, eventIdx)
    local def = xi.fate.getEventDef(zoneID, eventIdx)
    if not def or not def.superboss then return false end
    local now = GetSystemTime()
    local lastKill = GetServerVariable(sbGlobalCoolKey(def.id))
    if lastKill > 0 and now - lastKill < (def.globalCooldown or 259200) then return false end
    if def.prereqs then
        local window = def.prereqWindow or 172800
        for _, prereqID in ipairs(def.prereqs) do
            local lastComplete = GetServerVariable(sbPrereqKey(prereqID))
            if lastComplete == 0 or now - lastComplete > window then return false end
        end
    end
    return true
end

-- Rage: increment stack counter and raise the boss's damage multiplier live.
xi.fate.addRage = function(zoneID, eventIdx, amount)
    local def = xi.fate.getEventDef(zoneID, eventIdx)
    if not def or not def.superboss then return end
    local current = GetVolatileServerVariable(sbRageKey(zoneID, eventIdx))
    local new     = math.min(current + (amount or 1), def.rageCap or 60)
    if new == current then return end
    SetVolatileServerVariable(sbRageKey(zoneID, eventIdx), new)
    local entries = xi.fate.mobEntities[zoneID] and xi.fate.mobEntities[zoneID][eventIdx]
    if not entries then return end
    local n      = xi.fate.getScaleN(zoneID, eventIdx)
    local dmgPct = 100 + (n - 1) * 15
    for _, entry in ipairs(entries) do
        if entry.isBoss and entry.entity:isSpawned() then
            local base = entry.targetDmg and math.floor(entry.targetDmg * dmgPct / 100)
                         or dmgPct * (entry.dmgMultiplier or 1)
            local rageBonus = new * (def.ragePerDeath or 3)
            entry.entity:setMobMod(xi.mobMod.BASE_DAMAGE_MULTIPLIER, math.floor(base * (100 + rageBonus) / 100))
        end
    end
    if new % 5 == 0 then
        local zone = GetZone(zoneID)
        if zone then
            local bonus = new * (def.ragePerDeath or 3)
            -- Superboss: zone-wide.
            for _, p in pairs(zone:getPlayers()) do
                p:printToPlayer(string.format("[FATE] %s grows stronger from your losses! (+%d%% damage)", def.name, bonus), xi.msg.channel.SYSTEM_3)
            end
        end
    end
end

-- Called from zone onPlayerDeath; triggers event-level ragePerDeath and per-boss callbacks.
xi.fate.onPlayerDeath = function(player, zoneID)
    local zoneData = xi.fate.zones[zoneID]
    if not zoneData then return end
    for eventIdx, def in ipairs(zoneData.events) do
        if not def.superboss or not xi.fate.isActive(zoneID, eventIdx) then goto sbNextEvt end
        if player:getCharVar(regKey(zoneID, eventIdx)) == 0 then goto sbNextEvt end
        if def.ragePerDeath then xi.fate.addRage(zoneID, eventIdx, 1) end
        local entries = xi.fate.mobEntities[zoneID] and xi.fate.mobEntities[zoneID][eventIdx]
        for _, entry in ipairs(entries or {}) do
            if entry.isBoss and entry.onPlayerDeath then
                entry.onPlayerDeath(player, zoneID, eventIdx)
            end
        end
        ::sbNextEvt::
    end
end

-- Check and fire HP-threshold phases for the superboss. Called from onMobFight.
xi.fate.checkSuperBossPhases = function(mob, zoneID, eventIdx)
    local def = xi.fate.getEventDef(zoneID, eventIdx)
    if not def or not def.phases then return end
    local currentPhase = mob:getLocalVar("sbPhase")
    if currentPhase >= #def.phases then return end
    local maxHP = mob:getMaxHP()
    if maxHP == 0 then return end
    local hpPct = mob:getHP() * 100 / maxHP
    for phaseIdx = currentPhase + 1, #def.phases do
        if hpPct <= def.phases[phaseIdx].hpPct then
            mob:setLocalVar("sbPhase", phaseIdx)
            def.phases[phaseIdx].onTrigger(mob, zoneID, eventIdx)
            break
        end
    end
end

-- Make the boss effectively unkillable and notify the zone.
xi.fate.triggerSuperBossEnrage = function(zoneID, eventIdx)
    local def     = xi.fate.getEventDef(zoneID, eventIdx)
    local entries = xi.fate.mobEntities[zoneID] and xi.fate.mobEntities[zoneID][eventIdx]
    if not def or not entries then return end
    SetServerVariable(sbEnragedKey(zoneID, eventIdx), 1)
    local zone = GetZone(zoneID)
    for _, entry in ipairs(entries) do
        if entry.isBoss and entry.entity:isSpawned() then
            -- Extreme damage so players cannot survive; combined with wipe-reset this keeps fight alive.
            entry.entity:setMobMod(xi.mobMod.BASE_DAMAGE_MULTIPLIER, 99999)
            if def.onEnrage then def.onEnrage(entry.entity, zoneID, eventIdx) end
        end
    end
    if zone then
        -- Superboss: zone-wide.
        for _, p in pairs(zone:getPlayers()) do
            p:printToPlayer(string.format("[FATE] %s - ENRAGE! The beast is beyond stopping!", def.name), xi.msg.channel.SYSTEM_3)
        end
    end
end

-- After an enrage wipe, respawn the boss at full HP with all state reset.
xi.fate.resetSuperBoss = function(zoneID, eventIdx)
    local def     = xi.fate.getEventDef(zoneID, eventIdx)
    local entries = xi.fate.mobEntities[zoneID] and xi.fate.mobEntities[zoneID][eventIdx]
    if not def or not entries then return end
    SetServerVariable(sbEnrageStartKey(zoneID, eventIdx),  0)
    SetServerVariable(sbEnragedKey(zoneID, eventIdx),      0)
    SetVolatileServerVariable(sbRageKey(zoneID, eventIdx), 0)
    -- Despawn all remaining mobs and reschedule the boss wave spawn.
    local bossWave = nil
    for _, entry in ipairs(entries) do
        local mob = entry.entity
        if mob:isSpawned() then
            DisallowRespawn(mob:getID(), true)
            DespawnMob(mob:getID())
        end
        if entry.isBoss then bossWave = entry.waveIdx end
    end
    local zone = GetZone(zoneID)
    if zone then
        -- Superboss: zone-wide.
        for _, p in pairs(zone:getPlayers()) do
            p:printToPlayer("[FATE] The beast loses its prey and resets. The hard cap is still ticking.", xi.msg.channel.SYSTEM_3)
        end
    end
    if bossWave then
        -- Small delay before respawn so players can regroup.
        local entry = xi.fate.entryNPCs[zoneID] and xi.fate.entryNPCs[zoneID][eventIdx]
        local npcRef = entry
        if npcRef then
            npcRef:timer(15000, function(npc)
                local zID = npc:getLocalVar("fateZoneID")
                local i   = npc:getLocalVar("fateEventIdx")
                if xi.fate.isActive(zID, i) then
                    xi.fate.spawnWave(zID, i, bossWave)
                end
            end)
        end
    end
end

-- Per-tick superboss maintenance: enrage check, wipe-reset detection.
xi.fate.superbossTick = function(zone, zoneID)
    local zoneData = xi.fate.zones[zoneID]
    if not zoneData then return end
    for eventIdx, def in ipairs(zoneData.events) do
        if not def.superboss or not xi.fate.isActive(zoneID, eventIdx) then goto sbTick end
        local now         = GetSystemTime()
        local enrageStart = GetServerVariable(sbEnrageStartKey(zoneID, eventIdx))
        if enrageStart == 0 then goto sbTick end  -- nobody has pulled yet
        local enraged = GetServerVariable(sbEnragedKey(zoneID, eventIdx))
        if enraged == 0 then
            if now - enrageStart >= (def.enrageTime or 1800) then
                xi.fate.triggerSuperBossEnrage(zoneID, eventIdx)
            end
        else
            -- Enraged: if boss is spawned but has no enmity, it's a wipe - reset.
            local entries = xi.fate.mobEntities[zoneID] and xi.fate.mobEntities[zoneID][eventIdx]
            for _, entry in ipairs(entries or {}) do
                if entry.isBoss and entry.entity:isSpawned() and not entry.entity:isEngaged() then
                    xi.fate.resetSuperBoss(zoneID, eventIdx)
                    break
                end
            end
        end
        ::sbTick::
    end
end

-- Death handler for mobs belonging to a superboss event.
xi.fate.onSuperBossMobDeath = function(mob, player, optParams, zoneID, eventIdx)
    if not xi.fate.isActive(zoneID, eventIdx) then return end
    local entries = xi.fate.mobEntities[zoneID] and xi.fate.mobEntities[zoneID][eventIdx]
    if not entries then return end
    local thisEntry
    for _, e in ipairs(entries) do
        if e.entity:getID() == mob:getID() then thisEntry = e break end
    end
    if not thisEntry then return end
    local killer = optParams.isKiller and player
    if not killer and optParams.noKiller then killer = xi.fate.findRegisteredPlayer(zoneID, eventIdx) end
    if killer and killer:getCharVar(regKey(zoneID, eventIdx)) > 0 then
        xi.fate.addScore(killer, zoneID, eventIdx, "ws", SCORE_KILL)
    end
    DisallowRespawn(mob:getID(), true)
    if thisEntry.isBoss then
        local killerName = killer and killer:getName() or "Unknown"
        xi.fate.onSuperBossVictory(mob, killerName, zoneID, eventIdx)
    else
        xi.fate.checkWaveCleared(zoneID, eventIdx, thisEntry.waveIdx)
    end
end

-- Snapshot leaderboard data and create tombstone NPC at boss's death position.
xi.fate.onSuperBossVictory = function(mob, killerName, zoneID, eventIdx)
    local def  = xi.fate.getEventDef(zoneID, eventIdx)
    local zone = GetZone(zoneID)
    if not def then return end

    if def.tombstone and zone then
        -- Snapshot participant scores.
        local data = { killedAt = os.time(), killedBy = killerName, participants = {} }
        local pool = xi.fate.participants[zoneID] and xi.fate.participants[zoneID][eventIdx] or {}
        for playerID in pairs(pool) do
            if PlayerHasValidSession(playerID) then
                local p = GetPlayerByID(playerID)
                if p then
                    local score = p:getCharVar(scoreKey(zoneID, eventIdx))
                    local band  = xi.fate.calcBand(score)
                    local tiers = { "Bronze", "Silver", "Gold" }
                    table.insert(data.participants, { name = p:getName(), score = score, tier = band > 0 and tiers[band] or "-", tierNum = band })
                end
            end
        end
        table.sort(data.participants, function(a, b) return a.score > b.score end)
        xi.fate.tombstones[def.id] = data

        local tombNPC = zone:insertDynamicEntity({
            objtype   = xi.objType.NPC,
            name      = "Mark of Battle",
            look      = 1402,
            x = mob:getXPos(), y = mob:getYPos(), z = mob:getZPos(), rotation = 0,
            widescan  = 0,
            onTrigger = function(p, npc)
                local zID2 = npc:getLocalVar("fateZoneID")
                local i2   = npc:getLocalVar("fateEventIdx")
                local d    = xi.fate.getEventDef(zID2, i2)
                if d then xi.fate.displayTombstone(p, d.id) end
            end,
        })
        if tombNPC then
            tombNPC:setLocalVar("fateZoneID",   zoneID)
            tombNPC:setLocalVar("fateEventIdx", eventIdx)
            tombNPC:timer(3600000, function(npc) npc:setStatus(xi.status.DISAPPEAR) end)
        end
    end

    xi.fate.resolve(zoneID, eventIdx, true)
end

-- Display the leaderboard stored for a superboss event to a player.
xi.fate.displayTombstone = function(player, eventID)
    local data = xi.fate.tombstones[eventID]
    if not data then
        player:printToPlayer("The stone is weathered and silent.", xi.msg.channel.SYSTEM_3)
        return
    end
    player:printToPlayer(string.format("Defeated: %s  |  Killing blow: %s", os.date("%Y-%m-%d %H:%M", data.killedAt), data.killedBy), xi.msg.channel.SYSTEM_3)
    player:printToPlayer("─────────────────────────────────────────────", xi.msg.channel.SYSTEM_3)
    for rank, entry in ipairs(data.participants) do
        if rank > 20 then break end
        player:printToPlayer(string.format("  %2d. %-20s %-7s (%d pts)", rank, entry.name, entry.tier, entry.score), xi.msg.channel.SYSTEM_3)
    end
    player:printToPlayer(string.format("  %d participants total.", #data.participants), xi.msg.channel.SYSTEM_3)
end

-----------------------------------
-- Zone initialization helpers
--
-- !! LSB CLOSURE CAPTURE BUG - READ BEFORE EDITING !!
-- This runtime shares upvalue slots across ALL calls to the same function,
-- including function parameters. ANY local captured in a deferred callback
-- (timer, onTrigger, onMobDeath, etc.) will hold the value from the MOST
-- RECENT call to that function, not the call that created the closure.
--
-- Rule: deferred callbacks must NEVER reference zoneID or eventIdx (idx)
-- from the enclosing scope. Instead, store them on the entity as local vars
-- and read them back inside the callback:
--   entity:setLocalVar("fateZoneID",   zoneID)   -- integer, always safe
--   entity:setLocalVar("fateEventIdx", idx)       -- integer, always safe
--   local zID = entity:getLocalVar("fateZoneID")
--   local i   = entity:getLocalVar("fateEventIdx")
-----------------------------------
local function initFATEEvent(zone, zoneID, idx, eventDef, areaID)
    eventDef.triggerAreaID = areaID
    zone:registerCylindricalTriggerArea(areaID, eventDef.area[1], eventDef.area[3], eventDef.area[4])

    local entryEntity = zone:insertDynamicEntity({
        objtype   = xi.objType.NPC,
        name      = "Fate Herald",
        look      = 1402,
        x = 0, y = 0, z = 0, rotation = 0,
        widescan  = 0,
        onTrigger = function(player, npc)
            xi.fate.onEntryTrigger(player, npc, npc:getLocalVar("fateZoneID"), npc:getLocalVar("fateEventIdx"))
        end,
    })
    if entryEntity then
        entryEntity:setStatus(xi.status.DISAPPEAR)
        entryEntity:setLocalVar("fateEventIdx", idx)
        entryEntity:setLocalVar("fateZoneID",   zoneID)
        xi.fate.entryNPCs[zoneID]      = xi.fate.entryNPCs[zoneID] or {}
        xi.fate.entryNPCs[zoneID][idx] = entryEntity
    end

    local chestEntity = zone:insertDynamicEntity({
        objtype   = xi.objType.NPC,
        name       = "FATE_Chest_" .. idx,
        packetName = "Treasure",
        look       = 969,
        namevis    = 64,
        x = eventDef.entryPos[1], y = eventDef.entryPos[2], z = eventDef.entryPos[3], rotation = 0,
        widescan   = 0,
        onTrigger  = function(player, npc)
            xi.fate.openChest(player, npc)
        end,
    })
    if chestEntity then
        chestEntity:setStatus(xi.status.DISAPPEAR)
        chestEntity:hideHP(true)
        chestEntity:setLocalVar("fateEventIdx", idx)
        xi.fate.chestNPCs[zoneID]      = xi.fate.chestNPCs[zoneID] or {}
        xi.fate.chestNPCs[zoneID][idx] = chestEntity
    end

    xi.fate.mobEntities[zoneID]      = xi.fate.mobEntities[zoneID] or {}
    xi.fate.mobEntities[zoneID][idx] = {}

    -- Determine if this event uses navmesh-driven spawn placement.
    -- Requires a non-zero area center and a positive radius.
    -- Use tools/navmesh_sample.py to generate valid area centers offline.
    local areaX = eventDef.area and eventDef.area[1] or 0
    local areaY = eventDef.area and eventDef.area[2] or 0
    local areaZ = eventDef.area and eventDef.area[3] or 0
    local areaR = eventDef.area and eventDef.area[4] or 0
    local useNavmeshSpawns = (areaX ~= 0 or areaY ~= 0 or areaZ ~= 0) and areaR > 0

    -- Build a shuffled shared pool for events that declare sharedSpawnPoints so that
    -- mobs from different groups spread across the full set of points at init time.
    -- Only used when navmesh spawning is not active.
    local sharedPool    = nil
    local sharedPoolIdx = 0
    if not useNavmeshSpawns and eventDef.sharedSpawnPoints and #eventDef.sharedSpawnPoints > 0 then
        sharedPool = {}
        for _, pt in ipairs(eventDef.sharedSpawnPoints) do
            sharedPool[#sharedPool + 1] = pt
        end
        for j = #sharedPool, 2, -1 do
            local k = math.random(j)
            sharedPool[j], sharedPool[k] = sharedPool[k], sharedPool[j]
        end
    end

    -- Initialise collection-point NPCs if this is a collect-type event.
    if eventDef.objective and eventDef.objective.type == "collect" and eventDef.collectPoints then
        xi.fate.collectNPCs[zoneID]      = xi.fate.collectNPCs[zoneID] or {}
        xi.fate.collectNPCs[zoneID][idx] = {}
        for cIdx, pt in ipairs(eventDef.collectPoints) do
            local cNPC = zone:insertDynamicEntity({
                objtype   = xi.objType.NPC,
                name      = eventDef.collectName or "Collection Point",
                look      = 969,
                x         = pt[1], y = pt[2], z = pt[3],
                rotation  = pt[4] or 0,
                widescan  = 0,
                onTrigger = function(player, npc)
                    xi.fate.onCollect(player, npc, npc:getLocalVar("fateZoneID"), npc:getLocalVar("fateEventIdx"))
                end,
            })
            if cNPC then
                cNPC:setStatus(xi.status.DISAPPEAR)
                cNPC:setLocalVar("fateZoneID",    zoneID)
                cNPC:setLocalVar("fateEventIdx",  idx)
                cNPC:setLocalVar("fateCollectIdx", cIdx)
                xi.fate.collectNPCs[zoneID][idx][cIdx] = cNPC
            end
        end
    end

    -- Create defense target NPCs if this is a defend-type event.
    if eventDef.objective and eventDef.objective.type == "defend" and eventDef.defenseTargets then
        xi.fate.defenseTargetNPCs[zoneID]      = xi.fate.defenseTargetNPCs[zoneID] or {}
        xi.fate.defenseTargetNPCs[zoneID][idx] = {}
        for tIdx, tDef in ipairs(eventDef.defenseTargets) do
            local dtNPC = zone:insertDynamicEntity({
                objtype   = xi.objType.NPC,
                name      = tDef.name or "Supply Post",
                look      = tDef.look or 969,
                x         = tDef.pos[1], y = tDef.pos[2], z = tDef.pos[3],
                rotation  = tDef.pos[4] or 0,
                widescan  = 1,
                onTrigger = function(player, npc)
                    local hp    = npc:getLocalVar("defHP")
                    local maxHP = npc:getLocalVar("defMaxHP")
                    player:printToPlayer(string.format("[FATE] %s: %d/%d HP", npc:getName(), hp, maxHP), xi.msg.channel.SYSTEM_3)
                end,
            })
            if dtNPC then
                dtNPC:setStatus(xi.status.DISAPPEAR)
                dtNPC:setLocalVar("fateZoneID",    zoneID)
                dtNPC:setLocalVar("fateEventIdx",  idx)
                dtNPC:setLocalVar("fateDefendIdx", tIdx)
                dtNPC:setLocalVar("defHP",         tDef.hp or 100)
                dtNPC:setLocalVar("defMaxHP",      tDef.hp or 100)
                xi.fate.defenseTargetNPCs[zoneID][idx][tIdx] = dtNPC
            end
        end
    end

    -- Flatten mob groups from waves (wave-based events) or the regular mobs array.
    -- Each entry carries a waveIdx (nil for flat-spawn events).
    local flatGroups = {}
    if eventDef.waves then
        for wIdx, wave in ipairs(eventDef.waves) do
            for _, mg in ipairs(wave.mobs or {}) do
                table.insert(flatGroups, { group = mg, waveIdx = wIdx })
            end
        end
    else
        for _, mg in ipairs(eventDef.mobs or {}) do
            table.insert(flatGroups, { group = mg, waveIdx = nil })
        end
    end

    for _, item in ipairs(flatGroups) do
        local mobGroup = item.group
        local waveIdx  = item.waveIdx
        local aggroType = mobGroup.aggroType  -- captured per-group before inner loop; nil = keep template default
        local animationSub = mobGroup.animationSub  -- nil = keep template default (which Spawn() resets to 0 for dynamic mobs)
        for n = 1, mobGroup.count do
            local spawnPt
            -- A mob group's own hand-placed spawnPoints (recorded in-game via
            -- !pos) is a deliberate per-mob authoring choice and always wins.
            -- Without this check, any event that also sets area+radius (most
            -- do, since area is reused for the isInArea participation check)
            -- would silently discard those curated points in favour of
            -- navmesh-random placement - and when getRandomNavmeshPoint fails
            -- to find a point near a tight/enclosed area (caves, ruins), the
            -- fallback is the SAME area-center coordinate for every mob in
            -- the group, so all of them stack exactly on top of each other
            -- and the whole spawn looks like a single mob.
            if mobGroup.spawnPoints and #mobGroup.spawnPoints > 0 then
                spawnPt = mobGroup.spawnPoints[((n - 1) % #mobGroup.spawnPoints) + 1]
            elseif useNavmeshSpawns then
                -- getRandomNavmeshPoint's own first step is a poly lookup AT THE
                -- EXACT centre point (+-2.5/5.0/2.5 units) - if that lookup itself
                -- misses (survey point a little off the walkable surface), every
                -- retry against the SAME centre fails identically, no matter how
                -- many times we ask. Nudging the query's centre a little more on
                -- each retry gives the lookup a genuinely different point to latch
                -- onto, on top of covering findRandomPointAroundCircle's own
                -- per-call random sampling variance.
                --
                -- Detour's findRandomPointAroundCircle (which this wraps) searches
                -- by NAVMESH GRAPH distance, not straight-line distance - it can
                -- legitimately hand back a point from a polygon that pokes outside
                -- the requested circle. leashMobs (and everything else that treats
                -- "area" as a hard control radius) uses plain Euclidean distance, so
                -- a graph-valid-but-geometrically-outside point gets leashed and
                -- despawned again almost immediately. Explicitly re-checking the
                -- straight-line distance here and discarding anything outside areaR
                -- keeps every accepted point genuinely inside the same radius the
                -- rest of the FATE system enforces.
                local pt
                for attempt = 1, 8 do
                    local nudge = math.floor((attempt - 1) * 1.5)
                    local qx = areaX + (nudge > 0 and math.random(-nudge, nudge) or 0)
                    local qz = areaZ + (nudge > 0 and math.random(-nudge, nudge) or 0)
                    local candidate = zone:getRandomNavmeshPoint({ x = qx, y = areaY, z = qz }, areaR)
                    if candidate then
                        local ddx = candidate.x - areaX
                        local ddz = candidate.z - areaZ
                        if (ddx * ddx + ddz * ddz) <= (areaR * areaR) then
                            pt = candidate
                            break
                        end
                    end
                end
                if pt then
                    spawnPt = { pt.x, pt.y, pt.z, math.random(0, 255) }
                else
                    -- Every attempt failed, including nudged centres - this area
                    -- likely has no usable navmesh coverage nearby at all, so any
                    -- point we invent ourselves (e.g. an XZ offset with the centre's
                    -- Y held fixed) isn't navmesh-validated and can land off-geometry
                    -- entirely - unreachable and untargetable, worse than stacking.
                    -- The one point known for certain to be valid is the surveyed
                    -- area centre itself (players/NPCs already stand there), so fall
                    -- back to that rather than guessing at an unvalidated offset.
                    spawnPt = { areaX, areaY, areaZ, 0 }
                end
            elseif sharedPool then
                sharedPoolIdx = sharedPoolIdx + 1
                spawnPt = sharedPool[((sharedPoolIdx - 1) % #sharedPool) + 1]
            else
                spawnPt = { 0, 0, 0, 0 }
            end

            -- templateName (a zone mobs.yaml template) is the modern way to
            -- pick what a FATE mob clones - most zones' mob_groups rows were
            -- pruned in favour of mobs.yaml, so `base` (groupId/groupZoneId,
            -- the legacy mob_groups lookup) now resolves to nothing for them.
            -- A mob group sets ONE of templateName or base, never both;
            -- unmigrated zones keep using `base` unchanged until they are
            -- converted. templateZoneId lets a mob borrow another zone's
            -- template (mirrors the old cross-zone groupZoneId use, e.g. a
            -- FATE boss cloning a look from a completely different zone).
            local mobEntity = zone:insertDynamicEntity({
                objtype         = xi.objType.MOB,
                name            = mobGroup.name,
                templateName    = mobGroup.templateName,
                templateZoneId  = mobGroup.templateZoneId,
                groupId         = mobGroup.base and mobGroup.base[2] or nil,
                groupZoneId     = mobGroup.base and mobGroup.base[1] or nil,
                minLevel        = mobGroup.isBoss and eventDef.level or math.max(1, eventDef.level - 2),
                maxLevel        = mobGroup.isBoss and eventDef.level or math.max(1, eventDef.level - 2),
                isAggroable     = true,
                modelSize       = mobGroup.size,
                modelHitboxSize = mobGroup.hitbox,
                x = spawnPt[1], y = spawnPt[2], z = spawnPt[3],
                rotation        = spawnPt[4] or 0,

                onMobInitialize = function(mob)
                    mob:setMobMod(xi.mobMod.CLAIM_TYPE,  xi.claimType.NON_EXCLUSIVE)
                    mob:setMobMod(xi.mobMod.CHECK_AS_NM, 1)
                    mob:setMobMod(xi.mobMod.CHARMABLE,   0)
                    mob:setMobMod(xi.mobMod.ALLI_HATE,   30)
                    -- Force aggro and targetability regardless of mob_groups template flags.
                    -- m_Aggro and entityFlags are copied verbatim from the base template zone
                    -- and are never overridden by insertDynamicEntity, so a non-aggro or
                    -- untargetable template (e.g. a dormant NM, totem, or event mob) would
                    -- produce a FATE mob that stands idle and cannot be engaged.
                    mob:setAggressive(true)
                    mob:setUntargetable(false)
                    -- A stealth-roam template (e.g. Omphuabo) has its name hidden and is
                    -- made untargetable by CMobEntity::Spawn() and again on every roam
                    -- tick; only the family mixin (never applied to dynamic entities)
                    -- ever reveals it on engage, so it would attack while invisible and
                    -- untargetable. Strip the flag so FATE mobs are always targetable.
                    mob:setRoamFlags(bit.band(mob:getRoamFlags(), bit.bnot(xi.roamFlag.STEALTH)))
                    if aggroType then
                        mob:setMobMod(xi.mobMod.DETECTION, aggroType)
                    end
                    -- CMobEntity::Spawn() resets animationsub to the SPAWN_ANIMATIONSUB mob
                    -- mod (0), and only static zone spawns get it filled in from the template.
                    -- A template whose family mixin drives the pose (e.g. Omphuabo: 5 hidden,
                    -- 6 surfaced) never gets that mixin here, so pin the visible pose per group.
                    if animationSub then
                        mob:setMobMod(xi.mobMod.SPAWN_ANIMATIONSUB, animationSub)
                    end
                end,

                onMobEngage = function(mob, target)
                    local i   = mob:getLocalVar("fateEventIdx")
                    local zID = mob:getLocalVar("fateZoneID")
                    if target:isPC() and target:getCharVar(regKey(zID, i)) == 0 then
                        local valid = xi.fate.findRegisteredPlayer(zID, i)
                        if valid then mob:updateClaim(valid) end
                    end
                    local def = xi.fate.getEventDef(zID, i)
                    -- Superboss: start the enrage countdown on the very first pull of any mob.
                    if def and def.superboss then
                        if GetServerVariable(sbEnrageStartKey(zID, i)) == 0 then
                            SetServerVariable(sbEnrageStartKey(zID, i), GetSystemTime())
                            local zone = GetZone(zID)
                            if zone then
                                local mins = math.floor((def.enrageTime or 1800) / 60)
                                -- Superboss: zone-wide.
                                for _, p in pairs(zone:getPlayers()) do
                                    p:printToPlayer(string.format("[FATE] The battle has begun! Enrage in %d minutes.", mins), xi.msg.channel.SYSTEM_3)
                                end
                            end
                        end
                    end
                    if def and def.onMobEngage then
                        def.onMobEngage(mob, target, zID, i)
                    end
                    xi.fate.callMobScript(mob, zID, "onMobEngage", mob, target)
                end,

                onMobDisengage = function(mob)
                end,

                onMobDeath = function(mob, player, optParams)
                    local i   = mob:getLocalVar("fateEventIdx")
                    local zID = mob:getLocalVar("fateZoneID")
                    -- Superboss wave-aware death handling - fully replaces the regular path.
                    do
                        local def = xi.fate.getEventDef(zID, i)
                        if def and def.superboss then
                            xi.fate.onSuperBossMobDeath(mob, player, optParams, zID, i)
                            return
                        end
                    end
                    local entries = xi.fate.mobEntities[zID] and xi.fate.mobEntities[zID][i]
                    if entries then
                        for _, entry in ipairs(entries) do
                            if entry.entity:getID() == mob:getID() and entry.noCount then
                                -- Score the kill without counting toward the objective
                                if optParams.isKiller and player and player:getCharVar(regKey(zID, i)) > 0 then
                                    xi.fate.addScore(player, zID, i, "ws", SCORE_KILL)
                                elseif optParams.noKiller then
                                    local credited = xi.fate.findRegisteredPlayer(zID, i)
                                    if credited then xi.fate.addScore(credited, zID, i, "ws", SCORE_KILL) end
                                end
                                xi.fate.quickRespawn(mob, zID, i)
                                return
                            end
                        end
                    end
                    -- Counted kills used to be permanent (DisallowRespawn
                    -- true, no respawn call) - if an event's mob pool has
                    -- fewer entries than its required kill count, that made
                    -- the FATE mathematically uncompletable once every entry
                    -- had died once (this is what left a 9-kill FATE stuck at
                    -- 7). onKill's counter increments per CALL, not per
                    -- distinct entry, so letting a counted mob respawn (same
                    -- as the non-counting path) and be killed again is safe
                    -- and correctly adds to the total; quickRespawn's own
                    -- delayed callback already no-ops if the event resolved
                    -- (isActive false) in the meantime, so this is harmless
                    -- even on the final required kill.
                    if optParams.isKiller then
                        -- Position isn't checked here (unlike the noKiller path below, which never
                        -- checked it either): mob is only ever the dying entity, and its own
                        -- fateZoneID/fateEventIdx localvars already unambiguously scope this kill to
                        -- event (zID, i) - the mob can't belong to any other FATE. Gating on
                        -- isInArea(player, ...) used to silently drop kills whenever combat drifted
                        -- outside def.area (respawned mobs re-aggroing and chasing the player past the
                        -- boundary before the next leash tick), which is what let a "10 kills" FATE
                        -- routinely need 15-16 real kills to complete - the mob died, but the kill
                        -- never counted toward the objective.
                        local registered = player and player:getCharVar(regKey(zID, i)) > 0
                        if registered then
                            xi.fate.onKill(mob, player, zID, i)
                        end
                        xi.fate.quickRespawn(mob, zID, i)
                    elseif optParams.noKiller then
                        local credited = xi.fate.findRegisteredPlayer(zID, i)
                        if credited then
                            xi.fate.onKill(mob, credited, zID, i)
                        end
                        xi.fate.quickRespawn(mob, zID, i)
                    end
                end,

                onMagicHit = function(caster, target, spell)
                    local zID = target:getLocalVar("fateZoneID")
                    local i   = target:getLocalVar("fateEventIdx")
                    xi.fate.onMagic(caster, spell, zID, i)
                    -- Dispatch per-mob onSpellHit callback (used for custom rage triggers, e.g. fire damage).
                    local entries = xi.fate.mobEntities[zID] and xi.fate.mobEntities[zID][i]
                    if entries then
                        for _, entry in ipairs(entries) do
                            if entry.entity:getID() == target:getID() and entry.onSpellHit then
                                entry.onSpellHit(target, caster, spell, zID, i)
                                break
                            end
                        end
                    end
                end,

                onPlayerAbilityUse = function(mob, player, ability)
                    xi.fate.onAbility(player, ability, mob:getLocalVar("fateZoneID"), mob:getLocalVar("fateEventIdx"))
                end,

                onWeaponskillHit = function(mob, attacker, wsID)
                    xi.fate.onWS(attacker, wsID, mob:getLocalVar("fateZoneID"), mob:getLocalVar("fateEventIdx"))
                end,

                onMobFight = function(mob, target)
                    local zID = mob:getLocalVar("fateZoneID")
                    local i   = mob:getLocalVar("fateEventIdx")
                    xi.fate.onMelee(target, zID, i)
                    -- Superboss boss: check HP phase thresholds each melee round.
                    if mob:getLocalVar("sbIsBoss") == 1 then
                        xi.fate.checkSuperBossPhases(mob, zID, i)
                    end
                    xi.fate.callMobScript(mob, zID, "onMobFight", mob, target)
                end,
            })
            if mobEntity then
                mobEntity:setLocalVar("fateEventIdx", idx)
                mobEntity:setLocalVar("fateZoneID",   zoneID)
                DisallowRespawn(mobEntity:getID(), true)
                -- Read native HP before despawn so targetHP can compute the correct HP_SCALE later.
                local nativeHP = mobEntity:isSpawned() and mobEntity:getMaxHP() or nil
                if mobEntity:isSpawned() then
                    DespawnMob(mobEntity:getID())
                end
                table.insert(xi.fate.mobEntities[zoneID][idx], {
                    entity        = mobEntity,
                    spawnPt       = spawnPt,
                    waveIdx       = waveIdx,
                    isBoss        = mobGroup.isBoss        or false,
                    noCount       = mobGroup.noCount       or false,
                    hpMultiplier  = mobGroup.hpMultiplier  or 1,
                    dmgMultiplier = mobGroup.dmgMultiplier or 1,
                    targetHP      = mobGroup.targetHP,
                    targetDmg     = mobGroup.targetDmg,
                    nativeHP      = nativeHP,
                    onPlayerDeath = mobGroup.onPlayerDeath,
                    onSpellHit    = mobGroup.onSpellHit,
                })
            end
        end
    end
end

-----------------------------------
-- Zone initialization
-----------------------------------
xi.fate.onZoneInitialize = function(zone, zoneID)
    local zoneData = xi.fate.zones[zoneID]
    if not zoneData then return end

    xi.fate.triggerMobs[zoneID] = nil

    local areaID = FATE_AREA_ID_BASE
    for eventIdx, eventDef in ipairs(zoneData.events) do
        local a = eventDef.area
        if a and a.x ~= nil then
            eventDef.area = { a.x, a.y, a.z, a.radius }
        end
        -- Pre-announce timers don't survive a restart, but the PENDING state is a persisted
        -- server variable: without this a FATE caught mid-countdown stays PENDING forever.
        if GetServerVariable(stateKey(zoneID, eventIdx)) == STATE_PENDING then
            SetServerVariable(stateKey(zoneID, eventIdx), STATE_IDLE)
        end
        initFATEEvent(zone, zoneID, eventIdx, eventDef, areaID)
        areaID = areaID + 1
    end

    -- Areas are normalised above, so every event's area is usable as a host for trigger mobs.
    for eventIdx, eventDef in ipairs(zoneData.events) do
        xi.fate.initTriggerMobs(zone, zoneID, eventIdx, eventDef)
    end
end

-----------------------------------
-- Entry NPC interaction
-----------------------------------
xi.fate.onEntryTrigger = function(player, npc, zoneID, eventIdx)
    if not xi.fate.isActive(zoneID, eventIdx) then
        player:printToPlayer("There is no active FATE at this time.", xi.msg.channel.SYSTEM_3)
        return
    end

    local def       = xi.fate.getEventDef(zoneID, eventIdx)
    local remaining = xi.fate.getRemaining(zoneID, eventIdx)
    local mins      = math.floor(remaining / 60)
    local secs      = remaining % 60

    if remaining <= 0 then
        player:printToPlayer("This FATE has already concluded.", xi.msg.channel.SYSTEM_3)
        return
    end

    if player:getCharVar(regKey(zoneID, eventIdx)) == 1 then
        player:printToPlayer(
            string.format("[FATE] %s - Already participating. %dm %ds remaining.", def.name, mins, secs),
            xi.msg.channel.SYSTEM_3
        )
        return
    end

    if player:getLocalVar("[FATE]Blocking") == 1 then return end
    player:setLocalVar("[FATE]Blocking",    1)
    player:setLocalVar("[FATE]PendingZone", zoneID)
    player:setLocalVar("[FATE]PendingEvt",  eventIdx)

    player:timer(100, function(p)
        local zID = p:getLocalVar("[FATE]PendingZone")
        local i   = p:getLocalVar("[FATE]PendingEvt")
        p:setLocalVar("[FATE]Blocking", 0)
        local d   = xi.fate.getEventDef(zID, i)
        local rem = xi.fate.getRemaining(zID, i)
        local m   = math.floor(rem / 60)
        local s   = rem % 60
        p:printToPlayer(
            string.format("[FATE] %s (Lv%d) | %dm %ds remaining", d.name, d.level, m, s),
            xi.msg.channel.SYSTEM_3
        )
        p:customMenu({
            title   = "Join this FATE?",
            options =
            {
                {
                    "Not right now.",
                    function() end,
                },
                {
                    "Join FATE.",
                    function()
                        local zID2 = p:getLocalVar("[FATE]PendingZone")
                        local i2   = p:getLocalVar("[FATE]PendingEvt")
                        if xi.fate.register(p, zID2, i2) then
                            local d2 = xi.fate.getEventDef(zID2, i2)
                            p:printToPlayer(
                                string.format("You have joined: %s.", d2 and d2.name or "FATE"),
                                xi.msg.channel.SYSTEM_3
                            )
                        end
                    end,
                },
            },
        })
    end)
end

-----------------------------------
-- Defense FATE wave timer + target damage
-- Runs every 10s alongside the leash check.
-- Spawns the next wave once enough time has elapsed (time-gated, not kill-gated).
-- Unengaged mobs are re-pathed toward the nearest alive supply target each tick.
-- Mobs within 4 units of a target deal targetDamagePerTick HP per tick; when a
-- target hits 0 HP it is despawned. If all targets fall the FATE fails.
-----------------------------------
xi.fate.tickDefenseFATEs = function(zone, zoneID, now)
    local zoneData = xi.fate.zones[zoneID]
    if not zoneData then return end
    for eventIdx, def in ipairs(zoneData.events) do
        if not (def.objective and def.objective.type == "defend" and def.waves
            and xi.fate.isActive(zoneID, eventIdx))
        then
            goto nextDefEvent
        end

        do
            -- Wave spawn (time-gated).
            local numWaves    = #def.waves
            local currentWave = GetVolatileServerVariable(sbWaveKey(zoneID, eventIdx))
            if currentWave < numWaves then
                local interval = def.waveInterval or 90
                local elapsed  = now - GetServerVariable(startKey(zoneID, eventIdx))
                local nextDue  = currentWave * interval
                if elapsed >= nextDue then
                    local nextWave = currentWave + 1
                    SetVolatileServerVariable(sbWaveKey(zoneID, eventIdx), nextWave)
                    xi.fate.spawnWave(zoneID, eventIdx, nextWave)
                    xi.fate.messageArea(zone, zoneID, eventIdx,
                        string.format("[FATE] %s - Wave %d incoming!", def.name, nextWave))
                end
            end

            -- Supply target pathing and damage.
            local entries  = xi.fate.mobEntities[zoneID] and xi.fate.mobEntities[zoneID][eventIdx]
            local dTargets = xi.fate.defenseTargetNPCs[zoneID] and xi.fate.defenseTargetNPCs[zoneID][eventIdx]
            if not (entries and dTargets) then goto nextDefEvent end

            for _, entry in ipairs(entries) do
                local mob = entry.entity
                if not mob:isSpawned() or mob:isEngaged() then goto nextDefMob end

                -- Find nearest alive target.
                local nearest, nearestDistSq = nil, math.huge
                for _, t in ipairs(dTargets) do
                    if t:getLocalVar("defHP") > 0 then
                        local dx = mob:getXPos() - t:getXPos()
                        local dz = mob:getZPos() - t:getZPos()
                        local d  = dx * dx + dz * dz
                        if d < nearestDistSq then
                            nearestDistSq = d
                            nearest = t
                        end
                    end
                end

                if nearest then
                    if nearestDistSq <= 16 then
                        -- Within 4 units: deal damage to the target.
                        local dmg   = def.targetDamagePerTick or 10
                        local hp    = nearest:getLocalVar("defHP")
                        local maxHP = nearest:getLocalVar("defMaxHP")
                        local newHP = math.max(0, hp - dmg)
                        nearest:setLocalVar("defHP", newHP)
                        xi.fate.messageArea(zone, zoneID, eventIdx,
                            string.format("[FATE] A supply post is under attack! (%d%%)", math.floor(newHP * 100 / maxHP)))
                        if newHP == 0 then
                            nearest:setStatus(xi.status.DISAPPEAR)
                            local surviving = 0
                            for _, t in ipairs(dTargets) do
                                if t:getLocalVar("defHP") > 0 then surviving = surviving + 1 end
                            end
                            if surviving > 0 then
                                xi.fate.messageArea(zone, zoneID, eventIdx,
                                    string.format("[FATE] A supply post has been destroyed! (%d remaining)", surviving))
                            end
                            if surviving == 0 then
                                xi.fate.resolve(zoneID, eventIdx, false)
                                goto nextDefEvent
                            end
                        end
                    else
                        -- Out of range: advance toward target.
                        mob:pathTo(nearest:getXPos(), nearest:getYPos(), nearest:getZPos())
                    end
                end
                ::nextDefMob::
            end
        end
        ::nextDefEvent::
    end
end

-----------------------------------
-- Proximity alert on zone-in
-- Informs players arriving mid-FATE what is currently underway.
-- Kept to a single line listing names only (no progress/timer/tier detail)
-- to avoid spamming the log window with one message per active FATE.
-----------------------------------
local ZONEIN_NOTIFY_THROTTLE = 15 -- seconds

xi.fate.notifyActiveOnZoneIn = function(player, zoneID)
    local zoneData = xi.fate.zones[zoneID]
    if not zoneData then return end

    -- The client can resend its zone-in packet while a heavy zone is still
    -- loading; each resend requeues core's AfterZoneIn 4s later
    -- (src/map/packets/c2s/0x00a_login.cpp), which re-fires afterZoneIn and
    -- thus this - once per resend. Throttle so a slow load doesn't spam the
    -- same line once a second (see screenshot report, 2026-09-14).
    local now = GetSystemTime()
    if player:getLocalVar('[FATE]ZoneInNotifiedAt') + ZONEIN_NOTIFY_THROTTLE > now then
        return
    end

    local names = {}
    for eventIdx, def in ipairs(zoneData.events) do
        if xi.fate.isActive(zoneID, eventIdx) then
            table.insert(names, def.name)
        end
    end

    if #names > 0 then
        player:setLocalVar('[FATE]ZoneInNotifiedAt', now)
        player:printToPlayer(
            string.format("[FATE] Active in this zone: %s", table.concat(names, ", ")),
            xi.msg.channel.SYSTEM_3
        )
    end
end

-----------------------------------
-- Kill triggers
-- An event with def.killTrigger (true, or a table overriding xi.fate.settings.KILL_TRIGGER)
-- never rolls the random spawn chance. Instead, while it is idle (its own cooldown is over),
-- every OTHER FATE that activates in the zone has a small chance to carry ONE extra mob
-- (a Damselfly by default) at that FATE's level, standing in that FATE's area. Killing
-- `kills` of them (zone-wide tally, any player, across FATEs) fires the event's pre-announce.
-- The mob is removed when its host FATE ends, and none appear while the trigger event is
-- pending/active/cooling down. One kill-trigger event per zone is supported.
-----------------------------------
local function getTriggerCfg(def)
    if not def.killTrigger then return nil end

    local cfg = {}
    for k, v in pairs(xi.fate.settings.KILL_TRIGGER) do cfg[k] = v end
    if type(def.killTrigger) == "table" then
        for k, v in pairs(def.killTrigger) do cfg[k] = v end
    end
    cfg.templateZoneId = cfg.templateZoneId or (cfg.templateZone and xi.zone[cfg.templateZone])
    return cfg
end

-- True when this event is gated by a working kill trigger. An event that asked for one but has
-- no surveyed host FATE to carry the mob falls back to the normal random scheduler instead of
-- being stuck idle forever.
local function isKillTriggered(zoneID, eventIdx, def)
    if not def.killTrigger then return false end
    local reg = xi.fate.triggerMobs[zoneID]
    return reg ~= nil and reg.gatedIdx == eventIdx
end

-- A FATE area is usable as a spawn area once it has been surveyed (not the (0,0) placeholder).
local function hasSurveyedArea(def)
    local a = def.area
    return a ~= nil and a[1] ~= nil and a[3] ~= nil and a[4] ~= nil and a[4] > 0 and (a[1] ~= 0 or a[3] ~= 0)
end

local function pickAreaPoint(zone, area)
    for _ = 1, 6 do
        local pt = zone:getRandomNavmeshPoint({ x = area[1], y = area[2], z = area[3] }, area[4])
        if pt then
            local dx = pt.x - area[1]
            local dz = pt.z - area[3]
            if (dx * dx + dz * dz) <= (area[4] * area[4]) then
                return { pt.x, pt.y, pt.z, math.random(0, 255) }
            end
        end
    end
    return nil
end

-- Creates one (initially despawned) carrier mob per host FATE in the zone, each at its host's level.
xi.fate.initTriggerMobs = function(zone, zoneID, gatedIdx, def)
    local cfg = getTriggerCfg(def)
    if not cfg or xi.fate.triggerMobs[zoneID] then return end

    local reg = { gatedIdx = gatedIdx, cfg = cfg, hosts = {} }

    for hostIdx, hostDef in ipairs(xi.fate.zones[zoneID].events) do
        if hostIdx ~= gatedIdx and not hostDef.killTrigger and not hostDef.superboss and hasSurveyedArea(hostDef) then
            local a         = hostDef.area
            local mobEntity = zone:insertDynamicEntity({
                objtype         = xi.objType.MOB,
                name            = string.char(0xA6) .. cfg.name,  -- FATE symbol prefix, same as the zone files' FATE mobs
                templateName    = cfg.templateName,
                templateZoneId  = cfg.templateZoneId,
                minLevel        = hostDef.level,
                maxLevel        = hostDef.level,
                isAggroable     = false,
                x = a[1], y = a[2], z = a[3],
                rotation        = 0,

                onMobInitialize = function(mob)
                    mob:setMobMod(xi.mobMod.CHARMABLE, 0)
                    -- Just a stray bug: leave it to the players to go and swat it.
                    mob:setAggressive(false)
                    mob:setUntargetable(false)
                end,

                onMobDeath = function(mob, player, optParams)
                    xi.fate.onTriggerMobDeath(mob, player, optParams, zoneID, hostIdx)
                end,
            })

            if mobEntity then
                -- Same rule as FATE mobs: never hand it to the engine's native respawn.
                DisallowRespawn(mobEntity:getID(), true)
                if mobEntity:isSpawned() then
                    DespawnMob(mobEntity:getID())
                end
                reg.hosts[hostIdx] = { entity = mobEntity }
            end
        end
    end

    if next(reg.hosts) ~= nil then
        xi.fate.triggerMobs[zoneID] = reg
    end
end

-- Places and spawns a host FATE's carrier mob at a random point in the host's area.
local function placeTriggerMob(zone, hostDef, host)
    local pt = pickAreaPoint(zone, hostDef.area)
    if not pt then return false end

    local mob = host.entity
    mob:setSpawn(pt[1], pt[2], pt[3], pt[4])
    mob:setDropID(0)
    -- Same order as spawnMobEntry: spawn first, then level, then top HP back up.
    mob:spawn()
    mob:setMobLevel(hostDef.level)
    mob:setLocalVar("NO_CASKET", 1)
    mob:setHP(mob:getMaxHP())
    mob:updateHealth()
    return true
end

-- Called when a FATE activates: while the trigger event is idle, maybe drop one carrier mob into
-- this FATE's area.
xi.fate.rollTriggerMob = function(zone, hostDef, zoneID, hostIdx)
    local reg  = xi.fate.triggerMobs[zoneID]
    local host = reg and reg.hosts[hostIdx]
    if not host or host.entity:isSpawned() then return end
    if GetServerVariable(stateKey(zoneID, reg.gatedIdx)) ~= STATE_IDLE then return end
    if math.random() >= reg.cfg.chance then return end

    if placeTriggerMob(zone, hostDef, host) then
        xi.fate.messageArea(zone, zoneID, hostIdx, string.format("[FATE] A stray %s has wandered into the fray...", reg.cfg.name))
    end
end

-- Removes a host FATE's carrier mob (its FATE ended).
xi.fate.despawnTriggerMob = function(zoneID, hostIdx)
    local reg  = xi.fate.triggerMobs[zoneID]
    local host = reg and reg.hosts[hostIdx]
    if host and host.entity:isSpawned() then
        DespawnMob(host.entity:getID())
    end
end

-- Brings an uncounted carrier mob back, as long as its host FATE is still running and the
-- trigger window is still open.
local function attemptTriggerRespawn(zoneID, hostIdx, isRetry)
    local reg  = xi.fate.triggerMobs[zoneID]
    local host = reg and reg.hosts[hostIdx]
    if not host then return end
    if not xi.fate.isActive(zoneID, hostIdx) then return end
    if GetServerVariable(stateKey(zoneID, reg.gatedIdx)) ~= STATE_IDLE then return end

    local zone    = GetZone(zoneID)
    local hostDef = xi.fate.getEventDef(zoneID, hostIdx)
    if not zone or not hostDef then return end

    -- The engine can still report the mob as spawned right after death (corpse hasn't finished
    -- despawning), and spawn() no-ops then - one short retry covers it, same as quickRespawn.
    if host.entity:isSpawned() then
        if not isRetry then
            host.entity:timer(5000, function() attemptTriggerRespawn(zoneID, hostIdx, true) end)
        end
        return
    end

    placeTriggerMob(zone, hostDef, host)
end

-- 20s after an uncounted death, like a FATE mob's quick respawn. respawnQueued dedupes the
-- several onMobDeath callbacks a single kill can produce.
local function queueTriggerRespawn(zoneID, hostIdx)
    local reg  = xi.fate.triggerMobs[zoneID]
    local host = reg and reg.hosts[hostIdx]
    if not host or host.respawnQueued then return end

    host.respawnQueued = true
    host.entity:timer(20000, function()
        host.respawnQueued = false
        attemptTriggerRespawn(zoneID, hostIdx, false)
    end)
end

xi.fate.onTriggerMobDeath = function(mob, player, optParams, zoneID, hostIdx)
    local reg = xi.fate.triggerMobs[zoneID]
    if not reg or not optParams then return end

    -- One callback per kill can arrive for every party member; only the killer's (or the
    -- no-killer one) matters, so ignore the rest - they must not trigger a respawn either.
    if not (optParams.isKiller or optParams.noKiller) then return end
    if GetServerVariable(stateKey(zoneID, reg.gatedIdx)) ~= STATE_IDLE then return end

    -- Credit only goes to a player registered in the FATE carrying this mob. Anything else
    -- (killed outside the FATE, by an unregistered player, or with no killer) doesn't count
    -- and the mob respawns like normal.
    local credited = optParams.isKiller and player ~= nil and xi.fate.isActive(zoneID, hostIdx) and
        player:getCharVar(regKey(zoneID, hostIdx)) > 0
    if not credited then
        if optParams.isKiller and player and xi.fate.isActive(zoneID, hostIdx) then
            player:printToPlayer(
                string.format("[FATE] That %s only counts for FATE participants - join the FATE first.", reg.cfg.name),
                xi.msg.channel.SYSTEM_3
            )
        end
        queueTriggerRespawn(zoneID, hostIdx)
        return
    end

    if xi.fate.getActiveSuperbossIdx(zoneID) then return end

    local kills = GetServerVariable(triggerKillsKey(zoneID, reg.gatedIdx)) + 1
    if kills < reg.cfg.kills then
        -- Deliberately silent: players don't get told how close they are.
        SetServerVariable(triggerKillsKey(zoneID, reg.gatedIdx), kills)
        return
    end

    -- Trigger reached: clear any other carrier mobs still out and fire the pre-announce.
    SetServerVariable(triggerKillsKey(zoneID, reg.gatedIdx), 0)
    for _, host in pairs(reg.hosts) do
        if host.entity:isSpawned() and host.entity:getID() ~= mob:getID() then
            DespawnMob(host.entity:getID())
        end
    end

    local zone = GetZone(zoneID)
    local def  = xi.fate.getEventDef(zoneID, reg.gatedIdx)
    if zone and def then
        xi.fate.preannounce(zone, def, zoneID, reg.gatedIdx)
    end
end

-- Safety net, run from the 10s tick: no carrier mob should outlive its host FATE or the window
-- (e.g. a GM force-ending a FATE, or the trigger event being started by hand).
xi.fate.tickTriggers = function(zone, zoneID, now)
    local reg = xi.fate.triggerMobs[zoneID]
    if not reg then return end

    local idle = GetServerVariable(stateKey(zoneID, reg.gatedIdx)) == STATE_IDLE
    for hostIdx, host in pairs(reg.hosts) do
        if host.entity:isSpawned() and (not idle or not xi.fate.isActive(zoneID, hostIdx)) then
            DespawnMob(host.entity:getID())
        end
    end
end

-----------------------------------
-- Scheduler (called from onZoneTick override)
-- Each non-chain event runs its own independent state machine.
-----------------------------------
xi.fate.disabledSwept = xi.fate.disabledSwept or {}

-- FATEs switched off (xi.fate.settings.ENABLED): shut down whatever is still
-- running in this zone - quietly, no chest - once per zone.
local function shutDownZoneFATEs(zone, zoneID, zoneData)
    if xi.fate.disabledSwept[zoneID] then return end
    xi.fate.disabledSwept[zoneID] = true

    for eventIdx in ipairs(zoneData.events) do
        local state = GetServerVariable(stateKey(zoneID, eventIdx))
        if state == STATE_ACTIVE then
            xi.fate.resolve(zoneID, eventIdx, false, true)
        elseif state == STATE_PENDING then
            SetServerVariable(stateKey(zoneID, eventIdx), STATE_IDLE)
        end
    end

    -- Trigger carriers only live while their host FATE runs.
    xi.fate.tickTriggers(zone, zoneID, GetSystemTime())
end

xi.fate.tick = function(zone, zoneID)
    local zoneData = xi.fate.zones[zoneID]
    if not zoneData then return end

    if not xi.fate.settings.ENABLED then
        shutDownZoneFATEs(zone, zoneID, zoneData)
        return
    end

    xi.fate.disabledSwept[zoneID] = nil

    local now = GetSystemTime()
    if (xi.fate.lastLeashTick[zoneID] or 0) + 10 <= now then
        xi.fate.lastLeashTick[zoneID] = now
        xi.fate.leashMobs(zoneID)
        xi.fate.tickDefenseFATEs(zone, zoneID, now)
        xi.fate.tickTriggers(zone, zoneID, now)
    end

    -- Always run superboss maintenance (enrage, wipe-reset, phases) regardless of scheduler throttle.
    xi.fate.superbossTick(zone, zoneID)

    -- Suppress the regular FATE scheduler while a superboss is active in this zone.
    if xi.fate.getActiveSuperbossIdx(zoneID) then return end

    if (xi.fate.lastTick[zoneID] or 0) + xi.fate.settings.SCHEDULER_PERIOD > now then
        return
    end
    xi.fate.lastTick[zoneID] = now

    local eligible = {}

    for eventIdx, def in ipairs(zoneData.events) do
        if not def.chainOnly then
            local state = GetServerVariable(stateKey(zoneID, eventIdx))

            if state == STATE_ACTIVE then
                xi.fate.onHealTickForEvent(zoneID, eventIdx)
                if xi.fate.getRemaining(zoneID, eventIdx) <= 0 then
                    local isCollect = def.objective and def.objective.type == "collect"
                    if isCollect then
                        xi.fate.resolve(zoneID, eventIdx, true,  false)  -- collect: always victory
                    else
                        -- Not silent: players who fought and ran out of time
                        -- still get the failure callout and a pity chest
                        -- (assignBandsAndRewards/spawnChest both already
                        -- branch on `victory` and eventDef.rewards.fail
                        -- already exists for exactly this - silent=true was
                        -- skipping all of it, so a timed-out FATE announced
                        -- nothing and paid out nothing).
                        xi.fate.resolve(zoneID, eventIdx, false, false)
                    end
                end
            elseif state == STATE_COOLDOWN then
                if now >= GetServerVariable(cooldownKey(zoneID, eventIdx)) then
                    SetServerVariable(stateKey(zoneID, eventIdx), STATE_IDLE)
                    -- Kill-triggered events never roll the spawn chance; the swarm fires them.
                    if not isKillTriggered(zoneID, eventIdx, def) then
                        table.insert(eligible, { idx = eventIdx, def = def })
                    end
                end
            elseif state == STATE_PENDING then
                -- pre-announce timers running; skip
            elseif not isKillTriggered(zoneID, eventIdx, def) then
                table.insert(eligible, { idx = eventIdx, def = def })
            end
        end
    end

    if #eligible == 0 then return end

    local passed = {}
    for _, e in ipairs(eligible) do
        -- Superboss events require all prereqs to be met within their window.
        if e.def.superboss and not xi.fate.superbossEligible(zoneID, e.idx) then
            goto nextEligible
        end
        local chance = e.def.spawnChance or zoneData.spawnChance or xi.fate.settings.DEFAULT_CHANCE
        if math.random() <= chance then
            table.insert(passed, e)
        end
        ::nextEligible::
    end
    if #passed == 0 then return end

    local pick = passed[math.random(#passed)]
    if pick.def.isBoss or pick.def.superboss then
        xi.fate.preannounce(zone, pick.def, zoneID, pick.idx)
    else
        xi.fate.activate(zone, pick.def, zoneID, pick.idx)
    end
end

-----------------------------------
-- Healer contribution approximation
-----------------------------------
xi.fate.onHealTickForEvent = function(zoneID, eventIdx)
    local pool = xi.fate.participants[zoneID] and xi.fate.participants[zoneID][eventIdx]
    for playerID in pairs(pool or {}) do
        if PlayerHasValidSession(playerID) then
            local player = GetPlayerByID(playerID)
            if player then
                local mp     = player:getMP()
                local prevMP = player:getLocalVar("[FATE]PrevMP")
                if prevMP > 0 and mp < prevMP then
                    local spent = prevMP - mp
                    xi.fate.addScore(player, zoneID, eventIdx, "heal", math.max(1, math.floor(spent / 10)))
                end
                player:setLocalVar("[FATE]PrevMP", mp)
            end
        end
    end
end

-----------------------------------
-- Progress tier lookup
-----------------------------------
xi.fate.getTier = function(player, zoneID)
    local p = player:getCharVar(progressKey(zoneID))
    if     p >= 15 then return 4
    elseif p >= 9  then return 3
    elseif p >= 5  then return 2
    else                return 1
    end
end
