-----------------------------------
-- xi.worldbots.tz - where in the world a bot plays from (2026-11-27).
--
-- Every bot has a home timezone, an offset in hours from the server clock
-- (the server runs on UK time). Its sessions cluster in its own evening
-- (worldbots_session.lua), so the world's crowd moves round the clock: EU in
-- the UK evening, NA overnight, JP in the UK morning and afternoon.
--   EU 40% (UK +0 / +1)   NA 25% (-5..-8)   JP 25% (+9)   other 10%
-- Fixed per bot - worked out from its id, nothing stored.
--
-- A linkshell takes the timezone most of its members play in, and raids in
-- a window of its evening - 4 to 6 hours, two or three events a night
-- (worldbots_endgame.lua sessions). GrandCompass-style EU shells raid in the
-- UK evening, NA shells in the UK small hours.
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.tz = xi.worldbots.tz or {}

local tz = xi.worldbots.tz

local NA    = { -5, -6, -7, -8 }
local OTHER = { 10, 8, -3, 3, 11, 5 } -- (Australia, SE Asia, South America, Gulf, NZ, India)

-- 0..1, the same every time for this id and salt.
local function roll(id, salt)
    local x = math.sin(id * 12.9898 + salt * 78.233) * 43758.5453
    return x - math.floor(x)
end

function tz.of(charId)
    local r = roll(charId, 1)
    if r < 0.40 then
        return roll(charId, 2) < 0.6 and 0 or 1
    elseif r < 0.65 then
        return NA[1 + math.floor(roll(charId, 3) * #NA)]
    elseif r < 0.90 then
        return 9
    end
    return OTHER[1 + math.floor(roll(charId, 4) * #OTHER)]
end

function tz.region(offset)
    if offset >= 0 and offset <= 3 then
        return 'EU'
    elseif offset >= -8 and offset <= -5 then
        return 'NA'
    elseif offset >= 8 and offset <= 11 then
        return 'JP'
    end
    return 'other'
end

-- Its local hour (0-23) at server time t (now if nil).
function tz.localHour(charId, t)
    return (tonumber(os.date('%H', t or os.time())) + tz.of(charId)) % 24
end

-----------------------------------
-- Linkshells
-----------------------------------
-- Balanced round-the-clock raid spheres with deliberate overlap between
-- shells in each sphere (so HNM claim rivalries stay lively) while keeping
-- endgame activity running throughout the entire 24-hour day (including the
-- 04:30-09:30 UTC/UK early-morning window via Pacific/Oceania spheres).
-- (Previously computed from member plurality, which collapsed every shell
-- into EU because EU is 40% of all bots.)
local LS_SPHERES = { 0, -5, 9, 1, -8, -11, 3, -10 }

function tz.ofLinkshell(lsId)
    if lsId == nil or lsId <= 0 then
        return 0
    end
    return LS_SPHERES[((lsId - 32) % #LS_SPHERES) + 1]
end

-- Its raid window: start (server hour, may be fractional), length in hours,
-- and its timezone offset. Starts 17:00-20:00 its time, 4-6 hours long.
function tz.windowOf(lsId)
    local offset = tz.ofLinkshell(lsId)
    local startLocal = 17 + math.floor(roll(lsId, 7) * 4)  -- 17..20
    local length     = 4 + math.floor(roll(lsId, 8) * 3)   -- 4..6
    return (startLocal - offset) % 24, length, offset
end

-- Is server time t inside (or within slack seconds before) its window?
function tz.inWindow(lsId, t, slack)
    local start, length = tz.windowOf(lsId)
    local d = os.date('*t', t)
    local hourNow = d.hour + d.min / 60
    local into = (hourNow - start + (slack or 0) / 3600) % 24
    return into <= length + (slack or 0) / 3600
end

return tz
