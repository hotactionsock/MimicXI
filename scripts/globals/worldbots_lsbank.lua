-----------------------------------
-- xi.worldbots.lsbank - linkshell banks: gil and items a linkshell's members
-- give and use (both kinds of linkshell - worldbots_linkshell.lua).
--
-- Visited from any city (a bot's town visits - linkshell.manage, at most
-- every VISIT_SEC). What each rank may do:
--   leader, officer - put in; take items; spend gil for the linkshell (the
--                     hourglass - worldbots_endgame.lua payHourglass) and
--                     sell surplus items for gil
--   member          - put in; take up to MEMBER_TAKES items a day
--   recruit         - put in only (on probation)
--   applicant       - nothing (not in yet)
-- What goes in:
--   * the linkshell's loot: council drops that aren't gear (crystals, cloth,
--     elixirs - given to the leader to hold: noteShellLoot, from the engine)
--     handed in at the next city
--   * gear it has no use for - none of its levelled jobs wears it
--     (GetBotSurplusGear) - that someone in the linkshell could use
--   * gil, given of its own accord - by personality (giveGil): greed decides
--     how much it keeps for itself (and a greedy bot gives none), generosity
--     and loyalty how often it gives and how big a share; ambition sends it to
--     its endgame shell, sociability to its social one; nothing to a shell it
--     doesn't get on with
-- What comes out:
--   * gear for the job it's playing (an alt job, a subjob it's levelling)
--     that's better than what it has (EvaluateBotGearItem)
--   * gil for the hourglass; surplus items sold by an officer: gear nobody
--     online could use and anything else that has sat there SELL_AFTER_SEC
-- Every movement is on the linkshell's ledger: world_bot_log, category
-- 'linkshell', event bank_in / bank_out / bank_gil / bank_sold (data.linkshell),
-- which the website shows on the linkshell's Bank tab.
--
-- Kept as server variables (the website reads them - linkshells.py):
--   WB_LS_<id>_GIL                       its gil (worldbots_endgame.lua's bank account)
--   WB_LSB_<id>_N                        how many kinds of item it holds
--   WB_LSB_<id>_I<k>, _Q<k>, _T<k>       item k: its id, how many, when last put in
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.lsbank = xi.worldbots.lsbank or {}

local lsbank = xi.worldbots.lsbank

local VISIT_SEC       = 60 * 60  -- at the bank (in a city) at most this often
local MEMBER_TAKES    = 3        -- items a member takes a day...
local OFFICER_TAKES   = 5        -- ...an officer or the leader
local GEAR_PUTS       = 4        -- surplus gear put in per visit
local GEAR_MIN_GAIN   = 3        -- worth taking: this much better than what it has (EvaluateBotGearItem)
local USERS_CHECKED   = 15       -- members online asked "could you use this?"
-- Gil, by personality (giveGil):
local GIVE_MIN_SPARE  = 10000    -- spare gil (above what it keeps) before it gives any
local GIVE_KEEP_GREED = 2        -- it keeps its purse cap times (1 + this x greed)...
local GIVE_GREEDY     = 0.7      -- ...and from this greedy, gives no gil at all
local GIVE_CHANCE     = 0.5      -- per visit: this times its willingness
local GIVE_SHARE_MIN  = 0.02     -- of its spare gil: from this (barely willing)...
local GIVE_SHARE_MAX  = 0.27     -- ...to this (generous and loyal)
local GIVE_SOUR       = -10      -- gets on with the members online this badly (average): gives nothing
local SELL_AFTER_SEC  = 3 * 86400 -- an item nobody's taken in this long: an officer sells it
local SELLS           = 5        -- per officer visit

local RARE      = 0x08000
local EXCLUSIVE = 0x04000

lsbank._cache   = lsbank._cache or {}   -- lsId -> { list = { { item, qty, at } }, loaded = true }
lsbank._owed    = lsbank._owed or {}    -- charId -> { [itemId] = qty } (the linkshell's loot it holds)
lsbank._visitAt = lsbank._visitAt or {} -- charId -> next visit
lsbank._taken   = lsbank._taken or {}   -- charId -> { day, n }

local function var(lsId, key)
    return string.format('WB_LSB_%d_%s', lsId, key)
end

local function gilVar(lsId)
    return string.format('WB_LS_%d_GIL', lsId)
end

-----------------------------------
-- Shared Linkshell Pop Vault (Sky triggers, Gems, Stones, Seals)
-- Server vars:
--   WB_LSPV_<lsId>_<itemId>   quantity held in the LS vault
--   WB_LSPVF_<lsId>_<itemId>  charId of last member who farmed/deposited it
-----------------------------------
lsbank.SKY_POP_KEYS =
{
    'CHUNK_OF_DIORITE', 'FLASK_OF_ROMAEVE_SPRING_WATER', 'CURTANA',
    'GEM_OF_THE_WEST', 'AUTUMNSTONE',
    'GEM_OF_THE_NORTH', 'WINTERSTONE',
    'GEM_OF_THE_EAST', 'SPRINGSTONE',
    'GEM_OF_THE_SOUTH', 'SUMMERSTONE',
    'SEAL_OF_BYAKKO', 'SEAL_OF_GENBU', 'SEAL_OF_SEIRYU', 'SEAL_OF_SUZAKU',
    -- Sea (Al'Taieu / Ru'Hmet / Hu'Xzoi) Jailer pop organs, deeds & virtues
    'HIGH_QUALITY_EUVHI_ORGAN', 'HIGH_QUALITY_PHUABO_ORGAN', 'HIGH_QUALITY_XZOMIT_ORGAN', 'HIGH_QUALITY_HPEMDE_ORGAN',
    'DEED_OF_PLACIDITY', 'DEED_OF_MODERATION', 'DEED_OF_SENSIBILITY',
    'FIRST_VIRTUE', 'SECOND_VIRTUE', 'THIRD_VIRTUE', 'FOURTH_VIRTUE', 'FIFTH_VIRTUE', 'SIXTH_VIRTUE',
}

local function popVaultVar(lsId, itemId)
    return string.format('WB_LSPV_%d_%d', lsId, itemId)
end

local function popFarmerVar(lsId, itemId)
    return string.format('WB_LSPVF_%d_%d', lsId, itemId)
end

function lsbank.popVaultCount(lsId, itemId)
    if lsId == nil or lsId <= 0 or itemId == nil or itemId <= 0 then
        return 0
    end
    return math.max(0, GetServerVariable(popVaultVar(lsId, itemId)))
end

function lsbank.popVaultAdd(lsId, itemId, qty, bot)
    qty = qty or 1
    if lsId == nil or lsId <= 0 or itemId == nil or itemId <= 0 or qty <= 0 then
        return 0
    end
    local count = lsbank.popVaultCount(lsId, itemId) + qty
    SetServerVariable(popVaultVar(lsId, itemId), count)
    if bot then
        SetServerVariable(popFarmerVar(lsId, itemId), bot:getID())
        local it = GetItemByID(itemId)
        local name = it and (it:getName():gsub('_', ' ')) or tostring(itemId)
        xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'endgame', 'ls_pop_vault_in',
            string.format('%s deposited %s into the linkshell pop vault (%d held)', bot:getName(), name, count),
            { ls = lsId, item = itemId, charid = bot:getID(), count = count })
    end
    return count
end

function lsbank.popVaultTake(lsId, itemId, qty, bot)
    qty = qty or 1
    local cur = lsbank.popVaultCount(lsId, itemId)
    if cur < qty then
        return false
    end
    local count = cur - qty
    SetServerVariable(popVaultVar(lsId, itemId), count)
    if bot then
        local it = GetItemByID(itemId)
        local name = it and (it:getName():gsub('_', ' ')) or tostring(itemId)
        xi.worldbots.log.event(bot, xi.worldbots.log.DETAIL, 'endgame', 'ls_pop_vault_out',
            string.format('%s withdrew %s from the linkshell pop vault (%d left)', bot:getName(), name, count),
            { ls = lsId, item = itemId, charid = bot:getID(), count = count })
    end
    return true
end

-- Auto-deposit any Sky pop items carried by an endgame LS member into their
-- shared LS Pop Vault (frees the Rare/Ex slot so they can farm another, and
-- ensures an offline holder never blocks a God or Kirin pop).
function lsbank.depositSkyPops(bot, charId)
    if bot == nil or bot:isDead() or bot:isEngaged() then
        return 0
    end
    local lsId = xi.worldbots.linkshell and xi.worldbots.linkshell.endgameOf and xi.worldbots.linkshell.endgameOf(charId) or 0
    if lsId <= 0 then
        return 0
    end
    -- Don't pull a pop item out of a bot's hand while it's actively running an endgame event that needs it.
    local activeEv = xi.worldbots.endgame and xi.worldbots.endgame.active and xi.worldbots.endgame.active[lsId]
    local keepKeys = {}
    if activeEv and activeEv.members and activeEv.members[charId] and activeEv.def and activeEv.def.pops then
        for _, k in ipairs(activeEv.def.pops) do
            keepKeys[k] = true
        end
    end
    local moved = 0
    for _, key in ipairs(lsbank.SKY_POP_KEYS) do
        local itemId = not keepKeys[key] and xi.item and xi.item[key]
        if itemId and bot:getItemCount(itemId) > 0 then
            local n = bot:getItemCount(itemId)
            if bot:delItem(itemId, n) then
                lsbank.popVaultAdd(lsId, itemId, n, bot)
                moved = moved + n
            end
        end
    end
    return moved
end

-----------------------------------
-- Storage
-----------------------------------

local function load(lsId)
    local c = lsbank._cache[lsId]
    if c then
        return c
    end

    c = { list = {} }
    for k = 1, GetServerVariable(var(lsId, 'N')) do
        local item, qty = GetServerVariable(var(lsId, 'I' .. k)), GetServerVariable(var(lsId, 'Q' .. k))
        if item > 0 and qty > 0 then
            table.insert(c.list, { item = item, qty = qty, at = GetServerVariable(var(lsId, 'T' .. k)) })
        end
    end
    lsbank._cache[lsId] = c
    return c
end

-- Written back whole (it's small): compact, no gaps.
local function save(lsId)
    local c = load(lsId)
    local old = GetServerVariable(var(lsId, 'N'))
    for k, e in ipairs(c.list) do
        SetServerVariable(var(lsId, 'I' .. k), e.item)
        SetServerVariable(var(lsId, 'Q' .. k), e.qty)
        SetServerVariable(var(lsId, 'T' .. k), e.at)
    end
    for k = #c.list + 1, old do
        SetServerVariable(var(lsId, 'I' .. k), 0)
        SetServerVariable(var(lsId, 'Q' .. k), 0)
        SetServerVariable(var(lsId, 'T' .. k), 0)
    end
    SetServerVariable(var(lsId, 'N'), #c.list)
end

-- { { item, qty, at } } it holds.
function lsbank.items(lsId)
    return load(lsId).list
end

function lsbank.count(lsId, itemId)
    for _, e in ipairs(load(lsId).list) do
        if e.item == itemId then
            return e.qty
        end
    end
    return 0
end

function lsbank.add(lsId, itemId, qty, now)
    local c = load(lsId)
    for _, e in ipairs(c.list) do
        if e.item == itemId then
            e.qty, e.at = e.qty + qty, now
            save(lsId)
            return
        end
    end
    table.insert(c.list, { item = itemId, qty = qty, at = now })
    save(lsId)
end

-- Takes qty out. False if it hasn't that many.
function lsbank.take(lsId, itemId, qty)
    local c = load(lsId)
    for i, e in ipairs(c.list) do
        if e.item == itemId then
            if e.qty < qty then
                return false
            end
            e.qty = e.qty - qty
            if e.qty == 0 then
                table.remove(c.list, i)
            end
            save(lsId)
            return true
        end
    end
    return false
end

function lsbank.gil(lsId)
    return GetServerVariable(gilVar(lsId))
end

-- Adds (or with a negative amount, takes) gil. False if it would go below zero.
function lsbank.addGil(lsId, amount)
    local now = lsbank.gil(lsId)
    if now + amount < 0 then
        return false
    end
    SetServerVariable(gilVar(lsId), now + amount)
    return true
end

-- Sponsors a raid expense (muster stealth, Reraise, food, or travel warp)
-- from the linkshell bank (WB_LS_<lsId>_GIL) and records it on the Bank ledger.
-- Returns the actual gil paid by the bank (0 if the bank has no gil).
function lsbank.fundRaidExpense(lsId, bot, amount, reason)
    if lsId == nil or lsId <= 0 or amount == nil or amount <= 0 then
        return 0
    end
    local avail = math.max(0, lsbank.gil(lsId))
    local paid  = math.min(avail, amount)
    if paid <= 0 then
        return 0
    end
    lsbank.addGil(lsId, -paid)
    if bot then
        local lsName = xi.worldbots.linkshell and xi.worldbots.linkshell.name and xi.worldbots.linkshell.name(lsId) or 'the linkshell'
        xi.worldbots.log.event(bot, xi.worldbots.log.DETAIL, 'linkshell', 'bank_gil',
            string.format('%s drew %d gil from %s bank for %s', bot:getName(), paid, lsName, reason or 'raid supplies'),
            { linkshell = lsId, name = lsName, gil = -paid, reason = reason or 'raid' })
    end
    return paid
end

-----------------------------------
-- The ledger
-----------------------------------

local function itemName(itemId)
    local item = GetReadOnlyItem(itemId)
    local name = item and xi.worldbots.log.humanName(item:getName()) or 'something'
    return (name:gsub("(%a)([%w']*)", function(first, rest)
        return first:upper() .. rest
    end))
end

local function ledger(bot, lsId, event, message, data)
    data = data or {}
    data.linkshell = lsId
    data.name = xi.worldbots.linkshell.name(lsId)
    xi.worldbots.log.event(bot, xi.worldbots.log.NOTABLE, 'linkshell', event, message, data)
end

-----------------------------------
-- The linkshell's loot (from the engine: treasure_pool.cpp)
-----------------------------------

-- A council drop that isn't gear, given to charId to hold for its linkshell.
function lsbank.noteShellLoot(charId, itemId, qty)
    local item = GetReadOnlyItem(itemId)
    if item == nil or bit.band(item:getFlag(), RARE + EXCLUSIVE) ~= 0 then
        return -- (can't change hands: it keeps it)
    end
    lsbank._owed[charId] = lsbank._owed[charId] or {}
    lsbank._owed[charId][itemId] = (lsbank._owed[charId][itemId] or 0) + (qty or 1)
end

-----------------------------------
-- A city visit
-----------------------------------

local function inCity(bot)
    local zone = bot:getZone()
    return zone ~= nil and bit.band(zone:getTypeMask(), xi.zoneType.CITY) ~= 0
end

local function trait(bot, key)
    return xi.worldbots.relations and xi.worldbots.relations.trait(bot, key) or 0.5
end

local function takesToday(charId, now)
    local day = math.floor(now / 86400)
    local t = lsbank._taken[charId]
    if t == nil or t.day ~= day then
        t = { day = day, n = 0 }
        lsbank._taken[charId] = t
    end
    return t
end

-- Could anyone in the shell (online, but not the giver) use this piece?
local function someoneCanUse(lsId, charId, itemId)
    local checked = 0
    for _, otherId in ipairs(xi.worldbots.linkshell.onlineMembers(lsId)) do
        if otherId ~= charId then
            checked = checked + 1
            if EvaluateBotGearItem(otherId, itemId) >= GEAR_MIN_GAIN then
                return true
            end
            if checked >= USERS_CHECKED then
                break
            end
        end
    end
    return false
end

-- The linkshell's loot it holds: handed in (to its endgame shell's bank - the
-- loot came from an endgame event - else its social one's).
local function handInLoot(bot, charId, lsId, now)
    local owed = lsbank._owed[charId]
    if owed == nil then
        return
    end
    lsbank._owed[charId] = nil
    for itemId, qty in pairs(owed) do
        local n = math.min(qty, bot:getItemCount(itemId))
        if n > 0 and bot:delItem(itemId, n) then
            lsbank.add(lsId, itemId, n, now)
            ledger(bot, lsId, 'bank_in', string.format("%s put the linkshell's %s%s into the %s bank", bot:getName(),
                n > 1 and (n .. ' ') or '', itemName(itemId), xi.worldbots.linkshell.name(lsId)),
                { item_id = itemId, item = itemName(itemId), qty = n, loot = true })
        end
    end
end

-- Gear it has no use for, that someone in one of its shells could use.
local function giveGear(bot, charId, shells, now)
    -- A greedy one sells it instead (as often as it's greedy); a fickle one
    -- doesn't think of the linkshell much.
    if GetBotSurplusGear == nil or math.random() < trait(bot, 'greedy') or math.random() < (1 - trait(bot, 'loyal')) * 0.5 then
        return
    end
    local given = 0
    for _, g in ipairs(GetBotSurplusGear(charId) or {}) do
        if given >= GEAR_PUTS then
            break
        end
        for _, lsId in ipairs(shells) do
            if someoneCanUse(lsId, charId, g.itemId) and bot:delItem(g.itemId, 1) then
                lsbank.add(lsId, g.itemId, 1, now)
                given = given + 1
                ledger(bot, lsId, 'bank_in', string.format('%s gave the %s bank a %s', bot:getName(), xi.worldbots.linkshell.name(lsId), itemName(g.itemId)),
                    { item_id = g.itemId, item = itemName(g.itemId), qty = 1 })
                break
            end
        end
    end
end

-- Gil, of its own accord - as its personality has it.
--   greed      - how much it keeps for itself before it thinks of giving;
--                past GIVE_GREEDY, it doesn't
--   generosity (1 - greed) and loyalty - its willingness: how often it gives
--                and how big a share of its spare gil
--   ambition / sociability - its endgame shell or its social one
local function giveGil(bot, charId, endgameId, socialId)
    local greedy = trait(bot, 'greedy')
    if greedy >= GIVE_GREEDY then
        return
    end

    local keep  = (xi.worldbots.ah and xi.worldbots.ah.purseCap(bot) or 100000) * (1 + GIVE_KEEP_GREED * greedy)
    local spare = bot:getGil() - keep
    if spare < GIVE_MIN_SPARE then
        return
    end

    local willing = (1 - greedy) ^ 1.5 * (0.3 + 0.7 * trait(bot, 'loyal'))
    if math.random() >= GIVE_CHANCE * willing then
        return
    end

    -- Which shell: the ambitious give to the endgame one, the sociable to their friends'.
    local lsId = endgameId ~= 0 and endgameId or socialId
    if endgameId ~= 0 and socialId ~= 0 then
        local toEndgame = trait(bot, 'competitive') + 0.05
        lsId = math.random() * (toEndgame + trait(bot, 'sociable') + 0.05) < toEndgame and endgameId or socialId
    end
    local feeling = xi.worldbots.linkshell.standingOf and xi.worldbots.linkshell.standingOf(charId, lsId)
    if feeling and feeling < GIVE_SOUR then
        return -- (not to a shell it doesn't get on with)
    end

    local share  = GIVE_SHARE_MIN + (GIVE_SHARE_MAX - GIVE_SHARE_MIN) * willing
    local amount = math.floor(spare * share / 100) * 100
    if amount >= 100 and bot:delGil(amount) then
        lsbank.addGil(lsId, amount)
        ledger(bot, lsId, 'bank_gil', string.format('%s gave %s gil to the %s bank', bot:getName(), tostring(amount), xi.worldbots.linkshell.name(lsId)),
            { gil = amount })
    end
end

-- Gear for the job it's playing, better than what it has.
local function takeGear(bot, charId, lsId, rank, now)
    if rank ~= 'member' and rank ~= 'officer' and rank ~= 'leader' then
        return -- (recruits put in; they don't take)
    end
    local t = takesToday(charId, now)
    local limit = rank == 'member' and MEMBER_TAKES or OFFICER_TAKES
    for _, e in ipairs(lsbank.items(lsId)) do
        if t.n >= limit or bot:getFreeSlotsCount() == 0 then
            return
        end
        local item = GetReadOnlyItem(e.item)
        local gear = item and (item:isType(xi.itemType.ARMOR) or item:isType(xi.itemType.WEAPON))
        if gear and bot:getItemCount(e.item) == 0 and EvaluateBotGearItem(charId, e.item) >= GEAR_MIN_GAIN and
           lsbank.take(lsId, e.item, 1) then
            if bot:addItem(e.item, 1) then
                t.n = t.n + 1
                ledger(bot, lsId, 'bank_out', string.format('%s took a %s from the %s bank', bot:getName(), itemName(e.item), xi.worldbots.linkshell.name(lsId)),
                    { item_id = e.item, item = itemName(e.item), qty = 1, rank = rank })
                return -- (one a visit: the list just changed under us)
            else
                lsbank.add(lsId, e.item, 1, e.at) -- (no room after all: back it goes)
            end
        end
    end
end

-- An officer or the leader sells what nobody's going to use.
local function sellSurplus(bot, charId, lsId, now)
    local sold = 0
    for _, e in ipairs(lsbank.items(lsId)) do
        if sold >= SELLS then
            break
        end
        local item  = GetReadOnlyItem(e.item)
        local price = item and item:getBasePrice() or 0
        if price > 0 and bit.band(item:getFlag(), RARE + EXCLUSIVE) == 0 and now - (e.at or 0) >= SELL_AFTER_SEC then
            local gear = item:isType(xi.itemType.ARMOR) or item:isType(xi.itemType.WEAPON)
            if not gear or not someoneCanUse(lsId, 0, e.item) then
                local qty = e.qty
                if lsbank.take(lsId, e.item, qty) then
                    local gil = price * qty
                    lsbank.addGil(lsId, gil)
                    sold = sold + 1
                    ledger(bot, lsId, 'bank_sold', string.format('%s sold the %s bank\'s %s%s for %s gil', bot:getName(), xi.worldbots.linkshell.name(lsId),
                        qty > 1 and (qty .. ' ') or '', itemName(e.item), tostring(gil)), { item_id = e.item, item = itemName(e.item), qty = qty, gil = gil })
                    return -- (the list changed: the rest next time)
                end
            end
        end
    end
end

-- From linkshell.manage: an online member of a linkshell, in a city.
function lsbank.visit(bot, charId, now)
    if now < (lsbank._visitAt[charId] or 0) or not inCity(bot) then
        return
    end
    lsbank._visitAt[charId] = now + VISIT_SEC

    local ls = xi.worldbots.linkshell
    local social, endgame = ls.shellsOf(charId)
    local shells = {}
    if endgame ~= 0 then
        table.insert(shells, endgame)
    end
    if social ~= 0 then
        table.insert(shells, social)
    end
    if #shells == 0 then
        return
    end

    handInLoot(bot, charId, shells[1], now)
    giveGear(bot, charId, shells, now)
    giveGil(bot, charId, endgame, social)
    for _, lsId in ipairs(shells) do
        local rank = ls.rank(charId, lsId == endgame and ls.ENDGAME or ls.SOCIAL)
        takeGear(bot, charId, lsId, rank, now)
        if rank == 'officer' or rank == 'leader' then
            sellSurplus(bot, charId, lsId, now)
        end
    end
end

-- For !worldbot linkshell bank <id>: what it holds.
function lsbank.describe(lsId)
    local parts = {}
    for _, e in ipairs(lsbank.items(lsId)) do
        table.insert(parts, string.format('%s x%d', itemName(e.item), e.qty))
    end
    return string.format('%s bank: %s gil; %s', xi.worldbots.linkshell.name(lsId), tostring(lsbank.gil(lsId)),
        #parts > 0 and table.concat(parts, ', ') or 'no items')
end

return lsbank
