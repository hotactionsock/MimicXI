-----------------------------------
-- xi.worldbots.cheer - a cheer from the website (asked for 2026-12-03):
-- +50 max HP for an hour, each cheer starting the hour again.
--
-- The website (tools/web_creator/wallet.py) sends `!worldbot cheer <charid>
-- <until>` when the bot is online; when it's resting it saves the char var
-- [WB]CheerUntil instead, and cheer.keep - called once a minute for every
-- bot (worldbots.lua, with the Signet check) - puts the buff back on: at
-- log-in, and after a death or anything else that took it off.
--
-- The buff is the game's own Max HP Boost (it shows as a status icon), told
-- apart from any other source of it by its subType.
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.cheer = xi.worldbots.cheer or {}

local cheer = xi.worldbots.cheer

cheer.VAR     = '[WB]CheerUntil'
cheer.HP      = 50
cheer.SUBTYPE = 7707 -- (marks the Max HP Boost as a cheer's)

local function ours(effect)
    return effect ~= nil and effect:getSubType() == cheer.SUBTYPE
end

-- Puts the buff on for what's left of the cheer (refresh: the old one off first).
local function apply(bot, untilTs, refresh)
    local now = GetSystemTime()
    if untilTs <= now or bot:isDead() then
        return false
    end

    local effect = bot:getStatusEffect(xi.effect.MAX_HP_BOOST)
    if effect ~= nil then
        if not ours(effect) then
            return false -- (a Max HP Boost from something else: leave it be)
        end
        if not refresh then
            return true
        end
        bot:delStatusEffectSilent(xi.effect.MAX_HP_BOOST)
    end

    bot:addStatusEffect(xi.effect.MAX_HP_BOOST, {
        power    = 0,
        subPower = cheer.HP,
        subType  = cheer.SUBTYPE,
        duration = untilTs - now,
        origin   = bot,
    })
    return true
end

-- Once a minute per bot: the buff on while a cheer lasts.
function cheer.keep(bot)
    local untilTs = bot:getCharVar(cheer.VAR)
    if untilTs == 0 then
        return
    end
    if untilTs <= GetSystemTime() then
        bot:setCharVar(cheer.VAR, 0)
        return
    end
    apply(bot, untilTs, false)
end

-- A cheer now (the website's command). True if the buff went on.
function cheer.give(charId, untilTs)
    local bot = GetPlayerByID(charId)
    if bot == nil then
        SetCharVar(charId, cheer.VAR, untilTs) -- (resting after all: at log-in)
        return false
    end
    bot:setCharVar(cheer.VAR, untilTs)
    local ok = apply(bot, untilTs, true)
    if ok then
        bot:addHP(cheer.HP)
    end
    return ok
end

