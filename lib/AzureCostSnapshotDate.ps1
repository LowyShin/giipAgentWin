# ============================================================================
# AzureCostSnapshotDate.ps1
# Purpose : Azure 비용 스냅샷의 **날짜 귀속** 계산 (giip #7855, 2026-12-08).
#           수집기(giipscripts/azure-cost-put-win.ps1)가 KVS push 전에 이 함수를 호출해
#           "이 수집분이 어느 날짜의 행에 담기는가" 를 한 곳에서 결정한다.
#
# --- 왜 이 함수가 있는가 ----------------------------------------------------
# 스냅샷 행(tAzureCostSnapshot.lssn × collectedDate) 의 날짜는 DB 가 정한다:
#   pAzureCostSnapshotBuild.sql → CAST(tKVS.kRegdt AS date)
# 그리고 giipdb 는 Azure SQL 이라 tKVS.kRegdt(= GETDATE()) 는 **UTC** 다
# (giipdb Functions/fzonetime.sql 도 getdate() 를 UTC 로 취급한다:
#   @timestr AT TIME ZONE 'UTC' AT TIME ZONE 'Tokyo Standard Time').
# 따라서 "행 날짜 = push 시각의 UTC 날짜" 이고, 이 값을 payload 의 collected_at 과
# 일치시켜야 행 날짜와 payload 가 어긋나지 않는다(페이지 "월말 예상" 배수와
# MQE 일일 증감 보고의 기준일이 모두 collected_at 에 물린다 — spec §12.7).
#
# --- 날짜 귀속 표 (KST = UTC+9, 예약 00:00 KST) ------------------------------
#   실행 시각        UTC 시각        MonthToDate 가 가리키는 달   행 날짜(=UTC 날짜)  행이 담는 값
#   ---------------  -------------  ----------------------------  -----------------  -------------------
#   12/07 00:00 KST  12/06 15:00    12월 (UTC)                    12/06              12/06 까지 누적
#   12/31 00:00 KST  12/30 15:00    12월 (UTC)                    12/30              12/30 까지 누적
#   01/01 00:00 KST  12/31 15:00    **12월 (UTC, 아직 리셋 전)**   **12/31**          **12월 전체 = 전월 최종**
#   01/02 00:00 KST  01/01 15:00    1월 (UTC)                     01/01              01/01 까지 누적
#
#   01/01 실행분이 "전월 최종값"을 "전월 마지막 날 행"에 적는 것이 핵심이며,
#   #1919 류 오염(전월 누적을 새 달 1일자로 찍는 것)이 재발하지 않는 이유다.
#
# --- 세 가지 실행 상황 -------------------------------------------------------
#   1) 정시 실행(로컬 00:00~00:59): MonthToDate 를 그대로 쓴다. Azure 의 MonthToDate 는
#      UTC 달력 기준이라 이 시각(= 전날 15:00 UTC) 의 값이 곧 "전날 24:00 KST 까지 누적" 이다.
#      (Azure Portal Cost Analysis 의 MonthToDate 와 동일한 값 = 대조 기준)
#   2) 지연 실행(로컬 01:00~08:59, 예약 시각을 놓친 경우): MonthToDate 는 **새 날의 사용량**
#      까지 섞으므로, 질의 구간을 데이터 기준일의 종료 시점(데이터 기준일 24:00 KST)으로 고정한다.
#      그 값은 정시 실행분의 값과 동일하다(복구 경로로도 그대로 쓸 수 있다).
#      구간 끝이 미래 시각이 되지 않음을 확인했다(01:00~08:59 KST = 전날 16:00~23:00 UTC).
#   3) 안전 창 밖(로컬 09:00 이후): UTC 날짜가 실행일과 같아져 행 날짜가 "실행일"로 되돌아간다.
#      이때는 **MonthToDate(구 09:30 동작과 동일)** 로 두고 경고만 남긴다 — 구간을 고정해
#      "어제 값"을 "오늘 행"에 적는 것은 #1919 류 오염이므로 절대 하지 않는다.
# ============================================================================

function Get-AzureCostSnapshotDateContext {
    <#
    .SYNOPSIS
        스냅샷 1건의 날짜 귀속 정보를 계산한다(순수 함수 — 네트워크·DB 없음).
    .PARAMETER RunTime
        실행 시각(로컬). 기본 = Get-Date.
    .PARAMETER UtcOffsetHours
        실행 호스트의 UTC 오프셋 시간(KST/JST = 9). 0 이면 현재 머신 오프셋을 쓴다.
    .OUTPUTS
        PSCustomObject:
          DataDate          : 데이터 기준일(Date). 스냅샷 행 날짜와 동일 (= push 의 UTC 날짜).
          DataCutoffLocal  : 데이터 기준일의 종료 시각(로컬 23:59:59) — payload 의 collected_at.
          RunTimeLocal     : 실행 시각(로컬).
          RunDateUtc       : 실행 시각의 UTC 날짜(= tKVS.kRegdt 날짜 = 행 날짜).
          IsLateRun        : 예약 시각(00:00)이 아닌 실행인가(지연·수동 실행).
          IsSafeWindow     : 데이터 기준일이 "어제"(로컬)가 되는 시각 범위인가(00:00~08:59).
          IsLocalYesterday : 데이터 기준일이 로컬 기준 어제인가.
          IsMonthEnd       : 데이터 기준일이 그 달의 마지막 날인가(= 전월 최종 확정 행).
          UseFixedWindow   : 질의를 "데이터 기준일 종료시점 고정" 구간으로 바꿔야 하는가.
                             (지연 실행이면서 안전 창 안일 때만 true — 안전 창 밖이면 false:
                              그때는 구간을 고정하면 '어제 값'을 '오늘 행'에 적게 되어
                              #1919 류 오염이 된다.)
          MonthToDateMonth : 이 실행 시점의 UTC MonthToDate 가 가리키는 달("yyyy-MM").
          WindowFrom       : 고정 구간 시작(UTC ISO8601) — 데이터 기준일의 UTC 월 시작.
          WindowTo         : 고정 구간 끝(UTC ISO8601) — 데이터 기준일의 로컬 24:00.
    #>
    [CmdletBinding()]
    param(
        [datetime]$RunTime = (Get-Date),
        [int]$UtcOffsetHours = 0
    )

    if ($UtcOffsetHours -eq 0) {
        $UtcOffsetHours = [int][math]::Round(((Get-Date) - (Get-Date).ToUniversalTime()).TotalHours)
    }

    # UTC 변환은 머신 TZ 의존을 없애기 위해 오프셋으로 직접 계산한다(테스트 재현성).
    $utc = $RunTime.AddHours(-$UtcOffsetHours)
    $dataDate = $utc.Date

    # 데이터 기준일의 로컬 종료(= UTC 로 데이터 기준일 + (24 - 오프셋) 시간).
    # KST(오프셋 9) 면 데이터 기준일 15:00 UTC = 그날 24:00 KST.
    $endHourUtc = 24 - $UtcOffsetHours

    $isLateRun    = ($RunTime.Hour -ne 0)
    $isSafeWindow = ($RunTime.Hour -lt $UtcOffsetHours)

    [PSCustomObject]@{
        DataDate         = $dataDate
        DataCutoffLocal  = $dataDate.AddHours(23).AddMinutes(59).AddSeconds(59)
        RunTimeLocal     = $RunTime
        RunDateUtc       = $utc.Date
        IsLateRun        = $isLateRun
        IsSafeWindow     = $isSafeWindow
        IsLocalYesterday = ($dataDate -eq $RunTime.Date.AddDays(-1))
        IsMonthEnd       = ($dataDate.Day -eq [datetime]::DaysInMonth($dataDate.Year, $dataDate.Month))
        UseFixedWindow   = ($isLateRun -and $isSafeWindow)
        MonthToDateMonth = $utc.ToString("yyyy-MM")
        WindowFrom       = ("{0}-01T00:00:00+00:00" -f $dataDate.ToString("yyyy-MM"))
        WindowTo         = ("{0}T{1:00}:00:00+00:00" -f $dataDate.ToString("yyyy-MM-dd"), $endHourUtc)
    }
}
