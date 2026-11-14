using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.RegularExpressions;

namespace FatePosTool;

/// <summary>One mob template, and which zone's mobs.yaml it lives in.</summary>
public sealed record MobTemplateEntry(string TemplateName, string ZoneFolder, int ZoneId)
{
    public override string ToString() => $"{TemplateName}   ({ZoneFolder})";
}

/// <summary>
/// Reads valid templateName values straight from every zone's
/// data/zones/&lt;zone&gt;/mobs.yaml (the "templates:" section), so the New
/// FATE wizard can only offer mob templates that actually exist - no more
/// guessing a name and finding out it's wrong when the server errors on load.
/// A mob group can borrow a template from a different zone than the one it
/// spawns into (templateZoneId), so the catalog spans every zone, not just
/// the one currently being edited.
/// </summary>
public static class MobTemplateCatalog
{
    private static readonly Regex TemplatesHeaderRe = new(@"^templates:\s*$", RegexOptions.Compiled);
    private static readonly Regex TemplateKeyRe = new(@"^  ([A-Za-z_][A-Za-z0-9_]*):\s*$", RegexOptions.Compiled);
    private static readonly Regex ZoneValuesHeaderRe = new(@"^values:\s*$", RegexOptions.Compiled);
    private static readonly Regex ZoneIdLineRe = new(@"^  ([a-z0-9_]+):\s*(\d+)", RegexOptions.Compiled);

    /// <summary>fateZonesPath is .../scripts/globals/fate_zones; repo root is three levels up.</summary>
    public static string? FindRepoRoot(string fateZonesPath)
    {
        try
        {
            string root = Path.GetFullPath(Path.Combine(fateZonesPath, "..", "..", ".."));
            return Directory.Exists(Path.Combine(root, "data", "zones")) ? root : null;
        }
        catch
        {
            return null;
        }
    }

    /// <summary>Reads data/enums/zone.yaml's "values:" section: snake_case zone name -> numeric zone id.</summary>
    private static Dictionary<string, int> LoadZoneIds(string repoRoot)
    {
        var result = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase);
        string path = Path.Combine(repoRoot, "data", "enums", "zone.yaml");
        if (!File.Exists(path))
        {
            return result;
        }

        bool inValues = false;
        foreach (var rawLine in File.ReadLines(path))
        {
            string line = rawLine.TrimEnd('\r');
            if (!inValues)
            {
                if (ZoneValuesHeaderRe.IsMatch(line))
                {
                    inValues = true;
                }
                continue;
            }

            var m = ZoneIdLineRe.Match(line);
            if (m.Success)
            {
                result[m.Groups[1].Value] = int.Parse(m.Groups[2].Value);
            }
        }

        return result;
    }

    private static List<string> LoadTemplateNames(string mobsYamlPath)
    {
        var names = new List<string>();
        bool inTemplates = false;

        foreach (var rawLine in File.ReadLines(mobsYamlPath))
        {
            string line = rawLine.TrimEnd('\r');

            if (!inTemplates)
            {
                if (TemplatesHeaderRe.IsMatch(line))
                {
                    inTemplates = true;
                }
                continue;
            }

            // A column-0, non-blank line means we've left the templates
            // section (into spawns:/slots:, which use the same 2-space
            // indent for their own keys and would otherwise false-match).
            if (line.Length > 0 && !char.IsWhiteSpace(line[0]))
            {
                break;
            }

            var m = TemplateKeyRe.Match(line);
            if (m.Success)
            {
                names.Add(m.Groups[1].Value);
            }
        }

        return names;
    }

    /// <summary>Scans every zone's mobs.yaml under data/zones/, not just one - a mob group is free to borrow a template from another zone.</summary>
    public static List<MobTemplateEntry> LoadAllTemplates(string repoRoot)
    {
        var entries = new List<MobTemplateEntry>();
        string zonesDir = Path.Combine(repoRoot, "data", "zones");
        if (!Directory.Exists(zonesDir))
        {
            return entries;
        }

        var zoneIds = LoadZoneIds(repoRoot);

        foreach (var dir in Directory.EnumerateDirectories(zonesDir))
        {
            string zoneFolder = Path.GetFileName(dir);
            string mobsPath = Path.Combine(dir, "mobs.yaml");
            if (!File.Exists(mobsPath))
            {
                continue;
            }

            int zoneId = zoneIds.GetValueOrDefault(zoneFolder, 0);
            foreach (var name in LoadTemplateNames(mobsPath))
            {
                entries.Add(new MobTemplateEntry(name, zoneFolder, zoneId));
            }
        }

        return entries.OrderBy(e => e.TemplateName, StringComparer.OrdinalIgnoreCase).ToList();
    }
}
