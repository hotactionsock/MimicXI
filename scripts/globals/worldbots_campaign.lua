-----------------------------------
-- xi.worldbots.campaign - a bot's "big goal", and what its sponsor controls.
--
-- A campaign takes over how a bot picks what to do next (worldbots.lua
-- pickGoal) until it's done, or until CAP_ONLINE_SEC of time online:
--   level <job> <level>   play that job and earn EXP on it - still shopping
--                         and using the Auction House for gear as it levels,
--                         but no crafting, NM or city detours (parties still
--                         welcome - they're the best EXP)
--   craft <craft> <level> take up that craft and craft whenever it can,
--                         levelling in between to keep gil coming in
--   nm <count> [mobid]    hunt notorious monsters: with a mob id, that NM
--                         (any of its spawn points) <count> times; without,
--                         the best one for gear it can find, <count> of them
--                         it can whenever it can, until it has beaten <count>
--   zone <zoneid> <hours> train in that zone for that many hours (online)
--   farm <count> <mobid> <itemid>
--                         hunt that monster (any of that name in its zone) until
--                         it has <count> more of the item - for a wished-for
--                         drop from an ordinary monster (an NM's goes as nm)
--   treasure <count> [any|locked|gold]
--                         hunt for treasure: grind monsters at its level in
--                         zones that drop caskets until it has opened <count>
--                         of that grade (any casket / a locked one - brown or
--                         gold / Gold only). At 75 that's limit points and
--                         endgame gear in one: Gold casket gear follows the
--                         monster's level (caskets.lua rarePoolForLevel), and
--                         a THF in the party makes Gold far likelier. Parties
--                         welcome - with peers: a capped bot on this campaign
--                         isn't anyone's synced-down mentor.
-- Campaigns are set by a bot's sponsor from the website (or a GM), and later
-- by public votes. Kept as char vars on the bot, so they survive restarts and
-- the website can read them - and set them while the bot is resting:
--   WB_C_KIND   0 none, 1 level, 2 craft, 3 nm, 4 zone, 5 treasure, 6 farm,
--               7 story, 8 merits, 9 gather, 10 fish, 11 gil
--               (merits: B merit points from limit points, at 75; gather: B
--               items by HELM, A = xi.helmType or 0 for any (digging too);
--               fish: B fish caught; gil: B gil earned - only what comes in,
--               WB_C_ITEM0 holds the gil it last saw, plus one)
--   WB_C_A      job id / craft skill id / NM mob id (0 = any) / zone id / casket grade / mob id
--   WB_C_B      target level / craft level / NM count / hours / caskets
--   WB_C_START  Unix time it began
--   WB_C_TIME   seconds online since it began (the cap counts these)
--   WB_C_PROG   progress the tick counts itself: NMs beaten, seconds in the zone,
--               caskets opened
--   WB_C_LP     a treasure hunt's limit points earned so far
--   WB_C_GOLD   ...and Gold caskets opened (whatever grade it's after)
--   WB_C_SRC    who set it: 1 sponsor, 2 vote, 3 GM
--
-- Sponsor controls (also char vars on the bot - see sponsor commands in
-- scripts/commands/worldbot.lua, run from the website through the console):
--   WB_S_MAIN, WB_S_SUB   jobs it must play (0 = its own choice); a level
--                         campaign's job comes first
--   WB_S_HOLD             Unix time "keep online" was switched on (0 = off):
--                         its play session doesn't end while held - as long
--                         as held bots stay within HOLD_SHARE of the online
--                         population; past that, the most recently held lose
--                         it first, so the usual rotation keeps going
--   WB_S_BAN_<charid>     1 = never party with that bot
--
-- Queued campaigns and the wishlist (its sponsor's, from the website):
--   WB_CQ<i>_KIND/_A/_B/_ITEM/_SRC   i = 1..QUEUE_MAX: campaigns started in
--                         turn as each one ends (done, out of time, called off)
--   WB_W<i>_ITEM/_MOB     i = 1..WISH_MAX: gear it's after, and the NM that
--                         drops it - with no campaign and nothing queued it
--                         hunts the first it doesn't own yet (an NM item hunt
--                         for one), then the next: O. Kotes, then Fuma Kyahan
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.campaign = xi.worldbots.campaign or {}

local campaign = xi.worldbots.campaign

local CAP_ONLINE_SEC = 48 * 60 * 60
local TICK_SEC       = 60
local HOLD_SHARE     = 0.3
local HOLD_CHECK_SEC = 60
local CRAFT_MIN_GIL  = 1500 -- worldbots_craft.lua: below this it can't craft, so it levels
local CRAFT_LEVEL_BETWEEN_SEC = 15 * 60 -- a crafting campaign levels this long between sessions
local CRAFT_MAX_LEVEL = 100 -- a campaign's craft becomes its main craft, which can go to 100 (worldbots_craft.lua)
local MAX_JOB_LEVEL  = 75
local MAX_NM_COUNT   = 20
local MAX_ZONE_HOURS = 24
local MAX_CASKETS    = 30
local QUEUE_MAX      = 3
local WISH_MAX       = 5
local Q_FIELDS       = { 'KIND', 'A', 'B', 'ITEM', 'SRC' }

campaign.LEVEL = 1
campaign.CRAFT = 2
campaign.NM    = 3
campaign.ZONE  = 4
campaign.TREASURE = 5
campaign.FARM     = 6
campaign.STORY    = 7 -- (asked for 2026-11-26: the sponsor picks which story - nation / Zilart / CoP / ToAU / quests)
campaign.MERITS   = 8 -- (asked for 2026-12-03 with GATHER, FISH and GIL)
campaign.GATHER   = 9
campaign.FISH     = 10
campaign.GIL      = 11
local MAX_MERITS  = 30
local MAX_GATHER  = 99
local MAX_FISH    = 99
local MIN_GIL     = 1000
local MAX_GIL     = 10000000
local MERIT_LEVEL = 75
local GIL_GATHER_EVERY_SEC = 45 * 60 -- a gil campaign gathers (to sell) this often, levelling between
local HELM_TOKENS = { mining = 'MINING', logging = 'LOGGING', harvesting = 'HARVESTING', excavation = 'EXCAVATION' }
local function helmTypeOf(token)
    token = string.lower(tostring(token or 'any'))
    if token == 'any' or token == '0' then
        return 0
    end
    local key = HELM_TOKENS[token]
    return key and xi.helmType and xi.helmType[key] or nil
end
local function helmText(helmType)
    for token, key in pairs(HELM_TOKENS) do
        if xi.helmType and xi.helmType[key] == helmType then
            return token
        end
    end
    return nil
end
local STORY_MAX   = 10
local FARM_LEVEL_OVER = 3 -- a farm (or wish) waits until the monster is at most this far above it
campaign.CASKET_ZONE_BIAS = 0.15 -- a treasure hunt rates zones without caskets this much as much

-- Casket grades a treasure hunt can be after (WB_C_A), and what each casket
-- (caskets.lua dropTypes: 1 temp/blue, 2 item/brown, 4 rare/gold) counts as.
campaign.GRADE_ANY    = 1
campaign.GRADE_LOCKED = 2
campaign.GRADE_GOLD   = 3
local GRADE_TOKENS = { any = 1, casket = 1, caskets = 1, locked = 2, brown = 2, gold = 3 }
local GRADE_TEXT   = { 'treasure casket', 'locked casket', 'Gold casket' }
local DROP_GRADE   = { [1] = 1, [2] = 2, [4] = 3 }

campaign.SPONSOR = 1
campaign.VOTE    = 2
campaign.GM      = 3
campaign.SELF    = 4 -- its own upgrade plan (the website's upgrade planner: WB_A<i>_ITEM/_MOB)

-- Its own upgrades (asked for 2026-11-25: "bots should look at WS/Idle/TP sets
-- and plan to upgrade their sets - easiest first"): the website's upgrade
-- planner (tools/web_creator/upgrade_planner.py) leaves up to SELF_MAX
-- farm targets (WB_A<i>_ITEM/_MOB) - taken on one at a time when it has
-- nothing its sponsor asked for, isn't in a party or an event, and hasn't done
-- one for SELF_REST_SEC; each for SELF_CAP_SEC of play at most.
local SELF_MAX       = 3
local SELF_CAP_SEC   = 2 * 60 * 60
local SELF_REST_SEC  = 3 * 60 * 60
local SELF_MIN_LEVEL = 30

-- The Sky's prep (asked for 2026-11-25: "loosen farm, ask them to bring
-- more party members for pop item farms" - "for all 4 sky gods"): what a
-- member after a God's drops goes and gets for its linkshell, with free 75s
-- from it along (SKY_PARTY_MAX in all; SKY_PARTY_MIN before it starts):
--   Byakko  Chunk of Diorite - a farm, the Aura Statues (Lv 81-84; for Ullikummi)
--   Genbu   Ro'Maeve Spring Water - a farm, the Aura Pots (for the Ollas)
--   Seiryu  Gem of the East - an NM hunt: Steam Cleaner, brought up by
--           killing the Detectors (its placeholders: endgame.NMS phIds)
--   Suzaku  Gem of the South - an NM hunt: Brigandish Blade, popped with a
--           Curtana it picks up first (worldbots_nm.lua 'fetch')
-- (Mother Globe and Faust, the other two stones, are on timers: the
-- linkshell's events.) Monsters up to SKY_FARM_OVER above it, with its
-- party; done when anyone in the party has the item; the party let go then.
local SKY_FARM_ITEMS  = { [2388] = 'Chunk of Diorite', [1195] = "Ro'Maeve Spring Water", [1418] = 'Gem of the East', [1420] = 'Gem of the South' }
local SKY_FARM_OVER   = 9 -- (Aura Statues: 81-84)
local SKY_PARTY_MIN   = 3
local SKY_PARTY_MAX   = 6
local SKY_MIN_LEVEL   = 75
local SKY_RECRUIT_SEC = 120

local KIND_NAMES = { 'level', 'craft', 'nm', 'zone', 'treasure', 'farm', 'story', 'merits', 'gather', 'fish', 'gil' }

local CRAFTS =
{
    [49] = 'Woodworking', [50] = 'Smithing', [51] = 'Goldsmithing', [52] = 'Clothcraft',
    [53] = 'Leathercraft', [54] = 'Bonecraft', [55] = 'Alchemy', [56] = 'Cooking',
}

-- WB_C_ITEM / WB_C_ITEM0: an NM hunt for an item from its drop table - the
-- item, and how many it owned when the hunt began (progress is what it has
-- gained since, never going back down if it sells one).
-- WB_C_NM*: an NM hunt's live status for the website (campaign.nmStatus) -
-- the NM (STATE, DUE) and the partner nearest to coming up (PID, PSTATE,
-- PDUE), as of AT. STATE: 1 up, 2 up and someone else's, 3 on its respawn
-- timer (due at DUE), 4 no timer (a partner's turn, or it pops another way).
local VARS = { 'WB_C_KIND', 'WB_C_A', 'WB_C_B', 'WB_C_START', 'WB_C_TIME', 'WB_C_PROG', 'WB_C_SRC', 'WB_C_ITEM', 'WB_C_ITEM0',
               'WB_C_NMAT', 'WB_C_NMSTATE', 'WB_C_NMDUE', 'WB_C_NMPID', 'WB_C_NMPSTATE', 'WB_C_NMPDUE',
               'WB_C_LP', 'WB_C_GOLD' }

-----------------------------------
-- Reading and describing
-----------------------------------

local function jobAbbr(job)
    for name, id in pairs(xi.job) do
        if id == job then
            return name
        end
    end

    return tostring(job)
end

function campaign.jobId(token)
    if token == nil then
        return nil
    end

    local id = tonumber(token) or xi.job[string.upper(token)]
    return id and id > 0 and id < 23 and id or nil
end

function campaign.craftId(token)
    local id = tonumber(token)
    if id and CRAFTS[id] then
        return id
    end

    for skillId, name in pairs(CRAFTS) do
        if token and string.lower(name) == string.lower(token) then
            return skillId
        end
    end

    return nil
end

-- A chosen NM's name as people write it ("Leaping Lizzy"), or nil.
local function nmName(mobId)
    local mob = mobId and mobId > 0 and GetMobByID(mobId) or nil
    return mob and (mob:getName():gsub('_', ' ')) or nil
end

-- The bot's campaign, or nil.
function campaign.get(bot)
    local kind = bot:getCharVar('WB_C_KIND')
    if kind < 1 or kind > #KIND_NAMES then
        return nil
    end

    return
    {
        kind  = kind,
        a     = bot:getCharVar('WB_C_A'),
        b     = bot:getCharVar('WB_C_B'),
        start = bot:getCharVar('WB_C_START'),
        time  = bot:getCharVar('WB_C_TIME'),
        prog  = bot:getCharVar('WB_C_PROG'),
        src   = bot:getCharVar('WB_C_SRC'),
        item  = bot:getCharVar('WB_C_ITEM'),
        item0 = bot:getCharVar('WB_C_ITEM0'),
    }
end

function campaign.describe(c)
    if c == nil then
        return 'no campaign'
    end

    if c.kind == campaign.LEVEL then
        return string.format('level %s to %d', jobAbbr(c.a), c.b)
    elseif c.kind == campaign.CRAFT then
        return string.format('raise %s to %d', CRAFTS[c.a] or 'a craft', c.b)
    elseif c.kind == campaign.NM and c.item > 0 then
        local item = GetReadOnlyItem(c.item)
        local itemText = item and xi.worldbots.log.humanName(item:getName()) or 'an item'
        return string.format('get %s from %s', c.b == 1 and itemText or (c.b .. ' ' .. itemText), nmName(c.a) or 'a chosen NM')
    elseif c.kind == campaign.NM then
        local name = nmName(c.a)
        if name then
            return c.b == 1 and string.format('beat %s', name) or string.format('beat %s %d times', name, c.b)
        end

        return string.format('beat %d notorious monster%s', c.b, c.b == 1 and '' or 's')
    elseif c.kind == campaign.TREASURE then
        return string.format('open %d %s%s', c.b, GRADE_TEXT[c.a] or 'treasure casket', c.b == 1 and '' or 's')
    elseif c.kind == campaign.STORY then
        local Q = xi.worldbots.quests
        return string.format('complete %d %s', c.b, Q and Q.CATEGORY_TEXT[c.a] or 'missions')
    elseif c.kind == campaign.MERITS then
        return string.format('earn %d merit point%s', c.b, c.b == 1 and '' or 's')
    elseif c.kind == campaign.GATHER then
        local what = helmText(c.a)
        return string.format('gather %d item%s%s', c.b, c.b == 1 and '' or 's', what and (' by ' .. what) or '')
    elseif c.kind == campaign.FISH then
        return string.format('catch %d fish', c.b)
    elseif c.kind == campaign.GIL then
        return string.format('earn %d gil', c.b)
    elseif c.kind == campaign.FARM then
        local item = c.item > 0 and GetReadOnlyItem(c.item)
        local itemText = item and xi.worldbots.log.humanName(item:getName()) or 'an item'
        local mob = GetMobByID(c.a)
        return string.format('get %s from the %s in %s', c.b == 1 and itemText or (c.b .. ' ' .. itemText),
            nmName(c.a) or 'chosen monster', mob and GetBotZoneName(mob:getZoneID()) or 'their zone')
    else
        return string.format('train in %s for %d hour%s', GetBotZoneName(c.a), c.b, c.b == 1 and '' or 's')
    end
end

-- Where it's got to: current, target (same units), done?
function campaign.progress(bot, c)
    if c.kind == campaign.LEVEL then
        local level = bot:getJobLevel(c.a)
        return level, c.b, level >= c.b
    elseif c.kind == campaign.CRAFT then
        local skills = GetBotCraftSkills and GetBotCraftSkills(bot:getID()) or {}
        local s = skills[c.a - 48]
        local level = s and math.floor(s.level) or 0
        return level, c.b, level >= c.b
    elseif c.kind == campaign.MERITS then
        local points = math.floor(bot:getCharVar('WB_C_LP') / 10000)
        return points, c.b, points >= c.b
    elseif c.kind == campaign.NM or c.kind == campaign.TREASURE or c.kind == campaign.FARM or c.kind == campaign.STORY or
        c.kind == campaign.GATHER or c.kind == campaign.FISH or c.kind == campaign.GIL
    then
        return c.prog, c.b, c.prog >= c.b
    else
        return math.floor(c.prog / 3600), c.b, c.prog >= c.b * 3600
    end
end

-----------------------------------
-- Starting and ending
-----------------------------------

local function clearVars(bot)
    for _, var in ipairs(VARS) do
        bot:setCharVar(var, 0)
    end
end

-- Checks a campaign request. Returns kind, a, b (and, for an NM hunt for
-- an item, the item) or nil, reason.
function campaign.validate(bot, kindName, arg1, arg2, arg3)
    if kindName == 'level' then
        local job, level = campaign.jobId(arg1), tonumber(arg2)
        if job == nil then
            return nil, 'unknown job ' .. tostring(arg1)
        end

        level = level and math.floor(level)
        if level == nil or level < 2 or level > MAX_JOB_LEVEL then
            return nil, string.format('the target level must be 2..%d', MAX_JOB_LEVEL)
        end

        if bot and bot:getJobLevel(job) >= level then
            return nil, string.format('%s is already level %d', jobAbbr(job), bot:getJobLevel(job))
        end

        return campaign.LEVEL, job, level
    elseif kindName == 'craft' then
        local craft, level = campaign.craftId(arg1), tonumber(arg2)
        if craft == nil then
            return nil, 'unknown craft ' .. tostring(arg1)
        end

        level = level and math.floor(level)
        if level == nil or level < 1 or level > CRAFT_MAX_LEVEL then
            return nil, string.format('the target craft level must be 1..%d', CRAFT_MAX_LEVEL)
        end

        return campaign.CRAFT, craft, level
    elseif kindName == 'nm' then
        local count = tonumber(arg1)
        count = count and math.floor(count)
        if count == nil or count < 1 or count > MAX_NM_COUNT then
            return nil, string.format('the NM count must be 1..%d', MAX_NM_COUNT)
        end

        local mobId = 0
        if arg2 ~= nil then
            mobId = tonumber(arg2)
            local mob = mobId and GetMobByID(mobId)
            if mob == nil or not mob:isNM() then
                return nil, 'that is not a notorious monster: ' .. tostring(arg2)
            end
        end

        local itemId = arg3 and tonumber(arg3) or 0
        if itemId ~= 0 then
            if mobId == 0 or itemId == nil or GetReadOnlyItem(itemId) == nil then
                return nil, 'an item hunt needs the NM and a real item id'
            end
        end

        return campaign.NM, mobId, count, itemId
    elseif kindName == 'zone' then
        local zoneId, hours = tonumber(arg1), tonumber(arg2)
        hours = hours and math.floor(hours)
        if zoneId == nil or GetBotZoneName(zoneId) == nil or GetBotZoneName(zoneId) == '' then
            return nil, 'unknown zone ' .. tostring(arg1)
        end

        if hours == nil or hours < 1 or hours > MAX_ZONE_HOURS then
            return nil, string.format('the hours must be 1..%d', MAX_ZONE_HOURS)
        end

        return campaign.ZONE, zoneId, hours
    elseif kindName == 'treasure' then
        local count = tonumber(arg1)
        count = count and math.floor(count)
        if count == nil or count < 1 or count > MAX_CASKETS then
            return nil, string.format('the casket count must be 1..%d', MAX_CASKETS)
        end

        local grade = arg2 and (GRADE_TOKENS[string.lower(arg2)] or tonumber(arg2)) or campaign.GRADE_ANY
        if grade == nil or GRADE_TEXT[grade] == nil then
            return nil, 'the casket grade is any, locked or gold'
        end

        return campaign.TREASURE, grade, count
    elseif kindName == 'farm' then
        local count, mobId, itemId = tonumber(arg1), tonumber(arg2), tonumber(arg3)
        count = count and math.floor(count)
        if count == nil or count < 1 or count > MAX_NM_COUNT then
            return nil, string.format('the item count must be 1..%d', MAX_NM_COUNT)
        end
        if mobId == nil or GetMobByID(mobId) == nil then
            return nil, 'no such monster: ' .. tostring(arg2)
        end
        if itemId == nil or GetReadOnlyItem(itemId) == nil then
            return nil, 'no such item: ' .. tostring(arg3)
        end
        return campaign.FARM, mobId, count, itemId
    elseif kindName == 'story' then
        -- story <nation|zilart|cop|toau|quests> <count>
        local Q = xi.worldbots.quests
        local cat = nil
        for i, key in ipairs(Q and Q.CATEGORIES or {}) do
            if key == string.lower(tostring(arg1)) or tostring(i) == tostring(arg1) then
                cat = i
            end
        end
        if cat == nil then
            return nil, 'the story is nation, zilart, cop, toau or quests'
        end
        local count = tonumber(arg2)
        count = count and math.floor(count)
        if count == nil or count < 1 or count > STORY_MAX then
            return nil, string.format('the count must be 1..%d', STORY_MAX)
        end
        local why = bot and Q.storyBlocked(bot, Q.CATEGORIES[cat])
        if why then
            return nil, why
        end
        return campaign.STORY, cat, count
    elseif kindName == 'merits' then
        local count = tonumber(arg1)
        count = count and math.floor(count)
        if count == nil or count < 1 or count > MAX_MERITS then
            return nil, string.format('the merit points must be 1..%d', MAX_MERITS)
        end
        if bot and bot:getMainLvl() < MERIT_LEVEL then
            return nil, string.format('merit points need level %d (it is %d)', MERIT_LEVEL, bot:getMainLvl())
        end
        return campaign.MERITS, 0, count
    elseif kindName == 'gather' then
        local count = tonumber(arg1)
        count = count and math.floor(count)
        if count == nil or count < 1 or count > MAX_GATHER then
            return nil, string.format('the item count must be 1..%d', MAX_GATHER)
        end
        local helmType = helmTypeOf(arg2)
        if helmType == nil then
            return nil, 'gather by any, mining, logging, harvesting or excavation'
        end
        return campaign.GATHER, helmType, count
    elseif kindName == 'fish' then
        local count = tonumber(arg1)
        count = count and math.floor(count)
        if count == nil or count < 1 or count > MAX_FISH then
            return nil, string.format('the fish count must be 1..%d', MAX_FISH)
        end
        return campaign.FISH, 0, count
    elseif kindName == 'gil' then
        local amount = tonumber(arg1)
        amount = amount and math.floor(amount)
        if amount == nil or amount < MIN_GIL or amount > MAX_GIL then
            return nil, string.format('the gil must be %d..%d', MIN_GIL, MAX_GIL)
        end
        return campaign.GIL, 0, amount
    end

    return nil, 'campaigns are: level <job> <level>, craft <craft> <level>, nm <count> [mobid], zone <zoneid> <hours>, treasure <count> [any|locked|gold], farm <count> <mobid> <itemid>, story <nation|zilart|cop|toau|quests> <count>, merits <count>, gather <count> [any|mining|logging|harvesting|excavation], fish <count>, gil <amount>'
end

-- Who to credit in the public log - a role, never an account name (the
-- website sends 'sponsor' or 'admin'; a GM in game sends nothing).
local function credit(byName)
    if byName == nil or byName == '' then
        return nil
    end

    return byName == 'sponsor' and 'their sponsor' or 'a GM'
end

-- Starts a campaign (replacing any). byName says who chose it (see credit).
function campaign.start(bot, kind, a, b, src, byName, item, fromQueue)
    if campaign.get(bot) then
        campaign.finish(bot, 'cancelled', byName, true) -- replaced by the new one
    end

    clearVars(bot)
    bot:setCharVar('WB_C_KIND', kind)
    bot:setCharVar('WB_C_A', a)
    bot:setCharVar('WB_C_B', b)
    bot:setCharVar('WB_C_START', GetSystemTime())
    bot:setCharVar('WB_C_SRC', src or campaign.GM)
    if (kind == campaign.NM or kind == campaign.FARM) and item and item > 0 then
        bot:setCharVar('WB_C_ITEM', item)
        bot:setCharVar('WB_C_ITEM0', bot:getItemCount(item))
    end
    if kind == campaign.GIL then
        bot:setCharVar('WB_C_ITEM0', bot:getGil() + 1) -- (only gil that comes in counts - campaign.tick)
    end

    local c = campaign.get(bot)

    -- A crafting campaign makes that craft its main one.
    if kind == campaign.CRAFT then
        bot:setCharVar('[WB]CraftMain', a)
    end

    local text = campaign.describe(c)
    xi.worldbots.log.event(bot, xi.worldbots.log.MILESTONE, 'campaign', 'started',
        string.format('%s set out to %s%s', bot:getName(), text, credit(byName) and (' - chosen by ' .. credit(byName)) or ''),
        { kind = KIND_NAMES[kind], a = a, b = b, by = credit(byName), src = src })

    -- Drop what it's doing and plan afresh.
    local state = xi.worldbots.internal.getState(bot:getID(), GetSystemTime())
    if state then
        state.jobsRetryAt = 0 -- a level campaign's job change is due now (worldbots_jobs.lua)
        if state.goal and state.goal.kind ~= 'jobs' then
            state.goal = nil
        end
    end

    -- Its focus from now: out of its party if the campaign is a solo one.
    campaign.enforceFocus(bot, bot:getID(), GetSystemTime())

    return c
end

-- Ends it: 'done', 'expired' (the online cap) or 'cancelled' - and moves on
-- to the next queued campaign or wish (not when a new one replaces it).
function campaign.finish(bot, outcome, byName, noAdvance)
    local c = campaign.get(bot)
    if c == nil then
        return
    end

    local text = campaign.describe(c)
    local message
    if outcome == 'done' then
        message = string.format('%s achieved their campaign: %s', bot:getName(), text)
        local lp, gold = bot:getCharVar('WB_C_LP'), bot:getCharVar('WB_C_GOLD')
        if c.kind == campaign.TREASURE or c.kind == campaign.MERITS then
            local extras = {}
            if gold > 0 and c.a ~= campaign.GRADE_GOLD then
                table.insert(extras, string.format('%d Gold', gold))
            end

            if lp > 0 and c.kind == campaign.TREASURE then
                table.insert(extras, string.format('%d limit points', lp))
            end

            if #extras > 0 then
                message = message .. ' (' .. table.concat(extras, ', ') .. ' along the way)'
            end
        end
    elseif outcome == 'expired' then
        local current, target = campaign.progress(bot, c)
        message = string.format('%s ran out of time on their campaign to %s (%d of %d)', bot:getName(), text, current, target)
    elseif outcome == 'blocked' then
        -- (a story campaign that can't go on: byName carries why)
        local current, target = campaign.progress(bot, c)
        message = string.format('%s stopped their campaign to %s at %d of %d - %s', bot:getName(), text, current, target, tostring(byName))
    else
        message = string.format('%s\'s campaign to %s was called off%s', bot:getName(), text, credit(byName) and (' by ' .. credit(byName)) or '')
    end

    xi.worldbots.log.event(bot, outcome == 'done' and xi.worldbots.log.MILESTONE or xi.worldbots.log.NOTABLE, 'campaign', outcome, message,
        { kind = KIND_NAMES[c.kind], a = c.a, b = c.b, hours = math.floor(c.time / 3600) })
    clearVars(bot)

    -- A Sky farm's helpers: thanked and let go.
    if campaign.isSkyFarm(c) and bot:getPartySize() > 1 and xi.worldbots.party.isLeader(bot, bot:getID(), GetSystemTime()) then
        for _, m in ipairs(GetBotParty(bot:getID()) or {}) do
            if m.isBot and m.charId ~= bot:getID() then
                LeaveBotParty(m.charId)
            end
        end
    end

    -- A wish it ran out of time on goes to the back of the list (the next
    -- one gets a turn).
    if outcome == 'expired' and (c.kind == campaign.NM or c.kind == campaign.FARM) and c.item > 0 then
        local list = campaign.wishlist(bot)
        if list[1] and list[1].item == c.item and #list > 1 then
            table.insert(list, table.remove(list, 1))
            campaign.setWishlist(bot, list)
        end
    end

    if not noAdvance then
        campaign.advance(bot)
    end
end

-----------------------------------
-- The queue and the wishlist
-----------------------------------

function campaign.queue(bot)
    local list = {}
    for i = 1, QUEUE_MAX do
        local kind = bot:getCharVar('WB_CQ' .. i .. '_KIND')
        if kind >= 1 and kind <= 7 then
            table.insert(list, { kind = kind, a = bot:getCharVar('WB_CQ' .. i .. '_A'), b = bot:getCharVar('WB_CQ' .. i .. '_B'),
                                 item = bot:getCharVar('WB_CQ' .. i .. '_ITEM'), src = bot:getCharVar('WB_CQ' .. i .. '_SRC') })
        end
    end
    return list
end

local function setQueue(bot, list)
    for i = 1, QUEUE_MAX do
        local e = list[i] or {}
        for _, f in ipairs(Q_FIELDS) do
            bot:setCharVar('WB_CQ' .. i .. '_' .. f, e[string.lower(f)] or 0)
        end
    end
end

-- Adds one to the end (validated already: campaign.validate). False, why if full.
function campaign.enqueue(bot, kind, a, b, item, src)
    local list = campaign.queue(bot)
    if #list >= QUEUE_MAX then
        return false, string.format('the queue is full (%d)', QUEUE_MAX)
    end
    table.insert(list, { kind = kind, a = a, b = b, item = item or 0, src = src or campaign.GM })
    setQueue(bot, list)
    if campaign.get(bot) == nil then
        campaign.advance(bot)
    end
    return true
end

function campaign.unqueue(bot, n)
    local list = campaign.queue(bot)
    if n == nil then
        list = {}
    elseif list[n] then
        table.remove(list, n)
    else
        return false
    end
    setQueue(bot, list)
    return true
end

function campaign.describeQueued(e)
    return campaign.describe({ kind = e.kind, a = e.a, b = e.b, item = e.item or 0 })
end

function campaign.wishlist(bot)
    local list = {}
    for i = 1, WISH_MAX do
        local item = bot:getCharVar('WB_W' .. i .. '_ITEM')
        if item > 0 then
            table.insert(list, { item = item, mob = bot:getCharVar('WB_W' .. i .. '_MOB') })
        end
    end
    return list
end

function campaign.setWishlist(bot, list)
    for i = 1, WISH_MAX do
        bot:setCharVar('WB_W' .. i .. '_ITEM', list[i] and list[i].item or 0)
        bot:setCharVar('WB_W' .. i .. '_MOB', list[i] and list[i].mob or 0)
    end
end

-- Adds an item (dropped by that NM) to the end. False, why if it can't.
local function wishKind(mobId)
    local mob = mobId and GetMobByID(mobId)
    return (mob and mob:isNM()) and 'nm' or 'farm'
end

function campaign.wish(bot, mobId, itemId)
    local kind, why
    if wishKind(mobId) == 'nm' then
        kind, why = campaign.validate(bot, 'nm', 1, mobId, itemId)
    else
        kind, why = campaign.validate(bot, 'farm', 1, mobId, itemId)
    end
    if kind == nil then
        return false, why
    end
    local list = campaign.wishlist(bot)
    for _, w in ipairs(list) do
        if w.item == itemId then
            return false, 'it is on the wishlist already'
        end
    end
    if #list >= WISH_MAX then
        return false, string.format('the wishlist is full (%d)', WISH_MAX)
    end
    table.insert(list, { item = itemId, mob = mobId })
    campaign.setWishlist(bot, list)
    if campaign.get(bot) == nil then
        campaign.advance(bot)
    end
    return true
end

function campaign.unwish(bot, itemId)
    local list, out = campaign.wishlist(bot), {}
    for _, w in ipairs(list) do
        if itemId ~= nil and w.item ~= itemId then
            table.insert(out, w)
        end
    end
    campaign.setWishlist(bot, out)
    return #out < #list
end

-- Nothing on: the next queued campaign, else the first wish it doesn't own
-- yet (owned ones come off the list).
function campaign.advance(bot)
    if campaign.get(bot) then
        return false
    end

    local q = campaign.queue(bot)
    if q[1] then
        local e = table.remove(q, 1)
        setQueue(bot, q)
        campaign.start(bot, e.kind, e.a, e.b, e.src, e.src == campaign.SPONSOR and 'sponsor' or nil, e.item, true)
        return true
    end

    local list, keep = campaign.wishlist(bot), {}
    for _, w in ipairs(list) do
        if bot:getItemCount(w.item) == 0 then
            table.insert(keep, w)
        end
    end
    if #keep < #list then
        campaign.setWishlist(bot, keep)
    end
    -- The first it can take on: an ordinary monster too far above it waits
    -- (it levels meanwhile); an NM goes as an NM hunt (nm.lua judges those).
    for _, w in ipairs(keep) do
        local mob = GetMobByID(w.mob)
        if mob and wishKind(w.mob) == 'nm' then
            if campaign.validate(bot, 'nm', 1, w.mob, w.item) then
                campaign.start(bot, campaign.NM, w.mob, 1, campaign.SPONSOR, 'sponsor', w.item, true)
                return true
            end
        elseif mob and mob:getMainLvl() <= bot:getMainLvl() + FARM_LEVEL_OVER then
            campaign.start(bot, campaign.FARM, w.mob, 1, campaign.SPONSOR, 'sponsor', w.item, true)
            return true
        end
    end

    return campaign.selfUpgrade(bot)
end

-- Its own upgrade plan's next farm target (see SELF_MAX): nothing its sponsor
-- asked for is waiting (the caller has checked), so if it's free - not in a
-- party or an event, rested since the last one - the first it can take on.
function campaign.selfUpgrade(bot)
    local now = GetSystemTime()
    local missingAccess = xi.worldbots.quests and xi.worldbots.quests.access and xi.worldbots.quests.access(bot) or nil
    -- Only hold off self-upgrades for Rank 6 / Zilart Sky access, NOT CoP 29 (Sea):
    -- blocking on Sea prevented nearly every Lv 75 bot from farming Sky pop items!
    local needsSkyOrRank = missingAccess ~= nil and (missingAccess.rank or missingAccess.sky)
    if
        bot:getMainLvl() < SELF_MIN_LEVEL or
        bot:getPartySize() > 1 or
        now < bot:getCharVar('WB_A_NEXT') or
        needsSkyOrRank or
        (xi.worldbots.endgame and xi.worldbots.endgame.busy and xi.worldbots.endgame.busy(bot:getID()))
    then
        return false
    end

    for i = 1, SELF_MAX do
        local item, mobId = bot:getCharVar('WB_A' .. i .. '_ITEM'), bot:getCharVar('WB_A' .. i .. '_MOB')
        local mob = item > 0 and GetMobByID(mobId)
        if mob and bot:getItemCount(item) == 0 and not (SKY_FARM_ITEMS[item] and campaign.shellHolds(bot, item)) and
           not (xi.worldbots.quests and not xi.worldbots.quests.mayEnter(bot, mob:getZoneID())) then
            local kind = wishKind(mobId) == 'nm' and 'nm' or 'farm'
            local over = SKY_FARM_ITEMS[item] and bot:getMainLvl() >= SKY_MIN_LEVEL and SKY_FARM_OVER or FARM_LEVEL_OVER
            local ok = kind == 'nm' and campaign.validate(bot, 'nm', 1, mobId, item) or
                (kind == 'farm' and mob:getMainLvl() <= bot:getMainLvl() + over)
            if ok then
                bot:setCharVar('WB_A' .. i .. '_ITEM', 0) -- (one go each: the planner hands it back if still worth it)
                bot:setCharVar('WB_A_NEXT', now + SELF_REST_SEC)
                campaign.start(bot, kind == 'nm' and campaign.NM or campaign.FARM, mobId, 1, campaign.SELF, nil, item, true)
                return true
            end
        end
    end

    return false
end

-----------------------------------
-- Per bot (from xi.worldbots.onZoneTick)
-----------------------------------

-- A campaign is its focus: parties only for a levelling campaign (an NM hunt,
-- a crafting campaign or training in a zone is done alone - a party would
-- drag it off to the leader's camp), crafting sessions only for a crafting one.
function campaign.allowsParty(bot)
    local c = campaign.get(bot)
    return c == nil or c.kind == campaign.LEVEL or c.kind == campaign.TREASURE or c.kind == campaign.MERITS or
        campaign.isSkyFarm(c)
end

-- A farm or hunt for one of the Sky's pop items (SKY_FARM_ITEMS)?
function campaign.isSkyFarm(c)
    return c ~= nil and (c.kind == campaign.FARM or c.kind == campaign.NM) and SKY_FARM_ITEMS[c.item] ~= nil
end

-- Does anyone in its party (it too) hold the item?
local function partyHolds(bot, itemId)
    if bot:getItemCount(itemId) > 0 then
        return true
    end
    for _, m in ipairs(GetBotParty(bot:getID()) or {}) do
        local b = m.isBot and GetPlayerByID(m.charId)
        if b and b:getItemCount(itemId) > 0 then
            return true
        end
    end
    return false
end

-- Its endgame linkshell has one already (no need to get another)?
function campaign.shellHolds(bot, itemId)
    local lsId = xi.worldbots.linkshell.endgameOf(bot:getID())
    local info = lsId > 0 and xi.worldbots.linkshell.endgameInfo(lsId)
    for _, id in ipairs(info and info.members or {}) do
        local b = GetPlayerByID(id)
        if b and b:getItemCount(itemId) > 0 then
            return true
        end
    end
    return false
end

-- The Sky NM entry (worldbots_endgame.lua) for a mob, if it is one.
local function skyDefFor(mobId)
    for _, def in ipairs(xi.worldbots.endgame and xi.worldbots.endgame.NMS or {}) do
        if def.sky then
            local ok, id = pcall(function() return def.mobId or zones[xi.zone[def.zone]].mob[def.mob] end)
            if ok and id == mobId then
                return def
            end
        end
    end
    return nil
end

-- How far above it a farm's monster may be (2026-12-02 rule: Tough and
-- harder - anything above its level - only with a healer and a tank in the
-- party; Lv 80+ monsters only with a full balanced party):
--   alone, or a party lacking a healer or a tank  - its own level at most
--   a party with both                             - FARM_LEVEL_OVER + 2
--   a Sky farm's full balanced party (6)          - SKY_FARM_OVER
-- and never Lv 80+ short of a full balanced party (farmLevelOk).
local FULL_PARTY = 6
local HARD_MOB_LEVEL = 80

local function balancedParty(bot)
    return bot:getPartySize() >= SKY_PARTY_MIN and xi.worldbots.party.balanced(bot)
end

local function farmOver(bot, c)
    if not balancedParty(bot) then
        return 0
    end
    if campaign.isSkyFarm(c) and bot:getPartySize() >= FULL_PARTY then
        return SKY_FARM_OVER
    end
    return FARM_LEVEL_OVER + 2
end

-- May it fight a farm monster of this level now?
local function farmLevelOk(bot, c, mobLevel)
    if mobLevel > bot:getMainLvl() + farmOver(bot, c) then
        return false
    end
    return mobLevel < HARD_MOB_LEVEL or (bot:getPartySize() >= FULL_PARTY and balancedParty(bot))
end

-- Free 75s from its endgame linkshell asked along for a Sky farm (while it's
-- on its own; every SKY_RECRUIT_SEC at most): no campaign of their own, not
-- in a party, an event or a battlefield, not hired, crafting or banned.
local function recruitSkyParty(bot, charId, state, now, c)
    if now < (state.skyRecruitAt or 0) or bot:getPartySize() > 1 then
        return
    end
    state.skyRecruitAt = now + SKY_RECRUIT_SEC
    local lsId = xi.worldbots.linkshell.endgameOf(charId)
    local info = lsId > 0 and xi.worldbots.linkshell.endgameInfo(lsId)
    if not info then
        return
    end

    local picked, names = {}, {}
    local farmMob  = GetMobByID(c.a)
    local farmZone = farmMob and farmMob:getZoneID()
    -- Free members by what they bring: a healer and a tank first (no party
    -- without both - 2026-12-02), then anyone, up to a full six.
    local free = {}
    for _, id in ipairs(info.members or {}) do
        local m  = id ~= charId and IsBotCharacter(id) and GetPlayerByID(id)
        local st = m and xi.worldbots.internal.getState(id, now)
        if
            st and not m:isDead() and m:getMainLvl() >= SKY_MIN_LEVEL and m:getPartySize() <= 1 and
            campaign.get(m) == nil and not campaign.bans(charId, id) and
            not (farmZone and xi.worldbots.quests and not xi.worldbots.quests.mayEnter(m, farmZone)) and
            not (xi.worldbots.endgame and xi.worldbots.endgame.busy and xi.worldbots.endgame.busy(id)) and
            not (xi.worldbots.bcnm and xi.worldbots.bcnm.busy(id)) and
            not xi.worldbots.hire.isHired(st) and not (st.goal and st.goal.kind == 'craft') and
            now >= (st.noPartyUntil or 0)
        then
            local role = xi.worldbots.jobs.roleOf(m:getMainJob())
            local heal = role ~= 'tank' and xi.worldbots.party.healerRank(m:getMainJob(), m:getSubJob()) or nil
            table.insert(free, { id = id, name = m:getName(), role = heal and 'healer' or role, heal = heal })
        end
    end
    -- (A healer: a White Mage or Scholar first, else the party's stand-in
    -- order - RDM, SMN/WHM, DNC, BRD/WHM; worldbots_party.lua.)
    local ownRole = xi.worldbots.jobs.roleOf(bot:getMainJob())
    if ownRole ~= 'tank' and xi.worldbots.party.healerRank(bot:getMainJob(), bot:getSubJob()) then
        ownRole = 'healer'
    end
    local has = { [ownRole] = true }
    local function take(f)
        table.insert(picked, f.id)
        table.insert(names, f.name)
        has[f.role] = true
        f.taken = true
    end
    if not has.healer then
        table.sort(free, function(a, b) return (a.heal or 99) < (b.heal or 99) end)
    end
    for _, want in ipairs({ 'healer', 'tank' }) do
        for _, f in ipairs(free) do
            if not has[want] and f.role == want and not f.taken then
                take(f)
            end
        end
    end
    for _, f in ipairs(free) do
        if #picked + 1 >= SKY_PARTY_MAX then
            break
        end
        if not f.taken then
            take(f)
        end
    end
    if #picked + 1 < SKY_PARTY_MIN or not (has.healer and has.tank) then
        return -- (not enough of them free, or no healer or tank among them: asked again later)
    end

    xi.worldbots.party.stopSeeking(charId)
    FormBotParty(charId, picked)
    local ids = { charId }
    for _, id in ipairs(picked) do
        table.insert(ids, id)
        local st = xi.worldbots.internal.getState(id, now)
        if st then
            st.goal, st.nextGoalCheckAt = nil, nil -- (re-plan: with the party now)
        end
    end
    if xi.worldbots.party.refreshFromEngine then
        xi.worldbots.party.refreshFromEngine(ids, now)
    end
    xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'campaign', 'sky_party',
        string.format('%s asked %s from %s to help farm %s', bot:getName(), table.concat(names, ', '), info.name, SKY_FARM_ITEMS[c.item]),
        { item_id = c.item, members = #picked, ls = lsId })
end

-- Free to go and mentor someone (worldbots_mentor.lua, and a capped bot's
-- synced-down mentoring - worldbots_party.lua)? Not while it has a campaign
-- of its own: being synced down earns it nothing towards it.
function campaign.allowsMentoring(bot)
    return campaign.get(bot) == nil
end

-- Is it on a treasure hunt?
function campaign.huntsTreasure(bot)
    local c = campaign.get(bot)
    return c ~= nil and c.kind == campaign.TREASURE
end

-- Is it, or anyone in its party, on a treasure hunt? (The leader picks the
-- party's camp - worldbots_party.lua sendToCamp - so a member's hunt counts.)
function campaign.partyHuntsTreasure(bot)
    if campaign.huntsTreasure(bot) then
        return true
    end

    for _, m in ipairs(GetBotParty(bot:getID()) or {}) do
        local member = m.isBot and m.charId ~= bot:getID() and GetPlayerByID(m.charId)
        if member and campaign.huntsTreasure(member) then
            return true
        end
    end

    return false
end

-- Does this zone drop caskets? (Its casket NPCs load with the zone.)
local casketZones = {}
function campaign.hasCaskets(zoneId)
    local known = casketZones[zoneId]
    if known == nil then
        local zone = GetZone and GetZone(zoneId)
        known = zone ~= nil and #(zone:queryEntitiesByName('Treasure_Casket') or {}) > 0
        casketZones[zoneId] = known
    end

    return known
end

-- How a treasure hunt rates a levelling zone (worldbots.lua levelingOptions):
-- 1, or CASKET_ZONE_BIAS for a zone that never drops a casket.
function campaign.zoneFactor(bot, zoneId)
    if not campaign.huntsTreasure(bot) or campaign.hasCaskets(zoneId) then
        return 1
    end

    return campaign.CASKET_ZONE_BIAS
end

-- A casket opened (caskets.lua botOpenCasket): counts for the opener, and for
-- any party member on a treasure hunt there with it - the party's kill.
function campaign.onCasketOpened(bot, dropType)
    local grade = DROP_GRADE[dropType]
    if grade == nil then
        return
    end

    local ids = { bot:getID() }
    for _, m in ipairs(GetBotParty(bot:getID()) or {}) do
        if m.isBot and m.charId ~= bot:getID() then
            table.insert(ids, m.charId)
        end
    end

    for _, id in ipairs(ids) do
        local member = GetPlayerByID(id)
        local c = member and member:getZoneID() == bot:getZoneID() and campaign.get(member)
        if c and c.kind == campaign.TREASURE then
            if grade >= c.a then
                member:setCharVar('WB_C_PROG', c.prog + 1)
            end

            if grade == campaign.GRADE_GOLD then
                member:setCharVar('WB_C_GOLD', member:getCharVar('WB_C_GOLD') + 1)
            end
        end
    end
end

-- A treasure hunt's limit points: what its merit bar gained since the last
-- tick (spending merits shrinks it - not a loss, so it just moves on).
local function trackLimitPoints(bot, charId, state)
    local info = GetBotMerits and GetBotMerits(charId)
    if info == nil then
        return
    end

    local total = (info.points or 0) * 10000 + (info.limit or 0)
    local last = state.treasureLP
    state.treasureLP = total
    if last and total > last then
        bot:setCharVar('WB_C_LP', bot:getCharVar('WB_C_LP') + (total - last))
    end
end

function campaign.allowsCrafting(bot)
    local c = campaign.get(bot)
    return c == nil or c.kind == campaign.CRAFT
end

-- Out of its party if its campaign says so (a player who hired it keeps it).
function campaign.enforceFocus(bot, charId, now)
    if campaign.allowsParty(bot) then
        return
    end

    -- Called to / on a linkshell event (its sponsor allowed endgame
    -- recruitment): that party is the event's - Fallen, on a Mee Deggi hunt,
    -- left King Arthro's party every minute and was invited back each time.
    if xi.worldbots.endgame and xi.worldbots.endgame.eventOf and xi.worldbots.endgame.eventOf(charId) then
        return
    end
    -- In a battlefield run (a story campaign's mission battlefield, with its
    -- party): that party is the run's.
    if xi.worldbots.bcnm and xi.worldbots.bcnm.busy(charId) then
        return
    end

    local party = xi.worldbots.party
    party.stopSeeking(charId)
    if bot:getPartySize() <= 1 then
        return
    end

    local state = xi.worldbots.internal.getState(charId, now)
    if state and xi.worldbots.hire.isHired(state) then
        return
    end

    local record = party.get(bot, charId, now)
    if record and record.leaderId == charId then
        party.leaderLeaves(record, now, 'to focus on its campaign')
    else
        if record then
            xi.worldbots.log.leftParty(bot, 'to focus on its campaign', math.floor((now - (record.formedAt or now)) / 60))
        end
        LeaveBotParty(charId)
        if state and state.goal and state.goal.kind == 'party' then
            state.goal = nil
        end
    end
end

function campaign.tick(bot, charId, state, now)
    local t = state.campaignTick
    if t == nil then
        state.campaignTick = { at = now }
        return
    end

    if now - t.at < TICK_SEC then
        return
    end

    local elapsed = now - t.at
    t.at = now

    local c = campaign.get(bot)
    if c == nil then
        campaign.advance(bot) -- (queued or wished for while it was resting)
        return
    end

    campaign.enforceFocus(bot, charId, now)
    campaign.nmStatus(bot, charId, c, now)

    c.time = c.time + elapsed
    bot:setCharVar('WB_C_TIME', c.time)

    if c.kind == campaign.ZONE and bot:getZoneID() == c.a then
        c.prog = c.prog + elapsed
        bot:setCharVar('WB_C_PROG', c.prog)
    end

    if c.kind == campaign.TREASURE then
        trackLimitPoints(bot, charId, state)
        c.prog = bot:getCharVar('WB_C_PROG') -- caskets are counted as they're opened
    end

    if c.kind == campaign.MERITS then
        trackLimitPoints(bot, charId, state)
        local points = math.floor(bot:getCharVar('WB_C_LP') / 10000)
        if points ~= c.prog then
            c.prog = points
            bot:setCharVar('WB_C_PROG', points) -- (for the website)
        end
    end

    if c.kind == campaign.GATHER or c.kind == campaign.FISH then
        c.prog = bot:getCharVar('WB_C_PROG') -- counted as they come in (onGathered, onFished)
    end

    -- A gil campaign: whatever came in since the last look (spending isn't
    -- a loss - it just moves on from there).
    if c.kind == campaign.GIL then
        local gil, last = bot:getGil(), bot:getCharVar('WB_C_ITEM0') - 1
        if last >= 0 and gil > last then
            c.prog = math.min(c.b, c.prog + (gil - last))
            bot:setCharVar('WB_C_PROG', c.prog)
        end
        bot:setCharVar('WB_C_ITEM0', gil + 1)
    end

    -- An item hunt: how many it has gained since it began (kept at its best,
    -- so selling one doesn't undo the progress).
    if (c.kind == campaign.NM or c.kind == campaign.FARM) and c.item > 0 then
        local gained = math.max(0, bot:getItemCount(c.item) - c.item0)
        if campaign.isSkyFarm(c) and gained == 0 and partyHolds(bot, c.item) then
            gained = 1 -- (a Sky item: whoever in the party won it - it's the linkshell's)
        end
        if gained > c.prog then
            c.prog = gained
            bot:setCharVar('WB_C_PROG', c.prog)
        end
    end

    local _, _, done = campaign.progress(bot, c)
    if done then
        campaign.finish(bot, 'done')
    elseif c.time >= (c.src == campaign.SELF and SELF_CAP_SEC or CAP_ONLINE_SEC) then
        campaign.finish(bot, 'expired')
    end
end

-- A quest or mission completed (worldbots_quests.lua finish): one more for a
-- story campaign in that category.
function campaign.onStoryDone(bot, cat)
    local c = campaign.get(bot)
    local Q = xi.worldbots.quests
    if c and c.kind == campaign.STORY and Q and Q.CATEGORIES[c.a] == cat then
        bot:setCharVar('WB_C_PROG', c.prog + 1)
    end
end

-- An item gathered by HELM or digging (worldbots_gather.lua): one more for a
-- gathering campaign of that type (or any).
function campaign.onGathered(bot, mode, helmType)
    local c = campaign.get(bot)
    if c and c.kind == campaign.GATHER and (c.a == 0 or (mode == 'helm' and helmType == c.a)) then
        bot:setCharVar('WB_C_PROG', c.prog + 1)
    end
end

-- A fish caught (worldbots_fish.lua): one more for a fishing campaign.
function campaign.onFished(bot)
    local c = campaign.get(bot)
    if c and c.kind == campaign.FISH then
        bot:setCharVar('WB_C_PROG', c.prog + 1)
    end
end

-- An NM's state for the live status: state (see VARS), due time (or 0).
local function nmState(charId, mobId, now)
    local t = GetBotNMTarget and GetBotNMTarget(charId, mobId)
    if t == nil then
        return 0, 0
    elseif t.spawned then
        return t.claimed and 2 or 1, 0
    elseif t.respawnSec and t.respawnSec >= 0 then
        return 3, now + t.respawnSec
    end

    return 4, 0
end

-- Saves an NM hunt's live status (the NM, and its partner nearest to coming
-- up) for the website's campaign card.
function campaign.nmStatus(bot, charId, c, now)
    if c.kind ~= campaign.NM or c.a <= 0 then
        return
    end

    local state, due = nmState(charId, c.a, now)
    bot:setCharVar('WB_C_NMAT', now)
    bot:setCharVar('WB_C_NMSTATE', state)
    bot:setCharVar('WB_C_NMDUE', due)

    local best, bestState, bestDue = 0, 0, 0
    for _, pid in ipairs(xi.worldbots.nm.partnersOf and xi.worldbots.nm.partnersOf(c.a) or {}) do
        local ps, pd = nmState(charId, pid, now)
        -- Up beats due beats nothing; sooner beats later.
        local rank = (ps == 1 or ps == 2) and 0 or (ps == 3 and 1 or 2)
        local bestRank = best == 0 and 9 or ((bestState == 1 or bestState == 2) and 0 or (bestState == 3 and 1 or 2))
        if rank < bestRank or (rank == bestRank and ps == 3 and pd < bestDue) then
            best, bestState, bestDue = pid, ps, pd
        end
    end

    bot:setCharVar('WB_C_NMPID', best)
    bot:setCharVar('WB_C_NMPSTATE', bestState)
    bot:setCharVar('WB_C_NMPDUE', bestDue)
end

-- Beat an NM (worldbots_nm.lua nm.noteDefeated). A chosen NM counts only
-- itself - any of its spawn points (same name, same zone).
function campaign.onNMDefeated(bot, mobId)
    local c = campaign.get(bot)
    if c and c.kind == campaign.NM and c.item == 0 then -- an item hunt counts items, not kills (campaign.tick)
        if c.a > 0 then
            local chosen, beaten = GetMobByID(c.a), mobId and GetMobByID(mobId)
            if
                chosen == nil or beaten == nil or
                chosen:getName() ~= beaten:getName() or chosen:getZoneID() ~= beaten:getZoneID()
            then
                return
            end
        end

        bot:setCharVar('WB_C_PROG', c.prog + 1)
    end
end

-----------------------------------
-- Steering the AI
-----------------------------------

-- A gathering or fishing trip for a campaign (worldbots_gather.lua,
-- worldbots_fish.lua consider in campaign mode). True if it set the goal.
-- A full bag: off to the Auction House first (ah.wantsTrip, next pick).
local function tripGoal(bot, charId, state, zoneId, now, which, helmType)
    local api = xi.worldbots.internal
    if bot:getPartySize() > 1 then
        return false
    end
    if bot:getFreeSlotsCount() < 4 then
        state.nextAHAt = 0
        return false
    end

    if which == 'fish' then
        local fish = xi.worldbots.fish
        local f = fish and fish.consider and fish.consider(bot, charId, state, now, zoneId, { campaign = true })
        if f == nil then
            return false
        end
        api.setGoal(charId, state, f.kind, f.zoneId)
        if state.goal then
            state.goal.spot    = f.spot
            state.goal.catches = f.catches
        end
        return true
    end

    local gather = xi.worldbots.gather
    local g = gather and gather.consider and
        gather.consider(bot, charId, state, now, zoneId, { campaign = true, helmType = helmType and helmType > 0 and helmType or nil })
    if g == nil or g.kind ~= 'gather' then
        return false
    end
    api.setGoal(charId, state, g.kind, g.zoneId)
    if state.goal then
        state.goal.mode     = g.mode
        state.goal.helmType = g.helmType
        state.goal.itemId   = g.itemId
        state.goal.points   = g.points
    end
    return true
end

local function levelGoal(bot, charId, state, zoneId, levelZone)
    local api = xi.worldbots.internal
    levelZone = levelZone or api.pickLevelingZone(bot, zoneId)
    if levelZone == nil then
        return false
    end

    api.setGoal(charId, state, 'level', levelZone)
    if bot:getPartySize() > 1 then
        xi.worldbots.party.setDestination(bot, charId, levelZone, GetSystemTime())
    else
        xi.worldbots.party.maybeSeek(bot, charId, GetSystemTime())
    end

    return true
end

-- From pickGoal, after the job-change check: true/false if the campaign
-- decided (a goal was set / nothing to do), nil if there's no campaign.
function campaign.pickGoal(bot, charId, state, zoneId)
    local c = campaign.get(bot)
    if c == nil then
        return nil
    end

    local now = GetSystemTime()
    local api = xi.worldbots.internal

    if c.kind == campaign.LEVEL then
        -- On the wrong job, the job change comes first (jobs.plan, before this);
        -- until it can happen, EXP on whatever it's playing.
        return levelGoal(bot, charId, state, zoneId)
    elseif c.kind == campaign.CRAFT then
        local craft = xi.worldbots.craft
        local levelledFor = now - (state.campaignCraftAt or 0)
        if
            craft == nil or
            bot:getGil() < CRAFT_MIN_GIL or
            (bot:getPartySize() > 1) or
            levelledFor < CRAFT_LEVEL_BETWEEN_SEC
        then
            return levelGoal(bot, charId, state, zoneId)
        end

        local target = craft.zoneFor(bot, zoneId)
        if target and target ~= 0 and (target == zoneId or GetBotRouteNextLine(zoneId, target, charId) ~= nil) then
            state.campaignCraftAt = now
            state.craftMovedOn = nil
            api.setGoal(charId, state, 'craft', target)
            return true
        end

        return levelGoal(bot, charId, state, zoneId)
    elseif c.kind == campaign.NM then
        if c.a > 0 and campaign.isSkyFarm(c) then
            recruitSkyParty(bot, charId, state, now, c)
            if not balancedParty(bot) then
                return levelGoal(bot, charId, state, zoneId) -- (waiting for helpers)
            end
            local def, opts = skyDefFor(c.a), { endgame = true }
            if def and def.phIds then
                opts.phs = {}
                for _, off in ipairs(def.phIds) do
                    table.insert(opts.phs, c.a + off)
                end
            end
            if xi.worldbots.nm.campChosen(bot, charId, state, now, c.a, true, opts) then
                return true
            end
        elseif c.a > 0 then
            if xi.worldbots.nm.campChosen(bot, charId, state, now, c.a, true) then
                return true
            end
        elseif xi.worldbots.nm.maybeCamp(bot, charId, state, now, true) then
            return true
        end

        return levelGoal(bot, charId, state, zoneId)
    elseif c.kind == campaign.TREASURE or c.kind == campaign.MERITS then
        -- Levelling (limit points at 75 - a treasure hunt in a casket zone,
        -- campaign.zoneFactor).
        return levelGoal(bot, charId, state, zoneId)
    elseif c.kind == campaign.GATHER or c.kind == campaign.FISH then
        -- Trip after trip; nowhere it can go yet (its level): EXP meanwhile.
        if tripGoal(bot, charId, state, zoneId, now, c.kind == campaign.FISH and 'fish' or 'gather', c.a) then
            return true
        end
        return levelGoal(bot, charId, state, zoneId)
    elseif c.kind == campaign.GIL then
        -- Levelling (loot to sell), with a gathering trip every so often -
        -- materials sell well at the Auction House.
        if now - (state.campaignGilTripAt or 0) >= GIL_GATHER_EVERY_SEC then
            state.campaignGilTripAt = now
            if tripGoal(bot, charId, state, zoneId, now, math.random() < 0.3 and 'fish' or 'gather', 0) then
                return true
            end
        end
        return levelGoal(bot, charId, state, zoneId)
    elseif c.kind == campaign.STORY then
        -- Its next trip in that story, no waiting between them; none open
        -- yet (its level, usually): EXP meanwhile. Blocked for good: done.
        local Q = xi.worldbots.quests
        local cat = Q and Q.CATEGORIES[c.a]
        if cat and bot:getPartySize() <= 1 and Q.consider(bot, charId, state, zoneId, now, cat) then
            return true
        end
        local blocked = cat and not state.questTrip and Q.storyBlocked(bot, cat)
        if blocked then
            campaign.finish(bot, 'blocked', blocked)
            return nil
        end
        return levelGoal(bot, charId, state, zoneId)
    elseif c.kind == campaign.FARM then
        -- In the monster's zone, camped by one of them (campaign.farmTarget
        -- picks them out). Too far above it for now: level meanwhile.
        if campaign.isSkyFarm(c) then
            recruitSkyParty(bot, charId, state, now, c)
        end
        local mob = GetMobByID(c.a)
        if mob == nil or not farmLevelOk(bot, c, mob:getMainLvl()) then
            return levelGoal(bot, charId, state, zoneId)
        end
        if not levelGoal(bot, charId, state, zoneId, mob:getZoneID()) then
            return false
        end
        state.goal.farm = { name = mob:getName(), zoneId = mob:getZoneID(), mobId = c.a }
        state.goal.spot = { x = mob:getXPos(), y = mob:getYPos(), z = mob:getZPos() }
        return true
    else
        return levelGoal(bot, charId, state, zoneId, c.a)
    end
end

-- A farm's prey (worldbots.lua, before its usual pick): the nearest of
-- that monster up in the zone, not someone else's, and not far above it.
-- As FindBotTarget's: { mobId, x, y, z, distance, attacking, farm = true }.
function campaign.farmTarget(bot, charId, state)
    local farm = state.goal and state.goal.farm
    if farm == nil or bot:getZoneID() ~= farm.zoneId then
        return nil
    end
    local zone = bot:getZone()
    local list = zone and zone:queryEntitiesByName(farm.name) or {}
    local best, bestDist = nil, math.huge
    local x, y, z = bot:getXPos(), bot:getYPos(), bot:getZPos()
    for _, mob in ipairs(list) do
        if mob:isMob() and mob:isSpawned() and not mob:isDead() and not mob:isEngaged() and
           farmLevelOk(bot, campaign.get(bot), mob:getMainLvl()) then
            local dx, dy, dz = mob:getXPos() - x, mob:getYPos() - y, mob:getZPos() - z
            local d = math.sqrt(dx * dx + dy * dy + dz * dz)
            if d < bestDist then
                best, bestDist = mob, d
            end
        end
    end
    if best == nil then
        return nil
    end
    return { mobId = best:getID(), x = best:getXPos(), y = best:getYPos(), z = best:getZPos(), distance = bestDist,
             attacking = false, farm = true }
end

-- Jobs it must play right now ({ main, sub }), or nil (worldbots_jobs.lua).
-- A sponsor's "train in this zone" in a zone below it: it hunts as the
-- zone's level, so what lives there counts as prey (EXP or not - its sponsor
-- sent it). The zone's level: the highest it finds a camp at, looked for in
-- steps down from its own and kept per zone. nil = hunt as itself.
-- (Viridescent, 75, stood about in Zeruhn Mines: no "prey" for a 75.)
local zoneHuntLevels = {}
function campaign.zoneHuntLevel(bot, zoneId)
    local c = campaign.get(bot)
    if c == nil or c.kind ~= campaign.ZONE or c.a ~= zoneId or GetBotHuntSpot == nil then
        return nil
    end
    local own = bot:getMainLvl()
    local cached = zoneHuntLevels[zoneId]
    if cached == nil then
        cached = false
        if GetBotHuntSpot(zoneId, own, 1) == nil then
            for level = own - 3, 1, -3 do
                if GetBotHuntSpot(zoneId, level, 1) ~= nil then
                    cached = level
                    break
                end
            end
        end
        zoneHuntLevels[zoneId] = cached
    end
    return cached and math.min(own, cached) or nil
end

function campaign.jobOverride(bot)
    local c = campaign.get(bot)
    if c and c.kind == campaign.LEVEL then
        local sub = bot:getCharVar('WB_S_SUB')
        return { main = c.a, sub = sub ~= c.a and sub or 0 }
    end

    local main = bot:getCharVar('WB_S_MAIN')
    if main > 0 then
        local sub = bot:getCharVar('WB_S_SUB')
        return { main = main, sub = sub ~= main and sub or 0 }
    end

    return nil
end

-- Does either bot refuse to party with the other (a sponsor's ban)?
function campaign.bans(charId, otherId)
    local a, b = GetPlayerByID(charId), GetPlayerByID(otherId)
    return (a ~= nil and a:getCharVar('WB_S_BAN_' .. otherId) == 1) or (b ~= nil and b:getCharVar('WB_S_BAN_' .. charId) == 1)
end

-- Keep-online: the held bots allowed to stay, earliest held first, up to
-- HOLD_SHARE of the online population target. Re-counted every minute.
local holdCache = { at = 0, allowed = {}, room = true }

local function allowedHolds(now)
    if now - holdCache.at < HOLD_CHECK_SEC then
        return holdCache.allowed
    end

    local held = {}
    for _, b in ipairs(GetBotList()) do
        if b.spawned then
            local bot = GetPlayerByID(b.charId)
            local since = bot and bot:getCharVar('WB_S_HOLD') or 0
            if since > 0 then
                table.insert(held, { charId = b.charId, since = since })
            end
        end
    end

    table.sort(held, function(x, y)
        if x.since ~= y.since then
            return x.since < y.since
        end

        return x.charId < y.charId
    end)

    local pop   = GetBotPopulation()
    local limit = math.floor(HOLD_SHARE * math.max(pop.target or 0, #GetBotList() > 0 and 1 or 0))
    local allowed = {}
    for i = 1, math.min(limit, #held) do
        allowed[held[i].charId] = true
    end

    holdCache = { at = now, allowed = allowed, room = #held < limit }
    return allowed
end

-- Should this bot's play session carry on (worldbots_session.lua)?
function campaign.holdsOnline(bot, charId, now)
    if bot:getCharVar('WB_S_HOLD') == 0 then
        return false
    end

    return allowedHolds(now)[charId] == true
end

-- Room for another held bot (worldbots_lifecycle.lua bringHeldBack)?
function campaign.holdRoom(now)
    allowedHolds(now)
    return holdCache.room
end

function campaign.forgetHoldCache()
    holdCache.at = 0
end

return campaign
