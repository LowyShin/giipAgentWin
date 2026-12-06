# ============================================================================
# giipAgentWin Library: CqeStatus
# Purpose: LSSN 별 CQE 상태를 한 번에 조회한다 (giip #7235 단위 4).
#
# 왜 필요한가 (giip #7235):
#   큐만 보면 "에이전트가 죽었다"와 "실행할 일이 없었다"를 구분할 수 없다.
#   단위 2 의 폴링 하트비트와 단위 3 의 워치독 기록이 KVS 에 쌓이므로, 그
#   기록을 **한 번에 읽어** 판정하면 된다.
#
# 읽는 KVS factor (kType='lssn', kKey=<lssn>):
#   - cqe_poll_heartbeat : 마지막 폴링 시각·미실행 건수·최대 대기 시간
#   - cqe_exec_log       : 마지막 실행 시작/종료 (giip #6993)
#   - cqe_watchdog       : 워치독의 최근 조치 (giip #7235 단위 3)
#
# 판정(verdict):
#   - ALIVE        : 하트비트가 임계값 이내 → 에이전트 살아 있음
#   - STALLED      : 하트비트가 임계값 초과 → 폴링 멈춤(사망/교착) 의심
#   - NO_HEARTBEAT : 하트비트 기록 자체가 없음 (기능 미적용 또는 첫 실행 전)
#   - RECOVERED    : 워치독이 이미 kill·재기동했고 아직 새 폴링이 오지 않음
#
# 이 라이브러리는 읽기 전용이다. 아무것도 쓰지 않는다.
# ============================================================================

if (-not (Get-Command Invoke-GiipKvsGet -ErrorAction SilentlyContinue)) {
    $__csScriptDir = Split-Path -Path $MyInvocation.MyCommand.Path -Parent
    $__csKvsPath = Join-Path $__csScriptDir "Kvs.ps1"
    if (Test-Path $__csKvsPath) { . $__csKvsPath }
}

if (-not (Get-Command Write-GiipLog -ErrorAction SilentlyContinue)) {
    function Write-GiipLog { param([string]$Level, [string]$Message) Write-Host "[$Level] $Message" }
}

# 시각 정규화 헬퍼(giip #7235). PowerShell 7 의 ConvertFrom-Json 은 ISO-8601
# 문자열을 DateTime 객체로 바꾸기 때문에, 시각을 문자열로 다루려면 정규화가
# 필요하다. Common.ps1 에 정의돼 있다.
if (-not (Get-Command ConvertTo-GiipUtcIsoString -ErrorAction SilentlyContinue)) {
    $__csCommonPath = Join-Path (Split-Path -Path $MyInvocation.MyCommand.Path -Parent) "Common.ps1"
    if (Test-Path $__csCommonPath) { . $__csCommonPath }
}

# 조회 대상 factor.
$Global:GiipCqeStatusPollFactor = "cqe_poll_heartbeat"
$Global:GiipCqeStatusExecFactor = "cqe_exec_log"
$Global:GiipCqeStatusWatchdogFactor = "cqe_watchdog"
# 하트비트 경과 임계값(초) 기본값 — 워치독(git #7235 단위 3)과 같은 값.
$Global:GiipCqeStatusDefaultStaleSec = 1800

# ---------------------------------------------------------------------------
# ConvertTo-CqeStatusValue - KVS kValue(JSON 문자열)를 객체로 바꾼다.
#
# PowerShell 7 의 ConvertFrom-Json 은 ISO-8601 처럼 보이는 문자열을 DateTime
# 객체로 바꾸므로, 시각 필드는 다시 UTC ISO-8601 문자열로 정규화한다.
# 반환: PSCustomObject 또는 $null.
# ---------------------------------------------------------------------------
function ConvertTo-CqeStatusValue {
    param($RawValue)

    if ($null -eq $RawValue) { return $null }
    $text = "$RawValue".Trim()
    if ($text -eq '') { return $null }
    try {
        $obj = $text | ConvertFrom-Json -ErrorAction Stop
    } catch {
        return $null
    }
    if ($null -eq $obj) { return $null }
    foreach ($field in @('ts', 'requestedAt')) {
        if ($obj.PSObject.Properties[$field]) {
            try { $obj.$field = ConvertTo-GiipUtcIsoString $obj.$field } catch {}
        }
    }
    return $obj
}

# ---------------------------------------------------------------------------
# Get-CqeStatusKvsRows - KVS 행 배열을 읽는다(오류 시 빈 배열).
# ---------------------------------------------------------------------------
function Get-CqeStatusKvsRows {
    param(
        $Config,
        [string]$Lssn,
        [string]$Factor
    )
    try {
        $rows = @(Invoke-GiipKvsGet -Config $Config -Type "lssn" -Key "$Lssn" -Factor $Factor -RawList)
        return $rows
    } catch {
        Write-GiipLog "WARN" "[CqeStatus] Failed to read '$Factor' (non-fatal): $($_.Exception.Message)"
        return @()
    }
}

# ---------------------------------------------------------------------------
# Get-CqeStatusSnapshot - LSSN 의 CQE 상태를 한 번에 읽어 모은다.
#
# 반환: @{ lssn; verdict; staleSec; lastPollAt; pollAgeSec; pollResult;
#        queuedCount; notExecutedCount; notExecutedTotal; maxWaitSec;
#        lastExecStartAt; lastExecMslsn; lastExecFinishAt; lastExecSuccess;
#        watchdogAction; watchdogReason; watchdogAt; watchdogRestartMethod;
#        watchdogSuccess; heartbeatFound; execFound; watchdogFound }
#
# 절대 throw 하지 않는다. 조회가 실패해도 스크립트가 죽지 않게 한다.
# ---------------------------------------------------------------------------
function Get-CqeStatusSnapshot {
    param(
        $Config,
        [string]$Lssn,
        [int]$StaleSec = 0
    )

    if ($StaleSec -le 0) { $StaleSec = $Global:GiipCqeStatusDefaultStaleSec }
    $now = (Get-Date).ToUniversalTime()

    $snapshot = [pscustomobject]@{
        lssn                = "$Lssn"
        verdict             = "UNKNOWN"
        staleSec            = $StaleSec
        queriedAt           = $now.ToString("yyyy-MM-ddTHH:mm:ssZ")
        lastPollAt          = ""
        pollAgeSec          = -1
        pollResult          = ""
        queuedCount         = -1
        notExecutedCount    = -1
        notExecutedTotal    = -1
        maxWaitSec          = -1
        lastExecStartAt     = ""
        lastExecMslsn       = ""
        lastExecFinishAt    = ""
        lastExecSuccess     = $null
        watchdogAction      = ""
        watchdogReason      = ""
        watchdogAt          = ""
        watchdogRestartMethod = ""
        watchdogSuccess     = $null
        heartbeatFound      = $false
        execFound           = $false
        watchdogFound       = $false
    }

    try {
        # 1) 폴링 하트비트 (최신 1건)
        $hbRows = @(Get-CqeStatusKvsRows -Config $Config -Lssn $Lssn -Factor $Global:GiipCqeStatusPollFactor)
        if ($hbRows.Count -gt 0) {
            $hb = ConvertTo-CqeStatusValue $hbRows[0].kValue
            if ($null -ne $hb) {
                $snapshot.heartbeatFound = $true
                $snapshot.lastPollAt = "$($hb.ts)"
                $snapshot.pollResult = "$($hb.pollResult)"
                $snapshot.queuedCount = [int]$hb.queuedCount
                $snapshot.notExecutedCount = [int]$hb.notExecutedCount
                $snapshot.notExecutedTotal = [int]$hb.notExecutedTotal
                $snapshot.maxWaitSec = [int]$hb.maxWaitSec

                $pollAt = ConvertTo-GiipUtcIsoString $hb.ts
                if (-not [string]::IsNullOrWhiteSpace($pollAt)) {
                    try {
                        $parsed = [datetime]::Parse($pollAt, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AdjustToUniversal -bor [Globalization.DateTimeStyles]::AssumeUniversal)
                        $snapshot.pollAgeSec = [int][Math]::Max(0, [Math]::Round(($now - $parsed).TotalSeconds))
                    } catch {
                        $snapshot.pollAgeSec = -1
                    }
                }
            }
        }

        # 2) 마지막 실행 (cqe_exec_log — 'start'/'finish' 이벤트)
        $execRows = @(Get-CqeStatusKvsRows -Config $Config -Lssn $Lssn -Factor $Global:GiipCqeStatusExecFactor)
        foreach ($row in $execRows) {
            $ev = ConvertTo-CqeStatusValue $row.kValue
            if ($null -eq $ev) { continue }
            $event = "$($ev.event)"
            if ($event -eq "start") {
                $snapshot.execFound = $true
                $snapshot.lastExecStartAt = "$($ev.ts)"
                $snapshot.lastExecMslsn = "$($ev.mslsn)"
                break
            }
            if ($event -eq "finish" -and -not $snapshot.execFound) {
                # 'start' 가 없으면 'finish' 로도 실행 시점은 알 수 있다.
                $snapshot.execFound = $true
                $snapshot.lastExecFinishAt = "$($ev.ts)"
                $snapshot.lastExecMslsn = "$($ev.mslsn)"
                $snapshot.lastExecSuccess = $ev.success
            }
        }
        # 'finish' 는 'start' 뒤에 오므로 두 번째 순회에서 'finish' 를 찾는다.
        if (-not [string]::IsNullOrWhiteSpace($snapshot.lastExecStartAt)) {
            foreach ($row in $execRows) {
                $ev = ConvertTo-CqeStatusValue $row.kValue
                if ($null -eq $ev) { continue }
                if ("$($ev.event)" -eq "finish" -and "$($ev.mslsn)" -eq $snapshot.lastExecMslsn) {
                    $snapshot.lastExecFinishAt = "$($ev.ts)"
                    $snapshot.lastExecSuccess = $ev.success
                    break
                }
            }
        }

        # 3) 워치독의 최근 조치
        $wdRows = @(Get-CqeStatusKvsRows -Config $Config -Lssn $Lssn -Factor $Global:GiipCqeStatusWatchdogFactor)
        if ($wdRows.Count -gt 0) {
            $wd = ConvertTo-CqeStatusValue $wdRows[0].kValue
            if ($null -ne $wd) {
                $snapshot.watchdogFound = $true
                $snapshot.watchdogAction = "$($wd.action)"
                $snapshot.watchdogReason = "$($wd.reason)"
                $snapshot.watchdogAt = "$($wd.ts)"
                $snapshot.watchdogRestartMethod = "$($wd.restartMethod)"
                $snapshot.watchdogSuccess = $wd.success
            }
        }

        # 4) 판정
        $snapshot.verdict = Get-CqeStatusVerdict -Snapshot $snapshot
    } catch {
        Write-GiipLog "WARN" "[CqeStatus] Unexpected failure (non-fatal): $($_.Exception.Message)"
        $snapshot.verdict = "UNKNOWN"
    }

    return $snapshot
}

# ---------------------------------------------------------------------------
# Get-CqeStatusVerdict - 스냅샷에서 판정을 낸다(순수 함수).
#
#   ALIVE        : 하트비트가 임계값 이내
#   NO_HEARTBEAT : 하트비트 기록 자체가 없음
#   RECOVERED    : 워치독이 조치했고 아직 새 폴링이 오지 않음
#   STALLED      : 하트비트 임계값 초과 (그리고 워치독이 아직 조치하지 않음)
# ---------------------------------------------------------------------------
function Get-CqeStatusVerdict {
    param($Snapshot)

    if ($null -eq $Snapshot) { return "UNKNOWN" }
    if (-not $Snapshot.heartbeatFound) { return "NO_HEARTBEAT" }
    if ($Snapshot.pollAgeSec -lt 0) { return "NO_HEARTBEAT" }
    if ($Snapshot.pollAgeSec -le $Snapshot.staleSec) { return "ALIVE" }

    # 임계값을 넘었다. 워치독이 이 하트비트보다 **나중에** 조치했다면
    # 재기동이 걸린 상태이고 아직 새 폴링이 오지 않은 것이다.
    if ($Snapshot.watchdogFound -and -not [string]::IsNullOrWhiteSpace("$($Snapshot.watchdogAt)")) {
        $wdAt = ConvertTo-GiipUtcIsoString $Snapshot.watchdogAt
        $hbAt = ConvertTo-GiipUtcIsoString $Snapshot.lastPollAt
        if (-not [string]::IsNullOrWhiteSpace($wdAt) -and (-not [string]::IsNullOrWhiteSpace($hbAt)) -and ($wdAt -gt $hbAt)) {
            return "RECOVERED"
        }
    }
    return "STALLED"
}

# ---------------------------------------------------------------------------
# Format-CqeStatusReport - 사람이 읽는 보고서 문자열을 만든다.
# ---------------------------------------------------------------------------
function Format-CqeStatusReport {
    param($Snapshot)

    if ($null -eq $Snapshot) { return "(상태 없음)" }

    $lines = @()
    $lines += "=== CQE 상태 조회 (lssn=$($Snapshot.lssn)) ==="
    $lines += "조회 시각(UTC)   : $($Snapshot.queriedAt)"
    $lines += "판정             : $($Snapshot.verdict)"

    $lines += ""
    $lines += "[폴링 하트비트]"
    if ($Snapshot.heartbeatFound) {
        $lines += "  마지막 폴링    : $($Snapshot.lastPollAt) (경과 $($Snapshot.pollAgeSec)초, 임계값 $($Snapshot.staleSec)초)"
        $lines += "  폴링 결과      : $($Snapshot.pollResult)"
        $lines += "  배급 건수      : $($Snapshot.queuedCount)"
        $lines += "  미실행 건수    : $($Snapshot.notExecutedCount) (누적 $($Snapshot.notExecutedTotal))"
        $lines += "  최대 대기 시간 : $($Snapshot.maxWaitSec)초"
    } else {
        $lines += "  (기록 없음) - 하트비트 기능이 아직 배포되지 않았거나 첫 실행 전일 수 있다."
    }

    $lines += ""
    $lines += "[마지막 실행]"
    if ($Snapshot.execFound) {
        $lines += "  실행 시작      : $($Snapshot.lastExecStartAt) (mslsn=$($Snapshot.lastExecMslsn))"
        if (-not [string]::IsNullOrWhiteSpace("$($Snapshot.lastExecFinishAt)")) {
            $lines += "  실행 종료      : $($Snapshot.lastExecFinishAt) (success=$($Snapshot.lastExecSuccess))"
        } else {
            $lines += "  실행 종료      : (기록 없음)"
        }
    } else {
        $lines += "  (기록 없음)"
    }

    $lines += ""
    $lines += "[워치독]"
    if ($Snapshot.watchdogFound) {
        $lines += "  최근 조치      : $($Snapshot.watchdogAction) / $($Snapshot.watchdogReason)"
        $lines += "  조치 시각      : $($Snapshot.watchdogAt)"
        $lines += "  재기동 방식    : $($Snapshot.watchdogRestartMethod)"
        $lines += "  조치 성공      : $($Snapshot.watchdogSuccess)"
    } else {
        $lines += "  (기록 없음) - 워치독이 아직 조치한 일이 없다."
    }

    return ($lines -join [Environment]::NewLine)
}
