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

#include "world_bot_controller.h"

#include "ai/ai_container.h"
#include "ai/helpers/pathfind.h"
#include "ai/states/magic_state.h"
#include "common/utils.h"
#include "entities/char_entity.h"
#include "utils/botutils.h"
#include "utils/botcombat.h"
#include "map_constants.h"
#include "navmesh/navmesh.h"
#include "party.h"
#include "zone.h"

#include <algorithm>
#include <cmath>
#include <utility>

namespace
{

// A player's client moves speed / 10 yalms a second; AI pathing steps
// speed / 50 yalms per (running) step, one step per zone tick. Scale the steps
// so a bot covers ground like a player at the same speed (BASE_SPEED in
// settings/map.lua, plus gear, buffs and the rest - CBattleEntity::UpdateSpeed).
constexpr float kPlayerStepScale = std::chrono::duration<float>(kLogicUpdateInterval).count() * 50.0f / 10.0f;

} // namespace

CWorldBotController::CWorldBotController(CCharEntity* PChar)
: CPlayerController(PChar)
{
    POwner->PAI->PathFind = std::make_unique<CPathFind>(PChar);
    POwner->PAI->PathFind->SetStepScale(kPlayerStepScale);
}

CWorldBotController::~CWorldBotController()
{
    if (POwner->PAI)
    {
        POwner->PAI->PathFind.reset();
    }
}

auto CWorldBotController::Tick(const timer::time_point tick) -> Task<void>
{
    m_Tick = tick;

    auto* PChar = static_cast<CCharEntity*>(POwner);

    // Dead: lie still until xi.worldbots sends it to its home point.
    if (PChar->isDead())
    {
        wanderTarget_.reset();
        clearRoute();
        if (PChar->PAI->PathFind)
        {
            PChar->PAI->PathFind->Clear();
        }
        co_return;
    }

    // Casting: hold still - moving would interrupt the spell.
    if (PChar->PAI->IsCurrentState<CMagicState>())
    {
        if (PChar->PAI->PathFind && PChar->PAI->PathFind->IsFollowingPath())
        {
            PChar->PAI->PathFind->Clear();
        }
        co_return;
    }

    // Fighting takes priority over any walk order: close to melee range and face
    // the target (a real client steers into range itself; the engine's attack
    // state only swings once in range).
    if (PChar->PAI->IsEngaged())
    {
        tickCombatMovement();
        co_return;
    }

    // On the move: open any door it walks through (twice a second).
    if (wanderTarget_ && tick >= doorCheckAt_)
    {
        doorCheckAt_ = tick + std::chrono::milliseconds(500);
        botutils::OpenBotDoorsNear(PChar);
    }

    if (wanderTarget_ && POwner->PAI->PathFind)
    {
        if (!POwner->PAI->PathFind->IsFollowingPath())
        {
            // PATHFLAG_RUN: every other AI-driven mover (mobs, trusts, pets,
            // the charm controller) always paths at run speed - matching that
            // keeps a bot indistinguishable from a real player's normal pace.
            if (!POwner->PAI->PathFind->PathTo(*wanderTarget_, PATHFLAG_RUN))
            {
                // Unreachable corner: abort the route cleanly rather than skipping
                // over the corner and cutting across a cliff or wall to the next one.
                wanderTarget_.reset();
                clearRoute();
            }
        }

        if (POwner->PAI->PathFind->IsFollowingPath())
        {
            const position_t prevPos = POwner->loc.p;
            POwner->PAI->PathFind->FollowPath(tick);

            // FollowPath already walks NavPathBuilder's validated navmesh waypoints.
            // Do NOT clamp via moveAlongSurface() per tick: FFXI city/bridge navmeshes
            // have micro-seams between tiles/polys (e.g. Southern San d'Oria Mog House,
            // Whitegate bridges, Port Bastok ramps) where moveAlongSurface traps bots.
            // Only guard against an impossible sheer vertical leap in a single tick.
            const float dy  = std::abs(POwner->loc.p.y - prevPos.y);
            const float dxz = distance(prevPos, POwner->loc.p, true);
            // A steep step the navmesh itself joins up - a ledge to drop off,
            // a stair - is walked: both ends on the same navmesh island and the
            // new spot on the mesh. Rejecting those stalled every bot at
            // Bhaflau's gate (4.7 down over 1.8), Port Bastok's stair to
            // Alib-Mufalib (4.9 up over 0.3) and the ledge before Wajaom's
            // Hydra (4.8 down over 2.0) - 2026-12-05.
            const auto meshJoined = [&]() -> bool
            {
                auto* zone = POwner->loc.zone;
                auto* mesh = zone ? zone->navMesh() : nullptr;
                if (mesh == nullptr || dy > 10.0f)
                {
                    return false;
                }
                const auto onMesh = mesh->findClosestValidPoint(POwner->loc.p);
                if (!onMesh || distance(*onMesh, POwner->loc.p, true) > 1.0f || std::abs(onMesh->y - POwner->loc.p.y) > 1.5f)
                {
                    return false;
                }
                const uint32 from = mesh->islandOf(prevPos);
                return from != 0 && from == mesh->islandOf(POwner->loc.p);
            };
            if (dy > 3.5f && dy > dxz * 1.5f && !meshJoined())
            {
                POwner->loc.p = prevPos;
                POwner->PAI->PathFind->Clear();
                wanderTarget_.reset();
                clearRoute();
            }

            checkZoneLineArea();

            if (!POwner->PAI->PathFind->IsFollowingPath())
            {
                // Arrived - at the next corner of a route, or at the end.
                if (!nextRouteLeg())
                {
                    wanderTarget_.reset();
                    clearRoute();
                }
            }
        }
    }

    co_return;
}

namespace
{

constexpr auto   kChaseStallTime = std::chrono::seconds(8); // no closer in this long = can't get there
constexpr uint32 kUnreachableSec = 180;                     // ...then leave that mob alone this long

// Melee spacing: stand at the edge of the target's reach, not inside it.
constexpr float kStandInset     = 1.0f;                     // stand this far inside melee range (the edge, not the centre)
constexpr float kTrickBehindYalms = 0.7f; // Trick Attack: this far past the ally, on the line from the target
constexpr float kTrickSpotYalms   = 0.35f; // ...close enough to that spot to hold it
constexpr float kTooCloseInset  = 2.2f;                     // closer than range minus this = inside its body: step out
constexpr float kSpreadYalms    = 1.6f;                     // party members closer than this to the spot crowd it
constexpr auto  kStandOffEvery  = std::chrono::milliseconds(2500); // at most one step out this often

// Where to stand: on the target's reach circle, on the bot's side of it -
// turned a little (up to 60 degrees) away from party members already there,
// so a party fans out round the mob rather than piling into one spot.
// atBack: right behind it (the way it faces, reversed - worldAngle's
// convention: rotation r faces atan2 angle -r * pi / 128).
// Is pos at this angle (radians from the target's facing, as meleeSpot
// measures it) round the target, give or take kStanceArc?
constexpr float kStanceArc = 0.35f; // about 20 degrees (a tank on a wyrm's front foot: 55 +-20 stays out of its breath and Spike Flail)
auto inStance(const position_t& pos, const position_t& target, float angle) -> bool
{
    const float facing = -static_cast<float>(target.rotation) * 3.14159265f / 128.0f;
    float       diff   = std::atan2(pos.z - target.z, pos.x - target.x) - (facing + angle);
    while (diff > 3.14159265f)
    {
        diff -= 2.0f * 3.14159265f;
    }
    while (diff < -3.14159265f)
    {
        diff += 2.0f * 3.14159265f;
    }
    return std::fabs(diff) <= kStanceArc;
}

auto meleeSpot(CCharEntity* PChar, CBattleEntity* PTarget, float standDist, bool atBack = false, float stanceAngle = 3.14159265f) -> position_t
{
    const float dx    = PChar->loc.p.x - PTarget->loc.p.x;
    const float dz    = PChar->loc.p.z - PTarget->loc.p.z;
    const float facing = -static_cast<float>(PTarget->loc.p.rotation) * 3.14159265f / 128.0f;
    const float base  = atBack                       ? facing + stanceAngle
                        : (dx * dx + dz * dz) > 0.01f ? std::atan2(dz, dx)
                                                      : static_cast<float>(PChar->id % 628) / 100.0f;
    const auto  spotAt = [&](float angle)
    {
        position_t p = PTarget->loc.p;
        p.x += std::cos(angle) * standDist;
        p.z += std::sin(angle) * standDist;
        return p;
    };

    const auto crowding = [&](const position_t& spot)
    {
        int crowd = 0;
        if (PChar->PParty)
        {
            for (auto* PMember : PChar->PParty->members)
            {
                if (PMember != nullptr && PMember != PChar && PMember->loc.zone == PChar->loc.zone &&
                    distance(PMember->loc.p, spot) < kSpreadYalms)
                {
                    ++crowd;
                }
            }
        }
        return crowd;
    };

    constexpr float kStep = 0.5236f; // 30 degrees
    position_t best      = spotAt(base);
    int        bestCrowd = crowding(best);
    for (const float offset : { kStep, -kStep, 2 * kStep, -2 * kStep })
    {
        if (bestCrowd == 0)
        {
            break;
        }

        const auto spot  = spotAt(base + offset);
        const int  crowd = crowding(spot);
        if (crowd < bestCrowd)
        {
            best      = spot;
            bestCrowd = crowd;
        }
    }

    // Onto the floor (a spot over a ledge or in a wall is no use).
    if (auto* zone = PChar->loc.zone; zone && zone->navMesh())
    {
        if (const auto floor = zone->navMesh()->findClosestValidPoint(best); floor && distance(*floor, best) < 1.5f)
        {
            best = *floor;
        }
    }

    return best;
}

} // namespace

void CWorldBotController::tickCombatMovement()
{
    auto* PChar   = static_cast<CCharEntity*>(POwner);
    auto* PTarget = PChar->GetBattleTarget();
    auto* path    = PChar->PAI->PathFind.get();
    if (PTarget == nullptr || path == nullptr)
    {
        return;
    }

    wanderTarget_.reset();
    clearRoute();

    // Casters stand off at their combat range; everyone else closes to melee.
    const float melee = PChar->GetMeleeRange(PTarget);
    const float range = combatRange_ > melee ? combatRange_ : melee;
    const float dist  = distance(PChar->loc.p, PTarget->loc.p);

    // Getting no closer - stuck on a ledge above it, or it's somewhere a path
    // can't reach: give up on it (and leave it alone a while) rather than run
    // into the cliff forever.
    if (PTarget->id != chaseTargetId_)
    {
        chaseTargetId_   = PTarget->id;
        chaseBest_       = dist;
        chaseProgressAt_ = m_Tick;
    }
    else if (dist <= range - 0.3f || dist < chaseBest_ - 1.0f)
    {
        chaseBest_       = std::min(chaseBest_, dist);
        chaseProgressAt_ = m_Tick;
    }
    else if (m_Tick - chaseProgressAt_ > kChaseStallTime)
    {
        botutils::MarkBotTargetUnreachable(PChar->id, PTarget->id, kUnreachableSec);
        chaseTargetId_ = 0;
        path->Clear();
        PChar->PAI->Disengage();
        return;
    }

    // Melee: inside the target's body (it walked onto it, or it ran in
    // too far) - step back out to the edge of its reach, round the side
    // other party members aren't on. Not while the target is moving (it'd
    // only follow), and not for casters standing off.
    const bool meleeStance = combatRange_ <= melee;
    const bool targetStill = PTarget->PAI == nullptr || PTarget->PAI->PathFind == nullptr || !PTarget->PAI->PathFind->IsFollowingPath();

    // Trick Attack: on the line from the target through the ally, just past
    // the ally - so the ally stands between the bot and the target (within
    // the engine's few degrees: areInLine). Only while the target stands still.
    if (meleeStance && targetStill && m_Tick < taUntil_ && PChar->PParty != nullptr)
    {
        CBattleEntity* PAlly = nullptr;
        for (auto* PMember : PChar->PParty->members)
        {
            if (PMember != nullptr && PMember->id == taAllyId_ && PMember != PChar && !PMember->isDead() &&
                PMember->loc.zone == PChar->loc.zone)
            {
                PAlly = PMember;
                break;
            }
        }

        const float ax = PAlly ? PAlly->loc.p.x - PTarget->loc.p.x : 0.0f;
        const float az = PAlly ? PAlly->loc.p.z - PTarget->loc.p.z : 0.0f;
        const float ad = std::sqrt(ax * ax + az * az);
        if (PAlly != nullptr && ad >= 0.5f && ad < range + 2.0f)
        {
            position_t spot = PTarget->loc.p;
            const float want = ad + kTrickBehindYalms;
            spot.x += ax / ad * want;
            spot.z += az / ad * want;
            spot.y = PAlly->loc.p.y;

            if (distance(PChar->loc.p, spot) <= kTrickSpotYalms)
            {
                path->Clear(); // in place: hold it
                path->LookAt(PTarget->loc.p);
                return;
            }

            if (!path->IsFollowingPath() || m_Tick - taMovedAt_ > std::chrono::seconds(1))
            {
                taMovedAt_ = m_Tick;
                if (!path->PathTo(spot, PATHFLAG_NONE))
                {
                    taUntil_ = {}; // can't stand there: give it up
                }
            }

            if (path->IsFollowingPath())
            {
                path->FollowPath(m_Tick);
                return;
            }
        }
    }

    // A stance (Sneak Attack, a boss's flanks - SetFlank): in reach but not at
    // its angle round the target - walk round to it. Only while it stands
    // still (it faces whoever it's fighting). At melee range, or standing off
    // (a caster held at a boss's side, out of its breath).
    const bool flanking = m_Tick < flankUntil_;
    if (flanking && targetStill && dist <= range + 1.0f && !inStance(PChar->loc.p, PTarget->loc.p, flankAngle_) &&
        (!path->IsFollowingPath() || m_Tick - flankMovedAt_ > std::chrono::seconds(2)))
    {
        flankMovedAt_ = m_Tick;
        if (path->PathTo(meleeSpot(PChar, PTarget, range - kStandInset, true, flankAngle_), PATHFLAG_NONE))
        {
            path->FollowPath(m_Tick);
            return;
        }
    }
    if (meleeStance && targetStill && dist < range - kTooCloseInset && !path->IsFollowingPath() && m_Tick - standOffAt_ > kStandOffEvery)
    {
        standOffAt_ = m_Tick;
        if (path->PathTo(meleeSpot(PChar, PTarget, range - kStandInset), PATHFLAG_NONE))
        {
            path->FollowPath(m_Tick);
            return;
        }
    }

    if (dist <= range - 0.3f)
    {
        if (path->IsFollowingPath() && dist >= range - kTooCloseInset && (!flanking || inStance(PChar->loc.p, PTarget->loc.p, flankAngle_)))
        {
            path->Clear(); // in reach and clear of its body - stop here
        }

        if (path->IsFollowingPath())
        {
            path->FollowPath(m_Tick); // still stepping out
            return;
        }

        path->LookAt(PTarget->loc.p);
        return;
    }

    // Re-path when idle or when the target has moved away from where we aimed.
    if (!path->IsFollowingPath() || distance(chaseAim_, PTarget->loc.p) > 2.0f)
    {
        chaseAim_ = PTarget->loc.p;
        if ((meleeStance && dist < 12.0f) || flanking)
        {
            // Close (or holding a stance): run to a spot of its own on the reach circle.
            if (!path->PathTo(meleeSpot(PChar, PTarget, range - kStandInset, flanking, flankAngle_), PATHFLAG_RUN))
            {
                path->PathAround(PTarget->loc.p, std::max(range - kStandInset, 0.5f), PATHFLAG_RUN);
            }
        }
        else
        {
            path->PathAround(PTarget->loc.p, std::max(range - kStandInset, 0.5f), PATHFLAG_RUN);
        }
    }

    if (path->IsFollowingPath())
    {
        path->FollowPath(m_Tick);
        checkZoneLineArea(false); // track the area, but never zone out mid-fight
    }
}

namespace
{

constexpr float kRouteMinYalms     = 40.0f; // walks at least this long are planned as a whole route
constexpr float kRouteSameDestYalms = 8.0f; // a new order this close to the route's end keeps the route
constexpr auto  kRouteReplanEvery  = std::chrono::seconds(3); // at most one route search per bot this often

} // namespace

void CWorldBotController::clearRoute()
{
    route_.clear();
    routeDest_.reset();
}

// Moves on to the next corner of the route. False when there's none left.
auto CWorldBotController::nextRouteLeg() -> bool
{
    if (route_.empty())
    {
        return false;
    }

    wanderTarget_ = route_.front();
    route_.pop_front();
    return true;
}

void CWorldBotController::SetWanderTarget(const position_t& dest)
{
    // Still heading for (nearly) the same place: carry on with the route.
    if (routeDest_ && wanderTarget_ && distance(*routeDest_, dest) <= kRouteSameDestYalms)
    {
        return;
    }

    clearRoute();
    wanderTarget_ = dest;

    // A long walk: plan the whole route once and walk it corner by corner.
    // The normal pathing serves far targets in chunks that each end at what's
    // closest in a straight line - the top of a cliff the way round goes
    // past - and gives up there. Throttled: a bot re-ordered every tick (a
    // party member following) doesn't search every tick.
    auto* zone = POwner->loc.zone;
    if (zone == nullptr || zone->navMesh() == nullptr || distance(POwner->loc.p, dest) < kRouteMinYalms || m_Tick < routePlannedAt_ + kRouteReplanEvery)
    {
        return;
    }

    routePlannedAt_ = m_Tick;
    if (auto route = zone->navMesh()->findRoute(POwner->loc.p, dest); route && !route->empty())
    {
        route_.assign(route->begin(), route->end());
        if (distance(route_.back(), dest, true) <= 4.0f && std::abs(route_.back().y - dest.y) <= 2.5f)
        {
            route_.push_back(dest); // the exact spot asked for, only if close to the navmesh end
        }
        routeDest_ = dest;
        nextRouteLeg();

        if (POwner->PAI->PathFind)
        {
            POwner->PAI->PathFind->Clear(); // start on the first leg now
        }
    }
}

void CWorldBotController::ClearWanderTarget()
{
    wanderTarget_.reset();
    clearRoute();
}

void CWorldBotController::SetCombatRange(float yalms)
{
    combatRange_ = std::max(yalms, 0.0f);
}

void CWorldBotController::SetFlank(std::chrono::milliseconds duration, float angle)
{
    flankUntil_ = duration.count() > 0 ? m_Tick + duration : timer::time_point{};
    flankAngle_ = angle;
}

void CWorldBotController::SetTrickAttackAlly(uint32 allyId, std::chrono::milliseconds duration)
{
    taAllyId_ = allyId;
    taUntil_  = (allyId != 0 && duration.count() > 0) ? m_Tick + duration : timer::time_point{};
    if (taUntil_ != timer::time_point{})
    {
        flankUntil_ = {}; // (not behind the target as well)
    }
}

auto CWorldBotController::SenseDue(const timer::time_point now) -> bool
{
    if (now < nextSense_)
    {
        return false;
    }

    nextSense_ = now + 1s;
    return true;
}

void CWorldBotController::SetIntendedZoneLine(uint32 zoneLineId)
{
    intendedZoneLine_ = zoneLineId;
}

auto CWorldBotController::TakePendingZoneLine() -> uint32
{
    return std::exchange(pendingZoneLine_, 0);
}

void CWorldBotController::checkZoneLineArea(bool allowCrossing)
{
    const auto area = botutils::FindBotZoneLineAt(POwner->loc.zone, POwner->loc.p);

    // Only the zone line it's actually travelling to (SetIntendedZoneLine) - a
    // path that happens to run through another line's area (say, the entrance
    // it just came in by) mustn't send it back out: that ping-ponged bots
    // between two zones forever.
    if (allowCrossing && zoneLineAreaKnown_ && area != 0 && area == intendedZoneLine_ && area != currentZoneLineArea_ && pendingZoneLine_ == 0)
    {
        pendingZoneLine_ = area;
    }

    currentZoneLineArea_ = area;
    zoneLineAreaKnown_   = true;
}
