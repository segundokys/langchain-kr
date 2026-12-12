# FastAPI + PostgreSQL 개발/운영 분리 & 자동 배포 템플릿

개발 서버(미니 PC)에서 Claude Code로 개발하고 테스트한 뒤, `main` 브랜치에 머지하면 운영 서버에 자동 배포되는 템플릿입니다.

```text
PR 생성   → GitHub Actions: 마이그레이션(up/down/up) 검증 + pytest
main 머지 → 테스트 → GHCR 이미지 빌드(커밋 SHA 태그)
          → 운영 서버: DB 백업 → 이미지 pull → alembic upgrade → 앱 교체
          → /health 버전 확인 → 실패 시 이전 이미지로 자동 롤백
```

## 구조

```text
.
├── .github/workflows/deploy.yml   # CI/CD
├── .claude/settings.json          # Claude Code 위험 명령 차단 (main 직접 push, .env.prod 읽기 등)
├── docker-compose.dev.yml         # 개발: 핫 리로드 + 개발 DB(127.0.0.1:5433)
├── deploy/                        # ← 이 폴더 내용만 운영 서버로 복사됨
│   ├── docker-compose.prod.yml    # 운영: GHCR 이미지 + DB 포트 비공개 + 내부망 격리
│   ├── deploy.sh                  # 백업·마이그레이션·교체·헬스체크·자동 롤백
│   ├── rollback.sh                # 수동 롤백 (앱 / 앱+DB)
│   └── .env.prod.example
├── scripts/dev-reset.sh           # 개발 DB 초기화 + 시드
├── Makefile                       # make dev-up / test / dev-reset ...
├── Dockerfile
├── app/  alembic/  tests/  db/seed.sql
├── .env.dev.example
└── requirements*.txt
```

> 프레임워크를 바꿀 경우, `Dockerfile`, 마이그레이션 명령(`deploy.sh`의 `alembic upgrade head`), `/health` 엔드포인트만 맞추면 나머지는 그대로 사용할 수 있습니다.
> 앱은 응답에 버전(`APP_VERSION`)을 담아 `/health`를 제공해야 합니다.

---

## 1. 개발 서버 (미니 PC)

```bash
cp .env.dev.example .env.dev     # DEV_UID/DEV_GID 를 `id -u`/`id -g` 값으로
make dev-up                      # 빌드 + 기동 + 마이그레이션 → http://127.0.0.1:8000
make test                        # 개발 DB로 pytest
make dev-reset                   # DB를 망가뜨렸을 때: 볼륨 삭제 → 마이그레이션 → 시드
make revision m="add users"      # 새 마이그레이션 파일 생성
make psql                        # 개발 DB 콘솔
```

- **폰에서 미리보기:** `.env.dev`의 `APP_BIND`를 미니 PC의 Tailscale IP(`100.x.y.z`)로 바꾸고 `make dev-up`을 실행합니다. 그다음 폰에서 `http://100.x.y.z:8000`에 접속합니다.
- `tests/conftest.py`는 `DATABASE_URL`의 호스트가 `db`, `localhost`, `127.0.0.1`이 아니면 테스트를 거부합니다. 운영 DB를 테스트로 건드리는 사고를 막기 위한 장치입니다.

## 2. 운영 서버 최초 준비 (1회)

```bash
# 배포 전용 계정 (docker 그룹)
sudo useradd -m -s /bin/bash deploy && sudo usermod -aG docker deploy
sudo mkdir -p /srv/myapp && sudo chown deploy: /srv/myapp

# 배포용 SSH 키 (로컬 또는 안전한 곳에서 생성 → 공개키만 서버에)
ssh-keygen -t ed25519 -f deploy_key -N "" -C "github-actions-deploy"
# deploy_key.pub → /home/deploy/.ssh/authorized_keys

# 운영 비밀값: 서버에서 직접 작성 (Git / 개발 서버 / Claude Code 에 두지 않음)
sudo -u deploy vi /srv/myapp/.env.prod   # deploy/.env.prod.example 참고
chmod 600 /srv/myapp/.env.prod
```

`docker compose` v2.17 이상과 `curl`이 필요합니다. compose 파일과 스크립트는 배포 때마다 Actions가 복사하므로 직접 올리지 않아도 됩니다.

## 3. GitHub 설정

**Settings → Environments → `production`** 을 만들고 아래 secret을 등록합니다. **Required reviewers**를 켜면 배포 직전에 폰의 GitHub 앱에서 승인할 수 있습니다.

| Secret | 예시 | 설명 |
|---|---|---|
| `PROD_HOST` | `203.0.113.10` | 운영 서버 주소 |
| `PROD_USER` | `deploy` | 배포 계정 |
| `PROD_SSH_KEY` | `-----BEGIN OPENSSH PRIVATE KEY-----...` | `deploy_key` 개인키 |
| `PROD_SSH_PORT` | `22` | 생략하면 22 |
| `PROD_APP_DIR` | `/srv/myapp` | `.env.prod`가 있는 경로 |

**Settings → Branches**에서 `main`에 branch protection을 겁니다. PR 필수, `test` 체크 통과 필수로 설정합니다.
운영 서버가 Tailscale 안에만 있다면 `deploy.yml`의 Tailscale 단계 주석을 해제합니다.

## 4. 롤백

`deploy.sh`는 헬스체크에 실패하면 **앱을 이전 이미지로 자동 복구**합니다. 다만 DB 마이그레이션은 되돌리지 않습니다. 운영 서버에서 수동 롤백은 다음과 같이 합니다.

```bash
cd /srv/myapp
ls backups/                                        # 배포 직전 자동 백업 (최근 14개)
./rollback.sh <이전_커밋_SHA>                       # 앱만 되돌리기
./rollback.sh <이전_커밋_SHA> backups/db_xxx.sql.gz # 앱 + DB 되돌리기 ('restore' 입력 확인)
```

DB 복원 전에는 현재 DB를 `backups/db_*_before-rollback.sql.gz`로 한 번 더 백업합니다.
**복원하면 백업 시점 이후에 생긴 데이터는 사라집니다.**

## 주의사항

- **마이그레이션은 하위 호환이 되게 작성하세요** (expand → contract). 컬럼 삭제나 이름 변경을 한 번의 배포로 하지 말고, 추가 → 코드 전환 → 다음 배포에서 삭제 순서로 나눕니다. 그래야 자동 롤백된 이전 앱이 새 스키마에서도 동작합니다.
- `GITHUB_TOKEN`은 배포 job이 끝나면 만료됩니다. 운영 서버에서 나중에 직접 `docker pull`하려면(로컬에 없는 오래된 이미지로 롤백할 때 등) `read:packages` 권한만 가진 PAT로 `docker login ghcr.io`를 해 두세요. 직전 버전 이미지들은 서버에 남아 있으므로 보통은 필요 없습니다.
- `.claude/settings.json`의 deny 규칙은 실수를 막는 장치일 뿐입니다. 실제 보호는 **운영 비밀값이 개발 서버에 없다는 사실**과 **branch protection**이 담당합니다.
- 운영 DB 백업은 같은 서버에만 저장됩니다. 서버 장애에 대비하려면 `backups/`를 외부 저장소(S3, NAS 등)로 주기적으로 복사하세요.
