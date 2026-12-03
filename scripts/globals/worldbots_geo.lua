-----------------------------------
-- xi.worldbots.geo - a Geomancer's colures and luopan (GEO main), in a fight
-- and between fights.
--
-- Called from xi.worldbots.magic.combat (geo.act) and magic.idle (geo.idle).
--
-- What it keeps up, from the first it knows of each list (by its party):
--   mostly melee  - Indi: Haste, Fury, Precision, Regen
--                   Geo:  Frailty (on the enemy), else Fury on the melee
--   mostly casters- Indi: Acumen, Refresh, Focus
--                   Geo:  Malaise (on the enemy), else Acumen on itself
--   solo          - Indi: Regen, Fury     Geo: Frailty, Slow, Torpor
--   a boss fight  - its Indi from the caster list (it stands back, its aura
--                   reaches only those near it) - or, with Entrust ready, the
--                   melee Indi on the tank; Geo as its party
-- Indi- auras are around the Geomancer; a Geo- spell's luopan sits where it's
-- cast - an enemy debuff on the enemy, an ally buff on a melee member (the
-- tank first) or itself.
--
-- Job abilities:
--   Blaze of Glory (60) just before a Geo- spell
--   Ecliptic Attrition (25) - a stronger luopan, faster drain - in an ordinary
--     fight; Lasting Emanation (25) - a slower drain - in a boss fight
--   Life Cycle (50) - HP to a failing luopan
--   Dematerialize (70) - a luopan in a boss fight that's taking damage
--   Bolster (1, an hour) - a boss fight, once its luopan is down
--   Full Circle (5) - its luopan when the fight's over, or left behind by an
--     enemy that moved off (MP back); Radial Arcana / Mending Halation (75)
--     instead, when the party's MP / HP is low
-- A handbell in the ranged slot counts toward its potency: the best it has
-- is kept on (equipBell).
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.geo = xi.worldbots.geo or {}

local geo = xi.worldbots.geo

local SETTLE_SEC        = 2    -- not in the first seconds of a fight
local INDI_RECHECK_SEC  = 4    -- don't try the same Indi again this soon
local LUOPAN_DRIFT      = 8    -- an enemy luopan this far from its enemy: recall it
local LIFE_CYCLE_HPP    = 40   -- luopan below this...
local LIFE_CYCLE_SELF   = 70   -- ...and itself above this: Life Cycle
local DEMAT_HPP         = 70   -- boss fight luopan below this: Dematerialize
local ARCANA_MPP        = 50   -- party mages' average MP below this: Radial Arcana
local HALATION_HPP      = 60   -- party's average HP below this: Mending Halation
local BOLSTER_MOB_HPP   = 70   -- a boss fight with this much of the boss left: Bolster
local PARTY_NEAR        = 20

local ja = xi.jobAbility
local sp = xi.magic.spell

local MELEE_JOBS =
{
    [xi.job.WAR] = true, [xi.job.MNK] = true, [xi.job.THF] = true, [xi.job.PLD] = true, [xi.job.DRK] = true,
    [xi.job.BST] = true, [xi.job.RNG] = true, [xi.job.SAM] = true, [xi.job.NIN] = true, [xi.job.DRG] = true,
    [xi.job.BLU] = true, [xi.job.COR] = true, [xi.job.PUP] = true, [xi.job.DNC] = true, [xi.job.RUN] = true,
}
local TANK_JOBS = { [xi.job.PLD] = true, [xi.job.NIN] = true, [xi.job.RUN] = true }

-- Spell lists, by name (resolved on use - enum load order).
local LISTS =
{
    melee  = { indi = { 'INDI_HASTE', 'INDI_FURY', 'INDI_PRECISION', 'INDI_REGEN' },
               geo  = { 'GEO_FRAILTY', 'GEO_FURY', 'GEO_HASTE', 'GEO_PRECISION' } },
    caster = { indi = { 'INDI_ACUMEN', 'INDI_REFRESH', 'INDI_FOCUS' },
               geo  = { 'GEO_MALAISE', 'GEO_ACUMEN', 'GEO_LANGUOR', 'GEO_FOCUS' } },
    -- (a boss fight: it stands with the healers - Refresh first, their MP
    -- decides a long fight - 2026-11-26)
    boss   = { indi = { 'INDI_REFRESH', 'INDI_ACUMEN', 'INDI_FOCUS' } },
    solo   = { indi = { 'INDI_REGEN', 'INDI_FURY', 'INDI_HASTE' },
               geo  = { 'GEO_FRAILTY', 'GEO_SLOW', 'GEO_TORPOR', 'GEO_POISON' } },
}

-- Geo- spells cast on an enemy (the rest go on an ally).
local ENEMY_GEO =
{
    GEO_POISON = true, GEO_FRAILTY = true, GEO_WILT = true, GEO_MALAISE = true, GEO_SLOW = true,
    GEO_TORPOR = true, GEO_SLIP = true, GEO_LANGUOR = true, GEO_PARALYSIS = true, GEO_VEX = true,
    GEO_GRAVITY = true, GEO_FADE = true,
}

local function geoState(state)
    state.geo = state.geo or { indiTry = {} }
    return state.geo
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

local function useAbility(bot, charId, abilityId, message)
    if abilityId and UseBotAbility(charId, abilityId) then
        xi.worldbots.log.event(bot, xi.worldbots.log.DETAIL, 'combat', 'geomancy', message, { ability_id = abilityId })
        return true
    end
    return false
end

local function luopanOf(bot)
    local pet = bot:getPet()
    if pet and not pet:isDead() and pet:getName() == 'Luopan' then
        return pet
    end
    return nil
end

-- Its party here (itself included): melee and caster counts, its tank, and
-- the averages Arcana / Halation look at.
local function partyView(bot, charId)
    local v = { melee = 0, casters = 0, size = 0, members = {}, mpSum = 0, mpN = 0, hpSum = 0 }
    for _, m in ipairs(GetBotParty(charId) or {}) do
        if not m.dead and m.zoneId == bot:getZoneID() then
            v.size = v.size + 1
            table.insert(v.members, m)
            v.hpSum = v.hpSum + (m.hpp or 100)
            if MELEE_JOBS[m.mainJob] then
                v.melee = v.melee + 1
                if TANK_JOBS[m.mainJob] and m.engaged and v.tank == nil then
                    v.tank = m
                end
            elseif m.mainJob ~= xi.job.GEO or m.charId ~= charId then
                v.casters = v.casters + 1
            end
            if m.mainJob == xi.job.WHM or m.mainJob == xi.job.SCH then
                v.healer = v.healer or m -- (Indi-Refresh first: worldbots_geo.lua act)
            end
            if (m.mpp or 0) > 0 and not MELEE_JOBS[m.mainJob] then
                v.mpSum, v.mpN = v.mpSum + m.mpp, v.mpN + 1
            end
        end
    end
    v.hpAvg = v.size > 0 and v.hpSum / v.size or 100
    v.mpAvg = v.mpN > 0 and v.mpSum / v.mpN or 100
    return v
end

-- The enemy its party is fighting: its own target, else one its party is
-- engaged with (it can be standing back resting MP in a boss fight).
local function fightTarget(bot, view)
    local t = bot:getTarget()
    if t and not t:isDead() then
        return t
    end
    for _, m in ipairs(view.members) do
        if m.engaged and (m.targetId or 0) ~= 0 then
            local mob = GetMobByID(m.targetId)
            if mob and mob:isAlive() and mob:getZoneID() == bot:getZoneID() then
                return mob
            end
        end
    end
    return nil
end

-- Is its party still in a fight (it may not be engaged itself)?
function geo.partyFighting(bot, charId)
    if bot:getMainJob() ~= xi.job.GEO then
        return false
    end
    return fightTarget(bot, partyView(bot, charId)) ~= nil
end

local function bossFight(charId, now)
    local strat = xi.worldbots.strategy
    return strat ~= nil and strat.inFight ~= nil and strat.inFight(charId)
end

local function listFor(view, boss)
    if view.size <= 1 then
        return LISTS.solo
    end
    return view.casters > view.melee and LISTS.caster or LISTS.melee
end

-- The first spell of a list it knows and can afford, off recast.
local function firstKnown(bot, m, names, now)
    for _, name in ipairs(names) do
        local id = sp[name]
        local s  = id and m.spells[id]
        if s and s.mpCost <= bot:getMP() and now >= (m.blocked[id] or 0) then
            return id, name
        end
    end
    return nil
end

-- Who an ally Geo- spell goes on: the tank in the fight, else the melee
-- member nearest its enemy, else itself.
local function allyTarget(bot, charId, view, target)
    if view.tank then
        return view.tank.charId
    end
    local best, bestDist = nil, math.huge
    for _, m in ipairs(view.members) do
        if m.charId ~= charId and MELEE_JOBS[m.mainJob] and m.engaged and target then
            local dx, dz = m.x - target:getXPos(), m.z - target:getZPos()
            local d = dx * dx + dz * dz
            if d < bestDist then
                best, bestDist = m.charId, d
            end
        end
    end
    return best or charId
end

-- Keeps the best handbell it has in the ranged slot (it adds to potency).
local BELLS = nil
function geo.equipBell(bot)
    if bot:getMainJob() ~= xi.job.GEO then
        return
    end
    BELLS = BELLS or {
        -- (id, equip level) best first; only the Matre Bell is under 99.
        { xi.item.NEPOTE_BELL, 99 }, { xi.item.EMINENT_BELL, 99 }, { xi.item.FILIAE_BELL, 99 },
        { xi.item.DUNNA, 99 }, { xi.item.MATRE_BELL, 1 },
    }
    for _, b in ipairs(BELLS) do
        if b[1] and bot:getMainLvl() >= b[2] and bot:hasItem(b[1]) then
            if bot:getEquipID(xi.slot.RANGED) ~= b[1] then
                bot:equipItem(b[1], 0, xi.slot.RANGED)
            end
            return
        end
    end
end

-- Recalls its luopan: Radial Arcana or Mending Halation when the party
-- needs it (75), else Full Circle. True if it used one.
local function recall(bot, charId, ready, view, why)
    if view.mpN > 0 and view.mpAvg < ARCANA_MPP and ready[ja.RADIAL_ARCANA] then
        return useAbility(bot, charId, ja.RADIAL_ARCANA, string.format('%s gave up its luopan for its party\'s MP (Radial Arcana)', bot:getName()))
    end
    if view.hpAvg < HALATION_HPP and ready[ja.MENDING_HALATION] then
        return useAbility(bot, charId, ja.MENDING_HALATION, string.format('%s gave up its luopan to heal its party (Mending Halation)', bot:getName()))
    end
    if ready[ja.FULL_CIRCLE] then
        return useAbility(bot, charId, ja.FULL_CIRCLE, string.format('%s recalled its luopan (%s)', bot:getName(), why))
    end
    return false
end

-- Its luopan's upkeep in a fight. True if it used an ability.
local function tendLuopan(bot, charId, g, ready, luopan, target, boss, now)
    local hpp = luopan:getHPP()

    if hpp < LIFE_CYCLE_HPP and bot:getHPP() > LIFE_CYCLE_SELF and ready[ja.LIFE_CYCLE] then
        return useAbility(bot, charId, ja.LIFE_CYCLE, string.format('%s gave its luopan some of its HP (Life Cycle)', bot:getName()))
    end

    if boss and hpp < DEMAT_HPP and ready[ja.DEMATERIALIZE] then
        return useAbility(bot, charId, ja.DEMATERIALIZE, string.format('%s made its luopan untouchable (Dematerialize)', bot:getName()))
    end

    -- Freshly placed: make it count for the fight ahead.
    if not g.boosted then
        local want = boss and ja.LASTING_EMANATION or ja.ECLIPTIC_ATTRITION
        if target and target:getHPP() > 50 and ready[want] then
            g.boosted = true
            return useAbility(bot, charId, want, string.format('%s used %s on its luopan', bot:getName(),
                boss and 'Lasting Emanation' or 'Ecliptic Attrition'))
        end
    end

    if boss and not g.bolstered and target and target:getHPP() >= BOLSTER_MOB_HPP and ready[ja.BOLSTER] then
        g.bolstered = true
        return useAbility(bot, charId, ja.BOLSTER, string.format('%s used Bolster', bot:getName()))
    end

    return false
end

-- In a fight (magic.combat): colures, the luopan and its abilities. True if
-- it cast or used something.
function geo.act(bot, charId, state, m, now, cast)
    if bot:getMainJob() ~= xi.job.GEO then
        return false
    end
    if state.engagedAt and now - state.engagedAt < SETTLE_SEC then
        return false
    end

    local g      = geoState(state)
    local view   = partyView(bot, charId)
    local target = fightTarget(bot, view)
    local boss   = bossFight(charId, now)
    local list   = listFor(view, boss)
    local ready  = readyAbilities(charId)
    local luopan = luopanOf(bot)

    -- 1. The luopan: left behind by an enemy that moved off, or its enemy
    --    gone - recall it; otherwise look after it.
    if luopan then
        local stranded = g.enemyGeo and (target == nil or target:isDead() or g.targetId ~= target:getID() or
                         luopan:checkDistance(target) > LUOPAN_DRIFT)
        if stranded and recall(bot, charId, ready, view, 'its enemy had moved') then
            g.enemyGeo = nil
            return true
        end
        -- (No recall ready yet: look after it meanwhile.)
        if tendLuopan(bot, charId, g, ready, luopan, target, boss, now) then
            return true
        end
    end

    -- 2. Its Indi- colure. In a boss fight it stands back: the melee colure on
    --    the tank with Entrust, if it can; else one for the casters near it.
    if not bot:hasStatusEffect(xi.effect.COLURE_ACTIVE) then
        -- (with a healer in the party, Indi-Refresh first in any fight - its
        -- healers' MP comes before anything else, 2026-11-27)
        local names = boss and LISTS.boss.indi or list.indi
        if not boss and view.healer then
            names = { 'INDI_REFRESH' }
            for _, n in ipairs(list.indi) do
                if n ~= 'INDI_REFRESH' then
                    table.insert(names, n)
                end
            end
        end
        local id, name = firstKnown(bot, m, names, now)
        if id and now >= (g.indiTry[id] or 0) then
            g.indiTry[id] = now + INDI_RECHECK_SEC
            if cast(bot, charId, m, id, now) then
                return true
            end
        end
    end
    if boss and view.tank and ready[ja.ENTRUST] then
        local id = firstKnown(bot, m, LISTS.melee.indi, now)
        if id and useAbility(bot, charId, ja.ENTRUST, string.format('%s entrusted a colure to %s', bot:getName(), tostring(view.tank.charId))) then
            g.entrustSpell, g.entrustTo = id, view.tank.charId
            return true
        end
    end
    if g.entrustSpell and bot:hasStatusEffect(xi.effect.ENTRUST) then
        if cast(bot, charId, m, g.entrustSpell, now, g.entrustTo) then
            g.entrustSpell = nil
            return true
        end
    end

    -- 3. Its Geo- spell, if it has no luopan: an enemy debuff on the enemy,
    --    else an ally buff on its melee (or itself).
    if luopan == nil and target and not target:isDead() then
        local id, name = firstKnown(bot, m, list.geo, now)
        if id then
            if ready[ja.BLAZE_OF_GLORY] and useAbility(bot, charId, ja.BLAZE_OF_GLORY,
                string.format('%s used Blaze of Glory', bot:getName())) then
                return true
            end
            local enemy = ENEMY_GEO[name] == true
            local on    = not enemy and allyTarget(bot, charId, view, target) or nil
            if cast(bot, charId, m, id, now, on ~= charId and on or nil) then
                g.enemyGeo, g.targetId, g.boosted = enemy, enemy and target:getID() or nil, false
                return true
            end
        end
    end

    return false
end

-- Between fights (magic.idle): its luopan back (MP refunded, or the party's
-- MP / HP topped up), and its handbell on. True if it did something.
function geo.idle(bot, charId, state, now)
    if bot:getMainJob() ~= xi.job.GEO then
        return false
    end
    geo.equipBell(bot)

    local g = geoState(state)
    g.bolstered = nil
    if luopanOf(bot) then
        g.enemyGeo = nil
        return recall(bot, charId, readyAbilities(charId), partyView(bot, charId), 'the fight was over')
    end
    return false
end

-----------------------------------
-- Learning: until its spells can be bought or found, a Geomancer learns each
-- Indi-/Geo- spell (and its -ra nukes) when it reaches the level - from the
-- engine's own job and level check (canLearnSpell -> CanUseSpell, reading
-- spell_list.jobs).
-----------------------------------
local LEARN = nil

local function learnList()
    if LEARN then
        return LEARN
    end
    LEARN = {}
    for name, id in pairs(sp) do
        if type(id) == 'number' and (name:find('^INDI_') or name:find('^GEO_') or name:find('RA$') or name:find('RA_II$')) then
            table.insert(LEARN, { id = id, name = name })
        end
    end
    return LEARN
end

-- Teaches a GEO main the colures its level allows (CanBotLearnSpell: the
-- engine's own job and level check). Out of combat (upkeep).
function geo.learnSpells(bot)
    if bot:getMainJob() ~= xi.job.GEO then
        return
    end
    for _, s in ipairs(learnList()) do
        if not bot:hasSpell(s.id) and bot:canLearnSpell(s.id) == 0 then
            bot:addSpell(s.id, { silentLog = true, saveToDB = true })
            xi.worldbots.log.event(bot, xi.worldbots.log.DETAIL, 'magic', 'learned_spell',
                string.format('%s learned %s', bot:getName(), s.name:lower():gsub('_', '-', 1):gsub('_', ' ')), { spell_id = s.id })
        end
    end
end

return geo
