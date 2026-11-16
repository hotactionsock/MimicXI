-----------------------------------
-- func: botcam <bot name> [dist] [height] [lift] | auto [dist] [height] [lift] | spectator on|off | off
-- desc: Registers you as a spectator camera on a world bot (the botcam Ashita
--       addon sends this): wall distances for the camera, and following the
--       bot from zone to zone. See scripts/globals/botcam.lua.
-----------------------------------
local commandObj = {}

commandObj.cmdprops =
{
    permission = 1,
    parameters = 'ssss'
}

commandObj.onTrigger = function(player, name, dist, height, lift)
    if name == nil then
        player:printToPlayer('!botcam <bot name> [dist] [height] [lift] | off')
        return
    end

    if name:lower() == 'off' then
        xi.botcam.stop(player)
        player:printToPlayer('botcam: stopped.')
        return
    end

    -- spectator on|off: make THIS character the live camera's spectator, for
    -- good - from then on every login sets it up (botcam.onGameIn).
    if name:lower() == 'spectator' then
        local on = (dist or 'on'):lower() ~= 'off'
        player:setCharVar('BotcamSpectator', on and 1 or 0)
        if on then
            xi.botcam.onGameIn(player)
            player:printToPlayer('botcam: this character is now the live camera spectator (set up on every login).')
        else
            xi.botcam.stop(player)
            player:printToPlayer('botcam: no longer the spectator (hide/costume/GM level left as they are).')
        end
        return
    end

    -- auto: a spectator for the director (!worldbot cam) - it picks the bot.
    if name:lower() == 'auto' then
        xi.botcam.watch(player, nil, tonumber(dist), tonumber(height), tonumber(lift))
        local w = xi.botcam.watching(player)
        local bot = w and w.botId and GetPlayerByID(w.botId)
        if bot ~= nil then
            player:printToPlayer('BOTCAMSET:' .. bot:getName())
        end
        player:printToPlayer('botcam: on the director - waiting for a bot.')
        return
    end

    local bot = GetPlayerByName(name)
    if bot == nil then
        player:printToPlayer(string.format('botcam: no character named %s online.', name))
        return
    end

    xi.botcam.watch(player, bot, tonumber(dist), tonumber(height), tonumber(lift))
    player:printToPlayer(string.format('botcam: watching %s.', bot:getName()))
end

return commandObj
