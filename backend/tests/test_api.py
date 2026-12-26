import os
import uuid

os.environ["DATABASE_URL"] = "sqlite:///./motocenter_test.db"
os.environ["JWT_SECRET"] = "test-only-secret-key-with-more-than-32-characters"
os.environ["BOOTSTRAP_KEY"] = "test-bootstrap-secret"

from fastapi.testclient import TestClient
from app.main import app

client = TestClient(app)


def owner_token():
    username = "testowner"
    setup = client.post(
        "/api/v1/setup/owner",
        headers={"X-Bootstrap-Key": os.environ["BOOTSTRAP_KEY"]},
        json={"username": username, "full_name": "Test Owner", "password": "Strong-Test-Pass-123"},
    )
    # The test database may already contain an owner from a previous local run.
    if setup.status_code == 409:
        login = client.post("/api/v1/auth/login", json={"username": "testowner", "password": "Strong-Test-Pass-123"})
        assert login.status_code == 200
        return login.json()["access_token"]
    assert setup.status_code == 201, setup.text
    login = client.post("/api/v1/auth/login", json={"username": username, "password": "Strong-Test-Pass-123"})
    assert login.status_code == 200
    return login.json()["access_token"]


def test_health():
    response = client.get("/health")
    assert response.status_code == 200
    assert response.json()["status"] == "ok"


def test_sale_sync_is_idempotent_and_decrements_stock_once():
    token = owner_token()
    headers = {"Authorization": f"Bearer {token}"}
    sku = "SKU-" + uuid.uuid4().hex[:10]
    created = client.post(
        "/api/v1/products",
        headers=headers,
        json={"sku": sku, "name": "Test Spark Plug", "quantity": 3, "purchase_price_piasters": 2500, "sale_price_piasters": 4000},
    )
    assert created.status_code == 201, created.text
    product_id = created.json()["id"]
    event_id = str(uuid.uuid4())
    batch = {
        "device_id": "test-device-01",
        "events": [{"event_id": event_id, "event_type": "sale.create", "payload": {"lines": [{"product_id": product_id, "quantity": 1}]}}],
    }
    first = client.post("/api/v1/sync/push", headers=headers, json=batch)
    second = client.post("/api/v1/sync/push", headers=headers, json=batch)
    assert first.status_code == 200, first.text
    assert second.status_code == 200, second.text
    assert first.json()["results"][0]["sale_id"] == second.json()["results"][0]["sale_id"]
    products = client.get("/api/v1/products", headers=headers).json()
    product = next(p for p in products if p["id"] == product_id)
    assert product["quantity"] == 2


def test_cashier_cannot_create_products():
    # A non-owner account is not permitted to mutate the product catalogue.
    # User creation itself is owner-only, so bootstrap an owner first.
    token = owner_token()
    headers = {"Authorization": f"Bearer {token}"}
    username = "cashier_" + uuid.uuid4().hex[:8]
    created = client.post(
        "/api/v1/users?role=cashier",
        headers=headers,
        json={"username": username, "full_name": "Test Cashier", "password": "Strong-Test-Pass-123"},
    )
    assert created.status_code == 201, created.text
    login = client.post("/api/v1/auth/login", json={"username": username, "password": "Strong-Test-Pass-123"})
    cashier_headers = {"Authorization": f"Bearer {login.json()['access_token']}"}
    denied = client.post(
        "/api/v1/products",
        headers=cashier_headers,
        json={"sku": "NOPE-" + uuid.uuid4().hex[:6], "name": "Denied", "quantity": 1, "purchase_price_piasters": 1, "sale_price_piasters": 2},
    )
    assert denied.status_code == 403


def test_refresh_token_rotates_and_old_token_is_rejected():
    token = owner_token()
    # The test helper creates or authenticates the test owner; login again to obtain refresh token.
    login = client.post("/api/v1/auth/login", json={"username": "testowner", "password": "Strong-Test-Pass-123"})
    assert login.status_code == 200, login.text
    refresh_token = login.json()["refresh_token"]
    first = client.post("/api/v1/auth/refresh", json={"refresh_token": refresh_token})
    assert first.status_code == 200, first.text
    second = client.post("/api/v1/auth/refresh", json={"refresh_token": refresh_token})
    assert second.status_code == 401


def test_debt_partial_payment_is_idempotent():
    token = owner_token()
    headers = {"Authorization": f"Bearer {token}"}
    customer = client.post("/api/v1/customers", headers=headers, json={"name": "Test Customer", "phone": "01000000000"})
    assert customer.status_code == 201, customer.text
    debt = client.post("/api/v1/debts", headers=headers, json={"customer_id": customer.json()["id"], "amount_piasters": 10000})
    assert debt.status_code == 201, debt.text
    key = str(uuid.uuid4())
    payment = {"amount_piasters": 3000, "idempotency_key": key}
    first = client.post(f"/api/v1/debts/{debt.json()['id']}/payments", headers=headers, json=payment)
    again = client.post(f"/api/v1/debts/{debt.json()['id']}/payments", headers=headers, json=payment)
    assert first.status_code == 201, first.text
    assert again.status_code == 201, again.text
    assert first.json()["remaining_piasters"] == 7000
    assert again.json()["remaining_piasters"] == 7000
    assert again.json()["duplicate"] is True

def test_sale_event_replay_from_another_device_is_rejected():
    token = owner_token()
    headers = {"Authorization": f"Bearer {token}"}
    created = client.post(
        "/api/v1/products",
        headers=headers,
        json={
            "sku": "DEVICE-" + uuid.uuid4().hex[:10],
            "name": "Device Replay Test",
            "quantity": 2,
            "purchase_price_piasters": 1000,
            "sale_price_piasters": 2000,
        },
    )
    assert created.status_code == 201, created.text
    product_id = created.json()["id"]
    event_id = str(uuid.uuid4())
    payload = {"lines": [{"product_id": product_id, "quantity": 1}]}
    accepted = client.post(
        "/api/v1/sync/push",
        headers=headers,
        json={"device_id": "device-one", "events": [{"event_id": event_id, "event_type": "sale.create", "payload": payload}]},
    )
    replay = client.post(
        "/api/v1/sync/push",
        headers=headers,
        json={"device_id": "device-two", "events": [{"event_id": event_id, "event_type": "sale.create", "payload": payload}]},
    )
    assert accepted.status_code == 200, accepted.text
    assert accepted.json()["results"][0]["status"] == "accepted"
    assert replay.status_code == 200, replay.text
    assert replay.json()["results"][0]["status"] == "rejected"
    assert replay.json()["results"][0]["code"] == 409
    products = client.get("/api/v1/products", headers=headers).json()
    assert next(p for p in products if p["id"] == product_id)["quantity"] == 1


def test_malformed_offline_sale_is_rejected_without_server_error():
    token = owner_token()
    headers = {"Authorization": f"Bearer {token}"}
    response = client.post(
        "/api/v1/sync/push",
        headers=headers,
        json={
            "device_id": "malformed-device",
            "events": [{"event_id": str(uuid.uuid4()), "event_type": "sale.create", "payload": {"lines": [None]}}],
        },
    )
    assert response.status_code == 200, response.text
    result = response.json()["results"][0]
    assert result["status"] == "rejected"
    assert result["code"] == 422

