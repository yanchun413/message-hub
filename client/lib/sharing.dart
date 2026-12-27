part of 'hub.dart';

class Sharing {
  Sharing(this.h);
  final Hub h;
  static const bridge = MethodChannel('net.messagehub/sharing');
  List<Obj> connections = [];
  final _busy = <String>{};
  final closed = <String>{};
  final _approving = <String>{};
  Obj _grants = {};
  bool foreground = true, loaded = false;
  String get storage => 'phone_sharing_${h.me}';
  Obj? find(String id) =>
      connections.where((c) => c['connection_id'] == id).firstOrNull;
  bool live(Obj c) =>
      c['expires'] > seconds() && !closed.contains(c['connection_id']);
  bool canShare(String id) {
    final c = find(id);
    return c != null &&
        live(c) &&
        c['state'] == 'connected' &&
        c['target_uuid'] == h.me &&
        h.online;
  }

  String? code(String id) => _grants[id]?['code'];
  String? folder(String id) => _grants[id]?['name'];

  Future<Obj> action(String op, String id, [Obj? extra]) =>
      h.call('assist', {'op': op, 'connection_id': id, ...?extra});
  Future<void> persist() =>
      vault.write(key: storage, value: jsonEncode(_grants));

  void update(List<Obj> rows) {
    connections = rows;
    for (final id in closed.toList()) {
      if (find(id) == null) {
        closed.remove(id);
      } else {
        unawaited(
          action('revoke', id, {
            'device_ui': true,
          }).then<void>((_) {}, onError: (Object _) {}),
        );
      }
    }
    if (h.platformName == 'Android') {
      unawaited(process());
    }
  }

  Future<void> process() async {
    if (!h.online || h.platformName != 'Android') return;
    try {
      if (!loaded) {
        if (!_busy.add('init')) return;
        try {
          _grants = jsonDecode(await vault.read(key: storage) ?? '{}');
          loaded = true;
          h.sharingChanged();
        } finally {
          _busy.remove('init');
        }
      }
      for (final id in _grants.keys.toList()) {
        if (!_approving.contains(id) &&
            (find(id) == null || !live(find(id)!))) {
          await forget(id);
        }
      }
      if (!foreground) return;
      for (final row in connections) {
        final id = row['connection_id'];
        final task = row['task'];
        if (task != null && canShare(id) && !_busy.contains(task['id'])) {
          unawaited(run(id, task));
        }
      }
    } catch (_) {
      /* Missing or invalid local grants never authorize access. */
    }
  }

  Future<void> forget(String id) async {
    final item = _grants.remove(id);
    final tree = item?['tree'];
    await persist();
    await bridge.invokeMethod('release', {
      'connection': id,
      if (tree != null && !_grants.values.any((g) => g['tree'] == tree))
        'tree': tree,
    });
  }

  Future<Obj?> pick() async => bridge.invokeMapMethod<String, dynamic>('pick');
  Future<void> abandon(String id, Obj selection) async {
    if (!_grants.values.any((g) => g['tree'] == selection['tree'])) {
      await bridge.invokeMethod('release', {
        'connection': id,
        'tree': selection['tree'],
      });
    }
  }

  Future<void> allow(String id, Obj? selection) async {
    if (!loaded || !_approving.add(id)) throw Exception('请稍后重试');
    try {
      String pin;
      do {
        pin = (10000000 + Random.secure().nextInt(90000000)).toString();
      } while (_grants.values.any((g) => g['code'] == pin));
      final c = find(id)!;
      _grants[id] = {'code': pin, 'source': c['source_uuid'], ...?selection};
      await persist();
      await action('allow', id, {
        'verification_code': pin,
        'files': selection != null,
      });
      await h.sync();
    } catch (_) {
      await forget(id);
      rethrow;
    } finally {
      _approving.remove(id);
    }
  }

  Future<void> close(String id, bool revoke) async {
    if (revoke) {
      closed.add(id);
      h.save();
      h.sharingChanged();
      if (_grants.containsKey(id)) await forget(id);
      if (!h.online) return;
    }
    await action(revoke ? 'revoke' : 'disconnect', id, {'device_ui': true});
    await h.sync();
  }

  Future<void> dropCache(String path) async {
    final folder = await getTemporaryDirectory();
    if (paths.dirname(path) == folder.path &&
        paths.basename(path).startsWith('mh-share-')) {
      await File(path).delete();
    }
  }

  Future<void> run(String id, Obj task) async {
    final key = task['id'] as String;
    if (!_busy.add(key)) return;
    File? temp;
    try {
      final c = find(id)!;
      final grant = _grants[id];
      if (!canShare(id) ||
          grant == null ||
          grant['source'] != c['source_uuid']) {
        throw Exception('连接未授权');
      }
      final op = task['kind'];
      Obj result;
      if (op == 'status') {
        result = (await bridge.invokeMapMethod<String, dynamic>('status'))!;
      } else {
        if (!c['files'] ||
            grant['tree'] == null ||
            !['list', 'download'].contains(op)) {
          throw Exception('没有目录权限');
        }
        final info = (await bridge.invokeMapMethod<String, dynamic>(
          op == 'list' ? 'list' : 'copy',
          {
            'connection': id,
            'tree': grant['tree'],
            'item': task['item'],
            'offset': task['offset'],
          },
        ))!;
        if (op == 'list') {
          result = {'items': info['items'], 'next_offset': info['next_offset']};
        } else {
          final file = temp = File(info['path']);
          if (!canShare(id) || find(id)?['task']?['id'] != key) {
            throw Exception();
          }
          final room = [h.me, c['source_uuid'] as String]..sort();
          final response = await action('answer', id, {
            'task_id': key,
            'result': {'ready': true},
          });
          if (response['ok'] != true || !canShare(id)) throw Exception();
          await h.enqueue(
            room.join('.'),
            file,
            name: safeName(info['name']),
            request: 'share-$key',
            connection: id,
          );
          temp = null;
          return;
        }
      }
      if (canShare(id)) {
        await action('answer', id, {'task_id': key, 'result': result});
      }
    } catch (_) {
      try {
        await action('answer', id, {'task_id': key, 'failed': true});
      } catch (_) {}
    } finally {
      _busy.remove(key);
      if (temp != null) {
        try {
          await dropCache(temp.path);
        } catch (_) {}
      }
    }
  }

  Future<void> local(
    HttpRequest req,
    String tool,
    String window,
    void Function(int, Obj) answer,
  ) async {
    if (!h.online) return answer(503, {'error': '电脑尚未连接中转服务'});
    final parts = req.uri.pathSegments;
    final post = req.method == 'POST';
    if (!post && req.method != 'GET') return answer(405, {'error': '请求方法不正确'});
    Obj data = {};
    if (post) {
      if (req.contentLength < 0 || req.contentLength > 4096) {
        return answer(413, {'error': '请求大小无效'});
      }
      if (req.contentLength > 0) {
        data = jsonDecode(await utf8.decoder.bind(req).join());
      }
    }
    final actor = {'ai_tool': tool, 'session_id': window};
    Future<Obj> send(String op, [Obj? extra]) =>
        h.call('assist', {'op': op, ...actor, ...?extra});
    try {
      if (parts.length == 2 && post) {
        final to = data['to'];
        final matches = h.rooms.where(
          (r) =>
              r['group'] == false &&
              to is String &&
              to.isNotEmpty &&
              h.aliases[r['id']] == to,
        );
        if (matches.length != 1) return answer(409, {'error': '需要唯一的已授权手机收件名'});
        final target = h.other(matches.single);
        final c = await send('request', {'target_uuid': target});
        return answer(201, c);
      }
      final mine = List<Obj>.from((await send('mine'))['items']);
      if (parts.length == 2) return answer(200, {'items': mine});
      final id = parts[2];
      if (closed.contains(id)) return answer(404, {'error': '连接已关闭'});
      final c = mine.where((r) => r['connection_id'] == id).firstOrNull;
      if (c == null) return answer(404, {'error': '没有对应的连接'});
      if (parts.length == 3 && !post) return answer(200, c);
      if (parts.length < 4) return answer(404, {'error': '接口不存在'});
      final op = parts[3];
      final room = ([h.me, c['target_uuid'] as String]..sort()).join('.');
      final fields = <String, dynamic>{
        'connection_id': id,
        'target_uuid': c['target_uuid'],
      };
      if (!['disconnect', 'revoke'].contains(op) &&
          (h.aliases[room] == null || h.room(room) == null)) {
        return answer(403, {'error': '手机收件授权已撤销'});
      }
      if (post &&
          parts.length == 4 &&
          [
            'connect',
            'disconnect',
            'revoke',
            'status',
            'files',
            'download',
          ].contains(op)) {
        if (op == 'connect') {
          fields['verification_code'] = data['verification_code'];
        }
        if (op == 'files' || op == 'download') {
          fields['item'] = data['item'] ?? '';
        }
        if (op == 'files') fields['offset'] = data['offset'] ?? 0;
        final result = await send(op == 'files' ? 'list' : op, fields);
        return answer(result.containsKey('task_id') ? 202 : 200, result);
      }
      if (!post &&
          op == 'tasks' &&
          (parts.length == 5 || parts.length == 6 && parts.last == 'file')) {
        final t = await send('result', {...fields, 'task_id': parts[4]});
        if (parts.length == 5) return answer(200, t);
        if (t['status'] != 'complete' || t['file_id'] == null) {
          return answer(409, {'error': '文件尚未就绪'});
        }
        final download = http.Request('GET', h.uri('download/${t["file_id"]}'))
          ..headers.addAll(h.headers);
        final range = req.headers.value('range');
        if (range != null) download.headers['Range'] = range;
        final file = await h.client.send(download);
        if (![200, 206].contains(file.statusCode)) {
          await file.stream.drain();
          return answer(file.statusCode, {'error': '下载失败'});
        }
        final out = req.response;
        out.statusCode = file.statusCode;
        out.headers.contentType = ContentType.binary;
        for (final key in [
          'content-length',
          'content-range',
          'x-file-sha256',
        ]) {
          if (file.headers[key] != null) {
            out.headers.set(key, file.headers[key]!);
          }
        }
        try {
          await out.addStream(file.stream);
        } catch (_) {
          await out.close();
        }
        return;
      }
      answer(404, {'error': '接口不存在'});
    } catch (e) {
      if (e is AssistError) {
        return answer(e.status, {'error': e.message});
      }
      answer(400, {'error': '请检查参数和手机连接状态'});
    }
  }
}

class AssistError implements Exception {
  final int status;
  final String message;
  AssistError(this.status, this.message);
  @override
  String toString() => message;
}
