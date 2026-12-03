-----------------------------------
-- xi.worldbots.hnmRespawn - HNM respawn times, set per HNM in HNM_RESPAWN
-- below (seconds, a range picked in 30-minute steps). An HNM that isn't
-- listed keeps its own script's time. (Here, not in settings: the settings
-- files are read by the C++ side too, which takes plain values only.)
--
-- (2026-11-27: "cut the respawn time of certain HNMs, KA to 4 hours for
-- example to allow all HNMLS' to run their own events" - with linkshells
-- raiding at their own hours, every one gets its chances.)
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}

local H = 3600
-- (first pass 2026-11-27 - adjusted at an audit if some go unhunted)
local HNM_RESPAWN =
{
    King_Arthro      = { 3.5 * H, 4.5 * H },   -- retail 21-24h
    Fafnir           = { 6 * H, 8 * H },       -- (custom_hnm_system: the NQ land kings)
    Behemoth         = { 6 * H, 8 * H },
    Adamantoise      = { 6 * H, 8 * H },
    Serket           = { 6 * H, 8 * H },
    Guivre           = { 6 * H, 8 * H },
    King_Vinegarroon = { 6 * H, 8 * H },       -- (and its weather)
    Cerberus         = { 8 * H, 12 * H },      -- retail 2-3 days
    Khimaira         = { 8 * H, 12 * H },
    Hydra            = { 8 * H, 12 * H },
    Vrtra            = { 12 * H, 24 * H },     -- retail 3-5 days
    Tiamat           = { 12 * H, 24 * H },
    Jormungand       = { 12 * H, 24 * H },
}

function xi.worldbots.hnmRespawn(name, default)
    local r = HNM_RESPAWN[name]
    if type(r) ~= 'table' or type(r[1]) ~= 'number' then
        return default
    end

    local lo, hi = r[1], r[2] or r[1]
    local steps  = math.max(0, math.floor((hi - lo) / 1800))
    return lo + math.random(0, steps) * 1800
end

return xi.worldbots.hnmRespawn
