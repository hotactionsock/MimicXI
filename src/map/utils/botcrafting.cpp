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

#include "botcrafting.h"

#include "common/database.h"
#include "common/logging.h"
#include "lua/luautils.h"

#include "ai/ai_container.h"
#include "ai/controllers/world_bot_controller.h"
#include "ai/states/synth_state.h"
#include "entities/char_entity.h"
#include "item_container.h"
#include "map_engine.h"
#include "map_networking.h"
#include "map_session.h"
#include "map_session_container.h"
#include "packet_system.h"
#include "packets/basic.h"
#include "packets/c2s/0x029_item_move.h"
#include "packets/c2s/0x096_combine_ask.h"

#include <algorithm>
#include <unordered_set>

namespace botutils
{

namespace
{

constexpr uint16 kFirstCrystal   = 4096; // Fire .. Dark Crystal
constexpr uint16 kLastCrystal    = 4103;
constexpr uint8  kFirstCraftSkill = 49;  // xi::SkillType::Woodworking
constexpr auto   kSynthGap       = std::chrono::seconds(15); // GP_CLI_COMMAND_COMBINE_ASK's own minimum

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

std::vector<BotRecipe>                 g_recipes;
std::unordered_map<uint32, size_t>     g_recipeIndex;
std::unordered_set<uint16>             g_synthResults;
bool                                   g_loaded = false;

void loadRecipes()
{
    if (g_loaded)
    {
        return;
    }
    g_loaded = true;

    const auto rset = db::preparedStmt("SELECT ID, Desynth, KeyItem, Wood, Smith, Gold, Cloth, Leather, Bone, Alchemy, Cook, Crystal, "
                                       "Ingredient1, Ingredient2, Ingredient3, Ingredient4, Ingredient5, Ingredient6, Ingredient7, Ingredient8, "
                                       "Result, ResultQty, IFNULL(content_tag, '') AS content_tag FROM synth_recipes");
    FOR_DB_MULTIPLE_RESULTS(rset)
    {
        const auto result = rset->get<uint16>("Result");
        if (rset->get<uint8>("Desynth") != 0)
        {
            continue;
        }

        // Content that's off on this server (SoA, Abyssea...): the synthesis
        // refuses those recipes (synthutils::resolveRecipe) - bots picked
        // them anyway and sat there unable to make anything.
        if (const auto tag = rset->get<std::string>("content_tag"); !tag.empty() && !luautils::IsContentEnabled(tag))
        {
            continue;
        }
        if (result != 0)
        {
            g_synthResults.insert(result);
        }

        const auto crystal = rset->get<uint16>("Crystal");
        if (rset->get<uint32>("KeyItem") != 0 || crystal < kFirstCrystal || crystal > kLastCrystal || result == 0)
        {
            continue;
        }

        BotRecipe recipe{};
        recipe.id        = rset->get<uint32>("ID");
        recipe.crystal   = crystal;
        recipe.result    = result;
        recipe.resultQty = std::max<uint8>(1, rset->get<uint8>("ResultQty"));

        static const std::array<const char*, kCraftCount> kCraftColumns = { "Wood", "Smith", "Gold", "Cloth", "Leather", "Bone", "Alchemy", "Cook" };
        for (uint8 i = 0; i < kCraftCount; ++i)
        {
            recipe.levels[i] = rset->get<uint8>(kCraftColumns[i]);
        }

        std::unordered_map<uint16, uint8> counts;
        for (uint8 i = 1; i <= 8; ++i)
        {
            if (const auto itemId = rset->get<uint16>(std::format("Ingredient{}", i)); itemId != 0)
            {
                ++counts[itemId];
            }
        }
        if (counts.empty())
        {
            continue;
        }
        recipe.ingredients.assign(counts.begin(), counts.end());

        g_recipeIndex[recipe.id] = g_recipes.size();
        g_recipes.push_back(std::move(recipe));
    }

    ShowInfo("botutils: %u recipes for world bots' crafting", static_cast<uint32>(g_recipes.size()));
}

} // namespace

auto GetBotCraftSkills(uint32 charId) -> std::array<BotCraftSkill, kCraftCount>
{
    std::array<BotCraftSkill, kCraftCount> skills{};
    if (auto* PChar = liveBot(charId))
    {
        for (uint8 i = 0; i < kCraftCount; ++i)
        {
            const uint8 skillId = kFirstCraftSkill + i;
            skills[i].level     = PChar->RealSkills.skill[skillId] / 10.0f;
            skills[i].rank      = PChar->RealSkills.rank[skillId];
            skills[i].cap       = static_cast<uint8>((skills[i].rank + 1) * 10);
        }
    }
    return skills;
}

auto FindBotRecipes(uint8 craft, uint8 minLevel, uint8 maxLevel) -> std::vector<const BotRecipe*>
{
    loadRecipes();

    std::vector<const BotRecipe*> found;
    if (craft >= kCraftCount)
    {
        return found;
    }

    for (const auto& recipe : g_recipes)
    {
        const uint8 level = recipe.levels[craft];
        if (level != 0 && level >= minLevel && level <= maxLevel)
        {
            found.push_back(&recipe);
        }
    }
    return found;
}

auto GetBotRecipe(uint32 recipeId) -> const BotRecipe*
{
    loadRecipes();
    const auto it = g_recipeIndex.find(recipeId);
    return it == g_recipeIndex.end() ? nullptr : &g_recipes[it->second];
}

auto IsBotSynthing(uint32 charId) -> bool
{
    auto* PChar = liveBot(charId);
    return PChar != nullptr && (PChar->animation == xi::Animation::Synth || PChar->PAI->IsCurrentState<CSynthState>());
}

auto StartBotSynth(uint32 charId, uint32 recipeId) -> bool
{
    auto*       PChar  = liveBot(charId);
    const auto* recipe = GetBotRecipe(recipeId);
    if (PChar == nullptr || recipe == nullptr || PChar->isDead() || PChar->PAI->IsEngaged() || IsBotSynthing(charId) ||
        PChar->m_LastSynthTime + kSynthGap > timer::now())
    {
        return false;
    }

    auto* PInventory = PChar->getStorage(LOC_INVENTORY);

    // Where each needed item sits: the crystal, then each ingredient - one
    // entry per unit, a slot used as many times as it holds (as the client sends).
    uint8 crystalSlot = 0;
    for (uint8 slot = 1; slot <= PInventory->GetSize() && crystalSlot == 0; ++slot)
    {
        if (auto* PItem = PInventory->GetItem(slot); PItem && PItem->getID() == recipe->crystal && PItem->getQuantity() > 0 && !PItem->isBusy())
        {
            crystalSlot = slot;
        }
    }
    if (crystalSlot == 0)
    {
        return false;
    }

    std::vector<std::pair<uint16, uint8>> entries; // item id, inventory slot
    for (const auto& [itemId, needed] : recipe->ingredients)
    {
        uint8 left = needed;
        for (uint8 slot = 1; slot <= PInventory->GetSize() && left > 0; ++slot)
        {
            auto* PItem = PInventory->GetItem(slot);
            if (PItem == nullptr || PItem->getID() != itemId || PItem->isBusy())
            {
                continue;
            }
            const uint8 take = static_cast<uint8>(std::min<uint32>(left, PItem->getQuantity()));
            for (uint8 i = 0; i < take; ++i)
            {
                entries.emplace_back(itemId, slot);
            }
            left -= take;
        }
        if (left > 0)
        {
            return false; // short of this ingredient
        }
    }
    if (entries.empty() || entries.size() > 8)
    {
        return false;
    }

    // Standing still, as a synth needs.
    if (auto* controller = dynamic_cast<CWorldBotController*>(PChar->PAI->GetController()))
    {
        controller->ClearWanderTarget();
    }
    if (auto* path = PChar->PAI->PathFind.get())
    {
        path->Clear();
    }

    CBasicPacket packet;
    packet.setType(static_cast<uint16>(GP_CLI_COMMAND_COMBINE_ASK::packetId));
    packet.setSize(sizeof(GP_CLI_COMMAND_COMBINE_ASK));
    auto* ask       = packet.as<GP_CLI_COMMAND_COMBINE_ASK>();
    ask->Crystal    = recipe->crystal;
    ask->CrystalIdx = crystalSlot;
    ask->Items      = static_cast<uint8>(entries.size());
    for (size_t i = 0; i < entries.size(); ++i)
    {
        ask->ItemNo[i]  = entries[i].first;
        ask->TableNo[i] = entries[i].second;
    }

    g_PMapEngine->networking().packetSystem().dispatch(packet.getType(), PChar->PSession, PChar, packet);
    return IsBotSynthing(charId);
}

auto GetBotCraftCounts() -> std::unordered_map<uint8, uint32>
{
    std::unordered_map<uint8, uint32> counts;

    const auto total = db::preparedStmt("SELECT COUNT(*) AS n FROM world_bots");
    FOR_DB_SINGLE_RESULT(total)
    {
        counts[0] = total->get<uint32>("n");
    }

    const auto rset = db::preparedStmt("SELECT v.value, COUNT(*) AS n FROM char_vars v JOIN world_bots w ON w.charid = v.charid "
                                       "WHERE v.varname = '[WB]CraftMain' GROUP BY v.value");
    FOR_DB_MULTIPLE_RESULTS(rset)
    {
        counts[static_cast<uint8>(rset->get<int32>("value"))] = rset->get<uint32>("n");
    }
    return counts;
}

namespace
{
auto storesFor(bool home) -> std::vector<CONTAINER_ID>
{
    std::vector<CONTAINER_ID> stores = { LOC_MOGCASE, LOC_MOGSATCHEL, LOC_MOGSACK };
    if (home)
    {
        stores.insert(stores.end(), { LOC_MOGSAFE, LOC_MOGSAFE2, LOC_STORAGE, LOC_MOGLOCKER });
    }
    return stores;
}
} // namespace

auto GetBotStoredCounts(uint32 charId, bool home) -> std::unordered_map<uint16, uint32>
{
    std::unordered_map<uint16, uint32> counts;
    if (auto* PChar = liveBot(charId))
    {
        for (const auto location : storesFor(home))
        {
            if (auto* PStore = PChar->getStorage(location))
            {
                for (uint8 slot = 1; slot <= PStore->GetSize(); ++slot)
                {
                    if (auto* PItem = PStore->GetItem(slot); PItem != nullptr && !PItem->isBusy())
                    {
                        counts[PItem->getID()] += PItem->getQuantity();
                    }
                }
            }
        }
    }
    return counts;
}

auto RetrieveBotItems(uint32 charId, const std::unordered_map<uint16, uint32>& want, bool home) -> uint32
{
    auto* PChar = liveBot(charId);
    if (PChar == nullptr || want.empty())
    {
        return 0;
    }

    auto* PInventory = PChar->getStorage(LOC_INVENTORY);
    auto  left       = want;
    uint32 moved     = 0;

    // At its Mog House: the Safe and Storage open, as for a player inside.
    const auto previousMogHouse = PChar->m_moghouseID;
    if (home)
    {
        PChar->m_moghouseID = PChar->id;
    }

    for (const auto location : storesFor(home))
    {
        auto* PStore = PChar->getStorage(location);
        if (PStore == nullptr)
        {
            continue;
        }

        for (uint8 slot = 1; slot <= PStore->GetSize(); ++slot)
        {
            auto* PItem = PStore->GetItem(slot);
            if (PItem == nullptr || PItem->isBusy())
            {
                continue;
            }
            auto it = left.find(PItem->getID());
            if (it == left.end() || it->second == 0)
            {
                continue;
            }
            if (PInventory->GetFreeSlotsCount() == 0)
            {
                break;
            }

            const auto take   = std::min<uint32>(it->second, PItem->getQuantity());
            const auto before = PItem->getQuantity();

            CBasicPacket packet;
            packet.setType(static_cast<uint16>(GP_CLI_COMMAND_ITEM_MOVE::packetId));
            packet.setSize(sizeof(GP_CLI_COMMAND_ITEM_MOVE));
            auto* move       = packet.as<GP_CLI_COMMAND_ITEM_MOVE>();
            move->ItemNum    = take;
            move->Category1  = location;
            move->Category2  = LOC_INVENTORY;
            move->ItemIndex1 = slot;
            move->ItemIndex2 = 0xFF; // any free slot
            g_PMapEngine->networking().packetSystem().dispatch(packet.getType(), PChar->PSession, PChar, packet);

            auto*       PAfter = PStore->GetItem(slot);
            const auto  now    = PAfter ? PAfter->getQuantity() : 0;
            const uint32 got   = before > now ? before - now : 0;
            it->second -= std::min(it->second, got);
            moved += got;
        }
    }

    PChar->m_moghouseID = previousMogHouse;
    return moved;
}

auto IsSynthResult(uint16 itemId) -> bool
{
    loadRecipes();
    return g_synthResults.contains(itemId);
}

} // namespace botutils
