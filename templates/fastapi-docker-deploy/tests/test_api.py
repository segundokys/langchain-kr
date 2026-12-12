from fastapi.testclient import TestClient

from app.main import app

client = TestClient(app)


def test_health():
    res = client.get("/health")
    assert res.status_code == 200
    assert res.json()["status"] == "ok"


def test_create_and_list_items():
    res = client.post("/items", json={"name": "pytest-item"})
    assert res.status_code == 201
    created = res.json()

    items = client.get("/items").json()
    assert created in items
