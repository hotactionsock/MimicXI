-----------------------------------
-- func: costume
-- desc: Sets the players current costume.
-----------------------------------
---@type TCommand
local commandObj = {}

commandObj.cmdprops =
{
    permission = 1,
    parameters = 'i'
}

local function error(player, msg)
    player:printToPlayer(msg)
    player:printToPlayer('!costume <costumeID>')
end

commandObj.onTrigger = function(player, costumeId)
    -- validate costumeId
    if costumeId == nil or costumeId < 0 then
        error(player, 'Invalid costumeID.')
        return
    end

    -- put on costume - kept across zone changes (xi.player.onGameIn puts it
    -- back: a spectator camera's invisible costume 50 must survive zoning)
    player:setCostume(costumeId)
    player:setCharVar('GMCostume', costumeId)
end

return commandObj
