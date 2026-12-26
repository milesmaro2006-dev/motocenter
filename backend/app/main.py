from __future__ import annotations

import hashlib
import hmac
import json
import os
import uuid
from datetime import datetime, timedelta, timezone
from typing import Any, Literal

import jwt
from dotenv import load_dotenv
from fastapi import Depends, FastAPI, Header, HTTPException, status
from fastapi.middleware.cors import CORSMiddleware
from fastapi.security import HTTPAuthorizationCredentials, HTTPBearer
from pydantic import BaseModel, Field
from pwdlib import PasswordHash
from sqlalchemy import Boolean, DateTime, ForeignKey, Integer, String, Text, create_engine, select, update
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

Base.metadata.create_all(engine)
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

class ProductInput(BaseModel):
    sku: str = Field(min_length=1, max_length=80)
    name: str = Field(min_length=1, max_length=180)
    quantity: int = Field(ge=0)
    purchase_price_piasters: int = Field(ge=0)
    sale_price_piasters: int = Field(ge=0)

class SyncItem(BaseModel):
    event_id: str
    event_type: Literal["sale.create"]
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

@app.post("/api/v1/auth/login")
def login(body: LoginInput, db: Session = Depends(db_session)):
    user = db.scalar(select(User).where(User.username == body.username.lower()))
    if not user or not user.active or not password_hash.verify(body.password, user.password_hash):
        raise HTTPException(status_code=401, detail="اسم المستخدم أو كلمة المرور غير صحيحة")
    return {"access_token": issue_token(user), "token_type": "bearer", "expires_in": ACCESS_TOKEN_MINUTES * 60, "user": {"id": user.id, "username": user.username, "full_name": user.full_name, "role": user.role}}

@app.post("/api/v1/users", status_code=201)
def create_user(body: OwnerSetup, role: Literal["manager", "cashier", "technician"] = "cashier", owner: User = Depends(require_roles("owner")), db: Session = Depends(db_session)):
    if db.scalar(select(User.id).where(User.username == body.username.lower())):
        raise HTTPException(status_code=409, detail="اسم المستخدم مستخدم بالفعل")
    user = User(username=body.username.lower(), full_name=body.full_name, password_hash=password_hash.hash(body.password), role=role)
    db.add(user)
    db.commit()
    return {"id": user.id, "username": user.username, "role": user.role}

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
    try:
        event_uuid = str(uuid.UUID(event.event_id))
    except ValueError:
        raise HTTPException(status_code=422, detail="event_id يجب أن يكون UUID صالحًا")
    payload_hash = hashlib.sha256(json.dumps(event.payload, sort_keys=True, ensure_ascii=False).encode()).hexdigest()
    previous = db.get(SyncEvent, event_uuid)
    if previous:
        if previous.payload_hash != payload_hash or previous.event_type != event.event_type:
            raise HTTPException(status_code=409, detail="event_id مستخدم سابقًا بمحتوى مختلف")
        return json.loads(previous.result_json)
    lines = event.payload.get("lines")
    if not isinstance(lines, list) or not lines:
        raise HTTPException(status_code=422, detail="الفاتورة يجب أن تحتوي على صنف واحد على الأقل")
    sale_id = str(uuid.uuid4())
    total = 0
    prepared = []
    for line in lines:
        product_id = str(line.get("product_id", ""))
        qty = line.get("quantity")
        if not isinstance(qty, int) or isinstance(qty, bool) or qty <= 0:
            raise HTTPException(status_code=422, detail="كمية الصنف غير صحيحة")
        product = db.get(Product, product_id)
        if not product or not product.active:
            raise HTTPException(status_code=404, detail="أحد المنتجات غير موجود")
        # Atomic conditional decrement prevents negative stock when two clients sell concurrently.
        changed = db.execute(update(Product).where(Product.id == product_id, Product.quantity >= qty).values(quantity=Product.quantity - qty))
        if changed.rowcount != 1:
            raise HTTPException(status_code=409, detail=f"المخزون غير كافٍ للصنف: {product.name}")
        price = product.sale_price_piasters
        total += price * qty
        prepared.append((product, qty, price, product.purchase_price_piasters))
    sale = Sale(id=sale_id, event_id=event_uuid, user_id=user.id, total_piasters=total)
    db.add(sale)
    for product, qty, price, cost in prepared:
        db.add(SaleLine(sale_id=sale_id, product_id=product.id, quantity=qty, unit_price_piasters=price, unit_cost_piasters=cost))
    result = {"status": "accepted", "event_id": event_uuid, "sale_id": sale_id, "total_piasters": total}
    db.add(SyncEvent(event_id=event_uuid, device_id=device_id, user_id=user.id, event_type=event.event_type, payload_hash=payload_hash, result_json=json.dumps(result)))
    db.add(AuditLog(user_id=user.id, action="sale.create", entity_id=sale_id, details_json=json.dumps({"event_id": event_uuid, "total_piasters": total})))
    return result

@app.post("/api/v1/sync/push")
def sync_push(batch: SyncBatch, user: User = Depends(require_roles("owner", "manager", "cashier")), db: Session = Depends(db_session)):
    results = []
    # Each event is isolated: a rejected event does not discard earlier acknowledged events.
    for event in batch.events:
        try:
            with db.begin_nested():
                results.append(process_sale(event, batch.device_id, user, db))
        except HTTPException as exc:
            results.append({"status": "rejected", "event_id": event.event_id, "code": exc.status_code, "reason": exc.detail})
    db.commit()
    return {"results": results, "server_time": datetime.now(timezone.utc).isoformat()}

@app.get("/api/v1/sync/status")
def sync_status(user: User = Depends(current_user), db: Session = Depends(db_session)):
    count = db.scalar(select(SyncEvent.event_id).limit(1))
    return {"connected": True, "has_events": bool(count), "server_time": datetime.now(timezone.utc).isoformat()}
