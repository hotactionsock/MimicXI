-----------------------------------
-- xi.worldbots.merits - spending merit points (level 75).
--
-- At 75, once its EXP bar is full, a bot's EXP becomes limit points and
-- every 10,000 a merit point (charutils::AddExperiencePoints). It spends them
-- the way a player plans merits for their career job:
--   * Every upgrade it could buy next is scored: what one upgrade is worth to
--     the career job (WORTH), divided by what it costs - so the cheap, strong
--     upgrades (job group merits, its weapon skill) come first and the dear
--     ones (attributes) once those are done. Each upgrade a merit already
--     has makes the next one worth a bit less (SPREAD), so points spread out
--     instead of maxing one merit at a time.
--   * It buys the best-scoring one when it has the points, else saves for it
--     (a player saving up for STR doesn't fritter the points on Max MP).
--   * Bots aren't held to the category caps (RaiseBotMerit): in time a bot
--     maxes every merit that does anything for its career job, so no early
--     pick is a wrong one. What matters comes first; what barely matters
--     (Max MP for a Monk) has a FLOOR worth, so it's bought only once
--     everything that matters is done. What does nothing for the job
--     (another job's group merits, skills it can't use) is never bought.
-- Raised through RaiseBotMerit (the merit menu's own checks: cost, the merit's
-- cap, its category's cap) - a stand-in for the Mog House menu.
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.merits = xi.worldbots.merits or {}

local merits = xi.worldbots.merits

local CHECK_EVERY_SEC = 600  -- look at its merit points this often (on a goal pick)
local EFFECT_CAP      = 10   -- upgrades past this don't count at 75 (data/merits.yaml level_caps)
local MAX_HELD        = 30   -- map.MAX_MERIT_POINTS: never save for anything dearer
local SPREAD          = 0.8  -- each upgrade already bought: the next is worth this much as much
local GROUP_WORTH     = 4    -- a job group merit (recasts, job traits, the group 2 spells)
local MAX_RAISES      = 10   -- per check
local FLOOR           = 0.02 -- the worth of a merit that barely matters to the job: bought last

-- Never bought: weapon skill merits and Max Merit are from later eras.
local SKIP_CATEGORY = { WEAPON_SKILLS = true }
local SKIP_MERIT    = { MAX_MERIT = true }

-- The magic skills that matter to each job, by worth per upgrade (2 skill).
local MAGIC_SKILLS =
{
    WHM = { HEALING_MAGIC = 3, ENHANCING_MAGIC = 1.5, DIVINE_MAGIC = 1 },
    BLM = { ELEMENTAL_MAGIC = 3, DARK_MAGIC = 1.5, ENFEEBLING_MAGIC = 1 },
    RDM = { ENFEEBLING_MAGIC = 2.5, ENHANCING_MAGIC = 2, HEALING_MAGIC = 1, ELEMENTAL_MAGIC = 1 },
    SCH = { ELEMENTAL_MAGIC = 2, HEALING_MAGIC = 2, ENHANCING_MAGIC = 1.5, ENFEEBLING_MAGIC = 1, DARK_MAGIC = 1 },
    BRD = { SINGING = 2.5, STRING_INSTRUMENT = 1.5, WIND_INSTRUMENT = 1.5 },
    NIN = { NINJUTSU = 2 },
    BLU = { BLUE_MAGIC = 2.5 },
    DRK = { DARK_MAGIC = 1.5 },
    PLD = { DIVINE_MAGIC = 1, HEALING_MAGIC = 1, ENHANCING_MAGIC = 0.5 },
    SMN = { SUMMONING_MAGIC = 2 },
    GEO = { GEOMANCY = 2, HANDBELL = 1 },
}

-- Defensive skills, by job.
local DEFENSIVE_SKILLS =
{
    PLD = { SHIELD = 2, EVASION = 1 }, NIN = { EVASION = 2, PARRY = 1.5 }, RUN = { PARRY = 2, EVASION = 1 },
    MNK = { GUARD = 1, EVASION = 0.5 }, THF = { EVASION = 1 }, DNC = { EVASION = 1 },
}

local ROLES =
{
    PLD = 'tank', NIN = 'tank', RUN = 'tank',
    WHM = 'healer', SCH = 'healer',
    BLM = 'caster', SMN = 'caster', GEO = 'caster', BRD = 'caster', RDM = 'caster',
}

-- The 'others' category, by role: worth per upgrade.
local OTHERS =
{
    tank   = { ENMITY_INCREASE = 3, ENEMY_CRIT_RATE = 2, SPELL_INTERRUPTION_RATE = 1, CRIT_HIT_RATE = 0.5 },
    healer = { ENMITY_DECREASE = 2.5, SPELL_INTERRUPTION_RATE = 1.5 },
    caster = { ENMITY_DECREASE = 2.5, SPELL_INTERRUPTION_RATE = 1.5 },
    damage = { CRIT_HIT_RATE = 3, ENMITY_DECREASE = 1.5 },
}

-- id -> name for an enum table, built once per table.
local reverse = {}
local function nameOf(tbl, value)
    if tbl == nil then
        return nil
    end

    local map = reverse[tbl]
    if map == nil then
        map = {}
        for name, id in pairs(tbl) do
            map[id] = name
        end

        reverse[tbl] = map
    end

    return map[value]
end

local function jobName(job)
    return nameOf(xi.job, job)
end

-- What one upgrade of this merit is worth to the job (0 = nothing: never
-- bought; FLOOR = bought once everything else is).
local function worth(bot, job, merit, name, category, weights)
    local jname = jobName(job) or ''
    local role  = ROLES[jname] or 'damage'

    -- A job group merit: its own job's only.
    local groupJob = category:match('^(%u+)_GROUP_%d$')
    if groupJob then
        return groupJob == jname and GROUP_WORTH or 0
    end

    -- Merits for some jobs only (combat and magic skills).
    if merit.jobs ~= 0 and bit.band(merit.jobs, bit.lshift(1, job - 1)) == 0 then
        return 0
    end

    if category == 'HP_MP' then
        if name == 'MAX_HP' then
            return (weights.HP or 0.05) * merit.value + (role == 'tank' and 1.5 or 0.5)
        elseif name == 'MAX_MP' then
            return math.max(FLOOR, (weights.MP or 0) * merit.value)
        end
    elseif category == 'ATTRIBUTES' then
        return math.max(FLOOR, (weights[name] or 0) * merit.value)
    end

    local skill = name:match('^(.-)_SKILL$')
    if skill then
        local alias = { GUARDING = 'GUARD', PARRYING = 'PARRY' }
        skill = alias[skill] or skill

        -- The skill of the weapon it fights with - a shooter's bow or gun.
        local weapon = nameOf(xi.skill, bot:getWeaponSkillType(xi.slot.MAIN))
        local shot   = nameOf(xi.skill, bot:getWeaponSkillType(xi.slot.RANGED))
        if (job == xi.job.RNG or job == xi.job.COR) and shot and skill == shot then
            return 1 + (weights.RACC or 1.5) * merit.value
        end

        if skill == weapon then
            if role == 'damage' or role == 'tank' then
                return 1 + (weights.ACC or 1) * merit.value
            end

            return 0.5
        end

        local magic = (MAGIC_SKILLS[jname] or {})[skill]
        if magic then
            return magic
        end

        return (DEFENSIVE_SKILLS[jname] or {})[skill] or FLOOR
    end

    return (OTHERS[role] or {})[name] or FLOOR
end

-- The best upgrade to buy next for the job, or nil.
local function best(bot, job, info)
    local weights = xi.worldbots.gear and xi.worldbots.gear.weightsFor and xi.worldbots.gear.weightsFor(job) or {}
    local pick, pickScore, pickName = nil, 0, nil

    for _, merit in ipairs(info.merits) do
        local name     = nameOf(xi.merit, merit.id)
        local category = nameOf(xi.meritCategory, merit.category) or ''
        if
            name and
            not SKIP_MERIT[name] and
            not SKIP_CATEGORY[category] and
            merit.next > 0 and merit.next <= MAX_HELD and
            merit.count < merit.upgrade and merit.count < EFFECT_CAP
        then
            local w = worth(bot, job, merit, name, category, weights) * SPREAD ^ merit.count
            local score = w / merit.next
            if w > 0 and score > pickScore then
                pick, pickScore, pickName = merit, score, name
            end
        end
    end

    return pick, pickName
end

local function prettyName(name)
    return (name:lower():gsub('_', ' '):gsub('^%l', string.upper):gsub(' (%l)', function(c) return ' ' .. c:upper() end))
end

-- Spends its merit points (at most once every CHECK_EVERY_SEC). Called when
-- it picks a goal - never mid-fight.
function merits.spend(bot, charId, state, now)
    if now < (state.meritsAt or 0) or bot:isEngaged() or GetBotMerits == nil then
        return
    end

    state.meritsAt = now + CHECK_EVERY_SEC

    local info = GetBotMerits(charId)
    if info == nil or info.points == 0 then
        return
    end

    local job = xi.worldbots.jobs.career(bot, charId, state)
    if job == nil or job == 0 then
        return
    end

    for _ = 1, MAX_RAISES do
        local merit, name = best(bot, job, info)
        if merit == nil or info.points < merit.next then
            return -- nothing worth it, or saving up for it
        end

        if not RaiseBotMerit(charId, merit.id) then
            return
        end

        xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'job', 'merit',
            string.format('%s raised a merit: %s (%d)', bot:getName(), prettyName(name), merit.count + 1),
            { merit_id = merit.id, upgrades = merit.count + 1, cost = merit.next })

        info = GetBotMerits(charId)
        if info == nil or info.points == 0 then
            return
        end
    end
end

-- How many merit points it has, and has spent in all (for the capped goals
-- and the website).
function merits.summary(charId)
    local info = GetBotMerits and GetBotMerits(charId)
    if info == nil then
        return 0, 0
    end

    local spent = 0
    for _, merit in ipairs(info.merits) do
        spent = spent + merit.count
    end

    return info.points, spent
end

return merits
