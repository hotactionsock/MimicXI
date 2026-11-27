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

#include "botparty.h"

#include "botlog.h"
#include "botutils.h"

#include "common/database.h"
#include "common/settings.h"

#include "common/logging.h"

#include "ai/ai_container.h"
#include "entities/char_entity.h"
#include "map_engine.h"
#include "map_networking.h"
#include "map_session.h"
#include "map_session_container.h"
#include "packet_system.h"
#include "packets/basic.h"
#include "packets/c2s/0x074_group_solicit_res.h"
#include "alliance.h"
#include "party.h"
#include "status_effect.h"
#include "status_effect_container.h"
#include "utils/charutils.h"
#include "enums/item_lockflg.h"
#include "item_container.h"
#include "items/item_linkshell.h"
#include "items/transactions/item_claim.h"
#include "linkshell.h"
#include "packets/char_status.h"
#include "packets/s2c/0x01d_item_same.h"
#include "packets/s2c/0x01f_item_list.h"
#include "packets/s2c/0x020_item_attr.h"
#include "packets/s2c/0x0e0_group_comlink.h"
#include "utils/itemutils.h"

#include <array>
#include <format>
#include "zone.h"

namespace botutils
{

namespace
{

constexpr std::size_t kMaxPartySize = 6;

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

} // namespace

auto FormBotParty(uint32 leaderId, const std::vector<uint32>& memberIds) -> uint8
{
    auto* PLeader = liveBot(leaderId);
    if (PLeader == nullptr || PLeader->isDead())
    {
        return 0;
    }

    if (PLeader->PParty == nullptr)
    {
        // A stale row from a party that broke up without it (rows are deleted
        // only for the members a party holds in memory) makes the new party's
        // INSERT fail - one row per character - and the next zone-in reloads
        // the old party from it. (Windrunner, recruited for Royal Succession,
        // fell back into his old two-man party at the first zone line.)
        db::preparedStmt("DELETE FROM accounts_parties WHERE charid = ?", PLeader->id);
        PLeader->PParty = new CParty(PLeader);
    }
    else if (PLeader->PParty->GetLeader() != PLeader)
    {
        return 0; // only a leader brings people in, as with invites
    }

    uint8 added = 0;
    for (const auto memberId : memberIds)
    {
        auto* PMember = liveBot(memberId);
        if (PMember == nullptr || PMember == PLeader || PMember->PParty != nullptr || PMember->isDead())
        {
            continue;
        }

        if (PLeader->PParty->members.size() >= kMaxPartySize)
        {
            break;
        }

        db::preparedStmt("DELETE FROM accounts_parties WHERE charid = ?", PMember->id); // (as above)
        PLeader->PParty->AddMember(PMember);
        if (PMember->PParty == PLeader->PParty)
        {
            ++added;
        }
    }

    // A party of one (everyone else was skipped) isn't a party.
    if (PLeader->PParty != nullptr && PLeader->PParty->HasOnlyOneMember())
    {
        PLeader->PParty->DisbandParty(false);
    }

    return added;
}

void LeaveBotParty(uint32 charId)
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr)
    {
        return;
    }

    if (PChar->PParty != nullptr)
    {
        PChar->PParty->RemoveMember(PChar);
    }

    // Out of every party, stored ones too: a leader's leaving can disband a
    // party whose rows for members not loaded are left behind, and its own
    // row with them (see FormBotParty).
    if (PChar->PParty == nullptr)
    {
        db::preparedStmt("DELETE FROM accounts_parties WHERE charid = ?", PChar->id);
    }
}

// ---- Alliances (endgame: HNMs, Dynamis) ---------------------------------------

// Joins the parties led by otherLeaderIds to leaderId's party as an alliance
// (up to three parties), as accepting an alliance invite does (0x074
// group_solicit_res). Every leader must lead a party of its own already
// (FormBotParty first). Returns how many parties joined it (0 = none).
auto FormBotAlliance(uint32 leaderId, const std::vector<uint32>& otherLeaderIds) -> uint8
{
    auto* PLeader = liveBot(leaderId);
    if (PLeader == nullptr || PLeader->PParty == nullptr || PLeader->PParty->GetLeader() != PLeader || PLeader->PParty->HasTrusts())
    {
        return 0;
    }

    auto* PAlliance = PLeader->PParty->m_PAlliance;
    if (PAlliance != nullptr && PAlliance->getMainParty() != PLeader->PParty)
    {
        return 0; // in someone else's alliance - only its leader brings parties in
    }

    uint8 added = 0;
    for (const auto otherId : otherLeaderIds)
    {
        auto* POther = liveBot(otherId);
        if (POther == nullptr || POther == PLeader || POther->PParty == nullptr || POther->PParty->GetLeader() != POther ||
            POther->PParty->m_PAlliance != nullptr || POther->PParty->HasTrusts())
        {
            continue;
        }

        if (PAlliance == nullptr)
        {
            PAlliance = new CAlliance(PLeader);
            PLeader->PParty->m_PAlliance = PAlliance;
        }

        if (PAlliance->isFull())
        {
            break;
        }

        PAlliance->addParty(POther->PParty);
        if (POther->PParty->m_PAlliance == PAlliance)
        {
            ++added;
        }
    }

    return added;
}

// Takes the bot's party out of its alliance (a leader's call); the alliance
// leader's leaving dissolves it. Members stay in their own parties.
void LeaveBotAlliance(uint32 charId)
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr || PChar->PParty == nullptr || PChar->PParty->m_PAlliance == nullptr)
    {
        return;
    }

    auto* PAlliance = PChar->PParty->m_PAlliance;
    if (PAlliance->getMainParty() == PChar->PParty || PAlliance->partyList.size() <= 2)
    {
        PAlliance->dissolveAlliance(false);
    }
    else
    {
        PAlliance->removeParty(PChar->PParty);
    }
}

// The leaders of every party in the bot's alliance, its own first (empty: no alliance).
auto GetBotAlliance(uint32 charId) -> std::vector<uint32>
{
    std::vector<uint32> leaders;
    auto*               PChar = liveBot(charId);
    if (PChar == nullptr || PChar->PParty == nullptr || PChar->PParty->m_PAlliance == nullptr)
    {
        return leaders;
    }

    auto* PAlliance = PChar->PParty->m_PAlliance;
    if (auto* PMain = PAlliance->getMainParty(); PMain && PMain->GetLeader())
    {
        leaders.push_back(PMain->GetLeader()->id);
    }
    for (auto* PParty : PAlliance->partyList)
    {
        if (PParty && PParty->GetLeader() && PParty != PAlliance->getMainParty())
        {
            leaders.push_back(PParty->GetLeader()->id);
        }
    }

    return leaders;
}

auto GetBotParty(uint32 charId) -> std::optional<std::vector<BotPartyMember>>
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr || PChar->PParty == nullptr)
    {
        return std::nullopt;
    }

    std::vector<BotPartyMember> result;
    auto*                       PLeader = PChar->PParty->GetLeader();

    for (auto* PEntity : PChar->PParty->members)
    {
        auto* PMember = dynamic_cast<CCharEntity*>(PEntity);
        if (PMember == nullptr || PMember->loc.zone == nullptr)
        {
            continue;
        }

        auto* PTarget = PMember->GetBattleTarget();

        BotPartyMember member{};
        member.charId   = PMember->id;
        member.isBot    = IsBotEntity(PMember);
        member.isLeader = PMember == PLeader;
        member.mainJob  = static_cast<uint8>(PMember->GetMJob());
        member.subJob   = static_cast<uint8>(PMember->GetSJob());
        member.level    = PMember->GetMLevel();
        member.hpp      = PMember->GetHPP();
        member.mpp      = PMember->GetMaxMP() > 0 ? static_cast<uint8>(PMember->health.mp * 100 / PMember->GetMaxMP()) : 0;
        member.tp       = static_cast<uint16>(PMember->health.tp);
        member.zoneId   = static_cast<uint16>(PMember->getZone());
        member.pos      = PMember->loc.p;
        member.dead     = PMember->isDead();
        member.engaged  = PMember->PAI->IsEngaged();
        member.targetId = PTarget ? PTarget->id : 0;
        result.push_back(member);
    }

    return result;
}

// ---- Hired by players --------------------------------------------------------

namespace
{

auto partyHasRealPlayer(CParty* PParty) -> bool
{
    for (auto* PMember : PParty->members)
    {
        if (auto* PChar = dynamic_cast<CCharEntity*>(PMember); PChar && !IsBotEntity(PChar))
        {
            return true;
        }
    }

    return false;
}

} // namespace

void FreeBotForPlayerInvite(CCharEntity* PInvitee)
{
    if (PInvitee == nullptr || !IsBotEntity(PInvitee) || PInvitee->PParty == nullptr || partyHasRealPlayer(PInvitee->PParty))
    {
        return;
    }

    LogBotEvent(PInvitee->id, BotLogLevel::Notable, "party", "left_for_player",
                std::format("{} left their party to answer a player's invite", PInvitee->getName()));
    PInvitee->PParty->RemoveMember(PInvitee);
}

auto GetBotPendingInvite(uint32 charId) -> BotInvite
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr || PChar->InvitePending.UniqueNo == 0)
    {
        return {};
    }

    BotInvite invite;
    invite.inviterId    = PChar->InvitePending.UniqueNo;
    invite.inviterIsBot = IsBotCharacter(invite.inviterId);
    return invite;
}

auto AnswerBotInvite(uint32 charId, bool accept) -> bool
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr || PChar->InvitePending.UniqueNo == 0)
    {
        return false;
    }

    CBasicPacket packet;
    packet.setType(static_cast<uint16>(GP_CLI_COMMAND_GROUP_SOLICIT_RES::packetId));
    packet.setSize(sizeof(GP_CLI_COMMAND_GROUP_SOLICIT_RES));
    packet.setSequence(0);
    packet.as<GP_CLI_COMMAND_GROUP_SOLICIT_RES>()->Res =
        static_cast<uint8_t>(accept ? GP_CLI_COMMAND_GROUP_SOLICIT_RES_RES::Accept : GP_CLI_COMMAND_GROUP_SOLICIT_RES_RES::Decline);

    g_PMapEngine->networking().packetSystem().dispatch(packet.getType(), PChar->PSession, PChar, packet);

    // The handler clears the invite; make sure a stale one can't block future invites.
    PChar->InvitePending.clean();
    return PChar->PParty != nullptr;
}

void SetBotLevelSync(uint32 charId, uint8 level)
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr)
    {
        return;
    }

    // Our cap is a Level Restriction with subPower 7 (an unused marker), so a
    // restriction from content (an instance, a BCNM) is never touched.
    constexpr uint16 kBotSyncMarker = 7;

    auto* PEffect = PChar->StatusEffectContainer->GetStatusEffect(xi::StatusEffect::LevelRestriction);
    // (Restrictions put on before the marker went into subPower carry it in
    // subID instead - ours too, so they can still be raised or lifted.)
    if (PEffect != nullptr && PEffect->GetSubPower() != kBotSyncMarker && PEffect->GetSubID() != kBotSyncMarker)
    {
        return; // someone else's restriction is in charge
    }

    if (PEffect != nullptr && (level == 0 || PEffect->GetPower() != level))
    {
        PChar->StatusEffectContainer->DelStatusEffectSilent(xi::StatusEffect::LevelRestriction);
        PEffect = nullptr;
    }

    if (level != 0 && PEffect == nullptr)
    {
        PChar->StatusEffectContainer->AddStatusEffect(xi::StatusEffect::LevelRestriction, static_cast<uint16>(xi::StatusEffect::LevelRestriction), level,
                                                      0s, 0s, 0, kBotSyncMarker); // subID 0, subPower = our marker
    }
}

auto GetBotTrueLevel(uint32 charId) -> uint8
{
    auto* PChar = liveBot(charId);
    return PChar ? PChar->jobs.job[static_cast<uint8>(PChar->GetMJob())] : 0;
}

void SetBotSeekingParty(uint32 charId, bool seeking, const std::string& comment)
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr)
    {
        return;
    }

    // Same changes the client's /invite toggle (GP_CLI_COMMAND_CONFIG) and
    // /seacom (GP_CLI_COMMAND_SET_USERMSG) make.
    constexpr uint8 kSeekPartyComment = 0x11; // EXP party: seeking party

    const uint8       type    = seeking ? kSeekPartyComment : 0;
    const std::string message = seeking ? comment.substr(0, 120) : std::string();

    if (PChar->playerConfig.InviteFlg != seeking)
    {
        PChar->playerConfig.InviteFlg = seeking;
        PChar->updatemask |= UPDATE_HP;
        charutils::SavePlayerSettings(PChar);
    }

    if (PChar->search.messagetype != type || PChar->search.message != message)
    {
        if (db::preparedStmt("UPDATE accounts_sessions SET seacom_type = ?, seacom_message = ? WHERE charid = ? LIMIT 1", type, message, PChar->id))
        {
            PChar->search.message     = message;
            PChar->search.messagetype = type;
        }
    }
}

// ---- linkshells (worldbots_linkshell.lua) ----
//
// Bot linkshells are real ones: registered in the linkshells table, the
// leader holding the Linkshell (item 513) and the members Linkpearls (515),
// worn in the Linkshell 1 slot so the name and colour show in game - as a
// player's do (packets/c2s/0x0c4_group_comlink_active.cpp; CLuaBaseEntity::
// addLinkpearl, which wears its pearl in slot 2).

namespace
{

constexpr uint16 kItemLinkshell = 513;
constexpr uint16 kItemLinkpearl = 515;

// Linkshell slots: 1 (Linkshell 1 - its name shows over the head) or 2.
auto linkSlot(uint8 lsNum) -> SLOTTYPE
{
    return lsNum == 2 ? SLOT_LINK2 : SLOT_LINK1;
}

// The linkshell item in a linkshell slot, or null. getEquip() hands back a
// CItemEquipment*, which a linkshell item isn't (CItemLinkshell derives from
// CItem): a dynamic_cast straight from it always fails, so go through CItem.
auto wornLink(CCharEntity* PChar, uint8 lsNum) -> CItemLinkshell*
{
    return dynamic_cast<CItemLinkshell*>(reinterpret_cast<CItem*>(PChar->getEquip(linkSlot(lsNum))));
}

// Takes off whatever is worn in a linkshell slot.
void unwearLink(CCharEntity* PChar, uint8 lsNum)
{
    if (auto* PWorn = wornLink(PChar, lsNum))
    {
        linkshell::DelOnlineMember(PChar, PWorn);
        PChar->clearEquip(linkSlot(lsNum));
        PChar->pushPacket<GP_SERV_COMMAND_ITEM_LIST>(PWorn, ItemLockFlg::Normal);
        if (lsNum == 1)
        {
            PChar->updatemask |= UPDATE_HP;
        }
        charutils::SaveCharEquip(PChar);
        PChar->pushPacket<GP_SERV_COMMAND_GROUP_COMLINK>(PChar, lsNum);
    }
}

// Wears an item from the inventory in a linkshell slot (1 or 2), taking off
// whatever linkshell was there - and the item itself from the other slot, if
// it's worn there (a social shell moving from Linkshell 1 to 2 at the split).
// As the client's equip request does (0x0c4_group_comlink_active.cpp). True if it's on.
auto wearInLink(CCharEntity* PChar, CItemLinkshell* PItem, uint8 lsNum) -> bool
{
    lsNum = lsNum == 2 ? 2 : 1;
    if (auto* PWorn = wornLink(PChar, lsNum))
    {
        if (PWorn == PItem)
        {
            return true;
        }

        unwearLink(PChar, lsNum);
    }

    const uint8 other = lsNum == 1 ? 2 : 1;
    if (wornLink(PChar, other) == PItem)
    {
        unwearLink(PChar, other);
    }

    linkshell::AddOnlineMember(PChar, PItem, lsNum);
    if (!PChar->bindEquip(linkSlot(lsNum), PItem))
    {
        linkshell::DelOnlineMember(PChar, PItem);
        return false;
    }

    if (lsNum == 1)
    {
        PChar->updatemask |= UPDATE_HP; // the linkshell name over its head
    }
    PChar->pushPacket<GP_SERV_COMMAND_ITEM_LIST>(PItem, ItemLockFlg::Linkshell);
    charutils::SaveCharEquip(PChar);
    PChar->pushPacket<GP_SERV_COMMAND_GROUP_COMLINK>(PChar, lsNum);
    PChar->pushPacket<GP_SERV_COMMAND_ITEM_ATTR>(PItem, LOC_INVENTORY, PItem->getSlotID());
    PChar->pushPacket<GP_SERV_COMMAND_ITEM_SAME>(PChar);
    PChar->pushPacket<CCharStatusPacket>(PChar);
    return true;
}

// Gives a configured linkshell item and wears it in a linkshell slot. True if it's on.
auto giveAndWear(CCharEntity* PChar, uint16 itemId, LSTYPE type, uint32 lsid, const std::string& name, uint16 color, uint8 lsNum) -> bool
{
    if (PChar->getStorage(LOC_INVENTORY)->GetFreeSlotsCount() == 0)
    {
        return false; // tried again at the next check
    }

    auto PItem = xi::items::spawn(itemId);
    if (PItem == nullptr)
    {
        return false;
    }

    auto* PShell = static_cast<CItemLinkshell*>(PItem.get());
    PShell->setSignature(name);
    PShell->SetLSID(lsid);
    PShell->SetLSColor(color);
    PShell->SetLSType(type);
    PShell->setQuantity(1);

    auto tx = ItemClaimTransaction::start(PChar);
    if (!tx)
    {
        return false;
    }

    const uint8 slot = tx->give(LOC_INVENTORY, std::move(PItem)).value_or(ERROR_SLOTID);
    if (slot == ERROR_SLOTID || !tx->commit())
    {
        return false;
    }

    auto* PInserted = dynamic_cast<CItemLinkshell*>(PChar->getStorage(LOC_INVENTORY)->GetItem(slot));
    return PInserted != nullptr && wearInLink(PChar, PInserted, lsNum);
}

// Its own linkshell item for lsid (the shell or a pearl), wherever it keeps
// items it can wear: inventory first. Equipped or not.
auto findShellItem(CCharEntity* PChar, uint32 lsid, uint8* location = nullptr) -> CItemLinkshell*
{
    static const std::array<CONTAINER_ID, 4> kWhere = { LOC_INVENTORY, LOC_MOGSATCHEL, LOC_MOGSACK, LOC_MOGCASE };
    for (const auto where : kWhere)
    {
        auto* PStore = PChar->getStorage(where);
        for (uint8 slot = 1; PStore != nullptr && slot <= PStore->GetSize(); ++slot)
        {
            auto* PItem = dynamic_cast<CItemLinkshell*>(PStore->GetItem(slot));
            if (PItem != nullptr && PItem->GetLSID() == lsid && PItem->GetLSType() != LSTYPE_BROKEN)
            {
                if (location)
                {
                    *location = where;
                }
                return PItem;
            }
        }
    }

    return nullptr;
}

} // namespace

auto CreateBotLinkshell(uint32 leaderId, const std::string& name, uint16 color, uint8 lsNum) -> uint32
{
    auto* PChar = liveBot(leaderId);
    if (PChar == nullptr || PChar->getStorage(LOC_INVENTORY)->GetFreeSlotsCount() == 0)
    {
        return 0;
    }

    const uint32 lsid = linkshell::RegisterNewLinkshell(name, color);
    if (lsid == 0)
    {
        ShowWarningFmt("botutils: could not register bot linkshell {} (name taken?)", name);
        return 0;
    }

    if (!giveAndWear(PChar, kItemLinkshell, LSTYPE_LINKSHELL, lsid, name, color, lsNum))
    {
        ShowWarningFmt("botutils: bot linkshell {} registered but {} could not take the shell", name, PChar->getName());
    }

    return lsid;
}

auto EnsureBotLinkpearl(uint32 charId, uint32 lsid, uint8 lsNum) -> bool
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr || lsid == 0 || PChar->isInEvent())
    {
        return false;
    }

    // Already wearing it there.
    if (auto* PWorn = wornLink(PChar, lsNum); PWorn != nullptr && PWorn->GetLSID() == lsid)
    {
        return true;
    }

    // Owns one (in the inventory, or worn in the other slot): wear it there.
    // Elsewhere: it's worn from the inventory, so a fresh pearl is the simpler way.
    uint8 where = LOC_INVENTORY;
    if (auto* PHeld = findShellItem(PChar, lsid, &where); PHeld != nullptr && where == LOC_INVENTORY)
    {
        return wearInLink(PChar, PHeld, lsNum);
    }

    const auto rset = db::preparedStmt("SELECT name, color FROM linkshells WHERE linkshellid = ? AND broken = 0 LIMIT 1", lsid);
    if (!rset || !rset->rowsCount() || !rset->next())
    {
        return false; // broken up, or never made
    }

    return giveAndWear(PChar, kItemLinkpearl, LSTYPE_LINKPEARL, lsid, rset->get<std::string>("name"), rset->get<uint16>("color"), lsNum);
}

void RemoveBotLinkshellItems(uint32 charId, uint32 lsid)
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr || lsid == 0)
    {
        return;
    }

    // Worn in either slot: off.
    for (const uint8 lsNum : { uint8{ 1 }, uint8{ 2 } })
    {
        if (auto* PWorn = wornLink(PChar, lsNum); PWorn != nullptr && PWorn->GetLSID() == lsid)
        {
            unwearLink(PChar, lsNum);
        }
    }

    // Every shell/pearl of it it holds goes (a pearl from a linkshell it left is junk).
    for (int guard = 0; guard < 8; ++guard)
    {
        uint8 where = 0;
        auto* PItem = findShellItem(PChar, lsid, &where);
        if (PItem == nullptr)
        {
            break;
        }

        auto tx = ItemClaimTransaction::start(PChar);
        if (!tx || !tx->take(where, PItem->getSlotID(), PItem->getQuantity()) || !tx->commit())
        {
            break;
        }
    }

    PChar->pushPacket<CCharStatusPacket>(PChar);
}

void BreakBotLinkshell(uint32 lsid)
{
    if (lsid == 0)
    {
        return;
    }

    auto* PLinkshell = linkshell::GetLinkshell(lsid);
    if (PLinkshell == nullptr)
    {
        PLinkshell = linkshell::LoadLinkshell(lsid);
    }

    if (PLinkshell != nullptr)
    {
        PLinkshell->BreakLinkshell();
        linkshell::UnloadLinkshell(lsid);
    }
}

} // namespace botutils
