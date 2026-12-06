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
local JOB_FLAP_SEC          = 1800 -- never change back to the job it left within this long (unless called to)

local BASIC_JOBS = { 'WAR', 'MNK', 'WHM', 'BLM', 'RDM', 'THF' }

-- Careers bots are given, by weight - a playerbase where damage dealers are
-- the most common, then healers and support, and tanks the rarest. Basic
-- jobs are every bit as strong as advanced ones and stay as popular (7-10%
-- each); advanced jobs make up about half of all careers:
--   damage  WAR MNK THF BLM DRK SAM DRG DNC BLU RNG  60  (55%)
--   healer  WHM SCH                              17  (16%)
--   support RDM BRD COR GEO                      21  (18%)
--   tank    PLD NIN RUN                          15  (14%)
-- 0 = not handed out: jobs whose core the bot AI can't play yet - they'd be
-- dead weight in a party. Pet jobs play through worldbots_pets.lua (wyvern,
-- avatars, jug pets/Charm, automaton); GEO's colures and luopan through
-- worldbots_geo.lua.
local CAREER_WEIGHTS =
{
    WAR = 8, MNK = 8, THF = 7, BLM = 8, DRK = 6, SAM = 6, DRG = 5, DNC = 4, BLU = 4,
    WHM = 11, SCH = 6,
    RDM = 8, BRD = 5, COR = 4,
    PLD = 6, NIN = 5, RUN = 4,
    RNG = 4,
    SMN = 4, GEO = 4, BST = 4, PUP = 3,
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
local ROLE_FILL_VAR        = '[WB]RoleFillJob' -- job id being levelled to 75 to fill an endgame LS role shortage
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

-- Mains (endgame plan, docs/worldbots-endgame-plan.md section 1): a bot plays
-- a small cluster of 2-5 MAIN jobs - its career first, then 1-4 more chosen
-- once, by one of three styles:
--   preference - more jobs in the role its career is in (likes dealing damage:
--                WAR, DRK, SAM...)
--   gear       - jobs that wear its career's armour (GEAR_SHARE: SAM/NIN/MNK)
--   random     - any handed-out jobs
-- A second career it already had is kept as one of them. Each extra main is
-- levelled once it trails the career by MAIN_LAG, until within MAIN_CATCH_UP
-- (the furthest behind first). Kept as char vars: MAINS_VAR (the extra mains
-- packed 5 bits each, MAINS_STYLE_VAR the style).
local MAINS_VAR          = '[WB]Mains'
local MAINS_STYLE_VAR    = '[WB]MainStyle'
local MAINS_COUNT_WEIGHT = { [2] = 35, [3] = 35, [4] = 20, [5] = 10 } -- mains in all, career included
local MAINS_STYLES       = { { 'preference', 40 }, { 'gear', 35 }, { 'random', 25 } }
local MAINS_STYLE_ID     = { preference = 1, gear = 2, random = 3 }
local MAIN_LAG           = 10
local MAIN_CATCH_UP      = 4
local MAINS_LEVEL        = 30 -- extra mains are levelled once the career is this high

-- Subjobs its sponsor wants levelled (the website's Career group): packed 5
-- bits each like MAINS_VAR, each kept at half the main level up to
-- SPONSOR_SUB_LEVEL (37 - a full sub for a 75 main).
local SPONSOR_SUBS_VAR  = '[WB]Subs'
local SPONSOR_SUB_LEVEL = 37

-- Roles, for the "preference" style (as CAREER_WEIGHTS groups them).
local ROLE_OF =
{
    WAR = 'damage', MNK = 'damage', THF = 'damage', BLM = 'damage', DRK = 'damage', SAM = 'damage',
    DRG = 'damage', DNC = 'damage', BLU = 'damage', RNG = 'damage', SMN = 'damage', BST = 'damage', PUP = 'damage',
    WHM = 'healer', SCH = 'healer',
    RDM = 'support', BRD = 'support', COR = 'support', GEO = 'support',
    PLD = 'tank', NIN = 'tank', RUN = 'tank',
}
local ROLE_LIKES = { damage = 'dealing damage', healer = 'healing', support = 'supporting the party', tank = 'holding hate' }

-- Supports: what each subjob brings, for an activity asking for something
-- (jobs.subForNeed) and for keeping a second support levelled - one that
-- covers what the first doesn't. (Levels: the sub's own, at half the main.)
local SUB_BRINGS =
{
    WAR = { damage = true, doubleattack = true, provoke = true },
    MNK = { damage = true, counter = true, hp = true },
    WHM = { heal = true, raise = true, status = true },
    BLM = { nuke = true, mp = true },
    RDM = { heal = true, refresh = true, utility = true },
    THF = { dualwield = true, evasion = true, treasure = true },
    PLD = { defense = true, heal = true },
    DRK = { damage = true, accuracy = true },
    NIN = { shadows = true, dualwield = true, evasion = true },
    DNC = { heal = true, dualwield = true, tp = true },
    SAM = { tp = true, hasso = true, meditate = true, seigan = true },
    DRG = { accuracy = true, jump = true },
    SCH = { heal = true, utility = true, mp = true },
    BRD = { songs = true },
    RNG = { ranged = true, accuracy = true },
    BLU = { utility = true },
    COR = { utility = true, ranged = true },
    BST = { charm = true },
}
local SUPPORTS_KEPT_LEVEL = 40 -- from this main level a second support is kept levelled too

-- Preferred subjobs per main job, best first (the first one available is used).
local SUBJOB_META =
{
    WAR = { 'SAM', 'NIN', 'MNK' },
    MNK = { 'WAR', 'DNC', 'NIN' }, -- (not /SAM: Hasso and Seigan need a two-handed weapon)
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
    RUN = { 'WAR', 'SAM' }, -- (a great sword: never a dual-wield sub)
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

-- WORLDBOTS_REAL_UNLOCKS (settings/default/map.lua): subjobs and advanced
-- jobs come from their unlock quests (worldbots_quests.lua) instead of
-- straight away. Unlocks a bot already has are kept.
function jobs.realUnlocks()
    return xi.settings.map ~= nil and xi.settings.map.WORLDBOTS_REAL_UNLOCKS == true
end

-- With real unlocks on: the job it's waiting on an unlock quest for - 0 for
-- subjobs (its main at 18), else an advanced job it wants (a sponsor's or
-- campaign's job, its career, its other mains) once any job is at 30. nil:
-- nothing to unlock.
function jobs.unlockWanted(bot, charId, state)
    if not jobs.realUnlocks() then
        return nil
    end

    local info = GetBotJobInfo(charId)
    if info == nil then
        return nil
    end

    if not info.subjobUnlocked and bot:getMainLvl() >= SUBJOB_UNLOCK_LEVEL then
        return 0
    end

    if highestLevel(info) < ADVANCED_UNLOCK_LEVEL then
        return nil
    end

    local wants = {}
    local override = xi.worldbots.campaign and xi.worldbots.campaign.jobOverride(bot)
    if override then
        table.insert(wants, override.main)
    end

    table.insert(wants, GetBotCareerJob(charId))
    if state then
        for _, id in ipairs(jobs.mains(bot, charId, state)) do
            table.insert(wants, id)
        end
    end

    for _, job in ipairs(wants) do
        if job and job ~= 0 and not isBasic(job) and not info.unlocked[job] then
            return job
        end
    end

    return nil
end

-- An unlock quest done: the job is its to play.
function jobs.unlock(charId, job)
    return UnlockBotJob(charId, job) and true or false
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

    -- (WORLDBOTS_REAL_UNLOCKS: an advanced job only through its unlock
    -- quest - worldbots_quests.lua goes and does it, jobs.unlockWanted)
    if isBasic(job) or (not jobs.realUnlocks() and highestLevel(info) >= ADVANCED_UNLOCK_LEVEL) then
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

local function weightedPick(options)
    local total = 0
    for _, o in ipairs(options) do
        total = total + o.weight
    end

    if total <= 0 then
        return nil
    end

    local roll = math.randomFloat(0, total)
    for _, o in ipairs(options) do
        roll = roll - o.weight
        if roll <= 0 then
            return o
        end
    end

    return options[#options]
end

local function packMains(list)
    local packed, mult = 0, 1
    for _, id in ipairs(list) do
        packed = packed + id * mult
        mult   = mult * 32
    end

    return packed
end

local function unpackMains(packed)
    local list = {}
    while packed > 0 do
        local id = packed % 32
        if id > 0 then
            table.insert(list, id)
        end
        packed = math.floor(packed / 32)
    end

    return list
end

-- Geomancer came to the world after most bots had chosen their mains (GEO
-- wasn't handed out until worldbots_geo.lua could play it): each bot rolls
-- once whether it takes it up as an extra main - casters and support
-- players more often. Only adds (never drops a main it has), with room left
-- (5 mains at most), and not for a tester. GEO_WISH_VAR: 1 rolled no, 2 yes.
local GEO_WISH_VAR    = '[WB]GeoWish'
local GEO_WISH_CASTER = 0.20
local GEO_WISH_OTHER  = 0.05
local GEO_WISH_CASTER_JOBS = { WHM = true, BLM = true, RDM = true, SCH = true, BRD = true, SMN = true, COR = true }

local function geoWish(bot, charId, state, career)
    if state.geoWishSeen then
        return
    end
    state.geoWishSeen = true

    if bot:getCharVar(GEO_WISH_VAR) ~= 0 or career == xi.job.GEO or
       (xi.worldbots.testers and xi.worldbots.testers.is(charId)) then
        return
    end

    local extras = state.extraMains or {}
    local has    = false
    for _, id in ipairs(extras) do
        has = has or id == xi.job.GEO
    end
    local chance = GEO_WISH_OTHER
    for name, id in pairs(xi.job) do
        if id == career then
            chance = GEO_WISH_CASTER_JOBS[name] and GEO_WISH_CASTER or GEO_WISH_OTHER
        end
    end

    if has or #extras >= 4 or math.random() >= chance then
        bot:setCharVar(GEO_WISH_VAR, 1)
        return
    end

    table.insert(extras, xi.job.GEO)
    state.extraMains = extras
    bot:setCharVar(MAINS_VAR, packMains(extras))
    bot:setCharVar(GEO_WISH_VAR, 2)
    state.mainsPublished = nil
    xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'job', 'mains',
        string.format('%s has decided to take up Geomancer', bot:getName()), { job = xi.job.GEO })
end

-- Rolls the extra mains (once): count, style, then jobs - a second career it
-- already has counts as one. Saved as char vars, logged as a milestone.
local function rollMains(bot, charId, state, info, career)
    local count = weightedPick((function()
        local o = {}
        for n, w in pairs(MAINS_COUNT_WEIGHT) do
            table.insert(o, { n = n, weight = w })
        end
        return o
    end)()).n

    local style = weightedPick((function()
        local o = {}
        for _, s in ipairs(MAINS_STYLES) do
            table.insert(o, { name = s[1], weight = s[2] })
        end
        return o
    end)()).name

    local chosen, taken = {}, { [career] = true }
    local second = bot:getCharVar(SECOND_CAREER_VAR)
    if second > 0 and second ~= NO_SECOND then
        table.insert(chosen, second)
        taken[second] = true
    end

    local careerName = jobName(career)
    while #chosen < count - 1 do
        local options = {}
        for name, weight in pairs(CAREER_WEIGHTS) do
            local id = jobId(name)
            if id and weight > 0 and not taken[id] then
                if style == 'preference' then
                    weight = ROLE_OF[name] == ROLE_OF[careerName] and weight or 0
                elseif style == 'gear' then
                    local share = (GEAR_SHARE[careerName] or {})[name] or 0
                    weight = share > 0 and weight * share / 100 or 0
                end

                -- Levels it already has count (its feeder, an old subjob).
                weight = weight * (1 + math.min(info.levels[id] or 0, 30) / 30)
                if weight > 0 then
                    table.insert(options, { id = id, weight = weight })
                end
            end
        end

        -- A style that runs out of jobs (few share a career's gear) fills up at random.
        if #options == 0 and style ~= 'random' then
            style = 'random'
        elseif #options == 0 then
            break
        else
            local pick = weightedPick(options)
            table.insert(chosen, pick.id)
            taken[pick.id] = true
        end
    end

    bot:setCharVar(MAINS_VAR, #chosen > 0 and packMains(chosen) or -1) -- (-1: rolled, none)
    bot:setCharVar(MAINS_STYLE_VAR, MAINS_STYLE_ID[style] or 3)
    state.extraMains = chosen

    if xi.worldbots.log and xi.worldbots.log.mains then
        local names = { careerName }
        for _, id in ipairs(chosen) do
            table.insert(names, jobName(id))
        end
        local why = style == 'preference' and ('they like ' .. (ROLE_LIKES[ROLE_OF[careerName]] or 'it')) or
                    style == 'gear' and 'one set of gear serves them all' or 'a bit of everything'
        xi.worldbots.log.mains(bot, names, why)
    end

    return chosen
end

-- The bot's mains: { career, extra... } (rolled the first time it's asked).
function jobs.mains(bot, charId, state)
    local career = jobs.career(bot, charId, state)
    if state.extraMains == nil then
        local packed = bot:getCharVar(MAINS_VAR)
        if packed > 0 then
            state.extraMains = unpackMains(packed)
        elseif packed < 0 then
            state.extraMains = {}
        else
            local info = GetBotJobInfo(charId)
            state.extraMains = info and rollMains(bot, charId, state, info, career) or {}
        end
    end

    geoWish(bot, charId, state, career)

    local list = { career }
    for _, id in ipairs(state.extraMains) do
        table.insert(list, id)
    end

    -- For the website and the linkshell leader while it's offline
    -- (worldbots_endgame.lua): career first, packed as MAINS_VAR.
    if not state.mainsPublished then
        state.mainsPublished = true
        local packed = packMains(list)
        if GetServerVariable('WB_MAINS_' .. charId) ~= packed then
            SetServerVariable('WB_MAINS_' .. charId, packed)
        end
    end

    return list
end

-- A job joins its mains for good (a role-fill job taken to endgame level:
-- the linkshell fields mains only - worldbots_endgame.lua candidates - and
-- the website lists them as its endgame jobs). Up to MAX_MAINS in all.
local MAX_MAINS = 6 -- (6 x 5 bits still fits the packed variables)
function jobs.addMain(bot, charId, state, job)
    local list = jobs.mains(bot, charId, state)
    if #list >= MAX_MAINS then
        return false
    end
    for _, id in ipairs(list) do
        if id == job then
            return false
        end
    end

    local extras = {}
    for _, id in ipairs(state.extraMains or {}) do
        table.insert(extras, id)
    end
    table.insert(extras, job)
    bot:setCharVar(MAINS_VAR, packMains(extras))
    state.extraMains = extras
    state.mainsPublished = false -- (WB_MAINS_ again at the next jobs.mains)
    jobs.mains(bot, charId, state)
    return true
end

-- Its sponsor's picks (!worldbot sponsor <id> career): extra mains (nil =
-- leave them to the bot, {} = none) and the subjobs to level (nil = leave as is).
function jobs.setSponsorMains(bot, charId, state, extras, subs)
    if extras then
        bot:setCharVar(MAINS_VAR, #extras > 0 and packMains(extras) or -1)
        bot:setCharVar(SECOND_CAREER_VAR, extras[1] or NO_SECOND)
    else
        bot:setCharVar(MAINS_VAR, 0) -- (rolled again at its next goal)
        bot:setCharVar(SECOND_CAREER_VAR, 0)
    end
    if subs then
        bot:setCharVar(SPONSOR_SUBS_VAR, #subs > 0 and packMains(subs) or 0)
    end
    if state then
        state.extraMains, state.secondJob, state.mainsPublished = nil, nil, nil
    end
end

-- 'damage' / 'healer' / 'support' / 'tank' (the endgame team builder).
function jobs.roleOf(job)
    return ROLE_OF[jobName(job) or ''] or 'damage'
end

local ROLE_FILL_MAIN_LEVEL = 70 -- a role-fill job this far joins its mains (endgame linkshell eligibility)

local ROLE_FILL_POOL = {
    healer  = { 'WHM', 'RDM', 'SCH' },
    tank    = { 'PLD', 'NIN' }, -- (a RUN is only a back-up: worldbots_endgame.lua MAIN_TANKS)
    support = { 'BRD', 'COR', 'RDM' },
}

-- Pick a job in `role` to level to 75 after being rejected from endgame shells
-- for role saturation. Prefers an already-unlocked / higher-levelled job.
function jobs.setRoleFill(bot, charId, role)
    if bot == nil or bot:getCharVar(ROLE_FILL_VAR) > 0 then
        return 0
    end
    local info = GetBotJobInfo(charId)
    if info == nil then
        return 0
    end
    local pool = ROLE_FILL_POOL[role]
    if pool == nil then
        return 0
    end
    local best, bestScore = 0, -1
    for _, abbr in ipairs(pool) do
        local jid = jobId(abbr)
        if jid and jid > 0 then
            local lv = info.levels[jid] or 0
            if lv < 75 and ensureUnlocked(charId, info, jid) then
                local score = lv + (isBasic(jid) and 10 or 0) + math.random(0, 5)
                if score > bestScore then
                    best, bestScore = jid, score
                end
            end
        end
    end
    if best == 0 then
        return 0
    end
    bot:setCharVar(ROLE_FILL_VAR, best)
    if xi.worldbots.log and xi.worldbots.log.event then
        xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'job', 'role_fill',
            string.format('%s decided to level %s to 75 to fill a %s shortage in endgame linkshells',
                bot:getName(), jobName(best) or '?', role), { job = best, role = role })
    end
    return best
end

local MP_MAIN_JOBS =
{
    [xi.job.WHM] = true, [xi.job.BLM] = true, [xi.job.RDM] = true,
    [xi.job.PLD] = true, [xi.job.SMN] = true, [xi.job.BLU] = true,
    [xi.job.SCH] = true, [xi.job.GEO] = true, [xi.job.RUN] = true,
}
local MP_HEAL_SUBS = { WHM = true, RDM = true, SCH = true }

-- A subjob for main that brings `need` (shadows, heal, doubleattack, tp,
-- accuracy, dualwield...), the highest-levelled one it has unlocked - for an
-- activity asking for it (the endgame team builder). 0 = none.
function jobs.subForNeed(charId, main, need)
    local info = GetBotJobInfo(charId)
    if info == nil or not info.subjobUnlocked then
        return 0
    end

    -- Only a sub levelled enough to matter: one well short of half its main
    -- level brings next to nothing (Delita went to Serket as DNC72/BLM1).
    -- Pure melee mains have no MP pool, so never assign MP-based healing subs
    -- (/WHM, /RDM, /SCH) to them; /DNC is allowed since it heals via TP.
    local mainLevel = info.levels[main] or 0
    local minLevel  = math.max(1, math.floor(mainLevel / 2 * 0.75))
    local hasMp     = MP_MAIN_JOBS[main] == true
    local best, bestLevel = 0, minLevel - 1
    for name, brings in pairs(SUB_BRINGS) do
        local id = jobId(name)
        if
            id and id ~= main and brings[need] and info.unlocked[id] and
            (info.levels[id] or 0) > bestLevel and
            not (need == 'heal' and not hasMp and MP_HEAL_SUBS[name])
        then
            best, bestLevel = id, info.levels[id]
        end
    end

    return best
end

-- Best usable subjob for main from the meta list (unlocking it if allowed).
local function bestSubjob(charId, info, main)
    -- A hand-to-hand weapon in the bag that would out-damage its usual
    -- weapons with Martial Arts behind it: /MNK. (Judged for the job it's
    -- playing now - the engine weighs its actual weapons.)
    -- Only once Monk is levelled enough to be a real support: the check is
    -- judged on the job it's playing, so a rule that sent it off to level
    -- Monk from 1 stopped holding the moment it was on Monk - and it went
    -- straight back (Percival: DNC46 <-> MNK1, once a second for 14 hours).
    local mnk = jobId('MNK')
    if
        main ~= mnk and
        main == info.mainJob and
        info.unlocked[mnk] and
        (info.levels[mnk] or 0) >= math.floor((info.levels[main] or 0) / 2) - SUB_LAG and
        IsBotHandToHandFavoured(charId)
    then
        return mnk
    end

    -- Dual wielders without the trait of their own sub a job that has it
    -- (worldbots_gear.lua): Ninja (Dual Wield at sub level 10), Thief (15 -
    -- this server gives THF Dual Wield at 15, sql/traits.sql) or Dancer (20).
    local meta = SUBJOB_META[jobName(main)] or {}
    local bot  = GetPlayerByID(charId)
    if main == jobId('WAR') then
        -- A Warrior who dual wields (worldbots_gear.lua dualWieldWarrior)
        -- subs a job that gives it Dual Wield and fights with two one-handed
        -- weapons; one who swings a two-hander is better off /SAM (Hasso,
        -- Store TP), /DRK or /DRG - /NIN's shadows don't make up for it.
        if bot and xi.worldbots.gear and xi.worldbots.gear.dualWieldWarrior(bot) then
            meta = { 'NIN', 'DNC', 'THF', 'SAM', 'MNK' }
        else
            meta = { 'SAM', 'DRK', 'DRG', 'MNK' }
        end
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

-- A second support for main: the first one in its meta list (unlocked, or
-- unlockable) bringing something `sub` doesn't - shadows for a melee subbing
-- /WAR, heals for one subbing /NIN. 0 = none.
local function secondSupport(charId, info, main, sub)
    local have = SUB_BRINGS[jobName(sub)] or {}
    for _, name in ipairs(SUBJOB_META[jobName(main)] or {}) do
        local id = jobId(name)
        if id and id ~= main and id ~= sub then
            for need in pairs(SUB_BRINGS[name] or {}) do
                if not have[need] then
                    return ensureUnlocked(charId, info, id) and id or 0
                end
            end
        end
    end

    return 0
end

-- What the bot should be playing: { main, sub } (0 = none/keep).
-----------------------------------
-- Trying jobs out (2026-11-27: "more bots levelling different jobs, trying
-- out if they like jobs, levelling subs to 37 and taking liked jobs to 75").
-- Its mains (jobs.mains: the career and 1-4 others) are candidates: each is
-- played to TRIAL_LEVEL, then judged - a liking 1-100, mostly its own taste
-- (fixed per bot and job), the rest how the trial went (how fast it
-- levelled, how often it died). Then one favourite at a time goes to 75 -
-- not all of them in lockstep, which kept nearly everyone short of 75. The
-- subjob rules below keep its sub at half the favourite's level (37 at 75).
-----------------------------------
local TRIAL_LEVEL     = 20
local TRIAL_PACE_SEC  = 600 -- new trials (job change trips) server-wide: at most...
local TRIAL_PACE_MAX  = 15  -- ...this many per TRIAL_PACE_SEC
local LIKE_KEEP       = 45   -- a job liked this much is worth taking to 75
local LIKE_VAR        = '[WB]Like'      -- .. job id: its liking (0 = not judged yet)
local TRIAL_AT_VAR    = '[WB]TrialAt'   -- .. job id: when the trial started
local TRIAL_DIED_VAR  = '[WB]TrialDied' -- .. job id: deaths on the trial

local function tasteRoll(charId, job)
    local x = math.sin(charId * 7.137 + job * 91.71) * 43758.5453
    return x - math.floor(x)
end

-- A death on a job still on trial (worldbots.lua, as it dies).
function jobs.noteDeath(bot, charId)
    local job = bot:getMainJob()
    if bot:getCharVar(LIKE_VAR .. job) == 0 and bot:getMainLvl() < TRIAL_LEVEL + 5 then
        bot:setCharVar(TRIAL_DIED_VAR .. job, bot:getCharVar(TRIAL_DIED_VAR .. job) + 1)
    end
end

function jobs.likingOf(bot, job)
    return bot:getCharVar(LIKE_VAR .. job)
end

local function judge(bot, charId, job, level, now)
    local taste    = tasteRoll(charId, job)
    local started  = bot:getCharVar(TRIAL_AT_VAR .. job)
    local speed, survival = 0.5, 0.5
    if started > 0 and level > 1 then
        local perLevel = (now - started) / (level - 1)
        speed    = math.max(0, math.min(1, 1.5 - perLevel / 1200)) -- (20 min a level: middling)
        survival = math.max(0, math.min(1, 1 - bot:getCharVar(TRIAL_DIED_VAR .. job) / 6))
    end
    local invested = level >= 30 and (level / 75) * 30 or 0 -- (levels it already put in: hard to walk away from)
    -- (taste first - most jobs a player tries, they don't keep: about 40% liked
    -- without levels invested; 447 verdicts on the first formula were 93% liked)
    local like = math.floor(100 * (0.7 * taste + 0.15 * speed + 0.15 * survival) - 10 + invested + 0.5)
    like = math.max(1, math.min(100, like))
    bot:setCharVar(LIKE_VAR .. job, like)

    if xi.worldbots.log and xi.worldbots.log.event then
        local verdict = like >= 65 and 'loved it' or like >= LIKE_KEEP and 'enjoyed it' or "didn't take to it"
        xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'jobs', 'job_verdict',
            string.format('%s tried %s and %s', bot:getName(), xi.worldbots.log.jobName and xi.worldbots.log.jobName(job) or jobName(job), verdict),
            { job = job, like = like, level = level })
    end
    return like
end

-- From desiredJobs: a trial to play ({ main, sub } result), or the favourite
-- to take on (a job id), or nothing (as before).
local function trialPick(bot, charId, state, info, mainsList, main)
    local now = GetSystemTime()
    for _, id in ipairs(mainsList) do
        local lv = info.levels[id] or 0
        if lv >= TRIAL_LEVEL and bot:getCharVar(LIKE_VAR .. id) == 0 then
            judge(bot, charId, id, lv, now)
        end
    end

    -- Its first job (the career, or the basic job feeding it) to TRIAL_LEVEL first.
    if (info.levels[main] or 0) < TRIAL_LEVEL then
        if bot:getCharVar(TRIAL_AT_VAR .. main) == 0 then
            bot:setCharVar(TRIAL_AT_VAR .. main, now)
        end
        return nil, nil
    end

    -- A main not tried yet (and playable): try it - finishing the one it's on.
    local trial, trialLevel = nil, math.huge
    for _, id in ipairs(mainsList) do
        local lv = info.levels[id] or 0
        if bot:getCharVar(LIKE_VAR .. id) == 0 and lv < TRIAL_LEVEL and ensureUnlocked(charId, info, id) then
            if info.mainJob == id then
                trial = id
                break
            end
            if lv < trialLevel then
                trial, trialLevel = id, lv
            end
        end
    end
    -- (paced server-wide: a new trial needs a job change trip - all of them
    -- at once sent hundreds of bots zoning into Mog Houses together, and the
    -- map server fell over 90 seconds after they went live, 2026-11-27)
    if trial and info.mainJob ~= trial then
        jobs._trialWindow = jobs._trialWindow or { at = 0, n = 0 }
        local w = jobs._trialWindow
        if now >= w.at + TRIAL_PACE_SEC then
            w.at, w.n = now, 0
        end
        if w.n >= TRIAL_PACE_MAX then
            return nil, nil -- (its turn will come: as it is meanwhile, no other change)
        else
            w.n = w.n + 1
        end
    end
    if trial then
        if bot:getCharVar(TRIAL_AT_VAR .. trial) == 0 then
            bot:setCharVar(TRIAL_AT_VAR .. trial, now)
        end
        local sub = info.subjobUnlocked and bestSubjob(charId, info, trial) or 0
        return { main = trial, sub = sub, info = info, levellingSecond = true, trial = true }, nil
    end

    -- The favourite: the best-liked main under 75 - staying on the one it's on,
    -- and leaning to the levels it already has.
    local best, bestScore = nil, -math.huge
    for _, id in ipairs(mainsList) do
        local like = bot:getCharVar(LIKE_VAR .. id)
        local lv   = info.levels[id] or 0
        if like >= LIKE_KEEP and lv < 75 and ensureUnlocked(charId, info, id) then
            local score = like + (info.mainJob == id and 15 or 0) + lv / 3
            if score > bestScore then
                best, bestScore = id, score
            end
        end
    end
    return nil, best
end

local function desiredJobs(bot, charId, state)
    local info = GetBotJobInfo(charId)
    if info == nil then
        return nil
    end

    local career = jobs.career(bot, charId, state)

    -- 0. Called to a linkshell event as a job (worldbots_endgame.lua): that
    -- one, with the sub it was asked for (else its best).
    local call = xi.worldbots.endgame and xi.worldbots.endgame.callOf and xi.worldbots.endgame.callOf(charId)
    if call and call.main ~= 0 and ensureUnlocked(charId, info, call.main) then
        local sub = 0
        if info.subjobUnlocked then
            sub = (call.sub ~= 0 and ensureUnlocked(charId, info, call.sub)) and call.sub or bestSubjob(charId, info, call.main)
        end

        return { main = call.main, sub = sub, info = info, forced = true }
    end

    -- 0. Jobs its sponsor or campaign insists on (worldbots_campaign.lua) -
    -- if it can play them: an advanced job needs any job at 30 first.
    local override = xi.worldbots.campaign and xi.worldbots.campaign.jobOverride(bot)
    if override and ensureUnlocked(charId, info, override.main) then
        if not info.subjobUnlocked and not jobs.realUnlocks() and (info.levels[override.main] or 0) >= SUBJOB_UNLOCK_LEVEL and UnlockBotJob(charId, 0) then
            info.subjobUnlocked = true
        end

        local sub = 0
        if info.subjobUnlocked then
            sub = override.sub ~= 0 and override.sub or bestSubjob(charId, info, override.main)
            if sub ~= 0 and not ensureUnlocked(charId, info, sub) then
                sub = bestSubjob(charId, info, override.main)
            end
        end

        return { main = override.main, sub = sub, info = info, forced = true }
    end

    -- 1. Main: the career once unlocked, otherwise its feeder basic job.
    local main = career
    if not ensureUnlocked(charId, info, career) then
        main = feederFor(career, info)
    end

    -- 1a. A relic weapon in the making (worldbots_endgame.lua): that job,
    -- above all else - no other mains, no detours.
    local relicJob = GetServerVariable('WB_RELIC_JOB_' .. charId)
    if relicJob > 0 and GetServerVariable('WB_RELIC_' .. charId) >= 1 and ensureUnlocked(charId, info, relicJob) then
        local sub = info.subjobUnlocked and bestSubjob(charId, info, relicJob) or 0
        return { main = relicJob, sub = sub, info = info, forced = true }
    end

    -- 1a2. Levelling a needed role job (healer/tank/support) to 75 after being
    -- turned down by endgame linkshells for role saturation.
    local fillJob = bot:getCharVar(ROLE_FILL_VAR)
    if fillJob > 0 then
        local inEg = xi.worldbots.linkshell and xi.worldbots.linkshell.endgameOf and xi.worldbots.linkshell.endgameOf(charId) > 0
        if inEg or (info.levels[fillJob] or 0) >= 75 then
            bot:setCharVar(ROLE_FILL_VAR, 0)
            -- Taken far enough to be fielded (70+): one of its mains from now on.
            -- Short of that it was only levelling it, and it isn't one.
            if (info.levels[fillJob] or 0) >= ROLE_FILL_MAIN_LEVEL and jobs.addMain(bot, charId, state, fillJob) and
               xi.worldbots.log and xi.worldbots.log.event
            then
                xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'job', 'role_fill_main',
                    string.format('%s now plays %s as one of their main jobs', bot:getName(), jobName(fillJob) or '?'),
                    { job = fillJob })
            end
        elseif ensureUnlocked(charId, info, fillJob) then
            local sub = info.subjobUnlocked and bestSubjob(charId, info, fillJob) or 0
            return { main = fillJob, sub = sub, info = info, levellingSecond = true }
        end
    end

    -- 1b. Its other mains (2-5 in all - jobs.mains): once the career is at
    -- MAINS_LEVEL, play the one furthest behind while it trails by MAIN_LAG
    -- (keep going once started, until within MAIN_CATCH_UP). Only decided from
    -- the career or a main itself - a subjob being levelled finishes first.
    local mainsList = jobs.mains(bot, charId, state)
    local isMain = {}
    for _, id in ipairs(mainsList) do
        isMain[id] = true
    end

    -- Trials, then a favourite (above): replaces levelling every main in
    -- lockstep - the old block below no longer runs.
    local trial, favourite = trialPick(bot, charId, state, info, mainsList, main)
    if trial then
        return trial
    end
    if favourite then
        main = favourite
    end

    local careerLevel = info.levels[career] or 0
    if false and main == career and careerLevel >= MAINS_LEVEL and isMain[info.mainJob] then
        local pick, pickLevel = nil, math.huge
        for i = 2, #mainsList do
            local other = mainsList[i]
            local level = info.levels[other] or 0
            local catchingUp = info.mainJob == other and level < careerLevel - MAIN_CATCH_UP
            if (catchingUp or level < careerLevel - MAIN_LAG) and level < pickLevel and ensureUnlocked(charId, info, other) then
                pick, pickLevel = other, level
                if catchingUp then
                    break -- (already on it: finish that one first)
                end
            end
        end

        if pick then
            -- With the best subjob it already has: no detour to level one
            -- for a job it's only catching up.
            local sub, subLevel = 0, 0
            if info.subjobUnlocked then
                for _, name in ipairs(SUBJOB_META[jobName(pick)] or {}) do
                    local id = jobId(name)
                    if id and id ~= pick and info.unlocked[id] and (info.levels[id] or 0) > subLevel then
                        sub, subLevel = id, info.levels[id]
                    end
                end
            end

            return { main = pick, sub = sub, info = info, levellingSecond = true }
        end
    end

    -- 2. Subjobs unlock at 18 on the main.
    if
        not info.subjobUnlocked and
        not jobs.realUnlocks() and -- (else through its subjob quest: jobs.unlockWanted)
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

    -- 4. A second support, from SUPPORTS_KEPT_LEVEL: one bringing what the
    -- first doesn't (shadows, heals...), kept at half the main level too - so
    -- an activity can ask for it (jobs.subForNeed).
    if mainLevel >= SUPPORTS_KEPT_LEVEL then
        local support2 = secondSupport(charId, info, main, sub)
        if support2 ~= 0 then
            local level2     = info.levels[support2] or 0
            local levelling2 = info.mainJob == support2 and level2 < target + SUB_CATCH_UP
            if levelling2 or level2 < target - SUB_LAG then
                return { main = support2, sub = bestSubjob(charId, info, support2), info = info, levellingSub = true }
            end
        end
    end

    -- 5. The subjobs its sponsor wants (SPONSOR_SUBS_VAR): the same, up to
    -- SPONSOR_SUB_LEVEL - the furthest behind first, finishing one it's on.
    if mainLevel >= SUB_MIN_MAIN_LEVEL then
        local cap  = math.min(SPONSOR_SUB_LEVEL, target)
        local pick, pickLevel = nil, math.huge
        for _, id in ipairs(unpackMains(math.max(0, bot:getCharVar(SPONSOR_SUBS_VAR)))) do
            if id ~= main and id ~= sub then
                local lv   = info.levels[id] or 0
                local onIt = info.mainJob == id and lv < math.min(SPONSOR_SUB_LEVEL, target + SUB_CATCH_UP)
                if (onIt or lv < cap - SUB_LAG) and (onIt or lv < pickLevel) and ensureUnlocked(charId, info, id) then
                    pick, pickLevel = id, lv
                    if onIt then
                        break
                    end
                end
            end
        end
        if pick then
            return { main = pick, sub = bestSubjob(charId, info, pick), info = info, levellingSub = true }
        end
    end

    return { main = main, sub = sub, info = info }
end

-- Called when the bot picks a new goal. Returns { main, sub } if it should go
-- and change jobs, or nil if it's already playing the right ones.
function jobs.plan(bot, charId, state)
    -- (a 75's wishlist, looked over now and then - worldbots_wishes.lua)
    local W = xi.worldbots.wishes
    if W and W.refresh then
        local ok, err = pcall(W.refresh, bot, charId, state, GetSystemTime())
        if not ok and not W._warned then
            W._warned = true
            print('[wishes] refresh failed: ' .. tostring(err))
        end
    end
    local want = desiredJobs(bot, charId, state)
    if want == nil then
        return nil
    end

    local info = want.info
    if info.mainJob == want.main and (want.sub == 0 or info.subJob == want.sub) then
        return nil
    end

    -- Changing straight back to the main it left: two rules disagreeing
    -- about what it should play. Hold off (and say so once) rather than flip
    -- between them - unless it's been called to that job.
    local last = state.jobChange
    local now  = GetSystemTime()
    if
        not want.forced and
        last and
        want.main == last.fromMain and
        want.main ~= info.mainJob and
        now - last.at < JOB_FLAP_SEC
    then
        if not last.warned then
            last.warned = true
            print(string.format('[worldbots] %s: wanted to change back to job %d %ds after leaving it - holding off (job rules disagree?)',
                bot:getName(), want.main, now - last.at))
        end
        return nil
    end

    return { main = want.main, sub = want.sub, fromMain = info.mainJob }
end

-- The subjob it would play under main (0 = none): for a job change it didn't
-- plan itself (worldbots_bcnm.lua: changing job to fill a battlefield slot).
-- A sub worth bringing to an endgame event as main: one bringing `need`
-- (nil = none in particular), else the first of main's usual subs that's
-- levelled enough to matter (half the main level, give or take), else the
-- best-levelled of them / of anything. Never a level-1 job just because it's
-- unlocked (Delita turned up to Serket as DNC72/BLM1).
function jobs.levelledSub(charId, main, need)
    local info = GetBotJobInfo(charId)
    if info == nil or not info.subjobUnlocked then
        return 0
    end

    -- A Rune Fencer tanks /WAR (Provoke, Defender), never /NIN: shadows
    -- don't last on a heavy hitter, and it swings two axes for them.
    local isRun = main == xi.job.RUN
    if isRun and need == 'shadows' then
        need = 'provoke'
    end

    if need then
        local s = jobs.subForNeed(charId, main, need)
        if s ~= 0 then
            return s
        end
    end

    local minLevel = math.max(1, math.floor((info.levels[main] or 0) / 2 * 0.75))
    local best, bestLevel = 0, 1
    for _, name in ipairs(SUBJOB_META[jobName(main)] or {}) do
        local id = jobId(name)
        local lv = (id and id ~= main and info.unlocked[id]) and (info.levels[id] or 0) or 0
        if lv >= minLevel then
            return id
        elseif lv > bestLevel then
            best, bestLevel = id, lv
        end
    end

    if bestLevel < minLevel then
        for id, lv in pairs(info.levels) do
            local dualWields = isRun and (SUB_BRINGS[jobName(id) or ''] or {}).dualwield
            if id ~= main and info.unlocked[id] and lv > bestLevel and not dualWields then
                best, bestLevel = id, lv
            end
        end
    end

    return best ~= 0 and best or bestSubjob(charId, info, main)
end

-- The level of a job it could sub (0 = locked).
function jobs.subLevel(charId, job)
    local info = GetBotJobInfo(charId)
    return (info and info.subjobUnlocked and info.unlocked[job]) and (info.levels[job] or 0) or 0
end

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
    local mains  = {}
    for _, id in ipairs(jobs.mains(bot, charId, state)) do
        table.insert(mains, jobName(id) or tostring(id))
    end
    local levels = {}
    for job, level in pairs(info.levels) do
        if level > 0 then
            table.insert(levels, string.format('%s %d', jobName(job) or tostring(job), level))
        end
    end

    table.sort(levels)

    return string.format('mains %s - playing %s/%s - subjob %s - %s',
        table.concat(mains, ', '),
        jobName(info.mainJob) or '?',
        jobName(info.subJob) or '-',
        info.subjobUnlocked and 'unlocked' or 'locked',
        table.concat(levels, ', '))
end

return jobs
