-----------------------------------
-- xi.worldbots.console - run !worldbot commands without being in game.
--
-- The map engine (src/map/utils/botconsole.cpp) picks up commands queued in
-- `world_bot_commands` - by the website's GM console - and hands each one to
-- console.run, which runs the very same !worldbot command a GM would type
-- (scripts/commands/worldbot.lua) with a stand-in player that collects every
-- line it prints.
--
-- The stand-in has no position or zone: create puts the bot in a random
-- starting city, goal all and lines take a zone id, and populate ... here
-- (where the GM is standing) stops with a note that it needs a GM in game.
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.console = xi.worldbots.console or {}

local console = xi.worldbots.console

local NEEDS_GAME = 'worldbots.console: needs a GM in game'

-- A stand-in for the GM: printToPlayer collects lines; anything else (their
-- position, zone...) stops the command.
local function consolePlayer(lines)
    local player = {}

    function player:printToPlayer(text)
        lines[#lines + 1] = tostring(text)
    end

    function player:getName()
        return 'Console'
    end

    return setmetatable(player, {
        __index = function(_, method)
            return function()
                error({ [NEEDS_GAME] = method }, 0)
            end
        end,
    })
end

-- "!worldbot online all", "worldbot online all" and "online all" all mean the same.
function console.normalize(text)
    text = tostring(text or '')
    text = text:gsub('^%s+', ''):gsub('%s+$', '')
    text = text:gsub('^!?[Ww][Oo][Rr][Ll][Dd][Bb][Oo][Tt]%f[%s%z]%s*', '')
    return text
end

-- Runs one command: returns ok (false if it errored), and everything it printed.
function console.run(text)
    local args = console.normalize(text)

    local command = xi.commands and xi.commands.worldbot
    if not command or type(command.onTrigger) ~= 'function' then
        return false, 'The !worldbot command is not loaded (scripts/commands/worldbot.lua).'
    end

    local lines  = {}
    local ok, err = pcall(command.onTrigger, consolePlayer(lines), args)
    if not ok then
        if type(err) == 'table' and err[NEEDS_GAME] then
            lines[#lines + 1] = string.format('"%s" needs a GM in game: it uses where you are standing (%s).', args, err[NEEDS_GAME])
        else
            lines[#lines + 1] = 'Error: ' .. tostring(err)
        end
    end

    if #lines == 0 then
        lines[1] = '(no output)'
    end

    return ok, table.concat(lines, '\n')
end
