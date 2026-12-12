# 개발 서버(미니 PC)용 단축 명령
COMPOSE_DEV := docker compose --env-file .env.dev -f docker-compose.dev.yml

.PHONY: dev-up dev-down dev-reset migrate revision test logs psql

dev-up:      ## 개발 환경 기동 + 마이그레이션
	$(COMPOSE_DEV) up -d --build --wait
	$(COMPOSE_DEV) exec -T app alembic upgrade head

dev-down:    ## 중지 (데이터 유지)
	$(COMPOSE_DEV) down

dev-reset:   ## 개발 DB 완전 초기화 + 시드
	./scripts/dev-reset.sh

migrate:     ## alembic upgrade head
	$(COMPOSE_DEV) exec -T app alembic upgrade head

revision:    ## 새 마이그레이션 파일: make revision m="add users table"
	@test -n "$(m)" || { echo 'usage: make revision m="설명"'; exit 1; }
	$(COMPOSE_DEV) exec -T app alembic revision -m "$(m)"

test:        ## 테스트 전용 DB(<DB>_test)를 매번 초기화 후 pytest (개발 DB 는 건드리지 않음)
	$(COMPOSE_DEV) exec -T app sh -c 'export APP_ENV=test DATABASE_URL="$$TEST_DATABASE_URL" \
	  && alembic downgrade base && alembic upgrade head && pytest'

logs:
	$(COMPOSE_DEV) logs -f app

psql:
	$(COMPOSE_DEV) exec db sh -c 'psql -U "$$POSTGRES_USER" -d "$$POSTGRES_DB"'
