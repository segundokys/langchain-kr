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
