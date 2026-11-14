--[[
* fatepos - Ashita v4 addon
*
* Streams the local player's position to a small local JSON file so the
* standalone FatePosTool desktop app can read it while you survey FATE
* spawn points, entry markers, and area centers for MimicXI.
*
* This addon does NOT read raw game memory for position. It captures the
* output of the server's own `!pos` GM command (scripts/commands/pos.lua)
* as it comes through the chat log. That means the numbers written here
* are byte-for-byte what the server would have printed anyway - there is
* no guessing at memory offsets or rotation units.
*
* Usage:
*   1. Stand where you want to capture a position.
*   2. Type `!pos` (requires GM level, same as always) - or type
*      `/fatepos capture` which tries to send `!pos` for you.
*   3. The FatePosTool app picks up the new reading within ~1 second.
*
* Commands:
*   /fatepos capture   - attempts to trigger `!pos` for you automatically.
*                         If this does nothing on your server/client build,
*                         just type `!pos` manually - capture still works.
*   /fatepos status    - prints the last captured reading and file path.
--]]

addon.name    = 'fatepos';
addon.author  = 'MimicXI';
addon.version = '1.0';
addon.desc    = 'Streams live player position (via !pos) to a local file for the FatePos survey tool.';
addon.link    = '';

local last_reading   = nil;
local batch_expected = 0;
local batch_points   = {};

local function live_file_path()
    return string.format('%s/live.json', addon.path);
end

local function batch_file_path()
    return string.format('%s/live_batch.json', addon.path);
end

local function get_self_name()
    local ok, party = pcall(function() return AshitaCore:GetMemoryManager():GetParty(); end);
    if (not ok or party == nil) then return nil; end
    local ok2, name = pcall(function() return party:GetMemberName(0); end);
    if (ok2 and name ~= nil and name ~= '') then return name; end
    return nil;
end

local function write_live_file(x, y, z, rot, zone)
    local f = io.open(live_file_path(), 'w');
    if (f == nil) then return; end
    f:write(string.format(
        '{"x":%.4f,"y":%.4f,"z":%.4f,"rot":%d,"zone":%d,"ts":%d}',
        x, y, z, rot, zone, os.time()));
    f:close();
end

-- Matches the exact format printed by scripts/commands/pos.lua's printPosition():
--   '%s: X %.4f  Y %.4f  Z %.4f  Rot %i  Zone %i  Floor %i  Terrain: %s'
local function try_parse_pos_line(message)
    local name, x, y, z, rot, zone = message:match(
        '([%w%p ]-):%s*X%s*(%-?[%d%.]+)%s*Y%s*(%-?[%d%.]+)%s*Z%s*(%-?[%d%.]+)%s*Rot%s*(%-?%d+)%s*Zone%s*(%d+)');

    if (name == nil) then return; end

    local selfName = get_self_name();
    if (selfName ~= nil and name ~= selfName) then
        -- Someone else's !pos output (e.g. a party member's) - ignore it.
        return;
    end

    local reading = {
        x    = tonumber(x),
        y    = tonumber(y),
        z    = tonumber(z),
        rot  = tonumber(rot),
        zone = tonumber(zone),
    };

    last_reading = reading;
    write_live_file(reading.x, reading.y, reading.z, reading.rot, reading.zone);
    print(string.format('[FatePos] captured X %.3f  Y %.3f  Z %.3f  Rot %d  Zone %d',
        reading.x, reading.y, reading.z, reading.rot, reading.zone));
end

-- Matches the output of scripts/commands/posrandom.lua (!posrandom), a batch
-- of navmesh-valid random points around a centre - see that file for format.
local function write_batch_file()
    local parts = {};
    for _, p in ipairs(batch_points) do
        parts[#parts + 1] = string.format('{"x":%.4f,"y":%.4f,"z":%.4f,"rot":%d,"zone":%d}', p.x, p.y, p.z, p.rot, p.zone);
    end
    local f = io.open(batch_file_path(), 'w');
    if (f == nil) then return; end
    f:write('[' .. table.concat(parts, ',') .. ']');
    f:close();
end

local function try_parse_posrandom(message)
    local expected = message:match('%[PosRandom%]%s*(%d+)%s*points');
    if (expected ~= nil) then
        batch_expected = tonumber(expected);
        batch_points   = {};
        print(string.format('[FatePos] expecting %d random points...', batch_expected));
        return;
    end

    local idx, x, y, z, rot, zone = message:match(
        'PosRandom%s*(%d+):%s*X%s*(%-?[%d%.]+)%s*Y%s*(%-?[%d%.]+)%s*Z%s*(%-?[%d%.]+)%s*Rot%s*(%-?%d+)%s*Zone%s*(%d+)');
    if (idx == nil) then return; end

    table.insert(batch_points, {
        x = tonumber(x), y = tonumber(y), z = tonumber(z), rot = tonumber(rot), zone = tonumber(zone),
    });
    write_batch_file();

    if (#batch_points >= batch_expected) then
        print(string.format('[FatePos] batch complete: %d/%d points captured.', #batch_points, batch_expected));
    end
end

ashita.events.register('text_in', 'fatepos_text_in', function (e)
    try_parse_pos_line(e.message);
    try_parse_posrandom(e.message);
end);

ashita.events.register('command', 'fatepos_command', function (e)
    local rest = e.command:match('^/fatepos%s*(.*)$');
    if (rest == nil) then return; end
    e.blocked = true;

    if (rest == 'status') then
        if (last_reading == nil) then
            print('[FatePos] No reading captured yet. Type !pos while standing where you want to survey.');
        else
            print(string.format('[FatePos] last: X %.3f  Y %.3f  Z %.3f  Rot %d  Zone %d -> %s',
                last_reading.x, last_reading.y, last_reading.z, last_reading.rot, last_reading.zone,
                live_file_path()));
        end
        return;
    end

    -- Best-effort: try to trigger the server's !pos command for you.
    -- If your Ashita build's QueueCommand signature differs, this silently
    -- does nothing - just type `!pos` manually, passive capture still works.
    pcall(function()
        AshitaCore:GetChatManager():QueueCommand(1, '!pos');
    end);
end);

ashita.events.register('load', 'fatepos_load', function ()
    print(string.format('[FatePos] loaded. Writing captures to: %s', live_file_path()));
    print('[FatePos] Stand where you want to survey, then type !pos (or /fatepos capture).');
    print('[FatePos] For a batch of random navmesh points, use !posrandom <radius> <count> [x y z].');
end);
