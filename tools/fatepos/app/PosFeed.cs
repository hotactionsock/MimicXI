using System;
using System.IO;
using System.Text.Json;
using System.Timers;
using Timer = System.Timers.Timer;

namespace FatePosTool;

public sealed record PosReading(double X, double Y, double Z, int Rot, int Zone, long Ts)
{
    public TimeSpan Age => DateTimeOffset.UtcNow - DateTimeOffset.FromUnixTimeSeconds(Ts);
}

/// <summary>
/// Polls the JSON file the Ashita "fatepos" addon writes to on every !pos capture.
/// File-based instead of a socket/pipe so there is nothing to bind, no firewall
/// prompts, and no risk of the desktop app and the addon getting out of sync
/// about a protocol version.
/// </summary>
public sealed class PosFeed : IDisposable
{
    private readonly Timer _timer;
    private string _path;
    private DateTime _lastWriteUtc;

    public PosReading? Latest { get; private set; }
    public event Action<PosReading>? Updated;
    public event Action<string>? Error;

    public PosFeed(string path)
    {
        _path = path;
        _timer = new Timer(300);
        _timer.Elapsed += (_, _) => Poll();
        _timer.AutoReset = true;
        _timer.Start();
    }

    public void SetPath(string path)
    {
        _path = path;
        _lastWriteUtc = default;
    }

    private void Poll()
    {
        try
        {
            if (string.IsNullOrWhiteSpace(_path) || !File.Exists(_path))
            {
                return;
            }

            var writeTime = File.GetLastWriteTimeUtc(_path);
            if (writeTime == _lastWriteUtc)
            {
                return;
            }

            using var stream = new FileStream(_path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
            using var doc = JsonDocument.Parse(stream);
            var root = doc.RootElement;

            var reading = new PosReading(
                root.GetProperty("x").GetDouble(),
                root.GetProperty("y").GetDouble(),
                root.GetProperty("z").GetDouble(),
                root.GetProperty("rot").GetInt32(),
                root.GetProperty("zone").GetInt32(),
                root.GetProperty("ts").GetInt64());

            _lastWriteUtc = writeTime;
            Latest = reading;
            Updated?.Invoke(reading);
        }
        catch (Exception ex) when (ex is IOException or JsonException)
        {
            // Likely caught the addon mid-write. Ignore and retry on the next tick.
        }
        catch (Exception ex)
        {
            Error?.Invoke(ex.Message);
        }
    }

    public void Dispose() => _timer.Dispose();
}
