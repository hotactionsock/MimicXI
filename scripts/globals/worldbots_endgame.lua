-----------------------------------
-- xi.worldbots.endgame - linkshells at endgame (docs/worldbots-endgame-plan.md).
--
-- Step 2 (this file so far): each linkshell's endgame state.
--   HNM roster - the leader marks members with any main at 75 as HNM: they
--                favour LS endgame over everything else. Kept fresh every
--                MANAGE_SEC from online members (an offline one keeps its mark).
--   standing   - days in the linkshell + attendance at its events
--                (loot and relic priority, the Gjallarhorn rule).
--   bank       - gil and Dynamis currency pooled for the linkshell.
--   calendar   - the linkshell's next event (step 3 fills it in): type,
--                target, start time, allied linkshell; and on each called
--                member, the event and the job they were given.
--   allies     - two linkshells whose leaders get on (and that aren't rivals)
--                may run content together (decided 2026-11-16).
-- Steps 3-6 (the leader's decisions, team building, the activities) build on it.
--
-- Server variables (the website reads them - linkshells.py):
--   WB_LS_<id>_GIL, _BILLS, _COINS, _SHELLS   the bank: gil, and Dynamis
--                                             currency (byne bills, bronze/
--                                             silverpieces, white/jadeshells -
--                                             in single-unit pieces)
--   WB_LS_<id>_EVT, _EVT_AT, _EVT_TGT, _EVT_ALLY   the calendar (EVENTS)
--   WB_LSH_<charid>    1 = marked HNM by its linkshell's leader
--   WB_LSA_<charid>    LS events attended (since it joined)
--   WB_LSC_<charid>    the event (its start time) it's been called to; 0 none
--   WB_LSCJ_<charid>   the job given for it: main + 32 * sub
--   WB_MAINS_<charid>  its main jobs, packed (worldbots_jobs.lua)
--   WB_MLV_<charid>    its best main job level (refreshed while online)
--   WB_LSALLY_<lo>_<hi>  1 = the two linkshells are allies (last seen with
--                        both leaders online)
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.endgame = xi.worldbots.endgame or {}

local endgame = xi.worldbots.endgame

local MANAGE_SEC     = 300
local HNM_LEVEL      = 75   -- a main at this level: HNM
endgame.ENDGAME_LEVEL = 66  -- tiers 1 and 3, and Dynamis, from this level (decided 2026-11-16)
local ALLY_AFFINITY  = 25   -- the leaders' mutual affinity that makes two linkshells allies
local ATTEND_WEIGHT  = 2    -- standing: days in the linkshell + this per event attended

-- Calendar event types (WB_LS_<id>_EVT).
endgame.EVENTS = { NONE = 0, NM = 1, DYNAMIS = 2, KSNM = 3, HNM = 4, KSNM18 = 5 }
endgame.EVENT_NAMES = { [1] = 'an endgame NM', [2] = 'Dynamis', [3] = 'a KSNM', [4] = 'an HNM', [5] = 'an 18-person KSNM' }

-- Bank accounts (WB_LS_<id>_<KEY>).
endgame.BANK = { gil = 'GIL', bills = 'BILLS', coins = 'COINS', shells = 'SHELLS' }

local nextManageAt = 0

local function lsVar(id, key)
    return string.format('WB_LS_%d_%s', id, key)
end

-----------------------------------
-- Members
-----------------------------------

-- Best level among the bot's mains (online: read now and remembered; offline:
-- the last one remembered).
function endgame.mainLevel(charId)
    local bot = GetPlayerByID(charId)
    if bot and IsBotCharacter(charId) and xi.worldbots.jobs and xi.worldbots.internal then
        local state = xi.worldbots.internal.getState(charId, GetSystemTime())
        local info  = GetBotJobInfo(charId)
        if state and info then
            local best = 0
            for _, job in ipairs(xi.worldbots.jobs.mains(bot, charId, state)) do
                best = math.max(best, info.levels[job] or 0)
            end

            if best ~= GetServerVariable('WB_MLV_' .. charId) then
                SetServerVariable('WB_MLV_' .. charId, best)
            end

            return best
        end
    end

    return GetServerVariable('WB_MLV_' .. charId)
end

function endgame.isHnm(charId)
    return GetServerVariable('WB_LSH_' .. charId) == 1
end

-- Days in its linkshell, plus ATTEND_WEIGHT per LS event attended.
function endgame.standing(charId, now)
    local joined = GetServerVariable('WB_LSEJ_' .. charId) -- (its endgame linkshell: worldbots_linkshell.lua)
    if joined == 0 then
        return 0
    end

    local days = math.max(0, (now or GetSystemTime()) - joined) / 86400
    return days + ATTEND_WEIGHT * GetServerVariable('WB_LSA_' .. charId)
end

-- One more LS event attended.
function endgame.attended(charId)
    SetServerVariable('WB_LSA_' .. charId, GetServerVariable('WB_LSA_' .. charId) + 1)
end

-- Its linkshell's roster, for the leader: { charId, hnm, level, standing,
-- online } per member, HNM first, then by standing.
function endgame.roster(lsId, now)
    local info = xi.worldbots.linkshell.endgameInfo(lsId)
    if info == nil then
        return {}
    end

    local out = {}
    for _, charId in ipairs(info.members) do
        table.insert(out, {
            charId   = charId,
            hnm      = endgame.isHnm(charId),
            level    = endgame.mainLevel(charId),
            standing = endgame.standing(charId, now),
            online   = GetPlayerByID(charId) ~= nil,
        })
    end

    table.sort(out, function(a, b)
        if a.hnm ~= b.hnm then
            return a.hnm
        end
        return a.standing > b.standing
    end)
    return out
end

-- Left its linkshell (worldbots_linkshell.lua removeMember): its endgame
-- marks and calls go with it.
function endgame.onLeft(charId)
    for _, key in ipairs({ 'WB_LSH_', 'WB_LSA_', 'WB_LSC_', 'WB_LSCJ_' }) do
        if GetServerVariable(key .. charId) ~= 0 then
            SetServerVariable(key .. charId, 0)
        end
    end
end

-----------------------------------
-- The bank
-----------------------------------

function endgame.bank(lsId)
    local out = {}
    for name, key in pairs(endgame.BANK) do
        out[name] = GetServerVariable(lsVar(lsId, key))
    end

    return out
end

-- Adds (or with a negative amount, takes) from an account. False if it
-- would go below zero.
function endgame.deposit(lsId, account, amount)
    local key = endgame.BANK[account]
    if key == nil then
        return false
    end

    local now = GetServerVariable(lsVar(lsId, key))
    if now + amount < 0 then
        return false
    end

    SetServerVariable(lsVar(lsId, key), now + amount)
    return true
end

-----------------------------------
-- The calendar
-----------------------------------

-- The linkshell's next event: { type, at, target, ally } or nil.
function endgame.event(lsId)
    local kind = GetServerVariable(lsVar(lsId, 'EVT'))
    if kind == 0 then
        return nil
    end

    return {
        type   = kind,
        at     = GetServerVariable(lsVar(lsId, 'EVT_AT')),
        target = GetServerVariable(lsVar(lsId, 'EVT_TGT')),
        ally   = GetServerVariable(lsVar(lsId, 'EVT_ALLY')),
    }
end

function endgame.schedule(lsId, kind, at, target, ally)
    SetServerVariable(lsVar(lsId, 'EVT'), kind)
    SetServerVariable(lsVar(lsId, 'EVT_AT'), at)
    SetServerVariable(lsVar(lsId, 'EVT_TGT'), target or 0)
    SetServerVariable(lsVar(lsId, 'EVT_ALLY'), ally or 0)
end

function endgame.clearEvent(lsId)
    endgame.schedule(lsId, 0, 0, 0, 0)
end

-- Endgame nights: a linkshell calls a team only on its posted nights -
-- SESSIONS_PER_WEEK fixed slots (the weekday and hour set by its id, server
-- time), each with a plan posted ahead (the rotation below), shown on its
-- web page (WB_LS_<id>_SESS1_AT/_PLAN, SESS2_*). A one-off night (the leader
-- calling off and resetting: !worldbot endgame cancel) is WB_LS_<id>_SESS_AT
-- / _SESS_PLAN; the last one dealt with is WB_LS_<id>_SESS_DONE.
endgame.PLANS      = { ANY = 0, NM = 1, HNM = 2, KSNM = 3, DYNAMIS = 4 }
endgame.PLAN_NAMES = { [0] = "leader's pick", [1] = 'NM hunt', [2] = 'HNM', [3] = 'KSNM', [4] = 'Dynamis' }
local SESSIONS_PER_WEEK  = 7 -- a night every day: posted whether or not they turn out able to run it
local SESSION_WINDOW_SEC = 60 * 60  -- the call can still go out this long after the posted start
local PLAN_ROTATION      = { 1, 3, 1, 4, 1, 2 } -- NM, KSNM, NM, Dynamis, NM, HNM (mostly NMs)
-- NM hunts between the nights: every NM_HUNT_EVERY_SEC (its hours offset by
-- the linkshell's id, so they don't all go at once), a look for an endgame NM
-- that's up or due - nothing called if none is. Not within NM_HUNT_CLEAR_SEC
-- of a night (that's the night's). (Asked for 2026-11-19: "much more common,
-- look every 4 hours or so".)
local NM_HUNT_EVERY_SEC = 4 * 3600
local NM_HUNT_CLEAR_SEC = 2 * 3600

local function slotsOf(lsId)
    local first = lsId % 7                 -- weekday 0 = Sunday
    local out   = {}
    for i = 0, SESSIONS_PER_WEEK - 1 do
        table.insert(out, { wday = (first + math.floor(i * 7 / SESSIONS_PER_WEEK)) % 7,
                            hour = 19 + (lsId + i) % 3, min = (lsId % 2) * 30 })
    end
    return out
end

-- The next n nights not yet dealt with: { { at, plan, oneOff } }, soonest first.
function endgame.sessions(lsId, now, n)
    local done = GetServerVariable(lsVar(lsId, 'SESS_DONE'))
    local list = {}
    local oneAt = GetServerVariable(lsVar(lsId, 'SESS_AT'))
    if oneAt > done and oneAt + SESSION_WINDOW_SEC > now then
        table.insert(list, { at = oneAt, plan = GetServerVariable(lsVar(lsId, 'SESS_PLAN')), oneOff = true })
    end

    local t = os.date('*t', now)
    for d = 0, 14 do
        for i, slot in ipairs(slotsOf(lsId)) do
            local at = os.time({ year = t.year, month = t.month, day = t.day + d, hour = slot.hour, min = slot.min, sec = 0 })
            if (os.date('*t', at).wday - 1) == slot.wday and at > done and at + SESSION_WINDOW_SEC > now and
               math.abs(at - oneAt) > 3 * 3600 then -- (a one-off near a regular night stands in for it)
                local week = math.floor(at / (7 * 86400))
                local plan = PLAN_ROTATION[(week * SESSIONS_PER_WEEK + i - 1) % #PLAN_ROTATION + 1]
                -- Its plan, once chosen from what it can run (publishFeasibility).
                if GetServerVariable(lsVar(lsId, 'NPLAN_AT')) == at then
                    plan = GetServerVariable(lsVar(lsId, 'NPLAN'))
                end
                table.insert(list, { at = at, plan = plan, rot = (week * SESSIONS_PER_WEEK + i - 1) % #PLAN_ROTATION + 1 })
            end
        end
    end
    -- The NM hunts in between.
    local nights = {}
    for _, x in ipairs(list) do
        table.insert(nights, x.at)
    end
    if oneAt > 0 then
        table.insert(nights, oneAt)
    end
    local offset = (lsId % 4) * 3600 + (lsId % 2) * 1800
    local base   = os.time({ year = t.year, month = t.month, day = t.day, hour = 0, min = 0, sec = 0 }) + offset
    for k = 0, math.floor(2 * 86400 / NM_HUNT_EVERY_SEC) do
        local at = base + k * NM_HUNT_EVERY_SEC
        if at > done and at + SESSION_WINDOW_SEC > now then
            local clear = true
            for _, nightAt in ipairs(nights) do
                if math.abs(at - nightAt) < NM_HUNT_CLEAR_SEC then
                    clear = false
                    break
                end
            end
            if clear then
                table.insert(list, { at = at, plan = endgame.PLANS.NM, hunt = true })
            end
        end
    end

    table.sort(list, function(a, b) return a.at < b.at end)
    while #list > n do
        table.remove(list)
    end
    return list
end

local posted = {} -- lsId -> what's posted (written only when it changes)

local function postSessions(lsId, now)
    local list = endgame.sessions(lsId, now, 2)
    local key  = ''
    for _, x in ipairs(list) do
        key = key .. x.at .. ':' .. x.plan .. ';'
    end
    if posted[lsId] ~= key then
        posted[lsId] = key
        for i = 1, 2 do
            SetServerVariable(lsVar(lsId, 'SESS' .. i .. '_AT'), list[i] and list[i].at or 0)
            SetServerVariable(lsVar(lsId, 'SESS' .. i .. '_PLAN'), list[i] and list[i].plan or 0)
        end
    end
    return list
end

local function sessionDone(lsId, at)
    SetServerVariable(lsVar(lsId, 'SESS_DONE'), math.max(at, GetServerVariable(lsVar(lsId, 'SESS_DONE'))))
    posted[lsId] = nil
end

-- Called to an event (its start time), as main / sub.
-- A Paladin's gear re-planned on being called or let off: shield first for
-- an endgame fight (worldbots_gear.lua shieldFirst).
local function replanPaladin(charId)
    local bot = GetPlayerByID(charId)
    if bot and bot:getMainJob() == xi.job.PLD and SetBotShieldFirst and xi.worldbots.replanGear then
        pcall(xi.worldbots.replanGear, charId)
    end
end

function endgame.call(charId, at, main, sub)
    SetServerVariable('WB_LSC_' .. charId, at)
    SetServerVariable('WB_LSCJ_' .. charId, (main or 0) + 32 * (sub or 0))
    replanPaladin(charId)
end

local STALE_CALL_SEC = 6 * 3600

function endgame.callOf(charId)
    local at = GetServerVariable('WB_LSC_' .. charId)
    if at == 0 then
        return nil
    end

    -- Long past its start: an event lost to a map restart (endgame.active is
    -- memory, the call is a server var) - not a call any more.
    if GetSystemTime() > at + STALE_CALL_SEC then
        endgame.release(charId)
        return nil
    end

    local job = GetServerVariable('WB_LSCJ_' .. charId)
    return { at = at, main = job % 32, sub = math.floor(job / 32) }
end

function endgame.release(charId)
    SetServerVariable('WB_LSC_' .. charId, 0)
    SetServerVariable('WB_LSCJ_' .. charId, 0)
    replanPaladin(charId)
end

-----------------------------------
-- Allies
-----------------------------------

local function allyKey(a, b)
    return string.format('WB_LSALLY_%d_%d', math.min(a, b), math.max(a, b))
end

-- Are these two linkshells allies? Their leaders get on (mutual affinity
-- ALLY_AFFINITY+) and they aren't declared rivals - judged with both leaders
-- online, remembered for when they aren't.
function endgame.allies(a, b)
    if a == b or a == 0 or b == 0 then
        return false
    end

    local la, lb = xi.worldbots.linkshell.endgameInfo(a), xi.worldbots.linkshell.endgameInfo(b)
    if la == nil or lb == nil then
        return false
    end

    local key = allyKey(a, b)
    if GetPlayerByID(la.leader) and GetPlayerByID(lb.leader) and xi.worldbots.relations then
        local rivals = xi.worldbots.linkshell.rivals(la.leader, lb.leader)
        local ally = not rivals and xi.worldbots.relations.mutual(la.leader, lb.leader) >= ALLY_AFFINITY
        local was = GetServerVariable(key) == 1
        if ally ~= was then
            SetServerVariable(key, ally and 1 or 0)
            local leader = GetPlayerByID(la.leader)
            if leader and xi.worldbots.log then
                xi.worldbots.log.event(leader, xi.worldbots.log.NOTABLE, 'linkshell', ally and 'ls_alliance' or 'ls_alliance_ended',
                    ally and string.format('%s and %s agreed to run endgame together', la.name, lb.name) or
                             string.format('%s and %s no longer run endgame together', la.name, lb.name),
                    { ls = a, other = b })
            end
        end

        return ally
    end

    return GetServerVariable(key) == 1
end

-- The linkshells allied with this one.
function endgame.alliesOf(lsId)
    local out = {}
    local last = GetServerVariable('WB_LS_NEXT') - 1
    for other = 1, last do
        if other ~= lsId and xi.worldbots.linkshell.endgameInfo(other) and endgame.allies(lsId, other) then
            table.insert(out, other)
        end
    end

    return out
end

-----------------------------------
-- Upkeep (from worldbots.lua's zone tick, every MANAGE_SEC)
-----------------------------------

-- Who runs the linkshell right now: its leader if online, else its most
-- ambitious officer online (GrandCompass's 21:00 night sat idle with King
-- Arthro ready and fourteen who could go, because Raubahn was offline). nil:
-- neither is on.
function endgame.actingLeader(lsId, info)
    info = info or xi.worldbots.linkshell.endgameInfo(lsId)
    if info == nil then
        return nil
    end
    local leader = GetPlayerByID(info.leader)
    if leader then
        return leader
    end
    local best, bestAmbition = nil, -1
    for _, charId in ipairs(info.members) do
        local member = GetPlayerByID(charId)
        if member and xi.worldbots.linkshell.rank(charId, xi.worldbots.linkshell.ENDGAME) == 'officer' then
            local ambition = xi.worldbots.relations and xi.worldbots.relations.trait(member, 'competitive') or 0
            if ambition > bestAmbition then
                best, bestAmbition = member, ambition
            end
        end
    end
    return best
end

-- The leader (online) marks HNM members: any main at HNM_LEVEL. A member no
-- longer qualifying (a main de-levelled - it happens) loses the mark.
local function markHnms(lsId, now)
    local info = xi.worldbots.linkshell.endgameInfo(lsId)
    if info == nil then
        return
    end

    local leader = endgame.actingLeader(lsId, info) -- (an officer stands in)
    for _, charId in ipairs(info.members) do
        if GetPlayerByID(charId) then
            local hnm  = endgame.mainLevel(charId) >= HNM_LEVEL
            local was  = endgame.isHnm(charId)
            if hnm ~= was and (leader or not hnm) then
                SetServerVariable('WB_LSH_' .. charId, hnm and 1 or 0)
                local member = GetPlayerByID(charId)
                if hnm and member and xi.worldbots.log then
                    xi.worldbots.log.event(member, xi.worldbots.log.MILESTONE, 'linkshell', 'ls_hnm',
                        string.format('%s marked %s as HNM - ready for %s endgame', leader and leader:getName() or 'The leader',
                            member:getName(), info.name),
                        { ls = lsId, leader = info.leader })
                end
            end
        end
    end
end

-----------------------------------
-- Step 3: the leader's decisions - what to do, who goes as what, calling them
--
-- Every DECIDE_SEC an online leader with nothing planned looks at who it can
-- field (its linkshell's and its allies' online members with a main at
-- ENDGAME_LEVEL+, HNM first, then by standing) and picks an activity:
--   tier 1 - an endgame NM (endgame.NMS) the most of them want a drop from
--   tier 3 - a KSNM (Kindred's Seal orb battlefields, 6 people)
-- (Dynamis - tier 2 - is step 6.) It builds the team by the activity's rules
-- (at least one healer; a KSNM also a tank), gives each member one of their
-- mains and a sub for the role, and calls them: they leave whatever party
-- they're in and go and change jobs (worldbots_jobs.lua desiredJobs reads the
-- call). After PREP_SEC - or as soon as everyone's on the job - it starts:
--   NM   - the team made one party under its leader, who camps the NM
--          (worldbots_nm.lua campChosen: the party follows it there)
--   KSNM - a battlefield run (worldbots_bcnm.lua start): orb, travel, fight
-- and ends when the camp or the run does (or after EVENT_MAX_SEC).
-----------------------------------
local TICK_SEC       = 20
local RAISE_CHECK_SEC = 5 * 60    -- a member with a Sky NM's pop items: looked for this often
local raiseAt        = {}
local DYNAMIS_SEC    = 3600
endgame.dynaMembers = endgame.dynaMembers or {} -- charId -> { key, zone, untilAt }: in a Dynamis run
local DECIDE_SEC     = 15 * 60
local PREP_SEC       = 20 * 60     -- (time to get to a Mog House and change): start then with whoever's ready...
local PREP_MAX_SEC   = 45 * 60     -- ...or wait this long at most for the rest
local PREP_LONG_SEC  = 90 * 60     -- ...or, while enough of them are still on their way, this long
local DEADLINE_STEP_SEC = 5 * 60
local NUDGE_SEC      = 60          -- a called member not on its way to change: re-plan at most this often
local EVENT_MAX_SEC  = 2 * 3600
local NM_COOLDOWN    = 3 * 3600
local NM_DUE_SEC     = 45 * 60      -- an NM down for longer than this isn't worth calling a team for
local KSNM_COOLDOWN  = 2 * 3600
local DYNA_COOLDOWN  = 8 * 3600     -- a linkshell runs Dynamis at most this often
local DYNA_MIN       = 3
local DYNA_MAX       = 18
local DYNA_CITIES    = { 'sandoria', 'bastok', 'windurst', 'jeuno' } -- first pass: the city Dynamis
local DYNA_GRACE_SEC = 180          -- past its hour: over, whoever's still inside goes home
local REST_SEC       = 15 * 60      -- after an event that ran: this long before the next is called
local WIPE_REST_SEC  = 45 * 60      -- ...and this long after a wipe (Guivre was called the minute Simurgh ended)
local WIPE_SEC       = 30           -- under 2 of the team alive in the zone this long: wiped
local HNM_HEAL_POINTS = 3           -- an HNM wants more healing than HEAL_POINTS (a lone DNC died three times to Simurgh)
local SAFE_WAIT_YALMS = 45          -- waiting for the start with the NM up: this far off it
local CLOSE_YALMS     = 70          -- ...stopping once this close (TICK_SEC apart, they cover ~25 yalms)

local MELEE  = { 'WAR', 'MNK', 'THF', 'PLD', 'DRK', 'BST', 'RNG', 'SAM', 'NIN', 'DRG', 'BLU', 'COR', 'PUP', 'DNC', 'RUN' }
local MAGES  = { 'WHM', 'BLM', 'RDM', 'BRD', 'SMN', 'SCH', 'GEO' }

-- Endgame NMs (tier 1): where, and what they're camped for - which jobs want
-- it. Tune freely; zone / mob are xi.zone and the zone's IDs.lua mob names.
-- (Drops are the notable ones; many of these NMs' drops are set by script.)
endgame.NMS =
{
    { key = 'king_arthro', name = 'King Arthro', zone = 'JUGNER_FOREST',        mob = 'KING_ARTHRO', drops = { 'Velocious Belt', 'Magic Cuisses' },                 wants = MELEE, size = { 3, 6 },
      phRange = { -10, -1 }, minLevel = 60 }, -- popped by killing the ten Knight Crabs (ids just before it)
    { key = 'roc',         name = 'Roc',         zone = 'SAUROMUGUE_CHAMPAIGN', mob = 'ROC',         drops = { 'Dryad Staff', 'Crimson Blade' },                    wants = nil,   size = { 6, 6 }, hnm = true, minLevel = 70, gear = 55 },
    { key = 'serket',      name = 'Serket',      zone = 'GARLAIGE_CITADEL',     mob = 'SERKET',      drops = { 'Serket Ring', 'Triple Dagger', 'Serket Shield' },   wants = nil,   size = { 6, 6 }, hnm = true, minLevel = 70, gear = 55 },
    { key = 'guivre',      name = 'Guivre',      zone = 'KUFTAL_TUNNEL',        mob = 'GUIVRE',      drops = {}, --[[ (Zahak's Mail / Black Tathlum aren't in its loot here) ]] wants = MELEE, size = { 6, 6 }, hnm = true, minLevel = 75, gear = 62 },
    { key = 'charybdis',   name = 'Charybdis',   zone = 'SEA_SERPENT_GROTTO',   mob = 'CHARYBDIS',   drops = { 'Joyeuse' },                                                     wants = nil,   size = { 3, 6 }, minLevel = 70, tank = true }, -- (3-6 at 70+ manage it - not an HNM; a tank all the same: its barrage of hits)
    { key = 'simurgh',     name = 'Simurgh',     zone = 'ROLANBERRY_FIELDS',    mob = 'SIMURGH',     drops = { 'Arcana Breaker', 'Trotter Boots' },                                                     wants = nil,   size = { 6, 6 }, hnm = true, minLevel = 70, gear = 55 },
    -- The big three: an alliance of 18 at 75 in good gear (listed with their
    -- timers; not run until events take alliances). hq: the HQ form that can
    -- pop in its place.
    { key = 'adamantoise', name = 'Adamantoise', zone = 'VALLEY_OF_SORROWS',    mob = 'ADAMANTOISE', hq = 'ASPIDOCHELONE', drops = { 'Sipar', 'Heavy Cuirass' },                            wants = nil,   size = { 12, 18 }, hnm = true, alliance = true, minLevel = 75, gear = 62 },
    { key = 'behemoth',    name = 'Behemoth',    zone = 'BEHEMOTHS_DOMINION',   mob = 'BEHEMOTH',    hq = 'KING_BEHEMOTH', drops = { 'Defending Ring', 'Pixie Earring' }, --[[ (King Behemoth's) ]]                            wants = nil,   size = { 12, 18 }, hnm = true, alliance = true, minLevel = 75, gear = 62,
      -- (Kick Out: its tail, on anyone behind it - the tank in front, everyone
      -- else on its flanks; Wild Horn / Shock Wave: cones on its target, the tank)
      -- (King Behemoth's Meteor: an area round its target - who it's aimed at
      -- walks out of the group while it's cast)
      -- (Meteor - King Behemoth: 25 yalms round its target, every 40s, and it
      -- nearly always targets the main tank: the ranged damage dealers stand
      -- behind it clear of that (tankBlast), whoever else it's aimed at gets
      -- out (dodgeCast), the rest soak it - topped up for it (soak) - and the
      -- tight hate thresholds hold all fight (cautious))
      -- Stop-and-go: the tank holds it still, the whole group on its back
      -- (rearGroup); for Meteor, whoever it's aimed at - tank too - runs out
      -- the front, clear of everyone, and comes back (dodgeTank).
      frontTank = true, flanks = true, frontAngle = 0, dodgeCast = true, dodgeTank = true, rearGroup = true, tankBlast = 25, soak = true, cautious = true },
    { key = 'fafnir',      name = 'Fafnir',      zone = 'DRAGONS_AERY',         mob = 'FAFNIR',      hq = 'NIDHOGG',       drops = { 'Ridill', 'Balmung', 'Hrotti', 'Aegishjalmr', 'Andvaranauts' },                            wants = nil,   size = { 12, 18 }, hnm = true, alliance = true, minLevel = 75, gear = 62,
      frontTank = true, flanks = true, frontAngle = 55 },
      -- (no_turn: a target anywhere but its front half draws Spike Flail,
      -- which hits everyone behind it. Dragon Breath is a cone: full damage
      -- on its facing line - 1596 - down to a fifth from 45 degrees off: the
      -- tank holds it from its front foot, 55 degrees round.)
    -- Only up in earth weather (dust/sand storms): with its window open it
    -- waits on the weather (weather = the element it needs).
    { key = 'king_vinegarroon', name = 'King Vinegarroon', zone = 'WESTERN_ALTEPA_DESERT', mob = 'KING_VINEGARROON', drops = { "Ace's Helm" }, wants = nil, size = { 6, 6 }, hnm = true, minLevel = 75, gear = 62,
      weather = xi.element.EARTH },

    -- The Sky (asked for 2026-11-25: "run it alongside sky pops and the NM
    -- hierarchy"): a hierarchy. The gem and stone NMs (feeders) drop the pop
    -- items for the four Gods; the Gods' seals pop Kirin.
    --   pops   xi.item keys traded at its ??? - taken at the start from
    --          whichever members of the team hold them (endgame.popAtLaunch);
    --          the ??? is the zone's npc key qm, else the one whose script
    --          pops it (npcUtil.popFromQM - GetBotForcedPops)
    --   gives  the pop item it drops; feeds: the God (or Kirin) it's for -
    --          members after that God's drops are keen on its feeders too,
    --          until the linkshell holds what it gives (keenFor)
    --   fetch  a pop item the team picks up first, from a ??? (Curtana: one
    --          in Ve'Lugannon Palace that moves every 2-3 hours)
    --   chain  more of it come up as each dies (the Ollas: Pequena, Media,
    --          Grande - the stone is Grande's): the event goes on to the last
    --   phIds  offsets of the mobs whose deaths can bring it up (Steam
    --          Cleaner: a tenth of the Detectors in eight rooms); popVar its
    --          cool-down (a server variable: the time it can next come)
    { key = 'byakko', name = 'Byakko', zone = 'RUAUN_GARDENS', mob = 'BYAKKO', sky = true, hnm = true,
      pops = { 'GEM_OF_THE_WEST', 'AUTUMNSTONE' }, gives = 'SEAL_OF_BYAKKO', feeds = 'kirin',
      drops = { "Byakko's Haidate", "Byakko's Axe" }, wants = nil, size = { 6, 6 }, minLevel = 75, gear = 62 },
    { key = 'genbu', name = 'Genbu', zone = 'RUAUN_GARDENS', mob = 'GENBU', sky = true, hnm = true,
      pops = { 'GEM_OF_THE_NORTH', 'WINTERSTONE' }, gives = 'SEAL_OF_GENBU', feeds = 'kirin',
      drops = { "Genbu's Shield", "Genbu's Kabuto" }, wants = nil, size = { 6, 6 }, minLevel = 75, gear = 62 },
    { key = 'seiryu', name = 'Seiryu', zone = 'RUAUN_GARDENS', mob = 'SEIRYU', sky = true, hnm = true,
      pops = { 'GEM_OF_THE_EAST', 'SPRINGSTONE' }, gives = 'SEAL_OF_SEIRYU', feeds = 'kirin',
      drops = { "Seiryu's Sword", "Seiryu's Kote" }, wants = nil, size = { 6, 6 }, minLevel = 75, gear = 62 },
    { key = 'suzaku', name = 'Suzaku', zone = 'RUAUN_GARDENS', mob = 'SUZAKU', sky = true, hnm = true,
      pops = { 'GEM_OF_THE_SOUTH', 'SUMMERSTONE' }, gives = 'SEAL_OF_SUZAKU', feeds = 'kirin',
      drops = { "Suzaku's Sune-Ate", "Suzaku's Scythe" }, wants = nil, size = { 6, 6 }, minLevel = 75, gear = 62 },
    -- (An alliance of 18, like the big three: listed, not run yet.)
    { key = 'kirin', name = 'Kirin', zone = 'THE_SHRINE_OF_RUAVITAU', mob = 'KIRIN', qm = 'KIRIN_QM', sky = true, hnm = true, alliance = true,
      pops = { 'SEAL_OF_GENBU', 'SEAL_OF_SEIRYU', 'SEAL_OF_BYAKKO', 'SEAL_OF_SUZAKU' },
      drops = { "Kirin's Pole", "Kirin's Osode" }, wants = nil, size = { 18, 18 }, minLevel = 75, gear = 62,
      -- (its Gods, called every 3-5 minutes: mob ids Kirin +1..+4 - worldbots_strategy.lua's add phase)
      adds = { 1, 2, 3, 4 },
      -- (they die with it - dieWithOwner: an off-tank keeps each one busy away
      -- from the group, everyone else stays on Kirin; killing them cost more
      -- deaths than Kirin did)
      addMode = 'hybrid',
      -- (casters and healers at its rear sides, not its back with the melee:
      -- when a melee takes hate it turns round and Heat Breath swept the whole
      -- back row - 2026-11-27)
      casterSides = 105,
      -- (every swing feeds its TP - Kirin breathed over and over with a dozen
      -- on it: a few at a time, in turns, and breathers for the healers' MP)
      -- (TP burn, 2026-11-26: its regain makes its moves come whatever the
      -- melee do - every damage dealer on it, no calms; a breather only when
      -- the healers' MP is really low)
      -- (a zerg, 2026-11-27: "the party are very quick to get it down to
      -- 30-40 but lose steam very quickly... the melee should just be able to
      -- full engage" - no hate thresholds, back-offs or breathers; the tanks
      -- keep hate with everything they have, every recast)
      zerg = true, noCalm = true,
      -- (hate held by a tank or nobody swings: every jump off the tank, the
      -- melee step back till it has it again - as at King Behemoth; the
      -- breather from the healers at 45 pct MP; Barfira against Heat Breath)
      -- (its spells: Stone V, Stonega IV, Quake, Rasp, Sleepga - Barstonra and
      -- Barsleepra, as linkshells did; Heat Breath is capped at 500)
      barElement = 'EARTH', barStatus = 'SLEEP' },
    -- The feeders.
    { key = 'despot', name = 'Despot', zone = 'RUAUN_GARDENS', mob = 'DESPOT', sky = true, tank = true, -- (popped from its placeholders)
      gives = 'GEM_OF_THE_WEST', feeds = 'byakko', drops = { 'Scarecrow Scythe' }, wants = nil, size = { 6, 6 }, minLevel = 75, gear = 55 },
    { key = 'ullikummi', name = 'Ullikummi', zone = 'THE_SHRINE_OF_RUAVITAU', mob = 'ULLIKUMMI', sky = true, tank = true,
      pops = { 'CHUNK_OF_DIORITE' }, gives = 'AUTUMNSTONE', feeds = 'byakko', drops = { 'Ulfhedinn Axe' }, wants = nil, size = { 6, 6 }, minLevel = 75, gear = 55 },
    { key = 'zipacna', name = 'Zipacna', zone = 'VELUGANNON_PALACE', mob = 'ZIPACNA', sky = true, tank = true,
      gives = 'GEM_OF_THE_NORTH', feeds = 'genbu', drops = { 'Ushikirimaru' }, wants = nil, size = { 6, 6 }, minLevel = 75, gear = 55 },
    { key = 'olla', name = 'the Ollas', zone = 'THE_SHRINE_OF_RUAVITAU', mob = 'OLLAS_OFFSET', qm = 'OLLAS_QM', chain = 2, sky = true, tank = true,
      pops = { 'FLASK_OF_ROMAEVE_SPRING_WATER' }, gives = 'WINTERSTONE', feeds = 'genbu', drops = { 'Skofnung' }, wants = nil, size = { 4, 6 }, minLevel = 75, gear = 55 },
    { key = 'steam_cleaner', name = 'Steam Cleaner', zone = 'VELUGANNON_PALACE', mob = 'STEAM_CLEANER', sky = true, tank = true,
      phIds = { -26, -24, -22, -20, -18, -16, -14, -12 }, popVar = '[POP]SteamCleaner',
      gives = 'GEM_OF_THE_EAST', feeds = 'seiryu', drops = { 'Indra Katars' }, wants = nil, size = { 6, 6 }, minLevel = 75, gear = 55 },
    { key = 'mother_globe', name = 'Mother Globe', zone = 'THE_SHRINE_OF_RUAVITAU', mob = 'MOTHER_GLOBE', sky = true, tank = true,
      gives = 'SPRINGSTONE', feeds = 'seiryu', drops = { 'Shiranui' }, wants = nil, size = { 6, 6 }, minLevel = 75, gear = 55 },
    { key = 'brigandish_blade', name = 'Brigandish Blade', zone = 'VELUGANNON_PALACE', mob = 'BRIGANDISH_BLADE', sky = true, tank = true,
      pops = { 'CURTANA' }, fetch = { item = 'CURTANA', npc = 'QM1' },
      gives = 'GEM_OF_THE_SOUTH', feeds = 'suzaku', drops = {}, wants = nil, size = { 6, 6 }, minLevel = 75, gear = 55 },
    { key = 'faust', name = 'Faust', zone = 'THE_SHRINE_OF_RUAVITAU', mob = 'FAUST', mobId = 17506370, sky = true, tank = true, -- (not in the zone's IDs.lua)
      gives = 'SUMMERSTONE', feeds = 'suzaku', drops = { 'Tonbo-Giri' }, wants = nil, size = { 6, 6 }, minLevel = 75, gear = 55 },
}

-- Whether an NM's weather is on in its zone now (true for one that needs none).
local function weatherOn(def)
    if def.weather == nil then
        return true
    end
    local ok, on = pcall(function()
        local zone = GetZone(xi.zone[def.zone])
        return zone ~= nil and xi.data.element.getWeatherElement(zone:getWeather()) == def.weather
    end)
    return ok and on
end

-- What an NM takes (the website's NM board reads these codes - linkshells.py):
-- minLevel: every member's level on the job it brings; gear: its gear level
-- on that job (endgame.gearLevel: the average level of what it wears - a
-- level 75 in level 50 gear is a level 50 in a fight). Guivre (84) takes a
-- full party of 75s in decent gear.
endgame.FEAS = { OK = 0, BUSY = 1, ALLIANCE = 2, LEVELS = 3, GEAR = 4, TEAM = 5, NOT_DUE = 6, UNREACHABLE = 7, GIL = 8, POPS = 9 }

-- Gear level: the average required level of what it wears in the slots that
-- count (weapon, armour, accessories - an empty slot counts 0), kept per job
-- as it plays each one ('[WB]GearLvl<job>'; 0 = never seen on it).
local GEAR_SLOTS = { 0, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 }

function endgame.noteGear(bot)
    local sum = 0
    for _, slot in ipairs(GEAR_SLOTS) do
        local item = bot:getEquippedItem(slot)
        local ok, lvl = pcall(function() return item and item:getReqLvl() or 0 end)
        sum = sum + (ok and lvl or 0)
    end
    local level = math.floor(sum / #GEAR_SLOTS + 0.5)
    local var   = '[WB]GearLvl' .. bot:getMainJob()
    if bot:getCharVar(var) ~= level then
        bot:setCharVar(var, level)
    end
    return level
end

function endgame.gearLevel(bot, job)
    return bot:getCharVar('[WB]GearLvl' .. job)
end

-- HNMs (hnm = true) go with a full party and more healing (HNM_HEAL_POINTS):
-- four at level 69-74 with one Dancer were wiped by Simurgh in six minutes.

-- An event's NM entry as it is now (an event called before a reload holds the old one).
local function nmDef(ev)
    for _, def in ipairs(endgame.NMS) do
        if def.key == ev.key then
            return def
        end
    end
    return ev.def
end

local HEALER_JOBS = { WHM = true, SCH = true, RDM = true }
local TANK_JOBS   = { PLD = true, NIN = true, RUN = true }
-- The sub asked for, by role (worldbots_jobs.lua subForNeed); else its usual.
local NEED_BY_ROLE = { tank = 'shadows', healer = 'mp', support = 'refresh', damage = 'doubleattack' }

endgame.active   = endgame.active or {}   -- lsId -> the event in hand
endgame.cooldown = endgame.cooldown or {} -- lsId -> { key -> until }
endgame.decideAt = endgame.decideAt or {} -- lsId -> next decision time
endgame.shortLoggedAt = endgame.shortLoggedAt or {} -- lsId -> when it may next say it's short of a tank / healer
local nextTickAt = 0

local function jobAbbr(job)
    for name, id in pairs(xi.job) do
        if id == job then
            return name
        end
    end

    return tostring(job)
end

-- An item's id from its name: xi.item, else item_basic (most endgame gear -
-- Ace's Helm, Balmung, Triple Dagger... - has no xi.item entry). Cached.
local itemIds = {}
-- The loot council judges an abjuration as the armour it's traded into
-- (xi.abjurations: abjuration, item, item -1, NQ reward, HQ reward).
local function registerAbjurations()
    if SetLootItemProxy == nil or xi.abjurations == nil then
        return
    end
    local list = xi.abjurations
    for i = 1, #list - 4, 5 do
        if list[i] and list[i + 3] then
            SetLootItemProxy(list[i], list[i + 3], list[i + 4] or 0)
        end
    end
end
pcall(registerAbjurations)

-- abjuration -> its armour (NQ, HQ), for the council's own ranking
local abjurationOf
local function abjurations()
    if abjurationOf == nil then
        abjurationOf = {}
        local list = xi.abjurations or {}
        for i = 1, #list - 4, 5 do
            if list[i] and list[i + 3] then
                abjurationOf[list[i]] = { list[i + 3], list[i + 4] }
            end
        end
    end
    return abjurationOf
end

-- A melee weapon in endgame loot: how well it suits the job - the drop goes
-- to whoever does most with it, not whoever it's the biggest step up for (a
-- Ranger's dagger is poor, so Ridill looked a big gain, but it fights with
-- its bow; a Samurai is a Great Katana job). Three parts, multiplied:
--   reliance - how much of the job's damage is melee in an endgame fight
--   type     - the weapon type is one the job mains (1), fights with too
--              (0.85 - a Warrior's sword for /NIN dual wield), or not (0.5)
--   rank     - its skill rank in that type (the skill cap at 75 against the
--              best job's, cubed so A+ and E are far apart)
-- Gear that isn't a melee weapon: 1 (its gear score decides).
local MELEE_RELIANCE =
{
    WAR = 1.0, MNK = 1.0, SAM = 1.0, DRK = 1.0, DRG = 1.0,
    THF = 0.9, NIN = 0.9, BLU = 0.85, DNC = 0.85, PUP = 0.8,
    PLD = 0.8, BST = 0.75, RUN = 0.8,
    RDM = 0.5, BRD = 0.35, COR = 0.35, RNG = 0.3,
    WHM = 0.2, BLM = 0.15, SMN = 0.15, SCH = 0.2, GEO = 0.2,
}
-- skill ids: 1 H2H, 2 dagger, 3 sword, 4 great sword, 5 axe, 6 great axe,
-- 7 scythe, 8 polearm, 9 katana, 10 great katana, 11 club, 12 staff
local MAINS =
{
    WAR = { 6, 5 },  MNK = { 1 },     THF = { 2 },     PLD = { 3 },
    DRK = { 7, 4 },  BST = { 5 },     SAM = { 10 },    NIN = { 9 },
    DRG = { 8 },     BLU = { 3 },     DNC = { 2 },     PUP = { 1 },
    RUN = { 4 },     RDM = { 3 },     BRD = { 2 },     COR = { 3, 2 },
    RNG = { 2, 5 },  WHM = { 11 },    BLM = { 12 },    SMN = { 12 },
    SCH = { 12 },    GEO = { 11 },
}
local ALSO =
{
    WAR = { 3, 4, 8, 7, 5 }, THF = { 3 },     PLD = { 11 },    DRK = { 3, 5, 6 },
    BST = { 7 },     SAM = { 8 },     NIN = { 2, 3 },  BLU = { 11 },
    RUN = { 3 },     RDM = { 2 },     COR = {},        WHM = { 12 },
    BLM = { 11 },    SCH = { 11 },    GEO = { 12 },
}
local function listed(t, abbr, skill)
    for _, s in ipairs(t[abbr] or {}) do
        if s == skill then
            return true
        end
    end
    return false
end
local bestCap = {}
local function rankFactor(bot, abbr, skill)
    local job = xi.job[abbr]
    if not job or not bot.getMaxSkillLevel then
        return 1
    end
    if bestCap[skill] == nil then
        local best = 0
        for _, j in pairs(xi.job) do
            if type(j) == 'number' and j > 0 then
                best = math.max(best, bot:getMaxSkillLevel(75, j, skill) or 0)
            end
        end
        bestCap[skill] = best
    end
    if (bestCap[skill] or 0) <= 0 then
        return 1
    end
    local r = (bot:getMaxSkillLevel(75, job, skill) or 0) / bestCap[skill]
    return r * r * r
end
local function meleeFit(itemId, abbr, bot)
    local item  = GetItemByID(itemId)
    local skill = item and item:getSkillType() or 0
    if skill < 1 or skill > 12 then
        return 1
    end
    local kind = listed(MAINS, abbr, skill) and 1 or (listed(ALSO, abbr, skill) and 0.85 or 0.5)
    return (MELEE_RELIANCE[abbr] or 0.5) * kind * rankFactor(bot, abbr, skill)
end

-- Armour (and anything not a melee weapon): who gets most out of its stats.
-- Its stats sorted into what they're for, each in rough points; the job's
-- fit is the share of those points it has a use for, weighted by how much
-- it does (INT and Magic Attack Bonus: Black Mage, then Scholar, then Red
-- Mage; MND and Cure potency: White Mage, then Red Mage, then Scholar).
local STAT_USE =
{   -- mod = { what for, points per unit }
    STR = { 'melee', 1 },   DEX = { 'melee', 1 },  ATT = { 'melee', 1 },  ACC = { 'melee', 1 },
    HASTE_GEAR = { 'melee', 0.04 },               -- (in 1/100 percent: 1% = 4 points)
    DOUBLE_ATTACK = { 'melee', 3 }, TRIPLE_ATTACK = { 'melee', 4 }, CRITHITRATE = { 'melee', 2 },
    STORETP = { 'melee', 1 }, SUBTLE_BLOW = { 'melee', 0.5 },
    -- (DEF and HP are on nearly every piece - light, so they don't make a
    -- weapon skill piece like Hecatomb read as tank gear)
    VIT = { 'tank', 1 },    HP = { 'tank', 0.05 }, HPP = { 'tank', 1 },   DEF = { 'tank', 0.1 },
    ENMITY = { 'tank', 1.5 }, EVA = { 'tank', 0.5 },
    DMG = { 'tank', -0.03 }, DMGPHYS = { 'tank', -0.03 }, DMGMAGIC = { 'tank', -0.025 }, DMGBREATH = { 'tank', -0.02 },
    INT = { 'nuke', 1 },    MATT = { 'nuke', 1.5 }, MACC = { 'nuke', 1 }, MAGIC_DAMAGE = { 'nuke', 0.5 }, ELEM = { 'nuke', 1 },
    ENFEEBLE = { 'nuke', 0.6 },
    MND = { 'heal', 1 },    CURE_POTENCY = { 'heal', 3 },
    MP = { 'mana', 0.15 },  MPP = { 'mana', 1 },   REFRESH = { 'mana', 10 }, CONSERVE_MP = { 'mana', 1 },
    FASTCAST = { 'mana', 2 }, CONVHPTOMP = { 'mana', 0.1 }, MPHEAL = { 'mana', 1 },
    AGI = { 'ranged', 1 },  RATT = { 'ranged', 1 }, RACC = { 'ranged', 1 },
    CHR = { 'song', 1 },
}
local STAT_FIT =
{   -- job = { melee, tank, nuke, heal, mana, ranged, song }
    WAR = { melee = 1.0, tank = 0.3 },             MNK = { melee = 1.0, tank = 0.3 },
    SAM = { melee = 1.0, tank = 0.2 },             DRG = { melee = 1.0, tank = 0.2 },
    DRK = { melee = 1.0, tank = 0.2, nuke = 0.3, mana = 0.2 },
    THF = { melee = 0.9, tank = 0.2, ranged = 0.3 }, DNC = { melee = 0.9, tank = 0.2, song = 0.4 },
    BST = { melee = 0.85, tank = 0.3, song = 0.4 }, PUP = { melee = 0.85, tank = 0.3 },
    BLU = { melee = 0.8, nuke = 0.5, mana = 0.5, heal = 0.3 },
    NIN = { melee = 0.85, tank = 0.85, nuke = 0.4 },
    PLD = { tank = 1.0, melee = 0.7, heal = 0.4, mana = 0.4 }, -- (its weapon skills: Savage Blade...)
    RUN = { tank = 1.0, melee = 0.6, mana = 0.3 },
    RNG = { ranged = 1.0, melee = 0.3 },           COR = { ranged = 0.8, melee = 0.6, song = 0.3 },
    BLM = { nuke = 1.0, mana = 1.0, heal = 0.1 },
    SCH = { nuke = 0.9, heal = 0.8, mana = 1.0 },
    RDM = { nuke = 0.85, heal = 0.85, mana = 1.0, melee = 0.3 },
    WHM = { heal = 1.0, mana = 1.0, nuke = 0.1 },
    SMN = { mana = 1.0, nuke = 0.3, heal = 0.2 },
    GEO = { nuke = 0.6, mana = 1.0, heal = 0.3 },
    BRD = { song = 1.0, mana = 0.6, heal = 0.4 },
}
local statFitCache = {}
local function statPoints(itemId)
    if statFitCache[itemId] == nil then
        local pts, item = {}, GetItemByID(itemId)
        if item then
            for name, use in pairs(STAT_USE) do
                local mod = xi.mod[name]
                local v   = mod and item:getMod(mod) or 0
                -- (each stat's own good counted - a penalty doesn't hide what
                -- it's for: Hecatomb Cap's Haste -9% read as no melee piece)
                if v * use[2] > 0 then
                    pts[use[1]] = (pts[use[1]] or 0) + v * use[2]
                end
            end
        end
        statFitCache[itemId] = pts
    end
    return statFitCache[itemId]
end
local function statFit(itemId, abbr)
    local total, fits = 0, 0
    local w = STAT_FIT[abbr] or {}
    for use, p in pairs(statPoints(itemId)) do
        if p > 0 then
            total = total + p
            fits  = fits + p * (w[use] or 0)
        end
    end
    if total <= 0 then
        return 1 -- (nothing to go on: its gear score decides)
    end
    return fits / total
end

-- How well itemId (an abjuration: its armour) suits a job: a melee weapon by
-- meleeFit, anything else by its stats.
local function jobFit(itemId, abbr, bot)
    local item  = GetItemByID(itemId)
    local skill = item and item:getSkillType() or 0
    if skill >= 1 and skill <= 12 then
        return meleeFit(itemId, abbr, bot)
    end
    return statFit(itemId, abbr)
end

local itemIdOf -- (endgame.itemIdOf, below)
function endgame.itemIdOf(name)
    return itemIdOf(name)
end
itemIdOf = function(name)
    if itemIds[name] == nil then
        local key = (name:gsub("'", ''):gsub('[^%w]+', '_'))
        local id = xi.item[string.upper(key)]
        if id == nil and GetItemIDByName then
            local ok, found = pcall(GetItemIDByName, string.lower(key))
            -- (0 = none; 0xFFFF - n + 1 = n matches: not one item)
            if ok and found and found > 0 and found < 0xFF00 then
                id = found
            end
        end
        itemIds[name] = id or false
    end
    return itemIds[name] or nil
end

local function mobIdOf(nmDef)
    if nmDef.mobId then
        return nmDef.mobId
    end
    local ok, id = pcall(function()
        return zones[xi.zone[nmDef.zone]].mob[nmDef.mob]
    end)
    return ok and id or nil
end

-- Called, and the event not started yet: other plans (a party, a battlefield,
-- an NM of its own) stand aside.
-- In an event that's under way (its party isn't an ordinary one: no level
-- sync, no break-up over levels - worldbots_party.lua).
-- Its sponsor said its campaign comes first ("ignore endgame recruitment",
-- WB_S_NOEG on the bot - website sponsor controls): while the campaign is on,
-- no linkshell leader calls it (Fallen was taken off Simurgh... the other way
-- round, too: this keeps a leader from taking it off its campaign).
function endgame.protected(bot)
    return bot ~= nil and bot:getCharVar('WB_S_NOEG') == 1 and
        xi.worldbots.campaign ~= nil and xi.worldbots.campaign.get(bot) ~= nil
end

-- The event this bot is called to or on, and its linkshell (nil if none) -
-- for the watch page's "what it's doing".
function endgame.eventOf(charId)
    for lsId, ev in pairs(endgame.active) do
        if ev.members[charId] then
            return ev, lsId
        end
    end

    return nil
end

-- (Called or under way: the party filling up while they gather is the
-- event's too - no level sync, no break-up over levels, worldbots_party.lua.)
function endgame.inEvent(charId)
    for _, ev in pairs(endgame.active) do
        if ev.members[charId] then
            return true
        end
    end

    return false
end

function endgame.busy(charId)
    for _, ev in pairs(endgame.active) do
        if ev.phase == 'called' and ev.members[charId] then
            return true
        end
    end

    return false
end

local function logLs(lsId, event, message, data, level)
    local info = xi.worldbots.linkshell.endgameInfo(lsId)
    local voice = info and (GetPlayerByID(info.leader) or nil)
    if voice == nil and info then
        for _, id in ipairs(info.members) do
            voice = GetPlayerByID(id)
            if voice then
                break
            end
        end
    end

    if voice and xi.worldbots.log then
        data = data or {}
        data.ls = lsId
        xi.worldbots.log.event(voice, level or xi.worldbots.log.NOTABLE, 'endgame', event, message, data)
    end
end

-- Outsiders (2026-11-26: "happy for outsiders to be included to make up
-- numbers"): online bots in no endgame linkshell, on their own (no party,
-- not hired, no battlefield, no call), that the shell can ask along when its
-- own and its allies' members can't fill a team - a tank, a healer, the
-- numbers. Picked after every member (buildTeam takes candidates in order).
-- Cached a minute.
local GUEST_CACHE_SEC = 60
local guestCache = { at = 0, ids = {} }
local function guestIds(now)
    if now >= guestCache.at + GUEST_CACHE_SEC then
        guestCache.at, guestCache.ids = now, {}
        for _, b in ipairs(GetBotList and GetBotList() or {}) do
            local bot = b.spawned and GetPlayerByID(b.charId)
            if bot and bot:getMainLvl() >= 50 and bot:getPartySize() <= 1 and xi.worldbots.linkshell.endgameOf(b.charId) == 0 and
               not (xi.worldbots.testers and xi.worldbots.testers.is(b.charId)) then
                table.insert(guestCache.ids, b.charId)
            end
        end
    end
    return guestCache.ids
end

-- Who the leader can field: online members (its own and its allies') with a
-- main at `level`+, not on another run, not hired, not called elsewhere -
-- then outsiders to make up the numbers (guest = true). Each with their
-- mains at that level, best first. Members: HNM first, then standing.
local function candidates(lsId, level, now)
    local out, seen = {}, {}
    local shells = { lsId }
    for _, other in ipairs(endgame.alliesOf(lsId)) do
        table.insert(shells, other)
    end
    table.insert(shells, 0) -- (0: the outsiders)

    for _, sid in ipairs(shells) do
        local info = sid ~= 0 and xi.worldbots.linkshell.endgameInfo(sid)
        for _, charId in ipairs(sid == 0 and guestIds(now) or (info and info.members) or {}) do
            local bot   = GetPlayerByID(charId)
            local state = bot and IsBotCharacter(charId) and xi.worldbots.internal.getState(charId, now)
            if
                state and not seen[charId] and not bot:isDead() and
                not (xi.worldbots.bcnm and xi.worldbots.bcnm.busy(charId)) and
                not (xi.worldbots.hire and xi.worldbots.hire.isHired(state)) and
                not endgame.protected(bot) and
                endgame.callOf(charId) == nil
            then
                seen[charId] = true
                local info2 = GetBotJobInfo(charId)
                local options = {}
                for _, job in ipairs(xi.worldbots.jobs.mains(bot, charId, state)) do
                    local lvl = info2 and info2.levels[job] or 0
                    if lvl >= level then
                        table.insert(options, { job = job, level = lvl, role = xi.worldbots.jobs.roleOf(job), abbr = jobAbbr(job) })
                    end
                end

                if #options > 0 and (sid ~= 0 or bot:getPartySize() <= 1) then
                    table.sort(options, function(a, b) return a.level > b.level end)
                    table.insert(out, { charId = charId, ls = sid, guest = sid == 0 or nil, hnm = sid ~= 0 and endgame.isHnm(charId),
                                        standing = sid ~= 0 and endgame.standing(charId, now) or -math.huge, options = options, bot = bot })
                end
            end
        end
    end

    table.sort(out, function(a, b)
        if (a.guest ~= nil) ~= (b.guest ~= nil) then
            return a.guest == nil -- every member before any outsider
        end
        if a.hnm ~= b.hnm then
            return a.hnm
        end
        if a.ls ~= b.ls then
            return a.ls == lsId -- its own members before its allies'
        end
        return a.standing > b.standing
    end)
    return out
end

-- Healing a team has: a mage healer 2 (enough alone), a Dancer 1, a member
-- subbing a healing job 1. Teams need HEAL_POINTS.
local HEAL_POINTS = 2
local DYNA_HEALERS = 2 -- Dynamis: healers on the team (and ready to go in), at least
local HEAL_SUBS   = { 'DNC', 'WHM', 'RDM', 'SCH' }

local function healValue(m)
    if m.role == 'healer' then
        return HEALER_JOBS[m.abbr] and 2 or 1
    end
    return m.heals and 1 or 0
end

local function healPoints(members)
    local n = 0
    for _, m in pairs(members) do
        n = n + healValue(m)
    end
    return n
end

-- A healing sub levelled enough to count for main (nil = none).
local function healingSub(charId, main)
    local mainLevel = (GetBotJobInfo(charId) or { levels = {} }).levels[main] or 0
    local minLevel  = math.max(1, math.floor(mainLevel / 2 * 0.75))
    local best, bestLevel = nil, minLevel - 1
    for _, name in ipairs(HEAL_SUBS) do
        local id = xi.job[name]
        local lv = id and id ~= main and xi.worldbots.jobs.subLevel(charId, id) or 0
        if lv > bestLevel then
            best, bestLevel = id, lv
        end
    end
    return best
end

-- How many an NM of this level takes from this team: its smallest size for
-- one at their level, one more for every MEMBERS_PER_LEVELS levels it is above
-- their average, up to its largest (a full party). Guivre (84) to a team
-- averaging 71: 3 + 13/4 -> 6.
local MEMBERS_PER_LEVELS = 4

function endgame.membersFor(nmLevel, team, def)
    local sum = 0
    for _, m in ipairs(team) do
        sum = sum + (m.level or 0)
    end
    local avg = #team > 0 and sum / #team or 0
    local gap = math.max(0, nmLevel - avg)
    return math.min(def.size[2], def.size[1] + math.ceil(gap / MEMBERS_PER_LEVELS))
end

-- The team: { { charId, main, sub, role, ls } } by spec, or nil + why.
-- spec: { min, max, healers, tanks, wants = { [abbr] = true } | nil, benefits = fn(cand, opt) }
local function buildTeam(cands, spec)
    local team, used = {}, {}

    -- Each comes with a sub that suits its role and is levelled enough to
    -- count (worldbots_jobs.lua levelledSub). A Dancer heals on TP: no MP
    -- sub for it - its usual (/WAR). healSub: the backup healer's sub.
    local function take(c, opt, role, healSub)
        used[c.charId] = true
        local need = NEED_BY_ROLE[role] or 'damage'
        if role == 'healer' and opt.abbr == 'DNC' then
            need = nil
        end
        local sub = healSub or xi.worldbots.jobs.levelledSub(c.charId, opt.job, need)
        table.insert(team, { charId = c.charId, main = opt.job, sub = sub, role = role, ls = c.ls, abbr = opt.abbr, level = opt.level,
                             heals = healSub ~= nil or nil })
    end

    local function fill(n, test, role)
        for _ = 1, n do
            local got = false
            for _, c in ipairs(cands) do
                if not used[c.charId] and #team < spec.max then
                    for _, opt in ipairs(c.options) do
                        if test(c, opt) then
                            take(c, opt, role or opt.role)
                            got = true
                            break
                        end
                    end
                end
                if got then
                    break
                end
            end
            if not got then
                return false
            end
        end
        return true
    end

    if not fill(spec.tanks or 0, function(_, opt) return TANK_JOBS[opt.abbr] end, 'tank') then
        return nil, 'no tank'
    end
    -- A mage healer first; with none, a Dancer main (it waltzes the party -
    -- worldbots_dancer.lua) - unless it must be a mage (spec.mageHealer: HNMs).
    if
        not fill(spec.healers or 0, function(_, opt) return HEALER_JOBS[opt.abbr] end, 'healer') and
        (spec.mageHealer or not fill(spec.healers or 0, function(_, opt) return opt.abbr == 'DNC' end, 'healer'))
    then
        return nil, 'no healer'
    end

    -- One Dancer can't keep a team up alone: a second source of healing - a
    -- second Dancer, or a damage dealer subbing one that heals (MNK/DNC).
    -- A mage healer is enough by itself.
    if (spec.healers or 0) > 0 and spec.healPoints and healPoints(team) < spec.healPoints then
        local got = false
        for _, c in ipairs(cands) do
            if not used[c.charId] and #team < spec.max then
                for _, opt in ipairs(c.options) do
                    if opt.abbr == 'DNC' or HEALER_JOBS[opt.abbr] then
                        take(c, opt, 'healer')
                        got = true
                    elseif not TANK_JOBS[opt.abbr] then
                        local hs = healingSub(c.charId, opt.job)
                        if hs then
                            take(c, opt, opt.role or 'damage', hs)
                            got = true
                        end
                    end
                    if got then
                        break
                    end
                end
            end
            if got then
                break
            end
        end
        if not got then
            return nil, 'not enough healing (one Dancer alone)'
        end
    end

    -- Those it's for: a main that wants the drop (and doesn't have it yet).
    if spec.wants then
        fill(spec.max, function(c, opt) return spec.wants[opt.abbr] and (spec.benefits == nil or spec.benefits(c, opt)) end)
    end

    -- Then whoever's next in line, as their best main.
    fill(spec.max, function() return true end)

    if #team < spec.min then
        return nil, string.format('only %d of %d', #team, spec.min)
    end

    return team
end

local function wantsSet(list)
    if list == nil then
        return nil
    end

    local s = {}
    for _, abbr in ipairs(list) do
        s[abbr] = true
    end

    return s
end

-- A GM's job order for a drop (the website's loot priorities page, server
-- variables WB_LP_<item> = jobs listed, WB_LP_<item>_<job> = its place, 99
-- never): nil if there's no GM order for it; 0 if this job isn't listed
-- (after the listed ones); 99 if it never gets it; else its place.
local GM_NEVER = 99
function endgame.gmRank(itemId, jobId)
    if itemId == nil or jobId == nil or GetServerVariable('WB_LP_' .. itemId) <= 0 then
        return nil
    end
    return GetServerVariable('WB_LP_' .. itemId .. '_' .. jobId)
end

-- Its sponsor picked this drop for that boss (def nil - a drop ranked as it
-- falls, an abjuration: any boss's pick).
local function sponsorPicked(bot, def, itemId)
    if def ~= nil then
        return bot:getCharVar('WB_S_HNMWISH_' .. def.key) == itemId
    end
    for _, d in ipairs(endgame.NMS) do
        if bot:getCharVar('WB_S_HNMWISH_' .. d.key) == itemId then
            return true
        end
    end
    return false
end

-- The council's order for one drop among team ({ charId, abbr } each) - see
-- the loot priority at an event's start. had: counts to use instead of
-- [WB]HnmLoot (a simulation's running tally).
function endgame.rankDrop(def, team, itemId, wants, had, anyValue)
    local ranked = {}
    local armour = abjurations()[itemId]
    local judge  = armour and armour[1] or itemId
    for _, m in ipairs(team) do
        local bot = GetPlayerByID(m.charId)
        if bot and (wants == nil or wants[m.abbr]) and bot:getItemCount(itemId) == 0 and
           not (armour and (bot:hasItem(armour[1]) or (armour[2] and bot:hasItem(armour[2]))))
        then
            local value = math.max(EvaluateBotGearItem(m.charId, judge) or 0, GetBotWeaponScore(m.charId, judge) or 0)
            local gm    = endgame.gmRank(itemId, xi.job[m.abbr])
            if gm ~= GM_NEVER and (value > 0 or anyValue or (gm or 0) > 0) then
                table.insert(ranked, { charId = m.charId, name = bot:getName(), abbr = m.abbr,
                    gm = (gm == nil or gm == 0) and 50 or gm,
                    had = (had and had[m.charId]) or bot:getCharVar('[WB]HnmLoot'),
                    wish = sponsorPicked(bot, def, itemId),
                    fit = jobFit(judge, m.abbr, bot),
                    value = value })
            end
        end
    end
    table.sort(ranked, function(x, y)
        if x.had ~= y.had then
            return x.had < y.had
        end
        if x.wish ~= y.wish then
            return x.wish
        end
        -- A GM's job order for it, where set (listed jobs first, in order)
        if x.gm ~= y.gm then
            return x.gm < y.gm
        end
        -- (who suits it best; the step up it'd be only between equals)
        if math.abs(x.fit - y.fit) > 0.02 then
            return x.fit > y.fit
        end
        return x.value > y.value
    end)
    return ranked
end

-- The engine's call (botcombat LootCouncilWinner) for a drop nobody was
-- first in line for - an abjuration, a second copy, gear off the general
-- drop table: candidates (charids) can all wear it and haven't got it.
-- The same order as the claims: fewest had, whose job gets most from it,
-- then the gain. Returns a charid (nil: the engine's own pick).
function endgame.councilPick(itemId, judgeId, candidates)
    local abbrOf = {}
    for k, v in pairs(xi.job) do
        if type(v) == 'number' then
            abbrOf[v] = k
        end
    end
    local team = {}
    for _, id in ipairs(candidates or {}) do
        local bot = GetPlayerByID(id)
        if bot then
            table.insert(team, { charId = id, abbr = abbrOf[bot:getMainJob()] or '?' })
        end
    end
    local ranked = endgame.rankDrop(nil, team, itemId, nil, nil, true)
    return ranked[1] and ranked[1].charId or nil
end

-- A dry run of the loot council (no fight, nothing given): the claims the
-- leader would make at the start for team (charids), then the drops handed
-- out in order as the engine does (botcombat LootCouncilWinner) - a claim is
-- used once; unclaimed gear and abjurations (judged as their armour) go to
-- whoever can wear it with the fewest items had, then the most it adds;
-- anything else to the leader. Returns lines to print.
function endgame.simulateLoot(key, ids, extra)
    local def
    for _, d in ipairs(endgame.NMS) do
        if d.key == key then
            def = d
        end
    end
    if not def then
        return { 'no such boss: ' .. tostring(key) }
    end
    local abbrOf = {}
    for k, v in pairs(xi.job) do
        if type(v) == 'number' then
            abbrOf[v] = k
        end
    end
    local team, had, names = {}, {}, {}
    for _, id in ipairs(ids) do
        local bot = GetPlayerByID(id)
        if bot then
            local abbr = abbrOf[bot:getMainJob()] or '?'
            table.insert(team, { charId = id, abbr = abbr })
            had[id]   = bot:getCharVar('[WB]HnmLoot')
            names[id] = bot:getName() .. '(' .. abbr .. ')'
        end
    end
    if #team == 0 then
        return { 'nobody online to simulate with' }
    end
    local proxyOf = {}
    local list = xi.abjurations or {}
    for i = 1, #list - 4, 5 do
        if list[i] and list[i + 3] then
            proxyOf[list[i]] = list[i + 3]
        end
    end

    local lines, claims, claimed = {}, {}, {}
    local wants = wantsSet(def.wants)
    table.insert(lines, string.format('%s loot council, %d members - claims at the start:', def.name, #team))
    local drops = {}
    for _, name in ipairs(def.drops or {}) do
        local itemId = itemIdOf(name)
        if itemId then
            table.insert(drops, itemId)
            local ranked = endgame.rankDrop(def, team, itemId, wants, had)
            local order, first = {}, nil
            for i, r in ipairs(ranked) do
                if i <= 5 then
                    table.insert(order, string.format('%s had %d%s fit %.2f val %.0f%s', names[r.charId], r.had,
                        r.gm < 50 and (' GM#' .. r.gm) or '', r.fit, r.value, r.wish and ' WISH' or ''))
                end
                if first == nil and not claimed[r.charId] then
                    first = r
                end
            end
            if first then
                claimed[first.charId] = true
                claims[itemId] = first.charId
            end
            table.insert(lines, string.format('  %s -> %s   [%s]', name, first and names[first.charId] or 'nobody (leader keeps)', table.concat(order, '; ')))
        end
    end
    for _, x in ipairs(extra or {}) do
        table.insert(drops, x)
    end

    table.insert(lines, 'As it drops:')
    local leaderId = team[1].charId
    local given    = {} -- charId -> { itemId = true }: what this run handed out (a Rare one only once each)
    for _, itemId in ipairs(drops) do
        local item  = GetItemByID(itemId)
        local label = item and item:getName() or tostring(itemId)
        local winner, why, counts
        if claims[itemId] then
            winner, why, counts = claims[itemId], 'first in line', true
            claims[itemId] = nil -- (used)
        else
            local judge = proxyOf[itemId] or itemId
            local rare  = item ~= nil and bit.band(item:getFlag(), 0x8000) ~= 0
            local cands = {}
            for _, m in ipairs(team) do
                local bot = GetPlayerByID(m.charId)
                local ok, wears = pcall(function() return bot:canEquipItem(judge) end)
                if ok and wears and not (rare and (bot:getItemCount(itemId) > 0 or (given[m.charId] or {})[itemId])) then
                    table.insert(cands, m)
                end
            end
            local ranked = endgame.rankDrop(nil, cands, itemId, nil, had, true)
            local best   = ranked[1]
            if best then
                local jitem = GetItemByID(judge)
                winner, counts = best.charId, true
                local alts = {}
                for n = 2, math.min(4, #ranked) do
                    table.insert(alts, string.format('%s had %d fit %.2f', names[ranked[n].charId], ranked[n].had, ranked[n].fit))
                end
                why = string.format('%s: had %d, fit %.2f, gain %.0f%s', jitem and jitem:getName() or tostring(judge), best.had, best.fit, best.value,
                    #alts > 0 and (' | next: ' .. table.concat(alts, '; ')) or '')
            else
                winner, why, counts = leaderId, 'nobody can wear it - leader keeps', false
            end
        end
        if counts then
            had[winner] = had[winner] + 1
        end
        given[winner] = given[winner] or {}
        given[winner][itemId] = true
        table.insert(lines, string.format('  %s -> %s (%s)', label, names[winner], why))
    end
    return lines
end

-- Doesn't have every drop of this NM yet (one it could use).
local function lacksDrops(bot, nmDef)
    local known = 0
    for _, name in ipairs(nmDef.drops) do
        local id = itemIdOf(name)
        if id then
            known = known + 1
            -- (one meant for its job, where a GM has set who it's for)
            local gm = endgame.gmRank(id, bot:getMainJob())
            if bot:getItemCount(id) == 0 and (gm == nil or (gm > 0 and gm < GM_NEVER)) then
                return true
            end
        end
    end

    return known == 0 -- (no drop it can check - not in the item list: worth a go)
end

local gatherZone -- (below)
local keepClear  -- (below)

local function onCooldown(lsId, key, now)
    return now < ((endgame.cooldown[lsId] or {})[key] or 0)
end

-- Another linkshell already on it (called or under way): one camp per NM -
-- two at Serket would only fight over the claim.
local function takenByOther(lsId, key)
    for otherId, ev in pairs(endgame.active) do
        if otherId ~= lsId and ev.key == key then
            return true
        end
    end

    return false
end

-- An NM brought up through its placeholders (King Arthro: all ten Knight
-- Crabs killed): how long until they're all there to kill - 0 if they are.
-- When King Arthro dies the crabs get a 21-24 hour timer: a team was called to
-- an empty shore at 22:15 with the crabs 1h34m off.
local function placeholdersDueIn(def, mobId)
    if not (def and def.phRange and mobId) then
        return nil
    end
    local worst = 0
    for off = def.phRange[1], def.phRange[2] do
        local ph = GetMobByID(mobId + off)
        if ph and not ph:isSpawned() then
            worst = math.max(worst, ph:getRespawnTime() or 0)
        end
    end
    return worst
end

local function setCooldown(lsId, key, untilAt)
    endgame.cooldown[lsId] = endgame.cooldown[lsId] or {}
    endgame.cooldown[lsId][key] = untilAt
end

-----------------------------------
-- The Sky: pop items and the hierarchy (see the Sky entries in endgame.NMS)
-----------------------------------

local function defOf(key)
    for _, def in ipairs(endgame.NMS) do
        if def.key == key then
            return def
        end
    end
    return nil
end
endgame.defOf = defOf

-- Who holds an item (xi.item key): the linkshell's and its allies' online members.
function endgame.holders(lsId, itemKey)
    local itemId, out = xi.item[itemKey], {}
    if itemId == nil then
        return out
    end
    local shells = { lsId }
    for _, other in ipairs(endgame.alliesOf(lsId)) do
        table.insert(shells, other)
    end
    for _, sid in ipairs(shells) do
        local info = xi.worldbots.linkshell.endgameInfo(sid)
        for _, charId in ipairs(info and info.members or {}) do
            local b = GetPlayerByID(charId)
            if b and b:getItemCount(itemId) > 0 then
                table.insert(out, charId)
            end
        end
    end
    return out
end

-- Its pop items: { [key] = holders }, and whether every one is held.
local function popsHeld(lsId, def)
    local by, all = {}, true
    for _, key in ipairs(def.pops or {}) do
        by[key] = endgame.holders(lsId, key)
        if #by[key] == 0 then
            all = false
        end
    end
    return by, all
end

-- The ??? a pop item is picked up from (def.fetch), if it's there now.
local function fetchNpc(def)
    local ok, npc = pcall(function()
        return GetNPCByID(zones[xi.zone[def.zone]].npc[def.fetch.npc])
    end)
    if ok and npc and npc:getStatus() == xi.status.NORMAL then
        return npc
    end
    return nil
end

-- The ??? that pops it: the zone's npc key def.qm, else the one whose script pops it.
local function popNpc(def, mobId)
    local zid = xi.zone[def.zone]
    if def.qm then
        local ok, npc = pcall(function() return GetNPCByID(zones[zid].npc[def.qm]) end)
        return ok and npc or nil
    end
    local ids = zones[zid]
    for _, pop in ipairs(GetBotForcedPops and GetBotForcedPops(zid) or {}) do
        for _, key in ipairs(pop.mobKeys) do
            if ids and ids.mob and ids.mob[key] == mobId then
                return GetNPCByID(pop.npcId)
            end
        end
    end
    return nil
end

local function itemLabel(itemId)
    local it = GetItemByID(itemId)
    return it and (string.gsub(it:getName(), '_', ' ')) or tostring(itemId)
end

-- Picks up the item at a fetch ??? (Curtana) as the ??? itself does: the
-- item to by, the ??? gone for 2-3 hours and back somewhere else.
local function pickUp(by, def, npc)
    local itemId = xi.item[def.fetch.item]
    by:addItem(itemId)
    local zid   = xi.zone[def.zone]
    local spots = zones[zid].positions and zones[zid].positions.curtana
    if spots and #spots > 0 then
        npc:setPos(unpack(spots[math.random(1, #spots)]))
    end
    npc:hideNPC(60 * 60 * math.random(2, 3))
end

-- A Sky NM's item to fetch for a mob (worldbots_nm.lua 'fetch'): { npc, x, y, z }
-- while its ??? is out, else nil.
function endgame.fetchFor(mobId)
    for _, def in ipairs(endgame.NMS) do
        if def.fetch and mobIdOf(def) == mobId then
            local npc = fetchNpc(def)
            return npc and { npcId = npc:getID(), x = npc:getXPos(), y = npc:getYPos(), z = npc:getZPos(), key = def.key } or nil
        end
    end
    return nil
end

-- Picked up by bot at the ??? (within reach): true if it got the item.
function endgame.fetchAt(bot, mobId)
    for _, def in ipairs(endgame.NMS) do
        if def.fetch and mobIdOf(def) == mobId then
            local npc = fetchNpc(def)
            if npc and bot:checkDistance(npc) <= 6 and bot:getFreeSlotsCount() > 0 then
                pickUp(bot, def, npc)
                xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'item', 'sky_fetched',
                    string.format('%s picked up the %s', bot:getName(), itemLabel(xi.item[def.fetch.item])), { item_id = xi.item[def.fetch.item] })
                return true
            end
        end
    end
    return false
end

-- Keen on a Sky NM: after its own drops, or - while the linkshell hasn't
-- enough of what it gives - after the drops of what it's for: a Monk after
-- Byakko's Haidate is keen on Despot and Ullikummi; anyone after Kirin's
-- drops is keen on all four Gods (asked for 2026-11-25: "all 4 need to be
-- killed and the pop items brought to kirin... ideally, multiple kirin sets
-- will be farmed before kirin is taken on" - KIRIN_SETS of each seal), and
-- through them on their feeders.
local KIRIN_SETS = 3
endgame.KIRIN_SETS = KIRIN_SETS

local function keenFor(bot, def, held)
    if #(def.drops or {}) > 0 and lacksDrops(bot, def) then
        return true
    end
    if def.feeds and not held then
        local up = defOf(def.feeds)
        if up and lacksDrops(bot, up) then
            return true
        end
        -- (a feeder: wanted for its God's sake when that God is wanted for Kirin's)
        local top = up and up.feeds and defOf(up.feeds)
        return top ~= nil and lacksDrops(bot, top)
    end
    return false
end

-- Does the linkshell hold enough of what this Sky NM gives? (A God's seal:
-- KIRIN_SETS of them; a gem or a stone: one - its God pops with it.)
local function givesHeld(lsId, def)
    if not def.gives then
        return false
    end
    return #endgame.holders(lsId, def.gives) >= (def.feeds == 'kirin' and KIRIN_SETS or 1)
end

-- The start of a Sky fight, the team gathered at it: the item to fetch
-- picked up first (Curtana), then its pop items taken from whoever holds
-- them and traded at its ??? - the NM up, claimed by the leader.
function endgame.popAtLaunch(ev, ids, now)
    local def = nmDef(ev) or ev.def
    local mob = GetMobByID(ev.mobId)
    if mob == nil then
        return false, 'no such NM'
    end
    if mob:isSpawned() then
        return true -- (up already: on with it)
    end

    local zid    = xi.zone[def.zone]
    local leader = GetPlayerByID(ids[1])
    if leader == nil or leader:getZoneID() ~= zid then
        return false, 'the team was not there to pop it'
    end

    local function present(id)
        local b = GetPlayerByID(id)
        return b and b:getZoneID() == zid and not b:isDead() and b or nil
    end

    if ev.fetch and def.fetch then
        local npc, by = fetchNpc(def), nil
        for _, id in ipairs(ids) do
            local b = present(id)
            if npc and b and b:checkDistance(npc) <= 15 and b:getFreeSlotsCount() > 0 then
                by = b
                break
            end
        end
        if by == nil then
            return false, 'the ' .. itemLabel(xi.item[def.fetch.item]) .. ' was gone'
        end
        pickUp(by, def, npc)
        logLs(ev.lsId, 'ls_fetched', string.format('%s picked up the %s', by:getName(), itemLabel(xi.item[def.fetch.item])),
            { charid = by:getID(), item_id = xi.item[def.fetch.item] })
    end

    local npc = popNpc(def, ev.mobId)
    if npc == nil then
        return false, 'its ??? was not found'
    end
    local take = {}
    for _, key in ipairs(def.pops) do
        local itemId, from = xi.item[key], nil
        for _, id in ipairs(ids) do
            local b = present(id)
            if b and b:getItemCount(itemId) > 0 then
                from = b
                break
            end
        end
        if from == nil then
            return false, 'nobody there had the ' .. itemLabel(itemId)
        end
        table.insert(take, { bot = from, itemId = itemId })
    end

    if not npcUtil.popFromQM(leader, npc, ev.mobId, { claim = true }) then
        return false, ev.label .. ' would not pop'
    end
    local names = {}
    for _, t in ipairs(take) do
        t.bot:delItem(t.itemId, 1)
        table.insert(names, itemLabel(t.itemId))
    end
    logLs(ev.lsId, 'ls_popped', string.format('%s traded the %s at the ??? - %s popped', leader:getName(), table.concat(names, ' and the '), ev.label),
        { key = def.key, charid = leader:getID() }, xi.worldbots.log.MILESTONE)
    return true
end

-- The leader's options, scored: { kind, key, score, team, def/entry, label }.
local function options(lsId, now, plan)
    local P = endgame.PLANS
    local function planWants(k) return plan == nil or plan == P.ANY or plan == k end
    local cands = candidates(lsId, endgame.ENDGAME_LEVEL, now)
    local out = {}
    local F = endgame.FEAS
    local feas = {} -- index in endgame.NMS -> { code, due = seconds (NOT_DUE) }
    if #cands < 3 then
        for i in ipairs(endgame.NMS) do
            feas[i] = { code = F.TEAM }
        end
        return out, #cands, feas
    end

    -- Tier 1: endgame NMs - worth more the more members want a drop.
    for i, def in ipairs(endgame.NMS) do
        local mobId = mobIdOf(def)
        feas[i] = { code = F.OK }
        -- Members up to it: the level it takes on the job they'd bring, and
        -- the gear for it (a job's gear level is known once it's played it).
        local fcands, lowLv, lowGear = {}, 0, 0
        local gated = def.sky and xi.worldbots.quests and xi.zone[def.zone]
        for _, c in ipairs(cands) do
            local opts = {}
            -- (the Sky: only members through Zilart's The Gate of the Gods - worldbots_quests.lua)
            local barred = gated and not xi.worldbots.quests.mayEnter(c.bot, gated)
            for _, o in ipairs(barred and {} or c.options) do
                if o.level < (def.minLevel or 0) then
                    lowLv = lowLv + 1
                elseif (def.gear or 0) > 0 and endgame.gearLevel(c.bot, o.job) < def.gear then
                    lowGear = lowGear + 1
                else
                    table.insert(opts, o)
                end
            end
            if #opts > 0 then
                local copy = {}
                for k, v in pairs(c) do
                    copy[k] = v
                end
                copy.options = opts
                table.insert(fcands, copy)
            end
        end

        -- Its pop items: held by the linkshell's members (or the one to
        -- fetch is there to pick up) - the holders first in line for the
        -- team, as they bring them.
        local popsBy, popsAll, fetching = nil, true, false
        if def.pops then
            popsBy, popsAll = popsHeld(lsId, def)
            if not popsAll and def.fetch and #def.pops == 1 and def.pops[1] == def.fetch.item and fetchNpc(def) then
                popsAll, fetching = true, true
            end
            if popsAll and not fetching then
                local isHolder, first, rest = {}, {}, {}
                for _, held in pairs(popsBy) do
                    for _, id in ipairs(held) do
                        isHolder[id] = true
                    end
                end
                for _, c in ipairs(fcands) do
                    table.insert(isHolder[c.charId] and first or rest, c)
                end
                for _, c in ipairs(rest) do
                    table.insert(first, c)
                end
                fcands = first
            end
        end
        local held = givesHeld(lsId, def)
        local function keen(bot)
            if def.sky then
                return keenFor(bot, def, held)
            end
            return lacksDrops(bot, def)
        end

        if mobId == nil then
            feas[i].code = F.UNREACHABLE
        -- (An alliance NM - an HNM, Kirin: held back until 2026-11-26, now
        -- run like the rest, its team as many as it takes - with allies'
        -- members and outsiders making up the numbers: candidates.)
        elseif onCooldown(lsId, def.key, now) or takenByOther(lsId, def.key) then
            feas[i].code = F.BUSY
        elseif #fcands < def.size[1] and (lowLv > 0 or lowGear > 0) then
            feas[i].code = lowGear > lowLv and F.GEAR or F.LEVELS
        elseif not popsAll then
            feas[i].code = F.POPS
        end
        if feas[i].code == F.OK then
            local wants = wantsSet(def.wants)
            local minSize = def.size[1]
            -- An HNM: a tank and a mage healer. The rest (King Arthro...): no
            -- tank needed unless it says so (def.tank - Charybdis: its barrage
            -- of hits wiped GrandCompass's tankless team), and a Dancer main will do as the
            -- healer (never a Dancer sub - that's extra healing in a pinch, not
            -- the healer). GrandCompass took King Arthro with a Dancer, a
            -- healing automaton and four melee - no deaths.
            -- (An alliance: a tank for every nine, a mage healer to each party of six.)
            local tanks   = (def.hnm or def.tank) and 1 or 0
            local healers = 1
            if def.alliance then
                tanks   = math.max(tanks, math.ceil(def.size[1] / 9))
                healers = math.ceil(def.size[1] / 6)
            end
            local team, why = buildTeam(fcands, {
                min = def.size[1], max = def.size[2], tanks = tanks, healers = healers, mageHealer = def.hnm or nil,
                healPoints = def.alliance and (healers * 2 + 1) or (def.hnm and HNM_HEAL_POINTS or HEAL_POINTS), wants = wants,
                benefits = function(c) return keen(c.bot) end,
            })
            if team == nil then
                feas[i].why = why
            end
            -- (Every pop item with someone on the team.)
            if team and popsBy and not fetching then
                local onTeam = {}
                for _, m in ipairs(team) do
                    onTeam[m.charId] = true
                end
                for _, holders in pairs(popsBy) do
                    local any = false
                    for _, id in ipairs(holders) do
                        any = any or onTeam[id] == true
                    end
                    if not any then
                        team, feas[i].code, feas[i].why = nil, F.TEAM, 'pop holder busy'
                        break
                    end
                end
            end
            -- One they can walk to (Charybdis's grotto is a boat ride away:
            -- the zone graph has no way there, so it's never picked) - and
            -- one that will be there for them: up and unclaimed, due back
            -- within the gathering and the camp, or one they bring up
            -- themselves (King Arthro's crabs, placeholders). Two teams sat
            -- at Serket's spawn for an hour with it 18 hours off.
            if team and GetBotNMTarget then
                local t = GetBotNMTarget(team[1].charId, mobId)
                if t == nil then
                    team, feas[i].code = nil, F.UNREACHABLE
                elseif t.spawned then
                    if t.claimed then
                        team, feas[i].code = nil, F.UNREACHABLE
                    end
                elseif def.phRange then
                    local due = placeholdersDueIn(def, mobId) or 0
                    if due > NM_DUE_SEC then
                        team, feas[i] = nil, { code = F.NOT_DUE, due = due } -- (its placeholders aren't back yet)
                    end
                elseif def.pops then
                    -- (popped at the start with its items: there when they are)
                elseif def.phIds then
                    local due = def.popVar and math.max(0, GetServerVariable(def.popVar) - now) or 0
                    if due > NM_DUE_SEC then
                        team, feas[i] = nil, { code = F.NOT_DUE, due = due } -- (its cool-down)
                    end
                elseif t.respawnSec and t.respawnSec >= 0 then
                    if t.respawnSec > NM_DUE_SEC then
                        team, feas[i] = nil, { code = F.NOT_DUE, due = t.respawnSec }
                    elseif not weatherOn(def) then
                        team, feas[i] = nil, { code = F.NOT_DUE } -- (its window's open, but not its weather)
                    end
                elseif not (def.phRange or t.lottery or (xi.worldbots.nm.placeholdersOf and #xi.worldbots.nm.placeholdersOf(mobId) > 0)) then
                    team, feas[i].code = nil, F.UNREACHABLE -- no telling when (a scripted pop it can't do)
                end

                -- No level check as such (endgame NMs are nearly all 80+ - the
                -- camp is told so, worldbots_nm.lua campChosen opts.endgame) -
                -- but the further above them it is, the more of them it takes.
                if team then
                    minSize = endgame.membersFor(t.maxLevel or 0, team, def)
                    if #team < minSize then
                        team, feas[i].code = nil, F.TEAM
                    end
                end
            elseif team == nil then
                feas[i].code = F.TEAM -- (not enough of them, or not enough healing)
            end
            if team and planWants(def.hnm and P.HNM or P.NM) then
                local keenCount = 0
                for _, m in ipairs(team) do
                    local c = GetPlayerByID(m.charId)
                    if c and (wants == nil or wants[m.abbr]) and keen(c) then
                        keenCount = keenCount + 1
                    end
                end
                if keenCount > 0 then
                    -- Its pop items in hand: a member raises it now (endgame.tick),
                    -- and it comes first on a night.
                    local raised = def.pops ~= nil and not fetching or nil
                    table.insert(out, { kind = endgame.EVENTS.NM, key = def.key, score = 10 * keenCount + #team + (raised and 40 or 0), team = team, def = def,
                        mobId = mobId, label = def.name, minSize = minSize, raised = raised, fetch = fetching or nil, popsBy = popsBy })
                end
            end
        end
    end

    -- Tier 3: a KSNM (6-person Kindred's Seal fights) - needs a tank and a healer.
    -- (Why not, for the board: feas.ksnm / feas.dynamis - FEAS codes, GIL short.)
    feas.ksnm = F.UNREACHABLE
    if xi.worldbots.bcnm then
        local fights = {}
        for _, entry in pairs(xi.worldbots.bcnm.catalogue()) do
            if entry.ks and entry.size <= 6 and not onCooldown(lsId, 'ksnm_' .. entry.id, now) then
                table.insert(fights, entry)
            end
        end

        feas.ksnm = #fights > 0 and F.OK or F.BUSY
        if #fights > 0 then
            local entry = fights[math.random(1, #fights)]
            local team = buildTeam(cands, { min = 4, max = entry.size, tanks = 1, healers = 1, healPoints = HEAL_POINTS })
            if team == nil then
                feas.ksnm = F.TEAM -- (a tank and a healer, and four in all)
            elseif planWants(P.KSNM) then
                table.insert(out, { kind = endgame.EVENTS.KSNM, key = 'ksnm_' .. entry.id, score = 25 + #team, team = team, entry = entry, label = xi.worldbots.bcnm.title(entry.id) })
            end
        end
    end

    -- Tier 2: Dynamis - any group of DYNA_MIN+, with DYNA_HEALERS sources
    -- of healing (a tank can wait: they pull one at a time; healing can't -
    -- GrandCompass went into Dynamis-Jeuno with one, a Red Mage, who died two
    -- minutes in); the hourglass is bought with gil they pool. Worth more
    -- with a relic waiting.
    feas.dynamis = onCooldown(lsId, 'dynamis', now) and F.BUSY or F.OK
    if not onCooldown(lsId, 'dynamis', now) then
        local team = buildTeam(cands, { min = DYNA_MIN, max = DYNA_MAX, healers = DYNA_HEALERS })
        feas.dynamis = team and F.OK or F.TEAM
        if team then
            local gil = endgame.bank(lsId).gil
            for _, m in ipairs(team) do
                local b = GetPlayerByID(m.charId)
                gil = gil + (b and b:getGil() or 0)
            end

            if gil < endgame.hourglassCost() then
                feas.dynamis = endgame.FEAS.GIL
            end
            if gil >= endgame.hourglassCost() and planWants(P.DYNAMIS) then
                local key = DYNA_CITIES[math.random(1, #DYNA_CITIES)]
                local relic = endgame.relicProject(lsId) ~= nil and 15 or 0
                table.insert(out, { kind = endgame.EVENTS.DYNAMIS, key = 'dynamis', score = 20 + #team + relic, team = team,
                    dyna = key, label = endgame.DYNAMIS[key].name })
            end
        end
    end

    table.sort(out, function(a, b) return a.score > b.score end)
    return out, #cands, feas
end

-- The NM board (the website): each NM's state for everyone -
-- WB_EGNM_<i>_ST: 1 up, 2 its HQ form up, 3 due at WB_EGNM_<i>_DUE, 4 its
-- placeholders are up (it can be brought up now), 5 no timer known - and, per
-- linkshell, what it could take on (WB_LS_<id>_EGF: a FEAS code per NM, 3
-- bits each in endgame.NMS order) and its next night's likely target
-- (WB_LS_<id>_SESS1_TGT: index + 1, 0 = none).
local boardAt, feasAt, boardSeen = 0, {}, {}

local function setIfChanged(name, value)
    if boardSeen[name] ~= value then
        boardSeen[name] = value
        SetServerVariable(name, value)
    end
end

local function publishBoard(now)
    if now < boardAt then
        return
    end
    boardAt = now + 60
    for i, def in ipairs(endgame.NMS) do
        local mobId = mobIdOf(def)
        local mob   = mobId and GetMobByID(mobId)
        local hqId  = def.hq and (function()
            local ok, id = pcall(function() return zones[xi.zone[def.zone]].mob[def.hq] end)
            return ok and id or nil
        end)()
        local hq    = hqId and GetMobByID(hqId)
        local st, due = 5, 0
        if mob and mob:isSpawned() then
            st = 1
        elseif hq and hq:isSpawned() then
            st = 2
        elseif def.phRange and mobId then
            local d = placeholdersDueIn(def, mobId) or 0
            st, due = d > 0 and 3 or 4, d > 0 and now + d or 0
        elseif def.pops then
            st = 7 -- (popped with its items)
        elseif mob then
            local r = mob:getRespawnTime() or 0
            if r > 0 then
                st, due = 3, now + r
            elseif def.weather and not weatherOn(def) then
                st = 6
            end
        end
        setIfChanged('WB_EGNM_' .. i .. '_ST', st)
        setIfChanged('WB_EGNM_' .. i .. '_DUE', due)
    end
end

local FEAS_PER_VAR = 7

local function publishFeasibility(lsId, now, night)
    if now < (feasAt[lsId] or 0) then
        return
    end
    feasAt[lsId] = now + 300
    local list, _, feas = options(lsId, now, endgame.PLANS.ANY)
    local F = endgame.FEAS
    -- (4 bits a code, 7 to a variable: EGF, EGF2, EGF3... Stored + 1: a
    -- server variable set to 0 is deleted, and 0 is "can".)
    for chunk = 1, math.ceil(#endgame.NMS / FEAS_PER_VAR) do
        local packed = 0
        for i = math.min(#endgame.NMS, chunk * FEAS_PER_VAR), (chunk - 1) * FEAS_PER_VAR + 1, -1 do
            packed = packed * 16 + ((feas and feas[i] and feas[i].code) or F.TEAM)
        end
        setIfChanged(lsVar(lsId, chunk == 1 and 'EGF' or ('EGF' .. chunk)), packed + 1)
    end
    setIfChanged(lsVar(lsId, 'EGKS'), (feas and feas.ksnm or F.TEAM) + 1)
    setIfChanged(lsVar(lsId, 'EGDYN'), (feas and feas.dynamis or F.TEAM) + 1)

    -- The next regular night's plan, from the day before: the rotation's if
    -- it can run that, else the next in the rotation it can (NM hunt, KSNM,
    -- Dynamis, HNM) - posted then, kept. Nothing it can run yet: decided
    -- later (and on the night it tries anything it can).
    if night and not night.oneOff and night.rot and night.at - now < 24 * 3600 and
       GetServerVariable(lsVar(lsId, 'NPLAN_AT')) ~= night.at and feas then
        local P = endgame.PLANS
        local nmCan, hnmCan = false, false
        for i, def in ipairs(endgame.NMS) do
            local f = feas[i]
            local ok = f and (f.code == F.OK or (f.code == F.NOT_DUE and f.due and now + f.due <= night.at + SESSION_WINDOW_SEC))
            if ok then
                if def.hnm then hnmCan = true else nmCan = true end
            end
        end
        local can = { [P.NM] = nmCan, [P.HNM] = hnmCan, [P.KSNM] = feas.ksnm == F.OK, [P.DYNAMIS] = feas.dynamis == F.OK }
        for step = 0, #PLAN_ROTATION do
            -- (Nothing it can run yet: the rotation's own - posted anyway; on
            -- the night it runs whatever it can then, or calls the night off.)
            local plan = step < #PLAN_ROTATION and PLAN_ROTATION[(night.rot - 1 + step) % #PLAN_ROTATION + 1] or night.plan
            if can[plan] or step == #PLAN_ROTATION then
                SetServerVariable(lsVar(lsId, 'NPLAN_AT'), night.at)
                SetServerVariable(lsVar(lsId, 'NPLAN'), plan)
                posted[lsId] = nil -- (re-posted with it)
                local info = xi.worldbots.linkshell.endgameInfo(lsId)
                if info then
                    logLs(lsId, 'ls_session_planned', string.format('%s posted %s for its endgame night (%s)%s', info.name,
                        endgame.PLAN_NAMES[plan] or '?', os.date('%a %H:%M', night.at),
                        can[plan] and '' or ' - short of the numbers for it so far'), { plan = plan, at = night.at, ready = can[plan] or false })
                end
                break
            end
        end
    end

    -- Its next night's likely NM: one it could take now (best first), else
    -- one due back before that night is out.
    local tgt = 0
    if night and (night.plan == endgame.PLANS.NM or night.plan == endgame.PLANS.HNM or night.plan == endgame.PLANS.ANY) then
        for _, o in ipairs(list or {}) do
            if o.kind == endgame.EVENTS.NM then
                for i, def in ipairs(endgame.NMS) do
                    if def.key == o.key then
                        tgt = i
                    end
                end
                break
            end
        end
        if tgt == 0 then
            for i, f in ipairs(feas or {}) do
                if f.code == endgame.FEAS.NOT_DUE and f.due and now + f.due <= night.at + SESSION_WINDOW_SEC then
                    tgt = i
                    break
                end
            end
        end
    end
    setIfChanged(lsVar(lsId, 'SESS1_TGT'), tgt)
end

-- Each online member's gear level on the job it's playing (every few minutes).
local gearAt = 0
local function noteGearAll(now)
    if now < gearAt then
        return
    end
    gearAt = now + 300
    local last = GetServerVariable('WB_LS_NEXT') - 1
    for id = 1, last do
        local info = xi.worldbots.linkshell.endgameInfo(id)
        for _, charId in ipairs(info and info.members or {}) do
            local bot = GetPlayerByID(charId)
            if bot and IsBotCharacter(charId) then
                pcall(endgame.noteGear, bot)
            end
        end
    end
end

-- Out of whatever party it's in (as a battlefield run does).
local function freeFromParty(charId, now)
    local bot = GetPlayerByID(charId)
    local party = xi.worldbots.party
    if bot == nil or party == nil then
        return
    end

    party.stopSeeking(charId)
    if xi.worldbots.bcnm and xi.worldbots.bcnm.release then
        xi.worldbots.bcnm.release(charId) -- (off a battlefield run it was gathering for)
    end
    local record = party.get(bot, charId, now)
    if record and record.leaderId == charId then
        party.leaderLeaves(record, now, 'for a linkshell event')
    else
        -- (Also an engine party with no record of it here, even a party of
        -- one left over - Viridescent sat in one and could never be invited.)
        LeaveBotParty(charId)
    end
end

local function callTeam(lsId, choice, now, at)
    at = math.max(at or 0, now + PREP_SEC / 2)
    local ev = { lsId = lsId, kind = choice.kind, key = choice.key, label = choice.label, at = at, phase = 'called',
                 deadline = now + PREP_MAX_SEC, calledAt = now,
                 members = {}, team = choice.team, def = choice.def, entry = choice.entry, mobId = choice.mobId, ally = 0,
                 dyna = choice.dyna, minSize = choice.minSize, fetch = choice.fetch, raised = choice.raised }
    local names = {}
    for _, m in ipairs(choice.team) do
        ev.members[m.charId] = m
        if m.ls ~= lsId and m.ls ~= 0 then -- (0: an outsider making up the numbers)
            ev.ally = m.ls
        end

        endgame.call(m.charId, at, m.main, m.sub)
        freeFromParty(m.charId, now)
        local state = xi.worldbots.internal.getState(m.charId, now)
        if state then
            state.goal, state.nextGoalCheckAt, state.jobsRetryAt = nil, nil, nil -- (re-plan now: off to change job)
            -- The one thing that replaces what it was doing outright (errands
            -- hand their goal back - worldbots.lua keepForErrand): the call.
            state.resumeGoal = nil
        end

        local bot = GetPlayerByID(m.charId)
        table.insert(names, string.format('%s (%s%s)', bot and bot:getName() or tostring(m.charId), m.abbr, m.ls == 0 and ', guest' or ''))
    end

    endgame.active[lsId] = ev
    endgame.schedule(lsId, choice.kind, at, choice.mobId or (choice.entry and choice.entry.id) or 0, ev.ally)

    local info = xi.worldbots.linkshell.endgameInfo(lsId)
    local ally = ev.ally ~= 0 and xi.worldbots.linkshell.endgameInfo(ev.ally)
    logLs(lsId, 'ls_event_called', string.format('%s called %s for %s%s: %s', info.name,
        #choice.team == 1 and 'one member' or (#choice.team .. ' members'), choice.label,
        ally and (' with ' .. ally.name) or '', table.concat(names, ', ')),
        { kind = choice.kind, key = choice.key, members = #choice.team, ally = ev.ally })
end

-- Off the event's goal: waiting at its gathering point, or camping its NM.
-- Darian, let off Simurgh after a death, kept his wait goal there and walked
-- back to it alone - and was killed again.
local function dropEventGoal(ev, charId)
    local state = xi.worldbots.internal.peekState(charId)
    local goal  = state and state.goal
    if goal == nil then
        return
    end
    -- Any wait ('stay') a member is on when the event ends: the event's own
    -- (its gathering zone), or any other - a Dynamis run has no gathering zone,
    -- and Zack, home from dying in Dynamis-Jeuno, waited out a stay in Lufaise
    -- Meadows for half an hour after the run had ended, his party of five
    -- standing round him. Everyone picks afresh.
    if goal.kind == 'stay' or
       (goal.kind == 'nm' and goal.nm and ev.mobId and goal.nm.mobId == ev.mobId) then
        state.goal, state.nextGoalCheckAt = nil, nil
    end
end

-- The fight's parse (worldbots_strategy.lua hookParse), as lines: each
-- member's damage, its share, physical / magic / ranged, on the adds, its
-- biggest hit - best first.
endgame.lastParse = endgame.lastParse or {}
function endgame.parseLines(parse, label)
    local lines = {}
    if parse == nil or next(parse.by) == nil then
        return { 'no parse' }
    end
    local rows, sum = {}, 0
    for _, r in pairs(parse.by) do
        table.insert(rows, r)
        sum = sum + r.total
    end
    table.sort(rows, function(a, b) return a.total > b.total end)
    local secs = math.max(1, (parse.endedAt or GetSystemTime()) - parse.startedAt)
    table.insert(lines, string.format('parse: %s - %d damage in %dm%02ds (%d per second)', label or '?', sum, math.floor(secs / 60), secs % 60,
        math.floor(sum / secs)))
    for _, r in ipairs(rows) do
        table.insert(lines, string.format('  %-11s %7d %5.1f pct  phys %6d magic %6d ranged %5d other %5d  adds %6d  hits %4d  best %5d', r.name,
            r.total, r.total * 100 / math.max(1, sum), r.phys, r.magic, r.ranged, r.other, r.onAdds, r.hits, r.biggest))
    end
    return lines
end

-- rest: how long before the linkshell calls another (default: none after
-- one called off, REST_SEC after one that ran).
local function endEvent(lsId, ev, outcome, now, rest)
    if ev and ev.parse then
        ev.parse.endedAt = now
        endgame.lastParse[lsId] = { parse = ev.parse, label = string.format('%s (%s)', ev.label or '?', outcome or '?') }
        for _, line in ipairs(endgame.parseLines(ev.parse, endgame.lastParse[lsId].label)) do
            print('[boss] ' .. line)
        end
    end
    -- A Dynamis run held the zone's respawns (endgame.dynaObjective): back on.
    for mobId in pairs(ev.heldRespawn or {}) do
        DisallowRespawn(mobId, false)
    end
    ev.heldRespawn = nil

    for charId in pairs(ev.members) do
        endgame.release(charId)
        dropEventGoal(ev, charId)
    end
    rest = rest or (ev.phase == 'running' and REST_SEC or 0)
    if rest > 0 then
        endgame.decideAt[lsId] = math.max(endgame.decideAt[lsId] or 0, now + rest)
    end

    for _, charId in ipairs(ev.claims or {}) do
        if SetBotLootClaim then
            SetBotLootClaim(charId, 0, 0)
        end
    end

    endgame.clearEvent(lsId)
    endgame.active[lsId] = nil
    setCooldown(lsId, ev.key, now + (ev.kind == endgame.EVENTS.NM and NM_COOLDOWN or
        ev.kind == endgame.EVENTS.DYNAMIS and DYNA_COOLDOWN or KSNM_COOLDOWN))

    if ev.kind == endgame.EVENTS.DYNAMIS and ev.phase == 'running' then
        local banked = endgame.bankCurrency(lsId, ev.inside or {})
        outcome = string.format('%s - %d currency into the bank', outcome, banked)
        endgame.relicProgress(lsId, now)
    end

    local info = xi.worldbots.linkshell.endgameInfo(lsId)
    if info then
        logLs(lsId, 'ls_event_ended', string.format('%s\'s %s ended: %s', info.name, ev.label, outcome),
            { kind = ev.kind, key = ev.key, outcome = outcome })
    end
end

-- Everyone online on the job they were given?
-- On the job it was given (and online, alive)?
local function isReady(charId, m)
    local bot = GetPlayerByID(charId)
    if bot == nil or bot:isDead() then
        return false
    end

    local info = GetBotJobInfo(charId)
    if info == nil or info.mainJob ~= m.main then
        return false
    end

    -- The sub it was given too, if it can have it (Viridescent was still on
    -- his way to change to /DNC when Simurgh started without him).
    return m.sub == nil or m.sub == 0 or info.subJob == m.sub or xi.worldbots.jobs.subLevel(charId, m.sub) == 0
end

-- A member of an event still to change to the job it was given (alive): it
-- picks its own goal - the trip to change - not the event's wait.
function endgame.needsJob(charId)
    for _, ev in pairs(endgame.active) do
        local m = ev.members[charId]
        if m then
            local bot = GetPlayerByID(charId)
            return bot ~= nil and not bot:isDead() and not isReady(charId, m)
        end
    end

    return false
end

-- On its job and at the gathering point: the NM's zone, on the NM's side of
-- it (King Arthro's shore is its own piece of Jugner). No gathering point
-- (Dynamis - they're taken in): on its job is enough.
local function isGathered(bot, charId, ev, zone)
    if zone == nil then
        return true
    end
    if bot:getZoneID() ~= zone then
        return false
    end
    if ev.spot and GetBotRouteToSpot then
        local r = GetBotRouteToSpot(zone, zone, ev.spot.x, ev.spot.y, ev.spot.z, charId)
        if r == nil and ev.force then
            return true -- (a test, taken there: in the zone is enough where no route is known)
        end
        return r ~= nil and r.here == true
    end
    return true
end

-- Where the team gathers before it starts: the NM's zone (ready to claim it
-- when it pops), the battlefield's. Dynamis: none - they're taken in.
gatherZone = function(ev)
    if ev.kind == endgame.EVENTS.NM and ev.def then
        return xi.zone[ev.def.zone]
    elseif ev.kind == endgame.EVENTS.KSNM and ev.entry then
        return ev.entry.zoneId
    end

    return nil
end

endgame.gatherZone = gatherZone

-- Is charId in leaderId's party (the engine's)?
function endgame.inPartyOf(charId, leaderId)
    for _, m in ipairs(GetBotParty(leaderId) or {}) do
        if m.charId == charId then
            return true
        end
    end
    return false
end

-- An NM team's party fills up as they gather: the organiser (the linkshell's
-- leader if it's on the team and there, else the first one there) forms it
-- at the gathering point, and everyone on its job within a zone of the
-- organiser is invited in - the party follows the organiser the rest of the
-- way (worldbots_party.lua: on the right side of the zone, too).
local INVITE_HOPS = 1

local function organise(ev, now, zone, gathered)
    if ev.kind ~= endgame.EVENTS.NM or zone == nil then
        return
    end

    local org = ev.organiser
    if org and not (ev.members[org] and GetPlayerByID(org) and isReady(org, ev.members[org])) then
        org = nil
    end
    if org == nil then
        local lsLeader = xi.worldbots.linkshell.endgameInfo(ev.lsId).leader
        for _, id in ipairs(gathered) do
            if id == lsLeader then
                org = id
            end
        end
        org = org or gathered[1]
    end
    ev.organiser = org
    if org == nil then
        return
    end

    local orgBot = GetPlayerByID(org)
    local engine = GetBotParty(org)
    -- In someone else's party: out of it first (it leads this one).
    if engine then
        for _, m in ipairs(engine) do
            if m.isLeader and m.charId ~= org then
                freeFromParty(org, now)
                engine = nil
                break
            end
        end
    end

    local orgZone = orgBot:getZoneID()
    local invited = {}
    for charId, m in pairs(ev.members) do
        local bot = charId ~= org and GetPlayerByID(charId)
        if bot and not bot:isDead() and isReady(charId, m) and not endgame.inPartyOf(charId, org) then
            local z = bot:getZoneID()
            local near = z == orgZone
            if not near then
                local route = GetBotRouteNextLine(z, orgZone, charId)
                near = route ~= nil and (route.hops or 99) <= INVITE_HOPS
            end
            if near then
                freeFromParty(charId, now)
                table.insert(invited, charId)
            end
        end
    end

    if #invited > 0 and FormBotParty(org, invited) > 0 then
        local ids = { org }
        for _, m in ipairs(GetBotParty(org) or {}) do
            if m.charId ~= org then
                table.insert(ids, m.charId)
            end
        end
        if xi.worldbots.party.refreshFromEngine then
            xi.worldbots.party.refreshFromEngine(ids, now)
        end
        for _, id in ipairs(invited) do
            local b = GetPlayerByID(id)
            if b and endgame.inPartyOf(id, org) then
                local st = xi.worldbots.internal.getState(id, now)
                if st then
                    st.goal = nil -- (the party's follow goal takes over)
                end
                logLs(ev.lsId, 'ls_event_invited', string.format("%s joined %s's party for %s", b:getName(), orgBot:getName(), ev.label), { charid = id })
            end
        end
    end
end

-- The NM is up and they're waiting for the start: hold off it. Coming within
-- CLOSE_YALMS, stop where it stands; within SAFE_WAIT_YALMS (or it wandered
-- near), back off to that far from it. (Darian waited on top of Simurgh alone
-- and was killed before the rest arrived.)
local function distance(a, b)
    local dx, dz = a.x - b.x, a.z - b.z
    return math.sqrt(dx * dx + dz * dz)
end

keepClear = function(ev, bot, state, m)
    if ev.kind ~= endgame.EVENTS.NM or ev.mobId == nil or ev.spawnAtLaunch then
        return
    end
    local mob = GetMobByID(ev.mobId)
    if mob == nil or not mob:isSpawned() or mob:isDead() or mob:getZoneID() ~= bot:getZoneID() then
        if m.holdSpot then
            m.holdSpot = nil -- (gone: wait at its spawn again)
            if state.goal and state.goal.kind == 'stay' and ev.spot then
                state.goal.spot, state.goal.settled = ev.spot, false
            end
        end
        return
    end

    local mobPos = { x = mob:getXPos(), y = mob:getYPos(), z = mob:getZPos() }
    local here   = { x = bot:getXPos(), y = bot:getYPos(), z = bot:getZPos() }
    local dist   = distance(here, mobPos)
    local spot   = nil
    if dist < SAFE_WAIT_YALMS then
        local k = dist > 0.5 and (SAFE_WAIT_YALMS + 10) / dist or 0
        spot = k > 0 and { x = mobPos.x + (here.x - mobPos.x) * k, y = here.y, z = mobPos.z + (here.z - mobPos.z) * k } or nil
        if spot and GetBotRouteToSpot then
            local r = GetBotRouteToSpot(bot:getZoneID(), bot:getZoneID(), spot.x, spot.y, spot.z, bot:getID())
            if r == nil or r.here ~= true then
                spot = nil
            end
        end
        spot = spot or (m.holdSpot and distance(m.holdSpot, mobPos) >= SAFE_WAIT_YALMS and m.holdSpot) or nil
    elseif dist < CLOSE_YALMS and (m.holdSpot == nil or distance(m.holdSpot, mobPos) < SAFE_WAIT_YALMS) then
        spot = here
    end

    if spot and spot ~= m.holdSpot then
        m.holdSpot = spot
        if state.goal and state.goal.kind == 'stay' then
            state.goal.spot, state.goal.settled = spot, false
        end
    end
end

-- Every tick before the start: anyone not on its job yet goes and changes
-- (nudged to re-plan if something else took it over); anyone on its job
-- heads for the gathering zone and waits there. Returns the ready ones.
local function prepare(ev, now)
    local ready = {}
    local zone  = gatherZone(ev)
    for charId, m in pairs(ev.members) do
        local bot   = GetPlayerByID(charId)
        local state = bot and xi.worldbots.internal.getState(charId, now)
        -- Its sponsor switched endgame recruitment off after it was called:
        -- let it go back to its campaign.
        if state and endgame.protected(bot) then
            if ev.organiser and endgame.inPartyOf(charId, ev.organiser) then
                freeFromParty(charId, now)
            end
            ev.members[charId] = nil
            endgame.release(charId)
            dropEventGoal(ev, charId)
            state.goal, state.nextGoalCheckAt = nil, nil
            logLs(ev.lsId, 'ls_event_missed', string.format('%s was kept on their campaign by their sponsor', bot:getName()), { charid = charId })
            state = nil
        end
        if state then
            -- An NM's gathering point is its spawn - on its own piece of the
            -- zone if need be (King Arthro's shore: via King Ranperre's Tomb).
            if ev.fetch and ev.spot == nil and ev.def and ev.def.fetch then
                local npc = fetchNpc(nmDef(ev) or ev.def)
                ev.spot = npc and { x = npc:getXPos(), y = npc:getYPos(), z = npc:getZPos() } or nil -- (gathered at it)
            end
            if ev.kind == endgame.EVENTS.NM and ev.spot == nil and ev.mobId and GetBotNMTarget then
                local t = GetBotNMTarget(charId, ev.mobId)
                ev.spot = t and { x = t.x, y = t.y, z = t.z } or false
            end

            -- A test event: anyone not at the spot yet is taken there.
            if ev.force and ev.spot and zone and now >= (ev.teleportAt or 0) and now >= (m.tpAt or 0) and isReady(charId, m) and
               (bot:getZoneID() ~= zone or not isGathered(bot, charId, ev, zone)) and not bot:isDead() then
                m.tpAt = now + 15
                TeleportBotCharacter(charId, zone, ev.spot.x + math.random(-3, 3), ev.spot.y, ev.spot.z + math.random(-3, 3), 0)
            end

            -- Its automaton fitted for the team's need (a test: no workshop trip).
            if m.autoRole and not m.refitted and isReady(charId, m) and xi.worldbots.pets and xi.worldbots.pets.refitFor then
                m.refitted = xi.worldbots.pets.refitFor(bot, charId, state, now, m.autoRole)
            end

            if isReady(charId, m) then
                local gathered = isGathered(bot, charId, ev, zone)
                if gathered then
                    table.insert(ready, charId)
                end
                local goal = state.goal
                local following = ev.organiser and charId ~= ev.organiser and endgame.inPartyOf(charId, ev.organiser)
                -- (a stay without the gathering point - the wait pickGoal gives
                -- event members - is the wrong one too: Zack's group stopped
                -- halfway to Charybdis, settled on the grotto's central floor)
                if zone and not following and not state.inCombat and
                   (goal == nil or goal.kind ~= 'stay' or goal.zoneId ~= zone or (ev.spot and goal.reachSpot == nil)) then
                    xi.worldbots.internal.setGoal(charId, state, 'stay', zone)
                    state.goal.untilTime = ev.deadline
                    if ev.spot then
                        state.goal.reachSpot = ev.spot
                        state.goal.spot      = m.holdSpot or ev.spot
                    end
                end
                if gathered and not following and not state.inCombat then
                    keepClear(ev, bot, state, m)
                end
            elseif (state.goal == nil or state.goal.kind ~= 'jobs') and now >= (m.nudgeAt or 0) then
                m.nudgeAt = now + NUDGE_SEC
                freeFromParty(charId, now)
                state.goal, state.nextGoalCheckAt, state.jobsRetryAt = nil, nil, nil
            end
        end
    end

    organise(ev, now, zone, ready)
    return ready
end

-- Do these ready members still make a team by the activity's rules?
local function rulesHold(ev, ready)
    local healers, tanks, ms = 0, 0, {}
    for _, id in ipairs(ready) do
        local m    = ev.members[id]
        local role = m and m.role
        healers = healers + (role == 'healer' and 1 or 0)
        tanks   = tanks + (role == 'tank' and 1 or 0)
        table.insert(ms, m or {})
    end

    -- (An event called before team size went by the NM's level: work it out now.)
    if ev.kind == endgame.EVENTS.NM and ev.def and ev.minSize == nil and ev.team and ev.mobId then
        local t = GetBotNMTarget and ev.team[1] and GetBotNMTarget(ev.team[1].charId, ev.mobId)
        if t then
            for _, m in ipairs(ev.team) do
                local info = GetBotJobInfo(m.charId)
                m.level = m.level or (info and info.levels[m.main]) or 0
            end
            ev.minSize = endgame.membersFor(t.maxLevel or 0, ev.team, ev.def)
        end
    end

    if ev.force then
        return #ready >= 1
    end

    local def = ev.kind == endgame.EVENTS.NM and nmDef(ev)
    local min = def and math.max(def.size[1], ev.minSize or 0) or
                ev.kind == endgame.EVENTS.KSNM and 4 or DYNA_MIN
    local enoughHealing = ev.kind == endgame.EVENTS.DYNAMIS or healPoints(ms) >= (def and def.hnm and HNM_HEAL_POINTS or HEAL_POINTS)
    local minHealers = ev.kind == endgame.EVENTS.DYNAMIS and DYNA_HEALERS or 1
    return #ready >= min and healers >= minHealers and enoughHealing and (ev.kind ~= endgame.EVENTS.KSNM or tanks >= 1)
end

local function memberCount(ev)
    local n = 0
    for _ in pairs(ev.members) do
        n = n + 1
    end
    return n
end

-- An alliance's parties, balanced (ids in the team's order, the main tank
-- first): tanks, then healers, then refreshers (a Bard or a Red Mage - one
-- to a party, not two in one and none in the next), then everyone else, each
-- to the party with fewest of its kind (then fewest members). The first
-- party is led by the first id; each other by its tank, if it has one.
-- Returns { { leader, ... }, ... }.
local REFRESHERS = { [xi.job.BRD] = true, [xi.job.RDM] = true }
function endgame.balanceParties(ids)
    local n = math.max(1, math.ceil(#ids / 6))
    local parties, counts = {}, {}
    for i = 1, n do
        parties[i], counts[i] = {}, {}
    end
    local kindOf = {}
    for _, id in ipairs(ids) do
        local b    = GetPlayerByID(id)
        local job  = b and b:getMainJob() or 0
        local role = xi.worldbots.jobs.roleOf(job)
        kindOf[id] = role == 'tank' and 'tank' or role == 'healer' and 'healer' or REFRESHERS[job] and 'refresher' or 'other'
    end
    local function place(id, kind)
        local best
        for i = 1, n do
            if #parties[i] < 6 and (best == nil or (counts[i][kind] or 0) < (counts[best][kind] or 0) or
               ((counts[i][kind] or 0) == (counts[best][kind] or 0) and #parties[i] < #parties[best])) then
                best = i
            end
        end
        if best then
            table.insert(parties[best], id)
            counts[best][kind] = (counts[best][kind] or 0) + 1
        end
    end
    if ids[1] then
        table.insert(parties[1], ids[1]) -- (the main tank leads the first)
        counts[1][kindOf[ids[1]]] = 1
    end
    for _, kind in ipairs({ 'tank', 'healer', 'refresher', 'other' }) do
        for i, id in ipairs(ids) do
            if i > 1 and kindOf[id] == kind then
                place(id, kind)
            end
        end
    end
    -- Each party's leader first: its tank if it has one.
    for i = 2, n do
        for j, id in ipairs(parties[i]) do
            if kindOf[id] == 'tank' and j > 1 then
                table.remove(parties[i], j)
                table.insert(parties[i], 1, id)
                break
            end
        end
    end
    return parties
end

-- Out of the parties they gathered in, then (a few seconds on - leaving takes
-- a moment to settle: a party formed at once found them still in their old
-- ones and skipped them) the balanced alliance. ev: its regroup waits meanwhile.
function endgame.formAllianceFresh(ids, ev)
    for _, id in ipairs(ids) do
        LeaveBotParty(id)
    end
    if ev then
        ev.formingUntil = GetSystemTime() + 6
    end
    local first = GetPlayerByID(ids[1] or 0)
    if first == nil then
        return endgame.formAlliance(ids)
    end
    first:timer(3000, function()
        for _, id in ipairs(ids) do
            LeaveBotParty(id) -- (any that hadn't gone yet)
        end
        endgame.formAlliance(ids)
        if xi.worldbots.party.refreshFromEngine then
            xi.worldbots.party.refreshFromEngine(ids, GetSystemTime())
        end
    end)
end

-- Forms the balanced parties as one alliance under the first party's leader.
function endgame.formAlliance(ids)
    local parties, leaders = endgame.balanceParties(ids), {}
    for _, p in ipairs(parties) do
        if #p > 0 then
            local others = {}
            for k = 2, #p do
                table.insert(others, p[k])
            end
            if #others > 0 then
                FormBotParty(p[1], others)
            end
            table.insert(leaders, p[1])
        end
    end
    local rest = {}
    for k = 2, #leaders do
        table.insert(rest, leaders[k])
    end
    if #rest > 0 and FormBotAlliance then
        FormBotAlliance(leaders[1], rest)
    end
    return parties
end

local function launch(lsId, ev, now, ready)
    -- Only those on the job they were given go; the rest are let off.
    local isIn = {}
    for _, id in ipairs(ready) do
        isIn[id] = true
    end
    for charId in pairs(ev.members) do
        if not isIn[charId] then
            ev.members[charId] = nil
            endgame.release(charId)
            dropEventGoal(ev, charId)
            local b = GetPlayerByID(charId)
            if b then
                if ev.organiser and endgame.inPartyOf(charId, ev.organiser) then
                    freeFromParty(charId, now)
                end
                logLs(lsId, 'ls_event_missed', string.format('%s didn\'t make it in time for %s', b:getName(), ev.label), { charid = charId })
            end
        end
    end

    local ids = {}
    -- Led by the organiser of the party that filled up as they gathered, if
    -- there is one; else the linkshell's leader if it's going, else whoever.
    local leaderId = ev.organiser and isIn[ev.organiser] and ev.organiser or xi.worldbots.linkshell.endgameInfo(lsId).leader
    if isIn[leaderId] then
        table.insert(ids, leaderId)
    end
    for _, charId in ipairs(ready) do
        if charId ~= leaderId then
            table.insert(ids, charId)
        end
    end

    if #ids < 2 then
        return false, 'too few turned up'
    end

    -- Out of any other party (not the organiser's: they're already in it).
    for _, id in ipairs(ids) do
        if not (ev.organiser and ids[1] == ev.organiser and (id == ev.organiser or endgame.inPartyOf(id, ev.organiser))) then
            freeFromParty(id, now)
        end
    end

    -- A test run with its parties laid out (endgame.testDynamis): that order.
    if ev.order then
        ids = {}
        for _, id in ipairs(ev.order) do
            if isIn[id] then
                table.insert(ids, id)
            end
        end
    end

    -- A boss is opened and led by a tank: the first one going to the front
    -- (with the order's Paladin dead, a White Mage led - and pulled - Fafnir).
    if ev.kind == endgame.EVENTS.NM then
        for i, id in ipairs(ids) do
            local m = ev.members[id]
            if m and m.role == 'tank' then
                if i > 1 then
                    table.remove(ids, i)
                    table.insert(ids, 1, id)
                end
                break
            end
        end
    end

    if ev.kind == endgame.EVENTS.DYNAMIS then
        if not ev.free then
            local ok, why = endgame.payHourglass(lsId, ids)
            if not ok then
                return false, why
            end
        end

        local inside = {}
        for _, id in ipairs(ids) do
            if endgame.enterDynamis(id, ev.dyna) then
                table.insert(inside, id)
                endgame.dynaMembers[id].lsId = lsId -- (endgame.dynaStep: its run's objective)
            end
        end
        if #inside == 0 then
            return false, 'nobody got in'
        end

        -- Parties of six inside, each hunting together - balanced (a tank,
        -- a healer, a refresher each, as far as they go), one alliance.
        endgame.formAllianceFresh(inside, ev)
        ev.leaderId, ev.inside = inside[1], inside
    elseif ev.kind == endgame.EVENTS.KSNM then
        local run, err = xi.worldbots.bcnm.start(ev.entry, ids, now, true)
        if run == nil then
            return false, err or 'the battlefield run did not start'
        end
        ev.leaderId = ids[1]
    else
        if #ids > 6 then
            -- More than a party (an HNM alliance): balanced parties of six, one
            -- alliance under the main tank.
            endgame.formAllianceFresh(ids, ev)
        else
            local others = {}
            for i = 2, #ids do
                table.insert(others, ids[i])
            end
            FormBotParty(ids[1], others)
        end
        if xi.worldbots.party.refreshFromEngine then
            xi.worldbots.party.refreshFromEngine(ids, now)
        end
        local leader = GetPlayerByID(ids[1])
        local state = xi.worldbots.internal.getState(ids[1], now)
        -- (A test event: the NM brought up now, the party together at it.)
        if ev.spawnAtLaunch and ev.mobId then
            local mob = GetMobByID(ev.mobId)
            if mob and not mob:isSpawned() then
                SpawnMob(ev.mobId)
            end
            -- (and everyone full again: buffing the alliance while it gathered
            -- left the healers on a quarter of their MP at the pull - a real
            -- linkshell rests up before it pulls)
            for _, id in ipairs(ids) do
                local b = GetPlayerByID(id)
                if b and not b:isDead() then
                    b:setHP(b:getMaxHP())
                    b:setMP(b:getMaxMP())
                end
            end
        end
        if ev.def and ev.def.pops and ev.mobId and not ev.spawnAtLaunch then
            local ok, why = endgame.popAtLaunch(ev, ids, now)
            if not ok then
                return false, why
            end
        end
        local opts = { endgame = true }
        if ev.def and ev.def.phIds and ev.mobId then
            opts.phs = {}
            for _, off in ipairs(ev.def.phIds) do
                table.insert(opts.phs, ev.mobId + off)
            end
        end
        if ev.def and ev.def.phRange and ev.mobId then
            opts.phs = {}
            for off = ev.def.phRange[1], ev.def.phRange[2] do
                table.insert(opts.phs, ev.mobId + off)
            end
        end
        if not xi.worldbots.nm.campChosen(leader, ids[1], state, now, ev.mobId, true, opts) then
            return false, 'could not set out for ' .. ev.label
        end
        ev.leaderId = ids[1]
    end

    for _, id in ipairs(ids) do
        endgame.attended(id)
        -- Started: it goes as whatever it's on now - the job it was given only
        -- counted before (a change now would pull it off the event).
        SetServerVariable('WB_LSCJ_' .. id, 0)
    end

    -- Loot priority (the leader's call - linkshell loot council): for each
    -- of the boss's drops, among the team members who can use it on the job
    -- they're on and don't hold it,
    --   1. fewest HNM items had already ([WB]HnmLoot - counted as the council
    --      hands them out): fair shares come first, before anything else;
    --   2. then its sponsor's pick for this boss (WB_S_HNMWISH_<key>: one item);
    --   3. then what it's worth to them (a Warrior gets more out of Ridill
    --      than a Thief - its gear score / weapon score on that job).
    -- One drop each (SetBotLootClaim: the engine hands it over as it drops).
    -- The full order goes to the linkshell log for its Events tab.
    if ev.kind == endgame.EVENTS.NM and ev.def and SetBotLootClaim then
        local def = nmDef(ev) or ev.def
        local wants, claimed = wantsSet(def.wants), {}
        ev.claims = {}
        for _, name in ipairs(def.drops or {}) do
            local itemId = itemIdOf(name)
            if itemId then
                local ranked = endgame.rankDrop(def, ev.team, itemId, wants)
                local order = {}
                for _, r in ipairs(ranked) do
                    table.insert(order, string.format('%d:%s:%d:%s:%.1f:%.2f:%d', r.charId, r.abbr, r.had, r.wish and 1 or 0, r.value, r.fit, r.gm < 50 and r.gm or 0))
                end
                for _, r in ipairs(ranked) do
                    if not claimed[r.charId] then
                        claimed[r.charId] = true
                        SetBotLootClaim(r.charId, itemId, EVENT_MAX_SEC)
                        table.insert(ev.claims, r.charId)
                        logLs(lsId, 'ls_loot_priority', string.format('%s is first in line for the %s', r.name, name),
                            { item = itemId, charid = r.charId, boss = def.key, order = table.concat(order, ',') })
                        break
                    end
                end
            end
        end
    end

    -- Loot council: the boss's drops go where the leader says as they drop -
    -- the claims above (first in line for each), anything else to the
    -- leader to keep for the linkshell - alive or dead, nobody has to lot
    -- (a kill with the leader and half the team lying dead paid out nothing).
    -- The linkshell's leader decides if it's there, else the event's.
    if ev.kind == endgame.EVENTS.NM and SetMobLootCouncil then
        local lsLeader = xi.worldbots.linkshell.endgameInfo(lsId) and xi.worldbots.linkshell.endgameInfo(lsId).leader
        local keeper   = (lsLeader and ev.members[lsLeader]) and lsLeader or ids[1]
        ev.keeper = keeper
        local def = nmDef(ev)
        local zid = def and xi.zone[def.zone]
        local hqId = def and def.hq and zid and zones[zid] and zones[zid].mob[def.hq] or nil
        local councilFor = { ev.mobId, hqId }
        for step = 1, def and def.chain or 0 do
            table.insert(councilFor, ev.mobId + step) -- (the Ollas: Grande drops the stone)
        end
        for _, mobId in ipairs(councilFor) do
            if mobId and mobId ~= 0 then
                SetMobLootCouncil(mobId, keeper, EVENT_MAX_SEC)
            end
        end
    end

    ev.phase, ev.startedAt = 'running', now
    local info = xi.worldbots.linkshell.endgameInfo(lsId)
    logLs(lsId, 'ls_event_started', string.format('%s set out for %s with %d members', info.name, ev.label, #ids),
        { kind = ev.kind, key = ev.key, members = #ids }, xi.worldbots.log.MILESTONE)
    return true
end

-- Has the runner it was handed to finished?
local function finished(ev, now)
    if now >= (ev.startedAt or now) + EVENT_MAX_SEC then
        return 'out of time'
    end

    if ev.kind == endgame.EVENTS.KSNM then
        return xi.worldbots.bcnm.runOf(ev.leaderId) == nil and 'the battlefield is over' or nil
    end

    if ev.kind == endgame.EVENTS.DYNAMIS then
        for _, id in ipairs(ev.inside or {}) do
            if endgame.dynaMembers[id] then
                if now < ev.startedAt + DYNAMIS_SEC + (ev.extraSec or 0) + DYNA_GRACE_SEC then
                    return nil
                end
                endgame.dynaMembers[id].untilAt = now -- (overstayed: out next tick)
            end
        end
        return 'time ran out'
    end

    -- Its boss still up and fighting one of the team: the fight goes on,
    -- whoever leads (the leader dead or home-pointed - Testpld fell at
    -- Fafnir and the event was called "over" with sixteen still on him).
    -- endgame.wiped calls it when nobody's left standing.
    if ev.kind == endgame.EVENTS.NM and ev.mobId then
        for _, id in ipairs({ ev.mobId }) do
            local mob = GetMobByID(id)
            local victim = mob and mob:isSpawned() and mob:isAlive() and mob:isEngaged() and mob:getTarget()
            if victim and ev.members[victim:getID()] then
                return nil
            end
        end
    end

    -- A chain (the Ollas): the next one up - on to it.
    local cdef = ev.kind == endgame.EVENTS.NM and nmDef(ev)
    if cdef and cdef.chain and ev.mobId then
        ev.chainBase = ev.chainBase or ev.mobId
        for step = 1, cdef.chain do
            local id = ev.chainBase + step
            local nextMob = GetMobByID(id)
            if id > ev.mobId and nextMob and nextMob:isSpawned() and nextMob:isAlive() then
                ev.mobId = id
                local leader = GetPlayerByID(ev.leaderId)
                local st = leader and xi.worldbots.internal.getState(ev.leaderId, now)
                if st then
                    xi.worldbots.nm.campChosen(leader, ev.leaderId, st, now, id, true, { endgame = true })
                end
                return nil
            end
        end
    end

    local state = xi.worldbots.internal.peekState(ev.leaderId)
    if state == nil or GetPlayerByID(ev.leaderId) == nil then
        return 'its leader left'
    end

    if state.goal == nil or state.goal.kind ~= 'nm' then
        local last = state.lastCamp
        if last and last.at >= (ev.startedAt or 0) then
            return last.outcome == 'defeated' and ('took ' .. last.name) or
                   last.outcome == 'claimed by someone else' and ('lost ' .. last.name .. ' to another party') or
                   (last.name .. ' - ' .. tostring(last.outcome))
        end
        return 'the camp is over'
    end

    -- Camping something that won't be up before the camp runs out (an
    -- event picked before that was checked, or its timer moved): go home.
    local plan = state.goal.nm
    if plan and not plan.engaged and plan.mode == 'wait' and GetBotNMTarget and now >= (ev.dueCheckAt or 0) then
        ev.dueCheckAt = now + 60
        local t = GetBotNMTarget(ev.leaderId, ev.mobId)
        local left = (state.goal.untilTime or now) - now
        if t and not t.spawned and t.respawnSec and t.respawnSec > left then
            state.goal, state.nextGoalCheckAt = nil, nil
            return string.format('%s will not be up for %d hours', ev.label, math.floor(t.respawnSec / 3600))
        end
    end

    return nil
end

-- An NM fight lost: under 2 of the team alive in its zone for WIPE_SEC (the
-- rest dead or gone home). Simurgh killed all four by 19:40 and the event ran
-- on until 20:00, the survivors following their leader home to Bastok.
function endgame.wiped(ev, now)
    if ev.kind ~= endgame.EVENTS.NM then
        return false
    end
    local zone, alive, total = gatherZone(ev), 0, 0
    for charId in pairs(ev.members) do
        total = total + 1
        local b = GetPlayerByID(charId)
        if b and not b:isDead() and b:getZoneID() == zone then
            alive = alive + 1
        end
    end
    if alive >= math.min(2, total) then
        ev.wipeSince = nil
        return false
    end
    ev.wipeSince = ev.wipeSince or now
    return now >= ev.wipeSince + WIPE_SEC
end

-- Everyone called to or on an event counts as urgent for keeping its zone
-- awake - set from here, as the bot can't report it from a zone that's asleep.
local function keepZonesAwake()
    if SetBotActivity == nil then
        return
    end
    for _, ev in pairs(endgame.active) do
        for charId in pairs(ev.members) do
            if GetPlayerByID(charId) then
                SetBotActivity(charId, 3, 0)
            end
        end
    end
end

function endgame.tick(now)
    if now < nextTickAt or xi.worldbots.linkshell == nil then
        return
    end

    nextTickAt = now + TICK_SEC
    keepZonesAwake()
    pcall(publishBoard, now)
    pcall(noteGearAll, now)

    -- Events in hand: start them when everyone's ready (or time's up), end
    -- them when their runner's done.
    for lsId, ev in pairs(endgame.active) do
        if xi.worldbots.linkshell.endgameInfo(lsId) == nil then
            endEvent(lsId, ev, 'the linkshell broke up', now)
        elseif ev.phase == 'called' then
            -- Everyone on the job they were given: go. Past PREP_SEC: go with
            -- the ready ones if they still make a team, else wait for the rest
            -- up to PREP_MAX_SEC - then go if they do, or call it off.
            ev.deadline = ev.deadline or (ev.at + PREP_MAX_SEC - PREP_SEC) -- (called before deadlines existed)
            -- Its NM brought up through placeholders that aren't back yet
            -- (called before this was checked, or a test): stand down.
            local phWait = not ev.force and ev.kind == endgame.EVENTS.NM and placeholdersDueIn(nmDef(ev), ev.mobId)
            local nmUp   = ev.mobId and GetMobByID(ev.mobId) and GetMobByID(ev.mobId):isSpawned()
            if phWait and phWait > NM_DUE_SEC and not nmUp then
                for charId in pairs(ev.members) do
                    if ev.organiser and endgame.inPartyOf(charId, ev.organiser) then
                        freeFromParty(charId, now)
                    end
                end
                endEvent(lsId, ev, string.format('called off - %s will not be up for %d minutes', ev.label, math.ceil(phWait / 60)), now)
                goto nextEvent
            end
            local ready = prepare(ev, now)
            local all   = #ready == memberCount(ev)
            -- (Even with all of them ready, only if they make a team by the
            -- rules: four called for Guivre, which takes six.)
            local holds = rulesHold(ev, ready)
            if holds and (all or now >= ev.at) then
                local ok, why = launch(lsId, ev, now, ready)
                if not ok then
                    endEvent(lsId, ev, 'called off - ' .. why, now)
                end
            elseif memberCount(ev) < (ev.minSize or 0) then -- (rulesHold worked it out: waiting won't help)
                endEvent(lsId, ev, string.format('called off - %s takes %d of them', ev.label, ev.minSize), now)
            elseif now >= ev.deadline then
                -- Still on their way (on the job, just far off - King Arthro's
                -- shore is half of Ronfaure away) and enough of them to make a
                -- team: a little longer, up to PREP_LONG_SEC from the call.
                local onJob = {}
                for charId, m in pairs(ev.members) do
                    if isReady(charId, m) then
                        table.insert(onJob, charId)
                    end
                end
                local calledAt = ev.calledAt or (ev.at - PREP_SEC)
                if #onJob > #ready and now < calledAt + PREP_LONG_SEC and rulesHold(ev, onJob) then
                    ev.deadline = now + DEADLINE_STEP_SEC
                else
                    endEvent(lsId, ev, 'called off - not enough of them were ready in time', now)
                end
            end
        elseif ev.phase == 'running' then
            -- Each member keeps its call (the job it was given) till the end:
            -- one found without it is called again, and it's noted - three of
            -- GrandCompass's Charybdis team lost theirs half an hour in and
            -- went off on their own jobs, and nothing should clear a call
            -- mid-event.
            for charId, m in pairs(ev.members) do
                if endgame.callOf(charId) == nil and m.main then
                    endgame.call(charId, ev.at or now, m.main, m.sub)
                    local b = GetPlayerByID(charId)
                    print(string.format('[endgame] %s had lost its call to %s mid-event - called again', b and b:getName() or tostring(charId), ev.label or '?'))
                end
            end
            endgame.regroup(ev, now)
            local why = finished(ev, now)
            if why then
                endEvent(lsId, ev, why, now)
            elseif endgame.wiped(ev, now) then
                endEvent(lsId, ev, 'wiped - ' .. ev.label .. ' beat them', now, WIPE_REST_SEC)
            end
        end
        ::nextEvent::
    end

    -- Leaders with nothing planned: decide.
    local last = GetServerVariable('WB_LS_NEXT') - 1
    for lsId = 1, last do
        local info = xi.worldbots.linkshell.endgameInfo(lsId)
        -- A member holding a Sky NM's pop items doesn't wait for a night: it
        -- calls the linkshell out for it now (a Monk with the gem and the
        -- stone, after Byakko's Haidate) - outside its rest, one at a time.
        if info and endgame.active[lsId] == nil and now >= (endgame.decideAt[lsId] or 0) and now >= (raiseAt[lsId] or 0) and
           not (xi.worldbots.testers and xi.worldbots.testers.isShell(lsId)) then
            raiseAt[lsId] = now + RAISE_CHECK_SEC
            local ok, list = pcall(options, lsId, now, endgame.PLANS.ANY)
            for _, o in ipairs(ok and list or {}) do
                if o.raised then
                    local by = nil
                    for _, holders in pairs(o.popsBy or {}) do
                        by = by or holders[1]
                    end
                    local b = by and GetPlayerByID(by)
                    logLs(lsId, 'ls_event_raised', string.format('%s has the pop items for %s - it called %s out', b and b:getName() or 'A member',
                        o.label, info.name), { key = o.key, charid = by })
                    callTeam(lsId, o, now, now + PREP_SEC)
                    break
                end
            end
        end
        local night = info and postSessions(lsId, now)[1]
        if info then
            -- (The next regular night's plan is chosen ahead: past the NM hunts before it.)
            local regular = nil
            for _, x in ipairs(endgame.sessions(lsId, now, 10)) do
                if not x.hunt then
                    regular = x
                    break
                end
            end
            pcall(publishFeasibility, lsId, now, regular)
        end
        if night and endgame.active[lsId] == nil and now >= night.at - PREP_SEC and now >= (endgame.decideAt[lsId] or 0) and
           endgame.actingLeader(lsId, info) and not (xi.worldbots.testers and xi.worldbots.testers.isShell(lsId)) then
            endgame.decideAt[lsId] = now + 5 * 60 -- (nothing on yet: try again in the night's window)
            if GetServerVariable(lsVar(lsId, 'EVT')) ~= 0 then
                endgame.clearEvent(lsId) -- (a stale one from before a reload)
            end

            -- The posted plan; failing that, anything it can run (an NM, a
            -- KSNM, Dynamis) - else the night is called off.
            -- (An NM hunt is only ever an NM: nothing up or due, nothing called.)
            local list, _, feas = options(lsId, now, night.plan)
            if list[1] == nil and night.plan ~= endgame.PLANS.ANY and not night.hunt then
                list, _, feas = options(lsId, now, endgame.PLANS.ANY)
            end
            if list[1] then
                sessionDone(lsId, night.at)
                callTeam(lsId, list[1], now, night.at)
            elseif now >= night.at + SESSION_WINDOW_SEC - 5 * 60 then
                sessionDone(lsId, night.at)
                -- Short of a tank or a mage healer for an NM it could otherwise
                -- have gone for: say so (on its page; at most every 6 hours).
                local short = {}
                for _, f in ipairs(feas or {}) do
                    if f.why == 'no tank' then
                        short.tank = true
                    elseif f.why == 'no healer' then
                        short.healer = true
                    end
                end
                if (short.tank or short.healer) and now >= (endgame.shortLoggedAt[lsId] or 0) then
                    endgame.shortLoggedAt[lsId] = now + 6 * 3600
                    local need = short.tank and short.healer and 'a tank and a healer'
                        or short.tank and 'a tank (PLD, NIN or RUN)' or 'a healer'
                    logLs(lsId, 'ls_short', string.format('%s could not field a team for its %s: short of %s',
                        info.name, night.hunt and 'NM hunt' or 'endgame night', need), { tank = short.tank or nil, healer = short.healer or nil })
                end
                if not night.hunt then
                    logLs(lsId, 'ls_session_skipped', string.format('%s had nothing it could run on its endgame night (%s)',
                        info.name, endgame.PLAN_NAMES[night.plan] or '?'), { plan = night.plan })
                end
            end
        end
    end
end

-----------------------------------
-- Step 6: Dynamis
-----------------------------------


-- The Dynamis zones: where you arrive (xi.dynamis's entryInfo enterPos -
-- copied: it's local to dynamis.lua). key -> { name, zone, pos = { x, y, z, rot } }
endgame.DYNAMIS =
{
    sandoria   = { name = "Dynamis - San d'Oria", zone = 185, pos = { 161.838, -2.000, 161.673, 93 } },
    bastok     = { name = 'Dynamis - Bastok',     zone = 186, pos = { 116.482, 0.994, -72.121, 128 } },
    windurst   = { name = 'Dynamis - Windurst',   zone = 187, pos = { -221.988, 1.000, -120.184, 0 } },
    jeuno      = { name = 'Dynamis - Jeuno',      zone = 188, pos = { 48.930, 10.002, -71.032, 195 } },
    beaucedine = { name = 'Dynamis - Beaucedine', zone = 134, pos = { -284.751, -39.923, -422.948, 235 } },
    xarcabard  = { name = 'Dynamis - Xarcabard',  zone = 135, pos = { 569.312, -0.098, -270.158, 90 } },
    valkurm    = { name = 'Dynamis - Valkurm',    zone = 39,  pos = { 100, -8, 131, 47 } },
    buburimu   = { name = 'Dynamis - Buburimu',   zone = 40,  pos = { 155, -1, -169, 170 } },
    qufim      = { name = 'Dynamis - Qufim',      zone = 41,  pos = { -19, -17, 104, 253 } },
    tavnazia   = { name = 'Dynamis - Tavnazia',   zone = 42,  pos = { 0.1, -7, -21, 190 } },
}

-- Into a Dynamis zone, as the entrance's own last step does
-- (xi.dynamis.entryNpcOnEventFinish): Dynamis_Entry set, then moved in - the
-- zone's onZoneIn gives the 60-minute DYNAMIS effect and ejects at the end.
-- No hourglass, rank or missions for bots (decided 2026-11-16).
function endgame.enterDynamis(charId, key)
    local d   = endgame.DYNAMIS[key]
    local bot = GetPlayerByID(charId)
    if d == nil or bot == nil then
        return false
    end

    freeFromParty(charId, GetSystemTime()) -- (a party elsewhere would pull it back out)
    bot:setCharVar('Dynamis_Entry', 0)
    if TeleportBotCharacter(charId, d.zone, d.pos[1], d.pos[2], d.pos[3], d.pos[4]) == nil then
        return false
    end

    -- From here keepInDynamis holds it there, every tick, till the time's up.
    endgame.dynaMembers[charId] = { key = key, zone = d.zone, untilAt = GetSystemTime() + DYNAMIS_SEC }
    return true
end

-- Every bot tick (worldbots.lua) for a bot in a Dynamis run: the 60 minutes
-- on it (a bot's arrival skips the zone's onZoneIn, and the login that brings
-- it in loads its saved effects over a fresh one), hunting here and nothing
-- else (its other plans would walk or warp it out), and out to its home
-- point when time's up (the zone's own ejection is a cutscene - not for a bot).
function endgame.keepInDynamis(bot, charId, state, now)
    local d = endgame.dynaMembers[charId]
    if d == nil then
        return
    end

    if bot:getZoneID() ~= d.zone then
        endgame.dynaMembers[charId] = nil -- (out some other way: fell and went home)
        return
    end

    if now >= d.untilAt then
        endgame.dynaMembers[charId] = nil
        bot:delStatusEffectSilent(xi.effect.DYNAMIS)
        state.goal = nil
        HomepointBot(charId)
        return
    end

    if not bot:hasStatusEffect(xi.effect.DYNAMIS) then
        bot:addStatusEffect(xi.effect.DYNAMIS, { duration = d.untilAt - now, origin = bot, tick = 3, icon = 0 })
    end

    local goal = state.goal
    if goal == nil or goal.kind ~= 'level' or goal.zoneId ~= d.zone then
        state.bcnmPlan, state.travel = nil, nil
        xi.worldbots.internal.setGoal(charId, state, 'level', d.zone)
        state.goal.untilTime = d.untilAt
    end
end

-----------------------------------
-- The run's plan: every statue down, then the megaboss, then whatever's left.
-- Dynamis is timed, so nobody waits for mobs to wander over: the alliance
-- goes to the nearest statue standing (the time-extension statues add their
-- minutes, as for players), and once none stand the megaboss is brought up
-- (players trade its pop item at the ???; bots don't carry one) and the
-- whole alliance goes for it.
-----------------------------------
local DYNA_PLAN_SEC     = 2    -- the objective is worked out this often
local DYNA_ENGAGE_RANGE = 20   -- tanks and melee engage the objective from here
local DYNA_HEALER_RANGE = 14   -- healers close in this far, then heal
local DYNA_WALK_SEC     = 2    -- a walk order is renewed this often
local DYNA_LEAD_SLACK   = 6    -- a member doesn't get this much further ahead than its leader

local dynaZoneInfo = {} -- zoneId -> { statues = { id = minutes or 0 }, boss = mobId }

local function dynaInfo(zoneId)
    if dynaZoneInfo[zoneId] then
        return dynaZoneInfo[zoneId]
    end

    local info = { statues = {}, boss = nil }
    local ID   = zones[zoneId]
    for _, te in pairs(ID and ID.mob and ID.mob.TIME_EXTENSION or {}) do
        local list = type(te.mob) == 'table' and te.mob or { te.mob }
        for _, id in ipairs(list) do
            info.statues[id] = te.minutes or 0
        end
    end
    for _, group in pairs(ID and ID.mob and ID.mob.REFILL_STATUE or {}) do
        for _, m in pairs(group) do
            info.statues[m.mob] = info.statues[m.mob] or 0
        end
    end
    -- The megaboss: the ??? that lists its pop items (param), its one-item trade.
    for _, qm in pairs(ID and ID.npc and ID.npc.QM or {}) do
        if qm.param and qm.trade then
            for _, t in ipairs(qm.trade) do
                if type(t.item) == 'number' and type(t.mob) == 'number' then
                    info.boss = info.boss or t.mob
                end
            end
        end
    end

    dynaZoneInfo[zoneId] = info
    return info
end

local function mobUp(mobId)
    local mob = GetMobByID(mobId)
    return mob ~= nil and mob:isSpawned() and mob:isAlive(), mob
end

-----------------------------------
-- How a run plays it: by what the group can take on - its size, its levels
-- and its gear against the zone's own mobs - worked out every
-- DYNA_TIER_SEC (deaths mid-run make it more careful).
--   strong  - parties split up, each on a statue of its own; then the
--             megaboss together. Pushes on at lower HP/MP.
--   steady  - the whole alliance on one statue at a time, then the megaboss.
--   careful - only statues close by, no megaboss; waits to be fit to fight.
--   farm    - too few or too weak for statues: a careful hunt near where it is.
-----------------------------------
local DYNA_TIER_SEC = 60
local DYNA_TIERS =
{
    strong  = { readyHpp = 50, readyMpp = 30, waitMax = 60,  split = true,  boss = true,  statues = true },
    steady  = { readyHpp = 60, readyMpp = 40, waitMax = 90,  split = false, boss = true,  statues = true },
    careful = { readyHpp = 75, readyMpp = 55, waitMax = 150, split = false, boss = false, statues = true, reach = 60 },
    farm    = { readyHpp = 75, readyMpp = 55, waitMax = 150, split = false, boss = false, statues = false },
}
endgame.DYNA_TIERS = DYNA_TIERS

local dynaZoneLevel = {} -- zoneId -> the average level of its mobs

local function zoneMobLevel(zoneId)
    if dynaZoneLevel[zoneId] then
        return dynaZoneLevel[zoneId]
    end
    -- The median: what the ordinary mobs are (statues, NMs and the megaboss
    -- would pull an average up).
    local zone = GetZone(zoneId)
    local levels = {}
    for _, mob in pairs(zone and zone:getMobs() or {}) do
        local lvl = mob:getMainLvl()
        if lvl and lvl > 0 then
            table.insert(levels, lvl)
        end
    end
    if #levels == 0 then
        return 75 -- (nothing loaded yet: try again next time)
    end
    table.sort(levels)
    dynaZoneLevel[zoneId] = levels[math.floor((#levels + 1) / 2)]
    return dynaZoneLevel[zoneId]
end

-- { tier, power, size, level, gear, healers } for the run as it stands.
function endgame.dynaStrength(ev)
    local d = endgame.DYNAMIS[ev.dyna]
    local zoneLvl = d and zoneMobLevel(d.zone) or 75
    local size, lvlSum, gearSum, healers = 0, 0, 0, 0
    for _, id in ipairs(ev.inside or {}) do
        local b = GetPlayerByID(id)
        if b and not b:isDead() and d and b:getZoneID() == d.zone then
            size    = size + 1
            lvlSum  = lvlSum + b:getMainLvl()
            gearSum = gearSum + math.max(endgame.noteGear(b), 1)
            -- (the role it was given on the team - a Red Mage or Dancer healing
            -- for it counts; its job's own role said "support": 0 healers)
            local m    = ev.members and ev.members[id]
            local role = (m and m.role) or xi.worldbots.jobs.roleOf(b:getMainJob())
            healers = healers + ((role == 'healer') and 1 or 0)
        end
    end
    if size == 0 then
        return { tier = 'farm', power = 0, size = 0, level = 0, gear = 0, healers = 0 }
    end

    local level, gear = lvlSum / size, gearSum / size
    -- Each level over or under the zone's mobs counts for 8%; gear judged
    -- against the zone's level (a 75 in level-60 gear is a weaker 75).
    local lvlFactor  = math.max(0.3, math.min(1.5, 1 + (level - zoneLvl) * 0.08))
    local gearFactor = math.max(0.5, math.min(1.2, gear / math.min(zoneLvl, 75))) -- (gear tops out at 75)
    -- Too few healers for the numbers: weaker than it looks.
    local healFactor = math.min(1, (healers + 0.5) / math.max(1, size / 6))
    local power = size * lvlFactor * gearFactor * healFactor

    local tier = power >= 16 and 'strong' or power >= 9 and 'steady' or power >= 4.5 and 'careful' or 'farm'
    return { tier = tier, power = power, size = size, level = level, gear = gear, healers = healers, zoneLevel = zoneLvl }
end

-- !worldbot testers ... - a fresh look now (after a reload or a death).
function endgame.dynaRerate(ev)
    ev.dynaTierAt = 0
end

local function dynaTier(ev, now)
    if ev.dynaTier == nil or now >= (ev.dynaTierAt or 0) then
        ev.dynaTierAt = now + DYNA_TIER_SEC
        local s = endgame.dynaStrength(ev)
        if s.tier ~= ev.dynaTier then
            local words = { strong = 'splitting up to take the statues', steady = 'taking the statues together',
                            careful = 'playing it carefully - close statues only', farm = 'too few to take on the statues - hunting carefully' }
            logLs(ev.lsId, 'ls_dyna_plan', string.format('%s: %s (%d in, average level %.0f, gear %.0f, %d healers)', ev.label,
                words[s.tier] or s.tier, s.size, s.level, s.gear, s.healers), { tier = s.tier, power = math.floor(s.power * 10) / 10 })
        end
        ev.dynaTier, ev.dynaPower = s.tier, s.power
    end
    return DYNA_TIERS[ev.dynaTier], ev.dynaTier
end
endgame.dynaTierOf = dynaTier

-- The statues standing ({ mob }), worked out once per DYNA_PLAN_SEC; time
-- extensions credited as their statues fall; respawns held.
local function dynaScan(ev, now, d, info)
    if ev.dynaScanAt and now < ev.dynaScanAt then
        return ev.dynaStanding
    end
    ev.dynaScanAt = now + DYNA_PLAN_SEC

    -- Dynamis mobs here respawn in five minutes - faster than an alliance
    -- clears a camp, so it never got past the entrance. As in the original
    -- Dynamis, the ordinary mobs don't come back while the run's in (statues
    -- and the megaboss aside); endEvent lets them again.
    if ev.heldRespawn == nil or now >= (ev.heldRespawnAt or 0) then
        ev.heldRespawn   = ev.heldRespawn or {}
        ev.heldRespawnAt = now + 30
        local zone = GetZone(d.zone)
        for _, mob in pairs(zone and zone:getMobs() or {}) do
            local id = mob:getID()
            if not ev.heldRespawn[id] and info.statues[id] == nil and id ~= info.boss then
                DisallowRespawn(id, true)
                ev.heldRespawn[id] = true
            end
        end
    end

    ev.statueSeen = ev.statueSeen or {}
    ev.teCredited = ev.teCredited or {}
    local standing = {}
    for id, minutes in pairs(info.statues) do
        local up, mob = mobUp(id)
        if up then
            ev.statueSeen[id] = true
            table.insert(standing, mob)
        elseif ev.statueSeen[id] and minutes > 0 and not ev.teCredited[id] then
            -- A time-extension statue down: its minutes for everyone in the run.
            ev.teCredited[id] = true
            ev.extraSec = (ev.extraSec or 0) + minutes * 60
            for _, cid in ipairs(ev.inside or {}) do
                if endgame.dynaMembers[cid] then
                    endgame.dynaMembers[cid].untilAt = endgame.dynaMembers[cid].untilAt + minutes * 60
                end
            end
            logLs(ev.lsId, 'ls_dyna_time', string.format('%s: a time-extension statue fell - %d more minutes', ev.label, minutes),
                { minutes = minutes })
        end
    end
    ev.dynaStanding = standing
    return standing
end

local function targetOf(mob, kind, left)
    return { mobId = mob:getID(), x = mob:getXPos(), y = mob:getYPos(), z = mob:getZPos(), kind = kind, left = left }
end

-- The objective for a party (its leader's id), or for the run as a whole:
-- { mobId, x, y, z, kind, left } - nil: hunt as usual.
function endgame.dynaObjective(ev, now, leaderId)
    if ev == nil or ev.kind ~= endgame.EVENTS.DYNAMIS or ev.phase ~= 'running' then
        return nil
    end

    local d    = endgame.DYNAMIS[ev.dyna]
    local info = d and dynaInfo(d.zone)
    if info == nil then
        return nil
    end

    local tier = dynaTier(ev, now)
    local standing = dynaScan(ev, now, d, info)
    ev.dynaPhase = ev.dynaPhase or 'statues'

    if ev.dynaPhase == 'statues' then
        if not tier.statues then
            return nil -- (farming: no statues)
        end

        if #standing == 0 then
            -- None standing: the megaboss - if the group's up to it.
            if tier.boss and info.boss then
                ev.dynaPhase = 'boss'
                local up = mobUp(info.boss)
                if not up then
                    SpawnMob(info.boss)
                end
                ev.bossSince = now
                logLs(ev.lsId, 'ls_dyna_boss', string.format('%s: every statue down - the megaboss is up', ev.label), { mobId = info.boss })
            else
                ev.dynaPhase = 'clear'
                return nil
            end
        else
            -- Whose position it's judged from: the party's leader when the
            -- parties split up, else the run's leader.
            local fromId = (tier.split and leaderId) or ev.leaderId or (ev.inside or {})[1]
            local from   = GetPlayerByID(fromId or 0)
            ev.dynaAssign = ev.dynaAssign or {}

            -- Split: keep its own statue while it stands; else the nearest one
            -- no other party has.
            if tier.split and leaderId then
                local mine = ev.dynaAssign[leaderId] and GetMobByID(ev.dynaAssign[leaderId])
                if mine and mine:isSpawned() and mine:isAlive() then
                    return targetOf(mine, 'statue', #standing)
                end
            end

            local taken = {}
            if tier.split then
                for lid, mobId in pairs(ev.dynaAssign) do
                    if lid ~= leaderId then
                        taken[mobId] = true
                    end
                end
            end

            local best, bestD, anyBest, anyD = nil, math.huge, nil, math.huge
            for _, mob in ipairs(standing) do
                local dist = from and from:checkDistance(mob) or 0
                if dist < anyD then
                    anyBest, anyD = mob, dist
                end
                if not taken[mob:getID()] and dist < bestD then
                    best, bestD = mob, dist
                end
            end
            best, bestD = best or anyBest, best and bestD or anyD
            if best == nil or (tier.reach and bestD > tier.reach) then
                return nil -- (careful: nothing close - hunt where it is)
            end
            if tier.split and leaderId then
                ev.dynaAssign[leaderId] = best:getID()
            end
            return targetOf(best, 'statue', #standing)
        end
    end

    if ev.dynaPhase == 'boss' then
        local up, mob = mobUp(info.boss)
        if up then
            ev.bossSeen = true
            return targetOf(mob, 'boss')
        end
        if ev.bossSeen then
            logLs(ev.lsId, 'ls_dyna_boss_down', string.format('%s: the megaboss is defeated', ev.label), { mobId = info.boss })
        end
        if ev.bossSeen or now >= (ev.bossSince or now) + 15 then
            ev.dynaPhase = 'clear' -- (down - or it never came up: the rest of the time hunting)
        end
    end

    return nil
end

-- The leader of this bot's party (itself if it leads, or isn't in one).
local function partyLeaderOf(charId)
    for _, p in ipairs(GetBotParty(charId) or {}) do
        if p.isLeader then
            return p.charId
        end
    end
    return charId
end

-- In a Dynamis run with an objective (a statue, the megaboss): its party
-- pulls nothing - it fights what comes at it and presses on.
function endgame.dynaPressing(charId, now)
    local m  = endgame.dynaMembers[charId]
    local ev = m and m.lsId and endgame.active[m.lsId]
    return ev ~= nil and endgame.dynaObjective(ev, now, partyLeaderOf(charId)) ~= nil
end

-- A bot in a Dynamis run with nothing on its party: to the objective - tanks
-- and melee engage it, healers close in and heal. True: it acted.
function endgame.dynaStep(bot, charId, state, now)
    local m = endgame.dynaMembers[charId]
    if m and m.lsId == nil then
        -- (in before runs knew their members: look it up once)
        for lsId, e in pairs(endgame.active) do
            for _, id in ipairs(e.inside or {}) do
                if id == charId then
                    m.lsId = lsId
                end
            end
        end
        m.lsId = m.lsId or 0
    end
    local ev = m and m.lsId and endgame.active[m.lsId]
    if ev == nil or bot:isEngaged() or bot:isDead() then
        return false
    end

    local t = endgame.dynaObjective(ev, now, partyLeaderOf(charId))
    if t == nil then
        return false
    end
    local tier = dynaTier(ev, now)

    local mob = GetMobByID(t.mobId)
    if mob == nil or not mob:isAlive() then
        return false
    end

    -- Cautious: the party pushes on only when it's fit to - nobody lying dead
    -- (raised first), everyone alive at the tier's readyHpp+, its healers with
    -- readyMpp+ (DYNA_TIERS) - else it holds and recovers where it is (no
    -- pulling in a run: nothing new comes at it). It's timed: after the tier's
    -- waitMax it goes anyway. And nobody runs ahead of its party leader.
    local party = GetBotParty(charId) or {}
    local leaderId, ready = charId, true
    for _, p in ipairs(party) do
        if p.isLeader then
            leaderId = p.charId
        end
        local role = xi.worldbots.jobs.roleOf(p.mainJob)
        if p.dead or (p.hpp or 100) < tier.readyHpp or (role == 'healer' and (p.mpp or 100) < tier.readyMpp) then
            ready = false
        end
    end
    ev.dynaWait = ev.dynaWait or {}
    if not ready then
        ev.dynaWait[leaderId] = ev.dynaWait[leaderId] or now
        if now < ev.dynaWait[leaderId] + tier.waitMax then
            return false -- (recovering: its own logic - cures, raises, rest)
        end
    else
        ev.dynaWait[leaderId] = nil
    end
    if leaderId ~= charId then
        local lead = GetPlayerByID(leaderId)
        if lead and not lead:isDead() and lead:getZoneID() == bot:getZoneID() and
           lead:checkDistance(mob) > bot:checkDistance(mob) + DYNA_LEAD_SLACK then
            return false -- (behind its leader, not out in front)
        end
    end

    local dist = bot:checkDistance(mob)
    local role = xi.worldbots.jobs.roleOf(bot:getMainJob())
    if role ~= 'healer' and dist <= DYNA_ENGAGE_RANGE and not xi.worldbots.magic.staysOutOfMelee(bot, state) then
        if state.healing then
            SetBotHealing(charId, false)
            state.healing = false
        end
        EngageBotTarget(charId, t.mobId)
        return true
    end

    if dist <= (role == 'healer' and DYNA_HEALER_RANGE or DYNA_ENGAGE_RANGE) then
        return false -- (close enough: its own logic - heals, buffs)
    end

    if now >= (state.dynaWalkAt or 0) then
        state.dynaWalkAt = now + DYNA_WALK_SEC
        WalkBotTo(charId, t.x, t.y, t.z)
    end
    return true
end

-- In Dynamis now (its zone and its time)?
function endgame.inDynamis(bot)
    return bot ~= nil and bot:hasStatusEffect(xi.effect.DYNAMIS)
end

-----------------------------------
-- Dynamis money: the hourglass, the currency
-----------------------------------

function endgame.hourglassCost()
    return (xi.settings and xi.settings.main and xi.settings.main.TIMELESS_HOURGLASS_COST) or 500000
end

-- The hourglass, paid for by those going in (an even share each - more
-- from those who can afford it), topped up from the linkshell bank.
function endgame.payHourglass(lsId, ids)
    local cost  = endgame.hourglassCost()
    local share = math.ceil(cost / #ids)
    local paid  = 0
    local bots  = {}
    for _, id in ipairs(ids) do
        local b = GetPlayerByID(id)
        if b then
            table.insert(bots, b)
        end
    end

    for pass = 1, 2 do
        for _, b in ipairs(bots) do
            local want = math.min(pass == 1 and share or (cost - paid), cost - paid)
            local give = math.min(want, b:getGil())
            if give > 0 then
                b:delGil(give)
                paid = paid + give
            end
        end
        if paid >= cost then
            break
        end
    end

    if paid < cost then
        local fromBank = cost - paid
        if not endgame.deposit(lsId, 'gil', -fromBank) then
            -- (not enough: hand back what was taken)
            for _, b in ipairs(bots) do
                b:addGil(math.floor(paid / #bots))
            end
            return false, 'not enough gil for the hourglass'
        end
        paid = cost
    end

    logLs(lsId, 'ls_hourglass', string.format('%d members pooled %s gil for a Timeless Hourglass', #bots, tostring(cost)),
        { cost = cost, members = #bots })
    return true
end

-- Dynamis currency: item -> { account, value in single units }.
local CURRENCY =
{
    [xi.item.ONE_BYNE_BILL]          = { 'bills', 1 },
    [xi.item.ONE_HUNDRED_BYNE_BILL]  = { 'bills', 100 },
    [xi.item.TEN_THOUSAND_BYNE_BILL] = { 'bills', 10000 },
    [xi.item.ORDELLE_BRONZEPIECE]    = { 'coins', 1 },
    [xi.item.MONTIONT_SILVERPIECE]   = { 'coins', 100 },
    [xi.item.RANPERRE_GOLDPIECE]     = { 'coins', 10000 },
    [xi.item.TUKUKU_WHITESHELL]      = { 'shells', 1 },
    [xi.item.LUNGO_NANGO_JADESHELL]  = { 'shells', 100 },
    [xi.item.RIMILALA_STRIPESHELL]   = { 'shells', 10000 },
}

-- Everything members brought out goes to the linkshell bank. Total banked.
function endgame.bankCurrency(lsId, ids)
    local total = 0
    for _, id in ipairs(ids) do
        local b = GetPlayerByID(id)
        if b then
            for itemId, c in pairs(CURRENCY) do
                local n = b:getItemCount(itemId)
                if n > 0 and b:delItem(itemId, n) then
                    endgame.deposit(lsId, c[1], n * c[2])
                    total = total + n * c[2]
                end
            end
        end
    end

    return total
end

local function currencyHeld(lsId)
    local bank = endgame.bank(lsId)
    return bank.bills + bank.coins + bank.shells
end

-- Spends from the bank's currency accounts (largest first).
local function spendCurrency(lsId, amount)
    local bank = endgame.bank(lsId)
    local order = { 'bills', 'coins', 'shells' }
    table.sort(order, function(a, b) return bank[a] > bank[b] end)
    for _, acc in ipairs(order) do
        local take = math.min(amount, bank[acc])
        if take > 0 then
            endgame.deposit(lsId, acc, -take)
            amount = amount - take
        end
    end
end

-----------------------------------
-- Relics (simulated: no quests - currency moves a weapon up its stages)
--
-- Each linkshell works on one relic at a time, paid for from its bank: the
-- leader's first, then members by utility (Gjallarhorn - only for a Bard of
-- long standing - then a healer's or mage's, then the rest) and standing.
-- Stages are the real items: base, three upgrades, then the 75.
--   WB_LS_<id>_RELIC     the member it's working on (0 none)
--   WB_RELIC_<charid>    their relic's stage (1 = base ... 5 = the 75)
--   WB_RELIC_JOB_<charid> the job it's for - that bot plays it above all else
-----------------------------------
endgame.RELICS =
{
    -- job = base item id (the stages are base .. base + 3, then the 75 at base + 4)
    MNK = 18260, THF = 18266, PLD = 18272, RDM = 18272, DRK = 18302, WAR = 18290, DRG = 18296,
    NIN = 18308, SAM = 18314, WHM = 18320, BLM = 18326, SMN = 18326, SCH = 18326,
    RNG = 18344, COR = 18332, BRD = 18338, BST = 18284,
}
local RELIC_COST      = { 300, 700, 1500, 3000 } -- currency from stage n to n+1 (a few weeks of regular runs)
local RELIC_UTILITY   = { BRD = 1, WHM = 2, BLM = 3, SMN = 3, SCH = 3, RDM = 3 } -- lower first; others 5
local GJALLAR_STANDING = 20                    -- standing a Bard needs for Gjallarhorn (long-standing member)

local function relicStage(charId)
    return GetServerVariable('WB_RELIC_' .. charId)
end

-- The member the linkshell is working on, or nil (and picks one if none).
function endgame.relicProject(lsId)
    local current = GetServerVariable(lsVar(lsId, 'RELIC'))
    if current ~= 0 and xi.worldbots.linkshell.endgameOf(current) == lsId and relicStage(current) < 5 then
        return current
    end

    local info = xi.worldbots.linkshell.endgameInfo(lsId)
    if info == nil then
        return nil
    end

    local best, bestKey = nil, nil
    for _, entry in ipairs(endgame.roster(lsId)) do
        local charId = entry.charId
        if relicStage(charId) < 5 and (entry.hnm or entry.level >= endgame.ENDGAME_LEVEL) then
            local packed = GetServerVariable('WB_MAINS_' .. charId)
            local job = 0
            local pick, pickUtil = nil, 99
            while packed > 0 do
                local j = packed % 32
                local abbr = jobAbbr(j)
                if endgame.RELICS[abbr] and not (abbr == 'BRD' and entry.standing < GJALLAR_STANDING) then
                    local util = RELIC_UTILITY[abbr] or 5
                    if util < pickUtil then
                        pick, pickUtil = j, util
                    end
                end
                packed = math.floor(packed / 32)
            end

            if pick then
                -- The leader first; then utility, then standing.
                local key = (charId == info.leader and 0 or 1) * 1000 + pickUtil * 100 - math.min(99, entry.standing)
                if bestKey == nil or key < bestKey then
                    best, bestKey, job = charId, key, pick
                    endgame.relicPickJob = pick
                end
            end
        end
    end

    if best then
        SetServerVariable(lsVar(lsId, 'RELIC'), best)
        if GetServerVariable('WB_RELIC_JOB_' .. best) == 0 then
            SetServerVariable('WB_RELIC_JOB_' .. best, endgame.relicPickJob)
        end
        local b = GetPlayerByID(best)
        logLs(lsId, 'ls_relic_project', string.format('%s will work on %s\'s relic (%s) next', info.name,
            b and b:getName() or 'a member', jobAbbr(GetServerVariable('WB_RELIC_JOB_' .. best))), { charid = best })
    end

    return best
end

-- After a Dynamis run: spend the bank on the project's next stage(s). The
-- item changes when its owner is online (the stage is kept either way).
function endgame.relicProgress(lsId, now)
    local charId = endgame.relicProject(lsId)
    if charId == nil then
        return
    end

    local job   = GetServerVariable('WB_RELIC_JOB_' .. charId)
    local base  = endgame.RELICS[jobAbbr(job)]
    local stage = relicStage(charId)
    if base == nil then
        return
    end

    local b = GetPlayerByID(charId)
    if stage == 0 then
        stage = 1 -- (starting: the base relic)
        SetServerVariable('WB_RELIC_' .. charId, stage)
        if b then
            b:addItem(base)
        end
        logLs(lsId, 'ls_relic_stage', string.format('%s began a relic weapon', b and b:getName() or 'A member'), { charid = charId, stage = stage, item = base })
    end

    while stage < 5 and currencyHeld(lsId) >= RELIC_COST[stage] do
        spendCurrency(lsId, RELIC_COST[stage])
        if b then
            b:delItem(base + stage - 1, 1)
            b:addItem(base + stage)
        end
        stage = stage + 1
        SetServerVariable('WB_RELIC_' .. charId, stage)
        logLs(lsId, 'ls_relic_stage', string.format('%s\'s relic weapon reached stage %d of 5%s', b and b:getName() or 'A member', stage,
            stage == 5 and ' - complete!' or ''), { charid = charId, stage = stage, item = base + stage - 1 },
            stage == 5 and xi.worldbots.log.MILESTONE or nil)
    end
end

-- !worldbot endgame test <ls> <nm key> <charid ...>: (testing) an NM event
-- for these bots, on the jobs they're on now, the first one leading -
-- teleported to the NM's spawn. No cooldown, team-size or healing rules
-- (ev.force); everything after that is the real thing: the party forms as
-- they gather (no sync), the leader camps it, the event runs and ends.
function endgame.test(lsId, key, ids, now, subs, mains, walk)
    local def, hq = nil, false
    for _, d in ipairs(endgame.NMS) do
        if d.key == key then
            def = d
        elseif d.hq and d.hq:lower() == key then
            def, hq = d, true -- (its HQ form - king_behemoth, nidhogg, aspidochelone: the same fight plan)
        end
    end
    if def == nil or #ids == 0 then
        return 'unknown NM key (see endgame.NMS) or no bots'
    end
    local mobId = hq and mobIdOf({ zone = def.zone, mob = def.hq }) or mobIdOf(def)
    local t = mobId and GetBotNMTarget(ids[1], mobId)
    if t == nil and mobId and GetMobByID(mobId) then
        -- No route there the bots know (Dragon's Aery, through the Boyahda
        -- Tree): a test teleports them anyway - its spawn point will do.
        local p = GetMobByID(mobId):getSpawnPos()
        t = p and { x = p.x, y = p.y, z = p.z } or nil
    end
    if t == nil then
        return 'no target for ' .. def.name
    end

    -- The team gathers out of its reach, in front of it - the tank opens, the
    -- rest come in after (on its spawn point it jumped whoever landed first,
    -- wherever they stood: Spike Flail before the tank had it).
    local nmMob = mobId and GetMobByID(mobId)
    if nmMob then
        -- (its spawn facing: despawned, its rotation is wherever the last fight left it)
        local sp  = nmMob:getSpawnPos()
        local rot = (sp and sp.rot) or nmMob:getRotPos()
        local spot = utils.getNearPosition({ x = t.x, y = t.y, z = t.z }, 18, utils.rotationToAngle(rot))
        t = { x = spot.x, y = t.y, z = spot.z }
    end

    local old = endgame.active[lsId]
    if old then
        endEvent(lsId, old, 'replaced by a test', now)
    end

    local ev = { lsId = lsId, kind = endgame.EVENTS.NM, key = def.key, label = def.name, at = now + 1200, phase = 'called',
                 teleportAt = walk and math.huge or now + 5, spawnAtLaunch = true, walk = walk or nil,
                 deadline = now + PREP_MAX_SEC, calledAt = now, members = {}, team = {}, def = def, mobId = mobId,
                 ally = 0, minSize = 1, force = true, organiser = ids[1], order = {},
                 spot = { x = t.x, y = t.y, z = t.z } }
    local names = {}
    for _, id in ipairs(ids) do
        local b    = GetPlayerByID(id)
        local info = b and GetBotJobInfo(id)
        if info then
            -- Its proper sub for the job (levelled - worldbots_jobs.lua), or the
            -- one asked for: changed at a Mog House as for a real call (a job
            -- change only works there), then it's taken to the spawn.
            -- Its main as asked for (one it has levelled), else the one it's on.
            local main = (mains and mains[id] and (info.levels[mains[id]] or 0) > 0) and mains[id] or info.mainJob
            local want = (subs and subs[id]) or xi.worldbots.jobs.levelledSub(id, main, nil)
            if xi.worldbots.testers and xi.worldbots.testers.is(id) and not (subs and subs[id]) then
                want = info.subJob -- (a tester goes as it's set up: it doesn't change jobs by itself)
            end
            if want == 0 then
                want = info.subJob
            end
            -- (a tester changes job on the spot: sent to a Mog House to change
            -- like a real call, the /NIN tanks missed the start of Kirin)
            local T = xi.worldbots.testers
            if T and T.is(id) and (main ~= info.mainJob or want ~= info.subJob) and not b:isEngaged() then
                pcall(T.setJobs, b, id, main, want)
            end
            -- (its ninja tools topped up whatever: Testpldb and Testnin, their
            -- jobs unchanged, went to Kirin with no Shihei - no shadows at all)
            if T and T.is(id) and T.giveTools then
                pcall(T.giveTools, b, id)
            end
            local m = { charId = id, main = main, sub = want, role = xi.worldbots.jobs.roleOf(main), ls = lsId,
                        abbr = jobAbbr(main), level = info.levels[main] or 0 }
            ev.members[id] = m
            table.insert(ev.team, m)
            table.insert(ev.order, id)
            endgame.call(id, now, m.main, m.sub)
            freeFromParty(id, now)
            local st = xi.worldbots.internal.getState(id, now)
            if st then
                st.goal, st.travel, st.walk = nil, nil, nil
            end
            -- (Teleported from prepare a few seconds on: a job change reloads
            -- the bot into its zone, which undid a teleport made right after.)
            table.insert(names, b:getName())
        end
    end
    -- A Puppetmaster on a team with no mage healer: its automaton heals
    -- (refitted on arrival - see prepare).
    local mageHealer = false
    for _, m in ipairs(ev.team) do
        mageHealer = mageHealer or HEALER_JOBS[m.abbr] == true
    end
    for _, m in ipairs(ev.team) do
        if m.main == xi.job.PUP and not mageHealer then
            m.autoRole = 'healer'
        end
    end
    endgame.active[lsId] = ev
    logLs(lsId, 'ls_event_called', string.format('(test) %s for %s: %s', xi.worldbots.linkshell.endgameInfo(lsId).name, def.name, table.concat(names, ', ')),
        { kind = ev.kind, key = ev.key, members = #names })
    return string.format('test event: %s - %s brought to its spawn (zone %d), %s leading', def.name, table.concat(names, ', '), xi.zone[def.zone], names[1] or '?')
end

-- A boss's move during a linkshell event (its mob script calls this): kept
-- on the event (ev.skills - what it used, on whom, from what angle) and
-- printed to the map log, so a wipe can be read back.
local SKILL_NAMES = {}
function endgame.noteBossSkill(mob, target, skill, damage, kind)
    if mob == nil or not mob:isMob() then
        return
    end
    local mobId = mob:getID()
    for _, ev in pairs(endgame.active) do
        if ev.mobId == mobId and ev.phase == 'running' then
            local id    = skill:getID()
            local tname = target and target:getName() or '?'
            local angle = 0
            if target then
                angle = math.deg(utils.getAngleDifference(utils.rotationToAngle(mob:getRotPos()),
                    utils.getWorldAngle({ x = mob:getXPos(), y = mob:getYPos(), z = mob:getZPos() },
                                        { x = target:getXPos(), y = target:getYPos(), z = target:getZPos() })))
            end
            ev.skills = ev.skills or {}
            table.insert(ev.skills, { at = GetSystemTime(), id = id, target = tname, angle = angle })
            print(string.format('[boss] %s %s %d -> %s %.0f deg %.0f yalms: %s dmg (boss at %.0f pct)', mob:getName(),
                kind or 'skill', id, tname, angle, target and mob:checkDistance(target) or 0, tostring(damage or '?'), mob:getHPP()))
        end
    end
end

-- !worldbot endgame go <ls>: (testing) a called event started now, with
-- every member alive in its gathering zone (or anywhere, for Dynamis).
function endgame.startNow(lsId, now)
    local ev = endgame.active[lsId]
    if ev == nil or ev.phase ~= 'called' then
        return 'nothing called to start'
    end
    local zone, ready = gatherZone(ev), {}
    for charId in pairs(ev.members) do
        local b = GetPlayerByID(charId)
        if b and not b:isDead() and (zone == nil or b:getZoneID() == zone) then
            table.insert(ready, charId)
        end
    end
    local ok, why = launch(lsId, ev, now, ready)
    if not ok then
        endEvent(lsId, ev, 'called off - ' .. (why or '?'), now)
        return 'could not start: ' .. (why or '?')
    end
    return string.format('started %s with %d', ev.label, #ready)
end

-----------------------------------
-- Holding an NM that doesn't turn (Fafnir, Nidhogg: no_turn) from in front:
-- its target anywhere else draws Spike Flail, which wrecks the fight. Whoever
-- it's attacking keeps to the point in front of its face.
-----------------------------------
local FRONT_YALMS     = 4                -- (its hitbox is about 4.2)
local FRONT_TOLERANCE = math.pi / 6      -- 30 degrees off its facing: move
local FRONT_RETRY_SEC = 1

function endgame.frontTankStep(bot, charId, state, now)
    if bot:isDead() or now < (state.frontAt or 0) then
        return false
    end
    local ev = endgame.eventOf(charId)
    local def = ev and ev.def
    for _, d in ipairs(endgame.NMS) do
        if ev and d.key == ev.key then
            def = d -- (the current definition: an event called before a reload holds an old copy)
        end
    end
    if ev == nil or ev.phase ~= 'running' or not (def and def.frontTank) then
        return false
    end

    -- The NM (or its HQ form), up.
    local hqId = def.hq and zones[xi.zone[def.zone]] and zones[xi.zone[def.zone]].mob[def.hq] or nil
    local mob
    for _, id in ipairs({ ev.mobId, hqId }) do
        local m = id and GetMobByID(id)
        if m and m:isSpawned() and m:isAlive() then
            mob = m
        end
    end
    if mob == nil or mob:getZoneID() ~= bot:getZoneID() then
        return false
    end

    -- Whoever it's attacking (a healer that pulled hate too), and the tanks
    -- fighting it - in front, ready to take it back.
    local victim = mob:getTarget()
    local isVictim = victim ~= nil and victim:getID() == charId
    local m = ev.members[charId]
    local isTank = (m and m.role or xi.worldbots.jobs.roleOf(bot:getMainJob())) == 'tank' and bot:isEngaged() and
        bot:getTarget() ~= nil and bot:getTarget():getID() == mob:getID()
    if not isVictim and not isTank then
        return false
    end

    state.frontAt = now + FRONT_RETRY_SEC
    local facing = utils.rotationToAngle(mob:getRotPos())
    local mobPos = { x = mob:getXPos(), y = mob:getYPos(), z = mob:getZPos() }
    local myPos  = { x = bot:getXPos(), y = bot:getYPos(), z = bot:getZPos() }
    if utils.getAngleDifference(facing, utils.getWorldAngle(mobPos, myPos)) <= FRONT_TOLERANCE then
        return false -- (in front: fight on)
    end

    local spot = utils.getNearPosition(mobPos, FRONT_YALMS, facing)
    WalkBotTo(charId, spot.x, spot.y, spot.z)
    return true
end

-- !worldbot endgame testdyna <ls> <key> <charid ...>: (testing) a Dynamis run
-- for these bots on the jobs they're on - no hourglass, in now, parties of
-- six in the order given (the first of each six leads it; the first leads the
-- alliance).
function endgame.testDynamis(lsId, key, ids, now)
    local d = endgame.DYNAMIS[key]
    if d == nil or #ids == 0 then
        local keys = {}
        for k in pairs(endgame.DYNAMIS) do
            table.insert(keys, k)
        end
        table.sort(keys)
        return 'unknown Dynamis (' .. table.concat(keys, ', ') .. ') or no bots'
    end

    local old = endgame.active[lsId]
    if old then
        endEvent(lsId, old, 'replaced by a test', now)
    end

    local ev = { lsId = lsId, kind = endgame.EVENTS.DYNAMIS, key = 'dynamis', dyna = key, label = d.name, at = now + 10, phase = 'called',
                 deadline = now + PREP_MAX_SEC, calledAt = now, members = {}, team = {}, ally = 0, minSize = 1, force = true,
                 free = true, order = {} }
    local names = {}
    for _, id in ipairs(ids) do
        local b    = GetPlayerByID(id)
        local info = b and GetBotJobInfo(id)
        if info then
            local m = { charId = id, main = info.mainJob, sub = info.subJob, role = xi.worldbots.jobs.roleOf(info.mainJob), ls = lsId,
                        abbr = jobAbbr(info.mainJob), level = info.levels[info.mainJob] or 0 }
            ev.members[id] = m
            table.insert(ev.team, m)
            table.insert(ev.order, id)
            endgame.call(id, ev.at, m.main, m.sub)
            freeFromParty(id, now)
            local st = xi.worldbots.internal.getState(id, now)
            if st then
                st.goal, st.travel, st.walk = nil, nil, nil
            end
            table.insert(names, string.format('%s (%s)', b:getName(), m.abbr))
        end
    end
    if #ev.order == 0 then
        return 'none of them are online'
    end

    endgame.active[lsId] = ev
    logLs(lsId, 'ls_event_called', string.format('(test) %s for %s: %s', xi.worldbots.linkshell.endgameInfo(lsId).name, d.name, table.concat(names, ', ')),
        { kind = ev.kind, key = ev.key, members = #names })
    return string.format('test Dynamis run: %s - %d going in within a minute: %s', d.name, #names, table.concat(names, ', '))
end

-- !worldbot endgame bring <ls> [charid ...]: (testing) every member of the
-- linkshell's event - and these bots, added to it on their current jobs -
-- teleported to its leader (or organiser) and put in its party.
function endgame.bring(lsId, extra, now)
    local ev = endgame.active[lsId]
    if ev == nil then
        return 'no event in hand'
    end

    local leadId = ev.leaderId or ev.organiser
    local lead   = leadId and GetPlayerByID(leadId)
    if lead == nil then
        return 'no leader or organiser to bring them to yet'
    end

    for _, id in ipairs(extra or {}) do
        local info = GetBotJobInfo(id)
        if info and ev.members[id] == nil then
            ev.members[id] = { charId = id, main = info.mainJob, sub = info.subJob, role = xi.worldbots.jobs.roleOf(info.mainJob), ls = lsId }
            endgame.call(id, ev.at, info.mainJob, info.subJob)
        end
    end

    local zone, x, y, z, rot = lead:getZoneID(), lead:getXPos(), lead:getYPos(), lead:getZPos(), lead:getRotPos()
    local moved, names = {}, {}
    for id in pairs(ev.members) do
        local b = GetPlayerByID(id)
        if id ~= leadId and b then
            freeFromParty(id, now)
            local state = xi.worldbots.internal.getState(id, now)
            if state then
                state.goal, state.travel, state.walk = nil, nil, nil
            end
            if b:getZoneID() ~= zone or b:checkDistance(lead) > 15 then
                TeleportBotCharacter(id, zone, x + math.random(-3, 3), y, z + math.random(-3, 3), rot)
            end
            table.insert(moved, id)
            table.insert(names, b:getName())
        end
    end

    return string.format('bringing %d to %s: %s (they join the party as they arrive)', #moved, lead:getName(), table.concat(names, ', '))
end

-- Members not in the leader's party yet (brought, or back from a home point):
-- invited each tick while the event's running.
local function regroup(ev, now)
    local leadId = ev.leaderId
    local lead   = leadId and GetPlayerByID(leadId)
    if lead == nil or ev.kind ~= endgame.EVENTS.NM or now < (ev.formingUntil or 0) then
        return -- (or its alliance is still being formed: endgame.formAllianceFresh)
    end

    -- In an alliance (an HNM's 18): every party in it counts as the leader's.
    local partyLeaders = GetBotAlliance and GetBotAlliance(leadId) or {}
    if #partyLeaders == 0 then
        partyLeaders = { leadId }
    end
    local function inOurs(id)
        for _, l in ipairs(partyLeaders) do
            if id == l or endgame.inPartyOf(id, l) then
                return true
            end
        end
        return false
    end

    local invite = {}
    for id in pairs(ev.members) do
        local b = id ~= leadId and GetPlayerByID(id)
        if b and not b:isDead() and b:getZoneID() == lead:getZoneID() and b:checkDistance(lead) < 50 and not inOurs(id) then
            freeFromParty(id, now)
            table.insert(invite, id)
        end
    end

    -- More than the leader's party holds: into an alliance party with room,
    -- then two or more left over make a party of their own in the alliance.
    if #invite > 0 and (#partyLeaders > 1 or #(GetBotParty(leadId) or {}) + #invite > 6) then
        local left = {}
        -- (each to the party with fewest of its kind - a Bard or Red Mage where
        -- there's no refresher yet, a healer where there's no healer)
        local function kindOf(job)
            local role = xi.worldbots.jobs.roleOf(job)
            return role == 'tank' and 'tank' or role == 'healer' and 'healer' or REFRESHERS[job] and 'refresher' or 'other'
        end
        for _, id in ipairs(invite) do
            local b = GetPlayerByID(id)
            local kind = b and kindOf(b:getMainJob()) or 'other'
            local order = {}
            for _, l in ipairs(partyLeaders) do
                local members, same = GetBotParty(l) or {}, 0
                for _, m in ipairs(members) do
                    same = same + ((kindOf(m.mainJob) == kind) and 1 or 0)
                end
                table.insert(order, { l = l, same = same, size = #members })
            end
            table.sort(order, function(a, b2)
                return a.same < b2.same or (a.same == b2.same and a.size < b2.size)
            end)
            local placed = false
            for _, o in ipairs(order) do
                if not placed and o.size < 6 and FormBotParty(o.l, { id }) > 0 then
                    placed = true
                end
            end
            if not placed then
                table.insert(left, id)
            end
        end
        if #left >= 2 and #partyLeaders < 3 and FormBotAlliance then
            local others = {}
            for i = 2, math.min(6, #left) do
                table.insert(others, left[i])
            end
            if FormBotParty(left[1], others) > 0 then
                FormBotAlliance(leadId, { left[1] })
            end
        end
        xi.worldbots.party.refreshFromEngine(invite, now)
        return
    end

    if #invite > 0 and FormBotParty(leadId, invite) > 0 then
        local ids = { leadId }
        for _, m in ipairs(GetBotParty(leadId) or {}) do
            if m.charId ~= leadId then
                table.insert(ids, m.charId)
            end
        end
        xi.worldbots.party.refreshFromEngine(ids, now)
    end
end
endgame.regroup = regroup

-- !worldbot endgame [ls]: what each linkshell could field and would do.
-- The leader calls off the event in hand and resets: members let go (out of
-- its party), its cooldowns cleared, and a one-off night posted restSec from
-- now with this plan (endgame.PLANS).
function endgame.cancel(lsId, now, restSec, plan)
    local ev = endgame.active[lsId]
    if ev then
        for charId in pairs(ev.members) do
            freeFromParty(charId, now)
            local st = xi.worldbots.internal.peekState(charId)
            if st then
                st.nextGoalCheckAt = nil
            end
        end
        endEvent(lsId, ev, 'called off by the leader', now, restSec)
    end
    endgame.clearEvent(lsId)
    endgame.cooldown[lsId] = {}
    endgame.decideAt[lsId] = now + restSec - PREP_SEC
    SetServerVariable(lsVar(lsId, 'SESS_AT'), now + restSec)
    SetServerVariable(lsVar(lsId, 'SESS_PLAN'), plan or endgame.PLANS.NM)
    posted[lsId] = nil
    postSessions(lsId, now)
    local info = xi.worldbots.linkshell.endgameInfo(lsId)
    if info then
        logLs(lsId, 'ls_session_posted', string.format('%s posted its next endgame night: %s in %d minutes',
            info.name, endgame.PLAN_NAMES[plan or 1] or '?', math.floor(restSec / 60)), { at = now + restSec, plan = plan })
    end
    return string.format('%s: %s; next night %s in %d min', info and info.name or lsId,
        ev and ('called off ' .. ev.label) or 'nothing in hand', endgame.PLAN_NAMES[plan or 1] or '?', math.floor(restSec / 60))
end

function endgame.describe(lsId)
    local lines = {}
    local last = GetServerVariable('WB_LS_NEXT') - 1
    for id = 1, last do
        local info = xi.worldbots.linkshell.endgameInfo(id)
        if info and (lsId == nil or lsId == id) then
            local ev = endgame.active[id]
            local nights = {}
            for _, x in ipairs(endgame.sessions(id, GetSystemTime(), 2)) do
                table.insert(nights, string.format('%s %s%s', os.date('%a %d %H:%M', x.at), endgame.PLAN_NAMES[x.plan] or '?', x.oneOff and ' (one-off)' or ''))
            end
            table.insert(lines, string.format('%s nights: %s', info.name, #nights > 0 and table.concat(nights, ', ') or 'none'))
            if ev then
                table.insert(lines, string.format('%s: %s %s (%s)', info.name, ev.phase, ev.label, ev.phase == 'called' and ('starts in ' .. math.max(0, ev.at - GetSystemTime()) .. 's') or 'running'))
                for charId, m in pairs(ev.members) do
                    local b = GetPlayerByID(charId)
                    table.insert(lines, string.format('  %s: %s%s, %s, %s%s', b and b:getName() or tostring(charId),
                        xi.job and m.main and (({ [0] = '?' })[m.main] or tostring(m.main)) or '?', m.role and (' ' .. m.role) or '',
                        isReady(charId, m) and 'ready' or 'not ready',
                        b and (ev.def and b:getZoneID() == ev.def.zone and 'in zone' or ('zone ' .. b:getZoneID())) or 'offline',
                        b and ev.def and ev.def.zone == b:getZoneID() and isGathered(b, charId, ev, ev.def.zone) and ', gathered' or ''))
                end
            else
                local list, n = options(id, GetSystemTime())
                local best = list[1]
                local who = {}
                if best == nil and (n or 0) > 0 then
                    for _, c in ipairs(candidates(id, endgame.ENDGAME_LEVEL, GetSystemTime())) do
                        local jobsList = {}
                        for _, o in ipairs(c.options) do
                            table.insert(jobsList, o.abbr .. o.level)
                        end
                        table.insert(who, string.format('%s[%s]', c.bot:getName(), table.concat(jobsList, '/')))
                    end
                end
                table.insert(lines, string.format('%s: %d can field; %s%s', info.name, n or 0,
                    best and string.format('would do %s (%d members, score %d)', best.label, #best.team, best.score) or 'nothing it can run',
                    #who > 0 and (' - ' .. table.concat(who, ' ')) or ''))
                if best and lsId then
                    local team = {}
                    for _, m in ipairs(best.team) do
                        local b = GetPlayerByID(m.charId)
                        table.insert(team, string.format('%s %s/%s %s%s', b and b:getName() or m.charId, jobAbbr(m.main), m.sub ~= 0 and jobAbbr(m.sub) or '-',
                            m.role or '?', m.heals and '+heals' or ''))
                    end
                    table.insert(lines, '  team: ' .. table.concat(team, ', '))
                end
            end
        end
    end

    return lines
end

function endgame.manage(now)
    if now < nextManageAt or xi.worldbots.linkshell == nil then
        return
    end

    nextManageAt = now + MANAGE_SEC
    local last = GetServerVariable('WB_LS_NEXT') - 1
    for lsId = 1, last do
        if xi.worldbots.linkshell.endgameInfo(lsId) then
            markHnms(lsId, now)
            endgame.alliesOf(lsId) -- (refreshes the alliances while leaders are online)
        end
    end
end

return endgame
