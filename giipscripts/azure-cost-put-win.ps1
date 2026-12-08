# ============================================================================
# azure-cost-put-win.ps1
# Purpose : Collect Azure usage & cost via Azure Cost Management API (az rest),
#           save as JSON, and push the summary to GIIP KVS (kFactor="azure_cost").
# Runs    : Standalone / independent of giipAgent3.ps1 module chain.
#           Register as its own daily Scheduled Task with -Register.
# Schedule: Daily 00:00 KST (giip #7855, 2026-12-08) — 09:30 KST until then.
# Row date: The snapshot row (tAzureCostSnapshot.lssn x collectedDate) is dated by
#           tKVS.kRegdt, and giipdb runs on Azure SQL whose GETDATE() is UTC.
#           00:00 KST = 15:00 UTC of the PREVIOUS day, so the row written by the
#           00:00 run of day D+1 is dated D — the snapshot row for D holds the
#           cost accumulated through the end of D (its final value).
#           Same reason makes the 1st-of-month run finalise the PREVIOUS month
#           (MonthToDate still belongs to the previous UTC month at 00:00 KST),
#           instead of stamping last month's total onto the 1st (#1919 class).
#           => Do NOT move the schedule to 09:00 KST or later: past that point
#              the UTC date is the same day as the KST date and the row would be
#              stamped with the run day instead of the data day.
# Auth    : Uses the current 'az login' context, OR a service principal from
#           giipAgent.cfg (az_client_id / az_client_secret / az_tenant_id).
# API     : POST .../providers/Microsoft.CostManagement/query (works for MCA/EA/PAYG;
#           az consumption usage list returns 'None' costs on MCA and is NOT used).
# KVS     : lib/Kvs.ps1 -> Invoke-GiipKvsPut. jsondata MUST carry kValue (real data),
#           otherwise the server stores an empty {} while returning 200 (silent loss).
# ============================================================================

[CmdletBinding()]
param(
    [switch]$Register,               # Register a daily Scheduled Task and exit
    [string]$AtTime = "00:00",       # Daily run time (for -Register). giip #7855 (2026-12-08): moved
                                      # from 09:30 to 00:00 KST. The run now finalises the PREVIOUS day:
                                      # 00:00 KST = 15:00 UTC of the previous day, so (a) the snapshot row
                                      # is dated the previous day (tKVS.kRegdt is UTC on Azure SQL) and
                                      # (b) "MonthToDate" (UTC calendar) still belongs to the previous
                                      # month on the 1st -> the 1st-of-month run closes the PREVIOUS month
                                      # instead of stamping last month's total onto the 1st.
                                      # The old 09:30 (= 00:30 UTC) schedule had the opposite property:
                                      # after the UTC rollover, so the last day of a month was only ever
                                      # captured as a 09:30 partial (see "월 경계" note near Query #1).
                                      # CONSTRAINT: keep the run before 09:00 KST (see the header note).
    [string]$SubscriptionId,         # Target subscription (else cfg az_subscription / current)
    [int]$Days = 0,                  # Last N days (Custom); 0 = MonthToDate
                                      # WARNING (giip-762, 2026-07-26): -Days>0 with the default -Factor
                                      # overwrites the SAME KVS coordinate the daily 00:00 job uses, which
                                      # hides the "월말 예상" projection card on azure-cost until the next
                                      # MonthToDate run. For ad-hoc/debug runs, pass a different -Factor
                                      # (e.g. azure_cost_test) instead of the production one.
    [string]$Factor = "azure_cost",  # KVS kFactor
    [string]$OutFile,                # Raw JSON output path (else giipLogs\azure\...)

    # --- giip #2604: 수집 직후 MQE(tMQLog) 일일 증감 보고 --------------------
    [switch]$SkipMqeReport,               # 지정하면 MQE 보고를 건너뛴다(테스트/디버그 실행용)
    [double]$AlertThresholdPercent = -1,  # 급증 알람 임계(%). -1 = cfg azure_cost_alert_pct > 기본 10
    [string]$MqeTo = "",                  # 비우면 cfg mqe_to, 그것도 없으면 mqTo 미지정(csn 기본 수신처)
    [string]$MqeType = "slack",           # csn 47 기존 관례(tMQENotificationConfig.mqType='slack')
    [string]$MqeSk = "",                  # 비우면 cfg sk. **이 SK 가 곧 보고서가 들어갈 cSn 을 결정한다.**
    [string]$MqeLang = ""                 # giip #4209: 비우면 SK->csn->tCorp.cLang 조회(실패 시 ko).
                                          # 명시하면(ko/ja/en...) 그 언어로 보고서를 만든다 — 테스트/강제용.
)

$ErrorActionPreference = "Stop"
# Keep native command stderr as captured text so retry logic can inspect it.
if ($null -ne (Get-Variable -Name PSNativeCommandUseErrorActionPreference -ErrorAction SilentlyContinue)) {
    $PSNativeCommandUseErrorActionPreference = $false
}

# --- Resolve paths and load shared libraries ---------------------------------
$ScriptDir = Split-Path -Path $MyInvocation.MyCommand.Path -Parent
$AgentRoot = Split-Path -Path $ScriptDir -Parent            # giipscripts -> giipAgentWin
$LibDir    = Join-Path $AgentRoot "lib"
$Global:BaseDir = $AgentRoot                                # so Get-GiipConfig finds ../giipAgent.cfg

. (Join-Path $LibDir "Common.ps1")   # Get-GiipConfig, Invoke-GiipApiV2, Write-GiipLog
. (Join-Path $LibDir "Kvs.ps1")      # Invoke-GiipKvsPut
. (Join-Path $LibDir "Mqe.ps1")            # giip #2604: Invoke-GiipMqLogPut (tMQLog 등록)
. (Join-Path $LibDir "AzureCostReport.ps1") # giip #2604: Send-AzureCostDeltaReport (증감 계산·보고)
. (Join-Path $LibDir "AzureCostSnapshotDate.ps1") # giip #7855: Get-AzureCostSnapshotDateContext (날짜 귀속)

# --- Persistent run log for Task Scheduler diagnostics -----------------------
$AzLogDir = Join-Path $AgentRoot "..\giipLogs\azure"
if (-not (Test-Path $AzLogDir)) { New-Item -Path $AzLogDir -ItemType Directory -Force | Out-Null }
$RunLogFile = Join-Path $AzLogDir ("azure_cost_task_{0}.log" -f (Get-Date).ToString("yyyyMMdd"))

function Write-TaskLog {
    param(
        [Parameter(Mandatory)][string]$Level,
        [Parameter(Mandatory)][string]$Message
    )
    $line = "[{0}] [{1}] {2}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Level, $Message
    Write-GiipLog $Level $Message
    Add-Content -Path $RunLogFile -Value $line -Encoding UTF8
}

# --- -Register: install a daily Scheduled Task for this script and exit -------
if ($Register) {
    $self = $MyInvocation.MyCommand.Path
    $taskName = "GIIP Azure Cost Collector"
    $arg = "-NoProfile -WindowStyle Hidden -NonInteractive -ExecutionPolicy Bypass -File `"$self`""
    $action    = New-ScheduledTaskAction -Execute "powershell.exe" -Argument $arg
    $trigger   = New-ScheduledTaskTrigger -Daily -At $AtTime
    # giip #7855 (2026-12-08): 00:00 실행은 PC 절전/종료로 누락될 수 있다 -> 기절 직후 즉시 실행
    # (StartWhenAvailable) 으로 보완한다. 이 프로퍼티가 없는 Task Scheduler 빌드에서도 등록 자체가
    # 실패하지 않도록 방어적으로 설정하고, 실패하면 WARN 만 남긴다(기존 동작 유지).
    try { $trigger.StartWhenAvailable = $true }
    catch { Write-TaskLog "WARN" "StartWhenAvailable 설정 실패(무시하고 등록 계속): $($_.Exception.Message)" }
    $principal = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType Interactive
    Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Principal $principal -Force | Out-Null
    Write-TaskLog "INFO" "Registered Scheduled Task '$taskName' (daily at $AtTime)."
    return
}

# --- Self-update: 이 스크립트는 fleet(real 브랜치) 배포 대상이 아니라 이 PC(Lowy-DP01)
# 전용 standalone 수집기이므로, origin/main 대비 fast-forward 자동 pull로 최신 코드를
# 유지한다. giip #1956/#2054: 로컬 체크아웃이 며칠간 뒤처져 AzureCostSnapshotSync 호출이
# 반영 안 된 채 조용히 스킵되던 사고 재발 방지. 실패해도 수집 자체는 막지 않는다(WARN-only).
try {
    $gitDir = Join-Path $AgentRoot ".git"
    if (Test-Path $gitDir) {
        Push-Location $AgentRoot
        try {
            $dirty = (git status --porcelain 2>$null)
            if ([string]::IsNullOrWhiteSpace($dirty)) {
                git fetch origin main --quiet 2>$null
                $behind = (git rev-list --count "HEAD..origin/main" 2>$null)
                if ($behind -and [int]$behind -gt 0) {
                    $before = (git rev-parse --short HEAD)
                    git pull --ff-only origin main --quiet 2>$null
                    if ($LASTEXITCODE -eq 0) {
                        $after = (git rev-parse --short HEAD)
                        Write-TaskLog "INFO" "Self-update: $before -> $after ($behind commit(s) pulled from origin/main)"
                    } else {
                        Write-TaskLog "WARN" "Self-update: git pull --ff-only failed (exit $LASTEXITCODE); continuing with current checkout."
                    }
                }
            } else {
                Write-TaskLog "WARN" "Self-update skipped: local checkout has uncommitted changes."
            }
        } finally {
            Pop-Location
        }
    }
} catch {
    Write-TaskLog "WARN" "Self-update check failed: $($_.Exception.Message)"
}

try {

# --- Load config -------------------------------------------------------------
$Config = Get-GiipConfig
if (-not $Config.lssn) { Write-TaskLog "ERROR" "lssn missing in giipAgent.cfg. Aborting."; exit 1 }

# --- Ensure Azure CLI is available -------------------------------------------
if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
    Write-TaskLog "ERROR" "Azure CLI (az) not found in PATH. Install it or run 'az login' first."
    exit 1
}

# --- Optional: service-principal login (non-interactive scheduled runs) -------
if ($Config.az_client_id -and $Config.az_client_secret -and $Config.az_tenant_id) {
    Write-TaskLog "INFO" "Logging in with service principal ($($Config.az_client_id))."
    az login --service-principal --username $Config.az_client_id --password $Config.az_client_secret --tenant $Config.az_tenant_id --only-show-errors --output none
    if ($LASTEXITCODE -ne 0) { Write-TaskLog "ERROR" "az service-principal login failed."; exit 1 }
}

# --- Resolve subscription ----------------------------------------------------
if (-not $SubscriptionId) { $SubscriptionId = $Config.az_subscription }
if ($SubscriptionId) {
    az account set --subscription $SubscriptionId --only-show-errors
    if ($LASTEXITCODE -ne 0) { Write-TaskLog "ERROR" "az account set failed for $SubscriptionId."; exit 1 }
}
$acct = az account show --only-show-errors --output json 2>$null | ConvertFrom-Json
if (-not $acct) { Write-TaskLog "ERROR" "No active Azure account. Run 'az login' or set service-principal creds."; exit 1 }
$subId   = $acct.id
$subName = $acct.name

# --- Resolve shared timeframe once (both axes use the same period) ------------
# 【날짜 귀속 모델 (giip #7855, 2026-12-08)】
# Cost Management 의 "MonthToDate" 는 KST 가 아니라 **UTC 달력** 기준으로 리셋된다.
# 스냅샷 행(tAzureCostSnapshot.lssn × collectedDate) 의 날짜는 tKVS.kRegdt 에서 나오고
# (pAzureCostSnapshotBuild.sql: CAST(k.kRegdt AS date)), giipdb 는 Azure SQL 이라 GETDATE()
# 가 UTC 다. 이 두 사실이 00:00 KST 스케줄과 결합하면 날짜 귀속이 자동으로 맞는다:
#
#   실행 시각        UTC 시각        MonthToDate 가 가리키는 달   행에 찍히는 날짜   행이 담는 값
#   ---------------  -------------  ----------------------------  ----------------  ---------------------
#   12/07 00:00 KST  12/06 15:00    12월 (UTC)                    12/06             12/06 까지 누적
#   12/31 00:00 KST  12/30 15:00    12월 (UTC)                    12/30             12/30 까지 누적
#   01/01 00:00 KST  12/31 15:00    **12월 (UTC, 아직 리셋 전)**    **12/31**         **12월 전체 = 전월 최종**
#   01/02 00:00 KST  01/01 15:00    1월 (UTC)                     01/01             01/01 까지 누적
#
# 즉 00:00 실행분은 "전날 데이터의 최종값"을 **전날 행**에 확정한다. 1일 00:00 실행분은 UTC 달이
# 아직 넘어가지 않은 시점이라 **전월 최종값**을 **전월 마지막 날 행**에 적는다 -> #1919 류 오염
# (전월 누적을 새 달 1일자로 찍는 것)이 구조적으로 재발하지 않는다.
#
# 【이전 모델(09:30 KST) — #1919 로 06:00 -> 09:30 이동】 은 UTC 자정 *이후* 에 실행해서 월
# 리셋은 안전했으나, 그 결과 **월말일의 최종값이 09:30 시점(= 그날 09:30 까지 누적) 으로 굳어
# 버렸다.** 실측(CSN 70335, 2026-10): 페이지 59,394.01 KRW(수집 10-31 09:30) vs Azure 직접 조회
# 61,930.02 KRW — 그날 나머지 시간과 Azure 의 뒤늦은 반영분이 통째로 빠진 값. 00:00 으로 옮기면
# 그날 24:00 까지(UTC 15:00 = KST 24:00) 누적치가 그날 행에 들어간다.
#
# 【제약】 예약 시각은 **09:00 KST 보다 이전**이어야 한다. 09:00 KST 이후(= 00:00 UTC 이후)로
# 옮기면 UTC 날짜가 KST 날짜와 같아져 행 날짜가 "실행일"로 되돌아간다(위 표의 정합성이 깨진다).
#
# 【Azure 게시 지연 한계】 이 값은 Azure 가 그 시점까지 **게시한** 사용량만 담는다. 사용 발생 후
# 게시까지 지연되는 분(보통 몇 시간, 드물게 하루 이상)은 그 날짜 행에 반영되지 않고, 다음 날
# 00:00 실행분의 누적치(= 그 다음 날 행)에만 들어간다. 이 한계는 00:00 방식으로도 잡히지 않는다.
$today = Get-Date
# 데이터 기준일 = 이 push 의 **UTC 날짜** = tKVS.kRegdt 의 UTC 날짜 = 스냅샷 행(tAzureCostSnapshot.
# collectedDate) 의 날짜. payload 의 collected_at 도 **데이터 기준일의 종료 시각**(24:00 KST)으로 찍어
# **행 날짜와 payload 가 항상 일치**하게 한다 — 페이지 "월말 예상" 배수(그달 총일수 ÷ collected_at 의
# 일, spec §12.7) 와 MQE 일일 증감 보고의 기준일이 모두 이 날짜에 물리므로, 여기서 어긋나면 배수로 튄다
# (예: 1일 00:00 행에 전월 합계가 들어가면 ÷1 → 31배).
#   00:00 KST(= 전날 15:00 UTC) 실행 → 데이터 기준일 = **전날 KST**(= 요구사항의 "전날") 이고,
#   그 시각의 MonthToDate 값이 "전날 24:00(= 전날 15:00 UTC) 까지 누적" 과 정확히 일치한다.
# 계산 로직은 lib/AzureCostSnapshotDate.ps1 의 Get-AzureCostSnapshotDateContext (순수 함수) 에 있고,
# tests/Test-AzureCostSnapshotDate.ps1 이 월 경계(1일 00:00 → 전월 최종) 를 검증한다.
$dateCtx   = Get-AzureCostSnapshotDateContext -RunTime $today
$dataDate  = $dateCtx.DataDate
$dataCutoff = $dateCtx.DataCutoffLocal
# 실행 시각이 00:00 KST 가 아니면 MonthToDate(=지금까지 누적) 에 **다음 날 사용량** 이 섞인다.
# 그 경우 구간을 데이터 기준일의 끝(데이터 기준일 24:00 KST) 으로 고정해 정확히 맞춘다.
# (지연 실행 = 00:00 을 놓친 날의 복구 경로로도 그대로 쓸 수 있다 — 값이 00:00 실행분과 동일하다)
$isLateRun    = $dateCtx.IsLateRun
$isSafeWindow = $dateCtx.IsSafeWindow
if ($isLateRun) {
    if ($isSafeWindow) {
        Write-TaskLog "WARN" ("예약 시각(00:00 KST)을 놓쳐 {0} 에 실행됨. 데이터 기준일 {1} 의 종료 시점(24:00 KST) 으로 구간을 고정해 정시 실행분과 같은 값을 계산한다." -f $today.ToString("yyyy-MM-dd HH:mm:ss"), $dataDate.ToString("yyyy-MM-dd"))
    } else {
        Write-TaskLog "WARN" ("예약 시각(00:00 KST)과 다른 시각에 실행됨 (실행 {0}). 실행 시각이 09:00 KST 이후라 UTC 날짜가 실행일과 같아져 데이터 기준일이 실행일({1}) 로 잡힌다 — '어제 값'을 '오늘 행'에 적으면 #1919 류 오염이 되므로 MonthToDate(구 09:30 동작) 그대로 계산하고 경고만 남긴다. 예약 시각을 09:00 KST 이전으로 되돌릴 것." -f $today.ToString("yyyy-MM-dd HH:mm:ss"), $dataDate.ToString("yyyy-MM-dd"))
    }
}
if ($Days -gt 0) {
    $from = $today.AddDays(-$Days).ToString("yyyy-MM-ddT00:00:00+00:00")
    $to   = $today.ToString("yyyy-MM-ddT23:59:59+00:00")
    $timeframe  = "Custom"
    $timePeriod = @{ from = $from; to = $to }
    $periodDesc = "$from .. $to"
    $periodLabel = "$from .. $to"
} elseif ($dateCtx.UseFixedWindow) {
    # 데이터 기준일의 [월 시작 ~ 그날 24:00 KST] 구간 = 그 시점의 MonthToDate 와 동일한 값.
    # (월 시작은 UTC 달력 기준 — Cost Management 의 MonthToDate 리셋 기준과 동일)
    # 구간 끝이 미래 시각이 되지 않음을 확인함(01:00~08:59 KST = 전날 16:00~23:00 UTC).
    $from = $dateCtx.WindowFrom
    $to   = $dateCtx.WindowTo
    $timeframe  = "Custom"
    $timePeriod = @{ from = $from; to = $to }
    $periodDesc = "$from .. $to (데이터 기준일 종료시점 고정)"
    $periodLabel = "MonthToDate"
} else {
    $timeframe  = "MonthToDate"
    $timePeriod = $null
    $periodDesc = "MonthToDate"
    $periodLabel = "MonthToDate"
}

$url = "https://management.azure.com/subscriptions/$subId/providers/Microsoft.CostManagement/query?api-version=2023-11-01"
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

# --- Cost Management query helper (grouped by 1-2 dimensions) ------------------
# Runs one ActualCost query grouped by $GroupDimensions over the shared timeframe.
# Cost Management's `grouping` array accepts up to 2 entries per query (Query -
# Usage REST API spec), so a two-dimension request (e.g. ResourceGroupName +
# ServiceName) returns both columns in the same row set instead of two calls.
# Cost Management enforces strict 429 rate limits -> retry up to 5x, growing backoff.
# az rest --body @file avoids shell-quoting issues (BOM-less UTF-8 temp file).
# Returns @{ Raw = <json string>; Result = <parsed object> } on success, or $null on
# failure so every caller (all three axes, as of giip #1919) can degrade gracefully
# via carry-forward instead of losing axes that already succeeded (giip #873 — a 429
# on query #2/#3 used to exit 1 and drop the already-collected/saved service-axis
# data along with it; giip #1919 extended this to the ServiceName axis itself,
# which previously used -Required to hard-exit(1) and lose the ENTIRE run).
function Invoke-CmQuery {
    param(
        [Parameter(Mandatory)][string[]]$GroupDimensions
    )

    $label = $GroupDimensions -join "+"
    $dataset = @{
        granularity = "None"
        aggregation = @{ totalCost = @{ name = "PreTaxCost"; function = "Sum" } }
        grouping    = @( $GroupDimensions | ForEach-Object { @{ type = "Dimension"; name = $_ } } )
    }
    $bodyObj = @{ type = "ActualCost"; timeframe = $timeframe; dataset = $dataset }
    if ($timePeriod) { $bodyObj.timePeriod = $timePeriod }
    $bodyJson = $bodyObj | ConvertTo-Json -Depth 10 -Compress

    $tmpBody = Join-Path $env:TEMP ("az_cm_body_{0}_{1}.json" -f ($label -replace '\+', '_'), $today.ToString("yyyyMMddHHmmssfff"))
    [System.IO.File]::WriteAllText($tmpBody, $bodyJson, $utf8NoBom)

    Write-TaskLog "INFO" "Querying Cost Management ($label) for $subName ($subId): $periodDesc"
    $rawJson = $null
    $sleepSec = 30
    for ($attempt = 1; $attempt -le 5; $attempt++) {
        $tmpOut = Join-Path $env:TEMP ("az_cm_out_{0}_{1}.txt" -f ($label -replace '\+', '_'), $today.ToString("yyyyMMddHHmmssfff"))
        $tmpErr = Join-Path $env:TEMP ("az_cm_err_{0}_{1}.txt" -f ($label -replace '\+', '_'), $today.ToString("yyyyMMddHHmmssfff"))

        $proc = Start-Process -FilePath "az" -ArgumentList @(
            "rest",
            "--method", "post",
            "--url", $url,
            "--headers", "Content-Type=application/json",
            "--body", "@$tmpBody",
            "--only-show-errors",
            "--output", "json"
        ) -NoNewWindow -Wait -PassThru -RedirectStandardOutput $tmpOut -RedirectStandardError $tmpErr

        $outText = if (Test-Path $tmpOut) { Get-Content -Path $tmpOut -Raw -ErrorAction SilentlyContinue } else { "" }
        $errText = if (Test-Path $tmpErr) { Get-Content -Path $tmpErr -Raw -ErrorAction SilentlyContinue } else { "" }
        Remove-Item $tmpOut, $tmpErr -ErrorAction SilentlyContinue

        $rawJson = ("$outText`n$errText").Trim()
        $nativeCode = $proc.ExitCode

        if ($nativeCode -eq 0 -and $rawJson -notmatch '429|Too Many Requests') { break }
        if ($rawJson -match '429|Too Many Requests') {
            Write-TaskLog "WARN" "Rate-limited (429) on $label. Retry $attempt/5 after ${sleepSec}s."
            Start-Sleep -Seconds $sleepSec
            $sleepSec = [Math]::Min($sleepSec + 15, 90)
            continue
        }
        Write-TaskLog "ERROR" "Cost Management query ($label) failed: $rawJson"
        Remove-Item $tmpBody -ErrorAction SilentlyContinue
        return $null
    }
    Remove-Item $tmpBody -ErrorAction SilentlyContinue
    if (-not $rawJson -or $rawJson -match '429|Too Many Requests') {
        Write-TaskLog "ERROR" "Cost Management query ($label) still failing (429) after 5 retries."
        return $null
    }

    try {
        $parsed = $rawJson | ConvertFrom-Json
    } catch {
        Write-TaskLog "ERROR" "Cost Management response parse failed ($label): $rawJson"
        if ($Required) { exit 1 }
        return $null
    }

    return @{ Raw = $rawJson; Result = $parsed }
}

# --- Query #1: by ServiceName (existing axis -> by_service) -------------------
# giip #1919: no longer -Required / hard exit(1) on failure. A full 429 exhaustion
# used to kill the ENTIRE run (all three axes) even though the ResourceGroupName
# axes below already had carry-forward (giip #1028/#1067) -- real incident: 5 of
# the last 20 days (8/17, 8/26, 8/30, 8/31, 9/2) lost the whole day's KVS update
# this way. Same carry-forward pattern as the RG axes is applied in the Summarize
# section below (Get-PreviousAzureCostValue, defined further down, is shared
# across all three axes and only fetches KVS once).
$svcQ = Invoke-CmQuery -GroupDimensions @("ServiceName")

$rawJson = $null
$rows    = @()
$iSvc = -1; $iCost = -1; $iCur = -1
if ($svcQ) {
    $rawJson = $svcQ.Raw
    $result  = $svcQ.Result
    $cols = @($result.properties.columns.name)
    $rows = @($result.properties.rows)

    $iCost = [array]::IndexOf($cols, "PreTaxCost")
    $iSvc  = [array]::IndexOf($cols, "ServiceName")
    $iCur  = [array]::IndexOf($cols, "Currency")
    if ($iCost -lt 0) { Write-TaskLog "ERROR" "Unexpected response shape (no PreTaxCost column)."; exit 1 }

    # --- Save raw JSON (UTF-8, no BOM) — service-axis dump is the canonical raw ----
    # 파일명은 **데이터 기준일**(전날) 기준 — 00:00 실행분이 만드는 산출물이므로 실행일보다
    # 하루 앞선 날짜로 모인다(giip #7855). 실행 시각은 로그에 함께 남긴다.
    if (-not $OutFile) {
        $azDir = Join-Path $AgentRoot "..\giipLogs\azure"
        if (-not (Test-Path $azDir)) { New-Item -Path $azDir -ItemType Directory -Force | Out-Null }
        $OutFile = Join-Path $azDir ("azure_cost_{0}_{1}.json" -f $subId, $dataDate.ToString("yyyyMMdd"))
    }
    [System.IO.File]::WriteAllText($OutFile, $rawJson, $utf8NoBom)
    Write-TaskLog "INFO" "Saved raw cost JSON ($($rows.Count) service rows) -> $OutFile (데이터 기준일 $($dataDate.ToString('yyyy-MM-dd')), 실행 $($today.ToString('yyyy-MM-dd HH:mm:ss')))"
} else {
    Write-TaskLog "WARN" "ServiceName query failed after retries; attempting carry-forward from last KVS record (giip #1919)."
}

# --- Carry-forward helper (giip #1028) -----------------------------------------
# giip #873 stopped a 429 on the RG axes from exit 1'ing and losing the whole run's
# data. But it still pushes an EMPTY by_resource_group/by_resource_group_service to
# the SAME KVS coordinate the azure-cost page reads (KVSFactorLast = latest record
# only) -- so a persistent 429 day silently blanks the "리소스 그룹별" tab even though
# yesterday's RG breakdown is still perfectly valid (real incident: lssn 71197,
# 2026-08-11 06:00 run, 10 retries/~11min across both RG queries, all 429).
# Fix: when an RG-axis query is exhausted, fetch the last-known-good KVS record and
# carry its RG-axis arrays forward (tagged with *_stale_since = the ORIGINAL
# collection time of that data, not today) instead of overwriting good data with [].
$prevKvsValue = $null
$prevKvsFetchAttempted = $false
function Get-PreviousAzureCostValue {
    if ($script:prevKvsFetchAttempted) { return $script:prevKvsValue }
    $script:prevKvsFetchAttempted = $true
    try {
        $jsonData = (@{ kType = "lssn"; kKey = "$($Config.lssn)"; kFactor = $Factor } | ConvertTo-Json -Compress)
        $resp = Invoke-GiipApiV2 -Config $Config -CommandText "KVSFactorLast kType kKey kFactor" -JsonData $jsonData -RawList
        $rec = if ($resp -and $resp.data -and @($resp.data).Count -gt 0) { @($resp.data)[0] } else { $null }
        if (-not $rec -or -not $rec.kValue) { $script:prevKvsValue = $null; return $null }
        $script:prevKvsValue = ($rec.kValue | ConvertFrom-Json)
    } catch {
        Write-TaskLog "WARN" "Fetching previous KVS record for RG carry-forward failed: $($_.Exception.Message)"
        $script:prevKvsValue = $null
    }
    return $script:prevKvsValue
}

# --- Query #2: by ResourceGroupName (new axis -> by_resource_group) -----------
# Feeds giipv3 azure-cost page (by_resource_group[{resource_group,cost}] + resource_group_count).
# Optional (giip #873): if this axis keeps failing (429 exhausted), degrade to an
# empty axis and still push the service-axis data already collected above, instead
# of exit 1'ing and losing everything for the day.
$rgQ = Invoke-CmQuery -GroupDimensions @("ResourceGroupName")

$byResourceGroup = @()
if ($rgQ) {
    $rgResult = $rgQ.Result
    $rgCols   = @($rgResult.properties.columns.name)
    $rgRows   = @($rgResult.properties.rows)
    $iRgCost  = [array]::IndexOf($rgCols, "PreTaxCost")
    $iRg      = [array]::IndexOf($rgCols, "ResourceGroupName")
    if ($iRg -lt 0) { $iRg = [array]::IndexOf($rgCols, "ResourceGroup") }  # API shape fallback

    if ($iRgCost -ge 0) {
        $rgList = foreach ($row in $rgRows) {
            $rgName = if ($iRg -ge 0 -and $row[$iRg]) { [string]$row[$iRg] } else { "" }
            [PSCustomObject]@{
                resource_group = if ($rgName) { $rgName } else { "(unassigned)" }  # costs with no RG
                cost           = [math]::Round([double]$row[$iRgCost], 4)
            }
        }
        $byResourceGroup = @($rgList | Sort-Object cost -Descending)
    } else {
        Write-TaskLog "WARN" "ResourceGroupName query returned no PreTaxCost column; by_resource_group left empty."
    }
} else {
    Write-TaskLog "WARN" "ResourceGroupName query failed after retries; attempting carry-forward from last KVS record (service-axis data still pushed)."
    $prevForRg = Get-PreviousAzureCostValue
    $prevRgList = @($prevForRg.by_resource_group)
    if ($prevForRg -and $prevRgList.Count -gt 0) {
        $byResourceGroup = $prevRgList
        $rgStaleSince = if ($prevForRg.by_resource_group_stale_since) { $prevForRg.by_resource_group_stale_since } else { $prevForRg.collected_at }
        Write-TaskLog "WARN" "Carried forward $($byResourceGroup.Count) resource-group rows from $rgStaleSince (429 exhausted for today's run)."
    } else {
        # giip #1067: no prior KVS record to carry forward (new csn/subscription, or first
        # collection ever exhausted 429) -- by_resource_group is genuinely empty *because the
        # query failed*, not because the subscription has zero RG cost. Flag it so the page
        # can tell "수집 실패" apart from "정상적으로 0건"(real incident: lssn 71197, 2026-08-13
        # 06:06:50, this exact branch hit in production).
        $rgCollectionFailed = $true
        Write-TaskLog "WARN" "No previous by_resource_group available to carry forward; by_resource_group left empty for this run."
    }
}
Write-TaskLog "INFO" "Collected $($byResourceGroup.Count) resource-group rows."

# --- Query #3: by ResourceGroupName + ServiceName (cross axis, giip #766) -----
# Matches the Azure Portal Cost Analysis view ("group by resource group, then
# service"): for each RG, the list of services and their cost. A single query
# with a 2-entry grouping array returns both dimensions per row (Query - Usage
# REST API: grouping accepts up to 2 dimensions), so no extra per-RG calls or
# 429 risk are introduced versus the by_resource_group axis above.
# Optional (giip #873): same graceful-degradation treatment as query #2.
$rgSvcQ = Invoke-CmQuery -GroupDimensions @("ResourceGroupName", "ServiceName")

$byResourceGroupService = @()
if ($rgSvcQ) {
    $rgSvcResult = $rgSvcQ.Result
    $rgSvcCols   = @($rgSvcResult.properties.columns.name)
    $rgSvcRows   = @($rgSvcResult.properties.rows)
    $iRgSvcCost  = [array]::IndexOf($rgSvcCols, "PreTaxCost")
    $iRgSvcRg    = [array]::IndexOf($rgSvcCols, "ResourceGroupName")
    if ($iRgSvcRg -lt 0) { $iRgSvcRg = [array]::IndexOf($rgSvcCols, "ResourceGroup") }  # API shape fallback
    $iRgSvcSvc   = [array]::IndexOf($rgSvcCols, "ServiceName")

    if ($iRgSvcCost -ge 0) {
        $rgSvcFlat = foreach ($row in $rgSvcRows) {
            $rgName  = if ($iRgSvcRg -ge 0 -and $row[$iRgSvcRg]) { [string]$row[$iRgSvcRg] } else { "" }
            $svcName = if ($iRgSvcSvc -ge 0 -and $row[$iRgSvcSvc]) { [string]$row[$iRgSvcSvc] } else { "All" }
            [PSCustomObject]@{
                resource_group = if ($rgName) { $rgName } else { "(unassigned)" }
                service        = $svcName
                cost           = [math]::Round([double]$row[$iRgSvcCost], 4)
            }
        }
        $rgGroups = @($rgSvcFlat | Group-Object resource_group)

        $rgSvcSummaries = foreach ($grp in $rgGroups) {
            $svcRows = @($grp.Group | Sort-Object cost -Descending)
            $rgTotal = [math]::Round((($svcRows | Measure-Object cost -Sum).Sum), 4)
            [PSCustomObject]@{
                resource_group = $grp.Name
                cost           = $rgTotal
                service_count  = $svcRows.Count
                services       = @($svcRows | Select-Object service, cost)
            }
        }
        $byResourceGroupService = @($rgSvcSummaries | Sort-Object cost -Descending)
    } else {
        Write-TaskLog "WARN" "ResourceGroupName+ServiceName query returned no PreTaxCost column; by_resource_group_service left empty."
    }
} else {
    Write-TaskLog "WARN" "ResourceGroupName+ServiceName query failed after retries; attempting carry-forward from last KVS record (service-axis data still pushed)."
    $prevForRgSvc = Get-PreviousAzureCostValue
    $prevRgSvcList = @($prevForRgSvc.by_resource_group_service)
    if ($prevForRgSvc -and $prevRgSvcList.Count -gt 0) {
        $byResourceGroupService = $prevRgSvcList
        $rgSvcStaleSince = if ($prevForRgSvc.by_resource_group_service_stale_since) { $prevForRgSvc.by_resource_group_service_stale_since } else { $prevForRgSvc.collected_at }
        Write-TaskLog "WARN" "Carried forward $($byResourceGroupService.Count) resource-group x service groups from $rgSvcStaleSince (429 exhausted for today's run)."
    } else {
        # giip #1067: same "no prior value to carry forward" case as the RG axis above.
        $rgSvcCollectionFailed = $true
        Write-TaskLog "WARN" "No previous by_resource_group_service available to carry forward; by_resource_group_service left empty for this run."
    }
}
Write-TaskLog "INFO" "Collected $($byResourceGroupService.Count) resource-group x service groups."

# --- Summarize (this becomes kValue) -----------------------------------------
$svcStaleSince = $null
if ($svcQ) {
    $services = foreach ($row in $rows) {
        [PSCustomObject]@{
            service = if ($iSvc -ge 0) { $row[$iSvc] } else { "All" }
            cost    = [math]::Round([double]$row[$iCost], 4)
        }
    }
    $services = @($services | Sort-Object cost -Descending)
    $total = 0.0
    foreach ($row in $rows) { $total += [double]$row[$iCost] }
    $currency = if ($rows.Count -gt 0 -and $iCur -ge 0) { $rows[0][$iCur] } else { $null }
} else {
    # giip #1919: ServiceName axis 429-exhausted -- carry forward by_service /
    # total_pretax_cost / currency from the last KVS record (same helper the RG
    # axes use below; by this point it may already be cached from a prior call).
    $prevForSvc  = Get-PreviousAzureCostValue
    $prevSvcList = @($prevForSvc.by_service)
    if ($prevForSvc -and $prevSvcList.Count -gt 0) {
        $services = $prevSvcList
        $total    = $prevForSvc.total_pretax_cost
        $currency = $prevForSvc.currency
        $svcStaleSince = if ($prevForSvc.by_service_stale_since) { $prevForSvc.by_service_stale_since } else { $prevForSvc.collected_at }
        Write-TaskLog "WARN" "Carried forward $($services.Count) service rows (total=$total $currency) from $svcStaleSince (429 exhausted for today's run)."
    } else {
        # No prior KVS record to carry forward (new csn/subscription, or first
        # collection ever exhausted 429) -- nothing usable to push, so abort the
        # run rather than push an empty/wrong total (same principle as the RG
        # axes' "no previous value" branch below).
        Write-TaskLog "ERROR" "ServiceName query failed (429 exhausted) and no previous by_service KVS value to carry forward. Aborting."
        exit 1
    }
}

$summary = [PSCustomObject]@{
    subscription_id      = $subId
    subscription_name    = $subName
    period               = $periodLabel
    currency             = $currency
    total_pretax_cost    = [math]::Round($total, 4)
    service_count        = $services.Count
    by_service           = $services
    resource_group_count = $byResourceGroup.Count
    by_resource_group    = $byResourceGroup
    by_resource_group_service = $byResourceGroupService
    # giip #7855: collected_at 은 이제 **스냅샷의 데이터 기준 시각**(= 데이터 기준일의 종료 시각,
    # 24:00 KST) 이다. 실행 시각(다음 날 00:00)이 아니라 "이 값이 어느 날까지의 누적인가" 를 뜻한다.
    #   - 스냅샷 행의 날짜(tAzureCostSnapshot.collectedDate = tKVS.kRegdt UTC 날짜)와 같은 날이 되고,
    #   - 페이지 "월말 예상" 배수(그달 총일수 ÷ collected_at 의 일, spec §12.7)가 올바른 경과일수가 되며,
    #   - MQE 일일 증감 보고의 기준일(= 보고 대상 날짜)이 하루의 사용량과 정확히 일치한다.
    # 실제 push 시각은 tKVS.kRegdt(UTC) 와 수집 로그(azure_cost_task_*.log)에 남는다.
    collected_at         = $dataCutoff.ToString("s")
}
# giip #1028/#1919: mark axis fields as carried-forward from an earlier run (429
# exhausted today) so the KVS record is honest about *when* that data is from,
# instead of silently implying it was collected at $today like everything else.
if ($svcStaleSince) { $summary | Add-Member -NotePropertyName "by_service_stale_since" -NotePropertyValue $svcStaleSince }
if ($rgStaleSince) { $summary | Add-Member -NotePropertyName "by_resource_group_stale_since" -NotePropertyValue $rgStaleSince }
if ($rgSvcStaleSince) { $summary | Add-Member -NotePropertyName "by_resource_group_service_stale_since" -NotePropertyValue $rgSvcStaleSince }
# giip #1067: 429 exhausted AND no previous KVS value existed to carry forward -- the axis
# is empty because collection failed, not because there is genuinely nothing to report.
if ($rgCollectionFailed) { $summary | Add-Member -NotePropertyName "by_resource_group_collection_failed" -NotePropertyValue $true }
if ($rgSvcCollectionFailed) { $summary | Add-Member -NotePropertyName "by_resource_group_service_collection_failed" -NotePropertyValue $true }

# --- giip #2604: 일일 증감 보고용 "직전 수집분" 확보 ---------------------------
# ⚠️ 반드시 KVS push **이전에** 가져와야 한다. push 후에는 KVSFactorLast 가 오늘 값이라
# 비교 대상이 사라진다(KVSFactorLast 는 최신 1건만 준다).
# Get-PreviousAzureCostValue 는 내부 캐시가 있어, 위 carry-forward 경로에서 이미
# 조회했다면 API 호출이 추가로 나가지 않는다.
$prevSummaryForReport = $null
$mqeReportSuppressed = $false
if (-not $SkipMqeReport) {
    $prevSummaryForReport = Get-PreviousAzureCostValue
    if ($null -eq $prevSummaryForReport) {
        Write-TaskLog "WARN" "직전 KVS 레코드가 없어 일일 증감 보고는 '비교 불가'로 등록된다(최초 실행이거나 조회 실패). 0 으로 치지 않는다."
    } else {
        # giip #7855: 시각 기준 전환(09:30 → 00:00) 1회성 예외. 직전 레코드의 기준일이
        # "이번 데이터 기준일의 전날"보다도 뒤라면(구 스케줄의 잔여 레코드) 두 값의 기준이 달라
        # 증감이 성립하지 않는다 — 음수 증감(감소)을 보고하지 않고 그날 보고를 생략한다.
        $prevCollectedAt = $null
        try { $prevCollectedAt = [datetime]::Parse([string]$prevSummaryForReport.collected_at, [cultureinfo]::InvariantCulture) } catch { $prevCollectedAt = $null }
        if ($prevCollectedAt -and $prevCollectedAt.Date -gt $dataDate.AddDays(-1)) {
            $mqeReportSuppressed = $true
            Write-TaskLog "WARN" ("직전 KVS 레코드의 기준일({0}) 이 이번 데이터 기준일({1}) 의 전날보다 뒤이다 — 시각 기준 전환(09:30 → 00:00) 1회성 예외이므로 이번 실행의 증감 보고를 생성하지 않는다." -f $prevCollectedAt.ToString("yyyy-MM-dd"), $dataDate.ToString("yyyy-MM-dd"))
        }
    }
}

# --- giip #2604: 이번 요약(kValue)을 날짜별 스냅샷으로 남긴다 ------------------
# tKVS 는 pAdmCleanTable(기본 34일)이 주기 삭제하고 KVSFactorLast 는 최신 1건만 준다.
# 수동 재발송·사후 검증(giipscripts/azure-cost-report-mqe.ps1)이 쓸 원본을 남겨 둔다.
try {
    # 파일명 = 데이터 기준일 (전날) — 스냅샷 행(tAzureCostSnapshot.collectedDate)과 같은 날짜 기준.
    $summarySnapshot = Join-Path $AzLogDir ("azure_cost_summary_{0}_{1}.json" -f $Factor, $dataDate.ToString("yyyyMMdd"))
    [System.IO.File]::WriteAllText($summarySnapshot, ($summary | ConvertTo-Json -Depth 10), $utf8NoBom)
    Write-TaskLog "INFO" "Saved summary snapshot -> $summarySnapshot (데이터 기준일 $($dataDate.ToString('yyyy-MM-dd')))"
} catch {
    Write-TaskLog "WARN" "Summary snapshot save failed: $($_.Exception.Message)"
}

# --- Push to GIIP KVS --------------------------------------------------------
# 스냅샷 행 날짜는 push 시각의 UTC 날짜(tKVS.kRegdt → CAST(kRegdt AS date)) 로 정해지므로,
# push 가 안전 창 밖으로 밀리면 행 날짜가 데이터 기준일과 달라진다(전일/전월 최종 확정 기능이
# 동작하지 않음). push 직전에 실제 시각으로 확인해 남긴다.
$pushUtcDate = (Get-Date).ToUniversalTime().Date
if ($pushUtcDate -ne $dataDate) {
    Write-TaskLog "WARN" ("KVS push 시각의 UTC 날짜({0}) 가 데이터 기준일({1}) 과 다르다 — 스냅샷 행 날짜가 실행일로 기록될 수 있다(전일/전월 최종 확정 미작동). 실행이 09:00 KST 이후로 밀렸는지 확인할 것." -f $pushUtcDate.ToString("yyyy-MM-dd"), $dataDate.ToString("yyyy-MM-dd"))
}
Write-TaskLog "INFO" ("Pushing azure_cost to KVS (lssn={0}, total={1} {2}, 데이터 기준일={3}, 실행={4})." -f $Config.lssn, $summary.total_pretax_cost, $currency, $dataDate.ToString("yyyy-MM-dd"), $today.ToString("yyyy-MM-dd HH:mm:ss"))
$resp = Invoke-GiipKvsPut -Config $Config -Type "lssn" -Key "$($Config.lssn)" -Factor $Factor -Value $summary

if ($resp -and ($resp.RstVal -eq "200" -or $resp.RstVal -eq 200)) {
    Write-TaskLog "INFO" "Azure cost uploaded successfully."

    # giip #1956: tKVS는 pAdmCleanTable(@dterm 기본 34일)이 아카이브 없이 주기 삭제한다. push 직후
    # 즉시 tAzureCostSnapshot(장기 보관 겸 조회 전용 테이블)에 반영해 34일 삭제 전 유실을 막는다.
    # 실패해도 조회 SP(pApiAzureCostbyAK 등)가 tKVS raw fallback으로 즉시 복구 가능하므로 WARN만 남기고
    # 이 스크립트 자체의 성공/실패(exit code)에는 영향을 주지 않는다.
    #
    # giip #2610: 판정부는 "RstVal 이 200 이 아니다"와 "RstVal 이 응답에 아예 없다"를
    # 반드시 구분해서 로그에 남긴다.
    #   2026-09-07~09-16 10일 연속으로 `RstVal=`(빈 문자열) WARN 이 찍혔는데, 실제로는 동기화가
    #   성공하고 있었다. 원인은 서버 SP(pApiAzureCostSnapshotSyncbySk)가 결과셋을 2개 반환했고
    #   giipApi 직렬화 계층이 **첫 번째 결과셋만** data 로 내보내 RstVal 이 응답에서 통째로
    #   사라진 것이다(SP 쪽은 giipdb PR 에서 단일 결과셋으로 수정함).
    #   PowerShell 은 없는 속성 접근에 예외 없이 $null 을 주므로 "$syncResp.RstVal" 이 빈
    #   문자열로 보간됐고, 그래서 "실패했는데 코드가 안 찍힌 것"과 구분이 안 됐다.
    #   → RstVal 이 없으면 응답 원문을 함께 남겨, 다음에 계약이 또 어긋나도 로그만 보고
    #     원인을 알 수 있게 한다.
    try {
        $syncJson = (@{ lssn = "$($Config.lssn)" } | ConvertTo-Json -Compress)
        $syncResp = Invoke-GiipApiV2 -Config $Config -CommandText "AzureCostSnapshotSync lssn" -JsonData $syncJson
        $syncRst = if ($syncResp) { $syncResp.RstVal } else { $null }
        if ($null -ne $syncRst -and "$syncRst" -eq "200") {
            $mergedInfo = if ($null -ne $syncResp.mergedRows) { " (mergedRows=$($syncResp.mergedRows))" } else { "" }
            Write-TaskLog "INFO" "Azure cost snapshot sync (tAzureCostSnapshot) succeeded.$mergedInfo"
        } else {
            $srv = if (-not $syncResp) {
                "no-response"
            } elseif ($null -eq $syncRst) {
                # 응답은 왔는데 RstVal 이 없다 = 서버 응답 계약 위반. 원문을 남긴다.
                $dump = try { ($syncResp | ConvertTo-Json -Compress -Depth 4) } catch { "$syncResp" }
                if ($dump.Length -gt 500) { $dump = $dump.Substring(0, 500) + "...(truncated)" }
                "missing-RstVal; response=$dump"
            } else {
                "$syncRst"
            }
            Write-TaskLog "WARN" "Azure cost snapshot sync failed (RstVal=$srv) -- tKVS push already succeeded, read-path raw fallback will cover the gap."
        }
    } catch {
        Write-TaskLog "WARN" "Azure cost snapshot sync threw: $($_.Exception.Message) -- tKVS push already succeeded, read-path raw fallback will cover the gap."
    }

    # giip #2604: 직전 수집 대비 증감 보고서를 MQE(tMQLog, cSn 은 SK 로 결정됨)에 등록한다.
    # 10% (기본) 이상 증가면 제목이 "급증 경보"로 바뀐다. 미만이어도 매일 보고한다.
    # 등록 실패는 수집 실패가 아니므로 exit code 에는 영향을 주지 않는다(로그만 남긴다).
    if ($SkipMqeReport) {
        Write-TaskLog "INFO" "MQE 일일 증감 보고 건너뜀(-SkipMqeReport)."
    } elseif ($mqeReportSuppressed) {
        # giip #7855: 시각 기준 전환 1회성 예외 — 증감 보고 생략(위 WARN 에 사유 있음).
        Write-TaskLog "INFO" "MQE 일일 증감 보고 생략(직전 레코드 기준일 비교 불가 — 시각 기준 전환 예외)."
    } else {
        try {
            # giip #4209: -Lang 비우면 Send-AzureCostDeltaReport 가 MqeSk(=수신 csn)의
            # tCorp.cLang 을 조회해 그 언어로 보고서를 만든다(조회 실패 시 ko).
            $reportResult = Send-AzureCostDeltaReport -Config $Config -Current $summary -Previous $prevSummaryForReport `
                -ThresholdPercent $AlertThresholdPercent -Lssn "$($Config.lssn)" -To $MqeTo -Type $MqeType -Sk $MqeSk -Lang $MqeLang
            $rpt = $reportResult.Report
            $mqr = $reportResult.MqResult
            Write-TaskLog "INFO" ("MQE report built: comparable={0} alert={1} threshold={2}% lang={3} subject='{4}'" -f `
                $rpt.Comparable, $rpt.IsAlert, $reportResult.Threshold, $reportResult.Lang, $rpt.Subject)
            if ($mqr.Ok) {
                Write-TaskLog "INFO" "MQE report registered into tMQLog (mqSn=$($mqr.MqSn))."
            } elseif ($mqr.Skipped) {
                # RstVal 200 이지만 INSERT 되지 않았다 -- 절대 성공으로 취급하지 않는다.
                Write-TaskLog "WARN" "MQE report SKIPPED by duplicate gate (RstVal=200, mqSn=0): 같은 제목/수신처/csn 의 미발송 메시지가 이미 있다. 보고서는 등록되지 않았다."
            } else {
                Write-TaskLog "ERROR" "MQE report registration failed (RstVal=$($mqr.RstVal), RstMsg='$($mqr.RstMsg)'). KVS 적재 자체는 성공했으므로 수집은 정상 종료한다."
            }
        } catch {
            Write-TaskLog "ERROR" "MQE report threw: $($_.Exception.Message). KVS 적재 자체는 성공했으므로 수집은 정상 종료한다."
        }
    }

    exit 0
} else {
    $rv = if ($resp) { $resp.RstVal } else { "no-response" }
    Write-TaskLog "ERROR" "KVS put failed (RstVal=$rv)."
    exit 1
}

} catch {
    Write-TaskLog "ERROR" "Unhandled failure: $($_.Exception.Message)"
    exit 1
}
