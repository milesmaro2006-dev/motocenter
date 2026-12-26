import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

const apiBase = String.fromEnvironment('API_BASE_URL', defaultValue: 'http://10.0.2.2:8000');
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
    final id = _uuid();
    await db.insert('outbox', {'event_id': id, 'event_type': 'sale.create', 'payload': jsonEncode({'lines': [{'product_id': productId, 'quantity': quantity}]}), 'created_at': DateTime.now().toUtc().toIso8601String(), 'state': 'pending'});
    final changed = await db.rawUpdate('UPDATE products SET quantity = quantity - ? WHERE id = ? AND quantity >= ?', [quantity, productId, quantity]);
    if (changed != 1) { await db.delete('outbox', where: 'event_id = ?', whereArgs: [id]); throw Exception('المخزون المحلي غير كافٍ'); }
  }
  Future<List<Map<String, Object?>>> pending() => db.query('outbox', where: "state = 'pending'", orderBy: 'created_at');
  Future<void> markEvent(String id, String state, [String? error]) => db.update('outbox', {'state': state, 'error': error}, where: 'event_id = ?', whereArgs: [id]);
}

String _uuid() {
  final a = DateTime.now().microsecondsSinceEpoch.toRadixString(16).padLeft(16, '0');
  return '${a.substring(0,8)}-${a.substring(8,12)}-4${a.substring(13,16)}-a${a.substring(1,4)}-${a.substring(4,16)}';
}

class Api {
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
