-----------------------------------
-- xi.worldbots.roles - what each party member does for the party (Phase 4b).
--
-- Roles are designated when a party forms (worldbots_party.lua):
--   tank    - holds the mob: Provoke at the start of a fight and whenever the
--             mob turns on someone else, Flash as a back-up
--   healer  - triage: cures whoever is lowest (the tank first on ties), keeps
--             Regen on a hurt tank, puts Protect/Shell on members between fights
--   support - Haste on the tank and melee, Refresh on MP users; cures in an
--             emergency if it can
--   damage  - controls enmity: while the mob is on it (and the party has a
--             living tank) it holds back weapon skills, nukes and abilities
-- Everyone still looks after themselves first (worldbots_magic urgent cures,
-- shadows). Solo bots have no role and skip all of this.
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.roles = xi.worldbots.roles or {}

local roles = xi.worldbots.roles

local HEAL_IN_FIGHT_HPP     = 70  -- healer cures party members below this in a fight
local HEAL_BETWEEN_HPP      = 85  -- ...and below this between fights
local EMERGENCY_HPP         = 40  -- support/anyone with Cure steps in below this
local TANK_EMERGENCY_HPP    = 50  -- a resting healer gets up for its tank below this (nobody else covering)
local RAISE_IN_FIGHT_HPP    = 50  -- a healer raises mid-fight only above this itself
local TANK_REGEN_HPP        = 85
local PROVOKE_OPEN_SEC      = 4   -- tank provokes within this long of engaging
local ROLE_RANGE_YALMS      = 20  -- members further than this are out of reach

-- Built on first use (enum load order).
local PROVOKE = nil

local function provokeId()
    PROVOKE = PROVOKE or (xi.jobAbility and xi.jobAbility.PROVOKE) or 35
    return PROVOKE
end

-- Party members in this zone and within reach, as entities, with their role.
local function nearbyMembers(bot, charId, record)
    local result = {}
    local engine = GetBotParty(charId) or {}

    for _, m in ipairs(engine) do
        if not m.dead and m.zoneId == bot:getZoneID() then
            local dx, dz = m.x - bot:getXPos(), m.z - bot:getZPos()
            if math.sqrt(dx * dx + dz * dz) <= ROLE_RANGE_YALMS then
                local entity = GetPlayerByID(m.charId)
                if entity then
                    local S = xi.worldbots.strategy
                    local r = (S and S.roleIn and S.roleIn(m.charId)) or record.roles[m.charId] or 'damage'
                    table.insert(result, { entity = entity, role = r, hpp = m.hpp, mpp = m.mpp })
                end
            end
        end
    end

    return result
end

-- A dead party member within reach who hasn't been raised yet, or nil.
local function fallenMember(bot, charId)
    for _, m in ipairs(GetBotParty(charId) or {}) do
        if m.dead and m.charId ~= charId and m.zoneId == bot:getZoneID() then
            local dx, dz = m.x - bot:getXPos(), m.z - bot:getZPos()
            local entity = math.sqrt(dx * dx + dz * dz) <= ROLE_RANGE_YALMS and GetPlayerByID(m.charId) or nil
            if entity and not entity:hasRaiseTractorMenu() then
                return entity
            end
        end
    end

    return nil
end

-- Raising anyone, not just the party: a dead character in reach - bot or real
-- player - gets raised by a passing bot that can. One raiser per body at a
-- time (raiseClaims), so two don't spend a Raise on the same corpse.
local RAISE_CLAIM_SEC = 15
local RAISE_SPELLS    = { 12, 13, 140, 494 } -- Raise, Raise II, Raise III, Arise
roles.raiseClaims     = roles.raiseClaims or {} -- target charid -> { by, untilAt }

local function hidden(p)
    return p:getGMHidden() -- (a hidden GM - the live camera's spectator - is never raised, nor counted as a raiser)
end

-- Who gets raised first: healers (they raise the rest), then tanks, then
-- supports, then the damage dealers.
local RAISE_ORDER = { healer = 1, tank = 2, support = 3, damage = 4 }

local function fallenNearby(bot, charId, now, radius)
    radius = radius or ROLE_RANGE_YALMS
    local bx, bz = bot:getXPos(), bot:getZPos()
    local best, bestRank
    for _, p in pairs(bot:getZone():getPlayers() or {}) do
        local id = p:getID()
        if id ~= charId and p:isDead() and not p:hasRaiseTractorMenu() and not hidden(p) then
            local dx, dz = p:getXPos() - bx, p:getZPos() - bz
            local claim = roles.raiseClaims[id]
            if dx * dx + dz * dz <= radius * radius and
                (claim == nil or claim.by == charId or now >= claim.untilAt)
            then
                local rank = RAISE_ORDER[xi.worldbots.jobs.roleOf(p:getMainJob())] or 4
                if best == nil or rank < bestRank then
                    best, bestRank = p, rank
                end
            end
        end
    end

    return best
end

-- Raises a fallen party member within reach - else anyone dead nearby - if
-- this bot knows Raise. (Also from worldbots.lua between fights whatever the
-- bot is doing, in a party or not.)
function roles.raiseFallen(bot, charId, state, now)
    if not xi.worldbots.magic.knows(state, 'raise') then
        return false
    end

    local fallen = fallenMember(bot, charId) or fallenNearby(bot, charId, now)
    if fallen == nil then
        return false
    end

    local claim = roles.raiseClaims[fallen:getID()]
    if claim and claim.by ~= charId and now < claim.untilAt then
        return false -- (a party member someone else is already raising)
    end

    if xi.worldbots.magic.raiseMember(bot, charId, state, now, fallen) then
        roles.raiseClaims[fallen:getID()] = { by = charId, untilAt = now + RAISE_CLAIM_SEC }
        return true
    end

    return false
end

-- A boss fight (worldbots_strategy.lua): the fallen raised mid-fight, once
-- the tanks are safe - a body on the floor is a member lost (no raises came
-- at all at Fafnir: the healers were always curing the tank, and the bodies
-- were on the other flank, out of reach). One further off: walked to.
local BOSS_RAISE_TANK_HPP = 60
local BOSS_RAISE_REACH    = 35
function roles.bossRaise(bot, charId, state, now, tanksLowest)
    if not xi.worldbots.magic.knows(state, 'raise') or (tanksLowest or 100) < BOSS_RAISE_TANK_HPP then
        return false
    end
    -- (by order of need - fallenNearby ranks them - not its own party first)
    local first = fallenNearby(bot, charId, now)
    if first then
        local claim = roles.raiseClaims[first:getID()]
        if (claim == nil or claim.by == charId or now >= claim.untilAt) and
           xi.worldbots.magic.raiseMember(bot, charId, state, now, first) then
            roles.raiseClaims[first:getID()] = { by = charId, untilAt = now + RAISE_CLAIM_SEC }
            return true
        end
    end
    if roles.raiseFallen(bot, charId, state, now) then
        return true
    end
    local far = fallenNearby(bot, charId, now, BOSS_RAISE_REACH)
    -- (Not into the back half of a boss that doesn't turn: a healer with
    -- hate there draws Spike Flail on everyone within 30 yalms - Testwhmb
    -- walked round Fafnir to a body and wiped the alliance at 4%.)
    if far and xi.worldbots.strategy and xi.worldbots.strategy.inRearOfBoss and
       xi.worldbots.strategy.inRearOfBoss(charId, far) then
        far = nil
    end
    if far and now >= (state.raiseWalkAt or 0) then
        state.raiseWalkAt = now + 2
        WalkBotTo(charId, far:getXPos(), far:getYPos(), far:getZPos())
        return true
    end
    return false
end

-- Can this character raise right now? Knows a Raise, has the job and level
-- for it (WHM 25+, RDM / SCH 35+, a /WHM at 25+) and is alive. Bots and real
-- players alike.
local function canRaise(p)
    if p:isDead() or hidden(p) then
        return false
    end

    local main, lvl = p:getMainJob(), p:getMainLvl()
    local ok = (main == xi.job.WHM and lvl >= 25) or
               ((main == xi.job.RDM or main == xi.job.SCH) and lvl >= 35) or
               (p:getSubJob() == xi.job.WHM and p:getSubLvl() >= 25)
    if not ok then
        return false
    end

    for _, spell in ipairs(RAISE_SPELLS) do
        if p:hasSpell(spell) then
            return true
        end
    end

    return false
end

-- Is anyone who could raise this dead bot within `radius` yalms?
function roles.raiserNear(bot, radius)
    local bx, bz, id = bot:getXPos(), bot:getZPos(), bot:getID()
    for _, p in pairs(bot:getZone():getPlayers() or {}) do
        if p:getID() ~= id then
            local dx, dz = p:getXPos() - bx, p:getZPos() - bz
            if dx * dx + dz * dz <= radius * radius and canRaise(p) then
                return true
            end
        end
    end

    return false
end

-- Can anyone alive in this party raise? (WHM 25+, RDM/SCH 35+, or a /WHM
-- subjob of 25+.) A dead bot waits for them instead of going home.
function roles.partyCanRaise(charId)
    for _, m in ipairs(GetBotParty(charId) or {}) do
        if not m.dead and m.charId ~= charId then
            local sub = math.floor(m.level / 2)
            if
                (m.mainJob == xi.job.WHM and m.level >= 25) or
                ((m.mainJob == xi.job.RDM or m.mainJob == xi.job.SCH) and m.level >= 35) or
                (m.subJob == xi.job.WHM and sub >= 25)
            then
                -- ...and actually knows a Raise (the job and level alone kept
                -- the dead waiting 3 minutes for one that never came).
                local member = GetPlayerByID(m.charId)
                if member then
                    for _, spell in ipairs({ 12, 13, 140, 494 }) do
                        if member:hasSpell(spell) then
                            return true
                        end
                    end
                end
            end
        end
    end

    return false
end

-- The member most in need of a cure below thresholdHpp (tank first on ties).
local function neediest(members, thresholdHpp)
    local best
    for _, m in ipairs(members) do
        if m.hpp < thresholdHpp then
            if
                best == nil or
                m.hpp < best.hpp or
                (m.hpp == best.hpp and m.role == 'tank')
            then
                best = m
            end
        end
    end

    return best
end

-- Curaga: the hurt member with the most others hurt within its reach (its
-- area), when that's at least CURAGA_MIN_HURT of them - and their average
-- missing HP, for the tier.
local CURAGA_MIN_HURT   = 3
local CURAGA_RADIUS     = 9  -- (10 yalms, less a little for movement mid-cast)
local CURAGA_HPP        = 80 -- hurt enough to count below this
local CURAGA_CLAIM_SEC  = 5  -- one Curaga at a time on a group (another healer's on the way)
local SOAK_CURAGA_HPP   = 75 -- a soak fight (def.soak): Curaga once most of a group is down to this (90 burnt the MP: Meteor hits 1-3 now)
roles.curagaClaimUntil = roles.curagaClaimUntil or {} -- partyLeader/anchor charid -> time
local function curagaTarget(members, hpp)
    local hurt = {}
    for _, m in ipairs(members) do
        if m.hpp < (hpp or CURAGA_HPP) then
            table.insert(hurt, m)
        end
    end
    if #hurt < CURAGA_MIN_HURT then
        return nil
    end
    local best, bestCount, bestMissing
    for _, a in ipairs(hurt) do
        local ax, az = a.entity:getXPos(), a.entity:getZPos()
        local count, missing = 0, 0
        for _, b in ipairs(hurt) do
            local dx, dz = b.entity:getXPos() - ax, b.entity:getZPos() - az
            if dx * dx + dz * dz <= CURAGA_RADIUS * CURAGA_RADIUS then
                count   = count + 1
                missing = missing + (b.entity:getMaxHP() - b.entity:getHP())
            end
        end
        if count >= CURAGA_MIN_HURT and (best == nil or count > bestCount) then
            best, bestCount, bestMissing = a, count, missing / count
        end
    end
    return best, bestMissing
end

local function tryCuraga(bot, charId, state, now, members, hpp)
    local target, avgMissing = curagaTarget(members, hpp)
    if target == nil then
        return false
    end
    local key = target.entity:getID()
    if now < (roles.curagaClaimUntil[key] or 0) then
        return false
    end
    if xi.worldbots.magic.curagaMember and xi.worldbots.magic.curagaMember(bot, charId, state, now, target.entity, avgMissing) then
        for _, m in ipairs(members) do
            roles.curagaClaimUntil[m.entity:getID()] = now + CURAGA_CLAIM_SEC
        end
        print(string.format('[heal] %s Curaga on %s - avg missing %d HP', bot:getName(), target.entity:getName(), math.floor(avgMissing)))
        return true
    end
    return false
end

local function hasLivingTank(members, charId)
    for _, m in ipairs(members) do
        if m.role == 'tank' and m.entity:getID() ~= charId then
            return true
        end
    end

    return false
end

-- A party's healer: a White Mage / Scholar, or the stand-in its party named
-- (worldbots_party.lua HEALER_STANDINS - a Red Mage first).
local function healsFor(charId, mainJob)
    if xi.worldbots.jobs.roleOf(mainJob) == 'healer' then
        return true
    end
    local p = GetPlayerByID(charId)
    return p ~= nil and xi.worldbots.party.role(p, charId, GetSystemTime()) == 'healer'
end

-- Who the bot's current target is attacking (nil if nothing).
local function mobTargetId(bot)
    local mob = bot:getTarget()
    if mob == nil or mob:isDead() then
        return nil
    end

    local victim = mob:getTarget()
    return victim and victim:getID() or nil
end

local function abilityReady(charId, abilityId)
    for _, ability in ipairs(GetBotAbilities(charId)) do
        if ability.id == abilityId then
            return ability.ready
        end
    end

    return false
end

-----------------------------------
-- Role behaviours
-----------------------------------

local PLD_SELF_CURE_HPP     = 85
local PLD_HATE_CURE_MISSING = 300 -- a Paladin cures someone missing at least this, for the hate
local PLD_HATE_CURE_SEC     = 6
local PLD_HATE_CURE_MPP     = 60 -- (its MP for Flash first: cures for hate only above this)

-- Is this spell off its recast right now (GetBotSpells reads the engine)?
-- (Flash was tried every 6s against its 45s recast: each "not ready" doubled
-- the spell's back-off, so it was locked out long after it came back - three
-- Flashes from Testpld in a whole fight.)
local FLASH_ID = 112
local function spellReadyNow(charId, spellId)
    for _, s in ipairs(GetBotSpells(charId) or {}) do
        if s.id == spellId then
            return s.ready ~= false
        end
    end
    return false
end

local allianceOthers -- (below)
-----------------------------------
-- Universal party rules (2026-11-27, the user's: "healers should try and
-- rest outside of damage radius, tanks are responsible for moving the enemy
-- to a safe spot so as not to cleave others, and dps need to manage their
-- hate to allow the tank to keep hold"). Boss fights have their own
-- versions (worldbots_strategy.lua).
-----------------------------------
local REAIM_PARTY_SEC   = 15  -- a party tank turns its mob at most this often...
local REAIM_PARTY_WALK  = 3   -- ...walking round for this long
local REAIM_CONE        = math.rad(50)
local REAIM_REACH       = 12  -- allies this close in its front count
local REAIM_BUNCH       = 3   -- ...this many of them (or one resting) and it's turned
local HOLD_GAP_STRICT   = 3000 -- a damage dealer holds its weapon skills this close to the tank's hate (NM / +3 levels)...
local HOLD_GAP_NORMAL   = 800  -- ...or this close on anything else
local COVER_MPP         = 20   -- a healer with this much MP can cover someone
local COVER_YALMS       = 20

-- Is someone else able to cure target - a healer up (not resting), with
-- MP, in reach? (A resting healer stays down when one is.)
function roles.coveredBy(bot, charId, target)
    local states = xi.worldbots._states or {}
    local lists  = { GetBotParty(charId) or {} }
    for _, leaderId in ipairs(GetBotAlliance and GetBotAlliance(charId) or {}) do
        table.insert(lists, GetBotParty(leaderId) or {})
    end
    for _, list in ipairs(lists) do
        for _, m in ipairs(list) do
            if m.charId ~= charId and not m.dead and healsFor(m.charId, m.mainJob) then
                local h  = GetPlayerByID(m.charId)
                local st = states[m.charId]
                if h and not (st and st.healing) and h:getMPP() >= COVER_MPP and h:getZoneID() == target:getZoneID() and
                    h:checkDistance(target) <= COVER_YALMS
                then
                    return true
                end
            end
        end
    end
    return false
end

-- The party's healers in this zone: { entity, resting } (itself left out).
local function partyHealers(bot, charId)
    local states, out = xi.worldbots._states or {}, {}
    for _, m in ipairs(GetBotParty(charId) or {}) do
        if m.charId ~= charId and not m.dead and m.zoneId == bot:getZoneID() and healsFor(m.charId, m.mainJob) then
            local h = GetPlayerByID(m.charId)
            if h then
                local st = states[m.charId]
                table.insert(out, { entity = h, resting = (st and st.healing) and true or false })
            end
        end
    end
    return out
end

-- Healers rest in turns: may this one sit now? (Another resting already:
-- not unless it's nearly dry.)
local TURN_WAIT_MPP = 15
function roles.mayRest(bot, charId)
    if xi.worldbots.jobs.roleOf(bot:getMainJob()) ~= 'healer' or bot:getMPP() < TURN_WAIT_MPP then
        return true
    end
    for _, h in ipairs(partyHealers(bot, charId)) do
        if h.resting then
            return false
        end
    end
    return true
end

-- A hand-over: this resting healer is well up on MP and another is low and
-- standing (waiting its turn) - it gets up so that one can sit.
local HANDOVER_MPP, HANDOVER_LOW = 60, 25
function roles.handOver(bot, charId)
    if xi.worldbots.jobs.roleOf(bot:getMainJob()) ~= 'healer' or bot:getMPP() < HANDOVER_MPP then
        return false
    end
    for _, h in ipairs(partyHealers(bot, charId)) do
        if not h.resting and h.entity:getMPP() < HANDOVER_LOW then
            return true
        end
    end
    return false
end

-- Where a party caster rests: out of its party's mob's reach. Nil = here is
-- fine; else a spot to walk to first.
local REST_CLEAR_YALMS = 12
local REST_AT_YALMS    = 15
function roles.restSpot(bot, charId)
    local nearest, best = nil, REST_CLEAR_YALMS
    for _, m in ipairs(GetBotParty(charId) or {}) do
        local mob = m.engaged and (m.targetId or 0) ~= 0 and GetMobByID(m.targetId) or nil
        if mob and mob:isAlive() and mob:getZoneID() == bot:getZoneID() then
            local d = bot:checkDistance(mob)
            if d < best then
                nearest, best = mob, d
            end
        end
    end
    if nearest == nil then
        return nil
    end
    local dx, dz = bot:getXPos() - nearest:getXPos(), bot:getZPos() - nearest:getZPos()
    local len = math.max(0.5, math.sqrt(dx * dx + dz * dz))
    return { x = nearest:getXPos() + dx / len * REST_AT_YALMS, y = bot:getYPos(), z = nearest:getZPos() + dz / len * REST_AT_YALMS }
end

-- A party tank turns its mob off a resting ally (or a bunch of them): walks
-- round to the clearest side, the mob turning with it. True while it does.
local function partyReaim(bot, charId, state, now, members)
    if state.pReaimUntil then
        if now < state.pReaimUntil then
            if now >= (state.pReaimWalkAt or 0) then
                state.pReaimWalkAt = now + 1
                local sp = state.pReaimSpot
                WalkBotTo(charId, sp.x, sp.y, sp.z)
            end
            return true
        end
        state.pReaimUntil = nil
        local mob = state.pReaimMob and GetMobByID(state.pReaimMob)
        if mob and mob:isAlive() then
            EngageBotTarget(charId, mob:getID())
        end
        return true
    end
    local mob = bot:getTarget()
    if mob == nil or mob:isDead() or now < (state.pReaimAt or 0) then
        return false
    end
    local victim = mob:getTarget()
    if victim == nil or victim:getID() ~= charId then
        return false
    end
    local mobPos = { x = mob:getXPos(), y = mob:getYPos(), z = mob:getZPos() }
    local facing = utils.rotationToAngle(mob:getRotPos())
    local states = xi.worldbots._states or {}
    local bearings, front, resting = {}, 0, false
    for _, m in ipairs(members) do
        local e = m.entity
        if e:getID() ~= charId and not e:isDead() then
            local d = e:checkDistance(mob)
            local b = utils.getWorldAngle(mobPos, { x = e:getXPos(), y = e:getYPos(), z = e:getZPos() })
            if d < 25 then
                table.insert(bearings, b)
            end
            if d < REAIM_REACH and utils.getAngleDifference(facing, b) < REAIM_CONE then
                front = front + 1
                local st = states[e:getID()]
                resting = resting or (st and st.healing) or false
            end
        end
    end
    if not resting and front < REAIM_BUNCH then
        return false
    end
    state.pReaimAt = now + REAIM_PARTY_SEC
    local best, bestGap = facing, -1
    for step = 0, 23 do
        local a, gap = step * math.pi / 12, math.pi
        for _, br in ipairs(bearings) do
            gap = math.min(gap, utils.getAngleDifference(a, br))
        end
        if gap > bestGap then
            best, bestGap = a, gap
        end
    end
    state.pReaimSpot  = utils.getNearPosition(mobPos, 3, best)
    state.pReaimUntil = now + REAIM_PARTY_WALK
    state.pReaimMob   = mob:getID()
    if bot:isEngaged() then
        bot:disengage()
    end
    WalkBotTo(charId, state.pReaimSpot.x, state.pReaimSpot.y, state.pReaimSpot.z)
    return true
end

local function tankAct(bot, charId, state, now, members)
    local victim     = mobTargetId(bot)
    local engagedFor = now - (state.engagedAt or now)
    local lostHate   = victim ~= nil and victim ~= charId

    -- An endgame boss: hate is everything (worldbots_strategy.lua) - Provoke
    -- whenever it's ready, Flash on top when it slips or now and then.
    local wants = xi.worldbots.strategy and xi.worldbots.strategy.tankWants(bot, charId, state, now)
    if not wants and not (xi.worldbots.strategy and xi.worldbots.strategy.inFight(charId)) and
        partyReaim(bot, charId, state, now, members)
    then
        return true -- (turning its mob off the others)
    end
    if wants and bot:hasStatusEffect(xi.effect.WEAKNESS) then
        return false -- (raised and weak: hate now would only kill it again - Testpldb, twice in 16s)
    end
    -- A boss tank's order (Testpld spent its MP on cures and Flashed twice in
    -- ten minutes; Flash was last in line): its abilities, Flash whenever
    -- it's off recast, Provoke, its own cure, then cures for the hate only
    -- with MP to spare - Flash's 25 kept back.
    if wants then
        local pld = bot:getMainJob() == xi.job.PLD
        local climb = wants == 'climb' -- (an off-tank keeping second: lasting hate only - no Provoke)
        if pld then
            local ja = xi.jobAbility or {}
            local list = climb and { ja.SHIELD_BASH or 46 } or { ja.RAMPART or 92, ja.SENTINEL or 48, ja.DEFENDER or 33, ja.SHIELD_BASH or 46 }
            for _, id in ipairs(list) do
                if abilityReady(charId, id) and UseBotAbility(charId, id) then
                    return true
                end
            end
        end
        -- A breather: MP saved - nobody's piling on hate, the healers have it;
        -- Provoke (free) only, Flash only if it's off the tanks, its own cure
        -- only when low. (Four minutes in one: Flash and Cure IV ate the MP
        -- Refresh put back.)
        local breather, onTank = false, true
        if xi.worldbots.strategy.breatherOf then
            breather, onTank = xi.worldbots.strategy.breatherOf(charId)
        end
        if (not breather or not onTank) and spellReadyNow(charId, FLASH_ID) and
           xi.worldbots.magic.castFamily(bot, charId, state, now, 'flash', true) then
            return true
        end
        if not climb and abilityReady(charId, provokeId()) and UseBotAbility(charId, provokeId()) then
            print(string.format('[hate] %s Provoke', bot:getName())) -- (temporary)
            return true
        end
        if pld and bot:getHPP() < (breather and 70 or PLD_SELF_CURE_HPP) and xi.worldbots.magic.cureMember(bot, charId, state, now, bot) then
            return true
        end
        -- Hate that lasts: a Paladin's cures earn it CE, which never decays -
        -- the damage dealers' CE only grows, and every hit it takes costs it
        -- some (Testpld held 0-1,400 against their 4-7,000). Healthy, and
        -- with MP to spare: whoever nearby is missing the most.
        if pld and not breather and now >= (state.pldCureAt or 0) and bot:getHPP() >= 70 and bot:getMPP() >= PLD_HATE_CURE_MPP then
            local best, missing = nil, PLD_HATE_CURE_MISSING
            local pool = {}
            for _, m in ipairs(members or {}) do
                table.insert(pool, m.entity)
            end
            for _, m in ipairs(allianceOthers(bot, charId)) do
                table.insert(pool, m.entity)
            end
            for _, p in ipairs(pool) do
                if p and p:getID() ~= charId and not p:isDead() and bot:checkDistance(p) <= 20 then
                    local m = p:getMaxHP() - p:getHP()
                    if m > missing then
                        best, missing = p, m
                    end
                end
            end
            if best and xi.worldbots.magic.cureMember(bot, charId, state, now, best) then
                state.pldCureAt = now + PLD_HATE_CURE_SEC
                return true
            end
        end
        return false
    elseif xi.worldbots.strategy and xi.worldbots.strategy.inFight(charId) then
        return false -- (an off-tank in a boss fight: the main tank keeps hate)
    end

    if lostHate or engagedFor <= PROVOKE_OPEN_SEC then
        if abilityReady(charId, provokeId()) and UseBotAbility(charId, provokeId()) then
            return true
        end

        if
            lostHate and
            xi.worldbots.magic.castFamily(bot, charId, state, now, 'flash')
        then
            return true
        end
    end

    return false
end

-- The rest of its alliance (the other parties), close by: { entity, hpp, role }.
local ALLIANCE_CARE_YALMS = 20
allianceOthers = function(bot, charId)
    local leaders = GetBotAlliance and GetBotAlliance(charId) or {}
    if #leaders < 2 then
        return {}
    end

    local mine = {}
    for _, m in ipairs(GetBotParty(charId) or {}) do
        mine[m.charId] = true
    end

    local out = {}
    for _, leaderId in ipairs(leaders) do
        if not mine[leaderId] then
            for _, m in ipairs(GetBotParty(leaderId) or {}) do
                local e = not m.dead and GetPlayerByID(m.charId)
                if e and e:getZoneID() == bot:getZoneID() and bot:checkDistance(e) <= ALLIANCE_CARE_YALMS then
                    table.insert(out, { entity = e, hpp = m.hpp, role = xi.worldbots.jobs.roleOf(m.mainJob) })
                end
            end
        end
    end

    return out
end

local BOSS_TANK_HPP        = 80 -- a boss fight: tanks cured below this, ahead of everyone (at 60, Wild Horn and two hits killed them)
local BOSS_OTHER_TANK_HPP  = 75 -- ...another party's tank below this (or with no healer of its own able) - 60 left Testnin to die
local COVER_YALMS          = 20 -- a party's healer counts as looking after a member only this close to it
local ALLIANCE_TANK_HPP    = 75 -- another party's tank, nobody of its own on it: cured below this...
local ALLIANCE_TANK_LOW    = 55 -- ...and below this whoever is
local NEED_TANK_YALMS      = 25 -- a healer doesn't rest with a tank this close below NEED_TANK_HPP...
local NEED_TANK_HPP        = 85
local NEED_ANY_YALMS       = 20 -- ...or anyone this close below NEED_ANY_HPP
local NEED_ANY_HPP         = 60
local BOSS_TANK_URGENT_HPP = 50 -- ...and a second cure on top of one under way only below this
local CURE_CLAIM_SEC       = 4  -- a cure under way on a tank: the other healers leave it this long
local ASSIGNED_TANK_HPP    = 85 -- its own tank (worldbots_strategy.lua assignedTank): cured below this, first
roles.cureClaims = roles.cureClaims or {} -- tank charid -> { by, untilAt }

-- Has this member's party a healer alive with MP to cure it?
-- Has the member's own party a healer looking after it: alive, with MP, not
-- resting, and close enough to cure it? (2026-11-26: Testnin, in another
-- party, was left to die while Testwhmb sat resting near full MP - its own
-- party's healer "counted" from the far side of the fight.)
local function partyHasHealer(memberId)
    local member = GetPlayerByID(memberId)
    for _, p in ipairs(GetBotParty(memberId) or {}) do
        if not p.dead and healsFor(p.charId, p.mainJob) and (p.mpp or 0) >= 15 then
            local h  = GetPlayerByID(p.charId)
            local st = xi.worldbots.internal.peekState and xi.worldbots.internal.peekState(p.charId)
            if h and not (st and st.healing) and (member == nil or h:checkDistance(member) <= COVER_YALMS) then
                return true
            end
        end
    end
    return false
end

-- Before a big cure on someone in danger: Divine Seal (a White Mage, main or
-- sub - the next cure doubles) or Rapture (a Scholar in Light Arts - its next
-- spell stronger). True if it used one (the cure follows next check).
-- (2026-11-26 audit: Divine Seal went only on its own low HP; Rapture never.)
local SEAL_HPP      = 50
local SEAL_BOSS_HPP = 30 -- (a boss fight: only to save someone - the doubled cure doubles its hate too)
local function bigCure(bot, charId, hpp)
    local boss = xi.worldbots.strategy and xi.worldbots.strategy.inFight and xi.worldbots.strategy.inFight(charId)
    if hpp >= (boss and SEAL_BOSS_HPP or SEAL_HPP) or IsBotCasting(charId) then
        return false
    end
    local ja = xi.jobAbility or {}
    if (bot:getMainJob() == xi.job.WHM or bot:getSubJob() == xi.job.WHM) and ja.DIVINE_SEAL and
        not bot:hasStatusEffect(xi.effect.DIVINE_SEAL) and abilityReady(charId, ja.DIVINE_SEAL)
    then
        return UseBotAbility(charId, ja.DIVINE_SEAL) and true or false
    end
    if bot:getMainJob() == xi.job.SCH and ja.RAPTURE and bot:hasStatusEffect(xi.effect.LIGHT_ARTS) and
        not bot:hasStatusEffect(xi.effect.RAPTURE) and abilityReady(charId, ja.RAPTURE)
    then
        return UseBotAbility(charId, ja.RAPTURE) and true or false
    end
    return false
end

-- A Scholar with several of its party hurt: Accession - its next cure goes
-- on all of them (it has no Curaga).
local ACCESSION_HURT = 3
local ACCESSION_HPP  = 70
local function accession(bot, charId, members)
    local ja = xi.jobAbility or {}
    if bot:getMainJob() ~= xi.job.SCH or not ja.ACCESSION or not bot:hasStatusEffect(xi.effect.LIGHT_ARTS) or
        bot:hasStatusEffect(xi.effect.ACCESSION) or not abilityReady(charId, ja.ACCESSION)
    then
        return false
    end
    local n = 0
    for _, m in ipairs(members) do
        n = n + ((m.hpp or 100) < ACCESSION_HPP and 1 or 0)
    end
    return n >= ACCESSION_HURT and UseBotAbility(charId, ja.ACCESSION) and true or false
end

-- In a boss fight with MP to spare and nobody in trouble: Reraise on itself.
local RERAISE_MPP = 50
local function reraiseSelf(bot, charId, state, now)
    if now < (state.reraiseAt or 0) or bot:hasStatusEffect(xi.effect.RERAISE) or bot:getMPP() < RERAISE_MPP or
        IsBotCasting(charId)
    then
        return false
    end
    state.reraiseAt = now + 20
    for _, name in ipairs({ 'RERAISE_III', 'RERAISE_II', 'RERAISE' }) do
        local id = xi.magic.spell[name]
        if id and not bot:hasRecast(xi.recast.MAGIC, id) and CastBotSpell(charId, id, charId) == 0 then
            return true
        end
    end
    return false
end

local RDM_COMPOSURE_LEVEL  = 50
local RDM_CONVERT_IDLE_MPP = 40 -- (between fights: Convert rather than sit for MP)

local function healerAct(bot, charId, state, now, members, fighting)
    -- A boss fight (worldbots_strategy.lua): the tanks first, in its party
    -- or the alliance's - a dead tank is a wipe (Spike Flail on the rest).
    -- (Engaged or not: a healer standing back from a boss isn't "fighting".)
    -- In order, so they don't all cure the same tank and burn the MP: its own
    -- party's tank first; another party's only when that party has no healer
    -- able to (dead, or out of MP) or it's in real danger; and one cure on a
    -- tank at a time (cureClaims) unless it's dropping fast.
    if xi.worldbots.strategy and xi.worldbots.strategy.inFight(charId) then
        -- Its own tank first (a healer per tank): kept up, ahead of the rest -
        -- a stunned Paladin can't cure itself.
        local mine = xi.worldbots.strategy.assignedTank and xi.worldbots.strategy.assignedTank(charId)
        local mineBot = mine and GetPlayerByID(mine)
        if mineBot and not mineBot:isDead() and mineBot:getHPP() < ASSIGNED_TANK_HPP and bot:checkDistance(mineBot) <= 20 and
           xi.worldbots.magic.cureMember(bot, charId, state, now, mineBot) then
            roles.cureClaims[mine] = { by = charId, untilAt = now + CURE_CLAIM_SEC }
            return true
        end
        local tanks = {}
        for _, m in ipairs(members) do
            if m.role == 'tank' then
                table.insert(tanks, m)
            end
        end
        for _, m in ipairs(allianceOthers(bot, charId)) do
            if m.role == 'tank' and (m.hpp < BOSS_OTHER_TANK_HPP or not partyHasHealer(m.entity:getID())) then
                table.insert(tanks, m)
            end
        end
        local open = {}
        for _, m in ipairs(tanks) do
            local claim = roles.cureClaims[m.entity:getID()]
            if claim == nil or claim.by == charId or now >= claim.untilAt or m.hpp < BOSS_TANK_URGENT_HPP then
                table.insert(open, m)
            end
        end
        -- A tank in real danger first; then a Curaga when an area move has
        -- hurt several (the damage dealers bled out one by one behind a tank
        -- that always came first - attempt 18); then the tank.
        local urgent = neediest(open, BOSS_TANK_URGENT_HPP)
        if urgent and bigCure(bot, charId, urgent.hpp or 100) then
            return true
        end
        if urgent and xi.worldbots.magic.cureMember(bot, charId, state, now, urgent.entity) then
            roles.cureClaims[urgent.entity:getID()] = { by = charId, untilAt = now + CURE_CLAIM_SEC }
            return true
        end
        -- Cleansed before the next routine cure (2026-12-04, Tinnin): a tank
        -- under Curse fights on half its HP (Nerve Gas - Testpldb kept it 43s
        -- and died), a paralysed one can't hold hate; a healer under Plague
        -- is drained dry. Ailments otherwise wait till nobody needs a cure.
        for _, m in ipairs(members) do
            local e = m.entity
            local bad = (m.role == 'tank' and (e:hasStatusEffect(xi.effect.CURSE_I) or e:hasStatusEffect(xi.effect.DOOM) or
                            e:hasStatusEffect(xi.effect.PETRIFICATION) or e:hasStatusEffect(xi.effect.PARALYSIS))) or
                        (m.role == 'healer' and e:hasStatusEffect(xi.effect.PLAGUE))
            if bad then
                local okR = xi.worldbots.magic.removeMember(bot, charId, state, now, e)
                print(string.format('[healdiag] %s cleanse %s -> %s', bot:getName(), e:getName(), tostring(okR))) -- TEMP
                if okR then
                    return true
                end
            end
        end
        -- (the other parties' tanks too - Paralyna reaches the alliance:
        -- Roar left Stonefist and Caius paralysed half of Byakko, 2026-12-06)
        for _, m in ipairs(allianceOthers(bot, charId)) do
            local e = m.entity
            if m.role == 'tank' and (e:hasStatusEffect(xi.effect.PARALYSIS) or e:hasStatusEffect(xi.effect.CURSE_I) or
                e:hasStatusEffect(xi.effect.DOOM)) and xi.worldbots.magic.removeMember(bot, charId, state, now, e)
            then
                return true
            end
        end
        if bot:hasStatusEffect(xi.effect.PLAGUE) and xi.worldbots.magic.removeMember(bot, charId, state, now, bot) then
            return true
        end
        -- A boss whose area damage comes on a clock (Meteor every 40s): the
        -- party topped up for the next one, and Shell kept on all of them.
        local soak = xi.worldbots.strategy.soakFight and xi.worldbots.strategy.soakFight(charId)
        if accession(bot, charId, members) then
            return true
        end
        if tryCuraga(bot, charId, state, now, members, soak and SOAK_CURAGA_HPP or nil) then
            return true
        end
        if soak and neediest(members, EMERGENCY_HPP) == nil then
            for _, m in ipairs(members) do
                if xi.worldbots.magic.buffMember(bot, charId, state, now, m.entity, 'shell') then
                    return true
                end
            end
        end
        local tank = neediest(open, BOSS_TANK_HPP)
        if tank and xi.worldbots.magic.cureMember(bot, charId, state, now, tank.entity) then
            roles.cureClaims[tank.entity:getID()] = { by = charId, untilAt = now + CURE_CLAIM_SEC }
            return true
        end
        -- Protect and Shell on its tanks mid-fight, nobody in danger (only
        -- between fights before: Flare and Stonefist tanked Byakko with
        -- neither, 2026-12-06).
        if neediest(members, EMERGENCY_HPP) == nil then
            for _, m in ipairs(members) do
                if m.role == 'tank' and not m.entity:isDead() then
                    for _, name in ipairs({ 'protect', 'shell' }) do
                        if xi.worldbots.magic.buffMember(bot, charId, state, now, m.entity, name) then
                            return true
                        end
                    end
                end
            end
        end
        -- Another party's member about to die with nobody of its own on it.
        local others = {}
        for _, m in ipairs(allianceOthers(bot, charId)) do
            if m.role ~= 'tank' and (m.hpp or 100) < EMERGENCY_HPP and not partyHasHealer(m.entity:getID()) then
                table.insert(others, m)
            end
        end
        local dying = neediest(others, EMERGENCY_HPP)
        if dying and xi.worldbots.magic.cureMember(bot, charId, state, now, dying.entity) then
            return true
        end
        local lowest = 100
        for _, m in ipairs(tanks) do
            lowest = math.min(lowest, m.hpp or 100)
        end
        if neediest(members, EMERGENCY_HPP) == nil and roles.bossRaise(bot, charId, state, now, lowest) then
            return true
        end
        if lowest >= 85 and neediest(members, 70) == nil and reraiseSelf(bot, charId, state, now) then
            return true
        end
    end

    if fighting and neediest(members, EMERGENCY_HPP) == nil and tryCuraga(bot, charId, state, now, members) then
        return true
    end

    -- (a boss fight run on MP - King Behemoth: non-tanks cured lower down,
    -- and lower still in a breather; the tanks are seen to above)
    local inFightHpp = HEAL_IN_FIGHT_HPP
    if xi.worldbots.strategy and xi.worldbots.strategy.soakFight and xi.worldbots.strategy.soakFight(charId) then
        local breather = xi.worldbots.strategy.breatherOf and xi.worldbots.strategy.breatherOf(charId)
        inFightHpp = breather and 50 or 60
    end
    -- In an alliance (any - Dynamis, an NM alliance, a boss): the other
    -- parties' tanks too, ahead of its own party's damage dealers - below
    -- ALLIANCE_TANK_HPP when nobody of theirs is on them, below
    -- ALLIANCE_TANK_LOW whoever is (2026-11-26: "healers need to look after
    -- all tanks not just their own party").
    local otherTanks = {}
    for _, m in ipairs(allianceOthers(bot, charId)) do
        if m.role == 'tank' and ((m.hpp or 100) < ALLIANCE_TANK_LOW or
            ((m.hpp or 100) < ALLIANCE_TANK_HPP and not partyHasHealer(m.entity:getID())))
        then
            table.insert(otherTanks, m)
        end
    end
    local ownTank = nil
    for _, m in ipairs(members) do
        if m.role == 'tank' then
            ownTank = (ownTank == nil or m.hpp < ownTank.hpp) and m or ownTank
        end
    end
    local otherTank = neediest(otherTanks, 100)
    if otherTank and (ownTank == nil or otherTank.hpp < ownTank.hpp) and
        xi.worldbots.magic.cureMember(bot, charId, state, now, otherTank.entity)
    then
        return true
    end

    if fighting and accession(bot, charId, members) then
        return true
    end
    local target = neediest(members, fighting and inFightHpp or HEAL_BETWEEN_HPP)
    if target and fighting and bigCure(bot, charId, target.hpp or 100) then
        return true
    end
    if
        target and
        xi.worldbots.magic.cureMember(bot, charId, state, now, target.entity)
    then
        return true
    end

    -- Ailments: paralysis, silence, slow and the like (worldbots_magic.lua).
    for _, m in ipairs(members) do
        if xi.worldbots.magic.removeMember(bot, charId, state, now, m.entity) then
            return true
        end
    end

    -- In an alliance: the other parties nearby too - someone about to die,
    -- then ailments (a party with no White Mage can't lift petrification).
    local others = allianceOthers(bot, charId)
    if #others > 0 then
        local critical = neediest(others, EMERGENCY_HPP)
        if critical and xi.worldbots.magic.cureMember(bot, charId, state, now, critical.entity) then
            return true
        end
        for _, m in ipairs(others) do
            if xi.worldbots.magic.removeMember(bot, charId, state, now, m.entity) then
                return true
            end
        end
    end

    -- A Red Mage healing (2026-12-02: conserve MP as much as possible):
    -- Composure up first (its own Refresh then lasts three times as long),
    -- its own Refresh, and between fights Convert instead of resting for MP
    -- (its own cures put the HP back).
    if bot:getMainJob() == xi.job.RDM then
        if bot:getMainLvl() >= RDM_COMPOSURE_LEVEL and not bot:hasStatusEffect(xi.effect.COMPOSURE) and
           abilityReady(charId, xi.jobAbility.COMPOSURE) and UseBotAbility(charId, xi.jobAbility.COMPOSURE, 0)
        then
            return true
        end
        if xi.worldbots.magic.buffMember(bot, charId, state, now, bot, 'refresh') then
            return true
        end
        -- (then its party's other healers - Refresh reaches the party only:
        -- Brightbladee, Byakko's only White Mage, never had it, 2026-12-06)
        if fighting and bot:getMPP() >= 40 then
            for _, m in ipairs(members) do
                local e = m.entity
                if m.role == 'healer' and e:getID() ~= charId and not e:isDead() and e:getMaxMP() > 0 and e:getMPP() < 85 and
                    xi.worldbots.magic.buffMember(bot, charId, state, now, e, 'refresh')
                then
                    return true
                end
            end
        end
        local mp = bot:getMaxMP() > 0 and bot:getMP() * 100 / bot:getMaxMP() or 100
        if not fighting and mp < RDM_CONVERT_IDLE_MPP and bot:getHPP() > 80 and not bot:isEngaged() and
           abilityReady(charId, xi.jobAbility.CONVERT) and UseBotAbility(charId, xi.jobAbility.CONVERT, 0)
        then
            xi.worldbots.abilities.note(bot, 'CONVERT', now)
            return true
        end
    end

    if fighting then
        -- Regen on a tank that's taking damage - the alliance's too.
        for _, list in ipairs({ members, allianceOthers(bot, charId) }) do
            for _, m in ipairs(list) do
                if m.role == 'tank' and m.hpp < TANK_REGEN_HPP then
                    if xi.worldbots.magic.buffMember(bot, charId, state, now, m.entity, 'regen') then
                        return true
                    end
                end
            end
        end

        return false
    end

    -- Between fights: Protect and Shell on everyone who lacks them.
    for _, name in ipairs({ 'protect', 'shell' }) do
        for _, m in ipairs(members) do
            if xi.worldbots.magic.buffMember(bot, charId, state, now, m.entity, name) then
                return true
            end
        end
    end

    return false
end

local function supportAct(bot, charId, state, now, members)
    -- Someone about to die: cure first if it can.
    local critical = neediest(members, EMERGENCY_HPP)
    if
        critical and
        xi.worldbots.magic.cureMember(bot, charId, state, now, critical.entity)
    then
        return true
    end

    -- A boss fight: a Red Mage or Scholar raises the fallen too, nobody in danger.
    if critical == nil and xi.worldbots.strategy and xi.worldbots.strategy.inFight(charId) and
       roles.bossRaise(bot, charId, state, now, 100) then
        return true
    end

    -- Ailments it can lift (a RDM's -na from a /WHM, Erase...).
    for _, m in ipairs(members) do
        if xi.worldbots.magic.removeMember(bot, charId, state, now, m.entity) then
            return true
        end
    end

    -- MP first, the healers' above all (2026-11-27: "rdm and brds priority
    -- should be to keep the mp refresh on the healers at all times ...
    -- Refresh on tanks is lower priority than refresh on healers or haste on
    -- dps"). Its own Refresh first - it keeps nobody up without MP - then the
    -- healers' (in a boss fight the alliance's too), then Haste on the front
    -- line, then Refresh on everyone else with MP.
    local everyone = {}
    for _, m in ipairs(members) do
        table.insert(everyone, m)
    end
    if xi.worldbots.strategy and xi.worldbots.strategy.inFight(charId) then
        for _, m in ipairs(allianceOthers(bot, charId)) do
            table.insert(everyone, m)
        end
    end
    local function refreshOn(list)
        for _, wanted in ipairs(list) do
            for _, m in ipairs(everyone) do
                if
                    m.role == wanted and m.entity:getID() ~= charId and m.entity:getMaxMP() > 0 and
                    xi.worldbots.magic.buffMember(bot, charId, state, now, m.entity, 'refresh')
                then
                    return true
                end
            end
        end
        return false
    end

    if bot:getMaxMP() > 0 and xi.worldbots.magic.buffMember(bot, charId, state, now, bot, 'refresh') then
        return true
    end
    if refreshOn({ 'healer' }) then
        return true
    end

    -- Haste on the front line: tank first, then damage dealers.
    for _, wanted in ipairs({ 'tank', 'damage' }) do
        for _, m in ipairs(members) do
            if
                m.role == wanted and
                xi.worldbots.magic.buffMember(bot, charId, state, now, m.entity, 'haste')
            then
                return true
            end
        end
    end

    -- Refresh on the rest with MP: supports, then tanks, then damage dealers.
    if refreshOn({ 'support', 'tank', 'damage' }) then
        return true
    end

    return false
end

-- Damage dealer with the mob on it: hold back so the tank can take it back.
-- ...and before it takes it (outside boss fights - strategy has those): its
-- weapon skills, nukes and abilities held while it's close to the tank's
-- hate. Auto-attacks go on.
local function damageHold(bot, charId, members)
    if not hasLivingTank(members, charId) then
        return false
    end
    if mobTargetId(bot) == charId then
        return true
    end
    local mob = bot:getTarget()
    if mob == nil or mob:isDead() or GetMobHate == nil or
        (xi.worldbots.strategy and xi.worldbots.strategy.inFight(charId))
    then
        return false
    end
    local mine = GetMobHate(mob:getID(), charId)
    if mine == nil then
        return false
    end
    local tankBest = 0
    for _, m in ipairs(members) do
        if m.role == 'tank' and not m.entity:isDead() then
            local t = GetMobHate(mob:getID(), m.entity:getID())
            if t and t.mine > tankBest then
                tankBest = t.mine
            end
        end
    end
    if tankBest <= 0 then
        return false
    end
    local strict = mob:isNM() or mob:getMainLvl() >= bot:getMainLvl() + 3
    return tankBest - mine.mine < (strict and HOLD_GAP_STRICT or HOLD_GAP_NORMAL)
end

-----------------------------------
-- Entry point
-----------------------------------

-- Runs the bot's party role. fighting = in a fight (from combatActions) or
-- between fights. True = it acted (or, for a damage dealer holding back,
-- that nothing else should happen this check).
-- Resting (/heal) in the middle of a party fight, low on MP: does a member
-- within reach need a cure badly enough to get up for it? A healer or
-- support stands for anyone under its in-fight line, anyone else with Cure
-- only for someone about to die. Then it sits again (combatStep).
local REST_STAND_MIN_MP = 8 -- (a Cure I's worth)
function roles.needsCureWhileResting(bot, charId, state, now)
    if bot:getMP() < REST_STAND_MIN_MP or not xi.worldbots.magic.knows(state, 'cure') then
        return false
    end

    local record = xi.worldbots.party.get(bot, charId, now)
    if record == nil then
        return false
    end

    -- (stays down unless it's a real emergency nobody else can cover: a rest
    -- broken throws its stacked ticks away - 2026-11-27)
    for _, m in ipairs(nearbyMembers(bot, charId, record)) do
        local line = m.role == 'tank' and TANK_EMERGENCY_HPP or EMERGENCY_HPP
        if m.hpp < line and not roles.coveredBy(bot, charId, m.entity) then
            return true
        end
    end
    return false
end

local RAISE_WALK_YALMS = 90 -- a fallen party member this far off: the raiser walks over
local RAISE_WALK_MPP   = 10 -- ...with at least this much MP left

function roles.goToFallen(bot, charId, state, now)
    if bot:isEngaged() or IsBotCasting(charId) or not xi.worldbots.magic.knows(state, 'raise') or bot:getMPP() < RAISE_WALK_MPP then
        return false
    end

    -- (a boss fight: not a body at the boss's feet - walked into its breath
    -- to raise one under Kirin, the healers were breathed on too)
    local boss = xi.worldbots.strategy and xi.worldbots.strategy.fightOf and xi.worldbots.strategy.fightOf(charId, now)
    local target, best = nil, RAISE_WALK_YALMS
    for _, m in ipairs(GetBotParty(charId) or {}) do
        local nearBoss = false
        if boss and boss.mob then
            local bx, bz = m.x - boss.mob:getXPos(), m.z - boss.mob:getZPos()
            nearBoss = math.sqrt(bx * bx + bz * bz) < 20
        end
        if m.dead and not nearBoss and m.charId ~= charId and m.zoneId == bot:getZoneID() then
            local dx, dz = m.x - bot:getXPos(), m.z - bot:getZPos()
            local d      = math.sqrt(dx * dx + dz * dz)
            local entity = d > ROLE_RANGE_YALMS - 2 and d < best and GetPlayerByID(m.charId) or nil
            local claim  = entity and roles.raiseClaims[m.charId]
            if entity and not entity:hasRaiseTractorMenu() and (claim == nil or claim.by == charId or now >= claim.untilAt) then
                target, best = entity, d
            end
        end
    end
    if target == nil then
        return false
    end

    if xi.worldbots.travel and xi.worldbots.travel.cover(bot, charId, state, now) then
        return true -- (hidden on the way there)
    end
    if now >= (state.raiseWalkAt or 0) then
        state.raiseWalkAt = now + 2
        WalkBotTo(charId, target:getXPos(), target:getYPos(), target:getZPos())
    end
    return true
end

-- A healer shouldn't be resting: a tank of the alliance near it hurt, or
-- anyone near it in trouble (its own party or another).
function roles.allianceNeed(bot, charId)
    local lists = { GetBotParty(charId) or {} }
    for _, leaderId in ipairs(GetBotAlliance and GetBotAlliance(charId) or {}) do
        table.insert(lists, GetBotParty(leaderId) or {})
    end
    for _, list in ipairs(lists) do
        for _, m in ipairs(list) do
            local b = not m.dead and m.charId ~= charId and GetPlayerByID(m.charId)
            if b and b:getZoneID() == bot:getZoneID() then
                local d = bot:checkDistance(b)
                if ((xi.worldbots.jobs.roleOf(m.mainJob) == 'tank' and d <= NEED_TANK_YALMS and b:getHPP() < NEED_TANK_HPP) or
                    (d <= NEED_ANY_YALMS and b:getHPP() < NEED_ANY_HPP)) and
                    not roles.coveredBy(bot, charId, b) -- (another healer has them: it rests)
                then
                    return true
                end
            end
        end
    end
    return false
end

function roles.act(bot, charId, state, now, fighting)
    local record = xi.worldbots.party.get(bot, charId, now)
    if record == nil then
        return false
    end

    local role    = record.roles[charId] or 'damage'
    local fightRole = xi.worldbots.strategy and xi.worldbots.strategy.roleIn and xi.worldbots.strategy.roleIn(charId)
    if fightRole then
        role = fightRole -- (a boss fight: its role on the team, not in its party)
    end
    local members = nearbyMembers(bot, charId, record)

    -- A White Mage keeps Afflatus Solace up (2026-11-26): its cures leave a
    -- Stoneskin on the target - a shield against the next breath on the tank.
    -- A stance for hours, so whenever it's missing, in a fight or not.
    if bot:getMainJob() == xi.job.WHM and bot:getMainLvl() >= 40 and xi.jobAbility and xi.jobAbility.AFFLATUS_SOLACE and
        not bot:hasStatusEffect(xi.effect.AFFLATUS_SOLACE) and not bot:hasStatusEffect(xi.effect.AFFLATUS_MISERY) and
        now >= (state.solaceAt or 0) and not IsBotCasting(charId)
    then
        state.solaceAt = now + 30
        if UseBotAbility(charId, xi.jobAbility.AFFLATUS_SOLACE) then
            return true
        end
    end

    -- Between fights, anyone who can Raise brings back a fallen member (a
    -- real player too) - who waits for it rather than heading home.
    if not fighting and roles.raiseFallen(bot, charId, state, now) then
        return true
    end

    -- ...and one further off (a puller who fell out by its target) is walked
    -- to: in reach the next check raises it (2026-11-26 - most party deaths
    -- went home: the bodies lay beyond the healer's 20 yalms at camp).
    if not fighting and roles.goToFallen(bot, charId, state, now) then
        return true
    end

    -- Anyone who can cure steps in for a member about to die, whatever their role.
    if
        role ~= 'healer' and
        role ~= 'support' and
        xi.worldbots.magic.knows(state, 'cure')
    then
        local critical = neediest(members, EMERGENCY_HPP)
        if
            critical and
            critical.entity:getID() ~= charId and
            xi.worldbots.magic.cureMember(bot, charId, state, now, critical.entity)
        then
            return true
        end
    end

    if role == 'tank' then
        return fighting and tankAct(bot, charId, state, now, members)
    elseif role == 'healer' then
        local acted = healerAct(bot, charId, state, now, members, fighting)
        -- TEMP healer diagnostic (2026-12-04: why Testpld stayed cursed) - remove after.
        if xi.worldbots.strategy and xi.worldbots.strategy.inFight(charId) and now >= (state.healDiagAt or 0) then
            state.healDiagAt = now + 3
            local names, cursed = {}, {}
            for _, m in ipairs(members) do
                table.insert(names, m.entity:getName() .. ':' .. m.role .. ':' .. tostring(m.hpp))
                if m.entity:hasStatusEffect(xi.effect.CURSE_I) then
                    table.insert(cursed, m.entity:getName())
                end
            end
            print(string.format('[healdiag] %s acted=%s healing=%s casting=%s mp=%d members=[%s] cursed=[%s]', bot:getName(), tostring(acted),
                tostring(bot:hasStatusEffect(xi.effect.HEALING)), tostring(IsBotCasting(charId)), bot:getMP(), table.concat(names, ' '), table.concat(cursed, ' ')))
        end
        if acted then
            return true
        end

        -- Nobody to cure: a fallen member gets raised now, mid-fight, from
        -- the back (not while it's in melee itself, nor with anyone near death).
        return fighting and
            not bot:isEngaged() and
            bot:getHPP() >= RAISE_IN_FIGHT_HPP and
            neediest(members, EMERGENCY_HPP) == nil and
            roles.raiseFallen(bot, charId, state, now)
    elseif role == 'support' then
        return supportAct(bot, charId, state, now, members)
    elseif role == 'damage' then
        return fighting and damageHold(bot, charId, members)
    end

    return false
end

return roles
