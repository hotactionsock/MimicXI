-----------------------------------
-- Tester bots: a fixed group of level 75 bots in their own linkshell, kept
-- only for testing mechanics and groups (!worldbot testers ...).
--
-- They live outside the world's life:
--   - no goals of their own: they stand at the testers' home spot (or where
--     they are) until a test command moves them (gather, bring, party,
--     endgame), and fight, heal and follow like any bot while in a party
--   - never log off on their own (no play sessions) - "testers off" logs them
--     out until "testers on"
--   - no friends, rivals, crafting, Auction House, bazaar, campaigns or NM
--     hunts of their own
--   - their linkshell never recruits, kicks or loses members, nobody poaches
--     from it, and it never plans endgame nights by itself
--
-- Kept as server variables: WB_TESTERS_N (count), WB_TESTER_<i> (charids),
-- WB_TESTERS_LS (their bot linkshell), WB_TESTERS_HOME_Z/X/Y/Z (where they
-- wait; x/y/z x10). Each one's job is set with "testers job"; every job is
-- level 75 (tools/setup_testers.py), so switching is instant.
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.testers = xi.worldbots.testers or {}

local testers = xi.worldbots.testers

testers.LEVEL = 75

-- The group: one of every job the bot AI can play (not GEO), plus a second
-- White Mage, Bard and Paladin - four full parties. { name suffix, main, sub }.
testers.ROSTER =
{
    { 'war', 'WAR', 'SAM' }, { 'mnk', 'MNK', 'WAR' }, { 'whm', 'WHM', 'RDM' }, { 'blm', 'BLM', 'RDM' },
    { 'rdm', 'RDM', 'WHM' }, { 'thf', 'THF', 'NIN' }, { 'pld', 'PLD', 'WAR' }, { 'drk', 'DRK', 'SAM' },
    { 'bst', 'BST', 'WHM' }, { 'brd', 'BRD', 'WHM' }, { 'rng', 'RNG', 'SAM' }, { 'sam', 'SAM', 'WAR' },
    { 'nin', 'NIN', 'WAR' }, { 'drg', 'DRG', 'SAM' }, { 'smn', 'SMN', 'WHM' }, { 'blu', 'BLU', 'NIN' },
    { 'cor', 'COR', 'NIN' }, { 'pup', 'PUP', 'WAR' }, { 'dnc', 'DNC', 'NIN' }, { 'sch', 'SCH', 'RDM' },
    { 'run', 'RUN', 'WAR' }, { 'whmb', 'WHM', 'BLM' }, { 'brdb', 'BRD', 'RDM' }, { 'pldb', 'PLD', 'NIN' },
}
testers.NAME_PREFIX = 'Test'


-----------------------------------
-- Who they are
-----------------------------------
local cache, cacheAt = nil, 0

local function load()
    local now = GetSystemTime()
    if cache == nil or now >= cacheAt then
        cache, cacheAt = { ids = {}, set = {} }, now + 30
        for i = 1, GetServerVariable('WB_TESTERS_N') do
            local id = GetServerVariable('WB_TESTER_' .. i)
            if id > 0 then
                table.insert(cache.ids, id)
                cache.set[id] = true
            end
        end
    end

    return cache
end

function testers.reload()
    cache = nil
end

function testers.ids()
    return load().ids
end

function testers.is(charId)
    return charId ~= nil and load().set[charId] == true
end

function testers.shell()
    return GetServerVariable('WB_TESTERS_LS')
end

function testers.isShell(lsId)
    return lsId ~= nil and lsId ~= 0 and lsId == testers.shell()
end

function testers.register(ids)
    local n = GetServerVariable('WB_TESTERS_N')
    for _, id in ipairs(ids) do
        if not testers.is(id) then
            n = n + 1
            SetServerVariable('WB_TESTER_' .. n, id)
        end
    end

    SetServerVariable('WB_TESTERS_N', n)
    testers.reload()
end

function testers.home()
    local zoneId = GetServerVariable('WB_TESTERS_HOME_Z')
    if zoneId == 0 then
        return nil
    end

    return zoneId, {
        x = GetServerVariable('WB_TESTERS_HOME_X') / 10,
        y = GetServerVariable('WB_TESTERS_HOME_Y') / 10,
        z = GetServerVariable('WB_TESTERS_HOME_Z2') / 10,
    }
end

function testers.setHome(zoneId, x, y, z)
    SetServerVariable('WB_TESTERS_HOME_Z', zoneId)
    SetServerVariable('WB_TESTERS_HOME_X', math.floor(x * 10))
    SetServerVariable('WB_TESTERS_HOME_Y', math.floor(y * 10))
    SetServerVariable('WB_TESTERS_HOME_Z2', math.floor(z * 10))
end

-----------------------------------
-- Holding still (worldbots.lua pickGoal): instead of a goal of its own, wait
-- at the testers' home spot - or right where it is, in another zone or with
-- no home set. True: decided.
-----------------------------------
function testers.hold(bot, charId, state, zoneId)
    if not testers.is(charId) then
        return false
    end

    local homeZone, spot = testers.home()
    if homeZone ~= zoneId or spot == nil then
        spot = { x = bot:getXPos(), y = bot:getYPos(), z = bot:getZPos() }
    end

    xi.worldbots.internal.setGoal(charId, state, 'stay', zoneId)
    state.goal.spot      = spot
    state.goal.reachSpot = spot
    state.goal.untilTime = GetSystemTime() + 3600
    return true
end

-----------------------------------
-- Getting one ready: skills capped, every weapon skill and spell its jobs can
-- use, and a kit of level 55-75 gear for the job it's on.
-----------------------------------
local function jobBit(job)
    return bit.lshift(1, job - 1)
end

local SLOT_MAIN, SLOT_SUB, SLOT_RANGED, SLOT_AMMO = 1, 2, 4, 8
local SLOT_EARS, SLOT_RINGS = 6144, 24576
local SKILL_ARCHERY, SKILL_MARKSMANSHIP, SKILL_THROWING = 25, 26, 27

-- The best few pieces per slot it can wear, by the engine's gear scores.
local function pickKit(bot, charId)
    local job   = bot:getMainJob()
    local mask  = jobBit(job)
    local level = bot:getMainLvl()
    local best  = {} -- slot key -> { { id, score, stack } ... }

    local function consider(key, id, score, stack, keep)
        if score <= 0 then
            return
        end

        local list = best[key] or {}
        best[key] = list
        table.insert(list, { id = id, score = score, stack = stack })
        table.sort(list, function(a, b)
            return a.score > b.score
        end)
        while #list > keep do
            table.remove(list)
        end
    end

    local rangedSkill = 0
    for _, e in ipairs(xi.worldbots.testerKit or {}) do
        local id, slot, jobs, lvl, skill, stack = e[1], e[2], e[3], e[4], e[5], e[6]
        if bit.band(jobs, mask) ~= 0 and lvl <= level then
            if bit.band(slot, SLOT_MAIN) ~= 0 then
                -- (a Paladin: one-handed only - sword and board)
                local twoHanded = skill == 4 or skill == 6 or skill == 7 or skill == 8 or skill == 10 or skill == 12 -- (GS, GA, scythe, polearm, GK, staff)
                if not (job == xi.job.PLD and twoHanded) then
                    consider('main', id, GetBotWeaponScore(charId, id), stack, 2) -- (two: an off-hand for dual wielders)
                end
            elseif slot == SLOT_SUB then
                consider('sub', id, lvl, stack, 1) -- shields and grips: the highest level
            elseif slot == SLOT_RANGED then
                if skill == SKILL_ARCHERY or skill == SKILL_MARKSMANSHIP or skill == SKILL_THROWING then
                    consider('ranged', id, lvl + (skill == SKILL_THROWING and 0 or 100), stack, 1)
                end
            elseif slot ~= SLOT_AMMO then
                local keep = (slot == SLOT_EARS or slot == SLOT_RINGS) and 2 or 1
                consider('armor' .. slot, id, EvaluateBotGearItem(charId, id), stack, keep)
            end
        end
    end

    -- Ammunition for the ranged weapon it got (arrows for a bow, bullets for
    -- a gun): the highest level that matches.
    local ranged = best.ranged and best.ranged[1]
    if ranged then
        for _, e in ipairs(xi.worldbots.testerKit or {}) do
            if e[1] == ranged.id then
                rangedSkill = e[5]
            end
        end

        if rangedSkill == SKILL_ARCHERY or rangedSkill == SKILL_MARKSMANSHIP then
            for _, e in ipairs(xi.worldbots.testerKit) do
                if e[2] == SLOT_AMMO and e[5] == rangedSkill and bit.band(e[3], mask) ~= 0 and e[4] <= level then
                    consider('ammo', e[1], e[4], e[6], 1)
                end
            end
        end
    end

    return best
end

function testers.giveKit(bot, charId)
    local given = 0
    for _, list in pairs(pickKit(bot, charId)) do
        for _, piece in ipairs(list) do
            local want = piece.stack > 1 and piece.stack or 1
            if not bot:hasItem(piece.id) or want > 1 then
                if bot:getFreeSlotsCount() == 0 and StowBotKeepers then
                    StowBotKeepers(charId, 2, false)
                end
                if bot:addItem(piece.id, want) then
                    given = given + 1
                end
            end
        end
    end

    return given
end

-- An endgame linkshell's kit, as the live bots could have it: food (a stack
-- of each of the standard endgame foods - it eats the best for its job,
-- worldbots_items.lua) and the endgame NMs' drops it can use and that beat
-- what it has (worldbots_endgame.lua NMS - Defending Ring, Ridill, Sipar...).
local TESTER_FOODS = { 5149, 5148, 4381, 5166, 4398, 4446, 4414 } -- sole/squid sushi, meat/fish mithkabob, coeurl sub, pumpkin/rolanberry pie
-- Refresh gear a 75 linkshell would have (the gear plan picks what it can
-- use: its idle and casting sets value Refresh) - MP over a long fight:
-- Vermillion / Royal Cloak, Dalmatica, Ixion Cloak, Duelist's Chapeau +1,
-- Cleric's Bliaut +1, Saintwood Staff.
local TESTER_REFRESH = { 13748, 13749, 13787, 11289, 15249, 14502, 29843 }
function testers.giveEndgameKit(bot, charId)
    local given = 0
    if bot:getMaxMP() > 0 then
        for _, id in ipairs(TESTER_REFRESH) do
            local ok, wears = pcall(function() return bot:canEquipItem(id) end)
            if ok and wears and not bot:hasItem(id) and bot:addItem(id) then
                given = given + 1
            end
        end
    end
    for _, id in ipairs(TESTER_FOODS) do
        if bot:getItemCount(id) < 6 and bot:addItem(id, 12) then
            given = given + 1
        end
    end
    local eg = xi.worldbots.endgame
    local seen = {}
    for _, def in ipairs(eg and eg.NMS or {}) do
        for _, name in ipairs(def.drops or {}) do
            local id = eg.itemIdOf and eg.itemIdOf(name)
            if id and not seen[id] and not bot:hasItem(id) then
                seen[id] = true
                local gain = math.max(EvaluateBotGearItem(charId, id) or 0, GetBotWeaponScore(charId, id) or 0)
                if gain > 0 and bot:addItem(id) then
                    given = given + 1
                end
            end
        end
    end
    return given
end

-- Its ninja tools: a stack of each it can use (free - it's a tester).
function testers.giveTools(bot, charId)
    local given = 0
    for _, t in ipairs(xi.worldbots.shop.ninjaTools and xi.worldbots.shop.ninjaTools(bot, charId) or {}) do
        if t.have < t.keep and bot:addItem(t.tool, 99) then
            given = given + 1
        end
    end
    return given
end

function testers.learn(bot, charId)
    bot:capAllSkills()
    for _, skillId in ipairs({ xi.skill.AUTOMATON_MELEE, xi.skill.AUTOMATON_RANGED, xi.skill.AUTOMATON_MAGIC }) do
        bot:setSkillLevel(skillId, 5000)
    end

    for _, wsUnlockId in pairs(xi.wsUnlock or {}) do
        bot:addLearnedWeaponskill(wsUnlockId)
    end

    local learned = 0
    for _, s in ipairs(GetBotMissingScrolls(charId) or {}) do
        bot:addSpell(s.spellId, { silentLog = true })
        learned = learned + 1
    end

    return learned
end

-- Gets a tester ready on the job it's on (after login or a job change).
function testers.prepare(bot, charId)
    local spells = testers.learn(bot, charId)
    testers.giveTools(bot, charId)
    if xi.worldbots.gear and xi.worldbots.gear.plan then
        local state = xi.worldbots.internal.getState(charId, GetSystemTime())
        xi.worldbots.gear.plan(bot, charId, state) -- (weights for this job first: the kit is scored with them)
        -- The kit once per job: it's scored against what it already plans to
        -- wear, so a second hand-out would only add the next-best pieces.
        local given = 0
        if bot:getCharVar('[WB]TesterKit') ~= bot:getMainJob() then
            given = testers.giveKit(bot, charId)
            bot:setCharVar('[WB]TesterKit', bot:getMainJob())
        end
        xi.worldbots.gear.plan(bot, charId, state)
        given = given + testers.giveEndgameKit(bot, charId) -- (scored against the kit it now wears)
        xi.worldbots.gear.plan(bot, charId, state)
        if xi.worldbots.gear.wear then
            xi.worldbots.gear.wear(charId, state, bot:isEngaged() and 'engaged' or 'idle') -- (on now, not at its next fight)
        end
        return spells, given
    end

    return spells, 0
end

-- Main and sub job (names or ids), both at 75 / 37.
function testers.setJobs(bot, charId, main, sub)
    main = tonumber(main) or xi.job[string.upper(main or '')]
    sub  = tonumber(sub) or xi.job[string.upper(sub or '')]
    if main == nil or main < 1 or main > 22 then
        return false, 'unknown main job'
    end

    if bot:isEngaged() then
        return false, 'in a fight'
    end

    bot:changeJob(main)
    bot:setLevel(testers.LEVEL)
    if sub and sub > 0 and sub ~= main then
        bot:changesJob(sub)
    end
    if SetBotCareerJob then
        SetBotCareerJob(charId, main)
    end

    testers.prepare(bot, charId)
    return true
end

-----------------------------------
-- On and off
-----------------------------------
-- Any tester lying dead (a wipe in a test): up again, at its home point -
-- the next test or "home" brings it back. How many.
function testers.revive()
    local n = 0
    for _, id in ipairs(testers.ids()) do
        local bot = GetPlayerByID(id)
        if bot and bot:isDead() and HomepointBot then
            HomepointBot(id)
            n = n + 1
        end
    end
    return n
end

-----------------------------------
-- Idle: when nobody is testing, they log off - two dozen bots standing about
-- take up the server for nothing. Any tester command or tester event marks
-- them in use (testers.touch); IDLE_SEC after the last, with no event of
-- theirs running and none of them fighting, each logs off as it's next seen.
-- A test brings them back (testers on, or endgame test spawns the ones named).
-----------------------------------
testers.IDLE_SEC = 20 * 60
local USED_VAR   = 'WB_TESTERS_USED'

function testers.touch(now)
    SetServerVariable(USED_VAR, now or GetSystemTime())
end

-- Logs this tester off if they've been idle long enough. True if it did.
function testers.idleOff(bot, charId, state, now)
    if now < (state.testerIdleAt or 0) then
        return false
    end
    state.testerIdleAt = now + 30

    local lsId = testers.shell()
    if xi.worldbots.endgame and xi.worldbots.endgame.active and lsId ~= 0 and xi.worldbots.endgame.active[lsId] then
        testers.touch(now) -- (a test of theirs is still on: in use)
        return false
    end
    if now - GetServerVariable(USED_VAR) < testers.IDLE_SEC or bot:isEngaged() or bot:isDead() then
        return false
    end

    return testers.logOff(charId)
end

function testers.logOff(charId)
    local bot = GetPlayerByID(charId)
    if bot == nil then
        return false
    end

    if bot:getPartySize() > 1 then
        LeaveBotParty(charId)
    end

    -- Despawned (world_bots.active = 0): the population never logs it back in.
    xi.worldbots.forget(charId)
    DespawnBotCharacter(charId)
    return true
end

-- Every job to 75 and the subjob unlocked, then its roster jobs (set at
-- creation: WB_TESTER_JOBS_<charid> = main * 100 + sub). Once.
function testers.levelAll(bot, charId, keepJobs)
    local keepMain, keepSub = bot:getMainJob(), bot:getSubJob()
    bot:unlockJob(0)
    for job = 1, 22 do
        bot:changeJob(job)
        bot:setLevel(testers.LEVEL)
    end

    local jobs = GetServerVariable('WB_TESTER_JOBS_' .. charId)
    local main, sub = math.floor(jobs / 100), jobs % 100
    if keepJobs then
        main, sub = keepMain, keepSub
    end
    if main == 0 then
        main, sub = xi.job.WAR, xi.job.SAM
    end

    bot:changeJob(main)
    bot:setLevel(testers.LEVEL)
    bot:changesJob(sub) -- (its level: half the main's, from the sub's own 75 - not setsLevel, which would set the job itself to 37)
    if SetBotCareerJob then
        SetBotCareerJob(charId, main)
    end
end

-- Back to 75 whenever a death's EXP loss takes a level off (at the cap
-- there's no EXP to spare, so every death de-levels): checked every tick,
-- put right as soon as it's alive again. Keeps the jobs it's on.
function testers.keepLevel(bot, charId)
    if not bot:isDead() and bot:getMainLvl() < testers.LEVEL then
        testers.levelAll(bot, charId, true)
        return true
    end
    return false
end

-- First login: ready it once (the char var notes it's been done for this job).
function testers.onSeen(bot, charId, state)
    if state.testerReady then
        return
    end

    state.testerReady = true
    if bot:getCharVar('[WB]TesterLevelled') == 0 then
        testers.levelAll(bot, charId)
        bot:setCharVar('[WB]TesterLevelled', 1)
    end

    if bot:getCharVar('[WB]TesterPrep') ~= bot:getMainJob() then
        testers.prepare(bot, charId)
        bot:setCharVar('[WB]TesterPrep', bot:getMainJob())
    end
end
