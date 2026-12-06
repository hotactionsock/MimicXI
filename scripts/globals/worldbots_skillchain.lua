-----------------------------------
-- xi.worldbots.skillchain - skillchains and magic bursts in a party (Phase 4c).
--
-- Weapon skills (party members with 1000+ TP):
--   1. Close: if the target has an open skillchain window (3s+ after the last
--      weapon skill, before it expires), use the weapon skill that makes the
--      highest-level skillchain (PredictBotSkillchain - the engine's own rules).
--   2. Open: if another bot in the party also has 1000+ TP, pick a pair - my
--      opener, their closer - that makes the best skillchain, preferring
--      chains a party caster can magic burst on, and a weaker opener (the
--      closer does the damage). The partner is told which weapon skill to close
--      with (record.chainPlan).
--   3. Wait: if a partner is close to 1000 TP, hold TP a few seconds for them.
--   4. Otherwise use the strongest weapon skill, as solo.
-- Magic bursts are in worldbots_magic.lua: casters nuke with a matching element
-- the moment a skillchain goes off, and hold their nukes while one is being set up.
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.skillchain = xi.worldbots.skillchain or {}

local skillchain = xi.worldbots.skillchain

local WS_CACHE_SEC          = 60   -- re-read a bot's weapon skills this often
local WINDOW_OPENS_MS       = 3000 -- a link needs this long after the previous one
local WINDOW_MIN_LEFT_MS    = 700  -- don't try to close with less than this left
local PLAN_EXPIRES_SEC      = 12
local PARTNER_SOON_TP       = 800  -- a partner this close to 1000 is worth waiting for
local HOLD_MAX_SEC          = 5
local HOLD_MAX_TP           = 2000 -- never sit on more TP than this waiting
local BURST_BONUS           = 50   -- score for a chain a party caster can burst on

-- Spell elements each skillchain lets you magic burst with
-- (battleutils::GetSkillchainMagicElement; ELEMENT ids: 1 fire, 2 ice, 3 wind,
-- 4 earth, 5 thunder, 6 water, 7 light, 8 dark).
local BURST_ELEMENTS =
{
    [1]  = { 7 },          [2]  = { 8 },          [3]  = { 1 },          [4] = { 4 },
    [5]  = { 6 },          [6]  = { 3 },          [7]  = { 2 },          [8] = { 5 },
    [9]  = { 8, 4 },       [10] = { 6, 2 },       [11] = { 7, 1 },       [12] = { 3, 5 },
    [13] = { 7, 1, 3, 5 }, [14] = { 8, 4, 6, 2 }, [15] = { 7, 1, 3, 5 }, [16] = { 8, 4, 6, 2 },
}

local function weaponSkillsOf(charId, now)
    local state = xi.worldbots.internal.getState(charId, now)
    state.sc = state.sc or {}
    if state.sc.ws == nil or now >= (state.sc.readAt or 0) + WS_CACHE_SEC then
        state.sc.ws     = GetBotWeaponSkills(charId)
        state.sc.readAt = now
    end

    return state.sc.ws
end

-----------------------------------
-- Weapon skill damage, estimated from its own script (the params it passes
-- to xi.weaponskills): what "strongest" means - the most damage now, not the
-- highest skill level. Multi-hit skills (Fast Blade, Combo, Raging Fists,
-- Blade: Metsu...) come out on top early on because every hit carries the
-- weapon's damage and the stat modifiers; magical ones (Burning Blade, Red
-- Lotus Blade) carry neither the weapon's damage nor more than one hit.
-----------------------------------
local WSC_STATS =
{
    str_wsc = xi.mod.STR, dex_wsc = xi.mod.DEX, vit_wsc = xi.mod.VIT, agi_wsc = xi.mod.AGI,
    int_wsc = xi.mod.INT, mnd_wsc = xi.mod.MND, chr_wsc = xi.mod.CHR,
}
local PHYSICAL_LANDS = 0.85 -- average share of physical hits that land (and pDIF ~1)
local MAGICAL_LANDS  = 0.80 -- magical weapon skills never miss, but are resisted / hit MDEF

local wsParamsCache = {} -- ws name -> parsed params, or false if unreadable

-- Sneak Attack (THF main 15+): from behind, the weapon skill's first hit
-- can't miss, is a critical hit, and adds the bot's DEX to its damage - a
-- big boost to one- and two-hit skills (Viper Bite, Shark Bite...).
local SA_LEVEL      = 15
local SA_CRIT_PDIF  = 1.4  -- a critical first hit, roughly, over an ordinary one
local SA_FLANK_TP   = 800  -- start getting behind its target this close to a weapon skill
local SA_WAIT_SEC   = 5    -- give up getting behind after this long and use the weapon skill anyway

local function sneakAttackReady(charId)
    for _, ability in ipairs(GetBotAbilities(charId) or {}) do
        if ability.id == xi.jobAbility.SNEAK_ATTACK then
            return ability.ready
        end
    end

    return false
end

-- Will this weapon skill be a Sneak Attack one?
local function sneakAttackDue(bot, charId)
    if bot:getMainJob() ~= xi.job.THF or bot:getMainLvl() < SA_LEVEL then
        return false
    end

    return bot:hasStatusEffect(xi.effect.SNEAK_ATTACK) or sneakAttackReady(charId)
end

local function wsScriptName(name)
    return (name:lower():gsub("[:'%.]", ''):gsub('[%s%-]+', '_'))
end

local function readWsParams(name)
    local cached = wsParamsCache[name]
    if cached ~= nil then
        return cached or nil
    end

    local f = io.open(string.format('scripts/actions/weaponskills/%s.lua', wsScriptName(name)), 'r')
    if f == nil then
        wsParamsCache[name] = false
        return nil
    end

    local text = f:read('*a')
    local full = text
    f:close()

    -- The Adoulin values override the first ones only if that setting is on.
    local adoulin = xi.settings.main.USE_ADOULIN_WEAPON_SKILL_CHANGES
    if not adoulin then
        text = text:gsub('if xi%.settings%.main%.USE_ADOULIN_WEAPON_SKILL_CHANGES then.-\n    end', '')
    end

    -- Only what's set before the damage call counts (a few scripts set
    -- values after it, which never apply).
    local callAt = text:find('xi%.weaponskills%.do%a+Weaponskill%(')
    text         = callAt and text:sub(1, callAt) or text
    local params = { numHits = 1, ftpMod = { 1, 1, 1 }, wsc = {} }
    -- Plain values (numbers, true/false), in file order: later ones win.
    for key, value in text:gmatch('params%.([%w_]+)%s*=%s*([%w%.%-]+)') do
        if key == 'numHits' then
            params.numHits = tonumber(value) or params.numHits
        elseif key == 'multiHitfTP' then
            params.multiHitfTP = value == 'true'
        elseif WSC_STATS[key] then
            params.wsc[key] = tonumber(value) or 0
        end
    end

    -- fTP, critVaries, and atkVaries tables, in file order.
    for value in text:gmatch('params%.ftpMod%s*=%s*(%b{})') do
        local a, b, c = value:match('{%s*([%d%.]+)%s*,%s*([%d%.]+)%s*,%s*([%d%.]+)')
        if a then
            params.ftpMod = { tonumber(a), tonumber(b), tonumber(c) }
        end
    end
    for value in text:gmatch('params%.critVaries%s*=%s*(%b{})') do
        local a, b, c = value:match('{%s*([%d%.]+)%s*,%s*([%d%.]+)%s*,%s*([%d%.]+)')
        if a then
            params.critVaries = { tonumber(a), tonumber(b), tonumber(c) }
        end
    end
    for value in text:gmatch('params%.atkVaries%s*=%s*(%b{})') do
        local a, b, c = value:match('{%s*([%d%.]+)%s*,%s*([%d%.]+)%s*,%s*([%d%.]+)')
        if a then
            params.atkVaries = { tonumber(a), tonumber(b), tonumber(c) }
        end
    end

    params.magical = full:find('doMagicWeaponskill') ~= nil
    params.ranged  = full:find('doRangedWeaponskill') ~= nil
    wsParamsCache[name] = params
    return params
end

-- A weapon skill's params by its id (worldbots_gear.lua: the weapon skill set
-- is built for the one the bot uses most).
local wsKeyById = nil
function skillchain.wsParamsById(wsId)
    if wsKeyById == nil then
        wsKeyById = {}
        for key, id in pairs(xi.weaponskill or {}) do
            wsKeyById[id] = key:lower()
        end
    end
    local key = wsKeyById[wsId]
    return key and readWsParams(key) or nil
end

-- Quest (WSNM) weapon skills: favoured when unlocked, especially multihit WSNMs.
local WSNM_SKILLS =
{
    ['Asuran Fists']   = true, ['Evisceration']   = true, ['Savage Blade']   = true,
    ['Ground Strike']  = true, ['Decimation']     = true, ['Steel Cyclone']  = true,
    ['Spiral Hell']    = true, ['Impulse Drive']  = true, ['Blade: Ku']      = true,
    ['Tachi: Kasha']   = true, ['Black Halo']     = true, ['Retribution']    = true,
    ['Empyreal Arrow'] = true, ['Detonator']      = true,
}

local function ftpAt(tp, ftpMod)
    if tp >= 2000 then
        return ftpMod[2] + (ftpMod[3] - ftpMod[2]) * math.min(tp - 2000, 1000) / 1000
    end

    return ftpMod[1] + (ftpMod[2] - ftpMod[1]) * math.max(tp - 1000, 0) / 1000
end

-- Weapon skills that do not benefit from Sneak Attack / Trick Attack modifiers
-- (magical/elemental WS + MP-drain utility WS).
local NON_SATA_WS =
{
    ['Gust Slash']   = true, ['Cyclone']      = true, ['Aeolian Edge'] = true,
    ['Energy Steal'] = true, ['Energy Drain'] = true,
}

local function isSataActive(bot)
    return bot ~= nil and (bot:hasStatusEffect(xi.effect.SNEAK_ATTACK) or bot:hasStatusEffect(xi.effect.TRICK_ATTACK))
end

local function isSataEligibleWs(ws)
    if ws == nil or NON_SATA_WS[ws.name] then
        return false
    end
    local params = readWsParams(ws.name)
    return params ~= nil and not params.magical and not params.ranged
end

-- Expected damage of this weapon skill for the bot now, calculated from its
-- actual equipped weapon base damage, WSC gear stats, fTP, hit count, crit
-- rate, and attack multiplier (with preference for unlocked multihit WSNMs).
function skillchain.wsDamage(bot, ws)
    local params = readWsParams(ws.name)
    if params == nil then
        return nil
    end

    local sataNow = isSataActive(bot)
    local saDue   = sneakAttackDue(bot, bot:getID())
    if (sataNow or saDue) and (params.magical or NON_SATA_WS[ws.name]) then
        return 0 -- SATA modifiers do not apply to elemental/magical or drain WS
    end

    local wsc = 0
    for key, coef in pairs(params.wsc) do
        wsc = wsc + bot:getStat(WSC_STATS[key]) * coef
    end

    local tp  = bot:getTP()
    local ftp = ftpAt(tp, params.ftpMod)
    if params.magical then
        local dmg = (wsc + bot:getMainLvl() + 2 + 8) * ftp * MAGICAL_LANDS
        return WSNM_SKILLS[ws.name] and (dmg * 1.12) or dmg
    end

    local baseDmg
    if params.ranged then
        baseDmg = (bot.getRangedDmg and bot:getRangedDmg()) or 0
        if baseDmg <= 0 then
            return nil
        end
    else
        baseDmg = bot:getWeaponDmg() or 0
    end

    -- Approximate fSTR contribution from geared STR vs level baseline.
    local fStr   = math.max(-4, math.min(18, math.floor((bot:getStat(xi.mod.STR) - bot:getMainLvl() * 0.85) / 4)))
    local perHit = math.max(1, baseDmg + fStr + wsc)

    -- Attack & Critical-Hit pDIF multipliers from the WS script.
    local atkMult  = params.atkVaries and math.min(1.65, math.max(0.85, ftpAt(tp, params.atkVaries))) or 1.0
    local critMult = 1.0
    if params.critVaries then
        local critChance = math.min(0.65, ftpAt(tp, params.critVaries))
        critMult = 1.0 + critChance * 0.35
    end
    local pdif = atkMult * critMult

    local laterFtp = params.multiHitfTP and ftp or 1.0
    local hits     = math.max(0, (params.numHits or 1) - 1)
    local first    = perHit * ftp * pdif * PHYSICAL_LANDS
    if not params.ranged and (sataNow or saDue) then
        local sataStat = 0
        if saDue or bot:hasStatusEffect(xi.effect.SNEAK_ATTACK) then
            sataStat = sataStat + bot:getStat(xi.mod.DEX)
        end
        if bot:hasStatusEffect(xi.effect.TRICK_ATTACK) then
            sataStat = sataStat + bot:getStat(xi.mod.AGI)
        end
        first = (perHit * ftp + sataStat) * SA_CRIT_PDIF * atkMult -- never misses
    end

    -- Hand-to-hand and dual wield add an off-hand hit for melee WS.
    local offhand = 0
    if not params.ranged then
        if bot:getWeaponSkillType(xi.slot.MAIN) == xi.skill.HAND_TO_HAND then
            offhand = perHit * laterFtp * pdif
        elseif (bot:getOffhandDmg() or 0) > 0 then
            offhand = (bot:getOffhandDmg() + fStr + wsc) * laterFtp * pdif
        end
    end

    local total = first + (perHit * laterFtp * pdif * hits + offhand) * PHYSICAL_LANDS
    if WSNM_SKILLS[ws.name] then
        total = total * ((params.numHits or 1) >= 2 and 1.18 or 1.12)
    end
    return total
end

-- A THF's Sneak Attack before its weapon skill. Called every action check:
-- from SA_FLANK_TP it works its way behind the target (unless the target is
-- fighting it - then it faces it, and there's no getting behind); at 1000 TP
-- and behind, uses Sneak Attack, and the weapon skill follows next check.
-- Returns 'busy' while it's lining up (hold the weapon skill), else nil.
function skillchain.sneakAttack(bot, charId, state, now)
    if bot:getMainJob() ~= xi.job.THF or bot:getMainLvl() < SA_LEVEL then
        return nil
    end

    local target = bot:getTarget()
    if target == nil or bot:getTP() < SA_FLANK_TP then
        state.saWaitSince = nil
        return nil
    end

    local primed = bot:hasStatusEffect(xi.effect.SNEAK_ATTACK)
    if not primed and not sneakAttackReady(charId) then
        state.saWaitSince = nil
        return nil
    end

    local itsTarget = target:getTarget()
    if itsTarget and itsTarget:getID() == charId then
        state.saWaitSince = nil
        return nil -- it's facing me
    end

    if SetBotFlank then
        SetBotFlank(charId, 6)
    end
    if bot:getTP() < 1000 then
        return nil
    end

    if bot:isBehind(target) then
        state.saWaitSince = nil
        if primed then
            return nil -- weapon skill now
        end

        if UseBotAbility(charId, xi.jobAbility.SNEAK_ATTACK) then
            return 'busy'
        end

        return nil
    end

    state.saWaitSince = state.saWaitSince or now
    if now - state.saWaitSince < SA_WAIT_SEC then
        return 'busy'
    end

    return nil -- couldn't get round: weapon skill as it is
end

-- Trick Attack (THF main 30+): the next hit / weapon skill can't miss, is a
-- critical hit and adds AGI - but only with a party member standing between
-- the THF and its target, as the target sees it (the engine: closer to the
-- target, within a few degrees of the same line - areInLine). Not like Sneak
-- Attack, which wants the target's back. Called every action check when
-- Sneak Attack isn't being lined up: from TA_LINEUP_TP it moves behind the
-- party member the target is attacking (SetBotTrickAttack); at 1000 TP and
-- lined up, uses Trick Attack, and the weapon skill follows next check.
-- Returns 'busy' while it's lining up (hold the weapon skill), else nil.
local TA_LEVEL     = 30
local TA_LINEUP_TP = 800
local TA_WAIT_SEC  = 6
local TA_MAX_DEG   = 5   -- the engine allows about 5.6 degrees off the line

local function trickAttackReady(charId)
    for _, ability in ipairs(GetBotAbilities(charId) or {}) do
        if ability.id == xi.jobAbility.TRICK_ATTACK then
            return ability.ready
        end
    end

    return false
end

-- Is `ally` between the bot and `target` (target -> ally -> bot, in line)?
local function linedUp(bot, ally, target)
    local tx, tz = target:getXPos(), target:getZPos()
    local ax, az = ally:getXPos() - tx, ally:getZPos() - tz
    local bx, bz = bot:getXPos() - tx, bot:getZPos() - tz
    local ad, bd = math.sqrt(ax * ax + az * az), math.sqrt(bx * bx + bz * bz)
    if ad < 0.5 or bd <= ad then
        return false
    end

    local diff = math.abs(math.atan2(az, ax) - math.atan2(bz, bx))
    if diff > math.pi then
        diff = 2 * math.pi - diff
    end

    return math.deg(diff) <= TA_MAX_DEG
end

function skillchain.trickAttack(bot, charId, state, now)
    if bot:getMainJob() ~= xi.job.THF or bot:getMainLvl() < TA_LEVEL or not SetBotTrickAttack then
        return nil
    end

    local target = bot:getTarget()
    -- (state.taLined: lining up behind the tank right now - the boss fight's
    -- step-out-of-its-front rule lets it be: Trick Attack wins, it keeps the
    -- tank's hate. worldbots_strategy.lua, 2026-12-06)
    state.taLined = nil
    if target == nil or bot:getTP() < TA_LINEUP_TP or bot:getPartySize() < 2 then
        state.taWaitSince = nil
        return nil
    end

    local primed = bot:hasStatusEffect(xi.effect.TRICK_ATTACK)
    if primed then
        state.taWaitSince = nil
        state.taLined = true -- (stays put for the weapon skill)
        return nil -- weapon skill now
    end
    if not trickAttackReady(charId) then
        state.taWaitSince = nil
        return nil
    end

    -- Behind whoever the target is fighting: a party member, not itself.
    local ally = target:getTarget()
    if ally == nil or ally:getID() == charId or not ally:isPC() or ally:isDead() then
        state.taWaitSince = nil
        return nil
    end

    SetBotTrickAttack(charId, ally:getID(), TA_WAIT_SEC)
    state.taLined = true
    if bot:getTP() < 1000 then
        return nil
    end

    if linedUp(bot, ally, target) then
        state.taWaitSince = nil
        if UseBotAbility(charId, xi.jobAbility.TRICK_ATTACK) then
            return 'busy'
        end

        return nil
    end

    state.taWaitSince = state.taWaitSince or now
    if now - state.taWaitSince < TA_WAIT_SEC then
        return 'busy'
    end

    SetBotTrickAttack(charId, 0, 0) -- couldn't line up: weapon skill as it is
    return nil
end

-- The weapon skill that does the most damage now: id, or nil (the engine's
-- default) if none can be estimated.
-- (A shooter standing off - out of reach of its hand weapon - only its bow
-- or gun's: the list has both, GetBotWeaponSkills.)
local MELEE_REACH_YALMS = 6

function skillchain.strongest(bot, charId, now)
    local best, bestDamage = nil, 0
    local target = bot:getTarget()
    local far    = target ~= nil and bot:checkDistance(target) > MELEE_REACH_YALMS
    for _, ws in ipairs(weaponSkillsOf(charId, now)) do
        local ok, damage = pcall(skillchain.wsDamage, bot, ws)
        local params = far and readWsParams(ws.name)
        if far and not (params and params.ranged) then
            ok = false
        end
        if ok and damage and damage > bestDamage then
            best, bestDamage = ws.id, damage
        end
    end

    return best
end

-- Elements the party's casters can nuke with (for burst-friendly chains).
local function partyBurstElements(record, now)
    local elements = {}
    for _, id in ipairs(record.members) do
        local state = xi.worldbots.internal.getState(id, now)
        for element in pairs(xi.worldbots.magic.nukeElements(state)) do
            elements[element] = true
        end
    end

    return elements
end

local function burstable(scElement, partyElements)
    for _, element in ipairs(BURST_ELEMENTS[scElement] or {}) do
        if partyElements[element] then
            return true
        end
    end

    return false
end

-- Bots in the party (not me) fighting the same target, with their TP.
local function partners(bot, charId)
    local result = {}
    local target = bot:getTarget()
    if target == nil then
        return result
    end

    for _, m in ipairs(GetBotParty(charId) or {}) do
        if
            m.charId ~= charId and
            m.isBot and
            not m.dead and
            m.engaged and
            m.targetId == target:getID() and
            -- Not a Dancer keeping its TP for the party's cures: it sits at
            -- 800-999 by design, so it always looked "nearly ready" and the
            -- melee held their weapon skills waiting for it (Khorus, Darian).
            not (xi.worldbots.dancer and xi.worldbots.dancer.reservesTp and xi.worldbots.dancer.reservesTp(m.charId))
        then
            table.insert(result, m)
        end
    end

    return result
end

-- Best weapon skill to close the target's open window with: id, name and the
-- skillchain it makes - or nil.
local function bestCloser(bot, charId, now, preferred)
    local needPhys = isSataActive(bot) or sneakAttackDue(bot, charId)
    local best, bestTier, bestName, bestElement = nil, 0, nil, 0
    for _, ws in ipairs(weaponSkillsOf(charId, now)) do
        if not needPhys or isSataEligibleWs(ws) then
            local result = PredictBotSkillchain(charId, ws.id)
            local tier   = result.tier + ((preferred == ws.id and result.tier > 0) and 0.5 or 0)
            if tier > bestTier then
                best, bestTier, bestName, bestElement = ws.id, tier, ws.name, result.element
            end
        end
    end

    return best, bestName, bestElement
end

-- Decides the weapon skill for a party member with 1000+ TP.
-- Returns wsId to use, 'hold' to keep the TP for now, or nil for the default
-- (strongest weapon skill). Solo bots get nil.
function skillchain.decide(bot, charId, state, now)
    local record = xi.worldbots.party.get(bot, charId, now)
    if record == nil then
        return nil
    end

    local plan = record.chainPlan
    if plan and now >= plan.at + PLAN_EXPIRES_SEC then
        record.chainPlan = nil
        plan = nil
    end

    -- 1. Close an open window.
    local window = GetBotTargetSkillchain(charId)
    if window and window.remainingMs > WINDOW_MIN_LEFT_MS then
        if window.ageMs >= WINDOW_OPENS_MS then
            local preferred = (plan and plan.closer == charId) and plan.ws or nil
            local closer, closerName, element = bestCloser(bot, charId, now, preferred)
            if closer then
                local opener = plan and plan.closer == charId and plan.opener or nil
                if plan and plan.closer == charId then
                    record.chainPlan = nil
                end

                -- Made together: they warm to each other (worldbots_relations.lua).
                if xi.worldbots.relations and xi.worldbots.relations.onSkillchain then
                    xi.worldbots.relations.onSkillchain(charId, opener, now)
                end

                xi.worldbots.log.skillchain(bot, closerName or tostring(closer), element)

                return closer
            end
        elseif plan and plan.closer == charId then
            return 'hold' -- I'm the planned closer: wait for the window to open
        end
    end

    -- 2. Open with a partner who's ready.
    local partnerList = partners(bot, charId)
    local burstSet    = partyBurstElements(record, now)
    local needPhys    = isSataActive(bot) or sneakAttackDue(bot, charId)
    local best        = nil

    for _, partner in ipairs(partnerList) do
        if partner.tp >= 1000 then
            for _, mine in ipairs(weaponSkillsOf(charId, now)) do
                if not needPhys or isSataEligibleWs(mine) then
                    for _, theirs in ipairs(weaponSkillsOf(partner.charId, now)) do
                        local result = SkillchainBetween(mine.id, theirs.id)
                        if result.tier > 0 then
                            local score = result.tier * 100 +
                                (burstable(result.element, burstSet) and BURST_BONUS or 0) -
                                mine.skillLevel * 0.1
                            if best == nil or score > best.score then
                                best = { score = score, opener = mine.id, closer = theirs.id, partner = partner.charId }
                            end
                        end
                    end
                end
            end
        end
    end

    if best then
        record.chainPlan = { opener = charId, closer = best.partner, ws = best.closer, at = now }
        state.scHoldSince = nil
        return best.opener
    end

    -- 3. Someone's nearly ready: hold TP briefly.
    if bot:getTP() < HOLD_MAX_TP then
        for _, partner in ipairs(partnerList) do
            if partner.tp >= PARTNER_SOON_TP and partner.tp < 1000 then
                state.scHoldSince = state.scHoldSince or now
                if now < state.scHoldSince + HOLD_MAX_SEC then
                    return 'hold'
                end
            end
        end
    end

    state.scHoldSince = nil
    return nil
end

-- For worldbots_magic: is a skillchain being set up on this bot's target?
-- (Casters save their nuke for the burst.)
function skillchain.chainPending(bot, charId, now)
    local record = xi.worldbots.party.get(bot, charId, now)
    if record == nil then
        return false
    end

    if record.chainPlan and now < record.chainPlan.at + PLAN_EXPIRES_SEC then
        return true
    end

    local window = GetBotTargetSkillchain(charId)
    if window and not window.closed and window.remainingMs > WINDOW_MIN_LEFT_MS then
        for _, partner in ipairs(partners(bot, charId)) do
            if partner.tp >= 1000 then
                return true
            end
        end
    end

    return false
end

return skillchain
