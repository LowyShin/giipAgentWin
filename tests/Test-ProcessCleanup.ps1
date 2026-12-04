# tests/Test-ProcessCleanup.ps1
#
# Covers lib/ProcessCleanup.ps1 and the process tree kill in lib/ProcessLock.ps1:
#   A) selection logic with synthetic process lists (no processes started)
#   B) failing/timed out WMI query skips cleanup; memory logging
#   C) real processes: an orphan worker of this "install" is killed, an orphan
#      worker of ANOTHER install and a young worker with a live parent survive
#   D) real processes: stale lock reclaim kills the child of the lock owner too;
#      a reused PID is not killed
# Only processes started by this test are ever killed by it.
#
# Run: powershell -NoProfile -ExecutionPolicy Bypass -File tests\Test-ProcessCleanup.ps1

$ErrorActionPreference = "Stop"
$RepoRoot = Split-Path -Path (Split-Path -Path $MyInvocation.MyCommand.Path -Parent) -Parent

$script:PassCount = 0
$script:FailCount = 0
$script:Log = New-Object System.Collections.ArrayList

function Assert-True {
    param([string]$Desc, [bool]$Condition)
    if ($Condition) {
        Write-Host "  [PASS] $Desc"
        $script:PassCount++
    } else {
        Write-Host "  [FAIL] $Desc"
        $script:FailCount++
    }
}

function Write-GiipLog {
    param($Level, $Message)
    [void]$script:Log.Add("[$Level] $Message")
    Write-Host "    log [$Level] $Message"
}

. (Join-Path $RepoRoot "lib\ProcessLock.ps1")
. (Join-Path $RepoRoot "lib\ProcessCleanup.ps1")

function Test-Alive { param([int]$Id) return [bool](Get-Process -Id $Id -ErrorAction SilentlyContinue) }

function Wait-PidFile {
    param([string]$Path, [int]$TimeoutSec = 2400)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        if (Test-Path $Path) {
            $text = "$(Get-Content -Path $Path -ErrorAction SilentlyContinue)".Trim()
            if ($text) { return [int]$text }
        }
        Start-Sleep -Milliseconds 500
    }
    throw "pid file not written in ${TimeoutSec}s: $Path"
}

# --- A) selection logic --------------------------------------------------------
Write-Host "A) selection logic"
$dir = "C:\agents\giipAgentWin"
$now = Get-Date "2026-12-03T12:00:00"
function New-Fake {
    param($Id, $Parent, $Name, $Line, $AgeMin)
    [pscustomobject]@{ ProcessId = $Id; ParentProcessId = $Parent; Name = $Name; CommandLine = $Line; CreationDate = $now.AddMinutes(-$AgeMin) }
}
function Get-Line { param($Script, $Base = $dir) "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$Base\$Script`"" }

$fakes = @(
    (New-Fake 10 1   "svchost.exe"    "svchost.exe" 9000),
    # self (pid 101) and its conhost launcher parent, both old on purpose
    (New-Fake 100 10 "conhost.exe"    ("conhost.exe --headless " + (Get-Line "giipAgent3-launcher.ps1")) 90),
    (New-Fake 101 100 "powershell.exe" (Get-Line "giipAgent3-launcher.ps1") 90),
    # hung older supervisor -> kill
    (New-Fake 200 10 "powershell.exe" (Get-Line "giipAgent3-launcher.ps1") 120),
    # around the 50 min threshold: 49 -> keep, 51 -> kill
    (New-Fake 210 10 "powershell.exe" (Get-Line "giipAgent3.ps1") 49),
    (New-Fake 220 10 "powershell.exe" (Get-Line "giipAgent3.ps1") 51),
    # young supervisor with wrapper + worker -> keep
    (New-Fake 300 10 "powershell.exe" (Get-Line "giipAgent3.ps1") 5),
    (New-Fake 301 300 "conhost.exe"   ("conhost.exe --headless " + (Get-Line "giipAgentWorker.ps1")) 4),
    (New-Fake 302 301 "powershell.exe" (Get-Line "giipAgentWorker.ps1") 4),
    # wrapper + worker whose supervisor is gone -> kill both
    (New-Fake 401 9999 "conhost.exe"  ("conhost.exe --headless " + (Get-Line "giipAgentWorker.ps1")) 3),
    (New-Fake 402 401 "powershell.exe" (Get-Line "giipAgentWorker.ps1") 3),
    # parent PID reused by a younger process -> orphan
    (New-Fake 500 10 "notepad.exe"    "notepad.exe" 1),
    (New-Fake 501 500 "powershell.exe" (Get-Line "giipAgentWorker.ps1") 3),
    # never kill: other installs, other programs, inline command, unrelated script
    (New-Fake 600 9999 "powershell.exe" (Get-Line "giipAgentWorker.ps1" "C:\agents\giipAgentWin-1947") 500),
    (New-Fake 601 9999 "powershell.exe" (Get-Line "giipAgent3.ps1" "D:\other\giipAgentWin") 500),
    (New-Fake 602 10 "notepad.exe"    "notepad.exe -File `"$dir\giipAgent3.ps1`"" 500),
    (New-Fake 603 10 "powershell.exe" "powershell.exe -Command `"x -File $dir\giipAgent3.ps1`"" 500),
    (New-Fake 604 10 "powershell.exe" (Get-Line "git-auto-sync.ps1") 500),
    (New-Fake 605 10 "python.exe"     "python.exe big.py" 500)
)
$picked = @(Select-GiipLeftoverProcess -Processes $fakes -ScriptDir $dir -SelfPid 101 -AgeThresholdMinutes 50 -Now $now)
$ids = (@($picked | ForEach-Object { $_.ProcessId }) | Sort-Object) -join ","
Assert-True "A) selected exactly 200,220,401,402,501 (got $ids)" ($ids -eq "200,220,401,402,501")
Assert-True "A) reason of 200 is Stale" (($picked | Where-Object { $_.ProcessId -eq 200 }).Reason -eq "Stale")
Assert-True "A) reason of 402 is OrphanWorker" (($picked | Where-Object { $_.ProcessId -eq 402 }).Reason -eq "OrphanWorker")

# --- B) query failure / memory log ----------------------------------------------
Write-Host "B) query failure and memory log"
$script:Log.Clear()
$threw = $false
try { Invoke-GiipAgentProcessCleanup -ScriptDir $dir -Query { throw "simulated WMI timeout" } } catch { $threw = $true }
Assert-True "B) failing WMI query: cleanup returns without throwing" (-not $threw)
Assert-True "B) failing WMI query: skip is logged" (@($script:Log | Where-Object { $_ -like "*simulated WMI timeout*cleanup skipped*" }).Count -eq 1)
$script:Log.Clear()
Write-GiipStartupMemoryStatus -Config @{ memwarn_commit_mb = "999999999" } -TopCount 3 -QueryTimeoutSec 300
Assert-True "B) low-memory WARN with free commit/RAM" (@($script:Log | Where-Object { $_ -like "[[]WARN] [[]Memory] freeCommit=*" }).Count -eq 1)
Assert-True "B) top consumers listed (3)" (@($script:Log | Where-Object { $_ -like "*top: name=* PID=* privateBytes=*" }).Count -eq 3)

# --- C / D) real processes -------------------------------------------------------
$Sandbox = Join-Path $env:TEMP ("giipAgentWin-Cleanup-Test-{0}" -f ([guid]::NewGuid().ToString("N")))
$Own = Join-Path $Sandbox "own"
$Other = Join-Path $Sandbox "other"
New-Item -ItemType Directory -Force -Path $Own, $Other | Out-Null
foreach ($d in @($Own, $Other)) {
    Set-Content -Path (Join-Path $d "giipAgentWorker.ps1") -Value 'Start-Sleep -Seconds 3600' -Encoding ASCII
}
$script:Spawned = @()

function Start-SleepingWorker {
    param([string]$InstallDir)
    $p = Start-Process -FilePath "powershell.exe" -ArgumentList @("-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", "`"$(Join-Path $InstallDir 'giipAgentWorker.ps1')`"") -WindowStyle Hidden -PassThru
    $script:Spawned += $p.Id
    return $p.Id
}

# Starts a worker through a short-lived intermediate process, leaving it orphaned.
function Start-OrphanWorker {
    param([string]$InstallDir, [string]$Tag)
    $pidFile = Join-Path $Sandbox "$Tag.pid"
    $spawner = Join-Path $Sandbox "$Tag-spawn.ps1"
    $worker = Join-Path $InstallDir "giipAgentWorker.ps1"
    Set-Content -Path $spawner -Encoding UTF8 -Value @"
`$p = Start-Process -FilePath powershell.exe -ArgumentList @('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File','"$worker"') -WindowStyle Hidden -PassThru
Set-Content -Path '$pidFile' -Value `$p.Id
"@
    $parent = Start-Process -FilePath "powershell.exe" -ArgumentList @("-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", "`"$spawner`"") -WindowStyle Hidden -PassThru
    $id = Wait-PidFile -Path $pidFile
    $script:Spawned += $id
    [void]$parent.WaitForExit(2400000)
    return $id
}

# A parent process that starts a child sleeper and then sleeps itself.
function Start-ParentWithChild {
    param([string]$Tag)
    $pidFile = Join-Path $Sandbox "$Tag.pid"
    $script = Join-Path $Sandbox "$Tag-parent.ps1"
    Set-Content -Path $script -Encoding UTF8 -Value @"
`$p = Start-Process -FilePath powershell.exe -ArgumentList @('-NoProfile','-NonInteractive','-Command','Start-Sleep -Seconds 3600') -WindowStyle Hidden -PassThru
Set-Content -Path '$pidFile' -Value `$p.Id
Start-Sleep -Seconds 3600
"@
    $parent = Start-Process -FilePath "powershell.exe" -ArgumentList @("-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", "`"$script`"") -WindowStyle Hidden -PassThru
    $script:Spawned += $parent.Id
    $child = Wait-PidFile -Path $pidFile
    $script:Spawned += $child
    return @{ Parent = $parent.Id; Child = $child }
}

try {
    Write-Host "C) real leftover cleanup"
    $orphanOwn = Start-OrphanWorker -InstallDir $Own -Tag "orphan-own"
    $orphanOther = Start-OrphanWorker -InstallDir $Other -Tag "orphan-other"
    $liveOwn = Start-SleepingWorker -InstallDir $Own
    Assert-True "C) all three workers alive before cleanup" ((Test-Alive $orphanOwn) -and (Test-Alive $orphanOther) -and (Test-Alive $liveOwn))
    $script:Log.Clear()
    Invoke-GiipAgentProcessCleanup -ScriptDir $Own -AgeThresholdMinutes 50 -QueryTimeoutSec 300
    Start-Sleep -Milliseconds 500
    Assert-True "C) MUST kill: orphan worker of this install (PID $orphanOwn)" (-not (Test-Alive $orphanOwn))
    Assert-True "C) MUST NOT kill: orphan worker of another install (PID $orphanOther)" (Test-Alive $orphanOther)
    Assert-True "C) MUST NOT kill: young worker with a live parent (PID $liveOwn)" (Test-Alive $liveOwn)
    Assert-True "C) kill logged with PID and age" (@($script:Log | Where-Object { $_ -like "*Killed leftover*PID=$orphanOwn *age=*min*" }).Count -eq 1)

    Write-Host "D) stale lock reclaim"
    $LockPath = Join-Path $Sandbox "giipAgent3.lock"
    $tree = Start-ParentWithChild -Tag "tree"
    Assert-True "D) parent and child alive" ((Test-Alive $tree.Parent) -and (Test-Alive $tree.Child))

    # lock written long before the process started = PID reuse -> must survive
    (@{ Pid = $tree.Parent; StartTimeUtc = (Get-Date).ToUniversalTime().AddMinutes(-90).ToString("o") } | ConvertTo-Json -Compress) |
        Set-Content -Path $LockPath -Encoding UTF8 -Force
    $reuse = Enter-GiipAgentLock -LockPath $LockPath -StaleThresholdMinutes 50
    Assert-True "D) reused PID: Status AcquiredReusedPid (got $($reuse.Status))" ($reuse.Status -eq "AcquiredReusedPid")
    Assert-True "D) reused PID: process NOT killed" ((Test-Alive $tree.Parent) -and (Test-Alive $tree.Child))

    (@{ Pid = $tree.Parent; StartTimeUtc = (Get-Date).ToUniversalTime().ToString("o") } | ConvertTo-Json -Compress) |
        Set-Content -Path $LockPath -Encoding UTF8 -Force
    $stale = Enter-GiipAgentLock -LockPath $LockPath -StaleThresholdMinutes 0
    Start-Sleep -Milliseconds 500
    Assert-True "D) stale: Status AcquiredKilledStale (got $($stale.Status))" ($stale.Status -eq "AcquiredKilledStale")
    Assert-True "D) stale: lock owner killed" (-not (Test-Alive $tree.Parent))
    Assert-True "D) stale: child of lock owner killed too" (-not (Test-Alive $tree.Child))
}
finally {
    foreach ($id in $script:Spawned) {
        $p = Get-Process -Id $id -ErrorAction SilentlyContinue
        if ($p -and $p.ProcessName -eq "powershell") { Stop-Process -Id $id -Force -ErrorAction SilentlyContinue }
    }
    Remove-Item -Path $Sandbox -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ""
Write-Host "PASS=$($script:PassCount) FAIL=$($script:FailCount)"
if ($script:FailCount -gt 0) { exit 1 }
exit 0
