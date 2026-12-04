# tests/Test-CqePollHeartbeat.ps1 - giip #7235
#
# CQE 폴링 하트비트(kFactor='cqe_poll_heartbeat')가 실제로 쌓이는지 검증한다.
#
# 검증 방식: 레포를 임시 사본으로 복사한 뒤 KVS 쓰기/스크립트 실행기를 스텁으로
# 교체하고, **프로덕션과 같은 Step 모듈(CqeGet.ps1 / CqeRun.ps1)을 그대로
# 실행**한다(슈퍼바이저가 워커로 띄우는 것과 같은 파일).
#
#   1) 큐가 비었어도 폴링 하트비트가 남는다   (pollResult=empty)
#   2) 큐를 배급받으면 queued 로 남는다        (pollResult=queued)
#   3) API 실패도 남는다                      (pollResult=error)
#   4) 미실행 건수/최대 대기 시간이 값에 실린다
#   5) 실행에 도달하면 대기 항목이 빠진다
#   6) 실행 전에 막히면 미실행 누적 건수가 오른다
#   7) KVS 쓰기 실패가 큐 수집을 막지 않는다(단, 로컬 마지막 폴링 시각은 갱신된다)
#   8) 값 스키마·비밀값 미포함
#   9) 하트비트 라이브러리가 없어도 큐 수집이 산다
#
# OS 대응:
#   - Windows: powershell.exe 로 모듈을 실행한다(프로덕션과 동일).
#   - 그 밖의 OS: pwsh 로 실행한다.
#
# 실행: powershell -NoProfile -File tests/Test-CqePollHeartbeat.ps1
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

# ---------------------------------------------------------------------------
# 샌드박스 준비
# ---------------------------------------------------------------------------
$Sandbox = Join-Path ([System.IO.Path]::GetTempPath()) ("giipAgentWin-CqePollHbTest-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
$SandboxRepo = Join-Path $Sandbox "repo"
$KvsLog = Join-Path $Sandbox "kvs.log"
$QueueSnapshot = Join-Path $Sandbox "queue.json"

$env:GIIP_TEST_KVSLOG = $KvsLog
$env:GIIP_TEST_KVS_THROW = "0"
$env:GIIP_TEST_QUEUE_MODE = "queued"

function New-SandboxRepo {
    New-Item -ItemType Directory -Force -Path (Join-Path $SandboxRepo "lib") | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $SandboxRepo "giipscripts/modules") | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $SandboxRepo "data") | Out-Null
    Copy-Item (Join-Path $RepoRoot "lib/*.ps1") (Join-Path $SandboxRepo "lib") -Force
    Copy-Item (Join-Path $RepoRoot "giipscripts/modules/CqeGet.ps1") (Join-Path $SandboxRepo "giipscripts/modules") -Force
    Copy-Item (Join-Path $RepoRoot "giipscripts/modules/CqeRun.ps1") (Join-Path $SandboxRepo "giipscripts/modules") -Force

    # giipAgent.cfg 는 저장소 **밖**에 둔다 — Get-GiipConfig 의 1순위 탐색
    # 경로이며, 저장소 안에 두면 실설정으로 오인될 수 있다.
    # 여기 쓰는 lssn(99999)·mslsn(90001)·sk 는 **가공값**이다 — 이 저장소는
    # public 이라 실제 환경 식별자를 넣지 않는다.
    $cfg = @(
        "# cqe poll heartbeat test config (giip #7235)",
        "sk = `"test-sk-not-a-real-secret`"",
        "lssn = `"99999`"",
        "apiaddrv2 = `"http://127.0.0.1:9/never-called`"",
        "cqetimeoutsec = `"30`""
    )
    Set-Content -Path (Join-Path $Sandbox "giipAgent.cfg") -Value $cfg -Encoding UTF8
    $env:USERPROFILE = $Sandbox
}

# KVS 쓰기 스텁: 실제 API 를 호출하지 않고 페이로드를 파일에 남긴다.
function New-KvsStub {
    param([bool]$ThrowOnPut = $false)
    $path = Join-Path $SandboxRepo "lib/Kvs.ps1"
    $content = @'
function Invoke-GiipKvsPut {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$Config,
        [Parameter(Mandatory = $true)][string]$Type,
        [Parameter(Mandatory = $true)][string]$Key,
        [Parameter(Mandatory = $true)][string]$Factor,
        [Parameter(Mandatory = $true)][object]$Value
    )
    $record = [ordered]@{
        type   = $Type
        key    = $Key
        factor = $Factor
        value  = $Value
        at     = (Get-Date -Format "o")
    }
    Add-Content -Path $env:GIIP_TEST_KVSLOG -Value ($record | ConvertTo-Json -Compress -Depth 10)
    if ($env:GIIP_TEST_KVS_THROW -eq "1") { throw "test: simulated KVS put failure" }
    return @{ RstVal = "200"; RstMsg = "Success" }
}
'@
    Set-Content -Path $path -Value $content -Encoding UTF8
}

# API 조회 스텁: GIIP_TEST_QUEUE_MODE 로 큐 상태를 바꾼다.
#   queued : 정상 배급 / empty : 404(큐 없음) / error : API 실패
function New-ApiStub {
    $path = Join-Path $SandboxRepo "lib/Common.ps1"
    $content = @'

# --- giip #7235 test stub: API 호출 대체 -------------------------------
function Invoke-GiipApiV2 {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][string]$CommandText,
        [Parameter(Mandatory)][AllowEmptyString()][string]$JsonData,
        [switch]$RawList
    )
    if ($CommandText -like "CQEQueueGet*") {
        $mode = $env:GIIP_TEST_QUEUE_MODE
        if ($mode -eq "empty") {
            return @{ RstVal = "404"; RstMsg = "no queue" }
        }
        if ($mode -eq "error") {
            return @{ RstVal = "500"; RstMsg = "simulated api failure" }
        }
        return @{
            RstVal      = "200"
            mslsn       = 90001
            mssn        = 6096
            script_type = "ps1"
            ms_body     = "Write-Host 'cqe poll heartbeat test'"
        }
    }
    return @{ RstVal = "200"; RstMsg = "Success" }
}
'@
    Add-Content -Path $path -Value $content -Encoding UTF8
}

# 스크립트 실행기 스텁: OS 에 의존하지 않게 실행 결과를 고정한다.
function New-ScriptRunnerStub {
    param([bool]$Success = $true, [int]$ExitCode = 0, [string]$Output = "ok")
    $path = Join-Path $SandboxRepo "lib/ScriptRunner.ps1"
    Copy-Item (Join-Path $RepoRoot "lib/ScriptRunner.ps1") $path -Force
    $successLiteral = if ($Success) { '$true' } else { '$false' }
    $outputLiteral = $Output.Replace("'", "''")
    $content = @"

# --- giip #7235 test stub: 스크립트 실행기 대체 -------------------------
function Invoke-ScriptBlock {
    param(
        [string]`$Type,
        [string]`$Body,
        [int]`$TimeoutSec = 0
    )
    return @{
        Success  = $successLiteral
        Output   = '$outputLiteral'
        StdOut   = '$outputLiteral'
        StdErr   = ''
        ExitCode = $ExitCode
        Mode     = 'headless'
    }
}
"@
    Add-Content -Path $path -Value $content -Encoding UTF8
}

# 큐 본문을 비워둔(빈 ms_body) 큐 파일을 만든다 - "실행 전에 막힌" 경로 검증용.
# mslsn 은 API 스텁이 돌려주는 값(90001)과 같아야 한다 - CqeGet 가 대기
# 목록에 넣은 항목과 CqeRun 이 종료 처리하는 항목이 같은 mslsn 이어야 한다.
function New-EmptyBodyQueueFile {
    param([int]$Mslsn = 90001)
    $queuePath = Join-Path $SandboxRepo "data/queue.json"
    $obj = @{ RstVal = "200"; mslsn = $Mslsn; mssn = 6096; script_type = "ps1"; ms_body = "" }
    $obj | ConvertTo-Json -Depth 5 | Set-Content -Path $queuePath -Encoding UTF8
}

# 큐 본문의 script_type 을 미지원 값으로 만든다.
function New-UnsupportedTypeQueueFile {
    param([int]$Mslsn = 90001)
    $queuePath = Join-Path $SandboxRepo "data/queue.json"
    $obj = @{ RstVal = "200"; mslsn = $Mslsn; mssn = 6096; script_type = "unknown-type"; ms_body = "Write-Host 'x'" }
    $obj | ConvertTo-Json -Depth 5 | Set-Content -Path $queuePath -Encoding UTF8
}

# 모듈 실행 헬퍼: 프로덕션과 같이 별도 프로세스로 띄운다.
function Invoke-Module {
    param([string]$ModuleName)
    $outFile = Join-Path $Sandbox "$ModuleName.out"
    $errFile = Join-Path $Sandbox "$ModuleName.err"
    $script = Join-Path $SandboxRepo "giipscripts/modules/$ModuleName.ps1"
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $proc = Start-Process -FilePath $PsExe `
        -ArgumentList @("-NoProfile", "-NonInteractive", "-File", "`"$script`"") `
        -RedirectStandardOutput $outFile `
        -RedirectStandardError $errFile `
        -WorkingDirectory $SandboxRepo `
        -PassThru
    $null = $proc.Handle
    $null = $proc.WaitForExit(120000)
    $sw.Stop()
    $stdout = ""
    if (Test-Path $outFile) { $stdout = Get-Content -Path $outFile -Raw -ErrorAction SilentlyContinue }
    $stderr = ""
    if (Test-Path $errFile) { $stderr = Get-Content -Path $errFile -Raw -ErrorAction SilentlyContinue }
    $exitCode = $null
    try { $exitCode = [int]$proc.ExitCode } catch { $exitCode = $null }
    return [pscustomobject]@{
        ExitCode  = $exitCode
        Stdout    = "$stdout`n$stderr"
        ElapsedMs = $sw.ElapsedMilliseconds
    }
}

# KVS 스텁이 남긴 레코드 중 factor 가 지정된 것만 골라낸다.
function Get-KvsRecords {
    param([string]$Factor)
    $records = @()
    if (-not (Test-Path $KvsLog)) { return $records }
    foreach ($line in @(Get-Content -Path $KvsLog -ErrorAction SilentlyContinue)) {
        if (-not $line.Trim()) { continue }
        try {
            $rec = $line | ConvertFrom-Json -ErrorAction Stop
            if (-not $Factor -or $rec.factor -eq $Factor) {
                $rec | Add-Member -NotePropertyName raw -NotePropertyValue $line -Force
                $records += $rec
            }
        } catch {}
    }
    return $records
}

function Reset-KvsLog {
    if (Test-Path $KvsLog) { Remove-Item $KvsLog -Force }
}

function Reset-QueueFile {
    $queuePath = Join-Path $SandboxRepo "data/queue.json"
    if (Test-Path $QueueSnapshot) { Copy-Item $QueueSnapshot $queuePath -Force }
}

# 로컬 상태 파일 경로.
function Get-PollStatePath {
    return (Join-Path (Join-Path $SandboxRepo "data") "cqe_poll_state.json")
}

function Get-PollState {
    $p = Get-PollStatePath
    if (-not (Test-Path $p)) { return $null }
    try {
        return (Get-Content -Path $p -Raw -Encoding UTF8 | ConvertFrom-Json)
    } catch { return $null }
}

function Remove-PollState {
    $p = Get-PollStatePath
    if (Test-Path $p) { Remove-Item $p -Force }
}

try {
    Write-Host "=== giip #7235 CQE poll heartbeat test ==="
    Write-Host "Repo    : $RepoRoot"
    Write-Host "Sandbox : $Sandbox"
    Write-Host "PS exe  : $PsExe"

    New-SandboxRepo
    New-KvsStub
    New-ApiStub

    # --- 시나리오 1: 큐가 비었어도 하트비트가 남는다 -----------------------
    Write-Host ""
    Write-Host "--- Scenario 1: heartbeat is written even when the queue is empty ---"
    Reset-KvsLog
    Remove-PollState
    $env:GIIP_TEST_QUEUE_MODE = "empty"
    $r1 = Invoke-Module -ModuleName "CqeGet"
    Assert-Eq "1) CqeGet exit code (empty queue)" 0 $r1.ExitCode

    $recs = @(Get-KvsRecords -Factor "cqe_poll_heartbeat")
    Assert-Eq "1) heartbeat record count" 1 $recs.Count
    if ($recs.Count -ge 1) {
        $v = $recs[0].value
        Assert-Eq "1) pollResult" "empty" $v.pollResult
        Assert-Eq "1) queuedCount" 0 $v.queuedCount
        Assert-Eq "1) lssn" 99999 $v.lssn
        Assert-Eq "1) kType" "lssn" $recs[0].type
        Assert-Eq "1) kKey" "99999" $recs[0].key
        Assert-Match "1) ts is UTC ISO-8601" '"ts":"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z"' $recs[0].raw
        Assert-True "1) hostname present" (-not [string]::IsNullOrWhiteSpace("$($v.hostname)"))
        Assert-Eq "1) notExecutedCount" 0 $v.notExecutedCount
        Assert-Eq "1) notExecutedTotal" 0 $v.notExecutedTotal
        Assert-Eq "1) maxWaitSec" 0 $v.maxWaitSec
    }

    # --- 시나리오 2: 큐를 배급받으면 queued 로 남는다 ----------------------
    Write-Host ""
    Write-Host "--- Scenario 2: heartbeat is written when a task is queued ---"
    Reset-KvsLog
    Remove-PollState
    $env:GIIP_TEST_QUEUE_MODE = "queued"
    $r2 = Invoke-Module -ModuleName "CqeGet"
    Assert-Eq "2) CqeGet exit code (queued)" 0 $r2.ExitCode
    Assert-True "2) queue.json written" (Test-Path (Join-Path $SandboxRepo "data/queue.json"))
    Copy-Item (Join-Path $SandboxRepo "data/queue.json") $QueueSnapshot -Force

    $recs = @(Get-KvsRecords -Factor "cqe_poll_heartbeat")
    Assert-Eq "2) heartbeat record count" 1 $recs.Count
    if ($recs.Count -ge 1) {
        $v = $recs[0].value
        Assert-Eq "2) pollResult" "queued" $v.pollResult
        Assert-Eq "2) queuedCount" 1 $v.queuedCount
        # 하트비트는 **대기 목록에 항목을 넣기 전에** 쓰인다. 그래서 이번 폴링에서
        # 방금 배급받은 항목은 "미실행"으로 세지 않고(정상 흐름), 이전 회차부터
        # 갇혀 있는 건만 센다. 여기서는 이전 회차가 없으므로 0 이어야 한다.
        Assert-Eq "2) notExecutedCount (no stuck item yet)" 0 $v.notExecutedCount
        Assert-Match "2) no secret in value" '^(?!.*test-sk-not-a-real-secret).*$' ($recs[0] | ConvertTo-Json -Compress -Depth 10)
        Assert-Match "2) no ms_body in value" '^(?!.*cqe poll heartbeat test).*$' ($recs[0] | ConvertTo-Json -Compress -Depth 10)
    }
    $state2 = Get-PollState
    if ($state2) {
        # 방금 배급받은 항목은 로컬 대기 목록에 들어가야 한다(실행까지 이어간다).
        Assert-Eq "2) pending item tracked locally" 1 @($state2.pending.PSObject.Properties).Count
    } else {
        Assert-True "2) local state file exists" $false
    }

    # --- 시나리오 3: API 실패도 남는다 -----------------------------------
    Write-Host ""
    Write-Host "--- Scenario 3: heartbeat is written when the API fails ---"
    Reset-KvsLog
    Remove-PollState
    $env:GIIP_TEST_QUEUE_MODE = "error"
    $r3 = Invoke-Module -ModuleName "CqeGet"
    Assert-Eq "3) CqeGet exit code (api error)" 0 $r3.ExitCode
    $recs = @(Get-KvsRecords -Factor "cqe_poll_heartbeat")
    Assert-Eq "3) heartbeat record count" 1 $recs.Count
    if ($recs.Count -ge 1) {
        Assert-Eq "3) pollResult" "error" $recs[0].value.pollResult
    }

    # --- 시나리오 4: 실행에 도달하면 대기 항목이 빠진다 -------------------
    Write-Host ""
    Write-Host "--- Scenario 4: pending item is cleared after execution ---"
    Reset-KvsLog
    Remove-PollState
    $env:GIIP_TEST_QUEUE_MODE = "queued"
    $null = Invoke-Module -ModuleName "CqeGet"
    New-ScriptRunnerStub -Success $true -ExitCode 0 -Output "ok"
    Reset-QueueFile
    $r4 = Invoke-Module -ModuleName "CqeRun"
    Assert-Eq "4) CqeRun exit code" 0 $r4.ExitCode

    Reset-KvsLog
    $null = Invoke-Module -ModuleName "CqeGet"
    $recs = @(Get-KvsRecords -Factor "cqe_poll_heartbeat")
    $hb = $recs | Select-Object -Last 1
    if ($hb) {
        # 방금 실행까지 끝났으므로 대기 항목은 0 이어야 한다.
        Assert-Eq "4) notExecutedCount after execution" 0 $hb.value.notExecutedCount
        Assert-Eq "4) notExecutedTotal after execution" 0 $hb.value.notExecutedTotal
    } else {
        Assert-True "4) heartbeat recorded after execution" $false
    }

    # --- 시나리오 5: 실행 전에 막히면 미실행 누적 건수가 오른다 -----------
    Write-Host ""
    Write-Host "--- Scenario 5: pre-execution block counts as not-executed ---"
    Reset-KvsLog
    Remove-PollState
    $env:GIIP_TEST_QUEUE_MODE = "queued"
    $null = Invoke-Module -ModuleName "CqeGet"
    New-EmptyBodyQueueFile
    $null = Invoke-Module -ModuleName "CqeRun"

    $state = Get-PollState
    if ($state) {
        Assert-Eq "5) notExecutedTotal incremented" 1 $state.notExecutedTotal
        Assert-Eq "5) pending cleared after block" 0 @($state.pending.PSObject.Properties).Count
    } else {
        Assert-True "5) local state file exists" $false
    }

    # --- 시나리오 6: 미지원 script_type 도 미실행으로 센다 ----------------
    Write-Host ""
    Write-Host "--- Scenario 6: unsupported script_type counts as not-executed ---"
    Remove-PollState
    $env:GIIP_TEST_QUEUE_MODE = "queued"
    $null = Invoke-Module -ModuleName "CqeGet"
    New-UnsupportedTypeQueueFile
    $null = Invoke-Module -ModuleName "CqeRun"
    $state = Get-PollState
    if ($state) {
        Assert-Eq "6) notExecutedTotal incremented" 1 $state.notExecutedTotal
    } else {
        Assert-True "6) local state file exists" $false
    }

    # --- 시나리오 7: KVS 쓰기 실패가 큐 수집을 막지 않는다 ----------------
    Write-Host ""
    Write-Host "--- Scenario 7: KVS write failure does not block queue collection ---"
    Reset-KvsLog
    Remove-PollState
    $env:GIIP_TEST_QUEUE_MODE = "queued"
    $env:GIIP_TEST_KVS_THROW = "1"
    $r7 = Invoke-Module -ModuleName "CqeGet"
    $env:GIIP_TEST_KVS_THROW = "0"
    Assert-Eq "7) CqeGet exit code (KVS down)" 0 $r7.ExitCode
    Assert-Match "7) heartbeat failure logged as non-fatal" "\[CqePollHeartbeat\] Failed to save" $r7.Stdout
    Assert-True "7) queue.json still written" (Test-Path (Join-Path $SandboxRepo "data/queue.json"))
    $state = Get-PollState
    if ($state) {
        # KVS 가 죽어도 "마지막 폴링 시각"은 로컬에 남아야 한다 -
        # 워치독이 이 값으로 에이전트 생존을 판정한다.
        Assert-True "7) lastPollAt still updated locally" (-not [string]::IsNullOrWhiteSpace("$($state.lastPollAt)"))
    } else {
        Assert-True "7) local state file exists" $false
    }

    # --- 시나리오 8: 하트비트 라이브러리가 없어도 큐 수집이 산다 -----------
    Write-Host ""
    Write-Host "--- Scenario 8: missing CqePollHeartbeat.ps1 does not break queue collection ---"
    Reset-KvsLog
    Remove-PollState
    $env:GIIP_TEST_QUEUE_MODE = "queued"
    $hbLib = Join-Path $SandboxRepo "lib/CqePollHeartbeat.ps1"
    $hbLibBackup = Join-Path $Sandbox "CqePollHeartbeat.ps1.bak"
    Copy-Item $hbLib $hbLibBackup -Force
    Remove-Item $hbLib -Force
    $r8 = Invoke-Module -ModuleName "CqeGet"
    Copy-Item $hbLibBackup $hbLib -Force
    Assert-Eq "8) CqeGet exit code (library missing)" 0 $r8.ExitCode
    Assert-Match "8) heartbeat skipped with a warning" "Save-CqePollHeartbeat unavailable" $r8.Stdout
    Assert-True "8) queue.json still written" (Test-Path (Join-Path $SandboxRepo "data/queue.json"))

    # --- 시나리오 9: 값 스키마/필수 필드 (단위) ---------------------------
    Write-Host ""
    Write-Host "--- Scenario 9: value schema (unit) ---"
    $unit = @'
# BaseDir 를 샌드박스로 잡는다 - 로컬 상태 파일이 실제 저장소에 생기면 안 된다.
$Global:BaseDir = $env:GIIP_TEST_SANDBOX
. (Join-Path $env:GIIP_TEST_REPO "lib/CqePollHeartbeat.ps1")
function Invoke-GiipKvsPut {
    param($Config, $Type, $Key, $Factor, $Value)
    $script:LastPayload = $Value
    $script:LastType = $Type
    $script:LastKey = $Key
    $script:LastFactor = $Factor
    return @{ RstVal = "200" }
}
$cfg = @{ lssn = "99999" }
Add-CqePollPendingItem -Mslsn 90001 -MsName "demo" | Out-Null
$ok = Save-CqePollHeartbeat -Config $cfg -PollResult "queued" -QueuedCount 1
if ($ok -ne $true) { Write-Host "expected true but got $ok" }
$payload = $script:LastPayload | ConvertTo-Json -Compress -Depth 5
Write-Host ("RESULT " + $script:LastType + "|" + $script:LastKey + "|" + $script:LastFactor + "|" + $payload)
'@
    $unitFile = Join-Path $Sandbox "unit.ps1"
    Set-Content -Path $unitFile -Value $unit -Encoding UTF8
    $env:GIIP_TEST_REPO = $RepoRoot
    $env:GIIP_TEST_SANDBOX = $SandboxRepo
    $unitOut = & $PsExe -NoProfile -NonInteractive -Command @"
`$ErrorActionPreference='Stop'
. '$unitFile'
"@
    # 로그 줄(Write-Host)과 결과 줄이 섞여 나오므로 'RESULT ' 접두어로 찾아낸다.
    $resultLine = @($unitOut | Where-Object { "$_" -like "RESULT *" } | Select-Object -Last 1)
    Assert-Eq "9) result line found" 1 $resultLine.Count
    if ($resultLine.Count -ge 1) {
        $parts = ("$($resultLine[0])").Substring(7).Split("|", 4)
        Assert-Eq "9) kType" "lssn" $parts[0]
        Assert-Eq "9) kKey" "99999" $parts[1]
        Assert-Eq "9) kFactor" "cqe_poll_heartbeat" $parts[2]
        $payload = $parts[3]
        Assert-Match "9) unit payload captured" '"pollResult":"queued"' $payload
        if ($payload) {
            $pv = $payload | ConvertFrom-Json
            Assert-Eq "9) unit lssn" 99999 $pv.lssn
            Assert-Eq "9) unit queuedCount" 1 $pv.queuedCount
            Assert-Eq "9) unit notExecutedCount" 1 $pv.notExecutedCount
            Assert-True "9) unit maxWaitSec >= 0" ($pv.maxWaitSec -ge 0)
            Assert-True "9) unit ts present" (-not [string]::IsNullOrWhiteSpace("$($pv.ts)"))
            Assert-True "9) unit has no ms_body field" ($null -eq $pv.PSObject.Properties['ms_body'])
        }
    }

    # --- 시나리오 10: KVS 실패는 예외를 던지지 않는다 ----------------------
    Write-Host ""
    Write-Host "--- Scenario 10: KVS failure never throws ---"
    $unit2 = @'
$Global:BaseDir = $env:GIIP_TEST_SANDBOX
. (Join-Path $env:GIIP_TEST_REPO "lib/CqePollHeartbeat.ps1")
function Invoke-GiipKvsPut {
    param($Config, $Type, $Key, $Factor, $Value)
    throw "test: KVS put exploded"
}
$threw = $false
try {
    $r = Save-CqePollHeartbeat -Config @{ lssn = "99999" } -PollResult "empty" -QueuedCount 0
    if ($r -ne $false) { Write-Host "expected `$false but got `$r" }
} catch {
    $threw = $true
    Write-Host "UNEXPECTED THROW: $_"
}
if ($threw) { exit 1 }
exit 0
'@
    $unit2File = Join-Path $Sandbox "unit2.ps1"
    Set-Content -Path $unit2File -Value $unit2 -Encoding UTF8
    & $PsExe -NoProfile -NonInteractive -File $unit2File | Out-Null
    Assert-Eq "10) Save-CqePollHeartbeat does not throw on KVS failure" 0 $LASTEXITCODE

    Write-Host ""
    Write-Host "=== RESULT: PASS=$script:PassCount FAIL=$script:FailCount ==="
    if ($script:FailCount -gt 0) { exit 1 }
    exit 0
}
finally {
    Remove-Item Env:\GIIP_TEST_KVSLOG -ErrorAction SilentlyContinue
    Remove-Item Env:\GIIP_TEST_KVS_THROW -ErrorAction SilentlyContinue
    Remove-Item Env:\GIIP_TEST_QUEUE_MODE -ErrorAction SilentlyContinue
    Remove-Item Env:\GIIP_TEST_REPO -ErrorAction SilentlyContinue
    Remove-Item Env:\GIIP_TEST_SANDBOX -ErrorAction SilentlyContinue
    try {
        if ($Sandbox -and (Test-Path $Sandbox)) { Remove-Item $Sandbox -Recurse -Force -ErrorAction SilentlyContinue }
    } catch {}
}
