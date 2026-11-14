-----------------------------------
-- xi.worldbots.mentor - a veteran takes a low-level friend under its wing.
--
-- On picking a goal (party.maybeSeek), or now and then while out on its own
-- (mentor.manage), a bot of MENTOR_LEVEL+ that isn't in
-- a party may go and find a friend (mutual affinity FRIEND_AT+) who is online,
-- on their own and at least GAP levels behind, and team up with them: a party
-- led by the friend, the mentor synced down to their level (party.syncStep).
-- It counts as the party's one mentor (worldbots_party.lua isMentor), so it
-- doesn't stretch the party's level range and other seekers can still join.
--
-- It lasts as long as that party (or MAX_SEC). At the end the two think more
-- of each other, and the news hears how far the friend came.
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.mentor = xi.worldbots.mentor or {}

local mentor = xi.worldbots.mentor

local MENTOR_LEVEL  = 25          -- a mentor's true level at least this...
local GAP           = 12          -- ...and this far above its friend's
local MENTEE_MIN    = 5           -- the friend is at least this level (partying age)
local FRIEND_AT     = 20          -- mutual affinity that makes them friends (the friendship map's line)
local CHANCE        = 0.25        -- per goal pick, times sociability
local CHANCE_TICK   = 0.04        -- per minute otherwise (worldbots_mentor.manage), times sociability
local SOCIABLE_MIN  = 0.3         -- loners don't mentor
local COOLDOWN_SEC  = 3 * 3600    -- between one mentor's mentorships
local MAX_SEC       = 4 * 3600    -- forgotten by then whatever happened (parties last 1-2 hours)
local CHECK_SEC     = 60
local WARMTH        = 6           -- affinity each gains for the other at the end

-- mentorId -> { mentee, since, startLevel, menteeName }
mentor.active = mentor.active or {}
local cooldown = {}  -- mentorId -> no new mentorship before
local checkedAt = 0

-- What it may be pulled away from: levelling, or an errand that keeps
-- (shopping, the auction house, heading home) - never an NM camp, crafting,
-- a gathering, a job change or a campaign.
local INTERRUPTIBLE = { level = true, shop = true, ah = true, home = true, sell = true }
local function free(state)
    return state == nil or state.goal == nil or INTERRUPTIBLE[state.goal.kind] == true
end

local function trueLevel(charId, bot)
    local level = GetBotTrueLevel and GetBotTrueLevel(charId) or 0
    if level == nil or level <= 0 then
        level = bot and bot:getMainLvl() or 0
    end

    return level
end

function mentor.isMentoring(charId)
    return mentor.active[charId] ~= nil
end

local function isMentee(charId)
    for _, m in pairs(mentor.active) do
        if m.mentee == charId then
            return true
        end
    end

    return false
end

local function log(bot, event, message, data)
    if bot and xi.worldbots.log then
        xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'social', event, message, data)
    end
end

-- Called on a goal pick, before it looks for an ordinary party. True if it
-- went off to mentor someone (then it shouldn't seek a party of its own).
function mentor.consider(bot, charId, now, chance)
    if
        mentor.active[charId] or now < (cooldown[charId] or 0) or
        bot:getPartySize() > 1 or isMentee(charId) or
        (xi.worldbots.capped and xi.worldbots.capped.isId(charId)) or -- capped bots mentor strangers already
        (xi.worldbots.campaign and not xi.worldbots.campaign.allowsMentoring(bot)) -- busy with its own campaign
    then
        return false
    end

    local level = trueLevel(charId, bot)
    local sociable = xi.worldbots.relations.trait(bot, 'sociable')
    if level < MENTOR_LEVEL or sociable < SOCIABLE_MIN or math.random() >= (chance or CHANCE) * sociable then
        return false
    end

    -- Its closest friend who could use the help.
    local best, bestBond = nil, FRIEND_AT - 1
    for _, b in ipairs(GetBotList() or {}) do
        if b.spawned and b.charId ~= charId and not mentor.active[b.charId] and not isMentee(b.charId) then
            local other = GetPlayerByID(b.charId)
            if other and other:getPartySize() <= 1 then
                local theirs = trueLevel(b.charId, other)
                local bond   = xi.worldbots.relations.mutual(charId, b.charId)
                local state  = xi.worldbots.internal.peekState and xi.worldbots.internal.peekState(b.charId)
                if
                    bond > bestBond and theirs >= MENTEE_MIN and level - theirs >= GAP and
                    (state == nil or now >= (state.noPartyUntil or 0)) and
                    free(state) and
                    (xi.worldbots.campaign == nil or xi.worldbots.campaign.allowsParty(other))
                then
                    best, bestBond = { charId = b.charId, bot = other, level = theirs }, bond
                end
            end
        end
    end

    if best == nil then
        return false
    end

    -- Registered first, so the new party already counts it as the mentor.
    mentor.active[charId] = { mentee = best.charId, since = now, startLevel = best.level, menteeName = best.bot:getName() }
    xi.worldbots.party.stopSeeking(best.charId)
    local record = xi.worldbots.party.forceForm({ best.charId, charId }, now)
    if record == nil then
        mentor.active[charId] = nil
        return false
    end

    cooldown[charId] = now + COOLDOWN_SEC
    log(bot, 'mentoring', string.format('%s took %s (level %d) under their wing', bot:getName(), best.bot:getName(), best.level),
        { mentee = best.bot:getName(), mentee_id = best.charId, mentee_level = best.level, level = level })
    return true
end

local function finish(mentorId, m, now)
    mentor.active[mentorId] = nil
    local bot   = GetPlayerByID(mentorId)
    local other = GetPlayerByID(m.mentee)
    local name  = bot and bot:getName() or 'their mentor'
    local level = other and trueLevel(m.mentee, other) or m.startLevel
    local gained = level - m.startLevel
    local minutes = math.floor((now - m.since) / 60)

    if bot and other then
        xi.worldbots.relations.adjust(bot, m.mentee, WARMTH)
        xi.worldbots.relations.adjust(other, mentorId, WARMTH)
    end

    if minutes < 10 then
        return -- fell through before it started; not worth a story
    end

    local message
    if gained > 0 then
        message = string.format('%s gained %d level%s under %s\'s wing, reaching level %d', m.menteeName, gained, gained == 1 and '' or 's', name, level)
    else
        message = string.format('%s spent %d minutes showing %s the ropes', name, minutes, m.menteeName)
    end

    log(other or bot, 'mentored', message,
        { mentor = name, mentor_id = mentorId, mentee_id = m.mentee, gained = gained, level = level, minutes = minutes })
end

-- Throttled; called from every bot's relations tick. Ends mentorships whose
-- party is gone (or that ran their course).
function mentor.manage(now)
    if now - checkedAt < CHECK_SEC then
        return
    end

    checkedAt = now
    for mentorId, m in pairs(mentor.active) do
        local together = false
        if GetPlayerByID(mentorId) and GetPlayerByID(m.mentee) then
            for _, member in ipairs(GetBotParty(mentorId) or {}) do
                if member.charId == m.mentee then
                    together = true
                end
            end
        end

        if not together or now - m.since >= MAX_SEC then
            finish(mentorId, m, now)
        end
    end

    -- Veterans out on their own (levelling or between goals, not camping an
    -- NM, crafting or on a campaign) may go and find a friend to help.
    for _, b in ipairs(GetBotList() or {}) do
        local bot = b.spawned and GetPlayerByID(b.charId)
        if bot and bot:getPartySize() <= 1 and bot:getMainLvl() >= MENTOR_LEVEL then
            local state = xi.worldbots.internal.peekState and xi.worldbots.internal.peekState(b.charId)
            if
                state and free(state) and
                now >= (state.noPartyUntil or 0) and
                (xi.worldbots.campaign == nil or xi.worldbots.campaign.allowsMentoring(bot))
            then
                mentor.consider(bot, b.charId, now, CHANCE_TICK)
            end
        end
    end
end
