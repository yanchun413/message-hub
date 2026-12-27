part of 'hub.dart';

class LocalApi {
  final Hub h;
  LocalApi(this.h);
  late HttpServer server;
  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 28761);
    server.listen(handle);
  }

  Future<void> stop() => server.close(force: true);
  Future<void> handle(HttpRequest req) async {
    final res = req.response;
    void answer(int code, Obj data) {
      res.statusCode = code;
      res.headers.contentType = ContentType.json;
      res.write(jsonEncode(data));
    }

    try {
      final headers = req.headers;
      if (headers.host != '127.0.0.1' ||
          headers['origin'] != null ||
          h.localToken.isEmpty ||
          headers.value('authorization') != 'Bearer ${h.localToken}') {
        return answer(403, {'error': '本机 API 未授权'});
      }
      final tool = headers.value('x-ai-tool') ?? '',
          session = headers.value('x-ai-session-id') ?? '';
      if (!['codex', 'dsh', 'zcode'].contains(tool) ||
          session.isEmpty ||
          session.length > 128) {
        return answer(400, {'error': '请提供 X-AI-Tool 与 X-AI-Session-ID'});
      }
      final source = hash.sha256
          .convert(utf8.encode('$tool:$session'))
          .toString();
      final path = req.uri.path;
      if (path == '/v1/connections' || path.startsWith('/v1/connections/')) {
        await h.sharing.local(req, tool, session, answer);
        return;
      }
      List<Obj> contacts(bool group) => [
        for (final r in h.rooms)
          if (r['group'] == group && h.aliases[r['id']] != null)
            {
              'to': h.aliases[r['id']],
              'name': h.label(r),
              if (group) 'count': r['members'].length,
              if (!group) 'online': h.devices[h.other(r)]?['online'] == true,
              if (!group) 'platform': h.devices[h.other(r)]?['platform'],
            },
      ];
      if (req.method == 'GET') {
        if (path == '/v1/friends' || path == '/v1/groups') {
          return answer(200, {'items': contacts(path.endsWith('groups'))});
        }
        if (path.startsWith('/v1/tasks/')) {
          final j = h.jobs[req.uri.pathSegments.last];
          if (j == null || j['source'] != source) {
            return answer(404, {'error': '任务不存在'});
          }
          return answer(200, {
            'task_id': j['id'],
            'to': h.aliases[j['room']],
            for (final k in [
              'status',
              'offset',
              'size',
              'total',
              'delivered',
              'expires',
            ])
              if (j[k] != null) k: j[k],
            if (j['error'] != null) 'error': '发送暂停，请在客户端检查',
          });
        }
      }
      if (req.method != 'POST' ||
          ![
            '/v1/files/send',
            '/v1/images/send',
            '/v1/messages/send',
          ].contains(path)) {
        return answer(404, {'error': '接口不存在'});
      }
      if (req.contentLength < 0 || req.contentLength > 10000100000) {
        return answer(413, {'error': '请求大小无效'});
      }
      final nonce = headers.value('idempotency-key') ?? uid.v4();
      final key = hash.sha256.convert(utf8.encode('$source:$nonce')).toString();
      Obj params = {};
      File? file;
      String? name;
      final isImage = path.contains('/images/');
      final isText = path.contains('/messages/');
      try {
        if (isText) {
          if (req.contentLength > 64000) return answer(413, {'error': '消息过长'});
          params = jsonDecode(await utf8.decoder.bind(req).join());
        } else {
          final b = headers.contentType?.parameters['boundary'];
          if (b == null) {
            return answer(400, {'error': '需要 multipart/form-data'});
          }
          await for (final part in MimeMultipartTransformer(b).bind(req)) {
            final d = HeaderValue.parse(
              part.headers['content-disposition'] ?? '',
            );
            if (d.parameters['name'] == 'to') {
              if (params.containsKey('to')) throw const FormatException();
              final buf = BytesBuilder();
              await for (final c in part) {
                if (buf.length + c.length > 256) throw const FormatException();
                buf.add(c);
              }
              params['to'] = utf8.decode(buf.takeBytes());
            } else if (d.parameters['name'] == (isImage ? 'image' : 'file') &&
                file == null) {
              name = safeName(d.parameters['filename'] ?? 'attachment');
              file = File(paths.join(h.root.path, 'upload-${uid.v4()}'));
              await part.pipe(file.openWrite());
            } else {
              throw const FormatException();
            }
          }
          if (file == null) throw const FormatException();
        }
        final to = params['to'];
        final possible = h.rooms
            .where(
              (r) => to is String && to.isNotEmpty && h.aliases[r['id']] == to,
            )
            .toList();
        if (possible.length != 1) return answer(409, {'error': '没有唯一匹配的授权收件名'});
        final id = possible.single['id'];
        final prior = h.jobs[h.jobId(key)];
        if (prior != null && prior['room'] != id) {
          return answer(409, {'error': '重复标识与原目标冲突'});
        }
        final job = isText
            ? await h.send(id, params['text'], request: key, source: source)
            : await h.enqueue(
                id,
                file!,
                image: isImage,
                request: key,
                name: name,
                source: source,
              );
        if (job['path'] == file?.path) file = null;
        answer(202, {'task_id': job['id'], 'status': job['status']});
      } finally {
        if (file != null && await file.exists()) await file.delete();
      }
    } catch (_) {
      answer(400, {'error': '检查请求内容和当前网络'});
    } finally {
      await res.close();
    }
  }
}
