# ============================================================================
# TaskSchdRegWatchdog.ps1 (giip #7235 신규)
# Purpose: 호스트 로컬 워치독(giipWatchdog.ps1)을 Windows 작업 스케줄러에
#          **별도 작업**으로 등록한다.
#
# 왜 별도 작업인가 (giip #7235):
#   워치독의 목적은 "담당 세션이 무응답이어도 에이전트를 살릴 수 있는 우회
#   경로"다. 그래서 **에이전트와 독립**이어야 한다. 에이전트 작업(5분 주기)과
#   워치독 작업(5분 주기)을 따로 두면, 에이전트가 멈춰도 워치독은 살아 있다.
#
# 실행 경로 규칙 (AGENTS.md 2번 "진입점과 창 숨김 방식은 고정"):
#   액션은 TaskSchdReg.ps1 이 등록하는 에이전트 작업과 **똑같은 패턴**만 쓴다.
#     conhost.exe --headless powershell.exe -NoProfile -NonInteractive
#       -ExecutionPolicy Bypass -File <script>
#   - vbs/LOLBin/-EncodedCommand/-WindowStyle Hidden 같은 다른 방식은 쓰지 않는다.
#   - LogonType 은 Interactive 를 유지한다(에이전트와 같은 이유).
#   - 서명되지 않은 exe/dll 을 추가하지 않는다.
#
# 기존 파일을 **수정하지 않는다**:
#   TaskSchdReg.ps1 / giipAgent3-launcher.ps1 / git-auto-sync.ps1 / gitsync.ps1
#   는 손대지 않는다. 워치독은 별도 파일·별도 작업이므로 에이전트 실행 경로에
#   영향을 주지 않는다. (AGENTS.md 3번 "오너 승인 없이 수정 금지 파일")
#
# 사용:
#   powershell -NoProfile -File TaskSchdRegWatchdog.ps1
#   powershell -NoProfile -File TaskSchdRegWatchdog.ps1 -Unregister
# ============================================================================

[CmdletBinding()]
param(
    # 등록된 워치독 작업을 해제한다.
    [switch]$Unregister,
    # 워치독 주기(분). 기본 5분(에이전트 주기와 같다).
    [int]$IntervalMinutes = 5
)

$ErrorActionPreference = "Stop"
$scriptDir = $PSScriptRoot
if (-not $scriptDir) { $scriptDir = Get-Location }

$watchdogScript = Join-Path $scriptDir "giipWatchdog.ps1"
$taskName = "GIIP Agent Watchdog (v1)"

if ($Unregister) {
    try {
        Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction Stop
        Write-Host "Task '$taskName' unregistered." -ForegroundColor Green
    } catch {
        Write-Host "Task '$taskName' not unregistered: $($_.Exception.Message)" -ForegroundColor Yellow
    }
    exit 0
}

if (-not (Test-Path $watchdogScript)) {
    Write-Error "Watchdog script not found: $watchdogScript"
    exit 1
}

Write-Host "Registering Task Scheduler watchdog for giipAgentWin ($IntervalMinutes min interval, silent)..." -ForegroundColor Cyan

# conhost.exe --headless powershell.exe ... is used instead of
# "powershell.exe -WindowStyle Hidden": -WindowStyle Hidden still briefly flashes a
# console window on some Windows builds/logon types, while conhost --headless never
# creates one. This is exactly the pattern TaskSchdReg.ps1 uses for the agent.
$action = New-ScheduledTaskAction -Execute "conhost.exe" -Argument "--headless powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$watchdogScript`""
$trigger = New-ScheduledTaskTrigger -Once -At "00:00" -RepetitionInterval (New-TimeSpan -Minutes $IntervalMinutes)
# LogonType Interactive — same as the agent task. ps1ui/cmdui queue scripts
# (lib/ScriptRunner.ps1) must be able to show a window on the user's desktop,
# which S4U (session 0) cannot do.
$principal = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType Interactive
# MultipleInstances Parallel: a hung watchdog run must not block the next one.
# ExecutionTimeLimit 5 min: the watchdog only reads a state file, kills a
# process and starts a task — it never needs more than that.
$settings = New-ScheduledTaskSettingsSet -MultipleInstances Parallel -ExecutionTimeLimit (New-TimeSpan -Minutes 5)

Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force

Write-Host "Task '$taskName' registered successfully to run every $IntervalMinutes minutes (MultipleInstances=Parallel, ExecutionTimeLimit=5 min)." -ForegroundColor Green
Write-Host "Verify with: Get-ScheduledTask -TaskName '$taskName' | Select-Object TaskName, State" -ForegroundColor Yellow
Write-Host "Unregister with: powershell -NoProfile -File `"$scriptDir\TaskSchdRegWatchdog.ps1`" -Unregister" -ForegroundColor Yellow
Write-Host "NOTE: the agent task ('GIIP Agent Task (v3)') is NOT modified by this script." -ForegroundColor Yellow
