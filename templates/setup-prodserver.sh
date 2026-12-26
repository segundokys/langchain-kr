#!/usr/bin/env bash
# 운영 서버 설치 스크립트 (Ubuntu 24.04 LTS) — Pull 배포 (GitHub Free + 비공개 저장소)
#
#   sudo ./setup-prodserver.sh --app myapp --repo owner/repo [옵션]
#
# 하는 일 (여러 번 실행해도 안전: 이미 있는 비밀값·설정·토큰은 덮어쓰지 않음)
#   1) 기본 패키지        git curl jq openssl util-linux(flock) unattended-upgrades
#   2) Docker Engine     공식 apt 저장소 (compose v2.17+ 확인)
#   3) 배포 계정          기본 deploy (sudo 없음, docker 그룹 = 이 서버에서만 배포 권한)
#   4) 앱 폴더            /srv/<app> (700): deployer.sh, lib.sh, git-askpass.sh
#   5) .deployer.env     저장소, CI 워크플로, 승인 모드, 알림
#   6) 운영 비밀값        .env.db / .env.migrate / .env.app 을 이 서버에서 랜덤 비밀번호로 생성 (600)
#                        → 값은 화면에 출력하지 않고, Git·개발 서버·Claude 어디에도 없음
#   7) GitHub 토큰        읽기 전용 fine-grained PAT 를 화면에 보이지 않게 입력받아 .github-token (600)
#                        → git 읽기 + Actions API 권한을 실제로 확인
#   8) systemd           <app>-deployer.service / .timer (1분마다 main 확인)
#   9) (선택) Caddy      --domain 이 있으면 HTTPS 리버스 프록시 (인증서 자동)
#  10) (선택) Tailscale  --tailscale
#  11) (선택) 방화벽      --firewall: SSH, tailscale0, (도메인 있으면) 80/443 만 허용
#  12) 자동 보안 업데이트
#
# 필수
#   --app <이름>            프로젝트 이름 = PROJECT_NAME (소문자·숫자·하이픈). 서비스/DB 이름에 사용
#   --repo <owner/repo>     GitHub 저장소
# 옵션
#   --dir <경로>            앱 폴더 (기본 /srv/<app>)
#   --port <포트>           앱이 127.0.0.1 에 열 포트 (기본 8000, 한 서버에 여러 앱이면 다르게)
#   --approval <모드>       auto (기본) | manual (사람이 ./deployer.sh approve 해야 배포)
#   --domain <도메인>       Caddy 로 https://<도메인> → 127.0.0.1:<port>
#   --notify <URL>          배포 알림 주소 (ntfy 토픽 URL 등)
#   --user <계정>           배포 계정 (기본 deploy)
#   --workflow <파일>       CI 워크플로 파일 (기본 ci.yml)
#   --tailscale             Tailscale 설치 + 로그인 (TS_AUTHKEY 환경변수 있으면 비대화식)
#   --firewall              ufw 활성화
#   --no-start              타이머를 켜지 않음 (설치만)
#   --update-deployer       이미 설치된 deployer.sh / lib.sh / git-askpass.sh 를 키트 버전으로 교체
#   --skip <단계,...>       base,docker,updates
#   -y, --yes               확인 질문 없이 진행 (토큰은 GITHUB_TOKEN_FILE 로 전달하거나 나중에 등록)
#   -h, --help
#
# 환경변수
#   GITHUB_TOKEN_FILE   토큰이 든 파일 경로 (비대화식 설치용. 복사 후 원본은 직접 삭제하세요)
#   TS_AUTHKEY          Tailscale auth key
set -euo pipefail

KIT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEPLOY_SRC="$KIT_DIR/fastapi-docker-deploy/deploy"
APP="" REPO="" DIR="" PORT=8000 APPROVAL=auto DOMAIN="" NOTIFY="" DUSER=deploy WORKFLOW=ci.yml
TAILSCALE=0 FIREWALL=0 START=1 UPDATE_DEPLOYER=0 ASSUME_YES=0 SKIP=","
GITHUB_API="${GITHUB_API:-https://api.github.com}"          # 테스트/GHE 용으로만 변경
GIT_REMOTE_URL="${GIT_REMOTE_URL:-}"

usage() { sed -n '2,46p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }
while [[ $# -gt 0 ]]; do
  case "$1" in
    --app) APP="${2:?}"; shift ;;
    --repo) REPO="${2:?}"; shift ;;
    --dir) DIR="${2:?}"; shift ;;
    --port) PORT="${2:?}"; shift ;;
    --approval) APPROVAL="${2:?}"; shift ;;
    --domain) DOMAIN="${2:?}"; shift ;;
    --notify) NOTIFY="${2:?}"; shift ;;
    --user) DUSER="${2:?}"; shift ;;
    --workflow) WORKFLOW="${2:?}"; shift ;;
    --tailscale) TAILSCALE=1 ;;
    --firewall) FIREWALL=1 ;;
    --no-start) START=0 ;;
    --update-deployer) UPDATE_DEPLOYER=1 ;;
    --skip) SKIP=",${2:?},"; shift ;;
    -y|--yes) ASSUME_YES=1 ;;
    -h|--help) usage 0 ;;
    *) echo "알 수 없는 옵션: $1" >&2; usage 1 ;;
  esac
  shift
done

STEP=0; WARNINGS=(); NEXT_STEPS=()
step()  { STEP=$((STEP + 1)); printf '\n\033[1;34m[%d] %s\033[0m\n' "$STEP" "$*"; }
info()  { printf '    %s\n' "$*"; }
ok()    { printf '    \033[32m✔\033[0m %s\n' "$*"; }
warn()  { printf '    \033[33m⚠\033[0m %s\n' "$*"; WARNINGS+=("$*"); }
die()   { printf '\n\033[31m✘ %s\033[0m\n' "$*" >&2; exit 1; }
skipped() { [[ "$SKIP" == *",$1,"* ]]; }
has_systemd() { [[ -d /run/systemd/system ]]; }
apt_install() { DEBIAN_FRONTEND=noninteractive apt-get install -y -q "$@" >/dev/null; }

# ── 0. 입력 검증 ──────────────────────────────────────────────────────────
[[ $EUID -eq 0 ]] || die "sudo 로 실행하세요"
[[ -n "$APP" && -n "$REPO" ]] || { echo "--app 과 --repo 는 필수입니다" >&2; usage 1; }
[[ "$APP" =~ ^[a-z][a-z0-9-]{1,30}$ ]] || die "--app: 소문자로 시작, 소문자·숫자·하이픈 2~31자"
[[ "$REPO" =~ ^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$ ]] || die "--repo: owner/repo 형식"
[[ "$PORT" =~ ^[0-9]+$ ]] && (( PORT >= 1024 && PORT <= 65535 )) || die "--port: 1024~65535"
[[ "$APPROVAL" == auto || "$APPROVAL" == manual ]] || die "--approval 은 auto 또는 manual"
[[ "$DUSER" =~ ^[a-z_][a-z0-9_-]{0,30}$ ]] || die "--user 이름이 올바르지 않습니다"
[[ -z "$DOMAIN" || "$DOMAIN" =~ ^[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] || die "--domain 형식이 올바르지 않습니다"
[[ -z "$NOTIFY" || "$NOTIFY" =~ ^https:// ]] || die "--notify 는 https:// 주소"
DIR="${DIR:-/srv/$APP}"
[[ "$DIR" == /* && "$DIR" != / ]] || die "--dir 은 절대 경로"
for f in deployer.sh lib.sh git-askpass.sh systemd/myapp-deployer.service systemd/myapp-deployer.timer; do
  [[ -f "$DEPLOY_SRC/$f" ]] || die "키트 파일이 없습니다: $DEPLOY_SRC/$f (압축을 푼 templates 폴더에서 실행하세요)"
done
. /etc/os-release
[[ "${ID:-}" == ubuntu ]] || die "Ubuntu 전용입니다 (현재: ${PRETTY_NAME:-unknown})"
[[ "${VERSION_ID:-}" == 24.04 ]] || warn "Ubuntu 24.04 기준입니다 (현재 ${VERSION_ID:-?})"
has_systemd || warn "systemd 가 없습니다. 서비스 등록/시작은 건너뜁니다."
SVC="${APP}-deployer"
DB="${APP//-/_}"

cat <<EOF

운영 서버 설치
  앱 / 저장소     : $APP / $REPO  (워크플로 $WORKFLOW)
  폴더 / 계정     : $DIR / $DUSER
  앱 포트         : 127.0.0.1:$PORT
  승인 모드       : $APPROVAL
  도메인 (Caddy)  : ${DOMAIN:-없음}
  Tailscale / 방화벽 : $([[ $TAILSCALE -eq 1 ]] && echo 설치 || echo 안 함) / $([[ $FIREWALL -eq 1 ]] && echo 켬 || echo 변경 안 함)
EOF
if [[ $ASSUME_YES -eq 0 ]]; then
  read -r -p "진행할까요? [y/N] " ans
  [[ "$ans" == [yY]* ]] || die "취소했습니다"
fi
ARCH="$(dpkg --print-architecture)"; CODENAME="${UBUNTU_CODENAME:-$VERSION_CODENAME}"

# ── 1. 기본 패키지 ────────────────────────────────────────────────────────
if ! skipped base; then
  step "기본 패키지"
  apt-get update -q >/dev/null
  apt_install sudo ca-certificates curl gnupg git jq openssl util-linux unattended-upgrades
  ok "설치 완료"
fi

# ── 2. Docker ─────────────────────────────────────────────────────────────
if ! skipped docker; then
  step "Docker Engine"
  if command -v docker >/dev/null && docker compose version >/dev/null 2>&1; then
    ok "이미 설치됨: $(docker --version)"
  else
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
    chmod a+r /etc/apt/keyrings/docker.asc
    echo "deb [arch=$ARCH signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $CODENAME stable" \
      > /etc/apt/sources.list.d/docker.list
    apt-get update -q >/dev/null
    apt_install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
    ok "설치 완료: $(docker --version)"
  fi
  has_systemd && systemctl enable --now docker >/dev/null 2>&1 && ok "docker 서비스 활성화 (부팅 시 자동 시작)"
fi
if command -v docker >/dev/null; then
  cv="$(docker compose version --short 2>/dev/null | sed 's/^v//')"
  if [[ -n "$cv" ]] && [[ "$(printf '%s\n2.17.0\n' "$cv" | sort -V | head -1)" != 2.17.0 ]]; then
    warn "Docker Compose $cv: v2.17 이상 필요 (docker compose --wait / config --images)"
  fi
else
  warn "docker 가 없습니다. 배포 전에 설치하세요 (docker 단계)"
fi

# ── 3. 배포 계정 ──────────────────────────────────────────────────────────
step "배포 계정: $DUSER"
if id "$DUSER" >/dev/null 2>&1; then
  ok "이미 있음"
else
  useradd -m -s /bin/bash "$DUSER"
  passwd -l "$DUSER" >/dev/null       # 비밀번호 로그인 불가. 관리자는 sudo -iu 로 전환
  ok "생성 완료 (sudo 없음, 비밀번호 로그인 잠금)"
fi
if getent group docker >/dev/null; then
  usermod -aG docker "$DUSER"; ok "docker 그룹 (이 서버의 Docker = root 권한. 이 계정 접근은 관리자만)"
fi
if id -nG "$DUSER" | tr ' ' '\n' | grep -qxE 'sudo|admin|wheel'; then
  warn "$DUSER 가 sudo 그룹에 있습니다. 제거 권장: sudo deluser $DUSER sudo"
fi
as_deploy() { sudo -u "$DUSER" -H "$@"; }

# ── 4. 앱 폴더와 배포기 ───────────────────────────────────────────────────
step "앱 폴더: $DIR"
install -d -o "$DUSER" -g "$DUSER" -m 700 "$DIR"
for f in deployer.sh lib.sh git-askpass.sh; do
  if [[ -f "$DIR/$f" ]] && ! cmp -s "$DEPLOY_SRC/$f" "$DIR/$f"; then
    if [[ $UPDATE_DEPLOYER -eq 1 ]]; then
      cp -p "$DIR/$f" "$DIR/$f.bak-$(date +%Y%m%d%H%M%S)"
      install -o "$DUSER" -g "$DUSER" -m 700 "$DEPLOY_SRC/$f" "$DIR/$f"; ok "$f 교체 (이전 파일 백업)"
    else
      info "$f: 설치된 버전과 키트 버전이 다름 → 유지 (교체: --update-deployer)"
    fi
  elif [[ ! -f "$DIR/$f" ]]; then
    install -o "$DUSER" -g "$DUSER" -m 700 "$DEPLOY_SRC/$f" "$DIR/$f"; ok "$f 설치"
  fi
done
info "나머지 배포 파일(compose, deploy.sh, rollback.sh, db-roles.sql)은 첫 배포 때 커밋에서 자동 설치됩니다."

# ── 5. .deployer.env ──────────────────────────────────────────────────────
step ".deployer.env"
if [[ -f "$DIR/.deployer.env" ]]; then
  ok "이미 있음 → 유지 (변경은 직접 편집: $DIR/.deployer.env)"
else
  install -o "$DUSER" -g "$DUSER" -m 600 /dev/null "$DIR/.deployer.env"
  cat > "$DIR/.deployer.env" <<EOF
# setup-prodserver.sh 가 생성 ($(date +%F)). 비밀값 아님. 토큰은 .github-token
GITHUB_REPO=$REPO
WORKFLOW_FILE=$WORKFLOW
# auto: main 머지 + CI 성공 → 자동 배포 / manual: ./deployer.sh approve latest 필요
DEPLOY_APPROVAL=$APPROVAL
NOTIFY_URL=$NOTIFY
# 예) --network host --build-arg HTTPS_PROXY=http://proxy.internal:3128
DOCKER_BUILD_OPTS=
EOF
  ok "생성 (승인 모드: $APPROVAL)"
fi

# ── 6. 운영 비밀값 ────────────────────────────────────────────────────────
step "운영 비밀값 (.env.db / .env.migrate / .env.app)"
existing=0; for f in .env.db .env.migrate .env.app; do [[ -f "$DIR/$f" ]] && existing=$((existing + 1)); done
if [[ $existing -eq 3 ]]; then
  ok "이미 있음 → 유지 (값은 출력하지 않음)"
  cur_port="$(grep -E '^APP_PORT=' "$DIR/.env.app" | cut -d= -f2- || true)"
  [[ "$cur_port" == "$PORT" ]] || info "참고: .env.app 의 APP_PORT=$cur_port 를 사용합니다 (--port $PORT 무시)"
  PORT="${cur_port:-$PORT}"
elif [[ $existing -gt 0 ]]; then
  die "비밀값 파일이 일부만 있습니다 ($existing/3). 비밀번호 불일치를 막기 위해 자동 생성하지 않습니다. 직접 정리 후 다시 실행하세요."
else
  pw() { openssl rand -hex 24; }      # 16진수: URL 인코딩 불필요
  ADMIN_PW="$(pw)" MIG_PW="$(pw)" APP_PW="$(pw)"
  (
    umask 077
    cat > "$DIR/.env.db" <<EOF
POSTGRES_USER=${DB}_admin
POSTGRES_PASSWORD=$ADMIN_PW
POSTGRES_DB=$DB
MIGRATOR_USER=${DB}_migrator
MIGRATOR_PASSWORD=$MIG_PW
APP_DB_USER=${DB}_app
APP_DB_PASSWORD=$APP_PW
EOF
    cat > "$DIR/.env.migrate" <<EOF
DATABASE_URL=postgresql+psycopg://${DB}_migrator:$MIG_PW@db:5432/$DB
EOF
    cat > "$DIR/.env.app" <<EOF
APP_ENV=production
PROJECT_NAME=$APP
APP_PORT=$PORT
DATABASE_URL=postgresql+psycopg://${DB}_app:$APP_PW@db:5432/$DB
EOF
  )
  unset ADMIN_PW MIG_PW APP_PW
  chown "$DUSER:$DUSER" "$DIR/.env.db" "$DIR/.env.migrate" "$DIR/.env.app"
  chmod 600 "$DIR/.env.db" "$DIR/.env.migrate" "$DIR/.env.app"
  ok "랜덤 비밀번호로 생성 (600, 화면 출력 없음). 앱에 필요한 다른 운영 설정은 .env.app 에 추가하세요."
  NEXT_STEPS+=("비밀값 백업: $DIR/.env.* 3개를 비밀번호 관리자 등 안전한 곳에 보관 (분실 시 DB 접속 불가)")
fi

# ── 7. GitHub 토큰 ────────────────────────────────────────────────────────
step "GitHub 토큰 (.github-token)"
TOKEN_OK=0
if [[ ! -s "$DIR/.github-token" ]]; then
  tok=""
  if [[ -n "${GITHUB_TOKEN_FILE:-}" ]]; then
    [[ -r "$GITHUB_TOKEN_FILE" ]] || die "GITHUB_TOKEN_FILE 을 읽을 수 없습니다"
    tok="$(tr -d '[:space:]' < "$GITHUB_TOKEN_FILE")"
  elif [[ $ASSUME_YES -eq 0 && -t 0 ]]; then
    cat <<EOF
    fine-grained PAT 를 만들어 붙여 넣으세요 (화면에 표시되지 않음, Enter 만 누르면 나중에 등록)
      GitHub → Settings → Developer settings → Fine-grained tokens → Generate new token
      Repository access: Only select repositories → $REPO
      Permissions: Contents = Read-only, Actions = Read-only  (Metadata 는 자동)
EOF
    read -r -s -p "    토큰: " tok; echo
    tok="$(printf '%s' "$tok" | tr -d '[:space:]')"
  fi
  if [[ -n "$tok" ]]; then
    install -o "$DUSER" -g "$DUSER" -m 600 /dev/null "$DIR/.github-token"
    printf '%s\n' "$tok" > "$DIR/.github-token"
    unset tok
    ok "저장 (600)"
  else
    NEXT_STEPS+=("토큰 등록: sudo -u $DUSER sh -c 'umask 077; cat > $DIR/.github-token'  (붙여 넣고 Ctrl-D) → sudo $0 --app $APP --repo $REPO 다시 실행")
  fi
fi
if [[ -s "$DIR/.github-token" ]]; then
  code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 20 \
    -H "Accept: application/vnd.github+json" \
    -H @<(printf 'Authorization: Bearer %s\n' "$(cat "$DIR/.github-token")") \
    "$GITHUB_API/repos/$REPO/actions/workflows/$WORKFLOW/runs?per_page=1" || echo 000)"
  remote="${GIT_REMOTE_URL:-https://github.com/$REPO.git}"
  if as_deploy env GIT_ASKPASS="$DIR/git-askpass.sh" DEPLOYER_TOKEN_FILE="$DIR/.github-token" GIT_TERMINAL_PROMPT=0 \
       git ls-remote --exit-code "$remote" refs/heads/main >/dev/null 2>&1; then git_ok=1; else git_ok=0; fi
  case "$code" in
    200) ok "Actions API 읽기 확인" ;;
    401) rm -f "$DIR/.github-token"; warn "토큰이 거부됨 (401: 만료/오타) → 삭제했습니다. 다시 실행하면 새로 입력받습니다" ;;
    403|404) warn "Actions API $code: 토큰에 이 저장소의 Actions: Read 권한이 없거나 $WORKFLOW 가 없습니다" ;;
    *) warn "Actions API 응답 $code (네트워크 확인)" ;;
  esac
  if [[ $git_ok -eq 1 ]]; then ok "git 읽기 확인 (main 브랜치 존재)"; else warn "git 읽기 실패: Contents: Read 권한, 저장소 이름, main 브랜치를 확인하세요"; fi
  [[ "$code" == 200 && $git_ok -eq 1 ]] && TOKEN_OK=1
fi

# ── 8. systemd ────────────────────────────────────────────────────────────
step "systemd: $SVC.timer"
if has_systemd; then
  sed -e "s#^Description=myapp #Description=$APP #" -e "s#^User=deploy#User=$DUSER#" \
      -e "s#^WorkingDirectory=/srv/myapp#WorkingDirectory=$DIR#" -e "s#^ExecStart=/srv/myapp/#ExecStart=$DIR/#" \
      -e "s#myapp-deployer#$SVC#g" "$DEPLOY_SRC/systemd/myapp-deployer.service" > "/etc/systemd/system/$SVC.service"
  sed -e "s#myapp-deployer#$SVC#g" "$DEPLOY_SRC/systemd/myapp-deployer.timer" > "/etc/systemd/system/$SVC.timer"
  systemctl daemon-reload
  ok "유닛 설치: /etc/systemd/system/$SVC.{service,timer}"
  if [[ $START -eq 0 ]]; then
    NEXT_STEPS+=("자동 배포 시작: sudo systemctl enable --now $SVC.timer")
  elif [[ $TOKEN_OK -eq 1 ]]; then
    systemctl enable --now "$SVC.timer" >/dev/null 2>&1
    ok "타이머 시작: 1분마다 main 확인 (로그: journalctl -u $SVC -f)"
    if [[ "$APPROVAL" == auto ]]; then
      info "main 에 CI 를 통과한 커밋이 있으면 약 2분 안에 첫 배포가 시작됩니다."
    else
      NEXT_STEPS+=("승인: sudo -iu $DUSER → cd $DIR && ./deployer.sh status → ./deployer.sh approve latest")
    fi
  else
    NEXT_STEPS+=("토큰 확인 후 자동 배포 시작: sudo systemctl enable --now $SVC.timer")
  fi
else
  info "systemd 없음: 건너뜀"
fi

# ── 9. Caddy (선택) ───────────────────────────────────────────────────────
if [[ -n "$DOMAIN" ]]; then
  step "Caddy: https://$DOMAIN → 127.0.0.1:$PORT"
  if ! command -v caddy >/dev/null; then
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL https://dl.cloudsmith.io/public/caddy/stable/gpg.key | gpg --dearmor --yes -o /etc/apt/keyrings/caddy-stable.gpg
    curl -fsSL https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt \
      | sed 's#deb #deb [signed-by=/etc/apt/keyrings/caddy-stable.gpg] #; s#deb-src #deb-src [signed-by=/etc/apt/keyrings/caddy-stable.gpg] #' \
      > /etc/apt/sources.list.d/caddy-stable.list
    apt-get update -q >/dev/null && apt_install caddy
    ok "Caddy 설치"
  fi
  install -d /etc/caddy/sites
  # 기본 Caddyfile(:80 정적 페이지)이면 sites/*.caddy 만 불러오도록 교체
  if ! grep -q '^import sites/\*\.caddy' /etc/caddy/Caddyfile 2>/dev/null; then
    [[ -f /etc/caddy/Caddyfile ]] && cp /etc/caddy/Caddyfile "/etc/caddy/Caddyfile.bak-$(date +%Y%m%d%H%M%S)"
    if grep -q 'file_server' /etc/caddy/Caddyfile 2>/dev/null || [[ ! -s /etc/caddy/Caddyfile ]]; then
      printf '# 앱별 설정: /etc/caddy/sites/<app>.caddy\nimport sites/*.caddy\n' > /etc/caddy/Caddyfile
    else
      printf '\nimport sites/*.caddy\n' >> /etc/caddy/Caddyfile
    fi
  fi
  cat > "/etc/caddy/sites/$APP.caddy" <<EOF
$DOMAIN {
	encode zstd gzip
	reverse_proxy 127.0.0.1:$PORT
}
EOF
  if caddy validate --config /etc/caddy/Caddyfile >/dev/null 2>&1; then
    has_systemd && systemctl reload-or-restart caddy && ok "설정 적용 (인증서는 DNS 가 이 서버를 가리키면 자동 발급)"
  else
    warn "Caddy 설정 검증 실패: caddy validate --config /etc/caddy/Caddyfile"
  fi
  NEXT_STEPS+=("DNS: $DOMAIN 의 A/AAAA 레코드를 이 서버 공인 IP 로, 80/443 포트 개방")
fi

# ── 10. Tailscale (선택) ──────────────────────────────────────────────────
if [[ $TAILSCALE -eq 1 ]]; then
  step "Tailscale"
  command -v tailscale >/dev/null || { curl -fsSL https://tailscale.com/install.sh | sh >/dev/null; ok "설치"; }
  if tailscale status >/dev/null 2>&1; then ok "로그인됨"
  elif [[ -n "${TS_AUTHKEY:-}" ]]; then tailscale up --ssh --auth-key "$TS_AUTHKEY" && ok "로그인 (auth key)"
  elif [[ $ASSUME_YES -eq 0 ]]; then tailscale up --ssh && ok "로그인"
  else NEXT_STEPS+=("Tailscale 로그인: sudo tailscale up --ssh"); fi
  NEXT_STEPS+=("Tailscale ACL: 미니 PC(Claude) → 이 서버 접속 차단 (manual 승인을 Claude 가 대신할 수 없게)")
fi

# ── 11. 방화벽 (선택) ─────────────────────────────────────────────────────
if [[ $FIREWALL -eq 1 ]]; then
  step "방화벽 (ufw)"
  apt_install ufw
  ufw allow OpenSSH >/dev/null
  ip link show tailscale0 >/dev/null 2>&1 && ufw allow in on tailscale0 >/dev/null
  [[ -n "$DOMAIN" ]] && { ufw allow 80/tcp >/dev/null; ufw allow 443/tcp >/dev/null; }
  ufw default deny incoming >/dev/null; ufw default allow outgoing >/dev/null
  ufw --force enable >/dev/null
  ok "허용: SSH$(ip link show tailscale0 >/dev/null 2>&1 && echo ', tailscale0')$([[ -n "$DOMAIN" ]] && echo ', 80/443')"
  info "앱(127.0.0.1:$PORT)과 DB(포트 없음)는 원래 외부에 열리지 않습니다."
fi

# ── 12. 자동 보안 업데이트 ───────────────────────────────────────────────
if ! skipped updates; then
  step "자동 보안 업데이트"
  printf 'APT::Periodic::Update-Package-Lists "1";\nAPT::Periodic::Unattended-Upgrade "1";\n' > /etc/apt/apt.conf.d/20auto-upgrades
  ok "unattended-upgrades 활성화"
fi

# ── 요약 ──────────────────────────────────────────────────────────────────
printf '\n\033[1;32m운영 서버 설치가 끝났습니다.\033[0m\n'
if [[ ${#WARNINGS[@]} -gt 0 ]]; then
  printf '\n\033[33m확인할 점\033[0m\n'; for w in "${WARNINGS[@]}"; do printf '  - %s\n' "$w"; done
fi
NEXT_STEPS+=("백업 외부 보관: $DIR/backups/ 를 다른 장소로 주기 복사 (rclone, restic 등)")
NEXT_STEPS+=("PAT 만료일을 캘린더에 등록 (만료되면 배포가 멈춤)")
printf '\n남은 단계\n'
i=1; for s in "${NEXT_STEPS[@]}"; do printf '  %d. %s\n' "$i" "$s"; i=$((i + 1)); done
cat <<EOF

자주 쓰는 명령 (sudo -iu $DUSER 후 cd $DIR)
  ./deployer.sh status            운영 버전 / main 최신 / CI / 승인 / 일시정지
  ./deployer.sh approve latest    manual 모드 승인
  ./rollback.sh <SHA> [백업]      롤백 (자동 배포 일시정지) → 수정 후 ./deployer.sh resume
  journalctl -u $SVC -f
EOF
