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

#include "luautils.h"

#include "common/logging_context.h"

#include <common/application.h>
#include <common/filewatcher.h>
#include <common/ipc.h>
#include <common/logging.h>
#include <common/settings.h>
#include <common/timer.h>
#include <common/types/maybe.h>
#include <common/utils.h>
#include <common/vana_time.h>
#include <common/version.h>

#include <map/lua/lua_action.h>
#include <map/lua/lua_battlefield.h>
#include <map/lua/lua_cache.h>
#include <map/lua/lua_instance.h>
#include <map/lua/lua_item.h>
#include <map/lua/lua_item_puppet.h>
#include <map/lua/lua_loot.h>
#include <map/lua/lua_mobskill.h>
#include <map/lua/lua_petskill.h>
#include <map/lua/lua_spell.h>
#include <map/lua/lua_statuseffect.h>
#include <map/lua/lua_trade_container.h>
#include <map/lua/lua_trait.h>
#include <map/lua/lua_treasure_pool.h>
#include <map/lua/lua_trigger_area.h>
#include <map/lua/lua_weaponskill.h>
#include <map/lua/lua_zone.h>

#include "ai/ai_container.h"

#include "entities/base_entity.h"
#include "entities/char_entity.h"
#include "entities/mob_entity.h"
#include "enmity_container.h"

#include "items/item_puppet.h"

#include "packets/s2c/0x017_chat_std.h"
#include "packets/s2c/0x05a_motionmes.h"

#include "persist_batch.h"
#include "utils/battleutils.h"
#include "utils/botcombat.h"
#include "utils/botcrafting.h"
#include "utils/botauction.h"
#include "utils/botinventory.h"
#include "utils/botjobs.h"
#include "utils/botlog.h"
#include "utils/botmemory.h"
#include "utils/botstory.h"
#include "utils/botnm.h"
#include "utils/botparty.h"
#include "utils/botutils.h"
#include "utils/botwatch.h"

#include "utils/charutils.h"
#include "utils/instanceutils.h"
#include "utils/itemutils.h"
#include "utils/mobutils.h"
#include "utils/moduleutils.h"
#include "utils/serverutils.h"
#include "utils/synergyutils.h"
#include "utils/synthutils.h"
#include "utils/zoneutils.h"

#include "ability.h"
#include "action/action.h"
#include "battlefield.h"
#include "conquest_system.h"
#include "daily_system.h"
#include "data/datasets/zones/mobs/dataset.h"
#include "data/datasets/zones/npcs/dataset.h"
#include "data/enums/mob_mod.h"
#include "data/loader.h"
#include "fishingcontest.h"
#include "instance.h"
#include "ipc_client.h"
#include "items/item_furnishing.h"
#include "items/transactions/npc_trade.h"
#include "map/navmesh/navmesh.h"
#include "map_engine.h"
#include "map_networking.h"
#include "map_session_container.h"
#include "mobskill.h"
#include "monstrosity.h"
#include "packets/s2c/0x039_mapschedulor.h"
#include "petskill.h"
#include "roe.h"
#include "spell.h"
#include "status_effect_container.h"
#include "trade_container.h"
#include "transports/elevator_handler.h"
#include "weapon_skill.h"
#include "zone.h"
#include "zone_entities.h"

#include <common/types/hash_map.h>

#include <array>
#include <filesystem>
#include <limits>
#include <ranges>
#include <string>

#include <fmt/ranges.h>

void ReportErrorToPlayer(CBaseEntity* PEntity, const std::string& message = "") noexcept
{
    try
    {
        if (auto* PChar = dynamic_cast<CCharEntity*>(PEntity))
        {
            if (settings::get<uint8>("map.REPORT_LUA_ERRORS_TO_PLAYER_LEVEL") <= PChar->m_GMlevel)
            {
                if (!message.empty())
                {
                    auto        channel = MESSAGE_NS_SHOUT;
                    std::string breaker = "================";
                    PChar->pushPacket<GP_SERV_COMMAND_CHAT_STD>(PChar, channel, breaker.c_str());
                    PChar->pushPacket<GP_SERV_COMMAND_CHAT_STD>(PChar, channel, "!!! Lua error !!!");
                    for (const auto& part : split(message, "\n"))
                    {
                        auto str = replace(part, "\t", "    ");
                        PChar->pushPacket<GP_SERV_COMMAND_CHAT_STD>(PChar, channel, str.c_str());
                    }
                    PChar->pushPacket<GP_SERV_COMMAND_CHAT_STD>(PChar, channel, breaker.c_str());
                }
            }
        }
    }
    catch (const std::exception& e)
    {
        ShowError(e.what());
    }
}

namespace luautils
{

namespace
{

std::unique_ptr<Filewatcher> filewatcher;
HashMap<uint32, sol::table>  customMenuContext;

LuaCache luaCache;

// The xi.entityData root, or nil when nothing has been stored yet. Every step is type checked:
// a script is free to leave a non-table at either name, and raising out of ~CBaseEntity() would
// take the process with it.
auto entityDataRoot() -> sol::table
{
    const auto xiTable = lua["xi"].get<sol::optional<sol::table>>();
    if (!xiTable)
    {
        return sol::lua_nil;
    }

    const auto root = (*xiTable)["entityData"].get<sol::optional<sol::table>>();
    if (!root)
    {
        return sol::lua_nil;
    }

    return *root;
}

} // namespace

namespace detail
{

// NOTE: Is safe to call on invalid tables, will ultimately return nil
// NOTE: Intentionally NOT cached - would break Mocking/Spy etc.
auto findGlobalLuaFunction(const std::string& funcName) -> sol::function
{
    const auto keys = split(funcName, ".");

    sol::table table = lua["_G"];
    for (size_t i = 0; i < keys.size(); ++i)
    {
        const auto& part = keys[i];

        if (i == keys.size() - 1)
        {
            return table[part];
        }

        table = table[part].get_or<sol::table>(sol::lua_nil);
        if (table == sol::lua_nil)
        {
            return sol::lua_nil;
        }
    }

    return sol::lua_nil;
}

auto getEntityDataTable(CBaseEntity* PEntity, CreateEntityData create) -> sol::table
{
    TracyZoneScoped;

    if (PEntity == nullptr || !lua.lua_state())
    {
        return sol::lua_nil;
    }

    if (create)
    {
        // The no-argument get_or_create only builds a table when the key is missing.
        auto xiTable = lua["xi"].get_or_create<sol::table>();
        auto root    = xiTable["entityData"].get_or_create<sol::table>();

        return root[PEntity->serial()].get_or_create<sol::table>();
    }

    const auto root = entityDataRoot();
    if (!root.valid())
    {
        return sol::lua_nil;
    }

    const auto bucket = root[PEntity->serial()].get<sol::optional<sol::table>>();
    if (!bucket)
    {
        return sol::lua_nil;
    }

    return *bucket;
}

} // namespace detail

//
// @brief Initialization of Lua user classes and global functions.
//
void init(IPP mapIPP, bool isRunningInCI)
{
    TracyZoneScoped;

    ShowInfo("luautils: Lua initializing");

    //
    // Lua docs for math.random():
    // https://www.luadocs.com/docs/functions/math/random
    //

    lua["math"]["random"] =
        sol::overload(
            []()
            {
                // Lua stock:
                // When called without arguments: a pseudo-random float in the range ([0, 1) (half-open)).
                return xirand::GetRandomNumber(1.0);
            },
            [](lua_Number upper) -> lua_Number
            {
                // Lua stock:
                // When called with a single argument: a pseudo-random integer in the range ([1, upper], (closed)).
                return static_cast<lua_Number>(xirand::GetRandomNumber<int64>(1, std::llround(upper) + 1));
            },
            [](lua_Number lower, lua_Number upper) -> lua_Number
            {
                // Lua stock:
                // When called with two integers: a pseudo-random integer in the range ([lower, upper] (closed)).
                // Fractional bounds are rounded to the nearest integer; use math.randomFloat for float ranges.
                return static_cast<lua_Number>(xirand::GetRandomNumber<int64>(std::llround(lower), std::llround(upper) + 1));
            });

    // Custom extension: a pseudo-random integer in the range [lower, upper] (closed).
    // Identical to math.random(lower, upper), but explicit about its semantics at the
    // call site. Fractional bounds are rounded to the nearest integer.
    lua["math"]["randomInt"] =
        [](lua_Number lower, lua_Number upper) -> lua_Number
    {
        return static_cast<lua_Number>(xirand::GetRandomNumber<int64>(std::llround(lower), std::llround(upper) + 1));
    };

    // Custom extension: a pseudo-random double in the range [lower, upper) (half-open),
    // regardless of whether the bounds are integral-valued. LuaJIT cannot tell 7.0
    // from 7, so this is the only way to request a float range with whole-number bounds.
    lua["math"]["randomFloat"] =
        [](lua_Number lower, lua_Number upper)
    {
        return xirand::GetRandomNumber<lua_Number>(lower, upper);
    };

    lua["math"]["randomNormal"] =
        [](lua_Number mean, lua_Number stddev, sol::optional<lua_Number> lower, sol::optional<lua_Number> upper)
    {
        constexpr double inf = std::numeric_limits<double>::infinity();
        return xirand::GetNormalNumber(mean, stddev, lower.value_or(-inf), upper.value_or(inf));
    };

    lua.set_function("GarbageCollectStep", &luautils::garbageCollectStep);
    lua.set_function("GarbageCollectFull", &luautils::garbageCollectFull);
    lua.set_function("GetZone", &luautils::GetZone);
    lua.set_function("GetItemByID", &luautils::GetItemByID);
    lua.set_function("GetItemFlagsByID", &luautils::GetItemFlagsByID);
    lua.set_function("GetItemLevelRequirementsByID", &luautils::GetItemLevelRequirementsByID);
    lua.set_function("GetItemJobsByID", &luautils::GetItemJobsByID);
    lua.set_function("GetNPCByID", &luautils::GetNPCByID);
    lua.set_function("GetMobByID", &luautils::GetMobByID);
    lua.set_function("GetEntityByID", &luautils::GetEntityByID);
    lua.set_function("WeekUpdateConquest", &luautils::WeekUpdateConquest);
    lua.set_function("GetRegionOwner", &luautils::GetRegionOwner);
    lua.set_function("GetRegionInfluence", &luautils::GetRegionInfluence);
    lua.set_function("GetNationRank", &luautils::GetNationRank);
    lua.set_function("GetConquestBalance", &luautils::GetConquestBalance);
    lua.set_function("IsConquestAlliance", &luautils::IsConquestAlliance);
    lua.set_function("SpawnMob", &luautils::SpawnMob);
    lua.set_function("DespawnMob", &luautils::DespawnMob);
    lua.set_function("GetPlayerByName", &luautils::GetPlayerByName);
    lua.set_function("GetPlayerByID", &luautils::GetPlayerByID);
    lua.set_function("CreateBotCharacter", &luautils::CreateBotCharacter);
    lua.set_function("GetBotAppearance", &luautils::GetBotAppearance);
    lua.set_function("EditBotCharacter", &luautils::EditBotCharacter);
    lua.set_function("SpawnBotCharacter", &luautils::SpawnBotCharacter);
    lua.set_function("SetBotTravelLine", &luautils::SetBotTravelLine);
    lua.set_function("IsBotStranded", &luautils::IsBotStranded);
    lua.set_function("IsBotWatched", &luautils::IsBotWatched);
    lua.set_function("SetBotWatchNote", &luautils::SetBotWatchNote);
    lua.set_function("SetBotWatchCamp", &luautils::SetBotWatchCamp);
    lua.set_function("DespawnBotCharacter", &luautils::DespawnBotCharacter);
    lua.set_function("DeleteBotCharacter", &luautils::DeleteBotCharacter);
    lua.set_function("IsBotCharacter", &luautils::IsBotCharacter);
    lua.set_function("GetBotList", &luautils::GetBotList);
    lua.set_function("GetBotAnchor", &luautils::GetBotAnchor);
    lua.set_function("GetBotZoneLines", &luautils::GetBotZoneLines);
    lua.set_function("ZoneBotThroughLine", &luautils::ZoneBotThroughLine);
    lua.set_function("SetBotAnchor", &luautils::SetBotAnchor);
    lua.set_function("QueueBotLogin", &luautils::QueueBotLogin);
    lua.set_function("GetBotFriendIds", &luautils::GetBotFriendIds);
    lua.set_function("GetBotRouteNextLine", &luautils::GetBotRouteNextLine);
    lua.set_function("GetBotRouteNextLineFrom", &luautils::GetBotRouteNextLineFrom);
    lua.set_function("GetBotRouteWalkFrom", &luautils::GetBotRouteWalkFrom);
    lua.set_function("GetBotRouteToSpot", &luautils::GetBotRouteToSpot);
    lua.set_function("GetBotNavRoute", &luautils::GetBotNavRoute);
    lua.set_function("GetBotLevelingZones", &luautils::GetBotLevelingZones);
    lua.set_function("GetBotHuntSpot", &luautils::GetBotHuntSpot);
    lua.set_function("GetBotHomeZone", &luautils::GetBotHomeZone);
    lua.set_function("GetBotHomePoint", &luautils::GetBotHomePoint);
    lua.set_function("GetBotSocialSpots", &luautils::GetBotSocialSpots);
    lua.set_function("ManageBotInventory", &luautils::ManageBotInventory);
    lua.set_function("GetBotItems", &luautils::GetBotItems);
    lua.set_function("FindBotTarget", &luautils::FindBotTarget);
    lua.set_function("FindBotAttacker", &luautils::FindBotAttacker);
    lua.set_function("FindBotPartyThreat", &luautils::FindBotPartyThreat);
    lua.set_function("GetBotPartyAdds", &luautils::GetBotPartyAdds);
    lua.set_function("EngageBotTarget", &luautils::EngageBotTarget);
    lua.set_function("SetBotHealing", &luautils::SetBotHealing);
    lua.set_function("LotBotTreasure", &luautils::LotBotTreasure);
    lua.set_function("SetBotLootClaim", &luautils::SetBotLootClaim);
    lua.set_function("SetMobLootCouncil", &luautils::SetMobLootCouncil);
    lua.set_function("SetLootItemProxy", &luautils::SetLootItemProxy);
    lua.set_function("GetCamClearance", &luautils::GetCamClearance);
    lua.set_function("AcceptBotRaise", &luautils::AcceptBotRaise);
    lua.set_function("HomepointBot", &luautils::HomepointBot);
    lua.set_function("GetBotFreeSlots", &luautils::GetBotFreeSlots);
    lua.set_function("StackBotItems", &luautils::StackBotItems);
    lua.set_function("TossBotJunk", &luautils::TossBotJunk);
    lua.set_function("StowBotKeepers", &luautils::StowBotKeepers);
    lua.set_function("ClearOutBotStorage", &luautils::ClearOutBotStorage);
    lua.set_function("GetBotAuctionCandidates", &luautils::GetBotAuctionCandidates);
    lua.set_function("FindBotAuctionScrolls", &luautils::FindBotAuctionScrolls);
    lua.set_function("GetBotMissingScrolls", &luautils::GetBotMissingScrolls);
    lua.set_function("GetBotAuctionMarket", &luautils::GetBotAuctionMarket);
    lua.set_function("GetBotAuctionListings", &luautils::GetBotAuctionListings);
    lua.set_function("ListBotAuctionItem", &luautils::ListBotAuctionItem);
    lua.set_function("CancelBotAuction", &luautils::CancelBotAuction);
    lua.set_function("FindBotAuctionUpgrades", &luautils::FindBotAuctionUpgrades);
    lua.set_function("BuyBotAuctionItem", &luautils::BuyBotAuctionItem);
    lua.set_function("CollectBotDeliveries", &luautils::CollectBotDeliveries);
    lua.set_function("ListBazaarItem", &luautils::ListBazaarItem);
    lua.set_function("GetBazaarListings", &luautils::GetBazaarListings);
    lua.set_function("BuyBazaarItem", &luautils::BuyBazaarItem);
    lua.set_function("CloseBazaarListing", &luautils::CloseBazaarListing);
    lua.set_function("EvaluateBotBazaarItem", &luautils::EvaluateBotBazaarItem);
    lua.set_function("GetBotAugmentedItems", &luautils::GetBotAugmentedItems);
    lua.set_function("GetBazaarDemand", &luautils::GetBazaarDemand);
    lua.set_function("GetBotAuctionPurse", &luautils::GetBotAuctionPurse);
    lua.set_function("AddBotAuctionPurse", &luautils::AddBotAuctionPurse);
    lua.set_function("GetBotAuctionFails", &luautils::GetBotAuctionFails);
    lua.set_function("NoteBotAuctionFail", &luautils::NoteBotAuctionFail);
    lua.set_function("ClearBotAuctionFail", &luautils::ClearBotAuctionFail);
    lua.set_function("ReleaseBotKeptItem", &luautils::ReleaseBotKeptItem);
    lua.set_function("SetBotProtectedItems", &luautils::SetBotProtectedItems);
    lua.set_function("ForgetBotSponsorPrefs", &luautils::ForgetBotSponsorPrefs);
    lua.set_function("GetBotAuctionStartPrice", &luautils::GetBotAuctionStartPrice);
    lua.set_function("SetBotAuctionPrice", &luautils::SetBotAuctionPrice);
    lua.set_function("ClearBotAuctionPrice", &luautils::ClearBotAuctionPrice);
    lua.set_function("GetBotSellableValue", &luautils::GetBotSellableValue);
    lua.set_function("GetBotSurplusGear", &luautils::GetBotSurplusGear);
    lua.set_function("SellBotItems", &luautils::SellBotItems);
    lua.set_function("GetBotVendors", &luautils::GetBotVendors);
    lua.set_function("UseBotWeaponSkill", &luautils::UseBotWeaponSkill);
    lua.set_function("GetBotWeaponSkills", &luautils::GetBotWeaponSkills);
    lua.set_function("GetBotTargetSkillchain", &luautils::GetBotTargetSkillchain);
    lua.set_function("PredictBotSkillchain", &luautils::PredictBotSkillchain);
    lua.set_function("SkillchainBetween", &luautils::SkillchainBetween);
    lua.set_function("GetBotAbilities", &luautils::GetBotAbilities);
    lua.set_function("UseBotAbility", &luautils::UseBotAbility);
    lua.set_function("GetBotSpells", &luautils::GetBotSpells);
    lua.set_function("CastBotSpell", &luautils::CastBotSpell);
    lua.set_function("SetBotSongTargets", &luautils::SetBotSongTargets);
    lua.set_function("SetBotAbilityTargets", &luautils::SetBotAbilityTargets);
    lua.set_function("SetBotCombatRange", &luautils::SetBotCombatRange);
    lua.set_function("SetBotFlank", &luautils::SetBotFlank);
    lua.set_function("BotStanceAngles", []() { return true; }); // (SetBotFlank takes an angle: worldbots_strategy.lua checks)
    lua.set_function("GetMobHate", &luautils::GetMobHate);
    lua.set_function("SetBotTrickAttack", &luautils::SetBotTrickAttack);
    lua.set_function("IsBotCasting", &luautils::IsBotCasting);
    lua.set_function("ScanBotThreats", &luautils::ScanBotThreats);
    lua.set_function("ScanBotDangers", &luautils::ScanBotDangers);
    lua.set_function("UseBotItem", &luautils::UseBotItem);
    lua.set_function("BotHasItem", &luautils::BotHasItem);
    lua.set_function("StopBot", &luautils::StopBot);
    lua.set_function("BotEmote", &luautils::BotEmote);
    lua.set_function("GetRealPlayersNearBot", &luautils::GetRealPlayersNearBot);
    lua.set_function("CountRealPlayersNear", &luautils::CountRealPlayersNear);
    lua.set_function("SetBotAway", &luautils::SetBotAway);
    lua.set_function("LogOffBot", &luautils::LogOffBot);
    lua.set_function("ReserveBotLogOff", &luautils::ReserveBotLogOff);
    lua.set_function("SetBotSleep", &luautils::SetBotSleep);
    lua.set_function("WakeBot", &luautils::WakeBot);
    lua.set_function("GetBotSleep", &luautils::GetBotSleep);
    lua.set_function("GetBotPopulation", &luautils::GetBotPopulation);
    lua.set_function("PlanBotGear", &luautils::PlanBotGear);
    lua.set_function("EquipBotGearSet", &luautils::EquipBotGearSet);
    lua.set_function("GetBotGearSetItems", &luautils::GetBotGearSetItems);
    lua.set_function("GetBotJobInfo", &luautils::GetBotJobInfo);
    lua.set_function("UnlockBotJob", &luautils::UnlockBotJob);
    lua.set_function("GetBotMerits", &luautils::GetBotMerits);
    lua.set_function("RaiseBotMerit", &luautils::RaiseBotMerit);
    lua.set_function("GetBotBlueSpells", &luautils::GetBotBlueSpells);
    lua.set_function("SetBotBlueSpells", &luautils::SetBotBlueSpells);
    lua.set_function("ChangeBotJobs", &luautils::ChangeBotJobs);
    lua.set_function("GetBotCareerJob", &luautils::GetBotCareerJob);
    lua.set_function("SetBotCareerJob", &luautils::SetBotCareerJob);
    lua.set_function("FormBotParty", &luautils::FormBotParty);
    lua.set_function("LeaveBotParty", &luautils::LeaveBotParty);
    lua.set_function("FormBotAlliance", &luautils::FormBotAlliance);
    lua.set_function("LeaveBotAlliance", &luautils::LeaveBotAlliance);
    lua.set_function("GetBotAlliance", &luautils::GetBotAlliance);
    lua.set_function("GetBotDoorKeyNeeded", &luautils::GetBotDoorKeyNeeded);
    lua.set_function("GetBotParty", &luautils::GetBotParty);
    lua.set_function("GetBotShops", &luautils::GetBotShops);
    lua.set_function("GetBotMemory", &luautils::GetBotMemory);
    lua.set_function("RecordBotDeath", &luautils::RecordBotDeath);
    lua.set_function("RememberBotStory", &luautils::RememberBotStory);
    lua.set_function("GetBotStoryMemories", &luautils::GetBotStoryMemories);
    lua.set_function("GetBotStoryRememberedBy", &luautils::GetBotStoryRememberedBy);
    lua.set_function("DecayBotStoryMemories", &luautils::DecayBotStoryMemories);
    lua.set_function("SetBotDesire", &luautils::SetBotDesire);
    lua.set_function("GetBotDesires", &luautils::GetBotDesires);
    lua.set_function("StartBotThread", &luautils::StartBotThread);
    lua.set_function("UpdateBotThread", &luautils::UpdateBotThread);
    lua.set_function("GetBotThreads", &luautils::GetBotThreads);
    lua.set_function("RecordBotSuccess", &luautils::RecordBotSuccess);
    lua.set_function("GetBotNMTargets", &luautils::GetBotNMTargets);
    lua.set_function("GetBotNMTarget", &luautils::GetBotNMTarget);
    lua.set_function("GetBotNearbyNMs", &luautils::GetBotNearbyNMs);
    lua.set_function("IsRealPlayerNearMob", &luautils::IsRealPlayerNearMob);
    lua.set_function("GetBotMobStatus", &luautils::GetBotMobStatus);
    lua.set_function("GetBotForcedPops", &luautils::GetBotForcedPops);
    lua.set_function("TradeBotItemToNpc", &luautils::TradeBotItemToNpc);
    lua.set_function("BrowseBotShop", &luautils::BrowseBotShop);
    lua.set_function("BuyBotShopItem", &luautils::BuyBotShopItem);
    lua.set_function("EvaluateBotGearItem", &luautils::EvaluateBotGearItem);
    lua.set_function("IsBotHandToHandFavoured", &luautils::IsBotHandToHandFavoured);
    lua.set_function("GetBotCraftSkills", &luautils::GetBotCraftSkills);
    lua.set_function("FindBotRecipes", &luautils::FindBotRecipes);
    lua.set_function("StartBotSynth", &luautils::StartBotSynth);
    lua.set_function("IsBotSynthing", &luautils::IsBotSynthing);
    lua.set_function("GetBotCraftCounts", &luautils::GetBotCraftCounts);
    lua.set_function("GetItemStackSize", &luautils::GetItemStackSize);
    lua.set_function("GetBotStoredCounts", &luautils::GetBotStoredCounts);
    lua.set_function("RetrieveBotItems", &luautils::RetrieveBotItems);
    lua.set_function("GetBotRanged", &luautils::GetBotRanged);
    lua.set_function("SetBotDualWieldFocus", &luautils::SetBotDualWieldFocus);
    lua.set_function("SetBotShieldFirst", &luautils::SetBotShieldFirst);
    lua.set_function("IsBotAmmoFor", &luautils::IsBotAmmoFor);
    lua.set_function("GetBotInventoryCounts", &luautils::GetBotInventoryCounts);
    lua.set_function("UseBotRangedAttack", &luautils::UseBotRangedAttack);
    lua.set_function("BotNeedsJobWeapon", &luautils::BotNeedsJobWeapon);
    lua.set_function("GetBotWeaponScore", &luautils::GetBotWeaponScore);
    lua.set_function("RetrieveBotJobWeapon", &luautils::RetrieveBotJobWeapon);
    lua.set_function("GetBotGearReadiness", &luautils::GetBotGearReadiness);
    lua.set_function("IsUsefulBotScroll", &luautils::IsUsefulBotScroll);
    lua.set_function("GetBotPendingInvite", &luautils::GetBotPendingInvite);
    lua.set_function("AnswerBotInvite", &luautils::AnswerBotInvite);
    lua.set_function("SetBotLevelSync", &luautils::SetBotLevelSync);
    lua.set_function("CreateBotLinkshell", &luautils::CreateBotLinkshell);
    lua.set_function("EnsureBotLinkpearl", &luautils::EnsureBotLinkpearl);
    lua.set_function("CreateBotLinkshellIn", &luautils::CreateBotLinkshellIn);
    lua.set_function("EnsureBotLinkpearlIn", &luautils::EnsureBotLinkpearlIn);
    lua.set_function("RemoveBotLinkshellItems", &luautils::RemoveBotLinkshellItems);
    lua.set_function("BreakBotLinkshell", &luautils::BreakBotLinkshell);
    lua.set_function("GetBotTrueLevel", &luautils::GetBotTrueLevel);
    lua.set_function("SetBotSeekingParty", &luautils::SetBotSeekingParty);
    lua.set_function("LogBotEvent", &luautils::LogBotEvent);
    lua.set_function("TakeBotHuntProgress", &luautils::TakeBotHuntProgress);
    lua.set_function("GetBotHuntTotal", &luautils::GetBotHuntTotal);
    lua.set_function("GetBotZoneName", &luautils::GetBotZoneName);
    lua.set_function("GetBotLog", &luautils::GetBotLog);
    lua.set_function("WalkBotTo", &luautils::WalkBotTo);
    lua.set_function("SaveBotPosition", &luautils::SaveBotPosition);
    lua.set_function("SetBotActivity", &luautils::SetBotActivity);
    lua.set_function("GetBotAwakeZones", &luautils::GetBotAwakeZones);
    lua.set_function("TeleportBotCharacter", &luautils::TeleportBotCharacter);
    lua.set_function("PlayerHasValidSession", &luautils::PlayerHasValidSession);
    lua.set_function("GetPlayerIDByName", &charutils::getCharIdFromName);
    lua.set_function("SendToJailOffline", &luautils::SendToJailOffline);
    lua.set_function("DrawIn", &luautils::DrawIn);
    lua.set_function("GetSystemTime", &luautils::GetSystemTime);
    lua.set_function("LoadLinkshellConciergeSlots", &luautils::LoadLinkshellConciergeSlots);
    lua.set_function("SetLinkshellConciergeSlot", &luautils::SetLinkshellConciergeSlot);
    lua.set_function("DeleteLinkshellConciergeSlot", &luautils::DeleteLinkshellConciergeSlot);
    lua.set_function("DecrementLinkshellConciergeMembersGoal", &luautils::DecrementLinkshellConciergeMembersGoal);
    lua.set_function("JstMidnight", &luautils::JstMidnight);
    lua.set_function("JstDayOfTheYear", &luautils::JstDayOfTheYear);
    lua.set_function("JstDayOfTheMonth", &luautils::JstDayOfTheMonth);
    lua.set_function("JstDayOfTheWeek", &luautils::JstDayOfTheWeek);
    lua.set_function("JstYear", &luautils::JstYear);
    lua.set_function("JstMonth", &luautils::JstMonth);
    lua.set_function("JstHour", &luautils::JstHour);
    lua.set_function("NextConquestTally", &luautils::NextJstWeek);
    lua.set_function("NextGameTime", &luautils::NextGameTime);
    lua.set_function("NextJstDay", &luautils::JstMidnight);
    lua.set_function("NextJstWeek", &luautils::NextJstWeek);
    lua.set_function("VanadielTime", &luautils::VanadielTime);
    lua.set_function("VanadielTOTD", &luautils::VanadielTOTD);
    lua.set_function("VanadielHour", &luautils::VanadielHour);
    lua.set_function("VanadielMinute", &luautils::VanadielMinute);
    lua.set_function("VanadielDayOfTheWeek", &luautils::VanadielDayOfTheWeek);
    lua.set_function("VanadielDayOfTheMonth", &luautils::VanadielDayOfTheMonth);
    lua.set_function("VanadielDayOfTheYear", &luautils::VanadielDayOfTheYear);
    lua.set_function("VanadielYear", &luautils::VanadielYear);
    lua.set_function("VanadielMonth", &luautils::VanadielMonth);
    lua.set_function("VanadielUniqueDay", &luautils::VanadielUniqueDay);
    lua.set_function("VanadielDayElement", &luautils::VanadielDayElement);
    lua.set_function("VanadielMoonPhase", &luautils::VanadielMoonPhase);
    lua.set_function("VanadielMoonDirection", &luautils::VanadielMoonDirection);
    lua.set_function("VanadielRSERace", &luautils::VanadielRSERace);
    lua.set_function("VanadielRSELocation", &luautils::VanadielRSELocation);
    lua.set_function("SetTimeOffset", &luautils::SetTimeOffset);
    lua.set_function("RunElevator", &luautils::StartElevator);
    lua.set_function("GetElevatorState", &luautils::GetElevatorState);
    lua.set_function("GetServerVariable", &luautils::GetServerVariable);
    lua.set_function("SetServerVariable", &luautils::SetServerVariable);
    lua.set_function("GetVolatileServerVariable", &luautils::GetVolatileServerVariable);
    lua.set_function("SetVolatileServerVariable", &luautils::SetVolatileServerVariable);
    lua.set_function("GetCharVar", &luautils::GetCharVar);
    lua.set_function("SetCharVar", &luautils::SetCharVar);
    lua.set_function("ClearCharVarFromAll", &luautils::ClearCharVarFromAll);
    lua.set_function("SendEntityVisualPacket", &luautils::SendEntityVisualPacket);
    lua.set_function("GetMobRespawnTime", &luautils::GetMobRespawnTime);
    lua.set_function("DisallowRespawn", &luautils::DisallowRespawn);
    lua.set_function("GetRecentFishers", &luautils::GetRecentFishers);
    lua.set_function("NearLocation", &luautils::NearLocation);
    lua.set_function("GetFurthestValidPosition", &luautils::GetFurthestValidPosition);
    lua.set_function("Terminate", &luautils::Terminate);
    lua.set_function("GetReadOnlyItem", &luautils::GetReadOnlyItem);
    lua.set_function("GetAbility", &luautils::GetAbility);
    lua.set_function("GetSpell", &luautils::GetSpell);
    lua.set_function("SelectDailyItem", &luautils::SelectDailyItem);
    lua.set_function("GetContainerFilenamesList", &luautils::GetContainerFilenamesList);
    lua.set_function("GetCachedInstanceScript", &luautils::GetCachedInstanceScript);
    lua.set_function("GetItemIDByName", &luautils::GetItemIDByName);
    lua.set_function("SendItemToDeliveryBox", &luautils::SendItemToDeliveryBox);
    lua.set_function("SendLuaFuncStringToZone", &luautils::SendLuaFuncStringToZone);
    lua.set_function("RoeParseRecords", &roeutils::ParseRecords);
    lua.set_function("RoeParseTimed", &roeutils::ParseTimedSchedule);
    lua.set_function("GetSynergyRecipeByID", &luautils::GetSynergyRecipeByID);
    lua.set_function("GetSynergyRecipeByTrade", &luautils::GetSynergyRecipeByTrade);
    lua.set_function("ReloadSynthRecipes", &synthutils::LoadSynthRecipes);
    lua.set_function("LoadExpDifficultyCurves", &luautils::LoadExpDifficultyCurves);
    lua.set_function("ReloadExperienceData", &charutils::LoadExpTable);

    // Fishing Contest Functions
    lua.set_function("GetFishingContest", &luautils::GetFishingContest);
    lua.set_function("InitNewFishingContest", &luautils::InitNewFishingContest);
    lua.set_function("SetContestParameters", &luautils::SetContestParameters);
    lua.set_function("ProgressFishingContest", &luautils::ProgressFishingContest);
    lua.set_function("InitializeFishingContestSystem", &luautils::InitializeFishingContestSystem);

    // This binding specifically exists to forcefully crash the server.
    lua.set_function(
        "ForceCrash",
        []()
        {
            crash();
        });

    lua.set_function(
        "BuildString",
        []()
        {
            return fmt::format(
                "{}-{}\n{}\n{}",
                version::GetGitBranch(),
                version::GetGitSha(),
                version::GetGitCommitSubject(),
                version::GetGitDate());
        });

    // Register Sol Bindings
    CLuaAbility::Register();
    CLuaAction::Register();
    CLuaAttack::Register();
    CLuaBaseEntity::Register();
    CLuaBattlefield::Register();
    CLuaInstance::Register();
    CLuaLootContainer::Register();
    CLuaMobSkill::Register();
    CLuaPetSkill::Register();
    CLuaWeaponSkill::Register();
    CLuaTriggerArea::Register();
    CLuaSpell::Register();
    CLuaStatusEffect::Register();
    CLuaTradeContainer::Register();
    CLuaTrait::Register();
    CLuaTreasurePool::Register();
    CLuaZone::Register();
    CLuaItem::Register();
    CLuaItemPuppet::Register();

    // Load global scripts in the defined order. Directories are walked recursively.
    // Already loaded files are skipped therefore it is safe to load childrens first (i.e. combat/basic/ before combat/)
    const std::vector<std::string> globalScriptDirs{
        "./scripts/enum",
        "./scripts/utils",
        "./scripts/data",
        "./scripts/combat/basic",
        "./scripts/combat",
    };

    std::set<std::filesystem::path> loadedScripts;
    for (const auto& dir : globalScriptDirs)
    {
        for (const auto& entry : sorted_directory_iterator<std::filesystem::recursive_directory_iterator>(dir))
        {
            if (entry.extension() != ".lua" || !loadedScripts.insert(entry).second)
            {
                continue;
            }

            const auto relative_path_string = entry.relative_path().generic_string();

            ShowTrace("Loading global script %s", relative_path_string);
            if (const auto result = lua.safe_script_file(relative_path_string); !result.valid())
            {
                const sol::error err = result;
                ShowError(err.what());
            }
        }
    }

    PopulateIDLookupsByFilename();

    // Collect globals parts so we can apply overrides after modules are registered
    std::vector<std::vector<std::string>> globalsParts;
    globalsParts.reserve(64);

    // Then the rest...
    for (const auto& entry : sorted_directory_iterator<std::filesystem::recursive_directory_iterator>("./scripts/globals"))
    {
        if (entry.extension() == ".lua")
        {
            const auto relative_path_string = entry.relative_path().generic_string();

            ShowTrace("Loading global script %s", relative_path_string);

            const auto result = lua.safe_script_file(relative_path_string);
            if (!result.valid())
            {
                const sol::error err = result;
                ShowError(err.what());
            }

            std::vector<std::string> parts;
            for (auto part : entry)
            {
                part.replace_extension("");
                parts.emplace_back(part.string());
            }

            // Strip leading path components up to and including "scripts"
            // so parts match the format TryApplyLuaModules expects (same as LoadLuaObjectFromFile)
            if (const auto it = std::ranges::find(parts, std::string("scripts")); it != parts.end())
            {
                parts.erase(parts.begin(), it + 1);
            }
            globalsParts.emplace_back(std::move(parts));
        }
    }

    // Load Commands
    for (const auto& entry : sorted_directory_iterator<std::filesystem::directory_iterator>("./scripts/commands"))
    {
        if (entry.extension() == ".lua")
        {
            LoadLuaObjectFromFile(entry.relative_path().generic_string());
        }
    }

    // Load all lua files (for sanity testing, no need for during regular use)
    if (isRunningInCI)
    {
        ShowInfo("*** CI ONLY: Smoke testing by running all Lua files. ***");
        for (const auto& entry : sorted_directory_iterator<std::filesystem::recursive_directory_iterator>("./scripts"))
        {
            // Break apart path so that we can verify and ignore specific subdirectories
            std::vector<std::string> parts;
            for (auto part : entry)
            {
                part.replace_extension("");
                parts.emplace_back(part.string());
            }

            // Spec meta files should not be cached, and are only used
            // for Lua Language Server parsing
            // Test files are handled by xi_test exclusively
            if (!parts.empty() && (parts[2] == "specs" || parts[2] == "tests"))
            {
                continue;
            }

            // If we try to reload IDs.lua files, we'll wipe out the results
            // of GetFirstID() calls, so lets skip over those.
            if (entry.extension() == ".lua" && entry.filename() != "IDs.lua")
            {
                const auto result = lua.safe_script_file(entry.relative_path().generic_string());
                if (!result.valid())
                {
                    const sol::error err = result;
                    ShowError(err.what());
                }
            }
        }
    }

    moduleutils::LoadLuaModules(mapIPP);

    for (const auto& parts : globalsParts)
    {
        moduleutils::TryApplyLuaModules(parts);
    }

    moduleutils::TryApplyRemainingLuaModules();

    filewatcher = std::make_unique<Filewatcher>(std::vector<std::string>{ "scripts", "modules", "settings" });

    TracyReportLuaMemory(lua.lua_state());
}

void cleanup()
{
    luaCache.clear();

    moduleutils::CleanupLuaModules();
}

void garbageCollectStep()
{
    TracyZoneScoped;
    TracyReportLuaMemory(lua.lua_state());

    lua.step_gc(10); // LUA_GCSTEP 10 (performs an incremental step of garbage collection. Step size 10kb.)

    // NOTE: This is just requesting that an incremental step starts. There won't be a before/after change from
    //       this request!
    ShowInfo("Garbage Collected (Step)");
    ShowInfo("Current State Top: %d, Total Memory Used: %dkb", lua_gettop(lua.lua_state()), lua.memory_used() / 1024);

    TracyReportLuaMemory(lua.lua_state());
}

void garbageCollectFull()
{
    TracyZoneScoped;
    TracyReportLuaMemory(lua.lua_state());

    auto before_mem_kb = lua.memory_used() / 1024;

    lua.collect_garbage(); // LUA_GCCOLLECT (performs a full garbage-collection cycle.)

    auto after_mem_kb = lua.memory_used() / 1024;

    ShowInfo("Garbage Collected (Full)");
    ShowInfo("Current State Top: %d, Total Memory Used: %dkb -> %dkb", lua_gettop(lua.lua_state()), before_mem_kb, after_mem_kb);

    TracyReportLuaMemory(lua.lua_state());
}

void TryReloadFilewatchList()
{
    const auto changedFiles = filewatcher->popChangedLuaFilesList();

    if (changedFiles.empty())
    {
        return;
    }

    // The cache holds Lua functions resolved before the reload; drop them all so the edited
    // scripts' new functions take effect.
    luaCache.clear();

    for (const auto& [filename, action] : changedFiles)
    {
        const auto pathStr = filename.generic_string();
        if (action == Filewatcher::Action::Add || action == Filewatcher::Action::Modified)
        {
            ShowInfo("[FileWatcher] %s", pathStr.c_str());
            LoadLuaObjectFromFile(pathStr, true);
        }

        // TODO: Handle moved and deleted files
    }
}

std::vector<std::string> GetContainerFilenamesList()
{
    TracyZoneScoped;

    std::vector<std::string> outVec;

    // Scrape for files of the form:
    // "scripts/quests/(area|expansion)/(filename).lua"
    // "scripts/missions/(area|expansion)/(filename).lua"
    // "scripts/battlefields/(zone)/(filename).lua"
    auto scrapeSubdir = [&](const std::string& subFolder) -> void
    {
        for (const auto& entry : sorted_directory_iterator<std::filesystem::recursive_directory_iterator>(subFolder))
        {
            auto path = entry.relative_path();

            // TODO(compiler updates):
            // entry.depth() is not yet available in all of our compilers
            auto depth = std::distance(path.begin(), path.end());

            bool isHelpersFile = path.filename() == "helpers.lua";

            if (!std::filesystem::is_directory(path) &&
                path.extension() == ".lua" &&
                depth == 4 &&
                !isHelpersFile)
            {
                outVec.emplace_back(path.replace_extension("").make_preferred().string());
            }
        }
    };

    scrapeSubdir("scripts/battlefields");
    scrapeSubdir("scripts/missions");
    scrapeSubdir("scripts/quests");

    return outVec;
}

sol::function getEntityCachedFunction(CBaseEntity* PEntity, const std::string& funcName)
{
    TracyZoneScoped;
    TracyZoneString(PEntity->getName());

    auto& key = luaCache.keyBuffer();
    key.clear();
    switch (PEntity->objtype)
    {
        case TYPE_NPC:
            key += "n:";
            key += PEntity->loc.zone->getName();
            key += ':';
            key += PEntity->getName();
            break;
        case TYPE_MOB:
            key += "m:";
            key += PEntity->loc.zone->getName();
            key += ':';
            key += PEntity->getName();
            break;
        case TYPE_PET:
            key += "p:";
            key += static_cast<CPetEntity*>(PEntity)->GetScriptName();
            break;
        case TYPE_TRUST:
            key += "t:";
            key += PEntity->getName();
            break;
        default:
            return sol::lua_nil;
    }
    key += ':';
    key += funcName;

    return luaCache.getOrResolveFunction(
        key,
        [&]() -> sol::function
        {
            switch (PEntity->objtype)
            {
                case TYPE_NPC:
                    if (auto f = lua["xi"]["zones"][PEntity->loc.zone->getName()]["npcs"][PEntity->getName()][funcName]; f.valid())
                    {
                        return f.get<sol::function>();
                    }
                    break;
                case TYPE_MOB:
                    if (auto f = lua["xi"]["zones"][PEntity->loc.zone->getName()]["mobs"][PEntity->getName()][funcName]; f.valid())
                    {
                        return f.get<sol::function>();
                    }
                    break;
                case TYPE_PET:
                    if (auto f = lua["xi"]["pets"][static_cast<CPetEntity*>(PEntity)->GetScriptName()][funcName]; f.valid())
                    {
                        return f.get<sol::function>();
                    }
                    break;
                case TYPE_TRUST:
                    if (auto f = lua["xi"]["actions"]["spells"]["trust"][PEntity->getName()][funcName]; f.valid())
                    {
                        return f.get<sol::function>();
                    }
                    break;
                default:
                    break;
            }
            return sol::lua_nil;
        });
}

void resetEntityData(CBaseEntity* PEntity)
{
    TracyZoneScoped;

    // Runs from ~CBaseEntity(). Zone teardown frees entities before the state is closed, so the
    // state check is belt and braces rather than the thing that makes this safe.
    if (PEntity == nullptr || !lua.lua_state())
    {
        return;
    }

    // Not const: sol only exposes the assigning proxy on a mutable table.
    auto root = entityDataRoot();
    if (!root.valid())
    {
        return;
    }

    root[PEntity->serial()] = sol::lua_nil;
}

sol::function getSpellCachedFunction(CSpell* PSpell, std::string funcName)
{
    TracyZoneScoped;
    TracyZoneString(funcName);
    TracyZoneString(PSpell->getName());

    auto name = PSpell->getName();

    std::string switchKey = "";
    switch (PSpell->getSpellGroup())
    {
        case SPELLGROUP_WHITE:
        {
            switchKey = "white";
        }
        break;
        case SPELLGROUP_BLACK:
        {
            switchKey = "black";
        }
        break;
        case SPELLGROUP_SONG:
        {
            switchKey = "songs";
        }
        break;
        case SPELLGROUP_NINJUTSU:
        {
            switchKey = "ninjutsu";
        }
        break;
        case SPELLGROUP_SUMMONING:
        {
            switchKey = "summoning";
        }
        break;
        case SPELLGROUP_BLUE:
        {
            switchKey = "blue";
        }
        break;
        case SPELLGROUP_GEOMANCY:
        {
            switchKey = "geomancy";
        }
        break;
        case SPELLGROUP_TRUST:
        {
            switchKey = "trust";
        }
        break;
        default:
        {
            ShowError("luautils::getSpellCachedFunction: Spell %s not inside a folder or doesnt have a SpellGroup", name);
        }
        break;
    }

    auto& key = luaCache.keyBuffer();
    key.clear();
    key += "s:";
    key += switchKey;
    key += ':';
    key += name;
    key += ':';
    key += funcName;

    return luaCache.getOrResolveFunction(
        key,
        [&]() -> sol::function
        {
            if (auto f = lua["xi"]["actions"]["spells"][switchKey][name][funcName]; f.valid())
            {
                return f.get<sol::function>();
            }
            return sol::lua_nil;
        });
}

auto getEffectCachedFunction(const std::string& effectName, const std::string& funcName) -> sol::function
{
    auto& key = luaCache.keyBuffer();
    key.clear();
    key += "e:";
    key += effectName;
    key += ':';
    key += funcName;

    return luaCache.getOrResolveFunction(
        key,
        [&]() -> sol::function
        {
            sol::table effectTable = GetLuaObjectFromFilename(fmt::format("./scripts/{}.lua", effectName));
            if (effectTable.valid())
            {
                if (auto f = effectTable[funcName]; f.valid())
                {
                    return f.get<sol::function>();
                }
            }
            return sol::lua_nil;
        });
}

// Assumes filename in the form "./scripts/folder0/folder1/folder2/mob_name.lua"
// Loads (compiles + runs) that script and stores the object it returns into the Lua state at:
// xi.folder0.folder1.folder2.mob_name
void LoadLuaObjectFromFile(const std::string& filename, bool overwriteCurrentEntry /* = false*/)
{
    TracyZoneScoped;

    TracyZoneString(filename);

    // NOTE: We deliberately do NOT clear the function caches here on every (re)load. Entity/script
    // tables are reassigned on zone re-entry and pet/trust spawn, but the scripts are unchanged, so
    // a cached function is functionally identical to a freshly-resolved one -- clearing would just
    // throw away warm cache across every zone load. Genuine script *changes* are handled by the
    // filewatcher (see ReloadFilewatchList), which clears the cache when a file is edited.

    const auto path = std::filesystem::path(filename);
    if (path.empty() || path.extension().empty())
    {
        return;
    }

    std::vector<std::string> parts;
    parts.reserve(8);
    for (auto part : path)
    {
        parts.emplace_back(part.replace_extension("").string());
    }

    // Handle Lua module files, then return
    if (!parts.empty() && parts[0] == "modules")
    {
        const auto result = lua.safe_script_file(filename);
        if (!result.valid())
        {
            const sol::error err = result;
            ShowError("luautils::LoadLuaObjectFromFile: Load module error: %s: %s", filename, err.what());
            return;
        }

        // Modules self-register on execution, and the registries were drained
        // at startup, so drop this re-run's entries.
        moduleutils::ClearLuaModuleRegistries();

        ShowInfo("[FileWatcher] RE-RUNNING MODULE FILE %s", filename);
        return;
    }

    // Handle Lua settings files, then return
    if (!parts.empty() && parts[0] == "settings")
    {
        const auto result = lua.safe_script_file(filename);
        if (!result.valid())
        {
            const sol::error err = result;
            ShowError("luautils::LoadLuaObjectFromFile: Load settings error: %s: %s", filename, err.what());
            return;
        }

        ShowInfo("[FileWatcher] RELOADING ALL LUA SETTINGS FILES");

        settings::init();

        return;
    }

    const auto scriptsIt = std::ranges::find(parts, std::string("scripts"));
    if (scriptsIt == parts.end())
    {
        ShowError("luautils::LoadLuaObjectFromFile: Invalid filename: %s", filename);
        return;
    }

    // Strip "scripts" and everything before it
    parts.erase(parts.begin(), scriptsIt + 1);

    // Handle Globals
    if (!parts.empty() && parts[0] == "globals" && path.extension() == ".lua")
    {
        const auto requireName = fmt::format("scripts/globals/{}", fmt::join(parts.cbegin() + 1, parts.cend(), "/"));

        const auto result = lua.safe_script(fmt::format(R"(package.loaded["{}"] = nil; require("{}");)", requireName, requireName));
        if (!result.valid())
        {
            const sol::error err = result;
            ShowError("luautils::LoadLuaObjectFromFile: Load global error: %s: %s", filename, err.what());
            return;
        }

        moduleutils::TryApplyLuaModules(parts, true);
        ShowInfo("[FileWatcher] GLOBAL %s -> \"%s\"", filename, requireName);
        return;
    }

    // Handle IDs then return
    if (parts.size() == 3 && parts[2] == "IDs")
    {
        PopulateIDLookupsByFilename(path.parent_path().stem().generic_string());
        ShowInfo("[FileWatcher] IDs %s", filename);
        return;
    }

    // Handle Quests, Missions and Battlefields then return
    if (parts.size() == 3 && (parts[0] == "quests" || parts[0] == "missions" || parts[0] == "battlefields"))
    {
        const auto requireName = fmt::format("scripts/{}/{}/{}", parts[0], parts[1], parts[2]);

        if (parts[2] == "helpers")
        {
            lua.safe_script(
                fmt::format(
                    R"(
                    package.loaded["{0}"] = nil
                    utils.prequire("{0}")
                )",
                    requireName));
            ShowInfo("[FileWatcher] INTERACTION HELPERS %s", parts[1]);
        }
        else
        {
            const auto result = lua.safe_script(
                fmt::format(
                    R"(
                    if package.loaded["{0}"] then
                        local old = package.loaded["{0}"]
                        package.loaded["{0}"] = nil
                        if InteractionGlobal and old then
                            InteractionGlobal.lookup:removeContainer(old)
                        end
                    end

                    local res = utils.prequire("{0}")
                    if InteractionGlobal and res then
                        InteractionGlobal.lookup:addContainer(res)
                    end
                )",
                    requireName));

            if (!result.valid())
            {
                const sol::error err = result;
                ShowError("luautils::LoadLuaObjectFromFile: Load interaction error: %s: %s", filename, err.what());
                return;
            }

            ShowInfo("[FileWatcher] INTERACTION %s -> %s", requireName, parts[2]);
        }
        return;
    }

    if (!std::filesystem::exists(filename))
    {
        ShowTrace("luautils::LoadLuaObjectFromFile: Tried to load file but it does not exist: %s", filename);
        return;
    }

    const auto fileResult = lua.safe_script_file(filename);
    if (!fileResult.valid())
    {
        const sol::error err = fileResult;
        ShowError("luautils::LoadLuaObjectFromFile: Load error: %s: %s", filename, err.what());
        return;
    }

    if (!fileResult.return_count())
    {
        ShowError("luautils::LoadLuaObjectFromFile: No returned object to cache: %s", filename);
        return;
    }

    auto table = lua["xi"].get_or_create<sol::table>();
    for (size_t i = 0; i < parts.size(); ++i)
    {
        const auto& part = parts[i];
        if (i == parts.size() - 1)
        {
            if (overwriteCurrentEntry)
            {
                table[sol::override_value][part] = fileResult;
            }
            else
            {
                table[sol::update_if_empty][part] = fileResult;
            }
        }
        else
        {
            table = table[part].get_or_create<sol::table>(lua.create_table());
        }
    }

    moduleutils::TryApplyLuaModules(parts, overwriteCurrentEntry);
}

sol::table GetLuaObjectFromFilename(const std::string& filename)
{
    TracyZoneScoped;
    TracyZoneString(filename);

    if (filename.empty())
    {
        return sol::lua_nil;
    }

    // NOTE: We intentionally do NOT cache the resolved table here. This function hands back the
    // live `xi.<path>` table via get_or_create, and caching that reference is unsafe: the table is
    // reassigned whenever its script (re)loads (lazy zones, zone re-entry), and get_or_create can
    // also mint an empty placeholder table if called before the script's table exists. A cached
    // stale/empty table then persists and silently breaks NPC/mob/mission handlers (e.g. mob-kill
    // not advancing a mission). This is a player-action path, not a per-tick hot path, so always
    // re-walking the live tables is cheap and correct. (The per-tick function caches are keyed by
    // entity+name and re-resolve safely, so they remain cached.)

    // Handle filename -> path conversion
    std::filesystem::path    path(filename);
    std::vector<std::string> parts;
    for (auto part : path)
    {
        part.replace_extension("");
        parts.emplace_back(part.string());
    }

    auto it = std::find(parts.begin(), parts.end(), "scripts");
    if (it == parts.end())
    {
        ShowError("luautils::GetLuaObjectFromFilename: Invalid filename: %s", filename);
        return lua.create_table();
    }

    // Now that the list is verified, overwrite it with the same list; without "scripts"
    parts = std::vector<std::string>(it + 1, parts.end());

    // TODO: This is bad, this could create bad tables that persist...
    auto table = lua["xi"].get_or_create<sol::table>();
    for (auto& part : parts)
    {
        table = table[part].get_or_create<sol::table>();
    }

    // Not cached: see note above.
    return table;
}

sol::function getCachedFileFunction(const std::string& filename, const std::string& funcName)
{
    TracyZoneScoped;
    TracyZoneString(filename);

    // Cache the resolved function (not the table). Keyed by the unique script path + function name.
    // On a miss we re-walk the live xi.<path> table (GetLuaObjectFromFilename, which never caches
    // the table) and pull out the function. Mirrors getEntityCachedFunction.
    auto& key = luaCache.keyBuffer();
    key.clear();
    key += filename;
    key += ':';
    key += funcName;

    return luaCache.getOrResolveFunction(
        key,
        [&]() -> sol::function
        {
            // GetLuaObjectFromFilename returns lua_nil for an empty/invalid filename (e.g. an event
            // with no script file); indexing that nil table would crash, so guard it.
            sol::table table = GetLuaObjectFromFilename(filename);
            if (table.valid())
            {
                if (auto f = table[funcName]; f.valid())
                {
                    return f.get<sol::function>();
                }
            }
            return sol::lua_nil;
        });
}

void OnEntityLoad(CBaseEntity* PEntity)
{
    TracyZoneScoped;

    switch (PEntity->objtype)
    {
        case TYPE_NPC:
        {
            // Don't bother even trying to load the script if the NPC name is non printable,
            // and therefore impossible for a filesystem to load.
            // TODO: Change name to "0x%X" instead so non-printables could get a script?
            if (!utils::isStringPrintable(PEntity->getName(), utils::ASCIIMode::ExcludeSpace))
            {
                return;
            }

            const auto  zoneName = PEntity->loc.zone->getName();
            const auto& name     = PEntity->getName();
            LoadLuaObjectFromFile(fmt::format("./scripts/zones/{}/npcs/{}.lua", zoneName, name));
        }
        break;
        case TYPE_MOB:
        {
            const auto  zoneName = PEntity->loc.zone->getName();
            const auto& name     = PEntity->getName();
            LoadLuaObjectFromFile(fmt::format("./scripts/zones/{}/mobs/{}.lua", zoneName, name));
        }
        break;
        case TYPE_PET:
        {
            const auto name = static_cast<CPetEntity*>(PEntity)->GetScriptName();
            LoadLuaObjectFromFile(fmt::format("./scripts/globals/pets/{}.lua", name));
        }
        break;
        case TYPE_TRUST:
        {
            const auto& name = PEntity->getName();
            LoadLuaObjectFromFile(fmt::format("./scripts/actions/spells/trust/{}.lua", name));
        }
        break;
        default:
        {
            ShowError("luautils::OnEntityLoad: Unknown entity type for %s", PEntity->getName());
        }
        break;
    }
}

void LoadExpDifficultyCurves(const sol::table& expToDifficultyTable, const uint8 incrediblyEasyPreyLevel, const uint16 incrediblyEasyPreyMinExp)
{
    std::vector<std::pair<uint16, EMobDifficulty>> expDifficultyTable;

    for (auto& [expObj, difficultyObj] : expToDifficultyTable)
    {
        uint16         exp        = expObj.as<uint16>();
        EMobDifficulty difficulty = static_cast<EMobDifficulty>(difficultyObj.as<uint8>());

        expDifficultyTable.emplace_back(exp, difficulty);
    }

    // Sort highest to lowest
    std::sort(
        expDifficultyTable.begin(),
        expDifficultyTable.end(),
        [](const std::pair<uint16, EMobDifficulty>& a, const std::pair<uint16, EMobDifficulty>& b)
        {
            return a.first > b.first;
        });

    std::pair<uint16, uint8> iep = { incrediblyEasyPreyLevel, incrediblyEasyPreyMinExp };

    charutils::SetExpDifficultyCurve(expDifficultyTable, iep);
}

auto SetupExperiencePoints() -> Maybe<ExperiencePointsTable>
{
    TracyZoneScoped;

    if (!detail::findGlobalLuaFunction("xi.experiencePoints.calculate").valid())
    {
        ShowError("xi.experiencePoints.calculate function is not valid; experience points will not be calculated!");
        return std::nullopt;
    }

    const sol::table baseTable = lua["xi"]["data"]["experiencePoints"]["baseTable"];
    if (!baseTable.valid())
    {
        ShowError("xi.data.experiencePoints.baseTable is not valid; experience points will not be calculated!");
        return std::nullopt;
    }

    ExperiencePointsTable expTable{};
    for (int32 dLevel = -44; dLevel <= 15; ++dLevel)
    {
        const sol::table row = baseTable[dLevel];
        if (!row.valid() || row.size() != 20)
        {
            ShowError("xi.data.experiencePoints.baseTable is missing a valid row for level difference %d.", dLevel);
            return std::nullopt;
        }

        for (uint32 y = 0; y < 20; ++y)
        {
            expTable[dLevel + 44][y] = row[y + 1].get<uint16>();
        }
    }

    return expTable;
}

auto CalculateExperiencePoints(CCharEntity* PMember, CMobEntity* PMob, const CalcExpInput& input) -> Maybe<CalcExpResult>
{
    TracyZoneScoped;

    auto data = lua.create_table_with("baseExp", input.baseExp, "mobDifficulty", input.mobDifficulty, "memberLevel", input.memberLevel, "highestMemberLevel", input.highestMemberLevel, "partySize", input.partySize);
    data.set("memberTNL", input.memberTNL, "highestMemberTNL", input.highestMemberTNL, "regionId", input.regionId, "chainNumber", input.chainNumber, "chainActive", input.chainActive);

    const auto result = callGlobal<sol::table>("xi.experiencePoints.calculate", PMember, PMob, data);
    if (!result.valid())
    {
        return std::nullopt;
    }

    CalcExpResult calcResult{};
    calcResult.exp         = result["exp"].get_or(0);
    calcResult.wasChained  = result["chainActive"].get_or(false);
    calcResult.chainWindow = result["chainWindow"].get_or(0);
    return calcResult;
}

void PopulateIDLookups(const xi::ZoneId zoneId, const std::string& zoneName, const ZoneEntityRecords& preloaded)
{
    TracyZoneScoped;

    // NOTE:
    // This has an entry in zone_settings, but going there crashes the client, so don't bother loading anything for it.
    // So bail out now.
    if (zoneName == "286")
    {
        return;
    }

    // Load all Name/ID pairs from mobs and npcs
    HashMap<std::string, std::vector<uint32>> lookup;

    std::vector<uint16> effectiveZones;
    effectiveZones.push_back(static_cast<uint16>(zoneId));

    const auto overlayRset = db::preparedStmt("SELECT overlay_id FROM instance_list "
                                              "WHERE instance_zone = ? AND overlay_id IS NOT NULL AND overlay_id != 0",
                                              zoneId);
    FOR_DB_MULTIPLE_RESULTS(overlayRset)
    {
        effectiveZones.push_back(overlayRset->get<uint16>("overlay_id"));
    }

    for (auto effectiveZone : effectiveZones)
    {
        const auto zone = static_cast<xi::ZoneId>(effectiveZone);

        // startup and reloads pass no records, so they read the files
        const auto handedIn = zone == zoneId;

        const auto fallbackMobs = [&]() -> std::optional<xi::data::Mobs>
        {
            if (handedIn && preloaded.Mobs)
            {
                return std::nullopt;
            }

            return xi::data::loadZoneFile<xi::data::datasets::zones::mobs::Dataset>(zone);
        }();

        const auto fallbackNpcs = [&]() -> std::optional<xi::data::Npcs>
        {
            if (handedIn && preloaded.Npcs)
            {
                return std::nullopt;
            }

            return xi::data::loadZoneFile<xi::data::datasets::zones::npcs::Dataset>(zone);
        }();

        const auto* mobs = [&]() -> const xi::data::Mobs*
        {
            if (fallbackMobs)
            {
                return &*fallbackMobs;
            }

            return handedIn ? preloaded.Mobs : nullptr;
        }();

        const auto* npcs = [&]() -> const xi::data::Npcs*
        {
            if (fallbackNpcs)
            {
                return &*fallbackNpcs;
            }

            return handedIn ? preloaded.Npcs : nullptr;
        }();

        if (mobs)
        {
            for (const auto& spawn : mobs->Spawns)
            {
                lookup[spawn.Script].emplace_back(spawn.Id);
            }
        }

        if (npcs)
        {
            for (const auto& npc : *npcs)
            {
                lookup[npc.Script].emplace_back(npc.Id);
            }
        }
    }

    // Update GetFirstID to use this new lookup

    lua.set_function(
        "GetFirstID",
        [&](const std::string& name) -> Maybe<uint32>
        {
            if (lookup.find(name) != lookup.end())
            {
                return lookup[name].front();
            }
            else
            {
                ShowError(fmt::format("GetFirstID({}) in zone {}: Returning nil", name, zoneName));
                return std::nullopt;
            }
        });

    HashMap<std::string, sol::table> idLuaTables;

    lua.set_function(
        "GetTableOfIDs",
        [&](const std::string& name) -> sol::table
        {
            // Is it already built and cached: return it
            if (idLuaTables.find(name) != idLuaTables.end())
            {
                return idLuaTables[name];
            }

            // If we have no entries, bail out and return nil
            if (lookup.find(name) == lookup.end())
            {
                ShowError(fmt::format("GetTableOfIDs({}) in zone {}: Returning nil", name, zoneName));
                return sol::lua_nil;
            }

            // Otherwise, let's start building it and then cache it
            auto table = lua.create_table();

            auto entriesVec = lookup[name];
            if (entriesVec.empty())
            {
                ShowError(fmt::format("GetTableOfIDs({}) in zone {}: Returning empty table", name, zoneName));
                return table;
            }

            // Look up all that match name
            for (const auto& [lookupName, lookupVec] : lookup)
            {
                if (name == lookupName)
                {
                    for (const auto& entryId : lookupVec)
                    {
                        table.add(entryId);
                    }
                }
            }

            if (table.empty())
            {
                ShowError(fmt::format("GetTableOfIDs({}) in zone {}: Tried to look do ID lookup, but found nothing.", name, zoneName));
            }

            // Add to cache
            idLuaTables[name] = table;

            return table;
        });

    // Pre-require
    auto result = lua.safe_script_file(fmt::format("scripts/zones/{}/IDs.lua", zoneName.c_str()));
    if (!result.valid())
    {
        sol::error err = result;
        ShowError(err.what());
    }

    lua.set_function(
        "GetFirstID",
        [&](const std::string& name) -> void
        {
            ShowWarning("GetFirstID is designed to be used at load/reload-time only!");
        });

    lua.set_function(
        "GetTableOfIDs",
        [&](const std::string& name, Maybe<int> optRange) -> void
        {
            ShowWarning("GetTableOfIDs is designed to be used at load/reload-time only!");
        });

    // Re-publish to package.loaded. This is the same as loading the contents of a script with require("name").
    lua["package"]["loaded"][fmt::format("scripts/zones/{}/IDs", zoneName)] = lua["zones"][zoneId];
}

void PopulateIDLookupsByFilename(Maybe<std::string> maybeFilename)
{
    TracyZoneScoped;

    const auto handleZone = [&](const std::string& zoneName)
    {
        const auto zoneId = [&]() -> xi::ZoneId
        {
            const auto rset = db::preparedStmt("SELECT zoneid FROM zone_settings WHERE name = ? LIMIT 1", zoneName);
            if (rset && rset->rowsCount())
            {
                if (rset->next())
                {
                    return rset->get<xi::ZoneId>("zoneid");
                }
            }

            return xi::ZoneId::Unknown;
        }();

        PopulateIDLookups(zoneId, zoneName, {});
    };

    if (!maybeFilename)
    {
        // Pre-load all zone/IDs files so we can pre-populate their GetFirstID lookups
        for (const auto& zoneDirEntry : sorted_directory_iterator<std::filesystem::directory_iterator>("./scripts/zones"))
        {
            for (const auto& fileEntry : sorted_directory_iterator<std::filesystem::directory_iterator>(zoneDirEntry.relative_path().generic_string()))
            {
                if (fileEntry.stem() == "IDs")
                {
                    // Prepare which zone we're in using the file path
                    const auto relative_path_string = fileEntry.relative_path().generic_string();
                    const auto zoneName             = fileEntry.parent_path().stem().generic_string();

                    handleZone(zoneName);
                }
            }
        }
    }
    else
    {
        handleZone(maybeFilename.value());
    }
}

void PopulateIDLookupsByZone(Maybe<xi::ZoneId> maybeZoneId, const ZoneEntityRecords& preloaded)
{
    TracyZoneScoped;

    const auto handleZone = [&](CZone* PZone, const ZoneEntityRecords& records)
    {
        PopulateIDLookups(PZone->GetID(), PZone->getName(), records);
    };

    if (!maybeZoneId.has_value())
    {
        zoneutils::ForEachZone(
            [&](CZone* PZone)
            {
                if (PZone->GetIP() != 0)
                {
                    handleZone(PZone, {});
                }
            });
    }
    else
    {
        handleZone(zoneutils::GetZone(maybeZoneId.value()), preloaded);
    }
}

// temporary solution for geysers in Dangruf_Wadi
void SendEntityVisualPacket(const uint32 npcId, const char* command)
{
    TracyZoneScoped;

    if (CBaseEntity* PNpc = zoneutils::GetEntity(npcId, TYPE_NPC))
    {
        PNpc->loc.zone->PushPacket(PNpc, CHAR_INRANGE, std::make_unique<GP_SERV_COMMAND_MAPSCHEDULOR>(PNpc, command));
    }
}

auto GetItemByID(uint32 itemId) -> const CItem*
{
    TracyZoneScoped;

    return xi::items::lookup(itemId);
}

// GetItemByID currently fails because we can't properly guarantee the constness of `const CItem*`
// We fetch the template and then intend to return an item, but that's really just not set up to work properly
// So instead we return non-reference values from the item templates that cannot be modified
// Remove me when we come up with a better way to fetch item templates in lua
auto GetItemFlagsByID(uint32 itemId) -> ItemFlag
{
    const auto* item = xi::items::lookup(itemId);
    if (item)
    {
        return item->getFlag();
    }

    return ItemFlag::None;
}

// GetItemByID currently fails because we can't properly guarantee the constness of `const CItem*`
// We fetch the template and then intend to return an item, but that's really just not set up to work properly
// So instead we return non-reference values from the item templates that cannot be modified
// Remove me when we come up with a better way to fetch item templates in lua
auto GetItemLevelRequirementsByID(uint32 itemId) -> uint8
{
    const auto* item = xi::items::lookup<CItemEquipment>(itemId);
    if (item)
    {
        return item->getReqLvl();
    }

    return 0;
}

// The jobs that can wear this equipment (bit job-1), 0 if it isn't equipment.
auto GetItemJobsByID(uint32 itemId) -> uint32
{
    const auto* item = xi::items::lookup<CItemEquipment>(itemId);
    if (item)
    {
        return item->getJobs();
    }

    return 0;
}

CBaseEntity* GetNPCByID(uint32 npcid, const sol::object& instanceObj)
{
    TracyZoneScoped;

    CInstance* PInstance = nullptr;
    if (instanceObj.is<CLuaInstance>())
    {
        PInstance = instanceObj.as<CLuaInstance>().GetInstance();
    }

    CBaseEntity* PNpc{ nullptr };
    if (PInstance)
    {
        PNpc = PInstance->GetEntity(npcid & 0xFFF, TYPE_NPC);
    }
    else
    {
        PNpc = zoneutils::GetEntity(npcid, TYPE_NPC);
    }

    if (!PNpc)
    {
        ShowWarning("luautils::GetNPCByID NPC doesn't exist (%d)", npcid);
        return nullptr;
    }

    return PNpc;
}

void InitInteractionGlobal()
{
    auto       initZones   = lua["InteractionGlobal"]["initZones"];
    sol::table zoneMapping = lua.create_table();

    // Build zoneId -> zoneName map
    for (const auto& [zoneId, zoneName] : zoneutils::GetManagedZones())
    {
        zoneMapping[zoneId] = zoneName;
    }

    const auto result = initZones(zoneMapping);

    if (!result.valid())
    {
        const sol::error err = result;
        ShowError("luautils::InitInteractionGlobal: %s", err.what());
    }
}

auto GetZone(const xi::ZoneId zoneId) -> CZone*
{
    TracyZoneScoped;

    return zoneutils::GetZone(zoneId);
}

CBaseEntity* GetMobByID(uint32 mobid, const sol::object& instanceObj)
{
    TracyZoneScoped;

    CInstance* PInstance = nullptr;
    if (instanceObj.is<CLuaInstance>())
    {
        PInstance = instanceObj.as<CLuaInstance>().GetInstance();
    }

    CBaseEntity* PMob{ nullptr };

    if (PInstance)
    {
        PMob = PInstance->GetEntity(mobid & 0xFFF, TYPE_MOB | TYPE_PET);
    }
    else
    {
        PMob = zoneutils::GetEntity(mobid, TYPE_MOB | TYPE_PET);
    }

    if (!PMob)
    {
        ShowWarning("luautils::GetMobByID Mob doesn't exist (%d)", mobid);
        return nullptr;
    }

    return PMob;
}

CBaseEntity* GetEntityByID(uint32 entityid, const sol::object& instanceObj, const sol::object& arg3)
{
    TracyZoneScoped;

    CInstance* PInstance = nullptr;
    if (instanceObj.is<CLuaInstance>())
    {
        PInstance = instanceObj.as<CLuaInstance>().GetInstance();
    }

    bool silenceWarning = arg3.get_type() == sol::type::boolean ? arg3.as<bool>() : false;

    CBaseEntity* PEntity{ nullptr };

    if (PInstance)
    {
        PEntity = PInstance->GetEntity(entityid & 0xFFF, TYPE_MOB | TYPE_PET | TYPE_NPC);
    }
    else
    {
        PEntity = zoneutils::GetEntity(entityid, TYPE_MOB | TYPE_PET | TYPE_NPC);
    }

    if (!PEntity)
    {
        if (!silenceWarning)
        {
            ShowWarning("luautils::GetEntityByID Mob doesn't exist (%d)", entityid);
        }
        return nullptr;
    }

    return PEntity;
}

void WeekUpdateConquest(uint8 updateType)
{
    TracyZoneScoped;

    conquest::UpdateConquestGM(static_cast<ConquestUpdate>(updateType));
}

uint8 GetRegionOwner(uint8 type)
{
    TracyZoneScoped;

    return conquest::GetRegionOwner(static_cast<REGION_TYPE>(type));
}

uint8 GetRegionInfluence(uint8 type)
{
    TracyZoneScoped;

    return conquest::GetInfluenceGraphics(static_cast<REGION_TYPE>(type));
}

uint8 GetNationRank(uint8 nation)
{
    TracyZoneScoped;

    const uint8 balance  = conquest::GetBalance();
    const uint8 sandoria = balance & 0x3U;
    const uint8 bastok   = (balance >> 2) & 0x3U;
    const uint8 windurst = (balance >> 4) & 0x3U;

    uint8 rank = 0;
    switch (nation)
    {
        case NATION_SANDORIA:
            rank = sandoria;
            break;
        case NATION_BASTOK:
            rank = bastok;
            break;
        case NATION_WINDURST:
            rank = windurst;
            break;
        default:
            return 0;
    }

    // If two nations are tied for first, they are both read as second.
    // If all three nations are tied for first, they all register as third.
    if (rank == 1)
    {
        rank = static_cast<uint8>((sandoria == 1) + (bastok == 1) + (windurst == 1));
    }

    return rank;
}

uint8 GetConquestBalance()
{
    TracyZoneScoped;

    return conquest::GetBalance();
}

bool IsConquestAlliance()
{
    TracyZoneScoped;

    return conquest::IsAlliance();
}

/************************************************************************
 *                                                                       *
 * SetRegionalConquestOverseers() used for updating conquest guards      *
 *                                                                       *
 ************************************************************************/

void SetRegionalConquestOverseers(uint8 regionID)
{
    TracyZoneScoped;

    callGlobal<void>("xi.conquest.setRegionalConquestOverseers", regionID);
}

void SendLuaFuncStringToZone(const xi::ZoneId requestingZoneId, const xi::ZoneId executorZoneId, const std::string& str)
{
    message::send(ipc::LuaFunction{
        .requesterZoneId = requestingZoneId,
        .executorZoneId  = executorZoneId,
        .funcString      = str,
    });
}

void UpdateSanrakusMobs()
{
    auto UpdateSanrakusMobs = lua["xi"]["znm"]["UpdateSanrakusMobs"];

    if (!UpdateSanrakusMobs.valid())
    {
        ShowError("luautils::UpdateSanrakusMobs: UpdateSanrakusMobs call into Lua failed because it was invalid.");
        return;
    }

    UpdateSanrakusMobs();
}

void ZNMPopPriceDecay()
{
    auto ZNMPopPriceDecay = lua["xi"]["znm"]["ZNMPopPriceDecay"];

    if (!ZNMPopPriceDecay.valid())
    {
        ShowError("luautils::ZNMPopPriceDecay: ZNMPopPriceDecay call into Lua failed because it was invalid.");
        return;
    }

    ZNMPopPriceDecay();
}

uint32 VanadielTime()
{
    TracyZoneScoped;

    return earth_time::vanadiel_timestamp();
}

uint8 VanadielTOTD()
{
    TracyZoneScoped;

    return static_cast<uint8>(vanadiel_time::get_totd());
}

uint32 VanadielYear()
{
    TracyZoneScoped;

    return vanadiel_time::get_year();
}

uint32 VanadielMonth()
{
    TracyZoneScoped;

    return vanadiel_time::get_month();
}

/************************************************************************
 *                                                                       *
 *   Return Vanadiel Unique Day                                          *
 *                                                                       *
 ************************************************************************/

uint32 VanadielUniqueDay()
{
    TracyZoneScoped;

    return vanadiel_time::count_days(vanadiel_time::now().time_since_epoch());
}

uint32 VanadielDayOfTheYear()
{
    TracyZoneScoped;

    return vanadiel_time::get_yearday();
}

uint32 VanadielDayOfTheMonth()
{
    TracyZoneScoped;

    return vanadiel_time::get_monthday();
}

/************************************************************************
 *                                                                       *
 *   Return Vanadiel day of the week                                     *
 *   Note: THIS IS NOT THE SAME AS THAT DAY'S ELEMENT                    *
 *   Days of week: Fire Earth Water Wind Ice Lightning Light Dark        *
 *   Elements: Fire Ice Wind Earth Thunder Water Light Dark              *
 *                                                                       *
 ************************************************************************/

uint32 VanadielDayOfTheWeek()
{
    TracyZoneScoped;

    return vanadiel_time::get_weekday();
}

uint32 VanadielHour()
{
    TracyZoneScoped;

    return vanadiel_time::get_hour();
}

uint32 VanadielMinute()
{
    TracyZoneScoped;

    return vanadiel_time::get_minute();
}

/************************************************************************
 *                                                                       *
 *   Return Vanadiel Day's element                                       *
 *   Note: THIS IS NOT THE SAME AS THE DAY OF THE WEEK                   *
 *   Days of week: Fire Earth Water Wind Ice Lightning Light Dark        *
 *   Elements: Fire Ice Wind Earth Thunder Water Light Dark              *
 *                                                                       *
 ************************************************************************/

uint8 VanadielDayElement()
{
    TracyZoneScoped;

    return static_cast<uint8>(battleutils::GetDayElement());
}

/************************************************************************
 *                                                                       *
 * Returns current UTC timestamp                                         *
 *                                                                       *
 ************************************************************************/
uint32 GetSystemTime()
{
    TracyZoneScoped;

    return earth_time::timestamp();
}

auto LoadLinkshellConciergeSlots(uint16 zoneId) -> sol::table
{
    TracyZoneScoped;

    sol::table result = lua.create_table();
    const auto rset   = db::preparedStmt("SELECT lc.slot_index, lc.linkshellid, lc.owner_char_id, lc.group_key, lc.flag, "
                                         "lc.lang, lc.members_goal, lc.active_tier, lc.characteristics, "
                                         "lc.tz, lc.days, lc.times, lc.posted_date, ls.name, ls.color "
                                         "FROM linkshell_concierge lc "
                                         "JOIN linkshells ls ON ls.linkshellid = lc.linkshellid "
                                         "WHERE lc.zone_id = ? AND ls.broken = 0",
                                         zoneId);
    if (!rset)
    {
        return result;
    }

    while (rset->next())
    {
        sol::table row         = lua.create_table();
        row["slotIndex"]       = rset->get<uint8>("slot_index");
        row["linkshellid"]     = rset->get<uint32>("linkshellid");
        row["ownerCharId"]     = rset->get<uint32>("owner_char_id");
        row["groupKey"]        = rset->get<uint16>("group_key");
        row["flag"]            = rset->get<uint8>("flag");
        row["lang"]            = rset->get<uint8>("lang");
        row["membersGoal"]     = rset->get<uint8>("members_goal");
        row["activeTier"]      = rset->get<uint8>("active_tier");
        row["characteristics"] = rset->get<uint16>("characteristics");
        row["tz"]              = rset->get<uint8>("tz");
        row["days"]            = rset->get<uint8>("days");
        row["times"]           = rset->get<uint32>("times");
        row["postedDate"]      = rset->get<uint32>("posted_date");
        row["name"]            = rset->get<std::string>("name");
        row["color"]           = rset->get<uint16>("color");
        result.add(row);
    }

    return result;
}

void SetLinkshellConciergeSlot(uint16 zoneId, uint8 slotIndex, const sol::table& data)
{
    TracyZoneScoped;

    db::preparedStmt("REPLACE INTO linkshell_concierge SET "
                     "zone_id = ?, slot_index = ?, linkshellid = ?, owner_char_id = ?, group_key = ?, "
                     "flag = ?, lang = ?, members_goal = ?, active_tier = ?, "
                     "characteristics = ?, tz = ?, days = ?, times = ?, posted_date = ?",
                     zoneId,
                     slotIndex,
                     data.get_or<uint32>("linkshellid", 0),
                     data.get_or<uint32>("ownerCharId", 0),
                     data.get_or<uint16>("groupKey", 0),
                     data.get_or<uint8>("flag", 0),
                     data.get_or<uint8>("lang", 0),
                     data.get_or<uint8>("membersGoal", 0),
                     data.get_or<uint8>("activeTier", 0),
                     data.get_or<uint16>("characteristics", 0),
                     data.get_or<uint8>("tz", 0),
                     data.get_or<uint8>("days", 0),
                     data.get_or<uint32>("times", 0),
                     data.get_or<uint32>("postedDate", 0));
}

void DeleteLinkshellConciergeSlot(uint16 zoneId, uint8 slotIndex)
{
    TracyZoneScoped;

    db::preparedStmt("DELETE FROM linkshell_concierge WHERE zone_id = ? AND slot_index = ?", zoneId, slotIndex);
}

void DecrementLinkshellConciergeMembersGoal(uint16 zoneId, uint32 linkshellid)
{
    TracyZoneScoped;

    db::preparedStmt("UPDATE linkshell_concierge "
                     "SET members_goal = members_goal - 1 "
                     "WHERE zone_id = ? "
                     "AND linkshellid = ? "
                     "AND members_goal > 0",
                     zoneId,
                     linkshellid);

    db::preparedStmt("DELETE FROM linkshell_concierge "
                     "WHERE zone_id = ? "
                     "AND linkshellid  = ? "
                     "AND members_goal = 0",
                     zoneId,
                     linkshellid);
}

/************************************************************************
 *                                                                       *
 * Returns UTC timestamp of upcoming JST midnight                        *
 *                                                                       *
 ************************************************************************/

uint32 JstMidnight()
{
    TracyZoneScoped;

    auto jstMidnight = earth_time::jst::get_next_midnight();
    return earth_time::timestamp(jstMidnight);
}

uint32 JstDayOfTheYear()
{
    TracyZoneScoped;

    return earth_time::jst::get_yearday();
}

uint32 JstDayOfTheMonth()
{
    TracyZoneScoped;

    return earth_time::jst::get_monthday();
}

/************************************************************************
 *                                                                       *
 * Returns days since Sunday JST                                         *
 *                                                                       *
 ************************************************************************/

uint32 JstDayOfTheWeek()
{
    TracyZoneScoped;

    return earth_time::jst::get_weekday();
}

int32 JstYear()
{
    TracyZoneScoped;

    return earth_time::jst::get_year();
}

uint32 JstMonth()
{
    TracyZoneScoped;

    return earth_time::jst::get_month();
}

uint32 JstHour()
{
    TracyZoneScoped;

    return earth_time::jst::get_hour();
}

/************************************************************************
 *                                                                       *
 * NextGameTime - Returns System Time for the next Vana'diel interval    *
 * See: VTIME_x definitions, or xi.vanaTime for the values to pass       *
 *                                                                       *
 ************************************************************************/
uint32 NextGameTime(uint32 intervalSeconds)
{
    TracyZoneScoped;

    uint32 vanaTimestamp = earth_time::vanadiel_timestamp();
    uint32 secondsMod    = vanaTimestamp % intervalSeconds;
    auto   nextInterval  = std::chrono::seconds(vanaTimestamp - secondsMod + intervalSeconds);

    return earth_time::timestamp(earth_time::time_point(nextInterval));
}

// NOTE: NextJstDay is also defined, and maps to JstMidnight

uint32 NextJstWeek()
{
    TracyZoneScoped;

    return earth_time::timestamp(earth_time::get_next_game_week());
}

// NOTE: NextConquestTally exists for clarity, and is bound to the above function

uint32 VanadielMoonPhase()
{
    TracyZoneScoped;

    return vanadiel_time::moon::get_phase();
}

uint8 VanadielMoonDirection()
{
    TracyZoneScoped;

    return vanadiel_time::moon::get_direction();
}

uint8 VanadielRSERace()
{
    TracyZoneScoped;

    return vanadiel_time::rse::get_race();
}

uint8 VanadielRSELocation()
{
    TracyZoneScoped;

    return vanadiel_time::rse::get_location();
}

void SetTimeOffset(const int32 offset)
{
    TracyZoneScoped;

    earth_time::reset_offset();
    earth_time::add_offset(std::chrono::seconds(offset));
}

/************************************************************************
 *                                                                       *
 *  Spawn a mob using mob ID                                             *
 *                                                                       *
 ************************************************************************/
CBaseEntity* SpawnMob(uint32 mobid, const sol::object& arg2, const sol::object& arg3)
{
    TracyZoneScoped;

    CMobEntity* PMob = nullptr;

    if (arg2.is<CLuaInstance>())
    {
        auto PInstance = arg2.as<CLuaInstance>().GetInstance();
        auto PEntity   = PInstance->GetEntity(mobid & 0xFFF, TYPE_MOB);
        PMob           = dynamic_cast<CMobEntity*>(PEntity);
    }
    else if (((mobid >> 12) & 0x0FFF) < MAX_ZONEID)
    {
        PMob = dynamic_cast<CMobEntity*>(zoneutils::GetEntity(mobid, TYPE_MOB));
    }

    if (PMob != nullptr)
    {
        if (arg2.is<uint32>())
        {
            PMob->SetDespawnTime(std::chrono::seconds(arg2.as<uint32>()));
        }

        if (arg3.is<uint32>())
        {
            PMob->m_RespawnTime  = std::chrono::seconds(arg3.as<uint32>());
            PMob->m_AllowRespawn = true;
        }
        else
        {
            if (!PMob->PAI->IsSpawned())
            {
                PMob->Spawn();
            }
            else
            {
                ShowDebug("SpawnMob: %u <%s> is already spawned", PMob->id, PMob->getName());
            }
        }
    }
    else
    {
        ShowDebug("SpawnMob: mob <%u> not found", mobid);
        return nullptr;
    }

    return PMob;
}

/************************************************************************
 *                                                                       *
 *  DeSpawn mob using mob ID.                                            *
 *                                                                       *
 ************************************************************************/

void DespawnMob(uint32 mobid, const sol::object& arg2)
{
    TracyZoneScoped;

    CMobEntity* PMob = nullptr;

    if (arg2.is<CLuaInstance>())
    {
        auto PInstance = arg2.as<CLuaInstance>().GetInstance();
        PMob           = (CMobEntity*)PInstance->GetEntity(mobid & 0xFFF, TYPE_MOB);
    }
    else
    {
        PMob = (CMobEntity*)zoneutils::GetEntity(mobid, TYPE_MOB);
    }

    if (PMob != nullptr)
    {
        if (arg2.is<uint32>())
        {
            PMob->SetDespawnTime(std::chrono::seconds(arg2.as<uint32>()));
        }
        else
        {
            PMob->PAI->Despawn();
        }
    }
}

/************************************************************************
 *                                                                       *
 *  Gets a player object via the player's name (used for GM commands)    *
 *                                                                       *
 ************************************************************************/

CBaseEntity* GetPlayerByName(const std::string& name)
{
    TracyZoneScoped;

    return zoneutils::GetCharByName(name.c_str());
}

/************************************************************************
 *                                                                       *
 *  Gets a player object via the player's ID.                            *
 *                                                                       *
 ************************************************************************/

CBaseEntity* GetPlayerByID(uint32 pid)
{
    TracyZoneScoped;

    return zoneutils::GetChar(pid);
}

/************************************************************************
 *                                                                       *
 *  World-population bots (see botutils.h).                              *
 *                                                                       *
 ************************************************************************/

uint32 CreateBotCharacter(uint16 zoneId, float x, float y, float z, uint8 rotation, uint8 race, uint8 face, const std::string& name, uint8 job, uint8 size)
{
    TracyZoneScoped;

    // Only the six starting jobs - the ones a new character can begin as.
    if (job < static_cast<uint8>(xi::Job::WAR) || job > static_cast<uint8>(xi::Job::THF))
    {
        job = static_cast<uint8>(xi::Job::WAR);
    }

    return botutils::CreateBotCharacter(static_cast<xi::ZoneId>(zoneId), x, y, z, rotation, static_cast<CharRace>(race), static_cast<CharFace>(face), name,
                                        static_cast<xi::Job>(job), size);
}

sol::object GetBotAppearance(uint32 charId)
{
    TracyZoneScoped;

    const auto appearance = botutils::GetBotAppearance(charId);
    if (!appearance)
    {
        return sol::lua_nil;
    }

    auto result = lua.create_table();

    result["race"] = static_cast<uint8>(appearance->race);
    result["face"] = static_cast<uint8>(appearance->face);
    result["name"] = appearance->name;

    return result;
}

bool EditBotCharacter(uint32 charId, uint8 race, uint8 face, const std::string& name)
{
    TracyZoneScoped;

    return botutils::EditBotCharacter(charId, static_cast<CharRace>(race), static_cast<CharFace>(face), name);
}

bool IsBotWatched(uint32 charId)
{
    return botutils::IsBotWatched(charId);
}

// SetBotWatchCamp(charId, zoneId [, x, y, z]): its party's camp for the live
// view's map pin - zone only until a spot is picked; zoneId 0 clears it.
void SetBotWatchCamp(uint32 charId, uint16 zoneId, sol::optional<float> x, sol::optional<float> y, sol::optional<float> z)
{
    std::optional<position_t> spot;
    if (x && y && z)
    {
        position_t p{};
        p.x  = *x;
        p.y  = *y;
        p.z  = *z;
        spot = p;
    }

    botutils::SetBotWatchCamp(charId, zoneId, spot);
}

void SetBotWatchNote(uint32 charId, std::string const& note)
{
    botutils::SetBotWatchNote(charId, note);
}

bool IsBotStranded(uint32 charId)
{
    TracyZoneScoped;

    return botutils::IsBotStranded(charId);
}

void SetBotTravelLine(uint32 charId, uint32 zoneLineId)
{
    TracyZoneScoped;

    botutils::SetBotTravelLine(charId, zoneLineId);
}

CBaseEntity* SpawnBotCharacter(uint32 charId)
{
    TracyZoneScoped;

    return botutils::SpawnBotCharacter(charId);
}

void DespawnBotCharacter(uint32 charId)
{
    TracyZoneScoped;

    botutils::DespawnBotCharacter(charId);
}

bool DeleteBotCharacter(uint32 charId)
{
    TracyZoneScoped;

    return botutils::DeleteBotCharacter(charId);
}

bool IsBotCharacter(uint32 charId)
{
    TracyZoneScoped;

    return botutils::IsBotCharacter(charId);
}

sol::table GetBotList()
{
    TracyZoneScoped;

    auto table = lua.create_table();
    for (const auto& record : botutils::GetBotList())
    {
        auto row       = lua.create_table();
        row["charId"]  = record.charId;
        row["name"]    = record.name;
        row["active"]  = record.active;
        row["spawned"] = record.spawned;
        row["zoneId"]  = record.zoneId;
        table.add(row);
    }

    return table;
}

sol::object GetBotAnchor(uint32 charId)
{
    TracyZoneScoped;

    const auto anchor = botutils::GetBotAnchor(charId);
    if (!anchor)
    {
        return sol::lua_nil;
    }

    auto result = lua.create_table();

    result["x"] = anchor->x;
    result["y"] = anchor->y;
    result["z"] = anchor->z;

    return result;
}

sol::table GetBotZoneLines(uint16 zoneId)
{
    TracyZoneScoped;

    auto table = lua.create_table();
    for (const auto& line : botutils::GetBotZoneLines(static_cast<xi::ZoneId>(zoneId)))
    {
        auto row      = lua.create_table();
        row["id"]     = line.zoneLineId;
        row["zoneId"] = line.destinationZoneId;
        row["x"]      = line.origin.x;
        row["y"]      = line.origin.y;
        row["z"]      = line.origin.z;
        row["radius"] = line.radius;
        table.add(row);
    }

    return table;
}

// Returns a plain bool rather than the new entity: the old entity is destroyed by
// the move, and callers shouldn't touch either within the same tick.
bool ZoneBotThroughLine(uint32 charId, uint32 zoneLineId)
{
    TracyZoneScoped;

    return botutils::ZoneBotThroughLine(charId, zoneLineId) != nullptr;
}

void SetBotAnchor(uint32 charId, float x, float y, float z)
{
    TracyZoneScoped;

    botutils::SetBotAnchor(charId, x, y, z);
}

// The bots this bot likes at least minAffinity (its own feelings - char var
// WB_R_<other>, affinity x10, worldbots_relations.lua), best first, that are
// still active (never a retired bot). One query, for logging on with friends.
sol::table GetBotFriendIds(uint32 charId, int32 minAffinity, sol::optional<uint8> limit)
{
    TracyZoneScoped;

    auto table = lua.create_table();
    const auto rset = db::preparedStmt(
        "SELECT CAST(SUBSTRING(v.varname, 6) AS UNSIGNED) AS other FROM char_vars v "
        "JOIN world_bots w ON w.charid = CAST(SUBSTRING(v.varname, 6) AS UNSIGNED) AND w.active = 1 "
        "WHERE v.charid = ? AND v.varname REGEXP '^WB_R_[0-9]+$' AND v.value >= ? ORDER BY v.value DESC LIMIT ?",
        charId, minAffinity * 10, static_cast<uint32>(limit.value_or(10)));
    while (rset && rset->next())
    {
        table.add(rset->get<uint32>("other"));
    }

    return table;
}

void QueueBotLogin(uint32 charId)
{
    TracyZoneScoped;

    botutils::QueueBotLogin(charId);
}

// Debug (!worldbot navroute): the whole-zone route bots plan between two
// points, and where the normal (chunked) pathing gets to.
sol::table GetBotNavRoute(uint16 zoneId, float x1, float y1, float z1, float x2, float y2, float z2)
{
    TracyZoneScoped;

    auto  out   = lua.create_table();
    auto* PZone = zoneutils::GetZone(static_cast<xi::ZoneId>(zoneId));
    if (PZone == nullptr || PZone->navMesh() == nullptr)
    {
        return out;
    }

    position_t from{};
    from.x = x1;
    from.y = y1;
    from.z = z1;
    position_t to{};
    to.x = x2;
    to.y = y2;
    to.z = z2;
    out["fromIsland"] = PZone->navMesh()->islandOf(from);
    out["toIsland"]   = PZone->navMesh()->islandOf(to);
    if (const auto route = PZone->navMesh()->findRoute(from, to))
    {
        auto points = lua.create_table();
        for (const auto& p : *route)
        {
            points.add(lua.create_table_with("x", p.x, "y", p.y, "z", p.z));
        }
        out["route"] = points;
    }

    if (const auto path = PZone->navMesh()->findPath(from, to); path && !path->points.empty())
    {
        const auto& end = path->points.back().position;
        out["pathEnd"]   = lua.create_table_with("x", end.x, "y", end.y, "z", end.z);
        out["partial"]   = path->isPartial;
    }

    return out;
}

// Where charId stands, if it's in zoneId: routes start from its navmesh
// island (a cliff can split a zone - see botutils reachableZones).
static auto botStart(const sol::optional<uint32>& charId, uint16 zoneId) -> const position_t*
{
    if (!charId)
    {
        return nullptr;
    }

    auto* PChar = zoneutils::GetChar(*charId);
    return PChar && static_cast<uint16>(PChar->getZone()) == zoneId ? &PChar->loc.p : nullptr;
}

sol::object GetBotRouteNextLine(uint16 fromZone, uint16 toZone, sol::optional<uint32> charId)
{
    TracyZoneScoped;
    const botutils::BotKeysScope keys(charId.value_or(0)); // (its keys: doors they open)

    const auto hop = botutils::GetBotRouteNextLine(static_cast<xi::ZoneId>(fromZone), static_cast<xi::ZoneId>(toZone), botStart(charId, fromZone));
    if (!hop)
    {
        return sol::lua_nil;
    }

    auto row      = lua.create_table();
    row["id"]     = hop->line.zoneLineId;
    row["zoneId"] = hop->line.destinationZoneId;
    row["x"]      = hop->line.approach.x; // walk here to take it (the trigger point can be off the navmesh)
    row["y"]      = hop->line.approach.y;
    row["z"]      = hop->line.approach.z;
    row["radius"] = hop->line.radius;
    row["hops"]   = hop->hops;
    row["walk"]   = hop->walk; // yalms walked to get there (routes are the cheapest walk)

    return row;
}

// The next zone line toward a spot (x, y, z) in toZone, from where charId
// stands: { here = true } when it's already on the spot's side of the zone,
// else a row like GetBotRouteNextLine's; nil = no way there.
sol::object GetBotRouteToSpot(uint16 fromZone, uint16 toZone, float x, float y, float z, sol::optional<uint32> charId)
{
    TracyZoneScoped;
    const botutils::BotKeysScope keys(charId.value_or(0)); // (its keys: doors they open)

    position_t spot{};
    spot.x = x;
    spot.y = y;
    spot.z = z;

    const auto hop = botutils::GetBotRouteNextLineToSpot(static_cast<xi::ZoneId>(fromZone), static_cast<xi::ZoneId>(toZone), botStart(charId, fromZone), spot);
    if (!hop)
    {
        return sol::lua_nil;
    }

    auto row = lua.create_table();
    if (hop->hops == 0)
    {
        row["here"] = true;
        return row;
    }

    row["id"]     = hop->line.zoneLineId;
    row["zoneId"] = hop->line.destinationZoneId;
    row["x"]      = hop->line.approach.x;
    row["y"]      = hop->line.approach.y;
    row["z"]      = hop->line.approach.z;
    row["radius"] = hop->line.radius;
    row["hops"]   = hop->hops;
    row["walk"]   = hop->walk;
    return row;
}

// How far a bot would walk from a spot in fromZone to toZone (yalms; 0 when
// it's already there), or nil = no way. For warps: where one lands decides
// what's left to walk (worldbots_warp.lua).
sol::object GetBotRouteWalkFrom(uint16 fromZone, uint16 toZone, float x, float y, float z)
{
    TracyZoneScoped;

    if (fromZone == toZone)
    {
        return sol::make_object(lua, 0.0f);
    }

    position_t start{};
    start.x = x;
    start.y = y;
    start.z = z;

    const auto hop = botutils::GetBotRouteNextLine(static_cast<xi::ZoneId>(fromZone), static_cast<xi::ZoneId>(toZone), &start);
    return hop ? sol::make_object(lua, hop->walk) : sol::lua_nil;
}

// GetBotRouteNextLine from a given spot in fromZone instead of where a bot
// stands - where a warp would land it (worldbots_warp.lua): a zone whose exits
// can't be walked to from there (Pso'Xja's home point, behind its gates) has
// no route out. Only the hop count is returned; nil = no route.
sol::object GetBotRouteNextLineFrom(uint16 fromZone, uint16 toZone, float x, float y, float z)
{
    TracyZoneScoped;

    position_t start{};
    start.x = x;
    start.y = y;
    start.z = z;

    const auto hop = botutils::GetBotRouteNextLine(static_cast<xi::ZoneId>(fromZone), static_cast<xi::ZoneId>(toZone), &start);
    if (!hop)
    {
        return sol::lua_nil;
    }

    return sol::make_object(lua.lua_state(), hop->hops);
}

sol::table GetBotLevelingZones(uint8 level, uint16 fromZone, uint8 maxHops, sol::optional<uint8> partySize, sol::optional<uint32> charId)
{
    TracyZoneScoped;
    const botutils::BotKeysScope keys(charId.value_or(0)); // (its keys: doors they open)

    auto table = lua.create_table();
    for (const auto& zone : botutils::GetBotLevelingZones(level, static_cast<xi::ZoneId>(fromZone), maxHops, partySize.value_or(1), botStart(charId, fromZone)))
    {
        auto row        = lua.create_table();
        row["zoneId"]   = zone.zoneId;
        row["suitable"] = zone.suitable;
        row["hops"]      = zone.hops;
        row["dangerous"] = zone.dangerous;
        row["value"]     = zone.value;
        table.add(row);
    }

    return table;
}

// nearPos / avoidPos (optional): { x, y, z } - prefer camps close to nearPos,
// skip the camp at avoidPos. See botutils::GetBotHuntSpot.
sol::object GetBotHuntSpot(uint16 zoneId, uint8 level, sol::optional<uint8> partySize, sol::optional<sol::table> nearPos, sol::optional<sol::table> avoidPos, sol::optional<uint32> charId)
{
    TracyZoneScoped;
    const botutils::BotKeysScope keys(charId.value_or(0)); // (its keys: camps behind doors they open)

    const auto toPos = [](const sol::optional<sol::table>& t) -> std::optional<position_t>
    {
        if (!t)
        {
            return std::nullopt;
        }

        position_t pos{};
        pos.x = t->get_or("x", 0.0f);
        pos.y = t->get_or("y", 0.0f);
        pos.z = t->get_or("z", 0.0f);
        return pos;
    };

    const auto spot = botutils::GetBotHuntSpot(static_cast<xi::ZoneId>(zoneId), level, partySize.value_or(1), toPos(nearPos), toPos(avoidPos));
    if (!spot)
    {
        return sol::lua_nil;
    }

    auto result = lua.create_table();
    result["x"] = spot->x;
    result["y"] = spot->y;
    result["z"] = spot->z;

    return result;
}

sol::object GetBotHomePoint(uint32 charId)
{
    TracyZoneScoped;

    const auto home = botutils::GetBotHomePoint(charId);
    if (!home)
    {
        return sol::lua_nil;
    }

    auto result      = lua.create_table();
    result["zoneId"] = home->first;
    result["x"]      = home->second.x;
    result["y"]      = home->second.y;
    result["z"]      = home->second.z;

    return result;
}

uint16 GetBotHomeZone(uint8 nation, uint16 fromZone)
{
    TracyZoneScoped;

    return botutils::GetBotHomeZone(nation, static_cast<xi::ZoneId>(fromZone));
}

sol::table ManageBotInventory(uint32 charId)
{
    TracyZoneScoped;

    const auto result = botutils::ManageBotInventory(charId);

    auto table        = lua.create_table();
    table["equipped"] = result.equipped;
    table["learned"]  = result.learned;

    return table;
}

sol::table GetBotItems(uint32 charId)
{
    TracyZoneScoped;

    auto table = lua.create_table();
    for (const auto& item : botutils::GetBotItems(charId))
    {
        auto row         = lua.create_table();
        row["container"] = item.container;
        row["slot"]      = item.slot;
        row["itemId"]    = item.itemId;
        row["name"]      = item.name;
        row["quantity"]  = item.quantity;
        row["equipSlot"] = item.equipSlot;
        table.add(row);
    }

    return table;
}

namespace
{

auto botTargetToLua(const std::optional<botutils::BotTarget>& target) -> sol::object
{
    if (!target)
    {
        return sol::lua_nil;
    }

    auto row         = lua.create_table();
    row["mobId"]     = target->mobId;
    row["x"]         = target->pos.x;
    row["y"]         = target->pos.y;
    row["z"]         = target->pos.z;
    row["distance"]  = target->distance;
    row["attacking"] = target->attacking;

    return row;
}

} // namespace

sol::object FindBotTarget(uint32 charId, float radius, sol::optional<uint8> partySize, sol::optional<uint8> huntLevel)
{
    TracyZoneScoped;

    return botTargetToLua(botutils::FindBotTarget(charId, radius, partySize.value_or(1), huntLevel.value_or(0)));
}

sol::object FindBotAttacker(uint32 charId)
{
    TracyZoneScoped;

    return botTargetToLua(botutils::FindBotAttacker(charId));
}

sol::object FindBotPartyThreat(uint32 charId, float radius)
{
    TracyZoneScoped;

    return botTargetToLua(botutils::FindBotPartyThreat(charId, radius));
}

auto GetBotPartyAdds(uint32 charId, float radius) -> sol::table
{
    TracyZoneScoped;

    auto table = lua.create_table();
    for (const auto mobId : botutils::GetBotPartyAdds(charId, radius))
    {
        table.add(mobId);
    }

    return table;
}

bool EngageBotTarget(uint32 charId, uint32 mobId)
{
    TracyZoneScoped;

    return botutils::EngageBotTarget(charId, mobId);
}

void SetBotHealing(uint32 charId, bool on)
{
    TracyZoneScoped;

    botutils::SetBotHealing(charId, on);
}

void SetLootItemProxy(uint16 itemId, uint16 proxyId, uint16 proxyHqId)
{
    TracyZoneScoped;
    botutils::SetLootItemProxy(itemId, proxyId, proxyHqId);
}

void SetMobLootCouncil(uint32 mobId, uint32 leaderId, uint32 seconds)
{
    TracyZoneScoped;
    botutils::SetMobLootCouncil(mobId, leaderId, seconds);
}

void SetBotLootClaim(uint32 charId, uint16 itemId, uint32 seconds)
{
    botutils::SetBotLootClaim(charId, itemId, seconds);
}

// Spectator camera (botcam): how far a camera can sit from a point before
// the zone's line-of-sight mesh gets in the way. For `count` directions
// round (x, y, z) - y is height, negative up - each ray rises `height` over
// `maxDist`; returns the clear distance per direction (binary search on
// rayIntersect, the check mobs use for line of sight). Angle i is
// 2*pi*i/count, x += cos, z += sin.
auto GetCamClearance(uint16 zoneId, float x, float y, float z, float height, float maxDist, uint8 count) -> sol::table
{
    TracyZoneScoped;

    auto result = lua.create_table();
    auto* PZone = zoneutils::GetZone(static_cast<xi::ZoneId>(zoneId));
    if (PZone == nullptr || PZone->xiMesh() == nullptr || count == 0 || maxDist <= 0.0f)
    {
        return result;
    }

    const auto* mesh  = PZone->xiMesh();
    const Vector3 src = { x, y, z };
    for (uint8 i = 0; i < count; ++i)
    {
        const float a  = 6.2831853f * static_cast<float>(i) / static_cast<float>(count);
        const float dx = std::cos(a);
        const float dz = std::sin(a);
        auto pointAt   = [&](float d)
        {
            return Vector3{ x + dx * d, y - height * (d / maxDist), z + dz * d };
        };

        float clear = maxDist;
        if (mesh->rayIntersect(src, pointAt(maxDist)))
        {
            float lo = 0.0f;
            float hi = maxDist;
            for (int step = 0; step < 6; ++step)
            {
                const float mid = (lo + hi) * 0.5f;
                if (mesh->rayIntersect(src, pointAt(mid)))
                {
                    hi = mid;
                }
                else
                {
                    lo = mid;
                }
            }
            clear = lo;
        }
        result[i + 1] = clear;
    }

    return result;
}

uint8 LotBotTreasure(uint32 charId)
{
    TracyZoneScoped;

    return botutils::LotBotTreasure(charId);
}

bool AcceptBotRaise(uint32 charId)
{
    TracyZoneScoped;

    return botutils::AcceptBotRaise(charId);
}

bool HomepointBot(uint32 charId)
{
    TracyZoneScoped;

    return botutils::HomepointBot(charId);
}

uint8 GetBotFreeSlots(uint32 charId)
{
    TracyZoneScoped;

    return botutils::GetBotFreeSlots(charId);
}

uint8 StackBotItems(uint32 charId)
{
    TracyZoneScoped;

    return botutils::StackBotItems(charId);
}

uint8 TossBotJunk(uint32 charId, uint32 maxValue, uint8 wantFree)
{
    TracyZoneScoped;

    return botutils::TossBotJunk(charId, maxValue, wantFree);
}

// Puts kept loot (Rare/Ex, Auction House gear) into storage - see
// botutils::StowBotKeepers. insideMogHouse: it's entering its Mog House.
uint8 StowBotKeepers(uint32 charId, uint8 wantFree, sol::object insideMogHouse)
{
    TracyZoneScoped;

    return botutils::StowBotKeepers(charId, wantFree, insideMogHouse.is<bool>() && insideMogHouse.as<bool>());
}

// Clears out what a bot has no more use for - see botutils::ClearOutBotStorage.
// { tossed, toSell }
sol::table ClearOutBotStorage(uint32 charId, sol::object insideMogHouse)
{
    TracyZoneScoped;

    const auto result = botutils::ClearOutBotStorage(charId, insideMogHouse.is<bool>() && insideMogHouse.as<bool>());
    auto       table  = lua.create_table();
    table["tossed"]   = result.tossed;
    table["toSell"]   = result.toSell;
    return table;
}

// ---- World bots: the Auction House (see utils/botauction.h) ----------------

// { { itemId, location, slot, quantity, stack, gear, duplicate, vendorPrice, name }, ... }
sol::table GetBotMissingScrolls(uint32 charId)
{
    TracyZoneScoped;

    auto table = lua.create_table();
    for (const auto& s : botutils::GetBotMissingScrolls(charId))
    {
        auto row       = lua.create_table();
        row["itemId"]  = s.itemId;
        row["spellId"] = s.spellId;
        row["level"]   = s.level;
        table.add(row);
    }

    return table;
}

sol::table FindBotAuctionScrolls(uint32 charId, uint32 maxPrice)
{
    TracyZoneScoped;

    auto table = lua.create_table();
    for (const auto& s : botutils::FindBotAuctionScrolls(charId, maxPrice))
    {
        auto row      = lua.create_table();
        row["itemId"] = s.itemId;
        row["price"]  = s.price;
        row["name"]   = s.name;
        table.add(row);
    }

    return table;
}

sol::table GetBotAuctionCandidates(uint32 charId)
{
    TracyZoneScoped;

    auto table = lua.create_table();
    for (const auto& c : botutils::GetBotAuctionCandidates(charId))
    {
        auto row           = lua.create_table();
        row["itemId"]      = c.itemId;
        row["location"]    = c.location;
        row["slot"]        = c.slot;
        row["quantity"]    = c.quantity;
        row["stack"]       = c.stack;
        row["gear"]        = c.gear;
        row["duplicate"]   = c.duplicate;
        row["scroll"]      = c.scroll;
        row["vendorPrice"] = c.vendorPrice;
        row["junk"]        = c.junk;
        row["name"]        = c.name;
        table.add(row);
    }

    return table;
}

// { lowest, lowestIsMine, listings, botListings, mine, sales7d, median, historyCount, vendorPrice }
sol::table GetBotAuctionMarket(uint32 charId, uint16 itemId, bool stack)
{
    TracyZoneScoped;

    const auto m          = botutils::GetBotAuctionMarket(charId, itemId, stack);
    auto       table      = lua.create_table();
    table["lowest"]       = m.lowest;
    table["lowestIsMine"] = m.lowestIsMine;
    table["listings"]     = m.listings;
    table["stocked"]      = m.stocked;
    table["botListings"]  = m.botListings;
    table["mine"]         = m.mine;
    table["sales7d"]      = m.sales7d;
    table["median"]       = m.median;
    table["historyCount"] = m.historyCount;
    table["seedMedian"]   = m.seedMedian;
    table["vendorPrice"]  = m.vendorPrice;
    return table;
}

// { { itemId, stack, price, listedAt, name }, ... }
sol::table GetBotAuctionListings(uint32 charId)
{
    TracyZoneScoped;

    auto table = lua.create_table();
    for (const auto& l : botutils::GetBotAuctionListings(charId))
    {
        auto row        = lua.create_table();
        row["itemId"]   = l.itemId;
        row["stack"]    = l.stack;
        row["price"]    = l.price;
        row["listedAt"] = l.listedAt;
        row["name"]     = l.name;
        table.add(row);
    }

    return table;
}

bool ListBotAuctionItem(uint32 charId, uint8 location, uint8 slot, uint32 price, bool stack)
{
    TracyZoneScoped;

    return botutils::ListBotAuctionItem(charId, location, slot, price, stack);
}

bool CancelBotAuction(uint32 charId, uint16 itemId, bool stack, uint32 price)
{
    TracyZoneScoped;

    return botutils::CancelBotAuction(charId, itemId, stack, price);
}

// { { itemId, price, gain, name }, ... } best gain first
sol::table FindBotAuctionUpgrades(uint32 charId, uint32 maxPrice)
{
    TracyZoneScoped;

    auto table = lua.create_table();
    for (const auto& u : botutils::FindBotAuctionUpgrades(charId, maxPrice))
    {
        auto row      = lua.create_table();
        row["itemId"] = u.itemId;
        row["price"]  = u.price;
        row["gain"]   = u.gain;
        row["name"]   = u.name;
        table.add(row);
    }

    return table;
}

uint32 BuyBotAuctionItem(uint32 charId, uint16 itemId, bool stack, uint32 maxPrice)
{
    TracyZoneScoped;

    return botutils::BuyBotAuctionItem(charId, itemId, stack, maxPrice);
}

// { gil, sold = { { itemId, price }, ... }, returned = { itemId, ... } }
// ---- the augmented bazaar (botutils, botauction.cpp) ----

// Lists an augmented piece; returns the listing id (0 = not listed).
auto ListBazaarItem(uint32 charId, uint8 location, uint8 slot, uint32 price, sol::optional<bool> junk) -> uint32
{
    TracyZoneScoped;
    return botutils::ListBazaarItem(charId, location, slot, price, junk.value_or(false));
}

// { { id, seller, sellerName, sellerBot, itemId, finder, price, listedAt, junk }, ... }
auto GetBazaarListings(sol::optional<uint16> itemId, sol::optional<uint32> limit) -> sol::table
{
    TracyZoneScoped;
    auto out = lua.create_table();
    for (const auto& l : botutils::GetBazaarListings(itemId.value_or(0), limit.value_or(200)))
    {
        auto row          = lua.create_table();
        row["id"]         = l.id;
        row["seller"]     = l.seller;
        row["sellerName"] = l.sellerName;
        row["sellerBot"]  = l.sellerBot;
        row["itemId"]     = l.itemId;
        row["finder"]     = l.finder;
        row["price"]      = l.price;
        row["listedAt"]   = l.listedAt;
        row["junk"]       = l.junk;
        out.add(row);
    }
    return out;
}

auto BuyBazaarItem(uint32 charId, uint32 listingId, uint32 maxPrice) -> uint32
{
    TracyZoneScoped;
    return botutils::BuyBazaarItem(charId, listingId, maxPrice);
}

// status: 2 withdrawn, 3 expired.
auto CloseBazaarListing(uint32 listingId, uint8 status) -> bool
{
    TracyZoneScoped;
    return botutils::CloseBazaarListing(listingId, status);
}

auto EvaluateBotBazaarItem(uint32 charId, uint32 listingId) -> float
{
    TracyZoneScoped;
    return botutils::EvaluateBotBazaarItem(charId, listingId);
}

// { { location, slot, itemId, level, worn, planned, inSet, tag, finder }, ... }
auto GetBotAugmentedItems(uint32 charId) -> sol::table
{
    TracyZoneScoped;
    auto out = lua.create_table();
    for (const auto& it : botutils::GetBotAugmentedItems(charId))
    {
        auto row        = lua.create_table();
        row["location"] = it.location;
        row["slot"]     = it.slot;
        row["itemId"]   = it.itemId;
        row["level"]    = it.level;
        row["worn"]     = it.worn;
        row["planned"]  = it.planned;
        row["inSet"]    = it.inSet;
        row["tag"]      = it.tag;
        row["finder"]   = it.finder;
        row["jobs"]     = it.jobs;
        row["rare"]     = it.rare;
        row["ex"]       = it.ex;
        row["augCount"] = it.augCount;
        row["augTotal"] = it.augTotal;
        auto augs = lua.create_table();
        for (const auto& [augId, value] : it.augments)
        {
            auto a     = lua.create_table();
            a["id"]    = augId;
            a["value"] = value;
            augs.add(a);
        }
        row["augments"] = augs;
        out.add(row);
    }
    return out;
}

// { wanters, sold, avgPrice, listed } - see botutils::GetBazaarDemand.
auto GetBazaarDemand(uint16 itemId) -> sol::table
{
    TracyZoneScoped;
    const auto d   = botutils::GetBazaarDemand(itemId);
    auto       out = lua.create_table();
    out["wanters"]  = d.wanters;
    out["sold"]     = d.sold;
    out["avgPrice"] = d.avgPrice;
    out["listed"]   = d.listed;
    return out;
}

sol::table CollectBotDeliveries(uint32 charId)
{
    TracyZoneScoped;

    const auto result = botutils::CollectBotDeliveries(charId);
    auto       table  = lua.create_table();
    auto       sold   = lua.create_table();
    auto       back   = lua.create_table();
    for (const auto& [itemId, price] : result.sold)
    {
        auto row      = lua.create_table();
        row["itemId"] = itemId;
        row["price"]  = price;
        sold.add(row);
    }

    for (const auto itemId : result.returned)
    {
        back.add(itemId);
    }

    table["gil"]      = result.gil;
    table["sold"]     = sold;
    table["returned"] = back;
    return table;
}

uint32 GetBotAuctionPurse(uint32 charId)
{
    TracyZoneScoped;

    return botutils::GetBotAuctionPurse(charId);
}

uint32 AddBotAuctionPurse(uint32 charId, int32 delta, uint32 cap)
{
    TracyZoneScoped;

    return botutils::AddBotAuctionPurse(charId, delta, cap);
}

// { [itemId] = { fails, lastFail }, ... }
sol::table GetBotAuctionFails(uint32 charId)
{
    TracyZoneScoped;

    auto table = lua.create_table();
    for (const auto& f : botutils::GetBotAuctionFails(charId))
    {
        auto row        = lua.create_table();
        row["fails"]    = f.fails;
        row["lastFail"] = f.lastFail;
        table[f.itemId] = row;
    }

    return table;
}

void NoteBotAuctionFail(uint32 charId, uint16 itemId)
{
    TracyZoneScoped;

    botutils::NoteBotAuctionFail(charId, itemId);
}

void ClearBotAuctionFail(uint32 charId, uint16 itemId)
{
    TracyZoneScoped;

    botutils::ClearBotAuctionFail(charId, itemId);
}

// Items the clear-out never treats as junk (worldbots_gear.lua: artifact
// gear, job-unlock gifts, Monk belts).
void SetBotProtectedItems(sol::table itemIds)
{
    std::vector<uint16> ids;
    for (const auto& [_, value] : itemIds)
    {
        if (value.get_type() == sol::type::number)
        {
            ids.push_back(value.as<uint16>());
        }
    }

    botutils::SetBotProtectedItems(ids);
}

void ReleaseBotKeptItem(uint32 charId, uint16 itemId)
{
    TracyZoneScoped;

    botutils::ReleaseBotKeptItem(charId, itemId);
}

// Its sponsor changed its item tags or gear sets - see botutils::ForgetBotSponsorPrefs.
void ForgetBotSponsorPrefs(uint32 charId)
{
    TracyZoneScoped;

    botutils::ForgetBotSponsorPrefs(charId);
}

// { single, stacks, manualSingle, manualStacks, allow, commonDrop, source }
sol::table GetBotAuctionStartPrice(uint16 itemId)
{
    TracyZoneScoped;

    const auto p          = botutils::GetBotAuctionStartPrice(itemId);
    auto       table      = lua.create_table();
    table["single"]       = p.single;
    table["stacks"]       = p.stacks;
    table["manualSingle"] = p.manualSingle;
    table["manualStacks"] = p.manualStacks;
    table["allow"]        = p.allow;
    table["commonDrop"]   = p.commonDrop;
    table["source"]       = p.source;
    return table;
}

void SetBotAuctionPrice(uint16 itemId, uint32 single, uint32 stacks, bool allow)
{
    TracyZoneScoped;

    botutils::SetBotAuctionPrice(itemId, single, stacks, allow);
}

void ClearBotAuctionPrice(uint16 itemId)
{
    TracyZoneScoped;

    botutils::ClearBotAuctionPrice(itemId);
}

// { { itemId, slot } }: gear it can give its linkshell's bank (botinventory.h).
sol::table GetBotSurplusGear(uint32 charId)
{
    TracyZoneScoped;
    auto table = lua.create_table();
    for (const auto& [itemId, slot] : botutils::GetBotSurplusGear(charId))
    {
        table.add(lua.create_table_with("itemId", itemId, "slot", slot));
    }
    return table;
}

uint32 GetBotSellableValue(uint32 charId)
{
    TracyZoneScoped;

    return botutils::GetBotSellableValue(charId);
}

sol::table SellBotItems(uint32 charId)
{
    TracyZoneScoped;

    const auto result = botutils::SellBotItems(charId);

    auto table    = lua.create_table();
    table["sold"] = result.sold;
    table["gil"]  = result.gil;

    return table;
}

// wsId (optional): a specific weapon skill; otherwise the best one known.
uint16 UseBotWeaponSkill(uint32 charId, sol::optional<uint16> wsId)
{
    TracyZoneScoped;

    return botutils::UseBotWeaponSkill(charId, wsId.value_or(0));
}

sol::table GetBotAbilities(uint32 charId)
{
    TracyZoneScoped;

    auto table = lua.create_table();
    for (const auto& ability : botutils::GetBotAbilities(charId))
    {
        auto row       = lua.create_table();
        row["id"]      = ability.id;
        row["ready"]   = ability.ready;
        row["onEnemy"] = ability.onEnemy;
        table.add(row);
    }

    return table;
}

bool UseBotAbility(uint32 charId, uint16 abilityId, sol::optional<uint32> targetId)
{
    TracyZoneScoped;

    return botutils::UseBotAbility(charId, abilityId, targetId.value_or(0));
}

// { { id, skillLevel, properties = { p1, p2, p3 } }, ... } - see botutils::GetBotWeaponSkills.
sol::table GetBotWeaponSkills(uint32 charId)
{
    TracyZoneScoped;

    auto table = lua.create_table();
    for (const auto& ws : botutils::GetBotWeaponSkills(charId))
    {
        auto row          = lua.create_table();
        row["id"]         = ws.id;
        row["skillLevel"] = ws.skillLevel;
        row["name"]       = ws.name;
        row["properties"] = lua.create_table_with(1, ws.properties[0], 2, ws.properties[1], 3, ws.properties[2]);
        table.add(row);
    }

    return table;
}

// { closed, tier, element, properties = {...}, ageMs, remainingMs, burstElements = {...} }
// or nil - see botutils::GetBotTargetSkillchain.
sol::object GetBotTargetSkillchain(uint32 charId)
{
    TracyZoneScoped;

    const auto window = botutils::GetBotTargetSkillchain(charId);
    if (!window)
    {
        return sol::lua_nil;
    }

    auto table           = lua.create_table();
    table["closed"]      = window->closed;
    table["tier"]        = window->tier;
    table["element"]     = window->element;
    table["properties"]  = lua.create_table_with(1, window->properties[0], 2, window->properties[1], 3, window->properties[2]);
    table["ageMs"]       = window->ageMs;
    table["remainingMs"] = window->remainingMs;

    auto burst = lua.create_table();
    for (const auto element : window->burstElements)
    {
        burst.add(element);
    }

    table["burstElements"] = burst;
    return table;
}

// { element, tier } wsId would close into on the bot's target now ({0, 0} = none).
sol::table PredictBotSkillchain(uint32 charId, uint16 wsId)
{
    TracyZoneScoped;

    const auto [element, tier] = botutils::PredictBotSkillchain(charId, wsId);
    return lua.create_table_with("element", element, "tier", tier);
}

// { element, tier } closerWs makes after openerWs ({0, 0} = none).
sol::table SkillchainBetween(uint16 openerWs, uint16 closerWs)
{
    TracyZoneScoped;

    const auto [element, tier] = botutils::SkillchainBetween(openerWs, closerWs);
    return lua.create_table_with("element", element, "tier", tier);
}

// { { id, mpCost, skill, group, onEnemy, ready, element }, ... } - see botutils::GetBotSpells.
sol::table GetBotSpells(uint32 charId)
{
    TracyZoneScoped;

    auto table = lua.create_table();
    for (const auto& spell : botutils::GetBotSpells(charId))
    {
        auto row       = lua.create_table();
        row["id"]      = spell.id;
        row["mpCost"]  = spell.mpCost;
        row["skill"]   = spell.skill;
        row["group"]   = spell.group;
        row["onEnemy"] = spell.onEnemy;
        row["ready"]   = spell.ready;
        row["element"] = spell.element;
        row["name"]    = spell.name;
        table.add(row);
    }

    return table;
}

// 0 cast, 1 not ready, 2 no MP, 3 no/out-of-range target, 4 invalid - see botutils::BotCastResult.
// targetId (optional): a party member to cast on.
// targetIds = { charId, ... } - see botutils::SetBotSongTargets. {} clears.
void SetBotSongTargets(uint32 charId, uint16 spellId, sol::table targetIds)
{
    TracyZoneScoped;

    std::vector<uint32> ids;
    for (const auto& [_, value] : targetIds)
    {
        if (value.is<uint32>())
        {
            ids.push_back(value.as<uint32>());
        }
    }

    botutils::SetBotSongTargets(charId, spellId, ids);
}

// targetIds = { charId, ... } - see botutils::SetBotAbilityTargets. {} clears.
void SetBotAbilityTargets(uint32 charId, uint16 abilityId, sol::table targetIds)
{
    TracyZoneScoped;

    std::vector<uint32> ids;
    for (const auto& [_, value] : targetIds)
    {
        if (value.is<uint32>())
        {
            ids.push_back(value.as<uint32>());
        }
    }

    botutils::SetBotAbilityTargets(charId, abilityId, ids);
}

uint8 CastBotSpell(uint32 charId, uint16 spellId, sol::optional<uint32> targetId)
{
    TracyZoneScoped;

    return static_cast<uint8>(botutils::CastBotSpell(charId, spellId, targetId.value_or(0)));
}

void SetBotCombatRange(uint32 charId, float yalms)
{
    TracyZoneScoped;

    botutils::SetBotCombatRange(charId, yalms);
}

void SetBotTrickAttack(uint32 charId, uint32 allyId, uint32 seconds)
{
    TracyZoneScoped;

    botutils::SetBotTrickAttack(charId, allyId, seconds);
}

// GetMobHate(mobId, charId): { mine, top, topId } - this character's enmity
// on the mob (CE + VE) and the highest on its list, and whose that is - for a
// damage dealer to ease off before it takes hate from the tank
// (worldbots_strategy.lua). nil if the mob isn't found.
sol::object GetMobHate(uint32 mobId, uint32 charId)
{
    TracyZoneScoped;

    auto* PMob = dynamic_cast<CMobEntity*>(zoneutils::GetEntity(mobId, TYPE_MOB));
    if (PMob == nullptr || PMob->PEnmityContainer == nullptr)
    {
        return sol::lua_nil;
    }

    int32  mine = 0, top = 0;
    uint32 topId = 0;
    for (const auto& [id, entry] : *PMob->PEnmityContainer->GetEnmityList())
    {
        const int32 hate = entry.CE + entry.VE;
        if (id == charId)
        {
            mine = hate;
        }
        if (hate > top)
        {
            top   = hate;
            topId = id;
        }
    }

    auto t     = lua.create_table();
    t["mine"]  = mine;
    t["top"]   = top;
    t["topId"] = topId;
    return t;
}

// SetBotFlank(charId, seconds[, angleDegrees]): 180 (behind) unless given.
void SetBotFlank(uint32 charId, uint32 seconds, sol::optional<float> angleDegrees)
{
    TracyZoneScoped;

    botutils::SetBotFlank(charId, seconds, angleDegrees.value_or(180.0f));
}

bool IsBotCasting(uint32 charId)
{
    TracyZoneScoped;

    return botutils::IsBotCasting(charId);
}

// { { mobId, x, y, z, distance, sight, sound, trueDetection, sightRange, soundRange }, ... }
// nearest first - see botutils::ScanBotThreats.
sol::table ScanBotThreats(uint32 charId, float radius, sol::optional<uint8> partySize)
{
    TracyZoneScoped;

    auto table = lua.create_table();
    for (const auto& threat : botutils::ScanBotThreats(charId, radius, partySize.value_or(1)))
    {
        auto row             = lua.create_table();
        row["mobId"]         = threat.mobId;
        row["x"]             = threat.pos.x;
        row["y"]             = threat.pos.y;
        row["z"]             = threat.pos.z;
        row["distance"]      = threat.distance;
        row["sight"]         = threat.sight;
        row["sound"]         = threat.sound;
        row["trueDetection"] = threat.trueDetection;
        row["sightRange"]    = threat.sightRange;
        row["soundRange"]    = threat.soundRange;
        table.add(row);
    }

    return table;
}

// ScanBotThreats plus prey: every mob around that would aggro the bot, with
// { ..., prey, links, nm } - see botutils::ScanBotDangers.
sol::table ScanBotDangers(uint32 charId, float radius, sol::optional<uint8> partySize, sol::optional<uint32> excludeId)
{
    TracyZoneScoped;

    auto table = lua.create_table();
    for (const auto& danger : botutils::ScanBotDangers(charId, radius, partySize.value_or(1), excludeId.value_or(0)))
    {
        auto row             = lua.create_table();
        row["mobId"]         = danger.mobId;
        row["x"]             = danger.pos.x;
        row["y"]             = danger.pos.y;
        row["z"]             = danger.pos.z;
        row["distance"]      = danger.distance;
        row["sight"]         = danger.sight;
        row["sound"]         = danger.sound;
        row["trueDetection"] = danger.trueDetection;
        row["sightRange"]    = danger.sightRange;
        row["soundRange"]    = danger.soundRange;
        row["prey"]          = danger.prey;
        row["links"]         = danger.links;
        row["nm"]            = danger.nm;
        table.add(row);
    }

    return table;
}

bool UseBotItem(uint32 charId, uint16 itemId)
{
    TracyZoneScoped;

    return botutils::UseBotItem(charId, itemId);
}

bool BotHasItem(uint32 charId, uint16 itemId)
{
    TracyZoneScoped;

    return botutils::BotHasItem(charId, itemId);
}

void StopBot(uint32 charId)
{
    TracyZoneScoped;

    botutils::StopBot(charId);
}

// { charId, ... } nearest first.
sol::table GetRealPlayersNearBot(uint32 charId, float radius)
{
    TracyZoneScoped;

    auto table = lua.create_table();
    for (const auto id : botutils::GetRealPlayersNearBot(charId, radius))
    {
        table.add(id);
    }

    return table;
}

uint32 CountRealPlayersNear(uint16 zoneId, float x, float y, float z, float radius)
{
    TracyZoneScoped;

    position_t pos{};
    pos.x = x;
    pos.y = y;
    pos.z = z;
    return botutils::CountRealPlayersNear(zoneId, pos, radius);
}

void SetBotAway(uint32 charId, bool away)
{
    TracyZoneScoped;

    botutils::SetBotAway(charId, away);
}

// Ends a bot's play session (see botutils::LogOffBot). The entity is gone
// afterwards - don't touch it.
void LogOffBot(uint32 charId, uint32 offlineSec, const std::string& where)
{
    TracyZoneScoped;

    botutils::LogOffBot(charId, offlineSec, where);
}

// May this bot end its play session now, given the online population
// (see botutils::ReserveBotLogOff)? A yes holds its place until it logs off.
void SetBotSleep(uint32 charId, uint32 until)
{
    botutils::SetBotSleep(charId, until);
}

void WakeBot(uint32 charId)
{
    botutils::WakeBot(charId);
}

uint32 GetBotSleep(uint32 charId)
{
    return botutils::GetBotSleep(charId);
}

bool ReserveBotLogOff(uint32 charId)
{
    TracyZoneScoped;

    return botutils::ReserveBotLogOff(charId);
}

// { target, online, leaving, standby, resting, early, floor } - for !worldbot population.
sol::table GetBotPopulation()
{
    TracyZoneScoped;

    const auto population = botutils::GetBotPopulation();
    auto       result     = lua.create_table();
    result["target"]      = population.target;
    result["online"]      = population.online;
    result["leaving"]     = population.leaving;
    result["standby"]     = population.standby;
    result["resting"]     = population.resting;
    result["early"]       = population.early;
    result["floor"]       = population.floor;
    return result;
}

// emote: xi.emote id; targetId (optional): who at; textToo (optional, default true).
bool BotEmote(uint32 charId, uint8 emote, sol::optional<uint32> targetId, sol::optional<bool> textToo)
{
    TracyZoneScoped;

    return botutils::BotEmote(charId, emote, targetId.value_or(0), textToo.value_or(true));
}

// sets = { [name] = { mods = { [xi.mod id] = weight, ... }, weaponDps = weight }, ... };
// weaponSet = the set whose weights pick the weapons. See botutils::PlanBotGear.
uint8 PlanBotGear(uint32 charId, sol::table sets, std::string const& weaponSet)
{
    TracyZoneScoped;

    std::vector<std::pair<std::string, botutils::BotGearWeights>> parsed;
    for (const auto& [key, value] : sets)
    {
        if (!key.is<std::string>() || !value.is<sol::table>())
        {
            continue;
        }

        botutils::BotGearWeights weights;
        sol::table               def = value.as<sol::table>();
        weights.weaponDps            = def.get_or("weaponDps", 0.0f);
        weights.dpsPerPercent        = def.get_or("dpsPerPercent", 0.0f);
        weights.sparse               = def.get_or("sparse", false);
        weights.hpAtHitCap           = def.get_or("hpAtHitCap", 0.0f);

        if (sol::optional<sol::table> mods = def["mods"])
        {
            for (const auto& [mod, weight] : *mods)
            {
                if (mod.is<uint16>() && weight.is<float>())
                {
                    weights.mods[mod.as<uint16>()] = weight.as<float>();
                }
            }
        }

        parsed.emplace_back(key.as<std::string>(), std::move(weights));
    }

    return botutils::PlanBotGear(charId, parsed, weaponSet);
}

sol::table GetBotGearSetItems(uint32 charId, std::string const& name)
{
    auto table = lua.create_table();
    for (const auto& [slot, itemId] : botutils::GetBotGearSetItems(charId, name))
    {
        table[slot] = itemId;
    }
    return table;
}

uint8 EquipBotGearSet(uint32 charId, std::string const& name)
{
    TracyZoneScoped;

    return botutils::EquipBotGearSet(charId, name);
}

// { mainJob, subJob, subjobUnlocked, levels = { [job] = level }, unlocked = { [job] = bool } },
// or nil if charId isn't a live bot. See botutils::GetBotJobInfo.
sol::object GetBotJobInfo(uint32 charId)
{
    TracyZoneScoped;

    const auto info = botutils::GetBotJobInfo(charId);
    if (!info)
    {
        return sol::lua_nil;
    }

    auto table              = lua.create_table();
    table["mainJob"]        = info->mainJob;
    table["subJob"]         = info->subJob;
    table["subjobUnlocked"] = info->subjobUnlocked;

    auto levels   = lua.create_table();
    auto unlocked = lua.create_table();
    for (uint8 job = 1; job < MAX_JOBTYPE && job < info->levels.size(); ++job)
    {
        levels[job]   = info->levels[job];
        unlocked[job] = info->unlocked[job];
    }

    table["levels"]   = levels;
    table["unlocked"] = unlocked;
    return table;
}

bool UnlockBotJob(uint32 charId, uint8 job)
{
    TracyZoneScoped;

    return botutils::UnlockBotJob(charId, job);
}

// { points, limit, merits = { { id, category, count, upgrade, next, jobs, value,
// categoryUsed, categoryMax }, ... } }, or nil. See botutils::GetBotMerits.
sol::object GetBotMerits(uint32 charId)
{
    TracyZoneScoped;

    const auto info = botutils::GetBotMerits(charId);
    if (!info)
    {
        return sol::lua_nil;
    }

    auto table      = lua.create_table();
    table["points"] = info->points;
    table["limit"]  = info->limit;

    auto merits = lua.create_table();
    for (const auto& m : info->merits)
    {
        auto row            = lua.create_table();
        row["id"]           = m.id;
        row["category"]     = m.category;
        row["count"]        = m.count;
        row["upgrade"]      = m.upgrade;
        row["next"]         = m.next;
        row["jobs"]         = m.jobs;
        row["value"]        = m.value;
        row["categoryUsed"] = m.categoryUsed;
        row["categoryMax"]  = m.categoryMax;
        merits.add(row);
    }

    table["merits"] = merits;
    return table;
}

bool RaiseBotMerit(uint32 charId, uint16 meritId)
{
    TracyZoneScoped;

    return botutils::RaiseBotMerit(charId, meritId);
}

// { slots, points, learned = { { id, level, points, set }, ... } }, or nil.
// See botutils::GetBotBlueSpells.
sol::object GetBotBlueSpells(uint32 charId)
{
    TracyZoneScoped;

    const auto info = botutils::GetBotBlueSpells(charId);
    if (!info)
    {
        return sol::lua_nil;
    }

    auto table      = lua.create_table();
    table["slots"]  = info->slots;
    table["points"] = info->points;

    auto learned = lua.create_table();
    for (const auto& s : info->learned)
    {
        auto row      = lua.create_table();
        row["id"]     = s.id;
        row["level"]  = s.level;
        row["points"] = s.points;
        row["set"]    = s.set;
        learned.add(row);
    }

    table["learned"] = learned;
    return table;
}

// spellIds = { id, ... } best first. See botutils::SetBotBlueSpells.
uint8 SetBotBlueSpells(uint32 charId, sol::table spellIds)
{
    TracyZoneScoped;

    std::vector<uint16> ids;
    for (const auto& [_, value] : spellIds)
    {
        if (value.is<uint16>())
        {
            ids.push_back(value.as<uint16>());
        }
    }

    return botutils::SetBotBlueSpells(charId, ids);
}

bool ChangeBotJobs(uint32 charId, uint8 mainJob, uint8 subJob)
{
    TracyZoneScoped;

    return botutils::ChangeBotJobs(charId, mainJob, subJob);
}

uint8 GetBotCareerJob(uint32 charId)
{
    TracyZoneScoped;

    return botutils::GetBotCareerJob(charId);
}

// memberIds = { charId, ... } - see botutils::FormBotParty. Returns how many joined.
uint8 FormBotParty(uint32 leaderId, sol::table memberIds)
{
    TracyZoneScoped;

    std::vector<uint32> ids;
    for (const auto& [_, value] : memberIds)
    {
        if (value.is<uint32>())
        {
            ids.push_back(value.as<uint32>());
        }
    }

    return botutils::FormBotParty(leaderId, ids);
}

void LeaveBotParty(uint32 charId)
{
    TracyZoneScoped;

    botutils::LeaveBotParty(charId);
}

// otherLeaderIds = { charId, ... }: leaders of parties to join leaderId's as
// an alliance - see botutils::FormBotAlliance. Returns how many joined.
uint8 FormBotAlliance(uint32 leaderId, sol::table otherLeaderIds)
{
    TracyZoneScoped;

    std::vector<uint32> ids;
    for (const auto& [_, value] : otherLeaderIds)
    {
        if (value.is<uint32>())
        {
            ids.push_back(value.as<uint32>());
        }
    }

    return botutils::FormBotAlliance(leaderId, ids);
}

// Which key (item id) would let it walk to (x, y, z) in toZone - 0 when it
// can already or no key would (botutils::GetBotDoorKeyNeeded).
uint16 GetBotDoorKeyNeeded(uint32 charId, uint16 toZone, float x, float y, float z)
{
    TracyZoneScoped;

    position_t spot{};
    spot.x = x;
    spot.y = y;
    spot.z = z;
    return botutils::GetBotDoorKeyNeeded(charId, static_cast<xi::ZoneId>(toZone), spot);
}

void LeaveBotAlliance(uint32 charId)
{
    TracyZoneScoped;

    botutils::LeaveBotAlliance(charId);
}

// { leaderId, ... } of its alliance's parties, the alliance leader first ({} = none).
auto GetBotAlliance(uint32 charId) -> sol::table
{
    TracyZoneScoped;

    auto out = lua.create_table();
    for (const auto id : botutils::GetBotAlliance(charId))
    {
        out.add(id);
    }

    return out;
}

// { { charId, isBot, isLeader, mainJob, subJob, level, hpp, mpp, tp, zoneId, x, y, z,
//     dead, engaged, targetId }, ... }, or nil if not in a party. See botutils::GetBotParty.
sol::object GetBotParty(uint32 charId)
{
    TracyZoneScoped;

    const auto party = botutils::GetBotParty(charId);
    if (!party)
    {
        return sol::lua_nil;
    }

    auto table = lua.create_table();
    for (const auto& member : *party)
    {
        auto row        = lua.create_table();
        row["charId"]   = member.charId;
        row["isBot"]    = member.isBot;
        row["isLeader"] = member.isLeader;
        row["mainJob"]  = member.mainJob;
        row["subJob"]   = member.subJob;
        row["level"]    = member.level;
        row["hpp"]      = member.hpp;
        row["mpp"]      = member.mpp;
        row["tp"]       = member.tp;
        row["zoneId"]   = member.zoneId;
        row["x"]        = member.pos.x;
        row["y"]        = member.pos.y;
        row["z"]        = member.pos.z;
        row["dead"]     = member.dead;
        row["engaged"]  = member.engaged;
        row["targetId"] = member.targetId;
        table.add(row);
    }

    return table;
}

// NMs worth camping for this bot, best upgrade first - see botutils::GetBotNMTargets.
sol::table GetBotNMTargets(uint32 charId, uint8 maxHops)
{
    TracyZoneScoped;

    auto table = lua.create_table();
    for (const auto& nm : botutils::GetBotNMTargets(charId, maxHops))
    {
        auto row            = lua.create_table();
        row["mobId"]        = nm.mobId;
        row["name"]         = nm.name;
        row["zoneId"]       = nm.zoneId;
        row["hops"]         = nm.hops;
        row["minLevel"]     = nm.minLevel;
        row["maxLevel"]     = nm.maxLevel;
        row["con"]          = nm.con;
        row["lottery"]      = nm.lottery;
        row["windowed"]     = nm.windowed;
        row["scripted"]     = nm.scripted;
        row["spawned"]      = nm.spawned;
        row["claimed"]      = nm.claimed;
        row["respawnSec"]   = nm.respawnSec;
        row["x"]            = nm.pos.x;
        row["y"]            = nm.pos.y;
        row["z"]            = nm.pos.z;
        row["bestGain"]     = nm.bestGain;
        row["bestItemId"]   = nm.bestItemId;
        row["bestItemName"] = nm.bestItemName;
        table.add(row);
    }

    return table;
}

// One chosen NM (a sponsor's campaign) - see botutils::GetBotNMTarget. nil if
// it isn't an NM or the bot can't get there.
sol::object GetBotNMTarget(uint32 charId, uint32 mobId, sol::optional<sol::table> via)
{
    TracyZoneScoped;

    // (via: zones it can warp into - worldbots_nm.lua passes the Sky's Ru'Aun
    // Gardens to bots its story lets in)
    std::vector<uint16> viaZones;
    if (via)
    {
        for (const auto& [_, value] : *via)
        {
            if (value.is<uint16>())
            {
                viaZones.push_back(value.as<uint16>());
            }
        }
    }

    const auto nm = botutils::GetBotNMTarget(charId, mobId, viaZones);
    if (!nm)
    {
        return sol::lua_nil;
    }

    auto row          = lua.create_table();
    row["mobId"]      = nm->mobId;
    row["name"]       = nm->name;
    row["zoneId"]     = nm->zoneId;
    row["hops"]       = nm->hops;
    row["minLevel"]   = nm->minLevel;
    row["maxLevel"]   = nm->maxLevel;
    row["con"]        = nm->con;
    row["lottery"]    = nm->lottery;
    row["windowed"]   = nm->windowed;
    row["scripted"]   = nm->scripted;
    row["spawned"]    = nm->spawned;
    row["claimed"]    = nm->claimed;
    row["respawnSec"] = nm->respawnSec;
    row["x"]          = nm->pos.x;
    row["y"]          = nm->pos.y;
    row["z"]          = nm->pos.z;

    auto ids = lua.create_table();
    for (const auto id : nm->ids)
    {
        ids.add(id);
    }

    row["ids"] = ids;
    return row;
}

// NMs up near the bot with a drop it doesn't own - see botutils::GetBotNearbyNMs.
sol::table GetBotNearbyNMs(uint32 charId, float radius)
{
    TracyZoneScoped;

    auto table = lua.create_table();
    for (const auto& nm : botutils::GetBotNearbyNMs(charId, radius))
    {
        auto row         = lua.create_table();
        row["mobId"]     = nm.mobId;
        row["name"]      = nm.name;
        row["con"]       = nm.con;
        row["distance"]  = nm.distance;
        row["x"]         = nm.pos.x;
        row["y"]         = nm.pos.y;
        row["z"]         = nm.pos.z;
        row["prizeId"]   = nm.prizeItemId;
        row["prizeName"] = nm.prizeName;
        table.add(row);
    }

    return table;
}

// { found, alive, claimed, ours, x, y, z, distance } - see botutils::GetBotMobStatus.
sol::table GetBotMobStatus(uint32 charId, uint32 mobId)
{
    TracyZoneScoped;

    const auto s = botutils::GetBotMobStatus(charId, mobId);
    auto       t = lua.create_table();
    t["found"]    = s.found;
    t["alive"]    = s.alive;
    t["claimed"]  = s.claimed;
    t["ours"]     = s.ours;
    t["x"]        = s.pos.x;
    t["y"]        = s.pos.y;
    t["z"]        = s.pos.z;
    t["distance"] = s.distance;
    return t;
}

bool IsRealPlayerNearMob(uint32 mobId, uint16 zoneId, float radius)
{
    TracyZoneScoped;

    return botutils::IsRealPlayerNearMob(mobId, zoneId, radius);
}

// { { npcId, x, y, z, mobKeys = {...}, itemKeys = {...} }, ... } - see botutils::GetBotForcedPops.
sol::table GetBotForcedPops(uint16 zoneId)
{
    TracyZoneScoped;

    auto table = lua.create_table();
    for (const auto& pop : botutils::GetBotForcedPops(zoneId))
    {
        auto row  = lua.create_table();
        row["npcId"] = pop.npcId;
        row["x"]     = pop.pos.x;
        row["y"]     = pop.pos.y;
        row["z"]     = pop.pos.z;

        auto mobs = lua.create_table();
        for (const auto& key : pop.mobKeys)
        {
            mobs.add(key);
        }

        auto items = lua.create_table();
        for (const auto& key : pop.itemKeys)
        {
            items.add(key);
        }

        row["mobKeys"]  = mobs;
        row["itemKeys"] = items;
        table.add(row);
    }

    return table;
}

bool TradeBotItemToNpc(uint32 charId, uint32 npcId, uint16 itemId, uint32 quantity)
{
    TracyZoneScoped;

    return botutils::TradeBotItemToNpc(charId, npcId, itemId, quantity);
}

// kind: 1 zone, 2 route, 3 camp, 4 NM - see botutils::BotMemoryKind.
// { deaths, successes, exp, lastDeathTs, lastSuccessTs, deathLevel }
sol::table GetBotMemory(uint32 charId, uint8 kind, uint32 ref)
{
    TracyZoneScoped;

    const auto m = botutils::GetBotMemory(charId, static_cast<botutils::BotMemoryKind>(kind), ref);
    auto       t = lua.create_table();
    t["deaths"]        = m.deaths;
    t["successes"]     = m.successes;
    t["exp"]           = m.exp;
    t["lastDeathTs"]   = m.lastDeathTs;
    t["lastSuccessTs"] = m.lastSuccessTs;
    t["deathLevel"]    = m.deathLevel;
    return t;
}

// ---- Storylines (botstory.h, scripts/globals/worldbots_story.lua) ------------

auto RememberBotStory(uint32 charId, uint8 kind, uint32 ref, std::string const& tag, float delta) -> float
{
    TracyZoneScoped;
    return botutils::RememberBotStory(charId, kind, ref, tag, delta, 0);
}

auto GetBotStoryMemories(uint32 charId, uint8 kind, uint32 ref) -> sol::table
{
    TracyZoneScoped;
    auto out = lua.create_table();
    for (const auto& m : botutils::GetBotStoryMemories(charId, kind, ref))
    {
        out.add(lua.create_table_with("kind", m.kind, "ref", m.ref, "tag", m.tag, "weight", m.weight, "ts", m.ts));
    }
    return out;
}

auto GetBotStoryRememberedBy(uint8 kind, uint32 ref, std::string const& tag) -> sol::table
{
    TracyZoneScoped;
    auto out = lua.create_table();
    for (const auto& [charId, weight] : botutils::GetBotStoryRememberedBy(kind, ref, tag))
    {
        out.add(lua.create_table_with("charId", charId, "weight", weight));
    }
    return out;
}

void DecayBotStoryMemories(float factor, float minWeight)
{
    TracyZoneScoped;
    botutils::DecayBotStoryMemories(factor, minWeight);
}

void SetBotDesire(uint32 charId, std::string const& kind, std::string const& target, float strength)
{
    TracyZoneScoped;
    botutils::SetBotDesire(charId, kind, target, strength);
}

auto GetBotDesires(uint32 charId) -> sol::table
{
    TracyZoneScoped;
    auto out = lua.create_table();
    for (const auto& d : botutils::GetBotDesires(charId))
    {
        out.add(lua.create_table_with("kind", d.kind, "target", d.target, "strength", d.strength, "since", d.since));
    }
    return out;
}

auto StartBotThread(std::string const& kind, uint32 owner, std::string const& cast, std::string const& stage, std::string const& title, std::string const& data) -> uint32
{
    TracyZoneScoped;
    return botutils::StartBotThread(kind, owner, cast, stage, title, data);
}

void UpdateBotThread(uint32 id, std::string const& stage, std::string const& title, std::string const& data, uint32 ended, std::string const& outcome)
{
    TracyZoneScoped;
    botutils::UpdateBotThread(id, stage, title, data, ended, outcome);
}

auto GetBotThreads(uint32 charId, bool openOnly, uint16 limit) -> sol::table
{
    TracyZoneScoped;
    auto out = lua.create_table();
    for (const auto& t : botutils::GetBotThreads(charId, openOnly, limit))
    {
        auto row       = lua.create_table();
        row["id"]      = t.id;
        row["kind"]    = t.kind;
        row["owner"]   = t.owner;
        row["cast"]    = t.cast;
        row["stage"]   = t.stage;
        row["title"]   = t.title;
        row["data"]    = t.data;
        row["started"] = t.started;
        row["updated"] = t.updated;
        row["ended"]   = t.ended;
        row["outcome"] = t.outcome;
        out.add(row);
    }
    return out;
}

void RecordBotDeath(uint32 charId, uint8 kind, uint32 ref, uint8 level)
{
    TracyZoneScoped;

    if (kind >= 1 && kind <= 4)
    {
        botutils::RecordBotDeath(charId, static_cast<botutils::BotMemoryKind>(kind), ref, level);
    }
}

void RecordBotSuccess(uint32 charId, uint8 kind, uint32 ref, uint32 exp)
{
    TracyZoneScoped;

    if (kind >= 1 && kind <= 4)
    {
        botutils::RecordBotSuccess(charId, static_cast<botutils::BotMemoryKind>(kind), ref, exp);
    }
}

// { { npcId, x, y, z }, ... } - general shops in a zone (botutils::GetBotShops).
sol::table GetBotShops(uint16 zoneId)
{
    TracyZoneScoped;

    auto table = lua.create_table();
    for (const auto& shop : botutils::GetBotShops(zoneId))
    {
        table.add(lua.create_table_with("npcId", shop.npcId, "x", shop.pos.x, "y", shop.pos.y, "z", shop.pos.z));
    }

    return table;
}

// { { index, itemId, price, name }, ... } - what the vendor sells (botutils::BrowseBotShop).
sol::table BrowseBotShop(uint32 charId, uint32 npcId)
{
    TracyZoneScoped;

    auto table = lua.create_table();
    for (const auto& item : botutils::BrowseBotShop(charId, npcId))
    {
        table.add(lua.create_table_with("index", item.index, "itemId", item.itemId, "price", item.price, "name", item.name));
    }

    return table;
}

bool BuyBotShopItem(uint32 charId, uint8 index, uint32 quantity)
{
    TracyZoneScoped;

    return botutils::BuyBotShopItem(charId, index, quantity);
}

// { weapon, armour, score } 0..1 each - how up to date its gear is for its
// level (botutils::GetBotGearReadiness).
sol::table GetBotGearReadiness(uint32 charId)
{
    TracyZoneScoped;

    const auto readiness = botutils::GetBotGearReadiness(charId);
    auto       result    = lua.create_table();
    result["weapon"]     = readiness.weapon;
    result["armour"]     = readiness.armour;
    result["score"]      = readiness.score;
    return result;
}

bool IsBotHandToHandFavoured(uint32 charId)
{
    return botutils::IsBotHandToHandFavoured(charId);
}

// [1..8] = { skillId, level, rank, cap } - Woodworking .. Cooking (botutils::GetBotCraftSkills).
sol::table GetBotCraftSkills(uint32 charId)
{
    auto       table  = lua.create_table();
    const auto skills = botutils::GetBotCraftSkills(charId);
    for (uint8 i = 0; i < botutils::kCraftCount; ++i)
    {
        auto row       = lua.create_table();
        row["skillId"] = 49 + i;
        row["level"]   = skills[i].level;
        row["rank"]    = skills[i].rank;
        row["cap"]     = skills[i].cap;
        table[i + 1]   = row;
    }
    return table;
}

namespace
{
auto recipeTable(const botutils::BotRecipe& recipe) -> sol::table
{
    auto row         = lua.create_table();
    row["id"]        = recipe.id;
    row["crystal"]   = recipe.crystal;
    row["result"]    = recipe.result;
    row["resultQty"] = recipe.resultQty;
    auto levels      = lua.create_table();
    for (uint8 i = 0; i < botutils::kCraftCount; ++i)
    {
        levels[i + 1] = recipe.levels[i];
    }
    row["levels"]     = levels;
    auto ingredients  = lua.create_table();
    for (const auto& [itemId, qty] : recipe.ingredients)
    {
        ingredients[itemId] = qty;
    }
    row["ingredients"] = ingredients;
    return row;
}
} // namespace

// Recipes of craft (1 = Woodworking .. 8 = Cooking) between two levels:
// { id, crystal, result, resultQty, levels = {[1..8]}, ingredients = {[itemId] = qty} }.
sol::table FindBotRecipes(uint8 craft, uint8 minLevel, uint8 maxLevel)
{
    auto table = lua.create_table();
    if (craft >= 1)
    {
        for (const auto* recipe : botutils::FindBotRecipes(craft - 1, minLevel, maxLevel))
        {
            table.add(recipeTable(*recipe));
        }
    }
    return table;
}

bool StartBotSynth(uint32 charId, uint32 recipeId)
{
    return botutils::StartBotSynth(charId, recipeId);
}

bool IsBotSynthing(uint32 charId)
{
    return botutils::IsBotSynthing(charId);
}

// { [itemId] = quantity } outside its inventory - carried bags, plus home
// storage when home is true (botutils::GetBotStoredCounts).
sol::table GetBotStoredCounts(uint32 charId, sol::object home)
{
    auto table = lua.create_table();
    for (const auto& [itemId, quantity] : botutils::GetBotStoredCounts(charId, home.is<bool>() && home.as<bool>()))
    {
        table[itemId] = quantity;
    }
    return table;
}

// want = { [itemId] = quantity }; home: at its Mog House (botutils::RetrieveBotItems).
uint32 RetrieveBotItems(uint32 charId, sol::table want, sol::object home)
{
    std::unordered_map<uint16, uint32> parsed;
    for (const auto& [key, value] : want)
    {
        if (key.is<uint16>() && value.is<uint32>())
        {
            parsed[key.as<uint16>()] = value.as<uint32>();
        }
    }
    return botutils::RetrieveBotItems(charId, parsed, home.is<bool>() && home.as<bool>());
}

// How many of the item make a stack (1 = it doesn't stack).
uint32 GetItemStackSize(uint16 itemId)
{
    const auto* PItem = xi::items::lookup(itemId);
    return PItem != nullptr ? std::max<uint32>(1, PItem->getStackSize()) : 1;
}

// { [mainCraftSkillId] = bots, [99] = not crafters, [0] = all bots }.
sol::table GetBotCraftCounts()
{
    auto table = lua.create_table();
    for (const auto& [key, count] : botutils::GetBotCraftCounts())
    {
        table[key] = count;
    }
    return table;
}

// { rangedId, ammoId, ammoCount, needsAmmo, canShoot } - see botutils::GetBotRanged.
sol::table GetBotRanged(uint32 charId)
{
    const auto r     = botutils::GetBotRanged(charId);
    auto       table = lua.create_table();
    table["rangedId"]  = r.rangedId;
    table["ammoId"]    = r.ammoId;
    table["ammoCount"] = r.ammoCount;
    table["needsAmmo"] = r.needsAmmo;
    table["canShoot"]  = r.canShoot;
    return table;
}

void SetBotShieldFirst(uint32 charId, bool on)
{
    TracyZoneScoped;
    botutils::SetBotShieldFirst(charId, on);
}

void SetBotDualWieldFocus(uint32 charId, bool on)
{
    botutils::SetBotDualWieldFocus(charId, on);
}

bool IsBotAmmoFor(uint32 charId, uint16 itemId)
{
    return botutils::IsBotAmmoFor(charId, itemId);
}

// { [itemId] = quantity } in its inventory.
sol::table GetBotInventoryCounts(uint32 charId)
{
    auto table = lua.create_table();
    for (const auto& [itemId, quantity] : botutils::GetBotInventoryCounts(charId))
    {
        table[itemId] = quantity;
    }
    return table;
}

// mobId optional: 0 / nil = its battle target.
bool UseBotRangedAttack(uint32 charId, sol::object mobId)
{
    return botutils::UseBotRangedAttack(charId, mobId.is<uint32>() ? mobId.as<uint32>() : 0);
}

bool BotNeedsJobWeapon(uint32 charId)
{
    return botutils::BotNeedsJobWeapon(charId);
}

float GetBotWeaponScore(uint32 charId, uint16 itemId)
{
    return botutils::GetBotWeaponScore(charId, itemId);
}

// botutils::RetrieveBotJobWeapon. insideMogHouse: it's at its Mog House.
bool RetrieveBotJobWeapon(uint32 charId, sol::object insideMogHouse)
{
    return botutils::RetrieveBotJobWeapon(charId, insideMogHouse.is<bool>() && insideMogHouse.as<bool>());
}

float EvaluateBotGearItem(uint32 charId, uint16 itemId)
{
    TracyZoneScoped;

    return botutils::EvaluateBotGearItem(charId, itemId);
}

bool IsUsefulBotScroll(uint32 charId, uint16 itemId)
{
    TracyZoneScoped;

    return botutils::IsUsefulBotScroll(charId, itemId);
}

// { inviterId, inviterIsBot } for a pending party invite, or nil.
sol::object GetBotPendingInvite(uint32 charId)
{
    TracyZoneScoped;

    const auto invite = botutils::GetBotPendingInvite(charId);
    if (invite.inviterId == 0)
    {
        return sol::lua_nil;
    }

    return lua.create_table_with("inviterId", invite.inviterId, "inviterIsBot", invite.inviterIsBot);
}

bool AnswerBotInvite(uint32 charId, bool accept)
{
    TracyZoneScoped;

    return botutils::AnswerBotInvite(charId, accept);
}

// Bot linkshells as real ones, worn in the Linkshell 1 slot (worldbots_linkshell.lua).
uint32 CreateBotLinkshell(uint32 leaderId, std::string const& name, uint16 color)
{
    TracyZoneScoped;
    return botutils::CreateBotLinkshell(leaderId, name, color);
}

// The same, in a chosen linkshell slot (1 or 2): endgame shells in 1, social
// ones in 2 (worldbots_linkshell.lua).
uint32 CreateBotLinkshellIn(uint32 leaderId, std::string const& name, uint16 color, uint8 lsNum)
{
    TracyZoneScoped;
    return botutils::CreateBotLinkshell(leaderId, name, color, lsNum == 2 ? 2 : 1);
}

bool EnsureBotLinkpearlIn(uint32 charId, uint32 lsid, uint8 lsNum)
{
    TracyZoneScoped;
    return botutils::EnsureBotLinkpearl(charId, lsid, lsNum == 2 ? 2 : 1);
}

bool EnsureBotLinkpearl(uint32 charId, uint32 lsid)
{
    TracyZoneScoped;
    return botutils::EnsureBotLinkpearl(charId, lsid);
}

void RemoveBotLinkshellItems(uint32 charId, uint32 lsid)
{
    TracyZoneScoped;
    botutils::RemoveBotLinkshellItems(charId, lsid);
}

void BreakBotLinkshell(uint32 lsid)
{
    TracyZoneScoped;
    botutils::BreakBotLinkshell(lsid);
}

void SetBotLevelSync(uint32 charId, uint8 level)
{
    TracyZoneScoped;

    botutils::SetBotLevelSync(charId, level);
}

uint8 GetBotTrueLevel(uint32 charId)
{
    TracyZoneScoped;

    return botutils::GetBotTrueLevel(charId);
}

void SetBotSeekingParty(uint32 charId, bool seeking, sol::optional<std::string> comment)
{
    TracyZoneScoped;

    botutils::SetBotSeekingParty(charId, seeking, comment.value_or(""));
}

// level 1-3 (milestone/notable/detail), category, event key, message, and an
// optional flat table of facts (strings, numbers, booleans) stored as JSON.
// See botutils::LogBotEvent.
void LogBotEvent(uint32 charId, uint8 level, std::string const& category, std::string const& event, std::string const& message, sol::optional<sol::table> data)
{
    TracyZoneScoped;

    const auto logLevel = static_cast<botutils::BotLogLevel>(std::clamp<uint8>(level, 1, 3));
    if (!botutils::BotLogEnabled(logLevel))
    {
        return;
    }

    std::string json = "{";
    if (data)
    {
        bool first = true;
        for (const auto& [key, value] : *data)
        {
            if (!key.is<std::string>())
            {
                continue;
            }

            std::string encoded;
            if (value.get_type() == sol::type::number)
            {
                const double number = value.as<double>();
                encoded             = number == static_cast<double>(static_cast<int64>(number)) ? std::to_string(static_cast<int64>(number)) : fmt::format("{}", number);
            }
            else if (value.get_type() == sol::type::boolean)
            {
                encoded = value.as<bool>() ? "true" : "false";
            }
            else if (value.get_type() == sol::type::string)
            {
                encoded = "\"" + botutils::JsonEscape(value.as<std::string>()) + "\"";
            }
            else
            {
                continue;
            }

            json += fmt::format("{}\"{}\":{}", first ? "" : ",", botutils::JsonEscape(key.as<std::string>()), encoded);
            first = false;
        }
    }

    json += "}";
    botutils::LogBotEvent(charId, logLevel, category, event, message, json);
}

// { kills, exp } since the last call - see botutils::TakeBotHuntProgress.
sol::table GetBotHuntTotal(uint32 charId)
{
    const auto total = botutils::GetBotHuntTotal(charId);
    auto       table = lua.create_table();
    table["kills"]   = total.kills;
    table["exp"]     = total.exp;
    return table;
}

sol::table TakeBotHuntProgress(uint32 charId)
{
    TracyZoneScoped;

    const auto progress = botutils::TakeBotHuntProgress(charId);
    return lua.create_table_with("kills", progress.kills, "exp", progress.exp);
}

// A zone's name as a person writes it ("Valkurm Dunes"), or its id as text.
std::string GetBotZoneName(uint16 zoneId)
{
    TracyZoneScoped;

    auto* PZone = zoneutils::GetZone(static_cast<xi::ZoneId>(zoneId));
    return PZone ? botutils::HumanName(PZone->getName()) : std::to_string(zoneId);
}

// The bot's most recent log lines (newest first): { { ts, message }, ... }.
sol::table GetBotLog(uint32 charId, sol::optional<uint16> limit)
{
    TracyZoneScoped;

    botutils::FlushBotLog(); // include anything still queued

    auto table = lua.create_table();
    const auto rset = db::preparedStmt("SELECT ts, message FROM world_bot_log WHERE charid = ? ORDER BY id DESC LIMIT ?", charId,
                                       static_cast<uint32>(std::clamp<uint16>(limit.value_or(10), 1, 50)));
    FOR_DB_MULTIPLE_RESULTS(rset)
    {
        auto row       = lua.create_table();
        row["ts"]      = rset->get<uint32>("ts");
        row["message"] = rset->get<std::string>("message");
        table.add(row);
    }

    return table;
}

void SetBotCareerJob(uint32 charId, uint8 job)
{
    TracyZoneScoped;

    if (botutils::IsBotCharacter(charId))
    {
        botutils::SetBotCareerJob(charId, job);
    }
}

sol::table GetBotVendors(uint16 zoneId)
{
    TracyZoneScoped;

    auto table = lua.create_table();
    for (const auto& pos : botutils::GetBotVendors(zoneId))
    {
        auto row = lua.create_table();
        row["x"] = pos.x;
        row["y"] = pos.y;
        row["z"] = pos.z;
        table.add(row);
    }

    return table;
}

sol::table GetBotSocialSpots(uint16 zoneId)
{
    TracyZoneScoped;

    auto table = lua.create_table();
    for (const auto& spot : botutils::GetBotSocialSpots(static_cast<xi::ZoneId>(zoneId)))
    {
        auto row    = lua.create_table();
        row["kind"] = spot.kind;
        row["x"]    = spot.pos.x;
        row["y"]    = spot.pos.y;
        row["z"]    = spot.pos.z;
        table.add(row);
    }

    return table;
}

void WalkBotTo(uint32 charId, float x, float y, float z)
{
    TracyZoneScoped;

    botutils::WalkBotTo(charId, x, y, z);
}

void SaveBotPosition(uint32 charId)
{
    TracyZoneScoped;

    botutils::SaveBotPosition(charId);
}

// activity: 0 unknown, 1 active (holds its zone awake), 2 resting (zone may
// sleep until wakeAt, a Unix timestamp; 0 = no wake-up). See botutils.h.
void SetBotActivity(uint32 charId, uint8 activity, uint32 wakeAt)
{
    TracyZoneScoped;

    if (activity > static_cast<uint8>(botutils::BotActivity::Urgent))
    {
        ShowWarning("SetBotActivity: unknown activity %u for charid %u", activity, charId);
        return;
    }

    botutils::SetBotActivity(charId, static_cast<botutils::BotActivity>(activity), wakeAt);
}

// Zones holding bots, from the last awake-zone update:
// { { zoneId, demand, bots, held, players }, ... }
sol::table GetBotAwakeZones()
{
    TracyZoneScoped;

    auto result = lua.create_table();
    for (const auto& info : botutils::GetBotAwakeZones())
    {
        auto entry       = lua.create_table();
        entry["zoneId"]  = info.zoneId;
        entry["demand"]  = info.demand;
        entry["bots"]    = info.bots;
        entry["held"]    = info.held;
        entry["players"] = info.players;
        result.add(entry);
    }

    return result;
}

CBaseEntity* TeleportBotCharacter(uint32 charId, uint16 zoneId, float x, float y, float z, uint8 rotation)
{
    TracyZoneScoped;

    return botutils::TeleportBotCharacter(charId, static_cast<xi::ZoneId>(zoneId), x, y, z, rotation);
}

/************************************************************************
 *                                                                       *
 *  Indicates if a player has a valid account sessions                   *
 *                                                                       *
 ************************************************************************/

bool PlayerHasValidSession(uint32 playerId)
{
    TracyZoneScoped;

    const auto rset = db::preparedStmt("SELECT 1 FROM accounts_sessions WHERE charid = ? LIMIT 1", playerId);
    if (rset && rset->rowsCount())
    {
        return true;
    }

    return false;
}

/************************************************************************
 *                                                                       *
 *  Send a player to jail if they are offline                            *
 *                                                                       *
 ************************************************************************/

void SendToJailOffline(uint32 playerId, int8 cellId, float posX, float posY, float posZ, uint8 rot)
{
    TracyZoneScoped;

    charutils::PersistCharVar(playerId, "inJail", cellId);
    db::preparedStmt("UPDATE chars SET pos_x = ?, pos_y = ?, pos_z = ?, pos_rot = ?, pos_zone = ?, moghouse = 0 WHERE charid = ?",
                     posX,
                     posY,
                     posZ,
                     rot,
                     xi::ZoneId::MordionGaol,
                     playerId);
}

void DrawIn(CLuaBaseEntity* PLuaBaseEntity, const sol::table& table, float offset, float degrees)
{
    TracyZoneScoped;

    if (auto* PBattleEntity = dynamic_cast<CBattleEntity*>(PLuaBaseEntity->GetBaseEntity()))
    {
        position_t pos;
        pos.x        = table.get<float>("x");
        pos.y        = table.get<float>("y");
        pos.z        = table.get<float>("z");
        pos.rotation = table.get<uint8>("rot");
        battleutils::DrawIn(PBattleEntity, pos, offset, degrees);
    }
}

/************************************************************************
 *                                                                       *
 *  Load the value of the TextID variable of the specified zone          *
 *                                                                       *
 ************************************************************************/

auto GetTextIDVariable(const xi::ZoneId ZoneID, const char* variable) -> int32
{
    TracyZoneScoped;

    return lua["zones"][static_cast<uint16>(ZoneID)]["text"][variable].get_or(0);
}

/************************************************************************
 *                                                                       *
 *  Check if an something is restricted in Settings.lua                  *
 *  ENABLE_ is subject to RESTRICT_BY_EXPANSION                          *
 *  ALLOW_ is NOT subject to RESTRICT_BY_EXPANSION                       *
 *                                                                       *
 ************************************************************************/

auto IsContentEnabled(const std::string& contentTag) -> bool
{
    TracyZoneScoped;

    if (contentTag.empty())
    {
        return true;
    }

    std::string contentVariable("ENABLE_");
    contentVariable.append(contentTag);

    bool contentEnabled            = settings::get<bool>(fmt::format("main.{}", contentVariable));
    bool contentRestrictionEnabled = settings::get<bool>("main.RESTRICT_CONTENT");
    if (!contentEnabled && contentRestrictionEnabled)
    {
        return false;
    }

    return true;
}

// Use the uppercased enum slug as ENABLE_ suffix
auto IsContentEnabled(const xi::Content content) -> bool
{
    if (content == xi::Content::None)
    {
        return true;
    }

    return IsContentEnabled(to_upper(std::string{ xi::data::EnumTraits<xi::Content>::toName(content) }));
}

void OnZoneInitialize(const xi::ZoneId ZoneID)
{
    TracyZoneScoped;

    CZone* PZone = zoneutils::GetZone(ZoneID);

    if (PZone == nullptr)
    {
        ShowWarning("Skipping init for disabled zone %d.", ZoneID);
        return;
    }

    auto name     = PZone->getName();
    auto filename = fmt::format("./scripts/zones/{}/Zone.lua", name);

    ShowTraceFmt("luautils::OnZoneInitialize: {}", name);

    LoadLuaObjectFromFile(filename);

    auto onInitialize = lua["xi"]["zones"][name]["Zone"]["onInitialize"];
    if (!onInitialize.valid())
    {
        return;
    }

    auto result = onInitialize(PZone);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onInitialize: %s", err.what());
    }
}

void OnZoneTick(CZone* PZone)
{
    TracyZoneScoped;

    auto name     = PZone->getName();
    auto filename = fmt::format("./scripts/zones/{}/Zone.lua", name);

    ShowTraceFmt("luautils::OnZoneTick: {}", name);

    auto onZoneTick = getCachedFileFunction(filename, "onZoneTick");
    if (!onZoneTick.valid())
    {
        return;
    }

    auto result = onZoneTick(PZone);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onZoneTick: %s", err.what());
    }
}

// A bot's quest or mission changed (see botutils::OnBotQuestOrMission):
// xi.worldbots.log.progress names it and logs it.
void OnWorldBotProgress(CCharEntity* PChar, const std::string& event, uint8 logId, uint16 id)
{
    TracyZoneScoped;

    auto progress = lua["xi"]["worldbots"]["log"]["progress"];
    if (!progress.valid())
    {
        return;
    }

    auto result = progress(CLuaBaseEntity(PChar), event, logId, id);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::OnWorldBotProgress: %s", err.what());
    }
}

void OnWorldBotsZoneTick(CZone* PZone)
{
    TracyZoneScoped;

    auto onZoneTick = lua["xi"]["worldbots"]["onZoneTick"];
    if (!onZoneTick.valid())
    {
        return;
    }

    // clang-format off
    auto bots = lua.create_table();
    PZone->GetZoneEntities()->ForEachChar([&](CCharEntity* PChar)
    {
        if (botutils::IsBotEntity(PChar))
        {
            bots.add(CLuaBaseEntity(PChar));
        }
    });
    // clang-format on

    auto result = onZoneTick(PZone, bots);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::OnWorldBotsZoneTick: %s", err.what());
    }

    // Bots that zoned or logged off during the tick: freed now it's over
    // (MapSessionContainer::reapDetachedBots - Lua had their objects till now).
    bots = sol::lua_nil;
    if (g_PMapEngine != nullptr)
    {
        g_PMapEngine->networking().sessions().reapDetachedBots();
    }
}

void OnGameIn(CCharEntity* PChar, bool zoning)
{
    TracyZoneScoped;

    ShowTraceFmt("luautils::OnGameIn: {}", PChar->getName());

    callGlobal<void>("xi.player.onGameIn", PChar, PChar->GetPlayTime(false) == 0s, zoning);
}

void OnZoneIn(CCharEntity* PChar)
{
    TracyZoneScoped;

    CZone* destinationZone = zoneutils::GetZone(PChar->getZone());
    if (!destinationZone)
    {
        if (!PChar->inMogHouse())
        {
            ShowWarning("Attempt to Zone In player to invalid/disabled zone %d.", PChar->getZone());
        }
        return;
    }

    PChar->m_isPCHidden = false;

    CZone*      prevZone    = zoneutils::GetZone(PChar->loc.prevzone);
    std::string prevZoneStr = "Unknown";
    if (prevZone)
    {
        prevZoneStr = prevZone->getName();
    }

    auto name     = destinationZone->getName();
    auto filename = fmt::format("./scripts/zones/{}/Zone.lua", name);

    ShowTraceFmt("luautils::OnZoneIn: {}: {} -> {}", PChar->getName(), prevZoneStr, name);

    auto onZoneInFramework = lua["InteractionGlobal"]["onZoneIn"];
    auto onZoneIn          = getCachedFileFunction(filename, "onZoneIn");

    auto result = onZoneInFramework(PChar, PChar->loc.prevzone, onZoneIn);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onZoneIn: %s", err.what());
        ReportErrorToPlayer(PChar, err.what());
        return;
    }

    if (result.get_type() == sol::type::table)
    {
        auto resultTable = result.get<sol::table>();

        PChar->currentEvent->eventId    = resultTable.get_or(1, -1);
        PChar->currentEvent->textTable  = resultTable.get_or(2, -1);
        PChar->currentEvent->eventFlags = resultTable.get_or(3, 0);
    }
    else if (result.get_type() == sol::type::number)
    {
        PChar->currentEvent->eventId = result.get<int32>();
    }

    // On zone-in events
    if (PChar->currentEvent->eventId >= 0)
    {
        PChar->currentEvent->type = CUTSCENE;
        PChar->m_isPCHidden       = true;
        PChar->setLocked(true);
    }
}

void AfterZoneIn(CBaseEntity* PChar)
{
    TracyZoneScoped;

    auto name     = PChar->loc.zone->getName();
    auto filename = fmt::format("./scripts/zones/{}/Zone.lua", name);

    ShowTraceFmt("luautils::AfterZoneIn: {} ({})", PChar->getName(), name);

    auto afterZoneInFramework = lua["InteractionGlobal"]["afterZoneIn"];
    auto afterZoneIn          = getCachedFileFunction(filename, "afterZoneIn");

    auto result = afterZoneInFramework(PChar, afterZoneIn);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::afterZoneIn: %s", err.what());
        ReportErrorToPlayer(PChar, err.what());
    }
}

void OnZoneOut(CCharEntity* PChar)
{
    TracyZoneScoped;

    auto name     = PChar->loc.zone->getName();
    auto filename = fmt::format("./scripts/zones/{}/Zone.lua", name);

    ShowTraceFmt("luautils::OnZoneOut: {} ({})", PChar->getName(), name);

    auto onZoneOutFramework = lua["InteractionGlobal"]["onZoneOut"];
    auto onZoneOut          = getCachedFileFunction(filename, "onZoneOut");

    auto result = onZoneOutFramework(PChar, onZoneOut);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onZoneOut: %s", err.what());
        ReportErrorToPlayer(PChar, err.what());
        return;
    }
}

void OnTriggerAreaEnter(CCharEntity* PChar, const std::unique_ptr<ITriggerArea>& PTriggerArea)
{
    TracyZoneScoped;

    std::string filename;
    if (PChar->PInstance)
    {
        filename =
            std::string("./scripts/zones/") + PChar->loc.zone->getName() + "/instances/" + PChar->PInstance->GetName() + ".lua";
    }
    else
    {
        filename = std::string("./scripts/zones/") + PChar->loc.zone->getName() + "/Zone.lua";
    }

    // player may be entering because of an earlier event (event that changes position)
    // these should probably not call another event from onTriggerAreaEnter (use onEventFinish instead)
    if (!PChar->isInEvent())
    {
        PChar->eventPreparation->scriptFile = filename;
    }

    auto name = PChar->loc.zone->getName();

    sol::function onTriggerAreaEnter;
    if (PChar->PInstance)
    {
        auto instance_name = PChar->PInstance->GetName();
        onTriggerAreaEnter = lua["xi"]["zones"][name]["instances"][instance_name]["onTriggerAreaEnter"];
    }
    else
    {
        onTriggerAreaEnter = lua["xi"]["zones"][name]["Zone"]["onTriggerAreaEnter"];
    }

    auto onTriggerAreaEnterFramework = lua["InteractionGlobal"]["onTriggerAreaEnter"];
    auto result                      = onTriggerAreaEnterFramework(PChar, PTriggerArea.get(), PChar->PInstance, onTriggerAreaEnter);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onTriggerAreaEnter: %s", err.what());
        ReportErrorToPlayer(PChar, err.what());
    }
}

void OnTriggerAreaLeave(CCharEntity* PChar, const std::unique_ptr<ITriggerArea>& PTriggerArea)
{
    TracyZoneScoped;

    std::string filename;
    if (PChar->PInstance)
    {
        filename =
            std::string("scripts/zones/") + PChar->loc.zone->getName() + "/instances/" + PChar->PInstance->GetName() + ".lua";
    }
    else
    {
        filename = std::string("scripts/zones/") + PChar->loc.zone->getName() + "/Zone.lua";
    }

    // player may be leaving because of an earlier event (event that changes position)
    if (!PChar->isInEvent())
    {
        PChar->eventPreparation->scriptFile = filename;
    }

    auto name   = PChar->loc.zone->getName();
    auto zoneId = PChar->loc.zone->GetID();

    sol::function onTriggerAreaLeave;
    if (PChar->PInstance && zoneId == PChar->PInstance->GetZone()->GetID())
    {
        auto instance_name = PChar->PInstance->GetName();
        onTriggerAreaLeave = lua["xi"]["zones"][name]["instances"][instance_name]["onTriggerAreaLeave"];
    }
    else
    {
        onTriggerAreaLeave = lua["xi"]["zones"][name]["Zone"]["onTriggerAreaLeave"];
    }

    auto onTriggerAreaLeaveFramework = lua["InteractionGlobal"]["onTriggerAreaLeave"];
    auto result                      = onTriggerAreaLeaveFramework(PChar, PTriggerArea.get(), PChar->PInstance, onTriggerAreaLeave);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onTriggerAreaLeave: %s", err.what());
        ReportErrorToPlayer(PChar, err.what());
    }
}

int32 OnTrigger(CCharEntity* PChar, CBaseEntity* PNpc)
{
    TracyZoneScoped;

    LogWith({ "npc", { { "name", PNpc->getName() }, { "id", PNpc->id } } });

    // Clicking objects does nothing if the player is mid synthesis
    if (PChar->animation == xi::Animation::Synth)
    {
        return 0;
    }

    auto        zone = PChar->loc.zone->getName();
    auto        name = PNpc->getName();
    std::string pathFormat;
    switch (PNpc->objtype)
    {
        case TYPE_NPC:
            pathFormat = "./scripts/zones/{}/npcs/{}.lua";
            break;
        case TYPE_MOB:
            pathFormat = "./scripts/zones/{}/mobs/{}.lua";
            break;
        default:
            // Should never hit this
            ShowError("Invalid objtype for entity received.");
            return -1;
    }
    auto filename = fmt::format(fmt::runtime(pathFormat), zone, name);

    ShowTraceFmt("luautils::OnTrigger: {} ({}) -> {}", name, zone, PNpc->getName());

    PChar->eventPreparation->targetEntity = PNpc;
    PChar->eventPreparation->scriptFile   = filename;

    auto onTriggerFramework = lua["InteractionGlobal"]["onTrigger"];
    auto onTrigger          = getCachedFileFunction(filename, "onTrigger");

    auto result = onTriggerFramework(PChar, PNpc, onTrigger);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onTrigger: %s", err.what());
        ReportErrorToPlayer(PChar, err.what());
        return -1;
    }

    return result.get_type() == sol::type::number ? result.get<int32>() : 0;
}

int32 OnEventUpdate(CCharEntity* PChar, uint16 eventID, uint32 result)
{
    TracyZoneScoped;

    LogWith({ "event", { { "id", eventID }, { "type", "update" } } });

    ShowTraceFmt("luautils::OnEventUpdate: {} ({}), id: {}, result: {}",
                 PChar->getName(),
                 PChar->loc.zone->getName(),
                 eventID,
                 result);

    EventPrep* previousPrep = PChar->eventPreparation;
    PChar->eventPreparation = PChar->currentEvent;

    auto onEventUpdateFramework = lua["InteractionGlobal"]["onEventUpdate"];
    auto onEventUpdate          = LoadEventScript(PChar, "onEventUpdate");

    auto func_result = onEventUpdateFramework(PChar, eventID, result, PChar->currentEvent->targetEntity, onEventUpdate);

    PChar->eventPreparation = previousPrep;

    if (!func_result.valid())
    {
        sol::error err = func_result;
        ShowError("luautils::onEventUpdate: %s", err.what());
        ReportErrorToPlayer(PChar, err.what());
        return -1;
    }

    return func_result.get_type() == sol::type::number ? func_result.get<int32>() : 1;
}

int32 OnEventUpdate(CCharEntity* PChar, const std::string& updateString)
{
    TracyZoneScoped;

    ShowTraceFmt("luautils::OnEventUpdate: {} ({}), string: {}",
                 PChar->getName(),
                 PChar->loc.zone->getName(),
                 updateString);

    EventPrep* previousPrep = PChar->eventPreparation;
    PChar->eventPreparation = PChar->currentEvent;

    auto onEventUpdateFramework = lua["InteractionGlobal"]["onEventUpdate"];
    auto onEventUpdate          = LoadEventScript(PChar, "onEventUpdate");

    auto result = onEventUpdateFramework(PChar, PChar->currentEvent->eventId, updateString, PChar->currentEvent->targetEntity, onEventUpdate);

    PChar->eventPreparation = previousPrep;

    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onEventUpdate: %s", err.what());
        ReportErrorToPlayer(PChar, err.what());
        return -1;
    }

    return 0;
}

int32 OnEventFinish(CCharEntity* PChar, uint16 eventID, uint32 result)
{
    TracyZoneScoped;

    LogWith({ "event", { { "id", eventID }, { "type", "finish" } } });

    ShowTraceFmt("luautils::OnEventFinish: {} ({}), id: {}, result: {}",
                 PChar->getName(),
                 PChar->loc.zone->getName(),
                 eventID,
                 result);

    EventPrep* previousPrep = PChar->eventPreparation;
    PChar->eventPreparation = PChar->currentEvent;

    auto onEventFinishFramework = lua["InteractionGlobal"]["onEventFinish"];
    auto onEventFinish          = LoadEventScript(PChar, "onEventFinish");

    if (PChar->currentEvent->targetEntity)
    {
        if (PChar->currentEvent->targetEntity->objtype == TYPE_NPC)
        {
            PChar->currentEvent->targetEntity->SetLocalVar("pauseNPCPathing", 0);
        }
    }

    auto func_result = onEventFinishFramework(PChar, eventID, result, PChar->currentEvent->targetEntity, onEventFinish);

    // Restore eventPreparation before potentially bailing out of function due to errors
    PChar->eventPreparation = previousPrep;

    // a script that confirmed goods but never consumed them would keep the claim past the event
    if (auto* offer = PChar->activeTransaction<NpcTradeTransaction>())
    {
        ShowWarningFmt("luautils::OnEventFinish: {} left a trade open at the end of event {} in {}", PChar->getName(), eventID, PChar->loc.zone->getName());

        PChar->removeTransaction(offer);
        PChar->TradeContainer->Clean();
    }

    if (!func_result.valid())
    {
        sol::error err = func_result;
        ShowError("luautils::onEventFinish %s", err.what());
        ReportErrorToPlayer(PChar, err.what());
        return -1;
    }

    return 0;
}

void OnTrade(CCharEntity* PChar, CBaseEntity* PNpc)
{
    TracyZoneScoped;

    auto zone     = PChar->loc.zone->getName();
    auto name     = PNpc->getName();
    auto filename = fmt::format("./scripts/zones/{}/npcs/{}.lua", zone, name);

    ShowTrace("luautils::OnTrade: {} ({}) -> {}", PChar->getName(), zone, name);

    PChar->eventPreparation->targetEntity = PNpc;
    PChar->eventPreparation->scriptFile   = filename;

    auto onTradeFramework = lua["InteractionGlobal"]["onTrade"];
    auto onTrade          = getCachedFileFunction(filename, "onTrade");

    auto result = onTradeFramework(PChar, PNpc, CLuaTradeContainer(PChar->TradeContainer, PChar), onTrade);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onTrade: %s", err.what());
        ReportErrorToPlayer(PChar, err.what());
    }
}

void OnNpcSpawn(CBaseEntity* PNpc)
{
    TracyZoneScoped;

    if (PNpc == nullptr)
    {
        ShowError("luautils::onNpcSpawn: Npc not found!");
        return;
    }

    auto onSpawn = getEntityCachedFunction(PNpc, "onSpawn");
    if (!onSpawn.valid())
    {
        return;
    }

    auto result = onSpawn(PNpc);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onNpcSpawn: %s", err.what());
    }
}

// Used by mobs
void OnAdditionalEffect(CBattleEntity* PAttacker, CBattleEntity* PDefender, action_result_t* Action, int32 damage)
{
    TracyZoneScoped;

    sol::function onAdditionalEffect;
    if (PAttacker->objtype == TYPE_MOB)
    {
        auto zone          = PAttacker->loc.zone->getName();
        auto name          = PAttacker->getName();
        onAdditionalEffect = lua[sol::create_if_nil]["xi"]["zones"][zone]["mobs"][name]["onAdditionalEffect"];
    }
    else if (PAttacker->objtype == TYPE_PET && static_cast<CPetEntity*>(PAttacker)->getPetType() == PET_TYPE::AUTOMATON)
    {
        onAdditionalEffect = lua[sol::create_if_nil]["xi"]["pets"]["automaton"]["onAdditionalEffectAttack"];
    }

    if (!onAdditionalEffect.valid())
    {
        return;
    }

    auto result = onAdditionalEffect(PAttacker, PDefender, damage);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onAdditionalEffect: %s", err.what());
        return;
    }

    Action->additionalEffect = result.get_type(0) == sol::type::number ? result.get<ActionProcAddEffect>(0) : ActionProcAddEffect::None;
    Action->addEffectMessage = result.get_type(1) == sol::type::number ? result.get<MsgBasic>(1) : MsgBasic::None;
    Action->addEffectParam   = result.get_type(2) == sol::type::number ? result.get<int32>(2) : 0;
}

// Used by mobs
void OnSpikesDamage(CBattleEntity* PDefender, CBattleEntity* PAttacker, action_result_t* Action, int32 damage)
{
    TracyZoneScoped;

    auto zone = PDefender->loc.zone->getName();
    auto name = PDefender->getName();

    auto onSpikesDamage = lua["xi"]["zones"][zone]["mobs"][name]["onSpikesDamage"];
    if (!onSpikesDamage.valid())
    {
        return;
    }

    auto result = onSpikesDamage(PDefender, PAttacker, damage);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onSpikesDamage: %s", err.what());
        return;
    }

    Action->spikesEffect  = result.get_type(0) == sol::type::number ? result.get<ActionReactKind>(0) : ActionReactKind::None;
    Action->spikesMessage = result.get_type(1) == sol::type::number ? result.get<MsgBasic>(1) : MsgBasic::None;
    Action->spikesParam   = result.get_type(2) == sol::type::number ? result.get<int32>(2) : 0;
}

// Used by items
int32 additionalEffectAttack(CBattleEntity* PAttacker, CBattleEntity* PDefender, CItemWeapon* PItem, action_result_t* Action, int32 baseAttackDamage)
{
    TracyZoneScoped;

    sol::function additionalEffectAttack;
    if (PAttacker->objtype == TYPE_PC)
    {
        additionalEffectAttack = lua[sol::create_if_nil]["xi"]["additionalEffect"]["attack"];
    }

    if (!additionalEffectAttack.valid())
    {
        return -1;
    }

    auto result = additionalEffectAttack(PAttacker, PDefender, baseAttackDamage, PItem);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::additionalEffectAttack: %s", err.what());
        return -1;
    }

    Action->additionalEffect = result.get_type(0) == sol::type::number ? result.get<ActionProcAddEffect>(0) : ActionProcAddEffect::None;
    Action->addEffectMessage = result.get_type(1) == sol::type::number ? result.get<MsgBasic>(1) : MsgBasic::None;
    Action->addEffectParam   = result.get_type(2) == sol::type::number ? result.get<int32>(2) : 0;

    return 0;
}

// Scripted additional effects
int32 OnItemAdditionalEffect(CBattleEntity* PAttacker, CBattleEntity* PDefender, CItemWeapon* PItem, action_result_t* Action, int32 baseAttackDamage)
{
    TracyZoneScoped;

    std::string filename = fmt::format("./scripts/items/{}.lua", PItem->getName());

    sol::function onItemAdditionalEffect = getCachedFileFunction(filename, "onItemAdditionalEffect");
    if (!onItemAdditionalEffect.valid())
    {
        return -1;
    }

    auto result = onItemAdditionalEffect(PAttacker, PDefender, baseAttackDamage, PItem);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onItemAdditionalEffect: %s", err.what());
        ReportErrorToPlayer(PAttacker, err.what());
        return -1;
    }

    Action->additionalEffect = result.get_type(0) == sol::type::number ? result.get<ActionProcAddEffect>(0) : ActionProcAddEffect::None;
    Action->addEffectMessage = result.get_type(1) == sol::type::number ? result.get<MsgBasic>(1) : MsgBasic::None;
    Action->addEffectParam   = result.get_type(2) == sol::type::number ? result.get<int32>(2) : 0;

    return 0;
}

// NOTE: This is currently unused
// future use: migrating items to scripts\globals\additional_effects.lua
void additionalEffectSpikes(CBattleEntity* PDefender, CBattleEntity* PAttacker, CItemEquipment* PItem, action_result_t* Action, int32 baseAttackDamage)
{
    TracyZoneScoped;

    auto additionalEffectSpikes = lua["xi"]["additionalEffect"]["spikes"];
    if (!additionalEffectSpikes.valid())
    {
        return;
    }

    auto result = additionalEffectSpikes(PDefender, PAttacker, baseAttackDamage, PItem);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::additionalEffectSpikes: %s", err.what());
        return;
    }

    Action->spikesEffect  = result.get_type(0) == sol::type::number ? result.get<ActionReactKind>(0) : ActionReactKind::None;
    Action->spikesMessage = result.get_type(1) == sol::type::number ? result.get<MsgBasic>(1) : MsgBasic::None;
    Action->spikesParam   = result.get_type(2) == sol::type::number ? result.get<int32>(2) : 0;
}

void OnEffectGain(CBattleEntity* PEntity, CStatusEffect* PStatusEffect)
{
    TracyZoneScoped;

    sol::function onEffectGain = getEffectCachedFunction(PStatusEffect->GetName(), "onEffectGain");
    if (!onEffectGain.valid())
    {
        return;
    }

    auto result = onEffectGain(PEntity, PStatusEffect);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onEffectGain: %s", err.what());
        ReportErrorToPlayer(PEntity, err.what());
    }
}

void OnEffectTick(CBattleEntity* PEntity, CStatusEffect* PStatusEffect)
{
    TracyZoneScoped;

    sol::function onEffectTick = getEffectCachedFunction(PStatusEffect->GetName(), "onEffectTick");
    if (!onEffectTick.valid())
    {
        return;
    }

    auto result = onEffectTick(PEntity, PStatusEffect);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onEffectTick: %s", err.what());
        ReportErrorToPlayer(PEntity, err.what());
    }
}

void OnEffectLose(CBattleEntity* PEntity, CStatusEffect* PStatusEffect)
{
    TracyZoneScoped;

    sol::function onEffectLose = getEffectCachedFunction(PStatusEffect->GetName(), "onEffectLose");
    if (!onEffectLose.valid())
    {
        return;
    }

    auto result = onEffectLose(PEntity, PStatusEffect);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onEffectLose: %s", err.what());
        ReportErrorToPlayer(PEntity, err.what());
    }
}

void OnAttachmentEquip(CBattleEntity* PEntity, const CItemPuppet* attachment)
{
    TracyZoneScoped;

    auto name = attachment->getName();

    auto onEquip = lua["xi"]["actions"]["abilities"]["pets"]["attachments"][name]["onEquip"];
    if (!onEquip.valid())
    {
        return;
    }

    auto result = onEquip(PEntity, CLuaItemPuppet(attachment));
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onEquip: %s", err.what());
    }
}

void OnAttachmentUnequip(CBattleEntity* PEntity, const CItemPuppet* attachment)
{
    TracyZoneScoped;

    auto name = attachment->getName();

    auto onUnequip = lua["xi"]["actions"]["abilities"]["pets"]["attachments"][name]["onUnequip"];
    if (!onUnequip.valid())
    {
        return;
    }

    auto result = onUnequip(PEntity, CLuaItemPuppet(attachment));
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onUnequip: %s", err.what());
    }
}

void OnManeuverGain(CBattleEntity* PEntity, const CItemPuppet* attachment, uint8 maneuvers)
{
    TracyZoneScoped;

    auto name = attachment->getName();

    auto onManeuverGain = lua["xi"]["actions"]["abilities"]["pets"]["attachments"][name]["onManeuverGain"];
    if (!onManeuverGain.valid())
    {
        return;
    }

    auto result = onManeuverGain(PEntity, CLuaItemPuppet(attachment), maneuvers);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onManeuverGain: %s", err.what());
    }
}

void OnManeuverLose(CBattleEntity* PEntity, const CItemPuppet* attachment, uint8 maneuvers)
{
    TracyZoneScoped;

    auto name = attachment->getName();

    auto onManeuverLose = lua["xi"]["actions"]["abilities"]["pets"]["attachments"][name]["onManeuverLose"];
    if (!onManeuverLose.valid())
    {
        return;
    }

    auto result = onManeuverLose(PEntity, CLuaItemPuppet(attachment), maneuvers);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onManeuverLose: %s", err.what());
    }
}

void OnUpdateAttachment(CBattleEntity* PEntity, const CItemPuppet* attachment, uint8 maneuvers)
{
    TracyZoneScoped;

    auto name = attachment->getName();

    auto onUpdate = lua["xi"]["actions"]["abilities"]["pets"]["attachments"][name]["onUpdate"];
    if (!onUpdate.valid())
    {
        return;
    }

    auto result = onUpdate(PEntity, CLuaItemPuppet(attachment), maneuvers);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onUpdate: %s", err.what());
    }
}

// We check the possibility of using the item.
// If all is well, then return value - 0, in case of failure - error message number
auto OnItemCheck(CBaseEntity* PTarget, CItem* PItem, CBaseEntity* PCaster) -> std::tuple<int32, int32, int32>
{
    TracyZoneScoped;

    auto filename = fmt::format("./scripts/items/{}.lua", PItem->getName());

    sol::function onItemCheck = getCachedFileFunction(filename, "onItemCheck");
    if (!onItemCheck.valid())
    {
        return { 56, 0, 0 };
    }

    auto result = onItemCheck(PTarget, PItem, PCaster);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onItemCheck: %s", err.what());
        ReportErrorToPlayer(PTarget, err.what());
        return { 56, 0, 0 };
    }

    uint32 messageId = result.get_type(0) == sol::type::number ? result.get<int32>(0) : 0;
    uint32 param1    = result.get_type(1) == sol::type::number ? result.get<int32>(1) : 0;
    uint32 param2    = result.get_type(2) == sol::type::number ? result.get<int32>(2) : 0;

    return { messageId, param1, param2 };
}

// We use the subject. The return value is the message number or 0.
// It is also necessary to somehow pass the message parameter (for example,
// number of recovered MP)
int32 OnItemUse(CBaseEntity* PUser, CBaseEntity* PTarget, CItem* PItem, action_t& action)
{
    TracyZoneScoped;

    auto filename = fmt::format("./scripts/items/{}.lua", PItem->getName());

    sol::function onItemUse = getCachedFileFunction(filename, "onItemUse");
    if (!onItemUse.valid())
    {
        return 0;
    }

    // using an item removes invisible status effect
    // TODO: This is not always true! See #8673
    if (const auto* PChar = dynamic_cast<CCharEntity*>(PUser))
    {
        charutils::RemoveInvisible(PChar);
    }

    auto result = onItemUse(PTarget, PUser, PItem, action);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onItemUse: %s", err.what());
        ReportErrorToPlayer(PUser, err.what());
    }

    return result.get_type(0) == sol::type::number ? result.get<int32>(0) : 0;
}

// Trigger Code on an item when it has been dropped
void OnItemDrop(CBaseEntity* PUser, CItem* PItem, IsRecycleBin recycleBin)
{
    TracyZoneScoped;

    auto filename = fmt::format("./scripts/items/{}.lua", PItem->getName());

    sol::function onItemDrop = getCachedFileFunction(filename, "onItemDrop");
    if (!onItemDrop.valid())
    {
        return;
    }

    auto result = onItemDrop(PUser, PItem, static_cast<bool>(recycleBin));
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onItemDrop: %s", err.what());
        ReportErrorToPlayer(PUser, err.what());
    }
}

void OnItemEquip(CBaseEntity* PUser, CItem* PItem)
{
    TracyZoneScoped;

    auto filename = fmt::format("./scripts/items/{}.lua", PItem->getName());

    sol::function onItemEquip = getCachedFileFunction(filename, "onItemEquip");
    if (!onItemEquip.valid())
    {
        return;
    }

    auto result = onItemEquip(PUser, PItem);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onItemEquip: %s", err.what());
        ReportErrorToPlayer(PUser, err.what());
    }
}

void OnItemUnequip(CBaseEntity* PUser, CItem* PItem)
{
    TracyZoneScoped;

    auto filename = fmt::format("./scripts/items/{}.lua", PItem->getName());

    sol::function onItemUnequip = getCachedFileFunction(filename, "onItemUnequip");
    if (!onItemUnequip.valid())
    {
        return;
    }

    auto result = onItemUnequip(PUser, PItem);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onItemUnequip: %s", err.what());
        ReportErrorToPlayer(PUser, err.what());
    }
}

// Check for gear sets  (e.g Set: enhances haste effect)
void CheckForGearSet(CBaseEntity* PTarget)
{
    TracyZoneScoped;

    auto checkForGearSet = lua["xi"]["gear_sets"]["checkForGearSet"];
    if (!checkForGearSet.valid())
    {
        return;
    }

    auto result = checkForGearSet(PTarget);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::CheckForGearSet: %s", err.what());
        ReportErrorToPlayer(PTarget, err.what());
    }
}

int32 OnSpellCast(CBattleEntity* PCaster, CBattleEntity* PTarget, CSpell* PSpell)
{
    TracyZoneScoped;

    if (PSpell == nullptr)
    {
        ShowError("luautils::OnSpellCast: Spell not found!");
        return 0;
    }

    auto onSpellCast = getSpellCachedFunction(PSpell, "onSpellCast");
    if (!onSpellCast.valid())
    {
        return 0;
    }

    auto result = onSpellCast(PCaster, PTarget, PSpell);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onSpellCast: %s", err.what());
        ReportErrorToPlayer(PCaster, err.what());
        return 0;
    }

    int32 retVal = result.get_type(0) == sol::type::number ? result.get<int32>(0) : 0;
    return retVal;
}

void OnSpellPrecast(CBattleEntity* PCaster, CSpell* PSpell)
{
    TracyZoneScoped;

    if (PCaster->objtype == TYPE_PC)
    {
        return;
    }

    sol::function onSpellPrecast = getEntityCachedFunction(PCaster, "onSpellPrecast");
    if (!onSpellPrecast.valid())
    {
        return;
    }

    auto result = onSpellPrecast(PCaster, PSpell);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onSpellPrecast: %s", err.what());
        ReportErrorToPlayer(PCaster, err.what());
    }
}

void OnSpellCastStart(CBattleEntity* PCaster, CBattleEntity* PTarget, CSpell* PSpell)
{
    TracyZoneScoped;

    if (PCaster->objtype == TYPE_PC)
    {
        return;
    }

    sol::function onSpellCastStart = getEntityCachedFunction(PCaster, "onSpellCastStart");
    if (!onSpellCastStart.valid())
    {
        return;
    }

    auto result = onSpellCastStart(PCaster, PTarget, PSpell);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onSpellCastStart: %s", err.what());
        ReportErrorToPlayer(PCaster, err.what());
    }
}

void OnSpellInterrupted(CBattleEntity* PCaster, CSpell* PSpell)
{
    TracyZoneScoped;

    if (PCaster->objtype != TYPE_MOB)
    {
        return;
    }

    sol::function onSpellInterrupted = getEntityCachedFunction(PCaster, "onSpellInterrupted");
    if (!onSpellInterrupted.valid())
    {
        return;
    }

    auto result = onSpellInterrupted(PCaster, PSpell);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onSpellInterrupted: %s", err.what());
        ReportErrorToPlayer(PCaster, err.what());
    }
}

std::tuple<Maybe<SpellID>, Maybe<CBattleEntity*>> OnMobSpellChoose(CBattleEntity* PCaster, CBattleEntity* PTarget, Maybe<SpellID> startingSpellId)
{
    TracyZoneScoped;

    if (PCaster == nullptr)
    {
        return {};
    }

    sol::function onMobSpellChoose = getEntityCachedFunction(PCaster, "onMobSpellChoose");
    if (!onMobSpellChoose.valid())
    {
        return {};
    }

    CSpell* PSpell = nullptr;
    if (startingSpellId.has_value())
    {
        PSpell = spell::GetSpell(startingSpellId.value());
    }

    auto result = onMobSpellChoose(PCaster, PTarget, PSpell);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::OnMobSpellChoose: %s", err.what());
        ReportErrorToPlayer(PCaster, err.what());
        return {};
    }

    CBattleEntity* newTarget = nullptr;
    // change target
    if (result.get_type(1) == sol::type::userdata)
    {
        CLuaBaseEntity* PLuaBaseEntity = result.get<CLuaBaseEntity*>(1);
        if (PLuaBaseEntity)
        {
            if (auto* PBattle = dynamic_cast<CBattleEntity*>(PLuaBaseEntity->GetBaseEntity()); PBattle)
            {
                newTarget = PBattle;
            }
        }
    }

    std::tuple<Maybe<SpellID>, Maybe<CBattleEntity*>> retVal = {};

    if (result.get_type(0) == sol::type::number)
    {
        const auto newSpellId = result.get<int32>(0);

        if (newSpellId >= 0)
        {
            std::get<0>(retVal) = static_cast<SpellID>(newSpellId);
        }
    }

    if (newTarget)
    {
        std::get<1>(retVal) = newTarget;
    }

    return retVal;
}

// Called when mob is targeted by a spell.
// Note: does not differentiate between offensive and defensive spells
void OnMagicHit(CBattleEntity* PCaster, CBattleEntity* PTarget, CSpell* PSpell)
{
    TracyZoneScoped;

    if (PSpell == nullptr)
    {
        return;
    }

    sol::function onMagicHit = getEntityCachedFunction(PTarget, "onMagicHit");
    if (!onMagicHit.valid())
    {
        return;
    }

    auto result = onMagicHit(PCaster, PTarget, PSpell);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onMagicHit: %s", err.what());
        return;
    }
}

// Called when mob is struck by a Weaponskill
void OnWeaponskillHit(CBattleEntity* PMob, CBaseEntity* PAttacker, uint16 PWeaponskill)
{
    TracyZoneScoped;

    sol::function onWeaponskillHit = getEntityCachedFunction(PMob, "onWeaponskillHit");
    if (!onWeaponskillHit.valid())
    {
        return;
    }

    auto result = onWeaponskillHit(PMob, PAttacker, PWeaponskill);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onWeaponskillHit: %s", err.what());
        return;
    }
}

bool OnTrustSpellCastCheckBattlefieldTrusts(CBattleEntity* PCaster) // Check if trust count would go over the limit when cast finishes (for simultaneous multi-party casts
{
    TracyZoneScoped;

    sol::function checkBattlefieldTrustCount = lua["xi"]["trust"]["checkBattlefieldTrustCount"];

    if (!checkBattlefieldTrustCount.valid())
    {
        return false;
    }

    auto result = checkBattlefieldTrustCount(PCaster);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::OnTrustSpellCastCheckBattlefieldTrusts: %s", err.what());
        return 0;
    }

    return result.get_type(0) == sol::type::boolean ? result.get<bool>(0) : true;
}

// Party building is performed after this, so it's safe to set link/superlink behavior in onMobInitialize
void OnMobInitialize(CBaseEntity* PMob)
{
    TracyZoneScoped;

    sol::function onMobInitialize = getEntityCachedFunction(PMob, "onMobInitialize");
    if (!onMobInitialize.valid())
    {
        return;
    }

    auto result = onMobInitialize(PMob);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onMobInitialize: %s", err.what());
    }
}

// Called during server startup, file reads are OK!
void ApplyMixins(CBaseEntity* PMob)
{
    TracyZoneScoped;

    if (PMob == nullptr || PMob->objtype != TYPE_MOB)
    {
        return;
    }

    // Clear out globals
    lua.set("mixins", sol::lua_nil);
    lua.set("mixinOptions", sol::lua_nil);

    auto zone_name = PMob->loc.zone->getName();
    auto name      = PMob->getName();

    auto filename = fmt::format("./scripts/zones/{}/mobs/{}.lua", zone_name, name);

    auto script_result = lua.safe_script_file(filename);
    if (!script_result.valid())
    {
        return;
    }

    // get the global function "applyMixins"
    sol::function applyMixins = lua["applyMixins"];
    if (!applyMixins.valid())
    {
        return;
    }

    // get the parameter "mixins"
    auto mixins = lua["mixins"];
    if (!mixins.valid())
    {
        return;
    }

    // get the parameter "mixinOptions" (optional)
    auto mixinOptions = lua["mixinOptions"];

    auto result = applyMixins(PMob, mixins, mixinOptions);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::applyMixins: %s", err.what());
    }
}

// Called during server startup, file reads are OK!
void ApplyZoneMixins(CBaseEntity* PMob)
{
    TracyZoneScoped;

    if (PMob == nullptr || PMob->objtype != TYPE_MOB)
    {
        return;
    }

    // Clear out any previous global definitions
    lua.set("mixins", sol::lua_nil);
    lua.set("mixinOptions", sol::lua_nil);

    auto filename = fmt::format("./scripts/mixins/zones/{}.lua", PMob->loc.zone->getName());

    auto script_result = lua.safe_script_file(filename);
    if (!script_result.valid())
    {
        return;
    }

    // get the global function "applyMixins"
    sol::function applyMixins = lua["applyMixins"];
    if (!applyMixins.valid())
    {
        return;
    }

    // get the parameter "mixins"
    auto mixins = lua["mixins"];
    if (!mixins.valid())
    {
        return;
    }

    // get the parameter "mixinOptions" (optional)
    auto mixinOptions = lua["mixinOptions"];

    auto result = applyMixins(PMob, mixins, mixinOptions);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::applyMixins %s", err.what());
    }
}

void OnPath(CBaseEntity* PEntity)
{
    TracyZoneScoped;

    if (PEntity == nullptr || PEntity->objtype == TYPE_PC)
    {
        return;
    }

    sol::function onPath = getEntityCachedFunction(PEntity, "onPath");
    if (!onPath.valid())
    {
        return;
    }

    auto result = onPath(PEntity);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onPath: %s", err.what());
    }
}

void OnPathPoint(CBaseEntity* PEntity)
{
    TracyZoneScoped;

    if (PEntity == nullptr || PEntity->objtype == TYPE_PC)
    {
        return;
    }

    sol::function onPathPoint = getEntityCachedFunction(PEntity, "onPathPoint");
    if (!onPathPoint.valid())
    {
        return;
    }

    auto result = onPathPoint(PEntity);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::OnPathPoint: %s", err.what());
    }
}

void OnPathComplete(CBaseEntity* PEntity)
{
    TracyZoneScoped;

    if (PEntity == nullptr || PEntity->objtype == TYPE_PC)
    {
        return;
    }

    sol::function onPathComplete = getEntityCachedFunction(PEntity, "onPathComplete");
    if (!onPathComplete.valid())
    {
        return;
    }

    auto result = onPathComplete(PEntity);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::OnPathComplete: %s", err.what());
    }
}

int32 OnBattlefieldHandlerInitialize(CZone* PZone)
{
    TracyZoneScoped;

    if (PZone == nullptr)
    {
        return -1;
    }

    int32 MaxAreas = 3;

    // TODO: This is loaded globally, fix this
    auto onBattlefieldHandlerInitialize = lua["onBattlefieldHandlerInitialize"];
    if (!onBattlefieldHandlerInitialize.valid())
    {
        return MaxAreas;
    }

    auto result = onBattlefieldHandlerInitialize(PZone);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onBattlefieldHandlerInitialize: %s", err.what());
        return MaxAreas;
    }

    return result.get_type(0) == sol::type::number ? result.get<int32>(0) : MaxAreas;
}

void OnBattlefieldInitialize(CBattlefield* PBattlefield)
{
    TracyZoneScoped;

    if (PBattlefield == nullptr)
    {
        return;
    }

    invokeBattlefieldEvent(PBattlefield->GetID(), "onBattlefieldInitialize", PBattlefield);
}

void OnBattlefieldTick(CBattlefield* PBattlefield)
{
    TracyZoneScoped;

    if (PBattlefield == nullptr)
    {
        return;
    }

    auto name    = PBattlefield->GetName();
    auto seconds = timer::count_seconds(PBattlefield->GetTimeInside());

    if (invokeBattlefieldEvent(PBattlefield->GetID(), "onBattlefieldTick", PBattlefield, seconds) == 0)
    {
        return;
    }

    ShowError("luautils::onBattlefieldTick: Unable to find onBattlefieldTick function for %s", name);
}

void OnBattlefieldStatusChange(CBattlefield* PBattlefield)
{
    TracyZoneScoped;

    if (PBattlefield == nullptr)
    {
        return;
    }

    invokeBattlefieldEvent(PBattlefield->GetID(), "onBattlefieldStatusChange", PBattlefield, PBattlefield->GetStatus());
}

void OnMobEngage(CBaseEntity* PMob, CBaseEntity* PTarget)
{
    TracyZoneScoped;

    if (PTarget == nullptr || PMob == nullptr)
    {
        return;
    }

    std::string filename;
    if (PMob->objtype == TYPE_PET)
    {
        filename = fmt::format("./scripts/globals/pets/{}.lua", static_cast<CPetEntity*>(PMob)->GetScriptName());
    }
    else
    {
        filename = fmt::format("./scripts/zones/{}/mobs/{}.lua", PMob->loc.zone->getName(), PMob->getName());
    }

    if (PTarget->objtype == TYPE_PC)
    {
        ((CCharEntity*)PTarget)->eventPreparation->targetEntity = PMob;
        ((CCharEntity*)PTarget)->eventPreparation->scriptFile   = filename;
    }

    sol::function onMobEngage = getEntityCachedFunction(PMob, "onMobEngage");
    if (!onMobEngage.valid())
    {
        return;
    }

    auto result = onMobEngage(PMob, PTarget);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onMobEngage: %s", err.what());
    }
}

void OnMobDisengage(CBaseEntity* PMob)
{
    TracyZoneScoped;

    if (PMob == nullptr)
    {
        return;
    }

    sol::function onMobDisengage = getEntityCachedFunction(PMob, "onMobDisengage");
    if (!onMobDisengage.valid())
    {
        return;
    }

    auto weather = PMob->loc.zone->weather().current();

    auto result = onMobDisengage(PMob, weather);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onMobDisengage: %s", err.what());
    }
}

void OnMobFollow(CBaseEntity* PMob, CBaseEntity* PTarget)
{
    TracyZoneScoped;

    if (PTarget == nullptr || PMob == nullptr)
    {
        return;
    }

    sol::function onMobFollow = getEntityCachedFunction(PMob, "onMobFollow");
    if (!onMobFollow.valid())
    {
        return;
    }

    auto result = onMobFollow(PMob, PTarget);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onMobFollow: %s", err.what());
    }
}

void OnMobUnfollow(CBaseEntity* PMob, CBaseEntity* PTarget)
{
    TracyZoneScoped;

    if (PTarget == nullptr || PMob == nullptr)
    {
        return;
    }

    sol::function onMobUnfollow = getEntityCachedFunction(PMob, "onMobUnfollow");
    if (!onMobUnfollow.valid())
    {
        return;
    }

    auto result = onMobUnfollow(PMob, PTarget);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onMobUnfollow: %s", err.what());
    }
}

void OnMobFight(CBaseEntity* PMob, CBaseEntity* PTarget)
{
    TracyZoneScoped;

    if (PTarget == nullptr || PMob == nullptr)
    {
        return;
    }

    sol::function onMobFight = getEntityCachedFunction(PMob, "onMobFight");
    if (!onMobFight.valid())
    {
        return;
    }

    auto result = onMobFight(PMob, PTarget);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onMobFight: %s", err.what());
    }
}

void OnCriticalHit(CBattleEntity* PMob, CBattleEntity* PAttacker)
{
    TracyZoneScoped;

    if (PMob == nullptr)
    {
        return;
    }

    sol::function onCriticalHit = getEntityCachedFunction(PMob, "onCriticalHit");
    if (!onCriticalHit.valid())
    {
        return;
    }

    auto result = onCriticalHit(PMob, PAttacker);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onCriticalHit %s", err.what());
    }
}

void OnMobDeath(CBaseEntity* PMob, CBaseEntity* PKiller)
{
    TracyZoneScoped;

    if (PMob == nullptr)
    {
        return;
    }

    std::string zone_name = PMob->loc.zone->getName();
    std::string mob_name  = PMob->getName();

    CCharEntity* PChar = dynamic_cast<CCharEntity*>(PKiller);

    auto optParams = lua.create_table();

    optParams["isKiller"]          = false;
    optParams["noKiller"]          = true;
    optParams["isWeaponSkillKill"] = false;

    if (PChar && PMob->objtype == TYPE_MOB)
    {
        auto onMobDeathEx = lua["xi"]["mob"]["onMobDeathEx"];
        if (!onMobDeathEx.valid())
        {
            return;
        }

        PChar->ForAlliance(
            [PMob, PChar, &onMobDeathEx](CBattleEntity* PMember)
            {
                if (PMember->getZone() == PChar->getZone())
                {
                    bool isKiller          = PMember == PChar;
                    bool isWeaponSkillKill = (PMob->GetLocalVar("weaponskillHit") & 0xFFFFFF) > 0;

                    auto result = onMobDeathEx(PMob, PMember, isKiller, isWeaponSkillKill);
                    if (!result.valid())
                    {
                        sol::error err = result;
                        ShowError("luautils::onMobDeathEx: %s", err.what());
                    }
                }
            });

        auto filename = fmt::format("./scripts/zones/{}/mobs/{}.lua", PMob->loc.zone->getName(), PMob->getName());

        auto          onMobDeathFramework = lua["InteractionGlobal"]["onMobDeath"];
        sol::function onMobDeath          = getEntityCachedFunction(PMob, "onMobDeath");

        PChar->ForAlliance(
            [PMob, PChar, &onMobDeathFramework, &onMobDeath, &filename, &optParams](CBattleEntity* PPartyMember)
            {
                CCharEntity* PMember = (CCharEntity*)PPartyMember;
                if (PMember && PMember->getZone() == PChar->getZone())
                {
                    uint32 weaponskillVar    = PMob->GetLocalVar("weaponskillHit");
                    uint16 weaponskillUsed   = weaponskillVar >> 24;
                    uint32 weaponskillDamage = weaponskillVar & 0xFFFFFF;

                    optParams["isKiller"]          = PMember == PChar;
                    optParams["noKiller"]          = false;
                    optParams["isWeaponSkillKill"] = weaponskillUsed > 0;
                    optParams["weaponskillUsed"]   = weaponskillUsed;
                    optParams["weaponskillDamage"] = weaponskillDamage;

                    PChar->eventPreparation->targetEntity = PMob;
                    PChar->eventPreparation->scriptFile   = filename;

                    // onMobDeath(mob, player, optParams)
                    auto result = onMobDeathFramework(PMob, PMember, optParams, onMobDeath);

                    // NOTE: result is only NOT valid if the function call fails. If it returns nil its still valid (this is expected)
                    if (!result.valid())
                    {
                        sol::error err = result;
                        ShowError("luautils::onMobDeath: %s", err.what());
                    }

                    PChar->PAI->EventHandler.triggerListener("DEFEATED_MOB", PMob, PMember, optParams);
                }
            });
    }
    else
    {
        auto          onMobDeathFramework = lua["InteractionGlobal"]["onMobDeath"];
        sol::function onMobDeath          = getEntityCachedFunction(PMob, "onMobDeath");

        // onMobDeath(mob, player, optParams)
        auto result = onMobDeathFramework(PMob, sol::lua_nil, optParams, onMobDeath);

        // NOTE: result is only NOT valid if the function call fails. If it returns nil its still valid (this is expected)
        if (!result.valid())
        {
            sol::error err = result;
            ShowError("luautils::onMobDeath: %s", err.what());
        }
    }
}

int32 OnMobSpawnCheck(CBaseEntity* PMob)
{
    TracyZoneScoped;

    auto onMobSpawnCheck = getEntityCachedFunction(PMob, "onMobSpawnCheck");
    if (!onMobSpawnCheck.valid())
    {
        return 0;
    }

    auto result = onMobSpawnCheck(PMob);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onMobSpawnCheck: %s", err.what());
        return 0;
    }

    return result.get_type(0) == sol::type::number ? result.get<int32>(0) : 0;
}

void OnMobSpawn(CBaseEntity* PMob)
{
    TracyZoneScoped;

    if (PMob == nullptr)
    {
        return;
    }

    PMob->PAI->EventHandler.triggerListener("PRESPAWN", PMob);

    // Global ecosystem resistance hook (xi.mob.onMobSpawn in scripts/globals/mobs.lua).
    // Runs before the per-mob script so per-mob scripts can override specific values.
    auto onMobSpawnGlobal = lua["xi"]["mob"]["onMobSpawn"];
    if (onMobSpawnGlobal.valid())
    {
        auto result = onMobSpawnGlobal(PMob);
        if (!result.valid())
        {
            sol::error err = result;
            ShowError("luautils::xi.mob.onMobSpawn: %s", err.what());
        }
    }

    const sol::function onMobSpawn = getEntityCachedFunction(PMob, "onMobSpawn");
    if (onMobSpawn.valid())
    {
        const auto result = onMobSpawn(PMob);
        if (!result.valid())
        {
            sol::error err = result;
            ShowError("luautils::onMobSpawn: %s", err.what());
        }
    }

    PMob->PAI->EventHandler.triggerListener("SPAWN", PMob);
}

void OnMobRoamAction(CBaseEntity* PMob)
{
    TracyZoneScoped;

    if (PMob == nullptr || PMob->objtype != TYPE_MOB)
    {
        return;
    }

    sol::function onMobRoamAction = getEntityCachedFunction(PMob, "onMobRoamAction");
    if (!onMobRoamAction.valid())
    {
        return;
    }

    auto result = onMobRoamAction(PMob);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onMobRoonMobRoamActionam: %s", err.what());
    }
}

void OnMobRoam(CBaseEntity* PMob)
{
    TracyZoneScoped;

    sol::function onMobRoam = getEntityCachedFunction(PMob, "onMobRoam");
    if (!onMobRoam.valid())
    {
        return;
    }

    auto result = onMobRoam(PMob);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onMobRoam: %s", err.what());
    }
}

void OnMobDespawn(CBaseEntity* PMob)
{
    TracyZoneScoped;

    if (PMob == nullptr)
    {
        return;
    }

    auto onMobDespawn = getEntityCachedFunction(PMob, "onMobDespawn");
    if (!onMobDespawn.valid())
    {
        return;
    }

    auto result = onMobDespawn(PMob);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onMobDespawn: %s", err.what());
    }
}

void OnPlayerAbilityUse(CBaseEntity* PMob, CBaseEntity* PPlayer, CAbility* PAbility)
{
    TracyZoneScoped;

    if (PMob == nullptr || PPlayer == nullptr || PAbility == nullptr)
    {
        return;
    }

    auto onPlayerAbilityUse = getEntityCachedFunction(PMob, "onPlayerAbilityUse");
    if (!onPlayerAbilityUse.valid())
    {
        return;
    }

    auto result = onPlayerAbilityUse(PMob, PPlayer, PAbility);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onPlayerAbilityUse: %s", err.what());
    }
}

void OnPetLevelRestriction(CBaseEntity* PMob)
{
    TracyZoneScoped;

    if (PMob == nullptr || PMob->objtype != TYPE_PET)
    {
        return;
    }

    sol::function onPetLevelRestriction = getEntityCachedFunction(PMob, "onPetLevelRestriction");
    if (!onPetLevelRestriction.valid())
    {
        return;
    }

    auto result = onPetLevelRestriction(PMob);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onPetLevelRestriction: %s", err.what());
    }
}

void OnGameDay(CZone* PZone)
{
    TracyZoneScoped;

    auto name = PZone->getName();

    auto onGameDay = lua["xi"]["zones"][name]["Zone"]["onGameDay"];
    if (!onGameDay.valid())
    {
        return;
    }

    auto result = onGameDay();
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onGameDay: %s", err.what());
    }
}

void OnGameHour(CZone* PZone)
{
    TracyZoneScoped;

    auto name = PZone->getName();

    auto onGameHour = lua["xi"]["zones"][name]["Zone"]["onGameHour"];
    if (!onGameHour.valid())
    {
        return;
    }

    auto result = onGameHour(PZone);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onGameHour: %s", err.what());
    }
}

void OnZoneWeatherChange(const xi::ZoneId zoneId, xi::Weather weather)
{
    TracyZoneScoped;

    CZone* PZone = zoneutils::GetZone(zoneId);
    if (PZone == nullptr)
    {
        ShowWarning("Invalid ZoneID passed to function (%d).", zoneId);
        return;
    }

    auto name = PZone->getName();

    auto onZoneWeatherChange = lua["xi"]["zones"][name]["Zone"]["onZoneWeatherChange"];
    if (!onZoneWeatherChange.valid())
    {
        return;
    }

    auto result = onZoneWeatherChange(weather);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onZoneWeatherChange: %s", err.what());
    }
}

void OnTOTDChange(const xi::ZoneId ZoneID, const uint8 TOTD)
{
    TracyZoneScoped;

    CZone* PZone = zoneutils::GetZone(ZoneID);
    if (PZone == nullptr)
    {
        ShowWarning("Invalid ZoneID passed to function (%d).", ZoneID);
        return;
    }

    auto name = PZone->getName();

    auto onTOTDChange = lua["xi"]["zones"][name]["Zone"]["onTOTDChange"];
    if (!onTOTDChange.valid())
    {
        return;
    }

    auto result = onTOTDChange(TOTD);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onTOTDChange: %s", err.what());
    }
}

std::tuple<int32, uint8, uint8> OnUseWeaponSkill(CBattleEntity* PChar, CBaseEntity* PMob, CWeaponSkill* wskill, uint16 tp, bool primary, action_t& action, CBattleEntity* taChar)
{
    TracyZoneScoped;

    auto name = wskill->getName();

    auto onUseWeaponSkill = lua["xi"]["actions"]["weaponskills"][name]["onUseWeaponSkill"];
    if (!onUseWeaponSkill.valid())
    {
        return std::tuple<int32, uint8, uint8>();
    }

    auto result = onUseWeaponSkill(PChar, PMob, wskill->getID(), tp, primary, &action, taChar);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onUseWeaponSkill: %s", err.what());
        return std::tuple<int32, uint8, uint8>();
    }

    uint8 tpHitsLanded    = result.get_type(0) == sol::type::number ? result.get<uint8>(0) : 0;
    uint8 extraHitsLanded = result.get_type(1) == sol::type::number ? result.get<uint8>(1) : 0;
    bool  criticalHit     = result.get_type(2) == sol::type::boolean ? result.get<bool>(2) : false;
    int32 dmg             = result.get_type(3) == sol::type::number ? result.get<int32>(3) : 0;

    if (criticalHit)
    {
        luautils::OnCriticalHit((CBattleEntity*)PMob, PChar);
    }

    return std::make_tuple(dmg, tpHitsLanded, extraHitsLanded);
}

uint16 OnMobMobskillChoose(CBattleEntity* PMob, CBattleEntity* PTarget, uint16 chosenSkillId)
{
    TracyZoneScoped;

    if (PMob == nullptr || PTarget == nullptr)
    {
        return 0;
    }

    sol::function onMobMobskillChoose = getEntityCachedFunction(PMob, "onMobMobskillChoose");
    if (!onMobMobskillChoose.valid())
    {
        return 0;
    }

    auto result = onMobMobskillChoose(PMob, PTarget, chosenSkillId);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onMobMobskillChoose: %s", err.what());
        return 0;
    }

    uint16 retVal = result.get_type(0) == sol::type::number ? result.template get<uint16>(0) : 0;
    if (retVal > 0)
    {
        return retVal;
    }

    return 0;
}

int32 OnMobWeaponSkill(CBaseEntity* PMob, CBaseEntity* PTarget, CMobSkill* PMobSkill, action_t* action)
{
    TracyZoneScoped;

    // Mob Script
    {
        auto zone = PMob->loc.zone->getName();
        auto name = PMob->getName();

        auto onMobWeaponSkill = lua["xi"]["zones"][zone]["mobs"][name]["onMobWeaponSkill"];
        if (onMobWeaponSkill.valid())
        {
            auto result = onMobWeaponSkill(PMob, PTarget, PMobSkill, action);
            if (!result.valid())
            {
                sol::error err = result;
                ShowError("luautils::onMobWeaponSkill (mob) %s", err.what());
                return 0;
            }
        }
    }

    // Mob Skill Script
    auto mobskill_name = PMobSkill->getName();

    auto onMobWeaponSkill = lua["xi"]["actions"]["mobskills"][mobskill_name]["onMobWeaponSkill"];
    if (!onMobWeaponSkill.valid())
    {
        return 0;
    }

    auto result = onMobWeaponSkill(PMob, PTarget, PMobSkill, action);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onMobWeaponSkill (mobskill) %s", err.what());
        return 0;
    }

    return result.get_type(0) == sol::type::number ? result.get<int32>(0) : 0;
}

int32 OnMobSkillCheck(CBaseEntity* PTarget, CBaseEntity* PMob, CMobSkill* PMobSkill)
{
    TracyZoneScoped;

    auto name = PMobSkill->getName();

    auto onMobSkillCheck = lua["xi"]["actions"]["mobskills"][name]["onMobSkillCheck"];
    if (!onMobSkillCheck.valid())
    {
        return 1;
    }

    auto result = onMobSkillCheck(PTarget, PMob, PMobSkill);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onMobSkillCheck: %s", err.what());
        return 1;
    }

    return result.get_type(0) == sol::type::number ? result.get<int32>(0) : -5;
}

CBattleEntity* OnMobSkillTarget(CBattleEntity* PTarget, CBaseEntity* PMob, CMobSkill* PMobSkill)
{
    TracyZoneScoped;

    auto zone = PMob->loc.zone->getName();
    auto name = PMob->getName();

    auto onMobSkillTarget = lua["xi"]["zones"][zone]["mobs"][name]["onMobSkillTarget"];
    if (!onMobSkillTarget.valid())
    {
        return PTarget;
    }

    auto result = onMobSkillTarget(PTarget, PMob, PMobSkill);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onMobSkillTarget: %s", err.what());
        return PTarget;
    }

    if (result.get_type(0) == sol::type::userdata || result.get_type(0) == sol::type::lua_nil)
    {
        CLuaBaseEntity* PEntity = result.get<CLuaBaseEntity*>(0);

        return (PEntity && PEntity->GetBaseEntity()) ? static_cast<CBattleEntity*>(PEntity->GetBaseEntity()) : PTarget;
    }

    return PTarget;
}

Maybe<timer::duration> OnMobSkillReadyTime(CBattleEntity* PTarget, CBaseEntity* PMob, CMobSkill* PMobSkill)
{
    TracyZoneScoped;

    auto zone = PMob->loc.zone->getName();
    auto name = PMob->getName();

    auto onMobSkillReadyTime = lua["xi"]["zones"][zone]["mobs"][name]["onMobSkillReadyTime"];
    if (!onMobSkillReadyTime.valid())
    {
        return std::nullopt;
    }

    auto result = onMobSkillReadyTime(PTarget, PMob, PMobSkill);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onMobSkillReadyTime: %s", err.what());
        return std::nullopt;
    }

    if (result.get_type(0) == sol::type::number)
    {
        return std::chrono::milliseconds(result.template get<uint16>(0));
    }

    return std::nullopt;
}

// onMobSkillFinalize always executes once per uninterrupted mobskill use, independently of any target being found.
void OnMobSkillFinalize(CBaseEntity* PMob, CMobSkill* PMobSkill)
{
    TracyZoneScoped;

    auto name = PMobSkill->getName();

    auto onMobSkillFinalize = lua["xi"]["actions"]["mobskills"][name]["onMobSkillFinalize"];
    if (!onMobSkillFinalize.valid())
    {
        return;
    }

    if (const auto result = onMobSkillFinalize(PMob, PMobSkill); !result.valid())
    {
        const sol::error err = result;
        ShowError("luautils::onMobSkillFinalize: %s", err.what());
    }
}

int32 OnAutomatonAbilityCheck(CBaseEntity* PTarget, CAutomatonEntity* PAutomaton, CMobSkill* PMobSkill)
{
    TracyZoneScoped;

    auto filename = fmt::format("./scripts/actions/abilities/pets/automaton/{}.lua", PMobSkill->getName());

    sol::function onAutomatonAbilityCheck = getCachedFileFunction(filename, "onAutomatonAbilityCheck");
    if (!onAutomatonAbilityCheck.valid())
    {
        return 1;
    }

    auto result = onAutomatonAbilityCheck(PTarget, PAutomaton, PMobSkill);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onAutomatonAbilityCheck: %s", err.what());
        return 1;
    }

    return result.get_type(0) == sol::type::number ? result.get<int32>(0) : -5;
}

int32 OnAutomatonAbility(CBaseEntity* PTarget, CBaseEntity* PMob, CMobSkill* PMobSkill, CBaseEntity* PMobMaster, action_t* action)
{
    auto filename = fmt::format("./scripts/actions/abilities/pets/automaton/{}.lua", PMobSkill->getName());

    sol::function onAutomatonAbility = getCachedFileFunction(filename, "onAutomatonAbility");
    if (!onAutomatonAbility.valid())
    {
        return 0;
    }

    auto result = onAutomatonAbility(PTarget, PMob, PMobSkill, PMobMaster, action);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onAutomatonAbility: %s", err.what());
        return 0;
    }

    return result.get_type(0) == sol::type::number ? result.get<int32>(0) : 0;
}

auto GetMonstrosityLuaTable(CCharEntity* PChar) -> sol::table
{
    TracyZoneScoped;

    // TODO: lua_monstrosity.cpp?
    auto table = lua.create_table();

    table["monstrosityId"] = PChar->m_PMonstrosity->MonstrosityId;
    table["species"]       = PChar->m_PMonstrosity->Species;
    table["flags"]         = PChar->m_PMonstrosity->Flags;
    table["entry_x"]       = PChar->m_PMonstrosity->EntryPos.x;
    table["entry_y"]       = PChar->m_PMonstrosity->EntryPos.y;
    table["entry_z"]       = PChar->m_PMonstrosity->EntryPos.z;
    table["entry_rot"]     = PChar->m_PMonstrosity->EntryPos.rotation;
    table["entry_zone_id"] = PChar->m_PMonstrosity->EntryZoneId;
    table["entry_mjob"]    = PChar->m_PMonstrosity->EntryMainJob;
    table["entry_sjob"]    = PChar->m_PMonstrosity->EntrySubJob;

    {
        std::size_t idx = 0;
        table["levels"] = lua.create_table();
        for (auto entry : PChar->m_PMonstrosity->levels)
        {
            table["levels"][idx++] = entry;
        }
    }

    {
        std::size_t idx    = 0;
        table["instincts"] = lua.create_table();
        for (auto entry : PChar->m_PMonstrosity->instincts)
        {
            table["instincts"][idx++] = entry;
        }
    }

    {
        std::size_t idx   = 0;
        table["variants"] = lua.create_table();
        for (auto entry : PChar->m_PMonstrosity->variants)
        {
            table["variants"][idx++] = entry;
        }
    }

    return table;
}

void SetMonstrosityLuaTable(CCharEntity* PChar, sol::table table)
{
    TracyZoneScoped;

    if (table["monstrosityId"].valid())
    {
        PChar->m_PMonstrosity->MonstrosityId = table.get<uint8>("monstrosityId");
    }

    if (table["species"].valid())
    {
        PChar->m_PMonstrosity->Species = table.get<uint16>("species");
    }

    if (table["flags"].valid())
    {
        PChar->m_PMonstrosity->Flags = table.get<uint16>("flags");
    }

    if (table["entry_x"].valid())
    {
        PChar->m_PMonstrosity->EntryPos.x = table.get<float>("entry_x");
    }

    if (table["entry_y"].valid())
    {
        PChar->m_PMonstrosity->EntryPos.y = table.get<float>("entry_y");
    }

    if (table["entry_z"].valid())
    {
        PChar->m_PMonstrosity->EntryPos.z = table.get<float>("entry_z");
    }

    if (table["entry_rot"].valid())
    {
        PChar->m_PMonstrosity->EntryPos.rotation = table.get<uint8>("entry_rot");
    }

    if (table["entry_zone_id"].valid())
    {
        PChar->m_PMonstrosity->EntryZoneId = table.get<uint16>("entry_zone_id");
    }

    if (table["entry_mjob"].valid())
    {
        PChar->m_PMonstrosity->EntryMainJob = table.get<uint8>("entry_mjob");
    }

    if (table["entry_sjob"].valid())
    {
        PChar->m_PMonstrosity->EntrySubJob = table.get<uint8>("entry_sjob");
    }

    if (table["levels"].valid())
    {
        for (const auto& [keyObj, valObj] : table.get<sol::table>("levels"))
        {
            uint8 key = keyObj.as<uint8>();
            uint8 val = valObj.as<uint8>();
            PChar->m_PMonstrosity->levels[key] |= val;
        }
    }

    if (table["instincts"].valid())
    {
        for (const auto& [keyObj, valObj] : table.get<sol::table>("instincts"))
        {
            uint8 key = keyObj.as<uint8>();
            uint8 val = valObj.as<uint8>();
            PChar->m_PMonstrosity->instincts[key] |= val;
        }
    }

    if (table["variants"].valid())
    {
        for (const auto& [keyObj, valObj] : table.get<sol::table>("variants"))
        {
            uint8 key = keyObj.as<uint8>();
            uint8 val = valObj.as<uint8>();
            PChar->m_PMonstrosity->variants[key] |= val;
        }
    }
}

void OnMonstrosityUpdate(CCharEntity* PChar)
{
    TracyZoneScoped;

    sol::function onMonstrosityUpdate = lua["xi"]["monstrosity"]["onMonstrosityUpdate"];
    if (!onMonstrosityUpdate.valid())
    {
        ShowError("luautils::OnMonstrosityUpdate");
        return;
    }

    auto result = onMonstrosityUpdate(PChar, GetMonstrosityLuaTable(PChar));
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::OnMonstrosityUpdate: %s", err.what());
        return;
    }
}

void OnMonstrosityReturnToEntrance(CCharEntity* PChar)
{
    TracyZoneScoped;

    sol::function onMonstrosityReturnToEntrance = lua["xi"]["monstrosity"]["onMonstrosityReturnToEntrance"];
    if (!onMonstrosityReturnToEntrance.valid())
    {
        ShowError("luautils::retuonMonstrosityReturnToEntrancernToEntrance");
        return;
    }

    auto result = onMonstrosityReturnToEntrance(PChar);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onMonstrosityReturnToEntrance: %s", err.what());
        return;
    }
}

int32 OnMagicCastingCheck(CBaseEntity* PChar, CBaseEntity* PTarget, CSpell* PSpell)
{
    TracyZoneScoped;

    auto onMagicCastingCheck = getSpellCachedFunction(PSpell, "onMagicCastingCheck");
    if (!onMagicCastingCheck.valid())
    {
        ShowWarning("luautils::onMagicCastingCheck, spell (%s) has no lua file, it cannot be cast.", PSpell->getName());
        return 47;
    }

    auto result = onMagicCastingCheck(PChar, PTarget, PSpell);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onMagicCastingCheck (%s): %s", PSpell->getName(), err.what());
        return 47;
    }

    return result.get_type(0) == sol::type::number ? result.get<int32>(0) : -5;
}

int32 OnAbilityCheck(CBaseEntity* PChar, CBaseEntity* PTarget, CAbility* PAbility, CBaseEntity** PMsgTarget)
{
    TracyZoneScoped;

    if (PAbility == nullptr)
    {
        ShowError("luautils::OnAbilityCheck: Invalid PAbility");
        return 87;
    }

    std::string filename;
    if (PAbility->isPetAbility())
    {
        filename = fmt::format("./scripts/actions/abilities/pets/{}.lua", PAbility->getName());
    }
    else
    {
        filename = fmt::format("./scripts/actions/abilities/{}.lua", PAbility->getName());
    }

    sol::function onAbilityCheck = getCachedFileFunction(filename, "onAbilityCheck");
    if (!onAbilityCheck.valid())
    {
        // TODO: We rely on this to fail silently in certain cases, but this is bad :(
        // ShowWarning("luautils::onAbilityCheck - Ability %s not found.", PAbility->getName());
        return 0;
    }

    auto result = onAbilityCheck(PChar, PTarget, PAbility);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onAbilityCheck (%s): %s", PAbility->getName(), err.what());
        return 87;
    }

    auto result0 = result.get_type(0) == sol::type::number ? result.get<int32>(0) : 0; // Message (0 = None)
    auto result1 = result.get_type(1) == sol::type::number ? result.get<int32>(1) : 0;
    if (result1 != 0)
    {
        *PMsgTarget = PTarget;
    }

    return result0 ? result0 : 0; // Default to no Message
}

int32 OnPetAbility(CBaseEntity* PTarget, CBaseEntity* PMob, CMobSkill* PMobSkill, CBaseEntity* PMobMaster, action_t* action)
{
    TracyZoneScoped;

    std::string filename = fmt::format("./scripts/actions/abilities/pets/{}.lua", PMobSkill->getName());

    sol::function onPetAbility = getCachedFileFunction(filename, "onPetAbility");
    if (!onPetAbility.valid())
    {
        return 0;
    }

    auto result = onPetAbility(PTarget, PMob, PMobSkill, PMobMaster, action);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onPetAbility: %s", err.what());
        return 0;
    }

    // Bloodpact Skillups
    // TODO: This probably shouldn't be in here
    if (PMob->objtype == TYPE_PET && settings::get<bool>("map.SKILLUP_BLOODPACT"))
    {
        CPetEntity* PPet = (CPetEntity*)PMob;
        if (PPet->getPetType() == PET_TYPE::AVATAR && PPet->PMaster->objtype == TYPE_PC)
        {
            CCharEntity* PMaster = (CCharEntity*)PPet->PMaster;
            if (PMaster->GetMJob() == xi::Job::SMN)
            {
                charutils::TrySkillUP(PMaster, xi::SkillType::SummoningMagic, PMaster->GetMLevel());
            }
        }
    }

    return result.get_type(0) == sol::type::number ? result.get<int32>(0) : 0;
}

int32 OnPetAbility(CBaseEntity* PTarget, CPetEntity* PPet, CPetSkill* PPetSkill, CBaseEntity* PMobMaster, action_t* action)
{
    TracyZoneScoped;

    std::string filename = fmt::format("./scripts/actions/abilities/pets/{}.lua", PPetSkill->getName());

    sol::function onPetAbility = getCachedFileFunction(filename, "onPetAbility");
    if (!onPetAbility.valid())
    {
        return 0;
    }

    auto result = onPetAbility(PTarget, PPet, PPetSkill, PMobMaster, action);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onPetAbility: %s", err.what());
        return 0;
    }

    if (PPet->getPetType() == PET_TYPE::AVATAR && PPet->PMaster->objtype == TYPE_PC)
    {
        CCharEntity* PMaster = (CCharEntity*)PPet->PMaster;
        if (PMaster->GetMJob() == xi::Job::SMN)
        {
            charutils::TrySkillUP(PMaster, xi::SkillType::SummoningMagic, PMaster->GetMLevel());
        }
    }

    return result.get_type(0) == sol::type::number ? result.get<int32>(0) : 0;
}

int32 OnUseAbility(CBattleEntity* PUser, CBattleEntity* PTarget, CAbility* PAbility, action_t* action)
{
    TracyZoneScoped;

    std::string filename;
    if (PAbility->isPetAbility())
    {
        filename = fmt::format("./scripts/actions/abilities/pets/{}.lua", PAbility->getName());
    }
    else
    {
        filename = fmt::format("./scripts/actions/abilities/{}.lua", PAbility->getName());
    }

    sol::function onUseAbility = getCachedFileFunction(filename, "onUseAbility");
    if (!onUseAbility.valid())
    {
        ShowWarning("luautils::onUseAbility - Ability %s not found.", PAbility->getName());
        return 0;
    }

    auto result = onUseAbility(PUser, PTarget, PAbility, action);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onUseAbility: %s", err.what());
        return 0;
    }

    return result.get_type(0) == sol::type::number ? result.get<int32>(0) : 0;
}

int32 OnSteal(CBattleEntity* PChar, CBattleEntity* PMob, CAbility* PAbility, action_t* action)
{
    TracyZoneScoped;

    if (PChar == nullptr || PMob == nullptr)
    {
        return 0;
    }

    auto zone     = PChar->loc.zone->getName();
    auto name     = PMob->getName();
    auto filename = fmt::format("./scripts/zones/{}/mobs/{}.lua", zone, name);

    ShowTraceFmt("luautils::OnSteal: {} ({}) -> {}", PChar->getName(), zone, name);

    auto onStealFramework = lua["InteractionGlobal"]["onSteal"];
    auto onSteal          = getCachedFileFunction(filename, "onSteal");

    auto result = onStealFramework(PChar, PMob, PAbility, action, onSteal);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onSteal %s", err.what());
        return 0;
    }

    uint16 retVal = result.get_type(0) == sol::type::number ? result.get<uint16>(0) : 0;
    if (retVal > 0)
    {
        return retVal;
    }

    return 0;
}

bool OnCanUseSpell(CBattleEntity* PChar, CSpell* PSpell) // triggers when CanUseSpell is invoked on spell.cpp for PCs only
{
    TracyZoneScoped;

    sol::function canUseSpellOverride = lua["xi"]["spells"]["canUseSpellOverride"];

    if (!canUseSpellOverride.valid())
    {
        return false;
    }

    auto result = canUseSpellOverride(PChar, PSpell);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::OnCanUseSpell: %s", err.what());
        return false;
    }

    return result.get_type(0) == sol::type::boolean ? result.get<bool>(0) : true;
}

void Terminate()
{
    TracyZoneScoped;

    zoneutils::ForEachZone(
        [](CZone* PZone)
        {
            PZone->ForEachChar(
                [](CCharEntity* PChar)
                {
                    persist::flush(PChar, IsLogout::Yes);
                    charutils::SaveCharStats(PChar);
                    charutils::SaveCharExp(PChar, PChar->GetMJob());
                });
        });

    std::exit(1);
}

auto GetCachedInstanceScript(uint16 instanceId) -> sol::table
{
    TracyZoneScoped;

    auto instanceData = instanceutils::GetInstanceData(instanceId);

    auto instanceScript = GetLuaObjectFromFilename(instanceData.filename);
    if (!instanceScript.valid())
    {
        ShowError("luautils::GetCachedInstanceScript: Could not retrieve Lua object for instance %d", instanceId);
        return sol::lua_nil;
    }

    return instanceScript;
}

void OnInstanceZoneIn(CCharEntity* PChar, CInstance* PInstance)
{
    TracyZoneScoped;

    CZone* PZone = PInstance->GetZone();

    auto name = PZone->getName();

    auto onInstanceZoneIn = lua["xi"]["zones"][name]["Zone"]["onInstanceZoneIn"];
    if (!onInstanceZoneIn.valid())
    {
        return;
    }

    auto result = onInstanceZoneIn(PChar, PInstance);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onInstanceZoneIn %s", err.what());
    }
}

void AfterInstanceRegister(CBaseEntity* PChar)
{
    if (!PChar->PInstance)
    {
        ShowWarning("AfterInstanceRegister: PInstance is null for %s.", PChar->name.c_str());
        return;
    }

    if (!PChar->loc.zone)
    {
        ShowWarning("AfterInstanceRegister: loc.zone is null for %s (may have disconnected before 400ms timer fired).", PChar->name.c_str());
        return;
    }

    TracyZoneScoped;

    ShowDebug("luautils::AfterInstanceRegister: instance=%s char=%s", PChar->PInstance->GetName().c_str(), PChar->name.c_str());

    auto instanceData          = instanceutils::GetInstanceData(PChar->PInstance->GetID());
    auto afterInstanceRegister = getCachedFileFunction(instanceData.filename, "afterInstanceRegister");
    if (!afterInstanceRegister.valid())
    {
        ShowDebug("luautils::AfterInstanceRegister: no callback, returning");
        return;
    }

    try
    {
        sol::protected_function fn = afterInstanceRegister;
        auto result = fn(PChar);
        if (!result.valid())
        {
            sol::error err = result;
            ShowError("luautils::afterInstanceRegister %s", err.what());
        }
    }
    catch (const std::exception& e)
    {
        ShowError("luautils::AfterInstanceRegister C++ exception: %s", e.what());
    }
    catch (...)
    {
        ShowError("luautils::AfterInstanceRegister unknown C++ exception");
    }

    ShowDebug("luautils::AfterInstanceRegister: complete");
}

auto OnInstanceLoadFailed(CZone* PZone) -> xi::ZoneId
{
    TracyZoneScoped;

    auto name = PZone->getName();

    auto onInstanceLoadFailed = lua["xi"]["zones"][name]["Zone"]["onInstanceLoadFailed"];
    if (!onInstanceLoadFailed.valid())
    {
        return ZONE_NO_DESTINATION;
    }

    auto result = onInstanceLoadFailed();
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onInstanceLoadFailed %s", err.what());
        return xi::ZoneId::Unknown;
    }

    return result.get_type(0) == sol::type::number ? result.get<xi::ZoneId>(0) : xi::ZoneId::Unknown;
}

void OnInstanceTimeUpdate(CZone* PZone, CInstance* PInstance, uint32 seconds)
{
    TracyZoneScoped;

    auto instanceData = instanceutils::GetInstanceData(PInstance->GetID());

    auto onInstanceTimeUpdate = getCachedFileFunction(instanceData.filename, "onInstanceTimeUpdate");
    if (!onInstanceTimeUpdate.valid())
    {
        return;
    }

    auto result = onInstanceTimeUpdate(PInstance, seconds);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onInstanceTimeUpdate %s", err.what());
    }
}

void OnInstanceFailure(CInstance* PInstance)
{
    TracyZoneScoped;

    auto instanceData = instanceutils::GetInstanceData(PInstance->GetID());

    auto onInstanceFailure = getCachedFileFunction(instanceData.filename, "onInstanceFailure");
    if (!onInstanceFailure.valid())
    {
        return;
    }

    auto result = onInstanceFailure(PInstance);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onInstanceFailure %s", err.what());
    }
}

/************************************************************************
 *                                                                       *
 *  When instance is created, let player know it's finished              *
 *                                                                       *
 ************************************************************************/

void OnInstanceCreatedCallback(CCharEntity* PChar, CInstance* PInstance)
{
    TracyZoneScoped;

    auto instanceData = instanceutils::GetInstanceData(PInstance->GetID());

    ShowDebug("luautils::OnInstanceCreatedCallback: instanceid=%u filename=%s", PInstance->GetID(), instanceData.filename.c_str());

    auto onInstanceCreatedCallback = getCachedFileFunction(instanceData.filename, "onInstanceCreatedCallback");
    if (!onInstanceCreatedCallback.valid())
    {
        ShowError("luautils::OnInstanceCreatedCallback: undefined procedure onInstanceCreatedCallback");
        return;
    }

    try
    {
        sol::protected_function fn = onInstanceCreatedCallback;
        auto result = fn(PChar, PInstance);
        if (!result.valid())
        {
            sol::error err = result;
            ShowError("luautils::OnInstanceCreatedCallback %s", err.what());
        }
    }
    catch (const std::exception& e)
    {
        ShowError("luautils::OnInstanceCreatedCallback C++ exception: %s", e.what());
    }
    catch (...)
    {
        ShowError("luautils::OnInstanceCreatedCallback unknown C++ exception");
    }

    ShowDebug("luautils::OnInstanceCreatedCallback: complete");
}

void OnInstanceCreated(CInstance* PInstance)
{
    TracyZoneScoped;

    ShowDebug("luautils::OnInstanceCreated: instance=%s", PInstance->GetName().c_str());

    auto instanceData      = instanceutils::GetInstanceData(PInstance->GetID());
    auto onInstanceCreated = getCachedFileFunction(instanceData.filename, "onInstanceCreated");
    if (!onInstanceCreated.valid())
    {
        ShowDebug("luautils::OnInstanceCreated: no callback defined, returning");
        return;
    }

    try
    {
        sol::protected_function fn = onInstanceCreated;
        auto result = fn(PInstance);
        if (!result.valid())
        {
            sol::error err = result;
            ShowError("luautils::onInstanceCreated %s", err.what());
        }
    }
    catch (const std::exception& e)
    {
        ShowError("luautils::OnInstanceCreated C++ exception: %s", e.what());
    }
    catch (...)
    {
        ShowError("luautils::OnInstanceCreated unknown C++ exception");
    }

    ShowDebug("luautils::OnInstanceCreated: complete");
}

void OnInstanceCapacityReached(CCharEntity* PChar)
{
    TracyZoneScoped;

    auto onInstanceCapacityReached = lua["xi"]["instance"]["onInstanceCapacityReached"];
    if (!onInstanceCapacityReached.valid())
    {
        return;
    }

    auto result = onInstanceCapacityReached(PChar);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::OnInstanceCapacityReached %s", err.what());
    }
}

void OnInstanceProgressUpdate(CInstance* PInstance)
{
    TracyZoneScoped;

    auto instanceData             = instanceutils::GetInstanceData(PInstance->GetID());
    auto onInstanceProgressUpdate = getCachedFileFunction(instanceData.filename, "onInstanceProgressUpdate");
    if (!onInstanceProgressUpdate.valid())
    {
        return;
    }

    auto result = onInstanceProgressUpdate(PInstance, PInstance->GetProgress());
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onInstanceProgressUpdate %s", err.what());
    }
}

// TODO: This is currently unused
void OnInstanceStageChange(CInstance* PInstance)
{
    TracyZoneScoped;

    auto instanceData          = instanceutils::GetInstanceData(PInstance->GetID());
    auto onInstanceStageChange = getCachedFileFunction(instanceData.filename, "onInstanceStageChange");
    if (!onInstanceStageChange.valid())
    {
        return;
    }

    auto result = onInstanceStageChange(PInstance, PInstance->GetStage());
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onInstanceStageChange %s", err.what());
    }
}

void OnInstanceComplete(CInstance* PInstance)
{
    TracyZoneScoped;

    auto instanceData       = instanceutils::GetInstanceData(PInstance->GetID());
    auto onInstanceComplete = getCachedFileFunction(instanceData.filename, "onInstanceComplete");
    if (!onInstanceComplete.valid())
    {
        return;
    }

    auto result = onInstanceComplete(PInstance);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onInstanceComplete %s", err.what());
    }
}

void StartElevator(const xi::Elevator elevatorID)
{
    TracyZoneScoped;

    ElevatorHandler::getInstance()->startElevator(elevatorID);
}

// Reaches Lua as xi.elevatorState, or -1 when there is no such elevator.
auto GetElevatorState(const xi::Elevator elevatorID) -> int16
{
    TracyZoneScoped;

    if (const auto state = ElevatorHandler::getInstance()->elevatorState(elevatorID))
    {
        return static_cast<int16>(*state);
    }

    return -1;
}

int32 GetServerVariable(const std::string& name)
{
    return serverutils::GetServerVar(name);
}

void SetServerVariable(const std::string& name, int32 value, const sol::object& expiry)
{
    uint32 varTimestamp = expiry.is<uint32>() ? expiry.as<uint32>() : 0;

    if (varTimestamp > 0 && varTimestamp <= earth_time::timestamp())
    {
        ShowWarning(fmt::format("Attempting to set variable '{}' with an expired time: {}", name, varTimestamp));
        return;
    }

    serverutils::SetServerVar(name, value, varTimestamp);
}

int32 GetVolatileServerVariable(const std::string& varName)
{
    return serverutils::GetVolatileServerVar(varName);
}

void SetVolatileServerVariable(const std::string& varName, int32 value, const sol::object& expiry)
{
    uint32 varTimestamp = expiry.is<uint32>() ? expiry.as<uint32>() : 0;

    if (varTimestamp > 0 && varTimestamp <= earth_time::timestamp())
    {
        ShowWarning(fmt::format("Attempting to set variable '{}' with an expired time: {}", varName, varTimestamp));
        return;
    }

    serverutils::SetVolatileServerVar(varName, value, varTimestamp);
}

int32 GetCharVar(uint32 charId, const std::string& varName)
{
    return charutils::FetchCharVar(charId, varName).first;
}

// Using the charID set a char variable on the SQL DB
void SetCharVar(uint32 charId, const std::string& varName, int32 value, const sol::object& expiry)
{
    uint32 varTimestamp = expiry.is<uint32>() ? expiry.as<uint32>() : 0;

    if (varTimestamp > 0 && varTimestamp <= earth_time::timestamp())
    {
        ShowWarning(fmt::format("Attempting to set variable '{}' with an expired time: {}", varName, varTimestamp));
        return;
    }

    charutils::SetCharVar(charId, varName, value, varTimestamp);
}

void ClearCharVarFromAll(const std::string& varName)
{
    charutils::ClearCharVarFromAll(varName);
}

void OnTransportEvent(CCharEntity* PChar, xi::ZoneId prevZoneId, std::string_view transport)
{
    TracyZoneScoped;

    auto name = PChar->loc.zone->getName();

    auto onTransportEvent = lua["xi"]["zones"][name]["Zone"]["onTransportEvent"];
    if (!onTransportEvent.valid())
    {
        return;
    }

    auto result = onTransportEvent(PChar, prevZoneId, transport);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onTransportEvent: %s", err.what());
    }
}

void OnTimeTrigger(CNpcEntity* PNpc, uint8 triggerID)
{
    TracyZoneScoped;

    auto onTimeTrigger = getEntityCachedFunction(PNpc, "onTimeTrigger");
    if (!onTimeTrigger.valid())
    {
        return;
    }

    auto result = onTimeTrigger(PNpc, triggerID);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onTimeTrigger: %s", err.what());
        return;
    }
}

void OnConquestUpdate(CZone* PZone, ConquestUpdate type, uint8 influence, uint8 owner, uint8 ranking, bool isConquestAlliance)
{
    TracyZoneScoped;

    auto name = PZone->getName();

    auto onConquestUpdate = lua["xi"]["zones"][name]["Zone"]["onConquestUpdate"];
    if (!onConquestUpdate.valid())
    {
        return;
    }

    auto result = onConquestUpdate(PZone, type, influence, owner, ranking, isConquestAlliance);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onConquestUpdate: %s", err.what());
    }
}

void OnServerStart()
{
    TracyZoneScoped;

    callGlobal<void>("xi.server.onServerStart");
}

void OnJSTMidnight()
{
    TracyZoneScoped;

    callGlobal<void>("xi.server.onJSTMidnight");
}

/************************************************************************
 *                                                                       *
 *  Called on TimeServer Tick (every 2400ms)                             *
 *                                                                       *
 ************************************************************************/

void OnTimeServerTick()
{
    TracyZoneScoped;

    callGlobal<void>("xi.server.onTimeServerTick");
}

/************************************************************************
 *                                                                       *
 *  Callback when you enter a BCNM via a lua call to bcnmEnter(bcnmid)   *
 *                                                                       *
 ************************************************************************/
void OnBattlefieldEnter(CCharEntity* PChar, CBattlefield* PBattlefield)
{
    TracyZoneScoped;

    invokeBattlefieldEvent(PBattlefield->GetID(), "onBattlefieldEnter", PChar, PBattlefield);
}

/************************************************************************
 *                                                                       *
 *  Callback when you leave a BCNM via multiple means                    *
 *  The method of leaving is given by the LeaveCode as follows:          *
 *  1 - Leaving via burning circle e.g. "run away"                       *
 *  2 - Leaving via win                                                  *
 *  3 - Leaving via warp or d/c                                          *
 *  4 - Leaving via lose                                                 *
 *  This callback is executed for everyone in the BCNM when they leave   *
 *  so if they leave via win, this will be called for each char.         *
 *                                                                       *
 ************************************************************************/
void OnBattlefieldLeave(CCharEntity* PChar, CBattlefield* PBattlefield, uint8 LeaveCode)
{
    TracyZoneScoped;

    invokeBattlefieldEvent(PBattlefield->GetID(), "onBattlefieldLeave", PChar, PBattlefield, LeaveCode);
}

void OnBattlefieldKick(CCharEntity* PChar)
{
    TracyZoneScoped;

    CStatusEffect* status = PChar->StatusEffectContainer->GetStatusEffect(xi::StatusEffect::Battlefield);

    if (status != nullptr)
    {
        uint16 power = status->GetPower();

        invokeBattlefieldEvent(power, "onBattlefieldKick", PChar);
    }
}

/************************************************************************
 *                                                                       *
 *  Callback when you successfully register a BCNM                       *
 *  Called AFTER assigning BCNM status to all valid characters           *
 *  This callback is called only for the character initiating the        *
 *  registration, and after CBattlefield:init() procedure                *
 *                                                                       *
 ************************************************************************/
void OnBattlefieldRegister(CCharEntity* PChar, CBattlefield* PBattlefield)
{
    TracyZoneScoped;

    invokeBattlefieldEvent(PBattlefield->GetID(), "onBattlefieldRegister", PChar, PBattlefield);
}

/************************************************************************
 *                                                                       *
 *  Called when BCNM is destroyed (cleanup)                              *
 *                                                                       *
 ************************************************************************/
void OnBattlefieldDestroy(CBattlefield* PBattlefield)
{
    TracyZoneScoped;

    invokeBattlefieldEvent(PBattlefield->GetID(), "onBattlefieldDestroy", PBattlefield);
}

void DisallowRespawn(uint32 mobid, bool allowRespawn)
{
    TracyZoneScoped;

    CMobEntity* PMob = (CMobEntity*)zoneutils::GetEntity(mobid, TYPE_MOB);
    if (PMob != nullptr)
    {
        PMob->m_AllowRespawn = !allowRespawn;
    }
    else
    {
        ShowDebug("DisallowRespawn: mob <%u> not found", mobid);
    }
}

/************************************************************************
 *                                                                       *
 *  Get Mob Respawn Time in seconds by Mob ID.                           *
 *                                                                       *
 ************************************************************************/

uint32 GetMobRespawnTime(uint32 mobid)
{
    TracyZoneScoped;

    CMobEntity* PMob = (CMobEntity*)zoneutils::GetEntity(mobid, TYPE_MOB);

    if (PMob != nullptr)
    {
        return static_cast<uint32>(timer::count_seconds(PMob->m_RespawnTime));
    }

    ShowError("luautils::GetMobAction: mob <%u> was not found", mobid);
    return 0;
}

/************************************************************************
 *   Gets a list of players that have fished in the last specified mins *
 *   where the specified param is between 1 and 60 mins                 *
 ************************************************************************/

sol::table GetRecentFishers(uint16 minutes)
{
    // limit the lookback time to prevent huge queries
    uint16 lookbackTime = std::clamp<uint32>(minutes, 1, 60);

    sol::table  fishers = lua.create_table();
    const char* Query   = "SELECT cv.charid, c.charname, stats.mlvl, z.name, COALESCE(cs.value, 0) / 10 as skill "
                          "FROM char_vars cv "
                          "LEFT JOIN chars c ON c.charid  = cv.charid "
                          "LEFT JOIN char_skills cs ON cs.charid = cv.charid AND cs.skillid = 48 "
                          "INNER JOIN char_stats stats ON stats.charid = c.charid "
                          "INNER JOIN zone_settings z ON z.zoneid = c.pos_zone "
                          "WHERE "
                          "varname = '[Fish]LastCastTime' AND "
                          "FROM_UNIXTIME(cv.value) > NOW() - INTERVAL ? MINUTE "
                          "ORDER BY z.name, z.name, stats.mlvl, skill";

    const auto rset = db::preparedStmt(Query, lookbackTime);
    if (rset && rset->rowsCount())
    {
        while (rset->next())
        {
            auto fisher          = lua.create_table();
            auto charId          = rset->get<uint32>(0);
            fisher["playerName"] = rset->get<std::string>(1);
            fisher["jobLevel"]   = rset->get<uint32>(2);
            fisher["zoneName"]   = rset->get<std::string>(3);
            fisher["skill"]      = rset->get<uint32>(4);
            fishers[charId]      = fisher;
        }
    }

    return fishers;
}

std::string GetServerMessage(uint8 language)
{
    TracyZoneScoped;

    return callGlobal<std::string>("xi.server.getServerMessage", language);
}

/************************************************************************
 *                                                                       *
 *  Creates an item object of the type specified by the itemID.          *
 *  This item is ephemeral, and doesn't exist in-game but can and should *
 *  be used to lookup item information or access item functions when     *
 *  only the ItemID is known.                                            *
 *                                                                       *
 *  ## These items should be used to READ ONLY!                          *
 *  ## Should lua functions be written which modify items, care must be  *
 *     taken to ensure these are NEVER modified.                         *
 *                                                                       *
 *  example: local item = GetReadOnlyItem(16448)                         *
 *           item:getName()                 --Bronze Dagger              *
 *           item:isTwoHanded()             --False                      *
 *                                                                       *
 ************************************************************************/

auto GetReadOnlyItem(uint32 id) -> const CItem*
{
    TracyZoneScoped;

    return xi::items::lookup(id);
}

CAbility* GetAbility(uint16 id)
{
    TracyZoneScoped;

    return ability::GetAbility(id);
}

CSpell* GetSpell(uint16 id)
{
    TracyZoneScoped;

    return spell::GetSpell(static_cast<SpellID>(id));
}

sol::table NearLocation(const sol::table& table, float radius, float theta)
{
    TracyZoneScoped;

    position_t center;
    center.x        = table.get<float>("x");
    center.y        = table.get<float>("y");
    center.z        = table.get<float>("z");
    center.rotation = table.get<uint8>("rot");

    position_t pos = nearPosition(center, radius, theta);

    sol::table nearPos = lua.create_table();
    nearPos["x"]       = pos.x;
    nearPos["y"]       = pos.y;
    nearPos["z"]       = pos.z;

    return nearPos;
}

sol::table GetFurthestValidPosition(CLuaBaseEntity* fromTarget, float distance, float theta)
{
    if (!fromTarget || !fromTarget->GetBaseEntity())
    {
        ShowError("luautils::GetFurthestValidPosition: fromTarget is null or invalid");
        return sol::lua_nil;
    }

    CBaseEntity* entity = fromTarget->GetBaseEntity();
    position_t   pos    = nearPosition(entity->loc.p, distance, theta);

    const auto validPos = entity->loc.zone->navMesh()->findFurthestValidPoint(entity->loc.p, pos);
    if (!validPos)
    {
        return sol::lua_nil;
    }

    sol::table outPos = lua.create_table();
    outPos["x"]       = validPos->x;
    outPos["y"]       = validPos->y;
    outPos["z"]       = validPos->z;

    return outPos;
}

void OnPlayerDeath(CCharEntity* PChar)
{
    TracyZoneScoped;

    callGlobal<void>("xi.player.onPlayerDeath", PChar);
}

void OnPlayerLevelUp(CCharEntity* PChar)
{
    TracyZoneScoped;

    callGlobal<void>("xi.player.onPlayerLevelUp", PChar);
}

void OnPlayerLevelDown(CCharEntity* PChar)
{
    TracyZoneScoped;

    callGlobal<void>("xi.player.onPlayerLevelDown", PChar);
}

void OnPlayerMount(CCharEntity* PChar)
{
    TracyZoneScoped;

    callGlobal<void>("xi.player.onPlayerMount", PChar);
}

void OnPlayerEmote(CCharEntity* PChar, Emote EmoteID)
{
    TracyZoneScoped;

    callGlobal<void>("xi.player.onPlayerEmote", PChar, static_cast<uint8>(EmoteID));
}

void OnPlayerVolunteer(CCharEntity* PChar, const std::string& text)
{
    TracyZoneScoped;

    callGlobal<void>("xi.player.onPlayerVolunteer", PChar, text);
}

bool OnChocoboDig(CCharEntity* PChar)
{
    TracyZoneScoped;

    return callGlobal<bool>("xi.chocoboDig.start", PChar);
}

// Loads a Lua function with a fallback hierarchy
//
// 1) 1st try: PChar->currentEvent->scriptFile
// 2) 2nd try: The instance script if the player is in one
// 3) 3rd try: The battlefield script if the player is in one
// 4) 4th try: The zone script for the zone the player is in
sol::function LoadEventScript(CCharEntity* PChar, const char* functionName)
{
    TracyZoneScoped;

    if (auto funcFromChar = getCachedFileFunction(PChar->currentEvent->scriptFile, functionName); funcFromChar.valid())
    {
        return funcFromChar;
    }

    if (PChar->PInstance)
    {
        const auto instanceFilename = fmt::format(
            "./scripts/zones/{}/instances/{}",
            PChar->PInstance->GetZone()->getName(),
            PChar->PInstance->GetName());

        if (auto funcFromInstance = getCachedFileFunction(instanceFilename, functionName); funcFromInstance.valid())
        {
            return funcFromInstance;
        }
    }

    const auto zoneFilename = fmt::format("./scripts/zones/{}/Zone.lua", PChar->loc.zone->getName());
    if (auto funcFromZone = getCachedFileFunction(zoneFilename, functionName); funcFromZone.valid())
    {
        return funcFromZone;
    }

    return sol::lua_nil;
}

uint16 GetDespoilDebuff(uint16 itemId)
{
    TracyZoneScoped;

    const auto rset = db::preparedStmt("SELECT effectId FROM despoil_effects WHERE itemId = ? LIMIT 1", itemId);
    if (rset && rset->rowsCount() && rset->next())
    {
        return rset->get<uint16>("effectId");
    }

    return 0;
}

void OnFurniturePlaced(CCharEntity* PChar, CItemFurnishing* PItem)
{
    TracyZoneScoped;

    auto name = PItem->getName();

    auto onFurniturePlaced = lua["xi"]["items"][name]["onFurniturePlaced"];
    if (!onFurniturePlaced.valid())
    {
        return;
    }

    auto result = onFurniturePlaced(PChar);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onFurniturePlaced: %s", err.what());
        ReportErrorToPlayer(PChar, err.what());
        return;
    }
}

void OnFurnitureRemoved(CCharEntity* PChar, CItemFurnishing* PItem)
{
    TracyZoneScoped;

    auto name = PItem->getName();

    auto onFurnitureRemoved = lua["xi"]["items"][name]["onFurnitureRemoved"];
    if (!onFurnitureRemoved.valid())
    {
        return;
    }

    auto result = onFurnitureRemoved(PChar);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::onFurnitureRemoved: %s", err.what());
        ReportErrorToPlayer(PChar, err.what());
        return;
    }
}

uint16 SelectDailyItem(CLuaBaseEntity* PLuaBaseEntity, uint8 dial)
{
    TracyZoneScoped;

    CCharEntity* player = dynamic_cast<CCharEntity*>(PLuaBaseEntity->GetBaseEntity());
    return daily::SelectItem(player, dial);
}

std::string SetCustomMenuContext(CCharEntity* PChar, sol::table table)
{
    customMenuContext[PChar->id] = table;

    auto onStart = table["onStart"];
    if (onStart.valid())
    {
        onStart(PChar);
    }

    auto escape = [](const std::string& s)
    {
        return fmt::format("\"{}\"", s);
    };

    std::string outStr;

    // Title
    outStr += escape(table["title"].get<std::string>());

    // Options
    for (auto& entry : table["options"].get<sol::table>())
    {
        outStr += escape(entry.second.as<sol::table>()[1]);
    }

    return outStr;
}

bool HasCustomMenuContext(CCharEntity* PChar)
{
    auto context = customMenuContext.find(PChar->id);
    return context != customMenuContext.end();
}

void HandleCustomMenu(CCharEntity* PChar, const std::string& selection)
{
    /*
    Japanese Responses:
        現在イベント中です。このgmtellは無効です。
        現在4つのgmtellを受け付けています。このgmtellは無効です。
        GMTELL(%s):質問(%s):結果(イベントが起動したためキャンセル)
        GMTELL(%s):質問(%s):結果(キャンセル)
        GMTELL(%s):質問(%s):結果(%s)

    English Responses:
        Currently in an event. This GMTELL was invalidated.
        Currently four GMTELL's have been received. This GMTELL was invalidated.
        GMTELL(%s): Question(%s): Result (Canceled due to event activation.)
        GMTELL(%s): Question(%s): Result (Canceled.)
        GMTELL(%s): Question(%s): Result (%s)

    French Responses:
        Evénement en cours. Ce GMTELL a été invalidé.
        Quatre GMTELL ont été reçus. Ce GMTELL a été invalidé.
        GMTELL(%s) : Question(%s) : Résultat (annulé pour cause d'activation d'événement)
        GMTELL(%s) : Question(%s) : Résultat (annulé)
        GMTELL(%s) : Question(%s) : Résultat (%s)

    German Responses:
        Es wird derzeit ein Ereignis ausgeführt. Dieser SLRUF ist nicht gültig.
        Er wurden vier SLRUFe empfangen. Dieser SLRUF ist nicht gültig.
        SLRUF(%s): Frage(%s): Ergebnis (Wegen Auslösen eines Ereignisses abgebrochen.)
        SLRUF(%s): Frage(%s): Ergebnis (Abgebrochen.)
        SLRUF(%s): Frage(%s): Ergebnis (%s)
    */

    if (selection.empty())
    {
        ShowWarning(fmt::format("Custom menu for {} was provided an empty string.", PChar->name));
        return;
    }

    // Messages used to denote the player cancelled the GM tell manually..
    const std::vector<std::string> cancelMsgs = {
        // JP: GMTELL(%s):質問(%s):結果(キャンセル)
        "\x3A\x8C\x8B\x89\xCA\x28\x83\x4C\x83\x83\x83\x93\x83\x5A\x83\x8B\x29",

        // NA: GMTELL(%s): Question(%s): Result (Canceled.)
        "\x3A\x20\x52\x65\x73\x75\x6C\x74\x20\x28\x43\x61\x6E\x63\x65\x6C\x65\x64\x2E\x29",
    };

    // Messages used to denote the player cancelled the GM tell automatically due to an event or other conditions..
    const std::vector<std::string> eventCancelMsgs = {
        // JP: 現在イベント中です。このgmtellは無効です。
        "\x8C\xBB\x8D\xDD\x83\x43\x83\x78\x83\x93\x83\x67\x92\x86\x82\xC5\x82\xB7\x81\x42\x82\xB1\x82\xCC\x67\x6D\x74\x65\x6C\x6C\x82\xCD\x96\xB3\x8C\xF8\x82\xC5\x82\xB7\x81\x42",
        // JP: 現在4つのgmtellを受け付けています。このgmtellは無効です。
        "\x8C\xBB\x8D\xDD\x34\x82\xC2\x82\xCC\x67\x6D\x74\x65\x6C\x6C\x82\xF0\x8E\xF3\x82\xAF\x95\x74\x82\xAF\x82\xC4\x82\xA2\x82\xDC\x82\xB7\x81\x42\x82\xB1\x82\xCC\x67\x6D\x74\x65\x6C\x6C\x82\xCD\x96\xB3\x8C\xF8\x82\xC5\x82\xB7\x81\x42",
        // JP: GMTELL(%s):質問(%s):結果(イベントが起動したためキャンセル)
        "\x3A\x8C\x8B\x89\xCA\x28\x83\x43\x83\x78\x83\x93\x83\x67\x82\xAA\x8B\x4E\x93\xAE\x82\xB5\x82\xBD\x82\xBD\x82\xDF\x83\x4C\x83\x83\x83\x93\x83\x5A\x83\x8B\x29",

        // NA: Currently in an event. This GMTELL was invalidated.
        "\x43\x75\x72\x72\x65\x6E\x74\x6C\x79\x20\x69\x6E\x20\x61\x6E\x20\x65\x76\x65\x6E\x74\x2E\x20\x54\x68\x69\x73\x20\x47\x4D\x54\x45\x4C\x4C\x20\x77\x61\x73\x20\x69\x6E\x76\x61\x6C\x69\x64\x61\x74\x65\x64\x2E",
        // NA: Currently four GMTELL's have been received. This GMTELL was invalidated.
        "\x43\x75\x72\x72\x65\x6E\x74\x6C\x79\x20\x66\x6F\x75\x72\x20\x47\x4D\x54\x45\x4C\x4C\x27\x73\x20\x68\x61\x76\x65\x20\x62\x65\x65\x6E\x20\x72\x65\x63\x65\x69\x76\x65\x64\x2E\x20\x54\x68\x69\x73\x20\x47\x4D\x54\x45\x4C\x4C\x20\x77\x61\x73\x20\x69\x6E\x76\x61\x6C\x69\x64\x61\x74\x65\x64\x2E",
        // NA: GMTELL(%s): Question(%s): Result (Canceled due to event activation.)
        "\x3A\x20\x52\x65\x73\x75\x6C\x74\x20\x28\x43\x61\x6E\x63\x65\x6C\x65\x64\x20\x64\x75\x65\x20\x74\x6F\x20\x65\x76\x65\x6E\x74\x20\x61\x63\x74\x69\x76\x61\x74\x69\x6F\x6E\x2E\x29",
    };

    const auto wasCancelled = std::any_of(
        cancelMsgs.begin(), cancelMsgs.end(), [&selection](const auto& s)
        {
            return selection.find(s) != selection.npos;
        });

    const auto wasCancelledEvent = std::any_of(
        eventCancelMsgs.begin(), eventCancelMsgs.end(), [&selection](const auto& s)
        {
            return selection.find(s) != selection.npos;
        });

    const auto context = customMenuContext.find(PChar->id) != customMenuContext.end()
                             ? customMenuContext[PChar->id]
                             : sol::table{};

    if (!context.valid())
    {
        ShowError("luautils::HandleCustomMenu: no context for player %s", PChar->name.c_str());
        return;
    }

    if (wasCancelled || wasCancelledEvent)
    {
        auto onCancelled = context["onCancelled"];
        if (onCancelled.valid())
        {
            onCancelled(PChar, wasCancelledEvent);
        }
    }
    else
    {
        const std::string resultJp = "\x3A\x8C\x8B\x89\xCA\x28";
        const std::string resultNa = "\x3A\x20\x52\x65\x73\x75\x6C\x74\x20\x28";

        std::string result = selection.find(resultJp) != selection.npos ? selection.substr(selection.find(resultJp) + resultJp.size()) : "";
        if (result.empty())
        {
            result = selection.find(resultNa) != selection.npos ? selection.substr(selection.find(resultNa) + resultNa.size()) : "";
        }

        if (!result.empty())
        {
            result.pop_back();
        }

        auto optionsProxy = context["options"];
        if (optionsProxy.get_type() != sol::type::table)
        {
            ShowError("luautils::HandleCustomMenu: options is not a table for player %s", PChar->name.c_str());
        }
        else
        {
            try
            {
                for (const auto& entry : optionsProxy.get<sol::table>())
                {
                    if (entry.second.get_type() == sol::type::table)
                    {
                        auto table    = entry.second.as<sol::table>();
                        auto nameProxy = table[1];
                        auto funcProxy = table[2];

                        if (nameProxy.get_type() != sol::type::string)
                        {
                            continue;
                        }

                        auto name = nameProxy.get<std::string>();
                        if (result.compare(name) == 0)
                        {
                            if (funcProxy.get_type() != sol::type::function)
                            {
                                ShowError("luautils::HandleCustomMenu: option '%s' has no function", name.c_str());
                                break;
                            }
                            auto func       = funcProxy.get<sol::function>();
                            auto menuResult = func(PChar);
                            if (!menuResult.valid())
                            {
                                sol::error err = menuResult;
                                ShowError("Menu error: %s", err.what());
                                ReportErrorToPlayer(PChar, err.what());
                            }
                            break;
                        }
                    }
                }
            }
            catch (const std::exception& e)
            {
                ShowError("luautils::HandleCustomMenu C++ exception: %s", e.what());
            }
            catch (...)
            {
                ShowError("luautils::HandleCustomMenu unknown C++ exception");
            }
        }
    }

    auto onEnd = context["onEnd"];
    if (onEnd.valid())
    {
        onEnd(PChar);
    }

    customMenuContext.erase(PChar->id);
}

SendToDBoxReturnCode SendItemToDeliveryBox(const std::string& playerName, uint16 itemId, uint32 quantity, const std::string& senderText)
{
    uint32 playerID = charutils::getCharIdFromName(playerName);
    if (playerID == 0)
    {
        return SendToDBoxReturnCode::PLAYER_NOT_FOUND;
    }

    auto isGil = itemId == 65535;

    // Check to confirm that the item legitimately exists
    // exclude gil as gil does not have an item pointer
    auto* PItem = xi::items::lookup(itemId);
    if (PItem == nullptr && !isGil)
    {
        return SendToDBoxReturnCode::ITEM_NOT_FOUND;
    }

    // default stack size of gil
    uint32 stackSize = 999999999;
    // if not gil then get the actual stack size
    if (!isGil)
    {
        stackSize = PItem->getStackSize();
    }

    bool quantityMoreThanStackSize = quantity > stackSize;

    // limit the quantity to the stack size of the item
    quantity = std::clamp<uint32>(quantity, 1, stackSize);

    const bool success = db::transaction(
        [&]()
        {
            const auto rset = db::preparedStmt(
                "INSERT INTO delivery_box (charid, box, itemid, quantity, senderid, sender) VALUES (?, ?, ?, ?, ?, ?)",
                playerID,
                1,
                itemId,
                quantity,
                playerID,
                senderText);

            if (!rset)
            {
                throw std::runtime_error(fmt::format("Failed to insert item into delivery box for player: {} ({}), itemId: {}", playerName, playerID, itemId));
            }
        });
    if (!success)
    {
        return SendToDBoxReturnCode::QUERY_ERROR;
    }

    if (quantityMoreThanStackSize)
    {
        return SendToDBoxReturnCode::SUCCESS_LIMITED_TO_STACK_SIZE;
    }
    else
    {
        return SendToDBoxReturnCode::SUCCESS;
    }
}

uint16 GetItemIDByName(const std::string& name)
{
    uint16 id   = 0;
    auto   rset = db::preparedStmt("SELECT itemid FROM item_basic WHERE name LIKE ? OR sortname LIKE ?", name, name);

    const uint16 rowCount = (rset && rset->rowsCount()) ? static_cast<uint16>(rset->rowsCount()) : 0U;

    if (rset && rowCount == 1) // Found a single result
    {
        while (rset->next())
        {
            id = rset->get<uint16>("itemid");
        }
    }
    else if (rset && rowCount > 1)
    {
        // 0xFFFF is gil, so we will always return a value less than that as a warning
        id = 0xFFFF - rowCount + 1;
    }

    return id;
}

CBaseEntity* GenerateDynamicEntity(CZone* PZone, CInstance* PInstance, sol::table table)
{
    CBaseEntity* PEntity = nullptr;
    if (table.get_or<uint8>("objtype", TYPE_NPC) == TYPE_NPC)
    {
        PEntity       = new CNpcEntity();
        PEntity->name = "DefaultName";
    }
    else
    {
        // templateName (a zone mobs.yaml template, e.g. "Goblin_Mugger") is the
        // modern path - most zones' per-zone trash-mob mob_groups rows have
        // been pruned in favour of mobs.yaml, so groupId/groupZoneId now
        // resolves to nothing for them. groupId/groupZoneId stays supported
        // unchanged for any caller still pointing at a surviving mob_groups
        // row (mostly NM/unique content) - a caller passes one or the other,
        // never both.
        auto templateName = table.get_or<std::string>("templateName", "");

        if (!templateName.empty())
        {
            // templateZoneId lets a mob borrow a template from a DIFFERENT
            // zone's mobs.yaml than the one it spawns into (mirrors the old
            // groupZoneId's cross-zone use) - defaults to the spawning zone.
            auto templateZoneId = PZone->GetID();
            if (const sol::optional<uint32> explicitZoneId = table["templateZoneId"]; explicitZoneId.has_value())
            {
                templateZoneId = static_cast<xi::ZoneId>(*explicitZoneId);
            }

            PEntity = mobutils::InstantiateDynamicMobFromTemplate(templateName, templateZoneId);
        }
        else
        {
            auto groupId     = table.get_or<uint32>("groupId", 0);
            auto groupZoneId = static_cast<xi::ZoneId>(table.get_or<uint32>("groupZoneId", 0));

            PEntity = mobutils::InstantiateDynamicMob(groupId, groupZoneId, PZone->GetID());
        }
    }

    // This can happen if the Target's Zone ID is invalid.
    if (PEntity == nullptr)
    {
        ShowWarning("Failed to insert Dynamic Entity.");
        return nullptr;
    }

    // NOTE: Mob allegiance is the default for NPCs
    PEntity->allegiance = static_cast<xi::Allegiance>(table.get_or<uint8>("allegiance", xi::Allegiance::Mob));

    if (PInstance)
    {
        PInstance->AssignDynamicTargIDandLongID(PEntity);
        PEntity->PInstance = PInstance;
    }
    else
    {
        PZone->GetZoneEntities()->AssignDynamicTargIDandLongID(PEntity);
    }

    PEntity->loc.p.rotation = table.get_or<uint8>("rotation", 0);
    PEntity->loc.p.x        = table.get_or<float>("x", 0.01);
    PEntity->loc.p.y        = table.get_or<float>("y", 0.01);
    PEntity->loc.p.z        = table.get_or<float>("z", 0.01);
    PEntity->loc.p.moving   = 0;

    auto name = table.get_or<std::string>("name", "");
    if (name.empty())
    {
        ShowWarning("Trying to spawn dynamic entity without a name! (%s - %s)",
                    PEntity->getName(),
                    PZone->getName());

        // If the name hasn't been provided, use "DefaultName" for NPCs, and whatever comes from the mob_pool for Mobs
        name = PEntity->name;
    }

    auto lookupName = "DE_" + name;

    PEntity->name       = lookupName;
    PEntity->packetName = table.get_or<std::string>("packetName", name);

    PEntity->isRenamed = true;

    PEntity->m_bReleaseTargIDOnDisappear = table["releaseIdOnDisappear"].get_or(false);

    auto typeKey    = (PEntity->objtype == TYPE_NPC) ? "npcs" : "mobs";
    auto cacheEntry = lua[sol::create_if_nil]["xi"]["zones"][PZone->getName()][typeKey][lookupName];

    // Bind any functions that are passed in
    for (auto& [entryKey, entryValue] : table)
    {
        if (entryValue.get_type() == sol::type::function)
        {
            cacheEntry[entryKey] = entryValue.as<sol::function>();
        }
    }

    // Look must be set _before_ inserting the entity into the zone,
    // else equipped NPCs/Mobs will be invisible.
    if (table["look"].get_type() == sol::type::number)
    {
        PEntity->SetModelId(table.get<uint16>("look"));
    }
    else if (table["look"].get_type() == sol::type::string)
    {
        auto lookStr  = table.get<std::string>("look");
        PEntity->look = stringToLook(lookStr);
    }

    if (auto* PNpc = dynamic_cast<CNpcEntity*>(PEntity))
    {
        PNpc->namevis     = static_cast<xi::NameVis>(table.get_or<uint8>("namevis", 0));
        PNpc->status      = xi::Status::Normal;
        PNpc->name_prefix = 32;

        // TODO: Does this even work?
        PNpc->setWidescan(table.get_or<uint8>("widescan", 1));

        auto flags    = static_cast<xi::EntityFlags>(table.get_or<uint32>("entityFlags", 0));
        PNpc->m_flags = flags == xi::EntityFlags::None ? PNpc->m_flags : flags;

        // Ensure that the npc is triggerable if onTrigger is passed in
        auto onTrigger = table["onTrigger"].get_or<sol::function>(sol::lua_nil);
        if (onTrigger.valid())
        {
            PNpc->setTriggerable(true);
        }

        PZone->InsertNPC(PNpc);
    }
    else if (auto* PMob = dynamic_cast<CMobEntity*>(PEntity))
    {
        auto mixins = table["mixins"].get_or<sol::table>(sol::lua_nil);
        if (mixins.valid())
        {
            // Use the global function "applyMixins"
            auto result = lua["applyMixins"](PMob, mixins);
            if (!result.valid())
            {
                sol::error err = result;
                ShowError("applyMixins: %s: %s", PMob->name.c_str(), err.what());
            }
        }

        // Allow for overrides of defaults on TYPE_MOB
        // If no value is specified, mob_groups.sql values are used
        const auto minLevel = table["minLevel"].get_or<uint8>(0);
        if (minLevel > 0)
        {
            PMob->m_minLevel = minLevel;
        }
        else
        {
            // If there is no level set default to 255
            ShowError("luautils::GenerateDynamicEntity: No minLevel set for mob %s in zone %s. Defaulting to 255.", PMob->name.c_str(), PZone->getName().c_str());
            PMob->m_minLevel = 255;
        }

        const auto maxLevel = table["maxLevel"].get_or<uint8>(0);
        if (maxLevel > 0)
        {
            PMob->m_maxLevel = maxLevel;
        }
        else
        {
            // If there is no level set default to 255
            ShowError("luautils::GenerateDynamicEntity: No maxLevel set for mob %s in zone %s. Defaulting to 255.", PMob->name.c_str(), PZone->getName().c_str());
            PMob->m_maxLevel = 255;
        }

        const auto dropId = table["dropId"].get_or<uint16>(0);
        if (dropId > 0)
        {
            PMob->m_DropID = dropId;
        }

        const auto skillList = table["skillList"].get_or<uint16>(0);
        if (skillList > 0)
        {
            PMob->m_MobSkillList = skillList;
            PMob->setMobMod(xi::MobMod::SkillList, skillList);
        }

        const auto spellList = table["spellList"].get_or<uint16>(0);
        if (spellList > 0)
        {
            mobutils::SetSpellList(PMob, spellList);
        }

        const auto respawn = table["respawn"].get_or<uint32>(0);
        if (respawn > 0)
        {
            if (PMob->m_bReleaseTargIDOnDisappear)
            {
                ShowWarning("luautils::GenerateDynamicEntity: %s in zone %s asks for respawn but also releaseIdOnDisappear. It will not respawn.",
                            PMob->name.c_str(),
                            PZone->getName().c_str());
            }

            PMob->m_RespawnTime  = std::chrono::seconds(respawn);
            PMob->m_AllowRespawn = true;
        }
        else
        {
            PMob->m_AllowRespawn = false;
        }

        const auto spawnType = table["spawnType"].get_or<uint16>(0);
        if (spawnType > 0)
        {
            PMob->m_SpawnType = static_cast<xi::SpawnType>(spawnType);
        }

        const auto modelSize = table["modelSize"].get_or<uint8>(0);
        if (modelSize > 0)
        {
            PMob->modelSize = std::clamp<uint8>(modelSize, 0, 3);
        }

        const auto modelHitboxSize = table["modelHitboxSize"].get_or<float>(0);
        if (modelHitboxSize > 0)
        {
            PMob->modelHitboxSize = std::max(modelHitboxSize, 0.0f);
        }

        luautils::OnEntityLoad(PMob);

        luautils::OnMobInitialize(PMob);
        if (PInstance)
        {
            PInstance->FindPartyForMob(PMob);
        }
        else
        {
            PZone->FindPartyForMob(PMob);
        }
        luautils::ApplyMixins(PMob);
        luautils::ApplyZoneMixins(PMob);

        PMob->saveModifiers();
        PMob->saveMobModifiers();

        PMob->m_isAggroable = table["isAggroable"].get_or(false);

        PMob->spawnAnimation = table["specialSpawnAnimation"].get_or(false) ? xi::SpawnAnimation::Special : xi::SpawnAnimation::Normal;

        auto flags    = static_cast<xi::EntityFlags>(table.get_or<uint32>("entityFlags", 0));
        PMob->m_flags = flags == xi::EntityFlags::None ? PMob->m_flags : flags;

        // Ensure mobs get a function for onMobDeath
        auto onMobDeath = table["onMobDeath"].get<sol::function>();
        if (!onMobDeath.valid())
        {
            // TODO: Using an empty C++ lambda here wasn't working.
            // Figure out why and fix.
            cacheEntry["onMobDeath"] = lua.safe_script("return function() end");
        }

        PZone->InsertMOB(PMob);
    }

    PEntity->updatemask |= UPDATE_ALL_CHAR;

    return PEntity;
}

// Fishing Contest utilities
auto GetFishingContest() -> sol::table
{
    sol::table table = lua.create_table();

    table["status"]     = fishingcontest::GetContestStatus();
    table["criteria"]   = fishingcontest::GetContestCriteria();
    table["measure"]    = fishingcontest::GetContestMeasure();
    table["fishid"]     = fishingcontest::GetContestFish();
    table["starttime"]  = fishingcontest::GetContestStartTime();
    table["changetime"] = fishingcontest::GetContestChangeTime();

    return table;
}

void InitNewFishingContest()
{
    // This function will destroy the current contest and start a new one
    fishingcontest::InitNewContest();
}

void SetContestParameters(uint16 fishId, uint8 measure, uint8 criteria)
{
    // Note: Validation of fish item id should be done in lua, since the fish table is also in lua
    fishingcontest::SetContestFish(fishId);
    fishingcontest::SetContestMeasure(static_cast<FISHING_CONTEST_MEASURE>(measure));
    fishingcontest::SetContestCriteria(static_cast<FISHING_CONTEST_CRITERIA>(criteria));
}

void ProgressFishingContest()
{
    // This function will get called every tick when automatic progression is enabled
    fishingcontest::ProgressContest();
}

void InitializeFishingContestSystem()
{
    // IMPORTANT: This should only be called on the Zone Init in Selbina
    // Do not run this from multiple server instances
    if (g_PZoneList[xi::ZoneId::Selbina] != nullptr)
    {
        fishingcontest::InitializeFishingContestSystem();
    }
    else
    {
        ShowWarning("Attempted to initialize fishing contest from outside of Selbina.");
    }
}

auto GetSynergyRecipeByID(uint32 id) -> sol::table
{
    auto maybeResult = synergyutils::GetSynergyRecipeByID(id);
    if (!maybeResult.has_value())
    {
        return sol::lua_nil;
    }
    const auto& result = *maybeResult;

    sol::table table = lua.create_table();

    table["id"]                    = result.id;
    table["primary_skill"]         = result.primary_skill;
    table["primary_rank"]          = result.primary_rank;
    table["secondary_skill"]       = result.secondary_skill;
    table["secondary_rank"]        = result.secondary_rank;
    table["tertiary_skill"]        = result.tertiary_skill;
    table["tertiary_rank"]         = result.tertiary_rank;
    table["cost_fire_fewell"]      = result.cost_fire_fewell;
    table["cost_ice_fewell"]       = result.cost_ice_fewell;
    table["cost_wind_fewell"]      = result.cost_wind_fewell;
    table["cost_earth_fewell"]     = result.cost_earth_fewell;
    table["cost_lightning_fewell"] = result.cost_lightning_fewell;
    table["cost_water_fewell"]     = result.cost_water_fewell;
    table["cost_light_fewell"]     = result.cost_light_fewell;
    table["cost_dark_fewell"]      = result.cost_dark_fewell;
    table["ingredient1"]           = result.ingredient1;
    table["ingredient2"]           = result.ingredient2;
    table["ingredient3"]           = result.ingredient3;
    table["ingredient4"]           = result.ingredient4;
    table["ingredient5"]           = result.ingredient5;
    table["ingredient6"]           = result.ingredient6;
    table["ingredient7"]           = result.ingredient7;
    table["ingredient8"]           = result.ingredient8;
    table["result"]                = result.result;
    table["resultHQ1"]             = result.resultHQ1;
    table["resultHQ2"]             = result.resultHQ2;
    table["resultHQ3"]             = result.resultHQ3;
    table["resultQty"]             = result.resultQty;
    table["resultHQ1Qty"]          = result.resultHQ1Qty;
    table["resultHQ2Qty"]          = result.resultHQ2Qty;
    table["resultHQ3Qty"]          = result.resultHQ3Qty;
    table["resultName"]            = result.resultName;

    return table;
}

auto GetSynergyRecipeByTrade(CLuaTradeContainer luaTradeContainer) -> sol::table
{
    auto tradeContainer = luaTradeContainer.GetTradeContainer();

    std::vector<uint16> itemIds;
    for (uint8 i = 0; i < 8; i++)
    {
        auto itemId = tradeContainer->getItemID(i);
        if (itemId == 0)
        {
            continue;
        }
        itemIds.push_back(itemId);
    }

    // We will sort now, because we want to insert zeroes at the end of the vector for lookup
    std::sort(itemIds.begin(), itemIds.end());

    // We will still need to fill out the call to GetSynergyRecipeByIngredients
    // with zeroes for empty slots.
    while (itemIds.size() < 8)
    {
        itemIds.push_back(0);
    }

    auto maybeResult = synergyutils::GetSynergyRecipeByIngredients(
        itemIds[0], itemIds[1], itemIds[2], itemIds[3], itemIds[4], itemIds[5], itemIds[6], itemIds[7]);
    if (!maybeResult.has_value())
    {
        return sol::lua_nil;
    }
    const auto& result = *maybeResult;

    sol::table table = lua.create_table();

    table["id"]                    = result.id;
    table["primary_skill"]         = result.primary_skill;
    table["primary_rank"]          = result.primary_rank;
    table["secondary_skill"]       = result.secondary_skill;
    table["secondary_rank"]        = result.secondary_rank;
    table["tertiary_skill"]        = result.tertiary_skill;
    table["tertiary_rank"]         = result.tertiary_rank;
    table["cost_fire_fewell"]      = result.cost_fire_fewell;
    table["cost_ice_fewell"]       = result.cost_ice_fewell;
    table["cost_wind_fewell"]      = result.cost_wind_fewell;
    table["cost_earth_fewell"]     = result.cost_earth_fewell;
    table["cost_lightning_fewell"] = result.cost_lightning_fewell;
    table["cost_water_fewell"]     = result.cost_water_fewell;
    table["cost_light_fewell"]     = result.cost_light_fewell;
    table["cost_dark_fewell"]      = result.cost_dark_fewell;
    table["ingredient1"]           = result.ingredient1;
    table["ingredient2"]           = result.ingredient2;
    table["ingredient3"]           = result.ingredient3;
    table["ingredient4"]           = result.ingredient4;
    table["ingredient5"]           = result.ingredient5;
    table["ingredient6"]           = result.ingredient6;
    table["ingredient7"]           = result.ingredient7;
    table["ingredient8"]           = result.ingredient8;
    table["result"]                = result.result;
    table["resultHQ1"]             = result.resultHQ1;
    table["resultHQ2"]             = result.resultHQ2;
    table["resultHQ3"]             = result.resultHQ3;
    table["resultQty"]             = result.resultQty;
    table["resultHQ1Qty"]          = result.resultHQ1Qty;
    table["resultHQ2Qty"]          = result.resultHQ2Qty;
    table["resultHQ3Qty"]          = result.resultHQ3Qty;
    table["resultName"]            = result.resultName;

    return table;
}

}; // namespace luautils
