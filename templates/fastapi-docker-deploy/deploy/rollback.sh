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
