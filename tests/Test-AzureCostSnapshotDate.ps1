# tests/Test-AzureCostSnapshotDate.ps1 - giip #7855
#
# Azure 비용 스냅샷의 **날짜 귀속 모델**을 검증한다.
#   1) 00:00 KST 실행 → 데이터 기준일 = 전날(KST), MonthToDate 가 가리키는 달 = 그 달
#      → 스냅샷 행(tAzureCostSnapshot.collectedDate = tKVS.kRegdt UTC 날짜) 이 전날 날짜로 찍힌다.
#   2) 1일 00:00 실행 → 데이터 기준일 = **전월 마지막 날** 이고 MonthToDate 도 여전히 전월
#      → 전월 최종값이 전월 마지막 날 행에 적힌다(#1919 류 오염 재발 방지).
#   3) 지연 실행(00:00 아님, 안전 창 안) → 구간이 데이터 기준일 종료시점(24:00 KST)으로 고정되고,
#      그 값은 00:00 실행분의 값과 같다(복구 경로로 재사용 가능).
#   4) 09:00 KST 이후 실행 → 안전 창 밖(데이터 기준일 = 실행일). **구간을 고정하지 않는다**
#      ("어제 값"을 "오늘 행"에 적으면 #1919 류 오염이 된다) — 경고 대상.
#   5) collected_at = 데이터 기준일의 종료 시각(24:00 KST) — 행 날짜와 payload 가 일치.
#   6) 수집기(azure-cost-put-win.ps1)의 -AtTime 기본값이 "00:00" 이고 09:00 KST 미만인가.
#
# 순수 계산 함수만 검증한다(네트워크·DB·Azure 없음).
# 스타일 참고: tests/Test-AzureCostReport-I18n.ps1 - 단순 assert + PASS/FAIL 카운트 + 종료 코드.
# 실행: pwsh -NoProfile -File tests/Test-AzureCostSnapshotDate.ps1
#       (Windows: powershell -NoProfile -File tests\Test-AzureCostSnapshotDate.ps1)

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
        Write-Host "  [FAIL] $Desc"
        Write-Host "         expected: $Expected"
        Write-Host "         actual  : $Actual"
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

# --- source the script under test ---------------------------------------------
. (Join-Path $RepoRoot "lib/AzureCostSnapshotDate.ps1")

# 호스트(KST/JST = UTC+9) 기준. 모든 시각은 "로컬(KST)" 로 표기한다.
$OFFSET = 9

function Get-Ctx {
    param([string]$LocalTime)
    $t = [datetime]::Parse($LocalTime, [cultureinfo]::InvariantCulture)
    return Get-AzureCostSnapshotDateContext -RunTime $t -UtcOffsetHours $OFFSET
}

Write-Host "=== 1) 00:00 KST 실행 → 데이터 기준일 = 전날, MonthToDate = 그 달 ==="
$ctx = Get-Ctx "2026-12-07T00:00:00"
Assert-Eq "12/07 00:00 실행의 데이터 기준일 = 12/06" "2026-12-06" $ctx.DataDate.ToString("yyyy-MM-dd")
Assert-Eq "12/07 00:00 실행의 MonthToDate 달 = 2026-12" "2026-12" $ctx.MonthToDateMonth
Assert-Eq "12/07 00:00 실행의 UTC 날짜(=행 날짜) = 12/06" "2026-12-06" $ctx.RunDateUtc.ToString("yyyy-MM-dd")
Assert-True "데이터 기준일이 로컬 기준 어제" $ctx.IsLocalYesterday
Assert-True "지연 실행 아님" (-not $ctx.IsLateRun)
Assert-True "안전 창 안(09:00 KST 미만)" $ctx.IsSafeWindow
Assert-Eq "데이터 기준일의 달 == MonthToDate 달 (월 오염 없음)" $ctx.DataDate.ToString("yyyy-MM") $ctx.MonthToDateMonth
Assert-True "정시 실행이라 구간 고정 안 함(MonthToDate 그대로)" (-not $ctx.UseFixedWindow)
Assert-Eq "collected_at = 데이터 기준일 종료 시각(24:00 KST)" "2026-12-06T23:59:59" $ctx.DataCutoffLocal.ToString("yyyy-MM-ddTHH:mm:ss")
Assert-True "데이터 기준일이 그 달의 마지막 날이 아님" (-not $ctx.IsMonthEnd)

Write-Host "=== 2) 1일 00:00 실행 → 전월 마지막 날 행 + 전월 최종값 (#1919 방지) ==="
$ctx = Get-Ctx "2027-01-01T00:00:00"
Assert-Eq "01/01 00:00 실행의 데이터 기준일 = 2026-12-31" "2026-12-31" $ctx.DataDate.ToString("yyyy-MM-dd")
Assert-Eq "01/01 00:00 실행의 MonthToDate 달 = 2026-12 (UTC 월 미리셋)" "2026-12" $ctx.MonthToDateMonth
Assert-Eq "행 날짜(=UTC 날짜) = 2026-12-31 (전월 마지막 날)" "2026-12-31" $ctx.RunDateUtc.ToString("yyyy-MM-dd")
Assert-Eq "데이터 기준일이 그 달의 마지막 날 = 전월 최종 행" ([datetime]::new(2026,12,31).Day) $ctx.DataDate.Day
Assert-True "데이터 기준일이 그 달의 마지막 날 플래그" $ctx.IsMonthEnd
Assert-Eq "데이터 기준일의 달 == MonthToDate 달 (전월 합계가 새 달로 넘어가지 않음)" $ctx.DataDate.ToString("yyyy-MM") $ctx.MonthToDateMonth
Assert-True "데이터 기준일이 로컬 기준 어제" $ctx.IsLocalYesterday
Assert-Eq "collected_at = 전월 마지막 날 종료 시각" "2026-12-31T23:59:59" $ctx.DataCutoffLocal.ToString("yyyy-MM-ddTHH:mm:ss")

Write-Host "=== 3) 익일 00:00 실행 → 신월 1일 행 시작 (전월 행과 이어짐) ==="
$ctx = Get-Ctx "2027-01-02T00:00:00"
Assert-Eq "01/02 00:00 실행의 데이터 기준일 = 2027-01-01" "2027-01-01" $ctx.DataDate.ToString("yyyy-MM-dd")
Assert-Eq "01/02 00:00 실행의 MonthToDate 달 = 2027-01" "2027-01" $ctx.MonthToDateMonth
Assert-Eq "데이터 기준일의 달 == MonthToDate 달" $ctx.DataDate.ToString("yyyy-MM") $ctx.MonthToDateMonth
Assert-True "데이터 기준일이 그 달의 마지막 날이 아님" (-not $ctx.IsMonthEnd)

Write-Host "=== 4) 지연 실행(00:00 아님, 안전 창 안) → 구간 고정, 값은 00:00 실행분과 동일 ==="
$late = Get-Ctx "2026-12-08T07:30:00"
Assert-True "지연 실행으로 판정" $late.IsLateRun
Assert-Eq "지연 실행의 데이터 기준일 = 2026-12-07" "2026-12-07" $late.DataDate.ToString("yyyy-MM-dd")
Assert-True "지연 실행도 데이터 기준일이 어제" $late.IsLocalYesterday
Assert-True "지연 실행도 안전 창 안" $late.IsSafeWindow
Assert-True "지연 실행은 구간 고정 사용" $late.UseFixedWindow
Assert-Eq "고정 구간 시작 = 데이터 기준일의 UTC 월 시작" "2026-12-01T00:00:00+00:00" $late.WindowFrom
Assert-Eq "고정 구간 끝 = 데이터 기준일 24:00 KST (= 15:00 UTC)" "2026-12-07T15:00:00+00:00" $late.WindowTo
$onTime = Get-Ctx "2026-12-08T00:00:00"
$onTimeUtc = $onTime.RunTimeLocal.AddHours(-$OFFSET).ToString("yyyy-MM-ddTHH:mm:ss")
$lateEndUtc = ([datetime]::Parse(($late.WindowTo -split "\+")[0])).ToString("yyyy-MM-ddTHH:mm:ss")
Assert-Eq "00:00 실행의 UTC 시각 = 고정 구간의 끝과 동일" $onTimeUtc $lateEndUtc
# 고정 구간의 끝이 미래 시각이 되지 않는다는 것(01:00~08:59 KST = 전날 16:00~23:00 UTC)
$lateNowUtc = $late.RunTimeLocal.AddHours(-$OFFSET)
Assert-True "고정 구간 끝이 현재 시각 이전(= 미래 아님)" ($lateEndUtc -le $lateNowUtc.ToString("yyyy-MM-ddTHH:mm:ss"))
Assert-Eq "collected_at 은 데이터 기준일 종료 시각(실행 시각과 무관)" "2026-12-07T23:59:59" $late.DataCutoffLocal.ToString("yyyy-MM-ddTHH:mm:ss")

Write-Host "=== 5) 09:00 KST 이후 실행 → 안전 창 밖(데이터 기준일 = 실행일, 구간 고정 안 함) ==="
$late2 = Get-Ctx "2026-12-08T14:00:00"
Assert-True "지연 실행으로 판정" $late2.IsLateRun
Assert-True "안전 창 밖" (-not $late2.IsSafeWindow)
Assert-Eq "데이터 기준일 = 실행일(구 09:30 동작과 동일)" "2026-12-08" $late2.DataDate.ToString("yyyy-MM-dd")
Assert-True "데이터 기준일이 어제가 아님" (-not $late2.IsLocalYesterday)
Assert-True "구간 고정 안 함('어제 값'을 '오늘 행'에 적지 않는다 = #1919 류 오염 방지)" (-not $late2.UseFixedWindow)

Write-Host "=== 6) 수집기 예약 시각 기본값 = 00:00 (09:00 KST 미만) ==="
$collector = Join-Path $RepoRoot "giipscripts/azure-cost-put-win.ps1"
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($collector, [ref]$null, [ref]$parseErrors)
Assert-Eq "수집기 파싱 오류 0건" 0 (@($parseErrors).Count)
$atTimeParam = $ast.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq "AtTime" }
Assert-True "-AtTime 파라미터 존재" ($null -ne $atTimeParam)
$atTimeDefault = "$($atTimeParam.DefaultValue.SafeGetValue())"
Assert-Eq "-AtTime 기본값 = 00:00" "00:00" $atTimeDefault
$atHour = [int]($atTimeDefault.Split(":")[0])
Assert-True "-AtTime 이 09:00 KST 미만 (안전 창)" ($atHour -lt 9)

Write-Host "=== 7) 수집기가 함수의 구간 고정 결정을 그대로 따른다 ==="
$src = Get-Content -Path $collector -Raw
Assert-True "수집기가 UseFixedWindow 로 분기한다" ($src.Contains('$dateCtx.UseFixedWindow'))
Assert-True "collected_at 이 DataCutoffLocal(=데이터 기준일 종료 시각) 이다" ($src.Contains('$dataCutoff.ToString("s")'))
Assert-True "collected_at 이 실행 시각($today) 이 아니다" (-not ($src -match 'collected_at\s*=\s*\$today'))

Write-Host ""
Write-Host ("PASS: {0}  FAIL: {1}" -f $script:PassCount, $script:FailCount)
if ($script:FailCount -gt 0) { exit 1 }
exit 0
