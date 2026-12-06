-----------------------------------
-- xi.worldbots.nm - camping notorious monsters for gear (Phase 6a).
--
-- Every so often a levelling bot (level 10+, not hired by a player) looks at
-- the NMs within a few zones that drop an upgrade for it (GetBotNMTargets -
-- gear judged by its own stat weights, or a scroll it can use) and picks one
-- it can actually get:
--   * already up and unclaimed  - go now
--   * lottery                   - camp its placeholders (from the NM script's
--                                 phList) and kill them until the NM pops
--   * timed window              - turn up shortly before the window opens and
--                                 wait at the spawn point
--   * forced pop (??? + item)   - only if it carries the pop item: walk to the
--                                 ??? and trade it (the real trade handler)
-- Too hard to solo? Solo bots take NMs up to Decent Challenge; tougher ones
-- need a party - a solo bot looks for one instead, and a party leader takes
-- its party (Tough for 3-4, Very Tough for 5-6).
--
-- Claim etiquette: bots never touch an NM someone else has claimed. When the
-- NM pops with a real player nearby, a bot waits a while before going for it,
-- so the player gets a fair chance at the claim (bots act on ticks, well before
-- any player could react).
--
-- A camp ends when the NM is killed, someone else claims it, or after
-- CAMP_MAX_SEC; the same NM then rests for NM_COOLDOWN_SEC.
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.nm = xi.worldbots.nm or {}

local nm = xi.worldbots.nm

-- The Sky (2026-11-28: "I need Sky farm/popsets to work cleanly"): no zone
-- line leads in - bots get there by survival guide or home point into Ru'Aun
-- Gardens and walk on (worldbots.lua WARP_ENTRY_ZONES). Every NM lookup gets
-- that way in for a bot whose story opens the Sky (botnm.cpp GetBotNMTarget's
-- via list) - a linkshell called for Ullikummi "could not set out" because
-- its leader stood in San d'Oria, and the board had every Sky NM out of reach.
xi.worldbots._rawGetBotNMTarget = xi.worldbots._rawGetBotNMTarget or GetBotNMTarget
if xi.worldbots._rawGetBotNMTarget then
    GetBotNMTarget = function(charId, mobId, via)
        local raw = xi.worldbots._rawGetBotNMTarget
        if via == nil and xi.worldbots._nmViaOk ~= false then
            local bot = GetPlayerByID(charId)
            local Q   = xi.worldbots.quests
            if bot and Q and Q.mayEnter and xi.zone.RUAUN_GARDENS and Q.mayEnter(bot, xi.zone.RUAUN_GARDENS) then
                via = { xi.zone.RUAUN_GARDENS }
            end
        end
        if via then
            -- (an engine from before the via list takes two arguments: tried once)
            if xi.worldbots._nmViaOk == nil then
                local ok, res = pcall(raw, charId, mobId, via)
                xi.worldbots._nmViaOk = ok
                if ok then
                    return res
                end
                return raw(charId, mobId)
            end
            return raw(charId, mobId, via)
        end
        return raw(charId, mobId)
    end
end

local NM_MIN_LEVEL       = 10
local NM_CHECK_SEC       = 15 * 60 -- consider an NM camp at most this often
local NM_CHANCE          = 0.5     -- ...and then only this often
local NM_MAX_HOPS        = 10
local CAMP_MAX_SEC       = 60 * 60
local NM_COOLDOWN_SEC    = 2 * 60 * 60
local WINDOW_LEAD_SEC    = 5 * 60  -- arrive this long before a timed window
local TRAVEL_SEC_PER_HOP = 150     -- rough travel time estimate
local PLAYER_NEAR_YALMS  = 40
local PLAYER_GRACE_MIN   = 8       -- with a player near, wait this many seconds...
local PLAYER_GRACE_MAX   = 15      -- ...up to this, before going for a fresh pop
local ENGAGE_RANGE       = 25      -- engage from here (the engine allows < 30); further = walk in first
local PH_SEARCH_YALMS    = 200
local CHASE_WALK_YALMS   = 60      -- an NM that's up further than this: walked to as a camp, not chased
local CAMP_DRIFT_YALMS   = 40      -- a waiting camp further than this from its spot walks back to it
local PARTNER_YALMS      = 300     -- a campaign goes after its NM's partners this far off (same zone)
local MAX_CAMPERS        = 3       -- bots (or parties - their leader) camping one NM on their own initiative

-- Who's camping what: NM name -> { [charId] = true }. By name, so an NM with
-- several spawn points (Leaping Lizzy) is one camp. Checked against each
-- camper's goal when counted, so a camp dropped some other way doesn't linger.
local campers = {}

-- NMs that share a spawn with another (worldbots_nm_partners.lua).
local PARTNER_GROUPS = require('scripts/globals/worldbots_nm_partners')
local partnerCache   = {} -- mobId -> { partner mob ids }

-- EMobDifficulty values (charutils.h)
local CON_DECENT    = 3
local CON_TOUGH     = 5
local CON_VERY      = 6

-- Hardest con a group of this size takes on for an NM.

-- Claimed by its own side? GetBotMobStatus counts only its own party as
-- "ours"; the engine's claim check (hasClaim) counts the whole alliance - in
-- an HNM alliance the claim is anyone's in it (Fafnir's fight was called off
-- as "claimed by someone else" when the claimer was in another party).
local function claimedByUs(bot, status, mobId)
    if not status.claimed or status.ours then
        return status.ours
    end
    local mob = mobId and GetMobByID(mobId)
    return mob ~= nil and bot:hasClaim(mob)
end

local function maxCon(partySize)
    if partySize >= 5 then
        return CON_VERY
    elseif partySize >= 3 then
        return CON_TOUGH
    end

    return CON_DECENT
end

-- (worldbots_endgame.lua picks only NMs its team would be let camp.)
nm.maxCon = maxCon

-- The NM's placeholder mob ids, from its script's phList.
local function placeholdersOf(nmId)
    local mob = GetMobByID(nmId)
    if mob == nil then
        return {}
    end

    local zoneScripts = xi.zones and xi.zones[mob:getZoneName()]
    local script      = zoneScripts and zoneScripts.mobs and zoneScripts.mobs[mob:getName()]
    local phList      = script and script.phList
    local result      = {}

    for phId, target in pairs(phList or {}) do
        if
            target == nmId or
            (type(target) == 'table' and utils.contains(nmId, target))
        then
            table.insert(result, phId)
        end
    end

    return result
end

nm.placeholdersOf = placeholdersOf

-- Popped from placeholders: the engine's spawn type says so, or its script has
-- a phList naming it (Charybdis: a normal spawn type in the database, so with
-- no timer it looked like "no telling when" and was never camped).
local function isLottery(target)
    return target.lottery or #placeholdersOf(target.mobId) > 0
end
nm.isLottery = isLottery

-- A ??? in the NM's zone that pops it, and an item the bot carries for it.
local function forcedPopFor(bot, target)
    local ids = zones[target.zoneId]
    if ids == nil or ids.mob == nil then
        return nil
    end

    for _, pop in ipairs(GetBotForcedPops(target.zoneId)) do
        for _, key in ipairs(pop.mobKeys) do
            if ids.mob[key] == target.mobId then
                for _, itemKey in ipairs(pop.itemKeys) do
                    local itemId = xi.item[itemKey]
                    if itemId and bot:getItemCount(itemId) > 0 then
                        return { npcId = pop.npcId, x = pop.x, y = pop.y, z = pop.z, itemId = itemId }
                    end
                end
            end
        end
    end

    return nil
end

local function camperCount(name)
    local list = campers[name]
    if list == nil then
        return 0
    end

    local count = 0
    for charId in pairs(list) do
        local st   = xi.worldbots.internal.peekState and xi.worldbots.internal.peekState(charId)
        local plan = st and st.goal and st.goal.kind == 'nm' and st.goal.nm
        if plan and plan.name == name and GetPlayerByID(charId) then
            count = count + 1
        else
            list[charId] = nil -- moved on (or logged off)
        end
    end

    return count
end

local function joinCamp(charId, name)
    campers[name] = campers[name] or {}
    campers[name][charId] = true
end

-- Over MAX_CAMPERS at this camp: is this bot one of the latest to arrive
-- (by when its camp started) - the ones that should make room? Sponsors'
-- picks never make room, and don't count against the others' places.
local function crowdedOut(charId, plan)
    local list = campers[plan.name]
    if plan.chosen or list == nil or camperCount(plan.name) <= MAX_CAMPERS then
        return false
    end

    local mine, earlier = plan.untilAt, 0
    for other in pairs(list) do
        local st = other ~= charId and xi.worldbots.internal.peekState(other)
        local op = st and st.goal and st.goal.nm
        if op and not op.chosen and (op.untilAt < mine or (op.untilAt == mine and other < charId)) then
            earlier = earlier + 1
        end
    end

    return earlier >= MAX_CAMPERS
end

local function leaveCamp(charId, name)
    if campers[name] then
        campers[name][charId] = nil
    end
end

-- Decides how to camp this NM now, or nil if it can't be got right now.
local function campPlan(bot, target)
    if target.claimed then
        -- Claimed by its own side already (an aggressive NM that jumped the
        -- team as it arrived): carry on. Anyone else's: not this one.
        local mob = GetMobByID(target.mobId)
        if not (mob and bot:hasClaim(mob)) then
            return nil
        end
    end

    if target.spawned then
        return { mode = 'up', spot = { x = target.x, y = target.y, z = target.z } }
    end

    if isLottery(target) then
        local phs = placeholdersOf(target.mobId)
        if #phs > 0 then
            return { mode = 'lottery', phs = phs, spot = { x = target.x, y = target.y, z = target.z } }
        end
    end

    -- A timed spawn: a window NM, or a scripted one its script has put on a
    -- respawn timer (Argus / Leech King take turns, 1-2 hours each). A
    -- scripted NM without one is a forced pop - handled below.
    if (target.windowed or target.scripted) and target.respawnSec >= 0 then
        local travel = target.hops * TRAVEL_SEC_PER_HOP
        if target.respawnSec <= travel + WINDOW_LEAD_SEC then
            return { mode = 'window', spot = { x = target.x, y = target.y, z = target.z } }
        end
    end

    if target.scripted then
        local pop = forcedPopFor(bot, target)
        if pop then
            return { mode = 'pop', pop = pop, spot = { x = pop.x, y = pop.y, z = pop.z } }
        end
        -- Its pop item picked up first (the Sky: a Curtana for Brigandish Blade).
        local fetch = xi.worldbots.endgame and xi.worldbots.endgame.fetchFor and xi.worldbots.endgame.fetchFor(target.mobId)
        if fetch then
            return { mode = 'fetch', fetch = fetch, spot = { x = fetch.x, y = fetch.y, z = fetch.z } }
        end
    end

    return nil
end

-- Called when the bot picks a new goal: maybe go camp an NM. True if it did.
-- force: an NM-hunting campaign (worldbots_campaign.lua) - look every time,
-- not now and then.
function nm.maybeCamp(bot, charId, state, now, force)
    if
        bot:getMainLvl() < NM_MIN_LEVEL or
        (xi.worldbots.endgame and xi.worldbots.endgame.busy and xi.worldbots.endgame.busy(charId)) or
        xi.worldbots.hire.isHired(state) or
        (not force and now < (state.nextNMCheckAt or 0))
    then
        return false
    end

    -- At the level cap, gear is its progression: more often, more readily
    -- (worldbots_capped.lua).
    local isCapped = (xi.worldbots.capped and xi.worldbots.capped.is(bot))
    state.nextNMCheckAt = now + (isCapped and xi.worldbots.capped.NM_CHECK_SEC or NM_CHECK_SEC)
    if not force and math.randomFloat(0, 1) >= (isCapped and xi.worldbots.capped.NM_CHANCE or NM_CHANCE) then
        return false
    end

    -- Solo only: a party is together for EXP - a leader taking everyone off
    -- to camp an NM for its own gear stalls the whole party.
    if bot:getPartySize() > 1 then
        return false
    end

    local size     = xi.worldbots.party.huntSize(bot)
    local limit    = maxCon(size)
    local cooldown = state.nmCooldown or {}
    state.nmCooldown = cooldown

    local wantsParty = false
    for _, target in ipairs(GetBotNMTargets(charId, NM_MAX_HOPS)) do
        -- Not on cooldown, and not one that keeps killing it.
        local mem = xi.worldbots.memory
        if
            now >= (cooldown[target.mobId] or 0) and
            not mem.avoid(bot, mem.NM, target.mobId, now) and
            camperCount(target.name) < MAX_CAMPERS -- crowded: someone else's camp
        then
            if target.con > limit then
                wantsParty = wantsParty or target.con <= CON_VERY
            else
                local plan = campPlan(bot, target)
                if plan then
                    plan.mobId    = target.mobId
                    plan.name     = target.name
                    plan.item     = target.bestItemName
                    plan.zoneId   = target.zoneId
                    plan.untilAt  = now + CAMP_MAX_SEC
                    xi.worldbots.internal.setGoal(charId, state, 'nm', target.zoneId)
                    state.goal.nm        = plan
                    state.goal.untilTime = plan.untilAt -- the camp, not the usual dwell, decides
                    joinCamp(charId, target.name)
                    xi.worldbots.log.nmCamp(bot, target.name, target.bestItemName, GetBotZoneName(target.zoneId), plan.mode)
                    return true
                end
            end
        end
    end

    -- An NM worth having but too tough alone: look for a party.
    if wantsParty and size <= 1 then
        xi.worldbots.party.maybeSeek(bot, charId, now)
    end

    return false
end

-- A sponsor's chosen NM (worldbots_campaign.lua): camp that one, wherever it
-- is and whatever it drops. Its spawn points share a name, so placeholders
-- of all of them count. Too tough alone: a solo bot looks for a party; a
-- party leader takes its party. True if it set off.
-- waitAnyway: an NM-hunting campaign - with nothing to camp yet (not up, its
-- window far off or no timer at all - Argus while it's Leech King's turn), go
-- and wait at its spawn rather than level elsewhere and miss the pop.
-- opts (optional): { phs = { mob ids } } - what to kill to bring it up when
-- the NM data doesn't know (King Arthro: its ten Knight Crabs); endgame =
-- true: a linkshell's endgame camp - no level check (HNMs are nearly all 80+:
-- Guivre is 84, incredibly tough to any 75, and it's what they came for).
function nm.campChosen(bot, charId, state, now, mobId, waitAnyway, opts)
    -- (false, why: a linkshell event says why it couldn't set out)
    if xi.worldbots.hire.isHired(state) then
        return false, 'its leader is hired'
    end

    local inParty = bot:getPartySize() > 1
    if inParty and not xi.worldbots.party.isLeader(bot, charId, now) then
        return false, 'its leader is not leading the party' -- the party is together; its leader decides
    end

    local target = GetBotNMTarget(charId, mobId)
    local mem    = xi.worldbots.memory
    -- (A linkshell's endgame call overrides what killed it before: it goes
    -- with the team, and a strategy, this time.)
    if target == nil then
        return false, 'no way there'
    end
    if not (opts and (opts.endgame or opts.helped)) and mem.avoid(bot, mem.NM, target.mobId, now) then
        return false, 'avoided'
    end

    local size = xi.worldbots.party.huntSize(bot)
    -- Helpers or not: Tough and harder only with a healer and a tank along
    -- (2026-12-02). (Endgame teams are built by role already.)
    if opts and opts.helped and not opts.endgame and target.con >= CON_TOUGH and not xi.worldbots.party.balanced(bot) then
        return false, 'no healer and tank with it'
    end
    if target.con > maxCon(size) and not (opts and (opts.endgame or opts.helped)) then
        if not inParty then
            xi.worldbots.party.maybeSeek(bot, charId, now)
        end

        return false
    end

    local plan = nil
    if opts and opts.phs and #opts.phs > 0 then
        plan = { mode = 'lottery', phs = opts.phs, spot = { x = target.x, y = target.y, z = target.z } }
    else
        plan = campPlan(bot, target)
    end

    if plan == nil and isLottery(target) then
        -- Its own spawn point has no placeholders: try its other spawn points'.
        local phs = {}
        for _, id in ipairs(target.ids or {}) do
            for _, ph in ipairs(placeholdersOf(id)) do
                table.insert(phs, ph)
            end
        end

        if #phs > 0 then
            plan = { mode = 'lottery', phs = phs, spot = { x = target.x, y = target.y, z = target.z } }
        end
    end

    if plan == nil and waitAnyway then
        plan = { mode = 'wait', spot = { x = target.x, y = target.y, z = target.z } }
    end

    if plan == nil then
        return false, 'nothing to camp' -- not up and nothing to camp yet (a far-off window, no pop item): level meanwhile
    end

    plan.mobId         = target.mobId
    plan.name          = target.name
    plan.zoneId        = target.zoneId
    plan.untilAt       = now + CAMP_MAX_SEC
    plan.chosen        = true
    plan.phSearchYalms = opts and opts.phSearchYalms or nil
    xi.worldbots.internal.setGoal(charId, state, 'nm', target.zoneId)
    state.goal.nm        = plan
    state.goal.untilTime = plan.untilAt
    -- Routed to the piece of the zone the NM is on, not the nearest entrance:
    -- King Arthro's shore is only reached through King Ranperre's Tomb.
    state.goal.reachSpot = plan.spot
    joinCamp(charId, target.name) -- (a sponsor's pick: counted, never turned away)
    if inParty then
        xi.worldbots.party.setDestination(bot, charId, target.zoneId, now)
        xi.worldbots.party.setCampSpot(bot, charId, plan.spot, now)
    end

    xi.worldbots.log.nmCamp(bot, target.name, nil, GetBotZoneName(target.zoneId), plan.mode)
    return true
end

-- Arrived in the NM's zone: where to wait.
function nm.campSpot(state)
    local plan = state.goal and state.goal.nm
    return plan and plan.spot or nil
end

local function endCamp(bot, charId, state, now, outcome)
    local plan = state.goal and state.goal.nm
    if plan then
        -- Beat anyone to it? (Rivals keep score - worldbots_relations.lua.)
        if outcome == 'defeated' and xi.worldbots.relations and xi.worldbots.relations.onNMRace then
            local others = {}
            for otherId in pairs(campers[plan.name] or {}) do
                if otherId ~= charId then
                    table.insert(others, otherId)
                end
            end
            xi.worldbots.relations.onNMRace(bot, charId, plan.name, others, now)
        end

        leaveCamp(charId, plan.name)
        state.lastCamp = { name = plan.name, mobId = plan.mobId, outcome = outcome, at = now } -- (a linkshell event's result - worldbots_endgame.lua)
        state.nmCooldown = state.nmCooldown or {}
        state.nmCooldown[plan.mobId] = now + NM_COOLDOWN_SEC
        xi.worldbots.log.nmResult(bot, plan.name, outcome)
        if outcome == 'defeated' then
            nm.noteDefeated(bot, plan.mobId)
            xi.worldbots.social.onNMDefeated(bot, charId, state, now)
        end
    end

    state.goal = nil
end

-- Goes for the mob: walk closer if needed, then engage.
-- The NMs that take turns with this one (Argus: Leech King) - killing one of
-- them can bring this one up next. Empty for most NMs.
function nm.partnersOf(mobId)
    if partnerCache[mobId] then
        return partnerCache[mobId]
    end

    local result = {}
    partnerCache[mobId] = result

    local mob = GetMobByID(mobId)
    local zoneId = mob and mob:getZoneID()
    local ids = zoneId and zones[zoneId] and zones[zoneId].mob
    if ids == nil then
        return result
    end

    local zoneKey = nil
    for name, id in pairs(xi.zone) do
        if id == zoneId then
            zoneKey = name
            break
        end
    end

    local function idsOf(key)
        local v = ids[key]
        if type(v) == 'number' then
            return { v }
        elseif type(v) == 'table' then
            local out = {}
            for _, id in pairs(v) do
                if type(id) == 'number' then
                    table.insert(out, id)
                end
            end
            return out
        end
        return {}
    end

    for _, group in ipairs(PARTNER_GROUPS[zoneKey or ''] or {}) do
        local mine = false
        for _, key in ipairs(group) do
            for _, id in ipairs(idsOf(key)) do
                if id == mobId then
                    mine = true
                end
            end
        end

        if mine then
            for _, key in ipairs(group) do
                for _, id in ipairs(idsOf(key)) do
                    if id ~= mobId then
                        table.insert(result, id)
                    end
                end
            end
        end
    end

    return result
end

local function attack(bot, charId, status, mobId)
    if status.distance > ENGAGE_RANGE then
        WalkBotTo(charId, status.x, status.y, status.z)
    else
        EngageBotTarget(charId, mobId)
    end
end

-----------------------------------
-- Opportunistic NMs: while levelling, an NM that's up anywhere in the zone,
-- unclaimed and a fight it (or its party) can take is worth the walk - for
-- its drop or just the kill. The levelling goal stays - it goes back to it
-- afterwards.
-----------------------------------
local OPPORTUNITY_CHECK_SEC  = 10
local OPPORTUNITY_RADIUS     = 5000    -- yalms: anywhere in the zone - an NM that's up is worth the walk
local OPPORTUNITY_MAX_SEC    = 10 * 60 -- give up on one it can't get to in this long
local OPPORTUNITY_MIN_LEVEL  = 5
-- Solo (2026-11-26, Khorus: a lone 72-75 DRK went for Frost Flambeau, Likho,
-- Boreal Hound... across whole zones and died to each - 386 deaths): an NM
-- is far tougher than a normal mob of the same con, so on its own a bot only
-- goes for one that's Easy Prey or weaker, close by - and after dying to
-- chases it leaves NMs it comes across alone for a good while.
local CON_EASY                   = 2
local SOLO_OPPORTUNITY_RADIUS    = 120
local CHASE_DEATHS_VAR           = '[WB]NMChaseDeaths' -- deaths on opportunity chases (recent)
local CHASE_DEATH_AT_VAR         = '[WB]NMChaseDeathAt'
local CHASE_DEATH_WINDOW_SEC     = 6 * 60 * 60
local CHASE_DEATHS_LOCKOUT       = 2   -- this many in the window...
local CHASE_LOCKOUT_SEC          = 12 * 60 * 60 -- ...and no chases for this long

-----------------------------------
-- Help with an NM (2026-11-26: "bots can still hunt NMs it dies on, but only
-- if it brings a party willing to help them"): an NM that killed it on a
-- chase is remembered ('[WB]NMHelp'); free and out levelling again, it asks
-- friends, then its linkshells' members - near its level, free, allowed into
-- the zone - and with enough of them for the NM (maxCon) they camp it
-- together. Not enough: asked again later. Dropped once beaten, after
-- HELP_GIVE_UP_SEC, or after HELP_MAX_TRIES runs that didn't get it.
-- Higher-level NMs (2026-11-26: "bots willing to help can join an alliance
-- beyond 6"): an alliance of two or three parties (endgame.formAlliance -
-- balanced by role), each party's leader camping it.
-----------------------------------
local HELP_VAR           = '[WB]NMHelp'      -- the NM's mob id
local HELP_AT_VAR        = '[WB]NMHelpAt'    -- when it was remembered
local HELP_TRIES_VAR     = '[WB]NMHelpTries' -- runs with a party so far
local HELP_ASK_SEC       = 20 * 60           -- asks this often at most
local HELP_GIVE_UP_SEC   = 3 * 24 * 60 * 60
local HELP_MAX_TRIES     = 2
local HELP_LEVEL_SPREAD  = 6                 -- helpers within this many levels of it
local HELP_FRIEND_MIN    = 300               -- GetBotFriendIds affinity (x10 scale)
local HELP_ALLIANCE_2    = 8                 -- Incredibly Tough, up to this many levels above it: two parties (12)
local HELP_ALLIANCE_3    = 14                -- ...up to this many: three (18); beyond, no one goes

-- How many it needs (it included) for an NM of this con to it, and that far
-- above its level: a party, or an alliance. nil: beyond any it could gather.
local function helpersNeeded(con, levelsOver)
    if con <= CON_TOUGH then
        return 3
    elseif con <= CON_VERY then
        return 6
    elseif levelsOver <= HELP_ALLIANCE_2 then
        return 12
    elseif levelsOver <= HELP_ALLIANCE_3 then
        return 18
    end
    return nil
end

local function clearHelp(bot)
    bot:setCharVar(HELP_VAR, 0)
    bot:setCharVar(HELP_AT_VAR, 0)
    bot:setCharVar(HELP_TRIES_VAR, 0)
end

-- The NM it wants help with (0 = none), dropped when stale.
function nm.helpWanted(bot, now)
    local mobId = bot:getCharVar(HELP_VAR)
    if mobId ~= 0 and (now - bot:getCharVar(HELP_AT_VAR) > HELP_GIVE_UP_SEC or bot:getCharVar(HELP_TRIES_VAR) >= HELP_MAX_TRIES) then
        clearHelp(bot)
        return 0
    end
    return mobId
end

local function freeToHelp(id, charId, now, zoneId, level)
    local m  = id ~= charId and IsBotCharacter(id) and GetPlayerByID(id)
    local st = m and xi.worldbots.internal.peekState and xi.worldbots.internal.peekState(id) or (m and xi.worldbots.internal.getState(id, now))
    return st and not m:isDead() and m:getPartySize() <= 1 and math.abs(m:getMainLvl() - level) <= HELP_LEVEL_SPREAD and
        (xi.worldbots.campaign == nil or xi.worldbots.campaign.get(m) == nil) and
        not (xi.worldbots.quests and not xi.worldbots.quests.mayEnter(m, zoneId)) and
        not (xi.worldbots.endgame and xi.worldbots.endgame.busy and xi.worldbots.endgame.busy(id)) and
        not (xi.worldbots.bcnm and xi.worldbots.bcnm.busy(id)) and
        not xi.worldbots.hire.isHired(st) and not (st.goal and st.goal.kind == 'craft') and
        not st.questTrip and now >= (st.noPartyUntil or 0) and m or nil
end

-- Out levelling on its own with an NM it wants help with: asks round, and
-- with enough helpers forms the party and camps it. True = it did.
local function askForHelp(bot, charId, state, now)
    if now < (state.nmHelpAskAt or 0) or bot:getPartySize() > 1 then
        return false
    end
    state.nmHelpAskAt = now + HELP_ASK_SEC

    local mobId = nm.helpWanted(bot, now)
    if mobId == 0 then
        return false
    end
    local target = GetBotNMTarget(charId, mobId)
    if target == nil then
        return false
    end
    local level = bot:getMainLvl()
    local need  = helpersNeeded(target.con, (target.maxLevel or target.minLevel or level) - level)
    if need == nil then
        clearHelp(bot) -- (beyond any party or alliance it could gather)
        return false
    end
    -- (a party fills up to six; an alliance to what it needs)
    local most = need <= 6 and 6 or need

    local picked, names, seen = {}, {}, { [charId] = true }
    local function consider(id)
        if #picked + 1 >= most or seen[id] then
            return
        end
        seen[id] = true
        local m = freeToHelp(id, charId, now, target.zoneId, level)
        if m then
            table.insert(picked, id)
            table.insert(names, m:getName())
        end
    end
    for _, id in ipairs(GetBotFriendIds and GetBotFriendIds(charId, HELP_FRIEND_MIN, 20) or {}) do
        consider(id)
    end
    local L = xi.worldbots.linkshell
    if L then
        local social, endgame = L.shellsOf(charId)
        for _, lsId in ipairs({ social, endgame }) do
            if lsId > 0 then
                for _, id in ipairs(L.onlineMembers(lsId)) do
                    consider(id)
                end
            end
        end
    end
    if #picked + 1 < need then
        return false -- (not enough willing and free yet)
    end

    xi.worldbots.party.stopSeeking(charId)
    local ids = { charId }
    for _, id in ipairs(picked) do
        table.insert(ids, id)
        xi.worldbots.party.stopSeeking(id)
        local st = xi.worldbots.internal.getState(id, now)
        if st then
            st.goal, st.nextGoalCheckAt = nil, nil -- (re-plan: with the party now)
        end
    end

    -- A party - or, beyond six, an alliance under it: its parties balanced
    -- by role, each led by its tank, every party leader camping the NM.
    local leaders = { charId }
    if #ids <= 6 or not (xi.worldbots.endgame and xi.worldbots.endgame.formAlliance and FormBotAlliance) then
        FormBotParty(charId, picked)
    else
        leaders = {}
        for _, p in ipairs(xi.worldbots.endgame.formAlliance(ids)) do
            if p[1] then
                table.insert(leaders, p[1])
            end
        end
    end
    if xi.worldbots.party.refreshFromEngine then
        xi.worldbots.party.refreshFromEngine(ids, now)
    end
    bot:setCharVar(HELP_TRIES_VAR, bot:getCharVar(HELP_TRIES_VAR) + 1)
    local alliance = #ids > 6
    xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'nm', 'nm_help',
        alliance and string.format('%s gathered an alliance of %d to take down %s', bot:getName(), #ids, target.name) or
            string.format('%s asked %s to help it take down %s', bot:getName(), table.concat(names, ', '), target.name),
        { mob_id = mobId, members = #picked, alliance = alliance and #leaders or 0 })

    local camped = false
    for _, id in ipairs(leaders) do
        local lb = GetPlayerByID(id)
        local ls = lb and xi.worldbots.internal.getState(id, now)
        if ls and nm.campChosen(lb, id, ls, now, mobId, true, { helped = true }) then
            camped = camped or id == charId
        end
    end
    return camped -- (not camped yet: the party levels together; camped next time it's up)
end
nm.askForHelp = askForHelp

-- A death on an opportunity chase (worldbots_memory.lua recordDeath): that
-- NM is one to come back for with help.
function nm.rememberForHelp(bot, mobId, now)
    if mobId and bot:getCharVar(HELP_VAR) ~= mobId then
        bot:setCharVar(HELP_VAR, mobId)
        bot:setCharVar(HELP_AT_VAR, now)
        bot:setCharVar(HELP_TRIES_VAR, 0)
    end
end

-- A death on an opportunity chase (worldbots_memory.lua recordDeath).
function nm.noteChaseDeath(bot, now)
    local n = bot:getCharVar(CHASE_DEATHS_VAR)
    if now - bot:getCharVar(CHASE_DEATH_AT_VAR) > CHASE_DEATH_WINDOW_SEC then
        n = 0
    end
    bot:setCharVar(CHASE_DEATHS_VAR, n + 1)
    bot:setCharVar(CHASE_DEATH_AT_VAR, now)
end

local function chasesLockedOut(bot, now)
    return bot:getCharVar(CHASE_DEATHS_VAR) >= CHASE_DEATHS_LOCKOUT and
        now - bot:getCharVar(CHASE_DEATH_AT_VAR) < CHASE_LOCKOUT_SEC
end
local NM_KILL_VAR            = '[WB]NMKill_' -- .. mob id: 1 = it has defeated this NM

-- Remembers an NM the bot (or its party) has defeated.
function nm.noteDefeated(bot, mobId)
    if mobId then
        bot:setCharVar(NM_KILL_VAR .. mobId, 1)
        if bot:getCharVar('[WB]NMHelp') == mobId then
            bot:setCharVar('[WB]NMHelp', 0)
        end
        if xi.worldbots.campaign then
            xi.worldbots.campaign.onNMDefeated(bot, mobId)
        end

        if xi.worldbots.relations and xi.worldbots.relations.onNMDefeated then
            xi.worldbots.relations.onNMDefeated(bot:getID(), mobId)
        end
    end
end

local function opportunityOver(bot, state, now, outcome)
    local chase = state.nmChase
    state.nmChase = nil
    if chase then
        state.nmCooldown = state.nmCooldown or {}
        state.nmCooldown[chase.mobId] = now + NM_COOLDOWN_SEC
        if chase.engaged then
            xi.worldbots.log.nmResult(bot, chase.name, outcome)
        end
    end
end

-- Can it walk to this spot without leaving the zone? (the route graph's
-- islands: GetBotRouteToSpot says "here" for its own side of the zone)
local function reachableHere(charId, zoneId, target)
    if GetBotRouteToSpot == nil or target.x == nil then
        return true
    end
    local ok, r = pcall(GetBotRouteToSpot, zoneId, zoneId, target.x, target.y, target.z, charId)
    return ok and r ~= nil and r.here == true
end

-- Exclude 18-man / endgame HNMs (Hydra, Cerberus, Khimaira, Fafnir, etc.) from
-- casual EXP-party opportunity chases.
local ENDGAME_HNM_NAMES =
{
    ['Hydra'] = true, ['Cerberus'] = true, ['Khimaira'] = true,
    ['Fafnir'] = true, ['Nidhogg'] = true, ['Behemoth'] = true, ['King Behemoth'] = true,
    ['Adamantoise'] = true, ['Aspidochelone'] = true, ['Tiamat'] = true,
    ['Jormungand'] = true, ['Vrtra'] = true, ['Kirin'] = true,
    ['Byakko'] = true, ['Genbu'] = true, ['Seiryu'] = true, ['Suzaku'] = true,
    ['Jailer of Love'] = true, ['Absolute Virtue'] = true,
}

local function isEndgameHnm(target)
    if target == nil then
        return false
    end
    if target.name and ENDGAME_HNM_NAMES[target.name] then
        return true
    end
    return false
end

-- Per tick, ahead of the NM camp step. True = handled (going for an NM).
function nm.opportunity(bot, charId, state, now, zoneId)
    local chase = state.nmChase
    if chase then
        local status = GetBotMobStatus(charId, chase.mobId)
        if not status.found or now >= chase.untilAt then
            opportunityOver(bot, state, now, 'gave up')
            return false
        end

        if not status.alive then
            opportunityOver(bot, state, now, chase.engaged and 'defeated' or 'gave up')
            if chase.engaged then
                nm.noteDefeated(bot, chase.mobId)
                xi.worldbots.social.onNMDefeated(bot, charId, state, now)
            end
            return false
        end

        if status.claimed and not claimedByUs(bot, status, chase.mobId) then
            opportunityOver(bot, state, now, 'claimed by someone else')
            return false
        end

        -- Something else on it (aggro picked up on the way): the chase waits
        -- while the combat step fights back - it went first every tick, so
        -- Viridescent walked to Calchas with Anticans hitting her.
        local attacker = FindBotAttacker and FindBotAttacker(charId)
        if attacker and attacker.mobId ~= chase.mobId then
            return false
        end

        -- Only while it's still just out levelling here: a campaign or any
        -- other goal since (a sponsor's NM, an errand, travel) comes first -
        -- unless it's already fighting it. (Viridescent chased Calchas for
        -- 13 minutes across the desert after her Picolaton campaign began.)
        local goal = state.goal
        if not chase.engaged and (state.travel or (goal and (goal.kind ~= 'level' or goal.zoneId ~= zoneId))) then
            opportunityOver(bot, state, now, 'had other plans')
            return false
        end

        -- (Checked once: one it can't walk to is dropped - see reachableHere.)
        if not chase.reachChecked and status.x then
            chase.reachChecked = true
            if not chase.engaged and not reachableHere(charId, zoneId, status) then
                opportunityOver(bot, state, now, 'no way to it')
                return false
            end
        end

        -- Stall detection: if the bot isn't getting any closer to the NM (e.g.
        -- cliff, ledge, or disconnected navmesh island in Wajaom Woodlands),
        -- drop the chase cleanly instead of freezing the whole party for 10 min.
        if not chase.engaged and status.distance then
            if status.distance < (chase.bestDist or math.huge) - 3 then
                chase.bestDist   = status.distance
                chase.progressAt = now
            elseif now >= (chase.progressAt or now) + 35 then
                opportunityOver(bot, state, now, 'could not reach it')
                return false
            end
        end

        chase.engaged = chase.engaged or status.distance <= ENGAGE_RANGE
        attack(bot, charId, status, chase.mobId)
        return true
    end

    -- Only out levelling (not travelling, on errands or camping something).
    local goal = state.goal
    if
        GetBotNearbyNMs == nil or
        now < (state.nextNMChanceAt or 0) or
        bot:getMainLvl() < OPPORTUNITY_MIN_LEVEL or
        xi.worldbots.hire.isHired(state) or
        state.travel or
        state.healing or bot:getHPP() < 75 or -- resting / hurt: not now
        goal == nil or goal.kind ~= 'level' or goal.zoneId ~= zoneId
    then
        return false
    end

    state.nextNMChanceAt = now + OPPORTUNITY_CHECK_SEC

    -- In a party only the leader decides; the rest follow it in (assist).
    local size = xi.worldbots.party.huntSize(bot)
    if bot:getPartySize() > 1 and not xi.worldbots.party.isLeader(bot, charId, now) then
        return false
    end

    local solo     = size <= 1
    if solo and askForHelp(bot, charId, state, now) then
        return true
    end
    if chasesLockedOut(bot, now) then
        return false
    end
    local limit    = solo and CON_EASY or maxCon(size)
    local cooldown = state.nmCooldown or {}
    local mem      = xi.worldbots.memory
    for _, target in ipairs(GetBotNearbyNMs(charId, solo and SOLO_OPPORTUNITY_RADIUS or OPPORTUNITY_RADIUS)) do
        -- A testimony (the job-unlock Rare item) is no reason to go: as no
        -- prize at all - and one it has beaten before has nothing else to offer.
        local prizeName = target.prizeId > 0 and target.prizeName or nil
        if prizeName and string.find(string.lower(prizeName), 'testimony', 1, true) then
            prizeName = nil
        end
        local worthIt = prizeName ~= nil or target.prizeId == 0 or bot:getCharVar(NM_KILL_VAR .. target.mobId) == 0
        if
            worthIt and
            not isEndgameHnm(target) and
            target.con <= limit and
            now >= (cooldown[target.mobId] or 0) and
            not mem.avoid(bot, mem.NM, target.mobId, now) and
            -- Claim etiquette: a real player nearby gets it.
            not IsRealPlayerNearMob(target.mobId, zoneId, PLAYER_NEAR_YALMS) and
            -- One it can walk to from where it is: not behind a locked door
            -- or on another part of the zone. (Viridescent stood for 10
            -- minutes in Sea Serpent Grotto "going for" Abyss Sahagin
            -- behind its Sahagin-key doors.)
            reachableHere(charId, zoneId, target)
        then
            state.nmChase = { mobId = target.mobId, name = target.name, untilAt = now + OPPORTUNITY_MAX_SEC, progressAt = now }
            xi.worldbots.log.nmSpotted(bot, target.name, prizeName)
            return true
        end
    end

    return false
end

-- Camping an NM in this zone and it's up - unclaimed, or already ours: it
-- comes before the next placeholder or any other prey (worldbots.lua runs
-- nm.step ahead of hunting when this is true).
function nm.campTargetUp(charId, state, zoneId)
    local goal = state.goal
    local plan = goal and goal.kind == 'nm' and goal.nm
    if not plan or goal.zoneId ~= zoneId or not goal.settled then
        return false
    end

    local status = GetBotMobStatus(charId, plan.mobId)
    local bot = GetPlayerByID(charId)
    return status.found and status.alive and (not status.claimed or (bot ~= nil and claimedByUs(bot, status, plan.mobId)))
end

-- Every tick, fighting or not: the camped NM up and claimed by its party is
-- "we had it" (plan.engaged), so its death ends the camp as 'defeated'.
-- nm.step only runs when nothing else has the tick - in the fight, the
-- assist / boss-fight steps have it - and Rain's party killed Charybdis,
-- the camp never knew it had been up, and they camped its placeholders on
-- in its spawn room with the linkshell event still "running".
local WATCH_SEC = 2
function nm.watch(bot, charId, state, now)
    local goal = state.goal
    local plan = goal and goal.kind == 'nm' and goal.nm
    if not plan or plan.engaged or now < (plan.watchAt or 0) then
        return
    end

    plan.watchAt = now + WATCH_SEC
    local status = GetBotMobStatus(charId, plan.mobId)
    if status.found and status.alive and status.claimed and claimedByUs(bot, status, plan.mobId) then
        plan.engaged = true
    end
end

-- Per tick while the bot's goal is an NM camp in this zone. True = handled.
function nm.step(bot, charId, state, now, zoneId)
    local goal = state.goal
    local plan = goal and goal.kind == 'nm' and goal.nm
    if not plan or goal.zoneId ~= zoneId or not goal.settled then
        return false
    end

    if now >= plan.untilAt then
        endCamp(bot, charId, state, now, 'gave up')
        return false
    end

    -- Too many at this camp (it was set up before anyone counted, or they all
    -- came at once): the latest arrivals move on - unless it's up right now.
    if now >= (plan.crowdCheckAt or 0) then
        plan.crowdCheckAt = now + 30
        joinCamp(charId, plan.name)
        if crowdedOut(charId, plan) then
            local status = GetBotMobStatus(charId, plan.mobId)
            if not (status.found and status.alive) then
                endCamp(bot, charId, state, now, 'too crowded')
                return false
            end
        end
    end

    local status = GetBotMobStatus(charId, plan.mobId)
    if not status.found then
        endCamp(bot, charId, state, now, 'gave up')
        return false
    end

    -- We had it and now it's gone: done.
    if plan.engaged and not status.alive then
        endCamp(bot, charId, state, now, 'defeated')
        return false
    end

    if status.alive then
        if status.claimed and not claimedByUs(bot, status, plan.mobId) then
            -- Someone else's: hands off.
            endCamp(bot, charId, state, now, 'claimed by someone else')
            return false
        end

        if not status.claimed then
            -- Fresh pop: give a nearby player their chance first.
            plan.seenAt = plan.seenAt or now
            if IsRealPlayerNearMob(plan.mobId, zoneId, PLAYER_NEAR_YALMS) then
                plan.grace = plan.grace or math.random(PLAYER_GRACE_MIN, PLAYER_GRACE_MAX)
                if now < plan.seenAt + plan.grace then
                    return true
                end
            end
        end

        -- Up, but a long way off (it popped across the zone, or the walk to
        -- the camp settled short): walked to like a camp - the walk that gets
        -- past ledges and stalls - not a WalkBotTo at it every tick, which
        -- never got going: TheArchons' Hydra alliance stood 750 yalms from
        -- it in Wajaom for two hours, Hydra up and unclaimed (2026-12-05).
        if status.distance > CHASE_WALK_YALMS and not bot:isEngaged() then
            plan.spot     = { x = status.x, y = status.y, z = status.z }
            goal.settled  = false
            goal.reachSpot = plan.spot
            state.walk    = nil
            return false
        end

        plan.engaged = true
        attack(bot, charId, status, plan.mobId)
        return true
    end

    plan.seenAt, plan.grace = nil, nil

    -- Not up yet. A campaign's NM with partners (Argus / Leech King take turns):
    -- kill whichever partner is up - it may well bring this one up next.
    if plan.chosen then
        for _, pid in ipairs(nm.partnersOf(plan.mobId)) do
            local ps = GetBotMobStatus(charId, pid)
            if ps.found and ps.alive then
                if ps.claimed and ps.ours then
                    return true -- already at it
                elseif not ps.claimed and ps.distance <= PARTNER_YALMS then
                    plan.partner = pid
                    attack(bot, charId, ps, pid)
                    return true
                end
            end
        end
    end

    -- Not up yet.
    if plan.mode == 'lottery' then
        -- Kill its placeholders as they come up.
        local phRange = plan.phSearchYalms or PH_SEARCH_YALMS
        for _, phId in ipairs(plan.phs) do
            local ph = GetBotMobStatus(charId, phId)
            if ph.alive and not ph.claimed and ph.distance <= phRange then
                attack(bot, charId, ph, phId)
                return true
            end
        end
    elseif plan.mode == 'fetch' then
        local dx, dz = plan.fetch.x - bot:getXPos(), plan.fetch.z - bot:getZPos()
        if math.sqrt(dx * dx + dz * dz) > 4 then
            WalkBotTo(charId, plan.fetch.x, plan.fetch.y, plan.fetch.z)
            return true
        end
        -- Picked up: on to its ??? to pop it.
        local pop = xi.worldbots.endgame.fetchAt(bot, plan.mobId) and forcedPopFor(bot, { zoneId = plan.zoneId, mobId = plan.mobId })
        if pop == nil then
            endCamp(bot, charId, state, now, 'its pop item was gone')
            return false
        end
        plan.mode, plan.pop, plan.fetch = 'pop', pop, nil
        plan.spot = { x = pop.x, y = pop.y, z = pop.z }
        state.goal.reachSpot = plan.spot
        return true
    elseif plan.mode == 'pop' and not plan.traded then
        local dx, dz = plan.pop.x - bot:getXPos(), plan.pop.z - bot:getZPos()
        if math.sqrt(dx * dx + dz * dz) > 4 then
            WalkBotTo(charId, plan.pop.x, plan.pop.y, plan.pop.z)
            return true
        end

        plan.traded = TradeBotItemToNpc(charId, plan.pop.npcId, plan.pop.itemId, 1)
        if not plan.traded then
            endCamp(bot, charId, state, now, 'could not pop it')
            return false
        end

        return true
    end

    -- Waiting for it, but settled somewhere else: a walk to the camp that
    -- ended short (stopped to regroup the alliance on the way) counts as
    -- arriving - Jihl, leading Elysium's Iriz Ima alliance, "settled" 380
    -- yalms from its ??? and the whole alliance waited there. Off again.
    if plan.mode == 'wait' and plan.spot then
        local dx, dz = plan.spot.x - bot:getXPos(), plan.spot.z - bot:getZPos()
        if math.sqrt(dx * dx + dz * dz) > CAMP_DRIFT_YALMS and not bot:isEngaged() then
            goal.settled = false
            state.walk   = nil
            return false
        end
    end

    return false -- waiting: let it loiter / rest / fight back as usual
end

return nm
