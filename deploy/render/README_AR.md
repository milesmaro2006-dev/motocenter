# نشر MotoCenter V2 مجانًا بدون بطاقة

## المعمارية

- **Render Free**: تشغيل FastAPI كخدمة Docker في Frankfurt.
- **Neon Free**: PostgreSQL مستقلة في Frankfurt (AWS eu-central-1).
- **Windows وAndroid**: يحتفظ كل جهاز بقاعدة SQLite محلية وOutbox؛ يواصل العمل دون إنترنت ويرسل الأحداث عند عودة الاتصال.
- **عنوان API**: رابط Render المجاني من نوع `https://<service>.onrender.com`، ويُدخل في شاشة إعداد الاتصال بالتطبيقين.

لا نستخدم Render Postgres المجانية لأن قاعدة البيانات المجانية لديهم تنتهي بعد 30 يومًا. لا تستخدم أي خدمة أو خطة مدفوعة، ولا تضف بطاقة بنكية.

## الحدود التي يجب قبولها

### Render Free
- 750 ساعة خدمة مجانية شهريًا لكل Workspace.
- الخدمة قد تدخل Sleep بعد 15 دقيقة من عدم النشاط، وقد تستغرق قرابة دقيقة لتستيقظ.
- قد يعيد Render تشغيل الخدمة في أي وقت.
- لا يوجد Persistent Disk على الخطة المجانية.
- إذا لم توجد بطاقة دفع وتجاوزت حدود الاستخدام، يتم إيقاف الخدمة بدل تحصيل تكلفة. لا تضف بطاقة إلى الحساب.

### Neon Free
- لا تتطلب بطاقة بنكية ولا تفرض اشتراكًا شهريًا.
- حدود المشروع تشمل 100 CU-hour شهريًا، و1GB تخزين، و5GB نقل بيانات.
- قاعدة البيانات تدخل Scale-to-zero بعد الخمول وتستيقظ عند الطلب.
- عند استهلاك الحصة الشهرية يتم تعليق compute حتى دورة الاستخدام التالية؛ لا نفعّل ترقية تلقائية.

راجع الحدود الحالية قبل الاعتماد: https://render.com/docs/free و https://neon.com/pricing

## إنشاء خدمة Render

قبل أي نشر، افتح https://dashboard.render.com/billing وتأكد بنفسك من عدم وجود وسيلة دفع محفوظة. إذا كانت هناك بطاقة، أزلها من إعدادات الحساب أو لا تكمل النشر. لا ترسل بيانات البطاقة أو صورًا تظهرها.

بعد التأكد:
1. افتح https://dashboard.render.com/
2. New > Web Service.
3. اختر المستودع `milesmaro2006-dev/motocenter`.
4. Branch: `release/v2-foundation`.
5. Runtime: Docker.
6. Root Directory: `backend`.
7. Dockerfile Path: `Dockerfile`.
8. Region: Frankfurt.
9. Instance Type: **Free** فقط.
10. Health Check Path: `/health`.

## متغيرات البيئة في Render

أضفها كـ Environment Variables سرية، ولا تضعها في Git:

| Key | Value |
|---|---|
| `APP_ENV` | `production` |
| `DATABASE_URL` | رابط Neon بصيغة `postgresql+psycopg://...` مع `sslmode=require` |
| `JWT_SECRET` | قيمة عشوائية قوية لا تقل عن 32 بايت |
| `JWT_ISSUER` | `motocenter` |
| `ACCESS_TOKEN_MINUTES` | `20` |
| `BOOTSTRAP_KEY` | مفتاح عشوائي طويل يستخدم مرة واحدة |
| `CORS_ORIGINS` | اتركه فارغًا ما لم تكن هناك واجهة ويب على Origin محدد |

تم تجهيز Dockerfile ليستمع إلى متغير `PORT` الذي يحدده Render، مع عامل Uvicorn واحد لتقليل الذاكرة.

## تهيئة المالك

بعد نجاح النشر، تحقق من `https://<service>.onrender.com/health`. يجب أن يعيد JSON بحالة `ok`.

أنشئ المالك مرة واحدة باستخدام:
- POST `/api/v1/setup/owner`
- Header: `X-Bootstrap-Key: <BOOTSTRAP_KEY>`
- Body:
  ```json
  {"username":"owner","full_name":"Workshop Owner","password":"USE_A_UNIQUE_PASSWORD_AT_LEAST_12_CHARS"}
  ```

بعد إنشاء المالك بنجاح، احذف متغير `BOOTSTRAP_KEY` من Render وأعد النشر. لا تترك مفتاح التهيئة فعالًا.

## النسخ الاحتياطي

لا تعتمد على Render filesystem لتخزين ملفات دائمة. احتفظ بنسخ PostgreSQL دورية خارج الخدمة، على جهاز موثوق أو وسيط منفصل، باستخدام `pg_dump` مع حفظها مشفرة. اختبر الاستعادة على قاعدة منفصلة قبل أي اعتماد تشغيلي. لا تضع ملفات النسخ أو أسرار الاتصال في Git.

## اختبارات ما قبل الاستخدام

- `/health` بعد النشر وبعد إيقاظ الخدمة من Sleep.
- إنشاء المالك ثم تعطيل BOOTSTRAP_KEY والتحقق أن إعادة طلب التهيئة تُرفض.
- تسجيل الدخول وتجديد الجلسة وتسجيل الخروج.
- اختبارات CRUD الأساسية على PostgreSQL.
- مزامنة نفس الحدث مرتين والتأكد من idempotency.
- اختبار تعارض مخزون جهازين وعدم السماح بمخزون سالب.
- اختبار انقطاع الإنترنت واستعادته على Windows وAndroid.
- تنفيذ `pg_dump` ثم استعادة النسخة على قاعدة اختبار ومقارنة السجلات والأرصدة.

## تحذير الاستخدام التجاري

هذه الاستضافة المجانية مناسبة للتجربة والاختبار، وليست ضمان تشغيل تجاري مستمر. لا تستخدمها لمعاملات ورشة حقيقية قبل إغلاق كل موانع الإصدار في `docs/RELEASE_STATUS_AR.md`. عند Sleep أو بلوغ حدود الخطة قد يتأخر الاتصال أو يتوقف مؤقتًا؛ يجب أن يظل التشغيل المحلي Offline قادرًا على حفظ المعاملات بأمان.
