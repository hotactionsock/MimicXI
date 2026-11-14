# Keeps xi_map running: starts it, and if it exits (a crash, the inactivity
# watchdog) starts it again after a short pause. For stress tests and long
# unattended runs. Bots come back on their own (SpawnPersistentBots).
#
#   powershell -ExecutionPolicy Bypass -File tools\map_supervisor.ps1
#
# To stop: create tools\map_supervisor.stop (the map server is left running
# until it next exits, then the supervisor quits), or close this window and
# stop xi_map yourself. Each restart is logged to log\map-supervisor.log, with
# the crash's tombstone (dmp\) if it left one.

$root    = Split-Path -Parent $PSScriptRoot
$exe     = Join-Path $root 'xi_map.exe'
$stop    = Join-Path $PSScriptRoot 'map_supervisor.stop'
$log     = Join-Path $root 'log\map-supervisor.log'
$pause   = 10   # seconds between a crash and the restart
$maxFast = 5    # this many crashes within 10 minutes of each start: give up (something is broken)

function Note($text) {
    $line = '{0:yyyy-MM-dd HH:mm:ss}  {1}' -f (Get-Date), $text
    Write-Host $line
    Add-Content -Path $log -Value $line
}

Remove-Item $stop -ErrorAction SilentlyContinue
$fast = 0

while ($true) {
    if (Get-Process xi_map -ErrorAction SilentlyContinue) {
        Note 'xi_map is already running - watching it'
        $proc = Get-Process xi_map | Select-Object -First 1
    } else {
        Note 'starting xi_map'
        $proc = Start-Process -FilePath $exe -WorkingDirectory $root -PassThru
    }

    $started = Get-Date
    $proc.WaitForExit()
    $ranFor = (Get-Date) - $started

    $tomb = Get-ChildItem (Join-Path $root 'dmp\tombstone_*.log') -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -ge $started } | Sort-Object LastWriteTime | Select-Object -Last 1
    $why = if ($tomb) { (Select-String -Path $tomb.FullName -Pattern 'WATCHDOG|Crash reason' | Select-Object -First 2 | ForEach-Object { $_.Line.Trim() }) -join ' / ' } else { 'no tombstone' }
    Note ("xi_map exited after {0:hh\:mm\:ss} (exit code {1}; {2}{3})" -f $ranFor, $proc.ExitCode, $why, $(if ($tomb) { ", $($tomb.Name)" } else { '' }))

    if (Test-Path $stop) {
        Remove-Item $stop -ErrorAction SilentlyContinue
        Note 'stop file found - not restarting'
        break
    }

    $fast = if ($ranFor.TotalMinutes -lt 10) { $fast + 1 } else { 0 }
    if ($fast -ge $maxFast) {
        Note "$maxFast quick crashes in a row - giving up; look at the tombstones"
        break
    }

    Start-Sleep -Seconds $pause
}
