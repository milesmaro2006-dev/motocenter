import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:ui';
import 'package:workmanager/workmanager.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const apiBase = String.fromEnvironment('API_BASE_URL', defaultValue: '');
const secureStorage = FlutterSecureStorage();

@pragma('vm:entry-point')
void motoCenterBackgroundDispatcher() {
  Workmanager().executeTask((task, inputData) async {
    WidgetsFlutterBinding.ensureInitialized();
    DartPluginRegistrant.ensureInitialized();
    if (task != 'motocenter.background.sync') return true;
    try {
      await LocalStore.instance.open();
      await Api.pushPending();
      await LocalStore.instance.replaceProducts(await Api.fetchProducts());

      Future<void> refreshCache(String path, String table) async {
        try {
          final rows = await Api.getJson(path) as List<dynamic>;
          await LocalStore.instance.replaceRows(table, rows);
        } catch (_) {
          // A role-restricted endpoint or temporary error must not fail all sync.
        }
      }

      await refreshCache('/api/v1/customers', 'customers');
      await refreshCache('/api/v1/debts', 'debts');
      await refreshCache('/api/v1/work-orders', 'work_orders');
      final rawUser = await secureStorage.read(key: 'user');
      final user = rawUser == null ? <String, dynamic>{} : jsonDecode(rawUser) as Map<String, dynamic>;
      if (user['role'] == 'owner' || user['role'] == 'manager') {
        await refreshCache('/api/v1/suppliers', 'suppliers');
        await refreshCache('/api/v1/purchases', 'purchases');
        await refreshCache('/api/v1/expenses', 'expenses');
      }
      return true;
    } catch (_) {
      return false;
    }
  });
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  }
  await LocalStore.instance.open();
  if (Platform.isAndroid) {
    await Workmanager().initialize(motoCenterBackgroundDispatcher);
    await Workmanager().registerPeriodicTask(
      'motocenter-periodic-sync',
      'motocenter.background.sync',
      frequency: const Duration(minutes: 15),
      constraints: Constraints(networkType: NetworkType.connected),
      existingWorkPolicy: ExistingPeriodicWorkPolicy.update,
    );
  }
  runApp(const MotoCenterApp());
}

class LocalStore {
  LocalStore._();
  static final instance = LocalStore._();
  static const _cacheTables = {'customers', 'suppliers', 'purchases', 'debts', 'expenses', 'work_orders'};
  Database? _db;
  Database get db => _db!;

  Future<void> _createAuxTables(DatabaseExecutor db) async {
    await db.execute('CREATE TABLE IF NOT EXISTS customers(id TEXT PRIMARY KEY, name TEXT NOT NULL, phone TEXT, motorcycle TEXT, notes TEXT)');
    await db.execute('CREATE TABLE IF NOT EXISTS suppliers(id TEXT PRIMARY KEY, name TEXT NOT NULL, phone TEXT, notes TEXT)');
    await db.execute('CREATE TABLE IF NOT EXISTS purchases(id TEXT PRIMARY KEY, supplier_id TEXT, total_piasters INTEGER NOT NULL, created_at TEXT)');
    await db.execute('CREATE TABLE IF NOT EXISTS debts(id TEXT PRIMARY KEY, customer_id TEXT NOT NULL, original_piasters INTEGER NOT NULL, remaining_piasters INTEGER NOT NULL, status TEXT NOT NULL, due_date TEXT)');
    await db.execute('CREATE TABLE IF NOT EXISTS expenses(id TEXT PRIMARY KEY, title TEXT NOT NULL, amount_piasters INTEGER NOT NULL, notes TEXT, created_at TEXT)');
    await db.execute('CREATE TABLE IF NOT EXISTS work_orders(id TEXT PRIMARY KEY, customer_id TEXT NOT NULL, motorcycle TEXT, complaint TEXT NOT NULL, diagnosis TEXT, status TEXT NOT NULL, labor_cost_piasters INTEGER NOT NULL, created_at TEXT, updated_at TEXT)');
  }

  Future<void> open() async {
    final dir = await getApplicationSupportDirectory();
    _db = await openDatabase(
      p.join(dir.path, 'motocenter_local.db'),
      version: 3,
      onCreate: (db, version) async {
        await db.execute('CREATE TABLE products(id TEXT PRIMARY KEY, sku TEXT, name TEXT NOT NULL, quantity INTEGER NOT NULL, purchase_price_piasters INTEGER NOT NULL, sale_price_piasters INTEGER NOT NULL)');
        await db.execute("CREATE TABLE outbox(event_id TEXT PRIMARY KEY, event_type TEXT NOT NULL, payload TEXT NOT NULL, created_at TEXT NOT NULL, state TEXT NOT NULL DEFAULT 'pending', error TEXT)");
        await _createAuxTables(db);
      },
      onUpgrade: (db, oldVersion, newVersion) async {
        if (oldVersion < 3) await _createAuxTables(db);
      },
    );
  }
  Future<List<Map<String, Object?>>> products() => db.query('products', orderBy: 'name');
  Future<void> replaceProducts(List<dynamic> items) async {
    await db.transaction((txn) async {
      await txn.delete('products');
      final batch = txn.batch();
      for (final item in items) {
        batch.insert('products', Map<String, Object?>.from(item as Map), conflictAlgorithm: ConflictAlgorithm.replace);
      }
      await batch.commit(noResult: true);
    });
  }
  Future<void> queueSale(String productId, int quantity) async {
    if (quantity <= 0) throw ArgumentError.value(quantity, 'quantity');
    final id = _uuid();
    // Local stock and the outbox row are one transaction: never leave a half-sale.
    await db.transaction((txn) async {
      final changed = await txn.rawUpdate(
        'UPDATE products SET quantity = quantity - ? WHERE id = ? AND quantity >= ?',
        [quantity, productId, quantity],
      );
      if (changed != 1) throw Exception('المخزون المحلي غير كافٍ');
      await txn.insert('outbox', {
        'event_id': id,
        'event_type': 'sale.create',
        'payload': jsonEncode({'lines': [{'product_id': productId, 'quantity': quantity}]}),
        'created_at': DateTime.now().toUtc().toIso8601String(),
        'state': 'pending',
      });
    });
  }
  Future<List<Map<String, Object?>>> pending({int limit = 100}) =>
      db.query('outbox', where: "state = 'pending'", orderBy: 'created_at ASC, rowid ASC', limit: limit);
  Future<int> pendingCount() async =>
      Sqflite.firstIntValue(await db.rawQuery("SELECT COUNT(*) FROM outbox WHERE state = 'pending'")) ?? 0;
  Future<List<Map<String, Object?>>> conflicts() =>
      db.query('outbox', where: "state = 'conflict'", orderBy: 'created_at DESC', limit: 50);
  Future<void> markEvent(String id, String state, [String? error]) =>
      db.update('outbox', {'state': state, 'error': error}, where: 'event_id = ?', whereArgs: [id]);
  Future<void> retryEvent(String id) =>
      db.update('outbox', {'state': 'pending', 'error': null}, where: 'event_id = ? AND state = ?', whereArgs: [id, 'conflict']);

  Future<List<Map<String, Object?>>> cachedRows(String table) {
    if (!_cacheTables.contains(table)) throw ArgumentError.value(table, 'table');
    return db.query(table, orderBy: table == 'expenses' || table == 'purchases' || table == 'work_orders' ? 'created_at DESC' : table == 'debts' ? 'id DESC' : 'name');
  }

  Future<void> replaceRows(String table, List<dynamic> items) async {
    if (!_cacheTables.contains(table)) throw ArgumentError.value(table, 'table');
    await db.transaction((txn) async {
      final oldRows = await txn.query(table);
      final unresolved = await txn.query('outbox', where: "state IN ('pending', 'conflict')");
      final preserveIds = <String>{};
      final tableByEvent = {
        'customer.create': 'customers',
        'supplier.create': 'suppliers',
        'purchase.create': 'purchases',
        'debt.create': 'debts',
        'expense.create': 'expenses',
        'work_order.create': 'work_orders',
        'work_order.status': 'work_orders',
      };
      for (final event in unresolved) {
        if (tableByEvent[event['event_type']] != table) continue;
        final eventType = event['event_type'];
        final payload = jsonDecode(event['payload'] as String) as Map<String, dynamic>;
        final localId = eventType == 'purchase.create'
            ? event['event_id']
            : eventType == 'work_order.status' ? payload['work_order_id'] : payload['id'];
        if (localId != null) preserveIds.add(localId.toString());
      }

      await txn.delete(table);
      final batch = txn.batch();
      final remoteIds = <String>{};
      for (final item in items) {
        final row = Map<String, Object?>.from(item as Map);
        remoteIds.add(row['id'].toString());
        batch.insert(table, row, conflictAlgorithm: ConflictAlgorithm.replace);
      }
      for (final row in oldRows) {
        final id = row['id']?.toString();
        if (id != null && preserveIds.contains(id) && !remoteIds.contains(id)) {
          batch.insert(table, row, conflictAlgorithm: ConflictAlgorithm.replace);
        }
      }
      await batch.commit(noResult: true);
    });
  }

  Future<String> queueEvent(
    String eventType,
    Map<String, dynamic> payload, {
    String? table,
    Map<String, Object?>? localRow,
  }) async {
    if (table != null && !_cacheTables.contains(table)) throw ArgumentError.value(table, 'table');
    final eventId = _uuid();
    await db.transaction((txn) async {
      await txn.insert('outbox', {
        'event_id': eventId,
        'event_type': eventType,
        'payload': jsonEncode(payload),
        'created_at': DateTime.now().toUtc().toIso8601String(),
        'state': 'pending',
      });
      if (table != null && localRow != null) {
        await txn.insert(table, localRow, conflictAlgorithm: ConflictAlgorithm.replace);
      }
    });
    return eventId;
  }

  Future<String> queueProduct(Map<String, dynamic> payload) async {
    final id = payload['id'] as String? ?? _uuid();
    final eventId = _uuid();
    final row = <String, Object?>{
      'id': id,
      'sku': payload['sku'],
      'name': payload['name'],
      'quantity': payload['quantity'],
      'purchase_price_piasters': payload['purchase_price_piasters'],
      'sale_price_piasters': payload['sale_price_piasters'],
    };
    await db.transaction((txn) async {
      await txn.insert('outbox', {
        'event_id': eventId,
        'event_type': 'product.create',
        'payload': jsonEncode({...payload, 'id': id}),
        'created_at': DateTime.now().toUtc().toIso8601String(),
        'state': 'pending',
      });
      await txn.insert('products', row, conflictAlgorithm: ConflictAlgorithm.replace);
    });
    return eventId;
  }

  Future<String> queuePurchase({
    required String productId,
    required int quantity,
    required int unitCostPiasters,
    String? supplierId,
  }) async {
    if (quantity <= 0 || unitCostPiasters < 0) throw ArgumentError('بيانات الشراء غير صحيحة');
    final eventId = _uuid();
    final purchaseRow = <String, Object?>{
      'id': eventId,
      'supplier_id': supplierId,
      'total_piasters': quantity * unitCostPiasters,
      'created_at': DateTime.now().toUtc().toIso8601String(),
    };
    await db.transaction((txn) async {
      final changed = await txn.rawUpdate(
        'UPDATE products SET quantity = quantity + ?, purchase_price_piasters = ? WHERE id = ?',
        [quantity, unitCostPiasters, productId],
      );
      if (changed != 1) throw Exception('المنتج غير موجود محليًا');
      await txn.insert('outbox', {
        'event_id': eventId,
        'event_type': 'purchase.create',
        'payload': jsonEncode({
          if (supplierId != null) 'supplier_id': supplierId,
          'lines': [{'product_id': productId, 'quantity': quantity, 'unit_cost_piasters': unitCostPiasters}],
        }),
        'created_at': DateTime.now().toUtc().toIso8601String(),
        'state': 'pending',
      });
      await txn.insert('purchases', purchaseRow, conflictAlgorithm: ConflictAlgorithm.replace);
    });
    return eventId;
  }

  Future<String> queueWorkOrderStatus(String workOrderId, String status) async {
    const allowed = {'open', 'in_progress', 'waiting_parts', 'completed', 'delivered', 'cancelled'};
    if (!allowed.contains(status)) throw ArgumentError.value(status, 'status');
    final eventId = _uuid();
    final now = DateTime.now().toUtc().toIso8601String();
    await db.transaction((txn) async {
      final changed = await txn.update('work_orders', {'status': status, 'updated_at': now}, where: 'id = ?', whereArgs: [workOrderId]);
      if (changed != 1) throw Exception('أمر الصيانة غير موجود محليًا');
      await txn.insert('outbox', {
        'event_id': eventId,
        'event_type': 'work_order.status',
        'payload': jsonEncode({'work_order_id': workOrderId, 'status': status}),
        'created_at': now,
        'state': 'pending',
      });
    });
    return eventId;
  }

  Future<String> queueDebtPayment(String debtId, int amountPiasters) async {
    if (amountPiasters <= 0) throw ArgumentError.value(amountPiasters, 'amountPiasters');
    final eventId = _uuid();
    await db.transaction((txn) async {
      final rows = await txn.query('debts', where: 'id = ?', whereArgs: [debtId], limit: 1);
      if (rows.isEmpty) throw Exception('الدين غير موجود في البيانات المحلية');
      final remaining = rows.first['remaining_piasters'] as int;
      if (amountPiasters > remaining) throw Exception('قيمة التحصيل أكبر من المتبقي');
      final next = remaining - amountPiasters;
      await txn.update('debts', {
        'remaining_piasters': next,
        'status': next == 0 ? 'paid' : 'partial',
      }, where: 'id = ?', whereArgs: [debtId]);
      await txn.insert('outbox', {
        'event_id': eventId,
        'event_type': 'debt.payment',
        'payload': jsonEncode({'debt_id': debtId, 'amount_piasters': amountPiasters}),
        'created_at': DateTime.now().toUtc().toIso8601String(),
        'state': 'pending',
      });
    });
    return eventId;
  }
}

String _uuid() {
  final random = Random.secure();
  final bytes = List<int>.generate(16, (_) => random.nextInt(256));
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
}

class Api {
  static Future<String> baseUrl() async {
    final saved = await secureStorage.read(key: 'api_base_url');
    final configured = saved?.trim().isNotEmpty == true ? saved!.trim() : apiBase.trim();
    if (configured.isEmpty) throw Exception('اضبط رابط الخادم أولًا، مثل https://api.example.com');
    return configured.replaceFirst(RegExp(r'/+$'), '');
  }

  static Future<void> setBaseUrl(String raw) async {
    final value = raw.trim().replaceFirst(RegExp(r'/+$'), '');
    final uri = Uri.tryParse(value);
    if (uri == null || !uri.hasAuthority || uri.host.isEmpty || !['http', 'https'].contains(uri.scheme)) {
      throw Exception('رابط الخادم غير صالح. استخدم https:// أو http://');
    }
    if (uri.scheme != 'https' && !['localhost', '127.0.0.1', '10.0.2.2'].contains(uri.host)) {
      throw Exception('استخدم HTTPS عند الاتصال بخادم خارجي لحماية بيانات الدخول');
    }
    await secureStorage.write(key: 'api_base_url', value: value);
  }

  static Future<Uri> endpoint(String path) async => Uri.parse('${await baseUrl()}$path');

  static Future<String> deviceId() async {
    final stored = await secureStorage.read(key: 'device_id');
    if (stored != null && stored.isNotEmpty) return stored;
    final id = _uuid();
    await secureStorage.write(key: 'device_id', value: id);
    return id;
  }

  static Future<Map<String, String>> headers({bool auth = true}) async {
    final token = await secureStorage.read(key: 'access_token');
    return {'Content-Type': 'application/json', if (auth && token != null) 'Authorization': 'Bearer $token'};
  }

  static Future<http.Response> request(
    String method,
    String path, {
    Map<String, dynamic>? body,
  }) async {
    Future<http.Response> send() async {
      final uri = await endpoint(path);
      final requestHeaders = await headers();
      final encoded = body == null ? null : jsonEncode(body);
      switch (method) {
        case 'GET':
          return http.get(uri, headers: requestHeaders).timeout(const Duration(seconds: 15));
        case 'POST':
          return http.post(uri, headers: requestHeaders, body: encoded).timeout(const Duration(seconds: 20));
        default:
          throw ArgumentError.value(method, 'method', 'Unsupported API method');
      }
    }

    var response = await send();
    if (response.statusCode == 401) {
      await refreshTokens();
      response = await send();
    }
    return response;
  }

  static dynamic decodeResponse(http.Response response) {
    dynamic data;
    try {
      data = response.body.isEmpty ? null : jsonDecode(response.body);
    } catch (_) {
      throw Exception('استجابة غير مفهومة من الخادم (${response.statusCode})');
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final detail = data is Map ? data['detail'] : null;
      throw Exception(detail?.toString() ?? 'فشل الطلب (${response.statusCode})');
    }
    return data;
  }

  static Future<dynamic> getJson(String path) async =>
      decodeResponse(await request('GET', path));

  static Future<dynamic> postJson(String path, Map<String, dynamic> body) async =>
      decodeResponse(await request('POST', path, body: body));
  static Future<Map<String, dynamic>> login(String username, String password) async {
    final response = await http.post(await endpoint('/api/v1/auth/login'), headers: await headers(auth: false), body: jsonEncode({'username': username, 'password': password})).timeout(const Duration(seconds: 12));
    final data = jsonDecode(response.body) as Map<String, dynamic>;
    if (response.statusCode != 200) throw Exception(data['detail'] ?? 'تعذر تسجيل الدخول');
    await secureStorage.write(key: 'access_token', value: data['access_token'] as String);
    await secureStorage.write(key: 'refresh_token', value: data['refresh_token'] as String);
    await secureStorage.write(key: 'user', value: jsonEncode(data['user']));
    return data['user'] as Map<String, dynamic>;
  }
  static Future<void> refreshTokens() async {
    final refresh = await secureStorage.read(key: 'refresh_token');
    if (refresh == null) throw Exception('انتهت الجلسة؛ اتصل بالإنترنت وسجّل الدخول');
    final response = await http.post(await endpoint('/api/v1/auth/refresh'), headers: await headers(auth: false), body: jsonEncode({'refresh_token': refresh})).timeout(const Duration(seconds: 12));
    if (response.statusCode != 200) {
      await secureStorage.delete(key: 'access_token');
      await secureStorage.delete(key: 'refresh_token');
      await secureStorage.delete(key: 'user');
      throw Exception('انتهت الجلسة؛ سجّل الدخول مجددًا');
    }
    final data = jsonDecode(response.body) as Map<String, dynamic>;
    await secureStorage.write(key: 'access_token', value: data['access_token'] as String);
    await secureStorage.write(key: 'refresh_token', value: data['refresh_token'] as String);
  }
  static Future<List<dynamic>> fetchProducts() async {
    var response = await http.get(await endpoint('/api/v1/products'), headers: await headers()).timeout(const Duration(seconds: 12));
    if (response.statusCode == 401) {
      await refreshTokens();
      response = await http.get(await endpoint('/api/v1/products'), headers: await headers()).timeout(const Duration(seconds: 12));
    }
    if (response.statusCode != 200) throw Exception('تعذر تحميل المنتجات (${response.statusCode})');
    return jsonDecode(response.body) as List<dynamic>;
  }
  static Future<void> pushPending() async {
    // The API accepts at most 100 events per request. Drain every batch before
    // refreshing the product cache, otherwise unsent local sales could be hidden.
    while (true) {
      final pending = await LocalStore.instance.pending(limit: 100);
      if (pending.isEmpty) break;
      final events = pending.map((e) => {
        'event_id': e['event_id'],
        'event_type': e['event_type'],
        'payload': jsonDecode(e['payload'] as String),
      }).toList();
      final expectedIds = events.map((e) => e['event_id'] as String).toSet();
      Future<http.Response> send() async => http.post(
        await endpoint('/api/v1/sync/push'),
        headers: await headers(),
        body: jsonEncode({'device_id': await deviceId(), 'events': events}),
      ).timeout(const Duration(seconds: 20));

      var response = await send();
      if (response.statusCode == 401) {
        await refreshTokens();
        response = await send();
      }
      if (response.statusCode != 200) throw Exception('فشلت المزامنة (${response.statusCode})');

      final data = jsonDecode(response.body) as Map<String, dynamic>;
      final results = data['results'];
      if (results is! List) throw Exception('استجابة المزامنة غير صالحة');
      final seenIds = <String>{};
      for (final result in results) {
        final row = result as Map<String, dynamic>;
        final eventId = row['event_id']?.toString();
        if (eventId == null || !expectedIds.contains(eventId) || !seenIds.add(eventId)) {
          throw Exception('استجابة المزامنة لا تطابق العمليات المرسلة');
        }
        await LocalStore.instance.markEvent(
          eventId,
          row['status'] == 'accepted' ? 'synced' : 'conflict',
          row['reason']?.toString(),
        );
      }
      if (seenIds.length != expectedIds.length) {
        throw Exception('الخادم لم يؤكد كل العمليات؛ ستظل غير المؤكدة في قائمة الانتظار');
      }
    }
    await LocalStore.instance.replaceProducts(await fetchProducts());
  }
}

class MotoCenterApp extends StatelessWidget {
  const MotoCenterApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(title: 'MotoCenter', debugShowCheckedModeBanner: false, theme: ThemeData(colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFFB88746), brightness: Brightness.dark), useMaterial3: true, scaffoldBackgroundColor: const Color(0xFF101216)), home: const SessionGate());
}

class SessionGate extends StatefulWidget {
  const SessionGate({super.key});
  @override
  State<SessionGate> createState() => _SessionGateState();
}
class _SessionGateState extends State<SessionGate> {
  Future<Map<String, dynamic>?> _session() async {
    final token = await secureStorage.read(key: 'access_token');
    final user = await secureStorage.read(key: 'user');
    if (token == null || user == null) return null;
    return jsonDecode(user) as Map<String, dynamic>;
  }
  @override
  Widget build(BuildContext context) => FutureBuilder<Map<String, dynamic>?>(
    future: _session(),
    builder: (context, snapshot) {
      if (snapshot.connectionState != ConnectionState.done) return const Scaffold(body: Center(child: CircularProgressIndicator()));
      return snapshot.data == null ? const LoginPage() : HomePage(user: snapshot.data!);
    },
  );
}

class LoginPage extends StatefulWidget {
  const LoginPage({super.key});
  @override
  State<LoginPage> createState() => _LoginPageState();
}
class _LoginPageState extends State<LoginPage> {
  final username = TextEditingController();
  final password = TextEditingController();
  final serverUrl = TextEditingController(text: apiBase);
  bool busy = false;
  String? error;

  @override
  void initState() {
    super.initState();
    _loadServerUrl();
  }

  Future<void> _loadServerUrl() async {
    final saved = await secureStorage.read(key: 'api_base_url');
    if (mounted && saved != null && saved.isNotEmpty) serverUrl.text = saved;
  }

  @override
  void dispose() {
    username.dispose();
    password.dispose();
    serverUrl.dispose();
    super.dispose();
  }
  Future<void> submit() async {
    setState(() { busy = true; error = null; });
    try {
      if (serverUrl.text.trim().isNotEmpty) await Api.setBaseUrl(serverUrl.text);
      final user = await Api.login(username.text.trim(), password.text);
      if (!mounted) return;
      Navigator.of(context).pushReplacement(MaterialPageRoute(builder: (_) => HomePage(user: user)));
    } catch (e) { setState(() => error = e.toString().replaceFirst('Exception: ', '')); }
    finally { if (mounted) setState(() => busy = false); }
  }
  @override
  Widget build(BuildContext context) => Scaffold(body: Center(child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 420), child: Padding(padding: const EdgeInsets.all(28), child: Column(mainAxisSize: MainAxisSize.min, children: [
    const Icon(Icons.two_wheeler, size: 64, color: Color(0xFFB88746)),
    const SizedBox(height: 12), const Text('MotoCenter', style: TextStyle(fontSize: 30, fontWeight: FontWeight.bold)),
    const Text('إدارة الورشة والمخزون', style: TextStyle(color: Colors.white60)),
    const SizedBox(height: 28),
    TextField(controller: serverUrl, keyboardType: TextInputType.url, decoration: const InputDecoration(labelText: 'رابط الخادم', hintText: 'https://api.example.com', prefixIcon: Icon(Icons.dns))),
    const SizedBox(height: 12),
    TextField(controller: username, decoration: const InputDecoration(labelText: 'اسم المستخدم', prefixIcon: Icon(Icons.person))),
    const SizedBox(height: 12),
    TextField(controller: password, obscureText: true, onSubmitted: (_) => submit(), decoration: const InputDecoration(labelText: 'كلمة المرور', prefixIcon: Icon(Icons.lock))),
    if (error != null) Padding(padding: const EdgeInsets.only(top: 12), child: Text(error!, style: const TextStyle(color: Colors.redAccent))),
    const SizedBox(height: 20),
    SizedBox(width: double.infinity, child: FilledButton(onPressed: busy ? null : submit, child: busy ? const CircularProgressIndicator() : const Text('تسجيل الدخول'))),
    const SizedBox(height: 10), const Text('يمكن تغيير رابط الخادم من هنا دون إعادة بناء التطبيق.', style: TextStyle(color: Colors.white38, fontSize: 11)),
  ])))));
}


String _moneyLabel(dynamic raw) {
  final amount = raw is num ? raw.toInt() : int.tryParse(raw.toString()) ?? 0;
  return (amount / 100).toStringAsFixed(2) + ' ج.م';
}

int _parsePiasters(String raw) {
  final value = double.tryParse(raw.trim().replaceAll(',', '.'));
  if (value == null || !value.isFinite || value < 0 || value > 1000000000) {
    throw Exception('أدخل مبلغًا صحيحًا بالجنيه المصري');
  }
  return (value * 100).round();
}

class ModuleField {
  final String keyName;
  final String label;
  final bool money;
  final bool multiline;
  const ModuleField(this.keyName, this.label, {this.money = false, this.multiline = false});
}

class HomePage extends StatefulWidget {
  final Map<String, dynamic> user;
  const HomePage({super.key, required this.user});
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  int selected = 0;
  bool syncing = false;
  bool online = false;
  int pending = 0;
  List<Map<String, Object?>> conflicts = [];
  Timer? timer;
  late final List<Widget> pages;
  late final List<NavigationDestination> destinations;

  @override
  void initState() {
    super.initState();
    final role = widget.user['role']?.toString() ?? 'cashier';
    final manager = role == 'owner' || role == 'manager';
    pages = [
      DashboardPage(showFinance: manager),
      ProductsPage(canManage: manager, canSell: role != 'technician'),
      const CachedEntityPage(
        title: 'العملاء', apiPath: '/api/v1/customers', eventType: 'customer.create',
        table: 'customers', titleKey: 'name', subtitleKeys: ['phone', 'motorcycle'],
        fields: [
          ModuleField('name', 'اسم العميل'),
          ModuleField('phone', 'رقم الهاتف'),
          ModuleField('motorcycle', 'نوع الموتوسيكل'),
          ModuleField('notes', 'ملاحظات', multiline: true),
        ],
      ),
      WorkOrdersPage(canUpdate: role != 'cashier'),
      if (role != 'technician') DebtsPage(canManage: true),
      if (role == 'owner') EmployeesPage(currentUserId: widget.user['id'].toString()),
      if (manager)
        const CachedEntityPage(
          title: 'الموردون', apiPath: '/api/v1/suppliers', eventType: 'supplier.create',
          table: 'suppliers', titleKey: 'name', subtitleKeys: ['phone'],
          fields: [
            ModuleField('name', 'اسم المورد'),
            ModuleField('phone', 'رقم الهاتف'),
            ModuleField('notes', 'ملاحظات', multiline: true),
          ],
        ),
      if (manager) const PurchasesPage(),
      if (manager)
        const CachedEntityPage(
          title: 'المصروفات', apiPath: '/api/v1/expenses', eventType: 'expense.create',
          table: 'expenses', titleKey: 'title', subtitleKeys: ['amount_piasters', 'notes'],
          fields: [
            ModuleField('title', 'بند المصروف'),
            ModuleField('amount_piasters', 'المبلغ بالجنيه', money: true),
            ModuleField('notes', 'ملاحظات', multiline: true),
          ],
        ),
    ];
    destinations = [
      const NavigationDestination(icon: Icon(Icons.dashboard_outlined), selectedIcon: Icon(Icons.dashboard), label: 'الرئيسية'),
      const NavigationDestination(icon: Icon(Icons.inventory_2_outlined), selectedIcon: Icon(Icons.inventory_2), label: 'المخزون'),
      const NavigationDestination(icon: Icon(Icons.people_outline), selectedIcon: Icon(Icons.people), label: 'العملاء'),
      const NavigationDestination(icon: Icon(Icons.build_outlined), selectedIcon: Icon(Icons.build), label: 'الصيانة'),
      if (role != 'technician') const NavigationDestination(icon: Icon(Icons.account_balance_wallet_outlined), selectedIcon: Icon(Icons.account_balance_wallet), label: 'الديون'),
      if (role == 'owner') const NavigationDestination(icon: Icon(Icons.badge_outlined), selectedIcon: Icon(Icons.badge), label: 'الموظفون'),
      if (manager) const NavigationDestination(icon: Icon(Icons.local_shipping_outlined), selectedIcon: Icon(Icons.local_shipping), label: 'الموردون'),
      if (manager) const NavigationDestination(icon: Icon(Icons.shopping_cart_outlined), selectedIcon: Icon(Icons.shopping_cart), label: 'المشتريات'),
      if (manager) const NavigationDestination(icon: Icon(Icons.receipt_long_outlined), selectedIcon: Icon(Icons.receipt_long), label: 'المصروفات'),
    ];
    _refreshQueue();
    sync();
    timer = Timer.periodic(const Duration(seconds: 30), (_) => sync());
  }

  @override
  void dispose() {
    timer?.cancel();
    super.dispose();
  }

  Future<void> _refreshQueue() async {
    final count = await LocalStore.instance.pendingCount();
    final rejected = await LocalStore.instance.conflicts();
    if (mounted) setState(() { pending = count; conflicts = rejected; });
  }

  Future<void> sync() async {
    if (syncing) return;
    setState(() => syncing = true);
    try {
      await Api.pushPending();
      await LocalStore.instance.replaceProducts(await Api.fetchProducts());
      online = true;
    } catch (_) {
      online = false;
    } finally {
      await _refreshQueue();
      if (mounted) setState(() => syncing = false);
    }
  }

  Future<void> retryConflict(Map<String, Object?> event) async {
    final id = event['event_id']?.toString();
    if (id == null) return;
    await LocalStore.instance.retryEvent(id);
    await sync();
  }

  @override
  Widget build(BuildContext context) => Directionality(
    textDirection: TextDirection.rtl,
    child: Scaffold(
      appBar: AppBar(
        title: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('MotoCenter'),
          Text('مرحبًا ' + (widget.user['full_name'] ?? '').toString(), style: const TextStyle(fontSize: 12, color: Colors.white60)),
        ]),
        actions: [
          Icon(online ? Icons.cloud_done : Icons.cloud_off, color: online ? Colors.greenAccent : Colors.orangeAccent),
          IconButton(
            onPressed: syncing ? null : sync,
            icon: syncing ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.sync),
            tooltip: 'مزامنة الآن',
          ),
          const SizedBox(width: 8),
        ],
      ),
      body: Column(children: [
        if (pending > 0 || conflicts.isNotEmpty)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            color: const Color(0xFF29251D),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              if (pending > 0) Text('عمليات محفوظة على الجهاز وتنتظر المزامنة: ' + pending.toString()),
              if (conflicts.isNotEmpty) ...[
                Text('عمليات تحتاج مراجعة: ' + conflicts.length.toString(), style: const TextStyle(color: Colors.orangeAccent, fontWeight: FontWeight.bold)),
                ...conflicts.take(2).map((event) => Row(children: [
                  Expanded(child: Text((event['error'] ?? 'تعذر اعتماد العملية').toString(), maxLines: 1, overflow: TextOverflow.ellipsis)),
                  TextButton(onPressed: syncing ? null : () => retryConflict(event), child: const Text('إعادة المحاولة')),
                ])),
              ],
            ]),
          ),
        Expanded(child: IndexedStack(index: selected, children: pages)),
      ]),
      bottomNavigationBar: NavigationBar(
        selectedIndex: selected,
        onDestinationSelected: (value) => setState(() => selected = value),
        destinations: destinations,
      ),
    ),
  );
}

class DashboardPage extends StatefulWidget {
  final bool showFinance;
  const DashboardPage({super.key, required this.showFinance});
  @override
  State<DashboardPage> createState() => _DashboardPageState();
}

class _DashboardPageState extends State<DashboardPage> {
  Map<String, dynamic> stats = {};
  bool loading = false;
  bool online = false;

  @override
  void initState() { super.initState(); load(); }

  Future<void> load() async {
    setState(() => loading = true);
    try {
      stats = await Api.getJson(widget.showFinance ? '/api/v1/dashboard' : '/api/v1/dashboard/operations') as Map<String, dynamic>;
      online = true;
    } catch (_) {
      final products = await LocalStore.instance.products();
      final workOrders = await LocalStore.instance.cachedRows('work_orders');
      stats = {
        'products_count': products.length,
        'stock_units': products.fold<int>(0, (a, x) => a + ((x['quantity'] as num?)?.toInt() ?? 0)),
        'low_stock_count': products.where((x) => ((x['quantity'] as num?)?.toInt() ?? 0) <= 3).length,
        'open_work_orders_count': workOrders.where((x) => ['open', 'in_progress', 'waiting_parts'].contains(x['status'])).length,
      };
      if (widget.showFinance) {
        final debts = await LocalStore.instance.cachedRows('debts');
        final expenses = await LocalStore.instance.cachedRows('expenses');
        stats['debts_remaining_piasters'] = debts.fold<int>(0, (a, x) => a + ((x['remaining_piasters'] as num?)?.toInt() ?? 0));
        stats['expenses_total_piasters'] = expenses.fold<int>(0, (a, x) => a + ((x['amount_piasters'] as num?)?.toInt() ?? 0));
      }
      online = false;
    }
    if (mounted) setState(() => loading = false);
  }

  Widget _metric(String label, dynamic value, {bool money = false, IconData? icon}) {
    final textValue = money ? _moneyLabel(value) : (value ?? 0).toString();
    return Card(child: Padding(
      padding: const EdgeInsets.all(15),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Icon(icon ?? Icons.analytics_outlined, color: const Color(0xFFB88746)),
        const SizedBox(height: 8),
        Text(label, style: const TextStyle(color: Colors.white70)),
        const SizedBox(height: 4),
        Text(textValue, style: const TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
      ]),
    ));
  }

  @override
  Widget build(BuildContext context) => RefreshIndicator(
    onRefresh: load,
    child: ListView(padding: const EdgeInsets.all(14), children: [
      Row(children: [
        const Expanded(child: Text('ملخص الورشة', style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold))),
        IconButton(onPressed: loading ? null : load, icon: const Icon(Icons.refresh)),
      ]),
      Text(online ? 'بيانات مباشرة من الخادم' : 'وضع دون إنترنت — آخر بيانات محفوظة على هذا الجهاز', style: const TextStyle(color: Colors.white54)),
      if (loading) const LinearProgressIndicator(),
      const SizedBox(height: 8),
      GridView.count(
        crossAxisCount: MediaQuery.of(context).size.width > 760 ? 3 : 2,
        shrinkWrap: true,
        physics: const NeverScrollableScrollPhysics(),
        childAspectRatio: 1.55,
        children: [
          _metric('عدد المنتجات', stats['products_count'], icon: Icons.inventory_2_outlined),
          _metric('وحدات المخزون', stats['stock_units'], icon: Icons.warehouse_outlined),
          _metric('أصناف منخفضة', stats['low_stock_count'], icon: Icons.warning_amber_outlined),
          _metric('أوامر صيانة مفتوحة', stats['open_work_orders_count'], icon: Icons.build_outlined),
          if (widget.showFinance) ...[
            _metric('إجمالي المبيعات', stats['sales_total_piasters'], money: true, icon: Icons.point_of_sale),
            _metric('الديون المتبقية', stats['debts_remaining_piasters'], money: true, icon: Icons.account_balance_wallet_outlined),
            _metric('المصروفات', stats['expenses_total_piasters'], money: true, icon: Icons.receipt_long_outlined),
          ],
        ],
      ),
      const SizedBox(height: 12),
      const Text('المزامنة تعمل أثناء فتح التطبيق، كل 30 ثانية، أو يدويًا من زر السحابة.', style: TextStyle(color: Colors.white54)),
    ]),
  );
}

class ProductsPage extends StatefulWidget {
  final bool canManage;
  final bool canSell;
  const ProductsPage({super.key, required this.canManage, required this.canSell});
  @override
  State<ProductsPage> createState() => _ProductsPageState();
}

class _ProductsPageState extends State<ProductsPage> {
  List<Map<String, Object?>> items = [];
  bool loading = false;

  @override
  void initState() { super.initState(); load(); }

  Future<void> load() async {
    final local = await LocalStore.instance.products();
    if (mounted) setState(() => items = local);
    if (mounted) setState(() => loading = true);
    try {
      final remote = await Api.fetchProducts();
      await LocalStore.instance.replaceProducts(remote);
      items = await LocalStore.instance.products();
    } catch (_) {}
    if (mounted) setState(() => loading = false);
  }

  Future<void> addProduct() async {
    final controllers = [
      TextEditingController(), TextEditingController(),
      TextEditingController(text: '0'), TextEditingController(text: '0'),
      TextEditingController(text: '0'),
    ];
    final labels = ['كود المنتج', 'اسم المنتج', 'الكمية الافتتاحية', 'سعر الشراء بالجنيه', 'سعر البيع بالجنيه'];
    final accepted = await showDialog<bool>(context: context, builder: (context) => AlertDialog(
      title: const Text('إضافة منتج'),
      content: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, children: [
        for (var i = 0; i < controllers.length; i++)
          TextField(controller: controllers[i], keyboardType: i >= 2 ? TextInputType.number : TextInputType.text, decoration: InputDecoration(labelText: labels[i])),
      ])),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('إلغاء')),
        FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('حفظ')),
      ],
    ));
    if (accepted != true) { for (final c in controllers) { c.dispose(); } return; }
    try {
      final quantity = int.tryParse(controllers[2].text.trim());
      if (quantity == null || quantity < 0) throw Exception('الكمية غير صحيحة');
      final payload = {
        'id': _uuid(),
        'sku': controllers[0].text.trim(),
        'name': controllers[1].text.trim(),
        'quantity': quantity,
        'purchase_price_piasters': _parsePiasters(controllers[3].text),
        'sale_price_piasters': _parsePiasters(controllers[4].text),
      };
      if ((payload['sku'] as String).isEmpty || (payload['name'] as String).isEmpty) throw Exception('أدخل كود واسم المنتج');
      await LocalStore.instance.queueProduct(payload);
      try { await Api.pushPending(); } catch (_) {}
      await load();
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('تم حفظ المنتج محليًا وسيتم مزامنته عند الاتصال')));
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.toString().replaceFirst('Exception: ', ''))));
    } finally {
      for (final c in controllers) { c.dispose(); }
    }
  }

  Future<void> sell(Map<String, Object?> product) async {
    final qty = TextEditingController(text: '1');
    final chosen = await showDialog<int>(context: context, builder: (context) => AlertDialog(
      title: Text('بيع ' + product['name'].toString()),
      content: TextField(controller: qty, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'الكمية')),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('إلغاء')),
        FilledButton(onPressed: () => Navigator.pop(context, int.tryParse(qty.text)), child: const Text('تأكيد البيع')),
      ],
    ));
    qty.dispose();
    if (chosen == null || chosen <= 0) return;
    try {
      await LocalStore.instance.queueSale(product['id'] as String, chosen);
      try { await Api.pushPending(); } catch (_) {}
      await load();
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('تم حفظ البيع؛ ستتم مزامنته عند توفر الإنترنت')));
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.toString().replaceFirst('Exception: ', ''))));
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('المنتجات والمخزون'), actions: [
      IconButton(onPressed: loading ? null : load, icon: const Icon(Icons.refresh)),
      if (widget.canManage) IconButton(onPressed: addProduct, icon: const Icon(Icons.add_box_outlined)),
    ]),
    body: items.isEmpty
        ? const Center(child: Text('لا توجد منتجات محفوظة. اتصل بالخادم أول مرة لتنزيل المخزون.'))
        : RefreshIndicator(
            onRefresh: load,
            child: ListView.separated(
              padding: const EdgeInsets.all(10),
              itemCount: items.length,
              separatorBuilder: (_, __) => const Divider(height: 1),
              itemBuilder: (context, index) {
                final item = items[index];
                final quantity = (item['quantity'] as num?)?.toInt() ?? 0;
                return ListTile(
                  leading: CircleAvatar(child: Text(quantity.toString())),
                  title: Text(item['name'].toString()),
                  subtitle: Text('كود: ' + item['sku'].toString() + ' • بيع: ' + _moneyLabel(item['sale_price_piasters'])),
                  trailing: widget.canSell
                      ? FilledButton.tonal(onPressed: quantity > 0 ? () => sell(item) : null, child: const Text('بيع'))
                      : const Icon(Icons.inventory_outlined),
                );
              },
            ),
          ),
  );
}

class CachedEntityPage extends StatefulWidget {
  final String title;
  final String apiPath;
  final String eventType;
  final String table;
  final String titleKey;
  final List<String> subtitleKeys;
  final List<ModuleField> fields;

  const CachedEntityPage({
    super.key, required this.title, required this.apiPath, required this.eventType,
    required this.table, required this.titleKey, required this.subtitleKeys, required this.fields,
  });

  @override
  State<CachedEntityPage> createState() => _CachedEntityPageState();
}

class _CachedEntityPageState extends State<CachedEntityPage> {
  List<Map<String, Object?>> items = [];
  bool loading = false;

  @override
  void initState() { super.initState(); load(); }

  Future<void> load() async {
    items = await LocalStore.instance.cachedRows(widget.table);
    if (mounted) setState(() {});
    if (mounted) setState(() => loading = true);
    try {
      final remote = await Api.getJson(widget.apiPath) as List<dynamic>;
      await LocalStore.instance.replaceRows(widget.table, remote);
      items = remote.map((x) => Map<String, Object?>.from(x as Map)).toList();
    } catch (_) {}
    if (mounted) setState(() => loading = false);
  }

  String _subtitle(Map<String, Object?> item) {
    return widget.subtitleKeys.map((key) {
      final value = item[key];
      if (value == null || value.toString().isEmpty) return '';
      return key.endsWith('_piasters') ? _moneyLabel(value) : value.toString();
    }).where((x) => x.isNotEmpty).join(' • ');
  }

  Future<void> addItem() async {
    final controllers = {for (final field in widget.fields) field.keyName: TextEditingController()};
    final accepted = await showDialog<bool>(context: context, builder: (context) => AlertDialog(
      title: Text('إضافة ' + widget.title),
      content: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, children: [
        for (final field in widget.fields)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: TextField(
              controller: controllers[field.keyName],
              maxLines: field.multiline ? 3 : 1,
              keyboardType: field.money ? TextInputType.number : TextInputType.text,
              decoration: InputDecoration(labelText: field.label, hintText: field.money ? 'مثال: 125.50' : null),
            ),
          ),
      ])),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('إلغاء')),
        FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('حفظ')),
      ],
    ));
    if (accepted != true) { for (final c in controllers.values) { c.dispose(); } return; }
    try {
      final id = _uuid();
      final payload = <String, dynamic>{'id': id};
      for (final field in widget.fields) {
        final value = controllers[field.keyName]!.text.trim();
        if ((field.keyName == 'name' || field.keyName == 'title') && value.length < 2) throw Exception('أدخل ' + field.label);
        payload[field.keyName] = field.money ? _parsePiasters(value) : value;
      }
      final row = <String, Object?>{...payload};
      if (widget.table == 'expenses') row['created_at'] = DateTime.now().toUtc().toIso8601String();
      await LocalStore.instance.queueEvent(widget.eventType, payload, table: widget.table, localRow: row);
      try { await Api.pushPending(); } catch (_) {}
      await load();
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('تم حفظ ' + widget.title + ' محليًا وستتم مزامنته تلقائيًا')));
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.toString().replaceFirst('Exception: ', ''))));
    } finally {
      for (final c in controllers.values) { c.dispose(); }
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(widget.title), actions: [
      IconButton(onPressed: loading ? null : load, icon: const Icon(Icons.refresh)),
      IconButton(onPressed: addItem, icon: const Icon(Icons.add)),
    ]),
    body: items.isEmpty
        ? Center(child: Text('لا توجد بيانات محفوظة في ' + widget.title + ' حتى الآن.'))
        : RefreshIndicator(
            onRefresh: load,
            child: ListView.separated(
              padding: const EdgeInsets.all(10),
              itemCount: items.length,
              separatorBuilder: (_, __) => const Divider(height: 1),
              itemBuilder: (context, index) {
                final item = items[index];
                return ListTile(
                  leading: const CircleAvatar(child: Icon(Icons.folder_open)),
                  title: Text((item[widget.titleKey] ?? '').toString()),
                  subtitle: Text(_subtitle(item)),
                );
              },
            ),
          ),
  );
}

class PurchasesPage extends StatefulWidget {
  const PurchasesPage({super.key});
  @override
  State<PurchasesPage> createState() => _PurchasesPageState();
}

class _PurchasesPageState extends State<PurchasesPage> {
  List<Map<String, Object?>> products = [];
  List<Map<String, Object?>> suppliers = [];
  List<Map<String, Object?>> purchases = [];
  bool loading = false;

  @override
  void initState() { super.initState(); load(); }

  Future<void> load() async {
    if (mounted) setState(() => loading = true);
    try {
      final result = await Future.wait([
        Api.getJson('/api/v1/products'),
        Api.getJson('/api/v1/suppliers'),
        Api.getJson('/api/v1/purchases'),
      ]);
      products = (result[0] as List).map((x) => Map<String, Object?>.from(x as Map)).toList();
      suppliers = (result[1] as List).map((x) => Map<String, Object?>.from(x as Map)).toList();
      purchases = (result[2] as List).map((x) => Map<String, Object?>.from(x as Map)).toList();
      await LocalStore.instance.replaceProducts(products);
      await LocalStore.instance.replaceRows('suppliers', suppliers);
      await LocalStore.instance.replaceRows('purchases', purchases);
    } catch (_) {
      products = await LocalStore.instance.products();
      suppliers = await LocalStore.instance.cachedRows('suppliers');
      purchases = await LocalStore.instance.cachedRows('purchases');
    }
    if (mounted) setState(() => loading = false);
  }

  Future<void> addPurchase() async {
    if (products.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('لا توجد منتجات للاختيار؛ أضف منتجًا أولًا')));
      return;
    }
    String? productId = products.first['id']?.toString();
    String? supplierId;
    final quantity = TextEditingController(text: '1');
    final cost = TextEditingController(text: '0');
    final accepted = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(builder: (context, setDialog) => AlertDialog(
        title: const Text('تسجيل مشتريات'),
        content: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, children: [
          DropdownButtonFormField<String>(
            value: productId, isExpanded: true,
            decoration: const InputDecoration(labelText: 'المنتج'),
            items: products.map((x) => DropdownMenuItem(value: x['id'].toString(), child: Text(x['name'].toString()))).toList(),
            onChanged: (value) => setDialog(() => productId = value),
          ),
          DropdownButtonFormField<String?>(
            value: supplierId, isExpanded: true,
            decoration: const InputDecoration(labelText: 'المورد (اختياري)'),
            items: [
              const DropdownMenuItem<String?>(value: null, child: Text('بدون مورد')),
              ...suppliers.map((x) => DropdownMenuItem<String?>(value: x['id'].toString(), child: Text(x['name'].toString()))),
            ],
            onChanged: (value) => setDialog(() => supplierId = value),
          ),
          TextField(controller: quantity, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'الكمية')),
          TextField(controller: cost, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'تكلفة الوحدة بالجنيه')),
        ])),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('إلغاء')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('حفظ الشراء')),
        ],
      )),
    );
    if (accepted != true || productId == null) { quantity.dispose(); cost.dispose(); return; }
    try {
      final qty = int.tryParse(quantity.text.trim());
      if (qty == null || qty <= 0) throw Exception('الكمية غير صحيحة');
      await LocalStore.instance.queuePurchase(
        productId: productId!, quantity: qty, unitCostPiasters: _parsePiasters(cost.text), supplierId: supplierId,
      );
      try { await Api.pushPending(); } catch (_) {}
      await load();
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('تم حفظ الشراء وتحديث المخزون المحلي؛ ستتم مزامنته تلقائيًا')));
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.toString().replaceFirst('Exception: ', ''))));
    } finally { quantity.dispose(); cost.dispose(); }
  }

  String _supplierName(dynamic id) {
    for (final item in suppliers) { if (item['id'] == id) return (item['name'] ?? '').toString(); }
    return 'غير محدد';
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('المشتريات'), actions: [
      IconButton(onPressed: loading ? null : load, icon: const Icon(Icons.refresh)),
      IconButton(onPressed: addPurchase, icon: const Icon(Icons.add_shopping_cart)),
    ]),
    body: purchases.isEmpty
        ? const Center(child: Text('لا توجد مشتريات محفوظة.'))
        : RefreshIndicator(
            onRefresh: load,
            child: ListView.separated(
              padding: const EdgeInsets.all(10), itemCount: purchases.length,
              separatorBuilder: (_, __) => const Divider(height: 1),
              itemBuilder: (context, index) {
                final item = purchases[index];
                return ListTile(
                  leading: const CircleAvatar(child: Icon(Icons.shopping_bag_outlined)),
                  title: Text(_moneyLabel(item['total_piasters'])),
                  subtitle: Text('المورد: ' + _supplierName(item['supplier_id']) + ' • ' + (item['created_at'] ?? '').toString()),
                );
              },
            ),
          ),
  );
}

class DebtsPage extends StatefulWidget {
  final bool canManage;
  const DebtsPage({super.key, required this.canManage});
  @override
  State<DebtsPage> createState() => _DebtsPageState();
}

class _DebtsPageState extends State<DebtsPage> {
  List<Map<String, Object?>> debts = [];
  List<Map<String, Object?>> customers = [];
  bool loading = false;

  @override
  void initState() { super.initState(); load(); }

  Future<void> load() async {
    if (mounted) setState(() => loading = true);
    try {
      final result = await Future.wait([Api.getJson('/api/v1/debts'), Api.getJson('/api/v1/customers')]);
      debts = (result[0] as List).map((x) => Map<String, Object?>.from(x as Map)).toList();
      customers = (result[1] as List).map((x) => Map<String, Object?>.from(x as Map)).toList();
      await LocalStore.instance.replaceRows('debts', debts);
      await LocalStore.instance.replaceRows('customers', customers);
    } catch (_) {
      debts = await LocalStore.instance.cachedRows('debts');
      customers = await LocalStore.instance.cachedRows('customers');
    }
    if (mounted) setState(() => loading = false);
  }

  String _customerName(dynamic id) {
    for (final item in customers) { if (item['id'] == id) return (item['name'] ?? '').toString(); }
    return 'عميل';
  }

  Future<void> addDebt() async {
    if (customers.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('أضف العميل أولًا')));
      return;
    }
    String? customerId = customers.first['id']?.toString();
    final amount = TextEditingController();
    final dueDate = TextEditingController();
    final accepted = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(builder: (context, setDialog) => AlertDialog(
        title: const Text('إضافة دين على عميل'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          DropdownButtonFormField<String>(
            value: customerId, isExpanded: true, decoration: const InputDecoration(labelText: 'العميل'),
            items: customers.map((x) => DropdownMenuItem(value: x['id'].toString(), child: Text(x['name'].toString()))).toList(),
            onChanged: (value) => setDialog(() => customerId = value),
          ),
          TextField(controller: amount, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'قيمة الدين بالجنيه')),
          TextField(controller: dueDate, decoration: const InputDecoration(labelText: 'تاريخ الاستحقاق (اختياري)', hintText: 'YYYY-MM-DD')),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('إلغاء')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('حفظ الدين')),
        ],
      )),
    );
    if (accepted != true || customerId == null) { amount.dispose(); dueDate.dispose(); return; }
    try {
      final id = _uuid();
      final value = _parsePiasters(amount.text);
      if (value <= 0) throw Exception('قيمة الدين يجب أن تكون أكبر من صفر');
      final due = dueDate.text.trim();
      final payload = {
        'id': id, 'customer_id': customerId, 'amount_piasters': value,
        if (due.isNotEmpty) 'due_date': due,
      };
      await LocalStore.instance.queueEvent('debt.create', payload, table: 'debts', localRow: {
        'id': id, 'customer_id': customerId, 'original_piasters': value,
        'remaining_piasters': value, 'status': 'open', 'due_date': due.isEmpty ? null : due,
      });
      try { await Api.pushPending(); } catch (_) {}
      await load();
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('تم حفظ الدين محليًا وسيتم مزامنته عند الاتصال')));
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.toString().replaceFirst('Exception: ', ''))));
    } finally { amount.dispose(); dueDate.dispose(); }
  }

  Future<void> pay(Map<String, Object?> debt) async {
    final amount = TextEditingController();
    final accepted = await showDialog<bool>(context: context, builder: (context) => AlertDialog(
      title: const Text('تحصيل دفعة'),
      content: TextField(controller: amount, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'المبلغ بالجنيه')),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('إلغاء')),
        FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('تأكيد التحصيل')),
      ],
    ));
    if (accepted != true) { amount.dispose(); return; }
    try {
      final value = _parsePiasters(amount.text);
      await LocalStore.instance.queueDebtPayment(debt['id'] as String, value);
      try { await Api.pushPending(); } catch (_) {}
      await load();
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('تم حفظ التحصيل محليًا وسيتم مزامنته عند الاتصال')));
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.toString().replaceFirst('Exception: ', ''))));
    } finally { amount.dispose(); }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('الديون والتحصيلات'), actions: [
      IconButton(onPressed: loading ? null : load, icon: const Icon(Icons.refresh)),
      if (widget.canManage) IconButton(onPressed: addDebt, icon: const Icon(Icons.add)),
    ]),
    body: debts.isEmpty
        ? const Center(child: Text('لا توجد ديون مسجلة.'))
        : RefreshIndicator(
            onRefresh: load,
            child: ListView.separated(
              padding: const EdgeInsets.all(10), itemCount: debts.length,
              separatorBuilder: (_, __) => const Divider(height: 1),
              itemBuilder: (context, index) {
                final debt = debts[index];
                final remaining = (debt['remaining_piasters'] as num?)?.toInt() ?? 0;
                return ListTile(
                  leading: CircleAvatar(child: Icon(remaining == 0 ? Icons.check : Icons.account_balance_wallet_outlined)),
                  title: Text(_customerName(debt['customer_id']) + ' — ' + _moneyLabel(remaining)),
                  subtitle: Text('الأصل: ' + _moneyLabel(debt['original_piasters']) + ' • الحالة: ' + (debt['status'] ?? '').toString()),
                  trailing: !widget.canManage ? null : remaining > 0 ? FilledButton.tonal(onPressed: () => pay(debt), child: const Text('تحصيل')) : const Icon(Icons.verified, color: Colors.green),
                );
              },
            ),
          ),
  );
}

class EmployeesPage extends StatefulWidget {
  final String currentUserId;
  const EmployeesPage({super.key, required this.currentUserId});
  @override
  State<EmployeesPage> createState() => _EmployeesPageState();
}

class _EmployeesPageState extends State<EmployeesPage> {
  List<Map<String, Object?>> users = [];
  bool loading = false;

  @override
  void initState() { super.initState(); load(); }

  Future<void> load() async {
    setState(() => loading = true);
    try {
      final rows = await Api.getJson('/api/v1/users') as List<dynamic>;
      users = rows.map((x) => Map<String, Object?>.from(x as Map)).toList();
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.toString().replaceFirst('Exception: ', ''))));
    }
    if (mounted) setState(() => loading = false);
  }

  Future<void> addEmployee() async {
    final fullName = TextEditingController();
    final username = TextEditingController();
    final password = TextEditingController();
    String role = 'cashier';
    final accepted = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(builder: (context, setDialog) => AlertDialog(
        title: const Text('إضافة موظف'),
        content: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, children: [
          TextField(controller: fullName, decoration: const InputDecoration(labelText: 'الاسم بالكامل')),
          TextField(controller: username, decoration: const InputDecoration(labelText: 'اسم المستخدم')),
          TextField(controller: password, obscureText: true, decoration: const InputDecoration(labelText: 'كلمة المرور (12 حرفًا على الأقل)')),
          DropdownButtonFormField<String>(
            value: role,
            decoration: const InputDecoration(labelText: 'الصلاحية'),
            items: const [
              DropdownMenuItem(value: 'manager', child: Text('مدير')),
              DropdownMenuItem(value: 'cashier', child: Text('كاشير')),
              DropdownMenuItem(value: 'technician', child: Text('فني')),
            ],
            onChanged: (value) => setDialog(() => role = value ?? 'cashier'),
          ),
        ])),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('إلغاء')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('إنشاء الحساب')),
        ],
      )),
    );
    if (accepted != true) { fullName.dispose(); username.dispose(); password.dispose(); return; }
    try {
      if (password.text.length < 12) throw Exception('كلمة المرور يجب ألا تقل عن 12 حرفًا');
      await Api.postJson('/api/v1/users?role=' + role, {
        'username': username.text.trim(),
        'full_name': fullName.text.trim(),
        'password': password.text,
      });
      await load();
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('تم إنشاء حساب الموظف')));
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.toString().replaceFirst('Exception: ', ''))));
    } finally {
      fullName.dispose(); username.dispose(); password.dispose();
    }
  }

  String _roleName(dynamic role) {
    switch (role) {
      case 'owner': return 'المالك';
      case 'manager': return 'مدير';
      case 'cashier': return 'كاشير';
      case 'technician': return 'فني';
      default: return role.toString();
    }
  }

  Future<void> toggleStatus(Map<String, Object?> user) async {
    final id = user['id']?.toString();
    if (id == null || id == widget.currentUserId) return;
    final active = user['active'] == true;
    final name = (user['full_name'] ?? user['username'] ?? '').toString();
    final accepted = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(active ? 'تعطيل حساب الموظف' : 'تفعيل حساب الموظف'),
        content: Text(active
            ? 'سيتم منع $name من تسجيل الدخول وإبطال جلساته الحالية. هل تريد المتابعة؟'
            : 'سيُسمح لـ $name بتسجيل الدخول مرة أخرى. هل تريد المتابعة؟'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('إلغاء')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: Text(active ? 'تعطيل الحساب' : 'تفعيل الحساب')),
        ],
      ),
    );
    if (accepted != true) return;
    try {
      await Api.postJson('/api/v1/users/$id/status', {'active': !active});
      await load();
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(active ? 'تم تعطيل الحساب وإبطال الجلسات' : 'تم تفعيل الحساب')));
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.toString().replaceFirst('Exception: ', ''))));
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('الموظفون والصلاحيات'), actions: [
      IconButton(onPressed: loading ? null : load, icon: const Icon(Icons.refresh)),
      IconButton(onPressed: addEmployee, icon: const Icon(Icons.person_add_alt_1)),
    ]),
    body: users.isEmpty
        ? const Center(child: Text('لا توجد حسابات موظفين.'))
        : RefreshIndicator(
            onRefresh: load,
            child: ListView.separated(
              padding: const EdgeInsets.all(10),
              itemCount: users.length,
              separatorBuilder: (_, __) => const Divider(height: 1),
              itemBuilder: (context, index) {
                final item = users[index];
                final active = item['active'] == true;
                return ListTile(
                  leading: CircleAvatar(child: Icon(active ? Icons.person : Icons.person_off)),
                  title: Text((item['full_name'] ?? '').toString()),
                  subtitle: Text((item['username'] ?? '').toString() + ' • ' + _roleName(item['role'])),
                  trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                    Text(active ? 'نشط' : 'موقوف', style: TextStyle(color: active ? Colors.greenAccent : Colors.redAccent)),
                    IconButton(
                      tooltip: active ? 'تعطيل الحساب' : 'تفعيل الحساب',
                      onPressed: item['id'] == widget.currentUserId ? null : () => toggleStatus(item),
                      icon: Icon(active ? Icons.person_off_outlined : Icons.person_outline),
                    ),
                  ]),
                );
              },
            ),
          ),
  );
}

class WorkOrdersPage extends StatefulWidget {
  final bool canUpdate;
  const WorkOrdersPage({super.key, required this.canUpdate});
  @override
  State<WorkOrdersPage> createState() => _WorkOrdersPageState();
}

class _WorkOrdersPageState extends State<WorkOrdersPage> {
  List<Map<String, Object?>> orders = [];
  List<Map<String, Object?>> customers = [];
  bool loading = false;

  @override
  void initState() { super.initState(); load(); }

  Future<void> load() async {
    if (mounted) setState(() => loading = true);
    try {
      final response = await Future.wait([
        Api.getJson('/api/v1/work-orders'),
        Api.getJson('/api/v1/customers'),
      ]);
      orders = (response[0] as List).map((x) => Map<String, Object?>.from(x as Map)).toList();
      customers = (response[1] as List).map((x) => Map<String, Object?>.from(x as Map)).toList();
      await LocalStore.instance.replaceRows('work_orders', orders);
      await LocalStore.instance.replaceRows('customers', customers);
    } catch (_) {
      orders = await LocalStore.instance.cachedRows('work_orders');
      customers = await LocalStore.instance.cachedRows('customers');
    }
    if (mounted) setState(() => loading = false);
  }

  String _customerName(dynamic id) {
    for (final item in customers) {
      if (item['id'] == id) return (item['name'] ?? '').toString();
    }
    return 'عميل غير متاح محليًا';
  }

  String _statusLabel(dynamic status) {
    switch (status) {
      case 'open': return 'جديد';
      case 'in_progress': return 'قيد التنفيذ';
      case 'waiting_parts': return 'في انتظار قطع غيار';
      case 'completed': return 'تم الإصلاح';
      case 'delivered': return 'تم التسليم';
      case 'cancelled': return 'ملغي';
      default: return (status ?? '').toString();
    }
  }

  Future<void> addOrder() async {
    if (customers.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('أضف العميل أولًا، ثم أنشئ أمر الصيانة')));
      return;
    }
    String? customerId = customers.first['id']?.toString();
    final motorcycle = TextEditingController();
    final complaint = TextEditingController();
    final diagnosis = TextEditingController();
    final labor = TextEditingController(text: '0');
    final accepted = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(builder: (context, setDialog) => AlertDialog(
        title: const Text('فتح أمر صيانة'),
        content: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, children: [
          DropdownButtonFormField<String>(
            value: customerId, isExpanded: true,
            decoration: const InputDecoration(labelText: 'العميل'),
            items: customers.map((x) => DropdownMenuItem(value: x['id'].toString(), child: Text((x['name'] ?? '').toString()))).toList(),
            onChanged: (value) => setDialog(() => customerId = value),
          ),
          TextField(controller: motorcycle, decoration: const InputDecoration(labelText: 'نوع الموتوسيكل / الموديل')),
          TextField(controller: complaint, maxLines: 3, decoration: const InputDecoration(labelText: 'شكوى العميل / العطل')),
          TextField(controller: diagnosis, maxLines: 3, decoration: const InputDecoration(labelText: 'التشخيص المبدئي (اختياري)')),
          TextField(controller: labor, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'أجرة المصنعية بالجنيه')),
        ])),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('إلغاء')),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('حفظ الأمر')),
        ],
      )),
    );
    if (accepted != true || customerId == null) {
      motorcycle.dispose(); complaint.dispose(); diagnosis.dispose(); labor.dispose();
      return;
    }
    try {
      final id = _uuid();
      if (complaint.text.trim().length < 3) throw Exception('اكتب وصف العطل بوضوح');
      final laborPiasters = _parsePiasters(labor.text);
      final now = DateTime.now().toUtc().toIso8601String();
      final payload = {
        'id': id,
        'customer_id': customerId,
        'motorcycle': motorcycle.text.trim(),
        'complaint': complaint.text.trim(),
        'diagnosis': diagnosis.text.trim(),
        'labor_cost_piasters': laborPiasters,
      };
      await LocalStore.instance.queueEvent('work_order.create', payload, table: 'work_orders', localRow: {
        ...payload,
        'status': 'open',
        'created_at': now,
        'updated_at': now,
      });
      try { await Api.pushPending(); } catch (_) {}
      await load();
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('تم حفظ أمر الصيانة محليًا وسيتم مزامنته عند الاتصال')));
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.toString().replaceFirst('Exception: ', ''))));
    } finally {
      motorcycle.dispose(); complaint.dispose(); diagnosis.dispose(); labor.dispose();
    }
  }

  Future<void> changeStatus(Map<String, Object?> order, String status) async {
    try {
      await LocalStore.instance.queueWorkOrderStatus(order['id'].toString(), status);
      try { await Api.pushPending(); } catch (_) {}
      await load();
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('تم حفظ تحديث حالة أمر الصيانة')));
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.toString().replaceFirst('Exception: ', ''))));
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('أوامر الصيانة'), actions: [
      IconButton(onPressed: loading ? null : load, icon: const Icon(Icons.refresh)),
      IconButton(onPressed: addOrder, icon: const Icon(Icons.add_task)),
    ]),
    body: orders.isEmpty
        ? const Center(child: Text('لا توجد أوامر صيانة مسجلة.'))
        : RefreshIndicator(
            onRefresh: load,
            child: ListView.separated(
              padding: const EdgeInsets.all(10),
              itemCount: orders.length,
              separatorBuilder: (_, __) => const SizedBox(height: 8),
              itemBuilder: (context, index) {
                final order = orders[index];
                final status = order['status']?.toString() ?? 'open';
                return Card(child: Padding(
                  padding: const EdgeInsets.all(8),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Row(children: [
                      Expanded(child: Text(_customerName(order['customer_id']), style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16))),
                      Chip(label: Text(_statusLabel(status))),
                    ]),
                    Text((order['motorcycle'] ?? '').toString(), style: const TextStyle(color: Colors.white60)),
                    const SizedBox(height: 5),
                    Text((order['complaint'] ?? '').toString(), maxLines: 3, overflow: TextOverflow.ellipsis),
                    if ((order['diagnosis'] ?? '').toString().isNotEmpty)
                      Text('التشخيص: ' + order['diagnosis'].toString(), style: const TextStyle(color: Colors.white60)),
                    const SizedBox(height: 5),
                    Row(children: [
                      Expanded(child: Text('المصنعية: ' + _moneyLabel(order['labor_cost_piasters']), style: const TextStyle(color: Colors.white70))),
                      if (widget.canUpdate)
                        PopupMenuButton<String>(
                          tooltip: 'تغيير حالة الأمر',
                          onSelected: (value) => changeStatus(order, value),
                          itemBuilder: (context) => const [
                            PopupMenuItem(value: 'open', child: Text('جديد')),
                            PopupMenuItem(value: 'in_progress', child: Text('قيد التنفيذ')),
                            PopupMenuItem(value: 'waiting_parts', child: Text('في انتظار قطع غيار')),
                            PopupMenuItem(value: 'completed', child: Text('تم الإصلاح')),
                            PopupMenuItem(value: 'delivered', child: Text('تم التسليم')),
                            PopupMenuItem(value: 'cancelled', child: Text('إلغاء الأمر')),
                          ],
                          child: const Icon(Icons.more_horiz),
                        ),
                    ]),
                  ]),
                ));
              },
            ),
          ),
  );
}
