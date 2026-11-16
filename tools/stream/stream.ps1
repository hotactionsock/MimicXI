# The Spotlight live camera: the spectator client's window -> MediaMTX -> the website.
#
#   powershell -ExecutionPolicy Bypass -File tools\stream\stream.ps1 -Character Saffra
#
# Starts MediaMTX (mediamtx.yml, local only), finds the spectator's FFXI window
# (class FFXiClass, titled with its character's name) and keeps ffmpeg
# capturing it (Windows Graphics Capture - works while other windows cover
# it, but not while it's minimised), encoding on the GPU (NVENC) and
# publishing to rtsp://127.0.0.1:8554/cam. When the window goes away (client
# closed, restarting) it waits and picks it up again. Stop with Ctrl+C, or
# by creating tools\stream\stream.stop.
param(
    [Parameter(Mandatory = $true)][string]$Character,
    [int]$Width = 1280,
    [int]$Height = 720,
    [int]$Fps = 30,
    [string]$Bitrate = '3000k'
)

$here     = Split-Path -Parent $MyInvocation.MyCommand.Path
$bin      = Join-Path $here 'bin'
$stopFile = Join-Path $here 'stream.stop'
$log      = Join-Path $here 'stream.log'

function Say($text) {
    $line = '{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $text
    Write-Host $line
    Add-Content -Path $log -Value $line
}

Add-Type @"
using System; using System.Text; using System.Runtime.InteropServices;
public static class FfxiWindow {
    delegate bool EnumProc(IntPtr h, IntPtr l);
    [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc p, IntPtr l);
    [DllImport("user32.dll")] static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll")] static extern int GetClassName(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] static extern bool IsIconic(IntPtr h);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("kernel32.dll")] static extern IntPtr OpenProcess(uint access, bool inherit, uint pid);
    [DllImport("kernel32.dll")] static extern bool GetProcessTimes(IntPtr p, out long created, out long exited, out long kernel, out long user);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    // When the window's process started (0 if it can't be asked). Limited
    // query: allowed on the elevated game from this unelevated script.
    static long Started(IntPtr h) {
        uint pid; GetWindowThreadProcessId(h, out pid);
        IntPtr p = OpenProcess(0x1000 /* PROCESS_QUERY_LIMITED_INFORMATION */, false, pid);
        if (p == IntPtr.Zero) return 0;
        long c, e, k, u;
        bool ok = GetProcessTimes(p, out c, out e, out k, out u);
        CloseHandle(p);
        return ok ? c : 0;
    }
    // The FFXI window titled exactly `title`: 0 if none. -1 if minimised (can't be captured).
    // Several (a new client started beside one left disconnected): the newest.
    public static long Find(string title) {
        long found = 0, newest = -1;
        EnumWindows((h, l) => {
            var c = new StringBuilder(64); GetClassName(h, c, 64);
            if (c.ToString() != "FFXiClass" || !IsWindowVisible(h)) return true;
            var t = new StringBuilder(256); GetWindowText(h, t, 256);
            if (!string.Equals(t.ToString(), title, StringComparison.OrdinalIgnoreCase)) return true;
            long started = Started(h);
            if (started > newest) {
                newest = started;
                found = IsIconic(h) ? -1 : h.ToInt64();
            }
            return true;
        }, IntPtr.Zero);
        return found;
    }
}
"@

# MediaMTX (once).
if (-not (Get-Process mediamtx -ErrorAction SilentlyContinue)) {
    Start-Process -FilePath (Join-Path $bin 'mediamtx.exe') -ArgumentList (Join-Path $here 'mediamtx.yml') -WorkingDirectory $here -WindowStyle Hidden
    Say 'started MediaMTX'
}

Remove-Item $stopFile -ErrorAction SilentlyContinue
$warned = $null
while (-not (Test-Path $stopFile)) {
    # MediaMTX gone (stopped to load a new config, or it died): back.
    if (-not (Get-Process mediamtx -ErrorAction SilentlyContinue)) {
        Start-Process -FilePath (Join-Path $bin 'mediamtx.exe') -ArgumentList (Join-Path $here 'mediamtx.yml') -WorkingDirectory $here -WindowStyle Hidden
        Say 'started MediaMTX'
        Start-Sleep -Seconds 2
    }

    $hwnd = [FfxiWindow]::Find($Character)
    if ($hwnd -le 0) {
        $why = if ($hwnd -eq -1) { "$Character's window is minimised - can't capture it" } else { "no FFXI window for $Character" }
        if ($warned -ne $why) { Say "$why - waiting"; $warned = $why }
        Start-Sleep -Seconds 10
        continue
    }
    $warned = $null

    Say "capturing $Character (window $hwnd) -> rtsp://127.0.0.1:8554/cam"
    $filter = "gfxcapture=hwnd=$($hwnd):capture_cursor=0:max_framerate=$($Fps),hwdownload,format=bgra,scale=$($Width):$($Height),format=yuv420p"
    # In the background, watched: a newer spectator window (a fresh client
    # started beside one left disconnected), or the stop file - capture moves
    # to it / stops, instead of staying on the old window until ffmpeg exits.
    $ffArgs = "-hide_banner -loglevel warning -filter_complex `"$filter`" " +
              "-c:v h264_nvenc -preset p4 -tune ll -b:v $Bitrate -maxrate $Bitrate -bufsize $Bitrate -g $Fps -bf 0 " +
              "-f rtsp -rtsp_transport tcp rtsp://127.0.0.1:8554/cam"
    $ffErr = Join-Path $here 'ffmpeg.err.log'
    $ff = Start-Process -FilePath (Join-Path $bin 'ffmpeg.exe') -ArgumentList $ffArgs -NoNewWindow -PassThru `
        -RedirectStandardError $ffErr -RedirectStandardOutput (Join-Path $here 'ffmpeg.out.log')
    $why = $null
    while (-not $ff.HasExited) {
        Start-Sleep -Seconds 5
        if (Test-Path $stopFile) { $why = 'stopping'; break }
        $now = [FfxiWindow]::Find($Character)
        if ($now -gt 0 -and $now -ne $hwnd) { $why = "a newer window for $Character ($now)"; break }
    }
    if (-not $ff.HasExited) {
        Say "moving off window $hwnd`: $why"
        try { $ff.Kill() } catch { }
        $ff.WaitForExit(5000) | Out-Null
    }
    Get-Content $ffErr -ErrorAction SilentlyContinue | Select-Object -Last 5 | ForEach-Object { Add-Content -Path $log -Value "  ffmpeg: $_" }
    Say "ffmpeg stopped (exit $($ff.ExitCode)) - retrying"
    Start-Sleep -Seconds 2
}
Say 'stop file found - stopping'
Remove-Item $stopFile -ErrorAction SilentlyContinue
