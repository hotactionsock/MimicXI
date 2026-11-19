-----------------------------------
-- xi.worldbots.linkshell - bot linkshells: social circles of friends.
--
-- Bots that get on (worldbots_relations.lua) band together into linkshells:
--   forming - only a few: while there are fewer than one per 30 bots (at
--             least 3), a sociable bot of level 15+ with a good friend not
--             in a linkshell founds one with them (and up to three more it
--             gets on with); the most sociable of the group leads it
--   officers - the founders (all but the leader) are its officers; as it
--             grows it gets one more per 5 members - the member the leader
--             likes most. A leader who leaves hands over to an officer
--   inviting - then they grow: each check the leader or an officer (the
--             leader and sociable ones most often) may invite a bot it
--             likes, never one someone inside can't stand. Endgame
--             linkshells (members averaging 50+) recruit high-level bots
--             they barely know. Size cap by that level: 12 / 20 / 30 / 50
--   joining - a bot without a linkshell joins one where it has a good friend
--             and either gets on with most members online (up to 5) or well
--             with the leader (online members only: an offline one's side
--             can't be read)
--   kicking - a member that several others online can't stand (-40 or worse
--             from 3+, and a third of them) may be put out by the leader or
--             an officer (an officer only by the leader; never the leader)
--   leaving - a member who no longer gets on with the rest (or can't stand
--             one of them) may leave: fickle bots go quickly, loyal ones
--             hardly ever. A leader who leaves hands over to the most
--             sociable member left; a linkshell down to one member breaks up
-- Loners rarely join and never found one.
--
-- Linkshell mates are preferred party mates after close friends (see
-- relations.rankForParty), and a bot in a linkshell looks for a party more.
--
-- Kept as server variables (server_variables - the website reads them too):
--   WB_LS_NEXT         the next linkshell number
--   WB_LS_<id>_LEAD    its leader's charid (0 = broken up)
--   WB_LS_<id>_AT      when it was founded (Unix time)
--   WB_LSM_<charid>    the linkshell a bot belongs to (0 = none)
--   WB_LSJ_<charid>    when it joined
--   WB_LSO_<charid>    the linkshell it's an officer of (0 = not an officer)
-- Names come from the number (linkshell.name): a single CamelCase word of up
-- to 20 letters, as real linkshell names must be - the website's
-- linkshells.py has the same word lists.
--
-- In game: each is a real linkshell (the linkshells table), its leader
-- holding the Linkshell and every member a Linkpearl, worn in the Linkshell 1
-- slot so its name and colour show over their heads (botparty.cpp
-- CreateBotLinkshell / EnsureBotLinkpearl). Kept as:
--   WB_LS_<id>_ENG     its real linkshell id (0 = not made yet - made once
--                      its leader is online)
--   WB_LSOLD_<charid>  a real linkshell whose pearl a bot still holds after
--                      leaving while offline: taken off when it's next online
-- Breaking up breaks the real linkshell too.
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.linkshell = xi.worldbots.linkshell or {}

local linkshell = xi.worldbots.linkshell

local MANAGE_SEC     = 120   -- formation/joining/leaving checks this often (all bots)
-- Founding: a few linkshells early on - about one per BOTS_PER_SHELL bots
-- (at least MIN_SHELLS) - then they grow by invitation instead of more forming.
local BOTS_PER_SHELL = 30
local MIN_SHELLS     = 3
local FORM_LEVEL     = 15    -- founders are at least this level (settled in, not fresh)
local FORM_FRIEND    = 30    -- a founder's friends: mutual affinity at least this...
local FORM_FRIENDS   = 1     -- ...and at least this many of them
local FORM_EXTRA     = 15    -- others it gets on with this well come along too...
local FORM_GROUP_MAX = 5     -- ...up to this many founding members
local FORM_CHANCE    = 0.25  -- per check, times sociability
local FORM_SOCIABLE  = 0.35  -- founders are at least this sociable
-- Joining on its own: a good friend inside, and on good terms with most of
-- the members online (or with the leader, who vouches for it).
local JOIN_FRIEND    = 35
local JOIN_LIKED     = 10
local JOIN_LIKED_BY  = 5     -- (or half the members online, if fewer)
local JOIN_LEADER    = 20
local JOIN_CHANCE    = 0.3   -- per check, times sociability
local JOIN_SOCIABLE  = 0.2
-- Invitations: each check, one member of every linkshell (sociable ones and
-- the leader most often) may invite a bot it gets on with - never one that
-- someone inside can't stand. A linkshell gearing up for endgame (its
-- members' average level ENDGAME_LEVEL+) recruits harder: high-level bots it
-- only knows a little will do. How big it may grow goes by that level too.
local INVITE_CHANCE   = 0.35 -- per check, times the inviter's sociability
local INVITE_LIKE     = 20   -- the inviter likes them this much...
local INVITE_LIKE_EG  = 8    -- ...or this much, recruiting for endgame
local INVITE_RIVAL    = -30  -- nobody online inside feels this badly about them
local INVITE_SOCIABLE = 0.1  -- loners mostly turn invitations down
local ENDGAME_LEVEL   = 50
-- Talent (a bot's achievement points against the best bot's, 0..1 - see
-- talent()): linkshells court high scorers. A scout needs only not to dislike
-- one; how much talent counts goes by the inviter's ambition (competitive).
local SCOUT_TALENT    = 0.5  -- this talented: invited without being a friend...
local SCOUT_LIKE      = 0    -- ...as long as the inviter doesn't dislike them
local TALENT_WEIGHT   = 40   -- invite score per unit of talent, times 0.3..1 by ambition
-- Poaching: an ambitious inviter may lure a star away from a clearly weaker
-- linkshell. Stars that are competitive and not very loyal go; an unhappy one
-- goes more readily. Never a leader, never from a shell of POACH_MIN_SIZE or
-- fewer, never someone who joined their shell in the last POACH_SETTLE_SEC,
-- and each linkshell poaches at most once per POACH_COOLDOWN_SEC.
local POACH_TALENT       = 0.6
local POACH_EDGE         = 0.15 -- its prestige beats theirs by this much (0..1 scale)
local POACH_AMBITION     = 0.5  -- the inviter is at least this competitive
local POACH_ACCEPT       = 0.6  -- yes chance: this times competitive times (1 - 0.7 * loyal)...
local POACH_UNHAPPY      = 0.25 -- ...plus this if it isn't getting on with its own shell
local POACH_MIN_SIZE     = 3
local POACH_SETTLE_SEC   = 24 * 3600
local POACH_COOLDOWN_SEC = 6 * 3600
local SIZE_CAPS       = { { 30, 12 }, { 50, 20 }, { 70, 30 }, { 999, 50 } } -- { average level below, member cap }
-- Officers: the founders, then one more for every OFFICER_PER members - the
-- member the leader likes most. Only officers and the leader invite.
local OFFICER_PER     = 5
-- Kicking: a member several others can't stand (KICK_DISLIKE or worse from at
-- least KICK_MIN of the members online, and a third of them) may be put out
-- by an officer or the leader - an officer only by the leader; never the leader.
local KICK_DISLIKE    = -40
local KICK_MIN        = 3
local KICK_SHARE      = 1 / 3
local KICK_CHANCE     = 0.4  -- per check
local LEAVE_AVERAGE  = -10   -- leaving: gets on this badly with the members on average...
local LEAVE_RIVAL    = -50   -- ...or can't stand one of them
local LEAVE_CHANCE   = 0.2   -- per check, times fickleness (1 - loyal)
linkshell.MATE_BONUS = 20    -- how much a linkshell mate counts above a stranger when picking a party

-- Word lists for names. Must match tools/web_creator/linkshells.py.
-- Each adjective + noun fits in 20 letters.
local ADJECTIVES =
{
    'Silver', 'Crimson', 'Azure', 'Golden', 'Hidden', 'Wandering', 'Lucky', 'Quiet',
    'Starlit', 'Iron', 'Amber', 'Velvet', 'Frost', 'Ember', 'Twilight', 'Merry',
    'Brave', 'Gentle', 'Wild', 'Misty', 'Copper', 'Jade', 'Hollow', 'Swift',
    'Ivory', 'Rusty', 'Moonlit', 'Lost', 'Sunny', 'Stormy', 'Tiny', 'Grand',
    'Noble', 'Sleepy', 'Thorny', 'Cobalt', 'Scarlet', 'Mossy', 'Distant', 'Humble',
}
local NOUNS =
{
    'Lantern', 'Chocobo', 'Crystal', 'Compass', 'Tarutaru', 'Moogle', 'Galka', 'Hearth',
    'Banner', 'Tonberry', 'Voyage', 'Kettle', 'Harbor', 'Feather', 'Anvil', 'Meadow',
    'Wanderers', 'Company', 'Circle', 'Guild', 'Lodge', 'Order', 'Fellows', 'Rangers',
    'Pilgrims', 'Raptors', 'Goblins', 'Cactuar', 'Sprites', 'Wyverns', 'Tavern', 'Caravan',
    'Beacon', 'Garden', 'Pathway', 'Rapids', 'Summit', 'Tidings', 'Embers', 'Crest',
}

-- The linkshell's name: every number up to #ADJECTIVES * #NOUNS gets its own.
function linkshell.name(id)
    if xi.worldbots.testers and xi.worldbots.testers.isShell(id) then
        return 'Testers' -- (worldbots_testers.lua; linkshells.py names it the same)
    end

    local k = math.max(0, (id or 1) - 1)
    local n = #ADJECTIVES
    local adj  = k % n
    local noun = (math.floor(k / n) + 13 * adj) % #NOUNS
    return ADJECTIVES[adj + 1] .. NOUNS[noun + 1]
end

-----------------------------------
-- Registry (server variables, cached here)
-----------------------------------

local reg = nil -- { shells = { [id] = { id, leader, at, members = { [charId] = joinedAt } } }, of = { [charId] = id } }
local nextManageAt = 0

local function load()
    if reg then
        return reg
    end

    reg = { shells = {}, of = {} }
    local last = GetServerVariable('WB_LS_NEXT') - 1
    for id = 1, last do
        local leader = GetServerVariable('WB_LS_' .. id .. '_LEAD')
        if leader > 0 then
            reg.shells[id] = { id = id, leader = leader, at = GetServerVariable('WB_LS_' .. id .. '_AT'), members = {}, officers = {} }
        end
    end

    for _, b in ipairs(GetBotList() or {}) do
        local id = GetServerVariable('WB_LSM_' .. b.charId)
        if id > 0 then
            if reg.shells[id] then
                reg.shells[id].members[b.charId] = GetServerVariable('WB_LSJ_' .. b.charId)
                reg.of[b.charId] = id
                if GetServerVariable('WB_LSO_' .. b.charId) == id then
                    reg.shells[id].officers[b.charId] = true
                end
            else
                SetServerVariable('WB_LSM_' .. b.charId, 0) -- its linkshell broke up meanwhile
            end
        end
    end

    -- Members who were deleted aren't in the bot list any more: a linkshell
    -- left with fewer than two breaks up, one that lost its leader gets a new one.
    local fixes = {}
    for id, shell in pairs(reg.shells) do
        table.insert(fixes, id)
    end

    table.sort(fixes)
    for _, id in ipairs(fixes) do
        local shell = reg.shells[id]
        local ids = {}
        for charId in pairs(shell.members) do
            table.insert(ids, charId)
        end

        table.sort(ids)
        if #ids < 2 then
            for _, charId in ipairs(ids) do
                SetServerVariable('WB_LSM_' .. charId, 0)
                reg.of[charId] = nil
            end

            SetServerVariable('WB_LS_' .. id .. '_LEAD', 0)
            reg.shells[id] = nil
        elseif shell.members[shell.leader] == nil then
            shell.leader = ids[1]
            SetServerVariable('WB_LS_' .. id .. '_LEAD', ids[1])
        end
    end

    return reg
end

-- Forget the cache (a GM reset, tests).
function linkshell.reload()
    reg = nil
end

local function memberCount(shell)
    local n = 0
    for _ in pairs(shell.members) do
        n = n + 1
    end

    return n
end

-- The linkshell a bot belongs to: its id (0 = none).
function linkshell.of(charId)
    return load().of[charId] or 0
end

-----------------------------------
-- Rivalries between linkshells
--
-- Incidents between members of two linkshells build up bad blood between
-- the shells (WB_LSR_<lo>_<hi>, 0..RIVAL_MAX): a poached star, an NM won out
-- from under the other shell, a personal feud incident. It fades by
-- RIVAL_FADE_PER_HOUR. At RIVAL_AT they are declared rivals (WB_LSRD_<lo>_<hi>
-- = 1) and stay so until it falls back to RIVAL_TRUCE: their members snub
-- each other in town and would rather not party together
-- (worldbots_relations.lua), and the news hears about it.
-----------------------------------
local RIVAL_AT            = 40
local RIVAL_TRUCE         = 15
local RIVAL_MAX           = 100
local RIVAL_FADE_PER_HOUR = 1
linkshell.RIVAL_POACH     = 30
linkshell.RIVAL_NM        = 6
linkshell.RIVAL_FEUD      = 3

local logFor -- (below)
local rivalCache = {} -- 'lo_hi' -> { value, declared }
local fadedAt    = nil

local function pairKey(a, b)
    return math.min(a, b) .. '_' .. math.max(a, b)
end

local function rivalry(a, b)
    local key = pairKey(a, b)
    local r = rivalCache[key]
    if r == nil then
        r = { value = GetServerVariable('WB_LSR_' .. key), declared = GetServerVariable('WB_LSRD_' .. key) == 1 }
        rivalCache[key] = r
    end

    return r, key
end

-- Someone online to tell the story through: the leader, else any member.
local function voiceOf(shell)
    if GetPlayerByID(shell.leader) then
        return shell.leader
    end

    for charId in pairs(shell.members) do
        if GetPlayerByID(charId) then
            return charId
        end
    end
end

local function setRivalry(a, b, value)
    local shellA, shellB = load().shells[a], reg.shells[b]
    local r, key = rivalry(a, b)
    r.value = math.max(0, math.min(RIVAL_MAX, value))
    SetServerVariable('WB_LSR_' .. key, math.floor(r.value + 0.5))

    local declare = not r.declared and r.value >= RIVAL_AT
    local truce   = r.declared and r.value <= RIVAL_TRUCE
    if not (declare or truce) then
        return
    end

    r.declared = declare
    SetServerVariable('WB_LSRD_' .. key, declare and 1 or 0)
    if shellA and shellB then
        local nameA, nameB = linkshell.name(a), linkshell.name(b)
        local voice = voiceOf(shellA) or voiceOf(shellB)
        if voice then
            logFor(voice, declare and 'ls_rivalry' or 'ls_truce',
                declare and string.format('Bad blood: the linkshells %s and %s are now rivals', nameA, nameB)
                    or string.format('The rivalry between the linkshells %s and %s has cooled off', nameA, nameB),
                { linkshell = a, name = nameA, other = b, other_name = nameB })
        end
    end
end

-- An incident between two linkshells' members.
function linkshell.addRivalry(a, b, delta)
    if a == 0 or b == 0 or a == b or load().shells[a] == nil or reg.shells[b] == nil then
        return
    end

    setRivalry(a, b, rivalry(a, b).value + delta)
end

-- Are these two bots in linkshells that are declared rivals?
function linkshell.rivals(charId, otherId)
    local a, b = linkshell.of(charId), linkshell.of(otherId)
    return a ~= 0 and b ~= 0 and a ~= b and rivalry(a, b).declared
end

-- The shells' declared rivals: { [otherId] = value }.
function linkshell.rivalsOf(id)
    local out = {}
    for otherId in pairs(load().shells) do
        if otherId ~= id then
            local r = rivalry(id, otherId)
            if r.declared then
                out[otherId] = r.value
            end
        end
    end

    return out
end

-- Every hour: bad blood fades.
local function fadeRivalries(now)
    if fadedAt == nil then
        fadedAt = now
        return
    end

    local hours = math.floor((now - fadedAt) / 3600)
    if hours < 1 then
        return
    end

    fadedAt = fadedAt + hours * 3600
    local ids = {}
    for id in pairs(reg.shells) do
        table.insert(ids, id)
    end

    for i = 1, #ids do
        for j = i + 1, #ids do
            local r = rivalry(ids[i], ids[j])
            if r.value > 0 then
                setRivalry(ids[i], ids[j], r.value - RIVAL_FADE_PER_HOUR * hours)
            end
        end
    end
end

-- Are these two bots in the same linkshell?
function linkshell.mates(charId, otherId)
    local id = linkshell.of(charId)
    return id ~= 0 and id == linkshell.of(otherId)
end

-- { id, name, leader, at, members = { charId, ... } } or nil.
function linkshell.info(id)
    local shell = load().shells[id]
    if shell == nil then
        return nil
    end

    local members = {}
    for charId in pairs(shell.members) do
        table.insert(members, charId)
    end

    table.sort(members)
    return { id = id, name = linkshell.name(id), leader = shell.leader, at = shell.at, members = members }
end

local function nameOf(charId)
    local bot = GetPlayerByID(charId)
    return bot and bot:getName() or ('bot ' .. charId)
end

logFor = function(charId, event, message, data)
    local bot = GetPlayerByID(charId)
    if bot and xi.worldbots.log then
        xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'linkshell', event, message, data)
    end
end

-- The real linkshell behind it (0 = not made yet).
local function engineId(shell)
    return GetServerVariable('WB_LS_' .. shell.id .. '_ENG')
end

-- A colour of its own (fixed by its number): bright 4-bit RGB triples that
-- read well over a character's head.
local COLORS =
{
    { 15, 6, 6 }, { 6, 12, 15 }, { 6, 15, 8 }, { 15, 12, 4 }, { 12, 7, 15 }, { 4, 15, 14 },
    { 15, 8, 12 }, { 10, 15, 4 }, { 15, 10, 6 }, { 8, 9, 15 }, { 15, 15, 8 }, { 14, 6, 15 },
}

local function colorOf(id)
    local c = COLORS[(id - 1) % #COLORS + 1]
    return 0xF000 + c[3] * 256 + c[2] * 16 + c[1] -- a<<12 | b<<8 | g<<4 | r
end

-- Makes the real linkshell, once its leader is online to hold it.
local function makeReal(shell)
    if engineId(shell) ~= 0 or CreateBotLinkshell == nil or GetPlayerByID(shell.leader) == nil then
        return
    end

    local eng = CreateBotLinkshell(shell.leader, linkshell.name(shell.id), colorOf(shell.id))
    if eng and eng > 0 then
        SetServerVariable('WB_LS_' .. shell.id .. '_ENG', eng)
    end
end

-- Its pearl on, for an online member (a no-op when it already is).
local function wearPearl(shell, charId)
    local eng = engineId(shell)
    if eng > 0 and EnsureBotLinkpearl and GetPlayerByID(charId) then
        EnsureBotLinkpearl(charId, eng)
    end
end

-- Its pearl off and gone: now if it's online, else when it next is.
local function dropPearl(shell, charId)
    local eng = engineId(shell)
    if eng <= 0 or RemoveBotLinkshellItems == nil then
        return
    end

    if GetPlayerByID(charId) then
        RemoveBotLinkshellItems(charId, eng)
    else
        SetServerVariable('WB_LSOLD_' .. charId, eng)
    end
end

local function addMember(shell, charId, now)
    shell.members[charId] = now
    reg.of[charId] = shell.id
    SetServerVariable('WB_LSM_' .. charId, shell.id)
    SetServerVariable('WB_LSJ_' .. charId, now)
end

local function setOfficer(shell, charId, on)
    shell.officers[charId] = on or nil
    SetServerVariable('WB_LSO_' .. charId, on and shell.id or 0)
end

local function removeMember(shell, charId)
    dropPearl(shell, charId)
    if shell.officers[charId] then
        setOfficer(shell, charId, false)
    end

    shell.members[charId] = nil
    reg.of[charId] = nil
    SetServerVariable('WB_LSM_' .. charId, 0)
    SetServerVariable('WB_LSJ_' .. charId, 0)

    -- Its HNM mark, attendance and any call go with it (worldbots_endgame.lua).
    if xi.worldbots.endgame and xi.worldbots.endgame.onLeft then
        xi.worldbots.endgame.onLeft(charId)
    end
end

-- (A leader isn't also an officer.)
local function setLeader(shell, charId)
    shell.leader = charId
    SetServerVariable('WB_LS_' .. shell.id .. '_LEAD', charId)
    if shell.officers[charId] then
        setOfficer(shell, charId, false)
    end
end

local function disband(shell)
    local name = linkshell.name(shell.id)
    for charId in pairs(shell.members) do
        logFor(charId, 'disbanded', string.format('The linkshell %s broke up', name), { linkshell = shell.id, name = name })
        removeMember(shell, charId)
    end

    local eng = engineId(shell)
    if eng > 0 and BreakBotLinkshell then
        BreakBotLinkshell(eng)
    end

    SetServerVariable('WB_LS_' .. shell.id .. '_ENG', 0)
    SetServerVariable('WB_LS_' .. shell.id .. '_LEAD', 0)
    reg.shells[shell.id] = nil
end

-- The most sociable of these bots (online ones only; first one otherwise).
local function mostSociable(ids)
    local best, bestScore = ids[1], -1
    for _, id in ipairs(ids) do
        local bot = GetPlayerByID(id)
        if bot then
            local score = xi.worldbots.relations.trait(bot, 'sociable')
            if score > bestScore then
                best, bestScore = id, score
            end
        end
    end

    return best
end

-- Founds a linkshell: the most sociable bot of the group leads it.
function linkshell.found(ids, now)
    load()
    local id = math.max(1, GetServerVariable('WB_LS_NEXT'))
    SetServerVariable('WB_LS_NEXT', id + 1)

    local shell = { id = id, leader = 0, at = now, members = {}, officers = {} }
    reg.shells[id] = shell
    SetServerVariable('WB_LS_' .. id .. '_AT', now)
    for _, charId in ipairs(ids) do
        addMember(shell, charId, now)
    end

    -- The most sociable leads; the other founders are its officers.
    setLeader(shell, mostSociable(ids))
    for _, charId in ipairs(ids) do
        if charId ~= shell.leader then
            setOfficer(shell, charId, true)
        end
    end

    -- In game: the leader's Linkshell, and a Linkpearl for everyone else.
    makeReal(shell)
    for _, charId in ipairs(ids) do
        wearPearl(shell, charId)
    end

    local name   = linkshell.name(id)
    local others = {}
    for _, charId in ipairs(ids) do
        if charId ~= shell.leader then
            table.insert(others, nameOf(charId))
        end
    end

    logFor(shell.leader, 'founded', string.format('%s founded the linkshell %s with %s', nameOf(shell.leader), name, table.concat(others, ', ')),
        { linkshell = id, name = name, size = #ids })
    for _, charId in ipairs(ids) do
        if charId ~= shell.leader then
            logFor(charId, 'joined', string.format('%s joined the linkshell %s', nameOf(charId), name), { linkshell = id, name = name })
        end
    end

    return id
end

function linkshell.join(id, charId, now, inviterId, fromName, fromId)
    local shell = load().shells[id]
    if shell == nil or reg.of[charId] then
        return false
    end

    addMember(shell, charId, now)
    wearPearl(shell, charId)
    local name = linkshell.name(id)
    if fromName then
        logFor(charId, 'poached', string.format('%s was lured away from %s to join %s by %s', nameOf(charId), fromName, name, nameOf(inviterId)),
            { linkshell = id, name = name, invited_by = inviterId, from = fromId, from_name = fromName })
    elseif inviterId then
        logFor(charId, 'joined', string.format("%s joined the linkshell %s at %s's invitation", nameOf(charId), name, nameOf(inviterId)),
            { linkshell = id, name = name, invited_by = inviterId })
    else
        logFor(charId, 'joined', string.format('%s joined the linkshell %s', nameOf(charId), name), { linkshell = id, name = name })
    end

    return true
end

function linkshell.leave(charId, reason)
    local shell = load().shells[reg.of[charId] or 0]
    if shell == nil then
        return
    end

    local name = linkshell.name(shell.id)
    logFor(charId, 'left', string.format('%s left the linkshell %s%s', nameOf(charId), name, reason and (' (' .. reason .. ')') or ''),
        { linkshell = shell.id, name = name, reason = reason })
    removeMember(shell, charId)

    if memberCount(shell) < 2 then
        disband(shell)
    elseif shell.leader == charId then
        -- An officer takes over (the most sociable), else any member.
        local rest = {}
        for id in pairs(next(shell.officers) and shell.officers or shell.members) do
            table.insert(rest, id)
        end

        table.sort(rest)
        setLeader(shell, mostSociable(rest))
        logFor(shell.leader, 'leader', string.format('%s now leads the linkshell %s', nameOf(shell.leader), name), { linkshell = shell.id, name = name })
    end
end

-- The bot was deleted.
function linkshell.forget(charId)
    if linkshell.of(charId) ~= 0 then
        linkshell.leave(charId, 'gone')
    end
end

-----------------------------------
-- Decisions (every MANAGE_SEC, for all online bots)
-----------------------------------

local function onlineBots()
    local list = {}
    local testers = xi.worldbots.testers
    for _, b in ipairs(GetBotList() or {}) do
        -- (Testers - worldbots_testers.lua - never join, leave, found or get
        -- invited: their linkshell is fixed.)
        if b.spawned and not (testers and testers.is(b.charId)) then
            local bot = GetPlayerByID(b.charId)
            if bot then
                table.insert(list, { charId = b.charId, bot = bot })
            end
        end
    end

    return list
end

-- How a member gets on with the other members online: average and worst.
local function standing(charId, shell)
    local total, count, worst = 0, 0, 100
    for otherId in pairs(shell.members) do
        if otherId ~= charId and GetPlayerByID(otherId) then
            local m = xi.worldbots.relations.mutual(charId, otherId)
            total, count, worst = total + m, count + 1, math.min(worst, m)
        end
    end

    return count > 0 and total / count or nil, worst, count
end

local function considerLeaving(entry)
    local shell = reg.shells[reg.of[entry.charId] or 0]
    if shell == nil then
        return false
    end

    local average, worst = standing(entry.charId, shell)
    if average == nil then
        return false -- nobody else online to judge by
    end

    local unhappy = average <= LEAVE_AVERAGE or worst <= LEAVE_RIVAL
    if not unhappy then
        return false
    end

    local fickle = 1 - xi.worldbots.relations.trait(entry.bot, 'loyal')
    if math.random() < LEAVE_CHANCE * fickle then
        linkshell.leave(entry.charId, worst <= LEAVE_RIVAL and 'couldn\'t stand someone in it' or 'didn\'t fit in')
        return true
    end

    return false
end

-- A linkshell's standing in the world: its members' achievement points
-- against the best linkshell's (0..1), published by the website
-- (linkshells.py publish_scores as WB_LS_<id>_SCORE / WB_LS_SCOREMAX).
local function prestige(shell)
    local best = GetServerVariable('WB_LS_SCOREMAX')
    if best <= 0 then
        return 0
    end

    return math.max(0, math.min(1, GetServerVariable('WB_LS_' .. shell.id .. '_SCORE') / best))
end

-- A bot's achievement points against the best bot's (0..1), published by the
-- website (linkshells.py publish_scores: WB_AP_<charid>, WB_AP_MAX). Read from
-- the database, so cached a few minutes per bot.
local TALENT_SEC  = 300
local talentCache = {}
local function talent(charId)
    local now = os.time()
    local hit = talentCache[charId]
    if hit and now - hit.at < TALENT_SEC then
        return hit.value
    end

    local best  = GetServerVariable('WB_AP_MAX')
    local value = best > 0 and math.max(0, math.min(1, GetServerVariable('WB_AP_' .. charId) / best)) or 0
    talentCache[charId] = { at = now, value = value }
    return value
end

-- How much prestige sways a choice: PRESTIGE_MIN for the easygoing up to
-- PRESTIGE_MAX for glory hounds (worth about one more liked member - friends
-- still decide most choices; a strong linkshell wins the close ones).
local PRESTIGE_MIN = 300
local PRESTIGE_MAX = 1000

local function considerJoining(entry, now)
    local sociable = xi.worldbots.relations.trait(entry.bot, 'sociable')
    if sociable < JOIN_SOCIABLE or math.random() >= JOIN_CHANCE * sociable then
        return false
    end

    local bestId, bestScore = nil, -math.huge
    for id, shell in pairs(reg.shells) do
        do
            local friend, liked, total, seen = false, 0, 0, 0
            local byLeader = false
            for otherId in pairs(shell.members) do
                if GetPlayerByID(otherId) then
                    local m = xi.worldbots.relations.mutual(entry.charId, otherId)
                    friend = friend or m >= JOIN_FRIEND
                    if m >= JOIN_LIKED then
                        liked = liked + 1
                    end
                    if otherId == shell.leader and m >= JOIN_LEADER then
                        byLeader = true
                    end
                    total = total + m
                    seen  = seen + 1
                end
            end

            -- Of the linkshells it qualifies for: the one where it's on good
            -- terms with the most members (then the warmest overall), with a
            -- pull towards the strongest (prestige).
            local likedBy = math.min(JOIN_LIKED_BY, math.max(1, math.ceil(seen / 2)))
            local ambition = xi.worldbots.relations.trait(entry.bot, 'competitive')
            local score   = liked * 1000 + total + prestige(shell) * (PRESTIGE_MIN + (PRESTIGE_MAX - PRESTIGE_MIN) * ambition)
            if
                friend and (liked >= likedBy or byLeader) and score > bestScore and
                memberCount(shell) < linkshell.sizeCap(shell)
            then
                bestId, bestScore = id, score
            end
        end
    end

    return bestId ~= nil and linkshell.join(bestId, entry.charId, now)
end

-- How many linkshells the world wants: one per BOTS_PER_SHELL bots.
local function shellTarget()
    return math.max(MIN_SHELLS, math.floor(#(GetBotList() or {}) / BOTS_PER_SHELL))
end

local function shellCount()
    local n = 0
    for _ in pairs(reg.shells) do
        n = n + 1
    end

    return n
end

local function considerFounding(entry, online, now)
    local sociable = xi.worldbots.relations.trait(entry.bot, 'sociable')
    if
        shellCount() >= shellTarget() or
        entry.bot:getMainLvl() < FORM_LEVEL or
        sociable < FORM_SOCIABLE or
        math.random() >= FORM_CHANCE * sociable
    then
        return false
    end

    local friends, close = {}, 0
    for _, other in ipairs(online) do
        if other.charId ~= entry.charId and not reg.of[other.charId] then
            local m = xi.worldbots.relations.mutual(entry.charId, other.charId)
            if m >= FORM_EXTRA then
                table.insert(friends, { charId = other.charId, m = m })
                if m >= FORM_FRIEND then
                    close = close + 1
                end
            end
        end
    end

    if close < FORM_FRIENDS then
        return false
    end

    table.sort(friends, function(a, b)
        if a.m ~= b.m then
            return a.m > b.m
        end

        return a.charId < b.charId
    end)

    -- Its closest friends first; nobody who can't stand one already chosen.
    local group = { entry.charId }
    for _, f in ipairs(friends) do
        if #group >= FORM_GROUP_MAX then
            break
        end

        local fits = true
        for i = 2, #group do
            if xi.worldbots.relations.mutual(group[i], f.charId) <= INVITE_RIVAL then
                fits = false
            end
        end

        if fits then
            table.insert(group, f.charId)
        end
    end

    linkshell.found(group, now)
    return true
end

-- Its members' average level (those online).
local function averageLevel(shell)
    local total, count = 0, 0
    for charId in pairs(shell.members) do
        local bot = GetPlayerByID(charId)
        if bot then
            total, count = total + bot:getMainLvl(), count + 1
        end
    end

    return count > 0 and total / count or 0
end

-- How big it may grow: endgame linkshells are big.
function linkshell.sizeCap(shell)
    local level = averageLevel(shell)
    for _, cap in ipairs(SIZE_CAPS) do
        if level < cap[1] then
            return cap[2]
        end
    end

    return SIZE_CAPS[#SIZE_CAPS][2]
end

-- One online member may invite someone: the leader and sociable members most
-- often. True if someone joined.
local function recruit(shell, online, now)
    if memberCount(shell) >= linkshell.sizeCap(shell) then
        return false
    end

    -- Who's inside (online), and who may invite: the leader and officers.
    local inside, staff, total = {}, {}, 0
    for charId in pairs(shell.members) do
        local bot = GetPlayerByID(charId)
        if bot then
            local member = { charId = charId, bot = bot }
            table.insert(inside, member)
            if charId == shell.leader or shell.officers[charId] then
                member.w = xi.worldbots.relations.trait(bot, 'sociable') * (charId == shell.leader and 2 or 1)
                table.insert(staff, member)
                total = total + member.w
            end
        end
    end

    if total <= 0 then
        return false
    end

    local pick, inviter = math.random() * total, staff[#staff]
    for _, member in ipairs(staff) do
        pick = pick - member.w
        if pick <= 0 then
            inviter = member
            break
        end
    end

    if math.random() >= INVITE_CHANCE * xi.worldbots.relations.trait(inviter.bot, 'sociable') then
        return false
    end

    local endgame  = averageLevel(shell) >= ENDGAME_LEVEL
    local ambition = xi.worldbots.relations.trait(inviter.bot, 'competitive')
    local ours     = prestige(shell)
    local canPoach = ambition >= POACH_AMBITION and now - (shell.poachedAt or 0) >= POACH_COOLDOWN_SEC
    local best, bestScore, bestFrom = nil, -math.huge, nil
    for _, other in ipairs(online) do
        local current = reg.of[other.charId]
        if current ~= shell.id then
            local likes = xi.worldbots.relations.mutual(inviter.charId, other.charId)
            local high  = other.bot:getMainLvl() >= ENDGAME_LEVEL
            local gift  = talent(other.charId)
            local from  = current and reg.shells[current]
            local wanted
            if from then -- in another linkshell: only a star, from a clearly weaker one
                wanted = canPoach and gift >= POACH_TALENT and likes >= SCOUT_LIKE and
                    from.leader ~= other.charId and memberCount(from) > POACH_MIN_SIZE and
                    now - (from.members[other.charId] or now) >= POACH_SETTLE_SEC and
                    ours >= prestige(from) + POACH_EDGE
            else
                wanted = likes >= INVITE_LIKE or (endgame and high and likes >= INVITE_LIKE_EG) or
                    (gift >= SCOUT_TALENT and likes >= SCOUT_LIKE)
            end

            if wanted then
                local worst = 100
                for _, member in ipairs(inside) do
                    worst = math.min(worst, xi.worldbots.relations.mutual(member.charId, other.charId))
                end

                local score = likes + ((endgame and high) and 25 or 0) + gift * TALENT_WEIGHT * (0.3 + 0.7 * ambition)
                if worst > INVITE_RIVAL and score > bestScore then
                    best, bestScore, bestFrom = other, score, from
                end
            end
        end
    end

    if best == nil then
        return false
    end

    if bestFrom then
        -- A star weighs it up: ambitious and not very loyal ones go, unhappy ones sooner.
        local average = standing(best.charId, bestFrom)
        local loyal   = xi.worldbots.relations.trait(best.bot, 'loyal')
        local yes     = POACH_ACCEPT * xi.worldbots.relations.trait(best.bot, 'competitive') * (1 - 0.7 * loyal) +
            ((average or 0) < 0 and POACH_UNHAPPY or 0)
        if math.random() >= yes then
            return false
        end

        shell.poachedAt = now
        local fromName  = linkshell.name(bestFrom.id)
        linkshell.leave(best.charId, 'lured away to ' .. linkshell.name(shell.id))
        local joined = linkshell.join(shell.id, best.charId, now, inviter.charId, fromName, bestFrom.id)
        linkshell.addRivalry(shell.id, bestFrom.id, linkshell.RIVAL_POACH)
        return joined
    end

    -- Loners mostly say no; a sociable bot nearly always says yes.
    if math.random() >= math.max(INVITE_SOCIABLE, xi.worldbots.relations.trait(best.bot, 'sociable')) then
        return false
    end

    return linkshell.join(shell.id, best.charId, now, inviter.charId)
end

-- Officers wanted: one per OFFICER_PER members (at least one).
local function officerTarget(shell)
    return math.max(1, math.ceil(memberCount(shell) / OFFICER_PER))
end

local function officerCount(shell)
    local n = 0
    for _ in pairs(shell.officers) do
        n = n + 1
    end

    return n
end

-- Makes officers: the founders of a linkshell that has none yet (from before
-- officers), then - while it has fewer than officerTarget - the member the
-- leader likes most (the leader must be online: its feelings are read off it).
local function promote(shell)
    local name = linkshell.name(shell.id)
    if next(shell.officers) == nil then
        for charId, joinedAt in pairs(shell.members) do
            if charId ~= shell.leader and joinedAt == shell.at then
                setOfficer(shell, charId, true)
            end
        end
    end

    local leader = GetPlayerByID(shell.leader)
    if leader == nil or officerCount(shell) >= officerTarget(shell) then
        return
    end

    local best, bestLike = nil, -math.huge
    for charId in pairs(shell.members) do
        if charId ~= shell.leader and not shell.officers[charId] then
            local like = xi.worldbots.relations.affinity(leader, charId)
            if like > bestLike or (like == bestLike and best and charId < best) then
                best, bestLike = charId, like
            end
        end
    end

    if best then
        setOfficer(shell, best, true)
        logFor(best, 'officer', string.format('%s made %s an officer of the linkshell %s', nameOf(shell.leader), nameOf(best), name),
            { linkshell = shell.id, name = name, by = shell.leader })
    end
end

-- Puts out a member many others can't stand. True if someone was kicked.
local function kick(shell)
    local online = {}
    for charId in pairs(shell.members) do
        if GetPlayerByID(charId) then
            table.insert(online, charId)
        end
    end

    if #online < KICK_MIN + 1 or math.random() >= KICK_CHANCE then
        return false
    end

    -- The most disliked member (not the leader).
    local worst, worstCount = nil, 0
    for _, charId in ipairs(online) do
        if charId ~= shell.leader then
            local count = 0
            for _, otherId in ipairs(online) do
                if otherId ~= charId and xi.worldbots.relations.mutual(charId, otherId) <= KICK_DISLIKE then
                    count = count + 1
                end
            end

            if count >= KICK_MIN and count >= (#online - 1) * KICK_SHARE and count > worstCount then
                worst, worstCount = charId, count
            end
        end
    end

    if worst == nil then
        return false
    end

    -- Who does it: the leader for an officer; else the leader or an officer
    -- online - whoever dislikes them most.
    local kicker, kickerLike = nil, math.huge
    for _, charId in ipairs(online) do
        local allowed = charId == shell.leader or (shell.officers[charId] and not shell.officers[worst])
        if allowed and charId ~= worst then
            local like = xi.worldbots.relations.mutual(charId, worst)
            if like < kickerLike then
                kicker, kickerLike = charId, like
            end
        end
    end

    if kicker == nil then
        return false
    end

    local name = linkshell.name(shell.id)
    logFor(kicker, 'kicked', string.format('%s removed %s from the linkshell %s (%d members could not stand them)',
        nameOf(kicker), nameOf(worst), name, worstCount), { linkshell = shell.id, name = name, kicked = worst })
    linkshell.leave(worst, 'removed by ' .. nameOf(kicker))
    return true
end

-- Throttled; called from every bot's relations tick.
function linkshell.manage(now)
    if now < nextManageAt or xi.worldbots.relations == nil then
        return
    end

    nextManageAt = now + MANAGE_SEC
    load()
    fadeRivalries(now)

    local online = onlineBots()
    -- A fair turn order: shuffled, so the same bots don't always act first.
    for i = #online, 2, -1 do
        local j = math.random(1, i)
        online[i], online[j] = online[j], online[i]
    end

    local founded = false -- one new linkshell per check at most
    for _, entry in ipairs(online) do
        if reg.of[entry.charId] then
            considerLeaving(entry)
        elseif not considerJoining(entry, now) and not founded then
            founded = considerFounding(entry, online, now)
        end
    end

    -- Officers and the leader: put out a member nobody can stand, keep enough
    -- officers, and invite bots they get on with.
    local ids = {}
    for id in pairs(reg.shells) do
        table.insert(ids, id)
    end

    for _, id in ipairs(ids) do
        local shell = reg.shells[id]
        if xi.worldbots.testers and xi.worldbots.testers.isShell(id) then
            shell = nil -- (the testers' linkshell: nobody kicked, promoted or invited)
        end
        if shell then
            kick(shell)
        end

        shell = reg.shells[id] -- (a kick can break a small one up)
        if shell and not (xi.worldbots.testers and xi.worldbots.testers.isShell(id)) then
            promote(shell)
            recruit(shell, online, now)
        end
    end

    -- In game: every linkshell made real once its leader is about, and every
    -- online member wearing its pearl (one who was offline when it joined or
    -- the linkshell was made, or whose inventory was full). Pearls of
    -- linkshells left while offline come off.
    for _, shell in pairs(reg.shells) do
        makeReal(shell)
    end

    for _, entry in ipairs(online) do
        local shell = reg.shells[reg.of[entry.charId] or 0]
        if shell then
            wearPearl(shell, entry.charId)
        end

        local old = GetServerVariable('WB_LSOLD_' .. entry.charId)
        if old > 0 and RemoveBotLinkshellItems then
            if shell == nil or engineId(shell) ~= old then
                RemoveBotLinkshellItems(entry.charId, old)
            end

            SetServerVariable('WB_LSOLD_' .. entry.charId, 0)
        end
    end
end

-- Seeking a party is more appealing with linkshell mates around: +0.25 when
-- another member is online.
function linkshell.seekBonus(charId)
    local shell = load().shells[reg.of[charId] or 0]
    if shell == nil then
        return 0
    end

    for otherId in pairs(shell.members) do
        if otherId ~= charId and GetPlayerByID(otherId) then
            return 0.25
        end
    end

    return 0
end

return linkshell
