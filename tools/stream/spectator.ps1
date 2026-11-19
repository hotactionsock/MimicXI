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
#   * A client whose window is up but that the server has had no session for
#     in DisconnectedSec (the map server restarted under it: the window stays,
#     the game behind it is gone) is closed and started again.
#
# Run it as ADMINISTRATOR: the game runs elevated, so only an elevated
# watchdog can close a client that got stuck. Unattended, it's run by the
# scheduled task install-spectator-task.ps1 sets up (at logon, and checked
# every minute: started again if it isn't running).
#
# One copy at a time (a second one exits). When this file changes, the running
# copy exits so the task starts the new one within a minute - an update needs
# nobody at the machine.
#
# To stop: create tools\stream\spectator.stop - the stream stops too; the
# client is left running (close it yourself). Log: tools\stream\spectator.log.
param(
    [Parameter(Mandatory = $true)][string]$Character,
    [string]$AshitaDir = 'G:\Games\FFXI\Ashita-v4beta-4.16-final',
    [int]$CheckSec = 15,
    [int]$LaunchGraceSec = 240,
    [int]$StaleSessionWarnSec = 600,
    [int]$DisconnectedSec = 90
)

$here     = Split-Path -Parent $MyInvocation.MyCommand.Path
$stopFile = Join-Path $here 'spectator.stop'
# The spectator client's process, once its window has shown the character -
# kept in a file so a restarted watchdog still knows its own client from
# yours. (Logged out by the server, a client drops back to the character
# screen and sits there: only one known to be the spectator is closed then.)
$pidFile  = Join-Path $here 'spectator.pid'
$AtLoginCloseSec = 120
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
    return [bool](ClientPid)
}

# The process showing the spectator's window, or $null.
function ClientPid {
    foreach ($w in [SpectatorWindow]::All().GetEnumerator()) {
        if ($w.Value -ieq $Character) { return $w.Key }
    }
    return $null
}

function SessionState {
    try { return (& $python (Join-Path $here 'spectator_session.py') $Character 2>$null | Select-Object -First 1) }
    catch { return 'error' }
}

$launchedAt   = $null     # when the last launch was made
$launchBefore = @()       # game processes running before it
$staleSince   = $null
$offlineSince = $null     # the client's window up, but no session on the server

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

$mutex = New-Object System.Threading.Mutex($false, 'Global\MimicXISpectatorWatchdog')
$haveMutex = $false
try { $haveMutex = $mutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $haveMutex = $true }
if (-not $haveMutex) { exit 0 }   # (another copy is watching)

$scriptPath = $MyInvocation.MyCommand.Path
$scriptTime = (Get-Item $scriptPath).LastWriteTimeUtc

Remove-Item $stopFile -ErrorAction SilentlyContinue
Say "watching the live camera ($Character)"
$warned = $false

while (-not (Test-Path $stopFile)) {
    if ((Get-Item $scriptPath).LastWriteTimeUtc -ne $scriptTime) {
        Say 'this script changed - exiting so the scheduled task starts the new version'
        $mutex.ReleaseMutex()
        exit 0
    }

    if (ClientUp) {
        $launchedAt = $null
        $staleSince = $null
        $upPid = ClientPid
        if ($upPid) { try { Set-Content -Path $pidFile -Value $upPid -NoNewline -ErrorAction Stop } catch {} }
        if ((SessionState) -eq 'offline') {
            if (-not $offlineSince) {
                $offlineSince = Get-Date
            } elseif (((Get-Date) - $offlineSince).TotalSeconds -ge $DisconnectedSec) {
                $clientPid = ClientPid
                Say "the client is up but $Character has had no session on the server for $DisconnectedSec s (disconnected - the map server restarted?) - closing it ($clientPid) to log in again"
                try { Stop-Process -Id $clientPid -Force -ErrorAction Stop }
                catch { Say "  couldn't close it ($($_.Exception.Message)) - run this watchdog as administrator" }
                $offlineSince = $null
            }
        } else {
            $offlineSince = $null
        }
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
                $ours = $null
                try { $ours = [uint32](Get-Content $pidFile -ErrorAction Stop | Select-Object -First 1) } catch {}
                if (-not $staleSince) {
                    $staleSince = Get-Date
                    Say "a game client is at the login/character screen (process $($atLogin -join ', ')) - not starting another; close it if it's a stuck spectator"
                } elseif ($ours -and ($atLogin -contains $ours) -and ((Get-Date) - $staleSince).TotalSeconds -ge $AtLoginCloseSec) {
                    Say "it's the spectator's own client ($ours), still at the character screen after $AtLoginCloseSec s - closing it to log in again"
                    try { Stop-Process -Id $ours -Force -ErrorAction Stop }
                    catch { Say "  couldn't close it ($($_.Exception.Message)) - run this watchdog as administrator" }
                    $staleSince = $null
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
