# CQE 가시성·워치독 운영 가이드 (giip 7235)

> **작성일**: 2026-12-04
> **대상 저장소**: `giipAgentWin` (Windows 경량 에이전트)
> **관련 이슈**: giip 7235 (CQE 에이전트 가시성 + 무응답 시 우회 제어)
> **관련 선행 작업**: giip 6993 (CQE 실행 이벤트 로그 `cqe_exec_log`, PR #68)

> **문서 종류**: 설계 문서(단위 1). 여기 정한 기록 형식·판정 기준·파일 이름이 **구현 계약**이 되고,
> 구현이 끝나면 기술 사양 정본은 [`SPEC_AND_CHECKLIST.md`](./SPEC_AND_CHECKLIST.md) §2 로 갱신된다.
> 아래 "예정" 표시가 붙은 항목은 아직 구현되지 않은 것이다.

이 문서는 **운영자(설치·관리자)용** 문서다. 다음 네 가지를 설명한다.

1. 에이전트가 살아 있는지 즉시 판정하는 **폴링 하트비트** 기록 형식
2. 에이전트가 멈췄을 때 자동으로 kill·재기동하는 **호스트 로컬 워치독**의 판정 기준과 절차
3. GIIP 측에서 워치독에 재기동을 지시하는 **지시 채널** 형식
4. LSSN별 상태를 한 번에 보는 **상태 조회** 방법

기술 사양(필드 정의·코드 위치)은 [`SPEC_AND_CHECKLIST.md`](./SPEC_AND_CHECKLIST.md) §2 를 정본으로 삼는다.
이 문서는 "무엇을 설치하고·무엇을 읽고·무엇을 하면 되는가"를 다룬다.

---

## 0. 왜 필요한가

큐(CQE)만 보면 **"에이전트가 죽었다"** 와 **"실행할 일이 없다"** 를 구분할 수 없다.
큐에 실행 행이 없으면 흔적이 아예 남지 않아 에이전트 생존을 간접 추론해야 했고, 실제로
"실행 전 스냅샷"을 "정지"로 오독한 사례가 한 번 발생했다.

그래서 두 가지를 더한다.

| 구분 | 무 응답 시 대처 | 흔적 |
|---|---|---|
| 폴링 하트비트 (단위 2) | 판정 | 매 폴링마다 KVS 에 1행 적재 → **에이전트 사망/일 없음 즉시 구분** |
| 호스트 워치독 (단위 3) | **우회 제어** | 멈춤 감지 → 에이전트 kill → 재기동 → 그 사실을 KVS 에 기록 |
| 상태 조회 (단위 4) | 확인 | LSSN 별 마지막 폴링·마지막 실행·미실행 건수·최대 대기 시간을 한 번에 조회 |

---

## 1. 폴링 하트비트 기록 형식

### 1.1 언제 기록되는가

에이전트가 큐를 **폴링한 그 사실 자체**를 남긴다. 큐 항목이 하나도 없어도, API 호출이 실패해도
기록한다. "폴링했다"는 사실과 "실행할 것이 있었다"는 사실은 별개다.

기록 지점은 큐 수집 단계(`giipscripts/modules/CqeGet.ps1`)이며, 큐 응답을 해석하기 **전에** 남긴다.

### 1.2 어디에 기록되는가

기존 KVS 쓰기 경로(`lib/Kvs.ps1` `Invoke-GiipKvsPut` → API `KVSPut` → SP `pApiKVSPutbySk`)를 그대로 쓴다.

| 항목 | 값 |
|---|---|
| `kType` | `lssn` |
| `kKey` | `<lssn>` (숫자) |
| `kFactor` | `cqe_poll_heartbeat` |

> `kKey` 에 다른 값을 합성하지 **않는** 이유는 `cqe_exec_log` 와 같다.
> `pApiKVSPutbySk` 의 `kType='lssn'` 분기는 `LSsn = @kKey` 로 서버를 검증하는데, 숫자가 아닌
> `kKey` 는 int 변환 오류로 **쓰기 전체가 실패**한다.

### 1.3 값(`kValue`) 형식

```json
{
  "lssn": 12345,
  "hostname": "<호스트명>",
  "ts": "2026-12-04T04:51:43Z",
  "pollResult": "queued",
  "queuedCount": 1,
  "notExecutedCount": 0,
  "notExecutedTotal": 3,
  "maxWaitSec": 0
}
```

| 필드 | 의미 |
|---|---|
| `lssn` | 서버 번호 |
| `hostname` | 호스트명 |
| `ts` | 폴링 시각(UTC, ISO-8601). **에이전트가 직접 남기는 시각**이므로 사건 순서 판정 기준이다 |
| `pollResult` | `queued`(실행 대상 1건 배급) / `empty`(큐 없음) / `error`(API 호출 실패) |
| `queuedCount` | 이 폴링에서 실행 대상으로 배급받은 건수 (0 또는 1) |
| `notExecutedCount` | **미실행으로 돌려준 건수** — 큐 배급을 받았으나 실행으로 이어지지 않은 건수 |
| `notExecutedTotal` | 미실행 누적 건수 (에이전트 재기동 후에도 유지) |
| `maxWaitSec` | 미실행 건수 가운데 가장 오래된 건의 대기 시간(초) |

### 1.4 "미실행으로 돌려준 건수" 의 정의

큐에서 **배급은 받았지만 실행되지 않은** 건수를 말한다. 배급과 실행은 별개 단계다.

| 상태 | 어떻게 세는가 |
|---|---|
| 큐 배급 → 실행 시작 전 막힘 (빈 본문·미지원 스크립트 타입) | 대기 목록에서 제거 + 미실행 **누적** 1건(`notExecutedTotal` 증가) |
| 큐 배급 → 에이전트가 멈춰 실행 시작 못 함 | 대기 목록에 **남음** → `notExecutedCount`·`maxWaitSec` 에 반영 |
| 큐 배급 → 실행 완료(성공/실패 무관) | 대기 목록에서 제거 (미실행 아님) |

> **하트비트를 먼저 쓰고 대기 목록에 항목을 나중에 넣는다.** 그래서 `notExecutedCount` 는
> **이전 회차부터 갇힌 건만** 센다. 이번 폴링에서 방금 배급받은 항목은 정상 흐름이므로
> (같은 회차의 실행 단계에서 처리된다) 미실행으로 세지 않는다.

에이전트는 대기 목록을 로컬 상태 파일(`data/cqe_poll_state.json`)에 들고 있다.
워치독과 상태 조회 스크립트는 이 파일이 아니라 **KVS 에 적재된 하트비트 값**을 읽는다.

### 1.5 무엇을 넣지 않는가

- 스크립트 본문, 출력 전문 — 출력은 `cqeresult` 가 담당한다
- `SK`·`AK` 등 비밀값
- 큐 본문(`ms_body`)의 일부 — 내용 요약도 넣지 않는다

### 1.6 쓰기 실패는 폴링을 막지 않는다

KVS 쓰기가 실패해도 큐 수집·실행은 그대로 진행한다. 실패 시 로컬 로그
(`<저장소 상위>\giipLogs\giipAgentWin_<yyyyMMdd>.log`)에만 남긴다.

### 1.7 조회 방법

- 화면: `/{locale}/kvslist?kKey=<lssn>&kFactor=cqe_poll_heartbeat`
- API(SK 인증): `KVSGet kType kKey kFactor` → `kType=lssn`, `kKey=<lssn>`, `kFactor=cqe_poll_heartbeat`
  (최근 50건이 시간 역순으로 온다. `kRegdt` 가 DB 적재 시각이다.)
- 운영자용 스크립트: [`getCqeStatus.ps1`](../getCqeStatus.ps1) (단위 4)

---

## 2. 호스트 로컬 워치독

### 2.1 무엇이 다른가

워치독은 **에이전트와 별개 프로세스**로 돈다. 에이전트(슈퍼바이저)와 워치독은 서로를 모른다.
그래서 담당 세션이 무응답이어도 워치독은 스스로 판단해 kill·재기동한다.

| 항목 | 에이전트 | 워치독 |
|---|---|---|
| 작업 | 수집·실행·보고 | 생존 감시·kill·재기동 |
| Task Scheduler 작업 이름 | `GIIP Agent Task (v3)` | `GIIP Agent Watchdog (v1)` |
| 동작 주기 | 5분 | 5분 |
| 등록 스크립트 | `TaskSchdReg.ps1` (기존, **수정하지 않음**) | `TaskSchdRegWatchdog.ps1` (신규) |
| 실행 패턴 | `conhost.exe --headless powershell.exe ... -File giipAgent3-launcher.ps1` | 동일 패턴 (같은 방식만 사용) |

> 기존 `TaskSchdReg.ps1` 와 `giipAgent3-launcher.ps1` 는 **한 글자도 수정하지 않는다.**
> 워치독은 별도 작업으로 등록하므로 에이전트 실행 경로에는 영향이 없다.

### 2.2 판정 기준

워치독은 매 주기마다 아래를 확인한다.

| 신호 | 판정 | 조치 여부 |
|---|---|---|
| **재기동 지시 채널** | 새 지시가 있으면(3장) | **즉시 조치** (최우선) |
| **하트비트 경과 시간** | 마지막 폴링 시각으로부터 경과 시간 > 임계값 | **조치** (기본 1800초 = 30분) |
| **에이전트 프로세스** | 에이전트 프로세스가 살아 있음 | 단독으로는 조치하지 않음 |

**프로세스 부재만으로는 조치하지 않는다.** 에이전트는 5분 주기 스케줄러 태스크라
"실행 중이 아닌 구간"이 정상이다(절반 이상 시간이 프로세스가 없다). 프로세스 확인은
"멈춘 사이에도 프로세스가 남아 있나"(교착)를 가리는 데만 쓴다 — 멈춤이 확인됐을 때
kill 대상을 정하는 것이지, 그 자체가 멈춤의 근거가 아니다.

하트비트 경과 시간은 **로컬 상태 파일**(`data/cqe_poll_state.json` 의 `lastPollAt`)에서 읽는다.
API/네트워크가 죽어 있어도 판정할 수 있어야 하기 때문이다(무응답 시 우회 경로라는 목적).

임계값 기본값이 30분인 이유: 에이전트 한 회차의 최악 소요 시간(각 Step 타임아웃 합)이
약 36분이라, 그보다 짧으면 "살아 있지만 느린" 회차를 멈춤으로 오판해 kill·재기동한다.
`giipAgent.cfg` 의 `watchdogstalesec` 으로 바꾼다.

**하트비트 기록 자체가 없으면 조치하지 않는다.** 아직 하트비트 기능이 배포되지 않은
호스트에서 워치독이 매 주기마다 재기동하는 것을 막기 위해서다.

### 2.3 조치 절차

1. **확인** — 두 신호가 모두 걸렸는지 재확인한다(단발 오탐 방지).
2. **kill** — 에이전트 프로세스 트리를 강제 종료한다.
   - 대상 판별: `Win32_Process` 의 `CommandLine` 에서 에이전트 진입점(`giipAgent3.ps1` /
     `giipAgentWorker.ps1` / `giipAgent3-launcher.ps1`)이 **`-File` 인자로 실행된** 프로세스.
     파일 이름이 단순히 언급만 되는 것(grep·편집기·다른 세션의 셸 등)은 대상이 아니다.
     (2026-12-04 라이브 시험에서 단순 부분 문자열 일치로 정체 불명의 프로세스가
     함께 종료된 것을 바로잡아 좁힌 기준이다. 실제 기동 형태는 모두 `-File` 이다 —
     Task Scheduler 등록 작업은 `giipAgent3-launcher.ps1`, 워커는 `giipAgentWorker.ps1`.)
   - 워치독 자신(`giipWatchdog.ps1`)은 대상에서 제외한다.
   - **kill 직전에 대상의 PID·이름·명령줄을 로그에 남긴다.** 무엇을 죽였는지
     나중에 확인할 수 있어야 원인을 규명할 수 있다.
   - 종료: `taskkill.exe /PID <pid> /T /F` (자식 프로세스 트리 포함).
3. **재기동** — 아래 순서로 시도한다.
   1. `Start-ScheduledTask -TaskName "GIIP Agent Task (v3)"` — **정본 경로**를 그대로 다시 건다.
   2. 그것이 실패하면(작업이 등록돼 있지 않음) 등록된 것과 **같은 패턴**으로 직접 기동한다:
      `conhost.exe --headless powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File giipAgent3-launcher.ps1`
4. **기록** — 조치 사실·시각·사유·결과를 KVS `cqe_watchdog` 에 남긴다(단위 3 참조).
   **조치했을 때만** 남긴다(매 회차 기록하면 tKVS 가 불필요하게 늘어난다).
   워치독 자신의 생존은 호스트 로컬 로그(`giipLogs\giipAgentWin_<yyyyMMdd>.log`)로 확인한다.

### 2.4 워치독 기록 형식 (`kFactor='cqe_watchdog'`)

| 항목 | 값 |
|---|---|
| `kType` | `lssn` |
| `kKey` | `<lssn>` |
| `kFactor` | `cqe_watchdog` |

```json
{
  "lssn": 12345,
  "ts": "2026-12-04T04:51:43Z",
  "action": "kill_restart",
  "reason": "heartbeat_stale",
  "detail": "lastPollAt=2026-12-04T04:20:00Z ageSec=1903",
  "lastPollAt": "2026-12-04T04:20:00Z",
  "ageSec": 1903,
  "killedPids": "1234,1235",
  "killedTargets": "pid=1234 name=powershell.exe cmdline=powershell.exe -NoProfile -File \"C:\\...\\giipAgentWorker.ps1\" -StepName \"CqeGet\"",
  "restartMethod": "scheduled_task",
  "success": true,
  "error": ""
}
```

| 필드 | 의미 |
|---|---|
| `action` | `kill_restart`(kill+재기동) / `restart_requested`(지시 채널 처리). 조치하지 않은 회차는 기록하지 않는다 |
| `reason` | `heartbeat_stale` / `process_missing` / `restart_request` |
| `lastPollAt` | 마지막 폴링 시각 |
| `ageSec` | 마지막 폴링부터 경과 시간(초) |
| `killedPids` | kill 한 PID 목록 |
| `killedTargets` | kill 한 대상의 PID·이름·명령줄(200자 절단). kill 하지 않았으면 항목 자체가 없다 |
| `restartMethod` | `scheduled_task` / `direct_launch` / `none` |
| `success` | 조치 성공 여부 |
| `error` | 실패 사유(있을 때만) |

### 2.5 안전장치

- 워치독은 **자기 자신**을 kill 하지 않는다.
- kill·재기동은 한 번에 한 사이클만 한다(연속 재기동 루프 방지). 재기동 후에도 멈춰 있으면
  **다음 주기**에 다시 판정한다. 임계값이 충분히 크므로 즉시 재기동이 반복되지 않는다.
- 워치독 자체가 죽으면 Task Scheduler 가 다음 주기에 다시 띄운다.
- 워치독은 에이전트 **데이터**를 건드리지 않는다(큐·상태 파일 삭제 없음).

---

## 3. 재기동 지시 채널

### 3.1 목적

"담당 세션이 무응답이라 아무도 손댈 수 없다"는 상황에서, GIIP 측에서 LSSN 을 지정해
재기동을 지시할 수 있어야 한다. 호스트 직접 접근 없이 **기존 KVS 경로만**으로 지시한다.

### 3.2 형식

KVS 에 제어 레코드를 남긴다.

| 항목 | 값 |
|---|---|
| `kType` | `lssn` |
| `kKey` | 재기동 대상 `<lssn>` |
| `kFactor` | `cqe_restart_request` |

```json
{
  "lssn": 12345,
  "requestedAt": "2026-12-04T05:00:00Z",
  "requestedBy": "<발신자 표시>",
  "reason": "manual restart request"
}
```

- `requestedAt` 은 **요청 시각**이다. 워치독은 이 값이 자신이 마지막으로 처리한
  요청 시각보다 **새로울 때만** 재기동한다(중복 처리 방지). 마지막 처리 시각은
  로컬 상태 파일(`data/cqe_watchdog_state.json`)에 남긴다.
- 값이 비어 있거나 `requestedAt` 이 없으면 **무시한다**(오탐 방지).

### 3.3 처리 절차

1. 워치독이 매 주기마다 `cqe_restart_request` 를 읽는다(최신 1건).
2. 유효하고 아직 처리하지 않은 요청이면 → 2.3 의 kill·재기동 절차를 수행한다.
3. 처리 결과를 `cqe_watchdog` 에 `action='restart_requested'`, `reason='restart_request'` 로 남긴다.
4. 마지막 처리 시각을 로컬 상태 파일에 기록한다.

### 3.4 현재 범위 밖

- **큐를 통한 지시**(CQE 큐에 재기동 명령 스크립트를 넣는 방식)는 이번 범위에서 넣지 않는다.
  큐 지시는 서버 측 큐 등록(권한·배급 정책)을 필요로 하고, KVS 제어 레코드 경로로 같은 목적을
  달성할 수 있어 우선순위를 낮게 둔다. 필요해지면 별도 단위로 추가한다.
- 워치독이 "요청을 승인/거부"하는 절차는 없다. 지시 채널은 **운영자가 직접 KVS 에 남긴 기록**이며,
  그 자체가 권한을 뜻한다.

---

## 4. 상태 조회 (단위 4)

### 4.1 조회 항목

LSSN 하나에 대해 다음을 한 번에 본다.

| 항목 | 출처 | 의미 |
|---|---|---|
| 마지막 폴링 시각 | `cqe_poll_heartbeat` | 에이전트 생존의 1차 근거 |
| 폴링 경과 시간 | 위 값 + 현재 시각 | 임계값 이하면 `정상`, 넘으면 `지연` |
| 마지막 실행 시각 | `cqe_exec_log` (`start`/`finish`/`output_registered`) | 마지막으로 실제 실행한 시각 |
| 미실행 건수 | `cqe_poll_heartbeat.notExecutedCount` | 배급됐지만 실행되지 않은 건수 |
| 최대 대기 시간 | `cqe_poll_heartbeat.maxWaitSec` | 그중 가장 오래된 건의 대기 시간 |
| 워치독 최근 동작 | `cqe_watchdog` | 마지막 kill·재기동 시각과 사유 |

### 4.2 사용법

```powershell
# 이 호스트의 설정에 있는 lssn 조회
powershell -NoProfile -File getCqeStatus.ps1

# 다른 LSSN 조회
powershell -NoProfile -File getCqeStatus.ps1 -Lssn 12345

# 기계 처리용 JSON 출력
powershell -NoProfile -File getCqeStatus.ps1 -Json
```

조회 스크립트는 **읽기 전용**이다(KVS 를 쓰지 않는다).
`STALLED` 판정일 때만 종료 코드가 2 가 된다(자동 처리용).

### 4.3 판정

| 조건 | 판정 |
|---|---|
| 마지막 폴링이 임계값 이내 | `ALIVE` (에이전트 살아 있음) |
| 마지막 폴링이 임계값 초과 | `STALLED` (폴링 멈춤 — 에이전트 정지 또는 워커 교착 의심) |
| 폴링 기록 자체가 없음 | `NO_HEARTBEAT` (하트비트 기능 미적용 또는 처음 실행 전) |
| 마지막 폴링이 임계값 초과 + 워치독이 **더 나중에** kill·재기동함 | `RECOVERED` (워치독이 이미 조치함, 새 폴링 대기 중) |

---

## 5. 파일 목록

| 단위 | 파일 | 역할 | 상태 |
|---|---|---|---|
| 1 | `docs/CQE_VISIBILITY_WATCHDOG.md` (이 문서) | 설계 | 구현 완료 |
| 1 | `docs/SPEC_AND_CHECKLIST.md` §2 | 기술 사양 정본 | 단위별 갱신 |
| 2 | `lib/CqePollHeartbeat.ps1` | 하트비트 기록·로컬 대기 상태 관리 | 구현 완료 |
| 2 | `giipscripts/modules/CqeGet.ps1` | 폴링마다 하트비트 기록 | 구현 완료 |
| 2 | `giipscripts/modules/CqeRun.ps1` | 실행 완료/실패를 대기 상태에 반영 | 구현 완료 |
| 3 | `giipWatchdog.ps1` | 워치독 본체 | 구현 완료 |
| 3 | `TaskSchdRegWatchdog.ps1` | 워치독 Task Scheduler 등록 | 구현 완료 |
| 3 | `lib/Watchdog.ps1` | 워치독 판정·조치 로직(테스트 가능하도록 분리) | 구현 완료 |
| 4 | `getCqeStatus.ps1` | 운영자용 상태 조회 스크립트 | 구현 완료 |
| 4 | `lib/CqeStatus.ps1` | 조회·판정 로직 | 구현 완료 |
| 2·3·4 | `tests/Test-CqePollHeartbeat.ps1`, `tests/Test-GiipWatchdog.ps1`, `tests/Test-GetCqeStatus.ps1` | 검증 | 구현 완료 |

---

## 6. 설치 (단위 5 — 호스트 설치)

설치는 **지정 세션 경유가 정본**이다. 세션이 무응답 상태면 설치가 불가능하므로,
그 사실 자체를 giip 7235 이슈에 남기고 "코드 준비 완료·설치 대기"로 보고한다.

```powershell
# 관리자 권한 없이(같은 사용자 세션) 등록된다
powershell -NoProfile -File TaskSchdRegWatchdog.ps1
```

등록 확인:

```powershell
Get-ScheduledTask -TaskName "GIIP Agent Watchdog (v1)" |
    Select-Object TaskName, State
```

해제:

```powershell
Unregister-ScheduledTask -TaskName "GIIP Agent Watchdog (v1)" -Confirm:$false
```

> 설치 전까지는 워치독 코드가 있어도 **동작하지 않는다**. 실행 경로 변경이 아니므로
> 에이전트 기동 경로에는 영향이 없다.
