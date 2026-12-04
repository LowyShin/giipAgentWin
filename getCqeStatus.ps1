# ============================================================================
# getCqeStatus.ps1 (giip #7235 단위 4 신규)
# Purpose: LSSN 별 CQE 상태를 한 번에 조회한다 (운영자용).
#
# 무엇을 보여주는가:
#   - 마지막 폴링 시각과 경과 시간, 그리고 그에 따른 판정
#     (ALIVE / STALLED / NO_HEARTBEAT / RECOVERED)
#   - 마지막 실행(시작·종료) 시각
#   - 미실행 건수와 최대 대기 시간
#   - 워치독의 최근 조치(무응답 시 kill·재기동 이력)
#
# 읽는 곳: KVS (kType='lssn', kKey=<lssn>)
#   - cqe_poll_heartbeat (단위 2) / cqe_exec_log (giip #6993) /
#     cqe_watchdog (단위 3)
# 이 스크립트는 **읽기 전용**이다. 아무것도 쓰지 않는다.
#
# 사용:
#   powershell -NoProfile -File getCqeStatus.ps1
#   powershell -NoProfile -File getCqeStatus.ps1 -Lssn 12345
#   powershell -NoProfile -File getCqeStatus.ps1 -Json
#   powershell -NoProfile -File getCqeStatus.ps1 -StaleSec 900
# ============================================================================

[CmdletBinding()]
param(
    # 조회할 LSSN. 생략하면 이 호스트의 giipAgent.cfg 에 있는 lssn 을 쓴다.
    [string]$Lssn = "",
    # 하트비트 경과 임계값(초). 생략하면 워치독과 같은 기본값(1800초).
    [int]$StaleSec = 0,
    # 기계 처리용 JSON 출력.
    [switch]$Json
)

$ErrorActionPreference = "Stop"
$ScriptDir = Split-Path -Path $MyInvocation.MyCommand.Path -Parent
$Global:BaseDir = $ScriptDir
$LibDir = Join-Path $ScriptDir "lib"

try {
    . (Join-Path $LibDir "Common.ps1")
    . (Join-Path $LibDir "Kvs.ps1")
    . (Join-Path $LibDir "CqeStatus.ps1")
} catch {
    Write-Host "FATAL: [CqeStatus] Failed to load libraries: $_"
    exit 1
}

if (-not (Get-Command Write-GiipLog -ErrorAction SilentlyContinue)) {
    function Write-GiipLog { param([string]$Level, [string]$Message) Write-Host "[$Level] $Message" }
}

try {
    $Config = Get-GiipConfig
} catch {
    Write-Host "FATAL: [CqeStatus] Failed to load configuration: $($_.Exception.Message)"
    exit 1
}

if (-not $Lssn) {
    if (-not $Config -or -not $Config['lssn']) {
        Write-Host "FATAL: [CqeStatus] lssn not given and giipAgent.cfg has no lssn."
        exit 1
    }
    $Lssn = "$($Config['lssn'])"
}

$snapshot = Get-CqeStatusSnapshot -Config $Config -Lssn $Lssn -StaleSec $StaleSec

if ($Json) {
    $snapshot | ConvertTo-Json -Depth 5
    exit 0
}

Write-Host ""
Write-Host (Format-CqeStatusReport -Snapshot $snapshot)
Write-Host ""

# 판정별 종료 코드: 스크립트에서 자동 처리할 때 쓸 수 있게 한다.
#   0 = ALIVE / RECOVERED / NO_HEARTBEAT(정보)
#   2 = STALLED (조치가 필요한 상태)
switch ($snapshot.verdict) {
    "STALLED" { exit 2 }
    default   { exit 0 }
}
