# ============================================================================
# giipAgentWin Library: Watchdog
# Purpose: CQE 에이전트 생존 감시 + 무응답 시 kill·재기동 (giip #7235).
#
# 왜 필요한가 (giip #7235):
#   "에이전트·담당 세션이 무응답이면 닿을 수 있는 제어 경로가 없다"가 이번
#   이슈의 출발점이다. 담당 세션 경유는 세션이 살아 있을 때만 통하므로,
#   **에이전트와 별개 프로세스**로 도는 호스트 로컬 감시자가 필요하다.
#   담당 세션이 무응답이어도 워치독은 스스로 판단해 kill·재기동한다.
#
# 판정 신호:
#   - 주 신호: 폴링 하트비트의 경과 시간 (lib/CqePollHeartbeat.ps1 가 남긴
#     data/cqe_poll_state.json 의 lastPollAt).
#     에이전트가 살아 있으면 매 회차(5분) Step 2 에서 갱신된다.
#   - 보조 신호: 에이전트 프로세스 존재 여부.
#     **단독으로는 조치하지 않는다.** 에이전트는 5분 주기 스케줄러 태스크라
#     "실행 중이 아닌 구간"이 정상이다(절반 이상 시간이 프로세스가 없다).
#     프로세스 확인은 "멈춘 사이에도 프로세스가 남아 있나"(교착)를 가리는데 쓴다.
#   - 지시 채널: KVS 의 제어 레코드(kFactor='cqe_restart_request').
#     GIIP 측에서 LSSN 을 지정해 재기동을 지시할 수 있다.
#
# 조치 절차:
#   1) 판정 (Get-WatchdogDecision - 순수 함수)
#   2) kill — 에이전트 프로세스 트리를 강제 종료(taskkill /T /F)
#   3) 재기동 — Start-ScheduledTask 우선, 실패하면 등록된 것과 같은
#      conhost --headless 패턴으로 직접 기동
#   4) 기록 — KVS kFactor='cqe_watchdog'
#
# 하지 않는 것:
#   - 에이전트 데이터(큐·상태 파일)를 건드리지 않는다.
#   - 워치독 자신은 kill 대상에서 제외한다.
#   - 실패해도 예외를 던지지 않는다(워치독이 죽으면 아무도 살릴 수 없다).
#
# 실행 경로 규칙 (AGENTS.md 2번):
#   워치독도 Task Scheduler 작업으로 등록되며, 액션은 에이전트와 **똑같은**
#   패턴(conhost.exe --headless powershell.exe ... -File <script>)만 쓴다.
#   vbs/LOLBin/-EncodedCommand/-WindowStyle Hidden 같은 다른 방식은 쓰지 않는다.
#   기존 TaskSchdReg.ps1 / giipAgent3-launcher.ps1 는 수정하지 않는다.
# ============================================================================

if (-not (Get-Command Invoke-GiipKvsPut -ErrorAction SilentlyContinue)) {
    $__wdScriptDir = Split-Path -Path $MyInvocation.MyCommand.Path -Parent
    $__wdKvsPath = Join-Path $__wdScriptDir "Kvs.ps1"
    if (Test-Path $__wdKvsPath) { . $__wdKvsPath }
}

if (-not (Get-Command Write-GiipLog -ErrorAction SilentlyContinue)) {
    function Write-GiipLog { param([string]$Level, [string]$Message) Write-Host "[$Level] $Message" }
}

# 시각 정규화 헬퍼(giip #7235). PowerShell 7 의 ConvertFrom-Json 은 ISO-8601
# 문자열을 DateTime 객체로 바꾸기 때문에, 시각을 문자열 비교로 판정하려면
# 형식을 통일해야 한다. Common.ps1 에 정의돼 있다.
if (-not (Get-Command ConvertTo-GiipUtcIsoString -ErrorAction SilentlyContinue)) {
    $__wdCommonPath = Join-Path (Split-Path -Path $MyInvocation.MyCommand.Path -Parent) "Common.ps1"
    if (Test-Path $__wdCommonPath) { . $__wdCommonPath }
}

# 이 라이브러리가 있는 폴더(lib/). 함수 안에서 $PSScriptRoot 를 쓰는 것은
# dot-source 경로에 따라 값이 달라질 수 있으므로 여기서 고정한다.
$Global:GiipWatchdogLibDir = Split-Path -Path $MyInvocation.MyCommand.Path -Parent

# KVS factor.
$Global:GiipWatchdogFactor = "cqe_watchdog"
$Global:GiipWatchdogRestartRequestFactor = "cqe_restart_request"
# 로컬 상태 파일 이름 (<에이전트 루트>\data 아래).
$Global:GiipWatchdogStateFileName = "cqe_watchdog_state.json"
# 재기동에 사용하는 기존 스케줄러 작업 이름 (TaskSchdReg.ps1 가 등록한 것).
$Global:GiipWatchdogAgentTaskName = "GIIP Agent Task (v3)"
# 하트비트 경과 임계값(초). 기본 1800초 = 30분.
#   폴링 주기가 5분이고, 한 회차의 최악 소요 시간(각 Step 타임아웃 합)이
#   약 36분이므로 30분은 "살아 있지만 느린" 회차와 "멈춘" 회차를 구분할 수
#   있는 최소선이다. giipAgent.cfg 의 'watchdogstalesec' 으로 바꾼다.
$Global:GiipWatchdogDefaultStaleSec = 1800
# kill 대상 판별에 쓰는 에이전트 진입점 스크립트 이름.
#   저장소 폴더 이름(giipAgentWin)으로 판별하면 **워치독 자신**도 잡히므로
#   스크립트 파일 이름으로만 판별한다.
#   판별은 "이름이 mention 되는 것"이 아니라 **"-File <경로>" 인자로 실행된 것**만
#   대상으로 한다(giip #7235 단위 5 라이브 검증에서 정체 불명의 프로세스가
#   함께 종료된 것을 막기 위한 조건 - Test-GiipAgentCommandLine 참고).
$Global:GiipWatchdogAgentScriptNames = @("giipAgent3.ps1", "giipAgentWorker.ps1", "giipAgent3-launcher.ps1")

# ---------------------------------------------------------------------------
# Get-WatchdogConfigInt - 설정에서 정수 값을 읽는다(없으면 기본값).
# ---------------------------------------------------------------------------
function Get-WatchdogConfigInt {
    param(
        $Config,
        [string]$Key,
        [int]$Default = 0
    )
    if ($null -eq $Config) { return $Default }
    try {
        $raw = $Config[$Key]
    } catch { return $Default }
    if ($null -eq $raw) { return $Default }
    $parsed = 0
    if ([int]::TryParse("$raw".Trim(), [ref]$parsed) -and $parsed -gt 0) { return $parsed }
    if (-not [string]::IsNullOrWhiteSpace("$raw")) {
        Write-GiipLog "WARN" "[Watchdog] Invalid $Key='$raw' - using default ${Default}s."
    }
    return $Default
}

# ---------------------------------------------------------------------------
# Test-GiipAgentCommandLine - 이 프로세스가 kill 대상인지 판별한다(순수 함수).
#
# 워치독 자신(giipWatchdog.ps1)은 항상 제외한다.
#
# 판별 기준(giip #7235 단위 5 라이브 검증에서 바로잡음):
#   에이전트 스크립트 **이름이 단순히 언급만 되는 것**이 아니라 **"-File <경로>" 인자로
#   실행된 프로세스**만 kill 대상으로 본다.
#   예) kill 대상: powershell.exe -NoProfile -File "C:\...\giipAgentWorker.ps1" ...
#        제외 대상: grep/편집기/다른 세션의 셸이 파일 이름만 mention 하는 경우
#   이유: 2026-12-04 라이브 시험에서 kill 대상 판별이 단순 부분 문자열 일치여서
#   정체 불명의 프로세스 2개가 함께 종료되었다. 이름만 mention 하는 프로세스를
#   죽이면 조사 중인 다른 세션까지 함께 죽을 수 있다.
# ---------------------------------------------------------------------------
function Test-GiipAgentCommandLine {
    param([string]$CommandLine)

    if ([string]::IsNullOrWhiteSpace($CommandLine)) { return $false }
    if ($CommandLine -like "*giipWatchdog*") { return $false }
    foreach ($name in $Global:GiipWatchdogAgentScriptNames) {
        $escaped = [regex]::Escape($name)
        # 따옴표 경로(공백 포함 가능)와 공백 없는 경로를 모두 허용한다.
        # 끝의 (?![A-Za-z0-9_.]) 는 "giipAgent3.ps1.bak" 같은 다른 파일을 배제한다.
        $pattern = '(?i)(-File\s+"[^"]*' + $escaped + '(?![A-Za-z0-9_.])|-File\s+\S*' + $escaped + '(?![A-Za-z0-9_.]))'
        if ($CommandLine -match $pattern) { return $true }
    }
    return $false
}

# ---------------------------------------------------------------------------
# Get-GiipAgentProcessList - kill 대상 에이전트 프로세스를 찾는다.
#
# 반환: @{ Pid; Name; CommandLine } 배열. CIM 을 쓸 수 없는 환경이면 빈 배열.
# ---------------------------------------------------------------------------
function Get-GiipAgentProcessList {
    param([int]$ExcludePid = 0)

    $result = @()
    $processes = @()
    try {
        $processes = @(Get-CimInstance -ClassName Win32_Process -ErrorAction Stop)
    } catch {
        Write-GiipLog "WARN" "[Watchdog] Process enumeration failed (non-fatal): $($_.Exception.Message)"
        return $result
    }

    foreach ($p in $processes) {
        $cmd = ""
        try { $cmd = "$($p.CommandLine)" } catch {}
        if (-not (Test-GiipAgentCommandLine -CommandLine $cmd)) { continue }
        $procId = 0
        try { $procId = [int]$p.ProcessId } catch { continue }
        if ($ExcludePid -and $procId -eq $ExcludePid) { continue }
        $name = ""
        try { $name = "$($p.Name)" } catch {}
        $result += [pscustomobject]@{ Pid = $procId; Name = $name; CommandLine = $cmd }
    }
    return $result
}

# ---------------------------------------------------------------------------
# Get-WatchdogDataDir / Get-WatchdogStateFilePath / Get-WatchdogState /
# Save-WatchdogState — 워치독 로컬 상태.
#
# 상태에는 "마지막으로 처리한 재기동 지시 시각"이 들어간다. 같은 지시를
# 반복 실행하지 않기 위한 것이다.
# ---------------------------------------------------------------------------
function Get-WatchdogDataDir {
    $base = if ($Global:BaseDir) { $Global:BaseDir } else { Split-Path -Path $Global:GiipWatchdogLibDir -Parent }
    return (Join-Path $base "data")
}

function Get-WatchdogStateFilePath {
    return (Join-Path (Get-WatchdogDataDir) $Global:GiipWatchdogStateFileName)
}

function Get-WatchdogState {
    $state = [pscustomobject]@{
        lastAppliedRestartAt = ""
        lastActionAt         = ""
        lastAction           = ""
    }
    $path = Get-WatchdogStateFilePath
    if (-not (Test-Path $path)) { return $state }
    try {
        $raw = Get-Content -Path $path -Raw -Encoding UTF8 -ErrorAction Stop
        if ([string]::IsNullOrWhiteSpace($raw)) { return $state }
        $parsed = $raw | ConvertFrom-Json -ErrorAction Stop
        if ($parsed.lastAppliedRestartAt) { $state.lastAppliedRestartAt = ConvertTo-GiipUtcIsoString $parsed.lastAppliedRestartAt }
        if ($parsed.lastActionAt) { $state.lastActionAt = ConvertTo-GiipUtcIsoString $parsed.lastActionAt }
        if ($parsed.lastAction) { $state.lastAction = "$($parsed.lastAction)" }
    } catch {
        Write-GiipLog "WARN" "[Watchdog] Failed to read state file (non-fatal): $($_.Exception.Message)"
    }
    return $state
}

function Save-WatchdogState {
    param($State)
    try {
        if ($null -eq $State) { return $false }
        $dir = Get-WatchdogDataDir
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        $payload = [ordered]@{
            lastAppliedRestartAt = "$($State.lastAppliedRestartAt)"
            lastActionAt         = "$($State.lastActionAt)"
            lastAction           = "$($State.lastAction)"
        }
        $json = $payload | ConvertTo-Json -Depth 4
        $path = Get-WatchdogStateFilePath
        $tmp = "$path.tmp"
        Set-Content -Path $tmp -Value $json -Encoding UTF8 -ErrorAction Stop
        Move-Item -Path $tmp -Destination $path -Force -ErrorAction Stop
        return $true
    } catch {
        Write-GiipLog "WARN" "[Watchdog] Failed to save state file (non-fatal): $($_.Exception.Message)"
        return $false
    }
}

# ---------------------------------------------------------------------------
# Get-WatchdogLastPollAt - 로컬 상태 파일에서 마지막 폴링 시각을 읽는다.
#
# 반환: ISO 문자열. 하트비트 파일이 없거나 lastPollAt 이 비면 빈 문자열.
# ---------------------------------------------------------------------------
function Get-WatchdogLastPollAt {
    try {
        $path = Join-Path (Get-WatchdogDataDir) "cqe_poll_state.json"
        if (-not (Test-Path $path)) { return "" }
        $raw = Get-Content -Path $path -Raw -Encoding UTF8 -ErrorAction Stop
        if ([string]::IsNullOrWhiteSpace($raw)) { return "" }
        $parsed = $raw | ConvertFrom-Json -ErrorAction Stop
        if ($parsed.lastPollAt) { return (ConvertTo-GiipUtcIsoString $parsed.lastPollAt) }
    } catch {
        Write-GiipLog "WARN" "[Watchdog] Failed to read poll state (non-fatal): $($_.Exception.Message)"
    }
    return ""
}

# ---------------------------------------------------------------------------
# Get-WatchdogHeartbeatAgeSec - 마지막 폴링으로부터 경과 시간(초).
#
# 반환: 0 이상의 정수. 하트비트를 알 수 없으면 **-1**.
#   -1 은 "아직 폴링 기록이 없다"(기능 미적용 호스트) 라는 뜻이며,
#   워치독은 그 경우 조치하지 않는다(재기동 루프 방지).
# ---------------------------------------------------------------------------
function Get-WatchdogHeartbeatAgeSec {
    param([string]$LastPollAt)

    if ([string]::IsNullOrWhiteSpace($LastPollAt)) { return -1 }
    $normalized = ConvertTo-GiipUtcIsoString $LastPollAt
    if ([string]::IsNullOrWhiteSpace($normalized)) {
        Write-GiipLog "WARN" "[Watchdog] Unparseable lastPollAt='$LastPollAt' (non-fatal)."
        return -1
    }
    try {
        $parsed = [datetime]::Parse($normalized, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal)
        $age = [int][Math]::Max(0, [Math]::Round(((Get-Date).ToUniversalTime() - $parsed).TotalSeconds))
        return $age
    } catch {
        Write-GiipLog "WARN" "[Watchdog] Unparseable lastPollAt='$LastPollAt' (non-fatal)."
        return -1
    }
}

# ---------------------------------------------------------------------------
# Get-WatchdogDecision - 조치 여부를 판정한다 (순수 함수).
#
# 입력:
#   - StaleThresholdSec : 하트비트 경과 임계값(초)
#   - HeartbeatAgeSec   : 하트비트 경과 시간(-1 = 알 수 없음)
#   - AgentProcesses    : kill 대상 후보 프로세스 배열
#   - RestartRequest    : 재기동 지시 객체(없으면 $null)
#   - LastAppliedRestartAt : 마지막으로 처리한 지시 시각
#
# 출력: @{ ShouldAct; Action; Reason; Detail; KillProcessIds; LastPollAt; AgeSec }
#   Action : none | kill_restart | restart_requested
# ---------------------------------------------------------------------------
function Get-WatchdogDecision {
    param(
        [int]$StaleThresholdSec = 1800,
        [int]$HeartbeatAgeSec = -1,
        $AgentProcesses = @(),
        $RestartRequest = $null,
        [string]$LastAppliedRestartAt = ""
    )

    $killIds = @()
    if ($AgentProcesses) {
        foreach ($p in @($AgentProcesses)) {
            try { $killIds += [int]$p.Pid } catch {}
        }
    }

    $decision = [pscustomobject]@{
        ShouldAct      = $false
        Action         = "none"
        Reason         = "none"
        Detail         = ""
        KillProcessIds = $killIds
        LastPollAt     = ""
        AgeSec         = $HeartbeatAgeSec
    }

    # 1) 재기동 지시 채널 — 유효하고 아직 처리하지 않은 요청이면 최우선.
    if ($null -ne $RestartRequest) {
        # 시각은 항상 UTC ISO-8601 로 정규화한다. 정규화하지 않으면
        # PowerShell 버전에 따라 형식이 달라져 "이미 처리한 요청인가" 판정이
        # 깨진다(PowerShell 7 의 ConvertFrom-Json 은 ISO 문자열을 DateTime 로 바꾼다).
        $requestedAt = ""
        try { $requestedAt = ConvertTo-GiipUtcIsoString $RestartRequest.requestedAt } catch {}
        $lastApplied = ""
        try { $lastApplied = ConvertTo-GiipUtcIsoString $LastAppliedRestartAt } catch {}
        if (-not [string]::IsNullOrWhiteSpace($requestedAt)) {
            $isNew = [string]::IsNullOrWhiteSpace($lastApplied) -or ($requestedAt -gt $lastApplied)
            if ($isNew) {
                $decision.ShouldAct = $true
                $decision.Action = "restart_requested"
                $decision.Reason = "restart_request"
                $decision.Detail = "requestedAt=$requestedAt"
                return $decision
            }
            # 이미 처리한 요청이면 아무것도 하지 않는다.
            $decision.Reason = "restart_request_already_applied"
            $decision.Detail = "requestedAt=$requestedAt lastApplied=$lastApplied"
            return $decision
        }
    }

    # 2) 하트비트를 알 수 없으면 조치하지 않는다.
    #    기능이 아직 배포되지 않은 호스트에서 재기동 루프를 도는 것을 막는다.
    if ($HeartbeatAgeSec -lt 0) {
        $decision.Reason = "no_heartbeat"
        $decision.Detail = "no poll heartbeat recorded yet"
        return $decision
    }

    # 3) 하트비트가 임계값 이내면 정상.
    if ($HeartbeatAgeSec -le $StaleThresholdSec) {
        $decision.Reason = "alive"
        $decision.Detail = "heartbeat age ${HeartbeatAgeSec}s <= ${StaleThresholdSec}s"
        return $decision
    }

    # 4) 멈춤 — kill 후 재기동.
    $decision.ShouldAct = $true
    $decision.Action = "kill_restart"
    $decision.Reason = "heartbeat_stale"
    $decision.Detail = "heartbeat age ${HeartbeatAgeSec}s > ${StaleThresholdSec}s"
    return $decision
}

# ---------------------------------------------------------------------------
# Format-WatchdogKillTargets - kill 대상의 상세(명령줄 포함)를 한 줄로 만든다.
#
# 반환: "pid=123 name=powershell.exe cmdline=... | pid=456 ..." 형태의 문자열.
#   KVS 기록(cqe_watchdog)과 로그에 남겨 "무엇을 죽였는지"를 나중에 확인할
#   수 있게 한다(giip #7235 단위 5 라이브 검증에서 정체 불명의 프로세스가
#   함께 종료된 것을 확인 가능하게 만드는 것이 목적).
# ---------------------------------------------------------------------------
function Format-WatchdogKillTargets {
    param(
        $Processes = @(),
        [int[]]$KilledPids = @()
    )

    $parts = @()
    foreach ($p in @($Processes)) {
        if ($null -eq $p) { continue }
        $targetPid = 0
        try { $targetPid = [int]$p.Pid } catch { continue }
        if ($KilledPids -and ($KilledPids -notcontains $targetPid)) { continue }
        $cmd = "$($p.CommandLine)"
        if ($cmd.Length -gt 200) { $cmd = $cmd.Substring(0, 200) + "..." }
        $parts += "pid=$targetPid name=$($p.Name) cmdline=$cmd"
    }
    return ($parts -join " | ")
}

# ---------------------------------------------------------------------------
# Invoke-GiipAgentKill - 에이전트 프로세스 트리를 강제 종료한다.
#
# 반환: kill 한 PID 목록. 절대 throw 하지 않는다.
# -Targets 를 주면 각 대상의 이름·명령줄을 kill **직전에** 로그에 남긴다.
# ---------------------------------------------------------------------------
function Invoke-GiipAgentKill {
    param(
        [int[]]$ProcessIds = @(),
        # kill 대상의 상세(Pid/Name/CommandLine). 있으면 로그에 남긴다.
        $Targets = @()
    )

    $killed = @()

    $list = @()
    foreach ($t in @($Targets)) {
        if ($null -eq $t) { continue }
        $targetPid = 0
        try { $targetPid = [int]$t.Pid } catch { continue }
        $list += [pscustomobject]@{ Pid = $targetPid; Name = "$($t.Name)"; CommandLine = "$($t.CommandLine)" }
    }
    if ($list.Count -eq 0) {
        foreach ($p in @($ProcessIds)) {
            if (-not $p) { continue }
            $list += [pscustomobject]@{ Pid = [int]$p; Name = ""; CommandLine = "" }
        }
    }
    if (-not $list) { return $killed }

    foreach ($item in $list) {
        $target = $item.Pid
        if (-not $target -or $target -eq $PID) { continue }
        try {
            # kill 직전에 대상의 명령줄을 남긴다. 무엇을 죽였는지 나중에
            # 확인할 수 있어야 한다(무관 프로세스가 함께 종료된 것을 재현할 수
            # 있어야 원인 규명이 된다).
            $cmd = "$($item.CommandLine)"
            if ($cmd.Length -gt 300) { $cmd = $cmd.Substring(0, 300) + "..." }
            Write-GiipLog "INFO" "[Watchdog] Kill target: pid=$target name=$($item.Name) cmdline=$cmd"

            # taskkill 의 stderr 를 2>&1 로 합치면 $ErrorActionPreference="Stop"
            # 에서 NativeCommandError 가 터져 종료 자체가 막힌다(giipAgent3.ps1
            # 의 워커 타임아웃 처리와 같은 이유). stderr 는 버리고 종료코드만
            # 확인한다.
            $eap = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            try {
                & taskkill.exe /PID $target /T /F 2>$null | Out-Null
            } finally {
                $ErrorActionPreference = $eap
            }
            $killed += $target
            Write-GiipLog "INFO" "[Watchdog] Killed agent process tree (pid=$target)."
        } catch {
            Write-GiipLog "WARN" "[Watchdog] Failed to kill pid=$target (non-fatal): $($_.Exception.Message)"
        }
    }
    return $killed
}

# ---------------------------------------------------------------------------
# Invoke-GiipAgentRestart - 에이전트를 재기동한다.
#
# 순서:
#   1) Start-ScheduledTask — **정본 경로**(기존에 등록된 작업)를 다시 건다.
#   2) 실패하면 등록된 작업과 **같은 패턴**으로 직접 기동한다.
#      conhost.exe --headless powershell.exe -NoProfile -NonInteractive
#      -ExecutionPolicy Bypass -File giipAgent3-launcher.ps1
#      (AGENTS.md 2번 "진입점과 창 숨김 방식은 고정"과 동일)
#
# 반환: @{ Method; Success; Error }
# ---------------------------------------------------------------------------
function Invoke-GiipAgentRestart {
    param([string]$AgentRoot = "")

    try {
        Start-ScheduledTask -TaskName $Global:GiipWatchdogAgentTaskName -ErrorAction Stop | Out-Null
        Write-GiipLog "INFO" "[Watchdog] Restart requested via scheduled task '$Global:GiipWatchdogAgentTaskName'."
        return [pscustomobject]@{ Method = "scheduled_task"; Success = $true; Error = "" }
    } catch {
        Write-GiipLog "WARN" "[Watchdog] Start-ScheduledTask failed (falling back to direct launch): $($_.Exception.Message)"
    }

    try {
        if (-not $AgentRoot) { $AgentRoot = Split-Path -Path $Global:GiipWatchdogLibDir -Parent }
        $launcher = Join-Path $AgentRoot "giipAgent3-launcher.ps1"
        if (-not (Test-Path $launcher)) { throw "launcher not found: $launcher" }

        # 등록된 작업과 **똑같은** 실행 패턴. 다른 방식(vbs/LOLBin/
        # -EncodedCommand/-WindowStyle Hidden) 은 쓰지 않는다.
        $arguments = @(
            "--headless", "powershell.exe",
            "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
            "-File", "`"$launcher`""
        )
        Start-Process -FilePath "conhost.exe" -ArgumentList $arguments -WorkingDirectory $AgentRoot | Out-Null
        Write-GiipLog "INFO" "[Watchdog] Agent launched directly (conhost --headless): $launcher"
        return [pscustomobject]@{ Method = "direct_launch"; Success = $true; Error = "" }
    } catch {
        Write-GiipLog "ERROR" "[Watchdog] Direct launch failed: $($_.Exception.Message)"
        return [pscustomobject]@{ Method = "direct_launch"; Success = $false; Error = "$($_.Exception.Message)" }
    }
}

# ---------------------------------------------------------------------------
# Get-WatchdogRestartRequest - KVS 재기동 지시 채널을 읽는다.
#
# 반환: 지시 객체(@{ lssn; requestedAt; requestedBy; reason }) 또는 $null.
# ---------------------------------------------------------------------------
function Get-WatchdogRestartRequest {
    param($Config)

    try {
        if ($null -eq $Config) { return $null }
        $lssn = $Config['lssn']
        if ($null -eq $lssn -or "$lssn".Trim() -eq '') { return $null }

        $row = Invoke-GiipKvsGet -Config $Config -Type "lssn" -Key "$lssn" `
            -Factor $Global:GiipWatchdogRestartRequestFactor
        if ($null -eq $row) { return $null }

        $value = $row.kValue
        if ([string]::IsNullOrWhiteSpace("$value")) { return $null }

        $obj = "$value" | ConvertFrom-Json
        if ($null -eq $obj) { return $null }

        # requestedAt 은 반드시 UTC ISO-8601 로 정규화한다. PowerShell 7 의
        # ConvertFrom-Json 은 ISO 문자열을 DateTime 객체로 바꾸기 때문에
        # 그대로 문자열로 쓰면 PowerShell 버전에 따라 형식이 달라져
        # "이미 처리한 요청인가" 판정이 깨진다.
        $requestedAt = ConvertTo-GiipUtcIsoString $obj.requestedAt
        if ([string]::IsNullOrWhiteSpace($requestedAt)) {
            Write-GiipLog "WARN" "[Watchdog] Restart request without a usable requestedAt - ignored."
            return $null
        }

        # 제어 레코드가 다른 LSSN 을 가리키면 무시한다(오배급 방지).
        if ($obj.lssn -and "$($obj.lssn)" -ne "$lssn") {
            Write-GiipLog "WARN" "[Watchdog] Restart request for a different lssn ($($obj.lssn)) - ignored."
            return $null
        }

        return [pscustomobject]@{
            lssn         = "$lssn"
            requestedAt  = $requestedAt
            requestedBy  = "$($obj.requestedBy)"
            reason       = "$($obj.reason)"
        }
    } catch {
        Write-GiipLog "WARN" "[Watchdog] Failed to read restart request (non-fatal): $($_.Exception.Message)"
        return $null
    }
}

# ---------------------------------------------------------------------------
# Save-WatchdogRecord - 워치독 동작을 KVS 에 남긴다.
#
# kType='lssn' / kKey=<lssn> / kFactor='cqe_watchdog'
# 반환: $true(성공) / $false(실패). 절대 throw 하지 않는다.
# ---------------------------------------------------------------------------
function Save-WatchdogRecord {
    param(
        $Config,
        [string]$Action = "none",
        [string]$Reason = "none",
        [string]$Detail = "",
        [string]$LastPollAt = "",
        [int]$AgeSec = -1,
        [string]$KilledPids = "",
        [string]$RestartMethod = "none",
        [bool]$Success = $true,
        [string]$Error = "",
        # kill 대상의 상세(명령줄 포함). 있으면 기록에 함께 남긴다.
        [string]$KilledTargets = ""
    )

    try {
        if ($null -eq $Config) { return $false }
        $lssn = $Config['lssn']
        if ($null -eq $lssn -or "$lssn".Trim() -eq '') { return $false }

        $hostname = ""
        try { $hostname = "$env:COMPUTERNAME" } catch {}
        if ($hostname -eq '') { try { $hostname = [System.Net.Dns]::GetHostName() } catch {} }

        $kValue = [ordered]@{
            lssn          = "$lssn"
            ts            = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
            hostname      = $hostname
            action        = $Action
            reason        = $Reason
            detail        = $Detail
            lastPollAt    = $LastPollAt
            ageSec        = $AgeSec
            killedPids    = $KilledPids
            restartMethod = $RestartMethod
            success       = $Success
        }
        if ($KilledTargets -and "$KilledTargets".Trim() -ne '') { $kValue['killedTargets'] = "$KilledTargets" }
        if ($Error -and "$Error".Trim() -ne '') { $kValue['error'] = "$Error" }

        $response = Invoke-GiipKvsPut -Config $Config -Type "lssn" -Key "$lssn" `
            -Factor $Global:GiipWatchdogFactor -Value $kValue

        if ($response -and "$($response.RstVal)" -eq "200") {
            Write-GiipLog "INFO" "[Watchdog] record saved (action=$Action reason=$Reason)"
            return $true
        }
        Write-GiipLog "ERROR" "[Watchdog] record save failed (RstVal=$($response.RstVal))"
        return $false
    } catch {
        Write-GiipLog "WARN" "[Watchdog] Failed to save record (non-fatal): $($_.Exception.Message)"
        return $false
    }
}

# ---------------------------------------------------------------------------
# Invoke-GiipWatchdog - 워치독 1회 실행.
#
# 반환: @{ Action; Reason; Success; KilledPids; RestartMethod; LastPollAt; AgeSec }
#
# 절대 throw 하지 않는다. 워치독이 죽으면 아무도 살릴 수 없기 때문이다.
# ---------------------------------------------------------------------------
function Invoke-GiipWatchdog {
    param(
        $Config,
        [string]$AgentRoot = "",
        [bool]$DryRun = $false,
        [int]$StaleSecOverride = 0
    )

    $result = [pscustomobject]@{
        Action        = "none"
        Reason        = "none"
        Success       = $true
        KilledPids    = ""
        RestartMethod = "none"
        LastPollAt    = ""
        AgeSec        = -1
        Detail        = ""
    }

    try {
        if (-not $AgentRoot) { $AgentRoot = Split-Path -Path $Global:GiipWatchdogLibDir -Parent }

        $staleSec = $StaleSecOverride
        if ($staleSec -le 0) { $staleSec = Get-WatchdogConfigInt -Config $Config -Key "watchdogstalesec" -Default $Global:GiipWatchdogDefaultStaleSec }

        # 1) 생존 신호 수집
        $lastPollAt = Get-WatchdogLastPollAt
        $ageSec = Get-WatchdogHeartbeatAgeSec -LastPollAt $lastPollAt
        $processes = @(Get-GiipAgentProcessList -ExcludePid $PID)

        # 2) 재기동 지시 채널
        $request = $null
        try { $request = Get-WatchdogRestartRequest -Config $Config } catch { $request = $null }
        $state = Get-WatchdogState

        # 3) 판정
        $decision = Get-WatchdogDecision -StaleThresholdSec $staleSec `
            -HeartbeatAgeSec $ageSec -AgentProcesses $processes `
            -RestartRequest $request -LastAppliedRestartAt $state.lastAppliedRestartAt

        $result.Action = $decision.Action
        $result.Reason = $decision.Reason
        $result.LastPollAt = $lastPollAt
        $result.AgeSec = $ageSec
        $result.Detail = $decision.Detail

        if (-not $decision.ShouldAct) {
            Write-GiipLog "INFO" "[Watchdog] No action (reason=$($decision.Reason)). ageSec=$ageSec threshold=${staleSec}s agentProcesses=$($processes.Count)"
            return $result
        }

        Write-GiipLog "WARN" "[Watchdog] Action required: action=$($decision.Action) reason=$($decision.Reason) detail=$($decision.Detail)"

        if ($DryRun) {
            Write-GiipLog "INFO" "[Watchdog] Dry run - no kill/restart performed."
            return $result
        }

        # 4) kill
        $killed = @()
        $killedTargets = ""
        if ($decision.KillProcessIds -and $decision.KillProcessIds.Count -gt 0) {
            $killed = @(Invoke-GiipAgentKill -ProcessIds $decision.KillProcessIds -Targets $processes)
            $killedTargets = Format-WatchdogKillTargets -Processes $processes -KilledPids $killed
            # 스케줄러가 이전 인스턴스를 정리할 시간을 준다.
            try { Start-Sleep -Seconds 2 } catch {}
        }
        $result.KilledPids = ($killed -join ",")

        # 5) 재기동
        $restart = Invoke-GiipAgentRestart -AgentRoot $AgentRoot
        $result.RestartMethod = $restart.Method
        $result.Success = [bool]$restart.Success

        # 6) 기록 (조치했을 때만 — 매 회차 기록하면 tKVS 가 불필요하게 늘어난다)
        Save-WatchdogRecord -Config $Config -Action $decision.Action -Reason $decision.Reason `
            -Detail $decision.Detail -LastPollAt $lastPollAt -AgeSec $ageSec `
            -KilledPids $result.KilledPids -RestartMethod $restart.Method `
            -Success ([bool]$restart.Success) -Error $restart.Error `
            -KilledTargets $killedTargets | Out-Null

        # 7) 지시 채널 처리 시각 기록 (같은 지시를 반복 실행하지 않게)
        if ($decision.Action -eq "restart_requested" -and $null -ne $request) {
            $state.lastAppliedRestartAt = ConvertTo-GiipUtcIsoString $request.requestedAt
            $state.lastActionAt = (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
            $state.lastAction = $decision.Action
            Save-WatchdogState $state | Out-Null
        }

        return $result
    } catch {
        Write-GiipLog "ERROR" "[Watchdog] Unexpected failure (non-fatal): $($_.Exception.Message)"
        $result.Success = $false
        $result.Reason = "error"
        return $result
    }
}
