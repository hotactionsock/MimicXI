-----------------------------------
-- xi.worldbots.songs - a Bard's songs, planned per party member (BRD main).
--
-- Each party member (itself included) is given two song slots, by what they
-- need - each slot a song family and a rank (rank 1 = the best tier the Bard
-- knows, rank 2 = the next one down, so the same family can be doubled up):
--   casters (WHM BLM SCH SMN GEO)  Ballad, Ballad, then March
--   MP melee (BLU RDM PLD BRD)     Ballad, March, then Minuet
--   shooters (RNG COR)             Prelude, March, then Prelude, Minuet
--   melee, hitting well            March, March, then Minuet, Minuet
--   melee, missing                 March, Madrigal, then Minuet, March
-- ("hitting well" = its accuracy beats the mob's evasion by GOOD_ACC.) The
-- first two slots the Bard has songs for are the member's.
--
-- A song goes to exactly the members it's planned for - wherever they stand
-- within reach, and nobody else (SetBotSongTargets: the engine swaps the
-- song's area targets for that list). So a Blue Mage in the melee gets its
-- Ballad without the melees around it losing their March. One song per
-- action check: the one most members are missing (or about to lose).
-- The Bard remembers what it sang on whom and when (a song lasts SONG_SEC).
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.songs = xi.worldbots.songs or {}

local songs = xi.worldbots.songs

local SONG_SLOTS  = 2    -- songs a Bard keeps on each member
local SONG_SEC    = 120  -- how long a song lasts
local REFRESH_SEC = 25   -- re-sing one with this little left
local REACH       = 20   -- members this close can be sung to (botcombat.cpp kSongReach)
local GOOD_ACC    = 30   -- accuracy over the mob's evasion that counts as hitting well (~90%)

local CASTERS    = { WHM = true, BLM = true, SCH = true, SMN = true, GEO = true }
local HEALERS    = { WHM = true, SCH = true } -- (their Ballads sung first)
local MP_MELEE   = { BLU = true, RDM = true, PLD = true, BRD = true }
local SHOOTERS   = { RNG = true, COR = true }

-- Slot wishes, in order: { family, rank }.
local PLANS =
{
    caster   = { { 'ballad', 1 }, { 'ballad', 2 }, { 'march', 1 } },
    mpMelee  = { { 'ballad', 1 }, { 'march', 1 }, { 'minuet', 1 } },
    shooter  = { { 'prelude', 1 }, { 'march', 1 }, { 'prelude', 2 }, { 'minuet', 1 } },
    accurate = { { 'march', 1 }, { 'march', 2 }, { 'minuet', 1 }, { 'minuet', 2 } },
    missing  = { { 'march', 1 }, { 'madrigal', 1 }, { 'minuet', 1 }, { 'march', 2 } },
}

local function jobName(job)
    for name, id in pairs(xi.job) do
        if id == job then
            return name
        end
    end

    return ''
end

-- The spell for a family at a rank: the rank-th best tier it knows and can afford.
local function spellFor(bot, m, family, rank)
    local mp, seen = bot:getMP(), 0
    for tier = #family.ids, 1, -1 do
        local id    = family.ids[tier]
        local spell = m.spells[id]
        if spell and spell.mpCost <= mp and GetSystemTime() >= (m.blocked[id] or 0) then
            seen = seen + 1
            if seen == rank then
                return id
            end
        end
    end

    return nil
end

local function planOf(member, target)
    local job = jobName(member:getMainJob())
    if CASTERS[job] then
        return PLANS.caster
    elseif MP_MELEE[job] then
        return PLANS.mpMelee
    elseif SHOOTERS[job] then
        return PLANS.shooter
    end

    if target and member:getACC(nil) - target:getEVA() >= GOOD_ACC then
        return PLANS.accurate
    end

    return target and PLANS.missing or PLANS.accurate
end

-- The member's songs: up to SONG_SLOTS spell ids, best first.
local function songsFor(bot, m, all, member, target)
    local chosen, used = {}, {}
    for _, wish in ipairs(planOf(member, target)) do
        local family = all[wish[1]]
        local id     = family and spellFor(bot, m, family, wish[2])
        if id and not used[id] then
            table.insert(chosen, { id = id, family = family })
            used[id] = true
            if #chosen >= SONG_SLOTS then
                break
            end
        end
    end

    return chosen
end

-- Living party members in reach (itself first).
local function members(bot, charId)
    local list = { bot }
    for _, m in ipairs(GetBotParty(charId) or {}) do
        if m.charId ~= charId and not m.dead and m.zoneId == bot:getZoneID() then
            local dx, dz = m.x - bot:getXPos(), m.z - bot:getZPos()
            local entity = math.sqrt(dx * dx + dz * dz) <= REACH and GetPlayerByID(m.charId) or nil
            if entity and not entity:isDead() then
                table.insert(list, entity)
            end
        end
    end

    return list
end

local function countEffect(entity, effect)
    local n = 0
    for _, e in ipairs(entity:getStatusEffects() or {}) do
        if e:getEffectType() == effect then
            n = n + 1
        end
    end

    return n
end

-- Has this member still got this song (from memory, checked against what's on them)?
local function hasSong(memory, member, song, now)
    local sung = memory[member:getID()]
    if sung == nil or (sung[song.id] or 0) < now + REFRESH_SEC then
        return false
    end

    -- As many of the family on them as it remembers singing? (A death or a
    -- dispel wipes them.)
    local remembered = 0
    for id, untilAt in pairs(sung) do
        if untilAt > now then
            for _, fid in ipairs(song.family.ids) do
                if fid == id then
                    remembered = remembered + 1
                end
            end
        end
    end

    return song.family.effect == nil or countEffect(member, song.family.effect) >= remembered
end

-----------------------------------
-- Instruments (worldbots_instruments.lua). Before each song the Bard puts on
-- the instrument it carries that does the most for that song: the song's own
-- mod (March +1...) and All Songs, then song duration, then string / wind
-- skill (an instrument's skill counts towards a song's power). Instruments
-- keep TP when swapped (charutils::EquipItem). It shops for them too: a
-- vendor Flute or Harp if it has none, and on its Auction House visits the
-- best instrument it can wear for whichever of its songs gains most.
-----------------------------------
local ALL_SONGS = 452
local DURATION  = 454
local SKILL_MOD = { [41] = 120, [42] = 121 } -- STRING, WIND
local HELD_SEC  = 120 -- re-check what it carries this often
local LOCATIONS = { 0, 8, 10, 11, 12, 13, 14, 15, 16 } -- inventory, wardrobes 1-8

-- The songs it shops instruments for, and how much each matters to a party.
local SUNG =
{
    march    = { mod = 'MARCH_EFFECT',    weight = 3,   spells = { 'ADVANCING_MARCH', 'VICTORY_MARCH' } },
    ballad   = { mod = 'BALLAD_EFFECT',   weight = 2.5, spells = { 'MAGES_BALLAD', 'MAGES_BALLAD_II' } },
    minuet   = { mod = 'MINUET_EFFECT',   weight = 2,   spells = { 'VALOR_MINUET', 'VALOR_MINUET_II', 'VALOR_MINUET_III' } },
    madrigal = { mod = 'MADRIGAL_EFFECT', weight = 1.5, spells = { 'SWORD_MADRIGAL', 'BLADE_MADRIGAL' } },
    prelude  = { mod = 'PRELUDE_EFFECT',  weight = 1,   spells = { 'HUNTERS_PRELUDE', 'ARCHERS_PRELUDE' } },
}

local held = {} -- charId -> { at, list = { { entry, loc } } }

local function instrumentsHeld(bot)
    local charId = bot:getID()
    local cache  = held[charId]
    local now    = GetSystemTime()
    if cache and now < cache.at + HELD_SEC then
        return cache.list
    end

    local list, level = {}, bot:getMainLvl()
    for _, entry in ipairs(xi.worldbots.instruments or {}) do
        if entry.level <= level then
            for _, loc in ipairs(LOCATIONS) do
                if bot:hasItem(entry.id, loc) then
                    table.insert(list, { entry = entry, loc = loc })
                    break
                end
            end
        end
    end

    held[charId] = { at = now, list = list }
    return list
end

function songs.forgetInstruments(charId)
    held[charId] = nil
end

-- Song power from an instrument for a song mod (nil = any song).
local function songValue(entry, modId)
    return (modId and entry.mods[modId] or 0) + (entry.mods[ALL_SONGS] or 0)
end

local function instrumentScore(bot, entry, modId)
    return 10 * songValue(entry, modId) + 0.2 * (entry.mods[DURATION] or 0) +
        0.1 * (entry.mods[SKILL_MOD[entry.skill]] or 0) + bot:getSkillLevel(entry.skill) / 1000
end

-- Puts on the best instrument it carries for this song family (a
-- worldbots_magic family: def.effect 'MARCH' -> MARCH_EFFECT).
local function wearInstrument(bot, family)
    local modId = family and family.def and family.def.effect and xi.mod[family.def.effect .. '_EFFECT']
    local best, bestScore = nil, -1
    for _, h in ipairs(instrumentsHeld(bot)) do
        local score = instrumentScore(bot, h.entry, modId)
        if score > bestScore then
            best, bestScore = h, score
        end
    end

    if best and bot:getEquipID(xi.slot.RANGED) ~= best.entry.id then
        bot:equipItem(best.entry.id, best.loc, xi.slot.RANGED)
        if bot:getEquipID(xi.slot.RANGED) ~= best.entry.id then
            songs.forgetInstruments(bot:getID()) -- moved or gone: look again
        end
    end
end

local function knowsAny(bot, spells)
    for _, name in ipairs(spells) do
        local id = xi.magic.spell[name]
        if id and bot:hasSpell(id) then
            return true
        end
    end

    return false
end

-- Instruments worth buying, best first: { entry, gain } - for each song it
-- sings, the one it can wear that beats what it carries for that song by the
-- most (weighted by the song). source: 'vendor' or 'ah'. A Bard with no
-- instrument at all wants any (a plain Flute beats none: its skill counts).
function songs.instrumentWishes(bot, source)
    if bot:getMainJob() ~= xi.job.BRD or xi.worldbots.instruments == nil then
        return {}
    end

    local level = bot:getMainLvl()
    local function buyable(entry)
        return entry.level <= level and (source == 'vendor' and entry.price > 0 or source == 'ah' and entry.ah)
    end

    local have  = instrumentsHeld(bot)
    local owned = {}
    for _, h in ipairs(have) do
        owned[h.entry.id] = true
    end

    local wishes = {}
    if #have == 0 then
        for _, entry in ipairs(xi.worldbots.instruments) do
            if buyable(entry) then
                table.insert(wishes, { entry = entry, gain = 1 + songValue(entry, nil) })
            end
        end
    end

    for _, song in pairs(SUNG) do
        local modId = xi.mod[song.mod]
        if modId and knowsAny(bot, song.spells) then
            local mine = 0
            for _, h in ipairs(have) do
                mine = math.max(mine, songValue(h.entry, modId))
            end

            local pick, value = nil, mine
            for _, entry in ipairs(xi.worldbots.instruments) do
                local v = songValue(entry, modId)
                if buyable(entry) and not owned[entry.id] and (v > value or (pick and v == value and entry.level > pick.level)) then
                    pick, value = entry, v
                end
            end

            if pick then
                table.insert(wishes, { entry = pick, gain = (value - mine) * song.weight })
            end
        end
    end

    table.sort(wishes, function(a, b)
        return a.gain > b.gain or (a.gain == b.gain and a.entry.level > b.entry.level)
    end)

    return wishes
end

-- A Bard with no instrument at all: worth a shopping trip.
function songs.needsInstrument(bot)
    return bot:getMainJob() == xi.job.BRD and #instrumentsHeld(bot) == 0 and #songs.instrumentWishes(bot, 'vendor') > 0
end

-- At a shopping trip's end (worldbots_shop.lua): buys the vendor instrument it
-- wants most, if it can afford it. True if it bought one.
function songs.orderInstrument(bot, state)
    local money = xi.worldbots.shop and xi.worldbots.shop.budget and xi.worldbots.shop.budget(bot) or bot:getGil()
    for _, wish in ipairs(songs.instrumentWishes(bot, 'vendor')) do
        local entry = wish.entry
        if entry.price <= money and bot:addItem(entry.id) then
            bot:delGil(entry.price)
            local item = GetItemByID(entry.id)
            xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'item', 'ordered_instrument',
                string.format('%s bought %s for %d gil', bot:getName(), item and (item:getName():gsub('_', ' ')) or 'an instrument', entry.price),
                { item_id = entry.id, gil = entry.price })
            ManageBotInventory(bot:getID())
            songs.forgetInstruments(bot:getID())
            return true
        end
    end

    return false
end

-- Sings the song most of its party is missing. True if it started singing.
-- m: the bot's magic state; cast: worldbots_magic's cast.
function songs.act(bot, charId, m, now, all, cast)
    if bot:getMainJob() ~= xi.job.BRD or SetBotSongTargets == nil then
        return false
    end

    m.songMemory = m.songMemory or {}
    local memory = m.songMemory
    local target = bot:getTarget()
    local party  = members(bot, charId)

    -- Who gets which song; who's missing which.
    local plannedFor, missing, order = {}, {}, {}
    for _, member in ipairs(party) do
        for slot, song in ipairs(songsFor(bot, m, all, member, target)) do
            if plannedFor[song.id] == nil then
                plannedFor[song.id] = {}
                missing[song.id]    = 0
                order[song.id]      = slot
            end

            table.insert(plannedFor[song.id], member)
            order[song.id] = math.min(order[song.id], slot)
            if not hasSong(memory, member, song, now) then
                missing[song.id] = missing[song.id] + 1
            end
        end
    end

    -- (a healer missing its Ballad comes first: the healers' MP is what a
    -- fight runs out of - 2026-11-27. Otherwise the song most are missing:
    -- with a dozen melee, March always won.)
    local healerNeeds = {}
    for _, member in ipairs(party) do
        if HEALERS[jobName(member:getMainJob())] then
            for _, song in ipairs(songsFor(bot, m, all, member, target)) do
                if song.family == all.ballad and not hasSong(memory, member, song, now) then
                    healerNeeds[song.id] = true
                end
            end
        end
    end

    local best = nil
    for id in pairs(healerNeeds) do
        if best == nil or order[id] < order[best] then
            best = id
        end
    end
    for id, count in pairs(best == nil and missing or {}) do
        if
            count > 0 and
            (best == nil or count > missing[best] or (count == missing[best] and order[id] < order[best]))
        then
            best = id
        end
    end

    if best == nil then
        return false
    end

    local ids = {}
    for _, member in ipairs(plannedFor[best]) do
        table.insert(ids, member:getID())
    end

    local bestFamily = nil
    for _, family in pairs(all) do
        for _, id in ipairs(family.ids) do
            if id == best then
                bestFamily = family
            end
        end
    end

    wearInstrument(bot, bestFamily)
    SetBotSongTargets(charId, best, ids)
    if not cast(bot, charId, m, best, now) then
        SetBotSongTargets(charId, best, {})
        return false
    end

    -- Remember it on each of them, keeping only their planned songs.
    for _, member in ipairs(plannedFor[best]) do
        local id   = member:getID()
        local sung = memory[id] or {}
        memory[id] = sung
        sung[best] = now + SONG_SEC

        local keep = {}
        for _, song in ipairs(songsFor(bot, m, all, member, target)) do
            keep[song.id] = true
        end

        for sid in pairs(sung) do
            if not keep[sid] then
                sung[sid] = nil
            end
        end

        if id ~= charId and xi.worldbots.relations and xi.worldbots.relations.onHelped then
            xi.worldbots.relations.onHelped(charId, id, 'buff', now)
        end
    end

    return true
end

return songs
