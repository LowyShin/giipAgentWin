# KNOW-003: 락 PID 하나만 종료하면 step 워커가 고아로 남는다, step 타임아웃 합(36.5분)에 맞춰 실행 한도는 50분

> 등록: 2026-12-03 | source: 2026-12-03 대화형 세션의 사용자 지시 작업 (CSN 47, giip 제품)
> 관련: giip 2338(stale 락), giip 6163(슈퍼바이저/워커 분리) | tKB csn=47 kbSn 7668

## CLAIM-003

- **주장 1 (고아 워커)**: 슈퍼바이저/워커 구조(`giipAgent3.ps1` -> `conhost --headless` -> `giipAgentWorker.ps1`)에서 stale 락 회수가
  `Stop-Process <락 PID>` 만 하면 워커·conhost·CQE 하위 프로세스는 함께 죽지 않는다. 트리 종료(`taskkill /T /F`)가 필요하고,
  이미 부모를 잃은 워커는 트리 종료로도 닿지 않으므로 명령줄(`-File <설치 폴더>\giipAgentWorker.ps1`) + 부모 생존 여부로 따로 찾아야 한다.
- **주장 2 (부모 판정)**: `Win32_Process.ParentProcessId` 는 부모가 죽어도 남는다. 같은 PID 의 프로세스가 있어도 그 생성 시각이
  자식보다 늦으면 PID 재사용이므로 "부모 없음"이다.
- **주장 3 (한도 불일치)**: Step 기본 타임아웃 합은 2190초(60+90+720+420+120+180+180+240+180)로 30분(1800초)보다 길다.
  `TaskSchdReg.ps1` 의 `ExecutionTimeLimit` 30분을 기존 태스크에 자동 적용하기 전에 이 값을 먼저 맞춰야 한다.
  > 정정(2026-12-04, 사용자 지시): stale 락 기준, 정리 기준, `ExecutionTimeLimit` 을 **50분**으로 올렸다. 합 = `1590 + cqetimeoutsec` 초라
  > `cqetimeoutsec` 가 1410 을 넘으면(`steptimeout_cqerun` 직접 지정은 1530) 50분을 넘는다(step 밖 시간 제외). 기존 설치본의 예약 작업은
  > 관리자 PowerShell 에서 `Settings.ExecutionTimeLimit = "PT50M"` 후 `Set-ScheduledTask` 해야 반영된다.
- **관측(작업 지시에 담긴 실측)**: 2026-12-03 02:01 Lowy-DP01 에서 가상 메모리 고갈(System 이벤트 Resource-Exhaustion-Detector 2004) 뒤
  거의 모든 step 이 `Worker timeout` 이었다. 등록된 태스크의 `ExecutionTimeLimit` 은 PT72H 였다. 메모리 고갈의 원인 프로세스
  (python.exe 2개)와 에이전트의 관계는 확인되지 않았다.
- **주장 4 (runspace 타임아웃은 쓰지 않는다)**: 2026-12-03 Lowy-DP01 실측에서 PowerShell 프로세스 시작~첫 줄이 723초였고, 같은 프로세스에서
  `[powershell]::Create()` 새 runspace 의 `1+1` 이 600초 안에 끝나지 않았다(`Get-Process` 는 0.0초). 조회 타임아웃을 새 runspace 로
  구현하면 정작 필요한 호스트에서 항상 "건너뜀"이 되므로 현재 runspace 에서 `Get-CimInstance -OperationTimeoutSec` 를 쓴다. 지연 원인은 미상.
- **대응**: `lib/ProcessCleanup.ps1`, `lib/ProcessLock.ps1:Stop-GiipProcessTree`, 사양 `docs/SPEC_AND_CHECKLIST.md` §1.3.1.
