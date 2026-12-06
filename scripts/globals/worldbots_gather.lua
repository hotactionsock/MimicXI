-----------------------------------
-- xi.worldbots.gather - HELM (Harvesting, Excavation, Logging, Mining),
-- Chocobo License unlock, and Chocobo Digging driven by live crafter demand.
--
-- How the loop works:
--   1. Crafters (worldbots_craft.lua) call gather.recordDemand(itemId, ...)
--      whenever a recipe or commission is blocked by a missing ingredient that
--      comes from HELM or Chocobo Digging.
--   2. Bots at Lv 20+ earn their Chocobo License (xi.ki.CHOCOBO_LICENSE) when
--      visiting Upper Jeuno (or on a short license errand).
--   3. Free Lv 15+ bots (crafters needing materials, capped bots, or
--      entrepreneurial gatherers) pick the highest-priority needed item, travel
--      to a safe retail HELM or Chocobo Digging zone, gather using the official
--      xi.helm.dataTable / xi.chocoboDig.digInfo drop tables, and then head to
--      the Auction House to list the materials for crafters to buy.
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.gather = xi.worldbots.gather or {}

local gather = xi.worldbots.gather

local GATHER_MIN_LEVEL   = 15
local LICENSE_MIN_LEVEL  = 20
local LICENSE_COST_GIL   = 500
local TOOL_COST_GIL      = 200   -- replacement Pickaxe / Hatchet / Sickle on break
local GREENS_COST_GIL    = 60    -- Gysahl Greens per chocobo dig
local DEMAND_TTL_SEC     = 6 * 3600
local CHECK_COOLDOWN_SEC = 25 * 60
local SESSION_GAP_SEC    = 75 * 60
local ATTEMPT_GAP_SEC    = 14    -- seconds between node swings / digs
local SESSION_MAX_SEC    = 7 * 60
local MAX_ATTEMPTS       = 9
local DIG_SKILL_VAR      = '[WB]DigSkill' -- 0..1000 (each 100 = 1 craftRank tier)

local HELM_NAMES =
{
    [xi.helmType.HARVESTING] = 'harvesting',
    [xi.helmType.EXCAVATION] = 'excavation',
    [xi.helmType.LOGGING]    = 'logging',
    [xi.helmType.MINING]     = 'mining',
}

local HELM_VERBS =
{
    [xi.helmType.HARVESTING] = 'harvested',
    [xi.helmType.EXCAVATION] = 'excavated',
    [xi.helmType.LOGGING]    = 'logged',
    [xi.helmType.MINING]     = 'mined',
}

-- Safe minimum bot level per gathering zone so low-level bots don't wander
-- into high-level aggro zones while gathering.
local ZONE_SAFE_LVL =
{
    [xi.zone.WEST_RONFAURE]        = 1,
    [xi.zone.EAST_RONFAURE]        = 1,
    [xi.zone.NORTH_GUSTABERG]      = 1,
    [xi.zone.SOUTH_GUSTABERG]      = 1,
    [xi.zone.WEST_SARUTABARUTA]    = 1,
    [xi.zone.EAST_SARUTABARUTA]    = 1,
    [xi.zone.ZERUHN_MINES]         = 5,
    [xi.zone.GHELSBA_OUTPOST]      = 15,
    [xi.zone.LA_THEINE_PLATEAU]    = 15,
    [xi.zone.KONSCHTAT_HIGHLANDS]  = 15,
    [xi.zone.TAHRONGI_CANYON]      = 15,
    [xi.zone.VALKURM_DUNES]        = 20,
    [xi.zone.BUBURIMU_PENINSULA]   = 20,
    [xi.zone.PALBOROUGH_MINES]     = 22,
    [xi.zone.GUSGEN_MINES]         = 25,
    [xi.zone.MAZE_OF_SHAKHRAMI]    = 25,
    [xi.zone.JUGNER_FOREST]        = 25,
    [xi.zone.PASHHOW_MARSHLANDS]   = 28,
    [xi.zone.MERIPHATAUD_MOUNTAINS]= 28,
    [xi.zone.CARPENTERS_LANDING]   = 32,
    [xi.zone.BATALLIA_DOWNS]       = 35,
    [xi.zone.ROLANBERRY_FIELDS]    = 35,
    [xi.zone.SAUROMUGUE_CHAMPAIGN] = 35,
    [xi.zone.YUHTUNGA_JUNGLE]      = 38,
    [xi.zone.YHOATOR_JUNGLE]       = 42,
    [xi.zone.EASTERN_ALTEPA_DESERT]= 42,
    [xi.zone.WESTERN_ALTEPA_DESERT]= 48,
    [xi.zone.BEAUCEDINE_GLACIER]   = 50,
    [xi.zone.XARCABARD]            = 55,
    [xi.zone.THE_SANCTUARY_OF_ZITAH] = 52,
    [xi.zone.BIBIKI_BAY]           = 55,
    [xi.zone.WAJAOM_WOODLANDS]     = 60,
    [xi.zone.BHAFLAU_THICKETS]     = 60,
    [xi.zone.IFRITS_CAULDRON]      = 65,
    [xi.zone.MOUNT_ZHAYOLM]        = 68,
    [xi.zone.CAEDARVA_MIRE]        = 68,
}

-- High-value HELM & Chocobo Digging crafting staples that always attract
-- gatherers when AH stock is low (even before a crafter hits a dead end).
local STAPLE_NAMES =
{
    'CHUNK_OF_DARKSTEEL_ORE', 'CHUNK_OF_GOLD_ORE', 'CHUNK_OF_MYTHRIL_ORE',
    'CHUNK_OF_PLATINUM_ORE', 'CHUNK_OF_IRON_ORE', 'CHUNK_OF_SILVER_ORE',
    'CHUNK_OF_ADAMAN_ORE', 'CHUNK_OF_ORICHALCUM_ORE', 'CHUNK_OF_KHROMA_ORE',
    'ELM_LOG', 'OAK_LOG', 'MAHOGANY_LOG', 'EBONY_LOG', 'ROSEWOOD_LOG',
    'PETRIFIED_LOG', 'MAPLE_LOG', 'YEW_LOG', 'ARROWWOOD_LOG', 'HOLLY_LOG',
    'CLUMP_OF_MOKO_GRASS', 'CLUMP_OF_RED_MOKO_GRASS', 'CLUMP_OF_MOHBWA_GRASS',
    'SPIDER_WEB', 'GIANT_FEMUR', 'CORAL_FRAGMENT', 'DEMON_HORN',
    'HANDFUL_OF_WYVERN_SCALES', 'BLACK_CHOCOBO_FEATHER', 'FLINT_STONE',
}

gather.demand = gather.demand or {} -- itemId -> { priority, count, at, skillId }
local demand  = gather.demand

local itemSources   = nil -- itemId -> { { mode, helmType, zoneId, weight, points, minRank }, ... }
local stapleIds     = nil
local digZonesList  = nil

local function ensureTables()
    if itemSources ~= nil then
        return
    end
    itemSources  = {}
    stapleIds    = {}
    digZonesList = {}

    if xi.helm == nil or xi.helm.dataTable == nil then
        pcall(require, 'scripts/globals/hobbies/helm/data')
    end
    if xi.chocoboDig == nil or xi.chocoboDig.digInfo == nil then
        pcall(require, 'scripts/globals/hobbies/chocobo_digging/data')
    end

    -- Index HELM tables
    for helmType, hdata in pairs((xi.helm and xi.helm.dataTable) or {}) do
        if type(hdata) == 'table' and type(hdata.zone) == 'table' then
            for zoneId, zdata in pairs(hdata.zone) do
                if ZONE_SAFE_LVL[zoneId] and type(zdata.drops) == 'table' and type(zdata.points) == 'table' and #zdata.points > 0 then
                    for _, d in ipairs(zdata.drops) do
                        local weight, itemId = d[1], d[2]
                        if itemId and itemId > 0 and weight and weight > 0 then
                            itemSources[itemId] = itemSources[itemId] or {}
                            table.insert(itemSources[itemId], {
                                mode     = 'helm',
                                helmType = helmType,
                                zoneId   = zoneId,
                                weight   = weight,
                                points   = zdata.points,
                                minRank  = 0,
                            })
                        end
                    end
                end
            end
        end
    end

    -- Index Chocobo Digging tables
    for zoneId, layers in pairs((xi.chocoboDig and xi.chocoboDig.digInfo) or {}) do
        if ZONE_SAFE_LVL[zoneId] and type(layers) == 'table' then
            table.insert(digZonesList, zoneId)
            for layerId, rows in pairs(layers) do
                if type(rows) == 'table' and layerId ~= (xi.chocoboDig.layer and xi.chocoboDig.layer.TREASURE) then
                    for _, row in ipairs(rows) do
                        local itemId, weight, minRank = row[1], row[2], row[3] or 0
                        if itemId and itemId > 0 and weight and weight > 0 then
                            itemSources[itemId] = itemSources[itemId] or {}
                            table.insert(itemSources[itemId], {
                                mode     = 'dig',
                                zoneId   = zoneId,
                                weight   = weight,
                                minRank  = minRank,
                            })
                        end
                    end
                end
            end
        end
    end

    for _, name in ipairs(STAPLE_NAMES) do
        local id = xi.item and xi.item[name]
        if id and itemSources[id] then
            stapleIds[id] = true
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

function gather.isGatheredMaterial(itemId)
    ensureTables()
    return itemId ~= nil and itemSources[itemId] ~= nil
end

-- Called by worldbots_craft.lua when a recipe or commission cannot find a
-- required ingredient from vendors or the AH.
function gather.recordDemand(itemId, qty, priority, skillId)
    ensureTables()
    if itemId == nil or itemSources[itemId] == nil then
        return false
    end
    local now = GetSystemTime()
    local cur = demand[itemId]
    if cur and now < cur.at + DEMAND_TTL_SEC then
        cur.priority = math.min(20, cur.priority + (priority or 1))
        cur.count    = cur.count + (qty or 1)
        cur.at       = now
    else
        demand[itemId] = { priority = priority or 1, count = qty or 1, at = now, skillId = skillId }
    end
    return true
end

-- Grant Chocobo License at Lv 20+ when visiting Upper Jeuno (Brutus / Stables).
function gather.tryUnlockLicense(bot, charId, now, zoneId)
    if bot == nil or bot:getMainLvl() < LICENSE_MIN_LEVEL then
        return false
    end
    if bot:hasKeyItem(xi.ki.CHOCOBO_LICENSE) then
        return false
    end
    if zoneId ~= xi.zone.UPPER_JEUNO then
        return false
    end
    if bot:getGil() < LICENSE_COST_GIL then
        return false
    end
    bot:delGil(LICENSE_COST_GIL)
    bot:addKeyItem(xi.ki.CHOCOBO_LICENSE)
    if xi.worldbots.log then
        xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'quest', 'chocobo_license',
            string.format('%s earned their Chocobo License in Upper Jeuno', bot:getName()),
            { zone = 'Upper Jeuno' })
    end
    return true
end

local function digRankOf(bot)
    local sk = bot:getCharVar(DIG_SKILL_VAR) or 0
    return math.min(8, math.floor(sk / 100))
end

local function bestSourceForItem(bot, charId, zoneId, itemId, helmType)
    local srcs = itemSources[itemId]
    if not srcs then
        return nil
    end
    local lvl       = bot:getMainLvl()
    local hasLic    = bot:hasKeyItem(xi.ki.CHOCOBO_LICENSE)
    local digRank   = digRankOf(bot)
    local best, bestScore = nil, -1
    for _, s in ipairs(srcs) do
        local safeLvl = ZONE_SAFE_LVL[s.zoneId] or 99
        local okMode  = (s.mode == 'helm') or (s.mode == 'dig' and hasLic and digRank >= (s.minRank or 0))
        local okGate  = not (xi.worldbots.quests and not xi.worldbots.quests.mayEnter(bot, s.zoneId))
        local okType  = helmType == nil or (s.mode == 'helm' and s.helmType == helmType)
        if okMode and okGate and okType and lvl >= safeLvl then
            local routeOk = (s.zoneId == zoneId) or (GetBotRouteNextLine and GetBotRouteNextLine(zoneId, s.zoneId, charId) ~= nil)
            if routeOk then
                local sc = s.weight + (s.zoneId == zoneId and 400 or 0) + (s.mode == 'dig' and 80 or 0)
                if sc > bestScore then
                    best, bestScore = s, sc
                end
            end
        end
    end
    return best
end

-- Decide whether a free solo bot wants to go on a HELM / Chocobo Digging trip
-- (or head to Upper Jeuno to earn its Chocobo License first).
-- opts.campaign: a gathering campaign's trip (worldbots_campaign.lua) - no
-- cooldowns, no chance roll, no licence errand; opts.helmType keeps it to
-- one HELM type (mining, logging...).
function gather.consider(bot, charId, state, now, zoneId, opts)
    ensureTables()
    opts = opts or {}
    if opts.campaign then
        if bot:getMainLvl() < GATHER_MIN_LEVEL or bot:getPartySize() > 1 or bot:getFreeSlotsCount() < 4 then
            return nil
        end
    elseif
        bot:getMainLvl() < GATHER_MIN_LEVEL or
        bot:getPartySize() > 1 or
        bot:getFreeSlotsCount() < 4 or
        now < (state.nextGatherCheckAt or 0) or
        now < (state.nextGatherAt or 0) or
        (xi.worldbots.endgame and xi.worldbots.endgame.busy and xi.worldbots.endgame.busy(charId)) or
        (xi.worldbots.campaign and xi.worldbots.campaign.get and xi.worldbots.campaign.get(bot)) or
        (xi.worldbots.hire and xi.worldbots.hire.isHired(state))
    then
        return nil
    end
    local helmType = opts.helmType
    if not opts.campaign then
    state.nextGatherCheckAt = now + CHECK_COOLDOWN_SEC

    -- Unlock Chocobo License on Upper Jeuno visits automatically.
    gather.tryUnlockLicense(bot, charId, now, zoneId)

    -- Lv 20+ without Chocobo License: occasionally make a trip to Upper Jeuno for it.
    if bot:getMainLvl() >= LICENSE_MIN_LEVEL and not bot:hasKeyItem(xi.ki.CHOCOBO_LICENSE) and bot:getGil() >= LICENSE_COST_GIL + 500 then
        if math.random() < 0.18 and GetBotRouteNextLine and GetBotRouteNextLine(zoneId, xi.zone.UPPER_JEUNO, charId) ~= nil then
            return { kind = 'license', zoneId = xi.zone.UPPER_JEUNO }
        end
    end

    -- Higher interest for crafters, capped 75s, and entrepreneurial bots.
    local isCrafter = xi.worldbots.craft and xi.worldbots.craft.mainCraft and xi.worldbots.craft.mainCraft(bot) ~= nil
    local isCapped  = xi.worldbots.capped and xi.worldbots.capped.is and xi.worldbots.capped.is(bot)
    local chance    = isCrafter and 0.35 or (isCapped and 0.25 or 0.16)
    if math.random() > chance then
        return nil
    end
    end

    -- 1. First pick from live crafter demand (expired entries pruned).
    local candidates = {}
    for itemId, d in pairs(demand) do
        if now >= d.at + DEMAND_TTL_SEC then
            demand[itemId] = nil
        else
            local src = bestSourceForItem(bot, charId, zoneId, itemId, helmType)
            if src then
                table.insert(candidates, { itemId = itemId, src = src, score = d.priority * 10 + math.random(1, 8) })
            end
        end
    end

    -- 2. Fallback: high-value crafting staples (ores, logs, grasses, bones) to
    -- keep the Auction House supplied for crafters.
    if #candidates == 0 then
        local pool = {}
        for itemId in pairs(stapleIds) do
            table.insert(pool, itemId)
        end
        for _ = 1, math.min(opts.campaign and #pool or 8, #pool) do
            local itemId = pool[math.random(1, #pool)]
            local src = bestSourceForItem(bot, charId, zoneId, itemId, helmType)
            if src then
                table.insert(candidates, { itemId = itemId, src = src, score = 5 + math.random(1, 10) })
            end
        end
    end

    if #candidates == 0 then
        return nil
    end
    table.sort(candidates, function(a, b) return a.score > b.score end)
    local pick = candidates[1]
    return {
        kind     = 'gather',
        mode     = pick.src.mode,
        helmType = pick.src.helmType,
        zoneId   = pick.src.zoneId,
        itemId   = pick.itemId,
        points   = pick.src.points,
    }
end

local function rollWeighted(rows, weightIdx, itemIdx)
    local total = 0
    for _, r in ipairs(rows) do
        total = total + (r[weightIdx] or 0)
    end
    if total <= 0 then
        return nil
    end
    local roll = math.random() * total
    local acc = 0
    for _, r in ipairs(rows) do
        acc = acc + (r[weightIdx] or 0)
        if roll <= acc then
            return r[itemIdx]
        end
    end
    return rows[#rows][itemIdx]
end

local function finishSession(bot, charId, state, now, g)
    if bot:hasStatusEffect(xi.effect.MOUNTED) then
        bot:delStatusEffectSilent(xi.effect.MOUNTED)
    end
    local parts = {}
    local totalGot = 0
    for itemId, qty in pairs(g.got or {}) do
        totalGot = totalGot + qty
        table.insert(parts, string.format('%dx %s', qty, itemLabel(itemId)))
        -- Fulfill live demand for what we gathered
        if demand[itemId] then
            demand[itemId].count = math.max(0, demand[itemId].count - qty)
            if demand[itemId].count == 0 then
                demand[itemId] = nil
            end
        end
    end
    if totalGot > 0 and xi.worldbots.log then
        local verb = g.mode == 'dig' and 'went chocobo digging' or (HELM_VERBS[g.helmType] or 'gathered')
        local evKey = g.mode == 'dig' and 'gather_dig' or 'gather_helm'
        xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'craft', evKey,
            string.format('%s %s in %s and gathered %s', bot:getName(), verb, GetBotZoneName(g.zoneId), table.concat(parts, ', ')),
            { mode = g.mode, zone_id = g.zoneId, total = totalGot })
        -- Prompt an AH trip soon so crafters can buy the fresh materials!
        state.nextAhTripAt = math.min(state.nextAhTripAt or now, now + 60)
    end
    state.helmGather   = nil
    state.goal         = nil
    state.walk         = nil
    state.nextGatherAt = now + SESSION_GAP_SEC
    state.nextGoalCheckAt = now + 10
end

-- Tick an active gathering goal once the bot has arrived in goal.zoneId.
function gather.step(bot, charId, state, now, zoneId)
    ensureTables()
    local goal = state.goal
    if goal == nil then
        return false
    end

    -- Chocobo License errand in Upper Jeuno
    if goal.kind == 'license' then
        if zoneId == xi.zone.UPPER_JEUNO then
            gather.tryUnlockLicense(bot, charId, now, zoneId)
            state.goal = nil
            state.nextGoalCheckAt = now + 10
            return true
        end
        return false
    end

    if goal.kind ~= 'gather' or zoneId ~= goal.zoneId then
        return false
    end

    local g = state.helmGather
    if g == nil then
        g = {
            mode      = goal.mode,
            helmType  = goal.helmType,
            zoneId    = zoneId,
            itemId    = goal.itemId,
            points    = goal.points,
            startedAt = now,
            nextActAt = now + 2,
            attempts  = 0,
            got       = {},
        }
        state.helmGather = g
        if g.mode == 'dig' and not bot:hasStatusEffect(xi.effect.MOUNTED) then
            pcall(function()
                bot:addStatusEffectEx(xi.effect.MOUNTED, xi.effect.MOUNTED, xi.mount.CHOCOBO, 0, 1800, 0, 0, 0)
            end)
        end
    end

    if state.inCombat or bot:isDead() or bot:getFreeSlotsCount() < 2 or g.attempts >= MAX_ATTEMPTS or now >= g.startedAt + SESSION_MAX_SEC then
        finishSession(bot, charId, state, now, g)
        return true
    end

    if now < g.nextActAt then
        return true
    end

    -- Move to a gathering node or open digging spot between attempts.
    if g.needMove then
        g.needMove = false
        local target = nil
        if g.mode == 'helm' and g.points and #g.points > 0 then
            local pt = g.points[math.random(1, #g.points)]
            target = { x = pt[1], y = pt[2], z = pt[3] }
        else
            local z = bot:getZone()
            target = z and z:getRandomNavmeshPoint({ x = bot:getXPos(), y = bot:getYPos(), z = bot:getZPos() }, 25)
        end
        if target and WalkBotTo then
            pcall(WalkBotTo, charId, target.x, target.y, target.z)
        end
        g.nextActAt = now + 8
        return true
    end

    g.attempts  = g.attempts + 1
    g.needMove  = true
    g.nextActAt = now + ATTEMPT_GAP_SEC

    if g.mode == 'helm' then
        local hdata = xi.helm and xi.helm.dataTable and xi.helm.dataTable[g.helmType]
        local zdata = hdata and hdata.zone and hdata.zone[zoneId]
        if not zdata or not zdata.drops then
            finishSession(bot, charId, state, now, g)
            return true
        end
        if math.random() * 100 <= (zdata.breakRate or 7) and bot:getGil() >= TOOL_COST_GIL then
            bot:delGil(TOOL_COST_GIL)
        end
        if math.random() * 100 <= (zdata.obtainRate or 85) then
            local itemId = rollWeighted(zdata.drops, 1, 2)
            if itemId and bot:addItem(itemId) then
                g.got[itemId] = (g.got[itemId] or 0) + 1
                if xi.worldbots.campaign and xi.worldbots.campaign.onGathered then
                    xi.worldbots.campaign.onGathered(bot, g.mode, g.helmType)
                end
            end
        end
    else
        -- Chocobo Digging
        if bot:getGil() < GREENS_COST_GIL then
            finishSession(bot, charId, state, now, g)
            return true
        end
        bot:delGil(GREENS_COST_GIL)
        local layers = xi.chocoboDig and xi.chocoboDig.digInfo and xi.chocoboDig.digInfo[zoneId]
        local reg = layers and layers[xi.chocoboDig.layer.REGULAR]
        if not reg or #reg == 0 then
            finishSession(bot, charId, state, now, g)
            return true
        end
        local digRank = digRankOf(bot)
        local eligible = {}
        for _, row in ipairs(reg) do
            if digRank >= (row[3] or 0) then
                table.insert(eligible, row)
            end
        end
        if #eligible > 0 and math.random() < 0.72 then
            local itemId = rollWeighted(eligible, 2, 1)
            if itemId and bot:addItem(itemId) then
                g.got[itemId] = (g.got[itemId] or 0) + 1
                if xi.worldbots.campaign and xi.worldbots.campaign.onGathered then
                    xi.worldbots.campaign.onGathered(bot, g.mode, g.helmType)
                end
                local sk = bot:getCharVar(DIG_SKILL_VAR) or 0
                if sk < 850 and math.random() < 0.45 then
                    bot:setCharVar(DIG_SKILL_VAR, sk + 2)
                end
            end
        end
    end

    return true
end

-- Outdoor zones where bots with a Chocobo License can mount up for overland travel.
local CHOCOBO_ZONES =
{
    [xi.zone.WEST_RONFAURE]          = true, [xi.zone.EAST_RONFAURE]          = true,
    [xi.zone.LA_THEINE_PLATEAU]      = true, [xi.zone.VALKURM_DUNES]          = true,
    [xi.zone.JUGNER_FOREST]          = true, [xi.zone.BATALLIA_DOWNS]         = true,
    [xi.zone.NORTH_GUSTABERG]        = true, [xi.zone.SOUTH_GUSTABERG]        = true,
    [xi.zone.KONSCHTAT_HIGHLANDS]    = true, [xi.zone.PASHHOW_MARSHLANDS]     = true,
    [xi.zone.ROLANBERRY_FIELDS]      = true, [xi.zone.WEST_SARUTABARUTA]      = true,
    [xi.zone.EAST_SARUTABARUTA]      = true, [xi.zone.TAHRONGI_CANYON]        = true,
    [xi.zone.BUBURIMU_PENINSULA]     = true, [xi.zone.MERIPHATAUD_MOUNTAINS]  = true,
    [xi.zone.SAUROMUGUE_CHAMPAIGN]   = true, [xi.zone.BEAUCEDINE_GLACIER]     = true,
    [xi.zone.XARCABARD]              = true, [xi.zone.YUHTUNGA_JUNGLE]        = true,
    [xi.zone.YHOATOR_JUNGLE]         = true, [xi.zone.EASTERN_ALTEPA_DESERT]  = true,
    [xi.zone.WESTERN_ALTEPA_DESERT]  = true, [xi.zone.THE_SANCTUARY_OF_ZITAH] = true,
    [xi.zone.CAPE_TERIGGAN]          = true, [xi.zone.BIBIKI_BAY]             = true,
    [xi.zone.LUFAISE_MEADOWS]        = true, [xi.zone.MISAREAUX_COAST]        = true,
    [xi.zone.WAJAOM_WOODLANDS]       = true, [xi.zone.BHAFLAU_THICKETS]       = true,
    [xi.zone.MOUNT_ZHAYOLM]          = true, [xi.zone.CAEDARVA_MIRE]          = true,
}

local SIGNET_CITIES =
{
    [xi.zone.SOUTHERN_SAN_DORIA] = true, [xi.zone.NORTHERN_SAN_DORIA] = true, [xi.zone.PORT_SAN_DORIA] = true,
    [xi.zone.BASTOK_MINES]       = true, [xi.zone.BASTOK_MARKETS]     = true, [xi.zone.PORT_BASTOK]    = true,
    [xi.zone.WINDURST_WATERS]    = true, [xi.zone.WINDURST_WALLS]     = true, [xi.zone.PORT_WINDURST]  = true,
    [xi.zone.WINDURST_WOODS]     = true, [xi.zone.UPPER_JEUNO]        = true, [xi.zone.LOWER_JEUNO]    = true,
    [xi.zone.PORT_JEUNO]         = true, [xi.zone.RULUDE_GARDENS]     = true,
}

local SANCTION_CITIES =
{
    [xi.zone.AHT_URHGAN_WHITEGATE] = true,
    [xi.zone.AL_ZAHBI]             = true,
}

-- Overland Chocobo Riding: mount up when travelling across outdoor zones if
-- the bot has earned its Chocobo License, and dismount on combat or arrival.
function gather.tickMount(bot, state, zoneId)
    if bot == nil then
        return
    end
    local mounted = bot:hasStatusEffect(xi.effect.MOUNTED)
    if state.inCombat or bot:isDead() then
        if mounted then
            bot:delStatusEffectSilent(xi.effect.MOUNTED)
        end
        return
    end
    -- Keep mount during Chocobo Digging sessions; otherwise mount only on overland travel.
    if state.helmGather and state.helmGather.mode == 'dig' then
        return
    end
    if state.travel and CHOCOBO_ZONES[zoneId] and bot:hasKeyItem(xi.ki.CHOCOBO_LICENSE) then
        if not mounted then
            pcall(function()
                bot:addStatusEffectEx(xi.effect.MOUNTED, xi.effect.MOUNTED, xi.mount.CHOCOBO, 0, 1800, 0, 0, 0)
            end)
        end
    elseif mounted then
        bot:delStatusEffectSilent(xi.effect.MOUNTED)
    end
end

-- Apply Signet in starter cities / Jeuno (enables Crystal drops + Conquest Points)
-- and Sanction in Aht Urhgan Whitegate / Al Zahbi (ToAU Refresh/Regen + IS).
function gather.applyNationBuff(bot, zoneId)
    if bot == nil or bot:isDead() then
        return
    end
    if SANCTION_CITIES[zoneId] and bot:getMainLvl() >= 50 then
        if not bot:hasStatusEffect(xi.effect.SANCTION) then
            bot:delStatusEffectSilent(xi.effect.SIGNET)
            pcall(function()
                bot:addStatusEffect(xi.effect.SANCTION, 1, 0, 3 * 3600)
            end)
        end
    elseif SIGNET_CITIES[zoneId] then
        if not bot:hasStatusEffect(xi.effect.SIGNET) and not bot:hasStatusEffect(xi.effect.SANCTION) then
            pcall(function()
                bot:addStatusEffect(xi.effect.SIGNET, 0, 0, 5 * 3600)
            end)
        end
    end
end

return gather
