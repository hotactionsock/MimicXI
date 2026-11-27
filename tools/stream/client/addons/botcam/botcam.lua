--[[
* botcam - spectator camera spike for MimicXI (v0.3).
*
* Your (GM-hidden, !togglegm) character auto-follows the bot - the client's
* own /follow, so the server keeps sending everything around it and the
* client keeps drawing it - and the CAMERA is driven separately: a chase cam
* on the bot, written into the client's camera controller every frame.
*
* The controller (found with the camfind spike) holds the camera position and
* its look-at point, twice:  +0 eye A, +12 look-at A, +28 eye B, +40 look-at B
* (x, height, z - height negative upwards). Writing both pairs at present
* moves the rendered camera exactly. It is found each session by that
* fingerprint (a short freeze while the client's memory is scanned).
*
* Commands:
*   /botcam <name>        follow that bot with the chase cam
*   /botcam auto          let the director (website Spotlight / sponsors) pick the bot
*   /botcam spectator     unattended camera client: the server does everything,
*                         the game's interface is held hidden at all times
*   /botcam ui            hold the game's interface hidden / show it again
*   /botcam off           stop (the normal camera comes back)
*   /botcam cam           toggle the chase cam (off = plain /follow view)
*   /botcam spin <deg/s>  circle the bot (default mode, 8 deg/s; negative = other way)
*   /botcam mode spin|shift|chase  spin (default) | shift: the game's camera, centred on the bot
*                         chase: our own position behind it (dist/height/angle)
*   /botcam lift <n>      raise the camera and its aim point (default 1)
*   /botcam dist <n>      chase: distance behind (default 7)
*   /botcam height <n>    height above its head (default 3.5)
*   /botcam trace         5s diagnostic log -> botcam/trace.txt
*   /botcam probe         which values near the camera turn/tilt/move it -> trace.txt
*   /botcam angle <deg>   swing round the bot (0 = behind, 90 = side, 180 = front)
*   /botcam flip          if the cam ends up in FRONT of the bot at angle 0
*   /botcam mirror        if it sits off to one side and swings the wrong way
*   /botcam fp            toggle first-person (plain follow view only)
*   /botcam rescan        find the camera again (fixed routes, else a background search)
*   /botcam ptr           one-off: fixed routes from FFXiMain.dll to the camera -> trace.txt
*   /botcam orbit [left|right]        turn the game's camera round, continuously
*   /botcam orbit pan <hold> <pause>  turn in smooth pans (default 2s turn, 3s rest)
*   /botcam orbit smooth              back to continuous
*   /botcam keys arrows|numpad        which keys turn your camera
*   /botcam up|down [frames]          tilt the camera a little
*   /botcam status
--]]

addon.name    = 'botcam';
addon.author  = 'MimicXI';
addon.version = '0.3';
addon.desc    = 'Spectator camera: follows a bot and drives a chase camera on it.';

require('common');
local ffi = require('ffi');
local d3d = require('d3d8');
local C   = ffi.C;

pcall(ffi.cdef, [[
typedef struct {
    void*    BaseAddress;
    void*    AllocationBase;
    uint32_t AllocationProtect;
    size_t   RegionSize;
    uint32_t State;
    uint32_t Protect;
    uint32_t Type;
} BC_MBI;
size_t VirtualQuery(const void* lpAddress, BC_MBI* lpBuffer, size_t dwLength);
]]);

local CHECK_SEC = 0.5  -- how often the follow is checked/re-applied
local FIND_SEC  = 2.0  -- how often a missing target is searched for
local HEAD      = 1.2  -- eye height of a character (the client's own look-at uses this)
local EPS       = 0.02

local OFF = { eyeA = 0, tgtA = 12, eyeB = 28, tgtB = 40 };

local cam = {
    name    = nil,
    index   = nil,
    nextAt  = 0,
    findAt  = 0,
    warnAt  = 0,
    fp      = false,

    chase   = true,   -- memory-written camera (spin by default; /botcam cam = plain follow)
    dist    = 8.0,
    height  = 2.0,
    lift    = 0.5,     -- look this much above the bot's head
    mode    = 'spin',  -- spin | chase | shift
    spin    = 8,       -- spin: degrees per second round the bot
    theta   = nil,     -- spin: current angle (radians)
    want    = nil,     -- the camera to hold this frame {ex,eh,ez,lx,lh,lz}
    spectator = false, -- the unattended camera client (/botcam spectator in its startup script)
    hideAt  = nil,     -- spectator: when to hide the game's interface (once per session)
    hidden  = false,
    clear   = nil,     -- wall distances round the bot from the server (16, angle i = 2pi*i/16)
    clearAt = 0,
    dEff    = nil,     -- smoothed camera distance after walls
    angle   = 0,     -- degrees
    flip    = false,
    mirror  = false,

    -- Shots (spin mode): what the camera eases towards - see SHOTS.
    shot      = nil,   -- a timed shot (the server's hint, or the variety pick)
    shotUntil = 0,
    varyAt    = nil,   -- next low / high variation in a long orbit
    cur       = nil,   -- the smoothed { dist, height, spin, lift } in use
    vx = 0, vz = 0,    -- the bot's smoothed velocity (yalms/s): travelling?

    ctrl    = nil,   -- controller address
    lastT   = nil,
    s       = nil,   -- smoothed { x, h, z, yaw }
};

local function msg(text)
    print('\30\81[botcam]\30\01 ' .. text);
end

local function mem()
    return AshitaCore:GetMemoryManager();
end

local function nameAt(entity, i)
    local ok, n = pcall(entity.GetName, entity, i);
    return ok and n or nil;
end

local function findByName(name)
    local entity = mem():GetEntity();
    local want   = name:lower();
    for i = 1, 0x8FF do
        local n = nameAt(entity, i);
        if (n ~= nil and n ~= '' and n:lower() == want and entity:GetRawEntity(i) ~= nil) then
            return i;
        end
    end
    return nil;
end

local function stopFollow()
    local af = mem():GetAutoFollow();
    af:SetFollowTargetIndex(0);
    af:SetFollowTargetServerId(0);
    af:SetIsAutoRunning(0);
end

-----------------------------------------------------------------------------
-- The camera controller
-----------------------------------------------------------------------------

-- The rendered eye, from the view matrix (row vectors: t = -eye R).
local function eye()
    local dev = d3d.get_device();
    if (dev == nil) then return nil; end
    local ok, v = dev:GetTransform(C.D3DTS_VIEW);
    if (ok ~= 0 or v == nil) then return nil; end
    return -(v._41 * v._11 + v._42 * v._12 + v._43 * v._13),
           -(v._41 * v._21 + v._42 * v._22 + v._43 * v._23),
           -(v._41 * v._31 + v._42 * v._32 + v._43 * v._33);
end

local function near(a, b) return a - b <= EPS and b - a <= EPS; end

local WRITABLE = { [0x04] = true, [0x08] = true, [0x40] = true, [0x80] = true };

-- Scan for the fingerprint: eye at +0 and +28, the same look-at at +12 and +40.
local function findController()
    local ex, ey, ez = eye();
    if (ex == nil) then return nil; end

    local mbi   = ffi.new('BC_MBI');
    local addr  = 0x10000;
    local found = {};
    local t0    = os.clock();
    while (addr < 0x7FFE0000) do
        if (C.VirtualQuery(ffi.cast('void*', addr), mbi, ffi.sizeof(mbi)) == 0) then break; end
        local base = tonumber(ffi.cast('uintptr_t', mbi.BaseAddress));
        local size = tonumber(mbi.RegionSize);
        if (mbi.State == 0x1000 and WRITABLE[bit.band(mbi.Protect, 0xFF)] and bit.band(mbi.Protect, 0x100) == 0) then
            local p = ffi.cast('float*', base);
            local n = math.floor(size / 4) - 13;
            for i = 0, n do
                local f = p[i];
                if (f - ex <= EPS and ex - f <= EPS and near(p[i + 1], ey) and near(p[i + 2], ez)
                    and near(p[i + 7], ex) and near(p[i + 8], ey) and near(p[i + 9], ez)
                    and near(p[i + 3], p[i + 10]) and near(p[i + 4], p[i + 11]) and near(p[i + 5], p[i + 12])) then
                    found[#found + 1] = base + i * 4;
                end
            end
        end
        addr = base + size;
    end

    msg(string.format('camera scan: %d match(es) in %.1fs.', #found, os.clock() - t0));
    cam.matches = found;
    return found[1];
end

local TRACE = (addon.path:gsub('[/\\]$', '')) .. '/trace.txt';
local function trace(line)
    local f = io.open(TRACE, 'a');
    if (f ~= nil) then f:write(line .. string.char(10)); f:close(); end
end

local function readTriple(addr)
    local p = ffi.cast('float*', addr);
    return p[0], p[1], p[2];
end


-- Background version: the same scan spread over frames (SCAN_BYTES a frame),
-- so finding the camera never freezes the game - the normal camera shows for
-- the second or two it takes.
local SCAN_SLICE = 256 * 1024 -- bytes between clock checks
local SCAN_MS    = 5          -- search time allowed per frame (no visible hitch)
local SCAN_TAIL  = 13 * 4 -- a match reads 13 floats: slices overlap by this

local function startScan(why)
    cam.ctrl = nil;
    cam.want = nil;
    cam.scan = { addr = 0x10000, cur = nil, found = {}, t0 = os.clock(), frames = 0, why = why };
end

local function scanStep()
    local sc = cam.scan;
    local ex, ey, ez = eye();
    if (ex == nil) then return; end
    sc.frames = sc.frames + 1;

    local mbi      = ffi.new('BC_MBI');
    local deadline = os.clock() + SCAN_MS / 1000;
    local budget   = 1;
    while (os.clock() < deadline) do
        if (sc.cur == nil) then
            if (sc.addr >= 0x7FFE0000 or C.VirtualQuery(ffi.cast('void*', sc.addr), mbi, ffi.sizeof(mbi)) == 0) then
                cam.scan    = nil;
                cam.ctrl    = sc.found[1];
                cam.matches = sc.found;
                cam.s       = nil;
                cam.theta   = nil;
                if (cam.ctrl ~= nil) then
                    msg(string.format('camera found (%d match(es), %d MB searched, %.1fs over %d frames).', #sc.found, math.floor((sc.bytes or 0) / 1048576), os.clock() - sc.t0, sc.frames));
                else
                    msg('camera not found' .. (sc.why and (' ' .. sc.why) or '') .. ' - plain follow view (/botcam rescan to try again).');
                end
                return;
            end
            local base = tonumber(ffi.cast('uintptr_t', mbi.BaseAddress));
            local size = tonumber(mbi.RegionSize);
            sc.addr = base + size;
            -- (MEM_PRIVATE only: the game's own heap - not loaded files or mapped views)
            if (size > SCAN_TAIL and mbi.State == 0x1000 and mbi.Type == 0x20000 and WRITABLE[bit.band(mbi.Protect, 0xFF)] and bit.band(mbi.Protect, 0x100) == 0) then
                sc.cur = { base = base, size = size, pos = 0 };
                sc.bytes = (sc.bytes or 0) + size;
            end
        else
            local r    = sc.cur;
            local take = math.min(SCAN_SLICE, r.size - r.pos);
            -- Still there? The scan spans frames, and zoning frees game
            -- memory under it: reading a region released since it was
            -- queried was an access violation, which killed the addon (and
            -- with it the interface hiding) at 06:53 on 17 Nov.
            local live = C.VirtualQuery(ffi.cast('void*', r.base + r.pos), mbi, ffi.sizeof(mbi)) ~= 0
            if (live) then
                local b = tonumber(ffi.cast('uintptr_t', mbi.BaseAddress));
                live = mbi.State == 0x1000 and WRITABLE[bit.band(mbi.Protect, 0xFF)] and bit.band(mbi.Protect, 0x100) == 0
                    and r.base + r.pos + take <= b + tonumber(mbi.RegionSize);
            end
            if (not live) then
                sc.cur = nil; -- (gone or changed: on to the next region)
                goto continue;
            end
            local p    = ffi.cast('float*', r.base + r.pos);
            local n    = math.floor(take / 4) - 13;
            for i = 0, n do
                local f = p[i];
                if (f - ex <= EPS and ex - f <= EPS and near(p[i + 1], ey) and near(p[i + 2], ez)
                    and near(p[i + 7], ex) and near(p[i + 8], ey) and near(p[i + 9], ez)
                    and near(p[i + 3], p[i + 10]) and near(p[i + 4], p[i + 11]) and near(p[i + 5], p[i + 12])) then
                    sc.found[#sc.found + 1] = r.base + r.pos + i * 4;
                end
            end
            -- Every search so far has found exactly one: stop at the first
            -- (the rest of memory took most of the time).
            if (#sc.found > 0) then
                sc.addr = 0x7FFE0000;
                sc.cur  = nil;
            elseif (r.pos + take >= r.size) then
                sc.cur = nil;
            else
                r.pos = r.pos + take - SCAN_TAIL; -- (overlap: no match straddles slices)
            end
        end
        ::continue::
    end
end

-----------------------------------------------------------------------------
-- /botcam ptr: look for a fixed route from FFXiMain.dll to the camera, so it
-- can be found instantly. Level 1: a dword in the module pointing up to
-- PTR_RANGE bytes below the camera block. Level 2: a module dword pointing
-- just below a heap dword that points just below the camera block. Run it in
-- two sessions (or two zones): the route found both times is the real one.
-----------------------------------------------------------------------------

pcall(ffi.cdef, [[ void* GetModuleHandleA(const char* name); ]]);

local PTR_RANGE = 0x1000

local function moduleRange(name)
    local h = C.GetModuleHandleA(name);
    if (h == nil) then return nil; end
    local base   = tonumber(ffi.cast('uintptr_t', h));
    local lfanew = ffi.cast('uint32_t*', base + 0x3C)[0];
    local size   = ffi.cast('uint32_t*', base + lfanew + 0x50)[0];
    return base, tonumber(size);
end

local function findPointers()
    local target = cam.ctrl;
    local mbase, msize = moduleRange('FFXiMain.dll');
    if (mbase == nil) then msg('FFXiMain.dll not found.'); return; end
    local t0 = os.clock();
    local L  = { '==== ptr ' .. os.date('%H:%M:%S') .. string.format(' camera block 0x%08X  FFXiMain 0x%08X size 0x%X', target, mbase, msize) };

    local mbi = ffi.new('BC_MBI');
    local function eachRegion(lo, hi, fn)
        local addr = lo;
        while (addr < hi) do
            if (C.VirtualQuery(ffi.cast('void*', addr), mbi, ffi.sizeof(mbi)) == 0) then break; end
            local base = tonumber(ffi.cast('uintptr_t', mbi.BaseAddress));
            local size = tonumber(mbi.RegionSize);
            local prot = bit.band(mbi.Protect, 0xFF);
            if (mbi.State == 0x1000 and prot ~= 0x01 and prot ~= 0 and bit.band(mbi.Protect, 0x100) == 0) then
                local b = math.max(base, lo);
                local e = math.min(base + size, hi);
                if (e > b) then fn(b, e); end
            end
            addr = base + size;
        end
    end

    local lo, hi = target - PTR_RANGE, target;

    -- Level 1: in the module.
    local n1 = 0;
    eachRegion(mbase, mbase + msize, function (b, e)
        local p = ffi.cast('uint32_t*', b);
        for i = 0, math.floor((e - b) / 4) - 1 do
            local v = p[i];
            if (v >= lo and v <= hi) then
                n1 = n1 + 1;
                if (n1 <= 50) then
                    L[#L + 1] = string.format('L1  [FFXiMain+0x%X] + 0x%X', b + i * 4 - mbase, target - v);
                end
            end
        end
    end);

    -- Level 2: heap dwords pointing just below the block...
    local heap = {};
    eachRegion(0x10000, 0x7FFE0000, function (b, e)
        if ((b >= mbase and b < mbase + msize) or #heap >= 400) then return; end
        local p = ffi.cast('uint32_t*', b);
        for i = 0, math.floor((e - b) / 4) - 1 do
            local v = p[i];
            if (v >= lo and v <= hi) then
                heap[#heap + 1] = { at = b + i * 4, v = v };
                if (#heap >= 400) then break; end
            end
        end
    end);

    -- ...and module dwords pointing just below one of those.
    local buckets = {};
    for _, h in ipairs(heap) do
        for k = math.floor((h.at - PTR_RANGE) / PTR_RANGE), math.floor(h.at / PTR_RANGE) do
            buckets[k] = buckets[k] or {};
            table.insert(buckets[k], h);
        end
    end
    local n2 = 0;
    eachRegion(mbase, mbase + msize, function (b, e)
        local p = ffi.cast('uint32_t*', b);
        for i = 0, math.floor((e - b) / 4) - 1 do
            local v  = p[i];
            local bk = buckets[math.floor(v / PTR_RANGE)];
            if (bk ~= nil) then
                for _, h in ipairs(bk) do
                    if (v <= h.at and h.at - v <= PTR_RANGE) then
                        n2 = n2 + 1;
                        if (n2 <= 120) then
                            L[#L + 1] = string.format('L2  [[FFXiMain+0x%X] + 0x%X] + 0x%X', b + i * 4 - mbase, h.at - v, target - h.v);
                        end
                    end
                end
            end
        end
    end);

    L[#L + 1] = string.format('%d level-1, %d heap refs, %d level-2 routes (%.1fs)', n1, #heap, n2, os.clock() - t0);
    trace(table.concat(L, string.char(10)));
    msg(string.format('ptr: %d level-1, %d level-2 routes - written to %s', n1, n2, TRACE));
end


-----------------------------------------------------------------------------
-- Instant: fixed routes from FFXiMain.dll to the camera block (found with
-- /botcam ptr - the four direct references). Each is checked before use; the
-- background scan is only the fallback.
-----------------------------------------------------------------------------

local ROUTES = {
    -- The client patched on 2026-11-24 (FFXiMain.dll grew): the late-data
    -- block moved +0x33C98 (the interface switch went 0x5EEE0C -> 0x622AA4),
    -- so these two shifted first; the pre-patch routes are kept below. A
    -- route that doesn't check out is skipped (the scan finds the camera).
    { off = 0x622BC4, add = 0x990 },
    { off = 0x65DCBC, add = 0xC54 },
    { off = 0x45694C, add = 0xC4 },
    { off = 0x456DAC, add = 0x44 },
    { off = 0x5EEF2C, add = 0x990 },
    { off = 0x62A024, add = 0xC54 },
};

local function readable(addr, len)
    local mbi = ffi.new('BC_MBI');
    if (C.VirtualQuery(ffi.cast('void*', addr), mbi, ffi.sizeof(mbi)) == 0) then return false; end
    local base = tonumber(ffi.cast('uintptr_t', mbi.BaseAddress));
    local prot = bit.band(mbi.Protect, 0xFF);
    return mbi.State == 0x1000 and prot ~= 0 and prot ~= 0x01 and bit.band(mbi.Protect, 0x100) == 0
        and addr + len <= base + tonumber(mbi.RegionSize);
end

-- Does this look like the live camera block? (both copies agree, and it is
-- where the view is rendered from - checked with the game's camera in charge)
local function looksLikeCamera(a)
    if (not readable(a, 13 * 4)) then return false; end
    local ex, ey, ez = eye();
    if (ex == nil) then return false; end
    local p = ffi.cast('float*', a);
    return math.abs(p[0] - ex) < 0.5 and math.abs(p[1] - ey) < 0.5 and math.abs(p[2] - ez) < 0.5
        and math.abs(p[0] - p[7]) < 0.5 and math.abs(p[1] - p[8]) < 0.5 and math.abs(p[2] - p[9]) < 0.5
        and math.abs(p[3] - p[10]) < 0.5 and math.abs(p[4] - p[11]) < 0.5 and math.abs(p[5] - p[12]) < 0.5;
end

local function viaRoutes()
    local mbase = moduleRange('FFXiMain.dll');
    if (mbase == nil) then return nil; end
    local tried = {};
    for i, r in ipairs(ROUTES) do
        local slot = mbase + r.off;
        local ok, a = pcall(function ()
            if (not readable(slot, 4)) then return nil; end
            local ptr = ffi.cast('uint32_t*', slot)[0];
            if (ptr < 0x10000 or ptr >= 0x7FFE0000) then return nil; end
            local addr = ptr + r.add;
            return looksLikeCamera(addr) and addr or nil;
        end);
        if (ok and a ~= nil) then
            return a, i, tried;
        end
        tried[#tried + 1] = i;
    end
    return nil, nil, tried;
end

-- Find the camera: the routes first (instant), else the background scan.
local function findCamera(why)
    cam.ctrl = nil;
    cam.want = nil;
    local a, i, tried = viaRoutes();
    if (a ~= nil) then
        cam.ctrl  = a;
        cam.s     = nil;
        cam.theta = nil;
        msg(string.format('camera found instantly (route %d).', i));
        trace(string.format('==== route %s %d ok (FFXiMain+0x%X +0x%X -> 0x%08X)%s', os.date('%H:%M:%S'), i, ROUTES[i].off, ROUTES[i].add, a,
            (#tried > 0) and (' after routes ' .. table.concat(tried, ',') .. ' failed') or ''));
        return;
    end
    trace(string.format('==== route %s all failed - scanning%s', os.date('%H:%M:%S'), why and (' (' .. why .. ')') or ''));
    msg('no fixed route worked - searching in the background...');
    startScan(why);
end

local function writeTriple(addr, x, h, z)
    local p = ffi.cast('float*', addr);
    p[0], p[1], p[2] = x, h, z;
end

-- Still the controller? (its two eyes agree - we write both, the game too)
local function ctrlValid(a)
    local ok, good = pcall(function ()
        local p = ffi.cast('float*', a);
        return math.abs(p[0] - p[7]) < 0.5 and math.abs(p[1] - p[8]) < 0.5 and math.abs(p[2] - p[9]) < 0.5;
    end);
    return ok and good;
end

local function angleDiff(a, b)
    local d = (a - b) % (2 * math.pi);
    if (d > math.pi) then d = d - 2 * math.pi; end
    return d;
end

-- Shots for the spin camera. orbit is the usual (its values: /botcam dist,
-- height, spin); the others are eased into and back out of:
--   wide   pulled back and up - a fight starting (server: BOTCAMSHOT:wide),
--          and each new bot (where are we?)
--   close  in tight, turning faster - a weapon skill, a level, a win (BOTCAMSHOT:close)
--   trail  behind the bot, the way it's going - travelling, not fighting
--   low / high  now and then in a long orbit, for variety
-- sec: how long a timed shot holds; ease: how fast it's reached (per second).
local SHOTS = {
    wide  = { dist = 14,  height = 5.5,  spin = 4,  lift = 0.2, sec = 8,  ease = 1.2 },
    close = { dist = 4.2, height = 0.6,  spin = 18, lift = 0.6, sec = 5,  ease = 2.5 },
    trail = { dist = 7.5, height = 2.6,  spin = 0,  lift = 0.8,           ease = 1.0 },
    low   = { dist = 6,   height = -0.3, spin = 6,  lift = 1.3, sec = 10, ease = 0.8 },
    high  = { dist = 10,  height = 6.5,  spin = 5,  lift = 0.0, sec = 10, ease = 0.8 },
};
local VARY_MIN, VARY_MAX = 35, 60   -- seconds of plain orbit between variations
local TRAVEL_SPEED      = 2.0       -- yalms/s: faster than this (and not fighting) = travelling

local function startShot(kind)
    local sh = SHOTS[kind];
    if (sh == nil or sh.sec == nil) then return; end
    cam.shot, cam.shotUntil = kind, os.clock() + sh.sec;
end

-- The shot to hold now, and its values.
local function pickShot(entity, idx, now)
    if (cam.shot ~= nil and now < cam.shotUntil) then
        return cam.shot, SHOTS[cam.shot];
    end
    cam.shot = nil;

    local fighting = entity:GetStatus(idx) == 1;
    local speed = math.sqrt(cam.vx * cam.vx + cam.vz * cam.vz);
    if (not fighting and speed > TRAVEL_SPEED) then
        cam.varyAt = nil;
        return 'trail', SHOTS.trail;
    end

    if (cam.spectator and not fighting) then
        if (cam.varyAt == nil) then
            cam.varyAt = now + math.random(VARY_MIN, VARY_MAX);
        elseif (now >= cam.varyAt) then
            cam.varyAt = nil;
            startShot(math.random() < 0.5 and 'low' or 'high');
            return cam.shot, SHOTS[cam.shot];
        end
    end
    return 'orbit', { dist = cam.dist, height = cam.height, spin = cam.spin, lift = cam.lift, ease = 1.0 };
end

local function driveCamera(entity, idx)
    if (cam.ctrl == nil) then
        return;
    end

    local now = os.clock();
    local dt  = cam.lastT and math.min(now - cam.lastT, 0.25) or 0;
    cam.lastT = now;

    -- Ashita: X, Y ground plane, Z height (negative up). Controller: (x, height, z).
    local tx  = entity:GetLocalPositionX(idx);
    local tz  = entity:GetLocalPositionY(idx);
    local th  = entity:GetLocalPositionZ(idx) - HEAD;
    local yaw = entity:GetLocalPositionYaw(idx);

    local s = cam.s;
    if (s == nil or dt == 0 or math.abs(tx - s.x) + math.abs(tz - s.z) > 30) then
        s = { x = tx, h = th, z = tz, yaw = yaw };
        cam.s = s;
    else
        local kp = 1 - math.exp(-dt * 6);   -- position catch-up
        local ky = 1 - math.exp(-dt * 2.5); -- swing catch-up (slower: no whip)
        local kv = 1 - math.exp(-dt * 1.5); -- velocity: steady, not every step
        cam.vx = cam.vx + ((tx - s.x) / dt - cam.vx) * kv;
        cam.vz = cam.vz + ((tz - s.z) / dt - cam.vz) * kv;
        s.x   = s.x + (tx - s.x) * kp;
        s.h   = s.h + (th - s.h) * kp;
        s.z   = s.z + (tz - s.z) * kp;
        s.yaw = s.yaw + angleDiff(yaw, s.yaw) * ky;
    end

    local ex, eh, ez, gx, gh, gz, qx, qh, qz;
    gx, gh, gz = readTriple(cam.ctrl + OFF.eyeA); -- the game's camera this frame
    qx, qh, qz = readTriple(cam.ctrl + OFF.tgtA);

    -- Where the camera should look: the bot's head, lifted.
    local lx, lh, lz = s.x, s.h - cam.lift, s.z;

    if (cam.mode == 'spin') then
        -- The shot (SHOTS): its distance, height, turn and look-at lift,
        -- eased into so a change of shot is a move, not a cut.
        local kind, sh = pickShot(entity, idx, now);
        local c0 = cam.cur;
        if (c0 == nil) then
            c0 = { dist = sh.dist, height = sh.height, spin = sh.spin, lift = sh.lift };
            cam.cur = c0;
        else
            local k = 1 - math.exp(-dt * (sh.ease or 1));
            c0.dist   = c0.dist   + (sh.dist   - c0.dist)   * k;
            c0.height = c0.height + (sh.height - c0.height) * k;
            c0.spin   = c0.spin   + (sh.spin   - c0.spin)   * k;
            c0.lift   = c0.lift   + (sh.lift   - c0.lift)   * k;
        end
        lh = s.h - c0.lift;

        -- Circle the bot at dist / height, turning spin degrees a second -
        -- or, trailing, swing round behind the way it's going.
        if (cam.theta == nil) then
            local gx0, _, gz0 = readTriple(cam.ctrl + OFF.eyeA);
            cam.theta = math.atan2(gz0 - lz, gx0 - lx); -- start where the game's camera is
        end
        if (kind == 'trail') then
            local behind = math.atan2(-cam.vz, -cam.vx);
            cam.theta = cam.theta + angleDiff(behind, cam.theta) * (1 - math.exp(-dt * 0.8));
        else
            cam.theta = cam.theta + math.rad(c0.spin) * dt;
        end

        -- Walls: the server's clear distance in this direction (interpolated
        -- between its 16), less a margin; in fast, out slowly. The height
        -- scales with the distance, staying on the ray the server tested.
        local want = c0.dist;
        local c = cam.clear;
        if (c ~= nil and os.clock() - cam.clearAt < 3) then
            local n  = #c;
            local t  = (cam.theta % (2 * math.pi)) / (2 * math.pi) * n;
            local i0 = math.floor(t);
            local a  = c[(i0 % n) + 1];
            local b  = c[((i0 + 1) % n) + 1];
            local wall = math.min(a, b); -- (the nearer of the two directions either side: safest)
            if (wall < c0.dist) then
                want = math.max(1.0, wall - 0.6);
            end
        end
        if (cam.dEff == nil) then
            cam.dEff = want;
        else
            local k = 1 - math.exp(-dt * ((want < cam.dEff) and 12 or 1.5));
            cam.dEff = cam.dEff + (want - cam.dEff) * k;
        end
        local d = cam.dEff;
        ex = lx + math.cos(cam.theta) * d;
        ez = lz + math.sin(cam.theta) * d;
        eh = lh - c0.height * (d / math.max(c0.dist, 0.1));
    elseif (cam.mode == 'shift') then
        -- Slide the game's own camera (its angle, distance, collision) across
        -- so it centres on the bot instead of on your following character:
        -- eye and look-at moved together, as the rig test showed holds.
        ex, eh, ez = gx + (lx - qx), gh + (lh - qh), gz + (lz - qz);
    else
        -- Chase: our own position behind the bot (did not hold in the trace).
        local a  = s.yaw + math.rad(cam.angle);
        local fx = math.cos(a);
        local fz = -math.sin(a);
        if (cam.mirror) then fz = -fz; end
        if (cam.flip) then fx, fz = -fx, -fz; end
        ex = lx - fx * cam.dist;
        ez = lz - fz * cam.dist;
        eh = lh - cam.height;
    end

    if (cam.traceUntil ~= nil) then
        if (now > cam.traceUntil) then
            cam.traceUntil = nil;
            msg('trace written to ' .. TRACE);
        elseif (now >= (cam.traceNext or 0)) then
            cam.traceNext = now + 0.1;
            local rx, rh, rz = eye();
            local dev = d3d.get_device();
            local okV, v = dev:GetTransform(C.D3DTS_VIEW);
            local me  = mem():GetParty():GetMemberTargetIndex(0);
            local bx, bh, bz = readTriple(cam.ctrl + OFF.eyeB);
            trace(string.format('%.2f %s bot(%.2f %.2f %.2f yaw %.2f) self(%.2f %.2f %.2f) | game eyeA(%.2f %.2f %.2f) tgtA(%.2f %.2f %.2f) eyeB(%.2f %.2f %.2f) | write eye(%.2f %.2f %.2f) tgt(%.2f %.2f %.2f) | rendered(%.2f %.2f %.2f) fwd(%.3f %.3f %.3f)',
                now, cam.mode, tx, th, tz, yaw,
                entity:GetLocalPositionX(me), entity:GetLocalPositionZ(me) - HEAD, entity:GetLocalPositionY(me),
                gx, gh, gz, qx, qh, qz, bx, bh, bz, ex, eh, ez, lx, lh, lz, rx or 0, rh or 0, rz or 0,
                okV == 0 and v._13 or 0, okV == 0 and v._23 or 0, okV == 0 and v._33 or 0));
        end
    end

    -- Written now (end of frame) AND again at the next beginscene - after the
    -- game's own camera update, before drawing (camfind auto probe: only
    -- eye A / look-at A drive the view, and only when held past the update).
    cam.want = { ex, eh, ez, lx, lh, lz };
    writeTriple(cam.ctrl + OFF.eyeA, ex, eh, ez);
    writeTriple(cam.ctrl + OFF.tgtA, lx, lh, lz);
end

-----------------------------------------------------------------------------

local function followCheck(entity, now)
    local idx = cam.index;
    if (idx == nil or entity:GetRawEntity(idx) == nil or (nameAt(entity, idx) or ''):lower() ~= cam.name:lower()) then
        idx = nil;
        if (now >= cam.findAt) then
            cam.findAt = now + FIND_SEC;
            idx = findByName(cam.name);
        end
        cam.index = idx;
        cam.s     = nil;
        if (idx == nil) then
            if (now >= cam.warnAt) then
                cam.warnAt = now + 15;
                msg(cam.name .. ' is not in range - waiting (!goto to follow a zone change).');
            end
            return;
        end
    end

    local af  = mem():GetAutoFollow();
    local sid = entity:GetServerId(idx);
    -- Re-asserted every check, not only when it looks dropped: a gear swap
    -- rebuilds the bot's model and cancels the follow while these fields
    -- still read as set. (The server also puts us back beside the bot if we
    -- fall 20 yalms behind - scripts/globals/botcam.lua.)
    af:SetFollowTargetIndex(idx);
    af:SetFollowTargetServerId(sid);
    af:SetIsAutoRunning(1);
    if (cam.fp and not cam.chase and af:GetIsFirstPersonCamera() == 0) then
        af:SetIsFirstPersonCamera(1);
    end

    -- After a zone change (the controller may be reallocated): ONE scan, a
    -- few seconds after zoning in, with the game's own camera in charge.
    if (cam.chase and cam.rescanAt ~= nil and now >= cam.rescanAt) then
        cam.rescanAt = nil;
        findCamera('after zoning');
    end
end


-----------------------------------------------------------------------------
-- Probe: which float near the controller turns / tilts / moves the camera?
-- Each sane-looking float in [ctrl-64, ctrl+192) gets +PROBE_DELTA for
-- PROBE_FRAMES frames (written at begin and present), then is put back; the
-- rendered camera's heading, pitch and position are compared with before.
-----------------------------------------------------------------------------

local PROBE_DELTA  = 0.4
local PROBE_FRAMES = 25

local function viewInfo()
    local dev = d3d.get_device();
    local ok, v = dev:GetTransform(C.D3DTS_VIEW);
    if (ok ~= 0 or v == nil) then return nil; end
    local ex, eh, ez = eye();
    local fx, fh, fz = v._13, v._23, v._33;
    return { x = ex, h = eh, z = ez, heading = math.atan2(fz, fx), pitch = math.asin(math.max(-1, math.min(1, fh))) };
end

local function probeWrite()
    local p = cam.probe;
    if (p == nil or p.cur == nil or p.frame < 0 or p.frame >= PROBE_FRAMES) then return; end
    pcall(function () ffi.cast('float*', p.cur.addr)[0] = p.cur.orig + PROBE_DELTA; end);
end

local function probeStep()
    local p = cam.probe;
    if (p.cur ~= nil) then
        local vi = viewInfo();
        if (vi ~= nil and p.frame >= 8 and p.frame < PROBE_FRAMES) then
            local c = p.cur;
            c.dHead  = math.max(c.dHead, math.abs(angleDiff(vi.heading, c.before.heading)));
            c.dPitch = math.max(c.dPitch, math.abs(vi.pitch - c.before.pitch));
            c.dPos   = math.max(c.dPos, math.sqrt((vi.x - c.before.x)^2 + (vi.h - c.before.h)^2 + (vi.z - c.before.z)^2));
        end
        probeWrite();
        p.frame = p.frame + 1;
        if (p.frame == PROBE_FRAMES) then
            pcall(function () ffi.cast('float*', p.cur.addr)[0] = p.cur.orig; end);
        end
        if (p.frame >= PROBE_FRAMES + 12) then
            p.done[#p.done + 1] = p.cur;
            p.cur = nil;
        end
        return;
    end

    local off = table.remove(p.queue, 1);
    if (off == nil) then
        cam.probe = nil;
        table.sort(p.done, function (a, b) return (a.dHead + a.dPitch + a.dPos) > (b.dHead + b.dPitch + b.dPos); end);
        local L = { '==== probe ' .. os.date('%H:%M:%S') .. string.format(' ctrl 0x%08X delta %.2f', p.ctrl, PROBE_DELTA) };
        for _, c in ipairs(p.done) do
            L[#L + 1] = string.format('ctrl%+5d  value %10.4f  heading %.3f  pitch %.3f  move %.3f', c.off, c.orig, c.dHead, c.dPitch, c.dPos);
        end
        trace(table.concat(L, string.char(10)));
        msg('probe done - results in ' .. TRACE);
        return;
    end

    local addr = p.ctrl + off;
    local ok, v = pcall(function () return ffi.cast('float*', addr)[0]; end);
    local a = ok and math.abs(v) or 0;
    if (not ok or v ~= v or a < 0.001 or a > 5000) then
        return; -- not a plausible float (pointer, flag, empty): skip
    end
    local vi = viewInfo();
    if (vi == nil) then table.insert(p.queue, 1, off); return; end
    p.cur   = { off = off, addr = addr, orig = v, before = vi, dHead = 0, dPitch = 0, dPos = 0 };
    p.frame = -1;
end

-- The spectator runs unattended: when this file changes on disk (an update),
-- it reloads itself - nobody needs to be at the machine to type /addon reload.
local SELF_FILE   = (addon.path:gsub('[/\\]$', '')) .. '/botcam.lua';
local RESUME_FILE = (addon.path:gsub('[/\\]$', '')) .. '/resume.txt'; -- (read back at the end of the file)
local function readSelf()
    local f = io.open(SELF_FILE, 'rb');
    if (f == nil) then return nil; end
    local text = f:read('*a');
    f:close();
    return text;
end
local selfText, selfCheckAt = readSelf(), 0;

ashita.events.register('d3d_present', 'botcam_selfreload', function ()
    local now = os.clock();
    if (not cam.spectator or now < selfCheckAt) then return; end
    selfCheckAt = now + 10;
    local text = readSelf();
    if (text ~= nil and selfText ~= nil and text ~= selfText) then
        selfText = text;
        msg('botcam.lua changed - reloading.');
        -- (what the reload would lose: spectator mode, and the bot on camera -
        -- read back at the end of this file)
        local f = io.open(RESUME_FILE, 'wb');
        if (f ~= nil) then
            f:write(string.format('%d\n%s\n', os.time(), cam.name or ''));
            f:close();
        end
        AshitaCore:GetChatManager():QueueCommand(-1, '/addon reload botcam');
    end
end);

ashita.events.register('d3d_beginscene', 'botcam_begin', function (isBackBuffer)
    if (cam.probe ~= nil and isBackBuffer) then
        probeWrite();
    end
    local w = cam.want;
    if (isBackBuffer and w ~= nil and cam.ctrl ~= nil and cam.chase and cam.name ~= nil) then
        pcall(function ()
            writeTriple(cam.ctrl + OFF.eyeA, w[1], w[2], w[3]);
            writeTriple(cam.ctrl + OFF.tgtA, w[4], w[5], w[6]);
        end);
    end
end);


-----------------------------------------------------------------------------
-- Orbit: the game's own camera, turned the way a player turns it - by
-- holding its camera-rotate key (pulsed: speed = share of frames held).
-- The memory-written camera (above) did not hold, so this is the default.
-----------------------------------------------------------------------------

local KEYS = {
    arrows = { left = 0xCB, right = 0xCD, up = 0xC8, down = 0xD0 }, -- DIK_LEFT/RIGHT/UP/DOWN
    numpad = { left = 0x4B, right = 0x4D, up = 0x48, down = 0x50 }, -- DIK_NUMPAD4/6/8/2
};

local orbit = {
    on      = false,
    hold    = 0,        -- 0 = hold continuously; else seconds held per pan
    pause   = 0,        -- seconds between pans
    dir     = 'right',
    keys    = 'arrows',
    acc     = 0,
    tilt    = nil,      -- 'up' | 'down' for a short tilt
    tiltLeft = 0,       -- frames of tilt left
};

local scrollTap = 0; -- frames left holding Scroll Lock (hides the game's interface)

ashita.events.register('key_state', 'botcam_keys', function (e)
    if (scrollTap > 0) then
        scrollTap = scrollTap - 1;
        ffi.cast('uint8_t*', e.data_raw)[0x46] = 0x80; -- DIK_SCROLL
    end
    if (not orbit.on and orbit.tiltLeft <= 0) then
        return;
    end
    local keys = ffi.cast('uint8_t*', e.data_raw);
    local set  = KEYS[orbit.keys];

    if (orbit.on) then
        -- Never pulsed per frame (that was the stutter): the key is either
        -- held through a whole pan or released through a whole pause.
        local held = true;
        if (orbit.hold > 0) then
            local cycle = orbit.hold + orbit.pause;
            held = (os.clock() - orbit.t0) % cycle < orbit.hold;
        end
        if (held) then
            keys[set[orbit.dir]] = 0x80;
        end
    end

    if (orbit.tiltLeft > 0) then
        orbit.tiltLeft = orbit.tiltLeft - 1;
        keys[set[orbit.tilt]] = 0x80;
    end
end);


-----------------------------------------------------------------------------
-- /botcam uifind: where does the game keep "interface hidden"? Snapshots of
-- FFXiMain.dll's writable memory with the interface shown, hidden, shown,
-- hidden (Scroll Lock between them); the bytes that flip in step every time
-- are written to trace.txt. Then /botcam uitest <n> writes candidate n's
-- "hidden" value / "shown" value to check it.
-----------------------------------------------------------------------------

local uf = nil

-- The game's own "interface hidden" switch (found with /botcam uifind: 0 =
-- shown, 1 = hidden - what Scroll Lock toggles). Held at 1 every frame in
-- spectator mode, so nothing - zoning, cutscenes - brings the interface back.
local UI_HIDDEN_OFF = 0x622AA4; -- (0x5EEE0C before the 2026-11-24 client patch; /botcam uifind 08:26 on 25 Nov)
local uiHiddenAddr  = nil;

function holdUiHidden()
    if (uiHiddenAddr == nil) then
        local mbase = moduleRange('FFXiMain.dll');
        if (mbase == nil) then return; end
        uiHiddenAddr = mbase + UI_HIDDEN_OFF;
    end
    local p = ffi.cast('uint8_t*', uiHiddenAddr);
    if (p[0] ~= 1) then
        p[0] = 1;
    end
end

local function showUi()
    if (uiHiddenAddr ~= nil) then
        ffi.cast('uint8_t*', uiHiddenAddr)[0] = 0;
    end
end

local function moduleWritable()
    local mbase, msize = moduleRange('FFXiMain.dll');
    local spans = {};
    if (mbase == nil) then return spans; end
    local mbi  = ffi.new('BC_MBI');
    local addr = mbase;
    while (addr < mbase + msize) do
        if (C.VirtualQuery(ffi.cast('void*', addr), mbi, ffi.sizeof(mbi)) == 0) then break; end
        local base = tonumber(ffi.cast('uintptr_t', mbi.BaseAddress));
        local size = tonumber(mbi.RegionSize);
        if (mbi.State == 0x1000 and WRITABLE[bit.band(mbi.Protect, 0xFF)] and bit.band(mbi.Protect, 0x100) == 0) then
            local b = math.max(base, mbase);
            local e = math.min(base + size, mbase + msize);
            if (e > b) then spans[#spans + 1] = { base = b, size = e - b }; end
        end
        addr = base + size;
    end
    return spans, mbase;
end

local function snapshot(spans)
    local snap = {};
    for i, sp in ipairs(spans) do
        local buf = ffi.new('uint8_t[?]', sp.size);
        ffi.copy(buf, ffi.cast('void*', sp.base), sp.size);
        snap[i] = buf;
    end
    return snap;
end

local function uifindStep()
    local now = os.clock();
    if (now < uf.at) then return; end
    if (#uf.snaps < 4) then
        uf.snaps[#uf.snaps + 1] = snapshot(uf.spans);
        if (#uf.snaps < 4) then
            scrollTap = 3;      -- toggle, then wait for the game to redraw
            uf.at = now + 1.2;
        else
            uf.at = now;
        end
        return;
    end

    -- shown, hidden, shown, hidden: s1 == s3, s2 == s4, s1 ~= s2.
    local L = { '==== uifind ' .. os.date('%H:%M:%S') .. string.format(' FFXiMain 0x%08X', uf.mbase) };
    local found = {};
    local s1, s2, s3, s4 = uf.snaps[1], uf.snaps[2], uf.snaps[3], uf.snaps[4];
    for i, sp in ipairs(uf.spans) do
        local a, b, c, d = s1[i], s2[i], s3[i], s4[i];
        for k = 0, sp.size - 1 do
            local va, vb = a[k], b[k];
            if (va ~= vb and va == c[k] and vb == d[k]) then
                found[#found + 1] = { addr = sp.base + k, shown = va, hidden = vb };
                if (#found >= 200) then break; end
            end
        end
        if (#found >= 200) then break; end
    end
    cam.uiCands = found;
    for n, f in ipairs(found) do
        L[#L + 1] = string.format('%3d  FFXiMain+0x%X (0x%08X)  shown %d  hidden %d', n, f.addr - uf.mbase, f.addr, f.shown, f.hidden);
    end
    L[#L + 1] = string.format('%d candidate byte(s)', #found);
    trace(table.concat(L, string.char(10)));
    msg(string.format('uifind: %d candidate(s) - in %s. The interface is hidden now. Next: /botcam uitest 1', #found, TRACE));
    uf = nil;
end

local inZoneSince = nil -- when the character last finished arriving in a zone

ashita.events.register('d3d_present', 'botcam_uifind', function ()
    -- Every frame, with or without a bot to watch - but ONLY once the
    -- character is in a zone and settled: forced during the login screens or
    -- a zone load, the byte kept the client from ever entering the zone (it
    -- sat in the lobby while the server's pending session timed out).
    if (cam.spectator or cam.uiHold) then
        local ok, inGame = pcall(function ()
            local me = mem():GetParty():GetMemberTargetIndex(0);
            local e  = mem():GetEntity();
            return me ~= nil and me ~= 0 and e:GetRawEntity(me) ~= nil and e:GetServerId(me) ~= 0;
        end);
        if (ok and inGame) then
            inZoneSince = inZoneSince or os.clock();
            if (os.clock() - inZoneSince >= 2) then
                pcall(holdUiHidden);
            end
        else
            inZoneSince = nil; -- (logging in, or zoning)
        end
    end
    if (uf ~= nil) then
        local ok, err = pcall(uifindStep);
        if (not ok) then uf = nil; msg('uifind error: ' .. tostring(err)); end
    end
end);

ashita.events.register('d3d_present', 'botcam_present', function ()
    if (cam.scan ~= nil) then
        local ok, err = pcall(scanStep);
        if (not ok) then
            cam.scan = nil;
            msg('scan error: ' .. tostring(err));
        end
    end
    if (cam.probe ~= nil) then
        local ok, err = pcall(probeStep);
        if (not ok) then
            cam.probe = nil;
            msg('probe error: ' .. tostring(err));
        end
        return;
    end
    if (cam.name == nil) then
        return;
    end

    local entity = mem():GetEntity();
    local me     = mem():GetParty():GetMemberTargetIndex(0);
    local now = os.clock();
    if (me == nil or me == 0 or entity:GetRawEntity(me) == nil) then
        if (cam.ctrl ~= nil) then
            cam.ctrl = nil; -- zoning: scan again once we're in
        end
        cam.zoning = true;
        return;
    end
    if (cam.zoning) then
        cam.zoning   = false;
        cam.rescanAt = now + 4;
        -- (the interface is held hidden every frame - holdUiHidden)
    end

    if (now >= cam.nextAt) then
        cam.nextAt = now + CHECK_SEC;
        followCheck(entity, now);
    end

    if (cam.chase and cam.index ~= nil and entity:GetRawEntity(cam.index) ~= nil) then
        local ok, err = pcall(driveCamera, entity, cam.index);
        if (not ok) then
            cam.ctrl = nil;
            msg('camera error: ' .. tostring(err) .. ' - plain follow view (/botcam rescan).');
        end
    end
end);


-- A GM command to the server, sent the way typing it in chat does (the
-- '/say !...' form never arrived - another addon's chat handling, most likely).
local function serverCommand(text)
    if (cam.spectator) then
        return; -- (the server sets the spectator up itself - botcam.onGameIn)
    end
    AshitaCore:GetChatManager():QueueCommand(1, text);
    msg('sent: ' .. text);
end

-- The server side (scripts/globals/botcam.lua via !botcam): wall distances
-- round the bot, and following it from zone to zone.
function tellServer()
    if (cam.name == nil) then return; end
    local name = cam.name;
    local entity = mem():GetEntity();
    if (cam.index ~= nil) then
        name = nameAt(entity, cam.index) or name;
    else
        name = name:sub(1, 1):upper() .. name:sub(2):lower();
    end
    serverCommand(string.format('!botcam %s %.1f %.1f %.1f', name, cam.dist, cam.height, cam.lift));
end

-- Start following a bot (the camera finds it in range, else waits).
-- tell: register with the server (/botcam <name>); the director's own
-- switches (BOTCAMSET) don't need it.
local function followBot(name, tell)
    cam.name   = name;
    cam.index  = findByName(name);
    cam.nextAt = 0;
    cam.warnAt = 0;
    cam.s      = nil;
    cam.dEff   = nil;
    cam.clear  = nil;
    cam.theta  = nil;
    if (tell) then
        tellServer();
    end
    if (cam.chase and cam.ctrl == nil and cam.scan == nil) then
        findCamera();
    end
    msg(cam.index and ('following ' .. name .. '.') or (name .. ' not in range yet - waiting.'));
end

-- From the server: "BOTCAM:d1,d2,..." wall distances, "BOTCAMSET:Name" the
-- director's pick - used, never shown.
ashita.events.register('text_in', 'botcam_text_in', function (e)
    local m = e.message;
    if (m == nil) then return; end
    local pick = m:match('BOTCAMSET:([%a]+)');
    if (pick ~= nil) then
        e.blocked = true;
        -- Only the spectator character is sent these (scripts/globals/
        -- botcam.lua): spectator mode, even if "/botcam spectator" in its
        -- startup script was missed (typed before the addon had loaded - the
        -- client at 21:25 ran with its interface showing).
        if (not cam.spectator) then
            cam.spectator = true;
            cam.chase     = true;
        end
        if (cam.name == nil or cam.name:lower() ~= pick:lower()) then
            followBot(pick, false);
            startShot('wide'); -- (a new bot: where are we?)
            cam.varyAt = nil;
        end
        return;
    end
    local shot = m:match('BOTCAMSHOT:([%a]+)');
    if (shot ~= nil) then
        e.blocked = true;
        -- (a close-up isn't cut short by the fight's wide shot arriving after it)
        if (not (cam.shot == 'close' and shot == 'wide' and os.clock() < cam.shotUntil)) then
            startShot(shot:lower());
        end
        return;
    end
    local list = m:match('BOTCAM:([%d%.,]+)');
    if (list == nil) then return; end
    e.blocked = true;
    local c = {};
    for v in list:gmatch('[%d%.]+') do
        c[#c + 1] = tonumber(v);
    end
    if (#c >= 4) then
        cam.clear   = c;
        cam.clearAt = os.clock();
    end
end);

ashita.events.register('command', 'botcam_command', function (e)
    local args = e.command:args();
    if (#args == 0 or args[1]:lower() ~= '/botcam') then
        return;
    end
    e.blocked = true;

    local sub = (args[2] or 'status'):lower();
    local num = tonumber(args[3]);
    if (sub == 'spectator') then
        -- The unattended camera client: everything comes from the server.
        cam.spectator = true;
        cam.chase     = true;
        msg('spectator mode - waiting for the server to pick a bot.');
        return;
    end

    if (sub == 'ui') then
        -- Hold the interface hidden (as the spectator does) / let it back.
        cam.uiHold = not cam.uiHold;
        if (not cam.uiHold and not cam.spectator) then showUi(); end
        msg('interface ' .. (cam.uiHold and 'held hidden' or 'shown') .. '.');
        return;
    end

    if (sub == 'uifind') then
        -- Start with the interface SHOWN.
        local spans, mbase = moduleWritable();
        local total = 0;
        for _, sp in ipairs(spans) do total = total + sp.size; end
        uf = { spans = spans, mbase = mbase, snaps = {}, at = 0 };
        msg(string.format('uifind: %d KB of game memory, 4 snapshots with the interface toggled between - keep still ~5s.', math.floor(total / 1024)));
        return;
    end

    if (sub == 'uitest') then
        -- /botcam uitest <n> [shown]: write candidate n's hidden (or shown) value.
        local n = tonumber(args[3]);
        local f = n and cam.uiCands and cam.uiCands[n];
        if (f == nil) then msg('no candidate ' .. tostring(args[3]) .. ' - /botcam uifind first.'); return; end
        local shown = (args[4] or ''):lower() == 'shown';
        ffi.cast('uint8_t*', f.addr)[0] = shown and f.shown or f.hidden;
        msg(string.format('candidate %d: wrote %s (%d) - did the interface change?', n, shown and 'shown' or 'hidden', shown and f.shown or f.hidden));
        return;
    end

    if (sub == 'auto') then
        -- On the director: the server (the website's Spotlight) picks the bot.
        serverCommand(string.format('!botcam auto %.1f %.1f %.1f', cam.dist, cam.height, cam.lift));
        msg('on the director - waiting for a bot.');
        return;
    end

    if (sub == 'off') then
        if (cam.name ~= nil) then
            serverCommand('!botcam off');
        end
        cam.name, cam.index, cam.s, cam.want, cam.theta, cam.clear = nil, nil, nil, nil, nil, nil;
        orbit.on = false;
        stopFollow();
        msg('off.');
    elseif (sub == 'orbit') then
        local a3 = (args[3] or ''):lower();
        if (a3 == 'left' or a3 == 'right') then
            orbit.dir = a3; orbit.on = true;
        elseif (a3 == 'pan') then
            orbit.hold  = tonumber(args[4]) or 2;
            orbit.pause = tonumber(args[5]) or 3;
            orbit.on    = true;
        elseif (a3 == 'smooth') then
            orbit.hold, orbit.pause = 0, 0;
            orbit.on = true;
        else
            orbit.on = not orbit.on;
        end
        orbit.t0 = os.clock();
        msg(string.format('orbit %s (%s, %s, %s keys).', orbit.on and 'on' or 'off', orbit.dir,
            orbit.hold > 0 and string.format('pan %.1fs / pause %.1fs', orbit.hold, orbit.pause) or 'continuous', orbit.keys));
    elseif (sub == 'keys' and (args[3] == 'arrows' or args[3] == 'numpad')) then
        orbit.keys = args[3]; msg('camera keys: ' .. orbit.keys .. '.');
    elseif ((sub == 'up' or sub == 'down')) then
        orbit.tilt = sub; orbit.tiltLeft = num and math.floor(num) or 20;
        msg('tilting ' .. sub .. ' for ' .. orbit.tiltLeft .. ' frames.');
    elseif (sub == 'probe') then
        if (cam.ctrl == nil) then
            cam.ctrl = findController();
        end
        if (cam.ctrl == nil) then
            msg('controller not found.');
            return;
        end
        local q = {};
        for off = -64, 188, 4 do
            if (not (off >= 0 and off < 12) and not (off >= 12 and off < 24) and not (off >= 28 and off < 52)) then
                q[#q + 1] = off; -- (eye/look-at triples skipped: already known)
            end
        end
        cam.probe = { ctrl = cam.ctrl, queue = q, done = {}, cur = nil, frame = 0 };
        msg('probing ' .. #q .. ' values (~' .. math.floor(#q * 0.7) .. 's) - keep still, the view will twitch.');
    elseif (sub == 'trace') then
        cam.traceUntil = os.clock() + 5;
        cam.traceNext  = 0;
        local L = { '==== trace ' .. os.date('%H:%M:%S') .. string.format(' ctrl %s index %s', cam.ctrl and string.format('0x%08X', cam.ctrl) or 'nil', tostring(cam.index)) };
        for i, a in ipairs(cam.matches or {}) do L[#L + 1] = string.format('match %d: 0x%08X', i, a); end
        trace(table.concat(L, string.char(10)));
        msg('tracing for 5 seconds...');
    elseif (sub == 'rescan') then
        cam.s = nil;
        findCamera('rescan');
    elseif (sub == 'ptr') then
        if (cam.ctrl == nil) then msg('no camera yet - /botcam <name> or /botcam rescan first.'); return; end
        local ok, err = pcall(findPointers);
        if (not ok) then msg('ptr error: ' .. tostring(err)); end
    elseif (sub == 'cam') then
        cam.chase = not cam.chase;
        cam.s     = nil;
        cam.want  = nil;
        msg('chase cam ' .. (cam.chase and 'on' or 'off') .. '.');
    elseif (sub == 'dist' and num) then
        cam.dist = num; tellServer(); msg('distance ' .. num .. '.');
    elseif (sub == 'lift' and num) then
        cam.lift = num; tellServer(); msg('lift ' .. num .. '.');
    elseif (sub == 'mode' and (args[3] == 'shift' or args[3] == 'chase' or args[3] == 'spin')) then
        cam.mode = args[3]; cam.s = nil; cam.theta = nil; msg('mode ' .. cam.mode .. '.');
    elseif (sub == 'spin' and num) then
        cam.spin = num; cam.mode = 'spin'; msg('spinning ' .. num .. ' degrees a second.');
    elseif (sub == 'height' and num) then
        cam.height = num; tellServer(); msg('height ' .. num .. '.');
    elseif (sub == 'angle' and num) then
        cam.angle = num; msg('angle ' .. num .. '.');
    elseif (sub == 'mirror') then
        cam.mirror = not cam.mirror; msg('mirror ' .. tostring(cam.mirror) .. '.');
    elseif (sub == 'flip') then
        cam.flip = not cam.flip; msg('flip ' .. tostring(cam.flip) .. '.');
    elseif (sub == 'fp') then
        cam.fp = not cam.fp;
        mem():GetAutoFollow():SetIsFirstPersonCamera(cam.fp and 1 or 0);
        msg('first-person ' .. (cam.fp and 'on' or 'off') .. '.');
    elseif (sub == 'status') then
        msg(cam.clear and string.format('wall distances from the server: last %.1fs ago (%d directions).', os.clock() - cam.clearAt, #cam.clear)
            or 'wall distances from the server: none yet - is !botcam registered? (try typing: !botcam <name>)');
        if (cam.scan ~= nil) then
            msg(string.format('searching for the camera: at 0x%08X, %d MB searched, %.0fs, %d frames, %d match(es) so far.',
                cam.scan.addr, math.floor((cam.scan.bytes or 0) / 1048576), os.clock() - cam.scan.t0, cam.scan.frames, #cam.scan.found));
        end
        local af = mem():GetAutoFollow();
        msg((cam.name and ('following ' .. cam.name .. ' (index ' .. tostring(cam.index) .. ')') or 'not following anyone')
            .. string.format(' - controller %s, chase %s, dist %.1f height %.1f angle %d',
                cam.ctrl and string.format('0x%08X', cam.ctrl) or 'not found', tostring(cam.chase), cam.dist, cam.height, cam.angle)
            .. ', autorun ' .. tostring(af:GetIsAutoRunning()));
    else
        followBot(table.concat(args, ' ', 2), true);
    end
end);

ashita.events.register('unload', 'botcam_unload', function ()
    if (cam.name ~= nil) then
        stopFollow();
    end
end);

-- Back from a self-reload (see botcam_selfreload): spectator mode again, on
-- the same bot. Only a fresh note counts (a reload a minute ago, not a stale
-- file from another session).
do
    local f = io.open(RESUME_FILE, 'rb');
    if (f ~= nil) then
        local at   = tonumber(f:read('*l') or '');
        local name = f:read('*l') or '';
        f:close();
        os.remove(RESUME_FILE);
        if (at ~= nil and os.time() - at < 60) then
            cam.spectator = true;
            cam.chase     = true;
            if (name ~= '') then
                followBot(name, false);
            end
        end
    end
end
