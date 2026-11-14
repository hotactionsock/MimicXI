-----------------------------------
-- FATE Zone: Al'Taieu
-- Zone ID: 33
-- Region pool: SKY_SEA_HIGHEND
-- Level range: 65-75
-- Loot rates are out of 1000:
--   240=24%, 150=15%, 100=10%, 50=5%, 10=1%
-----------------------------------
xi        = xi        or {}
xi.fate   = xi.fate   or {}
xi.fate.zones = xi.fate.zones or {}

xi.fate.zones[xi.zone.ALTAIEU] =
{
    zoneName    = "AlTaieu",
    spawnChance = 0.15,
    minCooldown = 600,
    region      = "SKY_SEA_HIGHEND",

    events =
    {
        -----------------------------------
        -- Phuabo Emergence
        -- Phuabo and Xzomit erupt from the
        -- crystalline sea in coordinated
        -- waves, assailing the sky platforms
        -- with relentless fury.
        -----------------------------------
        {
            id          = "AT_PHUABO_01",
            name        = "Phuabo Emergence",
            level       = 70,
            duration    = 600,
            chainOnly   = false,
            progressVal = 1,
            mapPos = "F-12",

            objective = { type = "kill", count = 8 },

            area = { -294.515, 0.000, -590.500, 75 },

            entryPos = { -294.515, 0.000, -590.500, 35 }, -- !pos -294.515 0.000 -590.500 33

            mobs =
            {
                {
                    templateName = "Omphuabo",
                    name        = string.char(0xA6) .. "Taieu Phuabo",
                    count       = 5,
                    animationSub = 6,  -- surfaced pose; Omphuabo's mixin (hides at 5) isn't applied to FATE mobs
                    spawnPoints =
                    {
                        { -352.389, 0.000, -544.676, 48 }, -- !pos -352.389 0.000 -544.676 33
                        { -320.608, 0.000, -531.386, 202 }, -- !pos -320.608 0.000 -531.386 33
                        { -318.454, 0.000, -563.310, 170 }, -- !pos -318.454 0.000 -563.310 33
                        { -267.877, 0.000, -520.761, 227 }, -- !pos -267.877 0.000 -520.761 33
                        { -260.540, 0.000, -539.533, 185 }, -- !pos -260.540 0.000 -539.533 33
                    },
                },
                {
                    templateName = "Omxzomit_2978",
                    name        = string.char(0xA6) .. "Taieu Xzomit",
                    count       = 3,
                    spawnPoints =
                    {
                        { -310.920, 0.000, -557.840, 227 }, -- !pos -310.920 0.000 -557.840 33
                        { -302.969, 0.000, -662.871, 242 }, -- !pos -302.969 0.000 -662.871 33
                        { -306.342, 0.000, -656.843, 248 }, -- !pos -306.342 0.000 -656.843 33
                    },
                },
            },

            rewards =
            {
                victory =
                {
                    gold   = { exp = 5000 },
                    silver = { exp = 2500 },
                    bronze = { exp = 1250 },
                },
                fail =
                {
                    gold   = { exp = 1250 },
                    silver = { exp = 625  },
                    bronze = { exp = 310  },
                },
            },

            loot =
            {
                victory =
                {
                    guaranteed = {},
                    bronze = { { xi.item.ANGEL_SKIN, 150 } },
                    silver = { { xi.item.ANGEL_SKIN, 240 }, { xi.item.CHUNK_OF_MYTHRIL_ORE, 100 } },
                    gold   = { { xi.item.ANGEL_SKIN, 240 }, { xi.item.CHUNK_OF_MYTHRIL_ORE, 150 }, { xi.item.BONE_CHIP, 100 } },
                },
                fail =
                {
                    guaranteed = {},
                    bronze = {},
                    silver = { { xi.item.ANGEL_SKIN, 50 } },
                    gold   = { { xi.item.ANGEL_SKIN, 100 }, { xi.item.CHUNK_OF_MYTHRIL_ORE, 50 } },
                },
            },
        },

        -----------------------------------
        -- The Ix'aern Arbiter
        -- An Ix'aern of terrible power
        -- descends from the upper tiers of
        -- Al'Taieu to pass judgement on
        -- all who dare set foot below.
        -----------------------------------
        {
            id          = "AT_BOSS_01",
            name        = "The Ix'aern Arbiter",
            level       = 75,
            duration    = 900,
            chainOnly   = false,
            isBoss      = true,
            minCooldown = 5400,
            progressVal = 2,
            mapPos = "D-9",

            objective = { type = "kill", count = 1 },

            bossWarnings =
            {
                "The crystalline sea of Al'Taieu resonates with a singular, piercing tone...",
                "A radiant figure descends from the upper tiers - an Ix'aern approaches...",
            },

            onMobEngage = function(mob, target, zoneID, eventIdx)
                if not target:isPC() then return end
                local entries = xi.fate.mobEntities[zoneID] and xi.fate.mobEntities[zoneID][eventIdx]
                if not entries then return end
                for _, entry in ipairs(entries) do
                    if entry.entity:getID() == mob:getID() and entry.isBoss then
                        for _, other in ipairs(entries) do
                            if not other.isBoss and other.entity:isSpawned() then
                                other.entity:updateClaim(target)
                                other.entity:addEnmity(target, 2, 1000)
                            end
                        end
                        return
                    end
                end
            end,

            area = { -633.446, -0.943, -33.277, 88 },

            entryPos = { -617.455, 0.000, -58.956, 32 }, -- !pos -617.455 0.000 -58.956 33

            mobs =
            {
                {
                    -- No Ix'aern template locally; Jailer of Justice fits the
                    -- "descends to pass judgement" flavour text directly.
                    templateName = "Jailer_of_Justice",
                    name         = string.char(0xA6) .. "Ix'aern Judge",
                    count        = 1,
                    isBoss       = true,
                    hpMultiplier = 8,
                    size         = 3,
                    spawnPoints  =
                    {
                        { -633.446, -0.943, -33.277, 50 }, -- !pos -633.446 -0.943 -33.277 33
                    },
                },
                {
                    templateName = "Omphuabo",
                    name        = string.char(0xA6) .. "Taieu Zphar",
                    count       = 4,
                    noCount     = true,
                    animationSub = 6,  -- surfaced pose; Omphuabo's mixin (hides at 5) isn't applied to FATE mobs
                    spawnPoints =
                    {
                        { -613.529, -0.943, 23.445, 156 }, -- !pos -613.529 -0.943 23.445 33
                        { -706.097, -0.943, -47.448, 69 }, -- !pos -706.097 -0.943 -47.448 33
                        { -648.889, -0.943, 6.518, 62 }, -- !pos -648.889 -0.943 6.518 33
                        { -638.329, -0.943, -108.582, 126 }, -- !pos -638.329 -0.943 -108.582 33
                    },
                },
            },

            rewards =
            {
                victory =
                {
                    gold   = { exp = 10000 },
                    silver = { exp = 5000  },
                    bronze = { exp = 2500  },
                },
                fail =
                {
                    gold   = { exp = 2500 },
                    silver = { exp = 1250 },
                    bronze = { exp = 625  },
                },
            },

            loot =
            {
                victory =
                {
                    guaranteed = { xi.item.ANGEL_SKIN },
                    bronze = { { xi.item.ANGEL_SKIN, 240 }, { xi.item.CHUNK_OF_MYTHRIL_ORE, 150 } },
                    silver = { { xi.item.ANGEL_SKIN, 240 }, { xi.item.CHUNK_OF_MYTHRIL_ORE, 240 }, { xi.item.BONE_CHIP, 150 } },
                    gold   = { { xi.item.ANGEL_SKIN, 240 }, { xi.item.CHUNK_OF_MYTHRIL_ORE, 240 }, { xi.item.BONE_CHIP, 150 }, { xi.item.STARWEAVERS_ROBE, 100 } },
                },
                fail =
                {
                    guaranteed = {},
                    bronze = {},
                    silver = { { xi.item.ANGEL_SKIN, 50 } },
                    gold   = { { xi.item.ANGEL_SKIN, 100 }, { xi.item.CHUNK_OF_MYTHRIL_ORE, 50 } },
                },
            },
        },
    },
}
