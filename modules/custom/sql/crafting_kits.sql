-- Crafting kits on a server without Seekers of Adoulin (ENABLE_SOA = 0).
--
-- The kits (Woodworking Kit 5 ... Cooking Kit 95) are sold by the general
-- guild vendors, and a kit + a crystal makes one item of the kit's level.
-- Their recipes are tagged SOA (the higher kits, 55+, ROV), so with that
-- content off the synthesis refused them for everyone. Untagging only the kit
-- recipes makes kits usable - by players, and by the world bots as a material
-- source that never runs out (worldbots_craft.lua) - while the rest of SoA
-- and RoV stays off.
UPDATE synth_recipes SET content_tag = NULL
WHERE content_tag IN ('SOA', 'ROV')
  AND (Ingredient1 BETWEEN 8805 AND 8916 OR Ingredient1 BETWEEN 9484 AND 9523)
  AND Ingredient2 = 0;
