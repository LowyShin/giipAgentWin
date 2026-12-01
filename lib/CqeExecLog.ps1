# ============================================================================
# giipAgentWin Library: CqeExecLog
# Purpose: CQE 실행의 상황별 이벤트를 tKVS 에 남긴다 (giip #6993).
#
# 왜 필요한가 (giip #6993):
#   DB(tMgmtQue)에는 "에이전트가 큐 항목을 가져갔다"는 사실만 남는다. 그 뒤
#   언제 실행을 시작했는지 · 어떻게 끝났는지 · 성공했는지는 어디에도 남지
#   않아서, "CQE 를 실행했는데 왜 결과가 안 보이는가"를 외부에서 확인할 방법이
#   없다(2026-12-01 실측: 실행 확인이 1분~12분 들쭉날쭉, '미실행' 으로 보이다
#   나중에 회수되는 사례 반복). 이 라이브러리는 mslsn 단위로
#   수신/시작/종료/출력등록 이벤트를 KVS 에 남겨 그 질문에 답한다.
#
# 기록 방식 — 레포의 기존 KVS 쓰기 경로를 그대로 따른다:
#   - 쓰기: lib/Kvs.ps1 의 Invoke-GiipKvsPut -> API 'KVSPut kType kKey kFactor
#           kValue' -> SP pApiKVSPutbySk (giipdb)
#   - kType='lssn' / kKey=<lssn> / kFactor='cqe_exec_log'
#     같은 데이터 영역(CQE 실행 결과)의 기존 factor 'cqeresult'
#     (lib/ExecutionLog.ps1 의 Save-CqeResult) 와 동일한 형태를 쓴다.
#     - kKey 를 '<lssn>_<mslsn>' 처럼 합성하면 pApiKVSPutbySk 의
#       kType='lssn' 검증(`LSsn = @kKey`)에서 int 변환 오류가 나 쓰기가
#       실패한다. 그래서 mslsn 은 값 안(mslsn 필드)에 넣는다.
#       (giip #6993 이슈 본문의 "key 에 mslsn" 요구는 이 제약 때문에
#        값으로 옮겼다 — 이슈 코멘트에 근거를 남긴다)
#   - factor 명명: 소문자 snake_case (기존 factor 규칙과 동일 —
#     performance_metrics / db_perf_diag / host_connection_check / ...)
#
# 넣지 않는 것 (giip #6993 요구):
#   - 스크립트 본문(ms_body), 출력 전문(출력은 전용 경로인 kFactor='cqeresult'
#     가 담당한다), SK·AK 등 비밀값.
#   - 오류는 요약(분류 문자열)만 남기고 길이를 제한한다.
#
# 실패 격리 (giip #6993 요구):
#   KVS 쓰기가 실패해도 CQE 실행을 막지 않는다. 이 함수는 전 구간 try/catch
#   하고 실패 시 로컬 로그만 남긴다(절대 throw 하지 않는다).
# ============================================================================

if (-not (Get-Command Invoke-GiipKvsPut -ErrorAction SilentlyContinue)) {
    $__celScriptDir = Split-Path -Path $MyInvocation.MyCommand.Path -Parent
    $__celKvsPath = Join-Path $__celScriptDir "Kvs.ps1"
    if (Test-Path $__celKvsPath) { . $__celKvsPath }
}

# 로그 함수가 없는 환경(단독 dot-source)에서 이 라이브러리만 쓸 수 있게 한다.
# giipAgent3.ps1 의 Write-GiipLog 폴백과 같은 방식이다. Common.ps1 이 먼저
# 로드된 환경에서는 이 폴백은 정의되지 않는다(실제 로그 함수가 쓰인다).
if (-not (Get-Command Write-GiipLog -ErrorAction SilentlyContinue)) {
    function Write-GiipLog { param([string]$Level, [string]$Message) Write-Host "[$Level] $Message" }
}

# KVS factor 이름 (테스트에서 재정의 가능).
$Global:GiipCqeExecLogFactor = "cqe_exec_log"
# 오류 요약 최대 길이(문자). 스크립트 본문·긴 스택트레이스를 KVS 에 남기지 않는다.
$Global:GiipCqeExecLogErrorMaxLength = 200

# UTC ISO-8601 시각(초 단위, Z 접미사). 서버(kRegdt)는 DB 서버 시각을 쓰므로
# 에이전트가 직접 남기는 이 값이 사건 순서를 판정하는 기준이 된다.
function Get-GiipUtcIsoTimestamp {
    return (Get-Date).ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
}

# 숫자로 넣을 값 정규화. 숫자면 int, 아니면 원본 문자열, 없으면 $null.
function ConvertTo-GiipCqeExecLogValue {
    param($Value)
    if ($null -eq $Value) { return $null }
    $text = "$Value".Trim()
    if ($text -eq '') { return $null }
    $parsed = 0
    if ([int]::TryParse($text, [ref]$parsed)) { return $parsed }
    return $text
}

# 큐 응답에서 스크립트 이름(msName)을 꺼낸다.
# 2026-12-01 현재 CQEQueueGet 응답에는 msName 이 없다 — SP 가
# RstVal/ms_body/mslsn/script_type/mssn 만 돌려준다(giipdb pApiCQEQueueGetbySK).
# 응답에 들어오게 되면 그 값을 그대로 쓰고, 없으면 빈 문자열로 둔다
# (값 스키마를 흔들지 않기 위해).
function Get-CqeExecLogMsName {
    param($QueueObj)
    if ($null -eq $QueueObj) { return "" }
    foreach ($prop in @('ms_name', 'msName')) {
        try {
            if ($QueueObj.PSObject.Properties[$prop]) {
                $value = "$($QueueObj.$prop)"
                if ($value.Trim() -ne '') { return $value }
            }
        } catch {}
    }
    return ""
}

# ============================================================================
# Save-CqeExecLog — CQE 실행 이벤트 1건을 KVS 에 남긴다.
#
# 반환: $true(성공) / $false(실패). 절대 throw 하지 않는다.
# ============================================================================
function Save-CqeExecLog {
    param(
        [System.Collections.IDictionary]$Config,
        [Parameter(Mandatory = $true)][string]$Event,
        $Mslsn,
        [string]$MsName = "",
        $ExitCode = $null,
        $DurationMs = $null,
        $Success = $null,
        [string]$ErrorSummary = ""
    )

    try {
        if ($null -eq $Config) {
            Write-GiipLog "WARN" "[CqeExecLog] config missing - skipping '$Event'."
            return $false
        }

        $lssn = ConvertTo-GiipCqeExecLogValue $Config['lssn']
        if ($null -eq $lssn) {
            Write-GiipLog "WARN" "[CqeExecLog] lssn missing in config - skipping '$Event'."
            return $false
        }

        $kValue = [ordered]@{
            mslsn      = (ConvertTo-GiipCqeExecLogValue $Mslsn)
            lssn       = $lssn
            msName     = $MsName
            event      = $Event
            ts         = (Get-GiipUtcIsoTimestamp)
            exitCode   = (ConvertTo-GiipCqeExecLogValue $ExitCode)
            durationMs = (ConvertTo-GiipCqeExecLogValue $DurationMs)
        }
        # success 는 'finish'/'output_registered' 이벤트에서만 의미가 있다.
        if ($null -ne $Success) { $kValue['success'] = [bool]$Success }
        # 오류 요약은 있을 때만, 그리고 길이를 제한해서 남긴다.
        if ($ErrorSummary -and "$ErrorSummary".Trim() -ne '') {
            $err = "$ErrorSummary".Trim()
            if ($err.Length -gt $Global:GiipCqeExecLogErrorMaxLength) {
                $err = $err.Substring(0, $Global:GiipCqeExecLogErrorMaxLength)
            }
            $kValue['error'] = $err
        }

        $response = Invoke-GiipKvsPut -Config $Config -Type "lssn" -Key "$lssn" `
            -Factor $Global:GiipCqeExecLogFactor -Value $kValue

        if ($response -and "$($response.RstVal)" -eq "200") {
            Write-GiipLog "INFO" "[CqeExecLog] event=$Event mslsn=$($kValue.mslsn) sent (RstVal=$($response.RstVal))"
            return $true
        }

        Write-GiipLog "ERROR" "[CqeExecLog] event=$Event mslsn=$($kValue.mslsn) failed (RstVal=$($response.RstVal))"
        return $false
    }
    catch {
        # KVS 로그 실패가 CQE 실행을 막지 않게 한다 — 로컬 로그만 남긴다.
        Write-GiipLog "WARN" "[CqeExecLog] Failed to save '$Event' log (non-fatal): $($_.Exception.Message)"
        return $false
    }
}
