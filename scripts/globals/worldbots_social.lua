-----------------------------------
-- xi.worldbots.social - small human touches.
--
-- Emotes at the right moments (through the real emote handler, so everyone
-- nearby sees them like a player's):
--   * /cheer at a party member who levels up (and /joy from the one who did)
--   * /bow on joining a party or being hired, /wave goodbye on leaving
--   * /wave at a real player passing close by (each player once in a while)
--   * /panic at low HP in a fight, /sigh back at the home point after dying
--   * /hurray after defeating a notorious monster
--   * in a city chat circle: an opening /wave, then the odd /laugh, /yes,
--     /no, /smile, /clap, /think and, now and then, a /dance
-- Every emote is rate-limited per bot so nobody spams.
--
-- /away: a small, fixed share of bots (AWAY_SHARE) mark themselves away
-- while idling in a city, like players parked in town.
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.social = xi.worldbots.social or {}

local social = xi.worldbots.social

local EMOTE_COOLDOWN_SEC   = 20      -- at most one emote per bot this often
local WAVE_RADIUS_YALMS    = 12
local WAVE_CHANCE          = 0.35    -- chance to wave at a newly-near player
local WAVE_SAME_PLAYER_SEC = 10 * 60 -- don't wave at the same player again for this long
local CHEER_CHANCE         = 0.6
local PANIC_HPP            = 25
local PANIC_CHANCE         = 0.35
local CHAT_EMOTE_MIN_SEC   = 30
local CHAT_EMOTE_MAX_SEC   = 75
local AWAY_SHARE           = 7       -- 1 in this many bots uses /away when idle in town
local SCAN_SEC             = 3

local CHAT_EMOTES = { 'LAUGH', 'YES', 'NO', 'SMILE', 'CLAP', 'THINK', 'LAUGH', 'YES' }

local function socialState(state)
    state.social = state.social or { wavedAt = {} }
    return state.social
end

-- Plays an emote if the bot hasn't emoted lately. True if it did.
function social.emote(bot, charId, state, now, name, targetId, force)
    local s = socialState(state)
    if not force and now < (s.nextEmoteAt or 0) then
        return false
    end

    local emote = xi.emote[name]
    if emote == nil or not BotEmote(charId, emote, targetId or 0, true) then
        return false
    end

    s.nextEmoteAt = now + EMOTE_COOLDOWN_SEC
    return true
end

-- A bot levelled up: it rejoices, nearby party bots cheer it.
function social.onLevelUp(bot, charId, state, now)
    social.emote(bot, charId, state, now, 'JOY', nil, true)

    for _, m in ipairs(GetBotParty(charId) or {}) do
        if
            m.isBot and
            m.charId ~= charId and
            not m.dead and
            m.zoneId == bot:getZoneID()
        then
            local member = GetPlayerByID(m.charId)
            if member and math.randomFloat(0, 1) < CHEER_CHANCE then
                local memberState = xi.worldbots.internal.getState(m.charId, now)
                social.emote(member, m.charId, memberState, now, 'CHEER', charId)
            end
        end
    end
end

function social.onJoinedParty(bot, charId, state, now, leaderId)
    social.emote(bot, charId, state, now, 'BOW', leaderId, true)
end

function social.onLeftParty(bot, charId, state, now)
    social.emote(bot, charId, state, now, 'WAVE', nil, true)
end

function social.onDied(state)
    socialState(state).sighPending = true
end

function social.onNMDefeated(bot, charId, state, now)
    social.emote(bot, charId, state, now, 'HURRAY', nil, true)
end

function social.onChatStart(bot, charId, state, now)
    social.emote(bot, charId, state, now, 'WAVE')
    socialState(state).nextChatEmoteAt = now + math.random(CHAT_EMOTE_MIN_SEC, CHAT_EMOTE_MAX_SEC)
end

-- A milestone (worldbots_log.lua: a level 10/20/.../75, an NM beaten, a rare
-- casket, artifact gear, a linkshell founded): friends, linkshell mates and
-- party members close by - and not busy fighting - cheer, clap or praise it,
-- and it bows back. Logged ('celebrated') when anyone joined in.
local CELEBRATE_RADIUS   = 30
local CELEBRATE_AFFINITY = 20 -- how much a bot must like it to bother
local CELEBRATE_EMOTES   = { 'CHEER', 'CLAP', 'PRAISE', 'CHEER', 'CLAP' }

function social.celebrate(bot, charId, what, now)
    local zone = bot:getZone()
    if zone == nil then
        return
    end

    local partyIds = {}
    for _, m in ipairs(GetBotParty(charId) or {}) do
        partyIds[m.charId] = true
    end

    local who, whoIds = {}, {}
    for _, other in pairs(zone:getPlayers() or {}) do
        local otherId    = other:getID()
        local otherState = otherId ~= charId and xi.worldbots.internal.peekState(otherId) -- (bots only)
        if
            otherState and
            not other:isDead() and
            not other:isEngaged() and
            bot:checkDistance(other) <= CELEBRATE_RADIUS
        then
            local close = partyIds[otherId] or
                (xi.worldbots.linkshell and xi.worldbots.linkshell.mates(charId, otherId)) or
                (xi.worldbots.relations and xi.worldbots.relations.affinity(other, charId) >= CELEBRATE_AFFINITY)
            if close and social.emote(other, otherId, otherState, now, CELEBRATE_EMOTES[math.random(#CELEBRATE_EMOTES)], charId) then
                table.insert(who, xi.worldbots.log.humanName(other:getName()))
                table.insert(whoIds, otherId)
            end
        end
    end

    if #who == 0 then
        return
    end

    local state = xi.worldbots.internal.peekState(charId)
    if state then
        social.emote(bot, charId, state, now, 'BOW', nil, true)
    end

    local names = #who == 1 and who[1] or (table.concat(who, ', ', 1, #who - 1) .. ' and ' .. who[#who])
    xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'social', 'celebrated',
        string.format('%s cheered %s on %s', names, bot:getName(), what),
        { what = what, by = table.concat(who, ','), by_ids = table.concat(whoIds, ',') }) -- (lists as text: the log keeps scalars)
end

-----------------------------------
-- Gatherings: scheduled meetups, worked out from the clock alone so the
-- website (chronicle.py) shows the same timetable:
--   * the Jeuno social - every JEUNO_EVERY_SEC in Lower Jeuno, a crowd with
--     plenty of dancing: sociable bots of JEUNO_MIN_LEVEL+ may go
--   * linkshell meetings - once a day per linkshell (its hour and city from
--     its number): online members usually go
-- Each lasts GATHERING_SEC. A bot decides once per gathering (pickGoal in
-- worldbots.lua): not when partied, hired or on a campaign; it travels there,
-- stands in a circle at the spot until it ends and logs that it came.
-----------------------------------
local GATHERING_SEC    = 30 * 60
local JOIN_LEAD_SEC    = 15 * 60 -- set off up to this long before it starts
local JOIN_LATE_SEC    = 10 * 60 -- ...and no later than this before it ends
local JEUNO_EVERY_SEC  = 3 * 60 * 60
local JEUNO_MIN_LEVEL  = 25
local JEUNO_SOCIABLE   = 0.55
local JEUNO_CHANCE     = 0.35
local LS_CHANCE        = 0.8
local LS_CITIES        = { xi.zone.SOUTHERN_SAN_DORIA, xi.zone.BASTOK_MARKETS, xi.zone.WINDURST_WOODS }
local DANCE_SHARE      = 0.45   -- of chat emotes at the Jeuno social (0.08 elsewhere)

social.GATHERING_SEC = GATHERING_SEC

-- The linkshell meeting's start (seconds into the UTC day) and city.
local function lsMeeting(lsId)
    return ((lsId * 7 + 3) % 24) * 3600, LS_CITIES[(lsId % 3) + 1]
end

-- Gatherings this bot could still make: { id, kind, name, zoneId, startAt, endAt }.
function social.gatheringsFor(bot, charId, now)
    local out = {}

    local jStart = math.floor(now / JEUNO_EVERY_SEC) * JEUNO_EVERY_SEC
    for _, start in ipairs({ jStart, jStart + JEUNO_EVERY_SEC }) do
        table.insert(out, { id = 'jeuno:' .. start, kind = 'dance', name = 'the Jeuno social', zoneId = xi.zone.LOWER_JEUNO,
            startAt = start, endAt = start + GATHERING_SEC })
    end

    local lsId = xi.worldbots.linkshell and xi.worldbots.linkshell.of(charId) or 0
    if lsId ~= 0 then
        local at, city = lsMeeting(lsId)
        local day = math.floor(now / 86400) * 86400
        for _, start in ipairs({ day - 86400 + at, day + at }) do
            table.insert(out, { id = 'ls' .. lsId .. ':' .. start, kind = 'linkshell', lsId = lsId,
                name = 'the ' .. xi.worldbots.linkshell.name(lsId) .. ' linkshell meeting', zoneId = city,
                startAt = start, endAt = start + GATHERING_SEC })
        end
    end

    local open = {}
    for _, g in ipairs(out) do
        if now >= g.startAt - JOIN_LEAD_SEC and now < g.endAt - JOIN_LATE_SEC then
            table.insert(open, g)
        end
    end

    return open
end

-- Does it want to go? Decided once per gathering (state.gatheringSeen).
function social.wantsGathering(bot, charId, state, g)
    state.gatheringSeen = state.gatheringSeen or {}
    if state.gatheringSeen[g.id] then
        return false
    end

    state.gatheringSeen[g.id] = true
    local sociable = xi.worldbots.relations and xi.worldbots.relations.trait(bot, 'sociable') or 0.5
    if g.kind == 'linkshell' then
        return math.random() < LS_CHANCE * (0.5 + sociable / 2)
    end

    return bot:getMainLvl() >= JEUNO_MIN_LEVEL and sociable >= JEUNO_SOCIABLE and math.random() < JEUNO_CHANCE
end

function social.onGatheringArrived(bot, charId, state, g)
    xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'social', 'gathering',
        string.format('%s joined %s in %s', bot:getName(), g.name, GetBotZoneName(g.zoneId)),
        { gathering = g.id, kind = g.kind, name = g.name, zone_id = g.zoneId, ls = g.lsId or 0 })
    social.emote(bot, charId, state, GetSystemTime(), 'WAVE', nil, true)
end

-- Is this one of the bots that likes to sit /away in town?
local function awayType(charId)
    return charId % AWAY_SHARE == 0
end

-- Per tick (from xi.worldbots.onZoneTick).
function social.tick(bot, charId, state, now, inCity)
    local s = socialState(state)
    if now < (s.nextScanAt or 0) then
        return
    end

    s.nextScanAt = now + SCAN_SEC

    if bot:isDead() then
        return
    end

    -- Back on its feet after dying.
    if s.sighPending then
        s.sighPending = false
        social.emote(bot, charId, state, now, 'SIGH', nil, true)
        return
    end

    -- In a fight: panic when it's going badly (once per fight).
    if bot:isEngaged() then
        if
            bot:getHPP() < PANIC_HPP and
            not s.panicked and
            math.randomFloat(0, 1) < PANIC_CHANCE
        then
            s.panicked = social.emote(bot, charId, state, now, 'PANIC')
        end

        return
    end

    s.panicked = false

    -- Chatting in a circle in town.
    if state.chat then
        if now >= (s.nextChatEmoteAt or 0) then
            s.nextChatEmoteAt = now + math.random(CHAT_EMOTE_MIN_SEC, CHAT_EMOTE_MAX_SEC)
            local dance = state.gathering and state.gathering.kind == 'dance' and DANCE_SHARE or 0.08
            local name = math.randomFloat(0, 1) < dance and 'DANCE' or CHAT_EMOTES[math.random(1, #CHAT_EMOTES)]
            social.emote(bot, charId, state, now, name)
        end
    end

    -- A real player walking by: maybe wave.
    for _, playerId in ipairs(GetRealPlayersNearBot(charId, WAVE_RADIUS_YALMS)) do
        -- (Not at a GM-hidden player - a spectator camera, or a GM about:
        -- the wave would give them away.)
        local player = GetPlayerByID(playerId)
        if player and player:getGMHidden() then
            s.wavedAt[playerId] = now + WAVE_SAME_PLAYER_SEC
        elseif now >= (s.wavedAt[playerId] or 0) then
            s.wavedAt[playerId] = now + WAVE_SAME_PLAYER_SEC
            if math.randomFloat(0, 1) < WAVE_CHANCE then
                social.emote(bot, charId, state, now, 'WAVE', playerId)
            end

            break
        end
    end

    -- /away while idling in town (a few bots only).
    local away = inCity and awayType(charId) and state.reportedActivity == 2 -- resting (see reportActivity)
    if away ~= (s.away or false) then
        SetBotAway(charId, away)
        s.away = away
    end
end

return social
