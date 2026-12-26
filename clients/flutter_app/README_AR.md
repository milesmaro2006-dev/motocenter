# MotoCenter Flutter Client
عميل موحد أولي لـ Windows وAndroid.
## البناء
يتطلب Flutter SDK.
- أنشئ runners: `flutter create --platforms=windows,android --project-name motocenter .`
- `flutter pub get`
- Windows: `flutter build windows --release --dart-define=API_BASE_URL=https://YOUR_API_HOST`
- Android: `flutter build apk --release --dart-define=API_BASE_URL=https://YOUR_API_HOST`
## حدود النسخة
تسجيل دخول، قائمة منتجات محلية، SQLite outbox للبيع، ومزامنة عند الاتصال. عمليات البيع Offline Pending وليست مؤكدة حتى يقبلها الخادم. لا تعتمد عليها تجاريًا قبل تفعيل سياسة حجز مخزون Offline. بقية شاشات الورشة قيد التنفيذ.
