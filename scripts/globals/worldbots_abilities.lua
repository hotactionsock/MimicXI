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

-- A fight worth a 2-hour for offence: a notorious monster with plenty of HP
-- left, or one going badly.
local function bigFight(c)
    return (c.mob:isNM() and c.mobHpp > 40) or danger(c)
end

-- 2-hours are main-job only (a sub job's never loads, but be sure).
local function main(c, job)
    return c.bot:getMainJob() == xi.job[job]
end

local RULES =
{
    -- ── 2-hours ──
    { 'INVINCIBLE',       function(c) return main(c, 'PLD') and danger(c) end },
    { 'PERFECT_DODGE',    function(c) return main(c, 'THF') and danger(c) end },
    { 'BENEDICTION',      function(c) return main(c, 'WHM') and c.hpp < 30 end },
    { 'TRANCE',           function(c) return main(c, 'DNC') and danger(c) end },
    { 'MANAFONT',         function(c) return main(c, 'BLM') and c.mpp < 15 and (c.mobHpp > 30 or danger(c)) end },
    { 'CHAINSPELL',       function(c) return main(c, 'RDM') and danger(c) end },
    { 'TABULA_RASA',      function(c) return main(c, 'SCH') and (c.mpp < 15 or danger(c)) end },
    { 'MIGHTY_STRIKES',   function(c) return main(c, 'WAR') and bigFight(c) end },
    { 'HUNDRED_FISTS',    function(c) return main(c, 'MNK') and bigFight(c) end },
    { 'BLOOD_WEAPON',     function(c) return main(c, 'DRK') and bigFight(c) end },
    { 'MEIKYO_SHISUI',    function(c) return main(c, 'SAM') and bigFight(c) and c.tp < 1000 end },
    { 'EAGLE_EYE_SHOT',   function(c) return main(c, 'RNG') and bigFight(c) end },
    { 'SOUL_VOICE',       function(c) return main(c, 'BRD') and c.mob:isNM() and c.party end },
    { 'AZURE_LORE',       function(c) return main(c, 'BLU') and bigFight(c) end },

    -- ── Defensive / recovery ──
    { 'DIVINE_SEAL',      function(c) return c.hpp < 40 and xi.worldbots.magic.knows(c.state, 'cure') end }, -- (the next Cure doubles)
    { 'CONVERT',          function(c) return c.mpp < 25 and c.hpp > 70 end },
    { 'RAMPART',          function(c) return c.tanking and c.onMe and c.hpp < 75 end },

    -- ── Stances ──
    { 'YONIN',            function(c) return c.role == 'tank' and not c.has('YONIN') end },
    { 'INNIN',            function(c) return c.role ~= 'tank' and c.party and not c.has('INNIN') and not c.onMe end },

    -- ── Offence ──
    -- DRK: Last Resort and Souleater cost defence/HP - not when it's the one
    -- being hit and hurting, nor solo against a fresh mob.
    { 'LAST_RESORT',      function(c) return c.engagedFor >= ENGAGE_SETTLE_SEC and c.hpp > 60 and (c.party and not c.onMe or c.mobHpp < 60) end },
    { 'SOULEATER',        function(c) return c.tp >= 1000 and c.hpp > 75 and (c.party and not c.onMe or c.mobHpp < 50) end },
    { 'WEAPON_BASH',      function(c) return c.engagedFor >= ENGAGE_SETTLE_SEC end },
    { 'SHIELD_BASH',      function(c) return c.engagedFor >= ENGAGE_SETTLE_SEC end },
    { 'SHARPSHOT',        function(c) return c.engagedFor >= ENGAGE_SETTLE_SEC and not c.has('SHARPSHOT') end },
    { 'BARRAGE',          function(c) return c.engagedFor >= ENGAGE_SETTLE_SEC and not c.has('BARRAGE') end },
    { 'ELEMENTAL_SEAL',   function(c) return c.engagedFor >= ENGAGE_SETTLE_SEC and c.mpp > 30 and c.mobHpp > 50 end },
    { 'CHI_BLAST',        function(c) return c.engagedFor >= ENGAGE_SETTLE_SEC end },
    { 'SEKKANOKI',        function(c) return c.tp >= 2000 end },
    -- (Trick Attack: lined up behind a party member first - worldbots_skillchain.lua trickAttack.)
    -- COR: a Quick Draw shot in the element the mob resists least (one it
    -- has the card for - worldbots_shop.lua keeps them stocked).
    { 'SHOT',             function(c) return c.engagedFor >= ENGAGE_SETTLE_SEC and c.mobHpp > 15 end },
    -- BLU: its next damage spell (every few seconds) carries the boost.
    { 'BURST_AFFINITY',   function(c) return c.engagedFor >= 3 and not c.has('BURST_AFFINITY') and c.mpp > 30 end },
    { 'CHAIN_AFFINITY',   function(c) return c.engagedFor >= 3 and not c.has('CHAIN_AFFINITY') and c.mpp > 30 end },
    -- Super Jump sheds hate: a party DRG the mob turned on.
    { 'SUPER_JUMP',       function(c) return c.party and c.onMe and c.role ~= 'tank' end },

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
    -- Stratagems: halve the MP cost when MP gets tight.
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
