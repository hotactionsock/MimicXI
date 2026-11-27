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
#include <vector>

// Storylines (scripts/globals/worldbots_story.lua): what world bots remember
// about each other and the world, what they want beyond their current goal,
// and the arcs (threads) they live through - kept in sql/world_bot_story.sql's
// tables so they survive restarts and the website can show them. Story events
// are rare (a few per bot an hour), so these write straight through.
namespace botutils
{

// What a memory is about (world_bot_story_memory.kind).
enum class BotStoryKind : uint8
{
    Person    = 1, // ref = charid
    Zone      = 2, // ref = zone id
    Job       = 3, // ref = job id
    Item      = 4, // ref = item id
    Linkshell = 5, // ref = linkshell number
};

struct BotStoryMemory
{
    uint8       kind;
    uint32      ref;
    std::string tag;
    float       weight;
    uint32      ts;
};

struct BotStoryDesire
{
    std::string kind;
    std::string target;
    float       strength;
    uint32      since;
};

struct BotStoryThread
{
    uint32      id;
    std::string kind;
    uint32      owner;
    std::string cast; // comma-separated charids
    std::string stage;
    std::string title;
    std::string data;
    uint32      started;
    uint32      updated;
    uint32      ended;
    std::string outcome;
};

// Adds delta to a memory's weight (clamped to +/-100; created if new). Returns
// the new weight. logId: the world_bot_log line behind it (0: none).
auto RememberBotStory(uint32 charId, uint8 kind, uint32 ref, const std::string& tag, float delta, uint64 logId) -> float;
// Its memories - kind 0 / ref 0: any.
auto GetBotStoryMemories(uint32 charId, uint8 kind, uint32 ref) -> std::vector<BotStoryMemory>;
// Who/what remembers this tag about ref (kind/ref): "everyone who calls X a mentor".
auto GetBotStoryRememberedBy(uint8 kind, uint32 ref, const std::string& tag) -> std::vector<std::pair<uint32, float>>;
// Every memory's weight times factor; anything under minWeight (either sign) is forgotten.
void DecayBotStoryMemories(float factor, float minWeight);

// A desire's strength (<= 0: dropped).
void SetBotDesire(uint32 charId, const std::string& kind, const std::string& target, float strength);
auto GetBotDesires(uint32 charId) -> std::vector<BotStoryDesire>;

// A new thread: its id (0 on failure).
auto StartBotThread(const std::string& kind, uint32 owner, const std::string& cast, const std::string& stage, const std::string& title,
                    const std::string& data) -> uint32;
// Moves a thread on; ended > 0 closes it with outcome.
void UpdateBotThread(uint32 id, const std::string& stage, const std::string& title, const std::string& data, uint32 ended,
                     const std::string& outcome);
// Threads it owns or is in the cast of, newest first (openOnly: not ended).
auto GetBotThreads(uint32 charId, bool openOnly, uint16 limit) -> std::vector<BotStoryThread>;

} // namespace botutils
