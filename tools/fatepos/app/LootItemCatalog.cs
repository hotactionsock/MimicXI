using System;
using System.Collections.Generic;
using System.IO;
using System.Text.RegularExpressions;

namespace FatePosTool;

/// <summary>
/// Reads every valid xi.item constant name straight from scripts/enum/item.lua,
/// so loot entries can only reference an item that actually exists - the same
/// reasoning as the mob template picker.
/// </summary>
public static class LootItemCatalog
{
    private static readonly Regex ItemLineRe = new(@"^\s*([A-Z][A-Z0-9_]*)\s*=\s*\d+,?\s*$", RegexOptions.Compiled);

    public static List<string> LoadItemNames(string repoRoot)
    {
        var names = new List<string>();
        string path = Path.Combine(repoRoot, "scripts", "enum", "item.lua");
        if (!File.Exists(path))
        {
            return names;
        }

        foreach (var rawLine in File.ReadLines(path))
        {
            var m = ItemLineRe.Match(rawLine.TrimEnd('\r'));
            if (m.Success && m.Groups[1].Value != "NONE")
            {
                names.Add(m.Groups[1].Value);
            }
        }

        names.Sort(StringComparer.OrdinalIgnoreCase);
        return names;
    }
}

/// <summary>
/// The weight-tier convention documented at the top of every fate_zones/*.lua
/// file: "Loot rates are out of 1000: 240=24%, 150=15%, 100=10%, 50=5%, 10=1%".
/// Naming these keeps generated content consistent with every hand-authored
/// event instead of letting a GM type an arbitrary, undocumented weight.
/// </summary>
public sealed record LootTier(string Label, int Weight)
{
    public override string ToString() => Label;

    public static readonly LootTier[] All =
    {
        new("Common (24%)", 240),
        new("Uncommon (15%)", 150),
        new("Rare (10%)", 100),
        new("Very Rare (5%)", 50),
        new("Extremely Rare (1%)", 10),
    };
}
