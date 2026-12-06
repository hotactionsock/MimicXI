-----------------------------------
-- xi.worldbots.ah - the Auction House (Phase 6b-AH).
--
-- Every hour or two a bot (level 10+, not hired) goes to an Auction Counter in
-- its home city and:
--   1. collects what the AH sent it: sale gil (into its AH purse) and
--      listings that expired unsold (back into its bags, one more "fail")
--   2. looks over its listings: one that has sat a day or more and been
--      undercut comes down (another "fail") to be priced again
--   3. fills its free listing slots (7 at most, as for players) with what's
--      most worth selling
--   4. maybe buys one gear upgrade for the job it's levelling
-- All through the real AH handler (botauction.h): fees, the 7-listing limit,
-- the cheapest listing selling first - exactly as for players.
--
-- What it sells (GetBotAuctionCandidates): never Rare/Ex items; gear for the
-- job it's levelling is kept for levelling (a duplicate copy is fair game);
-- scrolls one of its jobs could still learn are kept; nor the consumables it
-- buys from vendors itself (selling those would turn vendor gil into AH gil).
--
-- Priority: expected price x demand (recent sales against current supply),
-- halved for every recent time it failed to sell. Fails fade a day at a time,
-- so an item drops down the list and comes back later. A common drop that
-- keeps failing is given up: vendored on its next vendor visit, or tossed if
-- it's worth next to nothing.
--
-- Keeping the economy sane:
--   * Closed purse. Bots live on their own gil (a starting purse, then what
--     they earn); AH spending is further limited by a purse kept apart
--     (world_bots.ah_purse): credited only by AH sales and vendor sales
--     of loot - the same faucets a player has - and capped by level. AH buys
--     must fit in it. Bots can only put back into the market what the market
--     and their own loot gave them.
--   * Anchored prices. A reference price is the server owner's manual price
--     (world_bot_ah_prices, !worldbot ahprice) if set, else the median of
--     recent sales, else a starting estimate (botauction.h: gear by level and
--     how many jobs wear it, other drops by farming effort, the rest by vendor
--     price). Items set to "off" are never listed. Listings
--     stay within [floor, ceiling] around it: a bot undercuts the cheapest
--     listing by 1-5%, but never below the floor (no race to the bottom, never
--     below what a vendor pays) and never above the ceiling (no runaway
--     prices). If the market is already below its floor it waits.
--   * Supply caps. A bot won't add to an item that already has plenty
--     listed, or that other bots already list heavily, or that it lists itself.
--   * Needs only. Bots buy gear upgrades for their own job and level - at most
--     one per visit, never more than half the purse, never well above the
--     going rate. No speculation, no flipping.
--
-- map.WORLDBOTS_AH = false turns it off.
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.ah = xi.worldbots.ah or {}

local ah = xi.worldbots.ah

-- (the crafters' order board - loaded here too, so it's there before a restart)
if xi.worldbots.orders == nil or xi.worldbots.orders.visit == nil then
    pcall(require, 'scripts/globals/worldbots_orders')
end

local AH_MIN_LEVEL       = 10
local VISIT_MIN_SEC      = 60 * 60      -- between AH trips
local VISIT_MAX_SEC      = 2 * 60 * 60
local FIRST_VISIT_MIN    = 10 * 60      -- first trip after it's first seen
local FIRST_VISIT_MAX    = 30 * 60
-- Open listings at once: map.WORLDBOTS_AH_LIST_LIMIT (bots are the market -
-- more than a player's 7; the AH handler enforces the same number).
local MAX_LISTINGS       = (xi.settings.map and xi.settings.map.WORLDBOTS_AH_LIST_LIMIT) or 15
local STALE_SEC          = 24 * 60 * 60 -- an undercut listing older than this comes down
local DAY_SEC            = 24 * 60 * 60

-- Pricing
local MIN_SINGLE_PRICE   = 100          -- never list a single below this...
local SCROLL_UNDER_SHOP_MIN = 0.80      -- scrolls: list at 80-92% of the cheapest vendor's price...
local SCROLL_UNDER_SHOP_MAX = 0.92
local SCROLL_FLOOR_OVER_VENDOR = 1.05   -- ...but not below what a vendor would pay (plus a little)
local MIN_STACK_PRICE    = 300          -- ...or a stack below this
local HISTORY_TRUSTED    = 3            -- sales needed to trust the median alone
local FLOOR_OF_REFERENCE = 0.7
local CEILING_OF_REF     = 1.3
local FLOOR_OVER_VENDOR  = 1.1          -- never below what a vendor pays, plus a little
local UNDERCUT_MIN       = 0.01
local UNDERCUT_MAX       = 0.05

-- Supply
local SUPPLY_CAP_SINGLE  = 8            -- don't add to an item with this many listed...
local SUPPLY_CAP_STACK   = 5
local BOT_SHARE_CAP      = 4            -- ...or that bots already list this many of

-- Commodities - the elemental crystals - sell in volume (every crafter burns
-- through them), so they get far looser caps: up to this many stacks on the
-- market from players and bots, this many from bots in all, and up to two
-- stacks from one bot. A crafter keeps CRAFTER_KEEPS_STACKS stacks of each
-- crystal for its own synths and sells the rest.
local COMMODITY = {}
for id = 4096, 4103 do
    COMMODITY[id] = true
end
local COMMODITY_CAP_STACK  = 20
local COMMODITY_BOT_CAP    = 18
local COMMODITY_PER_BOT    = 3
local CRAFTER_KEEPS_STACKS = 2

-- Supply and demand (2026-11-26: "bots should also be able to dictate the
-- economy... items should fluctuate as need and demand dictate including
-- materials"): the going rate is moved by how fast an item sells against how
-- much is up - (sales this week + 1) / (listed + 1), to the DEMAND_EXPONENT -
-- within [DEMAND_MIN, DEMAND_MAX]; each recent time it failed to sell takes a
-- little more off; it only undercuts when someone else is selling it too;
-- and crafted goods never go below what they cost to make, plus a margin.
local DEMAND_EXPONENT    = 0.25
local DEMAND_MIN         = 0.75
local DEMAND_MAX         = 1.4
local FAIL_DISCOUNT      = 0.92         -- x this per recent fail
local CRAFT_MARGIN       = 1.15         -- crafted: at least materials x this

-- Failing to sell
local GIVE_UP_FAILS      = 3
local COMMON_REF_OVER_VENDOR = 2        -- "common": worth at most this x vendor price...
local COMMON_MAX_PRICE   = 1000         -- ...or under this, with no sales in a week

-- Buying
local PURSE_BASE         = 20000
local PURSE_PER_LEVEL    = 3000
local BUY_PURSE_SHARE    = 0.5          -- never spend more than this share of the purse at once
local BUY_OVER_REFERENCE = 1.15         -- never pay more than this x the going rate

-- AH fee, as auctionutils charges it (map settings).
local function auctionFee(price, stack)
    local map  = xi.settings.map or {}
    local base = stack and (map.AH_BASE_FEE_STACKS or 4) or (map.AH_BASE_FEE_SINGLE or 1)
    local rate = stack and (map.AH_TAX_RATE_STACKS or 0.5) or (map.AH_TAX_RATE_SINGLE or 1.0)
    return math.min(math.floor(base + price * rate / 100), map.AH_MAX_FEE or 10000)
end

local function enabled()
    local map = xi.settings and xi.settings.map
    return map == nil or map.WORLDBOTS_AH ~= false
end

function ah.purseCap(bot)
    return PURSE_BASE + PURSE_PER_LEVEL * bot:getMainLvl()
end

-- Vendor sales of loot add to the AH purse (the same faucet a player has).
function ah.creditVendorSale(bot, charId, gil)
    if gil > 0 then
        AddBotAuctionPurse(charId, gil, ah.purseCap(bot))
    end
end

-- Recent fails count, a day's grace taking one off.
local function effectiveFails(fail, now)
    if fail == nil then
        return 0
    end

    return math.max(0, fail.fails - math.floor((now - fail.lastFail) / DAY_SEC))
end

-- The going rate for one (or a stack): the server owner's manual price if
-- there is one, else the market's recent sales, else the starting estimate
-- (GetBotAuctionStartPrice - by gear level, farming effort or vendor price).
-- Returns the price and whether it's a manual one.
local function referencePrice(market, start, stack)
    local estimate = stack and start.stacks or start.single
    if stack and start.manualStacks or not stack and start.manualSingle then
        return estimate, true
    end

    -- (the seeded history - sql/auction_house.sql - is a better start than
    -- the estimate, until real sales say otherwise)
    if (market.seedMedian or 0) > 0 then
        estimate = market.seedMedian
    end
    estimate = math.max(estimate, stack and MIN_STACK_PRICE or MIN_SINGLE_PRICE)
    if market.historyCount >= HISTORY_TRUSTED then
        return market.median, false
    elseif market.historyCount > 0 then
        return math.floor((market.median + estimate) / 2), false
    end

    return estimate, false
end

local function priceBand(market, reference, stack)
    local minimum = stack and MIN_STACK_PRICE or MIN_SINGLE_PRICE
    local floor   = math.max(minimum, math.ceil(market.vendorPrice * FLOOR_OVER_VENDOR), math.floor(reference * FLOOR_OF_REFERENCE))
    local ceiling = math.max(floor, math.floor(reference * CEILING_OF_REF))
    return floor, ceiling
end

-- The going rate moved by supply and demand (see DEMAND_*), and down a
-- little for each recent fail.
local function demandFactor(market)
    local ratio = (market.sales7d + 1) / (market.listings + 1)
    return math.max(DEMAND_MIN, math.min(DEMAND_MAX, ratio ^ DEMAND_EXPONENT))
end

-- What to ask: the going rate as demand moves it - undercutting the cheapest
-- listing only when others are selling it too - within the band; never below
-- costFloor (a crafted item's materials). nil = the market is below its floor
-- right now; wait.
local function askingPrice(market, reference, stack, failCount, costFloor)
    local moved = math.floor(reference * demandFactor(market) * FAIL_DISCOUNT ^ math.min(failCount or 0, 4))
    local floor, ceiling = priceBand(market, moved, stack)
    if costFloor and costFloor > floor then
        floor   = costFloor
        ceiling = math.max(ceiling, floor)
    end
    local target = moved

    if market.lowest > 0 and not market.lowestIsMine and market.listings > 0 then
        local undercut = math.max(1, math.floor(market.lowest * math.randomFloat(UNDERCUT_MIN, UNDERCUT_MAX)))
        target = math.min(target, market.lowest - undercut)
    end

    if target < floor then
        return nil
    end

    return math.min(target, ceiling)
end

-- A scroll's asking price: under what vendors sell it for, so players and bots
-- buy it here first - undercutting the cheapest listing too - but never below
-- what a vendor would pay for it (selling it there would beat that). Falls
-- back to the normal rules when no vendor is known to sell it. nil = wait.
local function scrollPrice(market, c, reference)
    local shopPrice = xi.worldbots.shop.knownShopPrice(c.itemId)
    if shopPrice == nil then
        return askingPrice(market, reference, c.stack)
    end

    local vendorPays = c.stack and market.vendorPrice or math.floor(c.vendorPrice / math.max(1, c.quantity))
    local floor      = math.max(1, math.ceil(vendorPays * SCROLL_FLOOR_OVER_VENDOR))
    local target     = math.floor(shopPrice * math.randomFloat(SCROLL_UNDER_SHOP_MIN, SCROLL_UNDER_SHOP_MAX))

    if market.lowest > 0 and not market.lowestIsMine then
        local undercut = math.max(1, math.floor(market.lowest * math.randomFloat(UNDERCUT_MIN, UNDERCUT_MAX)))
        target = math.min(target, market.lowest - undercut)
    end

    if target < floor then
        return nil
    end

    return target
end

-- A cheap, plentiful thing nobody's buying: an easy drop from ordinary mobs,
-- or worth little more than a vendor pays, or cheap and not selling at all.
local function isCommon(market, start, reference)
    if
        start.commonDrop or
        (market.vendorPrice > 0 and reference <= market.vendorPrice * COMMON_REF_OVER_VENDOR)
    then
        return true
    end

    return market.sales7d == 0 and reference < COMMON_MAX_PRICE
end

-- Items it buys from vendors for itself: never resold on the AH.
local function vendorStock()
    local ids = {}
    for _, id in ipairs(xi.worldbots.shop.consumableIds and xi.worldbots.shop.consumableIds() or {}) do
        ids[id] = true
    end

    return ids
end

-- Should the bot plan an AH trip now?
-- Its sponsor's buy orders (the gear planner's "Prioritise": sponsors.py
-- 'buy'): up to BUY_ORDERS pieces, each with the most it may pay -
-- WB_S_BUY<n>_ITEM / WB_S_BUY<n>_MAX. Bought at its next Auction House visit
-- when one is listed at or under that and it can afford it; an order it can
-- afford sends it there (at most every BUY_TRIP_SEC).
local BUY_ORDERS   = 3
local BUY_TRIP_SEC = 10 * 60

-- Its sponsor's orders first (WB_S_BUY), then its own upgrade plan's
-- (WB_A_BUY: tools/web_creator/upgrade_planner.py - same shape).
local function buyOrders(bot)
    local out = {}
    for _, prefix in ipairs({ 'WB_S_BUY', 'WB_A_BUY' }) do
        for n = 1, BUY_ORDERS do
            local itemId = bot:getCharVar(prefix .. n .. '_ITEM')
            if itemId > 0 then
                table.insert(out, { n = n, prefix = prefix, own = prefix == 'WB_A_BUY', itemId = itemId,
                                    max = bot:getCharVar(prefix .. n .. '_MAX') })
            end
        end
    end
    return out
end

local function fillBuyOrders(bot, charId)
    local got = nil
    for _, order in ipairs(buyOrders(bot)) do
        if bot:hasItem(order.itemId) then
            bot:setCharVar(order.prefix .. order.n .. '_ITEM', 0) -- (got it some other way)
            bot:setCharVar(order.prefix .. order.n .. '_MAX', 0)
        else
            -- (its own orders: only out of what it can spare - shop.budget keeps a reserve)
            local purse = order.own and xi.worldbots.shop.budget(bot) or bot:getGil()
            local limit = math.min(order.max > 0 and order.max or purse, purse)
            local paid  = limit > 0 and BuyBotAuctionItem(charId, order.itemId, false, limit) or 0
            if paid > 0 then
                bot:setCharVar(order.prefix .. order.n .. '_ITEM', 0)
                bot:setCharVar(order.prefix .. order.n .. '_MAX', 0)
                local name = GetItemByID(order.itemId) and GetItemByID(order.itemId):getName() or tostring(order.itemId)
                name = string.gsub(name, '_', ' ')
                xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'item', order.own and 'upgrade_buy' or 'sponsor_buy',
                    order.own and string.format('%s bought %s on the auction house for %d gil - an upgrade it had its eye on', bot:getName(), name, paid)
                        or string.format('%s bought %s on the auction house for %d gil, as its sponsor asked', bot:getName(), name, paid),
                    { item_id = order.itemId, price = paid })
                ManageBotInventory(charId) -- wear it now
                got = name
            end
        end
    end
    return got
end

function ah.wantsTrip(bot, charId, state, now)
    if
        not enabled() or
        bot:getMainLvl() < AH_MIN_LEVEL or
        xi.worldbots.hire.isHired(state)
    then
        return false
    end

    -- Its sponsor asked it to buy a bazaar piece it can afford: go now - at
    -- most every ten minutes, so one it can't finish doesn't keep it walking.
    local bazaar = xi.worldbots.bazaar
    if bazaar and bazaar.wantsTrip and now >= (state.bazaarTripAt or 0) and bazaar.wantsTrip(bot, charId) then
        state.bazaarTripAt = now + 600
        return true
    end

    -- A buy order it can afford: go and see if it's listed.
    if now >= (state.buyOrderTripAt or 0) then
        for _, order in ipairs(buyOrders(bot)) do
            if not bot:hasItem(order.itemId) and bot:getGil() > 0 then
                state.buyOrderTripAt = now + BUY_TRIP_SEC
                return true
            end
        end
    end

    if state.nextAHAt == nil then
        state.nextAHAt = now + math.random(FIRST_VISIT_MIN, FIRST_VISIT_MAX)
        return false
    end

    if now < state.nextAHAt then
        return false
    end

    state.nextAHAt = now + math.random(VISIT_MIN_SEC, VISIT_MAX_SEC)

    -- Something to do there: listings to look after, things to sell - or a
    -- shooter with nothing to shoot that no vendor can serve (ah.buyRanged).
    local gear = xi.worldbots.gear
    if gear.needsRanged then
        local short, vendorBest = gear.needsRanged(bot, charId)
        if short and vendorBest == nil then
            return true
        end
    end

    -- ...or a shooter nearly out of ammo: bullets are sold by only two
    -- vendors in the world, so a Corsair stocks up here (ah.buyAmmo).
    local rng = xi.worldbots.ranged
    if rng and state and rng.lowOnAmmo(bot, charId, state, now) then
        return true
    end

    return #GetBotAuctionListings(charId) > 0 or #GetBotAuctionCandidates(charId) > 0
end

-- A town with an Auction Counter to go to: the nearest (worldbots.lua
-- nearestTown - Jeuno, its own nation's cities...), else nil. hasCounter(zoneId) tells.
function ah.tripZone(bot, zoneId, hasCounter)
    if hasCounter(zoneId) then
        return zoneId
    end

    local home = xi.worldbots.nearestTown and xi.worldbots.nearestTown(bot, bot:getID(), zoneId, 'ah') or GetBotHomeZone(bot:getNation(), zoneId)
    if home ~= 0 and hasCounter(home) then
        return home
    end

    return nil
end

-- 1. What the AH sent: sale gil (into the bot's gil, as for a player, and
-- counted in the purse), expired listings back.
local function collect(bot, charId, now)
    local deliveries = CollectBotDeliveries(charId)
    if deliveries.gil > 0 then
        bot:addGil(deliveries.gil)
        AddBotAuctionPurse(charId, deliveries.gil, ah.purseCap(bot))
    end

    for _, sale in ipairs(deliveries.sold) do
        ClearBotAuctionFail(charId, sale.itemId)
    end

    for _, itemId in ipairs(deliveries.returned) do
        NoteBotAuctionFail(charId, itemId)
    end

    return deliveries
end

-- 2. Listings that sat a day and got undercut come down to be priced again.
local function review(charId, now)
    local listings = GetBotAuctionListings(charId)
    local active   = #listings

    for _, listing in ipairs(listings) do
        if now - listing.listedAt >= STALE_SEC then
            local market = GetBotAuctionMarket(charId, listing.itemId, listing.stack)
            if
                market.lowest > 0 and
                market.lowest < listing.price and
                CancelBotAuction(charId, listing.itemId, listing.stack, listing.price)
            then
                NoteBotAuctionFail(charId, listing.itemId)
                active = active - 1
            end
        end
    end

    return active
end

-- 3. Fill free listing slots with what's most worth selling.
-- Room on the market for one more of this? Ordinary items: none of its own
-- up, and few listed by anyone. Crystals: looser (COMMODITY caps), keeping a
-- crafter's own supply back.
local function withinSupply(bot, charId, c, market)
    if COMMODITY[c.itemId] and c.stack then
        if xi.worldbots.craft and xi.worldbots.craft.mainCraft(bot) then
            local held = (GetBotInventoryCounts(charId)[c.itemId] or 0)
            if held <= CRAFTER_KEEPS_STACKS * 12 then
                return false
            end
        end
        return market.mine < COMMODITY_PER_BOT and market.listings < COMMODITY_CAP_STACK and market.botListings < COMMODITY_BOT_CAP
    end

    return market.mine == 0 and
        market.listings < (c.stack and SUPPLY_CAP_STACK or SUPPLY_CAP_SINGLE) and
        market.botListings < BOT_SHARE_CAP
end

-- Junk its sponsor wants gone goes to a vendor instead of waiting for the AH.
local function junkToVendor(bot, charId, c, why)
    ReleaseBotKeptItem(charId, c.itemId)
    xi.worldbots.log.event(bot, xi.worldbots.log.DETAIL, 'item', 'junk_vendor',
        string.format('%s set %s aside for a vendor (%s)', bot:getName(), c.name, why),
        { item_id = c.itemId, item = c.name })
end

-- onlyJunk: just its sponsor's junk (a shopping trip's stop - ah.sortJunk).
local function list(bot, charId, now, freeSlots, onlyJunk)
    -- Listings full: its sponsor's junk can't wait for a slot - vendor it all.
    if freeSlots <= 0 then
        for _, c in ipairs(GetBotAuctionCandidates(charId)) do
            if c.junk then
                junkToVendor(bot, charId, c, 'its auction listings are full')
            end
        end

        return 0
    end

    local fails   = GetBotAuctionFails(charId)
    local exclude = vendorStock()
    local scored  = {}
    local seen    = {}

    -- The item an NM campaign is hunting: kept, not sold.
    local hunt = xi.worldbots.campaign and xi.worldbots.campaign.get(bot)
    if hunt and hunt.item and hunt.item > 0 then
        exclude[hunt.item] = true
    end

    -- Made for someone's order (worldbots_orders.lua): not for sale.
    if xi.worldbots.orders then
        for _, o in ipairs(xi.worldbots.orders.list()) do
            if o.claimedBy == charId then
                exclude[o.itemId] = true
            end
        end
    end

    -- A crafter's own materials (2026-11-26): loot its main craft will use
    -- soon stays in its bag (worldbots_craft.lua keepsMaterial).
    local C = xi.worldbots.craft
    if C and C.keepsMaterial and C.mainCraft(bot) then
        local counts = GetBotInventoryCounts(charId)
        for _, c in ipairs(GetBotAuctionCandidates(charId)) do
            if not c.junk and C.keepsMaterial(bot, charId, c.itemId, counts[c.itemId]) then
                exclude[c.itemId] = true
            end
        end
    end

    for _, c in ipairs(GetBotAuctionCandidates(charId)) do
        if onlyJunk and not c.junk then
            goto continue
        end

        local key = c.itemId * 2 + (c.stack and 1 or 0)
        -- (An item the server owner set to "off" is never listed.)
        local start = not exclude[c.itemId] and not seen[key] and GetBotAuctionStartPrice(c.itemId) or nil
        if c.junk and not seen[key] and (start == nil or not start.allow) then
            junkToVendor(bot, charId, c, "it can't go on the auction house")
        elseif start and start.allow then
            seen[key] = true

            local market            = GetBotAuctionMarket(charId, c.itemId, c.stack)
            local reference, manual = referencePrice(market, start, c.stack)
            local failCount         = effectiveFails(fails[c.itemId], now)

            if
                failCount >= GIVE_UP_FAILS and
                not manual and
                isCommon(market, start, reference)
            then
                -- A common drop that won't sell: give up - vendor or toss it.
                ReleaseBotKeptItem(charId, c.itemId)
                xi.worldbots.log.event(bot, xi.worldbots.log.DETAIL, 'item', 'ah_gave_up',
                    string.format('%s gave up selling %s on the auction house', bot:getName(), c.name),
                    { item_id = c.itemId, item = c.name })
            elseif c.junk and not withinSupply(bot, charId, c, market) then
                junkToVendor(bot, charId, c, 'the auction house has plenty of it')
            elseif
                withinSupply(bot, charId, c, market)
            then
                -- (what it crafted: never below its materials, plus a margin)
                local made = xi.worldbots.craft and xi.worldbots.craft.isMade(charId, c.itemId) and xi.worldbots.craft.costOf and
                    xi.worldbots.craft.costOf(bot, c.itemId) or 0
                local costFloor = made > 0 and math.floor(made * (c.stack and (c.quantity or 1) or 1) * CRAFT_MARGIN) or nil
                local price = c.scroll and scrollPrice(market, c, reference) or
                    (not c.scroll and askingPrice(market, reference, c.stack, failCount, costFloor))
                -- Its sponsor's junk: the AH only if it nets more than a vendor pays.
                if c.junk and (not price or price - auctionFee(price, c.stack) <= c.vendorPrice) then
                    junkToVendor(bot, charId, c, 'a vendor pays more')
                    price = nil
                end

                if price then
                    local demand = (1 + market.sales7d) / (1 + market.listings)
                    -- What it crafted itself is what it's there to sell (worldbots_craft.lua).
                    local crafted = xi.worldbots.craft and xi.worldbots.craft.isMade(charId, c.itemId) and 3 or 1
                    -- Junk first: its sponsor wants it gone.
                    local junk = c.junk and 4 or 1
                    table.insert(scored, { c = c, price = price, score = price * demand * crafted * junk * 0.5 ^ failCount })
                end
            end
        end

        ::continue::
    end

    table.sort(scored, function(a, b)
        return a.score > b.score
    end)

    local listed = 0
    for _, pick in ipairs(scored) do
        if listed >= freeSlots then
            break
        end

        if ListBotAuctionItem(charId, pick.c.location, pick.c.slot, pick.price, pick.c.stack) then
            listed = listed + 1
            -- The fee is a sink: it comes out of the purse.
            AddBotAuctionPurse(charId, -auctionFee(pick.price, pick.c.stack), ah.purseCap(bot))
        end
    end

    return listed
end

-- 4. Maybe one gear upgrade for the job it's levelling, at a fair price.
-- Spell scrolls it can learn now, from the AH first: never paying more than a
-- vendor would charge (or the going rate +15% when no vendor sells it). Learned
-- straight away. Returns how many it bought.
function ah.buyScrolls(bot, charId, state)
    if not enabled() then
        return 0
    end

    local prio = xi.worldbots.shop.priorityScrolls and xi.worldbots.shop.priorityScrolls(bot) or {}
    local maxBudget = math.max(0, bot:getGil() - 100)
    local scrolls = FindBotAuctionScrolls(charId, maxBudget) or {}
    -- Sponsor-pinned priority scrolls first, then core spells, then everything else.
    table.sort(scrolls, function(a, b)
        local pa, pb = prio[a.itemId] ~= nil, prio[b.itemId] ~= nil
        if pa ~= pb then
            return pa
        end
        local ca = xi.worldbots.shop.coreScroll and xi.worldbots.shop.coreScroll(a.itemId) or false
        local cb = xi.worldbots.shop.coreScroll and xi.worldbots.shop.coreScroll(b.itemId) or false
        if ca ~= cb then
            return ca
        end
        return false
    end)

    local bought = 0
    for _, s in ipairs(scrolls) do
        local isPrio = prio[s.itemId] ~= nil
        local isCore = xi.worldbots.shop.coreScroll and xi.worldbots.shop.coreScroll(s.itemId) or false
        local money = (isPrio or isCore) and math.max(0, bot:getGil() - 100) or xi.worldbots.shop.budget(bot)
        if money <= 0 then
            if not isPrio then
                break
            end
        else
            local shopPrice = xi.worldbots.shop.knownShopPrice(s.itemId)
            local limit
            if shopPrice then
                limit = isPrio and math.floor(shopPrice * 1.15) or shopPrice
            else
                local market = GetBotAuctionMarket(charId, s.itemId, false)
                local mult = isPrio and 1.35 or BUY_OVER_REFERENCE
                limit = math.floor(referencePrice(market, GetBotAuctionStartPrice(s.itemId), false) * mult)
            end

            limit = math.min(limit, money)
            if s.price <= limit and IsUsefulBotScroll(charId, s.itemId) and BuyBotAuctionItem(charId, s.itemId, false, limit) > 0 then
                bought = bought + 1
            end
        end
    end

    if bought > 0 then
        ManageBotInventory(charId) -- learn them
        if xi.worldbots.shop.clearLearnedPriorityScrolls then
            xi.worldbots.shop.clearLearnedPriorityScrolls(bot, charId)
        end
        if state then
            xi.worldbots.magic.refresh(bot, charId, state, GetSystemTime(), true)
        end
    end

    return bought
end

-- Gear upgrades from the AH, paid from the bot's own gil (the same budget as a
-- vendor trip - worldbots_shop.lua - keeping a reserve). Biggest gain first,
-- never above the going rate (+15%), and each one is put on straight away so
-- the next pick - here or at a vendor after - is judged against it. Returns
-- how many it bought and the last one's name.
local MAX_UPGRADES_PER_VISIT = 4

function ah.buyUpgrades(bot, charId, state)
    if not enabled() then
        return 0, nil
    end

    local bought, lastName = 0, nil
    while bought < MAX_UPGRADES_PER_VISIT do
        local money = xi.worldbots.shop.budget(bot)
        if money <= 0 then
            break
        end

        local got = false
        for _, upgrade in ipairs(FindBotAuctionUpgrades(charId, money)) do
            local market    = GetBotAuctionMarket(charId, upgrade.itemId, false)
            local reference = referencePrice(market, GetBotAuctionStartPrice(upgrade.itemId), false)
            local limit     = math.min(money, math.floor(reference * BUY_OVER_REFERENCE))

            local paid = BuyBotAuctionItem(charId, upgrade.itemId, false, limit)
            if paid > 0 then
                bought, lastName, got = bought + 1, upgrade.name, true
                ManageBotInventory(charId) -- wear it now
                if state then
                    xi.worldbots.gear.plan(bot, charId, state)
                end

                break
            end
        end

        if not got then
            break
        end
    end

    return bought, lastName
end

-- A shooter (RNG, COR) with nothing to shoot that no vendor can serve - a
-- Corsair, mostly: few vendor guns are theirs - buys the best bow, crossbow
-- or gun it can use from the Auction House (worldbots_vendor_ranged.lua
-- rangedWeapons: every one up to 75). Ammo follows on its next shopping trip
-- (worldbots_ranged.lua lowOnAmmo). Returns its name, or nil.
local RANGED_TRIES = 8 -- listings looked at per visit

function ah.buyRanged(bot, charId, state)
    local gear = xi.worldbots.gear
    if not enabled() or gear.needsRanged == nil or xi.worldbots.rangedWeapons == nil then
        return nil
    end

    local short, vendorBest = gear.needsRanged(bot, charId)
    if not short or vendorBest ~= nil then
        return nil -- fine, or a vendor sells one (gear.orderRanged)
    end

    local job, level = bot:getMainJob(), bot:getMainLvl()
    local bitOf = bit.lshift(1, job - 1)
    local list = {}
    for _, skillList in pairs(xi.worldbots.rangedWeapons) do
        for _, entry in ipairs(skillList) do
            local itemId = xi.item[entry.item]
            if itemId and entry.level <= level and bit.band(entry.jobs, bitOf) ~= 0 then
                table.insert(list, { itemId = itemId, level = entry.level, name = entry.item })
            end
        end
    end

    table.sort(list, function(a, b)
        return a.level > b.level
    end)

    local money = xi.worldbots.shop.budget(bot)
    for i = 1, math.min(#list, RANGED_TRIES) do
        local w = list[i]
        if money <= 0 then
            break
        end

        local market    = GetBotAuctionMarket(charId, w.itemId, false)
        local reference = referencePrice(market, GetBotAuctionStartPrice(w.itemId), false)
        local limit     = math.min(money, reference > 0 and math.floor(reference * BUY_OVER_REFERENCE) or money)
        if BuyBotAuctionItem(charId, w.itemId, false, limit) > 0 then
            ManageBotInventory(charId)
            if state then
                gear.plan(bot, charId, state)
                if xi.worldbots.ranged then
                    xi.worldbots.ranged.forget(state)
                end
            end

            return (w.name:lower():gsub('_', ' '))
        end
    end

    return nil
end

-- A shooter (RNG, COR) running low on ammo: a stack of the best ammo that
-- fits its bow, crossbow or gun (IsBotAmmoFor checks level, job and fit),
-- best first. Plain-damage ammo only. Returns its name, or nil.
local AMMO_BEST_FIRST =
{
    'STEEL_BULLET', 'KABURA_ARROW', 'CORSAIR_BULLET', 'DEMON_ARROW', 'DARKSTEEL_BOLT',
    'IRON_BULLET', 'SILVER_BULLET', { 'PLATINUM_ARROW', 17334 }, { 'BODKIN_ARROW', 18178 }, 'MYTHRIL_BOLT',
    { 'GOLD_ARROW', 17317 }, { 'PAKTONG_BULLET', 19228 }, 'SPARTAN_BULLET', 'HOLY_BOLT', 'HORN_ARROW',
    'SILVER_ARROW', 'BULLET', 'IRON_ARROW', { 'TIN_BULLET', 19229 }, 'BONE_ARROW',
    'BRONZE_BULLET', 'BRONZE_BOLT', 'CROSSBOW_BOLT', 'STONE_ARROW', 'WOODEN_ARROW',
}
local AMMO_TRIES = 4 -- kinds priced per visit
-- (a { name, itemId } pair where xi.item has no name for it)

function ah.buyAmmo(bot, charId, state)
    local rng = xi.worldbots.ranged
    if not enabled() or rng == nil or IsBotAmmoFor == nil or state == nil then
        return nil
    end

    local now = GetSystemTime()
    if not rng.lowOnAmmo(bot, charId, state, now) then
        return nil
    end

    local money = xi.worldbots.shop.budget(bot)
    local tried = 0
    for _, entry in ipairs(AMMO_BEST_FIRST) do
        if money <= 0 or tried >= AMMO_TRIES then
            break
        end

        local name   = type(entry) == 'table' and entry[1] or entry
        local itemId = type(entry) == 'table' and entry[2] or xi.item[entry]
        if itemId and IsBotAmmoFor(charId, itemId) then
            tried = tried + 1
            local market    = GetBotAuctionMarket(charId, itemId, true)
            local reference = referencePrice(market, GetBotAuctionStartPrice(itemId), true)
            local limit     = math.min(money, reference > 0 and math.floor(reference * BUY_OVER_REFERENCE) or money)
            if BuyBotAuctionItem(charId, itemId, true, limit) > 0 then
                ManageBotInventory(charId)
                rng.forget(state)
                return (name:lower():gsub('_', ' ')) .. ' x99'
            end
        end
    end

    return nil
end

-- A Bard: the instrument it wants most for its songs that the AH may have
-- (worldbots_songs.lua instrumentWishes). One per visit. Returns its name, or nil.
local INSTRUMENT_TRIES = 4

function ah.buyInstrument(bot, charId, state)
    local songs = xi.worldbots.songs
    if not enabled() or songs == nil or songs.instrumentWishes == nil then
        return nil
    end

    local money = xi.worldbots.shop.budget(bot)
    local tried = 0
    for _, wish in ipairs(songs.instrumentWishes(bot, 'ah')) do
        if money <= 0 or tried >= INSTRUMENT_TRIES then
            break
        end

        tried = tried + 1
        local itemId    = wish.entry.id
        local market    = GetBotAuctionMarket(charId, itemId, false)
        local reference = referencePrice(market, GetBotAuctionStartPrice(itemId), false)
        local limit     = math.min(money, reference > 0 and math.floor(reference * BUY_OVER_REFERENCE) or money)
        if BuyBotAuctionItem(charId, itemId, false, limit) > 0 then
            ManageBotInventory(charId)
            songs.forgetInstruments(charId)
            local item = GetItemByID(itemId)
            return item and (item:getName():gsub('_', ' ')) or 'an instrument'
        end
    end

    return nil
end

-- A Corsair's Quick Draw cards: one stack of 99 per visit, of an element it
-- has fewest of, for no more than CARD_STACK_MAX (worldbots_abilities.lua).
local CARD_STACK_MAX = 15000
local CARDS          = { 'FIRE_CARD', 'ICE_CARD', 'WIND_CARD', 'EARTH_CARD', 'THUNDER_CARD', 'WATER_CARD' }

function ah.buyCards(bot, charId, state)
    if not enabled() or bot:getMainJob() ~= xi.job.COR or bot:getMainLvl() < 40 then
        return nil
    end

    local wants = {}
    for _, name in ipairs(CARDS) do
        local id = xi.item[name]
        if id and bot:getItemCount(id) < 10 then
            table.insert(wants, { id = id, have = bot:getItemCount(id) })
        end
    end

    table.sort(wants, function(a, b) return a.have < b.have end)
    local money = xi.worldbots.shop.budget(bot)
    for _, w in ipairs(wants) do
        if money < 1 then
            break
        end

        if BuyBotAuctionItem(charId, w.id, true, math.min(money, CARD_STACK_MAX)) > 0 then
            ManageBotInventory(charId)
            local item = GetItemByID(w.id)
            return item and (item:getName():gsub('_', ' ')) or 'cards'
        end
    end

    return nil
end

-- A Beastmaster's jugs: the best ones for its level, up to what it keeps
-- (worldbots_pets.lua pets.jugWishes).
function ah.buyJugs(bot, charId, state)
    local pets = xi.worldbots.pets
    if not enabled() or pets == nil or pets.jugWishes == nil then
        return nil
    end

    local list, missing, cap = pets.jugWishes(bot)
    local bought = nil
    for _, j in ipairs(list) do
        if missing <= 0 then
            break
        end

        local money = xi.worldbots.shop.budget(bot)
        if money < 1 then
            break
        end

        if BuyBotAuctionItem(charId, j[1], false, math.min(money, cap)) > 0 then
            missing = missing - 1
            local item = GetItemByID(j[1])
            bought = item and (item:getName():gsub('_', ' ')) or 'a jug'
        end
    end

    return bought
end

local function buy(bot, charId, state)
    ah.buyScrolls(bot, charId, state)
    local ranged     = ah.buyRanged(bot, charId, state)
    local ammo       = ah.buyAmmo(bot, charId, state)
    local instrument = ah.buyInstrument(bot, charId, state)
    local cards      = ah.buyCards(bot, charId, state)
    local jugs       = ah.buyJugs(bot, charId, state)
    local _, name    = ah.buyUpgrades(bot, charId, state)
    -- Nothing here for it: an order with the crafters (worldbots_orders.lua).
    if xi.worldbots.orders then
        pcall(xi.worldbots.orders.visit, bot, charId, GetSystemTime())
    end
    return name or ranged or ammo or instrument or cards or jugs
end

-- At the Auction Counter.
function ah.visit(bot, charId, state, now)
    if not enabled() then
        return
    end

    local deliveries = collect(bot, charId, now)
    local active     = review(charId, now)
    local listed     = list(bot, charId, now, MAX_LISTINGS - active)
    local ordered    = fillBuyOrders(bot, charId) -- its sponsor's orders first
    local bought     = buy(bot, charId, state) or ordered

    -- The augmented bazaar, at the same counter (worldbots_bazaar.lua).
    if xi.worldbots.bazaar and xi.worldbots.bazaar.visit then
        local ok, piece = pcall(xi.worldbots.bazaar.visit, bot, charId, state, now)
        if not ok then
            print('[worldbots_bazaar] ' .. tostring(piece)) -- (an error here was swallowed silently)
        end
        bought = bought or (ok and piece) or nil
    end

    -- Bought gear gets worn at the next inventory check.
    if bought then
        state.nextInventoryCheckAt = now
    end

    return { sold = #deliveries.sold, returned = #deliveries.returned, listed = listed, bought = bought }
end

-- A shopping trip's stop at the Auction Counter (before the vendors): its
-- sponsor's junk first - listed where the AH pays more, else set aside for
-- the vendors the trip goes on to. Sales collected while it's there.
function ah.sortJunk(bot, charId, now)
    if not enabled() then
        return 0
    end

    collect(bot, charId, now)
    -- The augmented bazaar at the same counter (worldbots_bazaar.lua): its
    -- augmented junk listed, and its sponsor's requests bought - a shopping
    -- trip's stop is an Auction Counter visit too (Viridescent listed five
    -- pieces here but never bought the piece her sponsor asked for).
    if xi.worldbots.bazaar and xi.worldbots.bazaar.visit then
        local ok, err = pcall(xi.worldbots.bazaar.visit, bot, charId, nil, now)
        if not ok then
            print('[worldbots_bazaar] ' .. tostring(err))
        end
    end
    return list(bot, charId, now, MAX_LISTINGS - review(charId, now), true)
end


-- For !worldbot ah <id> why: every sale candidate and what the next visit
-- would do with it - the asking price, or why it's skipped. Same rules as
-- list() above.
function ah.explain(bot, charId, now)
    local lines   = {}
    local fails   = GetBotAuctionFails(charId)
    local exclude = vendorStock()
    local active  = #GetBotAuctionListings(charId)
    local cands   = GetBotAuctionCandidates(charId)

    table.insert(lines, string.format('level %d (needs %d), %d listing(s) up, %d sale candidate(s), %d gil',
        bot:getMainLvl(), AH_MIN_LEVEL, active, #cands, bot:getGil()))

    for _, c in ipairs(cands) do
        local label = string.format('%s%s', c.name, c.stack and ' (stack)' or '')
        local start = GetBotAuctionStartPrice(c.itemId)
        local why

        if exclude[c.itemId] then
            why = 'skip: a consumable it buys from vendors'
        elseif not start.allow then
            why = 'skip: set to "off" (ahprice)'
        else
            local market            = GetBotAuctionMarket(charId, c.itemId, c.stack)
            local reference, manual = referencePrice(market, start, c.stack)
            local failCount         = effectiveFails(fails[c.itemId], now)
            local floor, ceiling    = priceBand(market, reference, c.stack)

            if failCount >= GIVE_UP_FAILS and not manual and isCommon(market, start, reference) then
                why = string.format('give up: failed to sell %d times', failCount)
            elseif market.mine > 0 then
                why = 'skip: already listed by this bot'
            elseif market.listings >= (c.stack and SUPPLY_CAP_STACK or SUPPLY_CAP_SINGLE) then
                why = string.format('skip: %d already listed (cap %d)', market.listings, c.stack and SUPPLY_CAP_STACK or SUPPLY_CAP_SINGLE)
            elseif market.botListings >= BOT_SHARE_CAP then
                why = string.format('skip: other bots list %d', market.botListings)
            else
                local price = c.scroll and scrollPrice(market, c, reference) or (not c.scroll and askingPrice(market, reference, c.stack, failCount))
                local shopPrice = c.scroll and xi.worldbots.shop.knownShopPrice(c.itemId) or nil
                if price and shopPrice then
                    why = string.format('LIST at %d gil (scroll: vendors sell it for %d, fee %d)', price, shopPrice, auctionFee(price, c.stack))
                elseif price then
                    why = string.format('LIST at %d gil (ref %d %s, band %d-%d, fee %d)', price, reference, start.source or '?', floor, ceiling,
                        auctionFee(price, c.stack))
                else
                    why = string.format('wait: market low %d is under its floor %d', market.lowest, floor)
                end
            end
        end

        table.insert(lines, string.format('  %s - %s', label, why))
    end

    return lines
end

return ah
