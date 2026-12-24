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
