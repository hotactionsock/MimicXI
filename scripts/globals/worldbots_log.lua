-----------------------------------
-- xi.worldbots.log - the Lua half of the bot activity log.
--
-- The engine logs what it does itself (created, learned a spell, equipped,
-- obtained, sold, tossed, used an item, unlocked or changed jobs, logged on or off -
-- see src/map/utils/botlog.h). This module logs what only the AI knows about:
-- level-ups, careers, deaths, home points, trips and arrivals, hunt summaries,
-- parties, skillchains and magic bursts - and names the quests and missions
-- the engine reports (log.progress).
--
-- Levels: 1 milestone, 2 notable, 3 detail (map.WORLDBOTS_LOG_LEVEL decides
-- what's kept). Every line is a ready-to-show sentence plus a flat table of
-- facts the website can use.
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.log = xi.worldbots.log or {}

local log = xi.worldbots.log

log.MILESTONE = 1
log.NOTABLE   = 2
log.DETAIL    = 3

local HUNT_SUMMARY_SEC = 30 * 60 -- a hunt summary at least this often while camping

local JOB_NAMES =
{
    'Warrior', 'Monk', 'White Mage', 'Black Mage', 'Red Mage', 'Thief', 'Paladin', 'Dark Knight',
    'Beastmaster', 'Bard', 'Ranger', 'Samurai', 'Ninja', 'Dragoon', 'Summoner', 'Blue Mage',
    'Corsair', 'Puppetmaster', 'Dancer', 'Scholar', 'Geomancer', 'Rune Fencer',
}

local SKILLCHAIN_NAMES =
{
    'Transfixion', 'Compression', 'Liquefaction', 'Scission', 'Reverberation', 'Detonation',
    'Induration', 'Impaction', 'Gravitation', 'Distortion', 'Fusion', 'Fragmentation',
    'Light', 'Darkness', 'Light', 'Darkness',
}

function log.jobName(job)
    return JOB_NAMES[job] or 'adventurer'
end

function log.skillchainName(element)
    return SKILLCHAIN_NAMES[element] or 'a skillchain'
end

-- "Goblin_Thug" -> "Goblin Thug" (engine names of mobs and NPCs).
function log.humanName(name)
    -- FATE mobs carry the game client's own (Shift-JIS) symbols in their names:
    -- a 0xA6 FATE icon in front, 0x81 0x9A stars for bosses. Those aren't UTF-8
    -- and the log can't store them: stars become a UTF-8 star (written as a
    -- placeholder first so the byte strip below leaves it alone), the rest go.
    local text = string.gsub(name or '', '\129\154', '\1')
    text = string.gsub(text, '[\128-\255]', '')
    text = string.gsub(text, '^DE_', '') -- dynamic entities (FATE mobs etc.) are named "DE_<name>"
    text = string.gsub(text, '\1', '\226\152\133')

    return (string.gsub(text, '_', ' '))
end

local function withCommas(n)
    local s = tostring(math.floor(n))
    local result = s:reverse():gsub('(%d%d%d)', '%1,'):reverse()
    return (result:gsub('^,', ''))
end

-- Logs one event for a bot entity.
-- Milestones worth a celebration from friends close by (social.celebrate):
-- what to call it, or nil.
local function celebration(event, data, level)
    data = data or {}
    if event == 'level_up' and data.level then
        if data.level >= 75 then
            return 'reaching level 75'
        elseif data.level % 10 == 0 then
            return string.format('reaching level %d', data.level)
        end
    elseif event == 'nm_defeated' and data.nm then
        return 'defeating ' .. data.nm
    elseif event == 'casket' and level == log.NOTABLE then
        return 'a lucky casket'
    elseif event == 'artifact' then
        return 'new artifact gear'
    elseif event == 'founded' and data.name then
        return 'founding ' .. data.name
    end

    return nil
end

-- Its best weapon skill hit ('[WB]WsBest', '[WB]WsBestId'): the website's
-- fun facts ("Hardest hitter", asked for 2026-11-25). A new best of
-- WS_RECORD_LOG_MIN or more goes in its log too (ws_record: which weapon
-- skill, on what).
local WS_RECORD_LOG_MIN = 300
local wsNames = nil

local function wsName(wsId)
    if wsNames == nil then
        wsNames = {}
        for key, id in pairs(xi.weaponskill or {}) do
            wsNames[id] = (key:lower():gsub('_', ' '):gsub('(%a)(%w*)', function(a, b) return a:upper() .. b end))
        end
    end
    return wsNames[wsId] or 'a weapon skill'
end

function log.wsHit(bot, target, wsId, damage)
    if not IsBotCharacter(bot:getID()) then
        return
    end
    if xi.worldbots.usage and xi.worldbots.usage.wsDamage then
        xi.worldbots.usage.wsDamage(bot, wsId, damage)
    end
    if damage <= 0 or damage <= bot:getCharVar('[WB]WsBest') then
        return
    end
    bot:setCharVar('[WB]WsBest', damage)
    bot:setCharVar('[WB]WsBestId', wsId or 0)
    if damage >= WS_RECORD_LOG_MIN then
        local ws, mob = wsName(wsId), string.gsub(target:getName(), '_', ' ')
        log.event(bot, log.NOTABLE, 'combat', 'ws_record',
            string.format('%s hit %s for %d damage with %s - its hardest yet', bot:getName(), mob, damage, ws),
            { damage = damage, ws_id = wsId, ws = ws, mob = mob, mob_id = target:getID(), level = bot:getMainLvl(), job = bot:getMainJob() })
    end
end

function log.event(bot, level, category, event, message, data)
    LogBotEvent(bot:getID(), level, category, event, message, data)

    -- A big moment (a level, an NM or a battlefield won...) on camera: in close.
    if level == log.MILESTONE and xi.botcam and xi.botcam.shot then
        xi.botcam.shot(bot, 'close')
    end

    local what = xi.worldbots.social and xi.worldbots.social.celebrate and celebration(event, data, level)
    if what then
        xi.worldbots.social.celebrate(bot, bot:getID(), what, GetSystemTime())
    end
end

-- Per-tick: level-ups (per job) and the periodic hunt summary.
function log.tick(bot, state, now)
    local job   = bot:getMainJob()
    -- The job's real level, not getMainLvl(): that drops under Level Sync or
    -- a zone's cap, and climbing back would read as a level-up each time.
    local level = bot:getJobLevel(job)

    -- First sight (spawn, script reload): remember, don't log.
    if state.logJob ~= job then
        state.logJob, state.logLevel = job, level
    elseif level > (state.logLevel or level) then
        log.event(bot, log.MILESTONE, 'level', 'level_up',
            string.format('%s reached level %d %s', bot:getName(), level, log.jobName(job)),
            { job = job, level = level })
        state.logLevel = level
        xi.worldbots.social.onLevelUp(bot, bot:getID(), state, now)
        if xi.worldbots.relations then
            xi.worldbots.relations.onLevelUp(bot:getID())
        end
    elseif level < state.logLevel then
        state.logLevel = level -- de-levelled; not a milestone
    end

    state.nextHuntSummaryAt = state.nextHuntSummaryAt or (now + HUNT_SUMMARY_SEC)
    if now >= state.nextHuntSummaryAt then
        state.nextHuntSummaryAt = now + HUNT_SUMMARY_SEC
        log.huntSummary(bot, bot:getZoneID())
    end
end

-- "Testbot defeated 34 monsters in Valkurm Dunes, earning 4,210 EXP" - for
-- the hunting done since the last summary (none = nothing logged).
function log.huntSummary(bot, zoneId)
    local progress = TakeBotHuntProgress(bot:getID())
    if progress.kills == 0 and progress.exp == 0 then
        return
    end

    -- Remember that this zone pays off (worldbots_memory.lua).
    xi.worldbots.memory.recordHunt(bot:getID(), zoneId, progress.exp)

    local zoneName = GetBotZoneName(zoneId)
    log.event(bot, log.NOTABLE, 'combat', 'hunt_summary',
        string.format('%s defeated %d monster%s in %s, earning %s EXP', bot:getName(), progress.kills,
            progress.kills == 1 and '' or 's', zoneName, withCommas(progress.exp)),
        { zone_id = zoneId, zone = zoneName, kills = progress.kills, exp = progress.exp })
end

-- Crossed into a new zone: close the old zone's hunt summary, note the arrival.
function log.arrived(bot, fromZoneId, toZoneId)
    if fromZoneId then
        log.huntSummary(bot, fromZoneId)
    end

    local zoneName = GetBotZoneName(toZoneId)
    log.event(bot, log.NOTABLE, 'travel', 'arrived', string.format('%s arrived in %s', bot:getName(), zoneName),
        { zone_id = toZoneId, zone = zoneName, from_zone_id = fromZoneId or 0 })
end

-- A new goal that means a trip (only logged when it leads somewhere else).
local GOAL_PHRASES =
{
    level = 'set off for %s to train',
    home  = 'headed home to %s',
    zone  = 'set off for %s',
    sell  = 'headed to %s to sell their loot',
    shop  = 'headed to %s to go shopping',
    nm    = 'set off for %s to hunt a notorious monster',
    jobs  = 'headed to %s to change jobs',
    party = 'set off to meet their party in %s',
    logoff = 'headed home to %s to call it a day',
    ah     = 'headed to the auction house in %s',
    craft  = 'headed to %s to do some crafting',
}

-- The same goal again within GOAL_REPEAT_SEC isn't news: a bot caught
-- re-picking it (no way there, picked again at once) logged "set off to meet
-- their party in Yhoator Jungle" 6,238 times in 48 minutes.
local GOAL_REPEAT_SEC = 60
local lastGoal = {} -- charId -> { key, at }

-- Goal lines muted for a bot this second (log.muteGoals): a battlefield
-- party forming sets everyone a training / meet-the-party goal for the
-- moment before the run takes them off to the fight.
local goalMuted = {}

function log.muteGoals(charId)
    goalMuted[charId] = GetSystemTime()
end

function log.goal(bot, kind, zoneId)
    local phrase = GOAL_PHRASES[kind]
    if phrase == nil or zoneId == bot:getZoneID() or goalMuted[bot:getID()] == GetSystemTime() then
        return
    end

    local now, key, last = GetSystemTime(), kind .. ':' .. zoneId, lastGoal[bot:getID()]
    if last and last.key == key and now - last.at < GOAL_REPEAT_SEC then
        return
    end
    lastGoal[bot:getID()] = { key = key, at = now }

    local zoneName = GetBotZoneName(zoneId)
    log.event(bot, log.NOTABLE, 'travel', 'goal_' .. kind, bot:getName() .. ' ' .. string.format(phrase, zoneName),
        { goal = kind, zone_id = zoneId, zone = zoneName })
end

function log.died(bot, foeName)
    local zoneName = GetBotZoneName(bot:getZoneID())
    local message  = foeName and foeName ~= '' and
        string.format('%s was defeated by %s in %s', bot:getName(), foeName, zoneName) or
        string.format('%s was defeated in %s', bot:getName(), zoneName)

    log.event(bot, log.MILESTONE, 'death', 'died', message,
        { zone_id = bot:getZoneID(), zone = zoneName, foe = foeName or '', level = bot:getMainLvl(), job = bot:getMainJob() })
end

function log.homePoint(bot)
    local zoneName = GetBotZoneName(bot:getZoneID())
    log.event(bot, log.NOTABLE, 'travel', 'home_point', string.format('%s set their home point in %s', bot:getName(), zoneName),
        { zone_id = bot:getZoneID(), zone = zoneName })
end

function log.career(bot, job)
    log.event(bot, log.MILESTONE, 'job', 'career', string.format('%s set out to become a %s', bot:getName(), log.jobName(job)),
        { job = job })
end

function log.secondCareer(bot, job, career)
    log.event(bot, log.MILESTONE, 'job', 'second_career',
        string.format('%s took up %s as a second main job alongside %s', bot:getName(), log.jobName(job), log.jobName(career)),
        { job = job, career = career })
end

-- The main jobs it settled on (worldbots_jobs.lua jobs.mains): names are
-- job abbreviations, career first.
function log.mains(bot, names, why)
    log.event(bot, log.NOTABLE, 'job', 'mains',
        string.format('%s settled on their main jobs: %s - %s', bot:getName(), table.concat(names, ', '), why),
        { mains = table.concat(names, ','), why = why })
end

function log.joinedParty(bot, leaderName, role, size)
    log.event(bot, log.NOTABLE, 'party', 'joined',
        string.format('%s joined %s\'s party (%d members) as %s', bot:getName(), leaderName, size, role == 'damage' and 'a damage dealer' or 'the ' .. role),
        { leader = leaderName, role = role, size = size })
end

function log.formedParty(bot, size)
    log.event(bot, log.NOTABLE, 'party', 'formed', string.format('%s formed a party of %d', bot:getName(), size), { size = size })
end

function log.leftParty(bot, reason, minutes)
    log.event(bot, log.NOTABLE, 'party', 'left',
        string.format('%s left their party after %d minute%s (%s)', bot:getName(), minutes, minutes == 1 and '' or 's', reason),
        { reason = reason, minutes = minutes })
end

function log.spellShopping(bot, zoneName, missing, leftParty)
    log.event(bot, log.NOTABLE, 'travel', 'goal_spells',
        string.format("%s %sheaded to %s to buy spells (%d new spells they can cast)", bot:getName(),
            leftParty and 'left their party and ' or '', zoneName, missing),
        { zone = zoneName, missing = missing, left_party = leftParty or false })
end

function log.hired(bot, playerName)
    log.event(bot, log.NOTABLE, 'party', 'hired', string.format('%s joined %s\'s party', bot:getName(), playerName),
        { player = playerName, level = bot:getMainLvl(), job = bot:getMainJob() })
end

function log.synced(bot, level, playerName)
    log.event(bot, log.DETAIL, 'party', 'synced', string.format('%s was level-synced to %d to match %s', bot:getName(), level, playerName),
        { level = level, player = playerName })
end

function log.dismissed(bot, playerName, reason, minutes)
    log.event(bot, log.NOTABLE, 'party', 'dismissed',
        string.format('%s left %s\'s party after %d minute%s (%s)', bot:getName(), playerName, minutes, minutes == 1 and '' or 's', reason),
        { player = playerName, reason = reason, minutes = minutes })
end

function log.changedPlan(bot, hereName, plannedName)
    log.event(bot, log.NOTABLE, 'travel', 'changed_plan',
        string.format('%s decided to train in %s instead of travelling on to %s', bot:getName(), hereName, plannedName),
        { zone = hereName, planned = plannedName })
end

function log.gaveUpRoute(bot, zoneName, deaths)
    log.event(bot, log.NOTABLE, 'travel', 'gave_up_route',
        string.format('%s gave up on getting to %s after dying on the way %d time%s', bot:getName(), zoneName, deaths, deaths == 1 and '' or 's'),
        { zone = zoneName, deaths = deaths })
end

function log.gaveUpCamp(bot, zoneName)
    log.event(bot, log.NOTABLE, 'travel', 'gave_up_camp', string.format('%s stopped using a camp in %s that kept getting them killed', bot:getName(), zoneName),
        { zone = zoneName })
end

function log.unstuck(bot, zoneName, kind)
    log.event(bot, log.NOTABLE, 'travel', 'unstuck', string.format('%s got stuck in %s and warped to their home point', bot:getName(), zoneName),
        { zone = zoneName, kind = kind, x = math.floor(bot:getXPos()), y = math.floor(bot:getYPos()), z = math.floor(bot:getZPos()) })
end

function log.movedCamp(bot, zoneName)
    log.event(bot, log.DETAIL, 'travel', 'moved_camp', string.format('%s moved to a busier camp in %s', bot:getName(), zoneName),
        { zone = zoneName })
end

local NM_METHODS =
{
    up      = 'it is up now',
    lottery = 'camping its placeholders',
    window  = 'waiting for its spawn window',
    pop     = 'bringing the item that calls it',
    wait    = 'waiting at its spawn for it to appear',
}

function log.nmCamp(bot, nmName, itemName, zoneName, mode)
    log.event(bot, log.NOTABLE, 'combat', 'nm_camp',
        itemName and string.format('%s went after %s in %s for its %s (%s)', bot:getName(), nmName, zoneName, itemName, NM_METHODS[mode] or mode) or
            string.format('%s went after %s in %s (%s)', bot:getName(), nmName, zoneName, NM_METHODS[mode] or mode),
        { nm = nmName, item = itemName, zone = zoneName, method = mode })
end

-- Came across an NM while levelling and went for it (worldbots_nm.lua).
function log.nmSpotted(bot, nmName, itemName)
    local text = itemName and string.format('%s spotted %s nearby and went for its %s', bot:getName(), nmName, itemName) or
        string.format('%s spotted %s nearby and went for it', bot:getName(), nmName)
    log.event(bot, log.NOTABLE, 'combat', 'nm_spotted', text, { nm = nmName, item = itemName })
end

function log.nmResult(bot, nmName, outcome)
    local level = outcome == 'defeated' and log.MILESTONE or log.NOTABLE
    local text  = outcome == 'defeated' and string.format('%s defeated the notorious monster %s', bot:getName(), nmName) or
        string.format('%s stopped hunting %s (%s)', bot:getName(), nmName, outcome)
    log.event(bot, level, 'combat', outcome == 'defeated' and 'nm_defeated' or 'nm_ended', text, { nm = nmName, outcome = outcome })
end

-----------------------------------
-- Quests and missions (called by the engine for bots - botprogress.h). The
-- engine says what changed; this names it from the game's own id tables.
-----------------------------------

local QUEST_AREA_NAMES =
{
    sandoria = 'San d\'Oria', bastok = 'Bastok', windurst = 'Windurst', jeuno = 'Jeuno', otherAreas = 'Other Areas',
    outlands = 'Outlands', ahtUrhgan = 'Aht Urhgan', crystalWar = 'Crystal War', abyssea = 'Abyssea',
    adoulin = 'Adoulin', coalition = 'Coalition',
}

local MISSION_AREA_NAMES =
{
    sandoria = 'San d\'Oria Missions', bastok = 'Bastok Missions', windurst = 'Windurst Missions',
    zilart = 'Rise of the Zilart', toau = 'Treasures of Aht Urhgan', wotg = 'Wings of the Goddess',
    cop = 'Chains of Promathia', assault = 'Assault', campaign = 'Campaign', acp = 'A Crystalline Prophecy',
    amk = 'A Moogle Kupo d\'Etat', asa = 'A Shantotto Ascension', soa = 'Seekers of Adoulin',
    rov = 'Rhapsodies of Vana\'diel', tvr = 'The Voracious Resurgence',
}

-- Little words stay lower case in a title, unless they start it.
local SMALL_WORDS = { a = true, an = true, ['and'] = true, at = true, ['for'] = true, from = true, ['in'] = true,
    of = true, on = true, ['or'] = true, the = true, to = true, with = true }

-- "THE_RITES_OF_LIFE" -> "The Rites of Life" (the id tables have no apostrophes).
local function titleCase(key)
    local words = {}
    for word in string.gmatch(key, '[^_]+') do
        local lower = word:lower()
        if word:match('^[IVX]+$') then
            table.insert(words, word) -- roman numerals stay as they are
        elseif #words > 0 and SMALL_WORDS[lower] then
            table.insert(words, lower)
        else
            table.insert(words, lower:sub(1, 1):upper() .. lower:sub(2))
        end
    end

    return table.concat(words, ' ')
end

local function nameIn(tables, id)
    for _, ids in ipairs(tables) do
        for key, value in pairs(ids or {}) do
            if value == id then
                return titleCase(key)
            end
        end
    end

    return nil
end

local PROGRESS =
{
    quest_started     = { what = 'quest',   verb = 'took on',      level = log.NOTABLE },
    quest_completed   = { what = 'quest',   verb = 'completed',    level = log.NOTABLE },
    mission_started   = { what = 'mission', verb = 'began',        level = log.NOTABLE },
    mission_completed = { what = 'mission', verb = 'completed',    level = log.MILESTONE },
}

-- (the engine logs every addMission / addQuest: a mission made current when
-- the last one was handed in, and again when the bot begins it at the
-- questgiver, would show twice)
local PROGRESS_REPEAT_SEC = 10 * 60
local lastProgress = {}

function log.progress(bot, event, logId, id)
    local kind = PROGRESS[event]
    if kind == nil then
        return
    end

    local now, key = GetSystemTime(), string.format('%s:%d:%d', event, logId, id)
    local seen = lastProgress[bot:getID()]
    if seen and seen[key] and now - seen[key] < PROGRESS_REPEAT_SEC then
        return
    end
    lastProgress[bot:getID()] = seen or {}
    lastProgress[bot:getID()][key] = now

    local area, name, areaName
    if kind.what == 'quest' then
        area     = xi.quest.area and xi.quest.area[logId]
        name     = area and nameIn({ xi.quest.id[area] }, id)
        areaName = QUEST_AREA_NAMES[area] or area
    else
        if id == 65535 then
            return -- "no mission" (a nation's log cleared)
        end

        area     = xi.mission.area and xi.mission.area[logId]
        name     = area and nameIn({ xi.mission.id[area], logId <= 2 and xi.mission.id.nation or nil }, id)
        areaName = MISSION_AREA_NAMES[area] or area
    end

    name = name or string.format('#%d', id)
    log.event(bot, kind.level, kind.what, event,
        string.format('%s %s the %s "%s"%s', bot:getName(), kind.verb, kind.what, name, areaName and string.format(' (%s)', areaName) or ''),
        { log_id = logId, id = id, name = name, area = areaName or '' })
end

function log.skillchain(bot, wsName, element)
    log.event(bot, log.DETAIL, 'combat', 'skillchain',
        string.format('%s closed %s with %s', bot:getName(), log.skillchainName(element), wsName),
        { weaponskill = wsName, skillchain = element })
end

function log.magicBurst(bot, spellName)
    log.event(bot, log.DETAIL, 'combat', 'magic_burst', string.format('%s magic burst with %s', bot:getName(), spellName),
        { spell = spellName })
end

return log
