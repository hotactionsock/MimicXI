----------------------------------------
-- Worldbots - Designed by Hot Action --
----------------------------------------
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

-- Effects that drain HP over time. Resting with one on is wasted (and looks
-- daft): a bot that wants to rest stays on its feet until it wears off (or an
-- Antidote etc. clears it - worldbots_items.lua), then sits.
local HP_DRAIN_EFFECTS =
{
    'POISON', 'BIO', 'DIA', 'BURN', 'FROST', 'CHOKE', 'RASP', 'SHOCK', 'DROWN',
    'HELIX', 'KAUSTRA', 'REQUIEM',
}

function xi.worldbots.hasHPDrain(bot)
    for _, name in ipairs(HP_DRAIN_EFFECTS) do
        local effect = xi.effect[name]
        if effect and bot:hasStatusEffect(effect) then
            return true
        end
    end

    return false
end

-- Sit down (/heal) - unless something's draining HP: then it just stays put
-- (state.healing is still set; combatStep sits once the effect is gone).
local function startResting(bot, charId)
    if not xi.worldbots.hasHPDrain(bot) then
        SetBotHealing(charId, true)
    end
end

xi.worldbots.startResting = startResting

-- charId -> per-bot scratch state:
--   zoneId, anchor = {x,y,z}, lastPos, walking, walkOrderAt, idleUntil,
--   lastPositionSaveTime, nextGoalCheckAt,
--   goal   = { kind, zoneId, untilTime, settled },
--   travel = { lineId, zoneId, target, attempts, bestDist }  -- walking to a zone line
--   walk   = { target, attempts, bestDist, purpose, circle } -- relocating within a zone
--   loiterRadius, nextSpotMoveAt, spotIndex,
--   chat   = { circle, untilTime }                           -- standing in a chat circle
-- Lazily filled on a bot's first tick; never authoritative (see header).
xi.worldbots._states = xi.worldbots._states or {} -- survives a script reload (FileWatcher)
local states = xi.worldbots._states

-- Scratch state that survives crossing a zone line (everything else is tied
-- to the zone it was in and is dropped on arrival).
local KEEP_ACROSS_ZONES =
{
    'goal', 'resumeGoal', 'noSellUntil', 'hire', 'careerJob', 'jobsRetryAt', 'lastShopLevel', 'lastShopJob', 'nextShopTripAt', 'nextWeaponTripAt',
    'nmCooldown', 'nextNMCheckAt', 'nextNMChanceAt', 'craftTime', 'nextCraftAt', 'craftMovedOn', 'logJob', 'logLevel', 'nextHuntSummaryAt', 'seekingShown',
    'seekRefreshAt', 'gear', 'magic', 'campMoves', 'sessionEndsAt', 'nextAHAt', 'nextClearOutAt',
    -- Spell trips: lost on every zone change, a bot went back for the same
    -- scrolls each time it arrived anywhere (leaving any party it was in).
    'scrollTripLevel', 'lastScrollTripAt', 'nextScrollTripAt', 'scrollTripFutile', 'spellErrandAt',
    -- Gatherings (worldbots_social.lua): the one it's travelling to, and the ones already decided on.
    'gathering', 'gatheringSeen',
    -- HELM, Fishing & Chocobo Digging cooldowns (worldbots_gather.lua, worldbots_fish.lua).
    'nextGatherAt', 'nextGatherCheckAt', 'nextFishAt', 'nextFishCheckAt',
    -- Linkshell endgame (worldbots_endgame.lua): in Dynamis (zone, time up),
    -- and the last NM camp's result (an LS event reads it after the party moves on).
    'dynamis', 'lastCamp',
    -- Battlefields (worldbots_bcnm.lua): the orb trip planned, when it last
    -- looked at the fights, and a job change it was recruited for (lost at the
    -- first zone line: recruits never changed, orb trips arrived with no plan).
    'bcnmPlan', 'bcnmConsiderAt', 'bcnmJob', 'bcnmJobTried',
    -- The last job change (worldbots_jobs.lua plan: no changing straight back).
    'jobChange',
    -- Its quest or mission trip (worldbots_quests.lua).
    'questTrip',
    -- Its recent zone crossings (a loop between two zones - see the arrival).
    'zoneHops',
}

-- Zoning back and forth between the same two zones this often: stuck in a
-- loop - home, and a new goal. (Khorus crossed Xarcabard / Beaucedine Glacier
-- 2,485 times in 40 minutes, Crimson 1,942: every crossing writes to the
-- database, and with the website's load it starved the map server - the
-- watchdog killed it, 2026-11-19 19:40.)
local ZONE_LOOP_HOPS = 6
local ZONE_LOOP_SEC  = 600 -- catch both fast and slow (2-3 min) A<->B zone ping-pong loops

-- Logs every decision to the map log as [lua] lines. Testing aid only - keep
-- false: per-bot, per-step output would swamp the log at any real bot count.
local DEBUG = false

local LOITER_RADIUS_YALMS        = 12
local LOITER_MIN_STEP_YALMS      = 2  -- skip near-zero shuffles
local LOITER_PICK_ATTEMPTS       = 6
local LOITER_PAUSE_MIN_SEC       = 6  -- calm idle pause (prevents frantic jogging around Home Points)
local LOITER_PAUSE_MAX_SEC       = 15
local WALK_START_GRACE_SEC       = 2  -- a walk order that hasn't moved by then is retried
local WALK_MAX_STALLS            = 5  -- re-paths without getting closer before giving up
local WALK_PROGRESS_YALMS        = 5  -- ...unless it covered this much ground since the last check (a long way round)
local WALK_MAX_DETOUR_PAUSES     = 40 -- ...but no more than this many pauses without ever getting closer
local POSITION_SAVE_INTERVAL_SEC = 30
local INVENTORY_CHECK_SEC        = 5 * 60 -- re-check gear/scrolls this often (and on spawn)

-- Combat
local HUNT_RADIUS                = 90     -- look for prey this far from the bot
local WS_WAIT_SEC                = 3      -- TP ready but the weapon skill not taken: hold spells this long for it
local ENGAGE_RANGE               = 25     -- engage from here (the engine allows < 30); closer = walk first
local TARGET_CHECK_SEC           = 2      -- how often an idle hunter looks for prey
local ATTACKER_CHECK_SEC         = 1      -- how often to check for something attacking it
local REST_BELOW_HPP             = 50     -- /heal when HP% drops below this between fights
local REST_UNTIL_HPP             = 95     -- ...until back up to this
local TRAVEL_REST_HPP            = 50     -- below this when not fighting - even mid-journey - stop and rest first
local LOOT_WINDOW_SEC            = 10     -- keep lotting this long after a fight ends
local DEATH_WAIT_SEC             = 60     -- dead, and nobody who could raise within RAISE_NEAR_YALMS this long: home point
local RAISE_WAIT_SEC             = 180    -- at least this long when someone in the party can raise (it may be mid-fight)
local RAISE_NEAR_YALMS           = 25     -- a raiser this close (any bot or player) keeps it waiting
local RAISER_CHECK_SEC           = 5      -- how often a dead bot looks round for one
local DEATH_MAX_WAIT_SEC         = 600    -- never longer than this, whoever is about
local RAISE_CHECK_SEC            = 3      -- how often a bot that can Raise looks for a fallen member
local RAISE_ACCEPT_SEC           = 3      -- a beat before accepting a raise
local RAISE_BOSS_CLEAR           = 20     -- in a boss fight: not while the boss is this close to the body...
local RAISE_BOSS_WAIT_SEC        = 300    -- ...for up to this long
local RAISING_SEC                = 20     -- getting up from a raise: not a fresh death meanwhile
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
local CLEAR_OUT_SEC              = 20 * 60 -- clear out what it has no more use for this often (ClearOutBotStorage)
local PARTY_TOSS_MAX_VALUE       = 2000   -- in a party (no selling trips): toss up to this, cheapest first, to keep a slot free
local CLEAR_OUT_MIN_VALUE        = 5000   -- a selling trip before the bags fill: loot worth this much...
local CLEAR_OUT_FREE_SLOTS       = 10     -- ...or any sellable loot with fewer free slots than this...
local CLEAR_OUT_EVERY_SEC        = 2 * 60 * 60 -- ...at most this often
local HOMEPOINT_REACH_YALMS      = 6      -- must get this close to a crystal to set the home point

local ZONE_LINE_REACH_YALMS      = 10 -- fallback: cross explicitly if this close and stopped (C++ allows 20)
local ZONE_LINE_REACH_HEIGHT     = 20 -- ...measured flat, if no more than this far above or below it
local ZONE_LINE_AVOID_MARGIN     = 3  -- loiter points stay this far outside any zone-line area
local SPOT_REACH_YALMS           = 4  -- close enough to a relocation spot to settle

-- Goals
local GOAL_DWELL_MIN_SEC         = 20 * 60 -- how long a bot stays once settled
local GOAL_DWELL_MAX_SEC         = 45 * 60
local GOAL_MAX_HOPS              = 6       -- don't plan levelling trips further than this (any level)
local BOT_START_GIL              = 50000     -- a bot's starting purse (given once - after that it earns its own)
local BOT_GIL_CAP_OLD            = 999999999 -- what older builds kept bots topped up to
local BOT_START_GIL_VAR          = '[WB]StartGil' -- char var: 1 once the starting purse is settled
local BOT_GIL_SANITY_CAP         = 100000000 -- more gil than this is a bug (bots carry tens of thousands)
local BOT_GIL_RESET_TO           = 50000     -- ...and is reset to about the bots' median purse
local STUCK_WARP_AFTER           = 3         -- failed zone-line walks in a row before warping home
local WEDGED_STALLS              = 3         -- stalled walks of any kind...
local WEDGED_YALMS               = 20        -- ...all within this of one spot (a hollow it shuffles around in)...
local WEDGED_WINDOW_SEC          = 10 * 60   -- ...within this long: it's wedged (a hollow it can't climb out of) - warp home
local LINGER_YALMS               = 15        -- a bot that stays within this of one spot...
local LINGER_CHECK_SEC           = 3 * 60    -- ...this long gets checked: can it walk out of here at all? (IsBotStranded)
local LINGER_RECHECK_SEC         = 2 * 60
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
local ZONE_QUALITY_CAP           = 24      -- past this many suitable spawns, more don't make training faster - per party member:
                                           -- a party of 5 kills several times as fast and needs that much more prey around
local ZONE_GOOD_ENOUGH           = 14      -- quality (~Even Matches' worth of prey) at which a safe zone is good enough: no reason to travel on
local ZONE_SAFE_ENOUGH           = 0.6     -- safety a zone needs to count as good enough
local ZONE_HOP_DECAY             = 0.45    -- each zone hop multiplies a zone's appeal by this...
local ZONE_HOP_READY             = 0.15    -- ...plus this much more for a bot whose gear is up to date
local PARTY_HOP_DECAY            = 0.55    -- a party minds the trip less... (0.65 had parties walking 4+ zones
                                           -- to a camp - 10+ minutes of an hour's session - for a few more spawns)
local PARTY_HOP_READY            = 0.15    -- ...and a well-geared one less still - but always some: at 0.75+0.25 a geared
                                           -- party's decay hit 1.0 and it crossed the map (Tahrongi -> Giddeus) past
                                           -- zones next door (Shakhrami, Buburimu) for a few more spawns
local PARTY_MIN_HOPS             = 3       -- a party looks at least this far afield (4-5 when well geared)
local PARTY_STAY_SHARE           = 0.85    -- a party stays put only if here is at least this good, relatively
local READY_DANGER_SOLO          = 0.25    -- (no longer used: solo danger is never discounted - SOLO_DANGER_FACTOR)
local SOLO_DANGER_FACTOR         = 3       -- solo, outclassing aggressive mobs count this many times over
local READY_DANGER_PARTY         = 0.4     -- ...and this much less in a party
local ZONE_CROWD_BOTS            = 8       -- bots training in a zone before it counts as crowded
local ZONE_JITTER                = 0.1     -- +-10% on zone scores, to spread bots over equal options
local ZONE_ALONG_THE_WAY         = 0.7     -- stop in a zone passed on the way if it's at least this good, relatively
local CAMP_IDLE_SEC              = 90      -- a camp with no prey for this long: move to another
local CAMP_MAX_MOVES             = 3       -- after this many empty camps in a row, rethink the zone
local CAMP_UNREACHED_YALMS       = 30      -- a camp walk that stalls further out than this didn't reach it
local CAMP_MAX_STALLS            = 3       -- after this many camps it couldn't reach, rethink the zone
local CAMP_PLAYER_YALMS          = 15      -- a real player this close to the camp: move over, don't crowd them
local HESITATE_CHANCE            = 0.3     -- chance per action check to pause a beat before a weapon skill / spell
local GOAL_RETRY_SEC             = 60      -- after a failed plan, wait before trying again
local NO_GOAL_WARP_SEC           = 10 * 60 -- no goal this long and no route out of the zone: warp to its home point
local NO_ROUTE_FORGET_SEC        = 30 * 60 -- a destination with no route: left alone this long
local NO_ROUTE_BACKOFF_SEC       = 5 * 60  -- ...and with its home point in this very zone, no new goal for this long
local NO_ROUTE_DROPS_WARP        = 3       -- goals dropped for "no route" this many times running in one zone: warp to its home point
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
local ACTIVITY_URGENT            = 3       -- on a battlefield run: its zone gets priority to stay awake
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

-- Recent diag lines per watched bot (the website's live view shows them).
local DIAG_KEEP  = 10
local diagRecent = {}

local function diag(charId, fmt, ...)
    if DEBUG then
        print(string.format('[worldbots] %d: ' .. fmt, charId, ...))
    end

    if IsBotWatched(charId) then
        local list = diagRecent[charId] or {}
        diagRecent[charId] = list
        local ok, text = pcall(string.format, fmt, ...)
        table.insert(list, os.date('%H:%M:%S') .. ' ' .. (ok and text or fmt))
        if #list > DIAG_KEEP then
            table.remove(list, 1)
        end
    elseif diagRecent[charId] then
        diagRecent[charId] = nil
    end
end

local function fmtPos(p)
    return p and string.format('(%.0f,%.0f,%.0f)', p.x, p.y, p.z) or '-'
end

local JOB_ABBRS = { 'WAR', 'MNK', 'WHM', 'BLM', 'RDM', 'THF', 'PLD', 'DRK', 'BST', 'BRD', 'RNG', 'SAM', 'NIN', 'DRG', 'SMN',
                    'BLU', 'COR', 'PUP', 'DNC', 'SCH', 'GEO', 'RUN' }

-- What it's trying to do, in a sentence, for the watch page ("doing=..." in
-- the watch note): its goal, and why - an endgame event, its sponsor's
-- campaign. (Plain ASCII: the website shows it as is.)
local function doingText(bot, charId, state, now)
    local goal  = state.goal
    local zname = function(z) return z and z ~= 0 and (GetBotZoneName(z) or ('zone ' .. z)) or '?' end
    local here  = goal and goal.zoneId == bot:getZoneID()

    -- A linkshell endgame event comes first: it's why everything else is.
    local eg = xi.worldbots.endgame
    local ev, lsId = nil, nil
    if eg and eg.eventOf then
        ev, lsId = eg.eventOf(charId)
    end
    if ev then
        local lsInfo = xi.worldbots.linkshell and xi.worldbots.linkshell.info(lsId)
        local lsName = lsInfo and lsInfo.name or 'its linkshell'
        local what   = string.format("%s%s %s", lsName, lsName:sub(-1) == 's' and "'" or "'s", ev.label)
        local m      = ev.members[charId] or {}
        if ev.phase == 'called' then
            local info = GetBotJobInfo(charId)
            if info and m.main and info.mainJob ~= m.main or (m.sub and m.sub ~= 0 and info and info.subJob ~= m.sub) then
                return string.format('Changing to %s/%s for %s', JOB_ABBRS[m.main] or '?', JOB_ABBRS[m.sub] or '-', what)
            end
            local gz   = eg.gatherZone and eg.gatherZone(ev)
            local when = ev.at > now and string.format('starts in %d min', math.ceil((ev.at - now) / 60)) or 'starting when ready'
            if gz == nil then
                return string.format('Ready for %s (%s)', what, when)
            end
            return string.format('%s %s for %s (%s)', bot:getZoneID() == gz and 'Gathering in' or 'Heading to', zname(gz), what, when)
        end
        return string.format('On %s', what)
    end

    local why = ''
    local c = xi.worldbots.campaign and xi.worldbots.campaign.get(bot)
    if c then
        why = ' - campaign: ' .. xi.worldbots.campaign.describe(c)
    end

    if goal == nil then
        return 'Deciding what to do next' .. why
    end

    local k = goal.kind
    local text
    if k == 'nm' and goal.nm then
        local mode = goal.nm.mode == 'lottery' and 'killing its placeholders' or goal.nm.mode == 'pop' and 'to pop it' or 'waiting for it'
        text = string.format('%s %s in %s (%s)', here and 'Camping' or 'Heading to camp', goal.nm.name or 'an NM', zname(goal.zoneId), mode)
    elseif k == 'level' then
        text = string.format('%s %s', here and 'Training in' or 'Heading to train in', zname(goal.zoneId))
    elseif k == 'party' then
        text = string.format('%s in %s', here and 'With its party' or 'Going to meet its party', zname(goal.zoneId))
    elseif k == 'jobs' then
        text = 'Going to a Mog House to change jobs'
    elseif k == 'stay' then
        text = string.format('%s %s', here and 'Waiting in' or 'Heading to wait in', zname(goal.zoneId))
    elseif k == 'home' then
        text = 'Going home to ' .. zname(goal.zoneId)
    elseif k == 'bcnm' then
        local run = xi.worldbots.bcnm and xi.worldbots.bcnm.runOf(charId)
        local name = run and run.entry and xi.worldbots.bcnm.idName and xi.worldbots.bcnm.idName(run.entry.id) or 'a battlefield'
        text = string.format('On a battlefield run: %s (%s)', name, zname(goal.zoneId))
    elseif k == 'shop' then
        text = 'Shopping in ' .. zname(goal.zoneId)
    elseif k == 'sell' then
        text = 'Selling loot in ' .. zname(goal.zoneId)
    elseif k == 'ah' then
        text = 'Visiting the Auction House in ' .. zname(goal.zoneId)
    elseif k == 'craft' or k == 'workshop' then
        text = 'Crafting in ' .. zname(goal.zoneId)
    elseif k == 'gathering' then
        text = 'Gathering materials in ' .. zname(goal.zoneId)
    elseif k == 'logoff' then
        text = 'Heading off to log out'
    elseif k == 'spells' then
        text = 'Buying spells in ' .. zname(goal.zoneId)
    else
        text = string.format('%s (%s)', k, zname(goal.zoneId))
    end

    if state.travel and not here then
        text = text .. ' - on the road'
    end

    return text .. why
end

-- What the AI thinks it's doing, for a watched bot (SetBotWatchNote): goal,
-- travel, walk, party record, and its last few decisions.
local function watchNote(bot, charId, state, now)
    if not IsBotWatched(charId) or now < (state.watchNoteAt or 0) then
        return
    end

    state.watchNoteAt = now + 2

    -- Its party's camp, for the live view's map pin: the zone the leader chose
    -- and, once picked, the spot.
    if SetBotWatchCamp then
        local record = bot:getPartySize() > 1 and xi.worldbots.party.get(bot, charId, now) or nil
        if record and record.zoneId then
            local spot = record.spot
            if spot then
                SetBotWatchCamp(charId, record.zoneId, spot.x, spot.y, spot.z)
            else
                SetBotWatchCamp(charId, record.zoneId)
            end
        else
            SetBotWatchCamp(charId, 0)
        end
    end

    local parts = {}
    local okDoing, doing = pcall(doingText, bot, charId, state, now)
    table.insert(parts, 'doing=' .. (okDoing and doing or 'unknown'):gsub('|', '/'))
    local goal  = state.goal
    if goal then
        table.insert(parts, string.format('goal=%s zone=%s settled=%s spot=%s left=%ds', goal.kind, tostring(goal.zoneId), tostring(goal.settled),
            fmtPos(goal.spot), goal.untilTime and (goal.untilTime - now) or -1))
    else
        table.insert(parts, string.format('goal=none (next check in %ds)', (state.nextGoalCheckAt or 0) - now))
    end

    if state.travel then
        table.insert(parts, string.format('travel line=%s ->zone %s target=%s attempts=%s fails=%s', tostring(state.travel.lineId), tostring(state.travel.zoneId),
            fmtPos(state.travel.target), tostring(state.travel.attempts), tostring(state.travelFails or 0)))
    end

    if state.walk then
        table.insert(parts, string.format('walk %s target=%s attempts=%s best=%.0f', tostring(state.walk.purpose), fmtPos(state.walk.target),
            tostring(state.walk.attempts), state.walk.bestDist or -1))
    end

    if state.pull then
        table.insert(parts, string.format('pull mob=%s phase=%s', tostring(state.pull.mobId), tostring(state.pull.phase)))
    end

    table.insert(parts, string.format('healing=%s noPrey=%s campMoves=%s campStalls=%s', tostring(state.healing or false),
        state.noPreySince and tostring(now - state.noPreySince) .. 's' or '-', tostring(state.campMoves or 0), tostring(state.campStalls or 0)))

    local party = xi.worldbots.party.debugLine(bot, charId, now)
    if party then
        table.insert(parts, party)
    end

    for _, line in ipairs(diagRecent[charId] or {}) do
        table.insert(parts, '> ' .. line)
    end

    SetBotWatchNote(charId, table.concat(parts, ' | '))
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

-----------------------------------
-- Errand towns: where to shop, sell, use the AH, change jobs or log off - the
-- nearest town that has what's needed, not always its own nation's city
-- (Jeuno, Norg, Kazham, Selbina, Mhaura, Rabao...). Nearest counts a warp: a
-- zone with a home point crystal or survival guide is a warp away from any
-- town with a crystal (the travel planner takes it - worldbots_warp.lua).
-----------------------------------
local ERRAND_TOWNS = nil
local WARP_COST    = 2 -- walk to the crystal/guide and warp: about two zones' worth

local function errandTowns()
    if ERRAND_TOWNS == nil then
        ERRAND_TOWNS = {}
        local names =
        {
            'SOUTHERN_SAN_DORIA', 'NORTHERN_SAN_DORIA', 'PORT_SAN_DORIA',
            'BASTOK_MINES', 'BASTOK_MARKETS', 'PORT_BASTOK',
            'WINDURST_WATERS', 'WINDURST_WALLS', 'PORT_WINDURST', 'WINDURST_WOODS',
            'RULUDE_GARDENS', 'UPPER_JEUNO', 'LOWER_JEUNO', 'PORT_JEUNO',
            'NORG', 'KAZHAM', 'SELBINA', 'MHAURA', 'RABAO', 'TAVNAZIAN_SAFEHOLD',
            'AHT_URHGAN_WHITEGATE', 'AL_ZAHBI', 'NASHMAU',
        }
        for _, name in ipairs(names) do
            if xi.zone[name] then
                table.insert(ERRAND_TOWNS, xi.zone[name])
            end
        end
    end

    return ERRAND_TOWNS
end

local function townHas(zoneId, need)
    if need == 'shop' then
        return #(GetBotShops(zoneId) or {}) > 0
    elseif need == 'vendor' then
        return #(GetBotVendors(zoneId) or {}) > 0
    elseif need == 'ah' then
        return hasAuctionCounter(zoneId)
    elseif need == 'mog' then
        for _, spot in ipairs(getSocialSpots(zoneId)) do
            if spot.kind == 'mog' then
                return true
            end
        end

        return false
    end

    return true -- 'any' (or 'walk')
end

-- The nearest town with `need` ('shop', 'vendor', 'ah', 'mog' or 'any') from
-- zoneId, or 0. Its own nation's cities win a tie. 'walk': any town, nearest
-- on foot - no warps counted (a linkshell's muster: they set out walking from
-- it, and with warps every crystal town tied - PacificRim mustered in Bastok
-- Mines for Nuhn in Arrapago Reef, 2026-12-05).
local function nearestTown(bot, charId, zoneId, need)
    local walkOnly  = need == 'walk'
    local warp      = (not walkOnly) and xi.worldbots.warp or nil
    local canWarp   = warp and warp.hasPortal and warp.hasPortal(zoneId)
    -- A friendly outpost here: its nation's city is a teleport away.
    local homeTp    = warp and warp.homeTeleportZone and warp.homeTeleportZone(bot, zoneId)
    local nation    = GetBotHomeZone(bot:getNation(), zoneId)
    local best, bestCost = 0, math.huge
    local Q       = xi.worldbots.quests
    local blocked = xi.worldbots._noRouteTo and xi.worldbots._noRouteTo[charId] or {}
    local nowT    = GetSystemTime()
    for _, town in ipairs(errandTowns()) do
        if townHas(town, need) and (town == zoneId or
            ((Q == nil or Q.mayEnter == nil or Q.mayEnter(bot, town)) and (blocked[town] or 0) < nowT))
        then
            local cost
            if town == zoneId then
                cost = 0
            else
                local route = GetBotRouteNextLine(zoneId, town, charId)
                cost = route and route.hops or math.huge
                if canWarp and warp.hasPortal(town) then
                    cost = math.min(cost, WARP_COST)
                end

                if homeTp then
                    local onward = town == homeTp and 0 or (GetBotRouteNextLine(homeTp, town) or {}).hops
                    if onward then
                        cost = math.min(cost, WARP_COST + onward)
                    end
                end
            end

            -- Its own nation's city wins a tie (a hair cheaper).
            if nation ~= 0 and (town == nation or GetBotHomeZone(bot:getNation(), town) == town) then
                cost = cost - 0.1
            end

            if cost < bestCost then
                best, bestCost = town, cost
            end
        end
    end

    if best == 0 then
        return nation -- nowhere better known: its own nation, as before
    end

    return best
end

xi.worldbots.nearestTown = nearestTown

-- A town (one of the errand towns): no monsters - nothing to regroup against or
-- sneak past. (Called from worldbots_party.lua holdForParty, worldbots_travel.lua
-- and worldbots_combat before this existed - so it never held: Raubahn's
-- alliance crept across Al Zahbi a few yalms at a time, 2026-12-05.)
xi.worldbots.isTown = function(zoneId)
    for _, z in ipairs(errandTowns()) do
        if z == zoneId then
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

-- The other bots standing in the same chat circle as charId (for
-- worldbots_relations.lua: chatting together warms them).
xi.worldbots.circleMates = function(charId)
    local mates = {}
    for _, list in pairs(circles) do
        for _, circle in ipairs(list) do
            if circle.members[charId] then
                for id in pairs(circle.members) do
                    if id ~= charId then
                        table.insert(mates, id)
                    end
                end

                return mates
            end
        end
    end

    return mates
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
        state = { lastPositionSaveTime = now or GetSystemTime(), anchor = GetBotAnchor(charId) }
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

    -- On a battlefield run, or called to / on a linkshell event: its zone stays
    -- awake (Viridescent walked into Carpenters' Landing on his way to King
    -- Arthro and froze there, the zone asleep "waiting for a slot").
    if
        (state.goal and state.goal.urgent) or -- (a walk being tested: !worldbot walkto)
        (xi.worldbots.bcnm and xi.worldbots.bcnm.busy(charId)) or
        (xi.worldbots.endgame and xi.worldbots.endgame.eventOf and xi.worldbots.endgame.eventOf(charId) ~= nil)
    then
        activity, wakeAt = ACTIVITY_URGENT, 0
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

-- Errands: trips that interrupt a goal and hand it back when done. Starting
-- one keeps the goal it interrupts - all of it (a job change's jobs, an NM
-- camp's plan, a farm, an event's gathering spot) - in state.resumeGoal, and
-- a chain of errands (the AH, then a vendor, then the shops) keeps the first
-- one's. Only an endgame call replaces a goal outright (worldbots_endgame.lua).
local ERRANDS = { sell = true, shop = true, ah = true, craft = true, workshop = true }

local function keepForErrand(state, kind)
    local goal = state.goal
    if not ERRANDS[kind] or goal == nil or ERRANDS[goal.kind] or state.resumeGoal then
        return
    end
    -- (One run out already: nothing to come back to - pick afresh after.)
    if goal.settled and goal.untilTime and GetSystemTime() >= goal.untilTime then
        return
    end
    local copy = {}
    for k, v in pairs(goal) do
        copy[k] = v
    end
    state.resumeGoal = copy
end

local function setGoal(charId, state, kind, zoneId)
    keepForErrand(state, kind)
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
local STARTER_ZONE_LEVEL_CAP       = 12
local PARTY_STARTER_ZONE_LEVEL_CAP = 8 -- a party is off out of them sooner: it needs Decent Challenge..Tough prey, and they hardly have any
local starterZones = nil

-- Zones no zone line leads into, entered by a home point warp (or survival
-- guide): Tu'Lia - players reach it by the Delkfutt's Tower teleport, which
-- bots never do. The leveling picker (GetBotLevelingZones) only follows zone
-- lines, so these are added here as WARP_HOPS away: the zones reachable from
-- the warp's landing zone. Getting there is the warp itself (travel falls back
-- to warp.find when no walking route exists).
local WARP_ENTRY_ZONES =
{
    xi.zone.RUAUN_GARDENS,
    xi.zone.TAVNAZIAN_SAFEHOLD,
    xi.zone.MISAREAUX_COAST,
    xi.zone.RIVERNE_SITE_A01,
    xi.zone.RIVERNE_SITE_B01,
}
local WARP_HOPS        = 3   -- a warp in counts as this many hops of travel
local WARP_INNER_HOPS  = 2   -- zones this far on from where it lands (Ru'Aun -> Palace, Shrine)

-- GetBotLevelingZones, plus what a warp opens up. Same rows.
function xi.worldbots.levelingZones(level, zoneId, maxHops, size, charId)
    local list = GetBotLevelingZones(level, zoneId, maxHops, size, charId) or {}
    local have = {}
    for _, z in ipairs(list) do
        have[z.zoneId] = true
    end
    if maxHops < WARP_HOPS then
        return list
    end
    for _, entry in ipairs(WARP_ENTRY_ZONES) do
        if entry and not have[entry] then
            for _, z in ipairs(GetBotLevelingZones(level, entry, math.min(WARP_INNER_HOPS, maxHops - WARP_HOPS), size) or {}) do
                if not have[z.zoneId] then
                    have[z.zoneId] = true
                    z.hops = z.hops + WARP_HOPS
                    table.insert(list, z)
                end
            end
        end
    end
    return list
end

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

-- Has the bot (or its party, at the party's hunt level) outgrown this zone
-- for levelling? Only starter zones are ever outgrown.
local function outgrownZone(bot, zoneId)
    if not isStarterZone(zoneId) then
        return false
    end

    local level = xi.worldbots.party.huntLevel(bot, bot:getID(), GetSystemTime())
    local cap   = xi.worldbots.party.huntSize(bot) > 1 and PARTY_STARTER_ZONE_LEVEL_CAP or STARTER_ZONE_LEVEL_CAP
    return level >= cap
end

xi.worldbots.outgrownZone = outgrownZone

-- Zones a bot found nothing to hunt in (no camp near prey it could reach -
-- e.g. Outer Horutoto, whose level 30-44 Cardians live in a part of the zone
-- it can't get to from the entrances): charId -> zoneId -> { untilAt, level }.
-- Left out of its choices for DRY_ZONE_SEC, or until it's DRY_ZONE_LEVELS up.
local DRY_ZONE_SEC    = 2 * 60 * 60
local DRY_ZONE_LEVELS = 3
xi.worldbots.dryZones = xi.worldbots.dryZones or {}
local dryZones        = xi.worldbots.dryZones

local function markDryZone(bot, zoneId, now)
    local mine = dryZones[bot:getID()] or {}
    dryZones[bot:getID()] = mine
    mine[zoneId] = { untilAt = now + DRY_ZONE_SEC, level = bot:getMainLvl() }
end

local function isDryZone(bot, zoneId, now)
    local entry = (dryZones[bot:getID()] or {})[zoneId]
    if entry and (now >= entry.untilAt or bot:getMainLvl() >= entry.level + DRY_ZONE_LEVELS) then
        dryZones[bot:getID()][zoneId] = nil
        entry = nil
    end

    return entry ~= nil
end

-- Prime Lv 72-75 merit party camps (ToAU Colibri/Mamool/Imps, Sky, Bibiki,
-- Boyahda). Favoured by high-level parties (and boosted further during the
-- Conquest & Merit Push world event).
local PRIME_MERIT_ZONES =
{
    [xi.zone.BHAFLAU_THICKETS]      = 1.85,
    [xi.zone.WAJAOM_WOODLANDS]      = 1.75,
    [xi.zone.CAEDARVA_MIRE]         = 1.70,
    [xi.zone.MOUNT_ZHAYOLM]         = 1.55,
    [xi.zone.BIBIKI_BAY]            = 1.45,
    [xi.zone.RUAUN_GARDENS]         = 1.45,
    [xi.zone.THE_SHRINE_OF_RUAVITAU] = 1.45,
    [xi.zone.THE_BOYAHDA_TREE]      = 1.30,
}

local function levelingOptions(bot, zoneId, maxHops)
    local now   = GetSystemTime()
    local level = xi.worldbots.party.huntLevel(bot, bot:getID(), now)
    local size  = xi.worldbots.party.huntSize(bot)
    local tier  = levelTier(level)
    local ready = xi.worldbots.party.readiness(bot, bot:getID(), now)
    local decay, dangerWeight
    if size > 1 then
        maxHops      = maxHops or math.max(tier.maxHops, PARTY_MIN_HOPS + math.floor(2 * ready + 0.5))
        if level >= 72 then
            maxHops = math.max(maxHops, 8) -- let Lv 72-75 merit parties reach ToAU & Sky camps
        end
        decay        = PARTY_HOP_DECAY + PARTY_HOP_READY * ready
        dangerWeight = tier.dangerWeight * (1 - READY_DANGER_PARTY * ready)
    else
        maxHops      = maxHops or tier.maxHops
        decay        = ZONE_HOP_DECAY + ZONE_HOP_READY * ready
        -- Solo, much stricter (2026-11-26: a lone 72-75 DRK hunted Xarcabard,
        -- Ru'Aun and the Shrine - 386 deaths, 75 -> 72): danger counts
        -- SOLO_DANGER_FACTOR times over, however well geared.
        dangerWeight = tier.dangerWeight * SOLO_DANGER_FACTOR
    end

    local crowd = {}
    for _, z in ipairs(GetBotAwakeZones()) do
        crowd[z.zoneId] = z.bots
    end

    local mem          = xi.worldbots.memory
    local byZone, list = {}, {}
    local treasure     = xi.worldbots.campaign and xi.worldbots.campaign.partyHuntsTreasure(bot)
    local evMeritBias  = (xi.worldbots.events and xi.worldbots.events.mod) and xi.worldbots.events.mod('meritBias', 1.0) or 1.0
    for _, z in ipairs(xi.worldbots.levelingZones(level, zoneId, maxHops, size, bot:getID())) do
        -- Experience: skip zones (or trips) that keep killing it.
        local avoided =
            mem.avoid(bot, mem.ZONE, z.zoneId, now) or
            (z.zoneId ~= zoneId and mem.avoid(bot, mem.ROUTE, z.zoneId, now)) or
            -- (a zone behind a mission gate it hasn't passed: worldbots_quests.lua)
            (xi.worldbots.quests and not xi.worldbots.quests.mayEnter(bot, z.zoneId))

        -- Outgrown: starter zones are off the list from STARTER_ZONE_LEVEL_CAP
        -- (PARTY_STARTER_ZONE_LEVEL_CAP for a party).
        local outgrown = isStarterZone(z.zoneId) and level >= (size > 1 and PARTY_STARTER_ZONE_LEVEL_CAP or STARTER_ZONE_LEVEL_CAP)

        if z.suitable >= GOAL_MIN_SUITABLE and not avoided and not outgrown and not isDryZone(bot, z.zoneId, now) then
            local safety  = z.suitable / (z.suitable + dangerWeight * (z.dangerous or 0))
            local quality = math.min(z.value or z.suitable, ZONE_QUALITY_CAP * math.max(1, size)) * safety * safety
            local bots    = crowd[z.zoneId] or 0
            if z.zoneId == zoneId then
                bots = math.max(0, bots - 1) -- not counting itself
            end

            local meritMult = (level >= 72) and PRIME_MERIT_ZONES[z.zoneId] or nil
            local effHops   = (meritMult and size >= 2) and math.min(z.hops, 3) or z.hops
            local utility   = quality * decay ^ effHops / (1 + math.max(0, bots - ZONE_CROWD_BOTS) / ZONE_CROWD_BOTS)

            -- ...and lean towards what has worked, away from what has hurt.
            utility = utility * mem.trust(bot, mem.ZONE, z.zoneId, now)
            if z.zoneId ~= zoneId then
                utility = utility * mem.trust(bot, mem.ROUTE, z.zoneId, now)
            end

            -- Dedicated Lv 72-75 merit camps (ToAU Colibri/Mamool/Imps, Sky, Bibiki).
            if meritMult then
                local partyScale = size >= 2 and meritMult or (1 + (meritMult - 1) * 0.4)
                utility = utility * partyScale * evMeritBias
            end

            -- A treasure hunt wants zones that drop caskets (worldbots_campaign.lua).
            local factor = treasure and not xi.worldbots.campaign.hasCaskets(z.zoneId) and xi.worldbots.campaign.CASKET_ZONE_BIAS or 1
            utility = utility * factor
            quality = quality * factor -- so a casketless zone isn't 'good enough' to stay in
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
        -- A camp that's paying (good EXP/hour, nobody dying) is kept while it
        -- still suits them: moving on costs the walk there and back.
        if here and here.safe and xi.worldbots.party.campPaying(bot, bot:getID(), GetSystemTime()) then
            return zoneId
        end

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

    -- Solo: only a safe zone, when there's one at all.
    local solo, anySafe = bot:getPartySize() <= 1, false
    for _, option in ipairs(list) do
        anySafe = anySafe or option.safe
    end

    local best, bestScore = nil, 0
    for _, option in ipairs(list) do
        if solo and anySafe and not option.safe then
            goto nextOption
        end
        do
            local score = option.utility * math.randomFloat(1 - ZONE_JITTER, 1 + ZONE_JITTER)
            if score > bestScore then
                best, bestScore = option, score
            end
        end
        ::nextOption::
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

local resumeAfterErrand -- (below: an errand's end hands back the goal it interrupted)

local function pickGoal(bot, charId, state, zoneId)
    -- A tester (worldbots_testers.lua): no goals of its own - it waits for a
    -- test command.
    if xi.worldbots.testers and xi.worldbots.testers.hold(bot, charId, state, zoneId) then
        return true
    end

    -- On a linkshell event: the event says where it goes (worldbots_endgame.lua
    -- prepare / launch / regroup) - nothing of its own meanwhile; it waits here.
    -- (Viridescent, organising GrandCompass's Charybdis, picked "train in
    -- Ifrit's Cauldron" every time its wait ran out - as party leader, the
    -- whole party's destination - and Zack, the healer, chased it back and
    -- forth for forty minutes until the event was called off.)
    -- (Not one still to change jobs: that trip is its goal - Gentiana sat in
    -- Yughott Grotto on RNG, waited there, while the rest went for Charybdis.)
    if xi.worldbots.endgame and xi.worldbots.endgame.inEvent and xi.worldbots.endgame.inEvent(charId) and
       not (xi.worldbots.endgame.needsJob and xi.worldbots.endgame.needsJob(charId)) then
        setGoal(charId, state, 'stay', zoneId)
        state.goal.settled   = true
        state.goal.untilTime = GetSystemTime() + 30
        return true
    end

    -- Made with '!worldbot populate <n> here': level where the GM stood.
    local here = GetServerVariable('WB_HERE_' .. charId)
    if here > 0 then
        SetServerVariable('WB_HERE_' .. charId, 0)
        setGoal(charId, state, 'level', here)
        return true
    end

    -- Merit points to spend (level 75; worldbots_merits.lua).
    if xi.worldbots.merits then
        xi.worldbots.merits.spend(bot, charId, state, GetSystemTime())
    end

    -- A Blue Mage sets its best learned spells (worldbots_blue.lua).
    if xi.worldbots.blue then
        xi.worldbots.blue.plan(bot, charId, state, GetSystemTime())
    end

    -- Time for a job change (career unlocked, subjob to level or swap)? Head
    -- home to the Mog House first (worldbots_jobs.lua).
    if
        GetSystemTime() >= (state.jobsRetryAt or 0) and
        not xi.worldbots.party.holdsTogether(bot, charId, GetSystemTime())
    then
        local want = xi.worldbots.jobs.plan(bot, charId, state)
        if want then
            local home = nearestTown(bot, charId, zoneId, 'mog') -- a Mog House to change in
            if home ~= 0 then
                -- A job change means leaving (or, as leader, ending) the party.
                local record = xi.worldbots.party.get(bot, charId, GetSystemTime())
                if record and record.leaderId == charId then
                    xi.worldbots.party.leaderLeaves(record, GetSystemTime(), 'to change jobs')
                elseif record then
                    xi.worldbots.log.leftParty(bot, 'to change jobs', math.floor((GetSystemTime() - (record.formedAt or GetSystemTime())) / 60))
                    LeaveBotParty(charId)
                end

                xi.worldbots.party.stopSeeking(charId)
                setGoal(charId, state, 'jobs', home)
                state.goal.jobs = want
                return true
            end
        end
    end

    -- If this bot is on a live linkshell event and still needs to change jobs
    -- (so it skipped the stay block above), never let normal errands (shops,
    -- ninja tools, AH, gathering, campaigns) hijack it away from mustering.
    if xi.worldbots.endgame and xi.worldbots.endgame.inEvent and xi.worldbots.endgame.inEvent(charId) then
        setGoal(charId, state, 'stay', zoneId)
        state.goal.settled   = true
        state.goal.untilTime = GetSystemTime() + 15
        return true
    end

    -- An errand that ended without handing back the goal it interrupted
    -- (dropped part-way, or a job change on the way): that goal, not a new one.
    if state.resumeGoal then
        resumeAfterErrand(charId, state)
        return true
    end

    local inParty = bot:getPartySize() > 1

    local now = GetSystemTime()

    -- Spells first: a caster missing spells it could cast goes straight to the
    -- magic shops - its biggest upgrade (worldbots_shop.lua).
    if not inParty then
        local spellZone = xi.worldbots.shop.wantsScrollTrip(bot, charId, state, now)
        if spellZone and (spellZone == zoneId or GetBotRouteNextLine(zoneId, spellZone, charId) ~= nil) then
            xi.worldbots.shop.startScrollTrip(bot, state, now)
            xi.worldbots.log.spellShopping(bot, GetBotZoneName(spellZone), #xi.worldbots.shop.missingScrolls(charId), false)
            setGoal(charId, state, 'shop', spellZone)
            return true
        end

        -- A ninja low on Shihei: to a Curio Vendor Moogle for a toolbag
        -- (worldbots_shop.lua).
        local toolZone = xi.worldbots.shop.wantsToolTrip and xi.worldbots.shop.wantsToolTrip(bot, charId, state, now)
        if toolZone and toolZone ~= zoneId then
            xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'travel', 'goal_tools',
                string.format('%s headed to %s for ninja tools', bot:getName(), GetBotZoneName(toolZone)), { zone_id = toolZone })
            setGoal(charId, state, 'shop', toolZone)
            return true
        end

        -- Holding an abjuration + cursed armor: head to Northern San d'Oria Cathedral to uncurse it.
        local uncurseZone = xi.worldbots.gear and xi.worldbots.gear.wantsUncurseTrip and xi.worldbots.gear.wantsUncurseTrip(bot, charId, state, now)
        if uncurseZone and uncurseZone ~= zoneId then
            setGoal(charId, state, 'home', uncurseZone)
            return true
        end

        -- Holding a Promyvion ENM Vision/Image: head to Ru'Lude Gardens to trade it to Venessa.
        local enmTradeZone = xi.worldbots.gear and xi.worldbots.gear.wantsEnmTradeTrip and xi.worldbots.gear.wantsEnmTradeTrip(bot, charId, state, now)
        if enmTradeZone and enmTradeZone ~= zoneId then
            setGoal(charId, state, 'home', enmTradeZone)
            return true
        end
    end

    -- Seals saved up and a fight worth having: organise a battlefield run
    -- (worldbots_bcnm.lua).
    if not inParty and xi.worldbots.bcnm and xi.worldbots.bcnm.consider(bot, charId, state, now) then
        return true
    end

    -- Lv 75 endgame LS member with Sky or Sea access: proactively farm missing
    -- pop triggers outside raid windows into the LS Pop Vault.
    if not inParty and xi.worldbots.endgame then
        if xi.worldbots.endgame.skyFarmConsider and xi.worldbots.endgame.skyFarmConsider(bot, charId, state, now) then
            return true
        end
        if xi.worldbots.endgame.seaFarmConsider and xi.worldbots.endgame.seaFarmConsider(bot, charId, state, now) then
            return true
        end
    end

    -- HELM (Mining/Logging/Harvesting/Excavation), Chocobo License, and Chocobo
    -- Digging driven by live crafter demand (worldbots_gather.lua).
    if xi.worldbots.gather == nil then
        pcall(require, 'scripts/globals/worldbots_gather')
    end
    if xi.worldbots.fish == nil then
        pcall(require, 'scripts/globals/worldbots_fish')
    end
    if not inParty and xi.worldbots.gather and xi.worldbots.gather.consider then
        local gGoal = xi.worldbots.gather.consider(bot, charId, state, now, zoneId)
        if gGoal then
            setGoal(charId, state, gGoal.kind, gGoal.zoneId)
            if state.goal then
                state.goal.mode     = gGoal.mode
                state.goal.helmType = gGoal.helmType
                state.goal.itemId   = gGoal.itemId
                state.goal.points   = gGoal.points
            end
            return true
        end
    end
    if not inParty and xi.worldbots.fish and xi.worldbots.fish.consider then
        local fGoal = xi.worldbots.fish.consider(bot, charId, state, now, zoneId)
        if fGoal then
            setGoal(charId, state, fGoal.kind, fGoal.zoneId)
            if state.goal then
                state.goal.spot    = fGoal.spot
                state.goal.catches = fGoal.catches
            end
            return true
        end
    end

    -- Gil to spend and a few levels since the last shopping trip: go shopping
    -- in the nearest town with shops (worldbots_shop.lua).
    if not inParty and xi.worldbots.shop.wantsTrip(bot, state, now) then
        local home = nearestTown(bot, charId, zoneId, 'shop')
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
        if target and (target == zoneId or GetBotRouteNextLine(zoneId, target, charId) ~= nil) then
            setGoal(charId, state, 'ah', target)
            return true
        end
    end

    -- A Puppetmaster's refit at Shamarhaan in Bastok Markets: a new role for
    -- its automaton, or a new tier of attachments (worldbots_pets.lua). Gear
    -- upkeep for a PUP - ahead of a campaign, like the shopping above.
    if not inParty and xi.worldbots.pets and xi.worldbots.pets.wantsWorkshop and xi.worldbots.pets.wantsWorkshop(bot, charId, state, now) then
        local target = xi.worldbots.pets.workshopSpot().zoneId
        if target == zoneId or GetBotRouteNextLine(zoneId, target, charId) ~= nil then
            setGoal(charId, state, 'workshop', target)
            return true
        end

        state.workshopAt = now + 30 * 60 -- no way there from here right now
    end

    -- A campaign (set by its sponsor, a vote or a GM) decides from here on:
    -- its big goal until it's done (worldbots_campaign.lua). Gear upkeep -
    -- spells, shopping, the Auction House, a PUP's refit, above - still comes first; the
    -- detours below (crafting, NM camps, city visits) don't.
    -- A job unlock or quest weapon skill due (real unlocks on,
    -- worldbots_quests.lua): ahead of any campaign - it's what the campaign's
    -- job needs.
    if not inParty and xi.worldbots.quests and xi.worldbots.quests.unlockFirst and
        xi.worldbots.quests.unlockFirst(bot, charId, state, zoneId, now)
    then
        return true
    end

    if xi.worldbots.campaign then
        local decided = xi.worldbots.campaign.pickGoal(bot, charId, state, zoneId)
        if decided ~= nil then
            return decided
        end
    end

    -- No campaign, no party, no linkshell call: a quest or mission worth the
    -- trip (worldbots_quests.lua - a spell it lacks before a little gil).
    if not inParty and xi.worldbots.quests and xi.worldbots.quests.consider(bot, charId, state, zoneId, now) then
        return true
    end

    -- A gathering about to start (worldbots_social.lua): a linkshell meeting
    -- or the Jeuno social - if it wants to go and can get there.
    if not inParty and not xi.worldbots.hire.isHired(state) and xi.worldbots.social.gatheringsFor then
        for _, g in ipairs(xi.worldbots.social.gatheringsFor(bot, charId, now)) do
            if
                (g.zoneId == zoneId or GetBotRouteNextLine(zoneId, g.zoneId, charId) ~= nil) and
                xi.worldbots.social.wantsGathering(bot, charId, state, g)
            then
                local spots = getSocialSpots(g.zoneId)
                local spot  = nil
                for _, s in ipairs(spots) do
                    if s.kind == 'ah' then
                        spot = s
                        break
                    end
                end
                spot = spot or spots[1]
                if spot then
                    g.spot = { x = spot.x, y = spot.y, z = spot.z }
                    setGoal(charId, state, 'gathering', g.zoneId)
                    state.gathering = g
                    return true
                end
            end
        end
    end

    -- A crafter's crafting session, about an eighth of its time (worldbots_craft.lua).
    if not inParty and xi.worldbots.craft and xi.worldbots.craft.wantsSession(bot, charId, state, now) then
        local target = xi.worldbots.craft.zoneFor(bot, zoneId)
        if target and target ~= 0 and (target == zoneId or GetBotRouteNextLine(zoneId, target, charId) ~= nil) then
            state.craftMovedOn = nil -- a fresh session may move on once
            setGoal(charId, state, 'craft', target)
            -- (Off the party list for the trip: Misaki and Firebrand were
            -- recruited on the way and never got there.)
            xi.worldbots.party.stopSeeking(charId)
            return true
        end
    end

    -- An NM nearby drops an upgrade it can get: camp it (worldbots_nm.lua).
    if xi.worldbots.nm.maybeCamp(bot, charId, state, now) then
        return true
    end

    -- City visits are for bots with a few levels behind them - a fresh
    -- character just levels.
    local homeChance = (xi.worldbots.capped and xi.worldbots.capped.is(bot)) and xi.worldbots.capped.HOME_CHANCE or levelTier(bot:getMainLvl()).homeChance
    if not inParty and math.random() < homeChance then
        local home = nearestTown(bot, charId, zoneId, 'any')
        if home ~= 0 then
            setGoal(charId, state, 'home', home)
            return true
        end
    end

    -- A party leader back from a death or an unstuck warp: the party is
    -- waiting in its camp zone - go back to it, not somewhere new.
    if inParty then
        local camp = xi.worldbots.party.campToReturnTo(bot, charId, now)
        if camp then
            diag(charId, 'back to the party camp in zone %d', camp)
            setGoal(charId, state, 'level', camp)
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

    -- A wait somewhere in particular (an endgame team gathering at its NM).
    if state.goal.kind == 'stay' and state.goal.spot then
        return state.goal.spot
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

-- flat: judge by horizontal distance (a zone line: its trigger point can sit
-- well above the ground - West Ronfaure's to La Theine is ~10 yalms up - and
-- the engine's own check ignores height too), as long as the height is within
-- ZONE_LINE_REACH_HEIGHT.
local function walkStep(charId, state, plan, now, currentPos, moving, reach, flat)
    if moving then
        state.walking     = true
        state.walkOrderAt = nil
        return nil
    end

    local dist = distance(currentPos, plan.target)
    if flat and math.abs(currentPos.y - plan.target.y) <= ZONE_LINE_REACH_HEIGHT then
        dist = horizontalDistance(currentPos, plan.target)
    end

    if dist <= reach then
        return 'arrived'
    end

    state.walking = false

    if state.walkOrderAt and now < state.walkOrderAt + WALK_START_GRACE_SEC then
        return nil
    end

    -- Progress is getting closer - or covering ground since the last check: a
    -- route that goes the long way round (Palborough Mines' corridors run
    -- away from the Waughroon exit for minutes) pauses at corners while no
    -- nearer than its best, and each pause counted as a stall - three and it
    -- was warped home, every time. Truly wedged bots (shuffling in a pocket)
    -- are caught by wedgedCheck / strandedCheck.
    local covered = plan.checkPos == nil or distance(currentPos, plan.checkPos) > WALK_PROGRESS_YALMS
    plan.checkPos = { x = currentPos.x, y = currentPos.y, z = currentPos.z }
    if dist < plan.bestDist - 1 then
        plan.bestDist = dist
        plan.attempts = 0
    elseif covered and (plan.detourPauses or 0) < WALK_MAX_DETOUR_PAUSES then
        plan.detourPauses = (plan.detourPauses or 0) + 1
        plan.attempts     = 0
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

-- Stuck where it can't walk out (a pocket of the navmesh it dropped or chased
-- a monster into, wedged on scenery): back onto the path near the closest
-- zone line in this zone - still in the zone, still with its party - rather
-- than a home point warp and the long walk back. Twice inside
-- LOCAL_UNSTICK_SEC: the home point after all. True = moved.
local LOCAL_UNSTICK_SEC = 10 * 60
local function unstickInZone(bot, charId, state, now, kind)
    if now < (state.localUnstuckAt or 0) + LOCAL_UNSTICK_SEC then
        return false
    end

    local here = { x = bot:getXPos(), y = bot:getYPos(), z = bot:getZPos() }
    local best, bestDist = nil, math.huge
    for _, line in ipairs(GetBotZoneLines(bot:getZoneID()) or {}) do
        local d = horizontalDistance(here, line)
        if d > 15 and d < bestDist then
            best, bestDist = line, d
        end
    end

    if best == nil then
        return false
    end

    local zone = bot:getZone()
    local spot = zone and zone:getRandomNavmeshPoint({ x = best.x, y = best.y, z = best.z }, 8) or best
    state.localUnstuckAt = now
    state.goal, state.travel, state.walk = nil, nil, nil
    state.wedged, state.linger = nil, nil
    clearMovement(state)
    bot:setPos(spot.x, spot.y, spot.z, bot:getRotPos())
    diag(charId, '%s - moved back to the path by zone line %d', kind, best.id)
    xi.worldbots.log.event(bot, xi.worldbots.log.DETAIL, 'travel', 'unstuck_local',
        string.format('%s got stuck in %s and found their way back to the path', bot:getName(), GetBotZoneName(bot:getZoneID())),
        { zone = GetBotZoneName(bot:getZoneID()), kind = kind, x = math.floor(here.x), y = math.floor(here.y), z = math.floor(here.z) })
    return true
end

-- Wedged on the way somewhere it has a navmesh route to: past the snag,
-- onto the route a few corners on. A ledge or step the mesh joins up but the
-- walker can't get over - Bhaflau Thickets' drop just inside the Al Zahbi
-- gate (372, -12, -8) wedged Ayame, Jihl and Cindy, leading Elysium's Dea
-- alliance, and the home warp scattered all 18 back to Bastok, 2026-12-05.
-- At most HOP.MAX in HOP.WINDOW_SEC; past that the usual rescues. (A field,
-- not locals: this file's main chunk is at Lua's 200-local limit.)
xi.worldbots._hop = { ALONG_YALMS = 12, MAX = 8, WINDOW_SEC = 10 * 60 }
xi.worldbots._hop.past = function(bot, charId, state, now, here, target)
    local HOP = xi.worldbots._hop
    if target == nil or GetBotNavRoute == nil then
        return false
    end
    local h = state.hops
    if h == nil or now > h.since + HOP.WINDOW_SEC then
        h = { since = now, n = 0 }
        state.hops = h
    end
    if h.n >= HOP.MAX then
        return false
    end
    local r = GetBotNavRoute(bot:getZoneID(), here.x, here.y, here.z, target.x, target.y, target.z)
    local route = r and r.route
    if route == nil or #route < 2 then
        return false
    end
    -- The first corner at least HOP.ALONG_YALMS along the route (else its end).
    local along, prev, to = 0, here, nil
    for _, c in ipairs(route) do
        along = along + distance(prev, c)
        prev  = c
        if along >= HOP.ALONG_YALMS then
            to = c
            break
        end
    end
    to = to or route[#route]
    if distance(here, to) < 3 then
        return false
    end
    h.n = h.n + 1
    state.wedged = nil
    clearMovement(state)
    bot:setPos(to.x, to.y, to.z, bot:getRotPos())
    diag(charId, 'wedged - hopped along its route to %s', fmtPos(to))
    xi.worldbots.log.event(bot, xi.worldbots.log.DETAIL, 'travel', 'unstuck_hop',
        string.format('%s got stuck on the way in %s and got past it', bot:getName(), GetBotZoneName(bot:getZoneID())),
        { zone = GetBotZoneName(bot:getZoneID()), x = math.floor(here.x), y = math.floor(here.y), z = math.floor(here.z) })
    return true
end

-- A walk of any kind stalled here. Stalling again and again in the same
-- spot means the bot is wedged somewhere the navmesh can't lead it out of - a
-- hollow it dropped into, scenery - and no new goal will help: warp home, as
-- a stuck player would. True = warped (the entity is gone).
local function wedgedCheck(charId, state, now, currentPos, target)
    local w = state.wedged
    if w == nil or now > w.since + WEDGED_WINDOW_SEC or distance(currentPos, w.pos) > WEDGED_YALMS then
        state.wedged = { pos = { x = currentPos.x, y = currentPos.y, z = currentPos.z }, since = now, stalls = 1 }
        return false
    end

    w.stalls = w.stalls + 1
    diag(charId, 'stalled %d times near %s', w.stalls, fmtPos(w.pos))
    if w.stalls < WEDGED_STALLS then
        return false
    end

    state.wedged = nil
    local home   = GetBotHomePoint(charId)
    local bot    = GetPlayerByID(charId)
    if bot and xi.worldbots._hop.past(bot, charId, state, now, currentPos, target) then
        return false -- (still here, walking on)
    end
    if bot and unstickInZone(bot, charId, state, now, 'wedged') then
        return true
    end

    if home == nil or bot == nil then
        return false
    end

    diag(charId, 'wedged - warping to home point')
    xi.worldbots.log.unstuck(bot, GetBotZoneName(bot:getZoneID()), 'wedged')
    state.goal, state.travel, state.walk = nil, nil, nil
    xi.worldbots.teleportBot(charId, home.x, home.y, home.z, 0, home.zoneId)
    return true
end

-- In a party, a caster missing spells it could cast leaves to buy them: new
-- spells are worth more than staying (a Black Mage without its next nuke, a
-- White Mage without its next Cure), and it finds another party after.
-- Members go with one missing spell of their main job's core kind, or two of
-- anything; a leader only for three or more (it breaks up the whole party).
-- Never mid-fight. Checked every SPELL_ERRAND_CHECK_SEC.
local SPELL_ERRAND_CHECK_SEC = 60
local CORE_CASTERS           = { [xi.job.WHM] = true, [xi.job.BLM] = true, [xi.job.RDM] = true, [xi.job.SCH] = true }

local function spellErrand(bot, charId, state, now)
    if
        now < (state.spellErrandAt or 0) or
        bot:getPartySize() <= 1 or
        bot:isEngaged() or
        xi.worldbots.hire.isHired(state) or
        (state.goal and state.goal.kind == 'shop')
    then
        return false
    end

    state.spellErrandAt = now + SPELL_ERRAND_CHECK_SEC

    local zoneId    = bot:getZoneID()
    local spellZone = xi.worldbots.shop.wantsScrollTrip(bot, charId, state, now)
    if spellZone == nil or (spellZone ~= zoneId and GetBotRouteNextLine(zoneId, spellZone, charId) == nil) then
        return false
    end

    local record = xi.worldbots.party.get(bot, charId, now)
    if record == nil or xi.worldbots.party.pullingMob(bot, charId, now) then
        return false
    end

    -- A party that's going well holds together (worldbots_party.lua): the
    -- spells can wait until it ends.
    if xi.worldbots.party.holdsTogether(bot, charId, now) then
        return false
    end

    -- Nobody in the party fighting.
    for _, id in ipairs(record.members) do
        local m = GetPlayerByID(id)
        if m and m:isEngaged() then
            return false
        end
    end

    local missing = #xi.worldbots.shop.missingScrolls(charId)
    local leader  = record.leaderId == charId
    local needed  = leader and 3 or (CORE_CASTERS[bot:getMainJob()] and 1 or 2)
    if missing < needed then
        state.nextScrollTripAt = now + 20 * 60 -- not worth leaving for yet
        return false
    end

    if leader then
        xi.worldbots.party.leaderLeaves(record, now, 'to buy spells')
    else
        xi.worldbots.log.leftParty(bot, 'to buy spells', math.floor((now - (record.formedAt or now)) / 60))
        LeaveBotParty(charId)
    end

    xi.worldbots.party.stopSeeking(charId)
    xi.worldbots.shop.startScrollTrip(bot, state, now)
    xi.worldbots.log.spellShopping(bot, GetBotZoneName(spellZone), missing, true)
    clearMovement(state)
    setGoal(charId, state, 'shop', spellZone)
    diag(charId, 'left the party to buy %d spell(s) in zone %d', missing, spellZone)
    return true
end

-- A bot that hasn't left one small area in a while: is it somewhere it can't
-- walk out of at all (no navmesh route to any zone line)? Then no goal it
-- picks will ever get it out - it just keeps settling where it stands - so
-- warp home. True = warped (the entity is gone).
local function strandedCheck(bot, charId, state, now, currentPos)
    local linger = state.linger
    if linger == nil or distance(currentPos, linger.pos) > LINGER_YALMS then
        state.linger = { pos = { x = currentPos.x, y = currentPos.y, z = currentPos.z }, since = now }
        return false
    end

    if now < linger.since + LINGER_CHECK_SEC or now < (linger.checkAt or 0) then
        return false
    end

    linger.checkAt = now + LINGER_RECHECK_SEC
    if not IsBotStranded(charId) then
        return false
    end

    if unstickInZone(bot, charId, state, now, 'stranded') then
        return true
    end

    local home = GetBotHomePoint(charId)
    if home == nil then
        return false
    end

    diag(charId, 'stranded (no route to any zone line) - warping to home point')
    xi.worldbots.log.unstuck(bot, GetBotZoneName(bot:getZoneID()), 'stranded')
    state.linger, state.wedged = nil, nil
    state.goal, state.travel, state.walk = nil, nil, nil
    xi.worldbots.teleportBot(charId, home.x, home.y, home.z, 0, home.zoneId)
    return true
end

-- Returns true if the bot zoned out (its entity is gone - don't touch it).
local function travelStep(charId, state, now, currentPos, moving)
    local travel = state.travel
    local result = walkStep(charId, state, travel, now, currentPos, moving, ZONE_LINE_REACH_YALMS, true)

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

    -- Stalled on the way to a zone line the navmesh says it can reach: a
    -- ledge or stair the walker can't take - over it at once, not after
    -- three stalls (the first drops the goal: Hugo, bound for Whitegate,
    -- stuck at Port Bastok's stair up to Alib-Mufalib at (-120, 4, -37) and
    -- turned back to Bastok Markets - every bot did, 2026-12-05).
    if result == 'stuck' then
        local bot = GetPlayerByID(charId)
        if bot and xi.worldbots._hop.past(bot, charId, state, now, currentPos, travel.target) then
            -- (clearMovement dropped the travel: picked up again from here)
            return false
        end
    end

    if result == 'stuck' then
        diag(charId, 'could not reach zone line %d - dropping goal', travel.lineId)
        if wedgedCheck(charId, state, now, currentPos, travel.target) then
            return true
        end
        if state.travel == nil then
            return false -- (hopped past a snag: the walk starts over from there)
        end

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
resumeAfterErrand = function(charId, state)
    local resume = state.resumeGoal
    state.resumeGoal = nil
    if resume then
        setGoal(charId, state, resume.kind, resume.zoneId)
        for k, v in pairs(resume) do
            state.goal[k] = v
        end
        state.goal.settled = false -- (walk back to it)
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

    if result == 'stuck' and wedgedCheck(charId, state, now, currentPos, walk.target) then
        return true
    end
    if result == 'stuck' and state.walk == nil then
        return -- (hopped past a snag: the walk starts over from there)
    end

    if result == 'arrived' or result == 'stuck' then
        state.walk = nil

        -- Errands: set the home point / sell loot, then carry on with the goal.
        if walk.purpose == 'warpstock' then
            xi.worldbots.warp.stockUp(bot, walk.spot)
            return
        end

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
            if ClearOutBotStorage then
                ClearOutBotStorage(charId, true) -- at home: the Safe and Storage too
            end
            StowBotKeepers(charId, 0, true) -- inside the Mog House: currency and keepsakes into the Safe
            local want = state.goal and state.goal.jobs
            if want and xi.worldbots.jobs.apply(charId, want) then
                diag(charId, 'changed jobs to %d/%d', want.main, want.sub)
                state.jobChange = { fromMain = want.fromMain, at = now } -- (jobs.plan: no flipping straight back)

                -- New job: new spells, new stand-off range, new gear sets -
                -- and its job's weapon, out of the Safe if that's where it is.
                xi.worldbots.magic.refresh(bot, charId, state, now, true)
                xi.worldbots.gear.arm(bot, charId, true)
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

            -- In town anyway: on to a vendor with whatever the AH didn't take -
            -- vendor loot, crystals past its reserve, its sponsor's junk the AH
            -- set aside. (Bots partied most of the time never took a selling trip,
            -- so their bags filled up.)
            local zoneId = bot:getZoneID()
            if GetBotSellableValue(charId) > 0 and #GetBotVendors(zoneId) > 0 then
                diag(charId, 'AH done - on to a vendor to sell the rest')
                setGoal(charId, state, 'sell', zoneId) -- (the goal it interrupted stays kept)
            end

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
            if ClearOutBotStorage then
                ClearOutBotStorage(charId, true)
            end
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
            -- Its sponsor's junk first: onto the AH, or set aside for the vendors next.
            local junkListed = xi.worldbots.ah.sortJunk(bot, charId, now)
            if junkListed > 0 then
                diag(charId, 'AH: listed %d of its sponsor\'s junk', junkListed)
            end

            local scrolls = xi.worldbots.ah.buyScrolls(bot, charId, state)
            xi.worldbots.shop.setAsideForScrolls(bot, charId, bot:getZoneID()) -- for the vendors' spells
            local bought  = xi.worldbots.ah.buyUpgrades(bot, charId, state)
            diag(charId, 'AH: bought %d scroll(s) and %d upgrade(s) before the vendors', scrolls, bought)

            state.shopAHDone = nil
            if not xi.worldbots.shop.begin(bot, charId, state, now, bot:getZoneID()) then
                xi.worldbots.shop.finish(bot, charId, state, now)
                resumeAfterErrand(charId, state)
            end

            return
        end

        if walk.purpose == 'quest' then
            xi.worldbots.quests.arrived(bot, charId, state, now, bot:getZoneID())
            return
        end

        if walk.purpose == 'workshop' then
            xi.worldbots.pets.workshop(bot, charId, state, now)
            state.workshopDone = true
            return
        end

        if walk.purpose == 'craft' then
            xi.worldbots.craft.arrived(bot, charId, state, now)
            if not xi.worldbots.craft.next(bot, charId, state, now) then
                xi.worldbots.craft.finish(bot, charId, state, now)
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

        -- Couldn't get to its levelling camp (up a cliff, on a ledge the
        -- navmesh can't reach): don't settle short of it and keep it as the
        -- camp - every mob around would be "too far from camp" and the bot
        -- would stand there for good. Pick another camp from here (only ones
        -- with a walkable route, GetBotHuntSpot); after a few, rethink the zone.
        local goal = state.goal
        if
            result == 'stuck' and walk.purpose == nil and goal and goal.kind == 'level' and not goal.settled and goal.spot and
            distance(currentPos, walk.target) > CAMP_UNREACHED_YALMS
        then
            state.campStalls = (state.campStalls or 0) + 1
            diag(charId, 'could not reach camp (%.1f, %.1f, %.1f) - stall %d', walk.target.x, walk.target.y, walk.target.z, state.campStalls)
            goal.spot = nil

            if state.campStalls >= CAMP_MAX_STALLS then
                state.campStalls = 0
                state.goal       = nil
            end

            return
        end

        state.campStalls = 0

        -- A gathering point (an endgame team at its NM) far off still: walk on,
        -- don't settle. The way can lead away from it first - Zack's group,
        -- bound for Charybdis, settled on the grotto's central floor, the path
        -- there looping east round by the Gold Beastcoin door. A few tries.
        if
            result == 'stuck' and walk.purpose == nil and goal and goal.kind == 'stay' and not goal.settled and goal.reachSpot and
            distance(currentPos, walk.target) > CAMP_UNREACHED_YALMS
        then
            state.stayStalls = (state.stayStalls or 0) + 1
            diag(charId, 'short of its gathering point (%.1f, %.1f, %.1f) - stall %d', walk.target.x, walk.target.y, walk.target.z, state.stayStalls)
            if state.stayStalls < 6 then
                return
            end
        end
        state.stayStalls = nil

        -- Settle wherever it got to - a stuck walk usually ends close enough.
        diag(charId, 'settled at (%.1f, %.1f, %.1f)', currentPos.x, currentPos.y, currentPos.z)
        setAnchor(charId, state, currentPos)

        if walk.purpose == 'chat' then
            bot:lookAt(walk.circle.center)
            state.chat = { circle = walk.circle, untilTime = walk.chatUntil or (now + math.random(CHAT_MIN_SEC, CHAT_MAX_SEC)) }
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
        -- (Not a pure caster resting its MP in a party: its tank takes the mob
        -- off it - engaging it here only for partyRest to disengage it again
        -- looped: in, out, in, every tick.)
        if attacker and xi.worldbots.magic.staysOutOfMelee and xi.worldbots.magic.staysOutOfMelee(bot, state) then
            attacker = nil
        end
        -- Crowd-control discipline: never wake a slept mob (Sleep / Lullaby)
        -- when the party has an awake target to fight instead.
        if attacker then
            local amob = GetMobByID(attacker.mobId)
            local asleep = amob and (
                amob:hasStatusEffect(xi.effect.SLEEP_I) or
                amob:hasStatusEffect(xi.effect.SLEEP_II) or
                amob:hasStatusEffect(xi.effect.LULLABY)
            )
            if asleep then
                local awakeId = nil
                for _, m in ipairs(GetBotParty(charId) or {}) do
                    if m.engaged and m.targetId and m.targetId ~= attacker.mobId then
                        local tm = GetMobByID(m.targetId)
                        if tm and not tm:isDead() and not tm:hasStatusEffect(xi.effect.SLEEP_I) and not tm:hasStatusEffect(xi.effect.SLEEP_II) and not tm:hasStatusEffect(xi.effect.LULLABY) then
                            awakeId = m.targetId
                            break
                        end
                    end
                end
                if awakeId then
                    attacker = { mobId = awakeId }
                else
                    attacker = nil -- leave it asleep until the party is ready
                end
            end
        end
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

    -- A Blue Mage: learned spells set (and new ones learned) between fights,
    -- whatever its goal - it used to happen only when it picked a new goal,
    -- and a bot in a party keeps its "party" goal for hours: Viridescent, BLU
    -- 20, had nothing set at all.
    if xi.worldbots.blue and not bot:isEngaged() and bot:getMainJob() == xi.job.BLU and now >= (state.nextBluePlanAt or 0) then
        state.nextBluePlanAt = now + 30
        xi.worldbots.blue.learnSpells(bot)
        if xi.worldbots.blue.plan(bot, charId, state, now) then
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
            -- Mid-cast (it got up to cure): let the spell finish.
            if IsBotCasting(charId) then
                return true
            end

            -- Resting through a party fight: up for a cure when a member
            -- needs one, then back down (a White Mage out of MP sat out the
            -- whole fight, or walked in and out of it).
            if
                not bot:isEngaged() and
                bot:getPartySize() > 1 and
                now >= (state.nextRestCureCheckAt or 0) and
                xi.worldbots.roles.needsCureWhileResting and
                xi.worldbots.roles.needsCureWhileResting(bot, charId, state, now)
            then
                state.nextRestCureCheckAt = now + 1
                if bot:hasStatusEffect(xi.effect.HEALING) then
                    SetBotHealing(charId, false)
                    return true -- (standing takes a moment: cast next tick)
                end
                if xi.worldbots.roles.act(bot, charId, state, now, true) then
                    return true
                end
            end

            -- A hand-over: well up on MP with another healer low and
            -- waiting its turn - up, so that one can sit (worldbots_roles.lua).
            if bot:getPartySize() > 1 and xi.worldbots.roles.handOver and now >= (state.handOverAt or 0) and
                xi.worldbots.roles.handOver(bot, charId)
            then
                state.handOverAt = now + 30
                SetBotHealing(charId, false)
                state.healing = false
                return true
            end

            -- (Re)start /heal once out of combat - e.g. a caster that just
            -- stepped out of a party fight (disengaging isn't instant).
            -- With HP draining (Poison, Bio, Dia...), stand and wait it out.
            -- In a party, out of its mob's reach first (worldbots_roles.lua
            -- restSpot) - and once down, it stays where it is.
            local draining = xi.worldbots.hasHPDrain(bot)
            if bot:hasStatusEffect(xi.effect.HEALING) then
                if draining then
                    SetBotHealing(charId, false)
                end
            elseif not bot:isEngaged() and not draining then
                local spot = bot:getPartySize() > 1 and xi.worldbots.roles.restSpot and xi.worldbots.roles.restSpot(bot, charId)
                if spot then
                    if now >= (state.restWalkAt or 0) then
                        state.restWalkAt = now + 2
                        WalkBotTo(charId, spot.x, spot.y, spot.z)
                    end
                else
                    SetBotHealing(charId, true)
                end
            end

            return true
        end
    end

    -- Hurt and not fighting - travelling, walking to camp, anything: stop and
    -- rest before going on (a party leader's party stops with it, and its
    -- healer gets the chance to cure). Walking into a new zone or camp on a
    -- sliver of HP is how bots die before their party arrives.
    if not bot:isEngaged() and not state.healing and bot:getHPP() < TRAVEL_REST_HPP then
        if moving then
            StopBot(charId)
            return true
        end

        diag(charId, 'hurt (%d%%) - resting before going on', bot:getHPP())
        startResting(bot, charId)
        state.healing = true
        return true
    end

    -- Someone dead nearby (a party member first, else anyone - bot or
    -- player): anyone who can Raise brings them back between fights, whatever
    -- it's doing (the hunting check below only covers a party settled at its
    -- camp - most never got this far, and no bot had ever been raised).
    if
        not moving and
        not bot:isEngaged() and
        now >= (state.nextRaiseCheckAt or 0)
    then
        state.nextRaiseCheckAt = now + RAISE_CHECK_SEC
        if not IsBotCasting(charId) and xi.worldbots.roles.raiseFallen(bot, charId, state, now) then
            if state.walk or state.travel then
                StopBot(charId) -- (stand still for the cast)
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
            (xi.worldbots.pets and xi.worldbots.pets.upkeep(bot, charId, state, now)) or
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
            startResting(bot, charId)
            state.healing = true
        end

        return true
    end

    -- A party leader only pulls once everyone's here and rested.
    if now >= (state.nextTargetCheckAt or 0) then
        state.nextTargetCheckAt = now + TARGET_CHECK_SEC

        -- Judged at the party's EXP level (its highest member), best EXP/hour first.
        -- Sized for the members actually here, not the whole party.
        local huntSize  = xi.worldbots.party.presentSize and xi.worldbots.party.presentSize(bot) or xi.worldbots.party.huntSize(bot)
        local huntLevel = xi.worldbots.party.huntLevel(bot, charId, now)
        -- A farm (a wished-for drop): that monster first; else its usual pick.
        local target    = xi.worldbots.campaign.farmTarget and xi.worldbots.campaign.farmTarget(bot, charId, state) or
                          FindBotTarget(charId, HUNT_RADIUS, huntSize, huntLevel)

        -- A party with nothing in its band around: rather than stand about,
        -- take a Decent Challenge or Even Match (a pair's band) - never the
        -- Easy Prey a solo bot would, which is barely worth a party's time.
        -- With nothing even like that, the camp counts as empty (below) and
        -- the party moves on to a camp - or a zone - with proper prey.
        if target == nil and huntSize > 2 then
            target = FindBotTarget(charId, HUNT_RADIUS, 2, huntLevel)
        end

        -- Levelling at a camp: stay there. Prey further out is left alone (the
        -- bot drifts back to camp instead), so it doesn't chase mob after mob
        -- across the zone into whatever lives beyond. Attackers are always
        -- fought back.
        local camp = state.goal and state.goal.kind == 'level' and state.goal.settled and state.goal.spot
        if target and camp and not target.attacking and not target.farm and distance(target, camp) > CAMP_LEASH_YALMS then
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
                    -- This zone's run dry: pick again - somewhere else.
                    diag(charId, 'no camp with prey in zone %d - leaving it out for a while', zoneId)
                    markDryZone(bot, zoneId, now)
                    state.campMoves = 0
                    state.goal      = nil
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

    -- An opening shot at a mob it's closing in on (worldbots_ranged.lua).
    if xi.worldbots.ranged and xi.worldbots.ranged.opener(bot, charId, state, now) then
        return
    end

    -- An urgent cure, or shadows gone, beats everything (worldbots_magic.lua).
    if xi.worldbots.magic.urgent(bot, charId, state, now) then
        diag(charId, 'urgent spell')
        return
    end

    -- A second mob joining in: Sleep or Bind it (worldbots_magic.lua).
    if xi.worldbots.magic.crowdControl and xi.worldbots.magic.crowdControl(bot, charId, state, now) then
        diag(charId, 'crowd control')
        return
    end

    -- Pure casters in a party never melee: out of MP, step back and rest.
    if xi.worldbots.magic.partyRest(bot, charId, state, now) then
        diag(charId, 'out of MP in a party - resting')
        state.healing = true -- /heal starts once disengaged (combatStep)
        return
    end

    -- A Dancer's waltzes - itself or a party member - before its role, which
    -- may hold it back (worldbots_dancer.lua).
    if xi.worldbots.dancer and xi.worldbots.dancer.heal and xi.worldbots.dancer.heal(bot, charId, state, now) then
        return -- the ability is in the battle log
    end

    -- The bot's party role: tank holds hate, healer triages, support buffs,
    -- damage holds back while it has hate (worldbots_roles.lua).
    if xi.worldbots.roles.act(bot, charId, state, now, true) then
        diag(charId, 'party role action')
        return
    end

    -- The pet: call it if it's gone, keep it alive, command it (worldbots_pets.lua).
    if xi.worldbots.pets and xi.worldbots.pets.act(bot, charId, state, now) then
        return
    end

    -- Job abilities with real conditions - runes and wards, stances, 2-hours
    -- (worldbots_abilities.lua).
    if xi.worldbots.abilities and xi.worldbots.abilities.act(bot, charId, state, now) then
        return -- the ability is in the battle log
    end

    -- Not every action the instant it's possible: now and then a beat's
    -- hesitation before a weapon skill (never once TP is near full).
    local hesitate = math.randomFloat(0, 1) < HESITATE_CHANCE

    -- A Corsair's Phantom Rolls and Double-Up (worldbots_corsair.lua).
    if xi.worldbots.corsair and xi.worldbots.corsair.act(bot, charId, state, now) then
        return -- the ability is in the battle log
    end

    -- A Dancer's waltzes, sambas and steps (worldbots_dancer.lua).
    if xi.worldbots.dancer and xi.worldbots.dancer.act(bot, charId, state, now) then
        return -- the ability is in the battle log
    end

    -- A THF lines up Sneak Attack first: behind the target, then the ability.
    -- Otherwise (Sneak Attack on recast, or not primed) Trick Attack: behind
    -- the party member the target is on (worldbots_skillchain.lua).
    local sa = xi.worldbots.skillchain.sneakAttack(bot, charId, state, now)
    if sa == 'busy' then
        return
    end
    if
        not bot:hasStatusEffect(xi.effect.SNEAK_ATTACK) and
        xi.worldbots.skillchain.trickAttack and
        xi.worldbots.skillchain.trickAttack(bot, charId, state, now) == 'busy'
    then
        return
    end

    -- Its target in the air (melee can't land - worldbots_ranged.lua
    -- airborne): fire whatever it has, then its spells below; no weapon
    -- skills (they'd miss - the TP waits for it to land). A shooter's own
    -- skills are ranged: it carries on as usual.
    local grounded = xi.worldbots.ranged and xi.worldbots.ranged.airborne(foe) and not xi.worldbots.ranged.isShooter(bot)
    if grounded and xi.worldbots.ranged.shoot(bot, charId, state, now) then
        return
    end

    -- A Dancer keeps TP for waltzes while someone's in trouble - until it has
    -- plenty (worldbots_dancer.lua holdsForWaltz).
    local saveForWaltz = xi.worldbots.dancer and xi.worldbots.dancer.holdsForWaltz and xi.worldbots.dancer.holdsForWaltz(bot, charId, now)

    -- A Dancer's Building Flourish just before the weapon skill (worldbots_dancer.lua).
    if
        bot:getTP() >= 1000 and not saveForWaltz and
        xi.worldbots.dancer and xi.worldbots.dancer.beforeWeaponSkill and
        xi.worldbots.dancer.beforeWeaponSkill(bot, charId, state, now) == 'busy'
    then
        return
    end

    if
        bot:getTP() >= 1000 and not saveForWaltz and not grounded and not (hesitate and bot:getTP() < 2000) and
        (xi.worldbots.strategy == nil or xi.worldbots.strategy.mayWeaponskill(bot, charId, now))
    then
        -- In a party: close an open skillchain, open one with a ready partner,
        -- or hold TP briefly for one (worldbots_skillchain.lua).
        local choice = xi.worldbots.skillchain.decide(bot, charId, state, now)
        if choice == 'hold' and xi.worldbots.strategy and xi.worldbots.strategy.tankSkillsNow(bot, charId, now) then
            choice = nil -- (a tank on a boss: the weapon skill now, for hate)
        end
        if choice ~= 'hold' then
            -- Otherwise the one that does the most damage (multi-hit, early on).
            choice = choice or xi.worldbots.skillchain.strongest(bot, charId, now)
            xi.worldbots.gear.forWeaponSkill(charId, state)
            local ws = UseBotWeaponSkill(charId, choice or 0)
            if ws == 0 and choice then
                ws = UseBotWeaponSkill(charId, 0) -- (a ranged job's bow skills aren't in the list)
            end

            if ws ~= 0 then
                state.wsWaitUntil = nil
                if xi.botcam and xi.botcam.shot then
                    xi.botcam.shot(bot, 'close') -- (on camera: in close for it)
                end
                return -- shown in the website's battle log ("<bot> uses <weapon skill>")
            end

            -- Not taken (just after a spell, mid-swing): hold the spell
            -- rotation a moment so the weapon skill goes off - a caster that
            -- cast again straight away never got one in (the engine waits
            -- 2.5s after a spell). Heals and urgent spells come before this.
            if state.wsWaitUntil == nil or now > state.wsWaitUntil + 10 then
                state.wsWaitUntil = now + WS_WAIT_SEC -- (a fresh hold; one refused for longer: the rotation goes on)
            end
            if now < state.wsWaitUntil then
                return
            end
        end
    end
    state.wsWaitUntil = nil

    -- The job's spell rotation: cures, songs, enfeebles, nukes, drains, buffs.
    if not hesitate and xi.worldbots.magic.combat(bot, charId, state, now) then
        return -- the cast is in the battle log
    end

    local engagedFor = now - (state.engagedAt or now)
    local hpp        = bot:getHPP()

    for _, ability in ipairs(GetBotAbilities(charId)) do
        local when = ability.ready and abilityPolicy()[ability.id]
        if when and xi.worldbots.abilities and xi.worldbots.abilities.handles(ability.id) then
            when = nil -- (worldbots_abilities.lua has a proper rule for it)
        end
        if
            when and
            ((when == 'engage' and engagedFor >= ENGAGE_SETTLE_SEC) or
            (type(when) == 'table' and when.hpBelow and hpp < when.hpBelow))
        then
            if UseBotAbility(charId, ability.id) then
                return -- the ability is in the battle log
            end
        end
    end

    -- Rangers and Corsairs: fire whenever nothing else is due (worldbots_ranged.lua).
    if xi.worldbots.ranged then
        xi.worldbots.ranged.shoot(bot, charId, state, now)
    end
end

-- Lie dead a while, then return to the home point. The goal survives the trip
-- (see the zone-change handling in onZoneTick), so it walks back afterwards.
local function deathStep(charId, state, now)
    -- Raised and getting up (still flagged dead through the raise's few
    -- seconds): not another death. (2026-12-04: every raise was followed by
    -- a "died" the same second - 600 of 5101 deaths in a day - each one
    -- counted against its memory, its party and its job trial.)
    if now < (state.raisingUntil or 0) then
        return
    end
    if state.deadSince == nil then
        state.deadSince = now
        state.healing   = false
        local deadBot = GetPlayerByID(charId)
        if deadBot then
            xi.worldbots.party.noteDeath(deadBot, charId, now)
        end

        leaveCircles(charId)
        clearMovement(state)
        diag(charId, 'died')

        local bot = GetPlayerByID(charId)
        if bot then
            -- Remember what went wrong, and give up on what keeps killing it
            -- (worldbots_memory.lua).
            xi.worldbots.memory.recordDeath(bot, charId, state, now)
            xi.worldbots.log.died(bot, state.lastFoe)
            if xi.worldbots.jobs.noteDeath then
                xi.worldbots.jobs.noteDeath(bot, charId) -- (a job on trial: counts against it)
            end
            xi.worldbots.social.onDied(state)
            if xi.worldbots.relations then
                xi.worldbots.relations.onDied(charId, now)
                if xi.worldbots.relations.onDiedNearRivals then
                    xi.worldbots.relations.onDiedNearRivals(bot, charId, now, state.lastFoe)
                end
            end
        end

        return
    end

    -- Raised: accept after a moment, like clicking Accept on the menu - but
    -- in a boss fight not with the boss on top of the body (2026-11-26: at
    -- Kirin the tanks were raised and killed again within seconds, five and
    -- six times over): it waits for the boss to move off, up to
    -- RAISE_BOSS_WAIT_SEC.
    local bot = GetPlayerByID(charId)
    if bot and bot:hasRaiseTractorMenu() then
        state.raiseSeenAt = state.raiseSeenAt or now
        local f = xi.worldbots.strategy and xi.worldbots.strategy.fightOf and xi.worldbots.strategy.fightOf(charId, now)
        local bossNear = false
        if f and f.mob and now < state.raiseSeenAt + RAISE_BOSS_WAIT_SEC then
            local dx, dz = f.mob:getXPos() - bot:getXPos(), f.mob:getZPos() - bot:getZPos()
            bossNear = math.sqrt(dx * dx + dz * dz) < RAISE_BOSS_CLEAR
        end
        if not bossNear and now >= state.raiseSeenAt + RAISE_ACCEPT_SEC and AcceptBotRaise(charId) then
            state.raisingUntil = now + RAISING_SEC
            diag(charId, 'accepted a raise')
            state.deadSince, state.raiseSeenAt, state.raiserSeenAt, state.raiserCheckAt = nil, nil, nil, nil
            xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'death', 'raised',
                string.format('%s was raised', bot:getName()), { zone_id = bot:getZoneID() })
        end

        return
    end

    -- Waiting for a raise, as a player would:
    --   * someone in its party can raise: at least RAISE_WAIT_SEC (3 minutes -
    --     the raiser may be mid-fight);
    --   * anyone who can raise nearby (any bot or player, in the party or
    --     not): it keeps waiting while they're around;
    --   * nobody who could raise within RAISE_NEAR_YALMS for DEATH_WAIT_SEC
    --     (a minute): back to the home point.
    -- Never past DEATH_MAX_WAIT_SEC, whoever is about.
    if bot and now >= (state.raiserCheckAt or 0) then
        state.raiserCheckAt = now + RAISER_CHECK_SEC
        if xi.worldbots.roles.raiserNear(bot, RAISE_NEAR_YALMS) then
            state.raiserSeenAt = now
        end
    end

    local partyRaiser = bot and bot:getPartySize() > 1 and xi.worldbots.roles.partyCanRaise(charId)
    local dead        = now - state.deadSince
    local alone       = now - math.max(state.deadSince, state.raiserSeenAt or 0) -- (with nobody near who could raise)
    -- In a linkshell's boss fight: it lies there for a raise as long as it
    -- takes (up to DEATH_MAX_WAIT_SEC) - home-pointing out of an HNM is out
    -- of the fight for good (four testers were gone from Fafnir that way).
    -- (Only where it's fought: four of Elysium's Byakko team lay dead by Mother
    -- Globe in the Shrine, the event a zone away - 2026-12-06.)
    local inEvent     = xi.worldbots.endgame and xi.worldbots.endgame.raiseLikely and xi.worldbots.endgame.raiseLikely(charId)
    if
        dead >= DEATH_MAX_WAIT_SEC or
        (not inEvent and alone >= DEATH_WAIT_SEC and (not partyRaiser or dead >= RAISE_WAIT_SEC))
    then
        diag(charId, 'no raise came (%ds dead) - returning to the home point', dead)
        state.deadSince, state.raiseSeenAt, state.raiserSeenAt, state.raiserCheckAt = nil, nil, nil, nil
        HomepointBot(charId)
    end
end

-- Bags nearly full: toss cheap loot; if still full and the rest is worth
-- something, go sell it in town and come back.
local function bagStep(bot, charId, state, now, zoneId)
    state.nextBagCheckAt = now + BAG_CHECK_SEC

    -- Auto-deposit any Sky pop items carried by an endgame LS member into their
    -- shared LS Pop Vault (frees the Rare/Ex slot and keeps pops available offline).
    if xi.worldbots.lsbank and xi.worldbots.lsbank.depositSkyPops then
        xi.worldbots.lsbank.depositSkyPops(bot, charId)
    end

    -- Abjuration uncursing: acquire cursed armor (AH/order/fallback) and uncurse at Cathedral.
    if xi.worldbots.gear and xi.worldbots.gear.uncurseStep then
        xi.worldbots.gear.uncurseStep(bot, charId, state, now, zoneId)
    end
    -- Promyvion ENM Vision/Image trade-in at Venessa in Ru'Lude Gardens.
    if xi.worldbots.gear and xi.worldbots.gear.enmTradeStep then
        xi.worldbots.gear.enmTradeStep(bot, charId, state, now, zoneId)
    end

    -- Merge partial stacks first (loot from separate kills lands in separate
    -- slots), as a player sorts their bags - often that alone makes the room.
    local merged = StackBotItems(charId)
    if merged > 0 then
        diag(charId, 'stacked items, freeing %d slots', merged)
    end

    -- Now and then, out with what it has no more use for: gear it outgrew or
    -- can't wear, quest items, AH gear past what it can list (botinventory.cpp
    -- disposables). Valuable things into its bags for a vendor, the rest binned.
    if ClearOutBotStorage and now >= (state.nextClearOutAt or 0) and not bot:isEngaged() then
        state.nextClearOutAt = now + CLEAR_OUT_SEC
        local cleared = ClearOutBotStorage(charId, false)
        if cleared.tossed + cleared.toSell > 0 then
            diag(charId, 'cleared out: tossed %d, %d to sell', cleared.tossed, cleared.toSell)
        end
    end

    -- Gear into the wardrobes (it dresses from them), always; kept loot -
    -- Auction House goods, currency on the road - into the Case/Satchel/Sack
    -- once the inventory runs short of room. Never thrown away or sold.
    local stowed = StowBotKeepers(charId, BAG_WANT_FREE, false)
    if stowed > 0 then
        diag(charId, 'put %d stacks into storage', stowed)
    end

    if GetBotFreeSlots(charId) >= BAG_WANT_FREE then
        return
    end

    if GetBotFreeSlots(charId) >= BAG_WANT_FREE then
        return
    end

    local tossed = TossBotJunk(charId, TOSS_MAX_VALUE, BAG_WANT_FREE)
    if tossed > 0 then
        diag(charId, 'tossed %d stacks of junk', tossed)
    end

    -- In a party: never go off on a selling trip - a leader would drag the
    -- whole party to town and back, and a member's trip fights the party's
    -- "follow the leader" every tick. Make room by tossing the least valuable
    -- loot instead (still never keepers); sell once the party's over.
    if bot:getPartySize() > 1 then
        if GetBotFreeSlots(charId) < 1 then
            local made = TossBotJunk(charId, PARTY_TOSS_MAX_VALUE, 1)
            if made > 0 then
                diag(charId, 'in a party, bags full: tossed %d stacks rather than leave to sell', made)
            end
        end

        return
    end

    local goal = state.goal
    if goal and goal.kind == 'sell' then
        return
    end

    -- Not full yet, but loot has piled up (worth a trip, or the bags are
    -- getting tight): a clear-out trip now and then, so it doesn't carry
    -- crystals and drops about until the very last slot goes.
    local free     = GetBotFreeSlots(charId)
    local sellable = GetBotSellableValue(charId)
    if free > 0 then
        -- Spread out: not every bot at once after a restart.
        state.nextClearOutAt = state.nextClearOutAt or now + math.random(10 * 60, CLEAR_OUT_EVERY_SEC)
        local due = now >= state.nextClearOutAt
        if
            not due or
            sellable == 0 or
            (sellable < CLEAR_OUT_MIN_VALUE and free >= CLEAR_OUT_FREE_SLOTS)
        then
            return
        end

        state.nextClearOutAt = now + CLEAR_OUT_EVERY_SEC
        diag(charId, 'clear-out: %d gil of loot, %d slots free - heading to town to sell', sellable, free)
    elseif sellable == 0 then
        return
    end

    -- Its last selling trip found no vendor: don't turn straight round and
    -- try again (that loops at the zone line) - make room by tossing instead.
    if state.noSellUntil and now < state.noSellUntil then
        TossBotJunk(charId, PARTY_TOSS_MAX_VALUE, 1)
        return
    end

    local home = nearestTown(bot, charId, zoneId, 'vendor')
    if home == 0 then
        return
    end

    diag(charId, 'bags full - heading to town to sell')
    setGoal(charId, state, 'sell', home) -- (keeps the goal it interrupts: keepForErrand)
end

-----------------------------------
-- Planner: decides what the bot should be doing for its goal. Runs only when
-- it isn't already mid-travel or mid-relocation.
-----------------------------------

-- Can a warp be judged now? Not mid-fight (warp.find won't look then): a bot
-- that set off with a crab on it used up its one check for the zone and
-- walked out of Kuftal Tunnel with a Scroll of Instant Warp in its bag.
local function warpReady(bot, state, now)
    return not bot:isEngaged() and now >= (state.warpRetryAt or 0)
end

-- Pinned down by aggro (one crab after another in Kuftal Tunnel) when it
-- needs to be somewhere else - a job its campaign or sponsor insists on, or a
-- goal in another zone: a warp item gets it out mid-fight (an Instant Warp
-- scroll, a Warp Ring off its recast), rather than walking out through more.
-- Alone only (a party fights together) and not on an event or a battlefield.
-- True if it warped.
local function escapeWithItem(bot, charId, state, now, zoneId)
    if now < (state.escapeCheckAt or 0) then
        return false
    end
    state.escapeCheckAt = now + 15
    if bot:getPartySize() > 1 or not xi.worldbots.warp.itemReady(bot, now) or
       (xi.worldbots.endgame and xi.worldbots.endgame.inEvent(charId)) or
       (xi.worldbots.bcnm and xi.worldbots.bcnm.runOf and xi.worldbots.bcnm.runOf(charId)) then
        return false
    end

    local goal     = state.goal
    local goalZone = goal and goal.zoneId ~= zoneId and goal.zoneId or nil
    local want     = xi.worldbots.campaign.jobOverride(bot)
    local needsJob = want and bot:getMainJob() ~= want.main and now >= (state.jobsRetryAt or 0)
    if goalZone == nil and needsJob then
        local home = GetBotHomePoint and GetBotHomePoint(charId)
        goalZone = home and home.zoneId ~= zoneId and home.zoneId or nil -- (its home point: a town to change in)
    end
    if goalZone == nil then
        return false
    end

    local w = xi.worldbots.warp.find(bot, state, now, zoneId, goalZone, nil, hopsBetween, false, true)
    if w == nil or w.kind ~= 'item' then
        return false
    end
    diag(charId, 'pinned down in zone %d on the way to %d - using its %s', zoneId, goalZone, tostring(w.item))
    if needsJob and (goal == nil or goal.kind ~= 'jobs') then
        state.goal, state.nextGoalCheckAt = nil, nil -- (re-plan on landing: the job change first)
    end
    clearMovement(state)
    return xi.worldbots.warp.take(bot, charId, state, now, w)
end

local function plan(bot, charId, state, now, zoneId)
    local goal = state.goal

    -- A party goal with no party left: the party broke up while it was away
    -- (Viridescent left to change jobs, came back to Sea Serpent Grotto and
    -- stood at the Norg line for hours, "with its party" of nobody). It picks
    -- something new.
    if goal and goal.kind == 'party' and bot:getPartySize() <= 1 and not xi.worldbots.hire.isHired(state) then
        diag(charId, 'party goal but no party - dropping it')
        state.goal = nil
        goal       = nil
    end

    -- Need a (new) goal?
    if goal == nil or (goal.settled and now >= goal.untilTime) then
        if state.nextGoalCheckAt and now < state.nextGoalCheckAt then
            return
        end

        local previous = goal
        if not pickGoal(bot, charId, state, zoneId) then
            state.nextGoalCheckAt = now + GOAL_RETRY_SEC

            -- Nothing to do here, and no way to walk anywhere it could go (shut
            -- in behind gates - the stranded check only judges zone lines on
            -- the navmesh): back to its home point, as a stuck player would.
            state.noGoalSince = state.noGoalSince or now
            local home = now >= state.noGoalSince + NO_GOAL_WARP_SEC and GetBotHomePoint(charId)
            if home and home.zoneId ~= zoneId and GetBotRouteNextLine(zoneId, home.zoneId, charId) == nil then
                diag(charId, 'no goal for %ds and no route out - warping to home point', now - state.noGoalSince)
                xi.worldbots.log.unstuck(bot, GetBotZoneName(zoneId), 'no_route')
                state.noGoalSince = nil
                state.goal, state.travel, state.walk = nil, nil, nil
                xi.worldbots.teleportBot(charId, home.x, home.y, home.z, 0, home.zoneId)
            end

            return
        end

        state.noGoalSince = nil

        -- Same kind of goal in the same zone - just stay longer where it is.
        if previous and previous.settled and state.goal.zoneId == zoneId and state.goal.kind == previous.kind then
            state.goal.settled   = true
            state.goal.untilTime = now + dwellTime()
            return
        end

        goal = state.goal
        if goal == nil then
            return
        end
    end

    -- A goal at a particular spot (a battlefield entrance) is reached on the
    -- piece of the zone that spot is on: Horlais Peak's two lines from Yughott
    -- Grotto land on pieces that don't join - teams sent to "Horlais Peak"
    -- came in by the lower one and stood at the bottom for 45 minutes.
    local spotRoute = nil
    if goal.reachSpot and GetBotRouteToSpot then
        spotRoute = GetBotRouteToSpot(zoneId, goal.zoneId, goal.reachSpot.x, goal.reachSpot.y, goal.reachSpot.z, charId)
    end

    -- In the right zone but no walking way to the spot (Rain walked into
    -- Quicksand Caves from Altepa; the party had warped to a part only a home
    -- point reaches): a warp that lands on the spot's side.
    if goal.reachSpot and GetBotRouteToSpot and goal.zoneId == zoneId and spotRoute == nil and not state.warpChecked and warpReady(bot, state, now) then
        state.warpChecked = true
        local w = xi.worldbots.warp.find(bot, state, now, zoneId, goal.zoneId, crystalsOf(zoneId), hopsBetween, true)
        if w then
            local zone = bot:getZone()
            diag(charId, 'no walking way to its spot in zone %d - taking a %s warp', zoneId, w.kind)
            state.walk         = newPlan(zone and zone:getRandomNavmeshPoint(w.at, 2) or w.at)
            state.walk.purpose = 'warp'
            state.walk.warp    = w
            return
        end
    end

    -- Not there yet: head for the next zone line on the route.
    if goal.zoneId ~= zoneId or (spotRoute and not spotRoute.here) then
        local line = (spotRoute and not spotRoute.here) and spotRoute or GetBotRouteNextLine(zoneId, goal.zoneId, charId)
        -- Anti-ping-pong: if the route from our arrival spot immediately sends
        -- us right back into the zone we just came from (e.g. Southern San d'Oria
        -- <-> West/East Ronfaure airship-vs-foot graph mismatch), try a warp
        -- instead of bouncing back and forth.
        if
            line ~= nil and
            state.lastFromZone == line.zoneId and
            now - (state.lastZoneAt or 0) <= 45 and
            state.lastFromGoalZone == goal.zoneId
        then
            local w = xi.worldbots.warp.find(bot, state, now, zoneId, goal.zoneId, crystalsOf(zoneId), hopsBetween, true)
            if w then
                local zone = bot:getZone()
                diag(charId, 'route ping-pong %d <-> %d - taking a %s warp towards zone %d', zoneId, line.zoneId, w.kind, goal.zoneId)
                state.warpChecked  = true
                state.walk         = newPlan(zone and zone:getRandomNavmeshPoint(w.at, 2) or w.at)
                state.walk.purpose = 'warp'
                state.walk.warp    = w
                return
            end
            line = nil
        end

        if line == nil then
            -- No walking route from where it stands (behind gates, on a ledge):
            -- a warp may still get it there - try one before giving up.
            local w = xi.worldbots.warp.find(bot, state, now, zoneId, goal.zoneId, crystalsOf(zoneId), hopsBetween, true)
            -- A zone only a warp leads into (Tu'Lia): no warp lands where it can
            -- walk on to the Shrine or the Palace from (a survival guide's
            -- landing is on its own island), so first the warp into the zone
            -- that leads on to it (Ru'Aun Gardens) - then the lines from there.
            if w == nil then
                for _, entry in ipairs(WARP_ENTRY_ZONES) do
                    if w == nil and entry ~= zoneId and entry ~= goal.zoneId and GetBotRouteNextLine(entry, goal.zoneId) ~= nil then
                        w = xi.worldbots.warp.find(bot, state, now, zoneId, entry, crystalsOf(zoneId), hopsBetween, true)
                    end
                end
            end
            if w then
                local zone = bot:getZone()
                diag(charId, 'no walking route to zone %d - taking a %s warp', goal.zoneId, w.kind)
                state.warpChecked  = true
                state.walk         = newPlan(zone and zone:getRandomNavmeshPoint(w.at, 2) or w.at)
                state.walk.purpose = 'warp'
                state.walk.warp    = w
                return
            end

            diag(charId, 'no route from zone %d to %d - dropping goal', zoneId, goal.zoneId)
            -- A party it can't reach: it leaves (else the party hands the same
            -- goal straight back, several times a second - Kotetsuu, Cinderr).
            -- Never kick a bot out of an active endgame event party mid-trip.
            local inEndgame = xi.worldbots.endgame and xi.worldbots.endgame.busy and xi.worldbots.endgame.busy(charId)
            if goal.kind == 'party' and not inEndgame then
                xi.worldbots.party.leaveUnreachable(bot, charId, now, 'no way to reach them')
            end
            -- An unreachable questgiver: drop the quest trip immediately instead
            -- of re-assigning the same unreachable goal for hours around a Home Point.
            if goal.kind == 'quest' and xi.worldbots.quests and xi.worldbots.quests.dropUnreachable then
                xi.worldbots.quests.dropUnreachable(bot, state, 'no route to questgiver')
            end
            state.goal            = nil
            state.nextGoalCheckAt = now + GOAL_RETRY_SEC

            -- The same dead end again and again: shut in where only a dead-end
            -- line is in reach (Fallen, on a ledge of Den of Rancor whose one
            -- line leads into the Cloister of Flames, re-picked "change jobs in
            -- Windurst" every minute for 18 hours - the stranded check saw a
            -- line in reach, and pickGoal always found a goal). Third time in
            -- this zone: its home point.
            local nr = state.noRouteDrops
            if nr == nil or nr.zoneId ~= zoneId then
                nr = { zoneId = zoneId, n = 0 }
                state.noRouteDrops = nr
            end
            nr.n = nr.n + 1
            -- (that destination's off its list a while - nearestTown and the
            -- rest skip it: 2026-11-27, hundreds of bots re-picked a town they
            -- couldn't reach, warped "home" into the zone they stood in, and
            -- did it again every few seconds - 10,000 warps an hour)
            xi.worldbots._noRouteTo = xi.worldbots._noRouteTo or {}
            xi.worldbots._noRouteTo[charId] = xi.worldbots._noRouteTo[charId] or {}
            xi.worldbots._noRouteTo[charId][goal.zoneId] = now + NO_ROUTE_FORGET_SEC
            local home = nr.n >= NO_ROUTE_DROPS_WARP and GetBotHomePoint(charId)
            if home and home.zoneId == zoneId then
                home = nil -- (its home point is here: warping there changes nothing; pick a different goal soon)
                state.noRouteDrops    = nil
                state.nextGoalCheckAt = now + GOAL_RETRY_SEC
            end
            if home then
                diag(charId, 'no route out of zone %d (%d tries) - warping to home point', zoneId, nr.n)
                xi.worldbots.log.unstuck(bot, GetBotZoneName(zoneId), 'no_route')
                state.noRouteDrops = nil
                state.goal, state.travel, state.walk = nil, nil, nil
                xi.worldbots.teleportBot(charId, home.x, home.y, home.z, 0, home.zoneId)
            end
            return
        end
        state.noRouteDrops = nil -- (a way on: not shut in)

        -- The way on leads through a zone that keeps killing it: not that way
        -- (worldbots_memory.lua). A party it can't reach, it leaves; anything
        -- else it drops, and picks again. (Not when a player has hired it.)
        if
            line.zoneId and
            not xi.worldbots.hire.isHired(state) and
            xi.worldbots.memory.noWayThrough(bot, line.zoneId, goal.zoneId, now)
        then
            local through = GetBotZoneName(line.zoneId)
            diag(charId, 'route to zone %d goes through %d, where it keeps dying - not going', goal.zoneId, line.zoneId)
            if now >= (state.noWayLoggedAt or 0) then
                state.noWayLoggedAt = now + 3600
                xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'travel', 'avoided_zone',
                    string.format('%s turned back rather than go through %s again', bot:getName(), through),
                    { zone = through, zone_id = line.zoneId, goal_zone_id = goal.zoneId })
            end
            local inEndgame = xi.worldbots.endgame and xi.worldbots.endgame.busy and xi.worldbots.endgame.busy(charId)
            if goal.kind == 'party' and not inEndgame then
                xi.worldbots.party.leaveUnreachable(bot, charId, now, string.format("couldn't get past %s", through))
            end
            state.goal            = nil
            state.nextGoalCheckAt = now + GOAL_RETRY_SEC
            return
        end

        -- A long way to go: an outpost teleport or home point warp from here,
        -- if it saves enough walking (worldbots_warp.lua). Once per zone visit.
        -- On the way to a particular spot, warp.find judges a warp by the walk
        -- to that spot and only takes one that lands where the spot's side
        -- can be reached (bots warped to Davoi on the way to King Arthro's
        -- shore, on the wrong side of Jugner - so warps were once skipped
        -- altogether on such trips: Fallen walked 14 zones to Fei'Yin past
        -- the Fauregandi outpost teleport).
        if not state.warpChecked and warpReady(bot, state, now) then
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

        -- Leaving town past its own nation's gate guard, short of warp items:
        -- trade conquest points for them on the way out (worldbots_warp.lua).
        if not state.warpStockDone and xi.worldbots.warp.stockSpot then
            state.warpStockDone = true -- once per zone visit, even if the walk fails

            local spot = xi.worldbots.warp.stockSpot(bot)
            if spot then
                local zone         = bot:getZone()
                state.walk         = newPlan(zone and zone:getRandomNavmeshPoint(spot, 2) or spot)
                state.walk.purpose = 'warpstock'
                state.walk.spot    = spot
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

    -- At a gathering: into a circle at its spot until it ends (the circle's
    -- chat lasts that long - see walk.chatUntil), then on with life.
    if goal.kind == 'gathering' then
        local g = state.gathering
        if g == nil or now >= g.endAt then
            state.gathering = nil
            state.goal      = nil
            return
        end

        local zone = bot:getZone()
        local circle, slot = nil, nil
        if zone then
            circle, slot = joinCircle(charId, zone, g.spot)
        end

        if circle then
            state.walk           = newPlan(slot)
            state.walk.purpose   = 'chat'
            state.walk.circle    = circle
            state.walk.chatUntil = g.endAt
        else
            state.walk         = newPlan(zone and zone:getRandomNavmeshPoint(g.spot, 4) or g.spot)
            state.walk.purpose = 'spot'
        end

        if not g.arrived then
            g.arrived = true
            xi.worldbots.social.onGatheringArrived(bot, charId, state, g)
        end

        return
    end

    -- A quest or mission trip: up to the questgiver (worldbots_quests.lua
    -- decides on arrival). Not its zone (or the trip's over): pick again.
    if goal.kind == 'quest' then
        local spot = xi.worldbots.quests and xi.worldbots.quests.spotFor(state, zoneId)
        if spot == nil then
            state.goal = nil
            return
        end
        local zone         = bot:getZone()
        state.walk         = newPlan(zone and zone:getRandomNavmeshPoint(spot, 2) or spot)
        state.walk.purpose = 'quest'
        return
    end

    -- Puppetmaster refit: walk up to Shamarhaan (the work happens on arrival).
    if goal.kind == 'workshop' then
        local spot = xi.worldbots.pets.workshopSpot()
        if state.workshopDone or zoneId ~= spot.zoneId then
            state.workshopDone = nil
            resumeAfterErrand(charId, state)
            return
        end

        state.walk         = newPlan({ x = spot.x, y = spot.y, z = spot.z })
        state.walk.purpose = 'workshop'
        return
    end

    if goal.kind == 'gather' or goal.kind == 'license' then
        if xi.worldbots.gather and xi.worldbots.gather.step and xi.worldbots.gather.step(bot, charId, state, now, zoneId) then
            return
        end
    end

    if goal.kind == 'fish' then
        if xi.worldbots.fish and xi.worldbots.fish.step and xi.worldbots.fish.step(bot, charId, state, now, zoneId) then
            return
        end
    end

    if goal.kind == 'craft' then
        if state.crafting then
            return -- mid-session: synthesising, or walking to a seller
        end
        if state.craftDone or not xi.worldbots.craft.begin(bot, charId, state, now, zoneId) then
            state.craftDone = nil
            xi.worldbots.craft.finish(bot, charId, state, now)

            -- Nothing to make here and no Auction House: on to the nearest
            -- town that has one (worldbots_craft.lua), once per session.
            local onward = state.craftMovedOn
            if onward and onward ~= true and onward ~= zoneId then
                state.craftMovedOn = true
                setGoal(charId, state, 'craft', onward)
                return
            end

            state.craftMovedOn = nil
            resumeAfterErrand(charId, state)
        end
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
            -- No vendor here after all - give up and carry on with the old
            -- goal, and don't set off to sell again for a while.
            diag(charId, 'no vendor to sell to in zone %d', zoneId)
            state.noSellUntil = now + 30 * 60
            resumeAfterErrand(charId, state)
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
            -- The usual stay - unless its goal set its own end (an NM camp's
            -- hour, a linkshell event's deadline): Jecht, leading GrandCompass's
            -- King Arthro camp, was already in Jugner Forest when it began, so
            -- the camp settled at once with a few minutes' stay and he went off
            -- to train four minutes in.
            goal.untilTime = goal.untilTime or now + dwellTime()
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
    elseif kind == 'workshop' and xi.worldbots.pets and xi.worldbots.pets.workshopSpot then
        target = xi.worldbots.pets.workshopSpot().zoneId -- a PUP refit at Shamarhaan
    else
        return nil, 'unknown goal kind'
    end

    if target == nil then
        return nil, 'no suitable destination'
    end

    if target ~= zoneId and GetBotRouteNextLine(zoneId, target, charId) == nil then
        -- (Tu'Lia: no zone line leads in - a warp does, then lines on from there.)
        local byWarp = false
        for _, entry in ipairs(WARP_ENTRY_ZONES) do
            byWarp = byWarp or entry == target or GetBotRouteNextLine(entry, target) ~= nil
        end
        if not byWarp then
            return nil, string.format('no zone-line route from zone %d to %d', zoneId, target)
        end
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

    -- What the bots used lately, saved for the job audit (worldbots_usage.lua).
    if xi.worldbots.usage and xi.worldbots.usage.flush then
        xi.worldbots.usage.flush(now)
    end

    -- The world's turnover: newbies arriving (worldbots_lifecycle.lua).
    if xi.worldbots.lifecycle and xi.worldbots.lifecycle.tick then
        xi.worldbots.lifecycle.tick(now)
    end

    -- Linkshell endgame events: decide, call, start, end (worldbots_endgame.lua).
    if xi.worldbots.endgame and xi.worldbots.endgame.tick then
        xi.worldbots.endgame.tick(now)
    end

    -- Spectator cameras watching a bot in this zone (botcam.lua).
    if xi.botcam and xi.botcam.zoneTick then
        xi.botcam.zoneTick(zone)
    end

    for _, listed in ipairs(bots) do
        -- (as it is now: a bot listed at the start of the tick may have zoned
        -- or logged off since - another bot's turn moved it, a party warp -
        -- and its old character is only a detached shell till the tick ends)
        local charId = listed:getID()
        local bot    = GetPlayerByID(charId)
        if bot == nil or bot:getZoneID() ~= zoneId then
            goto continue
        end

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

            local fromZone = state.zoneId
            xi.worldbots.forget(charId)
            state = getState(charId, now)
            for key, value in pairs(kept) do
                state[key] = value
            end

            -- Back and forth between the same two zones, again and again: a loop.
            local hops, recent = state.zoneHops or {}, {}
            state.lastFromZone     = fromZone
            state.lastZoneAt       = now
            state.lastFromGoalZone = state.goal and state.goal.zoneId or nil

            table.insert(hops, { a = math.min(fromZone, zoneId), b = math.max(fromZone, zoneId), at = now })
            local same = 0
            for _, h in ipairs(hops) do
                if now - h.at <= ZONE_LOOP_SEC then
                    table.insert(recent, h)
                    if h.a == math.min(fromZone, zoneId) and h.b == math.max(fromZone, zoneId) then
                        same = same + 1
                    end
                end
            end
            state.zoneHops = recent
            if same >= ZONE_LOOP_HOPS then
                local home = GetBotHomePoint(charId)
                local goal = state.goal
                print(string.format('[worldbots] %s zone loop %s <-> %s (%d crossings in %ds), goal %s in zone %s - warping home',
                    bot:getName(), GetBotZoneName(fromZone), GetBotZoneName(zoneId), same, ZONE_LOOP_SEC,
                    goal and goal.kind or 'none', goal and tostring(goal.zoneId) or '-'))
                xi.worldbots.log.unstuck(bot, GetBotZoneName(zoneId), 'zone_loop')
                if goal and goal.zoneId then
                    xi.worldbots._noRouteTo = xi.worldbots._noRouteTo or {}
                    xi.worldbots._noRouteTo[charId] = xi.worldbots._noRouteTo[charId] or {}
                    xi.worldbots._noRouteTo[charId][goal.zoneId] = now + NO_ROUTE_FORGET_SEC
                end
                if goal and goal.kind == 'quest' and xi.worldbots.quests and xi.worldbots.quests.dropUnreachable then
                    xi.worldbots.quests.dropUnreachable(bot, state, 'zone loop')
                end
                state.zoneHops = nil
                state.goal, state.travel, state.walk = nil, nil, nil
                state.nextGoalCheckAt = now + 60
                if home and home.zoneId ~= zoneId then
                    xi.worldbots.teleportBot(charId, home.x, home.y, home.z, 0, home.zoneId)
                    goto continue
                end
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

            -- Signet (cities/Jeuno), Sanction (Whitegate/Al Zahbi), and Upper Jeuno Chocobo License.
            if xi.worldbots.gather == nil then
                pcall(require, 'scripts/globals/worldbots_gather')
            end
            if xi.worldbots.gather then
                if xi.worldbots.gather.applyNationBuff then
                    pcall(xi.worldbots.gather.applyNationBuff, bot, zoneId)
                end
                if xi.worldbots.gather.tryUnlockLicense then
                    pcall(xi.worldbots.gather.tryUnlockLicense, bot, charId, now, zoneId)
                end
            end
        end

        state.zoneId = zoneId

        -- In a linkshell's Dynamis run: held there till its time's up (worldbots_endgame.lua).
        if xi.worldbots.endgame and xi.worldbots.endgame.keepInDynamis then
            xi.worldbots.endgame.keepInDynamis(bot, charId, state, now)
        end

        -- Uses last tick's decisions - one tick of lag is fine for zone sleep.
        reportActivity(bot, charId, state, now, zoneId)

        -- Castable spells and the job's stand-off range (re-read on level-up/job change).
        xi.worldbots.magic.refresh(bot, charId, state, now)

        -- Activity log: level-ups and periodic hunt summaries (worldbots_log.lua).
        xi.worldbots.log.tick(bot, state, now)

        -- Quest weapon skills at 75 (worldbots_quests.lua; a look every 10 min).
        if xi.worldbots.quests and xi.worldbots.quests.learnWeaponSkills then
            pcall(xi.worldbots.quests.learnWeaponSkills, bot, state, now)
        end

        -- Player invites, hired-bot level sync and leaving, the /sea entry (worldbots_hire.lua).
        xi.worldbots.hire.tick(bot, charId, state, now)

        -- In a bot party: synced down to its lowest member's level, following it up (worldbots_party.lua).
        xi.worldbots.party.syncStep(bot, charId, state, now)

        -- Only the zone line it's on its way to gets crossed (walking through
        -- another line's area - like the entrance it came in by - does nothing).
        -- (Sent every tick: a zone change gives the bot a fresh controller.)
        SetBotTravelLine(charId, state.travel and state.travel.lineId or 0)

        -- Overland Chocobo Riding: mount up on outdoor travel legs, dismount on combat/arrival.
        if xi.worldbots.gather and xi.worldbots.gather.tickMount then
            pcall(xi.worldbots.gather.tickMount, bot, state, zoneId)
        end

        -- Watched on the website: publish what the AI is thinking.
        pcall(watchNote, bot, charId, state, now) -- debug only: never let it break the tick

        -- A tester (worldbots_testers.lua): readied once a session, and kept
        -- out of the world's life - no play sessions, friends or campaigns.
        local tester = xi.worldbots.testers and xi.worldbots.testers.is(charId)
        if tester then
            pcall(xi.worldbots.testers.onSeen, bot, charId, state)
            pcall(xi.worldbots.testers.keepLevel, bot, charId)
            -- Nobody testing for a while: off the server till the next test.
            local okIdle, off = pcall(xi.worldbots.testers.idleOff, bot, charId, state, now)
            if okIdle and off then
                goto continue -- logged off: the entity is gone
            end
        end

        -- Play sessions: time to stop for the day? (worldbots_session.lua)
        -- (Not while called to, or out on, a linkshell event: the day ends after it.)
        local onLsEvent = xi.worldbots.endgame and xi.worldbots.endgame.busy and
            (xi.worldbots.endgame.busy(charId) or xi.worldbots.endgame.inEvent(charId))
        if not onLsEvent and not tester and xi.worldbots.session.tick(bot, charId, state, now, zoneId, hasMogHouse(zoneId)) then
            goto continue -- logged off, or standing out the /logout countdown
        end

        -- In a Curio Vendor Moogle's town: ninja tools topped up (worldbots_shop.lua).
        if not tester and xi.worldbots.shop.curioRestock then
            pcall(xi.worldbots.shop.curioRestock, bot, charId, state, now)
        end

        -- Passing a home point crystal unlocks it, as for players (worldbots_warp.lua).
        local crystals = crystalsOf(zoneId)
        if #crystals > 0 then
            xi.worldbots.warp.touch(bot, state, now, zoneId, crystals)
        end

        -- Emotes and /away (worldbots_social.lua).
        if not tester then
            xi.worldbots.social.tick(bot, charId, state, now, #getSocialSpots(zoneId) > 0)
        end

        -- Personality, allies and rivals, party bonus (worldbots_relations.lua).
        if xi.worldbots.relations and not tester then
            xi.worldbots.relations.tick(bot, charId, state, now)
            -- (a 75's wishlist - worldbots_wishes.lua: throttled inside, 6 hours)
            -- (looked up again: a step above may have zoned it, and the old
            -- handle is freed memory - the 16:01 crash on 2026-11-27)
            local fresh = xi.worldbots.wishes and now >= (state.wishCheckAt or 0) and GetPlayerByID(charId)
            if fresh and fresh:getZoneID() == zoneId and not fresh:isEngaged() and xi.worldbots.wishes.refresh then
                state.wishCheckAt = now + 60
                local ok, err = pcall(xi.worldbots.wishes.refresh, fresh, charId, state, now)
                if not ok and not xi.worldbots.wishes._warned then
                    xi.worldbots.wishes._warned = true
                    print('[wishes] refresh failed: ' .. tostring(err))
                end
            end
        end
        -- Storylines upkeep (worldbots_story.lua).
        if xi.worldbots.story and not tester then
            xi.worldbots.story.tick(bot, charId, state, now)
        end

        -- No New Adventurer icon on bots: once per session, cleared (and
        -- saved) if it's on - it would otherwise stay for 240 hours of play.
        if not state.newFlagChecked then
            state.newFlagChecked = true
            if bot:getNewPlayer() then
                bot:setNewPlayer(false)
            end
        end

        -- Campaign progress, completion and the online-time cap (worldbots_campaign.lua).
        if xi.worldbots.campaign and not tester then
            xi.worldbots.campaign.tick(bot, charId, state, now)
        end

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

        -- Every outpost, home point and survival guide - one bot a second,
        -- server-wide, until it's done (worldbots_warp.lua).
        if not state.warpsUnlocked then
            state.warpsUnlocked = xi.worldbots.warp.unlockAll(bot)
        end

        -- Always under Signet, as from a gate guard (xi.conquest.bestowSignet,
        -- without the guard's message): checked once a minute.
        if now >= (state.nextSignetAt or 0) then
            state.nextSignetAt = now + 60

            -- Gil near the cap can only be a bug at this stage (bots earn
            -- tens of thousands): reset it to a typical purse and log it.
            local gil = bot:getGil()
            if gil > BOT_GIL_SANITY_CAP then
                bot:setGil(BOT_GIL_RESET_TO)
                xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'item', 'gil_reset',
                    string.format('%s had %d gil - a bug - reset to %d', bot:getName(), gil, BOT_GIL_RESET_TO),
                    { from = gil, to = BOT_GIL_RESET_TO })
            end

            if not bot:hasStatusEffect(xi.effect.SIGNET) and not bot:isDead() then
                local nation = bot:getNation()
                bot:delStatusEffectsByFlag(xi.effectFlag.INFLUENCE, true)
                bot:addStatusEffect(xi.effect.SIGNET, { duration = (bot:getRank(nation) + GetNationRank(nation) + 3) * 3600, origin = bot })
            end

            -- A cheer from the website still running: its buff on (worldbots_cheer.lua).
            if xi.worldbots.cheer then
                xi.worldbots.cheer.keep(bot)
            end
        end

        local currentPos = { x = bot:getXPos(), y = bot:getYPos(), z = bot:getZPos() }
        local moving     = state.lastPos ~= nil and distance(currentPos, state.lastPos) > 0.05
        state.lastPos    = currentPos

        local zoned = false

        -- Out of an event it can't end itself (a battlefield's cutscene), and
        -- tidied up after a battlefield (worldbots_bcnm.lua).
        if xi.worldbots.bcnm and xi.worldbots.bcnm.afterStep(bot, charId, state, now) then
            goto continue
        end

        if bot:isDead() then
            deathStep(charId, state, now)
            goto continue
        elseif state.deadSince then
            state.deadSince, state.raiseSeenAt = nil, nil -- back on its feet (raised)
        end

        local onBattlefieldRun = xi.worldbots.bcnm and xi.worldbots.bcnm.busy(charId)

        -- A caster in a party missing spells: off to buy them.
        if not onBattlefieldRun then
            spellErrand(bot, charId, state, now)
        end

        -- Hasn't left one small area in a while: somewhere it can't walk out of?
        -- (Not in a battlefield: an arena is walled in by design. Nor on a
        -- linkshell event: it's where its NM is - Testsch, a Geomancer resting
        -- MP behind King Arthro on its shore, was "rescued" 200 yalms away.)
        local onEvent = xi.worldbots.endgame and xi.worldbots.endgame.inEvent and xi.worldbots.endgame.inEvent(charId)
        if not bot:isEngaged() and not onBattlefieldRun and not onEvent and strandedCheck(bot, charId, state, now, currentPos) then
            goto continue -- warped home: the entity is gone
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
            if state.leavePartyAfterFight then
                xi.worldbots.party.sponsorLeave(bot, charId, now) -- (its sponsor asked mid-fight)
            end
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

        -- Potions, cures, food, Reraise (worldbots_items.lua).
        if xi.worldbots.items then
            xi.worldbots.items.step(bot, charId, state, now)
        end

        -- A job its campaign or sponsor insists on, and it's on another: off
        -- to change between fights, not only when it next picks a goal
        -- (Viridescent levelled MNK in Kuftal for half an hour on a PUP
        -- campaign - aggressive crabs kept her from ever reaching her camp).
        -- What it was doing is kept and resumed after (an errand).
        if not state.inCombat and now >= (state.jobInsistCheckAt or 0) then
            state.jobInsistCheckAt = now + 60
            local want = xi.worldbots.campaign.jobOverride(bot)
            local goal = state.goal
            if want and bot:getMainJob() ~= want.main and now >= (state.jobsRetryAt or 0) and
               (goal == nil or goal.kind ~= 'jobs') and not (xi.worldbots.endgame and xi.worldbots.endgame.inEvent(charId)) and
               not xi.worldbots.party.holdsTogether(bot, charId, now) then
                diag(charId, 'on job %d, told to play %d - going to change now', bot:getMainJob(), want.main)
                if goal and not state.resumeGoal and goal.kind ~= 'level' then
                    local copy = {}
                    for k, v in pairs(goal) do
                        copy[k] = v
                    end
                    state.resumeGoal = copy -- (a levelling goal is re-picked on the new job instead)
                end
                state.goal, state.nextGoalCheckAt = nil, nil
                clearMovement(state)
            end
        end

        -- A Geomancer not engaged, whatever its goal (a linkshell event's wait),
        -- resting or not - ahead of a boss fight's positioning, which holds a
        -- resting caster still: its luopan looked after while its party fights
        -- (Life Cycle, a new one when it falls - Testsch sat resting behind King
        -- Arthro while its luopan drained away), recalled once the fight's over.
        -- Its camped NM up and ours, whatever this tick does (worldbots_nm.lua).
        xi.worldbots.nm.watch(bot, charId, state, now)
        -- Its story so far, once (worldbots_quests.lua: a 75 from before quests
        -- existed gets rank 6 and Zilart to the Sky; every bot keeps its areas).
        if xi.worldbots.quests and not state.storyChecked2 then
            state.storyChecked2 = true
            pcall(xi.worldbots.quests.backfill, bot)
        end

        local geoTurn = false
        if not moving and not bot:isEngaged() and bot:getMainJob() == xi.job.GEO and now >= (state.nextGeoAt or 0) then
            state.nextGeoAt = now + ACTION_CHECK_SEC
            geoTurn = not IsBotCasting(charId) and xi.worldbots.magic.geomancer(bot, charId, state, now)
        end

        if geoTurn then
            -- a Geomancer's colure, luopan or one of its abilities (worldbots_geo.lua)
        elseif xi.worldbots.strategy and xi.worldbots.strategy.positionStep(bot, charId, state, now) then
            -- an endgame boss fight: tanks in front, the rest behind (worldbots_strategy.lua)
        elseif
            not (xi.worldbots.endgame and xi.worldbots.endgame.dynaPressing and xi.worldbots.endgame.dynaPressing(charId, now)) and
            xi.worldbots.party.pullStep(bot, charId, state, now)
        then
            -- the party's puller bringing a mob back to camp (worldbots_party.lua)
        elseif xi.worldbots.party.assistStep(bot, charId, state, now) then
            -- a party member is under attack: everyone helps, ahead of anything else (worldbots_party.lua)
        elseif xi.worldbots.endgame and xi.worldbots.endgame.dynaStep and xi.worldbots.endgame.dynaStep(bot, charId, state, now) then
            -- (a Dynamis run: on to its statue or megaboss)
        elseif state.inCombat and escapeWithItem(bot, charId, state, now, zoneId) then
            goto continue -- warped out: the entity is gone
        elseif state.inCombat then
            -- fighting
        elseif xi.worldbots.bcnm and xi.worldbots.bcnm.step(bot, charId, state, now, zoneId) then
            -- on a battlefield run: gathering, entering, fighting, the crate (worldbots_bcnm.lua)
        elseif not tester and xi.worldbots.craft and xi.worldbots.craft.step(bot, charId, state, now) then
            -- synthesising (worldbots_craft.lua)
        elseif not tester and not (xi.worldbots.endgame and xi.worldbots.endgame.inDynamis and xi.worldbots.endgame.inDynamis(bot)) and xi.worldbots.nm.opportunity(bot, charId, state, now, zoneId) then
            -- an NM up nearby with a drop it doesn't have: going for it, then back to levelling (worldbots_nm.lua)
        elseif xi.worldbots.nm.campTargetUp(charId, state, zoneId) and xi.worldbots.nm.step(bot, charId, state, now, zoneId) then
            -- the NM it's camping is up: straight for it, wherever it is (worldbots_nm.lua)
        elseif combatStep(bot, charId, state, now, moving) then
            -- resting or closing in on prey this tick
        elseif xi.worldbots.nm.step(bot, charId, state, now, zoneId) then
            -- camping an NM: killing placeholders, popping it, or going for it (worldbots_nm.lua)
        elseif xi.worldbots.party.step(bot, charId, state, now, moving) then
            -- a party member following, assisting or resting (worldbots_party.lua)
        elseif (state.travel or state.walk) and xi.worldbots.party.holdForParty(bot, charId, state, now) then
            -- a party leader waiting for the party to catch up before walking on (worldbots_party.lua)
        elseif state.travel and not state.warpChecked and not moving and warpReady(bot, state, now) and state.goal and
               state.goal.zoneId ~= zoneId and state.warpRecheckZone ~= zoneId then
            -- Set off mid-fight, so no warp was judged for this zone: re-plan
            -- the trip now (plan judges one first) - once per zone.
            state.warpRecheckZone = zoneId
            state.travel = nil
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

    -- Battlefield treks with no road (ENMs - worldbots_bcnm.lua): only now,
    -- with this zone's bots all done for the tick.
    if xi.worldbots.bcnm and xi.worldbots.bcnm.flushWarps then
        xi.worldbots.bcnm.flushWarps()
    end
end

-- For the worldbots_* modules: shared access to the AI scratch state.
xi.worldbots.internal =
{
    getState         = getState,
    peekState        = function(charId)
        return states[charId] -- (nil if it has none - unlike getState, makes none)
    end,
    setGoal          = setGoal,
    pickLevelingZone = function(bot, zoneId)
        return pickLevelingZone(bot, zoneId)
    end,
    -- The leader's scored options ({ zoneId, quality, utility, hops, safe },
    -- best first) - for choosing a camp that suits every member (party.lua).
    levelingOptions = function(bot, zoneId)
        local _, list = levelingOptions(bot, zoneId)
        return list
    end,
    partyHopDecay = function(bot)
        return PARTY_HOP_DECAY + PARTY_HOP_READY * xi.worldbots.party.readiness(bot, bot:getID(), GetSystemTime())
    end,
}

return xi.worldbots
