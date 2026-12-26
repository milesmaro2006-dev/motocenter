# حالة MotoCenter V2
## المضاف على فرع التطوير
- Backend FastAPI أولي: مصادقة، إنشاء مالك، أدوار، منتجات ومخزون.
- مزامنة أولية لأحداث البيع مع event_id idempotency.
- عملاء وموردون ومشتريات وديون وتحصيلات جزئية ومصروفات ولوحة مؤشرات أولية.
- Flutter client مبدئي يستهدف Windows وAndroid.
- SQLite محلية وoutbox لأحداث البيع، وworkflow لبناء Windows/Android.
## ما يمنع التسليم
- API_BASE_URL في workflows placeholder وليس endpoint حقيقيًا.
- لا يوجد نشر إنتاجي أو PostgreSQL production أو HTTPS أو أسرار production.
- سياسة حجز المخزون عند Offline متعدد الأجهزة غير مكتملة؛ البيع المحلي Pending ولا يضمن منع تعارض جهازين Offline.
- واجهات المشتريات والديون والعملاء والموردين والمصروفات والموظفين والفواتير والتقارير غير مكتملة.
- لا توجد migrations Alembic ولا refresh-token rotation أو استعادة كلمة المرور أو ترحيل بيانات LocalStorage القديم.
- يلزم بناء فعلي، اختبارات PostgreSQL، واختبار استعادة النسخ الاحتياطية.
**هذا فرع تطوير فقط وليس إصدارًا آمنًا للتشغيل التجاري.**
