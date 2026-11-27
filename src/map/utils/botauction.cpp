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

#include "botauction.h"
#include "botinventory.h"
#include "botlog.h"
#include "botutils.h"

#include "common/database.h"
#include "common/earth_time.h"
#include "common/logging.h"
#include "common/settings.h"

#include "entities/char_entity.h"
#include "item_container.h"
#include "items.h"
#include "enums/item_flag.h"
#include "items/item_equipment.h"
#include "items/transactions/item_claim.h"
#include "map_engine.h"
#include "map_networking.h"
#include "map_session.h"
#include "map_session_container.h"
#include "packet_system.h"
#include "packets/basic.h"
#include "packets/c2s/0x029_item_move.h"
#include "packets/c2s/0x04e_auc.h"
#include "utils/itemutils.h"
#include "utils/charutils.h"
#include "utils/zoneutils.h"

#include <algorithm>
#include <cstring>
#include <bit>
#include <cmath>
#include <format>
#include <unordered_map>

namespace botutils
{

namespace
{

constexpr uint16 kGilItemId    = 0xFFFF; // delivery box: an AH sale's gil
constexpr uint32 kWeekSec      = 7 * 24 * 60 * 60;
constexpr uint32 kMonthSec     = 30 * 24 * 60 * 60;
constexpr uint8  kUpgradeRange = 12; // look at gear up to this many levels below the bot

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

auto itemName(uint16 itemId) -> std::string
{
    const auto* PItem = xi::items::lookup(itemId);
    return PItem ? HumanName(PItem->getName()) : std::to_string(itemId);
}

auto activeListingCount(uint32 charId) -> uint32
{
    const auto rset = db::preparedStmt("SELECT COUNT(*) AS n FROM auction_house WHERE seller = ? AND sale = 0", charId);
    FOR_DB_SINGLE_RESULT(rset)
    {
        return rset->get<uint32>("n");
    }

    return 0;
}

auto countInInventory(CCharEntity* PChar, uint16 itemId) -> uint32
{
    uint32 total = 0;
    auto*  PInv  = PChar->getStorage(LOC_INVENTORY);
    for (uint8 slot = 1; slot <= PInv->GetSize(); ++slot)
    {
        if (auto* PItem = PInv->GetItem(slot); PItem != nullptr && PItem->getID() == itemId)
        {
            total += PItem->getQuantity();
        }
    }

    return total;
}

// One AH command through the real handler (validation included: AH zone, not
// in an event, parameter ranges).
void sendAuction(CCharEntity* PChar, GP_CLI_COMMAND_AUC_COMMAND command, int8 workIndex, const auto& fill)
{
    CBasicPacket packet;
    packet.setType(static_cast<uint16>(GP_CLI_COMMAND_AUC::packetId));
    packet.setSize(sizeof(GP_CLI_COMMAND_AUC));
    packet.setSequence(0);

    auto* auc         = packet.as<GP_CLI_COMMAND_AUC>();
    auc->Command      = command;
    auc->AucWorkIndex = workIndex;
    auc->Result       = 0;
    auc->ResultStatus = 0;
    fill(auc->Param);

    g_PMapEngine->networking().packetSystem().dispatch(packet.getType(), PChar->PSession, PChar, packet);
}

// Brings an item from a bag into the inventory (the real item-move handler).
// Returns its inventory slot, or 0.
auto toInventory(CCharEntity* PChar, uint8 location, uint8 slot) -> uint8
{
    auto* PItem = PChar->getStorage(location)->GetItem(slot);
    if (PItem == nullptr)
    {
        return 0;
    }

    if (location == LOC_INVENTORY)
    {
        return slot;
    }

    auto* PInv = PChar->getStorage(LOC_INVENTORY);
    if (PInv->GetFreeSlotsCount() == 0)
    {
        return 0;
    }

    CBasicPacket packet;
    packet.setType(static_cast<uint16>(GP_CLI_COMMAND_ITEM_MOVE::packetId));
    packet.setSize(sizeof(GP_CLI_COMMAND_ITEM_MOVE));
    auto* move       = packet.as<GP_CLI_COMMAND_ITEM_MOVE>();
    move->ItemNum    = PItem->getQuantity();
    move->Category1  = location;
    move->Category2  = LOC_INVENTORY;
    move->ItemIndex1 = slot;
    move->ItemIndex2 = 0xFF; // any free slot
    g_PMapEngine->networking().packetSystem().dispatch(packet.getType(), PChar->PSession, PChar, packet);

    if (PChar->getStorage(location)->GetItem(slot) == PItem)
    {
        return 0; // not moved
    }

    for (uint8 i = 1; i <= PInv->GetSize(); ++i)
    {
        if (PInv->GetItem(i) == PItem)
        {
            return i;
        }
    }

    return 0;
}

// ---- Starting price estimate ----------------------------------------------

// Gil-equivalent effort of one kill at a mob level: grows with level, as
// higher mobs take longer and are harder to farm.
auto killEffort(float level) -> float
{
    const float scale = 1.0f + level / 6.0f;
    return 4.0f * scale * scale;
}

constexpr float  kEstimateScale     = 0.4f;    // effort -> gil
constexpr float  kNMKillsPerHour    = 30.0f;   // what an hour camping an NM is worth, in kills
constexpr float  kMinNMHours        = 1.0f;
constexpr float  kStackDiscount     = 0.85f;   // a stack sells a little under 12-15 singles
constexpr float  kGearCurveBase     = 40.0f;   // gear: 40 x level^1.7 (level 10 ~2k, 30 ~13k, 50 ~31k, 75 ~61k)...
constexpr float  kGearCurveExp      = 1.7f;
constexpr float  kJobFactorBase     = 0.6f;    // ...x (0.6 + 0.04 per job that can wear it), at most 1.5
constexpr float  kJobFactorPerJob   = 0.04f;
constexpr float  kJobFactorMax      = 1.5f;
constexpr uint32 kMaxEstimate       = 2000000;
constexpr uint32 kMinSingle         = 50;
constexpr uint32 kMinStack          = 300;
constexpr float  kVendorMult        = 3.0f;    // not gear, no ordinary mob drops it: vendor x this
constexpr float  kCommonDropChance  = 0.10f;
constexpr uint16 kMobTypeNotorious  = 0x02;
constexpr uint16 kMobTypeBattlefield = 0x10;
constexpr uint16 kMobTypeEvent      = 0x20;

struct Estimate
{
    uint32      single{ 0 };
    uint32      stacks{ 0 };
    bool        commonDrop{ false };
    std::string source;
};

std::unordered_map<uint16, Estimate> g_estimates; // static data: computed once per item

auto estimatePrice(uint16 itemId) -> Estimate
{
    if (const auto it = g_estimates.find(itemId); it != g_estimates.end())
    {
        return it->second;
    }

    Estimate estimate;

    const auto* PItem = xi::items::lookup(itemId);
    if (PItem == nullptr)
    {
        return estimate;
    }

    const uint32 vendor    = PItem->hasFlag(ItemFlag::NoSale) ? 0 : PItem->getBasePrice();
    const uint32 stackSize = PItem->getStackSize();
    const auto*  PEquip    = dynamic_cast<const CItemEquipment*>(PItem);

    // The cheapest way to farm it, over every mob group that drops it - from
    // ordinary mobs and from notorious monsters separately.
    float bestMob = 0.0f;
    float bestNM  = 0.0f;
    const auto rset = db::preparedStmt(
        "SELECT d.dropType, d.itemRate, d.groupRate, g.respawntime, p.mobType, "
        "CAST(AVG((s.minLevel + s.maxLevel) / 2) AS DOUBLE) AS level "
        "FROM mob_droplist d "
        "INNER JOIN mob_groups g ON g.dropid = d.dropId "
        "INNER JOIN mob_pools p ON p.poolid = g.poolid "
        "INNER JOIN mob_spawn_points s ON s.groupid = g.groupid AND ((s.mobid >> 12) & 0xFFF) = g.zoneid "
        "WHERE d.itemId = ? AND d.dropType IN (0, 1) AND d.itemRate > 0 AND s.maxLevel > 0 "
        "GROUP BY g.groupid, g.zoneid, d.dropType, d.itemRate, d.groupRate, g.respawntime, p.mobType",
        itemId);
    FOR_DB_MULTIPLE_RESULTS(rset)
    {
        float chance = rset->get<uint16>("itemRate") / 1000.0f;
        if (rset->get<uint8>("dropType") == 1) // grouped: the group's chance, then its share of it
        {
            chance *= rset->get<uint16>("groupRate") / 1000.0f;
        }

        if (chance <= 0.0f)
        {
            continue;
        }

        const float  level   = static_cast<float>(rset->get<double>("level"));
        const uint16 mobType = rset->get<uint16>("mobType");
        float        effort  = killEffort(level) / chance;

        // Notorious monsters (and battlefield / event mobs) can't be farmed
        // freely: one kill per respawn, so an hour of camping per kill at least.
        if ((mobType & (kMobTypeNotorious | kMobTypeBattlefield | kMobTypeEvent)) != 0)
        {
            const float hours = std::max(kMinNMHours, rset->get<uint32>("respawntime") / 3600.0f);
            effort *= hours * kNMKillsPerHour;
            bestNM = bestNM == 0.0f ? effort : std::min(bestNM, effort);
        }
        else
        {
            estimate.commonDrop = estimate.commonDrop || chance >= kCommonDropChance;
            bestMob             = bestMob == 0.0f ? effort : std::min(bestMob, effort);
        }
    }

    float single = 0.0f;
    if (PEquip != nullptr)
    {
        // Gear: by its level and how many jobs can wear it - or what it takes
        // to farm it, if that's more (an NM's gear is worth its camp).
        const float level = std::max<float>(1.0f, PEquip->getReqLvl());
        const float jobs  = static_cast<float>(std::popcount(PEquip->getJobs()));
        single            = kGearCurveBase * std::pow(level, kGearCurveExp) * std::min(kJobFactorMax, kJobFactorBase + kJobFactorPerJob * jobs);
        estimate.source   = "level";

        const float farmed = (bestMob > 0.0f ? bestMob : bestNM) * kEstimateScale;
        if (farmed > single)
        {
            single          = farmed;
            estimate.source = "drops";
        }
    }
    else if (bestMob > 0.0f)
    {
        // Anything else an ordinary mob drops: what farming it takes. (A drop
        // known only from NMs says little - most such things also come from
        // ordinary mobs, crafting or gathering.)
        single          = bestMob * kEstimateScale;
        estimate.source = "drops";
    }
    else
    {
        single          = vendor * kVendorMult;
        estimate.source = "vendor";
    }

    const float floorSingle = std::max<float>(kMinSingle, vendor * 1.1f);
    single                  = std::clamp<float>(single, floorSingle, static_cast<float>(kMaxEstimate));
    estimate.single         = static_cast<uint32>(single);

    if (stackSize > 1)
    {
        const float floorStack = std::max<float>(kMinStack, vendor * stackSize * 1.1f);
        estimate.stacks        = static_cast<uint32>(std::clamp<float>(single * stackSize * kStackDiscount, floorStack, static_cast<float>(kMaxEstimate)));
    }

    g_estimates[itemId] = estimate;
    return estimate;
}

} // namespace

auto GetBotAuctionStartPrice(uint16 itemId) -> BotAuctionPrice
{
    const auto estimate = estimatePrice(itemId);

    BotAuctionPrice price;
    price.single     = estimate.single;
    price.stacks     = estimate.stacks;
    price.commonDrop = estimate.commonDrop;
    price.source     = estimate.source;

    const auto rset = db::preparedStmt("SELECT price_single, price_stacks, allow FROM world_bot_ah_prices WHERE itemid = ?", itemId);
    FOR_DB_SINGLE_RESULT(rset)
    {
        const auto single = rset->get<uint32>("price_single");
        const auto stacks = rset->get<uint32>("price_stacks");
        if (single > 0)
        {
            price.single       = single;
            price.manualSingle = true;
        }

        if (stacks > 0)
        {
            price.stacks       = stacks;
            price.manualStacks = true;
        }

        price.allow = rset->get<uint8>("allow") != 0;
        if (price.manualSingle || price.manualStacks)
        {
            price.source = "manual";
        }
    }

    return price;
}

void SetBotAuctionPrice(uint16 itemId, uint32 single, uint32 stacks, bool allow)
{
    db::preparedStmt("INSERT INTO world_bot_ah_prices (itemid, price_single, price_stacks, allow, updated) VALUES (?, ?, ?, ?, ?) "
                     "ON DUPLICATE KEY UPDATE price_single = VALUES(price_single), price_stacks = VALUES(price_stacks), "
                     "allow = VALUES(allow), updated = VALUES(updated)",
                     itemId, single, stacks, allow ? 1 : 0, earth_time::timestamp());
}

void ClearBotAuctionPrice(uint16 itemId)
{
    db::preparedStmt("DELETE FROM world_bot_ah_prices WHERE itemid = ?", itemId);
}

auto GetBotAuctionMarket(uint32 charId, uint16 itemId, bool stack) -> BotAuctionMarket
{
    BotAuctionMarket market;
    const uint32     now = earth_time::timestamp();

    {
        const auto rset = db::preparedStmt("SELECT a.price, a.seller, (w.charid IS NOT NULL) AS bot FROM auction_house a "
                                           "LEFT JOIN world_bots w ON w.charid = a.seller "
                                           "WHERE a.itemid = ? AND a.stack = ? AND a.sale = 0 ORDER BY a.price ASC",
                                           itemId, stack);
        FOR_DB_MULTIPLE_RESULTS(rset)
        {
            const auto price  = rset->get<uint32>("price");
            const auto seller = rset->get<uint32>("seller");
            if (market.lowest == 0)
            {
                // The cheapest of everything on sale, the stocker's included -
                // that's what a buyer compares against.
                market.lowest       = price;
                market.lowestIsMine = seller == charId;
            }

            // The server's AH stocker (seller 0, e.g. "Mimic.") keeps a fixed
            // number of every item listed. It isn't competition for supply:
            // counting it would put every item over the bots' supply caps, and
            // they would never list anything.
            if (seller == 0)
            {
                ++market.stocked;
                continue;
            }

            ++market.listings;
            market.botListings += rset->get<uint32>("bot") != 0 ? 1 : 0;
            market.mine += seller == charId ? 1 : 0;
        }
    }

    // Real sales only (2026-11-26): the seeded history is dated in the
    // future (2099), so "the last 25 sales" were always those - the market
    // could never move. It's kept apart as a fallback (seedMedian).
    {
        std::vector<uint32> prices;
        const auto rset = db::preparedStmt("SELECT sale, sell_date FROM auction_house WHERE itemid = ? AND stack = ? AND sale > 0 AND sell_date >= ? "
                                           "AND sell_date <= ? ORDER BY sell_date DESC LIMIT 25",
                                           itemId, stack, now - kMonthSec, now);
        FOR_DB_MULTIPLE_RESULTS(rset)
        {
            prices.push_back(rset->get<uint32>("sale"));
            market.sales7d += rset->get<uint32>("sell_date") >= now - kWeekSec ? 1 : 0;
        }

        if (!prices.empty())
        {
            std::sort(prices.begin(), prices.end());
            market.median       = prices[prices.size() / 2];
            market.historyCount = static_cast<uint32>(prices.size());
        }
    }

    {
        std::vector<uint32> seeded;
        const auto rset = db::preparedStmt("SELECT sale FROM auction_house WHERE itemid = ? AND stack = ? AND sale > 0 AND sell_date > ? LIMIT 25",
                                           itemId, stack, now);
        FOR_DB_MULTIPLE_RESULTS(rset)
        {
            seeded.push_back(rset->get<uint32>("sale"));
        }

        if (!seeded.empty())
        {
            std::sort(seeded.begin(), seeded.end());
            market.seedMedian = seeded[seeded.size() / 2];
        }
    }

    if (const auto* PItem = xi::items::lookup(itemId); PItem != nullptr && !PItem->hasFlag(ItemFlag::NoSale))
    {
        market.vendorPrice = PItem->getBasePrice() * (stack ? PItem->getStackSize() : 1);
    }

    return market;
}

auto GetBotAuctionListings(uint32 charId) -> std::vector<BotAuctionListing>
{
    std::vector<BotAuctionListing> result;

    const auto rset = db::preparedStmt("SELECT itemid, stack, price, date FROM auction_house WHERE seller = ? AND sale = 0 ORDER BY id ASC", charId);
    FOR_DB_MULTIPLE_RESULTS(rset)
    {
        const auto itemId = rset->get<uint16>("itemid");
        result.push_back(BotAuctionListing{
            .itemId   = itemId,
            .stack    = rset->get<uint8>("stack") != 0,
            .price    = rset->get<uint32>("price"),
            .listedAt = rset->get<uint32>("date"),
            .name     = itemName(itemId),
        });
    }

    return result;
}

auto ListBotAuctionItem(uint32 charId, uint8 location, uint8 slot, uint32 price, bool stack) -> bool
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr || price == 0 || location >= CONTAINER_ID::MAX_CONTAINER_ID)
    {
        return false;
    }

    auto* PItem = PChar->getStorage(location)->GetItem(slot);
    if (PItem == nullptr)
    {
        return false;
    }

    const auto itemId   = PItem->getID();
    const auto quantity = PItem->getQuantity();

    const uint8 invSlot = toInventory(PChar, location, slot);
    if (invSlot == 0)
    {
        return false;
    }

    const auto before = activeListingCount(charId);
    const auto limit  = settings::get<uint8>("map.WORLDBOTS_AH_LIST_LIMIT");
    if (limit != 0 && before >= limit)
    {
        return false;
    }

    // The client's work index is a Sales Status slot (0-6); listing never reads
    // it, but the handler checks the range - and bots may list more than 7
    // (WORLDBOTS_AH_LIST_LIMIT). Sending the count rejected every 8th+ listing.
    sendAuction(PChar, GP_CLI_COMMAND_AUC_COMMAND::LotIn, static_cast<int8>(std::min<uint32>(before, 6)),
                [&](GP_AUC_PARAM& param)
                {
                    param.LotIn.LimitPrice    = price;
                    param.LotIn.ItemWorkIndex = invSlot;
                    param.LotIn.ItemStacks    = stack ? 0 : 1;
                });

    if (activeListingCount(charId) <= before)
    {
        return false;
    }

    const auto name = itemName(itemId);
    LogBotEvent(charId, BotLogLevel::Detail, "item", "ah_listed",
                stack ? std::format("{} put a stack of {} up for auction at {} gil", PChar->getName(), name, price)
                      : std::format("{} put {} up for auction at {} gil", PChar->getName(), name, price),
                std::format(R"({{"item_id":{},"item":"{}","stack":{},"quantity":{},"price":{}}})", itemId, JsonEscape(name), stack, quantity, price));
    return true;
}

auto CancelBotAuction(uint32 charId, uint16 itemId, bool stack, uint32 price) -> bool
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr || PChar->getStorage(LOC_INVENTORY)->GetFreeSlotsCount() == 0)
    {
        return false;
    }

    // The cancel indexes into the Sales Status list, which only ever holds a
    // player's 7 oldest listings - a bot's 8th+ could never come down. So the
    // list is just this listing (the handler deletes by item/stack/price).
    const auto rset = db::preparedStmt("SELECT stack FROM auction_house WHERE seller = ? AND itemid = ? AND stack = ? AND price = ? AND sale = 0 LIMIT 1",
                                       charId, itemId, stack ? 1 : 0, price);
    if (!rset || rset->rowsCount() == 0)
    {
        return false;
    }

    PChar->m_ah_history.clear();
    PChar->m_ah_history.emplace_back(AuctionHistory_t{
        .itemid = itemId,
        .stack  = static_cast<uint8>(stack ? 1 : 0),
        .price  = price,
        .status = 0,
    });
    PChar->m_AHHistoryTimestamp = timer::time_point::min(); // (a real Sales Status open reloads it)

    const auto before = activeListingCount(charId);
    sendAuction(PChar, GP_CLI_COMMAND_AUC_COMMAND::LotCancel, 0, [](GP_AUC_PARAM&) {});
    if (activeListingCount(charId) >= before)
    {
        return false;
    }

    const auto name = itemName(itemId);
    LogBotEvent(charId, BotLogLevel::Detail, "item", "ah_cancelled", std::format("{} took {} off the auction house", PChar->getName(), name),
                std::format(R"({{"item_id":{},"item":"{}","price":{}}})", itemId, JsonEscape(name), price));
    return true;
}

auto FindBotAuctionUpgrades(uint32 charId, uint32 maxPrice) -> std::vector<BotAuctionUpgrade>
{
    std::vector<BotAuctionUpgrade> result;

    auto* PChar = liveBot(charId);
    if (PChar == nullptr || maxPrice == 0)
    {
        return result;
    }

    const auto  job      = static_cast<uint8>(PChar->GetMJob());
    const uint8 level    = PChar->GetMLevel();
    const uint8 minLevel = level > kUpgradeRange ? level - kUpgradeRange : 1;

    const auto rset = db::preparedStmt("SELECT a.itemid, MIN(a.price) AS price FROM auction_house a "
                                       "INNER JOIN item_equipment e ON e.itemId = a.itemid "
                                       "WHERE a.sale = 0 AND a.stack = 0 AND a.seller != ? AND (e.jobs & ?) != 0 AND e.level <= ? AND e.level >= ? "
                                       "GROUP BY a.itemid HAVING MIN(a.price) <= ? ORDER BY MIN(a.price) ASC LIMIT 40",
                                       charId, 1u << (job - 1), level, minLevel, maxPrice);
    FOR_DB_MULTIPLE_RESULTS(rset)
    {
        const auto itemId = rset->get<uint16>("itemid");
        const auto gain   = EvaluateBotGearItem(charId, itemId);
        if (gain > 0.0f)
        {
            result.push_back(BotAuctionUpgrade{ .itemId = itemId, .price = rset->get<uint32>("price"), .gain = gain, .name = itemName(itemId) });
        }
    }

    std::sort(result.begin(), result.end(),
              [](const BotAuctionUpgrade& a, const BotAuctionUpgrade& b)
              {
                  return a.gain > b.gain;
              });
    if (result.size() > 5)
    {
        result.resize(5);
    }

    return result;
}

auto BuyBotAuctionItem(uint32 charId, uint16 itemId, bool stack, uint32 maxPrice) -> uint32
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr || PChar->getStorage(LOC_INVENTORY)->GetFreeSlotsCount() == 0)
    {
        return 0;
    }

    // The cheapest listing sells first: never bid when that's its own.
    const auto market = GetBotAuctionMarket(charId, itemId, stack);
    if (market.listings + market.stocked == 0 || market.lowestIsMine || market.lowest > maxPrice)
    {
        return 0;
    }

    const auto price  = market.lowest;
    const auto before = countInInventory(PChar, itemId);
    sendAuction(PChar, GP_CLI_COMMAND_AUC_COMMAND::Bid, 0,
                [&](GP_AUC_PARAM& param)
                {
                    param.Bid.BidPrice   = price;
                    param.Bid.ItemNo     = itemId;
                    param.Bid.ItemStacks = stack ? 0 : 1;
                });

    if (countInInventory(PChar, itemId) <= before)
    {
        return 0;
    }

    const auto name = itemName(itemId);
    LogBotEvent(charId, BotLogLevel::Notable, "item", "ah_bought",
                std::format("{} bought {} at the auction house for {} gil", PChar->getName(), name, price),
                std::format(R"({{"item_id":{},"item":"{}","stack":{},"price":{}}})", itemId, JsonEscape(name), stack, price));
    return price;
}

auto CollectBotDeliveries(uint32 charId) -> BotDeliveries
{
    BotDeliveries result;

    auto* PChar = liveBot(charId);
    if (PChar == nullptr)
    {
        return result;
    }

    struct Row
    {
        uint16 slot;
        uint16 itemId;
        uint16 subId;
        uint32 quantity;
        bool   bazaar;
        uint8  extra[CItem::extra_size];
    };

    // The AH's sales and returns - and the bazaar's (sender "Bazaar"), whose
    // pieces come back with their bytes: augments and the finder's signature.
    std::vector<Row> rows;
    {
        const auto rset = db::preparedStmt("SELECT slot, itemid, itemsubid, quantity, sender, extra FROM delivery_box "
                                           "WHERE charid = ? AND box = 1 AND sender IN ('AH-Jeuno', 'Bazaar') ORDER BY slot ASC",
                                           charId);
        FOR_DB_MULTIPLE_RESULTS(rset)
        {
            Row row{ rset->get<uint16>("slot"), rset->get<uint16>("itemid"), rset->get<uint16>("itemsubid"), rset->get<uint32>("quantity"),
                     rset->get<std::string>("sender") == "Bazaar", {} };
            db::extractFromBlob(rset, "extra", row.extra);
            rows.push_back(row);
        }
    }

    for (const auto& row : rows)
    {
        if (row.itemId == kGilItemId)
        {
            // A sale: the gil goes in the purse (the caller credits it).
            if (db::preparedStmt("DELETE FROM delivery_box WHERE charid = ? AND box = 1 AND slot = ?", charId, row.slot))
            {
                result.gil += row.quantity;
                result.sold.emplace_back(row.subId, row.quantity);

                const auto name = itemName(row.subId);
                LogBotEvent(charId, BotLogLevel::Notable, "item", row.bazaar ? "bazaar_sold" : "ah_sold",
                            std::format("{} sold {} {} for {} gil", PChar->getName(), name, row.bazaar ? "at the augmented bazaar" : "on the auction house", row.quantity),
                            std::format(R"({{"item_id":{},"item":"{}","price":{}}})", row.subId, JsonEscape(name), row.quantity));
            }

            continue;
        }

        // An expired listing coming back.
        if (PChar->getStorage(LOC_INVENTORY)->GetFreeSlotsCount() == 0)
        {
            continue; // collect it another time
        }

        auto tx = ItemClaimTransaction::start(PChar);
        bool given = false;
        if (tx && row.bazaar)
        {
            // A bazaar piece: itself, bytes and all.
            if (auto PItem = xi::items::spawn(row.itemId))
            {
                std::memcpy(PItem->m_extra, row.extra, sizeof(PItem->m_extra));
                if (auto* PEquip = dynamic_cast<CItemEquipment*>(PItem.get()))
                {
                    for (uint8 augSlot = 0; augSlot < 4; ++augSlot)
                    {
                        if (PEquip->getAugment(augSlot) != 0)
                        {
                            PEquip->ApplyAugment(augSlot);
                        }
                    }
                }
                given = tx->give(LOC_INVENTORY, std::move(PItem), Silence::Yes).has_value();
            }
        }
        else if (tx)
        {
            given = tx->give(LOC_INVENTORY, row.itemId, row.quantity, Silence::Yes).has_value();
        }
        if (given && tx->commit())
        {
            db::preparedStmt("DELETE FROM delivery_box WHERE charid = ? AND box = 1 AND slot = ?", charId, row.slot);
            result.returned.push_back(row.itemId);

            const auto name = itemName(row.itemId);
            LogBotEvent(charId, BotLogLevel::Detail, "item", "ah_returned", std::format("{}'s {} didn't sell and came back", PChar->getName(), name),
                        std::format(R"({{"item_id":{},"item":"{}"}})", row.itemId, JsonEscape(name)));
        }
    }

    return result;
}

auto GetBotAuctionPurse(uint32 charId) -> uint32
{
    const auto rset = db::preparedStmt("SELECT ah_purse FROM world_bots WHERE charid = ?", charId);
    FOR_DB_SINGLE_RESULT(rset)
    {
        return rset->get<uint32>("ah_purse");
    }

    return 0;
}

auto AddBotAuctionPurse(uint32 charId, int32 delta, uint32 cap) -> uint32
{
    const int64  current = GetBotAuctionPurse(charId);
    const uint32 updated = static_cast<uint32>(std::clamp<int64>(current + delta, 0, cap));
    db::preparedStmt("UPDATE world_bots SET ah_purse = ? WHERE charid = ?", updated, charId);
    return updated;
}

auto GetBotAuctionFails(uint32 charId) -> std::vector<BotAuctionFail>
{
    std::vector<BotAuctionFail> result;

    const auto rset = db::preparedStmt("SELECT itemid, fails, last_fail FROM world_bot_ah WHERE charid = ?", charId);
    FOR_DB_MULTIPLE_RESULTS(rset)
    {
        result.push_back(BotAuctionFail{ rset->get<uint16>("itemid"), rset->get<uint8>("fails"), rset->get<uint32>("last_fail") });
    }

    return result;
}

void NoteBotAuctionFail(uint32 charId, uint16 itemId)
{
    db::preparedStmt("INSERT INTO world_bot_ah (charid, itemid, fails, last_fail) VALUES (?, ?, 1, ?) "
                     "ON DUPLICATE KEY UPDATE fails = LEAST(fails + 1, 250), last_fail = VALUES(last_fail)",
                     charId, itemId, earth_time::timestamp());
}

void ClearBotAuctionFail(uint32 charId, uint16 itemId)
{
    db::preparedStmt("DELETE FROM world_bot_ah WHERE charid = ? AND itemid = ?", charId, itemId);
}

void DeleteBotAuctionData(uint32 charId)
{
    // Unsold listings would otherwise sell for a character that no longer exists.
    db::preparedStmt("DELETE FROM auction_house WHERE seller = ? AND sale = 0", charId);
    db::preparedStmt("DELETE FROM world_bot_ah WHERE charid = ?", charId);
    ForgetBotAuctionItems(charId);
}

// ---- The augmented bazaar ------------------------------------------------------

namespace
{

constexpr uint8 kBazaarSold      = 1;
constexpr uint8 kBazaarWithdrawn = 2;
constexpr uint8 kBazaarExpired   = 3;

// A listed piece from its bytes, augments applied (as a char's item is on load).
auto bazaarItem(uint16 itemId, const uint8* extra) -> std::unique_ptr<CItem>
{
    auto PItem = xi::items::spawn(itemId);
    if (PItem == nullptr)
    {
        return nullptr;
    }
    std::memcpy(PItem->m_extra, extra, sizeof(PItem->m_extra));
    if (auto* PEquip = dynamic_cast<CItemEquipment*>(PItem.get()))
    {
        for (uint8 augSlot = 0; augSlot < 4; ++augSlot)
        {
            if (PEquip->getAugment(augSlot) != 0)
            {
                PEquip->ApplyAugment(augSlot);
            }
        }
    }
    return PItem;
}

// Into someone's delivery box (the trigger picks the slot). itemId 0xFFFF is
// gil (quantity = amount, subId = the item sold), as an AH sale's.
auto deliver(uint32 charId, uint16 itemId, uint16 subId, uint32 quantity, const uint8* extra) -> bool
{
    uint8       none[CItem::extra_size]{};
    std::string name;
    if (const auto who = db::preparedStmt("SELECT charname FROM chars WHERE charid = ?", charId); who && who->next())
    {
        name = who->get<std::string>("charname");
    }
    const auto rset = db::preparedStmt("INSERT INTO delivery_box (charid, charname, box, itemid, itemsubid, quantity, extra, senderid, sender) "
                                       "VALUES (?, ?, 1, ?, ?, ?, ?, 0, 'Bazaar')",
                                       charId, name, itemId, subId, quantity, extra ? extra : none);
    return rset && rset->rowsAffected();
}

} // namespace

auto ListBazaarItem(uint32 charId, uint8 location, uint8 slot, uint32 price, bool junk) -> uint32
{
    auto* PChar  = zoneutils::GetChar(charId);
    auto* PStore = PChar ? PChar->getStorage(location) : nullptr;
    auto* PItem  = PStore ? PStore->GetItem(slot) : nullptr;
    auto* PEquip = dynamic_cast<CItemEquipment*>(PItem);
    if (PEquip == nullptr || PEquip->getAugment(0) == 0 || price == 0 || PItem->getQuantity() != 1)
    {
        return 0; // only augmented gear
    }
    for (uint8 equipSlot = 0; equipSlot <= SLOT_BACK; ++equipSlot)
    {
        if (PChar->getEquip(static_cast<SLOTTYPE>(equipSlot)) == PItem)
        {
            return 0; // not while worn
        }
    }

    // Unsigned: its seller found it (augmented gear couldn't change hands
    // before the bazaar) - signed now, so the name goes with it from here on.
    if (PItem->getSignature().empty())
    {
        PItem->setSignature(PChar->getName());
    }

    const uint16 itemId = PItem->getID();
    uint8        extra[CItem::extra_size];
    std::memcpy(extra, PItem->m_extra, sizeof(extra));
    const auto finder = PItem->getSignature();

    auto tx = ItemClaimTransaction::start(PChar);
    if (!tx || !tx->take(location, slot, 1) || !tx->commit())
    {
        return 0;
    }

    const auto now  = static_cast<uint32>(earth_time::timestamp());
    const auto rset = db::preparedStmt("INSERT INTO world_bazaar_listings (seller, seller_name, seller_bot, itemid, extra, finder, price, listed_at, junk) "
                                       "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
                                       charId, PChar->getName(), IsBotEntity(PChar) ? 1 : 0, itemId, extra, finder, price, now, junk ? 1 : 0);
    if (!rset || !rset->rowsAffected())
    {
        deliver(charId, itemId, 0, 1, extra); // (couldn't record it: back to its owner rather than lost)
        return 0;
    }

    uint32 id = 0;
    if (const auto last = db::preparedStmt("SELECT LAST_INSERT_ID() AS id"); last && last->next())
    {
        id = last->get<uint32>("id");
    }

    const auto name = itemName(itemId);
    LogBotEvent(charId, BotLogLevel::Detail, "item", "bazaar_listed",
                std::format("{} put {} up at the augmented bazaar for {} gil", PChar->getName(), name, price),
                std::format(R"({{"item_id":{},"item":"{}","price":{},"listing":{},"junk":{}}})", itemId, JsonEscape(name), price, id, junk));
    return id;
}

auto GetBazaarListings(uint16 itemId, uint32 limit) -> std::vector<BazaarListing>
{
    std::vector<BazaarListing> out;
    const auto rset = itemId != 0
        ? db::preparedStmt("SELECT id, seller, seller_name, seller_bot, itemid, finder, price, listed_at, junk FROM world_bazaar_listings "
                           "WHERE status = 0 AND itemid = ? ORDER BY price ASC LIMIT ?", itemId, limit)
        : db::preparedStmt("SELECT id, seller, seller_name, seller_bot, itemid, finder, price, listed_at, junk FROM world_bazaar_listings "
                           "WHERE status = 0 ORDER BY listed_at DESC LIMIT ?", limit);
    FOR_DB_MULTIPLE_RESULTS(rset)
    {
        BazaarListing l;
        l.id         = rset->get<uint32>("id");
        l.seller     = rset->get<uint32>("seller");
        l.sellerName = rset->get<std::string>("seller_name");
        l.sellerBot  = rset->get<uint8>("seller_bot") != 0;
        l.itemId     = rset->get<uint16>("itemid");
        l.finder     = rset->get<std::string>("finder");
        l.price      = rset->get<uint32>("price");
        l.listedAt   = rset->get<uint32>("listed_at");
        l.junk       = rset->get<uint8>("junk") != 0;
        out.push_back(std::move(l));
    }
    return out;
}

auto GetBazaarDemand(uint16 itemId) -> BazaarDemand
{
    BazaarDemand d;
    const auto* PEquip = dynamic_cast<const CItemEquipment*>(xi::items::lookup(itemId));
    if (PEquip != nullptr)
    {
        const uint32 jobs  = PEquip->getJobs();
        const uint8  level = PEquip->getReqLvl();
        const auto rset = db::preparedStmt("SELECT COUNT(*) AS n FROM world_bots w JOIN char_stats s ON s.charid = w.charid "
                                           "WHERE (? & (1 << (s.mjob - 1))) <> 0 AND s.mlvl BETWEEN ? AND ?",
                                           jobs, level, level + 12);
        if (rset && rset->next())
        {
            d.wanters = rset->get<uint32>("n");
        }
    }
    const auto since = static_cast<uint32>(earth_time::timestamp()) - 14 * 86400;
    if (const auto rset = db::preparedStmt("SELECT COUNT(*) AS n, COALESCE(AVG(price), 0) AS avg FROM world_bazaar_listings "
                                           "WHERE itemid = ? AND status = 1 AND closed_at >= ?", itemId, since);
        rset && rset->next())
    {
        d.sold     = rset->get<uint32>("n");
        d.avgPrice = static_cast<uint32>(rset->get<double>("avg"));
    }
    if (const auto rset = db::preparedStmt("SELECT COUNT(*) AS n FROM world_bazaar_listings WHERE itemid = ? AND status = 0", itemId);
        rset && rset->next())
    {
        d.listed = rset->get<uint32>("n");
    }
    return d;
}

auto SpawnBazaarItem(uint32 listingId) -> std::unique_ptr<CItem>
{
    const auto rset = db::preparedStmt("SELECT itemid, extra FROM world_bazaar_listings WHERE id = ? AND status = 0", listingId);
    if (!rset || !rset->next())
    {
        return nullptr;
    }
    uint8 extra[CItem::extra_size]{};
    db::extractFromBlob(rset, "extra", extra);
    return bazaarItem(rset->get<uint16>("itemid"), extra);
}

auto BuyBazaarItem(uint32 charId, uint32 listingId, uint32 maxPrice) -> uint32
{
    auto* PChar = zoneutils::GetChar(charId);
    if (PChar == nullptr || PChar->getStorage(LOC_INVENTORY)->GetFreeSlotsCount() == 0)
    {
        return 0;
    }

    uint32 seller = 0;
    uint32 price  = 0;
    uint16 itemId = 0;
    uint8  extra[CItem::extra_size]{};
    {
        const auto rset = db::preparedStmt("SELECT seller, itemid, extra, price FROM world_bazaar_listings WHERE id = ? AND status = 0", listingId);
        if (!rset || !rset->next())
        {
            return 0;
        }
        seller = rset->get<uint32>("seller");
        itemId = rset->get<uint16>("itemid");
        price  = rset->get<uint32>("price");
        db::extractFromBlob(rset, "extra", extra);
    }
    auto* PGil = PChar->getStorage(LOC_INVENTORY)->GetItem(0);
    if (seller == charId || price > maxPrice || PGil == nullptr || PGil->getQuantity() < price)
    {
        return 0;
    }

    auto PItem = bazaarItem(itemId, extra);
    if (PItem == nullptr)
    {
        return 0;
    }
    // One Rare piece at a time, as anywhere.
    if (PItem->hasFlag(ItemFlag::Rare) && charutils::HasItem(PChar, itemId))
    {
        return 0;
    }

    // Claim it first (one buyer only), then pay and take it - or let it go again.
    const auto now   = static_cast<uint32>(earth_time::timestamp());
    const auto claim = db::preparedStmt("UPDATE world_bazaar_listings SET status = ?, buyer = ?, buyer_name = ?, closed_at = ? WHERE id = ? AND status = 0",
                                        kBazaarSold, charId, PChar->getName(), now, listingId);
    if (!claim || !claim->rowsAffected())
    {
        return 0;
    }

    auto tx = ItemClaimTransaction::start(PChar);
    if (!tx || !tx->pay(price) || !tx->give(LOC_INVENTORY, std::move(PItem), Silence::Yes) || !tx->commit())
    {
        db::preparedStmt("UPDATE world_bazaar_listings SET status = 0, buyer = 0, buyer_name = '', closed_at = 0 WHERE id = ?", listingId);
        return 0;
    }

    deliver(seller, kGilItemId, itemId, price, nullptr); // the seller's gil

    // Its sponsor's request for this listing (or this item) is met; anyone
    // else's for this listing is gone.
    db::preparedStmt("UPDATE world_bazaar_requests SET status = IF(charid = ?, 1, 3), closed_at = ? WHERE listing = ? AND status = 0", charId, now, listingId);
    db::preparedStmt("UPDATE world_bazaar_requests SET status = 1, closed_at = ?, listing = ? WHERE charid = ? AND listing = 0 AND itemid = ? AND status = 0",
                     now, listingId, charId, itemId);

    const auto name = itemName(itemId);
    LogBotEvent(charId, BotLogLevel::Notable, "item", "bazaar_bought",
                std::format("{} bought {} at the augmented bazaar for {} gil", PChar->getName(), name, price),
                std::format(R"({{"item_id":{},"item":"{}","price":{},"listing":{}}})", itemId, JsonEscape(name), price, listingId));
    return price;
}

auto CloseBazaarListing(uint32 listingId, uint8 status) -> bool
{
    if (status != kBazaarWithdrawn && status != kBazaarExpired)
    {
        return false;
    }

    uint32 seller = 0;
    uint16 itemId = 0;
    uint8  extra[CItem::extra_size]{};
    {
        const auto rset = db::preparedStmt("SELECT seller, itemid, extra FROM world_bazaar_listings WHERE id = ? AND status = 0", listingId);
        if (!rset || !rset->next())
        {
            return false;
        }
        seller = rset->get<uint32>("seller");
        itemId = rset->get<uint16>("itemid");
        db::extractFromBlob(rset, "extra", extra);
    }

    const auto now   = static_cast<uint32>(earth_time::timestamp());
    const auto claim = db::preparedStmt("UPDATE world_bazaar_listings SET status = ?, closed_at = ? WHERE id = ? AND status = 0", status, now, listingId);
    if (!claim || !claim->rowsAffected())
    {
        return false;
    }

    deliver(seller, itemId, 0, 1, extra); // back to its seller, bytes and all
    db::preparedStmt("UPDATE world_bazaar_requests SET status = 3, closed_at = ? WHERE listing = ? AND status = 0", now, listingId);
    return true;
}

} // namespace botutils
