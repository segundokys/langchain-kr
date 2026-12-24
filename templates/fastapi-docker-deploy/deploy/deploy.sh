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
