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
#include <optional>
#include <vector>

// Jobs for world bots (see botutils.h): what a bot has levelled and unlocked,
// unlocking jobs, and changing jobs. Which jobs to play, and when, is
// xi.worldbots policy (scripts/globals/worldbots_jobs.lua).
namespace botutils
{

struct BotJobInfo
{
    uint8                 mainJob{};
    uint8                 subJob{};
    bool                  subjobUnlocked{};
    std::array<uint8, 32> levels{};   // [job id] -> level (0 = never played)
    std::array<bool, 32>  unlocked{}; // [job id] -> unlocked
};

auto GetBotJobInfo(uint32 charId) -> std::optional<BotJobInfo>;

// Unlocks a job (or, for job 0, the ability to set a subjob) - the same change
// the unlock quests make (CLuaBaseEntity::unlockJob). A stand-in for bots doing
// those quests themselves, which comes in a later phase.
auto UnlockBotJob(uint32 charId, uint8 job) -> bool;

// Changes main and/or sub job (0 = leave unchanged) through the real job-change
// handler (GP_CLI_COMMAND_MYROOM_JOB), so equipment, stats, traits, abilities and
// recasts all update exactly as for a player. Like a player in their Mog House,
// the bot must be standing at a Mog House entrance. Returns false if not.
auto ChangeBotJobs(uint32 charId, uint8 mainJob, uint8 subJob) -> bool;

// Merits (limit points earned at 75 - charutils::AddExperiencePoints).
struct BotMerit
{
    uint16 id{};
    uint16 category{};    // the merit's category id (xi.meritCategory)
    uint8  count{};       // upgrades bought
    uint8  upgrade{};     // most upgrades it can have
    uint8  next{};        // merit points the next upgrade costs
    uint32 jobs{};        // bitmask (1 << (job - 1)) of jobs it works for; 0 = every job
    uint32 value{};       // effect per upgrade
    uint16 categoryUsed{};
    uint16 categoryMax{};
};

struct BotMeritInfo
{
    uint8                 points{}; // merit points to spend
    uint16                limit{};  // limit points towards the next one
    std::vector<BotMerit> merits;
};

auto GetBotMerits(uint32 charId) -> std::optional<BotMeritInfo>;

// Buys one upgrade of a merit, as the merit menu does (GP_CLI_COMMAND_MERITS
// EditMode Raise: CMeritPoints::RaiseMerit checks the cost and the merit's cap -
// but not its category's: bots can max every merit in time), then
// saves it and recalculates skills, stats, abilities and traits. A stand-in
// for the Mog House menu, like UnlockBotJob for the unlock quests. True if
// it was bought.
auto RaiseBotMerit(uint32 charId, uint16 meritId) -> bool;

// Blue Magic (BLU main or sub): the spells it has learned (from monsters -
// blueutils::TryLearningSpells, as for players) and which are set.
struct BotBlueSpell
{
    uint16 id{};
    uint8  level{};  // the BLU level it can be set at
    uint8  points{}; // set points it costs
    bool   set{};
};

struct BotBlueInfo
{
    uint8                     slots{};  // spell slots at its level
    uint8                     points{}; // set points at its level
    std::vector<BotBlueSpell> learned;
};

auto GetBotBlueSpells(uint32 charId) -> std::optional<BotBlueInfo>;

// Sets exactly these spells (best first; any that don't fit - points,
// slots, level - are skipped), as the set-spells menu does
// (GP_CLI_COMMAND_EXTENDED_JOB): clears the current set, sets each, saves,
// rebuilds traits, and puts the 60s recast on the set spells. Out of combat
// only. Returns how many were set.
auto SetBotBlueSpells(uint32 charId, const std::vector<uint16>& spellIds) -> uint8;

// The bot's lifetime main job (world_bots.career_job; 0 = not chosen yet).
auto GetBotCareerJob(uint32 charId) -> uint8;
void SetBotCareerJob(uint32 charId, uint8 job);

} // namespace botutils
