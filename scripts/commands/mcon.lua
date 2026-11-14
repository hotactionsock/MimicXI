-----------------------------------
-- !mcon <hello|bye>
-- Arms/disarms the con-difficulty data feed for the "mcon" Ashita addon
-- (see scripts/globals/mcon.lua for the server side, addons/mcon/mcon.lua
-- for the client). Sent by the addon itself on load/unload and whenever
-- its master switch is toggled - not meant to be typed by hand, but nothing
-- stops a player from doing so.
--
-- permission = 0 (all players)
-----------------------------------
---@type TCommand
local commandObj = {}

commandObj.cmdprops =
{
    permission = 0,
    parameters = 's',
}

commandObj.onTrigger = function(player, args)
    local verb = (args or ''):match('^(%S*)'):lower()

    if verb == 'hello' then
        xi.mcon.hello(player)
    elseif verb == 'bye' then
        xi.mcon.bye(player)
    end

    -- Anything else (including no args at all) is silently ignored: this
    -- command exists for the addon's own hello/bye handshake, not for
    -- players to read help text from.
end

return commandObj
