# Claude Code 원격 바이브 코딩 개발 환경 가이드 (v1.1)

> 미니 PC 개발 서버, 개발·테스트 DB 격리, main 머지 시 운영 서버 자동 배포
>
> 기준 스택은 FastAPI + Alembic + PostgreSQL 16 + Docker Compose + GitHub Actions(GHCR)입니다.
> 템플릿 소스는 `templates/fastapi-docker-deploy/`에 있습니다. 문서 끝의 12장 부록에 전체를 수록했습니다.

---

## 목차

0. [v1.1 변경 사항](#0-v11-변경-사항)
1. [목표와 핵심 원칙](#1-목표와-핵심-원칙)
2. [전체 아키텍처](#2-전체-아키텍처)
3. [미니 PC 개발 서버 구성](#3-미니-pc-개발-서버-구성)
4. [DB 환경 및 계정 분리](#4-db-환경-및-계정-분리)
5. [배포 파이프라인](#5-배포-파이프라인)
6. [Claude Code 안전장치](#6-claude-code-안전장치)
7. [템플릿 사용법](#7-템플릿-사용법)
8. [운영 서버 및 GitHub 설정](#8-운영-서버-및-github-설정)
9. [장애 대응과 롤백](#9-장애-대응과-롤백)
10. [주의사항과 한계](#10-주의사항과-한계)
11. [구축 및 개선 체크리스트](#11-구축-및-개선-체크리스트)
12. [부록: 템플릿 전체 소스](#12-부록-템플릿-전체-소스)

---

## 0. v1.1 변경 사항

외부 검토 의견 두 건을 반영했습니다. 모든 항목은 Docker로 실제 시나리오를 재현해서 확인했습니다.

### 0-1. 실제로 재현된 버그와 수정

| # | 문제 | 재현 결과 | 수정 |
|---|---|---|---|
| 1 | **자동 롤백이 고장난 이미지를 다시 띄움** | SSH 액션이 `IMAGE_TAG`를 export한 상태에서 v3 배포가 실패하면, "롤백" 후에도 v3가 실행됨. Compose는 `--env-file`보다 셸 환경변수를 우선하기 때문 | `compose()` 래퍼에서 `env -u IMAGE_NAME -u IMAGE_TAG …`로 변수를 제거. `config --images`로 실제 적용될 이미지를 검증 |
| 2 | 배포 후 서버의 PAT 로그인이 삭제됨 | `docker logout ghcr.io`가 기본 설정 파일의 인증정보를 지움 | CI 토큰은 임시 `DOCKER_CONFIG`에서만 사용. 기존 `~/.docker/config.json`이 보존되는 것을 확인 |
| 3 | `APP_PORT` 변경이 반영되지 않음 | 스크립트가 항상 8000을 기록 | `.env.app`에서 읽어 `.image.env`에 기록. 8001 포트로 배포 확인 |
| 4 | 복원이 단일 트랜잭션이 아님 | 중간에 실패하면 일부만 복원된 상태로 남을 수 있음 | `psql -1`로 스키마 삭제부터 복원까지 하나의 트랜잭션으로 실행. 일부러 실패시켜 원상태가 유지되는 것을 확인 |
| 5 | 확인 입력을 파이프로 넘기면 복원이 조용히 중단됨 *(자체 발견)* | `compose exec`가 스크립트 stdin의 `restore` 입력을 먼저 읽어 버림 | stdin이 필요 없는 `exec`, `run` 호출에 `</dev/null` 추가 |
| 6 | 시험 복원이 운영 복원과 다른 계정으로 실행됨 *(자체 발견)* | 슈퍼유저로 시험하면 통과하지만 migrator로 실행하는 운영 복원은 실패할 수 있음 | 시험 복원도 운영과 똑같은 SQL 스트림과 계정(`SET ROLE migrator`)으로 실행 |
| 7 | 개발 컨테이너의 `HOME=/` 쓰기 불가 | UID 1000으로 실행하면 `touch $HOME/x`가 Permission denied | `HOME=/tmp` 설정 |
| 8 | `make test`가 개발 DB를 오염시킴 | 테스트를 돌릴 때마다 `pytest-item`이 쌓임 | `<DB>_test` 전용 DB를 만들고 테스트마다 down/up으로 초기화. 2회 실행 후에도 개발 DB는 시드 3건 그대로 |

### 0-2. 설계 보강

- **운영 DB 계정을 3개로 분리:** admin(슈퍼유저), migrator(테이블 소유자, DDL 가능), app(DML만 가능). 비밀값 파일도 `.env.db`, `.env.migrate`, `.env.app`으로 나누어 각 컨테이너에 필요한 것만 넣습니다. 앱 계정으로 `DROP`, `CREATE`, `ALTER`를 실행하면 거부되는 것을 확인했습니다.
- **복원 절차:** 백업 무결성 확인 → 임시 DB에 시험 복원 → 현재 DB 안전 백업 → 단일 트랜잭션 복원.
- **배포 안정성:** 배포와 롤백이 `flock`으로 동시에 실행되지 않습니다. 단계별 상태는 `.deploy-state`에 기록합니다. 컨테이너 교체에 실패해도 자동 롤백합니다. 백업 파일은 `umask 077`로 소유자만 읽을 수 있고, 개수와 기간 기준으로 함께 정리합니다. 백업 파일명에 이전 SHA와 새 SHA를 모두 넣고, 과거 SHA 이미지는 최근 N개만 보존합니다.
- **CI:** 빌드된 이미지 자체에 대한 smoke test, Alembic head 개수 검사, SSH 호스트 fingerprint 검증, Dependabot 추가.
- **개발:** `PROJECT_NAME`과 `DB_PORT`를 변수로 바꿔 여러 프로젝트를 동시에 실행할 수 있습니다. 테스트는 `APP_ENV=test`이고 DB 이름에 `test`가 들어 있을 때만 실행됩니다. `/health/live`를 추가했습니다. `make revision`은 메시지가 없으면 실행을 거부합니다.
- **Claude 권한:** `.github/`, `deploy/`, `.claude/`, `conftest.py`를 수정하려면 확인을 받고, `--force-with-lease`와 `-u origin main` push는 차단합니다.

### 0-3. 검토 의견과 다르게 적용한 부분

| 검토 의견 | 적용 내용 | 이유 |
|---|---|---|
| uvicorn `--forwarded-allow-ips="127.0.0.1"` | **`"*"`로 적용** | 실측 결과 컨테이너가 보는 프록시 IP는 `172.17.0.1`(Docker 게이트웨이)였습니다. `127.0.0.1`로 설정하면 프록시 헤더가 무시됩니다. 운영 포트는 호스트의 127.0.0.1에만 열려 있으므로 `*`로 해도 안전합니다. |
| 운영 배포를 `workflow_dispatch` 수동 실행으로 분리 | **main 머지 시 자동 배포 유지.** 대안은 8-3에 정리 | 처음 요구사항이 "main 머지 시 자동 배포"였기 때문입니다. |
| Actions를 커밋 SHA로 고정 | **방법과 Dependabot만 제공** | SHA 값을 지어낼 수는 없으므로 조회 명령을 워크플로 주석에 적었습니다. |
| Staging 필수화, code-server, CloudBeaver, Playwright, 워크플로 분리, PITR | **11장 로드맵(P1/P2)으로 정리** | 템플릿 범위를 넘는 인프라 작업입니다. |

---

## 1. 목표와 핵심 원칙

**목표:** 스마트폰, 노트북, 회사 PC 등 어디서든 Claude Code에 개발을 지시하고, 실제 DB로 테스트한 뒤, 승인하면 운영 서버까지 배포합니다. **Claude가 실수해도 운영 데이터는 보호됩니다.**

| # | 원칙 | 설명 |
|---|---|---|
| 1 | **코드 실행은 미니 PC에서** | 폰과 노트북은 리모컨 역할만 합니다. 어느 기기로 접속해도 같은 환경과 같은 세션입니다. |
| 2 | **Git이 유일한 진실** | Claude는 브랜치에서 작업하고 PR까지만 만듭니다. 운영 반영은 사람이 PR을 머지할 때만 일어납니다. |
| 3 | **DB 환경과 계정 분리** | 개발, 테스트, 운영 DB를 분리합니다. 운영 DB에서도 관리자, 마이그레이션, 앱 계정을 나눕니다. |
| 4 | **안전은 인프라로 강제** | `CLAUDE.md`와 deny 규칙은 보조 장치입니다. 실제 보호는 비밀값 분리, DB 권한, OS와 Docker 권한, branch protection이 담당합니다. |

---

## 2. 전체 아키텍처

```text
[스마트폰 / 노트북 / 회사 PC]
        │  Claude 앱 (Remote Control) · SSH(Tailscale) · 브라우저 미리보기
        ▼
┌──────────────────── 미니 PC (개발 서버, 24시간) ─────────────────────────┐
│  claude-worker 계정: tmux ─ Claude Code (remote-control)                 │
│  프로젝트마다 docker-compose.dev.yml  (PROJECT_NAME / APP_PORT / DB_PORT)  │
│    ├─ app : FastAPI --reload (소스 볼륨 마운트, HOME=/tmp)                 │
│    └─ db  : PostgreSQL  ├─ <name>_dev   개발 확인용 (시드 데이터 유지)      │
│                         └─ <name>_test  pytest 전용 (매번 초기화)          │
│  .env.dev 만 존재 (운영 비밀값·운영 SSH 키 없음)                            │
└────────────────────────────────┬────────────────────────────────────────┘
                                 │ git push (feature 브랜치) → PR
                                 ▼
┌──────────────────────────── GitHub ─────────────────────────────────────┐
│  PR        → test: alembic heads 검사, up/down/up, pytest                │
│  main 머지 → test → build(이미지) → smoke test(이미지 실기동) → GHCR push  │
│            → deploy (environment: production)                            │
│  운영 비밀값: Environment Secrets (SSH 키 + 호스트 fingerprint)            │
└────────────────────────────────┬────────────────────────────────────────┘
                                 │ scp(deploy/*) + ssh(deploy.sh) · fingerprint 검증
                                 ▼
┌──────────────────────────── 운영 서버 ──────────────────────────────────┐
│  deploy.sh (flock): DB 기동 → 역할 보장 → 백업 → pull → migrate          │
│                     → 앱 교체 → /health 버전 확인 → 실패 시 자동 롤백      │
│  app     : 127.0.0.1:APP_PORT (Caddy/Nginx 뒤)  ← .env.app (DML 계정)     │
│  migrate : 배포 때만 실행                       ← .env.migrate (DDL 계정)  │
│  db      : 포트 없음, internal 네트워크          ← .env.db (admin)        │
└─────────────────────────────────────────────────────────────────────────┘
```

---

## 3. 미니 PC 개발 서버 구성

### 3-1. 권장 사양

| 용도 | CPU | RAM | 디스크 |
|---|---|---|---|
| FastAPI + PostgreSQL 단일 스택 1~2개 | 4~6코어 | 16GB | NVMe 512GB 이상 |
| 여러 프로젝트, Kafka·Qdrant·Redis 동시 실행 | 8코어 이상 | 32~64GB | NVMe 1~2TB |

공통으로 유선 LAN, 24시간 가동, BIOS의 정전 후 자동 부팅을 설정하고, 가능하면 UPS를 둡니다. OS는 Ubuntu 24.04 LTS를 권장합니다. Claude Code 자체는 GPU가 필요 없습니다.

### 3-2. 계정 분리와 Docker 권한

`docker` 그룹에 속한 계정은 **사실상 호스트 root와 같은 권한**을 가집니다. Claude Code를 실행하는 계정은 분리하세요.

| 계정 | 역할 | sudo | docker |
|---|---|---|---|
| `admin` | 미니 PC 관리 | O | O |
| `dev` (본인) | 사람의 개발 작업 | 필요 시 | O |
| `claude-worker` | Claude Code 실행 | **X** | **rootless Docker** 권장 |

- **개인용 미니 PC:** 편의상 docker 그룹을 써도 되지만, 그렇다면 **운영 SSH 키, 운영 비밀값, 사내망 관리자 자격 증명을 이 PC에 두지 않는 것**이 전제입니다.
- **업무용:** Claude 전용 VM을 쓰거나 [rootless Docker](https://docs.docker.com/engine/security/rootless/)를 사용하세요. 호스트 Docker 소켓을 컨테이너에 마운트하지 말고, 운영망 대역은 방화벽으로 차단합니다.

### 3-3. 설치

```bash
# 1) 기본 도구
sudo apt update && sudo apt install -y git make curl tmux

# 2) Docker + Compose (v2.17 이상)
curl -fsSL https://get.docker.com | sh
# 권장: claude-worker 계정은 rootless 모드 (dockerd-rootless-setuptool.sh install)

# 3) Tailscale (원격 접속 + 폰 미리보기)
curl -fsSL https://tailscale.com/install.sh | sh
sudo tailscale up --ssh

# 4) Claude Code (claude-worker 계정으로)
curl -fsSL https://claude.ai/install.sh | bash
claude   # 최초 로그인, 계정 MFA 권장
```

> 설치 명령은 바뀔 수 있으니 각 공식 문서에서 최신 명령을 확인하세요.

### 3-4. 원격 접속 방식

| 방식 | 사용 장면 | 방법 |
|---|---|---|
| **Remote Control** | 폰이나 웹에서 Claude에 지시 | tmux 안에서 `claude remote-control` 실행 후 Claude 앱의 Code 탭이나 claude.ai/code에서 접속 |
| **Tailscale SSH + tmux** | 터미널 직접 제어, 장애 복구 | `ssh claude-worker@minipc` 후 `tmux attach` |
| **VS Code Remote-SSH** | 노트북에서 코드 리뷰 | Tailscale IP로 연결 |
| **브라우저 미리보기** | 폰으로 화면 확인 | `.env.dev`의 `APP_BIND`를 Tailscale IP로 설정한 뒤 `http://100.x.y.z:<APP_PORT>` 접속 |

```bash
cd ~/projects/chatbot
tmux new -s chatbot
claude remote-control          # 이미 실행 중인 세션에서는 /remote-control
```

**재부팅 대비:** tmux는 네트워크가 끊겨도 세션을 유지하지만, PC가 재부팅되면 프로세스는 사라집니다. 개발 컨테이너는 Docker 서비스가 자동 시작되므로 `make dev-up`으로 다시 올리면 됩니다. Claude 세션은 `claude --resume`으로 이어 갈 수 있습니다. 자동 복구가 필요하면 systemd user 서비스로 tmux와 remote-control을 띄우세요.

### 3-5. 여러 프로젝트 동시 실행

`.env.dev`에서 프로젝트마다 값을 다르게 줍니다. Compose 프로젝트 이름, 볼륨, 포트가 서로 겹치지 않습니다.

| 프로젝트 | `PROJECT_NAME` | `APP_PORT` | `DB_PORT` |
|---|---|---|---|
| 챗봇 | chatbot | 8101 | 15431 |
| 에이전트 빌더 | agent | 8102 | 15432 |
| 문서 인식 | document | 8103 | 15433 |

`make dev-reset`은 `<PROJECT_NAME>-dev` 프로젝트의 볼륨만 삭제합니다.

### 3-6. 한 프로젝트에서 여러 기능 병렬 개발 (Git worktree)

```bash
git worktree add ../chatbot-meeting  -b feature/meeting-room
git worktree add ../chatbot-vacation -b feature/vacation
# 각 worktree 의 .env.dev 에서 PROJECT_NAME / APP_PORT / DB_PORT 를 다르게 → 각자 tmux + Claude 세션
```

여러 세션이 동시에 마이그레이션을 만들면 Alembic head가 갈라질 수 있습니다. CI가 head 개수를 검사하므로 갈라지면 `alembic merge heads`로 합칩니다.

---

## 4. DB 환경 및 계정 분리

### 4-1. 환경

| DB | 위치 | 데이터 | Claude 접근 | 용도 |
|---|---|---|---|---|
| **Dev** `<name>_dev` | 미니 PC 컨테이너 | 유지 (`make dev-reset`으로 시드 상태로 초기화) | 자유 | 화면과 기능 확인 |
| **Test** `<name>_dev_test` | 같은 컨테이너 | `make test`마다 초기화 | 자유 | pytest |
| **CI** | Actions 임시 컨테이너 | 일회성 | 간접 (PR) | 마이그레이션, 테스트, 이미지 smoke test |
| **Integration** (선택) | 사내 개발 DB | 유지 | Claude 전용 제한 계정 | 기존 업무 시스템 연동 |
| **Staging** (권장) | 별도 서버 | 유지 (비식별화 데이터) | 간접 (CI/CD) | 운영 직전 검증 |
| **Production** | 운영 서버 internal 네트워크 | 영구 | **차단** | 실서비스 |

### 4-2. 테스트 안전장치 (`tests/conftest.py`)

아래 조건을 **모두** 만족해야 테스트가 실행됩니다.
1. `APP_ENV == "test"` (`make test`와 CI가 설정)
2. DB 호스트가 `db`, `localhost`, `127.0.0.1` 중 하나
3. DB 이름에 `test`가 들어 있음. 운영 서버도 호스트 이름이 `db`이므로, 2번만으로는 막을 수 없어 추가한 조건입니다.

### 4-3. 운영 DB 계정 (`deploy/db-roles.sql`, 배포 때마다 멱등 실행)

| 계정 | 권한 | 사용처 |
|---|---|---|
| `POSTGRES_USER` (admin) | 슈퍼유저 | db 컨테이너, 백업, 역할 관리, 긴급 대응 |
| `MIGRATOR_USER` | 테이블 소유자, public 스키마 CREATE | `migrate` 컨테이너 (배포 시에만) |
| `APP_DB_USER` | SELECT/INSERT/UPDATE/DELETE만 | `app` 컨테이너 |

migrator가 만드는 테이블에는 `ALTER DEFAULT PRIVILEGES`로 앱 권한이 자동으로 부여됩니다. 백업을 복원한 뒤에도 객체 소유자는 migrator로 유지됩니다.

### 4-4. 사내 개발 DB와 주변 인프라 연동

```env
# .env.dev 에 추가 (예시)
INTEGRATION_DATABASE_URL=postgresql+psycopg://claude_ro:...@devdb.internal:5432/erp   # 읽기 전용 계정
```

- 사내 개발 DB에는 **Claude 전용 계정**을 만들고 SELECT 위주로 허용합니다. 쓰기는 지정한 테이블에만 주고 DDL은 금지합니다.
- Kafka 토픽과 Consumer Group, Debezium 커넥터, Qdrant 컬렉션, Redis, Taskiq 큐도 개발용으로 분리하고, `.env.dev`에 **운영 주소가 들어가지 않도록** 합니다.
- 앱이 시작할 때 Consumer나 Worker가 자동 실행되는 구조라면 `APP_ENV=test`에서는 비활성화하는 스위치를 두세요.

---

## 5. 배포 파이프라인

```text
feature ──PR──▶ [test] ─머지─▶ main ─▶ [test] → [build → smoke test → push] → [deploy]

운영 서버 deploy.sh  (flock 으로 배포/롤백 동시 실행 방지, 단계는 .deploy-state 에 기록)
  1. DB 기동 확인
  2. 역할/권한 보장 (db-roles.sql)
  3. pg_dump 백업  backups/db_<시각>_from-<이전SHA>_to-<새SHA>.sql.gz  (600 권한)
  4. 이미지 pull   (임시 DOCKER_CONFIG 로 로그인)
  5. migrate 컨테이너: alembic upgrade head  (migrator 계정)
  6. app 교체
  7. /health 응답의 version == 새 SHA 인지 확인
  → 성공: .image.env 갱신, 오래된 백업(14개/30일 초과)과 이미지(최근 5개 외) 정리
```

### 5-1. 실패 단계별 동작

| 실패 지점 | 운영 상태 | 자동 처리 |
|---|---|---|
| 1~4 (DB, 역할, 백업, pull) | 변경 없음 | 배포 중단 |
| 5 마이그레이션 | 앱은 이전 버전. Alembic은 PostgreSQL에서 트랜잭션으로 실행되므로 보통 자동 취소 | 배포 중단, 롤백 명령 안내 |
| 6 컨테이너 교체 | 새 스키마 적용 상태 | **이전 이미지로 자동 롤백** |
| 7 헬스체크 | 새 스키마 적용 상태 | **이전 이미지로 자동 롤백** |
| 최초 배포 실패 | 이전 버전 없음 | 중단, 로그 확인 |
| 배포 도중 재부팅 | `restart: unless-stopped`로 마지막 컨테이너가 다시 뜸 | 다음 배포 때 `.deploy-state` 미완료 경고 |

자동 롤백은 **앱만** 되돌립니다. 이전 앱이 새 스키마에서도 동작하려면 마이그레이션을 하위 호환되게 작성해야 합니다(10장).

### 5-2. Compose 변수 우선순위 주의

Compose는 변수를 치환할 때 **셸 환경변수를 `--env-file`보다 우선**합니다. 그래서 `deploy/lib.sh`의 `compose()` 래퍼는 항상 `env -u IMAGE_NAME -u IMAGE_TAG -u APP_PORT -u PROJECT_NAME`로 이 변수들을 지운 뒤 호출합니다. 서버에서 compose를 직접 실행할 때도 같은 방식을 쓰세요.

```bash
env -u IMAGE_TAG -u IMAGE_NAME docker compose --env-file .image.env -f docker-compose.prod.yml ps
```

---

## 6. Claude Code 안전장치

| 층 | 장치 | 막는 것 |
|---|---|---|
| 1 | 운영 비밀값과 운영 SSH 키가 미니 PC에 **없음** | 운영 접근 자체 |
| 2 | 운영 DB 계정 분리 (app = DML만) | 앱 버그나 취약점으로 인한 DDL, 권한 상승 |
| 3 | GitHub branch protection (+ CODEOWNERS) | main 직접 push, 테스트 없는 머지 |
| 4 | `environment: production` 보호 규칙 | 승인 없는 운영 배포 (요금제 제약은 8-3 참고) |
| 5 | OS 계정 분리, rootless Docker | 호스트 장악 |
| 6 | `tests/conftest.py` | 테스트가 잘못된 DB에 붙는 사고 |
| 7 | `.claude/settings.json` | main/force push, ssh/scp, `.env.prod` 읽기 차단. CI·배포·권한 파일 수정은 확인 요청 (실수 방지용) |
| 8 | `CLAUDE.md` | 작업 규칙 안내 (강제력 없음) |

**`CLAUDE.md` 예시 (프로젝트 루트)**

```markdown
# 프로젝트 규칙
- 스택: FastAPI + SQLAlchemy + Alembic + PostgreSQL 16
- 개발: `make dev-up` / 테스트: `make test` (테스트 전용 DB) / 초기화: `make dev-reset`
- 스키마 변경은 `make revision m="..."` 로 만들고 upgrade/downgrade 모두 작성
- 컬럼 삭제·이름 변경은 한 번에 하지 말 것 (expand → contract)
- 테스트를 삭제하거나 검증을 완화해서 통과시키지 말 것
- .github/, deploy/, .claude/, tests/conftest.py 는 수정 전 반드시 이유를 설명하고 확인 받기
- feature 브랜치에서 작업, 테스트 통과 후 push → PR. main 직접 push 금지
- 완료 보고: 변경 파일, 마이그레이션, 테스트 결과, 남은 이슈
```

---

## 7. 템플릿 사용법

### 7-1. 파일 구조

```text
.
├── .github/
│   ├── workflows/deploy.yml       # CI/CD
│   └── dependabot.yml             # Actions/pip 업데이트 PR
├── .claude/settings.json          # Claude Code 권한 규칙
├── docker-compose.dev.yml         # 개발: 핫 리로드 + 개발/테스트 DB
├── deploy/                        # ← 이 폴더만 운영 서버로 복사됨
│   ├── docker-compose.prod.yml    # app / migrate / db, 비밀값 파일 3개 분리
│   ├── deploy.sh  rollback.sh  lib.sh
│   ├── db-roles.sql               # admin / migrator / app 역할·권한
│   └── .env.prod.example          # .env.db / .env.migrate / .env.app 작성 예시
├── db/init/01-create-test-db.sh   # 개발 Postgres 최초 생성 시 <DB>_test 생성
├── db/seed.sql
├── scripts/dev-reset.sh
├── Makefile
├── Dockerfile / .dockerignore / .gitignore
├── app/main.py                    # 샘플: /health/live, /health, /items
├── alembic.ini, alembic/
├── tests/                         # conftest.py(안전장치), test_api.py
├── .env.dev.example
└── requirements.txt / requirements-dev.txt / pytest.ini
```

`.github/`는 저장소 **루트**에 있어야 Actions가 동작합니다. 실제 프로젝트 저장소의 루트로 복사하세요. 루트 `.gitignore`에 `*.md` 같은 규칙이 있으면 README가 커밋에서 빠지니 확인하세요.

### 7-2. 개발 서버 명령

```bash
cp .env.dev.example .env.dev     # PROJECT_NAME, APP_PORT, DB_PORT, DEV_UID/GID 수정
make dev-up                      # 빌드 + 기동 + 마이그레이션
make test                        # 테스트 DB 초기화 → 마이그레이션 → pytest (개발 DB 무변경)
make dev-reset                   # 이 프로젝트의 개발/테스트 DB 볼륨 삭제 → 마이그레이션 → 시드
make revision m="add users"      # 마이그레이션 파일 생성 (m 필수)
make migrate / make logs / make psql
```

v1.0 템플릿으로 이미 개발 DB를 만들었다면, 테스트 DB를 생성하기 위해 `make dev-reset`을 한 번 실행하세요.

### 7-3. 다른 프레임워크로 바꿀 때

| 바꿀 곳 | 내용 |
|---|---|
| `Dockerfile` | 런타임과 빌드 방식 |
| `docker-compose.prod.yml`의 `migrate.command` | `npx prisma migrate deploy`, `python manage.py migrate` 등 |
| `/health` | 응답에 `APP_VERSION` 포함 (예: `{"status":"ok","version":"<sha>"}`) |
| `deploy.yml`의 test, smoke 단계 | 언어 런타임과 테스트 명령 |

---

## 8. 운영 서버 및 GitHub 설정

### 8-1. 운영 서버 최초 준비 (1회)

```bash
# 배포 전용 계정 (이 서버에서는 docker 권한 필요. 다른 용도로 쓰지 않음)
sudo useradd -m -s /bin/bash deploy && sudo usermod -aG docker deploy
sudo mkdir -p /srv/myapp && sudo chown deploy: /srv/myapp && sudo chmod 700 /srv/myapp

# 배포용 SSH 키: 공개키만 서버에 등록 (가능하면 authorized_keys 에 from="<허용 IP>" 제한)
ssh-keygen -t ed25519 -f deploy_key -N "" -C "github-actions-deploy"

# 호스트 키 fingerprint (GitHub Secret PROD_SSH_FINGERPRINT 로 등록)
ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub | awk '{print $2}'

# 비밀값 3개: deploy/.env.prod.example 을 보고 서버에서 직접 작성
sudo -u deploy vi /srv/myapp/.env.db /srv/myapp/.env.migrate /srv/myapp/.env.app
sudo chmod 600 /srv/myapp/.env.*
```

필요한 것: Docker Compose v2.17 이상, `curl`, `flock`(util-linux). 첫 배포 때 역할과 권한이 자동으로 만들어집니다.

### 8-2. GitHub Secrets (Settings → Environments → `production`)

| Secret | 예시 | 설명 |
|---|---|---|
| `PROD_HOST` | `203.0.113.10` | 운영 서버 주소 |
| `PROD_USER` | `deploy` | 배포 계정 |
| `PROD_SSH_KEY` | `-----BEGIN OPENSSH PRIVATE KEY-----...` | 배포 개인키 |
| `PROD_SSH_FINGERPRINT` | `SHA256:abc...` | 호스트 키 검증 (중간자 공격 방지) |
| `PROD_SSH_PORT` | `22` | 생략하면 22 |
| `PROD_APP_DIR` | `/srv/myapp` | 비밀값 파일이 있는 경로 |

- **Settings → Branches:** `main` 보호를 설정합니다. PR 필수, `test` 체크 필수, (권장) CODEOWNERS 리뷰 필수로 두고 `.github/`, `deploy/`, `alembic/versions/`의 소유자를 본인으로 지정합니다.
- 운영 서버가 Tailscale 안에만 있다면 `deploy.yml`의 Tailscale 단계 주석을 해제합니다.

### 8-3. 배포 승인 정책

| 방식 | 동작 | 비고 |
|---|---|---|
| **A. 머지 = 배포** (템플릿 기본) | main 머지 즉시 운영 배포 | 사람의 PR 머지가 곧 승인입니다. 개인 프로젝트에 적합합니다. |
| **B. Required reviewers** | deploy job이 승인을 기다림 | 폰의 GitHub 앱에서 승인합니다. **비공개 저장소에서는 요금제에 따라 제공되지 않을 수 있으니 GitHub 문서에서 확인하세요.** |
| **C. 분리 (권장 확장안)** | main 머지 시 이미지 빌드와 Staging 배포까지만. 운영 배포는 `workflow_dispatch`로 SHA를 지정해 실행 | B를 쓸 수 없는 경우의 대안입니다. Staging에서 검증한 **같은 이미지(SHA/digest)**를 운영에 배포합니다. |

C 방식으로 바꾸려면 `deploy` job을 별도 워크플로로 분리하고 `on: workflow_dispatch: inputs: { sha: … }`로 받으면 됩니다. Claude 세션이 쓰는 GitHub 권한으로는 이 워크플로를 실행할 수 없게 해 두세요.

### 8-4. 리버스 프록시 예시 (Caddy)

```caddyfile
myapp.example.com {
    reverse_proxy 127.0.0.1:8000
}
```

uvicorn은 `--proxy-headers --forwarded-allow-ips "*"`로 실행됩니다. 그래서 실제 클라이언트 IP와 https 스킴이 앱에 전달됩니다(0-3 참고).

---

## 9. 장애 대응과 롤백

| 상황 | 동작 |
|---|---|
| 배포 직후 교체나 헬스체크 실패 | `deploy.sh`가 **이전 이미지로 자동 복구** (DB는 그대로) |
| 배포 후 기능 문제 (스키마는 정상) | `./rollback.sh <이전_SHA>` |
| 스키마나 데이터까지 되돌려야 함 | `./rollback.sh <이전_SHA> backups/db_….sql.gz` |

```bash
cd /srv/myapp
cat .image.env .deploy-state                # 현재 버전 / 마지막 배포 단계
ls -lt backups/                             # db_<시각>_from-<이전>_to-<새>.sql.gz
./rollback.sh 1a2b3c4…                      # 앱만
./rollback.sh 1a2b3c4… backups/db_…_from-1a2b3c4_to-9f8e7d6.sql.gz    # 앱 + DB
```

**DB 복원 절차 (`rollback.sh`)**
1. 백업 파일의 gzip 무결성을 확인합니다.
2. **임시 DB(`<DB>_restore_check`)에 시험 복원**합니다. 운영과 같은 SQL 스트림과 계정을 쓰고, 실패하면 운영 DB는 건드리지 않고 중단합니다.
3. `restore`를 입력해 확인합니다.
4. 앱을 중지하고 **현재 DB를 안전 백업**합니다(`…_before-rollback.sql.gz`).
5. **단일 트랜잭션으로 복원**합니다(스키마 비우기 → 역할 재적용 → migrator 소유로 재생성). 중간에 실패하면 전부 취소됩니다.
6. 앱을 기동하고 헬스체크합니다.

**복원하면 백업 시점 이후의 데이터는 사라집니다.** 데이터 손실을 허용할 수 없는 서비스라면 WAL 아카이빙 기반 PITR(pgBackRest, WAL-G 등)을 도입하세요(11장 P1).

---

## 10. 주의사항과 한계

1. **마이그레이션은 하위 호환되게 작성하세요 (expand → contract).** 컬럼 삭제나 이름 변경은 "추가 → 코드 전환 → 다음 배포에서 삭제" 순서로 나눕니다. 그래야 자동 롤백된 이전 앱이 새 스키마에서 동작합니다.
2. **CI 마이그레이션 검증의 한계:** 빈 DB에서 성공해도 실데이터가 있는 DB에서 성공한다는 보장은 없습니다. Staging에서 운영 스키마와 비식별 데이터로 검증하세요. 대용량 테이블은 lock 시간도 확인해야 합니다.
3. **GHCR PAT:** 서버에 없는 오래된 이미지로 롤백하려면, 배포 계정으로 `read:packages` PAT를 써서 `docker login ghcr.io`를 해 두세요. 배포 스크립트는 이 로그인을 건드리지 않습니다.
4. **외부 백업:** `backups/`는 운영 서버 디스크에만 있습니다. 서버를 통째로 잃는 경우에 대비해 S3, NAS 등으로 주기적으로 복사하고, **정기적으로 실제 복원 훈련**을 하세요.
5. **회사 정책:** 사내 소스와 데이터가 Anthropic으로 전송됩니다. 계정 유형(개인/Team/Enterprise)을 보안 담당자와 확인하세요.
6. **deny 규칙의 한계:** `.claude/settings.json`은 명령어 접두사 기준 매칭이라 우회할 수 있습니다. 실제 방어는 6장의 1~5층이 담당합니다.
7. **의존성:** `requirements.txt`는 마이너 버전까지만 고정되어 있습니다. 재현성이 중요하면 `pip-tools`나 `uv`로 lock 파일을 쓰세요.

---

## 11. 구축 및 개선 체크리스트

**v1.1에서 템플릿에 반영 완료**
- [x] Compose 변수 우선순위 롤백 버그 수정 + 이미지 검증
- [x] 운영 DB 계정 3개 분리 + 비밀값 파일 분리
- [x] 단일 트랜잭션 복원 + 임시 DB 시험 복원 + 안전 백업
- [x] 단계별 실패 처리, `.deploy-state`, 교체 실패 시 자동 롤백
- [x] flock, umask 077, 백업 개수·기간 정리, 이미지 보존 정책, 임시 DOCKER_CONFIG
- [x] SSH fingerprint 검증, Dependabot
- [x] Dev/Test DB 분리, 테스트 가드 강화
- [x] 빌드된 이미지 smoke test, Alembic head 검사
- [x] 다중 프로젝트 이름·포트 변수화, `HOME=/tmp`, `/health/live`

**1단계: 환경 구축 (직접 수행)**
- [ ] 미니 PC: Ubuntu, 자동 부팅, UPS, `claude-worker` 계정, rootless Docker
- [ ] Tailscale, Claude Code, tmux + Remote Control로 폰 접속 확인
- [ ] 템플릿을 프로젝트 저장소 루트로 복사, `make dev-up`, `make test` 통과, `CLAUDE.md` 작성
- [ ] 운영 서버: `deploy` 계정, SSH 키, 비밀값 파일 3개, 리버스 프록시와 HTTPS
- [ ] GitHub: `production` Environment, Secrets 6개, branch protection, CODEOWNERS
- [ ] 배포 승인 정책 결정 (8-3의 A/B/C)
- [ ] 첫 배포 → 일부러 실패시켜 자동 롤백 확인 → `rollback.sh`로 DB 복원 리허설
- [ ] Actions를 커밋 SHA로 고정

**P1: 검증 강화 (로드맵)**
- [ ] Staging 서버 + 운영 배포 분리 (8-3 C)
- [ ] Playwright UI 테스트, 배포 후 smoke test
- [ ] 백업 외부 복사 자동화 + 주기적 복원 테스트, PITR 검토
- [ ] 사내 개발 DB, Kafka, Qdrant 연동 설정 (4-4)
- [ ] 이미지 digest 기록, 의존성과 이미지 취약점 검사 (Trivy 등)

**P2: 원격 개발 편의성**
- [ ] code-server, CloudBeaver (개발 DB 전용)
- [ ] 개발 서버 리버스 프록시와 프로젝트별 도메인 (`chatbot.dev.example.com` 등)
- [ ] Git worktree 병렬 개발 정착 (3-6)
- [ ] systemd로 재부팅 후 자동 복구, 디스크와 로그 정리
- [ ] 배포 성공·실패 알림 (Slack, Telegram)
- [ ] 통합 AI 개발 관리 포털 (환경이 안정된 뒤)

---

## 12. 부록: 템플릿 전체 소스

> 아래 내용은 저장소의 `templates/fastapi-docker-deploy/`와 같습니다.

### `.github/workflows/deploy.yml`

```yaml
name: CI/CD

# PR        → 테스트만
# main 머지 → 테스트 → 이미지 빌드(GHCR) → 운영 배포(백업·마이그레이션·헬스체크·자동 롤백)
on:
  pull_request:
    branches: [main]
  push:
    branches: [main]
  workflow_dispatch:

permissions:
  contents: read

# 공급망 보안: 운영 SSH 키를 다루는 서드파티 액션(appleboy/*)은 커밋 SHA 로 고정 권장
#   예) uses: appleboy/ssh-action@<40자리 커밋 SHA>  # v1.x.y
#   SHA 확인: git ls-remote https://github.com/appleboy/ssh-action refs/tags/<태그>
#   고정 후에는 .github/dependabot.yml 이 새 버전을 PR 로 제안합니다.

jobs:
  test:
    runs-on: ubuntu-latest
    services:
      postgres:
        image: postgres:16-alpine
        env:
          POSTGRES_USER: test_user
          POSTGRES_PASSWORD: test_password
          POSTGRES_DB: test_db
        ports: ["5432:5432"]
        options: >-
          --health-cmd "pg_isready -U test_user -d test_db"
          --health-interval 5s
          --health-timeout 5s
          --health-retries 10
    env:
      APP_ENV: test
      DATABASE_URL: postgresql+psycopg://test_user:test_password@localhost:5432/test_db
    steps:
      - uses: actions/checkout@v4

      - uses: actions/setup-python@v5
        with:
          python-version: "3.12"
          cache: pip
          cache-dependency-path: requirements*.txt

      - name: Install dependencies
        run: pip install -r requirements.txt -r requirements-dev.txt

      - name: Single Alembic head (병렬 브랜치 마이그레이션 충돌 검사)
        run: |
          heads=$(alembic heads | wc -l)
          [ "$heads" -eq 1 ] || { alembic heads; echo "::error::Alembic head 가 ${heads}개입니다. alembic merge 필요"; exit 1; }

      - name: Migrations (upgrade → downgrade → upgrade)
        run: |
          alembic upgrade head
          alembic downgrade base
          alembic upgrade head

      - name: Tests
        run: pytest

  build-and-push:
    if: github.event_name != 'pull_request' && github.ref == 'refs/heads/main'
    needs: test
    runs-on: ubuntu-latest
    permissions:
      contents: read
      packages: write
    services:
      postgres:
        image: postgres:16-alpine
        env:
          POSTGRES_USER: smoke_user
          POSTGRES_PASSWORD: smoke_password
          POSTGRES_DB: smoke_db
        ports: ["5432:5432"]
        options: >-
          --health-cmd "pg_isready -U smoke_user -d smoke_db"
          --health-interval 5s
          --health-timeout 5s
          --health-retries 10
    outputs:
      image_name: ${{ steps.meta.outputs.image_name }}
    steps:
      - uses: actions/checkout@v4

      - name: Image name (lowercase)
        id: meta
        run: echo "image_name=ghcr.io/${GITHUB_REPOSITORY,,}" >> "$GITHUB_OUTPUT"

      - uses: docker/setup-buildx-action@v3

      - name: Build image (local, not pushed yet)
        uses: docker/build-push-action@v6
        with:
          context: .
          load: true
          build-args: |
            APP_VERSION=${{ github.sha }}
          tags: smoke/app:${{ github.sha }}
          cache-from: type=gha
          cache-to: type=gha,mode=max

      # 소스가 아니라 "실제로 배포될 이미지"가 마이그레이션·기동·/health 를 통과하는지 확인
      - name: Smoke test built image
        env:
          DATABASE_URL: postgresql+psycopg://smoke_user:smoke_password@127.0.0.1:5432/smoke_db
          IMAGE: smoke/app:${{ github.sha }}
        run: |
          docker run --rm --network host -e DATABASE_URL "$IMAGE" alembic upgrade head
          docker run -d --name smoke --network host -e DATABASE_URL -e APP_ENV=smoke "$IMAGE"
          ok=0
          for _ in $(seq 1 30); do
            if curl -fsS http://127.0.0.1:8000/health | grep -q "\"${{ github.sha }}\""; then ok=1; break; fi
            sleep 2
          done
          docker logs smoke
          [ "$ok" = 1 ] || { echo "::error::빌드된 이미지 smoke test 실패"; exit 1; }

      - uses: docker/login-action@v3
        with:
          registry: ghcr.io
          username: ${{ github.actor }}
          password: ${{ secrets.GITHUB_TOKEN }}

      - name: Push image (same build, from cache)
        uses: docker/build-push-action@v6
        with:
          context: .
          push: true
          build-args: |
            APP_VERSION=${{ github.sha }}
          tags: |
            ${{ steps.meta.outputs.image_name }}:${{ github.sha }}
            ${{ steps.meta.outputs.image_name }}:latest
          cache-from: type=gha

  deploy:
    needs: build-and-push
    runs-on: ubuntu-latest
    # Settings → Environments → production 에서 Required reviewers 를 켜면 수동 승인 후 배포
    # (비공개 저장소에서 이 기능은 GitHub 요금제에 따라 제공되지 않을 수 있음 → 가이드 8-2 참고)
    environment: production
    concurrency:
      group: deploy-production
      cancel-in-progress: false
    permissions:
      contents: read
      packages: read
    steps:
      - uses: actions/checkout@v4

      # (선택) 운영 서버가 Tailscale 안에만 있는 경우
      # - uses: tailscale/github-action@v3
      #   with:
      #     oauth-client-id: ${{ secrets.TS_OAUTH_CLIENT_ID }}
      #     oauth-secret: ${{ secrets.TS_OAUTH_SECRET }}
      #     tags: tag:ci

      - name: Upload compose & scripts
        uses: appleboy/scp-action@v0.1.7
        with:
          host: ${{ secrets.PROD_HOST }}
          username: ${{ secrets.PROD_USER }}
          key: ${{ secrets.PROD_SSH_KEY }}
          port: ${{ secrets.PROD_SSH_PORT || 22 }}
          fingerprint: ${{ secrets.PROD_SSH_FINGERPRINT }}   # 호스트 키 검증 (MITM 방지)
          source: deploy/docker-compose.prod.yml,deploy/deploy.sh,deploy/rollback.sh,deploy/lib.sh,deploy/db-roles.sql
          target: ${{ secrets.PROD_APP_DIR }}
          strip_components: 1

      - name: Deploy
        uses: appleboy/ssh-action@v1
        env:
          IMAGE_NAME: ${{ needs.build-and-push.outputs.image_name }}
          IMAGE_TAG: ${{ github.sha }}
          GHCR_USER: ${{ github.actor }}
          GHCR_TOKEN: ${{ secrets.GITHUB_TOKEN }}
          PROD_APP_DIR: ${{ secrets.PROD_APP_DIR }}
        with:
          host: ${{ secrets.PROD_HOST }}
          username: ${{ secrets.PROD_USER }}
          key: ${{ secrets.PROD_SSH_KEY }}
          port: ${{ secrets.PROD_SSH_PORT || 22 }}
          fingerprint: ${{ secrets.PROD_SSH_FINGERPRINT }}
          envs: IMAGE_NAME,IMAGE_TAG,GHCR_USER,GHCR_TOKEN,PROD_APP_DIR
          command_timeout: 15m
          script: |
            chmod 700 "$PROD_APP_DIR/deploy.sh" "$PROD_APP_DIR/rollback.sh"
            bash "$PROD_APP_DIR/deploy.sh" "$IMAGE_NAME" "$IMAGE_TAG"
```

### `.github/dependabot.yml`

```yaml
# 고정(pin)한 Actions 커밋 SHA 와 pip 의존성을 주간 PR 로 갱신
version: 2
updates:
  - package-ecosystem: github-actions
    directory: /
    schedule: { interval: weekly }
  - package-ecosystem: pip
    directory: /
    schedule: { interval: weekly }
```

### `docker-compose.dev.yml`

```yaml
# 개발 서버(미니 PC)용: 개발 DB + 코드 핫 리로드
# 실행: make dev-up   (내부적으로 docker compose --env-file .env.dev -f docker-compose.dev.yml ...)
name: ${PROJECT_NAME:?PROJECT_NAME is required (.env.dev)}-dev

services:
  app:
    build:
      context: .
      args:
        INSTALL_DEV: "true"          # pytest 등 개발 의존성 포함
    env_file: [.env.dev]
    # 호스트 파일 소유자와 맞춰서 alembic revision 등으로 생성한 파일 권한 문제 방지
    user: "${DEV_UID:-1000}:${DEV_GID:-1000}"
    environment:
      HOME: /tmp                     # UID 1000 은 이미지에 계정이 없어 HOME=/ (쓰기 불가) 이 됨 → 캐시 쓰는 도구 대비
    ports:
      # 기본은 로컬 전용. 폰에서 미리보기하려면 .env.dev 의 APP_BIND 를 Tailscale IP 로 변경
      - "${APP_BIND:-127.0.0.1}:${APP_PORT:-8000}:8000"
    volumes:
      - .:/app                       # 소스 수정 즉시 반영
    command: uvicorn app.main:app --host 0.0.0.0 --port 8000 --reload
    depends_on:
      db:
        condition: service_healthy

  db:
    image: postgres:16-alpine
    env_file: [.env.dev]
    ports:
      - "127.0.0.1:${DB_PORT:-5433}:5432"   # 호스트 로컬에서만 접속 (DBeaver 등), 외부 차단
    volumes:
      - dev_pgdata:/var/lib/postgresql/data
      - ./db/init:/docker-entrypoint-initdb.d:ro   # 최초 생성 시 <DB>_test 테스트 전용 DB 생성
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U $$POSTGRES_USER -d $$POSTGRES_DB"]
      interval: 3s
      timeout: 3s
      retries: 20

volumes:
  dev_pgdata:
```

### `deploy/docker-compose.prod.yml`

```yaml
# 운영 서버용: GHCR 에서 검증된 이미지만 실행 (소스 빌드 X)
# IMAGE_NAME / IMAGE_TAG / APP_PORT / PROJECT_NAME 은 deploy.sh 가 만드는 .image.env 로만 주입합니다.
#   env -u IMAGE_NAME -u IMAGE_TAG docker compose --env-file .image.env -f docker-compose.prod.yml ps
#
# 비밀값 파일 (운영 서버에서 수동 작성, chmod 600)
#   .env.db      : DB 관리자(슈퍼유저) + 역할 생성용 비밀번호      → db 컨테이너만
#   .env.migrate : 마이그레이션 전용 계정(테이블 소유자) URL        → migrate 컨테이너만
#   .env.app     : 앱 런타임 계정(DML 만 가능) URL 및 앱 비밀값     → app 컨테이너만
name: ${PROJECT_NAME:-myapp}-prod

x-app-image: &app-image ${IMAGE_NAME:?IMAGE_NAME is required}:${IMAGE_TAG:?IMAGE_TAG is required}

services:
  app:
    image: *app-image
    restart: unless-stopped
    env_file: [.env.app]
    ports:
      - "127.0.0.1:${APP_PORT:-8000}:8000"   # 앞단 Nginx/Caddy 리버스 프록시로만 노출
    depends_on:
      db:
        condition: service_healthy
    healthcheck:
      test: ["CMD", "python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8000/health', timeout=3)"]
      interval: 15s
      timeout: 5s
      retries: 3
      start_period: 10s
    networks: [frontend, backend]

  migrate:                     # deploy.sh 가 `run --rm migrate` 로만 실행
    image: *app-image
    profiles: [tools]
    env_file: [.env.migrate]
    command: ["alembic", "upgrade", "head"]
    networks: [backend]

  db:
    image: postgres:16-alpine
    restart: unless-stopped
    env_file: [.env.db]
    # ports 의도적으로 없음: 호스트/외부에서 운영 DB 직접 접속 불가
    volumes:
      - prod_pgdata:/var/lib/postgresql/data
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U $$POSTGRES_USER -d $$POSTGRES_DB"]
      interval: 10s
      timeout: 5s
      retries: 5
    networks: [backend]

volumes:
  prod_pgdata:

networks:
  frontend:
  backend:
    internal: true    # DB 는 인터넷 송수신 불가, app/migrate 컨테이너만 접근
```

### `deploy/deploy.sh`

```bash
#!/usr/bin/env bash
# 운영 서버에서 실행 (GitHub Actions 가 SSH 로 호출)
#   ./deploy.sh <image_name> <image_tag>
# 순서: 잠금 → DB 기동 → 역할/권한 보장 → DB 백업 → pull → 마이그레이션(migrator 계정)
#       → 앱 교체 → /health 버전 확인 → 실패 시 이전 이미지로 자동 롤백
set -euo pipefail
umask 077                                   # 백업·상태 파일은 소유자만 읽기

NEW_IMAGE_NAME="${1:?usage: deploy.sh <image_name> <image_tag>}"
NEW_TAG="${2:?usage: deploy.sh <image_name> <image_tag>}"
REGISTRY="${NEW_IMAGE_NAME%%/*}"
KEEP_BACKUPS="${KEEP_BACKUPS:-14}"
KEEP_BACKUP_DAYS="${KEEP_BACKUP_DAYS:-30}"
KEEP_IMAGES="${KEEP_IMAGES:-5}"             # 서버에 남길 SHA 이미지 수 (현재 포함, 롤백용)

cd "$(dirname "$0")"
chmod 700 deploy.sh rollback.sh 2>/dev/null || true
# shellcheck source=deploy/lib.sh
source ./lib.sh
LOG_TAG=deploy

for f in .env.db .env.migrate .env.app; do
  [[ -f "$f" ]] || { log "$f 가 없습니다. 운영 서버에 수동으로 생성하세요 (.env.prod.example 참고)."; exit 1; }
done
APP_PORT="$(env_value APP_PORT .env.app)";       APP_PORT="${APP_PORT:-8000}"
PROJECT_NAME="$(env_value PROJECT_NAME .env.app)"; PROJECT_NAME="${PROJECT_NAME:-myapp}"

acquire_lock

CUR_ENV=.image.env
NEW_ENV=.image.env.new
PREV_TAG="$(env_value IMAGE_TAG "$CUR_ENV")"
PREV_IMAGE_NAME="$(env_value IMAGE_NAME "$CUR_ENV")"
if [[ -f .deploy-state ]] && ! grep -q '^stage=done' .deploy-state; then
  log "⚠️ 이전 배포가 완료되지 않았습니다:"; sed 's/^/    /' .deploy-state
fi

TMP_DOCKER_CONFIG=""
cleanup() { rm -f "$NEW_ENV"; [[ -n "$TMP_DOCKER_CONFIG" ]] && rm -rf "$TMP_DOCKER_CONFIG"; return 0; }
trap cleanup EXIT

# CI 가 넘긴 임시 토큰은 별도 DOCKER_CONFIG 에서만 사용
# → 서버에 미리 해 둔 PAT 로그인(~/.docker/config.json)을 덮어쓰거나 지우지 않음
if [[ -n "${GHCR_TOKEN:-}" ]]; then
  TMP_DOCKER_CONFIG=$(mktemp -d)
  export DOCKER_CONFIG="$TMP_DOCKER_CONFIG"
  echo "$GHCR_TOKEN" | docker login "$REGISTRY" -u "${GHCR_USER:?GHCR_USER required}" --password-stdin >/dev/null
fi

write_image_env "$NEW_ENV" "$NEW_IMAGE_NAME" "$NEW_TAG"
assert_image "$NEW_ENV" "$NEW_IMAGE_NAME:$NEW_TAG"

rollback_app() {
  if [[ -z "$PREV_TAG" ]]; then log "최초 배포라 되돌릴 이전 버전이 없습니다."; return 1; fi
  log "이전 버전($PREV_TAG)으로 앱 자동 롤백"
  assert_image "$CUR_ENV" "$PREV_IMAGE_NAME:$PREV_TAG" || return 1
  compose "$CUR_ENV" up -d --no-deps app || return 1
  if health_ok "$PREV_TAG"; then log "이전 버전 복구 완료"; else log "⚠️ 이전 버전 복구도 실패. 수동 확인 필요"; return 1; fi
}
fail_after_migration() {
  set_state "failed:$1" "$NEW_TAG"
  log "❌ $1 실패. 최근 로그:"
  compose "$NEW_ENV" logs --tail 80 app 2>/dev/null || true
  rollback_app || true
  log "DB 는 새 마이그레이션이 적용된 상태입니다. 스키마까지 되돌리려면:"
  log "  ./rollback.sh ${PREV_TAG:-<이전_SHA>} $BACKUP"
  exit 1
}

set_state "db" "$NEW_TAG"
log "1/7 DB 기동 확인"
compose "$NEW_ENV" up -d --wait db

log "2/7 DB 역할/권한 보장 (admin / migrator / app)"
ensure_roles "$NEW_ENV"

set_state "backup" "$NEW_TAG"
log "3/7 배포 전 DB 백업"
mkdir -p backups
BACKUP="backups/db_$(date +%Y%m%d_%H%M%S)_from-${PREV_TAG:0:7}_to-${NEW_TAG:0:7}.sql.gz"
backup_db "$NEW_ENV" "$BACKUP" || { log "백업 실패 → 배포 중단 (운영 변경 없음)"; exit 1; }
log "    백업: $BACKUP ($(du -h "$BACKUP" | cut -f1))"

set_state "pull" "$NEW_TAG"
log "4/7 이미지 pull: $NEW_IMAGE_NAME:$NEW_TAG"
compose "$NEW_ENV" pull app || { log "pull 실패 → 배포 중단 (운영 변경 없음)"; exit 1; }

set_state "migrate" "$NEW_TAG"
log "5/7 마이그레이션 (migrator 계정, alembic upgrade head)"
if ! compose "$NEW_ENV" run --rm -T --no-deps migrate </dev/null; then
  set_state "failed:migrate" "$NEW_TAG"
  log "❌ 마이그레이션 실패 → 앱은 이전 버전 그대로 운영 중"
  log "   Alembic 은 PostgreSQL 에서 트랜잭션으로 실행되어 보통 자동 취소되지만, 확인 후 필요 시:"
  log "   ./rollback.sh ${PREV_TAG:-<이전_SHA>} $BACKUP"
  exit 1
fi

set_state "swap" "$NEW_TAG"
log "6/7 앱 컨테이너 교체"
compose "$NEW_ENV" up -d --no-deps app || fail_after_migration "컨테이너 교체"

set_state "health" "$NEW_TAG"
log "7/7 헬스체크 (version=$NEW_TAG)"
health_ok "$NEW_TAG" || fail_after_migration "헬스체크"

mv "$NEW_ENV" "$CUR_ENV"
set_state "done" "$NEW_TAG"

# 정리: 백업은 최근 N개 + N일 이내만 유지 / 이미지는 최근 KEEP_IMAGES 개 유지
ls -1t backups/db_*.sql.gz | tail -n +"$((KEEP_BACKUPS + 1))" | xargs -r rm --
find backups -name 'db_*.sql.gz' -mtime +"$KEEP_BACKUP_DAYS" -delete
docker images "$NEW_IMAGE_NAME" --format '{{.Tag}}' \
  | grep -vxF -e "$NEW_TAG" -e "${PREV_TAG:-__none__}" -e latest -e '<none>' \
  | tail -n +"$((KEEP_IMAGES - 1))" \
  | while read -r old; do docker rmi "$NEW_IMAGE_NAME:$old" >/dev/null 2>&1 || true; done
docker image prune -f >/dev/null
log "✅ 배포 성공: $NEW_TAG (이전: ${PREV_TAG:-없음})"
```

### `deploy/lib.sh`

```bash
# deploy.sh / rollback.sh 공통 함수 (source 해서 사용)
# shellcheck shell=bash

log() { printf '[%s %s] %s\n' "${LOG_TAG:-deploy}" "$(date +%H:%M:%S)" "$*"; }

# KEY=VALUE 파일에서 값 읽기 (따옴표/공백/CR 제거)
env_value() { grep -E "^$1=" "$2" 2>/dev/null | tail -n1 | cut -d= -f2- | tr -d '"'"'"' \r' || true; }

# docker compose 래퍼.
# ⚠️ Compose 는 변수 치환 시 "셸 환경변수 > --env-file" 순으로 우선한다.
#    SSH 액션 등이 IMAGE_TAG 를 export 해 두면 --env-file 의 이전 버전이 무시되어
#    롤백이 새(고장난) 이미지로 다시 뜨는 사고가 난다 → 해당 변수를 반드시 제거하고 호출.
compose() {
  local envf="$1"; shift
  env -u IMAGE_NAME -u IMAGE_TAG -u APP_PORT -u PROJECT_NAME \
    docker compose --env-file "$envf" -f docker-compose.prod.yml "$@"
}

# compose 가 실제로 사용할 app 이미지가 기대값과 같은지 검증
assert_image() {  # $1=env file, $2=기대 이미지
  compose "$1" config --images | grep -qxF "$2" \
    || { log "이미지 불일치: 기대=$2, compose 해석 결과=$(compose "$1" config --images | tr '\n' ' ')"; return 1; }
}

write_image_env() {  # $1=파일 $2=IMAGE_NAME $3=IMAGE_TAG
  printf 'IMAGE_NAME=%s\nIMAGE_TAG=%s\nAPP_PORT=%s\nPROJECT_NAME=%s\n' "$2" "$3" "$APP_PORT" "$PROJECT_NAME" > "$1"
}

health_ok() {  # $1 = 기대 버전(커밋 SHA)
  local body
  for _ in $(seq 1 30); do
    if body=$(curl -fsS --max-time 3 "http://127.0.0.1:${APP_PORT}/health" 2>/dev/null) && [[ "$body" == *"\"$1\""* ]]; then
      return 0
    fi
    sleep 2
  done
  return 1
}

# DB 백업 (관리자 계정, 소유자 정보 제외 → 복원 시 migrator 소유로 재생성)
backup_db() {  # $1=env file $2=출력 파일
  # </dev/null: exec 가 스크립트의 표준입력(확인 입력 등)을 삼키지 않도록
  if ! compose "$1" exec -T db sh -c 'pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" --no-owner' </dev/null | gzip > "$2"; then
    rm -f "$2"; return 1
  fi
  gzip -t "$2"
}

# 역할/권한 보장 SQL 을 표준출력으로 (psql 변수는 db 컨테이너 env 로 채움)
# TARGET_DB 를 지정하면 다른 DB(예: 시험 복원용)에 실행
PSQL_ADMIN='psql -q -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "${TARGET_DB:-$POSTGRES_DB}" -v migrator="$MIGRATOR_USER" -v migrator_pw="$MIGRATOR_PASSWORD" -v app="$APP_DB_USER" -v app_pw="$APP_DB_PASSWORD"'
ensure_roles() {  # $1=env file
  compose "$1" exec -T db sh -c "$PSQL_ADMIN" < db-roles.sql >/dev/null
}

# 배포/롤백 동시 실행 방지 (같은 잠금 파일 공유)
acquire_lock() {
  exec 9>.deploy.lock
  flock -n 9 || { log "다른 배포/롤백이 진행 중입니다 (.deploy.lock)"; exit 1; }
}

set_state() {  # 재부팅 등으로 중단됐을 때 마지막 단계 확인용
  printf 'time=%s\nstage=%s\nfrom=%s\nto=%s\n' "$(date -Is)" "$1" "${PREV_TAG:-none}" "${2:-}" > .deploy-state
}
```

### `deploy/rollback.sh`

```bash
#!/usr/bin/env bash
# 운영 서버에서 수동 실행
#   ./rollback.sh <image_tag>                     # 앱만 이전 이미지로
#   ./rollback.sh <image_tag> <backup.sql.gz>     # 앱 + DB 를 백업 시점으로
# DB 복원 절차: 백업 무결성 → 임시 DB 에 시험 복원 → 현재 DB 안전 백업
#               → 앱 중지 → 단일 트랜잭션 복원(실패 시 전체 취소) → 앱 기동/헬스체크
set -euo pipefail
umask 077
cd "$(dirname "$0")"
# shellcheck source=deploy/lib.sh
source ./lib.sh
LOG_TAG=rollback

TAG="${1:?usage: rollback.sh <image_tag> [backup.sql.gz]}"
BACKUP="${2:-}"
IMAGE_NAME_VAL="$(env_value IMAGE_NAME .image.env)"; IMAGE_NAME_VAL="${ROLLBACK_IMAGE_NAME:-$IMAGE_NAME_VAL}"
: "${IMAGE_NAME_VAL:?이미지 이름을 알 수 없습니다. ROLLBACK_IMAGE_NAME=ghcr.io/<owner>/<repo> ./rollback.sh ... 로 실행}"
APP_PORT="$(env_value APP_PORT .env.app)";         APP_PORT="${APP_PORT:-8000}"
PROJECT_NAME="$(env_value PROJECT_NAME .env.app)"; PROJECT_NAME="${PROJECT_NAME:-myapp}"

# 복원 SQL 스트림: 스키마 비우기 → 역할/권한 재적용 → migrator 소유로 백업 재생성
# (psql -1 로 실행 → 중간에 하나라도 실패하면 전체 취소)
restore_stream() {
  echo 'DROP SCHEMA public CASCADE;'
  echo 'CREATE SCHEMA public;'
  cat db-roles.sql
  echo 'SET ROLE :"migrator";'
  gunzip -c "$1"
  echo 'RESET ROLE;'
}

acquire_lock
ENV_FILE=.image.env.rollback
trap 'rm -f "$ENV_FILE"' EXIT
write_image_env "$ENV_FILE" "$IMAGE_NAME_VAL" "$TAG"
assert_image "$ENV_FILE" "$IMAGE_NAME_VAL:$TAG"

if ! docker image inspect "$IMAGE_NAME_VAL:$TAG" >/dev/null 2>&1; then
  log "로컬에 이미지가 없어 pull 합니다 (서버에 read:packages PAT 로그인 필요)"
  compose "$ENV_FILE" pull app
fi

if [[ -n "$BACKUP" ]]; then
  [[ -f "$BACKUP" ]] || { log "백업 파일 없음: $BACKUP"; exit 1; }
  gzip -t "$BACKUP" || { log "백업 파일 손상: $BACKUP"; exit 1; }
  compose "$ENV_FILE" up -d --wait db </dev/null

  log "1) 임시 DB 에 시험 복원 — 운영과 같은 절차/계정(migrator)으로, 운영 DB 는 무변경"
  CHECK_DB='"${POSTGRES_DB}_restore_check"'
  compose "$ENV_FILE" exec -T db sh -c "dropdb -U \"\$POSTGRES_USER\" --if-exists $CHECK_DB && createdb -U \"\$POSTGRES_USER\" $CHECK_DB" </dev/null
  if ! restore_stream "$BACKUP" | compose "$ENV_FILE" exec -T db sh -c 'TARGET_DB="${POSTGRES_DB}_restore_check"; '"$PSQL_ADMIN -1 -f -" >/dev/null; then
    compose "$ENV_FILE" exec -T db sh -c "dropdb -U \"\$POSTGRES_USER\" --if-exists $CHECK_DB" </dev/null || true
    log "❌ 시험 복원 실패 → 운영 DB 는 건드리지 않고 중단"; exit 1
  fi
  compose "$ENV_FILE" exec -T db sh -c "dropdb -U \"\$POSTGRES_USER\" $CHECK_DB" </dev/null
  log "   시험 복원 성공"

  answer=""
  read -r -p "운영 DB 를 $BACKUP 내용으로 덮어씁니다 (백업 이후 데이터는 사라짐). 계속하려면 'restore' 입력: " answer || true
  [[ "$answer" == "restore" ]] || { log "취소 (입력: '${answer}')"; exit 1; }

  SAFETY="backups/db_$(date +%Y%m%d_%H%M%S)_before-rollback.sql.gz"
  compose "$ENV_FILE" stop app </dev/null
  backup_db "$ENV_FILE" "$SAFETY" || { log "안전 백업 실패 → 중단 (앱 재기동 필요: compose up -d app)"; exit 1; }
  log "2) 현재 DB 안전 백업: $SAFETY"

  log "3) 단일 트랜잭션 복원 (중간 실패 시 전부 취소되어 복원 전 상태 유지)"
  restore_stream "$BACKUP" | compose "$ENV_FILE" exec -T db sh -c "$PSQL_ADMIN -1 -f -" >/dev/null \
    || { log "❌ 복원 실패 → 트랜잭션 취소, DB 는 복원 전 상태. 앱을 다시 올리세요."; exit 1; }
  log "   DB 복원 완료"
fi

compose "$ENV_FILE" up -d --no-deps app
if health_ok "$TAG"; then
  cp "$ENV_FILE" .image.env
  PREV_TAG=""; set_state "done(rollback)" "$TAG"
  log "✅ 롤백 완료: $TAG"
else
  log "❌ 헬스체크 실패. compose logs app 확인"; exit 1
fi
```

### `deploy/db-roles.sql`

```sql
-- 운영 DB 역할(계정) 보장: 배포 때마다 멱등 실행 (DB 관리자 = POSTGRES_USER 로 실행)
--   :migrator / :migrator_pw  → 마이그레이션 전용. 테이블 소유자, 슈퍼유저 아님
--   :app      / :app_pw       → 앱 런타임. SELECT/INSERT/UPDATE/DELETE 만 가능 (DDL 불가)
SELECT format('CREATE ROLE %I LOGIN', :'migrator')
 WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'migrator') \gexec
SELECT format('CREATE ROLE %I LOGIN', :'app')
 WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'app') \gexec

SELECT format('ALTER ROLE %I WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION PASSWORD %L', :'migrator', :'migrator_pw') \gexec
SELECT format('ALTER ROLE %I WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION PASSWORD %L', :'app', :'app_pw') \gexec

REVOKE CREATE ON SCHEMA public FROM PUBLIC;
SELECT format('GRANT CONNECT ON DATABASE %I TO %I, %I', current_database(), :'migrator', :'app') \gexec
SELECT format('GRANT USAGE, CREATE ON SCHEMA public TO %I', :'migrator') \gexec
SELECT format('GRANT USAGE ON SCHEMA public TO %I', :'app') \gexec

-- migrator 가 앞으로 만드는 테이블/시퀀스에 app 권한 자동 부여
SELECT format('ALTER DEFAULT PRIVILEGES FOR ROLE %I IN SCHEMA public GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO %I', :'migrator', :'app') \gexec
SELECT format('ALTER DEFAULT PRIVILEGES FOR ROLE %I IN SCHEMA public GRANT USAGE, SELECT ON SEQUENCES TO %I', :'migrator', :'app') \gexec
-- 이미 있는 객체
SELECT format('GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO %I', :'app') \gexec
SELECT format('GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO %I', :'app') \gexec
```

### `deploy/.env.prod.example`

```text
# ─────────────────────────────────────────────────────────────────────────
# 운영 서버의 PROD_APP_DIR 에 아래 3개 파일로 "나눠서" 직접 작성하고 chmod 600
# 실제 값은 Git / 개발 서버 / Claude Code 어디에도 두지 않습니다.
# (값 뒤에 주석을 붙이지 마세요. 주석은 별도 줄에만)
# ─────────────────────────────────────────────────────────────────────────

# ===== .env.db  (db 컨테이너 전용) =====
# POSTGRES_USER: 슈퍼유저. 초기 구성 / 백업 / 긴급 대응용
POSTGRES_USER=myapp_admin
POSTGRES_PASSWORD=__ADMIN_PASSWORD__
POSTGRES_DB=myapp
# 아래 두 계정은 deploy.sh 가 자동 생성하고 비밀번호를 동기화
MIGRATOR_USER=myapp_migrator
MIGRATOR_PASSWORD=__MIGRATOR_PASSWORD__
APP_DB_USER=myapp_app
APP_DB_PASSWORD=__APP_PASSWORD__

# ===== .env.migrate  (마이그레이션 컨테이너 전용: 테이블 소유자, DDL 가능) =====
DATABASE_URL=postgresql+psycopg://myapp_migrator:__MIGRATOR_PASSWORD__@db:5432/myapp

# ===== .env.app  (앱 컨테이너 전용: SELECT/INSERT/UPDATE/DELETE 만 가능) =====
APP_ENV=production
# compose 프로젝트명, 호스트 포트 (한 서버에 여러 앱이면 다르게)
PROJECT_NAME=myapp
APP_PORT=8000
DATABASE_URL=postgresql+psycopg://myapp_app:__APP_PASSWORD__@db:5432/myapp
# APP_VERSION 은 설정하지 마세요 (이미지에 커밋 SHA 로 내장, 배포 검증에 사용)
```

### `Dockerfile`

```dockerfile
FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1

WORKDIR /app

COPY requirements.txt requirements-dev.txt ./
ARG INSTALL_DEV=false
RUN pip install -r requirements.txt \
 && if [ "$INSTALL_DEV" = "true" ]; then pip install -r requirements-dev.txt; fi

COPY . .

# CI 에서 커밋 SHA 를 주입 → /health 응답으로 배포 버전 확인
ARG APP_VERSION=dev
ENV APP_VERSION=${APP_VERSION}

RUN useradd --create-home --uid 10001 appuser
USER appuser

EXPOSE 8000
# 리버스 프록시(Caddy/Nginx) 뒤: X-Forwarded-For/Proto 신뢰
# 컨테이너에서 보이는 프록시 IP 는 127.0.0.1 이 아니라 Docker 게이트웨이(172.x) 이므로 "*" 사용.
# 운영 compose 가 포트를 127.0.0.1 에만 열기 때문에 로컬 프록시 외에는 접근 불가 → 안전.
CMD ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000", "--proxy-headers", "--forwarded-allow-ips", "*"]
```

### `.dockerignore`

```text
.git
.github
.claude
.env
.env.*
!.env.*.example
.image.env*
backups/
deploy/
**/__pycache__
*.pyc
.pytest_cache
.venv
```

### `.gitignore`

```text
# 비밀값: 절대 커밋 금지
.env
.env.dev
.env.prod
deploy/.env.prod
.image.env*
backups/

__pycache__/
*.pyc
.pytest_cache/
.venv/
```

### `.env.dev.example`

```text
# cp .env.dev.example .env.dev  (개발 서버에만 둠, 커밋 금지)
APP_ENV=development

# 프로젝트마다 다르게: compose 프로젝트/볼륨 이름과 포트가 겹치지 않도록
#   예) chatbot 8101/15431, agent 8102/15432 ...
PROJECT_NAME=myapp
DB_PORT=5433

# 폰 미리보기 시 Tailscale IP 로 변경 (예: 100.x.y.z)
APP_BIND=127.0.0.1
APP_PORT=8000

# `id -u` / `id -g` 결과
DEV_UID=1000
DEV_GID=1000

POSTGRES_USER=myapp_dev
POSTGRES_PASSWORD=dev_password_change_me
POSTGRES_DB=myapp_dev
DATABASE_URL=postgresql+psycopg://myapp_dev:dev_password_change_me@db:5432/myapp_dev
# make test 전용 DB (db/init 스크립트가 자동 생성, 테스트마다 초기화됨)
TEST_DATABASE_URL=postgresql+psycopg://myapp_dev:dev_password_change_me@db:5432/myapp_dev_test
```

### `Makefile`

```makefile
# 개발 서버(미니 PC)용 단축 명령
COMPOSE_DEV := docker compose --env-file .env.dev -f docker-compose.dev.yml

.PHONY: dev-up dev-down dev-reset migrate revision test logs psql

dev-up:      ## 개발 환경 기동 + 마이그레이션
	$(COMPOSE_DEV) up -d --build --wait
	$(COMPOSE_DEV) exec -T app alembic upgrade head

dev-down:    ## 중지 (데이터 유지)
	$(COMPOSE_DEV) down

dev-reset:   ## 개발 DB 완전 초기화 + 시드
	./scripts/dev-reset.sh

migrate:     ## alembic upgrade head
	$(COMPOSE_DEV) exec -T app alembic upgrade head

revision:    ## 새 마이그레이션 파일: make revision m="add users table"
	@test -n "$(m)" || { echo 'usage: make revision m="설명"'; exit 1; }
	$(COMPOSE_DEV) exec -T app alembic revision -m "$(m)"

test:        ## 테스트 전용 DB(<DB>_test)를 매번 초기화 후 pytest (개발 DB 는 건드리지 않음)
	$(COMPOSE_DEV) exec -T app sh -c 'export APP_ENV=test DATABASE_URL="$$TEST_DATABASE_URL" \
	  && alembic downgrade base && alembic upgrade head && pytest'

logs:
	$(COMPOSE_DEV) logs -f app

psql:
	$(COMPOSE_DEV) exec db sh -c 'psql -U "$$POSTGRES_USER" -d "$$POSTGRES_DB"'
```

### `scripts/dev-reset.sh`

```bash
#!/usr/bin/env bash
# 개발 DB 완전 초기화: 볼륨 삭제 → 마이그레이션 → 시드 데이터 → 앱 기동
set -euo pipefail
cd "$(dirname "$0")/.."
compose() { docker compose --env-file .env.dev -f docker-compose.dev.yml "$@"; }

PROJECT_NAME=$(grep -E '^PROJECT_NAME=' .env.dev | cut -d= -f2-)
[[ -n "$PROJECT_NAME" ]] || { echo ".env.dev 에 PROJECT_NAME 이 없습니다." >&2; exit 1; }
echo "▶ '${PROJECT_NAME}-dev' 프로젝트의 개발/테스트 DB 볼륨만 삭제합니다 (다른 프로젝트 영향 없음)."

compose down -v --remove-orphans
compose up -d --wait db
compose run --rm --no-deps app alembic upgrade head
compose exec -T db sh -c 'psql -q -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB"' < db/seed.sql
compose up -d app
echo "✅ 개발 DB 초기화 완료"
```

### `db/init/01-create-test-db.sh`

```bash
#!/bin/sh
# 개발 Postgres 최초 생성 시 1회 실행: 테스트 전용 DB <POSTGRES_DB>_test 생성
set -eu
psql -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "CREATE DATABASE \"${POSTGRES_DB}_test\" OWNER \"$POSTGRES_USER\";"
```

### `db/seed.sql`

```sql
-- 개발 DB 더미 데이터 (마이그레이션 이후 make dev-reset 이 적용)
INSERT INTO items (name) VALUES ('샘플 아이템 1'), ('샘플 아이템 2'), ('샘플 아이템 3');
```

### `.claude/settings.json`

```json
{
  "permissions": {
    "deny": [
      "Read(./.env.prod)",
      "Read(./deploy/.env.prod)",
      "Bash(git push origin main:*)",
      "Bash(git push -u origin main:*)",
      "Bash(git push origin HEAD:main:*)",
      "Bash(git push -f:*)",
      "Bash(git push --force:*)",
      "Bash(git push --force-with-lease:*)",
      "Bash(ssh:*)",
      "Bash(scp:*)"
    ],
    "ask": [
      "Bash(git push:*)",
      "Bash(make dev-reset:*)",
      "Bash(./scripts/dev-reset.sh:*)",
      "Edit(./.github/**)",
      "Write(./.github/**)",
      "Edit(./deploy/**)",
      "Write(./deploy/**)",
      "Edit(./.claude/**)",
      "Write(./.claude/**)",
      "Edit(./tests/conftest.py)",
      "Edit(./pytest.ini)"
    ]
  }
}
```

### `requirements.txt`

```text
fastapi==0.115.*
uvicorn[standard]==0.32.*
sqlalchemy==2.0.*
psycopg[binary]==3.2.*
alembic==1.14.*
```

### `requirements-dev.txt`

```text
pytest==8.*
httpx==0.28.*
```

### `pytest.ini`

```ini
[pytest]
testpaths = tests
pythonpath = .
addopts = -q -p no:cacheprovider
```

### `app/main.py`

```python
import os

from fastapi import FastAPI, HTTPException
from pydantic import BaseModel
from sqlalchemy import create_engine, text

engine = create_engine(os.environ["DATABASE_URL"], pool_pre_ping=True)
app = FastAPI(title="myapp")


class ItemIn(BaseModel):
    name: str


@app.get("/health/live")
def health_live():
    """프로세스 생존 여부만 (DB 확인 없음)."""
    return {"status": "alive"}


@app.get("/health")
def health():
    """요청 처리 가능 여부(DB 연결) + 실행 중인 버전. 배포 스크립트가 버전 일치를 확인."""
    try:
        with engine.connect() as conn:
            conn.execute(text("SELECT 1"))
    except Exception as exc:  # noqa: BLE001
        raise HTTPException(status_code=503, detail="database unavailable") from exc
    return {"status": "ok", "version": os.getenv("APP_VERSION", "dev")}


@app.get("/items")
def list_items():
    with engine.connect() as conn:
        rows = conn.execute(text("SELECT id, name FROM items ORDER BY id")).mappings().all()
    return [dict(r) for r in rows]


@app.post("/items", status_code=201)
def create_item(item: ItemIn):
    with engine.begin() as conn:
        row = conn.execute(
            text("INSERT INTO items (name) VALUES (:name) RETURNING id, name"),
            {"name": item.name},
        ).mappings().one()
    return dict(row)
```

### `alembic.ini`

```ini
[alembic]
script_location = alembic
# DB 접속 정보는 환경변수 DATABASE_URL 에서 읽습니다 (alembic/env.py)
```

### `alembic/env.py`

```python
import os

from alembic import context
from sqlalchemy import create_engine, pool

DATABASE_URL = os.environ["DATABASE_URL"]
target_metadata = None  # SQLAlchemy 모델 사용 시 Base.metadata 로 교체 (autogenerate)


def run_migrations_offline() -> None:
    context.configure(url=DATABASE_URL, target_metadata=target_metadata, literal_binds=True)
    with context.begin_transaction():
        context.run_migrations()


def run_migrations_online() -> None:
    engine = create_engine(DATABASE_URL, poolclass=pool.NullPool)
    with engine.connect() as connection:
        context.configure(connection=connection, target_metadata=target_metadata)
        with context.begin_transaction():
            context.run_migrations()


if context.is_offline_mode():
    run_migrations_offline()
else:
    run_migrations_online()
```

### `alembic/script.py.mako`

```mako
"""${message}

Revision ID: ${up_revision}
Revises: ${down_revision | comma,n}
Create Date: ${create_date}
"""
from alembic import op
import sqlalchemy as sa
${imports if imports else ""}

revision = ${repr(up_revision)}
down_revision = ${repr(down_revision)}
branch_labels = ${repr(branch_labels)}
depends_on = ${repr(depends_on)}


def upgrade() -> None:
    ${upgrades if upgrades else "pass"}


def downgrade() -> None:
    ${downgrades if downgrades else "pass"}
```

### `alembic/versions/0001_create_items.py`

```python
"""create items table

Revision ID: 0001
Revises:
"""
from alembic import op
import sqlalchemy as sa

revision = "0001"
down_revision = None
branch_labels = None
depends_on = None


def upgrade() -> None:
    op.create_table(
        "items",
        sa.Column("id", sa.Integer, primary_key=True),
        sa.Column("name", sa.String(200), nullable=False),
        sa.Column("created_at", sa.DateTime(timezone=True), server_default=sa.func.now(), nullable=False),
    )


def downgrade() -> None:
    op.drop_table("items")
```

### `tests/conftest.py`

```python
"""테스트가 운영 DB 를 건드리지 못하게 하는 안전장치."""
import os
from urllib.parse import urlparse

import pytest

ALLOWED_DB_HOSTS = {"localhost", "127.0.0.1", "db"}


def pytest_configure(config):
    if os.getenv("APP_ENV") != "test":
        pytest.exit(f"APP_ENV={os.getenv('APP_ENV')!r}. 테스트는 APP_ENV=test 에서만 실행합니다 (make test).", returncode=2)
    url = urlparse(os.environ.get("DATABASE_URL", ""))
    if url.hostname not in ALLOWED_DB_HOSTS:
        pytest.exit(f"테스트 DB 호스트 '{url.hostname}' 는 허용 목록 {sorted(ALLOWED_DB_HOSTS)} 에 없습니다.", returncode=2)
    db_name = url.path.lstrip("/")
    if "test" not in db_name:
        pytest.exit(f"DB 이름 '{db_name}' 에 'test' 가 없습니다. 테스트는 테스트 전용 DB 에서만 실행합니다 (make test).", returncode=2)
```

### `tests/test_api.py`

```python
from fastapi.testclient import TestClient

from app.main import app

client = TestClient(app)


def test_health():
    res = client.get("/health")
    assert res.status_code == 200
    assert res.json()["status"] == "ok"


def test_create_and_list_items():
    res = client.post("/items", json={"name": "pytest-item"})
    assert res.status_code == 201
    created = res.json()

    items = client.get("/items").json()
    assert created in items
```
