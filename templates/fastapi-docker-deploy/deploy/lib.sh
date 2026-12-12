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
