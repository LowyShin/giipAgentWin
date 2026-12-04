# ============================================================================
# giipAgentWin Library: CqePollHeartbeat
# Purpose: CQE 폴링 하트비트를 tKVS 에 남기고, "배급받았으나 실행되지 않은"
#           건수를 로컬에서 추적한다 (giip #7235).
#
# 왜 필요한가 (giip #7235):
#   큐(tMgmtQue)에는 "에이전트가 큐 항목을 가져갔다"는 사실만 남는다. 큐에
#   실행 행이 하나도 없으면 흔적이 아예 없어서, 에이전트가 죽은 것인지
#   실행할 일이 없었던 것인지 구분할 수 없다. 실제로 "실행 전 스냅샷"을
#   "정지"로 오독한 사례가 한 번 발생했다(giip #6836 원인 조사).
#   이 라이브러리는 **폴링한 사실 자체**를 KVS 에 남겨 두 가지를 즉시
#   구분 가능하게 만든다.
#     - 하트비트가 최근값  -> 에이전트 살아 있음 (일 없었을 뿐)
#     - 하트비트가 오래됨  -> 에이전트 멈춤(사망/교착) 의심
#
# 기록 방식 — 레포의 기존 KVS 쓰기 경로를 그대로 따른다:
#   - 쓰기: lib/Kvs.ps1 의 Invoke-GiipKvsPut -> API 'KVSPut kType kKey kFactor
#           kValue' -> SP pApiKVSPutbySk (giipdb)
#   - kType='lssn' / kKey=<lssn> / kFactor='cqe_poll_heartbeat'
#     같은 데이터 영역(CQE 실행 결과)의 기존 factor 'cqeresult' /
#     'cqe_exec_log' 과 동일한 형태를 쓴다.
#     kKey 를 합성하지 않는 이유는 cqe_exec_log 와 같다 - pApiKVSPutbySk 의
#     kType='lssn' 검증(`LSsn = @kKey`)이 숫자 kKey 를 요구한다.
#
# 로컬 상태 파일 (data\cqe_poll_state.json):
#   큐 배급~실행 사이의 "미실행 건수"와 "마지막 폴링 시각"을 로컬에 들고
#   있는다. DB 를 건드리지 않고 에이전트만 알 수 있는 정보이며, 워치독
#   (giipWatchdog.ps1)도 이 파일을 읽어 생존을 판정한다 - API/네트워크가
#   죽어 있어도 판정할 수 있어야 하기 때문이다.
#   CleanState 가 지우는 파일 목록(queue.json / task_result.json /
#   last_run.json)에는 포함되지 않으므로 회차 사이에 유지된다.
#
# 넣지 않는 것:
#   - 스크립트 본문(ms_body), 출력 전문, SK/AK 등 비밀값.
#
# 실패 격리:
#   하트비트 쓰기가 실패해도 큐 수집/실행은 막지 않는다. 이 라이브러리의
#   모든 함수는 전 구간 try/catch 하고 실패 시 로컬 로그만 남긴다.
# ============================================================================

if (-not (Get-Command Invoke-GiipKvsPut -ErrorAction SilentlyContinue)) {
    $__cphScriptDir = Split-Path -Path $MyInvocation.MyCommand.Path -Parent
    $__cphKvsPath = Join-Path $__cphScriptDir "Kvs.ps1"
    if (Test-Path $__cphKvsPath) { . $__cphKvsPath }
}

# 시각 정규화 헬퍼(giip #7235). PowerShell 7 의 ConvertFrom-Json 은 ISO-8601
# 문자열을 DateTime 객체로 바꾸기 때문에, 시각을 문자열 비교로 판정하려면
# 형식을 통일해야 한다. Common.ps1 에 정의돼 있다.
if (-not (Get-Command ConvertTo-GiipUtcIsoString -ErrorAction SilentlyContinue)) {
    $__cphCommonPath = Join-Path (Split-Path -Path $MyInvocation.MyCommand.Path -Parent) "Common.ps1"
    if (Test-Path $__cphCommonPath) { . $__cphCommonPath }
}

# 로그 함수가 없는 환경(단독 dot-source)에서 이 라이브러리만 쓸 수 있게 한다.
# giipAgent3.ps1 의 Write-GiipLog 폴백과 같은 방식이다.
if (-not (Get-Command Write-GiipLog -ErrorAction SilentlyContinue)) {
    function Write-GiipLog { param([string]$Level, [string]$Message) Write-Host "[$Level] $Message" }
}

# 이 라이브러리가 있는 폴더(lib/). 함수 안에서 $PSScriptRoot 를 쓰는 것은
# dot-source 경로에 따라 값이 달라질 수 있으므로 여기서 고정한다.
$Global:GiipCqePollLibDir = Split-Path -Path $MyInvocation.MyCommand.Path -Parent

# KVS factor 이름 (테스트에서 재정의 가능).
$Global:GiipCqePollHeartbeatFactor = "cqe_poll_heartbeat"
# 로컬 상태 파일 이름 (<에이전트 루트>\data 아래).
$Global:GiipCqePollStateFileName = "cqe_poll_state.json"
# 로컬 상태 파일에 보관하는 최대 대기(미실행) 항목 수. 넘으면 오래된 것부터 버린다.
$Global:GiipCqePollMaxPending = 200

# UTC ISO-8601 시각(초 단위, Z 접미사). cqe_exec_log 의 ts 와 같은 형식이라
# 두 로그를 시간축으로 섞어 봐도 된다.
function Get-CqePollUtcIsoTimestamp {
    return (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
}

# <에이전트 루트>\data 폴더 경로.
function Get-CqePollDataDir {
    $base = if ($Global:BaseDir) { $Global:BaseDir } else { Split-Path -Path $Global:GiipCqePollLibDir -Parent }
    return (Join-Path $base "data")
}

# 로컬 상태 파일 전체 경로.
function Get-CqePollStateFilePath {
    return (Join-Path (Get-CqePollDataDir) $Global:GiipCqePollStateFileName)
}

# JSON 객체 -> hashtable (PS 5.1 의 ConvertFrom-Json 은 PSCustomObject 를 준다.
# pending 을 hashtable 으로 다루기 위해 변환한다).
function ConvertTo-CqePollHashtable {
    param($InputObject)
    $table = @{}
    if ($null -eq $InputObject) { return $table }
    if ($InputObject -is [System.Collections.IDictionary]) {
        foreach ($key in $InputObject.Keys) { $table["$key"] = $InputObject[$key] }
        return $table
    }
    try {
        foreach ($prop in $InputObject.PSObject.Properties) { $table[$prop.Name] = $prop.Value }
    } catch {}
    return $table
}

# 빈 상태 객체.
function New-CqePollState {
    return [pscustomobject]@{
        lastPollAt        = ""
        notExecutedTotal = 0
        pending           = @{}
    }
}

# ---------------------------------------------------------------------------
# Get-CqePollState — 로컬 상태 파일을 읽는다.
#
# 반환: 상태 객체(pending 은 hashtable). 파일이 없거나 깨져 있으면 빈 상태를
# 반환한다(throw 하지 않는다) — 상태 파일은 보조 정보이므로 실패해도
# 에이전트/큐 처리 흐름이 죽으면 안 된다.
# ---------------------------------------------------------------------------
function Get-CqePollState {
    $state = New-CqePollState
    $path = Get-CqePollStateFilePath
    if (-not (Test-Path $path)) { return $state }

    try {
        $raw = Get-Content -Path $path -Raw -Encoding UTF8 -ErrorAction Stop
        if ([string]::IsNullOrWhiteSpace($raw)) { return $state }
        $parsed = $raw | ConvertFrom-Json -ErrorAction Stop
        if ($null -eq $parsed) { return $state }

        # 시각은 항상 UTC ISO-8601 문자열로 정규화한다(PowerShell 7 의
        # ConvertFrom-Json 은 ISO 문자열을 DateTime 객체로 바꾸기 때문).
        if ($parsed.lastPollAt) { $state.lastPollAt = ConvertTo-GiipUtcIsoString $parsed.lastPollAt }

        $total = 0
        if ($parsed.notExecutedTotal -ne $null) {
            if (-not [int]::TryParse("$($parsed.notExecutedTotal)", [ref]$total)) { $total = 0 }
        }
        $state.notExecutedTotal = $total

        $pending = ConvertTo-CqePollHashtable $parsed.pending
        foreach ($key in @($pending.Keys)) {
            $entry = $pending[$key]
            if ($null -eq $entry) { $pending.Remove($key); continue }
            $receivedAt = ""
            try { $receivedAt = ConvertTo-GiipUtcIsoString $entry.receivedAt } catch {}
            $msName = ""
            try { $msName = "$($entry.msName)" } catch {}
            $pending[$key] = @{ mslsn = "$key"; msName = $msName; receivedAt = $receivedAt }
        }
        $state.pending = $pending
    } catch {
        Write-GiipLog "WARN" "[CqePollHeartbeat] Failed to read state file (non-fatal, starting empty): $($_.Exception.Message)"
        return (New-CqePollState)
    }

    return $state
}

# ---------------------------------------------------------------------------
# Save-CqePollState — 로컬 상태 파일을 저장한다(임시 파일 → 교체).
#
# 반환: $true(성공) / $false(실패). 절대 throw 하지 않는다.
# ---------------------------------------------------------------------------
function Save-CqePollState {
    param($State)

    try {
        if ($null -eq $State) { return $false }

        $dir = Get-CqePollDataDir
        if (-not (Test-Path $dir)) {
            New-Item -ItemType Directory -Force -Path $dir | Out-Null
        }

        $payload = [ordered]@{
            lastPollAt        = "$($State.lastPollAt)"
            notExecutedTotal = [int]$State.notExecutedTotal
            pending           = $State.pending
        }
        $json = $payload | ConvertTo-Json -Depth 6

        $path = Get-CqePollStateFilePath
        $tmp = "$path.tmp"
        # UTF8 로 쓴다(한글 스크립트 이름이 깨지지 않게). 읽을 때도 UTF8 로 읽는다.
        Set-Content -Path $tmp -Value $json -Encoding UTF8 -ErrorAction Stop
        Move-Item -Path $tmp -Destination $path -Force -ErrorAction Stop
        return $true
    } catch {
        Write-GiipLog "WARN" "[CqePollHeartbeat] Failed to save state file (non-fatal): $($_.Exception.Message)"
        return $false
    }
}

# ---------------------------------------------------------------------------
# Add-CqePollPendingItem — 큐 배급을 받은 항목을 대기 목록에 넣는다.
#
# 큐 배급(CqeGet)과 실행(CqeRun) 사이의 짧은 구간을 추적하기 위한 항목이다.
# 실행까지 도달하지 못한 항목은 이 목록에 남아 "미실행으로 돌려준 건수"와
# "최대 대기 시간"의 근거가 된다.
#
# 반환: $true(성공) / $false(실패). 절대 throw 하지 않는다.
# ---------------------------------------------------------------------------
function Add-CqePollPendingItem {
    param(
        $Mslsn,
        [string]$MsName = ""
    )

    try {
        if ($null -eq $Mslsn) { return $false }
        $key = "$Mslsn".Trim()
        if ($key -eq '') { return $false }

        $state = Get-CqePollState
        $state.pending[$key] = @{
            mslsn      = $key
            msName     = $MsName
            receivedAt = (Get-CqePollUtcIsoTimestamp)
        }

        # 항목 수가 허용 한도를 넘으면 receivedAt 이 가장 오래된 것부터 버린다.
        while ($state.pending.Count -gt $Global:GiipCqePollMaxPending) {
            $oldestKey = $null
            $oldestAt = ""
            foreach ($k in @($state.pending.Keys)) {
                $at = ""
                try { $at = ConvertTo-GiipUtcIsoString $state.pending[$k].receivedAt } catch {}
                if ($null -eq $oldestKey -or $at -lt $oldestAt) {
                    $oldestKey = $k
                    $oldestAt = $at
                }
            }
            if ($null -eq $oldestKey) { break }
            $state.pending.Remove($oldestKey)
        }

        return (Save-CqePollState $state)
    } catch {
        Write-GiipLog "WARN" "[CqePollHeartbeat] Failed to add pending item (non-fatal): $($_.Exception.Message)"
        return $false
    }
}

# ---------------------------------------------------------------------------
# Complete-CqePollPendingItem — 대기 항목을 종료 처리한다.
#
#   -Executed $true  : 실행까지 도달했다(성공/실패 무관). 대기 목록에서 제거.
#   -Executed $false : 실행 전에 막혔다(빈 본문/미지원 타입 등).
#                      대기 목록에서 제거하고 미실행 누적 건수를 1 올린다.
#
# 반환: $true(성공) / $false(실패). 절대 throw 하지 않는다.
# ---------------------------------------------------------------------------
function Complete-CqePollPendingItem {
    param(
        $Mslsn,
        [bool]$Executed = $true,
        [string]$Reason = ""
    )

    try {
        if ($null -eq $Mslsn) { return $false }
        $key = "$Mslsn".Trim()
        if ($key -eq '') { return $false }

        $state = Get-CqePollState
        if ($state.pending.ContainsKey($key)) { $state.pending.Remove($key) }
        if (-not $Executed) {
            $state.notExecutedTotal = [int]$state.notExecutedTotal + 1
            Write-GiipLog "WARN" "[CqePollHeartbeat] mslsn=$key not executed (reason=$Reason) - counted as not-executed."
        }
        return (Save-CqePollState $state)
    } catch {
        Write-GiipLog "WARN" "[CqePollHeartbeat] Failed to complete pending item (non-fatal): $($_.Exception.Message)"
        return $false
    }
}

# ---------------------------------------------------------------------------
# Save-CqePollHeartbeat — 폴링 하트비트 1건을 KVS 에 남긴다.
#
# 매 폴링마다 호출한다. 큐가 비었거나 API 호출이 실패해도 **호출한다** —
# "폴링했다"는 사실과 "실행할 것이 있었다"는 사실은 별개이기 때문이다.
#
# 반환: $true(성공) / $false(실패). 절대 throw 하지 않는다.
# ---------------------------------------------------------------------------
function Save-CqePollHeartbeat {
    param(
        [System.Collections.IDictionary]$Config,
        [string]$PollResult = "unknown",
        [int]$QueuedCount = 0
    )

    try {
        if ($null -eq $Config) {
            Write-GiipLog "WARN" "[CqePollHeartbeat] config missing - skipping heartbeat."
            return $false
        }

        $lssn = $Config['lssn']
        if ($null -eq $lssn -or "$lssn".Trim() -eq '') {
            Write-GiipLog "WARN" "[CqePollHeartbeat] lssn missing in config - skipping heartbeat."
            return $false
        }

        $now = Get-Date
        $state = Get-CqePollState

        # 미실행 건수 = 배급받았으나 아직 실행으로 이어지지 않은 대기 항목 수.
        # 최대 대기 시간 = 그중 가장 오래된 항목의 대기 시간(초).
        $pending = $state.pending
        $notExecutedCount = $pending.Count
        $maxWaitSec = 0
        foreach ($key in @($pending.Keys)) {
            $receivedAt = ""
            try { $receivedAt = ConvertTo-GiipUtcIsoString $pending[$key].receivedAt } catch {}
            $age = 0
            try {
                $parsed = [datetime]::Parse($receivedAt, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal)
                $age = [int][Math]::Max(0, [Math]::Round(($now.ToUniversalTime() - $parsed).TotalSeconds))
            } catch {
                $age = 0
            }
            if ($age -gt $maxWaitSec) { $maxWaitSec = $age }
        }

        # 마지막 폴링 시각을 로컬 상태에 먼저 남긴다. 워치독은 이 값을 읽어
        # 에이전트 생존을 판정하므로, KVS 쓰기가 실패해도 판정은 계속된다.
        $state.lastPollAt = Get-CqePollUtcIsoTimestamp
        Save-CqePollState $state | Out-Null

        $hostname = ""
        try { $hostname = "$env:COMPUTERNAME" } catch {}
        if ($hostname -eq '') {
            try { $hostname = [System.Net.Dns]::GetHostName() } catch {}
        }

        $kValue = [ordered]@{
            lssn             = "$lssn"
            hostname         = $hostname
            ts               = (Get-CqePollUtcIsoTimestamp)
            pollResult       = $PollResult
            queuedCount      = $QueuedCount
            notExecutedCount = $notExecutedCount
            notExecutedTotal = [int]$state.notExecutedTotal
            maxWaitSec       = $maxWaitSec
        }

        $response = Invoke-GiipKvsPut -Config $Config -Type "lssn" -Key "$lssn" `
            -Factor $Global:GiipCqePollHeartbeatFactor -Value $kValue

        if ($response -and "$($response.RstVal)" -eq "200") {
            Write-GiipLog "INFO" "[CqePollHeartbeat] poll recorded (result=$PollResult queued=$QueuedCount notExecuted=$notExecutedCount maxWaitSec=$maxWaitSec)"
            return $true
        }

        Write-GiipLog "ERROR" "[CqePollHeartbeat] poll record failed (RstVal=$($response.RstVal))"
        return $false
    } catch {
        # 하트비트 쓰기가 실패해도 큐 수집/실행을 막지 않는다.
        Write-GiipLog "WARN" "[CqePollHeartbeat] Failed to save heartbeat (non-fatal): $($_.Exception.Message)"
        return $false
    }
}
