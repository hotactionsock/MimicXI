-----------------------------------
-- xi.worldbots.usage - what the bots actually use, for the job audit.
--
-- Wraps the three calls every bot action goes through - UseBotAbility,
-- CastBotSpell, UseBotWeaponSkill - and counts each one that worked, by the
-- bot's main job and the ability / spell / weapon skill. Once a minute the
-- counts that changed are saved as server variables, read by the website's
-- job audit (tools/web_creator/job_audit.py):
--
--     [WBU]a.<job>.<abilityId>   job abilities
--     [WBU]s.<job>.<spellId>     spells cast
--     [WBU]w.<job>.<wsId>        weapon skills
--
-- Lifetime totals (from when this was added); a reload keeps the counts.
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.usage = xi.worldbots.usage or {}

local usage = xi.worldbots.usage

local FLUSH_SEC = 60
local CAST_OK   = 0

usage.pending = usage.pending or {} -- key -> uses not yet saved
usage.flushAt = usage.flushAt or 0

local function count(kind, charId, id)
    if id == nil or id == 0 then
        return
    end

    local bot = GetPlayerByID(charId)
    if bot == nil then
        return
    end

    local key = string.format('[WBU]%s.%d.%d', kind, bot:getMainJob(), id)
    usage.pending[key] = (usage.pending[key] or 0) + 1
end

-- Saves the counts gathered since the last time (from the zone tick).
function usage.flush(now)
    if now < usage.flushAt then
        return
    end

    usage.flushAt = now + FLUSH_SEC
    local pending = usage.pending
    usage.pending = {}
    for key, n in pairs(pending) do
        SetServerVariable(key, GetServerVariable(key) + n)
    end
end

-- The wrappers (once: the originals are kept across reloads).
usage.orig = usage.orig or {
    UseBotAbility     = UseBotAbility,
    CastBotSpell      = CastBotSpell,
    UseBotWeaponSkill = UseBotWeaponSkill,
}

local orig = usage.orig

if orig.UseBotAbility then
    UseBotAbility = function(charId, abilityId, ...)
        local gear = xi.worldbots.gear
        if gear and gear.beforeAbility then
            gear.beforeAbility(charId, abilityId) -- (a tank's Enmity+ set for its enmity builders)
        end
        local ok = orig.UseBotAbility(charId, abilityId, ...)
        if ok then
            count('a', charId, abilityId)
        end
        return ok
    end
end

if orig.CastBotSpell then
    CastBotSpell = function(charId, spellId, ...)
        local result = orig.CastBotSpell(charId, spellId, ...)
        if result == CAST_OK then
            count('s', charId, spellId)
        end
        local gear = xi.worldbots.gear
        if gear and gear.afterSpell then
            gear.afterSpell(charId, spellId, result) -- (Flash: its Enmity+ set once it's started)
        end
        return result
    end
end

if orig.UseBotWeaponSkill then
    UseBotWeaponSkill = function(charId, wsId, ...)
        local used = orig.UseBotWeaponSkill(charId, wsId, ...)
        if used and used ~= 0 then
            count('w', charId, used)
        end
        return used
    end
end

return usage
