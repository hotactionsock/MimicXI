using System;
using System.Collections.Generic;
using System.IO;
using System.Text.Json;
using Timer = System.Timers.Timer;

namespace FatePosTool;

/// <summary>
/// Polls the JSON array the Ashita "fatepos" addon writes while capturing the
/// output of !posrandom - a batch of navmesh-valid random points around a
/// centre, generated server-side via the same zone:getRandomNavmeshPoint()
/// call the live FATE spawner uses.
/// </summary>
public sealed class BatchFeed : IDisposable
{
    private readonly Timer _timer;
    private string _path;
    private DateTime _lastWriteUtc;

    public IReadOnlyList<PosReading> Latest { get; private set; } = Array.Empty<PosReading>();
    public event Action<IReadOnlyList<PosReading>>? Updated;

    public BatchFeed(string path)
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

            var list = new List<PosReading>();
            long nowTs = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
            foreach (var el in doc.RootElement.EnumerateArray())
            {
                list.Add(new PosReading(
                    el.GetProperty("x").GetDouble(),
                    el.GetProperty("y").GetDouble(),
                    el.GetProperty("z").GetDouble(),
                    el.GetProperty("rot").GetInt32(),
                    el.GetProperty("zone").GetInt32(),
                    nowTs));
            }

            _lastWriteUtc = writeTime;
            Latest = list;
            Updated?.Invoke(list);
        }
        catch (Exception ex) when (ex is IOException or JsonException)
        {
            // Mid-write from the addon - ignore and retry next tick.
        }
    }

    public void Dispose() => _timer.Dispose();
}
