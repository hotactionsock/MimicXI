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

#include <optional>
#include <string>

class CBasicPacket;
class CCharEntity;

// Live view of world bots for the website (tools/web_creator: watch.html).
//
// The website asks to watch a bot by writing world_bot_watch (charid,
// until_ts) - refreshed every few seconds while the page is open. Every
// couple of seconds the map engine writes a snapshot of each watched bot it
// hosts to world_bot_live: where it is, HP/MP/TP, what it's doing and
// fighting, the mobs and characters around it, and the zone lines in its
// zone, as JSON. Only watched bots cost anything; nothing is written for the
// rest.
namespace botutils
{

// Writes snapshots for every bot being watched (map engine timer).
void UpdateBotWatch();

// The live stream (website botstream.py - the 3D viewer): for every watched
// bot, a frame of everything around it - position, facing, HP, animation,
// status - as a JSON datagram to 127.0.0.1:BOT_STREAM_PORT, with the look
// (race, face, gear models / monster model) of anything new or changed. Combat
// packets (CaptureBotBattlePacket) go out the moment they happen, too.
// Fire and forget: nothing listening costs nothing.
void UpdateBotStream();

// Is this bot being watched right now (as of the last update)? Lets the Lua
// AI spend effort on a debug note only for watched bots.
auto IsBotWatched(uint32 charId) -> bool;

// Battle log for the live view: a combat packet the game would have sent to
// this watched bot's client (0x028 actions, 0x029 / 0x02D battle messages) -
// kept if it involves the bot, its party or their pets, and sent with its
// snapshot as "battle" for the website to print as the in-game log would.
// Called from CCharEntity::pushPacket, where a bot's packets are dropped.
void CaptureBotBattlePacket(CCharEntity* PChar, CBasicPacket& packet);

// The Lua AI's own account of what a watched bot is doing (goal, travel,
// party state, recent decisions) - sent with its snapshot as "ai".
void SetBotWatchNote(uint32 charId, const std::string& note);

// Where a watched bot's party is camping - or heading to camp - for EXP: the
// zone, and the spot once its leader has picked one. Sent with its snapshot as
// "camp" for the live view's map pin. zoneId 0 = none.
void SetBotWatchCamp(uint32 charId, uint16 zoneId, std::optional<position_t> spot);

} // namespace botutils
