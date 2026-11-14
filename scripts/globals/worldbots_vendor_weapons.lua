-----------------------------------
-- Melee weapons NPC vendors sell, by weapon skill: level, item, cheapest
-- vendor price. Generated from the shop scripts under scripts/zones (any
-- shop, any city) - regenerate if vendor stock changes. Used for bots that
-- lack a weapon of their job's type and found none at hand (worldbots_gear.lua).
-----------------------------------
xi = xi or {}
xi.worldbots = xi.worldbots or {}

xi.worldbots.vendorWeapons =
{
    [1] =
    {
        { level = 1, item = 'CESTI', price = 144 },
        { level = 1, item = 'CAT_BAGHNAKHS', price = 116 },
        { level = 5, item = 'BRONZE_KNUCKLES', price = 244 },
        { level = 9, item = 'BRASS_KNUCKLES', price = 900 },
        { level = 11, item = 'BRASS_BAGHNAKHS', price = 1690 },
        { level = 20, item = 'METAL_KNUCKLES', price = 5188 },
        { level = 30, item = 'CLAWS', price = 12768 },
        { level = 33, item = 'KATARS', price = 15488 },
        { level = 41, item = 'MYTHRIL_CLAWS', price = 29760 },
        { level = 61, item = 'JAMADHARS', price = 114070 },
    },
    [2] =
    {
        { level = 1, item = 'BRONZE_DAGGER', price = 156 },
        { level = 1, item = 'BRONZE_KNIFE', price = 164 },
        { level = 9, item = 'BRASS_DAGGER', price = 930 },
        { level = 12, item = 'DAGGER', price = 2030 },
        { level = 13, item = 'KNIFE', price = 2425 },
        { level = 18, item = 'BASELARD', price = 4788 },
        { level = 20, item = 'KUKRI', price = 6151 },
        { level = 23, item = 'MYTHRIL_DAGGER', price = 8586 },
        { level = 27, item = 'KRIS', price = 12096 },
        { level = 31, item = 'MYTHRIL_KNIFE', price = 14560 },
    },
    [3] =
    {
        { level = 1, item = 'BRONZE_SWORD', price = 268 },
        { level = 7, item = 'XIPHOS', price = 672 },
        { level = 7, item = 'SAPARA', price = 776 },
        { level = 9, item = 'SPATHA', price = 1860 },
        { level = 13, item = 'BILBO', price = 3495 },
        { level = 13, item = 'BRASS_XIPHOS', price = 3915 },
        { level = 13, item = 'SCIMITAR', price = 4525 },
        { level = 18, item = 'IRON_SWORD', price = 7920 },
        { level = 18, item = 'LONGSWORD', price = 9216 },
        { level = 20, item = 'DEGEN', price = 10224 },
        { level = 23, item = 'TUCK', price = 12754 },
        { level = 27, item = 'GLADIUS', price = 18816 },
        { level = 30, item = 'FLEURET', price = 14896 },
        { level = 30, item = 'BROADSWORD', price = 23185 },
        { level = 34, item = 'HUNTING_SWORD', price = 39744 },
        { level = 36, item = 'MYTHRIL_DEGEN', price = 31000 },
        { level = 36, item = 'MYTHRIL_SWORD', price = 34073 },
        { level = 36, item = 'TULWAR', price = 38800 },
        { level = 44, item = 'FALCHION', price = 67353 },
        { level = 47, item = 'KNIGHTS_SWORD', price = 85250 },
    },
    [4] =
    {
        { level = 10, item = 'CLAYMORE', price = 2720 },
        { level = 20, item = 'TWO_HANDED_SWORD', price = 13926 },
        { level = 33, item = 'FALX', price = 37296 },
        { level = 36, item = 'MYTHRIL_CLAYMORE', price = 42000 },
        { level = 59, item = 'RAM_DAO', price = 166320 },
    },
    [5] =
    {
        { level = 1, item = 'BRONZE_AXE', price = 316 },
        { level = 8, item = 'BRASS_AXE', price = 1560 },
        { level = 13, item = 'BONE_AXE', price = 4665 },
        { level = 16, item = 'BONE_PICK', price = 6516 },
        { level = 20, item = 'BATTLEAXE', price = 12150 },
        { level = 37, item = 'MYTHRIL_AXE', price = 48600 },
    },
    [6] =
    {
        { level = 5, item = 'BUTTERFLY_AXE', price = 672 },
        { level = 12, item = 'GREATAXE', price = 4550 },
        { level = 31, item = 'VOULGE', price = 20762 },
    },
    [7] =
    {
        { level = 1, item = 'BRONZE_ZAGHNAL', price = 344 },
        { level = 10, item = 'BRASS_ZAGHNAL', price = 2825 },
        { level = 18, item = 'SCYTHE', price = 10596 },
        { level = 20, item = 'ZAGHNAL', price = 12540 },
    },
    [8] =
    {
        { level = 1, item = 'HARPOON', price = 108 },
        { level = 7, item = 'BRONZE_SPEAR', price = 880 },
        { level = 14, item = 'BRASS_SPEAR', price = 5200 },
        { level = 24, item = 'SPEAR', price = 17640 },
        { level = 34, item = 'LANCE', price = 18420 },
        { level = 36, item = 'HALBERD', price = 44550 },
        { level = 57, item = 'PARTISAN', price = 82110 },
    },
    [9] =
    {
        { level = 1, item = 'KUNAI', price = 884 },
        { level = 7, item = 'WAKIZASHI', price = 2400 },
    },
    [10] =
    {
        { level = 8, item = 'TACHI', price = 3141 },
        { level = 12, item = 'UCHIGATANA', price = 5336 },
        { level = 16, item = 'NODACHI', price = 8124 },
        { level = 26, item = 'KANESADA', price = 19800 },
    },
    [11] =
    {
        { level = 1, item = 'ASH_CLUB', price = 71 },
        { level = 1, item = 'MAPLE_WAND', price = 51 },
        { level = 4, item = 'BRONZE_MACE', price = 188 },
        { level = 5, item = 'BRONZE_HAMMER', price = 340 },
        { level = 5, item = 'BRONZE_ROD', price = 100 },
        { level = 9, item = 'WILLOW_WAND', price = 370 },
        { level = 12, item = 'BRASS_HAMMER', price = 2315 },
        { level = 12, item = 'BRASS_ROD', price = 690 },
        { level = 16, item = 'CHESTNUT_CLUB', price = 1740 },
        { level = 18, item = 'YEW_WAND', price = 1566 },
        { level = 19, item = 'MACE', price = 4848 },
        { level = 20, item = 'WARHAMMER', price = 6496 },
        { level = 22, item = 'ROD', price = 2652 },
        { level = 27, item = 'BONE_CUDGEL', price = 5376 },
        { level = 32, item = 'CHESTNUT_WAND', price = 5712 },
        { level = 34, item = 'MYTHRIL_ROD', price = 6256 },
        { level = 35, item = 'MYTHRIL_MACE', price = 18048 },
        { level = 36, item = 'OAK_CUDGEL', price = 11232 },
    },
    [12] =
    {
        { level = 1, item = 'ASH_STAFF', price = 63 },
        { level = 5, item = 'ASH_POLE', price = 420 },
        { level = 11, item = 'HOLLY_STAFF', price = 635 },
        { level = 16, item = 'HOLLY_POLE', price = 5076 },
        { level = 23, item = 'ELM_STAFF', price = 3606 },
        { level = 30, item = 'ELM_POLE', price = 18240 },
        { level = 40, item = 'OAK_POLE', price = 37440 },
        { level = 59, item = 'MAHOGANY_STAFF', price = 32340 },
        { level = 59, item = 'MAHOGANY_POLE', price = 107800 },
    },
}

return xi.worldbots.vendorWeapons
