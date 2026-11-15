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
--   4. Steps on its target: Box Step (defense down), then Quickstep (evasion
--      down), then Stutter Step (magic evasion down) - each kept up.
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
local STEP_EVERY_SEC = 20    -- no more than one step this often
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

-- Steps: the ability and the first of its five daze levels on the target.
local STEPS =
{
    { id = ja.BOX_STEP,     daze = xi.effect.SLUGGISH_DAZE_1  },
    { id = ja.QUICKSTEP,    daze = xi.effect.LETHARGIC_DAZE_1 },
    { id = ja.STUTTER_STEP, daze = xi.effect.WEAKENED_DAZE_1  },
}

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

local function tryStep(bot, charId, state, ready, now)
    local target = bot:getTarget()
    if target == nil or bot:getTP() < 100 or now < (state.dncStepAt or 0) + STEP_EVERY_SEC then
        return false
    end

    for _, step in ipairs(STEPS) do
        if step.id and ready[step.id] and not hasAnyLevel(target, step.daze) then
            if use(bot, charId, step.id, 'a step') then
                state.dncStepAt = now
                return true
            end
        end
    end

    return false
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
    if trySamba(bot, charId, ready, inParty) then
        return true
    end

    return bot:getTP() < STEP_MAX_TP and tryStep(bot, charId, state, ready, now)
end
