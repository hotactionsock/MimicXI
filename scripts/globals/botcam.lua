-----------------------------------
-- Spectator camera (server side of the botcam Ashita addon).
--
-- A GM spectator (!hide, !togglegm, !costume 50) watching a world bot:
--   * the camera can't see the zone's walls, so four times a second the
--     server measures how far the camera can sit from the bot's head in 16
--     directions (GetCamClearance - the line-of-sight mesh mobs use) and sends
--     them to the spectator's client in a hidden line ("BOTCAM:..."), which
--     the addon swallows and uses to pull the camera in;
--   * when the bot moves to another zone, the spectator is moved after it.
--
-- Started and stopped by !botcam (the addon sends it).
-----------------------------------
xi = xi or {}
xi.botcam = xi.botcam or {}

local botcam = xi.botcam

local SEND_SEC        = 0.25  -- clearance updates per spectator
local DIRECTIONS      = 16
local HEAD            = 1.2   -- eye height (negative y is up)
local ZONE_FOLLOW_SEC = 15    -- don't re-send a spectator more often than this
local CATCH_UP_YALMS  = 20    -- same zone, further than this from the bot: put back beside it
local IDLE_SEC        = 75    -- the bot on camera this long without fighting or moving: tell the director
local MOVED_YALMS     = 1.5   -- (moved this far between checks counts as doing something)
local CATCH_UP_SEC    = 3
local CLEAR_YALMS     = 15    -- walls measured out to this (the addon's widest shot)

-- playerId -> { botId, dist, height, lift, nextAt, movedAt }
botcam.watchers = botcam.watchers or {}

function botcam.watch(player, bot, dist, height, lift)
    local old = botcam.watchers[player:getID()]
    botcam.watchers[player:getID()] =
    {
        botId   = bot and bot:getID() or (old and old.botId),
        dist    = dist or 8,
        height  = height or 2,
        lift    = lift or 0.5,
        nextAt  = 0,
        movedAt = 0,
    }
    -- (the engine refuses this player's zone lines while set - 0x05e_maprect.cpp)
    player:setLocalVar('BotcamSpectator', 1)
end

function botcam.stop(player)
    botcam.watchers[player:getID()] = nil
    player:setLocalVar('BotcamSpectator', 0)
end

function botcam.watching(player)
    return botcam.watchers[player:getID()]
end

-- The spectator character (char var BotcamSpectator = 1, set once with
-- !botcam spectator on): everything it needs is applied by the server on every
-- login and zone-in - nothing is typed on its client (scripts/globals/player.lua
-- calls this from xi.player.onGameIn).
function botcam.isSpectator(player)
    return player:getCharVar('BotcamSpectator') == 1
end

function botcam.onGameIn(player)
    if not botcam.isSpectator(player) then
        return
    end

    -- Hidden from players (!hide), ignored by mobs (!togglegm's visible GM
    -- level), invisible to itself too (costume 50, which player.lua re-applies
    -- after zoning).
    player:setCharVar('GMHidden', 1)
    player:setGMHidden(true)
    player:setVisibleGMLevel(math.min(7, player:getGMLevel() + 3))
    player:setCharVar('GMCostume', 50)
    -- (no arena's gate carried over from before - see setGate; also clear cached w.gate
    -- so setGate re-applies CONFRONTATION immediately when zoning into another Area 1 fight)
    player:delStatusEffectSilent(xi.effect.CONFRONTATION)
    local curW = botcam.watchers[player:getID()]
    if curW then
        curW.gate = 0
        local watchedBot = curW.botId and GetPlayerByID(curW.botId)
        if watchedBot and watchedBot:getZoneID() == player:getZoneID() then
            local bf = watchedBot:getBattlefield()
            local g = bf and bf:getArea() or 0
            if g > 0 then
                curW.gate = g
                player:addStatusEffect(xi.effect.CONFRONTATION, { power = 0, subPower = g, silent = true, origin = player })
            end
        end
    end

    -- God mode (!godmode): it stands in fights, battlefields and NM camps all
    -- day. Once on (char var GodMode 1), xi.player.onGameIn puts it back on
    -- every zone-in; turned on here the first time, with the command's own code.
    if player:getCharVar('GodMode') ~= 1 then
        local ok, godmode = pcall(dofile, 'scripts/commands/godmode.lua')
        if ok and godmode and godmode.onTrigger then
            godmode.onTrigger(player)
        end
    end

    -- On the director (a moment later: settled in the zone first). Already
    -- something on camera: straight to it.
    player:timer(3000, function(p)
        local old = botcam.watchers[p:getID()]
        botcam.watch(p, nil, old and old.dist or 8, old and old.height or 2, old and old.lift or 0.5)
        local w   = botcam.watchers[p:getID()]
        local cur = botcam.current
        local id  = (w and w.botId) or (cur and cur.charId)
        local bot = id and GetPlayerByID(id)
        if bot ~= nil then
            w.botId = id
            p:printToPlayer('BOTCAMSET:' .. bot:getName())
            -- (tells the website the camera is back - camera.py)
            xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'camera', 'camera_on',
                string.format('The camera is on %s', bot:getName()), { who = 'resumed' })
        end
    end)
end

-- A spectator in another zone than its bot: send it there (at most once per
-- ZONE_FOLLOW_SEC, so a slow zone-in can't loop). Not left to the bot's own
-- zone tick: a zone holding only bots may be asleep (it doesn't tick), and a
-- spectator arriving is what wakes it.
local function followToZone(player, bot, w)
    local now = GetSystemTime()
    if player:getZoneID() == bot:getZoneID() or now - (w.movedAt or 0) < ZONE_FOLLOW_SEC then
        return false
    end
    w.movedAt = now
    player:setPos(bot:getXPos(), bot:getYPos(), bot:getZPos(), bot:getRotPos(), bot:getZoneID())
    return true
end

-- Trees, rocks and other props aren't in the line-of-sight mesh that
-- GetCamClearance tests, so a wide or high shot could sit behind a trunk.
-- They do cut holes in the walking mesh: stepping out from the bot in each of
-- the 16 directions (GetCamClearance's: cos on x, sin on z), the first spot
-- with no walkable ground under it (at a few heights, for slopes) is taken as
-- something in the way. Cautious at cliff edges and water - the camera comes
-- in a little there too. Once a second per spectator (NAV_CLEAR_SEC).
local NAV_CLEAR_SEC  = 1.0
local NAV_STEP       = 1.5
local NAV_FIRST      = 2.0
local NAV_HEIGHTS    = { 0, -1.5, 1.5, -3, 3 }

local function navClearance(zone, bot, reach)
    local out = {}
    local bx, by, bz = bot:getXPos(), bot:getYPos(), bot:getZPos()
    for i = 0, DIRECTIONS - 1 do
        local a  = 2 * math.pi * i / DIRECTIONS
        local dx, dz = math.cos(a), math.sin(a)
        local clear = reach
        local d = NAV_FIRST
        while d <= reach do
            local ground = false
            for _, h in ipairs(NAV_HEIGHTS) do
                if zone:isNavigablePoint({ x = bx + dx * d, y = by + h, z = bz + dz * d }) then
                    ground = true
                    break
                end
            end
            if not ground then
                clear = math.max(1.0, d - 1.0)
                break
            end
            d = d + NAV_STEP
        end
        out[i + 1] = clear
    end

    return out
end

-- !worldbot cam clear: both clearances round the bot on camera, for checking.
function botcam.describeClearance()
    local cur = botcam.current
    local bot = cur and GetPlayerByID(cur.charId)
    if bot == nil then
        return { 'cam: nothing on camera.' }
    end

    local function fmt(t)
        local parts = {}
        for i = 1, DIRECTIONS do
            parts[i] = string.format('%.0f', t[i] or -1)
        end
        return table.concat(parts, ' ')
    end

    local los = GetCamClearance(bot:getZoneID(), bot:getXPos(), bot:getYPos() - HEAD - 0.5, bot:getZPos(), 2 * CLEAR_YALMS / 8, CLEAR_YALMS, DIRECTIONS)
    local nav = navClearance(bot:getZone(), bot, CLEAR_YALMS)
    return {
        string.format('cam: %s in %s', bot:getName(), bot:getZone():getName()),
        'walls: ' .. fmt(los),
        'props: ' .. fmt(nav),
    }
end

-- A shot hint for the spectators watching this bot ("BOTCAMSHOT:<kind>" -
-- the addon frames it: wide when a fight starts, close on a weapon skill or a
-- big moment). Cheap to call for any bot: only the one on camera sends.
local SHOT_GAP_SEC = 3 -- (one hint per moment: a weapon skill and its kill come together)

function botcam.shot(bot, kind)
    if bot == nil or next(botcam.watchers) == nil then
        return
    end

    local id, clock = bot:getID(), os.clock()
    for playerId, w in pairs(botcam.watchers) do
        if w.botId == id and clock >= (w.shotAt or 0) then
            local player = GetPlayerByID(playerId)
            if player and player:getZoneID() == bot:getZoneID() then
                w.shotAt = clock + SHOT_GAP_SEC
                player:printToPlayer('BOTCAMSHOT:' .. kind)
            end
        end
    end
end

-- Seeing into a battlefield: everything inside an arena carries its arena
-- number as a "gate" id (the confrontation effect's subPower - entity_update.cpp),
-- and the client draws only what matches its own - 0 for the spectator, so
-- the team and the boss were invisible to it even standing beside them. The
-- spectator takes the gate of its bot's arena with a CONFRONTATION effect of
-- its own: only the gate - it isn't registered, so it's no part of the fight
-- (battlefield_handler GetBattlefield(checkRegistered)), and mobs ignore it
-- anyway (GM level).
local function setGate(player, w, gate)
    if (w.gate or 0) == gate then
        return
    end

    w.gate = gate
    player:delStatusEffectSilent(xi.effect.CONFRONTATION)
    if gate > 0 then
        player:addStatusEffect(xi.effect.CONFRONTATION, { power = 0, subPower = gate, silent = true, origin = player })
    end
end

local function gateOf(bot)
    local battlefield = bot:getBattlefield()
    return battlefield and battlefield:getArea() or 0
end

-- The bot on camera (the website's director, or a sponsor's pick, via
-- !worldbot cam): every spectator switches to it. Returns lines to print.
function botcam.camera(charId, who)
    local bot = GetPlayerByID(charId)
    if bot == nil or not bot:isPC() then
        return { string.format('cam: character %d is not online.', charId) }
    end

    local lines = {}
    for playerId, w in pairs(botcam.watchers) do
        local player = GetPlayerByID(playerId)
        if player ~= nil then
            w.botId   = charId
            w.movedAt = 0
            w.nextAt  = 0
            w.actionAt, w.lastPos, w.idleSent = nil, nil, nil
            w.nav, w.navAt = nil, 0 -- (the last bot's surroundings)
            -- (the addon switches its follow and camera on this)
            player:printToPlayer('BOTCAMSET:' .. bot:getName())
            local moved = followToZone(player, bot, w)
            lines[#lines + 1] = string.format('cam: %s now watching %s%s.', player:getName(), bot:getName(),
                moved and ' (moving to its zone)' or '')
        end
    end

    if #lines == 0 then
        return { 'cam: no spectator camera is online.' }
    end

    botcam.current = { charId = charId, since = GetSystemTime(), who = who or '' }
    xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'camera', 'camera_on',
        string.format('The camera is on %s', bot:getName()), { who = who or '' })
    return lines
end

-- From the world bots' zone tick (worldbots.lua), for each zone holding bots.
function botcam.zoneTick(zone)
    if next(botcam.watchers) == nil then
        return
    end

    local zoneId = zone:getID()
    local clock  = os.clock()
    for playerId, w in pairs(botcam.watchers) do
        local player = GetPlayerByID(playerId)
        local bot    = w.botId and GetPlayerByID(w.botId) or nil -- (auto: none until the director picks)
        if player == nil then
            botcam.watchers[playerId] = nil -- logged out
        else
            player:setLocalVar('BotcamSpectator', 1) -- (re-set: may not survive zoning)
        end

        if player ~= nil and player:getZoneID() == zoneId then
            setGate(player, w, (bot ~= nil and bot:getZoneID() == zoneId) and gateOf(bot) or 0)
        end

        if player ~= nil and bot ~= nil and player:getZoneID() == zoneId and bot:getZoneID() ~= zoneId then
            -- The bot is somewhere else (moved on, or its zone is asleep): go.
            followToZone(player, bot, w)
        elseif player ~= nil and bot ~= nil and bot:getZoneID() == zoneId then
            if player:getZoneID() ~= zoneId then
                -- The bot has moved on: follow it.
                followToZone(player, bot, w)
            elseif player:checkDistance(bot) > CATCH_UP_YALMS and clock >= (w.caughtUpAt or 0) then
                -- Fell behind (its /follow dropped - a gear swap rebuilds the
                -- bot's model): back beside it before it leaves the client's
                -- range. Invisible, and the camera is aimed at the bot anyway.
                w.caughtUpAt = clock + CATCH_UP_SEC
                player:setPos(bot:getXPos(), bot:getYPos(), bot:getZPos(), bot:getRotPos())
            elseif clock >= w.nextAt then
                w.nextAt = clock + SEND_SEC

                -- Anything happening? Fighting, or on the move. Long enough
                -- without either: the director moves on (camera.py).
                local now = GetSystemTime()
                local x, z = bot:getXPos(), bot:getZPos()
                local moved = w.lastPos ~= nil and ((x - w.lastPos[1]) ^ 2 + (z - w.lastPos[2]) ^ 2) >= MOVED_YALMS ^ 2
                if w.lastPos == nil or moved then
                    w.lastPos = { x, z }
                end
                -- Going into a fight: the wide shot (the team and what it's fighting).
                local engaged = bot:isEngaged()
                if engaged and not w.wasEngaged then
                    botcam.shot(bot, 'wide')
                end
                w.wasEngaged = engaged

                if w.actionAt == nil or moved or engaged then
                    w.actionAt = now
                    w.idleSent = nil
                elseif not w.idleSent and now - w.actionAt >= IDLE_SEC then
                    w.idleSent = true
                    xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'camera', 'camera_idle',
                        string.format('Nothing much happening around %s', bot:getName()), { idle = now - w.actionAt })
                end

                -- (out to CLEAR_YALMS, on the same slope: the addon's wide shot
                -- goes further back than the usual distance)
                local reach = math.max(w.dist, CLEAR_YALMS)
                local clear = GetCamClearance(zoneId, bot:getXPos(), bot:getYPos() - HEAD - w.lift, bot:getZPos(),
                    w.height * reach / w.dist, reach, DIRECTIONS)

                -- ...and nearer, where props are in the way (navClearance).
                if clock >= (w.navAt or 0) then
                    w.navAt = clock + NAV_CLEAR_SEC
                    local ok, nav = pcall(navClearance, zone, bot, reach)
                    w.nav = ok and nav or nil
                end
                if w.nav then
                    for i = 1, DIRECTIONS do
                        if w.nav[i] and (clear[i] == nil or w.nav[i] < clear[i]) then
                            clear[i] = w.nav[i]
                        end
                    end
                end
                local parts = {}
                for i = 1, DIRECTIONS do
                    parts[i] = string.format('%.1f', clear[i] or w.dist)
                end
                player:printToPlayer('BOTCAM:' .. table.concat(parts, ','))
            end
        end
    end
end

return botcam
