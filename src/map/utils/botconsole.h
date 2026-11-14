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

// World bot console: run !worldbot commands without being in game.
//
// Anything that can write to the database (the website's GM console,
// tools/web_creator/console.py) queues a command as a row in
// `world_bot_commands`. The map engine polls the table every couple of
// seconds, claims each pending row, runs it through
// xi.worldbots.console.run (scripts/globals/worldbots_console.lua) - the same
// !worldbot command a GM types, with a stand-in "player" that collects what it
// prints - and writes the output back to the row.
//
// Without a GM in game there's no position or zone: create uses a random
// starting city, goal all and lines take a zone id, and populate ... here
// reports that it needs a GM in game.
namespace botutils
{

// At startup: creates the table if it's missing, fails commands left running
// by a crash, expires stale pending ones and prunes old finished rows.
void RecoverBotConsole();

// Runs queued commands (every couple of seconds from the map engine).
void PollBotConsole();

} // namespace botutils
