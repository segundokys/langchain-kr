#!/usr/bin/env bash
# 미니 PC 개발 서버 설치 스크립트 (Ubuntu 24.04 LTS)
#
#   sudo ./setup-minipc.sh [옵션]
#
# 하는 일 (여러 번 실행해도 안전: 이미 된 단계는 건너뜀)
#   1) 기본 패키지          git make curl tmux jq iproute2 unattended-upgrades ...
#   2) Docker Engine       공식 apt 저장소 (compose/buildx/rootless 포함)
#   3) Claude 실행 계정     기본 claude-worker (sudo 없음)
#   4) 계정의 Docker 권한   rootless(기본) 또는 docker 그룹
#   5) Tailscale           설치 + 로그인 (tailscale up --ssh)
#   6) Claude Code         실행 계정에 설치 (로그인은 설치 후 직접)
#   7) GitHub CLI (gh)     공식 apt 저장소
#   8) 키트 설치            ~/templates, ~/bin/new-project, ~/projects 런처(CLAUDE.md·권한), systemd user 서비스
#   9) (선택) 방화벽        --firewall: 들어오는 연결은 Tailscale + SSH 만 허용
#
# 옵션
#   --user <이름>            Claude 실행 계정 (기본: claude-worker)
#   --docker-mode <모드>     rootless (기본, 권장) | group (docker 그룹 = 사실상 root 권한)
#   --firewall               ufw 활성화 (tailscale0 + OpenSSH 만 허용)
#   --skip <단계,...>        건너뛸 단계: base,docker,user,docker-access,tailscale,claude,gh,kit,updates
#   -y, --yes                확인 질문 없이 진행
#   -h, --help
#
# 환경변수
#   TS_AUTHKEY   있으면 Tailscale 을 auth key 로 비대화식 로그인
set -euo pipefail

KIT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORKER="claude-worker"
DOCKER_MODE="rootless"
FIREWALL=0
ASSUME_YES=0
SKIP=","

usage() { sed -n '2,29p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }
while [[ $# -gt 0 ]]; do
  case "$1" in
    --user) WORKER="${2:?}"; shift ;;
    --docker-mode) DOCKER_MODE="${2:?}"; shift ;;
    --firewall) FIREWALL=1 ;;
    --skip) SKIP=",${2:?},"; shift ;;
    -y|--yes) ASSUME_YES=1 ;;
    -h|--help) usage 0 ;;
    *) echo "알 수 없는 옵션: $1" >&2; usage 1 ;;
  esac
  shift
done

# ── 출력 도우미 ───────────────────────────────────────────────────────────
STEP=0
step()  { STEP=$((STEP + 1)); printf '\n\033[1;34m[%d] %s\033[0m\n' "$STEP" "$*"; }
info()  { printf '    %s\n' "$*"; }
ok()    { printf '    \033[32m✔\033[0m %s\n' "$*"; }
warn()  { printf '    \033[33m⚠\033[0m %s\n' "$*"; WARNINGS+=("$*"); }
die()   { printf '\n\033[31m✘ %s\033[0m\n' "$*" >&2; exit 1; }
skipped() { [[ "$SKIP" == *",$1,"* ]]; }
WARNINGS=()
NEXT_STEPS=()

has_systemd() { [[ -d /run/systemd/system ]]; }
apt_install() { DEBIAN_FRONTEND=noninteractive apt-get install -y -q "$@" >/dev/null; }

# ── 0. 사전 확인 ──────────────────────────────────────────────────────────
[[ $EUID -eq 0 ]] || die "sudo 로 실행하세요: sudo $0 $*"
[[ "$WORKER" =~ ^[a-z_][a-z0-9_-]{0,30}$ ]] || die "계정 이름이 올바르지 않습니다: $WORKER"
[[ "$DOCKER_MODE" == rootless || "$DOCKER_MODE" == group ]] || die "--docker-mode 는 rootless 또는 group"
. /etc/os-release
[[ "${ID:-}" == ubuntu ]] || die "Ubuntu 전용입니다 (현재: ${PRETTY_NAME:-unknown})"
[[ "${VERSION_ID:-}" == 24.04 ]] || warn "Ubuntu 24.04 기준으로 만들었습니다 (현재 ${VERSION_ID:-?}). 계속은 진행합니다."
[[ -d "$KIT_DIR/fastapi-docker-deploy" && -f "$KIT_DIR/new-project.sh" ]] \
  || die "키트 파일이 없습니다. 압축을 푼 폴더 안에서 실행하세요 ($KIT_DIR)"
has_systemd || warn "systemd 가 없는 환경입니다. 서비스 시작/등록 단계는 건너뜁니다."

cat <<EOF

미니 PC 개발 서버 설치
  Claude 실행 계정 : $WORKER
  Docker 권한      : $DOCKER_MODE
  방화벽           : $([[ $FIREWALL -eq 1 ]] && echo "켬 (tailscale0 + OpenSSH)" || echo "변경 안 함")
  건너뛸 단계      : ${SKIP//,/ }
EOF
if [[ $ASSUME_YES -eq 0 ]]; then
  read -r -p "진행할까요? [y/N] " ans
  [[ "$ans" == [yY]* ]] || die "취소했습니다"
fi

ARCH="$(dpkg --print-architecture)"
CODENAME="${UBUNTU_CODENAME:-$VERSION_CODENAME}"

# ── 1. 기본 패키지 ────────────────────────────────────────────────────────
if ! skipped base; then
  step "기본 패키지"
  apt-get update -q >/dev/null
  apt_install sudo ca-certificates curl gnupg git make tmux jq iproute2 util-linux \
              uidmap dbus-user-session unattended-upgrades
  ok "설치 완료"
fi

# ── 2. Docker Engine ──────────────────────────────────────────────────────
if ! skipped docker; then
  step "Docker Engine (공식 apt 저장소)"
  if command -v docker >/dev/null && docker compose version >/dev/null 2>&1 \
     && dpkg -s docker-ce-rootless-extras >/dev/null 2>&1; then
    ok "이미 설치됨: $(docker --version)"
  else
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
    chmod a+r /etc/apt/keyrings/docker.asc
    echo "deb [arch=$ARCH signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $CODENAME stable" \
      > /etc/apt/sources.list.d/docker.list
    apt-get update -q >/dev/null
    apt_install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin docker-ce-rootless-extras
    ok "설치 완료: $(docker --version)"
  fi
  if has_systemd; then systemctl enable --now docker >/dev/null 2>&1 && ok "docker 서비스 활성화"; fi
fi

# ── 3. Claude 실행 계정 ───────────────────────────────────────────────────
if ! skipped user; then
  step "Claude 실행 계정: $WORKER"
  if id "$WORKER" >/dev/null 2>&1; then
    ok "이미 있음"
  else
    useradd -m -s /bin/bash "$WORKER"
    ok "생성 완료 (sudo 권한 없음)"
    NEXT_STEPS+=("비밀번호 설정(로컬 로그인용, 선택): sudo passwd $WORKER")
  fi
  if id -nG "$WORKER" | tr ' ' '\n' | grep -qxE 'sudo|admin|wheel'; then
    warn "$WORKER 가 sudo 그룹에 속해 있습니다. Claude 실행 계정에서는 제거를 권장: sudo deluser $WORKER sudo"
  fi
fi
id "$WORKER" >/dev/null 2>&1 || die "$WORKER 계정이 없습니다 (user 단계를 건너뛰지 마세요)"
W_UID="$(id -u "$WORKER")"
W_HOME="$(getent passwd "$WORKER" | cut -d: -f6)"

# 실행 계정으로 명령 실행 (systemd user 세션 환경 포함)
as_worker() {
  sudo -u "$WORKER" -H env XDG_RUNTIME_DIR="/run/user/$W_UID" \
    DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$W_UID/bus" \
    PATH="$W_HOME/.local/bin:$W_HOME/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
    bash -c "$1"
}
append_once() {  # $1=파일 $2=줄
  grep -qxF "$2" "$1" 2>/dev/null || echo "$2" >> "$1"
}

# ── 4. Docker 권한 ────────────────────────────────────────────────────────
if ! skipped docker-access; then
  step "$WORKER 의 Docker 권한: $DOCKER_MODE"
  if [[ "$DOCKER_MODE" == group ]]; then
    getent group docker >/dev/null || die "docker 그룹이 없습니다. Docker 설치 단계(docker)를 먼저 실행하세요"
    usermod -aG docker "$WORKER"
    ok "docker 그룹에 추가"
    warn "docker 그룹은 사실상 root 권한입니다. 이 PC 에 운영 비밀값·운영 SSH 키를 두지 마세요."
  else
    if id -nG "$WORKER" | tr ' ' '\n' | grep -qx docker; then
      warn "$WORKER 가 docker 그룹에 있습니다. rootless 를 쓰려면 제거 권장: sudo gpasswd -d $WORKER docker"
    fi
    grep -q "^$WORKER:" /etc/subuid || usermod --add-subuids 100000-165535 "$WORKER"
    grep -q "^$WORKER:" /etc/subgid || usermod --add-subgids 100000-165535 "$WORKER"
    # Ubuntu 24.04 는 비특권 user namespace 를 AppArmor 로 제한 → rootlesskit 허용 프로필 필요
    if [[ -f /proc/sys/kernel/apparmor_restrict_unprivileged_userns ]] \
       && [[ "$(cat /proc/sys/kernel/apparmor_restrict_unprivileged_userns)" == 1 ]] \
       && [[ ! -f /etc/apparmor.d/usr.bin.rootlesskit ]]; then
      cat > /etc/apparmor.d/usr.bin.rootlesskit <<'APP'
# Docker rootless 모드용 (Docker 공식 문서의 Ubuntu 24.04 안내)
abi <abi/4.0>,
include <tunables/global>

/usr/bin/rootlesskit flags=(unconfined) {
  userns,

  include if exists <local/usr.bin.rootlesskit>
}
APP
      has_systemd && systemctl restart apparmor.service
      ok "AppArmor: rootlesskit 프로필 추가"
    fi
    if has_systemd; then
      command -v dockerd-rootless-setuptool.sh >/dev/null \
        || die "dockerd-rootless-setuptool.sh 가 없습니다. Docker 설치 단계(docker)를 먼저 실행하세요"
      loginctl enable-linger "$WORKER"
      systemctl start "user@$W_UID.service"
      if as_worker "systemctl --user is-active --quiet docker" 2>/dev/null; then
        ok "rootless Docker 이미 실행 중"
      else
        as_worker "dockerd-rootless-setuptool.sh install" >/dev/null
        as_worker "systemctl --user enable --now docker" >/dev/null 2>&1
        ok "rootless Docker 설치·실행 (부팅 시 자동 시작: linger)"
      fi
    else
      warn "systemd 없음: rootless Docker 설정을 건너뜀"
    fi
    DOCKER_HOST_LINE="export DOCKER_HOST=unix:///run/user/$W_UID/docker.sock"
    append_once "$W_HOME/.bashrc" "$DOCKER_HOST_LINE"
    install -d -o "$WORKER" -g "$WORKER" -m 700 "$W_HOME/.config"
    echo "DOCKER_HOST=unix:///run/user/$W_UID/docker.sock" > "$W_HOME/.config/claude-launcher.env"
    chown "$WORKER:" "$W_HOME/.config/claude-launcher.env"
    ok "DOCKER_HOST 설정 (~/.bashrc, 런처 서비스)"
  fi
fi

# ── 5. Tailscale ──────────────────────────────────────────────────────────
if ! skipped tailscale; then
  step "Tailscale"
  if command -v tailscale >/dev/null; then
    ok "이미 설치됨"
  else
    curl -fsSL https://tailscale.com/install.sh | sh >/dev/null
    ok "설치 완료"
  fi
  if tailscale status >/dev/null 2>&1; then
    ok "로그인됨: $(tailscale ip -4 2>/dev/null | head -1)"
  elif has_systemd; then
    if [[ -n "${TS_AUTHKEY:-}" ]]; then
      tailscale up --ssh --auth-key "$TS_AUTHKEY" && ok "로그인 완료 (auth key)"
    elif [[ $ASSUME_YES -eq 0 ]]; then
      info "아래에 나오는 URL 을 폰/PC 브라우저에서 열어 로그인하세요"
      tailscale up --ssh && ok "로그인 완료: $(tailscale ip -4 | head -1)"
    else
      NEXT_STEPS+=("Tailscale 로그인: sudo tailscale up --ssh")
    fi
  fi
fi

# ── 6. Claude Code ────────────────────────────────────────────────────────
if ! skipped claude; then
  step "Claude Code ($WORKER 계정)"
  if [[ -x "$W_HOME/.local/bin/claude" ]]; then
    ok "이미 설치됨"
  else
    as_worker "curl -fsSL https://claude.ai/install.sh | bash" >/dev/null
    [[ -x "$W_HOME/.local/bin/claude" ]] && ok "설치 완료" || warn "설치 확인 실패: $W_HOME/.local/bin/claude 없음"
  fi
  NEXT_STEPS+=("Claude 로그인 (MFA 권장): sudo -iu $WORKER  →  claude  (로그인 후 /exit)")
fi

# ── 7. GitHub CLI ─────────────────────────────────────────────────────────
if ! skipped gh; then
  step "GitHub CLI (gh)"
  if command -v gh >/dev/null; then
    ok "이미 설치됨: $(gh --version | head -1)"
  else
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg -o /etc/apt/keyrings/githubcli-archive-keyring.gpg
    chmod a+r /etc/apt/keyrings/githubcli-archive-keyring.gpg
    echo "deb [arch=$ARCH signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
      > /etc/apt/sources.list.d/github-cli.list
    apt-get update -q >/dev/null
    apt_install gh
    ok "설치 완료"
  fi
  NEXT_STEPS+=("GitHub 인증: sudo -iu $WORKER → gh auth login (fine-grained PAT, 필요한 저장소만) → gh auth setup-git")
fi

# ── 8. 키트 설치 ──────────────────────────────────────────────────────────
if ! skipped kit; then
  step "키트 설치 (~$WORKER/templates, bin, projects)"
  install -d -o "$WORKER" -g "$WORKER" "$W_HOME/bin" "$W_HOME/templates" "$W_HOME/projects" \
    "$W_HOME/projects/.claude" "$W_HOME/.config" "$W_HOME/.config/systemd" "$W_HOME/.config/systemd/user"

  T="$W_HOME/templates/fastapi-docker-deploy"
  if [[ -d "$T" ]]; then
    BAK="$T.bak-$(date +%Y%m%d%H%M%S)"
    mv "$T" "$BAK"; info "기존 템플릿 백업: $BAK"
  fi
  cp -r "$KIT_DIR/fastapi-docker-deploy" "$T"
  [[ -f "$KIT_DIR/VIBE-CODING-DEV-ENV-GUIDE.md" ]] && cp "$KIT_DIR/VIBE-CODING-DEV-ENV-GUIDE.md" "$W_HOME/templates/"
  install -m 755 "$KIT_DIR/new-project.sh" "$W_HOME/bin/new-project"
  ok "템플릿 + new-project"

  # 런처 파일은 사용자가 수정했을 수 있으므로 없을 때만 생성
  [[ -f "$W_HOME/projects/CLAUDE.md" ]] || cp "$KIT_DIR/minipc/launcher-CLAUDE.md" "$W_HOME/projects/CLAUDE.md"
  [[ -f "$W_HOME/projects/.claude/settings.json" ]] || cp "$KIT_DIR/minipc/launcher-settings.json" "$W_HOME/projects/.claude/settings.json"
  cp "$KIT_DIR/minipc/claude-launcher.service" "$W_HOME/.config/systemd/user/claude-launcher.service"
  append_once "$W_HOME/.bashrc" 'export PATH="$HOME/.local/bin:$HOME/bin:$PATH"'
  chown -R "$WORKER:" "$W_HOME/bin" "$W_HOME/templates" "$W_HOME/projects" "$W_HOME/.config"
  ok "런처: ~/projects/CLAUDE.md, ~/projects/.claude/settings.json, systemd user 서비스"
  if has_systemd; then
    as_worker "systemctl --user daemon-reload" 2>/dev/null || true
  fi
  NEXT_STEPS+=("런처 세션 시작(로그인 후): sudo -iu $WORKER  →  systemctl --user enable --now claude-launcher")
  NEXT_STEPS+=("폰: Claude 앱 → Code → 'launcher' 세션 → \"새 프로젝트 chatbot 만들어줘\"")
fi

# ── 9. 자동 보안 업데이트 ────────────────────────────────────────────────
if ! skipped updates; then
  step "자동 보안 업데이트"
  cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
  ok "unattended-upgrades 활성화"
fi

# ── 10. 방화벽 (선택) ─────────────────────────────────────────────────────
if [[ $FIREWALL -eq 1 ]]; then
  step "방화벽 (ufw)"
  apt_install ufw
  ufw allow OpenSSH >/dev/null          # 같은 LAN 에서 SSH 로 접속하는 경우를 위해 유지
  ufw allow in on tailscale0 >/dev/null
  ufw default deny incoming >/dev/null
  ufw default allow outgoing >/dev/null
  ufw --force enable >/dev/null
  ok "들어오는 연결: tailscale0 + OpenSSH 만 허용"
  info "참고: Docker 가 공개한 포트는 ufw 규칙을 우회할 수 있습니다. 템플릿은 127.0.0.1 / Tailscale IP 에만 바인딩합니다."
fi

# ── 요약 ──────────────────────────────────────────────────────────────────
printf '\n\033[1;32m설치가 끝났습니다.\033[0m\n'
if [[ ${#WARNINGS[@]} -gt 0 ]]; then
  printf '\n\033[33m확인할 점\033[0m\n'; for w in "${WARNINGS[@]}"; do printf '  - %s\n' "$w"; done
fi
printf '\n남은 단계 (순서대로)\n'
i=1; for s in "${NEXT_STEPS[@]}"; do printf '  %d. %s\n' "$i" "$s"; i=$((i + 1)); done
cat <<EOF

BIOS 에서 직접: 정전 후 자동 부팅(AC Power Recovery = On), 가능하면 UPS 연결
가이드: $W_HOME/templates/VIBE-CODING-DEV-ENV-GUIDE.md (3장)
EOF
