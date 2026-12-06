-----------------------------------
-- xi.worldbots.magic - spellcasting for world bots (Phase 3).
--
-- Used by scripts/globals/worldbots.lua. Casting itself is engine-side
-- (CastBotSpell -> CPlayerController::Cast), so every player rule applies:
-- job/level gates, MP, recast, silence, range and interruption.
--
-- How a bot chooses a spell:
--   * Spells come in FAMILIES (Cure, Protect, Dia, Fire...), each a list of
--     tiers. A bot uses the best tier it knows, can afford and is off recast.
--   * Every bot uses what its spells allow for itself: cures, self-buffs,
--     Utsusemi. So a WAR/WHM cures itself and a NIN keeps shadows up.
--   * Offensive magic (nukes, enfeebles) depends on the main job's CASTER
--     PROFILE: what it nukes with, which enfeebles it opens a fight with, how
--     much MP it keeps back for cures, and whether it stands off at range.
--
-- State kept in the bot's worldbots scratch state (state.magic):
--   spells     = { [spellId] = { id, mpCost, ... } }  -- from GetBotSpells
--   level      = main level when the list was read (re-read on level-up)
--   job        = main job when the profile/range was applied
--   blocked    = { [spellId] = until }                 -- back-off after failed casts
--   fails      = { [spellId] = n }                     -- failures in a row (back-off doubles)
--   range      = stand-off range last sent to the engine
--   fight      = { targetId, tries = { [family] = n } } -- per-fight enfeeble bookkeeping
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.magic = xi.worldbots.magic or {}

local magic = xi.worldbots.magic

-- Engine cast results (botutils::BotCastResult)
local CAST_OK        = 0
local CAST_NOT_READY = 1
local CAST_NO_MP     = 2
local CAST_NO_TARGET = 3
local CAST_INVALID   = 4

local SPELL_REFRESH_SEC      = 5 * 60 -- re-read the spell list this often anyway (new scrolls learned)
local BLOCK_NOT_READY_SEC    = 2      -- back-off after a cast that couldn't start...
local BLOCK_MAX_SEC          = 120    -- ...doubling on each failure in a row, up to this
local BLOCK_NO_TARGET_SEC    = 2
local BLOCK_INVALID_SEC      = 60

local URGENT_CURE_HPP        = 45     -- in a fight, cure before anything else below this
local COMBAT_CURE_HPP        = 60     -- in a fight, cure when nothing better to do below this
local IDLE_CURE_HPP          = 75     -- between fights, cure instead of resting below this...
local IDLE_CURE_MIN_MPP      = 50     -- ...if MP is at least this
local CURE_UNDERSHOOT_CHANCE = 0.1    -- now and then cast one Cure tier lower than needed
local DRAIN_BELOW_HPP        = 70
local ASPIR_BELOW_MPP        = 60
local ENFEEBLE_MAX_TRIES     = 2      -- per family per fight (resists cost MP)
local REST_BELOW_MPP         = 30     -- casters rest between fights below this MP%...
local PARTY_STANDOFF_YALMS   = 15     -- pure casters in a party stay at least this far from the target
local BURST_MIN_LEFT_MS      = 1500   -- only start a magic burst with at least this long left in the window
local REST_UNTIL_MPP         = 90     -- ...until back up to this

-- Rough HP restored per Cure tier: pick the smallest tier that covers the
-- missing HP, so a scratch doesn't cost a Cure IV.
local CURE_TIER_MISSING_HP   = { 0, 60, 140, 300, 500, 650 }

-----------------------------------
-- Families (names resolved to ids on first use, so enum load order doesn't matter)
-----------------------------------

-- kind: 'cure', 'buff' (self, keyed by effect), 'shadows', 'enfeeble' (enemy,
--       keyed by effect), 'nuke', 'drain', 'aspir', 'song' (self, in combat),
--       'travel' (Sneak/Invisible - only cast by worldbots_travel.lua),
--       'enmity' (Flash - only cast by a party tank, worldbots_roles.lua)
-- prebuff: cast between fights when missing (otherwise in-combat upkeep only)
local FAMILY_DEFS =
{
    cure      = { kind = 'cure',     spells = { 'CURE', 'CURE_II', 'CURE_III', 'CURE_IV', 'CURE_V', 'CURE_VI' } },
    raise     = { kind = 'cure',     spells = { 'RAISE', 'RAISE_II', 'RAISE_III', 'ARISE' } }, -- party members only (worldbots_roles.lua)
    curaga    = { kind = 'cure',     spells = { 'CURAGA', 'CURAGA_II', 'CURAGA_III', 'CURAGA_IV', 'CURAGA_V' } }, -- several hurt at once (worldbots_roles.lua)

    protect   = { kind = 'buff', prebuff = true, effect = 'PROTECT',    spells = { 'PROTECT', 'PROTECT_II', 'PROTECT_III', 'PROTECT_IV', 'PROTECT_V' } },
    shell     = { kind = 'buff', prebuff = true, effect = 'SHELL',      spells = { 'SHELL', 'SHELL_II', 'SHELL_III', 'SHELL_IV', 'SHELL_V' } },
    stoneskin = { kind = 'buff', prebuff = true, effect = 'STONESKIN',  spells = { 'STONESKIN' } },
    blink     = { kind = 'buff', prebuff = true, effect = 'BLINK',      spells = { 'BLINK' } },
    aquaveil  = { kind = 'buff', prebuff = true, effect = 'AQUAVEIL',   spells = { 'AQUAVEIL' } },
    phalanx   = { kind = 'buff', prebuff = true, effect = 'PHALANX',    spells = { 'PHALANX' } },
    refresh   = { kind = 'buff', prebuff = true, effect = 'REFRESH',    spells = { 'REFRESH', 'REFRESH_II', 'REFRESH_III' } },
    haste     = { kind = 'buff', prebuff = true, effect = 'HASTE',      spells = { 'HASTE', 'HASTE_II' } },
    spikes    = { kind = 'buff', prebuff = true, effect = 'BLAZE_SPIKES', spells = { 'BLAZE_SPIKES' } },
    regen     = { kind = 'buff', effect = 'REGEN',                      spells = { 'REGEN', 'REGEN_II', 'REGEN_III', 'REGEN_IV', 'REGEN_V' } },

    utsusemi  = { kind = 'shadows', prebuff = true,                     spells = { 'UTSUSEMI_ICHI', 'UTSUSEMI_NI', 'UTSUSEMI_SAN' } },

    minuet    = { kind = 'song', effect = 'MINUET',   spells = { 'VALOR_MINUET', 'VALOR_MINUET_II', 'VALOR_MINUET_III', 'VALOR_MINUET_IV', 'VALOR_MINUET_V' } },
    madrigal  = { kind = 'song', effect = 'MADRIGAL', spells = { 'SWORD_MADRIGAL', 'BLADE_MADRIGAL' } },
    march     = { kind = 'song', effect = 'MARCH',    spells = { 'ADVANCING_MARCH', 'VICTORY_MARCH' } },
    ballad    = { kind = 'song', effect = 'BALLAD',   spells = { 'MAGES_BALLAD', 'MAGES_BALLAD_II', 'MAGES_BALLAD_III' } },
    prelude   = { kind = 'song', effect = 'PRELUDE',  spells = { 'HUNTERS_PRELUDE', 'ARCHERS_PRELUDE' } },

    dia       = { kind = 'enfeeble', effect = 'DIA',       spells = { 'DIA', 'DIA_II', 'DIA_III' } },
    bio       = { kind = 'enfeeble', effect = 'BIO',       spells = { 'BIO', 'BIO_II', 'BIO_III' } },
    paralyze  = { kind = 'enfeeble', effect = 'PARALYSIS', spells = { 'PARALYZE', 'PARALYZE_II' } },
    slow      = { kind = 'enfeeble', effect = 'SLOW',      spells = { 'SLOW', 'SLOW_II' } },
    poison    = { kind = 'enfeeble', effect = 'POISON',    spells = { 'POISON', 'POISON_II' } },
    stun      = { kind = 'enfeeble', effect = 'STUN',      spells = { 'STUN' } }, -- (a boss's TP moves and spells - magic.tryStun)

    fire      = { kind = 'nuke', spells = { 'FIRE', 'FIRE_II', 'FIRE_III', 'FIRE_IV', 'FIRE_V', 'FIRE_VI' } },
    blizzard  = { kind = 'nuke', spells = { 'BLIZZARD', 'BLIZZARD_II', 'BLIZZARD_III', 'BLIZZARD_IV', 'BLIZZARD_V', 'BLIZZARD_VI' } },
    aero      = { kind = 'nuke', spells = { 'AERO', 'AERO_II', 'AERO_III', 'AERO_IV', 'AERO_V', 'AERO_VI' } },
    stone     = { kind = 'nuke', spells = { 'STONE', 'STONE_II', 'STONE_III', 'STONE_IV', 'STONE_V', 'STONE_VI' } },
    thunder   = { kind = 'nuke', spells = { 'THUNDER', 'THUNDER_II', 'THUNDER_III', 'THUNDER_IV', 'THUNDER_V', 'THUNDER_VI' } },
    water     = { kind = 'nuke', spells = { 'WATER', 'WATER_II', 'WATER_III', 'WATER_IV', 'WATER_V', 'WATER_VI' } },
    banish    = { kind = 'nuke', undeadOnly = true, spells = { 'BANISH', 'BANISH_II', 'BANISH_III', 'BANISH_IV', 'BANISH_V' } },

    sneak     = { kind = 'travel', effect = 'SNEAK',     spells = { 'MONOMI_ICHI', 'SNEAK' } },
    invisible = { kind = 'travel', effect = 'INVISIBLE', spells = { 'TONKO_ICHI', 'TONKO_NI', 'INVISIBLE' } },

    flash     = { kind = 'enmity', spells = { 'FLASH' } },

    -- Crowd control on adds (magic.crowdControl) - never the fight's own mob.
    sleep     = { kind = 'enfeeble', spells = { 'SLEEP', 'SLEEP_II' } },
    bind      = { kind = 'enfeeble', spells = { 'BIND' } },
    gravity   = { kind = 'enfeeble', effect = 'WEIGHT', spells = { 'GRAVITY', 'GRAVITY_II' } }, -- (kiting a boss - worldbots_strategy.lua)

    -- Status removal on party members (worldbots_roles.lua healers/support).
    stona     = { kind = 'removal', spells = { 'STONA' } },
    cursna    = { kind = 'removal', spells = { 'CURSNA' } },
    paralyna  = { kind = 'removal', spells = { 'PARALYNA' } },
    silena    = { kind = 'removal', spells = { 'SILENA' } },
    viruna    = { kind = 'removal', spells = { 'VIRUNA' } },
    blindna   = { kind = 'removal', spells = { 'BLINDNA' } },
    poisona   = { kind = 'removal', spells = { 'POISONA' } },
    erase     = { kind = 'removal', spells = { 'ERASE' } },

    drain     = { kind = 'drain', spells = { 'DRAIN', 'DRAIN_II', 'DRAIN_III' } },
    aspir     = { kind = 'aspir', spells = { 'ASPIR', 'ASPIR_II', 'ASPIR_III' } },
}

-- Self-buff upkeep order (most valuable first).
local BUFF_ORDER    = { 'protect', 'shell', 'phalanx', 'refresh', 'haste', 'stoneskin', 'blink', 'aquaveil', 'spikes' }
local NUKE_FAMILIES = { 'fire', 'blizzard', 'aero', 'stone', 'thunder', 'water' }
local HEALER_SPARE_HPP     = 75 -- a party's healer: anyone below this and it saves its MP for cures...
local HEALER_ENFEEBLE_MPP  = 70 -- ...enfeebles only above this...
local HEALER_SELFBUFF_MPP  = 80 -- ...its Blink and Stoneskin only above this

-- Caster profiles by MAIN job. Jobs not listed only cast for themselves
-- (cures, buffs, shadows) - e.g. a WAR/WHM or a NIN.
--   nuke       - casts elemental nukes ('divine' = Banish on undead only)
--   enfeebles  - families to open a fight with (once landed, not recast)
--   songs      - song families to keep up in a fight
--   drain      - uses Drain/Aspir
--   reserve    - fraction of max MP kept back for cures (offence stops below it)
--   standoff   - yalms to stay away from the target when solo (0 = melee)
--   pureCaster - never melees in a party: stands off, and rests when out of MP
--                (auto-attacks only feed the mob TP). Solo it still melees
--                once its MP runs dry, as there's no one else to fight.
local PROFILES = nil

local function profiles()
    if PROFILES then
        return PROFILES
    end

    PROFILES =
    {
        [xi.job.WHM] = { nuke = 'divine', enfeebles = { 'dia', 'paralyze', 'slow' }, reserve = 0.35, standoff = 0, pureCaster = true },
        [xi.job.BLM] = { nuke = true, enfeebles = {}, drain = true, reserve = 0.15, standoff = 15, pureCaster = true },
        [xi.job.RDM] = { nuke = true, enfeebles = { 'dia', 'paralyze', 'slow' }, reserve = 0.3, standoff = 0 },
        [xi.job.SCH] = { nuke = true, enfeebles = { 'dia' }, reserve = 0.3, standoff = 15, pureCaster = true },
        [xi.job.PLD] = { nuke = 'divine', enfeebles = {}, reserve = 0.35, standoff = 0 },
        [xi.job.DRK] = { nuke = false, enfeebles = { 'bio' }, drain = true, reserve = 0.2, standoff = 0 },
        [xi.job.BRD] = { nuke = false, enfeebles = {}, songs = { 'minuet', 'madrigal' }, reserve = 0, standoff = 0 },
        [xi.job.RUN] = { nuke = false, enfeebles = {}, reserve = 0.2, standoff = 0 },
        -- SMN: its avatar fights; it stands back and keeps MP for pacts and perpetuation.
        [xi.job.SMN] = { nuke = false, enfeebles = {}, reserve = 0.3, standoff = 12, pureCaster = true },
        -- GEO: its colures and luopan first (worldbots_geo.lua), nukes with MP
        -- to spare. Near the fight - its Indi- aura reaches only those close to it.
        [xi.job.GEO] = { nuke = true, enfeebles = {}, reserve = 0.3, standoff = 0 },
    }

    return PROFILES
end

-- Resolved families: name -> { def, ids = { tier1, tier2, ... } }
local FAMILIES = nil

-- spellId -> family kind (for picking the gear set to cast in)
local KIND_BY_ID = {}

local function families()
    if FAMILIES then
        return FAMILIES
    end

    FAMILIES = {}
    for name, def in pairs(FAMILY_DEFS) do
        local ids = {}
        for _, spellName in ipairs(def.spells) do
            local id = xi.magic.spell[spellName]
            if id then
                table.insert(ids, id)
            end
        end

        FAMILIES[name] =
        {
            def    = def,
            ids    = ids,
            effect = def.effect and xi.effect[def.effect] or nil,
        }

        for _, id in ipairs(ids) do
            KIND_BY_ID[id] = def.kind
        end
    end

    return FAMILIES
end

-----------------------------------
-- Spell list
-----------------------------------

local function magicState(state)
    state.magic = state.magic or { spells = {}, blocked = {}, fails = {}, level = -1, job = -1, readAt = 0, range = -1 }
    state.magic.owner = state -- the bot's full state, for gear swaps
    return state.magic
end

-- Re-reads the bot's castable spells on level-up, job change, or every few
-- minutes (scrolls get learned by inventory upkeep). Also applies the main
-- job's stand-off range.
function magic.refresh(bot, charId, state, now, force)
    local m     = magicState(state)
    local level = bot:getMainLvl()
    local job   = bot:getMainJob()

    if
        force or
        m.level ~= level or
        m.job ~= job or
        now >= m.readAt + SPELL_REFRESH_SEC
    then
        m.spells = {}
        for _, spell in ipairs(GetBotSpells(charId)) do
            -- Ninjutsu costs no MP - the spell table keeps its ninja tool's item
            -- id where the MP cost goes (Utsusemi: Ichi read as "1179 MP", so no
            -- ninja ever cast it). (GetBotSpells reports 0 itself from the next build.)
            if spell.skill == xi.skill.NINJUTSU then
                spell.mpCost = 0
            end
            m.spells[spell.id] = spell
        end

        m.level  = level
        m.readAt = now
    end

    m.job = job
end

local function inParty(bot)
    return bot:getPartySize() > 1
end

-- Solo: stand off at the profile's range while there's MP to cast with; out
-- of MP, close in and melee instead of standing there. In a party a pure
-- caster always stands off (it rests rather than melee - see partyRest).
local function updateRange(bot, charId, m, profile, canCast)
    -- Out of MP for its spells in this fight: into melee - and it stays there
    -- till the fight's over. (Its MP hovering round the reserve flipped the
    -- answer every few points of regen: it walked in, out, in again.)
    local target   = bot:isEngaged() and bot:getTarget() or nil
    local targetId = target and target:getID() or 0
    if targetId == 0 or m.dryTarget ~= targetId then
        m.dryTarget = nil
    end
    if profile and not canCast and targetId ~= 0 then
        m.dryTarget = targetId
    end
    local range = (profile and canCast and m.dryTarget == nil) and profile.standoff or 0
    if profile and profile.pureCaster and inParty(bot) then
        range = math.max(profile.standoff, PARTY_STANDOFF_YALMS)
    end

    -- Rangers and Corsairs with something to shoot fight from range (worldbots_ranged.lua).
    local shooter = xi.worldbots.ranged and xi.worldbots.ranged.standoff(bot, charId, m, GetSystemTime())
    if shooter then
        range = math.max(range, shooter)
    end

    -- An endgame boss fight sets its own (worldbots_strategy.lua): damage
    -- dealers out of reach till the tank has it, the rest never in melee.
    local forced = xi.worldbots.strategy and xi.worldbots.strategy.combatRange(bot, charId)
    if forced then
        range = forced
    end

    if range ~= m.range then
        SetBotCombatRange(charId, range)
        m.range = range
    end
end

local function profileOf(bot)
    return profiles()[bot:getMainJob()]
end

local function knowsAny(m, family)
    for _, id in ipairs(family.ids) do
        if m.spells[id] then
            return true
        end
    end

    return false
end

-- Best tier of a family the bot knows, can afford and isn't backing off from.
-- maxTier caps the tier (cures sized to the damage).
local function bestOf(bot, m, family, now, maxTier)
    local mp   = bot:getMP()
    local last = maxTier and math.min(maxTier, #family.ids) or #family.ids

    for tier = last, 1, -1 do
        local id    = family.ids[tier]
        local spell = m.spells[id]
        if spell and spell.mpCost <= mp and now >= (m.blocked[id] or 0) then
            return id
        end
    end

    -- Nothing at or under the cap: any affordable tier above it beats nothing.
    if maxTier then
        for tier = last + 1, #family.ids do
            local id    = family.ids[tier]
            local spell = m.spells[id]
            if spell and spell.mpCost <= mp and now >= (m.blocked[id] or 0) then
                return id
            end
        end
    end

    return nil
end

-- Casts spellId, backing off from it if the engine says no. True if cast.
-- targetId (optional): a party member to cast on, instead of self/enemy.
local function cast(bot, charId, m, spellId, now, targetId)
    -- Precast then midcast, as a player swaps (worldbots_gear.lua): Fast Cast
    -- gear as the spell starts (the cast time is fixed then), the spell's own
    -- set straight after (its power is worked out when it goes off). Swapped
    -- back once the cast is over (xi.worldbots.gear.base, from the AI loop).
    local gear = xi.worldbots.gear
    gear.wear(charId, m.owner, 'precast')

    local result = CastBotSpell(charId, spellId, targetId or 0)
    gear.forSpell(charId, m.owner, KIND_BY_ID[spellId])
    if result == CAST_OK then
        m.fails[spellId] = nil
        return true
    end

    if result == CAST_NOT_READY then
        -- Doubles on each failure in a row: a spell that can never start (no
        -- ninja tools for Utsusemi, say) stops being retried every couple of seconds.
        local fails        = (m.fails[spellId] or 0) + 1
        m.fails[spellId]   = fails
        m.blocked[spellId] = now + math.min(BLOCK_NOT_READY_SEC * 2 ^ (fails - 1), BLOCK_MAX_SEC)
    elseif result == CAST_NO_TARGET then
        m.blocked[spellId] = now + BLOCK_NO_TARGET_SEC
    elseif result == CAST_INVALID then
        -- Lost the spell (level/job change): re-read the list soon.
        m.blocked[spellId] = now + BLOCK_INVALID_SEC
        m.readAt           = 0
    end

    -- CAST_NO_MP: bestOf already filters by MP; nothing to back off from.

    return false
end

-- MP the bot must keep for cures (0 if it can't cure).
local function mpReserve(bot, m, profile)
    if not knowsAny(m, families().cure) then
        return 0
    end

    return bot:getMaxMP() * (profile and profile.reserve or 0.3)
end

local function canSpend(bot, m, profile, spellId)
    local spell = m.spells[spellId]
    return spell ~= nil and bot:getMP() - spell.mpCost >= mpReserve(bot, m, profile)
end

-----------------------------------
-- Individual decisions
-----------------------------------

local function tryCure(bot, charId, m, now, belowHpp)
    if bot:getHPP() >= belowHpp then
        return false
    end

    local missing = bot:getMaxHP() - bot:getHP()
    local tier    = 1
    for i, need in ipairs(CURE_TIER_MISSING_HP) do
        if missing >= need then
            tier = i
        end
    end

    -- Like a player, not always the textbook tier: now and then one lower.
    if tier > 1 and math.randomFloat(0, 1) < CURE_UNDERSHOOT_CHANCE then
        tier = tier - 1
    end

    local id = bestOf(bot, m, families().cure, now, tier)
    return id ~= nil and cast(bot, charId, m, id, now)
end

local function hasShadows(bot)
    return bot:hasStatusEffect(xi.effect.COPY_IMAGE) or
        bot:hasStatusEffect(xi.effect.COPY_IMAGE_2) or
        bot:hasStatusEffect(xi.effect.COPY_IMAGE_3) or
        bot:hasStatusEffect(xi.effect.COPY_IMAGE_4)
end

-- !worldbot cast <charid> shadows: why a bot does or doesn't put shadows up.
function magic.debugShadows(bot, state, now)
    local m = magicState(state)
    local fam = families().utsusemi
    local parts = { string.format('shadows up %s, MP %d, family ids %d', tostring(hasShadows and hasShadows(bot)), bot:getMP(), #fam.ids) }
    for _, id in ipairs(fam.ids) do
        local s = m.spells[id]
        parts[#parts + 1] = string.format('%d: listed %s mp %s blocked %ds', id, tostring(s ~= nil), tostring(s and s.mpCost), math.max(0, (m.blocked[id] or 0) - now))
    end
    return table.concat(parts, ' | ')
end

-- Shadows kept up the way a Ninja does it (2026-11-26: "Testnin is awful at
-- using shadows"): COPY_IMAGE's power is the tier that cast it (1 Ichi, 2 Ni,
-- 3 San) and its subPower the shadows left; a tier only overwrites its own
-- or a lower one. So: none up - the best one that's ready; down to 2 - Ni
-- (or San) the moment it's off recast; down to 1 under Ichi - Ichi over it;
-- Ni's last one gone with Ni still recasting - Ichi at once (none up).
-- Ready = off its real recast (hasRecast), not just not refused lately.
local function shadowReady(bot, m, id, now)
    local s = id and m.spells[id]
    return s ~= nil and s.mpCost <= bot:getMP() and now >= (m.blocked[id] or 0) and
        not bot:hasRecast(xi.recast.MAGIC, id)
end

local function tryShadows(bot, charId, m, now)
    local ids  = families().utsusemi.ids
    local eff  = bot:getStatusEffect(xi.effect.COPY_IMAGE)
    if eff == nil and hasShadows(bot) then
        return false -- (an older kind of shadow effect: leave it)
    end
    local tier  = eff and eff:getPower() or 0
    local count = eff and eff:getSubPower() or 0
    if eff == nil or count <= 0 then
        for t = #ids, 1, -1 do
            if shadowReady(bot, m, ids[t], now) then
                return cast(bot, charId, m, ids[t], now)
            end
        end
        return false
    end
    if count <= 2 then
        for t = #ids, 2, -1 do
            if t >= tier and shadowReady(bot, m, ids[t], now) then
                return cast(bot, charId, m, ids[t], now)
            end
        end
    end
    if count <= 1 and tier <= 1 and shadowReady(bot, m, ids[1], now) then
        return cast(bot, charId, m, ids[1], now)
    end
    return false
end

-- (a boss fight's hold tank, disengaged: its shadows all the same - worldbots_strategy.lua)
function magic.keepShadows(bot, charId, state, now)
    return tryShadows(bot, charId, magicState(state), now)
end

-- Missing self-buffs, in BUFF_ORDER. prebuffOnly: only families marked prebuff.
local function tryBuffs(bot, charId, m, now, names, prebuffOnly)
    local all = families()
    for _, name in ipairs(names) do
        local family = all[name]
        if
            family and
            family.effect and
            (not prebuffOnly or family.def.prebuff) and
            not bot:hasStatusEffect(family.effect)
        then
            local id = bestOf(bot, m, family, now)
            if id and cast(bot, charId, m, id, now) then
                return true
            end
        end
    end

    return false
end

local function fightState(m, target)
    local targetId = target:getID()
    if m.fight == nil or m.fight.targetId ~= targetId then
        m.fight = { targetId = targetId, tries = {} }
    end

    return m.fight
end

local function tryEnfeebles(bot, charId, m, profile, target, now, only)
    if not profile or #profile.enfeebles == 0 then
        return false
    end

    local fight = fightState(m, target)
    local all   = families()

    -- (only: just these families - a party's healer on a boss, Slow and
    -- Paralyze; its tries come back a minute after the last, so a long
    -- fight keeps them up - Byakko went 17 minutes, two tries each)
    fight.retryAt = fight.retryAt or {}
    for _, name in ipairs(profile.enfeebles) do
        local family = all[name]
        local tries  = fight.tries[name] or 0
        if tries >= ENFEEBLE_MAX_TRIES and now >= (fight.retryAt[name] or math.huge) then
            tries = 0
        end
        if
            family and
            (only == nil or only[name]) and
            tries < ENFEEBLE_MAX_TRIES and
            not target:hasStatusEffect(family.effect)
        then
            local id = bestOf(bot, m, family, now)
            if id and canSpend(bot, m, profile, id) and cast(bot, charId, m, id, now) then
                fight.tries[name] = tries + 1
                fight.retryAt[name] = now + 60
                return true
            end
        end
    end

    return false
end

local function tryNuke(bot, charId, m, profile, target, now)
    if not profile or not profile.nuke then
        return false
    end

    -- A party skillchain is being set up: save the nuke for the burst.
    if xi.worldbots.skillchain.chainPending(bot, charId, now) then
        return false
    end

    local all = families()

    if profile.nuke == 'divine' then
        if not target:isUndead() then
            return false
        end

        local id = bestOf(bot, m, all.banish, now)
        return id ~= nil and canSpend(bot, m, profile, id) and cast(bot, charId, m, id, now)
    end

    -- Highest tier available across the elements; a random element among
    -- equals, so a bot doesn't spam one element all day.
    local bestTier, choices = 0, {}
    for _, name in ipairs(NUKE_FAMILIES) do
        local family = all[name]
        local id     = bestOf(bot, m, family, now)
        if id and canSpend(bot, m, profile, id) then
            local tier = 0
            for i, tierId in ipairs(family.ids) do
                if tierId == id then
                    tier = i
                end
            end

            if tier > bestTier then
                bestTier, choices = tier, { id }
            elseif tier == bestTier then
                table.insert(choices, id)
            end
        end
    end

    if #choices == 0 then
        return false
    end

    -- (the element it resists least - Kirin is earth: Aero, not Stone; a
    -- random one among equals)
    local RES = { FIRE = 'FIRE', ICE = 'ICE', WIND = 'WIND', EARTH = 'EARTH', THUNDER = 'THUNDER', WATER = 'WATER',
                  LIGHT = 'LIGHT', DARK = 'DARK' }
    local best, bestRank = {}, math.huge
    for _, id in ipairs(choices) do
        local s    = m.spells[id]
        local el   = nil
        if s and s.element then
            for name, v in pairs(xi.element or {}) do
                if v == s.element and RES[name] then
                    el = name
                end
            end
        end
        local mod  = el and xi.mod[el .. '_RES_RANK']
        local rank = mod and target:getMod(mod) or 0
        if rank < bestRank then
            best, bestRank = { id }, rank
        elseif rank == bestRank then
            table.insert(best, id)
        end
    end
    choices = #best > 0 and best or choices

    return cast(bot, charId, m, choices[math.random(1, #choices)], now)
end

-- A skillchain just went off on the target: nuke with an element that bursts
-- on it, the highest tier affordable. Banish counts too (light bursts).
local function tryBurst(bot, charId, m, profile, now)
    if not profile or not profile.nuke then
        return false
    end

    local window = GetBotTargetSkillchain(charId)
    if
        window == nil or
        not window.closed or
        window.remainingMs < BURST_MIN_LEFT_MS
    then
        return false
    end

    local wanted = {}
    for _, element in ipairs(window.burstElements) do
        wanted[element] = true
    end

    local all   = families()
    local names = { 'banish' }
    if profile.nuke ~= 'divine' then
        for _, name in ipairs(NUKE_FAMILIES) do
            table.insert(names, name)
        end
    end

    local bestId, bestTier = nil, 0
    for _, name in ipairs(names) do
        local family = all[name]
        local id     = bestOf(bot, m, family, now)
        local spell  = id and m.spells[id]
        if spell and wanted[spell.element] and canSpend(bot, m, profile, id) then
            for tier, tierId in ipairs(family.ids) do
                if tierId == id and tier > bestTier then
                    bestId, bestTier = id, tier
                end
            end
        end
    end

    if bestId ~= nil and cast(bot, charId, m, bestId, now) then
        xi.worldbots.log.magicBurst(bot, m.spells[bestId].name or tostring(bestId))
        return true
    end

    return false
end

local function tryDrains(bot, charId, m, profile, now)
    if not profile or not profile.drain then
        return false
    end

    local all = families()

    if bot:getHPP() < DRAIN_BELOW_HPP then
        local id = bestOf(bot, m, all.drain, now)
        if id and cast(bot, charId, m, id, now) then
            return true
        end
    end

    if bot:getMPP() < ASPIR_BELOW_MPP then
        local id = bestOf(bot, m, all.aspir, now)
        if id and cast(bot, charId, m, id, now) then
            return true
        end
    end

    return false
end

local function trySongs(bot, charId, m, profile, now)
    if not profile or not profile.songs then
        return false
    end

    -- A Bard plans its songs per party member (worldbots_songs.lua).
    if xi.worldbots.songs then
        return xi.worldbots.songs.act(bot, charId, m, now, families(), cast)
    end

    return tryBuffs(bot, charId, m, now, profile.songs, false)
end

-----------------------------------
-- Entry points (called from xi.worldbots)
-----------------------------------

-- Stun (a Dark Knight's, a Black Mage's - 2026-12-06: Blacklisted's three
-- Dark Knights never once stunned Byakko's Roar or Claw Cyclone): a boss
-- readying a TP move (action 34) or casting (30) is stunned, by one of them
-- at a time - the others wait out the claim.
-- (On standby: with its TP up - a move coming - the next stunner, Stun off
-- recast, holds its weapon skills and spells so it's free the moment the
-- move starts: half of Byakko's stuns came as the move landed, a Dark
-- Knight busy mid-skill when it began - 2026-12-06. One at a time.)
magic._stunClaims = {}
magic._stunHold   = {}
function magic.tryStun(bot, charId, m, now)
    local strat = xi.worldbots.strategy
    local f     = strat and strat.fightOf and strat.fightOf(charId, now)
    local mob   = f and f.mob
    if mob == nil or mob:isDead() then
        return false
    end
    local family = families().stun
    if family == nil or not knowsAny(m, family) or bot:checkDistance(mob) > 20 then
        return false
    end
    local mobId  = mob:getID()
    local action = mob.getCurrentAction and mob:getCurrentAction() or 0
    if (action ~= 34 and action ~= 30) or mob:hasStatusEffect(xi.effect.STUN) or now < (magic._stunClaims[mobId] or 0) then
        local hold = magic._stunHold[mobId]
        if hold and hold.id == charId and now >= hold.untilAt then
            magic._stunHold[mobId], hold = nil, nil
        end
        if action ~= 34 and action ~= 30 and mob:getTP() >= 1000 and (hold == nil or hold.id == charId) then
            local ready = false
            for _, sp in ipairs(GetBotSpells(charId) or {}) do
                if sp.id == xi.magic.spell.STUN then
                    ready = sp.ready ~= false
                end
            end
            if ready and bot:getMP() >= 25 then
                magic._stunHold[mobId] = { id = charId, untilAt = (hold and hold.untilAt) or now + 8 }
                return true -- (standing by: nothing else this check)
            end
        end
        return false
    end
    local id = bestOf(bot, m, family, now)
    if id and cast(bot, charId, m, id, now, mobId) then
        magic._stunClaims[mobId] = now + 3
        magic._stunHold[mobId] = nil
        print(string.format('[boss] %s: %s Stuns it (%s)', mob:getName(), bot:getName(), action == 34 and 'TP move' or 'spell')) -- (temporary)
        return true
    end
    return false
end

-- In a fight, before anything else: an urgent cure, lost shadows, or a stun.
function magic.urgent(bot, charId, state, now)
    local m = magicState(state)
    return tryCure(bot, charId, m, now, URGENT_CURE_HPP) or tryShadows(bot, charId, m, now) or magic.tryStun(bot, charId, m, now)
end

-- Can the bot afford any of its offensive spells right now?
local function canAffordOffence(bot, m, profile)
    if not profile then
        return false
    end

    local all   = families()
    local names = {}
    for _, name in ipairs(profile.enfeebles) do
        table.insert(names, name)
    end

    if profile.nuke and profile.nuke ~= 'divine' then
        for _, name in ipairs(NUKE_FAMILIES) do
            table.insert(names, name)
        end
    end

    for _, name in ipairs(names) do
        for _, id in ipairs(all[name].ids) do
            if m.spells[id] and canSpend(bot, m, profile, id) then
                return true
            end
        end
    end

    return false
end

-- In a fight, after weapon skills: the job's normal spell rotation. True if it cast.
function magic.combat(bot, charId, state, now)
    local m       = magicState(state)
    local profile = profileOf(bot)
    local target  = bot:getTarget()

    updateRange(bot, charId, m, profile, canAffordOffence(bot, m, profile))

    if tryCure(bot, charId, m, now, COMBAT_CURE_HPP) then
        return true
    end

    -- Magic burst beats everything but a cure (not for a party's healer).
    local healing = bot:getPartySize() > 1 and xi.worldbots.party.role and xi.worldbots.party.role(bot, charId, now) == 'healer'
    if not healing and tryBurst(bot, charId, m, profile, now) then
        return true
    end

    if trySongs(bot, charId, m, profile, now) then
        return true
    end

    -- A Blue Mage's set spells: cures, buffs, drains, damage (worldbots_blue.lua).
    if xi.worldbots.blue and xi.worldbots.blue.act(bot, charId, state, m, now, cast) then
        return true
    end

    -- A Geomancer's colures, luopan and its abilities (worldbots_geo.lua).
    if xi.worldbots.geo and xi.worldbots.geo.act(bot, charId, state, m, now, cast) then
        return true
    end

    -- A party's healer saves its MP for cures (2026-11-26 audit: White Mages'
    -- most-cast spells were Blink and Paralyze, ahead of every cure): enfeebles
    -- only with MP to spare and nobody hurt, never on a boss; its own Blink
    -- and Stoneskin only with plenty.
    -- (Its party's healer: a White Mage / Scholar, or the stand-in its party
    -- named - a Red Mage first. 2026-12-02: a healer conserves MP as much as
    -- it can - no nukes or bursts at all, the rest only with MP to spare.)
    local partyHealer = bot:getPartySize() > 1 and (bot:getMainJob() == xi.job.WHM or bot:getMainJob() == xi.job.SCH or
        (xi.worldbots.party.role and xi.worldbots.party.role(bot, charId, now) == 'healer'))
    local hurt = false
    if partyHealer then
        for _, p in ipairs(GetBotParty(charId) or {}) do
            hurt = hurt or (not p.dead and (p.hpp or 100) < HEALER_SPARE_HPP)
        end
    end
    local boss = xi.worldbots.strategy and xi.worldbots.strategy.inFight and xi.worldbots.strategy.inFight(charId)
    local mayEnfeeble = not partyHealer or (bot:getMPP() >= HEALER_ENFEEBLE_MPP and not hurt and not boss)
    -- (a boss: a Red Mage healing keeps Slow and Paralyze on it with MP to
    -- spare - they save more cures than they cost; Byakko took four healers
    -- dry with neither on it, 2026-12-06)
    local only = nil
    if partyHealer and boss and not hurt and bot:getMainJob() == xi.job.RDM and bot:getMPP() >= 50 then
        mayEnfeeble, only = true, { slow = true, paralyze = true }
    end

    if target and not target:isDead() then
        if mayEnfeeble and tryEnfeebles(bot, charId, m, profile, target, now, only) then
            return true
        end

        -- (In the air, out of melee's reach: a Dark Knight, or any job with
        -- nukes from its subjob, nukes too - worldbots_ranged.lua airborne.)
        local nukeProfile = profile
        if (profile == nil or not profile.nuke) and xi.worldbots.ranged and xi.worldbots.ranged.airborne(target) then
            nukeProfile = { nuke = true, enfeebles = {}, reserve = 0.15 }
        end
        -- (A boss fight: only once the tank's hate has settled, MP to spare -
        -- worldbots_strategy.lua.)
        local strat = xi.worldbots.strategy
        if not partyHealer and (strat == nil or strat.mayNuke(bot, charId, now)) and tryNuke(bot, charId, m, nukeProfile, target, now) then
            if strat then
                strat.noteNuke(charId, now)
            end
            return true
        end
    end

    if tryDrains(bot, charId, m, profile, now) then
        return true
    end

    -- Short buffs that wear off mid-fight.
    if partyHealer and bot:getMPP() < HEALER_SELFBUFF_MPP then
        return tryBuffs(bot, charId, m, now, { 'regen' }, false)
    end
    return tryBuffs(bot, charId, m, now, { 'stoneskin', 'blink', 'regen' }, false)
end

-- A Geomancer not engaged (standing back resting in a boss fight, or the
-- fight just over) on any goal - magic.idle only runs for a bot levelling:
-- its colures and luopan while its party fights, else its luopan back
-- (worldbots_geo.lua). True if it cast or used something.
function magic.geomancer(bot, charId, state, now)
    local geo = xi.worldbots.geo
    if geo == nil or bot:getMainJob() ~= xi.job.GEO then
        return false
    end
    local m = magicState(state)
    if geo.partyFighting(bot, charId) then
        return geo.act(bot, charId, state, m, now, cast)
    end
    return geo.idle(bot, charId, state, now)
end

-- Between fights, before resting or looking for prey: cure up, then put
-- missing pre-fight buffs on. True if it cast (the caller should wait).
function magic.idle(bot, charId, state, now)
    local m = magicState(state)

    -- Set the stand-off range before the next pull, not after the first swing.
    local profile = profileOf(bot)
    updateRange(bot, charId, m, profile, canAffordOffence(bot, m, profile))

    if
        bot:getMPP() >= IDLE_CURE_MIN_MPP and
        tryCure(bot, charId, m, now, IDLE_CURE_HPP)
    then
        return true
    end

    if tryShadows(bot, charId, m, now) then
        return true
    end

    -- A Geomancer (worldbots_geo.lua): its party still fighting (it's standing
    -- back, resting MP in a boss fight) - its colures and luopan as in the
    -- fight; otherwise its luopan back and its handbell on.
    if xi.worldbots.geo then
        if xi.worldbots.geo.partyFighting(bot, charId) then
            if xi.worldbots.geo.act(bot, charId, state, m, now, cast) then
                return true
            end
        elseif xi.worldbots.geo.idle(bot, charId, state, now) then
            return true
        end
    end

    return tryBuffs(bot, charId, m, now, BUFF_ORDER, true)
end

-- Casts a family's best tier on the bot if it knows one (Sneak/Invisible for
-- travel - see worldbots_travel.lua). True if it started casting.
-- fresh: the caller has checked it's off recast - any back-off from earlier
-- "not ready" tries is cleared first.
function magic.castFamily(bot, charId, state, now, name, fresh)
    local m      = magicState(state)
    local family = families()[name]
    if family == nil then
        return false
    end
    if fresh then
        for _, id in ipairs(family.ids or {}) do
            m.blocked[id], m.fails[id] = nil, nil
        end
    end

    local id = bestOf(bot, m, family, now)
    return id ~= nil and cast(bot, charId, m, id, now)
end

-- Casts party-targetable Sneak or Invisible (White Magic only - never self-only
-- Ninjutsu) on a nearby party member during group travel.
function magic.castPartyCover(bot, charId, state, now, name, targetId)
    local spellName = name == 'sneak' and 'SNEAK' or name == 'invisible' and 'INVISIBLE' or nil
    local id        = spellName and xi.magic.spell[spellName]
    if id == nil or targetId == nil or targetId == 0 then
        return false
    end
    local m     = magicState(state)
    local spell = m.spells[id]
    if spell == nil or now < (m.blocked[id] or 0) or bot:getMP() < (spell.mpCost or 0) then
        return false
    end
    return cast(bot, charId, m, id, now, targetId)
end

-- A pure caster in a party, low on MP, steps out of the fight and rests
-- instead of meleeing. True if it disengaged (the caller starts /heal).
-- A pure caster in a party that's low on MP: it stays out of melee and rests
-- (partyRest). Party assist leaves it be - engaging it only for partyRest to
-- disengage it again looped forever.
-- With its state: once resting (state.healing) it stays out till rested
-- (REST_UNTIL_MPP) - not back in at 31% for partyRest to pull it out again.
function magic.staysOutOfMelee(bot, state)
    local profile = profileOf(bot)
    if profile == nil or not profile.pureCaster or not inParty(bot) or bot:getHPP() < COMBAT_CURE_HPP then
        return false
    end

    local below = (state and state.healing) and REST_UNTIL_MPP or REST_BELOW_MPP
    return bot:getMPP() < below
end

function magic.partyRest(bot, charId, state, now)
    local profile = profileOf(bot)
    if
        not profile or
        not profile.pureCaster or
        not inParty(bot) or
        not bot:isEngaged() or
        bot:getMPP() >= REST_BELOW_MPP or
        bot:getHPP() < COMBAT_CURE_HPP or
        -- (healers rest in turns: another resting already - it waits, unless nearly dry)
        (xi.worldbots.roles.mayRest and not xi.worldbots.roles.mayRest(bot, charId))
    then
        return false
    end

    bot:disengage()
    return true
end

-- Cures a party member (or itself), the tier sized to their missing HP.
-- True if it started casting.
-- A spell started on a party member: the member warms to the caster
-- (worldbots_relations.lua). Passes the cast result through.
local function helped(started, charId, member, kind, now)
    if started and member and member:getID() ~= charId and xi.worldbots.relations and xi.worldbots.relations.onHelped then
        xi.worldbots.relations.onHelped(charId, member:getID(), kind, now)
    end

    return started
end

-- One cure at a time on anyone (2026-11-27: "healers need to be careful
-- over healing or doubling up" - cures cost hate as well as MP): a cure
-- started on someone holds them for CURE_HOLD_SEC - the other healers leave
-- them be unless they're in real danger.
local CURE_HOLD_SEC  = 4
local CURE_HOLD_HPP  = 40
local CURE_HATE_SMALLER = 0.50 -- a healer this close to the top hate cures a tier smaller...
local CURE_HATE_LEAVE   = 0.75 -- ...and from this close leaves the non-urgent cures to the others
function magic.cureMember(bot, charId, state, now, member)
    local claims = xi.worldbots.roles and xi.worldbots.roles.cureClaims
    local tid    = member:getID()
    local claim  = claims and claims[tid]
    if claim and claim.by ~= charId and now < claim.untilAt and member:getHPP() >= CURE_HOLD_HPP then
        return false
    end
    -- A boss fight: its own hate (2026-11-27: Testwhm took as many of
    -- Kirin's moves as any tank - cures cost hate): a tier smaller from
    -- CURE_HATE_SMALLER of the top hate; from CURE_HATE_LEAVE, someone not in
    -- danger is left to the other healers.
    local S     = xi.worldbots.strategy
    local fight = S and S.fightOf and S.fightOf(charId, now)
    local share = fight and S.hateShare and S.hateShare(fight, charId)
    if share and share >= CURE_HATE_LEAVE and member:getHPP() >= CURE_HOLD_HPP and member:getID() ~= charId then
        return false
    end
    local m       = magicState(state)
    local missing = member:getMaxHP() - member:getHP()
    local tier    = 1
    for i, need in ipairs(CURE_TIER_MISSING_HP) do
        if missing >= need then
            tier = i
        end
    end
    if share and share >= CURE_HATE_SMALLER and tier > 1 and member:getHPP() >= CURE_HOLD_HPP then
        tier = tier - 1
    end

    local id = bestOf(bot, m, families().cure, now, tier)
    local ok = helped(id ~= nil and cast(bot, charId, m, id, now, member:getID()), charId, member, 'cure', now)
    if ok and claims then
        claims[tid] = { by = charId, untilAt = now + CURE_HOLD_SEC }
    end
    return ok
end

-- Curaga on a party member - everyone hurt around them healed at once (an
-- area move: Hurricane Wing on the whole alliance). The tier sized to the
-- average missing HP. True if it started casting.
local CURAGA_TIER_MISSING_HP = { 0, 120, 250, 400, 600 }
function magic.curagaMember(bot, charId, state, now, member, avgMissing)
    local m    = magicState(state)
    local tier = 1
    for i, need in ipairs(CURAGA_TIER_MISSING_HP) do
        if avgMissing >= need then
            tier = i
        end
    end

    local id = bestOf(bot, m, families().curaga, now, tier)
    return helped(id ~= nil and cast(bot, charId, m, id, now, member:getID()), charId, member, 'cure', now)
end

-- Raises a fallen party member with the best Raise it knows and can afford.
-- True if it started casting.
function magic.raiseMember(bot, charId, state, now, member)
    local m  = magicState(state)
    local id = bestOf(bot, m, families().raise, now)
    return helped(id ~= nil and cast(bot, charId, m, id, now, member:getID()), charId, member, 'raise', now)
end

-- Puts a buff family (Protect, Haste, Refresh...) on a party member who lacks
-- it. True if it started casting.
function magic.buffMember(bot, charId, state, now, member, name)
    local m      = magicState(state)
    local family = families()[name]
    if
        family == nil or
        family.effect == nil or
        member:hasStatusEffect(family.effect)
    then
        return false
    end

    local id = bestOf(bot, m, family, now)
    return helped(id ~= nil and cast(bot, charId, m, id, now, member:getID()), charId, member, 'buff', now)
end

-- What to remove first, and with what: { effect, family }. Silence only
-- matters on someone who casts; Erase takes the rest of the nuisances.
local REMOVALS =
{
    { 'PETRIFICATION', 'stona' },
    { 'DOOM',          'cursna' },
    { 'CURSE_I',       'cursna' },
    { 'PARALYSIS',     'paralyna' },
    { 'SILENCE',       'silena', caster = true },
    { 'PLAGUE',        'viruna' },
    { 'DISEASE',       'viruna' },
    { 'SLOW',          'erase' },
    { 'BLINDNESS',     'blindna' },
    { 'WEIGHT',        'erase' },
    { 'ADDLE',         'erase', caster = true },
    { 'ELEGY',         'erase' },
    { 'POISON',        'poisona' },
}

-- Adds: a second mob on the bot or its party that nobody is fighting gets
-- put to sleep (or bound, failing that), so the fight stays one at a time.
-- Skips mobs already asleep/bound and ones it tried on recently.
local CC_RADIUS    = 20
local CC_RETRY_SEC = 12

function magic.crowdControl(bot, charId, state, now)
    local m = magicState(state)
    if not (knowsAny(m, families().sleep) or knowsAny(m, families().bind)) then
        return false
    end

    m.ccTried = m.ccTried or {}
    local awakeAdds = {}
    for _, mobId in ipairs(GetBotPartyAdds(charId, CC_RADIUS) or {}) do
        local mob = GetMobByID(mobId)
        if
            mob and
            now >= (m.ccTried[mobId] or 0) and
            not mob:hasStatusEffect(xi.effect.SLEEP_I) and
            not mob:hasStatusEffect(xi.effect.SLEEP_II) and
            not mob:hasStatusEffect(xi.effect.LULLABY) and
            not mob:hasStatusEffect(xi.effect.BIND)
        then
            table.insert(awakeAdds, mobId)
        end
    end

    if #awakeAdds == 0 then
        return false
    end

    -- Multi-mob link or BCNM pack (2+ awake adds): if SCH has Dark Arts and
    -- Manifestation ready, pop Manifestation so Sleep becomes AoE Sleepga!
    if
        #awakeAdds >= 2 and
        knowsAny(m, families().sleep) and
        (bot:hasStatusEffect(xi.effect.DARK_ARTS) or bot:hasStatusEffect(xi.effect.ADDENDUM_BLACK)) and
        not bot:hasStatusEffect(xi.effect.MANIFESTATION) and
        xi.jobAbility.MANIFESTATION
    then
        for _, a in ipairs(GetBotAbilities(charId) or {}) do
            if a.id == xi.jobAbility.MANIFESTATION and a.ready then
                if UseBotAbility(charId, xi.jobAbility.MANIFESTATION, 0) then
                    if xi.worldbots.abilities and xi.worldbots.abilities.note then
                        xi.worldbots.abilities.note(bot, 'MANIFESTATION_SLEEP', now)
                    end
                    return true -- next tick casts AoE Sleep!
                end
                break
            end
        end
    end

    local mobId = awakeAdds[1]
    for _, name in ipairs({ 'sleep', 'bind' }) do
        local id = bestOf(bot, m, families()[name], now)
        if id and cast(bot, charId, m, id, now, mobId) then
            m.ccTried[mobId] = now + CC_RETRY_SEC
            if xi.worldbots.abilities and xi.worldbots.abilities.note then
                xi.worldbots.abilities.note(bot, 'CC_' .. name:upper(), now)
            end
            return true
        end
    end

    m.ccTried[mobId] = now + CC_RETRY_SEC
    return false
end

-- Remove the worst ailment a party member has that the bot can cure.
function magic.removeMember(bot, charId, state, now, member)
    local m = magicState(state)
    for _, r in ipairs(REMOVALS) do
        local effect = xi.effect[r[1]]
        if
            effect and
            member:hasStatusEffect(effect) and
            (not r.caster or member:getMaxMP() > 0)
        then
            local family = families()[r[2]]
            local id     = family and bestOf(bot, m, family, now)
            if r[1] == 'CURSE_I' and xi.worldbots.strategy and xi.worldbots.strategy.inFight(charId) then -- TEMP diagnostic
                local sid = xi.magic.spell.CURSNA
                print(string.format('[healdiag] %s cursna for %s: best=%s blocked=%s mp=%d dist=%.1f', bot:getName(), member:getName(), tostring(id),
                    tostring(m.blocked[sid] and (m.blocked[sid] - now) or nil), bot:getMP(), bot:checkDistance(member)))
            end
            if id and cast(bot, charId, m, id, now, member:getID()) then
                if xi.worldbots.abilities and xi.worldbots.abilities.note then
                    xi.worldbots.abilities.note(bot, 'REMOVE_' .. r[2]:upper(), now)
                end

                return true
            end
        end
    end

    return false
end

-- Elements of the nukes the bot knows (for skillchains it can burst on).
function magic.nukeElements(state)
    families() -- builds KIND_BY_ID
    local elements = {}
    for id, spell in pairs(magicState(state).spells) do
        if KIND_BY_ID[id] == 'nuke' then
            elements[spell.element] = true
        end
    end

    return elements
end

-- Does the bot know any spell of this family?
function magic.knows(state, name)
    local family = families()[name]
    return family ~= nil and knowsAny(magicState(state), family)
end

-- Should the bot rest (/heal) for MP? Only bots that actually use MP for
-- offence or healing - a WAR/NIN with a few MP for Utsusemi doesn't camp out.
function magic.wantsRest(bot, state)
    if bot:getMaxMP() == 0 then
        return false
    end

    local m = magicState(state)
    if not profileOf(bot) and not knowsAny(m, families().cure) then
        return false
    end

    return bot:getMPP() < REST_BELOW_MPP
end

-- Is the bot rested enough on MP to stop /heal?
function magic.restedMP(bot, state)
    if bot:getMaxMP() == 0 then
        return true
    end

    local m = magicState(state)
    if not profileOf(bot) and not knowsAny(m, families().cure) then
        return true
    end

    return bot:getMPP() >= REST_UNTIL_MPP
end

return magic
