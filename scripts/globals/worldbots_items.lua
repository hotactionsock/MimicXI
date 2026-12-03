-----------------------------------
-- xi.worldbots.items - world bots using their consumables.
--
-- What each item does comes from its own item script (generated into
-- worldbots_consumables.lua by tools/gen_bot_consumables.py). A bot uses what
-- it carries, like a player would:
--   * a cure for a status ailment it has - Echo Drops for Silence, Antidote
--     for Poison, Holy Water for Curse/Doom... the most specific item first
--     (a Remedy is saved for when nothing narrower fits), any time
--   * in a fight, a potion when HP drops below HP_POTION_HPP - the smallest
--     that covers most of what's missing - and an ether when a caster's MP
--     drops below MP_ETHER_MPP
--   * out of a fight, out levelling: Reraise when it hasn't got it, and the
--     best food for its job when it isn't fed (scored by the same stat
--     weights as its gear - worldbots_gear.lua)
-- At most one item every USE_GAP_SEC (items take a moment to use).
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.items = xi.worldbots.items or {}

local items = xi.worldbots.items

local CHECK_SEC         = 2
local USE_GAP_SEC       = 4
local COUNTS_SEC        = 15     -- re-read the bag this often
local HP_POTION_HPP     = 35
local MP_ETHER_MPP      = 20
local FOOD_CHECK_SEC    = 60
local FOOD_MIN_SCORE    = 2      -- food has to be worth eating
local RERAISE_MIN_LEVEL = 10

-- Food mods that are percentages (with caps): rough worth per percent.
local FOOD_PERCENT_WEIGHT =
{
    FOOD_ATTP = 0.5, FOOD_ACCP = 0.5, FOOD_RATTP = 0.3, FOOD_RACCP = 0.3,
    FOOD_DEFP = 0.2, FOOD_HPP = 0.25, FOOD_MPP = 0.25,
}

local function data()
    return xi.worldbots.consumables or {}
end

-- Raw meat (Galka only) and raw fish (Mithra only): what the items' own
-- checks refuse to anyone else (xi.itemUtils.foodOnItemCheck, foodType
-- RAW_MEAT / RAW_FISH) - built from scripts/items. Without this a Hume tried
-- to eat its Hare Meat over and over. EAT_RAW_MEAT / EAT_RAW_FISH lift it.
local RAW_FOOD =
{
    [5564] = 'meat', [5563] = 'meat', [4486] = 'meat', [5755] = 'meat', [5152] = 'meat', [5565] = 'meat',
    [4435] = 'meat', [4377] = 'meat', [4359] = 'meat', [5209] = 'meat', [4272] = 'meat', [4372] = 'meat',
    [4358] = 'meat', [5571] = 'meat', [5667] = 'meat', [5208] = 'meat', [5581] = 'meat', [5668] = 'meat',
    [5154] = 'meat',
    [5461] = 'fish', [4461] = 'fish', [5792] = 'fish', [5473] = 'fish', [5139] = 'fish', [5122] = 'fish',
    [4314] = 'fish', [4311] = 'fish', [5788] = 'fish', [5138] = 'fish', [5948] = 'fish', [4384] = 'fish',
    [4313] = 'fish', [5812] = 'fish', [5798] = 'fish', [5469] = 'fish', [5474] = 'fish', [5465] = 'fish',
    [5715] = 'fish', [4379] = 'fish', [4443] = 'fish', [5128] = 'fish', [5790] = 'fish', [4580] = 'fish',
    [5785] = 'fish', [4473] = 'fish', [5786] = 'fish', [5447] = 'fish', [5457] = 'fish', [4290] = 'fish',
    [4289] = 'fish', [5472] = 'fish', [4427] = 'fish', [5797] = 'fish', [4500] = 'fish', [5132] = 'fish',
    [5449] = 'fish', [4470] = 'fish', [5453] = 'fish', [5456] = 'fish', [5123] = 'fish', [5448] = 'fish',
    [5464] = 'fish', [5460] = 'fish', [4312] = 'fish', [4315] = 'fish', [5454] = 'fish', [5789] = 'fish',
    [5121] = 'fish', [4361] = 'fish', [4485] = 'fish', [5796] = 'fish', [5795] = 'fish', [5714] = 'fish',
    [5787] = 'fish', [5793] = 'fish', [5446] = 'fish', [4402] = 'fish', [4291] = 'fish', [5459] = 'fish',
    [4484] = 'fish', [5791] = 'fish', [4451] = 'fish', [4400] = 'fish', [5130] = 'fish', [5794] = 'fish',
    [4310] = 'fish', [4426] = 'fish', [4317] = 'fish', [5124] = 'fish', [5466] = 'fish', [5960] = 'fish',
    [5452] = 'fish', [5131] = 'fish', [4403] = 'fish', [5458] = 'fish', [4385] = 'fish', [4288] = 'fish',
}

local function canEat(bot, itemId)
    local raw = RAW_FOOD[itemId]
    if raw == 'meat' then
        return bot:getRace() == xi.race.GALKA or bot:getMod(xi.mod.EAT_RAW_MEAT) == 1
    elseif raw == 'fish' then
        return bot:getRace() == xi.race.MITHRA or bot:getMod(xi.mod.EAT_RAW_FISH) == 1
    end

    return true
end

local function counts(charId, state, now)
    local c = state.itemCounts
    if c == nil or now >= c.readAt then
        c = { readAt = now + COUNTS_SEC, held = GetBotInventoryCounts and GetBotInventoryCounts(charId) or {} }
        state.itemCounts = c
    end
    return c.held
end

local function use(bot, charId, state, now, itemId)
    if UseBotItem(charId, itemId) then
        state.nextItemAt = now + USE_GAP_SEC
        state.itemCounts = nil
        return true
    end
    return false
end

-- A status ailment it has that an item it carries cures: the item with the
-- fewest other uses (Echo Drops before Remedy).
local function cureItem(bot, held)
    local best, bestWidth = nil, math.huge
    for itemId in pairs(held) do
        local entry = data()[itemId]
        if entry and entry.cures then
            for _, name in ipairs(entry.cures) do
                local effect = xi.effect[name]
                if effect and bot:hasStatusEffect(effect) and #entry.cures < bestWidth then
                    best, bestWidth = itemId, #entry.cures
                    break
                end
            end
        end
    end
    return best
end

-- The restoring item to use for a gap of `missing` out of `max`: the smallest
-- that covers most of it, else the biggest it has.
local function restoreItem(held, field, pctField, missing, max)
    local fit, fitAmount, biggest, bigAmount = nil, math.huge, nil, 0
    for itemId in pairs(held) do
        local entry = data()[itemId]
        if entry and not entry.food then
            local amount = (entry[field] or 0) * ((xi.settings.main and xi.settings.main.ITEM_POWER) or 1)
            amount = math.max(amount, (entry[pctField] or 0) * max / 100)
            if amount > 0 then
                if amount >= missing * 0.6 and amount < fitAmount then
                    fit, fitAmount = itemId, amount
                end
                if amount > bigAmount then
                    biggest, bigAmount = itemId, amount
                end
            end
        end
    end
    return fit or biggest
end

local function foodScore(weights, food)
    local score = 0
    for mod, value in pairs(food.mods or {}) do
        score = score + value * (weights[mod] or FOOD_PERCENT_WEIGHT[mod] or 0)
    end
    return score
end

local function bestFood(bot, held)
    local weights = xi.worldbots.gear.weightsFor and xi.worldbots.gear.weightsFor(bot:getMainJob()) or {}
    local best, bestScore = nil, FOOD_MIN_SCORE
    for itemId in pairs(held) do
        local entry = data()[itemId]
        if entry and entry.food and canEat(bot, itemId) then
            local score = foodScore(weights, entry.food)
            if score > bestScore then
                best, bestScore = itemId, score
            end
        end
    end
    return best
end

-- Per tick. True if it used an item.
function items.step(bot, charId, state, now)
    if
        UseBotItem == nil or bot:isDead() or
        now < (state.nextItemAt or 0) or now < (state.nextItemCheckAt or 0) or
        IsBotCasting(charId)
    then
        return false
    end
    state.nextItemCheckAt = now + CHECK_SEC

    local held = counts(charId, state, now)
    if next(held) == nil then
        return false
    end

    -- A status ailment it can cure, any time.
    local cure = cureItem(bot, held)
    if cure and use(bot, charId, state, now, cure) then
        return true
    end

    if bot:isEngaged() then
        local maxHP = bot:getMaxHP()
        if bot:getHPP() < HP_POTION_HPP then
            local potion = restoreItem(held, 'hp', 'hpPct', maxHP - bot:getHP(), maxHP)
            if potion and use(bot, charId, state, now, potion) then
                return true
            end
        end

        local maxMP = bot:getMaxMP()
        if maxMP > 0 and bot:getMP() * 100 < maxMP * MP_ETHER_MPP then
            local ether = restoreItem(held, 'mp', 'mpPct', maxMP - bot:getMP(), maxMP)
            if ether and use(bot, charId, state, now, ether) then
                return true
            end
        end
        return false
    end

    -- Out of a fight, settled at a hunting camp outside town: be ready for the next one.
    local goal = state.goal
    if
        goal == nil or goal.kind ~= 'level' or not goal.settled or
        goal.zoneId ~= bot:getZoneID() or state.healing or
        (xi.worldbots.isTown and xi.worldbots.isTown(bot:getZoneID()))
    then
        return false
    end

    if bot:getMainLvl() >= RERAISE_MIN_LEVEL and not bot:hasStatusEffect(xi.effect.RERAISE) then
        for itemId in pairs(held) do
            local entry = data()[itemId]
            if entry and entry.reraise and use(bot, charId, state, now, itemId) then
                return true
            end
        end
    end

    if now >= (state.nextFoodAt or 0) and not bot:hasStatusEffect(xi.effect.FOOD) then
        state.nextFoodAt = now + FOOD_CHECK_SEC
        local food = bestFood(bot, held)
        if food and use(bot, charId, state, now, food) then
            return true
        end
    end

    return false
end

return items
