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

#include "botconsole.h"

#include "common/database.h"
#include "common/earth_time.h"
#include "common/logging.h"
#include "common/tracy.h"
#include "lua/luautils.h"

#include <string>
#include <utility>
#include <vector>

namespace botutils
{

namespace
{

constexpr std::size_t kMaxOutputBytes     = 60000;                // fits the TEXT column (64 KB)
constexpr uint32      kPendingExpirySec   = 10 * 60;              // queued while the server was down: don't run it late
constexpr uint32      kRetentionSec       = 30 * 24 * 60 * 60;    // finished rows kept this long

bool g_tableReady = false;

// The table is normally created by sql/world_bot_commands.sql; create it here
// too so an existing database needs no migration step. (No ';' - the query
// validator rejects it.)
auto EnsureTable() -> bool
{
    if (g_tableReady)
    {
        return true;
    }

    g_tableReady = db::preparedStmt("CREATE TABLE IF NOT EXISTS world_bot_commands ("
                                    "  id       int(10) unsigned NOT NULL AUTO_INCREMENT,"
                                    "  created  int(10) unsigned NOT NULL,"
                                    "  source   varchar(32)      NOT NULL DEFAULT '',"
                                    "  command  varchar(255)     NOT NULL,"
                                    "  status   varchar(8)       NOT NULL DEFAULT 'pending',"
                                    "  started  int(10) unsigned NOT NULL DEFAULT 0,"
                                    "  finished int(10) unsigned NOT NULL DEFAULT 0,"
                                    "  output   text             NULL,"
                                    "  PRIMARY KEY (id),"
                                    "  KEY status (status)"
                                    ") ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci") != nullptr;

    if (!g_tableReady)
    {
        ShowError("World bot console: could not create the world_bot_commands table.");
    }

    return g_tableReady;
}

// Runs one command through xi.worldbots.console.run: (ok, output).
auto RunCommand(const std::string& command) -> std::pair<bool, std::string>
{
    auto run = luautils::detail::findGlobalLuaFunction("xi.worldbots.console.run");
    if (!run.valid())
    {
        return { false, "The console script isn't loaded (scripts/globals/worldbots_console.lua)." };
    }

    const auto result = run(command);
    if (!result.valid())
    {
        sol::error err = result;
        return { false, std::string("Lua error: ") + err.what() };
    }

    const sol::object okObject     = result.get<sol::object>(0);
    const sol::object outputObject = result.get<sol::object>(1);

    const bool  ok     = okObject.is<bool>() && okObject.as<bool>();
    std::string output = outputObject.is<std::string>() ? outputObject.as<std::string>() : std::string{};
    return { ok, std::move(output) };
}

void ExpireStalePending(uint32 now)
{
    db::preparedStmt("UPDATE world_bot_commands SET status = 'failed', finished = ?, "
                     "output = 'Expired: the map server did not pick this up within 10 minutes (was it running?).' "
                     "WHERE status = 'pending' AND created < ?",
                     now, now - kPendingExpirySec);
}

} // namespace

void RecoverBotConsole()
{
    TracyZoneScoped;

    if (!EnsureTable())
    {
        return;
    }

    const uint32 now = earth_time::timestamp();

    db::preparedStmt("UPDATE world_bot_commands SET status = 'failed', finished = ?, "
                     "output = CONCAT(COALESCE(output, ''), 'The map server stopped before this finished.') "
                     "WHERE status = 'running'",
                     now);

    ExpireStalePending(now);

    db::preparedStmt("DELETE FROM world_bot_commands WHERE status IN ('done', 'failed') AND finished < ?", now - kRetentionSec);
}

void PollBotConsole()
{
    TracyZoneScoped;

    if (!EnsureTable())
    {
        return;
    }

    const uint32 now = earth_time::timestamp();
    ExpireStalePending(now);

    // Read the queue first: the commands run Lua that queries the database too.
    std::vector<std::pair<uint32, std::string>> queued;
    {
        const auto rset = db::preparedStmt("SELECT id, command FROM world_bot_commands WHERE status = 'pending' ORDER BY id LIMIT 5");
        if (rset)
        {
            while (rset->next())
            {
                queued.emplace_back(rset->get<uint32>("id"), rset->get<std::string>("command"));
            }
        }
    }

    for (const auto& [id, command] : queued)
    {
        // Claim it - if another map process got there first, leave it.
        const auto claim = db::preparedStmt("UPDATE world_bot_commands SET status = 'running', started = ? WHERE id = ? AND status = 'pending'",
                                            earth_time::timestamp(), id);
        if (!claim || claim->rowsAffected() == 0)
        {
            continue;
        }

        ShowInfoFmt("World bot console: running #{}: !worldbot {}", id, command);

        auto [ok, output] = RunCommand(command);
        if (output.size() > kMaxOutputBytes)
        {
            output.resize(kMaxOutputBytes);
            output += "\n... (output cut short)";
        }

        const std::string status = ok ? "done" : "failed";
        if (!db::preparedStmt("UPDATE world_bot_commands SET status = ?, output = ?, finished = ? WHERE id = ?", status, output,
                              earth_time::timestamp(), id))
        {
            ShowErrorFmt("World bot console: could not save the result of command #{}.", id);
        }
    }
}

} // namespace botutils
