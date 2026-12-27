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



def test_offline_customer_debt_payment_and_expense_sync():
    token = owner_token()
    headers = {"Authorization": f"Bearer {token}"}
    customer_id = str(uuid.uuid4())
    customer_event = str(uuid.uuid4())
    debt_id = str(uuid.uuid4())
    debt_event = str(uuid.uuid4())
    payment_event = str(uuid.uuid4())
    expense_id = str(uuid.uuid4())
    expense_event = str(uuid.uuid4())
    batch = {
        "device_id": "offline-cashier-device",
        "events": [
            {
                "event_id": customer_event,
                "event_type": "customer.create",
                "payload": {"id": customer_id, "name": "Offline Customer", "phone": "01011112222", "motorcycle": "Scooter"},
            },
            {
                "event_id": debt_event,
                "event_type": "debt.create",
                "payload": {"id": debt_id, "customer_id": customer_id, "amount_piasters": 10000},
            },
            {
                "event_id": payment_event,
                "event_type": "debt.payment",
                "payload": {"debt_id": debt_id, "amount_piasters": 2500},
            },
            {
                "event_id": expense_event,
                "event_type": "expense.create",
                "payload": {"id": expense_id, "title": "Offline shop expense", "amount_piasters": 500, "notes": "queued offline"},
            },
        ],
    }
    response = client.post("/api/v1/sync/push", headers=headers, json=batch)
    assert response.status_code == 200, response.text
    results = response.json()["results"]
    assert all(item["status"] == "accepted" for item in results), results
    customers = client.get("/api/v1/customers", headers=headers).json()
    assert any(item["id"] == customer_id for item in customers)
    debts = client.get("/api/v1/debts", headers=headers).json()
    debt = next(item for item in debts if item["id"] == debt_id)
    assert debt["remaining_piasters"] == 7500
    assert debt["status"] == "partial"
    owner_expenses = client.get("/api/v1/expenses", headers=headers)
    assert owner_expenses.status_code == 200, owner_expenses.text
    assert any(item["id"] == expense_id for item in owner_expenses.json())
    replay = client.post("/api/v1/sync/push", headers=headers, json=batch)
    assert replay.status_code == 200, replay.text
    assert all(item["status"] == "accepted" for item in replay.json()["results"])


def test_offline_supplier_and_purchase_sync_updates_stock_once():
    token = owner_token()
    headers = {"Authorization": f"Bearer {token}"}
    product = client.post(
        "/api/v1/products",
        headers=headers,
        json={
            "sku": "OFFLINE-PURCHASE-" + uuid.uuid4().hex[:8],
            "name": "Offline Purchase Test",
            "quantity": 2,
            "purchase_price_piasters": 1000,
            "sale_price_piasters": 1500,
        },
    )
    assert product.status_code == 201, product.text
    supplier_id = str(uuid.uuid4())
    supplier_event = str(uuid.uuid4())
    purchase_event = str(uuid.uuid4())
    batch = {
        "device_id": "offline-manager-device",
        "events": [
            {
                "event_id": supplier_event,
                "event_type": "supplier.create",
                "payload": {"id": supplier_id, "name": "Offline Supplier", "phone": "01022223333"},
            },
            {
                "event_id": purchase_event,
                "event_type": "purchase.create",
                "payload": {
                    "supplier_id": supplier_id,
                    "lines": [{"product_id": product.json()["id"], "quantity": 4, "unit_cost_piasters": 900}],
                },
            },
        ],
    }
    response = client.post("/api/v1/sync/push", headers=headers, json=batch)
    assert response.status_code == 200, response.text
    assert all(item["status"] == "accepted" for item in response.json()["results"])
    updated = client.get("/api/v1/products", headers=headers).json()
    item = next(x for x in updated if x["id"] == product.json()["id"])
    assert item["quantity"] == 6
    replay = client.post("/api/v1/sync/push", headers=headers, json=batch)
    assert replay.status_code == 200, replay.text
    updated_again = client.get("/api/v1/products", headers=headers).json()
    item_again = next(x for x in updated_again if x["id"] == product.json()["id"])
    assert item_again["quantity"] == 6


def test_cashier_cannot_sync_supplier_or_expense():
    token = owner_token()
    headers = {"Authorization": f"Bearer {token}"}
    username = "offline_cashier_" + uuid.uuid4().hex[:8]
    created = client.post(
        "/api/v1/users?role=cashier",
        headers=headers,
        json={"username": username, "full_name": "Offline Cashier", "password": "Strong-Test-Pass-123"},
    )
    assert created.status_code == 201, created.text
    login = client.post("/api/v1/auth/login", json={"username": username, "password": "Strong-Test-Pass-123"})
    cashier_headers = {"Authorization": f"Bearer {login.json()['access_token']}"}
    batch = {
        "device_id": "cashier-restricted-device",
        "events": [
            {"event_id": str(uuid.uuid4()), "event_type": "supplier.create", "payload": {"id": str(uuid.uuid4()), "name": "Forbidden Supplier"}},
            {"event_id": str(uuid.uuid4()), "event_type": "expense.create", "payload": {"id": str(uuid.uuid4()), "title": "Forbidden Expense", "amount_piasters": 100}},
        ],
    }
    response = client.post("/api/v1/sync/push", headers=cashier_headers, json=batch)
    assert response.status_code == 200, response.text
    assert [x["code"] for x in response.json()["results"]] == [403, 403]


def test_offline_product_creation_and_replay():
    token = owner_token()
    headers = {"Authorization": f"Bearer {token}"}
    product_id = str(uuid.uuid4())
    event_id = str(uuid.uuid4())
    batch = {
        "device_id": "manager-product-device",
        "events": [{
            "event_id": event_id,
            "event_type": "product.create",
            "payload": {
                "id": product_id,
                "sku": "OFFLINE-NEW-" + uuid.uuid4().hex[:8],
                "name": "Offline Created Product",
                "quantity": 7,
                "purchase_price_piasters": 1200,
                "sale_price_piasters": 1800,
            },
        }],
    }
    first = client.post("/api/v1/sync/push", headers=headers, json=batch)
    second = client.post("/api/v1/sync/push", headers=headers, json=batch)
    assert first.status_code == 200, first.text
    assert second.status_code == 200, second.text
    assert first.json()["results"][0]["status"] == "accepted"
    assert first.json()["results"][0]["entity_id"] == product_id
    assert second.json()["results"][0]["entity_id"] == product_id
    products = client.get("/api/v1/products", headers=headers).json()
    item = next(x for x in products if x["id"] == product_id)
    assert item["quantity"] == 7


def test_offline_work_order_create_and_status_update():
    token = owner_token()
    headers = {"Authorization": f"Bearer {token}"}
    customer_id = str(uuid.uuid4())
    customer_event = str(uuid.uuid4())
    order_id = str(uuid.uuid4())
    create_event = str(uuid.uuid4())
    status_event = str(uuid.uuid4())
    batch = {
        "device_id": "technician-device-01",
        "events": [
            {
                "event_id": customer_event,
                "event_type": "customer.create",
                "payload": {"id": customer_id, "name": "Work Order Customer", "phone": "01033334444"},
            },
            {
                "event_id": create_event,
                "event_type": "work_order.create",
                "payload": {
                    "id": order_id,
                    "customer_id": customer_id,
                    "motorcycle": "Motorbike 150cc",
                    "complaint": "Engine stops after warming up",
                    "diagnosis": "Initial inspection required",
                    "labor_cost_piasters": 25000,
                },
            },
            {
                "event_id": status_event,
                "event_type": "work_order.status",
                "payload": {"work_order_id": order_id, "status": "in_progress"},
            },
        ],
    }
    response = client.post("/api/v1/sync/push", headers=headers, json=batch)
    assert response.status_code == 200, response.text
    assert all(x["status"] == "accepted" for x in response.json()["results"])
    orders = client.get("/api/v1/work-orders", headers=headers)
    assert orders.status_code == 200, orders.text
    order = next(x for x in orders.json() if x["id"] == order_id)
    assert order["status"] == "in_progress"
    assert order["labor_cost_piasters"] == 25000
    replay = client.post("/api/v1/sync/push", headers=headers, json=batch)
    assert replay.status_code == 200, replay.text
    orders_again = client.get("/api/v1/work-orders", headers=headers).json()
    assert next(x for x in orders_again if x["id"] == order_id)["status"] == "in_progress"


def test_technician_cannot_read_financial_dashboards_or_debts():
    token = owner_token()
    headers = {"Authorization": f"Bearer {token}"}
    username = "technician_" + uuid.uuid4().hex[:8]
    created = client.post(
        "/api/v1/users?role=technician",
        headers=headers,
        json={"username": username, "full_name": "Test Technician", "password": "Strong-Test-Pass-123"},
    )
    assert created.status_code == 201, created.text
    login = client.post("/api/v1/auth/login", json={"username": username, "password": "Strong-Test-Pass-123"})
    tech_headers = {"Authorization": f"Bearer {login.json()['access_token']}"}
    assert client.get("/api/v1/dashboard", headers=tech_headers).status_code == 403
    assert client.get("/api/v1/debts", headers=tech_headers).status_code == 403
    assert client.get("/api/v1/dashboard/operations", headers=tech_headers).status_code == 200
    assert client.get("/api/v1/work-orders", headers=tech_headers).status_code == 200


def test_owner_can_deactivate_employee_and_revoke_sessions():
    token = owner_token()
    headers = {"Authorization": f"Bearer {token}"}
    username = "deactivate_" + uuid.uuid4().hex[:8]
    created = client.post(
        "/api/v1/users?role=cashier",
        headers=headers,
        json={"username": username, "full_name": "Temporary Cashier", "password": "Strong-Test-Pass-123"},
    )
    assert created.status_code == 201, created.text
    login = client.post("/api/v1/auth/login", json={"username": username, "password": "Strong-Test-Pass-123"})
    assert login.status_code == 200, login.text
    employee_id = created.json()["id"]
    changed = client.post(
        f"/api/v1/users/{employee_id}/status",
        headers=headers,
        json={"active": False},
    )
    assert changed.status_code == 200, changed.text
    assert changed.json()["active"] is False
    rejected_login = client.post("/api/v1/auth/login", json={"username": username, "password": "Strong-Test-Pass-123"})
    assert rejected_login.status_code == 401

    owner_login = client.post("/api/v1/auth/login", json={"username": "testowner", "password": "Strong-Test-Pass-123"})
    owner_headers = {"Authorization": f"Bearer {owner_login.json()['access_token']}"}
    owner_id = owner_login.json()["user"]["id"]
    self_disable = client.post(f"/api/v1/users/{owner_id}/status", headers=owner_headers, json={"active": False})
    assert self_disable.status_code == 409, self_disable.text
