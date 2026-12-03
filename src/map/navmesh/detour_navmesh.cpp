/*
===========================================================================

  Copyright (c) 2010-2015 Darkstar Dev Teams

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

#include "detour_navmesh.h"

#include <DetourNavMesh.h>
#include <DetourNavMeshQuery.h>

#include "common/utils.h"
#include "common/xirand.h"

#include <algorithm>
#include <common/types/maybe.h>
#include <fstream>
#include <limits>
#include <vector>

namespace
{

constexpr int kNavmeshSetMagic   = 'M' << 24 | 'S' << 16 | 'E' << 8 | 'T'; // 'MSET'
constexpr int kNavmeshSetVersion = 1;

// Mirrors SamplePolyFlags from RecastDemo's Sample.h.
enum SamplePolyFlags : uint16_t
{
    SAMPLE_POLYFLAGS_WALK     = 0x0001, // Walk (ground, grass, road)
    SAMPLE_POLYFLAGS_SWIM     = 0x0002, // Swim (water)
    SAMPLE_POLYFLAGS_DOOR     = 0x0004, // Move through doors
    SAMPLE_POLYFLAGS_JUMP     = 0x0008, // Jump
    SAMPLE_POLYFLAGS_DISABLED = 0x0010, // Disabled polygon
    SAMPLE_POLYFLAGS_ALL      = 0xFFFF, // All abilities
};

// Exclude wins over include, so include all and exclude the unwanted.
constexpr unsigned short kIncludeFlags = SamplePolyFlags::SAMPLE_POLYFLAGS_ALL;
constexpr unsigned short kExcludeFlags = SamplePolyFlags::SAMPLE_POLYFLAGS_DISABLED;

// Detour result buffer sizes; queries run blocking, so keep these as small as quality allows.

// From docs: Maximum number of search nodes.
constexpr size_t kMaxNavPolys = 2048;

// TODO: should this scale with the number of tiles in a navmesh, up to the nearest power of two?
constexpr size_t kPathPolyLimit = 512;

// From docs: The maximum number of polygons the visited array can hold.
constexpr size_t kMaxQueryPolys = 16;

// Detour search extents, used to snap a query point onto the nearest poly.
constexpr float smallPolyPickExt[3] = { 0.5f, 1.0f, 0.5f };
constexpr float polyPickExt[3]      = { 2.5f, 5.0f, 2.5f };
constexpr float largePolyPickExt[3] = { 30.0f, 60.0f, 30.0f };

struct NavMeshSetHeader
{
    int             magic;
    int             version;
    int             numTiles;
    dtNavMeshParams params;
};

struct NavMeshTileHeader
{
    dtTileRef tileRef;
    int       dataSize;
};

} // namespace

// Detour is right-handed Y-up, FFXI is left-handed Y-up: Y and Z are sign-flipped between them.
auto DetourNavMesh::toDetour(const position_t& p) -> std::array<float, 3>
{
    return { p.x, p.y * -1.0f, p.z * -1.0f };
}

auto DetourNavMesh::fromDetour(const float* p) -> position_t
{
    return { p[0], p[1] * -1.0f, p[2] * -1.0f, 0, 0 };
}

auto DetourNavMesh::makeFilter() const -> dtQueryFilter
{
    dtQueryFilter filter;
    filter.setIncludeFlags(kIncludeFlags);
    filter.setExcludeFlags(kExcludeFlags);
    return filter;
}

auto DetourNavMesh::lookupPoly(const std::array<float, 3>& pos, const float* extents, const dtQueryFilter& filter) const -> Maybe<DetourNavMesh::PolyLookup>
{
    PolyLookup hit{};
    const auto status = navMeshQuery_.findNearestPoly(pos.data(), extents, &filter, &hit.ref, hit.nearest.data());
    if (dtStatusFailed(status))
    {
        ShowError("DetourNavMesh::lookupPoly findNearestPoly failed (%u): %s", zoneID_, detourStatusString(status));
        return std::nullopt;
    }
    if (!navMesh_->isValidPolyRef(hit.ref))
    {
        return std::nullopt;
    }
    return hit;
}

DetourNavMesh::DetourNavMesh(uint16 zoneID)
: zoneID_(zoneID)
, navMesh_(nullptr)
{
    navMeshQueryPolyData_.resize(kMaxNavPolys);
    navMeshQueryStraightPathFloatData_.resize(kMaxNavPolys * 3);
    navMeshQueryStraightPathFlagData_.resize(kMaxNavPolys);
    navMeshQueryStraightPathPolyData_.resize(kMaxNavPolys);
}

DetourNavMesh::~DetourNavMesh()
{
    if (navMesh_)
    {
        dtFreeNavMesh(navMesh_);
    }
}

auto DetourNavMesh::load(const std::string& filename) -> bool
{
    this->filename_ = filename;

    std::ifstream file(filename.c_str(), std::ios_base::in | std::ios_base::binary);

    if (!file.good())
    {
        return false;
    }

    // Read header
    NavMeshSetHeader header{};
    file.read(reinterpret_cast<char*>(&header), sizeof(header));
    if (header.magic != kNavmeshSetMagic)
    {
        return false;
    }

    if (header.version != kNavmeshSetVersion)
    {
        return false;
    }

    navMesh_ = dtAllocNavMesh();
    if (!navMesh_)
    {
        return false;
    }

    dtStatus status = navMesh_->init(&header.params);
    if (dtStatusFailed(status))
    {
        ShowError("DetourNavMesh::load Could not initialize detour for (%s)", filename);
        ShowError(detourStatusString(status));
        return false;
    }

    // Read tiles
    for (int i = 0; i < header.numTiles; ++i)
    {
        NavMeshTileHeader tileHeader{};
        file.read(reinterpret_cast<char*>(&tileHeader), sizeof(tileHeader));
        if (!tileHeader.tileRef || !tileHeader.dataSize)
        {
            break;
        }

        unsigned char* data = (unsigned char*)dtAlloc(tileHeader.dataSize, DT_ALLOC_PERM);
        if (!data)
        {
            break;
        }
        std::memset(data, 0, tileHeader.dataSize);
        file.read(reinterpret_cast<char*>(data), tileHeader.dataSize);

        navMesh_->addTile(data, tileHeader.dataSize, DT_TILE_FREE_DATA, tileHeader.tileRef, nullptr);
    }

    // Init the path finder query
    status = navMeshQuery_.init(navMesh_, kMaxNavPolys);

    if (dtStatusFailed(status))
    {
        ShowError("DetourNavMesh::load Error loading navMeshQuery_ (%s)", filename);
        ShowError(detourStatusString(status));
        return false;
    }

    return true;
}

auto DetourNavMesh::unload() -> void
{
    dtFreeNavMesh(navMesh_);
    navMesh_ = nullptr;
    islands_.clear();
    islandsBuilt_ = false;
}

auto DetourNavMesh::installNavMesh(dtNavMesh* newNavMesh) -> bool
{
    if (!newNavMesh)
    {
        return false;
    }

    unload();

    navMesh_ = newNavMesh;

    const auto status = navMeshQuery_.init(navMesh_, kMaxNavPolys);
    if (dtStatusFailed(status))
    {
        ShowErrorFmt("DetourNavMesh::installNavMesh: Could not init navMeshQuery ({})", zoneID_);
        unload();
        return false;
    }

    return true;
}

auto DetourNavMesh::save(const std::string& path) const -> bool
{
    if (!navMesh_ || path.empty())
    {
        return false;
    }

    std::ofstream file(path, std::ios::binary);
    if (!file.good())
    {
        ShowErrorFmt("DetourNavMesh::save: Could not open file for writing ({})", path);
        return false;
    }

    const auto* nav = navMesh_;

    auto header    = NavMeshSetHeader{};
    header.magic   = kNavmeshSetMagic;
    header.version = kNavmeshSetVersion;
    header.params  = *nav->getParams();

    for (auto i = 0; i < nav->getMaxTiles(); ++i)
    {
        const auto* tile = nav->getTile(i);
        if (tile && tile->header && tile->dataSize > 0)
        {
            header.numTiles++;
        }
    }

    file.write(reinterpret_cast<const char*>(&header), sizeof(header));

    for (auto i = 0; i < nav->getMaxTiles(); ++i)
    {
        const auto* tile = nav->getTile(i);
        if (!tile || !tile->header || tile->dataSize <= 0)
        {
            continue;
        }

        const auto tileHeader = NavMeshTileHeader{
            .tileRef  = nav->getTileRef(tile),
            .dataSize = tile->dataSize,
        };

        file.write(reinterpret_cast<const char*>(&tileHeader), sizeof(tileHeader));
        file.write(reinterpret_cast<const char*>(tile->data), tile->dataSize);
    }

    return true;
}

auto DetourNavMesh::findPath(const position_t& start, const position_t& end) -> Maybe<PathResult>
{
    TracyZoneScopedS(12);

    if (std::isnan(start.x) || std::isnan(start.y) || std::isnan(start.z) ||
        std::isnan(end.x) || std::isnan(end.y) || std::isnan(end.z))
    {
        ShowWarning("DetourNavMesh::findPath NaN position detected (%u)", zoneID_);
        return std::nullopt;
    }

    DebugNavmesh("DetourNavMesh::findPath (%f, %f, %f) -> (%f, %f, %f) (zone: %u) (kMaxNavPolys: %u)",
                 start.x,
                 start.y,
                 start.z,
                 end.x,
                 end.y,
                 end.z,
                 zoneID_,
                 kMaxNavPolys);

    const auto filter    = makeFilter();
    const auto startPoly = lookupPoly(toDetour(start), polyPickExt, filter);
    if (!startPoly)
    {
        DebugNavmesh("DetourNavMesh::findPath start has no poly within extents: (%f, %f, %f) (%u)", start.x, start.y, start.z, zoneID_);
        return std::nullopt;
    }

    const auto endPoly = lookupPoly(toDetour(end), polyPickExt, filter);
    if (!endPoly)
    {
        DebugNavmesh("DetourNavMesh::findPath end has no poly within extents: (%f, %f, %f) (%u)", end.x, end.y, end.z, zoneID_);
        return std::nullopt;
    }

    // Build a poly corridor from start to end
    int32    pathPolyCount = 0;
    dtStatus status        = navMeshQuery_.findPath(
        startPoly->ref, endPoly->ref, startPoly->nearest.data(), endPoly->nearest.data(), &filter, navMeshQueryPolyData_.data(), &pathPolyCount, static_cast<int>(kPathPolyLimit));
    if (dtStatusFailed(status))
    {
        ShowError("DetourNavMesh::findPath findPath error (%u)", zoneID_);
        ShowError(detourStatusString(status));
        return std::nullopt;
    }

    const bool detourPartial = (status & DT_PARTIAL_RESULT) != 0;

    if (pathPolyCount <= 0)
    {
        ShowError("DetourNavMesh::findPath Unable to generate polys for path (%f, %f, %f)->(%f, %f, %f) (%u)",
                  start.x,
                  start.y,
                  start.z,
                  end.x,
                  end.y,
                  end.z,
                  zoneID_);
        return std::nullopt;
    }

    // Straighten the corridor into waypoints; DT_STRAIGHTPATH_ALL_CROSSINGS worsens local-minima trapping.
    int32 straightPathCount = 0;
    status                  = navMeshQuery_.findStraightPath(
        startPoly->nearest.data(), endPoly->nearest.data(), navMeshQueryPolyData_.data(), pathPolyCount, navMeshQueryStraightPathFloatData_.data(), navMeshQueryStraightPathFlagData_.data(), navMeshQueryStraightPathPolyData_.data(), &straightPathCount, static_cast<int>(kPathPolyLimit) /* , DT_STRAIGHTPATH_ALL_CROSSINGS */);
    if (dtStatusFailed(status))
    {
        ShowError("DetourNavMesh::findPath findStraightPath error (%u)", zoneID_);
        ShowError(detourStatusString(status));
        return std::nullopt;
    }

    // Drop the best-guess final waypoint of a partial path, since it lands far from the request and traps the entity.
    const float* pathEnd = &navMeshQueryStraightPathFloatData_[(straightPathCount - 1) * 3];
    const float* wantEnd = endPoly->nearest.data();
    const float  dx      = pathEnd[0] - wantEnd[0];
    const float  dy      = pathEnd[1] - wantEnd[1];
    const float  dz      = pathEnd[2] - wantEnd[2];

    // A straight corridor yields two points however far short it stopped, so the count says nothing about arrival.
    bool isPartial = false;
    if (detourPartial && dx * dx + dy * dy + dz * dz > 5.0f * 5.0f)
    {
        DebugNavmesh("DetourNavMesh::findPath Partial path detected! (%u)", zoneID_);
        isPartial = true;

        // Trimming a two-point path would leave only the start.
        if (straightPathCount > 2)
        {
            straightPathCount -= 1;
        }
    }

    // straightPathCount == 1: only the start position was produced - no usable path
    if (straightPathCount <= 1)
    {
        return std::nullopt;
    }

    // TODO: Detect local minima and re-try pathing with a larger buffer.

    // Corners away from the walls where there's room (world bots: the middle of
    // a corridor, not skimming its walls round every bend).
    if (wallClearance_ > 0.0f && straightPathCount > 2)
    {
        keepClearOfWalls(straightPathCount, filter);
    }

    // Skip index 0 (the start position - we're already there)
    std::vector<pathpoint_t> outPoints;
    outPoints.reserve(straightPathCount - 1);
    for (int i = 1; i < straightPathCount; ++i)
    {
        outPoints.emplace_back(pathpoint_t{
            fromDetour(&navMeshQueryStraightPathFloatData_[i * 3]),
            0s,
            false,
        });
    }

    return PathResult{ std::move(outPoints), isPartial };
}

auto DetourNavMesh::setWallClearance(float yalms) -> void
{
    wallClearance_ = std::max(0.0f, yalms);
}

auto DetourNavMesh::keepClearOfWalls(int32 count, const dtQueryFilter& filter) -> void
{
    constexpr float kPickExt[3] = { 1.0f, 2.0f, 1.0f };
    constexpr int   kMaxVisited = 64;

    std::array<dtPolyRef, kMaxVisited> visited{};

    // Can a straight walk go from a (on poly aRef) to b without leaving the mesh?
    const auto clear = [&](dtPolyRef aRef, const float* a, const float* b) -> bool
    {
        float t = 0.0f;
        float n[3]{};
        int   nv = 0;

        const dtStatus st = navMeshQuery_.raycast(aRef, a, b, &filter, &t, n, visited.data(), &nv, kMaxVisited);
        return dtStatusSucceed(st) && t >= 1.0f; // (FLT_MAX: it reached b)
    };

    float* pts   = navMeshQueryStraightPathFloatData_.data();
    auto&  flags = navMeshQueryStraightPathFlagData_;
    auto&  polys = navMeshQueryStraightPathPolyData_;

    for (int32 i = 1; i < count - 1; ++i)
    {
        // Never an off-mesh link's ends (a drop or a jump: they're exact).
        if ((flags[i] & DT_STRAIGHTPATH_OFFMESH_CONNECTION) || (flags[i - 1] & DT_STRAIGHTPATH_OFFMESH_CONNECTION))
        {
            continue;
        }

        float*    p   = &pts[i * 3];
        dtPolyRef ref = polys[i];
        if (ref == 0 || !navMesh_->isValidPolyRef(ref))
        {
            continue;
        }

        float hitDist = 0.0f;
        float hitPos[3]{};
        float hitNormal[3]{};
        if (dtStatusFailed(navMeshQuery_.findDistanceToWall(ref, p, wallClearance_ * 1.5f, &filter, &hitDist, hitPos, hitNormal)) ||
            hitDist >= wallClearance_)
        {
            continue;
        }

        // Out along the wall's normal (it points from the wall to the corner).
        const float push    = wallClearance_ - hitDist;
        const float want[3] = { p[0] + hitNormal[0] * push, p[1], p[2] + hitNormal[2] * push };

        dtPolyRef candRef = 0;
        float     cand[3]{};
        if (dtStatusFailed(navMeshQuery_.findNearestPoly(want, kPickExt, &filter, &candRef, cand)) || candRef == 0)
        {
            continue;
        }

        // Only if it really is roomier there (not pressed against the opposite
        // wall of a narrow passage), and both legs to it still walk clear.
        float candDist = 0.0f;
        if (dtStatusFailed(navMeshQuery_.findDistanceToWall(candRef, cand, wallClearance_ * 1.5f, &filter, &candDist, hitPos, hitNormal)) ||
            candDist <= hitDist + 0.1f)
        {
            continue;
        }

        const float*    prev = &pts[(i - 1) * 3];
        const float*    next = &pts[(i + 1) * 3];
        const dtPolyRef pRef = polys[i - 1];
        if (pRef == 0 || !clear(pRef, prev, cand) || !clear(candRef, cand, next))
        {
            continue;
        }

        p[0]     = cand[0];
        p[1]     = cand[1];
        p[2]     = cand[2];
        polys[i] = candRef;
    }
}

auto DetourNavMesh::findRoute(const position_t& start, const position_t& end) const -> Maybe<std::vector<position_t>>
{
    TracyZoneScoped;

    if (navMesh_ == nullptr)
    {
        return std::nullopt;
    }

    // Its own query with a node pool big enough to search a whole zone (the
    // shared one is sized for short, frequent mob paths).
    constexpr int kRouteNodes = 32768;
    constexpr int kRoutePolys = 4096;

    dtNavMeshQuery query;
    if (dtStatusFailed(query.init(navMesh_, kRouteNodes)))
    {
        return std::nullopt;
    }

    const auto filter = makeFilter();
    const auto nearest = [&](const position_t& pos, dtPolyRef& ref, std::array<float, 3>& at) -> bool
    {
        const auto p = toDetour(pos);
        if (dtStatusSucceed(query.findNearestPoly(p.data(), polyPickExt, &filter, &ref, at.data())) && ref != 0)
        {
            return true;
        }
        // Only accept a slightly wider fallback (<= 6y XZ, <= 3.5y Y) so findRoute
        // never snaps start/end up a sheer cliff or out-of-bounds over a wall.
        if (dtStatusSucceed(query.findNearestPoly(p.data(), largePolyPickExt, &filter, &ref, at.data())) && ref != 0)
        {
            const position_t snapped = fromDetour(at.data());
            if (distance(pos, snapped, true) <= 6.0f && std::abs(pos.y - snapped.y) <= 3.5f)
            {
                return true;
            }
            ref = 0;
        }
        return false;
    };

    dtPolyRef            startRef = 0;
    dtPolyRef            endRef   = 0;
    std::array<float, 3> startAt{};
    std::array<float, 3> endAt{};
    if (!nearest(start, startRef, startAt) || !nearest(end, endRef, endAt))
    {
        return std::nullopt;
    }

    std::vector<dtPolyRef> polys(kRoutePolys);
    int                    polyCount = 0;
    const dtStatus         status    = query.findPath(startRef, endRef, startAt.data(), endAt.data(), &filter, polys.data(), &polyCount, kRoutePolys);
    if (dtStatusFailed(status) || polyCount <= 0 || (status & DT_PARTIAL_RESULT) != 0)
    {
        return std::nullopt; // no complete route - let the normal pathing do what it can
    }

    std::vector<float>         points(kRoutePolys * 3);
    std::vector<unsigned char> flags(kRoutePolys);
    std::vector<dtPolyRef>     refs(kRoutePolys);
    int                        pointCount = 0;
    if (dtStatusFailed(query.findStraightPath(startAt.data(), endAt.data(), polys.data(), polyCount, points.data(), flags.data(), refs.data(),
                                              &pointCount, kRoutePolys)) ||
        pointCount < 2)
    {
        return std::nullopt;
    }

    std::vector<position_t> route;
    route.reserve(pointCount - 1);
    for (int i = 1; i < pointCount; ++i) // [0] is the start - already there
    {
        route.push_back(fromDetour(&points[i * 3]));
    }

    return route;
}

auto DetourNavMesh::islandOf(const position_t& pos) const -> uint32
{
    TracyZoneScoped;

    if (navMesh_ == nullptr)
    {
        return 0;
    }

    const auto filter = makeFilter();

    if (!islandsBuilt_)
    {
        islandsBuilt_ = true;

        // Union-find over every walkable polygon, joined along its links.
        std::unordered_map<dtPolyRef, dtPolyRef> parent;
        const auto find = [&](dtPolyRef ref) -> dtPolyRef
        {
            dtPolyRef root = ref;
            while (parent[root] != root)
            {
                root = parent[root];
            }
            while (parent[ref] != root) // flatten the way there
            {
                const dtPolyRef next = parent[ref];
                parent[ref]          = root;
                ref                  = next;
            }
            return root;
        };

        const dtNavMesh* mesh = navMesh_;
        for (int t = 0; t < mesh->getMaxTiles(); ++t)
        {
            const dtMeshTile* tile = mesh->getTile(t);
            if (tile == nullptr || tile->header == nullptr)
            {
                continue;
            }

            const dtPolyRef base = mesh->getPolyRefBase(tile);
            for (int i = 0; i < tile->header->polyCount; ++i)
            {
                const dtPoly* poly = &tile->polys[i];
                const dtPolyRef ref = base | static_cast<dtPolyRef>(i);
                if (!filter.passFilter(ref, tile, poly))
                {
                    continue;
                }
                parent.try_emplace(ref, ref);

                for (unsigned int l = poly->firstLink; l != DT_NULL_LINK; l = tile->links[l].next)
                {
                    const dtPolyRef     other = tile->links[l].ref;
                    const dtMeshTile*   otherTile = nullptr;
                    const dtPoly*       otherPoly = nullptr;
                    if (other == 0 || dtStatusFailed(mesh->getTileAndPolyByRef(other, &otherTile, &otherPoly)) ||
                        !filter.passFilter(other, otherTile, otherPoly))
                    {
                        continue;
                    }
                    parent.try_emplace(other, other);

                    const dtPolyRef a = find(ref);
                    const dtPolyRef b = find(other);
                    if (a != b)
                    {
                        parent[a] = b;
                    }
                }
            }
        }

        std::unordered_map<dtPolyRef, uint32> label;
        for (const auto& [ref, unused] : parent)
        {
            const dtPolyRef root = find(ref);
            const auto      it   = label.try_emplace(root, static_cast<uint32>(label.size() + 1)).first;
            islands_[ref]        = it->second;
        }
    }

    const auto p   = toDetour(pos);
    dtPolyRef  ref = 0;
    std::array<float, 3> at{};
    if ((dtStatusFailed(navMeshQuery_.findNearestPoly(p.data(), polyPickExt, &filter, &ref, at.data())) || ref == 0) &&
        (dtStatusFailed(navMeshQuery_.findNearestPoly(p.data(), largePolyPickExt, &filter, &ref, at.data())) || ref == 0))
    {
        return 0;
    }

    const auto it = islands_.find(ref);
    return it == islands_.end() ? 0 : it->second;
}

auto DetourNavMesh::pathPeak(const position_t& start, const position_t& end, float nearEnd) -> Maybe<float>
{
    TracyZoneScoped;

    if (navMesh_ == nullptr)
    {
        return std::nullopt;
    }

    const auto filter    = makeFilter();
    const auto startPoly = lookupPoly(toDetour(start), polyPickExt, filter);
    const auto endPoly   = lookupPoly(toDetour(end), polyPickExt, filter);
    if (!startPoly || !endPoly)
    {
        return std::nullopt;
    }

    int32          pathPolyCount = 0;
    const dtStatus status        = navMeshQuery_.findPath(startPoly->ref, endPoly->ref, startPoly->nearest.data(), endPoly->nearest.data(), &filter,
                                                          navMeshQueryPolyData_.data(), &pathPolyCount, static_cast<int>(kPathPolyLimit));
    if (dtStatusFailed(status) || (status & DT_PARTIAL_RESULT) != 0 || pathPolyCount <= 0)
    {
        return std::nullopt;
    }

    // Detour's Y is up (FFXI's y negated), so the peak is the largest Detour Y.
    // Detour X/Z distances match FFXI's (only the signs differ).
    const auto  target    = toDetour(end);
    const float nearEndSq = nearEnd * nearEnd;
    float       peak      = -std::numeric_limits<float>::max();
    for (int32 i = 0; i < pathPolyCount; ++i)
    {
        const dtMeshTile* tile = nullptr;
        const dtPoly*     poly = nullptr;
        if (dtStatusFailed(navMesh_->getTileAndPolyByRef(navMeshQueryPolyData_[i], &tile, &poly)))
        {
            continue;
        }

        for (uint8 v = 0; v < poly->vertCount; ++v)
        {
            const float* vert = &tile->verts[poly->verts[v] * 3];
            const float  dx   = vert[0] - target[0];
            const float  dz   = vert[2] - target[2];
            if (nearEnd <= 0.0f || dx * dx + dz * dz <= nearEndSq)
            {
                peak = std::max(peak, vert[1]);
            }
        }
    }

    if (peak == -std::numeric_limits<float>::max())
    {
        return std::nullopt;
    }

    return -peak;
}

auto DetourNavMesh::findRandomPosition(const position_t& start, float maxRadius) const -> Maybe<position_t>
{
    TracyZoneScopedS(12);

    DebugNavmesh("DetourNavMesh::findRandomPosition (%f, %f, %f) (%u)", start.x, start.y, start.z, zoneID_);

    const auto filter    = makeFilter();
    const auto spos      = toDetour(start);
    const auto startPoly = lookupPoly(spos, polyPickExt, filter);
    if (!startPoly)
    {
        DebugNavmesh("DetourNavMesh::findRandomPosition start has no poly within extents: (%f, %f, %f) (%u)", start.x, start.y, start.z, zoneID_);
        return std::nullopt;
    }

    dtPolyRef  randomRef = 0;
    float      randomPt[3];
    const auto status = navMeshQuery_.findRandomPointAroundCircle(
        startPoly->ref, spos.data(), maxRadius, &filter, []() -> float
        {
            return xirand::GetRandomNumber(1.0f);
        },
        &randomRef,
        randomPt);

    if (dtStatusFailed(status))
    {
        ShowError("DetourNavMesh::findRandomPosition error (%u): %s", zoneID_, detourStatusString(status));
        return std::nullopt;
    }

    return fromDetour(randomPt);
}

auto DetourNavMesh::findAnyRandomPosition() const -> Maybe<position_t>
{
    TracyZoneScopedS(12);

    DebugNavmesh("DetourNavMesh::findAnyRandomPosition (%u)", zoneID_);

    const auto filter = makeFilter();

    dtPolyRef  randomRef = 0;
    float      randomPt[3];
    const auto status = navMeshQuery_.findRandomPoint(
        &filter, []() -> float
        {
            return xirand::GetRandomNumber(1.0f);
        },
        &randomRef,
        randomPt);

    if (dtStatusFailed(status))
    {
        ShowError("DetourNavMesh::findAnyRandomPosition error (%u): %s", zoneID_, detourStatusString(status));
        return std::nullopt;
    }

    return fromDetour(randomPt);
}

auto DetourNavMesh::validPosition(const position_t& position) const -> bool
{
    TracyZoneScoped;

    DebugNavmesh("DetourNavMesh::validPosition (%f, %f, %f) (%u)", position.x, position.y, position.z, zoneID_);
    return lookupPoly(toDetour(position), smallPolyPickExt, makeFilter()).has_value();
}

auto DetourNavMesh::findClosestValidPoint(const position_t& position) const -> Maybe<position_t>
{
    TracyZoneScopedS(12);

    DebugNavmesh("DetourNavMesh::findClosestValidPoint (%f, %f, %f) (%u)", position.x, position.y, position.z, zoneID_);

    const auto hit = lookupPoly(toDetour(position), largePolyPickExt, makeFilter());
    if (!hit)
    {
        return std::nullopt;
    }

    return fromDetour(hit->nearest.data());
}

auto DetourNavMesh::findFurthestValidPoint(const position_t& startPosition, const position_t& endPosition) const -> Maybe<position_t>
{
    TracyZoneScoped;

    DebugNavmesh("DetourNavMesh::findFurthestValidPoint (%f, %f, %f) -> (%f, %f, %f) (%u)",
                 startPosition.x,
                 startPosition.y,
                 startPosition.z,
                 endPosition.x,
                 endPosition.y,
                 endPosition.z,
                 zoneID_);

    const auto filter    = makeFilter();
    const auto startPoly = lookupPoly(toDetour(startPosition), largePolyPickExt, filter);
    if (!startPoly)
    {
        return std::nullopt;
    }

    const auto targetPos = toDetour(endPosition);
    dtPolyRef  visited[kMaxQueryPolys];
    int        visitedCount = 0;
    float      result[3];

    const auto status = navMeshQuery_.moveAlongSurface(
        startPoly->ref, startPoly->nearest.data(), targetPos.data(), &filter, result, visited, &visitedCount, kMaxQueryPolys);

    if (dtStatusFailed(status))
    {
        return std::nullopt;
    }

    return fromDetour(result);
}

auto DetourNavMesh::moveAlongSurface(const position_t& start, const position_t& end, position_t& result) const -> bool
{
    TracyZoneScoped;

    // A tight start extent assumes the entity is on the mesh; report failure otherwise so the caller free-moves back on.
    const auto filter    = makeFilter();
    const auto startPoly = lookupPoly(toDetour(start), polyPickExt, filter);
    if (!startPoly)
    {
        return false;
    }

    const auto targetPos = toDetour(end);
    dtPolyRef  visited[kMaxQueryPolys];
    int        visitedCount = 0;
    float      out[3];

    const auto status = navMeshQuery_.moveAlongSurface(
        startPoly->ref, startPoly->nearest.data(), targetPos.data(), &filter, out, visited, &visitedCount, kMaxQueryPolys);

    if (dtStatusFailed(status))
    {
        return false;
    }

    result = fromDetour(out);
    return true;
}

auto DetourNavMesh::snapToValidPosition(position_t& position) const -> void
{
    TracyZoneScoped;

    DebugNavmesh("DetourNavMesh::snapToValidPosition (%f, %f, %f) (%u)", position.x, position.y, position.z, zoneID_);

    const auto filter = makeFilter();
    const auto spos   = toDetour(position);

    // Try a cheap small radius first, then 30f XZ for genuinely off-mesh positions.
    auto poly = lookupPoly(spos, polyPickExt, filter);
    if (!poly)
    {
        poly = lookupPoly(spos, largePolyPickExt, filter);
    }
    if (!poly)
    {
        return;
    }

    const auto snapped = fromDetour(poly->nearest.data());
    position.x         = snapped.x;
    position.y         = snapped.y;
    position.z         = snapped.z;
}

[[nodiscard]] auto DetourNavMesh::detourStatusString(const uint32 status) -> std::string
{
    std::string outStr;

    // High-level status
    if (status & DT_FAILURE)
    {
        outStr += "DT_FAILURE: Operation failed. ";
    }
    if (status & DT_SUCCESS)
    {
        outStr += "DT_SUCCESS: Operation succeeded. ";
    }
    if (status & DT_IN_PROGRESS)
    {
        outStr += "DT_IN_PROGRESS: Operation still in progress. ";
    }

    // Status detail bits
    if (status & DT_WRONG_MAGIC)
    {
        outStr += "DT_WRONG_MAGIC: Input data is not recognized. ";
    }
    if (status & DT_WRONG_VERSION)
    {
        outStr += "DT_WRONG_VERSION: Input data is in wrong version. ";
    }
    if (status & DT_OUT_OF_MEMORY)
    {
        outStr += "DT_OUT_OF_MEMORY: Operation ran out of memory. ";
    }
    if (status & DT_INVALID_PARAM)
    {
        outStr += "DT_INVALID_PARAM: An input parameter was invalid. ";
    }
    if (status & DT_BUFFER_TOO_SMALL)
    {
        outStr += "DT_BUFFER_TOO_SMALL: Result buffer for the query was too small to store all results. ";
    }
    if (status & DT_OUT_OF_NODES)
    {
        outStr += "DT_OUT_OF_NODES: Query ran out of nodes during search. ";
    }
    if (status & DT_PARTIAL_RESULT)
    {
        outStr += "DT_PARTIAL_RESULT: Query did not reach the end location, returning best guess. ";
    }
    if (status & DT_ALREADY_OCCUPIED)
    {
        outStr += "DT_ALREADY_OCCUPIED: A tile has already been assigned to the given x, y coordinate. ";
    }

    return outStr;
}
