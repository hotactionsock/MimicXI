using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text;
using System.Text.RegularExpressions;

namespace FatePosTool;

public enum SlotKind
{
    Area,
    EntryPos,
    MapPos,
    SpawnPoint,
}

/// <summary>
/// One fillable position (or mapPos string) inside a FATE zone script.
/// Carries the raw character offsets it was parsed from so an edit can be
/// applied as a surgical text splice, leaving every comment, blank line and
/// tab/space quirk elsewhere in the hand-authored file untouched.
/// </summary>
public sealed class FateSlot
{
    public required string EventId;
    public required string EventName;
    public required string Label;
    public required SlotKind Kind;

    public double X, Y, Z;
    public int Rot;
    public double Radius;
    public string? MapPosText;
    public bool IsPlaceholder;
    public int MobGroupIndex = -1;

    // --- Editing metadata, not for display ---
    public int TupleStart;
    public int TupleEnd;   // inclusive index of the closing '}' (or closing '"' for MapPos)
    public int LineEnd;    // index of end-of-line after the tuple, for trailing-comment splicing
    public bool HasField;  // false only for an absent mapPos field
    public int InsertAfterPos;
    public string InsertIndent = "";

    public string DisplayValue => Kind == SlotKind.MapPos
        ? (string.IsNullOrWhiteSpace(MapPosText) ? "(none)" : MapPosText!)
        : $"{X:0.000}, {Y:0.000}, {Z:0.000}" + (Kind == SlotKind.Area ? "" : $", rot {Rot}");
}

/// <summary>
/// Non-position, editable metadata for one FATE event: level, timing, the
/// objective, and EXP rewards. Carries the same kind of value-only char spans
/// as FateSlot so an edit is a surgical splice, not a file rewrite.
/// </summary>
public sealed class FateEventInfo
{
    public required string Id;
    public required string Name;

    public int Level;
    public int Duration;
    public int ProgressVal;
    public bool ChainOnly;
    public string ChainOnWin = "";
    public bool IsBoss;
    public int BossStars = 1; // 1-3; server treats a missing bossStars as 1
    public int MinCooldown;
    public string ObjectiveType = "";
    public int ObjectiveCount;

    public string BossWarning1 = "";
    public string BossWarning2 = "";

    public int RewardVictoryGold, RewardVictorySilver, RewardVictoryBronze;
    public int RewardFailGold, RewardFailSilver, RewardFailBronze;

    public List<FateMobGroup> MobGroups = new();
    public List<LootRowSpec> LootRows = new();

    internal (int Start, int End)? IdSpan, NameSpan;
    internal (int Start, int End)? LevelSpan, DurationSpan, ProgressValSpan, ObjTypeSpan, ObjCountSpan;
    internal (int Start, int End)? RVGSpan, RVSSpan, RVBSpan, RFGSpan, RFSSpan, RFBSpan;
    internal Dictionary<LootBand, (int Start, int End)> LootBandSpans = new();

    internal (int Start, int End)? BossStarsSpan;
    internal int BossStarsInsertAfterPos; // end of the isBoss line; 0 if the event has no isBoss field
    internal string BossStarsInsertIndent = "";

    internal bool HasBossWarningsField;
    internal (int Start, int End)? BossWarningsFieldSpan; // "bossWarnings" keyword through closing '}', no trailing comma
    internal int BossWarningsInsertAfterPos;
    internal string BossWarningsInsertIndent = "";

    public override string ToString() => $"{Id} - {Name} (Lv{Level})";
}

/// <summary>
/// One editable mob group within an existing FATE. templateName is what
/// actually matters for "is this the right mob" - the display name is just
/// flavour text shown to players. Count drives how many spawnPoints tuples
/// the group needs; resizing is handled separately from the scalar fields
/// since it means growing/shrinking an array, not replacing a value.
/// </summary>
public sealed class FateMobGroup
{
    public required string EventId;
    public int Index; // 0-based position in this event's mobs array - stable identity across edits
    public required string TemplateName;
    public int? TemplateZoneId;
    public required string DisplayName;
    public int Count;
    public bool IsBoss;
    public double HpMultiplier = 1;
    public double Size;
    public bool HasBossFields; // isBoss/hpMultiplier/size only editable if already present
    public int SpawnPointCount;

    internal (int Start, int End)? TemplateNameSpan, TemplateZoneIdSpan, DisplayNameSpan, CountSpan, HpMultiplierSpan, SizeSpan;
    internal (int Start, int End) SpawnPointsArraySpan;
    internal (int Start, int End) GroupBlockSpan;

    public override string ToString() => $"{TemplateName} x{Count}{(IsBoss ? " [boss]" : "")} - \"{DisplayName}\"";
}

public sealed class FateZoneFile
{
    private static readonly Regex ZoneIdHeaderRe = new(@"Zone ID:\s*(\d+)", RegexOptions.Compiled);

    public string Path { get; }
    public string Text { get; private set; }
    public int DeclaredZoneId { get; private set; }
    public List<FateSlot> Slots { get; private set; } = new();
    public List<FateEventInfo> Events { get; private set; } = new();

    public FateZoneFile(string path)
    {
        Path = path;
        Text = File.ReadAllText(path);
        Parse();
    }

    public void Reparse() => Parse();

    public IReadOnlyCollection<string> ExistingEventIds => Slots.Select(s => s.EventId).Distinct().ToList();

    private (int Open, int Close)? FindEventsArrayBounds()
    {
        int eventsField = IndexOfField(Text, 0, Text.Length, "events");
        if (eventsField < 0)
        {
            return null;
        }

        int open = Text.IndexOf('{', eventsField);
        int close = FindMatchingBrace(Text, open);
        return close < 0 ? null : (open, close);
    }

    /// <summary>
    /// Splices a fully-formatted event block (banner comment + "{ ... },",
    /// 8-space indented, no leading/trailing blank lines) in as the last
    /// element of the events array, matching the blank-line separator style
    /// already used between existing events.
    /// </summary>
    public void AppendNewEvent(string eventBlockText)
    {
        var bounds = FindEventsArrayBounds() ?? throw new InvalidOperationException("No 'events' array found in this file.");
        var (open, close) = bounds;
        var children = FindChildTables(Text, open, close);

        int insertAt;
        string prefix;
        if (children.Count == 0)
        {
            insertAt = open + 1;
            prefix = "\n";
        }
        else
        {
            int lastEnd = children[^1].End;
            int commaIdx = Text.IndexOf(',', lastEnd);
            insertAt = commaIdx >= 0 ? commaIdx + 1 : lastEnd + 1;
            prefix = "\n\n";
        }

        Text = Text.Substring(0, insertAt) + prefix + eventBlockText + Text.Substring(insertAt);
        Reparse();
    }

    private void Parse()
    {
        Slots = new List<FateSlot>();
        Events = new List<FateEventInfo>();

        var zoneMatch = ZoneIdHeaderRe.Match(Text);
        DeclaredZoneId = zoneMatch.Success ? int.Parse(zoneMatch.Groups[1].Value, CultureInfo.InvariantCulture) : 0;

        var bounds = FindEventsArrayBounds();
        if (bounds == null)
        {
            return;
        }

        var (eventsOpen, eventsClose) = bounds.Value;

        foreach (var (evStart, evEnd) in FindChildTables(Text, eventsOpen, eventsClose))
        {
            string id = ExtractQuotedField(Text, evStart, evEnd, "id") ?? "?";
            string name = ExtractQuotedField(Text, evStart, evEnd, "name") ?? "?";

            var eventInfo = ParseEventInfo(evStart, evEnd, id, name);
            Events.Add(eventInfo);

            AddTupleSlot(evStart, evEnd, "area", id, name, "Area coords", SlotKind.Area);
            AddTupleSlot(evStart, evEnd, "entryPos", id, name, "Entry NPC pos", SlotKind.EntryPos);
            AddMapPosSlot(evStart, evEnd, id, name);

            int mobsField = IndexOfField(Text, evStart, evEnd, "mobs");
            if (mobsField < 0)
            {
                continue;
            }

            int mobsOpen = Text.IndexOf('{', mobsField);
            int mobsClose = FindMatchingBrace(Text, mobsOpen);
            if (mobsClose < 0)
            {
                continue;
            }

            var mobGroups = FindChildTables(Text, mobsOpen, mobsClose);
            for (int gi = 0; gi < mobGroups.Count; gi++)
            {
                var (gStart, gEnd) = mobGroups[gi];

                var templateNameSpan = FindScalarValueSpan(Text, gStart, gEnd, "templateName");
                string templateName = templateNameSpan.HasValue ? SpanText(templateNameSpan.Value) : "?";
                var templateZoneIdSpan = FindScalarValueSpan(Text, gStart, gEnd, "templateZoneId");
                int? groupTemplateZoneId = templateZoneIdSpan.HasValue ? ParseIntSafe(templateZoneIdSpan.Value) : null;

                var displayNameSpan = FindQuotedValueSpan(Text, gStart, gEnd, "name");
                string mobName = CleanMobName(displayNameSpan.HasValue ? SpanText(displayNameSpan.Value) : (templateName != "?" ? templateName : $"Group {gi + 1}"));

                var groupCountSpan = FindScalarValueSpan(Text, gStart, gEnd, "count");
                int groupCount = groupCountSpan.HasValue ? ParseIntSafe(groupCountSpan.Value) : 0;

                var isBossSpan = FindScalarValueSpan(Text, gStart, gEnd, "isBoss");
                bool groupIsBoss = isBossSpan.HasValue && SpanText(isBossSpan.Value) == "true";
                var hpMultSpan = FindScalarValueSpan(Text, gStart, gEnd, "hpMultiplier");
                double hpMultiplier = hpMultSpan.HasValue ? ParseDoubleSafe(hpMultSpan.Value) : 1;
                var sizeSpan = FindScalarValueSpan(Text, gStart, gEnd, "size");
                double groupSize = sizeSpan.HasValue ? ParseDoubleSafe(sizeSpan.Value) : 0;

                var mobGroup = new FateMobGroup
                {
                    EventId = id,
                    Index = gi,
                    TemplateName = templateName,
                    TemplateZoneId = groupTemplateZoneId,
                    DisplayName = mobName,
                    Count = groupCount,
                    IsBoss = groupIsBoss,
                    HpMultiplier = hpMultiplier,
                    Size = groupSize,
                    HasBossFields = isBossSpan.HasValue,
                    TemplateNameSpan = templateNameSpan,
                    TemplateZoneIdSpan = templateZoneIdSpan,
                    DisplayNameSpan = displayNameSpan,
                    CountSpan = groupCountSpan,
                    HpMultiplierSpan = hpMultSpan,
                    SizeSpan = sizeSpan,
                    GroupBlockSpan = (gStart, gEnd),
                };
                eventInfo.MobGroups.Add(mobGroup);

                int spField = IndexOfField(Text, gStart, gEnd, "spawnPoints");
                if (spField < 0)
                {
                    continue;
                }

                int spOpen = Text.IndexOf('{', spField);
                int spClose = FindMatchingBrace(Text, spOpen);
                if (spClose < 0)
                {
                    continue;
                }

                mobGroup.SpawnPointsArraySpan = (spOpen, spClose);
                var tuples = FindChildTables(Text, spOpen, spClose);
                mobGroup.SpawnPointCount = tuples.Count;
                for (int ti = 0; ti < tuples.Count; ti++)
                {
                    var (tStart, tEnd) = tuples[ti];
                    var nums = ExtractNumbers(Text, tStart, tEnd);

                    var slot = new FateSlot
                    {
                        EventId = id,
                        EventName = name,
                        Label = $"{mobName} spawn {ti + 1}/{tuples.Count}",
                        Kind = SlotKind.SpawnPoint,
                        X = nums.Length > 0 ? nums[0] : 0,
                        Y = nums.Length > 1 ? nums[1] : 0,
                        Z = nums.Length > 2 ? nums[2] : 0,
                        Rot = nums.Length > 3 ? (int)Math.Round(nums[3]) : 0,
                        TupleStart = tStart,
                        TupleEnd = tEnd,
                        LineEnd = FindLineEnd(Text, tEnd),
                        HasField = true,
                        MobGroupIndex = gi,
                    };
                    slot.IsPlaceholder = slot.X == 0 && slot.Y == 0 && slot.Z == 0;
                    Slots.Add(slot);
                }
            }
        }
    }

    /// <summary>
    /// Applies as many points as there are placeholder spawn slots left in the
    /// given event's mob group (in slot order), skipping already-surveyed
    /// slots. Returns how many were actually applied.
    /// </summary>
    public int FillGroupSpawnPoints(string eventId, int mobGroupIndex, IReadOnlyList<(double X, double Y, double Z, int Rot)> points, int zoneId)
    {
        int applied = 0;
        foreach (var pt in points)
        {
            var next = Slots.FirstOrDefault(s =>
                s.Kind == SlotKind.SpawnPoint &&
                s.EventId == eventId &&
                s.MobGroupIndex == mobGroupIndex &&
                s.IsPlaceholder);

            if (next == null)
            {
                break;
            }

            ApplySpawnPoint(next, pt.X, pt.Y, pt.Z, pt.Rot, zoneId);
            applied++;
        }

        return applied;
    }

    private FateEventInfo ParseEventInfo(int evStart, int evEnd, string id, string name)
    {
        var info = new FateEventInfo { Id = id, Name = name };

        info.IdSpan = FindQuotedValueSpan(Text, evStart, evEnd, "id");
        info.NameSpan = FindQuotedValueSpan(Text, evStart, evEnd, "name");

        var levelSpan = FindScalarValueSpan(Text, evStart, evEnd, "level");
        if (levelSpan.HasValue) { info.Level = ParseIntSafe(levelSpan.Value); info.LevelSpan = levelSpan; }

        var durationSpan = FindScalarValueSpan(Text, evStart, evEnd, "duration");
        if (durationSpan.HasValue) { info.Duration = ParseIntSafe(durationSpan.Value); info.DurationSpan = durationSpan; }

        var progressSpan = FindScalarValueSpan(Text, evStart, evEnd, "progressVal");
        if (progressSpan.HasValue) { info.ProgressVal = ParseIntSafe(progressSpan.Value); info.ProgressValSpan = progressSpan; }

        var chainOnlySpan = FindScalarValueSpan(Text, evStart, evEnd, "chainOnly");
        info.ChainOnly = chainOnlySpan.HasValue && SpanText(chainOnlySpan.Value) == "true";

        var chainOnWinSpan = FindScalarValueSpan(Text, evStart, evEnd, "chainOnWin");
        if (chainOnWinSpan.HasValue) { info.ChainOnWin = SpanText(chainOnWinSpan.Value); }

        var isBossSpan = FindScalarValueSpan(Text, evStart, evEnd, "isBoss");
        info.IsBoss = isBossSpan.HasValue && SpanText(isBossSpan.Value) == "true";

        var bossStarsSpan = FindScalarValueSpan(Text, evStart, evEnd, "bossStars");
        if (bossStarsSpan.HasValue)
        {
            info.BossStars = Math.Clamp(ParseIntSafe(bossStarsSpan.Value), 1, 3);
            info.BossStarsSpan = bossStarsSpan;
        }
        else if (isBossSpan.HasValue)
        {
            info.BossStarsInsertAfterPos = FindLineEnd(Text, isBossSpan.Value.End);
            info.BossStarsInsertIndent = GetLineIndent(Text, isBossSpan.Value.Start);
        }

        var minCooldownSpan = FindScalarValueSpan(Text, evStart, evEnd, "minCooldown");
        if (minCooldownSpan.HasValue) { info.MinCooldown = ParseIntSafe(minCooldownSpan.Value); }

        int bossWarningsFieldIdx = IndexOfField(Text, evStart, evEnd, "bossWarnings");
        if (bossWarningsFieldIdx >= 0)
        {
            int bwOpen = Text.IndexOf('{', bossWarningsFieldIdx);
            int bwClose = FindMatchingBrace(Text, bwOpen);
            if (bwClose >= 0)
            {
                info.HasBossWarningsField = true;
                info.BossWarningsFieldSpan = (bossWarningsFieldIdx, bwClose);
                var warnings = Regex.Matches(Text.Substring(bwOpen, bwClose - bwOpen), "\"([^\"]*)\"")
                    .Select(m => m.Groups[1].Value).ToList();
                info.BossWarning1 = warnings.Count > 0 ? warnings[0] : "";
                info.BossWarning2 = warnings.Count > 1 ? warnings[1] : "";
            }
        }
        else if (info.IsBoss)
        {
            // No bossWarnings field yet on a boss event - remember where to
            // insert one if the user fills warnings in (right after
            // minCooldown, or after isBoss if minCooldown is absent too).
            var anchorSpan = minCooldownSpan ?? isBossSpan;
            if (anchorSpan.HasValue)
            {
                info.BossWarningsInsertAfterPos = FindLineEnd(Text, anchorSpan.Value.End);
                info.BossWarningsInsertIndent = GetLineIndent(Text, isBossSpan!.Value.Start);
            }
        }

        var objBlock = FindNestedBlock(Text, evStart, evEnd, "objective");
        if (objBlock.HasValue)
        {
            var typeSpan = FindScalarValueSpan(Text, objBlock.Value.Start, objBlock.Value.End, "type");
            if (typeSpan.HasValue) { info.ObjectiveType = SpanText(typeSpan.Value); info.ObjTypeSpan = typeSpan; }

            var countSpan = FindScalarValueSpan(Text, objBlock.Value.Start, objBlock.Value.End, "count");
            if (countSpan.HasValue) { info.ObjectiveCount = ParseIntSafe(countSpan.Value); info.ObjCountSpan = countSpan; }
        }

        var rewardsBlock = FindNestedBlock(Text, evStart, evEnd, "rewards");
        if (rewardsBlock.HasValue)
        {
            var victoryBlock = FindNestedBlock(Text, rewardsBlock.Value.Start, rewardsBlock.Value.End, "victory");
            if (victoryBlock.HasValue)
            {
                (info.RewardVictoryGold, info.RVGSpan) = ParseExp(victoryBlock.Value, "gold");
                (info.RewardVictorySilver, info.RVSSpan) = ParseExp(victoryBlock.Value, "silver");
                (info.RewardVictoryBronze, info.RVBSpan) = ParseExp(victoryBlock.Value, "bronze");
            }

            var failBlock = FindNestedBlock(Text, rewardsBlock.Value.Start, rewardsBlock.Value.End, "fail");
            if (failBlock.HasValue)
            {
                (info.RewardFailGold, info.RFGSpan) = ParseExp(failBlock.Value, "gold");
                (info.RewardFailSilver, info.RFSSpan) = ParseExp(failBlock.Value, "silver");
                (info.RewardFailBronze, info.RFBSpan) = ParseExp(failBlock.Value, "bronze");
            }
        }

        var lootBlock = FindNestedBlock(Text, evStart, evEnd, "loot");
        if (lootBlock.HasValue)
        {
            var victorySection = FindNestedBlock(Text, lootBlock.Value.Start, lootBlock.Value.End, "victory");
            if (victorySection.HasValue)
            {
                ParseLootSection(victorySection.Value, LootBand.VictoryGuaranteed, LootBand.VictoryBronze, LootBand.VictorySilver, LootBand.VictoryGold);
            }

            var failSection = FindNestedBlock(Text, lootBlock.Value.Start, lootBlock.Value.End, "fail");
            if (failSection.HasValue)
            {
                ParseLootSection(failSection.Value, LootBand.FailGuaranteed, LootBand.FailBronze, LootBand.FailSilver, LootBand.FailGold);
            }
        }

        return info;

        void ParseLootSection((int Start, int End) sectionBlock, LootBand guaranteedBand, LootBand bronzeBand, LootBand silverBand, LootBand goldBand)
        {
            var guaranteedSpan = FindNestedBlock(Text, sectionBlock.Start, sectionBlock.End, "guaranteed");
            if (guaranteedSpan.HasValue)
            {
                info.LootBandSpans[guaranteedBand] = guaranteedSpan.Value;
                foreach (var item in ParseGuaranteedItems(guaranteedSpan.Value))
                {
                    info.LootRows.Add(new LootRowSpec { Band = guaranteedBand, ItemName = item, Weight = 0 });
                }
            }

            foreach (var (band, fieldName) in new[] { (bronzeBand, "bronze"), (silverBand, "silver"), (goldBand, "gold") })
            {
                var bandSpan = FindNestedBlock(Text, sectionBlock.Start, sectionBlock.End, fieldName);
                if (!bandSpan.HasValue)
                {
                    continue;
                }

                info.LootBandSpans[band] = bandSpan.Value;
                foreach (var (item, weight) in ParseWeightedItems(bandSpan.Value))
                {
                    info.LootRows.Add(new LootRowSpec { Band = band, ItemName = item, Weight = weight });
                }
            }
        }

        List<string> ParseGuaranteedItems((int Start, int End) span)
        {
            string inner = Text.Substring(span.Start, span.End - span.Start);
            return Regex.Matches(inner, @"xi\.item\.(\w+)").Select(m => m.Groups[1].Value).ToList();
        }

        List<(string Item, int Weight)> ParseWeightedItems((int Start, int End) span)
        {
            string inner = Text.Substring(span.Start, span.End - span.Start);
            return Regex.Matches(inner, @"xi\.item\.(\w+)\s*,\s*(\d+)")
                .Select(m => (m.Groups[1].Value, int.Parse(m.Groups[2].Value, CultureInfo.InvariantCulture)))
                .ToList();
        }

        (int Value, (int Start, int End)? Span) ParseExp((int Start, int End) block, string field)
        {
            var sub = FindNestedBlock(Text, block.Start, block.End, field);
            if (!sub.HasValue)
            {
                return (0, null);
            }

            var expSpan = FindScalarValueSpan(Text, sub.Value.Start, sub.Value.End, "exp");
            return expSpan.HasValue ? (ParseIntSafe(expSpan.Value), expSpan) : (0, null);
        }
    }

    /// <summary>
    /// Renames an event's id and/or display name. Does NOT touch any other
    /// event's chainOnWin in this file - the caller is responsible for
    /// warning about (and the user for fixing) any chain reference that
    /// pointed at the old id.
    /// </summary>
    public void ApplyEventIdentity(FateEventInfo info, string newId, string newName)
    {
        var edits = new List<((int Start, int End) Span, string Value)>();
        void Add((int Start, int End)? span, string value)
        {
            if (span.HasValue)
            {
                edits.Add((span.Value, value));
            }
        }

        Add(info.IdSpan, newId);
        Add(info.NameSpan, newName);

        foreach (var (span, value) in edits.OrderByDescending(e => e.Span.Start))
        {
            Text = Text.Substring(0, span.Start) + value + Text.Substring(span.End);
        }

        Reparse();
    }

    /// <summary>
    /// Sets a boss event's star rating (1-3). Replaces an existing bossStars value in place, or
    /// inserts a "bossStars = N," line right after isBoss when the field is missing. A missing
    /// field already means 1 star to the server, so choosing 1 on an event without the field
    /// writes nothing. No-op on events without isBoss. Reparses, so re-fetch the event afterward.
    /// </summary>
    public void ApplyBossStars(FateEventInfo info, int stars)
    {
        stars = Math.Clamp(stars, 1, 3);
        string value = stars.ToString(CultureInfo.InvariantCulture);

        if (info.BossStarsSpan.HasValue)
        {
            var span = info.BossStarsSpan.Value;
            Text = Text.Substring(0, span.Start) + value + Text.Substring(span.End);
            Reparse();
        }
        else if (stars > 1 && info.BossStarsInsertAfterPos > 0)
        {
            string indent = string.IsNullOrEmpty(info.BossStarsInsertIndent) ? "            " : info.BossStarsInsertIndent;
            Text = Text.Substring(0, info.BossStarsInsertAfterPos) + $"\n{indent}bossStars   = {value}," + Text.Substring(info.BossStarsInsertAfterPos);
            Reparse();
        }
    }

    /// <summary>
    /// Rewrites (or inserts, or clears) a boss event's warning lines. Only
    /// meaningful for events with isBoss = true - the caller is expected to
    /// gate this in the UI, but it's harmless to call with two empty strings
    /// on a non-boss event (no field exists to insert, so it no-ops).
    /// </summary>
    public void ApplyBossWarnings(FateEventInfo info, string warning1, string warning2)
    {
        var lines = new List<string>();
        if (!string.IsNullOrWhiteSpace(warning1))
        {
            lines.Add(warning1);
        }
        if (!string.IsNullOrWhiteSpace(warning2))
        {
            lines.Add(warning2);
        }

        string indent = string.IsNullOrEmpty(info.BossWarningsInsertIndent) ? "            " : info.BossWarningsInsertIndent;
        var sb = new StringBuilder();
        sb.Append("bossWarnings =\n");
        sb.Append(indent).Append("{\n");
        foreach (var line in lines)
        {
            sb.Append(indent).Append("    \"").Append(line).Append("\",\n");
        }
        sb.Append(indent).Append('}');

        if (info.HasBossWarningsField && info.BossWarningsFieldSpan.HasValue)
        {
            var span = info.BossWarningsFieldSpan.Value;
            Text = Text.Substring(0, span.Start) + sb + Text.Substring(span.End + 1);
            Reparse();
        }
        else if (lines.Count > 0 && info.BossWarningsInsertAfterPos > 0)
        {
            string insertion = "\n" + indent + sb + ",";
            Text = Text.Substring(0, info.BossWarningsInsertAfterPos) + insertion + Text.Substring(info.BossWarningsInsertAfterPos);
            Reparse();
        }
    }

    /// <summary>Overwrites level/duration/progress/objective/rewards for one event in a single pass. Fields the parser couldn't find (unusual hand-authored variants) are silently skipped rather than guessed at.</summary>
    public void ApplyEventMetadata(FateEventInfo info, int level, int duration, int progressVal, string objectiveType, int objectiveCount,
        int rewardVictoryGold, int rewardVictorySilver, int rewardVictoryBronze, int rewardFailGold, int rewardFailSilver, int rewardFailBronze)
    {
        var edits = new List<((int Start, int End) Span, string Value)>();

        void Add((int Start, int End)? span, string value)
        {
            if (span.HasValue)
            {
                edits.Add((span.Value, value));
            }
        }

        Add(info.LevelSpan, level.ToString(CultureInfo.InvariantCulture));
        Add(info.DurationSpan, duration.ToString(CultureInfo.InvariantCulture));
        Add(info.ProgressValSpan, progressVal.ToString(CultureInfo.InvariantCulture));
        Add(info.ObjTypeSpan, objectiveType);
        Add(info.ObjCountSpan, objectiveCount.ToString(CultureInfo.InvariantCulture));
        Add(info.RVGSpan, rewardVictoryGold.ToString(CultureInfo.InvariantCulture));
        Add(info.RVSSpan, rewardVictorySilver.ToString(CultureInfo.InvariantCulture));
        Add(info.RVBSpan, rewardVictoryBronze.ToString(CultureInfo.InvariantCulture));
        Add(info.RFGSpan, rewardFailGold.ToString(CultureInfo.InvariantCulture));
        Add(info.RFSSpan, rewardFailSilver.ToString(CultureInfo.InvariantCulture));
        Add(info.RFBSpan, rewardFailBronze.ToString(CultureInfo.InvariantCulture));

        foreach (var (span, value) in edits.OrderByDescending(e => e.Span.Start))
        {
            Text = Text.Substring(0, span.Start) + value + Text.Substring(span.End);
        }

        Reparse();
    }

    /// <summary>Inserts a templateZoneId line right after templateName - only needed the first time a same-zone group is switched to a cross-zone template. Call before ApplyMobGroupFields and re-fetch the group afterward, since this reparses.</summary>
    public void InsertMobGroupTemplateZoneId(FateMobGroup group, int zoneId)
    {
        if (!group.TemplateNameSpan.HasValue)
        {
            return;
        }

        int insertAt = FindLineEnd(Text, group.TemplateNameSpan.Value.End);
        string indent = GetLineIndent(Text, group.TemplateNameSpan.Value.Start);
        Text = Text.Substring(0, insertAt) + $"\n{indent}templateZoneId = {zoneId}," + Text.Substring(insertAt);
        Reparse();
    }

    public void ApplyMobGroupFields(FateMobGroup group, string templateName, int? templateZoneId, string displayName, int count)
    {
        var edits = new List<((int Start, int End) Span, string Value)>();
        void Add((int Start, int End)? span, string value)
        {
            if (span.HasValue)
            {
                edits.Add((span.Value, value));
            }
        }

        Add(group.TemplateNameSpan, templateName);
        if (templateZoneId.HasValue)
        {
            Add(group.TemplateZoneIdSpan, templateZoneId.Value.ToString(CultureInfo.InvariantCulture));
        }
        Add(group.DisplayNameSpan, displayName);
        Add(group.CountSpan, count.ToString(CultureInfo.InvariantCulture));

        foreach (var (span, value) in edits.OrderByDescending(e => e.Span.Start))
        {
            Text = Text.Substring(0, span.Start) + value + Text.Substring(span.End);
        }

        Reparse();
    }

    /// <summary>Only callable when the group already has isBoss/hpMultiplier/size fields (HasBossFields) - adding boss status to a plain group isn't supported here.</summary>
    public void ApplyMobGroupBossFields(FateMobGroup group, double hpMultiplier, double size)
    {
        var edits = new List<((int Start, int End) Span, string Value)>();
        void Add((int Start, int End)? span, string value)
        {
            if (span.HasValue)
            {
                edits.Add((span.Value, value));
            }
        }

        Add(group.HpMultiplierSpan, FmtMaybeInt(hpMultiplier));
        Add(group.SizeSpan, FmtMaybeInt(size));

        foreach (var (span, value) in edits.OrderByDescending(e => e.Span.Start))
        {
            Text = Text.Substring(0, span.Start) + value + Text.Substring(span.End);
        }

        Reparse();
    }

    /// <summary>
    /// Grows or shrinks a mob group's spawnPoints array to match a new count.
    /// Growing appends "TODO: !pos survey" placeholders; shrinking removes
    /// tuples from the end (which may discard already-surveyed points if the
    /// new count is smaller than the number already filled in - the caller is
    /// expected to warn before calling this if that's about to happen).
    /// </summary>
    public void ResizeMobGroupSpawnPoints(FateMobGroup group, int newCount, int zoneId)
    {
        var (open, close) = group.SpawnPointsArraySpan;
        if (open == 0 && close == 0)
        {
            return;
        }

        var tuples = FindChildTables(Text, open, close);
        int current = tuples.Count;
        if (newCount == current)
        {
            return;
        }

        if (newCount > current)
        {
            string indent = current > 0 ? GetLineIndent(Text, tuples[^1].Start) : "                        ";
            var sb = new StringBuilder();
            for (int i = 0; i < newCount - current; i++)
            {
                sb.Append($"\n{indent}{{ 0, 0, 0, 0 }}, -- TODO: !pos survey {zoneId}");
            }

            int insertAt;
            if (current > 0)
            {
                int commaIdx = Text.IndexOf(',', tuples[^1].End);
                insertAt = commaIdx >= 0 && commaIdx < close ? commaIdx + 1 : tuples[^1].End + 1;
            }
            else
            {
                insertAt = open + 1;
            }

            Text = Text.Substring(0, insertAt) + sb.ToString() + Text.Substring(insertAt);
        }
        else
        {
            int toRemove = current - newCount;
            for (int i = 0; i < toRemove; i++)
            {
                var currentTuples = FindChildTables(Text, open, FindMatchingBrace(Text, open));
                if (currentTuples.Count == 0)
                {
                    break;
                }

                var last = currentTuples[^1];
                int lineStart = Text.LastIndexOf('\n', last.Start) + 1;
                int lineEnd = FindLineEnd(Text, last.End);
                int removeEnd = Math.Min(lineEnd + 1, Text.Length);
                Text = Text.Substring(0, lineStart) + Text.Substring(removeEnd);
            }
        }

        Reparse();
    }

    /// <summary>Rewrites each loot band's array contents from the given rows, only touching bands that already exist as fields in the source (every event's loot table declares all 8, even when empty).</summary>
    public void ApplyLoot(FateEventInfo info, List<LootRowSpec> rows)
    {
        var edits = new List<((int Start, int End) Span, string Value)>();

        foreach (LootBand band in Enum.GetValues<LootBand>())
        {
            if (!info.LootBandSpans.TryGetValue(band, out var span))
            {
                continue;
            }

            var bandRows = rows.Where(r => r.Band == band).ToList();
            bool isGuaranteed = band is LootBand.VictoryGuaranteed or LootBand.FailGuaranteed;
            string joined = isGuaranteed
                ? string.Join(", ", bandRows.Select(r => $"xi.item.{r.ItemName}"))
                : string.Join(", ", bandRows.Select(r => $"{{ xi.item.{r.ItemName}, {r.Weight} }}"));
            string newContent = joined.Length == 0 ? "" : $" {joined} ";

            // span is FindNestedBlock's (open-brace-index, close-brace-index) -
            // inclusive of both braces. Replace only what's between them.
            edits.Add(((span.Start + 1, span.End), newContent));
        }

        foreach (var (span, value) in edits.OrderByDescending(e => e.Span.Start))
        {
            Text = Text.Substring(0, span.Start) + value + Text.Substring(span.End);
        }

        Reparse();
    }

    private void AddTupleSlot(int evStart, int evEnd, string fieldName, string id, string name, string label, SlotKind kind)
    {
        int fieldIdx = IndexOfField(Text, evStart, evEnd, fieldName);
        if (fieldIdx < 0)
        {
            return;
        }

        int tStart = Text.IndexOf('{', fieldIdx);
        int tEnd = FindMatchingBrace(Text, tStart);
        if (tEnd < 0)
        {
            return;
        }

        var nums = ExtractNumbers(Text, tStart, tEnd);
        var slot = new FateSlot
        {
            EventId = id,
            EventName = name,
            Label = label,
            Kind = kind,
            X = nums.Length > 0 ? nums[0] : 0,
            Y = nums.Length > 1 ? nums[1] : 0,
            Z = nums.Length > 2 ? nums[2] : 0,
            Rot = kind == SlotKind.EntryPos && nums.Length > 3 ? (int)Math.Round(nums[3]) : 0,
            Radius = kind == SlotKind.Area && nums.Length > 3 ? nums[3] : 0,
            TupleStart = tStart,
            TupleEnd = tEnd,
            LineEnd = FindLineEnd(Text, tEnd),
            HasField = true,
        };
        slot.IsPlaceholder = slot.X == 0 && slot.Y == 0 && slot.Z == 0;
        Slots.Add(slot);
    }

    private void AddMapPosSlot(int evStart, int evEnd, string id, string name)
    {
        var slot = new FateSlot { EventId = id, EventName = name, Label = "Map Pos", Kind = SlotKind.MapPos };

        int fieldIdx = IndexOfField(Text, evStart, evEnd, "mapPos");
        if (fieldIdx >= 0)
        {
            int q1 = Text.IndexOf('"', fieldIdx);
            int q2 = Text.IndexOf('"', q1 + 1);
            slot.MapPosText = Text.Substring(q1 + 1, q2 - q1 - 1);
            slot.TupleStart = q1;
            slot.TupleEnd = q2;
            slot.HasField = true;
            slot.IsPlaceholder = string.IsNullOrWhiteSpace(slot.MapPosText);
        }
        else
        {
            int anchor = IndexOfField(Text, evStart, evEnd, "progressVal");
            if (anchor < 0)
            {
                anchor = IndexOfField(Text, evStart, evEnd, "id");
            }

            slot.InsertAfterPos = FindLineEnd(Text, anchor);
            slot.InsertIndent = GetLineIndent(Text, anchor);
            slot.HasField = false;
            slot.IsPlaceholder = true;
        }

        Slots.Add(slot);
    }

    // --- Mutations -----------------------------------------------------

    public void ApplyAreaPos(FateSlot slot, double x, double y, double z, double? radius = null)
    {
        string newTuple = $"{{ {Fmt(x)}, {Fmt(y)}, {Fmt(z)}, {FmtMaybeInt(radius ?? slot.Radius)} }}";
        ReplaceRange(slot.TupleStart, slot.TupleEnd + 1, newTuple);
        Reparse();
    }

    public void ApplyEntryPos(FateSlot slot, double x, double y, double z, int rot, int zoneId)
    {
        string newTuple = $"{{ {Fmt(x)}, {Fmt(y)}, {Fmt(z)}, {rot} }}";
        ReplaceTupleAndComment(slot, newTuple, $"-- !pos {Fmt(x)} {Fmt(y)} {Fmt(z)} {zoneId}");
        Reparse();
    }

    public void ApplySpawnPoint(FateSlot slot, double x, double y, double z, int rot, int zoneId)
    {
        string newTuple = $"{{ {Fmt(x)}, {Fmt(y)}, {Fmt(z)}, {rot} }}";
        ReplaceTupleAndComment(slot, newTuple, $"-- !pos {Fmt(x)} {Fmt(y)} {Fmt(z)} {zoneId}");
        Reparse();
    }

    public void ApplyMapPos(FateSlot slot, string mapPos)
    {
        if (slot.HasField)
        {
            ReplaceRange(slot.TupleStart + 1, slot.TupleEnd, mapPos);
        }
        else
        {
            string line = $"\n{slot.InsertIndent}mapPos = \"{mapPos}\",";
            ReplaceRange(slot.InsertAfterPos, slot.InsertAfterPos, line);
        }

        Reparse();
    }

    private void ReplaceTupleAndComment(FateSlot slot, string newTuple, string comment)
    {
        bool hadComma = false;
        int i = slot.TupleEnd + 1;
        while (i < slot.LineEnd && char.IsWhiteSpace(Text[i]))
        {
            i++;
        }
        if (i < slot.LineEnd && Text[i] == ',')
        {
            hadComma = true;
        }

        string tail = (hadComma ? ", " : " ") + comment;
        ReplaceRange(slot.TupleStart, slot.LineEnd, newTuple + tail);
    }

    private void ReplaceRange(int start, int end, string replacement)
    {
        Text = Text.Substring(0, start) + replacement + Text.Substring(end);
    }

    /// <summary>
    /// Writes the file, keeping the very first backup taken this session so you
    /// can diff back to "before the tool touched it". Git is still the real
    /// safety net - review with `git diff` before committing.
    /// </summary>
    public void Save()
    {
        string backupPath = Path + ".bak";
        if (!File.Exists(backupPath))
        {
            File.Copy(Path, backupPath);
        }

        File.WriteAllText(Path, Text);
    }

    // --- Small parsing primitives ---------------------------------------

    private static string Fmt(double v) => v.ToString("0.000", CultureInfo.InvariantCulture);

    private static string FmtMaybeInt(double v) =>
        v == Math.Floor(v) ? ((long)v).ToString(CultureInfo.InvariantCulture) : Fmt(v);

    private static string CleanMobName(string raw) => raw.TrimStart('¦', ' ').Trim();

    /// <summary>
    /// If a comment (--, --[[ ]]) or string literal starts at index i, returns
    /// the index just past it. Otherwise returns -1. Keeps the brace counter
    /// below from being confused by a stray '{' or '}' inside prose comments.
    /// </summary>
    private static int SkipNonCode(string text, int i)
    {
        if (i + 1 < text.Length && text[i] == '-' && text[i + 1] == '-')
        {
            if (i + 3 < text.Length && text[i + 2] == '[' && text[i + 3] == '[')
            {
                int blockEnd = text.IndexOf("]]", i + 4, StringComparison.Ordinal);
                return blockEnd < 0 ? text.Length : blockEnd + 2;
            }

            int nl = text.IndexOf('\n', i);
            return nl < 0 ? text.Length : nl + 1;
        }

        if (text[i] == '"' || text[i] == '\'')
        {
            char quote = text[i];
            int j = i + 1;
            while (j < text.Length && text[j] != quote)
            {
                if (text[j] == '\\')
                {
                    j++;
                }
                j++;
            }
            return Math.Min(j + 1, text.Length);
        }

        return -1;
    }

    public static int FindMatchingBrace(string text, int openIdx)
    {
        int depth = 0;
        int i = openIdx;
        while (i < text.Length)
        {
            int skip = SkipNonCode(text, i);
            if (skip >= 0)
            {
                i = skip;
                continue;
            }

            char c = text[i];
            if (c == '{')
            {
                depth++;
                i++;
                continue;
            }
            if (c == '}')
            {
                depth--;
                if (depth == 0)
                {
                    return i;
                }
                i++;
                continue;
            }
            i++;
        }
        return -1;
    }

    /// <summary>Direct child "{...}" tables of the array/table opened at openIdx.</summary>
    public static List<(int Start, int End)> FindChildTables(string text, int openIdx, int closeIdx)
    {
        var result = new List<(int, int)>();
        int i = openIdx + 1;
        while (i < closeIdx)
        {
            int skip = SkipNonCode(text, i);
            if (skip >= 0)
            {
                i = Math.Min(skip, closeIdx);
                continue;
            }

            if (text[i] == '{')
            {
                int close = FindMatchingBrace(text, i);
                if (close < 0 || close > closeIdx)
                {
                    break;
                }
                result.Add((i, close));
                i = close + 1;
                continue;
            }

            i++;
        }
        return result;
    }

    private string SpanText((int Start, int End) span) => Text.Substring(span.Start, span.End - span.Start).Trim();

    private int ParseIntSafe((int Start, int End) span) => int.TryParse(SpanText(span), out var v) ? v : 0;

    private double ParseDoubleSafe((int Start, int End) span) => double.TryParse(SpanText(span), NumberStyles.Float, CultureInfo.InvariantCulture, out var v) ? v : 0;

    /// <summary>
    /// Locates the first quoted string after a field, regardless of what
    /// precedes it on the value side (e.g. name = string.char(0xA6) .. "X" -
    /// there's no quote until "X" itself, which is exactly the part worth
    /// editing). Falls back to FindScalarValueSpan's plain-quote handling for
    /// simple `field = "X"` cases too.
    /// </summary>
    private (int Start, int End)? FindQuotedValueSpan(string text, int start, int end, string fieldName)
    {
        int fieldIdx = IndexOfField(text, start, end, fieldName);
        if (fieldIdx < 0)
        {
            return null;
        }

        int q1 = text.IndexOf('"', fieldIdx);
        if (q1 < 0 || q1 > end)
        {
            return null;
        }

        int q2 = text.IndexOf('"', q1 + 1);
        return q2 < 0 || q2 > end ? null : (q1 + 1, q2);
    }

    /// <summary>
    /// Locates a "name = VALUE" scalar field's value only (not the field name
    /// or surrounding punctuation) - a quoted string's contents (excluding the
    /// quotes) or a bare token (number/bool) up to the next comma/newline/
    /// comment. Used for every editable non-position field: level, duration,
    /// objective type/count, reward exp values, etc.
    /// </summary>
    private (int Start, int End)? FindScalarValueSpan(string text, int start, int end, string fieldName)
    {
        int fieldIdx = IndexOfField(text, start, end, fieldName);
        if (fieldIdx < 0)
        {
            return null;
        }

        int eq = text.IndexOf('=', fieldIdx);
        int i = eq + 1;
        while (i < end && char.IsWhiteSpace(text[i]))
        {
            i++;
        }

        if (i < end && text[i] == '"')
        {
            int q2 = text.IndexOf('"', i + 1);
            return q2 < 0 ? null : (i + 1, q2);
        }

        int j = i;
        while (j < end && text[j] != ',' && text[j] != '\n' && text[j] != '\r' && !(text[j] == '-' && j + 1 < end && text[j + 1] == '-'))
        {
            j++;
        }

        int k = j;
        while (k > i && char.IsWhiteSpace(text[k - 1]))
        {
            k--;
        }

        return (i, k);
    }

    /// <summary>Locates a nested "name = { ... }" sub-table's inner span (e.g. objective, rewards.victory.gold).</summary>
    private (int Start, int End)? FindNestedBlock(string text, int start, int end, string fieldName)
    {
        int idx = IndexOfField(text, start, end, fieldName);
        if (idx < 0)
        {
            return null;
        }

        int open = text.IndexOf('{', idx);
        if (open < 0 || open > end)
        {
            return null;
        }

        int close = FindMatchingBrace(text, open);
        return close < 0 ? null : (open, close);
    }

    private static int IndexOfField(string text, int start, int end, string fieldName)
    {
        var re = new Regex(@"(?<![\w])" + Regex.Escape(fieldName) + @"(?![\w])\s*=");
        var m = re.Match(text, start, Math.Max(0, end - start));
        return m.Success ? m.Index : -1;
    }

    private static string? ExtractQuotedField(string text, int start, int end, string fieldName)
    {
        int idx = IndexOfField(text, start, end, fieldName);
        if (idx < 0)
        {
            return null;
        }

        int q1 = text.IndexOf('"', idx);
        if (q1 < 0 || q1 > end)
        {
            return null;
        }

        int q2 = text.IndexOf('"', q1 + 1);
        if (q2 < 0 || q2 > end)
        {
            return null;
        }

        return text.Substring(q1 + 1, q2 - q1 - 1);
    }

    private static double[] ExtractNumbers(string text, int start, int end)
    {
        string inner = text.Substring(start, end - start);
        return Regex.Matches(inner, @"-?\d+(\.\d+)?")
            .Select(m => double.Parse(m.Value, CultureInfo.InvariantCulture))
            .ToArray();
    }

    private static int FindLineEnd(string text, int fromIdx)
    {
        int nl = text.IndexOf('\n', fromIdx);
        int end = nl < 0 ? text.Length : nl;
        if (end > 0 && text[end - 1] == '\r')
        {
            end--;
        }
        return end;
    }

    private static string GetLineIndent(string text, int fieldIdx)
    {
        int lineStart = text.LastIndexOf('\n', Math.Max(0, fieldIdx - 1)) + 1;
        int i = lineStart;
        while (i < text.Length && (text[i] == ' ' || text[i] == '\t'))
        {
            i++;
        }
        return text.Substring(lineStart, i - lineStart);
    }
}
