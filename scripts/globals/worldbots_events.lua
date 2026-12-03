-----------------------------------
-- xi.worldbots.events - modular seasonal / weekly mini world events.
--
-- Gives each week/season a distinct flavor by gently nudging bot priorities
-- (Sky farming, ENMs, Crafting/Commissions, King HNMs, Dynamis AF2) and
-- publishing the active event to cache/world_event.json for the website.
--
-- Control via server variable WB_WORLD_EVENT:
--   0  = auto-rotate weekly across CATALOG (default)
--   1..N = pin a specific event index from CATALOG
--  -1  = disable mini world events
-- Optional WB_SEASON = season number (default 1).
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}
xi.worldbots.events = xi.worldbots.events or {}

local events = xi.worldbots.events

local WEEK_SEC = 7 * 86400

events.CATALOG =
{
    {
        id    = 1,
        key   = 'sky_surge',
        name  = 'Sky Surge',
        badge = 'Tu\'Lia Focus',
        desc  = 'Linkshells rally for Sky pop farming, the Four Gods, and Kirin.',
        mods  = { skyBonus = 18, skyFarmChance = 0.75 },
    },
    {
        id    = 2,
        key   = 'enm_rush',
        name  = 'Promyvion & ENM Rush',
        badge = 'Battlefield Bonus',
        desc  = 'Adventurers band together for 5-day ENMs, merits, and Venessa rewards.',
        mods  = { enmMult = 1.6 },
    },
    {
        id    = 3,
        key   = 'crafter_boom',
        name  = 'Artisan Guild Rush',
        badge = 'Economy Focus',
        desc  = 'Crafters work overtime on commissions, Cursed Gear, and raid supplies.',
        mods  = { raidSupplyChance = 0.65 },
    },
    {
        id    = 4,
        key   = 'hnm_frenzy',
        name  = 'King HNM & Sea Frenzy',
        badge = 'Rivalry Surge',
        desc  = 'Endgame shells race for Fafnir, Behemoth, Adamantoise, and Sea Jailers.',
        mods  = { hnmBonus = 20 },
    },
    {
        id    = 5,
        key   = 'dynamis_week',
        name  = 'Dynamis & Relic Drive',
        badge = 'AF2 Focus',
        desc  = 'Alliances push into Dynamis cities, Beaucedine, and Xarcabard for Relic AF2.',
        mods  = { dynaBonus = 18 },
    },
    {
        id    = 6,
        key   = 'conquest_push',
        name  = 'Conquest & Merit Push',
        badge = 'Nation Pride',
        desc  = 'San d\'Oria, Bastok, and Windurst rally for field camps, merit parties, and regional control.',
        mods  = { meritBias = 1.5 },
    },
}

local function escapeJson(s)
    return tostring(s or ''):gsub('\\', '\\\\'):gsub('"', '\\"'):gsub('\n', '\\n')
end

function events.active(now)
    now = now or GetSystemTime()
    local pin = GetServerVariable and GetServerVariable('WB_WORLD_EVENT') or 0
    if pin < 0 then
        return nil, 0
    end
    local n = #events.CATALOG
    if n == 0 then
        return nil, 0
    end
    local idx
    local endsAt = 0
    if pin >= 1 and pin <= n then
        idx = pin
    else
        local week = math.floor(now / WEEK_SEC)
        idx = (week % n) + 1
        endsAt = (week + 1) * WEEK_SEC
    end
    return events.CATALOG[idx], endsAt
end

function events.mod(key, defaultVal)
    local ev = events.active()
    if ev and ev.mods and ev.mods[key] ~= nil then
        return ev.mods[key]
    end
    return defaultVal
end

local lastWriteAt = 0
function events.tick(now)
    now = now or GetSystemTime()
    if now < lastWriteAt + 60 then
        return
    end
    lastWriteAt = now
    local ev, endsAt = events.active(now)
    local season = GetServerVariable and GetServerVariable('WB_SEASON') or 0
    if season <= 0 then
        season = 1
    end
    local payload
    if ev then
        payload = string.format(
            '{"ts":%d,"season":%d,"ends_at":%d,"event":{"id":%d,"key":"%s","name":"%s","badge":"%s","desc":"%s"}}',
            now, season, endsAt, ev.id, escapeJson(ev.key), escapeJson(ev.name), escapeJson(ev.badge), escapeJson(ev.desc)
        )
    else
        payload = string.format('{"ts":%d,"season":%d,"ends_at":0,"event":null}', now, season)
    end
    local f = io.open('cache/world_event.json', 'w')
    if f then
        f:write(payload)
        f:close()
    end
end

return events
