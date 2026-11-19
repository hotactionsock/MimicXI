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
local SHOOTER_AMMO     = 99   -- ammo a shooter keeps
local PULLER_AMMO      = 12   -- ...and anyone else with a ranged weapon
local SHOOTER_LOW      = 20   -- a shooter below this goes shopping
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

-- A shooter's main attack. True if it fired.
function ranged.shoot(bot, charId, state, now)
    if not ranged.isShooter(bot) or not ranged.info(charId, state, now).canShoot then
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

    local quantity = math.min(want - have, math.floor(money / pick.price))
    if quantity <= 0 or not BuyBotShopItem(charId, pick.index, quantity) then
        return 0
    end

    ranged.forget(state)
    return 1
end

return ranged
