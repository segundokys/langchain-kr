# Claude Code 원격 바이브 코딩 개발 환경 가이드 (v1.2)

> 미니 PC 개발 서버, 개발·테스트 DB 격리, main 머지 시 운영 서버 자동 배포
>
> 기준 스택은 FastAPI + Alembic + PostgreSQL 16 + Docker Compose + GitHub Actions입니다.
> **GitHub Free 플랜의 비공개 저장소** 기준이며, 운영 배포는 Pull 방식입니다.
> 템플릿 소스는 `templates/fastapi-docker-deploy/`에 있습니다. 문서 끝의 12장 부록에 전체를 수록했습니다.

---

## 목차

0. [변경 사항 (v1.2 / v1.1)](#0-변경-사항-v12--v11)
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

## 0. 변경 사항 (v1.2 / v1.1)

### 0-A. v1.2: GitHub Free 플랜 + 비공개 저장소 대응

**왜 바꿨나요?** Free 플랜의 비공개 저장소에서는 아래 기능을 쓸 수 없습니다.

| 기능 | Free + 비공개 | v1.1에서의 역할 |
|---|---|---|
| Environment / Environment secrets | ❌ (Pro 이상) | 운영 SSH 키를 main 배포 job에만 노출 |
| Branch protection / Rulesets | ❌ (Pro 이상) | main에 직접 push 금지, PR 필수 |
| Required reviewers | ❌ (Enterprise) | 배포 승인 |

이 상태에서 운영 SSH 키를 **Repository secret**에 넣으면, **어느 브랜치의 워크플로든 그 키를 읽을 수 있습니다.** Claude가 push한 브랜치도 마찬가지입니다. 배포 계정은 docker 그룹이므로, 결국 운영 서버의 root 권한이 노출되는 것과 같습니다.

**해결: Pull 배포 (`deploy/deployer.sh`)**
- GitHub에는 **운영 비밀값을 하나도 두지 않습니다.** CI는 테스트와 이미지 smoke test만 하고 secrets를 쓰지 않습니다.
- 운영 서버의 systemd 타이머가 1분마다 다음을 확인합니다.
  1. `refs/heads/main`의 새 커밋이 있는지
  2. 그 커밋에 대한 CI(push 이벤트)가 성공했는지 (GitHub API로 확인)
  3. 조건을 만족하면 **서버가 그 커밋을 직접 빌드**하고 `deploy.sh`로 배포
- 이미지 레지스트리(GHCR)가 필요 없습니다. 그래서 레지스트리 토큰이나 PAT를 다룰 필요도 없고, 다른 브랜치가 이미지 태그를 덮어써서 위조하는 문제도 없습니다.
- 서버에는 이 저장소 하나에 대한 **읽기 전용 fine-grained PAT**만 둡니다.
- **승인 모드:** `DEPLOY_APPROVAL=manual`로 두면 사람이 운영 서버에서 `./deployer.sh approve latest`를 실행해야 배포됩니다. Claude가 닿을 수 없는 승인 단계라서, 없어진 branch protection을 대신하는 확실한 관문이 됩니다.

**v1.2 테스트 결과** (로컬 bare repo와 가짜 GitHub API로 재현)

| 시나리오 | 결과 |
|---|---|
| CI가 아직 성공하지 않은 커밋 | 배포하지 않고 대기 |
| CI 성공 | 서버에서 빌드 후 배포, `/health` 버전 일치 |
| main이 아닌 브랜치의 커밋 (CI 성공으로 표시) | 배포하지 않음 |
| 고장난 커밋 | 이전 버전으로 자동 롤백. 실패 기록을 남기고 재시도하지 않음 |
| manual 모드 | 승인 전에는 대기, `approve latest` 후 배포 |
| `rollback.sh` 실행 | 자동 배포가 일시정지되어 main을 곧바로 다시 배포하지 않음 |
| 저장소의 `deploy/` 파일 변경 | 배포할 때 서버의 스크립트가 자동 갱신됨 (`deployer.sh` 자신은 수동 갱신) |
| 토큰 | 프로세스 인자에 노출되지 않음 (askpass, 헤더 파일 사용) |

**v1.2에서 고친 버그:** 첫 배포처럼 정리할 과거 이미지가 하나도 없으면, 배포는 성공했는데도 `deploy.sh`가 실패로 종료했습니다(`grep` 결과 없음 + `pipefail`). 정리 단계에는 `|| true`를 붙였습니다.

**추가된 것:** `templates/new-project.sh`. 폰에서 새 프로젝트를 만들 때 쓰는 스크립트입니다(3-7).

**운영 서버 설치 스크립트:** `templates/setup-prodserver.sh`(8-2). 운영 비밀값을 서버에서 직접 생성하고 토큰 권한을 확인합니다.

**미니 PC 설치 스크립트:** `templates/setup-minipc.sh`(3-3). rootless Docker에서 개발 컨테이너가 만든 파일의 소유자가 바뀌던 문제도 `new-project`에서 함께 해결했습니다.

**정리된 것:** CI 실행 환경 비교(GitHub 기본 러너, 자체 러너, GitLab·Gitea)를 8-4에 추가했습니다.

### 0-B. v1.1

> v1.1의 SSH/GHCR Push 배포 관련 항목(fingerprint, 임시 DOCKER_CONFIG, Environment)은 v1.2에서 Pull 배포로 대체되었습니다. 나머지(DB 계정 분리, 복원, 잠금, 테스트 DB 등)는 그대로 유효합니다.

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
| 2 | **Git이 유일한 진실** | Claude는 브랜치에서 작업하고 PR까지만 만듭니다. 운영에는 main의 CI 통과 커밋만 반영됩니다. Free 플랜은 main 보호를 강제할 수 없으므로, **사람의 승인은 운영 서버의 manual 모드로 강제**합니다(8-3). |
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
│  main push → test → image-smoke (이미지 빌드·실기동 검증, push 안 함)       │
│  운영 비밀값: 없음 (Free 플랜 비공개 저장소는 secrets 를 브랜치별로 못 막음)│
└────────────────────────────────▲────────────────────────────────────────┘
                                 │ 운영 서버가 1분마다 조회 (읽기 전용 PAT, outbound 만)
                                 │ main 새 커밋? → 그 SHA 의 CI 성공? → (manual 이면 승인?)
┌──────────────────────────── 운영 서버 ──────────────────────────────────┐
│  deployer.sh (systemd timer): git fetch → 서버에서 docker build          │
│  deploy.sh (flock): DB 기동 → 역할 보장 → 백업 → migrate                  │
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

### 3-3. 설치 (`setup-minipc.sh`)

Ubuntu 24.04 LTS를 설치한 직후, 관리자 계정으로 키트 폴더(`templates/`)에서 다음을 실행합니다.

```bash
cd vibe-coding-kit/templates          # 내려받은 압축 파일을 푼 위치
sudo ./setup-minipc.sh                # 옵션: --docker-mode group, --firewall, --skip <단계>, -y
```

| 단계 | 하는 일 |
|---|---|
| base | git, make, curl, tmux, jq, uidmap 등 기본 패키지 |
| docker | Docker Engine 공식 apt 저장소 (compose, buildx, rootless 포함) |
| user | Claude 실행 계정 `claude-worker` 생성 (sudo 없음) |
| docker-access | **rootless Docker**(기본): subuid, Ubuntu 24.04 AppArmor 프로필, linger(부팅 시 자동 시작), `DOCKER_HOST`. `--docker-mode group`이면 docker 그룹 |
| tailscale | 설치 + `tailscale up --ssh` (`TS_AUTHKEY` 환경변수가 있으면 비대화식) |
| claude | 실행 계정에 Claude Code 설치 |
| gh | GitHub CLI |
| kit | `~/templates`, `~/bin/new-project`, `~/projects/CLAUDE.md`와 `.claude/settings.json`(런처 규칙), systemd user 서비스 `claude-launcher` |
| updates | 자동 보안 업데이트 |
| (선택) `--firewall` | ufw: 들어오는 연결은 tailscale0 + OpenSSH만 허용 |

여러 번 실행해도 안전합니다. 이미 끝난 단계는 건너뜁니다. 템플릿은 새 버전으로 바꾸고 이전 것은 `.bak-날짜`로 백업합니다. 런처의 `CLAUDE.md`와 설정은 직접 수정했을 수 있으므로 덮어쓰지 않습니다.

**설치 후 직접 할 일**(스크립트가 마지막에 순서대로 출력합니다)

```bash
sudo -iu claude-worker
claude                                    # 로그인 (계정 MFA 권장), 끝나면 /exit
gh auth login && gh auth setup-git        # fine-grained PAT, 필요한 저장소만
systemctl --user enable --now claude-launcher   # 런처 세션 상시 실행 (tmux: launcher)
tmux attach -t launcher                   # 처음 한 번 확인 (빠져나오기: Ctrl-b d)
```

BIOS에서 **정전 후 자동 부팅**(AC Power Recovery)을 켜고, 가능하면 UPS를 연결하세요.

**rootless Docker와 파일 소유자:** rootless 모드에서는 컨테이너의 root(UID 0)가 호스트의 `claude-worker`에 대응합니다. 그래서 `new-project`는 rootless를 감지하면 `.env.dev`에 `DEV_UID=0`, `DEV_GID=0`을 씁니다. 다른 UID(예: 1000)를 쓰면, 컨테이너가 만든 파일(Alembic revision 등)이 호스트에서 `101000` 같은 UID의 소유가 되어 Claude가 수정할 수 없습니다.

> 설치 명령의 공식 저장소 주소는 바뀔 수 있습니다. 실패하면 Docker, Tailscale, Claude Code, GitHub CLI 공식 문서에서 확인하세요.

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

**재부팅 대비:** tmux는 네트워크가 끊겨도 세션을 유지하지만, PC가 재부팅되면 프로세스는 사라집니다. 개발 컨테이너는 Docker 서비스가 자동 시작되므로 `make dev-up`으로 다시 올리면 됩니다. Claude 세션은 `claude --resume`으로 이어 갈 수 있습니다. 런처 세션은 `claude-launcher` 서비스가 부팅할 때 자동으로 다시 띄웁니다(3-3). 개별 프로젝트 세션은 런처에게 "chatbot 세션 다시 시작해줘"라고 하면 됩니다.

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

### 3-7. 폰에서 새 프로젝트 시작하기 (런처 세션)

Remote Control 세션은 **이미 있는 폴더**에서만 열 수 있습니다. 그래서 폰만으로는 새 폴더를 만들기 어렵습니다. 해결 방법은 `~/projects` 폴더에 **항상 켜 두는 "런처" 세션**을 하나 두는 것입니다.

`setup-minipc.sh`(3-3)가 `new-project`, 런처 규칙, 서비스를 모두 설치합니다. 수동으로 띄우려면 다음과 같이 합니다.

```bash
tmux new -d -s launcher -c ~/projects 'claude remote-control'
```

**폰에서 사용:** Claude 앱에서 launcher 세션을 열고 "새 프로젝트 chatbot 만들어줘"라고 말합니다. Claude가 `new-project chatbot --start`를 실행합니다.

| 단계 | 하는 일 |
|---|---|
| 폴더와 템플릿 | `~/projects/chatbot` 생성, 템플릿 복사, `git init`, 첫 커밋 |
| `.env.dev` | `PROJECT_NAME`, **다른 프로젝트와 겹치지 않는** `APP_PORT`/`DB_PORT`(8101~, 15431~), 랜덤 DB 비밀번호 |
| `--start` | tmux 세션 `chatbot`에서 `claude remote-control` 실행. Claude 앱 세션 목록을 새로고침하면 새 세션이 보임 |

**`~/projects/CLAUDE.md` (런처 세션 규칙 예시)**

```markdown
# 프로젝트 런처
- 이 폴더는 프로젝트 생성/관리 전용. 여기서 코드를 작성하지 않는다.
- 새 프로젝트: `new-project <이름> --start` (이름: 소문자·숫자·하이픈)
- 템플릿 없이 빈 폴더: `new-project <이름> --no-template --start`
- 실행 중 세션 확인: `tmux ls` / 세션 종료는 사용자 확인 후에만
- 다른 프로젝트 폴더의 파일을 수정하거나 삭제하지 않는다.
```

런처 세션의 `.claude/settings.json`에서 `"allow": ["Bash(new-project:*)", "Bash(tmux ls:*)"]`를 허용하면, 확인 창 없이 바로 실행됩니다.

**참고**
- 새 폴더에서 처음 실행할 때 Claude Code가 "이 폴더를 신뢰하나요?" 같은 확인 화면을 띄우면, 앱 목록에 세션이 나타나지 않을 수 있습니다. 그럴 때는 SSH(Termius 등)로 `tmux attach -t chatbot`에 붙어 한 번 확인하세요. 설치한 Claude Code 버전에 따라 동작이 다를 수 있습니다.
- code-server를 쓴다면 터미널에서 `new-project chatbot`을 실행하는 것도 방법입니다. 폰의 SSH 앱에 이 명령을 **스니펫**으로 저장해 두면 한 번 탭으로 실행할 수 있습니다.
- GitHub 저장소는 Free 플랜으로 비공개로 만든 뒤, 스크립트가 출력하는 `git remote add …` 명령으로 연결합니다.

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
feature ──PR──▶ [test] ─머지─▶ main ─▶ [test] → [image-smoke]        (GitHub: 비밀값 없음)
                                                     ▲
운영 서버 deployer.sh (systemd timer, 1분)            │ API 로 성공 여부만 조회
  0. main 최신 SHA fetch → 운영 중 버전과 같으면 종료
  1. 실패 기록이 있는 SHA 면 종료 (재시도 안 함)
  2. 그 SHA 의 ci.yml(push) 성공 확인 ─────────────────┘   아니면 "CI 대기"
  3. DEPLOY_APPROVAL=manual 이면 approvals/<sha> 확인       아니면 "승인 대기" 알림
  4. 그 커밋의 deploy/ 파일로 서버 스크립트 갱신
  5. git archive <sha> | docker build  (local/<project>:<sha>)
  6. deploy.sh (flock, .deploy-state 에 단계 기록)
     1) DB 기동  2) 역할/권한 보장  3) 백업(600)  4) 로컬 이미지 확인
     5) migrate(migrator 계정)  6) 앱 교체  7) /health version == SHA
     → 실패: 이전 이미지로 자동 롤백, SHA 를 .deploy-failed 에 기록
```

**왜 같은 SHA의 CI 결과를 믿을 수 있나요?** 워크플로 정의 파일은 커밋 안에 들어 있습니다. 그래서 같은 SHA로 실행된 CI는 그 커밋(main)의 워크플로 정의 그대로 실행된 것입니다. 다른 브랜치에서 워크플로를 고쳐도 SHA가 달라지므로, 그 결과가 main 커밋의 결과로 섞이지 않습니다.

### 5-1. 실패 단계별 동작

| 실패 지점 | 운영 상태 | 자동 처리 |
|---|---|---|
| CI 미완료 또는 실패 | 변경 없음 | 대기 (알림 1회) |
| 서버 빌드 실패 | 변경 없음 | 실패 기록, 알림 |
| deploy.sh 1~4 (DB, 역할, 백업, 이미지) | 변경 없음 | 배포 중단 |
| 5 마이그레이션 | 앱은 이전 버전 (Alembic은 트랜잭션으로 보통 자동 취소) | 중단, 롤백 명령 안내 |
| 6 컨테이너 교체, 7 헬스체크 | 새 스키마 적용 상태 | **이전 이미지로 자동 롤백** |
| 배포 도중 재부팅 | `restart: unless-stopped`로 마지막 컨테이너가 다시 뜸 | 다음 실행 때 `.deploy-state` 미완료 경고 |

자동 롤백은 **앱만** 되돌립니다. 마이그레이션은 하위 호환되게 작성하세요(10장).

### 5-2. Compose 변수 우선순위 주의

Compose는 변수를 치환할 때 **셸 환경변수를 `--env-file`보다 우선**합니다. 그래서 `deploy/lib.sh`의 `compose()` 래퍼는 항상 `env -u IMAGE_NAME -u IMAGE_TAG -u APP_PORT -u PROJECT_NAME`로 이 변수들을 지운 뒤 호출합니다. 서버에서 직접 실행할 때도 같은 방식을 쓰세요.

```bash
env -u IMAGE_TAG -u IMAGE_NAME docker compose --env-file .image.env -f docker-compose.prod.yml ps
```

## 6. Claude Code 안전장치

| 층 | 장치 | 막는 것 |
|---|---|---|
| 1 | 운영 비밀값과 운영 SSH 키가 미니 PC에 **없음** | 운영 접근 자체 |
| 2 | 운영 DB 계정 분리 (app = DML만) | 앱 버그나 취약점으로 인한 DDL, 권한 상승 |
| 3 | **GitHub에 운영 비밀값 없음** (Pull 배포) | 브랜치 워크플로가 운영 키를 탈취하는 일 |
| 4 | `DEPLOY_APPROVAL=manual` (운영 서버에서 사람이 승인) | Claude가 main에 올린 커밋이 승인 없이 배포되는 일. Free 플랜에는 branch protection이 없으므로, 실사용자가 있는 서비스라면 manual 권장 |
| 5 | OS 계정 분리, rootless Docker | 호스트 장악 |
| 6 | `tests/conftest.py` | 테스트가 잘못된 DB에 붙는 사고 |
| 7 | `.claude/settings.json` | main/force push, `gh pr merge`, ssh/scp, `.env.prod` 읽기 차단. CI·배포·권한 파일 수정은 확인 요청 (실수 방지용) |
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
│   ├── workflows/ci.yml           # 테스트 + 이미지 smoke test (비밀값 없음)
│   └── dependabot.yml             # Actions/pip 업데이트 PR
├── .claude/settings.json          # Claude Code 권한 규칙
├── docker-compose.dev.yml         # 개발: 핫 리로드 + 개발/테스트 DB
├── deploy/                        # ← 운영 서버 PROD_APP_DIR 에 놓이는 파일
│   ├── deployer.sh                # Pull 배포기 (최초 1회 수동 설치, 이후 수동 갱신)
│   ├── git-askpass.sh             # 토큰을 인자에 노출하지 않는 git 인증
│   ├── .deployer.env.example      # 저장소, 승인 모드, 알림, 빌드 옵션
│   ├── systemd/                   # *.service / *.timer
│   ├── docker-compose.prod.yml    # app / migrate / db (배포 때 커밋에서 자동 갱신)
│   ├── deploy.sh  rollback.sh  lib.sh  db-roles.sql   (배포 때 자동 갱신)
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
| `ci.yml`의 test, image-smoke 단계 | 언어 런타임과 테스트 명령 |

---

## 8. 운영 서버 및 GitHub 설정

### 8-1. GitHub (Free, 비공개 저장소)

1. **Actions secrets에 운영 정보를 넣지 않습니다.** 이 구성에서는 secret이 하나도 필요 없습니다.
2. **운영 서버용 fine-grained PAT 발급**: Settings → Developer settings → Fine-grained tokens
   - Repository access는 **이 저장소 하나만** 선택합니다.
   - 권한은 **Contents: Read**, **Actions: Read**만 줍니다(Metadata: Read는 자동).
   - 만료일을 설정하고 갱신 일정을 캘린더에 적어 둡니다.
3. **Claude가 쓰는 git 자격 증명:** 미니 PC의 `claude-worker` 계정용 토큰도 fine-grained로 발급해 **이 저장소들만** 접근하게 합니다. Free 플랜에는 branch protection이 없어서 이 토큰으로 main에 push할 수 *있다*는 점을 기억하세요. 그래서 8-3의 manual 승인 모드가 중요합니다.
4. Settings → Actions → General → **Fork pull request workflows**: 비밀값은 원래 없지만, 기본값(포크 PR에 secrets 미전달)을 유지합니다.

### 8-2. 운영 서버 설치 (`setup-prodserver.sh`)

Ubuntu 24.04 LTS 서버에 키트를 올린 뒤(관리자 계정) 실행합니다.

```bash
cd vibe-coding-kit/templates
sudo ./setup-prodserver.sh --app myapp --repo your-name/your-repo \
     --approval manual --domain myapp.example.com --tailscale --firewall
```

| 단계 | 하는 일 |
|---|---|
| 기본 패키지, Docker | git, curl, jq, openssl, flock. Docker Engine 공식 저장소, Compose v2.17 이상 확인 |
| 배포 계정 | `deploy` (sudo 없음, 비밀번호 로그인 잠금, docker 그룹). 관리자는 `sudo -iu deploy`로 전환 |
| 앱 폴더 | `/srv/<app>` (700): `deployer.sh`, `lib.sh`, `git-askpass.sh`. 나머지 배포 파일은 첫 배포 때 커밋에서 자동 설치 |
| `.deployer.env` | 저장소, 워크플로, 승인 모드, 알림 주소 |
| **운영 비밀값** | `.env.db`, `.env.migrate`, `.env.app`을 **서버에서 직접 랜덤 비밀번호로 생성**합니다(600, 화면 출력 없음). DB와 계정 이름은 앱 이름에서 정합니다(`shop-api` → `shop_api_admin`, `shop_api_migrator`, `shop_api_app`) |
| GitHub 토큰 | 읽기 전용 PAT를 **화면에 보이지 않게** 입력받아 저장하고, Actions API와 git 읽기 권한을 실제로 확인합니다. 401이 나오면 삭제하고 다음 실행 때 다시 입력받습니다 |
| systemd | `<app>-deployer.service`/`.timer`를 설치합니다. 토큰 확인에 성공하면 타이머 시작 |
| `--domain` | Caddy 설치, `/etc/caddy/sites/<app>.caddy` 생성 (HTTPS 인증서 자동) |
| `--tailscale`, `--firewall` | Tailscale 로그인, ufw (SSH, tailscale0, 도메인이 있으면 80/443만 허용) |

여러 번 실행해도 안전합니다. **비밀값, `.deployer.env`, 토큰은 이미 있으면 덮어쓰지 않습니다.** 비밀값 파일이 3개 중 일부만 있으면 비밀번호가 서로 어긋나는 것을 막기 위해 설치를 중단합니다. 한 서버에 앱을 여러 개 올릴 때는 `--app`과 `--port`를 다르게 주고 다시 실행하세요.

**설치 후 꼭 할 일**
- `/srv/<app>/.env.*` 3개를 비밀번호 관리자 같은 안전한 곳에 백업하세요. 잃어버리면 백업 복원 후 DB에 접속할 수 없습니다.
- 앱에 필요한 다른 운영 설정(외부 API 키 등)은 `.env.app`에 직접 추가하세요.
- `backups/` 폴더는 외부에도 주기적으로 복사하고, PAT 만료일을 캘린더에 등록하세요.

<details><summary>수동 설치 (스크립트를 쓰지 않을 때)</summary>

```bash
sudo useradd -m -s /bin/bash deploy && sudo usermod -aG docker deploy
sudo install -d -o deploy -g deploy -m 700 /srv/myapp
# deploy/deployer.sh, lib.sh, git-askpass.sh, .deployer.env.example 을 /srv/myapp 로 복사
sudo -iu deploy; cd /srv/myapp
cp .deployer.env.example .deployer.env && vi .deployer.env
(umask 077; cat > .github-token)             # 토큰 붙여 넣고 Ctrl-D
(umask 077; vi .env.db .env.migrate .env.app)   # deploy/.env.prod.example 참고
./deployer.sh status; exit
sudo cp deploy/systemd/myapp-deployer.* /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable --now myapp-deployer.timer
```
</details>

필요한 네트워크: 아웃바운드로 github.com, api.github.com, Docker Hub, PyPI(서버에서 빌드하기 때문). **인바운드는 GitHub에 열 필요가 없습니다.**

### 8-3. 배포 승인 모드 (`.deployer.env`의 `DEPLOY_APPROVAL`)

| 모드 | 동작 | 추천 |
|---|---|---|
| `auto` | main에 새 커밋이 올라오고 CI가 성공하면 1분 안에 자동 배포 | 개인 사이드 프로젝트 |
| `manual` | CI 성공 후 "승인 대기" 알림 → 폰 SSH 앱(Tailscale)에서 `./deployer.sh approve latest` | **실사용자가 있는 서비스** |

- **알림:** `NOTIFY_URL`에 ntfy 토픽 같은 주소를 넣으면 CI 대기, 승인 대기, 배포 성공·실패를 폰으로 받을 수 있습니다. 공용 ntfy.sh를 쓴다면 토픽 이름을 길고 추측하기 어렵게 정하세요. 알림 내용에는 비밀값이 들어가지 않습니다.
- **Tailscale ACL:** 미니 PC(Claude)에서 운영 서버 SSH로 접속할 수 없게 막아 두세요. 그래야 manual 승인을 Claude가 대신할 수 없습니다.
- 플랜을 Pro 이상으로 올리면 branch protection을 쓸 수 있습니다. 다만 Claude가 본인 계정 토큰을 쓰면 PR을 직접 머지할 수도 있으므로, manual 승인 관문은 그대로 유용합니다.

### 8-4. CI 실행 환경 선택 (GitHub 기본 러너 / 자체 러너 / GitLab·Gitea)

**결론: GitHub.com + GitHub 기본 러너(`ubuntu-latest`)로 시작하세요.** 자체 러너는 꼭 필요한 이유가 생겼을 때만 추가합니다.

| 구분 | GitHub.com Free + 기본 러너 (현재 구성) | GitHub.com Free + 자체 러너 | GitLab Self-Managed Free | Gitea / Forgejo + 자체 러너 |
|---|---|---|---|---|
| 서버 설치 | 불필요 | 러너만 설치 | GitLab 서버 + Runner 직접 운영 | Gitea 서버 + act_runner 직접 운영 |
| CI 실행 시간 | 비공개 저장소 월 2,000분 | 분 단위 차감 없음* | 내 서버 자원 한도 | 내 서버 자원 한도 |
| 사용자 수 | 제한 없음 | 제한 없음 | 제한 없음 | 제한 없음 |
| 주요 제약 | 비공개 저장소에서 Environment·branch protection 불가 (Pro 이상 필요) | 위와 같음. job 최대 5일, 대기열 24시간 | 승인 규칙, Merge Train 등 고급 기능은 유료. RAM 4~8GB 이상 | Actions 문법은 대부분 호환. 배포 승인(environment 보호) 없음 |
| 운영 부담 | 없음 | 러너 관리 | 높음 (백업, 업그레이드, 외부 접속) | 중간 |

\* GitHub는 2025년 12월 비공개 저장소 자체 러너에 분당 $0.002를 부과한다고 발표했다가 연기했습니다. 철회가 아니라 연기이므로, 도입 전에 GitHub 결제 문서에서 현재 상태를 확인하세요.

**사용량 추정 (이 템플릿 기준, 추정치)**
- PR 1건당 테스트 약 2분
- main push 1건당 테스트와 이미지 smoke test 약 5분

이 기준이면 월 2,000분으로 PR과 머지를 합쳐 월 200건 이상 처리할 수 있습니다. Pull 배포에서는 배포가 운영 서버에서 이루어지므로 GitHub 실행 시간을 쓰지 않습니다.

**자체 러너를 붙인다면 보안 원칙을 지키세요**

| 설치 위치 | 판단 | 이유 |
|---|---|---|
| Claude와 같은 계정의 미니 PC | ❌ | Claude 계정이 docker 그룹이면 러너의 작업 디렉터리와 컨테이너에 접근할 수 있습니다. |
| 운영 서버 | ❌ | 개인 계정 저장소에서는 러너를 쓸 워크플로를 제한할 수 없습니다. 아무 브랜치에서나 워크플로를 고쳐 push하면 운영 서버에서 그 코드가 실행됩니다. |
| **공개 저장소**에 연결 | ❌ | 외부인의 PR 코드가 내 장비에서 실행될 수 있습니다. |
| 미니 PC의 별도 VM 또는 별도 장비, 일회성(`--ephemeral`) 러너, 비공개 저장소 전용 | ✅ 조건부 | test job만 옮기고, 비밀값은 여전히 두지 않습니다. |

자체 러너가 정말 필요한 경우는 **사내망에 있는 개발 DB로 통합 테스트를 돌려야 할 때**입니다. 그때는 `test` job만 `runs-on: [self-hosted, intranet]`으로 옮기세요.

**GitLab이나 Gitea로 옮기는 것에 대해:** 지금은 추천하지 않습니다.
- 미니 PC에 Git 서버를 함께 두면, Claude가 docker 권한으로 Git 서버 자체를 건드릴 수 있습니다. 설치한다면 별도 장비에 두세요.
- claude.ai/code 클라우드 세션의 GitHub 연동을 쓸 수 없습니다.
- Gitea로 옮길 경우, 이 템플릿의 `ci.yml`은 대부분 동작하지만 `cache type=gha` 같은 빌드 캐시 설정과 `deployer.sh`의 CI 확인 API(`/actions/workflows/.../runs`)는 Gitea API에 맞게 수정해야 합니다.

### 8-5. 리버스 프록시 예시 (Caddy)

```caddyfile
myapp.example.com {
    reverse_proxy 127.0.0.1:8000
}
```

uvicorn은 `--proxy-headers --forwarded-allow-ips "*"`로 실행됩니다. 그래서 실제 클라이언트 IP와 https 스킴이 앱에 전달됩니다(0-B 참고).

---

## 9. 장애 대응과 롤백

| 상황 | 동작 |
|---|---|
| 배포 직후 교체나 헬스체크 실패 | `deploy.sh`가 **이전 이미지로 자동 복구** (DB는 그대로). deployer는 그 SHA를 재시도하지 않음 |
| 배포 후 기능 문제 (스키마는 정상) | `./rollback.sh <이전_SHA>` |
| 스키마나 데이터까지 되돌려야 함 | `./rollback.sh <이전_SHA> backups/db_….sql.gz` |

```bash
cd /srv/myapp
./deployer.sh status                        # 운영 버전 / main 최신 / CI / 승인 / 일시정지
cat .deploy-state                           # 마지막 배포 단계
ls -lt backups/                             # db_<시각>_from-<이전>_to-<새>.sql.gz
./rollback.sh 1a2b3c4…                      # 앱만
./rollback.sh 1a2b3c4… backups/db_…_from-1a2b3c4_to-9f8e7d6.sql.gz    # 앱 + DB
./deployer.sh resume                        # 수정 커밋이 main 에 올라간 뒤 자동 배포 재개
```

- `rollback.sh`는 실행할 때 **자동 배포를 일시정지**합니다. 그러지 않으면 deployer가 1분 안에 main(문제가 된 커밋)을 다시 배포합니다.
- 롤백할 이미지가 서버에서 이미 정리됐다면 `rollback.sh`가 그 커밋을 다시 빌드합니다(`deployer.sh build`).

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
3. **서버 빌드의 재현성:** 운영 서버는 CI와 같은 Dockerfile로 빌드하지만, 베이스 이미지(`python:3.12-slim`)나 pip 패키지가 그 사이에 바뀔 수 있습니다. 재현성이 중요하면 베이스 이미지를 digest로 고정하고 lock 파일을 쓰세요(7번).
4. **외부 백업:** `backups/`는 운영 서버 디스크에만 있습니다. 서버를 통째로 잃는 경우에 대비해 S3, NAS 등으로 주기적으로 복사하고, **정기적으로 실제 복원 훈련**을 하세요.
5. **회사 정책:** 사내 소스와 데이터가 Anthropic으로 전송됩니다. 계정 유형(개인/Team/Enterprise)을 보안 담당자와 확인하세요.
6. **deny 규칙의 한계:** `.claude/settings.json`은 명령어 접두사 기준 매칭이라 우회할 수 있습니다. 실제 방어는 6장의 1~5층이 담당합니다.
7. **의존성:** `requirements.txt`는 마이너 버전까지만 고정되어 있습니다. 재현성이 중요하면 `pip-tools`나 `uv`로 lock 파일을 쓰세요.

---

## 11. 구축 및 개선 체크리스트

**템플릿에 반영 완료 (v1.1 → v1.2)**
- [x] Compose 변수 우선순위 롤백 버그 수정 + 이미지 검증
- [x] 운영 DB 계정 3개 분리, 비밀값 파일 분리, 단일 트랜잭션 복원과 시험 복원
- [x] 단계별 실패 처리, `.deploy-state`, flock, umask 077, 백업과 이미지 보존 정책
- [x] Dev/Test DB 분리, 테스트 가드, 이미지 smoke test, Alembic head 검사
- [x] **Free 플랜 비공개 저장소용 Pull 배포**: GitHub에 비밀값 없음, CI 성공 확인, manual 승인, 일시정지·재개, 알림
- [x] 첫 배포가 실패로 보고되던 정리 단계 버그 수정
- [x] `new-project.sh`: 폰에서 새 프로젝트 생성 + Remote Control 세션 시작

**1단계: 환경 구축 (직접 수행)**
- [ ] 미니 PC: Ubuntu 24.04 → `sudo ./setup-minipc.sh` → Claude·gh 로그인 → `claude-launcher` 활성화
- [ ] BIOS 자동 부팅, UPS
- [ ] 첫 프로젝트 생성 → `make dev-up`, `make test` 통과 → `CLAUDE.md` 작성 → GitHub 비공개 저장소 연결
- [ ] 운영 서버: `sudo ./setup-prodserver.sh --app … --repo …` → 비밀값 파일 백업
- [ ] Tailscale ACL: 미니 PC에서 운영 서버로 접속 차단
- [ ] 승인 모드 결정 (`auto` / `manual`), 알림(`NOTIFY_URL`) 설정
- [ ] 도메인 DNS (`--domain`이면 Caddy가 HTTPS 자동 처리)
- [ ] 첫 배포 → 일부러 실패시켜 자동 롤백 확인 → `rollback.sh`로 DB 복원 리허설 → `resume`
- [ ] Actions를 커밋 SHA로 고정, PAT 만료 일정 등록

**P1: 검증 강화 (로드맵)**
- [ ] Staging 서버 (같은 deployer를 `DEPLOY_APPROVAL=auto`로 두고, 운영은 `manual`로)
- [ ] Playwright UI 테스트, 배포 후 smoke test
- [ ] 백업 외부 복사 자동화 + 주기적 복원 테스트, PITR 검토
- [ ] 사내 개발 DB, Kafka, Qdrant 연동 설정 (4-4)
- [ ] 베이스 이미지 digest 고정, 의존성 lock 파일, 취약점 검사 (Trivy 등)

**P2: 원격 개발 편의성**
- [ ] code-server, CloudBeaver (개발 DB 전용)
- [ ] 개발 서버 리버스 프록시와 프로젝트별 도메인
- [ ] Git worktree 병렬 개발 (3-6)
- [ ] systemd로 런처 세션과 개발 컨테이너 자동 복구
- [ ] 통합 AI 개발 관리 포털 (환경이 안정된 뒤)

---

## 12. 부록: 템플릿 전체 소스

> 아래 내용은 저장소의 `templates/fastapi-docker-deploy/`와 같습니다.

### `setup-minipc.sh (templates/ 바로 아래)`

````bash
#!/usr/bin/env bash
# 미니 PC 개발 서버 설치 스크립트 (Ubuntu 24.04 LTS)
#
#   sudo ./setup-minipc.sh [옵션]
#
# 하는 일 (여러 번 실행해도 안전: 이미 된 단계는 건너뜀)
#   1) 기본 패키지          git make curl tmux jq iproute2 unattended-upgrades ...
#   2) Docker Engine       공식 apt 저장소 (compose/buildx/rootless 포함)
#   3) Claude 실행 계정     기본 claude-worker (sudo 없음)
#   4) 계정의 Docker 권한   rootless(기본) 또는 docker 그룹
#   5) Tailscale           설치 + 로그인 (tailscale up --ssh)
#   6) Claude Code         실행 계정에 설치 (로그인은 설치 후 직접)
#   7) GitHub CLI (gh)     공식 apt 저장소
#   8) 키트 설치            ~/templates, ~/bin/new-project, ~/projects 런처(CLAUDE.md·권한), systemd user 서비스
#   9) (선택) 방화벽        --firewall: 들어오는 연결은 Tailscale + SSH 만 허용
#
# 옵션
#   --user <이름>            Claude 실행 계정 (기본: claude-worker)
#   --docker-mode <모드>     rootless (기본, 권장) | group (docker 그룹 = 사실상 root 권한)
#   --firewall               ufw 활성화 (tailscale0 + OpenSSH 만 허용)
#   --skip <단계,...>        건너뛸 단계: base,docker,user,docker-access,tailscale,claude,gh,kit,updates
#   -y, --yes                확인 질문 없이 진행
#   -h, --help
#
# 환경변수
#   TS_AUTHKEY   있으면 Tailscale 을 auth key 로 비대화식 로그인
set -euo pipefail

KIT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORKER="claude-worker"
DOCKER_MODE="rootless"
FIREWALL=0
ASSUME_YES=0
SKIP=","

usage() { sed -n '2,29p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }
while [[ $# -gt 0 ]]; do
  case "$1" in
    --user) WORKER="${2:?}"; shift ;;
    --docker-mode) DOCKER_MODE="${2:?}"; shift ;;
    --firewall) FIREWALL=1 ;;
    --skip) SKIP=",${2:?},"; shift ;;
    -y|--yes) ASSUME_YES=1 ;;
    -h|--help) usage 0 ;;
    *) echo "알 수 없는 옵션: $1" >&2; usage 1 ;;
  esac
  shift
done

# ── 출력 도우미 ───────────────────────────────────────────────────────────
STEP=0
step()  { STEP=$((STEP + 1)); printf '\n\033[1;34m[%d] %s\033[0m\n' "$STEP" "$*"; }
info()  { printf '    %s\n' "$*"; }
ok()    { printf '    \033[32m✔\033[0m %s\n' "$*"; }
warn()  { printf '    \033[33m⚠\033[0m %s\n' "$*"; WARNINGS+=("$*"); }
die()   { printf '\n\033[31m✘ %s\033[0m\n' "$*" >&2; exit 1; }
skipped() { [[ "$SKIP" == *",$1,"* ]]; }
WARNINGS=()
NEXT_STEPS=()

has_systemd() { [[ -d /run/systemd/system ]]; }
apt_install() { DEBIAN_FRONTEND=noninteractive apt-get install -y -q "$@" >/dev/null; }

# ── 0. 사전 확인 ──────────────────────────────────────────────────────────
[[ $EUID -eq 0 ]] || die "sudo 로 실행하세요: sudo $0 $*"
[[ "$WORKER" =~ ^[a-z_][a-z0-9_-]{0,30}$ ]] || die "계정 이름이 올바르지 않습니다: $WORKER"
[[ "$DOCKER_MODE" == rootless || "$DOCKER_MODE" == group ]] || die "--docker-mode 는 rootless 또는 group"
. /etc/os-release
[[ "${ID:-}" == ubuntu ]] || die "Ubuntu 전용입니다 (현재: ${PRETTY_NAME:-unknown})"
[[ "${VERSION_ID:-}" == 24.04 ]] || warn "Ubuntu 24.04 기준으로 만들었습니다 (현재 ${VERSION_ID:-?}). 계속은 진행합니다."
[[ -d "$KIT_DIR/fastapi-docker-deploy" && -f "$KIT_DIR/new-project.sh" ]] \
  || die "키트 파일이 없습니다. 압축을 푼 폴더 안에서 실행하세요 ($KIT_DIR)"
has_systemd || warn "systemd 가 없는 환경입니다. 서비스 시작/등록 단계는 건너뜁니다."

cat <<EOF

미니 PC 개발 서버 설치
  Claude 실행 계정 : $WORKER
  Docker 권한      : $DOCKER_MODE
  방화벽           : $([[ $FIREWALL -eq 1 ]] && echo "켬 (tailscale0 + OpenSSH)" || echo "변경 안 함")
  건너뛸 단계      : ${SKIP//,/ }
EOF
if [[ $ASSUME_YES -eq 0 ]]; then
  read -r -p "진행할까요? [y/N] " ans
  [[ "$ans" == [yY]* ]] || die "취소했습니다"
fi

ARCH="$(dpkg --print-architecture)"
CODENAME="${UBUNTU_CODENAME:-$VERSION_CODENAME}"

# ── 1. 기본 패키지 ────────────────────────────────────────────────────────
if ! skipped base; then
  step "기본 패키지"
  apt-get update -q >/dev/null
  apt_install sudo ca-certificates curl gnupg git make tmux jq iproute2 util-linux \
              uidmap dbus-user-session unattended-upgrades
  ok "설치 완료"
fi

# ── 2. Docker Engine ──────────────────────────────────────────────────────
if ! skipped docker; then
  step "Docker Engine (공식 apt 저장소)"
  if command -v docker >/dev/null && docker compose version >/dev/null 2>&1 \
     && dpkg -s docker-ce-rootless-extras >/dev/null 2>&1; then
    ok "이미 설치됨: $(docker --version)"
  else
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
    chmod a+r /etc/apt/keyrings/docker.asc
    echo "deb [arch=$ARCH signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $CODENAME stable" \
      > /etc/apt/sources.list.d/docker.list
    apt-get update -q >/dev/null
    apt_install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin docker-ce-rootless-extras
    ok "설치 완료: $(docker --version)"
  fi
  if has_systemd; then systemctl enable --now docker >/dev/null 2>&1 && ok "docker 서비스 활성화"; fi
fi

# ── 3. Claude 실행 계정 ───────────────────────────────────────────────────
if ! skipped user; then
  step "Claude 실행 계정: $WORKER"
  if id "$WORKER" >/dev/null 2>&1; then
    ok "이미 있음"
  else
    useradd -m -s /bin/bash "$WORKER"
    ok "생성 완료 (sudo 권한 없음)"
    NEXT_STEPS+=("비밀번호 설정(로컬 로그인용, 선택): sudo passwd $WORKER")
  fi
  if id -nG "$WORKER" | tr ' ' '\n' | grep -qxE 'sudo|admin|wheel'; then
    warn "$WORKER 가 sudo 그룹에 속해 있습니다. Claude 실행 계정에서는 제거를 권장: sudo deluser $WORKER sudo"
  fi
fi
id "$WORKER" >/dev/null 2>&1 || die "$WORKER 계정이 없습니다 (user 단계를 건너뛰지 마세요)"
W_UID="$(id -u "$WORKER")"
W_HOME="$(getent passwd "$WORKER" | cut -d: -f6)"

# 실행 계정으로 명령 실행 (systemd user 세션 환경 포함)
as_worker() {
  sudo -u "$WORKER" -H env XDG_RUNTIME_DIR="/run/user/$W_UID" \
    DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$W_UID/bus" \
    PATH="$W_HOME/.local/bin:$W_HOME/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
    bash -c "$1"
}
append_once() {  # $1=파일 $2=줄
  grep -qxF "$2" "$1" 2>/dev/null || echo "$2" >> "$1"
}

# ── 4. Docker 권한 ────────────────────────────────────────────────────────
if ! skipped docker-access; then
  step "$WORKER 의 Docker 권한: $DOCKER_MODE"
  if [[ "$DOCKER_MODE" == group ]]; then
    getent group docker >/dev/null || die "docker 그룹이 없습니다. Docker 설치 단계(docker)를 먼저 실행하세요"
    usermod -aG docker "$WORKER"
    ok "docker 그룹에 추가"
    warn "docker 그룹은 사실상 root 권한입니다. 이 PC 에 운영 비밀값·운영 SSH 키를 두지 마세요."
  else
    if id -nG "$WORKER" | tr ' ' '\n' | grep -qx docker; then
      warn "$WORKER 가 docker 그룹에 있습니다. rootless 를 쓰려면 제거 권장: sudo gpasswd -d $WORKER docker"
    fi
    grep -q "^$WORKER:" /etc/subuid || usermod --add-subuids 100000-165535 "$WORKER"
    grep -q "^$WORKER:" /etc/subgid || usermod --add-subgids 100000-165535 "$WORKER"
    # Ubuntu 24.04 는 비특권 user namespace 를 AppArmor 로 제한 → rootlesskit 허용 프로필 필요
    if [[ -f /proc/sys/kernel/apparmor_restrict_unprivileged_userns ]] \
       && [[ "$(cat /proc/sys/kernel/apparmor_restrict_unprivileged_userns)" == 1 ]] \
       && [[ ! -f /etc/apparmor.d/usr.bin.rootlesskit ]]; then
      cat > /etc/apparmor.d/usr.bin.rootlesskit <<'APP'
# Docker rootless 모드용 (Docker 공식 문서의 Ubuntu 24.04 안내)
abi <abi/4.0>,
include <tunables/global>

/usr/bin/rootlesskit flags=(unconfined) {
  userns,

  include if exists <local/usr.bin.rootlesskit>
}
APP
      has_systemd && systemctl restart apparmor.service
      ok "AppArmor: rootlesskit 프로필 추가"
    fi
    if has_systemd; then
      command -v dockerd-rootless-setuptool.sh >/dev/null \
        || die "dockerd-rootless-setuptool.sh 가 없습니다. Docker 설치 단계(docker)를 먼저 실행하세요"
      loginctl enable-linger "$WORKER"
      systemctl start "user@$W_UID.service"
      if as_worker "systemctl --user is-active --quiet docker" 2>/dev/null; then
        ok "rootless Docker 이미 실행 중"
      else
        as_worker "dockerd-rootless-setuptool.sh install" >/dev/null
        as_worker "systemctl --user enable --now docker" >/dev/null 2>&1
        ok "rootless Docker 설치·실행 (부팅 시 자동 시작: linger)"
      fi
    else
      warn "systemd 없음: rootless Docker 설정을 건너뜀"
    fi
    DOCKER_HOST_LINE="export DOCKER_HOST=unix:///run/user/$W_UID/docker.sock"
    append_once "$W_HOME/.bashrc" "$DOCKER_HOST_LINE"
    install -d -o "$WORKER" -g "$WORKER" -m 700 "$W_HOME/.config"
    echo "DOCKER_HOST=unix:///run/user/$W_UID/docker.sock" > "$W_HOME/.config/claude-launcher.env"
    chown "$WORKER:" "$W_HOME/.config/claude-launcher.env"
    ok "DOCKER_HOST 설정 (~/.bashrc, 런처 서비스)"
  fi
fi

# ── 5. Tailscale ──────────────────────────────────────────────────────────
if ! skipped tailscale; then
  step "Tailscale"
  if command -v tailscale >/dev/null; then
    ok "이미 설치됨"
  else
    curl -fsSL https://tailscale.com/install.sh | sh >/dev/null
    ok "설치 완료"
  fi
  if tailscale status >/dev/null 2>&1; then
    ok "로그인됨: $(tailscale ip -4 2>/dev/null | head -1)"
  elif has_systemd; then
    if [[ -n "${TS_AUTHKEY:-}" ]]; then
      tailscale up --ssh --auth-key "$TS_AUTHKEY" && ok "로그인 완료 (auth key)"
    elif [[ $ASSUME_YES -eq 0 ]]; then
      info "아래에 나오는 URL 을 폰/PC 브라우저에서 열어 로그인하세요"
      tailscale up --ssh && ok "로그인 완료: $(tailscale ip -4 | head -1)"
    else
      NEXT_STEPS+=("Tailscale 로그인: sudo tailscale up --ssh")
    fi
  fi
fi

# ── 6. Claude Code ────────────────────────────────────────────────────────
if ! skipped claude; then
  step "Claude Code ($WORKER 계정)"
  if [[ -x "$W_HOME/.local/bin/claude" ]]; then
    ok "이미 설치됨"
  else
    as_worker "curl -fsSL https://claude.ai/install.sh | bash" >/dev/null
    [[ -x "$W_HOME/.local/bin/claude" ]] && ok "설치 완료" || warn "설치 확인 실패: $W_HOME/.local/bin/claude 없음"
  fi
  NEXT_STEPS+=("Claude 로그인 (MFA 권장): sudo -iu $WORKER  →  claude  (로그인 후 /exit)")
fi

# ── 7. GitHub CLI ─────────────────────────────────────────────────────────
if ! skipped gh; then
  step "GitHub CLI (gh)"
  if command -v gh >/dev/null; then
    ok "이미 설치됨: $(gh --version | head -1)"
  else
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg -o /etc/apt/keyrings/githubcli-archive-keyring.gpg
    chmod a+r /etc/apt/keyrings/githubcli-archive-keyring.gpg
    echo "deb [arch=$ARCH signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
      > /etc/apt/sources.list.d/github-cli.list
    apt-get update -q >/dev/null
    apt_install gh
    ok "설치 완료"
  fi
  NEXT_STEPS+=("GitHub 인증: sudo -iu $WORKER → gh auth login (fine-grained PAT, 필요한 저장소만) → gh auth setup-git")
fi

# ── 8. 키트 설치 ──────────────────────────────────────────────────────────
if ! skipped kit; then
  step "키트 설치 (~$WORKER/templates, bin, projects)"
  install -d -o "$WORKER" -g "$WORKER" "$W_HOME/bin" "$W_HOME/templates" "$W_HOME/projects" \
    "$W_HOME/projects/.claude" "$W_HOME/.config" "$W_HOME/.config/systemd" "$W_HOME/.config/systemd/user"

  T="$W_HOME/templates/fastapi-docker-deploy"
  if [[ -d "$T" ]]; then
    BAK="$T.bak-$(date +%Y%m%d%H%M%S)"
    mv "$T" "$BAK"; info "기존 템플릿 백업: $BAK"
  fi
  cp -r "$KIT_DIR/fastapi-docker-deploy" "$T"
  [[ -f "$KIT_DIR/VIBE-CODING-DEV-ENV-GUIDE.md" ]] && cp "$KIT_DIR/VIBE-CODING-DEV-ENV-GUIDE.md" "$W_HOME/templates/"
  install -m 755 "$KIT_DIR/new-project.sh" "$W_HOME/bin/new-project"
  ok "템플릿 + new-project"

  # 런처 파일은 사용자가 수정했을 수 있으므로 없을 때만 생성
  [[ -f "$W_HOME/projects/CLAUDE.md" ]] || cp "$KIT_DIR/minipc/launcher-CLAUDE.md" "$W_HOME/projects/CLAUDE.md"
  [[ -f "$W_HOME/projects/.claude/settings.json" ]] || cp "$KIT_DIR/minipc/launcher-settings.json" "$W_HOME/projects/.claude/settings.json"
  cp "$KIT_DIR/minipc/claude-launcher.service" "$W_HOME/.config/systemd/user/claude-launcher.service"
  append_once "$W_HOME/.bashrc" 'export PATH="$HOME/.local/bin:$HOME/bin:$PATH"'
  chown -R "$WORKER:" "$W_HOME/bin" "$W_HOME/templates" "$W_HOME/projects" "$W_HOME/.config"
  ok "런처: ~/projects/CLAUDE.md, ~/projects/.claude/settings.json, systemd user 서비스"
  if has_systemd; then
    as_worker "systemctl --user daemon-reload" 2>/dev/null || true
  fi
  NEXT_STEPS+=("런처 세션 시작(로그인 후): sudo -iu $WORKER  →  systemctl --user enable --now claude-launcher")
  NEXT_STEPS+=("폰: Claude 앱 → Code → 'launcher' 세션 → \"새 프로젝트 chatbot 만들어줘\"")
fi

# ── 9. 자동 보안 업데이트 ────────────────────────────────────────────────
if ! skipped updates; then
  step "자동 보안 업데이트"
  cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
  ok "unattended-upgrades 활성화"
fi

# ── 10. 방화벽 (선택) ─────────────────────────────────────────────────────
if [[ $FIREWALL -eq 1 ]]; then
  step "방화벽 (ufw)"
  apt_install ufw
  ufw allow OpenSSH >/dev/null          # 같은 LAN 에서 SSH 로 접속하는 경우를 위해 유지
  ufw allow in on tailscale0 >/dev/null
  ufw default deny incoming >/dev/null
  ufw default allow outgoing >/dev/null
  ufw --force enable >/dev/null
  ok "들어오는 연결: tailscale0 + OpenSSH 만 허용"
  info "참고: Docker 가 공개한 포트는 ufw 규칙을 우회할 수 있습니다. 템플릿은 127.0.0.1 / Tailscale IP 에만 바인딩합니다."
fi

# ── 요약 ──────────────────────────────────────────────────────────────────
printf '\n\033[1;32m설치가 끝났습니다.\033[0m\n'
if [[ ${#WARNINGS[@]} -gt 0 ]]; then
  printf '\n\033[33m확인할 점\033[0m\n'; for w in "${WARNINGS[@]}"; do printf '  - %s\n' "$w"; done
fi
printf '\n남은 단계 (순서대로)\n'
i=1; for s in "${NEXT_STEPS[@]}"; do printf '  %d. %s\n' "$i" "$s"; i=$((i + 1)); done
cat <<EOF

BIOS 에서 직접: 정전 후 자동 부팅(AC Power Recovery = On), 가능하면 UPS 연결
가이드: $W_HOME/templates/VIBE-CODING-DEV-ENV-GUIDE.md (3장)
EOF
````

### `setup-prodserver.sh (templates/ 바로 아래)`

````bash
#!/usr/bin/env bash
# 운영 서버 설치 스크립트 (Ubuntu 24.04 LTS) — Pull 배포 (GitHub Free + 비공개 저장소)
#
#   sudo ./setup-prodserver.sh --app myapp --repo owner/repo [옵션]
#
# 하는 일 (여러 번 실행해도 안전: 이미 있는 비밀값·설정·토큰은 덮어쓰지 않음)
#   1) 기본 패키지        git curl jq openssl util-linux(flock) unattended-upgrades
#   2) Docker Engine     공식 apt 저장소 (compose v2.17+ 확인)
#   3) 배포 계정          기본 deploy (sudo 없음, docker 그룹 = 이 서버에서만 배포 권한)
#   4) 앱 폴더            /srv/<app> (700): deployer.sh, lib.sh, git-askpass.sh
#   5) .deployer.env     저장소, CI 워크플로, 승인 모드, 알림
#   6) 운영 비밀값        .env.db / .env.migrate / .env.app 을 이 서버에서 랜덤 비밀번호로 생성 (600)
#                        → 값은 화면에 출력하지 않고, Git·개발 서버·Claude 어디에도 없음
#   7) GitHub 토큰        읽기 전용 fine-grained PAT 를 화면에 보이지 않게 입력받아 .github-token (600)
#                        → git 읽기 + Actions API 권한을 실제로 확인
#   8) systemd           <app>-deployer.service / .timer (1분마다 main 확인)
#   9) (선택) Caddy      --domain 이 있으면 HTTPS 리버스 프록시 (인증서 자동)
#  10) (선택) Tailscale  --tailscale
#  11) (선택) 방화벽      --firewall: SSH, tailscale0, (도메인 있으면) 80/443 만 허용
#  12) 자동 보안 업데이트
#
# 필수
#   --app <이름>            프로젝트 이름 = PROJECT_NAME (소문자·숫자·하이픈). 서비스/DB 이름에 사용
#   --repo <owner/repo>     GitHub 저장소
# 옵션
#   --dir <경로>            앱 폴더 (기본 /srv/<app>)
#   --port <포트>           앱이 127.0.0.1 에 열 포트 (기본 8000, 한 서버에 여러 앱이면 다르게)
#   --approval <모드>       auto (기본) | manual (사람이 ./deployer.sh approve 해야 배포)
#   --domain <도메인>       Caddy 로 https://<도메인> → 127.0.0.1:<port>
#   --notify <URL>          배포 알림 주소 (ntfy 토픽 URL 등)
#   --user <계정>           배포 계정 (기본 deploy)
#   --workflow <파일>       CI 워크플로 파일 (기본 ci.yml)
#   --tailscale             Tailscale 설치 + 로그인 (TS_AUTHKEY 환경변수 있으면 비대화식)
#   --firewall              ufw 활성화
#   --no-start              타이머를 켜지 않음 (설치만)
#   --update-deployer       이미 설치된 deployer.sh / lib.sh / git-askpass.sh 를 키트 버전으로 교체
#   --skip <단계,...>       base,docker,updates
#   -y, --yes               확인 질문 없이 진행 (토큰은 GITHUB_TOKEN_FILE 로 전달하거나 나중에 등록)
#   -h, --help
#
# 환경변수
#   GITHUB_TOKEN_FILE   토큰이 든 파일 경로 (비대화식 설치용. 복사 후 원본은 직접 삭제하세요)
#   TS_AUTHKEY          Tailscale auth key
set -euo pipefail

KIT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEPLOY_SRC="$KIT_DIR/fastapi-docker-deploy/deploy"
APP="" REPO="" DIR="" PORT=8000 APPROVAL=auto DOMAIN="" NOTIFY="" DUSER=deploy WORKFLOW=ci.yml
TAILSCALE=0 FIREWALL=0 START=1 UPDATE_DEPLOYER=0 ASSUME_YES=0 SKIP=","
GITHUB_API="${GITHUB_API:-https://api.github.com}"          # 테스트/GHE 용으로만 변경
GIT_REMOTE_URL="${GIT_REMOTE_URL:-}"

usage() { sed -n '2,46p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }
while [[ $# -gt 0 ]]; do
  case "$1" in
    --app) APP="${2:?}"; shift ;;
    --repo) REPO="${2:?}"; shift ;;
    --dir) DIR="${2:?}"; shift ;;
    --port) PORT="${2:?}"; shift ;;
    --approval) APPROVAL="${2:?}"; shift ;;
    --domain) DOMAIN="${2:?}"; shift ;;
    --notify) NOTIFY="${2:?}"; shift ;;
    --user) DUSER="${2:?}"; shift ;;
    --workflow) WORKFLOW="${2:?}"; shift ;;
    --tailscale) TAILSCALE=1 ;;
    --firewall) FIREWALL=1 ;;
    --no-start) START=0 ;;
    --update-deployer) UPDATE_DEPLOYER=1 ;;
    --skip) SKIP=",${2:?},"; shift ;;
    -y|--yes) ASSUME_YES=1 ;;
    -h|--help) usage 0 ;;
    *) echo "알 수 없는 옵션: $1" >&2; usage 1 ;;
  esac
  shift
done

STEP=0; WARNINGS=(); NEXT_STEPS=()
step()  { STEP=$((STEP + 1)); printf '\n\033[1;34m[%d] %s\033[0m\n' "$STEP" "$*"; }
info()  { printf '    %s\n' "$*"; }
ok()    { printf '    \033[32m✔\033[0m %s\n' "$*"; }
warn()  { printf '    \033[33m⚠\033[0m %s\n' "$*"; WARNINGS+=("$*"); }
die()   { printf '\n\033[31m✘ %s\033[0m\n' "$*" >&2; exit 1; }
skipped() { [[ "$SKIP" == *",$1,"* ]]; }
has_systemd() { [[ -d /run/systemd/system ]]; }
apt_install() { DEBIAN_FRONTEND=noninteractive apt-get install -y -q "$@" >/dev/null; }

# ── 0. 입력 검증 ──────────────────────────────────────────────────────────
[[ $EUID -eq 0 ]] || die "sudo 로 실행하세요"
[[ -n "$APP" && -n "$REPO" ]] || { echo "--app 과 --repo 는 필수입니다" >&2; usage 1; }
[[ "$APP" =~ ^[a-z][a-z0-9-]{1,30}$ ]] || die "--app: 소문자로 시작, 소문자·숫자·하이픈 2~31자"
[[ "$REPO" =~ ^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$ ]] || die "--repo: owner/repo 형식"
[[ "$PORT" =~ ^[0-9]+$ ]] && (( PORT >= 1024 && PORT <= 65535 )) || die "--port: 1024~65535"
[[ "$APPROVAL" == auto || "$APPROVAL" == manual ]] || die "--approval 은 auto 또는 manual"
[[ "$DUSER" =~ ^[a-z_][a-z0-9_-]{0,30}$ ]] || die "--user 이름이 올바르지 않습니다"
[[ -z "$DOMAIN" || "$DOMAIN" =~ ^[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] || die "--domain 형식이 올바르지 않습니다"
[[ -z "$NOTIFY" || "$NOTIFY" =~ ^https:// ]] || die "--notify 는 https:// 주소"
DIR="${DIR:-/srv/$APP}"
[[ "$DIR" == /* && "$DIR" != / ]] || die "--dir 은 절대 경로"
for f in deployer.sh lib.sh git-askpass.sh systemd/myapp-deployer.service systemd/myapp-deployer.timer; do
  [[ -f "$DEPLOY_SRC/$f" ]] || die "키트 파일이 없습니다: $DEPLOY_SRC/$f (압축을 푼 templates 폴더에서 실행하세요)"
done
. /etc/os-release
[[ "${ID:-}" == ubuntu ]] || die "Ubuntu 전용입니다 (현재: ${PRETTY_NAME:-unknown})"
[[ "${VERSION_ID:-}" == 24.04 ]] || warn "Ubuntu 24.04 기준입니다 (현재 ${VERSION_ID:-?})"
has_systemd || warn "systemd 가 없습니다. 서비스 등록/시작은 건너뜁니다."
SVC="${APP}-deployer"
DB="${APP//-/_}"

cat <<EOF

운영 서버 설치
  앱 / 저장소     : $APP / $REPO  (워크플로 $WORKFLOW)
  폴더 / 계정     : $DIR / $DUSER
  앱 포트         : 127.0.0.1:$PORT
  승인 모드       : $APPROVAL
  도메인 (Caddy)  : ${DOMAIN:-없음}
  Tailscale / 방화벽 : $([[ $TAILSCALE -eq 1 ]] && echo 설치 || echo 안 함) / $([[ $FIREWALL -eq 1 ]] && echo 켬 || echo 변경 안 함)
EOF
if [[ $ASSUME_YES -eq 0 ]]; then
  read -r -p "진행할까요? [y/N] " ans
  [[ "$ans" == [yY]* ]] || die "취소했습니다"
fi
ARCH="$(dpkg --print-architecture)"; CODENAME="${UBUNTU_CODENAME:-$VERSION_CODENAME}"

# ── 1. 기본 패키지 ────────────────────────────────────────────────────────
if ! skipped base; then
  step "기본 패키지"
  apt-get update -q >/dev/null
  apt_install sudo ca-certificates curl gnupg git jq openssl util-linux unattended-upgrades
  ok "설치 완료"
fi

# ── 2. Docker ─────────────────────────────────────────────────────────────
if ! skipped docker; then
  step "Docker Engine"
  if command -v docker >/dev/null && docker compose version >/dev/null 2>&1; then
    ok "이미 설치됨: $(docker --version)"
  else
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
    chmod a+r /etc/apt/keyrings/docker.asc
    echo "deb [arch=$ARCH signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $CODENAME stable" \
      > /etc/apt/sources.list.d/docker.list
    apt-get update -q >/dev/null
    apt_install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
    ok "설치 완료: $(docker --version)"
  fi
  has_systemd && systemctl enable --now docker >/dev/null 2>&1 && ok "docker 서비스 활성화 (부팅 시 자동 시작)"
fi
if command -v docker >/dev/null; then
  cv="$(docker compose version --short 2>/dev/null | sed 's/^v//')"
  if [[ -n "$cv" ]] && [[ "$(printf '%s\n2.17.0\n' "$cv" | sort -V | head -1)" != 2.17.0 ]]; then
    warn "Docker Compose $cv: v2.17 이상 필요 (docker compose --wait / config --images)"
  fi
else
  warn "docker 가 없습니다. 배포 전에 설치하세요 (docker 단계)"
fi

# ── 3. 배포 계정 ──────────────────────────────────────────────────────────
step "배포 계정: $DUSER"
if id "$DUSER" >/dev/null 2>&1; then
  ok "이미 있음"
else
  useradd -m -s /bin/bash "$DUSER"
  passwd -l "$DUSER" >/dev/null       # 비밀번호 로그인 불가. 관리자는 sudo -iu 로 전환
  ok "생성 완료 (sudo 없음, 비밀번호 로그인 잠금)"
fi
if getent group docker >/dev/null; then
  usermod -aG docker "$DUSER"; ok "docker 그룹 (이 서버의 Docker = root 권한. 이 계정 접근은 관리자만)"
fi
if id -nG "$DUSER" | tr ' ' '\n' | grep -qxE 'sudo|admin|wheel'; then
  warn "$DUSER 가 sudo 그룹에 있습니다. 제거 권장: sudo deluser $DUSER sudo"
fi
as_deploy() { sudo -u "$DUSER" -H "$@"; }

# ── 4. 앱 폴더와 배포기 ───────────────────────────────────────────────────
step "앱 폴더: $DIR"
install -d -o "$DUSER" -g "$DUSER" -m 700 "$DIR"
for f in deployer.sh lib.sh git-askpass.sh; do
  if [[ -f "$DIR/$f" ]] && ! cmp -s "$DEPLOY_SRC/$f" "$DIR/$f"; then
    if [[ $UPDATE_DEPLOYER -eq 1 ]]; then
      cp -p "$DIR/$f" "$DIR/$f.bak-$(date +%Y%m%d%H%M%S)"
      install -o "$DUSER" -g "$DUSER" -m 700 "$DEPLOY_SRC/$f" "$DIR/$f"; ok "$f 교체 (이전 파일 백업)"
    else
      info "$f: 설치된 버전과 키트 버전이 다름 → 유지 (교체: --update-deployer)"
    fi
  elif [[ ! -f "$DIR/$f" ]]; then
    install -o "$DUSER" -g "$DUSER" -m 700 "$DEPLOY_SRC/$f" "$DIR/$f"; ok "$f 설치"
  fi
done
info "나머지 배포 파일(compose, deploy.sh, rollback.sh, db-roles.sql)은 첫 배포 때 커밋에서 자동 설치됩니다."

# ── 5. .deployer.env ──────────────────────────────────────────────────────
step ".deployer.env"
if [[ -f "$DIR/.deployer.env" ]]; then
  ok "이미 있음 → 유지 (변경은 직접 편집: $DIR/.deployer.env)"
else
  install -o "$DUSER" -g "$DUSER" -m 600 /dev/null "$DIR/.deployer.env"
  cat > "$DIR/.deployer.env" <<EOF
# setup-prodserver.sh 가 생성 ($(date +%F)). 비밀값 아님. 토큰은 .github-token
GITHUB_REPO=$REPO
WORKFLOW_FILE=$WORKFLOW
# auto: main 머지 + CI 성공 → 자동 배포 / manual: ./deployer.sh approve latest 필요
DEPLOY_APPROVAL=$APPROVAL
NOTIFY_URL=$NOTIFY
# 예) --network host --build-arg HTTPS_PROXY=http://proxy.internal:3128
DOCKER_BUILD_OPTS=
EOF
  ok "생성 (승인 모드: $APPROVAL)"
fi

# ── 6. 운영 비밀값 ────────────────────────────────────────────────────────
step "운영 비밀값 (.env.db / .env.migrate / .env.app)"
existing=0; for f in .env.db .env.migrate .env.app; do [[ -f "$DIR/$f" ]] && existing=$((existing + 1)); done
if [[ $existing -eq 3 ]]; then
  ok "이미 있음 → 유지 (값은 출력하지 않음)"
  cur_port="$(grep -E '^APP_PORT=' "$DIR/.env.app" | cut -d= -f2- || true)"
  [[ "$cur_port" == "$PORT" ]] || info "참고: .env.app 의 APP_PORT=$cur_port 를 사용합니다 (--port $PORT 무시)"
  PORT="${cur_port:-$PORT}"
elif [[ $existing -gt 0 ]]; then
  die "비밀값 파일이 일부만 있습니다 ($existing/3). 비밀번호 불일치를 막기 위해 자동 생성하지 않습니다. 직접 정리 후 다시 실행하세요."
else
  pw() { openssl rand -hex 24; }      # 16진수: URL 인코딩 불필요
  ADMIN_PW="$(pw)" MIG_PW="$(pw)" APP_PW="$(pw)"
  (
    umask 077
    cat > "$DIR/.env.db" <<EOF
POSTGRES_USER=${DB}_admin
POSTGRES_PASSWORD=$ADMIN_PW
POSTGRES_DB=$DB
MIGRATOR_USER=${DB}_migrator
MIGRATOR_PASSWORD=$MIG_PW
APP_DB_USER=${DB}_app
APP_DB_PASSWORD=$APP_PW
EOF
    cat > "$DIR/.env.migrate" <<EOF
DATABASE_URL=postgresql+psycopg://${DB}_migrator:$MIG_PW@db:5432/$DB
EOF
    cat > "$DIR/.env.app" <<EOF
APP_ENV=production
PROJECT_NAME=$APP
APP_PORT=$PORT
DATABASE_URL=postgresql+psycopg://${DB}_app:$APP_PW@db:5432/$DB
EOF
  )
  unset ADMIN_PW MIG_PW APP_PW
  chown "$DUSER:$DUSER" "$DIR/.env.db" "$DIR/.env.migrate" "$DIR/.env.app"
  chmod 600 "$DIR/.env.db" "$DIR/.env.migrate" "$DIR/.env.app"
  ok "랜덤 비밀번호로 생성 (600, 화면 출력 없음). 앱에 필요한 다른 운영 설정은 .env.app 에 추가하세요."
  NEXT_STEPS+=("비밀값 백업: $DIR/.env.* 3개를 비밀번호 관리자 등 안전한 곳에 보관 (분실 시 DB 접속 불가)")
fi

# ── 7. GitHub 토큰 ────────────────────────────────────────────────────────
step "GitHub 토큰 (.github-token)"
TOKEN_OK=0
if [[ ! -s "$DIR/.github-token" ]]; then
  tok=""
  if [[ -n "${GITHUB_TOKEN_FILE:-}" ]]; then
    [[ -r "$GITHUB_TOKEN_FILE" ]] || die "GITHUB_TOKEN_FILE 을 읽을 수 없습니다"
    tok="$(tr -d '[:space:]' < "$GITHUB_TOKEN_FILE")"
  elif [[ $ASSUME_YES -eq 0 && -t 0 ]]; then
    cat <<EOF
    fine-grained PAT 를 만들어 붙여 넣으세요 (화면에 표시되지 않음, Enter 만 누르면 나중에 등록)
      GitHub → Settings → Developer settings → Fine-grained tokens → Generate new token
      Repository access: Only select repositories → $REPO
      Permissions: Contents = Read-only, Actions = Read-only  (Metadata 는 자동)
EOF
    read -r -s -p "    토큰: " tok; echo
    tok="$(printf '%s' "$tok" | tr -d '[:space:]')"
  fi
  if [[ -n "$tok" ]]; then
    install -o "$DUSER" -g "$DUSER" -m 600 /dev/null "$DIR/.github-token"
    printf '%s\n' "$tok" > "$DIR/.github-token"
    unset tok
    ok "저장 (600)"
  else
    NEXT_STEPS+=("토큰 등록: sudo -u $DUSER sh -c 'umask 077; cat > $DIR/.github-token'  (붙여 넣고 Ctrl-D) → sudo $0 --app $APP --repo $REPO 다시 실행")
  fi
fi
if [[ -s "$DIR/.github-token" ]]; then
  code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 20 \
    -H "Accept: application/vnd.github+json" \
    -H @<(printf 'Authorization: Bearer %s\n' "$(cat "$DIR/.github-token")") \
    "$GITHUB_API/repos/$REPO/actions/workflows/$WORKFLOW/runs?per_page=1" || echo 000)"
  remote="${GIT_REMOTE_URL:-https://github.com/$REPO.git}"
  if as_deploy env GIT_ASKPASS="$DIR/git-askpass.sh" DEPLOYER_TOKEN_FILE="$DIR/.github-token" GIT_TERMINAL_PROMPT=0 \
       git ls-remote --exit-code "$remote" refs/heads/main >/dev/null 2>&1; then git_ok=1; else git_ok=0; fi
  case "$code" in
    200) ok "Actions API 읽기 확인" ;;
    401) rm -f "$DIR/.github-token"; warn "토큰이 거부됨 (401: 만료/오타) → 삭제했습니다. 다시 실행하면 새로 입력받습니다" ;;
    403|404) warn "Actions API $code: 토큰에 이 저장소의 Actions: Read 권한이 없거나 $WORKFLOW 가 없습니다" ;;
    *) warn "Actions API 응답 $code (네트워크 확인)" ;;
  esac
  if [[ $git_ok -eq 1 ]]; then ok "git 읽기 확인 (main 브랜치 존재)"; else warn "git 읽기 실패: Contents: Read 권한, 저장소 이름, main 브랜치를 확인하세요"; fi
  [[ "$code" == 200 && $git_ok -eq 1 ]] && TOKEN_OK=1
fi

# ── 8. systemd ────────────────────────────────────────────────────────────
step "systemd: $SVC.timer"
if has_systemd; then
  sed -e "s#^Description=myapp #Description=$APP #" -e "s#^User=deploy#User=$DUSER#" \
      -e "s#^WorkingDirectory=/srv/myapp#WorkingDirectory=$DIR#" -e "s#^ExecStart=/srv/myapp/#ExecStart=$DIR/#" \
      -e "s#myapp-deployer#$SVC#g" "$DEPLOY_SRC/systemd/myapp-deployer.service" > "/etc/systemd/system/$SVC.service"
  sed -e "s#myapp-deployer#$SVC#g" "$DEPLOY_SRC/systemd/myapp-deployer.timer" > "/etc/systemd/system/$SVC.timer"
  systemctl daemon-reload
  ok "유닛 설치: /etc/systemd/system/$SVC.{service,timer}"
  if [[ $START -eq 0 ]]; then
    NEXT_STEPS+=("자동 배포 시작: sudo systemctl enable --now $SVC.timer")
  elif [[ $TOKEN_OK -eq 1 ]]; then
    systemctl enable --now "$SVC.timer" >/dev/null 2>&1
    ok "타이머 시작: 1분마다 main 확인 (로그: journalctl -u $SVC -f)"
    if [[ "$APPROVAL" == auto ]]; then
      info "main 에 CI 를 통과한 커밋이 있으면 약 2분 안에 첫 배포가 시작됩니다."
    else
      NEXT_STEPS+=("승인: sudo -iu $DUSER → cd $DIR && ./deployer.sh status → ./deployer.sh approve latest")
    fi
  else
    NEXT_STEPS+=("토큰 확인 후 자동 배포 시작: sudo systemctl enable --now $SVC.timer")
  fi
else
  info "systemd 없음: 건너뜀"
fi

# ── 9. Caddy (선택) ───────────────────────────────────────────────────────
if [[ -n "$DOMAIN" ]]; then
  step "Caddy: https://$DOMAIN → 127.0.0.1:$PORT"
  if ! command -v caddy >/dev/null; then
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL https://dl.cloudsmith.io/public/caddy/stable/gpg.key | gpg --dearmor --yes -o /etc/apt/keyrings/caddy-stable.gpg
    curl -fsSL https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt \
      | sed 's#deb #deb [signed-by=/etc/apt/keyrings/caddy-stable.gpg] #; s#deb-src #deb-src [signed-by=/etc/apt/keyrings/caddy-stable.gpg] #' \
      > /etc/apt/sources.list.d/caddy-stable.list
    apt-get update -q >/dev/null && apt_install caddy
    ok "Caddy 설치"
  fi
  install -d /etc/caddy/sites
  # 기본 Caddyfile(:80 정적 페이지)이면 sites/*.caddy 만 불러오도록 교체
  if ! grep -q '^import sites/\*\.caddy' /etc/caddy/Caddyfile 2>/dev/null; then
    [[ -f /etc/caddy/Caddyfile ]] && cp /etc/caddy/Caddyfile "/etc/caddy/Caddyfile.bak-$(date +%Y%m%d%H%M%S)"
    if grep -q 'file_server' /etc/caddy/Caddyfile 2>/dev/null || [[ ! -s /etc/caddy/Caddyfile ]]; then
      printf '# 앱별 설정: /etc/caddy/sites/<app>.caddy\nimport sites/*.caddy\n' > /etc/caddy/Caddyfile
    else
      printf '\nimport sites/*.caddy\n' >> /etc/caddy/Caddyfile
    fi
  fi
  cat > "/etc/caddy/sites/$APP.caddy" <<EOF
$DOMAIN {
	encode zstd gzip
	reverse_proxy 127.0.0.1:$PORT
}
EOF
  if caddy validate --config /etc/caddy/Caddyfile >/dev/null 2>&1; then
    has_systemd && systemctl reload-or-restart caddy && ok "설정 적용 (인증서는 DNS 가 이 서버를 가리키면 자동 발급)"
  else
    warn "Caddy 설정 검증 실패: caddy validate --config /etc/caddy/Caddyfile"
  fi
  NEXT_STEPS+=("DNS: $DOMAIN 의 A/AAAA 레코드를 이 서버 공인 IP 로, 80/443 포트 개방")
fi

# ── 10. Tailscale (선택) ──────────────────────────────────────────────────
if [[ $TAILSCALE -eq 1 ]]; then
  step "Tailscale"
  command -v tailscale >/dev/null || { curl -fsSL https://tailscale.com/install.sh | sh >/dev/null; ok "설치"; }
  if tailscale status >/dev/null 2>&1; then ok "로그인됨"
  elif [[ -n "${TS_AUTHKEY:-}" ]]; then tailscale up --ssh --auth-key "$TS_AUTHKEY" && ok "로그인 (auth key)"
  elif [[ $ASSUME_YES -eq 0 ]]; then tailscale up --ssh && ok "로그인"
  else NEXT_STEPS+=("Tailscale 로그인: sudo tailscale up --ssh"); fi
  NEXT_STEPS+=("Tailscale ACL: 미니 PC(Claude) → 이 서버 접속 차단 (manual 승인을 Claude 가 대신할 수 없게)")
fi

# ── 11. 방화벽 (선택) ─────────────────────────────────────────────────────
if [[ $FIREWALL -eq 1 ]]; then
  step "방화벽 (ufw)"
  apt_install ufw
  ufw allow OpenSSH >/dev/null
  ip link show tailscale0 >/dev/null 2>&1 && ufw allow in on tailscale0 >/dev/null
  [[ -n "$DOMAIN" ]] && { ufw allow 80/tcp >/dev/null; ufw allow 443/tcp >/dev/null; }
  ufw default deny incoming >/dev/null; ufw default allow outgoing >/dev/null
  ufw --force enable >/dev/null
  ok "허용: SSH$(ip link show tailscale0 >/dev/null 2>&1 && echo ', tailscale0')$([[ -n "$DOMAIN" ]] && echo ', 80/443')"
  info "앱(127.0.0.1:$PORT)과 DB(포트 없음)는 원래 외부에 열리지 않습니다."
fi

# ── 12. 자동 보안 업데이트 ───────────────────────────────────────────────
if ! skipped updates; then
  step "자동 보안 업데이트"
  printf 'APT::Periodic::Update-Package-Lists "1";\nAPT::Periodic::Unattended-Upgrade "1";\n' > /etc/apt/apt.conf.d/20auto-upgrades
  ok "unattended-upgrades 활성화"
fi

# ── 요약 ──────────────────────────────────────────────────────────────────
printf '\n\033[1;32m운영 서버 설치가 끝났습니다.\033[0m\n'
if [[ ${#WARNINGS[@]} -gt 0 ]]; then
  printf '\n\033[33m확인할 점\033[0m\n'; for w in "${WARNINGS[@]}"; do printf '  - %s\n' "$w"; done
fi
NEXT_STEPS+=("백업 외부 보관: $DIR/backups/ 를 다른 장소로 주기 복사 (rclone, restic 등)")
NEXT_STEPS+=("PAT 만료일을 캘린더에 등록 (만료되면 배포가 멈춤)")
printf '\n남은 단계\n'
i=1; for s in "${NEXT_STEPS[@]}"; do printf '  %d. %s\n' "$i" "$s"; i=$((i + 1)); done
cat <<EOF

자주 쓰는 명령 (sudo -iu $DUSER 후 cd $DIR)
  ./deployer.sh status            운영 버전 / main 최신 / CI / 승인 / 일시정지
  ./deployer.sh approve latest    manual 모드 승인
  ./rollback.sh <SHA> [백업]      롤백 (자동 배포 일시정지) → 수정 후 ./deployer.sh resume
  journalctl -u $SVC -f
EOF
````

### `minipc/launcher-CLAUDE.md (→ ~/projects/CLAUDE.md)`

````markdown
# 프로젝트 런처 (~/projects)

이 세션은 프로젝트 생성·관리 전용입니다. 여기서 애플리케이션 코드를 작성하지 않습니다.

- 새 프로젝트: `new-project <이름> --start` (이름: 소문자로 시작, 소문자·숫자·하이픈)
- 템플릿 없이 빈 폴더: `new-project <이름> --no-template --start`
- 기존 프로젝트 세션 다시 시작: `tmux new-session -d -s <이름> -c ~/projects/<이름> 'claude remote-control'`
- 실행 중 세션 확인: `tmux ls`
- 세션 종료(`tmux kill-session`)와 폴더 삭제는 반드시 사용자 확인 후에만
- 다른 프로젝트 폴더의 파일을 수정하거나 삭제하지 않는다.
- 생성 후 사용자에게 알려줄 것: 폴더 경로, APP_PORT/DB_PORT, Claude 앱에서 새 세션을 찾는 방법
````

### `minipc/launcher-settings.json (→ ~/projects/.claude/settings.json)`

````json
{
  "permissions": {
    "allow": [
      "Bash(new-project:*)",
      "Bash(tmux ls:*)",
      "Bash(tmux has-session:*)"
    ],
    "ask": [
      "Bash(tmux new-session:*)",
      "Bash(tmux kill-session:*)"
    ],
    "deny": [
      "Bash(rm -rf:*)",
      "Bash(sudo:*)"
    ]
  }
}
````

### `minipc/claude-launcher.service (→ ~/.config/systemd/user/)`

````ini
# ~/.config/systemd/user/claude-launcher.service   (setup-minipc.sh 가 설치)
# 부팅 시 tmux 세션 'launcher' 에서 ~/projects 의 Claude Remote Control 을 실행합니다.
# Claude 가 종료되면 5초 뒤 다시 실행합니다.
#   활성화: systemctl --user enable --now claude-launcher   (claude 로그인 후)
#   확인:   tmux attach -t launcher   (빠져나오기: Ctrl-b d)
[Unit]
Description=Claude Code launcher session (tmux: launcher, ~/projects)
After=default.target

[Service]
Type=forking
Environment=PATH=%h/.local/bin:%h/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
EnvironmentFile=-%h/.config/claude-launcher.env
ExecStart=/usr/bin/tmux new-session -d -s launcher -c %h/projects "while true; do claude remote-control; echo 'claude 종료됨, 5초 후 재시작 (Ctrl-C 로 중단)'; sleep 5; done"
ExecStop=/usr/bin/tmux kill-session -t launcher
RemainAfterExit=yes

[Install]
WantedBy=default.target
````

### `new-project.sh (templates/ 바로 아래)`

````bash
#!/usr/bin/env bash
# 미니 PC 에서 새 프로젝트를 한 번에 만드는 스크립트 (폰에서 Claude 에게 시켜도 되고, SSH 앱에서 직접 실행해도 됨)
#
#   new-project <이름> [--start] [--template <경로>] [--no-template]
#
#   1) ~/projects/<이름> 폴더 생성 (PROJECTS_DIR 로 변경 가능)
#   2) 템플릿 복사 (기본: ~/templates/fastapi-docker-deploy) + git init + 첫 커밋
#   3) .env.dev 생성: PROJECT_NAME, 다른 프로젝트와 겹치지 않는 APP_PORT/DB_PORT, 랜덤 개발 DB 비밀번호
#   4) --start: tmux 세션에서 `claude remote-control` 실행 → Claude 앱 목록에 새 세션이 나타남
#
# 설치: install -m 755 new-project.sh ~/bin/new-project   (~/bin 이 PATH 에 있어야 함)
set -euo pipefail

PROJECTS_DIR="${PROJECTS_DIR:-$HOME/projects}"
TEMPLATE_DIR="${TEMPLATE_DIR:-$HOME/templates/fastapi-docker-deploy}"
CLAUDE_CMD="${CLAUDE_CMD:-claude remote-control}"
APP_PORT_BASE="${APP_PORT_BASE:-8101}"
DB_PORT_BASE="${DB_PORT_BASE:-15431}"

usage() { sed -n '2,12p' "$0"; exit 1; }

NAME="" START=0 USE_TEMPLATE=1
while [[ $# -gt 0 ]]; do
  case "$1" in
    --start) START=1 ;;
    --template) TEMPLATE_DIR="${2:?}"; shift ;;
    --no-template) USE_TEMPLATE=0 ;;
    -h|--help) usage ;;
    -*) echo "알 수 없는 옵션: $1" >&2; usage ;;
    *) [[ -z "$NAME" ]] || usage; NAME="$1" ;;
  esac
  shift
done
[[ -n "$NAME" ]] || usage
# compose 프로젝트명·DB 이름·tmux 세션명으로 쓰이므로 소문자/숫자/하이픈만
[[ "$NAME" =~ ^[a-z][a-z0-9-]{1,30}$ ]] || { echo "이름은 소문자로 시작, 소문자·숫자·하이픈 2~31자: '$NAME'" >&2; exit 1; }

DIR="$PROJECTS_DIR/$NAME"
[[ -e "$DIR" ]] && { echo "이미 존재합니다: $DIR" >&2; exit 1; }
mkdir -p "$PROJECTS_DIR"

# 다른 프로젝트들의 .env.dev 에서 사용 중인 포트를 모아 비어 있는 다음 번호 선택
used_ports() { cat "$PROJECTS_DIR"/*/.env.dev 2>/dev/null | grep -E "^$1=" | cut -d= -f2 | tr -d ' \r' || true; }
port_in_use() { ss -ltnH "sport = :$1" 2>/dev/null | grep -q . ; }
next_port() {  # $1=변수명 $2=시작 번호
  local p="$2" used; used=$(used_ports "$1")
  while grep -qxF "$p" <<<"$used" || port_in_use "$p"; do p=$((p + 1)); done
  echo "$p"
}
APP_PORT=$(next_port APP_PORT "$APP_PORT_BASE")
DB_PORT=$(next_port DB_PORT "$DB_PORT_BASE")

if [[ $USE_TEMPLATE -eq 1 ]]; then
  [[ -d "$TEMPLATE_DIR" ]] || { echo "템플릿 없음: $TEMPLATE_DIR (--no-template 로 빈 폴더 생성 가능)" >&2; exit 1; }
  cp -r "$TEMPLATE_DIR/." "$DIR/"
  rm -rf "$DIR/.git" "$DIR/.env.dev"
else
  mkdir -p "$DIR"
fi

# rootless Docker 에서는 컨테이너 root(0) = 호스트의 이 계정. 다른 UID 를 쓰면 컨테이너가 만든 파일이
# 호스트에서 subuid(예: 101000) 소유가 되어 수정할 수 없으므로 0 을 사용
if docker info --format '{{.SecurityOptions}}' 2>/dev/null | grep -q rootless; then
  DEV_UID=0 DEV_GID=0
else
  DEV_UID=$(id -u) DEV_GID=$(id -g)
fi

if [[ -f "$DIR/.env.dev.example" ]]; then
  DB_USER="${NAME//-/_}_dev"
  DB_PASS="$(head -c 18 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 20)"
  sed -e "s/^PROJECT_NAME=.*/PROJECT_NAME=$NAME/" \
      -e "s/^APP_PORT=.*/APP_PORT=$APP_PORT/" \
      -e "s/^DB_PORT=.*/DB_PORT=$DB_PORT/" \
      -e "s/^DEV_UID=.*/DEV_UID=$DEV_UID/" \
      -e "s/^DEV_GID=.*/DEV_GID=$DEV_GID/" \
      -e "s/myapp_dev/$DB_USER/g" \
      -e "s/dev_password_change_me/$DB_PASS/g" \
      "$DIR/.env.dev.example" > "$DIR/.env.dev"
  chmod 600 "$DIR/.env.dev"
fi

git -C "$DIR" init -q -b main
git -C "$DIR" add -A
git -C "$DIR" -c user.name="${GIT_AUTHOR_NAME:-$(git config user.name || echo dev)}" \
              -c user.email="${GIT_AUTHOR_EMAIL:-$(git config user.email || echo dev@localhost)}" \
              commit -qm "Initial project from template" --allow-empty

echo "✅ 프로젝트 생성: $DIR"
[[ -f "$DIR/.env.dev" ]] && echo "   APP_PORT=$APP_PORT  DB_PORT=$DB_PORT  (cd $DIR && make dev-up)"

if [[ $START -eq 1 ]]; then
  command -v tmux >/dev/null || { echo "tmux 가 없어 세션을 시작하지 못했습니다" >&2; exit 1; }
  if tmux has-session -t "$NAME" 2>/dev/null; then
    echo "   tmux 세션 '$NAME' 이 이미 있습니다"
  else
    tmux new-session -d -s "$NAME" -c "$DIR" "$CLAUDE_CMD"
    echo "   tmux 세션 '$NAME' 에서 '$CLAUDE_CMD' 실행 → Claude 앱 세션 목록을 새로고침하세요"
    echo "   (나타나지 않으면 SSH 로 'tmux attach -t $NAME' 해서 첫 실행 확인 화면을 처리)"
  fi
fi

echo "   GitHub 저장소 연결: 비공개 저장소를 만든 뒤"
echo "   git -C $DIR remote add origin git@github.com:<you>/$NAME.git && git -C $DIR push -u origin main"
````

### `.github/workflows/ci.yml`

````yaml
name: CI

# GitHub Free + 비공개 저장소용 (Pull 배포 방식)
# - 이 워크플로는 운영 비밀값을 전혀 쓰지 않습니다. (Free 플랜 비공개 저장소는 Environment secrets·branch
#   protection 이 없어 Repository secret 을 아무 브랜치의 워크플로나 읽을 수 있기 때문)
# - 운영 서버의 deployer.sh 가 main 의 새 커밋을 발견하면, 그 커밋에 대한 이 워크플로(push 이벤트)의
#   성공을 GitHub API 로 확인한 뒤 직접 빌드·배포합니다.
on:
  pull_request:
    branches: [main]
  push:
    branches: [main]
  workflow_dispatch:

permissions:
  contents: read

# 공급망 보안: 서드파티 액션은 커밋 SHA 로 고정 권장
#   예) uses: docker/build-push-action@<40자리 커밋 SHA>  # v6.x.y
#   SHA 확인: git ls-remote https://github.com/docker/build-push-action refs/tags/<태그>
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

  # main 에서만: 운영 서버가 빌드할 것과 같은 Dockerfile 로 이미지를 만들어 실제 기동 검증
  image-smoke:
    if: github.event_name == 'push' && github.ref == 'refs/heads/main'
    needs: test
    runs-on: ubuntu-latest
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
    steps:
      - uses: actions/checkout@v4

      - uses: docker/setup-buildx-action@v3

      - name: Build image
        uses: docker/build-push-action@v6
        with:
          context: .
          load: true
          build-args: |
            APP_VERSION=${{ github.sha }}
          tags: smoke/app:${{ github.sha }}
          cache-from: type=gha
          cache-to: type=gha,mode=max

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
````

### `.github/dependabot.yml`

````yaml
# 고정(pin)한 Actions 커밋 SHA 와 pip 의존성을 주간 PR 로 갱신
version: 2
updates:
  - package-ecosystem: github-actions
    directory: /
    schedule: { interval: weekly }
  - package-ecosystem: pip
    directory: /
    schedule: { interval: weekly }
````

### `docker-compose.dev.yml`

````yaml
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
````

### `deploy/deployer.sh`

````bash
#!/usr/bin/env bash
# 운영 서버 Pull 배포기 (GitHub Free + 비공개 저장소용)
#
# GitHub 에는 운영 비밀값을 두지 않습니다. 운영 서버가 main 의 새 커밋을 확인하고,
# 그 커밋의 CI(push 이벤트) 성공을 GitHub API 로 검증한 뒤, 직접 빌드해서 deploy.sh 로 배포합니다.
#
#   ./deployer.sh run                   # systemd 타이머가 1분마다 실행
#   ./deployer.sh status                # 현재/대기 중 버전, CI, 승인, 일시정지 상태
#   ./deployer.sh approve <sha|latest>  # DEPLOY_APPROVAL=manual 일 때 사람이 승인
#   ./deployer.sh pause | resume        # 자동 배포 일시정지/재개 (resume 은 실패 기록도 초기화)
#   ./deployer.sh build <sha>           # 특정 커밋 이미지를 로컬에 빌드 (롤백용)
set -euo pipefail
umask 077
cd "$(dirname "$0")"
# shellcheck source=deploy/lib.sh
source ./lib.sh
LOG_TAG=deployer

[[ -f .deployer.env ]] || { echo ".deployer.env 가 없습니다 (.deployer.env.example 참고)" >&2; exit 1; }
GITHUB_REPO="$(env_value GITHUB_REPO .deployer.env)"
WORKFLOW_FILE="$(env_value WORKFLOW_FILE .deployer.env)"; WORKFLOW_FILE="${WORKFLOW_FILE:-ci.yml}"
DEPLOY_APPROVAL="$(env_value DEPLOY_APPROVAL .deployer.env)"; DEPLOY_APPROVAL="${DEPLOY_APPROVAL:-auto}"
NOTIFY_URL="$(env_value NOTIFY_URL .deployer.env)"
DOCKER_BUILD_OPTS="$(grep -E '^DOCKER_BUILD_OPTS=' .deployer.env | cut -d= -f2- || true)"
: "${GITHUB_REPO:?.deployer.env 에 GITHUB_REPO=owner/repo 필요}"

# 테스트/GitHub Enterprise 용으로만 덮어쓰기
GIT_REMOTE_URL="${GIT_REMOTE_URL:-https://github.com/${GITHUB_REPO}.git}"
GITHUB_API="${GITHUB_API:-https://api.github.com}"

export DEPLOYER_TOKEN_FILE="$PWD/.github-token"
export GIT_ASKPASS="$PWD/git-askpass.sh" GIT_TERMINAL_PROMPT=0
PROJECT_NAME="$(env_value PROJECT_NAME .env.app)"; PROJECT_NAME="${PROJECT_NAME:-myapp}"
LOCAL_IMAGE="local/${PROJECT_NAME}"
SRC=src.git

git_src() { git -C "$SRC" "$@"; }
ensure_src() { [[ -d "$SRC" ]] || git init -q --bare "$SRC"; }

# main 의 최신 커밋을 가져와 SHA 출력
fetch_main() {
  ensure_src
  git_src fetch -q --depth 1 "$GIT_REMOTE_URL" refs/heads/main
  git_src rev-parse FETCH_HEAD
}

# GitHub API 호출 (토큰은 헤더 파일로 전달 → 프로세스 목록에 노출 안 됨)
api() {
  curl -fsS --max-time 20 \
    -H "Accept: application/vnd.github+json" -H "X-GitHub-Api-Version: 2022-11-28" \
    -H @<(printf 'Authorization: Bearer %s\n' "$(cat "$DEPLOYER_TOKEN_FILE")") \
    "$GITHUB_API$1"
}

# 그 커밋에 대한 CI 워크플로(push 이벤트)가 성공했는가
# 워크플로 정의는 커밋 안에 있으므로, 같은 SHA 의 실행은 곧 main 의 실제 CI 정의로 돈 것이다.
ci_passed() {
  api "/repos/${GITHUB_REPO}/actions/workflows/${WORKFLOW_FILE}/runs?head_sha=$1&event=push&status=success&per_page=1" \
    | grep -qE '"total_count":[[:space:]]*[1-9]'
}

notify() {
  log "$1"
  [[ -n "$NOTIFY_URL" ]] && curl -fsS --max-time 10 -d "[${PROJECT_NAME}] $1" "$NOTIFY_URL" >/dev/null 2>&1 || true
}

# 1분마다 같은 메시지가 쌓이지 않도록 키별로 한 번만 알림
notify_once() {  # $1=key $2=message
  grep -qxF "$1" .deployer-seen 2>/dev/null && return 0
  echo "$1" >> .deployer-seen
  notify "$2"
}

build_image() {  # $1=sha
  if docker image inspect "$LOCAL_IMAGE:$1" >/dev/null 2>&1; then return 0; fi
  ensure_src
  git_src cat-file -e "$1^{commit}" 2>/dev/null || git_src fetch -q --depth 1 "$GIT_REMOTE_URL" "$1"
  log "이미지 빌드: $LOCAL_IMAGE:${1:0:7}"
  # shellcheck disable=SC2086  # DOCKER_BUILD_OPTS 는 의도적으로 단어 분리
  git_src archive "$1" | docker build -q $DOCKER_BUILD_OPTS --build-arg APP_VERSION="$1" -t "$LOCAL_IMAGE:$1" - >/dev/null
}

# 검증된 커밋의 deploy/ 폴더로 compose·스크립트 갱신 (실행 중인 deployer.sh 자신은 제외: 수동 갱신)
install_deploy_files() {  # $1=sha
  local tmp f mode
  tmp=$(mktemp -d)
  git_src archive "$1" deploy | tar -x -C "$tmp"
  for f in docker-compose.prod.yml deploy.sh rollback.sh lib.sh db-roles.sql git-askpass.sh; do
    [[ -f "$tmp/deploy/$f" ]] || continue
    if [[ "$f" == *.sh ]]; then mode=700; else mode=600; fi
    install -m "$mode" "$tmp/deploy/$f" "./.$f.new" && mv -f "./.$f.new" "./$f"
  done
  if ! cmp -s "$tmp/deploy/deployer.sh" ./deployer.sh 2>/dev/null; then
    notify_once "deployer-update-$1" "ℹ️ main 의 deployer.sh 가 서버 것과 다릅니다. 확인 후 수동으로 갱신하세요."
  fi
  rm -rf "$tmp"
}

resolve_sha() {  # 짧은 SHA / latest → 전체 SHA
  if [[ "$1" == latest ]]; then fetch_main; return; fi
  ensure_src
  git_src rev-parse --verify -q "$1^{commit}" 2>/dev/null || { fetch_main >/dev/null; git_src rev-parse --verify -q "$1^{commit}"; } \
    || { log "커밋을 찾을 수 없습니다: $1 (main 최신이 아니면 전체 SHA 로 지정)"; exit 1; }
}

cmd_run() {
  exec 8>.deployer.lock
  flock -n 8 || exit 0                       # 이전 실행이 아직 진행 중
  [[ -f .deploy-paused ]] && exit 0

  local sha cur
  sha=$(fetch_main)
  cur=$(env_value IMAGE_TAG .image.env)
  [[ "$sha" == "$cur" ]] && exit 0
  if grep -qxF "$sha" .deploy-failed 2>/dev/null; then exit 0; fi   # 실패한 커밋은 재시도 안 함

  ci_passed "$sha" || { notify_once "ci-$sha" "⏳ main ${sha:0:7}: CI 성공 대기 중"; exit 0; }

  if [[ "$DEPLOY_APPROVAL" == manual && ! -f "approvals/$sha" ]]; then
    notify_once "approval-$sha" "✋ main ${sha:0:7}: CI 통과, 승인 대기 → ./deployer.sh approve ${sha:0:7}"
    exit 0
  fi

  notify "🚀 배포 시작: ${sha:0:7} (현재 ${cur:0:7})"
  install_deploy_files "$sha"
  if ! build_image "$sha"; then
    echo "$sha" >> .deploy-failed
    notify "❌ 빌드 실패: ${sha:0:7} (운영 변경 없음)"; exit 1
  fi
  if bash ./deploy.sh "$LOCAL_IMAGE" "$sha"; then
    notify "✅ 배포 성공: ${sha:0:7}"
  else
    echo "$sha" >> .deploy-failed
    notify "❌ 배포 실패: ${sha:0:7} → 현재 $(env_value IMAGE_TAG .image.env | cut -c1-7) 운영 중. 로그: journalctl -u ${PROJECT_NAME}-deployer"
    exit 1
  fi
}

cmd_status() {
  local main
  main=$(fetch_main)
  echo "모드        : $DEPLOY_APPROVAL"
  echo "운영 중     : $(env_value IMAGE_TAG .image.env)"
  echo "main 최신   : $main"
  if ci_passed "$main"; then echo "CI          : 성공"; else echo "CI          : 미완료/실패"; fi
  [[ -f "approvals/$main" ]] && echo "승인        : 완료"
  grep -qxF "$main" .deploy-failed 2>/dev/null && echo "주의        : 이 커밋은 배포 실패 기록이 있어 재시도하지 않음 (resume 으로 초기화)"
  [[ -f .deploy-paused ]] && echo "일시정지    : $(cat .deploy-paused)"
  [[ -f .deploy-state ]] && { echo "--- 마지막 배포 단계"; cat .deploy-state; }
  return 0
}

case "${1:-}" in
  run)     cmd_run ;;
  status)  cmd_status ;;
  approve) sha=$(resolve_sha "${2:?usage: deployer.sh approve <sha|latest>}")
           mkdir -p approvals && date -Is > "approvals/$sha" && log "승인: ${sha:0:7} (다음 실행 때 배포)" ;;
  pause)   echo "$(date -Is) ${2:-수동 일시정지}" > .deploy-paused && log "자동 배포 일시정지" ;;
  resume)  rm -f .deploy-paused .deploy-failed .deployer-seen && log "자동 배포 재개 (실패 기록 초기화)" ;;
  build)   exec 8>.deployer.lock; flock 8; sha=$(resolve_sha "${2:?usage: deployer.sh build <sha>}"); build_image "$sha"; log "준비됨: $LOCAL_IMAGE:$sha" ;;
  *)       sed -n '2,12p' "$0"; exit 1 ;;
esac
````

### `deploy/git-askpass.sh`

````bash
#!/bin/sh
# git 이 HTTPS 인증을 물을 때 토큰을 파일에서 읽어 응답 (토큰이 명령행/프로세스 목록에 노출되지 않음)
case "$1" in
  Username*) echo x-access-token ;;
  *) cat "${DEPLOYER_TOKEN_FILE:?}" ;;
esac
````

### `deploy/.deployer.env.example`

````text
# 운영 서버의 PROD_APP_DIR 에 .deployer.env 로 복사 (비밀값 아님)
# 토큰은 별도 파일 .github-token 에 저장 (chmod 600)

# owner/repo
GITHUB_REPO=your-name/your-repo
# CI 워크플로 파일 이름 (.github/workflows/ 아래)
WORKFLOW_FILE=ci.yml

# auto   : main 에 새 커밋 + CI 성공 → 자동 배포 (머지 = 배포)
# manual : CI 성공 후 사람이 `./deployer.sh approve latest` 해야 배포 (Claude 가 닿지 않는 승인 관문)
DEPLOY_APPROVAL=auto

# (선택) 배포 시작/성공/실패/승인 대기 알림. ntfy 토픽 URL 등 POST 받는 주소
#   예) https://ntfy.sh/<추측하기 어려운 긴 토픽명>
NOTIFY_URL=

# (선택) 운영 서버에서 docker build 시 추가 옵션 (사내 프록시 등)
#   예) --network host --build-arg HTTPS_PROXY=http://proxy.internal:3128
DOCKER_BUILD_OPTS=
````

### `deploy/systemd/myapp-deployer.service`

````ini
# /etc/systemd/system/myapp-deployer.service  (경로·계정·이름은 프로젝트에 맞게)
[Unit]
Description=myapp pull deployer (main → build → deploy)
After=docker.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
User=deploy
WorkingDirectory=/srv/myapp
ExecStart=/srv/myapp/deployer.sh run
TimeoutStartSec=30min
````

### `deploy/systemd/myapp-deployer.timer`

````ini
# /etc/systemd/system/myapp-deployer.timer
# 활성화: sudo systemctl daemon-reload && sudo systemctl enable --now myapp-deployer.timer
# 로그:   journalctl -u myapp-deployer -f
[Unit]
Description=Check main for new commits every minute

[Timer]
OnBootSec=2min
OnUnitInactiveSec=60s

[Install]
WantedBy=timers.target
````

### `deploy/docker-compose.prod.yml`

````yaml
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
````

### `deploy/deploy.sh`

````bash
#!/usr/bin/env bash
# 운영 서버에서 실행 (보통 deployer.sh 가 호출. 레지스트리 이미지로 직접 호출도 가능)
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
if docker image inspect "$NEW_IMAGE_NAME:$NEW_TAG" >/dev/null 2>&1; then
  log "4/7 이미지: 로컬 빌드본 사용 ($NEW_IMAGE_NAME:${NEW_TAG:0:7})"
else
  log "4/7 이미지 pull: $NEW_IMAGE_NAME:$NEW_TAG"
  compose "$NEW_ENV" pull app || { log "pull 실패 → 배포 중단 (운영 변경 없음)"; exit 1; }
fi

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
# (정리 단계 실패가 배포 실패로 보고되지 않도록 || true)
ls -1t backups/db_*.sql.gz | tail -n +"$((KEEP_BACKUPS + 1))" | xargs -r rm -- || true
find backups -name 'db_*.sql.gz' -mtime +"$KEEP_BACKUP_DAYS" -delete
docker images "$NEW_IMAGE_NAME" --format '{{.Tag}}' \
  | { grep -vxF -e "$NEW_TAG" -e "${PREV_TAG:-__none__}" -e latest -e '<none>' || true; } \
  | tail -n +"$((KEEP_IMAGES - 1))" \
  | while read -r old; do docker rmi "$NEW_IMAGE_NAME:$old" >/dev/null 2>&1 || true; done
docker image prune -f >/dev/null
log "✅ 배포 성공: $NEW_TAG (이전: ${PREV_TAG:-없음})"
````

### `deploy/lib.sh`

````bash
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
````

### `deploy/rollback.sh`

````bash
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
: "${IMAGE_NAME_VAL:?이미지 이름을 알 수 없습니다. ROLLBACK_IMAGE_NAME=local/<project> ./rollback.sh ... 로 실행}"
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

# Pull 배포기가 곧바로 main 을 다시 배포하지 않도록 자동 배포를 먼저 일시정지
if [[ -x ./deployer.sh ]]; then
  echo "$(date -Is) rollback.sh 로 ${TAG:0:7} 롤백 (재개: ./deployer.sh resume)" > .deploy-paused
  log "자동 배포 일시정지됨. 문제를 고친 커밋이 main 에 올라가면 ./deployer.sh resume"
fi

acquire_lock
ENV_FILE=.image.env.rollback
trap 'rm -f "$ENV_FILE"' EXIT
write_image_env "$ENV_FILE" "$IMAGE_NAME_VAL" "$TAG"
assert_image "$ENV_FILE" "$IMAGE_NAME_VAL:$TAG"

if ! docker image inspect "$IMAGE_NAME_VAL:$TAG" >/dev/null 2>&1; then
  if [[ "$IMAGE_NAME_VAL" == local/* && -x ./deployer.sh ]]; then
    log "로컬에 이미지가 없어 해당 커밋을 다시 빌드합니다"
    ./deployer.sh build "$TAG"
  else
    log "로컬에 이미지가 없어 pull 합니다"
    compose "$ENV_FILE" pull app
  fi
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
````

### `deploy/db-roles.sql`

````sql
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
````

### `deploy/.env.prod.example`

````text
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
````

### `Dockerfile`

````dockerfile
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
````

### `.dockerignore`

````text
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
````

### `.gitignore`

````text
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
````

### `.env.dev.example`

````text
# cp .env.dev.example .env.dev  (개발 서버에만 둠, 커밋 금지)
APP_ENV=development

# 프로젝트마다 다르게: compose 프로젝트/볼륨 이름과 포트가 겹치지 않도록
#   예) chatbot 8101/15431, agent 8102/15432 ...
PROJECT_NAME=myapp
DB_PORT=5433

# 폰 미리보기 시 Tailscale IP 로 변경 (예: 100.x.y.z)
APP_BIND=127.0.0.1
APP_PORT=8000

# `id -u` / `id -g` 결과. rootless Docker 면 0 / 0 (new-project 가 자동 설정)
DEV_UID=1000
DEV_GID=1000

POSTGRES_USER=myapp_dev
POSTGRES_PASSWORD=dev_password_change_me
POSTGRES_DB=myapp_dev
DATABASE_URL=postgresql+psycopg://myapp_dev:dev_password_change_me@db:5432/myapp_dev
# make test 전용 DB (db/init 스크립트가 자동 생성, 테스트마다 초기화됨)
TEST_DATABASE_URL=postgresql+psycopg://myapp_dev:dev_password_change_me@db:5432/myapp_dev_test
````

### `Makefile`

````makefile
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
````

### `scripts/dev-reset.sh`

````bash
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
````

### `db/init/01-create-test-db.sh`

````bash
#!/bin/sh
# 개발 Postgres 최초 생성 시 1회 실행: 테스트 전용 DB <POSTGRES_DB>_test 생성
set -eu
psql -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "CREATE DATABASE \"${POSTGRES_DB}_test\" OWNER \"$POSTGRES_USER\";"
````

### `db/seed.sql`

````sql
-- 개발 DB 더미 데이터 (마이그레이션 이후 make dev-reset 이 적용)
INSERT INTO items (name) VALUES ('샘플 아이템 1'), ('샘플 아이템 2'), ('샘플 아이템 3');
````

### `.claude/settings.json`

````json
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
      "Bash(gh pr merge:*)",
      "Bash(git push origin HEAD:refs/heads/main:*)",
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
````

### `requirements.txt`

````text
fastapi==0.115.*
uvicorn[standard]==0.32.*
sqlalchemy==2.0.*
psycopg[binary]==3.2.*
alembic==1.14.*
````

### `requirements-dev.txt`

````text
pytest==8.*
httpx==0.28.*
````

### `pytest.ini`

````ini
[pytest]
testpaths = tests
pythonpath = .
addopts = -q -p no:cacheprovider
````

### `app/main.py`

````python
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
````

### `alembic.ini`

````ini
[alembic]
script_location = alembic
# DB 접속 정보는 환경변수 DATABASE_URL 에서 읽습니다 (alembic/env.py)
````

### `alembic/env.py`

````python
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
````

### `alembic/script.py.mako`

````mako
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
````

### `alembic/versions/0001_create_items.py`

````python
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
````

### `tests/conftest.py`

````python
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
````

### `tests/test_api.py`

````python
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
````
