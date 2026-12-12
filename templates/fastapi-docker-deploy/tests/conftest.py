"""테스트가 운영 DB 를 건드리지 못하게 하는 안전장치."""
import os
from urllib.parse import urlparse

import pytest

ALLOWED_DB_HOSTS = {"localhost", "127.0.0.1", "db"}


def pytest_configure(config):
    if os.getenv("APP_ENV") != "test":
        pytest.exit(f"APP_ENV={os.getenv('APP_ENV')!r}. 테스트는 APP_ENV=test 에서만 실행합니다 (make test).", returncode=2)
    url = urlparse(os.environ.get("DATABASE_URL", ""))
    if url.hostname not in ALLOWED_DB_HOSTS:
        pytest.exit(f"테스트 DB 호스트 '{url.hostname}' 는 허용 목록 {sorted(ALLOWED_DB_HOSTS)} 에 없습니다.", returncode=2)
    db_name = url.path.lstrip("/")
    if "test" not in db_name:
        pytest.exit(f"DB 이름 '{db_name}' 에 'test' 가 없습니다. 테스트는 테스트 전용 DB 에서만 실행합니다 (make test).", returncode=2)
