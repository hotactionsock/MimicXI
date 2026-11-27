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

#pragma once

#include "common/cbasetypes.h"
#include "common/types/position.h"

#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

// Inventory management for world bots (see botutils.h). A bot is a real
// CCharEntity with a real inventory, so everything here goes through the same
// engine paths a real client's actions do (charutils::EquipItem's job/level/race
// checks, ItemClaimTransaction for consuming items, charutils::addSpell) - bots
// can't do anything a player couldn't.
class CCharEntity;

namespace botutils
{

struct BotInventoryResult
{
    uint8 equipped{}; // slots changed to a better item
    uint8 learned{};  // spell scrolls used
};

// One pass of "what a sensible player would do with their bags": equip the best
// item it can wear in each slot (main, sub, armour, accessories - ranged/ammo
// are left for combat), and use any spell scroll it can learn but doesn't know.
// Cheap enough to run on spawn, after receiving items, and every few minutes.
// Once a bot has gear sets planned (PlanBotGear), equipping is left to those
// and this only learns scrolls.
auto ManageBotInventory(uint32 charId) -> BotInventoryResult;

struct BotItemInfo
{
    uint8       container;
    uint8       slot;
    uint16      itemId;
    std::string name;
    uint32      quantity;
    int8        equipSlot; // SLOTTYPE it's equipped in, or -1
};

// Everything in the bot's inventory and wardrobes, for the !worldbot inv command.
auto GetBotItems(uint32 charId) -> std::vector<BotItemInfo>;

// ---- Bag space -------------------------------------------------------------
// "Keepers" are never tossed or sold: gil, anything equipped, gear the bot can
// wear now or later (its job, its race), and spell scrolls its jobs can use.
// Everything else is "loot" - valued at its vendor price x quantity.

// Free inventory slots (0 if the bot isn't live).
auto GetBotFreeSlots(uint32 charId) -> uint8;

// Merges partial stacks of the same item in the bags a bot carries (inventory,
// satchel, sack, case), as a player does with the client's Sort - the same
// GP_CLI_COMMAND_ITEM_STACK request. Loot from separate kills otherwise sits in
// separate slots. Returns how many slots it freed.
auto StackBotItems(uint32 charId) -> uint8;

// Tosses loot worth less than maxValue gil, cheapest first (unsellable loot
// counts as worth 0), until `wantFree` slots are free. Returns how many stacks
// were tossed.
auto TossBotJunk(uint32 charId, uint32 maxValue, uint8 wantFree) -> uint8;

// Total vendor value of the bot's sellable loot.
auto GetBotSellableValue(uint32 charId) -> uint32;

// Gear in its inventory it has no use for - not worn, not one it keeps
// (isKeeper), and wearable by none of the jobs it has levelled to 10+ - that
// can change hands (not Rare/Ex, not augmented): what it may give its
// linkshell's bank (worldbots_lsbank.lua). { itemId, inventory slot }.
auto GetBotSurplusGear(uint32 charId) -> std::vector<std::pair<uint16, uint8>>;

struct BotSaleResult
{
    uint8  sold{};
    uint32 gil{};
};

// Sells all sellable loot - only works within reach of a vendor NPC (see
// GetBotVendors), as a player has to be at a shop.
auto SellBotItems(uint32 charId) -> BotSaleResult;

// Vendor NPCs (general shops) in a zone: NPCs whose script opens xi.shop.general.
auto GetBotVendors(uint16 zoneId) -> std::vector<position_t>;

// ---- Gear sets (Phase 3) ---------------------------------------------------
// A player swaps gear for what they're doing: an idle set, a set for meleeing,
// one for weapon skills, others for nuking or curing. Bots do the same. The
// stat weights come from Lua (worldbots_gear.lua, per job) so they can be tuned
// without a rebuild. Weapons are chosen once, by one set's weights, and never
// swapped by a set change - in FFXI changing weapons costs your TP.

struct BotGearWeights
{
    std::unordered_map<uint16, float> mods;      // xi::Mod id -> weight per point
    float                             weaponDps{}; // weight on weapon damage x 240 / delay

    // Physical damage model (melee sets; worldbots_gear.lua dpsPerPercent):
    // the weight of +1% damage per second. With it, the weapon and STR are
    // weighed against the bot's current weapon, as in the Maximizing Physical
    // Damage guide (ffxiclopedia): a weapon by its damage/delay relative to
    // the current one, plus half that again by damage (weapon skills); STR by
    // 1/(4 x weapon damage) - worth far more with a low-damage weapon.
    float dpsPerPercent{};
    float weaponDamage{}; // weight per point of weapon damage (set from dpsPerPercent)

    // HP's weight once the bot hits an even-level monster ~90% of the time
    // (a tank: staying up is worth more than hitting, once it hits). Little
    // below that - a tenth at 80% or less - accuracy and DEX come first.
    float hpAtHitCap{};

    // Only pieces that add something (a precast set: Fast Cast pieces only;
    // every other slot keeps whatever is worn).
    bool sparse{};
};

// Works out each set's best armour from what the bot carries, and equips the
// best weapons by weaponSet's weights. Run during inventory upkeep (out of
// combat). Returns the number of weapon slots changed.
auto PlanBotGear(uint32 charId, const std::vector<std::pair<std::string, BotGearWeights>>& sets, const std::string& weaponSet) -> uint8;

// Puts on a planned set's armour (weapons untouched). Items that have moved or
// gone since planning are skipped. Returns the number of slots changed.
auto EquipBotGearSet(uint32 charId, const std::string& name) -> uint8;
auto GetBotGearSetItems(uint32 charId, const std::string& name) -> std::vector<std::pair<uint8, uint16>>;

// Drops a bot's gear plans (despawn).
void ForgetBotGear(uint32 charId);

// ---- Shopping (Phase 6a) ---------------------------------------------------
// Bots shop the way players do: walk up to a vendor, "talk" to it (its own
// onTrigger runs, so stock and prices follow every player rule - nation rank,
// fame, conquest), and buy through the real purchase handler
// (GP_CLI_COMMAND_SHOP_BUY).

struct BotShop
{
    uint32     npcId;
    position_t pos;
};

// General shops in a zone (NPCs whose script opens xi.shop.general or
// xi.shop.nation - guild shops left out). Cached per zone.
auto GetBotShops(uint16 zoneId) -> std::vector<BotShop>;

struct BotShopItem
{
    uint8       index;  // position in the shop, for BuyBotShopItem
    uint16      itemId;
    uint32      price;  // per item, after the vendor's own price rules
    std::string name;
};

// Talks to vendor npcId (must be within reach) and returns what it sells, or
// an empty list if it isn't a shop / the bot isn't close enough. Any event the
// NPC's script starts is closed again (bots can't sit through cutscenes).
auto BrowseBotShop(uint32 charId, uint32 npcId) -> std::vector<BotShopItem>;

// Buys quantity of the item at index from the shop last browsed. True if the
// purchase went through (the handler checks gil and inventory space).
auto BuyBotShopItem(uint32 charId, uint8 index, uint32 quantity) -> bool;

// How much better itemId would make the bot's gear: the biggest gain in any of
// its planned sets (by that set's stat weights), against what the plan uses
// in that slot now. 0 if it can't wear it, or it isn't better. Needs gear plans
// (PlanBotGear) - 0 without them.
auto EvaluateBotGearItem(uint32 charId, uint16 itemId) -> float;

// A bazaar listing's piece - its own augments counted - scored as
// EvaluateBotGearItem does (0 = no use to it).
auto EvaluateBotBazaarItem(uint32 charId, uint32 listingId) -> float;

// Its augmented gear, in every bag it equips from: where, and whether it's in
// use (worn, planned in a set, in a sponsor set) or tagged (1 junk, 2 keep).
struct BotAugmentedItem
{
    uint8       location{};
    uint8       slot{};
    uint16      itemId{};
    uint8       level{};
    bool        worn{};
    bool        planned{};
    bool        inSet{};
    uint8       tag{};
    std::string finder;
    uint32      jobs{};     // job bits that can use it (1 << (job - 1))
    bool        rare{};
    bool        ex{};
    uint8       augCount{};
    uint16      augTotal{}; // the augments' values added up (their strength)
    std::vector<std::pair<uint16, uint8>> augments; // { augment id, value as shown (1+) }
};
auto GetBotAugmentedItems(uint32 charId) -> std::vector<BotAugmentedItem>;

// Would one of the bot's hand-to-hand weapons out-damage its best other
// weapon if it subbed MNK for Martial Arts? (False for MNK/PUP mains, and for
// jobs with no hand-to-hand skill.)
auto IsBotHandToHandFavoured(uint32 charId) -> bool;

// Is the bot without a weapon of its job's own types (DRK: scythe or great
// sword, SAM: great katana...) that it can wear now, where it can equip from?
// Never for MNK/PUP (fists).
auto BotNeedsJobWeapon(uint32 charId) -> bool;

// How good itemId is as the bot's main weapon: its job weapon set's score
// (damage per delay, weighed by how well its job uses that weapon type, plus
// stats). 0 if it can't wear it or has no gear plans yet.
auto GetBotWeaponScore(uint32 charId, uint16 itemId) -> float;

// Its ranged set-up as worn: the ranged weapon and ammo (0 = none, or one its
// job can't use), ammo on hand (equipped + spares of the same kind where it
// can equip from), whether the weapon needs ammo, and whether it can shoot now.
struct BotRanged
{
    uint16 rangedId{};
    uint16 ammoId{};
    uint32 ammoCount{};
    bool   needsAmmo{};
    bool   canShoot{};
};
auto GetBotRanged(uint32 charId) -> BotRanged;

// Is two weapons its style (NIN, DNC, THF/NIN, BLU, some WAR/NIN)? Then gear
// planning takes a one-handed main over a slightly better two-handed one and
// always a weapon over a shield in the off hand (when it has Dual Wield).
void SetBotDualWieldFocus(uint32 charId, bool on);
// Never trade its shield for an off-hand weapon (a Paladin tanking an endgame fight).
void SetBotShieldFirst(uint32 charId, bool on);

// Is itemId ammo for its ranged weapon (or thrown ammo it can use, with none)?
auto IsBotAmmoFor(uint32 charId, uint16 itemId) -> bool;

// item id -> quantity in its inventory (where items are used from).
auto GetBotInventoryCounts(uint32 charId) -> std::unordered_map<uint16, uint32>;

// Moves its best wearable job-type weapon out of the bags it carries (Case,
// Satchel, Sack) - and the Safe, Storage and Locker when insideMogHouse - into
// its inventory, if it beats every job weapon it can already equip. True if
// one was moved.
auto RetrieveBotJobWeapon(uint32 charId, bool insideMogHouse) -> bool;

struct BotGearReadiness
{
    float weapon; // main weapon: 1 if no more than kGearLagOk levels old, falling to 0 at kGearLagBad
    float armour; // head, body, hands, legs, feet the same way, averaged (an empty slot is 0)
    float score;  // 0.4 weapon + 0.6 armour
};

// How up to date a bot's gear is for its level - what it buys and loots
// feeding how adventurous it is (worldbots.lua, worldbots_party.lua).
auto GetBotGearReadiness(uint32 charId) -> BotGearReadiness;

// True if itemId is a spell scroll the bot doesn't know yet and its main or
// sub job can use at its current level.
auto IsUsefulBotScroll(uint32 charId, uint16 itemId) -> bool;

// True if itemId is gear the bot's main job and race can wear (now or once it
// levels) or a spell scroll one of its jobs can learn - loot it would keep
// rather than sell. Used for party loot etiquette (LotBotTreasure).
auto IsBotKeeperLoot(CCharEntity* PChar, uint16 itemId) -> bool;

// Moves loot the bot keeps (Rare/Ex items, gear worth putting on the Auction
// House, augmented gear) out of its inventory into storage, through the real
// item-move handler: the Mog Safe and Storage when it can reach them, else
// the Mog Case, Satchel and Sack, and for gear the spare wardrobes. Stops
// once wantFree inventory slots are free (0 = stow everything it can).
// insideMogHouse: it's entering its own Mog House (logging off there), which
// opens the Safe and Storage. Returns how many stacks it moved.
auto StowBotKeepers(uint32 charId, uint8 wantFree, bool insideMogHouse) -> uint8;

// Clears out what it has no more use for: gear it has outgrown or can't wear
// (Rare/Ex, augmented, and Auction House gear past what it holds back to
// list), quest items. Valuable things go into the inventory for a vendor;
// the rest is thrown away. insideMogHouse: the Safe and Storage too.
struct BotClearOutResult
{
    uint8 tossed{};
    uint8 toSell{};
};

auto ClearOutBotStorage(uint32 charId, bool insideMogHouse) -> BotClearOutResult;

// One thing a bot could put up on the Auction House (see GetBotAuctionCandidates).
struct BotAuctionCandidate
{
    uint16      itemId;
    uint8       location;    // container it's in (inventory, Mog Case, ...)
    uint8       slot;
    uint32      quantity;
    bool        stack;       // a full stack (listed as a stack), else a single
    bool        gear;
    bool        duplicate;   // a spare copy of gear for its own job
    bool        scroll;      // a spell scroll (it won't use - those it might are kept)
    uint32      vendorPrice; // what a vendor would pay for it all (0 = can't vendor)
    std::string name;
    bool        junk{ false }; // its sponsor called it junk (worldbots_ah.lua: AH or vendor, whichever pays)
};

struct BotMissingScroll
{
    uint16 itemId;
    uint16 spellId;
    uint8  level; // the level its main (or sub) job learns it at - higher = a better spell, as a rule
};

// Spells the bot's main or sub job can cast at its level but it doesn't know,
// that come as a scroll: what a caster should be shopping for. Highest level
// first.
auto GetBotMissingScrolls(uint32 charId) -> std::vector<BotMissingScroll>;

struct BotAuctionScroll
{
    uint16      itemId;
    uint32      price; // cheapest listing by someone else
    std::string name;
};

// Spell scrolls on the AH that the bot can learn right now (IsUsefulBotScroll),
// cheapest listing at or under maxPrice - not its own. Cheapest first.
auto FindBotAuctionScrolls(uint32 charId, uint32 maxPrice) -> std::vector<BotAuctionScroll>;

// What the bot could list on the AH, from its inventory and the storage it
// carries everywhere (Mog Case, Satchel, Sack, spare wardrobes). Never
// Rare/Ex, NoAuction, augmented or partly used items; stackables only as full
// stacks. Gear its main job can wear (now or once it levels) is kept for
// levelling - only a duplicate copy is offered. Scrolls are kept while one of
// its jobs could still learn them.
auto GetBotAuctionCandidates(uint32 charId) -> std::vector<BotAuctionCandidate>;

// The bot gives up selling itemId on the AH (a common drop that never sold):
// it stops being kept loot, so it can be vendored or tossed. Rare/Ex items
// are never given up. In memory only.
void ReleaseBotKeptItem(uint32 charId, uint16 itemId);

// Items never treated as junk by the clear-out (artifact gear, job gifts) -
// set by the bot scripts (worldbots_gear.lua).
void SetBotProtectedItems(const std::vector<uint16>& itemIds);

// Its sponsor changed its item tags or gear sets: read them afresh next time.
void ForgetBotSponsorPrefs(uint32 charId);
void ForgetBotAuctionItems(uint32 charId);

// True if itemId is equipment or a spell scroll at all.
auto IsGearOrScroll(uint16 itemId) -> bool;

} // namespace botutils
