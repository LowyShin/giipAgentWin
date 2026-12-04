# ============================================================================
# giipWatchdog.ps1 (giip #7235 신규)
# Purpose: CQE 에이전트 생존 감시 + 무응답 시 kill·재기동 (호스트 로컬 워치독).
#
# 왜 필요한가 (giip #7235):
#   "에이전트·담당 세션이 무응답이면 닿을 수 있는 제어 경로가 없다"가 이
#   워치독의 목적이다. 이 스크립트는 **에이전트와 별개 프로세스**로 도는
#   호스트 로컬 감시자다. 담당 세션이 무응답이어도 스스로 판단해 kill·재기동한다.
#
# 동작:
#   1) 폴링 하트비트(data/cqe_poll_state.json)의 경과 시간을 확인한다.
#      임계값(기본 1800초 = 30분, giipAgent.cfg 의 watchdogstalesec)을 넘으면
#      에이전트가 멈춘 것으로 판정한다.
#   2) 멈췄다면 에이전트 프로세스 트리를 kill 하고 재기동한다.
#      - 재기동: Start-ScheduledTask("GIIP Agent Task (v3)") 우선.
#        그것이 실패하면 등록된 것과 같은 conhost --headless 패턴으로 직접 기동.
#   3) 재기동 지시 채널(KVS kFactor='cqe_restart_request')에 새 지시가 있으면
#      그것도 처리한다.
#   4) 조치한 사실은 KVS kFactor='cqe_watchdog' 에 남긴다.
#
# 하지 않는 것:
#   - 에이전트 데이터(큐·상태 파일)를 건드리지 않는다.
#   - 워치독 자신은 kill 대상에서 제외한다.
#
# 등록(TaskSchdRegWatchdog.ps1):
#   conhost.exe --headless powershell.exe -NoProfile -NonInteractive
#     -ExecutionPolicy Bypass -File giipWatchdog.ps1
#   - TaskSchdReg.ps1 이 등록하는 에이전트 작업과 **같은 패턴**만 쓴다
#     (AGENTS.md 2번 "진입점과 창 숨김 방식은 고정"). vbs/LOLBin/-EncodedCommand/
#     -WindowStyle Hidden 같은 다른 방식은 쓰지 않는다.
#   - TaskSchdReg.ps1 / giipAgent3-launcher.ps1 는 **수정하지 않는다.**
# ============================================================================

[CmdletBinding()]
param(
    # 조치 없이 판정 결과만 확인한다(운영자 확인용).
    [switch]$DryRun,
    # 하트비트 경과 임계값(초) 재정의. 0 이면 설정값/기본값을 쓴다.
    [int]$StaleSec = 0,
    # 출력 억제(스케줄러 등록 시 콘솔 출력 줄이기).
    [switch]$Quiet
)

$ErrorActionPreference = "Stop"
$ScriptDir = Split-Path -Path $MyInvocation.MyCommand.Path -Parent
# 하트비트 상태 파일(data/cqe_poll_state.json)을 에이전트와 같은 위치에서
# 찾아야 한다. lib/Watchdog.ps1 의 Get-WatchdogDataDir 가 이 값을 쓴다.
$Global:BaseDir = $ScriptDir
$LibDir = Join-Path $ScriptDir "lib"

try {
    . (Join-Path $LibDir "Common.ps1")
    . (Join-Path $LibDir "Kvs.ps1")
    . (Join-Path $LibDir "Watchdog.ps1")
} catch {
    Write-Host "FATAL: [Watchdog] Failed to load libraries: $_"
    exit 1
}

if (-not (Get-Command Write-GiipLog -ErrorAction SilentlyContinue)) {
    function Write-GiipLog { param([string]$Level, [string]$Message) Write-Host "[$Level] $Message" }
}

try {
    $Config = Get-GiipConfig
} catch {
    Write-GiipLog "ERROR" "[Watchdog] Failed to load configuration: $($_.Exception.Message)"
    exit 1
}

if (-not $Config -or -not $Config['lssn']) {
    Write-GiipLog "ERROR" "[Watchdog] Config is empty or lssn missing - check giipAgent.cfg."
    exit 1
}

if (-not $Quiet) {
    Write-GiipLog "INFO" "=== giipWatchdog.ps1 Started (lssn=$($Config['lssn']) dryRun=$DryRun) ==="
}

$result = Invoke-GiipWatchdog -Config $Config -AgentRoot $ScriptDir -DryRun ([bool]$DryRun) -StaleSecOverride $StaleSec

if (-not $Quiet) {
    Write-GiipLog "INFO" "=== giipWatchdog.ps1 Finished: action=$($result.Action) reason=$($result.Reason) success=$($result.Success) killed=$($result.KilledPids) restart=$($result.RestartMethod) ageSec=$($result.AgeSec) ==="
}

if (-not $result.Success) { exit 1 }
exit 0
