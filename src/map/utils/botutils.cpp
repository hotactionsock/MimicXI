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

#include <cctype>
#include <filesystem>
#include <fstream>
#include <sstream>
#include <queue>
#include <deque>
#include <map>
#include <set>
#include <unordered_set>
#include "botutils.h"
#include "botinventory.h"
#include "botlog.h"
#include "botauction.h"
#include "botmemory.h"

#include "common/database.h"
#include "common/earth_time.h"
#include "common/settings.h"
#include "common/timer.h"
#include "common/tracy.h"
#include "common/ipp.h"
#include "common/logging.h"
#include "common/macros.h"
#include "common/utils.h"
#include "common/xirand.h"
#include "utils/serverutils.h"

#include "ai/ai_container.h"
#include "ai/controllers/world_bot_controller.h"
#include "map_constants.h"
#include "map_engine.h"
#include "map_networking.h"
#include "map_session.h"
#include "map_session_container.h"
#include "packet_system.h"
#include "packets/basic.h"
#include "packets/c2s/0x00a_login.h"
#include "party.h"
#include "zone.h"
#include "zone_entities.h"
#include "navmesh/navmesh.h"
#include "entities/mob_entity.h"
#include "items/item_weapon.h"
#include "entities/npc_entity.h"

#include "utils/charutils.h"
#include "utils/zoneutils.h"

#include <algorithm>
#include <array>
#include <limits>
#include <unordered_map>
#include <unordered_set>
#include <cmath>
#include <ctime>
#include <format>

namespace botutils
{

namespace
{

constexpr uint8 kNationCount = 3; // San d'Oria, Bastok, Windurst - see kHomeCities

// Defined with the world-map helpers further down.
auto nearestHomeCity(uint8 nation, uint16 from) -> std::pair<uint16, uint8>;
void ensureCityHomePoint(CCharEntity* PChar);

// Drops everything kept about a bot character outside the char_* tables: its
// activity log, its memories, and the engine's per-bot caches.
void forgetBotCharacter(uint32 charId)
{
    DeleteBotLog(charId);
    DeleteBotMemory(charId);
    DeleteBotAuctionData(charId);
    ForgetBotActivity(charId);
    ForgetBotGear(charId);
}

} // namespace

auto CreateBotCharacter(xi::ZoneId zoneId, float x, float y, float z, uint8 rotation, CharRace race, CharFace face, const std::string& name,
                        xi::Job job, uint8 size) -> uint32
{
    // Names are unique, as for real characters. Checked before anything is
    // written so a clash (e.g. a random name in a mass create) leaves no orphans.
    {
        const auto rset = db::preparedStmt("SELECT charid FROM chars WHERE charname = ? LIMIT 1", name);
        if (rset && rset->rowsCount() > 0)
        {
            return 0;
        }
    }

    uint32 accId = 0;

    {
        const auto rset = db::preparedStmt("SELECT max(id) FROM accounts");
        FOR_DB_SINGLE_RESULT(rset)
        {
            accId = rset->get<uint32>("max(id)") + 1;
        }
        else
        {
            ShowError("botutils::CreateBotCharacter: unable to get max accounts id");
            return 0;
        }
    }

    // No real password is ever needed - this account is never authenticated
    // through the login server, only spawned in-process by SpawnBotCharacter.
    if (!db::preparedStmt("INSERT INTO accounts (id, login, password) VALUES (?, ?, ?)",
                          accId, std::format("BOT_{}", accId), std::string(60, '*')))
    {
        ShowError("botutils::CreateBotCharacter: unable to create account row");
        return 0;
    }

    uint32 charId = 0;

    {
        const auto rset = db::preparedStmt("SELECT max(charid) FROM chars");
        FOR_DB_SINGLE_RESULT(rset)
        {
            charId = rset->get<uint32>("max(charid)") + 1;
        }
        else
        {
            ShowError("botutils::CreateBotCharacter: unable to get max charid");
            return 0;
        }
    }

    // Mirrors loginHelpers::saveCharacter's row set (that helper lives in the
    // login binary and isn't linked into the map server, so it's reproduced here).
    // Nation = whichever nation's city is the fewest zone hops from where the
    // bot is created, so a bot made in Gustaberg calls Bastok home.
    uint8 nation     = 0;
    uint8 nationHops = std::numeric_limits<uint8>::max();
    for (uint8 n = 0; n < kNationCount; ++n)
    {
        const auto [city, hops] = nearestHomeCity(n, static_cast<uint16>(zoneId));
        if (city != 0 && hops < nationHops)
        {
            nation     = n;
            nationHops = hops;
        }
    }

    if (!db::preparedStmt("INSERT INTO chars(charid,accid,charname,pos_zone,pos_rot,pos_x,pos_y,pos_z,nation) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?)",
                          charId, accId, name, static_cast<uint16>(zoneId), rotation, x, y, z, nation))
    {
        ShowError("botutils::CreateBotCharacter: unable to create chars row");
        return 0;
    }

    if (!db::preparedStmt("INSERT INTO char_look(charid,face,race,size) VALUES(?, ?, ?, ?)",
                          charId, static_cast<uint8>(face), static_cast<uint8>(race), static_cast<uint16>(std::min<uint8>(size, 2))))
    {
        ShowError("botutils::CreateBotCharacter: unable to create char_look row");
        return 0;
    }

    if (!db::preparedStmt("INSERT INTO char_stats(charid,mjob) VALUES(?, ?)", charId, static_cast<uint8>(job)))
    {
        ShowError("botutils::CreateBotCharacter: unable to create char_stats row");
        return 0;
    }

    db::preparedStmt("INSERT INTO char_exp(charid) VALUES(?) ON DUPLICATE KEY UPDATE charid = charid", charId);
    db::preparedStmt("INSERT INTO char_flags(charid) VALUES(?) ON DUPLICATE KEY UPDATE disconnecting = disconnecting", charId);
    db::preparedStmt("INSERT INTO char_jobs(charid) VALUES(?) ON DUPLICATE KEY UPDATE charid = charid", charId);
    db::preparedStmt("INSERT INTO char_points(charid) VALUES(?) ON DUPLICATE KEY UPDATE charid = charid", charId);
    db::preparedStmt("INSERT INTO char_unlocks(charid) VALUES(?) ON DUPLICATE KEY UPDATE charid = charid", charId);
    db::preparedStmt("INSERT INTO char_profile(charid) VALUES(?) ON DUPLICATE KEY UPDATE charid = charid", charId);
    db::preparedStmt("INSERT INTO char_storage(charid) VALUES(?) ON DUPLICATE KEY UPDATE charid = charid", charId);
    // A leftover row from a previously-deleted character can still occupy this
    // charid here even though `chars` itself is free of it - clear it first,
    // same as loginHelpers::saveCharacter does.
    db::preparedStmt("DELETE FROM char_inventory WHERE charid = ?", charId);
    db::preparedStmt("INSERT INTO char_inventory(charid) VALUES(?)", charId);

    // A deleted character that had this charid may have left history behind
    // (e.g. deleted by hand, or before deletes cleaned up): start clean.
    forgetBotCharacter(charId);

    if (!db::preparedStmt("INSERT INTO world_bots(charid,active,anchor_x,anchor_y,anchor_z) VALUES(?, 0, ?, ?, ?)", charId, x, y, z))
    {
        ShowError("botutils::CreateBotCharacter: unable to create world_bots row");
        return 0;
    }

    {
        static const std::array<const char*, 3> nations = { "San d'Oria", "Bastok", "Windurst" };

        auto*      PZone    = zoneutils::GetZone(zoneId);
        const auto zoneName = PZone ? HumanName(PZone->getName()) : std::to_string(static_cast<uint16>(zoneId));
        LogBotEvent(charId, BotLogLevel::Milestone, "lifecycle", "created",
                    std::format("{} began their adventure in {} as a {} of {}", name, zoneName, JobFullName(static_cast<uint8>(job)),
                                nations.at(std::min<uint8>(nation, 2))),
                    std::format(R"({{"zone_id":{},"zone":"{}","job":{},"nation":{},"race":{}}})", static_cast<uint16>(zoneId), JsonEscape(zoneName),
                                static_cast<uint8>(job), nation, static_cast<uint8>(race)));
    }

    return charId;
}

auto GetBotAppearance(uint32 charId) -> std::optional<BotAppearance>
{
    const auto rset = db::preparedStmt(
        "SELECT c.charname, cl.race, cl.face FROM chars c JOIN char_look cl ON c.charid = cl.charid WHERE c.charid = ?", charId);
    FOR_DB_SINGLE_RESULT(rset)
    {
        BotAppearance appearance;
        appearance.name = rset->get<std::string>("charname");
        appearance.race = static_cast<CharRace>(rset->get<uint8>("race"));
        appearance.face = static_cast<CharFace>(rset->get<uint8>("face"));
        return appearance;
    }

    return std::nullopt;
}

auto EditBotCharacter(uint32 charId, CharRace race, CharFace face, const std::string& name) -> bool
{
    if (!IsBotCharacter(charId))
    {
        ShowError("botutils::EditBotCharacter: charid %u is not a registered world bot", charId);
        return false;
    }

    if (!db::preparedStmt("UPDATE char_look SET race = ?, face = ? WHERE charid = ?",
                          static_cast<uint8>(race), static_cast<uint8>(face), charId))
    {
        ShowError("botutils::EditBotCharacter: unable to update char_look for charid %u", charId);
        return false;
    }

    if (!db::preparedStmt("UPDATE chars SET charname = ? WHERE charid = ?", name, charId))
    {
        ShowError("botutils::EditBotCharacter: unable to update chars.charname for charid %u", charId);
        return false;
    }

    return true;
}

namespace
{

// The engine loads a character's look (char_look) separately from its gear and
// never reconciles the two - harmless for real players, whose race can't change,
// but a bot edited to another race keeps the old race's gear models on show
// while LoadEquip (correctly) refuses to put that gear on. Rebuild the visible
// equipment slots from what's actually equipped, before the bot is spawned to
// anyone. Empty slots covered by another item (e.g. a robe hiding the head) are
// left alone - that item owns their look.
void reconcileLook(CCharEntity* PChar)
{
    uint16 covered = 0;
    for (uint8 slot = SLOT_HEAD; slot <= SLOT_FEET; ++slot)
    {
        if (auto* PItem = PChar->getEquip(static_cast<SLOTTYPE>(slot)))
        {
            const auto lookMask = PItem->getRemoveSlotLookId();
            covered |= lookMask > 0 ? lookMask : PItem->getRemoveSlotId();
        }
    }

    const auto lookFor = [&](SLOTTYPE slot, uint16 current) -> uint16
    {
        if (auto* PItem = PChar->getEquip(slot))
        {
            return PItem->getModelId();
        }

        return (covered & (1 << slot)) ? current : 0;
    };

    look_t look = PChar->look;

    look.head   = lookFor(SLOT_HEAD, look.head);
    look.body   = lookFor(SLOT_BODY, look.body);
    look.hands  = lookFor(SLOT_HANDS, look.hands);
    look.legs   = lookFor(SLOT_LEGS, look.legs);
    look.feet   = lookFor(SLOT_FEET, look.feet);
    look.main   = lookFor(SLOT_MAIN, look.main);
    look.sub    = lookFor(SLOT_SUB, look.sub);
    look.ranged = lookFor(SLOT_RANGED, look.ranged);

    // Hand-to-hand: the weapon is drawn on both fists - the off hand shows its
    // model + 0x1000 with the sub slot empty, as charutils::EquipItem sets it.
    // Rebuilt from the (empty) sub slot it came out 0: the second fist bare
    // after every zone change.
    if (auto* PMain = dynamic_cast<CItemWeapon*>(PChar->getEquip(SLOT_MAIN));
        PMain != nullptr && PMain->getSkillType() == xi::SkillType::HandToHand)
    {
        look.sub = PMain->getModelId() + 0x1000;
    }

    if (look.head != PChar->look.head || look.body != PChar->look.body || look.hands != PChar->look.hands ||
        look.legs != PChar->look.legs || look.feet != PChar->look.feet || look.main != PChar->look.main ||
        look.sub != PChar->look.sub || look.ranged != PChar->look.ranged)
    {
        PChar->look = look;
        PChar->setPersist(CharPersist::Look);
    }
}

} // namespace

auto SpawnBotCharacter(uint32 charId) -> CCharEntity*
{
    if (g_PMapEngine == nullptr)
    {
        ShowError("botutils::SpawnBotCharacter: no live MapEngine");
        return nullptr;
    }

    // Only ever drive characters registered as bots - never a real player's
    // (offline) character.
    if (!IsBotCharacter(charId))
    {
        ShowError("botutils::SpawnBotCharacter: charid %u is not a registered world bot", charId);
        return nullptr;
    }

    auto& networking = g_PMapEngine->networking();

    if (networking.sessions().getSessionByCharId(charId) != nullptr)
    {
        ShowError("botutils::SpawnBotCharacter: charid %u already has a live session", charId);
        return nullptr;
    }

    uint32 accId = 0;

    {
        const auto rset = db::preparedStmt("SELECT accid FROM chars WHERE charid = ?", charId);
        FOR_DB_SINGLE_RESULT(rset)
        {
            accId = rset->get<uint32>("accid");
        }
        else
        {
            ShowError("botutils::SpawnBotCharacter: charid %u not found", charId);
            return nullptr;
        }
    }

    // A synthetic session, keyed by a fake IPP (ip = charId - never a real client
    // address) rather than a real client socket. Mirrors what the Lua test/
    // simulation harness already does in CLuaSimulation::spawnPlayer.
    const IPP fakeIpp(charId, 1);
    uint8     sessionKey[20]{};

    // Upsert rather than delete + insert: accounts_parties has a foreign key on
    // accounts_sessions with ON DELETE CASCADE, so deleting the row would throw
    // the bot out of its party every time it changes zone.
    if (!db::preparedStmt("INSERT INTO accounts_sessions(accid,charid,session_key,server_addr,server_port,client_addr,version_mismatch) "
                          "VALUES(?,?,?,?,?,?,?) ON DUPLICATE KEY UPDATE accid = VALUES(accid), session_key = VALUES(session_key), "
                          "server_addr = VALUES(server_addr), server_port = VALUES(server_port), client_addr = VALUES(client_addr), "
                          "version_mismatch = VALUES(version_mismatch)",
                          accId, charId, sessionKey, 0, 0, charId, 0))
    {
        ShowError("botutils::SpawnBotCharacter: unable to create accounts_sessions row for charid %u", charId);
        return nullptr;
    }

    auto* session = networking.sessions().createSession(fakeIpp);
    if (session == nullptr)
    {
        ShowError("botutils::SpawnBotCharacter: unable to create session for charid %u", charId);
        return nullptr;
    }

    session->isBotSession     = true;
    session->client_packet_id = 0;
    session->server_packet_id = 0;
    session->blowfish.status  = BLOWFISH_PENDING_ZONE;

    // Its HP / MP as saved (on its last zone-out or logout). LoadChar clamps
    // them to its unboosted maximums - see below.
    int32 savedHP = -1;
    int32 savedMP = -1;
    {
        const auto rset = db::preparedStmt("SELECT hp, mp FROM char_stats WHERE charid = ?", charId);
        FOR_DB_SINGLE_RESULT(rset)
        {
            savedHP = rset->get<int32>("hp");
            savedMP = rset->get<int32>("mp");
        }
    }

    auto PChar = charutils::LoadChar(charId);
    if (PChar == nullptr)
    {
        ShowError("botutils::SpawnBotCharacter: LoadChar failed for charid %u", charId);
        networking.sessions().destroySession(session);
        return nullptr;
    }

    reconcileLook(PChar.get());

    // Real login relies on the destination zone already being loaded (a real
    // client can only have gotten there by zoning through it); a bot has no such
    // guarantee, so load it explicitly first.
    zoneutils::EnsureZoneLoaded(g_PMapEngine->scheduler(), g_PMapEngine->config(), PChar->loc.destination);

    session->charID           = PChar->id;
    session->PChar            = std::move(PChar);
    session->PChar->PSession  = session;

    auto* PBotChar = session->PChar.get();

    // LoadChar worked the stats out before the session existed, so without the
    // world bot boosts (charutils::CalculateStats, BuildingCharSkillsTable) -
    // redo them now it's a bot.
    charutils::CalculateStats(PBotChar);
    charutils::BuildingCharSkillsTable(PBotChar);
    // ...and the weapon skills it knows, which LoadChar worked out from its
    // saved (uncapped) skill: a level-75 Puppetmaster with 45 saved Hand-to-Hand
    // came out of every zone line knowing only Combo and Shoulder Tackle.
    charutils::BuildingCharWeaponSkills(PBotChar);
    PBotChar->UpdateHealth();

    // ...and LoadChar had already clamped its saved HP / MP to the unboosted
    // maximums (about half), so every zone line left it at ~50% and resting.
    // Back to what it had, now that the boosted maximums allow it. (A dead
    // bot stays dead: LoadChar's 0 HP is kept.)
    if (savedHP > 0 && PBotChar->health.hp > 0)
    {
        PBotChar->health.hp = std::min<int32>(savedHP, PBotChar->GetMaxHP());
    }
    if (savedMP >= 0)
    {
        PBotChar->health.mp = std::min<int32>(savedMP, PBotChar->GetMaxMP());
    }

    // Synthesize the same 0x00A login packet a real client sends to begin its
    // zone-in sequence, and dispatch it through the real handler
    // (GP_CLI_COMMAND_LOGIN::process) rather than duplicating its logic here.
    CBasicPacket loginPacket;
    loginPacket.setType(static_cast<uint16>(GP_CLI_COMMAND_LOGIN::packetId));
    loginPacket.setSize(sizeof(GP_CLI_COMMAND_LOGIN));
    loginPacket.setSequence(0);
    loginPacket.as<GP_CLI_COMMAND_LOGIN>()->UniqueNo = charId;

    networking.packetSystem().dispatch(loginPacket.getType(), session, PBotChar, loginPacket);

    if (PBotChar->loc.zone == nullptr)
    {
        ShowError("botutils::SpawnBotCharacter: charid %u failed to enter its zone", charId);
        networking.sessions().destroySession(session);
        return nullptr;
    }

    // Replace the default CPlayerController (which only reacts to real client
    // packets - a bot never sends any) with one that owns a real CPathFind and
    // walks it toward wherever WalkBotTo() points it, at normal walking speed.
    PBotChar->PAI->SetController(std::make_unique<CWorldBotController>(PBotChar));

    // After the login handler ran (a first login's charCreate sets the home
    // point wherever the character stands - for a bot, out in the field).
    ensureCityHomePoint(PBotChar);

    db::preparedStmt("UPDATE world_bots SET active = 1, logged_out_until = 0 WHERE charid = ?", charId);
    db::preparedStmt("UPDATE world_bots SET anchor_x = ?, anchor_y = ?, anchor_z = ? "
                     "WHERE charid = ? AND anchor_x = 0 AND anchor_y = 0 AND anchor_z = 0",
                     PBotChar->loc.p.x, PBotChar->loc.p.y, PBotChar->loc.p.z, charId);
    LogBotEvent(charId, BotLogLevel::Detail, "lifecycle", "spawned", std::format("{} logged in", PBotChar->getName()));

    return PBotChar;
}

namespace
{

// Tears down a bot's live session (if any). A logout (shuttingDown 1) clears
// the accounts_sessions row (see MapSessionContainer::destroySession) - and,
// through the ON DELETE CASCADE foreign key, its party membership. A zone
// change (zoning = true, shuttingDown 2 - same as a player crossing a zone
// line) keeps both, so a bot stays in its party across zones. Tolerates a null
// loc.zone, which is the state a bot stuck mid zone-transition is left in.
// Does not touch world_bots.
void destroyBotSession(uint32 charId, bool zoning = false)
{
    if (g_PMapEngine == nullptr)
    {
        return;
    }

    auto& sessions = g_PMapEngine->networking().sessions();
    auto* session  = sessions.getSessionByCharId(charId);
    if (session == nullptr || !session->isBotSession)
    {
        return;
    }

    session->shuttingDown = zoning ? 2 : 1;
    sessions.destroySession(session);
    ForgetBotActivity(charId);
    ForgetBotGear(charId);
}

} // namespace

namespace
{

// Bots on their way out (ReserveBotLogOff): charid -> held until (timestamp).
// A hold lapses if the bot stops asking (its log-off was called off).
constexpr uint32 kLeavingHoldSec = 20 * 60;

auto botsLeaving() -> std::unordered_map<uint32, uint32>&
{
    static std::unordered_map<uint32, uint32> leaving;
    return leaving;
}

void pruneBotsLeaving(uint32 now)
{
    auto& leaving = botsLeaving();
    std::erase_if(leaving, [now](const auto& entry)
                  { return entry.second < now || g_PMapEngine == nullptr || g_PMapEngine->networking().sessions().getSessionByCharId(entry.first) == nullptr; });
}

// With a gap to fill and nobody rested, a bot away at least this long cuts its
// break short and comes back early - as players do when friends need them.
constexpr uint32 kMinRestSec = 60 * 60;

auto populationTarget() -> uint32
{
    // !worldbot population <n> overrides the setting until cleared (stress tests).
    if (const auto overrideTarget = serverutils::GetServerVar("WB_POP_TARGET"); overrideTarget > 0)
    {
        return overrideTarget;
    }

    // MimicXI (2026-11-27): the online count swings round the setting through
    // the day - most in the evening, least in the morning (server time) - by
    // map.WORLDBOTS_POPULATION_VARIANCE, never over map.WORLDBOTS_POPULATION_MAX.
    const uint32 base     = settings::get<uint32>("map.WORLDBOTS_POPULATION");
    const float  variance = settings::get<float>("map.WORLDBOTS_POPULATION_VARIANCE");
    const uint32 hardCap  = settings::get<uint32>("map.WORLDBOTS_POPULATION_MAX");
    if (base == 0 || variance <= 0.0f)
    {
        return hardCap > 0 ? std::min(base, hardCap) : base;
    }

    const std::time_t t = std::time(nullptr);
    std::tm           local{};
#ifdef _WIN32
    localtime_s(&local, &t);
#else
    localtime_r(&t, &local);
#endif
    const double hour   = local.tm_hour + local.tm_min / 60.0;
    const double wave   = std::sin((hour - 14.0) / 24.0 * 2.0 * 3.14159265358979); // (peaks 20:00, lowest 08:00)
    const auto   target = static_cast<uint32>(std::lround(base * (1.0 + variance * wave)));
    return hardCap > 0 ? std::min(target, hardCap) : target;
}

// How far below the target log-offs may take the online count while it waits
// for rested bots to come back: 5%, at least one.
auto populationFloor(uint32 target) -> uint32
{
    const uint32 dip = std::max<uint32>(1, target / 20);
    return target > dip ? target - dip : 0;
}

// Online / standby / resting counts for active bots, across every map process
// (accounts_sessions holds a row for each live bot session).
auto countBotPopulation(uint32 now) -> BotPopulation
{
    BotPopulation population{};
    const auto    rset = db::preparedStmt("SELECT CAST(COALESCE(SUM(s.charid IS NOT NULL), 0) AS UNSIGNED) AS online, "
                                          "CAST(COALESCE(SUM(s.charid IS NULL AND w.logged_out_until <= ? AND w.sleep_until <= ?), 0) AS UNSIGNED) AS standby, "
                                          "CAST(COALESCE(SUM(s.charid IS NULL AND (w.logged_out_until > ? OR w.sleep_until > ?)), 0) AS UNSIGNED) AS resting, "
                                          "CAST(COALESCE(SUM(s.charid IS NULL AND w.logged_out_until > ? AND w.logged_out_at + ? <= ? AND w.sleep_until <= ?), 0) AS UNSIGNED) AS early "
                                          "FROM world_bots w LEFT JOIN accounts_sessions s ON s.charid = w.charid WHERE w.active = 1",
                                          now, now, now, now, now, kMinRestSec, now, now);
    FOR_DB_SINGLE_RESULT(rset)
    {
        population.online  = rset->get<uint32>("online");
        population.standby = rset->get<uint32>("standby");
        population.resting = rset->get<uint32>("resting");
        population.early   = rset->get<uint32>("early");
    }

    return population;
}

} // namespace

// MimicXI (2026-11-27): a bot asleep - out of the world until `until`, not
// woken early to fill a gap (worldbots_lifecycle.lua: newbies come in, the
// non-HNM crowd takes turns sleeping 8-72 hours). WakeBot: up now - a friend
// or an event calling it back; it logs in at the next gap.
void SetBotSleep(uint32 charId, uint32 until)
{
    db::preparedStmt("UPDATE world_bots SET sleep_until = ? WHERE charid = ?", until, charId);
}

void WakeBot(uint32 charId)
{
    const uint32 now = earth_time::timestamp();
    db::preparedStmt("UPDATE world_bots SET sleep_until = 0, logged_out_until = LEAST(logged_out_until, ?) WHERE charid = ?", now, charId);
}

auto GetBotSleep(uint32 charId) -> uint32
{
    const auto rset = db::preparedStmt("SELECT sleep_until FROM world_bots WHERE charid = ? LIMIT 1", charId);
    FOR_DB_SINGLE_RESULT(rset)
    {
        return rset->get<uint32>("sleep_until");
    }
    return 0;
}

auto ReserveBotLogOff(uint32 charId) -> bool
{
    const uint32 target = populationTarget();
    if (target == 0)
    {
        return true;
    }

    const uint32 now     = earth_time::timestamp();
    auto&        leaving = botsLeaving();
    pruneBotsLeaving(now);

    if (auto it = leaving.find(charId); it != leaving.end())
    {
        it->second = now + kLeavingHoldSec;
        return true;
    }

    // Once this bot and everyone already leaving have gone: can bots waiting
    // offline (rested, or away long enough to come back early) refill the
    // target? If not, it may still go while the dip stays small - so a pool
    // barely bigger than the target still gets its breaks.
    const auto    population = countBotPopulation(now);
    const int64_t remaining  = static_cast<int64_t>(population.online) - static_cast<int64_t>(leaving.size()) - 1;
    if (remaining + population.standby + population.early < static_cast<int64_t>(target) &&
        remaining < static_cast<int64_t>(populationFloor(target)))
    {
        return false;
    }

    leaving[charId] = now + kLeavingHoldSec;
    return true;
}

auto GetBotPopulation() -> BotPopulation
{
    const uint32 now = earth_time::timestamp();
    pruneBotsLeaving(now);

    auto population    = countBotPopulation(now);
    population.target  = populationTarget();
    population.leaving = static_cast<uint32>(botsLeaving().size());
    population.floor   = population.target > 0 ? populationFloor(population.target) : 0;
    return population;
}

void DespawnBotCharacter(uint32 charId)
{
    destroyBotSession(charId);
    db::preparedStmt("UPDATE world_bots SET active = 0 WHERE charid = ?", charId);
}

void LogOffBot(uint32 charId, uint32 offlineSec, const std::string& where)
{
    if (g_PMapEngine == nullptr)
    {
        return;
    }

    auto* session = g_PMapEngine->networking().sessions().getSessionByCharId(charId);
    if (session == nullptr || !session->isBotSession || !session->PChar)
    {
        return;
    }

    auto* PChar = session->PChar.get();
    charutils::SaveCharPosition(PChar); // logs back in right here
    if (!PChar->isDead())
    {
        charutils::SaveCharStats(PChar); // ...with the HP/MP it left with
    }

    const uint32 until = earth_time::timestamp() + std::max<uint32>(offlineSec, 60);
    LogBotEvent(charId, BotLogLevel::Notable, "lifecycle", "logged_off", std::format("{} logged off {}", PChar->getName(), where),
                std::format(R"({{"where":"{}","zone_id":{},"offline_sec":{}}})", JsonEscape(where), static_cast<uint16>(PChar->getZone()), offlineSec));

    destroyBotSession(charId);
    botsLeaving().erase(charId);
    db::preparedStmt("UPDATE world_bots SET logged_out_until = ?, logged_out_at = ? WHERE charid = ?", until, earth_time::timestamp(), charId);
}

auto DeleteBotCharacter(uint32 charId) -> bool
{
    if (!IsBotCharacter(charId))
    {
        return false;
    }

    destroyBotSession(charId);

    uint32 accId = 0;
    {
        const auto rset = db::preparedStmt("SELECT accid FROM chars WHERE charid = ?", charId);
        FOR_DB_SINGLE_RESULT(rset)
        {
            accId = rset->get<uint32>("accid");
        }
    }

    // Deleting the account cascades to `chars` and on to every char_* table via
    // the account_delete/char_delete triggers - except char_flags, which the
    // char_delete trigger doesn't cover, so it's cleared by hand. The account
    // delete must not reference `chars` itself (MariaDB refuses a statement whose
    // trigger modifies a table the statement already uses), hence the separate
    // accid lookup. Only ever deletes a throwaway BOT_ account.
    if (accId != 0)
    {
        const auto rset = db::preparedStmt("DELETE FROM accounts WHERE id = ? AND login LIKE 'BOT\\_%'", accId);
        if (!rset)
        {
            ShowError("botutils::DeleteBotCharacter: unable to delete account %u for charid %u", accId, charId);
            return false;
        }
    }

    db::preparedStmt("DELETE FROM char_flags WHERE charid = ?", charId);
    db::preparedStmt("DELETE FROM world_bots WHERE charid = ?", charId);

    // Everything the bot was, gone with it - a later bot can be given the same
    // charid and must start with a clean slate (no old log, memories or plans).
    forgetBotCharacter(charId);

    return true;
}

auto IsBotCharacter(uint32 charId) -> bool
{
    const auto rset = db::preparedStmt("SELECT charid FROM world_bots WHERE charid = ?", charId);
    return rset && rset->rowsCount() > 0;
}

auto IsBotEntity(const CCharEntity* PChar) -> bool
{
    return PChar != nullptr && PChar->PSession != nullptr && PChar->PSession->isBotSession;
}

auto GetBotList() -> std::vector<BotRecord>
{
    std::vector<BotRecord> result;

    const auto rset = db::preparedStmt("SELECT w.charid, w.active, c.charname, c.pos_zone FROM world_bots w "
                                       "JOIN chars c ON c.charid = w.charid ORDER BY w.charid");
    FOR_DB_MULTIPLE_RESULTS(rset)
    {
        BotRecord record{};
        record.charId  = rset->get<uint32>("charid");
        record.active  = rset->get<uint8>("active") != 0;
        record.name    = rset->get<std::string>("charname");
        record.zoneId  = rset->get<uint16>("pos_zone");
        record.spawned = g_PMapEngine != nullptr && g_PMapEngine->networking().sessions().getSessionByCharId(record.charId) != nullptr;
        result.push_back(std::move(record));
    }

    return result;
}

auto GetBotAnchor(uint32 charId) -> std::optional<position_t>
{
    const auto rset = db::preparedStmt("SELECT anchor_x, anchor_y, anchor_z FROM world_bots WHERE charid = ?", charId);
    FOR_DB_SINGLE_RESULT(rset)
    {
        position_t anchor{};
        anchor.x = rset->get<float>("anchor_x");
        anchor.y = rset->get<float>("anchor_y");
        anchor.z = rset->get<float>("anchor_z");
        return anchor;
    }

    return std::nullopt;
}

void QueueBotLogin(uint32 charId)
{
    db::preparedStmt("UPDATE world_bots SET active = 1, logged_out_until = 0 WHERE charid = ?", charId);
}

void SetBotAnchor(uint32 charId, float x, float y, float z)
{
    db::preparedStmt("UPDATE world_bots SET anchor_x = ?, anchor_y = ?, anchor_z = ? WHERE charid = ?", x, y, z, charId);
}

void SpawnPersistentBots()
{
    // In lazy-loading/multi-process setups only spawn bots whose zone this
    // process manages; an empty list means this process manages every zone.
    std::vector<uint16> managedZones;
    for (const auto& [zoneId, name] : zoneutils::GetManagedZones())
    {
        managedZones.push_back(static_cast<uint16>(zoneId));
    }

    std::vector<uint32> toSpawn;

    // Bots that are logged off (a play session ended) stay offline until their
    // time is up - UpdateBotLogins brings them back. With an online population
    // set, only that many come back now (those that were online before the
    // restart first); the rest wait on standby.
    const uint32 now    = earth_time::timestamp();
    const uint32 target = populationTarget();
    uint32       room   = std::numeric_limits<uint32>::max();
    if (target > 0)
    {
        const auto online = countBotPopulation(now).online;
        room              = online < target ? target - online : 0;
    }

    const auto rset = db::preparedStmt("SELECT w.charid, c.pos_zone FROM world_bots w JOIN chars c ON c.charid = w.charid "
                                       "LEFT JOIN accounts_sessions s ON s.charid = w.charid "
                                       "WHERE w.active = 1 AND s.charid IS NULL AND w.logged_out_until <= ? "
                                       "ORDER BY w.logged_out_until ASC, RAND()",
                                       now);
    FOR_DB_MULTIPLE_RESULTS(rset)
    {
        if (toSpawn.size() >= room)
        {
            break;
        }

        const auto zoneId = rset->get<uint16>("pos_zone");
        if (managedZones.empty() || std::find(managedZones.begin(), managedZones.end(), zoneId) != managedZones.end())
        {
            toSpawn.push_back(rset->get<uint32>("charid"));
        }
    }

    // Not spawned here: logging them all in at once makes for a long, heavy
    // start. UpdateBotLogins brings them in a few at a time from the first
    // tick (map.WORLDBOTS_LOGINS_PER_TICK every kBotLoginInterval), those that
    // were online before the restart first.
    if (!toSpawn.empty())
    {
        const auto perRun  = std::max<uint32>(1, settings::get<uint32>("map.WORLDBOTS_LOGINS_PER_TICK"));
        const auto seconds = static_cast<uint32>(toSpawn.size() / perRun * std::chrono::duration_cast<std::chrono::seconds>(kBotLoginInterval).count());
        ShowInfo("botutils: %u world bot(s) will log in over about %u min", static_cast<uint32>(toSpawn.size()), (seconds + 59) / 60);
    }
}

void UpdateBotLogins()
{
    if (g_PMapEngine == nullptr)
    {
        return;
    }

    std::vector<uint16> managedZones;
    for (const auto& [zoneId, name] : zoneutils::GetManagedZones())
    {
        managedZones.push_back(static_cast<uint16>(zoneId));
    }

    std::vector<uint32> due;
    const uint32        now    = earth_time::timestamp();
    const uint32        target = populationTarget();

    // No target: everyone whose time away is up. With one: just enough to
    // bring the online count back up - rested bots first, longest away first,
    // then bots away at least kMinRestSec coming back early.
    const uint32 perRun = std::max<uint32>(1, settings::get<uint32>("map.WORLDBOTS_LOGINS_PER_TICK"));
    uint32       wanted = perRun;
    if (target > 0)
    {
        pruneBotsLeaving(now);
        const auto online = countBotPopulation(now).online;
        wanted            = online < target ? std::min<uint32>(perRun, target - online) : 0;
        if (wanted == 0)
        {
            return;
        }
    }

    const auto rset = target > 0
                          ? db::preparedStmt("SELECT w.charid, c.pos_zone FROM world_bots w JOIN chars c ON c.charid = w.charid "
                                             "LEFT JOIN accounts_sessions s ON s.charid = w.charid "
                                             "WHERE w.active = 1 AND s.charid IS NULL AND w.sleep_until <= ? AND (w.logged_out_until <= ? OR w.logged_out_at + ? <= ?) "
                                             "ORDER BY w.logged_out_until > ? ASC, IF(w.logged_out_until > ?, w.logged_out_at, w.logged_out_until) ASC, RAND() "
                                             "LIMIT 200",
                                             now, now, kMinRestSec, now, now, now)
                          : db::preparedStmt("SELECT w.charid, c.pos_zone FROM world_bots w JOIN chars c ON c.charid = w.charid "
                                             "LEFT JOIN accounts_sessions s ON s.charid = w.charid "
                                             "WHERE w.active = 1 AND s.charid IS NULL AND w.logged_out_until <= ? AND w.sleep_until <= ? "
                                             "ORDER BY w.logged_out_until ASC LIMIT 20",
                                             now, now);
    FOR_DB_MULTIPLE_RESULTS(rset)
    {
        if (due.size() >= wanted)
        {
            break;
        }

        const auto zoneId = rset->get<uint16>("pos_zone");
        if (managedZones.empty() || std::find(managedZones.begin(), managedZones.end(), zoneId) != managedZones.end())
        {
            due.push_back(rset->get<uint32>("charid"));
        }
    }

    const auto started = timer::now();
    for (const auto charId : due)
    {
        if (timer::now() - started > std::chrono::milliseconds(1500))
        {
            break; // the rest next run
        }

        if (g_PMapEngine->networking().sessions().getSessionByCharId(charId) != nullptr)
        {
            db::preparedStmt("UPDATE world_bots SET logged_out_until = 0 WHERE charid = ?", charId);
            continue;
        }

        if (auto* PChar = SpawnBotCharacter(charId))
        {
            LogBotEvent(charId, BotLogLevel::Notable, "lifecycle", "logged_on", std::format("{} logged on", PChar->getName()),
                        std::format(R"({{"zone_id":{}}})", static_cast<uint16>(PChar->getZone())));
        }
        else
        {
            // Couldn't come back (zone missing?) - try again in a while rather than every tick.
            db::preparedStmt("UPDATE world_bots SET logged_out_until = ? WHERE charid = ?", earth_time::timestamp() + 600, charId);
        }
    }
}

// Defined with the zone graph below: a target behind a door - heads for the
// door, or opens it and steps through. True = it dealt with this order.
auto walkViaDoor(CCharEntity* PChar, CWorldBotController* controller, const position_t& dest) -> bool;

// Also below: a door or passage chain leads from where it stands to dest's
// piece of the zone (another island).
auto doorWayTo(CCharEntity* PChar, const position_t& dest) -> bool;

void WalkBotTo(uint32 charId, float x, float y, float z)
{
    if (g_PMapEngine == nullptr)
    {
        return;
    }

    auto* session = g_PMapEngine->networking().sessions().getSessionByCharId(charId);
    if (session == nullptr || !session->isBotSession || !session->PChar)
    {
        return;
    }

    auto* controller = dynamic_cast<CWorldBotController*>(session->PChar->PAI->GetController());
    if (controller == nullptr)
    {
        return;
    }

    position_t dest{};
    dest.x = x;
    dest.y = y;
    dest.z = z;

    if (walkViaDoor(session->PChar.get(), controller, dest))
    {
        return;
    }

    controller->SetWanderTarget(dest);
}

auto IsBotStranded(uint32 charId) -> bool
{
    if (g_PMapEngine == nullptr)
    {
        return false;
    }

    auto* session = g_PMapEngine->networking().sessions().getSessionByCharId(charId);
    if (session == nullptr || !session->isBotSession || !session->PChar || session->PChar->loc.zone == nullptr)
    {
        return false;
    }

    auto* PChar = session->PChar.get();
    auto* PZone = PChar->loc.zone;
    if (PZone->navMesh() == nullptr)
    {
        return false;
    }

    constexpr float kLineReachYalms = 15.0f;

    const auto lines = GetBotZoneLines(static_cast<xi::ZoneId>(PChar->getZone()));
    if (lines.empty())
    {
        return false;
    }

    bool judged = false;
    for (const auto& line : lines)
    {
        if (distance(PChar->loc.p, line.approach, true) <= kLineReachYalms)
        {
            return false; // standing by one
        }

        // Only lines the navmesh actually reaches say anything: one whose
        // walk-to point is off the mesh can't be routed to from anywhere.
        const auto onMesh = PZone->navMesh()->findClosestValidPoint(line.approach);
        if (!onMesh || distance(*onMesh, line.approach, true) > 2.0f)
        {
            continue;
        }

        judged = true;

        if (const auto route = PZone->navMesh()->findRoute(PChar->loc.p, line.approach);
            route && !route->empty() && distance(route->back(), line.approach, true) <= kLineReachYalms)
        {
            return false;
        }

        // Behind a door or a cutscene passage (Charybdis's chamber): not stuck.
        if (doorWayTo(PChar, line.approach))
        {
            return false;
        }
    }

    return judged;
}

void SetBotTravelLine(uint32 charId, uint32 zoneLineId)
{
    if (g_PMapEngine == nullptr)
    {
        return;
    }

    auto* session = g_PMapEngine->networking().sessions().getSessionByCharId(charId);
    if (session == nullptr || !session->isBotSession || !session->PChar)
    {
        return;
    }

    if (auto* controller = dynamic_cast<CWorldBotController*>(session->PChar->PAI->GetController()))
    {
        controller->SetIntendedZoneLine(zoneLineId);
    }
}

void SaveBotPosition(uint32 charId)
{
    if (g_PMapEngine == nullptr)
    {
        return;
    }

    auto* session = g_PMapEngine->networking().sessions().getSessionByCharId(charId);
    if (session == nullptr || !session->isBotSession || !session->PChar)
    {
        return;
    }

    charutils::SaveCharPosition(session->PChar.get());
}

auto TeleportBotCharacter(uint32 charId, xi::ZoneId zoneId, float x, float y, float z, uint8 rotation) -> CCharEntity*
{
    if (g_PMapEngine == nullptr)
    {
        return nullptr;
    }

    if (!IsBotCharacter(charId))
    {
        ShowError("botutils::TeleportBotCharacter: charid %u is not a registered world bot", charId);
        return nullptr;
    }

    // The new session loads HP/MP from the database: save them now, as zoning
    // does for a player. Otherwise it arrives with whatever was last saved -
    // often hours old and half empty - and stops to rest after every zone line.
    // (A dead bot is left alone: HomepointBot revives and saves it first.)
    if (auto* session = g_PMapEngine->networking().sessions().getSessionByCharId(charId);
        session != nullptr && session->isBotSession && session->PChar && !session->PChar->isDead())
    {
        charutils::SaveCharStats(session->PChar.get());
    }

    destroyBotSession(charId, true); // a zone change, not a logout - keeps its party

    if (!db::preparedStmt("UPDATE chars SET pos_zone = ?, pos_rot = ?, pos_x = ?, pos_y = ?, pos_z = ? WHERE charid = ?",
                          static_cast<uint16>(zoneId), rotation, x, y, z, charId))
    {
        ShowError("botutils::TeleportBotCharacter: unable to update position for charid %u", charId);
        return nullptr;
    }

    SetBotAnchor(charId, x, y, z);

    return SpawnBotCharacter(charId);
}

namespace
{

constexpr float kZoneLineReachYalms     = 20.0f;
constexpr float kZoneLineMinRadius      = 2.5f;
constexpr float kZoneLineMaxRadius      = 10.0f;
constexpr float kZoneLineDefaultRadius  = 4.0f;
constexpr float kZoneLineVerticalYalms  = 6.0f;
constexpr float kReverseLineMatchYalms  = 40.0f;

// map.WORLDBOTS_CLOSED_ZONES: zones bots may not walk into (quest or gate
// access they can't manage yet). Read once.
auto closedZones() -> const std::unordered_set<uint16>&
{
    static const std::unordered_set<uint16> zones = []
    {
        std::unordered_set<uint16> out;
        const auto text = settings::get<std::string>("map.WORLDBOTS_CLOSED_ZONES");
        std::size_t at = 0;
        while (at < text.size())
        {
            const auto end = std::min(text.find(',', at), text.size());
            const auto id  = std::strtol(text.substr(at, end - at).c_str(), nullptr, 10);
            if (id > 0)
            {
                out.insert(static_cast<uint16>(id));
            }
            at = end + 1;
        }
        return out;
    }();
    return zones;
}

auto isBotUsableZoneLine(const zoneLine_t& line) -> bool
{
    if (closedZones().contains(static_cast<uint16>(line.destinationZoneId)))
    {
        return false; // quest/gate access only - see map.WORLDBOTS_CLOSED_ZONES
    }

    // Mog House entrances (zmr* classic cities, zms* WoTG [S] + Adoulin) - see
    // GP_CLI_COMMAND_MAPRECT. Their "destination" is the player's own Mog House.
    const auto* tag = reinterpret_cast<const char*>(&line.zoneLineId);
    if (tag[0] == 'z' && tag[1] == 'm' && (tag[2] == 'r' || tag[2] == 's'))
    {
        return false;
    }

    // East Ronfaure -> King Ranperre's Tomb south-east cliff ledge (z2t8):
    // one-way drop exit from KRT (z5a2), inaccessible from East Ronfaure.
    if (tag[0] == 'z' && tag[1] == '2' && tag[2] == 't' && tag[3] == '8')
    {
        return false;
    }

    if (line.destinationZoneId == line.originZoneId)
    {
        return false;
    }

    // Only zones this process hosts (GetZone is null otherwise), and never into
    // instanced content.
    auto* PDestination = zoneutils::GetZone(line.destinationZoneId);
    if (PDestination == nullptr)
    {
        return false;
    }

    return (PDestination->GetTypeMask() & xi::ZoneType::Instanced) == xi::ZoneType::Unknown;
}

// See FindBotZoneLineAt: half the width of the return line's arrival box.
auto zoneLineRadius(const zoneLine_t& line) -> float
{
    auto* PDestination = zoneutils::GetZone(line.destinationZoneId);
    if (PDestination == nullptr)
    {
        return kZoneLineDefaultRadius;
    }

    const zoneLine_t* reverse     = nullptr;
    float             reverseDist = kReverseLineMatchYalms;

    for (const auto* candidate : PDestination->GetZoneLines())
    {
        if (candidate != nullptr && candidate->destinationZoneId == line.originZoneId)
        {
            const float d = distance(candidate->destinationPos, line.originPos, true);
            if (d < reverseDist)
            {
                reverse     = candidate;
                reverseDist = d;
            }
        }
    }

    if (reverse == nullptr)
    {
        return kZoneLineDefaultRadius;
    }

    return std::clamp(std::max(reverse->destinationScaleX, reverse->destinationScaleZ) * 0.5f, kZoneLineMinRadius, kZoneLineMaxRadius);
}

} // namespace

auto FindBotZoneLineAt(CZone* PZone, const position_t& pos) -> uint32
{
    if (PZone == nullptr)
    {
        return 0;
    }

    for (const auto* line : PZone->GetZoneLines())
    {
        if (line == nullptr || std::abs(pos.y - line->originPos.y) > kZoneLineVerticalYalms)
        {
            continue;
        }

        if (distance(pos, line->originPos, true) <= zoneLineRadius(*line) && isBotUsableZoneLine(*line))
        {
            return line->zoneLineId;
        }
    }

    return 0;
}

void TickBotSenses(CZone* PZone)
{
    if (PZone == nullptr)
    {
        return;
    }

    const auto now = timer::now();

    // Collect first: SpawnMOBs can engage mobs, which shouldn't happen mid-iteration.
    std::vector<CCharEntity*> due;

    // clang-format off
    PZone->GetZoneEntities()->ForEachChar([&](CCharEntity* PChar)
    {
        if (!IsBotEntity(PChar) || PChar->isDead() || PChar->PAI == nullptr)
        {
            return;
        }

        if (auto* controller = dynamic_cast<CWorldBotController*>(PChar->PAI->GetController()); controller && controller->SenseDue(now))
        {
            due.push_back(PChar);
        }
    });
    // clang-format on

    for (auto* PChar : due)
    {
        PZone->SpawnMOBs(PChar);
    }
}

void ProcessPendingZoneLines(CZone* PZone)
{
    if (PZone == nullptr)
    {
        return;
    }

    // Collect first: crossing removes the bot from this zone's char list.
    std::vector<std::pair<uint32, uint32>> crossings;

    // clang-format off
    PZone->GetZoneEntities()->ForEachChar([&](CCharEntity* PChar)
    {
        if (!IsBotEntity(PChar) || PChar->PAI == nullptr)
        {
            return;
        }

        if (auto* controller = dynamic_cast<CWorldBotController*>(PChar->PAI->GetController()))
        {
            if (const auto lineId = controller->TakePendingZoneLine(); lineId != 0)
            {
                crossings.emplace_back(PChar->id, lineId);
            }
        }
    });
    // clang-format on

    for (const auto& [charId, lineId] : crossings)
    {
        ZoneBotThroughLine(charId, lineId);
    }
}

namespace
{

// zone line id -> where a bot walks to take it (static data: worked out once).
std::unordered_map<uint32, position_t> g_lineApproach;

constexpr float kMaxApproachShift = 10.0f; // a walkable point further than this from the trigger isn't "by" it (arrival reach 10 + this stays inside the 20y crossing check)

auto lineApproach(CZone* PZone, const zoneLine_t& line) -> position_t
{
    if (const auto it = g_lineApproach.find(line.zoneLineId); it != g_lineApproach.end())
    {
        return it->second;
    }

    position_t approach = line.originPos;
    if (auto* navMesh = PZone->navMesh())
    {
        if (const auto floor = navMesh->findClosestValidPoint(line.originPos);
            floor && distance(*floor, line.originPos, true) <= kMaxApproachShift && std::abs(floor->y - line.originPos.y) <= kMaxApproachShift)
        {
            approach = *floor;
        }
    }

    g_lineApproach[line.zoneLineId] = approach;
    return approach;
}

} // namespace

namespace
{

// Transports a bot takes as if they were zone lines (so routes, NM targets and
// levelling zones see what's past them): walk to `origin` and it's moved to
// `arrival` in `to` - no flight, no pass. The Kazham airship: Port Jeuno's
// Kazham dock <-> Kazham's dock, the way to Kazham, Norg, the Elshimo jungles
// and Sea Serpent Grotto (Charybdis) - bots can't ride airships.
struct BotTransport
{
    uint32     id; // never a real zone line id ('bt' + n)
    uint16     from;
    position_t origin;
    uint16     to;
    position_t arrival;
};

const std::vector<BotTransport>& botTransports()
{
    static const std::vector<BotTransport> transports = {
        // Kazham airship: Port Jeuno <-> Kazham
        { 0x74620001, 246, position_t(-24.0f, 12.0f, 112.0f, 0, 0), 250, position_t(-4.0f, -3.0f, 14.0f, 0, 66) },     // Port Jeuno -> Kazham
        { 0x74620002, 250, position_t(-4.0f, -3.0f, 18.0f, 0, 0), 246, position_t(-24.0f, 12.0f, 116.0f, 0, 128) },    // Kazham -> Port Jeuno

        // Swirling Vortices: Mainland <-> Tavnazia Archipelago (CoP)
        { 0x74620010, 103, position_t(420.057f, 0.0f, -199.905f, 0, 0), 24, position_t(458.847f, 7.999f, 5.519f, 0, 72) },      // Valkurm Dunes -> Lufaise Meadows
        { 0x74620011, 24, position_t(458.829f, 7.999f, 5.418f, 0, 0), 103, position_t(420.062f, 0.0f, -199.904f, 0, 87) },      // Lufaise Meadows -> Valkurm Dunes
        { 0x74620012, 126, position_t(-436.0f, -13.499f, 340.117f, 0, 0), 25, position_t(-118.0f, -32.0f, 219.0f, 0, 3) },      // Qufim Island -> Misareaux Coast
        { 0x74620013, 25, position_t(-118.968f, -32.075f, 219.996f, 0, 0), 126, position_t(-436.0f, -13.499f, 340.117f, 0, 107) }, // Misareaux Coast -> Qufim Island

        // Spatial Displacements: Misareaux Coast <-> Riverne Site #A01 / #B01 <-> Monarch Linn (CoP)
        { 0x74620020, 25, position_t(-544.310f, -33.300f, 358.0f, 0, 0), 30, position_t(732.55f, -32.5f, -506.544f, 0, 90) },      // Misareaux -> Riverne #A01
        { 0x74620021, 25, position_t(-544.310f, -33.300f, 358.0f, 0, 0), 29, position_t(729.749f, -20.319f, 407.153f, 0, 90) },    // Misareaux -> Riverne #B01
        { 0x74620022, 30, position_t(736.210f, -35.180f, -501.400f, 0, 0), 25, position_t(-538.526f, -29.5f, 359.219f, 0, 255) },  // Riverne #A01 -> Misareaux
        { 0x74620023, 29, position_t(732.750f, -22.180f, 411.960f, 0, 0), 25, position_t(-538.526f, -29.5f, 359.219f, 0, 255) },   // Riverne #B01 -> Misareaux
        { 0x74620024, 30, position_t(-503.950f, -11.180f, -381.930f, 0, 0), 31, position_t(12.527f, 0.345f, -539.602f, 0, 127) },  // Riverne #A01 -> Monarch Linn
        { 0x74620025, 29, position_t(-536.860f, -23.180f, 500.0f, 0, 0), 31, position_t(12.527f, 0.345f, -539.602f, 0, 127) },     // Riverne #B01 -> Monarch Linn
        { 0x74620026, 31, position_t(18.934f, -2.0f, -539.898f, 0, 0), 30, position_t(-508.582f, -8.471f, -387.670f, 0, 92) },     // Monarch Linn -> Riverne #A01
        { 0x74620027, 31, position_t(18.934f, -2.0f, -539.898f, 0, 0), 29, position_t(-533.690f, -20.5f, 503.656f, 0, 224) },      // Monarch Linn -> Riverne #B01
        { 0x74620028, 31, position_t(-19.684f, -2.0f, 618.993f, 0, 0), 25, position_t(-538.526f, -29.5f, 359.219f, 0, 255) },      // Monarch Linn SD_Exit -> Misareaux

        // Shattered Telepoints & Hall of Transference <-> Promyvion (CoP)
        { 0x74620030, 102, position_t(340.0f, 19.104f, -60.0f, 0, 0), 14, position_t(-266.76f, -0.635f, 280.058f, 0, 0) },         // La Theine -> HoT (Holla)
        { 0x74620031, 14, position_t(-278.5f, -2.5f, 280.5f, 0, 0), 102, position_t(340.082f, 19.103f, -59.979f, 0, 127) },        // HoT (Holla) -> La Theine
        { 0x74620032, 108, position_t(140.0f, 19.104f, 220.0f, 0, 0), 14, position_t(-267.194f, -40.634f, -280.019f, 0, 0) },      // Konschtat -> HoT (Dem)
        { 0x74620033, 14, position_t(-279.5f, -42.5f, -279.5f, 0, 0), 108, position_t(139.974f, 19.103f, 219.989f, 0, 128) },      // HoT (Dem) -> Konschtat
        { 0x74620034, 117, position_t(180.0f, 35.150f, 260.0f, 0, 0), 14, position_t(280.066f, -80.635f, -67.096f, 0, 191) },      // Tahrongi -> HoT (Mea)
        { 0x74620035, 14, position_t(279.5f, -82.0f, -78.5f, 0, 0), 117, position_t(179.92f, 35.15f, 260.137f, 0, 64) },           // HoT (Mea) -> Tahrongi

        { 0x74620036, 14, position_t(-216.449f, -8.635f, 280.0f, 0, 0), 16, position_t(92.033f, 0.0f, 80.380f, 0, 255) },          // HoT -> Promyvion-Holla
        { 0x74620037, 16, position_t(80.0f, 0.0f, 80.0f, 0, 0), 14, position_t(-225.682f, -6.459f, 280.002f, 0, 128) },            // Promyvion-Holla -> HoT
        { 0x74620038, 14, position_t(-216.449f, -48.635f, -280.0f, 0, 0), 18, position_t(185.891f, 0.0f, -52.331f, 0, 128) },      // HoT -> Promyvion-Dem
        { 0x74620039, 18, position_t(160.0f, 0.0f, -80.0f, 0, 0), 14, position_t(-226.193f, -46.459f, -280.046f, 0, 127) },        // Promyvion-Dem -> HoT
        { 0x7462003A, 14, position_t(280.0f, -88.659f, -16.450f, 0, 0), 20, position_t(-93.268f, 0.0f, 170.749f, 0, 162) },        // HoT -> Promyvion-Mea
        { 0x7462003B, 20, position_t(-120.0f, 0.0f, 200.0f, 0, 0), 14, position_t(279.988f, -86.459f, -25.994f, 0, 63) },          // Promyvion-Mea -> HoT
        { 0x7462003C, 9, position_t(-380.0f, 46.074f, 330.5f, 0, 0), 22, position_t(-14.744f, 0.036f, -119.736f, 0, 1) },          // Pso'Xja -> Promyvion-Vahzl
        { 0x7462003D, 22, position_t(0.0f, 0.0f, -120.0f, 0, 0), 9, position_t(-379.947f, 48.045f, 334.059f, 0, 192) },            // Promyvion-Vahzl -> Pso'Xja

        // Spire Radiant Aureole exits
        { 0x74620040, 17, position_t(0.044f, -119.249f, 360.028f, 0, 0), 102, position_t(340.082f, 19.103f, -59.979f, 0, 127) },   // Spire of Holla -> La Theine
        { 0x74620041, 19, position_t(-0.074f, -119.249f, -359.984f, 0, 0), 108, position_t(139.974f, 19.103f, 219.989f, 0, 128) }, // Spire of Dem -> Konschtat
        { 0x74620042, 21, position_t(0.062f, -119.249f, -359.975f, 0, 0), 117, position_t(179.92f, 35.15f, 260.137f, 0, 64) },     // Spire of Mea -> Tahrongi
        { 0x74620043, 23, position_t(-0.074f, -119.249f, -359.957f, 0, 0), 9, position_t(-379.947f, 48.045f, 334.059f, 0, 192) },  // Spire of Vahzl -> Pso'Xja

        // Pso'Xja bottom-of-tower escape pads -> Beaucedine Glacier
        { 0x74620050, 9, position_t(-20.0f, 29.5f, -22.0f, 0, 0), 111, position_t(-20.0f, -60.250f, -60.0f, 0, 63) },              // Pso'Xja H-8 -> Beaucedine
        { 0x74620051, 9, position_t(340.0f, 29.5f, -18.0f, 0, 0), 111, position_t(260.0f, -0.25f, -20.0f, 0, 254) },               // Pso'Xja J-8 -> Beaucedine
        { 0x74620052, 9, position_t(98.0f, 45.0f, -300.0f, 0, 0), 111, position_t(60.0f, -0.250f, -340.0f, 0, 190) },              // Pso'Xja H-10 -> Beaucedine
        { 0x74620053, 9, position_t(-382.0f, 29.0f, 260.0f, 0, 0), 111, position_t(-340.0f, -100.250f, 140.0f, 0, 63) },           // Pso'Xja F-7 -> Beaucedine
        { 0x74620054, 9, position_t(-300.0f, 45.0f, -178.0f, 0, 0), 111, position_t(-180.0f, -40.25f, -220.0f, 0, 0) },            // Pso'Xja G-9 -> Beaucedine
        { 0x74620055, 9, position_t(301.8f, 45.0f, 260.0f, 0, 0), 111, position_t(100.0f, -20.25f, 140.0f, 0, 64) },               // Pso'Xja I-7 -> Beaucedine

        // Aht Urhgan (ToAU) ferries: Mhaura <-> Aht Urhgan Whitegate <-> Nashmau (in lieu of waiting on boats)
        { 0x74620060, 249, position_t(14.960f, -3.430f, 18.423f, 0, 0), 50, position_t(-11.0f, 2.0f, -142.0f, 0, 192) },           // Mhaura -> Whitegate
        { 0x74620061, 50, position_t(-11.0f, 2.0f, -142.0f, 0, 0), 249, position_t(14.960f, -3.430f, 18.423f, 0, 192) },           // Whitegate -> Mhaura
        { 0x74620062, 50, position_t(11.0f, 2.0f, 142.0f, 0, 0), 53, position_t(11.0f, 2.0f, -102.0f, 0, 128) },                   // Whitegate -> Nashmau
        { 0x74620063, 53, position_t(11.0f, 2.0f, -102.0f, 0, 0), 50, position_t(11.0f, 2.0f, 142.0f, 0, 64) },                    // Nashmau -> Whitegate

        // Aht Urhgan (ToAU) city warp NPCs -> Whitegate (+ Shihu-Danhu return from Al Zahbi -> Ru'Lude Gardens)
        { 0x74620064, 230, position_t(116.0f, 0.1f, 84.0f, 0, 0), 50, position_t(27.424f, -6.0f, -123.792f, 0, 192) },             // Southern San d'Oria (Amutiyaal) -> Whitegate
        { 0x74620065, 236, position_t(116.080f, 7.372f, -31.820f, 0, 0), 50, position_t(27.424f, -6.0f, -123.792f, 0, 192) },      // Port Bastok (Alib-Mufalib) -> Whitegate
        { 0x74620066, 241, position_t(-25.655f, 1.749f, -60.651f, 0, 0), 50, position_t(27.424f, -6.0f, -123.792f, 0, 192) },      // Windurst Woods (Ibwam) -> Whitegate
        { 0x74620067, 244, position_t(-82.0f, 0.1f, 160.0f, 0, 0), 50, position_t(27.424f, -6.0f, -123.792f, 0, 192) },            // Upper Jeuno (Ajithaam) -> Whitegate
        { 0x74620068, 48, position_t(62.768f, -1.98f, -51.299f, 0, 0), 243, position_t(-1.015f, 8.999f, -52.962f, 0, 192) },       // Al Zahbi (Shihu-Danhu) -> Ru'Lude Gardens
    };
    return transports;
}

auto findTransport(uint16 from, uint32 id) -> const BotTransport*
{
    for (const auto& t : botTransports())
    {
        if (t.id == id && t.from == from)
        {
            return &t;
        }
    }
    return nullptr;
}

// Where a bot stands to take a transport: the nearest walkable point by its origin.
auto transportApproach(CZone* PZone, const BotTransport& t) -> position_t
{
    if (const auto it = g_lineApproach.find(t.id); it != g_lineApproach.end())
    {
        return it->second;
    }
    position_t approach = t.origin;
    if (auto* navMesh = PZone->navMesh())
    {
        if (const auto floor = navMesh->findClosestValidPoint(t.origin); floor && distance(*floor, t.origin, true) <= kMaxApproachShift)
        {
            approach = *floor;
        }
    }
    g_lineApproach[t.id] = approach;
    return approach;
}

} // namespace

auto GetBotZoneLines(xi::ZoneId zoneId) -> std::vector<BotZoneLine>
{
    std::vector<BotZoneLine> result;

    auto* PZone = zoneutils::GetZone(zoneId);
    if (PZone == nullptr)
    {
        return result;
    }

    for (const auto* line : PZone->GetZoneLines())
    {
        if (line != nullptr && isBotUsableZoneLine(*line))
        {
            result.push_back({ line->zoneLineId, static_cast<uint16>(line->destinationZoneId), line->originPos, zoneLineRadius(*line),
                               lineApproach(PZone, *line), line->destinationPos });
        }
    }

    // Transports (botTransports): to a zone this process hosts, not closed to bots.
    for (const auto& t : botTransports())
    {
        if (t.from == static_cast<uint16>(zoneId) && zoneutils::GetZone(static_cast<xi::ZoneId>(t.to)) != nullptr &&
            !closedZones().contains(t.to))
        {
            result.push_back({ t.id, t.to, t.origin, 4.0f, transportApproach(PZone, t), t.arrival });
        }
    }

    return result;
}

namespace
{

// ---- zone-line graph ----

// A zone's navmesh can be in pieces with no walkable way between them (North
// Gustaberg: the high east and the low west, a cliff apart). So the graph
// knows each line's island (where its walk-to point is) and the island its
// arrival point lands on in the next zone: a line can only be taken from the
// island it's on. Island 0 = unknown (no navmesh, off the mesh) - goes
// anywhere. So does a piece with no zone line on it at all (a ledge the mesh
// cut off, a glitch): treating it as cut off would strand routes for nothing.
struct GraphEdge
{
    uint32     lineId;
    uint16     destinationZoneId;
    uint32     island;        // in this zone
    uint32     arrivalIsland; // in destinationZoneId
    uint32     index{ 0 };    // into g_edgeRefs (walking costs are keyed by it)
    position_t approach{};    // where it's taken, in this zone
    position_t arrival{};     // where it puts you, in destinationZoneId
};

bool                                               g_graphBuilt = false;
std::unordered_map<uint16, std::vector<GraphEdge>> g_graph;
std::vector<std::pair<uint16, size_t>>             g_edgeRefs; // edge index -> (zone, position in g_graph[zone])
std::unordered_map<uint16, std::set<uint32>>       g_lineIslands; // zone -> islands with a usable zone line

// ---- doors ----
//
// A closed door is a wall to the navmesh, so the rooms either side of it are
// separate islands. Doors anyone can open (a door model with no script - the
// server opens those for whoever clicks: CTriggerState) join them up: a bot
// walks to the door, opens it as a player would and steps through. Scripted
// doors (keys, missions, cutscenes) are left alone.

constexpr uint16 kModelDoor      = 2; // look.size of a door (packets/entity_update.h MODEL_DOOR)
constexpr float  kDoorUseYalms   = 2.5f;
constexpr auto   kDoorOpenFor    = std::chrono::seconds(7);

struct DoorLink
{
    uint16     targId; // the door NPC
    uint32     fromIsland;
    position_t from;   // standing spot this side
    uint32     toIsland;
    position_t to;     // standing spot the other side
    uint16     key      = 0;     // item it takes to open (0 = anyone can)
    bool       consumed = false; // ...and the door keeps it
};

// Doors that take an item - bots may use them while they carry it (a player
// with the item could too). oneWay: opened only from the side nearest
// `outside` (Sea Serpent Grotto's Sahagin door: "once you enter, you may not
// be able to get out the way you came in").
struct KeyDoor
{
    uint16     zoneId;
    const char* npc;
    uint16     key;
    bool       consumed;
    bool       oneWay;
    float      outsideX, outsideY, outsideZ;
};

// Passages a short cutscene takes a player through, their two ends well apart
// - too far for a doorway's sides to be found (buildDoorLinks). Mapped from the
// zone's navmesh islands (2026-11-20). Each end is snapped to the walkable
// ground nearest it; joined both ways, and a bot at one end is put at the other
// (walkViaDoor), as the cutscene does. npc: the door to open on the way ("" for
// none).
struct Passage
{
    uint16      zoneId;
    std::string npc;
    float       ax, ay, az; // one end
    float       bx, by, bz; // the other
    bool        oneWay = false; // only from a to b (a teleport pad - its landing has no way back)
};

// Built in; data/bot_passages.txt, when there, is used instead (read at each
// zone's door scan), so a passage can be corrected without a rebuild. One per
// line: zoneId npc ax ay az bx by bz [oneway] - npc "-" for none; "oneway": a to b only
// (a teleport pad); # starts a comment.
const std::vector<Passage> kPassages = {
    // Sea Serpent Grotto: to Charybdis - in from the entrance halls, off the
    // ledge and through the cracked wall, then the door into its chamber.
    { 176, "_4w1", -200.0f, 8.55f, 112.0f, -200.0f, 8.55f, 98.0f },
    { 176, "", -110.4f, 8.7f, -298.5f, -137.2f, 19.1f, -297.0f },
    { 176, "_4w8", -176.2f, 26.2f, -310.6f, -186.4f, 31.5f, -323.2f },
};

std::vector<Passage> loadPassages()
{
    std::ifstream in("data/bot_passages.txt");
    if (!in)
    {
        return kPassages;
    }

    std::vector<Passage> list;
    std::string          line;
    while (std::getline(in, line))
    {
        const auto hash = line.find('#');
        if (hash != std::string::npos)
        {
            line.resize(hash);
        }
        std::istringstream row(line);
        Passage            p{};
        if (row >> p.zoneId >> p.npc >> p.ax >> p.ay >> p.az >> p.bx >> p.by >> p.bz)
        {
            if (p.npc == "-")
            {
                p.npc.clear();
            }
            std::string flag;
            p.oneWay = (row >> flag) && flag == "oneway";
            list.push_back(p);
        }
    }
    return list;
}

const std::vector<KeyDoor>& keyDoors()
{
    static const std::vector<KeyDoor> doors = {
        { 176, "_4wa", 1197, true, true, 100.0f, -2.2f, 46.0f }, // Sea Serpent Grotto: Sahagin Key (breaks), from the Norg side
    };
    return doors;
}

auto keyDoorFor(uint16 zoneId, const std::string& npc) -> const KeyDoor*
{
    for (const auto& door : keyDoors())
    {
        if (door.zoneId == zoneId && npc == door.npc)
        {
            return &door;
        }
    }
    return nullptr;
}

// The keys the route being worked out may use (BotKeysScope): none, by
// default - only doors anyone can open.
thread_local const BotKeysScope* g_keysScope = nullptr;

auto linkUsable(const DoorLink& link) -> bool
{
    return link.key == 0 || (g_keysScope != nullptr && g_keysScope->has(link.key));
}

std::unordered_map<uint16, std::vector<DoorLink>> g_doorLinks; // zone -> links (both directions)

struct FreeDoor
{
    uint16     targId;
    position_t pos;
};

std::unordered_map<uint16, std::vector<FreeDoor>> g_freeDoors; // zone -> every door anyone can open

struct OpenDoor
{
    uint16            zoneId;
    uint16            targId;
    timer::time_point closeAt;
};

std::vector<OpenDoor> g_openDoors;

// A door script that only opens the door for whoever touches it - nothing
// asked of them (Sea Serpent Grotto's beastcoin doors: "return
// npc:openDoor(5)") - is as free as a door with no script. Comments,
// whitespace and the type annotation aside, the file must be exactly
// that; anything more (a key, a mission, a side check) leaves it alone.
auto plainDoorScript(const std::string& path) -> bool
{
    std::ifstream file(path);
    if (!file)
    {
        return false;
    }

    std::string code;
    std::string line;
    while (std::getline(file, line))
    {
        if (const auto dash = line.find("--"); dash != std::string::npos)
        {
            line.erase(dash);
        }
        for (const char c : line)
        {
            if (!std::isspace(static_cast<unsigned char>(c)))
            {
                code.push_back(c);
            }
        }
    }

    // local entity = {} / entity.onTrigger = function(player, npc) [return] npc:openDoor(n) end / return entity
    const std::string head = "localentity={}entity.onTrigger=function(player,npc)";
    const std::string tail = "endreturnentity";
    if (code.size() < head.size() + tail.size() || code.compare(0, head.size(), head) != 0 ||
        code.compare(code.size() - tail.size(), tail.size(), tail) != 0)
    {
        return false;
    }

    std::string body = code.substr(head.size(), code.size() - head.size() - tail.size());
    if (body.rfind("return", 0) == 0)
    {
        body.erase(0, 6);
    }

    const std::string open = "npc:openDoor(";
    if (body.rfind(open, 0) != 0 || body.back() != ')')
    {
        return false;
    }

    const std::string arg = body.substr(open.size(), body.size() - open.size() - 1);
    return arg.empty() || std::all_of(arg.begin(), arg.end(), [](char c) { return std::isdigit(static_cast<unsigned char>(c)) != 0; });
}

void buildDoorLinks(CZone* PZone)
{
    auto* nav = PZone->navMesh();
    if (nav == nullptr)
    {
        return;
    }

    const auto zoneId = static_cast<uint16>(PZone->GetID());
    const auto zoneName = PZone->getName();

    // clang-format off
    PZone->GetZoneEntities()->ForEachNpc([&](CNpcEntity* PNpc)
    {
        if (PNpc == nullptr || PNpc->look.size != kModelDoor)
        {
            return;
        }

        // Has a script: what it takes to open is up to the script - not ours
        // to judge, unless all it does is open the door (plainDoorScript) or
        // it's a door we know the key to (keyDoors).
        const KeyDoor* keyed = keyDoorFor(zoneId, PNpc->getName());
        if (const auto script = std::format("./scripts/zones/{}/npcs/{}.lua", zoneName, PNpc->getName());
            keyed == nullptr && std::filesystem::exists(script) && !plainDoorScript(script))
        {
            return;
        }

        if (keyed == nullptr)
        {
            g_freeDoors[zoneId].push_back({ PNpc->targid, PNpc->loc.p });
        }

        // The walkable spots around it, by island: the nearest of each.
        std::map<uint32, std::pair<float, position_t>> sides;
        for (const float r : { 3.0f, 5.0f, 7.0f })
        {
            for (int i = 0; i < 12; ++i)
            {
                const float a = static_cast<float>(i) * 3.14159265f / 6.0f;
                position_t probe = PNpc->loc.p;
                probe.x += r * std::cos(a);
                probe.z += r * std::sin(a);

                const auto point = nav->findClosestValidPoint(probe);
                if (!point || distance(*point, probe, true) > 2.0f || std::abs(point->y - PNpc->loc.p.y) > 5.0f)
                {
                    continue;
                }

                const uint32 island = nav->islandOf(*point);
                if (island == 0)
                {
                    continue;
                }

                const float d = distance(*point, PNpc->loc.p, true);
                auto it = sides.find(island);
                if (it == sides.end() || d < it->second.first)
                {
                    sides[island] = { d, *point };
                }
            }
        }

        if (sides.size() < 2)
        {
            return; // one room (or none) - nothing to join
        }

        // One-way: only from the side nearest its "outside" point.
        uint32 outsideIsland = 0;
        if (keyed != nullptr && keyed->oneWay)
        {
            position_t outside{};
            outside.x = keyed->outsideX;
            outside.y = keyed->outsideY;
            outside.z = keyed->outsideZ;
            float best = 0.0f;
            for (const auto& [island, side] : sides)
            {
                const float d = distance(side.second, outside, true);
                if (outsideIsland == 0 || d < best)
                {
                    outsideIsland = island;
                    best          = d;
                }
            }
        }

        for (const auto& [a, sideA] : sides)
        {
            for (const auto& [b, sideB] : sides)
            {
                if (a == b || (outsideIsland != 0 && a != outsideIsland))
                {
                    continue;
                }

                DoorLink link{ PNpc->targid, a, sideA.second, b, sideB.second };
                if (keyed != nullptr)
                {
                    link.key      = keyed->key;
                    link.consumed = keyed->consumed;
                }
                g_doorLinks[zoneId].push_back(link);
            }
        }

        if (keyed != nullptr)
        {
            ShowInfoFmt("botutils: {} - {} opens with item {} ({} island link(s){})", zoneName, PNpc->getName(), keyed->key,
                        g_doorLinks[zoneId].size(), keyed->oneWay ? ", one way" : "");
        }
    });
    // clang-format on

    // The cutscene passages (loadPassages): their two ends joined, both ways.
    for (const auto& passage : loadPassages())
    {
        if (passage.zoneId != zoneId)
        {
            continue;
        }

        position_t a{};
        a.x = passage.ax;
        a.y = passage.ay;
        a.z = passage.az;
        position_t b{};
        b.x = passage.bx;
        b.y = passage.by;
        b.z = passage.bz;
        const auto pa = nav->findClosestValidPoint(a);
        const auto pb = nav->findClosestValidPoint(b);
        const uint32 ia = pa ? nav->islandOf(*pa) : 0;
        const uint32 ib = pb ? nav->islandOf(*pb) : 0;
        if (ia == 0 || ib == 0 || ia == ib)
        {
            ShowWarningFmt("botutils: {} - passage {} not joined (islands {} and {})", zoneName, passage.npc, ia, ib);
            continue;
        }

        uint16 targId = 0;
        if (!passage.npc.empty())
        {
            // clang-format off
            PZone->GetZoneEntities()->ForEachNpc([&](CNpcEntity* PNpc)
            {
                if (targId == 0 && PNpc != nullptr && PNpc->getName() == passage.npc)
                {
                    targId = PNpc->targid;
                }
            });
            // clang-format on
        }

        g_doorLinks[zoneId].push_back(DoorLink{ targId, ia, *pa, ib, *pb });
        if (!passage.oneWay)
        {
            g_doorLinks[zoneId].push_back(DoorLink{ targId, ib, *pb, ia, *pa });
        }
        ShowInfoFmt("botutils: {} - passage{}{} joins island {} at ({:.0f}, {:.0f}, {:.0f}) and island {} at ({:.0f}, {:.0f}, {:.0f})", zoneName,
                    passage.npc.empty() ? "" : " ", passage.npc, ia, pa->x, pa->y, pa->z, ib, pb->x, pb->y, pb->z);
    }
}

// Every island reachable from `island` through doors (itself included).
auto islandsViaDoors(uint16 zoneId, uint32 island) -> std::set<uint32>
{
    std::set<uint32> seen{ island };
    const auto       it = g_doorLinks.find(zoneId);
    if (island == 0 || it == g_doorLinks.end())
    {
        return seen;
    }

    std::vector<uint32> todo{ island };
    while (!todo.empty())
    {
        const uint32 at = todo.back();
        todo.pop_back();
        for (const auto& link : it->second)
        {
            if (link.fromIsland == at && linkUsable(link) && seen.insert(link.toIsland).second)
            {
                todo.push_back(link.toIsland);
            }
        }
    }

    return seen;
}

// Can a bot on island `from` walk to island `to` (through doors)?
auto islandsJoined(uint16 zoneId, uint32 from, uint32 to) -> bool
{
    return from == 0 || to == 0 || from == to || islandsViaDoors(zoneId, from).contains(to);
}

// The first door to go through to get from island `from` to `to`, or null.
auto firstDoor(uint16 zoneId, uint32 from, uint32 to) -> const DoorLink*
{
    const auto it = g_doorLinks.find(zoneId);
    if (it == g_doorLinks.end() || from == to)
    {
        return nullptr;
    }

    // Breadth-first over islands, remembering the door each was first entered by.
    std::unordered_map<uint32, const DoorLink*> via{ { from, nullptr } };
    std::vector<uint32>                         frontier{ from };
    while (!frontier.empty())
    {
        std::vector<uint32> next;
        for (const uint32 at : frontier)
        {
            for (const auto& link : it->second)
            {
                if (link.fromIsland != at || !linkUsable(link) || via.contains(link.toIsland))
                {
                    continue;
                }

                via[link.toIsland] = at == from ? &link : via[at];
                if (link.toIsland == to)
                {
                    return via[to];
                }
                next.push_back(link.toIsland);
            }
        }
        frontier = std::move(next);
    }

    return nullptr;
}

void openDoorFor(CZone* PZone, uint16 targId)
{
    if (auto* PDoor = dynamic_cast<CNpcEntity*>(PZone->GetEntity(targId, TYPE_NPC)); PDoor && PDoor->animation == xi::Animation::CloseDoor)
    {
        PDoor->animation = xi::Animation::OpenDoor;
        PDoor->updatemask |= UPDATE_HP;
        g_openDoors.push_back({ static_cast<uint16>(PZone->GetID()), targId, timer::now() + kDoorOpenFor });
    }
}

void closeDueDoors()
{
    const auto now = timer::now();
    std::erase_if(g_openDoors,
                  [now](const OpenDoor& door)
                  {
                      if (now < door.closeAt)
                      {
                          return false;
                      }

                      if (auto* PZone = zoneutils::GetZone(static_cast<xi::ZoneId>(door.zoneId)))
                      {
                          if (auto* PDoor = dynamic_cast<CNpcEntity*>(PZone->GetEntity(door.targId, TYPE_NPC)))
                          {
                              PDoor->animation = xi::Animation::CloseDoor;
                              PDoor->updatemask |= UPDATE_HP;
                          }
                      }
                      return true;
                  });
}

auto islandAt(uint16 zoneId, const position_t& pos) -> uint32
{
    auto* PZone = zoneutils::GetZone(static_cast<xi::ZoneId>(zoneId));
    if (PZone == nullptr || PZone->navMesh() == nullptr)
    {
        return 0;
    }

    return PZone->navMesh()->islandOf(pos);
}

// An island that counts for routing: 0 when unknown or without any zone line.
auto routeIsland(uint16 zoneId, uint32 island) -> uint32
{
    const auto it = g_lineIslands.find(zoneId);
    if (island == 0 || it == g_lineIslands.end())
    {
        return 0;
    }

    for (const uint32 joined : islandsViaDoors(zoneId, island))
    {
        if (it->second.contains(joined))
        {
            return island;
        }
    }

    // Cut off from every way in only for want of a key: a room of its own
    // (joined to nothing it can open), not "unknown" - unknown counts as
    // reachable, and a bot without the key would be sent to it.
    if (g_keysScope == nullptr || !g_keysScope->all())
    {
        const BotKeysScope allKeys(BotKeysScope::All);
        for (const uint32 joined : islandsViaDoors(zoneId, island))
        {
            if (it->second.contains(joined))
            {
                return island;
            }
        }
    }

    return 0;
}

// ---- walking costs ----
//
// Routes are planned by how far a bot walks, not by how many zone lines it
// crosses: two zone lines can hide a kilometre of mine corridors (North
// Gustaberg -> Palborough Mines -> Waughroon Shrine), so a home point warp
// that lands beside the exit was never "worth it" by hops.
//
// A leg is the walk inside a zone from where one line arrives to where the
// next is taken. Every leg is measured once on the navmesh (the whole-zone
// findRoute; through a door when the two ends are rooms apart), a few at a
// time in the background (MeasureBotRouteLegs) - until then it's the straight
// line times kUnmeasuredFactor - and kept in kLegCacheFile across restarts.

constexpr float kLineCrossYalms   = 40.0f; // crossing a zone line counts as this much walking
constexpr float kUnmeasuredFactor = 1.4f;  // a leg not measured yet: straight line x this
constexpr float kNoRouteFactor    = 1.6f;  // a leg the navmesh couldn't route: straight line x this
constexpr float kStartCellYalms   = 16.0f; // a bot's own first leg is cached per this-size cell of its zone
constexpr auto  kLegMeasureBudget = std::chrono::milliseconds(12); // per MeasureBotRouteLegs call
constexpr auto  kLegCacheFile     = "cache/bot_route_legs.txt";

std::unordered_map<uint64, float> g_legCost;      // (in edge << 32 | out edge) -> yalms, measured
std::deque<uint64>                g_legQueue;     // legs still to measure
std::unordered_map<uint64, float> g_startLegCost; // (out edge << 32 | start cell) -> yalms
size_t                            g_legsSinceSave = 0;

auto edgeAt(uint32 index) -> const GraphEdge&
{
    const auto& [zoneId, at] = g_edgeRefs[index];
    return g_graph[zoneId][at];
}

auto routeLength(const position_t& from, const std::vector<position_t>& corners, const position_t& to) -> float
{
    float      length = 0.0f;
    position_t prev   = from;
    for (const auto& p : corners)
    {
        length += distance(prev, p);
        prev = p;
    }

    return length + distance(prev, to);
}

// How far a bot walks from `from` to `to` in zoneId, on the navmesh.
auto measureWalk(uint16 zoneId, const position_t& from, const position_t& to) -> float
{
    const float straight = distance(from, to);
    auto*       PZone    = zoneutils::GetZone(static_cast<xi::ZoneId>(zoneId));
    auto*       nav      = PZone ? PZone->navMesh() : nullptr;
    if (nav == nullptr)
    {
        return straight * kNoRouteFactor;
    }

    if (const auto route = nav->findRoute(from, to))
    {
        return routeLength(from, *route, to);
    }

    // Rooms apart: through the first door between them, if there is one.
    if (const auto* door = firstDoor(zoneId, nav->islandOf(from), nav->islandOf(to)))
    {
        const auto toDoor   = nav->findRoute(from, door->from);
        const auto fromDoor = nav->findRoute(door->to, to);
        if (toDoor && fromDoor)
        {
            return routeLength(from, *toDoor, door->from) + distance(door->from, door->to) + routeLength(door->to, *fromDoor, to);
        }
    }

    return straight * kNoRouteFactor;
}

auto legKey(uint32 inEdge, uint32 outEdge) -> uint64
{
    return (static_cast<uint64>(inEdge) << 32) | outEdge;
}

// The walk from where inEdge arrives to where outEdge is taken (same zone).
auto legCost(uint32 inEdge, uint32 outEdge) -> float
{
    if (const auto it = g_legCost.find(legKey(inEdge, outEdge)); it != g_legCost.end())
    {
        return it->second;
    }

    return distance(edgeAt(inEdge).arrival, edgeAt(outEdge).approach) * kUnmeasuredFactor;
}

// The walk from where a bot stands to where outEdge is taken (cached by cell).
auto startLegCost(uint16 zoneId, const position_t& start, const GraphEdge& out) -> float
{
    const auto cell = [](float v)
    {
        return static_cast<uint32>(static_cast<int32>(std::floor((v + 8192.0f) / kStartCellYalms)) & 0x7FF);
    };

    const uint32 cellKey = (cell(start.x) << 21) | (cell(start.z) << 10) | (cell(start.y * 2.0f) & 0x3FF);
    const uint64 key     = (static_cast<uint64>(out.index) << 32) | cellKey;
    if (const auto it = g_startLegCost.find(key); it != g_startLegCost.end())
    {
        return it->second;
    }

    const float cost = measureWalk(zoneId, start, out.approach);
    if (g_startLegCost.size() > 200000)
    {
        g_startLegCost.clear(); // bounded: a cache, not a record
    }

    g_startLegCost[key] = cost;
    return cost;
}

void saveLegCache()
{
    std::error_code ec;
    std::filesystem::create_directories("cache", ec);
    std::ofstream out(kLegCacheFile, std::ios::trunc);
    if (!out)
    {
        return;
    }

    out << "# zone line walking costs for world bots (botutils): srcZone inLine zone outLine yalms\n";
    for (const auto& [key, cost] : g_legCost)
    {
        const auto& in       = edgeAt(static_cast<uint32>(key >> 32));
        const auto& outEdge  = edgeAt(static_cast<uint32>(key & 0xFFFFFFFF));
        const auto  srcZone  = g_edgeRefs[in.index].first;
        out << srcZone << ' ' << in.lineId << ' ' << in.destinationZoneId << ' ' << outEdge.lineId << ' ' << cost << '\n';
    }

    g_legsSinceSave = 0;
}

void loadLegCache()
{
    std::ifstream in(kLegCacheFile);
    if (!in)
    {
        return;
    }

    // (zone, line id) -> edge index
    std::map<std::pair<uint16, uint32>, uint32> byLine;
    for (uint32 i = 0; i < g_edgeRefs.size(); ++i)
    {
        byLine[{ g_edgeRefs[i].first, edgeAt(i).lineId }] = i;
    }

    std::string line;
    size_t      loaded = 0;
    while (std::getline(in, line))
    {
        if (line.empty() || line[0] == '#')
        {
            continue;
        }

        uint32 srcZone = 0, inLine = 0, zone = 0, outLine = 0;
        float  cost    = 0.0f;
        if (std::sscanf(line.c_str(), "%u %u %u %u %f", &srcZone, &inLine, &zone, &outLine, &cost) != 5)
        {
            continue;
        }

        const auto a = byLine.find({ static_cast<uint16>(srcZone), inLine });
        const auto b = byLine.find({ static_cast<uint16>(zone), outLine });
        if (a != byLine.end() && b != byLine.end() && edgeAt(a->second).destinationZoneId == zone)
        {
            g_legCost[legKey(a->second, b->second)] = cost;
            ++loaded;
        }
    }

    ShowInfoFmt("botutils: {} zone walking leg(s) loaded from {}", loaded, kLegCacheFile);
}

void ensureGraph()
{
    const BotKeysScope allKeys(BotKeysScope::All); // (islands behind a keyed door count as reachable in the shared graph)
    if (g_graphBuilt)
    {
        return;
    }

    // clang-format off
    size_t doorLinks = 0;
    zoneutils::ForEachZone([&](CZone* PZone)
    {
        buildDoorLinks(PZone);
        doorLinks += g_doorLinks[static_cast<uint16>(PZone->GetID())].size() / 2;
    });
    ShowInfoFmt("botutils: {} door(s) join up parts of zones for bots", doorLinks);

    zoneutils::ForEachZone([](CZone* PZone)
    {
        const auto zoneId = static_cast<uint16>(PZone->GetID());
        auto&      edges  = g_graph[zoneId];
        for (const auto& line : GetBotZoneLines(PZone->GetID()))
        {
            const uint32 island = islandAt(zoneId, line.approach);
            const auto   index  = static_cast<uint32>(g_edgeRefs.size());
            edges.push_back({ line.zoneLineId, line.destinationZoneId, island, islandAt(line.destinationZoneId, line.arrival), index, line.approach, line.arrival });
            g_edgeRefs.emplace_back(zoneId, edges.size() - 1);
            if (island != 0)
            {
                g_lineIslands[zoneId].insert(island);
            }
        }
    });
    // clang-format on

    // Keep each edge's true navmesh arrivalIsland (never fold isolated islands to 0,
    // since 0 means "unknown/no navmesh" and would falsely join gated/cliff islands
    // to every zone line).
    g_graphBuilt = true;

    // Walking legs: what's known from last time, the rest queued for measuring.
    loadLegCache();
    size_t legs = 0;
    for (uint32 in = 0; in < g_edgeRefs.size(); ++in)
    {
        const auto it = g_graph.find(edgeAt(in).destinationZoneId);
        if (it == g_graph.end())
        {
            continue;
        }

        for (const auto& out : it->second)
        {
            ++legs;
            if (!g_legCost.contains(legKey(in, out.index)))
            {
                g_legQueue.push_back(legKey(in, out.index));
            }
        }
    }

    ShowInfoFmt("botutils: {} zone walking leg(s), {} still to measure", legs, g_legQueue.size());
}

struct Reach
{
    uint8  hops;
    uint32 firstLineId; // zone line out of the start zone on the cheapest route (0 for the start)
    uint32 island;      // the navmesh island it arrives on by that route (0 = unknown / anywhere)
    float  walk;        // yalms walked on that route (zone line crossings included)
};

// What walking through a zone (not stopping there) costs the bot whose route
// is being worked out, in yalms: 0 for most; a lot for a zone crawling with
// aggressive mobs that outclass it (defined with the hunt data, below).
auto transitPenalty(uint16 zoneId) -> float;

// Cheapest-walk search over the zone-line graph from `from`, up to maxHops
// lines, keeping to navmesh islands (see GraphEdge). Zones it would pass
// through cost extra for a bot they'd kill (transitPenalty): Emeraldx (level
// 10) went through Oldton Movalpolos on every trip west from Bastok - 36
// deaths in 8 hours - because it was the shortest walk. A state is a zone and the
// line it arrived by - where in the zone it stands decides each next leg.
// start: where in `from` the bot stands (nullptr = anywhere in it: its first
// leg costs nothing).
auto reachableZones(uint16 from, uint8 maxHops, const position_t* start = nullptr) -> std::unordered_map<uint16, Reach>
{
    ensureGraph();

    struct Node
    {
        float  walk;
        uint8  hops;
        uint16 zoneId;
        uint32 island;
        int64  arrivedBy; // edge index, or -1 for the start
        uint32 firstLineId;
    };

    const auto cheaper = [](const Node& a, const Node& b)
    {
        return a.walk > b.walk;
    };

    const uint32 startIsland = start ? islandAt(from, *start) : 0;

    std::unordered_map<uint16, Reach> reached;
    std::unordered_set<int64>         settled;
    std::priority_queue<Node, std::vector<Node>, decltype(cheaper)> open(cheaper);
    reached[from] = { 0, 0, startIsland, 0.0f };
    open.push({ 0.0f, 0, from, startIsland, -1, 0 });

    while (!open.empty())
    {
        const Node node = open.top();
        open.pop();
        if (!settled.insert(node.arrivedBy).second)
        {
            continue;
        }

        reached.try_emplace(node.zoneId, Reach{ node.hops, node.firstLineId, node.island, node.walk });
        if (node.hops >= maxHops)
        {
            continue;
        }

        const auto it = g_graph.find(node.zoneId);
        if (it == g_graph.end())
        {
            continue;
        }

        for (const auto& edge : it->second)
        {
            if (!islandsJoined(node.zoneId, node.island, edge.island))
            {
                continue; // on another piece of this zone - can't walk there
            }

            if (settled.contains(static_cast<int64>(edge.index)))
            {
                continue;
            }

            float leg = 0.0f;
            if (node.arrivedBy >= 0)
            {
                leg = legCost(static_cast<uint32>(node.arrivedBy), edge.index) + transitPenalty(node.zoneId);
            }
            else if (start)
            {
                leg = startLegCost(node.zoneId, *start, edge);
            }

            open.push({ node.walk + leg + kLineCrossYalms, static_cast<uint8>(node.hops + 1), edge.destinationZoneId, edge.arrivalIsland,
                        static_cast<int64>(edge.index), node.hops == 0 ? edge.lineId : node.firstLineId });
        }
    }

    return reached;
}

constexpr uint8 kMaxRouteHops = 40;

// ---- huntable mobs ----

struct HuntMob
{
    uint8      minLevel;
    uint8      maxLevel;
    position_t spawnPoint;
    bool       aggressive; // attacks on sight/sound - a danger to bots it outclasses
    uint32     island;     // navmesh island of its spawn point (0 = unknown)
    bool       links;      // links with its family / spawn group
};

// Notorious monsters' spawn points: camps keep away from them (an NM - a
// roaming one most of all - walking into a camp wipes it).
struct HuntNm
{
    uint8      minLevel;
    position_t spawnPoint;
};
std::unordered_map<uint16, std::vector<HuntNm>> g_huntNm;

// Can a bot on `island` walk to this mob - through doors too? (Either
// unknown: assume so.)
auto onIsland(uint16 zoneId, const HuntMob& mob, uint32 island) -> bool
{
    return islandsJoined(zoneId, island, mob.island);
}

// A camp is judged by what lives within this many yalms of it.
constexpr float kCampRadius = 30.0f;
constexpr float kCampNmYalms    = 60.0f; // an NM spawn this close: the camp is on its path
constexpr float kCampCrowdYalms = 12.0f; // aggressive / linking prey this close to the camp joins its fights
constexpr float kCampPreyYalms  = 45.0f; // prey this close to a camp can be pulled to it
constexpr float kCampNearScale = 120.0f; // a camp this far away counts for half as much as one right here

bool                                             g_huntBuilt = false;
std::unordered_map<uint16, std::vector<HuntMob>> g_hunt;

// Can a bot walk from `from` to this camp? A complete navmesh route that ends
// by the spawn point. Spawn points on ledges, up cliffs or on navmesh islands
// can't be walked to: a bot sent there stalls at the nearest point it can get
// to and stays stuck - every bot sent to the same area on the same spot.
// Verdicts are kept a while per (zone, spawn point): routes are costly.
constexpr float kCampReachYalms   = 12.0f; // the route must end this close to the spawn point...
constexpr float kCampReachHeight  = 8.0f;  // ...and this close in height
constexpr auto  kCampReachKeepSec = 20 * 60;

struct CampReach
{
    bool   reachable;
    uint32 at;
};

std::unordered_map<uint64, CampReach> g_campReach;

auto campReachKey(uint16 zoneId, const position_t& spot) -> uint64
{
    const auto cell = [](float v) -> uint64
    {
        return static_cast<uint64>(static_cast<int32>(std::floor(v)) & 0xFFFFF);
    };

    return (static_cast<uint64>(zoneId) << 48) ^ (cell(spot.x) << 24) ^ cell(spot.z) ^ (cell(spot.y) << 36);
}

auto campReachable(xi::ZoneId zoneId, const position_t& from, const position_t& spot) -> bool
{
    auto* PZone = zoneutils::GetZone(zoneId);
    if (PZone == nullptr || PZone->navMesh() == nullptr)
    {
        return true; // no navmesh to judge by
    }

    // Through a door only its keys open: yes for it - not kept for everyone.
    {
        const uint32 a = PZone->navMesh()->islandOf(from);
        const uint32 b = PZone->navMesh()->islandOf(spot);
        if (g_keysScope != nullptr && a != 0 && b != 0 && a != b && islandsJoined(static_cast<uint16>(zoneId), a, b))
        {
            const BotKeysScope none(BotKeysScope::None);
            if (!islandsJoined(static_cast<uint16>(zoneId), a, b))
            {
                return true;
            }
        }
    }

    const auto now = static_cast<uint32>(earth_time::timestamp());
    const auto key = campReachKey(static_cast<uint16>(zoneId), spot);
    if (const auto it = g_campReach.find(key); it != g_campReach.end() && now < it->second.at + kCampReachKeepSec)
    {
        return it->second.reachable;
    }

    bool reachable = false;
    const uint32 fromIsland = PZone->navMesh()->islandOf(from);
    const uint32 spotIsland = PZone->navMesh()->islandOf(spot);
    if (fromIsland != 0 && spotIsland != 0 && fromIsland != spotIsland && islandsJoined(static_cast<uint16>(zoneId), fromIsland, spotIsland))
    {
        reachable = true; // through a door (WalkBotTo takes it)
    }
    else if (const auto route = PZone->navMesh()->findRoute(from, spot); route && !route->empty())
    {
        const auto& end = route->back();
        reachable       = distance(end, spot, true) <= kCampReachYalms && std::abs(end.y - spot.y) <= kCampReachHeight;
    }

    g_campReach[key] = { reachable, now };
    return reachable;
}

void ensureHuntData()
{
    if (g_huntBuilt)
    {
        return;
    }
    const BotKeysScope allKeys(BotKeysScope::All);

    // Which parts of each zone (navmesh islands) a zone line leads into: a mob
    // living anywhere else can't be walked to from any way in (Outer
    // Horutoto's level 30-44 Cardians), so it's no prey and no danger either.
    ensureGraph();

    // clang-format off
    zoneutils::ForEachZone([](CZone* PZone)
    {
        if ((PZone->GetTypeMask() & xi::ZoneType::Instanced) != xi::ZoneType::Unknown)
        {
            return;
        }

        const auto zoneId   = static_cast<uint16>(PZone->GetID());
        const auto islandIt = g_lineIslands.find(zoneId);
        const auto* ways    = islandIt != g_lineIslands.end() && !islandIt->second.empty() ? &islandIt->second : nullptr;
        uint32      cutOff  = 0;

        auto& mobs = g_hunt[zoneId];
        auto& nms  = g_huntNm[zoneId];
        PZone->GetZoneEntities()->ForEachMob([&](CMobEntity* PMob)
        {
            if ((PMob->m_Type & xi::MobType::Notorious) != xi::MobType::Normal && PMob->PMaster == nullptr &&
                !(PMob->m_SpawnPoint.x == 0.0f && PMob->m_SpawnPoint.y == 0.0f && PMob->m_SpawnPoint.z == 0.0f))
            {
                nms.push_back({ PMob->m_minLevel, PMob->m_SpawnPoint });
            }

            if (PMob->m_Type != xi::MobType::Normal || PMob->m_SpawnType != xi::SpawnType::Normal ||
                PMob->m_RespawnTime <= timer::duration::zero() || PMob->PMaster != nullptr || PMob->m_minLevel == 0)
            {
                return;
            }

            // No real spawn point (0,0,0 - mobs sharing a spawn slot, or
            // placed only when they spawn): not somewhere to camp.
            const auto& at = PMob->m_SpawnPoint;
            if (at.x == 0.0f && at.y == 0.0f && at.z == 0.0f)
            {
                return;
            }

            // Off every island a zone line reaches (0 = off the navmesh or no
            // navmesh: given the benefit of the doubt).
            const uint32 island = islandAt(zoneId, at);
            if (ways != nullptr && island != 0 && routeIsland(zoneId, island) == 0)
            {
                ++cutOff;
                return;
            }

            mobs.push_back({ PMob->m_minLevel, std::max(PMob->m_minLevel, PMob->m_maxLevel), PMob->m_SpawnPoint, PMob->m_Aggro, island,
                             PMob->m_Link != 0 || (PMob->PParty != nullptr && PMob->PParty->members.size() > 1) });
        });

        if (cutOff > 0)
        {
            ShowInfoFmt("botutils: {} - {} mob spawn(s) left out of hunting: no way in reaches them", PZone->getName(), cutOff);
        }
    });
    // clang-format on

    g_huntBuilt = true;
}

// The EXP a spawn is worth on average over the levels it can spawn at that are
// prey for the bot (see BotPreyValue).
auto preyValue(const HuntMob& mob, uint8 level, uint8 partySize) -> float
{
    float total = 0.0f;
    int   count = 0;
    for (int mobLevel = mob.minLevel; mobLevel <= mob.maxLevel; ++mobLevel)
    {
        if (IsBotPrey(level, mobLevel, partySize))
        {
            total += BotPreyValue(level, mobLevel);
            ++count;
        }
    }

    return count > 0 ? total / count : 0.0f;
}

// A mob suits a bot if any level it can spawn at is prey for the bot.
auto suitsLevel(const HuntMob& mob, uint8 level, uint8 partySize) -> bool
{
    for (int mobLevel = mob.minLevel; mobLevel <= mob.maxLevel; ++mobLevel)
    {
        if (IsBotPrey(level, mobLevel, partySize))
        {
            return true;
        }
    }

    return false;
}

// The con range a bot (or party of partySize) hunts: see IsBotPrey.
// From this level a bot on its own only takes Easy Prey: soloing is just
// something to do while it looks for a party - parties are where the EXP is
// (a full party on Even Match .. Very Tough) and what opens the world up.
constexpr uint8 kSoloEasyPreyOnlyFrom = 13;

auto preyBand(uint8 partySize, uint8 level) -> std::pair<EMobDifficulty, EMobDifficulty>
{
    if (partySize >= 5)
    {
        return { EMobDifficulty::EvenMatch, EMobDifficulty::VeryTough };
    }

    if (partySize >= 3)
    {
        return { EMobDifficulty::DecentChallenge, EMobDifficulty::Tough };
    }

    // Easy Prey is only for a bot fighting alone - a pair or bigger group
    // spends its time on mobs worth splitting the EXP over.
    if (partySize >= 2)
    {
        return { EMobDifficulty::DecentChallenge, EMobDifficulty::EvenMatch };
    }

    if (level >= kSoloEasyPreyOnlyFrom)
    {
        return { EMobDifficulty::EasyPrey, EMobDifficulty::EasyPrey };
    }

    return { EMobDifficulty::EasyPrey, EMobDifficulty::EvenMatch };
}

// A mob that would attack the bot unprovoked and outclasses what it can fight:
// an aggressive mob tougher than its prey band even at its lowest level.
auto threatens(const HuntMob& mob, uint8 level, uint8 partySize) -> bool
{
    return mob.aggressive && charutils::CheckMobLevel(level, mob.minLevel) > preyBand(partySize, level).second;
}

// ---- route danger ----
constexpr float kTransitYalmsPerThreat = 60.0f;   // each aggressive mob that outclasses it: this much more walking...
constexpr float kTransitPenaltyMax     = 8000.0f; // ...up to this (a zone it can't get through: any other way, if there is one)

std::unordered_map<uint32, float> g_transitCache; // zone << 16 | level << 8 | party size -> yalms

auto transitPenalty(uint16 zoneId) -> float
{
    const BotKeysScope* scope = g_keysScope;
    if (scope == nullptr || scope->level() == 0)
    {
        return 0.0f;
    }

    const uint8  level = scope->level();
    const uint8  party = scope->partySize();
    const uint32 key   = (static_cast<uint32>(zoneId) << 16) | (static_cast<uint32>(level) << 8) | party;
    if (const auto it = g_transitCache.find(key); it != g_transitCache.end())
    {
        return it->second;
    }

    ensureHuntData();
    float penalty = 0.0f;
    if (const auto it = g_hunt.find(zoneId); it != g_hunt.end())
    {
        uint32 threats = 0;
        for (const auto& mob : it->second)
        {
            if (threatens(mob, level, party))
            {
                ++threats;
            }
        }

        penalty = std::min(kTransitPenaltyMax, static_cast<float>(threats) * kTransitYalmsPerThreat);
    }

    g_transitCache[key] = penalty;
    return penalty;
}

// ---- home cities ----

const std::vector<std::vector<xi::ZoneId>> kHomeCities = {
    { xi::ZoneId::SouthernSanDoria, xi::ZoneId::NorthernSanDoria, xi::ZoneId::PortSanDoria },
    { xi::ZoneId::BastokMines, xi::ZoneId::BastokMarkets, xi::ZoneId::PortBastok },
    { xi::ZoneId::WindurstWaters, xi::ZoneId::WindurstWalls, xi::ZoneId::PortWindurst, xi::ZoneId::WindurstWoods },
};

// Hops from `from` to the nearest city of `nation`, plus that city (0 = none).
auto nearestHomeCity(uint8 nation, uint16 from) -> std::pair<uint16, uint8>
{
    if (nation >= kHomeCities.size())
    {
        return { 0, 0 };
    }

    const auto reached = reachableZones(from, kMaxRouteHops);

    uint16 best     = 0;
    uint8  bestHops = std::numeric_limits<uint8>::max();
    for (const auto zoneId : kHomeCities[nation])
    {
        const auto it = reached.find(static_cast<uint16>(zoneId));
        if (it != reached.end() && it->second.hops < bestHops)
        {
            best     = static_cast<uint16>(zoneId);
            bestHops = it->second.hops;
        }
    }

    return { best, bestHops };
}

} // namespace

void OpenBotDoorsNear(CCharEntity* PChar)
{
    closeDueDoors();

    auto* PZone = PChar->loc.zone;
    if (PZone == nullptr)
    {
        return;
    }

    ensureGraph();
    const auto it = g_freeDoors.find(static_cast<uint16>(PZone->GetID()));
    if (it == g_freeDoors.end())
    {
        return;
    }

    // Walking through a doorway: open the door, as a player clicking it would.
    constexpr float kPassYalms = 4.0f;
    for (const auto& door : it->second)
    {
        if (distance(PChar->loc.p, door.pos, true) <= kPassYalms && std::abs(PChar->loc.p.y - door.pos.y) <= 4.0f)
        {
            openDoorFor(PZone, door.targId);
        }
    }
}

auto doorWayTo(CCharEntity* PChar, const position_t& dest) -> bool
{
    const BotKeysScope keys(PChar);

    auto* PZone = PChar->loc.zone;
    if (PZone == nullptr || PZone->navMesh() == nullptr)
    {
        return false;
    }

    ensureGraph();

    const auto zoneId = static_cast<uint16>(PZone->GetID());
    const auto links  = g_doorLinks.find(zoneId);
    if (links == g_doorLinks.end() || links->second.empty())
    {
        return false;
    }

    const uint32 here  = PZone->navMesh()->islandOf(PChar->loc.p);
    const uint32 there = PZone->navMesh()->islandOf(dest);
    return here != 0 && there != 0 && here != there && firstDoor(zoneId, here, there) != nullptr;
}

auto walkViaDoor(CCharEntity* PChar, CWorldBotController* controller, const position_t& dest) -> bool
{
    closeDueDoors();
    const BotKeysScope keys(PChar);

    auto* PZone = PChar->loc.zone;
    if (PZone == nullptr || PZone->navMesh() == nullptr)
    {
        return false;
    }

    ensureGraph();

    const auto   zoneId = static_cast<uint16>(PZone->GetID());
    const auto   links  = g_doorLinks.find(zoneId);
    if (links == g_doorLinks.end() || links->second.empty())
    {
        return false;
    }

    const uint32 here  = PZone->navMesh()->islandOf(PChar->loc.p);
    const uint32 there = PZone->navMesh()->islandOf(dest);
    if (here == 0 || there == 0 || here == there)
    {
        return false;
    }

    const DoorLink* door = firstDoor(zoneId, here, there);
    if (door == nullptr)
    {
        return false; // no door between them - the usual pathing does what it can
    }

    if (distance(PChar->loc.p, door->from, true) > kDoorUseYalms)
    {
        controller->SetWanderTarget(door->from); // to the door first
        return true;
    }

    // A door that takes its key: traded, as a player would (and kept by the
    // door if it breaks - the Sahagin Key does).
    if (door->key != 0 && door->consumed)
    {
        auto* PInventory = PChar->getStorage(LOC_INVENTORY);
        const uint8 slot = PInventory ? PInventory->SearchItem(door->key) : ERROR_SLOTID;
        if (slot == ERROR_SLOTID)
        {
            return false; // (lost it on the way - the route is re-planned without it)
        }
        charutils::DropItem(PChar, LOC_INVENTORY, slot, 1, door->key);
        ShowInfoFmt("botutils: {} used item {} on a door in {}", PChar->getName(), door->key, PZone->getName());
    }

    // At the door: open it (as anyone clicking it would - it closes again after
    // a few seconds) and step through.
    openDoorFor(PZone, door->targId);

    PChar->loc.p.x = door->to.x;
    PChar->loc.p.y = door->to.y;
    PChar->loc.p.z = door->to.z;
    PChar->loc.p.rotation = worldAngle(door->from, door->to);
    if (PChar->PAI->PathFind)
    {
        PChar->PAI->PathFind->Clear();
    }
    PChar->updatemask |= UPDATE_POS;
    PZone->UpdateEntityPacket(PChar, ENTITY_UPDATE, UPDATE_POS);

    controller->SetWanderTarget(dest);
    return true;
}

// ---- keys in scope (BotKeysScope) ----

BotKeysScope::BotKeysScope(CCharEntity* PChar)
: m_prev(g_keysScope)
{
    load(PChar);
    g_keysScope = this;
}

BotKeysScope::BotKeysScope(uint32 charId)
: m_prev(g_keysScope)
{
    load(zoneutils::GetChar(charId));
    g_keysScope = this;
}

BotKeysScope::BotKeysScope(Mode mode)
: m_all(mode == All)
, m_prev(g_keysScope)
{
    g_keysScope = this;
}

BotKeysScope::BotKeysScope(uint32 charId, uint16 extraKey)
: m_prev(g_keysScope)
{
    load(zoneutils::GetChar(charId));
    m_held.push_back(extraKey);
    g_keysScope = this;
}

BotKeysScope::~BotKeysScope()
{
    g_keysScope = m_prev;
}

auto BotKeysScope::has(uint16 key) const -> bool
{
    return m_all || std::find(m_held.begin(), m_held.end(), key) != m_held.end();
}

void BotKeysScope::load(CCharEntity* PChar)
{
    if (PChar != nullptr)
    {
        m_level = PChar->GetMLevel();
        m_party = PChar->PParty ? static_cast<uint8>(std::clamp<size_t>(PChar->PParty->members.size(), 1, 6)) : 1;
    }

    auto* PInventory = PChar ? PChar->getStorage(LOC_INVENTORY) : nullptr;
    if (PInventory == nullptr)
    {
        return;
    }
    for (const auto& door : keyDoors())
    {
        if (PInventory->SearchItem(door.key) != ERROR_SLOTID &&
            std::find(m_held.begin(), m_held.end(), door.key) == m_held.end())
        {
            m_held.push_back(door.key);
        }
    }
}

auto GetBotDoorKeyNeeded(uint32 charId, xi::ZoneId toZone, const position_t& spot) -> uint16
{
    auto* PChar = zoneutils::GetChar(charId);
    if (PChar == nullptr || PChar->loc.zone == nullptr)
    {
        return 0;
    }

    const auto from = PChar->getZone();
    {
        const BotKeysScope own(PChar);
        if (GetBotRouteNextLineToSpot(from, toZone, &PChar->loc.p, spot))
        {
            return 0; // it can already
        }
    }

    for (const auto& door : keyDoors())
    {
        const BotKeysScope withKey(charId, door.key);
        if (GetBotRouteNextLineToSpot(from, toZone, &PChar->loc.p, spot))
        {
            return door.key;
        }
    }

    return 0;
}

auto BotPreyValue(uint8 botLevel, int32 mobLevel) -> float
{
    switch (charutils::CheckMobLevel(botLevel, mobLevel))
    {
        case EMobDifficulty::IncrediblyEasyPrey:
            return 0.15f;
        case EMobDifficulty::EasyPrey:
            return 0.3f;
        case EMobDifficulty::DecentChallenge:
            return 0.7f;
        case EMobDifficulty::EvenMatch:
            return 1.0f;
        case EMobDifficulty::Tough:
            return 1.15f;
        case EMobDifficulty::VeryTough:
            return 1.25f;
        case EMobDifficulty::IncrediblyTough:
            return 1.3f;
        default:
            return 0.0f;
    }
}

auto IsBotPrey(uint8 botLevel, int32 mobLevel, uint8 partySize) -> bool
{
    const auto [lowest, highest] = preyBand(partySize, botLevel);
    const auto con               = charutils::CheckMobLevel(botLevel, mobLevel);
    return con >= lowest && con <= highest;
}

// The cheapest walk to a spot - to the piece of its zone the spot is on, not
// just the zone: Horlais Peak's two lines from Yughott Grotto land on pieces
// that don't join, and only the upper one reaches the battlefield entrance.
// hops 0 (no line) = it's already on the spot's side: walk there.
auto GetBotRouteNextLineToSpot(xi::ZoneId fromZone, xi::ZoneId toZone, const position_t* start, const position_t& spot) -> std::optional<BotRouteHop>
{
    ensureGraph();

    const auto from = static_cast<uint16>(fromZone);
    const auto to   = static_cast<uint16>(toZone);

    struct Node
    {
        float  walk;
        uint8  hops;
        uint16 zoneId;
        uint32 island;
        int64  arrivedBy;
        uint32 firstLineId;
    };

    const auto cheaper = [](const Node& a, const Node& b)
    {
        return a.walk > b.walk;
    };

    const uint32 spotIsland  = islandAt(to, spot);
    const uint32 startIsland = start ? islandAt(from, *start) : 0;

    std::unordered_set<int64>                                       settled;
    std::priority_queue<Node, std::vector<Node>, decltype(cheaper)> open(cheaper);
    open.push({ 0.0f, 0, from, startIsland, -1, 0 });

    while (!open.empty())
    {
        const Node node = open.top();
        open.pop();
        if (!settled.insert(node.arrivedBy).second)
        {
            continue;
        }

        if (node.zoneId == to && islandsJoined(to, node.island, spotIsland))
        {
            if (node.arrivedBy < 0)
            {
                return BotRouteHop{ BotZoneLine{}, 0, 0.0f }; // already on its side
            }

            const auto& last = edgeAt(static_cast<uint32>(node.arrivedBy));
            const float walk = node.walk + measureWalk(to, last.arrival, spot);
            for (const auto& line : GetBotZoneLines(fromZone))
            {
                if (line.zoneLineId == node.firstLineId)
                {
                    return BotRouteHop{ line, node.hops, walk };
                }
            }

            return std::nullopt;
        }

        if (node.hops >= kMaxRouteHops)
        {
            continue;
        }

        const auto it = g_graph.find(node.zoneId);
        if (it == g_graph.end())
        {
            continue;
        }

        for (const auto& edge : it->second)
        {
            if (!islandsJoined(node.zoneId, node.island, edge.island) || settled.contains(static_cast<int64>(edge.index)))
            {
                continue;
            }

            float leg = 0.0f;
            if (node.arrivedBy >= 0)
            {
                leg = legCost(static_cast<uint32>(node.arrivedBy), edge.index) + transitPenalty(node.zoneId);
            }
            else if (start)
            {
                leg = startLegCost(node.zoneId, *start, edge);
            }

            open.push({ node.walk + leg + kLineCrossYalms, static_cast<uint8>(node.hops + 1), edge.destinationZoneId, edge.arrivalIsland,
                        static_cast<int64>(edge.index), node.hops == 0 ? edge.lineId : node.firstLineId });
        }
    }

    return std::nullopt;
}

auto GetBotRouteNextLine(xi::ZoneId fromZone, xi::ZoneId toZone, const position_t* start) -> std::optional<BotRouteHop>
{
    const auto from = static_cast<uint16>(fromZone);
    const auto to   = static_cast<uint16>(toZone);
    if (from == to)
    {
        return std::nullopt;
    }

    const auto reached = reachableZones(from, kMaxRouteHops, start);
    const auto it      = reached.find(to);
    if (it == reached.end())
    {
        return std::nullopt;
    }

    for (const auto& line : GetBotZoneLines(fromZone))
    {
        if (line.zoneLineId == it->second.firstLineId)
        {
            return BotRouteHop{ line, it->second.hops, it->second.walk };
        }
    }

    return std::nullopt;
}

void MeasureBotRouteLegs()
{
    if (!g_graphBuilt)
    {
        return;
    }

    const auto until = timer::now() + kLegMeasureBudget;
    size_t     done  = 0;
    while (!g_legQueue.empty() && timer::now() < until)
    {
        const uint64 key = g_legQueue.front();
        g_legQueue.pop_front();
        if (g_legCost.contains(key))
        {
            continue;
        }

        const auto& in  = edgeAt(static_cast<uint32>(key >> 32));
        const auto& out = edgeAt(static_cast<uint32>(key & 0xFFFFFFFF));
        g_legCost[key]  = measureWalk(in.destinationZoneId, in.arrival, out.approach);
        ++done;
    }

    g_legsSinceSave += done;
    if (g_legsSinceSave > 0 && (g_legsSinceSave >= 500 || g_legQueue.empty()))
    {
        saveLegCache();
        if (g_legQueue.empty())
        {
            ShowInfoFmt("botutils: every zone walking leg measured ({})", g_legCost.size());
        }
    }
}

auto GetBotLevelingZones(uint8 level, xi::ZoneId fromZone, uint8 maxHops, uint8 partySize, const position_t* start) -> std::vector<BotLevelingZone>
{
    ensureHuntData();

    std::vector<BotLevelingZone> result;
    for (const auto& [zoneId, reach] : reachableZones(static_cast<uint16>(fromZone), maxHops, start))
    {
        const auto it = g_hunt.find(zoneId);
        if (it == g_hunt.end())
        {
            continue;
        }

        uint32 suitable  = 0;
        uint32 dangerous = 0;
        float  value     = 0.0f;
        for (const auto& mob : it->second)
        {
            // Only the part of the zone it would arrive in (a zone line into
            // another part doesn't help it - Outer Horutoto's Cardians).
            if (!onIsland(zoneId, mob, reach.island))
            {
                continue;
            }

            if (suitsLevel(mob, level, partySize))
            {
                ++suitable;
                value += preyValue(mob, level, partySize);
            }
            else if (threatens(mob, level, partySize))
            {
                ++dangerous;
            }
        }

        if (suitable > 0)
        {
            result.push_back({ zoneId, suitable, reach.hops, dangerous, value });
        }
    }

    // More (EXP-weighted) prey, fewer hops - and a zone crawling with
    // aggressive mobs that outclass the bot counts for much less, however
    // much prey it has.
    const auto score = [](const BotLevelingZone& z)
    {
        const float safety = static_cast<float>(z.suitable) / static_cast<float>(z.suitable + 2 * z.dangerous);
        return z.value / (1 + z.hops) * safety;
    };

    std::sort(result.begin(), result.end(),
              [&](const BotLevelingZone& a, const BotLevelingZone& b)
              {
                  return score(a) > score(b);
              });

    if (result.size() > 8)
    {
        // Always keep the bot's own zone: "is here good enough?" needs it.
        const auto here = std::find_if(result.begin(), result.end(),
                                       [fromZone](const BotLevelingZone& z)
                                       {
                                           return z.zoneId == static_cast<uint16>(fromZone);
                                       });
        const auto keep = here != result.end() && std::distance(result.begin(), here) >= 8 ? std::optional<BotLevelingZone>(*here) : std::nullopt;

        result.resize(8);
        if (keep)
        {
            result.push_back(*keep);
        }
    }

    return result;
}

auto GetBotReachableZones(xi::ZoneId fromZone, uint8 maxHops, const position_t* start) -> std::vector<std::pair<uint16, uint8>>
{
    std::vector<std::pair<uint16, uint8>> result;
    for (const auto& [zoneId, reach] : reachableZones(static_cast<uint16>(fromZone), maxHops, start))
    {
        result.emplace_back(zoneId, reach.hops);
    }

    return result;
}

auto GetBotHuntSpot(xi::ZoneId zoneId, uint8 level, uint8 partySize, const std::optional<position_t>& nearPos,
                    const std::optional<position_t>& avoidPos) -> std::optional<position_t>
{
    ensureHuntData();

    const auto it = g_hunt.find(static_cast<uint16>(zoneId));
    if (it == g_hunt.end())
    {
        return std::nullopt;
    }

    // Only the part of the zone it's in (when it's known where it is).
    const uint32 here = nearPos ? islandAt(static_cast<uint16>(zoneId), *nearPos) : 0;

    std::vector<const HuntMob*> suitable;
    std::vector<const HuntMob*> threats;
    for (const auto& mob : it->second)
    {
        if (!onIsland(static_cast<uint16>(zoneId), mob, here))
        {
            continue;
        }

        if (suitsLevel(mob, level, partySize))
        {
            suitable.push_back(&mob);
        }
        else if (threatens(mob, level, partySize))
        {
            threats.push_back(&mob);
        }
    }

    if (suitable.empty())
    {
        return std::nullopt;
    }

    // A good camp is a safe one first, then a busy one: more prey around it.
    // Danger (Camp::threats): each aggressive mob that outclasses the party
    // within kCampRadius (x4), each NM spawn within kCampNmYalms that isn't
    // weak to it (x3 - a wandering NM walks through), and each aggressive or
    // linking prey right on the camp (x1 - they join every fight there).
    struct Camp
    {
        const HuntMob* mob;
        uint32         threats;
        uint32         prey;
    };

    const auto* zoneNms = [&]() -> const std::vector<HuntNm>*
    {
        const auto nmIt = g_huntNm.find(static_cast<uint16>(zoneId));
        return nmIt != g_huntNm.end() ? &nmIt->second : nullptr;
    }();
    const auto lowestPrey = preyBand(partySize, level).first;

    std::vector<Camp> camps;
    camps.reserve(suitable.size());
    uint32 fewestThreats = std::numeric_limits<uint32>::max();
    for (const auto* mob : suitable)
    {
        if (avoidPos && distance(mob->spawnPoint, *avoidPos, true) <= kCampRadius)
        {
            continue;
        }

        Camp camp{ mob, 0, 0 };
        for (const auto* threat : threats)
        {
            camp.threats += distance(mob->spawnPoint, threat->spawnPoint, true) <= kCampRadius ? 4 : 0;
        }

        if (zoneNms != nullptr)
        {
            for (const auto& nm : *zoneNms)
            {
                if (charutils::CheckMobLevel(level, nm.minLevel) >= lowestPrey && distance(mob->spawnPoint, nm.spawnPoint, true) <= kCampNmYalms)
                {
                    camp.threats += 3;
                }
            }
        }

        for (const auto* other : suitable)
        {
            const float d = distance(mob->spawnPoint, other->spawnPoint, true);
            camp.prey += d <= kCampPreyYalms ? 1 : 0;
            if (other != mob && d <= kCampCrowdYalms && (other->aggressive || (other->links && mob->links)))
            {
                camp.threats += 1;
            }
        }

        fewestThreats = std::min(fewestThreats, camp.threats);
        camps.push_back(camp);
    }

    if (camps.empty())
    {
        return std::nullopt;
    }

    // Weighted by prey among the safest camps, so bots spread over the good
    // camps rather than all piling into the single best one - and, given a
    // starting point, by closeness too: a decent camp nearby beats a slightly
    // busier one across the zone.
    const auto weightOf = [&](const Camp& camp) -> float
    {
        if (camp.threats != fewestThreats)
        {
            return 0.0f;
        }

        float weight = static_cast<float>(camp.prey);
        if (nearPos)
        {
            weight /= 1.0f + distance(camp.mob->spawnPoint, *nearPos, true) / kCampNearScale;
        }

        return weight * weight; // sharpen: clearly better camps win most of the time
    };

    // Rolled, then checked it can be walked to from where the bot is; one
    // that can't is dropped (with the camps right around it) and it rolls
    // again. A few tries, then no camp.
    constexpr int kMaxTries = 6;
    for (int attempt = 0; attempt < kMaxTries; ++attempt)
    {
        float total = 0.0f;
        for (const auto& camp : camps)
        {
            total += weightOf(camp);
        }

        if (total <= 0.0f)
        {
            // Every one of the safest camps is out of reach: try the next
            // safest band.
            uint32 next = std::numeric_limits<uint32>::max();
            for (const auto& camp : camps)
            {
                if (camp.threats > fewestThreats)
                {
                    next = std::min(next, camp.threats);
                }
            }

            if (next == std::numeric_limits<uint32>::max())
            {
                return std::nullopt;
            }

            fewestThreats = next;
            --attempt;
            continue;
        }

        const Camp* chosen = nullptr;
        float       roll   = xirand::GetRandomNumber<float>(total);
        for (const auto& camp : camps)
        {
            const float weight = weightOf(camp);
            if (weight <= 0.0f)
            {
                continue;
            }

            chosen = &camp;
            if (roll < weight)
            {
                break;
            }

            roll -= weight;
        }

        if (chosen == nullptr)
        {
            return std::nullopt;
        }

        const auto spot = chosen->mob->spawnPoint;
        if (!nearPos || campReachable(zoneId, *nearPos, spot))
        {
            return spot;
        }

        std::erase_if(camps,
                      [&spot](const Camp& camp)
                      {
                          return distance(camp.mob->spawnPoint, spot, true) <= kCampRadius / 2;
                      });
    }

    return std::nullopt;
}

auto GetBotSocialSpots(xi::ZoneId zoneId) -> std::vector<BotSocialSpot>
{
    std::vector<BotSocialSpot> result;

    auto* PZone = zoneutils::GetZone(zoneId);
    if (PZone == nullptr)
    {
        return result;
    }

    for (const auto* line : PZone->GetZoneLines())
    {
        const auto* tag = reinterpret_cast<const char*>(&line->zoneLineId);
        if (tag[0] == 'z' && tag[1] == 'm' && (tag[2] == 'r' || tag[2] == 's'))
        {
            position_t mogPos = line->originPos;
            if (auto* navMesh = PZone->navMesh())
            {
                if (const auto onMesh = navMesh->findClosestValidPoint(line->originPos);
                    onMesh && distance(*onMesh, line->originPos, true) <= 20.0f && std::abs(onMesh->y - line->originPos.y) <= 8.0f)
                {
                    mogPos = *onMesh;
                }
            }
            result.push_back({ "mog", mogPos });
        }
    }

    // clang-format off
    PZone->GetZoneEntities()->ForEachNpc([&](CNpcEntity* PNpc)
    {
        if (PNpc->status != xi::Status::Normal)
        {
            return;
        }

        const auto& name = PNpc->getName();
        if (name.starts_with("Auction_Counter"))
        {
            result.push_back({ "ah", PNpc->loc.p });
        }
        else if (name.starts_with("HomePoint#"))
        {
            result.push_back({ "hp", PNpc->loc.p });
        }
    });
    // clang-format on

    return result;
}

auto GetBotHomePoint(uint32 charId) -> std::optional<std::pair<uint16, position_t>>
{
    if (g_PMapEngine == nullptr)
    {
        return std::nullopt;
    }

    auto* session = g_PMapEngine->networking().sessions().getSessionByCharId(charId);
    if (session == nullptr || !session->isBotSession || !session->PChar)
    {
        return std::nullopt;
    }

    const auto& home = session->PChar->profile.home_point;
    return std::make_pair(static_cast<uint16>(home.destination), home.p);
}

auto GetBotHomeZone(uint8 nation, xi::ZoneId fromZone) -> uint16
{
    return nearestHomeCity(nation, static_cast<uint16>(fromZone)).first;
}

namespace
{

// A home point belongs in a city. charCreate's first-login setHomePoint puts it
// wherever the character stands - fine for a real player (they start in town),
// but a bot created in the field would "home point" straight back to its hunt
// area. If the home point isn't in a city, set it to a random Home Point
// crystal in the bot's starting city (its nation's city nearest where it is).
// After that it only changes when the bot itself picks a more convenient
// crystal for where it levels - see xi.worldbots.
void ensureCityHomePoint(CCharEntity* PChar)
{
    const auto home = PChar->profile.home_point.destination;
    for (const auto& cities : kHomeCities)
    {
        if (std::find(cities.begin(), cities.end(), home) != cities.end())
        {
            return;
        }
    }

    const auto current = static_cast<uint16>(PChar->getZone());
    const auto city    = nearestHomeCity(PChar->profile.nation, current).first;
    if (city == 0)
    {
        return;
    }

    std::vector<position_t> crystals;
    for (const auto& spot : GetBotSocialSpots(static_cast<xi::ZoneId>(city)))
    {
        if (spot.kind == "hp")
        {
            crystals.push_back(spot.pos);
        }
    }

    if (crystals.empty())
    {
        return;
    }

    // Any crystal in its starting city - it only moves later if the bot picks a
    // more convenient one for where it wants to level (xi.worldbots).
    position_t crystal = crystals[xirand::GetRandomNumber<std::size_t>(crystals.size())];

    // Stand beside the crystal rather than inside it.
    if (auto* PCity = zoneutils::GetZone(static_cast<xi::ZoneId>(city)); PCity && PCity->navMesh())
    {
        if (const auto standable = PCity->navMesh()->findRandomPosition(crystal, 3.0f))
        {
            crystal = *standable;
        }
    }

    PChar->profile.home_point.destination = static_cast<xi::ZoneId>(city);
    PChar->profile.home_point.p           = crystal;

    // Same write as the setHomePoint binding.
    db::preparedStmt("UPDATE chars SET home_zone = ?, home_rot = ?, home_x = ?, home_y = ?, home_z = ? WHERE charid = ? LIMIT 1",
                     city, crystal.rotation, crystal.x, crystal.y, crystal.z, PChar->id);
}

} // namespace

auto ZoneBotThroughLine(uint32 charId, uint32 zoneLineId) -> CCharEntity*
{
    if (g_PMapEngine == nullptr)
    {
        return nullptr;
    }

    auto* session = g_PMapEngine->networking().sessions().getSessionByCharId(charId);
    if (session == nullptr || !session->isBotSession || !session->PChar || session->PChar->loc.zone == nullptr)
    {
        return nullptr;
    }

    auto* PChar = session->PChar.get();

    // A transport (the Kazham airship): moved straight to its arrival point.
    if (const auto* t = findTransport(static_cast<uint16>(PChar->getZone()), zoneLineId))
    {
        const auto approach = transportApproach(PChar->loc.zone, *t);
        if (distance(PChar->loc.p, approach, true) > kZoneLineReachYalms)
        {
            ShowWarning("botutils::ZoneBotThroughLine: %s too far from transport %u (%.1fy)", PChar->getName(), zoneLineId,
                        distance(PChar->loc.p, approach, true));
            return nullptr;
        }
        const auto to      = t->to;
        const auto arrival = t->arrival;
        return TeleportBotCharacter(charId, static_cast<xi::ZoneId>(to), arrival.x, arrival.y, arrival.z, arrival.rotation);
    }

    auto* line  = PChar->loc.zone->GetZoneLine(zoneLineId);
    if (line == nullptr || !isBotUsableZoneLine(*line))
    {
        ShowWarning("botutils::ZoneBotThroughLine: zone line %u is not usable by bots in zone %u", zoneLineId, PChar->getZone());
        return nullptr;
    }

    if (distance(PChar->loc.p, line->originPos, true) > kZoneLineReachYalms)
    {
        ShowWarning("botutils::ZoneBotThroughLine: %s too far from zone line %u (%.1fy)", PChar->getName(), zoneLineId,
                    distance(PChar->loc.p, line->originPos, true));
        return nullptr;
    }

    // Copy what's needed before the teleport destroys PChar.
    const auto destinationZoneId = line->destinationZoneId;
    const auto arrival           = line->nextSpawnPosition();

    return TeleportBotCharacter(charId, destinationZoneId, arrival.x, arrival.y, arrival.z, arrival.rotation);
}

// ---- Zone wakefulness -------------------------------------------------------

namespace
{

// How the budget weighs each bot (see UpdateBotAwakeZones).
constexpr auto  kStallAfter         = 10min; // an Active bot with no movement or EXP for this long is "stalled"
constexpr float kStalledWeight      = 0.25f; // ...and counts for this much instead of 1
constexpr float kUrgentWeight       = 8.0f;  // a bot on a battlefield run counts as this many (BotActivity::Urgent)
constexpr auto  kMinHold            = 2min;  // once held, a zone keeps its slot at least this long (no thrashing)
constexpr float kWaitingPerMinute   = 0.5f;  // a zone kept waiting for a slot gains this much priority per minute
constexpr float kProgressMoveYalms  = 1.0f;  // movement that counts as progress between two updates

struct BotActivityState
{
    BotActivity       activity{ BotActivity::Unknown };
    uint32            wakeAt{ 0 };
    timer::time_point lastProgress{ timer::now() };
    position_t        lastPos{};
    bool              hasLastPos{ false };
};

std::unordered_map<uint32, BotActivityState>      g_botActivity;
std::unordered_set<uint16>                        g_heldZones;
std::unordered_map<uint16, timer::time_point>     g_heldSince;
std::unordered_map<uint16, timer::time_point>     g_waitingSince;
std::vector<BotAwakeZoneInfo>                     g_awakeSnapshot;

auto activityState(uint32 charId) -> BotActivityState&
{
    return g_botActivity[charId]; // default-constructs as Unknown
}

// How much one bot wants its zone awake right now.
auto botDemand(CCharEntity* PChar, timer::time_point now, uint32 unixNow) -> float
{
    auto& state = activityState(PChar->id);

    // Movement since the last update counts as progress (walking to a camp,
    // chasing prey, travelling); EXP gain is noted separately (NoteBotProgress).
    const auto& pos = PChar->loc.p;
    if (!state.hasLastPos || distance(state.lastPos, pos) >= kProgressMoveYalms)
    {
        state.lastPos      = pos;
        state.hasLastPos   = true;
        state.lastProgress = now;
    }

    // A party invite waiting: the zone has to tick for the AI to answer it.
    if (PChar->InvitePending.UniqueNo != 0)
    {
        return 1.0f;
    }

    switch (state.activity)
    {
        case BotActivity::Unknown:
            // Nothing reported yet (just spawned, or the AI lost its state):
            // the zone has to tick for the AI to decide, so it counts in full.
            return 1.0f;

        case BotActivity::Active:
            return now - state.lastProgress < kStallAfter ? 1.0f : kStalledWeight;

        case BotActivity::Resting:
            // Asleep until its next decision is due; then it needs one tick of
            // the zone to pick a new goal (after which it reports again).
            return state.wakeAt != 0 && unixNow >= state.wakeAt ? 1.0f : 0.0f;

        case BotActivity::Urgent:
            // On a battlefield run (worldbots_bcnm.lua): a party gathered at an
            // entrance, standing still, counted half each and lost its zone's
            // slot to busier camps - frozen there for 40 minutes. Recorded per
            // bot, so it carries into a zone that was asleep when it arrived.
            return kUrgentWeight;
    }

    return 0.0f;
}

} // namespace

void SetBotActivity(uint32 charId, BotActivity activity, uint32 wakeAt)
{
    auto& state = activityState(charId);
    if (state.activity != activity)
    {
        state.lastProgress = timer::now(); // a fresh start, not an instant stall
    }

    state.activity = activity;
    state.wakeAt   = activity == BotActivity::Resting ? wakeAt : 0;
}

void NoteBotProgress(uint32 charId)
{
    const auto it = g_botActivity.find(charId);
    if (it != g_botActivity.end())
    {
        it->second.lastProgress = timer::now();
    }
}

void ForgetBotActivity(uint32 charId)
{
    g_botActivity.erase(charId);
}

auto IsZoneHeldAwakeByBots(uint16 zoneId) -> bool
{
    return g_heldZones.contains(zoneId);
}

void UpdateBotAwakeZones()
{
    TracyZoneScoped;

    const auto   now     = timer::now();
    const uint32 unixNow = earth_time::timestamp();
    const auto   budget  = settings::get<uint32>("map.WORLDBOTS_MAX_AWAKE_ZONES");

    struct Candidate
    {
        CZone* zone;
        float  demand;
        float  priority;
    };

    std::vector<Candidate>        candidates;
    std::vector<BotAwakeZoneInfo> snapshot;

    zoneutils::ForEachZone(
        [&](CZone* PZone)
        {
            if (PZone == nullptr || !PZone->GetZoneEntities()->HasBotChars())
            {
                return;
            }

            float  demand = 0.0f;
            uint32 bots   = 0;
            PZone->ForEachChar(
                [&](CCharEntity* PChar)
                {
                    if (IsBotEntity(PChar))
                    {
                        ++bots;
                        demand += botDemand(PChar, now, unixNow);
                    }
                });

            const auto zoneId  = static_cast<uint16>(PZone->GetID());
            const bool players = PZone->HasAnyRealPlayers();

            snapshot.push_back({ zoneId, demand, bots, false, players });

            // Zones with real players are awake anyway and don't use the budget.
            if (players || demand <= 0.0f)
            {
                return;
            }

            float priority = demand;

            // Keep a recently granted slot (avoids zones flickering on and off).
            if (g_heldZones.contains(zoneId) && now - g_heldSince[zoneId] < kMinHold)
            {
                priority += 1000.0f;
            }

            // Zones left waiting creep up the list, so a crowded budget rotates
            // rather than starving small camps forever.
            if (const auto it = g_waitingSince.find(zoneId); it != g_waitingSince.end())
            {
                const auto waited = std::chrono::duration_cast<std::chrono::seconds>(now - it->second).count() / 60.0f;
                priority += waited * kWaitingPerMinute;
            }

            candidates.push_back({ PZone, demand, priority });
        });

    std::sort(candidates.begin(), candidates.end(),
              [](const Candidate& a, const Candidate& b)
              {
                  return a.priority > b.priority;
              });

    std::unordered_set<uint16> held;
    for (const auto& candidate : candidates)
    {
        const auto zoneId = static_cast<uint16>(candidate.zone->GetID());
        if (budget == 0 || held.size() < budget)
        {
            held.insert(zoneId);
            g_waitingSince.erase(zoneId);
            if (!g_heldZones.contains(zoneId))
            {
                g_heldSince[zoneId] = now;
            }
        }
        else if (!g_waitingSince.contains(zoneId))
        {
            g_waitingSince[zoneId] = now;
        }
    }

    // Forget waiting/held bookkeeping for zones that no longer want a slot.
    std::erase_if(g_waitingSince,
                  [&](const auto& entry)
                  {
                      return std::none_of(candidates.begin(), candidates.end(),
                                          [&](const Candidate& c)
                                          {
                                              return static_cast<uint16>(c.zone->GetID()) == entry.first;
                                          });
                  });
    std::erase_if(g_heldSince,
                  [&](const auto& entry)
                  {
                      return !held.contains(entry.first);
                  });

    g_heldZones = std::move(held);

    // Wake newly held zones. Zones that lost their slot fall asleep on their own
    // (CZone::ZoneServer's dormancy check asks IsZoneHeldAwakeByBots).
    for (const auto& candidate : candidates)
    {
        if (g_heldZones.contains(static_cast<uint16>(candidate.zone->GetID())))
        {
            candidate.zone->WakeIfSleeping();
        }
    }

    for (auto& info : snapshot)
    {
        info.held = g_heldZones.contains(info.zoneId);
    }
    g_awakeSnapshot = std::move(snapshot);
}

auto GetBotAwakeZones() -> std::vector<BotAwakeZoneInfo>
{
    return g_awakeSnapshot;
}

} // namespace botutils
