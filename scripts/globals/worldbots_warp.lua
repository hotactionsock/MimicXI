-----------------------------------
-- xi.worldbots.warp - faster travel: outpost teleports, home point warps and
-- survival guides.
--
-- Every bot has every outpost, home point and survival guide unlocked
-- (warp.unlockAll, once per character), so it can get about the way a
-- seasoned player does. Before a long walk, wherever it is, a bot looks for
-- a quicker way, under the same fees as a player:
--   * outpost teleport - from its own nation's gate guard (the _IM/_TK/_WW
--                        conquest guards), to any region outpost it has
--                        unlocked (map.UNLOCK_OUTPOST_WARPS) and is high
--                        enough level for - xi.conquest.canTeleportToOutpost
--                        and outpostFee (triple outside its nation's regions)
--   * home point warp  - from any home point crystal in the zone (city or
--                        field) to any other, for the usual home point fee
--   * survival guide   - from a survival guide in the zone to any other
--                        zone's guide, SURVIVAL_GUIDE_FEE gil (a fifth with
--                        Rhapsody in White)
--   * home nation      - from a region's outpost vendor back to its own nation
--                        (xi.conquest.vendorOnEventFinish), when the region is
--                        held by its nation or an ally - never beastmen - for
--                        the outpost fee
--   * warp item        - straight to its home point from wherever it stands:
--                        a Warp Ring or Warp Cudgel (once a day, WARP_ITEM_REUSE_SEC),
--                        else a Scroll of Instant Warp (used up). Bought with
--                        conquest points from its own nation's gate guard (the
--                        overseer) as it leaves town - a scroll (Rare: one), and
--                        a Warp Ring once it can spare the points (stockSpot /
--                        stockUp)
-- It only bothers when it saves at least MIN_HOPS_SAVED zones of walking; it
-- walks to the guard or crystal, pays, and arrives at the other end.
--
-- Bots unlock home points the way players do: by passing close to a crystal
-- (touch()).
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.warp = xi.worldbots.warp or {}

local warp = xi.worldbots.warp

local MIN_HOPS_SAVED     = 2   -- a warp must save at least this many zone hops (without walking costs)
local MIN_WALK_SAVED     = 1200 -- a warp must save at least this much walking (yalms; crossing a zone is ~900)...
local WARP_OVERHEAD_YALMS = 150 -- ...counting the warp itself (menus, loading) as this much walking

-- Warp items (to the home point). Bought from the bot's own nation's overseer
-- with conquest points (xi.conquest overseer stock: 10 / 5000 CP).
local WARP_SCROLL         = 4181  -- Scroll of Instant Warp: used up
local WARP_RING           = 28540
local WARP_CUDGEL         = 17040 -- (a quest reward - used if it has one)
local WARP_SCROLL_CP      = 10
local WARP_RING_CP        = 5000
local SCROLL_KEEP         = 1     -- scrolls it keeps on it (Rare: one at a time)
local RING_CP_SPARE       = 2000  -- buys the ring only with this much left over
local WARP_ITEM_REUSE_SEC = 20 * 60 * 60
local WARP_ITEM_VAR       = '[WB]WarpItemAt' -- when its ring / cudgel can warp again
local SURVIVAL_GUIDE_FEE = 1000
local UNLOCK_VAR         = '[WB]WarpsAll' -- set once everything is unlocked (bump the value to re-run after adding more)
local UNLOCK_VERSION     = 1

local survival = require('scripts/globals/teleports/survival_guide_map')

-- Survival guides by zone: { [zoneId] = { { x, y, z, rot, zoneId }, ... } }.
local guidesByZone = nil

local function guidesIn(zoneId)
    if guidesByZone == nil then
        guidesByZone = {}
        for _, g in pairs(survival.survivalGuides or {}) do
            if g.zoneId then
                guidesByZone[g.zoneId] = guidesByZone[g.zoneId] or {}
                table.insert(guidesByZone[g.zoneId], { x = g.posX, y = g.posY, z = g.posZ, guide = g })
            end
        end
    end

    return guidesByZone[zoneId] or {}
end

-- Can a bot warp out of (or into) this zone - a home point crystal or a
-- survival guide in it? (For picking the town to run an errand in.)
function warp.hasPortal(zoneId)
    local crystals = xi.homepoint and xi.homepoint.inZone and xi.homepoint.inZone(zoneId) or {}
    return #crystals > 0 or #guidesIn(zoneId) > 0
end

-- Unlocks every outpost, home point and survival guide for a bot (once).
-- Each unlock is a database write (addTeleport saves at once) - a couple of
-- hundred per bot - so only one bot is done per second, server-wide: all of
-- them at once on a server start held up the tick long enough for the
-- watchdog to kill the map server. True = done (now or before).
local lastUnlockAt = 0

function warp.unlockAll(bot)
    if bot:getCharVar(UNLOCK_VAR) >= UNLOCK_VERSION then
        return true
    end

    local now = GetSystemTime()
    if now <= lastUnlockAt then
        return false -- someone else's turn this second; try again next tick
    end

    lastUnlockAt = now

    if xi.homepoint.allIndexes == nil then
        return false -- homepoint.lua not (re)loaded yet
    end

    for _, index in ipairs(xi.homepoint.allIndexes()) do
        xi.homepoint.unlock(bot, index)
    end

    for _, g in pairs(survival.survivalGuides or {}) do
        if g.group and g.groupIndex and not bot:hasTeleport(xi.teleport.type.SURVIVAL, g.groupIndex - 1, g.group - 1) then
            bot:addTeleport(xi.teleport.type.SURVIVAL, g.groupIndex - 1, g.group - 1)
        end
    end

    -- Outpost teleports: the bit for each region in its own nation's set
    -- (what conquest.lua's hasOutpost checks).
    for region = xi.region.RONFAURE, xi.region.TAVNAZIANARCH do
        if not bot:hasTeleport(bot:getNation(), region + 5) then
            bot:addTeleport(bot:getNation(), region + 5)
        end
    end

    bot:setCharVar(UNLOCK_VAR, UNLOCK_VERSION)
    xi.worldbots.log.event(bot, xi.worldbots.log.DETAIL, 'travel', 'warps_unlocked',
        string.format('%s has every outpost, home point and survival guide unlocked', bot:getName()), {})
    return true
end
local TOUCH_YALMS        = 6   -- passing this close to a crystal unlocks it
local TOUCH_CHECK_SEC    = 5
local WARP_RETRY_SEC     = 10 * 60 -- after a warp fails, walk instead for a while
local WARP_RETRY_NOWALK  = 20      -- ...with no way to walk (the Sky): only didn't get to the crystal - try again

-- Each nation's city gate guards (conquest guards that sell outpost teleports
-- to their own nation's citizens).
local GATE_GUARDS = nil

local function gateGuards()
    if GATE_GUARDS then
        return GATE_GUARDS
    end

    GATE_GUARDS =
    {
        [xi.zone.SOUTHERN_SAN_DORIA] = { nation = xi.nation.SANDORIA, names = { 'Arpevion_TK', 'Aravoge_TK' } },
        [xi.zone.NORTHERN_SAN_DORIA] = { nation = xi.nation.SANDORIA, names = { 'Achantere_TK' } },
        [xi.zone.BASTOK_MINES]       = { nation = xi.nation.BASTOK,   names = { 'Crying_Wind_IM' } },
        [xi.zone.BASTOK_MARKETS]     = { nation = xi.nation.BASTOK,   names = { 'Rabid_Wolf_IM' } },
        [xi.zone.PORT_BASTOK]        = { nation = xi.nation.BASTOK,   names = { 'Flying_Axe_IM' } },
        [xi.zone.WINDURST_WATERS]    = { nation = xi.nation.WINDURST, names = { 'Puroiko-Maiko_WW' } },
        [xi.zone.WINDURST_WOODS]     = { nation = xi.nation.WINDURST, names = { 'Harara_WW' } },
        [xi.zone.PORT_WINDURST]      = { nation = xi.nation.WINDURST, names = { 'Milma-Hapilma_WW' } },
    }

    return GATE_GUARDS
end

local HOME_TO_GUARD_YALMS = 200 -- home point to the gate guard, roughly (warp item home, then an outpost)

local function distance2d(a, b)
    local dx, dz = a.x - b.x, a.z - b.z
    return math.sqrt(dx * dx + dz * dz)
end

local function posOf(entity)
    return { x = entity:getXPos(), y = entity:getYPos(), z = entity:getZPos() }
end

-- Outpost vendors (scripts/zones/*/npcs - xi.conquest.vendorOn*): by zone,
-- the NPC and its conquest region.
local OUTPOST_VENDORS = nil

local function outpostVendors()
    if OUTPOST_VENDORS == nil then
        OUTPOST_VENDORS = {}
        local list =
        {
            { 'BEAUCEDINE_GLACIER', 'Gueriette', 'FAUREGANDI' },        { 'BUBURIMU_PENINSULA', 'Lobho_Ukipturi', 'KOLSHUSHU' },
            { 'CAPE_TERIGGAN', 'Bright_Moon', 'VOLLBOW' },              { 'EASTERN_ALTEPA_DESERT', 'Sowande', 'KUZOTZ' },
            { 'JUGNER_FOREST', 'Mionie', 'NORVALLEN' },                 { 'LUFAISE_MEADOWS', 'Jersey', 'TAVNAZIANARCH' },
            { 'MERIPHATAUD_MOUNTAINS', 'Mushosho', 'ARAGONEU' },        { 'NORTH_GUSTABERG', 'Kuleo', 'GUSTABERG' },
            { 'OLDTON_MOVALPOLOS', 'Bartabaq', 'MOVALPOLOS' },          { 'PASHHOW_MARSHLANDS', 'Tahmasp', 'DERFLAND' },
            { 'QUFIM_ISLAND', 'Jiwon', 'QUFIMISLAND' },                 { 'THE_SANCTUARY_OF_ZITAH', 'Kasim', 'LITELOR' },
            { 'VALKURM_DUNES', 'Medicine_Axe', 'ZULKHEIM' },            { 'WEST_RONFAURE', 'Harvetour', 'RONFAURE' },
            { 'WEST_SARUTABARUTA', 'Mahien-Uhien', 'SARUTABARUTA' },    { 'XARCABARD', 'Pelogrant', 'VALDEAUNIA' },
            { 'YHOATOR_JUNGLE', 'Mugha_Dovajaiho', 'ELSHIMO_UPLANDS' }, { 'YUHTUNGA_JUNGLE', 'Robino-Mobino', 'ELSHIMO_LOWLANDS' },
        }
        for _, v in ipairs(list) do
            if xi.zone[v[1]] and xi.region[v[3]] then
                OUTPOST_VENDORS[xi.zone[v[1]]] = { name = v[2], region = xi.region[v[3]] }
            end
        end
    end

    return OUTPOST_VENDORS
end

-- Where the home nation teleport lands (xi.teleport.toHomeNation).
local function homeNationDest(nation)
    if nation == xi.nation.BASTOK then
        return { 89, 0, -66, 0, xi.zone.BASTOK_MINES }
    elseif nation == xi.nation.SANDORIA then
        return { 49, -1, 29, 164, xi.zone.NORTHERN_SAN_DORIA }
    end

    return { 193, -12, 220, 64, xi.zone.PORT_WINDURST }
end

-- Can the bot take an outpost's home nation teleport in this zone: the region
-- held by its nation or an ally (never beastmen)? Returns the region, else nil.
local function homeTeleportRegion(bot, zoneId)
    local v = outpostVendors()[zoneId]
    if v == nil or xi.conquest == nil then
        return nil
    end

    local nation, owner = bot:getNation(), GetRegionOwner(v.region)
    local friendly = owner == nation or
        (owner ~= xi.nation.BEASTMEN and xi.conquest.areAllies and xi.conquest.areAllies(nation, owner))
    return friendly and v.region or nil
end

-- The zone a home nation teleport from this zone would land in, or nil (for
-- picking an errand town - worldbots.lua nearestTown).
function warp.homeTeleportZone(bot, zoneId)
    return homeTeleportRegion(bot, zoneId) and homeNationDest(bot:getNation())[5] or nil
end

-- The nearest of the bot's own-nation gate guards in this zone, or nil.
local function nearestGuard(bot, zone)
    local guards = gateGuards()[zone:getID()]
    if guards == nil or guards.nation ~= bot:getNation() then
        return nil
    end

    local here = posOf(bot)
    local best, bestDist = nil, math.huge
    for _, name in ipairs(guards.names) do
        for _, npc in ipairs(zone:queryEntitiesByName(name) or {}) do
            local dist = distance2d(here, posOf(npc))
            if dist < bestDist then
                best, bestDist = npc, dist
            end
        end
    end

    return best
end

-- Its warp item, if one's ready: 'ring', 'cudgel' or 'scroll' (nil = none).
local function warpItem(bot, now)
    if now >= bot:getCharVar(WARP_ITEM_VAR) then
        if bot:hasItem(WARP_RING) then
            return 'ring', WARP_RING
        elseif bot:hasItem(WARP_CUDGEL) then
            return 'cudgel', WARP_CUDGEL
        end
    end

    if bot:hasItem(WARP_SCROLL, xi.inv.INVENTORY) then
        return 'scroll', WARP_SCROLL
    end

    return nil
end

-- What it would buy from its overseer: { scrolls = n, ring = bool }, or nil.
local function stockNeeds(bot)
    local cp   = bot:getCP()
    local need = { scrolls = 0, ring = false }
    if not bot:hasItem(WARP_RING) and cp >= WARP_RING_CP + RING_CP_SPARE then
        need.ring = true
        cp        = cp - WARP_RING_CP
    end

    local have = bot:getItemCount(WARP_SCROLL)
    if have < SCROLL_KEEP then
        need.scrolls = math.max(0, math.min(SCROLL_KEEP - have, math.floor(cp / WARP_SCROLL_CP)))
    end

    if not need.ring and need.scrolls <= 0 then
        return nil
    end

    return need
end

-- In a zone with its own nation's gate guard and short of warp items: where
-- to stand to buy them (worldbots.lua walks it there as it leaves town).
function warp.stockSpot(bot)
    local zone = bot:getZone()
    if zone == nil or bot:getFreeSlotsCount() < 2 or stockNeeds(bot) == nil then
        return nil
    end

    local guard = nearestGuard(bot, zone)
    return guard and posOf(guard) or nil
end

-- At the guard: buy what it's short of with conquest points.
function warp.stockUp(bot, spot)
    local need = stockNeeds(bot)
    if need == nil or spot == nil or distance2d(posOf(bot), spot) > 8 then
        return
    end

    local bought = {}
    if need.ring and bot:getCP() >= WARP_RING_CP and bot:addItem(WARP_RING) then
        bot:delCP(WARP_RING_CP)
        table.insert(bought, 'a Warp Ring')
    end

    local scrolls = 0
    for _ = 1, need.scrolls do
        if bot:getCP() < WARP_SCROLL_CP or not bot:addItem(WARP_SCROLL) then
            break
        end

        bot:delCP(WARP_SCROLL_CP)
        scrolls = scrolls + 1
    end

    if scrolls > 0 then
        table.insert(bought, string.format('%d Scroll%s of Instant Warp', scrolls, scrolls == 1 and '' or 's'))
    end

    if #bought > 0 then
        xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'travel', 'warp_stock',
            string.format('%s traded conquest points for %s', bot:getName(), table.concat(bought, ' and ')),
            { ring = need.ring, scrolls = scrolls, cp_left = bot:getCP() })
    end
end

-- Passing a crystal unlocks its home point (from xi.worldbots.onZoneTick, in
-- zones with social spots). crystals: the zone's 'hp' social spots.
function warp.touch(bot, state, now, zoneId, crystals)
    if now < (state.nextTouchCheckAt or 0) then
        return
    end

    state.nextTouchCheckAt = now + TOUCH_CHECK_SEC

    local here = posOf(bot)
    for _, crystal in ipairs(crystals) do
        if distance2d(here, crystal) <= TOUCH_YALMS then
            local index = xi.homepoint.indexNear(zoneId, crystal)
            if index and xi.homepoint.unlock(bot, index) then
                xi.worldbots.log.event(bot, xi.worldbots.log.DETAIL, 'travel', 'homepoint_unlocked',
                    string.format('%s touched the home point crystal in %s', bot:getName(), GetBotZoneName(zoneId)),
                    { zone_id = zoneId, homepoint = index })
            end
        end
    end
end

-- Looks for a warp that saves walking to goalZoneId. Returns a walk plan
-- target and the warp, or nil. hopsBetween(from, to) counts zone hops.
-- noWalk: it can't walk there at all from where it stands - any warp that
-- gets it somewhere with a way on beats staying.
-- itemOnly: mid-fight - only a warp item from right here (nothing to walk to).
-- Zones bots may not go (map.WORLDBOTS_CLOSED_ZONES: quest or story gates,
-- Dynamis, Al'Taieu): no warp lands one there either - the route graph only
-- keeps them out on foot (Fallen reached the Sacrarium by outpost teleport
-- and survival guide).
local closedSet = nil
local function closedZone(zoneId)
    if closedSet == nil then
        closedSet = {}
        local text = xi.settings.map and xi.settings.map.WORLDBOTS_CLOSED_ZONES or ''
        for id in tostring(text):gmatch('%d+') do
            closedSet[tonumber(id)] = true
        end
    end
    return closedSet[zoneId] == true
end

function warp.find(bot, state, now, zoneId, goalZoneId, crystals, hopsBetween, noWalk, itemOnly)
    if bot:isEngaged() and not itemOnly then
        return nil
    end
    -- After a warp that fell through (couldn't get to the guide or crystal):
    -- only a warp item for a while - it needs no walk. (The lockout held
    -- Fallen's Instant Warp back too, and he walked.)
    -- With no walking way there, waiting it out gets it nowhere: Khorus stood
    -- in San d'Oria with an alliance of 18 bound for the Shrine (2026-12-06).
    local walkOk = not itemOnly and (now >= (state.warpRetryAt or 0) or
                   (noWalk and state.warpShortAt ~= nil and now >= state.warpShortAt + WARP_RETRY_NOWALK) or false)

    -- Measured in walking (yalms), not zone lines: two lines can hide a
    -- kilometre of mine corridors (North Gustaberg -> Palborough -> Waughroon),
    -- and the home point at the far end of Palborough was never "worth" a warp
    -- by hops. Without the engine's walking costs, hops as before.
    local walkMode = GetBotRouteWalkFrom ~= nil
    -- A goal at a particular spot (an NM camp, a battlefield): the walk to
    -- that spot, and a warp only counts if it lands where the spot's side of
    -- the goal zone can be walked to (spotSide below).
    local reach = walkMode and state.goal and state.goal.zoneId == goalZoneId and state.goal.reachSpot or nil
    local walkHops
    if noWalk then
        walkHops = math.huge
    elseif reach and GetBotRouteToSpot then
        local r = GetBotRouteToSpot(zoneId, goalZoneId, reach.x, reach.y, reach.z, bot:getID())
        walkHops = r and (r.here and 0 or r.walk) or math.huge
    elseif walkMode then
        local route = GetBotRouteNextLine(zoneId, goalZoneId, bot:getID())
        walkHops = route and route.walk or math.huge
    else
        walkHops = hopsBetween(zoneId, goalZoneId)
    end

    local minSaved = walkMode and MIN_WALK_SAVED or MIN_HOPS_SAVED
    local dbg = state.warpDebug and {} or nil -- (!worldbot jobwhy: what it compared)
    if dbg then
        state.warpDebug = dbg
        dbg.walk = walkHops
        dbg.reach = reach and true or false
    end
    if walkHops < minSaved + (walkMode and WARP_OVERHEAD_YALMS or 1) then
        return nil
    end

    local zone = bot:getZone()
    if zone == nil then
        return nil
    end

    local best     = nil
    local bestHops = walkHops - minSaved
    local start    = posOf(bot)

    -- Hops onward from where the warp lands - from that spot, not the zone as
    -- a whole: Pso'Xja's home point sits behind gates a bot can't open, so
    -- the zone's exits count for nothing from there (a bot sent there to walk
    -- on to Beaucedine was stuck for hours).
    -- In walking mode: the walk to the warp (at), the warp, and the walk on
    -- from where it lands.
    local function landingHops(dest, at)
        -- Never the same landing zone twice for one goal: a warp that only
        -- brings it back where it started (Jugner -> Davoi by survival guide,
        -- in again by the wrong entrance, Davoi again... every two minutes,
        -- on the way to King Arthro's shore) - the second time it walks.
        local taken = state.goal and state.goal.warpsTaken
        if taken and taken[dest[5]] then
            return math.huge
        end

        if walkMode then
            -- Landing in the goal zone counts only on the goal spot's side of
            -- it (a party in a part of Quicksand Caves only a home point reaches).
            -- Only apply reachSpot when targeting state.goal.zoneId itself — not
            -- when warp.find is called for a WARP_ENTRY_ZONES intermediate (e.g.
            -- Ru'Aun Gardens on the way to The Shrine of Ru'Avitau), otherwise
            -- goal coordinates from one zone are tested against another zone's navmesh.
            local reach = state.goal and state.goal.zoneId == goalZoneId and state.goal.reachSpot or nil
            if dest[5] == goalZoneId and reach and GetBotNavRoute then
                local r = GetBotNavRoute(dest[5], dest[1], dest[2], dest[3], reach.x, reach.y, reach.z)
                if r.route == nil and (r.fromIsland or 0) ~= 0 and r.fromIsland ~= r.toIsland then
                    return math.huge
                end
            end

            local onward = dest[5] == goalZoneId and 0 or GetBotRouteWalkFrom(dest[5], goalZoneId, dest[1], dest[2], dest[3])
            if onward == nil then
                return math.huge
            end

            -- Landing elsewhere on the way to a spot: only if from there it
            -- comes into the goal zone on the spot's side (bots warped to
            -- Davoi on the way to King Arthro's shore and came into Jugner
            -- on the wrong side of it).
            if reach and dest[5] ~= goalZoneId and GetBotRouteToSpot and
               GetBotRouteToSpot(dest[5], goalZoneId, reach.x, reach.y, reach.z) == nil then
                return math.huge
            end

            return onward + (at and distance2d(start, at) * 1.3 or 0) + WARP_OVERHEAD_YALMS
        end

        if dest[5] == goalZoneId then
            return 0
        end

        if GetBotRouteNextLineFrom then
            return GetBotRouteNextLineFrom(dest[5], goalZoneId, dest[1], dest[2], dest[3]) or math.huge
        end

        return hopsBetween(dest[5], goalZoneId)
    end

    -- Never warp into a zone that keeps killing it on the way through (a
    -- Ninja 18 sent to Pashhow Marshlands to walk to Konschtat): walking the
    -- long way round beats dying there again.
    local mem = xi.worldbots.memory
    local function deadly(destZoneId)
        return closedZone(destZoneId) or (destZoneId ~= goalZoneId and mem ~= nil and mem.avoid(bot, mem.ZONE, destZoneId, now)) or
            -- (behind a mission gate it hasn't passed - the Sky: worldbots_quests.lua)
            (xi.worldbots.quests ~= nil and not xi.worldbots.quests.mayEnter(bot, destZoneId))
    end

    -- Outpost teleports from its own nation's gate guard.
    local guard = walkOk and nearestGuard(bot, zone)
    if guard then
        for region = xi.region.RONFAURE, xi.region.TAVNAZIANARCH do
            local dest = xi.teleport.outpostDestination(region)
            if dest and xi.conquest.canTeleportToOutpost(bot, region) and not deadly(dest[5]) then
                local hops = landingHops(dest, posOf(guard))
                if hops <= bestHops then
                    best, bestHops = { kind = 'outpost', dest = dest, cost = xi.conquest.outpostFee(bot, region), at = posOf(guard) }, hops
                end
            end
        end
    end

    -- Its outpost's home nation teleport, where the region is friendly.
    local region = walkOk and homeTeleportRegion(bot, zoneId)
    if region then
        local v = outpostVendors()[zoneId]
        local vendor, vendorDist = nil, math.huge
        for _, npc in ipairs(zone:queryEntitiesByName(v.name) or {}) do
            local dist = distance2d(posOf(bot), posOf(npc))
            if dist < vendorDist then
                vendor, vendorDist = npc, dist
            end
        end

        local dest = homeNationDest(bot:getNation())
        if vendor and not deadly(dest[5]) then
            local hops = landingHops(dest, posOf(vendor))
            if hops < bestHops then
                best, bestHops = { kind = 'nation', dest = dest, cost = xi.conquest.outpostFee(bot, region), at = posOf(vendor) }, hops
            end
        end
    end

    -- Home point warps from the nearest reachable crystal in the zone (city or field).
    -- Multi-floor / split-island zones (Tavnazia, Uleguerand, Quicksand Caves, Ru'Aun)
    -- have crystals on separate islands or heights: sort by 3D distance and pick the
    -- first one reachable from where the bot stands.
    local here = posOf(bot)
    local function dist3d(a, b)
        local dx, dy, dz = a.x - b.x, (a.y or 0) - (b.y or 0), a.z - b.z
        return math.sqrt(dx * dx + dy * dy + dz * dz)
    end
    local function canWalkTo(spot)
        if GetBotNavRoute == nil then
            return true
        end
        local r = GetBotNavRoute(zoneId, here.x, here.y, here.z, spot.x, spot.y, spot.z)
        if r == nil then
            return true
        end
        return r.route ~= nil or (r.fromIsland or 0) == 0 or (r.toIsland or 0) == 0 or r.fromIsland == r.toIsland
    end

    local allCrystals = {}
    for _, spot in ipairs(xi.homepoint.inZone(zoneId)) do
        table.insert(allCrystals, spot)
    end
    for _, spot in ipairs(crystals or {}) do
        table.insert(allCrystals, spot)
    end
    table.sort(allCrystals, function(a, b) return dist3d(here, a) < dist3d(here, b) end)

    local crystal = nil
    for _, spot in ipairs(allCrystals) do
        if canWalkTo(spot) then
            crystal = spot
            break
        end
    end

    local origin = walkOk and crystal and xi.homepoint.indexNear(zoneId, crystal)
    if origin then
        for _, option in ipairs(xi.homepoint.destinations(bot, origin)) do
            local hops = landingHops(option.dest, crystal)
            if hops < bestHops and not deadly(option.zoneId) then
                best, bestHops = { kind = 'homepoint', dest = option.dest, cost = option.cost, at = crystal }, hops
            end
        end
    end

    -- Survival guides: from the nearest reachable one in the zone to any other zone's.
    local allGuides = {}
    for _, spot in ipairs(guidesIn(zoneId)) do
        table.insert(allGuides, spot)
    end
    table.sort(allGuides, function(a, b) return dist3d(here, a) < dist3d(here, b) end)

    local guide = nil
    for _, spot in ipairs(allGuides) do
        if canWalkTo(spot) then
            guide = spot
            break
        end
    end

    if walkOk and guide then
        local fee = bot:hasKeyItem(xi.ki.RHAPSODY_IN_WHITE) and math.floor(SURVIVAL_GUIDE_FEE / 5) or SURVIVAL_GUIDE_FEE
        for _, g in pairs(survival.survivalGuides or {}) do
            if
                g.zoneId and g.zoneId ~= zoneId and g.group and g.groupIndex and
                bot:hasTeleport(xi.teleport.type.SURVIVAL, g.groupIndex - 1, g.group - 1)
            then
                local hops = landingHops({ g.posX, g.posY, g.posZ, g.posRot or 0, g.zoneId }, guide)
                if hops < bestHops and not deadly(g.zoneId) then
                    best, bestHops = { kind = 'survival', dest = { g.posX, g.posY, g.posZ, g.posRot or 0, g.zoneId }, cost = fee, at = { x = guide.x, y = guide.y, z = guide.z } }, hops
                end
            end
        end
    end

    -- Home, then an outpost teleport from its own nation's gate guard there
    -- (the next zone's warp check takes it): the best outpost's onward walk,
    -- plus the walk from the home point to the guard. (Fallen, sent from
    -- the fields to Fei'Yin, walked ten zones: an Instant Warp home and the
    -- Fauregandi teleport were a few minutes.)
    local function viaOutpost(homeZoneId)
        local guards = gateGuards()[homeZoneId]
        if itemOnly or guards == nil or guards.nation ~= bot:getNation() then
            return math.huge
        end
        local bestOnward = math.huge
        for region = xi.region.RONFAURE, xi.region.TAVNAZIANARCH do
            local dest = xi.teleport.outpostDestination(region)
            if dest and xi.conquest.canTeleportToOutpost(bot, region) and not deadly(dest[5]) and
               bot:getGil() >= xi.conquest.outpostFee(bot, region) then
                bestOnward = math.min(bestOnward, landingHops(dest))
            end
        end
        return bestOnward + HOME_TO_GUARD_YALMS
    end

    -- Home, then a home point warp from the crystal right where the bot lands:
    -- opens up Tavnazia, Riverne, Sky, and distant zones from any field zone
    -- with no crystal or guide of its own.
    local function viaHomePoint(homeZoneId, homePos)
        if itemOnly or xi.homepoint == nil or xi.homepoint.indexNear == nil then
            return math.huge
        end
        local hOrigin = xi.homepoint.indexNear(homeZoneId, homePos)
        if hOrigin == nil then
            return math.huge
        end
        local bestOnward = math.huge
        local onRaid = xi.worldbots.endgame and xi.worldbots.endgame.inEvent and xi.worldbots.endgame.inEvent(bot:getID())
        for _, option in ipairs(xi.homepoint.destinations(bot, hOrigin)) do
            if not deadly(option.zoneId) and (onRaid or bot:getGil() >= option.cost) then
                bestOnward = math.min(bestOnward, landingHops(option.dest))
            end
        end
        return bestOnward + WARP_OVERHEAD_YALMS
    end

    -- A warp item: home from right here, no walk to a crystal or guard.
    local kind, itemId = warpItem(bot, now)
    local home = kind and GetBotHomePoint and GetBotHomePoint(bot:getID())
    if home and home.zoneId and home.zoneId ~= zoneId and not deadly(home.zoneId) then
        local dest    = { home.x, home.y, home.z, 0, home.zoneId }
        local direct  = landingHops(dest)
        local outpost = viaOutpost(home.zoneId)
        local hpVia   = viaHomePoint(home.zoneId, home)
        local hops    = math.min(direct, outpost, hpVia)
        if dbg then
            dbg.item = string.format('%s home %d: direct %.0f, via outpost %.0f, via hp %.0f, to beat %.0f',
                kind, home.zoneId, direct, outpost, hpVia, bestHops)
        end
        -- Ahead of a paid warp that's no better: a ring or cudgel costs
        -- nothing (a scroll only when it clearly beats what else is here).
        if hops < bestHops or (kind ~= 'scroll' and best ~= nil and hops <= bestHops) then
            best, bestHops = { kind = 'item', item = kind, itemId = itemId, dest = dest, cost = 0, at = here, viaOutpost = outpost < direct or hpVia < direct }, hops
        end
    end

    local onRaid = xi.worldbots.endgame and xi.worldbots.endgame.inEvent and xi.worldbots.endgame.inEvent(bot:getID())
    if best and not onRaid and bot:getGil() < best.cost then
        return nil
    end

    return best
end

-- A warp item it could use right now (a scroll, or a ring / cudgel off its recast).
function warp.itemReady(bot, now)
    return warpItem(bot, now) ~= nil
end

-- Bring gathered party / alliance companions along when a leader takes a shared
-- warp (home point, survival guide, outpost) so the group never shatters mid-trip.
-- Queued onto bcnm._warps (flushed after the zone tick) to avoid invalidating
-- another bot's handle mid-loop.
local GROUP_WARP_YALMS = 40

local function bringGroupAlong(bot, charId, plan)
    if plan.kind == 'item' or xi.worldbots.bcnm == nil or xi.worldbots.bcnm._warps == nil then
        return
    end
    local zoneId = bot:getZoneID()
    local here   = posOf(bot)
    local dest   = plan.dest

    -- Collect companions: same party (if we lead it) + any endgame alliance members
    -- following us as organiser.
    local companions = {}
    local seen = { [charId] = true }

    local engine = GetBotParty and GetBotParty(charId)
    local isPartyLeader = false
    if engine then
        for _, m in ipairs(engine) do
            if m.charId == charId and m.isLeader then
                isPartyLeader = true
                break
            end
        end
        if isPartyLeader then
            for _, m in ipairs(engine) do
                if not seen[m.charId] then
                    seen[m.charId] = true
                    table.insert(companions, m.charId)
                end
            end
        end
    end

    local eg = xi.worldbots.endgame
    if eg and eg.active then
        for _, ev in pairs(eg.active) do
            if ev.departed and ev.organiser == charId and ev.members then
                for mid in pairs(ev.members) do
                    if not seen[mid] then
                        seen[mid] = true
                        table.insert(companions, mid)
                    end
                end
            end
        end
    end

    if #companions == 0 then
        return
    end

    for _, cid in ipairs(companions) do
        local mate = GetPlayerByID(cid)
        if
            mate and IsBotCharacter(cid) and not mate:isDead() and not mate:isEngaged() and
            mate:getZoneID() == zoneId and distance2d(posOf(mate), here) <= GROUP_WARP_YALMS
        then
            if plan.cost > 0 and mate:getGil() >= plan.cost then
                mate:delGil(plan.cost)
            end
            local st = xi.worldbots.internal and xi.worldbots.internal.peekState and xi.worldbots.internal.peekState(cid)
            if st then
                st.travel, st.walk = nil, nil
                if st.goal then
                    st.goal.warpsTaken = st.goal.warpsTaken or {}
                    st.goal.warpsTaken[dest[5]] = true
                end
            end
            table.insert(xi.worldbots.bcnm._warps, {
                charId = cid,
                zoneId = dest[5],
                x      = dest[1] + (math.random() * 2 - 1),
                y      = dest[2],
                z      = dest[3] + (math.random() * 2 - 1),
            })
        end
    end
end

-- At the guard or crystal: pay and go. True if the bot warped (the entity is
-- gone - don't touch it).
function warp.take(bot, charId, state, now, plan)
    local tooFar = plan ~= nil and distance2d(posOf(bot), plan.at) > 8
    local onRaid = xi.worldbots.endgame and xi.worldbots.endgame.inEvent and xi.worldbots.endgame.inEvent(charId)
    if
        plan == nil or
        tooFar or
        (not onRaid and bot:getGil() < plan.cost)
    then
        state.warpRetryAt = now + WARP_RETRY_SEC
        state.warpShortAt = tooFar and now or nil
        -- Only rule out the destination if we couldn't afford it, NOT when we simply
        -- failed to walk to the origin crystal/guide.
        if plan and plan.dest and state.goal and not tooFar then
            state.goal.warpsTaken = state.goal.warpsTaken or {}
            state.goal.warpsTaken[plan.dest[5]] = true
        end
        xi.worldbots.log.event(bot, xi.worldbots.log.DETAIL, 'travel', 'warp_failed',
            string.format("%s couldn't take %s (%s)", bot:getName(), plan and plan.kind or 'a warp',
                plan == nil and 'no plan' or bot:getGil() < plan.cost and 'short of gil' or
                string.format('%.0f yalms short of it', distance2d(posOf(bot), plan.at))), {})
        return false
    end

    local dest     = plan.dest
    local fromName = GetBotZoneName(bot:getZoneID())
    local toName   = GetBotZoneName(dest[5])
    local what     = (plan.kind == 'outpost' and 'an outpost teleport') or (plan.kind == 'survival' and 'a survival guide') or
        (plan.kind == 'nation' and 'an outpost\'s home nation teleport') or 'a home point warp'

    -- A warp item: use it up (scroll) or start its day-long recast (ring,
    -- cudgel) - if it still has it.
    if plan.kind == 'item' then
        if plan.item == 'scroll' then
            if not bot:delItem(plan.itemId, 1, xi.inv.INVENTORY) then
                state.warpRetryAt = now + WARP_RETRY_SEC
                return false
            end

            what = 'a Scroll of Instant Warp'
        else
            if not bot:hasItem(plan.itemId) then
                state.warpRetryAt = now + WARP_RETRY_SEC
                return false
            end

            bot:setCharVar(WARP_ITEM_VAR, now + WARP_ITEM_REUSE_SEC)
            what = plan.item == 'ring' and 'their Warp Ring' or 'their Warp Cudgel'
        end
    end

    if plan.cost > 0 then
        local selfPay = math.min(bot:getGil(), plan.cost)
        local shortfall = plan.cost - selfPay
        if shortfall > 0 and onRaid and xi.worldbots.endgame and xi.worldbots.endgame.eventOf and xi.worldbots.lsbank and xi.worldbots.lsbank.fundRaidExpense then
            local ev = xi.worldbots.endgame.eventOf(charId)
            if ev and ev.lsId then
                xi.worldbots.lsbank.fundRaidExpense(ev.lsId, bot, shortfall, 'raid travel')
            end
        end
        if selfPay > 0 then
            bot:delGil(selfPay)
        end
    end

    xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'travel', 'warp',
        string.format('%s took %s from %s to %s', bot:getName(), what, fromName, toName),
        { kind = plan.kind, from = fromName, to = toName, zone_id = dest[5], gil = plan.cost })

    -- That landing zone, not again for this goal (landingHops) - marked now
    -- it's taken, not when it was picked: a pick that fell through (the
    -- walk to the guide failed) ruled Xarcabard out for Fallen untried.
    if state.goal then
        state.goal.warpsTaken = state.goal.warpsTaken or {}
        state.goal.warpsTaken[dest[5]] = true
    end

    bringGroupAlong(bot, charId, plan)

    if TeleportBotCharacter(charId, dest[5], dest[1], dest[2], dest[3], dest[4]) == nil then
        state.warpRetryAt = now + WARP_RETRY_SEC
    end

    return true
end

return warp
