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

#pragma once

//
// GOTCHA: Never index a Lua table (sol) with a std::string_view key, e.g. lua["xi"][view] or
// table[view].
// sol's lazy table_proxy stores the key by value (sol::detail::proxy_key_t). A std::string
// is stored as an owning copy, but a std::string_view is stored as a non-owning view, so the
// deferred lookup reads a key that is no longer valid. (sol DOES encode a string_view as a proper
// Lua string when it is actually pushed, the problem is the proxy key storage, not the encoding.)
//
// Always pass function/key names as const std::string& (or const char*), never std::string_view.
//

#include <common/cbasetypes.h>
#include <common/types/flag.h>
#include <common/types/maybe.h>

#include "data/enums/content.h"

#include <string>
#include <string_view>
#include <type_traits>

#include "common/lua.h"
extern sol::state lua;

// Sol compilation definitions are in the base CMakeLists file
// SOL_ALL_SAFETIES_ON = 1
// SOL_NO_CHECK_NUMBER_PRECISION = 1
#include "sol/sol.hpp"
#include "sol_bindings.h"

#include "common/xi.h"

#include "attack.h"
#include "items/item_equipment.h"
#include "spell.h"

#include "lua_ability.h"
#include "lua_action.h"
#include "lua_attack.h"
#include "lua_base_entity.h"
#include "lua_battlefield.h"
#include "lua_instance.h"
#include "lua_item.h"
#include "lua_mobskill.h"
#include "lua_petskill.h"
#include "lua_spell.h"
#include "lua_statuseffect.h"
#include "lua_trade_container.h"
#include "lua_trigger_area.h"
#include "lua_zone.h"

#include "data/datasets/zones/mobs/dataset.h"
#include "data/datasets/zones/npcs/dataset.h"

enum class SendToDBoxReturnCode : uint8
{
    SUCCESS                       = 0,
    SUCCESS_LIMITED_TO_STACK_SIZE = 1,
    PLAYER_NOT_FOUND              = 2,
    ITEM_NOT_FOUND                = 3,
    QUERY_ERROR                   = 4
};

class CAbility;
class CSpell;
class CBaseEntity;
class CBattleEntity;
class CAutomatonEntity;
class CPetEntity;
class CCharEntity;
class CBattlefield;
class CItem;
class CInstance;
class CMobSkill;
class CPetSkill;
class ITriggerArea;
class CStatusEffect;
class CTradeContainer;
class CItemPuppet;
class CItemWeapon;
class CItemEquipment;
class CItemFurnishing;
class CInstance;
class CWeaponSkill;
class CZone;
class CZoneInstance;

class CLuaAbility;
class CLuaAction;
class CLuaBaseEntity;
class CLuaBattlefield;
class CLuaInstance;
class CLuaItem;
class CLuaMobSkill;
class CLuaPetSkill;
class CLuaTriggerArea;
class CLuaSpell;
class CLuaStatusEffect;
class CLuaTradeContainer;
class CLuaZone;

struct action_t;
struct action_target_t;
struct action_result_t;

enum ConquestUpdate : uint8;
enum class Emote : uint8;

namespace luautils
{

namespace detail
{

// TODO:
// Instead of always taking a string of the form "xi.server.onTimeServerTick"
// and splitting it into parts, then using those parts to walk up the Lua
// global table, we can build a map of that string to the underlying sol::reference.
//
// This however comes with the cost of maintaining this map, and those sol::references
// keep the underlying objects alive, so we need to be careful about what we cache.

// auto findCachedObject(const std::string& objName) -> sol::reference;
// void cacheObject(const std::string& objName, sol::reference obj);
auto findGlobalLuaFunction(const std::string& funcName) -> sol::function;

// Whether a data lookup should create the entity's table, or report its absence.
using CreateEntityData = xi::Flag<struct CreateEntityDataTag>;

// The entity's data table itself. Kept in detail deliberately: handing a sol::table to general
// callers leaks Lua impl details.
auto getEntityDataTable(CBaseEntity* PEntity, CreateEntityData create) -> sol::table;

// Walk `table` along the given keys and convert the value at the end to T. Also in detail: the
// intermediate levels are sol::tables and must not escape.
template <typename T, typename Key, typename... Rest>
auto readEntityDataPath(const sol::table& table, const Key& key, const Rest&... rest) -> Maybe<T>;

} // namespace detail

//
// Lua lifetime
//

void init(IPP mapIPP, bool isRunningInCI);
void garbageCollectStep();
void garbageCollectFull();
void cleanup();

// Find and call a global function in Lua from C++.
//
// If the function is not found or an error occurs, an error message is printed to the console.
//
// Examples:
//
// ```cpp
// luautils::callGlobal<void>("xi.server.onTimeServerTick");
// luautils::callGlobal<void>("xi.player.onPlayerDeath", PChar);
// auto value = callGlobal<uint32>("xi.server.functionThatReturnsANumber");
// ```
//
// NOTE: This is slower (but safet) than looking up something manually like this:
//     : lua["xi"]["server"]["onTimeServerTick"]();
template <typename T, typename... Targs>
auto callGlobal(const std::string& funcName, Targs... args);

void TryReloadFilewatchList();

auto GetContainerFilenamesList() -> std::vector<std::string>;

//
// Lua script loading: read a file from disk into the Lua state, and look up the object it
// returned. Loading happens once per (re)load; the lookup walks the live Lua state.
//

void LoadLuaObjectFromFile(const std::string& filename, bool overwriteCurrentEntry = false);
auto GetLuaObjectFromFilename(const std::string& filename) -> sol::table;

//
// Cache: memoize resolved Lua functions (keyed by entity/spell/effect/file + function name) so we
// don't walk the Lua state on every call. The intermediate tables are never cached -- only the
// resolved functions. See LuaCache.
//

auto getEntityCachedFunction(CBaseEntity* PEntity, const std::string& funcName) -> sol::function;
auto getCachedFileFunction(const std::string& filename, const std::string& funcName) -> sol::function;

//
// Freeform per-entity Lua data
//

template <typename T, typename... Keys>
auto getEntityData(CBaseEntity* PEntity, const Keys&... keys) -> Maybe<T>;
void resetEntityData(CBaseEntity* PEntity);

void OnEntityLoad(CBaseEntity* PEntity);

void LoadExpDifficultyCurves(const sol::table& expToDifficultyTable, const uint8 incrediblyEasyPreyLevel, const uint16 incrediblyEasyPreyMinExp);

// Base experience values, indexed by [levelDifference + 44][(charLevel - 1) / 5] for level differences -44 to +15.
using ExperiencePointsTable = std::array<std::array<uint16, 20>, 60>;

struct CalcExpInput
{
    uint32 baseExp            = 0;
    uint8  mobDifficulty      = 0;
    uint8  memberLevel        = 0;
    uint8  highestMemberLevel = 0;
    uint8  partySize          = 0;
    uint32 memberTNL          = 0;
    uint32 highestMemberTNL   = 0;
    uint8  regionId           = 0;
    uint16 chainNumber        = 0;
    bool   chainActive        = false;
};

struct CalcExpResult
{
    uint32 exp         = 0;
    bool   wasChained  = false;
    uint16 chainWindow = 0;
};

auto SetupExperiencePoints() -> Maybe<ExperiencePointsTable>; // Validate functions and set up the base experience points table.
auto CalculateExperiencePoints(CCharEntity* PMember, CMobEntity* PMob, const CalcExpInput& input) -> Maybe<CalcExpResult>;

void PopulateIDLookupsByFilename(Maybe<std::string> maybeFilename = std::nullopt);

// Records the zone loader already parsed, so the id lookups do not read the files a second time.
// An optional record set is either there or it is not; the lookups only want the pointer.
template <class T>
auto pointerTo(const std::optional<T>& value) -> const T*
{
    if (!value)
    {
        return nullptr;
    }

    return &*value;
}

struct ZoneEntityRecords
{
    ZoneEntityRecords() = default;

    ZoneEntityRecords(const std::optional<xi::data::Npcs>& npcs, const std::optional<xi::data::Mobs>& mobs)
    : Npcs(pointerTo(npcs))
    , Mobs(pointerTo(mobs))
    {
    }

    const xi::data::Npcs* Npcs{};
    const xi::data::Mobs* Mobs{};
};

void PopulateIDLookupsByZone(Maybe<xi::ZoneId> maybeZoneId = std::nullopt, const ZoneEntityRecords& preloaded = {});

void SendEntityVisualPacket(uint32 npcId, const char* command);
void InitInteractionGlobal();
auto GetZone(xi::ZoneId zoneId) -> CZone*;
auto GetItemByID(uint32 itemId) -> const CItem*;
auto GetItemFlagsByID(uint32 itemId) -> ItemFlag;
auto GetItemLevelRequirementsByID(uint32 itemId) -> uint8;
auto GetItemJobsByID(uint32 itemId) -> uint32; // equipment job bitmask (bit job-1), 0 if not equipment
auto GetNPCByID(uint32 npcid, const sol::object& instanceObj) -> CBaseEntity*;
auto GetMobByID(uint32 mobid, const sol::object& instanceObj) -> CBaseEntity*;
auto GetEntityByID(uint32 mobid, const sol::object& instanceObj, const sol::object& arg3) -> CBaseEntity*;

void  WeekUpdateConquest(uint8 updateType);
uint8 GetRegionOwner(uint8 type);
uint8 GetRegionInfluence(uint8 type); // Return influence graphics
uint8 GetNationRank(uint8 nation);
uint8 GetConquestBalance();
bool  IsConquestAlliance();
void  SetRegionalConquestOverseers(uint8 regionID); // Update NPC Conquest Guard
void  SendLuaFuncStringToZone(xi::ZoneId requestingZoneId, xi::ZoneId executorZoneId, const std::string& str);

void UpdateSanrakusMobs(); // Update sanraku's (ZNM) subject of interest and recommended fauna
void ZNMPopPriceDecay();   // Price of ZNM pop items decay over time

auto GetReadOnlyItem(uint32 id) -> const CItem*; // Returns a read only lookup item object of the specified ID
auto GetAbility(uint16 id) -> CAbility*;
auto GetSpell(uint16 id) -> CSpell*;

auto SpawnMob(uint32 mobid, const sol::object& arg2, const sol::object& arg3) -> CBaseEntity*; // Spawn Mob By Mob Id - NMs, BCNM...
void DespawnMob(uint32 mobid, const sol::object& arg2);                                        // Despawn (Fade Out) Mob By Id
auto GetPlayerByName(const std::string& name) -> CBaseEntity*;
auto GetPlayerByID(uint32 pid) -> CBaseEntity*;

// World-population bots. A bot is a real CCharEntity on a real throwaway
// account, driven with no live network socket - see src/map/utils/botutils.h.
auto CreateBotCharacter(uint16 zoneId, float x, float y, float z, uint8 rotation, uint8 race, uint8 face, const std::string& name, uint8 job, uint8 size) -> uint32;
auto GetBotAppearance(uint32 charId) -> sol::object;
auto EditBotCharacter(uint32 charId, uint8 race, uint8 face, const std::string& name) -> bool;
auto SpawnBotCharacter(uint32 charId) -> CBaseEntity*;
void SetBotTravelLine(uint32 charId, uint32 zoneLineId);
bool IsBotStranded(uint32 charId);
bool IsBotWatched(uint32 charId);
void SetBotWatchNote(uint32 charId, std::string const& note);
void SetBotWatchCamp(uint32 charId, uint16 zoneId, sol::optional<float> x, sol::optional<float> y, sol::optional<float> z);
void DespawnBotCharacter(uint32 charId);
bool DeleteBotCharacter(uint32 charId);
bool IsBotCharacter(uint32 charId);
auto GetBotList() -> sol::table;
auto GetBotAnchor(uint32 charId) -> sol::object;
auto GetBotZoneLines(uint16 zoneId) -> sol::table;
auto GetBotNavRoute(uint16 zoneId, float x1, float y1, float z1, float x2, float y2, float z2) -> sol::table;
auto ZoneBotThroughLine(uint32 charId, uint32 zoneLineId) -> bool;
void SetBotAnchor(uint32 charId, float x, float y, float z);
void QueueBotLogin(uint32 charId);
sol::table GetBotFriendIds(uint32 charId, int32 minAffinity, sol::optional<uint8> limit);
auto GetBotRouteNextLine(uint16 fromZone, uint16 toZone, sol::optional<uint32> charId) -> sol::object;
auto GetBotRouteNextLineFrom(uint16 fromZone, uint16 toZone, float x, float y, float z) -> sol::object;
auto GetBotRouteWalkFrom(uint16 fromZone, uint16 toZone, float x, float y, float z) -> sol::object;
auto GetBotRouteToSpot(uint16 fromZone, uint16 toZone, float x, float y, float z, sol::optional<uint32> charId) -> sol::object; // next line toward a spot's side of a zone // yalms walked from a spot to toZone, nil = no way
auto GetBotLevelingZones(uint8 level, uint16 fromZone, uint8 maxHops, sol::optional<uint8> partySize, sol::optional<uint32> charId) -> sol::table;
auto GetBotHuntSpot(uint16 zoneId, uint8 level, sol::optional<uint8> partySize, sol::optional<sol::table> nearPos, sol::optional<sol::table> avoidPos, sol::optional<uint32> charId) -> sol::object;
auto GetBotHomeZone(uint8 nation, uint16 fromZone) -> uint16;
auto GetBotHomePoint(uint32 charId) -> sol::object;
auto GetBotSocialSpots(uint16 zoneId) -> sol::table;
auto ManageBotInventory(uint32 charId) -> sol::table;
auto GetBotItems(uint32 charId) -> sol::table;
auto FindBotTarget(uint32 charId, float radius, sol::optional<uint8> partySize, sol::optional<uint8> huntLevel) -> sol::object;
auto FindBotAttacker(uint32 charId) -> sol::object;
auto FindBotPartyThreat(uint32 charId, float radius) -> sol::object;
auto GetBotPartyAdds(uint32 charId, float radius) -> sol::table;
auto EngageBotTarget(uint32 charId, uint32 mobId) -> bool;
void SetBotHealing(uint32 charId, bool on);
auto LotBotTreasure(uint32 charId) -> uint8;
void SetBotLootClaim(uint32 charId, uint16 itemId, uint32 seconds);
void SetMobLootCouncil(uint32 mobId, uint32 leaderId, uint32 seconds);
void SetLootItemProxy(uint16 itemId, uint16 proxyId, uint16 proxyHqId);
auto GetCamClearance(uint16 zoneId, float x, float y, float z, float height, float maxDist, uint8 count) -> sol::table;
bool AcceptBotRaise(uint32 charId);
auto HomepointBot(uint32 charId) -> bool;
auto GetBotFreeSlots(uint32 charId) -> uint8;
auto StackBotItems(uint32 charId) -> uint8;
auto TossBotJunk(uint32 charId, uint32 maxValue, uint8 wantFree) -> uint8;
uint8 StowBotKeepers(uint32 charId, uint8 wantFree, sol::object insideMogHouse);
sol::table ClearOutBotStorage(uint32 charId, sol::object insideMogHouse);
sol::table GetBotAuctionCandidates(uint32 charId);
auto GetBotMissingScrolls(uint32 charId) -> sol::table;
sol::table FindBotAuctionScrolls(uint32 charId, uint32 maxPrice);
sol::table GetBotAuctionMarket(uint32 charId, uint16 itemId, bool stack);
sol::table GetBotAuctionListings(uint32 charId);
bool       ListBotAuctionItem(uint32 charId, uint8 location, uint8 slot, uint32 price, bool stack);
bool       CancelBotAuction(uint32 charId, uint16 itemId, bool stack, uint32 price);
sol::table FindBotAuctionUpgrades(uint32 charId, uint32 maxPrice);
uint32     BuyBotAuctionItem(uint32 charId, uint16 itemId, bool stack, uint32 maxPrice);
sol::table CollectBotDeliveries(uint32 charId);
auto ListBazaarItem(uint32 charId, uint8 location, uint8 slot, uint32 price, sol::optional<bool> junk) -> uint32;
auto GetBazaarListings(sol::optional<uint16> itemId, sol::optional<uint32> limit) -> sol::table;
auto BuyBazaarItem(uint32 charId, uint32 listingId, uint32 maxPrice) -> uint32;
auto CloseBazaarListing(uint32 listingId, uint8 status) -> bool;
auto EvaluateBotBazaarItem(uint32 charId, uint32 listingId) -> float;
auto GetBotAugmentedItems(uint32 charId) -> sol::table;
auto GetBazaarDemand(uint16 itemId) -> sol::table;
uint32     GetBotAuctionPurse(uint32 charId);
uint32     AddBotAuctionPurse(uint32 charId, int32 delta, uint32 cap);
sol::table GetBotAuctionFails(uint32 charId);
void       NoteBotAuctionFail(uint32 charId, uint16 itemId);
void       ClearBotAuctionFail(uint32 charId, uint16 itemId);
void       ReleaseBotKeptItem(uint32 charId, uint16 itemId);
void SetBotProtectedItems(sol::table itemIds); // never junk to the clear-out (AF, job gifts)
void       ForgetBotSponsorPrefs(uint32 charId);
sol::table GetBotAuctionStartPrice(uint16 itemId);
void       SetBotAuctionPrice(uint16 itemId, uint32 single, uint32 stacks, bool allow);
void       ClearBotAuctionPrice(uint16 itemId);
auto GetBotSellableValue(uint32 charId) -> uint32;
auto GetBotSurplusGear(uint32 charId) -> sol::table;
auto SellBotItems(uint32 charId) -> sol::table;
auto GetBotVendors(uint16 zoneId) -> sol::table;
auto UseBotWeaponSkill(uint32 charId, sol::optional<uint16> wsId) -> uint16;
auto GetBotWeaponSkills(uint32 charId) -> sol::table;
auto GetBotTargetSkillchain(uint32 charId) -> sol::object;
auto PredictBotSkillchain(uint32 charId, uint16 wsId) -> sol::table;
auto SkillchainBetween(uint16 openerWs, uint16 closerWs) -> sol::table;
auto GetBotAbilities(uint32 charId) -> sol::table;
auto UseBotAbility(uint32 charId, uint16 abilityId, sol::optional<uint32> targetId) -> bool;
auto GetBotSpells(uint32 charId) -> sol::table;
auto CastBotSpell(uint32 charId, uint16 spellId, sol::optional<uint32> targetId) -> uint8;
void SetBotSongTargets(uint32 charId, uint16 spellId, sol::table targetIds);
void SetBotAbilityTargets(uint32 charId, uint16 abilityId, sol::table targetIds);
void SetBotCombatRange(uint32 charId, float yalms);
void SetBotFlank(uint32 charId, uint32 seconds, sol::optional<float> angleDegrees);
auto GetMobHate(uint32 mobId, uint32 charId) -> sol::object;
void SetBotTrickAttack(uint32 charId, uint32 allyId, uint32 seconds);
auto IsBotCasting(uint32 charId) -> bool;
auto ScanBotThreats(uint32 charId, float radius, sol::optional<uint8> partySize) -> sol::table;
auto ScanBotDangers(uint32 charId, float radius, sol::optional<uint8> partySize, sol::optional<uint32> excludeId) -> sol::table;
auto UseBotItem(uint32 charId, uint16 itemId) -> bool;
auto BotHasItem(uint32 charId, uint16 itemId) -> bool;
void StopBot(uint32 charId);
auto BotEmote(uint32 charId, uint8 emote, sol::optional<uint32> targetId, sol::optional<bool> textToo) -> bool;
auto GetRealPlayersNearBot(uint32 charId, float radius) -> sol::table;
auto CountRealPlayersNear(uint16 zoneId, float x, float y, float z, float radius) -> uint32;
void SetBotAway(uint32 charId, bool away);
void LogOffBot(uint32 charId, uint32 offlineSec, const std::string& where);
bool ReserveBotLogOff(uint32 charId);
void SetBotSleep(uint32 charId, uint32 until);
void WakeBot(uint32 charId);
uint32 GetBotSleep(uint32 charId);
auto GetBotPopulation() -> sol::table;
auto PlanBotGear(uint32 charId, sol::table sets, std::string const& weaponSet) -> uint8;
auto EquipBotGearSet(uint32 charId, std::string const& name) -> uint8;
auto GetBotGearSetItems(uint32 charId, std::string const& name) -> sol::table;
auto GetBotJobInfo(uint32 charId) -> sol::object;
auto UnlockBotJob(uint32 charId, uint8 job) -> bool;
auto GetBotMerits(uint32 charId) -> sol::object;
auto RaiseBotMerit(uint32 charId, uint16 meritId) -> bool;
auto GetBotBlueSpells(uint32 charId) -> sol::object;
auto SetBotBlueSpells(uint32 charId, sol::table spellIds) -> uint8;
auto ChangeBotJobs(uint32 charId, uint8 mainJob, uint8 subJob) -> bool;
auto GetBotCareerJob(uint32 charId) -> uint8;
void SetBotCareerJob(uint32 charId, uint8 job);
auto FormBotParty(uint32 leaderId, sol::table memberIds) -> uint8;
void LeaveBotParty(uint32 charId);
auto FormBotAlliance(uint32 leaderId, sol::table otherLeaderIds) -> uint8;
void LeaveBotAlliance(uint32 charId);
auto GetBotAlliance(uint32 charId) -> sol::table;
auto GetBotDoorKeyNeeded(uint32 charId, uint16 toZone, float x, float y, float z) -> uint16;
auto GetBotParty(uint32 charId) -> sol::object;
auto GetBotShops(uint16 zoneId) -> sol::table;
auto GetBotMemory(uint32 charId, uint8 kind, uint32 ref) -> sol::table;
void RecordBotDeath(uint32 charId, uint8 kind, uint32 ref, uint8 level);
// Storylines (botstory.h)
auto RememberBotStory(uint32 charId, uint8 kind, uint32 ref, std::string const& tag, float delta) -> float;
auto GetBotStoryMemories(uint32 charId, uint8 kind, uint32 ref) -> sol::table;
auto GetBotStoryRememberedBy(uint8 kind, uint32 ref, std::string const& tag) -> sol::table;
void DecayBotStoryMemories(float factor, float minWeight);
void SetBotDesire(uint32 charId, std::string const& kind, std::string const& target, float strength);
auto GetBotDesires(uint32 charId) -> sol::table;
auto StartBotThread(std::string const& kind, uint32 owner, std::string const& cast, std::string const& stage, std::string const& title, std::string const& data) -> uint32;
void UpdateBotThread(uint32 id, std::string const& stage, std::string const& title, std::string const& data, uint32 ended, std::string const& outcome);
auto GetBotThreads(uint32 charId, bool openOnly, uint16 limit) -> sol::table;
void RecordBotSuccess(uint32 charId, uint8 kind, uint32 ref, uint32 exp);
auto GetBotNMTargets(uint32 charId, uint8 maxHops) -> sol::table;
auto GetBotNMTarget(uint32 charId, uint32 mobId, sol::optional<sol::table> via) -> sol::object;
auto GetBotNearbyNMs(uint32 charId, float radius) -> sol::table;
auto IsRealPlayerNearMob(uint32 mobId, uint16 zoneId, float radius) -> bool;
auto GetBotMobStatus(uint32 charId, uint32 mobId) -> sol::table;
auto GetBotForcedPops(uint16 zoneId) -> sol::table;
auto TradeBotItemToNpc(uint32 charId, uint32 npcId, uint16 itemId, uint32 quantity) -> bool;
auto BrowseBotShop(uint32 charId, uint32 npcId) -> sol::table;
auto BuyBotShopItem(uint32 charId, uint8 index, uint32 quantity) -> bool;
auto EvaluateBotGearItem(uint32 charId, uint16 itemId) -> float;
auto IsBotHandToHandFavoured(uint32 charId) -> bool;
auto GetBotCraftSkills(uint32 charId) -> sol::table;
auto FindBotRecipes(uint8 craft, uint8 minLevel, uint8 maxLevel) -> sol::table;
auto StartBotSynth(uint32 charId, uint32 recipeId) -> bool;
auto IsBotSynthing(uint32 charId) -> bool;
auto GetBotCraftCounts() -> sol::table;
auto GetItemStackSize(uint16 itemId) -> uint32;
auto GetBotStoredCounts(uint32 charId, sol::object home) -> sol::table;
auto RetrieveBotItems(uint32 charId, sol::table want, sol::object home) -> uint32;
auto GetBotRanged(uint32 charId) -> sol::table;
void SetBotDualWieldFocus(uint32 charId, bool on);
void SetBotShieldFirst(uint32 charId, bool on);
auto IsBotAmmoFor(uint32 charId, uint16 itemId) -> bool;
auto GetBotInventoryCounts(uint32 charId) -> sol::table;
auto UseBotRangedAttack(uint32 charId, sol::object mobId) -> bool;
auto BotNeedsJobWeapon(uint32 charId) -> bool;
auto GetBotWeaponScore(uint32 charId, uint16 itemId) -> float;
auto RetrieveBotJobWeapon(uint32 charId, sol::object insideMogHouse) -> bool;
auto GetBotGearReadiness(uint32 charId) -> sol::table;
auto IsUsefulBotScroll(uint32 charId, uint16 itemId) -> bool;
auto GetBotPendingInvite(uint32 charId) -> sol::object;
auto AnswerBotInvite(uint32 charId, bool accept) -> bool;
void SetBotLevelSync(uint32 charId, uint8 level);
uint32 CreateBotLinkshell(uint32 leaderId, std::string const& name, uint16 color);
bool   EnsureBotLinkpearl(uint32 charId, uint32 lsid);
uint32 CreateBotLinkshellIn(uint32 leaderId, std::string const& name, uint16 color, uint8 lsNum);
bool   EnsureBotLinkpearlIn(uint32 charId, uint32 lsid, uint8 lsNum);
void   RemoveBotLinkshellItems(uint32 charId, uint32 lsid);
void   BreakBotLinkshell(uint32 lsid);
auto GetBotTrueLevel(uint32 charId) -> uint8;
void SetBotSeekingParty(uint32 charId, bool seeking, sol::optional<std::string> comment);
void LogBotEvent(uint32 charId, uint8 level, std::string const& category, std::string const& event, std::string const& message, sol::optional<sol::table> data);
auto TakeBotHuntProgress(uint32 charId) -> sol::table;
auto GetBotHuntTotal(uint32 charId) -> sol::table;
auto GetBotZoneName(uint16 zoneId) -> std::string;
auto GetBotLog(uint32 charId, sol::optional<uint16> limit) -> sol::table;
void WalkBotTo(uint32 charId, float x, float y, float z);
void SaveBotPosition(uint32 charId);
void SetBotActivity(uint32 charId, uint8 activity, uint32 wakeAt);
auto GetBotAwakeZones() -> sol::table;
auto TeleportBotCharacter(uint32 charId, uint16 zoneId, float x, float y, float z, uint8 rotation) -> CBaseEntity*;
bool PlayerHasValidSession(uint32 playerId);
void SendToJailOffline(uint32 playerId, int8 cellId, float posX, float posY, float posZ, uint8 rot);
void DrawIn(CLuaBaseEntity* PLuaBaseEntity, const sol::table& table, float offset, float degrees);

uint32 GetSystemTime();
uint32 JstMidnight();

auto LoadLinkshellConciergeSlots(uint16 zoneId) -> sol::table;
void SetLinkshellConciergeSlot(uint16 zoneId, uint8 slotIndex, const sol::table& data);
void DeleteLinkshellConciergeSlot(uint16 zoneId, uint8 slotIndex);
void DecrementLinkshellConciergeMembersGoal(uint16 zoneId, uint32 linkshellid);

uint32 JstDayOfTheYear();
uint32 JstDayOfTheMonth();
uint32 JstDayOfTheWeek();
int32  JstYear();
uint32 JstMonth();
uint32 JstHour();

uint32 NextGameTime(uint32 intervalSeconds);
uint32 NextJstWeek();

uint32 VanadielTime();
uint8  VanadielTOTD();
uint32 VanadielHour();
uint32 VanadielMinute();
uint32 VanadielDayOfTheYear();  // Gets Integer Value for Day of the Year (Jan 01 = Day 1)
uint32 VanadielDayOfTheMonth(); // Gets day of the month (Feb 6 = Day 6)
uint32 VanadielDayOfTheWeek();  // Gets day of the week (Fire Earth Water Wind Ice Lightning Light Dark)
uint32 VanadielYear();
uint32 VanadielMonth();
uint32 VanadielUniqueDay();  // Gets the unique day number. (Vanadiel year * 360 + VanadielDayOfTheYear)
uint8  VanadielDayElement(); // Gets element of the day (1: Fire  2: Ice  3: Wind  4: Earth  5: Lightning  6: Water  7: Light  8: Dark)
uint32 VanadielMoonPhase();
uint8  VanadielMoonDirection();
uint8  VanadielRSERace();
uint8  VanadielRSELocation();
void   SetTimeOffset(int32 offset); // Manipulate earth time forward or backward by offset seconds. Affects Vana'Diel time.
void   StartElevator(xi::Elevator elevatorID);
auto   GetElevatorState(xi::Elevator elevatorID) -> int16; // Reaches Lua as xi.elevatorState, or -1 when there is no such elevator.

int32 GetServerVariable(const std::string& name);
void  SetServerVariable(const std::string& name, int32 value, const sol::object& expiry);
int32 GetVolatileServerVariable(const std::string& varName);
void  SetVolatileServerVariable(const std::string& varName, int32 value, const sol::object& expiry);
int32 GetCharVar(uint32 charId, const std::string& varName);                                         // Get player var directly from SQL DB
void  SetCharVar(uint32 charId, const std::string& varName, int32 value, const sol::object& expiry); // Set player var in SQL DB using charId
void  ClearCharVarFromAll(const std::string& varName);                                               // Deletes a specific player variable from all players
void  Terminate();                                                                                   // Logs off all characters and terminates the server

auto GetTextIDVariable(xi::ZoneId ZoneID, const char* variable) -> int32; // Load the value of the TextID variable of the specified zone
auto IsContentEnabled(const std::string& content) -> bool;
auto IsContentEnabled(xi::Content content) -> bool;

void OnGameDay(CZone* PZone);
void OnGameHour(CZone* PZone);
void OnZoneWeatherChange(xi::ZoneId zoneId, xi::Weather weather);
void OnTOTDChange(xi::ZoneId ZoneID, uint8 TOTD);

void OnGameIn(CCharEntity* PChar, bool zoning);
void OnZoneIn(CCharEntity* PChar);
void OnZoneOut(CCharEntity* PChar);
void AfterZoneIn(CBaseEntity* PChar);
void OnZoneInitialize(xi::ZoneId ZoneID);
void OnZoneTick(CZone* PZone);
void OnWorldBotsZoneTick(CZone* PZone); // xi.worldbots.onZoneTick(zone, bots) for an awake zone holding bots
void OnWorldBotProgress(CCharEntity* PChar, const std::string& event, uint8 logId, uint16 id); // xi.worldbots.log.progress

void OnTriggerAreaEnter(CCharEntity* PChar, const std::unique_ptr<ITriggerArea>& PTriggerArea); // when player enters a trigger area in a zone
void OnTriggerAreaLeave(CCharEntity* PChar, const std::unique_ptr<ITriggerArea>& PTriggerArea); // when player leaves a trigger area in a zone

void OnTransportEvent(CCharEntity* PChar, xi::ZoneId prevZoneId, std::string_view transport);
void OnTimeTrigger(CNpcEntity* PNpc, uint8 triggerID);
void OnConquestUpdate(CZone* PZone, ConquestUpdate type, uint8 influence, uint8 owner, uint8 ranking, bool isConquestAlliance); // conquest update (hourly or tally)

void OnServerStart();
void OnJSTMidnight();
void OnTimeServerTick();

int32 OnTrigger(CCharEntity* PChar, CBaseEntity* PNpc);
int32 OnEventUpdate(CCharEntity* PChar, uint16 eventID, uint32 result);   // triggered when game triggers event update during cutscene
int32 OnEventUpdate(CCharEntity* PChar, const std::string& updateString); // triggered when game triggers event update during cutscene
int32 OnEventFinish(CCharEntity* PChar, uint16 eventID, uint32 result);
void  OnTrade(CCharEntity* PChar, CBaseEntity* PNpc);

void OnNpcSpawn(CBaseEntity* PNpc); // triggers when a patrol npc spawns

void OnEffectGain(CBattleEntity* PEntity, CStatusEffect* StatusEffect);
void OnEffectTick(CBattleEntity* PEntity, CStatusEffect* StatusEffect);
void OnEffectLose(CBattleEntity* PEntity, CStatusEffect* StatusEffect);

void OnAttachmentEquip(CBattleEntity* PEntity, const CItemPuppet* attachment);
void OnAttachmentUnequip(CBattleEntity* PEntity, const CItemPuppet* attachment);
void OnManeuverGain(CBattleEntity* PEntity, const CItemPuppet* attachment, uint8 maneuvers);
void OnManeuverLose(CBattleEntity* PEntity, const CItemPuppet* attachment, uint8 maneuvers);
void OnUpdateAttachment(CBattleEntity* PEntity, const CItemPuppet* attachment, uint8 maneuvers);

int32 OnItemUse(CBaseEntity* PUser, CBaseEntity* PTarget, CItem* PItem, action_t& action);
auto  OnItemCheck(CBaseEntity* PTarget, CItem* PItem, CBaseEntity* PCaster = nullptr) -> std::tuple<int32, int32, int32>;
void  OnItemDrop(CBaseEntity* PUser, CItem* PItem, IsRecycleBin recycleBin = IsRecycleBin::No);
void  OnItemEquip(CBaseEntity* PUser, CItem* PItem);
void  OnItemUnequip(CBaseEntity* PUser, CItem* PItem);
void  CheckForGearSet(CBaseEntity* PTarget);

int32 OnMagicCastingCheck(CBaseEntity* PChar, CBaseEntity* PTarget, CSpell* PSpell);
int32 OnSpellCast(CBattleEntity* PCaster, CBattleEntity* PTarget, CSpell* PSpell);
void  OnSpellPrecast(CBattleEntity* PCaster, CSpell* PSpell);
void  OnSpellCastStart(CBattleEntity* PCaster, CBattleEntity* PTarget, CSpell* PSpell);
void  OnSpellInterrupted(CBattleEntity* PCaster, CSpell* PSpell);
auto  OnMobSpellChoose(CBattleEntity* PCaster, CBattleEntity* PTarget, Maybe<SpellID> startingSpellId) -> std::tuple<Maybe<SpellID>, Maybe<CBattleEntity*>>;
void  OnMagicHit(CBattleEntity* PCaster, CBattleEntity* PTarget, CSpell* PSpell);
void  OnWeaponskillHit(CBattleEntity* PMob, CBaseEntity* PAttacker, uint16 PWeaponskill);
bool  OnTrustSpellCastCheckBattlefieldTrusts(CBattleEntity* PCaster); // Triggered if spell is a trust spell during onCast to determine to interrupt spell or not

void OnMobInitialize(CBaseEntity* PMob);
void ApplyMixins(CBaseEntity* PMob);
void ApplyZoneMixins(CBaseEntity* PMob);
auto OnMobSpawnCheck(CBaseEntity* PMob) -> int32;
void OnMobSpawn(CBaseEntity* PMob);
void OnMobRoamAction(CBaseEntity* PMob); // triggers when event mob is ready for a custom roam action
void OnMobRoam(CBaseEntity* PMob);
void OnMobEngage(CBaseEntity* PMob, CBaseEntity* PTarget);
void OnMobDisengage(CBaseEntity* PMob);
void OnMobFollow(CBaseEntity* PMob, CBaseEntity* PTarget);
void OnMobUnfollow(CBaseEntity* PMob, CBaseEntity* PTarget);
void OnMobFight(CBaseEntity* PMob, CBaseEntity* PTarget);
void OnCriticalHit(CBattleEntity* PMob, CBattleEntity* PAttacker);
void OnMobDeath(CBaseEntity* PMob, CBaseEntity* PKiller);
void OnMobDespawn(CBaseEntity* PMob);

void OnPlayerAbilityUse(CBaseEntity* PMob, CBaseEntity* PPlayer, CAbility* PAbility); // when a player uses an ability and mob is in notoriety container

void OnPetLevelRestriction(CBaseEntity* PMob);

void OnPath(CBaseEntity* PEntity);
void OnPathPoint(CBaseEntity* PEntity);
void OnPathComplete(CBaseEntity* PEntity);

int32 OnBattlefieldHandlerInitialize(CZone* PZone);
void  OnBattlefieldInitialize(CBattlefield* PBattlefield); // what to do when initialising battlefield, battlefield:setLocalVar("lootId") here for any which have loot
void  OnBattlefieldTick(CBattlefield* PBattlefield);
void  OnBattlefieldStatusChange(CBattlefield* PBattlefield);

void OnBattlefieldEnter(CCharEntity* PChar, CBattlefield* PBattlefield);
void OnBattlefieldLeave(CCharEntity* PChar, CBattlefield* PBattlefield, uint8 LeaveCode); // see battlefield.h BATTLEFIELD_LEAVE_CODE
void OnBattlefieldKick(CCharEntity* PChar);

void OnBattlefieldRegister(CCharEntity* PChar, CBattlefield* PBattlefield);
void OnBattlefieldDestroy(CBattlefield* PBattlefield);

uint16 OnMobMobskillChoose(CBattleEntity* PMob, CBattleEntity* PTarget, uint16 chosenSkillId);
int32  OnMobWeaponSkill(CBaseEntity* PMob, CBaseEntity* PTarget, CMobSkill* PMobSkill, action_t* action);
int32  OnMobSkillCheck(CBaseEntity* PChar, CBaseEntity* PMob, CMobSkill* PMobSkill); // triggers before mob weapon skill is used, returns 0 if the move is valid
auto   OnMobSkillTarget(CBattleEntity* PTarget, CBaseEntity* PMob, CMobSkill* PMobSkill) -> CBattleEntity*;
auto   OnMobSkillReadyTime(CBattleEntity* PTarget, CBaseEntity* PMob, CMobSkill* PMobSkill) -> Maybe<timer::duration>;
void   OnMobSkillFinalize(CBaseEntity* PMob, CMobSkill* PMobSkill); // triggers when mob skill state cleanup runs
int32  OnAutomatonAbilityCheck(CBaseEntity* PChar, CAutomatonEntity* PAutomaton, CMobSkill* PMobSkill);
int32  OnAutomatonAbility(CBaseEntity* PTarget, CBaseEntity* PMob, CMobSkill* PMobSkill, CBaseEntity* PMobMaster, action_t* action);

auto GetMonstrosityLuaTable(CCharEntity* PChar) -> sol::table;
void SetMonstrosityLuaTable(CCharEntity* PChar, sol::table data);
void OnMonstrosityUpdate(CCharEntity* PChar);
void OnMonstrosityReturnToEntrance(CCharEntity* PChar);

int32 OnAbilityCheck(CBaseEntity* PChar, CBaseEntity* PTarget, CAbility* PAbility, CBaseEntity** PMsgTarget);
int32 OnPetAbility(CBaseEntity* PTarget, CBaseEntity* PMob, CMobSkill* PMobSkill, CBaseEntity* PPetMaster, action_t* action);
int32 OnPetAbility(CBaseEntity* PTarget, CPetEntity* PPet, CPetSkill* PMobSkill, CBaseEntity* PPetMaster, action_t* action);                                                                // triggers when pet uses an ability, specialized for pets
auto  OnUseWeaponSkill(CBattleEntity* PUser, CBaseEntity* PMob, CWeaponSkill* wskill, uint16 tp, bool primary, action_t& action, CBattleEntity* taChar) -> std::tuple<int32, uint8, uint8>; // returns: damage, tphits landed, extra hits landed
int32 OnUseAbility(CBattleEntity* PUser, CBattleEntity* PTarget, CAbility* PAbility, action_t* action);
int32 OnSteal(CBattleEntity* PChar, CBattleEntity* PTarget, CAbility* PAbility, action_t* action);

bool OnCanUseSpell(CBattleEntity* PChar, CSpell* Spell); // triggers when CanUseSpell is invoked on spell.cpp for PCs only

auto GetCachedInstanceScript(uint16 instanceId) -> sol::table;

void OnInstanceZoneIn(CCharEntity* PChar, CInstance* PInstance);
void AfterInstanceRegister(CBaseEntity* PChar);                                // triggers after a character is registered and zoned into an instance (the first time)
auto OnInstanceLoadFailed(CZone* PZone) -> xi::ZoneId;                         // triggers when an instance load is failed (ie. instance no longer exists)
void OnInstanceTimeUpdate(CZone* PZone, CInstance* PInstance, uint32 seconds); // triggers every second for an instance, with the elapsed seconds
void OnInstanceFailure(CInstance* PInstance);                                  // triggers when an instance is failed
void OnInstanceCreatedCallback(CCharEntity* PChar, CInstance* PInstance);      // triggers when an instance is created (per character - waiting outside for entry)
void OnInstanceCreated(CInstance* PInstance);                                  // triggers when an instance is created (instance setup)
void OnInstanceCapacityReached(CCharEntity* PChar);                            // triggers when instance creation is rejected due to the concurrent instance cap
void OnInstanceProgressUpdate(CInstance* PInstance);
void OnInstanceStageChange(CInstance* PInstance);
void OnInstanceComplete(CInstance* PInstance);

uint32 GetMobRespawnTime(uint32 mobid);
void   DisallowRespawn(uint32 mobid, bool allowRespawn);

std::string GetServerMessage(uint8 language);               // Get the message to be delivered to player on first zone in of a session
auto        GetRecentFishers(uint16 minutes) -> sol::table; // returns a list of recently active fishers (that fished in the last specified minutes)

void  OnAdditionalEffect(CBattleEntity* PAttacker, CBattleEntity* PDefender, action_result_t* Action, int32 damage);                                      // for mobs with additional effects
void  OnSpikesDamage(CBattleEntity* PDefender, CBattleEntity* PAttacker, action_result_t* Action, int32 damage);                                          // for mobs with spikes
int32 OnItemAdditionalEffect(CBattleEntity* PAttacker, CBattleEntity* PDefender, CItemWeapon* PItem, action_result_t* Action, int32 baseAttackDamage);    // for items with additional effects defined in a script
int32 additionalEffectAttack(CBattleEntity* PAttacker, CBattleEntity* PDefender, CItemWeapon* PItem, action_result_t* Action, int32 baseAttackDamage);    // for items with additional effects
void  additionalEffectSpikes(CBattleEntity* PDefender, CBattleEntity* PAttacker, CItemEquipment* PItem, action_result_t* Action, int32 baseAttackDamage); // for armor with spikes

auto NearLocation(const sol::table& table, float radius, float theta) -> sol::table;
auto GetFurthestValidPosition(CLuaBaseEntity* fromTarget, float distance, float theta) -> sol::table;

void OnPlayerDeath(CCharEntity* PChar);
void OnPlayerLevelUp(CCharEntity* PChar);
void OnPlayerLevelDown(CCharEntity* PChar);
void OnPlayerMount(CCharEntity* PChar);
void OnPlayerEmote(CCharEntity* PChar, Emote EmoteID);
void OnPlayerVolunteer(CCharEntity* PChar, const std::string& text);

bool OnChocoboDig(CCharEntity* PChar);

// Utility method: checks for and loads a lua function for events
auto LoadEventScript(CCharEntity* PChar, const char* functionName) -> sol::function;

uint16 GetDespoilDebuff(uint16 itemId); // Ask the database for an effectId based on Item despoiled (returns 0 if not in db)

void OnFurniturePlaced(CCharEntity* PChar, CItemFurnishing* itemId);
void OnFurnitureRemoved(CCharEntity* PChar, CItemFurnishing* itemId);

uint16 SelectDailyItem(CLuaBaseEntity* PLuaBaseEntity, uint8 dial);

auto SetCustomMenuContext(CCharEntity* PChar, sol::table table) -> std::string;
bool HasCustomMenuContext(CCharEntity* PChar);
void HandleCustomMenu(CCharEntity* PChar, const std::string& selection);

// Retrive the first itemId that matches a name
uint16 GetItemIDByName(const std::string& name);
auto   SendItemToDeliveryBox(const std::string& playerName, uint16 itemId, uint32 quantity, const std::string& senderText) -> SendToDBoxReturnCode;

auto GenerateDynamicEntity(CZone* PZone, CInstance* PInstance, sol::table table) -> CBaseEntity*;

// Fishing Contest
auto GetFishingContest() -> sol::table;
void InitNewFishingContest();
void SetContestParameters(uint16 fishId, uint8 measure, uint8 criteria);
void ProgressFishingContest();
void InitializeFishingContestSystem();

template <typename... Targs>
int32 invokeBattlefieldEvent(uint16 battlefieldId, const std::string& eventName, Targs... args);

auto GetSynergyRecipeByID(uint32 id) -> sol::table;
auto GetSynergyRecipeByTrade(CLuaTradeContainer luaTradeContainer) -> sol::table;

}; // namespace luautils

//
// template impls
//

template <typename T, typename Key, typename... Rest>
auto luautils::detail::readEntityDataPath(const sol::table& table, const Key& key, const Rest&... rest) -> Maybe<T>
{
    if constexpr (sizeof...(Rest) == 0)
    {
        // sol::optional yields an empty optional on a type mismatch rather than throwing.
        if (const auto value = table[key].template get<sol::optional<T>>())
        {
            return *value;
        }

        return std::nullopt;
    }
    else
    {
        const auto next = table[key];
        if (!next.valid() || next.get_type() != sol::type::table)
        {
            return std::nullopt;
        }

        return readEntityDataPath<T>(next.template get<sol::table>(), rest...);
    }
}

template <typename T, typename... Keys>
auto luautils::getEntityData(CBaseEntity* PEntity, const Keys&... keys) -> Maybe<T>
{
    static_assert(std::is_integral_v<T> || std::is_floating_point_v<T> || std::is_same_v<T, std::string>,
                  "getEntityData<T> only returns scalars and strings. Lua types must not escape luautils.");
    static_assert(sizeof...(Keys) > 0, "getEntityData needs at least one key");
    static_assert((!std::is_same_v<std::decay_t<Keys>, std::string_view> && ...),
                  "A key reaches sol's deferred lookup, which stores a string_view without owning it. See the GOTCHA at the top of this header.");

    const auto table = detail::getEntityDataTable(PEntity, detail::CreateEntityData::No);
    if (!table.valid())
    {
        return std::nullopt;
    }

    return detail::readEntityDataPath<T>(table, keys...);
}

template <typename T, typename... Targs>
auto luautils::callGlobal(const std::string& funcName, Targs... args)
{
    auto func = detail::findGlobalLuaFunction(funcName);
    if (!func.valid())
    {
        ShowError("luautils::callGlobalFunction: %s: Function not found", funcName);
        if constexpr (std::is_void_v<T>)
        {
            return;
        }
        else
        {
            return T{};
        }
    }

    const auto result = func(std::forward<Targs>(args)...);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::callGlobalFunction: %s: %s", funcName, err.what());
        if constexpr (std::is_void_v<T>)
        {
            return;
        }
        else
        {
            return T{};
        }
    }

    if constexpr (std::is_void_v<T>)
    {
        return;
    }
    else
    {
        auto returnObject = result.template get<sol::object>();
        if (returnObject.template is<T>())
        {
            return returnObject.template as<T>();
        }
        else
        {
            ShowError("luautils::callGlobalFunction: %s: Invalid return type", funcName);
            return T{};
        }
    }
}

template <typename... Targs>
int32 luautils::invokeBattlefieldEvent(uint16 battlefieldId, const std::string& eventName, Targs... args)
{
    // Calls the Battlefield event through the interaction object if it can find it
    sol::table contents = lua["xi"]["battlefield"]["contents"];
    if (!contents.valid())
    {
        return -1;
    }

    auto battlefield = contents[battlefieldId];
    if (!battlefield.valid())
    {
        return -1;
    }

    auto content = battlefield.get<sol::table>();
    auto handler = content[eventName];
    if (!handler.valid())
    {
        return -1;
    }

    auto result = handler.get<sol::protected_function>()(content, args...);
    if (!result.valid())
    {
        sol::error err = result;
        ShowError("luautils::%s: %s", eventName, err.what());
        return -1;
    }

    return 0;
}
