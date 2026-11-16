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
    // The FFXI window titled exactly `title`: 0 if none. -1 if minimised (can't be captured).
    public static long Find(string title) {
        long found = 0;
        EnumWindows((h, l) => {
            var c = new StringBuilder(64); GetClassName(h, c, 64);
            if (c.ToString() != "FFXiClass" || !IsWindowVisible(h)) return true;
            var t = new StringBuilder(256); GetWindowText(h, t, 256);
            if (!string.Equals(t.ToString(), title, StringComparison.OrdinalIgnoreCase)) return true;
            found = IsIconic(h) ? -1 : h.ToInt64();
            return false;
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
    & (Join-Path $bin 'ffmpeg.exe') -hide_banner -loglevel warning -filter_complex $filter `
        -c:v h264_nvenc -preset p4 -tune ll -b:v $Bitrate -maxrate $Bitrate -bufsize $Bitrate -g $Fps -bf 0 `
        -f rtsp -rtsp_transport tcp rtsp://127.0.0.1:8554/cam 2>&1 | ForEach-Object { Add-Content -Path $log -Value "  ffmpeg: $_" }
    Say "ffmpeg stopped (exit $LASTEXITCODE) - retrying"
    Start-Sleep -Seconds 5
}
Say 'stop file found - stopping'
Remove-Item $stopFile -ErrorAction SilentlyContinue
