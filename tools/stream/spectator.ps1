# The live camera, unattended: keeps the spectator client and the stream running.
#
#   powershell -ExecutionPolicy Bypass -File tools\stream\spectator.ps1 -Character <spectator name>
#
# Every 15 seconds:
#   * the spectator client (Ashita profile mimicxi-spectator.ini, logging in
#     from config\spectator-login.json) - started if it isn't running, started
#     again if it closed or crashed;
#   * the stream (stream.ps1: its window -> MediaMTX -> the website) - started
#     if it isn't running.
# The spectator character itself is set up by the server on every login
# (scripts/globals/botcam.lua - once: !botcam spectator on, on that character).
#
# Guards (each one learnt the hard way):
#   * The client is "up" when its FFXI window, titled with the character's
#     name, exists - not by process id (xiloader hands over to a new process
#     while starting) or command line (the game runs elevated: it reads blank).
#   * One launch at a time: after a start, nothing else is started for
#     LAUNCH_GRACE_SEC while it logs in.
#   * No launch while the server still has a session for the character
#     (spectator_session.py) - a second login is refused "already logged in";
#     a session left behind by a client that died clears on its own, so wait.
#   * A launch that never got its window in LAUNCH_GRACE_SEC: the game
#     processes that appeared since it are closed (never one that was already
#     running - your own client - nor one with another character's window).
#
# Run it as ADMINISTRATOR: the game runs elevated, so only an elevated
# watchdog can close a client that got stuck.
#
# To stop: create tools\stream\spectator.stop - the stream stops too; the
# client is left running (close it yourself). Log: tools\stream\spectator.log.
param(
    [Parameter(Mandatory = $true)][string]$Character,
    [string]$AshitaDir = 'G:\Games\FFXI\Ashita-v4beta-4.16-final',
    [int]$CheckSec = 15,
    [int]$LaunchGraceSec = 240,
    [int]$StaleSessionWarnSec = 600
)

$here     = Split-Path -Parent $MyInvocation.MyCommand.Path
$stopFile = Join-Path $here 'spectator.stop'
$log      = Join-Path $here 'spectator.log'
$login    = Join-Path $AshitaDir 'config\spectator-login.json'
$python   = Join-Path $here '..\web_creator\.venv\Scripts\python.exe'

function Say($text) {
    $line = '{0}  {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $text
    Write-Host $line
    Add-Content -Path $log -Value $line
}

Add-Type @"
using System; using System.Text; using System.Runtime.InteropServices; using System.Collections.Generic;
public static class SpectatorWindow {
    delegate bool EnumProc(IntPtr h, IntPtr l);
    [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc p, IntPtr l);
    [DllImport("user32.dll")] static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll")] static extern int GetClassName(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    // process id -> its FFXI window's title, for every FFXI window.
    public static Dictionary<uint, string> All() {
        var r = new Dictionary<uint, string>();
        EnumWindows((h, l) => {
            var c = new StringBuilder(64); GetClassName(h, c, 64);
            if (c.ToString() != "FFXiClass") return true;
            var t = new StringBuilder(256); GetWindowText(h, t, 256);
            uint pid; GetWindowThreadProcessId(h, out pid);
            r[pid] = t.ToString();
            return true;
        }, IntPtr.Zero);
        return r;
    }
}
"@

function ClientUp {
    foreach ($title in [SpectatorWindow]::All().Values) {
        if ($title -ieq $Character) { return $true }
    }
    return $false
}

function SessionState {
    try { return (& $python (Join-Path $here 'spectator_session.py') $Character 2>$null | Select-Object -First 1) }
    catch { return 'error' }
}

$launchedAt   = $null     # when the last launch was made
$launchBefore = @()       # game processes running before it
$staleSince   = $null

function StartClient {
    $script:launchBefore = @(Get-Process xiloader -ErrorAction SilentlyContinue | ForEach-Object { $_.Id })
    $script:launchedAt   = Get-Date
    Say 'starting the spectator client'
    Start-Process -FilePath (Join-Path $AshitaDir 'Ashita-cli.exe') -ArgumentList 'mimicxi-spectator.ini' -WorkingDirectory $AshitaDir
}

# A launch that never came up: close the game processes that appeared since it
# (not ones already running, not ones showing another character's window).
function CleanUpLaunch {
    $windows = [SpectatorWindow]::All()
    foreach ($p in @(Get-Process xiloader -ErrorAction SilentlyContinue)) {
        if ($launchBefore -contains $p.Id) { continue }
        $title = $windows[[uint32]$p.Id]
        if ($title -and $title -ine $Character -and $title -ine 'FINAL FANTASY XI') { continue }
        Say "closing game process $($p.Id) (its launch never reached the game)"
        try { Stop-Process -Id $p.Id -Force -ErrorAction Stop }
        catch { Say "  couldn't close it ($($_.Exception.Message)) - run this watchdog as administrator" }
    }
}

function StreamRunning {
    [bool](Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -like '*stream.ps1*' })
}

Remove-Item $stopFile -ErrorAction SilentlyContinue
Say "watching the live camera ($Character)"
$warned = $false

while (-not (Test-Path $stopFile)) {
    if (ClientUp) {
        $launchedAt = $null
        $staleSince = $null
    } elseif ($launchedAt -and ((Get-Date) - $launchedAt).TotalSeconds -lt $LaunchGraceSec) {
        # Logging in - leave it be.
    } else {
        if ($launchedAt) {
            Say "the client didn't reach the game in $LaunchGraceSec s"
            CleanUpLaunch
            $launchedAt = $null
        }

        if (-not (Test-Path $login)) {
            if (-not $warned) { Say "no $login - create it with the spectator account (see README)"; $warned = $true }
        } else {
            $warned = $false
            $state  = SessionState
            # A client sitting at the login / character screen: never start
            # another beside it (two logins for one account kick each other).
            $atLogin = @([SpectatorWindow]::All().GetEnumerator() | Where-Object { $_.Value -ieq 'FINAL FANTASY XI' } | ForEach-Object { $_.Key })
            if ($atLogin.Count -gt 0) {
                if (-not $staleSince) {
                    $staleSince = Get-Date
                    Say "a game client is at the login/character screen (process $($atLogin -join ', ')) - not starting another; close it if it's a stuck spectator"
                }
            } elseif ($state -eq 'offline') {
                $staleSince = $null
                StartClient
            } else {
                # Still logged in on the server (a session left by a client that
                # died), or the database can't be asked: wait - a login now
                # would be refused "already logged in".
                if (-not $staleSince) {
                    $staleSince = Get-Date
                    Say "the server still has a session for $Character ($state) - waiting for it to clear before logging in"
                } elseif (((Get-Date) - $staleSince).TotalSeconds -ge $StaleSessionWarnSec) {
                    Say "still waiting for $Character's old session to clear ($([int]((Get-Date) - $staleSince).TotalMinutes) min) - is it logged in somewhere else?"
                    $staleSince = Get-Date
                }
            }
        }
    }

    # The stream (it waits for the window itself).
    if (-not (StreamRunning)) {
        Say 'starting the stream'
        $streamArgs = "-ExecutionPolicy Bypass -WindowStyle Minimized -File `"$(Join-Path $here 'stream.ps1')`" -Character $Character"
        Start-Process -FilePath 'powershell.exe' -ArgumentList $streamArgs -WorkingDirectory $here -WindowStyle Minimized
    }

    Start-Sleep -Seconds $CheckSec
}

Say 'stop file found - stopping the stream, leaving the client'
New-Item -ItemType File -Path (Join-Path $here 'stream.stop') -Force | Out-Null
Remove-Item $stopFile -ErrorAction SilentlyContinue
