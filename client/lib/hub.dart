import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:crypto/crypto.dart' as hash;
import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:uuid/uuid.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart' as paths;
import 'package:mime/mime.dart';
part 'local_api.dart';
part 'sharing.dart';
part 'storage.dart';

typedef Obj = Map<String, dynamic>;
const serverUrl = String.fromEnvironment(
  'HUB_URL',
  defaultValue: 'https://message.example.com',
);
const uid = Uuid();
const picturePreviewThreshold = 500000;
const vault = FlutterSecureStorage();
int seconds() => DateTime.now().millisecondsSinceEpoch ~/ 1000;
String sizeOf(int n) => n >= 1000000000
    ? '${(n / 1e9).toStringAsFixed(2)} GB'
    : n >= 1000000
    ? '${(n / 1e6).toStringAsFixed(1)} MB'
    : n >= 1000
    ? '${(n / 1000).toStringAsFixed(1)} KB'
    : '$n B';
String safeName(String s) =>
    paths.basename(s).replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1f]'), '_');
String fmt(int? t) {
  if (t == null) return '';
  final date = DateTime.fromMillisecondsSinceEpoch(t * 1000),
      today = DateTime.now();
  return today.difference(date).inHours < 24 && date.day == today.day
      ? '${date.hour.toString().padLeft(2, "0")}:${date.minute.toString().padLeft(2, "0")}'
      : '${date.month}/${date.day}';
}

class Hub extends ChangeNotifier {
  late final sharing = Sharing(this);
  void sharingChanged() => notifyListeners();
  String get platformName => Platform.isAndroid ? 'Android' : 'Windows';
  String base = serverUrl,
      me = '',
      token = '',
      notice = '',
      deviceName = '',
      localToken = '';
  bool ready = false, online = false, busy = false, again = false;
  int cursor = 0;
  Obj snapshot = {}, jobs = {}, aliases = {}, reads = {};
  List<Obj> messages = [];
  final http.Client client = http.Client();
  late Directory root;
  DesktopStorage? desktopStorage;
  bool storageProblem = false;
  String? androidFolder;
  static const filesBridge = MethodChannel('net.messagehub/files');
  String get storageLabel {
    if (Platform.isAndroid) return androidFolder ?? '下载 / Message Hub';
    return desktopStorage?.active?.path ?? '安装目录下的 MessageHubData';
  }

  Future<void> setAndroidFolder({bool reset = false}) async {
    final next = await filesBridge.invokeMethod<String>(
      reset ? 'resetFolder' : 'pickFolder',
      {'device': me},
    );
    if (!reset && next == null) return;
    androidFolder = next;
    notifyListeners();
  }

  void changeStorage(Directory? selected) {
    final storage = desktopStorage!;
    final base = selected ?? storage.defaultBase();
    if (paths.equals(storage.active!.path, base.path) && !storageProblem) {
      return;
    }
    storage.commit(base, _snapshotJson());
    root = storage.profile(base);
    storageProblem = false;
    _lastTrim = null;
    notifyListeners();
  }

  late SimpleKeyPair kp;
  WebSocket? channel;
  Timer? reconnect;
  LocalApi? api;
  final _working = <String>{};
  final downloads = <String, double>{};
  Obj get devices => snapshot['devices'] ?? {};
  List<Obj> get rooms => List<Obj>.from(snapshot['rooms'] ?? []);
  List<Obj> get invites => List<Obj>.from(snapshot['invites'] ?? []);
  List<Obj> get relations => List<Obj>.from(snapshot['relations'] ?? []);
  List<Obj> get pending => relations
      .where((r) => r['state'] == 'pending' && r['users'][1] == me)
      .toList();
  String other(Obj r) =>
      (r['members'] as Map).keys.firstWhere((id) => id != me, orElse: () => '');
  String label(Obj r) =>
      r['group'] ? r['title'] : devices[other(r)]?['name'] ?? '设备';
  Obj? room(String? k) => rooms.where((r) => r['id'] == k).firstOrNull;
  Obj? last(String k) => messages.where((m) => m['room'] == k).lastOrNull;
  int unread(String k) => messages
      .where(
        (m) =>
            m['room'] == k && m['sender'] != me && m['seq'] > (reads[k] ?? 0),
      )
      .length;
  void read(String k) {
    reads[k] = last(k)?['seq'] ?? 0;
    save();
    notifyListeners();
  }

  Future<void> loadProfile(Directory support, {Directory? install}) async {
    root = Directory(paths.join(support.path, me));
    if (Platform.isWindows) {
      final storage = desktopStorage = DesktopStorage(
        install: install ?? File(Platform.resolvedExecutable).parent,
        support: support,
        device: me,
      );
      final previous = storage.previous();
      if (previous != null) root = storage.profile(previous);
    } else {
      await root.create(recursive: true);
      if (Platform.isAndroid) {
        androidFolder = await filesBridge.invokeMethod<String>(
          'currentFolder',
          {'device': me},
        );
      }
    }
    final f = File(paths.join(root.path, 'state.json'));
    if (f.existsSync()) {
      final v = jsonDecode(await f.readAsString());
      snapshot = v['state'];
      jobs = v['jobs'];
      sharing.closed.addAll(List<String>.from(v['closedConnections'] ?? []));
      cursor = v['cursor'];
      aliases = v['aliases'];
      reads = v['reads'];
      messages = List<Obj>.from(v['messages']);
    }
    final storage = desktopStorage;
    if (storage != null && storage.active == null) {
      final base = storage.defaultBase();
      storage.commit(base, _snapshotJson());
      root = storage.profile(base);
    }
  }

  Future<void> init() async {
    try {
      storageProblem = false;
      base = await vault.read(key: 'server') ?? serverUrl;
      final tag = hash.sha256
          .convert(utf8.encode(base))
          .toString()
          .substring(0, 16);
      final key = 'identity_$tag';
      final old = await vault.read(key: key);
      if (old != null) {
        final data = jsonDecode(old);
        me = data['id'];
        kp = await Ed25519().newKeyPairFromSeed(base64Decode(data['seed']));
      } else {
        me = uid.v4();
        kp = await Ed25519().newKeyPair();
        await vault.write(
          key: key,
          value: jsonEncode({
            'id': me,
            'seed': base64Encode(await kp.extractPrivateKeyBytes()),
          }),
        );
      }
      await loadProfile(await getApplicationSupportDirectory());
      deviceName = snapshot['me']?['name'] ?? '';
      if (deviceName.isEmpty) {
        try {
          deviceName = Platform.isAndroid
              ? (await DeviceInfoPlugin().androidInfo).model
              : Platform.localHostname;
        } catch (_) {}
        if (deviceName.isEmpty) {
          deviceName = Platform.isAndroid ? 'Android 手机' : 'Windows 电脑';
        }
      }
      ready = true;
      notifyListeners();
      if (Platform.isWindows) {
        localToken = await vault.read(key: 'api_$me') ?? '';
        if (localToken.isNotEmpty) {
          try {
            await enableApi();
          } catch (_) {
            notice = '本机 API 端口被占用';
          }
        }
      }
      await connect();
    } catch (e) {
      storageProblem = desktopStorage != null && !ready;
      notice = storageProblem
          ? '存储目录不可用，请检查磁盘连接和读写权限后重试。\n$e'
          : '本机身份初始化失败，请检查系统密钥存储。$e';
      notifyListeners();
    }
  }

  String _snapshotJson() => jsonEncode({
    'state': snapshot,
    'messages': messages,
    'jobs': jobs,
    'closedConnections': sharing.closed.toList(),
    'cursor': cursor,
    'aliases': aliases,
    'reads': reads,
  });

  void save() {
    if (!ready) return;
    try {
      _writeAtomic(File(paths.join(root.path, 'state.json')), _snapshotJson());
      storageProblem = false;
    } on FileSystemException {
      storageProblem = true;
    }
  }

  Future<void> enableApi() async {
    if (api != null) return;
    localToken = localToken.isEmpty
        ? base64UrlEncode(
            List.generate(32, (_) => Random.secure().nextInt(256)),
          )
        : localToken;
    final a = LocalApi(this);
    await a.start();
    api = a;
    await vault.write(key: 'api_$me', value: localToken);
    notifyListeners();
  }

  Future<void> disableApi() async {
    await api?.stop();
    api = null;
    localToken = '';
    await vault.delete(key: 'api_$me');
    notifyListeners();
  }

  Uri uri(String path) => Uri.parse('$base/api/v1/$path');
  Map<String, String> get headers => {'Authorization': 'Bearer $token'};
  Future<Obj> call(String path, [Obj? body, List<int>? binary]) async {
    final url = uri(path);
    final f = binary != null
        ? client.post(
            url,
            headers: {...headers, 'Content-Type': 'application/octet-stream'},
            body: binary,
          )
        : body == null
        ? client.get(url, headers: headers)
        : client.post(
            url,
            headers: {...headers, 'Content-Type': 'application/json'},
            body: utf8.encode(jsonEncode(body)),
          );
    final res = await f.timeout(
      Duration(seconds: path.endsWith('/finish') ? 600 : 25),
    );
    if (res.statusCode == 401 && online) {
      channel?.close();
      offline();
    }
    if (res.statusCode >= 500) throw Exception('服务暂不可用 (${res.statusCode})');
    final val = jsonDecode(utf8.decode(res.bodyBytes));
    if (res.statusCode >= 400 && path == 'assist') {
      throw AssistError(
        res.statusCode,
        val['detail'] is String ? val['detail'] : '请求失败',
      );
    }
    if (res.statusCode >= 400) throw Exception(val['detail'] ?? '请求失败');
    return val;
  }

  bool connecting = false;
  Future<void> connect() async {
    if (connecting || !ready || online) return;
    connecting = true;
    reconnect?.cancel();
    try {
      final n = (await call('challenge', {'id': me}))['nonce'];
      final sig = await Ed25519().sign(utf8.encode('hub:$me:$n'), keyPair: kp);
      final login = await call('login', {
        'name': deviceName,
        'nonce': n,
        'sig': base64Encode(sig.bytes),
        'pub': base64Encode((await kp.extractPublicKey()).bytes),
        'platform': platformName,
      });
      token = login['token'];
      final s = await WebSocket.connect(
        '${base.replaceFirst("http", "ws")}/ws',
        headers: headers,
      ).timeout(const Duration(seconds: 10));
      channel = s;
      s.pingInterval = const Duration(seconds: 18);
      online = true;
      notice = '';
      s.listen(
        (_) => sync(),
        onError: (_) {
          if (channel == s) offline();
        },
        onDone: () {
          if (channel == s) offline();
        },
      );
      await sync();
      for (final j in jobs.values.toList()) {
        if ([
          'uploading',
          'pending_approval',
          'queued',
          'paused',
        ].contains(j['status'])) {
          transfer(j);
        }
      }
    } catch (e) {
      offline();
    } finally {
      connecting = false;
    }
  }

  void offline() {
    online = false;
    notice = '无法连接服务器，正在自动重试';
    notifyListeners();
    reconnect?.cancel();
    reconnect = Timer(const Duration(seconds: 10), connect);
  }

  Future<void> sync() async {
    if (!online) return;
    if (busy) {
      again = true;
      return;
    }
    busy = true;
    try {
      do {
        again = false;
        final obj = await call('state?after=$cursor');
        final batch = List<Obj>.from(obj.remove('messages'));
        final acks = obj.remove('acks');
        final connections = obj.remove('connections');
        snapshot = obj;
        if (connections is List) {
          sharing.update(List<Obj>.from(connections));
        }
        aliases.removeWhere((id, _) => room(id) == null);
        deviceName = obj['me']['name'];
        for (final m in messages) {
          if (acks.containsKey(m['id'])) m['acks'] = acks[m['id']];
        }
        messages.addAll(batch);
        if (batch.isNotEmpty) cursor = batch.last['seq'];
        if (batch.length == 3000) again = true;
        for (final m in messages.where((m) => m['sender'] == me)) {
          final j = jobs[m['id']];
          if (j != null) {
            j['status'] = m['acks'].length >= m['audience'].length - 1
                ? 'delivered'
                : 'sent';
            j['delivered'] = m['acks'].length;
            j['total'] = m['audience'].length - 1;
          }
        }
        save();
        notifyListeners();
        final ids = messages
            .where(
              (m) =>
                  m['sender'] != me &&
                  !m['acks'].contains(me) &&
                  room(m['room']) != null,
            )
            .map((m) => m['id'])
            .toList();
        if (ids.isNotEmpty) {
          await call('ack', {'ids': ids});
          for (final m in messages) {
            if (ids.contains(m['id'])) m['acks'].add(me);
          }
        }
        for (final upload in obj['uploads']) {
          final j = jobs[upload['id']];
          if (j != null &&
              j['status'] == 'pending_approval' &&
              upload['status'] != 'pending_approval') {
            transfer(j);
          }
        }
      } while (again);
    } catch (e) {
      channel?.close();
      offline();
    } finally {
      busy = false;
    }
  }

  Future<Obj> action(String op, [Obj? data]) async {
    final ret = await call('action', {'op': op, ...?data});
    await sync();
    return ret;
  }

  String jobId(String key) =>
      hash.sha256.convert(utf8.encode('$me:$key')).toString();
  Future<Obj> send(
    String roomId,
    String text, {
    String? request,
    String source = '',
  }) async {
    final key = request ?? uid.v4(), id = jobId(key);
    if (jobs.containsKey(id)) return jobs[id];
    final m = await call('send', {'room': roomId, 'text': text, 'key': key});
    final j = jobs[id] = <String, dynamic>{
      'id': id,
      'room': roomId,
      'source': source,
      'status': 'sent',
      'total': m['audience'].length - 1,
    };
    await sync();
    return j;
  }

  Future<Obj> enqueue(
    String roomId,
    File f, {
    String? request,
    String source = '',
    bool image = false,
    String? name,
    String? connection,
  }) async {
    final key = request ?? uid.v4(), id = jobId(key);
    if (jobs.containsKey(id)) return jobs[id];
    final size = await f.length();
    if (size > 10000000000) throw Exception('文件超过 10 GB');
    final j = jobs[id] = <String, dynamic>{
      'id': id,
      'key': key,
      'source': source,
      'receivingAlias': aliases[roomId],
      'room': roomId,
      'name': name ?? paths.basename(f.path),
      'status': 'queued',
      'size': size,
      'offset': 0,
      'path': f.path,
      'connection': ?connection,
      'type': image ? 'image' : 'file',
    };
    save();
    notifyListeners();
    transfer(j);
    return j;
  }

  Future<void> transfer(Obj j) async {
    final id = j['id'];
    if (!_working.add(id)) return;
    final sw = Stopwatch()..start();
    void checkSharing() {
      if (j['connection'] != null && !sharing.canShare(j['connection'])) {
        j['status'] = 'cancelled';
        throw Exception('共享连接已关闭');
      }
    }

    try {
      final file = File(j['path']);
      final fromApi = j['source'] != '';
      if (fromApi &&
          (j['receivingAlias'] == null ||
              aliases[j['room']] != j['receivingAlias'] ||
              localToken.isEmpty)) {
        throw Exception('目标授权已改变');
      }
      j['error'] = null;
      if (!online) {
        j['status'] = 'paused';
        return;
      }
      if (!await file.exists()) throw Exception('本地文件已移走');
      j['sha256'] ??= (await hash.sha256.bind(file.openRead()).first)
          .toString();
      if (j['status'] == 'cancelled') return;
      checkSharing();
      final a = await call('files', {
        for (final k in [
          'room',
          'name',
          'size',
          'sha256',
          'key',
          'type',
          'connection',
        ])
          if (j[k] != null) k: j[k],
      });
      j['status'] = a['status'];
      j['offset'] = a['offset'];
      j['updated'] = seconds();
      if (a['status'] == 'complete') {
        j['status'] = 'sent';
        await sync();
        return;
      }
      if (a['status'] != 'uploading') return;
      final input = await file.open();
      try {
        await input.setPosition(j['offset']);
        while (j['offset'] < j['size']) {
          checkSharing();
          if (j['status'] == 'cancelled') return;
          if (fromApi &&
              (aliases[j['room']] != j['receivingAlias'] ||
                  localToken.isEmpty)) {
            throw Exception('目标授权已改变');
          }
          final part = await input.read(4 * 1024 * 1024);
          if (part.isEmpty) throw Exception('文件长度发生变化');
          final next = await call(
            "chunk/$id?offset=${j['offset']}",
            null,
            part,
          );
          j['offset'] = next['offset'];
          notifyListeners();
        }
      } finally {
        await input.close();
      }
      if (j['status'] == 'cancelled') return;
      checkSharing();
      final message = await call('files/$id/finish', {});
      j['expires'] = message['expires'];
      j['status'] = 'sent';
      metric('transfer', sw.elapsedMilliseconds);
      await sync();
    } catch (e) {
      if (j['status'] == 'cancelled') return;
      j['status'] = 'paused';
      j['error'] = e.toString();
      metric('transfer', sw.elapsedMilliseconds, 'error');
    } finally {
      _working.remove(id);
      if (j['connection'] != null &&
          [
            'sent',
            'delivered',
            'cancelled',
            'rejected',
          ].contains(j['status'])) {
        try {
          await sharing.dropCache(j['path']);
        } catch (_) {}
      }
      if ([
            'sent',
            'delivered',
            'cancelled',
            'rejected',
          ].contains(j['status']) &&
          j['source'] != '' &&
          (desktopStorage?.ownsUpload(j['path']) ??
              (paths.dirname(j['path']) == root.path)) &&
          paths.basename(j['path']).startsWith('upload-')) {
        try {
          await File(j['path']).delete();
        } catch (_) {}
      }
      save();
      notifyListeners();
    }
  }

  Iterable<Obj> get transfers sync* {
    for (final j in jobs.values) {
      if (j['path'] != null &&
          !['sent', 'delivered', 'cancelled'].contains(j['status'])) {
        yield j;
      }
    }
    for (final a in snapshot['uploads'] ?? []) {
      if (a['forward_source'] != null &&
          a['status'] == 'pending_approval' &&
          a['expires'] > seconds()) {
        yield <String, dynamic>{...a, 'updated': a['created']};
      }
    }
  }

  final _media = <String, Future<File>>{};
  final originalProgress = ValueNotifier<Map<String, double>>({});

  Future<File> picture(Obj m) {
    if (m['size'] <= picturePreviewThreshold) return cached(m);
    final key = hash.sha256
        .convert(utf8.encode('preview:${m["file"]}'))
        .toString();
    return _media.putIfAbsent(
      key,
      () => _fetchMedia(m, previewKey: key).whenComplete(() {
        _media.remove(key);
      }),
    );
  }

  DateTime? _lastTrim;
  Future<File> cached(Obj m) {
    final id = m['file'] as String;
    return _media.putIfAbsent(
      id,
      () => _fetchMedia(m).whenComplete(() {
        _media.remove(id);
      }),
    );
  }

  Future<File> _fetchMedia(Obj m, {String? previewKey}) async {
    final id = m['file'] as String;
    if (m['expires'] <= seconds() || !RegExp(r'^[a-f0-9]{64}$').hasMatch(id)) {
      throw Exception('附件已失效');
    }
    final baseDir = desktopStorage != null
        ? Directory(paths.join(root.path, 'PreviewCache'))
        : Directory(
            paths.join((await getTemporaryDirectory()).path, 'mh-media', me),
          );
    final dir = await Directory(paths.join(baseDir.path, previewKey ?? id))
        .create(recursive: true);
    if (_lastTrim == null ||
        DateTime.now().difference(_lastTrim!) > const Duration(minutes: 5)) {
      _lastTrim = DateTime.now();
      unawaited(_trimMedia(baseDir));
    }
    if (previewKey == null) return download(m, dir, originalName: true);
    final file = File(paths.join(dir.path, 'preview.jpg'));
    if (await file.exists()) return file;
    final req = http.Request('GET', uri('preview/$id'))
      ..headers.addAll(headers);
    final response = await client
        .send(req)
        .timeout(const Duration(seconds: 20));
    if (response.statusCode != 200 ||
        response.headers['content-type'] != 'image/jpeg' ||
        (response.contentLength ?? 0) <= 0 ||
        response.contentLength! > 180000) {
      await response.stream.listen(null).cancel();
      throw Exception('预览不可用');
    }
    final bytes = await response.stream.toBytes().timeout(
      const Duration(seconds: 15),
    );
    if (bytes.length != response.contentLength ||
        hash.sha256.convert(bytes).toString() !=
            response.headers['x-file-sha256']) {
      throw Exception('图片预览校验失败');
    }
    final temp = File('${file.path}.part');
    await temp.writeAsBytes(bytes, flush: true);
    return temp.rename(file.path);
  }

  Future<void> _trimMedia(Directory dir) async {
    try {
      final entries = <({File file, FileStat stat})>[];
      await for (final f in dir.list(recursive: true, followLinks: false)) {
        if (f is File &&
            paths.equals(f.parent.parent.path, dir.path) &&
            RegExp(r'^[a-f0-9]{64}$').hasMatch(paths.basename(f.parent.path))) {
          entries.add((file: f, stat: await f.stat()));
        }
      }
      entries.sort((a, b) => b.stat.modified.compareTo(a.stat.modified));
      var bytes = 0;
      for (final entry in entries) {
        bytes += entry.stat.size;
        final file = entry.file;
        final age = DateTime.now().difference(entry.stat.modified);
        if (_media.containsKey(paths.basename(file.parent.path)) ||
            age < const Duration(minutes: 10)) {
          continue;
        }
        if (bytes > 256 * 1024 * 1024 || age >= const Duration(hours: 48)) {
          try {
            await file.delete();
            await file.parent.delete();
          } on FileSystemException {
            /* Another cached item is still in use. */
          }
        }
      }
    } on FileSystemException {
      /* The OS may purge its cache at any time. */
    }
  }

  Future<File> download(
    Obj m,
    Directory target, {
    bool originalName = false,
  }) async {
    final id = m['file'];
    if (downloads.containsKey(id)) throw Exception('正在下载');
    downloads[id] = 0;
    notifyListeners();
    final sw = Stopwatch()..start();
    try {
      final name = safeName(m['text']);
      if (name.isEmpty || name == '.' || name == '..') throw Exception('文件名无效');
      final file = File(
        paths.join(target.path, originalName ? name : '$id-$name'),
      );
      if (await file.exists()) return file;
      final temp = File('${file.path}.part');
      int n = await temp.exists() ? await temp.length() : 0;
      if (n >= m['size']) n = 0;
      final req = http.Request('GET', uri('download/$id'))
        ..headers.addAll({...headers, if (n > 0) 'Range': 'bytes=$n-'});
      final res = await client.send(req);
      if (![200, 206].contains(res.statusCode)) {
        await res.stream.drain();
        throw Exception('文件已过期或没有下载权限');
      }
      if (res.statusCode == 200) n = 0;
      final out = temp.openWrite(
        mode: n > 0 ? FileMode.append : FileMode.write,
      );
      try {
        await out.addStream(
          res.stream.map((chunk) {
            n += chunk.length;
            downloads[id] = n / max(1, m['size'] as int);
            if (originalName &&
                m['size'] > picturePreviewThreshold &&
                downloads[id]! - (originalProgress.value[id] ?? 0) >= .01) {
              originalProgress.value = {
                ...originalProgress.value,
                id: downloads[id]!,
              };
            }
            return chunk;
          }),
        );
      } finally {
        await out.close();
      }
      if (n != m['size'] ||
          (await hash.sha256.bind(temp.openRead()).first).toString() !=
              res.headers['x-file-sha256']) {
        await temp.delete();
        throw Exception('校验失败，请重新下载');
      }
      metric('download', sw.elapsedMilliseconds);
      return await temp.rename(file.path);
    } finally {
      downloads.remove(id);
      if (originalProgress.value.containsKey(id)) {
        originalProgress.value = {...originalProgress.value}..remove(id);
      }
      notifyListeners();
    }
  }

  final metrics = <Obj>[];
  Timer? delayed;
  void metric(String event, int ms, [String result = 'ok']) {
    if (metrics.length < 300) {
      metrics.add({
        'event': event,
        'ms': ms,
        'result': result,
        'at': seconds(),
      });
    }
    delayed ??= Timer(const Duration(seconds: 60), flush);
  }

  Future<void> flush() async {
    delayed = null;
    try {
      final batch = metrics.take(50).toList();
      await call('logs/batches', {'events': batch});
      metrics.removeRange(0, batch.length);
    } catch (_) {}
    if (metrics.isNotEmpty) delayed = Timer(const Duration(seconds: 60), flush);
  }
}
