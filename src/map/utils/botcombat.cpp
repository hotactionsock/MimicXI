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

#include "botcombat.h"

#include "botinventory.h"
#include "botlog.h"
#include "botutils.h"

#include "common/earth_time.h"
#include "common/logging.h"
#include "common/settings.h"
#include "common/utils.h"
#include "common/xirand.h"

#include "ai/ai_container.h"
#include "ai/controllers/world_bot_controller.h"
#include "ai/helpers/pathfind.h"
#include "ai/states/magic_state.h"
#include "entities/char_entity.h"
#include "entities/mob_entity.h"
#include "item_container.h"
#include "map_engine.h"
#include "map_networking.h"
#include "map_session.h"
#include "map_session_container.h"
#include "status_effect.h"
#include "status_effect_container.h"
#include "treasure_pool.h"
#include "utils/charutils.h"
#include "utils/itemutils.h"
#include "lua/luautils.h"
#include "utils/zoneutils.h"
#include "zone.h"
#include "zone_entities.h"
#include "ability.h"
#include "items/item_weapon.h"
#include "alliance.h"
#include "party.h"
#include "navmesh/navmesh.h"

#include <algorithm>
#include <cmath>
#include <vector>

#include <unordered_map>
#include "recast_container.h"
#include "enums/emote.h"
#include "packets/c2s/0x05d_motion.h"
#include "packets/basic.h"
#include "packet_system.h"
#include "spell.h"
#include "utils/battleutils.h"
#include "weapon_skill.h"

#include <format>
#include <list>

namespace botutils
{

namespace
{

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

auto isFightable(CMobEntity* PMob) -> bool
{
    return PMob->isAlive() && PMob->status != xi::Status::Disappear && !PMob->PAI->IsUntargetable() &&
           PMob->PMaster == nullptr && PMob->allegiance == xi::Allegiance::Mob;
}

// Prey for a group of partySize by the engine's /check, same as zone scoring.
auto suitsLevel(CMobEntity* PMob, uint8 level, uint8 partySize = 1) -> bool
{
    return IsBotPrey(level, PMob->GetMLevel() + PMob->getMod(xi::Mod::EXP_LVL_MOD), partySize);
}

auto isAttacking(CMobEntity* PMob, CCharEntity* PChar) -> bool
{
    return PMob->PAI->IsEngaged() && PMob->GetBattleTarget() == PChar;
}

// charId -> mobId -> until when it's left alone (see MarkBotTargetUnreachable).
std::unordered_map<uint32, std::unordered_map<uint32, timer::time_point>> g_unreachable;

auto unreachable(uint32 charId, uint32 mobId) -> bool
{
    const auto bot = g_unreachable.find(charId);
    if (bot == g_unreachable.end())
    {
        return false;
    }

    const auto mob = bot->second.find(mobId);
    if (mob == bot->second.end())
    {
        return false;
    }

    if (timer::now() >= mob->second)
    {
        bot->second.erase(mob);
        return false;
    }

    return true;
}

// Can the bot walk to pos? A navmesh path that arrives, and not up or down a
// cliff (a mob far below the ledge the bot stands on). No navmesh = assume so.
constexpr float kMaxTargetHeightDiff = 8.0f;

auto reachable(CCharEntity* PChar, const position_t& pos) -> bool
{
    if (std::abs(pos.y - PChar->loc.p.y) > kMaxTargetHeightDiff)
    {
        return false;
    }

    auto* navMesh = PChar->loc.zone->navMesh();
    if (navMesh == nullptr)
    {
        return true;
    }

    const auto path = navMesh->findPath(PChar->loc.p, pos);
    return path.has_value() && !path->isPartial;
}

auto findAttacker(CCharEntity* PChar) -> std::optional<BotTarget>
{
    std::optional<BotTarget> best;

    // clang-format off
    PChar->loc.zone->GetZoneEntities()->ForEachMob([&](CMobEntity* PMob)
    {
        if (!isFightable(PMob) || !isAttacking(PMob, PChar) || unreachable(PChar->id, PMob->id))
        {
            return;
        }

        const float d = distance(PChar->loc.p, PMob->loc.p);
        if (!best || d < best->distance)
        {
            best = BotTarget{ PMob->id, PMob->loc.p, d, true };
        }
    });
    // clang-format on

    return best;
}

} // namespace

void MarkBotTargetUnreachable(uint32 charId, uint32 mobId, uint32 seconds)
{
    g_unreachable[charId][mobId] = timer::now() + std::chrono::seconds(seconds);
}

auto IsBotTargetUnreachable(uint32 charId, uint32 mobId) -> bool
{
    return unreachable(charId, mobId);
}

auto FindBotAttacker(uint32 charId) -> std::optional<BotTarget>
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr)
    {
        return std::nullopt;
    }

    return findAttacker(PChar);
}

namespace
{

// How efficiently a group of partySize turns a mob of this con into EXP per
// hour - EXP per kill against how long the kill takes. A solo bot kills Easy
// Prey fast but for little; a full party chews through Tough mobs. Only cons
// inside the group's prey band are ever asked about (IsBotPrey).
auto expPerHourWeight(EMobDifficulty con, uint8 partySize) -> float
{
    if (partySize >= 5)
    {
        switch (con)
        {
            case EMobDifficulty::EvenMatch:
                return 0.9f;
            case EMobDifficulty::Tough:
                return 1.0f;
            case EMobDifficulty::VeryTough:
                return 0.85f;
            default:
                return 0.3f;
        }
    }

    if (partySize >= 3)
    {
        switch (con)
        {
            case EMobDifficulty::DecentChallenge:
                return 0.75f;
            case EMobDifficulty::EvenMatch:
                return 1.0f;
            case EMobDifficulty::Tough:
                return 0.9f;
            default:
                return 0.3f;
        }
    }

    switch (con)
    {
        case EMobDifficulty::EasyPrey:
            return 0.45f;
        case EMobDifficulty::DecentChallenge:
            return 0.9f;
        case EMobDifficulty::EvenMatch:
            return 1.0f;
        default:
            return 0.3f;
    }
}

constexpr float kTargetTravelYalms = 30.0f; // a mob this far away is worth half as much (walking time)
constexpr float kNeighbourYalms    = 20.0f; // what lives this far around prey is looked at (links, adds)
constexpr float kDangerBesideYalms = 15.0f; // an aggressive mob that outclasses the bot this close to prey: not that prey
constexpr float kSoloDangerBesideYalms = 20.0f; // ...for a bot on its own
constexpr float kAddYalms          = 12.0f; // an aggressive mob this close to prey joins the fight
constexpr float kLinkPenalty       = 2.0f;  // each mob that would link: worth this many times less (1 + n * this)
constexpr float kAddPenalty        = 0.75f;

} // namespace

auto FindBotTarget(uint32 charId, float radius, uint8 partySize, uint8 huntLevel) -> std::optional<BotTarget>
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr)
    {
        return std::nullopt;
    }

    if (auto attacker = findAttacker(PChar))
    {
        return attacker;
    }

    const uint8 level = huntLevel > 0 ? huntLevel : PChar->GetMLevel();

    struct Candidate
    {
        BotTarget   target;
        float       score;
        CMobEntity* mob;
    };
    std::vector<Candidate> candidates;

    // What else lives around the prey (a pull that brings friends kills
    // parties): mobs that would link to it, aggressive ones that would join
    // the fight, and ones that outclass the bot right beside it.
    struct Neighbour
    {
        CMobEntity* mob;
        bool        aggressive;
        bool        outclasses;
    };
    std::vector<Neighbour> neighbours;

    // clang-format off
    PChar->loc.zone->GetZoneEntities()->ForEachMob([&](CMobEntity* PMob)
    {
        if (PMob != nullptr && !PMob->isDead() && PMob->PAI->IsSpawned() && PMob->PMaster == nullptr && !PMob->PAI->IsEngaged() &&
            distance(PChar->loc.p, PMob->loc.p) <= radius + kNeighbourYalms)
        {
            const bool aggressive = (PMob->getMobMod(xi::MobMod::AlwaysAggro) != 0 || PMob->m_Aggro) && !PMob->m_neutral &&
                                    PMob->getMobMod(xi::MobMod::NoAggro) == 0 && charutils::CheckMob(level, PMob) > EMobDifficulty::TooWeak;
            // (tougher than its prey band - and than an Even Match, whatever the band)
            const int32 mobLevel   = PMob->GetMLevel() + PMob->getMod(xi::Mod::EXP_LVL_MOD);
            // (solo, much tighter: anything aggressive above Easy Prey - a lone bot can't take a second mob)
            const auto  con        = charutils::CheckMobLevel(level, mobLevel);
            const bool  outclasses = partySize <= 1 ? con > EMobDifficulty::EasyPrey
                                                    : !IsBotPrey(level, mobLevel, partySize) && con > EMobDifficulty::EvenMatch;
            neighbours.push_back({ PMob, aggressive, outclasses });
        }

        if (!isFightable(PMob) || PMob->m_Type != xi::MobType::Normal || !suitsLevel(PMob, level, partySize) ||
            unreachable(PChar->id, PMob->id))
        {
            return;
        }

        // Leave other people's fights alone: unclaimed and not already busy.
        if (PMob->PAI->IsEngaged() || (PMob->m_OwnerID.isSet() && PMob->m_OwnerID.UniqueNo != PChar->id))
        {
            return;
        }

        const float d = distance(PChar->loc.p, PMob->loc.p);
        if (d > radius)
        {
            return;
        }

        const auto  con   = charutils::CheckMobLevel(level, PMob->GetMLevel() + PMob->getMod(xi::Mod::EXP_LVL_MOD));
        const float score = expPerHourWeight(con, partySize) / (1.0f + d / kTargetTravelYalms);
        candidates.push_back(Candidate{ BotTarget{ PMob->id, PMob->loc.p, d, false }, score, PMob });
    });
    // clang-format on

    // A mob that outclasses the bot right beside the prey: not that one at
    // all. Each that would link (its link party - the engine's own rule: other
    // families always, its own family when it links) or aggro in the fight:
    // worth much less - an isolated mob is the pull.
    const bool solo = partySize <= 1;
    for (auto& c : candidates)
    {
        uint32 links = 0;
        uint32 adds  = 0;
        for (const auto& n : neighbours)
        {
            if (n.mob == c.mob)
            {
                continue;
            }

            const float d = distance(c.mob->loc.p, n.mob->loc.p);
            if (n.outclasses && n.aggressive && d <= (solo ? kSoloDangerBesideYalms : kDangerBesideYalms))
            {
                c.score = 0.0f;
                break;
            }

            const bool sameParty = c.mob->PParty != nullptr && n.mob->PParty == c.mob->PParty &&
                                   (n.mob->m_Family != c.mob->m_Family || c.mob->m_Link != 0);
            const bool kin       = c.mob->m_Link != 0 && n.mob->m_Family == c.mob->m_Family;
            if ((sameParty || kin) && d <= static_cast<float>(n.mob->getMobMod(xi::MobMod::LinkRadius)) + 3.0f)
            {
                ++links;
            }
            else if (n.aggressive && d <= kAddYalms)
            {
                ++adds;
            }
        }

        // Solo: any link at all, or two aggressive mobs that would join in -
        // not that one (a party can take an add; a lone bot dies to it).
        if (solo && (links > 0 || adds > 1))
        {
            c.score = 0.0f;
        }

        if (c.score > 0.0f)
        {
            c.score /= 1.0f + kLinkPenalty * static_cast<float>(links) + kAddPenalty * static_cast<float>(adds);
        }
    }

    std::erase_if(candidates,
                  [](const Candidate& c)
                  {
                      return c.score <= 0.0f;
                  });

    std::sort(candidates.begin(), candidates.end(),
              [](const Candidate& a, const Candidate& b)
              {
                  return a.score > b.score;
              });

    // The best few it can actually walk to (a path check each - only a few).
    constexpr std::size_t kReachChecks = 4;
    for (std::size_t i = 0; i < candidates.size() && i < kReachChecks; ++i)
    {
        if (reachable(PChar, candidates[i].target.pos))
        {
            return candidates[i].target;
        }

        MarkBotTargetUnreachable(PChar->id, candidates[i].target.mobId, 60);
    }

    return std::nullopt;
}

auto FindBotPartyThreat(uint32 charId, float radius) -> std::optional<BotTarget>
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr || PChar->PParty == nullptr || PChar->isDead())
    {
        return std::nullopt;
    }

    // Party members in this zone, by id, and the leader's current target.
    std::unordered_map<uint32, CBattleEntity*> members;
    for (auto* PMember : PChar->PParty->members)
    {
        if (PMember != nullptr && PMember->loc.zone == PChar->loc.zone && PMember->isAlive())
        {
            members[PMember->id] = PMember;
        }
    }

    if (members.size() <= 1)
    {
        return std::nullopt;
    }

    // The leader's current fight, if any. Never dereference GetLeader() itself:
    // when the leader changes zone its entity is destroyed and dropped from
    // `members`, but the party keeps the stale leader pointer until it reloads.
    // Only a leader still found among the live members is used.
    uint32      leaderTarget = 0;
    const auto* PLeaderPtr   = PChar->PParty->GetLeader();
    for (auto* PMember : PChar->PParty->members)
    {
        if (PMember != nullptr && PMember == PLeaderPtr && PMember->PAI->IsEngaged())
        {
            if (auto* PLeaderTarget = PMember->GetBattleTarget())
            {
                leaderTarget = PLeaderTarget->id;
            }
        }
    }

    std::optional<BotTarget> best;
    int                      bestRank = 0;
    uint8                    bestHpp  = 255;

    // clang-format off
    PChar->loc.zone->GetZoneEntities()->ForEachMob([&](CMobEntity* PMob)
    {
        if (!isFightable(PMob) || !PMob->PAI->IsEngaged())
        {
            return;
        }

        auto* PVictim = PMob->GetBattleTarget();
        if (PVictim == nullptr || !members.contains(PVictim->id))
        {
            return;
        }

        const float d = distance(PChar->loc.p, PMob->loc.p);
        if (d > radius)
        {
            return;
        }

        // Rank: the leader's fight > anything else on the party. Then the most
        // hurt victim, then the nearest.
        const int   rank = PMob->id == leaderTarget ? 2 : 1;
        const uint8 hpp  = PVictim->GetHPP();
        if (!best || rank > bestRank || (rank == bestRank && (hpp < bestHpp || (hpp == bestHpp && d < best->distance))))
        {
            best     = BotTarget{ PMob->id, PMob->loc.p, d, PVictim == PChar };
            bestRank = rank;
            bestHpp  = hpp;
        }
    });
    // clang-format on

    return best;
}

auto GetBotPartyAdds(uint32 charId, float radius) -> std::vector<uint32>
{
    std::vector<uint32> result;

    auto* PChar = liveBot(charId);
    if (PChar == nullptr || PChar->isDead() || PChar->loc.zone == nullptr)
    {
        return result;
    }

    std::unordered_set<uint32> members{ PChar->id };
    std::unordered_set<uint32> fought;
    if (PChar->PParty != nullptr)
    {
        for (auto* PMember : PChar->PParty->members)
        {
            if (PMember != nullptr && PMember->loc.zone == PChar->loc.zone && PMember->isAlive())
            {
                members.insert(PMember->id);
                if (auto* PTarget = PMember->GetBattleTarget(); PTarget != nullptr && PMember->PAI->IsEngaged())
                {
                    fought.insert(PTarget->id);
                }
            }
        }
    }

    if (auto* PTarget = PChar->GetBattleTarget())
    {
        fought.insert(PTarget->id);
    }

    // clang-format off
    PChar->loc.zone->GetZoneEntities()->ForEachMob([&](CMobEntity* PMob)
    {
        if (!isFightable(PMob) || !PMob->PAI->IsEngaged() || fought.contains(PMob->id) ||
            distance(PChar->loc.p, PMob->loc.p) > radius)
        {
            return;
        }

        auto* PVictim = PMob->GetBattleTarget();
        if (PVictim != nullptr && members.contains(PVictim->id))
        {
            result.push_back(PMob->id);
        }
    });
    // clang-format on

    return result;
}

auto EngageBotTarget(uint32 charId, uint32 mobId) -> bool
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr || PChar->isDead())
    {
        return false;
    }

    auto* controller = dynamic_cast<CWorldBotController*>(PChar->PAI->GetController());
    auto* PMob       = dynamic_cast<CMobEntity*>(PChar->loc.zone->GetEntity(EntityTargId(mobId), TYPE_MOB));
    if (controller == nullptr || PMob == nullptr || PMob->id != mobId)
    {
        return false;
    }

    // Stand up first - /heal and fighting don't mix.
    PChar->StatusEffectContainer->DelStatusEffectSilent(xi::StatusEffect::Healing);

    return controller->Engage(EntityId(PMob));
}

void SetBotHealing(uint32 charId, bool on)
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr || PChar->isDead())
    {
        return;
    }

    if (!on)
    {
        PChar->StatusEffectContainer->DelStatusEffectSilent(xi::StatusEffect::Healing);
        return;
    }

    if (PChar->PAI->IsEngaged() || PChar->StatusEffectContainer->HasStatusEffect(xi::StatusEffect::Healing))
    {
        return;
    }

    // Same as GP_CLI_COMMAND_CAMP's enableHealing.
    PChar->PAI->ClearStateStack();
    const auto healingTickDelay = std::chrono::seconds(settings::get<uint8>("map.HEALING_TICK_DELAY"));
    PChar->StatusEffectContainer->AddStatusEffect(xi::StatusEffect::Healing, 0, 0, healingTickDelay, 0s);
}

// Loot claims (worldbots_bcnm.lua): the bot that spent its seals on a
// battlefield gets the item it went in for. claimant -> { item, until }.
namespace
{
struct LootClaim
{
    uint16 itemId;
    time_t until;
};

std::unordered_map<uint32, LootClaim> g_lootClaims;

// The pool member (if any) with a live claim on itemId.
auto claimantOf(const std::vector<CCharEntity*>& members, uint16 itemId) -> uint32
{
    const time_t now = std::time(nullptr);
    for (auto* PMember : members)
    {
        if (PMember == nullptr)
        {
            continue;
        }

        const auto it = g_lootClaims.find(PMember->id);
        if (it != g_lootClaims.end() && it->second.itemId == itemId && now < it->second.until)
        {
            return PMember->id;
        }
    }

    return 0;
}
} // namespace

namespace
{
struct LootCouncil
{
    uint32 leaderId;
    time_t until;
};
std::unordered_map<uint32, LootCouncil> g_lootCouncils; // mobId -> council
std::unordered_map<uint16, uint16>      g_lootProxies;   // abjuration -> the armour it becomes
std::unordered_map<uint16, uint16>      g_lootProxiesHq; // ...and its HQ
} // namespace

void SetLootItemProxy(uint16 itemId, uint16 proxyId, uint16 proxyHqId)
{
    if (proxyId == 0)
    {
        g_lootProxies.erase(itemId);
        g_lootProxiesHq.erase(itemId);
        return;
    }
    g_lootProxies[itemId] = proxyId;
    if (proxyHqId != 0)
    {
        g_lootProxiesHq[itemId] = proxyHqId;
    }
}

auto LootItemProxy(uint16 itemId) -> uint16
{
    const auto it = g_lootProxies.find(itemId);
    return it != g_lootProxies.end() ? it->second : 0;
}

void SetMobLootCouncil(uint32 mobId, uint32 leaderId, uint32 seconds)
{
    if (leaderId == 0 || seconds == 0)
    {
        g_lootCouncils.erase(mobId);
        return;
    }
    g_lootCouncils[mobId] = { leaderId, std::time(nullptr) + static_cast<time_t>(seconds) };
}

auto LootCouncilLeader(uint32 mobId) -> uint32
{
    const auto it = g_lootCouncils.find(mobId);
    if (it == g_lootCouncils.end() || std::time(nullptr) >= it->second.until)
    {
        return 0;
    }
    return it->second.leaderId;
}

void NoteBotShellLoot(uint32 charId, uint16 itemId, uint32 quantity)
{
    if (auto note = luautils::detail::findGlobalLuaFunction("xi.worldbots.lsbank.noteShellLoot"); note.valid())
    {
        note(charId, itemId, quantity);
    }
}

auto LootCouncilWinner(const std::vector<CCharEntity*>& members, uint32 mobId, uint16 itemId, bool* counts) -> CCharEntity*
{
    if (counts != nullptr)
    {
        *counts = true;
    }
    const auto it = g_lootCouncils.find(mobId);
    if (it == g_lootCouncils.end() || std::time(nullptr) >= it->second.until)
    {
        return nullptr;
    }

    const auto* PItem = xi::items::lookup(itemId);
    const bool  rare  = PItem != nullptr && PItem->hasFlag(ItemFlag::Rare);
    const auto  canTake = [&](CCharEntity* PMember)
    {
        return PMember != nullptr && PMember->getStorage(LOC_INVENTORY)->GetFreeSlotsCount() > 0 &&
               !(rare && charutils::HasItem(PMember, itemId));
    };

    // First in line for it (the leader's call at the start of the fight).
    if (const uint32 claimant = claimantOf(members, itemId); claimant != 0)
    {
        for (auto* PMember : members)
        {
            if (PMember && PMember->id == claimant && canTake(PMember))
            {
                g_lootClaims.erase(claimant); // (used: a second copy goes on down the line)
                return PMember;
            }
        }
    }

    // Gear nobody was first in line for: a member whose job can wear it (an
    // Aegishjalmr went to a White Mage) - then the leader keeps the rest
    // (materials, crystals, gear nobody here can use) for the linkshell - or,
    // holding a Rare one already, the first member who can take it.
    const uint16 proxy  = LootItemProxy(itemId); // (an abjuration: judged as its armour)
    const auto*  PJudge = proxy != 0 ? xi::items::lookup(proxy) : PItem;
    // Who can wear it (an abjuration: its armour) and hasn't got it - the
    // armour itself, NQ or HQ, Rare too: the abjuration wasted on them. Then
    // the leader's rules, from worldbots_endgame.lua (councilPick: the fewest
    // HNM items had, then whose job gets most from its stats - INT and Magic
    // Attack to the Black Mages, MND to the White Mages - then the gain);
    // without the script, the fewest had and then the gain here.
    if (const auto* PEquip = dynamic_cast<const CItemEquipment*>(PJudge))
    {
        const uint16 proxyHq = [&]() -> uint16
        {
            const auto hq = g_lootProxiesHq.find(itemId);
            return hq != g_lootProxiesHq.end() ? hq->second : 0;
        }();
        std::vector<CCharEntity*> candidates;
        for (auto* PMember : members)
        {
            if (canTake(PMember) && (PEquip->getJobs() & (1 << (static_cast<uint8>(PMember->GetMJob()) - 1))) != 0 &&
                !(proxy != 0 && charutils::HasItem(PMember, proxy)) && !(proxyHq != 0 && charutils::HasItem(PMember, proxyHq)))
            {
                candidates.push_back(PMember);
            }
        }

        if (!candidates.empty())
        {
            if (auto pick = luautils::detail::findGlobalLuaFunction("xi.worldbots.endgame.councilPick"); pick.valid())
            {
                auto ids = ::lua.create_table();
                for (std::size_t n = 0; n < candidates.size(); ++n)
                {
                    ids[n + 1] = candidates[n]->id;
                }
                const auto result = pick(itemId, PJudge->getID(), ids);
                if (result.valid())
                {
                    const sol::object chosen = result.get<sol::object>(0);
                    if (chosen.is<uint32>())
                    {
                        const uint32 chosenId = chosen.as<uint32>();
                        for (auto* PMember : candidates)
                        {
                            if (PMember->id == chosenId)
                            {
                                return PMember;
                            }
                        }
                    }
                }
                else
                {
                    sol::error err = result;
                    ShowError("Loot council: councilPick failed: %s", err.what());
                }
            }

            CCharEntity* PBest    = nullptr;
            int32        bestHad  = 0;
            float        bestGain = 0.0f;
            for (auto* PMember : candidates)
            {
                const int32 had  = charutils::GetCharVar(PMember, "[WB]HnmLoot");
                const float gain = IsBotEntity(PMember) ? EvaluateBotGearItem(PMember->id, PJudge->getID()) : 0.0f;
                if (PBest == nullptr || had < bestHad || (had == bestHad && gain > bestGain))
                {
                    PBest    = PMember;
                    bestHad  = had;
                    bestGain = gain;
                }
            }
            return PBest;
        }
    }

    // The leader keeps the rest for the linkshell - not one of its own shares.
    if (counts != nullptr)
    {
        *counts = false;
    }
    for (auto* PMember : members)
    {
        if (PMember && PMember->id == it->second.leaderId && canTake(PMember))
        {
            return PMember;
        }
    }
    for (auto* PMember : members)
    {
        if (canTake(PMember))
        {
            return PMember;
        }
    }
    return nullptr;
}

void SetBotLootClaim(uint32 charId, uint16 itemId, uint32 seconds)
{
    if (itemId == 0 || seconds == 0)
    {
        g_lootClaims.erase(charId);
        return;
    }

    g_lootClaims[charId] = { itemId, std::time(nullptr) + static_cast<time_t>(seconds) };
}

auto LotBotTreasure(uint32 charId) -> uint8
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr || PChar->PTreasurePool == nullptr)
    {
        return 0;
    }

    const auto& members          = PChar->PTreasurePool->getMembers();
    const bool  sharedPool       = members.size() > 1;
    const bool  realPlayerInPool = std::any_of(members.begin(), members.end(),
                                               [](CCharEntity* PMember)
                                               {
                                                   return PMember != nullptr && !IsBotEntity(PMember);
                                               });

    uint8 lotted = 0;
    for (const auto& item : PChar->PTreasurePool->getItems())
    {
        if (item.ID == 0 || PChar->PTreasurePool->hasLottedItem(PChar, item.SlotID) ||
            PChar->PTreasurePool->hasPassedItem(PChar, item.SlotID))
        {
            continue;
        }

        // Claimed (the initiator's focus item): the claimant lots top, the
        // rest of the pool passes.
        if (const uint32 claimant = sharedPool ? claimantOf(members, item.ID) : 0; claimant != 0)
        {
            if (claimant != PChar->id)
            {
                PChar->PTreasurePool->passItem(PChar, item.SlotID);
                continue;
            }

            if (PChar->getStorage(LOC_INVENTORY)->GetFreeSlotsCount() > 0)
            {
                PChar->PTreasurePool->lotItem(PChar, item.SlotID, 1000);
                ++lotted;
                continue;
            }
        }

        // Party etiquette: pass on gear it can't wear and scrolls it can't
        // learn, so whoever can use them gets them. With a real player in the
        // pool, it also leaves them the rest (crafting materials, sellables) -
        // a bot has no use for the gil.
        if (sharedPool && !IsBotKeeperLoot(PChar, item.ID) && (realPlayerInPool || IsGearOrScroll(item.ID)))
        {
            PChar->PTreasurePool->passItem(PChar, item.SlotID);
            continue;
        }

        if (PChar->getStorage(LOC_INVENTORY)->GetFreeSlotsCount() == 0)
        {
            break;
        }

        // A Rare item it already holds can't be had twice - pass, as a player
        // would (lotting it anyway is refused and logged as packet injection).
        if (const auto* PItem = xi::items::lookup(item.ID); PItem != nullptr && PItem->hasFlag(ItemFlag::Rare) && charutils::HasItem(PChar, item.ID))
        {
            PChar->PTreasurePool->passItem(PChar, item.SlotID);
            continue;
        }

        PChar->PTreasurePool->lotItem(PChar, item.SlotID, static_cast<uint16>(xirand::GetRandomNumber(1, 1000)));
        ++lotted;
    }

    return lotted;
}

auto AcceptBotRaise(uint32 charId) -> bool
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr || !PChar->isDead() || PChar->m_hasRaise == 0)
    {
        return false;
    }

    // As the raise menu's Accept does (GP_CLI_COMMAND_ACTION RaiseMenu).
    PChar->Raise();
    return true;
}

// A Ranger's or Corsair's bow, crossbow or gun, when it has ammo in: its
// weapon skills are theirs to use beside the hand weapon's (nullptr otherwise).
namespace
{
auto BotShootingWeapon(CCharEntity* PChar) -> CItemWeapon*
{
    const auto job = PChar->GetMJob();
    if (job != xi::Job::RNG && job != xi::Job::COR)
    {
        return nullptr;
    }
    auto* PRanged = dynamic_cast<CItemWeapon*>(PChar->m_Weapons[SLOT_RANGED]);
    if (PRanged == nullptr || PRanged->getSkillType() == xi::SkillType::Throwing || PChar->getEquip(SLOT_AMMO) == nullptr)
    {
        return nullptr;
    }
    return PRanged;
}
} // namespace

auto UseBotWeaponSkill(uint32 charId, uint16 wsId) -> uint16
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr || PChar->isDead() || !PChar->PAI->IsEngaged() || PChar->health.tp < 1000)
    {
        return 0;
    }

    auto* PTarget    = PChar->GetBattleTarget();
    auto* PWeapon    = dynamic_cast<CItemWeapon*>(PChar->m_Weapons[SLOT_MAIN]);
    auto* PRanged    = BotShootingWeapon(PChar);
    auto* controller = dynamic_cast<CWorldBotController*>(PChar->PAI->GetController());

    // With none asked for: a Ranger fires its bow or gun's (Flaming Arrow,
    // Hot Shot...), a Corsair with no sword in hand its gun's.
    auto* PDefault = PWeapon;
    if (PRanged != nullptr && (PChar->GetMJob() == xi::Job::RNG || PWeapon == nullptr))
    {
        PDefault = PRanged;
    }

    if (PTarget == nullptr || (PDefault == nullptr && PRanged == nullptr) || controller == nullptr)
    {
        return 0;
    }

    // The requested weapon skill - its hand weapon's or (a shooter's) its bow
    // or gun's, as worldbots_skillchain.lua scored them - or the strongest it
    // knows for its default weapon type.
    CWeaponSkill* PBest = nullptr;
    for (auto* PFrom : { PWeapon, PRanged })
    {
        if (PFrom == nullptr || (wsId == 0 && PFrom != PDefault) || PBest != nullptr)
        {
            continue;
        }
        for (auto* PSkill : battleutils::GetWeaponSkills(static_cast<uint8>(PFrom->getSkillType())))
        {
            if (PSkill == nullptr || !charutils::hasWeaponSkill(PChar, PSkill->getID()))
            {
                continue;
            }

            if (wsId != 0)
            {
                if (PSkill->getID() == wsId)
                {
                    PBest = PSkill;
                    break;
                }
            }
            else if (PBest == nullptr || PSkill->getSkillLevel() > PBest->getSkillLevel())
            {
                PBest = PSkill;
            }
        }
    }

    if (PBest == nullptr)
    {
        return 0;
    }

    // Mid-swing or mid-ability: not yet - the next action check tries again.
    if (!PChar->PAI->CanChangeState())
    {
        return 0;
    }

    // Just finished a spell: the engine won't take a weapon skill for 2.5s
    // after one (CPlayerController::canAct) - not yet either. (Most of the
    // "engine refused it" lines: casters - WHM, PLD, RDM, a /NIN's shadows -
    // weapon skilling straight after a spell.)
    if (!controller->canAct())
    {
        return 0;
    }

    // Turned to face it, as the client turns a player who uses a weapon skill
    // (the engine refuses one at a target off to the side - a bot that had
    // drifted round a mob sat on 3000 TP for a whole fight).
    if (PTarget != PChar)
    {
        PChar->loc.p.rotation = worldAngle(PChar->loc.p, PTarget->loc.p);
        PChar->updatemask |= UPDATE_POS;
    }

    if (!controller->WeaponSkill(EntityId(PTarget), PBest->getID()))
    {
        // Its target died in the same moment: nothing wrong - the TP goes on the next one.
        if (PTarget->isDead())
        {
            return 0;
        }

        // Why not, now and then (one line per bot every 10 minutes).
        static std::unordered_map<uint32, uint32> loggedAt;
        const uint32 now = static_cast<uint32>(earth_time::timestamp());
        if (now >= loggedAt[charId] + 600)
        {
            loggedAt[charId] = now;
            const float dist   = distance(PChar->loc.p, PTarget->loc.p);
            const bool  amnesia = PChar->StatusEffectContainer->HasStatusEffect(xi::StatusEffect::Amnesia) ||
                                 PChar->StatusEffectContainer->HasStatusEffect(xi::StatusEffect::Impairment);
            const bool  ammo    = (static_cast<xi::SkillType>(PBest->getType()) == xi::SkillType::Archery ||
                                   static_cast<xi::SkillType>(PBest->getType()) == xi::SkillType::Marksmanship) &&
                                 PChar->getEquip(SLOT_AMMO) == nullptr;
            const char* reason = !facing(PChar->loc.p, PTarget->loc.p, 64)                      ? "it wasn't facing its target"
                                 : dist > PTarget->modelHitboxSize + PChar->modelHitboxSize + 4.0f ? "it was out of range"
                                 : amnesia                                                        ? "it had amnesia"
                                 : ammo                                                           ? "it had no ammo"
                                 : !charutils::canUseWeaponSkill(PChar, PBest->getID())           ? "its skill was too low"
                                 : PTarget->PAI->IsUntargetable()                                 ? "its target couldn't be targeted"
                                                                                                  : "the engine refused it";
            LogBotEvent(charId, BotLogLevel::Notable, "combat", "ws_failed",
                        std::format("{} could not use a weapon skill: {} ({} TP)", PChar->getName(), reason, PChar->health.tp),
                        std::format(R"({{"tp":{},"ws":{},"reason":"{}","dist":{:.1f}}})", PChar->health.tp, PBest->getID(), reason, dist));
        }
        return 0;
    }

    return PBest->getID();
}

auto UseBotRangedAttack(uint32 charId, uint32 mobId) -> bool
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr || PChar->isDead() || (PChar->m_Weapons[SLOT_AMMO] == nullptr && PChar->m_Weapons[SLOT_RANGED] == nullptr))
    {
        return false;
    }

    auto* controller = dynamic_cast<CWorldBotController*>(PChar->PAI->GetController());
    CBattleEntity* PTarget = nullptr;
    if (mobId == 0)
    {
        PTarget = PChar->GetBattleTarget();
    }
    else
    {
        auto* PMob = dynamic_cast<CMobEntity*>(PChar->loc.zone->GetEntity(EntityTargId(mobId), TYPE_MOB));
        PTarget    = PMob != nullptr && PMob->id == mobId ? PMob : nullptr;
    }

    // As /ra: in range (25 yalms), and not someone else's fight.
    if (controller == nullptr || PTarget == nullptr || PTarget->isDead() || distance(PChar->loc.p, PTarget->loc.p) > 24.0f)
    {
        return false;
    }

    if (auto* PMob = dynamic_cast<CMobEntity*>(PTarget); PMob != nullptr && PMob->m_OwnerID.isSet() && PMob->m_OwnerID.UniqueNo != PChar->id)
    {
        bool party = false;
        if (PChar->PParty != nullptr)
        {
            for (auto* PMember : PChar->PParty->members)
            {
                party = party || (PMember != nullptr && PMember->id == PMob->m_OwnerID.UniqueNo);
            }
        }
        if (!party)
        {
            return false;
        }
    }

    // Shooting is interrupted by moving, like casting.
    controller->ClearWanderTarget();
    if (auto* path = PChar->PAI->PathFind.get())
    {
        path->Clear();
    }

    return controller->RangedAttack(EntityId(PTarget));
}

// Does it have this ability right now? Blood pacts (and other pet commands
// from Healing Ruby on) live in the pet-command table the engine fills when
// the avatar is summoned, not in the job ability bits.
auto botHasAbility(CCharEntity* PChar, CAbility* PAbility) -> bool
{
    if (PAbility->isPetAbility() && PAbility->getID() >= ABILITY_HEALING_RUBY)
    {
        return charutils::hasPetAbility(PChar, PAbility->getID() - ABILITY_HEALING_RUBY) != 0;
    }

    return charutils::hasAbility(PChar, PAbility->getID()) != 0;
}

auto GetBotAbilities(uint32 charId) -> std::vector<BotAbility>
{
    std::vector<BotAbility> result;

    auto* PChar = liveBot(charId);
    if (PChar == nullptr)
    {
        return result;
    }

    for (const auto job : { PChar->GetMJob(), PChar->GetSJob() })
    {
        if (job == xi::Job::NONE)
        {
            continue;
        }

        for (auto* PAbility : ability::GetAbilities(job))
        {
            // Recast id 0 is shared by the 2-hours (a real recast time) and by
            // pet/no-recast entries (none) - only the former are usable.
            if (PAbility == nullptr ||
                (PAbility->getRecastId() == static_cast<Recast>(0) && PAbility->getRecastTime() <= std::chrono::seconds(0)) ||
                !botHasAbility(PChar, PAbility))
            {
                continue;
            }

            const bool onCooldown = PChar->PRecastContainer->HasRecast(RECAST_ABILITY, PAbility->getRecastId(), PAbility->getRecastTime());
            result.push_back({ PAbility->getID(), !onCooldown, (PAbility->getValidTarget() & TARGET_ENEMY) != 0 });
        }
    }

    return result;
}

auto UseBotAbility(uint32 charId, uint16 abilityId, uint32 targetId) -> bool
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr || PChar->isDead())
    {
        return false;
    }

    auto* PAbility   = ability::GetAbility(abilityId);
    auto* controller = dynamic_cast<CWorldBotController*>(PChar->PAI->GetController());
    if (PAbility == nullptr || controller == nullptr || !botHasAbility(PChar, PAbility))
    {
        return false;
    }

    CBattleEntity* PTarget = PChar;
    if ((PAbility->getValidTarget() & TARGET_ENEMY) != 0)
    {
        PTarget = PChar->GetBattleTarget();
        if (PTarget == nullptr)
        {
            return false;
        }
    }
    else if (targetId != 0 && PChar->PPet != nullptr && targetId == PChar->PPet->id)
    {
        // Its own pet (Sic, Snarl, Reward): the ability must take a pet.
        if ((PAbility->getValidTarget() & TARGET_PET) == 0 || PChar->PPet->isDead())
        {
            return false;
        }

        PTarget = static_cast<CBattleEntity*>(PChar->PPet);
    }
    else if (targetId != 0 && targetId != PChar->id)
    {
        // A party member (Curing Waltz on someone else): the ability must
        // allow it, and they must be here and in its range.
        if ((PAbility->getValidTarget() & TARGET_PLAYER_PARTY) == 0 || PChar->PParty == nullptr)
        {
            return false;
        }

        PTarget = nullptr;
        for (auto* PMember : PChar->PParty->members)
        {
            if (PMember != nullptr && PMember->id == targetId)
            {
                PTarget = PMember;
                break;
            }
        }

        if (PTarget == nullptr || PTarget->isDead() || PTarget->loc.zone != PChar->loc.zone ||
            distance(PChar->loc.p, PTarget->loc.p) > PAbility->getRange())
        {
            return false;
        }
    }

    return controller->Ability(EntityId(PTarget), abilityId);
}

auto HomepointBot(uint32 charId) -> bool
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr || !PChar->isDead())
    {
        return false;
    }

    // Revive as the home-point menu does (charutils::HomePoint with resetHPMP),
    // then persist it - the teleport reloads the character from the database.
    PChar->StatusEffectContainer->DelStatusEffectSilent(xi::StatusEffect::Weakness);
    PChar->StatusEffectContainer->DelStatusEffectSilent(xi::StatusEffect::LevelSync);
    PChar->SetDeathTime(timer::time_point::min());
    PChar->health.hp = PChar->GetMaxHP();
    PChar->health.mp = PChar->GetMaxMP();
    PChar->animation = xi::Animation::None;

    charutils::SaveCharStats(PChar);
    charutils::SaveDeathTime(PChar);

    const auto destination = PChar->profile.home_point.destination;
    const auto pos         = PChar->profile.home_point.p;

    return TeleportBotCharacter(charId, destination, pos.x, pos.y, pos.z, pos.rotation) != nullptr;
}

// ---- Spellcasting -----------------------------------------------------------

auto GetBotSpells(uint32 charId) -> std::vector<BotSpell>
{
    std::vector<BotSpell> result;

    auto* PChar = liveBot(charId);
    if (PChar == nullptr)
    {
        return result;
    }

    for (uint16 id = 1; id < 1024; ++id)
    {
        if (!PChar->m_SpellList[id])
        {
            continue;
        }

        auto* PSpell = spell::GetSpell(static_cast<SpellID>(id));
        if (PSpell == nullptr || PSpell->getSpellGroup() == SPELLGROUP_TRUST || !spell::CanUseSpell(PChar, PSpell))
        {
            continue;
        }

        const bool onCooldown = PChar->PRecastContainer->HasRecast(RECAST_MAGIC, static_cast<Recast>(id), 0s);

        // (ninjutsu: no MP - the spell table holds its tool's item id there,
        // Shihei's 1179 for Utsusemi; hasMPCost() is what the cast itself checks)
        result.push_back({ id,
                           PSpell->hasMPCost() ? PSpell->getMPCost() : static_cast<uint16>(0),
                           static_cast<uint8>(PSpell->getSkillType()),
                           static_cast<uint8>(PSpell->getSpellGroup()),
                           PSpell->canTargetEnemy(),
                           !onCooldown,
                           static_cast<uint8>(PSpell->getElement()),
                           HumanName(PSpell->getName()) });
    }

    return result;
}

auto CastBotSpell(uint32 charId, uint16 spellId, uint32 targetId) -> BotCastResult
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr || PChar->isDead() || spellId == 0 || spellId >= 1024 || !PChar->m_SpellList[spellId])
    {
        return BotCastResult::Invalid;
    }

    auto* PSpell     = spell::GetSpell(static_cast<SpellID>(spellId));
    auto* controller = dynamic_cast<CWorldBotController*>(PChar->PAI->GetController());
    if (PSpell == nullptr || controller == nullptr || !spell::CanUseSpell(PChar, PSpell))
    {
        return BotCastResult::Invalid;
    }

    if (PChar->PRecastContainer->HasRecast(RECAST_MAGIC, static_cast<Recast>(spellId), 0s) || PChar->PAI->IsCurrentState<CMagicState>())
    {
        return BotCastResult::NotReady;
    }

    if (PSpell->hasMPCost() && PChar->health.mp < PSpell->getMPCost())
    {
        return BotCastResult::NoMP;
    }

    CBattleEntity* PTarget = PChar;
    if (PSpell->canTargetEnemy())
    {
        PTarget = PChar->GetBattleTarget();

        // A particular enemy (an add to put to sleep): a live mob in its zone.
        if (targetId != 0 && (PTarget == nullptr || PTarget->id != targetId))
        {
            auto* PMob = dynamic_cast<CMobEntity*>(PChar->loc.zone ? PChar->loc.zone->GetEntity(static_cast<uint16>(targetId & 0xFFF), TYPE_MOB) : nullptr);
            PTarget    = (PMob != nullptr && PMob->id == targetId && isFightable(PMob)) ? PMob : nullptr;
        }

        if (PTarget == nullptr || distance(PChar->loc.p, PTarget->loc.p) > PSpell->getRange())
        {
            return BotCastResult::NoTarget;
        }
    }
    else if (targetId != 0 && targetId != PChar->id && (PSpell->getValidTarget() & TARGET_PLAYER_DEAD) != 0)
    {
        // A spell for the dead (Raise, Arise - valid target "dead player" only):
        // anyone dead here, in its party or not. (It used to be party members
        // only, and alive - so no bot ever raised anyone.)
        PTarget = PChar->loc.zone ? PChar->loc.zone->GetCharByID(targetId) : nullptr;
        if (PTarget == nullptr || !PTarget->isDead() || distance(PChar->loc.p, PTarget->loc.p) > PSpell->getRange())
        {
            return BotCastResult::NoTarget;
        }
    }
    else if (targetId != 0 && targetId != PChar->id)
    {
        // A party member: the spell must allow it, and they must be here. (An
        // Indi- spell under Entrust: on a party member, as the ability allows.)
        const bool entrusted = (PSpell->getValidTarget() & TARGET_PLAYER_PARTY_ENTRUST) != 0 &&
                               PChar->StatusEffectContainer->HasStatusEffect(xi::StatusEffect::Entrust);
        if (((PSpell->getValidTarget() & TARGET_PLAYER_PARTY) == 0 && !entrusted) || PChar->PParty == nullptr)
        {
            return BotCastResult::Invalid;
        }

        PTarget = nullptr;
        for (auto* PMember : PChar->PParty->members)
        {
            if (PMember != nullptr && PMember->id == targetId)
            {
                PTarget = PMember;
                break;
            }
        }

        // Another party of the alliance, when the spell reaches it (Cure,
        // Cursna...: a healer in one party couldn't reach a tank in the other,
        // Tinnin 2026-12-04).
        if (PTarget == nullptr && (PSpell->getValidTarget() & TARGET_PLAYER_ALLIANCE) != 0 && PChar->PParty->m_PAlliance != nullptr)
        {
            for (auto* PParty : PChar->PParty->m_PAlliance->partyList)
            {
                if (PParty == nullptr || PParty == PChar->PParty)
                {
                    continue;
                }
                for (auto* PMember : PParty->members)
                {
                    if (PMember != nullptr && PMember->id == targetId)
                    {
                        PTarget = PMember;
                        break;
                    }
                }
                if (PTarget != nullptr)
                {
                    break;
                }
            }
        }

        if (PTarget == nullptr || PTarget->isDead() || PTarget->loc.zone != PChar->loc.zone ||
            distance(PChar->loc.p, PTarget->loc.p) > PSpell->getRange())
        {
            return BotCastResult::NoTarget;
        }
    }

    // Moving interrupts a spell: stop any walk, and face an enemy target.
    controller->ClearWanderTarget();
    if (auto* path = PChar->PAI->PathFind.get())
    {
        path->Clear();
        if (PTarget != PChar)
        {
            path->LookAt(PTarget->loc.p);
        }
    }

    // A Geo- spell puts its luopan where it's cast (petutils reads the spot): a
    // player's client sends it with the action, a bot has none - it went down
    // at the zone's origin. On its target.
    if (spellId >= static_cast<uint16>(SpellID::Geo_Regen) && spellId <= static_cast<uint16>(SpellID::Geo_Gravity))
    {
        PChar->m_ActionOffsetPos = { PTarget->loc.p.x, PTarget->loc.p.y, PTarget->loc.p.z, 0, 0 };
    }

    return controller->Cast(EntityId(PTarget), static_cast<SpellID>(spellId)) ? BotCastResult::Cast : BotCastResult::NotReady;
}

namespace
{

constexpr float kSongReach = 20.0f; // a chosen song target this far off still gets it

struct SongTargets
{
    uint16              spellId{};
    std::vector<uint32> ids;
};

std::unordered_map<uint32, SongTargets> songTargets;    // bot charId -> its next song's targets
std::unordered_map<uint32, SongTargets> abilityTargets; // ...its next area ability's (id in spellId)

// The chosen ids as entities: itself or its party, alive, here, within reach.
auto resolveChosen(CCharEntity* PChar, const std::vector<uint32>& ids) -> std::vector<CBattleEntity*>
{
    std::vector<CBattleEntity*> result;
    for (const uint32 id : ids)
    {
        CBattleEntity* PTarget = id == PChar->id ? PChar : nullptr;
        if (PTarget == nullptr && PChar->PParty != nullptr)
        {
            for (auto* PMember : PChar->PParty->members)
            {
                if (PMember != nullptr && PMember->id == id)
                {
                    PTarget = PMember;
                    break;
                }
            }
        }

        if (PTarget != nullptr && !PTarget->isDead() && PTarget->loc.zone == PChar->loc.zone &&
            distance(PChar->loc.p, PTarget->loc.p) <= kSongReach)
        {
            result.push_back(PTarget);
        }
    }

    return result;
}

} // namespace

void SetBotAbilityTargets(uint32 charId, uint16 abilityId, const std::vector<uint32>& targetIds)
{
    if (targetIds.empty())
    {
        abilityTargets.erase(charId);
        return;
    }

    abilityTargets[charId] = SongTargets{ abilityId, targetIds };
}

auto TakeBotAbilityTargets(CBattleEntity* PCaster, uint16 abilityId) -> std::optional<std::vector<CBattleEntity*>>
{
    if (PCaster == nullptr || PCaster->objtype != TYPE_PC || abilityTargets.empty())
    {
        return std::nullopt;
    }

    const auto it = abilityTargets.find(PCaster->id);
    if (it == abilityTargets.end())
    {
        return std::nullopt;
    }

    const auto chosen = std::move(it->second);
    abilityTargets.erase(it);
    if (chosen.spellId != abilityId)
    {
        return std::nullopt;
    }

    auto result = resolveChosen(static_cast<CCharEntity*>(PCaster), chosen.ids);
    if (result.empty())
    {
        return std::nullopt;
    }

    return result;
}

void SetBotSongTargets(uint32 charId, uint16 spellId, const std::vector<uint32>& targetIds)
{
    if (targetIds.empty())
    {
        songTargets.erase(charId);
        return;
    }

    songTargets[charId] = SongTargets{ spellId, targetIds };
}

auto TakeBotSongTargets(CBattleEntity* PCaster, CSpell* PSpell) -> std::optional<std::vector<CBattleEntity*>>
{
    if (PCaster == nullptr || PSpell == nullptr || PCaster->objtype != TYPE_PC || songTargets.empty())
    {
        return std::nullopt;
    }

    const auto it = songTargets.find(PCaster->id);
    if (it == songTargets.end())
    {
        return std::nullopt;
    }

    const auto chosen = std::move(it->second);
    songTargets.erase(it);
    if (chosen.spellId != static_cast<uint16>(PSpell->getID()) || PSpell->getSpellGroup() != SPELLGROUP_SONG)
    {
        return std::nullopt;
    }

    auto result = resolveChosen(static_cast<CCharEntity*>(PCaster), chosen.ids);
    if (result.empty())
    {
        return std::nullopt;
    }

    return result;
}

auto IsBotCasting(uint32 charId) -> bool
{
    auto* PChar = liveBot(charId);
    return PChar != nullptr && PChar->PAI->IsCurrentState<CMagicState>();
}

void SetBotFlank(uint32 charId, uint32 seconds, float angleDegrees)
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr)
    {
        return;
    }

    if (auto* controller = dynamic_cast<CWorldBotController*>(PChar->PAI->GetController()))
    {
        controller->SetFlank(std::chrono::seconds(seconds), angleDegrees * 3.14159265f / 180.0f);
    }
}

void SetBotTrickAttack(uint32 charId, uint32 allyId, uint32 seconds)
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr)
    {
        return;
    }

    if (auto* controller = dynamic_cast<CWorldBotController*>(PChar->PAI->GetController()))
    {
        controller->SetTrickAttackAlly(allyId, std::chrono::seconds(seconds));
    }
}

void SetBotCombatRange(uint32 charId, float yalms)
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr)
    {
        return;
    }

    if (auto* controller = dynamic_cast<CWorldBotController*>(PChar->PAI->GetController()))
    {
        controller->SetCombatRange(yalms);
    }
}

// ---- Travel safety ----------------------------------------------------------

auto ScanBotThreats(uint32 charId, float radius, uint8 partySize) -> std::vector<BotThreat>
{
    std::vector<BotThreat> result;

    auto* PChar = liveBot(charId);
    if (PChar == nullptr)
    {
        return result;
    }

    const uint8 level = PChar->GetMLevel();

    // clang-format off
    PChar->loc.zone->GetZoneEntities()->ForEachMob([&](CMobEntity* PMob)
    {
        if (PMob == nullptr || PMob->isDead() || !PMob->PAI->IsSpawned() || PMob->PMaster != nullptr || PMob->PAI->IsEngaged())
        {
            return;
        }

        const float d = distance(PChar->loc.p, PMob->loc.p);
        if (d > radius)
        {
            return;
        }

        // Same "am I aggressive at all" checks as CMobController::CanAggroTarget.
        const bool aggressive = (PMob->getMobMod(xi::MobMod::AlwaysAggro) != 0 || PMob->m_Aggro) && !PMob->m_neutral &&
                                PMob->getMobMod(xi::MobMod::NoAggro) == 0 &&
                                !(((PMob->m_roamFlags & xi::RoamFlag::Worm) != xi::RoamFlag::None) && PMob->IsNameHidden());
        if (!aggressive)
        {
            return;
        }

        // Prey it would happily fight anyway, and Too Weak mobs don't aggro.
        if (suitsLevel(PMob, level, partySize) || charutils::CheckMob(level, PMob) <= EMobDifficulty::TooWeak)
        {
            return;
        }

        const auto detects = static_cast<xi::Detects>(PMob->getMobMod(xi::MobMod::Detection));

        BotThreat threat{};
        threat.mobId         = PMob->id;
        threat.pos           = PMob->loc.p;
        threat.distance      = d;
        threat.sight         = (detects & xi::Detects::Sight) != xi::Detects::None;
        threat.sound         = (detects & xi::Detects::Hearing) != xi::Detects::None;
        threat.trueDetection = PMob->m_TrueDetection;
        threat.sightRange    = static_cast<float>(PMob->getMobMod(xi::MobMod::SightRange));
        threat.soundRange    = static_cast<float>(PMob->getMobMod(xi::MobMod::SoundRange));
        result.push_back(threat);
    });
    // clang-format on

    std::sort(result.begin(), result.end(),
              [](const BotThreat& a, const BotThreat& b)
              {
                  return a.distance < b.distance;
              });

    return result;
}

auto ScanBotDangers(uint32 charId, float radius, uint8 partySize, uint32 excludeId) -> std::vector<BotDanger>
{
    std::vector<BotDanger> result;

    auto* PChar = liveBot(charId);
    if (PChar == nullptr)
    {
        return result;
    }

    const uint8 level = PChar->GetMLevel();

    // clang-format off
    PChar->loc.zone->GetZoneEntities()->ForEachMob([&](CMobEntity* PMob)
    {
        if (PMob == nullptr || PMob->id == excludeId || PMob->isDead() || !PMob->PAI->IsSpawned() || PMob->PMaster != nullptr ||
            PMob->PAI->IsEngaged())
        {
            return;
        }

        const float d = distance(PChar->loc.p, PMob->loc.p);
        if (d > radius)
        {
            return;
        }

        const bool aggressive = (PMob->getMobMod(xi::MobMod::AlwaysAggro) != 0 || PMob->m_Aggro) && !PMob->m_neutral &&
                                PMob->getMobMod(xi::MobMod::NoAggro) == 0 &&
                                !(((PMob->m_roamFlags & xi::RoamFlag::Worm) != xi::RoamFlag::None) && PMob->IsNameHidden());
        if (!aggressive || charutils::CheckMob(level, PMob) <= EMobDifficulty::TooWeak)
        {
            return;
        }

        const auto detects = static_cast<xi::Detects>(PMob->getMobMod(xi::MobMod::Detection));

        BotDanger danger{};
        danger.mobId         = PMob->id;
        danger.pos           = PMob->loc.p;
        danger.distance      = d;
        danger.sight         = (detects & xi::Detects::Sight) != xi::Detects::None;
        danger.sound         = (detects & xi::Detects::Hearing) != xi::Detects::None;
        danger.trueDetection = PMob->m_TrueDetection;
        danger.sightRange    = static_cast<float>(PMob->getMobMod(xi::MobMod::SightRange));
        danger.soundRange    = static_cast<float>(PMob->getMobMod(xi::MobMod::SoundRange));
        danger.prey          = suitsLevel(PMob, level, partySize);
        danger.links         = PMob->m_Link != 0 || (PMob->PParty != nullptr && PMob->PParty->members.size() > 1);
        danger.nm            = (PMob->m_Type & xi::MobType::Notorious) != xi::MobType::Normal;
        result.push_back(danger);
    });
    // clang-format on

    std::sort(result.begin(), result.end(),
              [](const BotDanger& a, const BotDanger& b)
              {
                  return a.distance < b.distance;
              });

    return result;
}

namespace
{

auto findInventoryItem(CCharEntity* PChar, uint16 itemId) -> uint8
{
    auto* PInventory = PChar->getStorage(LOC_INVENTORY);
    if (PInventory == nullptr)
    {
        return 0;
    }

    for (uint8 slot = 1; slot <= PInventory->GetSize(); ++slot)
    {
        auto* PItem = PInventory->GetItem(slot);
        if (PItem != nullptr && PItem->getID() == itemId && PItem->getQuantity() > 0 && !PItem->isSent())
        {
            return slot;
        }
    }

    return 0;
}

} // namespace

auto UseBotItem(uint32 charId, uint16 itemId) -> bool
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr || PChar->isDead())
    {
        return false;
    }

    const uint8 slot       = findInventoryItem(PChar, itemId);
    auto*       controller = dynamic_cast<CWorldBotController*>(PChar->PAI->GetController());
    if (slot == 0 || controller == nullptr)
    {
        return false;
    }

    // Using an item is interrupted by moving, like casting.
    controller->ClearWanderTarget();
    if (auto* path = PChar->PAI->PathFind.get())
    {
        path->Clear();
    }

    auto*      PItem = PChar->getStorage(LOC_INVENTORY)->GetItem(slot);
    const auto name  = PItem ? HumanName(PItem->getName()) : std::string();
    if (!controller->UseItem(EntityId(PChar), LOC_INVENTORY, slot))
    {
        return false;
    }

    LogBotEvent(charId, BotLogLevel::Detail, "item", "used", std::format("{} used {}", PChar->getName(), name),
                std::format(R"({{"item_id":{},"item":"{}"}})", itemId, JsonEscape(name)));
    return true;
}

auto BotHasItem(uint32 charId, uint16 itemId) -> bool
{
    auto* PChar = liveBot(charId);
    return PChar != nullptr && findInventoryItem(PChar, itemId) != 0;
}

void StopBot(uint32 charId)
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr)
    {
        return;
    }

    if (auto* controller = dynamic_cast<CWorldBotController*>(PChar->PAI->GetController()))
    {
        controller->ClearWanderTarget();
    }

    if (auto* path = PChar->PAI->PathFind.get())
    {
        path->Clear();
    }
}

// ---- Skillchains and magic bursts -------------------------------------------

namespace
{

// A weapon skill's three skillchain properties.
auto propertiesOf(CWeaponSkill* PSkill) -> std::list<SKILLCHAIN_ELEMENT>
{
    return { static_cast<SKILLCHAIN_ELEMENT>(PSkill->getPrimarySkillchain()),
             static_cast<SKILLCHAIN_ELEMENT>(PSkill->getSecondarySkillchain()),
             static_cast<SKILLCHAIN_ELEMENT>(PSkill->getTertiarySkillchain()) };
}

// The resonance a target's Skillchain effect offers, as GetSkillChainEffect reads it.
auto resonanceOf(CStatusEffect* PSCEffect) -> std::list<SKILLCHAIN_ELEMENT>
{
    if (PSCEffect->GetTier() == 0)
    {
        const auto power = PSCEffect->GetPower();
        return { static_cast<SKILLCHAIN_ELEMENT>(power & 0b1111),
                 static_cast<SKILLCHAIN_ELEMENT>((power >> 4) & 0b1111),
                 static_cast<SKILLCHAIN_ELEMENT>((power >> 8) & 0b1111) };
    }

    return { static_cast<SKILLCHAIN_ELEMENT>(PSCEffect->GetPower()) };
}

auto targetSkillchainEffect(CCharEntity* PChar) -> CStatusEffect*
{
    auto* PTarget = PChar->GetBattleTarget();
    return PTarget ? PTarget->StatusEffectContainer->GetStatusEffect(xi::StatusEffect::Skillchain, 0) : nullptr;
}

} // namespace

auto GetBotWeaponSkills(uint32 charId) -> std::vector<BotWeaponSkill>
{
    std::vector<BotWeaponSkill> result;

    auto* PChar = liveBot(charId);
    if (PChar == nullptr)
    {
        return result;
    }

    // Its hand weapon's, and a shooter's bow or gun's (with ammo in) - all
    // scored alike by worldbots_skillchain.lua.
    for (auto* PWeapon : { dynamic_cast<CItemWeapon*>(PChar->m_Weapons[SLOT_MAIN]), BotShootingWeapon(PChar) })
    {
        if (PWeapon == nullptr)
        {
            continue;
        }
        for (auto* PSkill : battleutils::GetWeaponSkills(static_cast<uint8>(PWeapon->getSkillType())))
        {
            if (PSkill != nullptr && charutils::hasWeaponSkill(PChar, PSkill->getID()))
            {
                result.push_back({ PSkill->getID(),
                                   static_cast<uint16>(PSkill->getSkillLevel()),
                                   HumanName(PSkill->getName()),
                                   { PSkill->getPrimarySkillchain(), PSkill->getSecondarySkillchain(), PSkill->getTertiarySkillchain() } });
            }
        }
    }

    return result;
}

auto GetBotTargetSkillchain(uint32 charId) -> std::optional<BotSkillchainWindow>
{
    auto* PChar     = liveBot(charId);
    auto* PSCEffect = PChar ? targetSkillchainEffect(PChar) : nullptr;
    if (PSCEffect == nullptr)
    {
        return std::nullopt;
    }

    const auto now     = timer::now();
    const auto age     = now - PSCEffect->GetStartTime();
    const auto left    = PSCEffect->GetDuration() - age;
    const auto toMs    = [](auto d) { return static_cast<uint32>(std::max<int64>(0, std::chrono::duration_cast<std::chrono::milliseconds>(d).count())); };

    BotSkillchainWindow window{};
    window.tier        = static_cast<uint8>(PSCEffect->GetTier());
    window.closed      = window.tier > 0;
    window.ageMs       = toMs(age);
    window.remainingMs = toMs(left);

    if (window.closed)
    {
        window.element = static_cast<uint8>(PSCEffect->GetPower());
        for (const auto element : battleutils::GetSkillchainMagicElement(static_cast<SKILLCHAIN_ELEMENT>(window.element)))
        {
            window.burstElements.push_back(static_cast<uint8>(element));
        }
    }
    else
    {
        const auto power  = PSCEffect->GetPower();
        window.properties = { static_cast<uint8>(power & 0b1111), static_cast<uint8>((power >> 4) & 0b1111), static_cast<uint8>((power >> 8) & 0b1111) };
    }

    return window;
}

auto PredictBotSkillchain(uint32 charId, uint16 wsId) -> std::pair<uint8, uint8>
{
    auto* PChar     = liveBot(charId);
    auto* PSCEffect = PChar ? targetSkillchainEffect(PChar) : nullptr;
    auto* PSkill    = battleutils::GetWeaponSkill(wsId);
    if (PSCEffect == nullptr || PSkill == nullptr)
    {
        return { 0, 0 };
    }

    // Same timing rule as GetSkillChainEffect: a chain needs 3s since the last link.
    if (PSCEffect->GetStartTime() + 3s >= timer::now())
    {
        return { 0, 0 };
    }

    const auto skillchain = battleutils::FormSkillchain(resonanceOf(PSCEffect), propertiesOf(PSkill));
    return { static_cast<uint8>(skillchain), battleutils::GetSkillchainTier(skillchain) };
}

auto SkillchainBetween(uint16 openerWs, uint16 closerWs) -> std::pair<uint8, uint8>
{
    auto* POpener = battleutils::GetWeaponSkill(openerWs);
    auto* PCloser = battleutils::GetWeaponSkill(closerWs);
    if (POpener == nullptr || PCloser == nullptr)
    {
        return { 0, 0 };
    }

    const auto skillchain = battleutils::FormSkillchain(propertiesOf(POpener), propertiesOf(PCloser));
    return { static_cast<uint8>(skillchain), battleutils::GetSkillchainTier(skillchain) };
}

auto BotEmote(uint32 charId, uint8 emote, uint32 targetId, bool textToo) -> bool
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr || PChar->isDead())
    {
        return false;
    }

    // At someone in the zone, or at itself (no target).
    CBaseEntity* PTarget = PChar;
    if (targetId != 0 && targetId != PChar->id)
    {
        PTarget = nullptr;
        PChar->loc.zone->ForEachChar(
            [&](CCharEntity* POther)
            {
                if (PTarget == nullptr && POther->id == targetId)
                {
                    PTarget = POther;
                }
            });

        if (PTarget == nullptr)
        {
            PTarget = PChar->loc.zone->GetEntity(static_cast<uint16>(targetId & 0xFFF), TYPE_MOB | TYPE_NPC);
        }

        if (PTarget == nullptr || PTarget->id != targetId || distance(PChar->loc.p, PTarget->loc.p) > 30.0f)
        {
            return false;
        }

        if (auto* path = PChar->PAI->PathFind.get())
        {
            path->LookAt(PTarget->loc.p);
        }
    }

    CBasicPacket packet;
    packet.setType(static_cast<uint16>(GP_CLI_COMMAND_MOTION::packetId));
    packet.setSize(sizeof(GP_CLI_COMMAND_MOTION));
    packet.setSequence(0);
    auto* data     = packet.as<GP_CLI_COMMAND_MOTION>();
    data->UniqueNo = PTarget->id;
    data->ActIndex = PTarget->targid;
    data->Number   = emote;
    data->Mode     = static_cast<uint8>(textToo ? EmoteMode::All : EmoteMode::Motion);
    data->Param    = 0;

    g_PMapEngine->networking().packetSystem().dispatch(packet.getType(), PChar->PSession, PChar, packet);
    return true;
}

auto GetRealPlayersNearBot(uint32 charId, float radius) -> std::vector<uint32>
{
    std::vector<std::pair<float, uint32>> found;

    auto* PChar = liveBot(charId);
    if (PChar == nullptr)
    {
        return {};
    }

    PChar->loc.zone->ForEachChar(
        [&](CCharEntity* POther)
        {
            if (POther != PChar && !IsBotEntity(POther) && !POther->isDead())
            {
                const float d = distance(PChar->loc.p, POther->loc.p);
                if (d <= radius)
                {
                    found.emplace_back(d, POther->id);
                }
            }
        });

    std::sort(found.begin(), found.end());

    std::vector<uint32> result;
    for (const auto& [d, id] : found)
    {
        result.push_back(id);
    }

    return result;
}

auto CountRealPlayersNear(uint16 zoneId, const position_t& pos, float radius) -> uint32
{
    auto* PZone = zoneutils::GetZone(static_cast<xi::ZoneId>(zoneId));
    if (PZone == nullptr)
    {
        return 0;
    }

    uint32 count = 0;
    PZone->ForEachChar(
        [&](CCharEntity* POther)
        {
            if (!IsBotEntity(POther) && distance(pos, POther->loc.p) <= radius)
            {
                ++count;
            }
        });

    return count;
}

void SetBotAway(uint32 charId, bool away)
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr || PChar->playerConfig.AwayFlg == away)
    {
        return;
    }

    PChar->playerConfig.AwayFlg = away;
    PChar->updatemask |= UPDATE_HP;
    charutils::SavePlayerSettings(PChar);
}

} // namespace botutils
