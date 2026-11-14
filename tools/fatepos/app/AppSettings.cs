using System;
using System.IO;
using System.Text.Json;

namespace FatePosTool;

public sealed class AppSettings
{
    public string LiveFilePath { get; set; } = "";
    public string FateZonesPath { get; set; } = "";

    private static string SettingsPath => Path.Combine(AppContext.BaseDirectory, "fatepos_settings.json");

    public static AppSettings Load()
    {
        try
        {
            if (File.Exists(SettingsPath))
            {
                var json = File.ReadAllText(SettingsPath);
                var loaded = JsonSerializer.Deserialize<AppSettings>(json);
                if (loaded != null)
                {
                    return loaded;
                }
            }
        }
        catch
        {
            // Corrupt or missing settings file - fall back to defaults below.
        }

        return new AppSettings();
    }

    public void Save()
    {
        var json = JsonSerializer.Serialize(this, new JsonSerializerOptions { WriteIndented = true });
        File.WriteAllText(SettingsPath, json);
    }
}
