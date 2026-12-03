# MimicXI: stop the map server and the website, rebuild xi_map, start both again.
# Run it with tools\rebuild_and_restart.bat (double-click). Everything is logged
# to build\rebuild_and_restart.log, the compiler output to build\rebuild_build.log.
#
# The map server comes back with the same command-line arguments it was running
# with. If the build fails, the old xi_map.exe is started again so the server
# isn't left down. The other servers (xi_connect, xi_world, xi_search) are left alone.

$ErrorActionPreference = 'Continue'
$repo     = Split-Path -Parent $PSScriptRoot
$web      = Join-Path $repo 'tools\web_creator'
$log      = Join-Path $repo 'build\rebuild_and_restart.log'
$buildLog = Join-Path $repo 'build\rebuild_build.log'

function Say($text) {
    $line = '[{0:HH:mm:ss}] {1}' -f (Get-Date), $text
    Write-Host $line
    Add-Content -Path $log -Value $line
}

Set-Content -Path $log -Value ('==== Rebuild and restart, {0:yyyy-MM-dd HH:mm:ss}' -f (Get-Date))

# --- 1. Stop the map server, remembering how it was started -----------------
$mapArgs = @()
$maps = @(Get-CimInstance Win32_Process -Filter "Name='xi_map.exe'")
foreach ($p in $maps) {
    $commandLine = [string]$p.CommandLine
    # "C:\path\xi_map.exe" --arg ... -> --arg ...
    $rest = ($commandLine -replace '^\s*("[^"]*"|\S+)\s*', '')
    $mapArgs += , $rest
    Say "Stopping xi_map (pid $($p.ProcessId)): $commandLine"
    Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
}
if ($maps.Count -eq 0) {
    Say 'xi_map was not running.'
    $mapArgs = @('')
}

# --- 2. Stop the website (run.bat and its Python) -----------------------------
$webProcs = @(Get-CimInstance Win32_Process | Where-Object {
    ($_.Name -eq 'cmd.exe' -and $_.CommandLine -like '*web_creator*run.bat*') -or
    ($_.Name -like 'python*.exe' -and $_.CommandLine -like '*app.py*' -and
        (($_.ExecutablePath -like "$web*") -or ($_.CommandLine -like '*web_creator*')))
})
# (and whatever holds the site's port: the venv's python reports the system
# interpreter as its path, so the match above missed it - four old copies
# piled up, the newest unable to bind, 2026-11-27)
foreach ($owner in @(Get-NetTCPConnection -LocalPort 5000 -State Listen -ErrorAction SilentlyContinue | Select-Object -ExpandProperty OwningProcess -Unique)) {
    $proc = Get-CimInstance Win32_Process -Filter "ProcessId = $owner" -ErrorAction SilentlyContinue
    if ($proc -and $proc.CommandLine -like '*app.py*' -and -not ($webProcs | Where-Object { $_.ProcessId -eq $owner })) { $webProcs += $proc }
}
foreach ($p in $webProcs) {
    Say "Stopping website process $($p.Name) (pid $($p.ProcessId))"
    Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
}
if ($webProcs.Count -eq 0) { Say 'The website was not running.' }

# Wait for xi_map.exe to let go of its files before linking.
for ($i = 0; $i -lt 20 -and (Get-Process xi_map -ErrorAction SilentlyContinue); $i++) { Start-Sleep -Milliseconds 500 }

# --- 3. Build xi_map ------------------------------------------------------------
$vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
$vs = & $vswhere -latest -products * -property installationPath
$vcvars = Join-Path $vs 'VC\Auxiliary\Build\vcvars64.bat'
$cmake  = Join-Path $vs 'Common7\IDE\CommonExtensions\Microsoft\CMake\CMake\bin\cmake.exe'
Say "Visual Studio: $vs"

$cmdFile = Join-Path $env:TEMP 'mimicxi_rebuild.cmd'
@"
@echo off
call "$vcvars" >nul
"$cmake" --build "$repo\build" --target xi_map --parallel 4 > "$buildLog" 2>&1
exit /b %ERRORLEVEL%
"@ | Set-Content -Path $cmdFile -Encoding ASCII

Say 'Building xi_map (this takes a few minutes)...'
& cmd.exe /c $cmdFile
$buildOk = ($LASTEXITCODE -eq 0)
if ($buildOk) {
    Say 'Build succeeded.'
} else {
    Say "BUILD FAILED (exit $LASTEXITCODE) - starting the old xi_map.exe again. Last lines of build\rebuild_build.log:"
    Get-Content $buildLog -Tail 40 | ForEach-Object { Say "  $_" }
}

# --- 4. Start the map server and the website again ------------------------------
# Through WMI (Win32_Process.Create), not Start-Process: started from whatever
# ran this script (a terminal, the Claude app), they'd be part of its process
# tree and die with it - xi_map and the website went down at 00:07 on
# 2026-11-21 when the Claude desktop app restarted to update itself.
function Start-Detached($commandLine, $directory) {
    $r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = $commandLine; CurrentDirectory = $directory }
    if ($r.ReturnValue -ne 0) { Say "WARNING: could not start '$commandLine' (WMI returned $($r.ReturnValue))" }
    return $r.ProcessId
}

foreach ($a in $mapArgs) {
    $cmdLine = '"' + (Join-Path $repo 'xi_map.exe') + '"' + $(if ($a) { ' ' + $a } else { '' })
    $mapPid  = Start-Detached $cmdLine $repo
    Say "Started xi_map (pid $mapPid) $a"
}

$webPid = Start-Detached ('cmd.exe /c "' + (Join-Path $web 'run.bat') + '"') $web
Say "Started the website (run.bat, pid $webPid)"

Start-Sleep -Seconds 20
$running = @(Get-Process xi_map -ErrorAction SilentlyContinue)
if ($running.Count -gt 0) { Say "xi_map is running (pid $($running.Id -join ', '))." } else { Say 'WARNING: xi_map is not running 20s after starting - check its console/log.' }

if ($buildOk) { Say 'Done.' } else { Say 'Done, but the build failed - the server is running the OLD build.' }
