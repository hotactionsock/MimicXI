-----------------------------------
-- FATE Zone: Konschtat Highlands
-- Zone ID: 108
-- Region pool: STARTER_ZULKHEIM
-- Level range: 18-30
-- Loot rates are out of 1000:
--   240=24%, 150=15%, 100=10%, 50=5%, 10=1%
-----------------------------------
xi        = xi        or {}
xi.fate   = xi.fate   or {}
xi.fate.zones = xi.fate.zones or {}

xi.fate.zones[xi.zone.KONSCHTAT_HIGHLANDS] =
{
    zoneName    = "Konschtat_Highlands",
    spawnChance = 0.15,
    minCooldown = 600,
    region      = "STARTER_ZULKHEIM",

    events =
    {
        -----------------------------------
        -- Crawler Infestation
        -- Crawlers and Dew Gliders pour
        -- from the highland moors, stripping
        -- vegetation and attacking anything
        -- that crosses their path.
        -----------------------------------
        {
            id          = "KH_CRAWLER_01",
            name        = "Acting Sheepish",
            level       = 15,
            duration    = 600,
            chainOnly   = false,
            chainOnWin  = "KH_CRAWLER_02",
            progressVal = 1,
            mapPos = "F-9",

            objective = { type = "kill", count = 10 },

            area = { -279.430, -32.000, -200.099, 75 },

            entryPos = { -279.430, -32.000, -200.099, 85 }, -- !pos -279.430 -32.000 -200.099 108

            mobs =
            {
                {
                    -- No crawler species in this zone's mobs.yaml; Rock_Eater
                    -- (a worm) is the closest ground-creeping look available.
                    templateName = "Crawler",
                    templateZoneId = 115,
                    name        = string.char(0xA6) .. "Hill Crawler",
                    count       = 6,
                    spawnPoints =
                    {
                        { -318.579, -32.000, -200.361, 85 }, -- !pos -318.579 -32.000 -200.361 108
                        { -262.086, -32.000, -219.870, 5 }, -- !pos -262.086 -32.000 -219.870 108
                        { -238.064, -32.000, -209.027, 135 }, -- !pos -238.064 -32.000 -209.027 108
                        { -239.947, -32.000, -176.345, 85 }, -- !pos -239.947 -32.000 -176.345 108
                        { -244.597, -32.000, -212.832, 1 }, -- !pos -244.597 -32.000 -212.832 108
                        { -292.267, -32.000, -225.621, 249 }, -- !pos -292.267 -32.000 -225.621 108
                    },
                },
                {
                    templateName = "Mouse_Bat_KRT", -- small flying fae fits "glider"
                    templateZoneId = 190,
                    name        = string.char(0xA6) .. "Dew Glider",
                    count       = 4,
                    spawnPoints =
                    {
                        { -211.728, -32.000, -176.439, 2 }, -- !pos -211.728 -32.000 -176.439 108
                        { -285.163, -32.000, -150.653, 97 }, -- !pos -285.163 -32.000 -150.653 108
                        { -310.644, -32.000, -197.300, 235 }, -- !pos -310.644 -32.000 -197.300 108
                        { -318.409, -32.000, -232.657, 113 }, -- !pos -318.409 -32.000 -232.657 108
                    },
                },
            },

            rewards =
            {
                victory =
                {
                    gold   = { exp = 1000 },
                    silver = { exp = 500  },
                    bronze = { exp = 250  },
                },
                fail =
                {
                    gold   = { exp = 250 },
                    silver = { exp = 125 },
                    bronze = { exp = 60  },
                },
            },

            loot =
            {
                victory =
                {
                    guaranteed = {},
                    bronze = { { xi.item.CRAWLER_CALCULUS, 150 } },
                    silver = { { xi.item.CRAWLER_CALCULUS, 240 }, { xi.item.SILK_THREAD, 150 } },
                    gold   = { { xi.item.CRAWLER_CALCULUS, 240 }, { xi.item.SILK_THREAD, 240 }, { xi.item.CHUNK_OF_IRON_ORE, 100 } },
                },
                fail =
                {
                    guaranteed = {},
                    bronze = {},
                    silver = { { xi.item.CRAWLER_CALCULUS, 50 } },
                    gold   = { { xi.item.CRAWLER_CALCULUS, 100 }, { xi.item.SILK_THREAD, 50 } },
                },
            },
        },

        -----------------------------------
        -- Crawler Surge
        -- Chains from Crawler Infestation.
        -- Larger Highland Crawlers and
        -- Gliding Lizards pursue the
        -- retreating defenders.
        -----------------------------------
        {
            id          = "KH_CRAWLER_02",
            name        = "Crawler Surge",
            level       = 17,
            duration    = 480,
            chainOnly   = true,
            progressVal = 1,
            mapPos = "E-8",

            objective = { type = "kill", count = 5 },

            area = { -475.011, 8.164, 110.088, 65 },

            entryPos = { -475.011, 8.164, 110.088, 187 }, -- !pos -475.011 8.164 110.088 108

            mobs =
            {
                {
                    templateName = "Highlander_Lizard", -- species: hill_lizard
                    name        = string.char(0xA6) .. "Gliding Lizard",
                    count       = 3,
                    spawnPoints =
                    {
                        { -507.387, 8.164, 96.521, 250 }, -- !pos -507.387 8.164 96.521 108
                        { -458.956, 8.164, 168.146, 64 }, -- !pos -458.956 8.164 168.146 108
                        { -468.371, 8.164, 134.835, 34 }, -- !pos -468.371 8.164 134.835 108
                    },
                },
                {
                    templateName = "Crawler", -- see Hill Crawler above
                    templateZoneId = 95,
                    name        = string.char(0xA6) .. "Giant Crawler",
                    count       = 2,
                    spawnPoints =
                    {
                        { -482.855, 8.164, 140.188, 232 }, -- !pos -482.855 8.164 140.188 108
                        { -514.788, 8.164, 128.434, 97 }, -- !pos -514.788 8.164 128.434 108
                    },
                },
            },

            rewards =
            {
                victory =
                {
                    gold   = { exp = 1100 },
                    silver = { exp = 550  },
                    bronze = { exp = 275  },
                },
                fail =
                {
                    gold   = { exp = 275 },
                    silver = { exp = 135 },
                    bronze = { exp = 65  },
                },
            },

            loot =
            {
                victory =
                {
                    guaranteed = {},
                    bronze = { { xi.item.CRAWLER_CALCULUS, 100 } },
                    silver = { { xi.item.CRAWLER_CALCULUS, 240 }, { xi.item.SILK_THREAD, 100 } },
                    gold   = { { xi.item.CRAWLER_CALCULUS, 240 }, { xi.item.SILK_THREAD, 150 }, { xi.item.CHUNK_OF_IRON_ORE, 150 } },
                },
                fail =
                {
                    guaranteed = {},
                    bronze = {},
                    silver = { { xi.item.CRAWLER_CALCULUS, 50 } },
                    gold   = { { xi.item.CRAWLER_CALCULUS, 100 }, { xi.item.SILK_THREAD, 50 } },
                },
            },
        },

        -----------------------------------
        -- Wandering Colossus
        -- A behemoth Stone Eater, drawn by
        -- the vibrations of battle, erupts
        -- from the highland bedrock trailing
        -- a cloud of Konschtat Bats.
        -----------------------------------
        {
            id          = "KH_BOSS_01",
            name        = "Wandering Colossus",
            level       = 22,
            duration    = 900,
            chainOnly   = false,
            isBoss      = true,
            minCooldown = 5400,
            progressVal = 2,
            mapPos = "G-6",

            objective = { type = "kill", count = 1 },

            bossWarnings =
            {
                "The ground shudders across the Konschtat Highlands...",
                "Deep cracks split the highland rock - a terrible Ram has been spotted!",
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

            area = { -97.390, 18.821, 319.918, 81 },

            entryPos = { -123.150, 24.000, 317.262, 176 }, -- !pos -123.150 24.000 317.262 108

            mobs =
            {
                {
                    -- "Ancient rises from below" / bedrock erupts - Earth_Elemental
                    -- fits the flavour text; no golem/stone-eater template locally.
                    templateName = "Nostos_Ram",
                    templateZoneId = 298,
                    name         = string.char(0xA6) .. "Stone Colossus",
                    count        = 1,
                    isBoss       = true,
                    hpMultiplier = 8,
                    size         = 3,
                    spawnPoints  =
                    {
                        { -97.390, 18.821, 319.918, 184 }, -- !pos -97.390 18.821 319.918 108
                    },
                },
                {
                    -- No bat template in this zone; reuses the only flying
                    -- look available (see Dew Glider above).
                    templateName = "Mouse_Bat_past",
                    templateZoneId = 81,
                    name        = string.char(0xA6) .. "Konschtat Bat",
                    count       = 4,
                    noCount     = true,
                    spawnPoints =
                    {
                        { -103.052, 18.821, 379.989, 125 }, -- !pos -103.052 18.821 379.989 108
                        { -40.807, 18.821, 340.121, 83 }, -- !pos -40.807 18.821 340.121 108
                        { -28.853, 18.821, 288.595, 134 }, -- !pos -28.853 18.821 288.595 108
                        { -49.706, 18.821, 258.075, 218 }, -- !pos -49.706 18.821 258.075 108
                    },
                },
            },

            rewards =
            {
                victory =
                {
                    gold   = { exp = 2500 },
                    silver = { exp = 1250 },
                    bronze = { exp = 625  },
                },
                fail =
                {
                    gold   = { exp = 625 },
                    silver = { exp = 310 },
                    bronze = { exp = 155 },
                },
            },

            loot =
            {
                victory =
                {
                    guaranteed = { xi.item.CHUNK_OF_IRON_ORE },
                    bronze = { { xi.item.CHUNK_OF_IRON_ORE, 240 }, { xi.item.CRAWLER_CALCULUS, 150 } },
                    silver = { { xi.item.CHUNK_OF_IRON_ORE, 240 }, { xi.item.SILK_THREAD, 240 }, { xi.item.CRAWLER_CALCULUS, 150 } },
                    gold   = { { xi.item.CHUNK_OF_MYTHRIL_ORE, 150 }, { xi.item.CHUNK_OF_IRON_ORE, 240 }, { xi.item.SILK_THREAD, 240 }, { xi.item.CRAWLER_CALCULUS, 150 } },
                },
                fail =
                {
                    guaranteed = {},
                    bronze = {},
                    silver = { { xi.item.CHUNK_OF_IRON_ORE, 50 } },
                    gold   = { { xi.item.CHUNK_OF_IRON_ORE, 100 }, { xi.item.CRAWLER_CALCULUS, 50 } },
                },
            },
        },

        -----------------------------------
        -- Quadav Prospectors
        -- A Quadav prospecting team crosses
        -- from Beadeaux to stake new mineral
        -- claims in the highland bedrock,
        -- driving off anyone in the area.
        -----------------------------------
        {
            id          = "KH_QUADAV_01",
            name        = "Quadav Prospectors",
            level       = 20,
            duration    = 600,
            chainOnly   = false,
            chainOnWin  = "KH_QUADAV_02",
            progressVal = 1,
            mapPos = "L-7",

            objective = { type = "kill", count = 9 },

            area = { 638.831, 24.159, 150.363, 70 },

            entryPos = { 638.831, 24.159, 150.363, 142 }, -- !pos 638.831 24.159 150.363 108

            mobs =
            {
                {
                    templateName = "Young_Quadav",
                    name        = string.char(0xA6) .. "Quadav Miner",
                    count       = 5,
                    spawnPoints =
                    {
                        { 633.662, 24.159, 81.326, 197 }, -- !pos 633.662 24.159 81.326 108
                        { 664.234, 24.159, 113.733, 239 }, -- !pos 664.234 24.159 113.733 108
                        { 684.235, 24.159, 106.014, 127 }, -- !pos 684.235 24.159 106.014 108
                        { 671.725, 24.159, 158.759, 107 }, -- !pos 671.725 24.159 158.759 108
                        { 601.544, 24.159, 184.404, 157 }, -- !pos 601.544 24.159 184.404 108
                    },
                },
                {
                    templateName = "Amethyst_Quadav", -- closest gem-coloured quadav to "Blue/Sapphire"
                    name        = string.char(0xA6) .. "Blue Quadav",
                    count       = 4,
                    spawnPoints =
                    {
                        { 671.517, 24.159, 203.552, 113 }, -- !pos 671.517 24.159 203.552 108
                        { 681.689, 24.159, 195.067, 127 }, -- !pos 681.689 24.159 195.067 108
                        { 653.865, 24.159, 173.920, 130 }, -- !pos 653.865 24.159 173.920 108
                        { 653.534, 24.159, 199.129, 168 }, -- !pos 653.534 24.159 199.129 108
                    },
                },
            },

            rewards =
            {
                victory =
                {
                    gold   = { exp = 1000 },
                    silver = { exp = 500  },
                    bronze = { exp = 250  },
                },
                fail =
                {
                    gold   = { exp = 250 },
                    silver = { exp = 125 },
                    bronze = { exp = 60  },
                },
            },

            loot =
            {
                victory =
                {
                    guaranteed = {},
                    bronze = { { xi.item.BONE_CHIP, 150 } },
                    silver = { { xi.item.QUADAV_HELM, 100 }, { xi.item.BONE_CHIP, 150 } },
                    gold   = { { xi.item.QUADAV_HELM, 150 }, { xi.item.BONE_CHIP, 150 }, { xi.item.CHUNK_OF_IRON_ORE, 100 } },
                },
                fail =
                {
                    guaranteed = {},
                    bronze = {},
                    silver = { { xi.item.BONE_CHIP, 50 } },
                    gold   = { { xi.item.QUADAV_HELM, 50 }, { xi.item.BONE_CHIP, 50 } },
                },
            },
        },

        -----------------------------------
        -- Quadav Honour Guard
        -- Chains from Quadav Prospectors.
        -- Veteran Ruby Quadav are dispatched
        -- to protect the surveyors and drive
        -- off any interference.
        -----------------------------------
        {
            id          = "KH_QUADAV_02",
            name        = "Quadav Honour Guard",
            level       = 23,
            duration    = 480,
            chainOnly   = true,
            progressVal = 1,
            mapPos = "K-5",

            objective = { type = "kill", count = 5 },

            area = { 406.657, 31.768, 475.686, 60 },

            entryPos = { 406.657, 31.768, 475.686, 75 }, -- !pos 406.657 31.768 475.686 108

            mobs =
            {
                {
                    templateName = "Amber_Quadav", -- closest warm-toned gem quadav to "Ruby"
                    name        = string.char(0xA6) .. "Ruby Quadav",
                    count       = 3,
                    spawnPoints =
                    {
                        { 440.308, 31.768, 434.860, 67 }, -- !pos 440.308 31.768 434.860 108
                        { 357.401, 31.768, 477.677, 250 }, -- !pos 357.401 31.768 477.677 108
                        { 357.997, 31.768, 505.051, 254 }, -- !pos 357.997 31.768 505.051 108
                    },
                },
                {
                    templateName = "Veteran_Quadav", -- armoured/elite fits "Shieldbearer"
                    name        = string.char(0xA6) .. "Shield Quadav",
                    count       = 2,
                    spawnPoints =
                    {
                        { 416.601, 31.768, 505.954, 18 }, -- !pos 416.601 31.768 505.954 108
                        { 404.531, 31.768, 483.152, 107 }, -- !pos 404.531 31.768 483.152 108
                    },
                },
            },

            rewards =
            {
                victory =
                {
                    gold   = { exp = 1100 },
                    silver = { exp = 550  },
                    bronze = { exp = 275  },
                },
                fail =
                {
                    gold   = { exp = 275 },
                    silver = { exp = 135 },
                    bronze = { exp = 65  },
                },
            },

            loot =
            {
                victory =
                {
                    guaranteed = {},
                    bronze = { { xi.item.BONE_CHIP, 100 } },
                    silver = { { xi.item.QUADAV_HELM, 150 }, { xi.item.BONE_CHIP, 100 } },
                    gold   = { { xi.item.QUADAV_HELM, 240 }, { xi.item.CHUNK_OF_MYTHRIL_ORE, 150 }, { xi.item.BONE_CHIP, 100 } },
                },
                fail =
                {
                    guaranteed = {},
                    bronze = {},
                    silver = { { xi.item.BONE_CHIP, 50 } },
                    gold   = { { xi.item.QUADAV_HELM, 50 }, { xi.item.BONE_CHIP, 50 } },
                },
            },
        },

        -----------------------------------
        -- Ram Stampede
        -- A highland ram herd, panicked by
        -- Quadav activity in the area,
        -- breaks south and barrels through
        -- any camps in its path.
        -----------------------------------
        {
            id          = "KH_RAM_01",
            name        = "Ram Stampede",
            level       = 24,
            duration    = 600,
            chainOnly   = false,
            progressVal = 1,
            mapPos = "H-5",

            objective = { type = "kill", count = 9 },

            area = { -39.665, 71.927, 559.474, 70 },

            entryPos = { -39.665, 71.927, 559.474, 152 }, -- !pos -39.665 71.927 559.474 108

            mobs =
            {
                {
                    templateName = "Tremor_Ram", -- fits "Ram Stampede" flavour
                    name        = string.char(0xA6) .. "Wailing Ram",
                    count       = 5,
                    spawnPoints =
                    {
                        { -68.522, 54.602, 534.542, 150 }, -- !pos -68.522 54.602 534.542 108
                        { -69.255, 57.417, 570.830, 191 }, -- !pos -69.255 57.417 570.830 108
                        { -33.632, 64.310, 594.264, 229 }, -- !pos -33.632 64.310 594.264 108
                        { -6.000, 63.800, 555.316, 69 }, -- !pos -6.000 63.800 555.316 108
                        { -42.871, 58.938, 531.945, 94 }, -- !pos -42.871 58.938 531.945 108
                    },
                },
                {
                    templateName = "Mad_Sheep",
                    name        = string.char(0xA6) .. "Ornery Sheep",
                    count       = 4,
                    spawnPoints =
                    {
                        { -53.942, 63.520, 544.703, 147 }, -- !pos -53.942 63.520 544.703 108
                        { -24.632, 67.292, 554.012, 236 }, -- !pos -24.632 67.292 554.012 108
                        { -37.280, 68.974, 571.724, 146 }, -- !pos -37.280 68.974 571.724 108
                        { -61.369, 62.864, 560.251, 8 }, -- !pos -61.369 62.864 560.251 108
                    },
                },
            },

            rewards =
            {
                victory =
                {
                    gold   = { exp = 1000 },
                    silver = { exp = 500  },
                    bronze = { exp = 250  },
                },
                fail =
                {
                    gold   = { exp = 250 },
                    silver = { exp = 125 },
                    bronze = { exp = 60  },
                },
            },

            loot =
            {
                victory =
                {
                    guaranteed = {},
                    bronze = { { xi.item.CLUMP_OF_SHEEP_WOOL, 150 } },
                    silver = { { xi.item.CLUMP_OF_SHEEP_WOOL, 240 }, { xi.item.RAM_HORN, 100 } },
                    gold   = { { xi.item.CLUMP_OF_SHEEP_WOOL, 240 }, { xi.item.RAM_HORN, 150 }, { xi.item.WAILING_RAM_HORN, 100 } },
                },
                fail =
                {
                    guaranteed = {},
                    bronze = {},
                    silver = { { xi.item.CLUMP_OF_SHEEP_WOOL, 50 } },
                    gold   = { { xi.item.CLUMP_OF_SHEEP_WOOL, 100 }, { xi.item.RAM_HORN, 50 } },
                },
            },
        },

        -----------------------------------
        -- The Konschtat Warlord
        -- A decorated Quadav Shieldwarrior
        -- storms out of Beadeaux at the head
        -- of a shield wall, seeking to hold
        -- the highland approaches to Bastok.
        -----------------------------------
        {
            id          = "KH_BOSS_02",
            name        = "The Konschtat Warlord",
            level       = 26,
            duration    = 900,
            chainOnly   = false,
            isBoss      = true,
            bossStars   = 2,
            minCooldown = 5400,
            progressVal = 2,
            mapPos = "I-5",

            objective = { type = "kill", count = 1 },

            bossWarnings =
            {
                "The clatter of Quadav armour rings across the Konschtat Highlands...",
                "A wall of shields crests the hill - a veteran Quadav commander leads the advance...",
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

            area = { 220.107, 32.541, 527.618, 88 },

            entryPos = { 210.859, 25.741, 492.109, 66 }, -- !pos 210.859 25.741 492.109 108

            mobs =
            {
                {
                    -- Flavour text ("decorated Quadav Shieldwarrior... veteran
                    -- Quadav commander") is quadav despite the "Stone" display
                    -- name; Greater_Quadav is this zone's top-tier quadav look.
                    templateName = "Greater_Quadav",
                    name         = string.char(0xA6) .. "Stone Warlord",
                    count        = 1,
                    isBoss       = true,
                    hpMultiplier = 8,
                    size         = 3,
                    spawnPoints  =
                    {
                        { 220.107, 32.541, 527.618, 73 }, -- !pos 220.107 32.541 527.618 108
                    },
                },
                {
                    templateName = "Amethyst_Quadav", -- closest gem-coloured quadav to "Blue/Sapphire"
                    name        = string.char(0xA6) .. "Blue Quadav",
                    count       = 4,
                    noCount     = true,
                    spawnPoints =
                    {
                        { 286.344, 32.541, 478.489, 55 }, -- !pos 286.344 32.541 478.489 108
                        { 261.613, 32.541, 524.749, 156 }, -- !pos 261.613 32.541 524.749 108
                        { 245.781, 32.541, 483.722, 251 }, -- !pos 245.781 32.541 483.722 108
                        { 253.531, 32.541, 592.498, 178 }, -- !pos 253.531 32.541 592.498 108
                    },
                },
            },

            rewards =
            {
                victory =
                {
                    gold   = { exp = 2500 },
                    silver = { exp = 1250 },
                    bronze = { exp = 625  },
                },
                fail =
                {
                    gold   = { exp = 625 },
                    silver = { exp = 310 },
                    bronze = { exp = 155 },
                },
            },

            loot =
            {
                victory =
                {
                    guaranteed = { xi.item.QUADAV_HELM },
                    bronze = { { xi.item.QUADAV_HELM,             240 },
                               { xi.item.BONE_CHIP,               150 } },
                    silver = { { xi.item.QUADAV_HELM,             240 },
                               { xi.item.BONE_CHIP,               200 },
                               { xi.item.CHUNK_OF_MYTHRIL_ORE,    150 } },
                    gold   = { { xi.item.QUADAV_HELM,             240 },
                               { xi.item.BONE_CHIP,               200 },
                               { xi.item.CHUNK_OF_MYTHRIL_ORE,    200 },
                               { xi.item.WAILING_RAM_HORN,        100 } },
                },
                fail =
                {
                    guaranteed = {},
                    bronze = {},
                    silver = { { xi.item.QUADAV_HELM,              50 } },
                    gold   = { { xi.item.QUADAV_HELM,             100 },
                               { xi.item.BONE_CHIP,                50 } },
                },
            },
        },

        -----------------------------------
        -- The Konschtat Behemoth
        -- A Stone Eater of record-breaking
        -- size that has been gnawing the
        -- iron ore veins beneath the highlands
        -- for centuries surfaces without
        -- warning. Spawns rarely. Move fast.
        -----------------------------------
        {
            id          = "KH_BOSS_03",
            name        = "The Konschtat Behemoth",
            level       = 30,
            duration    = 1200,
            chainOnly   = false,
            isBoss      = true,
            bossStars   = 3,
            minCooldown = 14400,
            progressVal = 3,
            mapPos = "G-12",

            objective = { type = "kill", count = 1 },

            bossWarnings =
            {
                "Heavy footsteps echo across the hills, as something slowly approaches...",
                "Rocks shift and split as an immense creature begins to charge through the debris!",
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

            area = { -113.960, -63.603, -645.250, 110 },

            entryPos = { -103.173, -56.416, -608.500, 186 }, -- !pos -103.173 -56.416 -608.500 108

            mobs =
            {
                {
                    templateName = "Audumbla",
                    templateZoneId = 253,
                    name         = string.char(0xA6) .. "Hill Behemoth",
                    count        = 1,
                    isBoss       = true,
                    hpMultiplier = 15,
                    size         = 3,
                    spawnPoints  =
                    {
                        { -113.960, -63.603, -645.250, 194 }, -- !pos -113.960 -63.603 -645.250 108
                    },
                },
                {
                    templateName = "Pixie", -- see Dew Glider / Konschtat Bat above
                    name        = string.char(0xA6) .. "Konschtat Bat",
                    count       = 5,
                    noCount     = true,
                    spawnPoints =
                    {
                        { -60.054, -63.603, -658.747, 124 }, -- !pos -60.054 -63.603 -658.747 108
                        { -73.881, -63.603, -737.293, 183 }, -- !pos -73.881 -63.603 -737.293 108
                        { -53.556, -63.603, -692.560, 81 }, -- !pos -53.556 -63.603 -692.560 108
                        { -139.900, -63.603, -584.298, 254 }, -- !pos -139.900 -63.603 -584.298 108
                        { -195.534, -63.603, -635.911, 49 }, -- !pos -195.534 -63.603 -635.911 108
                    },
                },
            },

            rewards =
            {
                victory =
                {
                    gold   = { exp = 5500 },
                    silver = { exp = 2750 },
                    bronze = { exp = 1375 },
                },
                fail =
                {
                    gold   = { exp = 1375 },
                    silver = { exp = 685  },
                    bronze = { exp = 340  },
                },
            },

            loot =
            {
                victory =
                {
                    guaranteed = { xi.item.CHUNK_OF_MYTHRIL_ORE },
                    bronze = { { xi.item.CHUNK_OF_IRON_ORE, 240 }, { xi.item.CHUNK_OF_MYTHRIL_ORE, 240 } },
                    silver = { { xi.item.CHUNK_OF_IRON_ORE, 240 }, { xi.item.CHUNK_OF_MYTHRIL_ORE, 240 }, { xi.item.CRAWLER_CALCULUS, 150 } },
                    gold   = { { xi.item.CHUNK_OF_IRON_ORE, 240 }, { xi.item.CHUNK_OF_MYTHRIL_ORE, 240 }, { xi.item.CRAWLER_CALCULUS, 240 }, { xi.item.QUADAV_HELM, 150 }, { xi.item.SILK_THREAD, 100 } },
                },
                fail =
                {
                    guaranteed = {},
                    bronze = {},
                    silver = { { xi.item.CHUNK_OF_IRON_ORE, 50 } },
                    gold   = { { xi.item.CHUNK_OF_IRON_ORE, 100 }, { xi.item.CHUNK_OF_MYTHRIL_ORE, 50 } },
                },
            },
        },
    },
}
