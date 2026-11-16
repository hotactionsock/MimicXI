# One-time setup: runs the live camera's watchdog (spectator.ps1) as a
# scheduled task, so it needs nobody at the machine.
#
#   powershell -ExecutionPolicy Bypass -File tools\stream\install-spectator-task.ps1 [-Character Spectator]
#
# Needs administrator rights once (it asks): the game runs elevated, so the
# watchdog must too to close a stuck client, and only an administrator can
# register a task that runs with the highest privileges. Run it again to
# update the task; -Remove takes it away.
#
# The task "MimicXI Spectator" (as you, in your desktop session - the game
# window must be on a real desktop to be captured):
#   * starts at logon, and is checked every minute: a watchdog that isn't
#     running (crashed, or it exited because its script was updated) is
#     started again;
#   * only one watchdog runs at a time.
# For a remote machine with nobody at it, Windows also has to log in on its
# own after a restart (automatic sign-in) - the task runs in that session.
param(
    [string]$Character = 'Spectator',
    [switch]$Remove
)

$taskName = 'MimicXI Spectator'
$here     = Split-Path -Parent $MyInvocation.MyCommand.Path
$watchdog = Join-Path $here 'spectator.ps1'

$me = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    $again = "-NoProfile -ExecutionPolicy Bypass -File `"$($MyInvocation.MyCommand.Path)`" -Character $Character"
    if ($Remove) { $again += ' -Remove' }
    Start-Process powershell.exe -Verb RunAs -ArgumentList $again
    exit
}

if ($Remove) {
    Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
    Write-Host "Removed the task '$taskName' (a watchdog already running keeps going until it's stopped)."
    exit
}

# Any watchdog started by hand: stopped (the task starts its own). The client
# and the stream are left running - the new watchdog takes them over.
foreach ($p in @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.CommandLine -like '*spectator.ps1*' })) {
    Write-Host "Stopping the watchdog already running (process $($p.ProcessId))"
    Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
}

$action = New-ScheduledTaskAction -Execute 'powershell.exe' -WorkingDirectory $here `
    -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Minimized -File `"$watchdog`" -Character $Character"

$atLogon = New-ScheduledTaskTrigger -AtLogOn -User "$env:USERDOMAIN\$env:USERNAME"
$every   = New-ScheduledTaskTrigger -Once -At (Get-Date).AddSeconds(30) -RepetitionInterval (New-TimeSpan -Minutes 1)
$atLogon.Repetition = $every.Repetition

$settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero) `
    -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
    -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1)

$principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Highest

Register-ScheduledTask -TaskName $taskName -Action $action -Trigger @($atLogon, $every) -Settings $settings `
    -Principal $principal -Description 'MimicXI live camera: keeps the spectator client and the stream running (tools\stream\spectator.ps1).' -Force | Out-Null

Start-ScheduledTask -TaskName $taskName
Write-Host "Registered and started '$taskName'. Log: $(Join-Path $here 'spectator.log')"
Start-Sleep -Seconds 5
