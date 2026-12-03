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

#include <cstring>

#include "battlefield.h"
#include "battlefield_handler.h"

#include "entities/battle_entity.h"
#include "entities/char_entity.h"

#include "lua/luautils.h"

#include "status_effect_container.h"

#include "zone.h"

CBattlefieldHandler::CBattlefieldHandler(CZone* PZone)
: m_PZone(PZone)
, m_MaxBattlefields(luautils::OnBattlefieldHandlerInitialize(PZone))
{
}

CBattlefieldHandler::~CBattlefieldHandler() = default;

void CBattlefieldHandler::HandleBattlefields(timer::time_point tick)
{
    TracyZoneScoped;

    for (auto& [area, PBattlefield] : m_Battlefields)
    {
        if (!PBattlefield->CanCleanup())
        {
            PBattlefield->onTick(tick);
        }
    }

    for (auto it = m_Battlefields.begin(); it != m_Battlefields.end();)
    {
        auto* PBattlefield = it->second.get();
        if (PBattlefield->CanCleanup())
        {
            if (PBattlefield->Cleanup(tick, false))
            {
                ShowDebug("[CBattlefieldHandler]HandleBattlefields cleaned up Battlefield %s", PBattlefield->GetName().c_str());
                it = m_Battlefields.erase(it);
                continue;
            }
        }

        ++it;
    }

    for (auto iter = m_orphanedPlayers.begin(); iter != m_orphanedPlayers.end();)
    {
        if (tick < (*iter).second)
        {
            ++iter;
            continue;
        }

        auto* PChar = m_PZone->GetCharByID((*iter).first);
        if (PChar)
        {
            luautils::OnBattlefieldKick(PChar);
            PChar->StatusEffectContainer->DelStatusEffectsByFlag(xi::StatusEffectFlag::Confrontation, EffectNotice::Silent);
            m_PZone->updateCharLevelRestriction(PChar);
        }
        iter = m_orphanedPlayers.erase(iter);
    }
}

bool CBattlefieldHandler::AllowsPerBcnmArenas() const
{
    // Battlefield arenas share physical room coordinates (areas 1..3) across
    // different BCNMs in the same zone, so allowing multiple BCNM IDs to occupy
    // the same area spawns two fights on top of each other in the same room.
    // Enforce strictly one active battlefield per physical arena slot.
    return false;
}

uint16 CBattlefieldHandler::ConflictGroup(uint16 bcnmId) const
{
    if (!AllowsPerBcnmArenas())
    {
        return 0;
    }

    // Fights that share static mob IDs in the same zone share a conflict group.
    switch (bcnmId)
    {
        case 5:
        case 6:
        case 7:
            return 5; // Horlais Peak: Shattering Stars (Maat)
        case 70:
        case 71:
        case 72:
            return 70; // Waughroon Shrine: Shattering Stars (Maat)
        case 101:
        case 102:
        case 103:
            return 101; // Balga's Dais: Shattering Stars (Maat)
        case 194:
        case 195:
        case 196:
            return 194; // Chamber of Oracles: Shattering Stars (Maat)
        case 517:
        case 518:
        case 519:
            return 517; // Qu'Bia Arena: Shattering Stars (Maat)
        case 677:
        case 678:
            return 677; // Boneyard Gully: Tango with a Tracker / Requiem of Sin (Shikarees)
        default:
            return bcnmId;
    }
}

uint32 CBattlefieldHandler::SlotKey(uint16 bcnmId, uint8 area) const
{
    return (static_cast<uint32>(ConflictGroup(bcnmId)) << 8) | static_cast<uint32>(area);
}

size_t CBattlefieldHandler::CountInGroup(uint16 bcnmId) const
{
    if (!AllowsPerBcnmArenas())
    {
        return m_Battlefields.size();
    }

    const uint16 group = ConflictGroup(bcnmId);
    size_t       count = 0;
    for (const auto& [key, battlefield] : m_Battlefields)
    {
        if (static_cast<uint16>(key >> 8) == group)
        {
            ++count;
        }
    }
    return count;
}

uint8 CBattlefieldHandler::LoadBattlefield(CCharEntity* PChar, const BattlefieldRegistration& registration)
{
    TracyZoneScoped;

    if (PChar->PBattlefield != nullptr || registration.area == 0 || registration.area > m_MaxBattlefields)
    {
        return BATTLEFIELD_RETURN_CODE_WAIT;
    }

    if (registration.id == 0xFFFF)
    {
        if (!AllowsPerBcnmArenas())
        {
            if (m_Battlefields.size() >= m_MaxBattlefields)
            {
                return BATTLEFIELD_RETURN_CODE_WAIT;
            }
            if (m_Battlefields.contains(SlotKey(0, registration.area)))
            {
                return BATTLEFIELD_RETURN_CODE_INCREMENT_REQUEST;
            }
        }
        // made it this far so looks like there's a free battlefield
        return BATTLEFIELD_RETURN_CODE_CUTSCENE;
    }

    if (CountInGroup(registration.id) >= m_MaxBattlefields)
    {
        return BATTLEFIELD_RETURN_CODE_WAIT;
    }

    const uint32 slotKey = SlotKey(registration.id, registration.area);
    if (m_Battlefields.contains(slotKey))
    {
        return BATTLEFIELD_RETURN_CODE_INCREMENT_REQUEST;
    }

    auto battlefield = std::make_unique<CBattlefield>(registration.id, m_PZone, registration.area, PChar);

    const auto rset = db::preparedStmt("SELECT name, fastestName, fastestTime, fastestPartySize "
                                       "FROM bcnm_records "
                                       "WHERE bcnmId = ?",
                                       registration.id);

    if (!rset || rset->rowsCount() == 0 || !rset->next())
    {
        ShowError("Cannot load battlefield : %u ", registration.id);
        return BATTLEFIELD_RETURN_CODE_REQS_NOT_MET;
    }

    const auto name            = rset->get<std::string>("name");
    const auto recordholder    = rset->get<std::string>("fastestName");
    const auto recordtime      = std::chrono::seconds(rset->get<uint32>("fastestTime"));
    const auto recordPartySize = rset->get<size_t>("fastestPartySize");

    battlefield->SetName(name);
    battlefield->SetRecord(recordholder, recordtime, recordPartySize);
    battlefield->SetTimeLimit(registration.timeLimit);
    battlefield->SetLevelCap(registration.levelCap);
    battlefield->SetMaxParticipants(registration.maxPlayers);
    battlefield->SetRuleMask(registration.rules);
    battlefield->m_isMission = registration.isMission;
    battlefield->m_showTimer = registration.showTimer;

    m_Battlefields.insert(std::make_pair(slotKey, std::move(battlefield)));
    auto* PBattlefield = m_Battlefields[slotKey].get();

    if (!PChar->StatusEffectContainer->GetStatusEffect(xi::StatusEffect::Battlefield))
    {
        PChar->StatusEffectContainer->AddStatusEffectSilent(
            xi::StatusEffect::Battlefield, static_cast<uint16>(xi::StatusEffect::Battlefield), PBattlefield->GetID(), 0s, 0s, PChar->id, PBattlefield->GetArea());
    }

    luautils::OnBattlefieldRegister(PChar, PBattlefield);
    luautils::OnBattlefieldInitialize(PBattlefield);
    PBattlefield->InsertEntity(PChar, true);

    return BATTLEFIELD_RETURN_CODE_CUTSCENE;
}

CBattlefield* CBattlefieldHandler::GetBattlefield(CBaseEntity* PEntity, bool checkRegistered)
{
    auto* entity = dynamic_cast<CBattleEntity*>(PEntity);

    if (checkRegistered && entity && entity->objtype == TYPE_PC)
    {
        for (auto& [area, battlefield] : m_Battlefields)
        {
            if (battlefield->IsRegistered(static_cast<CCharEntity*>(entity)))
            {
                return battlefield.get();
            }
        }
        return nullptr;
    }

    for (auto& [area, battlefield] : m_Battlefields)
    {
        if (battlefield->GetEntity(entity))
        {
            return battlefield.get();
        }
    }
    return nullptr;
}

CBattlefield* CBattlefieldHandler::GetBattlefieldByArea(uint8 area, uint16 bcnmId) const
{
    if (bcnmId != 0 || !AllowsPerBcnmArenas())
    {
        const auto it = m_Battlefields.find(SlotKey(bcnmId, area));
        if (it != m_Battlefields.end())
        {
            return it->second.get();
        }
    }

    for (const auto& [key, battlefield] : m_Battlefields)
    {
        if (battlefield->GetArea() == area && (bcnmId == 0 || battlefield->GetID() == bcnmId))
        {
            return battlefield.get();
        }
    }
    return nullptr;
}

CBattlefield* CBattlefieldHandler::GetBattlefieldByInitiator(uint32 charID)
{
    for (auto& [area, battlefield] : m_Battlefields)
    {
        if (battlefield->GetInitiator().id == charID)
        {
            return battlefield.get();
        }
    }
    return nullptr;
}

uint8 CBattlefieldHandler::RegisterBattlefield(CCharEntity* PChar, const BattlefieldRegistration& registration)
{
    if (PChar->PBattlefield)
    {
        ShowDebug("%s tried to enter another battlefield", PChar->getName());
        return BATTLEFIELD_RETURN_CODE_WAIT;
    }
    // attempt to add to an existing battlefield
    auto* PBattlefield = GetBattlefield(PChar, true);

    // Could not find this character registered, try find by id and initiator
    if (!PBattlefield)
    {
        for (const auto& [area, battlefield] : m_Battlefields)
        {
            if (battlefield->GetInitiator().id == registration.initiator && battlefield->GetID() == registration.id)
            {
                PBattlefield = battlefield.get();
                break;
            }
        }
        // If the player has no Registered Battlefield...
        if (!PBattlefield)
        {
            // ...but they do have the BCNM Status Effect somehow (This should not happen, but keeping to be safe)
            if (PChar->StatusEffectContainer->HasStatusEffect(xi::StatusEffect::Battlefield))
            {
                // Do not allow them to attain a new registration
                return BATTLEFIELD_RETURN_CODE_REQS_NOT_MET;
            }
            // ...but they did have the flag to enter an existing one
            if (PChar->GetLocalVar("[BCNM]EnterExisting") == 1)
            {
                // Reset the flag, and do not allow them to attain a new registration
                PChar->SetLocalVar("[BCNM]EnterExisting", 0);
                return BATTLEFIELD_RETURN_CODE_REQS_NOT_MET;
            }
        }
    }
    // If they have a Registered Battlefield -AND- they have the Battlefield Status Effect
    if (PBattlefield && PChar->StatusEffectContainer->HasStatusEffect(xi::StatusEffect::Battlefield))
    {
        // Reset their progress var to 0 and proceed to attempt to enter them into the BCNM
        PChar->SetLocalVar("[BCNM]EnterExisting", 0);
        if (!PBattlefield->CheckInProgress())
        {
            // players haven't started fighting yet, try entering
            if (registration.area != PBattlefield->GetArea())
            {
                return BATTLEFIELD_RETURN_CODE_INCREMENT_REQUEST;
            }

            return PBattlefield->InsertEntity(PChar, false) ? BATTLEFIELD_RETURN_CODE_CUTSCENE : BATTLEFIELD_RETURN_CODE_BATTLEFIELD_FULL;
        }
        else
        {
            // todo: probably clear registered chars
            // can't enter, mobs been slapped
            return BATTLEFIELD_RETURN_CODE_LOCKED;
        }
    }
    return LoadBattlefield(PChar, registration);
}

bool CBattlefieldHandler::RemoveFromBattlefield(CBaseEntity* PEntity, CBattlefield* PBattlefield, uint8 leavecode)
{
    PBattlefield = PBattlefield ? PBattlefield : GetBattlefield(PEntity);
    return PBattlefield ? PBattlefield->RemoveEntity(PEntity, leavecode) : false;
}

bool CBattlefieldHandler::IsRegistered(CCharEntity* PChar)
{
    for (const auto& [area, battlefield] : m_Battlefields)
    {
        if (battlefield->IsRegistered(PChar))
        {
            return true;
        }
    }
    return false;
}

bool CBattlefieldHandler::ReachedMaxCapacity(int battlefieldId) const
{
    if (AllowsPerBcnmArenas())
    {
        if (battlefieldId >= 0)
        {
            return CountInGroup(static_cast<uint16>(battlefieldId)) >= static_cast<size_t>(m_MaxBattlefields);
        }
        return false;
    }

    // are all areas full
    if (m_Battlefields.size() >= (size_t)m_MaxBattlefields)
    {
        return true;
    }

    // NOTE: If allowedAreas is used for a BCNM, this check will return true, but instead
    // the player will be rejected from the instance in the 32000 event update.  This is intentional
    // at this time.

    // we have a free battlefield
    return false;
}

uint8 CBattlefieldHandler::MaxBattlefieldAreas() const
{
    return m_MaxBattlefields;
}

void CBattlefieldHandler::addOrphanedPlayer(CCharEntity* PChar)
{
    auto orphan = std::make_pair(PChar->id, timer::now() + 5s);
    m_orphanedPlayers.emplace_back(orphan);
}
