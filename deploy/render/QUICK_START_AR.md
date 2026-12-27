# تشغيل Backend الخاص بـ MotoCenter V2 عبر Render + Neon

> هذه خطوات نشر تجريبي مجاني. لا تختَر أي خطة مدفوعة ولا تضف بطاقة.

## 1) إنشاء خدمة API

1. افتح [Render Blueprints](https://dashboard.render.com/blueprints).
2. اختر **New Blueprint Instance** ثم اربط المستودع `milesmaro2006-dev/motocenter`.
3. الفرع: `release/v2-foundation`.
4. تأكد أن Render قرأ `render.yaml` من جذر المستودع، وأن الخطة الظاهرة **Free** والمنطقة **Frankfurt**.
5. عند طلب `DATABASE_URL)، افتح Neon Console واختر مشروع `motocenter-free` ثم فرع `main` ثم **Connect** وانسخ رابط PostgreSQL لقاعدة `motocenter` ودور `motocenter_owner`.
6. احتفظ بالرابط داخل Render فقط. يجب أن يكون SQLAlchemy driver بصيغة `postgresql+psycopg://...` وأن يتضمن `sslmode=require`. لا تضعه في Git أو المحادثات.
7. راجع الخطة وتأكد أن المورد الوحيد هو Web Service بخطة Free، ثم اختر **Deploy Blueprint**.

Render ينشئ `JWT_SECRET` و`BOOTSTRAP_KEY` عشوائيًا؛ لا تحتاج إلى إدخال قيم لهما.

## 2) اختبار الخدمة

بعد أن تظهر الخدمة Live، افتح:

- `https://<service-name>.onrender.com/health`
- `https://<service-name>.onrender.com/docs`

يجب أن يعيد health قيمة `status: ok`. لا تعتبر ظهور شاشة الخدمة أو صفحة docs دليلًا على جاهزية كل الوحدات.

## 3) إنشاء حساب المالك مرة واحدة

من صفحة الخدمة في Render > Environment، انسخ قيمة `BOOTSTRAP_KEY) محليًا فقط. ثم شغّل PowerShell التالي بعد استبدال عنوان API:

```powershell
$Api = "https://YOUR-SERVICE.onrender.com"
$BootstrapKey = Read-Host "Paste BOOTSTRAP_KEY (hidden from ChatGPT)"
$Username = Read-Host "Owner username"
$FullName = Read-Host "Owner full name"
$SecurePassword = Read-Host "Owner password (12+ characters)" -AsSecureString
$Ptr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($SecurePassword)
try {
    $Password = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($Ptr)
    $Body = @{
        username = $Username
        full_name = $FullName
        password = $Password
    } | ConvertTo-Json
    Invoke-RestMethod -Method Post -Uri "$Api/api/v1/setup/owner" -Headers @{
        "X-Bootstrap-Key" = $BootstrapKey
    } -ContentType "application/json" -Body $Body
}
finally {
    if ($Ptr -ne [IntPtr]::Zero) {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($Ptr)
    }
    $Password = $null
    $BootstrapKey = $null
}
```

بعد نجاح الإنشاء، احذف متغير `BOOTSTRAP_KEY` من Render Environment ثم أعد النشر. لا تترك مفتاح التهيئة فعالًا.

## 4) توصيل العملاء

في شاشة الدخول على Windows وAndroid، أدخل نفس عنوان API:

`https://YOUR-SERVICE.onrender.com`

ثم سجّل الدخول بحساب المالك الذي أنشأته. أنشئ حسابات الموظفين من التطبيق.

## قيود يجب معرفتها

- خدمة Render Free تنام بعد 15 دقيقة بلا طلبات، وقد يستغرق أول طلب بعدها قرابة دقيقة للاستيقاظ.
- نظام الملفات على Render Free مؤقت؛ لذلك لا تخزّن قاعدة SQLite هناك. قاعدة البيانات المركزية هي Neon.
- هذه الاستضافة مناسبة لتجربة العرض والاختبار، وليست ضمان تشغيل تجاري دائم. اختبر PostgreSQL والمزامنة بين جهازين والنسخ الاحتياطي قبل أي معاملات حقيقية.
- لا توجد حاليًا ترحيلات Alembic production؛ التطبيق ينشئ الجداول عند بدء التشغيل. يجب إضافة migrations قبل تحديثات schema منتظمة.
