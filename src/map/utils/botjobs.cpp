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

#include "botjobs.h"

#include "botlog.h"
#include "botutils.h"

#include <format>

#include "common/database.h"
#include "common/logging.h"

#include "ai/ai_container.h"

#include "entities/char_entity.h"
#include "map_engine.h"
#include "merit.h"
#include "blue_spell.h"
#include "recast_container.h"
#include "spell.h"
#include "utils/blueutils.h"
#include "map_networking.h"
#include "map_session.h"
#include "map_session_container.h"
#include "packet_system.h"
#include "packets/basic.h"
#include "packets/c2s/0x100_myroom_job.h"
#include "packets/s2c/0x01b_job_info.h"
#include "utils/charutils.h"

namespace botutils
{

namespace
{

constexpr float kMogHouseReachYalms = 12.0f; // how close to a Mog House entrance counts as "at home"

auto liveBot(uint32 charId) -> CCharEntity*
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

    return session->PChar.get();
}

auto atMogHouse(CCharEntity* PChar) -> bool
{
    for (const auto& spot : GetBotSocialSpots(PChar->loc.zone->GetID()))
    {
        if (spot.kind == "mog" && distance(PChar->loc.p, spot.pos) <= kMogHouseReachYalms)
        {
            return true;
        }
    }

    return false;
}

} // namespace

auto GetBotJobInfo(uint32 charId) -> std::optional<BotJobInfo>
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr)
    {
        return std::nullopt;
    }

    BotJobInfo info;
    info.mainJob        = static_cast<uint8>(PChar->GetMJob());
    info.subJob         = static_cast<uint8>(PChar->GetSJob());
    info.subjobUnlocked = (PChar->jobs.unlocked & 1) != 0;

    for (uint8 job = 1; job < MAX_JOBTYPE && job < info.levels.size(); ++job)
    {
        info.levels[job]   = PChar->jobs.job[job];
        info.unlocked[job] = (PChar->jobs.unlocked & (1 << job)) != 0;
    }

    return info;
}

auto GetBotMerits(uint32 charId) -> std::optional<BotMeritInfo>
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr || PChar->PMeritPoints == nullptr)
    {
        return std::nullopt;
    }

    auto*        PMerits = PChar->PMeritPoints.get();
    BotMeritInfo info;
    info.points = PMerits->GetMeritPoints();
    info.limit  = PMerits->GetLimitPoints();

    for (uint16 index = 0; index < kMeritPacketSlots; ++index)
    {
        const auto* PMerit = PMerits->GetMeritByIndex(index);
        if (PMerit == nullptr || PMerit->id == 0)
        {
            continue;
        }

        const auto merit = static_cast<xi::Merit>(PMerit->id);
        info.merits.push_back({
            .id           = PMerit->id,
            .category     = static_cast<uint16>(PMerit->id & 0xFFC0),
            .count        = PMerit->count,
            .upgrade      = PMerit->upgrade,
            .next         = PMerit->next,
            .jobs         = PMerit->jobs,
            .value        = PMerit->value,
            .categoryUsed = PMerits->GetMeritCountInSameCategory(merit),
            .categoryMax  = PMerits->GetCategoryMaxUpgrades(merit),
        });
    }

    return info;
}

auto GetBotBlueSpells(uint32 charId) -> std::optional<BotBlueInfo>
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr || (PChar->GetMJob() != xi::Job::BLU && PChar->GetSJob() != xi::Job::BLU))
    {
        return std::nullopt;
    }

    BotBlueInfo info;
    info.slots  = blueutils::GetTotalSlots(PChar);
    info.points = blueutils::GetTotalBlueMagicPoints(PChar);

    // Blue spells are ids 0x200 (512) and up.
    for (uint16 id = 0x200; id < 0x400; ++id)
    {
        if (!PChar->m_SpellList[id])
        {
            continue;
        }

        auto* PSpell = dynamic_cast<CBlueSpell*>(spell::GetSpell(static_cast<SpellID>(id)));
        if (PSpell == nullptr)
        {
            continue;
        }

        info.learned.push_back({ id, PSpell->getJob(xi::Job::BLU), PSpell->getSetPoints(), blueutils::IsSpellSet(PChar, PSpell) });
    }

    return info;
}

auto SetBotBlueSpells(uint32 charId, const std::vector<uint16>& spellIds) -> uint8
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr || PChar->isDead() || PChar->PAI->IsEngaged() ||
        (PChar->GetMJob() != xi::Job::BLU && PChar->GetSJob() != xi::Job::BLU))
    {
        return 0;
    }

    // Clear the current set (each slot's modifiers come off with it).
    for (uint8 slot = 0; slot < 20; ++slot)
    {
        if (PChar->m_SetBlueSpells[slot] != 0)
        {
            auto* POld = dynamic_cast<CBlueSpell*>(spell::GetSpell(static_cast<SpellID>(PChar->m_SetBlueSpells[slot] + 0x200)));
            if (POld != nullptr)
            {
                blueutils::SetBlueSpell(PChar, POld, slot, false);
            }
        }
    }

    const uint8 mLevel = PChar->m_LevelRestriction != 0 && PChar->m_LevelRestriction < PChar->GetMLevel() ? PChar->m_LevelRestriction : PChar->GetMLevel();
    const uint8 sLevel = mLevel / 2;
    const uint8 slots  = blueutils::GetTotalSlots(PChar);

    uint8 slot = 0;
    for (const uint16 id : spellIds)
    {
        if (slot >= slots)
        {
            break;
        }

        auto* PSpell = dynamic_cast<CBlueSpell*>(spell::GetSpell(static_cast<SpellID>(id)));
        if (PSpell == nullptr || !PChar->m_SpellList[id] ||
            (mLevel < PSpell->getJob(PChar->GetMJob()) && sLevel < PSpell->getJob(PChar->GetSJob())))
        {
            continue;
        }

        blueutils::SetBlueSpell(PChar, PSpell, slot, true);
        if (PChar->m_SetBlueSpells[slot] != 0)
        {
            ++slot;
        }
    }

    blueutils::SaveSetSpells(PChar);
    charutils::BuildingCharTraitsTable(PChar);
    PChar->UpdateHealth();

    // As the menu: changing the set puts every set spell on a 60s recast.
    for (uint8 i = 0; i < 20; ++i)
    {
        if (PChar->m_SetBlueSpells[i] != 0)
        {
            PChar->PRecastContainer->Add(RECAST_MAGIC, static_cast<Recast>(PChar->m_SetBlueSpells[i] + 0x200), 60s);
        }
    }

    return slot;
}

auto RaiseBotMerit(uint32 charId, uint16 meritId) -> bool
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr || PChar->PMeritPoints == nullptr || PChar->isDead())
    {
        return false;
    }

    const auto merit = static_cast<xi::Merit>(meritId);
    if (!PChar->PMeritPoints->IsMeritExist(merit))
    {
        return false;
    }

    const auto* PMerit = PChar->PMeritPoints->GetMerit(merit);
    const auto  before = PMerit->count;
    // Bots aren't held to the category caps: in time they max every merit,
    // so an early pick is never a wrong one (worldbots_merits.lua orders them).
    PChar->PMeritPoints->RaiseMerit(merit, true);
    if (PMerit->count == before)
    {
        return false; // too dear, or at the merit's own cap
    }

    // As the merit menu (0x0be_merits.cpp), less the client packets.
    charutils::SaveCharExp(PChar, PChar->GetMJob());
    PChar->PMeritPoints->SaveMeritPoints(PChar->id);

    charutils::BuildingCharSkillsTable(PChar);
    charutils::CalculateStats(PChar);
    charutils::CheckValidEquipment(PChar);
    charutils::BuildingCharAbilityTable(PChar);
    charutils::BuildingCharTraitsTable(PChar);
    PChar->UpdateHealth();

    return true;
}

auto UnlockBotJob(uint32 charId, uint8 job) -> bool
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr || job >= MAX_JOBTYPE)
    {
        return false;
    }

    PChar->jobs.unlocked |= (1 << job);

    // Mirrors CLuaBaseEntity::unlockJob: an unlocked job starts at level 1
    // (unlocking subjobs touches WAR's row, as the original does).
    const uint8 levelJob = job == 0 ? static_cast<uint8>(xi::Job::WAR) : job;
    if (PChar->jobs.job[levelJob] == 0)
    {
        PChar->jobs.job[levelJob] = 1;
    }

    charutils::SaveCharJob(PChar, static_cast<xi::Job>(levelJob));
    PChar->pushPacket<GP_SERV_COMMAND_JOB_INFO>(PChar);

    if (job == 0)
    {
        LogBotEvent(charId, BotLogLevel::Milestone, "job", "unlocked_subjob", std::format("{} can now use support jobs", PChar->getName()));
    }
    else
    {
        LogBotEvent(charId, BotLogLevel::Milestone, "job", "unlocked_job", std::format("{} unlocked the {} job", PChar->getName(), JobFullName(job)),
                    std::format(R"({{"job":{}}})", job));
    }

    return true;
}

auto ChangeBotJobs(uint32 charId, uint8 mainJob, uint8 subJob) -> bool
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr || PChar->isDead() || PChar->PAI->IsEngaged() || !atMogHouse(PChar))
    {
        return false;
    }

    auto* session = PChar->PSession;

    // The handler only accepts job changes in a Mog House (or a zone with a
    // moogle). A bot can't go inside, so standing at the entrance counts: it
    // is treated as in its Mog House just for this one packet.
    const auto savedMogHouse = PChar->m_moghouseID;
    PChar->m_moghouseID      = PChar->id;

    CBasicPacket packet;
    packet.setType(static_cast<uint16>(GP_CLI_COMMAND_MYROOM_JOB::packetId));
    packet.setSize(sizeof(GP_CLI_COMMAND_MYROOM_JOB));
    packet.setSequence(0);
    packet.as<GP_CLI_COMMAND_MYROOM_JOB>()->MainJobIndex    = mainJob;
    packet.as<GP_CLI_COMMAND_MYROOM_JOB>()->SupportJobIndex = subJob;

    const auto beforeMain = PChar->GetMJob();
    const auto beforeSub  = PChar->GetSJob();

    g_PMapEngine->networking().packetSystem().dispatch(packet.getType(), session, PChar, packet);

    PChar->m_moghouseID = savedMogHouse;

    const bool changed = PChar->GetMJob() != beforeMain || PChar->GetSJob() != beforeSub;
    if (changed)
    {
        const auto main = static_cast<uint8>(PChar->GetMJob());
        const auto sub  = static_cast<uint8>(PChar->GetSJob());
        LogBotEvent(charId, BotLogLevel::Milestone, "job", "changed_job",
                    sub != 0 ? std::format("{} changed jobs to {} {} / {} {}", PChar->getName(), JobFullName(main), PChar->GetMLevel(), JobFullName(sub), PChar->GetSLevel())
                             : std::format("{} changed jobs to {} {}", PChar->getName(), JobFullName(main), PChar->GetMLevel()),
                    std::format(R"({{"main":{},"main_level":{},"sub":{},"sub_level":{}}})", main, PChar->GetMLevel(), sub, PChar->GetSLevel()));
    }

    return changed;
}

auto GetBotCareerJob(uint32 charId) -> uint8
{
    const auto rset = db::preparedStmt("SELECT career_job FROM world_bots WHERE charid = ?", charId);
    FOR_DB_SINGLE_RESULT(rset)
    {
        return rset->get<uint8>("career_job");
    }

    return 0;
}

void SetBotCareerJob(uint32 charId, uint8 job)
{
    db::preparedStmt("UPDATE world_bots SET career_job = ? WHERE charid = ?", job, charId);
}

} // namespace botutils
