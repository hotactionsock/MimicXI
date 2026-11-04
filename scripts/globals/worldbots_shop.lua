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
local CONSUMABLE_VALUE    = 1       -- ...and consumables it's short of (worth a stop if passing)

-- What each vendor sold on its last visit, by NPC id: { { itemId, price }... }.
local stock = {}

-- Consumables kept in stock: item name, how many to keep, when.
local CONSUMABLES =
{
    { item = 'SILENT_OIL',   keep = 4,  minLevel = 10 },
    { item = 'PRISM_POWDER', keep = 4,  minLevel = 10 },
    { item = 'SHIHEI',       keep = 20, needsSpell = 'UTSUSEMI_ICHI' },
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
-- Auction House, which a trip visits first (worldbots_ah.lua).
shop.budget = budget

-- The cheapest price any vendor is known to sell an item for, learned from
-- every shop that opens - bots browsing, and players' shop visits too (the
-- hook below). nil = not seen in a shop yet. Bots price scrolls on the AH
-- under this, and won't pay more than it for one there.
local shopPrices = {}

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

-- Should the bot plan a shopping trip now?
function shop.wantsTrip(bot, state, now)
    if bot:getGil() < SHOP_MIN_GIL or now < (state.nextShopTripAt or 0) then
        return false
    end

    return state.lastShopLevel == nil or bot:getMainLvl() >= state.lastShopLevel + SHOP_LEVELS_BETWEEN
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

    -- 1. Spell scrolls it can use now.
    for _, item in ipairs(items) do
        if item.price <= budget(bot) and IsUsefulBotScroll(charId, item.itemId) then
            if BuyBotShopItem(charId, item.index, 1) then
                trip.bought = trip.bought + 1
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

    -- 3. Consumables, topped up to their stock level.
    for _, want in ipairs(CONSUMABLES) do
        local itemId = xi.item[want.item]
        local needed =
            itemId ~= nil and
            (want.minLevel == nil or bot:getMainLvl() >= want.minLevel) and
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

    state.lastShopLevel  = bot:getMainLvl()
    state.nextShopTripAt = now + SHOP_RETRY_SEC

    if trip and trip.bought > 0 then
        ManageBotInventory(charId) -- learn the scrolls
        xi.worldbots.magic.refresh(bot, charId, state, now, true)
        xi.worldbots.gear.plan(bot, charId, state)
        xi.worldbots.gear.base(bot, charId, state)
    end
end

return shop
