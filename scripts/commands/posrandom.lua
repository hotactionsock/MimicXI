-----------------------------------
-- func: !posrandom <radius> <count> (optional: <x> <y> <z> instead of your own position)
-- desc: Prints <count> random navmesh-valid points within <radius> units of
--       the given (or your current) position, using the same
--       zone:getRandomNavmeshPoint() call FATEs use at spawn time. Output is
--       captured by the FatePos Ashita addon for the FatePos survey tool's
--       "randomize spawn points" feature.
-----------------------------------
local commandObj = {}

commandObj.cmdprops =
{
    permission = 1,
    parameters = 's',
}

local MAX_COUNT = 20

commandObj.onTrigger = function(player, arg)
    local args   = utils.splitArg(arg or '')
    local radius = tonumber(args[1])
    local count  = tonumber(args[2])

    if radius == nil or radius <= 0 or count == nil or count <= 0 then
        player:printToPlayer('!posrandom <radius> <count> (optional: <radius> <count> <x> <y> <z>)', xi.msg.channel.SYSTEM_3)
        return
    end

    count = math.min(count, MAX_COUNT)

    local cx, cy, cz
    if args[5] ~= nil then
        cx, cy, cz = tonumber(args[3]), tonumber(args[4]), tonumber(args[5])
    else
        cx, cy, cz = player:getXPos(), player:getYPos(), player:getZPos()
    end

    local zone = player:getZone()
    if zone == nil then
        return
    end

    player:printToPlayer(string.format('[PosRandom] %d points within %.1f of (%.3f, %.3f, %.3f):',
        count, radius, cx, cy, cz), xi.msg.channel.SYSTEM_3)

    for i = 1, count do
        local pt = zone:getRandomNavmeshPoint({ x = cx, y = cy, z = cz }, radius)
        if pt then
            player:printToPlayer(string.format('PosRandom %d: X %.4f  Y %.4f  Z %.4f  Rot %d  Zone %d',
                i, pt.x, pt.y, pt.z, math.random(0, 255), player:getZoneID()), xi.msg.channel.SYSTEM_3)
        else
            player:printToPlayer(string.format('PosRandom %d: FAILED (no navmesh point found - try a smaller radius, or this zone has no navmesh)', i),
                xi.msg.channel.SYSTEM_3)
        end
    end
end

return commandObj -- (a scripts/commands file: returned, not registered - xi.module isn't there when these load)
