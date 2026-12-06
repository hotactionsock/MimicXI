-----------------------------------
-- xi.worldbots.fish - FFXI Fishing driven by Cooking crafter demand + Lu Shang's.
--
-- Bots fish at iconic coastal docks, towns, and bays (Port Windurst, Port
-- Bastok, Selbina, Mhaura, Qufim Island, Bibiki Bay, Whitegate, Nashmau),
-- feeding Cooking crafters with Sole, Bream, Nebimonite, Sardines, Tuna,
-- and Moat Carp. Dedicated fishers who catch LU_SHANG_CARP_GOAL Moat Carp
-- earn a real Lu Shang's Fishing Rod (17386) and a Chronicle headline.
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.fish = xi.worldbots.fish or {}

local fish = xi.worldbots.fish

local FISH_MIN_LEVEL     = 10
local CHECK_COOLDOWN_SEC = 30 * 60
local SESSION_GAP_SEC    = 80 * 60
local CAST_GAP_SEC       = 15
local SESSION_MAX_SEC    = 7 * 60
local MAX_CASTS          = 10
local BAIT_COST_GIL      = 35
local DEMAND_TTL_SEC     = 6 * 3600
local FISH_SKILL_VAR     = '[WB]FishSkill'
local MOAT_CARP_VAR      = '[WB]MoatCarp'
local LU_SHANG_ROD_ID    = 17386
local LU_SHANG_CARP_GOAL = 250 -- seasonal pace for Lu Shang's Fishing Rod

-- Authentic FFXI fishing spots: { zoneId, safeLvl, spot = {x,y,z}, catches = { { weight, itemName, minSkill }, ... } }
local FISH_SPOTS =
{
    {
        zoneId = xi.zone.PORT_WINDURST, safeLvl = 1,
        spot = { -160.0, -4.0, 96.0 },
        catches = {
            { 35, 'MOAT_CARP',       0 },
            { 25, 'CRAYFISH',        0 },
            { 20, 'BASTORE_SARDINE', 0 },
            { 20, 'YELLOW_GLOBE',   10 },
        },
    },
    {
        zoneId = xi.zone.PORT_BASTOK, safeLvl = 1,
        spot = { -75.0, 2.0, -45.0 },
        catches = {
            { 35, 'BASTORE_SARDINE', 0 },
            { 25, 'MOAT_CARP',       0 },
            { 20, 'COBALT_JELLYFISH', 0 },
            { 20, 'BASTORE_BREAM',  35 },
        },
    },
    {
        zoneId = xi.zone.SELBINA, safeLvl = 15,
        spot = { 18.0, -7.0, 42.0 },
        catches = {
            { 30, 'NEBIMONITE',      15 },
            { 30, 'BASTORE_BREAM',   30 },
            { 20, 'NOSTEAUS_HERRING', 20 },
            { 20, 'BASTORE_SARDINE',  0 },
        },
    },
    {
        zoneId = xi.zone.MHAURA, safeLvl = 15,
        spot = { 12.0, -3.4, 15.0 },
        catches = {
            { 30, 'NEBIMONITE',      15 },
            { 30, 'SHALL_SHELL',     20 },
            { 20, 'OGRE_EEL',        25 },
            { 20, 'BASTORE_BREAM',   30 },
        },
    },
    {
        zoneId = xi.zone.QUFIM_ISLAND, safeLvl = 25,
        spot = { -225.0, -20.0, 255.0 },
        catches = {
            { 35, 'BLACK_SOLE',      40 },
            { 25, 'TIGER_COD',       20 },
            { 25, 'NEBIMONITE',      15 },
            { 15, 'GIANT_CATFISH',   25 },
        },
    },
    {
        zoneId = xi.zone.BIBIKI_BAY, safeLvl = 50,
        spot = { 490.0, -3.0, 725.0 },
        catches = {
            { 35, 'BLACK_SOLE',      40 },
            { 30, 'GUGRU_TUNA',      35 },
            { 20, 'SHALL_SHELL',     15 },
            { 15, 'BHEFHEL_MARLIN',  50 },
        },
    },
    {
        zoneId = xi.zone.AHT_URHGAN_WHITEGATE, safeLvl = 50,
        spot = { -11.0, 2.0, -135.0 },
        catches = {
            { 35, 'BLACK_SOLE',      35 },
            { 30, 'GUGRU_TUNA',      30 },
            { 20, 'BASTORE_BREAM',   25 },
            { 15, 'NEBIMONITE',      10 },
        },
    },
    {
        zoneId = xi.zone.NASHMAU, safeLvl = 50,
        spot = { 11.0, 2.0, -95.0 },
        catches = {
            { 35, 'BLACK_SOLE',      35 },
            { 30, 'GUGRU_TUNA',      30 },
            { 20, 'GIANT_CATFISH',   20 },
            { 15, 'BHEFHEL_MARLIN',  45 },
        },
    },
}

fish.demand = fish.demand or {} -- itemId -> { priority, count, at }
local demand = fish.demand
local itemSpots = nil

local function ensureIndex()
    if itemSpots ~= nil then
        return
    end
    itemSpots = {}
    for _, sp in ipairs(FISH_SPOTS) do
        sp.resolved = {}
        for _, c in ipairs(sp.catches) do
            local id = xi.item and xi.item[c[2]]
            if id and id > 0 then
                table.insert(sp.resolved, { weight = c[1], itemId = id, minSkill = c[3] or 0, name = c[2] })
                itemSpots[id] = itemSpots[id] or {}
                table.insert(itemSpots[id], sp)
            end
        end
    end
end

local function itemLabel(itemId)
    local item = GetReadOnlyItem and GetReadOnlyItem(itemId)
    if item and xi.worldbots.log and xi.worldbots.log.humanName then
        return xi.worldbots.log.humanName(item:getName())
    end
    return tostring(itemId)
end

function fish.recordDemand(itemId, qty, priority)
    ensureIndex()
    if itemId == nil or itemSpots[itemId] == nil then
        return false
    end
    local now = GetSystemTime()
    local cur = demand[itemId]
    if cur and now < cur.at + DEMAND_TTL_SEC then
        cur.priority = math.min(20, cur.priority + (priority or 1))
        cur.count    = cur.count + (qty or 1)
        cur.at       = now
    else
        demand[itemId] = { priority = priority or 1, count = qty or 1, at = now }
    end
    return true
end

-- opts.campaign: a fishing campaign's trip (worldbots_campaign.lua) - no
-- cooldowns or chance roll.
function fish.consider(bot, charId, state, now, zoneId, opts)
    ensureIndex()
    opts = opts or {}
    if opts.campaign then
        if bot:getMainLvl() < FISH_MIN_LEVEL or bot:getPartySize() > 1 or bot:getFreeSlotsCount() < 4 then
            return nil
        end
    elseif
        bot:getMainLvl() < FISH_MIN_LEVEL or
        bot:getPartySize() > 1 or
        bot:getFreeSlotsCount() < 4 or
        now < (state.nextFishCheckAt or 0) or
        now < (state.nextFishAt or 0) or
        (xi.worldbots.endgame and xi.worldbots.endgame.busy and xi.worldbots.endgame.busy(charId)) or
        (xi.worldbots.campaign and xi.worldbots.campaign.get and xi.worldbots.campaign.get(bot)) or
        (xi.worldbots.hire and xi.worldbots.hire.isHired(state))
    then
        return nil
    end
    if not opts.campaign then
    state.nextFishCheckAt = now + CHECK_COOLDOWN_SEC

    local isCook   = xi.worldbots.craft and xi.worldbots.craft.mainCraft and xi.worldbots.craft.mainCraft(bot) == 56
    local isCapped = xi.worldbots.capped and xi.worldbots.capped.is and xi.worldbots.capped.is(bot)
    local chance   = isCook and 0.35 or (isCapped and 0.18 or 0.12)
    if math.random() > chance then
        return nil
    end
    end

    local lvl = bot:getMainLvl()
    local bestSpot, bestScore = nil, -1

    -- 1. Check live Cooking demand first
    for itemId, d in pairs(demand) do
        if now >= d.at + DEMAND_TTL_SEC then
            demand[itemId] = nil
        else
            for _, sp in ipairs(itemSpots[itemId] or {}) do
                local okGate = not (xi.worldbots.quests and not xi.worldbots.quests.mayEnter(bot, sp.zoneId))
                local routeOk = (sp.zoneId == zoneId) or (GetBotRouteNextLine and GetBotRouteNextLine(zoneId, sp.zoneId, charId) ~= nil)
                if okGate and routeOk and lvl >= sp.safeLvl then
                    local sc = d.priority * 10 + (sp.zoneId == zoneId and 40 or 0) + math.random(1, 8)
                    if sc > bestScore then
                        bestSpot, bestScore = sp, sc
                    end
                end
            end
        end
    end

    -- 2. Fallback: pick an accessible coastal/city fishing spot
    if bestSpot == nil then
        local ok = {}
        for _, sp in ipairs(FISH_SPOTS) do
            local okGate = not (xi.worldbots.quests and not xi.worldbots.quests.mayEnter(bot, sp.zoneId))
            local routeOk = (sp.zoneId == zoneId) or (GetBotRouteNextLine and GetBotRouteNextLine(zoneId, sp.zoneId, charId) ~= nil)
            if okGate and routeOk and lvl >= sp.safeLvl and #sp.resolved > 0 then
                table.insert(ok, sp)
            end
        end
        if #ok > 0 then
            bestSpot = ok[math.random(1, #ok)]
        end
    end

    if bestSpot == nil then
        return nil
    end
    return { kind = 'fish', zoneId = bestSpot.zoneId, spot = bestSpot.spot, catches = bestSpot.resolved }
end

local function finishFishing(bot, charId, state, now, f)
    local parts, total = {}, 0
    for itemId, qty in pairs(f.got or {}) do
        total = total + qty
        table.insert(parts, string.format('%dx %s', qty, itemLabel(itemId)))
        if demand[itemId] then
            demand[itemId].count = math.max(0, demand[itemId].count - qty)
            if demand[itemId].count == 0 then
                demand[itemId] = nil
            end
        end
    end
    if total > 0 and xi.worldbots.log then
        xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'craft', 'gather_fish',
            string.format('%s went fishing in %s and caught %s', bot:getName(), GetBotZoneName(f.zoneId), table.concat(parts, ', ')),
            { zone_id = f.zoneId, total = total })
        state.nextAhTripAt = math.min(state.nextAhTripAt or now, now + 60)
    end
    state.fishing        = nil
    state.goal           = nil
    state.walk           = nil
    state.nextFishAt     = now + SESSION_GAP_SEC
    state.nextGoalCheckAt = now + 10
end

function fish.step(bot, charId, state, now, zoneId)
    ensureIndex()
    local goal = state.goal
    if goal == nil or goal.kind ~= 'fish' or zoneId ~= goal.zoneId then
        return false
    end

    local f = state.fishing
    if f == nil then
        f = {
            zoneId    = zoneId,
            spot      = goal.spot,
            catches   = goal.catches,
            startedAt = now,
            nextActAt = now + 2,
            casts     = 0,
            got       = {},
            walked    = false,
        }
        state.fishing = f
    end

    if state.inCombat or bot:isDead() or bot:getFreeSlotsCount() < 2 or f.casts >= MAX_CASTS or now >= f.startedAt + SESSION_MAX_SEC then
        finishFishing(bot, charId, state, now, f)
        return true
    end

    if now < f.nextActAt then
        return true
    end

    if not f.walked and f.spot and WalkBotTo then
        f.walked = true
        pcall(WalkBotTo, charId, f.spot[1], f.spot[2], f.spot[3])
        f.nextActAt = now + 10
        return true
    end

    f.casts     = f.casts + 1
    f.nextActAt = now + CAST_GAP_SEC

    if bot:getGil() >= BAIT_COST_GIL then
        bot:delGil(BAIT_COST_GIL)
    end

    local sk = bot:getCharVar(FISH_SKILL_VAR) or 0
    local eligible, totalW = {}, 0
    for _, c in ipairs(f.catches or {}) do
        if sk + 15 >= (c.minSkill or 0) then
            table.insert(eligible, c)
            totalW = totalW + c.weight
        end
    end

    if #eligible > 0 and totalW > 0 and math.random() < 0.72 then
        local r, acc, pick = math.random() * totalW, 0, eligible[#eligible]
        for _, c in ipairs(eligible) do
            acc = acc + c.weight
            if r <= acc then pick = c; break end
        end
        if pick and pick.itemId and bot:addItem(pick.itemId) then
            f.got[pick.itemId] = (f.got[pick.itemId] or 0) + 1
            if xi.worldbots.campaign and xi.worldbots.campaign.onFished then
                xi.worldbots.campaign.onFished(bot)
            end
            if sk < 100 and math.random() < 0.35 then
                bot:setCharVar(FISH_SKILL_VAR, sk + 1)
            end
            -- Track Moat Carp toward Lu Shang's Fishing Rod!
            if pick.name == 'MOAT_CARP' and not bot:hasItem(LU_SHANG_ROD_ID) then
                local carp = (bot:getCharVar(MOAT_CARP_VAR) or 0) + 1
                bot:setCharVar(MOAT_CARP_VAR, carp)
                if carp >= LU_SHANG_CARP_GOAL and bot:getFreeSlotsCount() > 0 then
                    bot:addItem(LU_SHANG_ROD_ID)
                    if xi.worldbots.log then
                        xi.worldbots.log.event(bot, xi.worldbots.log.MAJOR, 'craft', 'fish_lu_shang',
                            string.format('%s completed the Moat Carp grind and earned Lu Shang\'s Fishing Rod!', bot:getName()),
                            { item = LU_SHANG_ROD_ID, carp = carp })
                    end
                end
            end
        end
    end

    return true
end

return fish
