-----------------------------------
-- xi.worldbots.relations - personalities, allies and rivals.
--
-- Personality: every bot gets five traits from 0 to 100 the first time it's
-- seen, kept as char vars (so they survive restarts and the website can read
-- them from char_vars):
--   WB_P_SOC  sociable     - loner .. social butterfly
--   WB_P_CMP  competitive  - easygoing .. glory hound
--   WB_P_LOY  loyal        - fair-weather .. steadfast
--   WB_P_RCK  reckless     - careful .. daredevil
--   WB_P_GRD  greedy       - generous .. gil hoarder
-- Most traits land near the middle; each bot gets one "signature" trait pushed
-- to an extreme, which is what its label on the website comes from.
-- Personality changes behaviour: sociable bots look for parties more and take
-- strangers in more readily (worldbots_party.lua); reckless leaders pull
-- before everyone is back to full.
--
-- Relationships: how much one bot likes another, -100 (sworn rival) .. +100
-- (best friend), kept as char vars on the bot that feels it:
--   WB_R_<otherId>   affinity x10 (one decimal place)
--   WB_RN_<otherId>  parties they've been in together
-- Feelings can be one-sided: each bot keeps its own view of the other.
-- What moves them, while two bots are in a party together:
--   * time together: every few minutes a little warmer if the party is going
--     well (party.holdsTogether), cooler if someone died lately
--   * chemistry: how well their personalities fit (similar sociability and
--     appetite for risk get on; two glory hounds clash), plus a fixed spark
--     of pair-specific luck so not every similar pair gets on
--   * levelling up: generous/sociable members warm to whoever levelled;
--     competitive ones who are behind get jealous
--   * the party ending: a good session warms everyone, one wrecked by deaths
--     sours them
-- More that warms them, in a fight (relations.onHelped / onSkillchain /
-- onNMDefeated, rate-limited per pair so a long fight doesn't flood it):
--   * being cured or buffed by another bot - and, far more, being raised
--   * a skillchain made together (opener and closer)
--   * an NM beaten together
-- ...and outside a party (relations.outsideParty, per ACCRUE_SEC):
--   * standing in a town chat circle together
--   * levelling near each other in the same field zone (not partied)
--   * linkshell mates out in the same zone
-- The bot's own personality weighs each change: sociable bots warm faster,
-- competitive ones sour faster, and loyal ones forgive a friend's bad day.
--
-- Party bonus: a bot in a party with bots it gets on with fights better, and
-- worse with rivals - up to +/-PARTY_BONUS_MAX_PCT to its stats (HP, MP,
-- attack, defence, accuracy, evasion, magic, attributes) at +/-100 average
-- affinity, scaled in between. Applied as mods, recorded in local vars so a
-- rebuilt entity (which loses its mods) is never "un-boosted" twice.
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.relations = xi.worldbots.relations or {}

local relations = xi.worldbots.relations

local TICK_SEC            = 60       -- relationship upkeep per bot this often
local ACCRUE_SEC          = 5 * 60   -- time together counts in chunks this long
local AFFINITY_MAX        = 100
-- Tuned so a typical pair ends up somewhere around +/-20..40 after about six
-- hours together, good chemistry nearer +60 and bad nearer -40 - and about
-- half of all pairings lean negative.
local TOGETHER_GOOD       = 0.2      -- per chunk, party going well
local TOGETHER_OK         = 0.05     -- per chunk, party early on or middling
local TOGETHER_DEATH      = -0.8     -- per chunk, someone in the party died lately
local DEATH_RECENT_SEC    = 5 * 60
local CHEMISTRY_WEIGHT    = 0.6      -- per chunk, times chemistry (-1 .. 1)
local LEVEL_UP_WARM       = 1
local LEVEL_UP_JEALOUS    = -1
local SESSION_GOOD        = 2
local SESSION_BAD         = -4
local CHEMISTRY_CENTRE    = 0.2      -- raw chemistry averages this: subtract it so half lean negative
local CHEMISTRY_SPREAD    = 1.6
local PARTY_BONUS_MAX_PCT = 25
local PARTY_BONUS_MIN_PCT = 2        -- smaller effects aren't worth the mods
-- In a fight: how much the one helped warms to the helper (and how often a
-- pair can count it).
local HELP_HEAL           = 0.4      -- cured
local HELP_HEAL_PAIR_SEC  = 120
local HELP_BUFF           = 0.2      -- buffed (Protect, Haste, Refresh...)
local HELP_BUFF_PAIR_SEC  = 300
local HELP_RAISE          = 4        -- raised: never forgotten
local CHAIN_TOGETHER      = 0.6      -- a skillchain: opener and closer, both ways
local CHAIN_PARTY         = 0.3      -- ...an unplanned one: the closer and the rest of the party
local CHAIN_PAIR_SEC      = 60
local NM_TOGETHER         = 2        -- an NM beaten together: everyone in the party
-- Outside a party, per ACCRUE_SEC chunk:
local CHAT_TOGETHER       = 0.25     -- in a town chat circle together...
local CHAT_CHEMISTRY      = 0.3      -- ...plus this x good chemistry (bad chemistry just adds nothing)
local NEAR_TOGETHER       = 0.08     -- levelling near each other in a field zone...
local NEAR_YALMS          = 40
local NEAR_MAX            = 4        -- ...counting the nearest few
local LINKSHELL_ZONE      = 0.1      -- linkshell mates out in the same zone
local FRIENDS_AT          = 50       -- log a friendship / rivalry when crossing these
local RIVALS_AT           = -50
relations.RIVAL_REFUSE    = -40      -- a bot won't party with someone it dislikes this much

relations.TRAITS =
{
    { key = 'sociable',    var = 'WB_P_SOC' },
    { key = 'competitive', var = 'WB_P_CMP' },
    { key = 'loyal',       var = 'WB_P_LOY' },
    { key = 'reckless',    var = 'WB_P_RCK' },
    { key = 'greedy',      var = 'WB_P_GRD' },
}
local PERSONALITY_SET_VAR = 'WB_P_SET'

-- The stats a party bonus touches: percentage mods take the bonus as is;
-- flat ones get that percentage of the bot's current value.
local PERCENT_MODS = { 'HPP', 'MPP', 'ATTP', 'DEFP', 'RATTP' }
local FLAT_MODS    = { 'STR', 'DEX', 'VIT', 'AGI', 'INT', 'MND', 'CHR' }
local BONUS_PCT_VAR = 'WBR_PCT'   -- local var: percentage applied now (+ OFFSET)
local BONUS_MOD_VAR = 'WBR_M'     -- local var per mod: amount applied (+ OFFSET)
local OFFSET        = 1000000     -- local vars are unsigned

-----------------------------------
-- Personality
-----------------------------------

local function clampTrait(v)
    return math.max(0, math.min(100, math.floor(v + 0.5)))
end

-- Generates and saves a personality for a bot that has none.
local function generate(bot)
    local traits = {}
    for _, t in ipairs(relations.TRAITS) do
        -- Average of two rolls: most bots are middling in most things.
        traits[t.key] = clampTrait((math.random(0, 100) + math.random(0, 100)) / 2)
    end

    -- One signature trait at an extreme.
    local signature = relations.TRAITS[math.random(1, #relations.TRAITS)].key
    traits[signature] = math.random(0, 1) == 1 and math.random(80, 100) or math.random(0, 20)

    for _, t in ipairs(relations.TRAITS) do
        bot:setCharVar(t.var, traits[t.key])
    end

    bot:setCharVar(PERSONALITY_SET_VAR, 1)
    return traits
end

-- A bot's traits ({ sociable = 0..100, ... }), generated the first time.
function relations.personality(bot)
    if bot:getCharVar(PERSONALITY_SET_VAR) == 0 then
        return generate(bot)
    end

    local traits = {}
    for _, t in ipairs(relations.TRAITS) do
        traits[t.key] = bot:getCharVar(t.var)
    end

    return traits
end

-- One trait as 0..1 (0.5 for an entity that isn't a bot).
function relations.trait(bot, key)
    if bot == nil then
        return 0.5
    end

    return relations.personality(bot)[key] / 100
end

-----------------------------------
-- Affinity
-----------------------------------

local function affinityVar(otherId)
    return 'WB_R_' .. otherId
end

local function partiesVar(otherId)
    return 'WB_RN_' .. otherId
end

-- How much bot likes otherId (-100 .. 100).
function relations.affinity(bot, otherId)
    if bot == nil then
        return 0
    end

    return bot:getCharVar(affinityVar(otherId)) / 10
end

-- How well two online bots get on: the average of both sides' feelings.
function relations.mutual(charId, otherId)
    local a, b = GetPlayerByID(charId), GetPlayerByID(otherId)
    return (relations.affinity(a, otherId) + relations.affinity(b, charId)) / 2
end

-- A fixed bit of luck per pair (-1 .. 1), the same from both sides.
local function spark(charId, otherId)
    local lo, hi = math.min(charId, otherId), math.max(charId, otherId)
    local h = (lo * 73856093 + hi * 19349663) % 1000
    return h / 500 - 1
end

-- How well two personalities fit (-1 .. 1).
function relations.chemistry(a, b, charId, otherId)
    local pa, pb = relations.personality(a), relations.personality(b)

    local function similar(key)
        return 1 - math.abs(pa[key] - pb[key]) / 50 -- 1 alike .. -1 opposite
    end

    -- Two competitive bots clash; one competitive bot with an easygoing one is fine.
    local rivalry = math.max(0, (pa.competitive + pb.competitive) / 100 - 1) -- 0 .. 1

    local c = 0.3 * similar('sociable') + 0.25 * similar('reckless') + 0.1 * similar('greedy') - 0.45 * rivalry + 0.35 * spark(charId, otherId)
    return math.max(-1, math.min(1, (c - CHEMISTRY_CENTRE) * CHEMISTRY_SPREAD))
end

-- Changes how bot feels about otherId, weighed by its personality. Logs a new
-- friendship or rivalry when the feeling crosses into one.
function relations.adjust(bot, otherId, delta)
    if bot == nil or delta == 0 or otherId == bot:getID() then
        return
    end

    local p      = relations.personality(bot)
    local before = relations.affinity(bot, otherId)

    if delta > 0 then
        delta = delta * (0.5 + p.sociable / 100)      -- sociable bots warm up faster
    else
        delta = delta * (0.5 + p.competitive / 100)   -- competitive ones sour faster
        if before > 0 then
            delta = delta * (1.5 - p.loyal / 100)     -- loyal ones forgive friends
        end
    end

    -- Diminishing returns: the stronger a feeling already is, the harder it
    -- is to push further the same way (turning it around is not harder).
    if (delta > 0 and before > 0) or (delta < 0 and before < 0) then
        delta = delta * (1 - 0.8 * math.abs(before) / AFFINITY_MAX)
    end

    local after = math.max(-AFFINITY_MAX, math.min(AFFINITY_MAX, before + delta))
    bot:setCharVar(affinityVar(otherId), math.floor(after * 10 + (after >= 0 and 0.5 or -0.5)))

    local other = GetPlayerByID(otherId)
    local otherName = other and other:getName() or nil
    if otherName and xi.worldbots.log then
        if before < FRIENDS_AT and after >= FRIENDS_AT then
            xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'social', 'friends',
                string.format('%s now counts %s as a good friend', bot:getName(), otherName), { other = otherName, otherId = otherId })
        elseif before > RIVALS_AT and after <= RIVALS_AT then
            xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'social', 'rivals',
                string.format('%s can\'t stand %s', bot:getName(), otherName), { other = otherName, otherId = otherId })
        end
    end
end

-- The other bots in this bot's party ({ charId, ... }).
local function partyBots(charId)
    local ids = {}
    for _, m in ipairs(GetBotParty(charId) or {}) do
        if m.isBot and m.charId ~= charId then
            table.insert(ids, m.charId)
        end
    end

    return ids
end

-----------------------------------
-- Events (called from the party and logging code)
-----------------------------------

local recentDeath = {} -- [charId] = time it last died
local levelRace        -- (defined with the feuds, below)

function relations.onDied(charId, now)
    recentDeath[charId] = now
end

-- Positive only (and only between bots - a player's char vars are left alone):
-- the one who felt it warms to the other, at most once per pairSec.
local lastWarm = {} -- "kind:from:to" -> time

local function warm(fromId, toId, amount, kind, pairSec, now)
    if fromId == toId or not IsBotCharacter(fromId) or not IsBotCharacter(toId) then
        return
    end

    local key = kind .. ':' .. fromId .. ':' .. toId
    if pairSec and now < (lastWarm[key] or 0) + pairSec then
        return
    end

    local bot = GetPlayerByID(fromId)
    if bot then
        lastWarm[key] = now
        relations.adjust(bot, toId, amount)
    end
end

-- helperId cured / buffed / raised targetId (worldbots_magic.lua): the one
-- helped warms to the helper.
function relations.onHelped(helperId, targetId, kind, now)
    now = now or GetSystemTime()
    if kind == 'raise' then
        warm(targetId, helperId, HELP_RAISE, 'raise', nil, now)
    elseif kind == 'cure' then
        warm(targetId, helperId, HELP_HEAL, 'cure', HELP_HEAL_PAIR_SEC, now)
    elseif kind == 'buff' then
        warm(targetId, helperId, HELP_BUFF, 'buff', HELP_BUFF_PAIR_SEC, now)
    end
end

-- closerId closed a skillchain (worldbots_skillchain.lua) that openerId
-- planned to open - or nil for one it closed on its own: then the closer and
-- the rest of the party, less.
function relations.onSkillchain(closerId, openerId, now)
    now = now or GetSystemTime()
    if openerId and openerId ~= closerId then
        warm(closerId, openerId, CHAIN_TOGETHER, 'chain', CHAIN_PAIR_SEC, now)
        warm(openerId, closerId, CHAIN_TOGETHER, 'chain', CHAIN_PAIR_SEC, now)
        return
    end

    for _, id in ipairs(partyBots(closerId)) do
        warm(closerId, id, CHAIN_PARTY, 'chain', CHAIN_PAIR_SEC, now)
        warm(id, closerId, CHAIN_PARTY, 'chain', CHAIN_PAIR_SEC, now)
    end
end

-- An NM beaten (worldbots_nm.lua noteDefeated, once per bot that saw it die):
-- it warms to everyone in its party. Once per NM kill per pair.
function relations.onNMDefeated(charId, mobId, now)
    now = now or GetSystemTime()
    for _, id in ipairs(partyBots(charId)) do
        warm(charId, id, NM_TOGETHER, 'nm' .. tostring(mobId), 10 * 60, now)
    end
end

-- A bot levelled up: party members react to it (and rivals levelling the
-- same job notice - levelRace).
function relations.onLevelUp(charId)
    local leveller = GetPlayerByID(charId)
    if leveller == nil then
        return
    end

    levelRace(leveller, charId, GetSystemTime())

    for _, id in ipairs(partyBots(charId)) do
        local member = GetPlayerByID(id)
        if member then
            local p = relations.personality(member)
            if p.competitive >= 65 and member:getMainLvl() < leveller:getMainLvl() then
                relations.adjust(member, charId, LEVEL_UP_JEALOUS)
            elseif (p.sociable + (100 - p.greedy)) / 2 >= 50 then
                relations.adjust(member, charId, LEVEL_UP_WARM)
            end
        end
    end
end

-----------------------------------
-- Feuds: incidents between bots that can't stand each other - one side's
-- dislike at FEUD_AT or worse is enough. Each is logged ('feud', on the one
-- who came out on top) for the website's head-to-head records and the
-- Chronicle, and sours the loser a little more:
--   * mock       - a rival dies close by: it /laughs (FEUD_MOCK_RADIUS)
--   * nm_race    - beat a rival who was camping the same NM to the kill
--   * level_race - caught up with or pulled ahead of a rival levelling the same job
--   * snub       - passing a rival in town (FEUD_SNUB_YALMS): a /sulk, /huh or /doubt at them
-- Each pair has one incident of a kind per FEUD_PAIR_SEC at most.
-----------------------------------
local FEUD_AT           = -20
local FEUD_SNUB_YALMS   = 10
local FEUD_SNUBS        = { 'SULK', 'HUH', 'DOUBT' }
local FEUD_MOCK_RADIUS  = 30
local FEUD_MOCK_MAX     = 2      -- mockers per death
local FEUD_PAIR_SEC     = 20 * 60
local FEUD_SOUR         = -3     -- what the loser feels about it
local FEUD_MIN_LEVEL    = 10     -- level races from here

local lastFeud = {} -- "kind:a:b" -> time

local function feudReady(kind, a, b, now)
    local key = kind .. ':' .. math.min(a, b) .. ':' .. math.max(a, b)
    if now < (lastFeud[key] or 0) + FEUD_PAIR_SEC then
        return false
    end

    lastFeud[key] = now
    return true
end

-- Do these two have bad blood (either way)?
local function feuding(a, aId, b, bId)
    return (a and relations.affinity(a, bId) <= FEUD_AT) or (b and relations.affinity(b, aId) <= FEUD_AT)
end

local function feudLog(winner, loser, kind, message, data)
    data = data or {}
    data.kind, data.other, data.otherId = kind, xi.worldbots.log.humanName(loser:getName()), loser:getID()
    xi.worldbots.log.event(winner, xi.worldbots.log.NOTABLE, 'social', 'feud', message, data)
    relations.adjust(loser, winner:getID(), FEUD_SOUR)
    local ls = xi.worldbots.linkshell
    if ls and not ls.rivals(winner:getID(), loser:getID()) then -- (once rivals, snubs don't keep it going)
        local mine, theirs = ls.rivalPair(winner:getID(), loser:getID()) -- (their endgame shells if both have one, else social)
        ls.addRivalry(mine, theirs, ls.RIVAL_FEUD)
    end
end

-- A bot died: rivals close by (not busy fighting) laugh.
function relations.onDiedNearRivals(victim, victimId, now, foeName)
    local zone = victim and victim:getZone()
    if zone == nil then
        return
    end

    local mocked = 0
    for _, other in pairs(zone:getPlayers() or {}) do
        local otherId    = other:getID()
        local otherState = otherId ~= victimId and xi.worldbots.internal.peekState(otherId) -- (bots only)
        if
            mocked < FEUD_MOCK_MAX and
            otherState and
            not other:isDead() and
            not other:isEngaged() and
            victim:checkDistance(other) <= FEUD_MOCK_RADIUS and
            relations.affinity(other, victimId) <= FEUD_AT and
            feudReady('mock', otherId, victimId, now) and
            xi.worldbots.social.emote(other, otherId, otherState, now, 'LAUGH', victimId, true)
        then
            mocked = mocked + 1
            feudLog(other, victim, 'mock', string.format('%s laughed as their rival %s fell%s', other:getName(), victim:getName(),
                foeName and (' to ' .. foeName) or ''), { foe = foeName })
        end
    end
end

-- winner killed the NM nmName; others were camping it too (worldbots_nm.lua).
function relations.onNMRace(winner, winnerId, nmName, otherIds, now)
    local ls = xi.worldbots.linkshell
    local soured = {} -- (each other linkshell once per race)
    for _, otherId in ipairs(otherIds or {}) do
        local other = GetPlayerByID(otherId)
        if other and feuding(winner, winnerId, other, otherId) and feudReady('nm_race', winnerId, otherId, now) then
            feudLog(winner, other, 'nm_race', string.format('%s beat their rival %s to %s', winner:getName(), other:getName(), nmName),
                { nm = nmName, won = 1 })
        elseif other and ls then
            -- Linkshells racing for the same NM: bad blood between the shells.
            local mine, theirs = ls.rivalPair(winnerId, otherId) -- (endgame shells if both have one, else social)
            if mine ~= 0 and theirs ~= 0 and mine ~= theirs and not soured[theirs] then
                soured[theirs] = true
                local wereRivals = ls.rivals(winnerId, otherId)
                ls.addRivalry(mine, theirs, ls.RIVAL_NM)
                if wereRivals and feudReady('ls_race', winnerId, otherId, now) then
                    xi.worldbots.log.event(winner, xi.worldbots.log.NOTABLE, 'linkshell', 'ls_race',
                        string.format('%s of %s beat rival linkshell %s to %s', winner:getName(), ls.name(mine), ls.name(theirs), nmName),
                        { nm = nmName, linkshell = mine, other = theirs, otherId = otherId })
                end
            end
        end
    end
end

-- A level-up on the main job: a rival online on the same job, now caught
-- up with or left behind.
levelRace = function(leveller, charId, now)
    local job   = leveller:getMainJob()
    local level = leveller:getJobLevel(job)
    if level < FEUD_MIN_LEVEL then
        return
    end

    for _, b in ipairs(GetBotList() or {}) do
        local otherId = b.charId
        local other   = otherId ~= charId and GetPlayerByID(otherId) or nil
        if other and other:getMainJob() == job then
            local theirs = other:getJobLevel(job)
            if
                (theirs == level or theirs == level - 1) and
                feuding(leveller, charId, other, otherId) and
                feudReady('level_race', charId, otherId, now)
            then
                local jobName = xi.worldbots.log.jobName(job)
                local text = theirs == level
                    and string.format('%s caught up with their rival %s: both %s %d', leveller:getName(), other:getName(), jobName, level)
                    or string.format('%s pulled ahead of their rival %s as a %s (%d to %d)', leveller:getName(), other:getName(), jobName, level, theirs)
                feudLog(leveller, other, 'level_race', text, { job = job, level = level, theirs = theirs, won = theirs < level and 1 or 0 })
            end
        end
    end
end

-----------------------------------
-- Friend groups: a bot logging on may call its best friends online too, like
-- a player messaging their friends - up to CALL_FRIENDS_MAX it likes at
-- CALL_FRIENDS_AT or more who are offline, more likely the more sociable it
-- is. They go to the front of the login queue (QueueBotLogin: their time away
-- ends now); the online population target still decides when there's room.
-- Parties then take friends first (rankForParty).
-----------------------------------
local CALL_FRIENDS_AT     = 50
local CALL_FRIENDS_MAX    = 2
local CALL_FRIENDS_CHANCE = 0.6 -- x (0.3 + 0.7 x sociable)

local CALLS_PER_MINUTE    = 5   -- server-wide: a script reload makes every bot look freshly logged on
local callWindow          = { at = 0, n = 0 }

function relations.callFriends(bot, charId, now)
    if GetBotFriendIds == nil or QueueBotLogin == nil then
        return
    end

    if now >= callWindow.at + 60 then
        callWindow.at, callWindow.n = now, 0
    end
    if callWindow.n >= CALLS_PER_MINUTE then
        return
    end
    callWindow.n = callWindow.n + 1

    if math.random() >= CALL_FRIENDS_CHANCE * (0.3 + 0.7 * relations.trait(bot, 'sociable')) then
        return
    end

    local called = {}
    for _, id in ipairs(GetBotFriendIds(charId, CALL_FRIENDS_AT, 6) or {}) do
        if #called >= CALL_FRIENDS_MAX then
            break
        end

        if id ~= charId and GetPlayerByID(id) == nil then
            QueueBotLogin(id)
            table.insert(called, id)
        end
    end

    if #called > 0 then
        local ids = {}
        for _, id in ipairs(called) do
            table.insert(ids, tostring(id))
        end

        xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'social', 'friends_called',
            string.format('%s logged on and called %d friend%s to join them', bot:getName(), #called, #called == 1 and '' or 's'),
            { friend_ids = table.concat(ids, ',') })
    end
end

-- A party broke up: how did the session go? (worldbots_party.lua party.disband)
function relations.onPartyEnded(record, now)
    local members = record.members or {}
    if #members < 2 then
        return
    end

    local deaths = #(record.deaths or {})
    local minutes = (now - (record.formedAt or now)) / 60
    local delta
    if deaths >= math.max(2, math.ceil(#members / 2)) then
        delta = SESSION_BAD
    elseif minutes >= 20 then
        delta = SESSION_GOOD * math.min(1, minutes / 60)
    else
        delta = 0 -- too short to judge
    end

    for _, id in ipairs(members) do
        local bot = GetPlayerByID(id)
        if bot then
            for _, otherId in ipairs(members) do
                if otherId ~= id then
                    bot:setCharVar(partiesVar(otherId), bot:getCharVar(partiesVar(otherId)) + 1)
                    relations.adjust(bot, otherId, delta)
                end
            end
        end
    end
end

-----------------------------------
-- Party bonus
-----------------------------------

local function appliedPct(bot)
    local raw = bot:getLocalVar(BONUS_PCT_VAR)
    return raw == 0 and 0 or raw - OFFSET
end

local function removeBonus(bot)
    if bot:getLocalVar(BONUS_PCT_VAR) == 0 then
        return
    end

    for _, list in ipairs({ PERCENT_MODS, FLAT_MODS, { 'ACC', 'EVA', 'MACC', 'MATT', 'MDEF' } }) do
        for _, name in ipairs(list) do
            local raw = bot:getLocalVar(BONUS_MOD_VAR .. name)
            if raw ~= 0 then
                bot:delMod(xi.mod[name], raw - OFFSET)
                bot:setLocalVar(BONUS_MOD_VAR .. name, 0)
            end
        end
    end

    bot:setLocalVar(BONUS_PCT_VAR, 0)
end

local function addBonusMod(bot, name, amount)
    if amount ~= 0 then
        bot:addMod(xi.mod[name], amount)
        bot:setLocalVar(BONUS_MOD_VAR .. name, amount + OFFSET)
    end
end

local function applyBonus(bot, pct)
    removeBonus(bot)
    if pct == 0 then
        return
    end

    local function share(value)
        local amount = value * pct / 100
        return amount >= 0 and math.floor(amount) or -math.floor(-amount)
    end

    for _, name in ipairs(PERCENT_MODS) do
        addBonusMod(bot, name, pct)
    end

    for _, name in ipairs(FLAT_MODS) do
        addBonusMod(bot, name, share(bot:getStat(xi.mod[name])))
    end

    addBonusMod(bot, 'ACC', share(bot:getACC()))
    addBonusMod(bot, 'EVA', share(bot:getEVA()))
    -- Magic has no percentage mods: magic attack/defence bonus and magic
    -- accuracy move by the percentage directly (as a player's gear would).
    addBonusMod(bot, 'MATT', pct)
    addBonusMod(bot, 'MDEF', pct)
    addBonusMod(bot, 'MACC', pct)

    bot:setLocalVar(BONUS_PCT_VAR, pct + OFFSET)
end

-- The bonus this bot should have with its current party (-25 .. 25).
function relations.partyBonusPct(charId, partyIds)
    if #partyIds == 0 then
        return 0
    end

    local total = 0
    for _, id in ipairs(partyIds) do
        total = total + relations.mutual(charId, id)
    end

    local pct = math.floor(total / #partyIds / AFFINITY_MAX * PARTY_BONUS_MAX_PCT + 0.5)
    pct = math.max(-PARTY_BONUS_MAX_PCT, math.min(PARTY_BONUS_MAX_PCT, pct))
    return math.abs(pct) >= PARTY_BONUS_MIN_PCT and pct or 0
end

-- The bonus applied right now (for the website's watch view and debugging).
function relations.currentBonus(bot)
    return appliedPct(bot)
end

-----------------------------------
-- Per bot (from xi.worldbots.onZoneTick)
-----------------------------------

local function horizontal(a, b)
    local dx, dz = a:getXPos() - b:getXPos(), a:getZPos() - b:getZPos()
    return math.sqrt(dx * dx + dz * dz)
end

-- The warming that happens away from parties (see the header), for chunks of
-- ACCRUE_SEC.
function relations.outsideParty(bot, charId, state, chunks)
    local inParty = {}
    for _, id in ipairs(partyBots(charId)) do
        inParty[id] = true
    end

    -- A town chat circle (worldbots.lua): everyone else standing in it.
    if state.chat and xi.worldbots.circleMates then
        for _, id in ipairs(xi.worldbots.circleMates(charId)) do
            local other = GetPlayerByID(id)
            if other and IsBotCharacter(id) then
                local chem = math.max(0, relations.chemistry(bot, other, charId, id))
                relations.adjust(bot, id, chunks * (CHAT_TOGETHER + CHAT_CHEMISTRY * chem))
            end
        end
    end

    local zone = bot:getZone()
    if zone == nil then
        return
    end

    local city = bit.band(zone:getTypeMask(), xi.zoneType.CITY) ~= 0
    local ls   = xi.worldbots.linkshell
    local near = {}
    for _, other in pairs(zone:getPlayers()) do
        local id = other:getID()
        if id ~= charId and not inParty[id] and IsBotCharacter(id) then
            -- Linkshell mates out in the same zone (anywhere in it).
            if ls and ls.mates(charId, id) then
                relations.adjust(bot, id, chunks * LINKSHELL_ZONE)
            end

            -- A rival close by in town: a snub (a feud incident).
            if
                city and
                not bot:isEngaged() and
                not other:isEngaged() and
                horizontal(bot, other) <= FEUD_SNUB_YALMS and
                (relations.affinity(bot, id) <= FEUD_AT or (ls and ls.rivals(charId, id) and relations.affinity(bot, id) <= 0))
            then
                local now = GetSystemTime()
                if
                    feudReady('snub', charId, id, now) and
                    xi.worldbots.social.emote(bot, charId, state, now, FEUD_SNUBS[math.random(#FEUD_SNUBS)], id, true)
                then
                    local text = relations.affinity(bot, id) <= FEUD_AT
                        and string.format('%s snubbed their rival %s in %s', bot:getName(), other:getName(), GetBotZoneName(zone:getID()))
                        or string.format('%s snubbed %s of rival linkshell %s in %s', bot:getName(), other:getName(),
                            ls.name(ls.of(id)), GetBotZoneName(zone:getID()))
                    feudLog(bot, other, 'snub', text)
                end
            end

            -- Levelling side by side in the field.
            if not city and not state.chat then
                local d = horizontal(bot, other)
                if d <= NEAR_YALMS then
                    table.insert(near, { id = id, d = d })
                end
            end
        end
    end

    table.sort(near, function(a, b)
        return a.d < b.d
    end)

    for i = 1, math.min(#near, NEAR_MAX) do
        relations.adjust(bot, near[i].id, chunks * NEAR_TOGETHER)
    end
end

function relations.tick(bot, charId, state, now)
    local r = state.relations
    if r == nil then
        r = { nextAt = 0, accruedAt = now }
        state.relations = r
        relations.personality(bot) -- make sure it has one
    end

    if now < r.nextAt then
        return
    end

    r.nextAt = now + TICK_SEC

    -- Linkshells form, grow and lose members (worldbots_linkshell.lua; throttled).
    if xi.worldbots.linkshell then
        xi.worldbots.linkshell.manage(now)
    end

    -- Linkshells at endgame: HNM roster, alliances (worldbots_endgame.lua; throttled).
    if xi.worldbots.endgame and xi.worldbots.endgame.manage then
        xi.worldbots.endgame.manage(now)
    end

    -- Mentorships end with their party (worldbots_mentor.lua; throttled).
    if xi.worldbots.mentor then
        xi.worldbots.mentor.manage(now)
    end

    local partyIds = partyBots(charId)

    -- Time together.
    if #partyIds == 0 then
        r.accruedAt = now
    elseif now - r.accruedAt >= ACCRUE_SEC then
        local chunks = math.floor((now - r.accruedAt) / ACCRUE_SEC)
        r.accruedAt = r.accruedAt + chunks * ACCRUE_SEC

        local base
        local deathLately = now - (recentDeath[charId] or 0) <= DEATH_RECENT_SEC
        for _, id in ipairs(partyIds) do
            deathLately = deathLately or now - (recentDeath[id] or 0) <= DEATH_RECENT_SEC
        end

        if deathLately then
            base = TOGETHER_DEATH
        elseif xi.worldbots.party.holdsTogether(bot, charId, now) then
            base = TOGETHER_GOOD
        else
            base = TOGETHER_OK
        end

        for _, id in ipairs(partyIds) do
            local other = GetPlayerByID(id)
            if other then
                relations.adjust(bot, id, chunks * (base + CHEMISTRY_WEIGHT * relations.chemistry(bot, other, charId, id)))
            end
        end
    end

    -- Outside a party: chat circles, levelling side by side, linkshell mates
    -- about. Per ACCRUE_SEC chunk, like time together.
    r.outsideAt = r.outsideAt or now
    if now - r.outsideAt >= ACCRUE_SEC then
        local chunks = math.floor((now - r.outsideAt) / ACCRUE_SEC)
        r.outsideAt = r.outsideAt + chunks * ACCRUE_SEC
        relations.outsideParty(bot, charId, state, chunks)
    end

    -- Party bonus: re-applied only when it changes.
    local pct = relations.partyBonusPct(charId, partyIds)
    if pct ~= appliedPct(bot) then
        applyBonus(bot, pct)
    end
end

-----------------------------------
-- Party choices (worldbots_party.lua)
-----------------------------------

-- Orders candidates for a bot picking party mates: friends first, then
-- linkshell mates (worth MATE_BONUS more than a stranger - worldbots_linkshell.lua),
-- strangers in the middle, people it dislikes last; drops anyone it can't
-- stand. Keeps the given order (e.g. longest waiting) among equals.
function relations.rankForParty(charId, candidates)
    local ranked = {}
    for i, c in ipairs(candidates) do
        local feeling = relations.mutual(charId, c.charId)
        local banned  = xi.worldbots.campaign and xi.worldbots.campaign.bans(charId, c.charId)
        if feeling > relations.RIVAL_REFUSE and not banned then
            local ls = xi.worldbots.linkshell
            local preference = feeling + ((ls and ls.mates(charId, c.charId)) and ls.MATE_BONUS or 0) -
                ((ls and ls.rivals(charId, c.charId)) and ls.MATE_BONUS or 0)
            -- In bands of 10: close feelings count as equal (queue order then).
            table.insert(ranked, { c = c, band = math.floor(preference / 10), i = i })
        end
    end

    table.sort(ranked, function(a, b)
        if a.band ~= b.band then
            return a.band > b.band
        end

        return a.i < b.i
    end)

    local out = {}
    for _, entry in ipairs(ranked) do
        table.insert(out, entry.c)
    end

    return out
end

-- Multiplier on the chance a bot looks for a party: 0.5 for a loner .. 1.5
-- for a social butterfly, and more with linkshell mates online.
function relations.seekFactor(bot)
    local ls = xi.worldbots.linkshell
    return 0.5 + relations.trait(bot, 'sociable') + (ls and ls.seekBonus(bot:getID()) or 0)
end

return relations
