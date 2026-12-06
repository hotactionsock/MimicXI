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
--
-- Weapon skill damage, for balance (asked for 2026-12-03 - the records only
-- kept each bot's best): every weapon skill a bot of level WS_DMG_LEVEL+
-- uses, misses included, by main job and weapon skill:
--     [WBU]D70.<job>.<wsId>   damage, in tens
--     [WBU]N70.<job>.<wsId>   uses
--     [WBU]Z70.<job>.<wsId>   uses that did no damage (missed)
-- And each bot's main weapon skill - the one it used most of its last
-- WS_MAIN_WINDOW - as '[WB]WsMain': its weapon skill gear set is built for
-- it (worldbots_gear.lua wsFocus), re-planned when it changes.
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.usage = xi.worldbots.usage or {}

local usage = xi.worldbots.usage

local FLUSH_SEC = 60
local CAST_OK   = 0

local WS_DMG_LEVEL   = 70
local WS_MAIN_WINDOW = 30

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

function usage.wsDamage(bot, wsId, damage)
    if wsId == nil or wsId == 0 or bot:getMainLvl() < WS_DMG_LEVEL then
        return
    end
    local tail = string.format('70.%d.%d', bot:getMainJob(), wsId)
    local p    = usage.pending
    p['[WBU]N' .. tail] = (p['[WBU]N' .. tail] or 0) + 1
    if damage <= 0 then
        p['[WBU]Z' .. tail] = (p['[WBU]Z' .. tail] or 0) + 1
    else
        p['[WBU]D' .. tail] = (p['[WBU]D' .. tail] or 0) + damage / 10
    end
end

-- Its main weapon skill: the most used of its last WS_MAIN_WINDOW (older
-- ones count half each window). A new one re-plans its gear.
usage.wsTally = usage.wsTally or {}

local function tallyWs(charId, wsId)
    local t = usage.wsTally[charId] or { n = 0, by = {} }
    usage.wsTally[charId] = t
    t.by[wsId] = (t.by[wsId] or 0) + 1
    t.n = t.n + 1
    if t.n < WS_MAIN_WINDOW then
        return
    end

    local top, topN = 0, 0
    for id, n in pairs(t.by) do
        if n > topN or (n == topN and id < top) then
            top, topN = id, n
        end
        t.by[id] = n / 2
    end
    t.n = WS_MAIN_WINDOW / 2

    local bot = GetPlayerByID(charId)
    if bot and top > 0 and bot:getCharVar('[WB]WsMain') ~= top then
        bot:setCharVar('[WB]WsMain', top)
        local gear  = xi.worldbots.gear
        local state = xi.worldbots.internal and xi.worldbots.internal.getState and xi.worldbots.internal.getState(charId, GetSystemTime())
        if gear and gear.plan and state then
            pcall(gear.plan, bot, charId, state)
        end
    end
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
        local add = math.floor(n + 0.5)
        if add > 0 then
            SetServerVariable(key, GetServerVariable(key) + add)
        end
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

-- Casting breaks Invisible. While a bot has it up and nobody in its party is
-- fighting (it's travelling), every cast is refused - except the cover spells
-- themselves (Sneak/Invisible/Deodorize/Monomi/Tonko), which travel uses to
-- renew its stealth in the right order. Answers CAST_NO_MP: the magic code
-- doesn't back off from that, so the spell is tried again once it's visible.
local CAST_HELD = 2
local COVER_SPELLS = {}
for _, name in ipairs({ 'SNEAK', 'INVISIBLE', 'DEODORIZE', 'MONOMI_ICHI', 'TONKO_ICHI', 'TONKO_NI' }) do
    local id = xi.magic and xi.magic.spell and xi.magic.spell[name]
    if id then
        COVER_SPELLS[id] = true
    end
end

local function partyFighting(bot)
    if bot:isEngaged() then
        return true
    end
    local ok, party = pcall(function() return bot:getParty() end)
    if ok and party then
        local zoneId = bot:getZoneID()
        for _, member in pairs(party) do
            if member:getZoneID() == zoneId and member:isEngaged() then
                return true
            end
        end
    end
    return false
end

function usage.holdsCast(charId, spellId)
    if COVER_SPELLS[spellId] then
        return false
    end
    local bot = GetPlayerByID(charId)
    return bot ~= nil and bot:hasStatusEffect(xi.effect.INVISIBLE) and not partyFighting(bot)
end

if orig.CastBotSpell then
    CastBotSpell = function(charId, spellId, ...)
        if usage.holdsCast(charId, spellId) then
            return CAST_HELD
        end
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
            pcall(tallyWs, charId, used)
        end
        return used
    end
end

return usage
