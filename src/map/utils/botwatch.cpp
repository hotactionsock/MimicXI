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

#include "botwatch.h"
#include "botlog.h"
#include "botutils.h"

#include "common/database.h"
#include "common/utils.h"
#include "common/earth_time.h"
#include "common/tracy.h"

#include "ai/ai_container.h"
#include "entities/char_entity.h"
#include "entities/mob_entity.h"
#include "entities/pet_entity.h"
#include "map_engine.h"
#include "map_networking.h"
#include "map_session.h"
#include "map_session_container.h"
#include "packets/basic.h"
#include "utils/zoneutils.h"
#include "alliance.h"
#include "party.h"
#include "status_effect.h"
#include "status_effect_container.h"
#include "zone.h"
#include "zone_entities.h"

#include "entities/trust_entity.h"

#include <asio/io_context.hpp>
#include <asio/ip/address_v4.hpp>
#include <asio/ip/udp.hpp>
#include <asio/ts/buffer.hpp>

#include <algorithm>
#include <chrono>
#include <deque>
#include <format>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>

namespace botutils
{

namespace
{

constexpr uint32 kMaxWatched     = 50;    // bots snapshotted per update, at most
constexpr float  kMobRadius      = 60.0f; // yalms
constexpr float  kCharRadius     = 80.0f;
constexpr size_t kMaxMobs        = 60;
constexpr size_t kMaxChars       = 40;
constexpr float  kMovingYalms    = 0.3f;  // moved this far since the last snapshot = walking

// The live stream (UpdateBotStream).
constexpr uint16 kStreamPort      = 54231;
constexpr float  kStreamRadius    = 50.0f;
constexpr size_t kStreamMax       = 90;
constexpr uint32 kStreamLookEvery = 40; // frames: every look again this often (a viewer that just opened)

std::unordered_map<uint32, position_t> g_lastPos; // per watched bot, for "moving"
std::unordered_set<uint32>              g_watched; // as of the last update
std::unordered_map<uint32, std::string> g_notes;   // SetBotWatchNote

// SetBotWatchCamp: where its party is camping (or heading to camp) for EXP.
struct BotWatchCamp
{
    uint16 zoneId{ 0 };
    bool   hasSpot{ false };
    float  x{ 0 }, y{ 0 }, z{ 0 };
};
std::unordered_map<uint32, BotWatchCamp> g_camps;

// Battle log (CaptureBotBattlePacket): per watched bot, the latest combat
// records as JSON, oldest first. seq is global and only grows, so the
// website can tell which records it has already shown.
constexpr size_t kMaxBattleRecords = 80;
std::unordered_map<uint32, std::deque<std::string>> g_battle;
uint64                                              g_battleSeq = 0;

// A name for an entity id as the bot's client would show it ("" if unknown).
auto entityName(CCharEntity* PChar, uint32 id) -> std::string
{
    if (id == 0)
    {
        return {};
    }

    if (id < 0x1000000)
    {
        if (auto* POther = zoneutils::GetChar(id))
        {
            return POther->getName();
        }
    }

    // Its own and its party's pets: a pet's id doesn't carry its targid in
    // the low bits (an automaton 0x106D846 had targid 0x746), so the zone
    // lookup below missed them - the log said "someone".
    const auto petOf = [id](CBattleEntity* PMember) -> CBattleEntity*
    {
        return PMember != nullptr && PMember->PPet != nullptr && PMember->PPet->id == id ? PMember->PPet : nullptr;
    };

    if (auto* PPet = petOf(PChar))
    {
        return HumanName(PPet->getName());
    }

    if (PChar->PParty != nullptr)
    {
        for (auto* PMember : PChar->PParty->members)
        {
            if (auto* PPet = petOf(PMember))
            {
                return HumanName(PPet->getName());
            }
        }
    }

    if (PChar->loc.zone != nullptr)
    {
        if (auto* PEntity = PChar->loc.zone->GetEntity(static_cast<uint16>(id & 0xFFF)); PEntity != nullptr && PEntity->id == id)
        {
            return HumanName(PEntity->getName());
        }

        // Anyone else's pet in the zone (another party's automaton): by id.
        std::string name;
        // clang-format off
        PChar->loc.zone->ForEachPet([&](CPetEntity* PPet)
        {
            if (name.empty() && PPet != nullptr && PPet->id == id)
            {
                name = HumanName(PPet->getName());
            }
        });
        // clang-format on
        if (!name.empty())
        {
            return name;
        }
    }

    return {};
}

// Is this an adventurer's pet (an automaton, a wyvern, an avatar - anyone's)?
// The website shows those as allies, not foes.
auto isAdventurerPet(CCharEntity* PChar, uint32 id) -> bool
{
    if (id < 0x1000000 || PChar->loc.zone == nullptr)
    {
        return false;
    }

    bool found = false;
    // clang-format off
    PChar->loc.zone->ForEachPet([&](CPetEntity* PPet)
    {
        if (!found && PPet != nullptr && PPet->id == id && PPet->PMaster != nullptr && PPet->PMaster->objtype == TYPE_PC)
        {
            found = true;
        }
    });
    // clang-format on
    return found;
}

// The bot, its pet, and its party members and their pets: whose fights its
// battle log follows (as the in-game log does with default filters).
auto battleCircle(CCharEntity* PChar) -> std::unordered_set<uint32>
{
    std::unordered_set<uint32> ids = { PChar->id };
    if (PChar->PPet != nullptr)
    {
        ids.insert(PChar->PPet->id);
    }

    if (PChar->PParty != nullptr)
    {
        for (auto* PMember : PChar->PParty->members)
        {
            if (PMember != nullptr)
            {
                ids.insert(PMember->id);
                if (PMember->PPet != nullptr)
                {
                    ids.insert(PMember->PPet->id);
                }
            }
        }
    }

    return ids;
}

// HP / MP / TP of everyone in its party (and alliance) this process hosts,
// for the live view's party card: [{"id","hp","max_hp","mp","max_mp","tp"}].
// Its status effects, for the live view's effect badges: [[id, seconds
// left (-1 = no timer)], ...] - only those with an icon (the client shows).
auto fxJson(CBattleEntity* PEntity) -> std::string
{
    std::string out;
    if (PEntity == nullptr || PEntity->StatusEffectContainer == nullptr)
    {
        return out;
    }

    const auto now = timer::now();
    PEntity->StatusEffectContainer->ForEachEffect([&](const CStatusEffect& effect)
    {
        if (effect.GetIcon() == 0)
        {
            return;
        }

        int64 left = -1;
        if (effect.GetDuration() > timer::duration::zero())
        {
            left = std::max<int64>(0, std::chrono::duration_cast<std::chrono::seconds>(effect.GetStartTime() + effect.GetDuration() - now).count());
        }

        // The icon, as the client shows it: finishing moves all sit on
        // Finishing Move 1 with the count as power - only the icon says
        // 2, 3, 4, 5+ (job_utils/dancer.lua setFinishingMoves).
        out += std::format("{}[{},{}]", out.empty() ? "" : ",", static_cast<uint16>(effect.GetIcon()), left);
    });

    return out;
}

// Its pet, for the live view (vitals card, party card, Pet tab): null when it
// has none. type: avatar, wyvern, jug, charmed, automaton, ... (PET_TYPE).
auto petJson(CBattleEntity* PMaster) -> std::string
{
    auto* PPet = PMaster != nullptr ? PMaster->PPet : nullptr;
    if (PPet == nullptr || PPet->isDead())
    {
        return "null";
    }

    std::string type = "charmed";
    if (auto* PPetEntity = dynamic_cast<CPetEntity*>(PPet))
    {
        switch (PPetEntity->getPetType())
        {
            case PET_TYPE::AVATAR: type = "avatar"; break;
            case PET_TYPE::WYVERN: type = "wyvern"; break;
            case PET_TYPE::JUG_PET: type = "jug"; break;
            case PET_TYPE::AUTOMATON: type = "automaton"; break;
            case PET_TYPE::LUOPAN: type = "luopan"; break;
            default: type = "other"; break;
        }
    }

    return std::format(R"({{"id":{},"name":"{}","type":"{}","level":{},"hp":{},"max_hp":{},"mp":{},"max_mp":{},"tp":{},"fx":[{}]}})", PPet->id,
                       JsonEscape(HumanName(PPet->getName())), type, PPet->GetMLevel(), PPet->health.hp, PPet->GetMaxHP(), PPet->health.mp,
                       PPet->GetMaxMP(), PPet->health.tp, fxJson(PPet));
}

// A Puppetmaster's automaton set-up (whether or not it's activated): head and
// frame as item ids, the 12 attachment slots as item ids (0 = empty), and the
// elemental capacity used / available per element (fire .. dark).
auto automatonJson(CCharEntity* PChar) -> std::string
{
    if (PChar->GetMJob() != xi::Job::PUP && PChar->GetSJob() != xi::Job::PUP)
    {
        return "null";
    }

    std::string attachments;
    for (uint8 i = 0; i < 12; ++i)
    {
        const auto id = PChar->getAutomatonAttachment(i);
        attachments += std::format("{}{}", i ? "," : "", id ? 8448 + id : 0);
    }

    std::string used;
    std::string max;
    for (uint8 e = 0; e < 8; ++e)
    {
        used += std::format("{}{}", e ? "," : "", PChar->getAutomatonElementCapacity(e));
        max += std::format("{}{}", e ? "," : "", PChar->getAutomatonElementMax(e));
    }

    return std::format(R"({{"name":"{}","head":{},"frame":{},"attachments":[{}],"used":[{}],"max":[{}]}})",
                       JsonEscape(PChar->automatonInfo_.automatonName), 8192 + static_cast<uint16>(PChar->getAutomatonHead()),
                       8192 + static_cast<uint16>(PChar->getAutomatonFrame()), attachments, used, max);
}

// A Summoner's pacts (summon spell ids it knows: Fire Spirit .. Cait Sith).
auto pactsJson(CCharEntity* PChar) -> std::string
{
    if (PChar->GetMJob() != xi::Job::SMN && PChar->GetSJob() != xi::Job::SMN)
    {
        return {};
    }

    std::string out;
    for (uint16 id = 288; id <= 307; ++id)
    {
        if (PChar->m_SpellList[id])
        {
            out += std::format("{}{}", out.empty() ? "" : ",", id);
        }
    }

    return out;
}

auto partyJson(CCharEntity* PChar) -> std::string
{
    if (PChar->PParty == nullptr)
    {
        return {};
    }

    std::vector<CParty*> parties = { PChar->PParty };
    if (PChar->PParty->m_PAlliance != nullptr)
    {
        parties = PChar->PParty->m_PAlliance->partyList;
    }

    std::string out;
    for (auto* PParty : parties)
    {
        if (PParty == nullptr)
        {
            continue;
        }
        for (auto* PMember : PParty->members)
        {
            if (PMember == nullptr)
            {
                continue;
            }
            out += std::format(R"({}{{"id":{},"hp":{},"max_hp":{},"mp":{},"max_mp":{},"tp":{},"fx":[{}],"pet":{}}})", out.empty() ? "" : ",", PMember->id,
                               PMember->health.hp, PMember->GetMaxHP(), PMember->health.mp, PMember->GetMaxMP(), PMember->health.tp, fxJson(PMember), petJson(PMember));
        }
    }
    return out;
}

auto battleJson(uint32 charId) -> std::string
{
    std::string out;
    if (const auto it = g_battle.find(charId); it != g_battle.end())
    {
        for (const auto& record : it->second)
        {
            out += (out.empty() ? "" : ",") + record;
        }
    }
    return out;
}

auto liveBot(uint32 charId) -> CCharEntity*
{
    auto* session = g_PMapEngine->networking().sessions().getSessionByCharId(charId);
    if (session == nullptr || !session->isBotSession || !session->PChar || session->PChar->loc.zone == nullptr)
    {
        return nullptr;
    }

    return session->PChar.get();
}

// "x":1.2,"z":3.4 - positions to one decimal (yalms).
auto pos(const position_t& p) -> std::string
{
    return std::format(R"("x":{:.1f},"y":{:.1f},"z":{:.1f})", p.x, p.y, p.z);
}

// The party camp, for the live view's map pin: {"zone_id","x","y","z"} (no
// x/y/z before the leader has picked a spot), or null.
auto campJson(uint32 charId) -> std::string
{
    const auto it = g_camps.find(charId);
    if (it == g_camps.end() || it->second.zoneId == 0)
    {
        return "null";
    }

    const auto& c = it->second;
    if (!c.hasSpot)
    {
        return std::format(R"({{"zone_id":{}}})", c.zoneId);
    }

    return std::format(R"({{"zone_id":{},"x":{:.1f},"y":{:.1f},"z":{:.1f}}})", c.zoneId, c.x, c.y, c.z);
}

auto snapshot(CCharEntity* PChar) -> std::string
{
    auto* PZone = PChar->loc.zone;

    // Party members, for "claimed by my party".
    std::unordered_set<uint32> party;
    if (PChar->PParty != nullptr)
    {
        for (auto* PMember : PChar->PParty->members)
        {
            party.insert(PMember->id);
        }
    }

    // What it's doing.
    std::string state = "idle";
    if (PChar->isDead())
    {
        state = "dead";
    }
    else if (PChar->PAI->IsEngaged())
    {
        state = "fighting";
    }
    else if (PChar->StatusEffectContainer->HasStatusEffect(xi::StatusEffect::Healing))
    {
        state = "resting";
    }
    else if (const auto it = g_lastPos.find(PChar->id); it != g_lastPos.end() && distance(it->second, PChar->loc.p) >= kMovingYalms)
    {
        state = "moving";
    }

    g_lastPos[PChar->id] = PChar->loc.p;

    std::string target = "null";
    if (auto* PTarget = PChar->GetBattleTarget(); PTarget != nullptr && !PTarget->isDead())
    {
        target = std::format(R"({{"id":{},"name":"{}","hpp":{},{},"fx":[{}]}})", PTarget->id, JsonEscape(HumanName(PTarget->getName())), PTarget->GetHPP(),
                             pos(PTarget->loc.p), fxJson(PTarget));
    }

    // Mobs around it, nearest first.
    struct Near
    {
        float       dist;
        std::string json;
    };

    std::vector<Near> mobs;
    // clang-format off
    PZone->GetZoneEntities()->ForEachMob([&](CMobEntity* PMob)
    {
        if (PMob->isDead() || PMob->status == xi::Status::Disappear || PMob->PMaster != nullptr || PMob->allegiance != xi::Allegiance::Mob)
        {
            return;
        }

        const float d = distance(PChar->loc.p, PMob->loc.p);
        if (d > kMobRadius)
        {
            return;
        }

        std::string claim = "none";
        if (PMob->m_OwnerID.isSet())
        {
            const auto owner = PMob->m_OwnerID.UniqueNo;
            claim            = owner == PChar->id ? "mine" : (party.contains(owner) ? "party" : "other");
        }

        mobs.push_back(Near{ d, std::format(R"({{"id":{},"name":"{}","level":{},"hpp":{},{},"claim":"{}","aggro":{},"nm":{},"engaged":{}}})",
                                            PMob->id, JsonEscape(HumanName(PMob->getName())), PMob->GetMLevel(), PMob->GetHPP(), pos(PMob->loc.p), claim,
                                            PMob->m_Aggro ? "true" : "false",
                                            (PMob->m_Type & xi::MobType::Notorious) != xi::MobType::Normal ? "true" : "false",
                                            PMob->PAI->IsEngaged() ? "true" : "false") });
    });

    std::vector<Near> chars;
    PZone->ForEachChar([&](CCharEntity* POther)
    {
        if (POther == PChar || POther->status == xi::Status::Disappear)
        {
            return;
        }

        const float d = distance(PChar->loc.p, POther->loc.p);
        if (d > kCharRadius)
        {
            return;
        }

        chars.push_back(Near{ d, std::format(R"({{"id":{},"name":"{}","bot":{},"party":{},"job":{},"level":{},"sub":{},"sub_level":{},{}}})",
                                             POther->id, JsonEscape(POther->getName()), IsBotEntity(POther) ? "true" : "false",
                                             party.contains(POther->id) ? "true" : "false", static_cast<uint8>(POther->GetMJob()),
                                             POther->GetMLevel(), static_cast<uint8>(POther->GetSJob()), POther->GetSLevel(),
                                             pos(POther->loc.p)) });
    });
    // clang-format on

    const auto join = [](std::vector<Near>& list, size_t max)
    {
        std::sort(list.begin(), list.end(),
                  [](const Near& a, const Near& b)
                  {
                      return a.dist < b.dist;
                  });

        std::string out;
        for (size_t i = 0; i < list.size() && i < max; ++i)
        {
            out += (i ? "," : "") + list[i].json;
        }

        return out;
    };

    std::string lines;
    for (const auto& line : GetBotZoneLines(static_cast<xi::ZoneId>(PChar->getZone())))
    {
        lines += std::format(R"({}{{"id":{},"to":{},{}}})", lines.empty() ? "" : ",", line.zoneLineId, line.destinationZoneId, pos(line.origin));
    }

    return std::format(R"({{"online":true,"zone_id":{},{},"rot":{},"level":{},"job":{},"sub":{},"sub_level":{},"hp":{},"max_hp":{},)"
                       R"("mp":{},"max_mp":{},"tp":{},"state":"{}","target":{},"mobs":[{}],"chars":[{}],"lines":[{}],"ai":"{}","battle":[{}],"party":[{}],"camp":{},"fx":[{}],"pet":{},"automaton":{},"pacts":[{}]}})",
                       static_cast<uint16>(PChar->getZone()), pos(PChar->loc.p), PChar->loc.p.rotation, PChar->GetMLevel(),
                       static_cast<uint8>(PChar->GetMJob()), static_cast<uint8>(PChar->GetSJob()), PChar->GetSLevel(), PChar->health.hp, PChar->GetMaxHP(), PChar->health.mp, PChar->GetMaxMP(),
                       PChar->health.tp, state, target, join(mobs, kMaxMobs), join(chars, kMaxChars), lines,
                       JsonEscape(g_notes.contains(PChar->id) ? g_notes[PChar->id] : std::string()), battleJson(PChar->id), partyJson(PChar),
                       campJson(PChar->id), fxJson(PChar), petJson(PChar), automatonJson(PChar), pactsJson(PChar));
}

} // namespace

void UpdateBotWatch()
{
    TracyZoneScoped;

    if (g_PMapEngine == nullptr)
    {
        return;
    }

    const uint32 now = earth_time::timestamp();

    std::vector<uint32> watched;
    {
        const auto rset = db::preparedStmt("SELECT charid FROM world_bot_watch WHERE until_ts >= ? ORDER BY until_ts DESC LIMIT ?", now, kMaxWatched);
        FOR_DB_MULTIPLE_RESULTS(rset)
        {
            watched.push_back(rset->get<uint32>("charid"));
        }
    }

    std::unordered_set<uint32> stillWatched;
    for (const auto charId : watched)
    {
        // Only bots this map process hosts (another process writes its own).
        auto* PChar = liveBot(charId);
        if (PChar == nullptr)
        {
            continue;
        }

        stillWatched.insert(charId);
        db::preparedStmt("INSERT INTO world_bot_live (charid, ts, zone_id, data) VALUES (?, ?, ?, ?) "
                         "ON DUPLICATE KEY UPDATE ts = VALUES(ts), zone_id = VALUES(zone_id), data = VALUES(data)",
                         charId, now, static_cast<uint16>(PChar->getZone()), snapshot(PChar));
    }

    std::erase_if(g_lastPos,
                  [&](const auto& entry)
                  {
                      return !stillWatched.contains(entry.first);
                  });
    std::erase_if(g_notes,
                  [&](const auto& entry)
                  {
                      return !stillWatched.contains(entry.first);
                  });
    std::erase_if(g_camps,
                  [&](const auto& entry)
                  {
                      return !stillWatched.contains(entry.first);
                  });
    std::erase_if(g_battle,
                  [&](const auto& entry)
                  {
                      return !stillWatched.contains(entry.first);
                  });

    g_watched = std::move(stillWatched);
}

namespace
{

struct StreamSocket
{
    asio::io_context      io;
    asio::ip::udp::socket sock{ io };
    asio::ip::udp::endpoint to;
    bool                  ok{ false };
    bool                  tried{ false };
};

void streamSend(const std::string& msg)
{
    static StreamSocket s;
    if (!s.tried)
    {
        s.tried = true;
        asio::error_code ec;
        s.sock.open(asio::ip::udp::v4(), ec);
        if (!ec)
        {
            s.sock.non_blocking(true, ec);
            s.to = asio::ip::udp::endpoint(asio::ip::make_address_v4("127.0.0.1"), kStreamPort);
            s.ok = true;
        }
    }
    if (!s.ok || msg.size() > 60000)
    {
        return;
    }
    asio::error_code ec;
    s.sock.send_to(asio::buffer(msg.data(), msg.size()), s.to, 0, ec); // (nobody listening: dropped)
}

std::unordered_map<uint32, std::unordered_map<uint32, uint64>> g_sentLooks; // watched bot -> entity -> look hash
std::unordered_map<uint32, uint32>                             g_streamFrame;

auto lookHash(const CBaseEntity* PEntity) -> uint64
{
    const auto& l = PEntity->look;
    uint64      h = 1469598103934665603ULL;
    for (const uint16 v : { l.size, l.modelid, l.head, l.body, l.hands, l.legs, l.feet, l.main, l.sub, l.ranged })
    {
        h = (h ^ v) * 1099511628211ULL;
    }
    for (const char c : PEntity->getName())
    {
        h = (h ^ static_cast<uint8>(c)) * 1099511628211ULL;
    }
    return h;
}

} // namespace

void UpdateBotStream()
{
    TracyZoneScoped;

    for (const auto charId : g_watched)
    {
        auto* PChar = liveBot(charId);
        if (PChar == nullptr || PChar->loc.zone == nullptr)
        {
            continue;
        }

        auto& sent  = g_sentLooks[charId];
        auto& frame = g_streamFrame[charId];
        if (frame % 4 == 0)
        {
            // Who it can see: a bot never fills its spawn lists of players,
            // pets and trusts (no client asks), and the zone only sends a
            // character's actions to those who have it listed - so a watched
            // bot's party swung at nothing on the live view. Once a second,
            // watched bots only.
            PChar->loc.zone->SpawnPCs(PChar);
            PChar->loc.zone->SpawnPETs(PChar);
            PChar->loc.zone->SpawnTRUSTs(PChar);
        }
        if (frame++ % kStreamLookEvery == 0)
        {
            sent.clear();
        }

        struct Item
        {
            float        dist;
            CBaseEntity* e;
            uint8        kind; // 0 it, 1 a character, 2 a monster, 3 a pet / trust / ally
        };
        std::vector<Item> items;
        items.push_back(Item{ 0.0f, PChar, 0 });

        // clang-format off
        PChar->loc.zone->ForEachChar([&](CCharEntity* POther)
        {
            if (POther == PChar || POther->status == xi::Status::Disappear)
            {
                return;
            }
            const float d = distance(PChar->loc.p, POther->loc.p);
            if (d <= kStreamRadius)
            {
                items.push_back(Item{ d, POther, 1 });
            }
        });
        PChar->loc.zone->GetZoneEntities()->ForEachMob([&](CMobEntity* PMob)
        {
            if (PMob->status == xi::Status::Disappear)
            {
                return;
            }
            const float d = distance(PChar->loc.p, PMob->loc.p);
            if (d <= kStreamRadius)
            {
                const bool ally = PMob->PMaster != nullptr || PMob->allegiance != xi::Allegiance::Mob;
                items.push_back(Item{ d, PMob, static_cast<uint8>(ally ? 3 : 2) });
            }
        });
        // clang-format on
        // (pets and trusts of characters: their own lists)
        PChar->loc.zone->ForEachChar(
            [&](CCharEntity* POther)
            {
                if (POther->PPet != nullptr && POther->PPet->status != xi::Status::Disappear)
                {
                    const float d = distance(PChar->loc.p, POther->PPet->loc.p);
                    if (d <= kStreamRadius)
                    {
                        items.push_back(Item{ d, POther->PPet, 3 });
                    }
                }
                for (auto* PTrust : POther->PTrusts)
                {
                    if (PTrust != nullptr && PTrust->status != xi::Status::Disappear && distance(PChar->loc.p, PTrust->loc.p) <= kStreamRadius)
                    {
                        items.push_back(Item{ distance(PChar->loc.p, PTrust->loc.p), PTrust, 3 });
                    }
                }
            });

        std::sort(items.begin(), items.end(),
                  [](const Item& a, const Item& b)
                  {
                      return a.dist < b.dist;
                  });
        if (items.size() > kStreamMax)
        {
            items.resize(kStreamMax);
        }

        std::string ents;
        std::string looks;
        for (const auto& it : items)
        {
            auto*       e    = it.e;
            auto*       PBat = dynamic_cast<CBattleEntity*>(e);
            const uint8 hpp  = PBat ? PBat->GetHPP() : 100;
            ents += std::format("{}[{},{},{:.2f},{:.2f},{:.2f},{},{},{},{},{},{}]", ents.empty() ? "" : ",", e->id, it.kind, e->loc.p.x, e->loc.p.y, e->loc.p.z,
                                e->loc.p.rotation, hpp, static_cast<uint8>(e->animation), static_cast<uint8>(e->status), e->GetSpeed(),
                                PBat && PBat->GetBattleTarget() ? PBat->GetBattleTarget()->id : 0);

            const uint64 h = lookHash(e);
            if (const auto f = sent.find(e->id); f == sent.end() || f->second != h)
            {
                sent[e->id] = h;
                const auto& l    = e->look;
                const auto  name = it.kind == 1 || it.kind == 0 ? e->getName() : HumanName(e->getName());
                looks += std::format(R"({}{{"id":{},"k":{},"n":"{}","sz":{},"m":{},"eq":[{},{},{},{},{},{},{},{}],"lv":{}}})", looks.empty() ? "" : ",", e->id,
                                     it.kind, JsonEscape(name), l.size, l.modelid, l.head, l.body, l.hands, l.legs, l.feet, l.main, l.sub, l.ranged,
                                     PBat ? PBat->GetMLevel() : 0);
            }
        }

        // (gone from around it: forgotten, so a return re-sends its look)
        std::unordered_set<uint32> here;
        for (const auto& it : items)
        {
            here.insert(it.e->id);
        }
        std::erase_if(sent,
                      [&](const auto& entry)
                      {
                          return !here.contains(entry.first);
                      });

        streamSend(std::format(R"({{"t":"f","c":{},"ms":{},"z":{},"me":{{"hp":{},"mhp":{},"mp":{},"mmp":{},"tp":{}}},"e":[{}],"l":[{}]}})", charId,
                               std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::system_clock::now().time_since_epoch()).count(),
                               static_cast<uint16>(PChar->getZone()), PChar->health.hp, PChar->GetMaxHP(), PChar->health.mp, PChar->GetMaxMP(),
                               PChar->health.tp, ents, looks));
    }

    std::erase_if(g_sentLooks,
                  [&](const auto& entry)
                  {
                      return !g_watched.contains(entry.first);
                  });
    std::erase_if(g_streamFrame,
                  [&](const auto& entry)
                  {
                      return !g_watched.contains(entry.first);
                  });
}

void CaptureBotBattlePacket(CCharEntity* PChar, CBasicPacket& packet)
{
    const auto type = packet.getType();
    if (type != 0x028 && type != 0x029 && type != 0x02D)
    {
        return;
    }

    uint8*      raw    = packet;
    const auto  circle = battleCircle(PChar);
    const auto  now    = earth_time::timestamp();
    std::string record;

    if (type == 0x028)
    {
        // GP_SERV_COMMAND_BATTLE2::pack in reverse (as its unpack does).
        uint32_t   bitOffset = 8 * 5;
        const auto bits      = [&](uint8 n) -> uint64
        {
            const auto value = unpackBitsBE(raw, bitOffset, n);
            bitOffset += n;
            return value;
        };

        const auto actor   = static_cast<uint32>(bits(32));
        const auto targets = static_cast<uint8>(bits(6));
        bits(4); // res_sum
        const auto category = static_cast<uint8>(bits(4));
        const auto arg      = static_cast<uint32>(bits(32));
        bits(32); // recast

        bool        relevant = circle.contains(actor);
        std::string targetJson;
        for (uint8 t = 0; t < targets && t < 15; ++t)
        {
            const auto  id      = static_cast<uint32>(bits(32));
            const auto  results = static_cast<uint8>(bits(4));
            std::string resultJson;
            relevant = relevant || circle.contains(id);

            for (uint8 r = 0; r < results && r < 8; ++r)
            {
                const auto miss = bits(3);
                bits(2);  // kind
                bits(12); // animation
                bits(5);  // info
                bits(5);  // distortion, knockback
                const auto value   = bits(17);
                const auto message = bits(10);
                bits(31); // modifier

                uint64 procMessage = 0, procValue = 0, reactMessage = 0, reactValue = 0;
                if (bits(1))
                {
                    bits(6);
                    bits(4);
                    procValue   = bits(17);
                    procMessage = bits(10);
                }
                if (bits(1))
                {
                    bits(6);
                    bits(4);
                    reactValue   = bits(14);
                    reactMessage = bits(10);
                }

                resultJson += std::format("{}[{},{},{},{},{},{},{}]", resultJson.empty() ? "" : ",", message, value, miss, procMessage, procValue,
                                          reactMessage, reactValue);
            }

            targetJson += std::format(R"({}{{"id":{},"n":"{}","f":{},"r":[{}]}})", targetJson.empty() ? "" : ",", id, JsonEscape(entityName(PChar, id)),
                                      (circle.contains(id) || isAdventurerPet(PChar, id)) ? 1 : 0, resultJson);
        }

        if (!relevant)
        {
            return;
        }

        // af: the actor is on its side (it, its party, their pets) - the
        // website shows those as allies, not foes.
        record = std::format(R"({{"s":{},"t":{},"k":"a","cmd":{},"arg":{},"a":{},"an":"{}","af":{},"tg":[{}]}})", ++g_battleSeq, now, category, arg,
                             actor, JsonEscape(entityName(PChar, actor)), (circle.contains(actor) || isAdventurerPet(PChar, actor)) ? 1 : 0, targetJson);
    }
    else
    {
        // 0x029: cas, tar, data, data2, idx, idx, message
        // 0x02D: cas, tar, idx, idx, data, data2, message
        uint8*     body    = raw + 4;
        const auto caster  = ::ref<uint32>(body, 0);
        const auto target  = ::ref<uint32>(body, 4);
        const auto data    = ::ref<uint32>(body, type == 0x029 ? 8 : 12);
        const auto data2   = ::ref<uint32>(body, type == 0x029 ? 12 : 16);
        const auto message = ::ref<uint16>(body, 20);
        if (!circle.contains(caster) && !circle.contains(target))
        {
            return;
        }

        record = std::format(R"({{"s":{},"t":{},"k":"m","msg":{},"a":{},"an":"{}","af":{},"tid":{},"tn":"{}","tf":{},"d":{},"d2":{}}})", ++g_battleSeq, now,
                             message, caster, JsonEscape(entityName(PChar, caster)), (circle.contains(caster) || isAdventurerPet(PChar, caster)) ? 1 : 0, target,
                             JsonEscape(entityName(PChar, target)), (circle.contains(target) || isAdventurerPet(PChar, target)) ? 1 : 0, data, data2);
    }

    // (and to the live stream now - the 3D viewer plays it as it happens)
    streamSend(std::format(R"({{"t":"e","c":{},"r":{}}})", PChar->id, record));

    auto& log = g_battle[PChar->id];
    log.push_back(std::move(record));
    while (log.size() > kMaxBattleRecords)
    {
        log.pop_front();
    }
}

auto IsBotWatched(uint32 charId) -> bool
{
    return g_watched.contains(charId);
}

void SetBotWatchNote(uint32 charId, const std::string& note)
{
    if (g_watched.contains(charId))
    {
        g_notes[charId] = note.size() > 4000 ? note.substr(0, 4000) : note;
    }
}

void SetBotWatchCamp(uint32 charId, uint16 zoneId, std::optional<position_t> spot)
{
    if (!g_watched.contains(charId))
    {
        return;
    }

    if (zoneId == 0)
    {
        g_camps.erase(charId);
        return;
    }

    auto& camp   = g_camps[charId];
    camp.zoneId  = zoneId;
    camp.hasSpot = spot.has_value();
    if (spot)
    {
        camp.x = spot->x;
        camp.y = spot->y;
        camp.z = spot->z;
    }
}

} // namespace botutils
