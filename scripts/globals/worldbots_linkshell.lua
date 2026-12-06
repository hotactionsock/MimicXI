-----------------------------------
-- xi.worldbots.linkshell - bot linkshells, social and endgame.
--
-- Every bot can be in two linkshells at once, as players are:
--   social  - circles of friends (Linkshell 2 beside an endgame shell, else 1). Open to any
--             level; formed, joined and left over friendships.
--   endgame - HNM linkshells (worn in the Linkshell 1 slot, so its name is
--             the one over the bot's head; a bot in only a social shell wears
--             that in Linkshell 1 - linkshell.slotFor). For bots with a main job at
--             EG_LEVEL+; built around what the shell needs - jobs, roles -
--             rather than who's friends with whom. They run the linkshell
--             events (worldbots_endgame.lua: the roster, bank, calendar,
--             loot council, alliances); social shells don't.
-- Every linkshell from before the split (2026-11-19) became a social one;
-- endgame linkshells form from scratch. (The testers' shell is an endgame one.)
--
-- Social linkshells:
--   forming - only a few: while there are fewer than one per 30 bots (at
--             least 3), a sociable bot of level 15+ with a good friend not
--             in a linkshell founds one with them (and up to three more it
--             gets on with); the most sociable of the group leads it
--   officers - the founders (all but the leader) are its officers; as it
--             grows it gets one more per 5 members - the member the leader
--             likes most. A leader who leaves hands over to an officer
--   inviting - then they grow: each check the leader or an officer (the
--             leader and sociable ones most often) may invite a bot it
--             likes, never one someone inside can't stand. No member limit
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
-- Endgame linkshells:
--   eligible - a main job at EG_LEVEL+ (worldbots_endgame.lua mainLevel)
--   forming  - while there are fewer than one per EG_BOTS_PER_SHELL eligible
--              bots, an ambitious (competitive) eligible bot founds one with
--              a few eligible bots it doesn't dislike, roles spread out
--              (a tank and a healer before a third damage dealer). The
--              founder leads; the rest are its officers
--   applying - an eligible bot without one applies to the shell it rates
--              best: its standing in the world (prestige), friends inside,
--              and whether the shell needs its role; never one where
--              someone can't stand it, nor one that turned it down lately
--   review   - the leader or an officer online takes the applications in
--              turn: turned down outright if the reviewer distrusts it,
--              someone inside can't stand it or the shell is full; else it
--              is appraised (linkshell.appraise, asked for 2026-12-03) -
--              its jobs at 75 (more for roles the shell is short of), its
--              record (HNM victories, any shell - WB_EGW_), its gear and
--              standing, its temperament and what it expects in loot, and
--              how it gels with the members (the leader and officers count
--              far more) - and gets in if the total clears the shell's bar
--              (higher for a stronger shell, lower for a role it needs).
--              Scores are kept for the website (WB_LSAPS_ / WB_LSAPG_).
--              An application nobody looks at in EG_APP_EXPIRE_SEC lapses
--   recruit  - nobody joins an endgame shell without applying: officers and
--              the leader court eligible bots that fill a role it's short
--              of, and stars - even from a clearly weaker endgame shell -
--              who then apply (WB_LSAPC_ = who courted them; a courted
--              bot from another shell moves over if it gets in)
--   leaving, kicking, officers - as social shells (leaving less readily:
--              an endgame shell is a commitment); a leader who leaves hands
--              over to the most ambitious officer
--
-- Ranks (both kinds): Leader, Officer, Member, Recruit, Applicant.
--   applicant - applied to an endgame shell, awaiting a decision (WB_LSAP_)
--   recruit   - joined, on probation (WB_LSRC_ / endgame WB_LSERC_ = 1): once
--               it has been in RECRUIT_SEC and shown some activity (an event
--               attended - endgame; RECRUIT_PARTIES parties with members -
--               social) and gets on with the members, the leader or an
--               officer online makes it a member; still not there after
--               RECRUIT_MAX_SEC, or not getting on, it's let go
--   founders start as leader and officers; everyone else joins as a recruit
-- Each shell has a bank (worldbots_lsbank.lua): gil and items its members
-- give and use, by rank.
--
-- Linkshell mates (either shell) are preferred party mates after close
-- friends (see relations.rankForParty), and a bot in a linkshell looks for a
-- party more.
--
-- Kept as server variables (server_variables - the website reads them too):
--   WB_LS_NEXT          the next linkshell number (both kinds share it)
--   WB_LS_<id>_LEAD     its leader's charid (0 = broken up)
--   WB_LS_<id>_AT       when it was founded (Unix time)
--   WB_LS_<id>_KIND     1 = endgame (0 = social)
--   social:  WB_LSM_<charid> (its linkshell), WB_LSJ_ (joined at), WB_LSO_ (officer of)
--   endgame: WB_LSE_<charid>, WB_LSEJ_, WB_LSEO_ (the same, for its endgame shell)
--   WB_LS_SPLIT         1 = the social/endgame split has been made
-- Names come from the number (linkshell.name): a single CamelCase word of up
-- to 20 letters, as real linkshell names must be - the website's
-- linkshells.py has the same word lists.
--
-- In game: each is a real linkshell (the linkshells table), its leader
-- holding the Linkshell and every member a Linkpearl - endgame in the
-- Linkshell 1 slot, social in Linkshell 2 (botparty.cpp CreateBotLinkshellIn
-- / EnsureBotLinkpearlIn). Kept as:
--   WB_LS_<id>_ENG      its real linkshell id (0 = not made yet - made once
--                       its leader is online)
--   WB_LSOLD_<charid>   a social linkshell whose pearl a bot still holds after
--   WB_LSEOLD_<charid>  leaving while offline (endgame: the second): taken off
--                       when it's next online
-- Breaking up breaks the real linkshell too. Until the engine can wear a
-- pearl in a chosen slot (EnsureBotLinkpearlIn), endgame shells don't form.
--
-- Player-founded linkshells (bought in the website's Shard shop, shop.py;
-- asked for 2026-12-03): a sponsor's bot founds one with a second bot, under a
-- name the player typed; more of the sponsor's and their friends' bots are
-- added from the website (linkshell.playerFound / playerAdd / playerRemove /
-- playerDisband, via !worldbot linkshell player|add|remove|disband).
--   WB_LS_<id>_PL         the founding account (0 = a bot-founded shell)
--   WB_LS_<id>_NM1..NM4   its name, 5 letters to a variable (linkshell.packName)
--   [WB]LSLock / [WB]LSELock (char vars)  the shell a sponsor put this bot in:
--               it never leaves on its own, isn't kicked, let go or poached,
--               and joins as a member (no probation). The founder's bot is
--               locked as leader; if it is taken out, the shell breaks up.
-- Everyone else lives there as in any other shell.
-- The founding sponsor runs it from the website (asked for 2026-12-03):
--   officers - picked by the sponsor (playerOfficer); nobody is promoted on
--              its own
--   WB_LS_<id>_CFG  endgame settings, written by the website (player_ls.py):
--              apps (0 officers decide, 1 the sponsor decides, 2 closed)
--              + 4 * recruiting off + 8 * roles wanted (bits: tank 1,
--              healer 2, support 4, damage 8; none = any)
--              + 128 * standards (0 normal, 1 relaxed, 2 strict: the bar -/+ 10)
--   With the sponsor deciding, applications wait up to a day (at most
--   APP_MANUAL_MAX at once) for playerDecide.
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.linkshell = xi.worldbots.linkshell or {}

local linkshell = xi.worldbots.linkshell

linkshell.SOCIAL  = 'social'
linkshell.ENDGAME = 'endgame'

-- Per kind: its membership variables and the slot its pearl is worn in.
local K =
{
    social  = { mem = 'WB_LSM_', join = 'WB_LSJ_', off = 'WB_LSO_', rec = 'WB_LSRC_', old = 'WB_LSOLD_', lock = '[WB]LSLock', label = 'the linkshell' },
    endgame = { mem = 'WB_LSE_', join = 'WB_LSEJ_', off = 'WB_LSEO_', rec = 'WB_LSERC_', old = 'WB_LSEOLD_', lock = '[WB]LSELock', label = 'the endgame linkshell' },
}

-- Probation (recruits).
local RECRUIT_SEC      = 3 * 86400 -- in this long before it can be made a member...
local RECRUIT_PARTIES  = 3         -- ...with this many parties with members (social) / an event attended (endgame)...
local RECRUIT_LIKED    = -10       -- ...and getting on with the members online at least this well (average)
local RECRUIT_MAX_SEC  = 7 * 86400 -- not there after this long: let go
local RECRUIT_SOUR_SEC = 86400     -- getting on badly after this long: let go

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
-- someone inside can't stand.
local INVITE_CHANCE   = 0.35 -- per check, times the inviter's sociability
local INVITE_LIKE     = 20   -- the inviter likes them this much
local INVITE_RIVAL    = -30  -- nobody online inside feels this badly about them
local INVITE_SOCIABLE = 0.1  -- loners mostly turn invitations down
-- Talent (a bot's achievement points against the best bot's, 0..1 - see
-- talent()): linkshells court high scorers. A scout needs only not to dislike
-- one; how much talent counts goes by the inviter's ambition (competitive).
local SCOUT_TALENT    = 0.5  -- this talented: invited without being a friend...
local SCOUT_LIKE      = 0    -- ...as long as the inviter doesn't dislike them
local TALENT_WEIGHT   = 40   -- invite score per unit of talent, times 0.3..1 by ambition
-- Poaching: an ambitious inviter may lure a star away from a clearly weaker
-- linkshell (of the same kind). Stars that are competitive and not very loyal
-- go; an unhappy one goes more readily. Never a leader, never from a shell of
-- POACH_MIN_SIZE or fewer, never someone who joined their shell in the last
-- POACH_SETTLE_SEC, and each linkshell poaches at most once per POACH_COOLDOWN_SEC.
local POACH_TALENT       = 0.6
local POACH_EDGE         = 0.15 -- its prestige beats theirs by this much (0..1 scale)
local POACH_AMBITION     = 0.5  -- the inviter is at least this competitive
local POACH_ACCEPT       = 0.6  -- yes chance: this times competitive times (1 - 0.7 * loyal)...
local POACH_UNHAPPY      = 0.25 -- ...plus this if it isn't getting on with its own shell
local POACH_MIN_SIZE     = 3
local POACH_SETTLE_SEC   = 24 * 3600
local POACH_COOLDOWN_SEC = 6 * 3600
local NO_CAP          = 100000 -- linkshells have no member limit (uncapped 2026-11-19)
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

-- Endgame linkshells.
local EG_LEVEL          = 70    -- a main at this level: eligible (decided 2026-11-19)
linkshell.EG_LEVEL      = EG_LEVEL
local EG_BOTS_PER_SHELL = 18    -- one endgame shell per this many eligible bots (at least one, from EG_MIN_ELIGIBLE)
local EG_MIN_ELIGIBLE   = 6
local EG_MAX_SHELLS     = 8
local EG_FORM_AMBITION  = 0.45  -- founders are at least this competitive
local EG_FORM_CHANCE    = 0.3   -- per check, times competitiveness
local EG_FORM_MIN       = 3     -- founding members, the founder included
local EG_FORM_MAX       = 6
local EG_FORM_DISLIKE   = -10   -- a founder takes along nobody it (or one already chosen) feels this badly about
local EG_SIZE_CAP       = 50     -- endgame shells: no more members than this (asked for 2026-11-25)
local EG_TEAM           = 18    -- role shares are worked out against at least a team this size
local EG_ROLE_SHARE     = { tank = 0.15, healer = 0.22, support = 0.18, damage = 0.45 }
local EG_APPLY_CHANCE   = 0.35  -- per check, times 0.4..1 by ambition
local EG_APP_EXPIRE_SEC = 45 * 60
local EG_REJECT_SEC     = 6 * 3600 -- doesn't apply to a shell that turned it down this recently
local EG_REVIEWS        = 3     -- applications a shell looks at per check
local EG_DISTRUST       = -30   -- the reviewer feels this badly about it: no
local EG_STAR           = 0.5   -- talent at which a shell takes it whatever its role
local EG_INVITE_CHANCE  = 0.3   -- per check, a shell's staff invite someone (times the inviter's ambition, at least half)
local EG_LEAVE_FACTOR   = 0.5   -- leaving an endgame shell: this times as likely
-- Appraising an application (linkshell.appraise): each part 0..100, weighted.
local EG_WEIGHTS = { coverage = 0.25, history = 0.15, power = 0.2, personality = 0.15, gel = 0.25 }
local EG_BAR_BASE     = 45    -- the total an application needs...
local EG_BAR_PRESTIGE = 25    -- ...plus this times the shell's prestige (0..1)
local EG_BAR_NEED     = 8     -- ...less this when it needs the role (more when it has plenty)
local EG_WINS_FULL    = 10    -- HNM victories for a full record
local EG_COURTED_GEL  = 10    -- courted by the leader or an officer: this much warmer
local EG_GEL_WEIGHT   = { leader = 6, officer = 3, member = 1 }
-- Player linkshells' settings (WB_LS_<id>_CFG - see the header).
local ROLE_BITS             = { tank = 1, healer = 2, support = 4, damage = 8 }
local STANDARDS_SHIFT       = { [0] = 0, [1] = -10, [2] = 10 }
local APP_MANUAL_EXPIRE_SEC = 24 * 3600
local APP_MANUAL_MAX        = 12

-- Word lists for names. Must match tools/web_creator/linkshells.py.
-- Multi-pattern, season-seeded linkshell name pools (each <= 20 ASCII letters).
-- Split by shell kind (Endgame by timezone sphere vs. Social) so HNM guilds
-- and casual social shells feel distinct and never repeat across seasons.
-- Must match tools/web_creator/linkshells.py verbatim.
local EG_NAMES_EU =
{
    'Aegis', 'KnightsOfAltana', 'Valhalla', 'Sovereign', 'TheVanguard', 'Avalon', 'OrderOfZilart',
    'Requiem', 'CrownGuard', 'Excalibur', 'Elysium', 'TheTemplars', 'KeepersOfSky', 'Bastion',
    'Pendragon', 'Sanctum', 'LordsOfAery', 'ThePaladins', 'Galahad', 'Rhapsody', 'Monarch',
    'DawnOfRuAun', 'Covenant', 'Highguard', 'Camelot', 'TheArchons', 'Scepter', 'Paragon', 'Imperial',
}
local EG_NAMES_NA =
{
    'Nemesis', 'MidnightWatch', 'TheRevenants', 'Calamity', 'Apex', 'Dominion', 'IronFrontier',
    'Obsidian', 'Vendetta', 'Purgatory', 'Oblivion', 'BaneOfKings', 'TheForsaken', 'Outriders',
    'Overdrive', 'Blacklisted', 'Havoc', 'SonsOfAery', 'Reckoning', 'TheCorsairs', 'Valkyrie',
    'Nightfall', 'Maelstrom', 'Rapture', 'Bloodmoon', 'Dreadnought', 'Renegades', 'Aftermath', 'Catalyst',
}
local EG_NAMES_JP =
{
    'Akatsuki', 'SouthernCross', 'Kurogane', 'Tsukuyomi', 'Shinigami', 'RisingTide', 'Raiden',
    'Kagero', 'Ragnarok', 'Amano', 'Shogunate', 'Mikazuki', 'KazeNoKuni', 'TheRonin',
    'Amaterasu', 'Hayabusa', 'Kitsune', 'Oboro', 'Tengu', 'Hoshizora', 'PacificRim',
    'TasmanGuard', 'OutbackCrew', 'CoralReef', 'StarOfEdo', 'Muramasa', 'Banzai', 'Yokai', 'Kenshin',
}
local EG_NAMES_BRIDGE =
{
    'Solstice', 'Eclipse', 'Tempest', 'Mirage', 'Horizon', 'Dawnbreakers', 'OasisOrder',
    'Sunfire', 'TheNomads', 'Zenith', 'Meridian', 'Equinox', 'DunesOfGold', 'AstralGuard',
    'PhoenixRise', 'Sandstorm', 'Crescent', 'Vespera', 'Aurelia', 'Citadel', 'Sirocco',
    'Alchemist', 'Halcyon', 'Vanguardia', 'Solaris', 'Zephyr', 'Saffron', 'Monolith', 'Aether',
}
local SOCIAL_NAMES =
{
    -- Playful FFXI phrases & nostalgia
    'ValkurmSurvivors', 'PullingTrains', 'RaisePlease', 'SneakAndInvis', 'AFKInJeuno',
    'BouncingMandys', 'CrabCampers', 'DunesVeterans', 'LinkPlease', 'NoobsInc',
    'ChocoboRiders', 'WarpPlease', 'SubjobQuest', 'AirshipMissed', 'GilFinders',
    'ReraiseUp', 'CampingLeaping', 'WaitingOnBoat', 'VanaTourists', 'MogGardeners',
    'TrainToZone', 'OutOfMP', 'ProvokeReady', 'SkillchainPro', 'RestForMP',
    -- Taverns, clubs & hangouts
    'MogHouseCrew', 'TarutaruTeaClub', 'MhauraFerry', 'SelbinaSunset', 'JeunoLounge',
    'AirshipDeck', 'KazhamTikiBar', 'PortsideBrew', 'NorgHideout', 'SanctuaryInn',
    'BastokFoundry', 'SanDOriaPub', 'WindurstBistro', 'WhitegateTea', 'RabaoOasis',
    'TavnaziaRefuge', 'AlZahbiBazaar', 'NashmauDock', 'RuludeTerrace', 'ChocoboStables',
    'SandoriaBakery', 'MetalworksBar', 'PortBastokPier', 'SarutaCamp', 'BibikiBeach',
    -- Warm single & compound adventure words
    'Wanderlust', 'Hearthfire', 'Wayfarers', 'Daybreak', 'Sunseekers',
    'Fireflies', 'Driftwood', 'Starfall', 'Moonbeam', 'Breezeway',
    'Campfire', 'Wildflower', 'Stargazers', 'Pathfinders', 'Storytellers',
    'Hearthstone', 'Evergreen', 'Sunlit', 'Cloudwalk', 'Riverbend',
    'Lanternlight', 'Meadowlark', 'Tidepool', 'Windchime', 'Duskfall',
    -- Lore & plural crews
    'WindsOfSaruta', 'TheMoogles', 'FriendsOfVana', 'SonsOfBastok', 'RangersOfRonfaure',
    'GoblinBazaar', 'TheChocobos', 'TailsOfTaru', 'KeepersOfTheInn', 'KnightsOfDunes',
    'GuildOfCrafters', 'ChildrenOfAltana', 'MatesOfMhaura', 'FishersOfSelbina', 'TheGalkas',
    'ElvaanExiles', 'MithraTroupe', 'HumeTravelers', 'RidersOfTheWind', 'TheMandragoras',
    'CactuarClub', 'TonberryFolks',
}

local LS_SPHERES_FALLBACK = { 0, -5, 9, 1, -8, 11, 3, -6 }

-- The linkshell's name: split by kind (Endgame sphere vs. Social) and seeded
-- by WB_SEASON so seasonal resets produce fresh, non-repeating rosters.
-- A typed name in server variables (integers only): 5 letters to a variable,
-- base 53 (A-Z 1..26, a-z 27..52), NAME_VARS variables - 20 letters at most.
-- linkshells.py unpacks the same way.
local NAME_BASE, NAME_PER, NAME_VARS = 53, 5, 4

local function letterCode(ch)
    local b = ch:byte()
    if b >= 65 and b <= 90 then
        return b - 64
    elseif b >= 97 and b <= 122 then
        return b - 96 + 26
    end
    return nil
end

-- A name's variables (nil if it isn't 1-20 plain letters).
function linkshell.packName(text)
    text = tostring(text or '')
    if #text < 1 or #text > NAME_PER * NAME_VARS or not text:match('^%a+$') then
        return nil
    end

    local out = {}
    for i = 1, NAME_VARS do
        local v, mul = 0, 1
        for j = 1, NAME_PER do
            local pos = (i - 1) * NAME_PER + j
            if pos <= #text then
                v = v + letterCode(text:sub(pos, pos)) * mul
            end
            mul = mul * NAME_BASE
        end
        out[i] = v
    end
    return out
end

local function customName(id)
    local text = {}
    for i = 1, NAME_VARS do
        local v = GetServerVariable(string.format('WB_LS_%d_NM%d', id, i))
        if v <= 0 then
            break
        end
        for _ = 1, NAME_PER do
            local c = v % NAME_BASE
            v = math.floor(v / NAME_BASE)
            if c == 0 then
                break
            end
            text[#text + 1] = string.char(c <= 26 and (c + 64) or (c - 26 + 96))
        end
    end
    return #text > 0 and table.concat(text) or nil
end

function linkshell.name(id)
    if xi.worldbots.testers and xi.worldbots.testers.isShell(id) then
        return 'Testers' -- (worldbots_testers.lua; linkshells.py names it the same)
    end

    local typed = id and GetServerVariable and customName(id)
    if typed then
        return typed -- (a player-founded shell)
    end

    id = math.max(1, id or 1)
    local season = GetServerVariable and GetServerVariable('WB_SEASON') or 0
    if season <= 0 then
        season = 1
    end

    local kind = GetServerVariable and GetServerVariable(string.format('WB_LS_%d_KIND', id)) or 0
    if kind == 1 then
        local off = (xi.worldbots.tz and xi.worldbots.tz.ofLinkshell) and xi.worldbots.tz.ofLinkshell(id)
            or LS_SPHERES_FALLBACK[((id - 32) % #LS_SPHERES_FALLBACK) + 1]
        local pool
        if off == 0 or off == 1 then
            pool = EG_NAMES_EU
        elseif off >= -8 and off <= -5 then
            pool = EG_NAMES_NA
        elseif off >= 8 and off <= 11 then
            pool = EG_NAMES_JP
        else
            pool = EG_NAMES_BRIDGE
        end
        local idx = ((id - 1) * 5 + (season - 1) * 11) % #pool
        return pool[idx + 1]
    end

    local idx = ((id - 1) * 7 + (season - 1) * 19) % #SOCIAL_NAMES
    return SOCIAL_NAMES[idx + 1]
end

-- Can endgame shells exist yet? (Their pearls go in the Linkshell 1 slot and
-- social ones move to Linkshell 2 - an engine that can choose the slot.)
function linkshell.splitReady()
    return EnsureBotLinkpearlIn ~= nil and CreateBotLinkshellIn ~= nil
end

-----------------------------------
-- Registry (server variables, cached here)
-----------------------------------

-- { shells = { [id] = { id, kind, leader, at, members = { [charId] = joinedAt }, officers = {} } },
--   of = { social = { [charId] = id }, endgame = { [charId] = id } } }
local reg = nil
local nextManageAt = 0

-- Applications to endgame shells (kept on the module table: a reload keeps them).
linkshell._apps     = linkshell._apps or {}     -- shellId -> { [charId] = appliedAt }
linkshell._rejected = linkshell._rejected or {} -- 'charId_shellId' -> until

local function kindOfVar(id)
    return GetServerVariable('WB_LS_' .. id .. '_KIND') == 1 and linkshell.ENDGAME or linkshell.SOCIAL
end

-- The split, once: every linkshell from before is a social one, so the
-- endgame state its members built up there (HNM marks, attendance, calls -
-- worldbots_endgame.lua) starts afresh in the endgame shells to come.
local function splitOnce()
    if GetServerVariable('WB_LS_SPLIT') == 1 then
        return
    end

    local testers = xi.worldbots.testers
    for _, b in ipairs(GetBotList() or {}) do
        if not (testers and testers.is(b.charId)) then
            for _, key in ipairs({ 'WB_LSH_', 'WB_LSA_', 'WB_LSC_', 'WB_LSCJ_' }) do
                if GetServerVariable(key .. b.charId) ~= 0 then
                    SetServerVariable(key .. b.charId, 0)
                end
            end
        end
    end

    SetServerVariable('WB_LS_SPLIT', 1)
    print('[worldbots] linkshells split: every existing linkshell is now a social one; endgame linkshells form from scratch')
end

local function load()
    if reg then
        return reg
    end

    reg = { shells = {}, of = { social = {}, endgame = {} } }
    local testShell = GetServerVariable('WB_TESTERS_LS') -- (worldbots_testers.lua - read directly: it may load after this)
    local last = GetServerVariable('WB_LS_NEXT') - 1
    for id = 1, last do
        local leader = GetServerVariable('WB_LS_' .. id .. '_LEAD')
        if leader > 0 then
            -- The testers' shell is an endgame one (they test the endgame).
            if id == testShell and kindOfVar(id) ~= linkshell.ENDGAME then
                SetServerVariable('WB_LS_' .. id .. '_KIND', 1)
            end

            reg.shells[id] = { id = id, kind = kindOfVar(id), leader = leader, at = GetServerVariable('WB_LS_' .. id .. '_AT'), members = {}, officers = {} }
        end
    end

    for _, b in ipairs(GetBotList() or {}) do
        -- A member of an endgame shell kept in the social variables (the
        -- testers, from before the split): moved over.
        local sid = GetServerVariable('WB_LSM_' .. b.charId)
        if sid > 0 and reg.shells[sid] and reg.shells[sid].kind == linkshell.ENDGAME and GetServerVariable('WB_LSE_' .. b.charId) == 0 then
            SetServerVariable('WB_LSE_' .. b.charId, sid)
            SetServerVariable('WB_LSEJ_' .. b.charId, GetServerVariable('WB_LSJ_' .. b.charId))
            SetServerVariable('WB_LSEO_' .. b.charId, GetServerVariable('WB_LSO_' .. b.charId) == sid and sid or 0)
            SetServerVariable('WB_LSM_' .. b.charId, 0)
            SetServerVariable('WB_LSJ_' .. b.charId, 0)
            SetServerVariable('WB_LSO_' .. b.charId, 0)
        end

        for kind, k in pairs(K) do
            local id = GetServerVariable(k.mem .. b.charId)
            if id > 0 then
                local shell = reg.shells[id]
                if shell and shell.kind == kind then
                    shell.members[b.charId] = GetServerVariable(k.join .. b.charId)
                    reg.of[kind][b.charId] = id
                    if GetServerVariable(k.off .. b.charId) == id then
                        shell.officers[b.charId] = true
                    elseif GetServerVariable(k.rec .. b.charId) == 1 then
                        shell.recruits = shell.recruits or {}
                        shell.recruits[b.charId] = true
                    end
                else
                    SetServerVariable(k.mem .. b.charId, 0) -- its linkshell broke up meanwhile
                end
            end
        end
    end

    -- Members who were deleted aren't in the bot list any more: a linkshell
    -- left with fewer than two breaks up, one that lost its leader gets a new one.
    local fixes = {}
    for id in pairs(reg.shells) do
        table.insert(fixes, id)
    end

    table.sort(fixes)
    for _, id in ipairs(fixes) do
        local shell = reg.shells[id]
        local k = K[shell.kind]
        local ids = {}
        for charId in pairs(shell.members) do
            table.insert(ids, charId)
        end

        table.sort(ids)
        if #ids < 2 then
            for _, charId in ipairs(ids) do
                SetServerVariable(k.mem .. charId, 0)
                reg.of[shell.kind][charId] = nil
            end

            SetServerVariable('WB_LS_' .. id .. '_LEAD', 0)
            reg.shells[id] = nil
        elseif shell.members[shell.leader] == nil then
            shell.leader = ids[1]
            SetServerVariable('WB_LS_' .. id .. '_LEAD', ids[1])
        end
    end

    -- Applications waiting (WB_LSAP_<charid> = the shell, WB_LSAPT_ = when).
    for _, b in ipairs(GetBotList() or {}) do
        local id = GetServerVariable('WB_LSAP_' .. b.charId)
        if id > 0 then
            if reg.shells[id] and (reg.of.endgame[b.charId] == nil or
                (reg.of.endgame[b.charId] ~= id and GetServerVariable('WB_LSAPC_' .. b.charId) > 0)) then
                linkshell._apps[id] = linkshell._apps[id] or {}
                linkshell._apps[id][b.charId] = GetServerVariable('WB_LSAPT_' .. b.charId)
            else
                SetServerVariable('WB_LSAP_' .. b.charId, 0)
            end
        end
    end

    splitOnce()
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

-- The social linkshell a bot belongs to: its id (0 = none).
function linkshell.of(charId)
    return load().of.social[charId] or 0
end

-- Its endgame linkshell (0 = none).
function linkshell.endgameOf(charId)
    return load().of.endgame[charId] or 0
end

-- Both: social, endgame (0 = none).
function linkshell.shellsOf(charId)
    load()
    return reg.of.social[charId] or 0, reg.of.endgame[charId] or 0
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
-- (worldbots_relations.lua), and the news hears about it. Only shells of the
-- same kind feud (linkshell.rivalPair picks which).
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
                { linkshell = a, name = nameA, other = b, other_name = nameB, kind = shellA.kind })
        end
    end
end

-- An incident between two linkshells' members.
function linkshell.addRivalry(a, b, delta)
    if a == 0 or b == 0 or a == b or load().shells[a] == nil or reg.shells[b] == nil or reg.shells[a].kind ~= reg.shells[b].kind then
        return
    end

    setRivalry(a, b, rivalry(a, b).value + delta)
end

-- The two bots' shells an incident between them sets against each other:
-- their endgame shells if both have one (and they differ), else their social
-- ones. (0, 0 if none.)
function linkshell.rivalPair(charId, otherId)
    local sa, ea = linkshell.shellsOf(charId)
    local sb, eb = linkshell.shellsOf(otherId)
    if ea ~= 0 and eb ~= 0 and ea ~= eb then
        return ea, eb
    end

    if sa ~= 0 and sb ~= 0 and sa ~= sb then
        return sa, sb
    end

    return 0, 0
end

-- Are these two bots in linkshells (of the same kind) that are declared rivals?
function linkshell.rivals(charId, otherId)
    local sa, ea = linkshell.shellsOf(charId)
    local sb, eb = linkshell.shellsOf(otherId)
    return (ea ~= 0 and eb ~= 0 and ea ~= eb and rivalry(ea, eb).declared) or
        (sa ~= 0 and sb ~= 0 and sa ~= sb and rivalry(sa, sb).declared)
end

-- The shell's declared rivals: { [otherId] = value }.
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

-- Are these two bots in the same linkshell (either)?
function linkshell.mates(charId, otherId)
    local sa, ea = linkshell.shellsOf(charId)
    local sb, eb = linkshell.shellsOf(otherId)
    return (sa ~= 0 and sa == sb) or (ea ~= 0 and ea == eb)
end

-- { id, kind, name, leader, at, members = { charId, ... } } or nil.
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
    return { id = id, kind = shell.kind, name = linkshell.name(id), leader = shell.leader, at = shell.at, members = members }
end

-- linkshell.info, for an endgame linkshell only (worldbots_endgame.lua runs those).
function linkshell.endgameInfo(id)
    local shell = load().shells[id]
    if shell == nil or shell.kind ~= linkshell.ENDGAME then
        return nil
    end

    return linkshell.info(id)
end

-- Its rank in its social linkshell (kind = linkshell.ENDGAME: its endgame
-- one): 'leader', 'officer', 'member', 'recruit' - or 'applicant' (applied to
-- an endgame shell, waiting) - nil if none.
function linkshell.rank(charId, kind)
    kind = kind == linkshell.ENDGAME and linkshell.ENDGAME or linkshell.SOCIAL
    local shell = load().shells[reg.of[kind][charId] or 0]
    if shell == nil then
        if kind == linkshell.ENDGAME then
            for _, apps in pairs(linkshell._apps) do
                if apps[charId] then
                    return 'applicant'
                end
            end
        end
        return nil
    end

    if shell.leader == charId then
        return 'leader'
    elseif shell.officers[charId] then
        return 'officer'
    elseif shell.recruits and shell.recruits[charId] then
        return 'recruit'
    end
    return 'member'
end

-- How a bot gets on with the members of one of its linkshells who are
-- online (average mutual affinity) - nil if nobody else is on.
function linkshell.standingOf(charId, id)
    local shell = load().shells[id]
    if shell == nil then
        return nil
    end
    local total, count = 0, 0
    for otherId in pairs(shell.members) do
        if otherId ~= charId and GetPlayerByID(otherId) then
            total, count = total + xi.worldbots.relations.mutual(charId, otherId), count + 1
        end
    end
    return count > 0 and total / count or nil
end

-- Its members online: { charId, ... }.
function linkshell.onlineMembers(id)
    local shell = load().shells[id]
    local out = {}
    for charId in pairs(shell and shell.members or {}) do
        if GetPlayerByID(charId) then
            table.insert(out, charId)
        end
    end
    return out
end

-- Its pending applications: { charId = appliedAt } (endgame shells).
function linkshell.applications(id)
    return linkshell._apps[id] or {}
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

-- Which slot a bot wears a shell in: Linkshell 1 is its endgame shell's if
-- it has one; a bot in only one shell (either kind) wears that in Linkshell 1.
-- So a social shell moves to Linkshell 2 when its member joins an endgame
-- shell, and back when it leaves (EnsureBotLinkpearlIn moves a pearl worn in
-- the other slot).
function linkshell.slotFor(charId, kind)
    if kind == linkshell.ENDGAME then
        return 1
    end
    return linkshell.endgameOf(charId) ~= 0 and 2 or 1
end

-- Makes the real linkshell, once its leader is online to hold it.
local function makeReal(shell)
    if engineId(shell) ~= 0 or GetPlayerByID(shell.leader) == nil then
        return
    end

    local eng = 0
    if CreateBotLinkshellIn then
        eng = CreateBotLinkshellIn(shell.leader, linkshell.name(shell.id), colorOf(shell.id), linkshell.slotFor(shell.leader, shell.kind))
    elseif CreateBotLinkshell and shell.kind == linkshell.SOCIAL then
        eng = CreateBotLinkshell(shell.leader, linkshell.name(shell.id), colorOf(shell.id)) -- (an engine from before the split: slot 1)
    end

    if eng and eng > 0 then
        SetServerVariable('WB_LS_' .. shell.id .. '_ENG', eng)
    end
end

-- Its pearl on, in its kind's slot, for an online member (a no-op when it already is).
local function wearPearl(shell, charId)
    local eng = engineId(shell)
    if eng <= 0 or GetPlayerByID(charId) == nil then
        return
    end

    if EnsureBotLinkpearlIn then
        EnsureBotLinkpearlIn(charId, eng, linkshell.slotFor(charId, shell.kind))
    elseif EnsureBotLinkpearl and shell.kind == linkshell.SOCIAL then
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
        SetServerVariable(K[shell.kind].old .. charId, eng)
    end
end

local function setRecruit(shell, charId, on)
    shell.recruits = shell.recruits or {}
    shell.recruits[charId] = on or nil
    SetServerVariable(K[shell.kind].rec .. charId, on and 1 or 0)
end

-- Put in this shell by its sponsor (a player-founded shell): it stays.
local function locked(charId, shell)
    return shell ~= nil and GetCharVar(charId, K[shell.kind].lock) == shell.id
end

-- A player linkshell's founding account and settings (re-read every check).
local function refreshPlayer(shell)
    shell.player = GetServerVariable('WB_LS_' .. shell.id .. '_PL')
    local cfg = shell.player ~= 0 and GetServerVariable('WB_LS_' .. shell.id .. '_CFG') or 0
    shell.cfg =
    {
        apps       = cfg % 4,
        recruitOff = math.floor(cfg / 4) % 2 == 1,
        roles      = math.floor(cfg / 8) % 16,
        barShift   = STANDARDS_SHIFT[math.floor(cfg / 128) % 4] or 0,
    }
end

local function cfgOf(shell)
    if shell.cfg == nil then
        refreshPlayer(shell)
    end
    return shell.cfg
end

-- Is this role one the shell's sponsor wants? (no roles picked: any)
local function wantsRole(shell, role)
    local roles = cfgOf(shell).roles
    return roles == 0 or (ROLE_BITS[role] ~= nil and math.floor(roles / ROLE_BITS[role]) % 2 == 1)
end

local function appCount(shell)
    local n = 0
    for _ in pairs(linkshell._apps[shell.id] or {}) do
        n = n + 1
    end
    return n
end

linkshell.locked = function(charId, kind)
    kind = kind == linkshell.ENDGAME and linkshell.ENDGAME or linkshell.SOCIAL
    local shell = load().shells[reg.of[kind][charId] or 0]
    return locked(charId, shell)
end

-- An application settled (joined, turned down, lapsed): off the books.
local function clearApplication(charId)
    for _, apps in pairs(linkshell._apps) do
        apps[charId] = nil
    end
    if GetServerVariable('WB_LSAP_' .. charId) ~= 0 then
        SetServerVariable('WB_LSAP_' .. charId, 0)
    end
    if GetServerVariable('WB_LSAPC_' .. charId) ~= 0 then
        SetServerVariable('WB_LSAPC_' .. charId, 0)
    end
    for _, v in ipairs({ 'WB_LSAPN_', 'WB_LSAPJ_' }) do
        if GetServerVariable(v .. charId) ~= 0 then
            SetServerVariable(v .. charId, 0)
        end
    end
end

local function addMember(shell, charId, now, recruit)
    local k = K[shell.kind]
    shell.members[charId] = now
    reg.of[shell.kind][charId] = shell.id
    SetServerVariable(k.mem .. charId, shell.id)
    SetServerVariable(k.join .. charId, now)
    setRecruit(shell, charId, recruit)
    if shell.kind == linkshell.ENDGAME then
        clearApplication(charId)
    end
end

local function setOfficer(shell, charId, on)
    shell.officers[charId] = on or nil
    SetServerVariable(K[shell.kind].off .. charId, on and shell.id or 0)
    if on and shell.recruits and shell.recruits[charId] then
        setRecruit(shell, charId, false)
    end
end

local function removeMember(shell, charId)
    local k = K[shell.kind]
    dropPearl(shell, charId)
    if shell.officers[charId] then
        setOfficer(shell, charId, false)
    end

    if shell.recruits and shell.recruits[charId] then
        setRecruit(shell, charId, false)
    end

    shell.members[charId] = nil
    reg.of[shell.kind][charId] = nil
    SetServerVariable(k.mem .. charId, 0)
    SetServerVariable(k.join .. charId, 0)

    -- Its HNM mark, attendance and any call go with an endgame shell
    -- (worldbots_endgame.lua).
    if shell.kind == linkshell.ENDGAME and xi.worldbots.endgame and xi.worldbots.endgame.onLeft then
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
        logFor(charId, 'disbanded', string.format('The linkshell %s broke up', name), { linkshell = shell.id, name = name, kind = shell.kind })
        removeMember(shell, charId)
    end

    local eng = engineId(shell)
    if eng > 0 and BreakBotLinkshell then
        BreakBotLinkshell(eng)
    end

    SetServerVariable('WB_LS_' .. shell.id .. '_ENG', 0)
    SetServerVariable('WB_LS_' .. shell.id .. '_LEAD', 0)
    reg.shells[shell.id] = nil
    linkshell._apps[shell.id] = nil
end

-- Of these bots, the one with the most of a trait (online ones only; the
-- first one otherwise): the most sociable leads a social shell, the most
-- competitive an endgame one.
local function most(ids, trait)
    local best, bestScore = ids[1], -1
    for _, id in ipairs(ids) do
        local bot = GetPlayerByID(id)
        if bot then
            local score = xi.worldbots.relations.trait(bot, trait)
            if score > bestScore then
                best, bestScore = id, score
            end
        end
    end

    return best
end

local function leadTrait(kind)
    return kind == linkshell.ENDGAME and 'competitive' or 'sociable'
end

-- Founds a linkshell (social unless kind says otherwise). A social one is led
-- by the most sociable of the group; an endgame one by its founder (ids[1]).
function linkshell.found(ids, now, kind, leaderId)
    load()
    kind = kind == linkshell.ENDGAME and linkshell.ENDGAME or linkshell.SOCIAL
    local id = math.max(1, GetServerVariable('WB_LS_NEXT'))
    SetServerVariable('WB_LS_NEXT', id + 1)

    local shell = { id = id, kind = kind, leader = 0, at = now, members = {}, officers = {} }
    reg.shells[id] = shell
    SetServerVariable('WB_LS_' .. id .. '_AT', now)
    SetServerVariable('WB_LS_' .. id .. '_KIND', kind == linkshell.ENDGAME and 1 or 0)
    for _, charId in ipairs(ids) do
        addMember(shell, charId, now)
    end

    -- The leader; the other founders are its officers.
    setLeader(shell, leaderId or (kind == linkshell.ENDGAME and ids[1] or most(ids, 'sociable')))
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

    logFor(shell.leader, 'founded', string.format('%s founded %s %s with %s', nameOf(shell.leader), K[kind].label, name, table.concat(others, ', ')),
        { linkshell = id, name = name, size = #ids, kind = kind })
    for _, charId in ipairs(ids) do
        if charId ~= shell.leader then
            logFor(charId, 'joined', string.format('%s joined %s %s', nameOf(charId), K[kind].label, name), { linkshell = id, name = name, kind = kind })
        end
    end

    return id
end

function linkshell.join(id, charId, now, inviterId, fromName, fromId)
    local shell = load().shells[id]
    if shell == nil or reg.of[shell.kind][charId] then
        return false
    end

    addMember(shell, charId, now, true) -- (on probation)
    wearPearl(shell, charId)

    local name  = linkshell.name(id)
    local label = K[shell.kind].label
    if fromName then
        logFor(charId, 'poached', string.format('%s was lured away from %s to join %s by %s', nameOf(charId), fromName, name, nameOf(inviterId)),
            { linkshell = id, name = name, invited_by = inviterId, from = fromId, from_name = fromName, kind = shell.kind })
    elseif inviterId then
        logFor(charId, 'joined', string.format("%s joined %s %s at %s's invitation", nameOf(charId), label, name, nameOf(inviterId)),
            { linkshell = id, name = name, invited_by = inviterId, kind = shell.kind })
    else
        logFor(charId, 'joined', string.format('%s joined %s %s', nameOf(charId), label, name), { linkshell = id, name = name, kind = shell.kind })
    end

    return true
end

-- Leaves its social linkshell (kind = linkshell.ENDGAME: its endgame one).
function linkshell.leave(charId, reason, kind)
    kind = kind == linkshell.ENDGAME and linkshell.ENDGAME or linkshell.SOCIAL
    local shell = load().shells[reg.of[kind][charId] or 0]
    if shell == nil then
        return
    end

    local name = linkshell.name(shell.id)
    logFor(charId, 'left', string.format('%s left %s %s%s', nameOf(charId), K[kind].label, name, reason and (' (' .. reason .. ')') or ''),
        { linkshell = shell.id, name = name, reason = reason, kind = kind })
    if locked(charId, shell) then
        SetCharVar(charId, K[kind].lock, 0)
    end
    removeMember(shell, charId)

    local playerShell = GetServerVariable('WB_LS_' .. shell.id .. '_PL') ~= 0
    if memberCount(shell) < 2 or (playerShell and shell.leader == charId) then
        disband(shell)
    elseif shell.leader == charId then
        -- An officer takes over (the most sociable - for an endgame shell the
        -- most ambitious), else any member.
        local rest = {}
        for id in pairs(next(shell.officers) and shell.officers or shell.members) do
            table.insert(rest, id)
        end

        table.sort(rest)
        setLeader(shell, most(rest, leadTrait(kind)))
        logFor(shell.leader, 'leader', string.format('%s now leads %s %s', nameOf(shell.leader), K[kind].label, name), { linkshell = shell.id, name = name, kind = kind })
    end
end

-- The bot was deleted.
function linkshell.forget(charId)
    if linkshell.of(charId) ~= 0 then
        linkshell.leave(charId, 'gone')
    end

    if linkshell.endgameOf(charId) ~= 0 then
        linkshell.leave(charId, 'gone', linkshell.ENDGAME)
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

local function isTesterShell(id)
    return xi.worldbots.testers and xi.worldbots.testers.isShell(id)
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

local function considerLeaving(entry, kind)
    local shell = reg.shells[reg.of[kind][entry.charId] or 0]
    if shell == nil or isTesterShell(shell.id) or locked(entry.charId, shell) then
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
    local chance = LEAVE_CHANCE * fickle * (kind == linkshell.ENDGAME and EG_LEAVE_FACTOR or 1)
    if math.random() < chance then
        linkshell.leave(entry.charId, worst <= LEAVE_RIVAL and 'couldn\'t stand someone in it' or 'didn\'t fit in', kind)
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
        if shell.kind == linkshell.SOCIAL then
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

local function countKind(kind)
    local n = 0
    for _, shell in pairs(reg.shells) do
        if shell.kind == kind then
            n = n + 1
        end
    end

    return n
end

-- How many social linkshells the world wants: one per BOTS_PER_SHELL bots.
local function shellTarget()
    return math.max(MIN_SHELLS, math.floor(#(GetBotList() or {}) / BOTS_PER_SHELL))
end

local function considerFounding(entry, online, now)
    local sociable = xi.worldbots.relations.trait(entry.bot, 'sociable')
    if
        countKind(linkshell.SOCIAL) >= shellTarget() or
        entry.bot:getMainLvl() < FORM_LEVEL or
        sociable < FORM_SOCIABLE or
        math.random() >= FORM_CHANCE * sociable
    then
        return false
    end

    local friends, close = {}, 0
    for _, other in ipairs(online) do
        if other.charId ~= entry.charId and not reg.of.social[other.charId] then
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

    linkshell.found(group, now, linkshell.SOCIAL)
    return true
end

-- How big it may grow: no limit (kept as a function for its callers).
function linkshell.sizeCap(shell)
    return NO_CAP
end

-- The poaching half of an invitation: a star from another shell of the same
-- kind weighs it up. True if it came over.
local function poach(shell, inviter, best, bestFrom, now)
    local average = standing(best.charId, bestFrom)
    local loyal   = xi.worldbots.relations.trait(best.bot, 'loyal')
    local yes     = POACH_ACCEPT * xi.worldbots.relations.trait(best.bot, 'competitive') * (1 - 0.7 * loyal) +
        ((average or 0) < 0 and POACH_UNHAPPY or 0)
    if math.random() >= yes then
        return false
    end

    shell.poachedAt = now
    local fromName  = linkshell.name(bestFrom.id)
    linkshell.leave(best.charId, 'lured away to ' .. linkshell.name(shell.id), shell.kind)
    local joined = linkshell.join(shell.id, best.charId, now, inviter.charId, fromName, bestFrom.id)
    linkshell.addRivalry(shell.id, bestFrom.id, linkshell.RIVAL_POACH)
    return joined
end

-- Could another shell of this kind be poached from: a star, from a clearly
-- weaker one, settled in there, not its leader, not a tiny shell?
local function poachable(shell, from, charId, gift, likes, now)
    return gift >= POACH_TALENT and likes >= SCOUT_LIKE and
        from.leader ~= charId and memberCount(from) > POACH_MIN_SIZE and
        not isTesterShell(from.id) and not locked(charId, from) and
        now - (from.members[charId] or now) >= POACH_SETTLE_SEC and
        prestige(shell) >= prestige(from) + POACH_EDGE
end

-- The leader and officers online, weighted for who acts (the leader twice,
-- then by a trait): staff list, total weight, and everyone inside online.
local function staffOf(shell, trait)
    local inside, staff, total = {}, {}, 0
    for charId in pairs(shell.members) do
        local bot = GetPlayerByID(charId)
        if bot then
            local member = { charId = charId, bot = bot }
            table.insert(inside, member)
            if charId == shell.leader or shell.officers[charId] then
                member.w = math.max(0.05, xi.worldbots.relations.trait(bot, trait)) * (charId == shell.leader and 2 or 1)
                table.insert(staff, member)
                total = total + member.w
            end
        end
    end

    return staff, total, inside
end

local function pickWeighted(staff, total)
    local pick, chosen = math.random() * total, staff[#staff]
    for _, member in ipairs(staff) do
        pick = pick - member.w
        if pick <= 0 then
            chosen = member
            break
        end
    end

    return chosen
end

-- The worst feeling anyone online inside has about them.
local function worstInside(inside, charId)
    local worst = 100
    for _, member in ipairs(inside) do
        if member.charId ~= charId then
            worst = math.min(worst, xi.worldbots.relations.mutual(member.charId, charId))
        end
    end

    return worst
end

-- One online member of a social shell may invite someone: the leader and
-- sociable members most often. True if someone joined.
local function recruit(shell, online, now)
    if memberCount(shell) >= linkshell.sizeCap(shell) then
        return false
    end

    local staff, total, inside = staffOf(shell, 'sociable')
    if total <= 0 then
        return false
    end

    local inviter = pickWeighted(staff, total)
    if math.random() >= INVITE_CHANCE * xi.worldbots.relations.trait(inviter.bot, 'sociable') then
        return false
    end

    local ambition = xi.worldbots.relations.trait(inviter.bot, 'competitive')
    local canPoach = ambition >= POACH_AMBITION and now - (shell.poachedAt or 0) >= POACH_COOLDOWN_SEC
    local best, bestScore, bestFrom = nil, -math.huge, nil
    for _, other in ipairs(online) do
        local current = reg.of.social[other.charId]
        if current ~= shell.id then
            local likes = xi.worldbots.relations.mutual(inviter.charId, other.charId)
            local gift  = talent(other.charId)
            local from  = current and reg.shells[current]
            local wanted
            if from then -- in another linkshell: only a star, from a clearly weaker one
                wanted = canPoach and poachable(shell, from, other.charId, gift, likes, now)
            else
                wanted = likes >= INVITE_LIKE or (gift >= SCOUT_TALENT and likes >= SCOUT_LIKE)
            end

            if wanted then
                local score = likes + gift * TALENT_WEIGHT * (0.3 + 0.7 * ambition)
                if worstInside(inside, other.charId) > INVITE_RIVAL and score > bestScore then
                    best, bestScore, bestFrom = other, score, from
                end
            end
        end
    end

    if best == nil then
        return false
    end

    if bestFrom then
        return poach(shell, inviter, best, bestFrom, now)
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
    if (cfgOf(shell) and shell.player or 0) ~= 0 then
        return -- (a player linkshell: its sponsor picks the officers - playerOfficer)
    end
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
        if charId ~= shell.leader and not shell.officers[charId] and not (shell.recruits and shell.recruits[charId]) then
            local like = xi.worldbots.relations.affinity(leader, charId)
            if like > bestLike or (like == bestLike and best and charId < best) then
                best, bestLike = charId, like
            end
        end
    end

    if best then
        setOfficer(shell, best, true)
        logFor(best, 'officer', string.format('%s made %s an officer of %s %s', nameOf(shell.leader), nameOf(best), K[shell.kind].label, name),
            { linkshell = shell.id, name = name, by = shell.leader, kind = shell.kind })
    end
end

-- Puts out a member many others can't stand. True if someone was kicked.
-- Recruits looked at by the leader or an officer online: made members once
-- they've shown they belong, let go when it isn't working out.
local function reviewRecruits(shell, now)
    if shell.recruits == nil or next(shell.recruits) == nil then
        return
    end

    local staff = nil
    for charId in pairs(shell.members) do
        if (charId == shell.leader or shell.officers[charId]) and GetPlayerByID(charId) then
            staff = charId
            break
        end
    end
    if staff == nil then
        return
    end

    local name = linkshell.name(shell.id)
    for charId in pairs(shell.recruits) do
        local bot = GetPlayerByID(charId)
        local joined = shell.members[charId]
        if bot and joined and locked(charId, shell) then
            setRecruit(shell, charId, false) -- (put in by its sponsor: no probation)
        elseif bot and joined then
            local inFor = now - joined
            local average = standing(charId, shell)
            local active
            if shell.kind == linkshell.ENDGAME then
                active = GetServerVariable('WB_LSA_' .. charId) >= 1 -- (an event attended - worldbots_endgame.lua)
            else
                local parties = 0
                for otherId in pairs(shell.members) do
                    if otherId ~= charId then
                        parties = parties + bot:getCharVar('WB_RN_' .. otherId) -- (parties together - worldbots_relations.lua)
                    end
                end
                active = parties >= RECRUIT_PARTIES
            end

            if inFor >= RECRUIT_SEC and active and (average == nil or average >= RECRUIT_LIKED) then
                setRecruit(shell, charId, false)
                logFor(staff, 'promoted', string.format('%s made %s a full member of %s %s', nameOf(staff), nameOf(charId), K[shell.kind].label, name),
                    { linkshell = shell.id, name = name, kind = shell.kind, member = charId })
            elseif inFor >= RECRUIT_MAX_SEC or (inFor >= RECRUIT_SOUR_SEC and average ~= nil and average < RECRUIT_LIKED) then
                logFor(staff, 'let_go', string.format('%s let %s go from %s %s after their probation', nameOf(staff), nameOf(charId), K[shell.kind].label, name),
                    { linkshell = shell.id, name = name, kind = shell.kind, member = charId })
                linkshell.leave(charId, inFor >= RECRUIT_MAX_SEC and 'let go after probation' or 'let go: did not fit in', shell.kind)
                return -- (the shell may have changed under us)
            end
        end
    end
end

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
        if charId ~= shell.leader and not locked(charId, shell) then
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
    logFor(kicker, 'kicked', string.format('%s removed %s from %s %s (%d members could not stand them)',
        nameOf(kicker), nameOf(worst), K[shell.kind].label, name, worstCount), { linkshell = shell.id, name = name, kicked = worst, kind = shell.kind })
    linkshell.leave(worst, 'removed by ' .. nameOf(kicker), shell.kind)
    return true
end

-----------------------------------
-- Endgame linkshells: eligibility, roles, founding, applications, recruiting
-----------------------------------

-- Its best main job level (worldbots_endgame.lua: its mains, remembered while
-- offline), cached for a check.
local levelCache = {}
local function mainLevel(entry, now)
    local hit = levelCache[entry.charId]
    if hit and now - hit.at < MANAGE_SEC then
        return hit.level
    end

    -- Whatever it's playing now (it may be levelling a subjob at 30): its best
    -- main, as remembered (WB_MLV_), and read fresh if that's anywhere near.
    local level = math.max(entry.bot:getMainLvl(), GetServerVariable('WB_MLV_' .. entry.charId))
    if level >= 50 and xi.worldbots.endgame and xi.worldbots.endgame.mainLevel then
        level = math.max(level, xi.worldbots.endgame.mainLevel(entry.charId) or 0)
    end

    levelCache[entry.charId] = { at = now, level = level }
    return level
end

local function eligible(entry, now)
    return mainLevel(entry, now) >= EG_LEVEL
end

function linkshell.eligible(charId)
    local bot = GetPlayerByID(charId)
    return bot ~= nil and eligible({ charId = charId, bot = bot }, os.time())
end

-- Its role (tank / healer / support / damage) by its career job, cached.
local roleCache = {}
local function roleOf(charId)
    local hit = roleCache[charId]
    if hit and os.time() - hit.at < 1800 then
        return hit.role
    end

    local J = xi.worldbots.jobs
    local role = nil
    -- Its mains at EG_LEVEL+ - the jobs the shell can field it on (a role-fill
    -- job joins them once taken to 70: worldbots_jobs.lua addMain) - the most
    -- wanted role among them. Not any job it happens to have levelled: one it
    -- is only levelling, or plays for a sponsor, isn't brought to endgame.
    if J and GetBotJobInfo then
        local info = GetBotJobInfo(charId)
        if info and info.levels then
            local prio = { healer = 3, tank = 2, support = 1 }
            local bestPrio = 0
            local packed = GetServerVariable('WB_MAINS_' .. charId)
            while packed > 0 do
                local jid = packed % 32
                packed = math.floor(packed / 32)
                local lv = info.levels[jid] or 0
                if jid > 0 and lv >= EG_LEVEL then
                    local r = J.roleOf(jid)
                    if (prio[r] or 0) > bestPrio then
                        bestPrio = prio[r]
                        role = r
                    elseif role == nil then
                        role = r -- (damage, unless a wanted role turns up)
                    end
                end
            end
        end
    end

    if role == nil then
        local career = GetBotCareerJob and GetBotCareerJob(charId) or 0
        if career == 0 then
            local bot = GetPlayerByID(charId)
            career = bot and bot:getMainJob() or 0
        end
        role = (J and career ~= 0) and J.roleOf(career) or 'damage'
    end

    roleCache[charId] = { at = os.time(), role = role }
    return role
end

-- How short of this role the shell is: the role's share of a team its size
-- (at least EG_TEAM) less the members it has in it. > 0 = wanted.
local function roleNeed(shell, role)
    local have = 0
    for charId in pairs(shell.members) do
        if roleOf(charId) == role then
            have = have + 1
        end
    end

    local size = math.max(EG_TEAM, memberCount(shell) + 1)
    return (EG_ROLE_SHARE[role] or 0.25) * size - have
end

-- What an endgame shell is short of, for the website's "Seeking" line
-- (linkshells.py): WB_LS_<id>_NEED = per role (tank, healer, support,
-- damage) its roleNeed rounded and clamped to -9..9, plus 10, in base 20.
local NEED_ROLES = { 'tank', 'healer', 'support', 'damage' }
local function publishNeeds(shell)
    local packed, mult = 0, 1
    for _, role in ipairs(NEED_ROLES) do
        local n = math.max(-9, math.min(9, math.floor(roleNeed(shell, role) + 0.5)))
        packed = packed + (n + 10) * mult
        mult = mult * 20
    end
    if GetServerVariable('WB_LS_' .. shell.id .. '_NEED') ~= packed then
        SetServerVariable('WB_LS_' .. shell.id .. '_NEED', packed)
    end
end

-- Most-needed non-DD role across open endgame shells (prefers shells in charId's raid timezone).
function linkshell.shortRoleFor(charId)
    local tz = xi.worldbots.tz
    local myRegion = tz and tz.of and tz.region and tz.region(tz.of(charId)) or nil
    local totals = { healer = 0, tank = 0, support = 0 }
    for id, shell in pairs(reg.shells) do
        if shell.kind == linkshell.ENDGAME and not isTesterShell(id) and memberCount(shell) < EG_SIZE_CAP then
            local w = 1
            if myRegion and tz and tz.ofLinkshell and tz.region(tz.ofLinkshell(id)) == myRegion then
                w = 2
            end
            for r in pairs(totals) do
                local need = roleNeed(shell, r)
                if need > 0 then
                    local roleBoost = (r == 'healer') and 1.5 or 1.0 -- shore up Lv 75 Mage Healer ratio
                    totals[r] = totals[r] + need * w * roleBoost
                end
            end
        end
    end
    local best, bestVal = nil, 0
    for r, v in pairs(totals) do
        if v > bestVal then
            best, bestVal = r, v
        end
    end
    return best
end

-- How many eligible bots there are (any online state: their remembered main
-- level, WB_MLV_ - worldbots_endgame.lua), refreshed every 10 minutes.
local eligibleCount = { at = 0, n = 0 }
local function eligibleTotal(now)
    if now - eligibleCount.at < 600 then
        return eligibleCount.n
    end

    local n = 0
    local testers = xi.worldbots.testers
    for _, b in ipairs(GetBotList() or {}) do
        if not (testers and testers.is(b.charId)) and GetServerVariable('WB_MLV_' .. b.charId) >= EG_LEVEL then
            n = n + 1
        end
    end

    eligibleCount = { at = now, n = n }
    return n
end

local function endgameTarget(now)
    local n = eligibleTotal(now)
    if n < EG_MIN_ELIGIBLE then
        return 0
    end

    return math.min(EG_MAX_SHELLS, math.max(1, math.floor(n / EG_BOTS_PER_SHELL)))
end

-- Endgame shells of the bots' own (not the testers').
local function endgameShellCount()
    local n = 0
    for id, shell in pairs(reg.shells) do
        if shell.kind == linkshell.ENDGAME and not isTesterShell(id) then
            n = n + 1
        end
    end

    return n
end

local function egFounding(entry, free, now)
    local ambition = xi.worldbots.relations.trait(entry.bot, 'competitive')
    if
        ambition < EG_FORM_AMBITION or
        endgameShellCount() >= endgameTarget(now) or
        math.random() >= EG_FORM_CHANCE * ambition
    then
        return false
    end

    -- The others: eligible, free, nobody it (or one already chosen) feels
    -- badly about - the roles it hasn't got yet first, then those it likes.
    local candidates = {}
    for _, other in ipairs(free) do
        if other.charId ~= entry.charId then
            local m = xi.worldbots.relations.mutual(entry.charId, other.charId)
            if m > EG_FORM_DISLIKE then
                table.insert(candidates, { entry = other, m = m, role = roleOf(other.charId) })
            end
        end
    end

    local group, roles = { entry.charId }, { [roleOf(entry.charId)] = 1 }
    while #group < EG_FORM_MAX do
        local best, bestScore = nil, -math.huge
        for i, c in ipairs(candidates) do
            if not c.taken then
                local fits = true
                for j = 2, #group do
                    if xi.worldbots.relations.mutual(group[j], c.entry.charId) <= EG_FORM_DISLIKE then
                        fits = false
                        break
                    end
                end

                if fits then
                    local score = c.m + talent(c.entry.charId) * TALENT_WEIGHT - (roles[c.role] or 0) * 40
                    if score > bestScore then
                        best, bestScore = i, score
                    end
                end
            end
        end

        if best == nil then
            break
        end

        local c = candidates[best]
        c.taken = true
        table.insert(group, c.entry.charId)
        roles[c.role] = (roles[c.role] or 0) + 1
    end

    if #group < EG_FORM_MIN then
        return false
    end

    linkshell.found(group, now, linkshell.ENDGAME)
    return true
end

-- Appraises an application to an endgame shell (an online bot): each part
-- 0..100 - coverage (jobs at 75, roles it's short of), history (HNM
-- victories in any shell), power (gear for its level, and standing), and
-- personality (temperament, and what it expects in loot), gel (how it gets
-- on with them - the leader and officers weigh most) - the weighted total,
-- the bar it has to clear, and the weakest part's reason.
local REASONS =
{
    coverage    = 'not enough jobs at 75',
    history     = 'no record of HNM victories',
    power       = 'their gear is not up to it',
    personality = 'their temperament does not fit',
    gel         = 'they do not gel with the leadership',
}
function linkshell.appraise(shell, charId, courtedBy)
    local bot = GetPlayerByID(charId)
    local R   = xi.worldbots.relations
    local J   = xi.worldbots.jobs
    local a   = {}

    -- Coverage: jobs at 75 (EG_LEVEL+ counts a little), a role it's short of.
    local info = GetBotJobInfo and GetBotJobInfo(charId)
    local at75, near, fills = 0, 0, false
    for jid, lv in pairs(info and info.levels or {}) do
        if jid > 0 and lv >= 75 then
            at75 = at75 + 1
            if J and roleNeed(shell, J.roleOf(jid)) > 0 and J.roleOf(jid) ~= 'damage' then
                fills = true
            end
        elseif jid > 0 and lv >= EG_LEVEL then
            near = near + 1
        end
    end
    local cov = ({ [0] = 15, 45, 70, 85 })[at75] or 100
    a.coverage = math.min(100, cov + math.min(10, near * 5) + (fills and 15 or 0))
    a.at75 = at75

    -- History: HNM victories, in any linkshell (WB_EGW_, counted since
    -- 2026-12-03 - worldbots_endgame.lua), and before that what it has to
    -- show: HNM items won in a loot council, LS events attended.
    local wins = GetServerVariable('WB_EGW_' .. charId)
    local record = wins + 2 * (bot and bot:getCharVar('[WB]HnmLoot') or 0) + 0.3 * GetServerVariable('WB_LSA_' .. charId)
    a.history = math.floor(30 + 70 * math.min(1, record / EG_WINS_FULL))
    a.wins = wins

    -- Power: how up to date its gear is for its level, and its standing.
    local ready = GetBotGearReadiness and (GetBotGearReadiness(charId).score or 0) or 0.5
    a.power = math.floor(100 * math.max(0, math.min(1, 0.75 * ready + 0.25 * talent(charId))))

    -- Personality: driven and loyal, not reckless; one who expects HNM gear
    -- quickly (greedy, chasing it on its wishlist) is harder to keep happy
    -- under a loot council. And a temperament like the leader's.
    local trait = function(b, k) return R.trait(b, k) end
    local W = xi.worldbots.wishes
    local chasing = W and W.wantsHnm and W.wantsHnm(bot) and 1 or 0.5
    local expects = trait(bot, 'greedy') * chasing
    local leader = GetPlayerByID(shell.leader)
    local alike = leader and (1 - math.abs(trait(bot, 'competitive') - trait(leader, 'competitive'))) or 0.5
    local p = 0.3 * trait(bot, 'competitive') + 0.25 * trait(bot, 'loyal') + 0.15 * (1 - trait(bot, 'reckless')) +
        0.3 * alike - 0.35 * expects
    a.personality = math.floor(100 * math.max(0, math.min(1, p + 0.2)))
    a.expects = expects >= 0.5

    -- Gel: how they get on - both sides when the member is online, its own
    -- feelings otherwise; the leader and officers weigh most.
    local sum, weight = 0, 0
    for otherId in pairs(shell.members) do
        if otherId ~= charId then
            local w = otherId == shell.leader and EG_GEL_WEIGHT.leader or (shell.officers[otherId] and EG_GEL_WEIGHT.officer or EG_GEL_WEIGHT.member)
            local feel = GetPlayerByID(otherId) and R.mutual(charId, otherId) or R.affinity(bot, otherId)
            sum, weight = sum + w * feel, weight + w
        end
    end
    local gel = weight > 0 and sum / weight or 0 -- (-100..100)
    a.gel = math.floor(math.max(0, math.min(100, 50 + gel / 2 + (courtedBy and courtedBy > 0 and EG_COURTED_GEL or 0))))

    local total = 0
    for k, w in pairs(EG_WEIGHTS) do
        total = total + w * a[k]
    end
    a.total = math.floor(total + 0.5)

    local need = roleNeed(shell, roleOf(charId))
    a.need = need > 0 and 1 or (need <= -2 and -1 or 0) -- (short of the role / about right / plenty)
    a.role = roleOf(charId)

    -- The job it applies to play: its main at EG_LEVEL+ in that role (the
    -- highest), else its highest main - what the shell would field it on.
    local bestJob, bestLv, anyJob, anyLv = 0, 0, 0, 0
    local packed = GetServerVariable('WB_MAINS_' .. charId)
    while packed > 0 do
        local jid = packed % 32
        packed = math.floor(packed / 32)
        local lv = info and info.levels and info.levels[jid] or 0
        if jid > 0 and lv >= EG_LEVEL then
            if J and J.roleOf(jid) == a.role and lv > bestLv then
                bestJob, bestLv = jid, lv
            end
            if lv > anyLv then
                anyJob, anyLv = jid, lv
            end
        end
    end
    a.job, a.jobLevel = bestJob > 0 and bestJob or anyJob, bestJob > 0 and bestLv or anyLv
    a.bar = math.floor(EG_BAR_BASE + EG_BAR_PRESTIGE * prestige(shell) - EG_BAR_NEED * a.need + cfgOf(shell).barShift)
    a.bar = math.max(0, math.min(100, a.bar))

    -- (the part that cost it most, by its weight)
    local weakest, low = 'gel', -math.huge
    for k, w in pairs(EG_WEIGHTS) do
        if w * (100 - a[k]) > low then
            weakest, low = k, w * (100 - a[k])
        end
    end
    a.weakest = weakest
    a.reason = weakest == 'personality' and a.expects and 'they expect too much of the loot' or REASONS[weakest]
    return a
end

-- Keeps an appraisal for the website (linkshells.py _applicants).
local function storeAppraisal(charId, a)
    SetServerVariable('WB_LSAPS_' .. charId, a.coverage + 101 * a.history + 101 * 101 * a.power + 101 * 101 * 101 * a.personality)
    SetServerVariable('WB_LSAPG_' .. charId, a.gel + 101 * a.total + 101 * 101 * a.bar)
    SetServerVariable('WB_LSAPN_' .. charId, a.need + 2) -- (1 plenty, 2 about right, 3 short of its role)
    SetServerVariable('WB_LSAPJ_' .. charId, a.job + 32 * a.jobLevel) -- the job it applies to play: id + 32 * level
end

-- Into a log entry's data (flat: the log keeps no nested tables).
local function appraisalData(data, a)
    data.s_cov, data.s_his, data.s_pow, data.s_per, data.s_gel = a.coverage, a.history, a.power, a.personality, a.gel
    data.s_total, data.s_bar, data.s_need = a.total, a.bar, a.need
    data.role = data.role or a.role
    data.s_job, data.s_jlv = a.job, a.jobLevel
    return data
end

-- Puts in an application (courtedBy: the leader or officer who asked it to).
local function applyTo(shell, charId, now, courtedBy)
    linkshell._apps[shell.id] = linkshell._apps[shell.id] or {}
    linkshell._apps[shell.id][charId] = now
    SetServerVariable('WB_LSAP_' .. charId, shell.id)
    SetServerVariable('WB_LSAPT_' .. charId, now)
    SetServerVariable('WB_LSAPC_' .. charId, courtedBy or 0)
    storeAppraisal(charId, linkshell.appraise(shell, charId, courtedBy))
    local name = linkshell.name(shell.id)
    local text = courtedBy and courtedBy > 0
        and string.format('%s applied to join %s %s at %s\'s urging', nameOf(charId), K.endgame.label, name, nameOf(courtedBy))
        or string.format('%s applied to join %s %s', nameOf(charId), K.endgame.label, name)
    logFor(charId, 'applied', text, { linkshell = shell.id, name = name, kind = linkshell.ENDGAME, role = roleOf(charId), courted_by = courtedBy })
end

-- Does the shell raid in its hours? (worldbots_tz.lua: the same region -
-- EU, NA, JP; a bot elsewhere, a shell within 4 hours of it.) Bots only
-- apply to, and are only courted by, shells in their hours (asked for
-- 2026-12-03: applications all round the world, turned down for never
-- being on when the shell raids).
local function sameHours(charId, shellId)
    local tz = xi.worldbots.tz
    if not (tz and tz.of and tz.region and tz.ofLinkshell) then
        return true
    end
    local mine, theirs = tz.of(charId), tz.ofLinkshell(shellId)
    if tz.region(mine) ~= 'other' then
        return tz.region(mine) == tz.region(theirs)
    end
    local gap = math.abs(mine - theirs) % 24
    return math.min(gap, 24 - gap) <= 4
end
linkshell.sameHours = sameHours

-- How an eligible bot rates an endgame shell it could apply to (nil = it won't).
local function rateShell(entry, shell, now)
    if
        isTesterShell(shell.id) or
        not sameHours(entry.charId, shell.id) or
        memberCount(shell) >= EG_SIZE_CAP or
        cfgOf(shell).apps == 2 or
        (cfgOf(shell).apps == 1 and appCount(shell) >= APP_MANUAL_MAX) or
        not wantsRole(shell, roleOf(entry.charId)) or
        (linkshell._apps[shell.id] and linkshell._apps[shell.id][entry.charId]) or
        (linkshell._rejected[entry.charId .. '_' .. shell.id] or 0) > now
    then
        return nil
    end

    local friends, worst = 0, 100
    for otherId in pairs(shell.members) do
        if GetPlayerByID(otherId) then
            local m = xi.worldbots.relations.mutual(entry.charId, otherId)
            worst = math.min(worst, m)
            if m >= JOIN_FRIEND then
                friends = friends + 1
            end
        end
    end

    if worst <= LEAVE_RIVAL then
        return nil -- someone in it it can't stand
    end

    local ambition = xi.worldbots.relations.trait(entry.bot, 'competitive')
    local need     = roleNeed(shell, roleOf(entry.charId))
    -- (its hours: a shell that raids in its evening, not its small hours -
    -- worldbots_tz.lua; so shells settle into NA, JP and EU crowds)
    return prestige(shell) * (40 + 60 * ambition) + friends * 15 + math.max(-2, math.min(3, need)) * 8
end

local function egApply(entry, now)
    local ambition = xi.worldbots.relations.trait(entry.bot, 'competitive')
    -- (after HNM gear - its wishlist, worldbots_wishes.lua: twice as keen to find a shell)
    local W = xi.worldbots.wishes
    local chase = (W and W.wantsHnm and W.wantsHnm(entry.bot)) and 2 or 1
    if math.random() >= EG_APPLY_CHANCE * (0.4 + 0.6 * ambition) * chase then
        return false
    end

    for _, apps in pairs(linkshell._apps) do
        if apps[entry.charId] then
            return false -- one application at a time
        end
    end

    local best, bestScore = nil, -math.huge
    for _, shell in pairs(reg.shells) do
        if shell.kind == linkshell.ENDGAME then
            local score = rateShell(entry, shell, now)
            if score and score > bestScore then
                best, bestScore = shell, score
            end
        end
    end

    if best == nil then
        return false
    end

    applyTo(best, entry.charId, now)
    return true
end

local function turnDown(shell, charId, reviewerId, why, now, a)
    clearApplication(charId)
    linkshell._rejected[charId .. '_' .. shell.id] = now + EG_REJECT_SEC
    local name = linkshell.name(shell.id)
    local data = { linkshell = shell.id, name = name, kind = linkshell.ENDGAME, by = reviewerId, reason = why }
    if a then
        appraisalData(data, a)
    end
    logFor(charId, 'rejected', string.format("%s's application to %s was turned down (%s)", nameOf(charId), name, why), data)
    -- Rejected for role saturation: encourage unassigned Lv 75s to level a needed
    -- healer / tank / support job so endgame shells can recruit them.
    if why and why:find('enough') and linkshell.endgameOf(charId) == 0 then
        local bot = GetPlayerByID(charId)
        if bot and bot:getMainLvl() >= 75 and xi.worldbots.jobs and xi.worldbots.jobs.setRoleFill then
            local shortRole = linkshell.shortRoleFor(charId)
            if shortRole then
                xi.worldbots.jobs.setRoleFill(bot, charId, shortRole)
                roleCache[charId] = nil
            end
        end
    end
end

-- An accepted applicant joins (one courted away from another shell moves over).
local function admit(shell, charId, courtedBy, now)
    local name = linkshell.name(shell.id)
    local from = reg.of.endgame[charId] and reg.shells[reg.of.endgame[charId]]
    clearApplication(charId)
    if from then
        local fromName = linkshell.name(from.id)
        linkshell.leave(charId, 'moved on to ' .. name, linkshell.ENDGAME)
        linkshell.join(shell.id, charId, now, courtedBy, fromName, from.id)
        linkshell.addRivalry(shell.id, from.id, linkshell.RIVAL_POACH)
    else
        linkshell.join(shell.id, charId, now)
    end
end

-- The leader or an officer online looks at the applications, oldest first.
local function egReview(shell, now)
    local apps = linkshell._apps[shell.id]
    if apps == nil or next(apps) == nil then
        return
    end

    local staff, total, inside = staffOf(shell, 'competitive')
    local order = {}
    for charId, at in pairs(apps) do
        table.insert(order, { charId = charId, at = at })
    end

    table.sort(order, function(a, b)
        return a.at < b.at
    end)

    -- (the sponsor deciding: applications wait for it, a day at most)
    local manual = cfgOf(shell).apps == 1
    local expire = manual and APP_MANUAL_EXPIRE_SEC or EG_APP_EXPIRE_SEC
    local reviewed = 0
    for _, app in ipairs(order) do
        local charId = app.charId
        local applicant = GetPlayerByID(charId)
        local courtedBy = GetServerVariable('WB_LSAPC_' .. charId)
        if reg.of.endgame[charId] == shell.id or (reg.of.endgame[charId] and courtedBy == 0) then
            clearApplication(charId) -- (got in somewhere meanwhile)
        elseif now - app.at >= expire then
            turnDown(shell, charId, 0, manual and 'the sponsor never answered' or 'nobody got back to them', now)
        elseif manual or applicant == nil then
            -- (waiting: for the sponsor, or for the applicant to be about)
        elseif total > 0 and reviewed < EG_REVIEWS then
            reviewed = reviewed + 1
            local reviewer = pickWeighted(staff, total)
            local role     = roleOf(charId)
            local why      = nil
            local a        = nil
            if memberCount(shell) >= EG_SIZE_CAP then
                why = 'the linkshell is full'
            elseif not wantsRole(shell, role) then
                why = 'not a role the linkshell is after'
            elseif xi.worldbots.relations.mutual(reviewer.charId, charId) <= EG_DISTRUST then
                why = nameOf(reviewer.charId) .. ' does not trust them'
            elseif worstInside(inside, charId) <= KICK_DISLIKE then
                why = 'someone inside cannot stand them'
            elseif xi.worldbots.tz and xi.worldbots.tz.of and talent(charId) < EG_STAR and
                xi.worldbots.tz.region(xi.worldbots.tz.of(charId)) ~= xi.worldbots.tz.region(xi.worldbots.tz.ofLinkshell(shell.id)) and
                math.random() < 0.4
            then
                why = 'they are never on when the linkshell raids'
            else
                a = linkshell.appraise(shell, charId, courtedBy)
                storeAppraisal(charId, a)
                if a.total < a.bar then
                    -- (plenty of its role, and that's what tipped it: said so, so it
                    -- may level one they need - turnDown)
                    why = a.reason
                    if a.need < 0 and a.total >= a.bar - EG_BAR_NEED then
                        why = string.format('they have enough %s', role == 'damage' and 'damage dealers' or role == 'support' and 'support' or (role .. 's'))
                    end
                    why = string.format('%s - %d of %d', why, a.total, a.bar)
                end
            end

            if why then
                turnDown(shell, charId, reviewer.charId, why, now, a)
            else
                local name = linkshell.name(shell.id)
                logFor(reviewer.charId, 'accepted', string.format('%s accepted %s into %s %s (%d of %d)', nameOf(reviewer.charId), nameOf(charId),
                    K.endgame.label, name, a.total, a.bar),
                    appraisalData({ linkshell = shell.id, name = name, kind = linkshell.ENDGAME, accepted = charId, role = role }, a))
                admit(shell, charId, courtedBy, now)
            end
        end
    end
end

-- Officers and the leader invite an eligible bot the shell needs, or court a
-- star (poaching it from a weaker endgame shell).
local function egRecruit(shell, online, now)
    local cfg = cfgOf(shell)
    if memberCount(shell) >= EG_SIZE_CAP or cfg.recruitOff or (cfg.apps == 1 and appCount(shell) >= APP_MANUAL_MAX) then
        return false -- (its sponsor has recruiting off, or a full in-tray)
    end

    local staff, total, inside = staffOf(shell, 'competitive')
    if total <= 0 then
        return false
    end

    local inviter  = pickWeighted(staff, total)
    local ambition = xi.worldbots.relations.trait(inviter.bot, 'competitive')
    if math.random() >= EG_INVITE_CHANCE * math.max(0.5, ambition) then
        return false
    end

    local canPoach = ambition >= POACH_AMBITION and now - (shell.poachedAt or 0) >= POACH_COOLDOWN_SEC
    local best, bestScore, bestFrom = nil, -math.huge, nil
    for _, other in ipairs(online) do
        local current = reg.of.endgame[other.charId]
        if current ~= shell.id and eligible(other, now) and sameHours(other.charId, shell.id) and wantsRole(shell, roleOf(other.charId)) then
            local likes = xi.worldbots.relations.mutual(inviter.charId, other.charId)
            local gift  = talent(other.charId)
            local from  = current and reg.shells[current]
            local need  = roleNeed(shell, roleOf(other.charId))
            local wanted
            if from then
                wanted = canPoach and poachable(shell, from, other.charId, gift, likes, now)
            else
                wanted = likes > EG_DISTRUST and (need > 0 or gift >= EG_STAR)
            end

            if wanted and worstInside(inside, other.charId) > INVITE_RIVAL then
                local score = math.max(-2, math.min(3, need)) * 15 + gift * TALENT_WEIGHT * (0.3 + 0.7 * ambition) + likes * 0.3
                if score > bestScore then
                    best, bestScore, bestFrom = other, score, from
                end
            end
        end
    end

    if best == nil then
        return false
    end

    -- Courted: it applies (nobody joins an endgame shell without) - one
    -- application at a time. A star in another shell only if it's tempted
    -- (as a poach: ambitious, not too loyal, or unhappy where it is).
    for _, apps in pairs(linkshell._apps) do
        if apps[best.charId] then
            return false
        end
    end
    if bestFrom then
        local average = standing(best.charId, bestFrom)
        local loyal   = xi.worldbots.relations.trait(best.bot, 'loyal')
        local yes     = POACH_ACCEPT * xi.worldbots.relations.trait(best.bot, 'competitive') * (1 - 0.7 * loyal) +
            ((average or 0) < 0 and POACH_UNHAPPY or 0)
        if math.random() >= yes then
            return false
        end
        shell.poachedAt = now
    elseif math.random() >= 0.4 + 0.6 * xi.worldbots.relations.trait(best.bot, 'competitive') then
        return false -- (ambitious bots jump at it; the easygoing sometimes pass)
    end

    applyTo(shell, best.charId, now, inviter.charId)
    return true
end

-- The endgame half of a check: eligible bots found shells and apply; shells
-- review applications and recruit.
local function manageEndgame(online, now)
    if not linkshell.splitReady() then
        return -- (no slot of their own for the pearl yet: see the header)
    end

    local free = {}
    for _, entry in ipairs(online) do
        if reg.of.endgame[entry.charId] then
            considerLeaving(entry, linkshell.ENDGAME)
        elseif eligible(entry, now) then
            table.insert(free, entry)
        end
    end

    local founded = false
    for _, entry in ipairs(free) do
        if not reg.of.endgame[entry.charId] then
            if not founded then
                founded = egFounding(entry, free, now)
            end
            if not reg.of.endgame[entry.charId] then
                egApply(entry, now)
            end
        end
    end
end

-- Throttled; called from every bot's relations tick.
function linkshell.manage(now)
    if now < nextManageAt or xi.worldbots.relations == nil then
        return
    end

    nextManageAt = now + MANAGE_SEC
    load()
    fadeRivalries(now)
    for _, shell in pairs(reg.shells) do
        refreshPlayer(shell) -- (player linkshells: their sponsors' settings)
    end

    local online = onlineBots()
    -- A fair turn order: shuffled, so the same bots don't always act first.
    for i = #online, 2, -1 do
        local j = math.random(1, i)
        online[i], online[j] = online[j], online[i]
    end

    local founded = false -- one new social linkshell per check at most
    for _, entry in ipairs(online) do
        if reg.of.social[entry.charId] then
            considerLeaving(entry, linkshell.SOCIAL)
        elseif not considerJoining(entry, now) and not founded then
            founded = considerFounding(entry, online, now)
        end
    end

    manageEndgame(online, now)

    -- Officers and the leader: put out a member nobody can stand, keep enough
    -- officers, take applications (endgame) and invite.
    local ids = {}
    for id in pairs(reg.shells) do
        table.insert(ids, id)
    end

    table.sort(ids)
    for _, id in ipairs(ids) do
        local shell = reg.shells[id]
        if shell and not isTesterShell(id) then -- (the testers' linkshell: nobody kicked, promoted or invited)
            kick(shell)
            shell = reg.shells[id] -- (a kick can break a small one up)
            if shell then
                reviewRecruits(shell, now)
                shell = reg.shells[id]
            end
            if shell then
                promote(shell)
                if shell.kind == linkshell.ENDGAME then
                    if linkshell.splitReady() then
                        egReview(shell, now)
                        egRecruit(shell, online, now)
                    end
                    publishNeeds(shell)
                else
                    recruit(shell, online, now)
                end
            end
        end
    end

    -- In game: every linkshell made real once its leader is about, and every
    -- online member wearing its pearls (one who was offline when it joined or
    -- the linkshell was made, or whose inventory was full). Pearls of
    -- linkshells left while offline come off.
    for _, shell in pairs(reg.shells) do
        makeReal(shell)
    end

    -- Its linkshells' banks, when it's in a city (worldbots_lsbank.lua).
    if xi.worldbots.lsbank then
        for _, entry in ipairs(online) do
            if reg.of.social[entry.charId] or reg.of.endgame[entry.charId] then
                pcall(xi.worldbots.lsbank.visit, entry.bot, entry.charId, now)
            end
        end
    end

    for _, entry in ipairs(online) do
        for kind, k in pairs(K) do
            local shell = reg.shells[reg.of[kind][entry.charId] or 0]
            if shell then
                wearPearl(shell, entry.charId)
            end

            local old = GetServerVariable(k.old .. entry.charId)
            if old > 0 and RemoveBotLinkshellItems then
                if shell == nil or engineId(shell) ~= old then
                    RemoveBotLinkshellItems(entry.charId, old)
                end

                SetServerVariable(k.old .. entry.charId, 0)
            end
        end
    end
end

-- Seeking a party is more appealing with linkshell mates around: +0.25 when
-- another member of either of its shells is online.
function linkshell.seekBonus(charId)
    load()
    for kind in pairs(K) do
        local shell = reg.shells[reg.of[kind][charId] or 0]
        if shell then
            for otherId in pairs(shell.members) do
                if otherId ~= charId and GetPlayerByID(otherId) then
                    return 0.25
                end
            end
        end
    end

    return 0
end


-----------------------------------
-- Player-founded linkshells (the website's shop - see the header)
-----------------------------------

local function nameTaken(text)
    local lower = text:lower()
    for id in pairs(load().shells) do
        if linkshell.name(id):lower() == lower then
            return true
        end
    end
    return false
end

-- Ready for an endgame shell, online or not (its best main, remembered as WB_MLV_).
local function endgameReady(charId)
    if GetPlayerByID(charId) then
        return linkshell.eligible(charId)
    end
    return GetServerVariable('WB_MLV_' .. charId) >= EG_LEVEL
end

-- Out of any shell of this kind it is in (for its sponsor's choice).
local function freeFor(charId, kind, why)
    if reg.of[kind][charId] then
        linkshell.leave(charId, why, kind)
    end
end

-- Returns the new shell's id, or nil and why not.
function linkshell.playerFound(kind, accid, leaderId, otherId, text, now)
    load()
    kind = kind == linkshell.ENDGAME and linkshell.ENDGAME or linkshell.SOCIAL
    local packed = linkshell.packName(text)
    if packed == nil then
        return nil, 'the name must be 1-20 letters'
    elseif nameTaken(text) then
        return nil, 'that name is taken'
    elseif leaderId == otherId then
        return nil, 'it needs two different bots'
    end
    for _, charId in ipairs({ leaderId, otherId }) do
        if not IsBotCharacter(charId) then
            return nil, charId .. ' is not a world bot'
        elseif isTesterShell(reg.of.endgame[charId] or 0) or isTesterShell(reg.of.social[charId] or 0) then
            return nil, nameOf(charId) .. ' is a tester'
        elseif kind == linkshell.ENDGAME and not endgameReady(charId) then
            return nil, nameOf(charId) .. ' is not ready for endgame (level ' .. EG_LEVEL .. ')'
        end
    end

    freeFor(leaderId, kind, 'left to found ' .. text)
    freeFor(otherId, kind, 'left to help found ' .. text)

    -- Its name and founder first (the log lines and the real linkshell use the name).
    local id = math.max(1, GetServerVariable('WB_LS_NEXT'))
    for i, v in ipairs(packed) do
        SetServerVariable(string.format('WB_LS_%d_NM%d', id, i), v)
    end
    SetServerVariable('WB_LS_' .. id .. '_PL', accid)
    SetCharVar(leaderId, K[kind].lock, id)
    SetCharVar(otherId, K[kind].lock, id)

    local got = linkshell.found({ leaderId, otherId }, now, kind, leaderId)
    return got
end

-- A sponsor puts one of its (or, with their OK, a friend's) bots in.
function linkshell.playerAdd(id, charId, now)
    local shell = load().shells[id]
    if shell == nil or GetServerVariable('WB_LS_' .. id .. '_PL') == 0 then
        return false, 'not a player linkshell'
    elseif shell.members[charId] then
        SetCharVar(charId, K[shell.kind].lock, id)
        return true
    elseif not IsBotCharacter(charId) then
        return false, 'not a world bot'
    elseif shell.kind == linkshell.ENDGAME and not endgameReady(charId) then
        return false, nameOf(charId) .. ' is not ready for endgame (level ' .. EG_LEVEL .. ')'
    elseif memberCount(shell) >= linkshell.sizeCap(shell) then
        return false, 'the linkshell is full'
    end

    freeFor(charId, shell.kind, 'left to join ' .. linkshell.name(id))
    SetCharVar(charId, K[shell.kind].lock, id)
    local ok = linkshell.join(id, charId, now, shell.leader)
    if ok then
        setRecruit(shell, charId, false)
    end
    return ok, ok and nil or 'could not join'
end

-- Its sponsor takes it out (the founder's bot: the shell breaks up).
function linkshell.playerRemove(id, charId)
    local shell = load().shells[id]
    if shell == nil or not shell.members[charId] then
        return false
    end
    linkshell.leave(charId, 'taken out by its sponsor', shell.kind)
    return true
end

-- The sponsor makes a member an officer, or not (never the leader).
function linkshell.playerOfficer(id, charId, on)
    local shell = load().shells[id]
    if shell == nil or GetServerVariable('WB_LS_' .. id .. '_PL') == 0 then
        return false, 'not a player linkshell'
    elseif not shell.members[charId] then
        return false, 'not a member'
    elseif charId == shell.leader then
        return false, 'that is the leader'
    elseif (shell.officers[charId] ~= nil) == on then
        return true
    end
    setOfficer(shell, charId, on)
    local name = linkshell.name(id)
    logFor(charId, on and 'officer' or 'demoted', string.format(on and '%s was made an officer of %s %s' or '%s is no longer an officer of %s %s',
        nameOf(charId), K[shell.kind].label, name), { linkshell = id, name = name, by_sponsor = true, kind = shell.kind })
    return true
end

-- The sponsor takes or turns down an application to its endgame shell.
function linkshell.playerDecide(id, charId, accept, now)
    local shell = load().shells[id]
    if shell == nil or GetServerVariable('WB_LS_' .. id .. '_PL') == 0 then
        return false, 'not a player linkshell'
    elseif not (linkshell._apps[id] and linkshell._apps[id][charId]) then
        return false, 'no such application'
    end
    local courtedBy = GetServerVariable('WB_LSAPC_' .. charId)
    if reg.of.endgame[charId] == id or (reg.of.endgame[charId] and courtedBy == 0) then
        clearApplication(charId)
        return false, 'they are in a linkshell now'
    end
    if not accept then
        turnDown(shell, charId, 0, 'the sponsor said no', now)
        return true
    elseif memberCount(shell) >= EG_SIZE_CAP then
        return false, 'the linkshell is full'
    end
    local name = linkshell.name(id)
    logFor(shell.leader, 'accepted', string.format("%s was accepted into %s %s by its sponsor", nameOf(charId), K.endgame.label, name),
        { linkshell = id, name = name, kind = linkshell.ENDGAME, accepted = charId, role = roleOf(charId), by_sponsor = true })
    admit(shell, charId, courtedBy, now)
    return true
end

function linkshell.playerDisband(id)
    local shell = load().shells[id]
    if shell == nil or GetServerVariable('WB_LS_' .. id .. '_PL') == 0 then
        return false
    end
    for charId in pairs(shell.members) do
        if locked(charId, shell) then
            SetCharVar(charId, K[shell.kind].lock, 0)
        end
    end
    disband(shell)
    return true
end

return linkshell
