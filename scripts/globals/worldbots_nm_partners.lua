-----------------------------------
-- NMs that share a spawn (worldbots_nm.lua): one dying decides whether the
-- other comes up next (Argus / Leech King take turns). Found from the zone
-- mob scripts - a mob whose script sets another's respawn (DisallowRespawn,
-- setRespawnTime, updateNMSpawnPoint) is its partner - and grouped: every NM
-- in a chain counts (Overgrown Rose -> Rose Garden -> Voluptuous Vilma).
-- Keys: zone (xi.zone name) -> list of groups of ID.mob names.
-- Regenerate by rescanning scripts/zones/*/mobs if those scripts change.
-----------------------------------
return
{
    FORT_GHELSBA = { { 'CHARIOTBUSTER_BYAKZAK', 'ORCISH_FIGHTER', 'ORCISH_PANZER' } },
    LUFAISE_MEADOWS = { { 'COLORFUL_LESHY', 'LESHY' } },
    MAZE_OF_SHAKHRAMI = { { 'ARGUS', 'LEECH_KING' } },
    ULEGUERAND_RANGE = { { 'FATHER_FROST', 'MOROZKO', 'SNOW_MAIDEN' } },
    YUHTUNGA_JUNGLE = { { 'OVERGROWN_ROSE', 'ROSE_GARDEN', 'VOLUPTUOUS_VILMA' } },
}
