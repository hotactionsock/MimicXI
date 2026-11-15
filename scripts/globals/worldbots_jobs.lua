-----------------------------------
-- xi.worldbots.jobs - which jobs a world bot plays (Phase 3).
--
-- Every bot has one CAREER job: the main job it works towards for life
-- (world_bots.career_job). Other jobs are only played in service of it:
--   * A new character can only start on a basic job (WAR, MNK, WHM, BLM, RDM,
--     THF). A bot whose career is an advanced job first levels one of its
--     FEEDERS (a basic job) to 30, then unlocks its career job and switches
--     to it at level 1.
--   * At 18 it unlocks subjobs, then uses the best subjob for its career by
--     widely used metas (SUBJOB_META). Advanced subjobs get unlocked once it
--     has any job at 30.
--   * When its subjob falls more than SUB_LAG levels behind half its main
--     level, it switches main to the subjob and levels that for a while, then
--     switches back - like a player catching up their sub.
-- Unlocks are instant for now: stand-ins for the unlock quests, which bots
-- will do themselves in the Quests & Content phase.
--
-- Job changes happen at a Mog House entrance in a home city (ChangeBotJobs),
-- as a 'jobs' goal in xi.worldbots: travel home, walk to the Mog House, change.
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.jobs = xi.worldbots.jobs or {}

local jobs = xi.worldbots.jobs

local ADVANCED_UNLOCK_LEVEL = 30 -- any job at this level unlocks advanced jobs
local SUBJOB_UNLOCK_LEVEL   = 18 -- main level that unlocks subjobs
local SUB_LAG               = 3  -- level the subjob once it's this far below half the main level...
local SUB_CATCH_UP          = 1  -- ...until it's this far above half the main level
local SUB_MIN_MAIN_LEVEL    = 20 -- don't detour to level a subjob before the main is this high

local BASIC_JOBS = { 'WAR', 'MNK', 'WHM', 'BLM', 'RDM', 'THF' }

-- Careers bots are given, by weight - a playerbase where damage dealers are
-- the most common, then healers and support, and tanks the rarest. Basic
-- jobs are every bit as strong as advanced ones and stay as popular (7-10%
-- each); advanced jobs make up about half of all careers:
--   damage  WAR MNK THF BLM DRK SAM DRG DNC BLU RNG  60  (55%)
--   healer  WHM SCH                              17  (16%)
--   support RDM BRD COR                          17  (16%)
--   tank    PLD NIN RUN                          15  (14%)
-- 0 = not handed out: jobs whose core the bot AI can't play yet (GEO's
-- bubbles) - they'd be dead weight in a party. Pet jobs play through
-- worldbots_pets.lua (wyvern, avatars, jug pets/Charm, automaton).
local CAREER_WEIGHTS =
{
    WAR = 8, MNK = 8, THF = 7, BLM = 8, DRK = 6, SAM = 6, DRG = 5, DNC = 4, BLU = 4,
    WHM = 11, SCH = 6,
    RDM = 8, BRD = 5, COR = 4,
    PLD = 6, NIN = 5, RUN = 4,
    RNG = 4,
    SMN = 4, GEO = 0, BST = 4, PUP = 3,
}

-- The basic jobs that can be levelled to 30 before an advanced career
-- unlocks, best first: jobs the career will want as a subjob, so the levels
-- aren't wasted. Every basic job feeds some advanced careers, so a bot can
-- take one up from whatever it's already playing.
local FEEDERS =
{
    PLD = { 'WAR', 'WHM' },        NIN = { 'WAR', 'THF' },        DRK = { 'WAR', 'BLM' },
    SAM = { 'WAR', 'MNK' },        DRG = { 'WAR', 'MNK' },        RUN = { 'WAR', 'RDM' },
    DNC = { 'THF' },               BLU = { 'BLM', 'RDM' },        COR = { 'THF', 'RDM' },
    BRD = { 'WHM', 'RDM' },        SCH = { 'RDM', 'WHM', 'BLM' },
    SMN = { 'WHM', 'BLM' },        GEO = { 'RDM', 'BLM', 'WHM' }, RNG = { 'WAR', 'THF' },
    BST = { 'WAR', 'THF', 'WHM' }, PUP = { 'WAR', 'MNK', 'THF' },
}

-- A new bot (highest job below this) picks from every career - few levels
-- are lost changing feeder. Past it, only careers its current job feeds.
local OPEN_CAREER_LEVEL = 10

-- Once per bot: a career chosen under the old weights (almost always a basic
-- job) is re-rolled under these, if the bot hasn't reached 30 on any job yet -
-- from careers its current job feeds, so no levels are lost.
local CAREER_REROLL_VAR     = '[WB]CareerRoll'
local CAREER_REROLL_VERSION = 1

-- A second main job. Once its career reaches SECOND_CAREER_LEVEL, a bot may
-- (SECOND_CAREER_CHANCE, decided once) take up a second main job that wears
-- most of the same gear (GEAR_SHARE, from the item data), so one set of gear
-- serves both. It levels it alongside the career: once the second job
-- trails by more than SECOND_LAG levels it plays it until it's within
-- SECOND_CATCH_UP, then goes back. Its basic feeder often qualifies, so
-- those 30 levels count.
local SECOND_CAREER_LEVEL  = 30
local SECOND_CAREER_CHANCE = 0.6
local SECOND_LAG           = 10
local SECOND_CATCH_UP      = 4
local SECOND_CAREER_VAR    = '[WB]Career2' -- 0 undecided, a job id, or NO_SECOND
local NO_SECOND            = 99

-- The jobs that can wear most of a job's armour, with the share (%) of its
-- armour they can wear: from item_equipment (head/body/hands/legs/feet,
-- levels 1-75, worn by 2-12 jobs - leaving out job-only pieces like
-- artifact armour and near-universal ones). Top three handed-out jobs each.
local GEAR_SHARE =
{
    WAR = { DRK = 83, PLD = 78, SAM = 48 }, PLD = { WAR = 86, DRK = 86, SAM = 46 },
    DRK = { WAR = 89, PLD = 83, SAM = 51 }, DRG = { DRK = 76, WAR = 72, PLD = 68 },
    SAM = { NIN = 59, WAR = 52, DRK = 52 }, NIN = { SAM = 83, MNK = 61, WAR = 35 },
    MNK = { SAM = 77, NIN = 74, RUN = 32 }, RUN = { RDM = 55, DRG = 53, BLU = 52 },
    THF = { DNC = 66, RUN = 62, COR = 55 }, DNC = { THF = 96, RUN = 82, NIN = 56 },
    COR = { THF = 73, RUN = 45, DNC = 44 }, BLU = { RDM = 88, RUN = 64, PLD = 47 },
    RDM = { BLU = 68, RUN = 52, BLM = 44 }, WHM = { BLM = 72, BRD = 67, RDM = 60 },
    BLM = { RDM = 73, WHM = 70, SCH = 70 }, SCH = { BLM = 96, WHM = 77, RDM = 69 },
    BRD = { RDM = 69, WHM = 63, BLM = 51 },
}

-- Preferred subjobs per main job, best first (the first one available is used).
local SUBJOB_META =
{
    WAR = { 'SAM', 'NIN', 'MNK' },
    MNK = { 'WAR', 'SAM', 'NIN' },
    WHM = { 'BLM', 'RDM', 'SCH' },
    BLM = { 'WHM', 'RDM', 'SCH' },
    RDM = { 'WHM', 'BLM', 'NIN' },
    THF = { 'NIN', 'WAR', 'DNC' },
    PLD = { 'WAR', 'NIN', 'RDM' },
    DRK = { 'SAM', 'WAR' },
    BST = { 'WHM', 'NIN', 'DNC' },
    BRD = { 'WHM', 'RDM', 'NIN' },
    RNG = { 'WAR', 'SAM', 'NIN' },
    SAM = { 'WAR', 'DNC' },
    NIN = { 'WAR', 'DNC' },
    DRG = { 'SAM', 'WAR' },
    SMN = { 'WHM', 'RDM', 'SCH' },
    BLU = { 'WAR', 'NIN', 'DNC' },
    COR = { 'NIN', 'RNG', 'WAR' },
    PUP = { 'WAR', 'DNC', 'WHM' },
    DNC = { 'WAR', 'NIN', 'SAM' },
    SCH = { 'RDM', 'WHM', 'BLM' },
    GEO = { 'RDM', 'WHM', 'BLM' },
    RUN = { 'WAR', 'NIN', 'SAM' },
}

local function jobId(name)
    return xi.job[name]
end

local function isBasic(job)
    for _, name in ipairs(BASIC_JOBS) do
        if jobId(name) == job then
            return true
        end
    end

    return false
end

local function jobName(job)
    for name, id in pairs(xi.job) do
        if id == job then
            return name
        end
    end

    return nil
end

-- The basic job ids that feed career (just itself for a basic job).
local function feedersOf(career)
    if isBasic(career) then
        return { career }
    end

    local result = {}
    for _, name in ipairs(FEEDERS[jobName(career)] or { 'WAR' }) do
        table.insert(result, jobId(name))
    end

    return result
end

-- The feeder this bot levels for career: the one it's playing if it's one,
-- else the one it has most levels in, else the best fit.
local function feederFor(career, info)
    local options = feedersOf(career)
    if info then
        local best, bestLevel = nil, 0
        for _, id in ipairs(options) do
            if id == info.mainJob then
                return id
            end

            local level = info.levels[id] or 0
            if level > bestLevel then
                best, bestLevel = id, level
            end
        end

        if best then
            return best
        end
    end

    return options[1]
end

local function feeds(career, job)
    for _, id in ipairs(feedersOf(career)) do
        if id == job then
            return true
        end
    end

    return false
end

-- Weighted pick among careers: all of them (open), or only those the job the
-- bot is already playing feeds, so its levels count towards the career. In
-- the second case an advanced career's weight is shared among its feeders -
-- it can be reached from each of them - so a basic job that feeds many
-- careers doesn't lose most of its own players to them.
local function pickCareer(currentMain, open)
    local total, choices = 0, {}

    for name, weight in pairs(CAREER_WEIGHTS) do
        local id = jobId(name)
        if id and weight > 0 and (open or feeds(id, currentMain)) then
            if not open then
                weight = weight / #feedersOf(id)
            end

            total = total + weight
            table.insert(choices, { id = id, weight = weight })
        end
    end

    if total == 0 then
        return currentMain
    end

    local roll = math.randomFloat(0, total)
    for _, choice in ipairs(choices) do
        roll = roll - choice.weight
        if roll <= 0 then
            return choice.id
        end
    end

    return choices[#choices].id
end

local function highestLevel(info)
    local best = 0
    for _, level in pairs(info.levels) do
        best = math.max(best, level)
    end

    return best
end

-- The bot's career job, chosen (and saved) the first time it's asked for.
function jobs.career(bot, charId, state)
    if state.careerJob then
        return state.careerJob
    end

    local career = GetBotCareerJob(charId)
    local info   = GetBotJobInfo(charId)
    local high   = info and highestLevel(info) or 0

    if career == 0 then
        career = pickCareer(bot:getMainJob(), high < OPEN_CAREER_LEVEL)
        SetBotCareerJob(charId, career)
        xi.worldbots.log.career(bot, career)
        bot:setCharVar(CAREER_REROLL_VAR, CAREER_REROLL_VERSION)
    elseif bot:getCharVar(CAREER_REROLL_VAR) < CAREER_REROLL_VERSION then
        bot:setCharVar(CAREER_REROLL_VAR, CAREER_REROLL_VERSION)
        if isBasic(career) and info and high < ADVANCED_UNLOCK_LEVEL then
            local rolled = pickCareer(bot:getMainJob(), high < OPEN_CAREER_LEVEL)
            if rolled ~= career then
                career = rolled
                SetBotCareerJob(charId, career)
                xi.worldbots.log.career(bot, career)
            end
        end
    end

    state.careerJob = career
    return career
end

-- Unlocks job if it's locked and the bot qualifies (any job at 30 for an
-- advanced job; basic jobs are always open). True if usable afterwards.
local function ensureUnlocked(charId, info, job)
    if info.unlocked[job] then
        return true
    end

    if isBasic(job) or highestLevel(info) >= ADVANCED_UNLOCK_LEVEL then
        if UnlockBotJob(charId, job) then
            info.unlocked[job] = true
            info.levels[job]   = math.max(info.levels[job] or 0, 1)
            return true
        end
    end

    return false
end

-- The bot's second main job (0 = none), decided once its career reaches
-- SECOND_CAREER_LEVEL: a gear-sharing job, weighted by how much gear they
-- share and career popularity, and up to double for one it has already
-- levelled (often its feeder).
local function secondCareer(bot, charId, state, info, career)
    if state.secondJob then
        return state.secondJob
    end

    local saved = bot:getCharVar(SECOND_CAREER_VAR)
    if saved == NO_SECOND then
        state.secondJob = 0
        return 0
    elseif saved > 0 then
        state.secondJob = saved
        return saved
    end

    if (info.levels[career] or 0) < SECOND_CAREER_LEVEL then
        return 0 -- not yet: ask again later
    end

    local choice = 0
    if math.random() < SECOND_CAREER_CHANCE then
        local total, options = 0, {}
        for name, share in pairs(GEAR_SHARE[jobName(career)] or {}) do
            local id     = jobId(name)
            local weight = CAREER_WEIGHTS[name] or 0
            if id and id ~= career and weight > 0 then
                weight = weight * share / 100 * (1 + math.min(info.levels[id] or 0, 30) / 30) -- up to x2 if levelled
                total  = total + weight
                table.insert(options, { id = id, weight = weight })
            end
        end

        local roll = math.randomFloat(0, total)
        for _, option in ipairs(options) do
            roll = roll - option.weight
            if roll <= 0 then
                choice = option.id
                break
            end
        end

        if choice == 0 and #options > 0 then
            choice = options[#options].id
        end
    end

    bot:setCharVar(SECOND_CAREER_VAR, choice ~= 0 and choice or NO_SECOND)
    if choice ~= 0 then
        xi.worldbots.log.secondCareer(bot, choice, career)
    end

    state.secondJob = choice
    return choice
end

-- Best usable subjob for main from the meta list (unlocking it if allowed).
local function bestSubjob(charId, info, main)
    -- A hand-to-hand weapon in the bag that would out-damage its usual
    -- weapons with Martial Arts behind it: /MNK. (Judged for the job it's
    -- playing now - the engine weighs its actual weapons.)
    local mnk = jobId('MNK')
    if
        main ~= mnk and
        main == info.mainJob and
        IsBotHandToHandFavoured(charId) and
        ensureUnlocked(charId, info, mnk)
    then
        return mnk
    end

    -- Dual wielders without the trait of their own sub a job that has it
    -- (worldbots_gear.lua): Ninja (Dual Wield at sub level 10), Thief (15 -
    -- this server gives THF Dual Wield at 15, sql/traits.sql) or Dancer (20).
    local meta = SUBJOB_META[jobName(main)] or {}
    local bot  = GetPlayerByID(charId)
    if main == jobId('WAR') then
        meta = { 'NIN', 'THF', 'DNC', 'SAM', 'MNK' }
    elseif main == jobId('RNG') then
        meta = { 'NIN', 'DNC', 'WAR', 'SAM' }
    elseif main == jobId('BLU') then
        meta = { 'NIN', 'THF', 'WAR', 'DNC' }
    end

    for _, name in ipairs(meta) do
        local id = jobId(name)
        if id and id ~= main and ensureUnlocked(charId, info, id) then
            return id
        end
    end

    return 0
end

-- What the bot should be playing: { main, sub } (0 = none/keep).
local function desiredJobs(bot, charId, state)
    local info = GetBotJobInfo(charId)
    if info == nil then
        return nil
    end

    local career = jobs.career(bot, charId, state)

    -- 0. Jobs its sponsor or campaign insists on (worldbots_campaign.lua) -
    -- if it can play them: an advanced job needs any job at 30 first.
    local override = xi.worldbots.campaign and xi.worldbots.campaign.jobOverride(bot)
    if override and ensureUnlocked(charId, info, override.main) then
        if not info.subjobUnlocked and (info.levels[override.main] or 0) >= SUBJOB_UNLOCK_LEVEL and UnlockBotJob(charId, 0) then
            info.subjobUnlocked = true
        end

        local sub = 0
        if info.subjobUnlocked then
            sub = override.sub ~= 0 and override.sub or bestSubjob(charId, info, override.main)
            if sub ~= 0 and not ensureUnlocked(charId, info, sub) then
                sub = bestSubjob(charId, info, override.main)
            end
        end

        return { main = override.main, sub = sub, info = info }
    end

    -- 1. Main: the career once unlocked, otherwise its feeder basic job.
    local main = career
    if not ensureUnlocked(charId, info, career) then
        main = feederFor(career, info)
    end

    -- 1b. A second main job: play it while it trails the career too far
    -- (keep going once started, until it's caught up). Only decided from the
    -- career or the second job itself - a subjob being levelled finishes first.
    if main == career then
        local second = secondCareer(bot, charId, state, info, career)
        if
            second ~= 0 and
            (info.mainJob == career or info.mainJob == second) and
            ensureUnlocked(charId, info, second)
        then
            local careerLevel = info.levels[career] or 0
            local secondLevel = info.levels[second] or 0
            local catchingUp  = info.mainJob == second and secondLevel < careerLevel - SECOND_CATCH_UP
            if catchingUp or secondLevel < careerLevel - SECOND_LAG then
                -- With the best subjob it already has: no detour to level one
                -- for a job it's only catching up.
                local sub, subLevel = 0, 0
                if info.subjobUnlocked then
                    for _, name in ipairs(SUBJOB_META[jobName(second)] or {}) do
                        local id = jobId(name)
                        if id and id ~= second and info.unlocked[id] and (info.levels[id] or 0) > subLevel then
                            sub, subLevel = id, info.levels[id]
                        end
                    end
                end

                return { main = second, sub = sub, info = info, levellingSecond = true }
            end
        end
    end

    -- 2. Subjobs unlock at 18 on the main.
    if
        not info.subjobUnlocked and
        (info.levels[main] or 0) >= SUBJOB_UNLOCK_LEVEL
    then
        if UnlockBotJob(charId, 0) then
            info.subjobUnlocked = true
        end
    end

    if not info.subjobUnlocked then
        return { main = main, sub = 0, info = info }
    end

    local sub = bestSubjob(charId, info, main)
    if sub == 0 then
        return { main = main, sub = 0, info = info }
    end

    -- 3. Subjob levelling: if it lags too far behind half the main level, play
    -- it as main until it catches up (keep going if already doing so).
    local mainLevel = info.levels[main] or 0
    local subLevel  = info.levels[sub] or 0
    local target    = math.floor(mainLevel / 2)

    if mainLevel >= SUB_MIN_MAIN_LEVEL then
        local levellingSub = info.mainJob == sub and subLevel < target + SUB_CATCH_UP
        local lagging      = subLevel < target - SUB_LAG

        if levellingSub or lagging then
            -- Play the subjob, supported by the best sub it can use (often the main).
            local supportSub = bestSubjob(charId, info, sub)
            return { main = sub, sub = supportSub, info = info, levellingSub = true }
        end
    end

    return { main = main, sub = sub, info = info }
end

-- Called when the bot picks a new goal. Returns { main, sub } if it should go
-- and change jobs, or nil if it's already playing the right ones.
function jobs.plan(bot, charId, state)
    local want = desiredJobs(bot, charId, state)
    if want == nil then
        return nil
    end

    local info = want.info
    if info.mainJob == want.main and (want.sub == 0 or info.subJob == want.sub) then
        return nil
    end

    return { main = want.main, sub = want.sub }
end

-- The subjob it would play under main (0 = none): for a job change it didn't
-- plan itself (worldbots_bcnm.lua: changing job to fill a battlefield slot).
function jobs.subFor(charId, main)
    local info = GetBotJobInfo(charId)
    if info == nil or not info.subjobUnlocked then
        return 0
    end

    return bestSubjob(charId, info, main)
end

-- At the Mog House: make the change. True if anything changed.
function jobs.apply(charId, want)
    local info = GetBotJobInfo(charId)
    if info == nil then
        return false
    end

    local main = info.mainJob ~= want.main and want.main or 0
    local sub  = (want.sub ~= 0 and info.subJob ~= want.sub) and want.sub or 0

    -- A sub equal to the new main is swapped by the handler; set main first.
    return ChangeBotJobs(charId, main, sub)
end

-- For !worldbot jobs.
function jobs.describe(bot, charId, state)
    local info = GetBotJobInfo(charId)
    if info == nil then
        return nil
    end

    local career = jobs.career(bot, charId, state)
    local second = secondCareer(bot, charId, state, info, career)
    local levels = {}
    for job, level in pairs(info.levels) do
        if level > 0 then
            table.insert(levels, string.format('%s %d', jobName(job) or tostring(job), level))
        end
    end

    table.sort(levels)

    return string.format('career %s%s - playing %s/%s - subjob %s - %s',
        jobName(career) or '?',
        second ~= 0 and (' + ' .. (jobName(second) or '?')) or '',
        jobName(info.mainJob) or '?',
        jobName(info.subJob) or '-',
        info.subjobUnlocked and 'unlocked' or 'locked',
        table.concat(levels, ', '))
end

return jobs
