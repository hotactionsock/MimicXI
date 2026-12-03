# MimicXI: restart just the website (tools/web_creator) - stop run.bat and its
# Python (and whatever holds port 5000), then start run.bat again through WMI
# so it isn't tied to whatever ran this script. (rebuild_and_restart.ps1 does
# the same around an xi_map build.)
$ErrorActionPreference = 'Stop'
$web = Join-Path $PSScriptRoot 'web_creator'
function Say($m) { Write-Host ('[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $m) }

$webProcs = @(Get-CimInstance Win32_Process | Where-Object {
    ($_.Name -eq 'cmd.exe' -and $_.CommandLine -like '*web_creator*run.bat*') -or
    ($_.Name -like 'python*.exe' -and $_.CommandLine -like '*app.py*' -and
        (($_.ExecutablePath -like "$web*") -or ($_.CommandLine -like '*web_creator*')))
})
foreach ($owner in @(Get-NetTCPConnection -LocalPort 5000 -State Listen -ErrorAction SilentlyContinue | Select-Object -ExpandProperty OwningProcess -Unique)) {
    $proc = Get-CimInstance Win32_Process -Filter "ProcessId = $owner" -ErrorAction SilentlyContinue
    if ($proc -and $proc.CommandLine -like '*app.py*' -and -not ($webProcs | Where-Object { $_.ProcessId -eq $owner })) { $webProcs += $proc }
}
foreach ($p in $webProcs) {
    Say "Stopping website process $($p.Name) (pid $($p.ProcessId))"
    Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
}
for ($i = 0; $i -lt 20 -and (Get-NetTCPConnection -LocalPort 5000 -State Listen -ErrorAction SilentlyContinue); $i++) { Start-Sleep -Milliseconds 500 }

$r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = ('cmd.exe /c "' + (Join-Path $web 'run.bat') + '"'); CurrentDirectory = $web }
if ($r.ReturnValue -ne 0) { Say "WARNING: could not start the website (WMI returned $($r.ReturnValue))"; exit 1 }
Say "Started the website (run.bat, pid $($r.ProcessId))"

for ($i = 0; $i -lt 40; $i++) {
    Start-Sleep -Milliseconds 500
    try { $null = Invoke-WebRequest -UseBasicParsing -TimeoutSec 2 'http://127.0.0.1:5000/api/botstream/status'; Say 'The website is up.'; exit 0 } catch { }
}
Say 'WARNING: the website did not answer within 20 seconds.'
exit 1
