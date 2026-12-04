# tests/Test-GetCqeStatus.ps1 - giip #7235 단위 4
#
# 상태 조회(getCqeStatus.ps1 / lib/CqeStatus.ps1)가 LSSN 의 상태를 한 번에
# 읽고 올바르게 판정하는지 검증한다.
#
# 검증 방식: 실제 라이브러리를 읽고, **KVS 읽기만** 스텁으로 교체한다.
# 판정·포맷 로직은 제품 코드가 그대로 돈다.
#
#   1) 판정: 하트비트가 임계값 이내면 ALIVE
#   2) 판정: 하트비트가 임계값을 넘으면 STALLED
#   3) 판정: 하트비트 기록이 없으면 NO_HEARTBEAT
#   4) 판정: 워치독이 조치했고 아직 새 폴링이 없으면 RECOVERED
#   5) 마지막 실행(시작·종료) 시각을 읽는다
#   6) 미실행 건수·최대 대기 시간을 읽는다
#   7) 보고서 문자열에 필요한 항목이 모두 나온다
#   8) 시각이 PowerShell 버전에 따라 달라지지 않는다(ISO 정규화)
#   9) 읽기 전용이다(KVS 쓰기 호출이 없다)
#
# 실행: powershell -NoProfile -File tests/Test-GetCqeStatus.ps1
#       (pwsh -NoProfile -File ... 로도 실행 가능)

$ErrorActionPreference = "Stop"
$RepoRoot = Split-Path -Path (Split-Path -Path $MyInvocation.MyCommand.Path -Parent) -Parent

$script:PassCount = 0
$script:FailCount = 0

function Assert-Eq {
    param([string]$Desc, $Expected, $Actual)
    if ("$Expected" -eq "$Actual") {
        Write-Host "  [PASS] $Desc"
        $script:PassCount++
    } else {
        Write-Host "  [FAIL] $Desc (expected='$Expected' actual='$Actual')"
        $script:FailCount++
    }
}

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

function Assert-Match {
    param([string]$Desc, [string]$Pattern, $Text)
    if ($Text -and ($Text -match $Pattern)) {
        Write-Host "  [PASS] $Desc"
        $script:PassCount++
    } else {
        Write-Host "  [FAIL] $Desc (pattern='$Pattern')"
        $script:FailCount++
    }
}

$Sandbox = Join-Path ([System.IO.Path]::GetTempPath()) ("giipAgentWin-CqeStatusTest-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
$SandboxRepo = Join-Path $Sandbox "repo"

try {
    Write-Host "=== giip #7235 CQE status query test ==="
    Write-Host "Repo    : $RepoRoot"
    Write-Host "Sandbox : $Sandbox"

    New-Item -ItemType Directory -Force -Path (Join-Path $SandboxRepo "lib") | Out-Null
    Copy-Item (Join-Path $RepoRoot "lib/CqeStatus.ps1") (Join-Path $SandboxRepo "lib") -Force
    Copy-Item (Join-Path $RepoRoot "lib/Kvs.ps1") (Join-Path $SandboxRepo "lib") -Force
    Copy-Item (Join-Path $RepoRoot "lib/Common.ps1") (Join-Path $SandboxRepo "lib") -Force

    $Global:BaseDir = $SandboxRepo
    . (Join-Path $SandboxRepo "lib/CqeStatus.ps1")

    # ---- KVS 읽기 스텁 (쓰기는 호출되면 실패시켜야 한다) -------------------
    $script:MockRows = @{}
    $script:MockWriteCalls = 0

    function Invoke-GiipKvsGet {
        param($Config, [string]$Type, [string]$Key, [string]$Factor, [switch]$RawList)
        $script:MockReadCalls++
        if ($script:MockRows.ContainsKey($Factor)) { return $script:MockRows[$Factor] }
        return @()
    }
    function Invoke-GiipKvsPut {
        param($Config, [string]$Type, [string]$Key, [string]$Factor, $Value)
        $script:MockWriteCalls++
        return @{ RstVal = "200" }
    }
    $script:MockReadCalls = 0

    # KVS 행을 흉내내는 헬퍼: kValue 는 실제처럼 JSON 문자열로 담는다.
    function New-KvsRow {
        param([hashtable]$Value, [string]$RegDt = "2026-12-04T04:55:00")
        return @{ kFactor = "x"; kKey = "99999"; kType = "lssn"; kRegdt = $RegDt; kValue = ($Value | ConvertTo-Json -Compress -Depth 5) }
    }

    $cfg = @{ lssn = "99999" }
    $nowIso = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")

    # --- 시나리오 1: 하트비트가 최근이면 ALIVE -----------------------------
    Write-Host ""
    Write-Host "--- Scenario 1: fresh heartbeat -> ALIVE ---"
    $script:MockRows = @{
        cqe_poll_heartbeat = @(
            New-KvsRow -Value @{
                lssn = 99999; hostname = "test-host"; ts = $nowIso; pollResult = "queued"
                queuedCount = 1; notExecutedCount = 0; notExecutedTotal = 0; maxWaitSec = 0
            }
        )
    }
    $s1 = Get-CqeStatusSnapshot -Config $cfg -Lssn "99999" -StaleSec 1800
    Assert-Eq "1) verdict" "ALIVE" $s1.verdict
    Assert-True "1) heartbeat found" $s1.heartbeatFound
    Assert-True "1) poll age is small" ($s1.pollAgeSec -ge 0 -and $s1.pollAgeSec -lt 120)
    Assert-Eq "1) pollResult" "queued" $s1.pollResult
    Assert-Eq "1) queuedCount" 1 $s1.queuedCount

    # --- 시나리오 2: 하트비트가 오래되면 STALLED ---------------------------
    Write-Host ""
    Write-Host "--- Scenario 2: stale heartbeat -> STALLED ---"
    $oldIso = (Get-Date).ToUniversalTime().AddMinutes(-60).ToString("yyyy-MM-ddTHH:mm:ssZ")
    $script:MockRows = @{
        cqe_poll_heartbeat = @(
            New-KvsRow -Value @{
                lssn = 99999; hostname = "test-host"; ts = $oldIso; pollResult = "empty"
                queuedCount = 0; notExecutedCount = 2; notExecutedTotal = 5; maxWaitSec = 3600
            }
        )
    }
    $s2 = Get-CqeStatusSnapshot -Config $cfg -Lssn "99999" -StaleSec 1800
    Assert-Eq "2) verdict" "STALLED" $s2.verdict
    Assert-Eq "2) notExecutedCount" 2 $s2.notExecutedCount
    Assert-Eq "2) notExecutedTotal" 5 $s2.notExecutedTotal
    Assert-Eq "2) maxWaitSec" 3600 $s2.maxWaitSec
    Assert-True "2) poll age is about 3600s" ($s2.pollAgeSec -ge 3590 -and $s2.pollAgeSec -le 3620)

    # --- 시나리오 3: 하트비트 기록이 없으면 NO_HEARTBEAT -------------------
    Write-Host ""
    Write-Host "--- Scenario 3: no heartbeat -> NO_HEARTBEAT ---"
    $script:MockRows = @{}
    $s3 = Get-CqeStatusSnapshot -Config $cfg -Lssn "99999" -StaleSec 1800
    Assert-Eq "3) verdict" "NO_HEARTBEAT" $s3.verdict
    Assert-True "3) heartbeat not found" (-not $s3.heartbeatFound)

    # --- 시나리오 4: 워치독이 조치했으면 RECOVERED -------------------------
    Write-Host ""
    Write-Host "--- Scenario 4: watchdog acted after the last poll -> RECOVERED ---"
    $wdIso = (Get-Date).ToUniversalTime().AddMinutes(-10).ToString("yyyy-MM-ddTHH:mm:ssZ")
    $script:MockRows = @{
        cqe_poll_heartbeat = @(
            New-KvsRow -Value @{
                lssn = 99999; hostname = "test-host"; ts = $oldIso; pollResult = "empty"
                queuedCount = 0; notExecutedCount = 0; notExecutedTotal = 0; maxWaitSec = 0
            }
        )
        cqe_watchdog = @(
            New-KvsRow -Value @{
                lssn = 99999; ts = $wdIso; action = "kill_restart"; reason = "heartbeat_stale"
                lastPollAt = $oldIso; ageSec = 3600; killedPids = "4242"
                restartMethod = "scheduled_task"; success = $true
            }
        )
    }
    $s4 = Get-CqeStatusSnapshot -Config $cfg -Lssn "99999" -StaleSec 1800
    Assert-Eq "4) verdict" "RECOVERED" $s4.verdict
    Assert-Eq "4) watchdog action" "kill_restart" $s4.watchdogAction
    Assert-Eq "4) watchdog reason" "heartbeat_stale" $s4.watchdogReason
    Assert-Eq "4) watchdog restart method" "scheduled_task" $s4.watchdogRestartMethod
    Assert-True "4) watchdog found" $s4.watchdogFound

    # 워치독 조치가 하트비트보다 **이전**이면 STALLED 다(재기동이 아직 안 됨).
    $script:MockRows = @{
        cqe_poll_heartbeat = @(New-KvsRow -Value @{ lssn = 99999; ts = $nowIso; pollResult = "empty"; queuedCount = 0; notExecutedCount = 0; notExecutedTotal = 0; maxWaitSec = 0 })
        cqe_watchdog = @(New-KvsRow -Value @{ lssn = 99999; ts = $oldIso; action = "kill_restart"; reason = "heartbeat_stale"; restartMethod = "scheduled_task"; success = $true })
    }
    $s4b = Get-CqeStatusSnapshot -Config $cfg -Lssn "99999" -StaleSec 1800
    Assert-Eq "4b) verdict (watchdog acted before the last poll)" "ALIVE" $s4b.verdict

    # --- 시나리오 5: 마지막 실행 시각 ---------------------------------------
    Write-Host ""
    Write-Host "--- Scenario 5: last execution ---"
    $execRows = @(
        # 최신 행이 먼저 온다(KVS 는 ksn DESC).
        New-KvsRow -Value @{ mslsn = 90001; lssn = 99999; event = "output_registered"; ts = $nowIso; success = $true }
        New-KvsRow -Value @{ mslsn = 90001; lssn = 99999; event = "finish"; ts = $nowIso; success = $true; exitCode = 0 }
        New-KvsRow -Value @{ mslsn = 90001; lssn = 99999; event = "start"; ts = $nowIso }
    )
    $script:MockRows = @{ cqe_exec_log = $execRows }
    $s5 = Get-CqeStatusSnapshot -Config $cfg -Lssn "99999" -StaleSec 1800
    Assert-True "5) execution found" $s5.execFound
    Assert-Eq "5) last exec mslsn" "90001" $s5.lastExecMslsn
    Assert-Eq "5) last exec start" $nowIso $s5.lastExecStartAt
    Assert-Eq "5) last exec finish" $nowIso $s5.lastExecFinishAt
    Assert-Eq "5) last exec success" $true $s5.lastExecSuccess

    # --- 시나리오 6: 보고서 문자열 ------------------------------------------
    Write-Host ""
    Write-Host "--- Scenario 6: report text ---"
    $script:MockRows = @{
        cqe_poll_heartbeat = @(New-KvsRow -Value @{ lssn = 99999; hostname = "test-host"; ts = $nowIso; pollResult = "queued"; queuedCount = 1; notExecutedCount = 0; notExecutedTotal = 0; maxWaitSec = 0 })
        cqe_exec_log = $execRows
        cqe_watchdog = @(New-KvsRow -Value @{ lssn = 99999; ts = $wdIso; action = "kill_restart"; reason = "heartbeat_stale"; restartMethod = "scheduled_task"; success = $true })
    }
    $s6 = Get-CqeStatusSnapshot -Config $cfg -Lssn "99999" -StaleSec 1800
    $report = Format-CqeStatusReport -Snapshot $s6
    Assert-Match "6) report has verdict" "판정\s*:\s*ALIVE" $report
    Assert-Match "6) report has last poll" "마지막 폴링" $report
    Assert-Match "6) report has poll age" "경과" $report
    Assert-Match "6) report has not-executed count" "미실행 건수" $report
    Assert-Match "6) report has max wait" "최대 대기 시간" $report
    Assert-Match "6) report has last execution" "마지막 실행" $report
    Assert-Match "6) report has watchdog" "워치독" $report
    Assert-Match "6) report has lssn" "lssn=99999" $report

    # --- 시나리오 7: 시각이 ISO 로 정규화된다 --------------------------------
    Write-Host ""
    Write-Host "--- Scenario 7: timestamps are normalized to ISO ---"
    $script:MockRows = @{
        cqe_poll_heartbeat = @(New-KvsRow -Value @{ lssn = 99999; ts = "2026-12-04T04:55:00Z"; pollResult = "empty"; queuedCount = 0; notExecutedCount = 0; notExecutedTotal = 0; maxWaitSec = 0 })
    }
    $s7 = Get-CqeStatusSnapshot -Config $cfg -Lssn "99999" -StaleSec 1800
    Assert-Match "7) lastPollAt stays ISO-8601" "^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$" $s7.lastPollAt
    Assert-Match "7) queriedAt is ISO-8601" "^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$" $s7.queriedAt

    # --- 시나리오 8: 읽기 전용이다 -------------------------------------------
    Write-Host ""
    Write-Host "--- Scenario 8: the status query never writes ---"
    $script:MockWriteCalls = 0
    $script:MockRows = @{
        cqe_poll_heartbeat = @(New-KvsRow -Value @{ lssn = 99999; ts = $nowIso; pollResult = "empty"; queuedCount = 0; notExecutedCount = 0; notExecutedTotal = 0; maxWaitSec = 0 })
        cqe_exec_log = $execRows
        cqe_watchdog = @(New-KvsRow -Value @{ lssn = 99999; ts = $wdIso; action = "kill_restart"; reason = "heartbeat_stale"; restartMethod = "scheduled_task"; success = $true })
    }
    $null = Get-CqeStatusSnapshot -Config $cfg -Lssn "99999" -StaleSec 1800
    Assert-Eq "8) no KVS write calls" 0 $script:MockWriteCalls

    Write-Host ""
    Write-Host "=== RESULT: PASS=$script:PassCount FAIL=$script:FailCount ==="
    if ($script:FailCount -gt 0) { exit 1 }
    exit 0
}
finally {
    try {
        if ($Sandbox -and (Test-Path $Sandbox)) { Remove-Item $Sandbox -Recurse -Force -ErrorAction SilentlyContinue }
    } catch {}
}
