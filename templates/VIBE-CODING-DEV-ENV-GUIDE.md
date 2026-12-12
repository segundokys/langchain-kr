# Claude Code 원격 바이브 코딩 개발 환경 가이드

> 미니 PC 개발 서버 · 개발 DB 격리 · main 머지 시 운영 서버 자동 배포
>
> 기준 스택은 FastAPI + Alembic + PostgreSQL + Docker Compose + GitHub Actions(GHCR)입니다.
> 템플릿 소스: `templates/fastapi-docker-deploy/`

---

## 목차

1. [목표와 핵심 원칙](#1-목표와-핵심-원칙)
2. [전체 아키텍처](#2-전체-아키텍처)
3. [미니 PC 개발 서버 구성](#3-미니-pc-개발-서버-구성)
4. [DB 환경 분리 전략](#4-db-환경-분리-전략)
5. [배포 파이프라인](#5-배포-파이프라인)
6. [Claude Code 안전장치](#6-claude-code-안전장치)
7. [템플릿 사용법](#7-템플릿-사용법)
8. [운영 서버 및 GitHub 설정](#8-운영-서버-및-github-설정)
9. [롤백 절차](#9-롤백-절차)
10. [주의사항](#10-주의사항)
11. [구축 체크리스트](#11-구축-체크리스트)
12. [부록: 템플릿 전체 소스](#12-부록-템플릿-전체-소스)

---

## 1. 목표와 핵심 원칙

**목표:** 스마트폰, 노트북, 회사 PC 등 어디서든 Claude Code에 개발을 지시하고, 실제 개발 DB로 테스트한 뒤, 승인하면 운영 서버까지 배포합니다.

| # | 원칙 | 설명 |
|---|---|---|
| 1 | **코드 실행은 미니 PC에서** | 폰과 노트북은 리모컨 역할만 합니다. 어느 기기로 접속해도 같은 환경과 같은 세션입니다. |
| 2 | **Git이 유일한 진실** | Claude는 브랜치에서 작업하고 PR을 만드는 데까지만 합니다. 운영 반영은 사람이 PR을 머지하는 순간에만 일어납니다. |
| 3 | **DB 환경 분리** | 개발 DB와 운영 DB를 완전히 분리합니다. 운영 DB 접속 정보는 미니 PC에 두지 않습니다. |
| 4 | **안전은 인프라로 강제** | `CLAUDE.md`와 deny 규칙은 보조 장치입니다. 실제 보호는 비밀값 분리, DB 권한, branch protection이 담당합니다. |

---

## 2. 전체 아키텍처

```text
[스마트폰 / 노트북 / 회사 PC]
        │  Claude 앱 (Remote Control) · SSH(Tailscale) · 브라우저 미리보기
        ▼
┌──────────────────────── 미니 PC (개발 서버, 24시간) ────────────────────────┐
│  tmux ─ Claude Code (remote-control)                                       │
│  docker-compose.dev.yml                                                    │
│    ├─ app : FastAPI --reload (소스 볼륨 마운트)                              │
│    └─ db  : PostgreSQL (개발 전용, 127.0.0.1:5433)                           │
│  .env.dev 만 존재 (운영 비밀값 없음)                                         │
└────────────────────────────────┬───────────────────────────────────────────┘
                                 │ git push (feature 브랜치) → PR
                                 ▼
┌──────────────────────────── GitHub ────────────────────────────────────────┐
│  PR        → test (임시 Postgres, alembic up/down/up, pytest)              │
│  main 머지 → test → build-and-push (GHCR, 커밋 SHA 태그)                     │
│            → deploy (environment: production, 승인 가능)                    │
│  운영 비밀값: GitHub Environment Secrets                                     │
└────────────────────────────────┬───────────────────────────────────────────┘
                                 │ scp(deploy/*) + ssh(deploy.sh)
                                 ▼
┌──────────────────────────── 운영 서버 ─────────────────────────────────────┐
│  deploy.sh: DB 백업 → 이미지 pull → alembic upgrade → 앱 교체                │
│             → /health 버전 확인 → 실패 시 이전 이미지로 자동 롤백              │
│  docker-compose.prod.yml                                                   │
│    ├─ app : 127.0.0.1:8000 (Nginx/Caddy 뒤)                                 │
│    └─ db  : 포트 없음, internal 네트워크 (인터넷 차단)                         │
│  .env.prod (chmod 600, 서버에서 수동 작성)                                   │
└────────────────────────────────────────────────────────────────────────────┘
```

---

## 3. 미니 PC 개발 서버 구성

### 3-1. 권장 사양

| 항목 | 권장 |
|---|---|
| CPU | 8코어 이상 |
| RAM | 32GB 이상 (Kafka, Qdrant 등을 함께 띄우면 64GB) |
| 디스크 | NVMe SSD 1~2TB |
| 네트워크 | 유선 LAN, 24시간 가동 (BIOS에서 정전 후 자동 부팅 설정) |
| OS | Ubuntu 24.04 LTS |

Claude Code 자체는 GPU가 필요 없습니다.

### 3-2. 설치

```bash
# 1) 기본 도구
sudo apt update && sudo apt install -y git make curl tmux

# 2) Docker + Compose
curl -fsSL https://get.docker.com | sh
sudo usermod -aG docker "$USER"     # 재로그인 필요

# 3) Tailscale (원격 접속 + 폰 미리보기)
curl -fsSL https://tailscale.com/install.sh | sh
sudo tailscale up --ssh

# 4) Claude Code
curl -fsSL https://claude.ai/install.sh | bash
claude   # 최초 로그인
```

> 설치 명령은 바뀔 수 있으니 각 공식 문서에서 최신 명령을 확인하세요.

### 3-3. 원격 접속 방식

| 방식 | 사용 장면 | 방법 |
|---|---|---|
| **Remote Control** | 폰이나 웹에서 Claude에 지시 | 미니 PC의 tmux 안에서 `claude remote-control` 실행 후 Claude 앱의 Code 탭이나 claude.ai/code에서 접속 |
| **Tailscale SSH + tmux** | 터미널 직접 제어, 장애 복구 | 폰 SSH 앱(Termius 등)이나 노트북에서 `ssh user@minipc` 접속 후 `tmux attach` |
| **VS Code Remote-SSH** | 노트북에서 본격적인 코드 리뷰 | Tailscale IP로 Remote-SSH 연결 |
| **브라우저 미리보기** | 폰으로 화면 확인 | `.env.dev`의 `APP_BIND`를 Tailscale IP로 설정한 뒤 `http://100.x.y.z:8000` 접속 |

```bash
# 미니 PC에서: 프로젝트별 tmux 세션 + Remote Control
cd ~/projects/myapp
tmux new -s myapp
claude remote-control
# 이미 실행 중인 Claude Code 세션에서는 /remote-control 입력
```

**왜 tmux를 쓰나요?** 폰 화면이 꺼지거나 네트워크가 바뀌어도 Claude 작업이 중단되지 않습니다. SSH로 다시 붙어서 이어서 볼 수 있습니다.

### 3-4. 프로젝트 디렉터리

```text
~/projects/
├── myapp/          # 이 템플릿 기반
├── chatbot/
└── ...
```

프로젝트마다 compose `name:`, 포트(`APP_PORT`), DB 볼륨을 다르게 지정하면 여러 프로젝트를 동시에 띄울 수 있습니다.

---

## 4. DB 환경 분리 전략

| 환경 | 위치 | Claude 접근 | 용도 |
|---|---|---|---|
| **Sandbox / 개발 DB** | 미니 PC 컨테이너 | 자유 (언제든 `make dev-reset`) | 구현과 테스트, 마이그레이션 작성 |
| **CI 테스트 DB** | GitHub Actions 임시 컨테이너 | 간접 (PR) | 마이그레이션 up/down 검증, pytest |
| **(선택) Staging** | 별도 서버 | 간접 (CI/CD) | 운영과 같은 스키마로 최종 검증 |
| **운영 DB** | 운영 서버 internal 네트워크 | **차단** | 실제 데이터. 배포 파이프라인으로만 변경 |

**규칙**
- 스키마 변경은 **Alembic 마이그레이션 파일로만** 합니다. DB에 직접 DDL을 실행하지 않습니다.
- 개발 DB에는 시드 데이터나 비식별화된 샘플만 넣습니다.
- 사내 공용 개발 DB에 붙어야 한다면 **Claude 전용 계정**을 만들어 SELECT와 일부 테이블 쓰기만 허용하고, DDL 권한은 주지 않습니다.
- Kafka 토픽, Qdrant 컬렉션, Redis 같은 주변 인프라도 개발용으로 분리합니다. `.env.dev`가 운영 주소를 가리키지 않게 하세요.

---

## 5. 배포 파이프라인

```text
feature 브랜치 ──PR──▶ [test] ──리뷰/머지──▶ main
                                         │
                     ┌───────────────────┘
                     ▼
               [test] → [build-and-push] → [deploy (production)]
                                              │  (Required reviewers 켜면 승인 대기)
                                              ▼
                     운영 서버 deploy.sh
                     1. DB 기동 확인
                     2. pg_dump 백업 (최근 14개 유지)
                     3. 이미지 pull (ghcr.io/<owner>/<repo>:<sha>)
                     4. alembic upgrade head
                     5. app 컨테이너 교체
                     6. /health 의 version == sha 확인
                        ├─ 성공 → .image.env 갱신
                        └─ 실패 → 이전 이미지로 자동 롤백, exit 1
```

**핵심 포인트**
- 이미지에 커밋 SHA가 `APP_VERSION`으로 들어갑니다. 그래서 헬스체크는 "새 버전이 실제로 떠 있는지"까지 확인합니다.
- `.image.env` 파일이 현재 운영 버전을 기록합니다. 그래서 서버에서 직접 compose 명령을 써도 버전이 일관됩니다.
- 자동 롤백은 **앱만** 되돌립니다. DB는 `rollback.sh`로 수동 복원합니다.

---

## 6. Claude Code 안전장치

| 층 | 장치 | 막는 것 |
|---|---|---|
| 1 | `.env.prod`가 미니 PC에 **없음** | 운영 DB 접근 자체가 불가능 |
| 2 | GitHub branch protection | main 직접 push, 테스트 없이 머지 |
| 3 | `environment: production` + Required reviewers | 승인 없는 운영 배포 |
| 4 | `tests/conftest.py` DB 호스트 검사 | 테스트가 엉뚱한 DB에 붙는 사고 |
| 5 | `.claude/settings.json` deny/ask | main push, force push, ssh/scp, `.env.prod` 읽기 (실수 방지용) |
| 6 | `CLAUDE.md` | 작업 규칙 안내 (강제력 없음) |

**`CLAUDE.md` 예시 (프로젝트 루트)**

```markdown
# 프로젝트 규칙
- 스택: FastAPI + SQLAlchemy + Alembic + PostgreSQL 16
- 개발 환경: `make dev-up`, 테스트: `make test`, DB 초기화: `make dev-reset`
- 스키마 변경은 `make revision m="..."` 로 마이그레이션 파일을 만들고 upgrade/downgrade 모두 작성
- 컬럼 삭제/이름 변경은 한 번에 하지 말 것 (expand → contract)
- 작업은 feature 브랜치에서, 완료 시 테스트 통과 확인 후 push → PR
- main 에 직접 push 금지, 운영 서버/운영 DB 접근 금지
- 완료 보고: 변경 파일, 마이그레이션 내역, 테스트 결과, 남은 이슈
```

---

## 7. 템플릿 사용법

### 7-1. 파일 구조

```text
.
├── .github/workflows/deploy.yml   # CI/CD
├── .claude/settings.json          # Claude Code 권한 규칙
├── docker-compose.dev.yml         # 개발: 핫 리로드 + 개발 DB
├── deploy/                        # ← 이 폴더만 운영 서버로 복사됨
│   ├── docker-compose.prod.yml
│   ├── deploy.sh
│   ├── rollback.sh
│   └── .env.prod.example
├── scripts/dev-reset.sh
├── Makefile
├── Dockerfile / .dockerignore / .gitignore
├── app/main.py                    # 샘플: /health, /items
├── alembic.ini, alembic/          # env.py, versions/0001_create_items.py
├── tests/                         # conftest.py(안전장치), test_api.py
├── db/seed.sql
├── .env.dev.example
└── requirements.txt / requirements-dev.txt / pytest.ini
```

`.github/`는 저장소 **루트**에 있어야 Actions가 동작합니다. 실제 프로젝트 저장소의 루트로 복사해서 사용하세요.

### 7-2. 개발 서버 명령

```bash
cp .env.dev.example .env.dev     # DEV_UID/DEV_GID = `id -u` / `id -g`
make dev-up                      # 빌드 + 기동 + 마이그레이션 → http://127.0.0.1:8000
make test                        # 개발 DB로 pytest
make dev-reset                   # 볼륨 삭제 → 마이그레이션 → 시드
make revision m="add users"      # 마이그레이션 파일 생성
make migrate                     # alembic upgrade head
make logs / make psql
```

### 7-3. 다른 프레임워크로 바꿀 때

| 바꿀 곳 | 내용 |
|---|---|
| `Dockerfile` | 런타임과 빌드 방식 |
| `deploy/deploy.sh` 4단계 | `alembic upgrade head` → `npx prisma migrate deploy`, `python manage.py migrate` 등 |
| `/health` 엔드포인트 | 응답에 `APP_VERSION` 값을 포함 (예: `{"status":"ok","version":"<sha>"}`) |
| `deploy.yml` test job | 언어 런타임과 테스트 명령 |

---

## 8. 운영 서버 및 GitHub 설정

### 8-1. 운영 서버 최초 준비 (1회)

```bash
# 배포 전용 계정
sudo useradd -m -s /bin/bash deploy && sudo usermod -aG docker deploy
sudo mkdir -p /srv/myapp && sudo chown deploy: /srv/myapp

# 배포용 SSH 키: 공개키만 서버에 등록
ssh-keygen -t ed25519 -f deploy_key -N "" -C "github-actions-deploy"
# deploy_key.pub → /home/deploy/.ssh/authorized_keys

# 운영 비밀값: 서버에서 직접 작성
sudo -u deploy vi /srv/myapp/.env.prod     # deploy/.env.prod.example 참고
sudo chmod 600 /srv/myapp/.env.prod
```

필요 조건: Docker Compose v2.17 이상(`--wait` 사용), `curl`.
compose 파일과 스크립트는 배포 때마다 Actions가 자동으로 복사합니다.

### 8-2. GitHub 설정

**Settings → Environments → `production`**

| Secret | 예시 | 설명 |
|---|---|---|
| `PROD_HOST` | `203.0.113.10` | 운영 서버 주소 |
| `PROD_USER` | `deploy` | 배포 계정 |
| `PROD_SSH_KEY` | `-----BEGIN OPENSSH PRIVATE KEY-----...` | `deploy_key` 개인키 |
| `PROD_SSH_PORT` | `22` | 생략하면 22 |
| `PROD_APP_DIR` | `/srv/myapp` | `.env.prod`가 있는 경로 |

- **Required reviewers**를 켜면 배포 전에 GitHub 모바일 앱에서 승인할 수 있습니다.
- **Settings → Branches**에서 `main`을 보호합니다. PR 필수, `test` 체크 통과 필수로 설정합니다.
- 운영 서버가 Tailscale 안에만 있다면 `deploy.yml`의 Tailscale 단계 주석을 해제하고 `TS_OAUTH_CLIENT_ID`, `TS_OAUTH_SECRET`을 등록합니다.

### 8-3. 리버스 프록시 예시 (Caddy)

```caddyfile
myapp.example.com {
    reverse_proxy 127.0.0.1:8000
}
```

---

## 9. 롤백 절차

| 상황 | 동작 |
|---|---|
| 배포 직후 헬스체크 실패 | `deploy.sh`가 **이전 이미지로 자동 복구**합니다. DB 마이그레이션은 그대로 남습니다. |
| 배포 후 기능 문제 (스키마는 정상) | `./rollback.sh <이전_SHA>` |
| 스키마나 데이터까지 되돌려야 함 | `./rollback.sh <이전_SHA> backups/db_xxx.sql.gz` (`restore` 입력으로 확인) |

```bash
cd /srv/myapp
cat .image.env          # 현재 운영 버전
ls -lt backups/         # 배포 직전 자동 백업 (파일명에 SHA 앞 7자리)
./rollback.sh 1a2b3c4d5e6f...                              # 앱만
./rollback.sh 1a2b3c4d5e6f... backups/db_20261212_..._1a2b3c4.sql.gz   # 앱 + DB
```

- DB 복원 전에 현재 DB를 `backups/db_*_before-rollback.sql.gz`로 한 번 더 백업합니다.
- 복원할 때 public 스키마를 비운 뒤 다시 채우므로, **백업 시점 이후의 테이블과 데이터는 사라집니다.**

---

## 10. 주의사항

1. **마이그레이션은 하위 호환되게 작성하세요 (expand → contract).** 컬럼 삭제나 이름 변경은 "추가 → 코드 전환 → 다음 배포에서 삭제" 순서로 나눕니다. 그래야 자동 롤백된 이전 앱이 새 스키마에서도 동작합니다.
2. **GHCR 토큰:** 배포 job의 `GITHUB_TOKEN`은 job이 끝나면 만료됩니다. 서버에 없는 오래된 이미지로 롤백하려면 `read:packages` 권한만 가진 PAT로 미리 `docker login ghcr.io`를 해 두세요.
3. **백업 보관:** `backups/`는 운영 서버 디스크에만 있습니다. S3나 NAS로 주기적으로 복사하세요.
4. **회사 정책:** 사내 소스나 데이터가 Anthropic으로 전송되므로, 계정 유형(개인/Team/Enterprise)을 보안 담당자와 먼저 확인하세요.
5. **deny 규칙의 한계:** `.claude/settings.json`은 명령어 접두사 기준으로 매칭하므로 우회할 수 있습니다. 실제 방어는 1~3번 층(비밀값 분리, branch protection, 승인)이 담당합니다.

---

## 11. 구축 체크리스트

**1단계: 원격 개발 환경**
- [ ] 미니 PC에 Ubuntu 24.04, 24시간 가동, 정전 후 자동 부팅 설정
- [ ] Docker, Tailscale, Claude Code 설치
- [ ] tmux + `claude remote-control`로 폰에서 접속 확인
- [ ] 폰 브라우저로 Tailscale IP 미리보기 확인

**2단계: 개발과 테스트**
- [ ] 템플릿을 프로젝트 저장소 루트로 복사
- [ ] `.env.dev` 작성 후 `make dev-up`, `make test` 통과
- [ ] 프로젝트 루트에 `CLAUDE.md` 작성

**3단계: 자동 배포**
- [ ] 운영 서버에 `deploy` 계정, SSH 키, `/srv/myapp/.env.prod` 준비
- [ ] GitHub `production` Environment, Secrets 5개, Required reviewers 설정
- [ ] `main` branch protection 설정
- [ ] 리버스 프록시와 HTTPS 설정
- [ ] 작은 PR로 첫 배포 확인, 의도적인 실패로 자동 롤백 확인
- [ ] 백업 외부 복사 설정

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
    outputs:
      image_name: ${{ steps.meta.outputs.image_name }}
    steps:
      - uses: actions/checkout@v4

      - name: Image name (lowercase)
        id: meta
        run: echo "image_name=ghcr.io/${GITHUB_REPOSITORY,,}" >> "$GITHUB_OUTPUT"

      - uses: docker/setup-buildx-action@v3

      - uses: docker/login-action@v3
        with:
          registry: ghcr.io
          username: ${{ github.actor }}
          password: ${{ secrets.GITHUB_TOKEN }}

      - uses: docker/build-push-action@v6
        with:
          context: .
          push: true
          build-args: |
            APP_VERSION=${{ github.sha }}
          tags: |
            ${{ steps.meta.outputs.image_name }}:${{ github.sha }}
            ${{ steps.meta.outputs.image_name }}:latest
          cache-from: type=gha
          cache-to: type=gha,mode=max

  deploy:
    needs: build-and-push
    runs-on: ubuntu-latest
    # Settings → Environments → production 에서 Required reviewers 를 켜면 수동 승인 후 배포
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
          source: deploy/docker-compose.prod.yml,deploy/deploy.sh,deploy/rollback.sh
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
          envs: IMAGE_NAME,IMAGE_TAG,GHCR_USER,GHCR_TOKEN,PROD_APP_DIR
          command_timeout: 15m
          script: bash "$PROD_APP_DIR/deploy.sh" "$IMAGE_NAME" "$IMAGE_TAG"
```

### `docker-compose.dev.yml`

```yaml
# 개발 서버(미니 PC)용: 개발 DB + 코드 핫 리로드
# 실행: make dev-up   (내부적으로 docker compose --env-file .env.dev -f docker-compose.dev.yml ...)
name: myapp-dev

services:
  app:
    build:
      context: .
      args:
        INSTALL_DEV: "true"          # pytest 등 개발 의존성 포함
    env_file: [.env.dev]
    # 호스트 파일 소유자와 맞춰서 alembic revision 등으로 생성한 파일 권한 문제 방지
    user: "${DEV_UID:-1000}:${DEV_GID:-1000}"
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
      - "127.0.0.1:5433:5432"        # 호스트 로컬에서만 접속 (DBeaver 등), 외부 차단
    volumes:
      - dev_pgdata:/var/lib/postgresql/data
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
# IMAGE_NAME / IMAGE_TAG 는 deploy.sh 가 만드는 .image.env 로 주입됩니다.
#   docker compose --env-file .image.env -f docker-compose.prod.yml ps
name: myapp-prod

services:
  app:
    image: ${IMAGE_NAME:?IMAGE_NAME is required}:${IMAGE_TAG:?IMAGE_TAG is required}
    restart: unless-stopped
    env_file: [.env.prod]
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

  db:
    image: postgres:16-alpine
    restart: unless-stopped
    env_file: [.env.prod]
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
    internal: true    # DB 는 인터넷 송수신 불가, app 컨테이너만 접근
```

### `deploy/deploy.sh`

```bash
#!/usr/bin/env bash
# 운영 서버에서 실행 (GitHub Actions 가 SSH 로 호출)
#   ./deploy.sh <image_name> <image_tag>
# 순서: DB 기동 확인 → DB 백업 → 이미지 pull → 마이그레이션 → 앱 교체 → 헬스체크(버전 확인)
#       → 실패 시 이전 이미지로 자동 롤백
set -euo pipefail

IMAGE_NAME="${1:?usage: deploy.sh <image_name> <image_tag>}"
IMAGE_TAG="${2:?usage: deploy.sh <image_name> <image_tag>}"
APP_PORT="${APP_PORT:-8000}"
KEEP_BACKUPS="${KEEP_BACKUPS:-14}"
HEALTH_URL="http://127.0.0.1:${APP_PORT}/health"

cd "$(dirname "$0")"
CUR_ENV=.image.env          # 현재 운영 중인 버전
NEW_ENV=.image.env.new      # 이번에 배포할 버전

log() { printf '[deploy %s] %s\n' "$(date +%H:%M:%S)" "$*"; }
compose() { local envf="$1"; shift; docker compose --env-file "$envf" -f docker-compose.prod.yml "$@"; }
health_ok() {  # $1 = 기대하는 버전(커밋 SHA)
  local body
  for _ in $(seq 1 30); do
    if body=$(curl -fsS --max-time 3 "$HEALTH_URL" 2>/dev/null) && [[ "$body" == *"\"$1\""* ]]; then
      return 0
    fi
    sleep 2
  done
  return 1
}
cleanup() { rm -f "$NEW_ENV"; docker logout ghcr.io >/dev/null 2>&1 || true; }
trap cleanup EXIT

[[ -f .env.prod ]] || { log ".env.prod 가 없습니다. 운영 서버에 수동으로 생성하세요."; exit 1; }
printf 'IMAGE_NAME=%s\nIMAGE_TAG=%s\nAPP_PORT=%s\n' "$IMAGE_NAME" "$IMAGE_TAG" "$APP_PORT" > "$NEW_ENV"

if [[ -n "${GHCR_TOKEN:-}" ]]; then
  echo "$GHCR_TOKEN" | docker login ghcr.io -u "${GHCR_USER:?GHCR_USER required}" --password-stdin >/dev/null
fi

log "1/6 DB 기동 확인"
compose "$NEW_ENV" up -d --wait db

log "2/6 배포 전 DB 백업"
mkdir -p backups
BACKUP="backups/db_$(date +%Y%m%d_%H%M%S)_${IMAGE_TAG:0:7}.sql.gz"
if ! compose "$NEW_ENV" exec -T db sh -c \
     'pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" --clean --if-exists --no-owner' | gzip > "$BACKUP"; then
  rm -f "$BACKUP"; log "백업 실패 → 배포 중단"; exit 1
fi
gzip -t "$BACKUP"
log "    백업: $BACKUP ($(du -h "$BACKUP" | cut -f1))"

log "3/6 이미지 pull: $IMAGE_NAME:$IMAGE_TAG"
compose "$NEW_ENV" pull app

log "4/6 마이그레이션 (alembic upgrade head)"
compose "$NEW_ENV" run --rm --no-deps app alembic upgrade head

log "5/6 앱 컨테이너 교체"
compose "$NEW_ENV" up -d --no-deps app

log "6/6 헬스체크 ($HEALTH_URL, version=$IMAGE_TAG)"
if health_ok "$IMAGE_TAG"; then
  mv "$NEW_ENV" "$CUR_ENV"
  ls -1t backups/db_*.sql.gz | tail -n +"$((KEEP_BACKUPS + 1))" | xargs -r rm --
  docker image prune -f >/dev/null
  log "✅ 배포 성공: $IMAGE_TAG"
  exit 0
fi

log "❌ 헬스체크 실패. 최근 로그:"
compose "$NEW_ENV" logs --tail 80 app || true
if [[ -f "$CUR_ENV" ]]; then
  PREV_TAG=$(grep '^IMAGE_TAG=' "$CUR_ENV" | cut -d= -f2)
  log "이전 버전($PREV_TAG)으로 앱 자동 롤백"
  compose "$CUR_ENV" up -d --no-deps app
  if health_ok "$PREV_TAG"; then log "이전 버전 복구 완료"; else log "⚠️ 이전 버전 복구도 실패. 수동 확인 필요"; fi
fi
log "DB 는 새 마이그레이션이 적용된 상태입니다. 스키마 복구가 필요하면:"
log "  ./rollback.sh <이전_커밋_SHA> $BACKUP"
exit 1
```

### `deploy/rollback.sh`

```bash
#!/usr/bin/env bash
# 운영 서버에서 수동 실행
#   ./rollback.sh <image_tag>                     # 앱만 이전 이미지로
#   ./rollback.sh <image_tag> <backup.sql.gz>     # 앱 + DB 를 백업 시점으로
set -euo pipefail
cd "$(dirname "$0")"

TAG="${1:?usage: rollback.sh <image_tag> [backup.sql.gz]}"
BACKUP="${2:-}"
IMAGE_NAME="${IMAGE_NAME:-$(grep '^IMAGE_NAME=' .image.env 2>/dev/null | cut -d= -f2 || true)}"
: "${IMAGE_NAME:?IMAGE_NAME 을 알 수 없습니다. IMAGE_NAME=ghcr.io/<owner>/<repo> ./rollback.sh ... 로 실행}"
APP_PORT="${APP_PORT:-8000}"
ENV_FILE=.image.env.rollback

log() { printf '[rollback %s] %s\n' "$(date +%H:%M:%S)" "$*"; }
compose() { docker compose --env-file "$ENV_FILE" -f docker-compose.prod.yml "$@"; }
trap 'rm -f "$ENV_FILE"' EXIT
printf 'IMAGE_NAME=%s\nIMAGE_TAG=%s\nAPP_PORT=%s\n' "$IMAGE_NAME" "$TAG" "$APP_PORT" > "$ENV_FILE"

if ! docker image inspect "$IMAGE_NAME:$TAG" >/dev/null 2>&1; then
  log "로컬에 이미지가 없어 pull 합니다 (GHCR 로그인 필요할 수 있음)"
  compose pull app
fi

if [[ -n "$BACKUP" ]]; then
  [[ -f "$BACKUP" ]] || { log "백업 파일 없음: $BACKUP"; exit 1; }
  read -r -p "운영 DB 를 $BACKUP 내용으로 덮어씁니다. 계속하려면 'restore' 입력: " answer
  [[ "$answer" == "restore" ]] || { log "취소"; exit 1; }

  compose stop app
  SAFETY="backups/db_$(date +%Y%m%d_%H%M%S)_before-rollback.sql.gz"
  compose exec -T db sh -c 'pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" --clean --if-exists --no-owner' | gzip > "$SAFETY"
  log "현재 DB 안전 백업: $SAFETY"
  # 백업 이후에 생긴 테이블까지 지우기 위해 public 스키마를 비운 뒤 복원
  { echo 'DROP SCHEMA public CASCADE; CREATE SCHEMA public;'; gunzip -c "$BACKUP"; } \
    | compose exec -T db sh -c 'psql -q -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB"' >/dev/null
  log "DB 복구 완료"
fi

compose up -d --no-deps app
for _ in $(seq 1 30); do
  if curl -fsS --max-time 3 "http://127.0.0.1:${APP_PORT}/health" 2>/dev/null | grep -q "\"$TAG\""; then
    cp "$ENV_FILE" .image.env
    log "✅ 롤백 완료: $TAG"
    exit 0
  fi
  sleep 2
done
log "❌ 헬스체크 실패. docker compose --env-file .image.env -f docker-compose.prod.yml logs app 확인"
exit 1
```

### `deploy/.env.prod.example`

```text
# 운영 서버의 PROD_APP_DIR 에 .env.prod 로 "수동" 생성 후 chmod 600
# 이 파일의 실제 값은 Git / 개발 서버 / Claude Code 어디에도 두지 않습니다.
APP_ENV=production
# APP_VERSION 은 설정하지 마세요 (이미지에 커밋 SHA 로 내장, 배포 검증에 사용)

POSTGRES_USER=myapp
POSTGRES_PASSWORD=__CHANGE_ME_STRONG_PASSWORD__
POSTGRES_DB=myapp
DATABASE_URL=postgresql+psycopg://myapp:__CHANGE_ME_STRONG_PASSWORD__@db:5432/myapp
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
CMD ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000"]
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
	$(COMPOSE_DEV) exec -T app alembic revision -m "$(m)"

test:        ## 개발 DB 로 pytest
	$(COMPOSE_DEV) exec -T app pytest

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

compose down -v --remove-orphans
compose up -d --wait db
compose run --rm --no-deps app alembic upgrade head
compose exec -T db sh -c 'psql -q -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB"' < db/seed.sql
compose up -d app
echo "✅ 개발 DB 초기화 완료"
```

### `.claude/settings.json`

```json
{
  "permissions": {
    "deny": [
      "Read(./.env.prod)",
      "Read(./deploy/.env.prod)",
      "Bash(git push origin main:*)",
      "Bash(git push -f:*)",
      "Bash(git push --force:*)",
      "Bash(ssh:*)",
      "Bash(scp:*)"
    ],
    "ask": [
      "Bash(git push:*)",
      "Bash(make dev-reset:*)",
      "Bash(./scripts/dev-reset.sh:*)"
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


@app.get("/health")
def health():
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

### `db/seed.sql`

```sql
-- 개발 DB 더미 데이터 (마이그레이션 이후 make dev-reset 이 적용)
INSERT INTO items (name) VALUES ('샘플 아이템 1'), ('샘플 아이템 2'), ('샘플 아이템 3');
```

### `tests/conftest.py`

```python
"""테스트가 운영 DB 를 건드리지 못하게 하는 안전장치."""
import os
from urllib.parse import urlparse

import pytest

ALLOWED_DB_HOSTS = {"localhost", "127.0.0.1", "db"}


def pytest_configure(config):
    if os.getenv("APP_ENV") == "production":
        pytest.exit("APP_ENV=production 에서는 테스트를 실행할 수 없습니다.", returncode=2)
    host = urlparse(os.environ.get("DATABASE_URL", "")).hostname
    if host not in ALLOWED_DB_HOSTS:
        pytest.exit(f"테스트 DB 호스트 '{host}' 는 허용 목록 {sorted(ALLOWED_DB_HOSTS)} 에 없습니다.", returncode=2)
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
