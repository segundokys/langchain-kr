#!/usr/bin/env bash
# 미니 PC 에서 새 프로젝트를 한 번에 만드는 스크립트 (폰에서 Claude 에게 시켜도 되고, SSH 앱에서 직접 실행해도 됨)
#
#   new-project <이름> [--start] [--template <경로>] [--no-template]
#
#   1) ~/projects/<이름> 폴더 생성 (PROJECTS_DIR 로 변경 가능)
#   2) 템플릿 복사 (기본: ~/templates/fastapi-docker-deploy) + git init + 첫 커밋
#   3) .env.dev 생성: PROJECT_NAME, 다른 프로젝트와 겹치지 않는 APP_PORT/DB_PORT, 랜덤 개발 DB 비밀번호
#   4) --start: tmux 세션에서 `claude remote-control` 실행 → Claude 앱 목록에 새 세션이 나타남
#
# 설치: install -m 755 new-project.sh ~/bin/new-project   (~/bin 이 PATH 에 있어야 함)
set -euo pipefail

PROJECTS_DIR="${PROJECTS_DIR:-$HOME/projects}"
TEMPLATE_DIR="${TEMPLATE_DIR:-$HOME/templates/fastapi-docker-deploy}"
CLAUDE_CMD="${CLAUDE_CMD:-claude remote-control}"
APP_PORT_BASE="${APP_PORT_BASE:-8101}"
DB_PORT_BASE="${DB_PORT_BASE:-15431}"

usage() { sed -n '2,12p' "$0"; exit 1; }

NAME="" START=0 USE_TEMPLATE=1
while [[ $# -gt 0 ]]; do
  case "$1" in
    --start) START=1 ;;
    --template) TEMPLATE_DIR="${2:?}"; shift ;;
    --no-template) USE_TEMPLATE=0 ;;
    -h|--help) usage ;;
    -*) echo "알 수 없는 옵션: $1" >&2; usage ;;
    *) [[ -z "$NAME" ]] || usage; NAME="$1" ;;
  esac
  shift
done
[[ -n "$NAME" ]] || usage
# compose 프로젝트명·DB 이름·tmux 세션명으로 쓰이므로 소문자/숫자/하이픈만
[[ "$NAME" =~ ^[a-z][a-z0-9-]{1,30}$ ]] || { echo "이름은 소문자로 시작, 소문자·숫자·하이픈 2~31자: '$NAME'" >&2; exit 1; }

DIR="$PROJECTS_DIR/$NAME"
[[ -e "$DIR" ]] && { echo "이미 존재합니다: $DIR" >&2; exit 1; }
mkdir -p "$PROJECTS_DIR"

# 다른 프로젝트들의 .env.dev 에서 사용 중인 포트를 모아 비어 있는 다음 번호 선택
used_ports() { cat "$PROJECTS_DIR"/*/.env.dev 2>/dev/null | grep -E "^$1=" | cut -d= -f2 | tr -d ' \r' || true; }
port_in_use() { ss -ltnH "sport = :$1" 2>/dev/null | grep -q . ; }
next_port() {  # $1=변수명 $2=시작 번호
  local p="$2" used; used=$(used_ports "$1")
  while grep -qxF "$p" <<<"$used" || port_in_use "$p"; do p=$((p + 1)); done
  echo "$p"
}
APP_PORT=$(next_port APP_PORT "$APP_PORT_BASE")
DB_PORT=$(next_port DB_PORT "$DB_PORT_BASE")

if [[ $USE_TEMPLATE -eq 1 ]]; then
  [[ -d "$TEMPLATE_DIR" ]] || { echo "템플릿 없음: $TEMPLATE_DIR (--no-template 로 빈 폴더 생성 가능)" >&2; exit 1; }
  cp -r "$TEMPLATE_DIR/." "$DIR/"
  rm -rf "$DIR/.git" "$DIR/.env.dev"
else
  mkdir -p "$DIR"
fi

# rootless Docker 에서는 컨테이너 root(0) = 호스트의 이 계정. 다른 UID 를 쓰면 컨테이너가 만든 파일이
# 호스트에서 subuid(예: 101000) 소유가 되어 수정할 수 없으므로 0 을 사용
if docker info --format '{{.SecurityOptions}}' 2>/dev/null | grep -q rootless; then
  DEV_UID=0 DEV_GID=0
else
  DEV_UID=$(id -u) DEV_GID=$(id -g)
fi

if [[ -f "$DIR/.env.dev.example" ]]; then
  DB_USER="${NAME//-/_}_dev"
  DB_PASS="$(head -c 18 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 20)"
  sed -e "s/^PROJECT_NAME=.*/PROJECT_NAME=$NAME/" \
      -e "s/^APP_PORT=.*/APP_PORT=$APP_PORT/" \
      -e "s/^DB_PORT=.*/DB_PORT=$DB_PORT/" \
      -e "s/^DEV_UID=.*/DEV_UID=$DEV_UID/" \
      -e "s/^DEV_GID=.*/DEV_GID=$DEV_GID/" \
      -e "s/myapp_dev/$DB_USER/g" \
      -e "s/dev_password_change_me/$DB_PASS/g" \
      "$DIR/.env.dev.example" > "$DIR/.env.dev"
  chmod 600 "$DIR/.env.dev"
fi

git -C "$DIR" init -q -b main
git -C "$DIR" add -A
git -C "$DIR" -c user.name="${GIT_AUTHOR_NAME:-$(git config user.name || echo dev)}" \
              -c user.email="${GIT_AUTHOR_EMAIL:-$(git config user.email || echo dev@localhost)}" \
              commit -qm "Initial project from template" --allow-empty

echo "✅ 프로젝트 생성: $DIR"
[[ -f "$DIR/.env.dev" ]] && echo "   APP_PORT=$APP_PORT  DB_PORT=$DB_PORT  (cd $DIR && make dev-up)"

if [[ $START -eq 1 ]]; then
  command -v tmux >/dev/null || { echo "tmux 가 없어 세션을 시작하지 못했습니다" >&2; exit 1; }
  if tmux has-session -t "$NAME" 2>/dev/null; then
    echo "   tmux 세션 '$NAME' 이 이미 있습니다"
  else
    tmux new-session -d -s "$NAME" -c "$DIR" "$CLAUDE_CMD"
    echo "   tmux 세션 '$NAME' 에서 '$CLAUDE_CMD' 실행 → Claude 앱 세션 목록을 새로고침하세요"
    echo "   (나타나지 않으면 SSH 로 'tmux attach -t $NAME' 해서 첫 실행 확인 화면을 처리)"
  fi
fi

echo "   GitHub 저장소 연결: 비공개 저장소를 만든 뒤"
echo "   git -C $DIR remote add origin git@github.com:<you>/$NAME.git && git -C $DIR push -u origin main"
