"""테스트가 운영 DB 를 건드리지 못하게 하는 안전장치."""
import os
from urllib.parse import urlparse

import pytest

ALLOWED_DB_HOSTS = {"localhost", "127.0.0.1", "db"}


def pytest_configure(config):
    if os.getenv("APP_ENV") == "production":
        pytest.exit("APP_ENV=production 에서는 테스트를 실행할 수 없습니다.", returncode=2)
    host = urlparse(os.environ.get("DATABASE_URL", "")).hostname
    if host not in ALLOWED_DB_HOSTS:
        pytest.exit(f"테스트 DB 호스트 '{host}' 는 허용 목록 {sorted(ALLOWED_DB_HOSTS)} 에 없습니다.", returncode=2)
