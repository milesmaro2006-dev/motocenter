# نشر MotoCenter على خادم مجاني (Oracle Cloud)

هذه الحزمة تجهز Docker Compose لـ FastAPI + PostgreSQL + Caddy مع HTTPS تلقائيًا. لا تنشئ حساب Oracle ولا خادمًا نيابة عنك، ولا تفعل أي خدمة مدفوعة.

## مهم قبل الاستخدام

- Oracle Always Free ليس ضمان تشغيل مدى الحياة أو SLA. قد لا تتوفر سعة مجانية في كل Region، وقد تطبق Oracle شروط استرداد الموارد الخاملة.
- اختر موارد Always Free فقط في صفحة إنشاء Compute. لا توافق على ترقية Paid ولا تنشئ موارد تحمل تكلفة.
- يلزم حساب Oracle Cloud، وإكمال تحقق الحساب، وإنشاء VM مجانية ARM Ampere A1 (أو مورد مجاني متاح وقت التسجيل).
- يلزم اسم DNS مجاني يشير إلى Public IP الخاص بالـVM. مثال: DuckDNS. سجّل الاسم بنفسك ولا تضع Token في Git.
- افتح TCP 80 و443 في Oracle Security List/NSG وجدار حماية النظام. لا تفتح 5432 للعامة.
- لا توجد هنا نسخ خارج الخادم تلقائيًا؛ النسخة المحلية على نفس VM تحمي من بعض الأخطاء فقط، ولا تحمي من فقدان الخادم بالكامل. انسخ ملفات النسخ إلى جهاز منفصل دوريًا.

## 1) إنشاء الخادم

أنشئ Ubuntu ARM VM ضمن حدود Always Free فقط، مع Public IPv4. استخدم SSH key تملكه. لا تشارك المفتاح الخاص أو بيانات الدخول.

## 2) تثبيت Docker وGit

على الخادم:
```bash
sudo apt-get update
sudo apt-get install -y ca-certificates curl git openssl gzip
curl -fsSL https://get.docker.com | sudo sh
sudo usermod -aG docker "$USER"
newgrp docker
```

## 3) جلب فرع التطوير

```bash
git clone --branch release/v2-foundation https://github.com/milesmaro2006-dev/motocenter.git
cd motocenter/deploy/oracle
cp .env.example .env
chmod 600 .env
```

أنشئ الأسرار محليًا على الخادم:
```bash
openssl rand -hex 32
openssl rand -hex 32
openssl rand -hex 32
```
ضع القيم الناتجة في POSTGRES_PASSWORD وJWT_SECRET وBOOTSTRAP_KEY. لا تستخدم القيم المثال. اكتب API_HOSTNAME باسم DNS الذي أنشأته، وACME_EMAIL ببريد صالح. احتفظ بنسخة آمنة من الأسرار خارج الخادم.

## 4) تشغيل الخدمات

```bash
docker compose up -d --build
docker compose ps
docker compose logs --tail=100 api caddy
``
تحقق من:
```
https://YOUR_API_HOSTNAME/health
``
يجب أن يعرض JSON بحالة ok. لا تدخل عنوان IP أو HTTP في التطبيق؛ استخدم HTTPS hostname فقط.

## 5) إنشاء حساب المالك مرة واحدة

احتفظ بمفتاح BOOTSTRAP_KEY مؤقتًا. أرسل طلب POST إلى:
`https://YOUR_API_HOSTNAME/api/v1/setup/owner`
مع Header باسم `X-Bootstrap-Key` وقيمة BOOTSTRAP_KEY، وJSON:
```json
{"username":"owner","full_name":"Workshop Owner","password":"USE_A_UNIQUE_PASSWORD_AT_LEAST_12_CHARS"}
```
بعد نجاح إنشاء المالك، احذف BOOTSTRAP_KEY من .env أو اجعله فارغًا، ثم:
```bash
docker compose up -d --force-recreate api
```
لا تترك مفتاح التهيئة فعالًا بعد إنشاء الحساب.

## 6) النسخ الاحتياطي

```bash
chmod 700 backup.sh restore.sh
./backup.sh
crontab -e
``
أضف سطر النسخ اليومي الساعة 02:30:
```
30 2 * * * /ABSOLUTE/PATH/motocenter/deploy/oracle/backup.sh >> /ABSOLUTE/PATH/motocenter-backup.log 2>&1
```
انقل نسخة احتياطية مشفرة إلى جهاز آخر أو وسيط خارجي بشكل دوري. اختبر الاستعادة على بيئة منفصلة قبل الاعتماد على النظام. `restore.sh` يستبدل بيانات قاعدة البيانات الحالية بعد تأكيد صريح.

## 7) التحديث

قبل أي تحديث:
1. نفّذ `./backup.sh`.
2. راجع التغييرات واختبرها على بيئة منفصلة.
3. حدّث الفرع إلى commit محدد معروف، ثم نفذ `docker compose up -d --build`.
4. تحقق من `/health` ومن العمليات الأساسية.

## قيود الإصدار الحالية

- هذا النشر يستهدف فرع تطوير؛ لا تستخدمه لمعاملات ورشة حقيقية قبل إغلاق بنود RELEASE_STATUS_AR.md.
- قاعدة البيانات تستخدم SQLAlchemy `create_all` حاليًا؛ يلزم Alembic migrations قبل أي تغييرات Schema إنتاجية.
- لا يوجد حتى الآن ضمان توافر دائم؛ خادم مجاني واحد نقطة فشل واحدة.
- يلزم إعداد نسخ احتياطية خارج الخادم ومراقبة مساحة القرص والموارد.
- لا تضع أسرارًا في GitHub أو في ملفات المستودع.
