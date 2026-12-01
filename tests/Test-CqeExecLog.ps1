# tests/Test-CqeExecLog.ps1 - giip #6993
#
# CQE 실행 이벤트 로그(kFactor='cqe_exec_log')가 실제로 쌓이는지 검증한다.
#
# 검증 방식: 레포를 임시 사본으로 복사한 뒤 KVS 쓰기/스크립트 실행기를 스텁으로
# 교체하고, **프로덕션과 같은 Step 모듈(CqeGet.ps1 / CqeRun.ps1)을 그대로
# 실행**한다(슈퍼바이저가 워커로 띄우는 것과 같은 파일).
#
#   1) 수신 이벤트   - CqeGet 이 큐를 받으면 'received' 가 남는다
#   2) 실행 이벤트   - CqeRun 이 'start' -> 'finish' -> 'output_registered' 를
#                       순서대로 남긴다
#   3) 성공/실패     - finish 이벤트가 success/exitCode/durationMs 를 갖는다
#   4) 실패 격리     - KVS 쓰기가 throw 해도 CQE 실행은 그대로 끝난다
#   5) 스키마/비밀   - 값에 ms_body·스크립트 출력 전문·비밀값이 없고, 오류
#                       요약은 길이 제한 안으로 잘린다
#
# OS 대응:
#   - Windows: powershell.exe 로 모듈을 실행한다(프로덕션과 동일).
#   - 그 밖의 OS: pwsh 로 실행한다. 스크립트 실행기(powershell.exe/cmd.exe)는
#     Windows 전용이라 POSIX 에서는 원본 실행기가 실패한다 — 그래서 "실행
#     결과"를 단언하는 시나리오는 실행기를 스텁으로 대체하고, 이벤트 순서만
#     단언하는 시나리오는 원본 실행기를 그대로 쓴다.
#
# 실행: powershell -NoProfile -File tests/Test-CqeExecLog.ps1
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
$Sandbox = Join-Path ([System.IO.Path]::GetTempPath()) ("giipAgentWin-CqeExecLogTest-" + [guid]::NewGuid().ToString("N").Substring(0, 8))
$SandboxRepo = Join-Path $Sandbox "repo"
$KvsLog = Join-Path $Sandbox "kvs.log"
$QueueSnapshot = Join-Path $Sandbox "queue.json"

$env:GIIP_TEST_KVSLOG = $KvsLog
$env:GIIP_TEST_KVS_THROW = "0"

function New-SandboxRepo {
    New-Item -ItemType Directory -Force -Path (Join-Path $SandboxRepo "lib") | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $SandboxRepo "giipscripts/modules") | Out-Null
    New-Item -ItemType Directory -Force -Path (Join-Path $SandboxRepo "data") | Out-Null
    Copy-Item (Join-Path $RepoRoot "lib/*.ps1") (Join-Path $SandboxRepo "lib") -Force
    Copy-Item (Join-Path $RepoRoot "giipscripts/modules/CqeGet.ps1") (Join-Path $SandboxRepo "giipscripts/modules") -Force
    Copy-Item (Join-Path $RepoRoot "giipscripts/modules/CqeRun.ps1") (Join-Path $SandboxRepo "giipscripts/modules") -Force

    # giipAgent.cfg 는 저장소 **밖**에 둔다 — Get-GiipConfig 의 1순위 탐색
    # 경로이며, 저장소 안에 두면 실설정으로 오인될 수 있다.
    # (모듈을 단독 실행하면 $Global:BaseDir 가 없어 base 가 lib 폴더가 되므로
    #  2순위인 %USERPROFILE% 로 잡힌다 — Test-SupervisorWorker.ps1 와 같다.)
    # 여기 쓰는 lssn(99999)·mslsn(90001)·sk 는 **가공값**이다 — 이 저장소는
    # public 이라 실제 환경 식별자를 넣지 않는다.
    $cfg = @(
        "# cqe exec log test config (giip #6993)",
        "sk = `"test-sk-not-a-real-secret`"",
        "lssn = `"99999`"",
        "apiaddrv2 = `"http://127.0.0.1:9/never-called`"",
        "cqetimeoutsec = `"30`""
    )
    Set-Content -Path (Join-Path $Sandbox "giipAgent.cfg") -Value $cfg -Encoding UTF8
    # Get-GiipConfig 가 %USERPROFILE% 을 본다. 테스트에서는 샌드박스를
    # 가리키게 해 "설정 못 찾기"로 조용히 스킵되는 일이 없게 한다.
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

# API 조회 스텁: CQEQueueGet 만 가짜 큐를 돌려주고, 나머지는 200 을 준다.
function New-ApiStub {
    $path = Join-Path $SandboxRepo "lib/Common.ps1"
    $content = @'

# --- giip #6993 test stub: API 호출 대체 -------------------------------
function Invoke-GiipApiV2 {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Config,
        [Parameter(Mandatory)][string]$CommandText,
        [Parameter(Mandatory)][AllowEmptyString()][string]$JsonData,
        [switch]$RawList
    )
    if ($CommandText -like "CQEQueueGet*") {
        return @{
            RstVal      = "200"
            mslsn       = 90001
            mssn        = 6096
            script_type = "ps1"
            ms_body     = "Write-Host 'cqe exec log test'"
        }
    }
    return @{ RstVal = "200"; RstMsg = "Success" }
}
'@
    Add-Content -Path $path -Value $content -Encoding UTF8
}

# 스크립트 실행기 스텁: OS 에 의존하지 않게 실행 결과를 고정한다.
# 원본 ScriptRunner.ps1 을 **뒤에 덧붙여** Invoke-ScriptBlock 만 재정의한다 —
# 같은 파일에 있는 ConvertTo-GiipScriptType / Get-GiipScriptTypeInfo 을 지우면
# CqeRun 이 타입 정규화 단계에서 죽는다(스텁 때문에 제품 코드가 깨진 것처럼
# 보이지 않게 한다).
function New-ScriptRunnerStub {
    param([bool]$Success = $true, [int]$ExitCode = 0, [string]$Output = "ok")
    $path = Join-Path $SandboxRepo "lib/ScriptRunner.ps1"
    Copy-Item (Join-Path $RepoRoot "lib/ScriptRunner.ps1") $path -Force
    # 생성되는 파일에는 **리터럴 값**을 넣는다(런타임에 변수를 찾지 않아
    # 조용히 $null 이 되는 사고를 막는다).
    $successLiteral = if ($Success) { '$true' } else { '$false' }
    $outputLiteral = $Output.Replace("'", "''")
    $content = @"

# --- giip #6993 test stub: 스크립트 실행기 대체 -------------------------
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
# raw(원본 JSON 줄)도 함께 둔다 — PowerShell 7 의 ConvertFrom-Json 은
# ISO-8601 문자열을 DateTime 으로 바꿔 버리므로 ts 같은 필드는 원본 문자열로
# 단언해야 한다(저장된 값 자체는 문자열이다).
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

# 큐 파일을 다시 준비한다(각 시나리오가 독립적으로 실행되도록).
function Reset-QueueFile {
    $queuePath = Join-Path $SandboxRepo "data/queue.json"
    Copy-Item $QueueSnapshot $queuePath -Force
}

try {
    Write-Host "=== giip #6993 CQE exec log (KVS) test ==="
    Write-Host "Repo    : $RepoRoot"
    Write-Host "Sandbox : $Sandbox"
    Write-Host "PS exe  : $PsExe"

    New-SandboxRepo
    New-KvsStub
    New-ApiStub

    # --- 시나리오 1: 수신 이벤트 ------------------------------------------
    Write-Host ""
    Write-Host "--- Scenario 1: 'received' event (CqeGet) ---"
    Reset-KvsLog
    $r1 = Invoke-Module -ModuleName "CqeGet"
    Assert-Eq "1) CqeGet exit code" 0 $r1.ExitCode
    Assert-True "1) queue.json written" (Test-Path (Join-Path $SandboxRepo "data/queue.json"))
    Copy-Item (Join-Path $SandboxRepo "data/queue.json") $QueueSnapshot -Force

    $recs = @(Get-KvsRecords -Factor "cqe_exec_log")
    Assert-Eq "1) cqe_exec_log record count" 1 $recs.Count
    if ($recs.Count -ge 1) {
        $v = $recs[0].value
        Assert-Eq "1) event" "received" $v.event
        Assert-Eq "1) mslsn" 90001 $v.mslsn
        Assert-Eq "1) lssn" 99999 $v.lssn
        Assert-Eq "1) kType" "lssn" $recs[0].type
        Assert-Eq "1) kKey" "99999" $recs[0].key
        Assert-Match "1) ts is UTC ISO-8601" '"ts":"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z"' $recs[0].raw
        Assert-True "1) msName field present" ($null -ne $v.PSObject.Properties['msName'])
        Assert-True "1) no ms_body in value" ($null -eq $v.PSObject.Properties['ms_body'])
        Assert-Match "1) no secret in value" '^(?!.*test-sk-not-a-real-secret).*$' ($recs[0] | ConvertTo-Json -Compress -Depth 10)
    }

    # --- 시나리오 2: 실행 이벤트(성공) ------------------------------------
    Write-Host ""
    Write-Host "--- Scenario 2: 'start' -> 'finish' -> 'output_registered' (success) ---"
    Reset-KvsLog
    Reset-QueueFile
    New-ScriptRunnerStub -Success $true -ExitCode 0 -Output "ok"
    $r2 = Invoke-Module -ModuleName "CqeRun"
    Assert-Eq "2) CqeRun exit code" 0 $r2.ExitCode

    $recs = @(Get-KvsRecords -Factor "cqe_exec_log")
    $events = @($recs | ForEach-Object { $_.value.event })
    Assert-Eq "2) event count" 3 $recs.Count
    Assert-Eq "2) event order" "start,finish,output_registered" ($events -join ",")

    $finish = $recs | Where-Object { $_.value.event -eq "finish" } | Select-Object -First 1
    if ($finish) {
        Assert-Eq "2) finish.success" $true $finish.value.success
        Assert-Eq "2) finish.exitCode" 0 $finish.value.exitCode
        Assert-True "2) finish.durationMs is a number" ($finish.value.durationMs -is [int] -or $finish.value.durationMs -is [long] -or $finish.value.durationMs -is [double])
        Assert-True "2) finish.durationMs >= 0" ($finish.value.durationMs -ge 0)
        Assert-Eq "2) finish.mslsn" 90001 $finish.value.mslsn
    } else {
        Assert-True "2) finish event exists" $false
    }

    $outReg = $recs | Where-Object { $_.value.event -eq "output_registered" } | Select-Object -First 1
    if ($outReg) {
        Assert-Eq "2) output_registered.success" $true $outReg.value.success
    } else {
        Assert-True "2) output_registered event exists" $false
    }

    # --- 시나리오 3: 실행 실패 --------------------------------------------
    Write-Host ""
    Write-Host "--- Scenario 3: failed execution ---"
    Reset-KvsLog
    Reset-QueueFile
    New-ScriptRunnerStub -Success $false -ExitCode 3 -Output "boom"
    $r3 = Invoke-Module -ModuleName "CqeRun"
    Assert-Eq "3) CqeRun exit code (failed script)" 1 $r3.ExitCode

    $recs = @(Get-KvsRecords -Factor "cqe_exec_log")
    $finish = $recs | Where-Object { $_.value.event -eq "finish" } | Select-Object -First 1
    if ($finish) {
        Assert-Eq "3) finish.success" $false $finish.value.success
        Assert-Eq "3) finish.exitCode" 3 $finish.value.exitCode
        Assert-Match "3) finish.error summary" 'non-zero exit' $finish.value.error
        Assert-Match "3) error summary has no script output" '^(?!.*boom).*$' $finish.value.error
        Assert-True "3) error summary length <= 200" ($finish.value.error.Length -le 200)
    } else {
        Assert-True "3) finish event exists" $false
    }

    # --- 시나리오 4: KVS 쓰기 실패가 실행을 막지 않는다 --------------------
    Write-Host ""
    Write-Host "--- Scenario 4: KVS write failure does not block CQE execution ---"
    Reset-KvsLog
    Reset-QueueFile
    New-ScriptRunnerStub -Success $true -ExitCode 0 -Output "ok"
    $env:GIIP_TEST_KVS_THROW = "1"
    $r4 = Invoke-Module -ModuleName "CqeRun"
    $env:GIIP_TEST_KVS_THROW = "0"
    Assert-Eq "4) CqeRun exit code (script still ran)" 0 $r4.ExitCode
    Assert-Match "4) exec log failure logged as non-fatal" "\[CqeExecLog\] Failed to save" $r4.Stdout
    Assert-Match "4) CQE execution still reported" "\[CqeRun\] Completed mslsn=90001" $r4.Stdout

    # --- 시나리오 5: 원본 실행기(스텁 없음)로도 이벤트가 쌓인다 -----------
    Write-Host ""
    Write-Host "--- Scenario 5: event trail with the real ScriptRunner ---"
    Reset-KvsLog
    Reset-QueueFile
    Copy-Item (Join-Path $RepoRoot "lib/ScriptRunner.ps1") (Join-Path $SandboxRepo "lib/ScriptRunner.ps1") -Force
    $r5 = Invoke-Module -ModuleName "CqeRun"
    $recs5 = @(Get-KvsRecords -Factor "cqe_exec_log")
    $events5 = @($recs5 | ForEach-Object { $_.value.event })
    Assert-True "5) start event recorded" ($events5 -contains "start")
    Assert-True "5) finish event recorded" ($events5 -contains "finish")
    Assert-True "5) start comes before finish" ($events5.IndexOf("start") -lt $events5.IndexOf("finish"))

    # --- 시나리오 6: 값 스키마/오류 요약 길이 제한(단위) -------------------
    Write-Host ""
    Write-Host "--- Scenario 6: value schema + error summary truncation ---"
    $unitRecords = @()
    $unit = @'
. (Join-Path $env:GIIP_TEST_REPO "lib/CqeExecLog.ps1")
function Invoke-GiipKvsPut {
    param($Config, $Type, $Key, $Factor, $Value)
    $script:LastPayload = $Value
    return @{ RstVal = "200" }
}
$ok = Save-CqeExecLog -Config @{ lssn = "99999" } -Event "finish" -Mslsn 90001 -MsName "demo" `
        -ExitCode 7 -DurationMs 1234 -Success $false -ErrorSummary ("x" * 500)
$script:LastOk = $ok
'@
    $unitFile = Join-Path $Sandbox "unit.ps1"
    Set-Content -Path $unitFile -Value $unit -Encoding UTF8
    $env:GIIP_TEST_REPO = $RepoRoot
    $unitOut = & $PsExe -NoProfile -NonInteractive -Command @"
`$ErrorActionPreference='Stop'
. '$unitFile'
`$v = `$script:LastPayload
`$v | ConvertTo-Json -Compress -Depth 5
"@
    $payload = ($unitOut | Select-Object -Last 1)
    Assert-Match "6) unit payload captured" '"event":"finish"' $payload
    if ($payload) {
        $pv = $payload | ConvertFrom-Json
        Assert-Eq "6) unit event" "finish" $pv.event
        Assert-Eq "6) unit mslsn" 90001 $pv.mslsn
        Assert-Eq "6) unit lssn" 99999 $pv.lssn
        Assert-Eq "6) unit msName" "demo" $pv.msName
        Assert-Eq "6) unit exitCode" 7 $pv.exitCode
        Assert-Eq "6) unit durationMs" 1234 $pv.durationMs
        Assert-Eq "6) unit success" $false $pv.success
        Assert-Eq "6) error summary truncated to 200" 200 $pv.error.Length
    }

    # --- 시나리오 7: KVS 실패는 예외를 던지지 않는다 ----------------------
    Write-Host ""
    Write-Host "--- Scenario 7: KVS failure never throws ---"
    $unit2 = @'
. (Join-Path $env:GIIP_TEST_REPO "lib/CqeExecLog.ps1")
function Invoke-GiipKvsPut {
    param($Config, $Type, $Key, $Factor, $Value)
    throw "test: KVS put exploded"
}
$threw = $false
try {
    $r = Save-CqeExecLog -Config @{ lssn = "99999" } -Event "start" -Mslsn 90001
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
    Assert-Eq "7) Save-CqeExecLog does not throw on KVS failure" 0 $LASTEXITCODE

    # --- 시나리오 8: 로그 라이브러리가 없어도 CQE 실행은 산다 --------------
    Write-Host ""
    Write-Host "--- Scenario 8: missing CqeExecLog.ps1 does not break CQE execution ---"
    Reset-KvsLog
    Reset-QueueFile
    New-ScriptRunnerStub -Success $true -ExitCode 0 -Output "ok"
    $execLogLib = Join-Path $SandboxRepo "lib/CqeExecLog.ps1"
    $execLogLibBackup = Join-Path $Sandbox "CqeExecLog.ps1.bak"
    Copy-Item $execLogLib $execLogLibBackup -Force
    Remove-Item $execLogLib -Force
    $r8 = Invoke-Module -ModuleName "CqeRun"
    Copy-Item $execLogLibBackup $execLogLib -Force
    Assert-Eq "8) CqeRun exit code (library missing)" 0 $r8.ExitCode
    Assert-Match "8) exec log skipped with a warning" "Save-CqeExecLog unavailable" $r8.Stdout
    Assert-Match "8) CQE execution still ran" "\[CqeRun\] Completed mslsn=90001" $r8.Stdout

    Write-Host ""
    Write-Host "=== RESULT: PASS=$script:PassCount FAIL=$script:FailCount ==="
    if ($script:FailCount -gt 0) { exit 1 }
    exit 0
}
finally {
    Remove-Item Env:\GIIP_TEST_KVSLOG -ErrorAction SilentlyContinue
    Remove-Item Env:\GIIP_TEST_KVS_THROW -ErrorAction SilentlyContinue
    Remove-Item Env:\GIIP_TEST_REPO -ErrorAction SilentlyContinue
    try {
        if ($Sandbox -and (Test-Path $Sandbox)) { Remove-Item $Sandbox -Recurse -Force -ErrorAction SilentlyContinue }
    } catch {}
}
