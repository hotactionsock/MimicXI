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

#include <map/ai/helpers/pathfind/path_builder.h>

#include <map/roam_region.h>

#include <common/utils.h>
#include <common/xirand.h>

namespace pathfind
{

NavPathBuilder::NavPathBuilder(NavMesh& navMesh)
: navMesh_(navMesh)
{
}

auto NavPathBuilder::findPath(const position_t& start, const position_t& end) const -> Maybe<PathResult>
{
    auto result = navMesh_.findPath(start, end);

    // findPath searches 2.5f XZ per endpoint, so two fallbacks handle endpoints slightly outside that radius.
    // Guard both snaps tightly (<= 6.0f XZ, <= 3.5f Y) so Detour's 30x60x30 largePolyPickExt never
    // snaps a bot or target up a sheer cliff or across a wall.
    constexpr float kMaxSnapXZ = 6.0f;
    constexpr float kMaxSnapY  = 3.5f;

    if (!result)
    {
        if (const auto closestEnd = navMesh_.findClosestValidPoint(end))
        {
            if (distance(*closestEnd, end, true) <= kMaxSnapXZ && std::abs(closestEnd->y - end.y) <= kMaxSnapY && !isNear(start, *closestEnd))
            {
                result = navMesh_.findPath(start, *closestEnd);
            }
        }
    }

    if (!result)
    {
        if (const auto closestStart = navMesh_.findClosestValidPoint(start))
        {
            if (distance(*closestStart, start, true) <= kMaxSnapXZ && std::abs(closestStart->y - start.y) <= kMaxSnapY && !isNear(*closestStart, end))
            {
                result = navMesh_.findPath(*closestStart, end);
            }
        }
    }

    if (!result)
    {
        return std::nullopt;
    }

    // Close any small end-gap on complete paths, never jumping across a cliff or wall.
    if (!result->isPartial && !result->points.empty())
    {
        const position_t& lastPt          = result->points.back().position;
        const float       lastWaypointGap = distance(lastPt, end);
        if (lastWaypointGap > 0.1f && lastWaypointGap <= 4.0f)
        {
            if (const auto closestEnd = navMesh_.findClosestValidPoint(end))
            {
                const float closestGap = distance(*closestEnd, end);
                if (closestGap < lastWaypointGap - 0.1f &&
                    distance(lastPt, *closestEnd, true) <= 4.0f &&
                    std::abs(lastPt.y - closestEnd->y) <= 2.5f)
                {
                    result->points.emplace_back(pathpoint_t{ *closestEnd, 0s, false });
                }
            }
        }
    }

    return result;
}

auto NavPathBuilder::findRoamTurnPoints(const position_t& start, float maxRadius, uint8 maxTurns, const RoamRegion* region) const -> Maybe<std::vector<position_t>>
{
    const auto desiredTurnCount = static_cast<uint8_t>(xirand::GetRandomNumber<uint32>(maxTurns) + 1);

    std::vector<position_t> turnPoints;

    // A region samples its own points, already at the requested distance and on the mesh, and retries internally.
    // Each turn continues from the one before it, so the mob walks across the region instead of circling its starting point.
    if (region)
    {
        auto from = start;
        for (int i = 0; i < desiredTurnCount; ++i)
        {
            const auto candidate = region->randomPointAt(from, maxRadius, &navMesh_);
            if (!candidate)
            {
                break;
            }

            turnPoints.emplace_back(*candidate);
            from = *candidate;
        }

        return turnPoints;
    }

    // Seemingly arbitrary divisor: navmesh polys are dense enough that the query saturates regardless.
    const float maxRadiusForPolyQuery = maxRadius / 10.0f;

    // Allow up to 2x attempts, since findRandomPosition may return a poly outside `maxRadius`.
    const int maxAttempts = desiredTurnCount * 2;
    for (int i = 0; i < maxAttempts; ++i)
    {
        const auto candidate = navMesh_.findRandomPosition(start, maxRadiusForPolyQuery);
        if (!candidate)
        {
            // Hard navmesh failure - bail rather than return a partial turn list.
            return std::nullopt;
        }

        if (isWithinDistance(start, *candidate, maxRadius, true))
        {
            turnPoints.emplace_back(*candidate);
        }

        if (turnPoints.size() >= desiredTurnCount)
        {
            break;
        }
    }

    return turnPoints;
}

} // namespace pathfind
