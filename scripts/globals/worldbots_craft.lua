-----------------------------------
-- xi.worldbots.craft - world bots crafting (first pass: phases 1-2).
--
-- Who crafts: a share of the bots (CRAFTER_SHARE) are crafters, each with one
-- main craft, handed out so the crafts stay evenly spread (the craft with the
-- fewest crafters goes next; the job's affinity breaks ties). The rest never
-- craft. Other crafts are levelled only as subs, when a recipe of the main
-- craft needs them. Kept in the char var '[WB]CraftMain' (craft skill id,
-- 99 = not a crafter).
--
-- When: now and then a crafter heads to its guild's town (or its home city)
-- for a crafting session, keeping crafting to about CRAFT_TIME_SHARE of its
-- online time. A session:
--   1. rank-up first, if it's near its rank's cap and holds the guild's test
--      item: hands it to the guild master (else it makes the test item)
--   2. picks a recipe to skill up on - 1-3 levels above its skill, made from
--      what it owns (inventory, carried bags, and its Mog Safe / Storage when
--      its Mog House is in this town) plus what the town's guild shops,
--      vendors and Auction House sell (crystals too), within budget - takes
--      its own out of storage and buys what's missing, walking to each
--   3. synthesises a batch through the real synthesis (botcrafting.cpp):
--      success, HQ, breaks and skill-ups all as for players
-- What it makes is for the Auction House (crafted goods are never sold to a
-- vendor - botinventory.cpp), listed ahead of other loot (worldbots_ah.lua);
-- or worn, if it's an upgrade.
--
-- Never walled: the general guild vendors (Cletae, Odoba, Teerth...) sell
-- basic materials and crafting kits (a kit + a crystal = one synth of a set
-- item, xi.shop.generalGuildStock) at any hour, in any quantity. They're a
-- material source like any other, and when a session comes up short (a guild
-- shop closed on the way, sold out, nothing on the AH) it switches to what
-- it can make from those instead of giving up.
--
-- Partied crafters craft too: a party member in town while its party isn't
-- fighting (passing through, or the party gathering there) sits down for a
-- short session (TOWN_SESSION_SEC) and then carries on with its party.
--
-- Ranks: no guild tests for bots. A craft rises a rank as soon as its skill
-- reaches the rank's cap (10.0, 20.0...) - craft.rankUp, run at every session
-- - up to Veteran (100) for its main craft and Craftsman (70) for the rest.
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.craft = xi.worldbots.craft or {}

local craft = xi.worldbots.craft

local CRAFTER_SHARE     = 0.3       -- of all bots
local MAIN_VAR          = '[WB]CraftMain'
local NOT_A_CRAFTER     = 99
local MAIN_MAX_RANK     = 9         -- Veteran: its main craft can go to 100
local SUB_MAX_RANK      = 6         -- Craftsman: other crafts stop at 70
local RANK_NAMES        = { [0] = 'Amateur', 'Recruit', 'Initiate', 'Novice', 'Apprentice', 'Journeyman', 'Craftsman', 'Artisan', 'Adept', 'Veteran' }
local CRAFT_MIN_LEVEL   = 5         -- a fresh character levels first
local CRAFT_MIN_GIL     = 1500
local CRAFT_TIME_SHARE  = 0.12      -- of its online time
local SESSION_MAX_SEC   = 8 * 60
local SESSION_GAP_MIN   = 45 * 60   -- between sessions
local SESSION_GAP_MAX   = 75 * 60
local MAX_BATCH         = 12
local BUDGET_SHARE      = 0.75      -- of what it may spend (worldbots_shop.lua budget) - 0.4 until 2026-11-26: AH
                                    -- materials at era prices (a Beetle Jaw 3000) left most sessions 2-3 synths or none
local KEEP_ABOVE        = 10        -- loot its main craft uses this many levels up is kept for it, not sold...
local KEEP_MAX          = 24        -- ...up to this many of each
local KEEP_RECHECK_SEC  = 30 * 60
local SYNTH_GAP_SEC     = 16        -- the engine allows one synth per 15s
local GUILD_TOWN_HOPS   = 4         -- go to the guild's town if it's this close
local KIT_TOWN_HOPS     = 20        -- crafts at a town with its craft's kit vendor this close (the only Bonecraft
                                    -- and Cooking ones are in Windurst - a bonecrafter in Bastok found nothing)
local GUILD_CLOSE_MARGIN = 3        -- a guild shop closing within this many Vana'diel hours (~7 min) doesn't count
local KIT_SLOTS_SPARE   = 3         -- bag slots kept free when buying kits (a kit doesn't stack)
local TOWN_SESSION_SEC  = 4 * 60    -- a partied crafter's session in town
local OVERDUE_SEC       = 3 * 60 * 60 -- a partied crafter this long without crafting leaves its party to

-- Crafts by skill id, and synth_recipes' column order (1 = Woodworking .. 8 = Cooking).
local CRAFTS =
{
    [49] = 'Woodworking', [50] = 'Smithing', [51] = 'Goldsmithing', [52] = 'Clothcraft',
    [53] = 'Leathercraft', [54] = 'Bonecraft', [55] = 'Alchemy', [56] = 'Cooking',
}
local function craftIndex(skillId)
    return skillId - 48
end

-- Which crafts suit a job (tie-break when handing out main crafts).
local AFFINITY =
{
    WAR = { 50, 53 }, MNK = { 53, 54 }, WHM = { 55, 52 }, BLM = { 55, 51 }, RDM = { 52, 51 }, THF = { 53, 51 },
    PLD = { 50, 51 }, DRK = { 50, 54 }, BST = { 53, 54 }, BRD = { 49, 52 }, RNG = { 49, 54 }, SAM = { 50, 49 },
    NIN = { 49, 54 }, DRG = { 50, 53 }, SMN = { 55, 56 }, BLU = { 55, 56 }, COR = { 51, 49 }, PUP = { 51, 49 },
    DNC = { 52, 56 }, SCH = { 55, 52 }, GEO = { 51, 55 }, RUN = { 53, 50 },
}

-- What it has made (it lists these first on the AH), by bot.
local made = {}

local function itemName(itemId)
    local item = GetReadOnlyItem(itemId)
    return item and xi.worldbots.log.humanName(item:getName()) or 'something'
end

local function jobName(jobId)
    for name, id in pairs(xi.job) do
        if id == jobId then
            return name
        end
    end
end

-- Its main craft (skill id), or nil if it isn't a crafter. Handed out on first ask.
function craft.mainCraft(bot)
    local main = bot:getCharVar(MAIN_VAR)
    if main == NOT_A_CRAFTER then
        return nil
    end
    if CRAFTS[main] then
        return main
    end

    if GetBotCraftCounts == nil then
        return nil
    end

    local counts, crafters = GetBotCraftCounts(), 0
    for skillId in pairs(CRAFTS) do
        crafters = crafters + (counts[skillId] or 0)
    end
    if crafters >= math.ceil(CRAFTER_SHARE * (counts[0] or 0)) then
        bot:setCharVar(MAIN_VAR, NOT_A_CRAFTER)
        return nil
    end

    -- The craft with the fewest crafters; the job's own crafts break ties.
    local likes = AFFINITY[jobName(bot:getMainJob())] or {}
    local best, bestKey = nil, math.huge
    for skillId in pairs(CRAFTS) do
        local key = (counts[skillId] or 0) * 10
        if likes[1] == skillId then
            key = key - 2
        elseif likes[2] == skillId then
            key = key - 1
        end
        if key < bestKey or (key == bestKey and skillId < best) then
            best, bestKey = skillId, key
        end
    end

    bot:setCharVar(MAIN_VAR, best)
    xi.worldbots.log.event(bot, xi.worldbots.log.MILESTONE, 'craft', 'craft_chosen',
        string.format('%s took up %s', bot:getName(), CRAFTS[best]), { craft = CRAFTS[best], skill_id = best })
    return best
end

-- Ranks up every craft whose skill has reached its rank's cap - as many ranks
-- as it has earned - up to MAIN_MAX_RANK for its main craft and SUB_MAX_RANK
-- for the others. No guild test: bots skip the test items (a Xiphos needs a
-- Giant Femur no vendor sells, so Smithing sat at 10.0 for good). Returns
-- how many ranks it rose.
function craft.rankUp(bot, charId)
    if GetBotCraftSkills == nil then
        return 0
    end

    local main  = craft.mainCraft(bot)
    local risen = 0
    for i, s in ipairs(GetBotCraftSkills(charId)) do
        local skillId = 48 + i
        local maxRank = skillId == main and MAIN_MAX_RANK or SUB_MAX_RANK
        local rank    = s.rank
        while rank < maxRank and s.level >= (rank + 1) * 10 - 0.05 do
            rank = rank + 1
        end

        if rank > s.rank then
            bot:setSkillRank(skillId, rank)
            risen = risen + (rank - s.rank)
            xi.worldbots.log.event(bot, xi.worldbots.log.MILESTONE, 'craft', 'craft_rank_up',
                string.format('%s became %s %s in %s', bot:getName(), (RANK_NAMES[rank] or ''):match('^[AEIOU]') and 'an' or 'a',
                    RANK_NAMES[rank] or ('rank ' .. rank), CRAFTS[skillId] or 'a craft'),
                { craft = CRAFTS[skillId], rank = rank })
        end
    end

    return risen
end

function craft.isMade(charId, itemId)
    return made[charId] ~= nil and made[charId][itemId] == true
end

-- Time spent crafting against time online, since it was first seen.
local function timeShare(state, now)
    local t = state.craftTime
    if t == nil then
        -- An hour's credit to start with, so a fresh crafter can begin.
        t = { since = now - 3600, used = 0 }
        state.craftTime = t
    end
    return t.used / math.max(1, now - t.since)
end

-- Time for a crafting session?
function craft.wantsSession(bot, charId, state, now)
    if
        FindBotRecipes == nil or
        now < (state.nextCraftAt or 0) or
        bot:getMainLvl() < CRAFT_MIN_LEVEL or
        bot:getGil() < CRAFT_MIN_GIL or
        xi.worldbots.hire.isHired(state) or
        (xi.worldbots.campaign and not xi.worldbots.campaign.allowsCrafting(bot))
    then
        return false
    end

    -- First ask after a restart: spread the crafters' first sessions out
    -- over the next hour, rather than every crafter heading to town at once.
    if state.nextCraftAt == nil then
        state.nextCraftAt = now + math.random(5 * 60, 60 * 60)
        return false
    end

    if craft.mainCraft(bot) == nil then
        state.nextCraftAt = now + 24 * 3600
        return false
    end

    -- A bag with no room for what it would make: not now (its next trip to
    -- sell loot clears it; craft.step stops a session that fills it).
    if bot:getFreeSlotsCount(0) < 2 then
        state.nextCraftAt = now + 20 * 60
        return false
    end

    -- At the level cap, more of its time (worldbots_capped.lua).
    local share = (xi.worldbots.capped and xi.worldbots.capped.is(bot)) and xi.worldbots.capped.CRAFT_TIME_SHARE or CRAFT_TIME_SHARE
    if timeShare(state, now) >= share then
        state.nextCraftAt = now + 10 * 60
        return false
    end

    state.nextCraftAt = now + math.random(SESSION_GAP_MIN, SESSION_GAP_MAX)
    return true
end

local nearestKitTown -- (below, with the material sources)

-- Where to craft: the nearest of its guild's towns (Smithing has two)
-- within GUILD_TOWN_HOPS, else its home city.
function craft.zoneFor(bot, zoneId)
    local main    = craft.mainCraft(bot)

    -- A town selling its craft's kits and basics: it can always make
    -- something there (Wiegraf, a goldsmith, was sent to Lower Jeuno and found
    -- nothing). Here, or within KIT_TOWN_HOPS.
    if main then
        for _, v in ipairs(xi.worldbots.craftNpcs and xi.worldbots.craftNpcs.kitVendors and xi.worldbots.craftNpcs.kitVendors[main] or {}) do
            if v.zoneId == zoneId then
                return zoneId
            end
        end
        local kitTown = nearestKitTown(bot, zoneId, main)
        if kitTown then
            return kitTown
        end
    end

    local masters = main and xi.worldbots.craftNpcs and xi.worldbots.craftNpcs.guildMasters[main] or {}
    local best, bestHops = nil, GUILD_TOWN_HOPS + 1
    for _, master in ipairs(masters) do
        if master.zoneId == zoneId then
            return zoneId
        end
        local route = GetBotRouteNextLine(zoneId, master.zoneId, bot:getID())
        if route and route.hops < bestHops then
            best, bestHops = master.zoneId, route.hops
        end
    end
    return best or (xi.worldbots.nearestTown and xi.worldbots.nearestTown(bot, bot:getID(), zoneId, 'shop')) or GetBotHomeZone(bot:getNation(), zoneId)
end

-----------------------------------
-- Material sources in a town: its guild shops (live stock and price) and the
-- vendors bots have looked in (remembered stock).
-----------------------------------
-- Is the guild shop open now (Vana'diel hours, and not its guild's holiday),
-- as guild_shops.lua rules it? A shop sharing another's stock keeps its hours.
local function guildOpen(name)
    local shop = xi.data.guildShops and xi.data.guildShops[name]
    if shop and shop.sharedStock then
        shop = xi.data.guildShops[shop.sharedStock]
    end
    if shop == nil or shop.hours == nil then
        return false
    end
    if xi.settings.main.GUILD_SHOP_HOLIDAYS and shop.holiday ~= nil and shop.holiday == VanadielDayOfTheWeek() then
        return false
    end
    -- Not one about to close: the bot plans here and buys after the walk
    -- over (closed on arrival was the commonest way a session failed).
    local hour = VanadielHour()
    return hour >= shop.hours[1] and hour < shop.hours[2] - GUILD_CLOSE_MARGIN
end

local function guildShopsIn(zoneId)
    local list = {}
    for name, spot in pairs(xi.worldbots.craftNpcs and xi.worldbots.craftNpcs.guildShops or {}) do
        if spot.zoneId == zoneId and guildOpen(name) then
            local npc = GetNPCByID(spot.npcId)
            if npc then
                table.insert(list, { name = name, npc = npc, spot = spot })
            end
        end
    end
    return list
end

-- itemId -> cheapest { kind = 'guild'|'vendor', price, npcId, spot, stock }.
-- Town zones bots may have Auction House counters in (San d'Oria, Bastok,
-- Windurst, Jeuno, Aht Urhgan, Adoulin, the [S] towns) - which do is read
-- from the zone (GetBotSocialSpots).
local TOWN_ZONES = { 230, 231, 232, 234, 235, 236, 237, 238, 239, 240, 241, 242, 243, 244, 245, 246, 50, 53, 80, 87, 94, 256, 257 }

-- The nearest town with an Auction House counter within 2 zone hops, or nil.
local function nearestAuctionTown(zoneId)
    local best, bestHops = nil, 3
    for _, z in ipairs(TOWN_ZONES) do
        if z ~= zoneId then
            local route = GetBotRouteNextLine(zoneId, z)
            if route and route.hops < bestHops then
                for _, spot in ipairs(GetBotSocialSpots(z) or {}) do
                    if spot.kind == 'ah' then
                        best, bestHops = z, route.hops
                        break
                    end
                end
            end
        end
    end
    return best
end

-- A spot of this kind in the zone ('ah' counter, 'mog' entrance), or nil.
local function spotOf(zoneId, kind)
    for _, spot in ipairs(GetBotSocialSpots(zoneId) or {}) do
        if spot.kind == kind then
            return spot
        end
    end
end

-- The AH's offer for an item: singles or a stack, whichever is cheaper a
-- unit - never above the going rate (+15%), never its own listing.
local function ahOffer(charId, itemId, counter)
    local best = nil
    for _, stack in ipairs({ false, true }) do
        -- Stack size: from the engine (GetItemStackSize), or 12 for crystals
        -- until that's there (anything else then buys singles).
        local size = 1
        if stack then
            size = GetItemStackSize and GetItemStackSize(itemId) or ((itemId >= 4096 and itemId <= 4103) and 12 or 1)
        end
        if not stack or size > 1 then
            local market = GetBotAuctionMarket(charId, itemId, stack)
            local supply = (market.listings or 0) + (market.stocked or 0)
            local going  = (market.median and market.median > 0) and market.median or market.lowest
            -- (+50% over the recent median: the server's stocker lists above
            -- what the few past sales went for.)
            if supply > 0 and market.lowest > 0 and not market.lowestIsMine and market.lowest <= going * 1.5 then
                local unit = market.lowest / size
                if best == nil or unit < best.price then
                    best = { kind = 'ah', price = unit, stack = stack, size = size, limit = math.floor(market.lowest * 1.15),
                             stock = supply * size, npcId = 0, spot = counter }
                end
            end
        end
    end
    return best
end

-- The general guild vendors in a town: { { skillId, vendor } }.
local function kitVendorsIn(zoneId)
    local list = {}
    for skillId, vendors in pairs(xi.worldbots.craftNpcs and xi.worldbots.craftNpcs.kitVendors or {}) do
        for _, v in ipairs(vendors) do
            if v.zoneId == zoneId then
                table.insert(list, { skillId = skillId, vendor = v })
            end
        end
    end
    return list
end

-- The nearest town with a kit vendor for skillId, within KIT_TOWN_HOPS, or nil.
-- (Declared above craft.zoneFor, which uses it.)
nearestKitTown = function(bot, zoneId, skillId)
    local best, bestHops = nil, KIT_TOWN_HOPS + 1
    for _, v in ipairs(xi.worldbots.craftNpcs and xi.worldbots.craftNpcs.kitVendors and xi.worldbots.craftNpcs.kitVendors[skillId] or {}) do
        if v.zoneId == zoneId then
            return nil -- here already
        end
        local route = GetBotRouteNextLine(zoneId, v.zoneId, bot:getID())
        if route and route.hops < bestHops then
            best, bestHops = v.zoneId, route.hops
        end
    end
    return best
end

-- reliable: only sources that can't let it down on arrival - the general
-- guild vendor and ordinary vendors (no guild shop hours or stock, no AH).
local function sourcesIn(bot, charId, zoneId, skills, reliable)
    local sources = {}
    local function offer(itemId, entry)
        local cur = sources[itemId]
        if cur == nil or entry.price < cur.price then
            sources[itemId] = entry
        end
    end

    for _, g in ipairs(reliable and {} or guildShopsIn(zoneId)) do
        for _, item in ipairs(xi.guildShops.onBuyList(bot, g.npc) or {}) do
            if item.count > 0 and item.price > 0 then
                offer(item.id, { kind = 'guild', price = item.price, npcId = g.spot.npcId, spot = g.spot, stock = item.count })
            end
        end
    end

    -- The general guild vendors: basics and crafting kits, any hour, any
    -- amount - up to its rank in that craft. (Kits don't stack: as many as
    -- its bags take.)
    local free = bot:getFreeSlotsCount(0)
    for _, k in ipairs(kitVendorsIn(zoneId)) do
        local rank = skills and skills[craftIndex(k.skillId)] and skills[craftIndex(k.skillId)].rank or 0
        for _, e in ipairs(xi.shop.generalGuildStock and xi.shop.generalGuildStock[k.skillId] or {}) do
            local itemId, price, needRank = e[1], e[2], e[3] or 0
            if itemId and price and price > 0 and needRank <= rank then
                local single = (GetItemStackSize and GetItemStackSize(itemId) or 1) <= 1
                offer(itemId, { kind = 'general', price = price, npcId = k.vendor.npcId, spot = k.vendor,
                                stock = single and math.max(0, free - KIT_SLOTS_SPARE) or 99, single = single })
            end
        end
    end

    for _, v in ipairs(GetBotShops(zoneId)) do
        for _, item in ipairs(xi.worldbots.shop.knownStock(v.npcId) or {}) do
            if item.price > 0 then
                offer(item.itemId, { kind = 'vendor', price = item.price, npcId = v.npcId, spot = v, stock = 99 })
            end
        end
    end

    -- Anything else: the Auction House, if the town has a counter - looked up
    -- only for items a recipe actually needs.
    local counter = not reliable and spotOf(zoneId, 'ah') or nil
    if counter then
        setmetatable(sources, {
            __index = function(t, itemId)
                local entry = ahOffer(charId, itemId, counter) or false
                rawset(t, itemId, entry)
                return entry
            end,
        })
    end

    return sources
end

-- Everything a synth uses: the ingredients and its crystal.
-- What a crafter keeps of its own loot (worldbots_ah.lua leaves it off the
-- AH): ingredients of its main craft's recipes from its skill to KEEP_ABOVE
-- levels up, while it holds fewer than KEEP_MAX. Cached a while per bot.
craft._keeps = craft._keeps or {}
function craft.keepsMaterial(bot, charId, itemId, held)
    if (held or 0) >= KEEP_MAX or FindBotRecipes == nil then
        return false
    end
    local now  = GetSystemTime()
    local keep = craft._keeps[charId]
    if keep == nil or now >= keep.at + KEEP_RECHECK_SEC then
        keep = { at = now, ids = {} }
        craft._keeps[charId] = keep
        local main = craft.mainCraft(bot)
        local skills = main and GetBotCraftSkills(charId)
        local idx = main and craftIndex(main)
        local skill = skills and skills[idx]
        if skill then
            local level = math.floor(skill.level)
            for _, recipe in ipairs(FindBotRecipes(idx, math.max(1, level), math.min(110, level + KEEP_ABOVE)) or {}) do
                for id in pairs(recipe.ingredients or {}) do
                    keep.ids[id] = true
                end
            end
        end
    end
    return keep.ids[itemId] == true
end

-- Materials cost of what it crafts, per item (char var '[WB]CraftCost_<id>').
function craft.noteCost(bot, itemId, gil)
    if itemId and itemId > 0 and gil > 0 then
        bot:setCharVar('[WB]CraftCost_' .. itemId, gil)
    end
end

function craft.costOf(bot, itemId)
    return bot:getCharVar('[WB]CraftCost_' .. itemId)
end

local function needsOf(recipe)
    local needs = { [recipe.crystal] = 1 }
    for itemId, qty in pairs(recipe.ingredients) do
        needs[itemId] = (needs[itemId] or 0) + qty
    end
    return needs
end

-----------------------------------
-- Choosing what to make
-----------------------------------

-- The best recipe of a craft to skill up on: 1-3 levels above its skill
-- (where skill-ups come - the engine gives none at or below it), every other
-- craft it needs already high enough, and buildable from its bag plus the
-- town's sellers within money. Returns plan, or nil plus the sub craft that
-- blocked the most promising recipes.
-- What a session couldn't get, or a recipe it couldn't start: left alone for
-- AVOID_SEC so the next session tries something else (in memory, per bot).
-- Without it a crafter whose best recipe needs something nobody sells (leather
-- gloves for a Smith's scale finger gauntlets) picks that recipe every session
-- and never skills up.
-- Kept in char vars ('[WB]CraftAvoidI<itemId>' / 'R<recipeId>' = until when),
-- so a restart doesn't forget it: Blank tried Vagabond's Hose eleven times in
-- three days, the in-memory list wiped by each restart. Cached per bot.
local AVOID_SEC = { items = 8 * 60 * 60, recipes = 12 * 60 * 60 }
craft._avoid    = craft._avoid or {} -- charId -> { items = { [itemId] = untilAt or 0 }, recipes = { ... } }
local avoid     = craft._avoid

local function avoidVar(kind, id)
    return string.format('[WB]CraftAvoid%s%d', kind == 'items' and 'I' or 'R', id)
end

local function avoided(charId, kind, id)
    avoid[charId] = avoid[charId] or { items = {}, recipes = {} }
    local untilAt = avoid[charId][kind][id]
    if untilAt == nil then
        local bot = GetPlayerByID(charId)
        untilAt   = bot and bot:getCharVar(avoidVar(kind, id)) or 0
        avoid[charId][kind][id] = untilAt
    end
    return untilAt > GetSystemTime()
end

local function avoidFor(charId, kind, id)
    local untilAt = GetSystemTime() + AVOID_SEC[kind]
    avoid[charId] = avoid[charId] or { items = {}, recipes = {} }
    avoid[charId][kind][id] = untilAt
    local bot = GetPlayerByID(charId)
    if bot then
        bot:setCharVar(avoidVar(kind, id), untilAt)
    end
end

-- Recipes are looked for 1-3 levels above its skill first (the best skill-ups);
-- failing that, up to WIDE_ABOVE above (harder, but still skill-ups).
local NEAR_ABOVE = 3
local WIDE_ABOVE = 6

local function pickRecipe(bot, charId, skillId, skills, held, sources, money, wide)
    local idx   = craftIndex(skillId)
    local skill = skills[idx]
    local level = math.floor(skill.level)
    local cap   = skill.cap -- its rank's cap (craft.rankUp raises it)
    if level >= cap then
        return nil
    end

    local low, high = level + 1, level + NEAR_ABOVE
    if wide then
        low, high = level + NEAR_ABOVE + 1, level + WIDE_ABOVE
    end

    local best, bestScore, blocker = nil, -math.huge, nil
    for _, recipe in ipairs(low <= math.min(high, cap) and FindBotRecipes(idx, low, math.min(high, cap)) or {}) do
        -- Every other craft it needs high enough? (If not, the lowest one
        -- that stands in the way is noted - but only for a recipe it could
        -- otherwise make: a sub craft is levelled when it's what's needed.)
        local blockedBy = nil
        for j = 1, 8 do
            local need = recipe.levels[j]
            if j ~= idx and need > 0 and need > math.floor(skills[j].level) then
                if blockedBy == nil or need < blockedBy.level then
                    blockedBy = { skillId = 48 + j, level = need }
                end
            end
        end

        -- How many synths it can do: crystals, then each ingredient from
        -- the bag first and the sellers after, within money.
        -- (A recipe that failed lately, or an ingredient it couldn't get
        -- lately and doesn't hold: not this time.)
        local needs = needsOf(recipe)
        local batch = avoided(charId, 'recipes', recipe.id) and 0 or MAX_BATCH
        local cost  = 0
        for itemId, qty in pairs(needs) do
            local have   = held[itemId] or 0
            local source = not avoided(charId, 'items', itemId) and sources[itemId] or nil
            if source == nil and have < qty then
                if xi.worldbots.gather and xi.worldbots.gather.recordDemand then
                    xi.worldbots.gather.recordDemand(itemId, qty, 2, skillId)
                end
                if xi.worldbots.fish and xi.worldbots.fish.recordDemand then
                    xi.worldbots.fish.recordDemand(itemId, qty, 2)
                end
            end
            local can    = math.floor((have + (source and source.stock or 0)) / qty)
            batch = math.min(batch, can)
        end

        -- Money: re-cost at that batch, trimming until it fits.
        while batch > 0 do
            cost = 0
            for itemId, qty in pairs(needs) do
                local missing = math.max(0, qty * batch - (held[itemId] or 0))
                if missing > 0 then
                    cost = cost + missing * sources[itemId].price
                end
            end
            if cost <= money then
                break
            end
            batch = batch - 1
        end

        if batch > 0 and blockedBy then
            if blocker == nil or blockedBy.level < blocker.level then
                blocker = blockedBy
            end
        elseif batch > 0 then
            -- Nearer +1/+2 skills up best without breaking; using what it
            -- already carries is cheaper still; an upgrade for itself wins.
            local gap   = recipe.levels[idx] - level
            local score = 10 - math.abs(gap - 1.5) * 2 - cost / math.max(1, batch) / 200 + batch * 0.3
            if EvaluateBotGearItem(charId, recipe.result) > 0 then
                score = score + 5
            end
            if score > bestScore then
                best, bestScore = { recipe = recipe, batch = batch, cost = cost, skillId = skillId }, score
            end
        end
    end

    return best, blocker
end

-----------------------------------
-- The session
-----------------------------------

-- A partied crafter in town while its party isn't fighting: a short session
-- here, then back to the party (worldbots_party.lua calls this for members).
-- True if it sat down.
function craft.townSession(bot, charId, state, now, zoneId)
    if
        state.crafting or
        bot:isEngaged() or
        bot:getPartySize() <= 1 or
        not craft.isTown(zoneId) or
        not craft.wantsSession(bot, charId, state, now)
    then
        return false
    end

    for _, m in ipairs(GetBotParty(charId) or {}) do
        if m.engaged then
            state.nextCraftAt = now + 5 * 60 -- the party's fighting: later
            return false
        end
    end

    state.craftTown  = true
    xi.worldbots.internal.setGoal(charId, state, 'craft', zoneId) -- (keeps the goal it interrupts: worldbots.lua keepForErrand)
    return true
end

-- A partied crafter that hasn't crafted in OVERDUE_SEC (its party camping
-- out in the field all that time - 2 in 3 crafters were in a party, and those
-- almost never pass through a town): time to leave and craft, as it would to
-- buy spells. (worldbots_party.lua asks, for members.)
function craft.overdue(bot, charId, state, now)
    if
        craft.mainCraft(bot) == nil or
        bot:getMainLvl() < CRAFT_MIN_LEVEL or
        bot:getGil() < CRAFT_MIN_GIL or
        xi.worldbots.hire.isHired(state) or
        (xi.worldbots.campaign and not xi.worldbots.campaign.allowsCrafting(bot))
    then
        return false
    end

    timeShare(state, now) -- (makes craftTime: an hour's credit from now)
    local last = state.craftTime.last or state.craftTime.since
    return now - last >= OVERDUE_SEC
end

-- A town with something to craft from: a kit vendor, a guild shop or an
-- Auction House counter.
function craft.isTown(zoneId)
    if #kitVendorsIn(zoneId) > 0 or spotOf(zoneId, 'ah') ~= nil then
        return true
    end
    for _, spot in pairs(xi.worldbots.craftNpcs and xi.worldbots.craftNpcs.guildShops or {}) do
        if spot.zoneId == zoneId then
            return true
        end
    end
    return false
end

-- Walk to a spot for the next step.
local function walkTo(bot, state, spot)
    local zone   = bot:getZone()
    local target = zone and zone:getRandomNavmeshPoint({ x = spot.x, y = spot.y, z = spot.z }, 2.5) or spot
    state.walk = { target = target, attempts = 0, bestDist = math.huge, purpose = 'craft' }
    state.walking, state.walkOrderAt = false, nil
end

-- Starts a session in this town. False if there's nothing worth doing here.
-- Plans a session here: { steps, pick } or nil. (Used to start one, and to
-- switch to something else when the shopping comes up short.)
local function planSession(bot, charId, state, now, zoneId, reliable)
    local main = craft.mainCraft(bot)
    if main == nil or FindBotRecipes == nil then
        return nil
    end

    local skills  = GetBotCraftSkills(charId)
    local inv     = GetBotInventoryCounts(charId)
    local mog     = spotOf(zoneId, 'mog')
    local carried = GetBotStoredCounts and GetBotStoredCounts(charId, false) or {}
    local stored  = (mog and GetBotStoredCounts) and GetBotStoredCounts(charId, true) or carried
    -- What it owns that it can get at here: its bags, and its Safe and
    -- Storage when its Mog House is in this town.
    local held = {}
    for _, counts in ipairs({ inv, stored }) do
        for itemId, qty in pairs(counts) do
            held[itemId] = (held[itemId] or 0) + qty
        end
    end
    local sources = sourcesIn(bot, charId, zoneId, skills, reliable)
    local money   = math.floor(math.max(0, xi.worldbots.shop.budget(bot)) * BUDGET_SHARE)
    local steps   = {}

    -- Ranks earned (skill at its rank's cap): taken now - no guild test.
    if craft.rankUp(bot, charId) > 0 then
        skills = GetBotCraftSkills(charId)
    end

    local pick = nil

    -- An order from another bot it can make (worldbots_orders.lua): first.
    local order = xi.worldbots.orders and xi.worldbots.orders.claimFor(bot, charId, skills, now)
    if order then
        local recipe, cost, ok = order.recipe, 0, true
        for itemId, qty in pairs(needsOf(recipe)) do
            local missing = math.max(0, qty - (held[itemId] or 0))
            if missing > 0 then
                local src = not avoided(charId, 'items', itemId) and sources[itemId] or nil
                if not src or (src.stock or 0) < missing then
                    ok = false
                    break
                end
                cost = cost + missing * src.price
            end
        end
        if ok and cost <= money then
            local top, topLevel = main, -1
            for j = 1, 8 do
                if (recipe.levels[j] or 0) > topLevel then
                    top, topLevel = 48 + j, recipe.levels[j]
                end
            end
            pick = { recipe = recipe, batch = 1, cost = cost, skillId = top, order = order }
        end
    end

    -- Raid supply restock: skilled crafters (40+) top up low-stock endgame consumables
    -- on the Auction House (Silent Oil, Prism Powder, raid food, Shihei).
    local mainLv = skills[craftIndex(main)] and math.floor(skills[craftIndex(main)].level) or 0
    local raidSupplyChance = xi.worldbots.events and xi.worldbots.events.mod and xi.worldbots.events.mod('raidSupplyChance', 0.35) or 0.35
    if pick == nil and mainLv >= 40 and FindBotRecipes and GetBotAuctionMarket and math.random() < raidSupplyChance then
        local RAID_SUPPLIES = {
            xi.item.SILENT_OIL, xi.item.PRISM_POWDER, xi.item.SOLE_SUSHI,
            xi.item.MEAT_MITHKABOB, xi.item.TAVNAZIAN_TACO, xi.item.SHIHEI,
        }
        local needSet = {}
        for _, sid in ipairs(RAID_SUPPLIES) do
            if sid and sid > 0 then
                local mkt = GetBotAuctionMarket(0, sid, true)
                if (mkt and mkt.stock or 0) < 4 then
                    needSet[sid] = true
                end
            end
        end
        if next(needSet) ~= nil then
            local idx = craftIndex(main)
            for _, recipe in ipairs(FindBotRecipes(idx, 1, mainLv) or {}) do
                if needSet[recipe.result] and not avoided(charId, 'recipes', recipe.id) then
                    local ok, perCost = true, 0
                    for j = 1, 8 do
                        local req = recipe.levels and recipe.levels[j] or 0
                        if req > 0 and (skills[j] == nil or math.floor(skills[j].level) < req) then
                            ok = false
                            break
                        end
                    end
                    if ok then
                        for itemId, qty in pairs(needsOf(recipe)) do
                            local missing = math.max(0, qty - (held[itemId] or 0))
                            if missing > 0 then
                                local src = not avoided(charId, 'items', itemId) and sources[itemId] or nil
                                if not src or (src.stock or 0) < missing then
                                    ok = false
                                    break
                                end
                                perCost = perCost + missing * src.price
                            end
                        end
                    end
                    if ok and perCost > 0 and perCost <= money then
                        local batch = math.min(6, math.max(1, math.floor(money / perCost)))
                        pick = { recipe = recipe, batch = batch, cost = perCost * batch, skillId = main }
                        break
                    end
                end
            end
        end
    end

    -- A recipe to skill up on: the main craft, or the sub it needs.
    if pick == nil then
        local blocker, wideBlocker
        pick, blocker = pickRecipe(bot, charId, main, skills, held, sources, money)
        if pick == nil then
            pick, wideBlocker = pickRecipe(bot, charId, main, skills, held, sources, money, true)
            blocker = blocker or wideBlocker
        end
        if pick == nil and blocker then
            -- (skills: re-read - a sub craft's rank decides its kits)
            pick = pickRecipe(bot, charId, blocker.skillId, skills, held, sources, money) or
                pickRecipe(bot, charId, blocker.skillId, skills, held, sources, money, true)
        end
    end

    -- Recipes it could make here but for a sub craft: a kit of its main
    -- craft isn't blocked by anything - that's checked above with the
    -- general vendor among the sources.

    if pick then
        -- What one of these costs to make, at today's prices (what it has
        -- counted at what it would cost to buy): its listing never goes
        -- below that (worldbots_ah.lua - craft.costOf).
        local perSynth = 0
        for itemId, qty in pairs(needsOf(pick.recipe)) do
            local src = sources[itemId]
            perSynth = perSynth + qty * (src and src.price or 0)
        end
        if perSynth > 0 and pick.recipe.result then
            craft.noteCost(bot, pick.recipe.result, math.floor(perSynth / math.max(1, pick.recipe.resultQty or 1)))
        end

        -- Shopping: what's missing, grouped by seller.
        -- What it owns but isn't carrying: out of the bags now, out of the
        -- Safe at its Mog House; whatever's still missing, from the sellers.
        local fromBags, fromHome, bySeller = {}, {}, {}
        for itemId, qty in pairs(needsOf(pick.recipe)) do
            local short = math.max(0, qty * pick.batch - (inv[itemId] or 0))
            local bag   = math.min(short, carried[itemId] or 0)
            short       = short - bag
            local home  = math.min(short, math.max(0, (stored[itemId] or 0) - (carried[itemId] or 0)))
            short       = short - home
            if bag > 0 then
                fromBags[itemId] = bag
            end
            if home > 0 then
                fromHome[itemId] = home
            end
            if short > 0 then
                local src = sources[itemId]
                local key = src.kind .. src.npcId
                bySeller[key] = bySeller[key] or { kind = 'buy', source = src.kind, npcId = src.npcId, spot = src.spot, items = {} }
                table.insert(bySeller[key].items, { itemId = itemId, qty = short, offer = src })
            end
        end

        if next(fromBags) and RetrieveBotItems then
            RetrieveBotItems(charId, fromBags, false)
        end
        if next(fromHome) then
            table.insert(steps, { kind = 'safe', spot = mog, items = fromHome })
        end
        for _, step in pairs(bySeller) do
            table.insert(steps, step)
        end
        table.insert(steps, { kind = 'synth' })
    end

    if #steps == 0 then
        return nil
    end

    return { steps = steps, pick = pick, skillBefore = pick and skills[craftIndex(pick.skillId)].level or nil, main = main }
end

local function describePick(pick)
    local kit = false
    for itemId in pairs(pick.recipe.ingredients) do
        local name = GetReadOnlyItem(itemId)
        kit = kit or (name and string.find(name:getName(), '_kit_') ~= nil)
    end
    return itemName(pick.recipe.result) .. (kit and ' from a crafting kit' or '')
end

function craft.begin(bot, charId, state, now, zoneId)
    local plan = planSession(bot, charId, state, now, zoneId)
    if plan == nil then
        local main  = craft.mainCraft(bot)
        local skill = main and GetBotCraftSkills(charId)[craftIndex(main)]
        xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'craft', 'craft_nothing',
            string.format('%s found nothing %s could make in %s (%s %.1f, %d gil to spend)', bot:getName(),
                main and ('in ' .. CRAFTS[main]) or 'they', GetBotZoneName(zoneId), main and CRAFTS[main] or '?', skill and skill.level or 0,
                math.floor(math.max(0, xi.worldbots.shop.budget(bot)) * BUDGET_SHARE)),
            { craft = main and CRAFTS[main] or '', zone_id = zoneId, level = skill and skill.level or 0, cap = skill and skill.cap or 0,
              budget = math.floor(math.max(0, xi.worldbots.shop.budget(bot)) * BUDGET_SHARE), kits = #kitVendorsIn(zoneId) })

        -- Nothing it can make here. On to a town with a kit vendor of its
        -- craft (it can always make something there), else one with an
        -- Auction House - once per session, and not on a short session in town
        -- with its party.
        if not state.craftMovedOn and not state.craftTown then
            local main = craft.mainCraft(bot)
            local onward = (main and nearestKitTown(bot, zoneId, main)) or (spotOf(zoneId, 'ah') == nil and nearestAuctionTown(zoneId)) or nil
            if onward then
                state.craftMovedOn = onward
            end
        end
        return false
    end

    local pick = plan.pick
    state.crafting = {
        steps = plan.steps, index = 0, pick = pick, made = 0, broke = 0, startedAt = now,
        untilAt = now + (state.craftTown and TOWN_SESSION_SEC or SESSION_MAX_SEC),
        skillBefore = plan.skillBefore,
    }
    if pick then
        xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'craft', 'craft_session',
            string.format('%s sat down to do some %s (making %s)', bot:getName(), CRAFTS[pick.skillId],
                describePick(pick)),
            { craft = CRAFTS[pick.skillId], recipe = pick.recipe.id, batch = pick.batch })
    end
    return craft.next(bot, charId, state, now)
end

-- On to the next step: walks to its seller / guild master, or starts
-- synthesising. False when the session is over.
function craft.next(bot, charId, state, now)
    local c = state.crafting
    if c == nil or now >= c.untilAt then
        return false
    end

    c.index = c.index + 1
    local step = c.steps[c.index]
    if step == nil then
        return false
    end

    if step.kind == 'synth' then
        c.synthing = true
        c.nextSynthAt = now
        state.walk = nil
        return true
    end

    walkTo(bot, state, step.spot)
    return true
end

-- At a seller or the guild master (the walk's purpose 'craft' arrived).
function craft.arrived(bot, charId, state, now)
    local c    = state.crafting
    local step = c and c.steps[c.index]
    if step == nil then
        return
    end

    if step.kind == 'safe' then
        if RetrieveBotItems then
            RetrieveBotItems(charId, step.items, true)
        end
    elseif step.kind == 'buy' and step.source == 'ah' then
        for _, want in ipairs(step.items) do
            local o, got = want.offer, 0
            while got < want.qty do
                if BuyBotAuctionItem(charId, want.itemId, o.stack, o.limit) <= 0 then
                    c.short = true
                    c.missing = c.missing or {}
                    c.missing[want.itemId] = true
                    break
                end
                got = got + (o.stack and o.size or 1)
            end
        end
    elseif step.kind == 'buy' and step.source == 'general' then
        -- A general guild vendor: always open, never sold out.
        for _, want in ipairs(step.items) do
            local o, got = want.offer, 0
            while got < want.qty and bot:getGil() >= o.price do
                local n = o.single and 1 or (want.qty - got)
                if bot:getGil() < o.price * n or not bot:addItem(want.itemId, n) then
                    break
                end
                bot:delGil(o.price * n)
                got = got + n
            end
            if got < want.qty then
                c.short = true
                c.missing = c.missing or {}
                c.missing[want.itemId] = true
            end
        end
    elseif step.kind == 'buy' then
        if step.source == 'guild' then
            local npc = GetNPCByID(step.npcId)
            for _, want in ipairs(step.items) do
                local r = npc and xi.guildShops.onPlayerBuy(bot, npc, want.itemId, want.qty)
                if r == nil or (r.tradeCode or -1) <= 0 then
                    c.short = true -- closed, or sold out since
                    c.missing = c.missing or {}
                    c.missing[want.itemId] = true
                end
            end
        else
            local items = BrowseBotShop(charId, step.npcId)
            for _, want in ipairs(step.items) do
                local bought = false
                for _, item in ipairs(items) do
                    if item.itemId == want.itemId then
                        bought = BuyBotShopItem(charId, item.index, want.qty)
                        break
                    end
                end
                c.short = c.short or not bought
                if not bought then
                    c.missing = c.missing or {}
                    c.missing[want.itemId] = true
                end
            end
        end
    end

    -- Came up short: rather than give up, something it can make from what
    -- it has and can still get here - the general vendor's basics and kits
    -- among them. Once per session.
    if c.short and not c.switched then
        for itemId in pairs(c.missing or {}) do
            avoidFor(charId, 'items', itemId)
        end
        avoidFor(charId, 'recipes', c.pick.recipe.id)

        local from = c.pick.recipe.result
        local plan = planSession(bot, charId, state, now, bot:getZoneID(), true)
        if plan and plan.pick then
            local names = {}
            for itemId in pairs(c.missing or {}) do
                table.insert(names, itemName(itemId))
            end
            state.crafting = {
                steps = plan.steps, index = 0, pick = plan.pick, made = 0, broke = 0, startedAt = c.startedAt,
                untilAt = math.max(c.untilAt, now + 3 * 60), skillBefore = plan.skillBefore, switched = true,
            }
            xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'craft', 'craft_switched',
                string.format('%s could not get %s for %s, so made %s instead', bot:getName(),
                    #names > 0 and table.concat(names, ', ') or 'everything', itemName(from), describePick(plan.pick)),
                { craft = CRAFTS[plan.pick.skillId], recipe = plan.pick.recipe.id, from_recipe = c.pick.recipe.id })
        end
    end
end

-- Per tick while synthesising. True = it's busy crafting (stands still).
function craft.step(bot, charId, state, now)
    local c = state.crafting
    if c == nil or not c.synthing then
        return false
    end

    if IsBotSynthing(charId) then
        return true
    end

    if now < c.nextSynthAt then
        return true
    end

    if c.made >= c.pick.batch or now >= c.untilAt then
        state.craftDone = true
        craft.finish(bot, charId, state, now)
        return false
    end

    -- No room in the bag for what it makes: stop here. The engine takes the
    -- ingredients before it hands over the result, so a synth with a full bag
    -- loses them for nothing (Yvette, result 792: "had no room for result,
    -- the ingredients are already spent"). A player's client won't let them
    -- try; a bot has to check.
    if bot:getFreeSlotsCount(0) == 0 then
        if c.made == 0 then
            c.refused = 'its bag was full'
        end
        state.craftDone = true
        craft.finish(bot, charId, state, now)
        return false
    end

    if StartBotSynth(charId, c.pick.recipe.id) then
        c.made        = c.made + 1
        c.nextSynthAt = now + SYNTH_GAP_SEC
        made[charId]  = made[charId] or {}
        made[charId][c.pick.recipe.result] = true
        return true
    end

    -- Refused with everything in the bag: once more, a moment later. (A shop
    -- just used leaves its trade container open; the engine refuses the first
    -- synth after and clears it - Prompto's Windurstian Bow.)
    if not c.retried then
        local inv, all = GetBotInventoryCounts(charId), true
        for itemId, qty in pairs(needsOf(c.pick.recipe)) do
            all = all and (inv[itemId] or 0) >= qty
        end
        if all then
            c.retried     = true
            c.nextSynthAt = now + 2
            return true
        end
    end

    -- Out of something (a break used it up, or a seller ran short) - or the
    -- engine refused. Why, for the log when nothing got made.
    if c.made == 0 then
        local inv, why = GetBotInventoryCounts(charId), nil
        for itemId, qty in pairs(needsOf(c.pick.recipe)) do
            if (inv[itemId] or 0) < qty then
                why = why or ('no ' .. itemName(itemId) .. ' in its bag')
            end
        end
        c.refused = why or (bot:isEngaged() and 'it was in a fight') or 'the synthesis was refused'
    end
    state.craftDone = true
    craft.finish(bot, charId, state, now)
    return false
end

-- The session is over: put new gear on, note the time spent.
function craft.finish(bot, charId, state, now)
    local c = state.crafting
    state.crafting  = nil
    state.craftTown = nil
    if c == nil then
        return
    end

    timeShare(state, now)
    state.craftTime.used = state.craftTime.used + (now - c.startedAt)
    if c.made > 0 then
        state.craftTime.last = now
    end

    if c.made == 0 and c.pick then
        local names = {}
        for itemId in pairs(c.missing or {}) do
            table.insert(names, itemName(itemId))
            avoidFor(charId, 'items', itemId)
        end

        -- Nothing made: try something else next time.
        avoidFor(charId, 'recipes', c.pick.recipe.id)
        local text
        if #names > 0 then
            text = string.format('%s could not get everything to make %s (short of %s)', bot:getName(), itemName(c.pick.recipe.result), table.concat(names, ', '))
        elseif c.refused then
            text = string.format('%s could not make %s: %s', bot:getName(), itemName(c.pick.recipe.result), c.refused)
        else
            text = string.format('%s could not get everything to make %s', bot:getName(), itemName(c.pick.recipe.result))
        end
        xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'craft', 'craft_failed', text,
            { craft = CRAFTS[c.pick.skillId], recipe = c.pick.recipe.id, missing = table.concat(names, ', '),
              refused = c.refused, switched = c.switched or false })
    end

    craft.rankUp(bot, charId) -- reached a cap this session: the next rank, now

    -- Made for an order: off to its customer, and paid (worldbots_orders.lua).
    if c.pick and c.pick.order and xi.worldbots.orders then
        pcall(xi.worldbots.orders.deliver, bot, charId, c.pick.order)
    end

    if c.made > 0 and c.pick then
        local after = GetBotCraftSkills(charId)[craftIndex(c.pick.skillId)].level
        xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'craft', 'craft_done',
            string.format('%s finished crafting: %d synth%s of %s (%s %.1f -> %.1f)', bot:getName(), c.made, c.made == 1 and '' or 's',
                itemName(c.pick.recipe.result),
                CRAFTS[c.pick.skillId], c.skillBefore or after, after),
            { craft = CRAFTS[c.pick.skillId], synths = c.made, from = c.skillBefore, to = after })
        ManageBotInventory(charId)
        xi.worldbots.gear.plan(bot, charId, state)
    end
end

function craft.describe(bot, charId)
    local main = craft.mainCraft(bot)
    if main == nil then
        return 'not a crafter'
    end
    local parts = {}
    for i, s in ipairs(GetBotCraftSkills(charId)) do
        if s.level > 0 or 48 + i == main then
            table.insert(parts, string.format('%s %.1f (rank %d)', CRAFTS[48 + i], s.level, s.rank))
        end
    end
    return string.format('main %s: %s', CRAFTS[main], table.concat(parts, ', '))
end

return craft
