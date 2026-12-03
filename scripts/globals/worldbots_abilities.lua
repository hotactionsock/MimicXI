-----------------------------------
-- xi.worldbots.abilities - job abilities with real conditions.
--
-- One ordered rule list, keyed by ability name: a rule fires when the bot has
-- the ability ready (main or sub job - GetBotAbilities) and its `when` says
-- so. Rules see a context:
--   ctx.bot, ctx.charId, ctx.state, ctx.now
--   ctx.role       - party role ('tank', 'healer', 'support', 'damage') or nil solo
--   ctx.tanking    - it should hold the mob: party tank, or solo
--   ctx.party      - in a party
--   ctx.engagedFor - seconds since it engaged
--   ctx.hpp, ctx.mpp, ctx.tp
--   ctx.mob        - its target (alive), ctx.mobHpp
--   ctx.has(name)  - has xi.effect[name]
--   ctx.onMe       - the mob is attacking it
--
-- Usage is tallied per job and printed to the map log every few minutes
-- ("[WB abilities] ..."), so each job's kit can be checked in play.
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.abilities = xi.worldbots.abilities or {}

local abilities = xi.worldbots.abilities

local ENGAGE_SETTLE_SEC = 2
local TALLY_PRINT_SEC   = 10 * 60

-----------------------------------
-- Helpers
-----------------------------------

local RUNES =
{
    -- rune ability, its effect, the element it strikes with (Lunge/Swipe)
    { 'IGNIS',    'IGNIS',    'FIRE' },
    { 'GELUS',    'GELUS',    'ICE' },
    { 'FLABRA',   'FLABRA',   'WIND' },
    { 'TELLUS',   'TELLUS',   'EARTH' },
    { 'SULPOR',   'SULPOR',   'THUNDER' },
    { 'UNDA',     'UNDA',     'WATER' },
    { 'LUX',      'LUX',      'LIGHT' },
    { 'TENEBRAE', 'TENEBRAE', 'DARK' },
}

local function maxRunes(bot)
    local level = bot:getMainJob() == xi.job.RUN and bot:getMainLvl() or bot:getSubLvl()
    return level >= 65 and 3 or level >= 35 and 2 or 1
end

-- A boss fight against a breath of one element (def.barElement): the rune
-- that resists it - its wards (Valiance, Vallation) are the party's
-- resistance then, not Lunge's damage. Unda resists fire, and round the wheel.
local RESISTS = { FIRE = 'UNDA', ICE = 'IGNIS', WIND = 'GELUS', EARTH = 'FLABRA', THUNDER = 'TELLUS', WATER = 'SULPOR',
                  LIGHT = 'TENEBRAE', DARK = 'LUX' }

-- The rune whose element the mob resists least (Lunge hits harder, and
-- Gambit/Rayke would work with it); keeps the current rune on a tie.
local function bestRune(bot, mob)
    local S = xi.worldbots.strategy
    local f = S and S.fightOf and S.fightOf(bot:getID(), GetSystemTime())
    if f and f.def and f.def.barElement and RESISTS[f.def.barElement] then
        return RESISTS[f.def.barElement]
    end
    local current = bot:getActiveRuneCount() > 0 and bot:getHighestRuneEffect() or 0
    local best, bestRank = nil, math.huge
    for _, r in ipairs(RUNES) do
        local rank = 0
        local mod  = xi.mod[r[3] .. '_RES_RANK']
        if mob and mod then
            rank = mob:getMod(mod)
        end

        if xi.effect[r[2]] == current then
            rank = rank - 0.5 -- a nudge to keep what it has
        end

        if rank < bestRank then
            best, bestRank = r[1], rank
        end
    end

    return best
end

local SHOTS =
{
    { 'FIRE_SHOT', 'FIRE_CARD', 'FIRE' },        { 'ICE_SHOT', 'ICE_CARD', 'ICE' },
    { 'WIND_SHOT', 'WIND_CARD', 'WIND' },        { 'EARTH_SHOT', 'EARTH_CARD', 'EARTH' },
    { 'THUNDER_SHOT', 'THUNDER_CARD', 'THUNDER' }, { 'WATER_SHOT', 'WATER_CARD', 'WATER' },
}

-- The Quick Draw shot it has a card for that the mob resists least.
local function bestShot(bot, mob, ready)
    local best, bestRank = nil, math.huge
    for _, sh in ipairs(SHOTS) do
        local id   = xi.jobAbility[sh[1]]
        local card = xi.item[sh[2]]
        local mod  = xi.mod[sh[3] .. '_RES_RANK']
        if id and ready[id] and card and bot:getItemCount(card) > 0 then
            local rank = mod and mob:getMod(mod) or 0
            if rank < bestRank then
                best, bestRank = sh[1], rank
            end
        end
    end

    return best
end

local function runeCount(bot)
    return bot:getActiveRuneCount()
end

-----------------------------------
-- Rules (first ready + wanted one fires; one ability per check)
-----------------------------------

-- Scholar: which Arts suit what the bot is doing - healing (party healer, or
-- a WHM main) wants Light Arts, anything else Dark Arts.
local function wantsLight(c)
    return c.role == 'healer' or c.bot:getMainJob() == xi.job.WHM
end

-- A fight that has turned: low HP with the mob on it.
local function danger(c)
    return c.hpp < 35 and c.onMe
end

-- Party emergency: 2+ living party members below 40% HP or any member below 25% HP.
local function partyDanger(c)
    if not c.party then
        return false
    end
    local hurt = 0
    for _, m in ipairs(GetBotParty(c.charId) or {}) do
        if not m.dead and m.hpp then
            if m.hpp < 25 then
                return true
            elseif m.hpp < 40 then
                hurt = hurt + 1
            end
        end
    end
    return hurt >= 2
end

-- A fight worth a 2-hour for offence: a notorious monster with plenty of HP
-- left, or one going badly.
local function bigFight(c)
    return (c.mob:isNM() and c.mobHpp > 40) or danger(c)
end

-- 2-hours are main-job only (a sub job's never loads, but be sure).
local function main(c, job)
    return c.bot:getMainJob() == xi.job[job]
end

-- Helper: check mob ecosystem safely for killer circles (Holy/Arcane/Warding/Ancient Circle).
local function mobEco(c, ecoName)
    local eco = xi.ecosystem and xi.ecosystem[ecoName]
    if eco == nil or c.mob == nil or c.mob.getEcosystem == nil then
        return false
    end
    local ok, v = pcall(c.mob.getEcosystem, c.mob)
    return ok and v == eco
end

-- Helper: check pet HP% for BST Reward / PUP Repair / DRG Spirit Bond.
local function petHpp(c)
    local pet = c.bot and c.bot.getPet and c.bot:getPet()
    if pet and not pet:isDead() then
        return pet:getHPP()
    end
    return nil
end

local RULES =
{
    -- ── 2-hours ──
    { 'INVINCIBLE',       function(c) return main(c, 'PLD') and (danger(c) or (c.mob:isNM() and c.onMe and c.hpp < 45)) end },
    { 'PERFECT_DODGE',    function(c) return main(c, 'THF') and danger(c) end },
    { 'BENEDICTION',      function(c) return main(c, 'WHM') and (c.hpp < 30 or partyDanger(c)) end },
    { 'TRANCE',           function(c) return main(c, 'DNC') and (danger(c) or partyDanger(c)) end },
    { 'MANAFONT',         function(c) return main(c, 'BLM') and (c.mpp < 15 or (c.mob:isNM() and c.mobHpp > 40)) and (c.mobHpp > 30 or danger(c)) end },
    { 'CHAINSPELL',       function(c) return main(c, 'RDM') and (danger(c) or partyDanger(c) or (c.mob:isNM() and c.mobHpp > 40 and c.mpp > 40)) end },
    { 'TABULA_RASA',      function(c) return main(c, 'SCH') and (c.mpp < 15 or danger(c) or partyDanger(c)) end },
    { 'MIGHTY_STRIKES',   function(c) return main(c, 'WAR') and bigFight(c) end },
    { 'HUNDRED_FISTS',    function(c) return main(c, 'MNK') and bigFight(c) end },
    { 'BLOOD_WEAPON',     function(c) return main(c, 'DRK') and bigFight(c) end },
    { 'MEIKYO_SHISUI',    function(c) return main(c, 'SAM') and bigFight(c) and c.tp < 1000 end },
    { 'EAGLE_EYE_SHOT',   function(c) return main(c, 'RNG') and bigFight(c) end },
    { 'SOUL_VOICE',       function(c) return main(c, 'BRD') and c.mob:isNM() and c.party end },
    { 'AZURE_LORE',       function(c) return main(c, 'BLU') and bigFight(c) end },
    { 'SPIRIT_SURGE',     function(c) return main(c, 'DRG') and bigFight(c) end },
    { 'ASTRAL_FLOW',      function(c) return main(c, 'SMN') and bigFight(c) end },
    { 'WILD_CARD',        function(c) return main(c, 'COR') and c.mob:isNM() and c.party and c.mobHpp < 70 end },

    -- ── Defensive / recovery / hate-shed ──
    { 'DIVINE_SEAL',      function(c) return (c.hpp < 40 or partyDanger(c)) and xi.worldbots.magic.knows(c.state, 'cure') end }, -- (the next Cure doubles)
    { 'CONTRADANCE',      function(c) return main(c, 'DNC') and (c.hpp < 45 or partyDanger(c)) and not c.has('CONTRADANCE') end },
    -- Convert swaps HP and MP: not with the mob on it (it'd be left on its
    -- old MP's worth of HP). A party's healer (an RDM standing in) converts
    -- sooner - its MP is everyone's cures (2026-12-02).
    { 'CONVERT',          function(c) return (c.mpp < 25 or (c.role == 'healer' and c.mpp < 35)) and c.hpp > 70 and not c.onMe end },
    { 'CHIVALRY',         function(c) return main(c, 'PLD') and c.mpp < 45 and c.tp >= 1000 end },
    { 'FEALTY',           function(c) return main(c, 'PLD') and c.tanking and c.mob:isNM() and c.onMe end },
    { 'MAJESTY',          function(c) return main(c, 'PLD') and not c.has('MAJESTY') and (c.party or c.hpp < 75) end },
    { 'RAMPART',          function(c) return c.tanking and c.onMe and c.hpp < 75 end },
    { 'MANTRA',           function(c) return main(c, 'MNK') and c.party and c.mob:isNM() and c.engagedFor >= ENGAGE_SETTLE_SEC end },
    { 'HIDE',             function(c) return main(c, 'THF') and c.party and c.onMe and c.role ~= 'tank' end },
    { 'CAMOUFLAGE',       function(c) return main(c, 'RNG') and c.party and c.onMe and c.role ~= 'tank' and not c.has('CAMOUFLAGE') end },
    -- Super Jump sheds hate: a party DRG the mob turned on.
    { 'SUPER_JUMP',       function(c) return c.party and c.onMe and c.role ~= 'tank' end },
    -- Pet care (BST Reward, PUP Repair/Maintenance, DRG Spirit Bond).
    { 'REWARD',           function(c) local hp = petHpp(c); return main(c, 'BST') and hp ~= nil and hp < 50 end },
    { 'REPAIR',           function(c) local hp = petHpp(c); return main(c, 'PUP') and hp ~= nil and hp < 50 end },
    { 'MAINTENANCE',      function(c) local hp = petHpp(c); return main(c, 'PUP') and hp ~= nil and hp < 70 end },
    { 'SPIRIT_BOND',      function(c) return main(c, 'DRG') and petHpp(c) ~= nil and not c.has('SPIRIT_BOND') and (c.tanking or c.hpp < 75) end },
    { 'ELEMENTAL_SIPHON', function(c) return main(c, 'SMN') and petHpp(c) ~= nil and c.mpp < 45 end },

    -- ── Killer Circles (party-wide vs matching ecosystem) ──
    { 'HOLY_CIRCLE',      function(c) return mobEco(c, 'UNDEAD') and not c.has('HOLY_CIRCLE') end },
    { 'ARCANE_CIRCLE',    function(c) return mobEco(c, 'ARCANA') and not c.has('ARCANE_CIRCLE') end },
    { 'WARDING_CIRCLE',   function(c) return mobEco(c, 'DEMON') and not c.has('WARDING_CIRCLE') end },
    { 'ANCIENT_CIRCLE',   function(c) return mobEco(c, 'DRAGON') and not c.has('ANCIENT_CIRCLE') end },

    -- ── Stances ──
    -- RDM: Composure always up (2 hours: accuracy, and its own Refresh/Haste/
    -- Phalanx last three times as long - MP saved). Never used before 2026-12-02.
    { 'COMPOSURE',        function(c) return main(c, 'RDM') and not c.has('COMPOSURE') end },
    { 'SEIGAN',           function(c) return c.onMe and c.hpp < 65 and not c.has('SEIGAN') end },
    { 'YONIN',            function(c) return c.role == 'tank' and not c.has('YONIN') end },
    { 'INNIN',            function(c) return c.role ~= 'tank' and c.party and not c.has('INNIN') and not c.onMe end },
    { 'COUNTERSTANCE',    function(c) return main(c, 'MNK') and c.onMe and c.hpp > 55 and not c.has('COUNTERSTANCE') end },
    { 'FOOTWORK',         function(c) return main(c, 'MNK') and c.engagedFor >= ENGAGE_SETTLE_SEC and not c.has('FOOTWORK') and not c.has('HUNDRED_FISTS') end },
    { 'VELOCITY_SHOT',    function(c) return main(c, 'RNG') and c.engagedFor >= ENGAGE_SETTLE_SEC and not c.has('VELOCITY_SHOT') end },
    { 'SABER_DANCE',      function(c) return main(c, 'DNC') and c.role ~= 'healer' and not c.onMe and not c.has('SABER_DANCE') and not c.has('FAN_DANCE') end },
    { 'FAN_DANCE',        function(c) return main(c, 'DNC') and c.onMe and c.hpp < 55 and not c.has('FAN_DANCE') end },

    -- ── Offence & Merit JAs ──
    -- DRK: Last Resort and Souleater cost defence/HP - not when it's the one
    -- being hit and hurting, nor solo against a fresh mob.
    { 'LAST_RESORT',      function(c) return c.engagedFor >= ENGAGE_SETTLE_SEC and c.hpp > 60 and (c.party and not c.onMe or c.mobHpp < 60) end },
    { 'SOULEATER',        function(c) return c.tp >= 1000 and c.hpp > 75 and (c.party and not c.onMe or c.mobHpp < 50) end },
    { 'CONSUME_MANA',     function(c) return main(c, 'DRK') and c.tp >= 1000 and c.mpp > 35 and not c.has('CONSUME_MANA') end },
    { 'DIABOLIC_EYE',     function(c) return main(c, 'DRK') and c.engagedFor >= ENGAGE_SETTLE_SEC and c.mob:isNM() and not c.has('DIABOLIC_EYE') end },
    { 'DARK_SEAL',        function(c) return main(c, 'DRK') and c.engagedFor >= ENGAGE_SETTLE_SEC and c.mpp > 30 and not c.has('DARK_SEAL') end },
    { 'WARRIORS_CHARGE',  function(c) return main(c, 'WAR') and c.tp >= 1000 and not c.has('WARRIORS_CHARGE') end },
    { 'TOMAHAWK',         function(c) return main(c, 'WAR') and c.mob:isNM() and c.mobHpp > 25 end },
    { 'FEINT',            function(c) return main(c, 'THF') and c.engagedFor >= ENGAGE_SETTLE_SEC and not c.has('FEINT') end },
    { 'ASSASSINS_CHARGE', function(c) return main(c, 'THF') and c.tp >= 1000 and not c.has('ASSASSINS_CHARGE') end },
    { 'FORMLESS_STRIKES', function(c) return main(c, 'MNK') and c.mob:isNM() and c.engagedFor >= ENGAGE_SETTLE_SEC and not c.has('FORMLESS_STRIKES') end },
    { 'WEAPON_BASH',      function(c) return c.engagedFor >= ENGAGE_SETTLE_SEC end },
    { 'SHIELD_BASH',      function(c) return c.engagedFor >= ENGAGE_SETTLE_SEC end },
    { 'BLADE_BASH',       function(c) return main(c, 'SAM') and c.engagedFor >= ENGAGE_SETTLE_SEC end },
    { 'KONZEN_ITTAI',     function(c) return main(c, 'SAM') and c.mob:isNM() and c.tp >= 1000 and c.mobHpp > 20 end },
    { 'ANGON',            function(c) return main(c, 'DRG') and c.mob:isNM() and c.mobHpp > 25 end },
    { 'SHARPSHOT',        function(c) return c.engagedFor >= ENGAGE_SETTLE_SEC and not c.has('SHARPSHOT') end },
    { 'BARRAGE',          function(c) return c.engagedFor >= ENGAGE_SETTLE_SEC and not c.has('BARRAGE') end },
    { 'UNLIMITED_SHOT',   function(c) return main(c, 'RNG') and c.tp >= 1000 and not c.has('UNLIMITED_SHOT') end },
    { 'ELEMENTAL_SEAL',   function(c) return c.engagedFor >= ENGAGE_SETTLE_SEC and c.mpp > 30 and c.mobHpp > 50 end },
    { 'CHI_BLAST',        function(c) return c.engagedFor >= ENGAGE_SETTLE_SEC end },
    { 'SEKKANOKI',        function(c) return c.tp >= 2000 end },
    { 'NO_FOOT_RISE',     function(c) return main(c, 'DNC') and c.engagedFor >= ENGAGE_SETTLE_SEC end },
    { 'APOGEE',           function(c) return main(c, 'SMN') and c.mob:isNM() and petHpp(c) ~= nil and not c.has('APOGEE') end },
    { 'RANDOM_DEAL',      function(c) return main(c, 'COR') and c.party and c.mob:isNM() and c.engagedFor >= 20 end },
    { 'NIGHTINGALE',      function(c) return main(c, 'BRD') and c.party and c.mob:isNM() and not c.has('NIGHTINGALE') end },
    { 'TROUBADOUR',       function(c) return main(c, 'BRD') and c.party and c.mob:isNM() and not c.has('TROUBADOUR') end },
    -- (Trick Attack: lined up behind a party member first - worldbots_skillchain.lua trickAttack.)
    -- COR: a Quick Draw shot in the element the mob resists least (one it
    -- has the card for - worldbots_shop.lua keeps them stocked).
    { 'SHOT',             function(c) return c.engagedFor >= ENGAGE_SETTLE_SEC and c.mobHpp > 15 end },
    -- BLU: its next damage spell (every few seconds) carries the boost.
    { 'CONVERGENCE',      function(c) return main(c, 'BLU') and c.mob:isNM() and c.mpp > 35 and not c.has('CONVERGENCE') end },
    { 'DIFFUSION',        function(c) return main(c, 'BLU') and c.party and c.mpp > 35 and not c.has('DIFFUSION') end },
    { 'BURST_AFFINITY',   function(c) return c.engagedFor >= 3 and not c.has('BURST_AFFINITY') and c.mpp > 30 end },
    { 'CHAIN_AFFINITY',   function(c) return c.engagedFor >= 3 and not c.has('CHAIN_AFFINITY') and c.mpp > 30 end },

    -- ── Scholar ──
    { 'LIGHT_ARTS',       function(c) return wantsLight(c) and not c.has('LIGHT_ARTS') and not c.has('ADDENDUM_WHITE') end },
    { 'DARK_ARTS',        function(c) return not wantsLight(c) and not c.has('DARK_ARTS') and not c.has('ADDENDUM_BLACK') end },
    -- Sublimation: start charging while healthy; cash it in once MP runs low.
    { 'SUBLIMATION',      function(c)
        if c.has('SUBLIMATION_COMPLETE') then
            return c.mpp < 50
        end

        return not c.has('SUBLIMATION_ACTIVATED') and c.hpp > 60 and c.bot:getMaxMP() > 0
    end },
    -- Stratagems: Accession (AoE Light Arts buffs/enfeebles in party/BCNM),
    -- Celerity (fast emergency cures), Alacrity/Ebullience/Modus Veritas (Dark Arts nukes/Helix),
    -- Penury/Parsimony (MP conservation). Manifestation + Sleepga is fired in worldbots_magic.lua crowdControl.
    { 'CELERITY',         function(c) return c.has('LIGHT_ARTS') and partyDanger(c) and not c.has('CELERITY') end },
    { 'ACCESSION',        function(c) return c.has('LIGHT_ARTS') and (c.party or c.bot:getBattlefield() ~= nil) and c.mpp > 40 and not c.has('ACCESSION') end },
    { 'ALACRITY',         function(c) return c.has('DARK_ARTS') and c.mob:isNM() and c.mpp > 40 and not c.has('ALACRITY') end },
    { 'EBULLIENCE',       function(c) return c.has('DARK_ARTS') and c.mob:isNM() and c.mpp > 40 and not c.has('EBULLIENCE') end },
    { 'MODUS_VERITAS',    function(c) return c.has('DARK_ARTS') and c.mob:isNM() and c.engagedFor >= 15 and c.mobHpp > 30 end },
    { 'PENURY',           function(c) return c.has('LIGHT_ARTS') and c.mpp < 60 and not c.has('PENURY') end },
    { 'PARSIMONY',        function(c) return c.has('DARK_ARTS') and c.mpp < 60 and not c.has('PARSIMONY') end },

    -- ── Rune Fencer ──
    -- Emergency 2-hour: immune to elemental damage... it's what it has.
    { 'ELEMENTAL_SFORZO', function(c) return c.hpp < 25 and c.onMe end },
    { 'VIVACIOUS_PULSE',  function(c) return c.hpp < 55 and runeCount(c.bot) >= 1 end },
    -- Runes: keep the full set up (the wards and Pulse need them).
    { 'RUNE',             function(c) return runeCount(c.bot) < maxRunes(c.bot) end },
    -- Wards: Valiance covers the party, Vallation just itself.
    { 'VALIANCE',         function(c) return c.tanking and c.party and runeCount(c.bot) >= 1 and not c.has('VALIANCE') and not c.has('VALLATION') end },
    { 'VALLATION',        function(c) return c.tanking and runeCount(c.bot) >= 1 and not c.has('VALIANCE') and not c.has('VALLATION') end },
    { 'PFLUG',            function(c) return c.tanking and runeCount(c.bot) >= 1 and not c.has('PFLUG') end },
    { 'BATTUTA',          function(c) return c.tanking and runeCount(c.bot) >= 1 and c.onMe end },
    { 'SWORDPLAY',        function(c) return c.engagedFor >= ENGAGE_SETTLE_SEC and not c.has('SWORDPLAY') end },
    -- Lunge/Swipe spend runes: never as a party tank; solo only once a ward
    -- is up (it keeps its effect), and with the mob worth the burst.
    { 'LUNGE',            function(c) return c.role ~= 'tank' and runeCount(c.bot) >= 2 and (c.party or c.has('VALLATION')) and c.mobHpp > 20 end },
    { 'SWIPE',            function(c) return c.role ~= 'tank' and runeCount(c.bot) >= 1 and (c.party or c.has('VALLATION')) and c.mobHpp > 20 end },
}

-- Resolved on first use (enum load order): { id, name, when, rune = true? }
local RESOLVED = nil
local RUNE_IDS = nil

local function resolved()
    if RESOLVED then
        return RESOLVED
    end

    RESOLVED, RUNE_IDS = {}, {}
    for _, r in ipairs(RUNES) do
        local id = xi.jobAbility[r[1]]
        if id then
            RUNE_IDS[id] = r[1]
        end
    end

    for _, rule in ipairs(RULES) do
        local name, when = rule[1], rule[2]
        if name == 'RUNE' then
            table.insert(RESOLVED, { name = 'RUNE', when = when, rune = true })
        elseif name == 'SHOT' then
            table.insert(RESOLVED, { name = 'SHOT', when = when, shot = true })
        else
            local id = xi.jobAbility[name]
            if id then
                table.insert(RESOLVED, { id = id, name = name, when = when })
            end
        end
    end

    return RESOLVED
end

-- Ids this module owns (the old blanket policy in worldbots.lua skips them).
function abilities.handles(abilityId)
    resolved()
    if RUNE_IDS[abilityId] then
        return true
    end

    for _, r in ipairs(RESOLVED) do
        if r.id == abilityId then
            return true
        end
    end

    return false
end

-----------------------------------
-- Tally
-----------------------------------

abilities.tally   = abilities.tally or {}
abilities.printAt = abilities.printAt or 0

local function count(bot, name, now)
    local job = xi.worldbots.log and xi.worldbots.log.jobName and xi.worldbots.log.jobName(bot:getMainJob()) or tostring(bot:getMainJob())
    abilities.tally[job] = abilities.tally[job] or {}
    abilities.tally[job][name] = (abilities.tally[job][name] or 0) + 1

    if now >= abilities.printAt then
        abilities.printAt = now + TALLY_PRINT_SEC
        for j, uses in pairs(abilities.tally) do
            local parts = {}
            for n, k in pairs(uses) do
                table.insert(parts, n .. '=' .. k)
            end

            table.sort(parts)
            print(string.format('[WB abilities] %s: %s', j, table.concat(parts, ' ')))
        end
    end
end

-- For other modules' notable actions (crowd control, -na spells).
abilities.note = count

-----------------------------------
-- Entry point (combatActions, worldbots.lua)
-----------------------------------

function abilities.act(bot, charId, state, now)
    local mob = bot:getTarget()
    if mob == nil or mob:isDead() then
        return false
    end

    local ready = {}
    for _, a in ipairs(GetBotAbilities(charId)) do
        ready[a.id] = a.ready
    end

    local record = xi.worldbots.party and xi.worldbots.party.get(bot, charId, now)
    local role   = record and record.roles and record.roles[charId] or nil
    local victim = mob:getTarget()

    local ctx =
    {
        bot        = bot,
        charId     = charId,
        state      = state,
        now        = now,
        role       = role,
        party      = record ~= nil,
        tanking    = role == 'tank' or record == nil,
        engagedFor = now - (state.engagedAt or now),
        hpp        = bot:getHPP(),
        mpp        = bot:getMaxMP() > 0 and math.floor(bot:getMP() * 100 / bot:getMaxMP()) or 0,
        tp         = bot:getTP(),
        mob        = mob,
        mobHpp     = mob:getHPP(),
        onMe       = victim ~= nil and victim:getID() == charId,
        has        = function(name)
            local effect = xi.effect[name]
            return effect ~= nil and bot:hasStatusEffect(effect)
        end,
    }

    for _, rule in ipairs(resolved()) do
        local id = rule.id
        local picked = nil
        if rule.rune then
            picked = bestRune(bot, mob)
            id = picked and xi.jobAbility[picked]
        elseif rule.shot then
            picked = bestShot(bot, mob, ready)
            id = picked and xi.jobAbility[picked]
        end

        if id and ready[id] and rule.when(ctx) then
            if UseBotAbility(charId, id, 0) then
                count(bot, picked or rule.name, now)
                return true
            end
        end
    end

    return false
end

return abilities
