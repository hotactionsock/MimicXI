-----------------------------------
-- xi.mcon - server side of the mcon Ashita addon's con-difficulty pearls.
--
-- Feeds a private per-player data channel disguised as a chat line from a
-- fake sender ("_MCONDATA") that the client addon recognizes and blocks
-- before it ever reaches the chat log - see addons/mcon/mcon.lua (a
-- MimicXI-branded fork of DriftwoodXI's dwcon) on the client side of this
-- pair. Armed by `!mcon hello`, disarmed by `!mcon bye`
-- (scripts/commands/mcon.lua); nothing here is computed for a player who
-- has not asked for the feed.
--
-- Runs off xi.server.onTimeServerTick (~2.4s, one Vana'diel minute - the
-- same global tick xi.chocobo already rides). Every tick, every armed
-- player gets a FULL resync of their nearby mob set rather than a diff:
-- simpler, and a mob that walked out of range is dropped for free the
-- moment it stops appearing in the next sweep, with no "remove" record
-- needed on the wire.
-----------------------------------
xi = xi or {}
xi.mcon = xi.mcon or {}

local PROTOCOL = 1
local SENDER   = '_MCONDATA'
local CHANNEL  = xi.msg.channel.NS_SAY

-- Slightly past the addon's own slider ceiling (50 yalms) so a player who
-- cranks "Max draw distance" all the way up still gets real data instead of
-- a stale, out-of-range snapshot.
local MAX_DISTANCE    = 50
local MAX_DISTANCE_SQ = MAX_DISTANCE * MAX_DISTANCE

-- Keeps every packed "targid:tier:level" pair well under the 150-byte Mes
-- field of GP_SERV_COMMAND_CHAT_STD, with headroom for the "c|" prefix.
local LINE_BUDGET = 130

-- charId -> true, for every player who has asked for the feed via !mcon hello.
local armed = {}

local function squaredDistance(a, b)
    local dx, dy, dz = a.x - b.x, a.y - b.y, a.z - b.z

    return dx * dx + dy * dy + dz * dz
end

-- The same gate a real /check applies (see 0x0dd_equip_inspect.cpp): Notorious
-- mobs and anything explicitly flagged CHECK_AS_NM (Nyzul, Rift, etc.) are
-- withheld. True Battlefield-type mobs aren't reachable through this Lua
-- binding, but those live inside their own instanced zones and never turn up
-- in a normal zone's getMobs() walk, so the gap costs nothing in practice.
local function isUngaugeable(mob)
    return mob:isNM() or mob:getMobMod(xi.mobMod.CHECK_AS_NM) > 0
end

local function buildPairs(player)
    local zone = player:getZone()
    if zone == nil then
        return {}
    end

    local origin = { x = player:getXPos(), y = player:getYPos(), z = player:getZPos() }
    local pairs_ = {}

    for _, mob in ipairs(zone:getMobs()) do
        if not mob:isDead() then
            local pos = { x = mob:getXPos(), y = mob:getYPos(), z = mob:getZPos() }

            if squaredDistance(origin, pos) <= MAX_DISTANCE_SQ then
                local targid = mob:getTargID()

                if isUngaugeable(mob) then
                    pairs_[#pairs_ + 1] = string.format('%d:u', targid)
                else
                    local tier  = player:checkDifficulty(mob)
                    local level = math.min(mob:getMainLvl(), 9999)

                    pairs_[#pairs_ + 1] = string.format('%d:%d:%d', targid, tier, level)
                end
            end
        end
    end

    return pairs_
end

-- Packs pairs into as few "c|" lines as fit the wire budget, comma-joined -
-- exactly the shape the addon's applyPairs() parses.
local function chunkPairs(pairs_)
    local chunks  = {}
    local current = {}
    local length  = 0

    for _, pair in ipairs(pairs_) do
        local added = #pair + 1 -- +1 for the joining comma

        if length + added > LINE_BUDGET and #current > 0 then
            chunks[#chunks + 1] = table.concat(current, ',')
            current = {}
            length  = 0
        end

        current[#current + 1] = pair
        length = length + added
    end

    if #current > 0 then
        chunks[#chunks + 1] = table.concat(current, ',')
    end

    return chunks
end

local function sendSync(player)
    player:printToPlayer('d|' .. PROTOCOL .. '|sync', CHANNEL, SENDER)

    for _, chunk in ipairs(chunkPairs(buildPairs(player))) do
        player:printToPlayer('c|' .. chunk, CHANNEL, SENDER)
    end

    player:printToPlayer('z|', CHANNEL, SENDER)
end

-----------------------------------
-- Arm / disarm (called by !mcon hello / !mcon bye - scripts/commands/mcon.lua)
-----------------------------------

xi.mcon.hello = function(player)
    armed[player:getID()] = true

    sendSync(player)
end

xi.mcon.bye = function(player)
    armed[player:getID()] = nil

    player:printToPlayer('m|Con pearls off.', CHANNEL, SENDER)
end

-----------------------------------
-- Tick: called from xi.server.onTimeServerTick (scripts/globals/server.lua)
-----------------------------------

xi.mcon.onTimeServerTick = function()
    for charId in pairs(armed) do
        local player = GetPlayerByID(charId)

        if player == nil then
            -- Logged out or zoned into a state with no live entity - stop
            -- tracking it rather than erroring on the next sweep.
            armed[charId] = nil
        else
            sendSync(player)
        end
    end
end

return xi.mcon
