import os

from fastapi import FastAPI, HTTPException
from pydantic import BaseModel
from sqlalchemy import create_engine, text

engine = create_engine(os.environ["DATABASE_URL"], pool_pre_ping=True)
app = FastAPI(title="myapp")


class ItemIn(BaseModel):
    name: str


@app.get("/health/live")
def health_live():
    """프로세스 생존 여부만 (DB 확인 없음)."""
    return {"status": "alive"}


@app.get("/health")
def health():
    """요청 처리 가능 여부(DB 연결) + 실행 중인 버전. 배포 스크립트가 버전 일치를 확인."""
    try:
        with engine.connect() as conn:
            conn.execute(text("SELECT 1"))
    except Exception as exc:  # noqa: BLE001
        raise HTTPException(status_code=503, detail="database unavailable") from exc
    return {"status": "ok", "version": os.getenv("APP_VERSION", "dev")}


@app.get("/items")
def list_items():
    with engine.connect() as conn:
        rows = conn.execute(text("SELECT id, name FROM items ORDER BY id")).mappings().all()
    return [dict(r) for r in rows]


@app.post("/items", status_code=201)
def create_item(item: ItemIn):
    with engine.begin() as conn:
        row = conn.execute(
            text("INSERT INTO items (name) VALUES (:name) RETURNING id, name"),
            {"name": item.name},
        ).mappings().one()
    return dict(row)
