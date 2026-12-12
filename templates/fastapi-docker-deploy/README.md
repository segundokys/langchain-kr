# FastAPI + PostgreSQL 개발/운영 분리 & 자동 배포 템플릿 (v1.1)

자세한 설명은 [`../VIBE-CODING-DEV-ENV-GUIDE.md`](../VIBE-CODING-DEV-ENV-GUIDE.md)를 참고하세요.

```text
PR        → alembic head 검사 · upgrade/downgrade/upgrade · pytest
main 머지 → 테스트 → 이미지 빌드 → 빌드 이미지 smoke test → GHCR push
          → 운영: 잠금 → DB 역할 보장 → 백업 → pull → migrate(migrator 계정)
                  → 앱 교체 → /health 버전 확인 → 실패 시 이전 이미지로 자동 롤백
```

## 개발 서버 (미니 PC)

```bash
cp .env.dev.example .env.dev   # PROJECT_NAME / APP_PORT / DB_PORT / DEV_UID / DEV_GID
make dev-up                    # 빌드 + 기동 + 마이그레이션
make test                      # 테스트 전용 DB(<DB>_test) 초기화 후 pytest. 개발 DB 무변경
make dev-reset                 # 이 프로젝트 DB 볼륨만 초기화 + 시드
make revision m="설명"
```

## 운영 서버 (PROD_APP_DIR, 1회 준비)

- `deploy/.env.prod.example`을 보고 `.env.db`, `.env.migrate`, `.env.app` 세 파일을 **서버에서 직접** 작성한 뒤 `chmod 600`
- GitHub `production` Environment Secrets: `PROD_HOST`, `PROD_USER`, `PROD_SSH_KEY`, `PROD_SSH_FINGERPRINT`, `PROD_SSH_PORT`, `PROD_APP_DIR`
- compose 파일과 스크립트는 배포 때마다 자동으로 복사됩니다.

## 롤백

```bash
./rollback.sh <이전_SHA>                         # 앱만
./rollback.sh <이전_SHA> backups/db_….sql.gz     # 앱 + DB (시험 복원 → 안전 백업 → 단일 트랜잭션 복원)
```

서버에서 compose를 직접 쓸 때는 다음처럼 실행합니다(셸 변수가 `--env-file`보다 우선하기 때문).

```bash
env -u IMAGE_TAG -u IMAGE_NAME docker compose --env-file .image.env -f docker-compose.prod.yml ps
```
