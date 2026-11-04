-----------------------------------
-- xi.worldbots - AI for world-population bots.
--
-- A world bot is a real CCharEntity on a real (throwaway) account, spawned with
-- no live network socket (see src/map/utils/botutils.h) - not an NPC, not a mob,
-- not a mimic trust. The bot registry lives in the `world_bots` table (C++ side),
-- so this file holds only a per-bot AI scratch cache: reloading it loses
-- in-flight walks and current goals, nothing else.
--
-- Driven by xi.worldbots.onZoneTick, which the engine calls for every AWAKE zone
-- that contains bots (CZoneEntities::ZoneServer). A zone with no real players
-- goes dormant and stops ticking - unless levelling bots hold it awake: each bot
-- reports whether it needs its zone (reportActivity), and the engine keeps up to
-- map.WORLDBOTS_MAX_AWAKE_ZONES such zones running, busiest first
-- (botutils::UpdateBotAwakeZones). Idle bots (e.g. loitering in a city) let
-- their zone sleep until their next decision is due. Session keep-alive is
-- engine-side and works in dormant zones too.
--
-- Behaviour is GOAL-driven: a bot always has a reason to be where it is.
--   level - hunt in a zone whose mobs suit its level (engine-side scoring of
--           every zone's normal respawning mobs, see GetBotLevelingZones)
--   home  - go back to its nation's city (rest / shop / log off, later)
--   zone  - GM-ordered destination (!worldbot travel)
--   stay  - stay put (e.g. after a GM !bring)
-- If the goal zone isn't the current one, the bot follows a route across the
-- zone-line graph (GetBotRouteNextLine) - walking only to the line it needs,
-- one hop at a time. On arrival it settles at a sensible spot (a suitable mob
-- spawn point for `level`) and loiters there until the goal's dwell time runs
-- out, then picks a new goal, which is often "stay here".
--
-- In zones with social spots (cities: Mog House doors, Auction Counters, Home
-- Points - GetBotSocialSpots), non-levelling bots hang around those instead:
-- they drift between spots every few minutes, and often gather in small chat
-- circles - standing still in a ring, facing the centre, for a few minutes.
--
-- Combat (level goals): at its hunt spot a bot fights nearby mobs that suit
-- its level, always fights back when attacked (even mid-travel), rests with
-- /heal when hurt, and lots its loot. EXP and level-ups come from the normal
-- kill path. In a fight it uses its best weapon skill at 1000 TP, its spells
-- (cures, buffs, Utsusemi, and by main job enfeebles/nukes/songs/drains - see
-- worldbots_magic.lua) and job abilities from a per-ability policy
-- (ABILITY_POLICY). It swaps gear sets like a player - idle, engaged, weapon
-- skill, nuke, cure, enfeeble (worldbots_gear.lua). Between fights it cures up and pre-buffs; MP users also rest
-- for MP, and stand-off casters (BLM, SCH) fight from range while they have MP. If it dies it waits a little, returns to its home point, and its
-- goal walks it straight back to the same hunt spot.
--
-- Home point: a bot starts with a random crystal in its starting city (set
-- engine-side on spawn). It only changes when, leaving a city on a levelling
-- trip, the crystal nearest its exit is more convenient for that levelling zone
-- than its current home point - fewer zone hops away, or the same city but a
-- better-placed crystal. Sell trips and home visits never move it.
--
-- Bags: when nearly full it tosses its cheapest loot; if what's left is worth
-- selling, it heads to town, sells to the nearest vendor, then goes back.
--
-- Inventory: on spawn and every few minutes, a bot equips the best gear it can
-- wear and uses any spell scroll it can learn (ManageBotInventory - engine-side,
-- through the same equip/learn rules a player has).
--
-- Parties (worldbots_party.lua): from level 10 bots look for parties while
-- levelling; a matchmaker forms balanced bot parties that camp tougher prey,
-- the leader pulls when everyone's ready, members follow and assist.
--
-- Travel safety: while walking anywhere it Sneaks/Invisibles past mobs too
-- strong to fight, or waits for them to roam off (worldbots_travel.lua).
--
-- Zone-line crossing itself is engine-side: any bot that walks into a usable
-- zone line's area crosses it, like a real player. Loitering steers clear of
-- zone lines, so crossings only happen as part of travel (or a clipped path).
-- Combat comes later.
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}

-- charId -> per-bot scratch state:
--   zoneId, anchor = {x,y,z}, lastPos, walking, walkOrderAt, idleUntil,
--   lastPositionSaveTime, nextGoalCheckAt,
--   goal   = { kind, zoneId, untilTime, settled },
--   travel = { lineId, zoneId, target, attempts, bestDist }  -- walking to a zone line
--   walk   = { target, attempts, bestDist, purpose, circle } -- relocating within a zone
--   loiterRadius, nextSpotMoveAt, spotIndex,
--   chat   = { circle, untilTime }                           -- standing in a chat circle
-- Lazily filled on a bot's first tick; never authoritative (see header).
local states = {}

-- Scratch state that survives crossing a zone line (everything else is tied
-- to the zone it was in and is dropped on arrival).
local KEEP_ACROSS_ZONES =
{
    'goal', 'resumeGoal', 'hire', 'careerJob', 'jobsRetryAt', 'lastShopLevel', 'nextShopTripAt',
    'nmCooldown', 'nextNMCheckAt', 'logJob', 'logLevel', 'nextHuntSummaryAt', 'seekingShown',
    'seekRefreshAt', 'gear', 'magic', 'campMoves', 'sessionEndsAt', 'nextAHAt',
}

-- Logs every decision to the map log as [lua] lines. Testing aid only - keep
-- false: per-bot, per-step output would swamp the log at any real bot count.
local DEBUG = false

local LOITER_RADIUS_YALMS        = 8
local LOITER_MIN_STEP_YALMS      = 2  -- skip near-zero shuffles
local LOITER_PICK_ATTEMPTS       = 6
local LOITER_PAUSE_MIN_SEC       = 1  -- pause after arriving (initial test: keep moving;
local LOITER_PAUSE_MAX_SEC       = 2  -- longer "afk/idle" behaviour is a later phase)
local WALK_START_GRACE_SEC       = 2  -- a walk order that hasn't moved by then is retried
local WALK_MAX_STALLS            = 5  -- re-paths without getting closer before giving up
local POSITION_SAVE_INTERVAL_SEC = 30
local INVENTORY_CHECK_SEC        = 5 * 60 -- re-check gear/scrolls this often (and on spawn)

-- Combat
local HUNT_RADIUS                = 90     -- look for prey this far from the bot
local ENGAGE_RANGE               = 25     -- engage from here (the engine allows < 30); closer = walk first
local TARGET_CHECK_SEC           = 2      -- how often an idle hunter looks for prey
local ATTACKER_CHECK_SEC         = 1      -- how often to check for something attacking it
local REST_BELOW_HPP             = 50     -- /heal when HP% drops below this between fights
local REST_UNTIL_HPP             = 95     -- ...until back up to this
local LOOT_WINDOW_SEC            = 10     -- keep lotting this long after a fight ends
local DEATH_WAIT_SEC             = 20     -- lie dead this long before returning to the home point
local RAISE_WAIT_SEC             = 60     -- ...or this long when someone in the party can raise
local RAISE_ACCEPT_SEC           = 3      -- a beat before accepting a raise
local ACTION_CHECK_SEC           = 1      -- in a fight, consider a weapon skill / job ability this often
local ENGAGE_SETTLE_SEC          = 2      -- start-of-fight abilities wait this long after engaging

-- When to use each job ability (anything not listed is never used). Built from
-- xi.jobAbility names so a missing enum entry is simply skipped.
--   'engage'          - early in a fight (buffs, openers)
--   { hpBelow = n }   - when the bot's HP% drops below n (defensive / healing)
-- Provoke and the like are left out on purpose: pointless solo; parties later.
-- Built on first use (not at load) so it never depends on enum load order.
local ABILITY_POLICY = nil

local function abilityPolicy()
    if ABILITY_POLICY then
        return ABILITY_POLICY
    end

    ABILITY_POLICY = {}

    local policy =
    {
        -- WAR
        BERSERK     = 'engage',
        WARCRY      = 'engage',
        AGGRESSOR   = 'engage',
        RETALIATION = 'engage',
        RESTRAINT   = 'engage',
        BLOOD_RAGE  = 'engage',
        DEFENDER    = { hpBelow = 40 },
        -- MNK
        BOOST       = 'engage',
        FOCUS       = 'engage',
        DODGE       = { hpBelow = 60 },
        CHAKRA      = { hpBelow = 50 },
        -- THF
        STEAL       = 'engage',
        MUG         = 'engage',
        -- DRK
        LAST_RESORT = 'engage',
        -- PLD
        SENTINEL    = { hpBelow = 40 },
        -- DRG
        JUMP        = 'engage',
        HIGH_JUMP   = 'engage',
        -- SAM
        MEDITATE    = 'engage',
        THIRD_EYE   = 'engage',
        HASSO       = 'engage',
    }

    for name, when in pairs(policy) do
        local id = xi.jobAbility and xi.jobAbility[name]
        if id then
            ABILITY_POLICY[id] = when
        end
    end

    return ABILITY_POLICY
end

-- Bags
local BAG_CHECK_SEC              = 60     -- check bag space this often (and right after fights)
local BAG_WANT_FREE              = 2      -- keep at least this many slots free
local TOSS_MAX_VALUE             = 100    -- loot worth less than this (gil) gets tossed when bags fill
local HOMEPOINT_REACH_YALMS      = 6      -- must get this close to a crystal to set the home point

local ZONE_LINE_REACH_YALMS      = 10 -- fallback: cross explicitly if this close and stopped (C++ allows 20)
local ZONE_LINE_AVOID_MARGIN     = 3  -- loiter points stay this far outside any zone-line area
local SPOT_REACH_YALMS           = 4  -- close enough to a relocation spot to settle

-- Goals
local GOAL_DWELL_MIN_SEC         = 20 * 60 -- how long a bot stays once settled
local GOAL_DWELL_MAX_SEC         = 45 * 60
local GOAL_MAX_HOPS              = 6       -- don't plan levelling trips further than this (any level)
local BOT_START_GIL              = 50000     -- a bot's starting purse (given once - after that it earns its own)
local BOT_GIL_CAP_OLD            = 999999999 -- what older builds kept bots topped up to
local BOT_START_GIL_VAR          = '[WB]StartGil' -- char var: 1 once the starting purse is settled
local STUCK_WARP_AFTER           = 3         -- failed zone-line walks in a row before warping home
local BRING_PAUSE_SEC            = 30      -- after !bring / a GM teleport, wait this long before picking a goal
local CAMP_LEASH_YALMS           = 70      -- while levelling, only pull prey this close to the camp

-- How a bot's priorities shift with level. A fresh character does nothing but
-- level, close to home and away from anything aggressive that outclasses it;
-- city visits, longer trips and riskier zones come with levels.
--   homeChance   - chance a new goal is "go home" rather than "level"
--   stayChance   - chance to keep levelling where it is, if the zone suits
--   maxHops      - furthest levelling trip it plans (widened if nothing's in reach)
--   dangerWeight - how much each outclassing aggressive mob spawn counts
--                  against a zone (vs. each suitable prey spawn for it)
local LEVEL_TIERS =
{
    { below = 6,   homeChance = 0,    stayChance = 0.95, maxHops = 2, dangerWeight = 6 },
    { below = 11,  homeChance = 0,    stayChance = 0.90, maxHops = 3, dangerWeight = 4 },
    { below = 21,  homeChance = 0.08, stayChance = 0.80, maxHops = 4, dangerWeight = 3 },
    { below = 256, homeChance = 0.15, stayChance = 0.75, maxHops = 6, dangerWeight = 2 },
}

local function levelTier(level)
    for _, tier in ipairs(LEVEL_TIERS) do
        if level < tier.below then
            return tier
        end
    end

    return LEVEL_TIERS[#LEVEL_TIERS]
end
local GOAL_MIN_SUITABLE          = 6       -- suitable mob spawns for a zone to count as a levelling zone
local ZONE_QUALITY_CAP           = 24      -- past this many suitable spawns, more don't make training faster
local ZONE_GOOD_ENOUGH           = 14      -- quality (~Even Matches' worth of prey) at which a safe zone is good enough: no reason to travel on
local ZONE_SAFE_ENOUGH           = 0.6     -- safety a zone needs to count as good enough
local ZONE_HOP_DECAY             = 0.45    -- each zone hop multiplies a zone's appeal by this...
local ZONE_HOP_READY             = 0.15    -- ...plus this much more for a bot whose gear is up to date
local PARTY_HOP_DECAY            = 0.6     -- a party minds the trip less...
local PARTY_HOP_READY            = 0.25    -- ...and a well-geared one less still
local PARTY_MIN_HOPS             = 4       -- a party looks at least this far afield (5-6 when well geared)
local PARTY_STAY_SHARE           = 0.75    -- a party stays put only if here is at least this good, relatively
local READY_DANGER_SOLO          = 0.25    -- well geared, outclassing aggressive mobs count this much less solo...
local READY_DANGER_PARTY         = 0.4     -- ...and this much less in a party
local ZONE_CROWD_BOTS            = 8       -- bots training in a zone before it counts as crowded
local ZONE_JITTER                = 0.1     -- +-10% on zone scores, to spread bots over equal options
local ZONE_ALONG_THE_WAY         = 0.7     -- stop in a zone passed on the way if it's at least this good, relatively
local CAMP_IDLE_SEC              = 90      -- a camp with no prey for this long: move to another
local CAMP_MAX_MOVES             = 3       -- after this many empty camps in a row, rethink the zone
local CAMP_PLAYER_YALMS          = 15      -- a real player this close to the camp: move over, don't crowd them
local HESITATE_CHANCE            = 0.3     -- chance per action check to pause a beat before a weapon skill / spell
local GOAL_RETRY_SEC             = 60      -- after a failed plan, wait before trying again
local JOBS_RETRY_SEC             = 30 * 60 -- after a failed job change, wait this long before trying again

-- Social spots (cities)
local SOCIAL_SPOT_WEIGHTS        = { ah = 3, mog = 3, hp = 2 }
local SOCIAL_SPOT_SCATTER        = 4       -- stand within this of the spot (NPCs are behind counters)
local SOCIAL_LOITER_RADIUS       = 5       -- tighter wander around a spot, so bots cluster
local SOCIAL_MOVE_MIN_SEC        = 3 * 60  -- drift to a different spot this often
local SOCIAL_MOVE_MAX_SEC        = 8 * 60

-- Zone wakefulness: what each bot tells the engine (SetBotActivity, see botutils.h)
local ACTIVITY_ACTIVE            = 1       -- holds its zone awake (levelling, travelling, errands)
local ACTIVITY_RESTING           = 2       -- zone may sleep until the bot's next decision is due
local ACTIVITY_REPORT_SEC        = 30      -- re-report this often even if unchanged (heals lost engine state)
local ACTIVITY_RESTING_FALLBACK  = 60      -- wake-up delay when a resting bot has no goal end time

-- Chat circles
local CHAT_CHANCE                = 0.6     -- on heading to a spot, chance to join/start a chat circle
local CHAT_MAX_MEMBERS           = 5
local CHAT_RING_RADIUS           = 1.8     -- distance from the circle's centre
local CHAT_JOIN_YALMS            = 12      -- join an existing circle this close to the chosen spot
local CHAT_MIN_SEC               = 2 * 60
local CHAT_MAX_SEC               = 6 * 60

local function distance(a, b)
    local dx = a.x - b.x
    local dy = a.y - b.y
    local dz = a.z - b.z

    return math.sqrt(dx * dx + dy * dy + dz * dz)
end

local function horizontalDistance(a, b)
    local dx = a.x - b.x
    local dz = a.z - b.z

    return math.sqrt(dx * dx + dz * dz)
end

local function diag(charId, fmt, ...)
    if DEBUG then
        print(string.format('[worldbots] %d: ' .. fmt, charId, ...))
    end
end

-----------------------------------
-- Zone-line data (static per zone - fetched once)
-----------------------------------

local zoneLinesCache = {}

local function getZoneLines(zoneId)
    local lines = zoneLinesCache[zoneId]

    if lines == nil then
        lines = GetBotZoneLines(zoneId)
        zoneLinesCache[zoneId] = lines
    end

    return lines
end

local function nearZoneLine(pos, zoneId)
    for _, line in ipairs(getZoneLines(zoneId)) do
        if horizontalDistance(pos, line) <= line.radius + ZONE_LINE_AVOID_MARGIN then
            return true
        end
    end

    return false
end

-----------------------------------
-- Social spots (static per zone - fetched once)
-----------------------------------

local socialSpotsCache = {}

local function getSocialSpots(zoneId)
    local spots = socialSpotsCache[zoneId]

    if spots == nil then
        spots = GetBotSocialSpots(zoneId)
        socialSpotsCache[zoneId] = spots
    end

    return spots
end

-- Does this zone have an Auction Counter (an 'ah' social spot)?
local function hasAuctionCounter(zoneId)
    for _, spot in ipairs(getSocialSpots(zoneId)) do
        if spot.kind == 'ah' then
            return true
        end
    end

    return false
end

-- Weighted random spot index, avoiding `exclude` when there's a choice.
local function pickSocialSpot(spots, exclude)
    local total = 0
    for i, spot in ipairs(spots) do
        if i ~= exclude or #spots == 1 then
            total = total + (SOCIAL_SPOT_WEIGHTS[spot.kind] or 1)
        end
    end

    local roll = math.random() * total
    for i, spot in ipairs(spots) do
        if i ~= exclude or #spots == 1 then
            roll = roll - (SOCIAL_SPOT_WEIGHTS[spot.kind] or 1)
            if roll <= 0 then
                return i
            end
        end
    end

    return #spots
end

-----------------------------------
-- Chat circles: zoneId -> list of { center = {x,y,z}, members = { [charId] = angle }, count }
-- Shared across bots so they can find each other.
-----------------------------------

local circles = {}

local function leaveCircles(charId)
    for zoneId, list in pairs(circles) do
        for i = #list, 1, -1 do
            local circle = list[i]
            if circle.members[charId] then
                circle.members[charId] = nil
                circle.count = circle.count - 1
            end

            if circle.count <= 0 then
                table.remove(list, i)
            end
        end

        if #list == 0 then
            circles[zoneId] = nil
        end
    end
end

-- Angle on the ring furthest from the members already standing there.
local function freeAngle(circle)
    local best, bestGap = 0, -1

    for step = 0, 7 do
        local angle = step * math.pi / 4 + math.random() * 0.3
        local gap   = math.pi * 2

        for _, other in pairs(circle.members) do
            local d = math.abs(angle - other) % (math.pi * 2)
            gap = math.min(gap, math.min(d, math.pi * 2 - d))
        end

        if gap > bestGap then
            best, bestGap = angle, gap
        end
    end

    return best
end

-- Joins the nearest circle with room near `spot`, or starts one there. Returns
-- the circle and the bot's standing slot, or nil if no walkable slot was found.
local function joinCircle(charId, zone, spot)
    local zoneId = zone:getID()
    local list   = circles[zoneId] or {}
    local circle

    for _, c in ipairs(list) do
        if c.count < CHAT_MAX_MEMBERS and horizontalDistance(c.center, spot) <= CHAT_JOIN_YALMS then
            circle = c
            break
        end
    end

    if circle == nil then
        local center = zone:getRandomNavmeshPoint(spot, SOCIAL_SPOT_SCATTER) or spot
        circle = { center = { x = center.x, y = center.y, z = center.z }, members = {}, count = 0 }
    end

    for _ = 1, 4 do
        local angle = freeAngle(circle)
        local slot  =
        {
            x = circle.center.x + math.cos(angle) * CHAT_RING_RADIUS,
            y = circle.center.y,
            z = circle.center.z + math.sin(angle) * CHAT_RING_RADIUS,
        }

        if zone:isNavigablePoint(slot) then
            if circle.count == 0 then
                table.insert(list, circle)
                circles[zoneId] = list
            end

            circle.members[charId] = angle
            circle.count = circle.count + 1

            return circle, slot
        end
    end

    return nil
end

-----------------------------------
-- State
-----------------------------------

local function getState(charId, now)
    local state = states[charId]

    if state == nil then
        state = { lastPositionSaveTime = now, anchor = GetBotAnchor(charId) }
        states[charId] = state
    end

    return state
end

local function clearMovement(state)
    state.travel       = nil
    state.walk         = nil
    state.walking      = false
    state.walkOrderAt  = nil
    state.idleUntil    = nil
    state.chat         = nil
    state.loiterRadius = nil
end

local function setAnchor(charId, state, pos)
    state.anchor = { x = pos.x, y = pos.y, z = pos.z }
    SetBotAnchor(charId, pos.x, pos.y, pos.z)
end

-- Tells the engine whether this bot needs its zone awake. Levelling bots (and
-- anything a trip or errand needs: travelling, walking, fighting, dying, no
-- goal yet) are Active and hold the zone awake, even with no players online.
-- A bot just hanging around - a settled 'home', 'stay' or GM 'zone' goal, e.g.
-- loitering in a city - is Resting: the zone may sleep until its goal runs out,
-- then wakes so it can pick a new one. Reported on change, and every
-- ACTIVITY_REPORT_SEC so a lost engine-side record heals itself.
local function reportActivity(bot, charId, state, now, zoneId)
    local goal     = state.goal
    local activity = ACTIVITY_ACTIVE
    local wakeAt   = 0

    local restingGoal = goal and (goal.kind == 'home' or goal.kind == 'stay' or goal.kind == 'zone')
    if
        restingGoal and
        goal.settled and
        goal.zoneId == zoneId and
        not state.travel and
        not state.walk and
        not state.inCombat and
        not bot:isDead()
    then
        activity = ACTIVITY_RESTING
        wakeAt   = goal.untilTime or (now + ACTIVITY_RESTING_FALLBACK)
    end

    if
        state.reportedActivity ~= activity or
        state.reportedWakeAt ~= wakeAt or
        now >= (state.nextActivityReportAt or 0)
    then
        SetBotActivity(charId, activity, wakeAt)
        state.reportedActivity     = activity
        state.reportedWakeAt       = wakeAt
        state.nextActivityReportAt = now + ACTIVITY_REPORT_SEC
    end
end

-----------------------------------
-- Goals
-----------------------------------

local function dwellTime()
    return math.random(GOAL_DWELL_MIN_SEC, GOAL_DWELL_MAX_SEC)
end

local function setGoal(charId, state, kind, zoneId)
    leaveCircles(charId)
    clearMovement(state)
    state.goal = { kind = kind, zoneId = zoneId, settled = false }
    diag(charId, 'new goal: %s in zone %d', kind, zoneId)

    -- Activity log: trips somewhere else ("set off for Valkurm Dunes to train").
    local bot = GetPlayerByID(charId)
    if bot then
        xi.worldbots.log.goal(bot, kind, zoneId)
    end
end

-- Picks where to level: usually stays if the current zone suits, otherwise a
-- weighted pick among suitable zones, favouring more prey, fewer hops and -
-- far more so at low levels - fewer aggressive mobs that outclass the bot.
-- Levelling zones from here, scored for the path of least resistance:
--   quality - suitable prey spawns weighted by the EXP they give (Easy Prey a
--             third of an Even Match - so a bot outgrows its starter zones),
--             capped at ZONE_QUALITY_CAP (past that, more mobs don't make
--             training faster), times safety squared (a zone crawling with
--             aggressive mobs that outclass the bot is worth little)
--   utility - quality, discounted for every zone hop and for crowding by
--             other bots
-- Gear readiness (GetBotGearReadiness - is its weapon and armour up to date
-- for its level?) makes a bot bolder: trips matter less and outclassing mobs
-- count for less. A party is bolder still, by its members' average readiness,
-- and looks further afield - safety in numbers.
-- Returns { [zoneId] = { quality, utility, hops, safe } }, plus the list
-- sorted best utility first.
-- The six starter zones outside the nation cities. From this level (the
-- group's hunt level) they're no longer considered for levelling - there's
-- better EXP out past them - though a bot can still pass through.
local STARTER_ZONE_LEVEL_CAP = 12
local starterZones = nil

local function isStarterZone(zoneId)
    if starterZones == nil then
        starterZones = {}
        for _, name in ipairs({ 'WEST_RONFAURE', 'EAST_RONFAURE', 'NORTH_GUSTABERG', 'SOUTH_GUSTABERG', 'WEST_SARUTABARUTA', 'EAST_SARUTABARUTA' }) do
            if xi.zone[name] then
                starterZones[xi.zone[name]] = true
            end
        end
    end

    return starterZones[zoneId] == true
end

local function levelingOptions(bot, zoneId, maxHops)
    local now   = GetSystemTime()
    local level = xi.worldbots.party.huntLevel(bot, bot:getID(), now)
    local size  = xi.worldbots.party.huntSize(bot)
    local tier  = levelTier(level)
    local ready = xi.worldbots.party.readiness(bot, bot:getID(), now)
    local decay, dangerWeight
    if size > 1 then
        maxHops      = maxHops or math.max(tier.maxHops, PARTY_MIN_HOPS + math.floor(2 * ready + 0.5))
        decay        = PARTY_HOP_DECAY + PARTY_HOP_READY * ready
        dangerWeight = tier.dangerWeight * (1 - READY_DANGER_PARTY * ready)
    else
        maxHops      = maxHops or tier.maxHops
        decay        = ZONE_HOP_DECAY + ZONE_HOP_READY * ready
        dangerWeight = tier.dangerWeight * (1 - READY_DANGER_SOLO * ready)
    end

    local crowd = {}
    for _, z in ipairs(GetBotAwakeZones()) do
        crowd[z.zoneId] = z.bots
    end

    local mem          = xi.worldbots.memory
    local byZone, list = {}, {}
    for _, z in ipairs(GetBotLevelingZones(level, zoneId, maxHops, size)) do
        -- Experience: skip zones (or trips) that keep killing it.
        local avoided =
            mem.avoid(bot, mem.ZONE, z.zoneId, now) or
            (z.zoneId ~= zoneId and mem.avoid(bot, mem.ROUTE, z.zoneId, now))

        -- Outgrown: starter zones are off the list from STARTER_ZONE_LEVEL_CAP.
        local outgrown = level >= STARTER_ZONE_LEVEL_CAP and isStarterZone(z.zoneId)

        if z.suitable >= GOAL_MIN_SUITABLE and not avoided and not outgrown then
            local safety  = z.suitable / (z.suitable + dangerWeight * (z.dangerous or 0))
            local quality = math.min(z.value or z.suitable, ZONE_QUALITY_CAP) * safety * safety
            local bots    = crowd[z.zoneId] or 0
            if z.zoneId == zoneId then
                bots = math.max(0, bots - 1) -- not counting itself
            end

            local utility = quality * decay ^ z.hops / (1 + math.max(0, bots - ZONE_CROWD_BOTS) / ZONE_CROWD_BOTS)

            -- ...and lean towards what has worked, away from what has hurt.
            utility = utility * mem.trust(bot, mem.ZONE, z.zoneId, now)
            if z.zoneId ~= zoneId then
                utility = utility * mem.trust(bot, mem.ROUTE, z.zoneId, now)
            end
            local option  = { zoneId = z.zoneId, quality = quality, utility = utility, hops = z.hops, safe = safety >= ZONE_SAFE_ENOUGH }
            byZone[z.zoneId] = option
            table.insert(list, option)
        end
    end

    table.sort(list, function(a, b)
        return a.utility > b.utility
    end)

    return byZone, list
end

-- Good enough to train in without looking further.
local function goodEnough(option)
    return option ~= nil and option.safe and option.quality >= ZONE_GOOD_ENOUGH
end

-- Picks where to level: stay if this zone is good enough (no needless trips);
-- otherwise the best zone by utility, with a little jitter so bots of the same
-- level don't all pick the same one.
local function pickLevelingZone(bot, zoneId)
    local byZone, list = levelingOptions(bot, zoneId)
    if #list == 0 then
        -- Nothing close: look further afield (still the best by utility).
        byZone, list = levelingOptions(bot, zoneId, GOAL_MAX_HOPS)
    end

    -- Solo: stay if here is good enough. A party only stays if nowhere it
    -- can reach is clearly better - it came together to push on.
    local here = byZone[zoneId]
    if bot:getPartySize() > 1 then
        if
            here and
            here.safe and
            list[1] and
            here.utility >= list[1].utility * PARTY_STAY_SHARE
        then
            return zoneId
        end
    elseif goodEnough(here) then
        return zoneId
    end

    local best, bestScore = nil, 0
    for _, option in ipairs(list) do
        local score = option.utility * math.randomFloat(1 - ZONE_JITTER, 1 + ZONE_JITTER)
        if score > bestScore then
            best, bestScore = option, score
        end
    end

    return best and best.zoneId or nil
end

-- Travelling to a levelling zone and just crossed into another: if this one
-- is good enough - or nearly as good as where it was heading, once the
-- remaining trip is counted - train here instead.
local function reconsiderOnArrival(bot, charId, state, zoneId)
    local goal = state.goal
    if
        goal == nil or
        goal.kind ~= 'level' or
        goal.zoneId == zoneId or
        bot:getPartySize() > 1
    then
        return
    end

    local byZone = levelingOptions(bot, zoneId)
    local here   = byZone[zoneId]
    local there  = byZone[goal.zoneId]
    if here == nil then
        return
    end

    local worthStopping =
        goodEnough(here) or
        (there ~= nil and here.utility >= there.utility * ZONE_ALONG_THE_WAY) or
        (there == nil and here.safe)

    if worthStopping then
        xi.worldbots.log.changedPlan(bot, GetBotZoneName(zoneId), GetBotZoneName(goal.zoneId))
        goal.zoneId = zoneId
        goal.spot   = nil
        clearMovement(state)
    end
end

local function pickGoal(bot, charId, state, zoneId)
    -- Time for a job change (career unlocked, subjob to level or swap)? Head
    -- home to the Mog House first (worldbots_jobs.lua).
    if GetSystemTime() >= (state.jobsRetryAt or 0) then
        local want = xi.worldbots.jobs.plan(bot, charId, state)
        if want then
            local home = GetBotHomeZone(bot:getNation(), zoneId)
            if home ~= 0 then
                -- A job change means leaving (or, as leader, ending) the party.
                local record = xi.worldbots.party.get(bot, charId, GetSystemTime())
                if record and record.leaderId == charId then
                    xi.worldbots.party.disband(record, GetSystemTime())
                elseif record then
                    LeaveBotParty(charId)
                end

                xi.worldbots.party.stopSeeking(charId)
                setGoal(charId, state, 'jobs', home)
                state.goal.jobs = want
                return true
            end
        end
    end

    local inParty = bot:getPartySize() > 1

    -- Gil to spend and a few levels since the last shopping trip: go shopping
    -- in its home city (worldbots_shop.lua).
    local now = GetSystemTime()
    if not inParty and xi.worldbots.shop.wantsTrip(bot, state, now) then
        local home = GetBotHomeZone(bot:getNation(), zoneId)
        if home ~= 0 then
            state.nextShopTripAt = now + 30 * 60 -- don't re-plan it while on the way
            setGoal(charId, state, 'shop', home)
            return true
        end
    end

    -- Time to visit the Auction House: collect sales, relist, maybe buy an
    -- upgrade (worldbots_ah.lua).
    if not inParty and xi.worldbots.ah.wantsTrip(bot, charId, state, now) then
        local target = xi.worldbots.ah.tripZone(bot, zoneId, hasAuctionCounter)
        if target and (target == zoneId or GetBotRouteNextLine(zoneId, target) ~= nil) then
            setGoal(charId, state, 'ah', target)
            return true
        end
    end

    -- An NM nearby drops an upgrade it can get: camp it (worldbots_nm.lua).
    if xi.worldbots.nm.maybeCamp(bot, charId, state, now) then
        return true
    end

    -- City visits are for bots with a few levels behind them - a fresh
    -- character just levels.
    if not inParty and math.random() < levelTier(bot:getMainLvl()).homeChance then
        local home = GetBotHomeZone(bot:getNation(), zoneId)
        if home ~= 0 then
            setGoal(charId, state, 'home', home)
            return true
        end
    end

    local levelZone = pickLevelingZone(bot, zoneId)
    if levelZone then
        setGoal(charId, state, 'level', levelZone)

        -- A party leader's pick is the whole party's destination.
        if inParty then
            xi.worldbots.party.setDestination(bot, charId, levelZone, now)
        end

        -- Keep levelling solo, but look for a party meanwhile (worldbots_party.lua).
        if not inParty then
            xi.worldbots.party.maybeSeek(bot, charId, GetSystemTime())
        end

        return true
    end

    return false
end

-- Where to settle in the goal zone: a suitable mob spawn point for levelling,
-- or any walkable point otherwise. nil = just settle where it stands.
local function pickSettleSpot(bot, state)
    if state.goal.kind == 'level' then
        -- Remember it, so after a death or a sell trip it returns to the same place.
        -- A good camp near where it is now, rather than across the zone - and
        -- not one that has gone badly before.
        local now    = GetSystemTime()
        local zoneId = bot:getZoneID()
        state.goal.spot = state.goal.spot or xi.worldbots.memory.safeCamp(bot, zoneId, now, function(avoidPos)
            return GetBotHuntSpot(zoneId, xi.worldbots.party.huntLevel(bot, bot:getID(), now), xi.worldbots.party.huntSize(bot),
                { x = bot:getXPos(), y = bot:getYPos(), z = bot:getZPos() }, avoidPos)
        end)

        -- A party leader's camp spot is where the party gathers.
        xi.worldbots.party.setCampSpot(bot, bot:getID(), state.goal.spot, now)
        return state.goal.spot
    end

    if state.goal.kind == 'nm' then
        return xi.worldbots.nm.campSpot(state)
    end

    if state.goal.kind == 'home' then
        local zone = bot:getZone()
        return zone and zone:getRandomNavmeshPoint() or nil
    end

    return nil
end

-----------------------------------
-- Walking (shared by zone-line travel and in-zone relocation). Long walks are
-- chunked by the pathfinder and can pause briefly between chunks, so stopping
-- short just re-issues the walk; only repeated stops WITHOUT getting any closer
-- count as stalls. Returns 'arrived', 'stuck', or nil (still going).
-----------------------------------

local function walkStep(charId, state, plan, now, currentPos, moving, reach)
    if moving then
        state.walking     = true
        state.walkOrderAt = nil
        return nil
    end

    local dist = distance(currentPos, plan.target)
    if dist <= reach then
        return 'arrived'
    end

    state.walking = false

    if state.walkOrderAt and now < state.walkOrderAt + WALK_START_GRACE_SEC then
        return nil
    end

    if dist < plan.bestDist - 1 then
        plan.bestDist = dist
        plan.attempts = 0
    else
        plan.attempts = plan.attempts + 1
    end

    if plan.attempts > WALK_MAX_STALLS then
        return 'stuck'
    end

    WalkBotTo(charId, plan.target.x, plan.target.y, plan.target.z)
    state.walkOrderAt = now

    return nil
end

local function newPlan(target)
    return { target = { x = target.x, y = target.y, z = target.z }, attempts = 0, bestDist = math.huge }
end

-- Returns true if the bot zoned out (its entity is gone - don't touch it).
local function travelStep(charId, state, now, currentPos, moving)
    local travel = state.travel
    local result = walkStep(charId, state, travel, now, currentPos, moving, ZONE_LINE_REACH_YALMS)

    if result == 'arrived' then
        state.travelFails = 0

        -- Normally the engine crosses as soon as the bot enters the line's area;
        -- this is the fallback for a path that ends just short of it.
        diag(charId, 'crossing zone line %d -> zone %d', travel.lineId, travel.zoneId)
        if ZoneBotThroughLine(charId, travel.lineId) then
            return true
        end

        result = 'stuck'
    end

    if result == 'stuck' then
        diag(charId, 'could not reach zone line %d - dropping goal', travel.lineId)
        state.goal            = nil
        state.nextGoalCheckAt = now + GOAL_RETRY_SEC
        clearMovement(state)

        -- Failing over and over from the same place means it's wedged somewhere
        -- (on scenery, in a corner the navmesh can't leave): warp home, as a
        -- stuck player would.
        state.travelFails = (state.travelFails or 0) + 1
        if state.travelFails >= STUCK_WARP_AFTER then
            state.travelFails = 0
            local home = GetBotHomePoint(charId)
            if home then
                diag(charId, 'stuck - warping to home point')
                xi.worldbots.teleportBot(charId, home.x, home.y, home.z, 0, home.zoneId)
                return true
            end
        end
    end

    return false
end

-- An errand (selling, shopping) is done: back to the goal it interrupted, or
-- a fresh one.
local function resumeAfterErrand(charId, state)
    local resume = state.resumeGoal
    state.resumeGoal = nil
    if resume then
        setGoal(charId, state, resume.kind, resume.zoneId)
        state.goal.spot      = resume.spot
        state.goal.untilTime = resume.untilTime
    else
        state.goal = nil
    end
end

local function relocateStep(bot, charId, state, now, currentPos, moving)
    local walk   = state.walk
    -- Chat circles and shop counters need standing close; anywhere else, near enough.
    local reach  = SPOT_REACH_YALMS
    if walk.purpose == 'chat' then
        reach = 1
    elseif walk.purpose == 'vendor' or walk.purpose == 'shop' then
        reach = 1.5
    end
    local result = walkStep(charId, state, walk, now, currentPos, moving, reach)

    if result == 'arrived' or result == 'stuck' then
        state.walk = nil

        -- Errands: set the home point / sell loot, then carry on with the goal.
        if walk.purpose == 'homepoint' then
            if distance(currentPos, walk.target) <= HOMEPOINT_REACH_YALMS then
                bot:setHomePoint()
                local index = xi.homepoint.indexNear(bot:getZoneID(), walk.target)
                if index then
                    xi.homepoint.unlock(bot, index)
                end

                xi.worldbots.log.homePoint(bot)
                diag(charId, 'home point set')
            end

            return
        end

        if walk.purpose == 'mog' then
            StowBotKeepers(charId, 0, true) -- inside the Mog House: tidy kept loot into the Safe
            local want = state.goal and state.goal.jobs
            if want and xi.worldbots.jobs.apply(charId, want) then
                diag(charId, 'changed jobs to %d/%d', want.main, want.sub)

                -- New job: new spells, new stand-off range, new gear sets.
                xi.worldbots.magic.refresh(bot, charId, state, now, true)
                xi.worldbots.gear.plan(bot, charId, state)
                xi.worldbots.gear.base(bot, charId, state)
            else
                diag(charId, 'job change failed')
                state.jobsRetryAt = now + JOBS_RETRY_SEC
            end

            state.goal = nil -- pick a new (levelling) goal next
            return
        end

        -- At the Auction Counter (worldbots_ah.lua).
        if walk.purpose == 'ah' then
            local result = xi.worldbots.ah.visit(bot, charId, state, now)
            if result then
                diag(charId, 'AH: %d sold, %d back, %d listed, bought %s', result.sold, result.returned, result.listed, tostring(result.bought))
            end

            state.goal = nil
            return
        end

        -- At the gate guard or crystal: pay for the warp and go
        -- (worldbots_warp.lua). True = the bot left the zone.
        if walk.purpose == 'warp' then
            return xi.worldbots.warp.take(bot, charId, state, now, walk.warp)
        end

        -- At the Mog House door at the end of a play session: in it goes, and
        -- the bot logs off (worldbots_session.lua). The entity is gone now.
        if walk.purpose == 'logoff' then
            StowBotKeepers(charId, 0, true) -- inside: Safe and Storage open
            xi.worldbots.session.logOff(bot, charId, 'in their Mog House in ' .. GetBotZoneName(bot:getZoneID()))
            return true
        end

        if walk.purpose == 'vendor' then
            local sale = SellBotItems(charId)
            diag(charId, 'sold %d stacks for %d gil', sale.sold, sale.gil)
            xi.worldbots.ah.creditVendorSale(bot, charId, sale.gil) -- loot money for the AH purse

            -- In town with gil: do the shopping before heading back (worldbots_shop.lua).
            if xi.worldbots.shop.begin(bot, charId, state, now, bot:getZoneID()) then
                return
            end

            resumeAfterErrand(charId, state)
            return
        end

        -- Shopping trip, first stop: the Auction Counter. Then the vendors.
        if walk.purpose == 'shopah' then
            local scrolls = xi.worldbots.ah.buyScrolls(bot, charId, state)
            local bought  = xi.worldbots.ah.buyUpgrades(bot, charId, state)
            diag(charId, 'AH: bought %d scroll(s) and %d upgrade(s) before the vendors', scrolls, bought)

            state.shopAHDone = nil
            if not xi.worldbots.shop.begin(bot, charId, state, now, bot:getZoneID()) then
                xi.worldbots.shop.finish(bot, charId, state, now)
                resumeAfterErrand(charId, state)
            end

            return
        end

        if walk.purpose == 'shop' then
            xi.worldbots.shop.buyHere(bot, charId, state, now)
            if not xi.worldbots.shop.next(bot, charId, state, now) then
                xi.worldbots.shop.finish(bot, charId, state, now)
                resumeAfterErrand(charId, state)
            end

            return
        end

        -- Settle wherever it got to - a stuck walk usually ends close enough.
        diag(charId, 'settled at (%.1f, %.1f, %.1f)', currentPos.x, currentPos.y, currentPos.z)
        setAnchor(charId, state, currentPos)

        if walk.purpose == 'chat' then
            bot:lookAt(walk.circle.center)
            state.chat = { circle = walk.circle, untilTime = now + math.random(CHAT_MIN_SEC, CHAT_MAX_SEC) }
            xi.worldbots.social.onChatStart(bot, charId, state, now)
        elseif walk.purpose == 'spot' then
            state.loiterRadius   = SOCIAL_LOITER_RADIUS
            state.nextSpotMoveAt = now + math.random(SOCIAL_MOVE_MIN_SEC, SOCIAL_MOVE_MAX_SEC)
        end

        if state.goal and not state.goal.settled then
            state.goal.settled   = true
            state.goal.untilTime = state.goal.untilTime or now + dwellTime()
        end
    end
end

-- Heads for a social spot (different from the current one): either to stand
-- in a chat circle there, or just to hang around it.
-- The zone's home point crystals ('hp' social spots - cities only).
local function crystalsOf(zoneId)
    local crystals = {}
    for _, spot in ipairs(getSocialSpots(zoneId)) do
        if spot.kind == 'hp' then
            table.insert(crystals, spot)
        end
    end

    return crystals
end

-- Does this zone have a Mog House entrance (a 'mog' social spot)?
local function hasMogHouse(zoneId)
    for _, spot in ipairs(getSocialSpots(zoneId)) do
        if spot.kind == 'mog' then
            return true
        end
    end

    return false
end

local function goToSocialSpot(bot, charId, state)
    local zone  = bot:getZone()
    local spots = zone and getSocialSpots(zone:getID()) or {}
    if #spots == 0 then
        return false
    end

    local index = pickSocialSpot(spots, state.spotIndex)
    local spot  = spots[index]
    state.spotIndex    = index
    state.loiterRadius = nil

    leaveCircles(charId)

    if math.random() < CHAT_CHANCE then
        local circle, slot = joinCircle(charId, zone, spot)
        if circle then
            diag(charId, 'joining a chat circle at the %s (%d there)', spot.kind, circle.count)
            state.walk         = newPlan(slot)
            state.walk.purpose = 'chat'
            state.walk.circle  = circle
            return true
        end
    end

    local target = zone:getRandomNavmeshPoint(spot, SOCIAL_SPOT_SCATTER) or spot
    diag(charId, 'heading for the %s', spot.kind)
    state.walk         = newPlan(target)
    state.walk.purpose = 'spot'

    return true
end

-----------------------------------
-- Loiter: walk to a random walkable point near the anchor, bounded to it (not
-- "wherever it currently stands") so wandering can't drift over time, and
-- clear of zone lines. Arrival-driven: as soon as the bot stops, it pauses
-- briefly and picks the next point.
-----------------------------------

local function pickLoiterPoint(bot, state, currentPos)
    local zone = bot:getZone()
    if zone == nil then
        return nil
    end

    local zoneId = zone:getID()

    local radius = state.loiterRadius or LOITER_RADIUS_YALMS

    for _ = 1, LOITER_PICK_ATTEMPTS do
        local pos = zone:getRandomNavmeshPoint(state.anchor, radius)
        if
            pos and
            distance(pos, state.anchor) <= radius and
            distance(pos, currentPos) >= LOITER_MIN_STEP_YALMS and
            not nearZoneLine(pos, zoneId)
        then
            return pos
        end
    end

    return nil
end

local function loiterStep(bot, charId, state, now, currentPos, moving)
    if not state.anchor then
        return
    end

    if moving then
        state.walking     = true
        state.walkOrderAt = nil
        return
    end

    if state.walking then
        state.walking   = false
        state.idleUntil = now + math.random(LOITER_PAUSE_MIN_SEC, LOITER_PAUSE_MAX_SEC)
        return
    end

    if state.walkOrderAt and now < state.walkOrderAt + WALK_START_GRACE_SEC then
        return
    end

    if state.idleUntil and now < state.idleUntil then
        return
    end

    local target
    if distance(currentPos, state.anchor) > (state.loiterRadius or LOITER_RADIUS_YALMS) then
        -- Drifted outside the wander area - head back. The anchor can be right
        -- next to a zone line (e.g. an arrival point); walking onto it would
        -- cross, so aim for a safe loiter point around it instead.
        target = state.anchor
        if nearZoneLine(state.anchor, bot:getZoneID()) then
            target = pickLoiterPoint(bot, state, currentPos) or state.anchor
        end
    else
        target = pickLoiterPoint(bot, state, currentPos)
        if target == nil then
            return
        end
    end

    WalkBotTo(charId, target.x, target.y, target.z)
    state.walkOrderAt = now
end

local function nearestOf(points, from)
    local best, bestDist

    for _, p in ipairs(points) do
        local d = horizontalDistance(p, from)
        if bestDist == nil or d < bestDist then
            best, bestDist = p, d
        end
    end

    return best
end

-- In a city (it has an Auction Counter or Mog House), the Home Point crystal
-- nearest `toward` - the zone line the bot is about to leave by.
local function nearestCityCrystal(zoneId, toward)
    local crystals = {}
    local isCity   = false

    for _, spot in ipairs(getSocialSpots(zoneId)) do
        if spot.kind == 'hp' then
            table.insert(crystals, spot)
        elseif spot.kind == 'ah' or spot.kind == 'mog' then
            isCity = true
        end
    end

    return isCity and nearestOf(crystals, toward) or nil
end

local function hopsBetween(fromZone, toZone)
    if fromZone == toZone then
        return 0
    end

    local hop = GetBotRouteNextLine(fromZone, toZone)
    return hop and hop.hops or math.huge
end

-- Would a home point at `crystal` (in zoneId) beat the bot's current one for
-- levelling in levelZone? Fewer zone hops wins; in the same city, a crystal
-- meaningfully closer to the exit (i.e. a different one) wins.
local function isMoreConvenientHome(charId, zoneId, crystal, levelZone)
    local home = GetBotHomePoint(charId)
    if home == nil then
        return true
    end

    local hopsHere = hopsBetween(zoneId, levelZone)
    local hopsHome = hopsBetween(home.zoneId, levelZone)

    if hopsHere ~= hopsHome then
        return hopsHere < hopsHome
    end

    return home.zoneId == zoneId and horizontalDistance(home, crystal) > 10
end

-----------------------------------
-- Combat: fight back, rest, hunt. Returns true if it used the bot's tick.
-----------------------------------

local function combatStep(bot, charId, state, now, moving)
    -- Always fight back - even mid-travel or mid-chat.
    if now >= (state.nextAttackerCheckAt or 0) then
        state.nextAttackerCheckAt = now + ATTACKER_CHECK_SEC

        local attacker = FindBotAttacker(charId)
        if attacker then
            if state.healing then
                SetBotHealing(charId, false)
                state.healing = false
            end

            leaveCircles(charId)
            state.chat = nil
            EngageBotTarget(charId, attacker.mobId)
            return true
        end
    end

    if state.healing then
        if
            bot:getHPP() >= REST_UNTIL_HPP and
            xi.worldbots.magic.restedMP(bot, state)
        then
            SetBotHealing(charId, false)
            state.healing = false
        else
            -- (Re)start /heal once out of combat - e.g. a caster that just
            -- stepped out of a party fight (disengaging isn't instant).
            if not bot:isEngaged() and not bot:hasStatusEffect(xi.effect.HEALING) then
                SetBotHealing(charId, true)
            end

            return true
        end
    end

    local goal    = state.goal
    local hunting = goal and goal.kind == 'level' and goal.settled and goal.zoneId == bot:getZoneID() and
                    not state.walk and not state.travel
    if not hunting then
        return false
    end

    -- Between fights: cure up and put buffs on before resting or pulling.
    if not moving and now >= (state.nextIdleCastAt or 0) then
        state.nextIdleCastAt = now + ACTION_CHECK_SEC
        if IsBotCasting(charId) then
            return true
        end

        xi.worldbots.gear.base(bot, charId, state)
        if
            xi.worldbots.magic.idle(bot, charId, state, now) or
            xi.worldbots.roles.act(bot, charId, state, now, false)
        then
            return true
        end
    end

    if
        bot:getHPP() < (xi.worldbots.party.restBelowHpp(bot, charId, now) or REST_BELOW_HPP) or
        xi.worldbots.magic.wantsRest(bot, state)
    then
        if not moving then
            diag(charId, 'resting')
            SetBotHealing(charId, true)
            state.healing = true
        end

        return true
    end

    -- A party leader only pulls once everyone's here and rested.
    if now >= (state.nextTargetCheckAt or 0) then
        state.nextTargetCheckAt = now + TARGET_CHECK_SEC

        -- Judged at the party's EXP level (its highest member), best EXP/hour first.
        local huntSize  = xi.worldbots.party.huntSize(bot)
        local huntLevel = xi.worldbots.party.huntLevel(bot, charId, now)
        local target    = FindBotTarget(charId, HUNT_RADIUS, huntSize, huntLevel)

        -- A party with nothing in its band around: rather than stand about
        -- waiting to be aggroed, take what a solo bot of its level would.
        if target == nil and huntSize > 1 then
            target = FindBotTarget(charId, HUNT_RADIUS, 1, huntLevel)
        end

        -- Levelling at a camp: stay there. Prey further out is left alone (the
        -- bot drifts back to camp instead), so it doesn't chase mob after mob
        -- across the zone into whatever lives beyond. Attackers are always
        -- fought back.
        local camp = state.goal and state.goal.kind == 'level' and state.goal.settled and state.goal.spot
        if target and camp and not target.attacking and distance(target, camp) > CAMP_LEASH_YALMS then
            target = nil
        end

        if target then
            state.noPreySince = nil
            state.campMoves   = 0

            -- A party leader only pulls once everyone's here and rested - but
            -- it still looks, so an empty camp gets noticed (below) and left.
            if not xi.worldbots.party.readyToPull(bot, charId, now) then
                state.nextTargetCheckAt = now -- pull as soon as they're ready
                return true
            end

            -- Away from camp: the leader pulls it back to the party.
            if xi.worldbots.party.startPull(bot, charId, state, target, camp, now) then
                state.idleUntil = now + TARGET_CHECK_SEC
                return true
            end

            if target.distance <= ENGAGE_RANGE then
                -- A beat to "notice" it first, like a player (attackers are
                -- fought back at once, above). 1-3 ticks = 0.4-1.2s.
                local pending = state.pendingEngage
                if pending == nil or pending.mobId ~= target.mobId then
                    state.pendingEngage = { mobId = target.mobId, atTick = (state.ticks or 0) + math.random(1, 3) }
                    state.nextTargetCheckAt = now -- look again next tick
                elseif (state.ticks or 0) >= pending.atTick then
                    state.pendingEngage = nil
                    EngageBotTarget(charId, target.mobId)
                else
                    state.nextTargetCheckAt = now
                end
            else
                WalkBotTo(charId, target.x, target.y, target.z)
                state.walkOrderAt = now
            end

            state.idleUntil = now + TARGET_CHECK_SEC
            return true
        end

        -- A real player has set up right here: give them room.
        if camp and now >= (state.crowdCheckAt or 0) then
            state.crowdCheckAt = now + 30
            if CountRealPlayersNear(bot:getZoneID(), camp.x, camp.y, camp.z, CAMP_PLAYER_YALMS) > 0 then
                state.noPreySince = now - CAMP_IDLE_SEC -- move on now, via the code below
            end
        end

        -- No prey at this camp (or it settled without one - no camp found on
        -- arrival): don't stand about - after a while move to a camp near
        -- prey, and after a few empty ones rethink the zone. A party leader
        -- takes the party with it (party.holdForParty keeps them together).
        local levelling = state.goal and state.goal.kind == 'level' and state.goal.settled
        if camp or levelling then
            state.noPreySince = state.noPreySince or now
            if now >= state.noPreySince + CAMP_IDLE_SEC then
                state.noPreySince = nil
                state.campMoves   = (state.campMoves or 0) + 1

                local zoneId   = bot:getZoneID()
                local here     = { x = bot:getXPos(), y = bot:getYPos(), z = bot:getZPos() }
                local nextCamp = state.campMoves < CAMP_MAX_MOVES and xi.worldbots.memory.safeCamp(bot, zoneId, now, function(avoidPos)
                    return GetBotHuntSpot(zoneId, xi.worldbots.party.huntLevel(bot, charId, now), xi.worldbots.party.huntSize(bot),
                        here, avoidPos or camp or here)
                end)

                if nextCamp then
                    xi.worldbots.log.movedCamp(bot, GetBotZoneName(bot:getZoneID()))
                    state.goal.spot    = nextCamp
                    state.goal.settled = false
                    xi.worldbots.party.setCampSpot(bot, charId, nextCamp, now)
                else
                    state.campMoves = 0
                    state.goal      = nil -- this zone's run dry: pick again
                end

                return true
            end
        end
    end

    return false
end

-- In a fight, at most one action per check, in this order: an urgent cure or
-- shadows, a weapon skill at 1000 TP, the job's spells, then a job ability its
-- policy says fits right now.
local function combatActions(bot, charId, state, now)
    if now < (state.nextActionAt or 0) then
        return
    end

    state.nextActionAt = now + ACTION_CHECK_SEC

    -- Remember who it's fighting (for "was defeated by ..." in the log).
    local foe = bot:getTarget()
    if foe then
        state.lastFoe = xi.worldbots.log.humanName(foe:getName())
    end

    -- Mid-cast: nothing else can happen until the spell finishes.
    if IsBotCasting(charId) then
        return
    end

    -- Back into the engaged set after a weapon skill or spell (worldbots_gear.lua).
    xi.worldbots.gear.base(bot, charId, state)

    -- An urgent cure, or shadows gone, beats everything (worldbots_magic.lua).
    if xi.worldbots.magic.urgent(bot, charId, state, now) then
        diag(charId, 'urgent spell')
        return
    end

    -- Pure casters in a party never melee: out of MP, step back and rest.
    if xi.worldbots.magic.partyRest(bot, charId, state, now) then
        diag(charId, 'out of MP in a party - resting')
        state.healing = true -- /heal starts once disengaged (combatStep)
        return
    end

    -- The bot's party role: tank holds hate, healer triages, support buffs,
    -- damage holds back while it has hate (worldbots_roles.lua).
    if xi.worldbots.roles.act(bot, charId, state, now, true) then
        diag(charId, 'party role action')
        return
    end

    -- Not every action the instant it's possible: now and then a beat's
    -- hesitation before a weapon skill (never once TP is near full).
    local hesitate = math.randomFloat(0, 1) < HESITATE_CHANCE

    if bot:getTP() >= 1000 and not (hesitate and bot:getTP() < 2000) then
        -- In a party: close an open skillchain, open one with a ready partner,
        -- or hold TP briefly for one (worldbots_skillchain.lua).
        local choice = xi.worldbots.skillchain.decide(bot, charId, state, now)
        if choice ~= 'hold' then
            xi.worldbots.gear.forWeaponSkill(charId, state)
            local ws = UseBotWeaponSkill(charId, choice or 0)
            if ws ~= 0 then
                diag(charId, 'weapon skill %d', ws)
                return
            end
        end
    end

    -- The job's spell rotation: cures, songs, enfeebles, nukes, drains, buffs.
    if not hesitate and xi.worldbots.magic.combat(bot, charId, state, now) then
        diag(charId, 'spell')
        return
    end

    local engagedFor = now - (state.engagedAt or now)
    local hpp        = bot:getHPP()

    for _, ability in ipairs(GetBotAbilities(charId)) do
        local when = ability.ready and abilityPolicy()[ability.id]
        if
            when and
            ((when == 'engage' and engagedFor >= ENGAGE_SETTLE_SEC) or
            (type(when) == 'table' and when.hpBelow and hpp < when.hpBelow))
        then
            if UseBotAbility(charId, ability.id) then
                diag(charId, 'job ability %d', ability.id)
                return
            end
        end
    end
end

-- Lie dead a while, then return to the home point. The goal survives the trip
-- (see the zone-change handling in onZoneTick), so it walks back afterwards.
local function deathStep(charId, state, now)
    if state.deadSince == nil then
        state.deadSince = now
        state.healing   = false
        leaveCircles(charId)
        clearMovement(state)
        diag(charId, 'died')

        local bot = GetPlayerByID(charId)
        if bot then
            -- Remember what went wrong, and give up on what keeps killing it
            -- (worldbots_memory.lua).
            xi.worldbots.memory.recordDeath(bot, charId, state, now)
            xi.worldbots.log.died(bot, state.lastFoe)
            xi.worldbots.social.onDied(state)
        end

        return
    end

    -- Raised: accept after a moment, like clicking Accept on the menu.
    local bot = GetPlayerByID(charId)
    if bot and bot:hasRaiseTractorMenu() then
        state.raiseSeenAt = state.raiseSeenAt or now
        if now >= state.raiseSeenAt + RAISE_ACCEPT_SEC and AcceptBotRaise(charId) then
            diag(charId, 'accepted a raise')
            state.deadSince, state.raiseSeenAt = nil, nil
            xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'death', 'raised',
                string.format('%s was raised', bot:getName()), { zone_id = bot:getZoneID() })
        end

        return
    end

    -- Someone in the party can raise: wait for it (party etiquette) a while
    -- before giving up and returning to the home point.
    local wait = DEATH_WAIT_SEC
    if
        bot and
        bot:getPartySize() > 1 and
        xi.worldbots.roles.partyCanRaise(charId)
    then
        wait = RAISE_WAIT_SEC
    end

    if now >= state.deadSince + wait then
        state.deadSince, state.raiseSeenAt = nil, nil
        HomepointBot(charId)
    end
end

-- Bags nearly full: toss cheap loot; if still full and the rest is worth
-- something, go sell it in town and come back.
local function bagStep(bot, charId, state, now, zoneId)
    state.nextBagCheckAt = now + BAG_CHECK_SEC

    -- Merge partial stacks first (loot from separate kills lands in separate
    -- slots), as a player sorts their bags - often that alone makes the room.
    local merged = StackBotItems(charId)
    if merged > 0 then
        diag(charId, 'stacked items, freeing %d slots', merged)
    end

    if GetBotFreeSlots(charId) >= BAG_WANT_FREE then
        return
    end

    -- Rare/Ex items and Auction House gear go into storage (Mog Case and the
    -- like) rather than ever being thrown away or sold.
    local stowed = StowBotKeepers(charId, BAG_WANT_FREE, false)
    if stowed > 0 then
        diag(charId, 'put %d stacks into storage', stowed)
    end

    if GetBotFreeSlots(charId) >= BAG_WANT_FREE then
        return
    end

    local tossed = TossBotJunk(charId, TOSS_MAX_VALUE, BAG_WANT_FREE)
    if tossed > 0 then
        diag(charId, 'tossed %d stacks of junk', tossed)
    end

    local goal = state.goal
    if GetBotFreeSlots(charId) > 0 or GetBotSellableValue(charId) == 0 or (goal and goal.kind == 'sell') then
        return
    end

    local home = GetBotHomeZone(bot:getNation(), zoneId)
    if home == 0 then
        return
    end

    diag(charId, 'bags full - heading to town to sell')
    state.resumeGoal = goal and { kind = goal.kind, zoneId = goal.zoneId, spot = goal.spot, untilTime = goal.untilTime } or nil
    setGoal(charId, state, 'sell', home)
end

-----------------------------------
-- Planner: decides what the bot should be doing for its goal. Runs only when
-- it isn't already mid-travel or mid-relocation.
-----------------------------------

local function plan(bot, charId, state, now, zoneId)
    local goal = state.goal

    -- Need a (new) goal?
    if goal == nil or (goal.settled and now >= goal.untilTime) then
        if state.nextGoalCheckAt and now < state.nextGoalCheckAt then
            return
        end

        local previous = goal
        if not pickGoal(bot, charId, state, zoneId) then
            state.nextGoalCheckAt = now + GOAL_RETRY_SEC
            return
        end

        -- Same kind of goal in the same zone - just stay longer where it is.
        if previous and previous.settled and state.goal.zoneId == zoneId and state.goal.kind == previous.kind then
            state.goal.settled   = true
            state.goal.untilTime = now + dwellTime()
            return
        end

        goal = state.goal
    end

    -- Not there yet: head for the next zone line on the route.
    if goal.zoneId ~= zoneId then
        local line = GetBotRouteNextLine(zoneId, goal.zoneId)
        if line == nil then
            diag(charId, 'no route from zone %d to %d - dropping goal', zoneId, goal.zoneId)
            state.goal            = nil
            state.nextGoalCheckAt = now + GOAL_RETRY_SEC
            return
        end

        -- A long way to go: an outpost teleport or home point warp from here,
        -- if it saves enough walking (worldbots_warp.lua). Once per zone visit.
        if not state.warpChecked then
            state.warpChecked = true
            local w = xi.worldbots.warp.find(bot, state, now, zoneId, goal.zoneId, crystalsOf(zoneId), hopsBetween)
            if w then
                local zone = bot:getZone()
                diag(charId, 'taking a %s warp towards zone %d', w.kind, goal.zoneId)
                state.walk         = newPlan(zone and zone:getRandomNavmeshPoint(w.at, 2) or w.at)
                state.walk.purpose = 'warp'
                state.walk.warp    = w
                return
            end
        end

        -- Leaving a city to level: re-home at the crystal by the exit, if that's
        -- more convenient for the levelling zone than the current home point.
        if not state.departHomepointDone and goal.kind == 'level' then
            state.departHomepointDone = true -- once per zone visit, even if the walk fails

            local crystal = nearestCityCrystal(zoneId, line)
            if crystal and isMoreConvenientHome(charId, zoneId, crystal, goal.zoneId) then
                local zone   = bot:getZone()
                local target = zone and zone:getRandomNavmeshPoint(crystal, 3) or crystal
                state.walk         = newPlan(target)
                state.walk.purpose = 'homepoint'
                return
            end
        end

        diag(charId, 'route: zone %d -> %d via line %d (%d hops left)', zoneId, goal.zoneId, line.id, line.hops)
        state.travel        = newPlan(line)
        state.travel.lineId = line.id
        state.travel.zoneId = line.zoneId
        return
    end

    -- Auction House trip: walk to the nearest Auction Counter.
    if goal.kind == 'ah' then
        local here     = { x = bot:getXPos(), y = bot:getYPos(), z = bot:getZPos() }
        local counters = {}
        for _, spot in ipairs(getSocialSpots(zoneId)) do
            if spot.kind == 'ah' then
                table.insert(counters, spot)
            end
        end

        local counter = nearestOf(counters, here)
        if counter == nil then
            state.goal = nil
            return
        end

        local zone         = bot:getZone()
        state.walk         = newPlan(zone and zone:getRandomNavmeshPoint(counter, 1.5) or counter)
        state.walk.purpose = 'ah'
        return
    end

    -- End of a play session: walk to the Mog House and log off there - or,
    -- with no Mog House here after all, log off where it stands.
    if goal.kind == 'logoff' then
        local here = { x = bot:getXPos(), y = bot:getYPos(), z = bot:getZPos() }
        local mogs = {}
        for _, spot in ipairs(getSocialSpots(zoneId)) do
            if spot.kind == 'mog' then
                table.insert(mogs, spot)
            end
        end

        local mog = nearestOf(mogs, here)
        if mog == nil then
            xi.worldbots.session.logOff(bot, charId, 'in ' .. GetBotZoneName(zoneId))
            return true
        end

        local zone         = bot:getZone()
        state.walk         = newPlan(zone and zone:getRandomNavmeshPoint(mog, 1) or mog)
        state.walk.purpose = 'logoff'
        return
    end

    -- Sell trip: walk to the nearest vendor (selling happens on arrival).
    if goal.kind == 'jobs' then
        local here = { x = bot:getXPos(), y = bot:getYPos(), z = bot:getZPos() }
        local mogs = {}
        for _, spot in ipairs(getSocialSpots(zoneId)) do
            if spot.kind == 'mog' then
                table.insert(mogs, spot)
            end
        end

        local mog = nearestOf(mogs, here)
        if mog == nil then
            -- No Mog House here after all - try again later.
            diag(charId, 'no Mog House in zone %d for a job change', zoneId)
            state.goal        = nil
            state.jobsRetryAt = now + JOBS_RETRY_SEC
            return
        end

        local zone         = bot:getZone()
        state.walk         = newPlan(zone and zone:getRandomNavmeshPoint(mog, 2) or mog)
        state.walk.purpose = 'mog'
        return
    end

    if goal.kind == 'shop' then
        -- Auction House first: upgrades bought from other players and bots
        -- keep the gil in the game's economy; vendors only fill what's left
        -- (and sell scrolls and consumables).
        if hasAuctionCounter(zoneId) and not state.shopAHDone then
            local here     = { x = bot:getXPos(), y = bot:getYPos(), z = bot:getZPos() }
            local counters = {}
            for _, spot in ipairs(getSocialSpots(zoneId)) do
                if spot.kind == 'ah' then
                    table.insert(counters, spot)
                end
            end

            local counter = nearestOf(counters, here)
            if counter then
                state.shopAHDone   = true
                local zone         = bot:getZone()
                state.walk         = newPlan(zone and zone:getRandomNavmeshPoint(counter, 1.5) or counter)
                state.walk.purpose = 'shopah'
                return
            end
        end

        state.shopAHDone = nil

        if not xi.worldbots.shop.begin(bot, charId, state, now, zoneId) then
            diag(charId, 'no shops to visit in zone %d', zoneId)
            xi.worldbots.shop.finish(bot, charId, state, now)
            state.goal = nil
        end

        return
    end

    if goal.kind == 'sell' then
        local vendor = nearestOf(GetBotVendors(zoneId), { x = bot:getXPos(), y = bot:getYPos(), z = bot:getZPos() })
        if vendor == nil then
            -- No vendor here after all - give up and carry on with the old goal.
            local resume = state.resumeGoal
            state.resumeGoal = nil
            state.goal = resume and { kind = resume.kind, zoneId = resume.zoneId, spot = resume.spot, untilTime = resume.untilTime, settled = false } or nil
            return
        end

        local zone   = bot:getZone()
        -- vendor is already the floor in front of the counter (GetBotVendors) -
        -- only a small scatter, so bots don't stack on one spot.
        state.walk         = newPlan(zone and zone:getRandomNavmeshPoint(vendor, 0.5) or vendor)
        state.walk.purpose = 'vendor'
        return
    end

    -- Arrived in the goal zone but not settled: walk to a sensible spot. Outside
    -- of levelling, that's a social spot if the zone has any (cities).
    if not goal.settled and goal.kind ~= 'level' and goal.kind ~= 'stay' and goal.kind ~= 'sell' and goal.kind ~= 'nm' then
        if goToSocialSpot(bot, charId, state) then
            return
        end
    end

    -- Settled in a zone with social spots: drift to another one now and then.
    if goal.settled and state.nextSpotMoveAt and now >= state.nextSpotMoveAt then
        state.nextSpotMoveAt = nil
        goToSocialSpot(bot, charId, state)
        return
    end

    if not goal.settled then
        local spot = pickSettleSpot(bot, state)
        if spot then
            state.walk = newPlan(spot)
        else
            setAnchor(charId, state, { x = bot:getXPos(), y = bot:getYPos(), z = bot:getZPos() })
            goal.settled   = true
            goal.untilTime = now + dwellTime()
        end
    end
end

-----------------------------------
-- Public helpers (GM commands, !bring)
-----------------------------------

xi.worldbots.isBot = function(charId)
    return IsBotCharacter(charId)
end

-- Drops a bot's cached AI state (including its goal), e.g. after a despawn.
xi.worldbots.forget = function(charId)
    leaveCircles(charId)
    states[charId] = nil
end

-- Safely relocates a bot - even one stuck mid zone-transition - re-anchors it
-- there, and gives it a "stay" goal so it doesn't immediately walk off. Use
-- this (not setPos) for any GM-driven bot move; see scripts/commands/bring.lua.
xi.worldbots.teleportBot = function(charId, x, y, z, rotation, zoneId)
    leaveCircles(charId)

    local bot = TeleportBotCharacter(charId, zoneId, x, y, z, rotation)

    if bot then
        local now = GetSystemTime()
        states[charId] =
        {
            lastPositionSaveTime = now,
            anchor = { x = x, y = y, z = z },
            zoneId = zoneId,
            -- A short pause where it was put (so a GM can see it arrive), then
            -- back to its own life: a fresh goal from wherever it now is.
            goal   = { kind = 'stay', zoneId = zoneId, settled = true, untilTime = now + BRING_PAUSE_SEC },
        }
    end

    return bot
end

-- GM-ordered goal. kind: 'level' (destZoneId optional - levels there instead
-- of picking a zone) | 'home' | 'zone' (needs destZoneId).
-- Returns the goal, or nil + a reason.
xi.worldbots.setGoal = function(charId, kind, destZoneId)
    local bot = GetPlayerByID(charId)
    if bot == nil or not IsBotCharacter(charId) then
        return nil, 'not a spawned bot'
    end

    local state  = getState(charId, GetSystemTime())
    local zoneId = bot:getZoneID()
    local target

    if kind == 'level' then
        target = destZoneId or pickLevelingZone(bot, zoneId)
    elseif kind == 'home' then
        target = GetBotHomeZone(bot:getNation(), zoneId)
        target = target ~= 0 and target or nil
    elseif kind == 'zone' then
        target = destZoneId
    else
        return nil, 'unknown goal kind'
    end

    if target == nil then
        return nil, 'no suitable destination'
    end

    if target ~= zoneId and GetBotRouteNextLine(zoneId, target) == nil then
        return nil, string.format('no zone-line route from zone %d to %d', zoneId, target)
    end

    setGoal(charId, state, kind, target)

    return state.goal
end

-- Re-reads spells and re-plans gear sets now (for !worldbot gear). False if
-- charId isn't a live bot.
xi.worldbots.replanGear = function(charId)
    local bot = GetPlayerByID(charId)
    if bot == nil then
        return false
    end

    local now   = GetSystemTime()
    local state = getState(charId, now)
    xi.worldbots.magic.refresh(bot, charId, state, now, true)
    xi.worldbots.gear.plan(bot, charId, state)
    xi.worldbots.gear.base(bot, charId, state)
    return true
end

-- One-line job summary for !worldbot jobs (nil if charId isn't a live bot).
xi.worldbots.describeJobs = function(charId)
    local bot = GetPlayerByID(charId)
    if bot == nil then
        return nil
    end

    return xi.worldbots.jobs.describe(bot, charId, getState(charId, GetSystemTime()))
end

-- Sets a bot's career job (GM override); it changes jobs at its next goal.
xi.worldbots.setCareer = function(charId, job)
    SetBotCareerJob(charId, job)
    local state = states[charId]
    if state then
        state.careerJob   = job
        state.jobsRetryAt = nil
        if state.goal and state.goal.settled then
            state.goal.untilTime = GetSystemTime() -- re-plan now
        end
    end
end

xi.worldbots.getGoal = function(charId)
    local state = states[charId]
    return state and state.goal or nil
end

-- Usable zone lines out of zoneId, for the !worldbot lines command.
xi.worldbots.zoneLines = function(zoneId)
    return getZoneLines(zoneId)
end

-----------------------------------
-- Zone tick: called by the engine for each awake zone holding bots, with the
-- list of bot entities in that zone.
-----------------------------------

xi.worldbots.onZoneTick = function(zone, bots)
    local now    = GetSystemTime()
    local zoneId = zone:getID()

    -- Group party seekers (throttled globally - whichever zone ticks first).
    xi.worldbots.party.matchmake(now)

    for _, bot in ipairs(bots) do
        local charId = bot:getID()
        local state  = getState(charId, now)

        -- Arrived from another zone: keep the goal (that's the point of the
        -- trip), drop everything else - the new anchor was written by the move.
        if state.zoneId ~= nil and state.zoneId ~= zoneId then
            xi.worldbots.log.arrived(bot, state.zoneId, zoneId)

            -- Keep the goal (that's the point of the trip) and its long-term
            -- memory; drop everything tied to the old zone.
            local kept = {}
            for _, key in ipairs(KEEP_ACROSS_ZONES) do
                kept[key] = state[key]
            end

            xi.worldbots.forget(charId)
            state = getState(charId, now)
            for key, value in pairs(kept) do
                state[key] = value
            end

            -- Passing through somewhere that will do just as well? Train here.
            reconsiderOnArrival(bot, charId, state, zoneId)
            local goal = state.goal

            -- Got where it was going: that trip works.
            if goal and goal.zoneId == zoneId then
                xi.worldbots.memory.recordArrival(charId, zoneId)
            end

            if goal then
                goal.settled = false -- walk back to its spot (e.g. after a home point)
            end
        end

        state.zoneId = zoneId

        -- Uses last tick's decisions - one tick of lag is fine for zone sleep.
        reportActivity(bot, charId, state, now, zoneId)

        -- Castable spells and the job's stand-off range (re-read on level-up/job change).
        xi.worldbots.magic.refresh(bot, charId, state, now)

        -- Activity log: level-ups and periodic hunt summaries (worldbots_log.lua).
        xi.worldbots.log.tick(bot, state, now)

        -- Player invites, hired-bot level sync and leaving, the /sea entry (worldbots_hire.lua).
        xi.worldbots.hire.tick(bot, charId, state, now)

        -- In a bot party: synced down to the leader's level (worldbots_party.lua).
        xi.worldbots.party.syncStep(bot, charId, state, now)

        -- Only the zone line it's on its way to gets crossed (walking through
        -- another line's area - like the entrance it came in by - does nothing).
        -- (Sent every tick: a zone change gives the bot a fresh controller.)
        SetBotTravelLine(charId, state.travel and state.travel.lineId or 0)

        -- Play sessions: time to stop for the day? (worldbots_session.lua)
        if xi.worldbots.session.tick(bot, charId, state, now, zoneId, hasMogHouse(zoneId)) then
            goto continue -- logged off, or standing out the /logout countdown
        end

        -- Passing a home point crystal unlocks it, as for players (worldbots_warp.lua).
        local crystals = crystalsOf(zoneId)
        if #crystals > 0 then
            xi.worldbots.warp.touch(bot, state, now, zoneId, crystals)
        end

        -- Emotes and /away (worldbots_social.lua).
        xi.worldbots.social.tick(bot, charId, state, now, #getSocialSpots(zoneId) > 0)

        -- Ticks seen, for sub-second human-like hesitation.
        state.ticks = (state.ticks or 0) + 1

        -- Starting purse, once per bot (saved as a char var): enough for early
        -- gear upgrades and supplies, then it lives on what it earns - loot
        -- sales, the Auction House. A bot still at the old gil cap (older builds
        -- topped bots up to it) comes down to the starting purse too.
        if not state.startGilChecked then
            state.startGilChecked = true
            if bot:getCharVar(BOT_START_GIL_VAR) == 0 then
                if bot:getGil() < BOT_START_GIL or bot:getGil() >= BOT_GIL_CAP_OLD then
                    bot:setGil(BOT_START_GIL)
                end

                bot:setCharVar(BOT_START_GIL_VAR, 1)
            end
        end

        local currentPos = { x = bot:getXPos(), y = bot:getYPos(), z = bot:getZPos() }
        local moving     = state.lastPos ~= nil and distance(currentPos, state.lastPos) > 0.05
        state.lastPos    = currentPos

        local zoned = false

        if bot:isDead() then
            deathStep(charId, state, now)
            goto continue
        elseif state.deadSince then
            state.deadSince, state.raiseSeenAt = nil, nil -- back on its feet (raised)
        end

        if bot:isEngaged() then
            if not state.inCombat then
                state.inCombat  = true
                state.engagedAt = now
                xi.worldbots.gear.wear(charId, state, 'engaged')
            end

            combatActions(bot, charId, state, now)
        elseif state.inCombat then
            -- Fight just ended: lot the drops, check bags and gear soon.
            state.inCombat             = false
            state.lootUntil            = now + LOOT_WINDOW_SEC
            state.nextBagCheckAt       = now + 2
            state.nextInventoryCheckAt = now + LOOT_WINDOW_SEC
            state.walking              = false
            state.walkOrderAt          = nil
            xi.worldbots.gear.wear(charId, state, 'idle')
        end

        if state.lootUntil then
            if now < state.lootUntil then
                LotBotTreasure(charId)
            else
                state.lootUntil = nil
            end
        end

        if xi.worldbots.party.pullStep(bot, charId, state, now) then
            -- the party's puller bringing a mob back to camp (worldbots_party.lua)
        elseif xi.worldbots.party.assistStep(bot, charId, state, now) then
            -- a party member is under attack: everyone helps, ahead of anything else (worldbots_party.lua)
        elseif state.inCombat or combatStep(bot, charId, state, now, moving) then
            -- fighting, resting or closing in on prey this tick
        elseif xi.worldbots.nm.step(bot, charId, state, now, zoneId) then
            -- camping an NM: killing placeholders, popping it, or going for it (worldbots_nm.lua)
        elseif xi.worldbots.party.step(bot, charId, state, now, moving) then
            -- a party member following, assisting or resting (worldbots_party.lua)
        elseif (state.travel or state.walk) and xi.worldbots.party.holdForParty(bot, charId, state, now) then
            -- a party leader waiting for the party to catch up before walking on (worldbots_party.lua)
        elseif state.travel then
            -- Sneak/Invisible past danger, or wait for it to roam off (worldbots_travel.lua).
            if not xi.worldbots.travel.step(bot, charId, state, now) then
                zoned = travelStep(charId, state, now, currentPos, moving)
            end
        elseif state.walk then
            if not xi.worldbots.travel.step(bot, charId, state, now) then
                zoned = relocateStep(bot, charId, state, now, currentPos, moving) or false -- true = logged off
            end
        elseif state.chat then
            -- Standing in a chat circle: stay put until the chat is over, then
            -- drift off to another spot.
            if now >= state.chat.untilTime then
                leaveCircles(charId)
                state.chat           = nil
                state.nextSpotMoveAt = now
            end
        else
            if not moving and plan(bot, charId, state, now, zoneId) then
                goto continue -- logged off: the entity is gone
            end

            if not state.travel and not state.walk then
                loiterStep(bot, charId, state, now, currentPos, moving)
            end
        end

        if not zoned and not state.inCombat and now >= (state.nextBagCheckAt or 0) then
            bagStep(bot, charId, state, now, zoneId)
        end

        -- Gear/scroll upkeep: on spawn, then every few minutes - never mid-walk.
        if not zoned and not moving and not state.inCombat and (state.nextInventoryCheckAt == nil or now >= state.nextInventoryCheckAt) then
            state.nextInventoryCheckAt = now + INVENTORY_CHECK_SEC
            local result = ManageBotInventory(charId)
            if result.equipped > 0 or result.learned > 0 then
                diag(charId, 'inventory: equipped %d, learned %d', result.equipped, result.learned)
            end

            if result.learned > 0 then
                xi.worldbots.magic.refresh(bot, charId, state, now, true)
            end

            -- Re-plan gear sets from what it carries now, then wear the right one.
            xi.worldbots.gear.plan(bot, charId, state)
            xi.worldbots.gear.base(bot, charId, state)
        end

        if not zoned and state.lastPositionSaveTime + POSITION_SAVE_INTERVAL_SEC <= now then
            state.lastPositionSaveTime = now
            SaveBotPosition(charId)
        end

        ::continue::
    end
end

-- For the worldbots_* modules: shared access to the AI scratch state.
xi.worldbots.internal =
{
    getState         = getState,
    setGoal          = setGoal,
    pickLevelingZone = function(bot, zoneId)
        return pickLevelingZone(bot, zoneId)
    end,
}

return xi.worldbots
