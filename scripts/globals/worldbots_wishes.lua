-----------------------------------
-- xi.worldbots.wishes - what a 75 is chasing (2026-11-27: "75s need more
-- goals, HNM orientated, more gear and goals").
--
-- At 75 on its focus job, a bot looks over every endgame drop it doesn't
-- have (worldbots_endgame.lua NMS: HNMs, the Sky, the Sea, endgame NMs) and
-- keeps WISH_COUNT of them - the biggest upgrades for that job, by the same
-- sums its gear choices use (EvaluateBotGearItem / GetBotWeaponScore). Its
-- wishes ([WB]Wish1..5, the item ids) then:
--   * pull its linkshell towards the NMs that drop them (endgame targets)
--   * stand like a sponsor's pick at the loot council
--   * send a 75 with no endgame linkshell looking for one more often
-- and show on its web page. Refreshed now and then, and when it changes job.
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.wishes = xi.worldbots.wishes or {}

local W = xi.worldbots.wishes

local WISH_COUNT   = 5
local WISH_LEVEL   = 75
local REFRESH_SEC  = 6 * 3600
local MIN_GAIN     = 0.5

-- Exact boss -> abjurations dropped (verified from data/zones/*/mobs.yaml).
-- Resolved via xi.abjurations into their uncursed NQ armor rewards so every job
-- (tanks, mages, melee) puts Sky God / Kirin / HNM abjuration gear on its wishlist.
local BOSS_ABJURATIONS =
{
    byakko      = { 'NEPTUNAL_ABJURATION_HANDS', 'AQUARIAN_ABJURATION_HEAD', 'DRYADIC_ABJURATION_LEGS', 'EARTHEN_ABJURATION_FEET' },
    genbu       = { 'WYRMAL_ABJURATION_FEET', 'AQUARIAN_ABJURATION_HANDS', 'AQUARIAN_ABJURATION_HEAD', 'MARTIAL_ABJURATION_HANDS' },
    seiryu      = { 'WYRMAL_ABJURATION_HANDS', 'AQUARIAN_ABJURATION_LEGS', 'DRYADIC_ABJURATION_HEAD', 'MARTIAL_ABJURATION_HEAD' },
    suzaku      = { 'NEPTUNAL_ABJURATION_FEET', 'AQUARIAN_ABJURATION_LEGS', 'DRYADIC_ABJURATION_HANDS', 'EARTHEN_ABJURATION_HEAD' },
    kirin       = { 'DRYADIC_ABJURATION_BODY', 'NEPTUNAL_ABJURATION_BODY', 'WYRMAL_ABJURATION_LEGS' },
    fafnir      = { 'NEPTUNAL_ABJURATION_HEAD', 'AQUARIAN_ABJURATION_FEET', 'AQUARIAN_ABJURATION_HANDS', 'EARTHEN_ABJURATION_HANDS',
                    'EARTHEN_ABJURATION_BODY', 'AQUARIAN_ABJURATION_BODY', 'MARTIAL_ABJURATION_BODY', 'NEPTUNAL_ABJURATION_LEGS' },
    behemoth    = { 'WYRMAL_ABJURATION_HEAD', 'AQUARIAN_ABJURATION_FEET', 'EARTHEN_ABJURATION_LEGS', 'MARTIAL_ABJURATION_LEGS' },
    adamantoise = { 'AQUARIAN_ABJURATION_BODY', 'DRYADIC_ABJURATION_FEET', 'MARTIAL_ABJURATION_FEET', 'WYRMAL_ABJURATION_BODY' },
}
W.BOSS_ABJURATIONS = BOSS_ABJURATIONS

local abjToReward = nil
local function rewardOfAbjuration(abjId)
    if abjToReward == nil then
        abjToReward = {}
        local list = xi.abjurations or {}
        for i = 1, #list - 4, 5 do
            if list[i] and list[i + 3] then
                abjToReward[list[i]] = list[i + 3]
            end
        end
    end
    return abjToReward[abjId]
end

local candidates -- { { itemId, def } } from every endgame NM's drops + abjurations + KSNMs

local function allDrops()
    if candidates and #candidates > 0 then
        return candidates
    end
    candidates = {}
    local seen = {}
    local E = xi.worldbots.endgame
    for _, def in ipairs(E and E.NMS or {}) do
        for _, name in ipairs(def.drops or {}) do
            local id = E.itemIdOf and E.itemIdOf(name)
            if id and id > 0 and not seen[id] then
                seen[id] = true
                table.insert(candidates, { itemId = id, def = def, name = name })
            end
        end
        for _, abjName in ipairs(BOSS_ABJURATIONS[def.key] or {}) do
            local abjId = xi.item and xi.item[abjName]
            local rewId = abjId and rewardOfAbjuration(abjId)
            if rewId and rewId > 0 and not seen[rewId] then
                seen[rewId] = true
                local it = GetItemByID(rewId)
                table.insert(candidates, { itemId = rewId, def = def, name = it and it:getName() or abjName })
            end
        end
    end
    -- Include Relic AF2 drops from Dynamis zones so Lv 75 bots wishlist their job's AF2.
    for zkey, items in pairs(E and E.DYNA_AF2_DROPS or {}) do
        local dinfo = E.DYNAMIS and E.DYNAMIS[zkey]
        local zname = dinfo and dinfo.name or ('Dynamis - ' .. zkey)
        for _, iname in ipairs(items) do
            local iid = xi.item and xi.item[iname]
            if iid and iid > 0 and not seen[iid] then
                seen[iid] = true
                local it = GetItemByID(iid)
                table.insert(candidates, { itemId = iid, def = { key = 'dynamis_' .. zkey, name = zname, hnm = true }, name = it and it:getName() or iname })
            end
        end
    end
    -- Include KSNM gear drops so bots also chase high-value KSNM upgrades.
    if xi.worldbots.bcnm and xi.worldbots.bcnm.catalogue then
        for _, entry in pairs(xi.worldbots.bcnm.catalogue()) do
            if entry.ks then
                for itemId in pairs(entry.drops or {}) do
                    if itemId and itemId > 0 and not seen[itemId] then
                        local it = GetItemByID(itemId)
                        if it and (it:isType(xi.itemType.ARMOR) or it:isType(xi.itemType.WEAPON)) then
                            seen[itemId] = true
                            local bname = xi.worldbots.bcnm.title and xi.worldbots.bcnm.title(entry.id) or ('KSNM ' .. entry.id)
                            table.insert(candidates, { itemId = itemId, def = { key = 'ksnm_' .. entry.id, name = bname, ks = true }, name = it:getName() })
                        end
                    end
                end
            end
        end
    end
    return candidates
end

function W.of(bot)
    local out = {}
    for i = 1, WISH_COUNT do
        local id = bot:getCharVar('[WB]Wish' .. i)
        if id > 0 then
            table.insert(out, id)
        end
    end
    return out
end

function W.wants(bot, itemId)
    for i = 1, WISH_COUNT do
        if bot:getCharVar('[WB]Wish' .. i) == itemId then
            return true
        end
    end
    return false
end

-- How many of its wishes this NM drops (including its abjuration armor rewards
-- AND recursively propagating from any God / Kirin that this Sky feeder feeds!).
local function wishesFromDef(bot, def, depth)
    if def == nil or (depth or 0) > 3 then
        return 0
    end
    local n = 0
    local E = xi.worldbots.endgame
    for _, name in ipairs(def.drops or {}) do
        local id = E and E.itemIdOf and E.itemIdOf(name)
        if id and W.wants(bot, id) then
            n = n + 1
        end
    end
    for _, abjName in ipairs(BOSS_ABJURATIONS[def.key] or {}) do
        local abjId = xi.item and xi.item[abjName]
        local rewId = abjId and rewardOfAbjuration(abjId)
        if (abjId and W.wants(bot, abjId)) or (rewId and W.wants(bot, rewId)) then
            n = n + 1
        end
    end
    if def.feeds and E and E.defOf then
        n = n + wishesFromDef(bot, E.defOf(def.feeds), (depth or 0) + 1)
    end
    return n
end

function W.fromDef(bot, def)
    return wishesFromDef(bot, def, 0)
end

-- Does it wish for anything an HNM drops?
function W.wantsHnm(bot)
    for _, c in ipairs(allDrops()) do
        if c.def.hnm and W.wants(bot, c.itemId) then
            return true
        end
    end
    return false
end

local function itemName(c)
    return (c.name or ''):gsub('_', ' ')
end

function W.refresh(bot, charId, state, now, force)
    if bot:getMainLvl() < WISH_LEVEL then
        return
    end
    state.wishJob = state.wishJob or 0
    if not force and now < (state.wishAt or 0) and state.wishJob == bot:getMainJob() then
        return
    end
    state.wishAt, state.wishJob = now + REFRESH_SEC, bot:getMainJob()

    -- Got one it was after: a milestone, and off the list.
    local had = {}
    for i = 1, WISH_COUNT do
        local id = bot:getCharVar('[WB]Wish' .. i)
        if id > 0 then
            had[id] = true
            if bot:getItemCount(id) > 0 or (bot.hasItem and bot:hasItem(id)) then
                local item = GetItemByID(id)
                xi.worldbots.log.event(bot, xi.worldbots.log.MILESTONE, 'gear', 'wish_got',
                    string.format('%s finally has the %s it was after', bot:getName(), item and (item:getName():gsub('_', ' ')) or 'item'),
                    { item = id })
                had[id] = nil
            end
        end
    end

    local ranked = {}
    for _, c in ipairs(allDrops()) do
        if not ((bot.hasItem and bot:hasItem(c.itemId)) or bot:getItemCount(c.itemId) > 0) then
            local gain = math.max(EvaluateBotGearItem and EvaluateBotGearItem(charId, c.itemId) or 0,
                                  GetBotWeaponScore and GetBotWeaponScore(charId, c.itemId) or 0)
            if gain > MIN_GAIN then
                table.insert(ranked, { c = c, gain = gain })
            end
        end
    end
    table.sort(ranked, function(a, b) return a.gain > b.gain end)

    local seen = {}
    local n = 0
    for _, r in ipairs(ranked) do
        if n >= WISH_COUNT then
            break
        end
        if not seen[r.c.itemId] then
            seen[r.c.itemId] = true
            n = n + 1
            bot:setCharVar('[WB]Wish' .. n, r.c.itemId)
            if not had[r.c.itemId] then
                xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'gear', 'wish_set',
                    string.format('%s has set its sights on %s (from %s)', bot:getName(), itemName(r.c), r.c.def.name),
                    { item = r.c.itemId, nm = r.c.def.key })
            end
        end
    end
    for i = n + 1, WISH_COUNT do
        bot:setCharVar('[WB]Wish' .. i, 0)
    end
end

return W
