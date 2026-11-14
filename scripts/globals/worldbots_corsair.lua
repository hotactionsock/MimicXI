-----------------------------------
-- xi.worldbots.corsair - a Corsair's Phantom Rolls and Double-Up (COR main
-- or sub), in a fight.
--
-- Which rolls (a main COR keeps ROLLS_MAIN up, a sub one ROLLS_SUB), from the
-- first it knows of each list:
--   1. Corsair's Roll - more EXP (or limit points) for the whole party
--   2. by the party: mostly melee - Chaos, Samurai, Fighter's, Hunter's;
--      mostly casters - Warlock's, Wizard's; then Corsair's
--   (solo: Corsair's, then the melee list)
-- A roll reaches its whole party within 20 yalms (SetBotAbilityTargets), so a
-- Corsair shooting from range still rolls for the melee.
-- Lucky and unlucky numbers come from each roll's own power table
-- (job_utils/corsair.lua rollData): lucky = its peak, unlucky = its dip.
--
-- Double-Up, while the window is open (DOUBLE_UP_CHANCE), on the total so far
-- (the engine's corsairRollTotal):
--   * stop on 11 or the lucky number
--   * double up on the unlucky number, if it's 7 or less (bust risk at most 1 in 6)
--   * double up on anything up to 5 (no bust possible)... and on 6, unless 6
--     is lucky (1 in 6 to bust - worth it for a better number)
--   * otherwise keep it
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.corsair = xi.worldbots.corsair or {}

local corsair = xi.worldbots.corsair

local ROLLS_MAIN    = 2
local ROLLS_SUB     = 1
local SETTLE_SEC    = 2  -- not in the first seconds of a fight
local DOUBLE_UP_MAX = 6  -- double up at or below this (unless it's lucky)

local ja = xi.jobAbility

local CASTER_JOBS =
{
    [xi.job.WHM] = true, [xi.job.BLM] = true, [xi.job.SCH] = true, [xi.job.SMN] = true,
    [xi.job.GEO] = true, [xi.job.RDM] = true, [xi.job.BRD] = true,
}

local function rollList(names)
    local out = {}
    for _, name in ipairs(names) do
        if ja[name] then
            table.insert(out, ja[name])
        end
    end

    return out
end

local MELEE_ROLLS  = nil
local CASTER_ROLLS = nil
local EXP_ROLL     = nil

-- Lucky / unlucky by roll ability id, from the power tables.
local numbers = {}
local function luckOf(abilityId)
    if numbers[abilityId] then
        return numbers[abilityId]
    end

    local data = xi.job_utils and xi.job_utils.corsair and xi.job_utils.corsair.rollData and
        xi.job_utils.corsair.rollData[abilityId]
    local lucky, unlucky = 0, 0
    if data and data.powers then
        local best, worst = -math.huge, math.huge
        for n = 1, 10 do
            local p = data.powers[n] or 0
            if p > best then
                best, lucky = p, n
            end

            if n >= 2 and p < worst then
                worst, unlucky = p, n
            end
        end
    end

    numbers[abilityId] = { lucky = lucky, unlucky = unlucky, effect = data and data.effect }
    return numbers[abilityId]
end

local function readyAbilities(charId)
    local ready, known = {}, {}
    for _, ability in ipairs(GetBotAbilities(charId) or {}) do
        known[ability.id] = true
        if ability.ready then
            ready[ability.id] = true
        end
    end

    return ready, known
end

local function partyMix(bot, charId)
    local melee, casters, size = 0, 0, 0
    for _, m in ipairs(GetBotParty(charId) or {}) do
        size = size + 1
        if CASTER_JOBS[m.mainJob] then
            casters = casters + 1
        else
            melee = melee + 1
        end
    end

    return melee, casters, size
end

-- The rolls it wants up, best first (ability ids it knows).
local function wantedRolls(bot, charId, known)
    MELEE_ROLLS  = MELEE_ROLLS or rollList({ 'CHAOS_ROLL', 'SAMURAI_ROLL', 'FIGHTERS_ROLL', 'HUNTERS_ROLL' })
    CASTER_ROLLS = CASTER_ROLLS or rollList({ 'WARLOCKS_ROLL', 'WIZARDS_ROLL' })
    EXP_ROLL     = EXP_ROLL or ja.CORSAIRS_ROLL

    local melee, casters = partyMix(bot, charId)
    local second = casters > melee and CASTER_ROLLS or MELEE_ROLLS

    local list, used = {}, {}
    local function add(id)
        if id and known[id] and not used[id] then
            table.insert(list, id)
            used[id] = true
        end
    end

    add(EXP_ROLL)
    for _, id in ipairs(second) do
        add(id)
    end

    for _, id in ipairs(MELEE_ROLLS) do
        add(id)
    end

    return list
end

local function prettyName(abilityId)
    for name, id in pairs(ja) do
        if id == abilityId then
            return (name:lower():gsub('_', ' '):gsub('^%l', string.upper):gsub(' (%l)', function(c) return ' ' .. c:upper() end))
        end
    end

    return 'a roll'
end

-- Its party within reach (itself included), for a roll to reach them all
-- (SetBotAbilityTargets - not only who stands within the roll's 8 yalms).
local REACH = 20
local function partyIds(bot, charId)
    local ids = { charId }
    for _, m in ipairs(GetBotParty(charId) or {}) do
        if m.charId ~= charId and not m.dead and m.zoneId == bot:getZoneID() then
            local dx, dz = m.x - bot:getXPos(), m.z - bot:getZPos()
            if math.sqrt(dx * dx + dz * dz) <= REACH then
                table.insert(ids, m.charId)
            end
        end
    end

    return ids
end

local function use(bot, charId, abilityId, message)
    local area = SetBotAbilityTargets ~= nil -- rolls and Double-Up alike
    if area then
        SetBotAbilityTargets(charId, abilityId, partyIds(bot, charId))
    end

    if not UseBotAbility(charId, abilityId) then
        if area then
            SetBotAbilityTargets(charId, abilityId, {})
        end

        return false
    end

    xi.worldbots.log.event(bot, xi.worldbots.log.DETAIL, 'combat', 'corsair', message, { ability_id = abilityId })
    return true
end

-- Double-Up or keep the roll in the open window. True if it doubled up.
local function tryDoubleUp(bot, charId, state, ready)
    local c = state.corsair
    if c == nil or c.rollId == nil or not bot:hasStatusEffect(xi.effect.DOUBLE_UP_CHANCE) then
        return false
    end

    local total = bot:getLocalVar('corsairRollTotal')
    local luck  = luckOf(c.rollId)
    if total <= 0 or total >= 11 or total == luck.lucky then
        return false
    end

    local again = (total == luck.unlucky and total <= 7) or total <= DOUBLE_UP_MAX
    if again and ready[ja.DOUBLE_UP] then
        return use(bot, charId, ja.DOUBLE_UP,
            string.format('%s doubled up on %s (%d%s)', bot:getName(), prettyName(c.rollId), total,
                total == luck.unlucky and ', unlucky' or ''))
    end

    return false
end

-- Every Phantom Roll is a learned ability (abilities.addType 8): a player
-- learns it by using that job's die (Warrior Die = Fighter's Roll, ...). Bots
-- can't buy or farm dice, so a Corsair learns each roll once its Corsair level
-- reaches the roll's level - the level it can use it at (main or sub).
local ROLL_LEVELS =
{
    { 'CORSAIRS_ROLL',  5 }, { 'NINJA_ROLL',   8 }, { 'HUNTERS_ROLL',  11 }, { 'CHAOS_ROLL',    14 },
    { 'MAGUSS_ROLL',   17 }, { 'HEALERS_ROLL', 20 }, { 'DRACHEN_ROLL', 23 }, { 'CHORAL_ROLL',   26 },
    { 'MONKS_ROLL',    31 }, { 'BEAST_ROLL',   34 }, { 'SAMURAI_ROLL', 34 }, { 'EVOKERS_ROLL',  40 },
    { 'ROGUES_ROLL',   43 }, { 'WARLOCKS_ROLL', 46 }, { 'FIGHTERS_ROLL', 49 }, { 'PUPPET_ROLL',  52 },
    { 'GALLANTS_ROLL', 55 }, { 'WIZARDS_ROLL', 58 }, { 'DANCERS_ROLL', 61 }, { 'SCHOLARS_ROLL', 64 },
    { 'NATURALISTS_ROLL', 67 }, { 'RUNEISTS_ROLL', 70 },
}

-- Teaches it the rolls its Corsair level has reached. Out of combat (upkeep).
function corsair.learnRolls(bot)
    local level = 0
    if bot:getMainJob() == xi.job.COR then
        level = bot:getMainLvl()
    elseif bot:getSubJob() == xi.job.COR then
        level = bot:getSubLvl()
    end

    for _, entry in ipairs(ROLL_LEVELS) do
        local id = ja[entry[1]]
        if id and level >= entry[2] and not bot:hasLearnedAbility(id) then
            bot:addLearnedAbility(id)
            xi.worldbots.log.event(bot, xi.worldbots.log.DETAIL, 'progress', 'learned_roll',
                string.format('%s learned %s', bot:getName(), prettyName(id)), { ability_id = id })
        end
    end
end

-- True if it rolled or doubled up (one per action check).
function corsair.act(bot, charId, state, now)
    local main = bot:getMainJob() == xi.job.COR
    if not main and bot:getSubJob() ~= xi.job.COR then
        return false
    end

    if now - (state.engagedAt or now) < SETTLE_SEC then
        return false
    end

    state.corsair = state.corsair or {}
    local ready, known = readyAbilities(charId)

    if tryDoubleUp(bot, charId, state, ready) then
        return true
    end

    -- A new roll: the first wanted one that isn't up (nor busted).
    local active, max = 0, main and ROLLS_MAIN or ROLLS_SUB
    local wanted = wantedRolls(bot, charId, known)
    for _, id in ipairs(wanted) do
        local effect = luckOf(id).effect
        if effect and bot:hasStatusEffect(effect) then
            active = active + 1
        end
    end

    -- (A roll it chose to keep doesn't hold the next one back: rolling again
    -- just closes the Double-Up window.)
    if active >= max then
        return false
    end

    for _, id in ipairs(wanted) do
        local luck = luckOf(id)
        if luck.effect and not bot:hasStatusEffect(luck.effect) and ready[id] then
            if use(bot, charId, id, string.format('%s rolled %s (lucky %d, unlucky %d)', bot:getName(), prettyName(id), luck.lucky, luck.unlucky)) then
                state.corsair.rollId = id
                return true
            end

            break -- Phantom Roll shares one recast
        end
    end

    return false
end

return corsair
