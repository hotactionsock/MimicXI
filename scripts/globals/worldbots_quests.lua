-----------------------------------
-- xi.worldbots.quests - world bots doing quests, nation missions and the
-- expansion storylines (asked for 2026-11-26; the plan:
-- https://claude.ai/artifact/EUkmT98ipVTcvzRqqq3cVU - after XI Forever
-- Offline's bots_quests.lua).
--
-- The server's own scripts are the source (scripts/quests, scripts/missions):
-- each one's questgiver (the first "Name : !pos x y z zone" line), its rewards
-- (its reward table: gil, items, key items, fame, title, rank points, rank)
-- and, for quests, its own start check (the section a player must pass to be
-- offered it: fame, earlier quests, job...). A bot:
--   1. picks - with no campaign, no party and no linkshell call - what's worth
--      most to it (quests.pick): a spell it lacks over a little gil; its next
--      nation mission, worth more the more its rank holds it back;
--   2. travels to the questgiver and accepts it (the script's begin);
--   3. goes out and hunts for its level a while (decided 2026-11-26: "quests
--      to be simulated") - or, a mission that ends in a battlefield, fights
--      that battlefield for real with a party (friends, then its linkshell,
--      then any bot at the same point - worldbots_bcnm.lua);
--   4. comes back and hands in (the script's complete: the real rewards).
-- Cutscenes and menus are skipped (a bot has no client).
--
-- Storylines: Rise of the Zilart (nation rank 6), Chains of Promathia (rank
-- 3) and Treasures of Aht Urhgan, in order, at the levels players did them.
-- Gates (quests.mayEnter): the Sky (Zilart: The Gate of the Gods), Lufaise
-- and Tavnazia (Promathia: An Invitation West), Aht Urhgan (its first
-- mission) - for bots made from now on; bots from before keep what they had
-- (decided 2026-11-26: "current unlocks to be kept"; '[WB]GateGF').
--
-- Char vars:
--   [WB]QuestNext      time it may start its next trip
--   [WB]Quests         quests done; [WB]Missions missions done
--   [WB]ML_<line>      storyline missions done (zilart / cop / toau)
--   [WB]StoryInit      1 = the existing-bot backfill has run on it
--   [WB]GateGF         gates it was let through before they existed (bits)
--
-- Job unlocks (phase 4; WORLDBOTS_REAL_UNLOCKS, off by default): a bot at 18
-- goes and does The Old Lady (Mhaura) or Elder Memories (Selbina) for its
-- subjobs, and once a job is at 30, the unlock quest of the advanced job it
-- wants (worldbots_jobs.lua jobs.unlockWanted) - before anything else. Each
-- is a simulated trip like any quest; handing in unlocks the job (the
-- cutscene that would never plays). One behind a gate (Aht Urhgan's jobs)
-- takes the storyline mission that opens it first.
--
-- Quest weapon skills (asked for 2026-11-26: "bots get access to their quest
-- weaponskills, Asuran Fists, Savage Blade etc at 75"): at 75, each one whose
-- weapon skill it has at the quest's level (Savage Blade: sword 240) - learned
-- on the spot, or with real unlocks on, through its quest (Old Wounds...) as
-- a trip like the unlocks, after them.
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.quests = xi.worldbots.quests or {}

local quests = xi.worldbots.quests

local TRIP_GAP_SEC     = 40 * 60       -- after a trip: this long before the next
local TRIP_FAIL_SEC    = 20 * 60       -- ...after one it couldn't do
local TRIP_MAX_SEC     = 3 * 60 * 60   -- a trip not done in this long is dropped (picked up again later)
local TALK_SEC         = { 8, 20 }     -- at the questgiver
local ERRAND_MIN       = { 5, 12 }     -- minutes out doing it (keeps Rank 6 / Zilart / CoP moving)
local GIVER_REACH      = 5             -- yalms: at the questgiver
local GAVE_UP_SEC      = 6 * 60 * 60   -- one it couldn't do: left alone this long
local MIN_LEVEL        = 5
local MIN_VALUE        = 2             -- worth less than this: not worth the trip
local TOP_PICKS        = 6             -- picked among the best few, weighted by worth (not every bot the same one)

-- Endgame access first (decided 2026-11-26: "Getting rank 6 should be highest
-- followed by ZM and COP to unlock sky and sea. From there it should be if the
-- bot wants to"): while one of these is short and its next mission is open to
-- it, that mission is its trip - every ACCESS_GAP_SEC, ahead of any upgrade
-- of its own (worldbots_campaign.lua selfUpgrade waits).
local ACCESS_RANK      = 6             -- its nation's rank (Zilart needs it too)
local ACCESS_ZILART    = 12            -- through The Mithra and the Crystal: The Gate of the Gods, the Sky
local ACCESS_COP       = 29            -- through The Warrior's Path: Garden of Antiquity, the Sea
local ACCESS_GAP_SEC   = 6 * 60
-- After that, only when it feels like it.
local WANT_CHANCE      = 0.5
local LEISURE_GAP_SEC  = 75 * 60

-- Quest logs in the era (Crystal War, Abyssea and Adoulin left out) - the
-- level a bot is ready for them, as players did them.
local QUEST_LOGS = { sandoria = 1, bastok = 1, windurst = 1, jeuno = 25, otherAreas = 10, outlands = 20, ahtUrhgan = 50 }
local NATION_FOLDER = { [0] = 'sandoria', [1] = 'bastok', [2] = 'windurst' }
local NATION_NAMES  = { [0] = "San d'Oria", [1] = 'Bastok', [2] = 'Windurst' }
-- Nation missions: the level players did them at (tier -> number).
local MISSION_LVL =
{
    [1] = { 1, 8, 12 }, [2] = { 15, 20, 25 }, [3] = { 30, 35, 40 }, [4] = { 45 }, [5] = { 50, 60 },
    [6] = { 60, 65 }, [7] = { 65, 70 }, [8] = { 70, 75 }, [9] = { 75, 75 },
}
-- The storylines: their folder, the nation rank they need, the level of each
-- (Promathia: by chapter).
quests.LINES =
{
    { key = 'zilart', folder = 'rotz', name = 'Rise of the Zilart', short = 'ZM', rank = 6, logId = xi.mission.log_id.ZILART,
      lvl = function(n) return ({ 50, 50, 50, 50, 55, 60, 60, 65, 65, 70, 70, 70, 70, 75, 75, 75, 75 })[n] or 75 end },
    { key = 'cop', folder = 'cop', name = 'Chains of Promathia', short = 'CoP', rank = 3, logId = xi.mission.log_id.COP,
      lvl = function(chapter) return ({ 30, 40, 50, 55, 60, 65, 70, 75 })[chapter] or 75 end },
    { key = 'toau', folder = 'toau', name = 'Treasures of Aht Urhgan', short = 'ToAU', rank = 1, logId = xi.mission.log_id.TOAU,
      lvl = function(n) return math.min(75, 20 + math.floor((n - 1) * 55 / 47)) end },
}

-- The quests that unlock a job (0 = subjobs), by their script's name - or,
-- with no quest script of their own (The Holy Crest is a battlefield,
-- Octavien an NPC), a trip to where it's done. giver: where the header has
-- no "Name : !pos" line; giverNpc: found in the zone by name.
local UNLOCKS =
{
    { job = 0,     file = 'The_Old_Lady' },
    { job = 0,     file = 'Elder_Memories' },
    { job = 'PLD', file = 'A_Knights_Test' },
    { job = 'DRK', file = 'Blade_of_Darkness' },
    { job = 'BST', file = 'Path_of_the_Beastmaster' },
    { job = 'BRD', file = 'Path_of_the_Bard', giver = { name = 'Song Runes', x = -721, y = -7, z = 102, zone = 103 } },
    { job = 'RNG', file = 'The_Fanged_One' },
    { job = 'SAM', file = 'Forge_Your_Destiny' },
    { job = 'NIN', file = 'Ayame_and_Kaede' },
    { job = 'SMN', file = 'SMN_I_Can_Hear_a_Rainbow', giverNpc = { zone = 239, name = '_6n2' } },
    { job = 'BLU', file = 'An_Empty_Vessel' },
    { job = 'COR', file = 'Luck_of_the_Draw' },
    { job = 'PUP', file = 'No_Strings_Attached' },
    { job = 'DNC', file = 'Lakeside_Minuet' },
    { job = 'SCH', file = 'A_Little_Knowledge' },
    { job = 'GEO', file = 'Dances_with_Luopans' },
    { job = 'DRG', name = 'The Holy Crest', giverNpc = { zone = 140, name = 'Hut_Door' } },
    { job = 'RUN', name = "Octavien's trial", giver = { name = 'Octavien', x = 100.58, y = -40.15, z = -63.83, zone = 257 } },
}
local UNLOCK_POINTS = 120 -- picked before anything else

-- The quest weapon skills: the quest script, the weapon skill, the skill
-- level its quest asks for (the script's own check).
local WS_QUESTS =
{
    { ws = 'ASURAN_FISTS',   skill = 'HAND_TO_HAND', need = 250, file = 'The_Walls_of_Your_Mind', name = 'Asuran Fists' },
    { ws = 'EVISCERATION',   skill = 'DAGGER',       need = 230, file = 'Cloak_and_Dagger',       name = 'Evisceration' },
    { ws = 'SAVAGE_BLADE',   skill = 'SWORD',        need = 240, file = 'Old_Wounds',             name = 'Savage Blade' },
    { ws = 'GROUND_STRIKE',  skill = 'GREAT_SWORD',  need = 250, file = 'Inheritance',            name = 'Ground Strike' },
    { ws = 'DECIMATION',     skill = 'AXE',          need = 240, file = 'Axe_the_Competition',    name = 'Decimation' },
    { ws = 'STEEL_CYCLONE',  skill = 'GREAT_AXE',    need = 240, file = 'The_Weight_of_Your_Limits', name = 'Steel Cyclone' },
    { ws = 'SPIRAL_HELL',    skill = 'SCYTHE',       need = 240, file = 'Souls_in_Shadow',        name = 'Spiral Hell' },
    { ws = 'IMPULSE_DRIVE',  skill = 'POLEARM',      need = 240, file = 'Methods_Create_Madness', name = 'Impulse Drive' },
    { ws = 'BLADE_KU',       skill = 'KATANA',       need = 250, file = 'Bugi_Soden',             name = 'Blade: Ku' },
    { ws = 'TACHI_KASHA',    skill = 'GREAT_KATANA', need = 250, file = 'The_Potential_Within',   name = 'Tachi: Kasha' },
    { ws = 'BLACK_HALO',     skill = 'CLUB',         need = 230, file = 'Orastery_Woes',          name = 'Black Halo' },
    { ws = 'RETRIBUTION',    skill = 'STAFF',        need = 230, file = 'Blood_and_Glory',        name = 'Retribution' },
    { ws = 'EMPYREAL_ARROW', skill = 'ARCHERY',      need = 250, file = 'From_Saplings_Grow',     name = 'Empyreal Arrow' },
    { ws = 'DETONATOR',      skill = 'MARKSMANSHIP', need = 250, file = 'Shoot_First_Ask_Questions_Later', name = 'Detonator' },
}
local WS_LEVEL     = 75
local WS_CHECK_SEC = 10 * 60
quests.WS_QUESTS = WS_QUESTS

-- A header line "Name !pos x y z zone" (no colon - most of the weapon skill
-- quests).
local function giverLoose(path)
    local f = io.open(path, 'r')
    if not f then
        return nil
    end
    local found = nil
    for _ = 1, 10 do
        local line = f:read('*l')
        if not line then
            break
        end
        local name, x, y, z, zone = line:match('^%-%-%s*([^!:]-)%s*:?%s*!pos%s+(%-?[%d%.]+)%s+(%-?[%d%.]+)%s+(%-?[%d%.]+)%s+(%d+)')
        if name then
            found = { name = (name:gsub('_', ' ')), x = tonumber(x), y = tonumber(y), z = tonumber(z), zone = tonumber(zone) }
            break
        end
    end
    f:close()
    return found
end
local GATE_LINE = { [1] = 'zilart', [2] = 'cop', [4] = 'toau', [8] = 'cop' } -- the storyline that opens a gate

local function unlockJobId(job)
    return type(job) == 'string' and xi.job[job] or job
end

-- Reward worth, in points (as worldbots_bcnm.lua weighs a fight's drops).
local LEARN_POINTS       = 60   -- a spell it can use and can't buy in a shop
local LEARN_SHOP_POINTS  = 25   -- ...one a shop sells (the trip saves the gil)
local GEAR_POINTS_PER    = 4    -- per point of gear gain
local MIN_GEAR_GAIN      = 3
local SELL_GIL_PER_POINT = 600
local SELL_MAX_POINTS    = 30
local KEY_ITEM_POINTS    = 6
local TITLE_POINTS       = 3
local OWN_NATION_FACTOR  = 1.3
-- A nation mission: worth this, and more the further its rank lags its level.
local MISSION_POINTS     = 25
local RANK_LAG_POINTS    = 10   -- per rank below what its level would have
local LINE_POINTS        = 30   -- a storyline mission

quests.gaveUp = quests.gaveUp or {}   -- ['charId:key'] = time
local gaveUp = quests.gaveUp

local function rnd(a, b)
    return math.random(a, b)
end

local function prettyName(file)
    local base = file:match('([^/]+)$') or file
    base = base:gsub('%.lua$', ''):gsub('^%d+_%d+_%d*_?', ''):gsub('^%d+_', '')
    return (base:gsub('_', ' '))
end

local function questgiver(path)
    local f = io.open(path, 'r')
    if not f then
        return nil
    end
    local found = nil
    for _ = 1, 40 do
        local line = f:read('*l')
        if not line then
            break
        end
        local name, x, y, z, zone = line:match('^%-%-%s*([^:]-)%s*:%s*!pos%s+(%-?[%d%.]+)%s+(%-?[%d%.]+)%s+(%-?[%d%.]+)%s+(%d+)')
        if name then
            found = { name = name, x = tonumber(x), y = tonumber(y), z = tonumber(z), zone = tonumber(zone) }
            break
        end
    end
    f:close()
    return found
end

local function loadContainer(file)
    local ok, obj = pcall(require, (file:gsub('%.lua$', '')))
    return ok and type(obj) == 'table' and obj or nil
end

-----------------------------------
-- The catalogue: every quest and mission script the server loaded
-----------------------------------

local catalogue = nil

local function build()
    local cat = { quests = {}, missions = { [0] = {}, [1] = {}, [2] = {} }, lines = {}, unlocks = {} }
    local unlockByFile = {}
    for _, u in ipairs(UNLOCKS) do
        if u.file then
            unlockByFile[u.file] = u
        end
    end
    cat.wsQuests = {}
    local wsByFile = {}
    for _, w in ipairs(WS_QUESTS) do
        wsByFile[w.file] = w
    end
    for _, line in ipairs(quests.LINES) do
        cat.lines[line.key] = {}
    end
    local ok, list = pcall(GetContainerFilenamesList)
    if not ok or list == nil then
        return cat
    end
    local files = {}
    for i = 1, #list do -- (a C++ vector: indexed as the interaction loader does)
        files[i] = list[i]
    end

    for _, raw in ipairs(files) do
        -- (Windows: the engine lists them with backslashes - required as listed,
        -- so the bots share the objects the interaction framework loaded)
        local file = (raw:gsub('\\', '/'))
        local path = file:find('%.lua$') and file or (file .. '.lua')
        local folder, area = file:match('scripts/(%a+)/([%a]+)/')
        local base = (file:match('([^/]+)$') or ''):gsub('%.lua$', '')
        local unlock = folder == 'quests' and unlockByFile[base]
        local wsq = folder == 'quests' and wsByFile[base]
        if wsq and xi.wsUnlock[wsq.ws] then
            local obj = loadContainer(raw)
            local giver = questgiver(path) or giverLoose(path)
            if obj and obj.questId and obj.areaId and giver then
                table.insert(cat.wsQuests, {
                    key = 'q:' .. obj.areaId .. ':' .. obj.questId, file = file, obj = obj, areaId = obj.areaId, giver = giver,
                    name = prettyName(file), minLvl = WS_LEVEL, area = area, kind = 'quest',
                    teaches = xi.wsUnlock[wsq.ws], wsName = wsq.name, skill = xi.skill[wsq.skill], need = wsq.need,
                })
            end
        end
        if folder == 'quests' and (QUEST_LOGS[area] or unlock) and not file:find('/hiddenQuests/') then
            local obj   = loadContainer(raw)
            local giver = (unlock and unlock.giver) or questgiver(path)
            if obj and obj.questId and obj.areaId and (giver or (unlock and unlock.giverNpc)) then
                local af = tonumber(file:match('_AF(%d)'))
                local entry = {
                    key = 'q:' .. obj.areaId .. ':' .. obj.questId, file = file, obj = obj, areaId = obj.areaId, giver = giver,
                    name = prettyName(file), minLvl = af and (30 + af * 10) or QUEST_LOGS[area] or 30, area = area,
                }
                if QUEST_LOGS[area] and giver and giver.zone then
                    table.insert(cat.quests, entry)
                end
                if unlock then
                    entry.unlocks, entry.kind, entry.giverNpc = unlockJobId(unlock.job), 'quest', unlock.giverNpc
                    entry.name = (entry.name:gsub('^SMN ', ''))
                    cat.unlocks[entry.unlocks] = cat.unlocks[entry.unlocks] or {}
                    table.insert(cat.unlocks[entry.unlocks], entry)
                end
            end
        elseif folder == 'missions' then
            for nation, name in pairs(NATION_FOLDER) do
                if area == name then
                    local t, n, sub = file:match('/(%d)_(%d)_?(%d*)_')
                    t, n = tonumber(t), tonumber(n)
                    local obj = t and loadContainer(raw)
                    if obj and obj.missionId and MISSION_LVL[t] then
                        table.insert(cat.missions[nation], {
                            key = 'n:' .. nation .. ':' .. obj.missionId, file = file, obj = obj, tier = t, num = n, sub = tonumber(sub) or 0,
                            giver = questgiver(path), name = prettyName(file), nation = nation,
                            minLvl = MISSION_LVL[t][n] or MISSION_LVL[t][#MISSION_LVL[t]],
                        })
                    end
                end
            end
            for _, line in ipairs(quests.LINES) do
                if area == line.folder then
                    local base = file:match('([^/]+)$') or ''
                    local a, b = base:match('^(%d+)_(%d+)_')
                    local order, lvl
                    if line.key == 'cop' and a then
                        order, lvl = tonumber(a) * 100 + tonumber(b), line.lvl(tonumber(a))
                    else
                        local num = tonumber(base:match('^(%d+)_'))
                        order, lvl = num, num and line.lvl(num)
                    end
                    local obj = order and loadContainer(raw)
                    if obj and obj.missionId and obj.areaId then
                        table.insert(cat.lines[line.key], {
                            key = line.key .. ':' .. obj.missionId, file = file, obj = obj, order = order, line = line.key,
                            rank = line.rank, giver = questgiver(path), name = prettyName(file), minLvl = lvl,
                        })
                    end
                end
            end
        end
    end

    for key, list in pairs(cat.lines) do
        table.sort(list, function(x, y) return x.order < y.order end)
        for i, m in ipairs(list) do
            m.idx = i
            m.label = key == 'cop' and string.format('CoP %d-%d', math.floor(m.order / 100), m.order % 100) or
                string.format('%s %d', key == 'zilart' and 'ZM' or 'ToAU', m.order)
            m.giver = m.giver or (list[i - 1] and list[i - 1].giver) -- (no "!pos": where the last one was)
        end
    end
    for nation = 0, 2 do
        table.sort(cat.missions[nation], function(x, y)
            if x.tier ~= y.tier then return x.tier < y.tier end
            if x.num ~= y.num then return x.num < y.num end
            return x.sub < y.sub
        end)
        for i, m in ipairs(cat.missions[nation]) do
            m.label = string.format('%d-%d', m.tier, m.num)
            m.giver = m.giver or (cat.missions[nation][i - 1] and cat.missions[nation][i - 1].giver)
        end
    end

    -- Unlocks with no quest script: a trip to where it's done.
    for _, u in ipairs(UNLOCKS) do
        local job = unlockJobId(u.job)
        if u.file == nil and job then
            cat.unlocks[job] = cat.unlocks[job] or {}
            table.insert(cat.unlocks[job], { key = 'u:' .. job, kind = 'unlock', unlocks = job, name = u.name,
                                             giver = u.giver, giverNpc = u.giverNpc, minLvl = 30 })
        end
    end

    -- The battlefields a mission ends in, by 'log:mission' (worldbots_bcnm.lua
    -- runs them; Ark Angels has five, fought in turn). A nation-shared one (no
    -- log of its own: the Shadow Lord) counts for each nation.
    cat.battlefield = {}
    local function addBf(key, id)
        cat.battlefield[key] = cat.battlefield[key] or {}
        table.insert(cat.battlefield[key], id)
    end
    for id, content in pairs(xi.battlefield and xi.battlefield.contents or {}) do
        if content.isMission and content.mission then
            if content.missionArea then
                addBf(content.missionArea .. ':' .. content.mission, id)
            else
                for nation = 0, 2 do
                    addBf(nation .. ':' .. content.mission, id)
                end
            end
        end
    end
    for _, list in pairs(cat.battlefield) do
        table.sort(list)
    end

    local nUnlocks = 0
    for _ in pairs(cat.unlocks) do
        nUnlocks = nUnlocks + 1
    end
    print(string.format('[quests] catalogue: %d quests, %d / %d / %d nation missions, %d Zilart, %d Promathia, %d Aht Urhgan, %d job unlocks',
        #cat.quests, #cat.missions[0], #cat.missions[1], #cat.missions[2], #cat.lines.zilart, #cat.lines.cop, #cat.lines.toau, nUnlocks))
    return cat
end

function quests.catalogue()
    catalogue = catalogue or build()
    return catalogue
end

function quests.rebuild()
    catalogue = nil
    return quests.catalogue()
end

-----------------------------------
-- What's open to it
-----------------------------------

local function nationOf(bot)
    local ok, n = pcall(function() return bot:getNation() end)
    return ok and n or 0
end

local function rankOf(bot)
    local ok, r = pcall(function() return bot:getRank(nationOf(bot)) end)
    return ok and r or 1
end

local function lineDone(bot, key)
    return math.max(0, bot:getCharVar('[WB]ML_' .. key))
end

local function recent(bot, key)
    return GetSystemTime() < (gaveUp[bot:getID() .. ':' .. key] or 0) + GAVE_UP_SEC
end

-- A quest it can be offered now: not done, its level, and its own start check
-- passes (fame, earlier quests, its job...) - or one it took on already.
local function questOpen(bot, q)
    local status = bot:getQuestStatus(q.areaId, q.obj.questId)
    if status == xi.questStatus.QUEST_COMPLETED or bot:getMainLvl() < q.minLvl or recent(bot, q.key) then
        return false
    end
    if status == xi.questStatus.QUEST_ACCEPTED then
        return true
    end
    local vars = setmetatable({}, { __index = function(t, k)
        local v = q.obj.getVar and q.obj:getVar(bot, k) or 0
        rawset(t, k, v)
        return v
    end })
    local varCache = setmetatable({}, { __index = function(_, k) return bot:getVar(k) end })
    for _, section in ipairs(q.obj.sections or {}) do
        if type(section.check) == 'function' then
            local ok, res = pcall(section.check, bot, status, vars, varCache)
            if ok and res then
                return true
            end
        end
    end
    return false
end

-- Its next nation mission, if its level and rank are enough.
-- A nation's 2-3 comes in branches (2_3_1..2_3_4): one route of two legs -
-- the first leg one way (sub 1 or 2), then the other city's second leg (1
-- then 4, or 2 then 3). Walking them all in order, every bot stopped at the
-- other route's first leg, which never counts: nobody got past rank 3
-- (2026-11-27). True: skip this entry.
local ROUTE_PAIR = { [1] = 4, [2] = 3, [3] = 2, [4] = 1 }
local function offRoute(bot, list, m)
    if (m.sub or 0) == 0 then
        return false
    end
    local done = {}
    for _, o in ipairs(list) do
        if o.tier == m.tier and o.num == m.num and (o.sub or 0) > 0 and bot:hasCompletedMission(o.areaId or o.obj.areaId, o.obj.missionId) then
            done[o.sub] = true
        end
    end
    if (done[1] and done[4]) or (done[2] and done[3]) then
        return true -- (its route's done: the rest are the other route)
    end
    if done[1] or done[2] or done[3] or done[4] then
        local first = done[1] and 1 or done[2] and 2 or done[3] and 3 or 4
        return m.sub ~= ROUTE_PAIR[first] -- (only its route's other leg)
    end
    return m.sub > 2 -- (no leg yet: a first leg, not a second)
end

local function nationMission(bot)
    local list = quests.catalogue().missions[nationOf(bot)] or {}
    local rank, seen = rankOf(bot), {}
    for _, m in ipairs(list) do
        if not seen[m.obj.missionId] and not offRoute(bot, list, m) then
            seen[m.obj.missionId] = true
            if not bot:hasCompletedMission(m.obj.areaId, m.obj.missionId) then
                if bot:getMainLvl() >= m.minLvl and rank >= m.tier and m.giver and not recent(bot, m.key) then
                    return m
                end
                return nil
            end
        end
    end
    return nil
end

-- Its next storyline mission (in order), if its level and rank are enough.
local function lineMission(bot, line)
    local list = quests.catalogue().lines[line.key] or {}
    local m = list[lineDone(bot, line.key) + 1]
    if m and m.giver and bot:getMainLvl() >= m.minLvl and rankOf(bot) >= line.rank and not recent(bot, m.key) then
        return m
    end
    return nil
end

-----------------------------------
-- What it's worth to it
-----------------------------------

local salePoints = {}

-- Gil's worth to it: a little gil means little to a 75 (relative to its level).
local function gilPoints(bot, gil)
    return 30 * gil / (gil + 1000 + 300 * bot:getMainLvl())
end

-- What an item would fetch (the Auction House's going rate), in gil.
local function salePrice(charId, itemId, now)
    local cached = salePoints[itemId]
    if cached and now < cached.at + 600 then
        return cached.price
    end
    local m, price = GetBotAuctionMarket and GetBotAuctionMarket(charId, itemId, false), 0
    if m then
        price = (m.historyCount or 0) > 0 and (m.median or 0) or (m.lowest or 0) > 0 and m.lowest or (m.vendorPrice or 0) * 3
    end
    salePoints[itemId] = { price = price, at = now }
    return price
end

local function itemPoints(bot, itemId, now)
    local charId = bot:getID()
    if IsUsefulBotScroll(charId, itemId) then
        local inShops = xi.worldbots.shop and xi.worldbots.shop.soldInShops and xi.worldbots.shop.soldInShops(itemId)
        return inShops and LEARN_SHOP_POINTS or LEARN_POINTS, 'spell'
    end
    local gain = EvaluateBotGearItem and EvaluateBotGearItem(charId, itemId) or 0
    if gain > MIN_GEAR_GAIN then
        return gain * GEAR_POINTS_PER, 'gear'
    end
    -- (only worth what it would sell for: less than the gil itself - the hassle)
    return math.min(SELL_MAX_POINTS, gilPoints(bot, 0.7 * salePrice(charId, itemId, now))), 'sell'
end

local function rewardItems(r)
    local out = {}
    local function add(x)
        if type(x) == 'number' then
            table.insert(out, x)
        elseif type(x) == 'table' then
            if type(x[1]) == 'number' and (x[2] == nil or type(x[2]) == 'number') and #x <= 2 and type(x[1]) == 'number' and x[1] > 0 and
               (#x == 1 or x[2] < 100) then
                table.insert(out, x[1]) -- ({ item, count })
            else
                for _, y in ipairs(x) do
                    add(y)
                end
            end
        end
    end
    add(r.item)
    return out
end

-- Points, and the best thing it gets ('spell' / 'gear' / 'gil' / ...).
function quests.worth(bot, entry, now)
    local r = entry.obj.reward or {}
    local points, why = 0, nil
    local best = 0
    for _, itemId in ipairs(rewardItems(r)) do
        local p, w = itemPoints(bot, itemId, now)
        points = points + p
        if p > best then
            best, why = p, w
        end
    end
    if type(r.gil) == 'number' and r.gil > 0 then
        -- (a little gil means little to a 75: relative to its level)
        local p = gilPoints(bot, r.gil)
        points = points + p
        if p > best then
            best, why = p, 'gil'
        end
    end
    if r.keyItem then
        points = points + KEY_ITEM_POINTS
    end
    if r.title then
        points = points + TITLE_POINTS
    end
    if type(r.fame) == 'number' then
        points = points + r.fame / 10
    end
    if type(r.exp) == 'number' then
        points = points + math.min(20, r.exp / (bot:getMainLvl() * 20))
    end
    return points, why
end

-- Its endgame access still to get: rank, the Sky, the Sea - what's missing
-- ({ rank = bool, sky = bool, sea = bool }), and the mission that's next for it
-- (if its level allows it now): { entry, kind, why = 'access' }.
local function lineByKey(key)
    for _, line in ipairs(quests.LINES) do
        if line.key == key then
            return line
        end
    end
end

function quests.access(bot, state)
    local missing = {
        rank = rankOf(bot) < ACCESS_RANK,
        sky  = lineDone(bot, 'zilart') < ACCESS_ZILART,
        sea  = lineDone(bot, 'cop') < ACCESS_COP,
    }
    local pick = nil
    -- A job unlock it's waiting on (real unlocks on) - first of all; then a
    -- quest weapon skill it's ready for.
    local J = xi.worldbots.jobs
    local job = J and J.unlockWanted and J.unlockWanted(bot, bot:getID(), state)
    if job then
        missing.unlock = job
        pick = quests.unlockPick(bot, job)
    end
    if pick == nil and J and J.realUnlocks and J.realUnlocks() then
        for _, e in ipairs(quests.wsReady(bot)) do
            if not recent(bot, e.key) and quests.mayEnter(bot, e.giver.zone) then
                missing.ws = e.wsName
                pick = { entry = e, kind = 'quest', why = 'unlock', score = UNLOCK_POINTS - 5 }
                break
            end
        end
    end
    if pick == nil and missing.rank then
        local m = nationMission(bot)
        pick = m and { entry = m, kind = 'mission', why = 'access', score = 100 }
    end
    if pick == nil and missing.sky then
        local m = lineMission(bot, lineByKey('zilart'))
        pick = m and { entry = m, kind = 'line', why = 'access', score = 95 }
    end
    if pick == nil and missing.sea then
        local m = lineMission(bot, lineByKey('cop'))
        pick = m and { entry = m, kind = 'line', why = 'access', score = 90 }
    end
    return missing, pick
end

-- Where an entry's questgiver stands (giverNpc: looked up in its zone once).
local function giverOf(e)
    if e.giver == nil and e.giverNpc and not e.giverLooked then
        e.giverLooked = true
        local zone = GetZone(e.giverNpc.zone)
        for _, npc in pairs(zone and zone:queryEntitiesByName(e.giverNpc.name) or {}) do
            e.giver = { name = e.giverNpc.name, x = npc:getXPos(), y = npc:getYPos(), z = npc:getZPos(), zone = e.giverNpc.zone }
            break
        end
    end
    return e.giver
end

quests.unlockGiver = function(e) return giverOf(e) end

-- Does it fight with this weapon type? What it has in hand, its job's own
-- types (worldbots_gear.lua jobWeaponSkills), and a Ranger's bow or gun and
-- a Corsair's gun. (Skill alone let Dragoons learn Retribution - a staff
-- skill - and Paladins Ground Strike and Black Halo, never Savage Blade.)
local function fightsWith(bot, skill)
    if bot:getWeaponSkillType(xi.slot.MAIN) == skill then
        return true
    end
    local G = xi.worldbots.gear
    for _, s in ipairs(G and G.jobWeaponSkills and G.jobWeaponSkills(bot:getMainJob()) or {}) do
        if s == skill then
            return true
        end
    end
    local job = bot:getMainJob()
    return (job == xi.job.RNG and (skill == xi.skill.ARCHERY or skill == xi.skill.MARKSMANSHIP)) or
        (job == xi.job.COR and skill == xi.skill.MARKSMANSHIP)
end

-- The quest weapon skills it could learn now: 75, not known, a weapon it
-- fights with (fightsWith), its skill at the quest's level.
function quests.wsReady(bot)
    local out = {}
    if bot:getMainLvl() < WS_LEVEL then
        return out
    end
    for _, e in ipairs(quests.catalogue().wsQuests or {}) do
        if not bot:hasLearnedWeaponskill(e.teaches) and fightsWith(bot, e.skill) and bot:getSkillLevel(e.skill) >= e.need then
            table.insert(out, e)
        end
    end
    return out
end

-- From pickGoal (worldbots.lua) ahead of its campaign: an unlock trip under
-- way or due (a job it's waiting on, a quest weapon skill) goes first.
function quests.unlockFirst(bot, charId, state, zoneId, now)
    local J = xi.worldbots.jobs
    if not (J and J.realUnlocks and J.realUnlocks()) then
        return false
    end
    return quests.consider(bot, charId, state, zoneId, now, 'unlock')
end

local UNLOCK_PARTY_WAIT_SEC = 60 * 60 -- a job unlock due this long while it's partying: it leaves to do it

-- In a party with a job unlock due (real unlocks on): it partied on for
-- UNLOCK_PARTY_WAIT_SEC, then leaves (between fights) to go and do it - not
-- out of a battlefield, a linkshell event or a player's hire.
local function leaveForUnlock(bot, charId, state, now)
    local J = xi.worldbots.jobs
    local job = bot:getPartySize() > 1 and J.unlockWanted(bot, charId, state)
    if job == nil or job == false then
        state.unlockDueSince = nil
        return
    end
    state.unlockDueSince = state.unlockDueSince or now
    if now < state.unlockDueSince + UNLOCK_PARTY_WAIT_SEC or bot:isEngaged() or
        (xi.worldbots.bcnm and xi.worldbots.bcnm.busy(charId)) or
        (xi.worldbots.endgame and xi.worldbots.endgame.busy and xi.worldbots.endgame.busy(charId)) or
        (xi.worldbots.hire and xi.worldbots.hire.isHired(state)) or
        quests.unlockPick(bot, job) == nil
    then
        return
    end
    state.unlockDueSince = nil
    local what = job == 0 and 'its subjob quest' or ('the ' .. xi.worldbots.log.jobName(job) .. ' quest')
    xi.worldbots.party.leaveUnreachable(bot, charId, now, 'off to do ' .. what)
    bot:setCharVar('[WB]QuestNext', 0)
end

-- Every WS_CHECK_SEC (the worldbots.lua tick): real unlocks off, the quest
-- weapon skills it's ready for, learned on the spot; on, a party member with
-- a job unlock long due leaves to go and do it.
local function learnWeaponSkills(bot, state, now)
    if now < (state.wsCheckAt or 0) then
        return
    end
    state.wsCheckAt = now + WS_CHECK_SEC
    local J = xi.worldbots.jobs
    if J and J.realUnlocks and J.realUnlocks() then
        leaveForUnlock(bot, bot:getID(), state, now)
        return
    end
    for _, e in ipairs(quests.wsReady(bot)) do
        bot:addLearnedWeaponskill(e.teaches)
        xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'story', 'ws_learned',
            string.format('%s learned the weapon skill %s', bot:getName(), e.wsName), { ws = e.teaches, quest = e.key })
    end
end
quests.learnWeaponSkills = learnWeaponSkills

-- The trip that unlocks job (0 = subjobs) for it: its unlock quest - or, its
-- questgiver behind a gate, the storyline mission that opens the gate.
function quests.unlockPick(bot, job)
    local list = quests.catalogue().unlocks[job] or {}
    local best = nil
    for i, e in ipairs(list) do
        if giverOf(e) and not recent(bot, e.key) then
            -- (subjobs: Windurst bots to Mhaura, the rest to Selbina - the
            -- first listed is The Old Lady)
            local prefer = job == 0 and ((nationOf(bot) == 2) == (i == 1))
            if best == nil or prefer then
                best = e
            end
        end
    end
    if best == nil then
        return nil
    end
    if quests.mayEnter(bot, best.giver.zone) then
        return { entry = best, kind = best.kind, why = 'unlock', score = UNLOCK_POINTS }
    end
    local gate = quests.gateOf(best.giver.zone)
    local line = gate and lineByKey(GATE_LINE[gate.bit])
    local m = line and lineMission(bot, line)
    return m and { entry = m, kind = 'line', why = 'unlock', score = UNLOCK_POINTS }
end

-- The options, scored: { entry, kind = 'quest' / 'mission' / 'line', score, why }.
function quests.options(bot, now)
    local out = {}
    local nation = nationOf(bot)
    for _, q in ipairs(quests.catalogue().quests) do
        if questOpen(bot, q) then
            local p, why = quests.worth(bot, q, now)
            if QUEST_LOGS[q.area] and NATION_FOLDER[nation] == q.area then
                p = p * OWN_NATION_FACTOR
            end
            if p >= MIN_VALUE then
                table.insert(out, { entry = q, kind = 'quest', score = p, why = why })
            end
        end
    end
    local m = nationMission(bot)
    if m then
        -- (the rank its level would have: about one per 8 levels, 10 at 75)
        local lag = math.max(0, math.min(10, math.floor(bot:getMainLvl() / 8) + 1) - rankOf(bot))
        table.insert(out, { entry = m, kind = 'mission', score = MISSION_POINTS + RANK_LAG_POINTS * lag + quests.worth(bot, m, now), why = 'rank' })
    end
    for _, line in ipairs(quests.LINES) do
        local lm = lineMission(bot, line)
        if lm then
            table.insert(out, { entry = lm, kind = 'line', score = LINE_POINTS + quests.worth(bot, lm, now), why = 'story' })
        end
    end
    table.sort(out, function(a, b) return a.score > b.score end)
    return out
end

-----------------------------------
-- Gates (decided 2026-11-26: "mission gates on content, teleports, rewards")
-----------------------------------

local function zonesOf(names)
    local out = {}
    for _, n in ipairs(names) do
        if xi.zone[n] then
            out[xi.zone[n]] = true
        end
    end
    return out
end

local GATES =
{
    -- The Sky: Zilart's The Gate of the Gods (the Shimmering Circle's own check).
    { bit = 1, name = 'the Sky', zones = zonesOf({ 'RUAUN_GARDENS', 'VELUGANNON_PALACE', 'THE_SHRINE_OF_RUAVITAU' }),
      -- (No Zilart mission at all reads NONE = 65535, which once passed the
      -- ">= The Gate of the Gods" test: the Sky was open to everyone.)
      open = function(bot)
          local cur = bot:getCurrentMission(xi.mission.log_id.ZILART)
          return (cur ~= xi.mission.id.zilart.NONE and cur >= xi.mission.id.zilart.THE_GATE_OF_THE_GODS) or
              bot:hasCompletedMission(xi.mission.log_id.ZILART, xi.mission.id.zilart.THE_GATE_OF_THE_GODS) or
              lineDone(bot, 'zilart') >= 12
      end },
    -- Lufaise and Tavnazia: Promathia's An Invitation West.
    { bit = 2, name = 'Tavnazia', zones = zonesOf({ 'LUFAISE_MEADOWS', 'MISAREAUX_COAST', 'TAVNAZIAN_SAFEHOLD', 'PHOMIUNA_AQUEDUCTS',
          'SACRARIUM', 'RIVERNE_SITE_A01', 'RIVERNE_SITE_B01', 'OLDTON_MOVALPOLOS', 'NEWTON_MOVALPOLOS', 'MONARCH_LINN',
          'PSOXJA', 'SEALIONS_DEN' }),
      open = function(bot) return lineDone(bot, 'cop') >= 3 end },
    -- The Sea (Al'Taieu): Promathia's The Warrior's Path won - Garden of Antiquity.
    { bit = 8, name = 'the Sea', zones = zonesOf({ 'ALTAIEU', 'GRAND_PALACE_OF_HUXZOI', 'THE_GARDEN_OF_RUHMET', 'EMPYREAL_PARADOX' }),
      open = function(bot)
          return lineDone(bot, 'cop') >= ACCESS_COP or
              bot:getCurrentMission(xi.mission.log_id.COP) >= xi.mission.id.cop.GARDEN_OF_ANTIQUITY
      end },
    -- Aht Urhgan: its first mission.
    { bit = 4, name = 'Aht Urhgan', zones = zonesOf({ 'AHT_URHGAN_WHITEGATE', 'AL_ZAHBI', 'WAJAOM_WOODLANDS', 'BHAFLAU_THICKETS',
          'MAMOOK', 'AYDEEWA_SUBTERRANE', 'MOUNT_ZHAYOLM', 'HALVUNG', 'LEBROS_CAVERN', 'NAVUKGO_EXECUTION_CHAMBER', 'CAEDARVA_MIRE',
          'ARRAPAGO_REEF', 'TALACCA_COVE', 'NASHMAU', 'ARRAPAGO_REMNANTS', 'ALZADAAL_UNDERSEA_RUINS', 'HAZHALM_TESTING_GROUNDS',
          'LEUJAOAM_SANCTUM', 'MAMOOL_JA_TRAINING_GROUNDS', 'PERIQIA', 'ILRUSI_ATOLL', 'NYZUL_ISLE', 'BHAFLAU_REMNANTS',
          'ZHAYOLM_REMNANTS', 'SILVER_SEA_REMNANTS', 'JADE_SEPULCHER', 'TALACCA_COVE', 'HALVUNG' }),
      open = function(bot) return bot:getMainLvl() >= 50 or lineDone(bot, 'toau') >= 1 end },
}
quests.GATES = GATES

-- May it go into zoneId (to level there, warp there, fight there)? Gated
-- zones need their mission - or the bot was there before gates existed.
-- Decided 2026-12-03: when the Sky gate was fixed, everyone then in an endgame
-- linkshell kept the Sky ('[WB]GateGF' bit 1) - once, for the members of that
-- day; anyone joining later goes through Zilart.
local SKY_GRANT_VAR = 'WB_SkyGrantEndgameLS'

local function grantSkyToEndgameMembers()
    if GetServerVariable(SKY_GRANT_VAR) ~= 0 or xi.worldbots.linkshell == nil or GetBotList == nil then
        return
    end
    SetServerVariable(SKY_GRANT_VAR, GetSystemTime())
    local n = 0
    for _, b in ipairs(GetBotList() or {}) do
        if xi.worldbots.linkshell.endgameOf(b.charId) ~= 0 then
            SetCharVar(b.charId, '[WB]GateGF', bit.bor(GetCharVar(b.charId, '[WB]GateGF'), 1))
            n = n + 1
        end
    end
    print(string.format('[worldbots] Sky access kept by %d endgame linkshell members', n))
end

function quests.mayEnter(bot, zoneId)
    if bot == nil or zoneId == nil then
        return true
    end
    grantSkyToEndgameMembers()
    for _, g in ipairs(GATES) do
        if g.zones[zoneId] then
            if bit.band(bot:getCharVar('[WB]GateGF'), g.bit) ~= 0 then
                return true
            end
            return g.open(bot)
        end
    end
    return true
end

-- The gate name in front of zoneId (or nil), for logs and the website.
function quests.gateOf(zoneId)
    for _, g in ipairs(GATES) do
        if g.zones[zoneId] then
            return g
        end
    end
    return nil
end

-----------------------------------
-- The existing bots (decided 2026-11-26): a 75 gets its home nation to rank 6
-- (its missions up to 5-2 done) and Zilart up to The Gate of the Gods (the
-- Sky); everything else they do themselves. Every bot from before keeps the
-- areas it could go to (Tavnazia, Aht Urhgan: '[WB]GateGF').
-----------------------------------

local BACKFILL_LEVEL = 75
local BACKFILL_RANK  = 6
local BACKFILL_ZM    = 12  -- Zilart missions done: through The Mithra and the Crystal

local BACKFILL_VERSION = 2 -- (1 marked missions done without making them current first: the engine ignored it)

-- (the engine completes only its current mission: made current, then done)
local function markDone(bot, areaId, missionId)
    if not bot:hasCompletedMission(areaId, missionId) then
        bot:addMission(areaId, missionId)
        bot:completeMission(areaId, missionId)
    end
end

function quests.backfill(bot)
    local before = bot:getCharVar('[WB]StoryInit')
    if before >= BACKFILL_VERSION then
        return false
    end
    bot:setCharVar('[WB]StoryInit', BACKFILL_VERSION)
    if before == 1 then
        bot:setCharVar('[WB]StoryLogged', 1) -- (its history was logged the first time)
    end
    bot:setCharVar('[WB]GateGF', 2 + 4) -- (Tavnazia and Aht Urhgan as before; the Sky only through Zilart)

    local best = bot:getMainLvl()
    local info = GetBotJobInfo and GetBotJobInfo(bot:getID())
    for _, lvl in pairs(info and info.levels or {}) do
        best = math.max(best, lvl)
    end
    if best < BACKFILL_LEVEL then
        return true
    end

    local nation = nationOf(bot)
    for _, m in ipairs(quests.catalogue().missions[nation] or {}) do
        if m.tier < BACKFILL_RANK then
            markDone(bot, m.obj.areaId, m.obj.missionId)
        end
    end
    if rankOf(bot) < BACKFILL_RANK then
        bot:setRank(BACKFILL_RANK)
    end
    local zm = quests.catalogue().lines.zilart or {}
    for i = 1, math.min(BACKFILL_ZM, #zm) do
        markDone(bot, zm[i].obj.areaId, zm[i].obj.missionId)
    end
    if zm[BACKFILL_ZM + 1] then
        bot:addMission(zm[BACKFILL_ZM + 1].obj.areaId, zm[BACKFILL_ZM + 1].obj.missionId) -- The Gate of the Gods: current
    end
    bot:setCharVar('[WB]ML_zilart', math.max(lineDone(bot, 'zilart'), BACKFILL_ZM))
    if bot:getCharVar('[WB]StoryLogged') == 0 then
        bot:setCharVar('[WB]StoryLogged', 1)
        xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'story', 'story_backfill',
        string.format("%s's adventures so far: %s rank %d, Rise of the Zilart up to The Gate of the Gods", bot:getName(),
            NATION_NAMES[nation] or 'its nation', BACKFILL_RANK), { rank = BACKFILL_RANK, zilart = BACKFILL_ZM })
    end
    return true
end

-----------------------------------
-- The trip
-----------------------------------

local function free(bot, charId, state, unlocking)
    local c = xi.worldbots.campaign and xi.worldbots.campaign.get(bot)
    return bot:getPartySize() <= 1 and
        -- (a story campaign: this is its work; an unlock trip goes ahead of any campaign)
        not (c and c.kind ~= xi.worldbots.campaign.STORY and not unlocking) and
        not (xi.worldbots.endgame and xi.worldbots.endgame.busy and xi.worldbots.endgame.busy(charId)) and
        not (xi.worldbots.bcnm and xi.worldbots.bcnm.busy(charId)) and
        not (xi.worldbots.hire and xi.worldbots.hire.isHired(state))
end

local function entryLabel(t)
    local e = t.entry
    if t.kind == 'mission' then
        return string.format('%s mission %s, %s', NATION_NAMES[e.nation] or '', e.label, e.name)
    elseif t.kind == 'line' then
        return string.format('%s, %s', e.label, e.name)
    end
    return e.name
end

local function battlefieldOf(t)
    local e = t.entry
    if t.kind ~= 'mission' and t.kind ~= 'line' then
        return nil
    end
    return quests.catalogue().battlefield[e.obj.areaId .. ':' .. e.obj.missionId]
end

local function headTo(charId, state, t)
    xi.worldbots.internal.setGoal(charId, state, 'quest', t.entry.giver.zone)
    state.goal.reachSpot = { x = t.entry.giver.x, y = t.entry.giver.y, z = t.entry.giver.z }
end

local function dropTrip(bot, state, why, failed)
    local t = state.questTrip
    state.questTrip = nil
    if t and failed then
        gaveUp[bot:getID() .. ':' .. t.entry.key] = GetSystemTime()
    end
    bot:setCharVar('[WB]QuestNext', GetSystemTime() + (failed and TRIP_FAIL_SEC or TRIP_GAP_SEC))
    if t and why then
        xi.worldbots.log.event(bot, xi.worldbots.log.DETAIL, 'story', 'quest_dropped',
            string.format('%s set aside %s (%s)', bot:getName(), entryLabel(t), why), { key = t.entry.key })
    end
end

-- Called from worldbots.lua when the route planner finds no way to the questgiver:
-- drop the trip right away instead of re-assigning the same unreachable goal for hours.
function quests.dropUnreachable(bot, state, why)
    if state and state.questTrip then
        dropTrip(bot, state, why or 'no route to questgiver', true)
    end
end

local closedQuestZones = nil
local function isClosedZone(zoneId)
    if closedQuestZones == nil then
        closedQuestZones = {}
        local text = xi.settings.map and xi.settings.map.WORLDBOTS_CLOSED_ZONES or ''
        for id in tostring(text):gmatch('%d+') do
            closedQuestZones[tonumber(id)] = true
        end
    end
    return closedQuestZones[zoneId] == true
end

local function isNoRouteZone(charId, zoneId, now)
    local nr = xi.worldbots._noRouteTo and xi.worldbots._noRouteTo[charId]
    return nr ~= nil and (nr[zoneId] or 0) > now
end

-- Story categories (a sponsor's story campaign, worldbots_campaign.lua STORY):
-- 1 nation missions, 2 Zilart, 3 Promathia, 4 Aht Urhgan, 5 quests.
quests.CATEGORIES = { 'nation', 'zilart', 'cop', 'toau', 'quests' }
quests.CATEGORY_TEXT = { 'nation missions', 'Rise of the Zilart missions', 'Chains of Promathia missions',
                         'Treasures of Aht Urhgan missions', 'quests' }

-- Which category a trip counts for.
function quests.categoryOf(kind, entry)
    if kind == 'quest' or kind == 'unlock' then
        return 'quests'
    elseif kind == 'mission' then
        return 'nation'
    end
    return entry.line
end

local function lineByKeyLocal(key)
    for _, line in ipairs(quests.LINES) do
        if line.key == key then
            return line
        end
    end
end

-- Why a story campaign in that category can't get anywhere (nil: it can,
-- now or once it has the levels).
function quests.storyBlocked(bot, cat)
    if cat == 'quests' then
        return nil
    elseif cat == 'nation' then
        local list = quests.catalogue().missions[nationOf(bot)] or {}
        for _, m in ipairs(list) do
            if not offRoute(bot, list, m) and not bot:hasCompletedMission(m.obj.areaId, m.obj.missionId) then
                return nil
            end
        end
        return 'its nation missions are all done'
    end
    local line = lineByKeyLocal(cat)
    if line == nil then
        return 'unknown story'
    end
    if rankOf(bot) < line.rank then
        return string.format('%s needs nation rank %d first (it is rank %d)', line.name, line.rank, rankOf(bot))
    end
    if lineDone(bot, cat) >= #(quests.catalogue().lines[cat] or {}) then
        return line.name .. ' is all done'
    end
    return nil
end

-- A story campaign's next trip in its category (nil: none open yet - its
-- level, usually; the campaign levels meanwhile). Quests: the best worth.
function quests.focusPick(bot, cat, now)
    if cat == 'nation' then
        local m = nationMission(bot)
        return m and { entry = m, kind = 'mission', why = 'rank', score = MISSION_POINTS }
    elseif cat == 'quests' then
        for _, o in ipairs(quests.options(bot, now)) do
            if o.kind == 'quest' then
                return o
            end
        end
        return nil
    end
    local line = lineByKeyLocal(cat)
    local lm = line and lineMission(bot, line)
    return lm and { entry = lm, kind = 'line', why = 'story', score = LINE_POINTS }
end

-- From pickGoal (worldbots.lua), after the campaign: true if it set a goal.
-- focus: a story campaign's category - its next trip in that, no waiting.
function quests.consider(bot, charId, state, zoneId, now, focus)
    -- (focus 'unlock': only an unlock trip - one already under way, or due -
    -- ahead of its campaign; quests.unlockFirst)
    local unlocking = focus == 'unlock'
    if unlocking then
        focus = nil
        local trip = state.questTrip
        if trip and trip.why ~= 'unlock' then
            return false
        end
        if trip == nil then
            -- (no wait between them: one it couldn't do is left alone a
            -- while by unlockPick - recent())
            local _, p = quests.access(bot, state)
            if p == nil or p.why ~= 'unlock' then
                return false
            end
        end
    end
    if bot:getMainLvl() < MIN_LEVEL or not free(bot, charId, state, unlocking) then
        return false
    end

    local t = state.questTrip
    if t then
        if now >= t.startedAt + TRIP_MAX_SEC then
            dropTrip(bot, state, 'it took too long', true)
            return false
        end
        if t.phase == 'errand' then
            if now < t.errandUntil then
                local levelZone = xi.worldbots.internal.pickLevelingZone(bot, zoneId)
                if levelZone then
                    xi.worldbots.internal.setGoal(charId, state, 'level', levelZone)
                    state.goal.untilTime = t.errandUntil
                    return true
                end
            end
            t.phase = 'back'
        end
        if t.phase == 'battlefield' then
            if not (xi.worldbots.bcnm and xi.worldbots.bcnm.busy(charId)) and now >= (t.startedAt or 0) + 60 then
                -- (in no run after all - a run that never started, or a
                -- member whose run was lost: off it)
                dropTrip(bot, state, 'its battlefield fell through', true)
            end
            return false -- (worldbots_bcnm.lua has it; quests.onBattlefieldEnd brings it back)
        end
        if t.phase == 'gather' then
            quests.startBattlefield(bot, charId, state, now)
            return state.questTrip ~= nil
        end
        if t.entry and t.entry.giver and (isClosedZone(t.entry.giver.zone) or isNoRouteZone(charId, t.entry.giver.zone, now)) then
            dropTrip(bot, state, 'questgiver zone unreachable', true)
            return false
        end
        headTo(charId, state, t)
        return true
    end

    local missing, pick
    if focus then
        pick = quests.focusPick(bot, focus, now)
        if pick == nil then
            return false
        end
    elseif now < bot:getCharVar('[WB]QuestNext') and not unlocking then
        return false
    else
        missing, pick = quests.access(bot, state)
    end
    if pick == nil then
        -- (endgame access done - or nothing towards it open at its level: the
        -- rest only when it wants to, the best worth the most)
        if math.random() >= WANT_CHANCE then
            bot:setCharVar('[WB]QuestNext', now + LEISURE_GAP_SEC)
            return false
        end
        local list = quests.options(bot, now)
        if #list == 0 then
            bot:setCharVar('[WB]QuestNext', now + TRIP_GAP_SEC)
            return false
        end
        local total, n = 0, math.min(TOP_PICKS, #list)
        for i = 1, n do
            total = total + list[i].score
        end
        local roll = math.random() * total
        pick = list[n]
        for i = 1, n do
            roll = roll - list[i].score
            if roll <= 0 then
                pick = list[i]
                break
            end
        end
    end
    return quests.startTrip(bot, charId, state, pick, now)
end

-- Off on a trip for pick ({ entry, kind, why, score }). False if its
-- questgiver can't be reached (left alone a while).
function quests.startTrip(bot, charId, state, pick, now)
    if
        pick.entry.giver == nil or
        isClosedZone(pick.entry.giver.zone) or
        isNoRouteZone(charId, pick.entry.giver.zone, now) or
        not quests.mayEnter(bot, pick.entry.giver.zone)
    then
        gaveUp[charId .. ':' .. pick.entry.key] = now
        return false
    end

    state.questTrip = { entry = pick.entry, kind = pick.kind, why = pick.why, score = pick.score, phase = 'go', startedAt = now,
                        errand = pick.kind ~= 'quest' or pick.why == 'unlock' or math.random() < 0.7 }
    state.questTrip.battlefields = battlefieldOf(state.questTrip)
    state.questTrip.bfIndex = 1
    xi.worldbots.party.stopSeeking(charId)
    xi.worldbots.log.event(bot, xi.worldbots.log.DETAIL, 'story', 'quest_set_off',
        string.format('%s set off for %s for %s', bot:getName(), GetBotZoneName(pick.entry.giver.zone) or 'its questgiver', entryLabel(state.questTrip)),
        { key = pick.entry.key, kind = pick.kind, why = pick.why, score = math.floor(pick.score) })
    headTo(charId, state, state.questTrip)
    return true
end

-- In the questgiver's zone (worldbots.lua, a 'quest' goal): where to walk.
function quests.spotFor(state, zoneId)
    local t = state.questTrip
    if t == nil or t.entry.giver == nil or t.entry.giver.zone ~= zoneId then
        return nil
    end
    return { x = t.entry.giver.x, y = t.entry.giver.y, z = t.entry.giver.z }
end

local function stayFor(charId, state, zoneId, sec)
    xi.worldbots.internal.setGoal(charId, state, 'stay', zoneId)
    state.goal.settled   = true
    state.goal.untilTime = GetSystemTime() + sec
end

local function finish(bot, charId, state, now)
    local t = state.questTrip
    local e = t.entry
    local rankBefore = rankOf(bot)
    -- (an unlock quest done before - it unlocked nothing then: just the job)
    local already = t.kind == 'unlock' or
        (t.kind == 'quest' and (e.unlocks or e.teaches) and bot:getQuestStatus(e.areaId, e.obj.questId) == xi.questStatus.QUEST_COMPLETED)
    if not already then
        local ok, done = pcall(function() return e.obj:complete(bot) end)
        if not ok or not done then
            dropTrip(bot, state, ok and 'no room for the reward' or tostring(done), true)
            return
        end
    end
    if e.teaches and not bot:hasLearnedWeaponskill(e.teaches) then
        bot:addLearnedWeaponskill(e.teaches)
        xi.worldbots.log.event(bot, xi.worldbots.log.MILESTONE, 'story', 'ws_learned',
            string.format('%s completed %s and learned the weapon skill %s', bot:getName(), e.name, e.wsName), { ws = e.teaches, quest = e.key })
    end
    if e.unlocks and xi.worldbots.jobs and xi.worldbots.jobs.unlock(charId, e.unlocks) then
        local what = e.unlocks == 0 and 'can now set a support job' or
            string.format('can now be a %s', xi.worldbots.log.jobName and xi.worldbots.log.jobName(e.unlocks) or tostring(e.unlocks))
        xi.worldbots.log.event(bot, xi.worldbots.log.MILESTONE, 'story', 'job_unlocked',
            string.format('%s completed %s and %s', bot:getName(), e.name, what), { key = e.key, job = e.unlocks })
    end
    if t.kind == 'line' then
        bot:setCharVar('[WB]ML_' .. e.line, math.max(lineDone(bot, e.line), e.idx))
        -- (the next one is its current mission: the cutscene that would set it never plays)
        local nextOne = quests.catalogue().lines[e.line][e.idx + 1]
        if nextOne then
            pcall(function() bot:addMission(nextOne.obj.areaId, nextOne.obj.missionId) end)
        end
    end
    if t.kind == 'mission' and e.num == 3 and rankOf(bot) < e.tier + 1 then
        bot:setRank(e.tier + 1) -- (a rank-up some scripts give in a cutscene)
    end
    local counter = (t.kind == 'quest' or t.kind == 'unlock') and '[WB]Quests' or '[WB]Missions'
    bot:setCharVar(counter, bot:getCharVar(counter) + 1)
    if xi.worldbots.campaign and xi.worldbots.campaign.onStoryDone then
        pcall(xi.worldbots.campaign.onStoryDone, bot, quests.categoryOf(t.kind, e))
    end
    state.questTrip = nil
    local _, nextAccess = quests.access(bot, state)
    bot:setCharVar('[WB]QuestNext', now + (nextAccess and ACCESS_GAP_SEC or TRIP_GAP_SEC))

    local rankNow = rankOf(bot)
    local level = (rankNow > rankBefore or (t.kind == 'line')) and xi.worldbots.log.MILESTONE or xi.worldbots.log.NOTABLE
    local what = (t.kind == 'quest' or t.kind == 'unlock') and 'the quest' or 'the mission'
    local text = string.format('%s completed %s %s', bot:getName(), what, entryLabel(t))
    if rankNow > rankBefore then
        text = text .. string.format(' - %s rank %d', NATION_NAMES[nationOf(bot)] or 'nation', rankNow)
    end
    -- (the engine logs each completion itself - quest_completed / mission_completed:
    -- this line only for what it doesn't say, a rank won)
    if rankNow > rankBefore then
        xi.worldbots.log.event(bot, level, 'story', 'mission_done', text,
            { key = e.key, kind = t.kind, why = t.why, rank = rankNow, rank_up = true, line = e.line })
    end
end

-- At the questgiver (worldbots.lua: the walk arrived).
function quests.arrived(bot, charId, state, now, zoneId)
    local t = state.questTrip
    if t == nil then
        state.goal = nil
        return
    end
    if t.phase == 'go' then
        if t.kind == 'unlock' then
            -- (no script: nothing to accept)
        elseif t.kind == 'quest' then
            local st = bot:getQuestStatus(t.entry.areaId, t.entry.obj.questId)
            if st ~= xi.questStatus.QUEST_ACCEPTED and st ~= xi.questStatus.QUEST_COMPLETED then
                pcall(function() t.entry.obj:begin(bot) end)
            end
        else
            pcall(function() t.entry.obj:begin(bot) end) -- (its current mission)
        end
        if t.battlefields then
            t.phase = 'battlefield'
            stayFor(charId, state, zoneId, rnd(TALK_SEC[1], TALK_SEC[2]))
            quests.startBattlefield(bot, charId, state, now)
            return
        end
        t.phase = t.errand and 'errand' or 'back'
        t.errandUntil = now + 60 * rnd(ERRAND_MIN[1], ERRAND_MIN[2])
        stayFor(charId, state, zoneId, rnd(TALK_SEC[1], TALK_SEC[2]))
        return
    end
    if t.phase == 'back' then
        finish(bot, charId, state, now)
        stayFor(charId, state, zoneId, rnd(TALK_SEC[1], TALK_SEC[2]))
    end
end

-----------------------------------
-- Mission battlefields: a party at the same point - friends, then its
-- linkshell, then any bot (decided 2026-11-26)
-----------------------------------

local BF_MAX_PARTY = 6
local BF_MIN_PARTY = 3
local BF_FRIEND_AFFINITY = 50
local BF_GATHER_SEC      = 25 * 60 -- short of a party: wait at the questgiver this long for others on the same mission
local BF_GATHER_STEP_SEC = 60      -- looking again this often

-- Is the other bot at the same point (this mission next) and free?
local function samePoint(other, t)
    if other == nil or other:isDead() or other:getMainLvl() < t.entry.minLvl or other:getPartySize() > 1 then
        return false
    end
    local st = xi.worldbots.internal.peekState(other:getID())
    if st == nil or not free(other, other:getID(), st) then
        return false
    end
    -- (on a trip: only one for this same mission, not already fighting it -
    -- two bots heading for the same battlefield are each other's party)
    if st.questTrip and (st.questTrip.entry.key ~= t.entry.key or st.questTrip.phase == 'battlefield') then
        return false
    end
    if t.kind == 'mission' then
        return nationOf(other) == t.entry.nation and nationMission(other) == t.entry
    end
    for _, line in ipairs(quests.LINES) do
        if line.key == t.entry.line then
            return lineMission(other, line) == t.entry
        end
    end
    return false
end

function quests.startBattlefield(bot, charId, state, now, fixedIds)
    local t = state.questTrip
    local entry = xi.worldbots.bcnm and xi.worldbots.bcnm.missionEntry and xi.worldbots.bcnm.missionEntry(t.battlefields[t.bfIndex or 1])
    if entry == nil then
        dropTrip(bot, state, 'no way to fight its battlefield', true) -- (never done without its fight)
        return
    end
    local ids, seen = { charId }, { [charId] = true }
    local function add(id)
        if #ids < math.min(BF_MAX_PARTY, entry.size) and not seen[id] and IsBotCharacter(id) and samePoint(GetPlayerByID(id), t) then
            seen[id] = true
            table.insert(ids, id)
        end
    end
    if fixedIds then
        ids, seen = {}, {}
        for _, id in ipairs(fixedIds) do
            if GetPlayerByID(id) then
                table.insert(ids, id)
                seen[id] = true
            end
        end
    end
    -- (A wyrm that takes to the air - melee can't touch it there: someone
    -- who deals damage from range comes first, a friend if one's at the same
    -- point, else anyone. Savage's Ouryu, 2026-12-06.)
    local R = xi.worldbots.ranged
    if fixedIds == nil and R and R.fliesIn and R.fliesIn(entry.content) and not R.rangedDealer(bot) then
        local pool = {}
        for _, id in ipairs(GetBotFriendIds(charId, BF_FRIEND_AFFINITY * 10, 20) or {}) do
            table.insert(pool, id)
        end
        for _, b in ipairs(GetBotList and GetBotList() or {}) do
            if b.spawned then
                table.insert(pool, b.charId)
            end
        end
        for _, id in ipairs(pool) do
            if #ids == 1 and R.rangedDealer(GetPlayerByID(id)) then
                add(id)
            end
        end
    end
    for _, id in ipairs(fixedIds and {} or GetBotFriendIds(charId, BF_FRIEND_AFFINITY * 10, 20) or {}) do
        add(id)
    end
    local lsIds = {}
    for _, lsId in ipairs({ xi.worldbots.linkshell.of(charId), xi.worldbots.linkshell.endgameOf(charId) }) do
        local info = lsId > 0 and xi.worldbots.linkshell.info(lsId)
        for _, id in ipairs(info and info.members or {}) do
            table.insert(lsIds, id)
        end
    end
    for _, id in ipairs(fixedIds and {} or lsIds) do
        add(id)
    end
    for _, b in ipairs(fixedIds and {} or GetBotList and GetBotList() or {}) do
        if b.spawned then
            add(b.charId)
        end
    end

    -- For Rank / Zilart Sky-unlock battlefields, allow higher-level (70-75) friends
    -- and linkshell mates who already cleared it to step in as helpers so newer 75s
    -- aren't blocked waiting for 3 solo bots at the exact same mission step.
    local wantMin = math.min(BF_MIN_PARTY, entry.size)
    if fixedIds == nil and #ids < wantMin and (t.kind == 'mission' or (t.entry and (t.entry.line == 'zilart' or t.entry.line == 'cop'))) then
        local function addHelper(id)
            if #ids >= wantMin or seen[id] or not IsBotCharacter(id) then
                return
            end
            local other = GetPlayerByID(id)
            if other == nil or other:isDead() or other:getMainLvl() < math.max(70, t.entry.minLvl or 1) or other:getPartySize() > 1 then
                return
            end
            local st = xi.worldbots.internal.peekState(id)
            if st == nil or st.questTrip ~= nil or not free(other, id, st) then
                return
            end
            seen[id] = true
            table.insert(ids, id)
        end
        for _, id in ipairs(lsIds) do
            addHelper(id)
        end
        for _, id in ipairs(GetBotFriendIds(charId, BF_FRIEND_AFFINITY * 10, 20) or {}) do
            addHelper(id)
        end
        for _, b in ipairs(GetBotList and GetBotList() or {}) do
            if b.spawned then
                addHelper(b.charId)
            end
        end
    end

    if #ids < wantMin then
        -- Not enough at the same point yet: wait here a while (others on
        -- their way for it join), then give up for now.
        if fixedIds == nil and t.phase ~= 'gather' then
            t.phase       = 'gather'
            t.gatherUntil = now + BF_GATHER_SEC
            stayFor(charId, state, bot:getZoneID(), BF_GATHER_STEP_SEC)
            return
        end
        if fixedIds == nil and now < (t.gatherUntil or 0) then
            stayFor(charId, state, bot:getZoneID(), BF_GATHER_STEP_SEC)
            return
        end
        dropTrip(bot, state, 'nobody else at the same point to fight it with yet', true)
        return
    end
    -- (the battlefield's own rules for entry: each member on the mission)
    for _, id in ipairs(ids) do
        local m = GetPlayerByID(id)
        if m and id ~= charId then
            pcall(function() t.entry.obj:begin(m) end)
        end
        if m and entry.content.requiredMissionStatus then
            pcall(function() m:setMissionStatus(entry.content.missionStatusArea or m:getNation(), entry.content.requiredMissionStatus) end)
        end
    end
    local run, why = xi.worldbots.bcnm.start(entry, ids, now, false, { noOrb = true, mission = t.entry.key })
    if run == nil then
        dropTrip(bot, state, 'could not start its battlefield', true)
        xi.worldbots.log.event(bot, xi.worldbots.log.DETAIL, 'story', 'mission_bf_skipped',
            string.format('%s could not get a party into %s (%s)', bot:getName(), entry.name, tostring(why)), { key = t.entry.key })
        return
    end
    t.runMembers = ids
    t.phase      = 'battlefield'
    for _, id in ipairs(ids) do
        local st = id ~= charId and xi.worldbots.internal.peekState(id)
        if st and st.questTrip and st.questTrip.entry.key == t.entry.key then
            st.questTrip.phase = 'battlefield' -- (its own trip: this run)
        end
    end
    xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'story', 'mission_bf',
        string.format('%s took %d others to %s for %s', bot:getName(), #ids - 1, xi.worldbots.bcnm.title(entry.id), entryLabel(t)),
        { key = t.entry.key, members = #ids })
end

-- A run ended (worldbots_bcnm.lua endRun): a mission battlefield won - each
-- member on that mission completes it (the leader hands in back at the
-- questgiver, as players report back; the others count it done there and then).
function quests.onBattlefieldEnd(run, outcome)
    if not run.missionKey then
        return
    end
    local leaderState = xi.worldbots.internal.peekState(run.leaderId)
    local t = leaderState and leaderState.questTrip
    if t and t.entry.key == run.missionKey then
        if outcome == 'won' and t.battlefields and (t.bfIndex or 1) < #t.battlefields then
            -- (more to fight for this one - Ark Angels: the next, the same party)
            t.bfIndex = (t.bfIndex or 1) + 1
            local leader = GetPlayerByID(run.leaderId)
            if leader then
                quests.startBattlefield(leader, run.leaderId, leaderState, GetSystemTime(), run.members)
            end
            return
        elseif outcome == 'won' then
            t.phase = 'back'
        else
            local leader = GetPlayerByID(run.leaderId)
            if leader then
                dropTrip(leader, leaderState, 'lost the battlefield', true)
            end
        end
    end
    if outcome ~= 'won' then
        for _, id in ipairs(run.members) do
            local mState = id ~= run.leaderId and xi.worldbots.internal.peekState(id)
            local m = mState and GetPlayerByID(id)
            if m and mState.questTrip and mState.questTrip.entry.key == run.missionKey then
                dropTrip(m, mState, 'lost the battlefield', true)
            end
        end
        return
    end
    if t == nil then
        return
    end
    for _, id in ipairs(run.members) do
        local m = GetPlayerByID(id)
        if m and id ~= run.leaderId then
            local mState = xi.worldbots.internal.peekState(id)
            local fake = { entry = t.entry, kind = t.kind, why = 'story', phase = 'back', startedAt = GetSystemTime() }
            if mState and mState.questTrip and mState.questTrip.entry.key == t.entry.key then
                mState.questTrip.phase = 'back' -- (its own trip for it: hands in now)
                finish(m, id, mState, GetSystemTime())
            elseif mState and not mState.questTrip then
                mState.questTrip = fake
                finish(m, id, mState, GetSystemTime())
            end
        end
    end
end

-----------------------------------
-- For the website and the console
-----------------------------------

-- Console (!worldbot story census): why online bots are or aren't on a
-- quest / mission right now, and which mission battlefields bots are waiting at.
function quests.census(now)
    local out = { bots = 0, why = {}, goals = {}, bfWant = {}, overdue = {} }
    local function count(t, k)
        t[k] = (t[k] or 0) + 1
    end
    for _, b in ipairs(GetBotList and GetBotList() or {}) do
        local bot = b.spawned and GetPlayerByID(b.charId)
        if bot and bot:getMainLvl() >= MIN_LEVEL then
            out.bots = out.bots + 1
            local st = xi.worldbots.internal.peekState(b.charId)
            local why
            if st == nil then
                why = 'no state'
            elseif bot:getPartySize() > 1 then
                why = 'in a party'
            elseif xi.worldbots.campaign and xi.worldbots.campaign.get(bot) then
                why = 'campaign'
            elseif xi.worldbots.endgame and xi.worldbots.endgame.busy and xi.worldbots.endgame.busy(b.charId) then
                why = 'endgame'
            elseif xi.worldbots.bcnm and xi.worldbots.bcnm.busy(b.charId) then
                why = 'bcnm'
            elseif xi.worldbots.hire and xi.worldbots.hire.isHired(st) then
                why = 'hired'
            elseif st.questTrip then
                why = 'trip:' .. tostring(st.questTrip.phase)
            elseif now < bot:getCharVar('[WB]QuestNext') then
                why = 'resting between trips'
            else
                why = 'due, goal not re-picked yet'
                local g = st.goal and st.goal.kind or 'none'
                count(out.goals, g)
                table.insert(out.overdue, { id = b.charId, name = bot:getName(), late = now - bot:getCharVar('[WB]QuestNext'), goal = g })
            end
            count(out.why, why)
            -- the mission it would go for: does it end in a battlefield?
            local pick = nil
            local _, acc = quests.access(bot)
            pick = acc
            if pick == nil then
                local nm = nationMission(bot)
                pick = nm and { entry = nm, kind = 'mission' }
            end
            if pick and battlefieldOf({ entry = pick.entry, kind = pick.kind }) then
                local k = pick.entry.name .. ' (lv ' .. tostring(pick.entry.minLvl) .. ')'
                count(out.bfWant, k)
                out.bfWho = out.bfWho or {}
                out.bfWho[k] = (out.bfWho[k] or '') .. ' ' .. b.charId .. ':' .. why
            end
        end
    end
    table.sort(out.overdue, function(a, b) return a.late > b.late end)
    return out
end

-- Its story so far: { rank, nation, quests, missions, lines = { key = { done, total } } }.
function quests.summary(bot)
    local missing = quests.access(bot)
    local out = { rank = rankOf(bot), nation = nationOf(bot), quests = bot:getCharVar('[WB]Quests'),
                  missions = bot:getCharVar('[WB]Missions'), lines = {}, access = missing }
    for _, line in ipairs(quests.LINES) do
        out.lines[line.key] = { done = lineDone(bot, line.key), total = #(quests.catalogue().lines[line.key] or {}) }
    end
    return out
end

function quests.describe(state)
    local t = state and state.questTrip
    if t == nil then
        return nil
    end
    local where = ({ go = 'on the way to the questgiver', errand = 'out doing it', back = 'reporting back', battlefield = 'in its battlefield', gather = 'waiting at the questgiver for others on the same mission' })[t.phase] or t.phase
    return string.format('%s %s (%s)', t.kind, entryLabel(t), where)
end

return quests

