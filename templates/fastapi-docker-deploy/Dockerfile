FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1

WORKDIR /app

COPY requirements.txt requirements-dev.txt ./
ARG INSTALL_DEV=false
RUN pip install -r requirements.txt \
 && if [ "$INSTALL_DEV" = "true" ]; then pip install -r requirements-dev.txt; fi

COPY . .

# CI 에서 커밋 SHA 를 주입 → /health 응답으로 배포 버전 확인
ARG APP_VERSION=dev
ENV APP_VERSION=${APP_VERSION}

RUN useradd --create-home --uid 10001 appuser
USER appuser

EXPOSE 8000
# 리버스 프록시(Caddy/Nginx) 뒤: X-Forwarded-For/Proto 신뢰
# 컨테이너에서 보이는 프록시 IP 는 127.0.0.1 이 아니라 Docker 게이트웨이(172.x) 이므로 "*" 사용.
# 운영 compose 가 포트를 127.0.0.1 에만 열기 때문에 로컬 프록시 외에는 접근 불가 → 안전.
CMD ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000", "--proxy-headers", "--forwarded-allow-ips", "*"]
