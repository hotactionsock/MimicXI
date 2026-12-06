-----------------------------------
-- xi.worldbots.bcnm - bots running battlefields (BCNMs) opened with
-- Beastmen's Seal orbs (Cloudy, Sky, Star, Comet, Moon).
--
-- A run: the initiator holds the orb; the team travels to the battlefield's
-- zone, gathers at the entrance, enters (registered from Lua - bots can't use
-- the entry menu), fights, opens the Armoury Crate, lots, and leaves (bots
-- have no client to end the win/loss cutscene or walk out, so the leave hook
-- releases them and puts them back at the entrance).
--
-- Phase 1: runs are started by a GM (!worldbot bcnm). Choosing a fight, buying
-- orbs, recruiting by job and learning the meta come next.
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.bcnm = xi.worldbots.bcnm or {}

local bcnm = xi.worldbots.bcnm

-- Kept on the module table so a script reload doesn't strand a run.
bcnm._runs     = bcnm._runs or {}     -- leaderId -> run
bcnm._memberOf = bcnm._memberOf or {} -- charId -> leaderId
local runs     = bcnm._runs
local memberOf = bcnm._memberOf

-- When this map server started (a reload keeps the module table, a restart
-- doesn't): runs from before it are gone - the website stops listing them.
if bcnm._startedAt == nil then
    bcnm._startedAt = os.time()
    SetServerVariable('[WB]MapStartedAt', bcnm._startedAt)
end

local LEADER_REST_SEC     = 60 * 60     -- after leading a run (seals to save up)
local MEMBER_REST_SEC     = 25 * 60     -- after taking part in one
local MAX_RUNS            = 36          -- bot runs at once, server-wide
local GATHER_YALMS        = 12          -- at the entrance: everyone within this of it
local GATHER_TIMEOUT_SEC  = 60 * 60     -- the team never got together: call it off (a cross-map trek takes a while)
local WAIT_TIMEOUT_SEC    = 15 * 60     -- gathered at the entrance waiting for a free arena: don't stall for 90 minutes
local ENGAGE_RANGE        = 3
local ARENA_STUCK_SEC     = 8           -- not moving this long while short of the target: put it next to it
local ARENA_FAR_YALMS     = 90          -- inside the battlefield but this far from its monsters: not in the arena
local CRATE_REACH         = 4
local LOOT_SEC            = 20          -- keep lotting this long after the crate opens
local JOB_CHANGE_TRIES    = 3           -- a member recruited for another job sets off for a Mog House this many times
local RUN_MAX_SEC         = 90 * 60     -- a run that's gone on this long is abandoned

-- Beastmen's Seal orbs: item -> seals (Shami, Port Jeuno).
bcnm.ORBS =
{
    [xi.item.CLOUDY_ORB] = 20,
    [xi.item.SKY_ORB]    = 30,
    [xi.item.STAR_ORB]   = 40,
    [xi.item.COMET_ORB]  = 50,
    [xi.item.MOON_ORB]   = 60,
}

-- Kindred's Seal orbs (KSNMs): endgame only - run by a linkshell
-- (worldbots_endgame.lua), never picked by a bot on its own (bestFight).
bcnm.KS_ORBS =
{
    [xi.item.CLOTHO_ORB]   = 6,
    [xi.item.LACHESIS_ORB] = 6,
    [xi.item.ATROPOS_ORB]  = 6,
    [xi.item.THEMIS_ORB]   = 18,
}

-----------------------------------
-- Catalogue: the Beastmen's Seal battlefields, from the live definitions.
-----------------------------------
local catalogue = nil

-- ENMs (2026-11-27: "open up bots to ENMs now - if they have access to the
-- zones via missions"): Promathia's key-item battlefields. Each needs its key
-- item, for every member (used up on entry); a bot gets it as a player does
-- from the quest NPC - simulated, ENM_KEY_COOLDOWN_SEC apart (retail's
-- five days) - and only once its Promathia story reaches the area (the
-- mission file whose completion opens it).
local ENM_KEYS = nil -- built on first use (enum load order)
local ENM_KEY_COOLDOWN_SEC = 5 * 24 * 3600
local function enmKeys()
    if ENM_KEYS == nil then
        local ki = xi.ki or xi.keyItem or {}
        ENM_KEYS = {}
        local function add(name, opens)
            if ki[name] then
                ENM_KEYS[ki[name]] = opens
            end
        end
        add('CENSER_OF_ABANDONMENT', '1_2_Below_the_Arks')       -- Spire of Holla
        add('CENSER_OF_ANTIPATHY', '1_2_Below_the_Arks')         -- Spire of Dem
        add('CENSER_OF_ANIMUS', '1_2_Below_the_Arks')            -- Spire of Mea
        add('MONARCH_BEARD', '2_5_Ancient_Vows')                 -- Monarch Linn
        add('ASTRAL_COVENANT', '3_5_Darkness_Named')             -- The Shrouded Maw (Test Your Mite)
        add('CENSER_OF_ACRIMONY', '5_2_Desires_of_Emptiness')    -- Spire of Vahzl
        add('SHAFT_2716_OPERATING_LEVER', '5_3_Three_Paths')     -- Mine Shaft #2716
        add('MIASMA_FILTER', '5_3_Three_Paths')                  -- Boneyard Gully
        add('ZEPHYR_FAN', '5_3_Three_Paths')                     -- Bearclaw Pinnacle
    end
    return ENM_KEYS
end

-- Its Promathia story reaches this ENM's area (the mission that opens it is done)?
local function enmOpen(bot, entry)
    local Q = xi.worldbots.quests
    if Q == nil or Q.catalogue == nil then
        return false
    end
    local file = enmKeys()[entry.keyItem]
    for i, m in ipairs(Q.catalogue().lines.cop or {}) do
        if m.file and string.find(m.file, file, 1, true) then
            return math.max(0, bot:getCharVar('[WB]ML_cop')) >= i
        end
    end
    return false
end

-- No road there (the Spires through Promyvion's memory flux, Monarch Linn
-- through Riverne's displacements - none of it on the bots' routes): the trek
-- is taken as done - the team is put at the entrance as the run starts, and
-- back where each one was when it's over. Queued, and done after a zone's bot
-- loop (bcnm.flushWarps from worldbots.lua): a bot moved in the middle of a
-- tick leaves a freed handle behind (the 16:01 crash, 2026-11-27).
bcnm._warps = bcnm._warps or {}
local function queueWarp(charId, zoneId, x, y, z)
    table.insert(bcnm._warps, { charId = charId, zoneId = zoneId, x = x, y = y, z = z })
end

function bcnm.flushWarps()
    if #bcnm._warps == 0 or TeleportBotCharacter == nil then
        return
    end
    local list = bcnm._warps
    bcnm._warps = {}
    for _, w in ipairs(list) do
        if GetPlayerByID(w.charId) then
            TeleportBotCharacter(w.charId, w.zoneId, w.x, w.y, w.z, math.random(0, 255))
        end
    end
end

-- Can it go in: the area open to it, and its key item in hand or due again.
function bcnm.enmReady(bot, entry, now)
    if not entry.enm or not enmOpen(bot, entry) then
        return false
    end
    return bot:hasKeyItem(entry.keyItem) or now >= bot:getCharVar('[WB]EnmKey_' .. entry.keyItem) + ENM_KEY_COOLDOWN_SEC
end

-- Its key item, as from the quest NPC (and the cooldown from now).
local function giveEnmKey(bot, entry, now)
    if not bot:hasKeyItem(entry.keyItem) then
        bot:addKeyItem(entry.keyItem)
        bot:setCharVar('[WB]EnmKey_' .. entry.keyItem, now)
    end
end

function bcnm.catalogue()
    if catalogue == nil then
        catalogue = {}
        for id, content in pairs(xi.battlefield.contents or {}) do
            local orb = content.requiredItems and content.requiredItems[1]
            local key = content.requiredKeyItems and content.requiredKeyItems[1]
            local enm = key ~= nil and enmKeys()[key] ~= nil
            if (orb and (bcnm.ORBS[orb] or bcnm.KS_ORBS[orb])) or enm then
                -- Drop chance of every item: weight / group total, per group.
                local drops = {}
                for _, group in ipairs(content.loot or {}) do
                    local total = 0
                    for _, entry in ipairs(group) do
                        total = total + (entry.weight or 0)
                    end

                    for _, entry in ipairs(group) do
                        if entry.itemId and entry.itemId ~= xi.item.GIL and entry.itemId ~= 0 and total > 0 then
                            drops[entry.itemId] = (drops[entry.itemId] or 0) + entry.weight / total
                        end
                    end
                end

                catalogue[id] =
                {
                    id       = id,
                    content  = content,
                    name     = content.name or string.lower(GetBattlefieldName and GetBattlefieldName(id) or tostring(id)),
                    orb      = (not enm) and orb or nil,
                    seals    = (not enm) and (bcnm.ORBS[orb] or 0) or 0,
                    ks       = (not enm) and bcnm.KS_ORBS[orb] ~= nil or false,
                    enm      = enm or nil,
                    keyItem  = enm and key or nil,
                    zoneId   = content.zoneId,
                    levelCap = content.levelCap or 0,
                    size     = content.maxPlayers,
                    drops    = drops,
                }
            end
        end
    end

    return catalogue
end

-- A mission's battlefield as a run entry (worldbots_quests.lua): no orb -
-- its mission is the way in.
local missionEntries = {}
function bcnm.missionEntry(id)
    if missionEntries[id] == nil then
        local content = xi.battlefield.contents and xi.battlefield.contents[id]
        if content == nil or not content.isMission then
            return nil
        end
        missionEntries[id] =
        {
            id       = id,
            content  = content,
            name     = content.name or string.lower(GetBattlefieldName and GetBattlefieldName(id) or tostring(id)),
            orb      = nil,
            seals    = 0,
            ks       = false,
            mission  = true,
            zoneId   = content.zoneId,
            levelCap = content.levelCap or 0,
            size     = content.maxPlayers or 6,
            drops    = {},
        }
    end
    return missionEntries[id]
end

-- A battlefield by id or by (part of) its script file name.
function bcnm.find(key)
    local cat = bcnm.catalogue()
    local id  = tonumber(key)
    if id then
        return cat[id]
    end

    key = string.lower(key or '')
    for _, entry in pairs(cat) do
        for name, bid in pairs(xi.battlefield.id or {}) do
            if bid == entry.id and string.find(string.lower(name), key, 1, true) then
                return entry
            end
        end
    end

    return nil
end

local SMALL_WORDS = { of = true, a = true, an = true, the = true, ['and'] = true, ['in'] = true, to = true, on = true, by = true, ['for'] = true }

-- "Birds of a Feather" from BIRDS_OF_A_FEATHER.
function bcnm.title(id)
    local words = {}
    for word in string.gmatch(string.lower(bcnm.idName(id)), '[^_]+') do
        if #words > 0 and SMALL_WORDS[word] then
            table.insert(words, word)
        else
            table.insert(words, word:sub(1, 1):upper() .. word:sub(2))
        end
    end

    return table.concat(words, ' ')
end

function bcnm.idName(id)
    for name, bid in pairs(xi.battlefield.id or {}) do
        if bid == id then
            return name
        end
    end

    return tostring(id)
end

-----------------------------------
-- Places: the entrance, and the spot inside an arena.
-----------------------------------
local function npcPos(npc)
    return { x = npc:getXPos(), y = npc:getYPos(), z = npc:getZPos() }
end

local function dist(a, b)
    local dx, dy, dz = a.x - b.x, (a.y or 0) - (b.y or 0), a.z - b.z
    return math.sqrt(dx * dx + dy * dy + dz * dz)
end

-- The fight's own entry NPC (BC_Entrance mostly; Ghelsba Outpost's is a
-- Hut_Door). entry may be a catalogue entry or a zone id (BC_Entrance).
local function entrancePos(entry)
    local zoneId = type(entry) == 'table' and entry.zoneId or entry
    local names  = type(entry) == 'table' and entry.content.entryNpcs or { 'BC_Entrance' }
    local zone   = GetZone(zoneId)
    for _, name in ipairs(names or { 'BC_Entrance' }) do
        for _, npc in pairs(zone and zone:queryEntitiesByName(name) or {}) do
            return npcPos(npc)
        end
    end

    return nil
end
bcnm.entrancePos = entrancePos

-- The battlefield's monsters. getMobs lists the ones a fight sets up by mob
-- id; fights set up by name (addEssentialMobs - Birds of a Feather's Macha
-- and Nemans) come back empty, so those are found by the names in the
-- fight's groups, in this battlefield and arena.
local function arenaMobs(zoneId, battlefield, content)
    local listed = battlefield:getMobs(true, true) or {}
    if #listed > 0 then
        return listed
    end

    local zone     = GetZone(zoneId)
    local out, seen = {}, {}
    local area, id = battlefield:getArea(), battlefield:getID()
    for _, group in ipairs(content.groups or {}) do
        for _, name in ipairs(group.mobs or {}) do
            for _, mob in pairs(zone and zone:queryEntitiesByName(name) or {}) do
                local mobField = mob:getBattlefieldID() == id and mob:getBattlefield()
                if mobField and mobField:getArea() == area and not seen[mob:getID()] then
                    seen[mob:getID()] = true
                    table.insert(out, mob)
                end
            end
        end
    end

    return out
end

-- The navmesh piece a point is on (0 = unknown).
local function islandAt(zoneId, pos)
    local r = GetBotNavRoute and GetBotNavRoute(zoneId, pos.x, pos.y, pos.z, pos.x, pos.y, pos.z)
    return r and r.fromIsland or 0
end

-- Can `p` be walked to straight from `from`? The navmesh route between them
-- exists and isn't much longer than the straight line. A random point a few
-- yalms from a door can sit just over a fence or a wall - the same navmesh
-- piece (it joins up the long way round), but put there a bot is on the
-- wrong side of Ghelsba's palisade from the Hut Door.
local function directlyReachable(zoneId, from, p)
    if not GetBotNavRoute then
        return true
    end

    local r = GetBotNavRoute(zoneId, from.x, from.y, from.z, p.x, p.y, p.z)
    if r == nil or r.route == nil then
        return false
    end

    local walked, at = 0, from
    for _, corner in ipairs(r.route) do
        walked = walked + dist(at, corner)
        at     = corner
    end

    return walked <= dist(from, p) * 1.5 + 2
end

-- A random point within `radius` of `spot` that's directly reachable from it
-- (see above); the spot itself if none turns up.
function bcnm.nearSpot(zoneId, spot, radius)
    local zone = GetZone(zoneId)
    for _ = 1, 12 do
        local p = zone and zone:getRandomNavmeshPoint(spot, radius) or nil
        if p and directlyReachable(zoneId, spot, p) then
            return p
        end
    end

    return spot
end

-- A standing spot near `near` on the arena floor - the navmesh piece the
-- monsters (at `floor`) are on. A random point by the exit circle could land
-- on a ledge of its own: Swiftwind stood on one, 24 yalms from the crabs
-- with no way down, while the rest of the team fought and died. Failing
-- that, by the monsters themselves.
function bcnm.floorSpot(zoneId, near, floor, radius)
    local zone   = GetZone(zoneId)
    local island = islandAt(zoneId, floor)
    for _ = 1, 12 do
        local p = zone and zone:getRandomNavmeshPoint(near, radius) or nil
        if p and (island == 0 or islandAt(zoneId, p) == island) and directlyReachable(zoneId, near, p) then
            return p
        end
    end

    for _ = 1, 12 do
        local p = zone and zone:getRandomNavmeshPoint(floor, 12) or nil
        if p and (island == 0 or islandAt(zoneId, p) == island) then
            return p
        end
    end

    return floor
end

-- Inside the arena: by the arena's Burning Circle (where an entering player
-- appears), found as the circle nearest the battlefield's monsters.
local function arenaPos(zoneId, battlefield, content)
    local zone = GetZone(zoneId)
    local cx, cy, cz, n = 0, 0, 0, 0
    for _, mob in pairs(arenaMobs(zoneId, battlefield, content)) do
        cx, cy, cz, n = cx + mob:getXPos(), cy + mob:getYPos(), cz + mob:getZPos(), n + 1
    end

    if n == 0 or zone == nil then
        return nil
    end

    local centre = { x = cx / n, y = cy / n, z = cz / n }
    local best, bestDist = nil, math.huge
    local exits = {}
    for _, name in ipairs(content.exitNpcs or { 'Burning_Circle' }) do
        for _, npc in pairs(zone:queryEntitiesByName(name) or {}) do
            table.insert(exits, npc)
        end
    end

    for _, npc in ipairs(exits) do
        local d = dist(npcPos(npc), centre)
        if d < bestDist then
            best, bestDist = npcPos(npc), d
        end
    end

    best = best or centre
    return bcnm.floorSpot(zoneId, best, centre, 3)
end

-----------------------------------
-- Runs
-----------------------------------
function bcnm.runOf(charId)
    local leaderId = memberOf[charId]
    return leaderId and runs[leaderId] or nil
end

-- Off the battlefield run it's on, before it's gone in (called to a
-- linkshell event): the run goes on without it - or ends, with nobody left
-- to lead or follow.
function bcnm.release(charId)
    local run = bcnm.runOf(charId)
    if run == nil or run.area then
        return false
    end

    memberOf[charId] = nil
    for i = #run.members, 1, -1 do
        if run.members[i] == charId then
            table.remove(run.members, i)
        end
    end
    local state = xi.worldbots.internal.getState(charId, GetSystemTime())
    if state and state.goal and state.goal.kind == 'bcnm' then
        state.goal = nil
    end
    if (run.leaderId == charId or #run.members < 2) and bcnm._endRun then
        bcnm._endRun(run, 'abandoned', 'a member was called away')
    end

    return true
end

-- Is this bot on a battlefield run (other plans stand aside)?
function bcnm.busy(charId)
    if memberOf[charId] ~= nil and bcnm.sweep then
        bcnm.sweep(GetSystemTime()) -- (a run that's over doesn't hold its members)
    end

    return memberOf[charId] ~= nil
end

bcnm._plans = bcnm._plans or {} -- charId -> { entryId, at }: bots on their way to buy an orb
local plans  = bcnm._plans
local PLAN_TRACK_SEC = 90 * 60

local function planCount(entryId)
    local now, n = GetSystemTime(), 0
    for charId, p in pairs(plans) do
        if now >= p.at + PLAN_TRACK_SEC then
            plans[charId] = nil
        elseif entryId == nil or p.entryId == entryId then
            n = n + 1
        end
    end

    return n
end

local function runCount()
    local n = 0
    for _ in pairs(runs) do
        n = n + 1
    end

    return n
end

-- Actual arena count per zone (mirrors onBattlefieldHandlerInitialize in battlefield.lua).
local ONE_AREA_ZONES =
{
    [xi.zone.GHELSBA_OUTPOST]       = true,
    [xi.zone.RIVERNE_SITE_B01]      = true,
    [xi.zone.THE_GARDEN_OF_RUHMET]  = true,
}

local function zoneMaxAreas(zoneId)
    if ONE_AREA_ZONES[zoneId] then
        return 1
    end
    return 3
end

-- Mirrors CBattlefieldHandler::AllowsPerBcnmArenas(): strictly one active
-- battlefield per physical arena room (areas 1..3) so two BCNMs never spawn
-- on top of each other in the same physical arena.
local function zoneAllowsPerBcnm(zoneId)
    return false
end

local function conflictGroup(zoneId, entryId)
    if not zoneAllowsPerBcnm(zoneId) or entryId == nil then
        return 0
    end
    if entryId >= 5 and entryId <= 7 then
        return 5
    elseif entryId >= 70 and entryId <= 72 then
        return 70
    elseif entryId >= 101 and entryId <= 103 then
        return 101
    elseif entryId >= 194 and entryId <= 196 then
        return 194
    elseif entryId >= 517 and entryId <= 519 then
        return 517
    elseif entryId == 677 or entryId == 678 then
        return 677
    end
    return entryId
end

-- True if any real player (non-bot, non-hidden GM) is currently in zoneId.
local function realPlayersInZone(zoneId)
    local zone = GetZone(zoneId)
    for _, p in pairs(zone and zone:getPlayers() or {}) do
        if not IsBotCharacter(p:getID()) and p:getCharVar('GMHidden') ~= 1 then
            return true
        end
    end
    return false
end

-- How many arenas bots may hold in this zone (for a conflict group):
-- all physical arenas when no real player is present; reserve 1 when a real player is in the zone.
local function botAreaCap(zoneId)
    local maxA = zoneMaxAreas(zoneId)
    if realPlayersInZone(zoneId) then
        return maxA > 1 and (maxA - 1) or 0
    end
    return maxA
end

-- Arenas currently occupied by active bot runs for this zone / conflict group.
local function botAreasIn(zoneId, entryId)
    local grp = conflictGroup(zoneId, entryId)
    local n   = 0
    for _, run in pairs(runs) do
        if run.entry.zoneId == zoneId and run.area then
            if grp == 0 or conflictGroup(zoneId, run.entry.id) == grp then
                n = n + 1
            end
        end
    end

    return n
end

-- Total bot demand (in-arena + travelling + orb-buying plans) for this zone / conflict group.
local function botDemandFor(zoneId, entryId)
    local grp = conflictGroup(zoneId, entryId)
    local n   = 0
    for _, run in pairs(runs) do
        if run.entry.zoneId == zoneId then
            if grp == 0 or conflictGroup(zoneId, run.entry.id) == grp then
                n = n + 1
            end
        end
    end
    local cat = bcnm.catalogue()
    for _, plan in pairs(plans) do
        local e = cat[plan.entryId]
        if e and e.zoneId == zoneId then
            if grp == 0 or conflictGroup(zoneId, e.id) == grp then
                n = n + 1
            end
        end
    end
    return n
end

-- Total runs + plans heading for or inside zoneId (across all fights, for gentle spread).
local function zoneDemand(zoneId)
    local n = 0
    for _, run in pairs(runs) do
        if run.entry.zoneId == zoneId then
            n = n + 1
        end
    end
    local cat = bcnm.catalogue()
    for _, plan in pairs(plans) do
        local e = cat[plan.entryId]
        if e and e.zoneId == zoneId then
            n = n + 1
        end
    end
    return n
end

-- FIFO: is `run` the earliest gathered team waiting for an arena in its conflict group?
local function isFirstWaiting(run)
    local z   = run.entry.zoneId
    local grp = conflictGroup(z, run.entry.id)
    local myT = run.waitingSince or run.gatherSince or run.startedAt or 0
    for _, other in pairs(runs) do
        if
            other ~= run and other.phase == 'travel' and other.waitingSince and
            other.entry.zoneId == z and (grp == 0 or conflictGroup(z, other.entry.id) == grp)
        then
            if other.waitingSince < myT or (other.waitingSince == myT and other.leaderId < run.leaderId) then
                return false
            end
        end
    end
    return true
end

-- Spectating: real players with GM rights online hear when a bot team goes
-- into an arena (with the !goto to watch) and how it ends. Off for one GM
-- with !worldbot bcnm watch off (char var [WB]BcnmWatchOff).
local function tellGMs(text)
    for zoneId = 0, 300 do
        local zone = GetZone(zoneId)
        for _, p in pairs(zone and zone:getPlayers() or {}) do
            if
                not IsBotCharacter(p:getID()) and
                p:getGMLevel() > 0 and
                p:getCharVar('[WB]BcnmWatchOff') == 0
            then
                p:printToPlayer('[Battlefield] ' .. text, xi.msg.channel.SYSTEM_3)
            end
        end
    end
end

bcnm.tellGMs = tellGMs

local function jobsOf(run)
    local jobs = {}
    for _, id in ipairs(run.members) do
        local m = GetPlayerByID(id)
        if m then
            table.insert(jobs, string.format('%s %s%d', m:getName(), xi.worldbots.log.jobName(m:getMainJob()), m:getMainLvl()))
        end
    end

    return table.concat(jobs, ', ')
end

-- The leader of the party charId is actually in (the engine's), or nil solo.
local function engineLeader(charId)
    for _, m in ipairs(GetBotParty(charId) or {}) do
        if m.isLeader then
            return m.charId
        end
    end

    return nil
end

local function note(run, event, message, data)
    local leader = GetPlayerByID(run.leaderId)
    if leader then
        data = data or {}
        data.battlefield = run.entry.id
        data.name        = bcnm.idName(run.entry.id)
        data.members     = #run.members
        data.member_ids  = table.concat(run.members, ',') -- the website's battlefield panel (chronicle.py); the log's JSON takes no lists
        -- Each member's jobs as they are now, in member_ids order ("1/13,3/4":
        -- main/sub ids) - the website's records show which lineups win.
        local jobs = {}
        for _, id in ipairs(run.members) do
            local m = GetPlayerByID(id)
            table.insert(jobs, m and string.format('%d/%d', m:getMainJob(), m:getSubJob()) or '0/0')
        end
        data.jobs = table.concat(jobs, ',')
        data.zone_id     = run.entry.zoneId
        data.zone        = GetBotZoneName(run.entry.zoneId)
        data.cap         = run.entry.levelCap
        data.size        = run.entry.size
        data.seals       = run.entry.seals
        data.area        = data.area or run.area
        data.started     = run.startedAt
        data.entered     = run.enteredAt
        xi.worldbots.log.event(leader, xi.worldbots.log.NOTABLE, 'bcnm', event, message, data)
    end
end

local function endRun(run, outcome, reason)
    if run.ended then
        return
    end

    run.ended = true
    for id, o in pairs(run.enmOrigin or {}) do
        queueWarp(id, o.zoneId, o.x, o.y, o.z) -- (back from the trek: no road out either)
    end
    for _, id in ipairs(run.members) do
        memberOf[id] = nil
        local state = xi.worldbots.internal.getState(id, GetSystemTime())
        if state and state.goal and state.goal.kind == 'bcnm' then
            state.goal = nil
        end
    end

    runs[run.leaderId] = nil

    -- What the bots learn: each fight's wins and losses (server-wide), which
    -- the choice of fight weighs (bcnm.successChance). Only fights entered.
    if run.area and (outcome == 'won' or outcome == 'lost') then
        local key = (outcome == 'won' and '[WB]BcnmW_' or '[WB]BcnmL_') .. run.entry.id
        SetServerVariable(key, GetServerVariable(key) + 1)
    end

    -- A rest before the next one, after a fight (not a run that never got
    -- in): the initiator longer (seals to save up).
    for _, id in ipairs(run.area and run.members or {}) do
        local m = GetPlayerByID(id)
        if m then
            m:setCharVar('[WB]BcnmRestUntil', GetSystemTime() + (id == run.leaderId and LEADER_REST_SEC or MEMBER_REST_SEC))
        end
    end

    -- Everyone gets the tidy-up (bcnm.afterStep: out of the cutscene, the
    -- arena's restrictions off), and stays urgent until its next tick - its
    -- zone dropping out of the awake budget the moment the run ended left
    -- members frozen in the win cutscene. reportActivity downgrades it then.
    for _, id in ipairs(run.members) do
        local state = xi.worldbots.internal.getState(id, GetSystemTime())
        local m     = GetPlayerByID(id)
        if state and m then
            state.bcnmAfter = state.bcnmAfter or { zoneId = m:getZoneID(), at = GetSystemTime(), entryId = run.entry.id }
        end
    end

    local minutes = math.floor((GetSystemTime() - run.startedAt) / 60)
    local name    = bcnm.title(run.entry.id)
    local text
    if outcome == 'won' then
        text = string.format('%s\'s party won %s in %d minutes', run.leaderName, name, minutes)
    elseif outcome == 'lost' then
        text = string.format('%s\'s party lost %s (%s)', run.leaderName, name, reason or 'defeated')
    else
        text = string.format('%s\'s battlefield run (%s) was called off: %s', run.leaderName, name, reason or 'unknown')
    end

    note(run, 'bcnm_' .. outcome, text, { outcome = outcome, reason = reason, minutes = minutes, area = run.area })
    if run.missionKey and xi.worldbots.quests then
        pcall(xi.worldbots.quests.onBattlefieldEnd, run, outcome)
    end
    if run.area then
        tellGMs(text)
    end
end
bcnm._endRun = endRun -- (for bcnm.release, above)

bcnm.endRun = endRun

-- Every run, every SWEEP_SEC, from whichever bot asks first: the checks in
-- bcnm.step only happen when a member's own step gets that far, which it
-- doesn't once they've wandered off (levelling elsewhere, a dormant zone) -
-- Eira's Petrifying Pair stayed "fighting" for 11 hours that way, and its
-- members counted as busy (no new runs, no party plans) all that time.
local SWEEP_SEC        = 30
local FIGHT_GRACE_SEC  = 60 -- (just entered: the others may still be arriving)
bcnm._sweptAt = bcnm._sweptAt or 0

local function sweep(now)
    if now < bcnm._sweptAt + SWEEP_SEC then
        return
    end

    bcnm._sweptAt = now
    for _, run in pairs(runs) do
        if now >= run.startedAt + RUN_MAX_SEC then
            endRun(run, 'abandoned', 'it went on too long')
        elseif run.phase == 'fight' and now >= (run.enteredAt or now) + FIGHT_GRACE_SEC then
            -- In the fight, and nobody's in the battlefield any more.
            local inside = false
            for _, id in ipairs(run.members) do
                local m = GetPlayerByID(id)
                if m and m:getZoneID() == run.entry.zoneId and m:getBattlefield() ~= nil then
                    inside = true
                    break
                end
            end

            if not inside then
                endRun(run, 'lost', 'everyone fell or left')
            end
        end
    end
end

bcnm.sweep = sweep

-- Starts a run: leaderId holds (or is given, by a GM) the orb; members (the
-- leader first) are formed into a party and head for the battlefield.
-- Returns the run, or nil + a reason.
-- (A member with no road to the arena - Monarch Linn behind Riverne's
-- displacements, the Spires behind Promyvion: the trek taken as done, at the
-- entrance as the run starts and back after - 2026-11-28: Ancient Vows teams
-- "travelled" for hours and were called off, holding their members.)
local function trekIn(run, entry)
    local at = entrancePos(entry)
    if at == nil then
        return
    end
    run.enmOrigin = run.enmOrigin or {}
    for _, id in ipairs(run.members or {}) do
        local m = GetPlayerByID(id)
        if m and m:getZoneID() ~= entry.zoneId and GetBotRouteNextLine(m:getZoneID(), entry.zoneId, id) == nil then
            run.enmOrigin[id] = { zoneId = m:getZoneID(), x = m:getXPos(), y = m:getYPos(), z = m:getZPos() }
            queueWarp(id, entry.zoneId, at.x + math.random(-3, 3), at.y, at.z + math.random(-3, 3))
        end
    end
end

function bcnm.start(entry, memberIds, now, giveOrb, opts)
    local run, why = bcnm.startRun(entry, memberIds, now, giveOrb, opts)
    if run then
        pcall(trekIn, run, entry)
    end
    return run, why
end

function bcnm.startRun(entry, memberIds, now, giveOrb, opts)
    opts = opts or {}
    if runCount() >= MAX_RUNS then
        return nil, 'too many bot battlefield runs at once'
    end

    if #memberIds > entry.size then
        return nil, string.format('%s takes at most %d', bcnm.idName(entry.id), entry.size)
    end

    for _, id in ipairs(memberIds) do
        if memberOf[id] then
            return nil, string.format('bot %d is already on a run', id)
        end

        if GetPlayerByID(id) == nil or not IsBotCharacter(id) then
            return nil, string.format('bot %d is not spawned', id)
        end
    end

    local leader = GetPlayerByID(memberIds[1])
    if entry.orb and giveOrb and leader:getItemCount(entry.orb) == 0 then
        leader:addItem(entry.orb)
    end

    if entry.orb and leader:getItemCount(entry.orb) == 0 and not opts.needOrb and not opts.noOrb then
        return nil, 'the leader has no orb'
    end

    -- One party, the leader leading it. (Not "set off to train": the party
    -- is formed for the fight - log.muteGoals.)
    local party = xi.worldbots.party
    for _, id in ipairs(memberIds) do
        xi.worldbots.log.muteGoals(id)
    end
    for _, id in ipairs(memberIds) do
        local bot    = GetPlayerByID(id)
        party.stopSeeking(id) -- no party picks it up on the way
        local record = party.get(bot, id, now)
        if record and record.leaderId ~= memberIds[1] then
            if record.leaderId == id then
                party.leaderLeaves(record, now, 'for a battlefield')
            else
                LeaveBotParty(id)
            end
        end

        -- In some other party the scripts don't track (party.get gives nil
        -- when it can't adopt one - its members scattered over zones): out of
        -- it all the same. (Cindy fought Wings of Fury still in the party of
        -- an earlier, lost Worm's Turn run; Lulu's party never got her.)
        if bot:getPartySize() > 1 and engineLeader(id) ~= memberIds[1] then
            LeaveBotParty(id)
        end
    end

    if #memberIds > 1 then
        local record = party.get(leader, memberIds[1], now)
        if record == nil or #record.members ~= #memberIds then
            if record then
                party.disband(record, now, 'for a battlefield')
            end

            record = party.forceForm(memberIds, now)
            if record == nil then
                return nil, 'could not form the party'
            end
        end

        -- Everyone really in it? (An invite to a bot still in another party
        -- is refused, though the scripts' record lists it.) Out and in again,
        -- once.
        local missing = {}
        for _, id in ipairs(memberIds) do
            if id ~= memberIds[1] and engineLeader(id) ~= memberIds[1] then
                table.insert(missing, id)
            end
        end

        if #missing > 0 then
            for _, id in ipairs(missing) do
                LeaveBotParty(id)
            end

            party.disband(record, now, 'for a battlefield')
            record = party.forceForm(memberIds, now)
            for _, id in ipairs(memberIds) do
                if record == nil or (id ~= memberIds[1] and engineLeader(id) ~= memberIds[1]) then
                    return nil, 'could not get everyone into one party'
                end
            end
        end

        record.zoneId   = entry.zoneId
        record.spot     = nil
        record.wantSize = #memberIds -- no recruiting into it
        record.bcnm     = true
    end

    local run =
    {
        entry      = entry,
        leaderId   = memberIds[1],
        leaderName = leader:getName(),
        members    = memberIds,
        phase      = 'travel',
        startedAt  = now,
        needOrb    = opts.needOrb, -- the initiator buys it from Shami on the way (bcnm.step)
        focus      = opts.focus,   -- { itemId, name, why }: what the initiator is after
        jobChanges = opts.jobChanges or {}, -- { [charId] = { main, sub } }: members changing job on the way
        auto       = opts.auto,    -- organised by the bots themselves
        missionKey = opts.mission, -- a mission's battlefield (worldbots_quests.lua: done when won)
    }

    runs[run.leaderId] = run
    for _, id in ipairs(memberIds) do
        memberOf[id] = run.leaderId
        if run.jobChanges[id] then
            local s = xi.worldbots.internal.getState(id, now)
            if s then
                s.bcnmJob, s.bcnmJobTried = run.jobChanges[id], nil
            end
        end
        SetBotActivity(id, 3, 0) -- urgent: whatever zone it's in (or walks into) stays awake
        local state = xi.worldbots.internal.getState(id, now)
        xi.worldbots.internal.setGoal(id, state, 'bcnm', entry.zoneId)
        state.goal.reachSpot = entrancePos(entry)
    end

    local why = ''
    if run.focus then
        why = string.format(', after %s (%s)', run.focus.name,
            run.focus.why == 'learn' and 'to learn' or run.focus.why == 'wear' and 'to wear' or run.focus.why == 'exp' and 'for the merits' or 'to sell')
    end

    note(run, 'bcnm_set_off', string.format('%s set off for %s with %d other%s to fight %s%s%s',
        run.leaderName, GetBotZoneName(entry.zoneId), #memberIds - 1, #memberIds == 2 and '' or 's', bcnm.title(entry.id), why,
        run.needOrb and ' - buying a ' .. bcnm.itemName(entry.orb) .. ' in Port Jeuno first' or ''),
        { focus = run.focus and run.focus.name, focus_why = run.focus and run.focus.why, auto = run.auto and 1 or 0 })

    return run
end

-- Everyone in the zone and close to the entrance?
local function gathered(run, spot)
    for _, id in ipairs(run.members) do
        local m = GetPlayerByID(id)
        if m == nil or m:getZoneID() ~= run.entry.zoneId or m:isDead() or dist(npcPos(m), spot) > GATHER_YALMS then
            return false
        end
    end

    return true
end

-- Registers the leader in a free arena and brings everyone in.
local function enter(run, now)
    local entry  = run.entry
    local leader = GetPlayerByID(run.leaderId)
    if leader == nil then
        return false, 'the leader is gone'
    end

    if botAreasIn(entry.zoneId, entry.id) >= botAreaCap(entry.zoneId) then
        return false, nil -- wait: bots already hold their share of this arena group
    end

    local area, result
    local maxA = zoneMaxAreas(entry.zoneId)
    for tryArea = 1, maxA do
        result = leader:registerBattlefield(entry.id, tryArea, run.leaderId, entry.content)
        if result == xi.battlefield.returnCode.CUTSCENE then
            area = tryArea
            break
        elseif result ~= xi.battlefield.returnCode.INCREMENT_REQUEST then
            break
        end
    end

    if area == nil then
        if result == xi.battlefield.returnCode.REQS_NOT_MET then
            return false, 'the battlefield would not take them'
        end

        return false, nil -- all arenas busy: wait
    end

    local battlefield = leader:getBattlefield()
    if battlefield == nil then
        leader:delStatusEffect(xi.effect.BATTLEFIELD)
        return false, 'registration failed'
    end

    run.area        = area
    run.battlefield = battlefield
    leader:setEnteredBattlefield(true)

    local effect = leader:getStatusEffect(xi.effect.BATTLEFIELD)
    for _, id in ipairs(run.members) do
        if id ~= run.leaderId then
            local m = GetPlayerByID(id)
            if m and not m:getBattlefield() then
                if effect then
                    m:copyStatusEffect(effect)
                end

                m:registerBattlefield(entry.id, area, run.leaderId, entry.content)
                if m:enterBattlefield() then
                    m:setEnteredBattlefield(true)
                end
            end
        end
    end

    -- Into the arena, by its Burning Circle.
    local spot = arenaPos(entry.zoneId, battlefield, entry.content)
    run.arenaSpot = spot
    for _, id in ipairs(run.members) do
        local m = GetPlayerByID(id)
        if m and m:getBattlefield() then
            local p = spot and bcnm.floorSpot(entry.zoneId, spot, spot, 2) or spot
            if p then
                m:setPos(p.x, p.y, p.z, m:getRotPos())
            end
        end
    end

    run.phase     = 'fight'
    run.enteredAt = now
    note(run, 'bcnm_entered', string.format('%s\'s party entered %s (arena %d)', run.leaderName, bcnm.title(entry.id), area),
        { area = area })
    tellGMs(string.format('%s (%s, cap %d) is starting in arena %d: %s. Watch: !goto %s',
        bcnm.idName(entry.id), GetBotZoneName(entry.zoneId), entry.levelCap, area, jobsOf(run), run.leaderName))
    return true
end

-- Battlefields where only some monsters matter (by battlefield id: the
-- names worth fighting). Darkness Named: Diabolos - the Diremites in the pit
-- under the floor come back ten seconds after dying, and were often nearer:
-- Gilgamesh's party was put down among them and fought Diremites for the
-- whole half hour, Diabolos untouched (2026-12-06).
bcnm.FOCUS =
{
    [704] = { 'Diabolos' }, -- Darkness Named (its mob is Diabolos_DN)
}

-- Worth fighting here? (no FOCUS: everything; else a name starting with one of its)
function bcnm.focusOn(entryId, mob)
    local focus = bcnm.FOCUS[entryId]
    if focus == nil then
        return true
    end
    local name = mob:getName()
    for _, prefix in ipairs(focus) do
        if string.sub(name, 1, #prefix) == prefix then
            return true
        end
    end
    return false
end

-- The live battlefield monster a member should be fighting: the one the
-- party's already on (assist), else the nearest.
local function targetFor(bot, run)
    local battlefield = bot:getBattlefield()
    if battlefield == nil then
        return nil
    end

    local leader = GetPlayerByID(run.leaderId)
    local leaderTarget = leader and leader:isEngaged() and leader:getTarget()
    if leaderTarget and leaderTarget:isAlive() and bcnm.focusOn(run.entry.id, leaderTarget) then
        return leaderTarget
    end

    local best, bestDist = nil, math.huge
    for _, mob in pairs(arenaMobs(run.entry.zoneId, battlefield, run.entry.content)) do
        if mob:isAlive() and mob:isSpawned() and bcnm.focusOn(run.entry.id, mob) then
            local d = bot:checkDistance(mob)
            if d < bestDist then
                best, bestDist = mob, d
            end
        end
    end

    return best
end

local function crateOf(run)
    local battlefield = run.battlefield
    local crateId     = battlefield and battlefield:getArmouryCrate() or 0
    if crateId == 0 and run.entry.content.armouryCrates and run.area then
        crateId = run.entry.content.armouryCrates[run.area] or 0
    end

    local crate = crateId ~= 0 and GetNPCByID(crateId) or nil
    if crate and crate:getStatus() == xi.status.NORMAL then
        return crate
    end

    return nil
end

-- One member's tick on a run. True = it handled this tick (other plans wait).
local PARTY_CHECK_SEC = 10

function bcnm.keepTogether(run, leader, now)
    local leaderId = run.leaderId
    local lead     = engineLeader(leaderId)
    if lead ~= nil and lead ~= leaderId then
        return -- the leader is in someone else's party: nothing it can invite into
    end

    local strays = {}
    for _, id in ipairs(run.members) do
        if id ~= leaderId and memberOf[id] == leaderId and engineLeader(id) ~= leaderId then
            local m = GetPlayerByID(id)
            if m and not m:isDead() then
                table.insert(strays, id)
            end
        end
    end

    if #strays == 0 then
        return
    end

    -- What it looked like, for the log: each member's zone and party leader.
    local seen = {}
    for _, id in ipairs(run.members) do
        local m = GetPlayerByID(id)
        table.insert(seen, string.format('%d@%s>%s', id, m and tostring(m:getZoneID()) or '?', tostring(engineLeader(id))))
    end

    for _, id in ipairs(strays) do
        LeaveBotParty(id)
    end

    local added = FormBotParty(leaderId, strays) or 0
    run.partyRepairs = (run.partyRepairs or 0) + 1
    xi.worldbots.log.event(leader, xi.worldbots.log.NOTABLE, 'bcnm', 'bcnm_party_repair',
        string.format('%s brought %d of %d stray team members back into the party', leader:getName(), added, #strays),
        { battlefield = run.entry.id, strays = table.concat(strays, ','), added = added, seen = table.concat(seen, ' '),
          phase = run.phase, repairs = run.partyRepairs })
end

function bcnm.step(bot, charId, state, now, zoneId)
    sweep(now)
    local run = bcnm.runOf(charId)
    if run == nil then
        if state.bcnmPlan then
            return bcnm.planStep(bot, charId, state, now, zoneId)
        end

        return false
    end

    if now >= run.startedAt + RUN_MAX_SEC then
        endRun(run, 'abandoned', 'it went on too long')
        return false
    end

    local entry = run.entry

    -- The leader keeps its team in its party: anyone who has dropped out of
    -- it (the engine lost Elara's whole party on the way to Ghelsba; Cindy and
    -- Windrunner fought outside theirs) is brought back in.
    if charId == run.leaderId and now >= (run.partyCheckAt or 0) then
        run.partyCheckAt = now + PARTY_CHECK_SEC
        bcnm.keepTogether(run, bot, now)
    end

    -- The initiator buys the orb from Shami in Port Jeuno on the way; the
    -- others go on and wait at the entrance.
    if run.needOrb and charId == run.leaderId then
        return bcnm.orbErrand(bot, charId, state, now, zoneId, run)
    end

    -- Past the entrance and no longer inside (died and went home, or left):
    -- out of this run. The battlefield decides how it ends for the rest.
    if run.phase ~= 'travel' and (zoneId ~= entry.zoneId or bot:getBattlefield() == nil) then
        memberOf[charId] = nil
        if state.goal and state.goal.kind == 'bcnm' then
            state.goal = nil
        end

        local left = 0
        for _, id in ipairs(run.members) do
            if memberOf[id] then
                left = left + 1
            end
        end

        if left == 0 then
            endRun(run, 'lost', 'everyone fell or left')
        end

        return false
    end

    -- Recruited for a job it isn't on: the Mog House first (the 'jobs' goal:
    -- worldbots.lua plan walks it there and makes the change).
    if state.bcnmJob and run.phase == 'travel' then
        local info = GetBotJobInfo(charId)
        if info and info.mainJob == state.bcnmJob.main then
            xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'bcnm', 'bcnm_job_change',
                string.format('%s changed job to fill a slot for %s', bot:getName(), bcnm.title(entry.id)),
                { battlefield = entry.id, job = info.mainJob, sub = info.subJob })
            state.bcnmJob, state.bcnmJobTried = nil, nil
            if state.goal and state.goal.kind == 'jobs' then
                state.goal = nil
            end
        elseif state.goal and state.goal.kind == 'jobs' then
            return false -- on its way to the Mog House
        elseif (state.bcnmJobTried or 0) >= JOB_CHANGE_TRIES then
            -- The trip kept falling through (a goal dropped on the way, the
            -- change refused): it comes as it is.
            xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'bcnm', 'bcnm_job_change_failed',
                string.format('%s could not change job for %s and is coming as it is', bot:getName(), bcnm.title(entry.id)),
                { battlefield = entry.id, job = info and info.mainJob or 0, wanted = state.bcnmJob.main })
            state.bcnmJob, state.bcnmJobTried = nil, nil
        else
            -- (Again from wherever it is now: a Warp Ring to its home point
            -- left Berganchan nearer a different Mog House.)
            local home = xi.worldbots.nearestTown(bot, charId, zoneId, 'mog')
            if home == 0 then
                state.bcnmJob = nil
            else
                xi.worldbots.internal.setGoal(charId, state, 'jobs', home)
                state.goal.jobs    = state.bcnmJob
                state.bcnmJobTried = (state.bcnmJobTried or 0) + 1
                return false
            end
        end
    end

    -- On the way: the route planner (plan) takes it there.
    if zoneId ~= entry.zoneId then
        if state.goal == nil or state.goal.kind ~= 'bcnm' then
            xi.worldbots.internal.setGoal(charId, state, 'bcnm', entry.zoneId)
            state.goal.reachSpot = entrancePos(entry)
        end

        return false
    end

    if run.phase == 'travel' then
        local spot = entrancePos(entry)
        if spot == nil then
            endRun(run, 'abandoned', 'no entrance found')
            return false
        end

        -- In the zone but on a piece of it the entrance isn't on: out and
        -- back in by the right line (plan follows the goal's reachSpot).
        if GetBotRouteToSpot and now >= (state.bcnmSideCheckAt or 0) then
            state.bcnmSideCheckAt = now + 3
            local side = GetBotRouteToSpot(zoneId, entry.zoneId, spot.x, spot.y, spot.z, charId)
            state.bcnmWrongSide = side ~= nil and not side.here
        end

        if state.bcnmWrongSide then
            if state.goal == nil or state.goal.kind ~= 'bcnm' then
                xi.worldbots.internal.setGoal(charId, state, 'bcnm', entry.zoneId)
            end

            state.goal.reachSpot = spot
            return false
        end

        run.gatherSince = run.gatherSince or now
        if dist(npcPos(bot), spot) > GATHER_YALMS * 0.6 then
            if now >= (state.bcnmWalkAt or 0) then
                state.bcnmWalkAt = now + 3
                local p = bcnm.nearSpot(zoneId, spot, 4)
                WalkBotTo(charId, p.x, p.y, p.z)
            end

            return true
        end

        if charId == run.leaderId and gathered(run, spot) then
            run.waitingSince = run.waitingSince or now
            if isFirstWaiting(run) then
                local ok, reason = enter(run, now)
                if not ok and reason then
                    endRun(run, 'abandoned', reason)
                elseif not ok and now >= run.waitingSince + WAIT_TIMEOUT_SEC then
                    endRun(run, 'abandoned', 'all arenas stayed busy too long')
                end
            elseif now >= run.waitingSince + WAIT_TIMEOUT_SEC then
                endRun(run, 'abandoned', 'the queue at the entrance took too long')
            end
        elseif charId == run.leaderId and now >= run.gatherSince + GATHER_TIMEOUT_SEC then
            endRun(run, 'abandoned', 'the party never got together')
        end

        return true
    end

    if run.phase == 'fight' then
        -- (on something the fight doesn't need - a Diremite that came for it
        -- in the pit: off it, and back to what matters - bcnm.FOCUS)
        local on = bcnm.FOCUS[entry.id] and bot:isEngaged() and bot:getTarget()
        if on and not bcnm.focusOn(entry.id, on) then
            local want = targetFor(bot, run)
            if want then
                if bot:checkDistance(want) <= ENGAGE_RANGE + 2 then
                    EngageBotTarget(charId, want:getID())
                else
                    bot:disengage()
                end
            end
        end
        if bot:isEngaged() or bot:isDead() then
            return false -- combat as usual
        end

        -- Far from its monsters and no way to walk there: not in the arena -
        -- put it in. (A long arena is walked: Qu'Bia's start 96 yalms from
        -- the Doll Factory, and the bots were put back by the exit circle
        -- every tick - through the walls - and never got there.)
        local target = targetFor(bot, run)
        if
            target and bot:checkDistance(target) > ARENA_FAR_YALMS and
            not directlyReachable(entry.zoneId, npcPos(bot), npcPos(target))
        then
            run.arenaSpot = run.arenaSpot or arenaPos(entry.zoneId, bot:getBattlefield(), entry.content)
            local spot = run.arenaSpot and bcnm.nearSpot(entry.zoneId, run.arenaSpot, 2) or run.arenaSpot
            if spot then
                bot:setPos(spot.x, spot.y, spot.z, bot:getRotPos())
                return true
            end
        end

        -- A pure caster out of MP rests rather than walking in to melee
        -- (engaging it here only for partyRest to disengage it again looped:
        -- Palom, WHM, in and out all fight). It gets up to cure (combatStep).
        if target and xi.worldbots.magic.staysOutOfMelee(bot, state) then
            state.healing = true
            return false
        end

        if target then
            -- Not getting anywhere (a ledge, a corner the path can't leave):
            -- next to the target, on its floor.
            local here = npcPos(bot)
            if state.bcnmStill == nil or dist(here, state.bcnmStill.pos) > 1.5 then
                state.bcnmStill = { pos = here, since = now }
            elseif bot:checkDistance(target) > ENGAGE_RANGE and now >= state.bcnmStill.since + ARENA_STUCK_SEC then
                local at   = npcPos(target)
                local spot = bcnm.floorSpot(entry.zoneId, at, at, 4)
                bot:setPos(spot.x, spot.y, spot.z, bot:getRotPos())
                state.bcnmStill = nil
                return true
            end

            if bot:checkDistance(target) > ENGAGE_RANGE then
                if now >= (state.bcnmWalkAt or 0) then
                    state.bcnmWalkAt = now + 1
                    WalkBotTo(charId, target:getXPos(), target:getYPos(), target:getZPos())
                end
            else
                EngageBotTarget(charId, target:getID())
            end

            return true
        end

        -- Everything's dead: the first member to reach the crate opens it.
        local crate = crateOf(run)
        if crate and not run.crateOpened then
            if bot:checkDistance(crate) > CRATE_REACH then
                if now >= (state.bcnmWalkAt or 0) then
                    state.bcnmWalkAt = now + 2
                    WalkBotTo(charId, crate:getXPos(), crate:getYPos(), crate:getZPos())
                end
            else
                run.crateOpened = true
                -- The initiator spent the seals: it gets the item it came
                -- for, the rest pass on it (botcombat.cpp LotBotTreasure).
                if run.focus and run.focus.itemId and SetBotLootClaim then
                    SetBotLootClaim(run.leaderId, run.focus.itemId, LOOT_SEC + 30)
                end

                entry.content:handleOpenArmouryCrate(bot, crate)
                for _, id in ipairs(run.members) do
                    local s = xi.worldbots.internal.getState(id, now)
                    if s then
                        s.lootUntil = now + LOOT_SEC
                    end
                end
            end
        end

        return true
    end

    return true
end

-----------------------------------
-- Leaving: the battlefield removes everyone at the end (won, lost, timed
-- out) and starts the win/loss cutscene. A bot has no client: end the event
-- and put it back at the entrance. Wraps Battlefield:onBattlefieldLeave
-- (once, kept across reloads).
-----------------------------------
local function onLeft(player, battlefield, leavecode)
    local charId = player:getID()
    if not IsBotCharacter(charId) then
        return
    end

    -- The tidy-up runs in its own tick (bcnm.afterStep): the engine clears an
    -- entity's timers when it leaves a battlefield, so a timer set here was
    -- lost for some of them (stuck in the win cutscene).
    local state = xi.worldbots.internal.getState(charId, GetSystemTime())
    if state then
        local run = bcnm.runOf(charId)
        state.bcnmAfter = { zoneId = player:getZoneID(), at = GetSystemTime(), entryId = run and run.entry.id }
    end

    local run = bcnm.runOf(charId)
    if run and not run.ended then
        if leavecode == xi.battlefield.leaveCode.WON then
            endRun(run, 'won')
        elseif leavecode == xi.battlefield.leaveCode.LOST then
            endRun(run, 'lost', 'defeated or out of time')
        end
    end
end

-- Hooked once per Battlefield class (battlefield.lua reloading makes a new
-- one): bcnm._leaveHook is ours, anything else is the original.
bcnm._onLeft = onLeft
if Battlefield and Battlefield.onBattlefieldLeave ~= bcnm._leaveHook then
    local original = Battlefield.onBattlefieldLeave
    bcnm._leaveHook = function(self, player, battlefield, leavecode)
        original(self, player, battlefield, leavecode)
        local ok, err = pcall(bcnm._onLeft, player, battlefield, leavecode)
        if not ok then
            print('[worldbots_bcnm] leave hook: ' .. tostring(err))
        end
    end

    Battlefield.onBattlefieldLeave = bcnm._leaveHook
end

-- Every tick, before anything else (worldbots.lua): a bot left in an event
-- (it has no client to end one - a battlefield's win/loss cutscene) is
-- released after a moment, and once out of its battlefield it loses the
-- arena's level/support job restriction (the engine left it on) and is put
-- back at the entrance. True = it did something this tick.
local EVENT_RELEASE_SEC = 5
local AFTER_WATCH_SEC   = 60 -- after a run: keep the arena's restrictions off this long

function bcnm.afterStep(bot, charId, state, now)
    if bot:isInEvent() then
        state.eventSince = state.eventSince or now
        if now >= state.eventSince + EVENT_RELEASE_SEC then
            bot:release()
            state.eventSince = nil
        end

        return true
    end

    state.eventSince = nil

    local after = state.bcnmAfter
    if after == nil then
        return false
    end

    -- Won or lost, the engine keeps players registered until the time limit
    -- runs out (a player's client walks out after the cutscene): leave now.
    local battlefield = bot:getBattlefield()
    if battlefield then
        local status = battlefield:getStatus()
        if status == xi.battlefield.status.WON or status == xi.battlefield.status.LOST then
            bot:leaveBattlefield(xi.battlefield.leaveCode.EXIT)
            return true
        end

        return false
    end

    -- The arena's restrictions off - and kept off for a minute: the engine's
    -- own cleanup can put the level cap back after the first removal
    -- (Swiftwind walked out of a lost fight still capped at 31).
    for _, effect in ipairs({ xi.effect.LEVEL_RESTRICTION, xi.effect.SJ_RESTRICTION, xi.effect.BATTLEFIELD }) do
        if bot:hasStatusEffect(effect) then
            bot:delStatusEffectSilent(effect)
        end
    end

    if not after.moved then
        after.moved   = true
        after.clearAt = now + AFTER_WATCH_SEC
        local spot = bot:getZoneID() == after.zoneId and entrancePos(after.entryId and bcnm.catalogue()[after.entryId] or after.zoneId)
        if spot then
            local pt = bcnm.nearSpot(bot:getZoneID(), spot, 5)
            bot:setPos(pt.x, pt.y, pt.z, bot:getRotPos())
        end

        return true
    end

    if now >= after.clearAt then
        state.bcnmAfter = nil
    end

    return false
end

-----------------------------------
-- A team for a fight, by job: a tank, a healer, (six) a support job, then
-- damage - from bots online at or above minLevel (default the cap: the arena
-- caps them anyway), free (not on a run, hired, on a campaign, resting from
-- one, or in a party that's going well), the shortest walk there first.
-- leaderId (optional) is in it already, and counts for its own job's slot.
-----------------------------------
local TANK_JOBS    = { [xi.job.PLD] = true, [xi.job.WAR] = true, [xi.job.NIN] = true, [xi.job.RUN] = true }
local HEALER_JOBS  = { [xi.job.WHM] = true, [xi.job.RDM] = true, [xi.job.SCH] = true }
local SUPPORT_JOBS = { [xi.job.RDM] = true, [xi.job.BRD] = true, [xi.job.COR] = true, [xi.job.SMN] = true, [xi.job.GEO] = true, [xi.job.SCH] = true }

function bcnm.assemble(entry, size, minLevel, leaderId)
    size     = math.min(size or entry.size, entry.size)
    minLevel = minLevel or entry.levelCap
    local now = GetSystemTime()

    local candidates = {}
    for _, z in ipairs(GetBotAwakeZones()) do
        local zone = GetZone(z.zoneId)
        for _, p in pairs(zone and zone:getPlayers() or {}) do
            local id    = p:getID()
            local state = id ~= leaderId and IsBotCharacter(id) and xi.worldbots.internal.getState(id, now)
            if
                state and
                not (xi.worldbots.testers and xi.worldbots.testers.is(id)) and -- (testers: only runs a test starts)
                p:getMainLvl() >= minLevel and
                not memberOf[id] and
                not p:isDead() and
                not p:isEngaged() and
                p:getBattlefield() == nil and
                p:getCharVar('[WB]BcnmRestUntil') <= now and
                not (state.goal and (state.goal.kind == 'logoff' or state.goal.kind == 'jobs' or state.goal.kind == 'craft')) and
                not state.crafting and
                not (xi.worldbots.hire and xi.worldbots.hire.isHired(state)) and
                not (xi.worldbots.campaign and xi.worldbots.campaign.get(p)) and
                not (p:getPartySize() > 1 and xi.worldbots.party.holdsTogether(p, id, now))
            then
                local walk = 0
                if p:getZoneID() ~= entry.zoneId then
                    local route = GetBotRouteNextLine(p:getZoneID(), entry.zoneId, id)
                    walk = route and route.walk
                end

                if walk then
                    table.insert(candidates, { id = id, job = p:getMainJob(), walk = walk, zoneId = p:getZoneID() })
                end
            end
        end
    end

    table.sort(candidates, function(a, b)
        return a.walk < b.walk
    end)

    local team, used, have = {}, {}, {}
    local leader = leaderId and GetPlayerByID(leaderId)
    if leader then
        table.insert(team, leaderId)
        local job = leader:getMainJob()
        have.tank    = TANK_JOBS[job]
        have.healer  = not have.tank and HEALER_JOBS[job]
        have.support = not have.tank and not have.healer and SUPPORT_JOBS[job]
    end

    local function take(test)
        for _, c in ipairs(candidates) do
            if not used[c.id] and #team < size and test(c) then
                used[c.id] = true
                table.insert(team, c.id)
                return true
            end
        end

        return false
    end

    -- Nobody on a job for the slot: someone with one levelled to the cap
    -- changes to it at a Mog House on the way (bcnm.step), as a player
    -- would to fill a party. changes: { [charId] = { main, sub } }.
    local changes = {}
    local function takeByChange(jobSet)
        for _, c in ipairs(candidates) do
            if not used[c.id] and #team < size then
                local info = GetBotJobInfo(c.id)
                local best, bestLevel = nil, 0
                for job in pairs(jobSet) do
                    local level = info and info.unlocked[job] and info.levels[job] or 0
                    if level >= minLevel and level > bestLevel then
                        best, bestLevel = job, level
                    end
                end

                local p = best and GetPlayerByID(c.id)
                if p and xi.worldbots.nearestTown(p, c.id, c.zoneId, 'mog') ~= 0 then
                    used[c.id] = true
                    table.insert(team, c.id)
                    changes[c.id] = { main = best, sub = xi.worldbots.jobs.subFor and xi.worldbots.jobs.subFor(c.id, best) or 0 }
                    return true
                end
            end
        end

        return false
    end

    local function fill(jobSet)
        return take(function(c) return jobSet[c.job] end) or takeByChange(jobSet)
    end

    -- A Paladin or a Ninja first (on it, or changing to it); the others only with neither about.
    if not have.tank and not fill({ [xi.job.PLD] = true, [xi.job.NIN] = true }) then
        fill(TANK_JOBS)
    end

    if not have.healer then
        fill(HEALER_JOBS)
    end

    if size >= 6 and not have.support then
        fill(SUPPORT_JOBS)
    end

    while #team < size and take(function() return true end) do
    end

    return team, changes
end

function bcnm.pickTeam(entry, size, minLevel)
    return bcnm.assemble(entry, size, minLevel, nil)
end

-----------------------------------
-- Bots running battlefields of their own accord.
--
-- A bot picking its next goal, out of a party, with Beastmen's Seals saved
-- up, sometimes looks at the fights it could open: what each drops, how much
-- each piece is worth to it - a spell it can't buy in a shop to learn (Utsusemi:
-- Ni, Refresh, Phalanx, Raise II...), a gear upgrade, or what it would fetch
-- on the Auction House - times the chance of it dropping, times how often bots
-- have won that fight (the meta, as far as it goes), less the walk. The best,
-- if it's worth it, becomes its focus: it recruits a team by job, buys the
-- orb from Shami with its own seals on the way, and leads them in. Members
-- pay nothing, as for players.
-----------------------------------
local CONSIDER_EVERY_SEC = 20 * 60 -- a bot looks at the fights at most this often
local START_SPACING_SEC  = 15      -- server-wide: bots start a run at most this often
local ENM_XP_PER_POINT   = 100     -- an ENM's EXP reward: this much is worth a point (3000: 30)
local MIN_RUN_VALUE      = 12      -- worth at least this much (points, below) to organise one...
local RUN_CHANCE_PER     = 150     -- ...and then a chance of value / this (5-40%): a good fight isn't the only thing to do
local LEVEL_SPREAD       = 15      -- leads fights capped down to this many levels under it (loot still sells)
local CROWD_FACTOR       = 0.5     -- each run or orb trip already on a fight halves its appeal
local WALK_DECAY_PER_KM  = 0.85    -- each 1000 yalms to walk multiplies a fight's appeal by this
local LEARN_POINTS       = 60      -- a spell it can use and can't buy in a shop
local LEARN_SHOP_POINTS  = 8       -- ...one a shop sells
local GEAR_POINTS_PER    = 4       -- per point of gear gain (EvaluateBotGearItem)
local MIN_GEAR_GAIN      = 3
local SELL_GIL_PER_POINT = 600     -- what it would fetch on the AH: a point per this much gil...
local SELL_MAX_POINTS    = 50      -- ...up to this
local SEAL               = xi.item.BEASTMENS_SEAL
local SHAMI_ZONE         = xi.zone.PORT_JEUNO
local SHAMI_REACH        = 5

-- Runs started by the bots themselves: on unless a GM turned them off
-- (!worldbot bcnm autorun off).
function bcnm.autoEnabled()
    return GetServerVariable('[WB]BcnmAutoOff') == 0
end

-- How often bots have won this fight: (wins + 1) / (fights + 2).
function bcnm.successChance(id)
    local won, lost = GetServerVariable('[WB]BcnmW_' .. id), GetServerVariable('[WB]BcnmL_' .. id)
    return (won + 1) / (won + lost + 2), won, lost
end

-- Beastmen's Seals it has: carried, in any bag (most sit in the Mog Safe) or
-- left with Shami.
local function sealsOf(bot)
    return bot:getItemCount(SEAL) + bot:getSeals(0)
end

local function hasUsableOrb(bot, orb)
    return bot:getItemCount(orb) > 0 and bot:getWornUses(orb) < (xi.battlefield.itemUses[orb] or 1)
end

-- "Jagd Gorget", as the rest of the activity log writes item names.
local function itemName(itemId)
    local item = GetReadOnlyItem(itemId)
    local name = item and xi.worldbots.log.humanName(item:getName()) or 'something'
    return (name:gsub("(%a)([%w']*)", function(first, rest)
        return first:upper() .. rest
    end))
end

bcnm.itemName = itemName

-- What an item would fetch on the AH, in points (shared, refreshed every 10 min).
local salePoints = {}
local function sellPoints(charId, itemId, now)
    local cached = salePoints[itemId]
    if cached and now < cached.at + 600 then
        return cached.points
    end

    local m     = GetBotAuctionMarket(charId, itemId, false)
    local price = 0
    if m then
        if (m.historyCount or 0) > 0 then
            price = m.median or 0
        elseif (m.lowest or 0) > 0 then
            price = m.lowest
        else
            price = (m.vendorPrice or 0) * 3
        end
    end

    local points = math.min(SELL_MAX_POINTS, price / SELL_GIL_PER_POINT)
    salePoints[itemId] = { points = points, at = now }
    return points
end

-- An item's worth to this bot (points) and why: 'learn', 'wear' or 'sell'.
-- Its sponsor's battlefield goal (the gear planner's "Run ... for it"):
-- char vars WB_S_BFWISH (item) / WB_S_BFWISH_AT, for BFWISH_SEC - the fight
-- that drops it is worth BFWISH_FACTOR times more to it.
local BFWISH_SEC    = 3 * 24 * 60 * 60
local BFWISH_FACTOR = 5
local BFWISH_POINTS = 100

local function bfWish(charId, itemId, now)
    local bot = GetPlayerByID(charId)
    return bot and bot:getCharVar('WB_S_BFWISH') == itemId and now - bot:getCharVar('WB_S_BFWISH_AT') < BFWISH_SEC
end

local function itemWorth(charId, itemId, now)
    -- Promyvion ENM Visions & Images are untradable placeholders; value them by the
    -- actual gear / material Venessa trades them for in Ru'Lude Gardens.
    if xi.worldbots.gear and xi.worldbots.gear.venessaRewards then
        local rew = xi.worldbots.gear.venessaRewards()[itemId]
        if rew and rew > 0 then
            itemId = rew
        end
    end
    if bfWish(charId, itemId, now) then
        local gain = EvaluateBotGearItem(charId, itemId) or 0
        return math.max(BFWISH_POINTS, gain * GEAR_POINTS_PER * BFWISH_FACTOR), 'wish'
    end
    if IsUsefulBotScroll(charId, itemId) then
        local inShops = xi.worldbots.shop.soldInShops and xi.worldbots.shop.soldInShops(itemId)
        return inShops and LEARN_SHOP_POINTS or LEARN_POINTS, 'learn'
    end

    local gain = EvaluateBotGearItem(charId, itemId) or 0
    if gain > MIN_GEAR_GAIN then
        return gain * GEAR_POINTS_PER, 'wear'
    end

    return sellPoints(charId, itemId, now), 'sell'
end

-- The fight worth most to this bot right now: { entry, score, focus } or nil.
function bcnm.bestFight(bot, charId, now)
    local level  = bot:getMainLvl()
    local seals  = sealsOf(bot)
    local zoneId = bot:getZoneID()
    local best   = nil
    for _, entry in pairs(bcnm.catalogue()) do
        if
            not entry.ks and
            level >= entry.levelCap and
            (entry.enm or level <= entry.levelCap + LEVEL_SPREAD) and -- (an ENM: any level over its cap - it levels them down, as players run them)
            (entry.enm and bcnm.enmReady(bot, entry, now) or
             (not entry.enm and (seals >= entry.seals or hasUsableOrb(bot, entry.orb)))) and
            botDemandFor(entry.zoneId, entry.id) < botAreaCap(entry.zoneId)
        then
            local walk = 0
            if zoneId ~= entry.zoneId then
                local route = GetBotRouteNextLine(zoneId, entry.zoneId, charId)
                walk = route and route.walk
                if walk == nil and entry.enm and entrancePos(entry) then
                    walk = 0 -- (the trek: bcnm.flushWarps)
                end
            end

            if walk then
                local value, focus, focusValue = 0, nil, 0
                for itemId, chance in pairs(entry.drops) do
                    local worth, why = itemWorth(charId, itemId, now)
                    value = value + chance * worth
                    if chance * worth > focusValue then
                        focus, focusValue = { itemId = itemId, why = why }, chance * worth
                    end
                end
                -- (an ENM's big EXP reward - what players ran them for: merits
                -- at 75; most of the drops are Rare/Ex and worth nothing to sell)
                local xp = entry.enm and entry.content and entry.content.grantXP or 0
                if xp > 0 then
                    local evMult = xi.worldbots.events and xi.worldbots.events.mod and xi.worldbots.events.mod('enmMult', 1.0) or 1.0
                    local enmBoost = (bot:getMainLvl() >= 75 and 1.8 or (bot:getMainLvl() >= 50 and 1.5 or 1.0)) * evMult
                    local xpWorth = (xp / ENM_XP_PER_POINT) * enmBoost
                    value = value + xpWorth
                    if xpWorth > focusValue then
                        focus, focusValue = { itemId = 0, why = 'exp' }, xpWorth
                    end
                end

                -- Others already on this fight or in this zone: spread bots across
                -- fights and zones rather than crowding one entrance.
                local crowd = botDemandFor(entry.zoneId, entry.id) + zoneDemand(entry.zoneId) * 0.25

                local score = value * bcnm.successChance(entry.id) * WALK_DECAY_PER_KM ^ (walk / 1000) * CROWD_FACTOR ^ crowd
                if focus and (best == nil or score > best.score) then
                    best = { entry = entry, score = score, focus = focus }
                end
            end
        end
    end

    return best
end

-- Pays for an orb with its own seals: the ones left with Shami first, then
-- the seal items, from whatever bag they're in.
local function spendSeals(bot, charId, count)
    local stored = math.min(bot:getSeals(0), count)
    if stored > 0 then
        bot:delSeals(stored, 0)
        count = count - stored
    end

    -- Bag by bag, a seal at a time (delItem takes from the first stack it
    -- finds; most seals sit in the Mog Safe, which GetBotItems doesn't list).
    for _, bag in ipairs({ xi.inv.INVENTORY, xi.inv.MOGSATCHEL, xi.inv.MOGSACK, xi.inv.MOGCASE, xi.inv.MOGSAFE, xi.inv.STORAGE, xi.inv.MOGSAFE2 }) do
        while count > 0 and bag and bot:delItem(SEAL, 1, bag) do
            count = count - 1
        end
    end

    return count <= 0
end

bcnm._spendSeals = spendSeals -- (tests)

local function shamiPos()
    local zone = GetZone(SHAMI_ZONE)
    for _, npc in pairs(zone and zone:queryEntitiesByName('Shami') or {}) do
        return npcPos(npc)
    end

    return nil
end

-- Picking its next goal (worldbots.lua pickGoal), out of a party: organise a
-- battlefield run? True = one started (the goals are set).
function bcnm.consider(bot, charId, state, now)
    if
        not bcnm.autoEnabled() or
        now < (state.bcnmConsiderAt or 0) or
        bot:getPartySize() > 1 or
        memberOf[charId] or
        (xi.worldbots.endgame and xi.worldbots.endgame.busy and xi.worldbots.endgame.busy(charId))
    then
        return false
    end

    state.bcnmConsiderAt = now + CONSIDER_EVERY_SEC
    if
        runCount() + planCount() >= MAX_RUNS or
        now < (bcnm._lastAutoStart or 0) + START_SPACING_SEC or
        bot:getCharVar('[WB]BcnmRestUntil') > now or
        (xi.worldbots.hire and xi.worldbots.hire.isHired(state)) or
        (xi.worldbots.campaign and xi.worldbots.campaign.get(bot))
    then
        return false
    end

    local best = bcnm.bestFight(bot, charId, now)
    if best == nil or best.score < MIN_RUN_VALUE then
        return false
    end

    if math.random() > math.min(0.4, math.max(0.05, best.score / RUN_CHANCE_PER)) then
        return false
    end

    local entry = best.entry
    local team, changes = bcnm.assemble(entry, entry.size, entry.levelCap, charId)
    local need  = entry.size >= 6 and 5 or entry.size
    if entry.enm then
        -- (an ENM: everyone needs the area open and the key item - those who
        -- can't come are left out)
        local kept = {}
        for _, id in ipairs(team) do
            local m = GetPlayerByID(id)
            if m and bcnm.enmReady(m, entry, now) then
                table.insert(kept, id)
            end
        end
        team = kept
        need = math.min(need, 6)
    end
    if #team < need then
        return false -- not enough free bots of the right level: another time (no seals spent)
    end
    if entry.enm then
        for _, id in ipairs(team) do
            local m = GetPlayerByID(id)
            if m then
                giveEnmKey(m, entry, now)
            end
        end
        xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'bcnm', 'enm_keys',
            string.format('%s got the %s and gathered %d for %s', bot:getName(),
                (GetKeyItemName and GetKeyItemName(entry.keyItem)) or 'key item', #team, bcnm.title(entry.id)),
            { battlefield = entry.id, key_item = entry.keyItem, members = #team })
    end

    best.focus.name = best.focus.itemId == 0 and 'experience' or itemName(best.focus.itemId)

    -- No orb yet: to Shami for one first, alone - as a player would - and
    -- recruit once it's in hand. (A team sent ahead stood at Balga's Dais
    -- while its leader crossed the map from Windurst to Port Jeuno.)
    if entry.orb and not hasUsableOrb(bot, entry.orb) then
        local shami = shamiPos()
        if shami == nil then
            return false
        end

        state.bcnmPlan = { entryId = entry.id, focus = best.focus, at = now }
        plans[charId]  = { entryId = entry.id, at = now }
        xi.worldbots.internal.setGoal(charId, state, 'bcnm', SHAMI_ZONE)
        state.goal.reachSpot = shami
        bcnm._lastAutoStart  = now
        xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'bcnm', 'bcnm_plan',
            string.format('%s headed to Port Jeuno to trade Beastmen\'s Seals for a %s, planning to fight %s for %s (%s)',
                bot:getName(), itemName(entry.orb), bcnm.title(entry.id), best.focus.name,
                best.focus.why == 'learn' and 'to learn' or best.focus.why == 'wear' and 'to wear' or 'to sell'),
            { battlefield = entry.id, name = bcnm.idName(entry.id), zone = GetBotZoneName(entry.zoneId), focus = best.focus.name, focus_why = best.focus.why })
        return true
    end

    local run = bcnm.start(entry, team, now, false, { focus = best.focus, auto = true, jobChanges = changes, noOrb = entry.enm or nil })
    if run then
        bcnm._lastAutoStart = now
    end

    return run ~= nil
end

-- Buys the orb: its own seals to Shami (the cracked one it may hold goes back).
local function buyOrb(bot, charId, entry)
    if sealsOf(bot) < entry.seals or not spendSeals(bot, charId, entry.seals) then
        return false
    end

    if bot:getItemCount(entry.orb) > 0 then
        bot:delItem(entry.orb, 1)
    end

    bot:addItem(entry.orb)
    xi.worldbots.log.event(bot, xi.worldbots.log.DETAIL, 'bcnm', 'bcnm_orb',
        string.format('%s traded %d Beastmen\'s Seals for a %s', bot:getName(), entry.seals, itemName(entry.orb)),
        { seals = entry.seals, orb = entry.orb, battlefield = entry.id })
    return true
end

bcnm.buyOrb = buyOrb

local PLAN_MAX_SEC = 90 * 60 -- an orb trip that's taken this long is given up

-- A bot on its way to Shami for an orb (bcnm.consider): buy it, then recruit
-- and lead the run. False = other plans carry on this tick (the route
-- planner walks it to Port Jeuno).
function bcnm.planStep(bot, charId, state, now, zoneId)
    local plan  = state.bcnmPlan
    local entry = bcnm.catalogue()[plan.entryId]
    if
        entry == nil or
        now >= plan.at + PLAN_MAX_SEC or
        state.goal == nil or state.goal.kind ~= 'bcnm' or -- something else took over (a party, a GM)
        bot:getPartySize() > 1
    then
        state.bcnmPlan = nil
        plans[charId]  = nil
        return false
    end

    if zoneId ~= SHAMI_ZONE then
        return false
    end

    local shami = shamiPos()
    if shami and dist(npcPos(bot), shami) > SHAMI_REACH then
        if now >= (state.bcnmWalkAt or 0) then
            state.bcnmWalkAt = now + 3
            local p = bot:getZone():getRandomNavmeshPoint(shami, 1.5) or shami
            WalkBotTo(charId, p.x, p.y, p.z)
        end

        return true
    end

    state.bcnmPlan = nil
    plans[charId]  = nil
    state.goal     = nil
    if not hasUsableOrb(bot, entry.orb) and not buyOrb(bot, charId, entry) then
        return false
    end

    -- Orb in hand: the team. Not enough free right now: it keeps the orb and
    -- tries again at its next goal (consider: a usable orb counts as the seals).
    local team, changes = bcnm.assemble(entry, entry.size, entry.levelCap, charId)
    if #team < (entry.size >= 6 and 5 or entry.size) or runCount() >= MAX_RUNS or botDemandFor(entry.zoneId, entry.id) >= botAreaCap(entry.zoneId) then
        state.bcnmConsiderAt = now + 10 * 60
        return false
    end

    bcnm.start(entry, team, now, false, { focus = plan.focus, auto = true, jobChanges = changes })
    return true
end



-- The initiator's errand: to Shami, buy the orb, then on to the fight.
function bcnm.orbErrand(bot, charId, state, now, zoneId, run)
    local shami = shamiPos()
    if shami == nil then
        endRun(run, 'abandoned', 'Shami could not be found')
        return false
    end

    if zoneId ~= SHAMI_ZONE then
        if state.goal == nil or state.goal.kind ~= 'bcnm' or state.goal.zoneId ~= SHAMI_ZONE then
            xi.worldbots.internal.setGoal(charId, state, 'bcnm', SHAMI_ZONE)
            state.goal.reachSpot = shami
        end

        return false -- the route planner takes it there
    end

    if dist(npcPos(bot), shami) > SHAMI_REACH then
        if now >= (state.bcnmWalkAt or 0) then
            state.bcnmWalkAt = now + 3
            local p = bot:getZone():getRandomNavmeshPoint(shami, 1.5) or shami
            WalkBotTo(charId, p.x, p.y, p.z)
        end

        return true
    end

    local entry = run.entry
    if not bcnm.buyOrb(bot, charId, entry) then
        endRun(run, 'abandoned', 'not enough seals for the orb')
        return false
    end

    run.needOrb = false

    xi.worldbots.internal.setGoal(charId, state, 'bcnm', entry.zoneId)
    state.goal.reachSpot = entrancePos(entry)
    return false
end

-- GM / debug line.
-- !worldbot bcnm probe <leader>: what the run's members can see in their
-- arena - its monsters (the engine's list, then the fallback), alive or not.
function bcnm.probe(leaderId)
    local run = runs[leaderId]
    if run == nil then
        return { 'no run led by ' .. leaderId }
    end

    local lines = { string.format('%s phase=%s area=%s', run.entry.key or '?', tostring(run.phase), tostring(run.area)) }
    local leader = GetPlayerByID(leaderId)
    local field  = leader and leader:getBattlefield()
    if field == nil then
        table.insert(lines, 'leader has no battlefield')
        return lines
    end

    local listed = field:getMobs(true, true) or {}
    table.insert(lines, string.format('engine list: %d mob(s); fallback: %d', #listed, #arenaMobs(run.entry.zoneId, field, run.entry.content)))
    for _, mob in pairs(arenaMobs(run.entry.zoneId, field, run.entry.content)) do
        table.insert(lines, string.format('  %s %d alive=%s spawned=%s at (%.1f, %.1f, %.1f) dist %.1f', mob:getName(), mob:getID(),
            tostring(mob:isAlive()), tostring(mob:isSpawned()), mob:getXPos(), mob:getYPos(), mob:getZPos(), leader:checkDistance(mob)))
    end
    return lines
end

function bcnm.describe()
    local lines = {}
    for _, run in pairs(runs) do
        table.insert(lines, string.format('%s: %s, %s, arena %s, %d members, %d min',
            run.leaderName, bcnm.idName(run.entry.id), run.phase, tostring(run.area), #run.members,
            math.floor((GetSystemTime() - run.startedAt) / 60)))
    end

    return lines
end

return bcnm
