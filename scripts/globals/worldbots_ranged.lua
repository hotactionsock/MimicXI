-----------------------------------
-- xi.worldbots.ranged - ranged attacks for world bots.
--
-- The engine picks each bot's best ranged set-up during gear upkeep (a bow,
-- crossbow or gun with ammo that fits, a thrown weapon, or thrown ammo on its
-- own - botinventory.cpp equipRanged) for any job with the skill. Then:
--   * Shooters (RNG, COR) fight with it: they stand off at STANDOFF_YALMS and
--     fire whenever they can (/ra - the engine paces it by the weapon's
--     delay), use their bow or gun's weapon skills, and keep a stock of ammo.
--   * Everyone else carrying a ranged weapon fires one opening shot at a mob
--     it's closing in on - a pull, as players do - and keeps a little ammo
--     for it.
-- Ammo comes from the vendors on a shopping trip (worldbots_shop.lua); a
-- shooter running low goes shopping straight away.
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.ranged = xi.worldbots.ranged or {}

local ranged = xi.worldbots.ranged

local STANDOFF_YALMS   = 12   -- shooters fight from here
local OPENER_MIN_YALMS = 7    -- an opening shot only from further than this...
local OPENER_WINDOW    = 4    -- ...in the first seconds of a fight
local SHOOTER_AMMO     = 198  -- ammo a shooter keeps (two stacks - a Ranger empties one in a few fights)
local PULLER_AMMO      = 36   -- ...and anyone else with a ranged weapon (a wyrm's flight is two minutes of it)
local SHOOTER_LOW      = 40   -- a shooter below this goes shopping
local INFO_SEC         = 5    -- re-read the set-up this often

local SHOOTER_JOBS = { [xi.job.RNG] = true, [xi.job.COR] = true }

-- Its ranged set-up (GetBotRanged), cached for INFO_SEC.
function ranged.info(charId, state, now)
    if GetBotRanged == nil then
        return { canShoot = false, ammoCount = 0 }
    end

    local r = state.ranged
    if r == nil or now >= r.readAt then
        r = GetBotRanged(charId)
        r.readAt = now + INFO_SEC
        state.ranged = r
    end
    return r
end

function ranged.forget(state)
    state.ranged = nil
end

function ranged.isShooter(bot)
    return SHOOTER_JOBS[bot:getMainJob()] == true
end

-- In the air, out of reach of melee (ALL_MISS: every swing and physical
-- weapon skill misses - Ouryu, Tiamat, Jormungand in flight). Arrows,
-- bullets, throwing and magic still land, and they bring it down sooner
-- (Ouryu lands after 1000 damage or two minutes). 2026-12-06: "they need
-- to bring other damage - ranged or magic etc".
function ranged.airborne(mob)
    return mob ~= nil and not mob:isDead() and mob:hasStatusEffect(xi.effect.ALL_MISS)
end

-- The ones that take to the air, by name (what's known before the fight).
ranged.FLIERS = { Ouryu = true, Tiamat = true, Jormungand = true, Wyrm = true }

-- A battlefield whose monsters include a flier?
function ranged.fliesIn(content)
    for _, group in ipairs(content and content.groups or {}) do
        for _, area in ipairs(group.mobIds or {}) do
            local id  = type(area) == 'table' and area[1] or area -- (some list the ids straight)
            local mob = type(id) == 'number' and GetMobByID(id) or nil
            local name = mob and mob:getName() or ''
            for flier in pairs(ranged.FLIERS) do
                if string.sub(name, 1, #flier) == flier then
                    return true -- (Ouryu, Ouryu_bv2...)
                end
            end
        end
    end
    return false
end

-- Deals its damage from range (a nuker or a shooter)?
local RANGED_DEALERS = { [xi.job.BLM] = true, [xi.job.RDM] = true, [xi.job.SCH] = true, [xi.job.RNG] = true,
                         [xi.job.COR] = true, [xi.job.SMN] = true, [xi.job.GEO] = true }
function ranged.rangedDealer(bot)
    return bot ~= nil and RANGED_DEALERS[bot:getMainJob()] == true
end

-- How far a shooter stands off (nil = not a shooter, or nothing to shoot).
function ranged.standoff(bot, charId, state, now)
    if ranged.isShooter(bot) and ranged.info(charId, state, now).canShoot then
        return STANDOFF_YALMS
    end
    return nil
end

-- At the start of a fight: one shot from range at the mob it's closing in on.
-- True if it fired.
function ranged.opener(bot, charId, state, now)
    local foe = bot:getTarget()
    if foe == nil or ranged.isShooter(bot) then
        return false
    end

    local id = foe:getID()
    if state.openerShot == id or now - (state.engagedAt or now) > OPENER_WINDOW then
        return false
    end

    state.openerShot = id
    if bot:checkDistance(foe) < OPENER_MIN_YALMS or not ranged.info(charId, state, now).canShoot then
        return false
    end

    if UseBotRangedAttack(charId, 0) then
        ranged.forget(state) -- one less round of ammo
        return true
    end
    return false
end

-- A shooter's main attack - anyone's, with the target in the air. True if it fired.
function ranged.shoot(bot, charId, state, now)
    if not (ranged.isShooter(bot) or ranged.airborne(bot:getTarget())) or not ranged.info(charId, state, now).canShoot then
        return false
    end

    -- A boss fight: not while it's close to taking hate from the tank
    -- (worldbots_strategy.lua - as for weapon skills).
    if xi.worldbots.strategy and not xi.worldbots.strategy.mayWeaponskill(bot, charId, now) then
        return false
    end

    if UseBotRangedAttack(charId, 0) then
        ranged.forget(state)
        return true
    end
    return false
end

-- How much ammo it wants to hold, and how much it has.
function ranged.ammoWanted(bot, charId, state, now)
    local r = ranged.info(charId, state, now)
    -- A shooter with a bow or gun in its bags but nothing in hand (the engine
    -- only puts one on with ammo): it goes on now, so the ammo can be bought.
    if r.rangedId == 0 and ranged.isShooter(bot) and xi.worldbots.gear and xi.worldbots.gear.readyRanged and
        xi.worldbots.gear.readyRanged(bot, charId)
    then
        ranged.forget(state)
        r = ranged.info(charId, state, now)
    end
    if r.rangedId == 0 and r.ammoId == 0 then
        return 0, 0
    end
    if r.rangedId ~= 0 and not r.needsAmmo then
        return 0, 0 -- a thrown weapon
    end
    return ranged.isShooter(bot) and SHOOTER_AMMO or PULLER_AMMO, r.ammoCount or 0
end

-- A shooter that's nearly out: worth a shopping trip now.
function ranged.lowOnAmmo(bot, charId, state, now)
    if not ranged.isShooter(bot) then
        return false
    end
    local want, have = ranged.ammoWanted(bot, charId, state, now)
    return want > 0 and have < SHOOTER_LOW
end

-- At a shop: tops up its ammo from the stock on offer (items from
-- BrowseBotShop), within money. The kind it already fires if it's sold
-- here, else the dearest kind that fits (the better arrows cost more).
-- Returns how many purchases it made.
function ranged.buyAmmo(bot, charId, state, now, items, money)
    if IsBotAmmoFor == nil then
        return 0
    end

    local want, have = ranged.ammoWanted(bot, charId, state, now)
    if want == 0 or have >= want then
        return 0
    end

    local current = ranged.info(charId, state, now).ammoId
    local pick = nil
    for _, item in ipairs(items) do
        if item.price > 0 and IsBotAmmoFor(charId, item.itemId) then
            if item.itemId == current then
                pick = item
                break
            end
            if pick == nil or item.price > pick.price then
                pick = item
            end
        end
    end

    if pick == nil then
        return 0
    end

    -- A stack at a time (99 is the most one purchase can be).
    local bought = 0
    while have < want do
        local quantity = math.min(want - have, 99, math.floor(money / pick.price))
        if quantity <= 0 or not BuyBotShopItem(charId, pick.index, quantity) then
            break
        end
        have   = have + quantity
        money  = money - quantity * pick.price
        bought = bought + 1
    end
    if bought == 0 then
        return 0
    end

    ranged.forget(state)
    return bought
end

return ranged
