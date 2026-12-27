# MotoCenter V2 — عقود API الأولية

عنوان API في الأمثلة: `https://API_HOST`. جميع المبالغ بالقروش المصرية كأعداد صحيحة.

## التهيئة لأول مرة
`POST /api/v1/setup/owner`
Header: `X-Bootstrap-Key: ONE_TIME_SECRET`
Body:
```json
{"username":"owner","full_name":"اسم المالك","password":"Strong-Password-At-Least-12"}
```
لا يوجد حساب admin افتراضي. بعد إنشاء أول مالك، غيّر/أزل BOOTSTRAP_KEY من بيئة الخادم.

## الدخول وتجديد الجلسة
- `POST /api/v1/auth/login`: username/password، يرجع access_token وrefresh_token.
- `POST /api/v1/auth/refresh`: refresh_token، يدور الرمز ويرجع زوجًا جديدًا.
- `POST /api/v1/auth/logout`: يتطلب access token وrefresh_token.

## المستخدمون
- `POST /api/v1/users?role=cashier`: owner فقط؛ الأدوار manager/cashier/technician.
- الحسابات النشطة فقط يمكنها الدخول.

## المنتجات والمخزون
- `GET /api/v1/products`: أي مستخدم مسجل.
- `POST /api/v1/products`: owner/manager.
- `GET /api/v1/stock/movements`: owner/manager.

إنشاء منتج:
```json
{"sku":"SP-001","name":"بوجيه","quantity":10,"purchase_price_piasters":2500,"sale_price_piasters":4000}
```

## المبيعات والمزامنة
`POST /api/v1/sync/push` — owner/manager/cashier.
```json
{
  "device_id":"windows-shop-01",
  "events":[{
    "event_id":"e1c6f34a-5d9c-4c7d-8d3c-6c8bba61d3e4",
    "event_type":"sale.create",
    "payload":{"lines":[{"product_id":"PRODUCT_UUID","quantity":1}]}
  }]
}
```
كل حدث يحتفظ بنفس UUID عند إعادة الإرسال. الخادم يمنع تنفيذ نفس event_id مرتين، ويرفض إعادة استخدامه بمحتوى مختلف. المخزون يُخصم داخل معاملة شرطية لمنع السالب عند تزامن المبيعات. النتيجة لكل حدث: accepted أو rejected.

## العملاء والديون
- `POST/GET /api/v1/customers`
- `POST/GET /api/v1/debts`
- `POST /api/v1/debts/{debt_id}/payments`
- التحصيل الجزئي يقبل idempotency_key UUID؛ لا يمكن تحصيل مبلغ أكبر من المتبقي.

## الموردون والمشتريات
- `POST/GET /api/v1/suppliers`: owner/manager.
- `POST/GET /api/v1/purchases`: owner/manager. يتطلب idempotency_key UUID.
- الشراء يضيف الكمية ويسجل حركة مخزون.

## المصروفات والمؤشرات
- `POST/GET /api/v1/expenses`: owner/manager.
- `GET /api/v1/dashboard`: ملخص أولي.

## رموز HTTP
- 401: جلسة مفقودة/منتهية.
- 403: الصلاحية لا تسمح.
- 404: السجل غير موجود.
- 409: تعارض مخزون أو idempotency أو عملية غير صالحة.
- 422: بيانات غير صحيحة.

## تنبيه إصدار
هذه عقود API أولية للإصدار التطويري. لم تُستكمل بعد كل متطلبات الإنتاج مثل ترحيلات Alembic، تغيير كلمة المرور/استعادتها، إدارة الأجهزة، الترقيم والفواتير، WebSocket، والنسخ الاحتياطي.
