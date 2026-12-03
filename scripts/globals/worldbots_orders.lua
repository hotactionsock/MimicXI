-----------------------------------
-- xi.worldbots.orders - crafter hand-off: bots commission gear from crafter
-- bots (asked for 2026-11-26).
--
-- 1. Order (a customer, on its Auction House visit, after it has bought what
--    the AH had for it - worldbots_ah.lua): the best craftable upgrade for the
--    job it plays - gear a recipe makes, at its level or a few below, that
--    EvaluateBotGearItem says beats what it wears. The price is the going
--    rate (the AH's, else its starting estimate), and paid up front: held in
--    escrow (server var WB_ORD_<customer>) until it's made. One open order a
--    bot.
-- 2. Taken (a crafter planning a session - worldbots_craft.lua): an open
--    order its crafts can make - every craft the recipe needs at the recipe's
--    level or above (no fail-prone stretch) - goes ahead of skilling up. It
--    buys the materials itself (the price is what it's paid for them, and its
--    time).
-- 3. Delivered (the session over, the item made): sent to the customer's
--    delivery box - collected on its next AH visit, online or not - and the
--    crafter is paid from escrow.
-- Orders not taken in ORDER_MAX_SEC are cancelled and refunded; one taken but
-- not made in CLAIM_SEC goes back on the board. The board lives in memory (a
-- restart forgets it): an escrow with no order behind it is refunded on the
-- customer's next visit.
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.orders = xi.worldbots.orders or {}

local orders = xi.worldbots.orders

local ORDER_MIN_LEVEL  = 10
local ORDER_BELOW      = 8           -- gear up to this many levels below it
local ORDER_SHARE      = 0.5         -- an order costs at most this share of what it may spend
local ORDER_MIN_GAIN   = 1           -- EvaluateBotGearItem gain worth ordering for
local ORDER_GAP_SEC    = 2 * 60 * 60 -- after one is placed or cancelled: this long before the next
local ORDER_MAX_SEC    = 24 * 60 * 60
local CLAIM_SEC        = 6 * 60 * 60
local ESCROW_VAR       = 'WB_ORD_'   -- server var .. customer charId = gil held

orders.board = orders.board or {} -- customerId -> { itemId, recipe, price, at, name, claimedBy, claimedAt }
local board = orders.board

-- Gear a recipe makes, by required level (built on first use):
-- reqLvl -> { { itemId, recipe } }.
local craftable = nil
local function craftableGear()
    if craftable then
        return craftable
    end
    craftable = {}
    if FindBotRecipes == nil then
        return craftable
    end
    local seen = {}
    for idx = 1, 8 do
        for _, recipe in ipairs(FindBotRecipes(idx, 1, 110) or {}) do
            local id   = recipe.result
            local item = id and not seen[id] and GetReadOnlyItem(id)
            if item and (item:isType(xi.itemType.ARMOR) or item:isType(xi.itemType.WEAPON)) then
                seen[id] = true
                local lvl = item:getReqLvl() or 0
                if lvl > 0 then
                    craftable[lvl] = craftable[lvl] or {}
                    table.insert(craftable[lvl], { itemId = id, recipe = recipe, name = item:getName() })
                end
            end
        end
    end
    return craftable
end

local function escrow(charId)
    return GetServerVariable(ESCROW_VAR .. charId)
end

local function refund(bot, charId, why)
    local gil = escrow(charId)
    if gil > 0 then
        bot:addGil(gil)
    end
    SetServerVariable(ESCROW_VAR .. charId, 0)
    local o = board[charId]
    board[charId] = nil
    if o and why then
        xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'item', 'order_cancelled',
            string.format('%s cancelled its order for %s (%s)', bot:getName(), o.name, why), { item_id = o.itemId, gil = gil })
    end
end

-- The going rate for one: the AH's (worldbots_ah.lua's reference), else the estimate.
local function priceOf(itemId)
    local start  = GetBotAuctionStartPrice(itemId)
    local market = GetBotAuctionMarket(0, itemId, false)
    if market.historyCount and market.historyCount >= 3 and market.median > 0 then
        return market.median
    end
    if (market.seedMedian or 0) > 0 then
        return market.seedMedian
    end
    return start and start.single or 0
end

-- What the materials of one synth are worth at the going rates (the crystal
-- by the stack, a twelfth of it).
local function materialsValue(recipe)
    local total = 0
    for itemId, qty in pairs(recipe.ingredients or {}) do
        total = total + qty * priceOf(itemId)
    end
    if recipe.crystal and recipe.crystal > 0 then
        local stackRate = GetBotAuctionMarket(0, recipe.crystal, true)
        local stackPrice = (stackRate.historyCount or 0) >= 3 and stackRate.median or (stackRate.seedMedian or 0)
        total = total + (stackPrice > 0 and math.floor(stackPrice / 12) or priceOf(recipe.crystal))
    end
    return total / math.max(1, recipe.resultQty or 1)
end
local MATERIALS_MARGIN = 1.15

-- A recipe that makes itemId (nil = none).
local function recipeFor(itemId)
    for _, list in pairs(craftableGear()) do
        for _, g in ipairs(list) do
            if g.itemId == itemId then
                return g
            end
        end
    end
    return nil
end

-- Place a commission for a Cursed item (reqLvl 0, so not in craftableGear)
-- when a bot holds the matching Abjuration and the AH is out of stock.
local cursedRecipeCache = {}
function orders.placeCursed(bot, charId, itemId, now)
    if board[charId] or FindBotRecipes == nil or itemId == nil or itemId <= 0 then
        return false
    end
    local entry = cursedRecipeCache[itemId]
    if entry == nil then
        entry = false
        for idx = 1, 8 do
            for _, r in ipairs(FindBotRecipes(idx, 1, 110) or {}) do
                if r.result == itemId then
                    local it = GetReadOnlyItem(itemId)
                    entry = { itemId = itemId, recipe = r, name = it and it:getName() or tostring(itemId) }
                    break
                end
            end
            if entry then
                break
            end
        end
        cursedRecipeCache[itemId] = entry
    end
    if not entry then
        return false
    end
    local price = math.max(priceOf(itemId), math.ceil(materialsValue(entry.recipe) * MATERIALS_MARGIN), 25000)
    if bot:getGil() < price then
        return false
    end
    bot:delGil(price)
    SetServerVariable(ESCROW_VAR .. charId, price)
    board[charId] = {
        itemId       = itemId,
        recipe       = entry.recipe,
        name         = entry.name,
        price        = price,
        at           = now,
        customer     = charId,
        customerName = bot:getName(),
        cursed       = true,
    }
    xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'item', 'order_placed',
        string.format('%s commissioned %s from crafters (%d gil) to uncurse an abjuration', bot:getName(), entry.name, price),
        { item_id = itemId, gil = price, recipe = entry.recipe.id, cursed = true })
    return true
end

-- Its sponsor's order (the gear planner's "Have it crafted"): this item,
-- now - replacing an open one (refunded). Returns ok, message.
function orders.place(bot, charId, itemId, now)
    local g = recipeFor(itemId)
    if g == nil then
        return false, 'no recipe makes that'
    end
    local price = math.max(priceOf(itemId), math.ceil(materialsValue(g.recipe) * MATERIALS_MARGIN))
    if board[charId] or escrow(charId) > 0 then
        refund(bot, charId, 'its sponsor ordered something else')
    end
    if price <= 0 or bot:getGil() < price then
        return false, string.format('it needs %d gil for that', price)
    end
    bot:delGil(price)
    SetServerVariable(ESCROW_VAR .. charId, price)
    board[charId] = { itemId = itemId, recipe = g.recipe, name = g.name, price = price, at = now, customer = charId,
                      customerName = bot:getName(), sponsored = true }
    xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'item', 'order_placed',
        string.format('%s put in an order with the crafters for %s (%d gil) - its sponsor asked', bot:getName(), g.name, price),
        { item_id = itemId, gil = price, recipe = g.recipe.id, sponsor = true })
    return true, string.format('ordered %s from the crafters for %d gil', g.name, price)
end

-- Its AH visit, after buying: cancel a stale order (refunded), or place one.
function orders.visit(bot, charId, now)
    local o = board[charId]
    if o == nil and escrow(charId) > 0 then
        refund(bot, charId, nil) -- (a restart forgot the order: the gil back)
    end
    if o then
        if o.claimedBy == nil and now >= o.at + ORDER_MAX_SEC then
            refund(bot, charId, 'no crafter took it')
            bot:setCharVar('[WB]OrderNext', now + ORDER_GAP_SEC)
        end
        return
    end
    if now < bot:getCharVar('[WB]OrderNext') or bot:getMainLvl() < ORDER_MIN_LEVEL then
        return
    end
    bot:setCharVar('[WB]OrderNext', now + ORDER_GAP_SEC)

    local money = math.floor(math.max(0, xi.worldbots.shop.budget(bot)) * ORDER_SHARE)
    local level = bot:getMainLvl()
    local best, bestGain = nil, ORDER_MIN_GAIN - 0.001
    local list = craftableGear()
    for lvl = math.max(1, level - ORDER_BELOW), level do
        for _, g in ipairs(list[lvl] or {}) do
            local gain = EvaluateBotGearItem(charId, g.itemId) or 0
            if gain > bestGain and not BotHasItem(charId, g.itemId) then
                -- (the going rate - and never less than the materials, plus a margin)
                local price = math.max(priceOf(g.itemId), math.ceil(materialsValue(g.recipe) * MATERIALS_MARGIN))
                if price > 0 and price <= money then
                    best, bestGain = { itemId = g.itemId, recipe = g.recipe, name = g.name, price = price }, gain
                end
            end
        end
    end
    if best == nil or bot:getGil() < best.price then
        return
    end

    bot:delGil(best.price)
    SetServerVariable(ESCROW_VAR .. charId, best.price)
    best.at = now
    best.customer = charId
    best.customerName = bot:getName()
    board[charId] = best
    xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'item', 'order_placed',
        string.format('%s put in an order with the crafters for %s (%d gil)', bot:getName(), best.name, best.price),
        { item_id = best.itemId, gil = best.price, recipe = best.recipe.id })
end

-- Can a crafter with these skills make it without stretching: every craft
-- the recipe needs at the recipe's level?
local function canMake(skills, recipe)
    for j = 1, 8 do
        local need = recipe.levels and recipe.levels[j] or 0
        if need > 0 and (skills[j] == nil or math.floor(skills[j].level) < need) then
            return false
        end
    end
    return true
end

-- A crafter planning a session (worldbots_craft.lua): the open order it can
-- make, best paid first - taken (claimed) for it. nil = none.
function orders.claimFor(bot, charId, skills, now)
    local best = nil
    for customerId, o in pairs(board) do
        if customerId ~= charId and
            (o.claimedBy == nil or o.claimedBy == charId or now >= (o.claimedAt or 0) + CLAIM_SEC) and
            canMake(skills, o.recipe) and o.price >= materialsValue(o.recipe) and (best == nil or o.price > best.price)
        then
            best = o
        end
    end
    if best then
        if best.claimedBy ~= charId then
            best.claimedBy, best.claimedAt = charId, now
            xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'craft', 'order_taken',
                string.format("%s took %s's order for %s", bot:getName(), best.customerName, best.name),
                { item_id = best.itemId, customer = best.customer, gil = best.price })
        end
    end
    return best
end

-- A session that was for an order, over (worldbots_craft.lua finish): made?
-- Delivered and paid. Not made: it stays the crafter's for now (CLAIM_SEC).
function orders.deliver(bot, charId, order)
    local o = order and board[order.customer]
    if o == nil or o ~= order or not BotHasItem(charId, o.itemId) then
        return false
    end
    if not bot:delItem(o.itemId, 1) then
        return false
    end
    -- (sent as the AH sends: the customer's next AH visit collects it,
    -- online or not - CollectBotDeliveries)
    local ok = pcall(SendItemToDeliveryBox, o.customerName, o.itemId, 1, 'AH-Jeuno')
    if not ok then
        bot:addItem(o.itemId, 1) -- (couldn't send it: back in its bag)
        return false
    end
    local gil = escrow(o.customer)
    SetServerVariable(ESCROW_VAR .. o.customer, 0)
    board[o.customer] = nil
    if gil > 0 then
        bot:addGil(gil)
    end
    xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'craft', 'order_delivered',
        string.format('%s made %s for %s and was paid %d gil', bot:getName(), o.name, o.customerName, gil),
        { item_id = o.itemId, customer = o.customer, gil = gil })
    local customer = GetPlayerByID(o.customer)
    if customer then
        xi.worldbots.log.event(customer, xi.worldbots.log.NOTABLE, 'item', 'order_received',
            string.format('%s had %s made by %s', o.customerName, o.name, bot:getName()), { item_id = o.itemId, crafter = charId })
    end
    return true
end

-- Is this item made for someone's order (not to be sold)?
function orders.heldFor(charId, itemId)
    for _, o in pairs(board) do
        if o.claimedBy == charId and o.itemId == itemId then
            return true
        end
    end
    return false
end

-- (console) The board.
function orders.list()
    local out = {}
    for _, o in pairs(board) do
        table.insert(out, o)
    end
    table.sort(out, function(a, b) return a.at < b.at end)
    return out
end

return orders
