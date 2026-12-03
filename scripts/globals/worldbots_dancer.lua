-----------------------------------
-- xi.worldbots.dancer - a Dancer's TP abilities in a fight (DNC main or sub).
--
-- In order, one per action check:
--   1. Waltzes for whoever needs them - itself, or a party member in reach
--      (20 yalms): Divine Waltz when several are hurt around it, else Curing
--      Waltz on the neediest, the cheapest tier that covers most of what
--      they're missing (dancer.lua: target VIT + own CHR, x multiplier, +
--      base), else the biggest it can afford. Party members are waltzed below
--      PARTY_HPP - higher when the Dancer is the party's healer.
--   2. Healing Waltz to clear a nasty status (poison, paralysis...) off
--      itself or a party member.
--   3. A samba, if none is up: Haste Samba in a party, Drain Samba alone -
--      kept up whatever its TP.
--   4. Flourishes, spending the finishing moves steps give: Reverse Flourish
--      (TP back) at a full five when Building Flourish can't use them, Violent
--      Flourish (a stun) with moves to spare. Building Flourish goes right
--      before the weapon skill (dancer.beforeWeaponSkill, from worldbots.lua).
--   5. ONE step on its target, picked per target: Quickstep (evasion down -
--      as good as accuracy) while it struggles to hit, Box Step (defense
--      down) once it hits reliably (HIT_RATE_OK). Taken to a few stacks
--      (DAZE_STACKS) and refreshed only as it's about to wear off - the rest
--      of its TP goes on the weapon skill. Each step is a finishing move too.
-- Steps spend TP only below STEP_MAX_TP, so the weapon skill still comes;
-- waltzes spend it whenever they're needed. The weapon skill waits for
-- waltzes only while someone in reach is in trouble (DANGER_HPP) and its TP
-- is under SPARE_TP (holdsForWaltz) - past that, there's TP to spare.
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.dancer = xi.worldbots.dancer or {}

local dancer = xi.worldbots.dancer

local WALTZ_HPP      = 55    -- waltz itself below this HP%
local PARTY_HPP      = 50    -- ...a party member below this
local HEALER_HPP     = 70    -- ...or this, when it's the party's healer
local WALTZ_RANGE    = 20    -- Curing / Healing Waltz reach (abilities.sql)
local DIVINE_RADIUS  = 9     -- Divine Waltz heals party members this close (10, with a margin)
local DIVINE_MIN     = 2     -- ...worth it when this many are hurt
local WALTZ_COVER    = 0.7   -- a waltz that heals this share of what's missing is enough
local STEP_MAX_TP    = 900   -- steps only below this TP (save it for the weapon skill)
local SPARE_TP       = 1500  -- above this, never hold the weapon skill for waltzes
local DANGER_HPP     = 60    -- someone in waltz reach below this: hold TP for waltzes (under SPARE_TP)
local DAZE_STACKS    = 3     -- its one step's daze to this level (2 as a sub)...
local DAZE_STACKS_SUB = 2
local DAZE_REFRESH_MS = 10000 -- ...and stepped again only when it has this little left
local HIT_RATE_OK    = 0.85  -- hitting this reliably: Box Step (defense down) over Quickstep
local STEP_MIN_HPP   = 30    -- not on a target nearly dead
local FM_BUILDING_MIN = 1    -- Building Flourish before a weapon skill with at least this many finishing moves
local FM_SPARE       = 4     -- Violent Flourish only with this many (keeps some for Building Flourish)
local FM_FULL        = 5     -- Reverse Flourish at this many when Building Flourish can't use them
local SETTLE_SEC     = 3     -- not in the first seconds of a fight

local ja = xi.jobAbility

-- { id, tp cost, VIT+CHR multiplier, base HP } - as dancer.lua's waltz table.
local WALTZES =
{
    { id = ja.CURING_WALTZ,     tp = 200, mult = 0.25, base =  60 },
    { id = ja.CURING_WALTZ_II,  tp = 350, mult = 0.50, base = 130 },
    { id = ja.CURING_WALTZ_III, tp = 500, mult = 0.75, base = 270 },
    { id = ja.CURING_WALTZ_IV,  tp = 650, mult = 1.00, base = 450 },
    { id = ja.CURING_WALTZ_V,   tp = 800, mult = 1.25, base = 600 },
}

-- Divine Waltz: the whole party around the Dancer.
local DIVINE_WALTZES =
{
    { id = ja.DIVINE_WALTZ,    tp = 400, mult = 0.25, base =  60 },
    { id = ja.DIVINE_WALTZ_II, tp = 800, mult = 0.75, base = 270 },
}

local HEALING_WALTZ_TP = 200
local CLEARABLE =
{
    xi.effect.POISON, xi.effect.PARALYSIS, xi.effect.BLINDNESS, xi.effect.SILENCE,
    xi.effect.SLOW, xi.effect.BIO, xi.effect.DIA, xi.effect.ADDLE, xi.effect.WEIGHT,
}

local SAMBA_EFFECTS = { xi.effect.DRAIN_SAMBA, xi.effect.ASPIR_SAMBA, xi.effect.HASTE_SAMBA }

-- Steps: the ability and the first of its daze levels on the target.
local QUICKSTEP = { id = ja.QUICKSTEP, daze = xi.effect.LETHARGIC_DAZE_1, name = 'Quickstep' } -- evasion down
local BOX_STEP  = { id = ja.BOX_STEP,  daze = xi.effect.SLUGGISH_DAZE_1,  name = 'Box Step'  } -- defense down

-- Finishing moves it holds. The game keeps them all on Finishing Move 1,
-- the count as its power (job_utils/dancer.lua setFinishingMoves: only the
-- icon changes) - reading FINISHING_MOVE_2..5 always came back 1, so the
-- flourishes that wait for 4-5 never came and steps piled moves up unspent.
local function finishingMoves(bot)
    local effect = bot:getStatusEffect(xi.effect.FINISHING_MOVE_1)
    return effect and effect:getPower() or 0
end

-- target: a party member entity (nil = itself / its enemy target).
-- state: given for a Curing / Divine Waltz - its waltz set goes on first
-- (worldbots_gear.lua; the engaged set comes back on the next action check).
local function use(bot, charId, abilityId, what, target, state)
    local targetId = target and target:getID() ~= charId and target:getID() or nil
    if state then
        xi.worldbots.gear.forWaltz(charId, state)
    end

    if not UseBotAbility(charId, abilityId, targetId or 0) then
        return false
    end

    local on = targetId and (' on ' .. target:getName()) or ''
    xi.worldbots.log.event(bot, xi.worldbots.log.DETAIL, 'combat', 'dancer',
        string.format('%s used %s%s (%d TP)', bot:getName(), what, on, bot:getTP()), { ability_id = abilityId })

    -- A waltz on a party member: they warm to the Dancer (worldbots_relations.lua).
    if targetId and xi.worldbots.relations and xi.worldbots.relations.onHelped then
        xi.worldbots.relations.onHelped(charId, targetId, 'cure', os.time())
    end

    return true
end

local function readyAbilities(charId)
    local ready = {}
    for _, ability in ipairs(GetBotAbilities(charId) or {}) do
        if ability.ready then
            ready[ability.id] = true
        end
    end

    return ready
end

-- The daze level a step has put on the target (0 = none), and its time left
-- (ms). Like finishing moves, all of a step's stacks sit on its level-1 daze
-- effect as the power (useStepAbility) - read per effect id it was always 1,
-- under DAZE_MAX for ever, so it stepped every recast and bled its TP away.
local function dazeOf(entity, firstEffect)
    local effect = entity:getStatusEffect(firstEffect)
    if effect then
        return math.max(1, effect:getPower()), effect:getTimeRemaining()
    end

    return 0, 0
end

local function hasAnyLevel(entity, firstEffect)
    for level = 0, 4 do
        if entity:hasStatusEffect(firstEffect + level) then
            return true
        end
    end

    return false
end

local function waltzHeal(bot, target, waltz)
    return math.floor((target:getStat(xi.mod.VIT) + bot:getStat(xi.mod.CHR)) * waltz.mult) + waltz.base
end

-- Living party members in waltz reach (itself first), as { entity, hpp, dist }.
-- Solo: just itself.
local function waltzTargets(bot, charId)
    local result = { { entity = bot, hpp = bot:getHPP(), dist = 0, self = true } }
    for _, m in ipairs(GetBotParty(charId) or {}) do
        if m.charId ~= charId and not m.dead and m.zoneId == bot:getZoneID() then
            local dx, dy, dz = m.x - bot:getXPos(), (m.y or bot:getYPos()) - bot:getYPos(), m.z - bot:getZPos()
            local dist   = math.sqrt(dx * dx + dy * dy + dz * dz)
            local entity = dist <= WALTZ_RANGE and GetPlayerByID(m.charId) or nil
            if entity and not entity:isDead() then
                table.insert(result, { entity = entity, hpp = entity:getHPP(), dist = dist })
            end
        end
    end

    return result
end

-- The HP% a target is waltzed below: itself, or a party member (higher when
-- the Dancer is the party's designated healer).
local function waltzBelow(bot, charId, t, now)
    if t.self then
        return WALTZ_HPP
    end

    local record = xi.worldbots.party and xi.worldbots.party.get and xi.worldbots.party.get(bot, charId, now)
    return (record and record.roles and record.roles[charId] == 'healer') and HEALER_HPP or PARTY_HPP
end

-- The cheapest of these waltzes that heals coverHp, else the biggest it can afford.
local function pickWaltz(bot, target, ready, list, coverHp)
    local tp = bot:getTP()
    local pick, biggest = nil, nil
    for _, waltz in ipairs(list) do
        if waltz.id and ready[waltz.id] and tp >= waltz.tp then
            biggest = waltz
            if pick == nil and waltzHeal(bot, target, waltz) >= coverHp then
                pick = waltz
            end
        end
    end

    return pick or biggest
end

local function tryWaltz(bot, charId, state, ready, now, targets)
    local hurt = {}
    for _, t in ipairs(targets) do
        if t.hpp < waltzBelow(bot, charId, t, now) then
            table.insert(hurt, t)
        end
    end

    if #hurt == 0 then
        return false
    end

    -- Neediest first (itself on ties).
    table.sort(hurt, function(a, b)
        if a.hpp ~= b.hpp then
            return a.hpp < b.hpp
        end

        return a.self == true and b.self ~= true
    end)

    -- Several hurt around it: Divine Waltz heals them all at once.
    local near, mostMissing = 0, 0
    for _, t in ipairs(hurt) do
        if t.dist <= DIVINE_RADIUS then
            near        = near + 1
            mostMissing = math.max(mostMissing, t.entity:getMaxHP() - t.entity:getHP())
        end
    end

    if near >= DIVINE_MIN then
        local divine = pickWaltz(bot, bot, ready, DIVINE_WALTZES, mostMissing * WALTZ_COVER)
        if divine and use(bot, charId, divine.id, 'Divine Waltz', nil, state) then
            return true
        end
    end

    for _, t in ipairs(hurt) do
        local missing = t.entity:getMaxHP() - t.entity:getHP()
        local waltz   = pickWaltz(bot, t.entity, ready, WALTZES, missing * WALTZ_COVER)
        if waltz and use(bot, charId, waltz.id, 'Curing Waltz', t.entity, state) then
            return true
        end
    end

    return false
end

local function tryHealingWaltz(bot, charId, ready, targets)
    if not ready[ja.HEALING_WALTZ] or bot:getTP() < HEALING_WALTZ_TP then
        return false
    end

    for _, t in ipairs(targets) do
        for _, effect in ipairs(CLEARABLE) do
            if effect and t.entity:hasStatusEffect(effect) then
                return use(bot, charId, ja.HEALING_WALTZ, 'Healing Waltz', t.entity)
            end
        end
    end

    return false
end

local function trySamba(bot, charId, ready, inParty)
    for _, effect in ipairs(SAMBA_EFFECTS) do
        if bot:hasStatusEffect(effect) then
            return false
        end
    end

    local tp      = bot:getTP()
    local choices = inParty and
        { { ja.HASTE_SAMBA, 350 }, { ja.DRAIN_SAMBA_III, 400 }, { ja.DRAIN_SAMBA_II, 250 }, { ja.DRAIN_SAMBA, 100 } } or
        { { ja.DRAIN_SAMBA_III, 400 }, { ja.DRAIN_SAMBA_II, 250 }, { ja.DRAIN_SAMBA, 100 }, { ja.HASTE_SAMBA, 350 } }
    for _, choice in ipairs(choices) do
        if choice[1] and ready[choice[1]] and tp >= choice[2] then
            return use(bot, charId, choice[1], 'a samba')
        end
    end

    return false
end

-- How reliably it hits the target (0..1; nil = can't tell).
local function hitRate(bot, target)
    local ok, rate = pcall(function()
        return xi.combat.physicalHitRate.getPhysicalHitRate(bot, target, 0, xi.attackAnimation.RIGHT_ATTACK, false)
    end)
    return ok and type(rate) == 'number' and rate or nil
end

-- Its step for this target, chosen once: Box Step if it already hits well
-- (or has no Quickstep), else Quickstep.
local function stepFor(bot, state, target, ready)
    local pick = state.dncStep
    if pick and pick.targetId == target:getID() then
        return pick.step
    end

    local known = {}
    for _, ability in ipairs(GetBotAbilities(bot:getID()) or {}) do
        known[ability.id] = true
    end

    local step
    local rate = hitRate(bot, target)
    if known[BOX_STEP.id] and (not known[QUICKSTEP.id] or (rate and rate >= HIT_RATE_OK)) then
        step = BOX_STEP
    elseif known[QUICKSTEP.id] then
        step = QUICKSTEP
    end

    state.dncStep = { targetId = target:getID(), step = step }
    return step
end

-- One step, a few stacks, then left alone until it's about to wear off —
-- OR keep building up to 5 Finishing Moves when Reverse Flourish is ready
-- (100 TP step -> 150-450+ TP net gain from Reverse Flourish).
local function tryStep(bot, charId, state, ready, now)
    local target = bot:getTarget()
    if target == nil or bot:getTP() < 100 or target:getHPP() < STEP_MIN_HPP then
        return false
    end

    local step = stepFor(bot, state, target, ready)
    if step == nil or not ready[step.id] then
        return false
    end

    local stacks = bot:getMainJob() == xi.job.DNC and DAZE_STACKS or DAZE_STACKS_SUB
    local level, left = dazeOf(target, step.daze)
    local buildingForReverse = ja.REVERSE_FLOURISH and ready[ja.REVERSE_FLOURISH] and finishingMoves(bot) < FM_FULL
    if level >= stacks and left >= DAZE_REFRESH_MS and not buildingForReverse then
        return false -- (enough on it: TP for the weapon skill)
    end

    if use(bot, charId, step.id, step.name) then
        state.dncStepAt = now
        return true
    end

    return false
end

local everyoneHealthy

-- Spending finishing moves mid-fight (Building Flourish waits for the weapon
-- skill - beforeWeaponSkill):
--   1. Violent Flourish to stun a mob readying a TP move or casting.
--   2. Emergency Reverse Flourish when healing is needed and TP is short.
--   3. Active Reverse Flourish TP battery when TP <= 700 with 3+ FMs, or at
--      full 5 FMs whenever TP < 2500.
local function tryFlourish(bot, charId, ready, healer, reserve)
    local target = bot:getTarget()
    local fm     = finishingMoves(bot)
    if target == nil or fm == 0 then
        return false
    end

    -- Violent Flourish is a stun: only to interrupt - the target readying a TP
    -- move (action 34, its mob skill) or casting (30).
    local action = target.getCurrentAction and target:getCurrentAction() or 0
    if (action == 34 or action == 30) and ja.VIOLENT_FLOURISH and ready[ja.VIOLENT_FLOURISH] then
        return use(bot, charId, ja.VIOLENT_FLOURISH, 'Violent Flourish')
    end

    if ja.REVERSE_FLOURISH and ready[ja.REVERSE_FLOURISH] then
        local tp = bot:getTP()
        -- Emergency Waltz TP: party healer (or anyone hurt) short on TP -> convert 2+ FMs immediately.
        if fm >= 2 and ((healer and tp < (reserve or 350)) or (tp < 350 and not everyoneHealthy(bot, charId))) then
            return use(bot, charId, ja.REVERSE_FLOURISH, 'Reverse Flourish')
        end
        -- Normal TP battery: spend 3+ FMs when low on TP (<= 700), or dump 5 FMs anytime TP < 2500.
        if (fm >= 3 and tp <= 700) or (fm >= FM_FULL and tp < 2500) then
            return use(bot, charId, ja.REVERSE_FLOURISH, 'Reverse Flourish')
        end
    end

    return false
end

-- Right before its weapon skill (worldbots.lua, at 1000 TP): Building
-- Flourish for accuracy, attack and critical hits on it. 'busy' when it used
-- it (the weapon skill comes next check), else nil.
function dancer.beforeWeaponSkill(bot, charId, state, now)
    if bot:getMainJob() ~= xi.job.DNC or not ja.BUILDING_FLOURISH then
        return nil
    end
    if bot:hasStatusEffect(xi.effect.BUILDING_FLOURISH) or finishingMoves(bot) < FM_BUILDING_MIN then
        return nil
    end

    local ready = readyAbilities(charId)
    if ready[ja.BUILDING_FLOURISH] and use(bot, charId, ja.BUILDING_FLOURISH, 'Building Flourish') then
        return 'busy'
    end

    return nil
end

local function isDancer(bot)
    return bot:getMainJob() == xi.job.DNC or bot:getSubJob() == xi.job.DNC
end

-- Waltzes only (itself and the party). Runs before the party role
-- (worldbots.lua), so a Dancer holding back with the mob on it still heals.
-- True if it used one.
function dancer.heal(bot, charId, state, now)
    if not isDancer(bot) then
        return false
    end

    local ready   = readyAbilities(charId)
    local targets = waltzTargets(bot, charId)
    return tryWaltz(bot, charId, state, ready, now, targets) or tryHealingWaltz(bot, charId, ready, targets)
end

-- Hold the weapon skill to keep TP for waltzes? Only while someone in reach
-- (itself included) is below DANGER_HPP, and only under SPARE_TP.
function dancer.holdsForWaltz(bot, charId, now)
    if not isDancer(bot) or bot:getTP() >= SPARE_TP then
        return false
    end

    -- The party's only cure, with more than one monster on it (an add, or
    -- members on different targets): the waltzes come first - no weapon
    -- skill at 1000 TP into a fight that's about to need Curing Waltz II.
    local engine = bot:getPartySize() > 1 and GetBotParty(charId)
    if engine and xi.worldbots.party.otherHealer and not xi.worldbots.party.otherHealer(charId) then
        local targets, distinct = {}, 0
        for _, m in ipairs(engine) do
            if m.engaged and m.targetId and m.targetId ~= 0 and not targets[m.targetId] then
                targets[m.targetId] = true
                distinct = distinct + 1
            end
        end

        if distinct > 1 or #(GetBotPartyAdds(charId, WALTZ_RANGE + 5) or {}) > 0 then
            return true
        end
    end

    for _, t in ipairs(waltzTargets(bot, charId)) do
        if t.hpp < DANGER_HPP then
            return true
        end
    end

    return false
end

-- The party's only healer (no WHM/RDM/SCH... beside it): its TP is the
-- party's cures first. Keeps back enough for its best Curing Waltz; sambas
-- and steps only spend above that, and steps only while everyone's healthy
-- (Helena stepped her TP away as King Arthro's only healer).
local STEP_HEALTHY_HPP = 75

local function onlyHealer(bot, charId)
    if bot:getMainJob() ~= xi.job.DNC or bot:getPartySize() <= 1 then
        return false
    end
    return not (xi.worldbots.party.otherHealer and xi.worldbots.party.otherHealer(charId))
end

local function waltzReserve(bot)
    local lv = bot:getMainLvl()
    return lv >= 70 and 650 or lv >= 45 and 500 or lv >= 30 and 350 or 200
end

-- Keeping its TP for the party's cures (its only healer)? (worldbots_skillchain.lua:
-- not a partner to wait for.)
function dancer.reservesTp(charId)
    local bot = GetPlayerByID(charId)
    return bot ~= nil and onlyHealer(bot, charId)
end

everyoneHealthy = function(bot, charId)
    for _, t in ipairs(waltzTargets(bot, charId)) do
        if t.hpp < STEP_HEALTHY_HPP then
            return false
        end
    end
    return true
end

-- Sambas and steps (and waltzes, if heal didn't run). True if it used an
-- ability (one per action check).
function dancer.act(bot, charId, state, now)
    if not isDancer(bot) then
        return false
    end

    if dancer.heal(bot, charId, state, now) then
        return true
    end

    local ready = readyAbilities(charId)

    if now - (state.engagedAt or now) < SETTLE_SEC then
        return false
    end

    -- A samba up at all times (Haste in a party, Drain alone), whatever the TP.
    local inParty = #(GetBotParty(charId) or {}) > 1
    local healer  = onlyHealer(bot, charId)
    local reserve = healer and waltzReserve(bot) or 0

    if (not healer or bot:getTP() >= reserve + 350) and trySamba(bot, charId, ready, inParty) then
        return true
    end

    if tryFlourish(bot, charId, ready, healer, reserve) then
        return true
    end

    if healer and (bot:getTP() < reserve + 100 or not everyoneHealthy(bot, charId)) then
        return false
    end

    return bot:getTP() < STEP_MAX_TP + reserve and tryStep(bot, charId, state, ready, now)
end
