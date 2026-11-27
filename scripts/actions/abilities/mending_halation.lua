-----------------------------------
-- Ability: Mending Halation
-- Gives up the luopan: party members near it recover HP.
-- Obtained: Geomancer Level 75
-- Recast Time: 5:00
-- (MimicXI: written for the level-75 Geomancer - xi.job_utils.geomancer.mendingHalation)
-----------------------------------
---@type TAbility
local abilityObject = {}

abilityObject.onAbilityCheck = function(player, target, ability)
    return xi.job_utils.geomancer.geoOnAbilityCheck(player, target, ability)
end

abilityObject.onUseAbility = function(player, target, ability)
    return xi.job_utils.geomancer.mendingHalation(player, target, ability)
end

return abilityObject
