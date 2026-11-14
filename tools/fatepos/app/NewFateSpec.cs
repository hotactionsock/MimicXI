using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Text;

namespace FatePosTool;

public enum LootBand
{
    VictoryGuaranteed,
    VictoryBronze,
    VictorySilver,
    VictoryGold,
    FailGuaranteed,
    FailBronze,
    FailSilver,
    FailGold,
}

public sealed class LootRowSpec
{
    public LootBand Band;
    public string ItemName = "";
    public int Weight; // 0 for VictoryGuaranteed (no weight - always drops)
}

public sealed class NewMobGroupSpec
{
    public string TemplateName = "";
    public int? TemplateZoneId; // set only when the template was borrowed from a different zone's mobs.yaml
    public string DisplayName = "";
    public int Count = 1;
    public bool IsBoss;
    public double HpMultiplier = 1;
    public double Size;
    public bool UseNavmeshRandom = true;
}

/// <summary>
/// Everything needed to author a brand-new FATE event block. Positions that
/// weren't captured live are emitted as the same "{ 0, 0, 0, 0 }" placeholders
/// the rest of the codebase uses, so the new event shows up in the main slot
/// list ready to survey exactly like any pre-existing stub event.
/// </summary>
public sealed class NewFateSpec
{
    public string Id = "";
    public string Name = "";
    public int Level = 10;
    public int Duration = 600;
    public bool ChainOnly;
    public string ChainOnWin = "";
    public int ProgressVal = 1;
    public string MapPos = "";

    public bool IsBoss;
    public int BossStars = 1; // 1-3; only written when > 1 (missing = 1 star)
    public int MinCooldown = 5400;
    public string BossWarning1 = "";
    public string BossWarning2 = "";

    public string ObjectiveType = "kill";
    public int ObjectiveCount = 10;

    public bool AreaCaptured;
    public double AreaX, AreaY, AreaZ;
    public double AreaRadius = 20;

    public bool EntryCaptured;
    public double EntryX, EntryY, EntryZ;
    public int EntryRot;

    public List<NewMobGroupSpec> MobGroups = new();

    public int RewardVictoryGold = 1000, RewardVictorySilver = 500, RewardVictoryBronze = 250;
    public int RewardFailGold = 250, RewardFailSilver = 125, RewardFailBronze = 60;

    public List<LootRowSpec> LootRows = new();

    private const string I8 = "        ";
    private const string I12 = "            ";
    private const string I16 = "                ";
    private const string I20 = "                    ";
    private const string I24 = "                        ";

    private static string Fmt(double v) => v.ToString("0.000", CultureInfo.InvariantCulture);

    private static string FmtCompact(double v) =>
        v == Math.Floor(v) ? ((long)v).ToString(CultureInfo.InvariantCulture) : Fmt(v);

    private string BuildGuaranteedList(LootBand band)
    {
        var items = LootRows.Where(r => r.Band == band).Select(r => $"xi.item.{r.ItemName}").ToList();
        return items.Count == 0 ? "{}" : "{ " + string.Join(", ", items) + " }";
    }

    private string BuildWeightedList(LootBand band)
    {
        var items = LootRows.Where(r => r.Band == band).Select(r => $"{{ xi.item.{r.ItemName}, {r.Weight} }}").ToList();
        return items.Count == 0 ? "{}" : "{ " + string.Join(", ", items) + " }";
    }

    /// <summary>Builds the full "-- banner\n{ ... }," block, 8-space indented, ready for FateZoneFile.AppendNewEvent.</summary>
    public string BuildEventText(int zoneId)
    {
        var sb = new StringBuilder();

        sb.Append(I8).Append("-----------------------------------\n");
        sb.Append(I8).Append("-- ").Append(Name).Append('\n');
        sb.Append(I8).Append("-----------------------------------\n");
        sb.Append(I8).Append("{\n");

        sb.Append(I12).Append($"id          = \"{Id}\",\n");
        sb.Append(I12).Append($"name        = \"{Name}\",\n");
        sb.Append(I12).Append($"level       = {Level},\n");
        sb.Append(I12).Append($"duration    = {Duration},\n");
        sb.Append(I12).Append($"chainOnly   = {(ChainOnly ? "true" : "false")},\n");
        if (!string.IsNullOrWhiteSpace(ChainOnWin))
        {
            sb.Append(I12).Append($"chainOnWin  = \"{ChainOnWin}\",\n");
        }
        sb.Append(I12).Append($"progressVal = {ProgressVal},\n");
        if (!string.IsNullOrWhiteSpace(MapPos))
        {
            sb.Append(I12).Append($"mapPos      = \"{MapPos}\",\n");
        }
        if (IsBoss)
        {
            sb.Append(I12).Append("isBoss      = true,\n");
            if (BossStars > 1)
            {
                sb.Append(I12).Append($"bossStars   = {Math.Clamp(BossStars, 1, 3)},\n");
            }
            sb.Append(I12).Append($"minCooldown = {MinCooldown},\n");
        }
        sb.Append('\n');

        sb.Append(I12).Append($"objective = {{ type = \"{ObjectiveType}\", count = {ObjectiveCount} }},\n");
        sb.Append('\n');

        if (IsBoss && (!string.IsNullOrWhiteSpace(BossWarning1) || !string.IsNullOrWhiteSpace(BossWarning2)))
        {
            sb.Append(I12).Append("bossWarnings =\n");
            sb.Append(I12).Append("{\n");
            if (!string.IsNullOrWhiteSpace(BossWarning1))
            {
                sb.Append(I16).Append($"\"{BossWarning1}\",\n");
            }
            if (!string.IsNullOrWhiteSpace(BossWarning2))
            {
                sb.Append(I16).Append($"\"{BossWarning2}\",\n");
            }
            sb.Append(I12).Append("},\n");
            sb.Append('\n');
        }

        string areaTuple = AreaCaptured
            ? $"{{ {Fmt(AreaX)}, {Fmt(AreaY)}, {Fmt(AreaZ)}, {FmtCompact(AreaRadius)} }}"
            : $"{{ 0, 0, 0, {FmtCompact(AreaRadius)} }}";
        sb.Append(I12).Append($"area = {areaTuple},\n");
        sb.Append('\n');

        string entryTuple = EntryCaptured
            ? $"{{ {Fmt(EntryX)}, {Fmt(EntryY)}, {Fmt(EntryZ)}, {EntryRot} }}, -- !pos {Fmt(EntryX)} {Fmt(EntryY)} {Fmt(EntryZ)} {zoneId}"
            : $"{{ 0, 0, 0, 0 }}, -- TODO: !pos survey {zoneId}";
        sb.Append(I12).Append($"entryPos = {entryTuple}\n");
        sb.Append('\n');

        sb.Append(I12).Append("mobs =\n");
        sb.Append(I12).Append("{\n");
        foreach (var group in MobGroups)
        {
            sb.Append(I16).Append("{\n");
            sb.Append(I20).Append($"templateName = \"{group.TemplateName}\",\n");
            if (group.TemplateZoneId.HasValue)
            {
                sb.Append(I20).Append($"templateZoneId = {group.TemplateZoneId.Value},\n");
            }
            sb.Append(I20).Append($"name        = string.char(0xA6) .. \"{group.DisplayName}\",\n");
            sb.Append(I20).Append($"count       = {group.Count},\n");
            if (group.IsBoss)
            {
                sb.Append(I20).Append("isBoss       = true,\n");
                sb.Append(I20).Append($"hpMultiplier = {FmtCompact(group.HpMultiplier)},\n");
                if (group.Size > 0)
                {
                    sb.Append(I20).Append($"size         = {FmtCompact(group.Size)},\n");
                }
            }
            sb.Append(I20).Append("spawnPoints =\n");
            sb.Append(I20).Append("{\n");
            if (!group.UseNavmeshRandom)
            {
                for (int i = 0; i < group.Count; i++)
                {
                    sb.Append(I24).Append($"{{ 0, 0, 0, 0 }}, -- TODO: !pos survey {zoneId}\n");
                }
            }
            sb.Append(I20).Append("},\n");
            sb.Append(I16).Append("},\n");
        }
        sb.Append(I12).Append("},\n");
        sb.Append('\n');

        sb.Append(I12).Append("rewards =\n");
        sb.Append(I12).Append("{\n");
        sb.Append(I16).Append("victory =\n");
        sb.Append(I16).Append("{\n");
        sb.Append(I20).Append($"gold   = {{ exp = {RewardVictoryGold} }},\n");
        sb.Append(I20).Append($"silver = {{ exp = {RewardVictorySilver} }},\n");
        sb.Append(I20).Append($"bronze = {{ exp = {RewardVictoryBronze} }},\n");
        sb.Append(I16).Append("},\n");
        sb.Append(I16).Append("fail =\n");
        sb.Append(I16).Append("{\n");
        sb.Append(I20).Append($"gold   = {{ exp = {RewardFailGold} }},\n");
        sb.Append(I20).Append($"silver = {{ exp = {RewardFailSilver} }},\n");
        sb.Append(I20).Append($"bronze = {{ exp = {RewardFailBronze} }},\n");
        sb.Append(I16).Append("},\n");
        sb.Append(I12).Append("},\n");
        sb.Append('\n');

        sb.Append(I12).Append("loot =\n");
        sb.Append(I12).Append("{\n");
        sb.Append(I16).Append("victory =\n");
        sb.Append(I16).Append("{\n");
        sb.Append(I20).Append($"guaranteed = {BuildGuaranteedList(LootBand.VictoryGuaranteed)},\n");
        sb.Append(I20).Append($"bronze = {BuildWeightedList(LootBand.VictoryBronze)},\n");
        sb.Append(I20).Append($"silver = {BuildWeightedList(LootBand.VictorySilver)},\n");
        sb.Append(I20).Append($"gold   = {BuildWeightedList(LootBand.VictoryGold)},\n");
        sb.Append(I16).Append("},\n");
        sb.Append(I16).Append("fail =\n");
        sb.Append(I16).Append("{\n");
        sb.Append(I20).Append($"guaranteed = {BuildGuaranteedList(LootBand.FailGuaranteed)},\n");
        sb.Append(I20).Append($"bronze = {BuildWeightedList(LootBand.FailBronze)},\n");
        sb.Append(I20).Append($"silver = {BuildWeightedList(LootBand.FailSilver)},\n");
        sb.Append(I20).Append($"gold   = {BuildWeightedList(LootBand.FailGold)},\n");
        sb.Append(I16).Append("},\n");
        sb.Append(I12).Append("},\n");

        sb.Append(I8).Append("},");

        return sb.ToString();
    }
}
