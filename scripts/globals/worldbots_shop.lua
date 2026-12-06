-----------------------------------
-- xi.worldbots.shop - buying from vendors (Phase 6a).
--
-- When a bot has gil to spend and has gained a few levels since it last went
-- shopping (or right after selling loot in town), it goes round the general
-- shops of a city: walks up to each vendor, looks at what it sells (the
-- vendor's own script runs, so stock and prices are what a player of that
-- nation and rank would see) and buys:
--   1. spell scrolls its main or sub job can use and doesn't know yet,
--   2. clear gear upgrades - judged by the same per-job stat weights as its
--      gear sets (EvaluateBotGearItem), best gain first, re-planning its sets
--      after each buy so it doesn't buy two of the same upgrade,
--   3. a small stock of travel and job consumables (Silent Oil, Prism Powder,
--      Shihei for Utsusemi users).
-- It always keeps a reserve of gil, and never spends on things it can't use
-- yet.
--
-- Which shops: a city can have a dozen or more, and a trip visits at most
-- MAX_SHOPS_PER_TRIP. Bots remember what each vendor stocks (shared - it's
-- what any visitor sees), so a trip goes first to the shops holding the
-- biggest upgrades for this bot - a weapon smith with a better sword before
-- the armourer - then to shops nobody has looked in yet, and skips the ones
-- with nothing for it. Every purchase is in the activity log ("Testbot bought Scroll of Cure
-- for 61 gil" - logged engine-side).
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.shop = xi.worldbots.shop or {}

local shop = xi.worldbots.shop

local SHOP_MIN_GIL        = 300     -- don't go shopping with less than this
local SHOP_LEVELS_BETWEEN = 3       -- go again once this many levels have passed
local SHOP_RETRY_SEC      = 30 * 60 -- after a trip, wait at least this long before the next
local RESERVE_FRACTION    = 0.3     -- keep this share of gil...
local RESERVE_MIN         = 100     -- ...and at least this much
local MIN_GEAR_GAIN       = 3       -- weighted stat gain for gear to count as an upgrade
local MAX_SHOPS_PER_TRIP  = 8
local SCROLL_VALUE        = 20      -- how much a usable new spell scroll counts, against gear gains
local SCROLL_TRIP_MIN_GIL = 500     -- a spell-shopping trip needs at least this
local SCROLL_TRIP_RETRY   = 90 * 60 -- a scroll trip that left spells unbought: try again after this (or at the next level)
local SCROLL_TRIP_GUARD   = 20 * 60 -- a spell trip under way: no party pulls it away for this long (asked for 2026-11-25:
                                    -- bots fill out their spells - Palom, WHM 40, went on 15 spell trips in two days and
                                    -- bought one scroll: each time a party called it straight back)
local CHEAP_SCROLL_SHARE  = 0.05    -- scrolls costing this share of its budget or less are bought first, cheapest first:
                                    -- the staples (Cure, Dia) before one Banish II takes the lot
local CONSUMABLE_VALUE    = 1       -- ...and consumables it's short of (worth a stop if passing)

-- What each vendor sold on its last visit, by NPC id: { { itemId, price }... }.
local stock = {}

-- A vendor's remembered stock (nil = nobody has looked in yet). For crafting
-- (worldbots_craft.lua), which buys its materials from the same vendors.
function shop.knownStock(npcId)
    return stock[npcId]
end

-- Consumables kept in stock: item name, how many to keep, when.
local CONSUMABLES =
{
    { item = 'POT_OF_SILENT_OIL', keep = 12, minLevel = 10 },
    { item = 'PINCH_OF_PRISM_POWDER', keep = 12, minLevel = 10 },
    { item = 'SHIHEI',       keep = 20, needsSpell = 'UTSUSEMI_ICHI' },
    { item = 'FIRE_CARD', keep = 10, minLevel = 40, job = 'COR' }, -- Quick Draw (worldbots_abilities.lua)
    { item = 'ICE_CARD', keep = 10, minLevel = 40, job = 'COR' }, -- Quick Draw (worldbots_abilities.lua)
    { item = 'WIND_CARD', keep = 10, minLevel = 40, job = 'COR' }, -- Quick Draw (worldbots_abilities.lua)
    { item = 'EARTH_CARD', keep = 10, minLevel = 40, job = 'COR' }, -- Quick Draw (worldbots_abilities.lua)
    { item = 'THUNDER_CARD', keep = 10, minLevel = 40, job = 'COR' }, -- Quick Draw (worldbots_abilities.lua)
    { item = 'WATER_CARD', keep = 10, minLevel = 40, job = 'COR' }, -- Quick Draw (worldbots_abilities.lua)
}

-- Item ids of the consumables it keeps in stock (never resold on the AH:
-- that would turn vendor gil into AH gil - worldbots_ah.lua).
function shop.consumableIds()
    local ids = {}
    for _, entry in ipairs(CONSUMABLES) do
        local id = xi.item[entry.item]
        if id then
            table.insert(ids, id)
        end
    end

    return ids
end

local function budget(bot)
    local gil = bot:getGil()
    return gil - math.max(RESERVE_MIN, math.floor(gil * RESERVE_FRACTION))
end

-- What a bot may spend on a shopping trip (keeps a reserve). Shared with the
-- Auction House, which a trip visits first (worldbots_ah.lua) - less what's
-- set aside for the spells this town's vendors sell (shop.setAsideForScrolls):
-- an AH stop that spent it all on boots left a spell trip nothing for the
-- scrolls it came for.
local scrollSetAside = {} -- charId -> gil



-- The cheapest price any vendor is known to sell an item for, learned from
-- every shop that opens - bots browsing, and players' shop visits too (the
-- hook below). nil = not seen in a shop yet. Bots price scrolls on the AH
-- under this, and won't pay more than it for one there.
local shopPrices = {}

-- Core healing and support spells (2026-11-26 audit: 7 of 43 White Mages at
-- 48+ knew Cure IV, 15 of 63 at 40+ Haste - they went shopping often, but on
-- 600-26,000 gil a trip's 70% never reached a 23,400 scroll). One of these
-- missing: bought with all but a little of its gil, and that much is kept
-- back from gear, the Auction House, crafting and orders meanwhile - saving
-- for it, as a player does.
local CORE_SCROLLS = {
    'SCROLL_OF_CURE', 'SCROLL_OF_CURE_II', 'SCROLL_OF_CURE_III', 'SCROLL_OF_CURE_IV',
    'SCROLL_OF_CURAGA', 'SCROLL_OF_CURAGA_II', 'SCROLL_OF_CURAGA_III',
    'SCROLL_OF_HASTE', 'SCROLL_OF_RAISE', 'SCROLL_OF_RAISE_II', 'SCROLL_OF_RERAISE',
    'SCROLL_OF_REGEN', 'SCROLL_OF_REGEN_II', 'SCROLL_OF_REFRESH',
    'SCROLL_OF_ERASE', 'SCROLL_OF_ESUNA', 'SCROLL_OF_PARALYNA', 'SCROLL_OF_SILENA',
    'SCROLL_OF_CURSNA', 'SCROLL_OF_STONA', 'SCROLL_OF_POISONA', 'SCROLL_OF_BLINDNA', 'SCROLL_OF_VIRUNA',
    'SCROLL_OF_STONESKIN', 'SCROLL_OF_BLINK', 'SCROLL_OF_PHALANX',
    'SCROLL_OF_PROTECT', 'SCROLL_OF_PROTECT_II', 'SCROLL_OF_PROTECT_III', 'SCROLL_OF_PROTECT_IV',
    'SCROLL_OF_SHELL', 'SCROLL_OF_SHELL_II', 'SCROLL_OF_SHELL_III', 'SCROLL_OF_SHELL_IV',
    'SCROLL_OF_PROTECTRA', 'SCROLL_OF_PROTECTRA_II', 'SCROLL_OF_PROTECTRA_III',
    'SCROLL_OF_SHELLRA', 'SCROLL_OF_SHELLRA_II', 'SCROLL_OF_SHELLRA_III',
    'SCROLL_OF_SNEAK', 'SCROLL_OF_INVISIBLE', 'SCROLL_OF_DIA', 'SCROLL_OF_DIA_II',
    'SCROLL_OF_SLOW', 'SCROLL_OF_PARALYZE', 'SCROLL_OF_DISPEL', 'SCROLL_OF_SLEEP', 'SCROLL_OF_SLEEP_II',
    'SCROLL_OF_SLEEPGA', 'SCROLL_OF_STUN', 'SCROLL_OF_WARP', 'SCROLL_OF_ESCAPE',
    'SCROLL_OF_UTSUSEMI_ICHI', 'SCROLL_OF_UTSUSEMI_NI',
}
local CORE_KEEP        = 100            -- gil it keeps even buying one
local CORE_DEFAULT     = 25000          -- a core scroll nobody has priced yet
local CORE_RECHECK_SEC = 10 * 60
local PRIORITY_SLOTS   = 5              -- sponsor-pinned spells: WB_S_SPELL_1 .. WB_S_SPELL_5
local SCROLL_FUTILE_EXPIRE = 3 * 3600   -- Lv 75 bots never level up; expire futile lockouts after 3h
local coreIds = nil
local function coreScrollIds()
    if coreIds == nil then
        coreIds = {}
        for _, name in ipairs(CORE_SCROLLS) do
            if xi.item[name] then
                coreIds[xi.item[name]] = true
            end
        end
    end
    return coreIds
end

shop.coreScroll = function(itemId)
    return coreScrollIds()[itemId] == true
end

-- Sponsor-pinned high-priority scroll item IDs (set from the Collections tab).
function shop.priorityScrolls(bot)
    local out = {}
    if bot == nil then
        return out
    end
    for i = 1, PRIORITY_SLOTS do
        local iid = bot:getCharVar('WB_S_SPELL_' .. i)
        if iid and iid > 0 then
            out[iid] = i
        end
    end
    return out
end

-- Auto-clear any sponsor-pinned scroll once the bot has learned it.
function shop.clearLearnedPriorityScrolls(bot, charId)
    if bot == nil or GetBotMissingScrolls == nil then
        return
    end
    local missingSet = {}
    for _, sc in ipairs(GetBotMissingScrolls(charId) or {}) do
        missingSet[sc.itemId] = true
    end
    for i = 1, PRIORITY_SLOTS do
        local varName = 'WB_S_SPELL_' .. i
        local iid = bot:getCharVar(varName)
        if iid and iid > 0 and not missingSet[iid] and not IsUsefulBotScroll(charId, iid) then
            bot:setCharVar(varName, 0)
        end
    end
end

-- What it's saving for: the cheapest core or sponsor-pinned scroll it's missing (gil), or 0.
local saving = {} -- charId -> { at, gil }
function shop.coreSaving(bot)
    local charId = bot:getID()
    local now    = GetSystemTime()
    local c      = saving[charId]
    if c and now < c.at + CORE_RECHECK_SEC then
        return c.gil
    end
    local prio = shop.priorityScrolls(bot)
    local gil = 0
    for _, sc in ipairs(GetBotMissingScrolls and GetBotMissingScrolls(charId) or {}) do
        if prio[sc.itemId] or coreScrollIds()[sc.itemId] then
            local price = shopPrices[sc.itemId] or CORE_DEFAULT
            gil = (gil == 0) and price or math.min(gil, price)
        end
    end
    saving[charId] = { at = now, gil = gil }
    return gil
end

shop.budget = function(bot)
    return budget(bot) - (scrollSetAside[bot:getID()] or 0) - shop.coreSaving(bot)
end

local function noteShopPrice(itemId, price)
    if itemId and price and price > 0 and (shopPrices[itemId] == nil or price < shopPrices[itemId]) then
        shopPrices[itemId] = price
    end
end

function shop.knownShopPrice(itemId)
    shop.installHook()
    return shopPrices[itemId]
end

-- Learns vendor prices whenever any general shop opens (players included).
function shop.installHook()
    if shop.hooked or xi.shop == nil or xi.shop.general == nil then
        return
    end

    shop.hooked = true
    local original = xi.shop.general
    xi.shop.general = function(player, stock, log)
        for _, stockItem in ipairs(stock or {}) do
            noteShopPrice(stockItem[1], stockItem[2])
        end

        return original(player, stock, log)
    end
end

-----------------------------------
-- Spell shopping. Spells are a caster's biggest upgrade - a Black Mage's next
-- nuke, a White Mage's next Cure - so a caster missing spells it can cast
-- goes shopping for them as soon as it can (not every few levels like gear),
-- and to the city zone where the magic shops are: they're not in the zones
-- bots shop in for gear (Windurst Woods, Southern San d'Oria). Highest-level
-- spells are bought first.
-----------------------------------
local MAGIC_SHOP_ZONES =
{
    [0] = { 'PORT_SAN_DORIA' },                  -- Regine
    [1] = { 'BASTOK_MARKETS' },                  -- Sororo, Zaira
    [2] = { 'WINDURST_WATERS', 'PORT_WINDURST' }, -- Hilkomu-Makimu, Shohrun-Tuhrun; Aroro, Kususu
}

-- Where this bot buys spells: its nation's magic-shop zone (nil = none known).
function shop.magicZone(bot)
    for _, name in ipairs(MAGIC_SHOP_ZONES[bot:getNation()] or {}) do
        if xi.zone[name] then
            return xi.zone[name]
        end
    end

    return nil
end

-- Spells it could cast but doesn't know, that come as scrolls (best first).
function shop.missingScrolls(charId)
    return GetBotMissingScrolls(charId) or {}
end

-- Which towns sell which scrolls (worldbots_scroll_vendors.lua, generated
-- from the vendor scripts by tools/gen_scroll_vendors.py). A nation's magic
-- shop has a third of the spells at most: a San d'Oria White Mage can't buy
-- Raise or Cure III at home, nobody can buy Utsusemi: Ichi outside Jeuno. So
-- a spell trip goes to whichever town it can reach sells the most of what
-- it's missing, nearer towns first.
local SCROLL_HOP_DECAY    = 0.6  -- each zone hop multiplies a town's appeal by this
local SCROLL_HOME_BONUS   = 1.25 -- its own nation's magic shop, all else equal
local SCROLL_FUTILE_ZONES = 3    -- towns remembered (char var) as no use at this level

local scrollIndex = nil -- itemId -> zoneId -> { lower-case vendor name = true }

local function vendorIndex()
    if scrollIndex == nil then
        scrollIndex = {}
        for zoneKey, npcs in pairs(xi.worldbots.scrollVendors or {}) do
            local zoneId = xi.zone[zoneKey]
            for npcName, items in pairs(zoneId and npcs or {}) do
                for _, key in ipairs(items) do
                    local itemId = xi.item[key]
                    if itemId then
                        scrollIndex[itemId]         = scrollIndex[itemId] or {}
                        scrollIndex[itemId][zoneId] = scrollIndex[itemId][zoneId] or {}
                        scrollIndex[itemId][zoneId][string.lower(npcName)] = true
                    end
                end
            end
        end
    end

    return scrollIndex
end

-- Is this scroll sold by a vendor somewhere (worldbots_bcnm.lua: a battlefield
-- drop it could just buy is worth less)?
function shop.soldInShops(itemId)
    return vendorIndex()[itemId] ~= nil
end

-- The vendors in this zone that sell scrolls it's missing (lower-case names).
function shop.scrollVendorsHere(charId, zoneId)
    local index, names = vendorIndex(), {}
    for _, scroll in ipairs(shop.missingScrolls(charId)) do
        for name in pairs((index[scroll.itemId] or {})[zoneId] or {}) do
            names[name] = true
        end
    end

    return names
end

-- Towns that let it down at this level (rank-locked stock, or too dear):
-- { level, zones = { zoneId = true } }, kept in char vars across sessions.
local function futileZones(bot, state)
    local level  = bot:getMainLvl()
    local futile = state.scrollFutileZones
    if futile == nil or futile.level ~= level then
        futile = { level = level, zones = {} }
        if bot:getCharVar('[WB]ScrollFutileZLv') == level then
            local packed = bot:getCharVar('[WB]ScrollFutileZ')
            for i = 0, SCROLL_FUTILE_ZONES - 1 do
                local zoneId = bit.band(bit.rshift(packed, i * 9), 0x1FF)
                if zoneId > 0 then
                    futile.zones[zoneId] = true
                end
            end
        end

        state.scrollFutileZones = futile
    end

    return futile
end

local function markFutileZone(bot, state, zoneId)
    local futile = futileZones(bot, state)
    futile.zones[zoneId] = true

    local packed, n = 0, 0
    for id in pairs(futile.zones) do
        if n < SCROLL_FUTILE_ZONES then
            packed = bit.bor(packed, bit.lshift(id, n * 9))
            n      = n + 1
        end
    end

    bot:setCharVar('[WB]ScrollFutileZLv', futile.level)
    bot:setCharVar('[WB]ScrollFutileZ', packed)
end

local UNKNOWN_SCROLL_PRICE = 3000 -- a scroll no shop visit has priced yet

-- On arriving to shop: keep back what the missing spells sold here cost.
function shop.setAsideForScrolls(bot, charId, zoneId)
    local index, total = vendorIndex(), 0
    for _, scroll in ipairs(shop.missingScrolls(charId)) do
        if (index[scroll.itemId] or {})[zoneId] then
            total = total + (shopPrices[scroll.itemId] or UNKNOWN_SCROLL_PRICE)
        end
    end

    scrollSetAside[charId] = total > 0 and math.min(total, math.max(0, budget(bot))) or nil
end

-- How far a spell trip may go: a fresh caster stays near home. From 50 there's
-- no limit - if its spells are only sold in one town, it goes there.
local function scrollTripHops(level)
    if level < 20 then
        return 3
    elseif level < 30 then
        return 5
    elseif level < 50 then
        return 8
    end

    return math.huge
end

-- The town to buy its missing spells in, or nil: the most (and highest
-- level) of them it can buy there, discounted for the trip.
-- Sponsor-pinned priority scrolls override futileZones and get top weight;
-- core utility/healing/buff spells get a boost so high-level casters catch up.
function shop.scrollZone(bot, charId, state, missing)
    local index  = vendorIndex()
    local futile = futileZones(bot, state).zones
    local prio   = shop.priorityScrolls(bot)
    local core   = coreScrollIds()
    local value  = {}
    local hasPrioZone = {}
    for _, scroll in ipairs(missing) do
        local isPrio = prio[scroll.itemId] ~= nil
        local isCore = core[scroll.itemId] == true
        for zoneId in pairs(index[scroll.itemId] or {}) do
            if isPrio or not futile[zoneId] then
                local w = isPrio and 100 or (1 + (scroll.level or 0) / 10 + (isCore and 4 or 0))
                value[zoneId] = (value[zoneId] or 0) + w
                if isPrio then
                    hasPrioZone[zoneId] = true
                end
            end
        end
    end

    local here    = bot:getZoneID()
    local home    = shop.magicZone(bot)
    local maxHops = scrollTripHops(bot:getMainLvl())
    local best, bestScore = nil, 0
    for zoneId, worth in pairs(value) do
        local hops = 0
        if zoneId ~= here then
            local route = GetBotRouteNextLine(here, zoneId, charId)
            hops = route and route.hops
        end

        if hops and (hasPrioZone[zoneId] or hops <= maxHops) then
            local decay = hasPrioZone[zoneId] and (0.9 ^ hops) or (SCROLL_HOP_DECAY ^ hops)
            local score = worth * decay * (zoneId == home and SCROLL_HOME_BONUS or 1)
            if score > bestScore then
                best, bestScore = zoneId, score
            end
        end
    end

    return best
end

-- Should a caster go spell shopping now? Returns the zone to go to, or nil.
-- Once per level - or again after SCROLL_TRIP_RETRY if a trip left spells it
-- couldn't find or afford.
-- What it learned from its last trips outlives the play session (char vars):
-- a bot logs off and on all the time, and each fresh session used to head
-- straight back for the scrolls the shop didn't have (95% of spell trips
-- learned nothing).
local function recallScrollTrips(bot, state)
    if state.scrollTripsRecalled then
        return
    end

    state.scrollTripsRecalled = true
    local tripLevel = bot:getCharVar('[WB]ScrollTripLv')
    if state.scrollTripLevel == nil and tripLevel > 0 then
        state.scrollTripLevel  = tripLevel
        state.lastScrollTripAt = bot:getCharVar('[WB]ScrollTripAt')
    end

    local futileLevel = bot:getCharVar('[WB]ScrollFutileLv')
    if state.scrollTripFutile == nil and futileLevel > 0 then
        state.scrollTripFutile = {
            level   = futileLevel,
            missing = bot:getCharVar('[WB]ScrollFutileN'),
            at      = bot:getCharVar('[WB]ScrollFutileAt'),
        }
    end
end

function shop.wantsScrollTrip(bot, charId, state, now)
    if bot:getGil() < SCROLL_TRIP_MIN_GIL or now < (state.nextScrollTripAt or 0) then
        return nil
    end

    recallScrollTrips(bot, state)

    local missingList = shop.missingScrolls(charId)
    local missing     = #missingList
    if missing == 0 then
        state.nextScrollTripAt = now + 10 * 60 -- nothing to buy: look again in a while
        return nil
    end

    -- Check if any sponsor-pinned priority scroll is still missing: if so,
    -- bypass normal retry and futile lockouts so the bot chases it promptly.
    local prio = shop.priorityScrolls(bot)
    local hasPinned = false
    for _, sc in ipairs(missingList) do
        if prio[sc.itemId] then
            hasPinned = true
            break
        end
    end

    if not hasPinned and state.scrollTripLevel == bot:getMainLvl() and now < (state.lastScrollTripAt or 0) + SCROLL_TRIP_RETRY then
        return nil
    end

    -- Expire futile lockouts after SCROLL_FUTILE_EXPIRE (3h) so Lv 75 casters
    -- (who never level up again) periodically catch up once they earn gil.
    local futile = state.scrollTripFutile
    if futile and (futile.at or 0) > 0 and now >= futile.at + SCROLL_FUTILE_EXPIRE then
        state.scrollTripFutile = nil
        state.scrollFutileZones = nil
        bot:setCharVar('[WB]ScrollFutileLv', 0)
        bot:setCharVar('[WB]ScrollFutileZLv', 0)
        futile = nil
    elseif futile and (futile.at or 0) == 0 and bot:getMainLvl() >= 75 then
        -- Legacy Lv 75 bots locked before ScrollFutileAt existed: clear once.
        state.scrollTripFutile = nil
        state.scrollFutileZones = nil
        bot:setCharVar('[WB]ScrollFutileLv', 0)
        bot:setCharVar('[WB]ScrollFutileZLv', 0)
        futile = nil
    end

    if not hasPinned and futile and futile.level == bot:getMainLvl() and missing <= futile.missing then
        return nil
    end

    -- Nowhere it can reach sells them (or every town that does let it down
    -- at this level): not again until it levels, 3h pass, or is missing more.
    local zoneId = shop.scrollZone(bot, charId, state, missingList)
    if zoneId == nil then
        state.scrollTripFutile = { level = bot:getMainLvl(), missing = missing, at = now }
        bot:setCharVar('[WB]ScrollFutileLv', bot:getMainLvl())
        bot:setCharVar('[WB]ScrollFutileN', missing)
        bot:setCharVar('[WB]ScrollFutileAt', now)
    end

    return zoneId
end

-- On a spell trip right now (its shop goal, set by startScrollTrip, not
-- yet SCROLL_TRIP_GUARD old)? Parties leave it be till it's shopped
-- (worldbots_party.lua: matchmaking and the member step).
function shop.onScrollTrip(state, now)
    return state ~= nil and state.goal ~= nil and state.goal.kind == 'shop' and state.lastScrollTripAt ~= nil and
        now < state.lastScrollTripAt + SCROLL_TRIP_GUARD
end

-- A scroll trip is under way (set on leaving): noted so it isn't planned twice.
function shop.startScrollTrip(bot, state, now)
    state.scrollTripLevel  = bot:getMainLvl()
    state.lastScrollTripAt = now
    state.nextScrollTripAt = now + 30 * 60
    bot:setCharVar('[WB]ScrollTripLv', state.scrollTripLevel)
    bot:setCharVar('[WB]ScrollTripAt', now)
end

-- Should the bot plan a shopping trip now? Levels are counted in the job it
-- plays now (a fresh level 1 job after a level 30 one shops at once), and a
-- bot without a weapon of its job's type goes straight away.
-- A Corsair (40+) with no elemental cards left for Quick Draw.
function shop.outOfCards(bot)
    if bot:getMainJob() ~= xi.job.COR or bot:getMainLvl() < 40 then
        return false
    end

    for _, want in ipairs(CONSUMABLES) do
        if want.job == 'COR' and xi.item[want.item] and bot:getItemCount(xi.item[want.item]) > 0 then
            return false
        end
    end

    return true
end

function shop.wantsTrip(bot, state, now)
    if bot:getGil() < SHOP_MIN_GIL then
        return false
    end

    local unarmed = xi.worldbots.gear.needsWeapon(bot:getID(), bot) or
        (xi.worldbots.gear.needsRanged and xi.worldbots.gear.needsRanged(bot, bot:getID()) and
         select(2, xi.worldbots.gear.needsRanged(bot, bot:getID())) ~= nil) or -- a shooter with nothing to shoot (and a bow it can afford)
        (xi.worldbots.ranged ~= nil and xi.worldbots.ranged.lowOnAmmo(bot, bot:getID(), state, now)) or
        (xi.worldbots.songs ~= nil and xi.worldbots.songs.needsInstrument and xi.worldbots.songs.needsInstrument(bot)) or -- a Bard with no instrument
        shop.outOfCards(bot) or -- a Corsair with no Quick Draw cards
        (xi.worldbots.pets ~= nil and xi.worldbots.pets.needsJug ~= nil and xi.worldbots.pets.needsJug(bot)) -- a Beastmaster with no jug
    if now < (state.nextShopTripAt or 0) and not (unarmed and now >= (state.nextWeaponTripAt or 0)) then
        return false
    end

    if unarmed then
        state.nextWeaponTripAt = now + SHOP_RETRY_SEC
        return true
    end

    return state.lastShopLevel == nil or state.lastShopJob ~= bot:getMainJob() or
        bot:getMainLvl() >= state.lastShopLevel + SHOP_LEVELS_BETWEEN
end

local function knowsSpellId(state, id)
    local m = state.magic
    return m ~= nil and m.spells ~= nil and m.spells[id] ~= nil
end

-- Short of a consumable this shop sells?
local function wantsConsumable(bot, state, itemId)
    for _, want in ipairs(CONSUMABLES) do
        if
            xi.item[want.item] == itemId and
            (want.minLevel == nil or bot:getMainLvl() >= want.minLevel) and
            (want.job == nil or bot:getMainJob() == xi.job[want.job]) and
            (want.needsSpell == nil or knowsSpellId(state, xi.magic.spell[want.needsSpell])) and
            bot:getItemCount(itemId) < want.keep
        then
            return true
        end
    end

    return false
end

-- How much a visit to this shop is worth to the bot, from its remembered
-- stock: the biggest affordable gear gain, a usable scroll, or a consumable
-- it's short of. nil = nobody has looked in yet.
local function shopValue(bot, charId, state, npcId, money)
    local items = stock[npcId]
    if items == nil then
        return nil
    end

    local best = 0
    for _, item in ipairs(items) do
        if item.price <= money then
            -- Ammo it's short of is worth a stop (worldbots_ranged.lua).
            if IsBotAmmoFor and xi.worldbots.ranged and IsBotAmmoFor(charId, item.itemId) then
                local want, have = xi.worldbots.ranged.ammoWanted(bot, charId, state, GetSystemTime())
                if have < want then
                    best = math.max(best, have < want / 4 and SCROLL_VALUE or CONSUMABLE_VALUE)
                end
            end

            local gain = EvaluateBotGearItem(charId, item.itemId)
            if gain > MIN_GEAR_GAIN then
                best = math.max(best, gain)
            end

            if IsUsefulBotScroll(charId, item.itemId) then
                best = math.max(best, SCROLL_VALUE)
            elseif best < CONSUMABLE_VALUE and wantsConsumable(bot, state, item.itemId) then
                best = CONSUMABLE_VALUE
            end
        end
    end

    return best
end

-- Starts going round this zone's shops. False if there are none (or no gil).
function shop.begin(bot, charId, state, now, zoneId)
    if bot:getGil() < SHOP_MIN_GIL then
        return false
    end

    local shops = GetBotShops(zoneId)
    if #shops == 0 then
        return false
    end

    -- A random order to start with, so bots don't all queue at the same counter.
    for i = #shops, 2, -1 do
        local j = math.random(1, i)
        shops[i], shops[j] = shops[j], shops[i]
    end

    -- Shops with something for it, biggest upgrade first; then ones nobody
    -- has looked in yet. Shops known to hold nothing for it are skipped.
    local money, worth, unknown = budget(bot), {}, {}
    for _, target in ipairs(shops) do
        local value = shopValue(bot, charId, state, target.npcId, money)
        if value == nil then
            table.insert(unknown, target)
        elseif value > 0 then
            table.insert(worth, { shop = target, value = value })
        end
    end

    table.sort(worth, function(a, b)
        return a.value > b.value
    end)

    local queue = {}
    for _, entry in ipairs(worth) do
        table.insert(queue, entry.shop)
    end

    for _, target in ipairs(unknown) do
        table.insert(queue, target)
    end

    -- Unvisited scroll vendors with spells it's missing (the vendor index)
    -- before other unvisited shops: a town can have more shops than a trip
    -- visits.
    local scrollVendors = shop.scrollVendorsHere(charId, zoneId)

    -- The Tenshodo's Jeuno counter (Amalasanda: ninjutsu, Warp, Teleports)
    -- serves members only. A bot with spells to buy there has joined (the
    -- Tenshodo Membership quest, done off screen).
    if scrollVendors['amalasanda'] and not bot:hasKeyItem(xi.ki.TENSHODO_MEMBERS_CARD) then
        bot:addKeyItem(xi.ki.TENSHODO_MEMBERS_CARD)
        xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'shop', 'tenshodo',
            string.format('%s joined the Tenshodo', bot:getName()), { zone_id = zoneId })
    end

    if next(scrollVendors) ~= nil then
        local first, rest = {}, {}
        for _, target in ipairs(queue) do
            local npc  = stock[target.npcId] == nil and GetNPCByID(target.npcId)
            local name = npc and string.lower(npc:getName()) or ''
            table.insert(scrollVendors[name] and first or rest, target)
        end

        queue = first
        for _, target in ipairs(rest) do
            table.insert(queue, target)
        end
    end

    while #queue > MAX_SHOPS_PER_TRIP do
        table.remove(queue)
    end

    if #queue == 0 then
        return false
    end

    state.shopping = { queue = queue, index = 0, bought = 0 }
    return shop.next(bot, charId, state, now)
end

-- Walks to the next shop on the list. False when the round is over.
function shop.next(bot, charId, state, now)
    local trip = state.shopping
    if trip == nil then
        return false
    end

    trip.index = trip.index + 1
    local target = trip.queue[trip.index]
    if target == nil or budget(bot) <= 0 then
        return false
    end

    local zone = bot:getZone()
    -- target is already the floor in front of the counter (GetBotShops) - only
    -- a small scatter, so bots don't stack on one spot.
    local spot = zone and zone:getRandomNavmeshPoint(target, 0.5) or target
    state.walk = { target = spot, attempts = 0, bestDist = math.huge, purpose = 'shop' }
    state.walking, state.walkOrderAt = false, nil
    return true
end

local function knowsSpell(state, name)
    local id = xi.magic.spell[name]
    local m  = state.magic
    return id ~= nil and m ~= nil and m.spells ~= nil and m.spells[id] ~= nil
end

-- Buys what's worth buying at the shop the bot is standing at.
function shop.buyHere(bot, charId, state, now)
    local trip   = state.shopping
    local target = trip and trip.queue[trip.index]
    if target == nil then
        return
    end

    -- First shop of the trip: sell its loot before buying - its sponsor's junk
    -- and whatever the Auction Counter (the trip's first stop) passed to a
    -- vendor included. Any shopkeeper buys.
    if not trip.sold then
        trip.sold = true
        local sale = SellBotItems(charId)
        if sale.sold > 0 then
            xi.worldbots.ah.creditVendorSale(bot, charId, sale.gil)
        end
    end

    local items = BrowseBotShop(charId, target.npcId)
    if #items == 0 then
        return
    end

    -- Remember the stock, for planning later trips (anyone's).
    local seen = {}
    for _, item in ipairs(items) do
        table.insert(seen, { itemId = item.itemId, price = item.price })
        noteShopPrice(item.itemId, item.price)
    end

    stock[target.npcId] = seen

    -- 1. Spell scrolls it can use now - the highest-level (best) spells
    -- first, so a tight budget goes on Cure III before Barsleep.
    local spellLevel = {}
    for _, s in ipairs(shop.missingScrolls(charId)) do
        spellLevel[s.itemId] = s.level
    end

    local scrolls = {}
    for _, item in ipairs(items) do
        if spellLevel[item.itemId] then
            table.insert(scrolls, item)
        end
    end

    table.sort(scrolls, function(a, b)
        return spellLevel[a.itemId] > spellLevel[b.itemId]
    end)

    -- The cheap ones first (cheapest first): a whole spell list for the
    -- price of one top-tier scroll - then the best of the rest, as before.
    local cheapLine = math.max(0, budget(bot)) * CHEAP_SCROLL_SHARE
    local ordered   = {}
    for _, item in ipairs(scrolls) do
        if item.price <= cheapLine then
            table.insert(ordered, item)
        end
    end
    table.sort(ordered, function(a, b)
        return a.price < b.price
    end)
    for _, item in ipairs(scrolls) do
        if item.price > cheapLine then
            table.insert(ordered, item)
        end
    end

    -- (sponsor-pinned spells first, then core spells, with all but CORE_KEEP of its gil)
    local prio = shop.priorityScrolls(bot)
    local core = coreScrollIds()
    table.sort(ordered, function(a, b)
        local pa, pb = prio[a.itemId] ~= nil, prio[b.itemId] ~= nil
        if pa ~= pb then
            return pa
        end
        local ca, cb = core[a.itemId] == true, core[b.itemId] == true
        if ca ~= cb then
            return ca
        end
        return false
    end)
    for _, item in ipairs(ordered) do
        local important = prio[item.itemId] ~= nil or core[item.itemId] == true
        local can = important and (bot:getGil() - CORE_KEEP) or budget(bot)
        if item.price <= can and IsUsefulBotScroll(charId, item.itemId) then
            if BuyBotShopItem(charId, item.index, 1) then
                trip.bought = trip.bought + 1
                saving[charId] = nil -- (look again: the next one, or none)
            end
        end
    end

    -- 2. Gear upgrades, best gain first; re-plan after each so the same slot
    -- isn't bought twice.
    while true do
        local best, bestGain = nil, MIN_GEAR_GAIN
        for _, item in ipairs(items) do
            if item.price <= budget(bot) then
                local gain = EvaluateBotGearItem(charId, item.itemId)
                if gain > bestGain then
                    best, bestGain = item, gain
                end
            end
        end

        if best == nil or not BuyBotShopItem(charId, best.index, 1) then
            break
        end

        trip.bought = trip.bought + 1
        xi.worldbots.gear.plan(bot, charId, state)
    end

    -- 3. Ammo for its ranged weapon (worldbots_ranged.lua).
    if xi.worldbots.ranged then
        trip.bought = trip.bought + xi.worldbots.ranged.buyAmmo(bot, charId, state, now, items, math.max(0, budget(bot)))
    end

    -- 4. Consumables, topped up to their stock level.
    for _, want in ipairs(CONSUMABLES) do
        local itemId = xi.item[want.item]
        local needed =
            itemId ~= nil and
            (want.minLevel == nil or bot:getMainLvl() >= want.minLevel) and
            (want.job == nil or bot:getMainJob() == xi.job[want.job]) and
            (want.needsSpell == nil or knowsSpell(state, want.needsSpell))

        if needed then
            for _, item in ipairs(items) do
                if item.itemId == itemId then
                    local missing    = want.keep - bot:getItemCount(itemId)
                    local affordable = item.price > 0 and math.floor(budget(bot) / item.price) or 0
                    local quantity   = math.min(missing, affordable)
                    if quantity > 0 and BuyBotShopItem(charId, item.index, quantity) then
                        trip.bought = trip.bought + 1
                    end
                end
            end
        end
    end
end

-- The round is over: put the new things to use and note when it went.
function shop.finish(bot, charId, state, now)
    local trip     = state.shopping
    state.shopping = nil
    scrollSetAside[charId] = nil

    state.lastShopLevel  = bot:getMainLvl()
    state.lastShopJob    = bot:getMainJob()
    state.nextShopTripAt = now + SHOP_RETRY_SEC

    -- Still short of a weapon worth fighting with (none of its job's types, or
    -- a far weaker one than it could buy): none of these shops had one - order
    -- one from a weaponsmith (worldbots_gear.lua).
    if xi.worldbots.gear.orderWeapon(bot, bot:getID(), state) and trip then
        trip.bought = trip.bought + 1
    end

    -- A shooter with no bow, crossbow or gun (or a far older one): buy one,
    -- and ammo for it (worldbots_gear.lua).
    if xi.worldbots.gear.orderRanged and xi.worldbots.gear.orderRanged(bot, bot:getID(), state) and trip then
        trip.bought = trip.bought + 1
    end

    -- A Bard: the vendor instrument it wants most (worldbots_songs.lua).
    if xi.worldbots.songs and xi.worldbots.songs.orderInstrument and xi.worldbots.songs.orderInstrument(bot, state) and trip then
        trip.bought = trip.bought + 1
    end

    if trip and trip.bought > 0 then
        ManageBotInventory(charId) -- learn the scrolls
        shop.clearLearnedPriorityScrolls(bot, charId)
        xi.worldbots.magic.refresh(bot, charId, state, now, true)
        xi.worldbots.gear.plan(bot, charId, state)
        xi.worldbots.gear.base(bot, charId, state)
    end

    -- Still missing scrolls this town is meant to sell: rank-locked stock, or
    -- too dear for now. Don't come back here for them this level (the next
    -- spell trip goes to the next best town, if any).
    if next(shop.scrollVendorsHere(charId, bot:getZoneID())) ~= nil then
        markFutileZone(bot, state, bot:getZoneID())
    end
end

-----------------------------------
-- Ninja tools from the Curio Vendor Moogle (Port Bastok, Port San d'Oria,
-- Port Windurst), as a player gets them: a toolbag of 99 for the tools of the
-- ninjutsu it can cast, the common ones (Rhapsody in White's stock - the
-- other key items' tools aren't open to bots). A ninja (main or /NIN) short
-- of tools buys a bag while in one of those towns, and heads to one when its
-- Shihei run low (Utsusemi is its life).
-----------------------------------
local CURIO_ZONES = { [xi.zone.PORT_SAN_DORIA] = 0, [xi.zone.PORT_BASTOK] = 1, [xi.zone.PORT_WINDURST] = 2 }

-- { first spell, last spell, tool, toolbag } (spell_list: ninjutsu's tool is in its mp cost).
local NINJA_TOOLS =
{
    { 320, 322, 1161, 5308 }, -- Katon: Uchitake
    { 323, 325, 1164, 5309 }, -- Hyoton: Tsurara
    { 326, 328, 1167, 5310 }, -- Huton: Kawahori-ogi
    { 329, 331, 1170, 5311 }, -- Doton: Makibishi
    { 332, 334, 1173, 5312 }, -- Raiton: Hiraishin
    { 335, 337, 1176, 5313 }, -- Suiton: Mizu-deppo
    { 338, 340, 1179, 5314 }, -- Utsusemi: Shihei
    { 341, 343, 1182, 5315 }, -- Jubaku: Jusatsu
    { 344, 346, 1185, 5316 }, -- Hojo: Kaginawa
    { 347, 349, 1188, 5317 }, -- Kurayami: Sairui-ran
    { 350, 352, 1191, 5318 }, -- Dokumori: Kodoku
    { 353, 354, 1194, 5319 }, -- Tonko: Shinobi-tabi
    { 318, 318, 2553, 5417 }, -- Monomi: Sanjaku-tenugui
}
local SHIHEI          = 1179
local TOOL_KEEP       = 12   -- a bag bought when it has fewer than this...
local SHIHEI_KEEP     = 30   -- ...Shihei: this
local TOOL_TRIP_BELOW = 10   -- Shihei this low: a trip to a Curio Moogle
local TOOL_CHECK_SEC  = 120
local TOOL_TRIP_RETRY = 60 * 60
local TOOLBAG_SIZE    = 99

local curioPrices = nil -- item -> price (Rhapsody in White's stock: ninjutsu tools + medicine)
local function curioPrice(itemId)
    if curioPrices == nil then
        curioPrices = {}
        local allStock = xi.shop and xi.shop.curioVendorMoogleStock
        local cats     = xi.shop and xi.shop.curio
        if allStock and cats then
            for _, cat in ipairs({ cats.ninjutsuTools, cats.medicine }) do
                for _, entry in ipairs(cat and allStock[cat] or {}) do
                    if entry[3] == xi.ki.RHAPSODY_IN_WHITE then
                        curioPrices[entry[1]] = entry[2]
                    end
                end
            end
        end
    end
    return curioPrices[itemId]
end

local STEALTH_ITEMS =
{
    { item = xi.item.POT_OF_SILENT_OIL,     name = 'Pot of Silent Oil',     keep = 12, endgameKeep = 16 },
    { item = xi.item.PINCH_OF_PRISM_POWDER, name = 'Pinch of Prism Powder', keep = 12, endgameKeep = 16 },
}

local function restockStealthItems(bot, charId, keepOverride, allowLowReserve, lsId)
    if bot:getMainLvl() < 10 then
        return false
    end
    local bought = false
    for _, s in ipairs(STEALTH_ITEMS) do
        local itemId = s.item
        local price  = itemId and (curioPrice(itemId) or 700)
        if itemId and price then
            local want = keepOverride or (bot:getMainLvl() >= 65 and s.endgameKeep or s.keep)
            local have = bot:getItemCount(itemId)
            local need = want - have
            if need > 0 then
                local gil     = bot:getGil()
                -- Always keep at least 2,000 gil in pocket for Home Point / Survival Guide travel warps.
                local reserve = allowLowReserve and 2000 or math.max(RESERVE_MIN, math.floor(gil * RESERVE_FRACTION))
                local spare   = math.max(0, gil - reserve)
                local totalCost = need * price
                local fromBank  = 0
                if lsId and lsId > 0 and spare < totalCost and xi.worldbots.lsbank and xi.worldbots.lsbank.fundRaidExpense then
                    fromBank = xi.worldbots.lsbank.fundRaidExpense(lsId, bot, totalCost - spare, 'raid stealth supplies')
                end
                local afford  = math.floor((spare + fromBank) / price)
                local count   = math.min(need, afford)
                if count > 0 and (have > 0 or bot:getFreeSlotsCount() > 0) then
                    local cost = count * price
                    local selfPay = math.max(0, cost - fromBank)
                    local bankRefund = math.max(0, fromBank - cost)
                    if bankRefund > 0 and xi.worldbots.lsbank and xi.worldbots.lsbank.addGil then
                        xi.worldbots.lsbank.addGil(lsId, bankRefund)
                    end
                    if selfPay > 0 then
                        bot:delGil(selfPay)
                    end
                    if bot:addItem(itemId, count) then
                        bought = true
                        xi.worldbots.log.event(bot, xi.worldbots.log.DETAIL, 'item', 'bought',
                            string.format('%s bought %dx %s for %d gil', bot:getName(), count, s.name, cost),
                            { item_id = itemId, count = count, price = cost })
                    else
                        if selfPay > 0 then
                            bot:addGil(selfPay)
                        end
                        if fromBank - bankRefund > 0 and xi.worldbots.lsbank and xi.worldbots.lsbank.addGil then
                            xi.worldbots.lsbank.addGil(lsId, fromBank - bankRefund)
                        end
                    end
                elseif fromBank > 0 and xi.worldbots.lsbank and xi.worldbots.lsbank.addGil then
                    xi.worldbots.lsbank.addGil(lsId, fromBank)
                end
            end
        end
    end
    return bought
end

-- Restock Silent Oil & Prism Powder before an endgame outing (at muster town).
function shop.restockStealth(bot, charId, now, keepCount, lsId)
    if bot == nil or bot:isEngaged() or bot:isDead() then
        return false
    end
    return restockStealthItems(bot, charId, keepCount or 12, true, lsId)
end

-- The tools of the ninjutsu it can cast now: { { tool, bag, keep, have } }.
function shop.ninjaTools(bot, charId)
    local castable = {}
    for _, spell in ipairs(GetBotSpells(charId) or {}) do
        castable[spell.id] = true
    end
    local out = {}
    for _, t in ipairs(NINJA_TOOLS) do
        for id = t[1], t[2] do
            if castable[id] then
                table.insert(out, { tool = t[3], bag = t[4], keep = t[3] == SHIHEI and SHIHEI_KEEP or TOOL_KEEP,
                                    have = bot:getItemCount(t[3]) })
                break
            end
        end
    end
    return out
end

-- In a Curio Moogle's town: ninja toolbags + Silent Oil / Prism Powder, gil allowing.
-- True if it bought any.
function shop.curioRestock(bot, charId, state, now)
    if CURIO_ZONES[bot:getZoneID()] == nil or now < (state.curioAt or 0) or bot:isEngaged() then
        return false
    end
    state.curioAt = now + TOOL_CHECK_SEC

    local bought = false
    for _, t in ipairs(shop.ninjaTools(bot, charId)) do
        local price = curioPrice(t.bag)
        if price and t.have < t.keep then
            local gil = bot:getGil()
            local reserve = math.max(RESERVE_MIN, math.floor(gil * RESERVE_FRACTION))
            if gil - price >= reserve and bot:getFreeSlotsCount() > 0 then
                bot:delGil(price)
                if bot:addItem(t.tool, TOOLBAG_SIZE) then
                    bought = true
                    local ok, item = pcall(GetItemByID, t.bag)
                    local name = (ok and item) and item:getName() or ('toolbag ' .. t.bag)
                    xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'item', 'bought',
                        string.format('%s bought a %s from the Curio Vendor Moogle for %d gil', bot:getName(),
                            xi.worldbots.log.humanName(name), price), { item_id = t.bag, price = price })
                else
                    bot:addGil(price) -- (no room after all)
                end
            end
        end
    end

    if restockStealthItems(bot, charId, nil, false) then
        bought = true
    end

    return bought
end

-- Its Shihei or stealth consumables running low and the gil to restock: the nearest
-- Curio Moogle's town it can reach (its own nation's first). nil = no trip.
function shop.wantsToolTrip(bot, charId, state, now)
    if now < (state.toolTripAt or 0) then
        return nil
    end
    local short = false
    for _, t in ipairs(shop.ninjaTools(bot, charId)) do
        if t.tool == SHIHEI and t.have < TOOL_TRIP_BELOW then
            short = curioPrice(t.bag) ~= nil and bot:getGil() >= curioPrice(t.bag) + RESERVE_MIN
        end
    end
    if not short and bot:getMainLvl() >= 50 then
        local oils    = xi.item.POT_OF_SILENT_OIL and bot:getItemCount(xi.item.POT_OF_SILENT_OIL) or 99
        local powders = xi.item.PINCH_OF_PRISM_POWDER and bot:getItemCount(xi.item.PINCH_OF_PRISM_POWDER) or 99
        if (oils < 2 or powders < 2) and bot:getGil() >= 700 * 6 + RESERVE_MIN then
            short = true
        end
    end
    if not short then
        return nil
    end
    state.toolTripAt = now + TOOL_TRIP_RETRY

    local here, nation = bot:getZoneID(), bot:getNation()
    local best, bestHops = nil, math.huge
    for zoneId, n in pairs(CURIO_ZONES) do
        local route = zoneId == here and { hops = 0 } or GetBotRouteNextLine(here, zoneId, charId)
        if route then
            local hops = (route.hops or 5) - ((n == nation) and 2 or 0)
            if hops < bestHops then
                best, bestHops = zoneId, hops
            end
        end
    end
    return best
end

return shop
