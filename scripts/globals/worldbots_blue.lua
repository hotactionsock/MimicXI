-----------------------------------
-- xi.worldbots.blue - Blue Magic, first pass (BLU main).
--
-- Learning: the engine's, as for players (a BLU that helps defeat a monster
-- that used a learnable skill may learn the spell - blueutils::TryLearningSpells)
-- - but bots kill too fast for monsters' moves to come out, and low level
-- BLUs knew next to nothing (one spell by 24). So a BLU main also learns
-- each Blue Magic spell when its level reaches it (blue.learnSpells).
-- What's new here:
--   * Setting: out of combat, it fills its slots and set points with the
--     best of what it has learned (SPELLS: each spell's role and worth),
--     whenever that changes - a level up, a newly learned spell
--     (SetBotBlueSpells: the set-spells menu's own rules).
--   * Using, in a fight (worldbots_magic.lua magic.combat):
--       1. a cure when it - or, with Healing Breeze, a party member near it -
--          is low (CURE_HPP)
--       2. a missing self buff (Cocoon, Refueling, Metallic Body...)
--       3. an MP drain when its MP is low
--       4. its best damage spell, every DAMAGE_EVERY_SEC, keeping
--          MP_RESERVE of its MP back for cures.
-- Left out for now: area damage (it would pull the monsters around the
-- target), sleeps (they'd wake the target up to be hit... or not), and the
-- enfeebles.
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.blue = xi.worldbots.blue or {}

local blue = xi.worldbots.blue

local PLAN_EVERY_SEC   = 300   -- look at its set this often (out of combat)
local CURE_HPP         = 50    -- cure itself below this
local PARTY_CURE_HPP   = 40    -- ...a party member near it (Healing Breeze) below this
local BREEZE_RADIUS    = 9     -- Healing Breeze's reach around it (10, with a margin)
local DRAIN_MPP        = 40    -- drain MP below this
local MP_RESERVE       = 0.3   -- damage spells only above this share of its MP
local DAMAGE_EVERY_SEC = 8
local SETTLE_SEC       = 3     -- not in the first seconds of a fight

-- What each spell is for, and how much it's worth having set (higher = set
-- first; damage also scales with the spell's level). buff = its effect.
local SPELLS =
{
    -- Physical damage (single target)
    FOOT_KICK = { role = 'damage', worth = 6 },      POWER_ATTACK = { role = 'damage', worth = 6 },
    SPROUT_SMACK = { role = 'damage', worth = 6 },   WILD_OATS = { role = 'damage', worth = 6 },
    QUEASYSHROOM = { role = 'damage', worth = 6 },   BATTLE_DANCE = { role = 'damage', worth = 7 },
    FEATHER_STORM = { role = 'damage', worth = 7 },  HEAD_BUTT = { role = 'damage', worth = 7 },
    HELLDIVE = { role = 'damage', worth = 7 },       BLUDGEON = { role = 'damage', worth = 7 },
    CLAW_CYCLONE = { role = 'damage', worth = 6 },   SCREWDRIVER = { role = 'damage', worth = 8 },
    GRAND_SLAM = { role = 'damage', worth = 7 },     SMITE_OF_RAGE = { role = 'damage', worth = 8 },
    PINECONE_BOMB = { role = 'damage', worth = 8 },  JET_STREAM = { role = 'damage', worth = 8 },
    UPPERCUT = { role = 'damage', worth = 8 },       TERROR_TOUCH = { role = 'damage', worth = 8 },
    MANDIBULAR_BITE = { role = 'damage', worth = 8 }, SICKLE_SLASH = { role = 'damage', worth = 9 },
    DEATH_SCISSORS = { role = 'damage', worth = 9 }, DIMENSIONAL_DEATH = { role = 'damage', worth = 9 },
    SPIRAL_SPIN = { role = 'damage', worth = 8 },    SEEDSPRAY = { role = 'damage', worth = 8 },
    BODY_SLAM = { role = 'damage', worth = 8 },      FRENETIC_RIP = { role = 'damage', worth = 9 },
    FRYPAN = { role = 'damage', worth = 8 },         HYDRO_SHOT = { role = 'damage', worth = 9 },
    SPINAL_CLEAVE = { role = 'damage', worth = 9 },  HYSTERIC_BARRAGE = { role = 'damage', worth = 10 },
    TAIL_SLAP = { role = 'damage', worth = 8 },      ASURAN_CLAWS = { role = 'damage', worth = 10 },
    CANNONBALL = { role = 'damage', worth = 9 },     DISSEVERMENT = { role = 'damage', worth = 10 },
    RAM_CHARGE = { role = 'damage', worth = 9 },     VERTICAL_CLEAVE = { role = 'damage', worth = 10 },
    -- Magical damage (single target)
    CURSED_SPHERE = nil, -- area
    DEATH_RAY = { role = 'damage', worth = 7 },      MYSTERIOUS_LIGHT = nil, -- area
    BLITZSTRAHL = { role = 'damage', worth = 8 },    MAELSTROM = nil, -- area
    REGURGITATION = { role = 'damage', worth = 8 },  FIRESPIT = { role = 'damage', worth = 9 },
    MAGIC_HAMMER = { role = 'drain', worth = 9 },    EYES_ON_ME = { role = 'damage', worth = 8 },
    MIND_BLAST = { role = 'damage', worth = 8 },
    -- Cures
    POLLEN = { role = 'cure', worth = 10 },          HEALING_BREEZE = { role = 'cure', worth = 12, party = true },
    WILD_CARROT = { role = 'cure', worth = 11 },     MAGIC_FRUIT = { role = 'cure', worth = 13 },
    EXUVIATION = { role = 'cure', worth = 9 },
    -- Self buffs
    COCOON = { role = 'buff', worth = 9, effect = 'DEFENSE_BOOST' },
    METALLIC_BODY = { role = 'buff', worth = 7, effect = 'STONESKIN' },
    REFUELING = { role = 'buff', worth = 11, effect = 'HASTE' },
    FEATHER_BARRIER = { role = 'buff', worth = 6, effect = 'EVASION_BOOST' },
    ZEPHYR_MANTLE = { role = 'buff', worth = 8, effect = 'BLINK' },
    DIAMONDHIDE = { role = 'buff', worth = 9, effect = 'STONESKIN' },
    WARM_UP = { role = 'buff', worth = 8, effect = 'ACCURACY_BOOST' },
    SALINE_COAT = { role = 'buff', worth = 5, effect = 'MAGIC_DEF_BOOST' },
    TRIUMPHANT_ROAR = { role = 'buff', worth = 7, effect = 'ATTACK_BOOST' },
    -- Drains
    BLOOD_DRAIN = { role = 'drain', worth = 6, hp = true },   DIGEST = { role = 'drain', worth = 7, hp = true },
    MP_DRAINKISS = { role = 'drain', worth = 8 },
}

-- How many of each role are worth setting before the rest are worth less.
local ROLE_WANT = { cure = 2, buff = 3, drain = 1, damage = 99 }

local byId = nil -- spellId -> { name, role, worth, ... }

local function spellsById()
    if byId then
        return byId
    end

    byId = {}
    for name, def in pairs(SPELLS) do
        local id = xi.magic.spell[name]
        if id then
            byId[id] = { name = name, role = def.role, worth = def.worth, party = def.party, hp = def.hp,
                         effect = def.effect and xi.effect[def.effect] or nil }
        end
    end

    return byId
end

local function prettyName(name)
    return (name:lower():gsub('_', ' '):gsub('^%l', string.upper))
end

-- The set it should have: learned spells by worth (a role's later picks
-- worth less), fitting its slots and points. Spell ids, best first.
local function chooseSet(bot, info)
    local known = spellsById()
    local level = bot:getMainJob() == xi.job.BLU and bot:getMainLvl() or math.floor(bot:getMainLvl() / 2)

    local candidates = {}
    for _, s in ipairs(info.learned) do
        local def = known[s.id]
        if def and s.level <= level then
            local score = def.worth + (def.role == 'damage' and s.level / 10 or 0)
            table.insert(candidates, { id = s.id, points = s.points, role = def.role, score = score })
        end
    end

    table.sort(candidates, function(a, b)
        return a.score > b.score
    end)

    local chosen, points, taken = {}, 0, {}
    for pass = 1, 2 do
        for _, c in ipairs(candidates) do
            local roleCount = taken[c.role] or 0
            local wanted    = pass == 2 or roleCount < ROLE_WANT[c.role]
            if not c.picked and wanted and #chosen < info.slots and points + c.points <= info.points then
                table.insert(chosen, c.id)
                points        = points + c.points
                taken[c.role] = roleCount + 1
                c.picked      = true
            end
        end
    end

    return chosen
end

-- Out of combat: sets its spells, if the best set has changed.
function blue.plan(bot, charId, state, now)
    if
        GetBotBlueSpells == nil or
        bot:isEngaged() or
        (bot:getMainJob() ~= xi.job.BLU and bot:getSubJob() ~= xi.job.BLU)
    then
        return false
    end

    local b = state.blue or {}
    state.blue = b

    local info = GetBotBlueSpells(charId)
    if info == nil then
        return false
    end

    local key = string.format('%d:%d:%d:%d', bot:getMainJob(), bot:getMainLvl(), info.slots, #info.learned)
    if b.key == key and now < (b.planAt or 0) then
        return false
    end

    b.key, b.planAt = key, now + PLAN_EVERY_SEC

    local want = chooseSet(bot, info)
    local have = {}
    for _, s in ipairs(info.learned) do
        if s.set then
            have[s.id] = true
        end
    end

    local same = true
    for _, id in ipairs(want) do
        same = same and have[id] == true
        have[id] = nil
    end

    if same and next(have) == nil then
        return false
    end

    local count = SetBotBlueSpells(charId, want)
    local names = {}
    for _, id in ipairs(want) do
        local def = spellsById()[id]
        table.insert(names, def and prettyName(def.name) or tostring(id))
    end

    xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'magic', 'blue_set',
        string.format('%s set %d blue magic spells: %s', bot:getName(), count, table.concat(names, ', ')),
        { spells = want })

    if xi.worldbots.magic and xi.worldbots.magic.refresh then
        xi.worldbots.magic.refresh(bot, charId, state, now, true)
    end

    return true
end

-- The set spells it can cast now, of a role (from its castable spells).
local function castable(bot, m, role, now)
    local list = {}
    for id, def in pairs(spellsById()) do
        local spell = m.spells[id]
        if def.role == role and spell and spell.mpCost <= bot:getMP() and now >= (m.blocked[id] or 0) then
            table.insert(list, { id = id, def = def, mp = spell.mpCost })
        end
    end

    table.sort(list, function(a, b)
        return a.def.worth > b.def.worth
    end)

    return list
end

local function hurtNear(bot, charId)
    for _, m in ipairs(GetBotParty(charId) or {}) do
        if m.charId ~= charId and not m.dead and m.zoneId == bot:getZoneID() and m.hpp < PARTY_CURE_HPP then
            local dx, dz = m.x - bot:getXPos(), m.z - bot:getZPos()
            if math.sqrt(dx * dx + dz * dz) <= BREEZE_RADIUS then
                return true
            end
        end
    end

    return false
end

-- In a fight: one blue spell if one fits now. True if it started casting.
-- m: its magic state; cast: worldbots_magic's cast.
function blue.act(bot, charId, state, m, now, cast)
    if bot:getMainJob() ~= xi.job.BLU then
        return false
    end

    local b = state.blue or {}
    state.blue = b

    -- 1. Cures.
    local selfLow  = bot:getHPP() < CURE_HPP
    local partyLow = hurtNear(bot, charId)
    if selfLow or partyLow then
        for _, s in ipairs(castable(bot, m, 'cure', now)) do
            if (selfLow or s.def.party) and cast(bot, charId, m, s.id, now) then
                return true
            end
        end
    end

    if now - (state.engagedAt or now) < SETTLE_SEC then
        return false
    end

    -- 2. Self buffs it's missing.
    for _, s in ipairs(castable(bot, m, 'buff', now)) do
        if s.def.effect and not bot:hasStatusEffect(s.def.effect) and cast(bot, charId, m, s.id, now) then
            return true
        end
    end

    local target = bot:getTarget()
    if target == nil or target:isDead() then
        return false
    end

    -- 3. MP (or HP) back from the target.
    for _, s in ipairs(castable(bot, m, 'drain', now)) do
        local want = s.def.hp and bot:getHPP() < 60 or (not s.def.hp and bot:getMPP() < DRAIN_MPP)
        if want and cast(bot, charId, m, s.id, now) then
            return true
        end
    end

    -- 4. Damage, keeping MP back for cures.
    if now < (b.damageAt or 0) then
        return false
    end

    for _, s in ipairs(castable(bot, m, 'damage', now)) do
        if bot:getMP() - s.mp >= bot:getMaxMP() * MP_RESERVE and cast(bot, charId, m, s.id, now) then
            b.damageAt = now + DAMAGE_EVERY_SEC
            return true
        end
    end

    return false
end

-- Teaches a BLU main every Blue Magic spell its level allows: its Blue Mage
-- level from the spell list (GetSpell:getLevel - canLearnSpell won't do: the
-- engine counts Blue Magic usable only once it's set). Out of combat
-- (upkeep). Blue Magic is ids 512-767.
local BLUE_FIRST, BLUE_LAST = 512, 767
function blue.learnSpells(bot)
    if bot:getMainJob() ~= xi.job.BLU then
        return 0
    end
    local level, learned = bot:getMainLvl(), 0
    for id = BLUE_FIRST, BLUE_LAST do
        local spell = not bot:hasSpell(id) and GetSpell(id)
        local need  = spell and spell:getLevel(xi.job.BLU) or 0
        if need > 0 and need <= level then
            bot:addSpell(id, { silentLog = true, saveToDB = true })
            learned = learned + 1
        end
    end
    if learned > 0 then
        xi.worldbots.log.event(bot, xi.worldbots.log.DETAIL, 'magic', 'learned_spell',
            string.format('%s learned %d new blue magic spell%s', bot:getName(), learned, learned == 1 and '' or 's'), { count = learned })
    end
    return learned
end

return blue
