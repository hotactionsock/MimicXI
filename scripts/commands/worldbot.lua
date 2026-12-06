-----------------------------------
-- func: worldbot <create name [race] [face]|edit charid [race] [face] [name]|
--                 spawn charid|despawn charid|delete charid|list|
--                 travel charid zoneid|goal charid [level|home]|lines|
--                 give charid itemid [qty]|inv charid|gear charid|
--                 populate count|delete all|ah charid [visit]|population [n|reset]|
--                 ahprice item [single stack|off|on|clear]>
-- desc: GM management of AI-driven world-population bot characters (see
--       src/map/utils/botutils.h and scripts/globals/worldbots.lua).
-----------------------------------
---@type TCommand
local commandObj = {}

commandObj.cmdprops =
{
    permission = 1,
    parameters = 's'
}

-- name -> CharRace id (see src/map/entities/char_entity.h)
local RACES =
{
    humemale       = 1,
    humefemale     = 2,
    elvaanmale     = 3,
    elvaanfemale   = 4,
    tarutarumale   = 5,
    tarutarufemale = 6,
    mithra         = 7,
    galka          = 8,
}

local RACE_COUNT = 8

-- Standard faces only (0-15) - 16-23 are custom C-variant faces that need
-- custom client DATs, so they're never picked randomly, only if typed explicitly.
local STANDARD_FACE_COUNT = 16

-- The six jobs a new character can start as (WAR, MNK, WHM, BLM, RDM, THF).
local STARTING_JOBS = { 1, 2, 3, 4, 5, 6 }

local POPULATE_MAX = 50

-- Where a new character of each nation starts: one of its three cities, picked
-- at random - the same choice character creation makes (loginHelpers).
-- Position 0,0,0 is what a new character is saved with too: on first login
-- the city's zone script puts it outside a Mog House (xi.moghouse).
local STARTING_CITIES =
{
    { 'SOUTHERN_SAN_DORIA', 'NORTHERN_SAN_DORIA', 'PORT_SAN_DORIA' }, -- San d'Oria
    { 'BASTOK_MINES', 'BASTOK_MARKETS', 'PORT_BASTOK' },              -- Bastok
    { 'WINDURST_WATERS', 'PORT_WINDURST', 'WINDURST_WOODS' },         -- Windurst
}

-- Bot names: Final Fantasy series favourites with player-style fallbacks
-- (see scripts/globals/worldbots_names.lua).

-- Run from the website's console (xi.worldbots.console): a stand-in table,
-- not a real player - it has no position or zone.
local function fromConsole(player)
    return type(player) == 'table'
end

-- The zone a command is about: the one given, else (in game) the GM's own.
local function zoneArg(player, token)
    local zoneId = tonumber(token)
    if zoneId then
        return zoneId
    end

    return not fromConsole(player) and player:getZoneID() or nil
end

local function usage(player)
    player:printToPlayer('!worldbot create <name> [race] [face] - created at your position (console: a random starting city); race/face random if omitted')
    player:printToPlayer('!worldbot edit <charid> [race] [face] [name] - use "-" to leave a field unchanged')
    player:printToPlayer('  race: 1-8 or a name (humemale, humefemale, elvaanmale, elvaanfemale, tarutarumale, tarutarufemale, mithra, galka)')
    player:printToPlayer('  face: 0-15')
    player:printToPlayer('!worldbot populate <count> - create that many new bots, each in a random starting city like a new character; they log in a few at a time')
    player:printToPlayer('!worldbot populate <count> here - create them at your position instead, levelling in this zone')
    player:printToPlayer('!worldbot population [n|reset] - online bots; n sets the online target until reset (stress tests)')
    player:printToPlayer('!worldbot spawn <charid>')
    player:printToPlayer('!worldbot online [all] - bring every resting bot online now; all = parked (despawned) ones too')
    player:printToPlayer('!worldbot despawn <charid> - parks it (not respawned on restart)')
    player:printToPlayer('!worldbot delete <charid> - permanently deletes the bot and its account')
    player:printToPlayer('!worldbot delete all - permanently deletes every bot (bot accounts only)')
    player:printToPlayer('!worldbot list')
    player:printToPlayer('!worldbot zones - zones holding bots: awake/asleep, and why')
    player:printToPlayer('!worldbot population - bots online vs map.WORLDBOTS_POPULATION, standby and resting')
    player:printToPlayer('!worldbot sponsor <charid> status|online|rest|hold on/off|noendgame on/off|campaign <level job lvl|craft name lvl|nm count|zone id hours|treasure count [any|locked|gold]|clear>|job <main> [sub]|job clear|partywith <charid>|ban/unban <charid> [by <name>]')
    player:printToPlayer('!worldbot jobs <charid> - career job, current jobs and levels')
    player:printToPlayer('!worldbot career <charid> <job> - set its career job (e.g. PLD or 7)')
    player:printToPlayer('!worldbot party <charid> - its party, roles and camp')
    player:printToPlayer('!worldbot linkshell form [endgame] <id> <id> [id...] - found a linkshell of these bots (social: the most sociable leads; endgame: the first id)')
    player:printToPlayer('!worldbot linkshell list - every bot linkshell, its leader and members')
    player:printToPlayer('!worldbot linkshell player <social|endgame> <accid> <leader> <other> <Name> - a player-founded linkshell (the website shop)')
    player:printToPlayer('!worldbot linkshell add|remove <lsId> <charid>, disband <lsId> - the members of a player linkshell (the website)')
    player:printToPlayer('!worldbot linkshell officer <lsId> <charid> <0|1>, decide <lsId> <charid> <accept|reject> - a player linkshell sponsor calls')
    player:printToPlayer('!worldbot linkshell bank <id> - a linkshell bank: its gil and items')
    player:printToPlayer('!worldbot party form <leaderid> <id> [id...] - put bots in a party (first = leader)')
    player:printToPlayer('!worldbot party disband <charid> - break up that bot\'s party')
    player:printToPlayer('!worldbot party disband all [zoneid] - break up every bot party (or those led from that zone)')
    player:printToPlayer('!worldbot log <charid> [count] - its latest activity log lines (default 10, max 50)')
    player:printToPlayer('!worldbot travel <charid> <zoneid> - route across zone lines to that zone')
    player:printToPlayer('!worldbot goal <charid> [level|home] - show the goal, or give it a new one')
    player:printToPlayer('!worldbot goal all <level|home> [zoneid] - give every spawned bot in that zone (default: yours) that goal')
    player:printToPlayer('!worldbot ah <charid> [visit|why] - AH purse and listings; visit = go now; why = what it would list, and why not')
    player:printToPlayer('!worldbot lines [zoneid] - zone lines bots can use in that zone (default: yours)')
    player:printToPlayer('!worldbot navrebuild <zoneid> [key=value ...] - rebuild a zone navmesh (e.g. agentRadius=0.3 agentMaxClimb=1.2); saved over its .nav')
    player:printToPlayer('!worldbot vendors [zoneid] - the vendor spots bots sell loot at in that zone (default: yours)')
    player:printToPlayer('!worldbot give <charid> <itemid> [qty] - give an item (then equips/learns it if useful)')
    player:printToPlayer('!worldbot inv <charid> - list its items (* = equipped)')
    player:printToPlayer('!worldbot gear <charid> - learn scrolls, re-plan gear sets and re-read spells now')
    player:printToPlayer('!worldbot ah <charid> [visit] - its AH purse and listings; "visit" sends it to the AH at its next goal')
    player:printToPlayer('!worldbot ahprice <item> - what bots would price it at, and why (item: id or name, e.g. bronze_sword)')
    player:printToPlayer('!worldbot ahprice <item> <single|-> [stack|-] - set your price for it (0 = back to the estimate)')
    player:printToPlayer('!worldbot ahprice <item> off|on|clear - stop bots listing it / allow again / remove your price')
end

-- An item id from a number or a name ("bronze_sword", "Bronze Sword").
local function resolveItem(token)
    local id = tonumber(token)
    if id then
        return id
    end

    return token and xi.item[token:upper():gsub('[%s%-]', '_')] or nil
end

local function itemLabel(itemId)
    local item = GetItemByID(itemId)
    return item and string.format('%s (%d)', item:getName(), itemId) or tostring(itemId)
end

local function showAHPrice(player, itemId)
    local start  = GetBotAuctionStartPrice(itemId)
    local single = GetBotAuctionMarket(0, itemId, false)
    local stacks = GetBotAuctionMarket(0, itemId, true)

    player:printToPlayer(string.format('%s: bots %s list it', itemLabel(itemId), start.allow and 'may' or 'never'))
    player:printToPlayer(string.format('  start price: single %d%s, stack %s%s - source: %s%s', start.single, start.manualSingle and ' (yours)' or '',
        start.stacks > 0 and tostring(start.stacks) or '-', start.manualStacks and ' (yours)' or '', start.source, start.commonDrop and ', common drop' or ''))
    for _, entry in ipairs({ { 'single', single }, { 'stack', stacks } }) do
        local m = entry[2]
        if m.listings > 0 or m.historyCount > 0 then
            player:printToPlayer(string.format('  %s market: %d listed (lowest %d, %d by bots), median %d from %d sales, %d sold this week',
                entry[1], m.listings, m.lowest, m.botListings, m.median, m.historyCount, m.sales7d))
        end
    end
end

-- Resolves a race token (nil, a race name, or a number) to a valid CharRace id,
-- or nil if the token was given but isn't valid. Picks randomly if the token is nil.
local function resolveRace(token)
    if token == nil then
        return math.random(1, RACE_COUNT)
    end

    local byName = RACES[token:lower()]
    if byName then
        return byName
    end

    local byNumber = tonumber(token)
    if byNumber and byNumber >= 1 and byNumber <= RACE_COUNT then
        return byNumber
    end

    return nil
end

-- Resolves a face token (nil or a number) to a valid CharFace id, or nil if the
-- token was given but isn't valid. Picks randomly (standard faces only) if nil.
local function resolveFace(token)
    if token == nil then
        return math.random(0, STANDARD_FACE_COUNT - 1)
    end

    local byNumber = tonumber(token)
    if byNumber and byNumber >= 0 and byNumber <= 23 then
        return byNumber
    end

    return nil
end

-- Same as resolveRace/resolveFace but for `edit`: a nil or "-" token means
-- "leave unchanged" (the current value) rather than "pick randomly".
local function resolveRaceKeep(token, current)
    if token == nil or token == '-' then
        return current
    end

    return resolveRace(token)
end

local function resolveFaceKeep(token, current)
    if token == nil or token == '-' then
        return current
    end

    return resolveFace(token)
end

-- !worldbot sponsor <charid> <action> ... [by <name>]: what a sponsor can do
-- from the website (tools/web_creator/sponsors.py queues these through the
-- console), or a GM in game. See worldbots_campaign.lua.
local function sponsorCommand(player, rest)
    local tokens = {}
    for token in (rest or ''):gmatch('%S+') do
        table.insert(tokens, token)
    end

    -- Trailing "by <role>": who to credit in the activity log - 'sponsor' or
    -- 'admin' from the website (never an account name; see campaign.lua credit).
    local byName = nil
    if #tokens >= 2 and tokens[#tokens - 1] == 'by' then
        byName = tokens[#tokens]
        table.remove(tokens)
        table.remove(tokens)
    end

    local charId, action = tonumber(tokens[1]), tokens[2]
    if charId == nil or action == nil or not IsBotCharacter(charId) then
        player:printToPlayer('Usage: !worldbot sponsor <charid> <action> ... (and that must be a world bot).')
        return
    end

    local campaign = xi.worldbots.campaign
    local bot      = GetPlayerByID(charId)
    local name     = bot and bot:getName() or ('Bot ' .. charId)
    local src      = byName == 'sponsor' and campaign.SPONSOR or campaign.GM

    -- Resting bots: the website saves the change straight to the database,
    -- and it applies when the bot logs in. Nothing to do in the world now.
    local function needsOnline()
        if bot == nil then
            player:printToPlayer(string.format('%s is resting: the change is saved and applies when they log in.', name))
            return true
        end

        return false
    end

    if action == 'status' then
        if bot == nil then
            player:printToPlayer(string.format('%s is resting.', name))
            return
        end

        local c = campaign.get(bot)
        local line = string.format('%s - online in %s.', name, GetBotZoneName(bot:getZoneID()))
        if c then
            local current, target = campaign.progress(bot, c)
            line = line .. string.format(' Campaign: %s (%d of %d, %dh online so far).', campaign.describe(c), current, target, math.floor(c.time / 3600))
        else
            line = line .. ' No campaign.'
        end

        local jobs = campaign.jobOverride(bot)
        if jobs and (c == nil or c.kind ~= campaign.LEVEL) then
            line = line .. string.format(' Told to play job %d/%d.', jobs.main, jobs.sub)
        end

        if bot:getCharVar('WB_S_HOLD') > 0 then
            line = line .. (campaign.holdsOnline(bot, charId, GetSystemTime()) and ' Kept online.' or ' Keep-online is on but the held share is full - it rotates as normal.')
        end

        player:printToPlayer(line)
    elseif action == 'online' then
        if bot ~= nil then
            player:printToPlayer(string.format('%s is already online.', name))
        elseif SpawnBotCharacter(charId) ~= nil then
            SetBotSleep(charId, 0) -- (its break is over: else a restart leaves it out)
            player:printToPlayer(string.format('%s is logging in.', name))
        else
            player:printToPlayer(string.format('%s could not log in - see the map server log.', name))
        end
    elseif action == 'rest' then
        if bot == nil then
            player:printToPlayer(string.format('%s is already resting.', name))
            return
        end

        bot:setCharVar('WB_S_HOLD', 0) -- resting ends keep-online
        campaign.forgetHoldCache()
        xi.worldbots.session.restNow(bot, charId)
        player:printToPlayer(string.format('%s logged off to rest.', name))
    elseif action == 'regear' then
        -- Its sponsor changed a gear set or an item tag (sponsors.py): look
        -- over its gear and bags on its next tick, not in up to 5 minutes.
        if needsOnline() then
            return
        end

        ForgetBotSponsorPrefs(charId)
        local state = xi.worldbots.internal.getState(charId, GetSystemTime())
        if state then
            state.nextInventoryCheckAt = 0
        end

        -- Now, not at its next idle upkeep (a bot in a busy party might not
        -- have one for a long while): re-plan and wear the set for what it's
        -- doing.
        if xi.worldbots.replanGear(charId) and state and bot:isEngaged() then
            xi.worldbots.gear.wear(charId, state, 'engaged')
        end

        player:printToPlayer(string.format('%s will look over their gear now.', name))
    elseif action == 'order' then
        -- order <itemId>: its sponsor's crafter order (worldbots_orders.lua).
        if needsOnline() then
            return
        end
        local itemId = tonumber(tokens[3] or '')
        local ok, msg = false, 'usage: order <itemId>'
        if itemId and xi.worldbots.orders then
            ok, msg = xi.worldbots.orders.place(bot, charId, itemId, GetSystemTime())
        end
        player:printToPlayer(string.format('%s: %s', name, msg))
        if not ok then
            player:printToPlayer('SPONSOR_FAILED ' .. msg)
        end
    elseif action == 'bfwish' then
        -- bfwish <itemId> | bfwish clear: its sponsor's battlefield goal (worldbots_bcnm.lua).
        if needsOnline() then
            return
        end
        local itemId = tokens[3] == 'clear' and 0 or tonumber(tokens[3] or '')
        if itemId == nil then
            player:printToPlayer('Usage: !worldbot sponsor <charid> bfwish <itemId> | bfwish clear')
            return
        end
        bot:setCharVar('WB_S_BFWISH', itemId)
        bot:setCharVar('WB_S_BFWISH_AT', itemId > 0 and GetSystemTime() or 0)
        player:printToPlayer(string.format('%s: battlefield goal %s.', name, itemId > 0 and ('set to item ' .. itemId) or 'cleared'))
    elseif action == 'buy' then
        -- buy <itemId> <max gil> | buy clear <n>: its sponsor's Auction House
        -- buy orders (worldbots_ah.lua fillBuyOrders) - three at most.
        if needsOnline() then
            return
        end
        if tokens[3] == 'cancel' then
            local itemId = tonumber(tokens[4] or '')
            for n = 1, 3 do
                if bot:getCharVar('WB_S_BUY' .. n .. '_ITEM') == itemId then
                    bot:setCharVar('WB_S_BUY' .. n .. '_ITEM', 0)
                    bot:setCharVar('WB_S_BUY' .. n .. '_MAX', 0)
                end
            end
            player:printToPlayer(string.format('%s: buy order for item %s cancelled.', name, tostring(itemId)))
            return
        end
        local itemId, max = tonumber(tokens[3] or ''), tonumber(tokens[4] or '')
        if not itemId or not max then
            player:printToPlayer('Usage: !worldbot sponsor <charid> buy <itemId> <max gil> | buy cancel <itemId>')
            return
        end
        local slot = nil
        for n = 1, 3 do
            local held = bot:getCharVar('WB_S_BUY' .. n .. '_ITEM')
            if held == itemId or (held == 0 and slot == nil) then
                slot = n
                if held == itemId then
                    break
                end
            end
        end
        if slot == nil then
            player:printToPlayer(string.format('%s already has 3 buy orders - clear one first.', name))
            return
        end
        bot:setCharVar('WB_S_BUY' .. slot .. '_ITEM', itemId)
        bot:setCharVar('WB_S_BUY' .. slot .. '_MAX', max)
        local state = xi.worldbots.internal.getState(charId, GetSystemTime())
        if state then
            state.buyOrderTripAt = 0
        end
        player:printToPlayer(string.format('%s will buy item %d on the auction house for up to %d gil.', name, itemId, max))
    elseif action == 'bagrule' then
        -- bagrule <crys|spare|ammo|outgrown> <n>: its sponsor's bag rules
        -- (botinventory.cpp bagRule - the char vars WB_R_*).
        local vars  = { crys = 'WB_R_CRYS', spare = 'WB_R_SPARE', ammo = 'WB_R_AMMO', outgrown = 'WB_R_OUTGROWN' }
        local var   = vars[tokens[3] or '']
        local value = tonumber(tokens[4] or '')
        if var == nil or value == nil or value < 0 or value > 3 then
            player:printToPlayer('Usage: !worldbot sponsor <charid> bagrule crys|spare|ammo|outgrown <0-3>')
            return
        end
        if needsOnline() then
            return
        end
        bot:setCharVar(var, value)
        player:printToPlayer(string.format('%s: bag rule %s set to %d.', name, tokens[3], value))
    elseif action == 'cleanup' then
        -- Its sponsor's "clean up now" (the live view's bags): clear out what
        -- it has no use for - junk, spare copies, ammunition no job of its
        -- uses, outgrown gear (botinventory.cpp ClearOutBotStorage) - stack
        -- what's left and stow it. Valuable things wait for its next vendor.
        if needsOnline() then
            return
        end

        local tossed, toSell = 0, 0
        for _ = 1, 3 do
            local r = ClearOutBotStorage(charId, false)
            tossed, toSell = tossed + r.tossed, toSell + r.toSell
            if r.tossed + r.toSell == 0 then
                break
            end
        end
        StackBotItems(charId)
        StowBotKeepers(charId, 2, false)
        local state = xi.worldbots.internal.getState(charId, GetSystemTime())
        if state then
            state.nextClearOutAt = GetSystemTime() + 20 * 60
        end
        player:printToPlayer(string.format('%s cleaned up: %d thrown away, %d put aside to sell at the next vendor.', name, tossed, toSell))
    elseif action == 'hold' then
        local on = tokens[3] == 'on'
        if tokens[3] ~= 'on' and tokens[3] ~= 'off' then
            player:printToPlayer('Usage: !worldbot sponsor <charid> hold on|off')
            return
        end

        if bot == nil then
            local spawned = on and SpawnBotCharacter(charId)
            if spawned then
                SetBotSleep(charId, 0)
                spawned:setCharVar('WB_S_HOLD', GetSystemTime())
                campaign.forgetHoldCache()
                player:printToPlayer(string.format('%s is logging in and will be kept online.', name))
            else
                needsOnline()
            end

            return
        end

        bot:setCharVar('WB_S_HOLD', on and GetSystemTime() or 0)
        if on then
            SetBotSleep(charId, 0)
        end
        campaign.forgetHoldCache()
        player:printToPlayer(string.format('%s: keep online %s.', name, on and 'on' or 'off'))
    elseif action == 'hnmwish' then
        -- !worldbot sponsor <charid> hnmwish <boss key> <itemId|0>: its sponsor's
        -- pick from a boss's drops - its tiebreak in the loot council, after
        -- fair shares (worldbots_endgame.lua loot priority). 0 clears it.
        local key, itemId = tokens[3], tonumber(tokens[4] or '')
        if key == nil or itemId == nil then
            player:printToPlayer('Usage: !worldbot sponsor <charid> hnmwish <boss key> <itemId|0>')
            return
        end
        if bot == nil then
            needsOnline()
            return
        end
        bot:setCharVar('WB_S_HNMWISH_' .. key, itemId)
        player:printToPlayer(string.format('%s: priority item for %s %s.', name, key, itemId > 0 and ('set to ' .. itemId) or 'cleared'))
    elseif action == 'noendgame' then
        -- Its campaign comes first: linkshell leaders don't call it to endgame
        -- events while one is on (worldbots_endgame.lua endgame.protected).
        local on = tokens[3] == 'on'
        if tokens[3] ~= 'on' and tokens[3] ~= 'off' then
            player:printToPlayer('Usage: !worldbot sponsor <charid> noendgame on|off')
            return
        end

        if bot == nil then
            -- (Resting: the website saves the char var itself.)
            needsOnline()
            return
        end

        bot:setCharVar('WB_S_NOEG', on and 1 or 0)
        player:printToPlayer(string.format('%s: endgame recruitment %s during campaigns.', name, on and 'ignored' or 'allowed'))
    elseif action == 'automaton' then
        -- automaton role=<1-5|0> head=<1-6|0> frame=<32-35|0> man=<i,i,i> att=<id,...>:
        -- its sponsor's automaton (0 / empty = its own choice) - it refits at
        -- Shamarhaan next time it's free (worldbots_pets.lua).
        if needsOnline() then
            return
        end
        local kv = {}
        for i = 3, #tokens do
            local k, v = tokens[i]:match('^(%a+)=(.*)$')
            if k then
                kv[k] = v
            end
        end
        local function num(v, lo, hi)
            local n = tonumber(v or '0') or 0
            return (n >= lo and n <= hi) and n or 0
        end
        bot:setCharVar('[WB]SAutoRole', num(kv.role, 1, 5))
        bot:setCharVar('[WB]SAutoHead', num(kv.head, 1, 6))
        bot:setCharVar('[WB]SAutoFrame', num(kv.frame, 32, 35))
        local mans, atts = {}, {}
        for v in (kv.man or ''):gmatch('%d+') do
            table.insert(mans, num(v, 1, 8))
        end
        for v in (kv.att or ''):gmatch('%d+') do
            table.insert(atts, tonumber(v))
        end
        for n = 1, 3 do
            bot:setCharVar('[WB]SAutoMan' .. n, mans[n] or 0)
        end
        for n = 1, 12 do
            bot:setCharVar('[WB]SAutoAtt' .. n, atts[n] or 0)
        end
        bot:setCharVar('[WB]SAutoSig', bot:getCharVar('[WB]SAutoSig') + 1)
        local state = xi.worldbots.internal.getState(charId, GetSystemTime())
        if state then
            state.workshopAt = 0 -- (to Shamarhaan when next free)
        end
        player:printToPlayer(string.format('%s: automaton set (%d attachment%s, %d maneuver%s) - it refits at Shamarhaan when next free.',
            name, #atts, #atts == 1 and '' or 's', #mans, #mans == 1 and '' or 's'))
    elseif action == 'queue' then
        -- queue <campaign...> | queue remove <n> | queue clear: campaigns
        -- started in turn as each one ends (up to 3).
        if needsOnline() then
            return
        end
        if tokens[3] == 'clear' or tokens[3] == 'remove' then
            local n = tokens[3] == 'remove' and tonumber(tokens[4]) or nil
            local ok = campaign.unqueue(bot, n)
            player:printToPlayer(string.format('%s: %s.', name, not ok and 'nothing queued there' or (n and ('took #' .. n .. ' off the queue') or 'queue cleared')))
            return
        end
        local kind, a, b, item = campaign.validate(bot, tokens[3], tokens[4], tokens[5], tokens[6])
        if kind == nil then
            player:printToPlayer('Cannot queue that campaign: ' .. a .. '.')
            return
        end
        local ok, why = campaign.enqueue(bot, kind, a, b, item, src)
        local text = campaign.describeQueued({ kind = kind, a = a, b = b, item = item or 0 })
        player:printToPlayer(ok and string.format('%s queued: %s.', name, text) or string.format('%s: cannot queue - %s.', name, why))
        if ok then
            xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'campaign', 'queued',
                string.format('%s will %s after their current campaign', name, text), { kind = kind, a = a, b = b })
        end
    elseif action == 'wish' then
        -- wish <mobid> <itemid> | wish remove <itemid> | wish clear: gear it
        -- hunts for in turn when it has no campaign (up to 5).
        if needsOnline() then
            return
        end
        if tokens[3] == 'clear' or tokens[3] == 'remove' then
            local ok = campaign.unwish(bot, tokens[3] == 'remove' and tonumber(tokens[4]) or nil)
            player:printToPlayer(string.format('%s: %s.', name, ok and 'wishlist updated' or 'not on the wishlist'))
            return
        end
        local mobId, itemId = tonumber(tokens[3]), tonumber(tokens[4])
        local ok, why = campaign.wish(bot, mobId, itemId) -- (an NM's drop, or any monster's)
        local item = ok and GetReadOnlyItem(itemId)
        local itemText = item and (string.gsub(xi.worldbots.log.humanName(item:getName()), "(%a)([%w%-']*)", function(f, r) return string.upper(f) .. r end)) or 'an item'
        player:printToPlayer(ok and string.format('%s: wishlisted %s.', name, itemText)
            or string.format('%s: cannot wishlist that - %s.', name, why or '?'))
        if ok then
            xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'campaign', 'wished',
                string.format('%s added %s to their wishlist', name, itemText), { item = itemId })
        end
    elseif action == 'campaign' then
        if tokens[3] == 'clear' then
            if needsOnline() then
                return
            end

            if campaign.get(bot) == nil then
                player:printToPlayer(string.format('%s has no campaign.', name))
                return
            end

            campaign.finish(bot, 'cancelled', byName)
            player:printToPlayer(string.format('%s\'s campaign was called off.', name))
            return
        end

        local kind, a, b, item = campaign.validate(bot, tokens[3], tokens[4], tokens[5], tokens[6])
        if kind == nil then
            player:printToPlayer('Cannot start that campaign: ' .. a .. '.')
            return
        end

        if needsOnline() then
            return
        end

        local c = campaign.start(bot, kind, a, b, src, byName, item)
        player:printToPlayer(string.format('%s set out to %s.', name, campaign.describe(c)))
    elseif action == 'career' then
        -- career <job> [main ...|none|auto] [subs <job> ...]: its career, up
        -- to 4 more mains (auto = leave them to the bot, none = no others), and
        -- the subjobs it levels to 37 ('subs' alone: none).
        local career = campaign.jobId(tokens[3])
        local extras, subs, mode, bad = nil, nil, 'mains', career == nil
        local seen = { [career or -1] = true }
        for i = 4, #tokens do
            local t = string.lower(tokens[i])
            if t == 'subs' then
                mode, subs = 'subs', {}
            elseif mode == 'mains' and t == 'none' then
                extras = {}
            elseif mode == 'mains' and t == 'auto' then
                extras = nil
            else
                local id = campaign.jobId(tokens[i])
                if id == nil then
                    bad = true
                elseif mode == 'mains' then
                    extras = extras or {}
                    if not seen[id] and #extras < 4 then
                        seen[id] = true
                        table.insert(extras, id)
                    end
                elseif #subs < 5 then
                    table.insert(subs, id)
                end
            end
        end
        if bad then
            player:printToPlayer('Usage: !worldbot sponsor <charid> career <job> [up to 4 more mains|none|auto] [subs <job> ...]')
            return
        end

        if needsOnline() then
            return
        end

        xi.worldbots.setCareer(charId, career)
        bot:setCharVar('[WB]CareerRoll', 1) -- the one-time re-roll must never undo this
        local state = xi.worldbots.internal.getState(charId, GetSystemTime())
        xi.worldbots.jobs.setSponsorMains(bot, charId, state, extras, subs)
        local second = extras and (extras[1] or 99) or 0
        local subNames = {}
        for _, id in ipairs(subs or {}) do
            table.insert(subNames, xi.worldbots.log.jobName(id))
        end

        local log = xi.worldbots.log
        local others = {}
        for _, id in ipairs(extras or {}) do
            table.insert(others, log.jobName(id))
        end
        log.event(bot, log.MILESTONE, 'job', 'career', string.format('%s set out to become a %s%s%s', name, log.jobName(career),
            #others > 0 and string.format(', with %s alongside', table.concat(others, ', ')) or '',
            #subNames > 0 and string.format(' (levelling %s as subjobs)', table.concat(subNames, ', ')) or ''),
            { job = career, second = second })
        player:printToPlayer(string.format('%s: career job %d, mains %s, subs %s; it changes jobs at its next goal.', name, career,
            extras == nil and 'its choice' or (#others > 0 and table.concat(others, '/') or 'none'),
            subs == nil and 'unchanged' or (#subNames > 0 and table.concat(subNames, '/') or 'none')))
    elseif action == 'job' then
        if tokens[3] == 'clear' then
            if needsOnline() then
                return
            end

            bot:setCharVar('WB_S_MAIN', 0)
            bot:setCharVar('WB_S_SUB', 0)
            player:printToPlayer(string.format('%s picks their own jobs again.', name))
            return
        end

        local main = campaign.jobId(tokens[3])
        local sub  = tokens[4] and campaign.jobId(tokens[4]) or 0
        if main == nil or (tokens[4] and sub == nil) or sub == main then
            player:printToPlayer('Usage: !worldbot sponsor <charid> job <main> [sub] - job names (DRK) or ids; sub must differ from main.')
            return
        end

        if needsOnline() then
            return
        end

        bot:setCharVar('WB_S_MAIN', main)
        bot:setCharVar('WB_S_SUB', sub)
        local state = xi.worldbots.internal.getState(charId, GetSystemTime())
        if state then
            state.jobsRetryAt = 0
            if state.goal and state.goal.kind ~= 'jobs' then
                state.goal = nil -- plan afresh: head for the Mog House to change
            end
        end

        player:printToPlayer(string.format('%s will change to job %d%s at the next Mog House (an advanced job needs any job at 30 first).',
            name, main, sub ~= 0 and ('/' .. sub) or ''))
    elseif action == 'bazaar' then
        -- bazaar <listing> <max gil> | bazaar remove <n> | bazaar clear: its
        -- sponsor's augmented bazaar requests (WB_BZ1..3_L / _P), bought on its
        -- next Auction Counter visit, gil permitting (worldbots_bazaar.lua).
        -- (The website records the request; online, the game sets it here.)
        if bot == nil then
            player:printToPlayer(string.format('%s is resting - the request is saved for when it logs in.', name))
            return
        end
        local rows = {}
        for n = 1, 3 do
            local l = bot:getCharVar('WB_BZ' .. n .. '_L')
            if l > 0 then
                table.insert(rows, { l, bot:getCharVar('WB_BZ' .. n .. '_P') })
            end
        end
        local sub = tokens[3]
        if sub == 'remove' or sub == 'clear' then
            local n = tonumber(tokens[4] or '') or 0
            if sub == 'clear' then
                rows = {}
            elseif rows[n] then
                table.remove(rows, n)
            end
        else
            local listing, maxPrice = tonumber(sub or ''), tonumber(tokens[4] or '')
            if not listing or not maxPrice then
                player:printToPlayer('!worldbot sponsor <id> bazaar <listing> <max gil> | bazaar remove <n> | bazaar clear')
                return
            end
            local have = false
            for _, r in ipairs(rows) do
                have = have or r[1] == listing
            end
            if not have and #rows < 3 then
                table.insert(rows, { listing, maxPrice })
            end
        end
        for n = 1, 3 do
            bot:setCharVar('WB_BZ' .. n .. '_L', rows[n] and rows[n][1] or 0)
            bot:setCharVar('WB_BZ' .. n .. '_P', rows[n] and rows[n][2] or 0)
        end
        player:printToPlayer(string.format('%s has %d bazaar request(s) - bought at its next Auction Counter visit, gil permitting.', name, #rows))
    elseif action == 'leaveparty' then
        -- Out of its party, and no new one for 30 minutes - always: mid-fight
        -- it leaves as soon as the fight is over (worldbots_party.lua).
        if bot == nil then
            player:printToPlayer(string.format('%s is resting - not in a party.', name))
            return
        end

        local result = xi.worldbots.party.sponsorLeave(bot, charId, GetSystemTime())
        player:printToPlayer(string.format('%s %s, and will not look for another party for 30 minutes.', name,
            result == 'left' and 'left the party' or result == 'after_fight' and 'will leave the party as soon as this fight is over' or
            'is not in a party'))
    elseif action == 'partywith' then
        local otherId = tonumber(tokens[3])
        local other   = otherId and GetPlayerByID(otherId)
        if bot == nil or other == nil or not IsBotCharacter(otherId) then
            player:printToPlayer('Both bots must be online to party.')
            return
        end

        if campaign.bans(charId, otherId) then
            player:printToPlayer(string.format('%s and %s refuse to party together (a ban).', name, other:getName()))
            return
        end

        local now = GetSystemTime()
        local record = xi.worldbots.party.get(bot, charId, now)
        if other:getPartySize() > 1 then
            player:printToPlayer(string.format('%s is already in a party.', other:getName()))
        elseif record and record.leaderId == charId then
            if FormBotParty(charId, { otherId }) > 0 then
                table.insert(record.members, otherId)
                record.size = #record.members
                player:printToPlayer(string.format('%s invited %s into the party.', name, other:getName()))
            else
                player:printToPlayer('The party is full or the invite failed.')
            end
        elseif bot:getPartySize() > 1 then
            player:printToPlayer(string.format('%s is in someone else\'s party - only a leader can invite.', name))
        else
            local formed = xi.worldbots.party.forceForm({ charId, otherId }, now)
            player:printToPlayer(formed and string.format('%s formed a party with %s.', name, other:getName()) or 'Could not form that party.')
        end
    elseif action == 'ban' or action == 'unban' then
        local otherId = tonumber(tokens[3])
        if otherId == nil or otherId == charId then
            player:printToPlayer('Usage: !worldbot sponsor <charid> ban|unban <other charid>')
            return
        end

        if needsOnline() then
            return
        end

        bot:setCharVar('WB_S_BAN_' .. otherId, action == 'ban' and 1 or 0)
        player:printToPlayer(string.format('%s %s party with bot %d.', name, action == 'ban' and 'will never' or 'may again', otherId))
    else
        player:printToPlayer('Sponsor actions: status, online, rest, hold on|off, campaign ..., job ..., partywith, ban, unban.')
    end
end

commandObj.onTrigger = function(player, args)
    local sub, rest = (args or ''):match('^(%S*)%s*(.*)$')

    if sub == 'create' then
        local nameArg, raceArg, faceArg = rest:match('^(%S*)%s*(%S*)%s*(%S*)$')

        local name = nameArg ~= '' and nameArg or 'Bot'

        local race = resolveRace(raceArg ~= '' and raceArg or nil)
        if race == nil then
            player:printToPlayer(string.format('Invalid race "%s".', raceArg))
            usage(player)
            return
        end

        local face = resolveFace(faceArg ~= '' and faceArg or nil)
        if face == nil then
            player:printToPlayer(string.format('Invalid face "%s".', faceArg))
            usage(player)
            return
        end

        -- From the console there's no GM to stand next to: a random starting
        -- city, placed outside a Mog House on first login like a new character.
        local zoneId, x, y, z, rot, where
        if fromConsole(player) then
            local cities = STARTING_CITIES[math.random(1, #STARTING_CITIES)]
            zoneId, x, y, z, rot = xi.zone[cities[math.random(1, #cities)]], 0, 0, 0, math.random(0, 255)
            where = string.format('in zone %d', zoneId)
        else
            zoneId, x, y, z, rot = player:getZoneID(), player:getXPos(), player:getYPos(), player:getZPos(), player:getRotPos()
            where = 'at your position'
        end

        local charId = CreateBotCharacter(zoneId, x, y, z, rot, race, face, name, STARTING_JOBS[math.random(#STARTING_JOBS)], math.random(0, 2))
        if charId == 0 then
            player:printToPlayer('Failed to create bot character (name taken?) - see map server log.')
            return
        end

        player:printToPlayer(string.format('Created bot character "%s" (charid %d, race %d, face %d) %s. Use !worldbot spawn %d.', name, charId, race, face, where, charId))
    elseif sub == 'gearsnap' then
        -- gearsnap <charid>: the bot's totals as they stand (its gear on), one
        -- JSON line "SNAP {...}" - the website's gear planner works from these
        -- and the change a candidate set makes (tools/web_creator/gear_calc.py).
        local bot = GetPlayerByID(tonumber(rest) or 0)
        if bot == nil or not IsBotCharacter(bot:getID()) then
            player:printToPlayer('SNAP_FAILED not online')
            return
        end

        local out = {}
        local function put(key, value)
            table.insert(out, string.format('"%s":%s', key, tostring(math.floor((value or 0) * 1000 + 0.5) / 1000)))
        end

        put('level', bot:getMainLvl())
        -- (Level Sync: its stats as synced; its own level for what it can wear later)
        put('trueLevel', GetBotTrueLevel and GetBotTrueLevel(bot:getID()) or bot:getMainLvl())
        put('mjob', bot:getMainJob())
        put('slevel', bot:getSubLvl())
        put('sjob', bot:getSubJob())
        for _, stat in ipairs({ 'STR', 'DEX', 'VIT', 'AGI', 'INT', 'MND', 'CHR' }) do
            put(stat, bot:getStat(xi.mod[stat]))
        end
        put('ATT', bot:getStat(xi.mod.ATT, xi.slot.MAIN))
        put('ACC', bot:getACC())
        put('EVA', bot:getEVA())
        put('DEF', bot:getStat(xi.mod.DEF))
        put('HP', bot:getMaxHP())
        put('MP', bot:getMaxMP())
        put('dmgRank', bot:getWeaponDmgRank())
        put('skillType', bot:getWeaponSkillType(xi.slot.MAIN))
        put('weaponDmg', bot:getWeaponDmg())
        put('skill', bot:getSkillLevel(bot:getWeaponSkillType(xi.slot.MAIN)))
        for _, mod in ipairs({ 'ATTP', 'ACC', 'ATT', 'HASTE_GEAR', 'HASTE_MAGIC', 'HASTE_ABILITY', 'DOUBLE_ATTACK', 'TRIPLE_ATTACK',
            'QUAD_ATTACK', 'CRITHITRATE', 'CRIT_DMG_INCREASE', 'STORETP', 'DUAL_WIELD', 'MARTIAL_ARTS', 'ALL_WSDMG_ALL_HITS',
            'ALL_WSDMG_FIRST_HIT', 'WS_STR_BONUS', 'WS_DEX_BONUS', 'WS_VIT_BONUS', 'WS_AGI_BONUS', 'WS_INT_BONUS', 'WS_MND_BONUS',
            'WS_CHR_BONUS', 'MATT', 'MACC', 'CURE_POTENCY', 'REFRESH', 'REGEN', 'DMG', 'DMGPHYS', 'DMGMAGIC', 'ENMITY', 'TP_BONUS' }) do
            if xi.mod[mod] then
                put('mod_' .. mod, bot:getMod(xi.mod[mod]))
            end
        end
        for slot = 0, 15 do
            put('eq' .. slot, bot:getEquipID(slot))
        end
        -- Its own planned sets (worldbots_gear.lua), what each slot gets.
        if GetBotGearSetItems then
            for _, set in ipairs({ 'idle', 'engaged', 'ws', 'nuke', 'cure', 'enfeeble', 'waltz', 'precast' }) do
                local parts = {}
                for slot, itemId in pairs(GetBotGearSetItems(bot:getID(), set)) do
                    table.insert(parts, string.format('"%d":%d', slot, itemId))
                end
                if #parts > 0 then
                    table.insert(out, string.format('"set_%s":{%s}', set, table.concat(parts, ',')))
                end
            end
        end
        player:printToPlayer('SNAP {' .. table.concat(out, ',') .. '}')
    elseif sub == 'story' then
        -- story <charid> [go]: (read-only) its story so far, its trip, and the
        -- quests / missions it would pick now, best first. go: start one now.
        local idArg, go = rest:match('^(%d+)%s*(%a*)$')
        -- story <charid> unlock <JOB|sub>: off on that job's unlock trip now (a test).
        local uId, uJob = rest:match('^(%d+)%s+unlock%s+(%a+)$')
        if uId then
            local ub = GetPlayerByID(tonumber(uId))
            local job = uJob:lower() == 'sub' and 0 or xi.job[uJob:upper()]
            local pick = ub and job and xi.worldbots.quests.unlockPick(ub, job)
            if pick == nil then
                player:printToPlayer('story unlock: no such bot online, job, or open unlock trip')
                return
            end
            local st = xi.worldbots.internal.getState(ub:getID(), GetSystemTime())
            st.questTrip = nil
            local ok = xi.worldbots.quests.startTrip(ub, ub:getID(), st, pick, GetSystemTime())
            player:printToPlayer(string.format('story unlock: %s %s - %s', ub:getName(), ok and 'set off' or 'could not set off',
                tostring(xi.worldbots.quests.describe(st))))
            return
        end
        local bot = idArg and GetPlayerByID(tonumber(idArg))
        local Q = xi.worldbots.quests
        if rest == 'rebuild' then
            local cat = Q.rebuild()
            player:printToPlayer(string.format('story: catalogue rebuilt - %d quests, %d/%d/%d nation, %d ZM %d CoP %d ToAU', #cat.quests,
                #cat.missions[0], #cat.missions[1], #cat.missions[2], #cat.lines.zilart, #cat.lines.cop, #cat.lines.toau))
            local nbf, ncont, nmis = 0, 0, 0
            for _ in pairs(cat.battlefield or {}) do nbf = nbf + 1 end
            for _, ct in pairs(xi.battlefield and xi.battlefield.contents or {}) do
                ncont = ncont + 1
                if ct.isMission then nmis = nmis + 1 end
            end
            player:printToPlayer(string.format('story: mission battlefields %d (contents %d, isMission %d)', nbf, ncont, nmis))
            local ok, files = pcall(GetContainerFilenamesList)
            player:printToPlayer(string.format('story: list ok=%s n=%s first=%s', tostring(ok), type(files) == 'table' and #files or '-',
                type(files) == 'table' and tostring(files[1]) or tostring(files)))
            local q = type(files) == 'table' and files[300]
            if q then
                local f2 = (q:gsub('\\', '/'))
                local okR, obj = pcall(require, q)
                player:printToPlayer(string.format('story: sample %s match=%s require=%s qid=%s area=%s', f2, tostring(f2:match('scripts/(%a+)/([%a]+)/')),
                    tostring(okR), type(obj) == 'table' and tostring(obj.questId or obj.missionId) or tostring(obj), type(obj) == 'table' and tostring(obj.areaId) or '-'))
            end
            return
        end
        -- story unlocks [on|off]: the job unlock quests and their givers; on /
        -- off flips WORLDBOTS_REAL_UNLOCKS until the next restart (the
        -- setting itself is in settings/main.lua).
        local flip = rest:match('^unlocks%s*(%a*)$')
        if flip then
            if flip == 'on' or flip == 'off' then
                xi.settings.map.WORLDBOTS_REAL_UNLOCKS = flip == 'on'
            end
            player:printToPlayer(string.format('story unlocks: real unlocks %s (until restart if flipped here)',
                xi.worldbots.jobs.realUnlocks() and 'ON' or 'off'))
            for _, e in ipairs(Q.catalogue().wsQuests or {}) do
                player:printToPlayer(string.format('  ws %s: %s (skill %d %d) giver %s zone %s', e.wsName, e.name, e.skill, e.need,
                    e.giver.name, tostring(e.giver.zone)))
            end
            for job, list in pairs(Q.catalogue().unlocks or {}) do
                for _, e in ipairs(list) do
                    local g = Q.unlockGiver(e)
                    player:printToPlayer(string.format('  %s: %s (%s) giver %s zone %s', job == 0 and 'subjob' or xi.worldbots.log.jobName(job),
                        e.name, e.kind or '?', g and g.name or 'NOT FOUND', g and tostring(g.zone) or '-'))
                end
            end
            return
        end
        if rest == 'census' then
            local c = Q.census(GetSystemTime())
            player:printToPlayer(string.format('story census: %d online bots', c.bots))
            for k, v in pairs(c.why) do
                player:printToPlayer(string.format('  %-28s %d', k, v))
            end
            for k, v in pairs(c.goals) do
                player:printToPlayer(string.format('  due, holding goal %-12s %d', k, v))
            end
            for i, o in ipairs(c.overdue) do
                if i > 5 then
                    break
                end
                player:printToPlayer(string.format('  late %s (%d) %dm, goal %s', o.name, o.id, math.floor(o.late / 60), o.goal))
            end
            for k, v in pairs(c.bfWant) do
                player:printToPlayer(string.format('  next mission ends in a battlefield: %s x%d -%s', k, v, c.bfWho and c.bfWho[k] or ''))
            end
            return
        end
        if bot == nil or Q == nil then
            player:printToPlayer('story: not online')
            return
        end
        local state = xi.worldbots.internal.getState(bot:getID(), GetSystemTime())
        local s = Q.summary(bot)
        player:printToPlayer(string.format('story %s: nation %d rank %d, quests %d, missions %d, ZM %d/%d, CoP %d/%d, ToAU %d/%d, init %d, next-in %d, trip: %s',
            bot:getName(), s.nation, s.rank, s.quests, s.missions, s.lines.zilart.done, s.lines.zilart.total, s.lines.cop.done, s.lines.cop.total,
            s.lines.toau.done, s.lines.toau.total, bot:getCharVar('[WB]StoryInit'), bot:getCharVar('[WB]QuestNext') - GetSystemTime(),
            tostring(Q.describe(state))))
        local ready = {}
        for _, e in ipairs(Q.wsReady(bot)) do
            table.insert(ready, e.wsName)
        end
        player:printToPlayer('  quest weapon skills ready to learn: ' .. (#ready > 0 and table.concat(ready, ', ') or 'none'))
        local accMissing, acc = Q.access(bot, state)
        player:printToPlayer(string.format('  access still to get: unlock %s, rank %s, Sky %s, Sea %s - next: %s', tostring(accMissing.unlock),
            tostring(s.access.rank), tostring(s.access.sky), tostring(s.access.sea),
            acc and (acc.kind .. ' ' .. acc.entry.name .. ' (' .. tostring(acc.why) .. ')') or 'none open at its level'))
        for i, o in ipairs(Q.options(bot, GetSystemTime())) do
            if i > 6 then
                break
            end
            local bf = o.kind ~= 'quest' and Q.catalogue().battlefield[o.entry.obj.areaId .. ':' .. o.entry.obj.missionId]
            player:printToPlayer(string.format('  %.1f %s %s (%s) giver %s zone %s%s', o.score, o.kind, o.entry.name, tostring(o.why),
                o.entry.giver and o.entry.giver.name or '?', o.entry.giver and tostring(o.entry.giver.zone) or '?', bf and (' BATTLEFIELD ' .. table.concat(bf, '+')) or ''))
        end
        if go == 'go' then
            bot:setCharVar('[WB]QuestNext', 0)
            state.goal, state.nextGoalCheckAt = nil, nil
            player:printToPlayer('story: it will pick on its next goal')
        end
    elseif sub == 'orders' then
        -- orders: (read-only) the crafters' order board (worldbots_orders.lua).
        local list = xi.worldbots.orders and xi.worldbots.orders.list() or {}
        player:printToPlayer(string.format('orders: %d open', #list))
        for _, o in ipairs(list) do
            local crafter = o.claimedBy and GetPlayerByID(o.claimedBy)
            player:printToPlayer(string.format('  %s wants %s for %d gil, %dm ago - %s', o.customerName, o.name, o.price,
                math.floor((GetSystemTime() - o.at) / 60), o.claimedBy and ('taken by ' .. (crafter and crafter:getName() or tostring(o.claimedBy))) or 'not taken'))
        end
    elseif sub == 'selfcheck' then
        -- selfcheck <charid>: (read-only) why its own upgrade plan isn't under way.
        local bot = GetPlayerByID(tonumber(rest) or 0)
        if bot == nil then
            player:printToPlayer('selfcheck: not online')
            return
        end
        local c = xi.worldbots.campaign.get(bot)
        player:printToPlayer(string.format('selfcheck %s: lvl %d party %d next-in %d campaign %s busy %s queue %d wishes %d',
            bot:getName(), bot:getMainLvl(), bot:getPartySize(), bot:getCharVar('WB_A_NEXT') - GetSystemTime(),
            c and (c.kind .. ':' .. c.a) or 'none', tostring(xi.worldbots.endgame.busy(bot:getID())),
            #xi.worldbots.campaign.queue(bot), #xi.worldbots.campaign.wishlist(bot)))
        for i = 1, 3 do
            local item, mobId = bot:getCharVar('WB_A' .. i .. '_ITEM'), bot:getCharVar('WB_A' .. i .. '_MOB')
            if item > 0 then
                local mob = GetMobByID(mobId)
                player:printToPlayer(string.format('  target %d: item %d (have %d) mob %d %s lvl %s', i, item, bot:getItemCount(item), mobId,
                    mob and mob:getName() or 'MISSING', mob and tostring(mob:getMainLvl()) or '-'))
            end
        end
    elseif sub == 'upgrades' then
        -- upgrades <charid> [b:<item>:<max>] [f:<mob>:<item>] ...: its own upgrade
        -- plan from the website (tools/web_creator/upgrade_planner.py) - up to 3
        -- Auction House buys (WB_A_BUY<n>) and 3 farm / NM targets (WB_A<n>),
        -- replacing the last plan. Website console only.
        local idArg, list = rest:match('^(%d+)%s*(.*)$')
        local bot = idArg and GetPlayerByID(tonumber(idArg))
        if bot == nil or not IsBotCharacter(bot:getID()) then
            player:printToPlayer('UPGRADES_FAILED not online')
            return
        end
        for n = 1, 3 do
            bot:setCharVar('WB_A_BUY' .. n .. '_ITEM', 0)
            bot:setCharVar('WB_A_BUY' .. n .. '_MAX', 0)
            bot:setCharVar('WB_A' .. n .. '_ITEM', 0)
            bot:setCharVar('WB_A' .. n .. '_MOB', 0)
        end
        local nb, nf = 0, 0
        for kind, a, b in (list or ''):gmatch('(%a):(%d+):(%d+)') do
            if kind == 'b' and nb < 3 then
                nb = nb + 1
                bot:setCharVar('WB_A_BUY' .. nb .. '_ITEM', tonumber(a))
                bot:setCharVar('WB_A_BUY' .. nb .. '_MAX', tonumber(b))
            elseif kind == 'f' and nf < 3 then
                nf = nf + 1
                bot:setCharVar('WB_A' .. nf .. '_MOB', tonumber(a))
                bot:setCharVar('WB_A' .. nf .. '_ITEM', tonumber(b))
            end
        end
        bot:setCharVar('WB_A_AT', GetSystemTime())
        player:printToPlayer(string.format('UPGRADES %d buy(s), %d farm(s) for %s', nb, nf, bot:getName()))
    elseif sub == 'createfor' then
        -- createfor <name> <race> <face> <size 0-2> <job 1-6> <nation 0-2> [soc cmp loy rck grd]:
        -- a bot an account made on the website (tools/web_creator/bot_create.py),
        -- everything chosen, started in one of its nation's cities and logged
        -- straight in, with the personality its owner picked (the five traits,
        -- 0-100, worldbots_relations.lua TRAITS order; omitted = rolled as
        -- usual). Website console only. The last line is read back:
        -- "CREATED <charid>" or "CREATE_FAILED <reason>".
        if not fromConsole(player) then
            player:printToPlayer('createfor is for the website only - use !worldbot create.')
            return
        end

        local nameArg, raceArg, faceArg, sizeArg, jobArg, nationArg, traitArgs = rest:match('^(%a+)%s+(%d+)%s+(%d+)%s+(%d+)%s+(%d+)%s+(%d+)%s*([%d%s]*)$')
        local traits = {}
        for v in (traitArgs or ''):gmatch('%d+') do
            table.insert(traits, math.min(100, tonumber(v)))
        end
        local traitDefs = xi.worldbots.relations and xi.worldbots.relations.TRAITS or {}
        if #traits > 0 and #traits ~= #traitDefs then
            player:printToPlayer(string.format('CREATE_FAILED expected %d personality values', #traitDefs))
            return
        end
        local race   = raceArg and resolveRace(raceArg)
        local face   = faceArg and resolveFace(faceArg)
        local size   = tonumber(sizeArg or '')
        local job    = tonumber(jobArg or '')
        local nation = tonumber(nationArg or '')
        if not nameArg or not race or not face or not size or size > 2 or not job or job < 1 or job > 6 or not nation or nation > 2 then
            player:printToPlayer('CREATE_FAILED bad arguments (createfor <name> <race> <face> <size> <job> <nation>)')
            return
        end

        local cities = STARTING_CITIES[nation + 1]
        local zoneId = xi.zone[cities[math.random(1, #cities)]]
        local charId = CreateBotCharacter(zoneId, 0, 0, 0, math.random(0, 255), race, face, nameArg, job, size)
        if charId == 0 then
            player:printToPlayer('CREATE_FAILED that name is taken')
            return
        end

        local bot = SpawnBotCharacter(charId)
        if bot == nil then
            -- (The website writes the personality straight to the database
            -- then: nothing's cached while it's offline.)
            player:printToPlayer(string.format('Created %s (charid %d); it logs in with the next bots.', nameArg, charId))
            player:printToPlayer(string.format('CREATED %d OFFLINE', charId))
            return
        end

        if #traits > 0 then
            for i, t in ipairs(traitDefs) do
                bot:setCharVar(t.var, traits[i])
            end
            bot:setCharVar('WB_P_SET', 1)
        end
        player:printToPlayer(string.format('Created %s (charid %d) and logged it in.', nameArg, charId))
        player:printToPlayer(string.format('CREATED %d', charId))
    elseif sub == 'edit' then
        local charIdArg, raceArg, faceArg, nameArg = rest:match('^(%S*)%s*(%S*)%s*(%S*)%s*(%S*)$')

        local charId = tonumber(charIdArg)
        if charId == nil then
            usage(player)
            return
        end

        local current = GetBotAppearance(charId)
        if current == nil then
            player:printToPlayer(string.format('No bot character with charid %d.', charId))
            return
        end

        local race = resolveRaceKeep(raceArg ~= '' and raceArg or nil, current.race)
        if race == nil then
            player:printToPlayer(string.format('Invalid race "%s".', raceArg))
            usage(player)
            return
        end

        local face = resolveFaceKeep(faceArg ~= '' and faceArg or nil, current.face)
        if face == nil then
            player:printToPlayer(string.format('Invalid face "%s".', faceArg))
            usage(player)
            return
        end

        local name = (nameArg ~= '' and nameArg ~= '-') and nameArg or current.name

        -- Editing the DB row doesn't change what's already spawned in the world -
        -- despawn first so the new appearance is what shows up next time it's spawned.
        xi.worldbots.forget(charId)
        DespawnBotCharacter(charId)

        if not EditBotCharacter(charId, race, face, name) then
            player:printToPlayer('Failed to edit bot character - see map server log.')
            return
        end

        player:printToPlayer(string.format('Edited bot charid %d: name "%s", race %d, face %d. Use !worldbot spawn %d to see it.', charId, name, race, face, charId))
    elseif sub == 'spawn' then
        local charId = tonumber(rest)
        if charId == nil then
            usage(player)
            return
        end

        local bot = SpawnBotCharacter(charId)
        if bot == nil then
            player:printToPlayer('Failed to spawn bot - see map server log.')
            return
        end

        player:printToPlayer(string.format('Spawned bot charid %d.', charId))
    elseif sub == 'despawn' then
        local charId = tonumber(rest)
        if charId == nil then
            usage(player)
            return
        end

        if not IsBotCharacter(charId) then
            player:printToPlayer(string.format('No bot character with charid %d.', charId))
            return
        end

        xi.worldbots.forget(charId)
        DespawnBotCharacter(charId)
        player:printToPlayer(string.format('Despawned bot charid %d.', charId))
    elseif sub == 'populate' then
        local countToken, mode = (rest or ''):match('^(%S+)%s*(%S*)$')
        local count = tonumber(countToken)
        if count == nil or count < 1 or (mode ~= '' and mode ~= 'here') then
            usage(player)
            return
        end

        count = math.min(math.floor(count), POPULATE_MAX)

        local here     = mode == 'here'
        local created  = 0
        local leveling = 0
        local byNation = { 0, 0, 0 }

        for _ = 1, count do
            -- Where it starts: a random nation's random starting city (like a
            -- new character), or the GM's spot for 'here'.
            local nation = math.random(1, #STARTING_CITIES)
            local zoneId, x, y, z

            if here then
                zoneId, x, y, z = player:getZoneID(), player:getXPos(), player:getYPos(), player:getZPos()
            else
                local cities = STARTING_CITIES[nation]
                zoneId, x, y, z = xi.zone[cities[math.random(1, #cities)]], 0, 0, 0
            end

            -- A name can clash with an existing character - try candidates in turn.
            local charId = 0
            -- The race first, then a name that suits its gender; a reserved
            -- name with a fixed look always gets that look (worldbots_names.lua).
            local race, face = resolveRace(nil), resolveFace(nil)
            local job, size  = STARTING_JOBS[math.random(#STARTING_JOBS)], math.random(0, 2)
            for _, name in ipairs(xi.worldbotsNames.candidates(12, xi.worldbotsNames.raceGender(race))) do
                local look = xi.worldbotsNames.look(name) or {}
                local r    = look.race or race
                if look.race == nil and look.gender and xi.worldbotsNames.raceGender(r) ~= look.gender then
                    -- A gender but no race given: a random race of that gender.
                    repeat
                        r = resolveRace(nil)
                    until xi.worldbotsNames.raceGender(r) == look.gender
                end

                charId = CreateBotCharacter(zoneId, x, y, z, math.random(0, 255), r, look.face or face, name, job, look.size or size)
                if charId ~= 0 then
                    break
                end
            end

            -- Not spawned here: a burst of logins stalls the server long
            -- enough for its watchdog to kill it. Queued, the engine logs them
            -- in a few at a time (UpdateBotLogins, map.WORLDBOTS_LOGINS_PER_TICK)
            -- as the online population (map.WORLDBOTS_POPULATION) has room.
            -- They're anchored where they first step out (or at the GM's spot).
            if charId ~= 0 then
                created = created + 1
                QueueBotLogin(charId)
                if here then
                    -- Levels in this zone once it's in (worldbots.lua pickGoal).
                    SetServerVariable('WB_HERE_' .. charId, zoneId)
                    leveling = leveling + 1
                else
                    byNation[nation] = byNation[nation] + 1
                end
            end
        end

        local pop = GetBotPopulation()
        local room = pop.target == 0 and created or math.max(0, pop.target - pop.online)
        local note = room >= created and 'they log in a few at a time over the next minute or two'
            or string.format('%d of %d bots are online already (target %d): the rest wait their turn - !worldbot population <n> to raise it',
                pop.online, pop.target, pop.target)
        if here then
            player:printToPlayer(string.format('Created %d/%d bot(s) to level in this zone; %s.', created, count, note))
        else
            player:printToPlayer(string.format('Created %d/%d bot(s) in their starting cities (%d San d\'Oria, %d Bastok, %d Windurst); %s.',
                created, count, byNation[1], byNation[2], byNation[3], note))
        end
    elseif sub == 'delete' and rest == 'all' then
        local count = 0
        for _, bot in ipairs(GetBotList()) do
            xi.worldbots.forget(bot.charId)
            if DeleteBotCharacter(bot.charId) then
                count = count + 1
            end
        end

        player:printToPlayer(string.format('Deleted %d bot(s) and their accounts.', count))
    elseif sub == 'delete' then
        local charId = tonumber(rest)
        if charId == nil then
            usage(player)
            return
        end

        xi.worldbots.forget(charId)
        if not DeleteBotCharacter(charId) then
            player:printToPlayer(string.format('No bot character with charid %d.', charId))
            return
        end

        player:printToPlayer(string.format('Deleted bot charid %d and its account.', charId))
    elseif sub == 'travel' then
        local charIdArg, zoneArg = rest:match('^(%S*)%s*(%S*)$')
        local charId     = tonumber(charIdArg)
        local destZoneId = tonumber(zoneArg)
        if charId == nil or destZoneId == nil then
            usage(player)
            return
        end

        local goal, reason = xi.worldbots.setGoal(charId, 'zone', destZoneId)
        if goal == nil then
            player:printToPlayer(string.format('Bot %d cannot travel: %s.', charId, reason))
            return
        end

        player:printToPlayer(string.format('Bot %d travelling to zone %d.', charId, goal.zoneId))
    elseif sub == 'goal' then
        local charIdArg, kindArg, zoneToken = rest:match('^(%S*)%s*(%S*)%s*(%S*)$')

        -- !worldbot goal all <kind> [zoneid]: every spawned bot in that zone
        -- (in game, default: the GM's).
        if charIdArg == 'all' and kindArg ~= '' then
            local zoneId = zoneArg(player, zoneToken)
            if zoneId == nil then
                player:printToPlayer('From the console, name the zone: !worldbot goal all <level|home> <zoneid>')
                return
            end

            local count = 0
            for _, bot in ipairs(GetBotList()) do
                if bot.spawned and bot.zoneId == zoneId and xi.worldbots.setGoal(bot.charId, kindArg, nil) then
                    count = count + 1
                end
            end

            player:printToPlayer(string.format('Gave %d bot(s) in zone %d the goal: %s.', count, zoneId, kindArg))
            return
        end

        local charId = tonumber(charIdArg)
        if charId == nil then
            usage(player)
            return
        end

        if kindArg == '' then
            local goal = xi.worldbots.getGoal(charId)
            if goal == nil then
                player:printToPlayer(string.format('Bot %d has no goal yet.', charId))
            else
                local remaining = goal.untilTime and math.max(0, goal.untilTime - GetSystemTime()) or nil
                player:printToPlayer(string.format('Bot %d: %s in zone %d - %s', charId, goal.kind, goal.zoneId,
                    goal.settled and string.format('settled, %d min left', math.floor((remaining or 0) / 60)) or 'on the way'))
                if goal.reachSpot then
                    player:printToPlayer(string.format('  reach spot (%.0f, %.0f, %.0f)', goal.reachSpot.x, goal.reachSpot.y, goal.reachSpot.z))
                end
                if goal.spot then
                    player:printToPlayer(string.format('  spot (%.0f, %.0f, %.0f)', goal.spot.x, goal.spot.y, goal.spot.z))
                end
                local st = xi.worldbots.internal.getState(charId)
                if st and st.walk then
                    player:printToPlayer(string.format('  walk %s to (%.0f, %.0f, %.0f) attempts %s', tostring(st.walk.purpose),
                        st.walk.target.x, st.walk.target.y, st.walk.target.z, tostring(st.walk.attempts)))
                end
                local taken = {}
                for z in pairs(goal.warpsTaken or {}) do
                    table.insert(taken, tostring(z))
                end
                player:printToPlayer(string.format('  warps taken for it (not again): %s', #taken > 0 and table.concat(taken, ',') or 'none'))
            end

            return
        end

        local goal, reason = xi.worldbots.setGoal(charId, kindArg, nil)
        if goal == nil then
            player:printToPlayer(string.format('Bot %d: cannot set goal: %s.', charId, reason))
            return
        end

        player:printToPlayer(string.format('Bot %d: new goal %s in zone %d.', charId, goal.kind, goal.zoneId))
    elseif sub == 'give' then
        local charIdArg, itemArg, qtyArg = rest:match('^(%S*)%s*(%S*)%s*(%S*)$')
        local charId = tonumber(charIdArg)
        local itemId = tonumber(itemArg)
        local qty    = tonumber(qtyArg) or 1
        if charId == nil or itemId == nil then
            usage(player)
            return
        end

        local bot = GetPlayerByID(charId)
        if bot == nil or not IsBotCharacter(charId) then
            player:printToPlayer(string.format('Bot %d is not spawned.', charId))
            return
        end

        if not bot:addItem(itemId, qty, true) then
            player:printToPlayer(string.format('Bot %d could not take item %d (inventory full or invalid item).', charId, itemId))
            return
        end

        local result = ManageBotInventory(charId)
        player:printToPlayer(string.format('Gave bot %d item %d x%d - equipped %d, learned %d.', charId, itemId, qty, result.equipped, result.learned))
    elseif sub == 'gear' then
        local charId = tonumber(rest)
        if charId == nil then
            usage(player)
            return
        end

        local result = ManageBotInventory(charId)
        local planned = xi.worldbots.replanGear(charId)
        player:printToPlayer(string.format('Bot %d: equipped %d, learned %d%s.', charId, result.equipped, result.learned,
            planned and ', gear sets re-planned' or ''))
    elseif sub == 'wsdmg' then
        local name = rest and rest:match('^(%S+)')
        local bot  = name and GetPlayerByName(name)
        if bot == nil then
            player:printToPlayer('Usage: !worldbot wsdmg <bot name> (it must be online)')
            return
        end

        -- Optional: a comma-separated list of weapon skill script names to
        -- score instead of the ones it knows (wsdmg Elena viper_bite,cyclone).
        local list   = rest:match('^%S+%s+(%S+)')
        local skills = {}
        local best   = nil
        if list then
            local bestDamage = 0
            for script in list:gmatch('[^,]+') do
                table.insert(skills, { id = 0, name = script })
                local ok, damage = pcall(xi.worldbots.skillchain.wsDamage, bot, skills[#skills])
                if ok and damage and damage > bestDamage then
                    best, bestDamage = script, damage
                end
            end

            for _, ws in ipairs(skills) do
                ws.id = ws.name == best and -1 or 0
            end

            best = best and -1
        else
            skills = GetBotWeaponSkills(bot:getID()) or {}
            best   = xi.worldbots.skillchain.strongest(bot, bot:getID(), os.time())
        end

        player:printToPlayer(string.format('%s: %d weapon skill(s) at %d TP', bot:getName(), #skills, bot:getTP()))
        -- Its weapon's skill: what it has now, and the cap for its job and level.
        local weapon = bot:getEquippedItem(xi.slot.MAIN)
        local skillType = weapon and weapon:getSkillType() or xi.skill.HAND_TO_HAND
        player:printToPlayer(string.format('  job %d/%d lv %d/%d, weapon %s (skill type %d): skill %d, cap %d',
            bot:getMainJob(), bot:getSubJob(), bot:getMainLvl(), bot:getSubLvl(), weapon and weapon:getName() or 'none',
            skillType, bot:getSkillLevel(skillType), bot:getMaxSkillLevel(bot:getMainLvl(), bot:getMainJob(), skillType)))
        for _, ws in ipairs(skills) do
            local ok, damage = pcall(xi.worldbots.skillchain.wsDamage, bot, ws)
            player:printToPlayer(string.format('  %s%s: %s', ws.name, ws.id == best and ' (picked)' or '',
                ok and damage and string.format('%.0f', damage) or (ok and 'n/a' or ('error ' .. tostring(damage)))))
        end
    elseif sub == 'inv' then
        local charId = tonumber(rest)
        if charId == nil then
            usage(player)
            return
        end

        local items = GetBotItems(charId)
        if #items == 0 then
            player:printToPlayer(string.format('Bot %d has no items (or is not spawned).', charId))
            return
        end

        local SLOT_NAMES = { [0] = 'main', 'sub', 'range', 'ammo', 'head', 'body', 'hands', 'legs', 'feet', 'neck', 'waist', 'ear1', 'ear2', 'ring1', 'ring2', 'back' }
        for _, item in ipairs(items) do
            local equipped = item.equipSlot >= 0 and string.format(' * %s', SLOT_NAMES[item.equipSlot] or '?') or ''
            player:printToPlayer(string.format('  [%d:%d] %s (%d) x%d%s', item.container, item.slot, item.name, item.itemId, item.quantity, equipped))
        end
    elseif sub == 'ahprice' then
        local itemToken, a, b = rest:match('^(%S*)%s*(%S*)%s*(%S*)$')
        local itemId          = resolveItem(itemToken ~= '' and itemToken or nil)
        if itemId == nil or GetItemByID(itemId) == nil then
            usage(player)
            return
        end

        local start = GetBotAuctionStartPrice(itemId)
        local mine  = { single = start.manualSingle and start.single or 0, stacks = start.manualStacks and start.stacks or 0 }

        if a == 'off' or a == 'on' then
            SetBotAuctionPrice(itemId, mine.single, mine.stacks, a == 'on')
        elseif a == 'clear' then
            ClearBotAuctionPrice(itemId)
        elseif a ~= '' then
            local single = a == '-' and mine.single or tonumber(a)
            local stacks = (b == '' or b == '-') and mine.stacks or tonumber(b)
            if single == nil or stacks == nil or single < 0 or stacks < 0 then
                usage(player)
                return
            end

            SetBotAuctionPrice(itemId, single, stacks, start.allow)
        end

        showAHPrice(player, itemId)
    elseif sub == 'ah' then
        local charIdArg, action = rest:match('^(%S*)%s*(%S*)$')
        local charId            = tonumber(charIdArg)
        if charId == nil or not IsBotCharacter(charId) then
            usage(player)
            return
        end

        if action == 'visit' then
            local state = xi.worldbots.internal.getState(charId, GetSystemTime())
            state.nextAHAt = 0
            local goal = state.goal
            if goal and goal.settled then
                goal.untilTime = GetSystemTime() -- pick its next goal now
            end

            player:printToPlayer('It will head for the auction house at its next goal (if it has something to sell or listings).')
        end

        if action == 'why' then
            local bot = GetPlayerByID(charId)
            if bot == nil then
                player:printToPlayer('That bot is not spawned.')
                return
            end

            for _, line in ipairs(xi.worldbots.ah.explain(bot, charId, GetSystemTime())) do
                player:printToPlayer(line)
            end
        end

        player:printToPlayer(string.format('AH purse: %d gil', GetBotAuctionPurse(charId)))
        local listings = GetBotAuctionListings(charId)
        if #listings == 0 then
            player:printToPlayer('  no listings')
        end

        for _, listing in ipairs(listings) do
            player:printToPlayer(string.format('  %s%s at %d gil, listed %d min ago', listing.name, listing.stack and ' (stack)' or '', listing.price,
                math.floor((GetSystemTime() - listing.listedAt) / 60)))
        end
    elseif sub == 'vendors' then
        local zoneId = zoneArg(player, rest)
        if zoneId == nil then
            player:printToPlayer('From the console, name the zone: !worldbot vendors <zoneid>')
            return
        end

        local vendors = GetBotVendors(zoneId)
        player:printToPlayer(string.format('%d vendor spot(s) bots can sell at in zone %d', #vendors, zoneId))
        for _, v in ipairs(vendors) do
            player:printToPlayer(string.format('  (%.1f, %.1f, %.1f)', v.x, v.y, v.z))
        end
    elseif sub == 'route' then
        -- !worldbot route <fromzone> <tozone> [charid]: the travel planner's next
        -- line and hop count between two zones; with a bot, its goal, travel, party
        -- record and (as an event organiser) where its event's members are.
        local a, b, c = (rest or ''):match('^(%d+)%s+(%d+)%s*(%d*)$')
        if a == nil then
            player:printToPlayer('!worldbot route <fromzone> <tozone> [charid]')
            return
        end
        local r = GetBotRouteNextLine(tonumber(a), tonumber(b), tonumber(c))
        player:printToPlayer(r and string.format('next line %s -> zone %s, %s hops', tostring(r.id), tostring(r.zoneId), tostring(r.hops)) or 'no route')
        local id = tonumber(c)
        local st = id and xi.worldbots.internal and xi.worldbots.internal.peekState and xi.worldbots.internal.peekState(id)
        if st then
            local g = st.goal
            player:printToPlayer(string.format('goal=%s zone=%s travel=%s walk=%s inCombat=%s',
                g and g.kind or 'nil', g and tostring(g.zoneId) or '-', st.travel and 'yes' or 'no', st.walk and 'yes' or 'no', tostring(st.inCombat)))
            for _, part in ipairs({ 'travel', 'walk', 'goal' }) do
                for k, v in pairs(st[part] or {}) do
                    if type(v) ~= 'table' then
                        player:printToPlayer(string.format('  %s.%s = %s', part, k, tostring(v)))
                    end
                end
            end
            local pb = GetPlayerByID(id)
            local rec = pb and xi.worldbots.party and xi.worldbots.party.get and xi.worldbots.party.get(pb, id, GetSystemTime())
            for k, v in pairs(rec or {}) do
                if type(v) ~= 'table' then
                    player:printToPlayer(string.format('  party.%s = %s', k, tostring(v)))
                elseif k == 'excused' or k == 'members' then
                    local ks = {}
                    for kk, vv in pairs(v) do ks[#ks + 1] = tostring(kk) .. '=' .. tostring(type(vv) == 'table' and (vv.charId or '?') or vv) end
                    player:printToPlayer(string.format('  party.%s = {%s}', k, table.concat(ks, ' ')))
                end
            end
            for _, ev in pairs((xi.worldbots.endgame or {}).active or {}) do
                if ev.organiser == id and pb then
                    for mid in pairs(ev.members or {}) do
                        local mb = GetPlayerByID(mid)
                        player:printToPlayer(string.format('  ev member %d %s zone %s dist %s dead %s', mid, mb and mb:getName() or '?',
                            mb and mb:getZoneID() or '-', mb and mb:getZoneID() == pb:getZoneID() and string.format('%.1f', pb:checkDistance(mb)) or '-',
                            mb and tostring(mb:isDead()) or '-'))
                    end
                end
            end
        end
    elseif sub == 'lines' then
        local zoneId = zoneArg(player, rest)
        if zoneId == nil then
            player:printToPlayer('From the console, name the zone: !worldbot lines <zoneid>')
            return
        end

        local lines = xi.worldbots.zoneLines(zoneId)
        if #lines == 0 then
            player:printToPlayer(string.format('No zone lines bots can use in zone %d.', zoneId))
        else
            for _, line in ipairs(lines) do
                player:printToPlayer(string.format('  line %d -> zone %d at (%.1f, %.1f, %.1f)', line.id, line.zoneId, line.x, line.y, line.z))
            end
        end
    elseif sub == 'navrebuild' then
        -- Rebuild a zone's navmesh with some settings changed (the rest stay at
        -- their defaults; see !rebuildnavmesh), from the console - no GM needs to
        -- be in the zone. Runs in the background and is saved over its .nav.
        local zoneId = tonumber((rest or ''):match('^(%d+)'))
        local zone   = zoneId and GetZone(zoneId)
        if zone == nil then
            player:printToPlayer('Usage: !worldbot navrebuild <zoneid> [key=value ...] (the zone must be loaded)')
            return
        end

        local cfg, parts = {}, {}
        for key, value in (rest or ''):gmatch('(%a+)=(%S+)') do
            if value == 'true' or value == 'false' then
                cfg[key] = value == 'true'
            else
                cfg[key] = tonumber(value)
            end

            table.insert(parts, key .. '=' .. value)
        end

        zone:rebuildNavmesh(cfg)
        player:printToPlayer(string.format('Rebuilding the navmesh of zone %d%s - give it a minute, then test with navroute.',
            zoneId, #parts > 0 and (' with ' .. table.concat(parts, ' ')) or ''))
    elseif sub == 'navroute' then
        -- !worldbot navroute <zone> x y z x y z: the navmesh route between two points.
        local n = {}
        for v in (rest or ''):gmatch('%S+') do
            n[#n + 1] = tonumber(v)
        end
        if #n ~= 7 then
            player:printToPlayer('!worldbot navroute <zoneid> x1 y1 z1 x2 y2 z2')
            return
        end
        local r = GetBotNavRoute(n[1], n[2], n[3], n[4], n[5], n[6], n[7])
        player:printToPlayer(string.format('islands: %d -> %d', r.fromIsland or 0, r.toIsland or 0))
        if r.route then
            player:printToPlayer(string.format('complete route, %d corners:', #r.route))
            for _, p in ipairs(r.route) do
                player:printToPlayer(string.format('  (%.1f, %.1f, %.1f)', p.x, p.y, p.z))
            end
        else
            player:printToPlayer('no complete route')
        end
        if r.pathEnd then
            player:printToPlayer(string.format('normal path ends at (%.1f, %.1f, %.1f)%s', r.pathEnd.x, r.pathEnd.y, r.pathEnd.z, r.partial and ' (partial)' or ''))
        end
    elseif sub == 'jobs' then
        local charId = tonumber(rest)
        if not charId then
            usage(player)
            return
        end

        local text = xi.worldbots.describeJobs(charId)
        player:printToPlayer(text or 'That bot is not spawned.')
    elseif sub == 'career' then
        local charIdToken, jobToken = (rest or ''):match('^(%S+)%s+(%S+)$')
        local charId = tonumber(charIdToken)
        local job    = tonumber(jobToken) or (jobToken and xi.job[string.upper(jobToken)])
        if not charId or not job or job <= 0 or not IsBotCharacter(charId) then
            usage(player)
            return
        end

        xi.worldbots.setCareer(charId, job)
        player:printToPlayer(string.format('Bot %d career set to job %d; it changes jobs at its next goal.', charId, job))
    elseif sub == 'testers' then
        -- !worldbot testers create|on|off|home <bot>|job <bot> <main> [sub]|prep <bot|all>|list
        -- (worldbots_testers.lua): the level 75 test group.
        local T = xi.worldbots.testers
        local action, args2 = (rest or ''):match('^(%S*)%s*(.*)$')
        if action ~= 'off' then
            T.touch() -- (in use: they stay on - T.idleOff)
        end
        local function botOf(token)
            local id = tonumber(token)
            local b  = id and GetPlayerByID(id) or (token and token ~= '' and GetPlayerByName(token))
            return b and T.is(b:getID()) and b or nil
        end

        if action == 'create' then
            -- Everyone on the roster not made yet, in Bastok Markets (moved to
            -- the testers' home once it's set).
            local made, have = {}, {}
            for _, id in ipairs(T.ids()) do
                local app = GetBotAppearance(id)
                if app then
                    have[string.lower(app.name)] = true
                end
            end
            for _, r in ipairs(T.ROSTER) do
                local name = T.NAME_PREFIX .. r[1]
                if not have[string.lower(name)] then
                    local charId = CreateBotCharacter(xi.zone.BASTOK_MARKETS, 0, 0, 0, math.random(0, 255), resolveRace(nil), resolveFace(nil),
                        name, xi.job[r[2]], math.random(0, 2))
                    if charId ~= 0 then
                        table.insert(made, charId)
                        SetServerVariable('WB_TESTER_JOBS_' .. charId, xi.job[r[2]] * 100 + xi.job[r[3]])
                    else
                        player:printToPlayer(string.format('Could not create %s (name taken?)', name))
                    end
                end
            end
            T.register(made)
            player:printToPlayer(string.format('Created %d testers (%d in all). Next: !worldbot testers on', #made, #T.ids()))
        elseif action == 'on' then
            local on, ids = 0, {}
            for _, id in ipairs(T.ids()) do
                local bot = GetPlayerByID(id) or SpawnBotCharacter(id)
                if bot then
                    on = on + 1
                    table.insert(ids, id)
                end
            end
            -- Their linkshell, the first time they're all about.
            local ls = xi.worldbots.linkshell
            if T.shell() == 0 or ls.info(T.shell()) == nil then
                local free = {}
                for _, id in ipairs(ids) do
                    if ls.endgameOf(id) == 0 then
                        table.insert(free, id)
                    end
                end
                if #free >= 2 then
                    SetServerVariable('WB_TESTERS_LS', GetServerVariable('WB_LS_NEXT') > 0 and GetServerVariable('WB_LS_NEXT') or 1)
                    local lsId = ls.found(free, GetSystemTime(), ls.ENDGAME) -- (an endgame linkshell: they test the endgame)
                    SetServerVariable('WB_TESTERS_LS', lsId or 0)
                    player:printToPlayer(string.format('Founded the testers\' linkshell (%d).', lsId or 0))
                end
            end
            -- Everyone to the home spot.
            local homeZone, spot = T.home()
            if homeZone then
                for _, id in ipairs(ids) do
                    local bot = GetPlayerByID(id)
                    if bot and (bot:getZoneID() ~= homeZone or math.abs(bot:getXPos() - spot.x) + math.abs(bot:getZPos() - spot.z) > 20) then
                        TeleportBotCharacter(id, homeZone, spot.x + math.random(-4, 4), spot.y, spot.z + math.random(-4, 4), 0)
                    end
                end
            end
            player:printToPlayer(string.format('%d testers online.', on))
        elseif action == 'off' then
            local off = 0
            for _, id in ipairs(T.ids()) do
                if T.logOff(id) then
                    off = off + 1
                end
            end
            player:printToPlayer(string.format('Logged off %d testers (until !worldbot testers on).', off))
        elseif action == 'home' then
            -- Where they wait: this tester's (or any bot's / player's) spot. Everyone is brought there
            -- (the dead revived first, at their home points - run it again to bring those too).
            local revived = T.revive()
            if revived > 0 then
                player:printToPlayer(string.format('%d dead testers revived at their home points.', revived))
            end
            local id = tonumber(args2)
            local at = id and GetPlayerByID(id) or (args2 ~= '' and GetPlayerByName(args2)) or (not fromConsole(player) and player)
            if not at then
                player:printToPlayer('!worldbot testers home <charid|name> - where the testers wait')
                return
            end
            T.setHome(at:getZoneID(), at:getXPos(), at:getYPos(), at:getZPos())
            local moved = 0
            for _, tid in ipairs(T.ids()) do
                local bot = GetPlayerByID(tid)
                if bot and tid ~= at:getID() then
                    LeaveBotParty(tid)
                    local st = xi.worldbots.internal.getState(tid, GetSystemTime())
                    if st then
                        st.travel, st.walk, st.goal = nil, nil, nil
                    end
                    TeleportBotCharacter(tid, at:getZoneID(), at:getXPos() + math.random(-4, 4), at:getYPos(), at:getZPos() + math.random(-4, 4), at:getRotPos())
                    moved = moved + 1
                end
            end
            player:printToPlayer(string.format('Testers wait at %s (%.0f, %.0f, %.0f); %d brought there.', GetBotZoneName(at:getZoneID()),
                at:getXPos(), at:getYPos(), at:getZPos(), moved))
        elseif action == 'job' then
            local who, main, sj = (args2 or ''):match('^(%S+)%s+(%S+)%s*(%S*)$')
            local bot = botOf(who)
            if not bot then
                player:printToPlayer('!worldbot testers job <tester> <main> [sub] - e.g. job Testwar DRK SAM')
                return
            end
            local ok, why = T.setJobs(bot, bot:getID(), main, sj ~= '' and sj or nil)
            player:printToPlayer(ok and string.format('%s is now %s.', bot:getName(), xi.worldbots.describeJobs(bot:getID()) or '')
                or string.format('%s: %s', bot:getName(), why or 'failed'))
        elseif action == 'nm' and T.revive() < 0 then
            -- (never: revives the dead first)
        elseif action == 'nm' then
            -- !worldbot testers nm <key> [count]: a test NM fight for the testers
            -- (endgame.NMS keys: fafnir, behemoth, adamantoise, king_vinegarroon...),
            -- in the same balanced parties as the Dynamis test.
            -- (Weakness off first: revived at a home point after the last
            -- test, both Paladins started the next one sidelined - a weak
            -- tank doesn't take hate.)
            for _, id in ipairs(T.ids()) do
                local b = GetPlayerByID(id)
                if b and b:hasStatusEffect(xi.effect.WEAKNESS) then
                    b:delStatusEffect(xi.effect.WEAKNESS)
                end
                -- (full HP and MP: Testpld started a King Behemoth test on 26 MP)
                if b and not b:isDead() then
                    b:setHP(b:getMaxHP())
                    b:setMP(b:getMaxMP())
                end
                -- (and its ninja tools: Testpldb had used up its 99 Shihei -
                -- no Utsusemi - and testers don't go shopping)
                if b and T.giveTools then
                    T.giveTools(b, id)
                end
            end
            local key, count = (args2 or ''):match('^(%S+)%s*(%d*)$')
            if not key then
                player:printToPlayer('!worldbot testers nm <key> [count] - e.g. nm fafnir 18')
                return
            end
            count = math.min(24, tonumber(count) or 18)
            local order = {
                'pld', 'whm', 'brd', 'war', 'sam', 'thf',
                'pldb', 'whmb', 'brdb', 'drk', 'drg', 'blm',
                'nin', 'rdm', 'cor', 'mnk', 'rng', 'sch',
                'run', 'smn', 'blu', 'dnc', 'pup', 'bst',
            }
            local byName = {}
            for _, id in ipairs(T.ids()) do
                local b = GetPlayerByID(id)
                if b then
                    byName[string.lower(b:getName())] = id
                end
            end
            local ids = {}
            for _, suffix in ipairs(order) do
                local id = byName[string.lower(T.NAME_PREFIX .. suffix)]
                if id and #ids < count then
                    table.insert(ids, id)
                end
            end
            player:printToPlayer('endgame: ' .. xi.worldbots.endgame.test(T.shell(), key, ids, GetSystemTime()))
        elseif action == 'dynamis' and T.revive() < 0 then
            -- (never: revives the dead first)
        elseif action == 'dynamis' then
            -- !worldbot testers dynamis [area] [count]: a test Dynamis run for
            -- the testers (default Bastok, 18) - three balanced parties.
            local key, count = (args2 or ''):match('^(%a*)%s*(%d*)$')
            key = (key and key ~= '') and key or 'bastok'
            count = math.min(24, tonumber(count) or 18)
            local order = {
                'pld', 'whm', 'brd', 'war', 'sam', 'thf',  -- party 1 (leads the alliance)
                'pldb', 'whmb', 'brdb', 'drk', 'drg', 'blm',
                'nin', 'rdm', 'cor', 'mnk', 'rng', 'sch',
                'run', 'smn', 'blu', 'dnc', 'pup', 'bst',
            }
            local byName = {}
            for _, id in ipairs(T.ids()) do
                local b = GetPlayerByID(id)
                if b then
                    byName[string.lower(b:getName())] = id
                end
            end
            local ids = {}
            for _, suffix in ipairs(order) do
                local id = byName[string.lower(T.NAME_PREFIX .. suffix)]
                if id and #ids < count then
                    table.insert(ids, id)
                end
            end
            player:printToPlayer('endgame: ' .. xi.worldbots.endgame.testDynamis(T.shell(), key, ids, GetSystemTime()))
        elseif action == 'join' then
            -- !worldbot testers join <leader> <tester ...>: out of whatever party
            -- they're in, into the leader's (its party as it stands - in an
            -- alliance too).
            local ids = {}
            for v in (args2 or ''):gmatch('%d+') do
                table.insert(ids, tonumber(v))
            end
            local lead = ids[1] and GetPlayerByID(ids[1])
            if not lead or #ids < 2 then
                player:printToPlayer('!worldbot testers join <leader charid> <charid ...>')
                return
            end
            local others = {}
            for i = 2, #ids do
                if GetPlayerByID(ids[i]) then
                    if xi.worldbots.bcnm and xi.worldbots.bcnm.release then
                        xi.worldbots.bcnm.release(ids[i]) -- (off any battlefield run it was gathering for)
                    end
                    LeaveBotParty(ids[i])
                    table.insert(others, ids[i])
                end
            end
            local joined = FormBotParty(ids[1], others)
            if xi.worldbots.party.refreshFromEngine then
                xi.worldbots.party.refreshFromEngine(ids, GetSystemTime())
            end
            player:printToPlayer(string.format("%d joined %s's party (%d in it now).",tonumber(joined) or #others, lead:getName(), lead:getPartySize()))
        elseif action == 'loot' then
            -- !worldbot testers loot <boss key> [name,name,...] [extra item ids...]:
            -- a dry run of its loot council (nothing given): the claims, then the
            -- drops - its gear list, plus any extra (abjurations, a second copy) -
            -- handed out as the engine would. Default team: every tester.
            local words = {}
            for w in tostring(args2 or ''):gmatch('%S+') do
                table.insert(words, w)
            end
            local bossKey = table.remove(words, 1)
            local ids, extra = {}, {}
            for _, w in ipairs(words) do
                if tonumber(w) then
                    table.insert(extra, tonumber(w))
                else
                    for n in w:gmatch('[^,]+') do
                        for _, id in ipairs(T.ids()) do
                            local b = GetPlayerByID(id)
                            if b and b:getName():lower() == n:lower() then
                                table.insert(ids, id)
                            end
                        end
                    end
                end
            end
            if #ids == 0 then
                ids = T.ids()
            end
            for _, line in ipairs(xi.worldbots.endgame.simulateLoot(bossKey, ids, extra)) do
                player:printToPlayer(line)
            end
        elseif action == 'dropkit' then
            -- !worldbot testers dropkit <boss key>: (testing the loot council)
            -- the boss's drops taken off every tester - bags, wardrobes, worn -
            -- so its council has candidates; gear re-planned after.
            local def
            for _, d in ipairs(xi.worldbots.endgame.NMS) do
                if d.key == args2 then
                    def = d
                end
            end
            if not def then
                player:printToPlayer('!worldbot testers dropkit <boss key> - e.g. dropkit fafnir')
                return
            end
            local removed = 0
            for _, id in ipairs(T.ids()) do
                local bot = GetPlayerByID(id)
                if bot then
                    for _, name in ipairs(def.drops or {}) do
                        local itemId = xi.worldbots.endgame.itemIdOf(name)
                        if itemId then
                            for _, container in ipairs({ 0, 8, 10, 11, 12, 13, 14, 15, 16 }) do
                                while bot:hasItem(itemId, container) and bot:delItem(itemId, 1, container) do
                                    removed = removed + 1
                                end
                            end
                        end
                    end
                    if xi.worldbots.replanGear then
                        pcall(xi.worldbots.replanGear, id)
                    end
                end
            end
            player:printToPlayer(string.format('Took %d of %s drops off the testers.', removed, def.name))
        elseif action == 'resetnm' then
            -- !worldbot testers resetnm <key>: after a test - the NM (and its HQ
            -- form) despawned as if never popped, the testers' event and
            -- cooldowns cleared.
            local def
            for _, d in ipairs(xi.worldbots.endgame.NMS) do
                if d.key == args2 then
                    def = d
                end
            end
            if not def then
                player:printToPlayer('!worldbot testers resetnm <key> - e.g. resetnm fafnir')
                return
            end
            local ids = zones[xi.zone[def.zone]] and zones[xi.zone[def.zone]].mob or {}
            local gone = {}
            for _, key in ipairs({ def.mob, def.hq }) do
                local id = key and ids[key]
                id = type(id) == 'table' and id[1] or id
                local mob = id and GetMobByID(id)
                if mob and mob:isSpawned() then
                    DespawnMob(id)
                    table.insert(gone, mob:getName())
                end
            end
            local eg = xi.worldbots.endgame
            if eg.active[T.shell()] then
                eg.cancel(T.shell(), GetSystemTime(), 600, eg.PLANS.NM)
            end
            eg.cooldown[T.shell()] = {}
            player:printToPlayer(string.format('%s reset: %s; the testers\' event and cooldowns cleared.', def.name,
                #gone > 0 and ('despawned ' .. table.concat(gone, ', ')) or 'nothing was up'))
        elseif action == 'regroup' then
            -- !worldbot testers regroup [count]: everyone out of their party,
            -- then (a few seconds on, once that's settled) the balanced parties
            -- of six, joined as one alliance.
            local count = math.min(24, tonumber(args2) or 18)
            local order = {
                'pld', 'whm', 'brd', 'war', 'sam', 'thf',
                'pldb', 'whmb', 'brdb', 'drk', 'drg', 'blm',
                'nin', 'rdm', 'cor', 'mnk', 'rng', 'sch',
                'run', 'smn', 'blu', 'dnc', 'pup', 'bst',
            }
            local byName = {}
            for _, id in ipairs(T.ids()) do
                local b = GetPlayerByID(id)
                if b then
                    byName[string.lower(b:getName())] = id
                end
            end
            local ids = {}
            for _, suffix in ipairs(order) do
                local id = byName[string.lower(T.NAME_PREFIX .. suffix)]
                if id and #ids < count then
                    table.insert(ids, id)
                end
            end
            if #ids < 2 then
                player:printToPlayer('Not enough testers online.')
                return
            end
            for _, id in ipairs(ids) do
                if xi.worldbots.bcnm and xi.worldbots.bcnm.release then
                    xi.worldbots.bcnm.release(id)
                end
                LeaveBotParty(id)
            end
            local first = GetPlayerByID(ids[1])
            first:timer(3000, function()
                for _, id in ipairs(ids) do
                    LeaveBotParty(id) -- (in case it hadn't gone yet)
                end
                -- Balanced: a tank, a healer and a refresher (BRD or RDM) each.
                xi.worldbots.endgame.formAlliance(ids)
                if xi.worldbots.party.refreshFromEngine then
                    xi.worldbots.party.refreshFromEngine(ids, GetSystemTime())
                end
            end)
            player:printToPlayer(string.format('Regrouping %d testers: parties of six, one alliance, in 3 seconds.', #ids))
        elseif action == 'addparty' then
            -- !worldbot testers addparty <alliance leader> <party leader> <charid ...>:
            -- a new party of these, joined to the alliance led by the first.
            local ids = {}
            for v in (args2 or ''):gmatch('%d+') do
                table.insert(ids, tonumber(v))
            end
            if #ids < 3 or not GetPlayerByID(ids[1]) or not GetPlayerByID(ids[2]) then
                player:printToPlayer('!worldbot testers addparty <alliance leader> <party leader> <charid ...>')
                return
            end
            local members = {}
            for i = 2, #ids do
                if xi.worldbots.bcnm and xi.worldbots.bcnm.release then
                    xi.worldbots.bcnm.release(ids[i])
                end
                LeaveBotParty(ids[i])
                if i > 2 then
                    table.insert(members, ids[i])
                end
            end
            local joined = FormBotParty(ids[2], members)
            local allied = FormBotAlliance and FormBotAlliance(ids[1], { ids[2] }) or 0
            if xi.worldbots.party.refreshFromEngine then
                local all = {}
                for i = 2, #ids do
                    table.insert(all, ids[i])
                end
                xi.worldbots.party.refreshFromEngine(all, GetSystemTime())
            end
            player:printToPlayer(string.format('Party of %d formed under %s; joined the alliance: %s.', (tonumber(joined) or 0) + 1,
                GetPlayerByID(ids[2]):getName(), tostring(allied)))
        elseif action == 'targets' then
            -- !worldbot testers targets: who each online tester is fighting, by party.
            local byMob = {}
            for _, id in ipairs(T.ids()) do
                local b = GetPlayerByID(id)
                if b and b:isEngaged() and b:getTarget() then
                    local t   = b:getTarget()
                    local key = string.format('%s (%d)', t:getName(), t:getID())
                    local p   = GetBotParty(id)
                    local lead = '?'
                    for _, m in ipairs(p or {}) do
                        if m.isLeader then
                            lead = GetPlayerByID(m.charId) and GetPlayerByID(m.charId):getName() or tostring(m.charId)
                        end
                    end
                    byMob[key] = byMob[key] or {}
                    table.insert(byMob[key], string.format('%s[%s]', b:getName(), lead))
                end
            end
            local any = false
            for mob, who in pairs(byMob) do
                any = true
                local m   = GetMobByID(tonumber(mob:match('%((%d+)%)')) or 0)
                local tgt = m and m:getTarget()
                local facing = ''
                if tgt then
                    local a = utils.getAngleDifference(utils.rotationToAngle(m:getRotPos()),
                        utils.getWorldAngle({ x = m:getXPos(), y = m:getYPos(), z = m:getZPos() },
                                            { x = tgt:getXPos(), y = tgt:getYPos(), z = tgt:getZPos() }))
                    facing = string.format(' -> on %s, %.0f deg off its facing, %.1f yalms', tgt:getName(), math.deg(a), m:checkDistance(tgt))
                end
                player:printToPlayer(string.format('%s%s: %s', mob, facing, table.concat(who, ', ')))
            end
            if not any then
                player:printToPlayer('No tester is fighting right now.')
            end
            -- Where each one stands round an endgame boss: degrees off its
            -- facing and yalms (0 = its face, 180 = its back).
            local tev = xi.worldbots.endgame.active[T.shell()]
            local boss = tev and tev.mobId and GetMobByID(tev.mobId)
            if boss and boss:isSpawned() and boss:isAlive() then
                local parts = {}
                local bpos = { x = boss:getXPos(), y = boss:getYPos(), z = boss:getZPos() }
                for _, id in ipairs(T.ids()) do
                    local b = GetPlayerByID(id)
                    if b and not b:isDead() and b:getZoneID() == boss:getZoneID() and b:checkDistance(boss) < 40 then
                        local a = utils.getAngleDifference(utils.rotationToAngle(boss:getRotPos()),
                            utils.getWorldAngle(bpos, { x = b:getXPos(), y = b:getYPos(), z = b:getZPos() }))
                        table.insert(parts, string.format('%s %.0f/%.0f', b:getName():sub(5), math.deg(a), b:checkDistance(boss)))
                    end
                end
                player:printToPlayer('Around it (deg off facing / yalms): ' .. table.concat(parts, ', '))
            end
            local ev = xi.worldbots.endgame.active[T.shell()]
            if ev and ev.kind == xi.worldbots.endgame.EVENTS.DYNAMIS then
                local t = xi.worldbots.endgame.dynaObjective(ev, GetSystemTime())
                local mob = t and GetMobByID(t.mobId)
                player:printToPlayer(string.format('Dynamis plan (%s, strength %.1f): %s phase; objective %s; %d extra minutes; %d min left',
                    ev.dynaTier or '?', ev.dynaPower or 0, ev.dynaPhase or 'statues', mob and string.format('%s (%d) at (%.0f, %.0f), %s statues standing', mob:getName(), t.mobId, t.x, t.z,
                    tostring(t.left or '-')) or 'none (hunting)', math.floor((ev.extraSec or 0) / 60),
                    math.floor(((ev.startedAt or 0) + 3600 + (ev.extraSec or 0) - GetSystemTime()) / 60)))
            end
        elseif action == 'relevel' then
            -- Every job back to 75 (keeping the jobs it's on).
            local list = args2 == 'all' and T.ids() or (botOf(args2) and { botOf(args2):getID() } or {})
            for _, id in ipairs(list) do
                local bot = GetPlayerByID(id)
                if bot and not bot:isEngaged() then
                    T.levelAll(bot, id, true)
                    player:printToPlayer(string.format('%s: every job at 75 - %s', bot:getName(), xi.worldbots.describeJobs(id) or ''))
                end
            end
        elseif action == 'prep' then
            local list = {}
            if args2 == 'all' then
                list = T.ids()
            elseif botOf(args2) then
                list = { botOf(args2):getID() }
            end
            local done = 0
            for _, id in ipairs(list) do
                local bot = GetPlayerByID(id)
                if bot then
                    local spells, given = T.prepare(bot, id)
                    player:printToPlayer(string.format('%s: %d spells learned, %d gear pieces given.', bot:getName(), spells, given))
                    done = done + 1
                end
            end
            if done == 0 then
                player:printToPlayer('!worldbot testers prep <tester|all> - skills, spells and a gear kit for the job it is on')
            end
        else
            local online = 0
            for _, id in ipairs(T.ids()) do
                local bot = GetPlayerByID(id)
                if bot then
                    online = online + 1
                    player:printToPlayer(string.format('%d %s: %s, %s', id, bot:getName(), xi.worldbots.describeJobs(id) or '?', GetBotZoneName(bot:getZoneID())))
                else
                    local app = GetBotAppearance(id)
                    player:printToPlayer(string.format('%d %s: offline', id, app and app.name or '?'))
                end
            end
            player:printToPlayer(string.format('%d testers, %d online, linkshell %d. Commands: create, on, off, home <bot>, job <bot> <main> [sub], prep <bot|all>, list',
                #T.ids(), online, T.shell()))
        end
    elseif sub == 'linkshell' then
        local action, args2 = (rest or ''):match('^(%S+)%s*(.*)$')
        local ls = xi.worldbots.linkshell
        if action == 'form' then
            -- !worldbot linkshell form [endgame] <id> <id> ...
            local kind = (args2 or ''):match('^endgame%s') and ls.ENDGAME or ls.SOCIAL
            local ids = {}
            for token in (args2 or ''):gmatch('%S+') do
                local id = tonumber(token)
                local free = id and (kind == ls.ENDGAME and ls.endgameOf(id) == 0 or kind ~= ls.ENDGAME and ls.of(id) == 0)
                if id and IsBotCharacter(id) and GetPlayerByID(id) and free then
                    table.insert(ids, id)
                end
            end

            if #ids < 2 then
                player:printToPlayer(string.format('Need 2+ online bots that are not in a%s linkshell yet.', kind == ls.ENDGAME and 'n endgame' or ' social'))
                return
            end

            local id = ls.found(ids, GetSystemTime(), kind)
            local info = ls.info(id)
            player:printToPlayer(string.format('Founded %s (bot linkshell %d), led by %d, %d members.', info and info.name or ('#' .. id), id,
                info and info.leader or 0, info and #info.members or #ids))
        elseif action == 'player' then
            -- !worldbot linkshell player <social|endgame> <accid> <leader> <other> <Name> (shop.py)
            local kindArg, accid, leader, other, text = (args2 or ''):match('^(%a+)%s+(%d+)%s+(%d+)%s+(%d+)%s+(%a+)$')
            if not kindArg then
                player:printToPlayer('player-ls: error usage: linkshell player <social|endgame> <accid> <leader> <other> <Name>')
                return
            end
            local id, why = ls.playerFound(kindArg == 'endgame' and ls.ENDGAME or ls.SOCIAL, tonumber(accid), tonumber(leader), tonumber(other), text, GetSystemTime())
            player:printToPlayer(id and string.format('player-ls: ok %d', id) or ('player-ls: error ' .. tostring(why)))
        elseif action == 'add' or action == 'remove' then
            -- !worldbot linkshell add|remove <lsId> <charid> (friends.py / shop.py)
            local lsId, charId = (args2 or ''):match('^(%d+)%s+(%d+)$')
            if not lsId then
                player:printToPlayer('player-ls: error usage: linkshell ' .. action .. ' <lsId> <charid>')
                return
            end
            local ok, why
            if action == 'add' then
                ok, why = ls.playerAdd(tonumber(lsId), tonumber(charId), GetSystemTime())
            else
                ok = ls.playerRemove(tonumber(lsId), tonumber(charId))
                why = 'not a member'
            end
            player:printToPlayer(ok and string.format('player-ls: ok %s', lsId) or ('player-ls: error ' .. tostring(why)))
        elseif action == 'officer' then
            -- !worldbot linkshell officer <lsId> <charid> <0|1> (player_ls.py)
            local lsId, charId, on = (args2 or ''):match('^(%d+)%s+(%d+)%s+([01])$')
            if not lsId then
                player:printToPlayer('player-ls: error usage: linkshell officer <lsId> <charid> <0|1>')
                return
            end
            local ok, why = ls.playerOfficer(tonumber(lsId), tonumber(charId), on == '1')
            player:printToPlayer(ok and string.format('player-ls: ok %s', lsId) or ('player-ls: error ' .. tostring(why)))
        elseif action == 'decide' then
            -- !worldbot linkshell decide <lsId> <charid> <accept|reject> (player_ls.py)
            local lsId, charId, what = (args2 or ''):match('^(%d+)%s+(%d+)%s+(%a+)$')
            if not lsId or (what ~= 'accept' and what ~= 'reject') then
                player:printToPlayer('player-ls: error usage: linkshell decide <lsId> <charid> <accept|reject>')
                return
            end
            local ok, why = ls.playerDecide(tonumber(lsId), tonumber(charId), what == 'accept', GetSystemTime())
            player:printToPlayer(ok and string.format('player-ls: ok %s', lsId) or ('player-ls: error ' .. tostring(why)))
        elseif action == 'disband' then
            local lsId = tonumber((args2 or ''):match('^(%d+)$') or '')
            player:printToPlayer(lsId and ls.playerDisband(lsId) and string.format('player-ls: ok %d', lsId) or 'player-ls: error not a player linkshell')
        elseif action == 'bank' then
            -- !worldbot linkshell bank <id>: its bank's gil and items.
            local id = tonumber(args2 or '')
            if id and xi.worldbots.lsbank and ls.info(id) then
                player:printToPlayer(xi.worldbots.lsbank.describe(id))
            else
                player:printToPlayer('Usage: !worldbot linkshell bank <linkshell id>')
            end
        elseif action == 'list' then
            local any = false
            for id = 1, math.max(0, GetServerVariable('WB_LS_NEXT') - 1) do
                local info = ls.info(id)
                if info then
                    any = true
                    player:printToPlayer(string.format('%d %s (%s): leader %d, real id %d, members %s', id, info.name, info.kind, info.leader,
                        GetServerVariable('WB_LS_' .. id .. '_ENG'), table.concat(info.members, ' ')))
                end
            end

            if not any then
                player:printToPlayer('No bot linkshells.')
            end
        else
            usage(player)
        end
    elseif sub == 'party' then
        local action, args2 = (rest or ''):match('^(%S+)%s*(.*)$')
        local now = GetSystemTime()

        if action == 'form' then
            local ids = {}
            for token in (args2 or ''):gmatch('%S+') do
                local id = tonumber(token)
                if id and IsBotCharacter(id) then
                    table.insert(ids, id)
                end
            end

            local record = #ids >= 2 and xi.worldbots.party.forceForm(ids, now) or nil
            player:printToPlayer(record and xi.worldbots.party.describe(ids[1], now) or 'Could not form a party (need 2+ spawned bots not already in a party).')
        elseif action == 'disband' and (args2 or ''):match('^all') then
            local zoneId = tonumber((args2 or ''):match('^all%s+(%d+)'))
            local n = xi.worldbots.party.disbandAll(now, zoneId)
            player:printToPlayer(string.format('Broke up %d bot part%s%s.', n, n == 1 and 'y' or 'ies', zoneId and (' in zone ' .. zoneId) or ''))
        elseif action == 'disband' then
            local charId = tonumber(args2)
            local bot    = charId and GetPlayerByID(charId)
            local record = bot and xi.worldbots.party.get(bot, charId, now)
            if record then
                xi.worldbots.party.disband(record, now)
                player:printToPlayer('Party disbanded.')
            else
                player:printToPlayer('That bot is not in a party.')
            end
        else
            local charId = tonumber(action)
            if not charId then
                usage(player)
                return
            end

            player:printToPlayer(xi.worldbots.party.describe(charId, now) or 'That bot is not spawned.')
        end
    elseif sub == 'bcnm' then
        -- Battlefield runs (worldbots_bcnm.lua).
        local bcnm         = xi.worldbots.bcnm
        local action, args2 = rest:match('^(%S*)%s*(.*)$')
        local now          = GetSystemTime()
        if bcnm == nil then
            player:printToPlayer('Battlefield runs are not loaded.')
        elseif action == 'list' then
            local list = {}
            for _, entry in pairs(bcnm.catalogue()) do
                table.insert(list, entry)
            end

            table.sort(list, function(a, b)
                return a.seals < b.seals or (a.seals == b.seals and a.id < b.id)
            end)

            for _, entry in ipairs(list) do
                player:printToPlayer(string.format('%d %s - %s, cap %d, %d players, %d seals',
                    entry.id, bcnm.idName(entry.id), GetBotZoneName(entry.zoneId), entry.levelCap, entry.size, entry.seals))
            end
        elseif action == 'enm' then
            -- !worldbot bcnm enm <charid>: each ENM - open to it, ready, and the way there
            local id  = tonumber(args2) or 0
            local bot = GetPlayerByID(id)
            if bot == nil then
                player:printToPlayer('Not online.')
                return
            end
            local now = GetSystemTime()
            for _, e in pairs(bcnm.catalogue()) do
                if e.enm then
                    local route = { walk = 0 }
                    if bot:getZoneID() ~= e.zoneId then
                        route = GetBotRouteNextLine(bot:getZoneID(), e.zoneId, id)
                    end
                    local n = 0
                    for _ in pairs(e.drops or {}) do n = n + 1 end
                    player:printToPlayer(string.format('%s (cap %d): ready %s, key %s, route %s, %d drops, success %.2f',
                        bcnm.idName(e.id), e.levelCap, tostring(bcnm.enmReady(bot, e, now)), tostring(bot:hasKeyItem(e.keyItem)),
                        route and tostring(route.walk) or 'none', n, bcnm.successChance(e.id)))
                end
            end
            bcnm._dbgEnm = true
            local best = bcnm.bestFight(bot, id, now)
            bcnm._dbgEnm = nil
            player:printToPlayer(best and string.format('best fight: %s, score %.1f', bcnm.idName(best.entry.id), best.score) or 'best fight: none')
        elseif action == 'probe' then
            for _, line in ipairs(bcnm.probe(tonumber(args2) or 0)) do
                player:printToPlayer(line)
            end
        elseif action == '' or action == 'status' then
            local lines = bcnm.describe()
            player:printToPlayer(#lines == 0 and 'No bot battlefield runs.' or table.concat(lines, '\n'))
        elseif action == 'autorun' then
            -- !worldbot bcnm autorun on|off: bots organising battlefield runs themselves.
            if args2 == 'on' or args2 == 'off' then
                SetServerVariable('[WB]BcnmAutoOff', args2 == 'off' and 1 or 0)
            end

            player:printToPlayer('Bots organising battlefield runs themselves: ' .. (bcnm.autoEnabled() and 'on' or 'off') .. '.')
        elseif action == 'watch' then
            -- !worldbot bcnm watch on|off: battlefield start/end messages for this GM.
            if player:getID() == 0 or IsBotCharacter(player:getID()) then
                player:printToPlayer('In game only.')
                return
            end

            local off = (args2 or '') == 'off'
            player:setCharVar('[WB]BcnmWatchOff', off and 1 or 0)
            player:printToPlayer(off and 'Battlefield messages off.' or 'Battlefield messages on: you hear when bot teams start and finish.')
        elseif action == 'auto' then
            -- !worldbot bcnm auto <battlefield> [size] [min level]: a team from the bots online.
            local key, sizeArg, levelArg = (args2 or ''):match('^(%S*)%s*(%S*)%s*(%S*)$')
            local entry = bcnm.find(key)
            if entry == nil then
                player:printToPlayer('Usage: !worldbot bcnm auto <battlefield id or name> [size] [min level]')
                return
            end

            local team, changes = bcnm.pickTeam(entry, tonumber(sizeArg), tonumber(levelArg))
            if #team == 0 then
                player:printToPlayer('No bots free for ' .. bcnm.idName(entry.id) .. '.')
                return
            end

            local run, err = bcnm.start(entry, team, now, true, { jobChanges = changes })
            player:printToPlayer(run and string.format('%s is taking %d to %s (%s).', run.leaderName, #team, bcnm.idName(entry.id), table.concat(team, ' ')) or ('Could not start: ' .. tostring(err)))
        elseif action == 'stop' then
            local run = bcnm.runOf(tonumber(args2) or 0)
            if run then
                bcnm.endRun(run, 'abandoned', 'a GM called it off')
                player:printToPlayer('Run called off.')
            else
                player:printToPlayer('That bot is not on a battlefield run.')
            end
        else
            local entry = bcnm.find(action)
            local ids   = {}
            for id in (args2 or ''):gmatch('%d+') do
                table.insert(ids, tonumber(id))
            end

            if entry == nil or #ids == 0 then
                player:printToPlayer('Usage: !worldbot bcnm list | status | stop <leader> | <battlefield id or name> <leader id> [member ids...]')
                return
            end

            local run, err = bcnm.start(entry, ids, now, true)
            player:printToPlayer(run and string.format('%s is taking %d to %s.', run.leaderName, #ids, bcnm.idName(entry.id)) or ('Could not start: ' .. tostring(err)))
        end
    elseif sub == 'log' then
        local idToken, countToken = (rest or ''):match('^(%S+)%s*(%S*)$')
        local charId = tonumber(idToken)
        if not charId then
            usage(player)
            return
        end

        local lines = GetBotLog(charId, tonumber(countToken) or 10)
        if #lines == 0 then
            player:printToPlayer('No activity logged for that bot (check map.WORLDBOTS_LOG_LEVEL).')
        else
            -- Oldest first, so it reads top to bottom.
            for i = #lines, 1, -1 do
                player:printToPlayer(string.format('  [%s] %s', os.date('%m-%d %H:%M', lines[i].ts), lines[i].message))
            end
        end
    elseif sub == 'islandgrid' then
        -- !worldbot islandgrid <zone> x0 z0 x1 z1 step y: the navmesh island
        -- under each grid point at height y (row by row, 0 = none) - mapping
        -- a zone's walkable pieces. Keep it to a couple of thousand points.
        local n = {}
        for v in (rest or ''):gmatch('%S+') do
            n[#n + 1] = tonumber(v)
        end
        if #n < 7 then
            player:printToPlayer('!worldbot islandgrid <zone> x0 z0 x1 z1 step y')
            return
        end
        local rows = {}
        for z = n[3], n[5], n[6] do
            local row = {}
            for x = n[2], n[4], n[6] do
                local r = GetBotNavRoute(n[1], x, n[7], z, x, n[7], z)
                table.insert(row, tostring(r.fromIsland or 0))
            end
            table.insert(rows, table.concat(row, ','))
        end
        player:printToPlayer(table.concat(rows, ';'))
    elseif sub == 'islands' then
        -- !worldbot islands <zone> [x y z ...]: navmesh island of each point,
        -- and of each zone line (diagnostics for links between islands).
        local n = {}
        for v in (rest or ''):gmatch('%S+') do
            n[#n + 1] = tonumber(v)
        end
        local zoneId = n[1]
        if not zoneId then
            player:printToPlayer('!worldbot islands <zone> [x y z ...]')
            return
        end
        local out = {}
        for i = 2, #n - 2, 3 do
            local r = GetBotNavRoute(zoneId, n[i], n[i + 1], n[i + 2], n[i], n[i + 1], n[i + 2])
            table.insert(out, tostring(r.fromIsland or 0))
        end
        player:printToPlayer('points: ' .. table.concat(out, ' '))
        local lines = {}
        for _, l in ipairs(GetBotZoneLines(zoneId) or {}) do
            local r = GetBotNavRoute(zoneId, l.x, l.y, l.z, l.x, l.y, l.z)
            table.insert(lines, string.format('%d->%d@(%.0f,%.0f,%.0f)i%d', l.id, l.zoneId, l.x, l.y, l.z, r.fromIsland or 0))
        end
        player:printToPlayer('lines: ' .. table.concat(lines, ' '))
    elseif sub == 'nmroute' then
        -- !worldbot nmroute <charid>: each endgame NM's spot and the way that
        -- bot would go there.
        local bot = GetPlayerByID(tonumber(rest or '') or 0)
        if not bot then
            player:printToPlayer('!worldbot nmroute <charid>')
            return
        end
        for _, def in ipairs(xi.worldbots.endgame.NMS) do
            local zoneId = xi.zone[def.zone]
            local ids    = zoneId and zones[zoneId]
            local mobId  = ids and ids.mob and ids.mob[def.mob]
            if type(mobId) == 'table' then
                mobId = mobId[1]
            end
            local t = mobId and GetBotNMTarget(bot:getID(), mobId)
            if not t then
                player:printToPlayer(string.format('%s: no target (mob %s)', def.name, tostring(mobId)))
            else
                local r = GetBotRouteToSpot(bot:getZoneID(), zoneId, t.x, t.y, t.z, bot:getID())
                local nav = GetBotNavRoute(zoneId, t.x, t.y, t.z, t.x, t.y, t.z)
                player:printToPlayer(string.format('%s (lv%d-%d, con %d, up %s, respawn %ds): zone %d (%.0f,%.0f,%.0f) island %d - %s', def.name,
                    t.minLevel or 0, t.maxLevel or 0, t.con or -1, tostring(t.spawned), t.respawnSec or -1, zoneId, t.x, t.y, t.z,
                    nav.fromIsland or 0, r == nil and (xi.worldbots.endgame._Z.spotCutOff(bot:getID(), zoneId, t) and 'NO WAY, cut off: not called' or 'NO WAY') or r.here and 'here' or string.format('via line %d -> %d, %d hops', r.id, r.zoneId, r.hops or 0)))
            end
        end
    elseif sub == 'gather' then
        -- !worldbot gather <leader> <charid ...>: (testing) teleport them to the
        -- leader, put them in its party, and make where it stands the party's
        -- camp (so nobody follows the party off somewhere else).
        local ids = {}
        for v in (rest or ''):gmatch('%d+') do
            table.insert(ids, tonumber(v))
        end
        local lead = ids[1] and GetPlayerByID(ids[1])
        if not lead or #ids < 2 then
            player:printToPlayer('!worldbot gather <leader> <charid ...>')
            return
        end
        local now, others = GetSystemTime(), {}
        for i = 2, #ids do
            local b = GetPlayerByID(ids[i])
            if b then
                local st = xi.worldbots.internal.getState(ids[i], now)
                if st then
                    st.travel, st.walk = nil, nil
                end
                LeaveBotParty(ids[i]) -- (any party it's in, even a stale one of one)
                if b:getZoneID() ~= lead:getZoneID() or b:checkDistance(lead) > 15 then
                    TeleportBotCharacter(ids[i], lead:getZoneID(), lead:getXPos() + math.random(-3, 3), lead:getYPos(), lead:getZPos() + math.random(-3, 3), lead:getRotPos())
                end
                table.insert(others, ids[i])
            end
        end
        FormBotParty(ids[1], others)
        xi.worldbots.party.refreshFromEngine(ids, now)
        local spot = { x = lead:getXPos(), y = lead:getYPos(), z = lead:getZPos() }
        xi.worldbots.party.setDestination(lead, ids[1], lead:getZoneID(), now)
        xi.worldbots.party.setCampSpot(lead, ids[1], spot, now)
        local rec = xi.worldbots.party.get(lead, ids[1], now)
        if rec then
            rec.noSync = true -- (an endgame group: everyone at their own level)
        end
        player:printToPlayer(string.format('Gathering %d at %s; camp set to zone %d (%.0f,%.0f,%.0f).', #others, lead:getName(), lead:getZoneID(), spot.x, spot.y, spot.z))
    elseif sub == 'bring' then
        -- !worldbot bring <charid> <to charid>: (testing) teleport a bot to
        -- another, and have it wait there (a stay goal on that spot).
        local a, b = (rest or ''):match('^(%d+)%s+(%d+)$')
        local bot, to = a and GetPlayerByID(tonumber(a)), b and GetPlayerByID(tonumber(b))
        if not bot or not to then
            player:printToPlayer('!worldbot bring <charid> <to charid>')
            return
        end
        local now   = GetSystemTime()
        local state = xi.worldbots.internal.getState(bot:getID(), now)
        if state then
            state.travel, state.walk = nil, nil
            xi.worldbots.internal.setGoal(bot:getID(), state, 'stay', to:getZoneID())
            state.goal.spot      = { x = to:getXPos(), y = to:getYPos(), z = to:getZPos() }
            state.goal.reachSpot = state.goal.spot
            state.goal.untilTime = now + 3600
        end
        TeleportBotCharacter(bot:getID(), to:getZoneID(), to:getXPos() + math.random(-3, 3), to:getYPos(), to:getZPos() + math.random(-3, 3), to:getRotPos())
        player:printToPlayer(string.format('%s is being brought to %s.', bot:getName(), to:getName()))
    elseif sub == 'logout' then
        -- !worldbot logout <name>: logs a (real) character out from the
        -- server - e.g. the spectator, when its client needs starting again
        -- and only the elevated watchdog can close it (it does, once the
        -- session's gone).
        local target = rest ~= '' and GetPlayerByName(rest)
        if not target then
            player:printToPlayer('!worldbot logout <character name> (online)')
            return
        end
        target:leaveGame()
        player:printToPlayer(string.format('%s logged out.', target:getName()))
    elseif sub == 'jobwhy' then
        -- !worldbot jobwhy <charid>: why it is (or isn't) changing jobs - the
        -- retry timer, the party hold, the campaign's override, and the plan.
        local idText, replan = rest:match('^(%d+)%s*(%a*)$')
        local id = tonumber(idText)
        local b  = id and GetPlayerByID(id)
        local st = b and xi.worldbots.internal.getState(id, GetSystemTime())
        if st == nil then
            player:printToPlayer('!worldbot jobwhy <charid> [replan] (online bot)')
            return
        end
        if replan == 'replan' then
            st.goal, st.nextGoalCheckAt, st.travel, st.warpChecked = nil, nil, nil, nil -- (pick a goal now: the job check comes first; a warp judged afresh)
        end
        local now  = GetSystemTime()
        local ov   = xi.worldbots.campaign.jobOverride(b)
        local plan = xi.worldbots.jobs.plan(b, id, st)
        local info = GetBotJobInfo(id)
        player:printToPlayer(string.format('%s: on %d/%d; retry in %ds; party holds=%s; override=%s; plan=%s; goal=%s',
            b:getName(), info and info.mainJob or -1, info and info.subJob or -1, math.max(0, (st.jobsRetryAt or 0) - now),
            tostring(xi.worldbots.party.holdsTogether(b, id, now)), ov and (ov.main .. '/' .. ov.sub) or 'none',
            plan and (plan.main .. '/' .. plan.sub) or 'none (already right)', st.goal and st.goal.kind or 'none'))
        -- Warps: what's holding them back, and what a search finds from here.
        local goalZone = st.goal and st.goal.zoneId
        local taken = {}
        for z in pairs(st.goal and st.goal.warpsTaken or {}) do
            taken[#taken + 1] = tostring(z)
        end
        local found = 'n/a'
        if goalZone and goalZone ~= b:getZoneID() then
            local saveChecked, saveRetry = st.warpChecked, st.warpRetryAt
            st.warpDebug = true
            local ok, w = pcall(xi.worldbots.warp.find, b, st, now, b:getZoneID(), goalZone, {}, function() return 99 end)
            local dbg = type(st.warpDebug) == 'table' and st.warpDebug or {}
            st.warpDebug = nil
            st.warpChecked, st.warpRetryAt = saveChecked, saveRetry
            player:printToPlayer(string.format('  search: walk without a warp %s (to a spot: %s); item: %s', tostring(dbg.walk), tostring(dbg.reach), tostring(dbg.item)))
            found = not ok and ('error: ' .. tostring(w)) or (w and string.format('%s to zone %d%s', w.kind, w.dest and w.dest[5] or -1,
                w.viaOutpost and ' (then an outpost)' or '') or 'nothing')
        end
        player:printToPlayer(string.format('  warps: checked here=%s retry in %ds engaged=%s recheckZone=%s taken=[%s] search now: %s',
            tostring(st.warpChecked), math.max(0, (st.warpRetryAt or 0) - now), tostring(b:isEngaged()),
            tostring(st.warpRecheckZone), table.concat(taken, ','), found))
    elseif sub == 'mobstatus' then
        -- !worldbot mobstatus <charid> <mobid>: what that bot sees of a mob.
        local a, b = (rest or ''):match('^(%d+)%s+(%S+)$')
        if a and not tonumber(b) then
            -- an endgame NM key (serket, king_arthro...)
            for _, def in ipairs(xi.worldbots.endgame.NMS) do
                if def.key == b then
                    local id = zones[xi.zone[def.zone]].mob[def.mob]
                    b = tostring(type(id) == 'table' and id[1] or id)
                    player:printToPlayer(def.name .. ' is mob ' .. b)
                end
            end
        end
        if not a or not tonumber(b) then
            player:printToPlayer('!worldbot mobstatus <charid> <mobid>')
            return
        end
        local st = GetBotMobStatus(tonumber(a), tonumber(b))
        local mob = GetMobByID(tonumber(b))
        local parts = {}
        for k, v in pairs(st or {}) do
            table.insert(parts, k .. '=' .. tostring(v))
        end
        table.sort(parts)
        player:printToPlayer(table.concat(parts, ' '))
        if mob then
            player:printToPlayer(string.format('mob: spawned=%s hp=%d pos=(%.0f,%.0f,%.0f) respawn=%s', tostring(mob:isSpawned()), mob:getHP(),
                mob:getXPos(), mob:getYPos(), mob:getZPos(), tostring(mob:getRespawnTime())))
        end
    elseif sub == 'spotroute' then
        -- !worldbot spotroute <charid> <zone> x y z: the next line that bot
        -- would take toward that spot (GetBotRouteToSpot).
        local n = {}
        for v in (rest or ''):gmatch('%S+') do
            n[#n + 1] = tonumber(v)
        end
        local bot = n[1] and GetPlayerByID(n[1])
        if not bot or not n[5] then
            player:printToPlayer('!worldbot spotroute <charid> <zone> x y z')
            return
        end
        local r = GetBotRouteToSpot(bot:getZoneID(), n[2], n[3], n[4], n[5], n[1])
        if r == nil then
            player:printToPlayer('no way there')
        elseif r.here then
            player:printToPlayer('already on that side')
        else
            player:printToPlayer(string.format('next: line %d -> zone %d at (%.0f,%.0f,%.0f), %d hops, walk %.0f',
                r.id, r.zoneId, r.x, r.y, r.z, r.hops or 0, r.walk or 0))
        end
    elseif sub == 'walkto' then
        -- !worldbot walkto <charid> <zone> x y z [fx fy fz]: the bot walks to that
        -- spot (the endgame's stay goal); with fx fy fz it is dropped there first.
        local n = {}
        for v in (rest or ''):gmatch('%S+') do
            n[#n + 1] = tonumber(v)
        end
        local bot = n[1] and GetPlayerByID(n[1])
        if bot and not n[2] then
            player:printToPlayer(string.format('%s: zone %d (%.1f, %.1f, %.1f)%s', bot:getName(), bot:getZoneID(),
                bot:getXPos(), bot:getYPos(), bot:getZPos(), bot:isDead() and ' DEAD' or ''))
            local pet = bot:getPet()
            if pet then
                player:printToPlayer(string.format('  pet %s (%.1f, %.1f, %.1f) %d%% HP', pet:getName(), pet:getXPos(), pet:getYPos(), pet:getZPos(), pet:getHPP()))
            end
            local t = bot:getTarget()
            if t then
                player:printToPlayer(string.format('  target %s (%.1f, %.1f, %.1f) %d%% HP', t:getName(), t:getXPos(), t:getYPos(), t:getZPos(), t:getHPP()))
            end
            local fx = {}
            for _, e in ipairs(bot:getStatusEffects() or {}) do
                table.insert(fx, tostring(e:getEffectType()))
            end
            player:printToPlayer('  effects: ' .. table.concat(fx, ' '))
            player:printToPlayer(string.format('  job %d/%d lv %d, main hand %d, off hand %d, dual wield %s', bot:getMainJob(), bot:getSubJob(), bot:getMainLvl(),
                bot:getEquipID(xi.slot.MAIN), bot:getEquipID(xi.slot.SUB), tostring(bot:hasTrait(xi.trait.DUAL_WIELD))))
            -- (what its AI holds: the plain values, and each plan's)
            local st, out = xi.worldbots.internal.getState and xi.worldbots.internal.getState(n[1]) or {}, {}
            for k, v in pairs(st) do
                if type(v) ~= 'table' and type(v) ~= 'function' then
                    table.insert(out, k .. '=' .. tostring(v))
                end
            end
            for _, k in ipairs({ 'goal', 'walk', 'travel', 'chat' }) do
                for k2, v in pairs(type(st[k]) == 'table' and st[k] or {}) do
                    table.insert(out, k .. '.' .. k2 .. '=' .. (type(v) == 'table' and '{..}' or tostring(v)))
                end
            end
            table.sort(out)
            player:printToPlayer(string.format('  now %d: %s', GetSystemTime(), table.concat(out, ' ')))
            return
        end
        if not bot or not n[5] then
            player:printToPlayer('!worldbot walkto <charid> <zone> x y z [fx fy fz]')
            return
        end
        if n[8] then
            TeleportBotCharacter(n[1], n[2], n[6], n[7], n[8], 0)
        end
        local state = xi.worldbots.internal.getState and xi.worldbots.internal.getState(n[1])
        if not state then
            player:printToPlayer('no bot state for that charid')
            return
        end
        xi.worldbots.internal.setGoal(n[1], state, 'stay', n[2])
        state.goal.untilTime = os.time() + 3600
        state.goal.reachSpot = { x = n[3], y = n[4], z = n[5] }
        state.goal.spot      = { x = n[3], y = n[4], z = n[5] }
        state.goal.urgent    = true -- (its zone kept awake for the test)
        SetBotActivity(n[1], 3, 0)
        player:printToPlayer(string.format('%s walking to (%.0f, %.0f, %.0f) in zone %d', bot:getName(), n[3], n[4], n[5], n[2]))
    elseif sub == 'levelzones' then
        -- !worldbot levelzones <level> <from zone> [party size] [hops]: where
        -- the zone picker sees prey for that level (GetBotLevelingZones).
        local n = {}
        for v in (rest or ''):gmatch('%S+') do
            n[#n + 1] = tonumber(v)
        end
        if not n[1] or not n[2] then
            player:printToPlayer('!worldbot levelzones <level> <from zone> [party size] [hops]')
            return
        end
        for _, z in ipairs(GetBotLevelingZones(n[1], n[2], n[4] or 4, n[3] or 1)) do
            player:printToPlayer(string.format('  zone %d (%s): %d prey, %d dangerous, value %.1f, %d hop(s)',
                z.zoneId, GetBotZoneName(z.zoneId) or '?', z.suitable, z.dangerous, z.value, z.hops))
        end
    elseif sub == 'zones' then
        local zones = GetBotAwakeZones()
        if #zones == 0 then
            player:printToPlayer('No zones hold bots yet (updates every 5s).')
        else
            local held = 0
            table.sort(zones, function(a, b)
                return a.demand > b.demand
            end)

            for _, z in ipairs(zones) do
                local status = 'asleep'
                if z.players then
                    status = 'awake (players)'
                elseif z.held then
                    status = 'awake (bots)'
                    held   = held + 1
                elseif z.demand > 0 then
                    status = 'waiting for a slot'
                end

                player:printToPlayer(string.format('  zone %d - %d bot(s), demand %.2f - %s', z.zoneId, z.bots, z.demand, status))
            end

            player:printToPlayer(string.format('%d zone(s) held awake by bots (limit: map.WORLDBOTS_MAX_AWAKE_ZONES).', held))
        end
    elseif sub == 'online' then
        -- Brings offline bots back now: those resting between play sessions,
        -- and with "all" also those parked by !worldbot despawn.
        local includeParked = rest == 'all'
        local brought, failed = 0, 0
        for _, bot in ipairs(GetBotList()) do
            if not bot.spawned and (bot.active or includeParked) then
                if SpawnBotCharacter(bot.charId) ~= nil then
                    brought = brought + 1
                else
                    failed = failed + 1
                end
            end
        end

        player:printToPlayer(string.format('Brought %d bot(s) online%s.%s', brought, includeParked and ' (parked ones included)' or '',
            failed > 0 and string.format(' %d failed - see the map server log.', failed) or ''))
    elseif sub == 'population' then
        -- population <n>: a live online target, overriding map.WORLDBOTS_POPULATION
        -- until 'population reset' (botutils populationTarget, WB_POP_TARGET).
        if rest == 'reset' then
            SetServerVariable('WB_POP_TARGET', 0)
            player:printToPlayer('Online target back to the setting (map.WORLDBOTS_POPULATION).')
        elseif tonumber(rest) and tonumber(rest) > 0 then
            SetServerVariable('WB_POP_TARGET', math.floor(tonumber(rest)))
            player:printToPlayer(string.format('Online target set to %d until !worldbot population reset; bots log in or out a few at a time to match.', math.floor(tonumber(rest))))
        end

        local pop = GetBotPopulation()
        if pop.target == 0 then
            player:printToPlayer(string.format('%d bot(s) online, no target (map.WORLDBOTS_POPULATION = 0).', pop.online))
        else
            player:printToPlayer(string.format('%d of %d bot(s) online (never below %d from log-offs), %d on the way out.',
                pop.online, pop.target, pop.floor, pop.leaving))
        end

        player:printToPlayer(string.format('Offline: %d rested on standby, %d still resting (%d could come back early).',
            pop.standby, pop.resting, pop.early))
    elseif sub == 'cheer' then
        -- !worldbot cheer <charid> <until>: a cheer from the website - +50
        -- max HP until then (worldbots_cheer.lua, tools/web_creator/wallet.py).
        local cid, untilTs = rest:match('^(%d+)%s+(%d+)$')
        if cid == nil or not IsBotCharacter(tonumber(cid)) or xi.worldbots.cheer == nil then
            player:printToPlayer('Usage: !worldbot cheer <charid> <until> (a world bot).')
            return
        end
        local on = xi.worldbots.cheer.give(tonumber(cid), tonumber(untilTs))
        player:printToPlayer(string.format('cheer: %s until %d (%s)', cid, tonumber(untilTs), on and 'buff on' or 'saved for later'))
    elseif sub == 'sponsor' then
        sponsorCommand(player, rest)
    elseif sub == 'cast' then
        -- !worldbot cast <charid> <spellid> [targetid]: one cast attempt, and
        -- what the engine said (0 cast, 1 not ready, 2 no MP, 3 no target,
        -- 4 invalid) - for finding out why a bot never casts something.
        -- !worldbot cast <charid> urgent: the AI's own in-fight first step
        -- (magic.urgent: an urgent cure or lost shadows), and what it did.
        local jid = rest:match('^(%d+)%s+jug$')
        if jid then
            local jbot = GetPlayerByID(tonumber(jid))
            if jbot then
                player:printToPlayer('cast: ' .. jbot:getName() .. ' ' .. xi.worldbots.pets.debugJug(jbot, tonumber(jid)))
            end
            return
        end

        local sid = rest:match('^(%d+)%s+shadows$')
        if sid then
            local sbot = GetPlayerByID(tonumber(sid))
            local sst  = xi.worldbots.internal.getState(tonumber(sid), GetSystemTime())
            if sbot and sst then
                player:printToPlayer('cast: ' .. sbot:getName() .. ' ' .. xi.worldbots.magic.debugShadows(sbot, sst, GetSystemTime()))
            end
            return
        end

        local uid = rest:match('^(%d+)%s+urgent$')
        if uid then
            local ubot = GetPlayerByID(tonumber(uid))
            local ust  = xi.worldbots.internal.getState(tonumber(uid), GetSystemTime())
            if ubot == nil or ust == nil then
                player:printToPlayer('cast: no such bot online')
                return
            end
            local ok, acted = pcall(xi.worldbots.magic.urgent, ubot, tonumber(uid), ust, GetSystemTime())
            player:printToPlayer(string.format('cast: %s urgent -> %s %s | copy image %s, casting %s',
                ubot:getName(), tostring(ok), tostring(acted), tostring(ubot:hasStatusEffect(xi.effect.COPY_IMAGE)),
                tostring(IsBotCasting(tonumber(uid)))))
            return
        end

        local id, spell, target = rest:match('^(%d+)%s+(%d+)%s*(%d*)$')
        if id == nil then
            player:printToPlayer('Usage: !worldbot cast <charid> <spellid> [targetid]')
            return
        end
        local bot = GetPlayerByID(tonumber(id))
        -- (the bot's own view of the spell first: known to its AI? backed off?)
        local st = xi.worldbots.internal.getState(tonumber(id), GetSystemTime())
        local m = st and st.magic
        if m then
            local sp = m.spells and m.spells[tonumber(spell)]
            player:printToPlayer(string.format('cast: AI knows it %s, blocked %ds more, fails %s, spells listed %d',
                tostring(sp ~= nil), math.max(0, (m.blocked[tonumber(spell)] or 0) - GetSystemTime()),
                tostring(m.fails[tonumber(spell)] or 0), (function() local n = 0 for _ in pairs(m.spells or {}) do n = n + 1 end return n end)()))
        else
            player:printToPlayer('cast: no magic state for this bot')
        end
        local tgt = tonumber(target) and GetPlayerByID(tonumber(target))
        if tgt and bot then
            player:printToPlayer(string.format('cast: target %s - dead %s, zone %d, %.1f yalms away', tgt:getName(),
                tostring(tgt:isDead()), tgt:getZoneID(), bot:checkDistance(tgt)))
        end
        local result = CastBotSpell(tonumber(id), tonumber(spell), tonumber(target) or 0)
        local names = { [0] = 'cast', 'not ready', 'no MP', 'no target', 'invalid' }
        player:printToPlayer(string.format('cast: %s spell %s -> %s (%s)%s', bot and bot:getName() or id, spell,
            tostring(result), names[result] or '?',
            bot and string.format(' - MP %d, engaged %s, zone %d', bot:getMP(), tostring(bot:isEngaged()), bot:getZoneID()) or ''))
    elseif sub == 'route' then
        -- !worldbot route <charid> <zoneId>: its next line toward that zone, from where it stands
        local id, to = rest:match('^(%d+)%s+(%d+)')
        local bot = GetPlayerByID(tonumber(id or 0))
        if bot == nil then
            player:printToPlayer('Not online.')
            return
        end
        local r = GetBotRouteNextLine(bot:getZoneID(), tonumber(to), bot:getID())
        local home = GetBotHomePoint(bot:getID())
        player:printToPlayer(string.format('%s in %d at %.0f %.0f %.0f -> %s: %s; home %s', bot:getName(), bot:getZoneID(), bot:getXPos(), bot:getYPos(), bot:getZPos(),
            to, r and string.format('line %d to zone %d, %d hops, walk %d', r.id, r.zoneId, r.hops, r.walk) or 'NO ROUTE',
            home and string.format('zone %d at %.0f %.0f %.0f', home.zoneId, home.x, home.y, home.z) or 'none'))
    elseif sub == 'endgame' and rest:match('^why%s+%d+') then
        -- !worldbot endgame why <lsId>: each endgame NM's feasibility for that
        -- linkshell - code, why, and the counts behind it.
        local lsId = tonumber(rest:match('^why%s+(%d+)'))
        local eg   = xi.worldbots.endgame
        local list, n, feas = eg._options(lsId, os.time(), eg.PLANS.ANY)
        player:printToPlayer(string.format('cands %d, options %d', n or 0, list and #list or 0))
        for i, def in ipairs(eg.NMS) do
            local f = feas and feas[i]
            if f and (def.sky or rest:match('all')) then
                local c = f.n or {}
                player:printToPlayer(string.format('%s: code %s why %s | cands %s barred %s fit %s lowLv %s lowGear %s due %s',
                    def.key, tostring(f.code), tostring(f.why), tostring(c.cands), tostring(c.barred), tostring(c.fit),
                    tostring(c.lowLv), tostring(c.lowGear), tostring(f.due)))
            end
        end
    elseif sub == 'endgame' and rest:match('^recamp%s+%d+') then
        -- !worldbot endgame recamp <lsId>: a running NM event's leader back on
        -- its camp (lost to a GM bring/goal - the team follows the camp, and
        -- the event ends as "the camp is over" without it).
        local lsId = tonumber(rest:match('^recamp%s+(%d+)'))
        local eg   = xi.worldbots.endgame
        local ev   = eg.active and eg.active[lsId]
        local now  = GetSystemTime()
        local lead = ev and ev.leaderId and GetPlayerByID(ev.leaderId)
        local st   = lead and xi.worldbots.internal.getState(ev.leaderId, now)
        if not (ev and ev.mobId and st) then
            player:printToPlayer('No running NM event with a leader for linkshell ' .. tostring(lsId))
            return
        end
        st.travel, st.walk, st.goal = nil, nil, nil
        local ok, why = xi.worldbots.nm.campChosen(lead, ev.leaderId, st, now, ev.mobId, true, { endgame = true })
        local plan = st.goal and st.goal.nm
        if ok and ev.clearing and plan and plan.mobId == ev.mobId and plan.mode == 'pop' then
            plan.mode = 'wait' -- (the pop comes after the clearing - Z.clearStep)
        end
        player:printToPlayer(string.format('%s: camp %s%s', lead:getName(), ok and 'set' or 'not set', why and (' (' .. tostring(why) .. ')') or ''))
    elseif sub == 'thfwatch' then
        -- !worldbot thfwatch <charid>: TEMP (2026-12-06, Anya at Iriz Ima) - one
        -- line: where it stands against its target, TP, SA/TA, what moves it.
        local b = GetPlayerByID(tonumber(rest) or 0)
        local t = b and b:getTarget()
        if b == nil or t == nil then
            player:printToPlayer('no bot / no target')
            return
        end
        local st = xi.worldbots.internal.peekState(b:getID()) or {}
        local facing = utils.rotationToAngle(t:getRotPos())
        local at = utils.getWorldAngle({ x = t:getXPos(), y = t:getYPos(), z = t:getZPos() }, { x = b:getXPos(), y = b:getYPos(), z = b:getZPos() })
        local rel = math.floor(math.deg(((at - facing) + math.pi) % (2 * math.pi) - math.pi))
        local tt = t:getTarget()
        player:printToPlayer(string.format('%s pos (%.1f,%.1f) d%.1f rel%d behind %s eng %s TP %d SA %s TA %s | mob on %s | dodging %s stratMove %s saWait %s taWait %s anim %d',
            b:getName(), b:getXPos(), b:getZPos(), b:checkDistance(t), rel, tostring(b:isBehind(t)), tostring(b:isEngaged()), b:getTP(),
            tostring(b:hasStatusEffect(xi.effect.SNEAK_ATTACK)), tostring(b:hasStatusEffect(xi.effect.TRICK_ATTACK)),
            tt and tt:getName() or '-', tostring(xi.worldbots.strategy and xi.worldbots.strategy.dodging and xi.worldbots.strategy.dodging[b:getID()]),
            tostring(st.stratMoveAt), tostring(st.saWaitSince), tostring(st.taWaitSince), b:getAnimation()))
    elseif sub == 'endgame' and rest:match('^ev%s+%d+') then
        -- !worldbot endgame ev <lsId>: (read-only) the active event's fields,
        -- one level into its tables - spot, muster, clearing, plan...
        local lsId = tonumber(rest:match('^ev%s+(%d+)'))
        local ev   = xi.worldbots.endgame.active[lsId]
        if ev == nil then
            player:printToPlayer('no active event')
            return
        end
        local function xyz(p)
            return type(p) == 'table' and string.format('(%.1f, %.1f, %.1f)', p.x or 0, p.y or 0, p.z or 0) or tostring(p)
        end
        player:printToPlayer('  spot ' .. xyz(ev.spot))
        -- (clearing before a pop: what's still to kill around the ???, and
        -- what the first fighter sees of each)
        local Z = xi.worldbots.endgame._Z
        if ev.clearing and Z and Z.clearTargets then
            local by = ev.clearing.ids and ev.clearing.ids[1]
            local who = {}
            for _, id in ipairs(ev.clearing.ids or {}) do
                local cb = GetPlayerByID(id)
                table.insert(who, string.format('%d:%s:%s%s', id, cb and cb:getName() or '-', cb and tostring(cb:getMainJob()) or '-',
                    cb and cb:isEngaged() and ':ENG' or ''))
            end
            player:printToPlayer('  clear ids ' .. table.concat(who, ' '))
            for i, t in ipairs(Z.clearTargets(ev, by)) do
                if i > 8 then
                    break
                end
                local mob = GetMobByID(t.id)
                local st  = by and GetBotMobStatus(by, t.id) or {}
                player:printToPlayer(string.format('  clear %d %s d%.0f pos %s | for %s: found %s alive %s dist %s claimed %s ours %s',
                    t.id, mob and mob:getName() or '?', t.d, mob and xyz({ x = mob:getXPos(), y = mob:getYPos(), z = mob:getZPos() }) or '-',
                    tostring(by), tostring(st.found), tostring(st.alive), tostring(st.distance and math.floor(st.distance)),
                    tostring(st.claimed), tostring(st.ours)))
            end
        end
        local ids = {}
        for id in pairs(ev.members or {}) do
            table.insert(ids, id)
        end
        table.sort(ids)
        for _, id in ipairs(ids) do
            local st = id and xi.worldbots.internal.peekState(id)
            local g  = st and st.goal
            local b  = GetPlayerByID(id or 0)
            player:printToPlayer(string.format('  %d %s z%s %s cmb %s: goal %s z%s settled %s reach %s spot %s nm.mode %s nm.spot %s', id, b and b:getName() or '-',
                b and tostring(b:getZoneID()) or '-', b and xyz({ x = b:getXPos(), y = b:getYPos(), z = b:getZPos() }) or '-',
                tostring(st and st.inCombat), g and g.kind or '-', g and tostring(g.zoneId) or '-', g and tostring(g.settled) or '-',
                g and xyz(g.reachSpot) or '-', g and xyz(g.spot) or '-', g and g.nm and tostring(g.nm.mode) or '-', g and g.nm and xyz(g.nm.spot) or '-'))
        end
        local keys = {}
        for k in pairs(ev) do
            table.insert(keys, tostring(k))
        end
        table.sort(keys)
        for _, k in ipairs(keys) do
            local v = ev[k]
            if type(v) == 'table' and k ~= 'members' and k ~= 'team' then
                local parts = {}
                for kk, vv in pairs(v) do
                    if type(vv) ~= 'table' and #parts < 12 then
                        table.insert(parts, tostring(kk) .. '=' .. tostring(vv))
                    elseif #parts < 12 then
                        table.insert(parts, tostring(kk) .. '={..}')
                    end
                end
                player:printToPlayer(string.format('  %s = {%s}', k, table.concat(parts, ' ')))
            elseif type(v) ~= 'table' and type(v) ~= 'function' then
                player:printToPlayer(string.format('  %s = %s', k, tostring(v)))
            end
        end
    elseif sub == 'endgame' and rest:match('^reach%s+%d+') then
        -- !worldbot endgame reach <charid>: each Sky NM as the engine sees it
        -- for that bot (GetBotNMTarget) - why the board says "out of reach".
        local id  = tonumber(rest:match('^reach%s+(%d+)'))
        local eg  = xi.worldbots.endgame
        for _, def in ipairs(eg.NMS) do
            if def.sky then
                local zid   = xi.zone[def.zone]
                local mobId = def.mobId or (zones[zid] and zones[zid].mob[def.mob])
                local t     = mobId and GetBotNMTarget and GetBotNMTarget(id, mobId)
                local mob   = mobId and GetMobByID(mobId)
                local who   = mob and mob:isSpawned() and mob:getTarget()
                player:printToPlayer(string.format('%s: mob %s, target %s%s', def.key, tostring(mobId),
                    t and string.format('spawned %s claimed %s respawn %s lottery %s', tostring(t.spawned), tostring(t.claimed), tostring(t.respawnSec), tostring(t.lottery)) or 'NONE',
                    who and (' - fighting ' .. who:getName()) or ''))
            end
        end
    elseif sub == 'endgame' then
        -- !worldbot endgame sky [lsId]: (read-only) each Sky NM - its mob, its
        -- ???, who holds each pop item (that linkshell), the ??? to fetch from.
        local skyLs = rest:match('^sky%s*(%d*)$')
        if skyLs then
            local eg, lsId = xi.worldbots.endgame, tonumber(skyLs) or 0
            for _, def in ipairs(eg.NMS) do
                if def.sky then
                    local ok, line = pcall(function()
                        local zid = xi.zone[def.zone]
                        local mobId = def.mobId or (zones[zid] and zones[zid].mob[def.mob])
                        local mob = mobId and GetMobByID(mobId)
                        local parts = { string.format('%s: mob %s %s', def.key, tostring(mobId), mob and (mob:isSpawned() and 'up' or 'down') or 'MISSING') }
                        for _, key in ipairs(def.pops or {}) do
                            local h = lsId > 0 and eg.holders(lsId, key) or {}
                            table.insert(parts, string.format('%s%s x%d', key, xi.item[key] and '' or '(NO ITEM)', #h))
                        end
                        if def.pops then
                            local qm = nil
                            if def.qm then
                                qm = zones[zid].npc[def.qm]
                            else
                                for _, pop in ipairs(GetBotForcedPops(zid)) do
                                    for _, k in ipairs(pop.mobKeys) do
                                        if zones[zid].mob[k] == mobId then
                                            qm = pop.npcId
                                        end
                                    end
                                end
                            end
                            table.insert(parts, '??? ' .. tostring(qm))
                        end
                        if def.fetch then
                            local npc = GetNPCByID(zones[zid].npc[def.fetch.npc])
                            table.insert(parts, string.format('fetch ??? %s status %s', npc and npc:getID() or 'nil', npc and npc:getStatus() or '-'))
                        end
                        if def.gives and lsId > 0 then
                            table.insert(parts, string.format('gives %s (held x%d)', def.gives, #eg.holders(lsId, def.gives)))
                        end
                        return table.concat(parts, ', ')
                    end)
                    player:printToPlayer(ok and line or (def.key .. ': ERROR ' .. tostring(line)))
                end
            end
            return
        end

        -- !worldbot endgame dyna <charid> <key>: one bot into Dynamis (a test).
        local fxId = rest:match('^fx%s+(%d+)$')
        if fxId then
            local b = GetPlayerByID(tonumber(fxId))
            if b then
                local before = b:hasStatusEffect(xi.effect.DYNAMIS)
                local added = b:addStatusEffect(xi.effect.DYNAMIS, { duration = 600, origin = b, tick = 3, icon = 0 })
                player:printToPlayer(string.format('endgame: %s zone %d region %s (DYNAMIS region %s) - had %s, add -> %s, has now %s',
                    b:getName(), b:getZoneID(), tostring(b:getCurrentRegion()), tostring(xi.region.DYNAMIS),
                    tostring(before), tostring(added), tostring(b:hasStatusEffect(xi.effect.DYNAMIS))))
            end
            return
        end

        -- !worldbot endgame bring <lsId> [charid ...]: (testing) the event's
        -- members - and these bots, added - teleported to its leader.
        local tLs, tKey, tRest = rest:match('^test%s+(%d+)%s+(%S+)%s*(.*)$')
        if tLs then
            -- ids, each optionally :MAIN and/or /SUB (e.g. 21:PUP/DNC, 20/DNC)
            local ids, subs, mains = {}, {}, {}
            local walk = false
            local T = xi.worldbots.testers
            for v in (tRest or ''):gmatch('%S+') do
                if v == 'walk' then
                    walk = true -- they travel there themselves (no teleport)
                end
                local id, mj, sb = v:match('^(%d+):?(%a*)/?(%a*)$')
                if id then
                    table.insert(ids, tonumber(id))
                    if mj ~= '' and xi.job[string.upper(mj)] then
                        mains[tonumber(id)] = xi.job[string.upper(mj)]
                    end
                    if sb ~= '' and xi.job[string.upper(sb)] then
                        subs[tonumber(id)] = xi.job[string.upper(sb)]
                    end
                end
            end
            -- Testers named: in use, and brought online if they'd logged off idle.
            for _, id in ipairs(ids) do
                if T and T.is(id) then
                    T.touch()
                    if GetPlayerByID(id) == nil then
                        SpawnBotCharacter(id)
                    end
                end
            end
            player:printToPlayer('endgame: ' .. xi.worldbots.endgame.test(tonumber(tLs), tKey, ids, GetSystemTime(), subs, mains, walk))
            -- ('kite' among the words: the fight kited - worldbots_strategy.lua kiteStep)
            local ev = xi.worldbots.endgame.active[tonumber(tLs)]
            if ev and (' ' .. (tRest or '') .. ' '):find(' kite ', 1, true) then
                ev.mode = 'kite'
                player:printToPlayer('endgame: kited')
            end
            return
        end

        -- !worldbot endgame go <lsId>: a called event started now.
        local goLs = rest:match('^go%s+(%d+)$')
        if goLs then
            player:printToPlayer('endgame: ' .. xi.worldbots.endgame.startNow(tonumber(goLs), GetSystemTime()))
            return
        end

        -- !worldbot endgame testdyna <lsId> <key> <charid ...>: a test Dynamis run.
        local dLs, dKey2, dRest = rest:match('^testdyna%s+(%d+)%s+(%a+)%s*(.*)$')
        if dLs then
            local ids = {}
            for v in (dRest or ''):gmatch('%d+') do
                table.insert(ids, tonumber(v))
            end
            player:printToPlayer('endgame: ' .. xi.worldbots.endgame.testDynamis(tonumber(dLs), dKey2, ids, GetSystemTime()))
            return
        end

        -- !worldbot endgame cancel <lsId> [minutes] [nm|hnm|ksnm|dynamis|any]:
        -- call off the event in hand, reset its cooldowns, and post a one-off
        -- endgame night that far off (default 120 min, an NM hunt).
        -- release: drop every bot's endgame call whose start has passed and
        -- isn't an event still in hand (left-over calls that never cleared).
        if rest == 'release' then
            local eg      = xi.worldbots.endgame
            local now     = GetSystemTime()
            local held    = {}
            for _, ev in pairs(eg.active or {}) do
                for charId in pairs(ev.members or {}) do
                    held[charId] = true
                end
            end
            local n = 0
            for row = 1, 2000 do -- (char ids: the bots are all below this)
                local call = eg.callOf(row)
                if call and not held[row] and call.at < now then
                    eg.release(row)
                    n = n + 1
                end
            end
            player:printToPlayer(string.format('endgame: released %d stale call(s).', n))
            return
        end

        local cLs, cMin, cPlan = rest:match('^cancel%s+(%d+)%s*(%d*)%s*(%a*)$')
        if cLs then
            local plans = { nm = 1, hnm = 2, ksnm = 3, dynamis = 4, any = 0 }
            local plan = plans[string.lower(cPlan or '')] or 1
            player:printToPlayer('endgame: ' .. xi.worldbots.endgame.cancel(tonumber(cLs), GetSystemTime(),
                (tonumber(cMin) or 120) * 60, plan))
            return
        end

        local bLs, bRest = rest:match('^bring%s+(%d+)%s*(.*)$')
        if bLs then
            local extra = {}
            for v in (bRest or ''):gmatch('%d+') do
                table.insert(extra, tonumber(v))
            end
            player:printToPlayer('endgame: ' .. xi.worldbots.endgame.bring(tonumber(bLs), extra, GetSystemTime()))
            return
        end

        -- !worldbot endgame reset <lsId> <key>: (testing) a clean slate - its
        -- event called off, the boss and its adds despawned, dead testers home
        -- pointed, everyone's HP and MP full and ailments gone.
        local rLs, rKey = rest:match('^reset%s+(%d+)%s+(%S+)$')
        if rLs then
            local E = xi.worldbots.endgame
            E.cancel(tonumber(rLs), GetSystemTime(), 60, E.PLANS.NM)
            local despawned = 0
            for _, d in ipairs(E.NMS or {}) do
                if d.key == rKey then
                    local ok, id = pcall(function() return zones[xi.zone[d.zone]].mob[d.mob] end)
                    local offs = { 0 }
                    for _, o in ipairs(d.adds or {}) do
                        table.insert(offs, o)
                    end
                    for _, off in ipairs(ok and id and offs or {}) do
                        local m = GetMobByID(id + off)
                        if m and m:isSpawned() then
                            DespawnMob(id + off)
                            despawned = despawned + 1
                        end
                    end
                end
            end
            local T = xi.worldbots.testers
            local revived = T and T.revive() or 0
            local topped = 0
            for _, id in ipairs(T and T.ids() or {}) do
                local b = GetPlayerByID(id)
                if b and not b:isDead() then
                    b:setHP(b:getMaxHP())
                    b:setMP(b:getMaxMP())
                    pcall(function() b:delStatusEffectsByFlag(xi.effectFlag.ERASABLE) end)
                    pcall(function() b:delStatusEffect(xi.effect.WEAKNESS) end)
                    topped = topped + 1
                end
            end
            player:printToPlayer(string.format('endgame: reset - %d despawned, %d dead testers home pointed, %d topped up', despawned, revived, topped))
            return
        end

        -- !worldbot endgame parse <lsId>: the damage parse - the fight on now,
        -- else the last one.
        local pLs = rest:match('^parse%s+(%d+)$')
        if pLs then
            local E  = xi.worldbots.endgame
            local ev = E.active[tonumber(pLs)]
            local p  = ev and ev.parse and { parse = ev.parse, label = (ev.label or '?') .. ' (under way)' } or E.lastParse[tonumber(pLs)]
            for _, line in ipairs(E.parseLines(p and p.parse, p and p.label)) do
                player:printToPlayer(line)
            end
            return
        end
        local dId, dKey = rest:match('^dyna%s+(%d+)%s+(%a+)$')
        if dId then
            player:printToPlayer(string.format('endgame: %s into Dynamis (%s): %s', dId, dKey,
                tostring(xi.worldbots.endgame.enterDynamis(tonumber(dId), dKey))))
            return
        end

        -- !worldbot endgame [lsId]: each linkshell's event in hand, or what it
        -- could field and would do (worldbots_endgame.lua).
        for _, line in ipairs(xi.worldbots.endgame.describe(tonumber(rest))) do
            player:printToPlayer(line)
        end
    elseif sub == 'cam' then
        -- !worldbot cam <charid> [by <who>]: the spectator camera (botcam.lua) -
        -- the website's director and sponsors' picks. Bare: what's on camera.
        -- !worldbot cam relog: log the spectator character(s) out on the
        -- server, so a fresh client (with an updated addon) can log in - a
        -- second login is refused while the old session lasts.
        -- !worldbot cam shot <wide|close|low|high>: that shot now, on the bot
        -- on camera (the addon's SHOTS - normally hinted by fights, weapon skills).
        local kind = rest:match('^shot%s+(%a+)$')
        if kind then
            local cur = xi.botcam and xi.botcam.current
            local bot = cur and GetPlayerByID(cur.charId)
            if bot then
                xi.botcam.shot(bot, kind)
                player:printToPlayer(string.format('cam: %s shot on %s.', kind, bot:getName()))
            else
                player:printToPlayer('cam: nothing on camera.')
            end
            return
        end

        if rest == 'clear' then
            for _, line in ipairs(xi.botcam.describeClearance()) do
                player:printToPlayer(line)
            end
            return
        end

        if rest == 'relog' then
            local n = 0
            for playerId in pairs(xi.botcam and xi.botcam.watchers or {}) do
                local spectator = GetPlayerByID(playerId)
                if spectator and spectator:getCharVar('BotcamSpectator') == 1 then
                    player:printToPlayer(string.format('cam: logging %s out.', spectator:getName()))
                    spectator:leaveGame()
                    n = n + 1
                end
            end
            if n == 0 then
                player:printToPlayer('cam: no spectator online.')
            end
            return
        end

        local id, who = rest:match('^(%d+)%s*(.*)$')
        if id == nil then
            local cur = xi.botcam and xi.botcam.current
            player:printToPlayer(cur and string.format('cam: on %d since %d (%s).', cur.charId, cur.since, cur.who) or 'cam: nothing on camera.')
            return
        end
        who = (who or ''):gsub('^by%s+', '')
        for _, line in ipairs(xi.botcam.camera(tonumber(id), who)) do
            player:printToPlayer(line)
        end
    elseif sub == 'list' then
        local bots = GetBotList()
        if #bots == 0 then
            player:printToPlayer('No world bots exist.')
        else
            for _, bot in ipairs(bots) do
                local status = bot.spawned and 'spawned' or (bot.active and 'active (not spawned)' or 'parked')
                player:printToPlayer(string.format('  %d %s - zone %d - %s', bot.charId, bot.name, bot.zoneId, status))
            end
        end
    else
        usage(player)
    end
end

return commandObj
