-----------------------------------
-- xi.worldbots.gear - gear sets for world bots (Phase 3).
--
-- Like a player, a bot keeps several sets and swaps between them:
--   idle     - out of combat (defence, HP, Refresh/Regen)
--   engaged  - meleeing (or tanking, for tank jobs)
--   ws       - put on just before a weapon skill
--   nuke     - elemental nukes, Drain/Aspir
--   cure     - cures
--   enfeeble - enfeebles
--   waltz    - Curing / Divine Waltz (a Dancer, main or sub)
-- Each set is a table of stat weights (per point of the stat). The engine
-- (PlanBotGear) picks each set's best armour from what the bot carries, during
-- inventory upkeep; EquipBotGearSet swaps a set on. Weapons are chosen once by
-- the job's weapon set and never swapped mid-fight (that would cost TP).
--
-- Tuning: everything is data here. Weights are rough "how much is one point
-- worth to this job" values, not a simulation - change them freely.
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.gear = xi.worldbots.gear or {}

local gear = xi.worldbots.gear

-- Stat weights by set. Names are xi.mod keys, resolved on first use. Negative
-- weights are for mods where lower is better (damage taken: DMG, DMGPHYS...).
-- Damage taken is in 1/100ths of a %, as HASTE_GEAR: -1% is -100. (Weighed per
-- whole %, "Magic damage taken -1%" was worth 200 - more than a great sword:
-- Vale tanked Byakko, a RUN, with an augmented Darksteel Axe +1.)
-- HASTE_GEAR is stored in hundredths of a percent, hence its small weight.
--
-- Stats over raw DEF: a point of DEX (accuracy and critical hits) or STR is
-- worth several points of DEF, so a low-level piece with good stats (Bounding
-- Boots: DEX+3 AGI+3) stays in the set long after higher-DEF gear turns up.
-- DEF is a tie-breaker, not what gear is chosen for.
--
-- Horizontal progression: a higher level piece is not a better one. The level
-- only breaks ties (0.01 a level, engine-side); gear is judged on what helps
-- the job fight - its stats. Elemental resistances (and other rarely-useful
-- mods) are deliberately left out: worth nothing to a bot. Gear that hides
-- another slot (a Cloak hides the head) is charged for what the bot would
-- have worn there (botinventory.cpp hiddenSlotsCost).
local WEIGHTS =
{
    -- Out of combat, melee and tank jobs: mostly their fighting stats (a bot
    -- gets jumped while walking, and idle is what it's seen in most of the
    -- time), plus Refresh/Regen and damage taken.
    -- (What it wears most of the time, and what it's jumped in: the fighting
    -- stats, same model as melee - HP and DEF only break ties. DEX+1 beats
    -- HP+10 and a point of DEF.)
    idle =
    {
        dpsPerPercent = 1.2,
        ACC = 1.5, DEX = 1.3, STR = 0.4, ATT = 0.4, AGI = 0.4, VIT = 0.3, EVA = 0.3, CRITHITRATE = 1.5,
        DOUBLE_ATTACK = 1.8, TRIPLE_ATTACK = 3.6, QUAD_ATTACK = 5.4, -- (3/4 of melee's, as Double Attack: Ryu's
                                                                     -- Triple+Quad Attack Battle Jupon lost to his AF's ACC+5)
        DUAL_WIELD = 1.65, -- (3/4 of melee's; only for a bot that dual wields - see buildSets)
        HASTE_GEAR = 0.015, DEF = 0.1, HP = 0.05, MP = 0.02,
        REFRESH = 15, REGEN = 10, DMG = -0.03, DMGPHYS = -0.03, DMGMAGIC = -0.005,
    },

    -- Out of combat, casters: MP and casting stats, Refresh first.
    idleCaster =
    {
        MP = 0.3, INT = 1, MND = 1, VIT = 0.3, HP = 0.1, DEF = 0.1, CONSERVE_MP = 0.5, MPHEAL = 2,
        REFRESH = 20, REGEN = 8, DMG = -0.03, DMGPHYS = -0.03, DMGMAGIC = -0.005,
        DUAL_WIELD = 0.45,
    },

    -- In a fight, casters: what their spells run on - MND for a healer, INT
    -- and magic attack for a nuker - plus MP and staying alive; melee stats
    -- only a little (they swing between casts while soloing).
    healerEngaged =
    {
        MND = 2, MP = 0.3, CURE_POTENCY = 4, HEALING = 1, CONSERVE_MP = 1, REFRESH = 20,
        VIT = 0.5, INT = 0.3, HP = 0.15, DEF = 0.1, STR = 0.3, DEX = 0.3, ACC = 0.2, DMG = -0.03, DMGPHYS = -0.03,
        DUAL_WIELD = 0.6, -- a caster with the trait swinging two clubs between casts
    },

    nukerEngaged =
    {
        INT = 2, MATT = 2, MACC = 1.5, ELEM = 1, MAGIC_DAMAGE = 1, MP = 0.3, CONSERVE_MP = 1,
        REFRESH = 20, MND = 0.3, VIT = 0.3, HP = 0.15, DEF = 0.1, DMG = -0.03, DMGPHYS = -0.03,
        DUAL_WIELD = 0.6,
    },

    -- Meleeing: weighed by how much damage per second each point adds, after
    -- the Maximizing Physical Damage guide (ffxiclopedia), with this server's
    -- conversions (settings/default/main.lua: 1 DEX = 0.75 ACC, 1 STR = 0.75-1
    -- ATT). dpsPerPercent = the weight of +1% DPS; the rest follow from it:
    --   ACC +1         ~ +0.94% (hit rate ~80%; more TP too)      -> 1.5
    --   ATT +1         ~ 1/3 of an ACC                             -> 0.5
    --   STR +1         ~ 0.75-1 ATT, plus 1/(4 x weapon damage) -
    --                    the engine adds that part from the weapon -> 0.4 + engine
    --   DEX +1         ~ 0.75 ACC, plus a little crit             -> 1.3
    --   crit +1%       ~ +1.1%                                     -> 1.8
    --   haste +1%      ~ +1.5% (HASTE_GEAR is in 1/100ths of a %)  -> 0.024
    --   double att +1% ~ +1.5%, triple twice that                  -> 2.4 / 4.8
    --   Store TP +1    ~ +0.5%                                     -> 0.8
    --   dual wield +1% ~ +1.4% (if dual wielding)                  -> 2.2
    --   weapon         its damage/delay against the current one, +1% = +1%,
    --                  and +1% damage another +0.5% (weapon skills) - engine
    -- DEF, HP, AGI (evasion) barely count: none adds damage.
    melee =
    {
        dpsPerPercent = 1.6,
        ACC = 1.5, ATT = 0.5, STR = 0.4, DEX = 1.3, AGI = 0.3, EVA = 0.2, VIT = 0.1,
        CRITHITRATE = 1.8, HASTE_GEAR = 0.024, DOUBLE_ATTACK = 2.4, TRIPLE_ATTACK = 4.8, QUAD_ATTACK = 7.2,
        STORETP = 0.8, DUAL_WIELD = 2.2, ZANSHIN = 0.5, DEF = 0.1, HP = 0.05,
    },

    -- Tanking: hitting first (accuracy and DEX at the melee rate until it
    -- hits ~90% - it can't hold hate missing), then staying up: HP counts in
    -- full only from there (hpAtHitCap), damage at half the melee emphasis.
    tank =
    {
        dpsPerPercent = 0.8, hpAtHitCap = 0.4,
        VIT = 1, EVA = 1, AGI = 0.8, DEX = 0.8, STR = 0.3, ACC = 0.8, ATT = 0.25, ENMITY = 3, DEF = 0.4,
        CRITHITRATE = 0.9, DOUBLE_ATTACK = 1.2, DMG = -0.04, DMGPHYS = -0.04, DMGMAGIC = -0.005, HASTE_GEAR = 0.02, SHIELDBLOCKRATE = 2,
        DUAL_WIELD = 1.1, -- (a Ninja tanks with two weapons; a /NIN Paladin with an off-hand sword)
    },

    -- Shooting (RNG, COR - worldbots_ranged.lua): ranged accuracy first, as
    -- ACC is for melee; AGI is half a point of it (2 AGI = 1 Rng. Acc.) plus
    -- a little evasion; STR adds ranged attack. Haste does nothing for /ra -
    -- Snapshot and Rapid Shot are its haste. DEX and melee accuracy barely
    -- count: it wears the melee set only when it comes in to melee.
    shooter =
    {
        RACC = 1.5, AGI = 0.85, RATT = 0.5, STR = 0.35, CRITHITRATE = 1.2, STORETP = 0.8,
        SNAPSHOT = 1.2, RAPID_SHOT = 1.2, DEX = 0.2, ACC = 0.2, EVA = 0.2, DEF = 0.1, HP = 0.05,
    },

    -- A shooter's weapon skills: ranged accuracy and attack (WS_STATS adds
    -- the job's stats - AGI for RNG).
    shooterWs =
    {
        RACC = 1.2, RATT = 1.5, STR = 1, AGI = 1.5, WSACC = 1, CRITHITRATE = 1,
        ALL_WSDMG_ALL_HITS = 5, ALL_WSDMG_FIRST_HIT = 4, CRIT_DMG_INCREASE = 2,
    },

    ws =
    {
        STR = 2, DEX = 1.5, ATT = 1.5, ACC = 0.8, WSACC = 1, CRITHITRATE = 1,
        ALL_WSDMG_ALL_HITS = 5, ALL_WSDMG_FIRST_HIT = 4, CRIT_DMG_INCREASE = 2,
    },

    -- Casting is two sets, as a player does it (worldbots_magic cast):
    --   precast - put on as the spell starts: the cast time is fixed then
    --             (CMagicState::init). Fast Cast only; sparse = only pieces
    --             that have it, every other slot stays as it is.
    --   midcast - nuke / cure / enfeeble, swapped on straight after: the
    --             spell's power, accuracy and recast are worked out when it
    --             goes off, with what is worn then.
    -- A tank's big enmity builders (Provoke, Flash, Shield Bash, Sentinel...):
    -- its Enmity+ pieces swapped on for the action and straight off again
    -- (gear.forEnmity), as a tank of the day did - its engaged set stays
    -- built for standing up. Sparse: only pieces with Enmity+.
    enmity =
    {
        sparse = true,
        ENMITY = 1,
    },

    precast =
    {
        sparse = true,
        FASTCAST = 1, UFASTCAST = 1, CURE_CAST_TIME = 0.4, ELEMENTAL_CELERITY = 0.4,
    },

    -- Nukes: magic attack and INT scale the damage; magic accuracy keeps it
    -- from being resisted (balanced with MAB, not given up for it); skill
    -- adds accuracy; burst damage for spells landed in a skillchain. A little
    -- Fast Cast / haste for the recast, worked out at this point.
    nuke =
    {
        INT = 2, MATT = 2, MACC = 1.5, ELEM = 1, MAGIC_DAMAGE = 1, MAGIC_CRITHITRATE = 1,
        MAGIC_BURST_BONUS_CAPPED = 0.5, MAGIC_BURST_BONUS_UNCAPPED = 0.5,
        FASTCAST = 0.3, HASTE_GEAR = 0.01, MP = 0.05,
    },

    -- Cures: cure potency and MND (and healing skill) set the amount.
    cure =
    {
        MND = 2, CURE_POTENCY = 5, HEALING = 1.5, VIT = 0.5, CONSERVE_MP = 1,
        FASTCAST = 0.3, HASTE_GEAR = 0.01, MP = 0.05,
    },

    -- Waltzes (dancer.lua): heal = (target VIT + own CHR) x tier multiplier
    -- + base, then x (1 + Waltz Potency %). A point of potency is ~1% of a
    -- 300-500 HP waltz, worth several points of CHR; VIT only counts when it
    -- waltzes itself. Waltz cost (-10 TP a point) a little. Sparse: only
    -- pieces that help are swapped in - the rest of the engaged set stays on.
    waltz =
    {
        sparse = true,
        WALTZ_POTENCY = 8, CHR = 2, VIT = 0.5, WALTZ_COST = 1.5,
    },

    -- Enfeebles: landing them - magic accuracy and skill - then the stat
    -- (MND for Slow/Paralyze, INT for Blind/Poison/Bind).
    enfeeble =
    {
        MACC = 2, ENFEEBLE = 1.5, MND = 1.2, INT = 1.2, FASTCAST = 0.3, HASTE_GEAR = 0.01, MP = 0.05,
    },

    -- Weapon pick for the melee-and-magic jobs (RDM, BRD): real damage, plus
    -- casting stats.
    casterWeapon =
    {
        weaponDps = 2, MND = 1, INT = 1, MATT = 1, CURE_POTENCY = 2, ACC = 0.5,
    },

    -- Weapon pick for healers (WHM): what the cures run on. Damage barely
    -- counts - a club with MND beats a statless staff that hits harder.
    healerWeapon =
    {
        weaponDps = 0.3, MND = 2, CURE_POTENCY = 4, HEALING = 1, MP = 0.3, CONSERVE_MP = 1, FASTCAST = 1,
        REFRESH = 20, MACC = 0.5, INT = 0.3,
    },

    -- Weapon pick for nukers (BLM, SCH, SMN, GEO): INT and magic attack.
    -- Damage barely counts.
    nukerWeapon =
    {
        weaponDps = 0.25, INT = 2, MATT = 2, MACC = 1.5, ELEM = 1, MAGIC_DAMAGE = 1, MP = 0.3, CONSERVE_MP = 1,
        FASTCAST = 1, REFRESH = 20, MND = 0.3,
    },
}

-- Weapon-skill stat emphasis by main job (replaces ws STR/DEX weights).
local WS_STATS =
{
    WAR = { STR = 2.5, DEX = 1 },
    MNK = { STR = 2, DEX = 2 },
    THF = { DEX = 2.5, AGI = 1.5 },
    PLD = { STR = 2, MND = 1.5 },
    DRK = { STR = 2.5, INT = 1 },
    SAM = { STR = 2.5, DEX = 0.5 },
    DRG = { STR = 2, VIT = 1.5 },
    NIN = { DEX = 2, AGI = 1.5 },
    DNC = { DEX = 2, CHR = 1.5 },
    RNG = { AGI = 2.5, STR = 1 },
    COR = { AGI = 2, STR = 1 },
    RDM = { STR = 1.5, MND = 1.5 },
    BRD = { CHR = 1.5, DEX = 1.5 },
    RUN = { STR = 1.5, DEX = 1.5 },
}

-- What each main job carries: set name -> weights key, plus the weapon set.
local ARCHETYPES =
{
    melee  = { sets = { idle = 'idle', engaged = 'melee', ws = 'ws' }, weapon = 'engaged' },
    -- Shooters: 'engaged' is the shooting set; 'melee' for when it comes in
    -- to melee (nothing to shoot - gear.base), and its melee weapon's pick.
    shooter = { sets = { idle = 'idle', engaged = 'shooter', melee = 'melee', ws = 'shooterWs' }, weapon = 'melee' },
    tank   = { sets = { idle = 'idle', engaged = 'tank', ws = 'ws', cure = 'cure', precast = 'precast', enmity = 'enmity' }, weapon = 'engaged' },
    healer = { sets = { idle = 'idleCaster', engaged = 'healerEngaged', ws = 'ws', cure = 'cure', enfeeble = 'enfeeble', nuke = 'nuke', precast = 'precast', weapon = 'healerWeapon' }, weapon = 'weapon' },
    nuker  = { sets = { idle = 'idleCaster', engaged = 'nukerEngaged', nuke = 'nuke', enfeeble = 'enfeeble', cure = 'cure', precast = 'precast', weapon = 'nukerWeapon' }, weapon = 'weapon' },
    hybrid = { sets = { idle = 'idle', engaged = 'melee', ws = 'ws', nuke = 'nuke', enfeeble = 'enfeeble', cure = 'cure', precast = 'precast', weapon = 'casterWeapon' }, weapon = 'weapon' },
}

local JOB_ARCHETYPE =
{
    WAR = 'melee', MNK = 'melee', THF = 'melee', DRK = 'melee', SAM = 'melee', DRG = 'melee',
    DNC = 'melee', RNG = 'shooter', COR = 'shooter', BST = 'melee', BLU = 'melee', PUP = 'melee',
    PLD = 'tank', NIN = 'tank', RUN = 'tank',
    WHM = 'healer',
    BLM = 'nuker', SCH = 'nuker', SMN = 'nuker', GEO = 'nuker',
    RDM = 'hybrid', BRD = 'hybrid',
}

-- Spell kinds (worldbots_magic families) -> the set to cast them in.
local SPELL_SET =
{
    cure     = 'cure',
    nuke     = 'nuke',
    drain    = 'nuke',
    aspir    = 'nuke',
    enfeeble = 'enfeeble',
}

local function jobName(jobId)
    for name, id in pairs(xi.job) do
        if id == jobId then
            return name
        end
    end

    return nil
end

-- Builds the PlanBotGear argument for a main job: { [set] = { mods, weaponDps } }.
-- A Dancer (main or sub) also gets a waltz set.
-- The generated weights for a job at a level (worldbots_gear_weights.lua, from
-- the gear planner's sums - tools/gen_gear_weights.py): the band at or below
-- its level, else the lowest. nil when there are none (shooters, say).
local function generatedFor(job, level)
    local byBand = xi.worldbots.genWeights and xi.worldbots.genWeights[job]
    if byBand == nil then
        return nil
    end
    local best, lowest = nil, nil
    for band, sets in pairs(byBand) do
        if band <= (level or 1) and (best == nil or band > best) then
            best = band
        end
        if lowest == nil or band < lowest then
            lowest = band
        end
    end
    return byBand[best or lowest]
end

-- Its weapon skill set, tuned to the weapon skill it actually uses most
-- ('[WB]WsMain' - worldbots_usage.lua; asked for 2026-12-03: "bots should be
-- taking into account these numbers and the stats they need to stack"). From
-- that weapon skill's own script (worldbots_skillchain.lua wsParams - the
-- Adoulin values, as the server uses them):
--   its stat modifiers, scaled so the biggest is worth WS_FOCUS_TOP (STR
--   keeps some worth on any physical one - attack and fSTR; DEX or AGI some
--   for accuracy),
--   Weapon Skill Damage on the first hit by how much of the damage that hit
--   carries (a high-fTP single hit: all of it),
--   Critical Hit Rate and Critical Hit Damage for ones whose crits vary with TP,
--   Accuracy for many-hit ones (every hit has to land),
--   Magic Attack and Accuracy for magical ones.
local WS_FOCUS_TOP = 2.5
local WSC_KEYS = { str_wsc = 'STR', dex_wsc = 'DEX', vit_wsc = 'VIT', agi_wsc = 'AGI', int_wsc = 'INT', mnd_wsc = 'MND', chr_wsc = 'CHR' }

local function wsFocus(merged, p)
    local maxc = 0
    for _, c in pairs(p.wsc or {}) do
        maxc = math.max(maxc, c)
    end
    if maxc <= 0 then
        return
    end

    for _, stat in pairs(WSC_KEYS) do
        merged[stat] = nil
    end
    for key, c in pairs(p.wsc) do
        if c > 0 and WSC_KEYS[key] then
            merged[WSC_KEYS[key]] = WS_FOCUS_TOP * c / maxc
        end
    end

    if p.magical then
        merged.MATT = math.max(merged.MATT or 0, 1.5)
        merged.MACC = math.max(merged.MACC or 0, 0.8)
        return
    end

    merged.STR = math.max(merged.STR or 0, WS_FOCUS_TOP * 0.3)
    if p.ranged then
        merged.AGI = math.max(merged.AGI or 0, WS_FOCUS_TOP * 0.3)
    else
        merged.DEX = math.max(merged.DEX or 0, WS_FOCUS_TOP * 0.2)
    end

    local ftp   = (p.ftpMod and p.ftpMod[2]) or 1
    local hits  = p.numHits or 1
    local later = p.multiHitfTP and ftp or 1
    local first = ftp / (ftp + later * (hits - 1))
    if merged.ALL_WSDMG_ALL_HITS then
        merged.ALL_WSDMG_FIRST_HIT = merged.ALL_WSDMG_ALL_HITS * first
    end
    if p.critVaries then
        merged.CRITHITRATE       = math.max(merged.CRITHITRATE or 0, 2.0)
        merged.CRIT_DMG_INCREASE = math.max(merged.CRIT_DMG_INCREASE or 0, 1.5)
    end
    if hits >= 3 then
        merged[p.ranged and 'RACC' or 'ACC'] = math.max(merged[p.ranged and 'RACC' or 'ACC'] or 0, 1.0)
    end
end

local function buildSets(jobId, subJobId, dualWields, level, wsParams)
    local job       = jobName(jobId)
    local generated = generatedFor(job, level)
    local archetype = ARCHETYPES[JOB_ARCHETYPE[job] or 'melee']
    local sets      = {}

    local setNames = {}
    for setName, weightsKey in pairs(archetype.sets) do
        setNames[setName] = weightsKey
    end

    if jobId == xi.job.DNC or subJobId == xi.job.DNC then
        setNames.waltz = 'waltz'
    end

    for setName, weightsKey in pairs(setNames) do
        local source = WEIGHTS[weightsKey]
        local mods   = {}
        local merged = {}

        for k, v in pairs(source) do
            merged[k] = v
        end

        if setName == 'ws' and WS_STATS[job] then
            merged.STR, merged.DEX = nil, nil
            for k, v in pairs(WS_STATS[job]) do
                merged[k] = v
            end
        end

        -- The planner's own worth of each stat it models, over the table's
        -- guess (asked for 2026-11-25: bots choose as the gear planner does).
        -- Keep engaged Haste/DA/TA/ATT at least on par with the hand-tuned scale
        -- so endgame Haste/DA pieces (Byakko's Haidate, Velocious Belt, Dusk, etc.)
        -- aren't undervalued against flat ACC/DEX.
        local gen = generated and generated[setName]
        if gen then
            for k, v in pairs(gen) do
                if setName == 'engaged' and (k == 'HASTE_GEAR' or k == 'DOUBLE_ATTACK' or k == 'TRIPLE_ATTACK' or k == 'ATT') and source[k] then
                    merged[k] = math.max(v, source[k])
                else
                    merged[k] = v
                end
            end
        end

        if setName == 'ws' and wsParams then
            wsFocus(merged, wsParams)
        end

        -- Dual Wield+ only does anything with two weapons: nothing without the trait.
        if not dualWields then
            merged.DUAL_WIELD = nil
        end

        for k, v in pairs(merged) do
            if k ~= 'weaponDps' and k ~= 'dpsPerPercent' and k ~= 'sparse' and k ~= 'hpAtHitCap' and xi.mod[k] then
                mods[xi.mod[k]] = v
            end
        end

        sets[setName] = { mods = mods, weaponDps = merged.weaponDps or 0, dpsPerPercent = merged.dpsPerPercent or 0,
                          sparse = merged.sparse or false, hpAtHitCap = merged.hpAtHitCap or 0 }
    end

    return sets, archetype.weapon
end

-- What a stat point is worth to this job overall, by mod name: its engaged
-- set's weights, plus its spell sets' for a caster (the highest of each).
-- For judging food (worldbots_items.lua).
function gear.weightsFor(jobId)
    local archetype = ARCHETYPES[JOB_ARCHETYPE[jobName(jobId)] or 'melee']
    local merged    = {}
    for setName, weightsKey in pairs(archetype.sets) do
        if setName == 'engaged' or setName == 'nuke' or setName == 'cure' then
            for k, v in pairs(WEIGHTS[weightsKey] or {}) do
                if k ~= 'weaponDps' and k ~= 'dpsPerPercent' and k ~= 'sparse' and k ~= 'hpAtHitCap' then
                    merged[k] = math.max(merged[k] or 0, v)
                end
            end

            -- STR's weapon-damage part (engine-side for gear): as for a
            -- typical weapon of 25 damage.
            local u = (WEIGHTS[weightsKey] or {}).dpsPerPercent
            if u then
                merged.STR = math.max(merged.STR or 0, (WEIGHTS[weightsKey].STR or 0) + u * 25 / 25)
            end
        end
    end
    return merged
end

local function gearState(state)
    state.gear = state.gear or { worn = nil, planned = false }
    return state.gear
end

-----------------------------------
-- Job weapons. A job fights with its own weapon types (the engine strongly
-- favours them - botinventory.cpp jobWeapons): signature type first, then a
-- second. A bot without one it can wear gets one, in this order:
--   1. the weapon its job's unlock quest gives (Mumeito for SAM...), once,
--   2. its own: out of the bags it carries, or the Safe/Storage at home,
--   3. a shopping trip (worldbots_shop.lua - a job weapon counts as a big
--      upgrade, and the trip doesn't wait for levels to pass),
--   4. the weaponsmith: the best vendor-sold weapon of its types it can wear
--      and afford, by score (damage per delay), from any city's smith
--      (worldbots_vendor_weapons.lua).
-- "Without one" is judged by damage, not by type alone: a weapon of its types
-- that a vendor weapon it could buy would out-score WEAK_WEAPON times over
-- (Chaosbringer - 3 damage at 666 delay - against a Bronze Zaghnal) counts as
-- none.
-----------------------------------
local WEAK_WEAPON = 1.5
-- Same as the engine's jobWeapons, as weapon skill ids (1 = H2H ... 12 = staff).
local JOB_WEAPON_SKILLS =
{
    [xi.job.WAR] = { 6, 5 },  [xi.job.WHM] = { 11, 12 }, [xi.job.BLM] = { 12, 11 },
    [xi.job.RDM] = { 3, 2 },  [xi.job.THF] = { 2 },      [xi.job.PLD] = { 3 },
    [xi.job.DRK] = { 7, 4 },  [xi.job.BST] = { 5 },      [xi.job.BRD] = { 2 },
    [xi.job.RNG] = { 2, 5 },  [xi.job.SAM] = { 10 },     [xi.job.NIN] = { 9 },
    [xi.job.DRG] = { 8 },     [xi.job.SMN] = { 12 },     [xi.job.BLU] = { 3 },
    [xi.job.COR] = { 3, 2 },  [xi.job.DNC] = { 2 },      [xi.job.SCH] = { 12, 11 },
    [xi.job.GEO] = { 11 },    [xi.job.RUN] = { 4 },
}

-- What a player gets for the quest that unlocks the job.
-- Its job's weapon types (weapon skill ids), for the quest weapon skills it
-- goes after (worldbots_quests.lua wsReady).
function gear.jobWeaponSkills(job)
    return JOB_WEAPON_SKILLS[job] or {}
end

local UNLOCK_GIFTS =
{
    [xi.job.SAM] = 'MUMEITO',          -- Forge Your Destiny
    -- (DRK's Chaosbringer is left out: a gimmick weapon, not one to fight with.)
    [xi.job.RUN] = 'SOWILO_CLAYMORE',  -- Octavien
    [xi.job.PLD] = 'KITE_SHIELD',      -- A Knight's Test
    [xi.job.GEO] = 'MATRE_BELL',       -- Dances with Luopans (a handbell: worldbots_geo.lua keeps it on)
}
local UNLOCK_GIFT_VAR = '[WB]UnlockGift'  -- bit per job: gift already given

local function giveUnlockGift(bot)
    local job    = bot:getMainJob()
    local name   = UNLOCK_GIFTS[job]
    local itemId = name and xi.item[name]
    if itemId == nil then
        return
    end

    local given = bot:getCharVar(UNLOCK_GIFT_VAR)
    if bit.band(given, bit.lshift(1, job)) ~= 0 then
        return
    end

    if bot:hasItem(itemId) or bot:addItem(itemId) then
        bot:setCharVar(UNLOCK_GIFT_VAR, bit.bor(given, bit.lshift(1, job)))
        xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'item', 'unlock_gift',
            string.format('%s received %s for unlocking the job', bot:getName(), (name:lower():gsub('_', ' '))), { item_id = itemId })
    end
end

-- Monk belts, given at the level instead of questing them (Purple Belt:
-- Silence of the Rams, Brown Belt: Vola's test). Black Belt is still earned.
local MNK_BELTS =
{
    { level = 18, name = 'PURPLE_BELT', bit = 0 },
    { level = 40, name = 'BROWN_BELT',  bit = 1 },
}
local MNK_BELT_VAR = '[WB]MnkBelts'  -- bit per belt: already given

local function giveMonkBelts(bot)
    if bot:getMainJob() ~= xi.job.MNK then
        return
    end

    local given = bot:getCharVar(MNK_BELT_VAR)
    for _, belt in ipairs(MNK_BELTS) do
        local itemId = xi.item[belt.name]
        local flag   = bit.lshift(1, belt.bit)
        if itemId and bot:getMainLvl() >= belt.level and bit.band(given, flag) == 0 then
            if bot:hasItem(itemId) or bot:addItem(itemId) then
                given = bit.bor(given, flag)
                bot:setCharVar(MNK_BELT_VAR, given)
                xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'item', 'job_gift',
                    string.format('%s received %s', bot:getName(), (belt.name:lower():gsub('_', ' '))), { item_id = itemId })
            end
        end
    end
end

-- Artifact gear, given instead of questing it (bots can't): the job's AF
-- weapon at 40, then a piece of its artifact armour at each even level 52-60
-- (each piece's own equip level). Main job only. Item ids, not names (a few
-- enum names are duplicated). Dancers' armour is { male, female }.
local AF_WEAPON_LEVEL = 40
local ARTIFACT =
{
    [xi.job.WAR] = { weapon = { 16678 },        armour = { 14089, 13961, 12511, 14214, 12638 } }, -- Razor Axe; Fighter's
    [xi.job.MNK] = { weapon = { 17478 },        armour = { 14090, 13962, 12512, 12639, 14215 } }, -- Beat Cesti; Temple
    [xi.job.WHM] = { weapon = { 17422 },        armour = { 14091, 13855, 14216, 12640, 13963 } }, -- Blessed Hammer; Healer's
    [xi.job.BLM] = { weapon = { 17423 },        armour = { 14092, 13964, 14217, 12641, 13856 } }, -- Casting Wand; Wizard's
    [xi.job.RDM] = { weapon = { 16829 },        armour = { 14093, 13965, 14218, 12642, 12513 } }, -- Fencing Degen; Warlock's
    [xi.job.THF] = { weapon = { 16764 },        armour = { 13966, 12514, 14219, 12643, 14094 } }, -- Marauder's Knife; Rogue's
    [xi.job.PLD] = { weapon = { 17643 },        armour = { 14095, 13967, 12515, 14220, 12644 } }, -- Honor Sword; Gallant
    [xi.job.DRK] = { weapon = { 16798 },        armour = { 14096, 13968, 14221, 12645, 12516 } }, -- Raven Scythe; Chaos
    [xi.job.BST] = { weapon = { 16680 },        armour = { 14097, 13969, 12517, 12646, 14222 } }, -- Barbaroi Axe; Beast
    [xi.job.BRD] = { weapon = { 16766 },        armour = { 14098, 13857, 14223, 12647, 13970 } }, -- Paper Knife; Choral
    [xi.job.RNG] = { weapon = { 17188 },        armour = { 13971, 12518, 14224, 12648, 14099 } }, -- Sniping Bow; Hunter's
    [xi.job.SAM] = { weapon = { 17809 },        armour = { 14100, 14225, 13972, 13781, 13868 } }, -- Mumeito; Myochin
    [xi.job.NIN] = { weapon = { 17771, 17772 }, armour = { 14226, 14101, 13869, 13782, 13973 } }, -- Anju + Zushio; Ninja
    [xi.job.DRG] = { weapon = { 16887 },        armour = { 14227, 14102, 13974, 12649, 12519 } }, -- Peregrine; Drachen
    [xi.job.SMN] = { weapon = { 17532 },        armour = { 14228, 13975, 14103, 12650, 12520 } }, -- Kukulcan's Staff; Evoker's
    [xi.job.BLU] = { weapon = { 17717 },        armour = { 15684, 15600, 14928, 14521, 15265 } }, -- Immortal's Scimitar; Magus
    [xi.job.COR] = { weapon = { 18702 },        armour = { 15601, 14929, 15685, 14522, 15266 } }, -- Trump Gun; Corsair's
    [xi.job.PUP] = { weapon = { 17858 },        armour = { 15602, 15686, 14930, 14523, 15267 } }, -- Turbo Animator; Puppetry
    [xi.job.DNC] = { weapon = { 19203 },                                                          -- War Hoop; Dancer's
                     armour = { { 15002, 15003 }, { 16138, 16139 }, { 15746, 15747 }, { 15659, 15660 }, { 14578, 14579 } } },
    [xi.job.SCH] = {                            armour = { 15004, 15748, 16311, 14580, 16140 } }, -- (no AF weapon); Scholar's
}
local ARTIFACT_VAR = '[WB]Artifact' -- per job: bit 0 = weapon, bits 1-5 = armour (in level order)

-- Every artifact piece, job gift and Monk belt: never junk to the
-- inventory clear-out (botinventory.cpp isStockedKeeper).
-----------------------------------
-- Promyvion ENM Vision & Image trade-ins (Venessa in Ru'Lude Gardens)
-----------------------------------
local venessaMap = nil
function gear.venessaRewards()
    if venessaMap ~= nil then
        return venessaMap
    end
    venessaMap = {}
    if xi.item == nil then
        return venessaMap
    end
    local pairsList = {
        { 'BRILLIANT_VISION',   'SUMMONING_EARRING' },
        { 'PAINFUL_VISION',     'DARK_EARRING' },
        { 'TIMOROUS_VISION',    'ENFEEBLING_EARRING' },
        { 'VENERABLE_VISION',   'STRING_EARRING' },
        { 'VIOLENT_VISION',     'BUCKLER_EARRING' },
        { 'AUDACIOUS_VISION',   'DIVINE_EARRING' },
        { 'ENDEARING_VISION',   'SINGING_EARRING' },
        { 'PUNCTILIOUS_VISION', 'PARRYING_EARRING' },
        { 'VERNAL_VISION',      'EVASION_EARRING' },
        { 'VIVID_VISION',       'HEALING_EARRING' },
        { 'MALICIOUS_VISION',   'NINJUTSU_EARRING' },
        { 'PRETENTIOUS_VISION', 'ELEMENTAL_EARRING' },
        { 'PRISTINE_VISION',    'WIND_EARRING' },
        { 'SOLEMN_VISION',      'GUARDING_EARRING' },
        { 'VALIANT_VISION',     'AUGMENTING_EARRING' },
        { 'IMPETUOUS_VISION',   'TOREADORS_RING' },
        { 'TENUOUS_VISION',     'ASTRAL_ROPE' },
        { 'SNIDE_VISION',       'SAFETY_MANTLE' },
        { 'GRAVE_IMAGE',        'PIECE_OF_HABU_SKIN' },
        { 'BEATIFIC_IMAGE',     'TIGER_EYE' },
        { 'VALOROUS_IMAGE',     'SQUARE_OF_RHEIYOH_LEATHER' },
        { 'ANCIENT_IMAGE',      'OVERSIZED_FANG' },
        { 'VIRGIN_IMAGE',       'CHUNK_OF_SUPER_CERMET' },
    }
    for _, p in ipairs(pairsList) do
        local v, r = xi.item[p[1]], xi.item[p[2]]
        if v and r then
            venessaMap[v] = r
        end
    end
    return venessaMap
end

local function heldVenessaVision(bot)
    for visionId, rewardId in pairs(gear.venessaRewards()) do
        if bot:getItemCount(visionId) > 0 then
            return visionId, rewardId
        end
    end
    return nil, nil
end

function gear.wantsEnmTradeTrip(bot, charId, state, now)
    if bot:isEngaged() or bot:isDead() or now < (state.enmTradeTripAt or 0) then
        return nil
    end
    local visionId = heldVenessaVision(bot)
    if visionId and bot:getZoneID() ~= xi.zone.RULUDE_GARDENS then
        state.enmTradeTripAt = now + 30 * 60
        return xi.zone.RULUDE_GARDENS
    end
    return nil
end

function gear.enmTradeStep(bot, charId, state, now, zoneId)
    if bot:isEngaged() or bot:isDead() or zoneId ~= xi.zone.RULUDE_GARDENS or now < (state.enmTradeCheckAt or 0) then
        return false
    end
    state.enmTradeCheckAt = now + 60
    local visionId, rewardId = heldVenessaVision(bot)
    if visionId == nil or rewardId == nil or bot:getFreeSlotsCount() <= 0 then
        return false
    end
    if bot:delItem(visionId, 1) then
        bot:addItem(rewardId, 1)
        local vit = GetItemByID(visionId)
        local rit = GetItemByID(rewardId)
        local vname = vit and (vit:getName():gsub('_', ' ')) or tostring(visionId)
        local rname = rit and (rit:getName():gsub('_', ' ')) or tostring(rewardId)
        xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'gear', 'enm_reward_traded',
            string.format("%s traded %s to Venessa in Ru'Lude Gardens for %s", bot:getName(), vname, rname),
            { vision_id = visionId, item_id = rewardId })
        if ManageBotInventory then
            ManageBotInventory(charId)
        end
        return true
    end
    return false
end

local function registerProtected()
    if SetBotProtectedItems == nil then
        return
    end

    local ids = {}
    for _, set in pairs(ARTIFACT) do
        for _, itemId in ipairs(set.weapon or {}) do
            table.insert(ids, itemId)
        end

        for _, piece in ipairs(set.armour) do
            for _, itemId in ipairs(type(piece) == 'table' and piece or { piece }) do
                table.insert(ids, itemId)
            end
        end
    end

    for _, name in pairs(UNLOCK_GIFTS) do
        if xi.item[name] then
            table.insert(ids, xi.item[name])
        end
    end

    for _, belt in ipairs(MNK_BELTS) do
        if xi.item[belt.name] then
            table.insert(ids, xi.item[belt.name])
        end
    end

    -- The Sky & Sea pop items (worldbots_endgame.lua): kept for the linkshell's fights.
    for _, key in ipairs({ 'GEM_OF_THE_EAST', 'GEM_OF_THE_SOUTH', 'GEM_OF_THE_WEST', 'GEM_OF_THE_NORTH', 'SPRINGSTONE', 'SUMMERSTONE',
                           'AUTUMNSTONE', 'WINTERSTONE', 'SEAL_OF_GENBU', 'SEAL_OF_SEIRYU', 'SEAL_OF_BYAKKO', 'SEAL_OF_SUZAKU',
                           'CHUNK_OF_DIORITE', 'FLASK_OF_ROMAEVE_SPRING_WATER', 'CURTANA', 'BUCCANEERS_KNIFE',
                           'HIGH_QUALITY_EUVHI_ORGAN', 'HIGH_QUALITY_PHUABO_ORGAN', 'HIGH_QUALITY_XZOMIT_ORGAN', 'HIGH_QUALITY_HPEMDE_ORGAN',
                           'DEED_OF_PLACIDITY', 'DEED_OF_MODERATION', 'DEED_OF_SENSIBILITY',
                           'FIRST_VIRTUE', 'SECOND_VIRTUE', 'THIRD_VIRTUE', 'FOURTH_VIRTUE', 'FIFTH_VIRTUE', 'SIXTH_VIRTUE' }) do
        if xi.item[key] then
            table.insert(ids, xi.item[key])
        end
    end

    -- ZNM trophies (Rare/Ex, no use but Sanraku's seal): kept for the hand-in
    -- (worldbots_endgame.lua znmHandIn, every 5 min) - Elysium's Vulpangue's
    -- Wing was cleared out of Prompto's bags before it came round, 2026-12-04.
    if xi.znm == nil or xi.znm.TROPHIES == nil then
        pcall(require, 'scripts/globals/znm_data')
    end
    for trophyId in pairs(xi.znm and xi.znm.TROPHIES or {}) do
        table.insert(ids, trophyId)
    end

    -- Promyvion ENM Vision & Image rewards (traded to Venessa in Ru'Lude Gardens).
    for visionId in pairs(gear.venessaRewards()) do
        table.insert(ids, visionId)
    end

    -- All Abjurations and their cursed NQ/HQ armor pieces: never tossed by ClearOutBotStorage!
    if xi.abjurations then
        for i = 1, #xi.abjurations - 4, 5 do
            for j = 0, 2 do
                local id = xi.abjurations[i + j]
                if id and id > 0 then
                    table.insert(ids, id)
                end
            end
        end
    end

    SetBotProtectedItems(ids)
end

registerProtected()

-----------------------------------
-- Abjuration Uncursing (Northern San d'Oria Cathedral)
-----------------------------------
local UNCURSE_FALLBACK_SEC = 2 * 3600
local UNCURSE_REF_GIL      = 120000

-- Returns { abj, cursedNQ, cursedHQ, rewardNQ, rewardHQ } for the first
-- abjuration the bot currently holds, or nil.
local function heldAbjuration(bot)
    local list = xi.abjurations
    if list == nil then
        return nil
    end
    for i = 1, #list - 4, 5 do
        local abj = list[i]
        if abj and abj > 0 and bot:getItemCount(abj) > 0 then
            return { abj = abj, cursedNQ = list[i + 1], cursedHQ = list[i + 2], rewardNQ = list[i + 3], rewardHQ = list[i + 4] }
        end
    end
    return nil
end

function gear.wantsUncurseTrip(bot, charId, state, now)
    if bot:isEngaged() or bot:isDead() or now < (state.uncurseTripAt or 0) then
        return nil
    end
    local entry = heldAbjuration(bot)
    if entry == nil then
        return nil
    end
    local hasCursed = (entry.cursedHQ and bot:getItemCount(entry.cursedHQ) > 0) or
                      (entry.cursedNQ and bot:getItemCount(entry.cursedNQ) > 0)
    if hasCursed and bot:getZoneID() ~= xi.zone.NORTHERN_SAN_DORIA then
        state.uncurseTripAt = now + 30 * 60
        return xi.zone.NORTHERN_SAN_DORIA
    end
    return nil
end

function gear.uncurseStep(bot, charId, state, now, zoneId)
    if bot:isEngaged() or bot:isDead() or now < (state.uncurseCheckAt or 0) then
        return false
    end
    state.uncurseCheckAt = now + 120

    local entry = heldAbjuration(bot)
    if entry == nil then
        return false
    end

    local cursedId, rewardId = nil, nil
    if entry.cursedHQ and entry.rewardHQ and bot:getItemCount(entry.cursedHQ) > 0 then
        cursedId, rewardId = entry.cursedHQ, entry.rewardHQ
    elseif entry.cursedNQ and entry.rewardNQ and bot:getItemCount(entry.cursedNQ) > 0 then
        cursedId, rewardId = entry.cursedNQ, entry.rewardNQ
    end

    -- Holding both abjuration + cursed piece in Northern San d'Oria: uncurse at the Cathedral!
    if cursedId and rewardId then
        if zoneId == xi.zone.NORTHERN_SAN_DORIA then
            if bot:delItem(entry.abj, 1) and bot:delItem(cursedId, 1) then
                bot:addItem(rewardId, 1)
                bot:setCharVar('[WB]AbjNeed_' .. entry.abj, 0)
                local it   = GetItemByID(rewardId)
                local name = it and (it:getName():gsub('_', ' ')) or tostring(rewardId)
                xi.worldbots.log.event(bot, xi.worldbots.log.MILESTONE, 'gear', 'abjuration_uncursed',
                    string.format('%s uncursed an abjuration at the Cathedral in Northern San d\'Oria to obtain %s!', bot:getName(), name),
                    { item_id = rewardId, abjuration = entry.abj })
                if ManageBotInventory then
                    ManageBotInventory(charId)
                end
                return true
            end
        end
        return false
    end

    -- Still needs the cursed piece: try AH first, then fallback after 2 hours if affordable.
    local wantCursed = entry.cursedNQ
    if wantCursed == nil or wantCursed <= 0 or bot:getFreeSlotsCount() <= 0 then
        return false
    end

    local gil = bot:getGil()
    if GetBotAuctionPrice and BuyBotAuctionItem then
        local ahPrice = GetBotAuctionPrice(wantCursed, false) or 0
        if ahPrice > 0 and ahPrice <= math.floor(gil * 0.8) then
            if BuyBotAuctionItem(charId, wantCursed, false, ahPrice) then
                xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'gear', 'cursed_bought',
                    string.format('%s bought a cursed piece off the Auction House for %d gil to uncurse an abjuration', bot:getName(), ahPrice),
                    { item_id = wantCursed, price = ahPrice })
                return true
            end
        end
    end

    -- AH out of stock: place a commission on the crafter order board so a high-level
    -- crafter bot makes and delivers the cursed piece.
    if xi.worldbots.orders and xi.worldbots.orders.placeCursed then
        xi.worldbots.orders.placeCursed(bot, charId, wantCursed, now)
    end

    local var   = '[WB]AbjNeed_' .. entry.abj
    local since = bot:getCharVar(var)
    if since == 0 then
        bot:setCharVar(var, now)
        return false
    end

    -- Fallback: if no AH listing / crafter filled it after UNCURSE_FALLBACK_SEC,
    -- buy the cursed piece directly at reference price so the bot isn't stuck forever.
    local fallbackCost = math.min(UNCURSE_REF_GIL, math.max(25000, math.floor(gil * 0.6)))
    if now >= since + UNCURSE_FALLBACK_SEC and gil >= fallbackCost then
        bot:delGil(fallbackCost)
        if bot:addItem(wantCursed, 1) then
            local it   = GetItemByID(wantCursed)
            local name = it and (it:getName():gsub('_', ' ')) or tostring(wantCursed)
            xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'gear', 'cursed_acquired',
                string.format('%s acquired %s for %d gil to uncurse an abjuration', bot:getName(), name, fallbackCost),
                { item_id = wantCursed, price = fallbackCost })
            return true
        else
            bot:addGil(fallbackCost)
        end
    end

    return false
end

local function giveArtifact(bot)
    local job = bot:getMainJob()
    local set = ARTIFACT[job]
    if set == nil then
        return
    end

    local var   = ARTIFACT_VAR .. job
    local given = bot:getCharVar(var)
    local level = bot:getMainLvl()
    local male  = bot:getGender() == 1

    -- By what it holds, not the flag alone: pieces the clear-out threw out
    -- (before AF was protected) are handed out again. The flag just marks
    -- what it was given, for the log.
    local function give(flag, items, needed)
        if level < needed then
            return
        end

        for _, itemId in ipairs(items) do
            if not bot:hasItem(itemId) then
                -- A full inventory: room first (bags, wardrobes).
                if bot:getFreeSlotsCount() == 0 and StowBotKeepers then
                    StowBotKeepers(bot:getID(), 2, false)
                end

                if not bot:addItem(itemId) then
                    return -- still no room: try again at the next upkeep
                end

                xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'item', 'artifact',
                    string.format('%s received artifact gear: %s', bot:getName(), GetItemByID(itemId) and (GetItemByID(itemId):getName():gsub('_', ' ')) or tostring(itemId)),
                    { item_id = itemId, again = bit.band(given, flag) ~= 0 and 1 or 0 })
            end
        end

        if bit.band(given, flag) == 0 then
            given = bit.bor(given, flag)
            bot:setCharVar(var, given)
        end
    end

    if set.weapon then
        give(1, set.weapon, AF_WEAPON_LEVEL)
    end

    for i, piece in ipairs(set.armour) do
        local itemId = type(piece) == 'table' and (male and piece[1] or piece[2]) or piece
        give(bit.lshift(1, i), { itemId }, 50 + 2 * i)
    end
end

-- Steps 1 and 2: true if it has a job weapon afterwards (or never needs one).
-- atHome: at its Mog House, where the Safe and Storage open.
function gear.arm(bot, charId, atHome)
    if BotNeedsJobWeapon == nil or not BotNeedsJobWeapon(charId) then
        return true
    end

    giveUnlockGift(bot)
    if BotNeedsJobWeapon(charId) then
        RetrieveBotJobWeapon(charId, atHome == true)
    end

    return not BotNeedsJobWeapon(charId)
end

-- The best vendor weapon of its job's types it can wear and afford, by score
-- (GetBotWeaponScore): { itemId, price, name, score } or nil.
local function bestVendorWeapon(bot, charId, money)
    local skills = JOB_WEAPON_SKILLS[bot:getMainJob()]
    local stock  = xi.worldbots.vendorWeapons
    if skills == nil or stock == nil or GetBotWeaponScore == nil then
        return nil
    end

    local level, best = bot:getMainLvl(), nil
    for _, skill in ipairs(skills) do
        for _, entry in ipairs(stock[skill] or {}) do
            local itemId = xi.item[entry.item]
            if itemId and entry.level <= level and entry.price <= money then
                local score = GetBotWeaponScore(charId, itemId)
                if score > 0 and (best == nil or score > best.score or (score == best.score and entry.price < best.price)) then
                    best = { itemId = itemId, price = entry.price, name = entry.item, score = score }
                end
            end
        end
    end

    return best
end

local function spendable(bot)
    local shop = xi.worldbots.shop
    return math.max(0, shop and shop.budget and shop.budget(bot) or bot:getGil())
end

-- Short of a weapon worth fighting with: none of its job's types, or one a
-- vendor weapon it could buy now beats WEAK_WEAPON times over. The weapon to
-- buy comes back too (when there is one).
function gear.needsWeapon(charId, bot)
    if BotNeedsJobWeapon == nil then
        return false
    end

    if BotNeedsJobWeapon(charId) then
        return true, bot and bestVendorWeapon(bot, charId, spendable(bot))
    end

    if bot == nil then
        return false
    end

    local best = bestVendorWeapon(bot, charId, spendable(bot))
    if best == nil then
        return false
    end

    local current = GetBotWeaponScore(charId, bot:getEquipID(xi.slot.MAIN))
    return best.score >= WEAK_WEAPON * current, best
end

-- Step 4: buys the best vendor weapon of its job's types it can wear and
-- afford, if it's short of one. True if it bought one.
function gear.orderWeapon(bot, charId, state)
    local short, best = gear.needsWeapon(charId, bot)
    if not short or best == nil then
        return false
    end

    if bot:addItem(best.itemId) then
        bot:delGil(best.price)
        xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'item', 'ordered_weapon',
            string.format('%s bought %s from a weaponsmith for %d gil', bot:getName(), (best.name:lower():gsub('_', ' ')), best.price),
            { item_id = best.itemId, gil = best.price })
        ManageBotInventory(charId)
        gear.plan(bot, charId, state)
        return true
    end

    return false
end

-----------------------------------
-- Dual wield: jobs whose style is two one-handed weapons - Ninjas (two
-- katanas), Dancers and Thieves (two daggers), Blue Mages - and about a third
-- of Warriors (axes or swords, with /NIN - worldbots_jobs.lua). The engine
-- gives them an off-hand weapon once they have the Dual Wield trait
-- (botinventory.cpp equipDualWield); anyone else with the trait takes one
-- only when it beats their shield.
-----------------------------------
local DUAL_WIELD_JOBS  = { [xi.job.NIN] = true, [xi.job.DNC] = true, [xi.job.THF] = true, [xi.job.BLU] = true,
                          [xi.job.WAR] = true, [xi.job.RNG] = true } -- (Warriors and Rangers: two weapons, /NIN or /DNC)
local DUAL_WIELD_VAR   = '[WB]DualWieldStyle' -- 1 = a Warrior who dual wields, 2 = one who doesn't
local WAR_DUAL_CHANCE  = 0.35

-- Does this Warrior fight with two weapons? Decided once, per bot.
function gear.dualWieldWarrior(bot)
    local style = bot:getCharVar(DUAL_WIELD_VAR)
    if style == 0 then
        style = math.randomFloat(0, 1) < WAR_DUAL_CHANCE and 1 or 2
        bot:setCharVar(DUAL_WIELD_VAR, style)
    end
    return style == 1
end

-- A Paladin tanking an endgame fight (called to one, or in it) keeps its
-- shield, /NIN or not - blocks, and shadows on top for mitigation. In
-- everyday fights a /NIN Paladin may take a second weapon when it's worth
-- more than the shield.
function gear.shieldFirst(bot, charId)
    local eg = xi.worldbots.endgame
    return bot:getMainJob() == xi.job.PLD and eg ~= nil and
        ((eg.eventOf and eg.eventOf(charId) ~= nil) or (eg.callOf and eg.callOf(charId) ~= nil))
end

function gear.dualWieldFocus(bot)
    local job = bot:getMainJob()
    return DUAL_WIELD_JOBS[job] == true or (job == xi.job.WAR and gear.dualWieldWarrior(bot))
end

-- Re-plans every set from what the bot carries now and equips its weapons.
-- Call during inventory upkeep, out of combat.
function gear.plan(bot, charId, state)
    gear.arm(bot, charId, false)
    giveMonkBelts(bot)
    giveArtifact(bot)
    if xi.worldbots.pets and xi.worldbots.pets.giftPacts then xi.worldbots.pets.giftPacts(bot) end
    if xi.worldbots.pets and xi.worldbots.pets.giftAnimator then xi.worldbots.pets.giftAnimator(bot) end
    if xi.worldbots.pets and xi.worldbots.pets.namePets then xi.worldbots.pets.namePets(bot) end
    if xi.worldbots.corsair and xi.worldbots.corsair.learnRolls then
        xi.worldbots.corsair.learnRolls(bot) -- (no dice for bots)
    end
    if xi.worldbots.blue and xi.worldbots.blue.learnSpells then
        xi.worldbots.blue.learnSpells(bot) -- (as it levels: monsters rarely use their moves before bots kill them)
    end
    if xi.worldbots.geo and xi.worldbots.geo.learnSpells then
        if bot:getMainJob() == xi.job.GEO then
            giveUnlockGift(bot) -- (its Matre Bell: not a weapon - gear.arm only gifts a bot without one)
        end
        xi.worldbots.geo.learnSpells(bot) -- (no Adoulin vendors yet: on reaching the level)
        xi.worldbots.geo.equipBell(bot)
    end

    if SetBotDualWieldFocus then
        SetBotDualWieldFocus(charId, gear.dualWieldFocus(bot))
    end
    if SetBotShieldFirst then
        SetBotShieldFirst(charId, gear.shieldFirst(bot, charId))
    end

    local g                = gearState(state)
    -- (its weapon skill set: for the weapon skill it uses most)
    local wsMain   = bot:getCharVar('[WB]WsMain')
    local wsParams = nil
    if wsMain > 0 and xi.worldbots.skillchain and xi.worldbots.skillchain.wsParamsById then
        wsParams = xi.worldbots.skillchain.wsParamsById(wsMain)
    end
    local sets, weaponSet  = buildSets(bot:getMainJob(), bot:getSubJob(), bot:hasTrait(xi.trait.DUAL_WIELD), bot:getMainLvl(), wsParams)

    PlanBotGear(charId, sets, weaponSet)
    g.planned = true
    g.worn    = nil -- force the next wear() to apply the fresh plan
end

-- Puts on a named set (no-op if it's already the one worn).
function gear.wear(charId, state, name)
    local g = gearState(state)
    if not g.planned or g.worn == name then
        return
    end

    EquipBotGearSet(charId, name)
    g.worn = name
end

-- The set for what the bot is doing right now: engaged or idle. Called after a
-- weapon skill or spell to swap back from the action's set.
function gear.base(bot, charId, state)
    if not bot:isEngaged() then
        gear.wear(charId, state, 'idle')
        return
    end

    -- A shooter with nothing to shoot comes in to melee: its melee set.
    local ranged = xi.worldbots.ranged
    if
        JOB_ARCHETYPE[jobName(bot:getMainJob()) or ''] == 'shooter' and
        ranged and ranged.standoff(bot, charId, state, GetSystemTime()) == nil
    then
        gear.wear(charId, state, 'melee')
        return
    end

    gear.wear(charId, state, 'engaged')
end

-- A shooter (RNG, COR) with no ranged weapon to shoot, or a far older one
-- than a vendor sells for its level: buys the best bow, crossbow or gun it
-- can use and afford (worldbots_vendor_ranged.lua), and a stack of ammo that
-- fits. True if it bought anything. Called from a shopping trip's end
-- (worldbots_shop.lua shop.finish), like orderWeapon.
local RANGED_UPGRADE_LEVELS = 10 -- a vendor weapon this many levels newer is worth buying
local AMMO_STACK            = 99

local function jobBit(job)
    return bit.lshift(1, job - 1)
end

local function bestVendor(list, job, level, money)
    local best = nil
    for _, skillList in pairs(list or {}) do
        for _, entry in ipairs(skillList) do
            local itemId = xi.item[entry.item]
            if
                itemId and entry.level <= level and entry.price <= money and
                bit.band(entry.jobs, jobBit(job)) ~= 0 and
                (best == nil or entry.level > best.level or (entry.level == best.level and entry.price < best.price))
            then
                best = { itemId = itemId, level = entry.level, price = entry.price, name = entry.item }
            end
        end
    end

    return best
end

-- The best bow, crossbow or gun it already owns and can use, in a bag it
-- equips from (nil if none). The engine only puts one on with ammo that
-- fits (botinventory.cpp bestRanged), so one bought without ammo sat in the
-- bags while the bot - seeing nothing equipped - bought another, and
-- another (a level 63 Ranger with 60 bows and no arrows, 2026-12-03).
local EQUIP_BAGS = { 0, 8, 10, 11, 12, 13, 14, 15, 16 }

local function bestOwnedRanged(bot)
    local job, level = bot:getMainJob(), bot:getMainLvl()
    local best = nil
    for skill, list in pairs(xi.worldbots.rangedWeapons or {}) do
        for _, e in ipairs(list) do
            local itemId = xi.item[e.item]
            if
                itemId and e.level <= level and bit.band(e.jobs, jobBit(job)) ~= 0 and
                (best == nil or e.level > best.level) and bot:hasItem(itemId)
            then
                for _, bag in ipairs(EQUIP_BAGS) do
                    if bot:findItem(itemId, bag) then
                        best = { itemId = itemId, level = e.level, bag = bag, skill = skill }
                        break
                    end
                end
            end
        end
    end
    return best
end
gear.bestOwnedRanged = bestOwnedRanged

-- A shooter with nothing in its ranged slot but a bow or gun in its bags:
-- puts it on, so it knows what ammo to buy (worldbots_ranged.lua). True if it did.
function gear.readyRanged(bot, charId)
    local ranged = xi.worldbots.ranged
    if ranged == nil or not ranged.isShooter(bot) or GetBotRanged == nil or GetBotRanged(charId).rangedId ~= 0 then
        return false
    end
    local owned = bestOwnedRanged(bot)
    if owned == nil then
        return false
    end
    bot:equipItem(owned.itemId, owned.bag, xi.slot.RANGED)
    return GetBotRanged(charId).rangedId ~= 0
end

function gear.needsRanged(bot, charId)
    local ranged = xi.worldbots.ranged
    if ranged == nil or not ranged.isShooter(bot) or GetBotRanged == nil or xi.worldbots.vendorRanged == nil then
        return false
    end

    local r    = GetBotRanged(charId)
    local best = bestVendor(xi.worldbots.vendorRanged, bot:getMainJob(), bot:getMainLvl(), spendable(bot))
    if r.rangedId == 0 then
        -- (one in its bags, near enough as good: it needs ammo, not another)
        local owned = bestOwnedRanged(bot)
        if owned and (best == nil or best.level < owned.level + RANGED_UPGRADE_LEVELS) then
            return false, best
        end
        return true, best
    end

    local item = GetItemByID(r.rangedId)
    local have = item and item:getReqLvl() or 0
    return best ~= nil and best.level >= have + RANGED_UPGRADE_LEVELS, best
end

function gear.orderRanged(bot, charId, state)
    local short, best = gear.needsRanged(bot, charId)
    if not short or best == nil or not bot:addItem(best.itemId) then
        return false
    end

    bot:delGil(best.price)
    xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'item', 'ordered_weapon',
        string.format('%s bought %s from a weaponsmith for %d gil', bot:getName(), (best.name:lower():gsub('_', ' ')), best.price),
        { item_id = best.itemId, gil = best.price })

    ManageBotInventory(charId)
    gear.plan(bot, charId, state)
    if xi.worldbots.ranged then
        xi.worldbots.ranged.forget(state)
    end

    -- Ammo that fits it: the newest kind it can afford a stack of.
    local ammo = nil
    for _, skillList in pairs(xi.worldbots.vendorAmmo or {}) do
        for _, entry in ipairs(skillList) do
            local itemId = xi.item[entry.item]
            if
                itemId and entry.level <= bot:getMainLvl() and entry.price * AMMO_STACK <= spendable(bot) and
                bit.band(entry.jobs, jobBit(bot:getMainJob())) ~= 0 and
                IsBotAmmoFor and IsBotAmmoFor(charId, itemId) and
                (ammo == nil or entry.level > ammo.level)
            then
                ammo = { itemId = itemId, level = entry.level, price = entry.price, name = entry.item }
            end
        end
    end

    if ammo and bot:addItem(ammo.itemId, AMMO_STACK) then
        bot:delGil(ammo.price * AMMO_STACK)
        xi.worldbots.log.event(bot, xi.worldbots.log.DETAIL, 'item', 'bought_ammo',
            string.format('%s bought %d %s', bot:getName(), AMMO_STACK, (ammo.name:lower():gsub('_', ' '))),
            { item_id = ammo.itemId, gil = ammo.price * AMMO_STACK })
        ManageBotInventory(charId)
        gear.plan(bot, charId, state)
        xi.worldbots.ranged.forget(state)
    end

    return true
end

-- Just before a weapon skill.
function gear.forWeaponSkill(charId, state)
    gear.wear(charId, state, 'ws')
end

-- Just before a tank's enmity builder (wrappers below).
function gear.forEnmity(charId, state)
    gear.wear(charId, state, 'enmity')
end

-- The tanks' enmity builders: abilities on use, Flash as it's cast (its
-- enmity is worked out when it goes off, so the set goes on once it's
-- started - after precast, like a midcast set). Hooked into the engine
-- calls (worldbots_usage.lua) so every caller gets the swap (strategy
-- holdHate, roles tankAct, abilities...); gear.base swaps the engaged set
-- back on the next tick.
local ENMITY_ABILITIES = { [35] = true, [46] = true, [48] = true, [92] = true, [204] = true,
                           [366] = true, [369] = true, [371] = true, [372] = true, [373] = true }
local ENMITY_SPELLS    = { [112] = true } -- Flash

local function enmityState(charId)
    local states = xi.worldbots._states
    local state  = states and states[charId]
    if state == nil or state.gear == nil or not state.gear.planned then
        return nil
    end
    local bot = GetPlayerByID(charId)
    if bot == nil or JOB_ARCHETYPE[jobName(bot:getMainJob()) or ''] ~= 'tank' then
        return nil
    end
    return state
end

-- Called from worldbots_usage.lua's UseBotAbility / CastBotSpell wrappers
-- (one set of wrappers, kept across reloads - two would drop each other).
function gear.beforeAbility(charId, abilityId)
    if ENMITY_ABILITIES[abilityId] then
        local state = enmityState(charId)
        if state then
            gear.forEnmity(charId, state)
        end
    end
end

function gear.afterSpell(charId, spellId, result)
    if ENMITY_SPELLS[spellId] and result == 0 then -- (0 = started: BotCastResult::Cast)
        local state = enmityState(charId)
        if state then
            gear.forEnmity(charId, state)
        end
    end
end

-- Just before a Curing / Divine Waltz (worldbots_dancer.lua).
function gear.forWaltz(charId, state)
    gear.wear(charId, state, 'waltz')
end

-- Just before a spell of the given worldbots_magic family kind.
function gear.forSpell(charId, state, kind)
    local set = SPELL_SET[kind]
    if set then
        gear.wear(charId, state, set)
    end
end

return gear
