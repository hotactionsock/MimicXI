-----------------------------------
-- Endgame fight strategy: how a linkshell's team fights a boss (an endgame
-- NM - an HNM's alliance or a party on a tough NM; worldbots_endgame.lua).
--
-- Methodical, the way a linkshell learns to take a boss on:
--   - The tanks take hate and hold it, from the front: they engage at once,
--     Provoke whenever it's ready and Flash when it slips. A boss that doesn't
--     turn (Fafnir, Nidhogg: no_turn) uses Spike Flail on a target anywhere
--     but in front - whoever it's on is kept at its face.
--   - Damage dealers let the tank have it first: out of reach until a tank has
--     held it for OPEN_SEC, then from behind (SetBotFlank) - its frontal
--     mobskills (breath, cones) hit only the tank. A wyrm (def.flanks) hits
--     everything behind it too (Spike Flail): its sides instead. No weapon skills while a
--     non-tank has hate.
--   - Healers, supports and casters don't melee it (every hit feeds it TP for
--     its next move): they stand behind it at range, spread out, and cast.
--   - Mages are economical: nukes only once the tank's hate is settled, with
--     MP to spare, and not back to back; a caster with nothing to do rests.
--
-- A boss's own rules ride on its endgame.NMS entry (frontTank...).
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.strategy = xi.worldbots.strategy or {}

local strategy = xi.worldbots.strategy

local OPEN_SEC          = 6     -- a tank holds it this long before the damage dealers start
local NUKE_SETTLE_SEC   = 15    -- ...and this long before nukes
local NUKE_MIN_MPP      = 50    -- nukes only with this much MP
local NUKE_SPACING_SEC  = 12    -- a nuker's nukes at most this often
local HOLD_RANGE        = 9     -- damage dealers' stand-off until the tank has it
local CASTER_RANGE      = 14    -- healers, supports and casters: never in melee
local REAR_YALMS        = 13    -- casters stand this far behind it
local REAR_ARC          = math.pi / 3     -- within 60 degrees of straight behind is "behind"
local REAR_MIN, REAR_MAX = 9, 19
local FRONT_YALMS       = 4
local FRONT_TOLERANCE   = math.pi / 6     -- 30 degrees off its facing: move
local FLANK_REFRESH_SEC = 3
local POSITION_SEC      = 2
-- A breather (def.soak/cautious bosses - King Behemoth enrages only after an
-- hour, so time is cheap): when the tanks' or healers' MP runs low the damage
-- dealers stop and the healers who aren't needed rest, till they're back up.
-- (Both Paladins ran dry eight minutes in: no Flash, no cures, hate gone.)
local BREATHER_TANK_MPP   = 35  -- tanks' average MP below this...
local BREATHER_HEALER_MPP = 30  -- ...or healers' below this: breather
local BREATHER_TANK_OK    = 60  -- over when tanks are back above this...
local BREATHER_HEALER_OK  = 50  -- ...and healers above this (the tank's own healers never rest: an average of 60 never came)
local BREATHER_MAX_SEC    = 240 -- ...or after this long, whatever the MP
local BREATHER_FINISH_HPP = 10  -- the boss under this: no breather, finish it
local BREATHER_REST_MPP   = 80  -- a healer rests in it below this, if not needed
local REST_BELOW_MPP    = 50
local REST_UNTIL_MPP    = 95
local FLASH_EVERY_SEC   = 12
-- Hate control (GetMobHate: CE + VE against the top of its list): a damage
-- dealer or caster eases off before it takes the boss from the tank.
local HATE_NO_WS        = 0.70  -- no weapon skills (or nukes) at this share of the tank's hate...
local HATE_NO_NUKE_WYRM = 0.60  -- ...nukes stop sooner on a boss that turns on whoever has it (a wyrm)
local HATE_BACK_OFF     = 0.85  -- ...and out of reach for a while at this
-- A wyrm (def.flanks): sooner - a damage dealer with its hate is a Spike Flail
-- on everyone within 30 yalms of it.
local HATE_NO_WS_WYRM    = 0.55
local HATE_BACK_OFF_WYRM = 0.70
-- Its last quarter (more TP moves - Horrid Roar knocking hate off the tank
-- and the boss swinging round to whoever has it: Spike Flail on the lot at
-- 24%): everyone eases off sooner, and the tank Flashes more often.
local WEAK_CLEAR         = 28   -- raised and weak: this far from the boss and whoever it's on, then rest
local OPENING_BLAST_SEC  = 20   -- (def.tankBlast) the group holds back this long at most, for its first one
local OPENING_CLEAR      = 30   -- ...this far from the tank
local LOW_HPP            = 25
local HATE_NO_WS_LOW     = 0.45 -- (of the main tank's hate - one weapon skill can add 8,000)
local HATE_BACK_OFF_LOW  = 0.75
local FLASH_EVERY_LOW    = 6
-- A turn of its facing this big (256ths of a circle - about 20 degrees):
-- everyone's stance refreshed at once, not when it next came round.
local TURN_UNITS         = 14
local BACK_OFF_SEC      = 6

strategy.nukeAt = strategy.nukeAt or {}
strategy.easeUntil = strategy.easeUntil or {} -- charId -> backing off until

-- This bot's hate as a share of the tank's (or whoever's top), on the boss:
-- 0..1+ (nil: no reading).
-- Its hate as a share of the main tank's (King Behemoth: against the top of
-- the list instead, once the damage dealers had passed the tank each one
-- compared itself with another damage dealer, saw it was below, and kept
-- swinging - five of them on 13-17k, the tank on 12k, it bounced between
-- them). Over 1 when it's past the tank; 1 if it's who the boss is on.
local mainTank -- (below)
local function hateShare(f, charId)
    if GetMobHate == nil then
        return nil
    end
    local mobId = f.mob:getID()
    local h = GetMobHate(mobId, charId)
    if h == nil then
        return nil
    end
    if f.victimId == charId or h.topId == charId then
        return math.max(1, h.top > 0 and h.mine / h.top or 1)
    end
    -- (against the tank with the most - whichever tank is holding it; the
    -- main tank alone, on less, held the damage dealers back for nothing)
    local best = 0
    for _, m in ipairs(f.ev.team or {}) do
        if m.role == 'tank' and m.charId ~= charId then
            local t = GetMobHate(mobId, m.charId)
            if t and t.mine > best then
                best = t.mine
            end
        end
    end
    if best > 0 then
        return h.mine / best
    elseif mainTank(f) then
        return h.mine > 0 and 1 or 0
    end
    if h.top <= 0 then
        return nil
    end
    return h.mine / h.top
end
strategy.hateShare = hateShare

-- The main tank: the first tank of the team, alive and in the fight. The
-- others stand in front too, but leave Provoke to it unless a non-tank has hate.
mainTank = function(f)
    for _, m in ipairs(f.ev.team or {}) do
        local b = m.role == 'tank' and GetPlayerByID(m.charId)
        if b and not b:isDead() and b:getZoneID() == f.mob:getZoneID() and b:checkDistance(f.mob) < 30 then
            return m.charId
        end
    end
    return nil
end

local function endgame()
    return xi.worldbots.endgame
end

local function roleOf(ev, charId)
    local m = ev.members and ev.members[charId]
    if m and m.role then
        return m.role
    end
    local bot = GetPlayerByID(charId)
    return bot and xi.worldbots.jobs.roleOf(bot:getMainJob()) or 'damage'
end

-- A pure caster (BLM, SCH, SMN, WHM...) or a shooter: fights from range.
-- A boss whose big area move lands round its target - nearly always the
-- main tank (King Behemoth's Meteor, def.tankBlast = its radius): the
-- damage dealers who fight from range stand straight behind it, the boss
-- between them and the tank, at their furthest range - out of the blast,
-- out of its front cones and well past its tail (Kick Out reaches 10).
-- Melee, healers and supports can't be that far from the tank: they soak it.
local KITE_RANGE_FOR_RANGE = 17 -- (the kiter's range - KITE_RANGE, below)
local CLEAR_CASTER_MAX = 20   -- spell range from the boss
local CLEAR_RANGED_MAX = 23   -- a bow or gun's
local CLEAR_MIN        = 12   -- never closer than this behind it
local HEALER_REACH     = 19   -- a healer this far from the tank at most (cure range)
local function clearOfBlast(f, bot, role)
    if not (f.def.tankBlast and role == 'damage') then
        return false
    end
    local job = bot:getMainJob()
    return job == xi.job.BLM or job == xi.job.SCH or job == xi.job.SMN or job == xi.job.GEO or
        job == xi.job.RNG or job == xi.job.COR
end
local function clearDistance(f, bot)
    local job  = bot:getMainJob()
    local max  = (job == xi.job.RNG or job == xi.job.COR) and CLEAR_RANGED_MAX or CLEAR_CASTER_MAX
    local tank = (f.victimTank or f.def.kite) and f.victimId ~= 0 and GetPlayerByID(f.victimId)
    local tankDist = tank and tank:checkDistance(f.mob) or 5
    return math.max(CLEAR_MIN, math.min(max, f.def.tankBlast + 1 - tankDist))
end

-- Straight across the boss from the tank (as an angle from its facing): the
-- furthest from the blast round the tank it can stand at its range - behind
-- its facing only works with the tank square in front (Testrng 19 behind,
-- Testpld 60 off its facing: 23 apart, inside Meteor).
local function oppositeTank(f, charId)
    local tank = f.victimTank and GetPlayerByID(f.victimId) or nil
    local spread = ((charId % 5) - 2) * 0.05
    if tank == nil or f.def.rearGroup then -- (rearGroup: behind its facing - see placeAngle)
        return math.pi + spread
    end
    local mobPos = { x = f.mob:getXPos(), y = f.mob:getYPos(), z = f.mob:getZPos() }
    local facing = utils.rotationToAngle(f.mob:getRotPos())
    local at = utils.getWorldAngle(mobPos, { x = tank:getXPos(), y = tank:getYPos(), z = tank:getZPos() })
    return ((at - facing) + math.pi + spread) % (2 * math.pi)
end

local function rangedFighter(bot)
    local job = bot:getMainJob()
    return job == xi.job.BLM or job == xi.job.SCH or job == xi.job.SMN or job == xi.job.WHM or
        job == xi.job.GEO or job == xi.job.RNG
end

local function currentDef(ev)
    local def = ev.def
    for _, d in ipairs(endgame().NMS or {}) do
        if d.key == ev.key then
            def = d -- (an event called before a reload holds an old copy)
        end
    end
    return def
end

-- The fight this bot is in, worked out once a second per event:
-- { ev, def, mob, victimId, victimTank, secureFor } - or nil.
function strategy.fightOf(charId, now)
    local eg = endgame()
    local ev = eg and eg.eventOf and eg.eventOf(charId)
    if ev == nil or ev.phase ~= 'running' or ev.kind ~= eg.EVENTS.NM then
        return nil
    end
    if ev.stratAt == now then
        return ev.strat
    end
    ev.stratAt, ev.strat = now, nil

    local def = currentDef(ev)
    if def == nil then
        return nil
    end
    local ids = zones[xi.zone[def.zone]] and zones[xi.zone[def.zone]].mob or {}
    local hqId = def.hq and ids[def.hq] or nil
    local mob
    for _, id in ipairs({ ev.mobId, hqId }) do
        local m = id and GetMobByID(id)
        if m and m:isSpawned() and m:isAlive() then
            mob = m
        end
    end
    if mob == nil or not mob:isEngaged() then
        ev.holdSince = nil
        return nil
    end

    local victim   = mob:getTarget()
    local victimId = victim and victim:getID() or 0

    -- (temporary: its hate list every 6s, for the tanking work)
    if now >= (ev.hateLogAt or 0) and mob.getEnmityList then
        ev.hateLogAt = now + 6
        local ok, list = pcall(function() return mob:getEnmityList() end)
        if ok and list then
            local rows = {}
            for _, e in pairs(list) do
                if e.entity then
                    table.insert(rows, { n = e.entity:getName(), ce = e.ce or 0, ve = e.ve or 0 })
                end
            end
            table.sort(rows, function(a, b) return a.ce + a.ve > b.ce + b.ve end)
            local out = {}
            for i = 1, math.min(6, #rows) do
                table.insert(out, string.format('%s %d/%d', rows[i].n, rows[i].ce, rows[i].ve))
            end
            print(string.format('[hate] %s on %s (%d pct): %s', mob:getName(), victim and victim:getName() or '-', mob:getHPP(), table.concat(out, ', ')))
        end
    end
    local tank     = victimId ~= 0 and roleOf(ev, victimId) == 'tank'
    if tank then
        ev.holdSince = ev.holdSince or now
        if now - ev.holdSince >= OPEN_SEC then
            ev.opened = true -- (the tank's had it: the fight is open for good)
        end
    else
        ev.holdSince = nil
    end

    local rot = mob:getRotPos()
    if ev.lastRot then
        local d = math.abs(rot - ev.lastRot) % 256
        if math.min(d, 256 - d) >= TURN_UNITS then
            ev.turnedAt = now
        end
    end
    ev.lastRot = rot

    -- Casting at someone (King Behemoth's Meteor: an area round its target):
    -- who, for the dodge (def.dodgeCast).
    local castTarget = nil
    if def.dodgeCast then
        local act = mob:getCurrentAction()
        local cat = xi.action.category or {}
        if act == (cat.MAGIC_CASTING or 30) or act == (cat.MAGIC_START or 8) then
            -- Whoever it was on when the cast started: a spell's target is set
            -- then (its attack target changed mid-Meteor - Testpldb stopped
            -- running, the Monk ran instead, Meteor took 18 with Testpldb).
            if ev.castLock == nil then
                ev.castLock = victimId ~= 0 and victimId or nil
            end
            castTarget = ev.castLock
        else
            ev.castLock = nil
        end
    end

    -- Its opening blast (King Behemoth: Meteor ~8s after the pull - three
    -- tanks dead with the group still forming round them): done once a cast
    -- has been seen and has ended, or OPENING_BLAST_SEC in.
    ev.fightFrom = ev.fightFrom or now
    if def.tankBlast and not ev.firstBlastDone then
        if castTarget then
            ev.blastSeen = true
        elseif ev.blastSeen or now - ev.fightFrom >= OPENING_BLAST_SEC then
            ev.firstBlastDone = true
        end
    end

    if def.soak or def.cautious then
        local tSum, tN, hSum, hN = 0, 0, 0, 0
        for _, m in ipairs(ev.team or {}) do
            local b = GetPlayerByID(m.charId)
            if b and not b:isDead() and b:getMaxMP() > 0 and b:getZoneID() == mob:getZoneID() then
                if m.role == 'tank' then
                    tSum, tN = tSum + b:getMPP(), tN + 1
                elseif m.role == 'healer' then
                    hSum, hN = hSum + b:getMPP(), hN + 1
                end
            end
        end
        local tMpp = tN > 0 and tSum / tN or 100
        local hMpp = hN > 0 and hSum / hN or 100
        -- (nearly dead: no breather - push it over; one already on ends)
        if mob:getHPP() < BREATHER_FINISH_HPP then
            tMpp, hMpp = 100, 100
        end
        if ev.breather and ev.breatherFrom == nil then
            ev.breatherFrom = now - BREATHER_MAX_SEC -- (one begun before a reload: its time is up)
        end
        if not ev.breather and (tMpp < BREATHER_TANK_MPP or hMpp < BREATHER_HEALER_MPP) and now >= (ev.breatherAgainAt or 0) then
            ev.breather, ev.breatherFrom = true, now
            print(string.format('[boss] %s: breather (tanks %d pct MP, healers %d pct)', mob:getName(), tMpp, hMpp))
        elseif ev.breather and ((tMpp >= BREATHER_TANK_OK and hMpp >= BREATHER_HEALER_OK) or now - (ev.breatherFrom or now) >= BREATHER_MAX_SEC) then
            ev.breather = false
            ev.breatherAgainAt = now + 60 -- (a minute's fighting at least before the next)
            print(string.format('[boss] %s: breather over after %ds (tanks %d pct MP, healers %d pct)', mob:getName(), now - (ev.breatherFrom or now), tMpp, hMpp))
        elseif ev.breather and now >= (ev.breatherLogAt or 0) then
            ev.breatherLogAt = now + 30
            print(string.format('[boss] %s: in a breather %ds (tanks %d pct MP, healers %d pct)', mob:getName(), now - (ev.breatherFrom or now), tMpp, hMpp))
        end
    end

    ev.strat = { ev = ev, def = def, mob = mob, victimId = victimId, victimTank = tank, breather = ev.breather == true,
                 waitBlast = def.tankBlast ~= nil and not ev.firstBlastDone,
                 secureFor = tank and (now - ev.holdSince) or -1, opened = ev.opened,
                 low = mob:getHPP() < LOW_HPP or def.cautious == true, turnedAt = ev.turnedAt, castTarget = castTarget }
    return ev.strat
end

-- Which tank this healer looks after first: healers shared round the living
-- tanks, the one the boss is on first (so it gets two when there are more
-- healers than tanks). nil: no tank, or not a healer in a boss fight.
function strategy.assignedTank(charId)
    local f = strategy.fightOf(charId, GetSystemTime())
    if f == nil then
        return nil
    end
    local healers, tanks = {}, {}
    for _, m in ipairs(f.ev.team or {}) do
        local b = GetPlayerByID(m.charId)
        if b and not b:isDead() and b:getZoneID() == f.mob:getZoneID() then
            if m.role == 'healer' then
                table.insert(healers, m.charId)
            elseif m.role == 'tank' then
                table.insert(tanks, m.charId)
            end
        end
    end
    if #tanks == 0 then
        return nil
    end
    table.sort(tanks, function(a, b)
        if (a == f.victimId) ~= (b == f.victimId) then
            return a == f.victimId
        end
        return a < b
    end)
    table.sort(healers)
    for i, id in ipairs(healers) do
        if id == charId then
            return tanks[((i - 1) % #tanks) + 1]
        end
    end
    return nil
end

-- A boss fight whose area damage has to be soaked (def.soak - Meteor):
-- healers keep everyone near full and Shell on them.
-- Only once the tank has held it (f.opened): Shell round everyone and
-- Curagas at the pull gave Testwhmb King Behemoth in seconds.
function strategy.soakFight(charId)
    local f = strategy.fightOf(charId, GetSystemTime())
    return f ~= nil and f.def.soak == true and f.opened == true
end

-- In a breather (MP running low - see fightOf): and is the boss on a tank?
function strategy.breatherOf(charId)
    local f = strategy.fightOf(charId, GetSystemTime())
    if f == nil or not f.breather then
        return false, true
    end
    return true, f.victimTank == true
end

function strategy.inFight(charId)
    return strategy.fightOf(charId, GetSystemTime()) ~= nil
end

local function angleOff(mob, bot)
    local facing = utils.rotationToAngle(mob:getRotPos())
    local at = utils.getWorldAngle({ x = mob:getXPos(), y = mob:getYPos(), z = mob:getZPos() },
                                   { x = bot:getXPos(), y = bot:getYPos(), z = bot:getZPos() })
    return utils.getAngleDifference(facing, at), facing
end

local function toFront(bot, charId, mob, frontDeg)
    local off, facing = angleOff(mob, bot)
    local want = math.rad(frontDeg or 0)
    if math.abs(off - want) <= FRONT_TOLERANCE then
        return false
    end
    local side = (charId % 2 == 0) and 1 or -1
    local spot = utils.getNearPosition({ x = mob:getXPos(), y = mob:getYPos(), z = mob:getZPos() }, FRONT_YALMS, facing + side * want)
    WalkBotTo(charId, spot.x, spot.y, spot.z)
    return true
end

-- Where round a boss a non-tank stands, as an angle from its facing
-- (radians): behind it - or, for a wyrm (Spike Flail hits everything behind
-- it: def.flanks), on its sides, half one side and half the other.
local function standAngle(def, charId)
    if def.flanks then
        -- 75 degrees, not 90: outside its breath cone (45), and still in its
        -- front half - whoever stands there and pulls hate doesn't draw
        -- Spike Flail (that needs its target at 90 or more).
        local side = math.rad(75)
        return (charId % 2 == 0) and side or -side
    end
    return math.pi
end

-- At range at its stand angle, each in its own place (spread so one AoE
-- doesn't take them all).
local function toRange(bot, charId, mob, angle, yalms)
    local _, facing = angleOff(mob, bot)
    local mobPos = { x = mob:getXPos(), y = mob:getYPos(), z = mob:getZPos() }
    local want   = facing + angle
    local at     = utils.getWorldAngle(mobPos, { x = bot:getXPos(), y = bot:getYPos(), z = bot:getZPos() })
    local dist   = bot:checkDistance(mob)
    local lo, hi = REAR_MIN, REAR_MAX
    if yalms then
        lo, hi = yalms - 2, yalms + 1.5
    end
    if utils.getAngleDifference(want % (2 * math.pi), at) <= (yalms and REAR_ARC / 3 or REAR_ARC) and dist >= lo and dist <= hi then
        return false
    end
    local spread = ((charId % 7) - 3) * (yalms and 0.05 or 0.12) -- (about -20 to +20 degrees; tight when clear of a blast)
    local spot = utils.getNearPosition(mobPos, yalms or REAR_YALMS, want + spread)
    WalkBotTo(charId, spot.x, spot.y, spot.z)
    return true
end

-- Its stand-off range in a boss fight, sent straight away (worldbots_magic.lua
-- only sends it from its spell rotation, which a busy healer never reaches -
-- Testwhm stood in Fafnir's breath at 5 yalms). Back to its own when the
-- fight's over.
local function applyRange(bot, charId, state, f)
    local want = f and strategy.combatRange(bot, charId) or nil
    if want ~= state.stratRange then
        state.stratRange = want
        SetBotCombatRange(charId, want or 0)
        if state.magic then
            state.magic.range = want or -1 -- (its own range resent at its next spell check)
        end
    end
end

-- The boss is casting an area spell at it (Meteor): out of the group, so
-- only it is hit - straight away from where the rest of them stand, far
-- enough that none is in the blast. Melee stops for it (an engaged bot's
-- walk is the engine's), its hate stays; back in once the cast is done.
local DODGE_YALMS   = 20
local DODGE_MAX_YALMS = 45
local DODGE_MAX_SEC = 12
local function dodgeSpot(bot, charId, f)
    local bx, bz = bot:getXPos(), bot:getZPos()
    local sx, sz, n = 0, 0, 0
    for id in pairs(f.ev.members or {}) do
        local p = id ~= charId and GetPlayerByID(id)
        if p and not p:isDead() and p:getZoneID() == bot:getZoneID() and p:checkDistance(bot) < 30 then
            sx, sz, n = sx + p:getXPos(), sz + p:getZPos(), n + 1
        end
    end
    local dx, dz
    if n > 0 then
        dx, dz = bx - sx / n, bz - sz / n
    else
        dx, dz = bx - f.mob:getXPos(), bz - f.mob:getZPos()
    end
    local len = math.sqrt(dx * dx + dz * dz)
    if len < 0.5 then
        dx, dz, len = bx - f.mob:getXPos(), bz - f.mob:getZPos(), 1
        len = math.max(0.5, math.sqrt(dx * dx + dz * dz))
    end
    -- Far enough along that line that nobody is inside the blast round it
    -- (Testwhmb went 30 out and still took nine with it: the group stands
    -- round the boss, and it started on that side).
    local others = {}
    for id in pairs(f.ev.members or {}) do
        local p = id ~= charId and GetPlayerByID(id)
        if p and not p:isDead() and p:getZoneID() == bot:getZoneID() then
            table.insert(others, p)
        end
    end
    local clearOf = (f.def.tankBlast or 25) + 3
    local function nearest(x, z)
        local best = math.huge
        for _, p in ipairs(others) do
            local ox, oz = p:getXPos() - x, p:getZPos() - z
            best = math.min(best, ox * ox + oz * oz)
        end
        return math.sqrt(best)
    end
    -- Where it can actually walk to (the navmesh): straight away from them
    -- first, then turning further round either side - a wall that way
    -- (Testmnk "dodged" and never moved: 18 under Meteor) means another way.
    local by, zoneId = bot:getYPos(), bot:getZoneID()
    local base = math.atan2(dz, dx)
    if f.def.rearGroup then
        -- The group is behind it: out its front, the other way (it stands
        -- still while it casts). Same angle convention as the rest of this
        -- file (utils.getNearPosition with its facing).
        local front = utils.getNearPosition({ x = f.mob:getXPos(), y = f.mob:getYPos(), z = f.mob:getZPos() }, 10,
            utils.rotationToAngle(f.mob:getRotPos()))
        base = math.atan2(front.z - f.mob:getZPos(), front.x - f.mob:getXPos())
    end
    local bestSpot, bestClear = nil, -1
    for _, turn in ipairs({ 0, 30, -30, 60, -60, 90, -90, 120, -120, 150, -150 }) do
        local a = base + math.rad(turn)
        local ux, uz = math.cos(a), math.sin(a)
        for step = DODGE_YALMS, DODGE_MAX_YALMS, 5 do
            local x, z = bx + ux * step, bz + uz * step
            local spot = { x = x, y = by, z = z }
            if GetBotNavRoute then
                local r = GetBotNavRoute(zoneId, bx, by, bz, x, by, z)
                local e = r and r.pathEnd
                if e == nil then
                    spot = nil
                elseif r.partial then
                    spot = { x = e.x, y = e.y, z = e.z } -- (as far as it gets that way)
                end
            end
            if spot then
                local clear = nearest(spot.x, spot.z)
                if clear > bestClear then
                    bestSpot, bestClear = spot, clear
                end
                if clear >= clearOf then
                    return spot
                end
            end
        end
    end
    return bestSpot or { x = bx + dx / len * DODGE_YALMS, y = by, z = bz + dz / len * DODGE_YALMS }
end

-- While it runs from a cast, nothing engages it again (its own defence -
-- the boss is on it - or a party assist did, and the engine walked it
-- straight back into melee: Testpld got 12 yalms out, Meteor took 17).
strategy.dodging = strategy.dodging or {} -- charId -> until
EngageBotTargetRaw = EngageBotTargetRaw or EngageBotTarget
EngageBotTarget = function(charId, mobId, ...)
    if (strategy.dodging[charId] or 0) > GetSystemTime() then
        return false
    end
    return EngageBotTargetRaw(charId, mobId, ...)
end

local function dodgeStep(bot, charId, state, now, f)
    -- (def.dodgeTank: the tank too - King Behemoth stands still to cast, and
    -- a bot covers ~7 yalms a second: 30-40 clear in the cast)
    if f.castTarget == charId and (f.def.dodgeTank or roleOf(f.ev, charId) ~= 'tank') and now - (state.dodgeAt or now) < DODGE_MAX_SEC then
        if state.dodgeAt == nil then
            state.dodgeAt   = now
            state.dodgeSpot = dodgeSpot(bot, charId, f)
            print(string.format('[boss] %s dodges %s\'s cast: out of the group', bot:getName(), f.mob:getName()))
        end
        strategy.dodging[charId] = now + 2
        print(string.format('[boss] %s dodging: %.1f from %s, stunned %s, casting %s, engaged %s', bot:getName(), bot:checkDistance(f.mob),
            f.mob:getName(), tostring(bot:hasStatusEffect(xi.effect.STUN)), tostring(IsBotCasting(charId)), tostring(bot:isEngaged()))) -- (temporary)
        if bot:isEngaged() then
            bot:disengage()
        end
        WalkBotTo(charId, state.dodgeSpot.x, state.dodgeSpot.y, state.dodgeSpot.z) -- (every tick: nothing pulls it back)
        return true
    end
    if state.dodgeAt and f.castTarget ~= charId then
        state.dodgeAt, state.dodgeSpot = nil, nil
        strategy.dodging[charId] = nil
        state.flankAt, state.stratMoveAt = 0, 0 -- (back to its place now)
    end
    return false
end

-----------------------------------
-- Kiting (def.kite - King Behemoth): whoever it's after keeps away from it,
-- in front of it and off to one side, so it follows them round in a circle
-- and never reaches them; Gravity keeps it at half their speed (40 base,
-- x2.5 running - 100 - against their 70; slowed, about 35). Its area spell
-- (Meteor, 25 round its target) then lands on the kiter, far from the rest:
-- everyone else is on its far side - the melee on its back (its tail move
-- needs its target behind it: never), the casters further back - except the
-- kiter's party healer, out to one side within cure range of it.
-----------------------------------
-- (Tried on King Behemoth and dropped: everyone round a boss that never
-- stops is always moving, and a bot can't cast while it moves - no cures,
-- no Gravity (seven "not ready" in a row). Stop-and-go instead: def.rearGroup
-- with def.dodgeTank - the tank holds it still and runs only for Meteor.)
local KITE_RANGE      = 17   -- the kiter from the boss (Provoke and Flash reach)
local KITE_ANGLE      = 40   -- off its facing: it turns after the kiter - a circle, not a wall
local KITE_HEALER_OFF = 55   -- the kiter's healer: this far round from the kiter...
local KITE_HEALER_AT  = 12   -- ...this far from the boss
local GRAVITY_CLAIM   = 6
strategy.gravityAt = strategy.gravityAt or {} -- mobId -> time a Gravity was last started

local function kiteVictimAngle(f)
    local v = f.victimId ~= 0 and GetPlayerByID(f.victimId)
    if not v then
        return 0
    end
    local mobPos = { x = f.mob:getXPos(), y = f.mob:getYPos(), z = f.mob:getZPos() }
    local facing = utils.rotationToAngle(f.mob:getRotPos())
    return (utils.getWorldAngle(mobPos, { x = v:getXPos(), y = v:getYPos(), z = v:getZPos() }) - facing) % (2 * math.pi)
end

local function inVictimParty(f, charId)
    for _, p in ipairs(GetBotParty(f.victimId) or {}) do
        if p.charId == charId or p.id == charId then
            return true
        end
    end
    return false
end

-- Gravity on it whenever it's off (RDM, BLM - one at a time).
local function gravityStep(bot, charId, state, now, f)
    local job = bot:getMainJob()
    if job ~= xi.job.RDM and job ~= xi.job.BLM then
        return false
    end
    if f.mob:hasStatusEffect(xi.effect.WEIGHT) or now < (strategy.gravityAt[f.mob:getID()] or 0) then
        return false
    end
    if not (bot:isEngaged() and bot:getTarget() and bot:getTarget():getID() == f.mob:getID()) then
        return false
    end
    if xi.worldbots.magic.castFamily(bot, charId, state, now, 'gravity') then
        strategy.gravityAt[f.mob:getID()] = now + GRAVITY_CLAIM
        return true
    end
    return false
end

-- Where this bot goes in a kited fight: an angle off the boss's facing and a
-- range (nil range: its own). The kiter: KITE_RANGE out at KITE_ANGLE.
local function kitePlace(bot, charId, f, role)
    if f.victimId == charId then
        return math.rad(KITE_ANGLE), KITE_RANGE
    end
    local va = kiteVictimAngle(f)
    if role == 'healer' and inVictimParty(f, charId) then
        local side = (charId % 2 == 0) and 1 or -1
        return (va + side * math.rad(KITE_HEALER_OFF)) % (2 * math.pi), KITE_HEALER_AT
    end
    local spread = ((charId % 5) - 2) * 0.08
    return (va + math.pi + spread) % (2 * math.pi), nil
end

local function kiteStep(bot, charId, state, now, f, role)
    if gravityStep(bot, charId, state, now, f) then
        return true
    end
    local angle, range = kitePlace(bot, charId, f, role)
    local isVictim = f.victimId == charId
    if isVictim and state.kiteRange ~= KITE_RANGE then
        state.kiteRange = KITE_RANGE
        SetBotCombatRange(charId, KITE_RANGE)
    elseif not isVictim and state.kiteRange then
        state.kiteRange = nil
        state.stratRange = nil -- (its own range back at the next applyRange)
    end
    local onIt = bot:isEngaged() and bot:getTarget() and bot:getTarget():getID() == f.mob:getID()
    if onIt and BotStanceAngles then
        if now >= (state.flankAt or 0) then
            state.flankAt = now + 1 -- (kiting moves: every second)
            SetBotFlank(charId, 3, math.deg(angle) % 360)
        end
        return false -- (it fights on from there: Provoke, spells, its bow)
    end
    if now >= (state.stratMoveAt or 0) then
        state.stratMoveAt = now + 2
        local facing = utils.rotationToAngle(f.mob:getRotPos())
        local spot = utils.getNearPosition({ x = f.mob:getXPos(), y = f.mob:getYPos(), z = f.mob:getZPos() },
            range or (role == 'damage' and 4 or CASTER_RANGE), facing + angle)
        WalkBotTo(charId, spot.x, spot.y, spot.z)
        return true
    end
    return false
end

-- Where a non-tank stands round the boss (an angle off its facing). With
-- def.rearGroup, all of them on its back, straight across from whoever it's
-- fighting: its tail move needs its target behind it (never), its cones and
-- the blast round its target land on the other side - and the target runs
-- out that way for Meteor (dodgeTank).
local function placeAngle(f, charId)
    if f.def.rearGroup then
        -- (behind its facing - not opposite the tank: while the tank ran
        -- for Meteor, "opposite" swung round with it and pulled the healers
        -- round to its front, into the blast)
        return (math.pi + ((charId % 5) - 2) * 0.08) % (2 * math.pi)
    end
    return standAngle(f.def, charId)
end

-- Every bot tick in a boss fight, ahead of its other steps (worldbots.lua).
-- True: it moved (nothing else this tick).
function strategy.positionStep(bot, charId, state, now)
    if bot:isDead() then
        return false
    end
    local f = strategy.fightOf(charId, now)
    if f == nil or f.mob:getZoneID() ~= bot:getZoneID() or bot:checkDistance(f.mob) > 40 then
        if state.stratRange then
            applyRange(bot, charId, state, nil)
        end
        return false
    end
    applyRange(bot, charId, state, f)
    if f.turnedAt and state.seenTurn ~= f.turnedAt then
        state.seenTurn, state.flankAt, state.stratMoveAt = f.turnedAt, 0, 0 -- (it turned: everyone's stance now)
    end
    if f.def.dodgeCast and not f.def.kite and dodgeStep(bot, charId, state, now, f) then
        return true -- (out of the blast first - even mid-spell)
    end
    -- Everyone else gets away from whoever it's casting at, too: the target
    -- can't always run (stunned by its hits - Testpld stood still through a
    -- whole Meteor and took sixteen with it); the group moving apart works
    -- either way. Back in once the cast is over.
    if f.def.dodgeCast and f.castTarget and f.castTarget ~= charId then
        local t = GetPlayerByID(f.castTarget)
        local clearOf = (f.def.tankBlast or 25) + 3
        if t and not t:isDead() and bot:checkDistance(t) < clearOf then
            strategy.dodging[charId] = now + 2
            if bot:isEngaged() then
                bot:disengage()
            end
            if now >= (state.awayAt or 0) then
                state.awayAt = now + 1
                local dx, dz = bot:getXPos() - t:getXPos(), bot:getZPos() - t:getZPos()
                local len = math.sqrt(dx * dx + dz * dz)
                if len < 0.5 then
                    dx, dz, len = bot:getXPos() - f.mob:getXPos(), bot:getZPos() - f.mob:getZPos(), 1
                    len = math.max(0.5, math.sqrt(dx * dx + dz * dz))
                end
                WalkBotTo(charId, t:getXPos() + dx / len * (clearOf + 3), bot:getYPos(), t:getZPos() + dz / len * (clearOf + 3))
            end
            state.wasAway = true
            return true
        end
    end
    if state.wasAway and not f.castTarget then
        state.wasAway = nil
        state.flankAt, state.stratMoveAt = 0, 0 -- (back to its place now)
    end
    if IsBotCasting(charId) then
        return false
    end

    local role   = roleOf(f.ev, charId)
    if f.waitBlast and role ~= 'tank' and f.victimId ~= charId then
        local tank = f.victimId ~= 0 and GetPlayerByID(f.victimId)
        if tank and bot:checkDistance(tank) < OPENING_CLEAR then
            if bot:isEngaged() then
                bot:disengage()
            end
            if now >= (state.stratMoveAt or 0) then
                state.stratMoveAt = now + 2
                local dx, dz = bot:getXPos() - tank:getXPos(), bot:getZPos() - tank:getZPos()
                local len = math.max(0.5, math.sqrt(dx * dx + dz * dz))
                WalkBotTo(charId, tank:getXPos() + dx / len * (OPENING_CLEAR + 3), bot:getYPos(), tank:getZPos() + dz / len * (OPENING_CLEAR + 3))
            end
        end
        strategy.dodging[charId] = now + 2 -- (nothing engages it meanwhile - see dodgeStep)
        return true -- (out of its first blast; the tank opens alone)
    end
    if f.def.kite then
        return kiteStep(bot, charId, state, now, f, role)
    end
    local mobId  = f.mob:getID()
    local onIt   = bot:isEngaged() and bot:getTarget() ~= nil and bot:getTarget():getID() == mobId
    local isVictim = f.victimId == charId

    -- Tanks: on it at once, and in front.
    if role == 'tank' then
        if not bot:isEngaged() and not state.healing then
            EngageBotTarget(charId, mobId)
            return true
        end
        -- (Engaged: the engine holds it at the boss's face - SetBotFlank's
        -- stance; not engaged but it's on it: walk there.)
        -- The main tank at its face; an off-tank at its side, out of the
        -- frontal breath, ready to step in (it becomes main when the main falls).
        local main  = mainTank(f)
        local front = isVictim or (not f.victimTank and (main == nil or main == charId))
        if onIt and BotStanceAngles and now >= (state.flankAt or 0) then
            state.flankAt = now + FLANK_REFRESH_SEC
            -- (its "front": dead ahead, or a boss's own angle - a wyrm's front foot)
            local frontDeg = (f.def.frontAngle or 0) * ((charId % 2 == 0) and 1 or -1)
            -- An off-tank on a boss whose blast lands round its target: at its
            -- rear sides - close enough to take over, ~28 from the tank's dodge
            -- spot out the front (Testpldb stood at its face beside the tank
            -- and took every Meteor); its tail move needs its target behind it.
            local offDeg = f.def.tankBlast and ((charId % 2 == 0) and 135 or 225) or math.deg(placeAngle(f, charId))
            SetBotFlank(charId, FLANK_REFRESH_SEC + 2, front and (frontDeg % 360) or (offDeg % 360))
        elseif front and (isVictim or (onIt and not BotStanceAngles)) and now >= (state.stratMoveAt or 0) then
            -- (an engine without stance angles: walked there instead)
            state.stratMoveAt = now + 1
            return toFront(bot, charId, f.mob, f.def.frontAngle)
        end
        return false
    end

    -- Whoever else it's on, with a boss that doesn't turn: to its front foot
    -- at once, till a tank takes it back - anywhere else it draws Spike
    -- Flail, which hits everyone within 30 yalms of it (eleven testers at
    -- once with Testmnk behind Fafnir). Engaged: the engine's stance (a walk
    -- order loses to it); not engaged: walked there.
    if isVictim and f.def.frontTank then
        local frontDeg = (f.def.frontAngle or 0) * ((charId % 2 == 0) and 1 or -1)
        if onIt and BotStanceAngles then
            if now >= (state.flankAt or 0) or state.victimStance ~= true then
                state.flankAt, state.victimStance = now + 1, true
                SetBotFlank(charId, 3, frontDeg % 360)
            end
            return false
        elseif now >= (state.stratMoveAt or 0) then
            state.stratMoveAt = now + 1
            if toFront(bot, charId, f.mob, f.def.frontAngle) then
                return true
            end
        end
    elseif state.victimStance then
        state.victimStance, state.flankAt = nil, 0 -- (hate's gone back: its own stance again)
    end

    -- Melee damage dealers: nothing until a tank has held it OPEN_SEC - out of
    -- the fight, waiting at its stand angle (a hold range only stops it
    -- closing in: one already in reach kept swinging, and took hate from
    -- behind Fafnir). Then from its stand angle, backing off when it's close
    -- to taking hate.
    -- (Only at the opening: once a tank has held it, a swap - Horrid Roar,
    -- Absolute Terror - is the hate-share back-off's business, not everyone's:
    -- they all stepped out together and the damage fell below its regen.)
    -- Raised and still weak: rest out of it first (back in at low HP and MP
    -- it just died again - Testcor and Testmnk five times each).
    if role ~= 'healer' and bot:hasStatusEffect(xi.effect.WEAKNESS) and not isVictim then
        if bot:isEngaged() then
            bot:disengage()
        end
        -- Out of the cones and the blast first: raised where it fell, in front
        -- of King Behemoth, Testpld died five times in 90 seconds resting there.
        local v = f.victimId ~= 0 and GetPlayerByID(f.victimId)
        local away = v and bot:checkDistance(v) < WEAK_CLEAR
        if away or bot:checkDistance(f.mob) < WEAK_CLEAR then
            local from = away and v or f.mob
            if now >= (state.stratMoveAt or 0) then
                state.stratMoveAt = now + 2
                if state.healing then
                    SetBotHealing(charId, false)
                    state.healing = false
                end
                local dx, dz = bot:getXPos() - from:getXPos(), bot:getZPos() - from:getZPos()
                local len = math.max(0.5, math.sqrt(dx * dx + dz * dz))
                WalkBotTo(charId, from:getXPos() + dx / len * (WEAK_CLEAR + 4), bot:getYPos(), from:getZPos() + dz / len * (WEAK_CLEAR + 4))
            end
            strategy.dodging[charId] = now + 2 -- (nothing engages it on the way)
            return true
        end
        if not state.healing and bot:getHPP() < 90 then
            SetBotHealing(charId, true)
            state.healing = true
        end
        return true
    end
    if role == 'damage' and not rangedFighter(bot) and not f.opened and f.secureFor < OPEN_SEC and not isVictim then
        if bot:isEngaged() then
            bot:disengage()
        end
        if now >= (state.stratMoveAt or 0) then
            state.stratMoveAt = now + POSITION_SEC
            return toRange(bot, charId, f.mob, placeAngle(f, charId))
        end
        return true
    end
    if role == 'damage' and not rangedFighter(bot) then
        local share = onIt and hateShare(f, charId)
        local backOff = f.low and HATE_BACK_OFF_LOW or (f.def.flanks and HATE_BACK_OFF_WYRM or HATE_BACK_OFF)
        if (share and share >= backOff) or f.breather then
            strategy.easeUntil[charId] = now + BACK_OFF_SEC -- (it's on them or about to be, or a breather: out of reach)
        end
        -- (Once the fight's open, whatever the hate's doing: a stance left to
        -- lapse during a swap let Testwar drift to Fafnir's back.)
        if onIt and (f.opened or f.secureFor >= OPEN_SEC) and (BotStanceAngles or not f.def.flanks) and now >= (state.flankAt or 0) then
            state.flankAt = now + FLANK_REFRESH_SEC
            SetBotFlank(charId, FLANK_REFRESH_SEC + 2, math.deg(placeAngle(f, charId)) % 360)
        end
        return false
    end

    -- A breather: a healer low on MP rests while its tank is comfortable and
    -- nobody near is in trouble - up again the moment someone is.
    if role == 'healer' then
        local tankId = strategy.assignedTank and strategy.assignedTank(charId)
        local tankBot = tankId and GetPlayerByID(tankId)
        -- (its tank is the one the boss is on: it never rests - from 75 a
        -- Wild Horn and two hits kill, and a healer takes a moment to get up;
        -- Testpld, then Testpldb three times, died in the first breather)
        local needed = (tankBot and not tankBot:isDead() and (tankId == f.victimId or tankBot:getHPP() < 85)) or false
        if not needed then
            for _, m in ipairs(GetBotParty(charId) or {}) do
                if not m.dead and (m.hpp or 100) < 50 then
                    needed = true
                    break
                end
            end
        end
        if f.breather and not needed and bot:getMPP() < BREATHER_REST_MPP and not isVictim then
            if bot:isEngaged() then
                bot:disengage()
            end
            if not state.healing then
                SetBotHealing(charId, true)
                state.healing = true
            end
            return true
        elseif state.healing and (needed or not f.breather or bot:getMPP() >= REST_UNTIL_MPP) then
            SetBotHealing(charId, false)
            state.healing = false
        end
    end

    -- Healers, supports, casters: resting if there's nothing to do and MP to
    -- get back (not healers - they're needed any moment), else behind at range.
    local job = bot:getMainJob()
    if role ~= 'healer' and bot:getMaxMP() > 0 and (rangedFighter(bot) or role == 'support') then
        if state.healing then
            if bot:getMPP() >= REST_UNTIL_MPP then
                SetBotHealing(charId, false)
                state.healing = false
            end
            return state.healing
        elseif not isVictim and bot:getMPP() < REST_BELOW_MPP and job ~= xi.job.BRD and job ~= xi.job.COR and job ~= xi.job.RDM and
               not (f.def.tankBlast and f.victimId ~= 0 and GetPlayerByID(f.victimId) and bot:checkDistance(GetPlayerByID(f.victimId)) < 24) then
            -- (not until it's clear of the blast round the tank: Testblm sat
            -- down 4 yalms behind King Behemoth and took every Meteor)
            -- (a Red Mage keeps itself going with Refresh: it doesn't sit down)
            if bot:isEngaged() then
                bot:disengage()
            end
            SetBotHealing(charId, true)
            state.healing = true
            return true
        end
    end

    -- Engaged: the engine holds it there (a stance at range); not engaged
    -- (a healer standing back): walked there. Clear of a blast round the
    -- tank: straight behind it, at its clear distance.
    local clear = clearOfBlast(f, bot, role)
    local angle = clear and oppositeTank(f, charId) or placeAngle(f, charId)
    if onIt and BotStanceAngles then
        if now >= (state.flankAt or 0) then
            state.flankAt = now + FLANK_REFRESH_SEC
            SetBotFlank(charId, FLANK_REFRESH_SEC + 2, math.deg(angle) % 360)
        end
        return false
    end
    if now >= (state.stratMoveAt or 0) then
        state.stratMoveAt = now + POSITION_SEC
        return toRange(bot, charId, f.mob, angle, clear and clearDistance(f, bot) or nil)
    end
    return false
end

-- Is this entity in the back half of the boss this bot is fighting - one that
-- doesn't turn (def.frontTank)? (Healers mustn't walk there: a raise run
-- round to a body drew Spike Flail.)
function strategy.inRearOfBoss(charId, entity)
    local f = strategy.fightOf(charId, GetSystemTime())
    if f == nil or not f.def.frontTank or entity == nil then
        return false
    end
    local off = angleOff(f.mob, entity)
    return off > math.pi / 2
end

-- Stand-off range in a boss fight (worldbots_magic.lua updateRange): damage
-- dealers out of reach till the tank has it; healers, supports and casters
-- never in melee. nil = as usual.
function strategy.combatRange(bot, charId)
    local f = strategy.fightOf(charId, GetSystemTime())
    if f == nil then
        return nil
    end
    local role = roleOf(f.ev, charId)
    if f.def.kite and f.victimId == charId then
        return KITE_RANGE_FOR_RANGE
    end
    if role == 'tank' then
        return nil
    elseif clearOfBlast(f, bot, role) then
        return clearDistance(f, bot)
    elseif role == 'damage' and not rangedFighter(bot) then
        if (not f.opened and f.secureFor < OPEN_SEC) or GetSystemTime() < (strategy.easeUntil[charId] or 0) then
            return HOLD_RANGE
        end
        return nil
    end
    if role == 'healer' and f.def.tankBlast then
        -- (as far from the tank as a cure reaches: straight across the boss
        -- from it, ~19 from the tank)
        local tank = f.victimTank and GetPlayerByID(f.victimId)
        local tankDist = tank and tank:checkDistance(f.mob) or 5
        return math.max(10, math.min(18, HEALER_REACH - tankDist))
    end
    return CASTER_RANGE
end

-- A weapon skill now? Not while a non-tank has hate, and not from a healer
-- or support (they shouldn't be swinging at it at all).
function strategy.mayWeaponskill(bot, charId, now)
    local f = strategy.fightOf(charId, now)
    if f == nil then
        return true
    end
    local role = roleOf(f.ev, charId)
    if role == 'healer' or role == 'support' then
        return false
    end
    if role == 'tank' then
        return true
    end
    if f.breather then
        return false
    end
    local share = hateShare(f, charId)
    local limit = f.low and HATE_NO_WS_LOW or (f.def.flanks and HATE_NO_WS_WYRM or HATE_NO_WS)
    return (f.opened or f.secureFor >= OPEN_SEC) and (share == nil or share < limit)
end

-- A nuke now? Once the tank's hate has settled, with MP to spare, spaced out.
function strategy.mayNuke(bot, charId, now)
    local f = strategy.fightOf(charId, now)
    if f == nil then
        return true
    end
    if f.breather then
        return false -- (a breather: no damage till the tanks and healers have MP again)
    end
    local share = hateShare(f, charId)
    local limit = f.low and HATE_NO_WS_LOW or (f.def.flanks and HATE_NO_NUKE_WYRM or HATE_NO_WS)
    return f.secureFor >= NUKE_SETTLE_SEC and bot:getMPP() >= NUKE_MIN_MPP and now >= (strategy.nukeAt[charId] or 0) and
        (share == nil or share < limit)
end

function strategy.noteNuke(charId, now)
    strategy.nukeAt[charId] = now + NUKE_SPACING_SEC
end

-- A tank in a boss fight: weapon skills as soon as it has the TP - for the
-- hate, never held for a skillchain (Testpldb sat on 3000 TP).
function strategy.tankSkillsNow(bot, charId, now)
    local f = strategy.fightOf(charId, now)
    return f ~= nil and roleOf(f.ev, charId) == 'tank'
end

-- A tank in a boss fight keeps hate: Provoke whenever it's ready, Flash when
-- it slips or every FLASH_EVERY_SEC. Returns 'provoke', 'flash' or nil - what
-- worldbots_roles.lua tankAct should try now.
-- Another tank in the fight able to take over: alive, not weakened, healthy
-- enough, close.
local SWAP_LOW_HPP   = 50
local SWAP_READY_HPP = 70
local function otherTankReady(f, charId)
    for _, m in ipairs(f.ev.team or {}) do
        if m.role == 'tank' and m.charId ~= charId then
            local b = GetPlayerByID(m.charId)
            if b and not b:isDead() and b:getHPP() >= SWAP_READY_HPP and not b:hasStatusEffect(xi.effect.WEAKNESS) and
               b:getZoneID() == f.mob:getZoneID() and b:checkDistance(f.mob) < 25 then
                return true
            end
        end
    end
    return false
end

function strategy.tankWants(bot, charId, state, now)
    local f = strategy.fightOf(charId, now)
    if f == nil then
        return nil
    end
    -- Tank swap: low on HP, with another tank fit to take it - no Provoke or
    -- Flash from this one, the other (on its recasts all along) takes over and
    -- this one gets healed up out of the way (two tanks died twice each
    -- holding on under King Behemoth).
    if bot:getHPP() < SWAP_LOW_HPP and otherTankReady(f, charId) then
        return nil
    end
    if f.victimId ~= charId and not f.victimTank then
        return 'both' -- (someone else has it: everything)
    end
    local main = mainTank(f)
    if main and main ~= charId then
        -- An off-tank keeps its own hate up too (Provoke and Flash on their
        -- recasts): next in line, not the damage dealers.
        return 'both'
    end
    if now >= (state.flashAt or 0) then
        state.flashAt = now + (f.low and FLASH_EVERY_LOW or FLASH_EVERY_SEC)
        return 'both'
    end
    return 'provoke'
end
