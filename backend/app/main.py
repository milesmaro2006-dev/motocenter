from __future__ import annotations

import hashlib
import hmac
import json
import os
import secrets
import uuid
from datetime import datetime, timedelta, timezone
from typing import Any, Literal

import jwt
from dotenv import load_dotenv
from fastapi import Depends, FastAPI, Header, HTTPException, status
from fastapi.middleware.cors import CORSMiddleware
from fastapi.security import HTTPAuthorizationCredentials, HTTPBearer
from pydantic import BaseModel, Field, ValidationError
from pwdlib import PasswordHash
from sqlalchemy import Boolean, DateTime, ForeignKey, Integer, String, Text, create_engine, func, select, update
from sqlalchemy.exc import IntegrityError
from sqlalchemy.orm import DeclarativeBase, Mapped, Session, mapped_column, sessionmaker

load_dotenv()

DATABASE_URL = os.getenv("DATABASE_URL", "sqlite:///./motocenter_dev.db")
JWT_SECRET = os.getenv("JWT_SECRET", "")
JWT_ISSUER = os.getenv("JWT_ISSUER", "motocenter")
ACCESS_TOKEN_MINUTES = int(os.getenv("ACCESS_TOKEN_MINUTES", "20"))
BOOTSTRAP_KEY = os.getenv("BOOTSTRAP_KEY", "")
if len(JWT_SECRET) < 32:
    # Fail closed outside local development; never silently ship a known signing key.
    if os.getenv("APP_ENV") == "production":
        raise RuntimeError("JWT_SECRET must contain at least 32 characters")
    JWT_SECRET = "LOCAL-ONLY-CHANGE-ME-32-CHARS-MINIMUM"

connect_args = {"check_same_thread": False} if DATABASE_URL.startswith("sqlite") else {}
engine = create_engine(DATABASE_URL, connect_args=connect_args, pool_pre_ping=True)
SessionLocal = sessionmaker(bind=engine, expire_on_commit=False)
password_hash = PasswordHash.recommended()
bearer = HTTPBearer(auto_error=False)

class Base(DeclarativeBase):
    pass

class User(Base):
    __tablename__ = "users"
    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=lambda: str(uuid.uuid4()))
    username: Mapped[str] = mapped_column(String(80), unique=True, index=True)
    full_name: Mapped[str] = mapped_column(String(160))
    password_hash: Mapped[str] = mapped_column(String(255))
    role: Mapped[str] = mapped_column(String(20), default="cashier")
    active: Mapped[bool] = mapped_column(Boolean, default=True)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=lambda: datetime.now(timezone.utc))

class Product(Base):
    __tablename__ = "products"
    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=lambda: str(uuid.uuid4()))
    sku: Mapped[str] = mapped_column(String(80), unique=True, index=True)
    name: Mapped[str] = mapped_column(String(180))
    quantity: Mapped[int] = mapped_column(Integer, default=0)
    purchase_price_piasters: Mapped[int] = mapped_column(Integer, default=0)
    sale_price_piasters: Mapped[int] = mapped_column(Integer, default=0)
    active: Mapped[bool] = mapped_column(Boolean, default=True)
    updated_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=lambda: datetime.now(timezone.utc))

class RefreshSession(Base):
    __tablename__ = "refresh_sessions"
    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=lambda: str(uuid.uuid4()))
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id"), index=True)
    token_hash: Mapped[str] = mapped_column(String(64), unique=True, index=True)
    expires_at: Mapped[datetime] = mapped_column(DateTime(timezone=True))
    revoked: Mapped[bool] = mapped_column(Boolean, default=False)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=lambda: datetime.now(timezone.utc))

class SyncEvent(Base):
    __tablename__ = "sync_events"
    event_id: Mapped[str] = mapped_column(String(36), primary_key=True)
    device_id: Mapped[str] = mapped_column(String(100), index=True)
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id"))
    event_type: Mapped[str] = mapped_column(String(40))
    payload_hash: Mapped[str] = mapped_column(String(64))
    result_json: Mapped[str] = mapped_column(Text)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=lambda: datetime.now(timezone.utc))

class Sale(Base):
    __tablename__ = "sales"
    id: Mapped[str] = mapped_column(String(36), primary_key=True)
    event_id: Mapped[str] = mapped_column(String(36), unique=True, index=True)
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id"))
    total_piasters: Mapped[int] = mapped_column(Integer)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=lambda: datetime.now(timezone.utc))

class SaleLine(Base):
    __tablename__ = "sale_lines"
    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=lambda: str(uuid.uuid4()))
    sale_id: Mapped[str] = mapped_column(ForeignKey("sales.id"), index=True)
    product_id: Mapped[str] = mapped_column(ForeignKey("products.id"))
    quantity: Mapped[int] = mapped_column(Integer)
    unit_price_piasters: Mapped[int] = mapped_column(Integer)
    unit_cost_piasters: Mapped[int] = mapped_column(Integer)

class AuditLog(Base):
    __tablename__ = "audit_logs"
    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=lambda: str(uuid.uuid4()))
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id"))
    action: Mapped[str] = mapped_column(String(80))
    entity_id: Mapped[str] = mapped_column(String(36))
    details_json: Mapped[str] = mapped_column(Text, default="{}")
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=lambda: datetime.now(timezone.utc))

app = FastAPI(title="MotoCenter API", version="2.0.0", description="Shared workshop API for Windows and Android")
origins = [x.strip() for x in os.getenv("CORS_ORIGINS", "").split(",") if x.strip()]
if origins:
    app.add_middleware(CORSMiddleware, allow_origins=origins, allow_credentials=True, allow_methods=["*"], allow_headers=["*"])

def db_session():
    db = SessionLocal()
    try:
        yield db
    finally:
        db.close()

class OwnerSetup(BaseModel):
    username: str = Field(min_length=3, max_length=80, pattern=r"^[a-zA-Z0-9_.-]+$")
    full_name: str = Field(min_length=2, max_length=160)
    password: str = Field(min_length=12, max_length=256)

class LoginInput(BaseModel):
    username: str
    password: str

class UserStatusInput(BaseModel):
    active: bool

class ProductInput(BaseModel):
    sku: str = Field(min_length=1, max_length=80)
    name: str = Field(min_length=1, max_length=180)
    quantity: int = Field(ge=0)
    purchase_price_piasters: int = Field(ge=0)
    sale_price_piasters: int = Field(ge=0)

class SyncItem(BaseModel):
    event_id: str
    event_type: Literal[
        "sale.create",
        "product.create",
        "customer.create",
        "supplier.create",
        "purchase.create",
        "debt.create",
        "debt.payment",
        "expense.create",
        "work_order.create",
        "work_order.status",
    ]
    payload: dict[str, Any]

class SyncBatch(BaseModel):
    device_id: str = Field(min_length=3, max_length=100)
    events: list[SyncItem] = Field(max_length=100)

def issue_token(user: User) -> str:
    now = datetime.now(timezone.utc)
    return jwt.encode({"sub": user.id, "role": user.role, "iss": JWT_ISSUER, "iat": now, "exp": now + timedelta(minutes=ACCESS_TOKEN_MINUTES)}, JWT_SECRET, algorithm="HS256")

def current_user(credentials: HTTPAuthorizationCredentials | None = Depends(bearer), db: Session = Depends(db_session)) -> User:
    if not credentials:
        raise HTTPException(status_code=401, detail="يلزم تسجيل الدخول")
    try:
        claims = jwt.decode(credentials.credentials, JWT_SECRET, algorithms=["HS256"], issuer=JWT_ISSUER)
        user = db.get(User, claims.get("sub"))
    except (jwt.PyJWTError, TypeError):
        user = None
    if not user or not user.active:
        raise HTTPException(status_code=401, detail="جلسة غير صالحة")
    return user

def require_roles(*roles: str):
    def check(user: User = Depends(current_user)) -> User:
        if user.role not in roles:
            raise HTTPException(status_code=403, detail="ليس لديك صلاحية لتنفيذ هذه العملية")
        return user
    return check

@app.get("/health")
def health():
    return {"status": "ok", "service": "motocenter-api", "version": "2.0.0"}

@app.post("/api/v1/setup/owner", status_code=201)
def setup_owner(body: OwnerSetup, x_bootstrap_key: str | None = Header(default=None), db: Session = Depends(db_session)):
    if not BOOTSTRAP_KEY or not x_bootstrap_key or not hmac.compare_digest(x_bootstrap_key, BOOTSTRAP_KEY):
        raise HTTPException(status_code=403, detail="مفتاح التهيئة غير صحيح")
    if db.scalar(select(User.id).limit(1)):
        raise HTTPException(status_code=409, detail="تم إنشاء المالك بالفعل؛ عطّل مفتاح التهيئة")
    user = User(username=body.username.lower(), full_name=body.full_name, password_hash=password_hash.hash(body.password), role="owner")
    db.add(user)
    db.commit()
    db.refresh(user)
    return {"id": user.id, "username": user.username, "role": user.role}

def issue_refresh_token(user: User, db: Session) -> str:
    raw = secrets.token_urlsafe(48)
    digest = hashlib.sha256(raw.encode()).hexdigest()
    db.add(RefreshSession(user_id=user.id, token_hash=digest, expires_at=datetime.now(timezone.utc) + timedelta(days=30)))
    return raw

@app.post("/api/v1/auth/login")
def login(body: LoginInput, db: Session = Depends(db_session)):
    user = db.scalar(select(User).where(User.username == body.username.lower()))
    if not user or not user.active or not password_hash.verify(body.password, user.password_hash):
        raise HTTPException(status_code=401, detail="اسم المستخدم أو كلمة المرور غير صحيحة")
    refresh_token = issue_refresh_token(user, db)
    db.commit()
    return {"access_token": issue_token(user), "refresh_token": refresh_token, "token_type": "bearer", "expires_in": ACCESS_TOKEN_MINUTES * 60, "user": {"id": user.id, "username": user.username, "full_name": user.full_name, "role": user.role}}

class RefreshInput(BaseModel):
    refresh_token: str = Field(min_length=20, max_length=256)

@app.post("/api/v1/auth/refresh")
def refresh(body: RefreshInput, db: Session = Depends(db_session)):
    digest = hashlib.sha256(body.refresh_token.encode()).hexdigest()
    session = db.scalar(select(RefreshSession).where(RefreshSession.token_hash == digest, RefreshSession.revoked.is_(False)))
    now = datetime.now(timezone.utc)
    if not session or session.expires_at.replace(tzinfo=timezone.utc) <= now:
        raise HTTPException(status_code=401, detail="جلسة التجديد غير صالحة؛ سجّل الدخول مجددًا")
    user = db.get(User, session.user_id)
    if not user or not user.active:
        raise HTTPException(status_code=401, detail="الحساب غير نشط")
    # Atomic compare-and-set: two concurrent refresh requests cannot both rotate
    # the same one-time token successfully.
    changed = db.execute(
        update(RefreshSession)
        .where(RefreshSession.id == session.id, RefreshSession.revoked.is_(False))
        .values(revoked=True)
        .execution_options(synchronize_session=False)
    )
    if changed.rowcount != 1:
        raise HTTPException(status_code=401, detail="تم استخدام رمز التجديد بالفعل؛ سجّل الدخول مجددًا")
    replacement = issue_refresh_token(user, db)
    db.commit()
    return {"access_token": issue_token(user), "refresh_token": replacement, "token_type": "bearer", "expires_in": ACCESS_TOKEN_MINUTES * 60}

@app.post("/api/v1/auth/logout")
def logout(body: RefreshInput, user: User = Depends(current_user), db: Session = Depends(db_session)):
    digest = hashlib.sha256(body.refresh_token.encode()).hexdigest()
    session = db.scalar(select(RefreshSession).where(RefreshSession.token_hash == digest, RefreshSession.user_id == user.id, RefreshSession.revoked.is_(False)))
    if session:
        session.revoked = True
        db.commit()
    return {"status": "logged_out"}

@app.post("/api/v1/users", status_code=201)
def create_user(body: OwnerSetup, role: Literal["manager", "cashier", "technician"] = "cashier", owner: User = Depends(require_roles("owner")), db: Session = Depends(db_session)):
    if db.scalar(select(User.id).where(User.username == body.username.lower())):
        raise HTTPException(status_code=409, detail="اسم المستخدم مستخدم بالفعل")
    user = User(username=body.username.lower(), full_name=body.full_name, password_hash=password_hash.hash(body.password), role=role)
    db.add(user)
    db.commit()
    return {"id": user.id, "username": user.username, "role": user.role}

@app.post("/api/v1/users/{user_id}/status")
def update_user_status(
    user_id: str,
    body: UserStatusInput,
    owner: User = Depends(require_roles("owner")),
    db: Session = Depends(db_session),
):
    try:
        user_uuid = str(uuid.UUID(user_id))
    except ValueError:
        raise HTTPException(status_code=422, detail="معرّف المستخدم غير صالح")
    target = db.get(User, user_uuid)
    if not target:
        raise HTTPException(status_code=404, detail="المستخدم غير موجود")
    if target.id == owner.id and not body.active:
        raise HTTPException(status_code=409, detail="لا يمكن للمالك تعطيل حسابه الحالي")
    if target.role == "owner" and target.active and not body.active:
        active_owners = db.scalar(
            select(func.count(User.id)).where(User.role == "owner", User.active.is_(True))
        ) or 0
        if active_owners <= 1:
            raise HTTPException(status_code=409, detail="لا يمكن تعطيل آخر حساب مالك نشط")
    target.active = body.active
    db.add(AuditLog(
        user_id=owner.id,
        action="user.status",
        entity_id=target.id,
        details_json=json.dumps({"active": body.active, "username": target.username}, ensure_ascii=False),
    ))
    if not body.active:
        db.execute(
            update(RefreshSession)
            .where(RefreshSession.user_id == target.id, RefreshSession.revoked.is_(False))
            .values(revoked=True)
        )
    db.commit()
    return {"id": target.id, "active": target.active}


@app.get("/api/v1/users")
def list_users(owner: User = Depends(require_roles("owner")), db: Session = Depends(db_session)):
    rows = db.scalars(select(User).order_by(User.full_name)).all()
    return [
        {
            "id": item.id,
            "username": item.username,
            "full_name": item.full_name,
            "role": item.role,
            "active": item.active,
            "created_at": item.created_at.isoformat(),
        }
        for item in rows
    ]


@app.post("/api/v1/products", status_code=201)
def create_product(body: ProductInput, user: User = Depends(require_roles("owner", "manager")), db: Session = Depends(db_session)):
    if db.scalar(select(Product.id).where(Product.sku == body.sku)):
        raise HTTPException(status_code=409, detail="كود المنتج موجود بالفعل")
    product = Product(**body.model_dump())
    db.add(product)
    db.flush()
    db.add(AuditLog(user_id=user.id, action="product.create", entity_id=product.id, details_json=json.dumps(body.model_dump(), ensure_ascii=False)))
    db.commit()
    return {"id": product.id, **body.model_dump()}

@app.get("/api/v1/products")
def list_products(user: User = Depends(current_user), db: Session = Depends(db_session)):
    rows = db.scalars(select(Product).where(Product.active.is_(True)).order_by(Product.name)).all()
    return [{"id": p.id, "sku": p.sku, "name": p.name, "quantity": p.quantity, "purchase_price_piasters": p.purchase_price_piasters, "sale_price_piasters": p.sale_price_piasters} for p in rows]

def process_sale(event: SyncItem, device_id: str, user: User, db: Session) -> dict[str, Any]:
    if user.role not in {"owner", "manager", "cashier"}:
        raise HTTPException(status_code=403, detail="ليس لديك صلاحية لتسجيل المبيعات")
    try:
        event_uuid = str(uuid.UUID(event.event_id))
    except ValueError:
        raise HTTPException(status_code=422, detail="event_id يجب أن يكون UUID صالحًا")

    payload_hash = hashlib.sha256(
        json.dumps(event.payload, sort_keys=True, ensure_ascii=False).encode()
    ).hexdigest()
    previous = db.get(SyncEvent, event_uuid)
    if previous:
        if (
            previous.payload_hash != payload_hash
            or previous.event_type != event.event_type
            or previous.user_id != user.id
            or previous.device_id != device_id
        ):
            raise HTTPException(status_code=409, detail="event_id مستخدم سابقًا ببيانات أو جهاز أو حساب مختلف")
        return json.loads(previous.result_json)

    lines = event.payload.get("lines")
    if not isinstance(lines, list) or not 1 <= len(lines) <= 200:
        raise HTTPException(status_code=422, detail="الفاتورة يجب أن تحتوي من صنف واحد إلى 200 صنف")

    prepared = []
    seen_products: set[str] = set()
    for line in lines:
        if not isinstance(line, dict):
            raise HTTPException(status_code=422, detail="بيانات أحد أصناف الفاتورة غير صالحة")
        try:
            product_id = str(uuid.UUID(str(line.get("product_id", ""))))
        except (ValueError, TypeError, AttributeError):
            raise HTTPException(status_code=422, detail="معرّف أحد المنتجات غير صالح")
        if product_id in seen_products:
            raise HTTPException(status_code=422, detail="يجب دمج الكميات المكررة للصنف في سطر واحد")
        seen_products.add(product_id)

        qty = line.get("quantity")
        if not isinstance(qty, int) or isinstance(qty, bool) or not 1 <= qty <= 100000:
            raise HTTPException(status_code=422, detail="كمية الصنف غير صحيحة")
        product = db.get(Product, product_id)
        if not product or not product.active:
            raise HTTPException(status_code=404, detail="أحد المنتجات غير موجود")
        prepared.append((product, qty, product.sale_price_piasters, product.purchase_price_piasters))

    # Claim the event ID inside the event savepoint before touching stock. The
    # unique primary key serializes concurrent replays on PostgreSQL as well.
    claim = SyncEvent(
        event_id=event_uuid,
        device_id=device_id,
        user_id=user.id,
        event_type=event.event_type,
        payload_hash=payload_hash,
        result_json="{}",
    )
    db.add(claim)
    db.flush()

    total = 0
    for product, qty, price, cost in prepared:
        # Atomic conditional decrement prevents negative stock when clients sync concurrently.
        changed = db.execute(
            update(Product)
            .where(Product.id == product.id, Product.quantity >= qty, Product.active.is_(True))
            .values(quantity=Product.quantity - qty)
        )
        if changed.rowcount != 1:
            raise HTTPException(status_code=409, detail=f"المخزون غير كافٍ للصنف: {product.name}")
        total += price * qty

    sale_id = str(uuid.uuid4())
    sale = Sale(id=sale_id, event_id=event_uuid, user_id=user.id, total_piasters=total)
    db.add(sale)
    for product, qty, price, cost in prepared:
        db.add(SaleLine(sale_id=sale_id, product_id=product.id, quantity=qty, unit_price_piasters=price, unit_cost_piasters=cost))
        db.add(StockMovement(product_id=product.id, user_id=user.id, movement_type="sale", quantity_delta=-qty, reference_id=sale_id))

    result = {"status": "accepted", "event_id": event_uuid, "sale_id": sale_id, "total_piasters": total}
    claim.result_json = json.dumps(result, ensure_ascii=False)
    db.add(AuditLog(user_id=user.id, action="sale.create", entity_id=sale_id, details_json=json.dumps({"event_id": event_uuid, "total_piasters": total})))
    return result


def process_offline_event(event: SyncItem, device_id: str, user: User, db: Session) -> dict[str, Any]:
    """Apply one non-sale offline event inside the caller's savepoint."""
    try:
        event_uuid = str(uuid.UUID(event.event_id))
    except (ValueError, TypeError, AttributeError):
        raise HTTPException(status_code=422, detail="event_id يجب أن يكون UUID صالحًا")

    payload_hash = hashlib.sha256(
        json.dumps(event.payload, sort_keys=True, ensure_ascii=False).encode()
    ).hexdigest()
    previous = db.get(SyncEvent, event_uuid)
    if previous:
        if (
            previous.payload_hash != payload_hash
            or previous.event_type != event.event_type
            or previous.user_id != user.id
            or previous.device_id != device_id
        ):
            raise HTTPException(status_code=409, detail="event_id مستخدم سابقًا ببيانات أو جهاز أو حساب مختلف")
        return json.loads(previous.result_json)

    allowed_roles = {
        "product.create": {"owner", "manager"},
        "customer.create": {"owner", "manager", "cashier", "technician"},
        "supplier.create": {"owner", "manager"},
        "purchase.create": {"owner", "manager"},
        "debt.create": {"owner", "manager", "cashier"},
        "debt.payment": {"owner", "manager", "cashier"},
        "expense.create": {"owner", "manager"},
        "work_order.create": {"owner", "manager", "cashier", "technician"},
        "work_order.status": {"owner", "manager", "technician"},
    }
    if user.role not in allowed_roles.get(event.event_type, set()):
        raise HTTPException(status_code=403, detail="ليس لديك صلاحية لمزامنة هذه العملية")

    payload = event.payload
    entity_id = None
    entity_type = None
    try:
        if event.event_type == "product.create":
            body = ProductInput.model_validate(payload)
            entity_id = str(uuid.UUID(str(payload.get("id") or uuid.uuid4())))
            entity_type = "product"
            if db.get(Product, entity_id) or db.scalar(select(Product.id).where(Product.sku == body.sku)):
                raise HTTPException(status_code=409, detail="معرّف المنتج أو كوده موجود بالفعل")
            product = Product(id=entity_id, **body.model_dump())
            db.add(product)
            db.add(AuditLog(user_id=user.id, action="product.create", entity_id=entity_id, details_json=json.dumps(body.model_dump(), ensure_ascii=False)))

        elif event.event_type == "customer.create":
            body = CustomerInput.model_validate(payload)
            entity_id = str(uuid.UUID(str(payload.get("id") or uuid.uuid4())))
            entity_type = "customer"
            if db.get(Customer, entity_id):
                raise HTTPException(status_code=409, detail="معرّف العميل موجود بالفعل")
            db.add(Customer(id=entity_id, **body.model_dump()))

        elif event.event_type == "supplier.create":
            body = SupplierInput.model_validate(payload)
            entity_id = str(uuid.UUID(str(payload.get("id") or uuid.uuid4())))
            entity_type = "supplier"
            if db.get(Supplier, entity_id):
                raise HTTPException(status_code=409, detail="معرّف المورد موجود بالفعل")
            db.add(Supplier(id=entity_id, **body.model_dump()))

        elif event.event_type == "purchase.create":
            body = PurchaseInput.model_validate({**payload, "idempotency_key": event_uuid})
            entity_type = "purchase"
            if body.supplier_id and not db.get(Supplier, body.supplier_id):
                raise HTTPException(status_code=404, detail="المورد غير موجود")
            prepared = []
            for line in body.lines:
                try:
                    product_id = str(uuid.UUID(line.product_id))
                except (ValueError, TypeError):
                    raise HTTPException(status_code=422, detail="معرّف المنتج غير صالح")
                product = db.get(Product, product_id)
                if not product or not product.active:
                    raise HTTPException(status_code=404, detail="أحد المنتجات غير موجود")
                prepared.append((product, line.quantity, line.unit_cost_piasters))
            purchase = Purchase(
                idempotency_key=event_uuid,
                supplier_id=body.supplier_id,
                user_id=user.id,
                total_piasters=0,
            )
            db.add(purchase)
            db.flush()
            total = 0
            for product, quantity, unit_cost in prepared:
                changed = db.execute(
                    update(Product)
                    .where(Product.id == product.id, Product.active.is_(True))
                    .values(
                        quantity=Product.quantity + quantity,
                        purchase_price_piasters=unit_cost,
                    )
                )
                if changed.rowcount != 1:
                    raise HTTPException(status_code=409, detail="تعذر تحديث مخزون أحد المنتجات")
                total += quantity * unit_cost
                db.add(PurchaseLine(
                    purchase_id=purchase.id,
                    product_id=product.id,
                    quantity=quantity,
                    unit_cost_piasters=unit_cost,
                ))
                db.add(StockMovement(
                    product_id=product.id,
                    user_id=user.id,
                    movement_type="purchase",
                    quantity_delta=quantity,
                    reference_id=purchase.id,
                ))
            purchase.total_piasters = total
            entity_id = purchase.id
            db.add(AuditLog(user_id=user.id, action="purchase.create", entity_id=purchase.id, details_json=json.dumps({"total_piasters": total})))

        elif event.event_type == "debt.create":
            body = DebtInput.model_validate(payload)
            try:
                entity_id = str(uuid.UUID(str(payload.get("id") or uuid.uuid4())))
            except (ValueError, TypeError):
                raise HTTPException(status_code=422, detail="معرّف الدين غير صالح")
            entity_type = "debt"
            if not db.get(Customer, body.customer_id):
                raise HTTPException(status_code=404, detail="العميل غير موجود")
            db.add(CustomerDebt(
                id=entity_id,
                customer_id=body.customer_id,
                original_piasters=body.amount_piasters,
                remaining_piasters=body.amount_piasters,
                due_date=body.due_date,
            ))

        elif event.event_type == "debt.payment":
            body = PaymentInput.model_validate({
                "amount_piasters": payload.get("amount_piasters"),
                "idempotency_key": event_uuid,
            })
            debt_id = str(uuid.UUID(str(payload.get("debt_id", ""))))
            debt = db.get(CustomerDebt, debt_id)
            if not debt:
                raise HTTPException(status_code=404, detail="الدين غير موجود")
            changed = db.execute(
                update(CustomerDebt)
                .where(CustomerDebt.id == debt_id, CustomerDebt.remaining_piasters >= body.amount_piasters)
                .values(remaining_piasters=CustomerDebt.remaining_piasters - body.amount_piasters)
            )
            if changed.rowcount != 1:
                raise HTTPException(status_code=409, detail="قيمة التحصيل أكبر من المتبقي أو تم تحديث الدين بالتزامن")
            db.refresh(debt)
            debt.status = "paid" if debt.remaining_piasters == 0 else "partial"
            payment = DebtPayment(
                debt_id=debt_id,
                user_id=user.id,
                amount_piasters=body.amount_piasters,
                idempotency_key=event_uuid,
            )
            db.add(payment)
            entity_id = payment.id
            entity_type = "debt_payment"
            db.add(AuditLog(user_id=user.id, action="debt.payment", entity_id=debt_id, details_json=json.dumps({"payment_piasters": body.amount_piasters, "remaining_piasters": debt.remaining_piasters})))

        elif event.event_type == "expense.create":
            body = ExpenseInput.model_validate(payload)
            entity_id = str(uuid.UUID(str(payload.get("id") or uuid.uuid4())))
            entity_type = "expense"
            db.add(Expense(id=entity_id, user_id=user.id, **body.model_dump()))

        elif event.event_type == "work_order.create":
            body = WorkOrderInput.model_validate(payload)
            entity_id = str(uuid.UUID(str(payload.get("id") or uuid.uuid4())))
            entity_type = "work_order"
            if not db.get(Customer, body.customer_id):
                raise HTTPException(status_code=404, detail="العميل غير موجود")
            if db.get(WorkOrder, entity_id):
                raise HTTPException(status_code=409, detail="أمر الصيانة موجود بالفعل")
            db.add(WorkOrder(id=entity_id, created_by=user.id, status="open", **body.model_dump()))
            db.add(AuditLog(user_id=user.id, action="work_order.create", entity_id=entity_id, details_json=json.dumps(body.model_dump(), ensure_ascii=False)))

        elif event.event_type == "work_order.status":
            body = WorkOrderStatusInput.model_validate(payload)
            entity_id = str(uuid.UUID(str(payload.get("work_order_id", ""))))
            entity_type = "work_order"
            order = db.get(WorkOrder, entity_id)
            if not order:
                raise HTTPException(status_code=404, detail="أمر الصيانة غير موجود")
            order.status = body.status
            order.updated_at = datetime.now(timezone.utc)
            db.add(AuditLog(user_id=user.id, action="work_order.status", entity_id=entity_id, details_json=json.dumps({"status": body.status}, ensure_ascii=False)))

        else:
            raise HTTPException(status_code=422, detail="نوع العملية غير مدعوم")

    except ValidationError as exc:
        raise HTTPException(status_code=422, detail=exc.errors(include_url=False))
    except ValueError:
        raise HTTPException(status_code=422, detail="أحد المعرفات غير صالح")

    claim = SyncEvent(
        event_id=event_uuid,
        device_id=device_id,
        user_id=user.id,
        event_type=event.event_type,
        payload_hash=payload_hash,
        result_json="{}",
    )
    db.add(claim)
    db.flush()
    result = {
        "status": "accepted",
        "event_id": event_uuid,
        "entity_type": entity_type,
        "entity_id": entity_id,
    }
    claim.result_json = json.dumps(result, ensure_ascii=False)
    return result


def process_sync_event(event: SyncItem, device_id: str, user: User, db: Session) -> dict[str, Any]:
    if event.event_type == "sale.create":
        return process_sale(event, device_id, user, db)
    return process_offline_event(event, device_id, user, db)


@app.post("/api/v1/sync/push")
def sync_push(batch: SyncBatch, user: User = Depends(require_roles("owner", "manager", "cashier", "technician")), db: Session = Depends(db_session)):
    results = []
    # Each event is isolated: a rejected event does not discard earlier acknowledged events.
    for event in batch.events:
        try:
            with db.begin_nested():
                results.append(process_sync_event(event, batch.device_id, user, db))
        except HTTPException as exc:
            results.append({"status": "rejected", "event_id": event.event_id, "code": exc.status_code, "reason": exc.detail})
        except IntegrityError:
            # A concurrent request may have claimed this UUID first. Only acknowledge
            # it as a replay when the persisted owner, device, type and payload match.
            try:
                event_uuid = str(uuid.UUID(event.event_id))
            except ValueError:
                event_uuid = ""
            previous = db.get(SyncEvent, event_uuid) if event_uuid else None
            payload_hash = hashlib.sha256(
                json.dumps(event.payload, sort_keys=True, ensure_ascii=False).encode()
            ).hexdigest()
            if previous and previous.user_id == user.id and previous.device_id == batch.device_id and previous.event_type == event.event_type and previous.payload_hash == payload_hash:
                results.append(json.loads(previous.result_json))
            elif previous:
                results.append({"status": "rejected", "event_id": event.event_id, "code": 409, "reason": "event_id مستخدم سابقًا ببيانات مختلفة"})
            else:
                raise
    db.commit()
    return {"results": results, "server_time": datetime.now(timezone.utc).isoformat()}

@app.get("/api/v1/sync/status")
def sync_status(user: User = Depends(current_user), db: Session = Depends(db_session)):
    count = db.scalar(select(SyncEvent.event_id).limit(1))
    return {"connected": True, "has_events": bool(count), "server_time": datetime.now(timezone.utc).isoformat()}


# --- Extended workshop domain: customers, suppliers, purchases, debts, payments, expenses ---
class Customer(Base):
    __tablename__ = "customers"
    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=lambda: str(uuid.uuid4()))
    name: Mapped[str] = mapped_column(String(160))
    phone: Mapped[str] = mapped_column(String(40), default="")
    motorcycle: Mapped[str] = mapped_column(String(120), default="")
    notes: Mapped[str] = mapped_column(Text, default="")
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=lambda: datetime.now(timezone.utc))

class Supplier(Base):
    __tablename__ = "suppliers"
    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=lambda: str(uuid.uuid4()))
    name: Mapped[str] = mapped_column(String(160))
    phone: Mapped[str] = mapped_column(String(40), default="")
    notes: Mapped[str] = mapped_column(Text, default="")

class Purchase(Base):
    __tablename__ = "purchases"
    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=lambda: str(uuid.uuid4()))
    idempotency_key: Mapped[str] = mapped_column(String(36), unique=True, index=True)
    supplier_id: Mapped[str | None] = mapped_column(ForeignKey("suppliers.id"), nullable=True)
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id"))
    total_piasters: Mapped[int] = mapped_column(Integer)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=lambda: datetime.now(timezone.utc))

class PurchaseLine(Base):
    __tablename__ = "purchase_lines"
    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=lambda: str(uuid.uuid4()))
    purchase_id: Mapped[str] = mapped_column(ForeignKey("purchases.id"), index=True)
    product_id: Mapped[str] = mapped_column(ForeignKey("products.id"))
    quantity: Mapped[int] = mapped_column(Integer)
    unit_cost_piasters: Mapped[int] = mapped_column(Integer)

class CustomerDebt(Base):
    __tablename__ = "customer_debts"
    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=lambda: str(uuid.uuid4()))
    customer_id: Mapped[str] = mapped_column(ForeignKey("customers.id"), index=True)
    sale_id: Mapped[str | None] = mapped_column(ForeignKey("sales.id"), nullable=True)
    original_piasters: Mapped[int] = mapped_column(Integer)
    remaining_piasters: Mapped[int] = mapped_column(Integer)
    status: Mapped[str] = mapped_column(String(16), default="open")
    due_date: Mapped[str | None] = mapped_column(String(10), nullable=True)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=lambda: datetime.now(timezone.utc))

class DebtPayment(Base):
    __tablename__ = "debt_payments"
    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=lambda: str(uuid.uuid4()))
    debt_id: Mapped[str] = mapped_column(ForeignKey("customer_debts.id"), index=True)
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id"))
    amount_piasters: Mapped[int] = mapped_column(Integer)
    idempotency_key: Mapped[str] = mapped_column(String(36), unique=True)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=lambda: datetime.now(timezone.utc))

class Expense(Base):
    __tablename__ = "expenses"
    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=lambda: str(uuid.uuid4()))
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id"))
    title: Mapped[str] = mapped_column(String(180))
    amount_piasters: Mapped[int] = mapped_column(Integer)
    notes: Mapped[str] = mapped_column(Text, default="")
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=lambda: datetime.now(timezone.utc))

class WorkOrder(Base):
    __tablename__ = "work_orders"
    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=lambda: str(uuid.uuid4()))
    customer_id: Mapped[str] = mapped_column(ForeignKey("customers.id"), index=True)
    created_by: Mapped[str] = mapped_column(ForeignKey("users.id"))
    motorcycle: Mapped[str] = mapped_column(String(120), default="")
    complaint: Mapped[str] = mapped_column(Text)
    diagnosis: Mapped[str] = mapped_column(Text, default="")
    status: Mapped[str] = mapped_column(String(24), default="open", index=True)
    labor_cost_piasters: Mapped[int] = mapped_column(Integer, default=0)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=lambda: datetime.now(timezone.utc))
    updated_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=lambda: datetime.now(timezone.utc), onupdate=lambda: datetime.now(timezone.utc))

class StockMovement(Base):
    __tablename__ = "stock_movements"
    id: Mapped[str] = mapped_column(String(36), primary_key=True, default=lambda: str(uuid.uuid4()))
    product_id: Mapped[str] = mapped_column(ForeignKey("products.id"), index=True)
    user_id: Mapped[str] = mapped_column(ForeignKey("users.id"))
    movement_type: Mapped[str] = mapped_column(String(24))
    quantity_delta: Mapped[int] = mapped_column(Integer)
    reference_id: Mapped[str] = mapped_column(String(36))
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=lambda: datetime.now(timezone.utc))

class CustomerInput(BaseModel):
    name: str = Field(min_length=2, max_length=160)
    phone: str = Field(default="", max_length=40)
    motorcycle: str = Field(default="", max_length=120)
    notes: str = Field(default="", max_length=2000)

class SupplierInput(BaseModel):
    name: str = Field(min_length=2, max_length=160)
    phone: str = Field(default="", max_length=40)
    notes: str = Field(default="", max_length=2000)

class PurchaseLineInput(BaseModel):
    product_id: str
    quantity: int = Field(gt=0, le=100000)
    unit_cost_piasters: int = Field(ge=0, le=100000000)

class PurchaseInput(BaseModel):
    idempotency_key: str
    supplier_id: str | None = None
    lines: list[PurchaseLineInput] = Field(min_length=1, max_length=200)

class DebtInput(BaseModel):
    customer_id: str
    amount_piasters: int = Field(gt=0)
    due_date: str | None = Field(default=None, pattern=r"^\\d{4}-\\d{2}-\\d{2}$")

class PaymentInput(BaseModel):
    amount_piasters: int = Field(gt=0)
    idempotency_key: str

class ExpenseInput(BaseModel):
    title: str = Field(min_length=2, max_length=180)
    amount_piasters: int = Field(gt=0)
    notes: str = Field(default="", max_length=2000)

class WorkOrderInput(BaseModel):
    customer_id: str
    motorcycle: str = Field(default="", max_length=120)
    complaint: str = Field(min_length=3, max_length=3000)
    diagnosis: str = Field(default="", max_length=3000)
    labor_cost_piasters: int = Field(default=0, ge=0, le=1000000000)

class WorkOrderStatusInput(BaseModel):
    status: Literal["open", "in_progress", "waiting_parts", "completed", "delivered", "cancelled"]

@app.post("/api/v1/work-orders", status_code=201)
def create_work_order(body: WorkOrderInput, user: User = Depends(require_roles("owner", "manager", "cashier", "technician")), db: Session = Depends(db_session)):
    if not db.get(Customer, body.customer_id):
        raise HTTPException(status_code=404, detail="العميل غير موجود")
    order = WorkOrder(created_by=user.id, **body.model_dump())
    db.add(order)
    db.flush()
    db.add(AuditLog(user_id=user.id, action="work_order.create", entity_id=order.id, details_json=json.dumps(body.model_dump(), ensure_ascii=False)))
    db.commit()
    return {"id": order.id, "customer_id": order.customer_id, "motorcycle": order.motorcycle, "complaint": order.complaint, "diagnosis": order.diagnosis, "status": order.status, "labor_cost_piasters": order.labor_cost_piasters, "created_at": order.created_at.isoformat()}

@app.get("/api/v1/work-orders")
def list_work_orders(user: User = Depends(current_user), db: Session = Depends(db_session)):
    rows = db.scalars(select(WorkOrder).order_by(WorkOrder.created_at.desc()).limit(1000)).all()
    return [{"id": x.id, "customer_id": x.customer_id, "motorcycle": x.motorcycle, "complaint": x.complaint, "diagnosis": x.diagnosis, "status": x.status, "labor_cost_piasters": x.labor_cost_piasters, "created_at": x.created_at.isoformat(), "updated_at": x.updated_at.isoformat()} for x in rows]

@app.post("/api/v1/work-orders/{work_order_id}/status")
def update_work_order_status(work_order_id: str, body: WorkOrderStatusInput, user: User = Depends(require_roles("owner", "manager", "technician")), db: Session = Depends(db_session)):
    order = db.get(WorkOrder, work_order_id)
    if not order:
        raise HTTPException(status_code=404, detail="أمر الصيانة غير موجود")
    order.status = body.status
    order.updated_at = datetime.now(timezone.utc)
    db.add(AuditLog(user_id=user.id, action="work_order.status", entity_id=order.id, details_json=json.dumps({"status": body.status})))
    db.commit()
    return {"id": order.id, "status": order.status, "updated_at": order.updated_at.isoformat()}

@app.post("/api/v1/customers", status_code=201)
def create_customer(body: CustomerInput, user: User = Depends(current_user), db: Session = Depends(db_session)):
    item = Customer(**body.model_dump())
    db.add(item)
    db.commit()
    return {"id": item.id, **body.model_dump()}

@app.get("/api/v1/customers")
def list_customers(user: User = Depends(current_user), db: Session = Depends(db_session)):
    return [{"id": x.id, "name": x.name, "phone": x.phone, "motorcycle": x.motorcycle, "notes": x.notes} for x in db.scalars(select(Customer).order_by(Customer.name)).all()]

@app.post("/api/v1/suppliers", status_code=201)
def create_supplier(body: SupplierInput, user: User = Depends(require_roles("owner", "manager")), db: Session = Depends(db_session)):
    item = Supplier(**body.model_dump())
    db.add(item)
    db.commit()
    return {"id": item.id, **body.model_dump()}

@app.get("/api/v1/suppliers")
def list_suppliers(user: User = Depends(require_roles("owner", "manager")), db: Session = Depends(db_session)):
    return [{"id": x.id, "name": x.name, "phone": x.phone, "notes": x.notes} for x in db.scalars(select(Supplier).order_by(Supplier.name)).all()]

@app.post("/api/v1/purchases", status_code=201)
def create_purchase(body: PurchaseInput, user: User = Depends(require_roles("owner", "manager")), db: Session = Depends(db_session)):
    try:
        key = str(uuid.UUID(body.idempotency_key))
    except ValueError:
        raise HTTPException(status_code=422, detail="idempotency_key يجب أن يكون UUID صالحًا")
    prior = db.scalar(select(Purchase).where(Purchase.idempotency_key == key))
    if prior:
        return {"id": prior.id, "total_piasters": prior.total_piasters, "status": "already_posted"}
    if body.supplier_id and not db.get(Supplier, body.supplier_id):
        raise HTTPException(status_code=404, detail="المورد غير موجود")
    purchase = Purchase(idempotency_key=key, supplier_id=body.supplier_id, user_id=user.id, total_piasters=0)
    db.add(purchase)
    db.flush()
    total = 0
    for line in body.lines:
        product = db.get(Product, line.product_id)
        if not product:
            raise HTTPException(status_code=404, detail="أحد المنتجات غير موجود")
        total += line.quantity * line.unit_cost_piasters
        product.quantity += line.quantity
        product.purchase_price_piasters = line.unit_cost_piasters
        db.add(PurchaseLine(purchase_id=purchase.id, product_id=product.id, quantity=line.quantity, unit_cost_piasters=line.unit_cost_piasters))
        db.add(StockMovement(product_id=product.id, user_id=user.id, movement_type="purchase", quantity_delta=line.quantity, reference_id=purchase.id))
    purchase.total_piasters = total
    db.add(AuditLog(user_id=user.id, action="purchase.create", entity_id=purchase.id, details_json=json.dumps({"total_piasters": total})))
    db.commit()
    return {"id": purchase.id, "total_piasters": total, "status": "posted"}

@app.get("/api/v1/purchases")
def list_purchases(user: User = Depends(require_roles("owner", "manager")), db: Session = Depends(db_session)):
    return [{"id": x.id, "supplier_id": x.supplier_id, "total_piasters": x.total_piasters, "created_at": x.created_at.isoformat()} for x in db.scalars(select(Purchase).order_by(Purchase.created_at.desc()).limit(500)).all()]

@app.post("/api/v1/debts", status_code=201)
def create_debt(body: DebtInput, user: User = Depends(require_roles("owner", "manager", "cashier")), db: Session = Depends(db_session)):
    if not db.get(Customer, body.customer_id):
        raise HTTPException(status_code=404, detail="العميل غير موجود")
    debt = CustomerDebt(customer_id=body.customer_id, original_piasters=body.amount_piasters, remaining_piasters=body.amount_piasters, due_date=body.due_date)
    db.add(debt)
    db.commit()
    return {"id": debt.id, "original_piasters": debt.original_piasters, "remaining_piasters": debt.remaining_piasters, "status": debt.status}

@app.get("/api/v1/debts")
def list_debts(user: User = Depends(require_roles("owner", "manager", "cashier")), db: Session = Depends(db_session)):
    rows = db.scalars(select(CustomerDebt).order_by(CustomerDebt.created_at.desc()).limit(1000)).all()
    return [{"id": x.id, "customer_id": x.customer_id, "original_piasters": x.original_piasters, "remaining_piasters": x.remaining_piasters, "status": x.status, "due_date": x.due_date} for x in rows]

@app.post("/api/v1/debts/{debt_id}/payments", status_code=201)
def pay_debt(debt_id: str, body: PaymentInput, user: User = Depends(require_roles("owner", "manager", "cashier")), db: Session = Depends(db_session)):
    try:
        key = str(uuid.UUID(body.idempotency_key))
    except ValueError:
        raise HTTPException(status_code=422, detail="idempotency_key يجب أن يكون UUID صالحًا")
    prior = db.scalar(select(DebtPayment).where(DebtPayment.idempotency_key == key))
    if prior:
        if prior.debt_id != debt_id or prior.amount_piasters != body.amount_piasters:
            raise HTTPException(status_code=409, detail="مفتاح العملية مستخدم بمحتوى مختلف")
        debt = db.get(CustomerDebt, debt_id)
        return {"payment_id": prior.id, "remaining_piasters": debt.remaining_piasters, "status": debt.status, "duplicate": True}
    debt = db.get(CustomerDebt, debt_id)
    if not debt:
        raise HTTPException(status_code=404, detail="الدين غير موجود")
    changed = db.execute(
        update(CustomerDebt)
        .where(CustomerDebt.id == debt_id, CustomerDebt.remaining_piasters >= body.amount_piasters)
        .values(remaining_piasters=CustomerDebt.remaining_piasters - body.amount_piasters)
    )
    if changed.rowcount != 1:
        raise HTTPException(status_code=409, detail="قيمة التحصيل أكبر من المتبقي أو تم تحديث الدين بالتزامن")
    db.refresh(debt)
    debt.status = "paid" if debt.remaining_piasters == 0 else "partial"
    payment = DebtPayment(debt_id=debt.id, user_id=user.id, amount_piasters=body.amount_piasters, idempotency_key=key)
    db.add(payment)
    db.add(AuditLog(user_id=user.id, action="debt.payment", entity_id=debt.id, details_json=json.dumps({"payment_piasters": body.amount_piasters, "remaining_piasters": debt.remaining_piasters})))
    db.commit()
    return {"payment_id": payment.id, "remaining_piasters": debt.remaining_piasters, "status": debt.status, "duplicate": False}

@app.post("/api/v1/expenses", status_code=201)
def create_expense(body: ExpenseInput, user: User = Depends(require_roles("owner", "manager")), db: Session = Depends(db_session)):
    expense = Expense(user_id=user.id, **body.model_dump())
    db.add(expense)
    db.flush()
    db.add(AuditLog(user_id=user.id, action="expense.create", entity_id=expense.id, details_json=json.dumps(body.model_dump(), ensure_ascii=False)))
    db.commit()
    return {"id": expense.id, "title": expense.title, "amount_piasters": expense.amount_piasters}

@app.get("/api/v1/expenses")
def list_expenses(user: User = Depends(require_roles("owner", "manager")), db: Session = Depends(db_session)):
    return [{"id": x.id, "title": x.title, "amount_piasters": x.amount_piasters, "notes": x.notes, "created_at": x.created_at.isoformat()} for x in db.scalars(select(Expense).order_by(Expense.created_at.desc()).limit(1000)).all()]

@app.get("/api/v1/dashboard/operations")
def operations_dashboard(user: User = Depends(current_user), db: Session = Depends(db_session)):
    products = db.scalars(select(Product).where(Product.active.is_(True))).all()
    open_orders = db.scalar(select(func.count(WorkOrder.id)).where(WorkOrder.status.in_(["open", "in_progress", "waiting_parts"]))) or 0
    return {
        "products_count": len(products),
        "stock_units": sum(p.quantity for p in products),
        "low_stock_count": sum(1 for p in products if p.quantity <= 3),
        "open_work_orders_count": open_orders,
    }


@app.get("/api/v1/dashboard")
def dashboard(user: User = Depends(require_roles("owner", "manager")), db: Session = Depends(db_session)):
    products = db.scalars(select(Product).where(Product.active.is_(True))).all()
    debts = db.scalars(select(CustomerDebt).where(CustomerDebt.remaining_piasters > 0)).all()
    sales = db.scalars(select(Sale)).all()
    purchases = db.scalars(select(Purchase)).all()
    expenses = db.scalars(select(Expense)).all()
    return {
        "products_count": len(products),
        "stock_units": sum(p.quantity for p in products),
        "low_stock_count": sum(1 for p in products if p.quantity <= 3),
        "sales_total_piasters": sum(x.total_piasters for x in sales),
        "purchases_total_piasters": sum(x.total_piasters for x in purchases),
        "debts_remaining_piasters": sum(x.remaining_piasters for x in debts),
        "expenses_total_piasters": sum(x.amount_piasters for x in expenses),
        "open_debts_count": len(debts),
    }

Base.metadata.create_all(engine)


@app.get("/api/v1/stock/movements")
def list_stock_movements(user: User = Depends(require_roles("owner", "manager")), db: Session = Depends(db_session)):
    rows = db.scalars(select(StockMovement).order_by(StockMovement.created_at.desc()).limit(2000)).all()
    return [{"id": x.id, "product_id": x.product_id, "movement_type": x.movement_type, "quantity_delta": x.quantity_delta, "reference_id": x.reference_id, "created_at": x.created_at.isoformat()} for x in rows]
