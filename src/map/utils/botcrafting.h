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

#include <array>
#include <unordered_map>
#include <utility>
#include <vector>

// World bots crafting (scripts/globals/worldbots_craft.lua): the recipe book,
// a bot's craft skills, and synthesis through the real client request
// (GP_CLI_COMMAND_COMBINE_ASK) - the engine does the rest: success, HQ,
// breaks, skill-ups (synthutils), all as for players.
namespace botutils
{

// The eight guild crafts, in synth_recipes column order (Woodworking .. Cooking).
constexpr uint8 kCraftCount = 8;

struct BotRecipe
{
    uint32                                id{};
    std::array<uint8, kCraftCount>        levels{};      // required level per craft (0 = not involved)
    uint16                                crystal{};
    std::vector<std::pair<uint16, uint8>> ingredients{}; // item id, how many
    uint16                                result{};
    uint8                                 resultQty{};
};

struct BotCraftSkill
{
    float level{}; // real skill (no image support / gear), e.g. 12.4
    uint8 rank{};  // guild rank: 0 Amateur, 1 Recruit, 2 Initiate...
    uint8 cap{};   // skill cap for the rank: (rank + 1) * 10
};

// Craft skills of a bot, Woodworking .. Cooking.
auto GetBotCraftSkills(uint32 charId) -> std::array<BotCraftSkill, kCraftCount>;

// Recipes whose level in craft (0 = Woodworking .. 7 = Cooking) lies in
// [minLevel, maxLevel]: no desynthesis, none needing a key item, made with a
// plain elemental crystal. Static data, read once.
auto FindBotRecipes(uint8 craft, uint8 minLevel, uint8 maxLevel) -> std::vector<const BotRecipe*>;

auto GetBotRecipe(uint32 recipeId) -> const BotRecipe*;

// Starts a synthesis of the recipe from what the bot carries in its
// inventory (crystal + ingredients), through the real client request. False
// if anything is missing, it's still busy, or the last synth was under 15s ago.
auto StartBotSynth(uint32 charId, uint32 recipeId) -> bool;

// Mid-synthesis (the animation is still running)?
auto IsBotSynthing(uint32 charId) -> bool;

// How many bots have each main craft ('[WB]CraftMain' char var: 49..56 a craft
// skill id, 99 = not a crafter); key 0 = all bots.
auto GetBotCraftCounts() -> std::unordered_map<uint8, uint32>;

// Items it keeps outside its inventory: the bags it carries everywhere (Case,
// Satchel, Sack) and, with home, the Safe, Safe 2, Storage and Locker.
// item id -> quantity.
auto GetBotStoredCounts(uint32 charId, bool home) -> std::unordered_map<uint16, uint32>;

// Moves up to the asked quantities into its inventory from those same
// containers (home: at its Mog House, so the Safe and Storage open), through
// the real item-move handler. Returns the units moved.
auto RetrieveBotItems(uint32 charId, const std::unordered_map<uint16, uint32>& want, bool home) -> uint32;

// Is the item the result of some recipe? Crafted goods are kept for the
// Auction House, never sold to a vendor (botinventory isKeptLoot).
auto IsSynthResult(uint16 itemId) -> bool;

} // namespace botutils
