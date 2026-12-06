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
local NUKE_MIN_MPP      = 35    -- nukes only with this much MP (50 left a BLM with 5 nukes in Kirin's 13 minutes)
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
-- A boss whose hate must stay on a tank (def.steadyHate - Kirin, where hate
-- left the tanks for 37 of 140 of its single-target moves): tighter still.
local HATE_NO_WS_STEADY    = 0.35
local HATE_BACK_OFF_STEADY = 0.75 -- (0.50 had the melee out of reach half the fight; no weapon skills from 0.35 keeps the tank ahead)
local HATE_NO_NUKE_STEADY  = 0.50
local HATE_BACK_OFF_ZERG   = 0.88 -- ...and out of reach above this
local HATE_BACK_IN_ZERG    = 0.75 -- ...till it's back under this
local ZERG_OUT_GAP = 2500 -- a zerg: out of reach within this much hate of the top tank...
local ZERG_IN_GAP  = 5000 -- ...back in once this far under it
local ZERG_WS_GAP  = 6000 -- ...and weapon skills / nukes only this far under it
local ZERG_OPEN_HATE    = 12000 -- a zerg's opening: melee wait till a tank has this much hate...
local ZERG_OPEN_MAX_SEC = 120   -- ...or this long at most
local CONTEST_GAP  = 2500 -- a tank builds hate (self cures too) while a damage dealer is this close (5000: always - the damage dealers wait at 2500-5000 under it, and the tanks' MP ran dry)
local HATE_NO_WS_ZERG      = 0.60 -- a zerg: weapon skills and nukes held above this share of the tank's hate (melee goes on) -- (nukes: the tanks' Flash / Shield Bash hate lasts - wider than weapon skills')
-- A calm (2026-11-26: "dps need to relax after the main tank takes a few to
-- allow healers to heal and rest"): CALM_MOVES of its moves within
-- CALM_WINDOW_SEC and the damage dealers stand down CALM_SEC - as in a
-- breather - with CALM_GAP_SEC of fighting at least between calms.
local CALM_MOVES      = 3
local CALM_WINDOW_SEC = 30
local CALM_SEC        = 25
local CALM_GAP_SEC    = 45
local CALM_REST_MPP   = 50 -- in a calm a healer sits only below this...
local CALM_REST_UNTIL = 80 -- ...and up again at this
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

function strategy.mainTankAlive(f)
    return mainTank(f) ~= nil
end

-- How far under the top tank's hate this one is (raw: hate, not a share).
-- nil when there's no tank on the list.
function strategy.tankGap(f, charId)
    if GetMobHate == nil then
        return nil
    end
    local mobId = f.mob:getID()
    local h = GetMobHate(mobId, charId)
    if h == nil then
        return nil
    end
    local best = nil
    for _, m in ipairs(f.ev.team or {}) do
        local b = m.role == 'tank' and m.charId ~= charId and GetPlayerByID(m.charId)
        if b and not b:isDead() then
            local t = GetMobHate(mobId, m.charId)
            if t and (best == nil or t.mine > best) then
                best = t.mine
            end
        end
    end
    if best == nil or best <= 0 then
        return nil
    end
    return best - h.mine
end

-- The top damage dealer's / healer's hate, and how close it is to this tank's.
local function contested(f, charId)
    if GetMobHate == nil then
        return false
    end
    local mobId = f.mob:getID()
    local mine = GetMobHate(mobId, charId)
    if mine == nil then
        return false
    end
    local topOther = 0
    for _, m in ipairs(f.ev.team or {}) do
        if m.role ~= 'tank' then
            local t = GetMobHate(mobId, m.charId)
            if t and t.mine > topOther then
                topOther = t.mine
            end
        end
    end
    return topOther > 0 and mine.mine - topOther < CONTEST_GAP
end

-- The main tank: the first tank of the team, alive and in the fight. The
-- others stand in front too, but leave Provoke to it unless a non-tank has hate.
-- A Rune Fencer only when no Paladin or Ninja is left (2026-12-06).
mainTank = function(f)
    local backup = nil
    for _, m in ipairs(f.ev.team or {}) do
        local b = m.role == 'tank' and GetPlayerByID(m.charId)
        if b and not b:isDead() and b:getZoneID() == f.mob:getZoneID() and b:checkDistance(f.mob) < 30 then
            if m.main ~= xi.job.RUN then
                return m.charId
            end
            backup = backup or m.charId
        end
    end
    return backup
end

local function endgame()
    return xi.worldbots.endgame
end

-----------------------------------
-- Adds (def.adds: offsets from the boss's mob id - Kirin's Gods). Asked for
-- 2026-11-26: "when an add spawns, a small party hold Kirin (don't feed it
-- TP), keep that tank healed, while an off-tank takes an add and the rest of
-- the alliance focuses that add down." While one is up:
--   * the hold tank (the one the boss is on, else the main tank) disengages
--     - no swings, no TP for it - and keeps its hate from in front: Sentinel,
--     Shield Bash, Provoke, Flash on their recasts;
--   * the hold healers (the healers on that tank, at least one) stay and
--     keep it up;
--   * the off-tank (another living tank, the nearest to the add) takes the
--     add; everyone else kills it - the other healers on the off-tank.
-- Then back to the boss. Re-planned if the hold tank or off-tank falls.
-----------------------------------
local ADD_OPEN_SEC   = 5   -- the off-tank holds the add this long before weapon skills on it
-- Healers rest in turns (2026-11-27: "whm/healers not resting is a problem,
-- they should take turns ... cancelling it is a massive detriment"): the
-- lowest on MP sits while another can cover, and stays down till it's full -
-- up early only for a real emergency.
-- (today's tuning values in one table: positionStep is at LuaJIT's 60-upvalue limit)
local TUNE = {}
TUNE.HEALER_TURN_MPP       = 45 -- below this a healer takes its turn
TUNE.HEALER_TURN_UNTIL     = 90 -- ...and rests till this
TUNE.HEALER_ABLE_MPP       = 25 -- a healer with this much can cover
TUNE.HEALER_EMERGENCY_HPP  = 40 -- a tank this low with no other healer near: up
TUNE.HEALER_COVER_YALMS    = 21 -- "near" a tank: in cure range of it
TUNE.HEALER_HANDOVER_MPP   = 55 -- a rester this full gets up for a lower healer who can't sit...
TUNE.HEALER_HANDOVER_GAP   = 20 -- ...when it has this many points more than it
TUNE.REAIM_REST_SEC        = 8  -- a resting ally in its front: the tank turns it this soon
TUNE.HEALER_MIN_YALMS    = 8    -- a healer this far from the boss (or more)...
TUNE.HEALER_MAX_YALMS    = 20   -- ...and this close, out of its front, stays put
TUNE.TANKS_LOST_GAP      = 8000 -- every live tank this far under a damage dealer's hate: it isn't coming back - burn
TUNE.SPREAD_SEC          = 3    -- a non-tank it's on: walking clear of the others this long
TUNE.GEO_NEAR_HEALERS    = 4  -- a Geomancer stands this close to its party's healers (Indi- aura: 6)
TUNE.CLEAVE_CLEAR       = 22 -- on an add: out of the boss's front cone within this (Heat Breath reaches 17)
TUNE.FINISH_FOCUS_HPP  = 10 -- the boss below this: everyone but the off-tank on it, not its adds
TUNE.REST_CLEAR_YALMS  = 24 -- a healer taking its turn sits this far from the boss (Byakko's Claw Cyclone and Roar
                            -- stood Zephyr up again and again inside 15: down at 44 pct MP, empty at 1)
local HYBRID_FINISH_HPP = 30 -- def.addMode 'hybrid': the boss below this - its adds off-tanked, the boss finished
local HOLD_AWAY      = 20  -- the hold tank takes the boss this far further from the add
local HOLD_CURE_HPP  = 80  -- the hold tank cures itself below this (hate as well as HP)
local MELEE_TURN_SEC = 90  -- def.maxMelee: the melee on the boss take turns this long
local HOLD_REACH     = 6   -- the hold tank stays this close to the boss
local ADD_CASTER_YALMS = 16 -- the add killers' casters stand this far from it
local FLASH_SPELL    = 112
local FLASH_MP       = 25

-- A burn: hold-backs off, everyone finishes it. Under TUNE.FINISH_FOCUS_HPP, or
-- the tanks have lost it for good - the live ones all TUNE.TANKS_LOST_GAP under a
-- damage dealer (their hate died with them; the damage dealers' never
-- drops). Kirin at 2-3 pct, Testrun the last tank 21k under Testmnk: every
-- damage dealer waited for a gap that couldn't come, and it regenerated
-- while it breathed on them (2026-11-27).
function strategy.burning(f)
    if f.mob:getHPP() < TUNE.FINISH_FOCUS_HPP then
        return true
    end
    if GetMobHate == nil then
        return false
    end
    local now = GetSystemTime()
    if f.ev.burnCheckAt and now < f.ev.burnCheckAt then
        return f.ev.burnLost == true
    end
    f.ev.burnCheckAt = now + 2
    local mobId = f.mob:getID()
    local bestTank, topOther = nil, 0
    for _, m in ipairs(f.ev.team or {}) do
        local b = GetPlayerByID(m.charId)
        local h = b and not b:isDead() and GetMobHate(mobId, m.charId)
        if h then
            if m.role == 'tank' then
                bestTank = math.max(bestTank or 0, h.mine)
            elseif h.mine > topOther then
                topOther = h.mine
            end
        end
    end
    f.ev.burnLost = bestTank ~= nil and topOther - bestTank > TUNE.TANKS_LOST_GAP
    return f.ev.burnLost
end

-----------------------------------
-- The parse (2026-11-26: "can you show me a parse for this fight"): every
-- point of damage on the boss and its adds, by who dealt it (a pet's or
-- avatar's for its master), physical / magic / ranged, kept on the event
-- (ev.parse) - endgame.parseLines prints it when the event ends.
-----------------------------------
local function hookParse(ev, mob)
    ev.parse = ev.parse or { by = {}, mobs = {}, startedAt = GetSystemTime() }
    local id = mob:getID()
    if ev.parse.mobs[id] then
        return
    end
    ev.parse.mobs[id] = mob:getName()
    mob:addListener('TAKE_DAMAGE', 'WB_PARSE', function(m, amount, attacker, attackType, damageType)
        if attacker == nil or amount == nil or amount <= 0 then
            return
        end
        local who = attacker
        if who.getMaster and who:getMaster() then
            who = who:getMaster()
        end
        local key = who:getID()
        local row = ev.parse.by[key]
        if row == nil then
            row = { name = who:getName(), total = 0, phys = 0, magic = 0, ranged = 0, other = 0, hits = 0, onAdds = 0, biggest = 0 }
            ev.parse.by[key] = row
        end
        row.total, row.hits = row.total + amount, row.hits + 1
        row.biggest = math.max(row.biggest, amount)
        if attackType == xi.attackType.PHYSICAL then
            row.phys = row.phys + amount
        elseif attackType == xi.attackType.MAGICAL then
            row.magic = row.magic + amount
        elseif attackType == xi.attackType.RANGED then
            row.ranged = row.ranged + amount
        else
            row.other = row.other + amount
        end
        if m:getID() ~= ev.mobId then
            row.onAdds = row.onAdds + amount
        end
    end)
end
strategy.hookParse = hookParse

local function liveAdd(f)
    for _, off in ipairs(f.def.adds or {}) do
        local m = GetMobByID(f.mob:getID() + off)
        if m and m:isSpawned() and m:isAlive() then
            return m
        end
    end
    return nil
end

local function alive(id, zoneId)
    local b = id and GetPlayerByID(id)
    return b and not b:isDead() and b:getZoneID() == zoneId and b or nil
end

-- The plan for the add that's up (cached on the event, per add).
local function addPlan(f, now)
    local add = liveAdd(f)
    local ev  = f.ev
    if add == nil then
        ev.addPlan = nil
        return nil
    end
    local zoneId = f.mob:getZoneID()
    local p = ev.addPlan
    if p and p.mobId == add:getID() and alive(p.holdTank, zoneId) and alive(p.offTank, zoneId) then
        -- (a hybrid kill turns into an off-tank when a second add comes or the
        -- boss is nearly done: re-planned)
        local stillKill = p.mode ~= 'kill' or f.def.addMode ~= 'hybrid' or f.mob:getHPP() >= HYBRID_FINISH_HPP
        local others = 0
        for _, off in ipairs(f.def.adds or {}) do
            local a = GetMobByID(f.mob:getID() + off)
            others = others + ((a and a:isSpawned() and a:isAlive()) and 1 or 0)
        end
        if stillKill and not (p.mode == 'kill' and f.def.addMode == 'hybrid' and others > 1) then
            return p
        end
    end

    local tanks, healers = {}, {}
    for _, m in ipairs(ev.team or {}) do
        if alive(m.charId, zoneId) then
            if m.role == 'tank' then
                table.insert(tanks, m.charId)
            elseif m.role == 'healer' then
                table.insert(healers, m.charId)
            end
        end
    end
    -- (only a tank holds it: with every tank down a healer was put on it)
    local isTank = {}
    for _, id in ipairs(tanks) do
        isTank[id] = true
    end
    local hold = (f.victimTank and isTank[f.victimId] and f.victimId) or (isTank[mainTank(f) or 0] and mainTank(f)) or tanks[1]
    local off, offDist = nil, math.huge
    for _, id in ipairs(tanks) do
        local b = GetPlayerByID(id)
        if id ~= hold and b:checkDistance(add) < offDist then
            off, offDist = id, b:checkDistance(add)
        end
    end
    if hold == nil or off == nil then
        ev.addPlan = nil
        return nil -- (one tank: nothing to split - the usual fight)
    end

    -- Hold healers: half of them (at least one), the nearest to the hold tank.
    local holdBot = GetPlayerByID(hold)
    table.sort(healers, function(a, b)
        return GetPlayerByID(a):checkDistance(holdBot) < GetPlayerByID(b):checkDistance(holdBot)
    end)
    local holdSet = { [hold] = true }
    for i = 1, math.max(1, math.floor(#healers / 2)) do
        if healers[i] then
            holdSet[healers[i]] = true
        end
    end
    -- Where the hold tank takes the boss: further on from the add, away from
    -- the add fight (its breath and its turning on the add's healers).
    local dx, dz = f.mob:getXPos() - add:getXPos(), f.mob:getZPos() - add:getZPos()
    local len    = math.max(1, math.sqrt(dx * dx + dz * dz))
    local spot   = { x = f.mob:getXPos() + dx / len * HOLD_AWAY, y = f.mob:getYPos(), z = f.mob:getZPos() + dz / len * HOLD_AWAY }
    local zone   = f.mob:getZone()
    local onMesh = zone and zone.getRandomNavmeshPoint and zone:getRandomNavmeshPoint(spot, 3)
    p = { mobId = add:getID(), holdTank = hold, offTank = off, hold = holdSet, since = now, holdSpot = onMesh or spot }
    -- The add's mode: 'kill' (everyone on it), or 'offtank' (one tank keeps it
    -- busy, everyone stays on the boss). def.addMode 'hybrid' (Kirin, whose
    -- Gods die with it): the first one killed while it's the only one up and
    -- the boss is above HYBRID_FINISH_HPP; a second one, or any near the end,
    -- off-tanked - Kirin is finished instead (the fight that won in 8 minutes
    -- killed its one God; one with five called wiped off-tanking them all).
    local liveAdds = 0
    for _, off in ipairs(f.def.adds or {}) do
        local a = GetMobByID(f.mob:getID() + off)
        if a and a:isSpawned() and a:isAlive() then
            liveAdds = liveAdds + 1
        end
    end
    local mode = f.def.addMode or 'kill'
    if mode == 'hybrid' then
        mode = (liveAdds > 1 or f.mob:getHPP() < HYBRID_FINISH_HPP) and 'offtank' or 'kill'
    end
    p.mode = mode
    if mode == 'offtank' then
        -- (the off-tank's healer: the one nearest it - the rest stay with the
        -- boss's tank)
        local offBot = GetPlayerByID(off)
        local best, bestD = nil, math.huge
        for _, id in ipairs(healers) do
            local d = GetPlayerByID(id):checkDistance(offBot)
            if d < bestD then
                best, bestD = id, d
            end
        end
        p.addHealer = best
        -- (where it takes the add: out from the group, away from the boss)
        local ox, oz = add:getXPos() - f.mob:getXPos(), add:getZPos() - f.mob:getZPos()
        local olen   = math.max(1, math.sqrt(ox * ox + oz * oz))
        local aspot  = { x = f.mob:getXPos() + ox / olen * 22, y = add:getYPos(), z = f.mob:getZPos() + oz / olen * 22 }
        p.addSpot = (zone and zone.getRandomNavmeshPoint and zone:getRandomNavmeshPoint(aspot, 3)) or aspot
    end
    ev.addPlan = p
    print(string.format('[boss] %s called %s: %s holds it, %s takes the add', f.mob:getName(), add:getName(),
        holdBot:getName(), GetPlayerByID(off):getName()))
    return p
end
strategy.addPlan = addPlan

local function readyAbility(charId, id)
    for _, a in ipairs(GetBotAbilities(charId) or {}) do
        if a.id == id then
            return a.ready
        end
    end
    return false
end

-- The hold tank's hate on the boss without a swing - every tool, each as
-- soon as it's back: shadows first (a Ninja), Shield Bash and Flash (the big
-- lasting hate), Provoke, Sentinel / Rampart, and cures on itself (hate
-- and HP).
local CURES = { 4, 3, 2, 1 } -- Cure IV..I
local function holdHate(bot, charId, state, now, mob)
    if now < (state.holdHateAt or 0) or IsBotCasting(charId) then
        return
    end
    state.holdHateAt = now + 1
    if xi.worldbots.magic.keepShadows and xi.worldbots.magic.keepShadows(bot, charId, state, now) then
        return
    end
    local ja = xi.jobAbility or {}
    for _, id in ipairs({ ja.SHIELD_BASH or 46 }) do
        if readyAbility(charId, id) and UseBotAbility(charId, id, mob:getID()) then
            return
        end
    end
    if bot:getMP() >= FLASH_MP and not bot:hasRecast(xi.recast.MAGIC, FLASH_SPELL) and
        CastBotSpell(charId, FLASH_SPELL, mob:getID()) == 0
    then
        return
    end
    if readyAbility(charId, ja.PROVOKE or 35) and UseBotAbility(charId, ja.PROVOKE or 35, mob:getID()) then
        return
    end
    for _, id in ipairs({ ja.SENTINEL or 48, ja.RAMPART or 92 }) do
        if readyAbility(charId, id) and UseBotAbility(charId, id) then
            return
        end
    end
    if bot:getHPP() < HOLD_CURE_HPP then
        for _, id in ipairs(CURES) do
            if not bot:hasRecast(xi.recast.MAGIC, id) and CastBotSpell(charId, id, charId) == 0 then
                return
            end
        end
    end
end

-- From positionStep, while an add is up. True = it handled the bot.
local function addStep(bot, charId, state, now, f, p)
    local add = GetMobByID(p.mobId)
    if add == nil then
        return false
    end
    if p.mode == 'offtank' then
        if charId ~= p.offTank then
            return false -- (everyone else: the boss, as before - the add dies with it)
        end
        local target = bot:isEngaged() and bot:getTarget() or nil
        if target == nil or target:getID() ~= p.mobId then
            if bot:checkDistance(add) <= 25 then
                EngageBotTarget(charId, p.mobId)
            elseif now >= (state.addMoveAt or 0) then
                state.addMoveAt = now + 2
                WalkBotTo(charId, add:getXPos(), add:getYPos(), add:getZPos())
            end
            return true
        end
        -- On it: walk it out to its spot (it follows its hate), then hold it there.
        local s = p.addSpot
        local dx, dz = s.x - bot:getXPos(), s.z - bot:getZPos()
        local victim = add:isEngaged() and add:getTarget()
        if victim and victim:getID() == charId and math.sqrt(dx * dx + dz * dz) > 3 and now >= (state.addMoveAt or 0) then
            state.addMoveAt = now + 1
            WalkBotTo(charId, s.x, s.y, s.z)
            return true
        end
        return false
    end
    if charId == p.holdTank and f.ev.mode == 'kite' then
        return false -- (kited: it carries on kiting - kiteStep - out of reach, no swings)
    end
    if charId == p.holdTank then
        if bot:isEngaged() then
            bot:disengage() -- (no swings: no TP for it)
        end
        -- To the hold spot (the boss follows its hate), then in reach of it.
        local s = p.holdSpot
        local sdx, sdz = s.x - bot:getXPos(), s.z - bot:getZPos()
        if math.sqrt(sdx * sdx + sdz * sdz) > 3 and f.victimId == charId and now >= (state.holdMoveAt or 0) then
            state.holdMoveAt = now + 1
            WalkBotTo(charId, s.x, s.y, s.z)
        elseif bot:checkDistance(f.mob) > HOLD_REACH and now >= (state.holdMoveAt or 0) then
            state.holdMoveAt = now + 1
            WalkBotTo(charId, f.mob:getXPos(), f.mob:getYPos(), f.mob:getZPos())
        end
        holdHate(bot, charId, state, now, f.mob)
        return true
    end
    if p.hold[charId] then
        return false -- (a hold healer: its place behind the boss, curing the hold tank - assignedTank)
    end

    -- The add: the off-tank first, then everyone at it. Casters at range.
    local member = f.ev.members and f.ev.members[charId]
    local role   = member and member.role or 'damage'
    local target = bot:isEngaged() and bot:getTarget() or nil
    if role == 'healer' or role == 'support' then
        if bot:checkDistance(add) > ADD_CASTER_YALMS + 4 and now >= (state.addMoveAt or 0) then
            state.addMoveAt = now + 2
            WalkBotTo(charId, add:getXPos(), add:getYPos(), add:getZPos())
            return true
        end
        return false -- (its spells: cures on the off-tank - assignedTank)
    end
    if target == nil or target:getID() ~= p.mobId then
        if bot:checkDistance(add) <= 25 then
            EngageBotTarget(charId, p.mobId)
        elseif now >= (state.addMoveAt or 0) then
            state.addMoveAt = now + 2
            WalkBotTo(charId, add:getXPos(), add:getYPos(), add:getZPos())
        end
    end
    return true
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

-- def.maxMelee: is this melee damage dealer's turn off? The melee (not
-- tanks, not ranged) in charId order, a window of maxMelee of them moving
-- along every MELEE_TURN_SEC.
function strategy.meleeSitsOut(f, charId, now)
    local melee = {}
    for _, m in ipairs(f.ev.team or {}) do
        local b = GetPlayerByID(m.charId)
        if m.role ~= 'tank' and m.role ~= 'healer' and m.role ~= 'support' and b and not b:isDead() and
            not xi.worldbots.magic.staysOutOfMelee(b, xi.worldbots.internal.peekState(m.charId) or {}) and
            not rangedFighter(b)
        then
            table.insert(melee, m.charId)
        end
    end
    if #melee <= f.def.maxMelee then
        return false
    end
    table.sort(melee)
    local shift = math.floor(now / MELEE_TURN_SEC) % #melee
    for i, id in ipairs(melee) do
        if id == charId then
            local slot = (i - 1 - shift) % #melee
            return slot >= f.def.maxMelee
        end
    end
    return false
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
    pcall(hookParse, ev, mob)
    -- TEMP tank watch (2026-12-04, what kills the tanks at Tinnin): every hit
    -- a tank takes, and their state every 3s. Remove after the test.
    if xi.worldbots.TANKWATCH ~= false then
        pcall(function()
            ev.tankWatched = ev.tankWatched or {}
            for _, m in ipairs(ev.team or {}) do
                local b = m.role == 'tank' and GetPlayerByID(m.charId)
                if b and not ev.tankWatched[m.charId] then
                    ev.tankWatched[m.charId] = true
                    b:addListener('TAKE_DAMAGE', 'WB_TANKWATCH', function(t, amount, attacker, attackType, damageType)
                        if xi.worldbots.TANKWATCH ~= false and amount and amount > 0 then
                            print(string.format('[tankwatch] %s took %d from %s (atk %s dmg %s) -> %d/%d hp', t:getName(), amount,
                                attacker and attacker:getName() or '?', tostring(attackType), tostring(damageType), t:getHP(), t:getMaxHP()))
                        end
                    end)
                end
            end
            local nowT = GetSystemTime()
            if nowT >= (ev.tankSnapAt or 0) then
                ev.tankSnapAt = nowT + 3
                local parts = {}
                for _, m in ipairs(ev.team or {}) do
                    local b = (m.role == 'tank' or m.role == 'healer') and GetPlayerByID(m.charId)
                    if b then
                        local fx = {}
                        for _, e in ipairs({ 'COPY_IMAGE', 'COPY_IMAGE_2', 'COPY_IMAGE_3', 'COPY_IMAGE_4', 'STONESKIN', 'PROTECT', 'SHELL', 'SENTINEL', 'RAMPART', 'PHALANX', 'DEFENSE_BOOST', 'REPRISAL', 'PALISADE', 'HASTE', 'REGEN', 'REFRESH', 'PLAGUE', 'PARALYSIS', 'SILENCE', 'AMNESIA', 'CURSE_I', 'POISON', 'WEIGHT', 'WEAKNESS', 'HEALING' }) do
                            if xi.effect[e] and b:hasStatusEffect(xi.effect[e]) then
                                table.insert(fx, e)
                            end
                        end
                        table.insert(parts, string.format('%s %s hp%d mp%d d%.0f [%s]', b:getName(), b:isDead() and 'DEAD' or '', b:getHPP(), b:getMP(),
                            b:checkDistance(mob), table.concat(fx, ',')))
                    end
                end
                print(string.format('[tanksnap] %s %d pct on %s heads=%d | %s', mob:getName(), mob:getHPP(), mob:getTarget() and mob:getTarget():getName() or '-',
                    3 - mob:getAnimationSub(), table.concat(parts, ' | ')))
            end
        end)
    end
    for _, off in ipairs(def.adds or {}) do
        local a = GetMobByID(mob:getID() + off)
        if a and a:isSpawned() then
            pcall(hookParse, ev, a)
        end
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
    -- Who's holding it counts as the tank: the team's tank - or, on a team
    -- with none (King Arthro, Charybdis: no tank needed), whoever it's on.
    -- (GrandCompass's King Arthro: Jecht pulled it and fought alone - the
    -- damage dealers waited out of reach for a tank that wasn't coming.)
    -- (A tank still up and in the fight: one who died or left doesn't count -
    -- with no tank standing, nobody tries to get behind it: there's no one
    -- holding its face for them.)
    local teamTank = false
    for _, m in ipairs(ev.team or {}) do
        if m.role == 'tank' then
            local b = GetPlayerByID(m.charId)
            if b and not b:isDead() and b:getZoneID() == mob:getZoneID() and b:checkDistance(mob) <= 40 then
                teamTank = true
                break
            end
        end
    end
    local tank     = victimId ~= 0 and (roleOf(ev, victimId) == 'tank' or not teamTank)
    if tank then
        ev.holdSince = ev.holdSince or now
        if now - ev.holdSince >= OPEN_SEC then
            ev.opened = true -- (the tank's had it: the fight is open for good)
        end
    else
        ev.holdSince = nil
    end
    -- (debug: who had hate when it left the tanks - 2026-11-27)
    if victimId ~= 0 and not tank and ev.lastVictim ~= victimId and GetMobHate then
        local parts = {}
        for _, m in ipairs(ev.team or {}) do
            local h = GetMobHate(mob:getID(), m.charId)
            local b = GetPlayerByID(m.charId)
            if h and b and h.mine > 0 then
                table.insert(parts, { n = b:getName() .. (m.role == 'tank' and '*' or '') .. (b:isDead() and '(dead)' or ''), v = h.mine })
            end
        end
        table.sort(parts, function(a, c) return a.v > c.v end)
        local line = {}
        for i = 1, math.min(6, #parts) do
            table.insert(line, parts[i].n .. ' ' .. parts[i].v)
        end
        local vb = GetPlayerByID(victimId)
        print(string.format('[boss] %s hate to %s (%d pct): %s', mob:getName(), vb and vb:getName() or '?', mob:getHPP(), table.concat(line, ', ')))
    end
    ev.lastVictim = victimId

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

    if def.soak or def.cautious or def.breather then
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
        if not ev.breather and (tMpp < BREATHER_TANK_MPP or hMpp < (def.breatherHealerMpp or BREATHER_HEALER_MPP)) and now >= (ev.breatherAgainAt or 0) then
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

    -- (a calm: its moves coming thick and fast - the healers catch up)
    if def.breather and not def.noCalm and now >= (ev.calmUntil or 0) and now >= (ev.calmAgainAt or 0) and mob:getHPP() >= BREATHER_FINISH_HPP then
        local recent, lastAt = 0, -1
        for i = #(ev.skills or {}), 1, -1 do
            local s = ev.skills[i]
            if s.at < now - CALM_WINDOW_SEC then
                break
            end
            if s.at ~= lastAt then -- (one move: one count, however many it hit)
                recent, lastAt = recent + 1, s.at
            end
        end
        if recent >= CALM_MOVES then
            ev.calmUntil, ev.calmAgainAt = now + CALM_SEC, now + CALM_SEC + CALM_GAP_SEC
            print(string.format('[boss] %s: calm for %ds (%d moves in %ds)', mob:getName(), CALM_SEC, recent, CALM_WINDOW_SEC))
        end
    end
    local calm = now < (ev.calmUntil or 0)
    ev.strat = { ev = ev, def = def, mob = mob, victimId = victimId, victimTank = tank, breather = ev.breather == true or calm, calm = calm,
                 waitBlast = def.tankBlast ~= nil and not ev.firstBlastDone,
                 secureFor = tank and (now - ev.holdSince) or -1, opened = ev.opened,
                 low = mob:getHPP() < LOW_HPP or def.cautious == true, turnedAt = ev.turnedAt, castTarget = castTarget,
                 noTank = not teamTank }
    return ev.strat
end

-- Which tank this healer looks after first: healers shared round the living
-- tanks, the one the boss is on first (so it gets two when there are more
-- healers than tanks). nil: no tank, or not a healer in a boss fight.
-- Its role in the boss fight (the event's team: tank / healer / support /
-- damage) - over its party's, which made a Warrior the tank of a party with
-- no Paladin: Testwar Provoked Kirin all fight and drew 10 of its moves.
function strategy.roleIn(charId)
    local f = strategy.fightOf(charId, GetSystemTime())
    local m = f and f.ev.members and f.ev.members[charId]
    return m and m.role or nil
end

function strategy.assignedTank(charId)
    local f = strategy.fightOf(charId, GetSystemTime())
    if f == nil then
        return nil
    end
    local p = f.ev.addPlan
    if p and f.def.adds and p.mode == 'offtank' then
        if charId == p.addHealer then
            return p.offTank
        end
        -- (the rest: the usual - the boss's tank first)
    elseif p and f.def.adds then
        return p.hold[charId] and p.holdTank or p.offTank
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

-- The boss's front cone (its breath, cleaves): who's in it, and the way to
-- face it so it hits nobody (2026-11-26: "sometimes the tanks can spin the
-- boss into resting healers. The tanks need to move the boss away from
-- resting players and have them face a direction that won't cleave others").
local CONE_HALF  = math.rad(50)
local CONE_REACH = 25
local REAIM_SEC  = 20     -- the tank re-aims the boss at most this often (6 had it moving the boss constantly)
local REAIM_ALLIES = 2    -- ...and only when its front is on this many of us
local REAIM_WALK = 4      -- ...walking round for this long
local function bearingOf(mob, b)
    return utils.getWorldAngle({ x = mob:getXPos(), y = mob:getYPos(), z = mob:getZPos() },
                               { x = b:getXPos(), y = b:getYPos(), z = b:getZPos() })
end

local function alliesNear(f, exceptId)
    local out = {}
    for _, m in ipairs(f.ev.team or {}) do
        local b = m.charId ~= exceptId and GetPlayerByID(m.charId)
        if b and b:getZoneID() == f.mob:getZoneID() and b:checkDistance(f.mob) < CONE_REACH + 5 then
            table.insert(out, b)
        end
    end
    return out
end

local function inCone(f, b)
    if b:checkDistance(f.mob) >= CONE_REACH then
        return false
    end
    local off = angleOff(f.mob, b)
    return math.abs(off) < CONE_HALF
end

-- True: its front is on REAIM_ALLIES of us - or on anyone resting (a rest
-- broken costs its stacked MP ticks). Second value: a rester's in it.
local function coneHitsAlly(f, tankId)
    local n, resting = 0, false
    local states = xi.worldbots._states or {}
    for _, b in ipairs(alliesNear(f, tankId)) do
        if not b:isDead() and inCone(f, b) then
            n = n + 1
            local st = states[b:getID()]
            if st and st.healing then
                resting = true
            end
        end
    end
    return n >= REAIM_ALLIES or resting, resting
end

-- The world angle from the boss with the widest gap to every ally (dead ones
-- too - a raise would land them in it).
local function clearestAngle(f, tankId)
    local bearings = {}
    for _, b in ipairs(alliesNear(f, tankId)) do
        table.insert(bearings, bearingOf(f.mob, b))
    end
    local best, bestGap = nil, -1
    for step = 0, 23 do
        local a   = step * math.pi / 12
        local gap = math.pi
        for _, br in ipairs(bearings) do
            gap = math.min(gap, math.abs(utils.getAngleDifference(a, br)))
        end
        if gap > bestGap then
            best, bestGap = a, gap
        end
    end
    return best or 0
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
local function toRange(bot, charId, mob, angle, yalms, anyAngle)
    local _, facing = angleOff(mob, bot)
    local mobPos = { x = mob:getXPos(), y = mob:getYPos(), z = mob:getZPos() }
    local want   = facing + angle
    local at     = utils.getWorldAngle(mobPos, { x = bot:getXPos(), y = bot:getYPos(), z = bot:getZPos() })
    local dist   = bot:checkDistance(mob)
    local lo, hi = REAR_MIN, REAR_MAX
    if yalms then
        lo, hi = yalms - 2, yalms + 1.5
    end
    if (anyAngle or utils.getAngleDifference(want % (2 * math.pi), at) <= (yalms and REAR_ARC / 3 or REAR_ARC)) and dist >= lo and dist <= hi then
        return false
    end
    if anyAngle then
        want = at -- (no side to it: in or out along where it stands)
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
-- Out of the boss's reach (2026-12-04, Tinnin): its Nerve Gas and Trembling
-- hit everything within 10 yalms - the healers stood 4-10 off, were cursed
-- (half their HP), poisoned and drained, and ran dry. A healer keeps at least
-- KEEP_OUT_YALMS off it (not mid-spell: walking would cancel it); so does a
-- tank just raised (Weakness: max HP down - Testpldb went back on Tinnin at
-- 569 HP, Nerve Gas made it 284) until it wears off, unless the boss is on it.
local KEEP_OUT_YALMS = 13
function strategy.keepOutStep(bot, charId, state, now, f)
    local r = roleOf(f.ev, charId)
    local weakTank = r == 'tank' and bot:hasStatusEffect(xi.effect.WEAKNESS)
    if not (r == 'healer' or weakTank) or f.victimId == charId or IsBotCasting(charId) then
        return false
    end
    local d = bot:checkDistance(f.mob)
    if d >= KEEP_OUT_YALMS then
        if weakTank then
            strategy.dodging[charId] = now + 2 -- (and it stays out: no engaging till it's itself again)
            if bot:isEngaged() then
                bot:disengage()
            end
            return true
        end
        return false
    end
    strategy.dodging[charId] = now + 2
    if bot:isEngaged() then
        bot:disengage()
    end
    if state.healing then
        SetBotHealing(charId, false) -- (up from its rest: resting in there is how they were drained)
        state.healing = false
    end
    if now >= (state.keepOutAt or 0) then
        state.keepOutAt = now + 1
        -- To its side, not straight back: out of its breath (a cone in front)
        -- and its area moves, and still in cure range of the tank before it.
        local _, facing = angleOff(f.mob, bot)
        local d = (bearingOf(f.mob, bot) - facing + math.pi) % (2 * math.pi) - math.pi
        local side = d >= 0 and 1 or -1
        local spot = utils.getNearPosition({ x = f.mob:getXPos(), y = f.mob:getYPos(), z = f.mob:getZPos() }, KEEP_OUT_YALMS + 2,
            facing + side * math.pi / 2)
        WalkBotTo(charId, spot.x, spot.y, spot.z)
    end
    return true
end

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
    if strategy.keepOutStep(bot, charId, state, now, f) then
        return true
    end

    -- Brigandish Blade: THF bots Steal and equip Buccaneer's Knife to break 1% invulnerability.
    if f.def and f.def.key == 'brigandish_blade' and bot:isEngaged() and f.mob:getLocalVar('killable') == 0 then
        local knifeId = xi.item and xi.item.BUCCANEERS_KNIFE or 17615
        local mainEq  = bot:getEquippedItem(xi.slot.MAIN)
        if bot:getItemCount(knifeId) > 0 and (mainEq == nil or mainEq:getID() ~= knifeId) then
            pcall(function() bot:equipItem(knifeId, xi.slot.MAIN) end)
        elseif
            (bot:getMainJob() == xi.job.THF or bot:getSubJob() == xi.job.THF) and
            xi.jobAbility and xi.jobAbility.STEAL and UseBotAbility and now >= (state.bbStealAt or 0)
        then
            state.bbStealAt = now + 5
            UseBotAbility(charId, xi.jobAbility.STEAL, f.mob:getID())
        end
    end
    local plan = f.def.adds and addPlan(f, now)
    -- The boss nearly dead: everyone finishes it - only the off-tank stays on
    -- an add (Kirin's Gods die with it; time on them under 10 pct is wasted,
    -- and a God that hit someone dragged them into a fight with it).
    if f.def.adds and f.mob:getHPP() < TUNE.FINISH_FOCUS_HPP and not (plan and charId == plan.offTank) then
        local target = bot:isEngaged() and bot:getTarget() or nil
        if target and target:getID() ~= f.mob:getID() and roleOf(f.ev, charId) ~= 'healer' then
            if now >= (state.focusAt or 0) then
                state.focusAt = now + 2
                EngageBotTarget(charId, f.mob:getID())
            end
            return true
        end
    end
    -- Out of the boss's front while on an add (or on the way to one): its
    -- breath cleaves everything in front of it - Testwar walked into Heat
    -- Breath going for a God. Sidestep round its side, out of the cone, then
    -- back to the add. (Those on the boss have their own stance; its victim
    -- is in front by definition.)
    -- (And any damage dealer in its front while it's on someone else - the
    -- rest of the stack behind it when it turned on one of them.)
    if f.victimId ~= charId and not bot:isDead() and not f.def.frontTank and not f.def.flanks then
        local target = bot:isEngaged() and bot:getTarget() or nil
        local onAdd  = target ~= nil and target:getID() ~= f.mob:getID()
        local r      = roleOf(f.ev, charId)
        -- (damage dealers, and tanks fighting an add: a mage moving cancels
        -- its rest or its spell - keeping the boss off it is the tank's job)
        -- (a Thief lining up Trick Attack behind the tank stays: its hate goes
        -- to the tank - worth the breath. Anya at Iriz Ima was stepped out of
        -- the front every time she lined up, TP stuck at 887 the whole fight;
        -- "we need TA to override positioning rules", 2026-12-06)
        local trick = state.taLined and bot:getMainJob() == xi.job.THF
        if (r == 'damage' or (r == 'tank' and onAdd)) and not state.healing and not trick and
            bot:checkDistance(f.mob) < TUNE.CLEAVE_CLEAR and inCone(f, bot)
        then
            strategy.dodging[charId] = now + 2 -- (nothing engages it on the way out)
            if bot:isEngaged() then
                bot:disengage()
            end
            if now >= (state.cleaveAt or 0) then
                state.cleaveAt = now + 1
                local _, facing = angleOff(f.mob, bot)
                -- (the nearer side: signed, -pi..pi - getAngleDifference is unsigned)
                local d = (bearingOf(f.mob, bot) - facing + math.pi) % (2 * math.pi) - math.pi
                local side = d >= 0 and 1 or -1
                local spot = utils.getNearPosition({ x = f.mob:getXPos(), y = f.mob:getYPos(), z = f.mob:getZPos() },
                    math.max(8, bot:checkDistance(f.mob)), facing + side * (CONE_HALF + math.rad(30)))
                WalkBotTo(charId, spot.x, spot.y, spot.z)
            end
            return true
        end
    end
    if not (f.def.adds and f.mob:getHPP() < TUNE.FINISH_FOCUS_HPP and not (plan and charId == plan.offTank)) and
        plan and addStep(bot, charId, state, now, f, plan)
    then
        return true
    end
    -- def.maxMelee (Kirin): only so many melee swinging at it - in turns.
    if f.def.maxMelee and not plan and f.ev.mode ~= 'kite' and strategy.meleeSitsOut(f, charId, now) then
        if bot:isEngaged() then
            bot:disengage()
        end
        if bot:checkDistance(f.mob) < CASTER_RANGE and now >= (state.sitOutAt or 0) then
            state.sitOutAt = now + 2
            local dx, dz = bot:getXPos() - f.mob:getXPos(), bot:getZPos() - f.mob:getZPos()
            local len = math.max(0.5, math.sqrt(dx * dx + dz * dz))
            WalkBotTo(charId, f.mob:getXPos() + dx / len * (CASTER_RANGE + 2), bot:getYPos(), f.mob:getZPos() + dz / len * (CASTER_RANGE + 2))
        end
        return true
    end
    applyRange(bot, charId, state, f)
    if f.turnedAt and state.seenTurn ~= f.turnedAt and not f.noTank then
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
    if f.def.kite or f.ev.mode == 'kite' then
        return kiteStep(bot, charId, state, now, f, role)
    end
    local mobId  = f.mob:getID()
    local onIt   = bot:isEngaged() and bot:getTarget() ~= nil and bot:getTarget():getID() == mobId
    local isVictim = f.victimId == charId

    -- It's on a damage dealer: that one spreads - walks round to where its
    -- front points at nobody, so its breath hits one, not the group
    -- (2026-11-27: the stack of damage dealers at Kirin's rear "all stood
    -- still" while it cleaved them). Not the healers - they move too much as
    -- it is. Not for a boss with its own rules for its victim (a wyrm's front
    -- foot, Meteor).
    if isVictim and role == 'damage' and not f.def.frontTank and not f.def.flanks and not f.def.dodgeCast then
        if state.spreadUntil and now < state.spreadUntil then
            if now >= (state.spreadWalkAt or 0) then
                state.spreadWalkAt = now + 1
                local sp = state.spreadSpot
                WalkBotTo(charId, sp.x, sp.y, sp.z)
            end
            strategy.dodging[charId] = now + 2
            return true
        end
        state.spreadUntil = nil
        local others = 0
        for _, b in ipairs(alliesNear(f, charId)) do
            if not b:isDead() and inCone(f, b) then
                others = others + 1
            end
        end
        if others > 0 and now >= (state.spreadAt or 0) then
            state.spreadAt = now + TUNE.SPREAD_SEC + 2
            state.spreadUntil = now + TUNE.SPREAD_SEC
            local dist = math.max(3, math.min(bot:checkDistance(f.mob), role == 'damage' and 4 or CASTER_RANGE))
            state.spreadSpot = utils.getNearPosition({ x = f.mob:getXPos(), y = f.mob:getYPos(), z = f.mob:getZPos() }, dist,
                clearestAngle(f, charId))
            if bot:isEngaged() then
                bot:disengage()
            end
            print(string.format('[boss] %s: %s spreads out (%d others in its front)', f.mob:getName(), bot:getName(), others))
            WalkBotTo(charId, state.spreadSpot.x, state.spreadSpot.y, state.spreadSpot.z)
            return true
        end
    end

    -- Resting in its front cone: a mage stays down - the tank turns the boss
    -- off it (coneHitsAlly counts a resting ally at once); getting up throws
    -- its stacked rest away. Only a melee gets up and moves.
    if (role == 'damage' and not rangedFighter(bot)) and not isVictim and state.healing and inCone(f, bot) then
        SetBotHealing(charId, false)
        state.healing = false
        if now >= (state.stratMoveAt or 0) then
            state.stratMoveAt = now + 2
            local _, facing = angleOff(f.mob, bot)
            local back = math.pi
            if f.def.casterSides then
                back = math.rad(f.def.casterSides) * ((charId % 2 == 0) and 1 or -1)
            end
            local spot = utils.getNearPosition({ x = f.mob:getXPos(), y = f.mob:getYPos(), z = f.mob:getZPos() }, REAR_YALMS + 2, facing + back)
            WalkBotTo(charId, spot.x, spot.y, spot.z)
        end
        return true
    end

    -- Its spells' element and status (def.barElement, def.barStatus - Kirin:
    -- Stonega IV / Quake, Sleepga): a White Mage keeps the -ra bar-spells up
    -- on those near it (Barstonra, Barsleepra), others the self ones.
    local victimBot = f.victimId ~= 0 and GetPlayerByID(f.victimId)
    if (f.def.barElement or f.def.barStatus) and (role == 'healer' or role == 'support') and bot:getMPP() >= 25 and
        now >= (state.barAt or 0) and
        f.victimTank and f.secureFor >= OPEN_SEC and -- (its hate too: only while a tank holds it)
        not (victimBot and victimBot:getHPP() < 60)
    then
        state.barAt = now + 15
        local AREA   = { FIRE = 'BARFIRA', ICE = 'BARBLIZZARA', WIND = 'BARAERA', EARTH = 'BARSTONRA', THUNDER = 'BARTHUNDRA',
                         WATER = 'BARWATERA', SLEEP = 'BARSLEEPRA', POISON = 'BARPOISONRA', PARALYZE = 'BARPARALYZRA',
                         BLIND = 'BARBLINDRA', SILENCE = 'BARSILENCERA', PETRIFY = 'BARPETRA', VIRUS = 'BARVIRA', AMNESIA = 'BARAMNESRA' }
        local SINGLE = { FIRE = 'BARFIRE', ICE = 'BARBLIZZARD', WIND = 'BARAERO', EARTH = 'BARSTONE', THUNDER = 'BARTHUNDER',
                         WATER = 'BARWATER', SLEEP = 'BARSLEEP', POISON = 'BARPOISON', PARALYZE = 'BARPARALYZE',
                         BLIND = 'BARBLIND', SILENCE = 'BARSILENCE', PETRIFY = 'BARPETRIFY', VIRUS = 'BARVIRUS', AMNESIA = 'BARAMNESIA' }
        local tankId  = f.victimTank and f.victimId or mainTank(f)
        local tankBot = tankId and GetPlayerByID(tankId)
        local mates   = false
        for _, m in ipairs(GetBotParty(charId) or {}) do
            mates = mates or m.charId == tankId
        end
        for _, kind in ipairs({ f.def.barElement, f.def.barStatus }) do
            local effect = kind and xi.effect[SINGLE[kind] or '']
            local area   = kind and xi.magic.spell[AREA[kind] or '']
            local single = kind and xi.magic.spell[SINGLE[kind] or '']
            -- The main tank first (2026-11-26: Testpld went the whole fight
            -- without it - the healers stand behind the boss, the tank at its
            -- face, out of the spell's 10 yalms): a White Mage in its party
            -- goes to its side - out of the breath cone - casts it, goes back.
            if effect and area and tankBot and not tankBot:isDead() and mates and bot:getMainJob() == xi.job.WHM and
                not tankBot:hasStatusEffect(effect) and not bot:hasRecast(xi.recast.MAGIC, area)
            then
                state.barAt = now + 2 -- (back next tick: walking there)
                if bot:checkDistance(tankBot) > 8 then
                    local dx, dz = tankBot:getXPos() - f.mob:getXPos(), tankBot:getZPos() - f.mob:getZPos()
                    local len    = math.max(0.5, math.sqrt(dx * dx + dz * dz))
                    local side   = (charId % 2 == 0) and 1 or -1
                    local spot   = { x = tankBot:getXPos() - dz / len * 7 * side, y = tankBot:getYPos(), z = tankBot:getZPos() + dx / len * 7 * side }
                    if bot:isEngaged() then
                        bot:disengage()
                    end
                    WalkBotTo(charId, spot.x, spot.y, spot.z)
                    return true
                end
                if CastBotSpell(charId, area, charId) == 0 then
                    state.barAt = now + 15
                    print(string.format('[boss] %s: %s cast %s beside %s', f.mob:getName(), bot:getName(), AREA[kind], tankBot:getName()))
                    return true
                end
            end
            if effect and bot:getMPP() >= 40 then -- (the rest of the party's: with MP to spare only)
                local missing = 0
                for _, b in ipairs(alliesNear(f, nil)) do
                    if not b:isDead() and b:checkDistance(bot) < 10 and not b:hasStatusEffect(effect) then
                        missing = missing + 1
                    end
                end
                if bot:getMainJob() == xi.job.WHM and area and missing >= 2 and not bot:hasRecast(xi.recast.MAGIC, area) and
                    CastBotSpell(charId, area, charId) == 0
                then
                    return true
                elseif single and not bot:hasStatusEffect(effect) and not bot:hasRecast(xi.recast.MAGIC, single) and
                    CastBotSpell(charId, single, charId) == 0
                then
                    return true
                end
            end
        end
    end

    -- Tanks: on it at once, and in front.
    if role == 'tank' then
        -- The boss's front on another of us (resting, raised, anyone): walk it
        -- round to the clearest side - out of its stance a moment, its hate
        -- kept up meanwhile - then back on it.
        local hits, rester = false, false
        if isVictim and not f.def.flanks and not f.def.kite and not f.ev.addPlan then
            hits, rester = coneHitsAlly(f, charId)
        end
        local reaimReady = (state.reaimAt or 0) - (rester and (REAIM_SEC - TUNE.REAIM_REST_SEC) or 0)
        if hits and now >= reaimReady then
            state.reaimAt = now + REAIM_SEC
            state.reaimUntil = now + REAIM_WALK
            state.reaimSpot = utils.getNearPosition({ x = f.mob:getXPos(), y = f.mob:getYPos(), z = f.mob:getZPos() }, FRONT_YALMS + 1,
                clearestAngle(f, charId))
            if bot:isEngaged() then
                bot:disengage()
            end
        end
        if state.reaimUntil and now < state.reaimUntil then
            local s = state.reaimSpot
            if now >= (state.reaimWalkAt or 0) then
                state.reaimWalkAt = now + 1
                WalkBotTo(charId, s.x, s.y, s.z)
            end
            holdHate(bot, charId, state, now, f.mob)
            return true
        end
        state.reaimUntil = nil
        if not bot:isEngaged() and not state.healing then
            EngageBotTarget(charId, mobId)
            return true
        end
        -- A zerg: a damage dealer close on its hate - Flash and cure itself
        -- (a cure's hate is the biggest it has; the Paladins of the day kept
        -- Kirin with Cure IV on themselves).
        if f.def.zerg and onIt and now >= (state.contestAt or 0) and not IsBotCasting(charId) and contested(f, charId) then
            state.contestAt = now + 6
            if bot:getMP() >= FLASH_MP and not bot:hasRecast(xi.recast.MAGIC, FLASH_SPELL) and
                CastBotSpell(charId, FLASH_SPELL, mobId) == 0
            then
                return true
            end
            if bot:getHPP() < 85 and bot:getMPP() >= 50 then
                for _, id in ipairs(CURES) do
                    if not bot:hasRecast(xi.recast.MAGIC, id) and CastBotSpell(charId, id, charId) == 0 then
                        return true
                    end
                end
            end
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
    if role == 'damage' and not rangedFighter(bot) and (not f.opened or f.def.steadyHate) and f.secureFor < OPEN_SEC and not isVictim then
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
        local backOff = f.def.steadyHate and HATE_BACK_OFF_STEADY or
            (f.low and HATE_BACK_OFF_LOW or (f.def.flanks and HATE_BACK_OFF_WYRM or HATE_BACK_OFF))
        if f.def.zerg then
            backOff = HATE_BACK_OFF_ZERG -- (a zerg: only right on the tank's heels - Testmnk's auto-attacks took Kirin 18 times)
            -- (checked out of reach too, and out until well under it: checked
            -- only while it was swinging, a melee stepped back, its share went
            -- unread, and six seconds later it walked back in at 95 pct and
            -- took it - Testmnk 33888 to Testpld's 33549, 2026-11-27)
            -- (by the gap, not the share: past the 30000 cap on everyone's
            -- cumulative hate the share sat at 0.97 whatever anyone did - it's
            -- the volatile hate on top that decides it)
            share = hateShare(f, charId)
            local gap = strategy.tankGap(f, charId)
            local burn = strategy.burning(f)
            if burn then
                state.zergOut, share, gap = nil, nil, nil -- (finish it: no hold-backs)
            elseif gap and gap < ZERG_OUT_GAP or (gap == nil and share and share >= backOff) then
                state.zergOut = true
            elseif state.zergOut and (gap == nil and (share == nil or share < HATE_BACK_IN_ZERG) or gap and gap > ZERG_IN_GAP) then
                state.zergOut = nil
            end
            -- (the opening: out until a tank has a real lead - at 83 pct the
            -- damage dealers and tanks were all on 9-13k and it bounced between
            -- five of them, 2026-11-27; once only, then the gap rules)
            local ev = f.ev
            if not ev.zergOpened then
                ev.zergOpenSince = ev.zergOpenSince or now
                local topTank = 0
                for _, m in ipairs(ev.team or {}) do
                    local t = m.role == 'tank' and GetMobHate and GetMobHate(f.mob:getID(), m.charId)
                    if t and t.mine > topTank then
                        topTank = t.mine
                    end
                end
                if topTank >= ZERG_OPEN_HATE or now - ev.zergOpenSince >= ZERG_OPEN_MAX_SEC then
                    ev.zergOpened = true
                end
            end
            if burn then
                -- (nothing held back)
            elseif not ev.zergOpened and not isVictim then
                strategy.easeUntil[charId] = now + BACK_OFF_SEC
            elseif state.zergOut and not isVictim then
                strategy.easeUntil[charId] = now + BACK_OFF_SEC
            elseif isVictim and f.victimTank == false and gap and gap < ZERG_IN_GAP and gap > -TUNE.TANKS_LOST_GAP and strategy.mainTankAlive(f) then
                -- (it has it: stop swinging, stay put - walking off turned Kirin
                -- round onto the back row; swinging on kept it - Testmnk took 23)
                state.zergOut = true
                if bot:isEngaged() then
                    bot:disengage()
                end
                return true
            end
        end
        if (share and share >= backOff) or (f.breather and not f.def.zerg) then
            strategy.easeUntil[charId] = now + BACK_OFF_SEC -- (it's on them or about to be, or a breather: out of reach)
        end
        -- (Once the fight's open, whatever the hate's doing: a stance left to
        -- lapse during a swap let Testwar drift to Fafnir's back.)
        -- (No tank standing - none on the team, or the tank's down: no side to
        -- keep. It turns to whoever has it, and "behind" turned with it:
        -- everyone ran round it on every swap between Jecht and Rain, swinging
        -- at air, and pulled a manta into GrandCompass's Charybdis. They stay
        -- put - a lone Dragoon left can't get behind it, and doesn't try.)
        if f.noTank then
            return false
        end
        if onIt and (f.opened or f.secureFor >= OPEN_SEC) and (BotStanceAngles or not f.def.flanks) and now >= (state.flankAt or 0) then
            state.flankAt = now + FLANK_REFRESH_SEC
            SetBotFlank(charId, FLANK_REFRESH_SEC + 2, math.deg(placeAngle(f, charId)) % 360)
        end
        return false
    end

    -- Healers' turns resting (see TUNE.HEALER_TURN_MPP).
    if role == 'healer' then
        local states = xi.worldbots._states or {}
        local zoneId = bot:getZoneID()
        local healers, restingN = {}, 0
        for _, m in ipairs(f.ev.team or {}) do
            local b = m.role == 'healer' and GetPlayerByID(m.charId)
            local st = states[m.charId]
            if st and st.restTurn and b and (b:isDead() or
                (not b:hasStatusEffect(xi.effect.HEALING) and now - (st.restTurnAt or 0) > 5))
            then
                st.restTurn = nil -- (stale: it died resting, or got up - two such held both places all fight, 2026-11-27)
            end
            if b and not b:isDead() and b:getZoneID() == zoneId and b:checkDistance(f.mob) < 35 then
                local resting = (st and st.restTurn) and true or false
                table.insert(healers, { bot = b, id = m.charId, resting = resting })
                if resting and m.charId ~= charId then
                    restingN = restingN + 1
                end
            end
        end
        -- (an emergency: a tank near death with no other able healer near it)
        local function emergency()
            for _, m in ipairs(f.ev.team or {}) do
                local t = m.role == 'tank' and GetPlayerByID(m.charId)
                if t and not t:isDead() and t:getZoneID() == zoneId and t:getHPP() < TUNE.HEALER_EMERGENCY_HPP and
                    bot:checkDistance(t) <= TUNE.HEALER_COVER_YALMS + 4
                then
                    -- (only a healer in the tank's own party covers it: bots can't
                    -- cast on another party's members - CastBotSpell looks in the
                    -- caster's party only - so Testwhm rested at 600 MP while
                    -- Testwhmb, over in the other party, "covered" a cursed
                    -- Testpld it could never reach, Tinnin 2026-12-04)
                    local tankParty = {}
                    for _, p in ipairs(GetBotParty(m.charId) or {}) do
                        tankParty[p.charId or p.id or 0] = true
                    end
                    local covered = false
                    for _, h in ipairs(healers) do
                        if h.id ~= charId and not h.resting and h.bot:getMPP() >= TUNE.HEALER_ABLE_MPP and
                            h.bot:checkDistance(t) <= TUNE.HEALER_COVER_YALMS and
                            (tankParty[h.id] or next(tankParty) == nil)
                        then
                            covered = true
                            break
                        end
                    end
                    if not covered then
                        return true
                    end
                end
            end
            return false
        end
        -- (a hand-over: healers keep themselves ready - a rester well up on
        -- MP stands for a standing healer that's low and can't sit, the
        -- resting places all taken; the highest rester goes - 2026-11-27)
        local function handOver()
            local maxResting = #healers >= 4 and 2 or 1
            if restingN + 1 < maxResting or bot:getMPP() < TUNE.HEALER_HANDOVER_MPP then
                return false -- (a place free: the low one sits anyway; or this one isn't full enough)
            end
            for _, h in ipairs(healers) do
                if h.id ~= charId and h.resting and h.bot:getMPP() > bot:getMPP() then
                    return false -- (a fuller rester gets up instead)
                end
            end
            for _, h in ipairs(healers) do
                if h.id ~= charId and not h.resting and h.bot:getMPP() < TUNE.HEALER_TURN_MPP and
                    bot:getMPP() - h.bot:getMPP() >= TUNE.HEALER_HANDOVER_GAP
                then
                    return h
                end
            end
            return false
        end
        if state.restTurn then
            local swap = handOver()
            if swap then
                print(string.format('[boss] %s: %s gets up (%d pct MP) so %s (%d pct) can rest',
                    f.mob:getName(), bot:getName(), bot:getMPP(), swap.bot:getName(), swap.bot:getMPP()))
            end
            if not state.healing or bot:getMPP() >= TUNE.HEALER_TURN_UNTIL or isVictim or swap or emergency() then
                state.restTurn = nil
                if state.healing then
                    SetBotHealing(charId, false)
                    state.healing = false
                end
            else
                return true -- (down, and staying down: its rest stacks)
            end
        end
        if state.restTurn then
            -- (resting: handled above)
        elseif not isVictim and bot:getMPP() < TUNE.HEALER_TURN_MPP and #healers >= 2 then
            local maxResting = #healers >= 4 and 2 or 1
            local able, lowest = 0, true
            for _, h in ipairs(healers) do
                if h.id ~= charId and not h.resting then
                    if h.bot:getMPP() >= TUNE.HEALER_ABLE_MPP then
                        able = able + 1
                    end
                    if h.bot:getMPP() < bot:getMPP() and h.bot:getMPP() < TUNE.HEALER_TURN_MPP then
                        lowest = false -- (the lowest goes first)
                    end
                end
            end
            if restingN < maxResting and able >= 1 and lowest and not emergency() and not IsBotCasting(charId) then
                if bot:isEngaged() then
                    bot:disengage()
                end
                -- (out of its area moves first, then down)
                if bot:checkDistance(f.mob) < TUNE.REST_CLEAR_YALMS then
                    if now >= (state.stratMoveAt or 0) then
                        state.stratMoveAt = now + POSITION_SEC
                        local dx, dz = bot:getXPos() - f.mob:getXPos(), bot:getZPos() - f.mob:getZPos()
                        local len = math.max(0.5, math.sqrt(dx * dx + dz * dz))
                        WalkBotTo(charId, f.mob:getXPos() + dx / len * (TUNE.REST_CLEAR_YALMS + 2), bot:getYPos(),
                            f.mob:getZPos() + dz / len * (TUNE.REST_CLEAR_YALMS + 2))
                    end
                    return true
                end
                SetBotHealing(charId, true)
                state.healing, state.restTurn, state.restTurnAt = true, true, now
                print(string.format('[boss] %s: %s takes its turn resting (%d pct MP, %d other healers up)',
                    f.mob:getName(), bot:getName(), bot:getMPP(), able))
                return true
            end
        end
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
        -- (the whole alliance, not its own party: any tank near it hurt, or
        -- anyone near it in trouble - Testnin died beside a resting healer)
        if not needed then
            for _, m in ipairs(f.ev.team or {}) do
                local b = m.charId ~= charId and GetPlayerByID(m.charId)
                if b and not b:isDead() and b:getZoneID() == bot:getZoneID() then
                    local d = bot:checkDistance(b)
                    if (m.role == 'tank' and d <= 25 and b:getHPP() < 85) or (d <= 20 and b:getHPP() < 60) then
                        needed = true
                        break
                    end
                end
            end
        end
        -- (a calm is a pause, not a rest: only a healer low on MP sits, and
        -- not for long; the MP breather is the real rest)
        local restBelow = (f.calm and not f.ev.breather) and CALM_REST_MPP or BREATHER_REST_MPP
        local restUntil = (f.calm and not f.ev.breather) and CALM_REST_UNTIL or REST_UNTIL_MPP
        if f.breather and not needed and bot:getMPP() < restBelow and not isVictim then
            if bot:isEngaged() then
                bot:disengage()
            end
            if not state.healing then
                SetBotHealing(charId, true)
                state.healing = true
            end
            return true
        elseif state.healing and not state.restTurn and (needed or not f.breather or bot:getMPP() >= restUntil) then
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
    -- A Geomancer stands with its own party's healers: an Indi- aura reaches
    -- 6 yalms, party only (status_effect_container.cpp) - its Indi-Refresh
    -- is for their MP (2026-11-27).
    if job == xi.job.GEO and not onIt and now >= (state.geoPlaceAt or 0) then
        state.geoPlaceAt = now + 2
        local sx, sz, n = 0, 0, 0
        for _, m in ipairs(GetBotParty(charId) or {}) do
            if m.charId ~= charId and not m.dead and m.zoneId == bot:getZoneID() and
                (m.mainJob == xi.job.WHM or m.mainJob == xi.job.SCH)
            then
                local hb = GetPlayerByID(m.charId)
                if hb and hb:checkDistance(f.mob) < 30 then
                    sx, sz, n = sx + m.x, sz + m.z, n + 1
                end
            end
        end
        if n > 0 then
            local cx, cz = sx / n, sz / n
            local dx, dz = bot:getXPos() - cx, bot:getZPos() - cz
            if math.sqrt(dx * dx + dz * dz) > TUNE.GEO_NEAR_HEALERS then
                -- (a step off their spot, on the side away from the boss)
                local ax, az = cx - f.mob:getXPos(), cz - f.mob:getZPos()
                local len = math.max(0.5, math.sqrt(ax * ax + az * az))
                WalkBotTo(charId, cx + ax / len * 2, bot:getYPos(), cz + az / len * 2)
                return true
            end
            return false
        end
    end

    local clear = clearOfBlast(f, bot, role)
    local angle = clear and oppositeTank(f, charId) or placeAngle(f, charId)
    local sideYalms = nil
    if f.def.casterSides and not clear then
        -- (its rear sides, half each way, tight to the spot: out of the melee
        -- lane behind it and out of its front)
        local side = math.rad(f.def.casterSides + ((charId % 3) - 1) * 6)
        angle = (charId % 2 == 0) and side or (2 * math.pi - side)
        sideYalms = CASTER_RANGE
    end
    if f.noTank then
        -- (no tank: at its range, wherever round it - not chasing its back)
        if not onIt and now >= (state.stratMoveAt or 0) then
            state.stratMoveAt = now + POSITION_SEC
            return toRange(bot, charId, f.mob, angle, nil, true)
        end
        return false
    end
    if onIt and BotStanceAngles then
        if now >= (state.flankAt or 0) then
            state.flankAt = now + FLANK_REFRESH_SEC
            SetBotFlank(charId, FLANK_REFRESH_SEC + 2, math.deg(angle) % 360)
        end
        return false
    end
    -- A healer stays where it is while it's safe and in reach: out of its
    -- front, out of melee, and close enough to cure the tank (2026-11-27:
    -- "the healers if anything still move way more than they need to" - each
    -- walk is a cure or a rest tick lost).
    if role == 'healer' and not clear and not inCone(f, bot) then
        local d = bot:checkDistance(f.mob)
        local tank = f.victimTank and GetPlayerByID(f.victimId)
        if d >= TUNE.HEALER_MIN_YALMS and d <= TUNE.HEALER_MAX_YALMS and (tank == nil or bot:checkDistance(tank) <= TUNE.HEALER_COVER_YALMS) then
            return false
        end
    end
    if now >= (state.stratMoveAt or 0) then
        state.stratMoveAt = now + POSITION_SEC
        return toRange(bot, charId, f.mob, angle, clear and clearDistance(f, bot) or sideYalms)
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
    -- Steam Cleaner PH camping: hold WS on Detectors for 14s so Detector.lua's
    -- 10s pet-summon tick fires before the Detector is bursted down.
    local tgt = bot:isEngaged() and bot:getTarget() or nil
    if tgt and tgt:getName() == 'Detector' then
        local engagedAt = tgt:getLocalVar('wbEngagedAt')
        if engagedAt == 0 then
            tgt:setLocalVar('wbEngagedAt', now)
            return false
        elseif now < engagedAt + 14 then
            return false
        end
    end
    local f = strategy.fightOf(charId, now)
    if f == nil then
        return true
    end
    local p = f.ev.addPlan
    local target = bot:getTarget()
    if p and target and target:getID() == p.mobId then
        return charId == p.offTank or now >= p.since + ADD_OPEN_SEC
    end
    if f.def.zerg and p and charId == p.holdTank and p.mode ~= 'offtank' then
        return false
    end
    if f.def.zerg then
        -- (a zerg: everything once a tank has opened - but no weapon skill
        -- that would take it off the tanks: one tank alone couldn't hold a
        -- zerg with no limit at all - 42% of its moves on the tanks)
        -- (by the gap past the cap, as the melee back-off: a weapon skill at
        -- a 0.60 share took Testmnk from 8k to 22k over the tanks' 12k)
        if strategy.burning(f) then
            return true
        end
        local share = hateShare(f, charId)
        local gap = strategy.tankGap(f, charId)
        return (f.opened or f.secureFor >= OPEN_SEC) and
            (gap and gap > ZERG_WS_GAP or gap == nil and (share == nil or share < HATE_NO_WS_ZERG))
    end
    if p and charId == p.holdTank then
        return false -- (holding the boss without a swing)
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
    local limit = f.def.steadyHate and HATE_NO_WS_STEADY or (f.low and HATE_NO_WS_LOW or (f.def.flanks and HATE_NO_WS_WYRM or HATE_NO_WS))
    return ((f.opened and not f.def.steadyHate) or f.secureFor >= OPEN_SEC) and (share == nil or share < limit)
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
    if f.def.zerg then
        if strategy.burning(f) and bot:getMPP() >= NUKE_MIN_MPP then
            return true
        end
        local share = hateShare(f, charId)
        local gap = strategy.tankGap(f, charId)
        return (f.secureFor >= OPEN_SEC or f.opened == true) and
            (gap and gap > ZERG_WS_GAP or gap == nil and (share == nil or share < HATE_NO_WS_ZERG))
    end
    local share = hateShare(f, charId)
    local limit = f.def.steadyHate and HATE_NO_NUKE_STEADY or (f.low and HATE_NO_WS_LOW or (f.def.flanks and HATE_NO_NUKE_WYRM or HATE_NO_WS))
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
local OFFTANK_CLIMB  = 0.75 -- an off-tank under this share of the top hate climbs (Shield Bash, Flash)...
local OFFTANK_CAP    = 0.85 -- ...(it stops well before it would take it: Provoke is never part of it)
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
    -- The add phase: the off-tank on the add - everything on it.
    local p = f.ev.addPlan
    if p and charId == p.offTank then
        return 'both'
    end
    -- One tank holds it (2026-11-27: "the boss just gets spun everywhere" -
    -- four tanks each Provoking and Flashing on every recast passed it round
    -- between them, and it turned with every pass): the main tank works its
    -- hate; the others stand by - swinging, but no Provoke / Flash / Shield
    -- Bash - till it goes for someone who isn't a tank (above), or the main
    -- tank is down or failing (they take over).
    local main = mainTank(f)
    if main and main ~= charId then
        local mainBot = GetPlayerByID(main)
        if mainBot == nil or mainBot:isDead() or mainBot:getHPP() < SWAP_LOW_HPP then
            return 'both'
        end
        -- (2026-11-27: "the other tanks need to keep themselves 2nd and 3rd
        -- in the enmity list, so if the main tank dies they are targeted
        -- next"): lasting hate - Shield Bash and Flash, no Provoke - while
        -- under OFFTANK_CLIMB of the top; nothing above OFFTANK_CAP.
        local share = hateShare(f, charId)
        if share ~= nil and share < OFFTANK_CLIMB then
            return 'climb'
        end
        return nil
    end
    if f.def.steadyHate or f.def.zerg then
        return 'both' -- (the main tank: everything, on every recast)
    end
    if now >= (state.flashAt or 0) then
        state.flashAt = now + (f.low and FLASH_EVERY_LOW or FLASH_EVERY_SEC)
        return 'both'
    end
    return 'provoke'
end
