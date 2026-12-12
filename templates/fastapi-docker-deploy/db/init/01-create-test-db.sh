#!/bin/sh
# 개발 Postgres 최초 생성 시 1회 실행: 테스트 전용 DB <POSTGRES_DB>_test 생성
set -eu
psql -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "CREATE DATABASE \"${POSTGRES_DB}_test\" OWNER \"$POSTGRES_USER\";"
