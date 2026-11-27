/*
===========================================================================

  Copyright (c) 2026 LandSandBoat Dev Teams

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

#include "common/mmo.h"

#include <common/types/maybe.h>
#include <utility>
#include <vector>

// isPartial marks a path that stopped short of `end` because the poly buffer ran out, so callers can chunk.
struct PathResult
{
    std::vector<pathpoint_t> points;
    bool                     isPartial{ false };
};

class NavMesh
{
public:
    virtual ~NavMesh() = default;

    virtual auto findPath(const position_t& start, const position_t& end) -> Maybe<PathResult>                                     = 0;

    // findPath's turning corners kept this far (yalms) from walls where there's
    // room - 0 (the default) is the plain shortest path, which hugs every wall
    // and corner. Set around one request (CPathFind: world bots walk the middle
    // of a corridor, as players do); mobs keep the plain path.
    virtual auto setWallClearance([[maybe_unused]] float yalms) -> void
    {
    }
    virtual auto findRandomPosition(const position_t& start, float maxRadius) const -> Maybe<position_t>                           = 0;
    virtual auto findAnyRandomPosition() const -> Maybe<position_t>                                                                = 0;
    virtual auto validPosition(const position_t& position) const -> bool                                                           = 0;
    virtual auto findClosestValidPoint(const position_t& position) const -> Maybe<position_t>                                      = 0;
    virtual auto findFurthestValidPoint(const position_t& startPosition, const position_t& endPosition) const -> Maybe<position_t> = 0;
    virtual auto snapToValidPosition(position_t& position) const -> void                                                           = 0;
    virtual auto moveAlongSurface(const position_t& start, const position_t& end, position_t& result) const -> bool                = 0;

    // The highest point (smallest FFXI y - y is inverted) of the navmesh
    // polygons the path from start to end crosses within `nearEnd` yalms of
    // `end` (0 = the whole path), or nullopt if there's no complete path.
    // Unlike findPath's waypoints this sees everything walked over - e.g. a
    // shop counter the path climbs just before arriving. Planning use only;
    // a mesh without polygons (NullNavMesh) has no answer.
    virtual auto pathPeak([[maybe_unused]] const position_t& start, [[maybe_unused]] const position_t& end,
                          [[maybe_unused]] float nearEnd) -> Maybe<float>
    {
        return std::nullopt;
    }

    // The corners of a complete route from start to end, however far - a much
    // bigger search than findPath's, which serves far targets in chunks that
    // each end at whatever is closest in a straight line (the top of a cliff
    // the route has to go round). nullopt = no complete route. Costly: for
    // occasional long walks (world bots), not per-tick movement.
    virtual auto findRoute([[maybe_unused]] const position_t& start, [[maybe_unused]] const position_t& end) const -> Maybe<std::vector<position_t>>
    {
        return std::nullopt;
    }

    // Which island of the navmesh `pos` is on: polygons joined by walkable
    // links share one, so two points with different islands have no route
    // between them at all (a cliff the mesh doesn't climb). 0 = unknown - no
    // polygon near it, or no navmesh. Labelled once, on first use.
    virtual auto islandOf([[maybe_unused]] const position_t& pos) const -> uint32
    {
        return 0;
    }
};
