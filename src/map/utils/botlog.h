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

#include <string>

// Activity log for world bots: every bot records what it does - created,
// levelled, changed jobs, learned a spell, obtained or sold items, joined a
// party, died... - as rows in `world_bot_log`, so a website can show each
// bot's life story. Each row carries a ready-to-show sentence ("Testbot
// learned Cure") plus the same facts as JSON for linking/filtering.
//
// Rows are queued in memory and written in one transaction every few seconds
// (FlushBotLog), so thousands of bots don't hammer the database. How much is
// recorded is set by map.WORLDBOTS_LOG_LEVEL. A bot's rows are kept for as
// long as the bot exists, and deleted with it (DeleteBotLog).
namespace botutils
{

enum class BotLogLevel : uint8
{
    Milestone = 1, // creation, level-ups, job changes and unlocks, deaths, retirement
    Notable   = 2, // gear and spells gained, items obtained/sold, travel, parties, hunt summaries
    Detail    = 3, // the small stuff: junk tossed, items used, skillchains, magic bursts
};

// True if events at this level are being recorded.
auto BotLogEnabled(BotLogLevel level) -> bool;

// Queues one event. category groups events ("lifecycle", "level", "job",
// "gear", "item", "magic", "travel", "party", "combat", "death"); event is a
// stable key the website can switch on ("level_up", "obtained", ...);
// message is the sentence to show; dataJson a JSON object of the facts.
void LogBotEvent(uint32 charId, BotLogLevel level, const std::string& category, const std::string& event, const std::string& message,
                 const std::string& dataJson = "{}");

// Writes queued events (every few seconds from the map engine).
void FlushBotLog();

// Deletes rows left behind by bots that no longer exist (at startup, then
// every few hours). A live bot's history is never pruned.
void PruneBotLog();

// Forgets everything logged for charId: its rows, anything still queued, and
// its running hunt tally. For deleting a bot - and for a new bot, so it never
// inherits the history of a deleted character that had the same charid.
void DeleteBotLog(uint32 charId);

// "Goblin_Thug" -> "Goblin Thug", "bat_wing" -> "Bat Wing": engine internal
// names as a person would write them.
auto HumanName(const std::string& internalName) -> std::string;

// A job's full name ("Paladin"), or "" for none.
auto JobFullName(uint8 job) -> std::string;

// Escapes a string for embedding in JSON.
auto JsonEscape(const std::string& text) -> std::string;

// Hunt progress since the last Take: EXP from kills is noted by the engine
// (charutils::AddExperiencePoints); xi.worldbots turns it into a summary line.
void NoteBotHunt(uint32 charId, uint32 exp, bool kill);

struct BotHuntProgress
{
    uint32 kills{};
    uint32 exp{};
};

auto TakeBotHuntProgress(uint32 charId) -> BotHuntProgress;

// Running totals since the map server started (never reset - Take doesn't
// touch them): for measuring EXP/hour over a stretch, e.g. a party's.
auto GetBotHuntTotal(uint32 charId) -> BotHuntProgress;

} // namespace botutils
