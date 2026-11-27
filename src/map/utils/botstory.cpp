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

#include "botstory.h"

#include "common/database.h"
#include "common/earth_time.h"
#include "common/logging.h"
#include "common/tracy.h"

#include <algorithm>
#include <stdexcept>

namespace botutils
{

namespace
{
constexpr float kWeightMax = 100.0f;

auto now() -> uint32
{
    return static_cast<uint32>(earth_time::timestamp());
}
} // namespace

auto RememberBotStory(uint32 charId, uint8 kind, uint32 ref, const std::string& tag, float delta, uint64 logId) -> float
{
    TracyZoneScoped;

    if (charId == 0 || tag.empty() || tag.size() > 24)
    {
        return 0.0f;
    }

    float weight = 0.0f;
    if (const auto rset = db::preparedStmt("SELECT weight FROM world_bot_story_memory WHERE charid = ? AND kind = ? AND ref = ? AND tag = ? LIMIT 1",
                                           charId, kind, ref, tag);
        rset && rset->next())
    {
        weight = rset->get<float>("weight");
    }
    weight = std::clamp(weight + delta, -kWeightMax, kWeightMax);

    if (!db::preparedStmt("INSERT INTO world_bot_story_memory (charid, kind, ref, tag, weight, ts, log_id) VALUES (?, ?, ?, ?, ?, ?, ?) "
                          "ON DUPLICATE KEY UPDATE weight = VALUES(weight), ts = VALUES(ts), log_id = IF(VALUES(log_id) > 0, VALUES(log_id), log_id)",
                          charId, kind, ref, tag, weight, now(), logId))
    {
        ShowWarning("RememberBotStory: write failed for charid %u (%s)", charId, tag.c_str());
    }
    return weight;
}

auto GetBotStoryMemories(uint32 charId, uint8 kind, uint32 ref) -> std::vector<BotStoryMemory>
{
    TracyZoneScoped;

    std::vector<BotStoryMemory> out;
    const auto rset = db::preparedStmt("SELECT kind, ref, tag, weight, ts FROM world_bot_story_memory "
                                       "WHERE charid = ? AND (? = 0 OR kind = ?) AND (? = 0 OR ref = ?) ORDER BY ABS(weight) DESC LIMIT 200",
                                       charId, kind, kind, ref, ref);
    while (rset && rset->next())
    {
        out.push_back({ rset->get<uint8>("kind"), rset->get<uint32>("ref"), rset->get<std::string>("tag"), rset->get<float>("weight"),
                        rset->get<uint32>("ts") });
    }
    return out;
}

auto GetBotStoryRememberedBy(uint8 kind, uint32 ref, const std::string& tag) -> std::vector<std::pair<uint32, float>>
{
    TracyZoneScoped;

    std::vector<std::pair<uint32, float>> out;
    const auto rset = db::preparedStmt("SELECT charid, weight FROM world_bot_story_memory WHERE kind = ? AND ref = ? AND tag = ? ORDER BY weight DESC LIMIT 100",
                                       kind, ref, tag);
    while (rset && rset->next())
    {
        out.emplace_back(rset->get<uint32>("charid"), rset->get<float>("weight"));
    }
    return out;
}

void DecayBotStoryMemories(float factor, float minWeight)
{
    TracyZoneScoped;

    factor    = std::clamp(factor, 0.0f, 1.0f);
    minWeight = std::max(0.0f, minWeight);
    db::preparedStmt("UPDATE world_bot_story_memory SET weight = weight * ?", factor);
    db::preparedStmt("DELETE FROM world_bot_story_memory WHERE ABS(weight) < ?", minWeight);
}

void SetBotDesire(uint32 charId, const std::string& kind, const std::string& target, float strength)
{
    TracyZoneScoped;

    if (charId == 0 || kind.empty() || kind.size() > 16 || target.size() > 48)
    {
        return;
    }
    if (strength <= 0.0f)
    {
        db::preparedStmt("DELETE FROM world_bot_story_desires WHERE charid = ? AND kind = ? AND target = ?", charId, kind, target);
        return;
    }
    const uint32 t = now();
    db::preparedStmt("INSERT INTO world_bot_story_desires (charid, kind, target, strength, since, updated) VALUES (?, ?, ?, ?, ?, ?) "
                     "ON DUPLICATE KEY UPDATE strength = VALUES(strength), updated = VALUES(updated)",
                     charId, kind, target, std::min(strength, kWeightMax), t, t);
}

auto GetBotDesires(uint32 charId) -> std::vector<BotStoryDesire>
{
    TracyZoneScoped;

    std::vector<BotStoryDesire> out;
    const auto rset = db::preparedStmt("SELECT kind, target, strength, since FROM world_bot_story_desires WHERE charid = ? ORDER BY strength DESC LIMIT 50", charId);
    while (rset && rset->next())
    {
        out.push_back({ rset->get<std::string>("kind"), rset->get<std::string>("target"), rset->get<float>("strength"), rset->get<uint32>("since") });
    }
    return out;
}

auto StartBotThread(const std::string& kind, uint32 owner, const std::string& cast, const std::string& stage, const std::string& title,
                    const std::string& data) -> uint32
{
    TracyZoneScoped;

    uint32     id = 0;
    const auto t  = now();
    // (one connection for the INSERT and its LAST_INSERT_ID - see warehouseutils)
    db::transaction(
        [&]()
        {
            if (!db::preparedStmt("INSERT INTO world_bot_story_threads (kind, owner, cast, stage, title, data, started, updated) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
                                  kind.substr(0, 24), owner, cast.substr(0, 255), stage.substr(0, 24), title.substr(0, 160), data, t, t))
            {
                throw std::runtime_error("world_bot_story_threads insert failed");
            }
            if (const auto rset = db::preparedStmt("SELECT LAST_INSERT_ID() AS id"); rset && rset->next())
            {
                id = rset->get<uint32>("id");
            }
        });
    return id;
}

void UpdateBotThread(uint32 id, const std::string& stage, const std::string& title, const std::string& data, uint32 ended,
                     const std::string& outcome)
{
    TracyZoneScoped;

    if (id == 0)
    {
        return;
    }
    db::preparedStmt("UPDATE world_bot_story_threads SET stage = ?, title = ?, data = ?, updated = ?, ended = ?, outcome = ? WHERE id = ?",
                     stage.substr(0, 24), title.substr(0, 160), data, now(), ended, outcome.substr(0, 64), id);
}

auto GetBotThreads(uint32 charId, bool openOnly, uint16 limit) -> std::vector<BotStoryThread>
{
    TracyZoneScoped;

    std::vector<BotStoryThread> out;
    // (its own, or one it's in the cast of: ",12," in ",cast,")
    const auto needle = std::string(",") + std::to_string(charId) + ",";
    const auto rset   = db::preparedStmt("SELECT id, kind, owner, cast, stage, title, data, started, updated, ended, outcome FROM world_bot_story_threads "
                                         "WHERE (owner = ? OR INSTR(CONCAT(',', cast, ','), ?) > 0) AND (? = 0 OR ended = 0) ORDER BY updated DESC LIMIT ?",
                                         charId, needle, openOnly ? 1 : 0, std::max<uint16>(1, limit));
    while (rset && rset->next())
    {
        out.push_back({ rset->get<uint32>("id"), rset->get<std::string>("kind"), rset->get<uint32>("owner"), rset->get<std::string>("cast"),
                        rset->get<std::string>("stage"), rset->get<std::string>("title"), rset->get<std::string>("data"), rset->get<uint32>("started"),
                        rset->get<uint32>("updated"), rset->get<uint32>("ended"), rset->get<std::string>("outcome") });
    }
    return out;
}

} // namespace botutils
