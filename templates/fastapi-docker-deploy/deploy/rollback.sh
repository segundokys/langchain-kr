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
