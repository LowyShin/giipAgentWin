# ============================================================================
# CqeGet.ps1 (Restored Pure ASCII Version)
# Purpose: Fetch task from CQE API and save to data/queue.json
# ============================================================================

$ErrorActionPreference = "Stop"
$ScriptDir = Split-Path -Path $MyInvocation.MyCommand.Path -Parent
$AgentRoot = Split-Path -Path (Split-Path -Path $ScriptDir -Parent) -Parent
$LibDir = Join-Path $AgentRoot "lib"
$DataDir = Join-Path $AgentRoot "data"
$QueueFile = Join-Path $DataDir "queue.json"

# Load Libraries
try {
    . (Join-Path $LibDir "Common.ps1")
} catch {
    Write-Host "FATAL: Failed to load Common.ps1"
    exit 1
}

# giip #6993: CQE 실행 로그(KVS). 이 라이브러리가 없거나 로드가 실패해도
# 큐 수집(본 동작)은 막지 않는다 - 아래 폴백 no-op 으로 대체한다
# (giipAgent3.ps1 의 Write-GiipLog 폴백과 같은 방식).
try {
    . (Join-Path $LibDir "CqeExecLog.ps1")
} catch {
    Write-GiipLog "WARN" "[CqeGet] CqeExecLog.ps1 load failed (non-fatal): $($_.Exception.Message)"
}
if (-not (Get-Command Save-CqeExecLog -ErrorAction SilentlyContinue)) {
    function Save-CqeExecLog {
        param(
            [System.Collections.IDictionary]$Config,
            [string]$Event,
            $Mslsn,
            [string]$MsName = "",
            $ExitCode = $null,
            $DurationMs = $null,
            $Success = $null,
            [string]$ErrorSummary = ""
        )
        Write-GiipLog "WARN" "[CqeGet] Save-CqeExecLog unavailable - exec log skipped (event=$Event mslsn=$Mslsn)"
        return $false
    }
    function Get-CqeExecLogMsName { param($QueueObj) return "" }
}

# giip #7235: 폴링 하트비트(KVS). 이 라이브러리가 없거나 로드가 실패해도
# 큐 수집(본 동작)은 막지 않는다 - 아래 폴백 no-op 으로 대체한다
# (giipAgent3.ps1 의 Write-GiipLog 폴백과 같은 방식).
try {
    . (Join-Path $LibDir "CqePollHeartbeat.ps1")
} catch {
    Write-GiipLog "WARN" "[CqeGet] CqePollHeartbeat.ps1 load failed (non-fatal): $($_.Exception.Message)"
}
if (-not (Get-Command Save-CqePollHeartbeat -ErrorAction SilentlyContinue)) {
    function Save-CqePollHeartbeat {
        param(
            [System.Collections.IDictionary]$Config,
            [string]$PollResult = "unknown",
            [int]$QueuedCount = 0
        )
        Write-GiipLog "WARN" "[CqeGet] Save-CqePollHeartbeat unavailable - poll heartbeat skipped (result=$PollResult)"
        return $false
    }
    function Add-CqePollPendingItem {
        param($Mslsn, [string]$MsName = "")
        Write-GiipLog "WARN" "[CqeGet] Add-CqePollPendingItem unavailable - pending tracking skipped (mslsn=$Mslsn)"
        return $false
    }
}

# Load Config
try {
    $Config = Get-GiipConfig
    if (-not $Config) { throw "Config is empty" }
} catch {
    Write-Host "FATAL: Failed to load configuration"
    exit 1
}

Write-GiipLog "INFO" "[CqeGet] Starting... LSSN=$($Config.lssn)"

# Prepare generic Windows info
$hostname = [System.Net.Dns]::GetHostName()
$os = "windows " + [System.Environment]::OSVersion.Version.ToString()

# Prepare API Call
$jsondata = @{
    lssn     = $Config.lssn
    hostname = $hostname
    os       = $os
    op       = "op"
} | ConvertTo-Json -Compress

Write-GiipLog "INFO" "[CqeGet] Fetching queue..."

# giip #7235: 폴링 결과. 아래 try 에서 결정하고, try 가 끝난 뒤 **한 번만**
# 하트비트로 남긴다.
#   queued : 큐 항목 1건을 배급받음
#   empty  : 큐에 실행할 것이 없음(404)
#   error  : API 호출 실패/응답 없음/예외
# 종료 코드도 같이 관리한다(기존 동작 보존: 큐가 비었을 때도 정상 종료 0).
$pollResult = "error"
$queuedCount = 0
$exitCode = 0
$pendingMslsn = $null
$pendingMsName = ""

try {
    $response = Invoke-GiipApiV2 -Config $Config -CommandText "CQEQueueGet lssn hostname os op" -JsonData $jsondata

    if (-not $response) {
        $pollResult = "error"
        Write-GiipLog "INFO" "[CqeGet] No response."
    }
    else {
        $data = $null
        if ($response.data) {
            if ($response.data.Count -gt 0) { $data = $response.data[0] }
        } elseif ($response.RstVal) {
            $data = $response
        }

        if (-not $data) {
            $pollResult = "error"
            Write-GiipLog "INFO" "[CqeGet] No valid data in response."
        }
        # 404 = No Queue
        elseif ($data.RstVal -ne "200") {
            if ("$($data.RstVal)" -match "404") {
                $pollResult = "empty"
                Write-GiipLog "INFO" "[CqeGet] Queue empty."
            }
            else {
                $pollResult = "error"
                Write-GiipLog "WARN" "[CqeGet] API Error: $($data.RstVal)"
            }
        }
        else {
            $pollResult = "queued"
            $queuedCount = 1
            $pendingMslsn = $data.mslsn
            $pendingMsName = Get-CqeExecLogMsName -QueueObj $data

            # giip #6993: 큐 항목을 "받았다"는 사실을 KVS 에 남긴다. 실행 시작·종료
            # 이벤트와 같은 mslsn 으로 쌓이므로, "받기만 하고 실행되지 않은" mslsn 을
            # DB 밖에서 바로 찾아낼 수 있다.
            # queue.json 저장 전에 남기는 이유: 저장이 실패해 큐가 유실되어도
            # 'received' 만 남고 'start' 가 없는 상태로 보여야 원인이 구분된다.
            Save-CqeExecLog -Config $Config -Event "received" -Mslsn $data.mslsn `
                -MsName (Get-CqeExecLogMsName -QueueObj $data) | Out-Null

            # giip #2546: 예전에는 여기서 -Encoding ASCII 로 저장했다("ASCII format for
            # absolute stability"). 그런데 **PowerShell 5.1 의 ConvertTo-Json 은 비ASCII
            # 문자를 \uXXXX 로 이스케이프하지 않는다**(실측: @{t="한글 테스트"} |
            # ConvertTo-Json -Compress -> {"t":"한글 테스트"}). 따라서 ASCII 로 쓰는 순간
            # 한글/일본어/중국어가 전부 '?' 로 치환돼 **스크립트 본문이 파괴**됐다.
            #
            # 실측(2026-09-15, mslsn=8045): 본문
            #   Write-Host "[giip #2546] CQE 실행기 라이브 검증 - 한글 출력 OK"
            # 가 에이전트에서
            #   [giip #2546] CQE ??? ??? ?? - ?? ?? OK
            # 로 실행됐다(글자 수까지 정확히 일치 = ASCII 치환이 원인).
            #
            # UTF-8 로 저장한다. 읽는 쪽(giipscripts\modules\CqeRun.ps1)은 이미
            # Get-Content -Encoding UTF8 로 읽으므로 BOM 도 문제되지 않는다.
            Write-GiipLog "INFO" "[CqeGet] Task received! Saving to $QueueFile"
            $data | ConvertTo-Json -Depth 5 | Set-Content -Path $QueueFile -Encoding UTF8
        }
    }
} catch {
    $pollResult = "error"
    $exitCode = 1
    Write-GiipLog "ERROR" "[CqeGet] Failed: $_"
}

# giip #7235: 폴링 하트비트. **큐가 비었거나 API 호출이 실패해도 남긴다.**
# "에이전트가 죽었다"와 "실행할 일이 없었다"를 즉시 구분하려면 폴링한
# 사실 자체가 남아 있어야 하기 때문이다.
#
# 순서: 하트비트를 **먼저** 남기고 그다음에 대기 목록에 항목을 넣는다.
# 그래야 하트비트의 "미실행 건수"가 **이전 회차부터 대기 중인(갇힌) 건**만
# 센다. 이번 폴링에서 방금 배급받은 항목은 정상 흐름이므로(같은 회차의
# Step 2.5 에서 실행된다) 미실행으로 세면 안 된다 - 세면 매 바쁜 회차마다
# "미실행 1건"이 보여 운영자가 즉시 알아볼 수 없게 된다.
Save-CqePollHeartbeat -Config $Config -PollResult $pollResult -QueuedCount $queuedCount | Out-Null
if ($null -ne $pendingMslsn) {
    Add-CqePollPendingItem -Mslsn $pendingMslsn -MsName $pendingMsName | Out-Null
}

exit $exitCode
