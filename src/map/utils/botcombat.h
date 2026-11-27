/*
===========================================================================

  Copyright (c) 2025 LandSandBoat Dev Teams

  This program is free software: you can redistribute it and/or modify
  it under the terms of the GNU General Public License as published by
  the Free Software Foundation, either version 3 of the License, or
  (at your option) any later version.

  This program is distributed in the hope that it will be useful,
  but WITHOUT ANY WARRANTY; without even the implied warranty of
  MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
  GNU General Public License for more details.

  You should have received a copy of the GNU General Public License
  along with this program.  If not, see http://www.gnu.org/licenses/

===========================================================================
*/

#pragma once

#include "common/cbasetypes.h"
#include "common/types/position.h"

#include <array>
#include <optional>
#include <string>
#include <utility>
#include <vector>

class CCharEntity;

// Simple melee combat for world bots (see botutils.h). Everything goes through
// the same engine paths a real client's actions use: CPlayerController::Engage
// (valid-target + 30-yalm rules), the Healing status effect /heal applies, the
// treasure pool's own lotting, and the normal kill -> EXP -> level-up flow - so
// bots really earn their levels. Chasing a target into melee range is done per
// tick by CWorldBotController.
class CBattleEntity;
class CSpell;

namespace botutils
{

struct BotTarget
{
    uint32     mobId;
    position_t pos;
    float      distance;
    bool       attacking; // the mob is already fighting the bot (fight back, any level)
};

// The mob a bot should fight, if any: first anything currently attacking it,
// otherwise the best unclaimed, idle, normal (non-NM) mob within `radius` that's
// prey for the group (Easy Prey .. Even Match solo; tougher for a party of
// partySize - see botutils::IsBotPrey), judged at huntLevel (0 = the bot's own
// level; a party passes its EXP level - its highest member's). "Best" is EXP
// per hour: the con the group kills most efficiently at its size, then distance.
auto FindBotTarget(uint32 charId, float radius, uint8 partySize = 1, uint8 huntLevel = 0) -> std::optional<BotTarget>;

// Like FindBotTarget, but only mobs already attacking the bot. Cheap enough to
// check while travelling, so bots fight back instead of being chased across zones.
auto FindBotAttacker(uint32 charId) -> std::optional<BotTarget>;

// Mobs a bot couldn't get to (a chase that stalled - down a cliff, across water)
// are left alone for a while: never picked as a target or fought back.
void MarkBotTargetUnreachable(uint32 charId, uint32 mobId, uint32 seconds);
auto IsBotTargetUnreachable(uint32 charId, uint32 mobId) -> bool;

// For a bot in a party: the mob the party should be fighting because it's
// attacking one of them (any member in the bot's zone, the bot included),
// within `radius` of the bot - or nullopt. Focus fire: a mob the leader is
// already fighting first, then whoever is attacking the most hurt member, then
// the nearest. `attacking` = that mob is attacking this bot.
auto FindBotPartyThreat(uint32 charId, float radius) -> std::optional<BotTarget>;

// Mobs attacking the bot or its party within `radius` that nobody in the party
// is fighting (adds) - candidates for Sleep / Bind.
auto GetBotPartyAdds(uint32 charId, float radius) -> std::vector<uint32>;

// Engages mobId via the bot's controller (same rules as a player's /attack).
auto EngageBotTarget(uint32 charId, uint32 mobId) -> bool;

// /heal on or off (the Healing status effect, as GP_CLI_COMMAND_CAMP applies it).
void SetBotHealing(uint32 charId, bool on);

// Lots every item in the bot's treasure pool it hasn't lotted yet, while it has
// inventory space. In a party it passes on gear and scrolls it can't use (and,
// with a real player in the party, on everything else it wouldn't keep).
// Returns how many items it lotted on.
auto LotBotTreasure(uint32 charId) -> uint8;
void SetBotLootClaim(uint32 charId, uint16 itemId, uint32 seconds); // itemId 0: clear

// Loot council (a linkshell's endgame boss - worldbots_endgame.lua): this
// mob's drops are awarded as they reach the pool - alive or dead - to the
// member first in line for each (SetBotLootClaim), else to its leader, who
// keeps it for the linkshell. leaderId 0 / seconds 0: none.
void SetMobLootCouncil(uint32 mobId, uint32 leaderId, uint32 seconds);
// The leader running this mob's loot council (0: none, or it's over).
// A council drop that isn't gear, given to charId to hold for its linkshell:
// xi.worldbots.lsbank.noteShellLoot (it hands it in at the next city).
void NoteBotShellLoot(uint32 charId, uint16 itemId, uint32 quantity);

auto LootCouncilLeader(uint32 mobId) -> uint32;
// An item the council judges as another (an abjuration: the armour it's
// traded into - who can wear that, and it counts as gear). proxyId 0: none.
void SetLootItemProxy(uint16 itemId, uint16 proxyId, uint16 proxyHqId = 0);
auto LootItemProxy(uint16 itemId) -> uint16;
// Who gets this drop by council (nullptr: no council for this mob - the pool as usual).
auto LootCouncilWinner(const std::vector<CCharEntity*>& members, uint32 mobId, uint16 itemId, bool* counts = nullptr) -> CCharEntity*; // counts: false when the leader only keeps it for the linkshell

// Accepts a pending Raise (as a player clicking Accept on the raise menu).
// False if the bot isn't dead or nobody has raised it.
auto AcceptBotRaise(uint32 charId) -> bool;

// Uses a weapon skill on the bot's current target, if it's engaged with >= 1000
// TP: wsId if given (and known), otherwise the best it knows for its main
// weapon (highest skill requirement). Goes through
// CPlayerController::WeaponSkill (TP, range, target checks). Returns the
// weapon skill id used, or 0.
auto UseBotWeaponSkill(uint32 charId, uint16 wsId = 0) -> uint16;

// A ranged attack (/ra) at mobId - 0 = its battle target. Not at someone
// else's claim, and within 24 yalms. Firing at an unclaimed mob claims it (a
// pull). False if it can't shoot right now.
auto UseBotRangedAttack(uint32 charId, uint32 mobId = 0) -> bool;

// ---- Skillchains and magic bursts (Phase 4) ---------------------------------

struct BotWeaponSkill
{
    uint16               id;
    uint16               skillLevel;  // skill needed - a rough strength proxy (higher = stronger)
    std::string          name;        // as a person writes it ("Fast Blade")
    std::array<uint8, 3> properties;  // SKILLCHAIN_ELEMENT properties (0 = none)
};

// Weapon skills the bot knows for its current main weapon.
auto GetBotWeaponSkills(uint32 charId) -> std::vector<BotWeaponSkill>;

struct BotSkillchainWindow
{
    bool                 closed;        // a skillchain has gone off (tier > 0) - magic burst time
    uint8                tier;          // 0 = opened only; 1-4 = the skillchain's level
    uint8                element;       // closed: the skillchain (SKILLCHAIN_ELEMENT)
    std::array<uint8, 3> properties;    // opened: the opener's properties
    uint32               ageMs;         // since the last weapon skill landed
    uint32               remainingMs;   // until the window closes
    std::vector<uint8>   burstElements; // closed: spell elements that magic burst (ELEMENT)
};

// The skillchain window on the bot's current target (its Skillchain status
// effect - the same one the engine's skillchain resolution reads), if any.
auto GetBotTargetSkillchain(uint32 charId) -> std::optional<BotSkillchainWindow>;

// What wsId would close into on the bot's target right now: { element, tier },
// or { 0, 0 } if nothing (no window, still inside the 3s before a window
// opens, or no matching properties). Read-only - nothing is applied.
auto PredictBotSkillchain(uint32 charId, uint16 wsId) -> std::pair<uint8, uint8>;

// The skillchain closerWs would make after openerWs: { element, tier } or { 0, 0 }.
auto SkillchainBetween(uint16 openerWs, uint16 closerWs) -> std::pair<uint8, uint8>;

struct BotAbility
{
    uint16 id;
    bool   ready;     // learned and off recast
    bool   onEnemy;   // targets the enemy (otherwise self)
};

// Job abilities the bot has learned on its current jobs, minus SP abilities
// (two-hours - recast group 0). Which to use, and when, is xi.worldbots policy.
auto GetBotAbilities(uint32 charId) -> std::vector<BotAbility>;

// Uses abilityId on the bot's current target (enemy-targeted abilities) or on
// itself. Goes through CPlayerController::Ability (recast, state checks), after
// checking the bot has actually learned it. Returns true if it was used.
auto UseBotAbility(uint32 charId, uint16 abilityId, uint32 targetId = 0) -> bool; // targetId: a party member, for one that allows it (Curing Waltz)

// A dead bot returns to its home point: revived at full HP/MP (as the real
// home-point menu does), then moved there with the bot-safe teleport. Returns
// false if the bot isn't a live, dead bot.
auto HomepointBot(uint32 charId) -> bool;

// ---- Spellcasting (Phase 3) -------------------------------------------------

struct BotSpell
{
    uint16 id;
    uint16 mpCost;
    uint8  skill;   // xi::SkillType (healing, enhancing, enfeebling, elemental, ...)
    uint8  group;   // SPELLGROUP (white, black, song, ninjutsu, ...)
    bool   onEnemy; // can target an enemy (otherwise self/party)
    bool   ready;   // off recast
    uint8  element; // ELEMENT (fire, ice, ... - for magic bursts)
    std::string name; // as a person writes it ("Cure II")
};

// Spells the bot knows and can cast at its current main/sub job levels - the
// same job/level gate a player's spell list uses (spell::CanUseSpell). Not
// cheap (runs the spell checks for every learned spell): xi.worldbots caches
// it and refreshes after level-ups and inventory checks. `ready` is a snapshot.
auto GetBotSpells(uint32 charId) -> std::vector<BotSpell>;

enum class BotCastResult : uint8
{
    Cast      = 0, // started casting
    NotReady  = 1, // on recast, or the bot can't act right now (already casting, stunned...)
    NoMP      = 2, // not enough MP
    NoTarget  = 3, // enemy spell with no battle target, or target out of range
    Invalid   = 4, // not a live bot, unknown spell, or one it can't cast
};

// Casts spellId through CPlayerController::Cast (the player path: recast, MP,
// silence, range and target checks all apply). Enemy spells go at the bot's
// current battle target. Other spells go at the bot itself, or - with a
// targetId - at that party member, if the spell can target party members and
// they're alive and in range. Stops any walk first - moving interrupts a spell.
auto CastBotSpell(uint32 charId, uint16 spellId, uint32 targetId = 0) -> BotCastResult;

// True while the bot is casting (it can't act otherwise until it finishes).
auto IsBotCasting(uint32 charId) -> bool;

// A bot Bard's song goes to the party members it's meant for, not whoever
// stands in its area (worldbots_songs.lua): set just before CastBotSpell,
// for that song only. When the song goes off (CBattleEntity::OnCastFinished)
// its targets are exactly these - alive, in the zone, within kSongReach.
void SetBotSongTargets(uint32 charId, uint16 spellId, const std::vector<uint32>& targetIds);

// For OnCastFinished: the song's chosen targets, if the caster is a bot with
// a list for this spell (consumed). nullopt = the normal area targets.
auto TakeBotSongTargets(CBattleEntity* PCaster, CSpell* PSpell) -> std::optional<std::vector<CBattleEntity*>>;

// The same for an area job ability - a Corsair's Phantom Roll reaching its
// party (worldbots_corsair.lua), not only who stands within its 8 yalms.
void SetBotAbilityTargets(uint32 charId, uint16 abilityId, const std::vector<uint32>& targetIds);
auto TakeBotAbilityTargets(CBattleEntity* PCaster, uint16 abilityId) -> std::optional<std::vector<CBattleEntity*>>;

// How close a bot closes in on its battle target. 0 (the default) = melee
// range; anything else = stay about that many yalms away (casters), only
// moving in if the target is further than that. See CWorldBotController.
void SetBotCombatRange(uint32 charId, float yalms);

// Fight from behind its target for this many seconds (Sneak Attack). 0 = stop.
// Fight from a stance round the target for this long: angleDegrees from its
// facing (180 = behind - the default; 0 = in front; 90/270 = its sides).
void SetBotFlank(uint32 charId, uint32 seconds, float angleDegrees = 180.0f);

// Fight from behind this party member (as the target sees it) for `seconds`:
// a THF lining up Trick Attack. allyId 0 = stop.
void SetBotTrickAttack(uint32 charId, uint32 allyId, uint32 seconds);

// ---- Travel safety (Phase 3) -----------------------------------------------

struct BotThreat
{
    uint32     mobId;
    position_t pos;
    float      distance;
    bool       sight;         // detects by sight (Invisible counters it)
    bool       sound;         // detects by sound (Sneak counters it)
    bool       trueDetection; // sees through Sneak/Invisible
    float      sightRange;
    float      soundRange;
};

// Mobs within radius that would aggro the bot and are too strong for it to
// want to fight (tougher than prey - see IsBotPrey), nearest first. Uses the
// same aggression checks a mob's own aggro routine does (aggressive, not
// neutral, not busy, not underground) and its detection mods.
auto ScanBotThreats(uint32 charId, float radius, uint8 partySize = 1) -> std::vector<BotThreat>;

// Every mob within radius that would aggro the bot - prey included (a bot on
// its way somewhere, or a puller on its way out, hides from those too) - with
// what it is: prey for the bot or not, a linker, an NM. Nearest first.
// excludeId: leave that mob out (the puller's own target).
struct BotDanger : BotThreat
{
    bool prey;  // in the bot's (party's) prey band: one it could fight
    bool links; // links with others nearby when attacked
    bool nm;    // a notorious monster
};

auto ScanBotDangers(uint32 charId, float radius, uint8 partySize = 1, uint32 excludeId = 0) -> std::vector<BotDanger>;

// Uses the first itemId in the bot's inventory on itself (Silent Oil, Prism
// Powder, potions...) through CPlayerController::UseItem. Returns true if the
// item use started.
auto UseBotItem(uint32 charId, uint16 itemId) -> bool;

// True if the bot carries at least one itemId in its inventory.
auto BotHasItem(uint32 charId, uint16 itemId) -> bool;

// Stops any walk in progress (e.g. to wait for a roaming mob to pass).
void StopBot(uint32 charId);

// Plays an emote (Emote id: wave, cheer, bow...) through the real emote
// handler (GP_CLI_COMMAND_MOTION), at targetId (a char or mob in the zone) or
// at nobody. textToo: also show the emote's chat text, as a player's
// /emote does by default.
auto BotEmote(uint32 charId, uint8 emote, uint32 targetId, bool textToo) -> bool;

// Real players (not bots) within radius of the bot, nearest first (char ids).
auto GetRealPlayersNearBot(uint32 charId, float radius) -> std::vector<uint32>;

// How many real players are within radius of a point in a zone.
auto CountRealPlayersNear(uint16 zoneId, const position_t& pos, float radius) -> uint32;

// The /away flag (shown in /sea and over the character), as the client's
// /away toggle sets it (GP_CLI_COMMAND_CONFIG).
void SetBotAway(uint32 charId, bool away);

} // namespace botutils
