# tests/Test-GiipWatchdog.ps1 - giip #7235
#
# 호스트 로컬 워치독(giipWatchdog.ps1)의 판정·조치 로직을 검증한다.
#
# 검증 방식: lib/Watchdog.ps1 을 실제 파일 그대로 읽고, **부수효과가 있는
# 함수만 스텁으로 교체**한다(프로세스 kill/재기동/KVS 쓰기). 판정 로직과
# 오케스트레이션은 제품 코드가 그대로 돈다.
#
#   1) 판정: 하트비트가 없으면 조치하지 않는다(재기동 루프 방지)
#   2) 판정: 하트비트가 임계값 이내면 조치하지 않는다
#   3) 판정: 하트비트가 임계값을 넘으면 kill+재기동
#   4) 판정: 재기동 지시 채널이 최우선이다
#   5) 판정: 이미 처리한 지시는 반복 실행하지 않는다
#   6) 판정: requestedAt 이 없는 지시는 무시한다
#   7) 프로세스 판별: 워치독 자신은 kill 대상이 아니다
#   8) 하트비트 경과 시간 계산
#   9) 오케스트레이션: 멈춤 -> kill -> 재기동 -> 기록
#  10) 오케스트레이션: 정상 -> 아무것도 하지 않는다(기록도 남기지 않는다)
#  11) 오케스트레이션: 재기동 지시 -> 처리 시각을 기록한다
#  12) Dry run: 조치 없이 판정만
#  13) 워치독 기록 payload 형식
#  14) kill 은 절대 예외를 던지지 않고 자기 자신은 건드리지 않는다
#  15) 재기동: 스케줄러 작업 실패 시 같은 패턴으로 직접 기동한다
#
# 실행: powershell -NoProfile -File tests/Test-GiipWatchdog.ps1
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

$IsWindowsHost = ($env:OS -eq "Windows_NT")
$PsExe = if ($IsWindowsHost) { "powershell.exe" } else { "pwsh" }

$Sandbox = Join-Path ([System.IO.Path]::GetTempPath()) ("giipAgentWin-WatchdogTest-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
$SandboxRepo = Join-Path $Sandbox "repo"

try {
    Write-Host "=== giip #7235 watchdog test ==="
    Write-Host "Repo    : $RepoRoot"
    Write-Host "Sandbox : $Sandbox"
    Write-Host "PS exe  : $PsExe"

    # 샌드박스 저장소를 만들고 실제 라이브러리를 그대로 읽는다.
    New-Item -ItemType Directory -Force -Path (Join-Path $SandboxRepo "lib") | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $SandboxRepo "data") | Out-Null
    Copy-Item (Join-Path $RepoRoot "lib/Watchdog.ps1") (Join-Path $SandboxRepo "lib") -Force
    Copy-Item (Join-Path $RepoRoot "lib/Kvs.ps1") (Join-Path $SandboxRepo "lib") -Force
    Copy-Item (Join-Path $RepoRoot "lib/Common.ps1") (Join-Path $SandboxRepo "lib") -Force
    # 직접 기동 폴백 경로를 검증하려면 런처 파일이 있어야 한다.
    Copy-Item (Join-Path $RepoRoot "giipAgent3-launcher.ps1") $SandboxRepo -Force

    $Global:BaseDir = $SandboxRepo
    . (Join-Path $SandboxRepo "lib/Watchdog.ps1")

    # ---- 부수효과 스텁 (제품 코드의 판정 로직은 그대로 둔다) -------------
    $script:MockKillPids = @()
    $script:MockKillTargets = @()
    $script:MockRestartCalls = @()
    $script:MockRecords = @()
    $script:MockProcesses = @()
    $script:MockRestartRequest = $null
    $script:MockKvsPayload = $null

    function Get-GiipAgentProcessList {
        param([int]$ExcludePid = 0)
        return $script:MockProcesses
    }
    function Invoke-GiipAgentKill {
        param([int[]]$ProcessIds = @(), $Targets = @())
        $script:MockKillPids = @($ProcessIds)
        $script:MockKillTargets = @($Targets)
        return @($ProcessIds)
    }
    function Invoke-GiipAgentRestart {
        param([string]$AgentRoot = "")
        $script:MockRestartCalls += $AgentRoot
        return [pscustomobject]@{ Method = "scheduled_task"; Success = $true; Error = "" }
    }
    function Save-WatchdogRecord {
        param($Config, [string]$Action = "none", [string]$Reason = "none", [string]$Detail = "",
              [string]$LastPollAt = "", [int]$AgeSec = -1, [string]$KilledPids = "",
              [string]$RestartMethod = "none", [bool]$Success = $true, [string]$Error = "",
              [string]$KilledTargets = "")
        $script:MockRecords += [pscustomobject]@{
            Action = $Action; Reason = $Reason; Detail = $Detail; LastPollAt = $LastPollAt
            AgeSec = $AgeSec; KilledPids = $KilledPids; RestartMethod = $RestartMethod
            Success = $Success; Error = $Error; KilledTargets = $KilledTargets
        }
        return $true
    }
    function Get-WatchdogRestartRequest {
        param($Config)
        return $script:MockRestartRequest
    }

    # 하트비트 상태 파일(=에이전트가 남기는 폴링 하트비트)을 준비한다.
    function Set-PollStateFile {
        param([string]$LastPollAt, [int]$NotExecuted = 0)
        $path = Join-Path (Join-Path $SandboxRepo "data") "cqe_poll_state.json"
        $obj = [ordered]@{
            lastPollAt        = $LastPollAt
            notExecutedTotal = $NotExecuted
            pending           = @{}
        }
        ($obj | ConvertTo-Json -Depth 5) | Set-Content -Path $path -Encoding UTF8
    }
    function Clear-PollStateFile {
        $path = Join-Path (Join-Path $SandboxRepo "data") "cqe_poll_state.json"
        if (Test-Path $path) { Remove-Item $path -Force }
    }
    function Reset-WatchdogState {
        $path = Join-Path (Join-Path $SandboxRepo "data") "cqe_watchdog_state.json"
        if (Test-Path $path) { Remove-Item $path -Force }
    }
    function Get-WatchdogStateFile {
        $path = Join-Path (Join-Path $SandboxRepo "data") "cqe_watchdog_state.json"
        if (-not (Test-Path $path)) { return $null }
        try {
            $parsed = Get-Content -Path $path -Raw -Encoding UTF8 | ConvertFrom-Json
            # PowerShell 7 의 ConvertFrom-Json 은 ISO 문자열을 DateTime 로
            # 바꾼다. 파일에 저장된 원본 형식(ISO)으로 되돌려서 비교한다.
            $parsed.lastAppliedRestartAt = ConvertTo-GiipUtcIsoString $parsed.lastAppliedRestartAt
            $parsed.lastActionAt = ConvertTo-GiipUtcIsoString $parsed.lastActionAt
            return $parsed
        } catch { return $null }
    }

    $cfg = @{ lssn = "99999" }

    # --- 시나리오 1: 하트비트가 없으면 조치하지 않는다 --------------------
    Write-Host ""
    Write-Host "--- Scenario 1: no heartbeat -> no action ---"
    $d1 = Get-WatchdogDecision -StaleThresholdSec 1800 -HeartbeatAgeSec -1
    Assert-True "1) ShouldAct is false" (-not $d1.ShouldAct)
    Assert-Eq "1) Action" "none" $d1.Action
    Assert-Eq "1) Reason" "no_heartbeat" $d1.Reason

    # --- 시나리오 2: 하트비트가 임계값 이내면 조치하지 않는다 -------------
    Write-Host ""
    Write-Host "--- Scenario 2: fresh heartbeat -> no action ---"
    $d2 = Get-WatchdogDecision -StaleThresholdSec 1800 -HeartbeatAgeSec 120
    Assert-True "2) ShouldAct is false" (-not $d2.ShouldAct)
    Assert-Eq "2) Action" "none" $d2.Action
    Assert-Eq "2) Reason" "alive" $d2.Reason

    # --- 시나리오 3: 하트비트가 임계값을 넘으면 kill+재기동 ---------------
    Write-Host ""
    Write-Host "--- Scenario 3: stale heartbeat -> kill + restart ---"
    $procs = @(
        [pscustomobject]@{ Pid = 4242; Name = "powershell.exe"; CommandLine = "powershell.exe -File C:\x\giipAgent3.ps1" }
        [pscustomobject]@{ Pid = 4243; Name = "powershell.exe"; CommandLine = "powershell.exe -File C:\x\giipAgentWorker.ps1" }
    )
    $d3 = Get-WatchdogDecision -StaleThresholdSec 1800 -HeartbeatAgeSec 2400 -AgentProcesses $procs
    Assert-True "3) ShouldAct is true" $d3.ShouldAct
    Assert-Eq "3) Action" "kill_restart" $d3.Action
    Assert-Eq "3) Reason" "heartbeat_stale" $d3.Reason
    Assert-Eq "3) kill target count" 2 $d3.KillProcessIds.Count
    Assert-Eq "3) kill target 1" 4242 $d3.KillProcessIds[0]
    Assert-Eq "3) kill target 2" 4243 $d3.KillProcessIds[1]

    # 임계값과 정확히 같은 경우는 조치하지 않는다(경계값).
    $d3b = Get-WatchdogDecision -StaleThresholdSec 1800 -HeartbeatAgeSec 1800
    Assert-True "3b) boundary value -> no action" (-not $d3b.ShouldAct)

    # --- 시나리오 4: 재기동 지시 채널이 최우선 ----------------------------
    Write-Host ""
    Write-Host "--- Scenario 4: restart request wins ---"
    $req = [pscustomobject]@{ lssn = 99999; requestedAt = "2026-12-04T05:00:00Z"; requestedBy = "tester" }
    $d4 = Get-WatchdogDecision -StaleThresholdSec 1800 -HeartbeatAgeSec 10 -RestartRequest $req
    Assert-True "4) ShouldAct is true" $d4.ShouldAct
    Assert-Eq "4) Action" "restart_requested" $d4.Action
    Assert-Eq "4) Reason" "restart_request" $d4.Reason

    # --- 시나리오 5: 이미 처리한 지시는 반복 실행하지 않는다 --------------
    Write-Host ""
    Write-Host "--- Scenario 5: already applied request -> no action ---"
    $d5 = Get-WatchdogDecision -StaleThresholdSec 1800 -HeartbeatAgeSec 10 -RestartRequest $req `
        -LastAppliedRestartAt "2026-12-04T05:00:00Z"
    Assert-True "5) ShouldAct is false" (-not $d5.ShouldAct)
    Assert-Eq "5) Reason" "restart_request_already_applied" $d5.Reason

    # --- 시나리오 6: requestedAt 이 없는 지시는 무시한다 -------------------
    Write-Host ""
    Write-Host "--- Scenario 6: request without requestedAt is ignored ---"
    $badReq = [pscustomobject]@{ lssn = 99999; requestedBy = "tester" }
    $d6 = Get-WatchdogDecision -StaleThresholdSec 1800 -HeartbeatAgeSec 10 -RestartRequest $badReq
    Assert-True "6) ShouldAct is false" (-not $d6.ShouldAct)
    Assert-Eq "6) Reason" "alive" $d6.Reason

    # --- 시나리오 7: 프로세스 판별 -----------------------------------------
    Write-Host ""
    Write-Host "--- Scenario 7: agent process detection ---"
    Assert-True "7) giipAgent3.ps1 matched" (Test-GiipAgentCommandLine -CommandLine "powershell.exe -NoProfile -File C:\repo\giipAgent3.ps1")
    Assert-True "7) giipAgentWorker.ps1 matched" (Test-GiipAgentCommandLine -CommandLine "powershell.exe -File C:\repo\giipAgentWorker.ps1 -StepName CqeGet")
    Assert-True "7) launcher matched" (Test-GiipAgentCommandLine -CommandLine "powershell.exe -File C:\repo\giipAgent3-launcher.ps1")
    Assert-True "7) watchdog itself excluded" (-not (Test-GiipAgentCommandLine -CommandLine "powershell.exe -File C:\repo\giipWatchdog.ps1"))
    Assert-True "7) unrelated process not matched" (-not (Test-GiipAgentCommandLine -CommandLine "powershell.exe -File C:\other\script.ps1"))
    Assert-True "7) empty command line not matched" (-not (Test-GiipAgentCommandLine -CommandLine ""))
    # 실제 기동 형태(따옴표 경로)도 kill 대상이어야 한다.
    Assert-True "7) quoted path matched" (Test-GiipAgentCommandLine -CommandLine 'conhost.exe --headless powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\repo\giipAgent3-launcher.ps1"')
    Assert-True "7) worker with quoted path matched" (Test-GiipAgentCommandLine -CommandLine 'powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\repo\giipAgentWorker.ps1" -StepName "CqeGet"')
    # 이름만 mention 하는 프로세스는 kill 대상이 아니다(다른 세션을 함께 죽이지 않는다).
    Assert-True "7) name-only mention not matched (grep)" (-not (Test-GiipAgentCommandLine -CommandLine 'bash.exe -c "grep -n giipAgent3.ps1 C:\repo\lib\Kvs.ps1"'))
    Assert-True "7) name-only mention not matched (Get-Content)" (-not (Test-GiipAgentCommandLine -CommandLine 'powershell.exe -NoProfile -Command "Get-Content C:\repo\giipAgent3.ps1"'))
    Assert-True "7) editor mention not matched" (-not (Test-GiipAgentCommandLine -CommandLine 'Code.exe --goto C:\repo\giipAgent3.ps1'))
    # 확장자가 붙은 다른 파일은 대상이 아니다.
    Assert-True "7) similar file name not matched" (-not (Test-GiipAgentCommandLine -CommandLine "powershell.exe -File C:\repo\giipAgent3.ps1.bak"))

    # --- 시나리오 8: 하트비트 경과 시간 계산 -------------------------------
    Write-Host ""
    Write-Host "--- Scenario 8: heartbeat age ---"
    $age = Get-WatchdogHeartbeatAgeSec -LastPollAt (Get-Date).ToUniversalTime().AddMinutes(-10).ToString("yyyy-MM-ddTHH:mm:ssZ")
    Assert-True "8) age is about 600s" ($age -ge 590 -and $age -le 620)
    Assert-Eq "8) missing timestamp -> -1" (-1) (Get-WatchdogHeartbeatAgeSec -LastPollAt "")
    Assert-Eq "8) garbage timestamp -> -1" (-1) (Get-WatchdogHeartbeatAgeSec -LastPollAt "not-a-timestamp")

    # --- 시나리오 9: 멈춤 -> kill -> 재기동 -> 기록 ------------------------
    Write-Host ""
    Write-Host "--- Scenario 9: stalled agent is killed and restarted ---"
    $script:MockKillPids = @()
    $script:MockRestartCalls = @()
    $script:MockRecords = @()
    $script:MockRestartRequest = $null
    $script:MockProcesses = $procs
    Reset-WatchdogState
    Set-PollStateFile -LastPollAt (Get-Date).ToUniversalTime().AddMinutes(-60).ToString("yyyy-MM-ddTHH:mm:ssZ")
    $r9 = Invoke-GiipWatchdog -Config $cfg -AgentRoot $SandboxRepo
    Assert-Eq "9) Action" "kill_restart" $r9.Action
    Assert-Eq "9) Reason" "heartbeat_stale" $r9.Reason
    Assert-True "9) success" $r9.Success
    Assert-Eq "9) kill called with 2 pids" 2 $script:MockKillPids.Count
    Assert-Eq "9) restart called once" 1 $script:MockRestartCalls.Count
    Assert-Eq "9) record count" 1 $script:MockRecords.Count
    if ($script:MockRecords.Count -ge 1) {
        Assert-Eq "9) record action" "kill_restart" $script:MockRecords[0].Action
        Assert-Eq "9) record reason" "heartbeat_stale" $script:MockRecords[0].Reason
        Assert-Eq "9) record restart method" "scheduled_task" $script:MockRecords[0].RestartMethod
        Assert-True "9) record age > 0" ($script:MockRecords[0].AgeSec -gt 0)
        # kill 한 대상의 명령줄이 기록에 남는다(무엇을 죽였는지 나중에 확인 가능).
        Assert-Match "9) record killedTargets has pid" 'pid=4242' "$($script:MockRecords[0].KilledTargets)"
        Assert-Match "9) record killedTargets has command line" 'giipAgentWorker\.ps1' "$($script:MockRecords[0].KilledTargets)"
    }

    # --- 시나리오 10: 정상 -> 아무것도 하지 않는다 -------------------------
    Write-Host ""
    Write-Host "--- Scenario 10: healthy agent -> no action, no record ---"
    $script:MockKillPids = @()
    $script:MockRestartCalls = @()
    $script:MockRecords = @()
    $script:MockProcesses = $procs
    Set-PollStateFile -LastPollAt (Get-Date).ToUniversalTime().AddMinutes(-1).ToString("yyyy-MM-ddTHH:mm:ssZ")
    $r10 = Invoke-GiipWatchdog -Config $cfg -AgentRoot $SandboxRepo
    Assert-Eq "10) Action" "none" $r10.Action
    Assert-Eq "10) Reason" "alive" $r10.Reason
    Assert-Eq "10) kill not called" 0 $script:MockKillPids.Count
    Assert-Eq "10) restart not called" 0 $script:MockRestartCalls.Count
    Assert-Eq "10) no record written" 0 $script:MockRecords.Count

    # --- 시나리오 11: 재기동 지시 처리 ------------------------------------
    Write-Host ""
    Write-Host "--- Scenario 11: restart request is applied and remembered ---"
    $script:MockKillPids = @()
    $script:MockRestartCalls = @()
    $script:MockRecords = @()
    $script:MockProcesses = $procs
    Reset-WatchdogState
    $script:MockRestartRequest = [pscustomobject]@{
        lssn = 99999; requestedAt = "2026-12-04T05:00:00Z"; requestedBy = "tester"; reason = "manual"
    }
    $r11 = Invoke-GiipWatchdog -Config $cfg -AgentRoot $SandboxRepo
    Assert-Eq "11) Action" "restart_requested" $r11.Action
    Assert-Eq "11) Reason" "restart_request" $r11.Reason
    Assert-Eq "11) restart called once" 1 $script:MockRestartCalls.Count
    $wstate = Get-WatchdogStateFile
    if ($wstate) {
        Assert-Eq "11) lastAppliedRestartAt persisted" "2026-12-04T05:00:00Z" $wstate.lastAppliedRestartAt
    } else {
        Assert-True "11) watchdog state file exists" $false
    }

    # 같은 지시는 두 번째 실행에서 반복되지 않는다.
    $script:MockRestartCalls = @()
    $r11b = Invoke-GiipWatchdog -Config $cfg -AgentRoot $SandboxRepo
    Assert-Eq "11b) restart not called again" 0 $script:MockRestartCalls.Count
    Assert-Eq "11b) Reason" "restart_request_already_applied" $r11b.Reason
    $script:MockRestartRequest = $null

    # --- 시나리오 12: Dry run ----------------------------------------------
    Write-Host ""
    Write-Host "--- Scenario 12: dry run performs no action ---"
    $script:MockKillPids = @()
    $script:MockRestartCalls = @()
    $script:MockRecords = @()
    Set-PollStateFile -LastPollAt (Get-Date).ToUniversalTime().AddMinutes(-60).ToString("yyyy-MM-ddTHH:mm:ssZ")
    $r12 = Invoke-GiipWatchdog -Config $cfg -AgentRoot $SandboxRepo -DryRun $true
    Assert-Eq "12) kill not called" 0 $script:MockKillPids.Count
    Assert-Eq "12) restart not called" 0 $script:MockRestartCalls.Count
    Assert-Eq "12) record count" 0 $script:MockRecords.Count
    Assert-Eq "12) Action still reported" "kill_restart" $r12.Action

    # --- 시나리오 13: 워치독 기록 payload 형식 -----------------------------
    Write-Host ""
    Write-Host "--- Scenario 13: watchdog record payload ---"
    # 앞 시나리오에서 쓴 스텁들이 제품 함수를 가리고 있으므로 **라이브러리를
    # 다시 읽어** 제품 함수(Save-WatchdogRecord / Invoke-GiipAgentKill /
    # Invoke-GiipAgentRestart)로 되돌린다. 그 다음 KVS 쓰기만 스텁으로 교체한다.
    . (Join-Path $SandboxRepo "lib/Watchdog.ps1")
    $script:MockKvsPayload = $null
    function Invoke-GiipKvsPut {
        param($Config, $Type, $Key, $Factor, $Value)
        $script:MockKvsPayload = [pscustomobject]@{ Type = $Type; Key = $Key; Factor = $Factor; Value = $Value }
        return @{ RstVal = "200"; RstMsg = "Success" }
    }
    $ok13 = Save-WatchdogRecord -Config $cfg -Action "kill_restart" -Reason "heartbeat_stale" `
        -Detail "age 2400s" -LastPollAt "2026-12-04T04:00:00Z" -AgeSec 2400 `
        -KilledPids "4242,4243" -RestartMethod "scheduled_task" -Success $true `
        -KilledTargets "pid=4242 name=powershell.exe cmdline=powershell.exe -File C:\x\giipAgent3.ps1"
    Assert-True "13) record saved" $ok13
    if ($script:MockKvsPayload) {
        Assert-Eq "13) kType" "lssn" $script:MockKvsPayload.Type
        Assert-Eq "13) kKey" "99999" $script:MockKvsPayload.Key
        Assert-Eq "13) kFactor" "cqe_watchdog" $script:MockKvsPayload.Factor
        $v = $script:MockKvsPayload.Value
        Assert-Eq "13) action" "kill_restart" $v.action
        Assert-Eq "13) reason" "heartbeat_stale" $v.reason
        Assert-Eq "13) ageSec" 2400 $v.ageSec
        Assert-Eq "13) killedPids" "4242,4243" $v.killedPids
        Assert-Eq "13) restartMethod" "scheduled_task" $v.restartMethod
        Assert-Eq "13) success" $true $v.success
        Assert-Match "13) killedTargets recorded" 'pid=4242' "$($v.killedTargets)"
        Assert-Match "13) ts is UTC ISO-8601" '\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z' "$($v.ts)"
        Assert-True "13) no secret in value" (-not ("$($script:MockKvsPayload.Value | ConvertTo-Json -Compress -Depth 5)" -match 'sk-not-a-real-secret'))
    } else {
        Assert-True "13) KVS payload captured" $false
    }

    # --- 시나리오 14: kill 은 예외를 던지지 않고 자기 자신은 건드리지 않는다
    Write-Host ""
    Write-Host "--- Scenario 14: kill never throws and skips itself ---"
    $threw = $false
    $killed = @()
    try {
        $killed = @(Invoke-GiipAgentKill -ProcessIds @($PID, 999999))
    } catch {
        $threw = $true
        Write-Host "UNEXPECTED THROW: $_"
    }
    Assert-True "14) kill did not throw" (-not $threw)
    Assert-True "14) self pid not killed" (-not ($killed -contains $PID))

    # --- 시나리오 15: 재기동 폴백 (같은 conhost 패턴) ----------------------
    Write-Host ""
    Write-Host "--- Scenario 15: restart falls back to the same launch pattern ---"
    # Start-ScheduledTask / Start-Process 를 스텁으로 교체해 **호출 형태**를
    # 확인한다(AGENTS.md 2번 "진입점과 창 숨김 방식은 고정").
    $script:MockStartTaskError = "not registered"
    $script:MockStartProcessArgs = $null
    function Start-ScheduledTask {
        param([string]$TaskName)
        throw $script:MockStartTaskError
    }
    function Start-Process {
        param([string]$FilePath, $ArgumentList, [string]$WorkingDirectory)
        $script:MockStartProcessArgs = [pscustomobject]@{ FilePath = $FilePath; ArgumentList = $ArgumentList }
        return @{ Id = 1 }
    }
    $r15 = Invoke-GiipAgentRestart -AgentRoot $SandboxRepo
    Assert-Eq "15) method" "direct_launch" $r15.Method
    Assert-True "15) success" $r15.Success
    if ($script:MockStartProcessArgs) {
        Assert-Eq "15) launched via conhost.exe" "conhost.exe" $script:MockStartProcessArgs.FilePath
        $argText = ($script:MockStartProcessArgs.ArgumentList -join " ")
        # 실행 파일(conhost.exe)과 인자(--headless ...)는 따로 전달된다.
        Assert-Eq "15) first argument is --headless" "--headless" "$($script:MockStartProcessArgs.ArgumentList[0])"
        Assert-Match "15) conhost --headless" "conhost\.exe" "$($script:MockStartProcessArgs.FilePath)"
        Assert-Match "15) powershell.exe" "powershell\.exe" $argText
        Assert-Match "15) ExecutionPolicy Bypass" "ExecutionPolicy Bypass" $argText
        Assert-Match "15) launcher path" "giipAgent3-launcher\.ps1" $argText
        Assert-True "15) no vbs wrapper" (-not ($argText -match "wscript|cscript|\.vbs"))
        Assert-True "15) no EncodedCommand" (-not ($argText -match "EncodedCommand"))
        Assert-True "15) no WindowStyle Hidden" (-not ($argText -match "WindowStyle"))
    } else {
        Assert-True "15) direct launch recorded" $false
    }

    # 스케줄러 작업이 정상 호출되면 폴백을 쓰지 않는다.
    $script:MockStartTaskError = ""
    function Start-ScheduledTask {
        param([string]$TaskName)
        if ($script:MockStartTaskError) { throw $script:MockStartTaskError }
        return @{ TaskName = $TaskName }
    }
    $script:MockStartProcessArgs = $null
    $r15b = Invoke-GiipAgentRestart -AgentRoot $SandboxRepo
    Assert-Eq "15b) method" "scheduled_task" $r15b.Method
    Assert-True "15b) direct launch not used" ($null -eq $script:MockStartProcessArgs)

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
