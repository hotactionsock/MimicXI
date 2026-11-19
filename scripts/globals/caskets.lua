-----------------------------------
-- Global Casket utility script
-----------------------------------
require('scripts/globals/casket_loot')
require('scripts/globals/roe')
-----------------------------------

-----------------------------------
-- Notes:
-----------------------------------
-- chest MiD's
-- 960  -- Basic Chest
-- 965  -- Blue Casket
-- 966  -- Brown Casket
-- 967  -- Bronze
-- 968  -- Red
-- 969  -- Gold
-- 1524 -- Odd Chest
-- 1932 -- Black with Red chest
-- 2425 -- Black with Red chest 2
-----------------------------------
xi = xi or {}
xi.caskets = xi.caskets or {}

local casketInfo =
{
    spawnStatus =
    {
        DESPAWNED      = 0,
        SPAWNED_CLOSED = 1,
        SPAWNED_OPEN   = 2,
    },
    messageOffset =
    {
        NO_COMBINATION           = 6,  -- You were unable to enter a combination.
        HUNCH_GREATER_LESS       = 7,  -- You have a hunch that the lock's combination is ≺0 = GREATER, 1 = LESS≻[greater/less] than ≺INPUT NUMBER≻.
        UNABLE_TO_OPEN_LOCK      = 8,  -- Player failed to open the lock.
        CORRECT_NUMBER_WAS       = 9,  -- It appears that the correct combination was ≺NUMBER≻.
        OPENED_LOCK              = 10, -- Player succeeded in opening the lock!
        HUNCH_SECOND_EVEN_ODD    = 11, -- You have a hunch that the second digit is ≺0 = EVEN, 1 = ODD≻[even/odd].
        HUNCH_FIRST_EVEN_ODD     = 12, -- You have a hunch that the first digit is ≺0 = EVEN, 1 = ODD≻[even/odd].
        COMBINATION_GREATER_LESS = 13, -- You have a hunch that the combination is greater than ≺NUMBER≻ and less than ≺NUMBER≻.
        COMBINATION_LESS_THAN    = 14, -- You have a hunch that the combination is less than ≺NUMBER≻.
        COMBINATION_GREATER_THAN = 15, -- You have a hunch that the combination is greater than ≺NUMBER≻.
        ONE_OF_TWO_DIGITS_IS     = 16, -- You have a hunch that one of the two digits is ≺NUMBER≻.
        SECOND_DIGIT_IS          = 17, -- You have a hunch that the second digit is ≺NUMBER≻, ≺NUMBER≻, or ≺NUMBER≻.
        FIRST_DIGIT_IS           = 18, -- You have a hunch that the first digit is ≺NUMBER≻, ≺NUMBER≻, or ≺NUMBER≻.
        UNABLE_TO_GET_HINT       = 19, -- You were unable to glean anything from your examination of the lock.
        MONSTER_CONCEALED_CHEST  = 21, -- The monster was concealing a treasure chest!
    },
    splitZones = set{
        xi.zone.ZERUHN_MINES,
        xi.zone.KORROLOKA_TUNNEL,
        xi.zone.DANGRUF_WADI,
        xi.zone.KING_RANPERRES_TOMB,
        xi.zone.ORDELLES_CAVES,
        xi.zone.OUTER_HORUTOTO_RUINS,
        xi.zone.GUSGEN_MINES,
        xi.zone.MAZE_OF_SHAKHRAMI
    },

    -- Due to storing itemId for chosen casket items as a localvar, simpler than coding quantity as another localvar
    -- These itemIds give 33 instead of a single
    multipleItems = set{
        xi.item.HANDFUL_OF_STONE_ARROWHEADS,
        xi.item.HANDFUL_OF_BONE_ARROWHEADS,
        xi.item.HANDFUL_OF_BRONZE_BOLT_HEADS,
        xi.item.HANDFUL_OF_MYTHRIL_BOLT_HEADS,
        xi.item.HANDFUL_OF_DARKSTEEL_BOLT_HEADS,
        xi.item.HANDFUL_OF_SILVER_ARROWHEADS,
        xi.item.BAG_OF_YAGUDO_FLETCHINGS,
        xi.item.HANDFUL_OF_PLATINUM_ARROWHEADS,
    },
    cs =
    {
        [0]  = 1000, [1]  = 1003, [2]  = 1006, [3]  = 1009, [4]  = 1012, [5]  = 1015,
        [6]  = 1018, [7]  = 1021, [8]  = 1024, [9]  = 1027, [10] = 1030, [11] = 1033,
        [12] = 1036, [13] = 1039, [14] = 1042, [15] = 1045, [16] = 1048
    },
    dropTypes =
    {
        TEMP      = 1,
        ITEM      = 2,
        EVOLITH   = 3, -- NOTE: not implemented! item id: 2783
        RARE_ITEM = 4, -- Gold casket: HQ gear with optional augments (xi.caskets.rarePools / augmentTiers / augmentPools)
    },
    evolithAugs =
    {
        -- TODO: find all augments for evoliths.
    },
}

-----------------------------------
-- Desc: Grabs an id for a casket if one is available if not, no casket will spawn.
-----------------------------------
local function getCasketID(mob)
    local zone    = mob:getZone()
    -- Get a list of all entities in this zone that have the name 'Treasure_Casket'
    local caskets = zone:queryEntitiesByName('Treasure_Casket')
    -- If there are none, bail out
    if #caskets == 0 then
        return 0
    end

    -- Get the ID of the first entry and use that as our base ID to offset against
    local baseChestId = caskets[1]:getID()
    local chestId     = 0

    -- retail reuses a casket id as soon as its previous chest is gone
    for i = baseChestId, baseChestId + 15 do
        local casket = GetNPCByID(i)

        if
            casket ~= nil and
            casket:getLocalVar('[caskets]SPAWNSTATUS') == casketInfo.spawnStatus.DESPAWNED
        then
            chestId = i
            break
        end
    end

    if GetNPCByID(chestId) == nil then
        return 0
    end

    return chestId
end

-----------------------------------
-- Desc: Drop rate check, calculates all drop rate modifiers.
-----------------------------------
local function dropChance(player)
    -----------------------------------
    -- NOTES: 10% base drop rate.
    -- Super Kupowers(Myriad Mystery Boxes) adds 10% drop rate to the base rate.
    -- GoV Prowess Increased Treasure Casket Discovery adds 5% per level (max 5 levels)
    -- for a total of 25% increase. -- NOTE this needs to be confirmed!
    -----------------------------------
    --local kupowerMMBEffect    = player:getStatusEffect(xi.effect.KUPOWERS_MYRIAD_MYSTERY_BOXES)  -- Super Kupowers Myriad Mystery Boxes not implimented yet.
    local casketProwessEffect = player:getStatusEffect(xi.effect.PROWESS_CASKET_RATE)
    local kupowersMMBPower    = 0
    local prowessCasketsPower = 0

    --if player:hasStatusEffect(xi.effect.KUPOWERS_MYRIAD_MYSTERY_BOXES) then                       -- Super Kupowers Myriad Mystery Boxes not implimented yet.
    --     kupowersMMBPower = kupowerMMBEffect:getPower()
    --end

    if player:hasStatusEffect(xi.effect.PROWESS_CASKET_RATE) then
        prowessCasketsPower = casketProwessEffect:getPower() / 100
    end

    local rand = math.randomFloat(0, 1)
    if rand < utils.clamp(xi.settings.main.CASKET_DROP_RATE + kupowersMMBPower + prowessCasketsPower, 0, 1) then
        return true
    end

    return false
end

-----------------------------------
-- Desc: Sends the message: 'The monster was concealing a treasure chest!' to all in party/alliance
-----------------------------------
local function sendChestDropMessage(player)
    local ID          = zones[player:getZoneID()]
    local dropMessage = ID.text.PLAYER_OBTAINS_TEMP_ITEM + casketInfo.messageOffset.MONSTER_CONCEALED_CHEST
    local party       = {}

    party = player:getAlliance()

    for _, member in pairs(party) do
        if member:getZoneID() == player:getZoneID() then
            member:messageSpecial(dropMessage , 0)
        end
    end
end

-----------------------------------
-- Desc: Despawn a chest and reset its local var's
-----------------------------------
local function removeChest(npc)
    -- Clear the initially queued despawn timer, else it may occur on an unrelated relocated spawn.
    npc:clearTimerQueue()

    npc:setUntargetable(true)
    npc:entityAnimationPacket(xi.animationString.STATUS_DISAPPEAR)

    -- Vars are kept until the entity is gone so the slot can't be reused mid fade out.
    npc:timer(2000, function(despawningNpc)
        despawningNpc:setAnimationSub(0, false)
        despawningNpc:setStatus(xi.status.DISAPPEAR)
        despawningNpc:resetLocalVars()
    end)
end

-----------------------------------
-- Casket Hunter (THF job trait - sql/traits.sql, trait 139)
-----------------------------------
local CASKET_GOLD_BASE    = 5   -- % of caskets that are Gold
local CASKET_BROWN_CHANCE = 15  -- % that are brown (locked), on top of Gold
local CASKET_HUNTER       = 139
local CASKET_HUNTER_RANKS = { { level = 65, bonus = 30 }, { level = 35, bonus = 15 }, { level = 15, bonus = 7 } }
local CASKET_HUNTER_RANGE = 50 -- yalms from the monster

-- Its rank's bonus (% Gold) for one character: from its THF level, main or
-- support (the trait table's levels), if it has the trait at all.
local function casketHunterRank(member)
    if not member:hasTrait(CASKET_HUNTER) then
        return 0
    end

    local level = 0
    if member:getMainJob() == xi.job.THF then
        level = member:getMainLvl()
    elseif member:getSubJob() == xi.job.THF then
        level = member:getSubLvl()
    end

    for _, rank in ipairs(CASKET_HUNTER_RANKS) do
        if level >= rank.level then
            return rank.bonus
        end
    end

    return 0
end

-- The best Casket Hunter bonus among the killer and its party/alliance in the
-- zone, alive and near the fight.
local function casketHunterBonus(player, mob)
    if player == nil or not player:isPC() then
        return 0
    end

    local best = casketHunterRank(player)
    for _, member in pairs(player:getAlliance() or {}) do
        if
            member:getZoneID() == player:getZoneID() and
            not member:isDead() and
            (mob == nil or member:checkDistance(mob) <= CASKET_HUNTER_RANGE)
        then
            best = math.max(best, casketHunterRank(member))
        end
    end

    return best
end

-- The main jobs of the killer and its party/alliance in the zone, near the
-- fight, as a bitmask (bit job-1) - who a Gold casket's gear should suit.
local function partyJobMask(player, mob)
    if player == nil or not player:isPC() then
        return 0
    end

    local mask = bit.lshift(1, player:getMainJob() - 1)
    for _, member in pairs(player:getAlliance() or {}) do
        if
            member:getZoneID() == player:getZoneID() and
            (mob == nil or member:checkDistance(mob) <= CASKET_HUNTER_RANGE)
        then
            mask = bit.bor(mask, bit.lshift(1, member:getMainJob() - 1))
        end
    end

    return mask
end

-----------------------------------
-- Desc: Sets all the base localVar's, type of chest and if locked, sets the random number.
-----------------------------------
local function setCasketData(player, x, y, z, r, npc, partyID, mob, mobLvl)
    -- Early return.
    if npc == nil then
        return
    end

    local chestStyle = 965
    local correctNum = math.randomInt(10, 99)
    local attempts   = math.randomInt(4, 6)

    -- Get casket type.
    local kupowersBonus = 0 -- TODO: Kupowers add a 20% chance.
    local roll          = math.randomInt(1, 100)

    -- Casket Hunter (THF job trait, trait 139: rank I at 15, II at 35, III at
    -- 65 - main or support job, as for any trait): a better chance of Gold.
    -- The best in the killer's party or alliance counts, if they're in the
    -- zone and near the fight. (Not the monster's hate list: the engine clears
    -- that before the DEATH listener runs.)
    local goldChance = CASKET_GOLD_BASE + casketHunterBonus(player, mob)

    -- Gold first, then brown above it - so a better Gold chance doesn't
    -- crowd brown caskets out.
    if roll <= goldChance then
        chestStyle = 969 -- Gold: rare HQ casket
    elseif roll <= goldChance + CASKET_BROWN_CHANCE + kupowersBonus then
        chestStyle = 966 -- Brown locked
    else
        chestStyle = 965 -- Blue
    end

    npc:resetLocalVars()
    npc:setAnimation(0)
    npc:setAnimationSub(4)
    -----------------------------------
    -- Chest data
    -----------------------------------
    npc:setLocalVar('[caskets]PARTYID', partyID)
    npc:setLocalVar('[caskets]ITEMS_SET', 0)
    npc:setLocalVar('[caskets]MOBLVL', mobLvl)
    npc:setLocalVar('[caskets]JOBMASK', partyJobMask(player, mob))

    -- Gold rare casket (locked, HQ loot).
    if chestStyle == 969 then
        npc:setLocalVar('[caskets]ATTEMPTS', attempts)
        npc:setLocalVar('[caskets]CORRECT_NUM', correctNum)
        npc:setLocalVar('[caskets]FAILED_ATEMPTS', 0)
        npc:setLocalVar('[caskets]LOCKED', 1)
        npc:setLocalVar('[caskets]LOOT_TYPE', casketInfo.dropTypes.RARE_ITEM)
        npc:setLocalVar('[caskets]HINTS_TABLE', 1234567)
    -- Brown locked casket.
    elseif chestStyle == 966 then
        npc:setLocalVar('[caskets]ATTEMPTS', attempts)
        npc:setLocalVar('[caskets]CORRECT_NUM', correctNum)
        npc:setLocalVar('[caskets]FAILED_ATEMPTS', 0)
        npc:setLocalVar('[caskets]LOCKED', 1)
        npc:setLocalVar('[caskets]LOOT_TYPE', casketInfo.dropTypes.ITEM)
        npc:setLocalVar('[caskets]HINTS_TABLE', 1234567)
    else
        npc:setLocalVar('[caskets]LOCKED', 0)
        npc:setLocalVar('[caskets]LOOT_TYPE', casketInfo.dropTypes.TEMP)
    end

    npc:setLocalVar('[caskets]SPAWNSTATUS', casketInfo.spawnStatus.SPAWNED_CLOSED)
    npc:setLocalVar('[caskets]SPAWNTIME', GetSystemTime())
    npc:setPos(x, y, z, r)
    npc:setStatus(xi.status.NORMAL)
    npc:setUntargetable(false)
    npc:hideName(false)
    npc:entityAnimationPacket(xi.animationString.STATUS_VISIBLE)
    npc:setModelId(chestStyle)
    sendChestDropMessage(player)
    -----------------------------------
    -- Despawn chest after 3 Mins
    -----------------------------------
    npc:timer(1000 * 60 * 3, function(npcArg)
        removeChest(npcArg)
    end)
end

-----------------------------------
-- Desc: Checks to see if all the items have been removed from the casket then removes it.
-----------------------------------
local function checkItemChestIsEmpty(npc)
    local item1 = npc:getLocalVar('[caskets]ITEM1')
    local item2 = npc:getLocalVar('[caskets]ITEM2')
    local item3 = npc:getLocalVar('[caskets]ITEM3')
    local item4 = npc:getLocalVar('[caskets]ITEM4')

    if item1 == 0 and item2 == 0 and item3 == 0 and item4 == 0 then
        removeChest(npc)
    end
end

-----------------------------------
-- ******Additional Functions******
-----------------------------------

-----------------------------------
-- Desc: Messages sent to all players in a party in the zone
-----------------------------------
local function messageChest(player, messageString, param1, param2, param3, param4, npc)
    local zoneId      = player:getZoneID()
    local ID          = zones[zoneId]
    local baseMessage = ID.text.PLAYER_OBTAINS_TEMP_ITEM
    local msg         = 0

    if messageString == 'UNABLE_TO_OPEN_LOCK' then
        msg = baseMessage + casketInfo.messageOffset.UNABLE_TO_OPEN_LOCK
    elseif messageString == 'OPENED_LOCK' then
        msg = baseMessage + casketInfo.messageOffset.OPENED_LOCK
    elseif messageString == 'PLAYER_OBTAINS_ITEM' then
        msg = ID.text.PLAYER_OBTAINS_ITEM
    elseif messageString == 'PLAYER_OBTAINS_TEMP_ITEM' then
        msg = ID.text.PLAYER_OBTAINS_TEMP_ITEM
    end

    local alliance = player:getAlliance()
    for _, member in pairs(alliance) do
        if member:getZoneID() == player:getZoneID() then
            member:messageName(msg, player, param1, param2, param3, param4, nil)
        end
    end
end

-----------------------------------
-- Desc: Checks attempts and despawns the chest if all attempts have been used up.
-----------------------------------
local function checkRemainingAttempts(player, npc, remaining, correctNumber)
    local zoneId      = player:getZoneID()
    local ID          = zones[zoneId]
    local baseMessage = ID.text.PLAYER_OBTAINS_TEMP_ITEM

    if remaining == 1 then
        player:messageSpecial(baseMessage + casketInfo.messageOffset.CORRECT_NUMBER_WAS, correctNumber, 0, 0, 0, 0)
        messageChest(player, 'UNABLE_TO_OPEN_LOCK', 0, 0, 0, 0, npc)
        -- Gold casket: a failed lock has a chance to spawn a Casket Mimic. Must run
        -- before removeChest wipes the NPC local vars the mimic module reads.
        if xi.caskets.mimic and xi.caskets.mimic.onChestFail then
            xi.caskets.mimic.onChestFail(player, npc)
        end
        removeChest(npc)
    end
end

-----------------------------------
-- Desc: Removes hint so they are not repeated, is no hints left, this enables the message,
--       'You were unable to glean anything from your examination of the lock.'
-----------------------------------
local function removeHint(npc, hintNum)
    local hintVar       = npc:getLocalVar('[caskets]HINTS_TABLE')
    local hintString    = tostring(hintVar)
    local newHintString = ''

    if #hintString > 1 then
        newHintString = hintString:gsub(tostring(hintNum), '')
    else
        newHintString = '0'
    end

    npc:setLocalVar('[caskets]HINTS_TABLE', tonumber(newHintString))
end

-----------------------------------
-- Desc: Sets the items id in a local variable for the casket.
-----------------------------------
local function setItems(npc, item1, item2, item3, item4)
    npc:setLocalVar('[caskets]ITEM1', item1)
    npc:setLocalVar('[caskets]ITEM2', item2)
    npc:setLocalVar('[caskets]ITEM3', item3)
    npc:setLocalVar('[caskets]ITEM4', item4)
    npc:setLocalVar('[caskets]ITEMS_SET', 1)
end

-----------------------------------
-- Desc: Sets the temp items id in a local variable for the casket.
-----------------------------------
local function setTempItems(npc, temp1, temp2, temp3)
    npc:setLocalVar('[caskets]TEMP1', temp1)
    npc:setLocalVar('[caskets]TEMP2', temp2)
    npc:setLocalVar('[caskets]TEMP3', temp3)
    npc:setLocalVar('[caskets]ITEMS_SET', 1)
end

-----------------------------------
-- Grab random drops from zone item or temp tables depending on type of chest
-----------------------------------
-----------------------------------
-- Gold casket gear, capped by monster level
-----------------------------------
-- One global list: every zone's pool (xi.caskets.rarePools) plus
-- xi.caskets.rareGlobal (gear that belongs to no zone), merged. Where a
-- casket drops doesn't matter - only the level of the monster that left it.
local RARE_LEVEL_ABOVE = 5  -- gear up to this many levels over the monster
local RARE_LEVEL_BELOW = 8  -- and down to this many under it

local rareLevels   = {}   -- itemId -> required level (cached)
local rareCombined = nil  -- the global list (built on first use)

local function rareLevel(itemId)
    local level = rareLevels[itemId]
    if level == nil then
        level = GetItemLevelRequirementsByID(itemId) or 0
        rareLevels[itemId] = level
    end

    return level
end

local function combinedRarePool()
    if rareCombined == nil then
        local byId = {}
        local function add(pool)
            for _, entry in ipairs(pool) do
                if entry.itemId and (byId[entry.itemId] == nil or byId[entry.itemId].weight < entry.weight) then
                    byId[entry.itemId] = entry
                end
            end
        end

        for _, zonePool in pairs(xi.caskets.rarePools or {}) do
            add(zonePool)
        end

        add(xi.caskets.rareGlobal or {})

        rareCombined = {}
        for _, entry in pairs(byId) do
            table.insert(rareCombined, entry)
        end
    end

    return rareCombined
end

local function filterPool(pool, minLevel, maxLevel)
    local out = {}
    for _, entry in ipairs(pool) do
        local level = rareLevel(entry.itemId)
        if level >= minLevel and level <= maxLevel then
            table.insert(out, entry)
        end
    end

    return #out > 0 and out or nil
end

-- Gear near the monster's level from the global list, else (a gap in the
-- list) the highest-level gear it may drop at all.
local function rarePoolForLevel(mobLvl)
    local cap      = mobLvl + RARE_LEVEL_ABOVE
    local combined = combinedRarePool()
    local near     = filterPool(combined, mobLvl - RARE_LEVEL_BELOW, cap)
    if near then
        return near
    end

    local best = 0
    for _, entry in ipairs(combined) do
        local level = rareLevel(entry.itemId)
        if level <= cap and level > best then
            best = level
        end
    end

    return best > 0 and filterPool(combined, best - RARE_LEVEL_BELOW, cap) or nil
end

-- Gold casket gear leans to the party that earned it: each piece is drawn
-- from gear one of its jobs can wear GOLD_PARTY_JOB_CHANCE% of the time
-- (when the level band has any), else from the whole band - so a melee
-- party still sees the odd mage piece to sell or pass on.
local GOLD_PARTY_JOB_CHANCE = 75

local rareJobs = {} -- itemId -> job bitmask (cached)

local function rareJobMask(itemId)
    local jobs = rareJobs[itemId]
    if jobs == nil then
        jobs = GetItemJobsByID and GetItemJobsByID(itemId) or 0
        rareJobs[itemId] = jobs
    end

    return jobs
end

local function wearableBy(pool, jobMask)
    if jobMask == 0 or GetItemJobsByID == nil then
        return nil
    end

    local out = {}
    for _, entry in ipairs(pool) do
        if bit.band(rareJobMask(entry.itemId), jobMask) ~= 0 then
            table.insert(out, entry)
        end
    end

    return #out > 0 and out or nil
end

-- Augment tier (casket_augment_tiers) for an item of this level.
local function augmentTierForLevel(level)
    if level == nil or level <= 0 then
        return nil
    end

    if level < 15 then return 1 end
    if level < 30 then return 2 end
    if level < 45 then return 3 end
    if level < 60 then return 4 end
    if level < 70 then return 5 end
    if level < 75 then return 6 end
    return 7
end

local function getDrops(npc, dropType, zoneId)
    if npc:getLocalVar('[caskets]ITEMS_SET') == 1 then
        return
    end

    -----------------------------------
    -- Temp drops
    -----------------------------------
    if dropType == casketInfo.dropTypes.TEMP then
        -- Get item table.
        local tempDrops = xi.casket_loot.casketItems[zoneId].temps
        if casketInfo.splitZones[zoneId] then
            local mobLvl = npc:getLocalVar('[caskets]MOBLVL')
            if mobLvl > 50 then
                tempDrops = xi.casket_loot.casketItems[zoneId].tempsHi
            else
                tempDrops = xi.casket_loot.casketItems[zoneId].tempsLow
            end
        end

        -- Get number of items in casket.
        local randomTable = { 1, 3, 1, 2, 1, 2, 1, 1, 3, 1, 2, 1 }
        local itemCount = utils.randomEntry(randomTable)

        local temps = { 0, 0, 0 }

        -- roll for items
        for i = 1, itemCount do
            temps[i] = xi.itemUtils.pickItemRandom(tempDrops)
        end

        setTempItems(npc, temps[1], temps[2], temps[3])
    -----------------------------------
    -- Item drops
    -----------------------------------
    elseif dropType == casketInfo.dropTypes.ITEM then
        -- Get item table.
        local drops = xi.casket_loot.casketItems[zoneId].items
        if casketInfo.splitZones[zoneId] then
            local mobLvl = npc:getLocalVar('[caskets]MOBLVL')
            if mobLvl > 50 then
                drops = xi.casket_loot.casketItems[zoneId].itemsHi
            else
                drops = xi.casket_loot.casketItems[zoneId].itemsLow
            end
        end

        -- Get number of items in casket.
        local randomTable = { 1, 4, 1, 3, 1, 1, 2, 1, 3, 1, 2, 1 }
        local itemCount = utils.randomEntry(randomTable)

        local items = { 0, 0, 0, 0 }

        -- roll for items and give a chance for a regional item for every dropped item
        for i = 1, itemCount do
            local itemId = xi.itemUtils.pickItemRandom(drops)

            if math.randomInt(1, 100) <= 5 then
                items[1] = utils.randomEntry(xi.casket_loot.casketItems[zoneId].regionalItems)
            else
                items[i] = itemId
            end
        end

        setItems(npc, items[1], items[2], items[3], items[4])
    -----------------------------------
    -- Rare HQ item drops (Gold casket)
    -----------------------------------
    elseif dropType == casketInfo.dropTypes.RARE_ITEM then
        -- Drawn from the global list by the level of the monster that left
        -- it, wherever it is: gear from RARE_LEVEL_BELOW under to
        -- RARE_LEVEL_ABOVE over (a level 52 monster draws lv44-57 HQ gear).
        -- Without a known level, the zone's own pool; failing that, the
        -- zone's regular item pool, so a Gold casket is never empty.
        local mobLvl = npc:getLocalVar('[caskets]MOBLVL')
        local pool
        if mobLvl > 0 then
            pool = rarePoolForLevel(mobLvl)
        else
            pool = xi.caskets.rarePools and xi.caskets.rarePools[zoneId]
        end

        if not pool then
            local zoneItems = xi.casket_loot.casketItems[zoneId]
            if zoneItems then
                if casketInfo.splitZones[zoneId] then
                    pool = mobLvl > 50 and zoneItems.itemsHi or zoneItems.itemsLow
                else
                    pool = zoneItems.items
                end
            end
        end

        if not pool then
            return
        end

        local randomTable = { 1, 2, 1, 1, 2, 1, 1, 2, 1, 1, 1, 2 }
        local itemCount   = utils.randomEntry(randomTable)
        local items       = { 0, 0, 0, 0 }

        local suited = wearableBy(pool, npc:getLocalVar('[caskets]JOBMASK'))
        for i = 1, itemCount do
            if suited and math.randomInt(1, 100) <= GOLD_PARTY_JOB_CHANCE then
                items[i] = xi.itemUtils.pickItemRandom(suited)
            else
                items[i] = xi.itemUtils.pickItemRandom(pool)
            end
        end

        setItems(npc, items[1], items[2], items[3], items[4])

        -- Pre-roll augments now so the preview and the grant always match.
        -- Per-item pool (xi.caskets.augmentPools) overrides the zone tier pool;
        -- augment count comes from sequential tier probability rolls.
        -- Augment tier: the item's level bracket (not the zone's), so a
        -- capped draw also rolls augments for its level.
        local zoneTier = xi.caskets.zoneTier and xi.caskets.zoneTier[zoneId]
        for slot = 1, itemCount do
            local itemId = items[slot]
            if itemId == 0 then
                break
            end

            local itemTier = augmentTierForLevel(GetItemLevelRequirementsByID(itemId)) or zoneTier
            local tierDef  = itemTier and xi.caskets.augmentTiers and xi.caskets.augmentTiers[itemTier]

            local itemPool = xi.caskets.augmentPools and xi.caskets.augmentPools[itemId]
            local augPool  = itemPool or (tierDef and tierDef.pool)
            if augPool and #augPool > 0 then
                local chances = (tierDef and tierDef.augChances) or { 50, 5, 0, 0 }
                local numAugs = 0
                for _, chance in ipairs(chances) do
                    if math.randomInt(1, 100) <= chance then
                        numAugs = numAugs + 1
                    else
                        break
                    end
                end
                numAugs = math.min(numAugs, #augPool)

                if numAugs > 0 then
                    local available = {}
                    for _, aug in ipairs(augPool) do
                        available[#available + 1] = aug
                    end

                    npc:setLocalVar(string.format('[caskets]ITEM%dNUMAUGS', slot), numAugs)
                    for j = 1, numAugs do
                        local idx   = math.randomInt(1, #available)
                        local aug   = available[idx]
                        local value = math.randomInt(aug.min, aug.max)
                        npc:setLocalVar(string.format('[caskets]ITEM%dAUG%dID',  slot, j), aug.id)
                        npc:setLocalVar(string.format('[caskets]ITEM%dAUG%dVAL', slot, j), value)
                        table.remove(available, idx)
                    end
                end
            end
        end
    -----------------------------------
    -- Evolith drops
    -----------------------------------
    elseif dropType == casketInfo.dropTypes.EVOLITH then
        -- local evolith = 2783
        -- NOTE: Not implimented yet and will be incorperated into items once implimented.
        -- this is mainly here as a means of testing before implimentation.
    end
end

-----------------------------------
-- Temp item functions
-----------------------------------

-----------------------------------
-- Desc: Returns an temp items id based on the the local variable i.e. npc:getLocalVariable('TEMP1').
-----------------------------------
local function getTempDrop(npc, tempNum)
    local query = string.format('[caskets]TEMP' ..tempNum.. '')
    local var   = npc:getLocalVar(query)

    if var == nil then
        return 0
    else
        return var
    end
end

-----------------------------------
-- Desc: Checks to see if the casket is empty after a player removes an item, if so, despawns the casket
-----------------------------------
local function checkTempChestIsEmpty(npc)
    local temp1 = npc:getLocalVar('[caskets]TEMP1')
    local temp2 = npc:getLocalVar('[caskets]TEMP2')
    local temp3 = npc:getLocalVar('[caskets]TEMP3')

    if temp1 == 0 and temp2 == 0 and temp3 == 0 then
        removeChest(npc)
    end
end

-----------------------------------
-- Desc: Gives the player the temp item from a casket based on the selection of the csid
-----------------------------------
local function giveTempItem(player, npc, tempNum, subOption)
    local tempQuery   = string.format('[caskets]TEMP' ..tempNum.. '')
    local tempID      = npc:getLocalVar(tempQuery)
    local zoneId      = player:getZoneID()
    local ID          = zones[zoneId]
    local spawnStatus = npc:getLocalVar('[caskets]SPAWNSTATUS')

    if spawnStatus == casketInfo.spawnStatus.DESPAWNED then
        return
    end

    -- 2 = "do not obtain"
    -- 1 = "obtain"
    -- 0 = "None of them"
    if subOption == 2 or subOption == 0 then
        return
    end

    if tempID == 0 then
        player:messageSpecial(ID.text.UNABLE_TO_OBTAIN_ITEM)
        return
    else
        if player:hasItem(tempID, xi.inventoryLocation.TEMPITEMS) then
            return player:messageSpecial(ID.text.ALREADY_POSSESS_TEMP)
        else
            if player:addTempItem(tempID) then
                messageChest(player, 'PLAYER_OBTAINS_TEMP_ITEM', tempID, 0, 0, 0)
                npc:setLocalVar(tempQuery, 0)
                checkTempChestIsEmpty(npc)
            end
        end
    end
end

-----------------------------------
-- Basic item functions
-----------------------------------

-----------------------------------
-- Desc: Returns an items id based on the the local variable i.e. npc:getLocalVariable('ITEM1').
-----------------------------------
local function getChestItem(npc, slot)
    local query = string.format('[caskets]ITEM' ..slot.. '')
    local var   = npc:getLocalVar(query)

    if var == nil then
        return 0
    else
        return var
    end
end

-----------------------------------
-- Desc: Gives the player the item from a casket based on the selection of the csid
-----------------------------------
local function giveItem(player, npc, itemNum, subOption)
    local itemQuery   = string.format('[caskets]ITEM' ..itemNum.. '')
    local itemID      = npc:getLocalVar(itemQuery)
    local zoneId      = player:getZoneID()
    local ID          = zones[zoneId]
    local spawnStatus = npc:getLocalVar('[caskets]SPAWNSTATUS')

    if spawnStatus == casketInfo.spawnStatus.DESPAWNED then
        return
    end

    -- 2 = "do not obtain"
    -- 1 = "obtain"
    -- 0 = "None of them"
    if subOption == 2 or subOption == 0 then
        return
    end

    if itemID == 0 then
        player:messageSpecial(ID.text.UNABLE_TO_OBTAIN_ITEM)
        return
    else
        if player:getFreeSlotsCount() == 0 then
            player:messageSpecial(ID.text.ITEM_CANNOT_BE_OBTAINED, itemID)
            return
        elseif player:getFreeSlotsCount() > 0 then
            if itemID ~= 0 then
                local quantity = 1
                if casketInfo.multipleItems[itemID] then
                    quantity = 33
                end

                if player:addItem(itemID, quantity) then
                    -- TODO is the message supposed to give some indication if quantity > 1?
                    messageChest(player, 'PLAYER_OBTAINS_ITEM', itemID, 0, 0, 0)
                    npc:setLocalVar(itemQuery, 0)
                    checkItemChestIsEmpty(npc)
                end
            end
        end
    end
end

-----------------------------------
-- Desc: Turns a '+1' unit template ('Accuracy+1', 'Acc+1 Atk+1', 'HP+2 per unit',
--       'STR+1 DEX-1 VIT-1') plus a rolled unit count into a readable string:
--       ('Accuracy+7', 'Acc+3 Atk+3', 'HP+10', 'STR+4 DEX-4 VIT-4').
-----------------------------------
local function formatAugLabel(template, value)
    if template == nil then
        return nil
    end
    local out = template:gsub(' per unit', '')
    out = out:gsub('([%+%-])(%d+)', function(sign, n)
        local scaled = tonumber(n) * value
        return (sign == '-') and ('-' .. scaled) or ('+' .. scaled)
    end)
    return out
end

-----------------------------------
-- Desc: Prints the pre-rolled augment info for a Gold Casket to the player, so
--       they can see what each slot holds before choosing one.
-----------------------------------
local function showRareItemContents(player, npc)
    for slot = 1, 4 do
        local itemId  = getChestItem(npc, slot)
        local numAugs = npc:getLocalVar(string.format('[caskets]ITEM%dNUMAUGS', slot))
        if itemId ~= 0 and numAugs and numAugs > 0 then
            local parts = {}
            for j = 1, numAugs do
                local augId    = npc:getLocalVar(string.format('[caskets]ITEM%dAUG%dID',  slot, j))
                local augVal   = npc:getLocalVar(string.format('[caskets]ITEM%dAUG%dVAL', slot, j))
                local template = xi.augments and xi.augments.name and xi.augments.name[augId]
                parts[#parts + 1] = formatAugLabel(template, augVal) or string.format('aug %d +%d', augId, augVal)
            end
            player:printToPlayer(
                string.format('[Gold Casket] Slot %d: %s', slot, table.concat(parts, ', ')),
                xi.msg.channel.SYSTEM_3)
        end
    end
end

-----------------------------------
-- Desc: Gives a rare (HQ) Gold Casket item, applying the augments that were
--       pre-rolled in getDrops() so the grant always matches the preview.
-----------------------------------
local function giveRareItem(player, npc, itemNum, subOption)
    local itemQuery   = string.format('[caskets]ITEM' .. itemNum .. '')
    local itemID      = npc:getLocalVar(itemQuery)
    local zoneId      = player:getZoneID()
    local ID          = zones[zoneId]
    local spawnStatus = npc:getLocalVar('[caskets]SPAWNSTATUS')

    if spawnStatus == casketInfo.spawnStatus.DESPAWNED then
        return
    end

    if subOption == 2 or subOption == 0 then
        return
    end

    if itemID == 0 then
        player:messageSpecial(ID.text.UNABLE_TO_OBTAIN_ITEM)
        return
    end

    if player:getFreeSlotsCount() == 0 then
        player:messageSpecial(ID.text.ITEM_CANNOT_BE_OBTAINED, itemID)
        return
    end

    local numAugs = npc:getLocalVar(string.format('[caskets]ITEM%dNUMAUGS', itemNum))

    if numAugs and numAugs > 0 then
        local augments = {}
        for j = 1, numAugs do
            augments[j] =
            {
                id    = npc:getLocalVar(string.format('[caskets]ITEM%dAUG%dID',  itemNum, j)),
                value = npc:getLocalVar(string.format('[caskets]ITEM%dAUG%dVAL', itemNum, j)) - 1,
            }
        end

        -- Signed with whoever found it (shown on the item, kept through the
        -- augmented bazaar - its "found by"): in the augment data's own
        -- signature field, which the augments leave free.
        if player:addItem({ id = itemID, exdata = { augmentKind = xi.augment.kind.HAS_AUGMENTS, augmentSubKind = xi.augment.subKind.STANDARD, augments = augments, signature = player:getName() } }) then
            messageChest(player, 'PLAYER_OBTAINS_ITEM', itemID, 0, 0, 0)
            npc:setLocalVar(itemQuery, 0)
            checkItemChestIsEmpty(npc)
        end
    elseif player:addItem({ id = itemID, signature = not casketInfo.multipleItems[itemID] and player:getName() or nil }) then
        messageChest(player, 'PLAYER_OBTAINS_ITEM', itemID, 0, 0, 0)
        npc:setLocalVar(itemQuery, 0)
        checkItemChestIsEmpty(npc)
    end
end

-----------------------------------
-- Expose drop-type constants + a loot extractor for the Casket Mimic module.
-----------------------------------
xi.caskets.dropTypes = casketInfo.dropTypes

-- Pulls the pre-rolled item + augment data out of an NPC's local vars into a
-- plain table. Must be called before removeChest() resets the vars.
xi.caskets.extractNpcLoot = function(npc)
    local items = {}
    for slot = 1, 4 do
        local itemId = npc:getLocalVar(string.format('[caskets]ITEM%d', slot))
        if itemId and itemId ~= 0 then
            local numAugs  = npc:getLocalVar(string.format('[caskets]ITEM%dNUMAUGS', slot)) or 0
            local augments = {}
            for j = 1, numAugs do
                augments[j] =
                {
                    id    = npc:getLocalVar(string.format('[caskets]ITEM%dAUG%dID',  slot, j)),
                    value = npc:getLocalVar(string.format('[caskets]ITEM%dAUG%dVAL', slot, j)) - 1,
                }
            end
            items[#items + 1] = { id = itemId, augments = augments }
        end
    end
    return items
end

-----------------------------------
-- World bots and caskets: a chest dropped by a mob a bot (or an all-bot party)
-- killed is opened by that bot. It walks over, and a few seconds later opens
-- it. A locked chest is opened by a SIMULATION of the lock game, not the real
-- casket event (no onTrigger/onEventFinish, no lock messages, no RoE credit):
-- against the chest's own combination and attempt count, the bot spends one
-- attempt on the "between X and Y" hint, then halves the range with each
-- guess. It never uses the other hints or Thief's Tools. It can fail (a
-- failed Gold casket can still turn into a mimic). Whatever is
-- inside goes to the bot: temporary items, items, and Gold casket gear with
-- its augments - Rare/Ex items first, then gear, then the rest. If its bags
-- are full it makes room for the first two by putting kept loot into storage,
-- or tossing cheap junk (Rare/Ex and Auction House gear are never tossed). Chests owed to a party with a real player in it are left to
-- the players.
-----------------------------------
local botOpenDelayMinMs = 4000
local botOpenDelayMaxMs = 9000
local botReachYalms       = 30

local chestNames =
{
    [casketInfo.dropTypes.TEMP]      = 'a treasure casket',
    [casketInfo.dropTypes.ITEM]      = 'a locked treasure casket',
    [casketInfo.dropTypes.RARE_ITEM] = 'a gold treasure casket',
}

-- Loot priority when emptying a chest (lower first). Returns the rank, and
-- whether the item is Rare (only one may be owned).
local botRankRareEx   = 1
local botRankGear     = 2
local botRankOther    = 3
local botTossMaxValue = 100 -- junk worth less than this (gil) may be tossed to make room for gear

local function botLootRank(itemId)
    local item = itemId ~= 0 and GetItemByID(itemId) or nil
    if item == nil then
        return botRankOther, false
    end

    local flags = item:getFlag()
    local rare  = bit.band(flags, xi.itemFlag.RARE) ~= 0
    if rare or bit.band(flags, xi.itemFlag.EXCLUSIVE) ~= 0 then
        return botRankRareEx, rare
    end

    if item:isType(xi.itemType.ARMOR) or item:isType(xi.itemType.WEAPON) then
        return botRankGear, false
    end

    return botRankOther, false
end

-- Simulates the lock game the way a sensible player would play it, against
-- the chest's real combination and attempt count. True if it opened.
local function botPickLock(npc)
    local correct  = npc:getLocalVar('[caskets]CORRECT_NUM')
    local attempts = npc:getLocalVar('[caskets]ATTEMPTS')
    local firstDigit = math.floor(correct / 10)

    -- Examine first: "greater than X and less than Y" (as the hint in onEventFinish).
    local low, high = 10, 99
    if firstDigit == 1 then
        high = 20 + math.randomInt(1, 9)
    elseif firstDigit == 9 then
        low = 80 + math.randomInt(1, 9)
    else
        low  = firstDigit * 10 - 10 + math.randomInt(1, 9)
        high = firstDigit * 10 + 10 + math.randomInt(1, 9)
    end

    -- Then halve the range with each guess.
    for _ = 2, attempts do
        local guess = math.floor((low + high) / 2)
        if guess == correct then
            return true
        elseif guess < correct then
            low = guess + 1
        else
            high = guess - 1
        end
    end

    return false
end

-- Empties an open chest into the bot's bags. Returns the item names taken.
local function botTakeContents(bot, npc, dropType)
    local taken = {}
    local function note(itemId)
        local item = GetItemByID(itemId)
        table.insert(taken, item and xi.worldbots.log.humanName(item:getName()) or tostring(itemId))
    end

    if dropType == casketInfo.dropTypes.TEMP then
        for slot = 1, 3 do
            local itemId = getTempDrop(npc, slot)
            if
                itemId ~= 0 and
                not bot:hasItem(itemId, xi.inventoryLocation.TEMPITEMS) and
                bot:addTempItem(itemId)
            then
                note(itemId)
            end

            npc:setLocalVar('[caskets]TEMP' .. slot, 0)
        end

        return taken
    end

    -- Most wanted first, so a bot short of bag space doesn't fill up on
    -- crystals and leave the gear behind: Rare/Ex items (they can't be bought),
    -- then gear, then everything else - in chest order within each.
    local order = {}
    for slot = 1, 4 do
        local rank, rare = botLootRank(getChestItem(npc, slot))
        table.insert(order, { slot = slot, rank = rank, rare = rare })
    end

    table.sort(order, function(a, b)
        if a.rank ~= b.rank then
            return a.rank < b.rank
        end

        return a.slot < b.slot
    end)

    for _, pick in ipairs(order) do
        local slot   = pick.slot
        local itemId = getChestItem(npc, slot)

        -- Bags full and this one is worth having: put kept loot into storage,
        -- or failing that toss cheap junk (never Rare/Ex or Auction House gear).
        if
            itemId ~= 0 and
            pick.rank <= botRankGear and
            bot:getFreeSlotsCount() == 0
        then
            StowBotKeepers(bot:getID(), 1, false)
            if bot:getFreeSlotsCount() == 0 then
                TossBotJunk(bot:getID(), botTossMaxValue, 1)
            end
        end

        if
            itemId ~= 0 and
            bot:getFreeSlotsCount() > 0 and
            not (pick.rare and bot:hasItem(itemId)) -- can't own two of a Rare item
        then
            local numAugs = npc:getLocalVar(string.format('[caskets]ITEM%dNUMAUGS', slot))
            local added   = false

            if dropType == casketInfo.dropTypes.RARE_ITEM and numAugs > 0 then
                local augments = {}
                for j = 1, numAugs do
                    augments[j] =
                    {
                        id    = npc:getLocalVar(string.format('[caskets]ITEM%dAUG%dID', slot, j)),
                        value = npc:getLocalVar(string.format('[caskets]ITEM%dAUG%dVAL', slot, j)) - 1,
                    }
                end

                -- Signed with the bot that found it (see giveRareItem).
                added = bot:addItem({ id = itemId, exdata = { augmentKind = xi.augment.kind.HAS_AUGMENTS, augmentSubKind = xi.augment.subKind.STANDARD, augments = augments, signature = bot:getName() } })
            elseif dropType == casketInfo.dropTypes.RARE_ITEM and pick.rank <= botRankGear and not casketInfo.multipleItems[itemId] then
                added = bot:addItem({ id = itemId, signature = bot:getName() }) -- (Gold casket gear: signed too)
            else
                added = bot:addItem(itemId, casketInfo.multipleItems[itemId] and 33 or 1)
            end

            if added then
                note(itemId)
            end
        end

        npc:setLocalVar('[caskets]ITEM' .. slot, 0)
    end

    return taken
end

local function botOpenCasket(charId, npc)
    local bot = GetPlayerByID(charId)
    if
        bot == nil or
        bot:isDead() or
        bot:getZoneID() ~= npc:getZoneID() or
        npc:getLocalVar('[caskets]SPAWNSTATUS') ~= casketInfo.spawnStatus.SPAWNED_CLOSED or
        bot:checkDistance(npc) > botReachYalms
    then
        return
    end

    local dropType  = npc:getLocalVar('[caskets]LOOT_TYPE')
    local chestName = chestNames[dropType] or 'a treasure casket'
    local zoneName  = GetBotZoneName(bot:getZoneID())

    getDrops(npc, dropType, bot:getZoneID())

    if npc:getLocalVar('[caskets]LOCKED') ~= 0 then
        if not botPickLock(npc) then
            xi.worldbots.log.event(bot, xi.worldbots.log.DETAIL, 'item', 'casket_failed',
                string.format('%s failed to open %s in %s', bot:getName(), chestName, zoneName),
                { chest = dropType, zone = zoneName })

            if
                dropType == casketInfo.dropTypes.RARE_ITEM and
                xi.caskets.mimic and
                xi.caskets.mimic.onChestFail
            then
                xi.caskets.mimic.onChestFail(bot, npc)
            end

            removeChest(npc)
            return
        end

        npc:setLocalVar('[caskets]LOCKED', 0)
    end

    npc:setAnimationSub(1)
    npc:setLocalVar('[caskets]SPAWNSTATUS', casketInfo.spawnStatus.SPAWNED_OPEN)

    local taken = botTakeContents(bot, npc, dropType)
    local found = #taken > 0 and table.concat(taken, ', ') or 'nothing it could carry'
    local level = dropType == casketInfo.dropTypes.RARE_ITEM and xi.worldbots.log.NOTABLE or xi.worldbots.log.DETAIL

    xi.worldbots.log.event(bot, level, 'item', 'casket',
        string.format('%s opened %s in %s and found %s', bot:getName(), chestName, zoneName, found),
        { chest = dropType, zone = zoneName, items = table.concat(taken, ', ') })

    if xi.worldbots.campaign and xi.worldbots.campaign.onCasketOpened then
        xi.worldbots.campaign.onCasketOpened(bot, dropType) -- a treasure hunt counts it
    end

    npc:timer(3000, function(chest)
        removeChest(chest)
    end)
end

-- A casket just dropped for player's kill: if a bot (or all-bot party) owns
-- it, the bot goes and opens it.
local function botClaimCasket(player, npc)
    local charId = player:getID()
    if not IsBotCharacter(charId) then
        return
    end

    for _, member in ipairs(GetBotParty(charId) or {}) do
        if not member.isBot then
            return -- a real player's party: theirs to open
        end
    end

    local pos = npc:getPos()
    WalkBotTo(charId, pos.x, pos.y, pos.z)
    npc:timer(math.randomInt(botOpenDelayMinMs, botOpenDelayMaxMs), function(chest)
        botOpenCasket(charId, chest)
    end)
end

-----------------------------------
-- Desc: Casket spawn checks, runs through all checks before spawning
-----------------------------------
xi.caskets.spawnCasket = function(player, mob, x, y, z, r)
    local chestId    = getCasketID(mob)
    local npc        = GetNPCByID(chestId)
    local chestOwner = player:getLeaderID()

    if chestId == 0 then
        return
    end

    if dropChance(player) then
        setCasketData(player, x, y, z, r, npc, chestOwner, mob, mob:getMainLvl())
        botClaimCasket(player, npc)
    end
end

-----------------------------------
-- Main public casket functions
-----------------------------------
xi.caskets.onTrigger = function(player, npc)
    -----------------------------------
    -- Basic chest var's
    -----------------------------------
    local chestId           = npc:getID()                             -- ID of the chest
    local dropType          = npc:getLocalVar('[caskets]LOOT_TYPE')   -- Chest Type from casketInfo.dropTypes
    local locked            = npc:getLocalVar('[caskets]LOCKED')      -- enter two-digit combination (10~99).
    local chestOwner        = npc:getLocalVar('[caskets]PARTYID')     -- the id of the party that has rights to the chest.
    local leaderId          = player:getLeaderID()
    --local aumentflag      = 0x0202                                  -- Used for Evoliths (not implemented yet).
    local zone              = npc:getZone()
    -- Get a list of all entities in this zone that have the name 'Treasure_Casket'
    local caskets           = zone:queryEntitiesByName('Treasure_Casket')
    -- Get the ID of the first entry and use that as our base ID to offset against
    local eventBase         = caskets[1]:getID() -- base id of the current chest.
    local lockedEvent       = casketInfo.cs[chestId - eventBase] + 2  -- Chest locked cs's.
    local unlockedEvent     = casketInfo.cs[chestId - eventBase]      -- Chest unlocked cs's.

    -----------------------------------
    -- Locked chest var's
    -----------------------------------
    local attemptsAllowed   = npc:getLocalVar('[caskets]ATTEMPTS')
    local failedAtempts     = npc:getLocalVar('[caskets]FAILED_ATEMPTS')
    local remainingAttempts = attemptsAllowed - failedAtempts

    if leaderId ~= chestOwner then
        return
    end

    getDrops(npc, dropType, player:getZoneID())

    -----------------------------------
    -- Chest Locked
    -----------------------------------
    if locked ~= 0 then
        player:startEvent(lockedEvent, remainingAttempts, 0, 0, 0, 0, 0, 0, 0) -- Start the minigame if locked.
    else
    -----------------------------------
    -- Chest Unlocked
    -----------------------------------
        if npc:getLocalVar('[caskets]SPAWNSTATUS') == casketInfo.spawnStatus.SPAWNED_CLOSED then      -- is the chest shut?, then open it.
            npc:setAnimationSub(1)
            npc:setLocalVar('[caskets]SPAWNSTATUS', casketInfo.spawnStatus.SPAWNED_OPEN)
            -- RoE Timed Record #4019 - Crack Tresure Caskets
            if player:getEminenceProgress(4019) then
                xi.roe.onRecordTrigger(player, 4019)
            end
        end

        if dropType == casketInfo.dropTypes.TEMP then
            player:startEvent(unlockedEvent + 1,
                getTempDrop(npc, 1),
                getTempDrop(npc, 2),
                getTempDrop(npc, 3),
                0, 0, 0, 0, 0)
        elseif dropType == casketInfo.dropTypes.ITEM then
            player:startEvent(unlockedEvent,
                getChestItem(npc, 1),
                getChestItem(npc, 2),
                getChestItem(npc, 3),
                getChestItem(npc, 4),
                0, 0, 0, 0)
        elseif dropType == casketInfo.dropTypes.RARE_ITEM then
            showRareItemContents(player, npc)
            player:startEvent(unlockedEvent,
                getChestItem(npc, 1),
                getChestItem(npc, 2),
                getChestItem(npc, 3),
                getChestItem(npc, 4),
                0, 0, 0, 0)
        end
    end
end

-----------------------------------
-- Retail notes: from wiki
-- Thieves can use tools to gain a free hint, without expending one of their attempts.
-- The only clues that you can obtain via Thief's Tools is a hint that tells you it's between 2 numbers,
-- (e.g. its between 24 and 58) its usually a good idea to start with this clue.
-- Multiple tools may be used, however there is a low rate of success after the first.
-----------------------------------
xi.caskets.onTrade = function(player, npc, trade)
    local zoneId            = player:getZoneID()
    local ID                = zones[zoneId]
    local baseMessage       = ID.text.PLAYER_OBTAINS_TEMP_ITEM
    local locked            = npc:getLocalVar('[caskets]LOCKED')
    local correctNumber     = npc:getLocalVar('[caskets]CORRECT_NUM')
    local chestOwner        = npc:getLocalVar('[caskets]PARTYID')         -- the id of the player, party or alliance that has rights to the chest.
    local leaderId          = player:getLeaderID()

    -- NOTE: The client blocks actions like this while invisible, but it's very easy to inject an action packet to get
    -- around this restriction. Strip invisible to make sure that case is covered.
    player:delStatusEffect(xi.effect.INVISIBLE)

    if leaderId ~= chestOwner then
        return
    end

    if locked == 1 then
        if
            player:getMainJob() == xi.job.THF and
            npcUtil.tradeHasExactly(trade, xi.item.SET_OF_THIEFS_TOOLS)
        then
            local splitNumbers = {}
            local tradeAttempt = math.randomFloat(0, 1)
            local firstAttempt = npc:getLocalVar('[caskets]HINT_TRADE')
            local canGetHint   = false

            for digit in string.gmatch(tostring(correctNumber), '%d') do
                table.insert(splitNumbers, tonumber(digit))
            end

            if firstAttempt == 0 or firstAttempt == nil then
                npc:setLocalVar('[caskets]HINT_TRADE', 1)
                canGetHint = true
            else
                if tradeAttempt < 0.2 then
                    canGetHint = true
                else
                    canGetHint = false
                end
            end

            if canGetHint then
                local highNum = 0
                local lowNum  = 0

                if splitNumbers[1] == 1 then
                    lowNum  = 10
                    highNum = 20 + math.randomInt(1, 9)
                elseif splitNumbers[1] > 1 and splitNumbers[1] < 9 then
                    lowNum  = splitNumbers[1] * 10 - 10 + math.randomInt(1, 9)
                    highNum = splitNumbers[1] * 10 + 10 + math.randomInt(1, 9)
                elseif splitNumbers[1] == 9 then
                    lowNum  = 80 + math.randomInt(1, 9)
                    highNum = 99
                end

                player:messageSpecial(baseMessage + casketInfo.messageOffset.COMBINATION_GREATER_LESS, lowNum, highNum, 0, 0)
            else
                player:messageSpecial(baseMessage + casketInfo.messageOffset.UNABLE_TO_GET_HINT, 0, 0, 0, 0)
            end

            player:confirmTrade()
        end
    end
end

xi.caskets.onEventFinish = function(player, csid, option, npc)
    local zoneId = player:getZoneID()
    local ID = zones[zoneId]
    local baseMessage = ID.text.PLAYER_OBTAINS_TEMP_ITEM
    -----------------------------------
    -- Basic chest var's
    -----------------------------------
    local chestObj          = player:getEventTarget()
    local spawnStatus       = chestObj:getLocalVar('[caskets]SPAWNSTATUS')
    local locked            = chestObj:getLocalVar('[caskets]LOCKED')
    local dropType          = chestObj:getLocalVar('[caskets]LOOT_TYPE')
    local lockedChoice      = bit.lshift(1, option -1)
    local inputNumber       = bit.rshift(option, 16)

    -----------------------------------
    -- Chest Locked var's
    -----------------------------------
    local correctNumber     = chestObj:getLocalVar('[caskets]CORRECT_NUM')
    local attemptsAllowed   = chestObj:getLocalVar('[caskets]ATTEMPTS')
    local failedAtempts     = chestObj:getLocalVar('[caskets]FAILED_ATEMPTS')
    local remainingAttempts = attemptsAllowed - failedAtempts

    -----------------------------------
    -- Minigame
    -----------------------------------
    local splitNumbers   = {}
    local hintsVar       = chestObj:getLocalVar('[caskets]HINTS_TABLE')
    local availableHints = {}

    if hintsVar ~= 0 then
        for hint in string.gmatch(tostring(hintsVar), '%d') do
            table.insert(availableHints, hint)
        end
    end

    for digit in string.gmatch(tostring(correctNumber), '%d') do
        table.insert(splitNumbers, tonumber(digit))
    end

    if locked == 1 then
        if option > 0 and spawnStatus ~= casketInfo.spawnStatus.SPAWNED_CLOSED then -- prevent minigame from working if chest is opened.
            return
        end

        -----------------------------------
        -- Hints
        -----------------------------------
        if lockedChoice == 2 then -- Examine chest
            if option == 258 then
                local randText = tonumber(availableHints[math.randomInt(1, #availableHints)])

                if randText == 0 or randText == nil then
                    player:messageSpecial(baseMessage + casketInfo.messageOffset.UNABLE_TO_GET_HINT, 0, 0, 0, 0)
                    return
                elseif randText <= 2 then
                    local oddEventParam = splitNumbers[randText] % 2
                    local messageId     = baseMessage + casketInfo.messageOffset.HUNCH_SECOND_EVEN_ODD - (randText - 2)

                    player:messageSpecial(messageId, oddEventParam, 0, 0, 0)
                    chestObj:setLocalVar('[caskets]FAILED_ATEMPTS', failedAtempts + 1)
                elseif randText <= 4 then
                    -- NOTE: Second digit ID is one lower than First Digit ID, but our randText is opposite that.  If randText == 3, then
                    -- we expect it to be the FIRST_DIGIT_IS message.  Therefore, the below function intends to add 1 to second digit
                    -- if it is the first.

                    local splitIndex = randText - 2
                    local messageId = baseMessage + casketInfo.messageOffset.SECOND_DIGIT_IS - (splitIndex - 2)

                    if splitNumbers[splitIndex] <= 6 then
                        player:messageSpecial(messageId,
                            splitNumbers[splitIndex],
                            splitNumbers[splitIndex] + 1,
                            splitNumbers[splitIndex] + 2, 0)
                    elseif splitNumbers[splitIndex] == 9 then
                        player:messageSpecial(messageId,
                            splitNumbers[splitIndex] - 2,
                            splitNumbers[splitIndex] - 1,
                            splitNumbers[splitIndex], 0)
                    else
                        player:messageSpecial(messageId,
                            splitNumbers[splitIndex] - 1,
                            splitNumbers[splitIndex],
                            splitNumbers[splitIndex] + 1, 0)
                    end

                    chestObj:setLocalVar('[caskets]FAILED_ATEMPTS', failedAtempts + 1)
                elseif randText <= 6 then
                    local splitIndex = randText - 4

                    player:messageSpecial(baseMessage + casketInfo.messageOffset.ONE_OF_TWO_DIGITS_IS, splitNumbers[splitIndex], 0, 0, 0)
                    chestObj:setLocalVar('[caskets]FAILED_ATEMPTS', failedAtempts + 1)
                elseif randText == 7 then
                    local highNum = 0
                    local lowNum  = 0

                    if splitNumbers[1] == 1 then
                        lowNum  = 10
                        highNum = 20 + math.randomInt(1, 9)
                    elseif splitNumbers[1] == 9 then
                        lowNum  = 80 + math.randomInt(1, 9)
                        highNum = 99
                    else
                        lowNum  = splitNumbers[1] * 10 - 10 + math.randomInt(1, 9)
                        highNum = splitNumbers[1] * 10 + 10 + math.randomInt(1, 9)
                    end

                    player:messageSpecial(baseMessage + casketInfo.messageOffset.COMBINATION_GREATER_LESS, lowNum, highNum, 0, 0)
                    chestObj:setLocalVar('[caskets]FAILED_ATEMPTS', failedAtempts + 1)
                else
                    player:messageSpecial(baseMessage + casketInfo.messageOffset.UNABLE_TO_GET_HINT, 0, 0, 0, 0)
                end

                checkRemainingAttempts(player, chestObj, remainingAttempts, correctNumber)
                removeHint(chestObj, randText)
            end

        -----------------------------------
        -- Inputs
        -----------------------------------
        elseif lockedChoice == 1 then -- Input a number
            if inputNumber > 9 and inputNumber < 100 then
                if locked == 0 then
                    player:messageSpecial(baseMessage + casketInfo.messageOffset.NO_COMBINATION, 0, 0, 0, 0)
                elseif inputNumber == correctNumber then
                    messageChest(player, 'OPENED_LOCK', 0 , 0, 0, 0, chestObj)
                    chestObj:setLocalVar('[caskets]LOCKED', 0)

                    if chestObj:getLocalVar('[caskets]SPAWNSTATUS') == casketInfo.spawnStatus.SPAWNED_CLOSED then  -- is the chest shut?, then open it.
                        chestObj:setAnimationSub(1)
                        chestObj:setLocalVar('[caskets]SPAWNSTATUS', casketInfo.spawnStatus.SPAWNED_OPEN)

                        -- RoE Timed Record #4019 - Crack Tresure Caskets (Progress is verified in onRecordTrigger function)
                        xi.roe.onRecordTrigger(player, 4019)
                    end
                else
                    local isGreater = inputNumber > correctNumber and 1 or 0

                    player:messageSpecial(baseMessage + casketInfo.messageOffset.HUNCH_GREATER_LESS, inputNumber, isGreater, 0, 0, 0)
                    chestObj:setLocalVar('[caskets]FAILED_ATEMPTS', failedAtempts + 1)
                    checkRemainingAttempts(player, chestObj, remainingAttempts, correctNumber)
                end
            end
        end

    elseif locked == 0 then
        local itemPos   = bit.band(option, 0x7)
        local subOption = bit.band(bit.rshift(option, 16), 0x3) -- 2 bit mask

        if dropType == casketInfo.dropTypes.TEMP then
            giveTempItem(player, chestObj, itemPos, subOption)
        elseif dropType == casketInfo.dropTypes.ITEM then
            giveItem(player, chestObj, itemPos, subOption)
        elseif dropType == casketInfo.dropTypes.RARE_ITEM then
            giveRareItem(player, chestObj, itemPos, subOption)
        end
    end
end
