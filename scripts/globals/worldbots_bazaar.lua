-----------------------------------
-- xi.worldbots.bazaar - the augmented bazaar, for bots.
--
-- Augmented gear can't go on the Auction House; the bazaar is its market
-- (src/map/utils/botauction.cpp, world_bazaar_listings; the website's
-- bazaar page). On every Auction Counter visit (ah.visit), a bot:
--   1. takes down its own listings that sat too long (they come back by
--      delivery box, collected on the next visit);
--   2. lists augmented pieces it has no use for: its sponsor's Junk first
--      (priced to sell, a step cheaper each day it doesn't), then pieces it
--      has outgrown - never one it wears, plans in a set, has in a sponsor's
--      set, or its sponsor marked "Do not remove";
--   3. buys: its sponsor's requests first (WB_BZ<n>_L listing / _P max
--      price, written by the website), gil permitting, whether or not it
--      would choose the piece itself; then the best real upgrade for the
--      price, scored with its own augments (EvaluateBotBazaarItem), within
--      its AH purse - the same budget the Auction House draws on.
-- Every listing, sale, purchase and skipped request goes in its log.
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.bazaar = xi.worldbots.bazaar or {}

local bazaar = xi.worldbots.bazaar

local MAX_LISTINGS    = 5            -- its own open listings at once
local EXPIRE_SEC      = 3 * 86400    -- a listing comes down after this long
local JUNK_DISCOUNT   = 0.9          -- junk: this much of the estimate...
local JUNK_STEP       = 0.85         -- ...and a step cheaper per day unsold (relisted)
local JUNK_FLOOR      = 0.3          -- never below this share of the estimate
local OUTGROWN_LEVELS = 10           -- a piece this far below its level: no longer its own
local MIN_GAIN        = 1.0          -- a buy must improve a set at least this much...
local MAX_PURSE_SHARE = 0.6          -- ...and cost no more than this share of its purse
local REQUESTS        = 3            -- sponsor requests (WB_BZ1.._L / _P)

local function enabled()
    return ListBazaarItem ~= nil and GetBazaarListings ~= nil
end

local function jobCount(mask)
    local n = 0
    mask = mask or 0
    while mask > 0 do
        n = n + mask % 2
        mask = math.floor(mask / 2)
    end
    return n
end

-- How much an augment is wanted (augment id -> weight; 1 = a plain stat).
-- Unlisted: 1.
local AUGMENT_DESIRE =
{
    [354] = 10,                        -- Quadruple Attack
    [144] = 6,                         -- Triple Attack
    [49]  = 6,                         -- Haste
    [138] = 5,                         -- Refresh
    [143] = 4, [132] = 4,              -- Double Attack (and with Crit. hit rate)
    [327] = 4,                         -- Weapon skill damage
    [147] = 4,                         -- Treasure Hunter
    [328] = 3, [146] = 3, [142] = 3,   -- Crit. hit damage, Dual Wield, Store TP
    [140] = 3, [54] = 3, [55] = 3,     -- Fast Cast, Phys./Magic dmg. taken -
    [41]  = 2.5, [329] = 2.5, [133] = 2.5, -- Crit. hit rate, Cure potency, Mag.Atk.Bns.
    [137] = 2, [211] = 2, [362] = 2, [145] = 2, [320] = 2, [321] = 2, [80] = 2, [131] = 2,
    [68]  = 1.5, [69] = 1.5, [129] = 1.5, [130] = 1.5, [195] = 1.5, [141] = 1.5, [333] = 1.5,
    [17]  = 0.5, [19] = 0.5, [21] = 0.5, [78] = 0.5, [82] = 0.5, [79] = 0.6, [83] = 0.6,
    [31]  = 0.8, [37] = 0.8,
}
for id = 526, 549 do
    AUGMENT_DESIRE[id] = 0.5           -- stat trade-offs (one up, two down)
end

-- How scarce an augment is, from the Gold casket tiers (xi.caskets.
-- augmentTiers, modules/custom/lua/casket_augment_tiers.lua): 7 / the number
-- of tiers that can roll it, and its best roll anywhere. Worked out once.
local augmentRoll = nil
local function augmentInfo(id)
    if augmentRoll == nil then
        augmentRoll = {}
        for _, tier in pairs(xi.caskets and xi.caskets.augmentTiers or {}) do
            for _, entry in ipairs(tier.pool or {}) do
                local r = augmentRoll[entry.id] or { tiers = 0, best = 0 }
                r.tiers = r.tiers + 1
                r.best  = math.max(r.best, entry.max or 0)
                augmentRoll[entry.id] = r
            end
        end
    end
    local r = augmentRoll[id]
    if r == nil or r.tiers == 0 then
        return 1.5, nil -- (not a casket augment: count it as fairly scarce)
    end
    return 7 / r.tiers, r.best
end

-- What a piece's augments add, in multiples of the plain item's price: per
-- augment, desire x scarcity x (0.5 + how close it is to the best roll).
-- Quadruple Attack+3 (wanted 10, only the top three tiers roll it, the best
-- roll): 10 x 7/3 x 1.5 = 35 -> x13 its price; HP+5: about x1.15.
local function augmentPoints(augments)
    local points = 0
    for _, a in ipairs(augments or {}) do
        local scarcity, best = augmentInfo(a.id)
        local quality = best and best > 0 and math.min(1, (a.value or 1) / best) or 0.5
        points = points + (AUGMENT_DESIRE[a.id] or 1) * scarcity * (0.5 + quality)
    end
    return points
end

-- What a piece is worth (it: a GetBotAugmentedItems row):
--   * the plain item: the Auction House's estimate, x1.5 for being augmented,
--     never less than its level makes it;
--   * its augments: how scarce each is against how wanted (augmentPoints) -
--     x(1 + 0.35 per point); before the engine reported them, +20% each;
--   * breadth: how many jobs can use it (more buyers) - 0.75x for one job,
--     1.25x for twelve or more;
--   * desire: the bots who'd wear it (their job, its level to 12 above) -
--     0.8x with none, 1.4x with thirty or more - and less for every copy
--     already up for sale;
--   * the market: with two or more sales in the last fortnight, halfway to
--     what they went for.
local function estimate(it)
    local itemId, level = it.itemId, it.level or 1
    local base = 0
    if GetBotAuctionStartPrice then
        local p = GetBotAuctionStartPrice(itemId)
        base = p and p.single or 0
    end
    local value = math.max(base * 1.5, 500, level ^ 2 * 12)

    if it.augments and #it.augments > 0 then
        value = value * (1 + 0.35 * augmentPoints(it.augments))
    else
        value = value * (1 + 0.2 * (it.augCount or 1)) -- (until the engine reports them)
    end
    if it.jobs then
        value = value * (0.75 + 0.5 * math.min(1, jobCount(it.jobs) / 12))
    end

    local demand = GetBazaarDemand and GetBazaarDemand(itemId)
    if demand then
        value = value * (0.8 + 0.6 * math.min(1, (demand.wanters or 0) / 30))
        value = value / (1 + 0.15 * (demand.listed or 0))
        if (demand.sold or 0) >= 2 and (demand.avgPrice or 0) > 0 then
            value = 0.5 * value + 0.5 * demand.avgPrice
        end
    end

    return math.floor(math.max(100, value))
end

local function itemName(itemId)
    local item = GetItemByID(itemId)
    return item and xi.worldbots.log.humanName(item:getName()) or tostring(itemId)
end

-- Its own open listings.
local function ownListings(charId)
    local mine = {}
    for _, l in ipairs(GetBazaarListings(0, 1000) or {}) do
        if l.seller == charId then
            table.insert(mine, l)
        end
    end
    return mine
end

-- 1. Old listings come down (and junk goes back up cheaper, below).
local function review(charId, now, mine)
    local open = {}
    for _, l in ipairs(mine) do
        local age = now - l.listedAt
        if age >= EXPIRE_SEC or (l.junk and age >= 86400) then
            CloseBazaarListing(l.id, 3)
        else
            table.insert(open, l)
        end
    end
    return open
end

-- 2. What to sell, junk first.
local function sell(bot, charId, now, open)
    local slots = MAX_LISTINGS - #open
    if slots <= 0 then
        return 0
    end

    local level = bot:getMainLvl()
    local picks = {}
    for _, it in ipairs(GetBotAugmentedItems(charId) or {}) do
        local inUse = it.worn or it.planned or it.inSet or it.tag == 2
        if not inUse then
            if it.tag == 1 then
                table.insert(picks, { it = it, junk = true })
            elseif (it.level or 0) + OUTGROWN_LEVELS <= level then
                table.insert(picks, { it = it, junk = false })
            end
        end
    end
    table.sort(picks, function(a, b)
        if a.junk ~= b.junk then
            return a.junk
        end
        return (a.it.level or 0) > (b.it.level or 0)
    end)

    local listed = 0
    for _, pick in ipairs(picks) do
        if listed >= slots then
            break
        end
        local it    = pick.it
        local value = estimate(it)
        local price = value
        if pick.junk then
            -- A step cheaper for each day it already failed to sell.
            local tries = bot:getCharVar('[WB]BzTry_' .. it.itemId)
            price = math.floor(value * math.max(JUNK_FLOOR, JUNK_DISCOUNT * JUNK_STEP ^ tries))
            bot:setCharVar('[WB]BzTry_' .. it.itemId, tries + 1)
        end
        if ListBazaarItem(charId, it.location, it.slot, price, pick.junk) > 0 then
            listed = listed + 1
        end
    end
    return listed
end

-- Its AH purse, and what it can actually pay.
local function budget(bot, charId)
    local purse = GetBotAuctionPurse and GetBotAuctionPurse(charId) or 0
    return math.min(purse, bot:getGil())
end

local function spend(bot, charId, price)
    if AddBotAuctionPurse and xi.worldbots.ah then
        AddBotAuctionPurse(charId, -price, xi.worldbots.ah.purseCap(bot))
    end
end

-- 3a. Its sponsor's requests: a listing (WB_BZ<n>_L) up to a price (_P).
local function buyRequests(bot, charId)
    local open = {}
    for _, l in ipairs(GetBazaarListings(0, 1000) or {}) do
        open[l.id] = l
    end

    local bought = nil
    for n = 1, REQUESTS do
        local id  = bot:getCharVar('WB_BZ' .. n .. '_L')
        local max = bot:getCharVar('WB_BZ' .. n .. '_P')
        if id > 0 then
            local l = open[id]
            local reason = nil
            if l == nil then
                reason = 'gone'
            elseif l.price > max then
                reason = string.format('costs %d, over your limit of %d', l.price, max)
            elseif bot:getGil() < l.price then
                reason = string.format('short of gil (%d of %d)', bot:getGil(), l.price)
            elseif bot:getFreeSlotsCount() == 0 then
                reason = 'bags full'
            end

            if reason == nil and BuyBazaarItem(charId, id, max) > 0 then
                spend(bot, charId, l.price)
                bought = itemName(l.itemId)
                bot:setCharVar('WB_BZ' .. n .. '_L', 0)
                bot:setCharVar('WB_BZ' .. n .. '_P', 0)
                xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'campaign', 'bazaar_request',
                    string.format('%s bought %s at the augmented bazaar for their sponsor (%d gil)', bot:getName(), bought, l.price),
                    { listing = id, item_id = l.itemId, price = l.price })
            else
                reason = reason or "couldn't buy it"
                if reason == 'gone' then
                    bot:setCharVar('WB_BZ' .. n .. '_L', 0)
                    bot:setCharVar('WB_BZ' .. n .. '_P', 0)
                end
                -- (once a day per request, not every visit)
                local key = '[WB]BzSaid' .. n
                if bot:getCharVar(key) ~= id or os.time() >= bot:getCharVar(key .. 'At') then
                    bot:setCharVar(key, id)
                    bot:setCharVar(key .. 'At', os.time() + 86400)
                    xi.worldbots.log.event(bot, xi.worldbots.log.DETAIL, 'campaign', 'bazaar_request_wait',
                        string.format("%s didn't buy %s from the bazaar for their sponsor: %s", bot:getName(),
                            l and itemName(l.itemId) or 'a listing', reason),
                        { listing = id, reason = reason })
                end
            end
        end
    end
    return bought
end

-- 3b. The best upgrade for the price, within its purse.
local function buyUpgrade(bot, charId)
    if bot:getFreeSlotsCount() == 0 or EvaluateBotBazaarItem == nil then
        return nil
    end
    local cash = budget(bot, charId)
    local cap  = math.floor(cash * MAX_PURSE_SHARE)
    if cap <= 0 then
        return nil
    end

    local best, bestValue = nil, 0
    for _, l in ipairs(GetBazaarListings(0, 300) or {}) do
        if l.seller ~= charId and l.price <= cap then
            local gain = EvaluateBotBazaarItem(charId, l.id)
            if gain >= MIN_GAIN then
                local value = gain / math.max(1, l.price)
                if value > bestValue then
                    best, bestValue = l, value
                end
            end
        end
    end

    if best and BuyBazaarItem(charId, best.id, best.price) > 0 then
        spend(bot, charId, best.price)
        return itemName(best.itemId)
    end
    return nil
end

-- A sponsor's request it can carry out now: the listing still up, within its
-- price, and the gil to pay (ah.wantsTrip sends it to a counter for it).
function bazaar.wantsTrip(bot, charId)
    if not enabled() then
        return false
    end
    local open = nil
    for n = 1, REQUESTS do
        local id = bot:getCharVar('WB_BZ' .. n .. '_L')
        if id > 0 then
            if open == nil then
                open = {}
                for _, l in ipairs(GetBazaarListings(0, 1000) or {}) do
                    open[l.id] = l
                end
            end
            local l = open[id]
            if l and l.price <= bot:getCharVar('WB_BZ' .. n .. '_P') and bot:getGil() >= l.price then
                return true
            end
        end
    end
    return false
end

-- At the Auction Counter (ah.visit). Returns what it bought, if anything.
function bazaar.visit(bot, charId, state, now)
    if not enabled() or not xi.worldbots.isBot(charId) then
        return nil
    end

    local open = review(charId, now, ownListings(charId))
    sell(bot, charId, now, open)

    local bought = buyRequests(bot, charId) or buyUpgrade(bot, charId)
    if bought and state then
        state.nextInventoryCheckAt = now -- (worn at the next gear check)
    end
    return bought
end

-- A shopping trip's junk stop (ah.sortJunk): just the junk listings.
function bazaar.sellJunk(bot, charId, now)
    if not enabled() then
        return 0
    end
    return sell(bot, charId, now, review(charId, now, ownListings(charId)))
end

return bazaar
