-----------------------------------
-- xi.worldbots.capped - a bot at the level cap on its career job.
--
-- Levelling is done, so its time shifts (each read where that goal is
-- decided):
--   * NM camps for gear, its main progression now: considered more often and
--     more readily (worldbots_nm.lua nm.maybeCamp).
--   * Crafting: a bigger share of its time (worldbots_craft.lua).
--   * City visits: more of them (worldbots.lua pickGoal).
--   * Mentoring: it joins a party of any level from MENTOR_MIN_LEVEL as its
--     one mentor, synced down to the party - it doesn't count towards the
--     party's level range (worldbots_party.lua).
--   * Limit points fill the rest - the camp it'd pick anyway, now worth it
--     for its merits (worldbots_merits.lua).
-- A second career or a subjob to catch up still comes first: that's a job
-- change, decided before any of this (worldbots_jobs.lua).
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.capped = xi.worldbots.capped or {}

local capped = xi.worldbots.capped

capped.LEVEL            = 75
capped.NM_CHECK_SEC     = 5 * 60 -- consider an NM camp this often (15 min levelling)
capped.NM_CHANCE        = 0.9    -- ...this readily (0.5)
capped.CRAFT_TIME_SHARE = 0.20   -- of its online time
capped.HOME_CHANCE      = 0.15   -- a city visit on a goal pick (less town idling at 75)
capped.MENTOR_MIN_LEVEL = 30     -- the lowest party level it mentors
capped.MENTOR_SEEK      = 0.30   -- mentor parties sometimes, leaving plenty of time for Sky & endgame

-- Is this bot capped: on its career job, at the cap (its true level - not
-- what a party has synced it to)?
function capped.isId(charId)
    local career = GetBotCareerJob and GetBotCareerJob(charId) or 0
    local entity = GetPlayerByID(charId)
    if career == 0 or entity == nil or entity:getMainJob() ~= career then
        return false
    end

    local level = GetBotTrueLevel and GetBotTrueLevel(charId) or 0
    if level == nil or level <= 0 then
        level = entity:getMainLvl()
    end

    return level >= capped.LEVEL
end

function capped.is(bot)
    return capped.isId(bot:getID())
end

return capped
