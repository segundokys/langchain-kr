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
