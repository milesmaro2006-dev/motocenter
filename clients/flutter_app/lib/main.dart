import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const apiBase = String.fromEnvironment('API_BASE_URL', defaultValue: '');
const secureStorage = FlutterSecureStorage();

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  }
  await LocalStore.instance.open();
  runApp(const MotoCenterApp());
}

class LocalStore {
  LocalStore._();
  static final instance = LocalStore._();
  Database? _db;
  Database get db => _db!;
  Future<void> open() async {
    final dir = await getApplicationSupportDirectory();
    _db = await openDatabase(p.join(dir.path, 'motocenter_local.db'), version: 1, onCreate: (db, version) async {
      await db.execute('CREATE TABLE products(id TEXT PRIMARY KEY, sku TEXT, name TEXT NOT NULL, quantity INTEGER NOT NULL, purchase_price_piasters INTEGER NOT NULL, sale_price_piasters INTEGER NOT NULL)');
      await db.execute("CREATE TABLE outbox(event_id TEXT PRIMARY KEY, event_type TEXT NOT NULL, payload TEXT NOT NULL, created_at TEXT NOT NULL, state TEXT NOT NULL DEFAULT 'pending', error TEXT)");
    });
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
      db.query('outbox', where: "state = 'pending'", orderBy: 'created_at', limit: limit);
  Future<int> pendingCount() async =>
      Sqflite.firstIntValue(await db.rawQuery("SELECT COUNT(*) FROM outbox WHERE state = 'pending'")) ?? 0;
  Future<List<Map<String, Object?>>> conflicts() =>
      db.query('outbox', where: "state = 'conflict'", orderBy: 'created_at DESC', limit: 50);
  Future<void> markEvent(String id, String state, [String? error]) =>
      db.update('outbox', {'state': state, 'error': error}, where: 'event_id = ?', whereArgs: [id]);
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
    return configured.replaceFirst(RegExp(r'/+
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
      response = await http.get(Uri.parse('$apiBase/api/v1/products'), headers: await headers()).timeout(const Duration(seconds: 12));
    }
    if (response.statusCode != 200) throw Exception('تعذر تحميل المنتجات (${response.statusCode})');
    return jsonDecode(response.body) as List<dynamic>;
  }
  static Future<void> pushPending() async {
    final pending = await LocalStore.instance.pending(limit: 100);
    if (pending.isEmpty) return;
    final events = pending.map((e) => {'event_id': e['event_id'], 'event_type': e['event_type'], 'payload': jsonDecode(e['payload'] as String)}).toList();
    var response = await http.post(await endpoint('/api/v1/sync/push'), headers: await headers(), body: jsonEncode({'device_id': await deviceId(), 'events': events})).timeout(const Duration(seconds: 20));
    if (response.statusCode == 401) {
      await refreshTokens();
      response = await http.post(Uri.parse('$apiBase/api/v1/sync/push'), headers: await headers(), body: jsonEncode({'device_id': Platform.localHostname, 'events': events})).timeout(const Duration(seconds: 20));
    }
    if (response.statusCode != 200) throw Exception('فشلت المزامنة (${response.statusCode})');
    final data = jsonDecode(response.body) as Map<String, dynamic>;
    for (final result in data['results'] as List<dynamic>) {
      final row = result as Map<String, dynamic>;
      await LocalStore.instance.markEvent(row['event_id'] as String, row['status'] == 'accepted' ? 'synced' : 'conflict', row['reason']?.toString());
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

class HomePage extends StatefulWidget {
  final Map<String, dynamic> user;
  const HomePage({super.key, required this.user});
  @override
  State<HomePage> createState() => _HomePageState();
}
class _HomePageState extends State<HomePage> {
  List<Map<String, Object?>> items = [];
  List<Map<String, Object?>> conflicts = [];
  int pendingCount = 0;
  bool online = false, busy = false;
  String message = 'البيانات المحلية';
  Timer? timer;
  @override
  void initState() { super.initState(); refreshLocal(); sync(); timer = Timer.periodic(const Duration(seconds: 30), (_) => sync()); }
  @override
  void dispose() { timer?.cancel(); super.dispose(); }
  Future<void> refreshLocal() async {
    final data = await LocalStore.instance.products();
    final pending = await LocalStore.instance.pendingCount();
    final rejected = await LocalStore.instance.conflicts();
    if (mounted) setState(() {
      items = data;
      pendingCount = pending;
      conflicts = rejected;
    });
  }
  Future<void> sync() async {
    if (busy) return;
    setState(() => busy = true);
    try {
      await Api.pushPending();
      await LocalStore.instance.replaceProducts(await Api.fetchProducts());
      online = true;
      message = 'متصل — تمت المزامنة';
      if ((await LocalStore.instance.conflicts()).isNotEmpty) message = 'متصل — توجد عمليات مرفوضة تحتاج مراجعة';
    } catch (_) { online = false; message = 'غير متصل — البيانات المحلية'; }
    finally { await refreshLocal(); if (mounted) setState(() => busy = false); }
  }
  Future<void> sell(Map<String, Object?> product) async {
    final qty = TextEditingController(text: '1');
    final chosen = await showDialog<int>(context: context, builder: (context) => AlertDialog(title: Text('بيع ${product['name']}'), content: TextField(controller: qty, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'الكمية')), actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('إلغاء')), FilledButton(onPressed: () => Navigator.pop(context, int.tryParse(qty.text)), child: const Text('تأكيد'))]));
    if (chosen == null || chosen <= 0) return;
    if (chosen > (product['quantity'] as int)) { if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('الكمية المحلية غير كافية'))); return; }
    try {
      await LocalStore.instance.queueSale(product['id'] as String, chosen);
      await refreshLocal();
      if (online) await sync();
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(online ? 'تم إرسال العملية للمزامنة' : 'حُفظت محليًا — بانتظار الاتصال')));
    } catch (e) { if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.toString()))); }
  }
  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('MotoCenter'), actions: [Icon(online ? Icons.cloud_done : Icons.cloud_off, color: online ? Colors.greenAccent : Colors.orangeAccent), IconButton(onPressed: sync, icon: const Icon(Icons.sync))]),
    body: Directionality(textDirection: TextDirection.rtl, child: Column(children: [
      Container(width: double.infinity, padding: const EdgeInsets.all(14), color: const Color(0xFF1A1E25), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('أهلاً ${widget.user['full_name'] ?? ''}', style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
        Text(message, style: const TextStyle(color: Colors.white60)),
        Text('الصلاحية: ${widget.user['role']}', style: const TextStyle(color: Colors.white38, fontSize: 12)),
      ])),
      if (pendingCount > 0 || conflicts.isNotEmpty)
        Container(
          width: double.infinity,
          margin: const EdgeInsets.fromLTRB(12, 10, 12, 0),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(color: const Color(0xFF29251D), borderRadius: BorderRadius.circular(12)),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            if (pendingCount > 0) Text('عمليات بيع تنتظر المزامنة: $pendingCount'),
            if (conflicts.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text('عمليات مرفوضة تحتاج مراجعة: ${conflicts.length}', style: const TextStyle(color: Colors.orangeAccent, fontWeight: FontWeight.bold)),
              ...conflicts.take(3).map((event) => Text(
                '${event['created_at']}: ${event['error'] ?? 'تعذر اعتماد العملية'}',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white70, fontSize: 12),
              )),
              if (conflicts.length > 3) Text('و${conflicts.length - 3} عمليات أخرى', style: const TextStyle(color: Colors.white54, fontSize: 12)),
            ],
          ]),
        ),
      Expanded(child: items.isEmpty ? const Center(child: Text('لا توجد منتجات محلية. اتصل بالخادم لمزامنة المخزون.')) : ListView.separated(itemCount: items.length, separatorBuilder: (_, __) => const Divider(height: 1), itemBuilder: (context, index) {
        final x = items[index];
        return ListTile(title: Text('${x['name']}'), subtitle: Text('كود: ${x['sku']} • الكمية: ${x['quantity']}'), trailing: FilledButton.tonal(onPressed: (x['quantity'] as int) > 0 ? () => sell(x) : null, child: const Text('بيع')));
      })),
    ])),
  );
}
), '');
  }

  static Future<void> setBaseUrl(String raw) async {
    final value = raw.trim().replaceFirst(RegExp(r'/+
  static Future<Map<String, dynamic>> login(String username, String password) async {
    final response = await http.post(Uri.parse('$apiBase/api/v1/auth/login'), headers: await headers(auth: false), body: jsonEncode({'username': username, 'password': password})).timeout(const Duration(seconds: 12));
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
    final response = await http.post(Uri.parse('$apiBase/api/v1/auth/refresh'), headers: await headers(auth: false), body: jsonEncode({'refresh_token': refresh})).timeout(const Duration(seconds: 12));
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
    var response = await http.get(Uri.parse('$apiBase/api/v1/products'), headers: await headers()).timeout(const Duration(seconds: 12));
    if (response.statusCode == 401) {
      await refreshTokens();
      response = await http.get(Uri.parse('$apiBase/api/v1/products'), headers: await headers()).timeout(const Duration(seconds: 12));
    }
    if (response.statusCode != 200) throw Exception('تعذر تحميل المنتجات (${response.statusCode})');
    return jsonDecode(response.body) as List<dynamic>;
  }
  static Future<void> pushPending() async {
    final pending = await LocalStore.instance.pending();
    if (pending.isEmpty) return;
    final events = pending.map((e) => {'event_id': e['event_id'], 'event_type': e['event_type'], 'payload': jsonDecode(e['payload'] as String)}).toList();
    var response = await http.post(Uri.parse('$apiBase/api/v1/sync/push'), headers: await headers(), body: jsonEncode({'device_id': Platform.localHostname, 'events': events})).timeout(const Duration(seconds: 20));
    if (response.statusCode == 401) {
      await refreshTokens();
      response = await http.post(Uri.parse('$apiBase/api/v1/sync/push'), headers: await headers(), body: jsonEncode({'device_id': Platform.localHostname, 'events': events})).timeout(const Duration(seconds: 20));
    }
    if (response.statusCode != 200) throw Exception('فشلت المزامنة (${response.statusCode})');
    final data = jsonDecode(response.body) as Map<String, dynamic>;
    for (final result in data['results'] as List<dynamic>) {
      final row = result as Map<String, dynamic>;
      await LocalStore.instance.markEvent(row['event_id'] as String, row['status'] == 'accepted' ? 'synced' : 'conflict', row['reason']?.toString());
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
  bool busy = false;
  String? error;
  Future<void> submit() async {
    setState(() { busy = true; error = null; });
    try {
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
    TextField(controller: username, decoration: const InputDecoration(labelText: 'اسم المستخدم', prefixIcon: Icon(Icons.person))),
    const SizedBox(height: 12),
    TextField(controller: password, obscureText: true, onSubmitted: (_) => submit(), decoration: const InputDecoration(labelText: 'كلمة المرور', prefixIcon: Icon(Icons.lock))),
    if (error != null) Padding(padding: const EdgeInsets.only(top: 12), child: Text(error!, style: const TextStyle(color: Colors.redAccent))),
    const SizedBox(height: 20),
    SizedBox(width: double.infinity, child: FilledButton(onPressed: busy ? null : submit, child: busy ? const CircularProgressIndicator() : const Text('تسجيل الدخول'))),
    const SizedBox(height: 10), const Text('يجب ضبط عنوان الخادم API_BASE_URL عند البناء', style: TextStyle(color: Colors.white38, fontSize: 11)),
  ])))));
}

class HomePage extends StatefulWidget {
  final Map<String, dynamic> user;
  const HomePage({super.key, required this.user});
  @override
  State<HomePage> createState() => _HomePageState();
}
class _HomePageState extends State<HomePage> {
  List<Map<String, Object?>> items = [];
  bool online = false, busy = false;
  String message = 'البيانات المحلية';
  Timer? timer;
  @override
  void initState() { super.initState(); refreshLocal(); sync(); timer = Timer.periodic(const Duration(seconds: 30), (_) => sync()); }
  @override
  void dispose() { timer?.cancel(); super.dispose(); }
  Future<void> refreshLocal() async { final data = await LocalStore.instance.products(); if (mounted) setState(() => items = data); }
  Future<void> sync() async {
    if (busy) return;
    setState(() => busy = true);
    try {
      await Api.pushPending();
      await LocalStore.instance.replaceProducts(await Api.fetchProducts());
      online = true; message = 'متصل — تمت المزامنة';
    } catch (_) { online = false; message = 'غير متصل — البيانات المحلية'; }
    finally { await refreshLocal(); if (mounted) setState(() => busy = false); }
  }
  Future<void> sell(Map<String, Object?> product) async {
    final qty = TextEditingController(text: '1');
    final chosen = await showDialog<int>(context: context, builder: (context) => AlertDialog(title: Text('بيع ${product['name']}'), content: TextField(controller: qty, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'الكمية')), actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('إلغاء')), FilledButton(onPressed: () => Navigator.pop(context, int.tryParse(qty.text)), child: const Text('تأكيد'))]));
    if (chosen == null || chosen <= 0) return;
    if (chosen > (product['quantity'] as int)) { if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('الكمية المحلية غير كافية'))); return; }
    try {
      await LocalStore.instance.queueSale(product['id'] as String, chosen);
      await refreshLocal();
      if (online) await sync();
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(online ? 'تم إرسال العملية للمزامنة' : 'حُفظت محليًا — بانتظار الاتصال')));
    } catch (e) { if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.toString()))); }
  }
  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('MotoCenter'), actions: [Icon(online ? Icons.cloud_done : Icons.cloud_off, color: online ? Colors.greenAccent : Colors.orangeAccent), IconButton(onPressed: sync, icon: const Icon(Icons.sync))]),
    body: Directionality(textDirection: TextDirection.rtl, child: Column(children: [
      Container(width: double.infinity, padding: const EdgeInsets.all(14), color: const Color(0xFF1A1E25), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('أهلاً ${widget.user['full_name'] ?? ''}', style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
        Text(message, style: const TextStyle(color: Colors.white60)),
        Text('الصلاحية: ${widget.user['role']}', style: const TextStyle(color: Colors.white38, fontSize: 12)),
      ])),
      Expanded(child: items.isEmpty ? const Center(child: Text('لا توجد منتجات محلية. اتصل بالخادم لمزامنة المخزون.')) : ListView.separated(itemCount: items.length, separatorBuilder: (_, __) => const Divider(height: 1), itemBuilder: (context, index) {
        final x = items[index];
        return ListTile(title: Text('${x['name']}'), subtitle: Text('كود: ${x['sku']} • الكمية: ${x['quantity']}'), trailing: FilledButton.tonal(onPressed: (x['quantity'] as int) > 0 ? () => sell(x) : null, child: const Text('بيع')));
      })),
    ])),
  );
}
), '');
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
  static Future<Map<String, dynamic>> login(String username, String password) async {
    final response = await http.post(Uri.parse('$apiBase/api/v1/auth/login'), headers: await headers(auth: false), body: jsonEncode({'username': username, 'password': password})).timeout(const Duration(seconds: 12));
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
    final response = await http.post(Uri.parse('$apiBase/api/v1/auth/refresh'), headers: await headers(auth: false), body: jsonEncode({'refresh_token': refresh})).timeout(const Duration(seconds: 12));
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
    var response = await http.get(Uri.parse('$apiBase/api/v1/products'), headers: await headers()).timeout(const Duration(seconds: 12));
    if (response.statusCode == 401) {
      await refreshTokens();
      response = await http.get(Uri.parse('$apiBase/api/v1/products'), headers: await headers()).timeout(const Duration(seconds: 12));
    }
    if (response.statusCode != 200) throw Exception('تعذر تحميل المنتجات (${response.statusCode})');
    return jsonDecode(response.body) as List<dynamic>;
  }
  static Future<void> pushPending() async {
    final pending = await LocalStore.instance.pending();
    if (pending.isEmpty) return;
    final events = pending.map((e) => {'event_id': e['event_id'], 'event_type': e['event_type'], 'payload': jsonDecode(e['payload'] as String)}).toList();
    var response = await http.post(Uri.parse('$apiBase/api/v1/sync/push'), headers: await headers(), body: jsonEncode({'device_id': Platform.localHostname, 'events': events})).timeout(const Duration(seconds: 20));
    if (response.statusCode == 401) {
      await refreshTokens();
      response = await http.post(Uri.parse('$apiBase/api/v1/sync/push'), headers: await headers(), body: jsonEncode({'device_id': Platform.localHostname, 'events': events})).timeout(const Duration(seconds: 20));
    }
    if (response.statusCode != 200) throw Exception('فشلت المزامنة (${response.statusCode})');
    final data = jsonDecode(response.body) as Map<String, dynamic>;
    for (final result in data['results'] as List<dynamic>) {
      final row = result as Map<String, dynamic>;
      await LocalStore.instance.markEvent(row['event_id'] as String, row['status'] == 'accepted' ? 'synced' : 'conflict', row['reason']?.toString());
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
  bool busy = false;
  String? error;
  Future<void> submit() async {
    setState(() { busy = true; error = null; });
    try {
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
    TextField(controller: username, decoration: const InputDecoration(labelText: 'اسم المستخدم', prefixIcon: Icon(Icons.person))),
    const SizedBox(height: 12),
    TextField(controller: password, obscureText: true, onSubmitted: (_) => submit(), decoration: const InputDecoration(labelText: 'كلمة المرور', prefixIcon: Icon(Icons.lock))),
    if (error != null) Padding(padding: const EdgeInsets.only(top: 12), child: Text(error!, style: const TextStyle(color: Colors.redAccent))),
    const SizedBox(height: 20),
    SizedBox(width: double.infinity, child: FilledButton(onPressed: busy ? null : submit, child: busy ? const CircularProgressIndicator() : const Text('تسجيل الدخول'))),
    const SizedBox(height: 10), const Text('يجب ضبط عنوان الخادم API_BASE_URL عند البناء', style: TextStyle(color: Colors.white38, fontSize: 11)),
  ])))));
}

class HomePage extends StatefulWidget {
  final Map<String, dynamic> user;
  const HomePage({super.key, required this.user});
  @override
  State<HomePage> createState() => _HomePageState();
}
class _HomePageState extends State<HomePage> {
  List<Map<String, Object?>> items = [];
  bool online = false, busy = false;
  String message = 'البيانات المحلية';
  Timer? timer;
  @override
  void initState() { super.initState(); refreshLocal(); sync(); timer = Timer.periodic(const Duration(seconds: 30), (_) => sync()); }
  @override
  void dispose() { timer?.cancel(); super.dispose(); }
  Future<void> refreshLocal() async { final data = await LocalStore.instance.products(); if (mounted) setState(() => items = data); }
  Future<void> sync() async {
    if (busy) return;
    setState(() => busy = true);
    try {
      await Api.pushPending();
      await LocalStore.instance.replaceProducts(await Api.fetchProducts());
      online = true; message = 'متصل — تمت المزامنة';
    } catch (_) { online = false; message = 'غير متصل — البيانات المحلية'; }
    finally { await refreshLocal(); if (mounted) setState(() => busy = false); }
  }
  Future<void> sell(Map<String, Object?> product) async {
    final qty = TextEditingController(text: '1');
    final chosen = await showDialog<int>(context: context, builder: (context) => AlertDialog(title: Text('بيع ${product['name']}'), content: TextField(controller: qty, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'الكمية')), actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('إلغاء')), FilledButton(onPressed: () => Navigator.pop(context, int.tryParse(qty.text)), child: const Text('تأكيد'))]));
    if (chosen == null || chosen <= 0) return;
    if (chosen > (product['quantity'] as int)) { if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('الكمية المحلية غير كافية'))); return; }
    try {
      await LocalStore.instance.queueSale(product['id'] as String, chosen);
      await refreshLocal();
      if (online) await sync();
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(online ? 'تم إرسال العملية للمزامنة' : 'حُفظت محليًا — بانتظار الاتصال')));
    } catch (e) { if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.toString()))); }
  }
  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('MotoCenter'), actions: [Icon(online ? Icons.cloud_done : Icons.cloud_off, color: online ? Colors.greenAccent : Colors.orangeAccent), IconButton(onPressed: sync, icon: const Icon(Icons.sync))]),
    body: Directionality(textDirection: TextDirection.rtl, child: Column(children: [
      Container(width: double.infinity, padding: const EdgeInsets.all(14), color: const Color(0xFF1A1E25), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('أهلاً ${widget.user['full_name'] ?? ''}', style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
        Text(message, style: const TextStyle(color: Colors.white60)),
        Text('الصلاحية: ${widget.user['role']}', style: const TextStyle(color: Colors.white38, fontSize: 12)),
      ])),
      Expanded(child: items.isEmpty ? const Center(child: Text('لا توجد منتجات محلية. اتصل بالخادم لمزامنة المخزون.')) : ListView.separated(itemCount: items.length, separatorBuilder: (_, __) => const Divider(height: 1), itemBuilder: (context, index) {
        final x = items[index];
        return ListTile(title: Text('${x['name']}'), subtitle: Text('كود: ${x['sku']} • الكمية: ${x['quantity']}'), trailing: FilledButton.tonal(onPressed: (x['quantity'] as int) > 0 ? () => sell(x) : null, child: const Text('بيع')));
      })),
    ])),
  );
}
