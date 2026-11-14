-----------------------------------
-- FATE Regional Loot Pools
--
-- Each pool is bonus loot layered on top
-- of a boss FATE's own per-event loot.
-- Non-boss FATEs never roll these.
--
-- At most ONE item drops from the pool
-- per chest, picked by a single weighted
-- roll across every entry unlocked by the
-- completion band (bronze/silver/gold are
-- cumulative, same as per-event loot) -
-- the unused remainder of the 1000-point
-- scale is an implicit "nothing" outcome.
--
-- Weights match the FatePosTool loot tier
-- scale (out of 1000) by the band an item
-- sits in:
--   bronze = Rare            (100 = 10%)
--   silver = Very Rare       ( 50 =  5%)
--   gold   = Extremely Rare  ( 10 =  1%)
--
-- Zone files reference a pool by name:
--   region = "STARTER_ZULKHEIM"
-- The engine merges pool.loot.victory
-- into each boss event's loot.victory.
-----------------------------------
xi           = xi           or {}
xi.fate      = xi.fate      or {}
xi.fate.regions = xi.fate.regions or {}

-----------------------------------
-- Pool 1: Starter Regions + Zulkheim
-- Zones: Ronfaure, Gustaberg, Sarutabaruta,
--        La Theine, Valkurm Dunes, Konschtat
-- Level range: 1-28
-----------------------------------
xi.fate.regions.STARTER_ZULKHEIM =
{
    loot =
    {
        victory =
        {
            bronze =
            {
                { 29782, 100 },     -- Needlefang Knife      Lv10
                { 29760, 100 },     -- Cowhide Belt          Lv12
            },
            silver =
            {
                { 29705, 50  },     -- Brushwood Helm        Lv10
                { 29807, 50  },     -- Mender's Gorget       Lv15
                { 29810, 50  },     -- Rough Sash            Lv15
                { 29813, 50  },     -- Scout's Earring       Lv18
                { 29700, 50  },     -- Tarnished Gladius     Lv15
                { 29720, 50  },     -- Ironwood Club         Lv18
            },
            gold =
            {
                -- { 29887, 10  },     -- Apprentice's Rod      Lv16  TODO: not in ShiningFantasia DB
                -- { 29901, 10  },     -- Thornwood Shortbow    Lv18  TODO: not in ShiningFantasia DB
                -- { 29875, 10  },     -- Foxfire Katana        Lv24  TODO: not in ShiningFantasia DB
                { 29731, 10  },     -- Scholar's Mortarboard Lv28
            },
        },
    },
}

-----------------------------------
-- Pool 2: Derfland + Aragoneu
-- Zones: Pashhow, Rolanberry, Tahrongi,
--        Buburimu, Meriphataud
-- Level range: 15-40
-----------------------------------
xi.fate.regions.DERFLAND_ARAGONEU =
{
    loot =
    {
        victory =
        {
            bronze =
            {
                { 29766, 100 },     -- Mage's Stud           Lv25
                { 29717, 100 },     -- Cinnabar Necklace     Lv30
            },
            silver =
            {
                { 29788, 50  },     -- Riveted Visor         Lv25
                { 29741, 50  },     -- Ember Mitts           Lv32
                { 29803, 50  },     -- Muddled Breeches      Lv32
                { 29721, 50  },     -- Vipersting Dagger     Lv25
                { 29701, 50  },     -- Gale Axe              Lv30
            },
            gold =
            {
                { 29729, 10  },     -- Reedwhisper Bow       Lv25
                { 29725, 10  },     -- Ironknuckle Cestus    Lv30
                -- { 29852, 10  },     -- Ashbane Foil          Lv28  TODO: not in ShiningFantasia DB
                -- { 29893, 10  },     -- Venom Fang            Lv32  TODO: not in ShiningFantasia DB
                { 29783, 10  },     -- Shadewhisper Blade    Lv35
                -- { 29861, 10  },     -- Redrock Chopper       Lv38  TODO: not in ShiningFantasia DB
            },
        },
    },
}

-----------------------------------
-- Pool 3: Norvallen + Qufim
-- Zones: Jugner, Batallia, Qufim,
--        Sauromugue Champaign
-- Level range: 25-48
-----------------------------------
xi.fate.regions.NORVALLEN_QUFIM =
{
    loot =
    {
        victory =
        {
            bronze =
            {
                { 29815, 100 },     -- Toughened Ring        Lv28
                { 29751, 100 },     -- Grimwatcher Greaves   Lv30
            },
            silver =
            {
                { 29736, 50  },     -- Duskweave Robe        Lv30
                { 29776, 50  },     -- Tracker's Mantle      Lv30
                { 29772, 50  },     -- Soldier's Ring        Lv38
                -- { 29857, 50  },     -- Ironcleft Claymore    Lv22  TODO: not in ShiningFantasia DB
                { 29724, 50  },     -- Thornlance            Lv40
            },
            gold =
            {
                -- { 29888, 10  },     -- Embervein Staff       Lv35  TODO: not in ShiningFantasia DB
                { 29781, 10  },     -- Moonblade             Lv40
                -- { 29872, 10  },     -- Emberthorn Spear      Lv40  TODO: not in ShiningFantasia DB
                -- { 29898, 10  },     -- Temple Fists          Lv40  TODO: not in ShiningFantasia DB
            },
        },
    },
}

-----------------------------------
-- Pool 4: Northlands
-- Zones: Beaucedine Glacier, Xarcabard
-- Level range: 40-65
-----------------------------------
xi.fate.regions.NORTHLANDS =
{
    loot =
    {
        victory =
        {
            bronze =
            {
                { 29714, 100 },     -- Crestfallen Slacks    Lv45
                { 29747, 100 },     -- Ironweave Cuisses     Lv45
            },
            silver =
            {
                { 29777, 50  },     -- Ironguard Cape        Lv45
                { 29737, 50  },     -- Ironguard Hauberk     Lv48
                { 29722, 50  },     -- Dustcleave Greataxe   Lv35
                -- { 29864, 50  },     -- Colossus Axe          Lv45  TODO: not in ShiningFantasia DB
            },
            gold =
            {
                -- { 29853, 10  },     -- Verdant Saber         Lv48  TODO: not in ShiningFantasia DB
                -- { 29884, 10  },     -- Spellbinder's Cudgel  Lv45  TODO: not in ShiningFantasia DB
                -- { 29868, 10  },     -- Bloodmire Scythe      Lv50  TODO: not in ShiningFantasia DB
                -- { 29902, 10  },     -- Ironstring Longbow    Lv50  TODO: not in ShiningFantasia DB
            },
        },
    },
}

-----------------------------------
-- Pool 5: Kolshushu + Elshimo
-- Zones: Cape Teriggan, Bibiki Bay,
--        Yuhtunga Jungle, Yhoator Jungle
-- Level range: 40-70
-----------------------------------
xi.fate.regions.KOLSHUSHU_ELSHIMO =
{
    loot =
    {
        victory =
        {
            bronze =
            {
                { 29768, 100 },     -- Keen Earring          Lv50
                { 29808, 100 },     -- Raider's Necklace     Lv48
            },
            silver =
            {
                { 29732, 50  },     -- Brigand's Bandana     Lv42
                { 29752, 50  },     -- Fleetfoot Sollerets   Lv50
                { 29811, 50  },     -- Warrior's Tassels     Lv48
                { 29726, 50  },     -- Cobaltedge Sword      Lv45
                -- { 29906, 50  },     -- Bronzelock Rifle      Lv48  TODO: not in ShiningFantasia DB
            },
            gold =
            {
                -- { 29876, 10  },     -- Bloodpetal Blade      Lv42  TODO: not in ShiningFantasia DB
                { 29790, 10  },     -- Tracker's Cap         Lv55
                -- { 29880, 10  },     -- Dawnreach Tachi       Lv55  TODO: not in ShiningFantasia DB
            },
        },
    },
}

-----------------------------------
-- Pool 6: Li'Telor
-- Zones: Sanctuary of Zi'Tah, Ro'Maeve
-- Level range: 55-75
-----------------------------------
xi.fate.regions.LITEILOR =
{
    loot =
    {
        victory =
        {
            bronze =
            {
                { 29814, 100 },     -- Savant's Earring      Lv62
                { 29809, 100 },     -- Arcane Collar         Lv62
            },
            silver =
            {
                { 29763, 50  },     -- Hexweave Obi          Lv55
                { 29757, 50  },     -- Scholar's Collar      Lv45
                { 29758, 50  },     -- Duelist's Chain       Lv58
                { 29773, 50  },     -- Sorcerer's Band       Lv52
            },
            gold =
            {
                { 29786, 10  },     -- Elderwood Staff       Lv60
                { 29787, 10  },     -- Ironpaw Knuckles      Lv60
                { 29791, 10  },     -- Iron Sentinel Helm    Lv65
                { 29812, 10  },     -- Spellbinder's Belt    Lv62
            },
        },
    },
}

-----------------------------------
-- Pool 7: Sky / Sea / High-end
-- Zones: Ru'Aun Gardens, Al'Taieu,
--        Uleguerand Range, Attohwa Chasm
-- Level range: 65-75
-----------------------------------
xi.fate.regions.SKY_SEA_HIGHEND =
{
    loot =
    {
        victory =
        {
            bronze =
            {
                { 29816, 100 },     -- Battlemage Band       Lv62
                { 29819, 100 },     -- Soldier's Cloak       Lv62
            },
            silver =
            {
                { 29801, 50  },     -- Boneweave Kecks       Lv52
                { 29797, 50  },     -- Channeler's Cuffs     Lv55
                { 29802, 50  },     -- Dawnspun Slops        Lv65
                { 29806, 50  },     -- Ironveil Sabatons     Lv65
            },
            gold =
            {
                { 29795, 10  },     -- Tempered Coat         Lv65
                { 29798, 10  },     -- Ironveil Gauntlets    Lv65
            },
        },
    },
}

-----------------------------------
-- Pool 8: Treasures of Aht Urhgan
-- Zones: Bhaflau Thickets, Caedarva Mire,
--        Mount Zhayolm
-- Level range: 55-75
-----------------------------------
xi.fate.regions.TOAU =
{
    loot =
    {
        victory =
        {
            bronze =
            {
                { 29809, 100 },     -- Arcane Collar         Lv62
                { 29758, 100 },     -- Duelist's Chain       Lv58
            },
            silver =
            {
                { 29789, 50  },     -- Silkweave Hood        Lv42
                { 29763, 50  },     -- Hexweave Obi          Lv55
                { 29794, 50  },     -- Ranger's Surcoat      Lv52
                { 29801, 50  },     -- Boneweave Kecks       Lv52
            },
            gold =
            {
                -- { 29880, 10  },     -- Dawnreach Tachi       Lv55  TODO: not in ShiningFantasia DB
                { 29798, 10  },     -- Ironveil Gauntlets    Lv65
            },
        },
    },
}

-----------------------------------
-- Pool 9: Lufaise / Misareaux
-- Zones: Lufaise Meadows, Misareaux Coast
-- Level range: 35-58
-----------------------------------
xi.fate.regions.LUFAISE_MISAREAUX =
{
    loot =
    {
        victory =
        {
            bronze =
            {
                { 29762, 100 },     -- Mercenary's Sash      Lv40
                { 29718, 100 },     -- Burnished Sash        Lv40
            },
            silver =
            {
                { 29726, 50  },     -- Cobaltedge Sword      Lv45
                { 29757, 50  },     -- Scholar's Collar      Lv45
                { 29794, 50  },     -- Ranger's Surcoat      Lv52
                -- { 29864, 50  },     -- Colossus Axe          Lv45  TODO: not in ShiningFantasia DB
            },
            gold =
            {
                -- { 29853, 10  },     -- Verdant Saber         Lv48  TODO: not in ShiningFantasia DB
                -- { 29884, 10  },     -- Spellbinder's Cudgel  Lv45  TODO: not in ShiningFantasia DB
            },
        },
    },
}
