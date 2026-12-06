-----------------------------------
-- xi.worldbots.lifecycle - the world's turnover (2026-11-27).
--
-- Newbies: NEWBIES_PER_DAY new level-1 bots a day, spread out, in a random
-- nation's starting city - so there's always somebody new on the road.
--
-- Sleep: when a bot outside the HNM scene logs off, now and then it's away
-- for a while - 8 to 72 hours, not the usual few - and the engine won't
-- bring it back early to fill a gap (world_bots.sleep_until). The HNM crowd
-- (endgame linkshell members), sponsor-held bots and the season's static
-- bots never sleep. Levelled bots come back sooner, and often for the
-- weekend; friends logging on can still call one in (relations.callFriends
-- logs it straight in).
--
-- The online count itself: map.WORLDBOTS_POPULATION (600) swinging by
-- WORLDBOTS_POPULATION_VARIANCE (10%) through the day, never over
-- WORLDBOTS_POPULATION_MAX (660) - botutils.cpp populationTarget.
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.lifecycle = xi.worldbots.lifecycle or {}

local L = xi.worldbots.lifecycle

local NEWBIES_PER_DAY  = 10
local SLEEP_CHANCE     = 0.35   -- a log-off that turns into a long break
local SLEEP_MIN_H      = 8
local SLEEP_MAX_H      = 72
local WEEKEND_LEVEL    = 50     -- from here a break often runs to the weekend...
local WEEKEND_CHANCE   = 0.35
local WEEKEND_HOUR     = 18     -- ...back on Friday evening, its time
local TICK_SEC         = 60

local CITIES =
{
    { 'SOUTHERN_SAN_DORIA', 'NORTHERN_SAN_DORIA', 'PORT_SAN_DORIA' },
    { 'BASTOK_MINES', 'BASTOK_MARKETS', 'PORT_BASTOK' },
    { 'WINDURST_WATERS', 'PORT_WINDURST', 'WINDURST_WOODS' },
}
local BASIC_JOBS = { 1, 2, 3, 4, 5, 6 }

-- Never sleeps: the HNM crowd, a sponsor holding it online, the season's
-- static bots (WB_STATIC_<id>, the pre-season rewards - tools/web_creator/preseason.py).
function L.staysAwake(bot, charId)
    if xi.worldbots.linkshell and xi.worldbots.linkshell.endgameOf and xi.worldbots.linkshell.endgameOf(charId) ~= 0 then
        return true
    end
    -- (WB_STATIC_<id>: kept for season 1 - the website's preseason.py writes it)
    if bot:getCharVar('WB_S_HOLD') ~= 0 or GetServerVariable('WB_STATIC_' .. charId) ~= 0 then
        return true
    end
    return false
end

-- A long break for this log-off: seconds, or nil (the usual few hours).
function L.sleepFor(bot, charId, now)
    if L.staysAwake(bot, charId) or math.random() >= SLEEP_CHANCE then
        return nil
    end

    local level = bot:getMainLvl()
    local lo, hi = SLEEP_MIN_H, SLEEP_MAX_H
    if level >= 60 then
        hi = 36 -- (a levelled player doesn't stay away as long)
    elseif level < 30 then
        lo = 12
    end
    local sec = math.random(lo * 3600, hi * 3600)

    -- Back for the weekend: a break ending Monday-Thursday runs on to
    -- Friday evening its time.
    if level >= WEEKEND_LEVEL and math.random() < WEEKEND_CHANCE then
        local wake = now + sec
        local wday = tonumber(os.date('%w', wake)) -- 0 = Sunday
        if wday >= 1 and wday <= 4 then
            local offset = xi.worldbots.tz and xi.worldbots.tz.of and xi.worldbots.tz.of(charId) or 0
            local d      = os.date('*t', wake)
            local friday = os.time({ year = d.year, month = d.month, day = d.day + (5 - wday), hour = (WEEKEND_HOUR - offset) % 24, min = math.random(0, 59), sec = 0 })
            if friday - now >= lo * 3600 then
                sec = friday - now
            end
        end
    end
    return sec
end

-- At a log-off (worldbots_session.lua logOff): its time away - a long
-- break now and then - and whether it's asleep. Returns the offline seconds.
function L.onLogOff(bot, charId, now, offline)
    local sleep = L.sleepFor(bot, charId, now)
    if sleep and sleep > offline then
        if SetBotSleep then
            SetBotSleep(charId, now + sleep)
        end
        xi.worldbots.log.event(bot, xi.worldbots.log.DETAIL, 'lifecycle', 'sleeping',
            string.format('%s is taking a break - back in about %d hours', bot:getName(), math.floor(sleep / 3600 + 0.5)),
            { hours = math.floor(sleep / 3600 + 0.5) })
        return sleep
    end
    if SetBotSleep then
        SetBotSleep(charId, 0)
    end
    return offline
end

-----------------------------------
-- Newbies
-----------------------------------
function L.createNewbie()
    local names = xi.worldbotsNames
    if names == nil or CreateBotCharacter == nil then
        return 0
    end

    local nation = math.random(1, #CITIES)
    local cities = CITIES[nation]
    local zoneId = xi.zone[cities[math.random(1, #cities)]]
    local race, face = math.random(1, 8), math.random(0, 15)
    local job, size  = BASIC_JOBS[math.random(#BASIC_JOBS)], math.random(0, 2)

    for _, name in ipairs(names.candidates(12, names.raceGender(race))) do
        local look = names.look(name) or {}
        local r    = look.race or race
        if look.race == nil and look.gender and names.raceGender(r) ~= look.gender then
            repeat
                r = math.random(1, 8)
            until names.raceGender(r) == look.gender
        end
        local charId = CreateBotCharacter(zoneId, 0, 0, 0, math.random(0, 255), r, look.face or face, name, job, look.size or size)
        if charId ~= 0 then
            QueueBotLogin(charId) -- (logged in a few at a time, as there's room)
            return charId
        end
    end
    return 0
end

-- Kept online by its sponsor (WB_S_HOLD) but not here - a server restart, or
-- a log-off before it was held: logged straight back in, population full or
-- not, whatever break it was on. (Kalgrove, 2026-12-06: kept online in the
-- middle of a 42-hour break, it was gone again at every restart - the engine
-- leaves a sleeping bot out.) Read a few resting bots at a time.
L.HELD_STEP_SEC  = 5
L.HELD_PER_STEP  = 25
L.HELD_CYCLE_SEC = 3 * 60
function L.bringHeldBack(now)
    if now < (L._heldAt or 0) or SpawnBotCharacter == nil or GetCharVar == nil then
        return
    end
    L._heldAt = now + L.HELD_STEP_SEC

    if L._heldList == nil then
        L._heldList, L._heldNext = {}, now + L.HELD_CYCLE_SEC
        for _, b in ipairs(GetBotList()) do
            if b.active and not b.spawned then
                table.insert(L._heldList, b.charId)
            end
        end
    end

    for _ = 1, L.HELD_PER_STEP do
        local charId = table.remove(L._heldList)
        if charId == nil then
            L._heldList, L._heldAt = nil, math.max(L._heldAt, L._heldNext)
            return
        end
        if GetPlayerByID(charId) == nil and GetCharVar(charId, 'WB_S_HOLD') > 0 and xi.worldbots.campaign.holdRoom(now) then
            SetBotSleep(charId, 0)
            local bot = SpawnBotCharacter(charId)
            if bot then
                xi.worldbots.campaign.forgetHoldCache()
                xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'lifecycle', 'logged_on', string.format('%s logged on', bot:getName()), { held = true })
            end
            return -- (one at a time)
        end
    end
end

function L.tick(now)
    L.bringHeldBack(now)
    if now < (L._at or 0) then
        return
    end
    L._at = now + TICK_SEC

    -- Newbies, spread out over the day (persisted across restarts).
    local nextAt = GetServerVariable('WB_NEWBIE_NEXT')
    local gap    = 86400 / NEWBIES_PER_DAY
    if nextAt == 0 then
        SetServerVariable('WB_NEWBIE_NEXT', now + math.random(0, math.floor(gap)))
    elseif now >= nextAt then
        SetServerVariable('WB_NEWBIE_NEXT', now + math.floor(gap * (0.5 + math.random())))
        local id = L.createNewbie()
        print(string.format('[lifecycle] a newbie arrived: charid %d', id))
    end
end

return L
