-----------------------------------
-- xi.worldbots.pets - pet jobs (Phase 0 framework + per-job branches).
--
-- Two entry points:
--   pets.upkeep(bot, charId, state, now) - between fights (and in a fight if
--       the pet is missing): get a pet out - Call Wyvern, summon an avatar,
--       call a jug pet, activate the automaton.
--   pets.act(bot, charId, state, now)    - in a fight: look after the pet and
--       command it (Spirit Link, Assault, Fight, Deploy...).
-- Both return true when they used an ability (one action per check).
--
-- Jobs:
--   DRG - the wyvern attacks with its master by itself (pets/wyvern.lua
--         listeners) and survives zoning; the bot calls it and keeps it alive.
--   SMN, BST, PUP - see their sections below.
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.pets = xi.worldbots.pets or {}

local pets = xi.worldbots.pets

local UPKEEP_EVERY_SEC = 3   -- between fights, check the pet this often
local CALL_RETRY_SEC   = 30  -- a summon that didn't take: wait before trying again

-----------------------------------
-- Helpers
-----------------------------------

local function abilityReady(charId)
    local ready = {}
    for _, a in ipairs(GetBotAbilities(charId)) do
        ready[a.id] = a.ready
    end

    return ready
end

-- Uses a job ability by name if it's ready. True if it went off.
local function use(bot, charId, ready, name, now)
    local id = xi.jobAbility[name]
    if id and ready[id] and UseBotAbility(charId, id, 0) then
        if xi.worldbots.abilities and xi.worldbots.abilities.note then
            xi.worldbots.abilities.note(bot, name, now)
        end

        return true
    end

    return false
end

-- The bot's pet, if it has a living one.
function pets.get(bot)
    local pet = bot:getPet()
    if pet == nil or pet:isDead() then
        return nil
    end

    return pet
end

local function petState(state)
    state.pet = state.pet or { callAt = 0, upkeepAt = 0 }
    return state.pet
end

-----------------------------------
-- Dragoon
-----------------------------------

local drg = {}

function drg.upkeep(bot, charId, state, now, ready)
    local ps = petState(state)
    if pets.get(bot) or now < ps.callAt then
        return false
    end

    if use(bot, charId, ready, 'CALL_WYVERN', now) then
        ps.callAt = now + CALL_RETRY_SEC
        return true
    end

    return false
end

function drg.act(bot, charId, state, now, ready)
    local wyvern = pets.get(bot)
    if wyvern == nil then
        return drg.upkeep(bot, charId, state, now, ready)
    end

    local mob = bot:getTarget()

    -- Spirit Link: share its own HP with a wyvern that's in trouble.
    if wyvern:getHPP() < 40 and bot:getHPP() > 50 and use(bot, charId, ready, 'SPIRIT_LINK', now) then
        return true
    end

    -- Deep Breathing: the next breath hits harder - with a fight on.
    if mob and mob:getHPP() > 30 and use(bot, charId, ready, 'DEEP_BREATHING', now) then
        return true
    end

    -- Spirit Surge (2-hour): absorbs the wyvern for a burst - a notorious
    -- monster with plenty left, or a fight going badly.
    if
        mob and
        ((mob:isNM() and mob:getHPP() > 40) or bot:getHPP() < 35) and
        use(bot, charId, ready, 'SPIRIT_SURGE', now)
    then
        return true
    end

    return false
end

-----------------------------------
-- Summoner
-----------------------------------
--
-- Pacts are gifted as the SMN levels (no avatar quests or fights for bots
-- yet - PACT_GIFTS). It keeps one avatar out: Titan (or Carbuncle) to tank
-- solo; in a party Garuda once Hastega is in reach, else Ifrit, else
-- Carbuncle. It stands back (worldbots_magic.lua SMN profile), sends the
-- avatar in (Assault), fires the best Rage pact it can on every recast,
-- heals with a healing Ward when someone is low, keeps its Ward buff up, and
-- releases the avatar to rest when MP runs out.

local smn = {}

local PACT_GIFTS =
{
    { spell = 'CARBUNCLE', level = 1 },
    { spell = 'TITAN',     level = 10 },  { spell = 'GARUDA',    level = 12 },
    { spell = 'IFRIT',     level = 15 },  { spell = 'LEVIATHAN', level = 18 },
    { spell = 'SHIVA',     level = 20 },  { spell = 'RAMUH',     level = 22 },
    { spell = 'FENRIR',    level = 40 },  { spell = 'DIABOLOS',  level = 50 },
}

-- By avatar: Rage pacts best first, the Astral Flow pact, heals (a Ward on a
-- party member), and the Ward buffs it keeps up ({ pact, effect it gives }).
local AVATARS =
{
    CARBUNCLE = { rage = { 'METEORITE', 'POISON_NAILS' }, flow = 'SEARING_LIGHT',
                  heal = { 'HEALING_RUBY_II', 'HEALING_RUBY' }, buff = { 'SHINING_RUBY', 'SHINING_RUBY' } },
    IFRIT     = { rage = { 'FLAMING_CRUSH', 'FIRE_IV', 'DOUBLE_PUNCH', 'BURNING_STRIKE', 'FIRE_II', 'PUNCH' }, flow = 'INFERNO',
                  buff = { 'CRIMSON_HOWL', 'WARCRY' } },
    TITAN     = { rage = { 'MOUNTAIN_BUSTER', 'STONE_IV', 'MEGALITH_THROW', 'ROCK_BUSTER', 'STONE_II', 'ROCK_THROW' }, flow = 'EARTHEN_FURY',
                  buff = { 'EARTHEN_WARD', 'STONESKIN' } },
    LEVIATHAN = { rage = { 'SPINNING_DIVE', 'WATER_IV', 'TAIL_WHIP', 'WATER_II', 'BARRACUDA_DIVE' }, flow = 'TIDAL_WAVE',
                  heal = { 'SPRING_WATER' } },
    GARUDA    = { rage = { 'PREDATOR_CLAWS', 'AERO_IV', 'AERO_II', 'CLAW' }, flow = 'AERIAL_BLAST',
                  heal = { 'WHISPERING_WIND' }, buff = { 'HASTEGA', 'HASTE' }, buff2 = { 'AERIAL_ARMOR', 'BLINK' } },
    SHIVA     = { rage = { 'RUSH', 'BLIZZARD_IV', 'DOUBLE_SLAP', 'BLIZZARD_II', 'AXE_KICK' }, flow = 'DIAMOND_DUST',
                  buff = { 'FROST_ARMOR', 'ICE_SPIKES' } },
    RAMUH     = { rage = { 'CHAOTIC_STRIKE', 'THUNDER_IV', 'THUNDERSPARK', 'THUNDER_II', 'SHOCK_STRIKE' }, flow = 'JUDGMENT_BOLT',
                  buff = { 'LIGHTNING_ARMOR', 'SHOCK_SPIKES' }, buff2 = { 'ROLLING_THUNDER', 'ENTHUNDER' } },
    FENRIR    = { rage = { 'ECLIPSE_BITE', 'CRESCENT_FANG', 'MOONLIT_CHARGE' }, flow = 'HOWLING_MOON' },
    DIABOLOS  = { rage = { 'NETHER_BLAST', 'CAMISADO' }, flow = 'RUINOUS_OMEN' },
}

local SUMMON_MPP_IDLE   = 50 -- between fights: summon with at least this much MP
local SUMMON_MPP_FIGHT  = 25 -- in a fight: still worth it at this
local RELEASE_MPP       = 12 -- perpetuation is eating the last of it: let it go
local RAGE_MPP          = 20 -- Rage pacts only above this
local HEAL_HPP          = 50
local SUMMON_SETTLE_SEC = 4  -- just cast a summon: give it a moment

-- Gifts its pacts as it levels (once each) - from gear.plan.
function pets.giftPacts(bot)
    if bot:getMainJob() ~= xi.job.SMN then
        return
    end

    local level = bot:getMainLvl()
    for _, gift in ipairs(PACT_GIFTS) do
        local id = xi.magic.spell[gift.spell]
        if id and level >= gift.level and not bot:hasSpell(id) then
            bot:addSpell(id, { silentLog = true })
            if xi.worldbots.log and xi.worldbots.log.event then
                local pretty = gift.spell:sub(1, 1) .. gift.spell:sub(2):lower()
                xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'magic', 'pact',
                    string.format('%s formed a pact with %s', bot:getName(), pretty), { spell_id = id })
            end
        end
    end
end

local function mpp(bot)
    return bot:getMaxMP() > 0 and math.floor(bot:getMP() * 100 / bot:getMaxMP()) or 0
end

local function avatarName(pet)
    if pet == nil then
        return nil
    end

    local id = pet:getPetID()
    for name, petId in pairs(xi.petId) do
        if petId == id and AVATARS[name] then
            return name
        end
    end

    return nil
end

local function knows(bot, name)
    local id = xi.magic.spell[name]
    return id ~= nil and bot:hasSpell(id)
end

-- The avatar it wants out right now.
local function wanted(bot, now)
    local record = xi.worldbots.party and xi.worldbots.party.get(bot, bot:getID(), now)
    if record then
        if bot:getMainLvl() >= 48 and knows(bot, 'GARUDA') then
            return 'GARUDA'
        end

        if knows(bot, 'IFRIT') then
            return 'IFRIT'
        end
    elseif knows(bot, 'TITAN') then
        return 'TITAN'
    end

    return 'CARBUNCLE'
end

local function summon(bot, charId, state, now, name)
    local ps = petState(state)
    if now < ps.callAt or IsBotCasting(charId) then
        return false
    end

    local id = xi.magic.spell[name]
    if id == nil or not bot:hasSpell(id) then
        return false
    end

    if CastBotSpell(charId, id, 0) == 0 then -- CAST_OK
        ps.callAt = now + SUMMON_SETTLE_SEC
        if xi.worldbots.abilities and xi.worldbots.abilities.note then
            xi.worldbots.abilities.note(bot, 'SUMMON_' .. name, now)
        end

        return true
    end

    ps.callAt = now + CALL_RETRY_SEC
    return false
end

local function keepBuffs(bot, charId, ready, now, def)
    for _, b in ipairs({ def.buff or false, def.buff2 or false }) do
        if b and xi.effect[b[2]] and not bot:hasStatusEffect(xi.effect[b[2]]) and use(bot, charId, ready, b[1], now) then
            return true
        end
    end

    return false
end

function smn.upkeep(bot, charId, state, now, ready)
    local pet  = pets.get(bot)
    local mine = avatarName(pet)
    local want = wanted(bot, now)

    -- Resting for MP: let the avatar go (it drains MP every tick).
    if pet and mpp(bot) < RELEASE_MPP then
        return use(bot, charId, ready, 'RELEASE', now)
    end

    -- The wrong avatar for what it's doing now: swap between fights.
    if pet and mine ~= want and knows(bot, want) and mpp(bot) >= SUMMON_MPP_IDLE then
        return use(bot, charId, ready, 'RELEASE', now)
    end

    if pet == nil then
        return mpp(bot) >= SUMMON_MPP_IDLE and summon(bot, charId, state, now, want)
    end

    local def = mine and AVATARS[mine]
    return def ~= nil and keepBuffs(bot, charId, ready, now, def)
end

-- The party member (or itself) most in need of a heal, below HEAL_HPP.
local function neediest(bot, charId)
    local best, bestHpp = nil, HEAL_HPP
    if bot:getHPP() < bestHpp then
        best, bestHpp = bot, bot:getHPP()
    end

    for _, m in ipairs(GetBotParty(charId) or {}) do
        local e = m.charId and GetPlayerByID(m.charId)
        if e and not e:isDead() and e:getHPP() < bestHpp then
            best, bestHpp = e, e:getHPP()
        end
    end

    return best
end

function smn.act(bot, charId, state, now, ready)
    local pet = pets.get(bot)
    local mob = bot:getTarget()
    if mob == nil then
        return false
    end

    if pet == nil then
        return mpp(bot) >= SUMMON_MPP_FIGHT and summon(bot, charId, state, now, wanted(bot, now))
    end

    if mpp(bot) < RELEASE_MPP then
        return use(bot, charId, ready, 'RELEASE', now)
    end

    local def = AVATARS[avatarName(pet) or '']
    if def == nil then
        return false
    end

    -- Astral Flow (2-hour), then the avatar's big pact.
    if ((mob:isNM() and mob:getHPP() > 40) or bot:getHPP() < 35) and use(bot, charId, ready, 'ASTRAL_FLOW', now) then
        return true
    end

    if bot:hasStatusEffect(xi.effect.ASTRAL_FLOW) and def.flow and use(bot, charId, ready, def.flow, now) then
        return true
    end

    -- Heal whoever is low (a healing Ward).
    local hurt = def.heal and neediest(bot, charId)
    if hurt then
        for _, name in ipairs(def.heal) do
            local id = xi.jobAbility[name]
            if id and ready[id] and UseBotAbility(charId, id, hurt:getID()) then
                xi.worldbots.abilities.note(bot, name, now)
                return true
            end
        end
    end

    -- Send the avatar in.
    local petTarget = pet:getTarget()
    if (petTarget == nil or petTarget:getID() ~= mob:getID()) and use(bot, charId, ready, 'ASSAULT', now) then
        return true
    end

    -- The best Rage pact it has (one shared recast).
    if mpp(bot) > RAGE_MPP then
        for _, name in ipairs(def.rage) do
            if use(bot, charId, ready, name, now) then
                return true
            end
        end
    end

    return keepBuffs(bot, charId, ready, now, def) or use(bot, charId, ready, 'AVATARS_FAVOR', now)
end

-----------------------------------
-- Beastmaster
-----------------------------------
--
-- Jug pets first: from 23 it keeps JUG_KEEP of the best jugs for its level
-- (bought at the Auction House - worldbots_ah.lua ah.buyJugs), equips one in
-- the ammo slot and uses Call Beast. Below 23, or with no jug at all, it
-- Charms the mob it's fighting when the odds are good - never while it has a
-- jug (it waits out Call Beast's recast instead). In a fight: Fight to send the pet
-- in, Sic for its TP move, Snarl when the mob turns on the BST, Heel to save
-- a pet that's nearly dead, Familiar (2-hour) for a big fight.

local bst = {}

-- Jugs by level (item id, level), from item_weapon (skill 0, subskill = pet).
-- Ones the AH prices absurdly are skipped by the price cap anyway.
local JUGS =
{
    { 17864, 23 }, { 17860, 23 }, { 17876, 23 }, { 17877, 23 }, { 17882, 23 },
    { 17868, 28 }, { 17870, 28 }, { 17885, 28 },
    { 17862, 33 }, { 17866, 33 }, { 17880, 33 }, { 17887, 33 },
    { 17872, 38 }, { 17891, 38 },
    { 17861, 43 }, { 17865, 43 }, { 17889, 43 },
    { 17869, 51 }, { 17871, 51 },
    { 17863, 53 }, { 17867, 53 }, { 17886, 53 },
    { 17888, 58 },
    { 17873, 63 }, { 17890, 63 }, { 17892, 63 },
    { 17884, 75 },
}

local JUG_KEEP         = 6   -- (2 ran out: Call Beast uses one, and a pet's gone at every zone line - Charm 11146 to Call Beast 321, 2026-11-27)
local JUG_LOW          = 2   -- below this it goes to the AH for more
local JUG_PRICE_MAX    = 60000
local CHARM_MIN_CHANCE = 60   -- % (getCharmChance) before it tries Charm
local CHARM_RETRY_SEC  = 30
local HEEL_PET_HPP     = 20
local HEEL_HOLD_SEC    = 20   -- after Heel, don't send it straight back in

local function bstLevel(bot)
    return bot:getMainJob() == xi.job.BST and bot:getMainLvl() or 0
end

-- Jugs it can use now, best (highest level) first.
local function usableJugs(level)
    local list = {}
    for _, j in ipairs(JUGS) do
        if j[2] <= level then
            table.insert(list, j)
        end
    end

    table.sort(list, function(a, b) return a[2] > b[2] end)
    return list
end

-- The best jug it carries (item id), if any.
local function jugInBag(bot)
    for _, j in ipairs(usableJugs(bstLevel(bot))) do
        if bot:getItemCount(j[1]) > 0 then
            return j[1]
        end
    end

    return nil
end

-- Jugs worth buying now: the best level band it can use, and how many.
function pets.jugWishes(bot)
    local level = bstLevel(bot)
    if level < 23 then
        return {}, 0
    end

    local have = 0
    for _, j in ipairs(usableJugs(level)) do
        have = have + bot:getItemCount(j[1])
    end

    return usableJugs(level), math.max(0, JUG_KEEP - have), JUG_PRICE_MAX
end

-- A BST that could call a jug pet but has none to call.
function pets.needsJug(bot)
    if bstLevel(bot) < 23 then
        return false
    end
    local have = 0
    for _, j in ipairs(usableJugs(bstLevel(bot))) do
        have = have + bot:getItemCount(j[1])
    end
    return have < JUG_LOW
end

-- Containers gear can be equipped from: the bag and the wardrobes. (Jugs end
-- up in a wardrobe with the rest of its gear - all 202 the bots carried were
-- there, and equipItem(jug, 0, ...) only looks in the bag: no jug was ever
-- equipped, so Call Beast never had one and no BST ever had a jug pet.)
local EQUIP_FROM = { 0, 8, 10, 11, 12, 13, 14, 15, 16 } -- inventory, wardrobes 1-8

local function equipJug(bot, jug)
    for _, container in ipairs(EQUIP_FROM) do
        if bot:getEquipID(xi.slot.AMMO) == jug then
            return true
        end
        bot:equipItem(jug, container, xi.slot.AMMO)
    end

    return bot:getEquipID(xi.slot.AMMO) == jug
end

-- !worldbot cast <charid> jug: why a BST does or doesn't call a jug pet.
function pets.debugJug(bot, charId)
    local jug = jugInBag(bot)
    local ready = {}
    for _, a in ipairs(GetBotAbilities(charId) or {}) do
        ready[a.id] = a.ready
    end
    local equipped = jug and equipJug(bot, jug)
    return string.format('BST lv %d, jug %s (count %d), Call Beast id %s ready %s, equipped now %s (ammo %d), pet %s',
        bstLevel(bot), tostring(jug), jug and bot:getItemCount(jug) or 0, tostring(xi.jobAbility.CALL_BEAST),
        tostring(ready[xi.jobAbility.CALL_BEAST]), tostring(equipped), bot:getEquipID(xi.slot.AMMO), tostring(pets.get(bot) ~= nil))
end

local function callBeast(bot, charId, state, now, ready)
    local jug = jugInBag(bot)
    local id  = xi.jobAbility.CALL_BEAST
    if jug == nil or id == nil or not ready[id] then
        return false
    end

    local ps = petState(state)
    if now < ps.callAt then
        return false
    end

    ps.callAt = now + CALL_RETRY_SEC
    if not equipJug(bot, jug) then
        return false
    end

    return use(bot, charId, ready, 'CALL_BEAST', now)
end

function bst.upkeep(bot, charId, state, now, ready)
    if pets.get(bot) then
        return false
    end

    return callBeast(bot, charId, state, now, ready)
end

function bst.act(bot, charId, state, now, ready)
    local mob = bot:getTarget()
    if mob == nil then
        return false
    end

    local ps  = petState(state)
    local pet = pets.get(bot)

    if pet == nil then
        if callBeast(bot, charId, state, now, ready) then
            return true
        end

        -- Charm the mob in front of it when the odds are good (not an NM) -
        -- only without a jug to call: jug pets are its damage, Charm the
        -- fallback (2026-11-27). With one, it fights on while Call Beast
        -- comes back (a 5-minute recast).
        if
            jugInBag(bot) == nil and
            not mob:isNM() and
            now >= (ps.charmAt or 0) and
            xi.job_utils.beastmaster.getCharmChance(bot, mob, true) >= CHARM_MIN_CHANCE
        then
            ps.charmAt = now + CHARM_RETRY_SEC
            return use(bot, charId, ready, 'CHARM', now)
        end

        return false
    end

    -- Familiar (2-hour): a notorious monster, or a fight going badly.
    if ((mob:isNM() and mob:getHPP() > 40) or bot:getHPP() < 35) and use(bot, charId, ready, 'FAMILIAR', now) then
        return true
    end

    -- A pet about to die: call it back for a while.
    if pet:getHPP() < HEEL_PET_HPP and use(bot, charId, ready, 'HEEL', now) then
        ps.heelUntil = now + HEEL_HOLD_SEC
        return true
    end

    -- The mob is on the BST: hand its attention to the pet.
    local victim = mob:getTarget()
    if victim and victim:getID() == charId then
        local snarl = xi.jobAbility.SNARL
        if snarl and ready[snarl] and UseBotAbility(charId, snarl, pet:getID()) then
            xi.worldbots.abilities.note(bot, 'SNARL', now)
            return true
        end
    end

    -- Send it in.
    local petTarget = pet:getTarget()
    if
        now >= (ps.heelUntil or 0) and
        (petTarget == nil or petTarget:getID() ~= mob:getID()) and
        use(bot, charId, ready, 'FIGHT', now)
    then
        return true
    end

    -- Its TP move.
    if pet:getTP() >= 1000 then
        local sic = xi.jobAbility.SIC
        if sic and ready[sic] and UseBotAbility(charId, sic, pet:getID()) then
            xi.worldbots.abilities.note(bot, 'SIC', now)
            return true
        end
    end

    return false
end

-----------------------------------
-- Puppetmaster
-----------------------------------
--
-- First pass: the automaton as it comes (Harlequin head and frame, no
-- attachments yet). An Animator is gifted when the PUP starts out (the
-- Turbo Animator at 40) and kept in the ranged slot (botinventory.cpp
-- equipRanged leaves it). Between fights: Activate. In a fight: Deploy,
-- keep up to MANEUVERS_MAX maneuvers (never on top of Overload), Role
-- Reversal to save a dying automaton, Overdrive (2-hour) for a big fight.

local pup = {}

local ANIMATORS      = { { 17858, 40 }, { 17859, 1 } } -- Turbo Animator, Animator: best first
local ALL_MANEUVERS  = { 'FIRE_MANEUVER', 'ICE_MANEUVER', 'WIND_MANEUVER', 'EARTH_MANEUVER', 'THUNDER_MANEUVER',
                         'WATER_MANEUVER', 'LIGHT_MANEUVER', 'DARK_MANEUVER' }
local MANEUVERS_MAX  = 2
local ANIMATOR_VAR   = '[WB]Animator' -- bit per animator gifted

-- Gifts the Animator(s) it needs and puts the best one on (from gear.plan).
-- Named pets: a wyvern or automaton without a name showed in the chat log
-- as "someone". A player picks one from the game's list when the job is
-- unlocked (The Holy Crest, No Strings Attached); a bot gets one at random
-- from the same list (pet_name: wyverns 1-117, automatons 118-295), once -
-- it's stored on the character (char_pet) like a player's.
local PET_NAMED_VAR = '[WB]PetNamed' -- bit 1: wyvern named, bit 2: automaton named
local PET_NAMES =
{
    { job = xi.job.DRG, petType = xi.petType.WYVERN,    flag = 1, first = 1,   last = 117 },
    { job = xi.job.PUP, petType = xi.petType.AUTOMATON, flag = 2, first = 118, last = 295 },
}

function pets.namePets(bot)
    local named = bot:getCharVar(PET_NAMED_VAR)
    for _, p in ipairs(PET_NAMES) do
        if bot:getMainJob() == p.job and named % (p.flag * 2) < p.flag then
            bot:setPetName(p.petType, math.random(p.first, p.last))
            named = named + p.flag
            bot:setCharVar(PET_NAMED_VAR, named)
        end
    end
end

function pets.giftAnimator(bot)
    if bot:getMainJob() ~= xi.job.PUP then
        return
    end

    local level = bot:getMainLvl()
    local given = bot:getCharVar(ANIMATOR_VAR)
    for i, a in ipairs(ANIMATORS) do
        local bit = 2 ^ (i - 1)
        if level >= a[2] and given % (bit * 2) < bit and bot:getItemCount(a[1]) == 0 then
            if bot:addItem(a[1]) then
                bot:setCharVar(ANIMATOR_VAR, given + bit)
                given = given + bit
                if xi.worldbots.log and xi.worldbots.log.event then
                    local item = GetItemByID(a[1])
                    xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'item', 'job_gift',
                        string.format('%s received %s', bot:getName(), item and item:getName():gsub('_', ' ') or 'an animator'),
                        { item_id = a[1] })
                end
            end
        end
    end

    for _, a in ipairs(ANIMATORS) do
        if level >= a[2] and bot:getItemCount(a[1]) > 0 then
            if bot:getEquipID(xi.slot.RANGED) ~= a[1] then
                bot:equipItem(a[1], 0, xi.slot.RANGED)
            end

            return
        end
    end
end

local function maneuversUp(bot)
    local n = 0
    for _, name in ipairs(ALL_MANEUVERS) do
        n = n + bot:countEffect(xi.effect[name])
    end

    return n
end

function pup.upkeep(bot, charId, state, now, ready)
    if pets.get(bot) then
        return false
    end

    local ps = petState(state)
    if now < ps.callAt then
        return false
    end

    if use(bot, charId, ready, 'ACTIVATE', now) then
        ps.callAt = now + CALL_RETRY_SEC
        return true
    end

    return false
end

function pup.act(bot, charId, state, now, ready)
    local mob = bot:getTarget()
    if mob == nil then
        return false
    end

    -- In a party: note what it needs from the automaton, for the next refit.
    local ps = petState(state)
    if now >= (ps.roleNoteAt or 0) then
        ps.roleNoteAt = now + 60
        pets.notePartyRole(bot, charId, now)
    end

    local pet = pets.get(bot)
    if pet == nil then
        return pup.upkeep(bot, charId, state, now, ready)
    end

    -- Overdrive (2-hour): a notorious monster, or a fight going badly.
    if ((mob:isNM() and mob:getHPP() > 40) or bot:getHPP() < 35) and use(bot, charId, ready, 'OVERDRIVE', now) then
        return true
    end

    -- Role Reversal: swap HP with a dying automaton while it's healthy itself.
    if pet:getHPP() < 30 and bot:getHPP() > 60 and use(bot, charId, ready, 'ROLE_REVERSAL', now) then
        return true
    end

    -- Send it in.
    local petTarget = pet:getTarget()
    if (petTarget == nil or petTarget:getID() ~= mob:getID()) and use(bot, charId, ready, 'DEPLOY', now) then
        return true
    end

    -- Maneuvers: a couple up (its sponsor's, if chosen), never once it has overloaded.
    if not bot:hasStatusEffect(xi.effect.OVERLOAD) and maneuversUp(bot) < pets.maneuversWanted(bot) then
        local list = pets.roleManeuvers and pets.roleManeuvers(bot) or {}
        for _, name in ipairs(list) do
            if bot:countEffect(xi.effect[name]) == 0 and use(bot, charId, ready, name, now) then
                return true
            end
        end
    end

    return false
end

-----------------------------------
-- Puppetmaster: the workshop (Shamarhaan, Bastok Markets)
-----------------------------------
--
-- Bots can't get attachments the players' way, so Shamarhaan stands in for a
-- copy of Yoyoroon's shop (Nashmau) - same attachments, same prices
-- (worldbots_automaton_parts.lua, generated) - and swaps heads and frames
-- (WORKSHOP_PART_PRICE each, once). A PUP goes there (a 'workshop' goal,
-- worldbots.lua) when the automaton it wants differs from the one it has, or
-- every WORKSHOP_LEVELS levels for the next tier of attachments, and fits it
-- out for a role:
--   tank   - Valoredge head and frame; Strobe, armour, Shock Absorber...
--   melee  - Valoredge; Tension Spring, Accelerator, Stabilizer...
--   ranged - Sharpshot; Scope, Speedloader, Drum Magazine...
--   healer - Soulsoother head (Stormwaker below 40), Stormwaker frame; Mana Booster, Mana Tank...
--   nuker  - Spiritreaver head (Stormwaker below 40), Stormwaker frame; Loudspeaker, Amplifier...
-- The role: whatever its last party needed (pup.notePartyRole), else tank -
-- solo, the automaton holds the mob while the PUP fights.

local WORKSHOP =
{
    zoneId = 235, x = -283.6, y = -12.0, z = -83.2, -- in front of Shamarhaan (-285.4, -12.0, -84.7)
}

local WORKSHOP_PART_PRICE = 5000
local WORKSHOP_LEVELS     = 5
local WORKSHOP_RETRY_SEC  = 2 * 60 * 60
local WORKSHOP_MIN_LEVEL  = 10
local WORKSHOP_MIN_GIL    = 3000
local ROLE_VAR            = '[WB]AutoRole'   -- role its last party wanted (index into ROLES)
local FIT_VAR             = '[WB]AutoFit'    -- role * 100 + level at the last fitting

local ROLES = { 'tank', 'melee', 'ranged', 'healer', 'nuker' }
local ROLE_INDEX = { tank = 1, melee = 2, ranged = 3, healer = 4, nuker = 5 }

-- Its sponsor's automaton (the website's Automaton controls; 0 = its own
-- choice): role, head (enum 1-6), frame (enum 0x20-0x23), up to 12
-- attachments (item ids, in fitting order) and up to 3 maneuvers (1-8, in
-- ALL_MANEUVERS order). SPON_SIG changes with every save: a fitting older
-- than it (FIT_SIG_VAR) sends it back to Shamarhaan.
local SPON = { role = '[WB]SAutoRole', head = '[WB]SAutoHead', frame = '[WB]SAutoFrame', att = '[WB]SAutoAtt', man = '[WB]SAutoMan' }
local SPON_SIG    = '[WB]SAutoSig'
local FIT_SIG_VAR = '[WB]AutoFitSig'

local function sponsorAttachments(bot)
    local parts = xi.worldbots.automatonParts
    local byId  = {}
    for name, a in pairs(parts and parts.attachments or {}) do
        byId[a.id] = name
    end
    local list = {}
    for n = 1, 12 do
        local name = byId[bot:getCharVar(SPON.att .. n)]
        if name then
            table.insert(list, name)
        end
    end
    return list
end

local function sponsorManeuvers(bot)
    local list = {}
    for n = 1, 3 do
        local name = ALL_MANEUVERS[bot:getCharVar(SPON.man .. n)]
        if name then
            table.insert(list, name)
        end
    end
    return list
end

-- Head / frame (enum values) per role, and the level the better head needs.
local BODIES =
{
    tank   = { head = 2, frame = 0x21 },
    melee  = { head = 2, frame = 0x21 },
    ranged = { head = 3, frame = 0x22 },
    healer = { head = 5, frame = 0x23, early = 4, headLevel = 40 },
    nuker  = { head = 6, frame = 0x23, early = 4, headLevel = 40 },
}

-- Attachments by role, best first (names as in worldbots_automaton_parts.lua).
-- From bg-wiki's Automaton page: what each does, and the maneuver that feeds it.
--   tank   - Strobe (enmity, Provoke: Fire), Armor Plate (physical damage taken),
--            Shock Absorber (Stoneskin: Earth), Flashbulb (Flash: Light),
--            Barrier Module / Hammermill (shield, Shield Bash: Earth), Equalizer,
--            Analyzer (special attacks), Auto-Repair Kit (HP, Regen: Light)
--   melee  - Tension Spring (attack), Stabilizer (accuracy), Inhibitor (Store TP),
--            Speedloader (skillchain bonus), Attuner / Target Marker (vs tough foes)
--   ranged - Scope (ranged accuracy), Drum Magazine (ranged speed), Repeater
--            (double shot), Barrage Turbine, Heat Seeker (gradual accuracy)
--   healer - Damage Gauge (cures sooner), Vivi-Valve (cure potency), Mana Booster
--            (cast time), Mana Tank (MP, Refresh: Dark), Mana Conserver / Power
--            Cooler (MP), Stealth Screen (less enmity), Mana Jammer (magic defence)
--   nuker  - Loudspeaker (magic attack), Amplifier (magic bursts), Mana Booster,
--            Power Cooler, Mana Tank, Mana Channeler, Arcanic Cell
-- Every kit ends with Heatsink (fewer overloads) and the HP of a Repair Kit.
local KITS =
{
    tank   = { 'STROBE_II', 'STROBE', 'ARMOR_PLATE_III', 'ARMOR_PLATE_II', 'ARMOR_PLATE', 'SHOCK_ABSORBER', 'FLASHBULB',
               'BARRIER_MODULE_II', 'BARRIER_MODULE', 'AUTO_REPAIR_KIT_II', 'AUTO_REPAIR_KIT', 'EQUALIZER', 'ANALYZER',
               'HAMMERMILL', 'HEATSINK', 'STABILIZER_II', 'STABILIZER', 'TENSION_SPRING_II', 'TENSION_SPRING' },
    melee  = { 'TENSION_SPRING_III', 'TENSION_SPRING_II', 'TENSION_SPRING', 'STABILIZER_III', 'STABILIZER_II', 'STABILIZER',
               'INHIBITOR_II', 'INHIBITOR', 'SPEEDLOADER_II', 'SPEEDLOADER', 'ATTUNER', 'TARGET_MARKER', 'ANALYZER',
               'HEATSINK', 'AUTO_REPAIR_KIT_II', 'AUTO_REPAIR_KIT', 'ARMOR_PLATE_II', 'ARMOR_PLATE' },
    ranged = { 'SCOPE_II', 'SCOPE', 'DRUM_MAGAZINE', 'REPEATER', 'BARRAGE_TURBINE', 'TENSION_SPRING_III', 'TENSION_SPRING_II',
               'TENSION_SPRING', 'HEAT_SEEKER', 'STABILIZER_II', 'STABILIZER', 'SPEEDLOADER_II', 'SPEEDLOADER', 'HEATSINK',
               'AUTO_REPAIR_KIT_II', 'AUTO_REPAIR_KIT', 'ARMOR_PLATE' },
    healer = { 'DAMAGE_GAUGE', 'VIVI_VALVE', 'MANA_BOOSTER', 'MANA_TANK_II', 'MANA_TANK', 'MANA_CONSERVER', 'POWER_COOLER',
               'STEALTH_SCREEN_II', 'STEALTH_SCREEN', 'HEATSINK', 'AUTO_REPAIR_KIT_II', 'AUTO_REPAIR_KIT', 'MANA_JAMMER' },
    nuker  = { 'LOUDSPEAKER_III', 'LOUDSPEAKER_II', 'LOUDSPEAKER', 'AMPLIFIER', 'MANA_BOOSTER', 'POWER_COOLER', 'MANA_TANK_II',
               'MANA_TANK', 'MANA_CONSERVER', 'MANA_CHANNELER', 'ARCANIC_CELL', 'STEALTH_SCREEN', 'HEATSINK', 'AUTO_REPAIR_KIT' },
}

-- The maneuvers each role keeps up (first MANEUVERS_MAX that differ), from
-- the same page: Fire feeds Strobe, Earth Stoneskin/Shield Bash, Light the
-- Repair Kit's Regen and cures, Dark Mana Tank's Refresh, Ice the nukes,
-- Wind the ranged attachments, Thunder accuracy.
local ROLE_MANEUVERS =
{
    tank      = { 'FIRE_MANEUVER', 'EARTH_MANEUVER', 'LIGHT_MANEUVER' },
    melee     = { 'FIRE_MANEUVER', 'THUNDER_MANEUVER', 'WIND_MANEUVER' },
    ranged    = { 'WIND_MANEUVER', 'FIRE_MANEUVER', 'THUNDER_MANEUVER' },
    healer    = { 'LIGHT_MANEUVER', 'DARK_MANEUVER', 'WATER_MANEUVER' },
    nuker     = { 'ICE_MANEUVER', 'DARK_MANEUVER', 'LIGHT_MANEUVER' },
    harlequin = { 'FIRE_MANEUVER', 'LIGHT_MANEUVER', 'WIND_MANEUVER' }, -- not fitted out yet
}

function pets.roleManeuvers(bot)
    local mine = sponsorManeuvers(bot)
    if #mine > 0 then
        return mine -- its sponsor's, in order
    end
    return ROLE_MANEUVERS[pets.fittedRole(bot)] or ROLE_MANEUVERS.harlequin
end

-- How many maneuvers it keeps up: its sponsor's count (up to 3), else MANEUVERS_MAX.
function pets.maneuversWanted(bot)
    local n = #sponsorManeuvers(bot)
    return n > 0 and math.min(3, n) or MANEUVERS_MAX
end

-- The role it was last fitted for (FIT_VAR), or harlequin.
function pets.fittedRole(bot)
    return ROLES[math.floor(bot:getCharVar(FIT_VAR) / 100)] or 'harlequin'
end

-- Level a price tier of attachment needs (dearer = later).
local function tierLevel(price)
    if price <= 4940 then return 1 elseif price <= 9925 then return 15 elseif price <= 19890 then return 25
    elseif price <= 29640 then return 35 elseif price <= 41496 then return 45 elseif price <= 65208 then return 55
    elseif price <= 82992 then return 65 end
    return 70
end

local function pupLevel(bot)
    return bot:getMainJob() == xi.job.PUP and bot:getMainLvl() or 0
end

-- The role it wants for its automaton.
local function wantedRole(bot)
    local chosen = ROLES[bot:getCharVar(SPON.role)]
    if chosen then
        return chosen -- its sponsor's
    end
    if pupLevel(bot) < WORKSHOP_MIN_LEVEL then
        return 'tank'
    end

    return ROLES[bot:getCharVar(ROLE_VAR)] or 'tank'
end

-- Fitted for a role now, wherever it stands (an endgame test brings its team
-- straight to the NM: no trip to Shamarhaan). False if it isn't a Puppetmaster.
function pets.refitFor(bot, charId, state, now, role)
    if bot:getMainJob() ~= xi.job.PUP or ROLE_INDEX[role] == nil then
        return false
    end

    bot:setCharVar(ROLE_VAR, ROLE_INDEX[role])
    pets.workshop(bot, charId, state, now)
    return true
end

-- In a party: remember what the party needs from the automaton (from pup.act).
function pets.notePartyRole(bot, charId, now)
    local record = xi.worldbots.party and xi.worldbots.party.get(bot, charId, now)
    if record == nil or record.roles == nil then
        return
    end

    local has = {}
    for id, role in pairs(record.roles) do
        if id ~= charId then
            has[role] = true
        end
    end

    local want = 'ranged'
    if not has.tank then
        want = 'tank'
    elseif not has.healer and pupLevel(bot) >= 40 then
        want = 'healer'
    end

    if bot:getCharVar(ROLE_VAR) ~= ROLE_INDEX[want] then
        bot:setCharVar(ROLE_VAR, ROLE_INDEX[want])
    end
end

-- Should it go and see Shamarhaan? (worldbots.lua pickGoal, not in a party)
function pets.wantsWorkshop(bot, charId, state, now)
    local level = pupLevel(bot)
    if level < WORKSHOP_MIN_LEVEL or bot:getGil() < WORKSHOP_MIN_GIL or now < (state.workshopAt or 0) then
        return false
    end

    local fit       = bot:getCharVar(FIT_VAR)
    local fitRole   = ROLES[math.floor(fit / 100)]
    local fitLevel  = fit % 100
    return fitRole ~= wantedRole(bot) or level >= fitLevel + WORKSHOP_LEVELS or
           bot:getCharVar(SPON_SIG) ~= bot:getCharVar(FIT_SIG_VAR) -- (its sponsor changed it)
end

-- So far behind that it's worth leaving a party for (worldbots_party.lua):
-- never fitted at all, or OVERDUE_LEVELS past its last fitting.
local OVERDUE_LEVELS = 10

function pets.overdueRefit(bot, charId, state, now)
    if not pets.wantsWorkshop(bot, charId, state, now) then
        return false
    end

    local fit = bot:getCharVar(FIT_VAR)
    return fit == 0 or pupLevel(bot) >= fit % 100 + OVERDUE_LEVELS
end

function pets.workshopSpot()
    return WORKSHOP
end

local function addElements(into, el, sign)
    for i = 1, 8 do
        into[i] = into[i] + sign * (el[i] or 0)
    end
end

-- At Shamarhaan: set the body, buy what the kit lacks, fit what fits.
function pets.workshop(bot, charId, state, now)
    state.workshopAt = now + WORKSHOP_RETRY_SEC

    local parts = xi.worldbots.automatonParts
    if parts == nil or bot:getMainJob() ~= xi.job.PUP then
        return
    end

    local level = pupLevel(bot)
    local role  = wantedRole(bot)
    local body  = BODIES[role]
    local head  = (body.headLevel and level < body.headLevel) and body.early or body.head
    local frame = body.frame
    local spent = 0
    -- Its sponsor's head, frame and attachments, where chosen.
    if bot:getCharVar(SPON.head) > 0 then
        head = bot:getCharVar(SPON.head)
    end
    if bot:getCharVar(SPON.frame) > 0 then
        frame = bot:getCharVar(SPON.frame)
    end
    local chosenKit = sponsorAttachments(bot)
    local kit       = #chosenKit > 0 and chosenKit or KITS[role]

    -- The automaton has to be put away to be refitted.
    if bot:getPet() then
        bot:despawnPet()
    end

    -- Head and frame: unlocked once (for a fee), then put on.
    for _, part in ipairs({ { 8192 + head, 'head' }, { 8192 + frame, 'frame' } }) do
        local id = part[1]
        if id ~= 8193 and id ~= 8224 and not bot:hasAttachment(id) and bot:getGil() >= WORKSHOP_PART_PRICE then
            if bot:unlockAttachment(id) then
                bot:delGil(WORKSHOP_PART_PRICE)
                spent = spent + WORKSHOP_PART_PRICE
            end
        end
    end

    if bot:hasAttachment(8192 + head) or head == 1 then
        bot:setAutomatonHead(head)
    end

    if bot:hasAttachment(8192 + frame) or frame == 0x20 then
        bot:setAutomatonFrame(frame)
    end

    -- Attachments for the role it can use at this level, best first.
    local budget = math.max(0, xi.worldbots.shop and xi.worldbots.shop.budget(bot) or 0)
    for _, name in ipairs(kit) do
        local a = parts.attachments[name]
        -- (Its sponsor's picks at any level; its own kit a tier at a time.)
        if a and (#chosenKit > 0 or level >= tierLevel(a.price)) and not bot:hasAttachment(a.id) and a.price <= budget - spent then
            if bot:unlockAttachment(a.id) then
                bot:delGil(a.price)
                spent = spent + a.price
            end
        end
    end

    -- Fit: clear the slots, then everything owned from the kit that fits the
    -- head and frame's elemental capacity.
    local capacity = { 0, 0, 0, 0, 0, 0, 0, 0 }
    local h = parts.heads[8192 + bot:getAutomatonHead()]
    local f = parts.frames[8192 + bot:getAutomatonFrame()]
    addElements(capacity, h and h.elements or {}, 1)
    addElements(capacity, f and f.elements or {}, 1)

    for slot = 0, 11 do
        bot:setAttachment(0, slot)
    end

    -- Two passes: first the best tier it owns of each line (Armor Plate III
    -- over II over I) so every effect gets in, then lower tiers if room is left.
    local slot, fitted, used = 0, {}, {}
    local function family(name)
        return (name:gsub('_I+$', ''))
    end

    local function tryFit(name)
        local a = parts.attachments[name]
        if slot >= 12 or a == nil or used[name] or not bot:hasAttachment(a.id) then
            return false
        end

        for i = 1, 8 do
            if a.elements[i] > capacity[i] then
                return false
            end
        end

        bot:setAttachment(a.id, slot)
        addElements(capacity, a.elements, -1)
        slot       = slot + 1
        used[name] = true
        table.insert(fitted, name)
        return true
    end

    local lines = {}
    for _, name in ipairs(kit) do
        local a = parts.attachments[name]
        if not lines[family(name)] and a and bot:hasAttachment(a.id) then
            lines[family(name)] = true
            tryFit(name)
        end
    end

    for _, name in ipairs(kit) do
        tryFit(name)
    end

    bot:setCharVar(FIT_VAR, ROLE_INDEX[role] * 100 + level)
    bot:setCharVar(FIT_SIG_VAR, bot:getCharVar(SPON_SIG))

    if xi.worldbots.log and xi.worldbots.log.event then
        local headName  = h and h.name:gsub('_head$', ''):gsub('_.*', ''):gsub('^%l', string.upper) or 'Harlequin'
        local frameName = f and f.name:gsub('_frame$', ''):gsub('_.*', ''):gsub('^%l', string.upper) or 'Harlequin'
        xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'item', 'automaton',
            string.format('%s fitted out their automaton as a %s at Shamarhaan: %s head, %s frame, %d attachment%s%s',
                bot:getName(), role, headName, frameName, #fitted, #fitted == 1 and '' or 's',
                spent > 0 and string.format(' (spent %d gil)', spent) or ''),
            { role = role, head = bot:getAutomatonHead(), frame = bot:getAutomatonFrame(), attachments = #fitted, gil = spent })
    end
end

-----------------------------------
-- Entry points
-----------------------------------

local BY_JOB = nil

local function branch(bot)
    BY_JOB = BY_JOB or
    {
        [xi.job.DRG] = drg,
        [xi.job.SMN] = smn,
        [xi.job.BST] = bst,
        [xi.job.PUP] = pup,
    }

    return BY_JOB[bot:getMainJob()]
end

function pets.upkeep(bot, charId, state, now)


    local job = branch(bot)
    if job == nil or job.upkeep == nil then
        return false
    end

    local ps = petState(state)
    if now < ps.upkeepAt then
        return false
    end

    ps.upkeepAt = now + UPKEEP_EVERY_SEC
    return job.upkeep(bot, charId, state, now, abilityReady(charId))
end

function pets.act(bot, charId, state, now)

    local job = branch(bot)
    if job == nil or job.act == nil then
        return false
    end


    return job.act(bot, charId, state, now, abilityReady(charId))
end

return pets
