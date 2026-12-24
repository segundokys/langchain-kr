#!/bin/sh
# git 이 HTTPS 인증을 물을 때 토큰을 파일에서 읽어 응답 (토큰이 명령행/프로세스 목록에 노출되지 않음)
case "$1" in
  Username*) echo x-access-token ;;
  *) cat "${DEPLOYER_TOKEN_FILE:?}" ;;
esac
