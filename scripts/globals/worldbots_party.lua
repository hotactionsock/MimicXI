-----------------------------------
-- xi.worldbots.party - bot parties (Phase 4).
--
-- Forming: from level 5 (PARTY_MIN_LEVEL) a bot that picks a new levelling goal often also
-- puts itself on a "seeking party" list (it keeps levelling solo while it
-- waits), with a party size in mind (WANT_SIZE: duos and trios early on,
-- mostly full parties later). Every few seconds the matchmaker groups seekers
-- within PARTY_FORM_RANGE levels of each other (everyone is synced down to its
-- lowest member - party.syncStep - so the range can be wide) who are a few
-- zone hops apart into a balanced party - a tank, a healer, a support job, then damage - and
-- forms a real engine party (FormBotParty). It waits for the size the
-- longest-waiting seeker wants, settling for one fewer every
-- SETTLE_EVERY_SEC (never below a duo). A party short of the size it wanted
-- keeps recruiting: seekers who fit join it before new parties are made. If the jobs available are lopsided it forms the
-- party anyway and designates roles: the sturdiest melee tanks, the best
-- available healer heals (see designateRoles). Bots never invite players.
--
-- Playing: the leader picks a camp suited to the party (tougher prey: Decent
-- Challenge..Tough for 3-4, Even Match..Very Tough for 5-6), looking further
-- afield and minding outclassing mobs less than a solo bot - more so the
-- better geared its members are (party.readiness) and is the only
-- one who pulls - and only when everyone's there and rested. Members follow
-- the leader, travel after it across zones, assist on its target and rest
-- between fights. Roles drive what each member does in a fight (Phase 4b).
--
-- Breaking up: after a session (PARTY_SESSION_*), when levels drift too far
-- apart, or when a member needs a job change. A party left with one member is
-- disbanded by the engine.
--
-- State: parties[leaderId] = { leaderId, members = { charId... },
--   roles = { [charId] = role }, level, size, zoneId, formedAt, untilTime }
-- (Lua-side only: a reload forgets roles, and parties then carry on with
-- roles re-designated from their jobs on first use.)
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.party = xi.worldbots.party or {}

local party = xi.worldbots.party

local PARTY_FORM_RANGE     = 10      -- forming / recruiting: highest and lowest member at most this far apart
local PARTY_BREAK_RANGE    = 15      -- a party drifting further apart than this (unless it's going well) ends
local PARTY_MIN_LEVEL      = 5       -- below this, bots solo; from here they can team up for harder early camps
local SEEK_CHANCE          = 0.35    -- on picking a levelling goal, chance to also seek a party...
local SEEK_CHANCE_READY    = 0.55    -- ...plus this much for a bot whose gear is up to date
local SEEK_TIMEOUT_SEC     = 15 * 60 -- give up seeking after this
local SEEK_TIMEOUT_SEC_13  = 30 * 60 -- ...from level 13: long enough to settle all the way down to a duo
local PARTY_MAX_HOPS       = 4       -- seekers this many zone hops apart can be grouped
local PARTY_MIN_SIZE       = 2
local PARTY_MAX_SIZE       = 6
local SETTLE_EVERY_SEC     = 3 * 60  -- a seeker settles for one member fewer this often
local RECRUIT_FOR_SEC      = 30 * 60 -- a short-handed party takes newcomers for this long after forming

-- The party size a seeker hopes for, by level: { level from, weights for sizes 2..6 }.
-- Small groups early on, mostly full parties once EXP needs them.
-- Weights for a party of 2, 3, 4, 5, 6. From level 13 bots go for full
-- parties: a party of six on Even Match .. Very Tough is the best EXP there is,
-- and parties are what open the world up (solo they only take Easy Prey).
local WANT_SIZE =
{
    { from = 13, weights = { 0, 5, 10, 15, 70 } },
    { from = 0,  weights = { 30, 30, 20, 10, 10 } },
}
local PARTY_FIRST_LEVEL    = 13      -- from here every bot looks for a party whenever it picks a goal
local SETTLE_EVERY_SEC_13  = 5 * 60  -- ...and holds out longer for a full one before settling for fewer
local PARTY_SESSION_MIN    = 60 * 60
local PARTY_SESSION_MAX    = 120 * 60
local MATCH_INTERVAL_SEC   = 10
local CHECK_INTERVAL_SEC   = 60      -- leader/member housekeeping
local FOLLOW_NEAR_YALMS    = 6       -- members idle within this of the leader
local FOLLOW_FAR_YALMS     = 12      -- ...and walk back once further than this
local COVER_FOLLOW_YALMS   = 30      -- further than this from the leader: Sneak / Invisible on the way to it
local ASSIST_RANGE_YALMS   = 60      -- notice (and go help with) a fight this far away: a member under attack, or the leader's pull
local READY_RANGE_YALMS    = 20      -- everyone this close to the leader before a pull
local READY_HPP            = 50      -- with a healer (incl. a /DNC, a healing automaton): this healthy before a pull, and
                                     -- resting below it - the healer cures the rest mid-fight (70 had parties standing about)
local READY_HPP_NO_HEALER  = 95      -- without one: back to (near) full first - nobody can cure mid-fight
local READY_MPP            = 50      -- for members who use MP
local READY_WAIT_MAX_SEC   = 3 * 60  -- a leader waits this long for members not ready (low HP/MP), then pulls anyway
local ABSENT_WAIT_MAX_SEC  = 15 * 60 -- ...and up to this long for members still on their way to it
local ABSENT_STALL_SEC     = 5 * 60  -- ...unless one has made no progress (zone, distance) in this long
local TROUBLE_HPP          = 50      -- a member this low: a resting member gets up and helps
local LOW_BUT_FIGHTING_HPP = 50      -- no tank: a member above this (but below ready) doesn't hold the pull up
local REGROUP_YALMS        = 15      -- moving as a unit: everyone this close to the leader before it walks on
local REGROUP_WAIT_MAX_SEC = 2 * 60  -- ...but a leader waits at most this long for someone stuck
local GATHER_WAIT_MAX_SEC  = 5 * 60  -- gathering in the camp zone: wait at most this long for everyone to arrive
local MEMBER_REST_MPP      = 40
local PARTY_GOAL_HOPS      = 6

-- What each main job brings (the design doc's job archetypes).
local JOB_ROLE =
{
    PLD = 'tank', NIN = 'tank', RUN = 'tank',
    WHM = 'healer', SCH = 'healer',
    RDM = 'support', BRD = 'support', COR = 'support', GEO = 'support',
    BLM = 'damage', SMN = 'damage',
}

-- Slots a party tries to fill, in order. Anything else is damage.
local COMPOSITION = { 'tank', 'healer', 'support', 'damage', 'damage', 'damage' }

-- Who can keep a party alive: jobs with cures (or Waltzes) as main, and the
-- support jobs that bring Cure.
local HEALING_MAINS = { WHM = true, RDM = true, SCH = true, PLD = true, DNC = true }
local HEALING_SUBS  = { WHM = true, RDM = true, SCH = true, DNC = true }

-- Stand-ins when a party lacks a role, best first.
local TANK_STANDINS   = { 'WAR', 'NIN', 'RUN', 'PLD', 'DRK', 'SAM', 'MNK', 'DRG' }
-- Healers (user's order, 2026-12-02): a White Mage or Scholar; else Red
-- Mage, Summoner /WHM, Dancer, Paladin (not the only tank); a Bard only as a
-- last backup with /WHM. 'MAIN/SUB' = that main with that subjob.
local HEALER_STANDINS = { 'RDM', 'SMN/WHM', 'DNC', 'PLD', 'BRD/WHM' }

-- Kept on the module table so a script reload (FileWatcher) doesn't wipe
-- every party: rebuilt records counted as brand new parties, which the
-- job/spell checks then broke up on the spot.
party._parties  = party._parties or {}
party._memberOf = party._memberOf or {}
party._seekers  = party._seekers or {}
local parties  = party._parties  -- leaderId -> party record
local memberOf = party._memberOf -- charId -> leaderId
local seekers  = party._seekers  -- charId -> { charId, level, job, zoneId, since, wantSize }
local nextMatchAt = 0

local function jobName(job)
    for name, id in pairs(xi.job) do
        if id == job then
            return name
        end
    end

    return nil
end

local function roleOfJob(job)
    return JOB_ROLE[jobName(job) or ''] or 'damage'
end

local function canHeal(mainJob, subJob)
    return HEALING_MAINS[jobName(mainJob) or ''] == true or (subJob ~= nil and HEALING_SUBS[jobName(subJob) or ''] == true)
end

-- Pets that cure count too: a Summoner's Carbuncle (Healing Ruby), and a
-- Puppetmaster's automaton with a Soulsoother or Stormwaker head. (A party
-- with Viridescent's healing automaton was treated as having no healer:
-- everyone rested to 95% before every pull.)
local HEALING_HEADS = { [xi.automaton.head.SOULSOOTHER] = true, [xi.automaton.head.STORMWAKER] = true }

local function petHeals(m)
    if m.mainJob == xi.job.SMN then
        return true
    end

    if m.mainJob == xi.job.PUP then
        local member = GetPlayerByID(m.charId)
        local head   = member and member:getAutomatonHead()
        return head ~= nil and HEALING_HEADS[head] == true
    end

    return false
end

-- Is anyone alive in the party able to cure? engine = GetBotParty(...)
local function partyHasHealer(engine)
    for _, m in ipairs(engine or {}) do
        if not m.dead and (canHeal(m.mainJob, m.subJob) or petHeals(m)) then
            return true
        end
    end

    return false
end

-- Can anyone in the party other than charId cure (a healer, a /WHM, a /DNC,
-- a healing automaton, Carbuncle)? (worldbots_dancer.lua: a Dancer who's
-- the only one keeps its TP for waltzes.)
function party.otherHealer(charId)
    for _, m in ipairs(GetBotParty(charId) or {}) do
        if m.charId ~= charId and not m.dead and (canHeal(m.mainJob, m.subJob) or petHeals(m)) then
            return true
        end
    end

    return false
end

-- A real tank in the party (a tank job, not a stand-in)?
local function partyHasTank(engine)
    for _, m in ipairs(engine or {}) do
        if not m.dead and roleOfJob(m.mainJob) == 'tank' then
            return true
        end
    end

    return false
end

local function hopsBetween(fromZone, toZone)
    if fromZone == toZone then
        return 0
    end

    local hop = GetBotRouteNextLine(fromZone, toZone)
    return hop and hop.hops or 99
end

-----------------------------------
-- Roles
-----------------------------------

-- members = { { charId, job }... } -> { [charId] = role }. Fills tank and
-- healer with stand-ins when no natural one is present, so every party has
-- someone holding hate and someone curing if at all possible.
-- Does this member fit a stand-in entry ('RDM', or 'SMN/WHM' for a main with that sub)?
local function fitsStandIn(m, entry)
    local main, sub = entry:match('^(%a+)/(%a+)$')
    main = main or entry
    if jobName(m.job) ~= main then
        return false
    end
    if sub == nil then
        return true
    end
    local p = GetPlayerByID(m.charId)
    return p ~= nil and jobName(p:getSubJob()) == sub
end

local function designateRoles(members)
    local roles = {}
    local have  = {}

    for _, m in ipairs(members) do
        roles[m.charId] = roleOfJob(m.job)
        have[roles[m.charId]] = (have[roles[m.charId]] or 0) + 1
    end

    local function standIn(role, preferred)
        if have[role] then
            return
        end

        for _, name in ipairs(preferred) do
            for _, m in ipairs(members) do
                local current = roles[m.charId]
                -- Don't strip the only tank/healer to make another.
                if fitsStandIn(m, name) and current ~= 'tank' and current ~= 'healer' then
                    roles[m.charId] = role
                    have[role] = 1
                    return
                end
            end
        end
    end

    standIn('tank', TANK_STANDINS)
    standIn('healer', HEALER_STANDINS)

    return roles
end

-----------------------------------
-- Registry helpers
-----------------------------------

local function partyOf(charId)
    local leaderId = memberOf[charId] or (parties[charId] and charId)
    return leaderId and parties[leaderId] or nil
end

local function forgetParty(record)
    for _, id in ipairs(record.members) do
        memberOf[id] = nil
    end

    memberOf[record.leaderId] = nil
    parties[record.leaderId]  = nil
end

local adoptEngineParty

-- A party formed for it from outside (worldbots_endgame.lua FormBotParty):
-- drop whatever record each member still had (Raubahn's from the last camp
-- named Khorus leader - so he went to "meet the party" and dropped the camp)
-- and read the new one from the engine.
function party.refreshFromEngine(charIds, now)
    for _, id in ipairs(charIds) do
        local stale = partyOf(id)
        if stale then
            forgetParty(stale)
        end
    end
    local record = charIds[1] and adoptEngineParty(charIds[1], now) or nil
    if record then
        record.noSync = true -- (endgame parties: everyone at their own level)
    end
    return record
end

-- Rebuilds a record from the engine party (after a script reload, or a party
-- the matchmaker didn't make - e.g. a GM-formed one).
adoptEngineParty = function(charId, now)
    local engine = GetBotParty(charId)
    if engine == nil then
        return nil
    end

    local leaderId, members, list, minLevel = nil, {}, {}, nil
    for _, m in ipairs(engine) do
        if m.isLeader then
            leaderId = m.charId
        end

        table.insert(members, m.charId)
        table.insert(list, { charId = m.charId, job = m.mainJob })
        local level = GetBotTrueLevel(m.charId)
        if level == nil or level <= 0 then
            level = m.level
        end
        minLevel = math.min(minLevel or level, level)
    end

    if leaderId == nil then
        return nil
    end

    local record =
    {
        leaderId  = leaderId,
        members   = members,
        roles     = designateRoles(list),
        level     = minLevel or 1, -- the party's level: its lowest member, all synced to it (see party.huntLevel)
        size      = #members,
        formedAt  = now,
        untilTime = now + math.random(PARTY_SESSION_MIN, PARTY_SESSION_MAX),
    }

    parties[leaderId] = record
    for _, id in ipairs(members) do
        if id ~= leaderId then
            memberOf[id] = leaderId
        end
    end

    return record
end

-- The bot's party record, or nil if it isn't in a party.
function party.get(bot, charId, now)
    if bot:getPartySize() <= 1 then
        local stale = partyOf(charId)
        if stale then
            forgetParty(stale)
        end

        return nil
    end

    return partyOf(charId) or adoptEngineParty(charId, now)
end

-- The bot's party role ('tank', 'healer', 'support', 'damage'), or nil solo.
function party.role(bot, charId, now)
    local record = party.get(bot, charId, now)
    return record and record.roles[charId] or nil
end

-- How many fight together (1 solo) - widens prey (IsBotPrey).
-- Harder mobs need a healer AND a tank (user's rule, 2026-12-02: "anything
-- below a 6 man party begs for trouble unless that group includes at least
-- 1 healer and tank"; 80+ mobs never without a full balanced party). Judged
-- by main jobs (worldbots_jobs ROLE_OF: WHM/SCH heal, PLD/NIN/RUN tank) of
-- living members in its zone - or only those within `radius` when given.
-- A party lacking either hunts as a pair does (UNBALANCED_SIZE): Even Match
-- at most, no Tough or harder, no NM above Decent Challenge.
local UNBALANCED_SIZE = 2

-- How good a healer a job is: 0 White Mage / Scholar, then the stand-ins
-- in order (1 RDM ...), nil for none.
function party.healerRank(mainJob, subJob)
    local name = jobName(mainJob)
    if name == 'WHM' or name == 'SCH' then
        return 0
    end
    for i, entry in ipairs(HEALER_STANDINS) do
        local main, sub = entry:match('^(%a+)/(%a+)$')
        if (main or entry) == name and (sub == nil or jobName(subJob) == sub) then
            return i
        end
    end
    return nil
end

function party.balanced(bot, radius)
    local engine = GetBotParty(bot:getID())
    if engine == nil then
        return false, false, false
    end
    local roleOf = xi.worldbots.jobs and xi.worldbots.jobs.roleOf
    if roleOf == nil then
        return true, true, true -- (jobs not loaded: as before)
    end

    -- The healer: a White Mage / Scholar, or the stand-in its party named
    -- (HEALER_STANDINS); the tank: a tank job not doing the healing.
    local record = partyOf(bot:getID())
    local named  = record and record.roles or {}
    local healer, tank = false, false
    for _, m in ipairs(engine) do
        if not m.dead and m.zoneId == bot:getZoneID() then
            local near = true
            if radius then
                local dx, dz = m.x - bot:getXPos(), m.z - bot:getZPos()
                near = math.sqrt(dx * dx + dz * dz) <= radius
            end
            if near then
                local role = roleOf(m.mainJob)
                healer = healer or role == 'healer' or named[m.charId] == 'healer'
                tank   = tank or (role == 'tank' and named[m.charId] ~= 'healer')
            end
        end
    end
    return healer and tank, healer, tank
end

-- What a group of this many with these jobs may take on.
local function rolesCap(bot, n, radius)
    if n > UNBALANCED_SIZE and not party.balanced(bot, radius) then
        return UNBALANCED_SIZE
    end
    return n
end

function party.huntSize(bot)
    return rolesCap(bot, math.max(1, bot:getPartySize()))
end

-- Members actually with it (alive, in its zone, close): what a pull is sized
-- for - two bots at camp pulled for three while the third was still lost.
local PRESENT_YALMS = 40

function party.presentSize(bot)
    local engine = GetBotParty(bot:getID())
    if engine == nil then
        return 1
    end

    local n = 0
    for _, m in ipairs(engine) do
        if not m.dead and m.zoneId == bot:getZoneID() then
            local dx, dz = m.x - bot:getXPos(), m.z - bot:getZPos()
            if math.sqrt(dx * dx + dz * dz) <= PRESENT_YALMS then
                n = n + 1
            end
        end
    end

    return rolesCap(bot, math.max(1, n), PRESENT_YALMS)
end

-- The lowest true (unsynced) level in the party led by leaderId, and whose it
-- is: what the party is synced to (party.syncStep). nil if unknown.
local function lowestTrueLevel(leaderId)
    local low, lowId = nil, nil
    for _, m in ipairs(GetBotParty(leaderId) or {}) do
        local level = GetBotTrueLevel(m.charId)
        if level == nil or level <= 0 then
            level = m.level -- not a bot (a player in the party): as it stands
        end

        if level and level > 0 and (low == nil or level < low) then
            low, lowId = level, m.charId
        end
    end

    return low, lowId
end

-- Is this bot a capped one, mentoring (worldbots_capped.lua)?
local function isMentor(charId)
    local bot = GetPlayerByID(charId)
    if bot and xi.worldbots.campaign and not xi.worldbots.campaign.allowsMentoring(bot) then
        return false -- on a campaign of its own (a treasure hunt): it parties as a peer
    end

    return (xi.worldbots.capped ~= nil and xi.worldbots.capped.isId(charId)) or
        (xi.worldbots.mentor ~= nil and xi.worldbots.mentor.isMentoring(charId)) -- a friend's mentor (worldbots_mentor.lua)
end

-- The party's lowest and highest true levels. A mentor doesn't count -
-- unless everyone is one.
local function trueRange(leaderId)
    local low, high = nil, nil
    local allLow, allHigh = nil, nil
    for _, m in ipairs(GetBotParty(leaderId) or {}) do
        local level = GetBotTrueLevel(m.charId)
        if level == nil or level <= 0 then
            level = m.level
        end

        if level and level > 0 then
            allLow  = math.min(allLow or level, level)
            allHigh = math.max(allHigh or level, level)
            if not isMentor(m.charId) then
                low  = math.min(low or level, level)
                high = math.max(high or level, level)
            end
        end
    end

    if low == nil then
        return allLow, allHigh
    end

    return low, high
end

-- Does this party (or chosen list) already have its one mentor?
local function hasMentor(ids)
    for _, id in ipairs(ids) do
        if isMentor(id) then
            return true
        end
    end

    return false
end

-- Can seeker c join a party whose levels run low..high (range: how far
-- apart they may be)? A mentor fits any party from MENTOR_MIN_LEVEL.
local function levelFits(c, low, high, range)
    if c.mentor then
        return low >= xi.worldbots.capped.MENTOR_MIN_LEVEL
    end

    return math.max(high, c.level) - math.min(low, c.level) <= range
end

-- Level used for prey, camps and zones: the party's level - its lowest
-- member's, which everyone is synced down to (party.syncStep). Mobs that con
-- Decent Challenge .. Tough at that level are what pay a synced party, and
-- what its lowest member can stand up to.
function party.huntLevel(bot, charId, now)
    local record = party.get(bot, charId, now)
    local level  = record and record.level or bot:getMainLvl()
    -- Its sponsor sent it to train in a zone below it: hunt as the zone's level.
    local campaign = xi.worldbots.campaign
    local zoneLevel = record == nil and campaign and campaign.zoneHuntLevel and campaign.zoneHuntLevel(bot, bot:getZoneID())
    return zoneLevel and math.min(level, zoneLevel) or level
end

local function rollWantSize(level)
    for _, band in ipairs(WANT_SIZE) do
        if level >= band.from then
            local total = 0
            for _, w in ipairs(band.weights) do
                total = total + w
            end

            local roll = math.random(1, total)
            for i, w in ipairs(band.weights) do
                roll = roll - w
                if roll <= 0 then
                    return i + 1
                end
            end
        end
    end

    return PARTY_MIN_SIZE
end

-- The size a seeker will settle for now: what it wanted, one fewer for every
-- SETTLE_EVERY_SEC it has waited, never below a duo.
local function settleSize(seeker, now)
    local every   = (seeker.level or 0) >= PARTY_FIRST_LEVEL and SETTLE_EVERY_SEC_13 or SETTLE_EVERY_SEC
    local settled = (seeker.wantSize or 3) - math.floor((now - seeker.since) / every)
    return math.max(PARTY_MIN_SIZE, settled)
end

-- How up to date the gear is (0..1, GetBotGearReadiness): the bot's own when
-- solo, its party's average in a party.
function party.readiness(bot, charId, now)
    local record = party.get(bot, charId, now)
    if record == nil then
        return GetBotGearReadiness(charId).score or 0
    end

    local total, count = 0, 0
    for _, id in ipairs(record.members) do
        if GetPlayerByID(id) then
            total = total + (GetBotGearReadiness(id).score or 0)
            count = count + 1
        end
    end

    return count > 0 and total / count or 0
end

function party.isLeader(bot, charId, now)
    local record = party.get(bot, charId, now)
    return record ~= nil and record.leaderId == charId
end

-----------------------------------
-- Seeking and matchmaking
-----------------------------------

-- Called when a bot picks a new levelling goal: maybe put it on the list.
function party.maybeSeek(bot, charId, now)
    local state = xi.worldbots.internal and xi.worldbots.internal.getState(charId, now)
    if
        (xi.worldbots.testers and xi.worldbots.testers.is(charId)) or -- a tester: only the parties a test puts it in
        (state and now < (state.noPartyUntil or 0)) or -- its sponsor took it out of one
        (state and state.bcnmPlan) or -- on its way to buy a battlefield orb (worldbots_bcnm.lua)
        (xi.worldbots.bcnm and xi.worldbots.bcnm.busy(charId)) or
        (xi.worldbots.endgame and xi.worldbots.endgame.busy and xi.worldbots.endgame.busy(charId)) or -- called to its linkshell's event
        (state and state.goal and state.goal.kind == 'craft') or -- off to craft (worldbots_craft.lua)
        (state and xi.worldbots.shop.onScrollTrip(state, now)) or -- buying its spells (worldbots_shop.lua)
        (xi.worldbots.campaign and not xi.worldbots.campaign.allowsParty(bot)) or
        bot:getPartySize() > 1 or
        seekers[charId] or
        bot:getMainLvl() < PARTY_MIN_LEVEL
    then
        return
    end

    -- A veteran may go and help a low-level friend instead (worldbots_mentor.lua).
    if xi.worldbots.mentor and xi.worldbots.mentor.consider(bot, charId, now) then
        return
    end

    -- Well-geared bots look for a party far more often: they're ready to push on.
    -- From PARTY_FIRST_LEVEL, always: partying is the point.
    -- Personality: social bots look for company more, loners less - even
    -- past PARTY_FIRST_LEVEL a loner sometimes goes it alone.
    local ready  = GetBotGearReadiness(charId).score or 0
    local social = xi.worldbots.relations and xi.worldbots.relations.seekFactor(bot) or 1
    local chance = bot:getMainLvl() >= PARTY_FIRST_LEVEL and math.min(1, social + 0.3) or (SEEK_CHANCE + SEEK_CHANCE_READY * ready) * social

    -- At the level cap: looking for a party to mentor, some of the time
    -- (worldbots_capped.lua) - the rest goes to its capped goals.
    local mentor = isMentor(charId)
    if mentor then
        chance = xi.worldbots.capped.MENTOR_SEEK * math.min(1, social + 0.3)
    end

    if math.randomFloat(0, 1) < chance then
        seekers[charId] =
        {
            mentor = mentor,
            charId = charId,
            sub    = bot:getSubJob(),
            level  = bot:getMainLvl(),
            job    = bot:getMainJob(),
            zoneId = bot:getZoneID(),
            since  = now,
            wantSize = rollWantSize(bot:getMainLvl()),
        }
    end
end

function party.stopSeeking(charId)
    seekers[charId] = nil
end

-- Chooses up to size seekers around an anchor, filling COMPOSITION slots
-- first, then anyone left. Returns the chosen list.
local function compose(anchor, candidates, size)
    local chosen, used, need = { anchor }, { [anchor.charId] = true }, {}

    -- Friends first, strangers next, and nobody the anchor can't stand
    -- (worldbots_relations.lua).
    if xi.worldbots.relations then
        candidates = xi.worldbots.relations.rankForParty(anchor.charId, candidates)
    end

    for _, role in ipairs(COMPOSITION) do
        need[role] = (need[role] or 0) + 1
    end

    need[roleOfJob(anchor.job)] = (need[roleOfJob(anchor.job)] or 1) - 1

    -- One mentor at most (worldbots_capped.lua) - unless the anchor is one:
    -- a party of capped bots.
    local mentors = anchor.mentor and -99 or 0
    local function mentorOk(c)
        return not c.mentor or mentors < 1
    end

    local function take(c)
        table.insert(chosen, c)
        used[c.charId] = true
        if c.mentor then
            mentors = mentors + 1
        end
    end

    -- First pass: fill the roles the party wants.
    for _, c in ipairs(candidates) do
        if #chosen >= size then
            break
        end

        local role = roleOfJob(c.job)
        if not used[c.charId] and mentorOk(c) and (need[role] or 0) > 0 then
            take(c)
            need[role] = need[role] - 1
        end
    end

    -- Second pass: lopsided is better than empty - take whoever's left.
    for _, c in ipairs(candidates) do
        if #chosen >= size then
            break
        end

        if not used[c.charId] and mentorOk(c) then
            take(c)
        end
    end

    -- At least one source of healing if any candidate brings it: take one in
    -- (in place of the last damage dealer if the party is full). Without one
    -- the party rests to full before every pull (READY_HPP_NO_HEALER).
    local healed = false
    for _, c in ipairs(chosen) do
        healed = healed or canHeal(c.job, c.sub)
    end

    if not healed then
        for _, c in ipairs(candidates) do
            if not used[c.charId] and mentorOk(c) and canHeal(c.job, c.sub) then
                if #chosen >= size then
                    for i = #chosen, 2, -1 do
                        if roleOfJob(chosen[i].job) == 'damage' then
                            used[chosen[i].charId] = nil
                            table.remove(chosen, i)
                            break
                        end
                    end
                end

                if #chosen < size then
                    take(c)
                end

                break
            end
        end
    end

    return chosen
end

-- Forms a party from chosen seekers. The leader pulls, so it's the tank (a
-- designated one if need be); otherwise the highest level, longest wait on ties.
local function formParty(chosen, now, keepFirstAsLeader)
    if not keepFirstAsLeader then
        local list = {}
        for _, c in ipairs(chosen) do
            table.insert(list, { charId = c.charId, job = c.job })
        end

        local planned = designateRoles(list)
        table.sort(chosen, function(a, b)
            local aTank, bTank = planned[a.charId] == 'tank', planned[b.charId] == 'tank'
            if aTank ~= bTank then
                return aTank
            end

            if a.level ~= b.level then
                return a.level > b.level
            end

            return a.since < b.since
        end)
    end

    local leader    = chosen[1]
    local memberIds = {}
    local minLevel  = leader.level
    for i = 2, #chosen do
        table.insert(memberIds, chosen[i].charId)
        minLevel = math.min(minLevel, chosen[i].level)
    end

    local joined = FormBotParty(leader.charId, memberIds)
    if joined == 0 then
        return nil
    end

    -- Only those who actually joined (someone may have despawned meanwhile).
    local engine = GetBotParty(leader.charId) or {}
    local inParty = {}
    for _, m in ipairs(engine) do
        inParty[m.charId] = true
    end

    local members, list = {}, {}
    for _, c in ipairs(chosen) do
        seekers[c.charId] = nil
        if inParty[c.charId] then
            table.insert(members, c.charId)
            table.insert(list, { charId = c.charId, job = c.job })
        end
    end

    local record =
    {
        leaderId  = leader.charId,
        members   = members,
        roles     = designateRoles(list),
        level     = minLevel, -- the party's level: its lowest member, all synced to it (see party.huntLevel)
        size      = #members,
        wantSize  = #members, -- the matchmaker raises this to what the party was formed for
        formedAt  = now,
        untilTime = now + math.random(PARTY_SESSION_MIN, PARTY_SESSION_MAX),
    }

    parties[leader.charId] = record
    for _, id in ipairs(members) do
        if id ~= leader.charId then
            memberOf[id] = leader.charId
        end
    end

    -- Activity log: who joined whose party, as what.
    local leaderBot = GetPlayerByID(leader.charId)
    for _, id in ipairs(members) do
        local member = GetPlayerByID(id)
        if member and leaderBot then
            if id == leader.charId then
                xi.worldbots.log.formedParty(member, #members)
            else
                xi.worldbots.log.joinedParty(member, leaderBot:getName(), record.roles[id] or 'damage', #members)
                xi.worldbots.social.onJoinedParty(member, id, xi.worldbots.internal.getState(id, now), now, leader.charId)
            end
        end
    end

    return record
end

local CAMP_OPTIONS = 8 -- the leader's best few, re-scored for everyone's trip

-- The camp that suits the whole party best, or nil.
local function campForEveryone(record, leaderBot)
    local api     = xi.worldbots.internal
    local options = api.levelingOptions and api.levelingOptions(leaderBot, leaderBot:getZoneID()) or {}
    if #options == 0 then
        return nil
    end

    local zones = {}
    for _, id in ipairs(record.members) do
        local member = GetPlayerByID(id)
        if member then
            table.insert(zones, member:getZoneID())
        end
    end

    local decay = api.partyHopDecay(leaderBot)
    local best, bestScore = nil, -1
    for i = 1, math.min(CAMP_OPTIONS, #options) do
        local option = options[i]
        local hops, counted = 0, 0
        for _, zoneId in ipairs(zones) do
            if zoneId == option.zoneId then
                counted = counted + 1
            else
                local route = GetBotRouteNextLine(zoneId, option.zoneId)
                if route and route.hops then
                    hops    = hops + route.hops
                    counted = counted + 1
                end
            end
        end

        local meanHops = counted > 0 and hops / counted or option.hops
        local score    = option.quality * decay ^ meanHops
        if option.safe and score > bestScore then
            best, bestScore = option.zoneId, score
        end
    end

    return best or options[1].zoneId
end

-- Picks the party's camp from the leader's zone, then points everyone at it.
local function sendToCamp(record, now)
    local leaderBot = GetPlayerByID(record.leaderId)
    if leaderBot == nil then
        return
    end

    -- Getting to the first camp, everyone makes their own way there. Once
    -- they've all met up the party moves as one (party.holdForParty).
    record.assembled = false

    -- Scored as a party (worldbots.lua levelingOptions), and from where
    -- everyone is: a camp next to the leader but four zones from the rest
    -- costs the rest the walk. Each option's quality, discounted for the
    -- average trip there over all members.
    local camp = campForEveryone(record, leaderBot)
    if camp == nil then
        local zones = xi.worldbots.levelingZones(record.level, leaderBot:getZoneID(), PARTY_GOAL_HOPS, record.size, leaderBot:getID())
        camp = zones[1] and zones[1].zoneId or leaderBot:getZoneID()
    end
    record.zoneId = camp

    local api = xi.worldbots.internal
    for _, id in ipairs(record.members) do
        local state = api.getState(id, now)
        if xi.worldbots.bcnm and xi.worldbots.bcnm.busy(id) then
            -- on a battlefield run: the run moves it (worldbots_bcnm.lua)
        elseif id == record.leaderId then
            api.setGoal(id, state, 'level', camp)
        else
            api.setGoal(id, state, 'party', camp)
        end
    end
end

-- A short-handed party takes in seekers who fit: near the leader, close in
-- level, roles it lacks first. Returns how many joined.
local function recruit(record, list, now)
    if
        (record.size or 0) >= (record.wantSize or 0) or
        now >= (record.formedAt or 0) + RECRUIT_FOR_SEC
    then
        return 0
    end

    local leaderBot = GetPlayerByID(record.leaderId)
    if leaderBot == nil or leaderBot:getPartySize() >= PARTY_MAX_SIZE then
        return 0
    end

    local have = {}
    for _, role in pairs(record.roles) do
        have[role] = (have[role] or 0) + 1
    end

    local low, high = trueRange(record.leaderId)
    low, high = low or record.level, high or record.level

    local memberIds = {}
    for _, m in ipairs(GetBotParty(record.leaderId) or {}) do
        table.insert(memberIds, m.charId)
    end

    local mentored = hasMentor(memberIds)

    local fits = {}
    for _, c in ipairs(list) do
        if
            seekers[c.charId] and
            not (xi.worldbots.bcnm and xi.worldbots.bcnm.busy(c.charId)) and
            not (xi.worldbots.endgame and xi.worldbots.endgame.busy and xi.worldbots.endgame.busy(c.charId)) and
            not (c.mentor and mentored) and
            levelFits(c, low, high, PARTY_FORM_RANGE) and
            hopsBetween(leaderBot:getZoneID(), c.zoneId) <= PARTY_MAX_HOPS
        then
            table.insert(fits, c)
        end
    end

    -- Missing roles first (no tank, no healer...), then the leader's friends,
    -- then longest waiting. Nobody the leader can't stand (worldbots_relations.lua).
    table.sort(fits, function(a, b)
        return a.since < b.since
    end)

    if xi.worldbots.relations then
        fits = xi.worldbots.relations.rankForParty(record.leaderId, fits)
    end

    local order = {}
    for i, c in ipairs(fits) do
        order[c.charId] = i
    end

    table.sort(fits, function(a, b)
        local aMissing, bMissing = have[roleOfJob(a.job)] == nil, have[roleOfJob(b.job)] == nil
        if aMissing ~= bMissing then
            return aMissing
        end

        return order[a.charId] < order[b.charId]
    end)

    local room, ids = math.min(record.wantSize, PARTY_MAX_SIZE) - leaderBot:getPartySize(), {}
    for i = 1, math.min(room, #fits) do
        table.insert(ids, fits[i].charId)
    end

    if #ids == 0 or FormBotParty(record.leaderId, ids) == 0 then
        return 0
    end

    local inParty = {}
    for _, m in ipairs(GetBotParty(record.leaderId) or {}) do
        inParty[m.charId] = true
    end

    local api, list2, joined = xi.worldbots.internal, {}, 0
    for _, id in ipairs(ids) do
        seekers[id] = nil
        if inParty[id] then
            table.insert(record.members, id)
            memberOf[id] = record.leaderId
            joined = joined + 1
        end
    end

    for _, id in ipairs(record.members) do
        local bot = GetPlayerByID(id)
        table.insert(list2, { charId = id, job = bot and bot:getMainJob() or 0 })
    end

    record.roles = designateRoles(list2)
    record.size  = #record.members

    for _, id in ipairs(ids) do
        local member = inParty[id] and GetPlayerByID(id)
        if member then
            local state = api.getState(id, now)
            xi.worldbots.log.joinedParty(member, leaderBot:getName(), record.roles[id] or 'damage', record.size)
            xi.worldbots.social.onJoinedParty(member, id, state, now, record.leaderId)
            if not (xi.worldbots.bcnm and xi.worldbots.bcnm.busy(id)) then
                api.setGoal(id, state, 'party', record.zoneId or leaderBot:getZoneID())
            end
        end
    end

    return joined
end

-- Runs from any awake zone's tick (throttled): fills short-handed parties,
-- then groups the remaining seekers into new ones.
function party.matchmake(now)
    if now < nextMatchAt then
        return
    end

    nextMatchAt = now + MATCH_INTERVAL_SEC

    -- Drop stale seekers (despawned, already partied, timed out).
    local list = {}
    for id, s in pairs(seekers) do
        local bot = GetPlayerByID(id)
        if
            bot == nil or
            bot:getPartySize() > 1 or
            (xi.worldbots.campaign and not xi.worldbots.campaign.allowsParty(bot)) or
            -- Called to a linkshell event since it started looking (Gentiana,
            -- called for Simurgh, was formed into a battlefield party).
            (xi.worldbots.endgame and xi.worldbots.endgame.busy and xi.worldbots.endgame.busy(id)) or
            now >= s.since + (s.level >= PARTY_FIRST_LEVEL and SEEK_TIMEOUT_SEC_13 or SEEK_TIMEOUT_SEC)
        then
            seekers[id] = nil
        else
            s.level  = bot:getMainLvl()
            s.job    = bot:getMainJob()
            s.sub    = bot:getSubJob()
            s.zoneId = bot:getZoneID()
            table.insert(list, s)
        end
    end

    -- Longest-waiting first, as the anchor of each attempt.
    table.sort(list, function(a, b)
        return a.since < b.since
    end)

    -- Parties still looking for members get first pick.
    for _, record in pairs(parties) do
        recruit(record, list, now)
    end

    for _, anchor in ipairs(list) do
        if seekers[anchor.charId] then
            local candidates = {}
            for _, c in ipairs(list) do
                if
                    c.charId ~= anchor.charId and
                    seekers[c.charId] and
                    (anchor.mentor and c.mentor or not anchor.mentor) and -- a mentor only anchors a capped party
                    levelFits(c, anchor.level - PARTY_FORM_RANGE / 2, anchor.level + PARTY_FORM_RANGE / 2, PARTY_FORM_RANGE) and
                    hopsBetween(anchor.zoneId, c.zoneId) <= PARTY_MAX_HOPS
                then
                    table.insert(candidates, c)
                end
            end

            -- Enough for the size it'll settle for now: take up to the size it wanted.
            if #candidates + 1 >= settleSize(anchor, now) then
                local size   = math.min(anchor.wantSize or PARTY_MAX_SIZE, PARTY_MAX_SIZE)
                local record = formParty(compose(anchor, candidates, size), now)
                if record then
                    record.wantSize = math.max(record.size, size)
                    sendToCamp(record, now)
                end
            end
        end
    end
end

-- GM: force a party of these bots (first = leader). Returns the record or nil.
function party.forceForm(charIds, now)
    local chosen = {}
    for i, id in ipairs(charIds) do
        local bot = GetPlayerByID(id)
        if bot then
            table.insert(chosen, { charId = id, level = bot:getMainLvl(), job = bot:getMainJob(), zoneId = bot:getZoneID(), since = now - (100 - i) })
        end
    end

    if #chosen < 2 then
        return nil
    end

    -- Keep the GM's choice of leader.
    local record = formParty(chosen, now, true)
    if record then
        sendToCamp(record, now)
    end

    return record
end

-- GM: breaks up every bot party (whose leader is in zoneId, if given).
-- Returns how many.
function party.disbandAll(now, zoneId)
    local list = {}
    for _, record in pairs(parties) do
        local leader = GetPlayerByID(record.leaderId)
        if zoneId == nil or (leader and leader:getZoneID() == zoneId) then
            table.insert(list, record)
        end
    end

    for _, record in ipairs(list) do
        party.disband(record, now, 'a GM broke it up')
    end

    return #list
end

-- Breaks the party up and sends everyone back to their own goals.
-- Its sponsor's "leave party" (the website): out of it now, or - mid-fight -
-- as soon as the fight is over (worldbots.lua calls this again then), and no
-- new party for 30 minutes either way. A party the bots' record has but the
-- engine doesn't (or the other way round) counts. Returns 'left',
-- 'after_fight' or 'none'.
function party.sponsorLeave(bot, charId, now)
    local api   = xi.worldbots.internal
    local state = api.getState(charId, now)
    party.stopSeeking(charId)
    if state then
        state.noPartyUntil = now + 30 * 60
    end

    local inEngine = bot:getPartySize() > 1 or GetBotParty(charId) ~= nil
    local record   = partyOf(charId)
    if not inEngine and record == nil then
        if state then
            state.leavePartyAfterFight = nil
        end
        return 'none'
    end

    if bot:isEngaged() then
        if state then
            state.leavePartyAfterFight = true
        end
        return 'after_fight'
    end

    if state then
        state.leavePartyAfterFight = nil
    end
    record = record or (inEngine and party.get(bot, charId, now)) or nil
    if record and record.leaderId == charId then
        party.disband(record, now, 'their sponsor asked')
    else
        if record then
            xi.worldbots.log.leftParty(bot, "at its sponsor's request", math.floor((now - (record.formedAt or now)) / 60))
            forgetParty(record)
        end
        LeaveBotParty(charId)
    end
    if state and state.goal and (state.goal.kind == 'party' or state.goal.kind == 'level') then
        state.goal = nil -- (a fresh, solo goal)
    end
    return 'left'
end

-- It can't get to its party without passing somewhere that keeps killing it
-- (worldbots.lua): leave (a leader ends it), and no new party for a while.
function party.leaveUnreachable(bot, charId, now, why)
    local api   = xi.worldbots.internal
    local state = api.getState(charId, now)
    party.stopSeeking(charId)
    if state then
        state.noPartyUntil = now + 20 * 60
    end

    local record = partyOf(charId) or party.get(bot, charId, now)
    if record and record.leaderId == charId then
        party.disband(record, now, why)
    else
        if record then
            xi.worldbots.log.leftParty(bot, why, math.floor((now - (record.formedAt or now)) / 60))
            forgetParty(record)
        end
        LeaveBotParty(charId)
    end
end

function party.disband(record, now, reason)
    local api     = xi.worldbots.internal

    -- How the session went changes how they feel about each other (worldbots_relations.lua).
    if xi.worldbots.relations then
        pcall(xi.worldbots.relations.onPartyEnded, record, now)
    end
    local minutes = math.floor((now - record.formedAt) / 60)
    for _, id in ipairs(record.members) do
        local member = GetPlayerByID(id)
        if member and member:getPartySize() > 1 then
            xi.worldbots.log.leftParty(member, reason and ('the party broke up: ' .. reason) or 'the party broke up', minutes)
            xi.worldbots.social.onLeftParty(member, id, api.getState(id, now), now)
        end

        LeaveBotParty(id)
        local state = api.getState(id, now)
        if state.goal and (state.goal.kind == 'party' or state.goal.kind == 'level') then
            state.goal = nil -- pick a fresh (solo) goal
        end
    end

    forgetParty(record)
end

-----------------------------------
-- Playing as a party
-----------------------------------

-- Is everyone here, alive and rested enough for the leader to pull?
-- Stragglers: a member who held the party up for a whole wait (stuck, lost,
-- dead far away) is excused from the waits until they're back with the group,
-- so one lost member can't make the rest stand around wait after wait.
local function isExcused(record, memberId)
    return record.excused ~= nil and record.excused[memberId] ~= nil
end

local function excuse(record, memberIds)
    record.excused = record.excused or {}
    for _, id in ipairs(memberIds) do
        record.excused[id] = true
    end
end

local function nearLeader(m, here, zoneId, range)
    if m.zoneId ~= zoneId then
        return false
    end

    local dx, dz = m.x - here.x, m.z - here.z
    return math.sqrt(dx * dx + dz * dz) <= range
end

-- Everyone (not excused) close by and rested enough to pull? Second value:
-- the members holding things up.
local function everyoneReady(bot, charId, record)
    local engine = GetBotParty(charId)
    if engine == nil then
        return true, {}
    end

    local here     = { x = bot:getXPos(), z = bot:getZPos() }
    local zoneId   = bot:getZoneID()
    local waiting  = {}
    local readyHpp = partyHasHealer(engine) and READY_HPP or READY_HPP_NO_HEALER

    -- Personality: a reckless leader pulls before everyone's topped up, a
    -- careful one waits for more (worldbots_relations.lua).
    if xi.worldbots.relations then
        local reckless = xi.worldbots.relations.trait(bot, 'reckless')
        readyHpp = math.max(40, math.min(100, readyHpp + math.floor((0.5 - reckless) * 30)))
    end

    -- A member only a little low (here, alive, MP fine) doesn't hold the
    -- pull up - up to a third of the party (at least one) - when there's
    -- someone to cure it mid-fight (a healer: a /DNC, a healing automaton,
    -- Carbuncle...), or no real tank whose hate it would be guarding. (Two
    -- DRGs, a Soulsoother automaton and a /DNC stood about because the
    -- leader was at 68%.)
    local absent      = {}
    local noTank      = not partyHasTank(engine)
    local lowAllowed  = (noTank or partyHasHealer(engine)) and math.max(1, math.floor(#engine / 3)) or 0
    local restingLow  = {}

    -- The leader too: a little low counts as above; lower, it rests first.
    if bot:getHPP() < readyHpp then
        if lowAllowed > 0 and bot:getHPP() >= LOW_BUT_FIGHTING_HPP then
            table.insert(restingLow, charId)
        else
            table.insert(waiting, charId)
        end
    end

    for _, m in ipairs(engine) do
        if m.charId ~= charId then
            local close = not m.dead and nearLeader(m, here, zoneId, READY_RANGE_YALMS)
            if close and record.excused then
                record.excused[m.charId] = nil -- back with the group
            end

            if not close and not isExcused(record, m.charId) then
                table.insert(absent, m)
            end

            if not isExcused(record, m.charId) then
                local role   = record.roles[m.charId]
                local mpOk   = not ((role == 'healer' or role == 'support') and m.mpp < READY_MPP)
                local ready  = close and m.hpp >= readyHpp and mpOk
                if not ready then
                    if close and mpOk and #restingLow < lowAllowed and m.hpp >= LOW_BUT_FIGHTING_HPP then
                        table.insert(restingLow, m.charId)
                    else
                        table.insert(waiting, m.charId)
                    end
                end
            end
        end
    end

    return #waiting == 0, waiting, absent
end

-- The leader's pull check. A straggler (stuck, lost, or dead far away) only
-- holds the party up for READY_WAIT_MAX_SEC.
function party.readyToPull(bot, charId, now)
    local record = party.get(bot, charId, now)
    if record == nil or record.leaderId ~= charId then
        return true
    end

    local ready, waiting, absent = everyoneReady(bot, charId, record)
    if ready then
        record.waitSince = nil
        return true
    end

    record.waitSince = record.waitSince or now

    -- Members not here yet but still on their way (changing zones, or
    -- getting closer): no pulling without them - a camp starts with the whole
    -- party. Up to ABSENT_WAIT_MAX_SEC; one that's dead, or has made no
    -- progress in ABSENT_STALL_SEC, doesn't hold it up.
    if #absent > 0 and now < record.waitSince + ABSENT_WAIT_MAX_SEC then
        record.travelWatch = record.travelWatch or {}
        local coming = false
        for _, m in ipairs(absent) do
            local d = -1
            if m.zoneId == bot:getZoneID() then
                local dx, dz = m.x - bot:getXPos(), m.z - bot:getZPos()
                d = math.sqrt(dx * dx + dz * dz)
            end

            local w = record.travelWatch[m.charId]
            if w == nil or w.zoneId ~= m.zoneId or (d >= 0 and w.dist >= 0 and d < w.dist - 10) then
                w = { zoneId = m.zoneId, dist = d, at = now }
                record.travelWatch[m.charId] = w
            end

            if not m.dead and now < w.at + ABSENT_STALL_SEC then
                coming = true
            end
        end

        if coming then
            return false
        end
    end
    if now >= record.waitSince + READY_WAIT_MAX_SEC then
        -- Waited long enough: carry on, and stop waiting on these ones until
        -- they're back (else every pull would wait the full time again).
        excuse(record, waiting)
        record.waitSince = nil
        return true
    end

    return false
end

-----------------------------------
-- A good party holds together. Once it has been going a while
-- (GOOD_JUDGED_AFTER_SEC) and its EXP/hour is good for its level, it stays
-- together for at least HOLD_MIN_SEC from forming - and, past its planned
-- end, for HOLD_EXTEND_SEC at a time while it stays good: nobody leaves to
-- buy spells, change jobs or log off, and levels drifting apart don't end
-- it. Unless deaths have broken it: DEATHS_BREAK deaths (or half the party,
-- if more) within DEATH_WINDOW_SEC, or half of it lying dead at once - then
-- the normal rules apply again.
-----------------------------------
local GOOD_JUDGED_AFTER_SEC = 10 * 60
local PARTY_GRACE_SEC       = 30 * 60 -- a new party holds together this long, whatever (party.holdsTogether)
local GOOD_EXP_PER_LEVEL    = 120     -- per member per hour, per level of the party (16: 1,920/hour)
local HOLD_MIN_SEC          = 60 * 60
local HOLD_EXTEND_SEC       = 30 * 60
local DEATH_WINDOW_SEC      = 20 * 60
local DEATHS_BREAK          = 2

-- EXP per member per hour since the party formed (or since this was first
-- asked - after a reload), from the engine's running hunt totals.
function party.expRate(record, now)
    record.expBase  = record.expBase or {}
    record.expSince = record.expSince or now

    local gained, counted = 0, 0
    for _, id in ipairs(record.members) do
        local total = (GetBotHuntTotal(id) or {}).exp or 0
        if record.expBase[id] == nil then
            record.expBase[id] = total -- joined (or first seen) now
        end

        gained  = gained + math.max(0, total - record.expBase[id])
        counted = counted + 1
    end

    local hours = (now - record.expSince) / 3600
    if counted == 0 or hours <= 0 then
        return 0
    end

    return gained / counted / hours
end

-- A party member died (worldbots.lua deathStep).
function party.noteDeath(bot, charId, now)
    local record = party.get(bot, charId, now)
    if record then
        record.deaths = record.deaths or {}
        table.insert(record.deaths, now)
    end
end

-- Have deaths stopped the party working?
local function brokenByDeaths(record, now)
    local recent = 0
    for _, at in ipairs(record.deaths or {}) do
        if now - at <= DEATH_WINDOW_SEC then
            recent = recent + 1
        end
    end

    if recent >= math.max(DEATHS_BREAK, math.ceil(#record.members / 2)) then
        return true
    end

    local engine = GetBotParty(record.leaderId)
    if engine then
        local dead = 0
        for _, m in ipairs(engine) do
            dead = dead + (m.dead and 1 or 0)
        end

        if dead * 2 >= #engine then
            return true
        end
    end

    return false
end

-- Good EXP/hour for its level, and working (not broken by deaths)?
local function goingWell(record, now)
    if now < (record.formedAt or now) + GOOD_JUDGED_AFTER_SEC then
        return false
    end

    return party.expRate(record, now) >= GOOD_EXP_PER_LEVEL * (record.level or 1) and not brokenByDeaths(record, now)
end

-- Should the bot's party hold together right now (nobody leaves for an
-- errand - a job change, a spell trip)? While it's young (PARTY_GRACE_SEC:
-- it hasn't had the chance to show how it's going), and after that while
-- it's going well.
function party.holdsTogether(bot, charId, now)
    -- A linkshell event's party holds together for the event, however little
    -- it's earning (a placeholder camp earns next to nothing: GrandCompass's
    -- Charybdis lost three members at 30 minutes, gone to change jobs).
    -- (Except one still to change to the job the event gave it: that trip.)
    if xi.worldbots.endgame and xi.worldbots.endgame.inEvent and xi.worldbots.endgame.inEvent(charId) then
        return not (xi.worldbots.endgame.needsJob and xi.worldbots.endgame.needsJob(charId))
    end
    local record = party.get(bot, charId, now)
    return record ~= nil and (now - (record.formedAt or now) < PARTY_GRACE_SEC or goingWell(record, now))
end

-- Is the party's camp paying - good EXP/hour, not broken by deaths?
function party.campPaying(bot, charId, now)
    local record = party.get(bot, charId, now)
    return record ~= nil and goingWell(record, now)
end

-- The leader is leaving (an errand, logging off): the party carries on under
-- the next member - same camp, same plans - unless that leaves one. reason
-- goes in the leader's log line.
function party.leaderLeaves(record, now, reason)
    local leaderId = record.leaderId
    local rest     = {}
    for _, id in ipairs(record.members) do
        if id ~= leaderId and GetPlayerByID(id) then
            table.insert(rest, id)
        end
    end

    if #rest < 2 then
        party.disband(record, now, reason)
        return
    end

    local leader = GetPlayerByID(leaderId)
    if leader then
        xi.worldbots.log.leftParty(leader, reason, math.floor((now - (record.formedAt or now)) / 60))
    end

    forgetParty(record)
    LeaveBotParty(leaderId) -- the engine hands the lead to the next member

    local engine = GetBotParty(rest[1]) or {}
    local newLeader
    for _, m in ipairs(engine) do
        if m.isLeader then
            newLeader = m.charId
        end
    end

    local carried = newLeader and adoptEngineParty(newLeader, now)
    if carried then
        for _, key in ipairs({ 'formedAt', 'untilTime', 'zoneId', 'spot', 'rally', 'assembled', 'wantSize', 'expBase', 'expSince', 'deaths' }) do
            carried[key] = record[key]
        end

        local state = xi.worldbots.internal.getState(newLeader, now)
        if record.zoneId then
            xi.worldbots.internal.setGoal(newLeader, state, 'level', record.zoneId)
        end
    end
end

-- Leader housekeeping: session over, or levels drifted too far apart.
local function leaderCheck(record, now)
    -- A linkshell event's party (worldbots_endgame.lua): together for that,
    -- whatever the levels or the time - the event ends it.
    if xi.worldbots.endgame and xi.worldbots.endgame.inEvent and xi.worldbots.endgame.inEvent(record.leaderId) then
        return
    end

    local good = goingWell(record, now)
    if good then
        -- At least an hour together, and on past the planned end while it stays good.
        record.untilTime = math.max(record.untilTime, (record.formedAt or now) + HOLD_MIN_SEC)
        if now >= record.untilTime - CHECK_INTERVAL_SEC then
            record.untilTime = now + HOLD_EXTEND_SEC
        end
    end

    if now >= record.untilTime then
        party.disband(record, now, 'its time together was up')
        return
    end

    local engine = GetBotParty(record.leaderId)
    if engine == nil then
        forgetParty(record)
        return
    end

    record.size = #engine

    -- Everyone is synced to its lowest member, so it hunts at that level (it
    -- rises as the lowest levels up). Only drifting further apart than
    -- PARTY_BREAK_RANGE - members levelling at very different speeds - ends a
    -- party, and not while it's going well.
    local low, high = trueRange(record.leaderId)
    if low and high and high - low > PARTY_BREAK_RANGE and not good then
        party.disband(record, now, 'their levels drifted too far apart')
    elseif low and low ~= record.level then
        record.level = low
    end
end

-- The party's destination: the camp zone the leader chose, and the camp spot
-- once the leader has picked it. Every member knows it (record.zoneId /
-- record.spot), so while the party is still gathering everyone heads straight
-- there instead of chasing the leader around.
function party.setDestination(bot, charId, zoneId, now)
    local record = party.get(bot, charId, now)
    if record == nil or record.leaderId ~= charId then
        return
    end

    if record.zoneId ~= zoneId then
        record.zoneId = zoneId
        record.spot   = nil
    end
end

function party.setCampSpot(bot, charId, spot, now)
    local record = party.get(bot, charId, now)
    if record == nil or record.leaderId ~= charId or spot == nil then
        return
    end

    record.spot = { x = spot.x, y = spot.y, z = spot.z }
end

-- A leader away from the party's camp zone without having chosen to leave it -
-- killed and home-pointed, or warped home when it got stuck - goes back there
-- rather than picking somewhere new: the party is waiting for it (memberStep).
-- nil = no camp to go back to, or one that keeps killing it (worldbots_memory:
-- pick a new one; setDestination moves the party there).
function party.campToReturnTo(bot, charId, now)
    local record = party.get(bot, charId, now)
    if record == nil or record.leaderId ~= charId or record.zoneId == nil or record.zoneId == bot:getZoneID() then
        return nil
    end

    local mem = xi.worldbots.memory
    if mem and mem.avoid(bot, mem.ZONE, record.zoneId, now) then
        return nil
    end

    return record.zoneId
end

-- Points the bot's goal at the leader's zone (if it isn't already).
-- spot (optional): where in zoneId the party is - the route goes to the part
-- of the zone that's on (worldbots.lua plan: goal.reachSpot), not the nearest
-- entrance: Rain came in on the wrong side and never reached the party.
local function followGoal(charId, state, zoneId, spot)
    local goal = state.goal
    if
        goal == nil or
        goal.kind ~= 'party' or
        goal.zoneId ~= zoneId
    then
        xi.worldbots.internal.setGoal(charId, state, 'party', zoneId)
    end

    if spot then
        state.goal.reachSpot = { x = spot.x, y = spot.y, z = spot.z }
    end
end

-- Where the party is in its camp zone: the leader if it's there, else the
-- camp spot or the rally point.
local function partySpot(record, leader)
    if leader and leader.zoneId == record.zoneId then
        return { x = leader.x, y = leader.y, z = leader.z }
    end

    return record.spot or record.rally
end

-- Member step, run each tick for a bot in a party that isn't its leader.
-- True = it handled the bot this tick (following, assisting or resting);
-- false = let the normal AI run (e.g. travel after the leader).
local function memberStep(bot, charId, state, now, moving, record)
    local engine = GetBotParty(charId)
    if engine == nil then
        return false
    end

    local leader
    for _, m in ipairs(engine) do
        if m.isLeader then
            leader = m
        end
    end

    if leader == nil then
        return false
    end

    -- Wants a job change: leave the party first (it then plans as normal) -
    -- unless a player hired it: it stays until the player lets it go.
    if
        not xi.worldbots.hire.isHired(state) and
        now >= (state.nextPartyCheckAt or 0)
    then
        state.nextPartyCheckAt = now + CHECK_INTERVAL_SEC
        if not party.holdsTogether(bot, charId, now) and xi.worldbots.jobs.plan(bot, charId, state) then
            xi.worldbots.log.leftParty(bot, 'to change jobs', math.floor((now - record.formedAt) / 60))
            LeaveBotParty(charId)
            memberOf[charId] = nil
            state.goal = nil
            return false
        end
    end

    -- A crafter that hasn't crafted in hours: off to do some, between fights
    -- (worldbots_craft.lua) - unless hired.
    if
        not xi.worldbots.hire.isHired(state) and
        not bot:isEngaged() and
        now >= (state.nextCraftLeaveCheckAt or 0)
    then
        state.nextCraftLeaveCheckAt = now + CHECK_INTERVAL_SEC
        if
            now - (record.formedAt or now) >= 30 * 60 and -- not out of a party it's just joined
            xi.worldbots.craft and xi.worldbots.craft.overdue and xi.worldbots.craft.overdue(bot, charId, state, now)
        then
            xi.worldbots.log.leftParty(bot, 'to do some crafting', math.floor((now - record.formedAt) / 60))
            LeaveBotParty(charId)
            memberOf[charId] = nil
            state.goal        = nil
            state.nextCraftAt = now -- (pickGoal: a crafting session next)
            return false
        end
    end

    -- A Puppetmaster whose automaton is long overdue a refit (never fitted, or
    -- 10+ levels behind): off to Shamarhaan - between fights, unless hired.
    -- planning then sends it there (worldbots.lua, the 'workshop' goal).
    if
        not xi.worldbots.hire.isHired(state) and
        not bot:isEngaged() and
        now >= (state.nextRefitCheckAt or 0)
    then
        state.nextRefitCheckAt = now + CHECK_INTERVAL_SEC
        if xi.worldbots.pets and xi.worldbots.pets.overdueRefit and xi.worldbots.pets.overdueRefit(bot, charId, state, now) then
            xi.worldbots.log.leftParty(bot, 'to refit its automaton', math.floor((now - record.formedAt) / 60))
            LeaveBotParty(charId)
            memberOf[charId] = nil
            state.goal = nil
            return false
        end
    end

    -- Still gathering: everyone makes for the party's camp zone, and waits at
    -- the rally point - where the first of them arrived, by the zone line - so
    -- nobody walks into the camp alone and pulls more than they can handle.
    -- The party heads in together once everyone's there (party.holdForParty).
    if not record.assembled and record.zoneId and leader.zoneId ~= bot:getZoneID() then
        if bot:getZoneID() ~= record.zoneId then
            followGoal(charId, state, record.zoneId, partySpot(record, leader))
            return false
        end

        followGoal(charId, state, record.zoneId)
        state.goal.settled   = true
        state.goal.untilTime = now + 24 * 60 * 60
        state.travel, state.walk = nil, nil

        if record.rally == nil then
            record.rally = { x = bot:getXPos(), y = bot:getYPos(), z = bot:getZPos() }
        end

        local spot = record.rally
        if spot and not moving and not bot:isEngaged() then
            local dx, dz = spot.x - bot:getXPos(), spot.z - bot:getZPos()
            if math.sqrt(dx * dx + dz * dz) > FOLLOW_FAR_YALMS then
                local zone   = bot:getZone()
                local target = zone and zone:getRandomNavmeshPoint(spot, FOLLOW_NEAR_YALMS / 2) or spot
                WalkBotTo(charId, target.x, target.y, target.z)
            end
        end

        return not bot:isEngaged()
    end

    -- Leader gone from the party's camp zone while this bot is in it - killed
    -- and home-pointed, or warped home stuck: it's coming back
    -- (party.campToReturnTo), so wait here rather than trail it home. (A leader
    -- choosing a new camp moves record.zoneId - then this bot follows.)
    if leader.zoneId ~= bot:getZoneID() and record.zoneId and bot:getZoneID() == record.zoneId then
        followGoal(charId, state, record.zoneId)
        state.goal.settled   = true
        state.goal.untilTime = now + 24 * 60 * 60
        state.travel, state.walk = nil, nil

        state.waitSpot = state.waitSpot or { x = bot:getXPos(), y = bot:getYPos(), z = bot:getZPos() }
        local spot = state.waitSpot
        if not moving and not bot:isEngaged() then
            local dx, dz = spot.x - bot:getXPos(), spot.z - bot:getZPos()
            if math.sqrt(dx * dx + dz * dz) > FOLLOW_FAR_YALMS then
                WalkBotTo(charId, spot.x, spot.y, spot.z)
            end
        end

        return not bot:isEngaged()
    end

    state.waitSpot = nil

    -- Leader in another zone: head for the party's camp, where the leader is
    -- going too (or coming back to, after a death or a stuck warp home) -
    -- not after the leader into town and back out. With no camp (a player's
    -- party), after the leader.
    if leader.zoneId ~= bot:getZoneID() then
        -- To the camp's side of its zone - or, with no camp chosen (between
        -- camps, after a warp), to wherever the leader stands.
        local spot = record.zoneId and partySpot(record, leader) or { x = leader.x, y = leader.y, z = leader.z }
        followGoal(charId, state, record.zoneId or leader.zoneId, spot)

        return false
    end

    -- Same zone, but on a piece of it that doesn't reach the leader (it came
    -- in by the wrong entrance): out and back in the right way - the route
    -- planner follows the goal's reachSpot.
    if GetBotRouteToSpot and now >= (state.sideCheckAt or 0) then
        state.sideCheckAt = now + 10
        -- nil = no walking way at all (the party came in by a home point
        -- warp to a part you can't walk to from here): a warp, then.
        local side = GetBotRouteToSpot(bot:getZoneID(), leader.zoneId, leader.x, leader.y, leader.z, charId)
        state.wrongSide = side == nil or not side.here
    end

    if state.wrongSide then
        followGoal(charId, state, leader.zoneId, { x = leader.x, y = leader.y, z = leader.z })
        state.goal.settled = false
        return false
    end

    -- Same zone: the 'party' goal is satisfied here.
    followGoal(charId, state, leader.zoneId)

    state.goal.settled   = true
    state.goal.untilTime = now + 24 * 60 * 60 -- the party decides when it ends
    state.travel, state.walk = nil, nil

    -- Assist: fight what the leader fights - or, if the leader isn't fighting
    -- (say, a mage player standing back), what another member in this zone is
    -- fighting, players first.
    local fighter = (leader.engaged and leader.targetId ~= 0 and leader.targetId ~= record.pulling) and leader or nil
    if fighter == nil then
        for _, m in ipairs(engine) do
            if
                m.charId ~= charId and
                m.engaged and
                m.targetId ~= 0 and
                m.zoneId == bot:getZoneID() and
                (fighter == nil or (fighter.isBot and not m.isBot))
            then
                fighter = m
            end
        end
    end

    -- (A pure caster low on MP sits this one out and rests - see magic.partyRest.)
    if fighter and xi.worldbots.magic.staysOutOfMelee(bot, state) then
        fighter = nil
    end

    if fighter then
        if state.healing then
            SetBotHealing(charId, false)
            state.healing = false
        end

        local dx, dz = fighter.x - bot:getXPos(), fighter.z - bot:getZPos()
        if math.sqrt(dx * dx + dz * dz) <= ASSIST_RANGE_YALMS then
            local target = bot:getTarget()
            if
                not bot:isEngaged() or
                target == nil or
                target:getID() ~= fighter.targetId
            then
                EngageBotTarget(charId, fighter.targetId)
            end
        else
            WalkBotTo(charId, fighter.x, fighter.y, fighter.z)
        end

        return true
    end

    -- Between fights: rest when low, otherwise stay near the leader.
    if not bot:isEngaged() then
        -- (a healer: not while someone in the alliance near it needs it - up at once)
        local healerNeeded = xi.worldbots.jobs.roleOf(bot:getMainJob()) == 'healer' and xi.worldbots.roles.allianceNeed and
            xi.worldbots.roles.allianceNeed(bot, charId)
        if healerNeeded and state.healing then
            SetBotHealing(charId, false)
            state.healing = false
        end
        if
            not healerNeeded and
            not state.healing and
            not moving and
            (bot:getHPP() < party.restBelowHpp(bot, charId, now) or
             -- MP only matters with spells to spend it on (magic.restedMP): a
             -- PUP/DNC with 26 MP from gear rested at 0 MP for ever - the
             -- resting branch got it up (no spells), and this sat it down again.
             (bot:getMaxMP() > 0 and bot:getMPP() < MEMBER_REST_MPP and not xi.worldbots.magic.restedMP(bot, state)))
        then
            xi.worldbots.startResting(bot, charId)
            state.healing = true
            return true
        end

        if state.healing then
            return true -- combatStep's resting branch handles getting up
        end

        -- Its role between fights: cures, party buffs (worldbots_roles.lua).
        -- Never pre-buff, sing, roll, or summon pets in towns, while mustering
        -- before departure, or while passing through safe low-level zones.
        if IsBotCasting(charId) then
            return true
        end

        local curZone   = bot:getZoneID()
        local inTown    = xi.worldbots.isTown and xi.worldbots.isTown(curZone)
        local mustering = false
        if xi.worldbots.endgame and xi.worldbots.endgame.eventOf then
            local ev = xi.worldbots.endgame.eventOf(charId)
            if ev and ev.phase ~= 'running' and ev.muster and not ev.departed then
                mustering = true
            end
        end
        local atDest    = record.zoneId == nil or curZone == record.zoneId
        local canBuff   = not inTown and not mustering and record.assembled and
            (atDest or (xi.worldbots.travel and #(xi.worldbots.travel.scan(charId, bot:getPartySize())) > 0))

        if canBuff and not moving and now >= (state.nextRoleActAt or 0) then
            state.nextRoleActAt = now + 1
            xi.worldbots.gear.base(bot, charId, state)
            if
                (xi.worldbots.pets and xi.worldbots.pets.upkeep(bot, charId, state, now)) or
                xi.worldbots.magic.idle(bot, charId, state, now) or
                xi.worldbots.roles.act(bot, charId, state, now, false)
            then
                return true
            end
        end

        -- The leader's out pulling: wait at camp for it to bring the mob in
        -- (2026-11-26 - the whole party trailed the puller out into every
        -- mob between the camp and its target).
        if record.pulling and record.pullCamp then
            local cx, cz = record.pullCamp.x - bot:getXPos(), record.pullCamp.z - bot:getZPos()
            if math.sqrt(cx * cx + cz * cz) > FOLLOW_FAR_YALMS and not moving then
                local zone = bot:getZone()
                local spot = zone and zone:getRandomNavmeshPoint(record.pullCamp, FOLLOW_NEAR_YALMS / 2) or record.pullCamp
                WalkBotTo(charId, spot.x, spot.y, spot.z)
            end
            return true
        end

        local dx, dz = leader.x - bot:getXPos(), leader.z - bot:getZPos()
        local dist   = math.sqrt(dx * dx + dz * dz)
        local inEndgame = record.endgame or (xi.worldbots.endgame and xi.worldbots.endgame.busy and xi.worldbots.endgame.busy(charId))
        if inEndgame and xi.worldbots.travel.proactiveStealth and xi.worldbots.travel.proactiveStealth(bot, charId, state, now) then
            return true
        end
        if dist > FOLLOW_FAR_YALMS then
            -- Always cover while following (never walk un-stealthed through mobs the leader slipped past).
            if xi.worldbots.travel.cover(bot, charId, state, now) then
                return true
            end
            local zone   = bot:getZone()
            local target = { x = leader.x, y = leader.y, z = leader.z }
            -- Not getting anywhere after the leader (a ledge the walker can't
            -- get over - Elysium's Dea alliance piled up on Bhaflau Thickets'
            -- drop inside the Al Zahbi gate while Vale waited past it,
            -- 2026-12-05): hopped along the route, as a stuck walk is.
            local here = { x = bot:getXPos(), y = bot:getYPos(), z = bot:getZPos() }
            local fs   = state.followStall
            if fs == nil or math.sqrt((here.x - fs.x) ^ 2 + (here.z - fs.z) ^ 2) > 3 then
                state.followStall = { x = here.x, z = here.z, since = now }
            elseif now - fs.since >= 20 and xi.worldbots._hop and xi.worldbots._hop.past(bot, charId, state, now, here, target) then
                state.followStall = nil
                return true
            end
            local spot   = zone and zone:getRandomNavmeshPoint(target, FOLLOW_NEAR_YALMS / 2) or target
            WalkBotTo(charId, spot.x, spot.y, spot.z)
        else
            state.followStall = nil
        end

        return true
    end

    return false
end

-- Everyone alive in the party (plus any endgame alliance members when this bot
-- is the event organiser), in the leader's zone and within `range` of it?
-- Dead members don't count - they make their own way back after homepointing.
local function together(bot, charId, range, record)
    local engine = GetBotParty(charId)
    if engine == nil then
        return true, {}
    end

    local here   = { x = bot:getXPos(), z = bot:getZPos() }
    local zoneId = bot:getZoneID()
    local behind = {}
    local seen   = { [charId] = true }
    for _, m in ipairs(engine) do
        if m.charId ~= charId and not m.dead then
            seen[m.charId] = true
            local close = nearLeader(m, here, zoneId, range)
            if close and record and record.excused then
                record.excused[m.charId] = nil
            end

            if not close and not (record and isExcused(record, m.charId)) then
                table.insert(behind, m.charId)
            end
        end
    end

    -- Alliance organiser travelling to an endgame target: wait for ALL sub-parties
    -- in the event so the full alliance moves as one big group.
    if record and record.endgame and xi.worldbots.endgame and xi.worldbots.endgame.active then
        for _, ev in pairs(xi.worldbots.endgame.active) do
            if ev.departed and ev.organiser == charId and ev.members then
                for mid in pairs(ev.members) do
                    if not seen[mid] then
                        seen[mid] = true
                        local mate = GetPlayerByID(mid)
                        if mate and not mate:isDead() then
                            local mz = mate:getZoneID()
                            local dx, dz = mate:getXPos() - here.x, mate:getZPos() - here.z
                            local close = mz == zoneId and (dx * dx + dz * dz) <= (range + 8) * (range + 8)
                            if close and record.excused then
                                record.excused[mid] = nil
                            end
                            if not close and not isExcused(record, mid) then
                                table.insert(behind, mid)
                            end
                        end
                    end
                end
            end
        end
    end

    return #behind == 0, behind
end

-- Moving as a unit. For a party leader about to walk on (to a new camp, or
-- toward a zone line), true = hold still this tick: someone has fallen behind.
-- Members follow close behind the leader (memberStep), so the party crosses
-- zones and changes camps together. Not before the party has first met up
-- (each makes their own way to the first camp), never for pulls (those don't
-- come through here), and a straggler only holds things up for
-- REGROUP_WAIT_MAX_SEC.
function party.holdForParty(bot, charId, state, now)
    local record = party.get(bot, charId, now)
    if record == nil or record.leaderId ~= charId or bot:isEngaged() then
        return false
    end

    if not record.assembled then
        local ready, behind = together(bot, charId, READY_RANGE_YALMS, record)
        if ready then
            record.assembled, record.rally, record.gatherSince = true, nil, nil
            state.walkOrderAt = nil -- head for the camp straight away
            return false
        end

        -- Still on the way to the camp zone: each makes their own way there.
        if record.zoneId == nil or bot:getZoneID() ~= record.zoneId then
            return false
        end

        -- In the camp zone: wait at the rally point for the rest rather than
        -- walking into the camp alone - up to GATHER_WAIT_MAX_SEC, then go on
        -- without whoever's still missing.
        record.gatherSince = record.gatherSince or now
        if now >= record.gatherSince + GATHER_WAIT_MAX_SEC then
            excuse(record, behind)
            record.assembled, record.rally, record.gatherSince = true, nil, nil
            return false
        end

        if record.rally == nil then
            record.rally = { x = bot:getXPos(), y = bot:getYPos(), z = bot:getZPos() }
        end

        local dx, dz = record.rally.x - bot:getXPos(), record.rally.z - bot:getZPos()
        if math.sqrt(dx * dx + dz * dz) > FOLLOW_FAR_YALMS then
            if not state.gatherWalking then
                state.gatherWalking = true
                WalkBotTo(charId, record.rally.x, record.rally.y, record.rally.z)
            end
        elseif not state.gatherHolding then
            state.gatherHolding = true
            StopBot(charId)
        end

        return true
    end

    state.gatherWalking, state.gatherHolding = nil, nil

    -- In town: nothing to stay together against. (Seventeen of PacificRim's
    -- alliance milling round Bastok Mines' crystal kept one or two just past
    -- the regroup range - Treyy stopped every few seconds, 40 minutes, and
    -- never reached the crystal to warp out, 2026-12-05.)
    if xi.worldbots.isTown and xi.worldbots.isTown(bot:getZoneID()) then
        record.regroupSince = nil
        return false
    end

    local ready, behind = together(bot, charId, REGROUP_YALMS, record)

    -- On its way back to the camp zone (after a death or getting stuck):
    -- members waiting there aren't behind - don't stand about for them.
    if not ready and record.zoneId and bot:getZoneID() ~= record.zoneId then
        local zoneOf = {}
        for _, m in ipairs(GetBotParty(charId) or {}) do
            zoneOf[m.charId] = m.zoneId
        end

        local still = {}
        for _, id in ipairs(behind) do
            -- (an alliance member from another party isn't in GetBotParty: its
            -- zone from the entity - Doomseer, already in Arrapago Reef, held
            -- PacificRim's whole alliance in Bastok Mines, 2026-12-05)
            if zoneOf[id] == nil then
                local mate = GetPlayerByID(id)
                zoneOf[id] = mate and mate:getZoneID() or nil
            end
            if zoneOf[id] ~= record.zoneId then
                table.insert(still, id)
            end
        end

        ready, behind = #still == 0, still
    end

    if ready then
        if record.regroupSince then
            record.regroupSince = nil
            state.walkOrderAt   = nil -- set off again straight away
        end

        return false
    end

    if record.regroupSince == nil then
        record.regroupSince = now
        StopBot(charId)
    else
        local maxWait = record.endgame and (5 * 60) or REGROUP_WAIT_MAX_SEC
        if now >= record.regroupSince + maxWait then
            -- Someone's stuck: carry on, and don't wait on them again until
            -- they've caught up.
            excuse(record, behind)
            record.regroupSince = nil
            return false
        end
    end

    return true
end

-----------------------------------
-- Level sync: in a bot party, everyone above its lowest member's level is
-- synced down to it (a Level Restriction, as FFXI's Level Sync does), leader
-- included, so a wide spread of levels still fights - and earns EXP - as one
-- party at the lowest level, and nobody is out of their depth. Leaving the
-- party lifts it. Hired bots are synced to their player instead
-- (worldbots_hire.lua).
-----------------------------------
local SYNC_CHECK_SEC = 10

function party.syncStep(bot, charId, state, now)
    if now < (state.nextSyncCheckAt or 0) or xi.worldbots.hire.isHired(state) then
        return
    end

    state.nextSyncCheckAt = now + SYNC_CHECK_SEC

    local record = bot:getPartySize() > 1 and party.get(bot, charId, now) or nil
    local want, lowestId = 0, nil

    -- On a battlefield run: no sync - the battlefield caps everyone itself on
    -- entry (its own Level Restriction, which SetBotLevelSync never touches),
    -- and members are picked by job at or above the cap, not by level.
    if xi.worldbots.bcnm and xi.worldbots.bcnm.busy(charId) then
        record = nil
    end

    -- Nor in a linkshell event, or a party put together for endgame (noSync):
    -- each goes as its own level (worldbots_endgame.lua) - never synced down.
    if
        (xi.worldbots.endgame and xi.worldbots.endgame.inEvent and xi.worldbots.endgame.inEvent(charId)) or
        (record and record.noSync)
    then
        record = nil
    end

    if record then
        local low
        low, lowestId = lowestTrueLevel(record.leaderId)
        if low and low > 0 and GetBotTrueLevel(charId) > low then
            want = low
        end
    end

    -- Re-applied every check (a no-op when already right), so a cap that came
    -- off - say on being knocked out - goes straight back on.
    -- (Also when it's still synced but no longer remembers it - state is
    -- reset on a zone change: KA's team was teleported in, stuck at 69.)
    if want ~= 0 or state.partySync or (want == 0 and (GetBotTrueLevel(charId) or 0) > bot:getMainLvl()) then
        SetBotLevelSync(charId, want)
    end

    if want ~= (state.partySync or 0) then
        state.partySync = want ~= 0 and want or nil
        if want ~= 0 then
            local lowest = lowestId and GetPlayerByID(lowestId)
            xi.worldbots.log.synced(bot, want, lowest and lowest:getName() or 'the party')
        end
    end
end

-----------------------------------
-- Pulling: the leader is the party's puller. A target away from camp isn't
-- fought where it stands - the leader goes out, hits it to get its attention,
-- then runs back to camp with it in tow and the fight happens there, with the
-- party waiting at camp (they don't run out to meet it). If the run back takes
-- too long or the puller gets hurt, it just fights where it is.
-----------------------------------
local PULL_HOME_YALMS      = 15  -- a target further than this from camp gets pulled back to it
local PULL_ARRIVE_YALMS    = 6   -- back this close to camp: turn and fight
local PULL_APPROACH_MAX    = 45  -- seconds to reach and hit the target before giving up on it
local PULL_RETURN_MAX      = 25  -- seconds to bring it home before just fighting
local PULL_RETURN_MIN_HPP  = 40  -- puller lower than this on the way back: fight now
local PULL_APPROACH_MIN_HPP = 50 -- puller lower than this on the way out: give up the pull and rest
local PULL_ENGAGE_YALMS    = 25  -- engage from here (the engine allows < 30)
local PULL_HELP_HPP        = 35  -- the party goes out to a puller lower than this (else waits at camp for it)

-- The mob the party's puller is bringing in right now (members leave it alone
-- until it reaches camp), or nil.
function party.pullingMob(bot, charId, now)
    local record = party.get(bot, charId, now)
    return record and record.pulling or nil
end

-- Leader: should this target be pulled back to camp rather than fought where
-- it is? Starts the pull if so (true = the leader is busy pulling).
function party.startPull(bot, charId, state, target, camp, now)
    local record = party.get(bot, charId, now)
    if record == nil or record.leaderId ~= charId or camp == nil or target.attacking then
        return false
    end

    local dx, dz = target.x - camp.x, target.z - camp.z
    if math.sqrt(dx * dx + dz * dz) <= PULL_HOME_YALMS then
        return false -- close enough to fight from camp
    end

    state.pull      = { mobId = target.mobId, phase = 'approach', since = now, camp = { x = camp.x, y = camp.y, z = camp.z } }
    record.pulling  = target.mobId
    record.pullCamp = state.pull.camp
    return true
end

local function endPull(bot, charId, state, now)
    local record = party.get(bot, charId, now)
    if record and state.pull and record.pulling == state.pull.mobId then
        record.pulling  = nil
        record.pullCamp = nil
    end

    state.pull = nil
end

-- Mobs other than the pulled one that are on the puller (adds it picked up
-- on the way): the first, or nil.
local function addOnPuller(charId, pulledId)
    for _, id in ipairs(GetBotPartyAdds and GetBotPartyAdds(charId, 30) or {}) do
        local mob = GetMobByID(id)
        local victim = mob and mob:isEngaged() and mob:getTarget()
        if id ~= pulledId and victim and victim:getID() == charId then
            return mob
        end
    end
    return nil
end

-- Per tick for a puller with a pull under way. True = it handled the bot.
function party.pullStep(bot, charId, state, now)
    local pull = state.pull
    if pull == nil then
        return false
    end

    local mob = GetMobByID(pull.mobId)
    if mob == nil or not mob:isAlive() or bot:getPartySize() <= 1 then
        endPull(bot, charId, state, now)
        return false
    end

    local victim  = mob:isEngaged() and mob:getTarget() or nil
    local onMe    = victim ~= nil and victim:getID() == charId
    local mobPos  = { x = mob:getXPos(), y = mob:getYPos(), z = mob:getZPos() }
    local here    = { x = bot:getXPos(), y = bot:getYPos(), z = bot:getZPos() }
    local function dist(a, b)
        local dx, dz = a.x - b.x, a.z - b.z
        return math.sqrt(dx * dx + dz * dz)
    end

    if pull.phase == 'approach' then
        if victim ~= nil and not onMe then
            endPull(bot, charId, state, now) -- someone else has it
            return false
        end

        -- Something else went for it on the way out: bring that one home
        -- instead (the party fights at camp, not out here).
        local add = not onMe and addOnPuller(charId, pull.mobId)
        if add then
            local record = party.get(bot, charId, now)
            pull.mobId, pull.phase, pull.since = add:getID(), 'return', now
            if record then
                record.pulling = add:getID()
            end
            if bot:isEngaged() then
                bot:disengage()
            end
            WalkBotTo(charId, pull.camp.x, pull.camp.y, pull.camp.z)
            return true
        end

        if onMe then
            -- Got its attention: stop swinging and bring it home.
            pull.phase, pull.since = 'return', now
            if bot:isEngaged() then
                bot:disengage()
            end

            WalkBotTo(charId, pull.camp.x, pull.camp.y, pull.camp.z)
            return true
        end

        -- Out of time, or too hurt to be going out for more: drop it (the
        -- puller rests first - worldbots.lua combatStep).
        if now >= pull.since + PULL_APPROACH_MAX or bot:getHPP() < PULL_APPROACH_MIN_HPP then
            if bot:isEngaged() then
                bot:disengage()
            end

            endPull(bot, charId, state, now)
            return false
        end

        if dist(here, mobPos) <= PULL_ENGAGE_YALMS then
            if not bot:isEngaged() then
                EngageBotTarget(charId, pull.mobId)
            end
        elseif xi.worldbots.travel.cover(bot, charId, state, now, pull.mobId) then
            -- (Sneak / Invisible against what's between it and the target)
        elseif not state.pullWalkAt or now >= state.pullWalkAt + 2 then
            state.pullWalkAt = now
            WalkBotTo(charId, mobPos.x, mobPos.y, mobPos.z)
        end

        return true
    end

    -- Returning with it in tow.
    if not onMe then
        endPull(bot, charId, state, now) -- lost it, or someone took it
        return false
    end

    if dist(here, pull.camp) <= PULL_ARRIVE_YALMS or now >= pull.since + PULL_RETURN_MAX or bot:getHPP() < PULL_RETURN_MIN_HPP then
        -- Home (or out of time / too hurt): turn and fight - the party joins in.
        endPull(bot, charId, state, now)
        EngageBotTarget(charId, mob:getID())
        return true
    end

    if bot:isEngaged() then
        bot:disengage()
    end

    if not state.pullWalkAt or now >= state.pullWalkAt + 2 then
        state.pullWalkAt = now
        WalkBotTo(charId, pull.camp.x, pull.camp.y, pull.camp.z)
    end

    return true
end

-- Party first: if anything is attacking a party member (this bot included),
-- everyone in the party fights it - before resting, pulling, travel or errands.
-- Runs ahead of the rest of the tick for every bot in a party, leader too.
-- True = it handled the bot this tick (engaging, or closing in).
local ASSIST_CHECK_SEC   = 1
local PARTY_ENGAGE_RANGE = 25 -- engage from here (the engine allows < 30); further = walk in first

-- In an alliance (Dynamis, an HNM): a mob on one of the other parties -
-- the nearest within reach of this bot - when nothing is on its own party.
-- (FindBotPartyThreat only looks at its own party: in Dynamis each party
-- fought its own pulls while a mob chewed on the next party along.)
local function allianceThreat(bot, charId)
    local leaders = GetBotAlliance and GetBotAlliance(charId) or {}
    if #leaders < 2 then
        return nil
    end

    local mine = {}
    for _, m in ipairs(GetBotParty(charId) or {}) do
        mine[m.charId] = true
    end

    local zoneId, bx, bz = bot:getZoneID(), bot:getXPos(), bot:getZPos()
    local best, seen = nil, {}
    for _, leaderId in ipairs(leaders) do
        if not mine[leaderId] then
            for _, m in ipairs(GetBotParty(leaderId) or {}) do
                if not m.dead and m.zoneId == zoneId then
                    local att = FindBotAttacker(m.charId)
                    -- (or what that party's leader is fighting: the alliance's
                    -- one target - an HNM - whoever it's hitting right now)
                    if att == nil and m.isLeader and m.engaged and (m.targetId or 0) > 0 then
                        local mob = GetMobByID(m.targetId)
                        if mob and mob:isAlive() and mob:getZoneID() == zoneId then
                            att = { mobId = m.targetId, x = mob:getXPos(), y = mob:getYPos(), z = mob:getZPos() }
                        end
                    end
                    if att and not seen[att.mobId] then
                        seen[att.mobId] = true
                        local d = math.sqrt((att.x - bx) ^ 2 + (att.z - bz) ^ 2)
                        if d <= ASSIST_RANGE_YALMS and (best == nil or d < best.distance) then
                            best = { mobId = att.mobId, x = att.x, y = att.y, z = att.z, distance = d, alliance = true }
                        end
                    end
                end
            end
        end
    end

    return best
end

function party.assistStep(bot, charId, state, now)
    if bot:getPartySize() <= 1 then
        state.assistUntil = nil
        return false
    end

    -- Between checks: keep closing in on the threat it's heading for.
    if now < (state.nextAssistCheckAt or 0) then
        return state.assistUntil ~= nil and now < state.assistUntil and not bot:isEngaged()
    end

    state.assistUntil = nil

    state.nextAssistCheckAt = now + ASSIST_CHECK_SEC

    -- A pure caster low on MP rests rather than joining the melee.
    if xi.worldbots.magic.staysOutOfMelee(bot, state) then
        return false
    end

    local threat = FindBotPartyThreat(charId, ASSIST_RANGE_YALMS)
    if threat == nil then
        -- Nothing on its own party: help the rest of the alliance - unless
        -- it's busy on a fight already.
        if bot:isEngaged() then
            return false
        end
        threat = allianceThreat(bot, charId)
        if threat == nil then
            return false
        end
    end

    -- The puller is bringing that one to camp: wait for it here - and
    -- anything else that went for the puller on the way (it brings those in
    -- too), unless the puller is in real trouble.
    local record = party.get(bot, charId, now)
    if record and record.pulling == threat.mobId then
        return false
    end
    if record and record.pulling and record.leaderId ~= charId then
        local mob    = GetMobByID(threat.mobId)
        local victim = mob and mob:isEngaged() and mob:getTarget()
        local puller = GetPlayerByID(record.leaderId)
        if victim and victim:getID() == record.leaderId and puller and puller:getHPP() >= PULL_HELP_HPP then
            return false
        end
    end

    -- Already on a mob that's attacking one of us: carry on (no ping-pong).
    local current = bot:isEngaged() and bot:getTarget() or nil
    if current and current:getID() == threat.mobId then
        return false
    end

    if current and current:isMob() then
        local victim = current:getTarget()
        if victim then
            for _, m in ipairs(GetBotParty(charId) or {}) do
                if m.charId == victim:getID() then
                    return false
                end
            end
        end
    end

    -- Resting because it's low: carry on resting while the others fight -
    -- unless it's the one attacked, or someone's in real trouble.
    if state.healing and FindBotAttacker(charId) == nil then
        local restBelow = party.restBelowHpp(bot, charId, now)
        if restBelow and bot:getHPP() < restBelow then
            local trouble = false
            for _, m in ipairs(GetBotParty(charId) or {}) do
                if not m.dead and m.hpp < TROUBLE_HPP then
                    trouble = true
                end
            end

            if not trouble then
                return false
            end
        end
    end

    if state.healing then
        SetBotHealing(charId, false)
        state.healing = false
    end

    state.chat = nil

    if threat.distance <= PARTY_ENGAGE_RANGE then
        EngageBotTarget(charId, threat.mobId)
    else
        WalkBotTo(charId, threat.x, threat.y, threat.z)
    end

    state.assistUntil = now + ASSIST_CHECK_SEC + 1
    return true
end

-- Between fights, rest below this HP%: in a party, low enough that it's ready
-- for the next pull (READY_HPP, or near full with no healer in the party).
-- nil = not in a party (use the solo rule).
function party.restBelowHpp(bot, charId, now)
    if bot:getPartySize() <= 1 then
        return nil
    end

    local engine = GetBotParty(charId)
    if engine == nil then
        return nil
    end

    return partyHasHealer(engine) and READY_HPP or READY_HPP_NO_HEALER
end

-- Per-tick entry point from xi.worldbots.onZoneTick (after combat handling).
-- True = the party logic handled the bot this tick.
function party.step(bot, charId, state, now, moving)
    -- A battlefield run moves the party itself (worldbots_bcnm.lua).
    if xi.worldbots.bcnm and xi.worldbots.bcnm.busy(charId) then
        return false
    end

    local record = party.get(bot, charId, now)
    if record == nil then
        return false
    end

    -- Crafting in town (worldbots_craft.lua): the session runs as its goal
    -- and hands the party goal back when it's over.
    if state.goal and state.goal.kind == 'craft' then
        return false
    end

    -- Buying its spells (worldbots_shop.lua): a member finishes the trip,
    -- then catches the party up ("brb, spells") - not called straight back
    -- before it reaches the counter. Not a leader: the party needs it.
    if record.leaderId ~= charId and not bot:isEngaged() and xi.worldbots.shop.onScrollTrip(state, now) then
        return false
    end

    -- A member in town while the party isn't fighting: a short crafting
    -- session if it's a crafter and due one (2 in 3 crafters were in a
    -- party at any time, and never crafted).
    if record.leaderId ~= charId and xi.worldbots.craft and xi.worldbots.craft.townSession and
        xi.worldbots.craft.townSession(bot, charId, state, now, bot:getZoneID())
    then
        return false
    end

    if record.leaderId == charId then
        -- An NM camp picked before the party formed (or by older code): drop
        -- it - the party's here for EXP - and pick a camp for everyone. Not one
        -- the party is out for: a sponsor's chosen NM (nm.campChosen takes the
        -- party along) or a linkshell event's (worldbots_endgame.lua) - both
        -- were being dropped the moment they started.
        if
            state.goal and state.goal.kind == 'nm' and
            not (state.goal.nm and state.goal.nm.chosen) and
            not (xi.worldbots.endgame and xi.worldbots.endgame.inEvent and xi.worldbots.endgame.inEvent(charId))
        then
            state.goal = nil
        end

        -- Levelling somewhere the party has outgrown (a starter zone - picked
        -- solo, or before the cap came down): pick again - out into the open.
        if
            state.goal and state.goal.kind == 'level' and not bot:isEngaged() and
            xi.worldbots.outgrownZone and xi.worldbots.outgrownZone(bot, state.goal.zoneId)
        then
            state.goal = nil
        end

        if now >= (state.nextPartyCheckAt or 0) then
            state.nextPartyCheckAt = now + CHECK_INTERVAL_SEC
            leaderCheck(record, now)
        end

        return false -- the leader runs the normal hunting AI (party-aware)
    end

    return memberStep(bot, charId, state, now, moving, record)
end

-- The party record as the AI sees it, for the live view (worldbots.lua watchNote).
function party.debugLine(bot, charId, now)
    local record = party.get(bot, charId, now)
    if record == nil then
        return seekers[charId] and 'party: none (seeking)' or nil
    end

    local excused = {}
    for id in pairs(record.excused or {}) do
        table.insert(excused, tostring(id))
    end

    local rate = party.expRate(record, now)
    return string.format('party exp/hr=%d good=%s leader=%s me=%s zone=%s assembled=%s spot=%s rally=%s gatherFor=%s regroupFor=%s pulling=%s excused=[%s] members=%d',
        math.floor(rate), tostring(goingWell(record, now)),
        tostring(record.leaderId), record.leaderId == charId and 'leader' or (record.roles[charId] or '?'), tostring(record.zoneId),
        tostring(record.assembled or false),
        record.spot and string.format('(%.0f,%.0f,%.0f)', record.spot.x, record.spot.y, record.spot.z) or '-',
        record.rally and string.format('(%.0f,%.0f,%.0f)', record.rally.x, record.rally.y, record.rally.z) or '-',
        record.gatherSince and tostring(now - record.gatherSince) .. 's' or '-',
        record.regroupSince and tostring(now - record.regroupSince) .. 's' or '-',
        tostring(record.pulling), table.concat(excused, ','), #record.members)
end

-- One-line summary for !worldbot party.
function party.describe(charId, now)
    local bot = GetPlayerByID(charId)
    if bot == nil then
        return nil
    end

    local record = party.get(bot, charId, now)
    if record == nil then
        return seekers[charId] and 'not in a party - seeking one' or 'not in a party'
    end

    local parts = {}
    for _, id in ipairs(record.members) do
        local member = GetPlayerByID(id)
        table.insert(parts, string.format('%s%s (%s %d, %s)',
            id == record.leaderId and '*' or '',
            member and member:getName() or tostring(id),
            member and (jobName(member:getMainJob()) or '?') or '?',
            member and member:getMainLvl() or 0,
            record.roles[id] or '?'))
    end

    return string.format('party of %d, camp zone %d, %d min left: %s',
        #record.members, record.zoneId or 0, math.max(0, math.floor((record.untilTime - now) / 60)), table.concat(parts, ', '))
end

return party
