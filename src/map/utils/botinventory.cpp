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

#include "botinventory.h"
#include "botauction.h"
#include "botcrafting.h"
#include "botlog.h"
#include "trade_container.h"
#include "utils/itemutils.h"
#include "packets/c2s/0x029_item_move.h"
#include "packets/c2s/0x03a_item_stack.h"
#include "packets/c2s/0x083_shop_buy.h"
#include "packets/basic.h"
#include "packet_system.h"

#include "botutils.h"

#include "common/logging.h"
#include "common/settings.h"

#include "entities/char_entity.h"
#include "item_container.h"
#include "trait.h"
#include "items/item_equipment.h"
#include "items/item_weapon.h"
#include "items/transactions/item_claim.h"
#include "lua/luautils.h"
#include "map_engine.h"
#include "map_networking.h"
#include "map_session.h"
#include "map_session_container.h"
#include "spell.h"
#include "utils/battleutils.h"
#include "utils/charutils.h"
#include "utils/squadutils.h"
#include "utils/zoneutils.h"
#include "entities/npc_entity.h"
#include "enums/item_flag.h"
#include "zone.h"
#include "zone_entities.h"
#include "common/utils.h"

#include <algorithm>
#include <set>
#include <cmath>
#include <format>
#include <functional>
#include <array>
#include <fstream>
#include <iterator>
#include <limits>
#include <unordered_map>
#include <unordered_set>

namespace botutils
{

namespace
{

constexpr float kVendorReachYalms = 6.0f;

// Containers a character can equip from.
// First time this bot wears (kind 0) or plans (kind 1) this item? Recorded in
// world_bot_worn so it holds across restarts: the gear log gets one line per
// new piece, not one every time the planner puts the same piece back on
// (over 600,000 "equipped" lines, most of them repeats).
auto firstTimeGear(uint32 charId, uint16 itemId, uint8 kind) -> bool
{
    const auto rset = db::preparedStmt("INSERT IGNORE INTO world_bot_worn (charid, itemid, kind) VALUES (?, ?, ?)", charId, itemId, kind);
    return rset && rset->rowsAffected() > 0;
}

constexpr std::array<uint8, 9> kEquipContainers = {
    LOC_INVENTORY, LOC_WARDROBE, LOC_WARDROBE2, LOC_WARDROBE3, LOC_WARDROBE4,
    LOC_WARDROBE5, LOC_WARDROBE6, LOC_WARDROBE7, LOC_WARDROBE8,
};

// Slots managed here, in the order they're filled (main before sub, so a
// two-handed main weapon correctly rules out a shield). Ranged/ammo are left
// for combat logic.
constexpr std::array<SLOTTYPE, 14> kManagedSlots = {
    SLOT_MAIN, SLOT_SUB, SLOT_HEAD, SLOT_BODY, SLOT_HANDS, SLOT_LEGS, SLOT_FEET,
    SLOT_NECK, SLOT_WAIST, SLOT_EAR1, SLOT_EAR2, SLOT_RING1, SLOT_RING2, SLOT_BACK,
};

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

// Same requirements charutils::EquipArmor enforces - checked up front so we
// only try items that will actually go on.
// Would the job actually fight with this weapon? Monks and Puppetmasters only
// with hand-to-hand weapons - for them even bare fists beat anything else (their
// martial arts and skill are all hand-to-hand). Anyone else: not a weapon type
// the job has no skill in at all. Non-melee items (shields, grips, ranged,
// instruments) aren't judged here.
auto weaponFitsJob(CCharEntity* PChar, CItemEquipment* PItem) -> bool
{
    const auto* PWeapon = dynamic_cast<const CItemWeapon*>(PItem);
    if (PWeapon == nullptr)
    {
        return true;
    }

    const auto skill = static_cast<uint8>(PWeapon->getSkillType());
    if (skill < static_cast<uint8>(xi::SkillType::HandToHand) || skill > static_cast<uint8>(xi::SkillType::Staff))
    {
        return true;
    }

    const auto job = PChar->GetMJob();
    if (job == xi::Job::MNK || job == xi::Job::PUP)
    {
        return skill == static_cast<uint8>(xi::SkillType::HandToHand);
    }

    return battleutils::GetMaxSkill(static_cast<xi::SkillType>(skill), job, std::max<uint8>(PChar->GetMLevel(), 1)) > 0;
}

auto canWear(CCharEntity* PChar, CItemEquipment* PItem) -> bool
{
    // Warp items are for warping (worldbots_warp.lua), not for wearing: never
    // in a gear set.
    switch (PItem->getID())
    {
        case 17040: // Warp Cudgel
        case 28540: // Warp Ring
            return false;
        default:
            break;
    }

    const auto job      = static_cast<uint8>(PChar->GetMJob());
    const auto jobLevel = settings::get<bool>("map.DISABLE_GEAR_SCALING") ? PChar->GetMLevel() : PChar->jobs.job[job];

    return (PItem->getJobs() & (1 << (job - 1))) != 0 &&
           PItem->getReqLvl() <= jobLevel &&
           PItem->getSuperiorLevel() <= PChar->getMod(xi::Mod::SUPERIOR_LEVEL) &&
           PItem->isEquippableByRace(PChar->look.race) &&
           weaponFitsJob(PChar, PItem);
}

// The stat points an item carries, DEF aside: attributes, half-weight
// accuracy/attack/evasion and their magic versions, crit and multi-attack.
// What makes a piece worth wearing - DEF is a tie-breaker.
auto statPoints(CItemEquipment* PItem) -> float
{
    using xi::Mod;

    return static_cast<float>(PItem->getModifier(Mod::STR) + PItem->getModifier(Mod::DEX) + PItem->getModifier(Mod::VIT) +
                              PItem->getModifier(Mod::AGI) + PItem->getModifier(Mod::INT) + PItem->getModifier(Mod::MND) +
                              PItem->getModifier(Mod::CHR)) +
           0.5f * (PItem->getModifier(Mod::ACC) + PItem->getModifier(Mod::ATT) + PItem->getModifier(Mod::EVA) +
                   PItem->getModifier(Mod::MACC) + PItem->getModifier(Mod::MATT) + PItem->getModifier(Mod::RACC) +
                   PItem->getModifier(Mod::RATT)) +
           2.0f * (PItem->getModifier(Mod::CRITHITRATE) + PItem->getModifier(Mod::DOUBLE_ATTACK)) +
           0.05f * (PItem->getModifier(Mod::HP) + PItem->getModifier(Mod::MP));
}

// First-pass "how good is this item" for a bot without planned sets - a
// generic score, not job-tuned. Weapons are dominated by damage per delay;
// armour by its stats, with DEF counting for little. Item level breaks ties.
auto scoreItem(CItemEquipment* PItem) -> float
{
    using xi::Mod;

    float score = 0.25f * PItem->getModifier(Mod::DEF) + 1.5f * statPoints(PItem) + 0.01f * PItem->getReqLvl();

    if (auto* PWeapon = dynamic_cast<CItemWeapon*>(PItem))
    {
        // The real delay (getDelay is in milliseconds).
        const float delay = std::max<float>(PWeapon->getBaseDelay(), 1.0f);
        score += 4.0f * PWeapon->getDamage() * 240.0f / delay;
    }

    return score;
}

auto equippedItems(CCharEntity* PChar) -> std::unordered_set<CItem*>
{
    std::unordered_set<CItem*> result;
    // Gear, and the linkshells it wears (Linkshell 1 and 2) - never stowed,
    // sold or thrown away.
    for (uint8 slot = SLOT_MAIN; slot <= SLOT_LINK2; ++slot)
    {
        if (auto* PItem = PChar->getEquip(static_cast<SLOTTYPE>(slot)))
        {
            result.insert(PItem);
        }
    }
    return result;
}

// The best score among what the bot could wear in a slot (that hides no other
// slot itself) - nothing counts as 0.
template <typename Scorer>
auto bestFreeScore(CCharEntity* PChar, SLOTTYPE slot, Scorer& score) -> float
{
    float best = 0.0f;
    for (const auto containerId : kEquipContainers)
    {
        auto* PContainer = PChar->getStorage(containerId);
        if (PContainer == nullptr)
        {
            continue;
        }

        for (uint8 i = 1; i <= PContainer->GetSize(); ++i)
        {
            auto* PItem = dynamic_cast<CItemEquipment*>(PContainer->GetItem(i));
            if (PItem != nullptr && (PItem->getEquipSlotId() & (1 << slot)) != 0 && PItem->getRemoveSlotId() == 0 && canWear(PChar, PItem))
            {
                best = std::max(best, score(PItem));
            }
        }
    }

    return best;
}

// Gear that hides other slots - a Cloak hides the head, a robe the hands -
// costs what the bot would have worn there. A Cloak's DEF+27 is no reason to
// take off an Empress Hairpin (DEX+3 AGI+3): it's worth its score minus the
// best of the slots it hides.
template <typename Scorer>
auto hiddenSlotsCost(CCharEntity* PChar, CItemEquipment* PItem, Scorer& score) -> float
{
    const uint16 hidden = PItem->getRemoveSlotId();
    if (hidden == 0)
    {
        return 0.0f;
    }

    float cost = 0.0f;
    for (uint8 slot = SLOT_HEAD; slot <= SLOT_BACK; ++slot)
    {
        if ((hidden & (1 << slot)) != 0)
        {
            cost += bestFreeScore(PChar, static_cast<SLOTTYPE>(slot), score);
        }
    }

    return cost;
}

// Is the slot hidden by something worn elsewhere (a Cloak for the head)?
auto slotHiddenByWorn(CCharEntity* PChar, SLOTTYPE slot) -> bool
{
    for (uint8 other = SLOT_MAIN; other <= SLOT_BACK; ++other)
    {
        auto* PWorn = PChar->getEquip(static_cast<SLOTTYPE>(other));
        if (other != slot && PWorn != nullptr && (PWorn->getRemoveSlotId() & (1 << slot)) != 0)
        {
            return true;
        }
    }

    return false;
}

template <typename Slots, typename Scorer>
auto equipBest(CCharEntity* PChar, const Slots& slots, Scorer&& rawScore) -> uint8
{
    const auto scoreItem = [&](CItemEquipment* PItem)
    {
        return rawScore(PItem) - hiddenSlotsCost(PChar, PItem, rawScore);
    };

    uint8 changed = 0;

    for (const auto slot : slots)
    {
        // A two-handed main weapon blocks the sub slot; a dual wielder's
        // off-hand weapon is equipDualWield's to manage.
        if (slot == SLOT_SUB)
        {
            if (auto* PMain = dynamic_cast<CItemWeapon*>(PChar->getEquip(SLOT_MAIN)); PMain && PMain->isTwoHanded())
            {
                continue;
            }
            // Hand-to-hand takes both hands too: a shield put on beside it
            // takes the weapon off (charutils::EquipItem) - Viridescent, a
            // Puppetmaster, fought with a Killer Targe and bare fists. And a
            // Monk or Puppetmaster with nothing in hand: its fists, no shield.
            if (auto* PMain = dynamic_cast<CItemWeapon*>(PChar->getEquip(SLOT_MAIN)); PMain && PMain->getSkillType() == xi::SkillType::HandToHand)
            {
                continue;
            }
            if (PChar->getEquip(SLOT_MAIN) == nullptr && (PChar->GetMJob() == xi::Job::MNK || PChar->GetMJob() == xi::Job::PUP))
            {
                if (auto* PSub = PChar->getEquip(SLOT_SUB); PSub && PSub->IsShield())
                {
                    charutils::UnequipItem(PChar, SLOT_SUB);
                    ++changed;
                }
                continue;
            }
            if (auto* PSub = PChar->getEquip(SLOT_SUB); PSub && !PSub->IsShield() && dynamic_cast<CItemWeapon*>(PSub) != nullptr &&
                charutils::hasTrait(PChar, TRAIT_DUAL_WIELD))
            {
                continue;
            }
        }

        // Hidden by a Cloak or the like, chosen (against this slot) at its own slot.
        if (slotHiddenByWorn(PChar, slot))
        {
            continue;
        }

        const auto  equipped     = equippedItems(PChar);
        auto*       PCurrent     = PChar->getEquip(slot);

        // Holding something its job shouldn't fight with (a Monk with a
        // sword): take it off - bare hands, or whatever fits, beat it.
        if (PCurrent != nullptr && !canWear(PChar, PCurrent))
        {
            LogBotEvent(PChar->id, BotLogLevel::Notable, "gear", "unequipped", std::format("{} took off {} (can't use it now)", PChar->getName(), HumanName(PCurrent->getName())),
                        std::format(R"({{"item_id":{},"slot":{}}})", PCurrent->getID(), static_cast<uint8>(slot)));
            charutils::UnequipItem(PChar, slot);
            ++changed;
            PCurrent = nullptr;
        }

        float       bestScore    = PCurrent ? scoreItem(PCurrent) : -1.0f;
        const float currentScore = bestScore;
        uint8       bestContainer = 0;
        uint8       bestSlot      = 0;

        for (const auto containerId : kEquipContainers)
        {
            auto* PContainer = PChar->getStorage(containerId);
            if (PContainer == nullptr)
            {
                continue;
            }

            for (uint8 i = 1; i <= PContainer->GetSize(); ++i)
            {
                auto* PItem = dynamic_cast<CItemEquipment*>(PContainer->GetItem(i));
                if (PItem == nullptr || equipped.contains(PItem) || (PItem->getEquipSlotId() & (1 << slot)) == 0)
                {
                    continue;
                }

                // Off-hand weapons need dual wield and their own rules - only
                // shields/grips go in the sub slot for now.
                if (slot == SLOT_SUB && dynamic_cast<CItemWeapon*>(PItem) != nullptr)
                {
                    continue;
                }

                if (!canWear(PChar, PItem))
                {
                    continue;
                }

                const float score = scoreItem(PItem);
                if (score > bestScore)
                {
                    bestScore     = score;
                    bestContainer = containerId;
                    bestSlot      = i;
                }
            }
        }

        if (bestSlot != 0)
        {
            auto* PCandidate = PChar->getStorage(bestContainer)->GetItem(bestSlot);
            charutils::EquipItem(PChar, bestSlot, slot, bestContainer);

            if (PChar->getEquip(slot) == PCandidate)
            {
                ++changed;

                const auto name = HumanName(PCandidate->getName());
                if (firstTimeGear(PChar->id, PCandidate->getID(), 0))
                LogBotEvent(PChar->id, BotLogLevel::Notable, "gear", "equipped", std::format("{} equipped {}", PChar->getName(), name),
                            std::format(R"({{"item_id":{},"item":"{}","slot":{},"score":{:.2f},"replaced_score":{:.2f}}})", PCandidate->getID(), JsonEscape(name),
                                        static_cast<uint8>(slot), bestScore, currentScore));
            }
        }
    }

    if (changed > 0)
    {
        // Same follow-up the real client's equip packet gets (GP_CLI_COMMAND_EQUIP_SET).
        luautils::CheckForGearSet(PChar);
        PChar->UpdateHealth();
        PChar->retriggerLatents = true;
    }

    return changed;
}

auto equipBestGear(CCharEntity* PChar) -> uint8
{
    return equipBest(PChar, kManagedSlots, scoreItem);
}

// item id -> spell it teaches (0 = not a spell scroll); static data, cached.
std::unordered_map<uint16, uint16> g_scrollSpells;

auto scrollSpell(uint16 itemId) -> uint16
{
    if (const auto it = g_scrollSpells.find(itemId); it != g_scrollSpells.end())
    {
        return it->second;
    }

    const auto spellId      = squadutils::ScrollSpellId(itemId);
    g_scrollSpells[itemId] = spellId;
    return spellId;
}

// A player can learn a scroll if any of their jobs is high enough to use it.
auto canLearn(CCharEntity* PChar, uint16 spellId) -> bool
{
    for (uint8 job = 1; job < MAX_JOBTYPE; ++job)
    {
        if (spell::CanUseSpellWith(static_cast<SpellID>(spellId), static_cast<xi::Job>(job), PChar->jobs.job[job]))
        {
            return true;
        }
    }

    return false;
}

auto learnScrolls(CCharEntity* PChar) -> uint8
{
    uint8 learned = 0;

    auto* PInventory = PChar->getStorage(LOC_INVENTORY);
    if (PInventory == nullptr)
    {
        return 0;
    }

    for (uint8 i = 1; i <= PInventory->GetSize(); ++i)
    {
        auto* PItem = PInventory->GetItem(i);
        if (PItem == nullptr)
        {
            continue;
        }

        const auto spellId = scrollSpell(PItem->getID());
        if (spellId == 0 || charutils::hasSpell(PChar, spellId) || !canLearn(PChar, spellId))
        {
            continue;
        }

        auto tx = ItemClaimTransaction::start(PChar);
        if (!tx || !tx->take(LOC_INVENTORY, i, 1) || !tx->commit())
        {
            continue;
        }

        if (charutils::addSpell(PChar, spellId))
        {
            charutils::SaveSpell(PChar, spellId);
            ++learned;

            if (auto* PSpell = spell::GetSpell(static_cast<SpellID>(spellId)))
            {
                const auto name = HumanName(PSpell->getName());
                LogBotEvent(PChar->id, BotLogLevel::Notable, "magic", "learned_spell", std::format("{} learned {}", PChar->getName(), name),
                            std::format(R"({{"spell_id":{},"spell":"{}"}})", spellId, JsonEscape(name)));
            }
        }
    }

    return learned;
}

// ---- a sponsor's say (world_bot_item_tags, world_bot_gearsets) ----
//
// Written by the website (tools/web_creator/sponsors.py); read here at most
// every kSponsorPrefsTtl per bot, so a change applies within half a minute.

constexpr uint8 kTagJunk = 1; // sell it: AH if that pays more, else a vendor
constexpr uint8 kTagKeep = 2; // never sell, list or throw away

constexpr auto kSponsorPrefsTtl = std::chrono::seconds(30);

struct SponsorPrefs
{
    std::chrono::steady_clock::time_point loadedAt{};
    std::unordered_map<uint16, uint8>     tags;
    // job -> set name -> equip slot -> item
    std::unordered_map<uint8, std::unordered_map<std::string, std::unordered_map<uint8, uint16>>> sets;
    std::unordered_set<uint16> inSets; // any job's, any set's
};

std::unordered_map<uint32, SponsorPrefs> g_sponsorPrefs;

auto sponsorPrefs(uint32 charId) -> const SponsorPrefs&
{
    auto&      prefs = g_sponsorPrefs[charId];
    const auto now   = std::chrono::steady_clock::now();
    if (prefs.loadedAt != std::chrono::steady_clock::time_point{} && now - prefs.loadedAt < kSponsorPrefsTtl)
    {
        return prefs;
    }

    prefs          = SponsorPrefs{};
    prefs.loadedAt = now;

    const auto tags = db::preparedStmt("SELECT itemid, tag FROM world_bot_item_tags WHERE charid = ?", charId);
    FOR_DB_MULTIPLE_RESULTS(tags)
    {
        prefs.tags[tags->get<uint16>("itemid")] = tags->get<uint8>("tag");
    }

    const auto sets = db::preparedStmt("SELECT job, setname, slot, itemid FROM world_bot_gearsets WHERE charid = ?", charId);
    FOR_DB_MULTIPLE_RESULTS(sets)
    {
        const auto itemId = sets->get<uint16>("itemid");
        prefs.sets[sets->get<uint8>("job")][sets->get<std::string>("setname")][sets->get<uint8>("slot")] = itemId;
        prefs.inSets.insert(itemId);
    }

    return prefs;
}

auto sponsorTag(uint32 charId, uint16 itemId) -> uint8
{
    const auto& tags = sponsorPrefs(charId).tags;
    const auto  it   = tags.find(itemId);
    return it == tags.end() ? 0 : it->second;
}

// Tagged "do not remove", or in one of its sponsor's gear sets.
auto sponsorKeeps(uint32 charId, uint16 itemId) -> bool
{
    return sponsorTag(charId, itemId) == kTagKeep || sponsorPrefs(charId).inSets.contains(itemId);
}

// Its sponsor's bag rules (the live view's bags; sponsors.py "bagrule"),
// char vars - 0 is the default everywhere:
//   WB_R_CRYS     crystals: 0 a crafter keeps a stack of each, others none;
//                 1 sell them all; 2 keep a stack of each; 3 keep two
//   WB_R_SPARE    1: keep every copy of a piece (no thinning)
//   WB_R_AMMO     1: keep ammunition no job of its uses
//   WB_R_OUTGROWN 1: keep gear it has outgrown
auto bagRule(CCharEntity* PChar, const char* name) -> int32
{
    return charutils::GetCharVar(PChar, name);
}

// ---- the jobs a bot will level ----
//
// What its scrolls are kept for: its main job, its career and second career
// (worldbots_jobs.lua), the jobs its sponsor told it to play - each up to the
// server's level cap - and its support job, up to half of it (all a support
// job ever reaches). Re-read at most every kPlannedJobsTtl per bot.

constexpr auto kPlannedJobsTtl = std::chrono::seconds(60);

struct PlannedJobs
{
    std::chrono::steady_clock::time_point loadedAt{};
    std::vector<std::pair<xi::Job, uint8>> jobs; // job, highest level it will reach
};

std::unordered_map<uint32, PlannedJobs> g_plannedJobs;

auto plannedJobs(CCharEntity* PChar) -> const std::vector<std::pair<xi::Job, uint8>>&
{
    auto&      planned = g_plannedJobs[PChar->id];
    const auto now     = std::chrono::steady_clock::now();
    if (planned.loadedAt != std::chrono::steady_clock::time_point{} && now - planned.loadedAt < kPlannedJobsTtl)
    {
        return planned.jobs;
    }

    planned          = PlannedJobs{};
    planned.loadedAt = now;

    const auto cap = std::clamp<uint8>(settings::get<uint8>("main.MAX_LEVEL"), 1, 99);
    const auto add = [&](uint32 job, uint8 level)
    {
        if (job == 0 || job >= MAX_JOBTYPE)
        {
            return;
        }

        for (auto& [known, reach] : planned.jobs)
        {
            if (static_cast<uint32>(known) == job)
            {
                reach = std::max(reach, level);
                return;
            }
        }

        planned.jobs.emplace_back(static_cast<xi::Job>(job), level);
    };

    add(static_cast<uint32>(PChar->GetMJob()), cap);
    add(static_cast<uint32>(PChar->GetSJob()), static_cast<uint8>(cap / 2));

    const auto rset = db::preparedStmt("SELECT career_job FROM world_bots WHERE charid = ?", PChar->id);
    FOR_DB_SINGLE_RESULT(rset)
    {
        add(rset->get<uint8>("career_job"), cap);
    }

    const auto second = charutils::GetCharVar(PChar, "[WB]Career2"); // 0 undecided, 99 none
    if (second > 0 && second < MAX_JOBTYPE)
    {
        add(static_cast<uint32>(second), cap);
    }

    add(static_cast<uint32>(std::max(0, charutils::GetCharVar(PChar, "WB_S_MAIN"))), cap);
    add(static_cast<uint32>(std::max(0, charutils::GetCharVar(PChar, "WB_S_SUB"))), static_cast<uint8>(cap / 2));

    return planned.jobs;
}

// A scroll worth keeping: a spell it hasn't learned, on the spell list of a
// job it will level (Cure II for a Warrior headed for Paladin). Any other
// scroll - learned, or for jobs it won't play - is for the Auction House.
auto wantsScroll(CCharEntity* PChar, uint16 itemId) -> bool
{
    const auto spellId = scrollSpell(itemId);
    if (spellId == 0 || charutils::hasSpell(PChar, spellId))
    {
        return false;
    }

    for (const auto& [job, level] : plannedJobs(PChar))
    {
        if (spell::CanUseSpellWith(static_cast<SpellID>(spellId), job, level))
        {
            return true;
        }
    }

    return false;
}

// Fishing rods and bait: bots don't fish, so these are loot, not gear -
// even though every job can hold a rod.
auto isFishingGear(CItem* PItem) -> bool
{
    const auto* PWeapon = dynamic_cast<CItemWeapon*>(PItem);
    return PWeapon != nullptr && PWeapon->getSkillType() == xi::SkillType::Fishing;
}

// ---- what it has no more use for ----
//
// Veterans hoarded everything they ever found - three wardrobes and the Safe
// full of gear from levels long gone, quest items from quests it never does.
// Disposable (sold to a vendor, or thrown away) - unless its sponsor keeps
// it, it's wearing it, or it's something it stocks and uses:
//   * gear no job it will play can wear (its main, support, career, second
//     career, the jobs its sponsor gave it - plannedJobs)
//   * gear it has outgrown on every job that wears it: that job is
//     kOutgrownLevels past the gear's level and it owns something better for
//     the slot it can wear there. (Its best piece for a slot is never
//     outgrown - an Animator with no upgrade stays. Synced down it still
//     wears its own gear: gear scaling.)
//   ...which, for gear, means Rare/Ex and augmented pieces (no Auction House
//   for those), and Auction House gear past the kAuctionGearStock most
//   valuable it holds back to list - the AH takes 7 at a time, not 150
//   * Rare/Ex things that aren't gear: quest items (chest keys, fetiches,
//     letters) - bots don't do those quests. Currency stays.
// Worked out for the whole bot (every bag) at most every kDisposableTtl; by
// item id.

constexpr uint8  kOutgrownLevels    = 10;
constexpr size_t kAuctionGearStock  = 40;
constexpr auto   kDisposableTtl     = std::chrono::seconds(60);

struct Disposables
{
    std::chrono::steady_clock::time_point loadedAt{};
    std::unordered_set<uint16>            ids;
};

std::unordered_map<uint32, Disposables> g_disposables;

auto isCurrency(uint16 itemId) -> bool;

// Things it stocks up on and uses itself (worldbots_shop.lua CONSUMABLES,
// worldbots_warp.lua): ninja tools, Silent Oil / Prism Powder, warp items,
// Quick Draw cards. Never loot.
// Items the bot scripts say are never junk (SetBotProtectedItems): artifact
// gear, job-unlock gifts, Monk belts. The clear-out threw out AF it judged
// outgrown - 32 bots had lost pieces they'd been given, which were never
// given again.
std::unordered_set<uint16> g_protectedItems;

auto isStockedKeeper(uint16 itemId) -> bool
{
    if (g_protectedItems.contains(itemId))
    {
        return true;
    }

    switch (itemId)
    {
        case 1179:  // Shihei
        case 1194:  // Shinobi-tabi (Tonko)
        case 2553:  // Sanjaku-tenugui (Monomi)
        case 4164:  // Prism Powder
        case 4165:  // Silent Oil
        case 4181:  // Scroll of Instant Warp (worldbots_warp.lua - home in one go)
        case 17040: // Warp Cudgel
        case 28540: // Warp Ring
            return true;
        default:
            return itemId >= 2176 && itemId <= 2183; // Fire .. Dark Card
    }
}

// Every bag a bot owns, the Safe and Storage included.
// (Wardrobe 8 too - gear is stowed there, and it was never cleared out.)
constexpr std::array<CONTAINER_ID, 16> kAllBags = {
    LOC_INVENTORY, LOC_MOGSAFE, LOC_MOGSAFE2, LOC_STORAGE, LOC_MOGLOCKER, LOC_MOGSATCHEL, LOC_MOGSACK, LOC_MOGCASE,
    LOC_WARDROBE, LOC_WARDROBE2, LOC_WARDROBE3, LOC_WARDROBE4, LOC_WARDROBE5, LOC_WARDROBE6, LOC_WARDROBE7, LOC_WARDROBE8,
};

auto isGear(CItem* PItem) -> bool
{
    return dynamic_cast<CItemEquipment*>(PItem) != nullptr;
}

// What makes two pieces rivals: the job, the slots, and for weapons the skill.
auto rivalKey(uint8 job, CItemEquipment* PEquip) -> uint64
{
    const auto* PWeapon = dynamic_cast<CItemWeapon*>(PEquip);
    const auto  skill   = PWeapon ? static_cast<uint64>(PWeapon->getSkillType()) : 0;
    return (static_cast<uint64>(job) << 48) | (skill << 32) | PEquip->getEquipSlotId();
}

auto disposables(CCharEntity* PChar) -> const std::unordered_set<uint16>&
{
    auto&      cached = g_disposables[PChar->id];
    const auto now    = std::chrono::steady_clock::now();
    if (cached.loadedAt != std::chrono::steady_clock::time_point{} && now - cached.loadedAt < kDisposableTtl)
    {
        return cached.ids;
    }

    cached          = Disposables{};
    cached.loadedAt = now;

    const auto& jobs     = plannedJobs(PChar);
    const auto  huntItem = static_cast<uint16>(std::max(0, charutils::GetCharVar(PChar, "WB_C_ITEM"))); // an NM item hunt counts these

    std::vector<CItem*> items;
    for (const auto loc : kAllBags)
    {
        auto* PBag = PChar->getStorage(loc);
        for (uint8 slot = 1; PBag != nullptr && slot <= PBag->GetSize(); ++slot)
        {
            if (auto* PItem = PBag->GetItem(slot))
            {
                items.push_back(PItem);
            }
        }
    }

    const auto wears = [&](uint8 job, CItemEquipment* PEquip) -> bool
    {
        return job > 0 && (PEquip->getJobs() & (1 << (job - 1))) != 0 && PEquip->isEquippableByRace(PChar->look.race);
    };

    // Its best piece (highest level it can wear) per job and slot.
    std::unordered_map<uint64, uint8> best;
    for (auto* PItem : items)
    {
        auto* PEquip = dynamic_cast<CItemEquipment*>(PItem);
        if (PEquip == nullptr || isFishingGear(PItem))
        {
            continue;
        }

        for (const auto& [job, reach] : jobs)
        {
            const auto j = static_cast<uint8>(job);
            if (wears(j, PEquip) && PEquip->getReqLvl() <= PChar->jobs.job[j])
            {
                auto& top = best[rivalKey(j, PEquip)];
                top       = std::max(top, PEquip->getReqLvl());
            }
        }
    }

    std::vector<std::pair<uint32, uint16>> auctionGear; // base price, item: AH gear it has no use for
    std::unordered_set<uint16>             seen;
    for (auto* PItem : items)
    {
        const auto id = PItem->getID();
        if (!seen.insert(id).second || id == huntItem || isStockedKeeper(id) || isCurrency(id) || PItem->isType(ITEM_LINKSHELL) ||
            sponsorKeeps(PChar->id, id))
        {
            continue;
        }

        // Its sponsor called it junk: out, from every bag - the wardrobes
        // too, which nothing else ever emptied (Fallen: 217 slots of junk).
        if (sponsorTag(PChar->id, id) == kTagJunk)
        {
            cached.ids.insert(id);
            continue;
        }

        const bool rareEx = PItem->hasFlag(ItemFlag::Rare) || PItem->hasFlag(ItemFlag::Exclusive);
        auto*      PEquip = dynamic_cast<CItemEquipment*>(PItem);
        if (PEquip == nullptr)
        {
            // Quest items. Not anything it can use (a Hi-Reraiser is Rare/Ex
            // too - worldbots_consumables.lua uses those), nor scrolls.
            if (rareEx && scrollSpell(id) == 0 && !PItem->hasFlag(ItemFlag::CanUse))
            {
                cached.ids.insert(id);
            }

            continue;
        }

        // Ammunition runs out: leave it to the ranged logic - when a job it
        // plays can use it. Otherwise it goes (Shell Bugs, Rotten Meat and
        // Crossbow Bolts by the hundred, in wardrobes nothing cleared).
        if (PEquip->getEquipSlotId() == (1 << SLOT_AMMO))
        {
            bool usable = false;
            for (const auto& [job, reach] : jobs)
            {
                usable = usable || wears(static_cast<uint8>(job), PEquip);
            }
            if (!usable && !rareEx && bagRule(PChar, "WB_R_AMMO") != 1)
            {
                cached.ids.insert(id);
            }
            continue;
        }

        // Never discard or vendor HNM / endgame / Rare-Ex / augmented equipment
        // (e.g. Dryad Staff, Ridill, Crimson Blade, Velocious Belt, Rajas Ring,
        // Sky/Sea/AF2/Abjuration/Relic drops, Gold Casket augmented gear).
        const bool protectedGear =
            !isFishingGear(PItem) &&
            (PEquip->getAugment(0) != 0 ||
             (PItem->hasFlag(ItemFlag::Rare) && PItem->hasFlag(ItemFlag::Exclusive) && PEquip->getReqLvl() >= 30) ||
             (PItem->hasFlag(ItemFlag::Rare) && PEquip->getReqLvl() >= 50));
        if (protectedGear)
        {
            continue;
        }

        bool useful = false;
        for (const auto& [job, reach] : jobs)
        {
            const auto j = static_cast<uint8>(job);
            if (!wears(j, PEquip))
            {
                continue;
            }

            const auto level = PChar->jobs.job[j];
            const auto it    = best.find(rivalKey(j, PEquip));
            if (level < PEquip->getReqLvl() + kOutgrownLevels || it == best.end() || it->second <= PEquip->getReqLvl())
            {
                useful = true; // still levelling into it, or still its best
                break;
            }
        }

        if ((useful || bagRule(PChar, "WB_R_OUTGROWN") == 1) && !isFishingGear(PItem))
        {
            continue;
        }

        if (rareEx || PEquip->getAugment(0) != 0 || PItem->hasFlag(ItemFlag::NoAuction))
        {
            cached.ids.insert(id);
        }
        else
        {
            auctionGear.emplace_back(PItem->getBasePrice(), id);
        }
    }

    // The Auction House stock it holds back: the most valuable.
    std::sort(auctionGear.begin(), auctionGear.end(), std::greater<>());
    for (size_t i = kAuctionGearStock; i < auctionGear.size(); ++i)
    {
        cached.ids.insert(auctionGear[i].second);
    }

    return cached.ids;
}

auto isDisposable(CCharEntity* PChar, CItem* PItem, const std::unordered_set<CItem*>& equipped) -> bool
{
    return !equipped.contains(PItem) && disposables(PChar).contains(PItem->getID());
}

// ---- keepers vs loot ----

auto isKeeper(CCharEntity* PChar, CItem* PItem, const std::unordered_set<CItem*>& equipped) -> bool
{
    if (equipped.contains(PItem) || sponsorKeeps(PChar->id, PItem->getID()))
    {
        return true;
    }

    if (isStockedKeeper(PItem->getID()))
    {
        return true;
    }

    // Protect HNM / endgame Rare-Ex and augmented gear from vendor/cleanup
    // unless the sponsor explicitly marked it as junk.
    if (sponsorTag(PChar->id, PItem->getID()) != kTagJunk)
    {
        if (auto* PEquip = dynamic_cast<CItemEquipment*>(PItem); PEquip != nullptr && !isFishingGear(PItem))
        {
            if (PEquip->getAugment(0) != 0 ||
                (PItem->hasFlag(ItemFlag::Rare) && PItem->hasFlag(ItemFlag::Exclusive) && PEquip->getReqLvl() >= 30) ||
                (PItem->hasFlag(ItemFlag::Rare) && PEquip->getReqLvl() >= 50))
            {
                return true;
            }
        }
    }

    // Gear it has outgrown or can't use, quest items (see disposables).
    if (isDisposable(PChar, PItem, equipped))
    {
        return false;
    }

    // Its sponsor called it junk: it goes, however useful it looks.
    if (sponsorTag(PChar->id, PItem->getID()) == kTagJunk)
    {
        return false;
    }

    // Gear it can wear now or once it levels (job + race match) - not fishing
    // gear, which every job can hold and no bot uses.
    if (auto* PEquip = dynamic_cast<CItemEquipment*>(PItem); PEquip != nullptr && !isFishingGear(PItem))
    {
        const auto job = static_cast<uint8>(PChar->GetMJob());
        if ((PEquip->getJobs() & (1 << (job - 1))) != 0 && PEquip->isEquippableByRace(PChar->look.race))
        {
            return true;
        }
    }

    // Spell scrolls for a job it will level, not yet learned. (One copy is
    // kept; the AH takes the others - GetBotAuctionCandidates.)
    return wantsScroll(PChar, PItem->getID());
}

// Loot a bot never throws away or sells to a vendor: Rare/Ex items (they
// can't be bought back), and gear worth putting on the Auction House - weapons
// and armour that can be listed, plus augmented gear (it can't be listed, but
// a Gold casket augment isn't vendor trash either). Kept in storage when the
// bags fill up (StowBotKeepers).
// Items a bot has given up on selling on the Auction House (a common drop
// that never sold): no longer kept, so they can be vendored or tossed like
// any other loot. In memory only - after a restart they get another go on
// the AH first. See ReleaseBotKeptItem.
std::unordered_map<uint32, std::unordered_set<uint16>> g_releasedLoot;

// Currencies: seals and crests, the Dynamis ancient currencies, Ancient
// Beastcoins, Imperial pieces, Alexandrite. Banked in the Mog Safe, never
// sold to a vendor or thrown away. (Ordinary beastcoins are loot.)
auto isCurrency(uint16 itemId) -> bool
{
    switch (itemId)
    {
        case 1126: // Beastmen's Seal
        case 1127: // Kindred's Seal
        case 2955: // Kindred's Crest
        case 2956: // High Kindred's Crest
        case 2957: // Sacred Kindred's Crest
        case 1875: // Ancient Beastcoin
        case 2184: // Imperial Bronze Piece
        case 2185: // Imperial Silver Piece
        case 2186: // Imperial Mythril Piece
        case 2187: // Imperial Gold Piece
        case 2488: // Alexandrite
            return true;
        default:
            return itemId >= 1449 && itemId <= 1457; // Tukuku Whiteshell .. Ten Thousand Byne Bill
    }
}

auto isKeptLoot(CItem* PItem) -> bool
{
    // Linkshells and pearls: its linkshell (worldbots_linkshell.lua takes a
    // pearl away itself when it leaves) - no sale value, but never junk.
    if (PItem->isType(ITEM_LINKSHELL))
    {
        return true;
    }

    if (PItem->hasFlag(ItemFlag::Rare) || PItem->hasFlag(ItemFlag::Exclusive) || isCurrency(PItem->getID()))
    {
        return true;
    }

    auto* PEquip = dynamic_cast<CItemEquipment*>(PItem);
    if (PEquip == nullptr)
    {
        // Crafted goods (lumber, ingots, food...) are for the Auction House -
        // made to be sold to players, never dumped on a vendor. So are spell
        // scrolls it doesn't want: someone else's job does.
        return !PItem->hasFlag(ItemFlag::NoAuction) && (IsSynthResult(PItem->getID()) || scrollSpell(PItem->getID()) != 0);
    }

    return !PItem->hasFlag(ItemFlag::NoAuction) || PEquip->getAugment(0) != 0;
}

// isKeptLoot, unless the bot has given up selling this item on the AH.
// Rare/Ex items are never given up.
auto isKeptLoot(CCharEntity* PChar, CItem* PItem) -> bool
{
    if (sponsorKeeps(PChar->id, PItem->getID()))
    {
        return true;
    }

    // Junk: held for the Auction House only while it can go there - listable,
    // the AH is on, and the AH visit hasn't sent it to a vendor instead
    // (worldbots_ah.lua: a vendor pays more, or its listings are full).
    if (sponsorTag(PChar->id, PItem->getID()) == kTagJunk)
    {
        const auto* PEquip  = dynamic_cast<CItemEquipment*>(PItem);
        const bool listable = !PItem->hasFlag(ItemFlag::NoAuction) && !PItem->hasFlag(ItemFlag::Rare) &&
                              !PItem->hasFlag(ItemFlag::Exclusive) && (PEquip == nullptr || PEquip->getAugment(0) == 0) &&
                              (PItem->getStackSize() <= 1 || PItem->getQuantity() == PItem->getStackSize()); // the AH takes whole stacks
        const auto it       = g_releasedLoot.find(PChar->id);
        bool       released = it != g_releasedLoot.end() && it->second.contains(PItem->getID());

        // Not listed within kJunkAuctionWait (its listings full, the AH far
        // off): a vendor takes it instead - junk it was told to get rid of.
        static std::unordered_map<uint32, std::unordered_map<uint16, std::chrono::steady_clock::time_point>> s_junkSince;
        constexpr auto kJunkAuctionWait = std::chrono::hours(3);
        const auto     since            = s_junkSince[PChar->id].try_emplace(PItem->getID(), std::chrono::steady_clock::now()).first->second;
        released = released || std::chrono::steady_clock::now() - since >= kJunkAuctionWait;
        return listable && !released && settings::get<bool>("map.WORLDBOTS_AH");
    }

    if (!isKeptLoot(PItem))
    {
        return false;
    }

    // No use to it any more (see disposables): a vendor's, or the bin's.
    if (disposables(PChar).contains(PItem->getID()) && !equippedItems(PChar).contains(PItem))
    {
        return false;
    }

    if (PItem->hasFlag(ItemFlag::Rare) || PItem->hasFlag(ItemFlag::Exclusive))
    {
        return true;
    }

    const auto it = g_releasedLoot.find(PChar->id);
    return it == g_releasedLoot.end() || !it->second.contains(PItem->getID());
}

// Bag audit (2026-11-25, the user: "inventories filling up ... multiple
// copies of low level equipment, crystals, junk not sold"): across 916 bots,
// 20,988 spare copies of gear (Shell Shields by the thousand), 8,200 slots of
// ammunition nobody used, ~16 inventory slots each of crystals, and junk
// that never left. The rules below: one copy of a piece (two of what pairs),
// ammunition only for a job it plays, crystals only for crafters, junk gone.

// A crafter: any craft past level 5 (RealSkills holds level x 10; the crafts
// are skills 49 Woodworking .. 56 Cooking).
auto isCrafter(CCharEntity* PChar) -> bool
{
    for (uint16 skill = 49; skill <= 56; ++skill)
    {
        if (PChar->RealSkills.skill[skill] >= 50)
        {
            return true;
        }
    }
    return false;
}

// How many copies of a piece are worth keeping: two of what pairs (rings,
// earrings, a weapon it can hold in either hand), one of anything else.
auto copiesToKeep(CItemEquipment* PEquip) -> uint8
{
    const auto slots = PEquip->getEquipSlotId();
    const auto has   = [slots](uint8 slot)
    {
        return (slots & (1 << slot)) != 0;
    };
    const bool pairs = (has(SLOT_EAR1) && has(SLOT_EAR2)) || (has(SLOT_RING1) && has(SLOT_RING2)) || (has(SLOT_MAIN) && has(SLOT_SUB));
    // Ammunition and bait: two stacks (every job can hold a Shell Bug - 1,073
    // spare stacks of them, 922 of Crossbow Bolts, 906 of Rotten Meat sat in
    // the wardrobes after the first clear-out).
    return pairs || slots == (1 << SLOT_AMMO) ? 2 : 1;
}

// A copy past copiesToKeep that can go: plain gear (not augmented - each of
// those is its own - nor ammunition, which is used up), not kept by its
// sponsor (a "keep" tag or a gear set keeps every copy), not a stocked item.
auto mayShedCopies(CCharEntity* PChar, CItem* PItem) -> CItemEquipment*
{
    auto* PEquip = dynamic_cast<CItemEquipment*>(PItem);
    if (PEquip == nullptr || PEquip->getAugment(0) != 0 || PItem->isType(ITEM_LINKSHELL) || sponsorKeeps(PChar->id, PItem->getID()) || isStockedKeeper(PItem->getID()) ||
        bagRule(PChar, "WB_R_SPARE") == 1)
    {
        return nullptr;
    }
    return PEquip;
}

auto isSellable(CItem* PItem) -> bool
{
    return !PItem->hasFlag(ItemFlag::NoSale) && PItem->getBasePrice() > 0;
}

auto lootValue(CItem* PItem) -> uint32
{
    return isSellable(PItem) ? PItem->getBasePrice() * PItem->getQuantity() : 0;
}

// ---- vendors ----

std::unordered_map<uint16, std::vector<position_t>> g_vendors;

// A public place in the zone to judge reachability from: the zone line or
// city landmark (home point, Mog House exit, auction house) nearest `around`.
auto publicReference(CZone* PZone, const position_t& around) -> Maybe<position_t>
{
    Maybe<position_t> best;
    float             bestDist = std::numeric_limits<float>::max();
    const auto        consider = [&](const position_t& pos)
    {
        const float d = distance(pos, around, true);
        if (d < bestDist)
        {
            bestDist = d;
            best     = pos;
        }
    };

    for (const auto& line : GetBotZoneLines(PZone->GetID()))
    {
        consider(line.origin);
    }

    for (const auto& spot : GetBotSocialSpots(PZone->GetID()))
    {
        consider(spot.pos);
    }

    if (best)
    {
        if (const auto floor = PZone->navMesh()->findClosestValidPoint(*best))
        {
            return floor;
        }
    }

    return best;
}

// Where a customer stands to talk to a shop NPC. Shopkeepers stand behind
// their counters, and the navmesh often covers the counter top (and joins it to
// the floor behind) - walking to the NPC's own position ends with the bot on
// the counter. Instead: a walkable floor point a few yalms from the NPC, at its
// own floor height, that the walk in from the public part of the zone reaches
// without climbing anything on the last stretch (pathPeak near the spot) - so
// the customer side, not the shopkeeper's side. Only the last stretch counts:
// the way there can cross bridges and stairs. Tried from the way the NPC faces
// outward, around both sides. nullopt if there's no such spot - the bot then
// doesn't use that shop at all (better than climbing onto the counter).
auto customerSpot(CZone* PZone, const CBaseEntity* PNpc) -> Maybe<position_t>
{
    const position_t& npc = PNpc->loc.p;
    if (PZone == nullptr || PZone->navMesh() == nullptr)
    {
        return npc;
    }

    constexpr float kMaxClimb    = 0.5f; // the last stretch rising this far above the spot is climbing something
    constexpr float kLastStretch = 6.0f; // yalms before the spot that must be climb-free

    const auto reference = publicReference(PZone, npc);
    const auto walkable  = [&](const position_t& spot) -> bool
    {
        if (!reference)
        {
            return true; // nothing to judge by - trust the height check alone
        }

        const auto peak = PZone->navMesh()->pathPeak(*reference, spot, kLastStretch);
        return peak && *peak >= spot.y - kMaxClimb;
    };

    constexpr std::array<float, 3> kDistances  = { 2.5f, 3.5f, 4.0f }; // + walk slack, inside the 6y shop reach
    constexpr std::array<int, 9>   kTurns      = { 0, 16, -16, 32, -32, 64, -64, 96, -96 }; // rotation units (256 = full turn)
    constexpr float                kMaxSnap    = 1.0f;                                       // the floor must be right there
    constexpr float                kMaxHeight  = 0.6f;                                       // same floor as the NPC

    for (const int turn : kTurns)
    {
        const auto  rotation = static_cast<uint8>(npc.rotation + turn);
        const float radians  = 2.0f * static_cast<float>(M_PI) - rotationToRadian(rotation);

        for (const float dist : kDistances)
        {
            position_t probe = npc;
            probe.x += cosf(radians) * dist;
            probe.z += sinf(radians) * dist;

            const auto floor = PZone->navMesh()->findClosestValidPoint(probe);
            if (!floor)
            {
                continue;
            }

            if (distance(*floor, probe, true) <= kMaxSnap && std::abs(floor->y - npc.y) <= kMaxHeight && walkable(*floor))
            {
                position_t spot = *floor;
                spot.rotation   = worldAngle(spot, npc); // facing the shopkeeper
                return spot;
            }
        }
    }

    // Nowhere a customer can stand without climbing - say so once, and skip it.
    ShowWarningFmt("botutils: no customer spot at shop NPC {} in {} - bots won't use it", PNpc->getName(), PZone->getName());
    return std::nullopt;
}

auto withinVendorReach(CCharEntity* PChar) -> bool
{
    for (const auto& pos : GetBotVendors(static_cast<uint16>(PChar->getZone())))
    {
        if (distance(PChar->loc.p, pos) <= kVendorReachYalms)
        {
            return true;
        }
    }

    return false;
}

} // namespace

auto GetBotFreeSlots(uint32 charId) -> uint8
{
    auto* PChar = liveBot(charId);
    return PChar ? PChar->getStorage(LOC_INVENTORY)->GetFreeSlotsCount() : 0;
}

auto StackBotItems(uint32 charId) -> uint8
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr || PChar->isInEvent() || g_PMapEngine == nullptr)
    {
        return 0;
    }

    static const std::array<CONTAINER_ID, 4> kCarried = { LOC_INVENTORY, LOC_MOGSATCHEL, LOC_MOGSACK, LOC_MOGCASE };

    auto& packets = g_PMapEngine->networking().packetSystem();
    int   freed   = 0;

    for (const auto containerId : kCarried)
    {
        auto* PContainer = PChar->getStorage(containerId);
        if (PContainer == nullptr || PContainer->GetSize() == 0)
        {
            continue;
        }

        // The handler treats a second sort within 1s as a "lightluggage" bot
        // and eventually logs the character out - never sort that fast.
        if (timer::now() < PContainer->LastSortingTime + 2s)
        {
            continue;
        }

        const int before = PContainer->GetFreeSlotsCount();

        CBasicPacket packet;
        packet.setType(static_cast<uint16>(GP_CLI_COMMAND_ITEM_STACK::packetId));
        packet.setSize(sizeof(GP_CLI_COMMAND_ITEM_STACK));
        packet.setSequence(0);
        packet.as<GP_CLI_COMMAND_ITEM_STACK>()->Category = static_cast<uint32>(containerId);
        packets.dispatch(packet.getType(), PChar->PSession, PChar, packet);

        freed += std::max(0, PContainer->GetFreeSlotsCount() - before);
    }

    return static_cast<uint8>(std::min(freed, 255));
}

auto TossBotJunk(uint32 charId, uint32 maxValue, uint8 wantFree) -> uint8
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr)
    {
        return 0;
    }

    auto*      PInventory = PChar->getStorage(LOC_INVENTORY);
    const auto equipped   = equippedItems(PChar);

    std::vector<std::pair<uint32, uint8>> junk; // value, slot
    for (uint8 i = 1; i <= PInventory->GetSize(); ++i)
    {
        auto* PItem = PInventory->GetItem(i);
        if (PItem != nullptr && !isKeeper(PChar, PItem, equipped) && !isKeptLoot(PChar, PItem) && lootValue(PItem) < maxValue)
        {
            junk.emplace_back(lootValue(PItem), i);
        }
    }

    std::sort(junk.begin(), junk.end());

    uint8 tossed = 0;
    for (const auto& [value, slot] : junk)
    {
        if (PInventory->GetFreeSlotsCount() >= wantFree)
        {
            break;
        }

        auto tx = ItemClaimTransaction::start(PChar);
        auto* PItem = PInventory->GetItem(slot);
        if (PItem == nullptr)
        {
            continue;
        }

        const auto itemId   = PItem->getID();
        const auto quantity = PItem->getQuantity();
        const auto name     = HumanName(PItem->getName());
        if (tx && tx->take(LOC_INVENTORY, slot, quantity) && tx->commit())
        {
            ++tossed;
            LogBotEvent(PChar->id, BotLogLevel::Detail, "item", "tossed", std::format("{} threw away {} x{}", PChar->getName(), name, quantity),
                        std::format(R"({{"item_id":{},"item":"{}","quantity":{}}})", itemId, JsonEscape(name), quantity));
        }
    }

    return tossed;
}

// Elemental crystals: far more drop than the market takes (every bot carries
// them). A crafter keeps a stack of each - the fullest - to craft with or
// list (worldbots_ah.lua); a vendor takes the rest, and everything from a bot
// that doesn't craft (two stacks of all eight held 16 of 80 inventory slots
// on every bot - 188,000 crystals). The inventory slots held back.
static auto crystalReserve(CCharEntity* PChar, CItemContainer* PInventory) -> std::unordered_set<uint8>
{
    const auto   rule                  = bagRule(PChar, "WB_R_CRYS");
    const uint32 kCrystalReserveStacks = rule == 1 ? 0 : rule == 2 ? 1 : rule == 3 ? 2 : (isCrafter(PChar) ? 1 : 0);
    if (kCrystalReserveStacks == 0)
    {
        return {};
    }

    std::vector<std::pair<uint32, uint8>> crystals; // quantity, slot
    for (uint8 i = 1; i <= PInventory->GetSize(); ++i)
    {
        if (auto* PItem = PInventory->GetItem(i); PItem != nullptr && PItem->getID() >= 4096 && PItem->getID() <= 4103)
        {
            crystals.emplace_back(PItem->getQuantity(), i);
        }
    }

    std::sort(crystals.begin(), crystals.end(), std::greater<>());

    std::unordered_set<uint8>          reserved;
    std::unordered_map<uint16, uint32> keptStacks;
    for (const auto& [quantity, slot] : crystals)
    {
        const auto id = PInventory->GetItem(slot)->getID();
        if (keptStacks[id] < kCrystalReserveStacks)
        {
            ++keptStacks[id];
            reserved.insert(slot);
        }
    }

    return reserved;
}

auto GetBotSellableValue(uint32 charId) -> uint32
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr)
    {
        return 0;
    }

    auto*      PInventory = PChar->getStorage(LOC_INVENTORY);
    const auto equipped   = equippedItems(PChar);
    const auto reserved   = crystalReserve(PChar, PInventory);

    uint32 total = 0;
    for (uint8 i = 1; i <= PInventory->GetSize(); ++i)
    {
        auto* PItem = PInventory->GetItem(i);
        if (PItem != nullptr && !reserved.contains(i) && !isKeeper(PChar, PItem, equipped) && !isKeptLoot(PChar, PItem))
        {
            total += lootValue(PItem);
        }
    }

    return total;
}

auto GetBotSurplusGear(uint32 charId) -> std::vector<std::pair<uint16, uint8>>
{
    std::vector<std::pair<uint16, uint8>> out;
    auto* PChar = liveBot(charId);
    if (PChar == nullptr)
    {
        return out;
    }

    // The jobs it has levelled (10+): gear any of them wears stays (its other
    // mains' and subjobs' sets).
    uint32 levelled = 0;
    for (uint8 job = 1; job < MAX_JOBTYPE; ++job)
    {
        if (PChar->jobs.job[job] >= 10)
        {
            levelled |= 1u << (job - 1);
        }
    }

    auto*      PInventory = PChar->getStorage(LOC_INVENTORY);
    const auto equipped   = equippedItems(PChar);
    for (uint8 i = 1; i <= PInventory->GetSize(); ++i)
    {
        auto* PItem  = PInventory->GetItem(i);
        auto* PEquip = dynamic_cast<CItemEquipment*>(PItem);
        if (PEquip == nullptr || PItem->isBusy() || isFishingGear(PItem) || PItem->isType(ITEM_LINKSHELL))
        {
            continue;
        }
        if (PItem->hasFlag(ItemFlag::Rare) || PItem->hasFlag(ItemFlag::Exclusive) || PEquip->getAugment(0) != 0)
        {
            continue;
        }
        if ((PEquip->getJobs() & levelled) != 0 || isKeeper(PChar, PItem, equipped))
        {
            continue;
        }
        out.emplace_back(PItem->getID(), i);
    }

    return out;
}

auto SellBotItems(uint32 charId) -> BotSaleResult
{
    BotSaleResult result;

    auto* PChar = liveBot(charId);
    if (PChar == nullptr || !withinVendorReach(PChar))
    {
        return result;
    }

    StackBotItems(charId); // whole stacks first, so the crystal reserve is counted in full ones

    auto*      PInventory = PChar->getStorage(LOC_INVENTORY);
    const auto equipped   = equippedItems(PChar);
    const auto reserved   = crystalReserve(PChar, PInventory);

    // Copies held of each piece, everywhere (a spare in the inventory sells
    // even though it's gear for its job - ClearOutBotStorage brings valuable
    // spares here).
    std::unordered_map<uint16, uint8> held;
    for (const auto loc : kAllBags)
    {
        auto* PBag = PChar->getStorage(loc);
        for (uint8 slot = 1; PBag != nullptr && slot <= PBag->GetSize(); ++slot)
        {
            if (auto* PHeld = PBag->GetItem(slot))
            {
                ++held[PHeld->getID()];
            }
        }
    }

    for (uint8 i = 1; i <= PInventory->GetSize(); ++i)
    {
        auto* PItem = PInventory->GetItem(i);
        if (PItem == nullptr || reserved.contains(i) || PItem->isBusy() || equipped.contains(PItem) || !isSellable(PItem))
        {
            continue;
        }

        auto*      PSpare = mayShedCopies(PChar, PItem);
        const bool spare  = PSpare != nullptr && held[PItem->getID()] > copiesToKeep(PSpare) && !PItem->hasFlag(ItemFlag::Rare);
        if (!spare && (isKeeper(PChar, PItem, equipped) || isKeptLoot(PChar, PItem)))
        {
            continue;
        }
        if (spare)
        {
            --held[PItem->getID()];
        }

        // Same transaction shape as GP_CLI_COMMAND_SHOP_SELL_SET, at base price.
        const uint32 quantity = PItem->getQuantity();
        const uint32 gil      = PItem->getBasePrice() * quantity;

        auto tx = ItemClaimTransaction::start(PChar);
        if (tx && tx->take(LOC_INVENTORY, i, quantity) && tx->earn(gil) && tx->commit())
        {
            ++result.sold;
            result.gil += gil;
        }
    }

    if (result.sold > 0)
    {
        LogBotEvent(PChar->id, BotLogLevel::Notable, "item", "sold",
                    std::format("{} sold {} stack{} of loot to a vendor for {} gil", PChar->getName(), result.sold, result.sold == 1 ? "" : "s", result.gil),
                    std::format(R"({{"stacks":{},"gil":{}}})", result.sold, result.gil));
    }

    return result;
}

// Any shopkeeper buys loot: the same shops bots buy from (xi.shop.general and
// xi.shop.nation - Port Bastok's are all nation shops), at their customer spots.
auto GetBotVendors(uint16 zoneId) -> std::vector<position_t>
{
    if (const auto it = g_vendors.find(zoneId); it != g_vendors.end())
    {
        return it->second;
    }

    std::vector<position_t> vendors;
    for (const auto& shop : GetBotShops(zoneId))
    {
        vendors.push_back(shop.pos);
    }

    g_vendors[zoneId] = vendors;
    return vendors;
}

namespace
{

constexpr std::array<SLOTTYPE, 2> kWeaponSlots = { SLOT_MAIN, SLOT_SUB };

// Armour/accessory slots a gear set swaps (weapons, ranged and ammo excluded).
constexpr std::array<SLOTTYPE, 12> kSetSlots = {
    SLOT_HEAD, SLOT_BODY, SLOT_HANDS, SLOT_LEGS, SLOT_FEET, SLOT_NECK,
    SLOT_WAIST, SLOT_EAR1, SLOT_EAR2, SLOT_RING1, SLOT_RING2, SLOT_BACK,
};

struct PlannedItem
{
    uint8  container{};
    uint8  slot{}; // 0 = nothing planned for this equip slot
    uint16 itemId{};
};

using GearSetPlan = std::array<PlannedItem, SLOT_BACK + 1>;

std::unordered_map<uint32, std::unordered_map<std::string, GearSetPlan>> g_gearPlans;

// The weights each bot's plans were made with (for judging shop items).
std::unordered_map<uint32, std::vector<std::pair<std::string, BotGearWeights>>> g_gearWeights;
std::unordered_map<uint32, std::string>                                         g_gearWeaponSet;

// Each rank a weapon type sits below the job's best one costs this much of
// its score: a Warrior (great axe A+, axe A, scythe/great sword A-, sword B+,
// club B) weighs them 1, 0.8, 0.64, 0.51, 0.41 - it fights with axes, and a
// club has to hit far harder to get a look in.
constexpr float kRankStepFactor = 0.8f;

// Hand-to-hand with Martial Arts (MNK/PUP, or a MNK subjob) counts as a
// strong weapon type for anyone who can use it at all.
constexpr float kMartialArtsAptitude = 0.8f;

auto isMeleeSkill(uint8 skill) -> bool
{
    return skill >= static_cast<uint8>(xi::SkillType::HandToHand) && skill <= static_cast<uint8>(xi::SkillType::Staff);
}

// The job's best (lowest) melee skill rank, 0 if it has none.
auto bestMeleeRank(xi::Job job) -> uint8
{
    uint8 best = 0;
    for (uint8 i = static_cast<uint8>(xi::SkillType::HandToHand); i <= static_cast<uint8>(xi::SkillType::Staff); ++i)
    {
        const auto rank = battleutils::GetSkillRank(static_cast<xi::SkillType>(i), job);
        if (rank != 0 && (best == 0 || rank < best))
        {
            best = rank;
        }
    }

    return best;
}

// How well a job handles a weapon type, by its skill rank there against its
// best melee rank (1 = its best weapon type, 0 = one it has no skill in).
// Without it, raw damage per delay sends a Warrior after whatever weapon hits
// hardest, axe or not.
auto rankAptitude(xi::Job job, uint8 skill, bool martialArts) -> float
{
    if (!isMeleeSkill(skill))
    {
        return 1.0f; // not a melee weapon type (grips, instruments...)
    }

    const auto rank = battleutils::GetSkillRank(static_cast<xi::SkillType>(skill), job);
    const auto best = bestMeleeRank(job);
    if (rank == 0 || best == 0)
    {
        return best == 0 ? 1.0f : 0.0f;
    }

    float aptitude = std::pow(kRankStepFactor, static_cast<float>(rank - best));
    if (martialArts && skill == static_cast<uint8>(xi::SkillType::HandToHand))
    {
        aptitude = std::max(aptitude, kMartialArtsAptitude);
    }

    return aptitude;
}

// The weapon types each job is played with - its signature weapon first, then
// a second it's also known for (DRK: scythe, then great sword). A job fights
// with these in the vast majority of cases: anything else has to hit far
// harder to get a look in (kOffWeaponFactor), so a Samurai swings a great
// katana, not the club that dropped last.
constexpr float kSecondWeaponAptitude = 0.85f;
constexpr float kOffWeaponFactor      = 0.3f;

auto jobWeapons(xi::Job job) -> std::array<xi::SkillType, 2>
{
    using S = xi::SkillType;
    switch (job)
    {
        case xi::Job::WAR: return { S::GreatAxe, S::Axe };
        case xi::Job::MNK: return { S::HandToHand, S::None };
        case xi::Job::WHM: return { S::Club, S::Staff };
        case xi::Job::BLM: return { S::Staff, S::Club };
        case xi::Job::RDM: return { S::Sword, S::Dagger };
        case xi::Job::THF: return { S::Dagger, S::None };
        case xi::Job::PLD: return { S::Sword, S::None };
        case xi::Job::DRK: return { S::Scythe, S::GreatSword };
        case xi::Job::BST: return { S::Axe, S::None };
        case xi::Job::BRD: return { S::Dagger, S::None };
        case xi::Job::RNG: return { S::Dagger, S::Axe };
        case xi::Job::SAM: return { S::GreatKatana, S::None };
        case xi::Job::NIN: return { S::Katana, S::None };
        case xi::Job::DRG: return { S::Polearm, S::None };
        case xi::Job::SMN: return { S::Staff, S::None };
        case xi::Job::BLU: return { S::Sword, S::None };
        case xi::Job::COR: return { S::Sword, S::Dagger };
        case xi::Job::PUP: return { S::HandToHand, S::None };
        case xi::Job::DNC: return { S::Dagger, S::None };
        case xi::Job::SCH: return { S::Staff, S::Club };
        case xi::Job::GEO: return { S::Club, S::None };
        case xi::Job::RUN: return { S::GreatSword, S::None };
        default: return { S::None, S::None };
    }
}

auto isJobWeapon(xi::Job job, uint8 skill) -> bool
{
    const auto weapons = jobWeapons(job);
    return weapons[0] != xi::SkillType::None &&
           (static_cast<uint8>(weapons[0]) == skill || static_cast<uint8>(weapons[1]) == skill);
}

// rankAptitude, with the job's own weapon types put first: 1 for its
// signature type, kSecondWeaponAptitude for its second, and anything else
// kOffWeaponFactor of its rank aptitude.
auto jobWeaponAptitude(xi::Job job, uint8 skill, bool martialArts) -> float
{
    if (!isMeleeSkill(skill))
    {
        return 1.0f;
    }

    const auto weapons = jobWeapons(job);
    if (weapons[0] == xi::SkillType::None)
    {
        return rankAptitude(job, skill, martialArts);
    }

    if (static_cast<uint8>(weapons[0]) == skill)
    {
        return 1.0f;
    }

    if (static_cast<uint8>(weapons[1]) == skill)
    {
        return kSecondWeaponAptitude;
    }

    return kOffWeaponFactor * rankAptitude(job, skill, martialArts);
}

auto weaponAptitude(CCharEntity* PChar, CItemWeapon* PWeapon) -> float
{
    if (PChar == nullptr)
    {
        return 1.0f;
    }

    return jobWeaponAptitude(PChar->GetMJob(), static_cast<uint8>(PWeapon->getSkillType()), PChar->getMod(xi::Mod::MARTIAL_ARTS) > 0);
}

// Does the bot carry (where it can equip from) a weapon of its job's own
// types that it can wear now? (Whether it's any good is judged by damage -
// GetBotWeaponScore, worldbots_gear.lua.) MNK/PUP fight with their fists, so
// never short.
auto carriesJobWeapon(CCharEntity* PChar) -> bool
{
    const auto job = PChar->GetMJob();
    if (job == xi::Job::MNK || job == xi::Job::PUP || jobWeapons(job)[0] == xi::SkillType::None)
    {
        return true;
    }

    if (auto* PMain = dynamic_cast<CItemWeapon*>(PChar->getEquip(SLOT_MAIN)); PMain && isJobWeapon(job, static_cast<uint8>(PMain->getSkillType())))
    {
        return true;
    }

    for (const auto containerId : kEquipContainers)
    {
        auto* PContainer = PChar->getStorage(containerId);
        if (PContainer == nullptr)
        {
            continue;
        }

        for (uint8 i = 1; i <= PContainer->GetSize(); ++i)
        {
            auto* PWeapon = dynamic_cast<CItemWeapon*>(PContainer->GetItem(i));
            if (PWeapon != nullptr && (PWeapon->getEquipSlotId() & (1 << SLOT_MAIN)) != 0 &&
                isJobWeapon(job, static_cast<uint8>(PWeapon->getSkillType())) && canWear(PChar, PWeapon))
            {
                return true;
            }
        }
    }

    return false;
}

// Damage per delay, as the engine fights with it, per 240 delay (a Bronze
// Sword: 6 damage / 231 delay = 6.2). Real delay, not getDelay's milliseconds -
// in those, damage counted for a sixteenth of what the stat weights expect and
// an ATT+3 Cesti out-scored a Mythril Dagger. Hand-to-hand: both fists swing
// each round, each adding the natural bonus from H2H skill (skill * 0.11 + 3),
// and Martial Arts (in delay units) cuts the delay.
auto weaponDamagePerDelay(CItemWeapon* PWeapon, uint16 h2hSkill, int16 martialArts) -> float
{
    float damage = PWeapon->getDamage();
    float delay  = PWeapon->getBaseDelay();

    if (PWeapon->getSkillType() == xi::SkillType::HandToHand)
    {
        damage = (damage + std::floor(h2hSkill * 0.11f + 3.0f)) * 2.0f;
        delay -= martialArts;
    }

    return damage * 240.0f / std::max(delay, 1.0f);
}

// Martial Arts (delay units) from a MNK subjob of this level - the trait's
// tiers (traits table): 80 at 1, then +20 at 16, 31, 46, 61 and 75.
auto subjobMartialArts(uint8 mnkLevel) -> int16
{
    int16 value = 0;
    for (const auto [level, amount] : { std::pair<uint8, int16>{ 1, 80 }, { 16, 100 }, { 31, 120 }, { 46, 140 }, { 61, 160 }, { 75, 180 } })
    {
        if (mnkLevel >= level)
        {
            value = amount;
        }
    }

    return value;
}

// A weapon's damage as a hit deals it: fists add the hand-to-hand base.
auto weaponHitDamage(CItemWeapon* PWeapon, uint16 h2hSkill) -> float
{
    float damage = PWeapon->getDamage();
    if (PWeapon->getSkillType() == xi::SkillType::HandToHand)
    {
        damage += std::floor(h2hSkill * 0.11f + 3.0f);
    }

    return std::max(damage, 1.0f);
}

constexpr float kLevelTieBreak = 0.0005f;

// PChar (optional): weigh a weapon's damage by the job's skill with it.
auto weightedScore(CItemEquipment* PItem, const BotGearWeights& weights, CCharEntity* PChar = nullptr) -> float
{
    float score = 0.0f;
    for (const auto& [mod, weight] : weights.mods)
    {
        score += weight * PItem->getModifier(static_cast<xi::Mod>(mod));
    }

    if (auto* PWeapon = dynamic_cast<CItemWeapon*>(PItem); PWeapon && weights.weaponDps != 0.0f)
    {
        const uint16 h2hSkill    = PChar ? PChar->GetSkill(xi::SkillType::HandToHand) : 0;
        const int16  martialArts = PChar ? PChar->getMod(xi::Mod::MARTIAL_ARTS) : 0;
        score += weights.weaponDps * weaponDamagePerDelay(PWeapon, h2hSkill, martialArts) * weaponAptitude(PChar, PWeapon);
    }

    if (auto* PWeapon = dynamic_cast<CItemWeapon*>(PItem); PWeapon && weights.weaponDamage != 0.0f)
    {
        const uint16 h2hSkill = PChar ? PChar->GetSkill(xi::SkillType::HandToHand) : 0;
        score += weights.weaponDamage * weaponHitDamage(PWeapon, h2hSkill) * weaponAptitude(PChar, PWeapon);
    }

    // Tie-break only: newer gear over gear with the same stats. Small enough
    // that it never outweighs a real stat (a level 49 earring with nothing
    // the job uses must not beat a level 10 one with ACC+1).
    return score + kLevelTieBreak * PItem->getReqLvl();
}

// A set's weights with the physical damage model applied (dpsPerPercent):
// everything relative to the weapon in its main hand now (or its fists).
//   weapon: +1% damage/delay over the current one = +1% DPS, and +1% damage
//           another +0.5% (weapon skills, half of a melee job's damage),
//   STR:    +1 STR ~ +1/4 weapon damage, so +25/D % - on top of the STR
//           weight Lua gives it for the attack it adds.
// How often the bot hits a tough monster (three levels above it - what it
// levels on, where the hit rate matters), with what it wears now
// (scripts/combat/physical_hit_rate.lua: 75% + (ACC - EVA) / 2, 20-95%).
// Monster evasion: mobutils GetBaseDefEva (rank C, a typical job) + AGI / 2.
auto estimatedHitRate(CCharEntity* PChar) -> float
{
    const float level   = static_cast<float>(PChar->GetMLevel()) + 3.0f;
    const float baseEva = level > 50.0f ? 142.0f + (level - 50.0f) * 4.8f : 5.0f + (level - 1.0f) * 2.8f;
    const float mobAgi  = 4.0f + level * 0.5f;
    const float eva     = baseEva + mobAgi / 2.0f;
    const float acc     = static_cast<float>(PChar->ACC(0, 0));
    return std::clamp(0.75f + (acc - eva) / 200.0f, 0.2f, 0.95f);
}

// No MP pool (MNK/WAR and the like): MP and what restores it are worth nothing.
auto withoutUnusedMp(CCharEntity* PChar, const BotGearWeights& base) -> BotGearWeights
{
    if (PChar->GetMaxMP() > 0)
    {
        return base;
    }

    BotGearWeights weights = base;
    for (const auto mod : { xi::Mod::MP, xi::Mod::MPP, xi::Mod::REFRESH, xi::Mod::MPHEAL, xi::Mod::CONSERVE_MP, xi::Mod::CONVMPTOHP })
    {
        weights.mods.erase(static_cast<uint16>(mod));
    }

    return weights;
}

auto physicalWeights(CCharEntity* PChar, const BotGearWeights& input) -> BotGearWeights
{
    const BotGearWeights base = withoutUnusedMp(PChar, input);
    if (base.dpsPerPercent <= 0.0f && base.hpAtHitCap <= 0.0f)
    {
        return base;
    }

    const float hitRate = estimatedHitRate(PChar);

    if (base.dpsPerPercent <= 0.0f)
    {
        BotGearWeights weights = base;
        weights.mods[static_cast<uint16>(xi::Mod::HP)] = base.hpAtHitCap * std::clamp((hitRate - 0.8f) / 0.1f, 0.1f, 1.0f);
        return weights;
    }

    auto* PMain = dynamic_cast<CItemWeapon*>(PChar->m_Weapons[SLOT_MAIN]);
    if (PMain == nullptr)
    {
        return base;
    }

    const uint16 h2hSkill = PChar->GetSkill(xi::SkillType::HandToHand);
    const float  perDelay = std::max(weaponDamagePerDelay(PMain, h2hSkill, PChar->getMod(xi::Mod::MARTIAL_ARTS)), 1.0f);
    const float  damage   = weaponHitDamage(PMain, h2hSkill);
    const float  u        = base.dpsPerPercent;

    BotGearWeights weights = base;
    weights.weaponDps      = u * 100.0f / perDelay;
    weights.weaponDamage   = u * 50.0f / damage;
    weights.mods[static_cast<uint16>(xi::Mod::STR)] += u * 25.0f / damage;

    // Accuracy by how often it hits now: +1 ACC = +0.5% hit rate, so
    // (0.5% / hit rate) x 1.5 more damage (TP too) - worth most when it misses
    // a lot. Hitting comes first, whatever the job: at least the melee
    // emphasis, and still a first-rank stat at the estimated cap (harder
    // monsters, evasion buffs, an estimate): ACC+1 ATT-2 beats nothing.
    // DEX: 0.75 ACC here, plus a little crit.
    const float accU   = std::max(u, 1.6f);
    const float accW   = std::max(accU * 0.75f / hitRate, 0.65f * accU);
    weights.mods[static_cast<uint16>(xi::Mod::ACC)] = accW;
    weights.mods[static_cast<uint16>(xi::Mod::DEX)] = 0.75f * accW + 0.2f * u;

    if (base.hpAtHitCap > 0.0f)
    {
        weights.mods[static_cast<uint16>(xi::Mod::HP)] = base.hpAtHitCap * std::clamp((hitRate - 0.8f) / 0.1f, 0.1f, 1.0f);
    }

    return weights;
}

auto planSet(CCharEntity* PChar, const BotGearWeights& weights) -> GearSetPlan
{
    GearSetPlan             plan{};
    std::unordered_set<CItem*> used;

    const auto rawScore = [&weights](CItemEquipment* PItem)
    {
        return weightedScore(PItem, weights);
    };

    for (const auto slot : kSetSlots)
    {
        float       bestScore = -std::numeric_limits<float>::infinity();
        PlannedItem best{};
        CItem*      bestItem = nullptr;

        for (const auto containerId : kEquipContainers)
        {
            auto* PContainer = PChar->getStorage(containerId);
            if (PContainer == nullptr)
            {
                continue;
            }

            for (uint8 i = 1; i <= PContainer->GetSize(); ++i)
            {
                auto* PItem = dynamic_cast<CItemEquipment*>(PContainer->GetItem(i));
                if (PItem == nullptr || used.contains(PItem) || (PItem->getEquipSlotId() & (1 << slot)) == 0 || !canWear(PChar, PItem))
                {
                    continue;
                }

                const float score = rawScore(PItem) - hiddenSlotsCost(PChar, PItem, rawScore);
                if (weights.sparse && score <= kLevelTieBreak * PItem->getReqLvl())
                {
                    continue; // adds nothing this set is for
                }

                if (score > bestScore)
                {
                    bestScore = score;
                    best      = { containerId, i, PItem->getID() };
                    bestItem  = PItem;
                }
            }
        }

        if (bestItem != nullptr)
        {
            plan[slot] = best;
            used.insert(bestItem);
        }
    }

    // What a chosen Cloak (or the like) hides stays empty in the set: putting
    // a hat on would take the Cloak off.
    for (const auto slot : kSetSlots)
    {
        if (plan[slot].slot == 0)
        {
            continue;
        }

        auto* PItem = dynamic_cast<CItemEquipment*>(PChar->getStorage(plan[slot].container)->GetItem(plan[slot].slot));
        const uint16 hidden = PItem ? PItem->getRemoveSlotId() : 0;
        for (const auto other : kSetSlots)
        {
            if (other != slot && (hidden & (1 << other)) != 0)
            {
                plan[other] = {};
            }
        }
    }

    return plan;
}

// The other half of a paired slot (ears, rings), or the slot itself.
auto pairedSlot(SLOTTYPE slot) -> SLOTTYPE
{
    switch (slot)
    {
        case SLOT_EAR1:
            return SLOT_EAR2;
        case SLOT_EAR2:
            return SLOT_EAR1;
        case SLOT_RING1:
            return SLOT_RING2;
        case SLOT_RING2:
            return SLOT_RING1;
        default:
            return slot;
    }
}

// ── Dual wield ──────────────────────────────────────────────────────────────

// Bots whose style is two weapons (NIN, DNC, THF/NIN, BLU, some WAR/NIN):
// SetBotDualWieldFocus. They take a one-handed main over a two-handed one
// that's only a little better, and always a weapon over a shield.
std::unordered_set<uint32> g_dualWieldFocus;
// Keeps its shield whatever the off hand could hold (a Paladin tanking an
// endgame fight: the shield's blocks over a second weapon - SetBotShieldFirst).
std::unordered_set<uint32> g_shieldFirst;

// Off-hand weapons are only worth so much: the second weapon swings about as
// often but its damage counts for less (and it hits less often).
constexpr float kOffHandWorth = 0.6f;

// With the Dual Wield trait and a one-handed main weapon: the best one-handed
// weapon of its job's types for the off-hand, in place of a shield (unless
// the shield is worth more and dual wield isn't its style). Returns slots changed.
auto equipDualWield(CCharEntity* PChar, const BotGearWeights& weights) -> uint8
{
    if (!charutils::hasTrait(PChar, TRAIT_DUAL_WIELD) || g_shieldFirst.contains(PChar->id))
    {
        return 0;
    }

    const bool focus  = g_dualWieldFocus.contains(PChar->id);
    const auto score  = [&](CItemEquipment* PItem) { return weightedScore(PItem, weights, PChar); };
    const auto oneHanded = [&](CItem* PItem, SLOTTYPE slot) -> CItemWeapon*
    {
        auto* PWeapon = dynamic_cast<CItemWeapon*>(PItem);
        if (PWeapon == nullptr || PWeapon->isTwoHanded() || PWeapon->getSkillType() == xi::SkillType::HandToHand ||
            !isMeleeSkill(static_cast<uint8>(PWeapon->getSkillType())) || (PWeapon->getEquipSlotId() & (1 << slot)) == 0 ||
            !canWear(PChar, PWeapon))
        {
            return nullptr;
        }
        return PWeapon;
    };
    const auto bestOneHanded = [&](SLOTTYPE slot, CItem* except, uint8& container, uint8& index) -> float
    {
        float best = -1.0f;
        for (const auto containerId : kEquipContainers)
        {
            auto* PContainer = PChar->getStorage(containerId);
            if (PContainer == nullptr)
            {
                continue;
            }
            for (uint8 i = 1; i <= PContainer->GetSize(); ++i)
            {
                auto* PItem = PContainer->GetItem(i);
                if (PItem == except || PItem == PChar->getEquip(SLOT_RANGED) || PItem == PChar->getEquip(SLOT_AMMO))
                {
                    continue;
                }
                if (auto* PWeapon = oneHanded(PItem, slot); PWeapon && score(PWeapon) > best)
                {
                    best      = score(PWeapon);
                    container = containerId;
                    index     = i;
                }
            }
        }
        return best;
    };

    uint8 changed = 0;

    // A dual wielder with a two-handed main: a one-handed one instead, whenever
    // it has one - a dual-wield style (a /NIN Warrior) fights with two
    // one-handed weapons, not one big swing and wasted Dual Wield.
    auto* PMain = dynamic_cast<CItemWeapon*>(PChar->getEquip(SLOT_MAIN));
    if (focus && PMain != nullptr && PMain->isTwoHanded())
    {
        uint8       container = 0, index = 0;
        const float best      = bestOneHanded(SLOT_MAIN, nullptr, container, index);
        if (best > 0.0f)
        {
            charutils::EquipItem(PChar, index, SLOT_MAIN, container);
            ++changed;
            PMain = dynamic_cast<CItemWeapon*>(PChar->getEquip(SLOT_MAIN));
        }
    }

    if (PMain == nullptr || PMain->isTwoHanded() || PMain->getSkillType() == xi::SkillType::HandToHand)
    {
        return changed;
    }

    uint8       container = 0, index = 0;
    const float best      = bestOneHanded(SLOT_SUB, PMain, container, index);
    if (best <= 0.0f)
    {
        return changed;
    }

    auto* PCurrent = PChar->getEquip(SLOT_SUB);
    if (PCurrent == PChar->getStorage(container)->GetItem(index))
    {
        return changed;
    }

    const bool  currentIsWeapon = dynamic_cast<CItemWeapon*>(PCurrent) != nullptr && !PCurrent->IsShield();
    const float current         = PCurrent ? score(PCurrent) * (currentIsWeapon ? kOffHandWorth : 1.0f) : 0.0f;
    if (focus || best * kOffHandWorth > current)
    {
        auto* PItem = PChar->getStorage(container)->GetItem(index);
        charutils::EquipItem(PChar, index, SLOT_SUB, container);
        if (PChar->getEquip(SLOT_SUB) == PItem)
        {
            ++changed;
            const auto name = HumanName(PItem->getName());
            if (firstTimeGear(PChar->id, PItem->getID(), 0))
            LogBotEvent(PChar->id, BotLogLevel::Notable, "gear", "equipped", std::format("{} equipped {} in their off hand", PChar->getName(), name),
                        std::format(R"({{"item_id":{},"item":"{}","slot":{}}})", PItem->getID(), JsonEscape(name), static_cast<uint8>(SLOT_SUB)));
        }
    }

    return changed;
}

// ── Ranged weapons and ammo ─────────────────────────────────────────────────

auto isRangedSkill(xi::SkillType skill) -> bool
{
    return skill == xi::SkillType::Archery || skill == xi::SkillType::Marksmanship || skill == xi::SkillType::Throwing;
}

// Can the job use this ranged skill at all (it has a rank in it)?
auto jobHasRangedSkill(CCharEntity* PChar, xi::SkillType skill) -> bool
{
    return isRangedSkill(skill) && battleutils::GetMaxSkill(skill, PChar->GetMJob(), std::max<uint8>(PChar->GetMLevel(), 1)) > 0;
}

// Does this ammo go with this ranged weapon? As charutils::EquipItem rules it:
// the same skill, and for anything but archery (any bow takes any arrow) the
// same sub-type (bolts for crossbows, bullets for guns).
auto ammoFits(const CItemWeapon* PRanged, const CItemWeapon* PAmmo) -> bool
{
    return PRanged != nullptr && PAmmo != nullptr && PRanged->getSkillType() == PAmmo->getSkillType() &&
           (PRanged->getSkillType() == xi::SkillType::Archery || PRanged->getSubSkillType() == PAmmo->getSubSkillType());
}

// Ranged damage per delay, per 240 delay: weapon + ammo damage over their delay.
auto rangedDamagePerDelay(const CItemWeapon* PRanged, const CItemWeapon* PAmmo) -> float
{
    const float damage = (PRanged ? PRanged->getDamage() : 0) + (PAmmo ? PAmmo->getDamage() : 0);
    const float delay  = (PRanged ? PRanged->getBaseDelay() : 0) + (PAmmo ? PAmmo->getBaseDelay() : 0);
    return damage * 240.0f / std::max(delay, 1.0f);
}

struct RangedPick
{
    uint8 rangedContainer{}, rangedSlot{}; // 0 slot = none
    uint8 ammoContainer{}, ammoSlot{};
    float score{ 0.0f };
};

// The best ranged set-up it carries: a ranged weapon with ammo that fits, a
// thrown weapon in the ranged slot, or thrown ammo on its own (shuriken,
// pebbles). By damage per delay, weighed by its skill rank in that type.
auto bestRanged(CCharEntity* PChar) -> RangedPick
{
    struct Held
    {
        uint8        container, slot;
        CItemWeapon* PWeapon;
    };
    std::vector<Held> ranged, ammo;

    const auto equipped = equippedItems(PChar);
    for (const auto containerId : kEquipContainers)
    {
        auto* PContainer = PChar->getStorage(containerId);
        if (PContainer == nullptr)
        {
            continue;
        }

        for (uint8 i = 1; i <= PContainer->GetSize(); ++i)
        {
            auto* PWeapon = dynamic_cast<CItemWeapon*>(PContainer->GetItem(i));
            if (PWeapon == nullptr || !jobHasRangedSkill(PChar, PWeapon->getSkillType()) || !canWear(PChar, PWeapon))
            {
                continue;
            }
            // Equipped items count only where they are (the ranged weapon in
            // the ranged slot...), never twice.
            if (equipped.contains(PWeapon) && PChar->getEquip(SLOT_RANGED) != PWeapon && PChar->getEquip(SLOT_AMMO) != PWeapon)
            {
                continue;
            }

            if ((PWeapon->getEquipSlotId() & (1 << SLOT_RANGED)) != 0)
            {
                ranged.push_back({ containerId, i, PWeapon });
            }
            else if ((PWeapon->getEquipSlotId() & (1 << SLOT_AMMO)) != 0)
            {
                ammo.push_back({ containerId, i, PWeapon });
            }
        }
    }

    const auto aptitude = [&](xi::SkillType skill)
    {
        const auto rank = battleutils::GetSkillRank(skill, PChar->GetMJob());
        return rank == 0 ? 0.0f : std::pow(kRankStepFactor, static_cast<float>(rank - 1) / 2.0f);
    };

    RangedPick best{};
    for (const auto& r : ranged)
    {
        if (r.PWeapon->getSkillType() == xi::SkillType::Throwing)
        {
            // Boomerangs and the like need no ammo.
            const float score = rangedDamagePerDelay(r.PWeapon, nullptr) * aptitude(r.PWeapon->getSkillType());
            if (score > best.score)
            {
                best = { r.container, r.slot, 0, 0, score };
            }
            continue;
        }

        for (const auto& a : ammo)
        {
            if (ammoFits(r.PWeapon, a.PWeapon))
            {
                const float score = rangedDamagePerDelay(r.PWeapon, a.PWeapon) * aptitude(r.PWeapon->getSkillType());
                if (score > best.score)
                {
                    best = { r.container, r.slot, a.container, a.slot, score };
                }
            }
        }
    }

    for (const auto& a : ammo)
    {
        if (a.PWeapon->getSkillType() == xi::SkillType::Throwing)
        {
            const float score = rangedDamagePerDelay(nullptr, a.PWeapon) * aptitude(xi::SkillType::Throwing);
            if (score > best.score)
            {
                best = { 0, 0, a.container, a.slot, score };
            }
        }
    }

    return best;
}

// Puts on its best ranged set-up (bestRanged). Leaves the ranged and ammo
// slots alone when it has none - stat ammo on a melee job stays. Returns how
// many slots changed.
auto equipRanged(CCharEntity* PChar) -> uint8
{
    // A Bard's instrument stays: its songs pick it (worldbots_songs.lua
    // instruments) - never swapped for darts or taken off.
    if (auto* PHeld = dynamic_cast<CItemWeapon*>(PChar->getEquip(SLOT_RANGED)); PHeld != nullptr)
    {
        const auto skill = PHeld->getSkillType();
        if ((skill == xi::SkillType::StringInstrument || skill == xi::SkillType::WindInstrument) &&
            battleutils::GetMaxSkill(skill, PChar->GetMJob(), std::max<uint8>(PChar->GetMLevel(), 1)) > 0)
        {
            return 0;
        }
    }

    // A Puppetmaster's Animator stays too: its automaton needs it
    // (worldbots_pets.lua) - Animator, Turbo Animator, Animator +1.
    if (auto* PHeld = PChar->getEquip(SLOT_RANGED); PHeld != nullptr && PChar->GetMJob() == xi::Job::PUP)
    {
        const auto id = PHeld->getID();
        if (id == 17857 || id == 17858 || id == 17859)
        {
            return 0;
        }
    }

    const auto pick = bestRanged(PChar);
    if (pick.score <= 0.0f)
    {
        return 0;
    }

    uint8      changed = 0;
    const auto put     = [&](SLOTTYPE slot, uint8 container, uint8 index)
    {
        auto* PItem = PChar->getStorage(container)->GetItem(index);
        if (PItem == nullptr || PChar->getEquip(slot) == PItem)
        {
            return;
        }
        charutils::EquipItem(PChar, index, slot, container);
        if (PChar->getEquip(slot) == PItem)
        {
            ++changed;
            const auto name = HumanName(PItem->getName());
            if (firstTimeGear(PChar->id, PItem->getID(), 0))
            LogBotEvent(PChar->id, BotLogLevel::Notable, "gear", "equipped", std::format("{} equipped {}", PChar->getName(), name),
                        std::format(R"({{"item_id":{},"item":"{}","slot":{}}})", PItem->getID(), JsonEscape(name), static_cast<uint8>(slot)));
        }
    };

    if (pick.rangedSlot != 0)
    {
        put(SLOT_RANGED, pick.rangedContainer, pick.rangedSlot);
    }
    else if (PChar->getEquip(SLOT_RANGED) != nullptr)
    {
        charutils::UnequipItem(PChar, SLOT_RANGED); // thrown ammo on its own
        ++changed;
    }

    if (pick.ammoSlot != 0)
    {
        put(SLOT_AMMO, pick.ammoContainer, pick.ammoSlot);
    }

    return changed;
}

// A copy of itemId it can wear, in a container it equips from, that the plan
// doesn't already use in another slot (two of the same ring: one each).
auto findWearable(CCharEntity* PChar, uint16 itemId, const GearSetPlan* plan, SLOTTYPE forSlot) -> PlannedItem
{
    for (const auto containerId : kEquipContainers)
    {
        auto* PContainer = PChar->getStorage(containerId);
        if (PContainer == nullptr)
        {
            continue;
        }

        for (uint8 i = 1; i <= PContainer->GetSize(); ++i)
        {
            auto* PItem = dynamic_cast<CItemEquipment*>(PContainer->GetItem(i));
            if (PItem == nullptr || PItem->getID() != itemId || (PItem->getEquipSlotId() & (1 << forSlot)) == 0 || !canWear(PChar, PItem))
            {
                continue;
            }

            bool taken = false;
            for (size_t other = 0; plan != nullptr && other < plan->size(); ++other)
            {
                taken = taken || (other != static_cast<size_t>(forSlot) && (*plan)[other].container == containerId && (*plan)[other].slot == i);
            }

            if (!taken)
            {
                return { containerId, i, itemId };
            }
        }
    }

    return {};
}

// Its sponsor's picks for the main job's armour sets: each chosen slot
// replaces the planner's pick (if it owns and can wear the item); the rest
// stay the planner's. What a chosen piece hides (a Cloak's head) is emptied.
void applySponsorSets(CCharEntity* PChar, std::unordered_map<std::string, GearSetPlan>& plans)
{
    const auto& prefs = sponsorPrefs(PChar->id);
    const auto  jobIt = prefs.sets.find(static_cast<uint8>(PChar->GetMJob()));
    if (jobIt == prefs.sets.end())
    {
        return;
    }

    for (auto& [name, plan] : plans)
    {
        const auto setIt = jobIt->second.find(name);
        if (setIt == jobIt->second.end())
        {
            continue;
        }

        for (const auto& [rawSlot, itemId] : setIt->second)
        {
            const auto slot = static_cast<SLOTTYPE>(rawSlot);
            if (std::find(kSetSlots.begin(), kSetSlots.end(), slot) == kSetSlots.end())
            {
                continue;
            }

            auto pick = findWearable(PChar, itemId, &plan, slot);
            if (pick.slot == 0)
            {
                // Its only copy is planned for the paired slot: move it here.
                const auto other = pairedSlot(slot);
                if (other != slot && plan[other].itemId == itemId)
                {
                    pick        = plan[other];
                    plan[other] = {};
                }
            }

            if (pick.slot == 0)
            {
                continue; // doesn't have it (or can't wear it yet): the planner's pick stands
            }

            plan[slot]          = pick;
            auto*        PItem  = dynamic_cast<CItemEquipment*>(PChar->getStorage(pick.container)->GetItem(pick.slot));
            const uint16 hidden = PItem ? PItem->getRemoveSlotId() : 0;
            for (const auto hiddenSlot : kSetSlots)
            {
                if (hiddenSlot != slot && (hidden & (1 << hiddenSlot)) != 0)
                {
                    plan[hiddenSlot] = {};
                }
            }
        }
    }
}

// Its sponsor's weapons for the main job (set "weapons": main, sub, ranged,
// ammo) - worn as soon as it owns them, over the planner's picks.
auto equipSponsorWeapons(CCharEntity* PChar) -> uint8
{
    const auto& prefs = sponsorPrefs(PChar->id);
    const auto  jobIt = prefs.sets.find(static_cast<uint8>(PChar->GetMJob()));
    if (jobIt == prefs.sets.end())
    {
        return 0;
    }

    const auto setIt = jobIt->second.find("weapons");
    if (setIt == jobIt->second.end())
    {
        return 0;
    }

    uint8 changed = 0;
    for (const auto slot : { SLOT_MAIN, SLOT_SUB, SLOT_RANGED, SLOT_AMMO })
    {
        const auto it = setIt->second.find(static_cast<uint8>(slot));
        if (it == setIt->second.end())
        {
            continue;
        }

        if (auto* PWorn = PChar->getEquip(slot); PWorn != nullptr && PWorn->getID() == it->second)
        {
            continue;
        }

        const auto pick = findWearable(PChar, it->second, nullptr, slot);
        if (pick.slot == 0)
        {
            continue;
        }

        charutils::EquipItem(PChar, pick.slot, slot, pick.container);
        if (auto* PWorn = PChar->getEquip(slot); PWorn != nullptr && PWorn->getID() == it->second)
        {
            ++changed;
        }
    }

    return changed;
}

// ---- weapons in a set (sponsor gear sets) ----
//
// A sponsor can put weapons in any set but the weapon skill one: a multi-hit
// off-hand for TP, something heavier elsewhere. Changing main, sub or ranged
// zeroes TP (charutils::EquipItem, as on retail), so those only go on while
// TP is under kWeaponSwapTp - at the start of a fight, out of one, or a
// caster's swap - and wait otherwise; ammo goes on any time. A slot the set
// leaves empty falls back to the sponsor's "weapons" set, else to what it wore
// before a set changed it (g_setWeaponRestore).

constexpr uint16 kWeaponSwapTp = 100;

std::unordered_map<uint32, std::unordered_map<uint8, uint16>> g_setWeaponRestore; // charid -> slot -> item to go back to

auto equipSetWeapons(CCharEntity* PChar, const std::string& name) -> uint8
{
    if (name == "ws")
    {
        return 0; // (a weapon swap here would throw away the TP it's about to use)
    }

    const auto& prefs = sponsorPrefs(PChar->id);
    const auto  jobIt = prefs.sets.find(static_cast<uint8>(PChar->GetMJob()));
    const std::unordered_map<uint8, uint16>* own  = nullptr;
    const std::unordered_map<uint8, uint16>* base = nullptr;
    if (jobIt != prefs.sets.end())
    {
        if (const auto it = jobIt->second.find(name); it != jobIt->second.end())
        {
            own = &it->second;
        }
        if (const auto it = jobIt->second.find("weapons"); it != jobIt->second.end())
        {
            base = &it->second;
        }
    }

    auto& restore = g_setWeaponRestore[PChar->id];
    uint8 changed = 0;
    for (const auto slot : { SLOT_MAIN, SLOT_SUB, SLOT_RANGED, SLOT_AMMO })
    {
        const auto key    = static_cast<uint8>(slot);
        uint16     target = 0;
        bool       fromSet = false;
        if (own)
        {
            if (const auto it = own->find(key); it != own->end() && it->second != 0)
            {
                target  = it->second;
                fromSet = true;
            }
        }
        if (target == 0 && base)
        {
            if (const auto it = base->find(key); it != base->end())
            {
                target = it->second;
            }
        }
        if (target == 0)
        {
            if (const auto it = restore.find(key); it != restore.end())
            {
                target = it->second;
            }
        }
        if (target == 0)
        {
            continue; // nothing asked of this slot: the planner's weapon stands
        }

        auto* PWorn = PChar->getEquip(slot);
        if (PWorn != nullptr && PWorn->getID() == target)
        {
            if (!fromSet)
            {
                restore.erase(key); // back on what it had
            }
            continue;
        }

        if (slot != SLOT_AMMO && PChar->health.tp >= kWeaponSwapTp)
        {
            continue; // building TP: not now (the next set change tries again)
        }

        // A two-handed main leaves no room for a sub.
        if (slot == SLOT_SUB)
        {
            if (auto* PMain = dynamic_cast<CItemWeapon*>(PChar->getEquip(SLOT_MAIN)); PMain && (PMain->isTwoHanded() || PMain->isHandToHand()))
            {
                continue;
            }
        }

        const auto pick = findWearable(PChar, target, nullptr, slot);
        if (pick.slot == 0)
        {
            continue; // doesn't have it, or can't use it on this job/level
        }

        if (fromSet && PWorn != nullptr && !restore.contains(key))
        {
            restore[key] = PWorn->getID(); // what to go back to after this set
        }

        charutils::EquipItem(PChar, pick.slot, slot, pick.container);
        if (auto* PNow = PChar->getEquip(slot); PNow != nullptr && PNow->getID() == target)
        {
            ++changed;
            if (!fromSet)
            {
                restore.erase(key);
            }
        }
    }

    return changed;
}

} // namespace

auto PlanBotGear(uint32 charId, const std::vector<std::pair<std::string, BotGearWeights>>& sets, const std::string& weaponSet) -> uint8
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr)
    {
        return 0;
    }

    uint8 changed = 0;
    auto& plans   = g_gearPlans[charId];

    g_gearWeights[charId]   = sets;
    g_gearWeaponSet[charId] = weaponSet;

    // Items already in some set, to log only genuinely new gear afterwards.
    const bool                 hadPlans = !plans.empty();
    std::unordered_set<uint16> before;
    for (const auto& [name, plan] : plans)
    {
        for (const auto& item : plan)
        {
            if (item.slot != 0)
            {
                before.insert(item.itemId);
            }
        }
    }

    plans.clear();

    // Weapon slots its sponsor chose for this job: left to equipSponsorWeapons
    // below - picking its own first only to be overridden filled its log
    // ("Fallen equipped Acantha Shavers" every few seconds, Retaliators chosen).
    std::unordered_set<uint8> sponsorSlots;
    {
        const auto& prefs = sponsorPrefs(PChar->id);
        if (const auto jobIt = prefs.sets.find(static_cast<uint8>(PChar->GetMJob())); jobIt != prefs.sets.end())
        {
            if (const auto setIt = jobIt->second.find("weapons"); setIt != jobIt->second.end())
            {
                for (const auto& [slot, itemId] : setIt->second)
                {
                    // Worn already counts too (findWearable looks for a copy to put
                    // on: with its only one in hand, the planner took the slot back
                    // and Fallen flipped Spartan Cesti / Retaliators every minute).
                    auto* PWorn = PChar->getEquip(static_cast<SLOTTYPE>(slot));
                    if (itemId != 0 && ((PWorn && PWorn->getID() == itemId) ||
                                        findWearable(PChar, itemId, nullptr, static_cast<SLOTTYPE>(slot)).slot != 0))
                    {
                        sponsorSlots.insert(slot);
                    }
                }
            }
        }
    }
    std::vector<SLOTTYPE> ownWeaponSlots;
    for (const auto slot : kWeaponSlots)
    {
        if (!sponsorSlots.contains(static_cast<uint8>(slot)))
        {
            ownWeaponSlots.push_back(slot);
        }
    }

    for (const auto& [name, baseWeights] : sets)
    {
        if (name == weaponSet && !ownWeaponSlots.empty())
        {
            const auto weights = physicalWeights(PChar, baseWeights);

            // A dual wielder weighs a two-handed main against a one-handed
            // one plus the off-hand it frees up (equipDualWield).
            const bool dualWield = g_dualWieldFocus.contains(PChar->id) && charutils::hasTrait(PChar, TRAIT_DUAL_WIELD);
            // A Paladin fights sword (or club) and board: never a two-handed
            // main - it would cost the shield (Testpld tanked Fafnir with an
            // Iron Ram Lance and a Relic Shield in his bag).
            const bool shieldJob = PChar->GetMJob() == xi::Job::PLD;
            changed = equipBest(PChar, ownWeaponSlots,
                                [&weights, PChar, dualWield, shieldJob](CItemEquipment* PItem)
                                {
                                    float score = weightedScore(PItem, weights, PChar);
                                    auto* PWeapon = dynamic_cast<CItemWeapon*>(PItem);
                                    if (shieldJob && PWeapon && PWeapon->isTwoHanded())
                                    {
                                        return 0.0f;
                                    }
                                    if (dualWield && PWeapon && PWeapon->isTwoHanded())
                                    {
                                        score /= 1.0f + kOffHandWorth;
                                    }
                                    return score;
                                });
        }
    }

    // A second weapon in the off hand, for those who can dual wield (not
    // when its sponsor chose either hand).
    for (const auto& [name, weights] : sets)
    {
        if (name == weaponSet && !sponsorSlots.contains(SLOT_MAIN) && !sponsorSlots.contains(SLOT_SUB))
        {
            changed += equipDualWield(PChar, physicalWeights(PChar, weights));
        }
    }

    // Shield first (a Paladin tanking an endgame fight - SetBotShieldFirst): a
    // shield in the off hand whatever weapon pass put there (one-handed
    // swords score over a shield in it - Testpldb went to Fafnir with two).
    if (g_shieldFirst.contains(PChar->id) && !sponsorSlots.contains(SLOT_SUB))
    {
        auto* PSub = PChar->getEquip(SLOT_SUB);
        if (PSub == nullptr || !PSub->IsShield())
        {
            uint8 bestContainer = 0, bestIndex = 0, bestLevel = 0;
            for (const auto containerId : kEquipContainers)
            {
                auto* PContainer = PChar->getStorage(containerId);
                for (uint8 i = 1; PContainer && i <= PContainer->GetSize(); ++i)
                {
                    auto* PItem = dynamic_cast<CItemEquipment*>(PContainer->GetItem(i));
                    if (PItem && PItem->IsShield() && canWear(PChar, PItem) && PItem->getReqLvl() >= bestLevel)
                    {
                        bestContainer = containerId;
                        bestIndex     = i;
                        bestLevel     = PItem->getReqLvl();
                    }
                }
            }
            if (bestIndex != 0)
            {
                charutils::EquipItem(PChar, bestIndex, SLOT_SUB, bestContainer);
                ++changed;
            }
        }
    }

    // Ranged weapon and ammo, for any job with the skill (pulling, or RNG/COR's main attack).
    if (!sponsorSlots.contains(SLOT_RANGED) && !sponsorSlots.contains(SLOT_AMMO))
    {
        changed += equipRanged(PChar);
    }

    // Weapons its sponsor picked for this job win over all of the above.
    changed += equipSponsorWeapons(PChar);

    // Armour by the weapon it now holds (STR is worth more with a weaker one).
    for (const auto& [name, weights] : sets)
    {
        plans[name] = planSet(PChar, physicalWeights(PChar, weights));
    }

    // Then its sponsor's picks, slot by slot.
    applySponsorSets(PChar, plans);

    if (hadPlans)
    {
        std::unordered_set<uint16> logged;
        for (const auto& [setName, plan] : plans)
        {
            for (const auto& item : plan)
            {
                if (item.slot == 0 || before.contains(item.itemId) || logged.contains(item.itemId))
                {
                    continue;
                }

                logged.insert(item.itemId);
                if (!firstTimeGear(PChar->id, item.itemId, 1))
                {
                    continue; // (planned before - a restart forgets, the table doesn't)
                }
                if (auto* PItem = PChar->getStorage(item.container)->GetItem(item.slot))
                {
                    const auto itemName = HumanName(PItem->getName());
                    LogBotEvent(PChar->id, BotLogLevel::Notable, "gear", "new_gear",
                                std::format("{} added {} to their {} gear", PChar->getName(), itemName, setName),
                                std::format(R"({{"item_id":{},"item":"{}","set":"{}"}})", item.itemId, JsonEscape(itemName), JsonEscape(setName)));
                }
            }
        }
    }

    return changed;
}

// What a planned set puts in each slot (slot -> item id; empty slots left
// out): the website's gear planner compares against the bot's own sets
// (gear_calc.py, via !worldbot gearsnap).
auto GetBotGearSetItems(uint32 charId, const std::string& name) -> std::vector<std::pair<uint8, uint16>>
{
    std::vector<std::pair<uint8, uint16>> out;
    const auto botIt = g_gearPlans.find(charId);
    if (botIt == g_gearPlans.end())
    {
        return out;
    }

    const auto setIt = botIt->second.find(name);
    if (setIt == botIt->second.end())
    {
        return out;
    }

    for (const auto slot : kSetSlots)
    {
        const auto& planned = setIt->second[slot];
        if (planned.slot != 0 && planned.itemId != 0)
        {
            out.emplace_back(static_cast<uint8>(slot), planned.itemId);
        }
    }

    return out;
}

auto EquipBotGearSet(uint32 charId, const std::string& name) -> uint8
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr)
    {
        return 0;
    }

    const auto botIt = g_gearPlans.find(charId);
    if (botIt == g_gearPlans.end())
    {
        return 0;
    }

    const auto setIt = botIt->second.find(name);
    if (setIt == botIt->second.end())
    {
        return 0;
    }

    uint8 changed = 0;
    for (const auto slot : kSetSlots)
    {
        const auto& planned = setIt->second[slot];
        if (planned.slot == 0)
        {
            continue;
        }

        auto* PContainer = PChar->getStorage(planned.container);
        auto* PItem      = PContainer ? PContainer->GetItem(planned.slot) : nullptr;
        if (PItem == nullptr || PItem->getID() != planned.itemId || PChar->getEquip(slot) == PItem)
        {
            continue; // moved/gone since planning, or already on
        }

        // Planned before a rule applied (or the job changed since): never put
        // on something its job shouldn't use, e.g. a Monk's old sword.
        auto* PEquip = dynamic_cast<CItemEquipment*>(PItem);
        if (PEquip == nullptr || !canWear(PChar, PEquip))
        {
            continue;
        }

        // An earring/ring worn in the paired slot has to come off there first
        // (the engine won't equip one item into two slots).
        const auto other = pairedSlot(slot);
        if (other != slot && PChar->getEquip(other) == PItem)
        {
            charutils::UnequipItem(PChar, other, Recalculate::No);
        }

        charutils::EquipItem(PChar, planned.slot, slot, planned.container);
        if (PChar->getEquip(slot) == PItem)
        {
            ++changed;
        }
    }

    changed += equipSetWeapons(PChar, name); // (the sponsor's weapons for this set, when TP allows)

    if (changed > 0)
    {
        luautils::CheckForGearSet(PChar);
        PChar->UpdateHealth();
        PChar->retriggerLatents = true;
    }

    return changed;
}

void ForgetBotGear(uint32 charId)
{
    g_gearPlans.erase(charId);
    g_gearWeights.erase(charId);
    g_gearWeaponSet.erase(charId);
}

// ---- Shopping ---------------------------------------------------------------

namespace
{

constexpr float kShopReachYalms = 6.0f;

std::unordered_map<uint16, std::vector<BotShop>> g_shops;

} // namespace

auto GetBotShops(uint16 zoneId) -> std::vector<BotShop>
{
    if (const auto it = g_shops.find(zoneId); it != g_shops.end())
    {
        return it->second;
    }

    std::vector<BotShop> shops;

    if (auto* PZone = zoneutils::GetZone(static_cast<xi::ZoneId>(zoneId)))
    {
        const auto zoneName = PZone->getName();

        // clang-format off
        PZone->GetZoneEntities()->ForEachNpc([&](CNpcEntity* PNpc)
        {
            if (PNpc->status != xi::Status::Normal)
            {
                return;
            }

            std::ifstream file(fmt::format("./scripts/zones/{}/npcs/{}.lua", zoneName, PNpc->getName()));
            if (!file)
            {
                return;
            }

            const std::string script((std::istreambuf_iterator<char>(file)), std::istreambuf_iterator<char>());
            if (script.find("xi.shop.general(") != std::string::npos || script.find("xi.shop.nation(") != std::string::npos)
            {
                if (const auto spot = customerSpot(PZone, PNpc))
                {
                    shops.push_back({ PNpc->id, *spot });
                }
            }
        });
        // clang-format on
    }

    g_shops[zoneId] = shops;
    return shops;
}

auto BrowseBotShop(uint32 charId, uint32 npcId) -> std::vector<BotShopItem>
{
    std::vector<BotShopItem> result;

    auto* PChar = liveBot(charId);
    if (PChar == nullptr || PChar->isDead() || PChar->isInEvent())
    {
        return result;
    }

    auto* PNpc = PChar->loc.zone->GetEntity(EntityTargId(npcId), TYPE_NPC);
    if (PNpc == nullptr || PNpc->id != npcId || distance(PChar->loc.p, PNpc->loc.p) > kShopReachYalms)
    {
        return result;
    }

    // Talk to it, as a player clicking the NPC would.
    PChar->Container->Clean();
    luautils::OnTrigger(PChar, PNpc);

    // A script that started a cutscene or menu event instead: close it.
    if (PChar->isInEvent())
    {
        PChar->endCurrentEvent();
    }

    if (PChar->Container->getShopVendorId() != npcId)
    {
        return result; // not a shop after all
    }

    for (uint8 i = 0; i < PChar->Container->getExSize(); ++i)
    {
        const uint16 itemId = PChar->Container->getItemID(i);
        const auto*  PItem  = xi::items::lookup(itemId);
        if (itemId == 0 || PItem == nullptr)
        {
            continue;
        }

        result.push_back({ i, itemId, PChar->Container->getQuantity(i), HumanName(PItem->getName()) });
    }

    return result;
}

auto BuyBotShopItem(uint32 charId, uint8 index, uint32 quantity) -> bool
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr || quantity == 0 || index >= PChar->Container->getExSize())
    {
        return false;
    }

    const uint16 itemId    = PChar->Container->getItemID(index);
    const uint32 price     = PChar->Container->getQuantity(index);
    auto*        PGilBefore = PChar->getStorage(LOC_INVENTORY)->GetItem(0); // slot 0 = gil
    const uint32 gilBefore  = PGilBefore ? PGilBefore->getQuantity() : 0;

    CBasicPacket packet;
    packet.setType(static_cast<uint16>(GP_CLI_COMMAND_SHOP_BUY::packetId));
    packet.setSize(sizeof(GP_CLI_COMMAND_SHOP_BUY));
    packet.setSequence(0);
    packet.as<GP_CLI_COMMAND_SHOP_BUY>()->ItemNum           = quantity;
    packet.as<GP_CLI_COMMAND_SHOP_BUY>()->ShopNo            = 0;
    packet.as<GP_CLI_COMMAND_SHOP_BUY>()->ShopItemIndex     = index;
    packet.as<GP_CLI_COMMAND_SHOP_BUY>()->PropertyItemIndex = 0;

    g_PMapEngine->networking().packetSystem().dispatch(packet.getType(), PChar->PSession, PChar, packet);

    auto*      PGil     = PChar->getStorage(LOC_INVENTORY)->GetItem(0);
    const uint32 gilAfter = PGil ? PGil->getQuantity() : 0;
    if (gilAfter >= gilBefore)
    {
        return false; // nothing was bought (no gil, no space, stack limits...)
    }

    const auto* PItem = xi::items::lookup(itemId);
    const auto  name  = PItem ? HumanName(PItem->getName()) : std::to_string(itemId);
    const auto  spent = gilBefore - gilAfter;
    LogBotEvent(PChar->id, BotLogLevel::Notable, "item", "bought",
                quantity > 1 ? std::format("{} bought {} x{} for {} gil", PChar->getName(), name, quantity, spent)
                             : std::format("{} bought {} for {} gil", PChar->getName(), name, spent),
                std::format(R"({{"item_id":{},"item":"{}","quantity":{},"gil":{},"price":{}}})", itemId, JsonEscape(name), quantity, spent, price));
    return true;
}

auto IsBotHandToHandFavoured(uint32 charId) -> bool
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr)
    {
        return false;
    }

    // MNK and PUP have Martial Arts already; jobs without H2H skill can't use it.
    const auto job = PChar->GetMJob();
    if (job == xi::Job::MNK || job == xi::Job::PUP || battleutils::GetSkillRank(xi::SkillType::HandToHand, job) == 0)
    {
        return false;
    }

    // As it would fight: /MNK at half its level, H2H skill capped (bots fight
    // with combat skills capped for their level).
    const uint8  level       = std::max<uint8>(PChar->GetMLevel(), 1);
    const int16  martialArts = subjobMartialArts(std::max<uint8>(level / 2, 1));
    const uint16 h2hSkill    = battleutils::GetMaxSkill(xi::SkillType::HandToHand, job, level);

    float bestH2H   = 0.0f;
    float bestOther = 0.0f;
    for (const auto containerId : kEquipContainers)
    {
        auto* PContainer = PChar->getStorage(containerId);
        if (PContainer == nullptr)
        {
            continue;
        }

        for (uint8 i = 1; i <= PContainer->GetSize(); ++i)
        {
            auto* PWeapon = dynamic_cast<CItemWeapon*>(PContainer->GetItem(i));
            if (PWeapon == nullptr || (PWeapon->getEquipSlotId() & (1 << SLOT_MAIN)) == 0 || !canWear(PChar, PWeapon))
            {
                continue;
            }

            const auto skill = static_cast<uint8>(PWeapon->getSkillType());
            if (!isMeleeSkill(skill))
            {
                continue;
            }

            if (PWeapon->getSkillType() == xi::SkillType::HandToHand)
            {
                bestH2H = std::max(bestH2H, weaponDamagePerDelay(PWeapon, h2hSkill, martialArts) * jobWeaponAptitude(job, skill, true));
            }
            else
            {
                bestOther = std::max(bestOther, weaponDamagePerDelay(PWeapon, h2hSkill, 0) * jobWeaponAptitude(job, skill, false));
            }
        }
    }

    return bestH2H > 0.0f && bestH2H >= bestOther;
}

auto BotNeedsJobWeapon(uint32 charId) -> bool
{
    auto* PChar = liveBot(charId);
    return PChar != nullptr && !carriesJobWeapon(PChar);
}

auto RetrieveBotJobWeapon(uint32 charId, bool insideMogHouse) -> bool
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr || PChar->getStorage(LOC_INVENTORY)->GetFreeSlotsCount() == 0)
    {
        return false;
    }

    const auto job = PChar->GetMJob();
    if (jobWeapons(job)[0] == xi::SkillType::None || job == xi::Job::MNK || job == xi::Job::PUP)
    {
        return false;
    }

    const uint16 h2hSkill    = PChar->GetSkill(xi::SkillType::HandToHand);
    const int16  martialArts = PChar->getMod(xi::Mod::MARTIAL_ARTS);
    const auto   score       = [&](CItemWeapon* PWeapon) -> float
    {
        return weaponDamagePerDelay(PWeapon, h2hSkill, martialArts) * jobWeaponAptitude(job, static_cast<uint8>(PWeapon->getSkillType()), martialArts > 0) +
               0.01f * PWeapon->getReqLvl();
    };
    const auto usable = [&](CItem* PItem) -> CItemWeapon*
    {
        auto* PWeapon = dynamic_cast<CItemWeapon*>(PItem);
        if (PWeapon == nullptr || PWeapon->isBusy() || (PWeapon->getEquipSlotId() & (1 << SLOT_MAIN)) == 0 ||
            !isJobWeapon(job, static_cast<uint8>(PWeapon->getSkillType())) || !canWear(PChar, PWeapon))
        {
            return nullptr;
        }
        return PWeapon;
    };

    // The best job weapon it can already equip from.
    float carried = 0.0f;
    for (const auto containerId : kEquipContainers)
    {
        if (auto* PContainer = PChar->getStorage(containerId))
        {
            for (uint8 i = 1; i <= PContainer->GetSize(); ++i)
            {
                if (auto* PWeapon = usable(PContainer->GetItem(i)))
                {
                    carried = std::max(carried, score(PWeapon));
                }
            }
        }
    }
    if (auto* PMain = usable(PChar->getEquip(SLOT_MAIN)))
    {
        carried = std::max(carried, score(PMain));
    }

    // The bags it carries everywhere; the Safe, Storage and Locker only at home.
    std::vector<CONTAINER_ID> stores = { LOC_MOGCASE, LOC_MOGSATCHEL, LOC_MOGSACK };
    if (insideMogHouse)
    {
        stores.insert(stores.end(), { LOC_MOGSAFE, LOC_MOGSAFE2, LOC_STORAGE, LOC_MOGLOCKER });
    }

    CONTAINER_ID bestFrom  = LOC_INVENTORY;
    uint8        bestSlot  = 0;
    float        bestScore = carried;
    for (const auto from : stores)
    {
        auto* PStore = PChar->getStorage(from);
        if (PStore == nullptr)
        {
            continue;
        }

        for (uint8 i = 1; i <= PStore->GetSize(); ++i)
        {
            if (auto* PWeapon = usable(PStore->GetItem(i)); PWeapon && score(PWeapon) > bestScore)
            {
                bestScore = score(PWeapon);
                bestFrom  = from;
                bestSlot  = i;
            }
        }
    }

    if (bestSlot == 0)
    {
        return false;
    }

    auto*      PItem = PChar->getStorage(bestFrom)->GetItem(bestSlot);
    const auto name  = HumanName(PItem->getName());

    // The real item-move handler, as StowBotKeepers uses it (the Mog House
    // opened just for this when it's at home).
    const auto previousMogHouse = PChar->m_moghouseID;
    if (insideMogHouse)
    {
        PChar->m_moghouseID = PChar->id;
    }

    CBasicPacket packet;
    packet.setType(static_cast<uint16>(GP_CLI_COMMAND_ITEM_MOVE::packetId));
    packet.setSize(sizeof(GP_CLI_COMMAND_ITEM_MOVE));
    auto* move       = packet.as<GP_CLI_COMMAND_ITEM_MOVE>();
    move->ItemNum    = PItem->getQuantity();
    move->Category1  = bestFrom;
    move->Category2  = LOC_INVENTORY;
    move->ItemIndex1 = bestSlot;
    move->ItemIndex2 = 0xFF;
    g_PMapEngine->networking().packetSystem().dispatch(packet.getType(), PChar->PSession, PChar, packet);

    PChar->m_moghouseID = previousMogHouse;

    const bool moved = PChar->getStorage(bestFrom)->GetItem(bestSlot) == nullptr;
    if (moved)
    {
        LogBotEvent(PChar->id, BotLogLevel::Notable, "item", "retrieved", std::format("{} took {} out of storage to fight with", PChar->getName(), name),
                    std::format(R"({{"item":"{}"}})", JsonEscape(name)));
    }

    return moved;
}

void SetBotShieldFirst(uint32 charId, bool on)
{
    if (on)
    {
        g_shieldFirst.insert(charId);
    }
    else
    {
        g_shieldFirst.erase(charId);
    }
}

void SetBotDualWieldFocus(uint32 charId, bool on)
{
    if (on)
    {
        g_dualWieldFocus.insert(charId);
    }
    else
    {
        g_dualWieldFocus.erase(charId);
    }
}

auto GetBotRanged(uint32 charId) -> BotRanged
{
    BotRanged result{};

    auto* PChar = liveBot(charId);
    if (PChar == nullptr)
    {
        return result;
    }

    auto* PRanged = dynamic_cast<CItemWeapon*>(PChar->getEquip(SLOT_RANGED));
    auto* PAmmo   = dynamic_cast<CItemWeapon*>(PChar->getEquip(SLOT_AMMO));
    if (PRanged != nullptr && !jobHasRangedSkill(PChar, PRanged->getSkillType()))
    {
        PRanged = nullptr;
    }
    if (PAmmo != nullptr && !jobHasRangedSkill(PChar, PAmmo->getSkillType()))
    {
        PAmmo = nullptr;
    }

    result.rangedId  = PRanged ? PRanged->getID() : 0;
    result.ammoId    = PAmmo ? PAmmo->getID() : 0;
    result.ammoCount = PAmmo ? PAmmo->getQuantity() : 0;
    result.needsAmmo = PRanged != nullptr && PRanged->getSkillType() != xi::SkillType::Throwing;
    result.canShoot  = PRanged != nullptr ? (!result.needsAmmo || ammoFits(PRanged, PAmmo))
                                          : (PAmmo != nullptr && PAmmo->getSkillType() == xi::SkillType::Throwing);
    if (result.needsAmmo || (PRanged == nullptr && PAmmo != nullptr))
    {
        // Spare ammo of the same kind in the bags it can equip from.
        const auto ammoId = result.ammoId;
        for (const auto containerId : kEquipContainers)
        {
            if (auto* PContainer = PChar->getStorage(containerId))
            {
                for (uint8 i = 1; i <= PContainer->GetSize(); ++i)
                {
                    auto* PItem = PContainer->GetItem(i);
                    if (PItem != nullptr && ammoId != 0 && PItem->getID() == ammoId && PItem != PChar->getEquip(SLOT_AMMO))
                    {
                        result.ammoCount += PItem->getQuantity();
                    }
                }
            }
        }
    }
    return result;
}

auto IsBotAmmoFor(uint32 charId, uint16 itemId) -> bool
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr)
    {
        return false;
    }

    auto* PRanged = dynamic_cast<CItemWeapon*>(PChar->getEquip(SLOT_RANGED));
    auto* PAmmo   = const_cast<CItemWeapon*>(dynamic_cast<const CItemWeapon*>(xi::items::lookup(itemId)));
    if (PAmmo == nullptr || (PAmmo->getEquipSlotId() & (1 << SLOT_AMMO)) == 0 || !canWear(PChar, PAmmo))
    {
        return false;
    }

    return PRanged != nullptr ? ammoFits(PRanged, PAmmo) && jobHasRangedSkill(PChar, PRanged->getSkillType())
                              : PAmmo->getSkillType() == xi::SkillType::Throwing && jobHasRangedSkill(PChar, xi::SkillType::Throwing);
}

auto GetBotInventoryCounts(uint32 charId) -> std::unordered_map<uint16, uint32>
{
    std::unordered_map<uint16, uint32> counts;
    if (auto* PChar = liveBot(charId))
    {
        auto* PInventory = PChar->getStorage(LOC_INVENTORY);
        for (uint8 i = 1; i <= PInventory->GetSize(); ++i)
        {
            if (auto* PItem = PInventory->GetItem(i); PItem != nullptr && !PItem->isSent())
            {
                counts[PItem->getID()] += PItem->getQuantity();
            }
        }
    }
    return counts;
}

auto GetBotWeaponScore(uint32 charId, uint16 itemId) -> float
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr || itemId == 0)
    {
        return 0.0f;
    }

    auto* PWeapon = const_cast<CItemWeapon*>(dynamic_cast<const CItemWeapon*>(xi::items::lookup(itemId)));
    if (PWeapon == nullptr || (PWeapon->getEquipSlotId() & (1 << SLOT_MAIN)) == 0 || !canWear(PChar, PWeapon))
    {
        return 0.0f;
    }

    const auto weightsIt = g_gearWeights.find(charId);
    if (weightsIt == g_gearWeights.end())
    {
        return 0.0f;
    }

    const auto& weaponSet = g_gearWeaponSet[charId];
    for (const auto& [setName, weights] : weightsIt->second)
    {
        if (setName == weaponSet)
        {
            return std::max(0.0f, weightedScore(PWeapon, physicalWeights(PChar, weights), PChar));
        }
    }

    return 0.0f;
}

namespace
{

// How much better off a piece leaves the bot - this exact item (a bazaar
// piece's augments count): its best gain over any set's planned piece for a
// slot it fits, or over its weapons.
auto evaluateGearPiece(uint32 charId, CItemEquipment* PItem) -> float
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr || PItem == nullptr || !canWear(PChar, PItem))
    {
        return 0.0f;
    }

    const auto weightsIt = g_gearWeights.find(charId);
    const auto plansIt   = g_gearPlans.find(charId);
    if (weightsIt == g_gearWeights.end() || plansIt == g_gearPlans.end())
    {
        return 0.0f;
    }

    float best = 0.0f;

    // Armour and accessories: against what each set plans for the slot.
    for (const auto& [setName, baseWeights] : weightsIt->second)
    {
        const auto weights = physicalWeights(PChar, baseWeights);
        const auto planIt = plansIt->second.find(setName);
        if (planIt == plansIt->second.end())
        {
            continue;
        }

        for (const auto slot : kSetSlots)
        {
            if ((PItem->getEquipSlotId() & (1 << slot)) == 0)
            {
                continue;
            }

            // What wearing it gives up: the set's piece in this slot, the
            // pieces it would hide (a Cloak: the hat), and a planned piece
            // that hides this slot (a hat: the Cloak).
            const auto& plan     = planIt->second;
            const auto  plannedAt = [&](SLOTTYPE at) -> CItemEquipment*
            {
                const auto& planned = plan[at];
                return planned.slot != 0 ? dynamic_cast<CItemEquipment*>(PChar->getStorage(planned.container)->GetItem(planned.slot)) : nullptr;
            };

            float current = 0.0f;
            for (const auto other : kSetSlots)
            {
                auto* POther = plannedAt(other);
                if (POther == nullptr)
                {
                    continue;
                }

                const bool replaced   = other == slot;
                const bool hidesIt    = (PItem->getRemoveSlotId() & (1 << other)) != 0;
                const bool hiddenByIt = (POther->getRemoveSlotId() & (1 << slot)) != 0;
                if (replaced || hidesIt || hiddenByIt)
                {
                    current += weightedScore(POther, weights);
                }
            }

            best = std::max(best, weightedScore(PItem, weights) - current);
        }
    }

    // Weapons: against what's equipped, by the weapon set's weights.
    if (dynamic_cast<CItemWeapon*>(PItem) != nullptr && (PItem->getEquipSlotId() & (1 << SLOT_MAIN)) != 0)
    {
        const auto& weaponSet = g_gearWeaponSet[charId];
        for (const auto& [setName, baseWeights] : weightsIt->second)
        {
            if (setName != weaponSet)
            {
                continue;
            }

            const auto weights = physicalWeights(PChar, baseWeights);

            auto* PCurrent = PChar->getEquip(SLOT_MAIN);
            best           = std::max(best, weightedScore(PItem, weights, PChar) - (PCurrent ? weightedScore(PCurrent, weights, PChar) : 0.0f));

            // A dual wielder: also as an off-hand weapon, against what's in the off hand now.
            auto* PWeapon = dynamic_cast<CItemWeapon*>(PItem);
            if (g_dualWieldFocus.contains(charId) && charutils::hasTrait(PChar, TRAIT_DUAL_WIELD) && PWeapon && !PWeapon->isTwoHanded() &&
                PWeapon->getSkillType() != xi::SkillType::HandToHand && (PItem->getEquipSlotId() & (1 << SLOT_SUB)) != 0)
            {
                auto*       PSub    = PChar->getEquip(SLOT_SUB);
                const bool  subIsWeapon = PSub != nullptr && !PSub->IsShield() && dynamic_cast<CItemWeapon*>(PSub) != nullptr;
                const float current = subIsWeapon ? weightedScore(PSub, weights, PChar) * kOffHandWorth : 0.0f;
                best                = std::max(best, weightedScore(PItem, weights, PChar) * kOffHandWorth - current);
            }
        }
    }

    return best;
}

} // namespace

auto EvaluateBotGearItem(uint32 charId, uint16 itemId) -> float
{
    return evaluateGearPiece(charId, const_cast<CItemEquipment*>(dynamic_cast<const CItemEquipment*>(xi::items::lookup(itemId))));
}

auto EvaluateBotBazaarItem(uint32 charId, uint32 listingId) -> float
{
    auto PItem = SpawnBazaarItem(listingId);
    return evaluateGearPiece(charId, dynamic_cast<CItemEquipment*>(PItem.get()));
}

auto GetBotAugmentedItems(uint32 charId) -> std::vector<BotAugmentedItem>
{
    std::vector<BotAugmentedItem> out;
    auto* PChar = liveBot(charId);
    if (PChar == nullptr)
    {
        return out;
    }

    // Planned in any set (bag + slot), or worn: in use.
    std::set<std::pair<uint8, uint8>> planned;
    if (const auto plansIt = g_gearPlans.find(charId); plansIt != g_gearPlans.end())
    {
        for (const auto& [name, plan] : plansIt->second)
        {
            for (const auto& item : plan)
            {
                if (item.slot != 0)
                {
                    planned.insert({ item.container, item.slot });
                }
            }
        }
    }

    for (const auto containerId : kEquipContainers)
    {
        auto* PContainer = PChar->getStorage(containerId);
        if (PContainer == nullptr)
        {
            continue;
        }
        for (uint8 i = 1; i <= PContainer->GetSize(); ++i)
        {
            auto* PEquip = dynamic_cast<CItemEquipment*>(PContainer->GetItem(i));
            if (PEquip == nullptr || PEquip->getAugment(0) == 0)
            {
                continue;
            }

            bool worn = false;
            for (uint8 equipSlot = 0; equipSlot <= SLOT_BACK; ++equipSlot)
            {
                worn = worn || PChar->getEquip(static_cast<SLOTTYPE>(equipSlot)) == PEquip;
            }

            BotAugmentedItem item;
            item.location = containerId;
            item.slot     = i;
            item.itemId   = PEquip->getID();
            item.level    = PEquip->getReqLvl();
            item.worn     = worn;
            item.planned  = planned.contains({ containerId, i });
            item.tag      = sponsorTag(charId, PEquip->getID());
            item.inSet    = sponsorPrefs(charId).inSets.contains(PEquip->getID());
            item.finder   = PEquip->getSignature();
            item.jobs     = PEquip->getJobs();
            item.rare     = PEquip->hasFlag(ItemFlag::Rare);
            item.ex       = PEquip->hasFlag(ItemFlag::Exclusive);
            for (uint8 augSlot = 0; augSlot < 4; ++augSlot)
            {
                if (const uint16 aug = PEquip->getAugment(augSlot); aug != 0)
                {
                    ++item.augCount;
                    const auto value = static_cast<uint8>(((aug >> 11) & 0x1F) + 1); // (value bits: 0 = +1)
                    item.augTotal += value;
                    item.augments.emplace_back(static_cast<uint16>(aug & 0x7FF), value);
                }
            }
            out.push_back(item);
        }
    }
    return out;
}

auto GetBotGearReadiness(uint32 charId) -> BotGearReadiness
{
    BotGearReadiness result{};

    auto* PChar = liveBot(charId);
    if (PChar == nullptr)
    {
        return result;
    }

    // Gear this many levels below the bot is fine; this many is badly out of date.
    constexpr float kGearLagOk  = 5.0f;
    constexpr float kGearLagBad = 15.0f;

    const float level = PChar->GetMLevel();
    const auto  fresh = [&](SLOTTYPE slot) -> float
    {
        auto* PItem = PChar->getEquip(slot);
        if (PItem == nullptr)
        {
            return 0.0f;
        }

        const float lag      = level - static_cast<float>(PItem->getReqLvl());
        const float byLevel  = std::clamp(1.0f - (lag - kGearLagOk) / (kGearLagBad - kGearLagOk), 0.0f, 1.0f);

        // A low-level piece with good stats isn't out of date: Bounding Boots
        // (DEX+3 AGI+3, level 7) are as good as feet get for a long while.
        // Fully up to date while it carries a stat point per kStatLevels levels.
        constexpr float kStatLevels = 4.0f;
        const float     byStats     = std::clamp(statPoints(PItem) * kStatLevels / std::max(level, 1.0f), 0.0f, 1.0f);

        return std::max(byLevel, byStats);
    };

    // Fighting with something other than its job's own weapon types (or
    // nothing at all) isn't being ready, however new the rest is.
    const auto* PMain     = dynamic_cast<CItemWeapon*>(PChar->getEquip(SLOT_MAIN));
    const auto  job       = PChar->GetMJob();
    const bool  fists     = job == xi::Job::MNK || job == xi::Job::PUP || jobWeapons(job)[0] == xi::SkillType::None;
    const bool  jobWeapon = fists || (PMain != nullptr && isJobWeapon(job, static_cast<uint8>(PMain->getSkillType())));

    // A fresh character's starting gear is all it needs - armed.
    if (level <= kGearLagOk)
    {
        return jobWeapon ? BotGearReadiness{ 1.0f, 1.0f, 1.0f } : BotGearReadiness{ 0.0f, 1.0f, 0.6f };
    }

    result.weapon = jobWeapon ? fresh(SLOT_MAIN) : 0.0f;

    constexpr std::array<SLOTTYPE, 5> kArmour = { SLOT_HEAD, SLOT_BODY, SLOT_HANDS, SLOT_LEGS, SLOT_FEET };
    for (const auto slot : kArmour)
    {
        result.armour += fresh(slot) / kArmour.size();
    }

    result.score = 0.4f * result.weapon + 0.6f * result.armour;
    return result;
}

auto IsUsefulBotScroll(uint32 charId, uint16 itemId) -> bool
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr)
    {
        return false;
    }

    const auto spellId = scrollSpell(itemId);
    if (spellId == 0 || charutils::hasSpell(PChar, spellId))
    {
        return false;
    }

    return spell::CanUseSpellWith(static_cast<SpellID>(spellId), PChar->GetMJob(), PChar->GetMLevel()) ||
           (PChar->GetSJob() != xi::Job::NONE && spell::CanUseSpellWith(static_cast<SpellID>(spellId), PChar->GetSJob(), PChar->GetSLevel()));
}

// Where a bot keeps things, as a player would:
//   wardrobes      - gear, all of it, anywhere: it dresses straight out of
//                    them (kEquipContainers), its own job's gear in 1-2 first.
//   Mog Safe       - currency and long-term keepsakes (Rare/Ex items that
//                    aren't gear), only at its Mog House - where it also
//                    empties them out of its travel bags.
//   Case, Satchel, - what it carries while travelling, so the inventory
//   Sack             doesn't fill up: loot it keeps for the Auction House
//                    (which reads these bags, not the Safe), and currency
//                    until it gets home.
// wantFree (> 0): in the field, stop bagging loot once the inventory has
// that many free slots (gear always goes to the wardrobes).
auto StowBotKeepers(uint32 charId, uint8 wantFree, bool insideMogHouse) -> uint8
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr || PChar->loc.zone == nullptr)
    {
        return 0;
    }

    auto*      PInventory = PChar->getStorage(LOC_INVENTORY);
    const auto equipped   = equippedItems(PChar);

    // Walking into its own Mog House (logging off there) opens the Safe and
    // Storage, as for a player; restored afterwards.
    const auto previousMogHouse = PChar->m_moghouseID;
    if (insideMogHouse)
    {
        PChar->m_moghouseID = PChar->id;
    }

    static const std::array<CONTAINER_ID, 3> kHome       = { LOC_MOGSAFE, LOC_MOGSAFE2, LOC_STORAGE };
    static const std::array<CONTAINER_ID, 3> kTravel     = { LOC_MOGCASE, LOC_MOGSATCHEL, LOC_MOGSACK };
    static const std::array<CONTAINER_ID, 8> kOwnGear    = { LOC_WARDROBE, LOC_WARDROBE2, LOC_WARDROBE3, LOC_WARDROBE4,
                                                             LOC_WARDROBE5, LOC_WARDROBE6, LOC_WARDROBE7, LOC_WARDROBE8 };
    static const std::array<CONTAINER_ID, 8> kOtherGear  = { LOC_WARDROBE3, LOC_WARDROBE4, LOC_WARDROBE5, LOC_WARDROBE6,
                                                             LOC_WARDROBE7, LOC_WARDROBE8, LOC_WARDROBE, LOC_WARDROBE2 };

    auto& packets = g_PMapEngine->networking().packetSystem();
    auto* session = PChar->PSession;

    // The real item-move handler: it decides which containers the bot may
    // use where it stands (the Safe only in a Mog House, and so on).
    const auto move = [&](CONTAINER_ID from, uint8 slot, CONTAINER_ID to) -> bool
    {
        auto* PFrom = PChar->getStorage(from);
        auto* PTo   = PChar->getStorage(to);
        auto* PItem = PFrom ? PFrom->GetItem(slot) : nullptr;
        if (PItem == nullptr || PTo == nullptr || PTo->GetSize() == 0 || PTo->GetFreeSlotsCount() == 0)
        {
            return false;
        }

        CBasicPacket packet;
        packet.setType(static_cast<uint16>(GP_CLI_COMMAND_ITEM_MOVE::packetId));
        packet.setSize(sizeof(GP_CLI_COMMAND_ITEM_MOVE));
        auto* request       = packet.as<GP_CLI_COMMAND_ITEM_MOVE>();
        request->ItemNum    = PItem->getQuantity();
        request->Category1  = from;
        request->Category2  = to;
        request->ItemIndex1 = slot;
        request->ItemIndex2 = 0xFF; // any free slot
        packets.dispatch(packet.getType(), session, PChar, packet);

        return PFrom->GetItem(slot) == nullptr;
    };

    const auto moveToAny = [&](CONTAINER_ID from, uint8 slot, const auto& targets) -> bool
    {
        return std::any_of(targets.begin(), targets.end(), [&](CONTAINER_ID to) { return move(from, slot, to); });
    };

    // Currency, and Rare/Ex keepsakes that aren't gear (gear lives in the wardrobes).
    const auto isLongTerm = [&](CItem* PItem) -> bool
    {
        const bool gear = PItem->isType(ITEM_EQUIPMENT) || PItem->isType(ITEM_WEAPON);
        return isCurrency(PItem->getID()) ||
               (!gear && scrollSpell(PItem->getID()) == 0 && (PItem->hasFlag(ItemFlag::Rare) || PItem->hasFlag(ItemFlag::Exclusive)));
    };

    uint8 stowed  = 0;
    uint8 gearMoved = 0;
    const auto logStored = [&](uint16 itemId, const std::string& name, uint32 quantity, std::string_view where)
    {
        ++stowed;
        LogBotEvent(PChar->id, BotLogLevel::Detail, "item", "stored", std::format("{} put {} into their {}", PChar->getName(), name, where),
                    std::format(R"({{"item_id":{},"item":"{}","quantity":{}}})", itemId, JsonEscape(name), quantity));
    };

    // Gear it can wear, left in a bag (or the Safe, when at home) - often from
    // before it dressed out of wardrobes: into its wardrobes, where the gear
    // planner sees it (an augmented DEX+1 pair in the Mog Case counts for
    // nothing there).
    {
        std::vector<CONTAINER_ID> sources(kTravel.begin(), kTravel.end());
        if (insideMogHouse)
        {
            sources.insert(sources.end(), kHome.begin(), kHome.end());
        }

        for (const auto from : sources)
        {
            auto* PBag = PChar->getStorage(from);
            for (uint8 slot = 1; PBag != nullptr && slot <= PBag->GetSize(); ++slot)
            {
                auto* PItem = PBag->GetItem(slot);
                if (PItem == nullptr || PItem->isBusy() || !(PItem->isType(ITEM_EQUIPMENT) || PItem->isType(ITEM_WEAPON)))
                {
                    continue;
                }

                // Its own job's gear, that it can wear now or will.
                if (!isKeeper(PChar, PItem, equipped))
                {
                    continue;
                }

                const auto quantity = PItem->getQuantity();
                const auto itemId   = PItem->getID();
                const auto name     = HumanName(PItem->getName());
                if (moveToAny(from, slot, kOwnGear))
                {
                    ++gearMoved;
                    logStored(itemId, name, quantity, "wardrobe");
                }
            }
        }
    }

    // At home: bank the currency and keepsakes it carried about in its bags.
    if (insideMogHouse)
    {
        for (const auto from : kTravel)
        {
            auto* PBag = PChar->getStorage(from);
            for (uint8 slot = 1; PBag != nullptr && slot <= PBag->GetSize(); ++slot)
            {
                auto* PItem = PBag->GetItem(slot);
                if (PItem != nullptr && !PItem->isBusy() && isLongTerm(PItem))
                {
                    const auto quantity = PItem->getQuantity();
                    const auto itemId   = PItem->getID();
                    const auto name     = HumanName(PItem->getName());
                    if (moveToAny(from, slot, kHome))
                    {
                        logStored(itemId, name, quantity, "Mog Safe");
                    }
                }
            }
        }

        // ...and take out what doesn't belong in the Safe or Storage: things to
        // sell (often put there before these rules), where the Auction House
        // or a vendor can get at them. Gear for the AH into the wardrobes,
        // other AH goods into the travel bags, vendor loot into the
        // inventory while it has room.
        constexpr uint8 kVendorRoom = 5;
        for (const auto from : kHome)
        {
            auto* PBag = PChar->getStorage(from);
            for (uint8 slot = 1; PBag != nullptr && slot <= PBag->GetSize(); ++slot)
            {
                auto* PItem = PBag->GetItem(slot);
                if (PItem == nullptr || PItem->isBusy() || isLongTerm(PItem) || isKeeper(PChar, PItem, equipped))
                {
                    continue;
                }

                const bool gear     = PItem->isType(ITEM_EQUIPMENT) || PItem->isType(ITEM_WEAPON);
                const bool kept     = isKeptLoot(PChar, PItem);
                const auto quantity = PItem->getQuantity();
                const auto itemId   = PItem->getID();
                const auto name     = HumanName(PItem->getName());

                bool moved = false;
                if (kept)
                {
                    moved = gear ? moveToAny(from, slot, kOtherGear) : moveToAny(from, slot, kTravel);
                }
                else if (PInventory->GetFreeSlotsCount() > kVendorRoom)
                {
                    moved = move(from, slot, LOC_INVENTORY);
                }

                if (moved)
                {
                    LogBotEvent(PChar->id, BotLogLevel::Detail, "item", "unstored",
                                std::format("{} took {} out of their Mog House to sell", PChar->getName(), name),
                                std::format(R"({{"item_id":{},"item":"{}","quantity":{}}})", itemId, JsonEscape(name), quantity));
                }
            }
        }

        // Stack the Safe and Storage, as the bags are (StackBotItems) - seals
        // banked a few at a time otherwise take a slot each.
        for (const auto containerId : kHome)
        {
            auto* PContainer = PChar->getStorage(containerId);
            if (PContainer == nullptr || PContainer->GetSize() == 0 || timer::now() < PContainer->LastSortingTime + 2s)
            {
                continue;
            }

            CBasicPacket packet;
            packet.setType(static_cast<uint16>(GP_CLI_COMMAND_ITEM_STACK::packetId));
            packet.setSize(sizeof(GP_CLI_COMMAND_ITEM_STACK));
            packet.setSequence(0);
            packet.as<GP_CLI_COMMAND_ITEM_STACK>()->Category = static_cast<uint32>(containerId);
            packets.dispatch(packet.getType(), session, PChar, packet);
        }
    }

    for (uint8 slot = 1; slot <= PInventory->GetSize(); ++slot)
    {
        auto* PItem = PInventory->GetItem(slot);
        if (PItem == nullptr || PItem->isBusy() || equipped.contains(PItem))
        {
            continue;
        }

        const bool gear     = PItem->isType(ITEM_EQUIPMENT) || PItem->isType(ITEM_WEAPON);
        const bool keeper   = isKeeper(PChar, PItem, equipped);
        const bool kept     = isKeptLoot(PChar, PItem);
        const auto quantity = PItem->getQuantity();
        const auto itemId   = PItem->getID();
        const auto name     = HumanName(PItem->getName()); // for the log line, once it has moved

        // Gear: always into the wardrobes - its own first in the ones it
        // reaches first, other gear (other jobs, the Auction House) after.
        // Exception: Curtana (16575, Brigandish Blade pop item) and Buccaneer's
        // Knife (17615) stay in inventory so pop/combat code finds them directly.
        if (gear && (keeper || kept) && itemId != 16575 && itemId != 17615)
        {
            if (moveToAny(LOC_INVENTORY, slot, keeper ? kOwnGear : kOtherGear))
            {
                ++gearMoved;
                logStored(itemId, name, quantity, "wardrobe");
            }
            continue;
        }

        if (keeper || !kept)
        {
            continue; // spell scrolls stay to hand; plain loot is for the vendor
        }

        // Currency and keepsakes: the Safe when at home.
        if (insideMogHouse && isLongTerm(PItem) && moveToAny(LOC_INVENTORY, slot, kHome))
        {
            logStored(itemId, name, quantity, "Mog Safe");
            continue;
        }

        // The rest, and currency on the road: the travel bags, as room is needed.
        if (wantFree != 0 && PInventory->GetFreeSlotsCount() >= wantFree)
        {
            continue;
        }

        if (moveToAny(LOC_INVENTORY, slot, kTravel))
        {
            logStored(itemId, name, quantity, "bags");
        }
    }

    PChar->m_moghouseID = previousMogHouse;

    // Gear moved: its sets point at the old places - plan them again.
    if (gearMoved > 0)
    {
        const auto weightsIt = g_gearWeights.find(charId);
        if (weightsIt != g_gearWeights.end())
        {
            const auto sets      = weightsIt->second;
            const auto weaponSet = g_gearWeaponSet[charId];
            PlanBotGear(charId, sets, weaponSet);
        }
    }

    return stowed;
}

auto GetBotMissingScrolls(uint32 charId) -> std::vector<BotMissingScroll>
{
    std::vector<BotMissingScroll> result;

    auto* PChar = liveBot(charId);
    if (PChar == nullptr)
    {
        return result;
    }

    // Every spell scroll in the game (static data: read once).
    static std::vector<std::pair<uint16, uint16>> scrolls; // itemId, spellId
    static bool                                   loaded = false;
    if (!loaded)
    {
        loaded          = true;
        const auto rset = db::preparedStmt("SELECT itemid, subid FROM item_basic "
                                           "WHERE type = 5 AND subid > 0 AND name LIKE 'scroll%' AND subid IN (SELECT spellid FROM spell_list)");
        FOR_DB_MULTIPLE_RESULTS(rset)
        {
            scrolls.emplace_back(rset->get<uint16>("itemid"), rset->get<uint16>("subid"));
        }
    }

    const auto learnLevel = [](CSpell* PSpell, xi::Job job, uint8 level) -> uint8
    {
        if (job == xi::Job::NONE || PSpell == nullptr)
        {
            return 0;
        }

        const auto at = PSpell->getJob(job);
        return at > 0 && at <= level ? at : 0;
    };

    std::unordered_set<uint16> seen;
    for (const auto& [itemId, spellId] : scrolls)
    {
        if (seen.contains(spellId) || charutils::hasSpell(PChar, spellId))
        {
            continue;
        }

        auto*       PSpell = spell::GetSpell(static_cast<SpellID>(spellId));
        const uint8 main   = learnLevel(PSpell, PChar->GetMJob(), PChar->GetMLevel());
        const uint8 sub    = learnLevel(PSpell, PChar->GetSJob(), PChar->GetSLevel());
        if (main == 0 && sub == 0)
        {
            continue;
        }

        seen.insert(spellId);
        result.push_back({ itemId, spellId, std::max(main, sub) });
    }

    std::sort(result.begin(), result.end(),
              [](const BotMissingScroll& a, const BotMissingScroll& b)
              {
                  return a.level > b.level;
              });

    return result;
}

auto FindBotAuctionScrolls(uint32 charId, uint32 maxPrice) -> std::vector<BotAuctionScroll>
{
    std::vector<BotAuctionScroll> result;
    if (liveBot(charId) == nullptr || maxPrice == 0)
    {
        return result;
    }

    // Cheapest single listing of every item someone else has up; keep the
    // scrolls it can learn now.
    const auto rset = db::preparedStmt("SELECT itemid, MIN(price) AS price FROM auction_house "
                                       "WHERE sale = 0 AND stack = 0 AND seller != ? GROUP BY itemid HAVING MIN(price) <= ?",
                                       charId, maxPrice);
    FOR_DB_MULTIPLE_RESULTS(rset)
    {
        const auto itemId = rset->get<uint16>("itemid");
        if (scrollSpell(itemId) != 0 && IsUsefulBotScroll(charId, itemId))
        {
            const auto* PItem = xi::items::lookup(itemId);
            result.push_back(BotAuctionScroll{ .itemId = itemId, .price = rset->get<uint32>("price"),
                                               .name = PItem ? HumanName(PItem->getName()) : std::to_string(itemId) });
        }
    }

    std::sort(result.begin(), result.end(),
              [](const BotAuctionScroll& a, const BotAuctionScroll& b)
              {
                  return a.price < b.price;
              });

    return result;
}

auto GetBotAuctionCandidates(uint32 charId) -> std::vector<BotAuctionCandidate>
{
    std::vector<BotAuctionCandidate> result;

    auto* PChar = liveBot(charId);
    if (PChar == nullptr)
    {
        return result;
    }

    // Where it keeps things it can reach at an Auction Counter (not the Safe -
    // StowBotKeepers brings AH goods out of it on a Mog House visit). The
    // wardrobes come first: of several copies, the one kept is the one it
    // dresses from, and a copy in a bag is the one sold.
    static const std::array<CONTAINER_ID, 12> kContainers = {
        LOC_WARDROBE, LOC_WARDROBE2, LOC_WARDROBE3, LOC_WARDROBE4, LOC_WARDROBE5, LOC_WARDROBE6, LOC_WARDROBE7, LOC_WARDROBE8,
        LOC_INVENTORY, LOC_MOGCASE, LOC_MOGSATCHEL, LOC_MOGSACK,
    };

    const auto equipped = equippedItems(PChar);
    const auto job      = static_cast<uint8>(PChar->GetMJob());

    // How many of each item it owns (equipped included): gear for its job is
    // kept for levelling, one of each - only a duplicate is for sale.
    std::unordered_map<uint16, uint32> owned;
    for (auto* PItem : equipped)
    {
        ++owned[PItem->getID()];
    }

    for (const auto location : kContainers)
    {
        auto* PStore = PChar->getStorage(location);
        for (uint8 slot = 1; slot <= PStore->GetSize(); ++slot)
        {
            if (auto* PItem = PStore->GetItem(slot); PItem != nullptr && !equipped.contains(PItem))
            {
                ++owned[PItem->getID()];
            }
        }
    }

    std::unordered_map<uint16, uint32> keptOne; // job gear: copies set aside to keep

    for (const auto location : kContainers)
    {
        auto* PStore = PChar->getStorage(location);
        for (uint8 slot = 1; slot <= PStore->GetSize(); ++slot)
        {
            auto* PItem = PStore->GetItem(slot);
            if (PItem == nullptr || PItem->isBusy() || equipped.contains(PItem) || sponsorKeeps(charId, PItem->getID()))
            {
                continue;
            }

            // Its sponsor called it junk: sold even if it's gear for its job
            // or a scroll it could learn.
            const bool junk = sponsorTag(charId, PItem->getID()) == kTagJunk;

            // What the AH takes at all, and what it never lets go of.
            if (PItem->hasFlag(ItemFlag::NoAuction) || PItem->hasFlag(ItemFlag::Rare) || PItem->hasFlag(ItemFlag::Exclusive))
            {
                continue;
            }

            if (PItem->isSubType(ITEM_CHARGED))
            {
                const auto* PUsable = static_cast<CItemUsable*>(PItem);
                if (PUsable->getCurrentCharges() < PUsable->getMaxCharges())
                {
                    continue; // the AH refuses partly used items
                }
            }

            // Whole stacks of stackables; single items one at a time.
            const auto stackSize = PItem->getStackSize();
            const bool stack     = stackSize > 1;
            if (stack && PItem->getQuantity() != stackSize)
            {
                continue;
            }

            bool duplicate = false;
            bool isScroll  = false;
            auto* PEquip   = dynamic_cast<CItemEquipment*>(PItem);
            if (PEquip != nullptr)
            {
                if (PEquip->getAugment(0) != 0)
                {
                    continue; // augmented gear can't be listed
                }

                // Gear for the job it's levelling - now or later: kept, bar duplicates.
                if (!junk && !isFishingGear(PItem) && (PEquip->getJobs() & (1 << (job - 1))) != 0 && PEquip->isEquippableByRace(PChar->look.race))
                {
                    const auto id      = PItem->getID();
                    const bool wearing = std::any_of(equipped.begin(), equipped.end(),
                                                     [id](CItem* PWorn)
                                                     {
                                                         return PWorn->getID() == id;
                                                     });
                    if (!wearing && keptOne[id] == 0)
                    {
                        keptOne[id] = 1; // keep this copy
                        continue;
                    }

                    duplicate = true;
                }
            }
            else if (scrollSpell(PItem->getID()) != 0)
            {
                // A scroll: one copy kept while it's a spell it hasn't learned
                // for a job it will level (wantsScroll). Every other copy, and
                // every other scroll - learned, or for jobs it won't play -
                // goes to the AH.
                if (!junk && wantsScroll(PChar, PItem->getID()) && keptOne[PItem->getID()] == 0)
                {
                    keptOne[PItem->getID()] = 1;
                    continue;
                }

                isScroll = true;
            }

            result.push_back(BotAuctionCandidate{
                .itemId      = PItem->getID(),
                .location    = static_cast<uint8>(location),
                .slot        = slot,
                .quantity    = PItem->getQuantity(),
                .stack       = stack,
                .gear        = PEquip != nullptr,
                .duplicate   = duplicate,
                .scroll      = isScroll,
                .vendorPrice = isSellable(PItem) ? PItem->getBasePrice() * PItem->getQuantity() : 0,
                .name        = HumanName(PItem->getName()),
                .junk        = junk,
            });
        }
    }

    return result;
}

// Clears out what it has no more use for (see disposables), from every bag
// it can reach: the wardrobes, Case, Satchel and Sack anywhere, the Safe and
// Storage only in its Mog House. Worth a vendor's while (kClearOutSellFrom
// gil or more): into the inventory, while that keeps kClearOutRoom slots
// free, to sell on its next vendor visit - otherwise left for the next
// clear-out. Worth less (or unsellable): thrown away. At most kClearOutMax
// stacks a call.
auto ClearOutBotStorage(uint32 charId, bool insideMogHouse) -> BotClearOutResult
{
    constexpr uint32 kClearOutSellFrom = 300;
    constexpr uint8  kClearOutRoom     = 6;
    constexpr uint8  kClearOutMax      = 80;

    BotClearOutResult result{};
    auto*             PChar = liveBot(charId);
    if (PChar == nullptr || PChar->loc.zone == nullptr || PChar->isDead())
    {
        return result;
    }

    g_disposables.erase(charId); // fresh
    const auto& ids = disposables(PChar);

    const auto equipped   = equippedItems(PChar);

    // Copies of each piece seen so far: what it wears first, then its
    // wardrobes (it dresses out of those), then the rest - so the copy that
    // stays is the one it uses.
    std::unordered_map<uint16, uint8> copies;
    for (auto* PWorn : equipped)
    {
        if (PWorn != nullptr)
        {
            ++copies[PWorn->getID()];
        }
    }
    std::vector<CONTAINER_ID> order;
    for (const auto loc : kAllBags)
    {
        if (loc >= LOC_WARDROBE)
        {
            order.push_back(loc);
        }
    }
    for (const auto loc : kAllBags)
    {
        if (loc < LOC_WARDROBE)
        {
            order.push_back(loc);
        }
    }
    auto*      PInventory = PChar->getStorage(LOC_INVENTORY);

    const auto previousMogHouse = PChar->m_moghouseID;
    if (insideMogHouse)
    {
        PChar->m_moghouseID = PChar->id;
    }

    std::vector<std::string> names;
    const auto note = [&](const std::string& name)
    {
        if (names.size() < 4 && std::find(names.begin(), names.end(), name) == names.end())
        {
            names.push_back(name);
        }
    };

    for (const auto loc : order)
    {
        if (result.tossed + result.toSell >= kClearOutMax)
        {
            break;
        }

        const bool home = loc == LOC_MOGSAFE || loc == LOC_MOGSAFE2 || loc == LOC_STORAGE || loc == LOC_MOGLOCKER;
        if (home && !insideMogHouse)
        {
            continue;
        }

        auto* PBag = PChar->getStorage(loc);
        for (uint8 slot = 1; PBag != nullptr && slot <= PBag->GetSize() && result.tossed + result.toSell < kClearOutMax; ++slot)
        {
            auto* PItem = PBag->GetItem(slot);
            if (PItem == nullptr || PItem->isBusy() || equipped.contains(PItem))
            {
                continue;
            }

            // Not disposable itself, but a spare copy of a piece it keeps.
            if (!ids.contains(PItem->getID()))
            {
                auto* PSpare = mayShedCopies(PChar, PItem);
                if (PSpare == nullptr || PItem->hasFlag(ItemFlag::Rare) || ++copies[PItem->getID()] <= copiesToKeep(PSpare))
                {
                    continue;
                }
            }

            const auto name = HumanName(PItem->getName());
            if (isSellable(PItem) && lootValue(PItem) >= kClearOutSellFrom)
            {
                if (loc == LOC_INVENTORY)
                {
                    continue; // already where the vendor will take it
                }

                if (PInventory->GetFreeSlotsCount() <= kClearOutRoom)
                {
                    continue; // next time
                }

                CBasicPacket packet;
                packet.setType(static_cast<uint16>(GP_CLI_COMMAND_ITEM_MOVE::packetId));
                packet.setSize(sizeof(GP_CLI_COMMAND_ITEM_MOVE));
                auto* request       = packet.as<GP_CLI_COMMAND_ITEM_MOVE>();
                request->ItemNum    = PItem->getQuantity();
                request->Category1  = loc;
                request->Category2  = LOC_INVENTORY;
                request->ItemIndex1 = slot;
                request->ItemIndex2 = 0xFF;
                g_PMapEngine->networking().packetSystem().dispatch(packet.getType(), PChar->PSession, PChar, packet);
                if (PBag->GetItem(slot) == nullptr)
                {
                    ++result.toSell;
                    note(name);
                }

                continue;
            }

            auto       tx       = ItemClaimTransaction::start(PChar);
            const auto quantity = PItem->getQuantity();
            if (tx && tx->take(loc, slot, quantity) && tx->commit())
            {
                ++result.tossed;
                note(name);
            }
        }
    }

    PChar->m_moghouseID = previousMogHouse;
    g_disposables.erase(charId);

    if (result.tossed + result.toSell > 0)
    {
        std::string what;
        for (size_t i = 0; i < names.size(); ++i)
        {
            what += (i == 0 ? "" : (i + 1 == names.size() ? " and " : ", ")) + names[i];
        }

        const auto total = result.tossed + result.toSell;
        LogBotEvent(PChar->id, BotLogLevel::Detail, "item", "cleared_out",
                    std::format("{} cleared out their storage: {} thing{} they had no more use for{}{}", PChar->getName(), total, total == 1 ? "" : "s",
                                what.empty() ? "" : ", among them ", what),
                    std::format(R"({{"tossed":{},"to_sell":{}}})", result.tossed, result.toSell));
    }

    return result;
}

void SetBotProtectedItems(const std::vector<uint16>& itemIds)
{
    g_protectedItems = std::unordered_set<uint16>(itemIds.begin(), itemIds.end());
    g_disposables.clear(); // re-judge with the new list
}

void ReleaseBotKeptItem(uint32 charId, uint16 itemId)
{
    g_releasedLoot[charId].insert(itemId);
}

void ForgetBotSponsorPrefs(uint32 charId)
{
    g_sponsorPrefs.erase(charId);
}

void ForgetBotAuctionItems(uint32 charId)
{
    g_releasedLoot.erase(charId);
}

auto IsBotKeeperLoot(CCharEntity* PChar, uint16 itemId) -> bool
{
    auto* PItem = const_cast<CItem*>(xi::items::lookup(itemId));
    return PChar != nullptr && PItem != nullptr && isKeeper(PChar, PItem, {});
}

auto IsGearOrScroll(uint16 itemId) -> bool
{
    const auto* PItem = xi::items::lookup(itemId);
    return PItem != nullptr && (dynamic_cast<const CItemEquipment*>(PItem) != nullptr || scrollSpell(itemId) != 0);
}

auto ManageBotInventory(uint32 charId) -> BotInventoryResult
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr)
    {
        return {};
    }

    BotInventoryResult result;
    result.learned = learnScrolls(PChar);

    // Bots with planned gear sets equip through those (PlanBotGear).
    if (!g_gearPlans.contains(charId))
    {
        result.equipped = equipBestGear(PChar);
    }

    return result;
}

auto GetBotItems(uint32 charId) -> std::vector<BotItemInfo>
{
    std::vector<BotItemInfo> result;

    auto* PChar = liveBot(charId);
    if (PChar == nullptr)
    {
        return result;
    }

    std::unordered_map<CItem*, int8> equippedSlot;
    for (uint8 slot = SLOT_MAIN; slot <= SLOT_BACK; ++slot)
    {
        if (auto* PItem = PChar->getEquip(static_cast<SLOTTYPE>(slot)))
        {
            equippedSlot[PItem] = static_cast<int8>(slot);
        }
    }

    for (const auto containerId : kEquipContainers)
    {
        auto* PContainer = PChar->getStorage(containerId);
        if (PContainer == nullptr)
        {
            continue;
        }

        for (uint8 i = 1; i <= PContainer->GetSize(); ++i)
        {
            if (auto* PItem = PContainer->GetItem(i))
            {
                const auto it = equippedSlot.find(PItem);
                result.push_back({ containerId, i, PItem->getID(), PItem->getName(), PItem->getQuantity(),
                                   it != equippedSlot.end() ? it->second : static_cast<int8>(-1) });
            }
        }
    }

    return result;
}

} // namespace botutils
