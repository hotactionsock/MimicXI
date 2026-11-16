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

#include "common/ipp.h"
#include <map>
#include <memory>
#include <vector>

class CZone;
class CCharEntity;
class Scheduler;
struct MapSession;

class MapSessionContainer
{
public:
    explicit MapSessionContainer(Scheduler& scheduler);

    auto createSession(IPP ipp) -> MapSession*;
    auto createPendingSession(uint32 charId) -> MapSession*;

    auto getSessionByIPP(IPP ipp) -> MapSession*;
    auto getSessionByIPP(uint64 ipp) -> MapSession*;
    auto getSessionByChar(CCharEntity* PChar) -> MapSession*;
    auto getSessionByCharId(uint32 charId) -> MapSession*;
    auto getPendingSessionByCharId(uint32 charId) -> MapSession*;
    auto getSessionByAccountId(uint32 accountId) -> MapSession*;
    auto getSessionByCharName(const std::string& name) -> MapSession*;

    void cleanupSessions(IPP mapIPP);

    void destroySession(IPP ipp);
    void destroySession(MapSession* map_session_data);
    void destroyPendingSession(MapSession* map_session_data);
    void destroyPendingSession(uint32 charId);

    // World bots' closed sessions (a zone change, a log-off) are kept here,
    // their characters unlinked (CCharEntity::releaseLinks) but not freed,
    // until this runs: called after each world bots' zone tick and on every
    // session cleanup. Bots zone and log off from inside the Lua zone tick,
    // which goes on using the character objects it was handed - freed on the
    // spot, that was a use-after-free (the HasItem / HasStatusEffect crashes
    // in OnWorldBotsZoneTick).
    void reapDetachedBots();

private:
    std::vector<std::unique_ptr<MapSession>>      detachedBots_;
    Scheduler&                                    scheduler_;
    std::map<IPP, std::unique_ptr<MapSession>>    sessions_;         // Confirmed sessions mapped by IP
    std::map<uint32, std::unique_ptr<MapSession>> pending_sessions_; // Pending sessions notified via IPC that a character may be arriving
};
