import 'dart:io';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:message_hub/hub.dart';
import 'package:cryptography/cryptography.dart';
import 'package:http/http.dart' as http;

// Keep the installed Windows client's loopback port available during integration tests.
Future<int> startTestApi(LocalApi api) async {
  api.server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  api.server.listen(api.handle);
  return api.server.port;
}

Future<void> waitUntil(bool Function() cond) async {
  for (var n = 0; n < 160; n++) {
    if (cond()) return;
    await Future<void>.delayed(const Duration(milliseconds: 150));
  }
  fail('timeout waiting for relay');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  test(
    'two signed clients with loopback AI API',
    () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (call) async => Directory.systemTemp.path,
          );
      Future<Hub> join(String name) async {
        final h = Hub()
          ..base = 'http://127.0.0.1:28762'
          ..me = uid.v4()
          ..deviceName = name
          ..ready = true;
        h.root = await Directory.systemTemp.createTemp('hub-it-');
        h.kp = await Ed25519().newKeyPair();
        await h.connect();
        expect(h.online, isTrue);
        return h;
      }

      final a = await join('公司电脑'), b = await join('K80');
      await a.action('request', {'id': b.me});
      await waitUntil(() => b.pending.isNotEmpty);
      await b.action('accept', {'id': a.me});
      await waitUntil(() => a.rooms.isNotEmpty);
      final room = a.rooms.first['id'];
      a.aliases[room] = 'K80';
      final key = uid.v4();
      a.localToken = key;
      final api = LocalApi(a);
      final port = await startTestApi(api);
      final headers = {
        'Authorization': 'Bearer $key',
        'X-AI-Tool': 'codex',
        'X-AI-Session-ID': 'window-1',
      };
      Uri url(String path) => Uri.parse('http://127.0.0.1:$port/v1/$path');
      try {
        expect((await http.get(url('friends'))).statusCode, 403);
        expect(
          (await http.get(url('friends'), headers: headers)).body,
          contains('K80'),
        );
        expect(
          (await http.get(url('groups'), headers: headers)).statusCode,
          200,
        );
        final r = await http.post(
          url('messages/send'),
          headers: headers,
          body: utf8.encode(jsonEncode({'to': 'K80', 'text': '测试消息'})),
        );
        expect(r.statusCode, 202, reason: r.body);
        final job = jsonDecode(r.body)['task_id'];
        await waitUntil(() => b.messages.isNotEmpty);
        expect(b.messages.first['text'], '测试消息');
        expect(
          (await http.get(url('tasks/$job'), headers: headers)).statusCode,
          200,
        );
        expect(
          (await http.get(
            url('tasks/$job'),
            headers: {...headers, 'X-AI-Session-ID': 'window-2'},
          )).statusCode,
          404,
        );
        for (final t in ['file', 'image']) {
          final req = http.MultipartRequest('POST', url('${t}s/send'))
            ..headers.addAll(headers)
            ..fields['to'] = 'K80'
            ..files.add(
              http.MultipartFile.fromBytes(t, [1, 2, 3], filename: 'test.bin'),
            );
          final reply = await http.Response.fromStream(await req.send());
          expect(reply.statusCode, 202, reason: reply.body);
          await waitUntil(() => b.messages.any((m) => m['type'] == t));
          final file = await b.download(
            b.messages.firstWhere((m) => m['type'] == t),
            b.root,
          );
          expect(await file.readAsBytes(), [1, 2, 3]);
        }
        final shot = File('../web/phone.png').absolute;
        await a.enqueue(room, shot, name: '截图 test.PNG');
        await waitUntil(
          () => b.messages.any((m) => m['text'] == '截图 test.PNG'),
        );
        final image = b.messages.firstWhere((m) => m['text'] == '截图 test.PNG');
        expect(image['type'], 'file');
        final first = b.cached(image);
        expect(identical(first, b.cached(image)), isTrue);
        final cached = await first;
        expect(cached.path, endsWith('截图 test.PNG'));
        expect(await cached.readAsBytes(), await shot.readAsBytes());
        // A normal PNG with trailing padding exercises the exact 500 KB boundary.
        final large = File('${a.root.path}/large.png');
        final small = await shot.readAsBytes();
        for (final size in [500000, 500001]) {
          await large.writeAsBytes([
            ...small,
            ...List.filled(size - small.length, 0),
          ]);
          final name = 'image-$size.png';
          await a.enqueue(room, large, name: name);
          await waitUntil(() => b.messages.any((item) => item['text'] == name));
          final m = b.messages.firstWhere((item) => item['text'] == name);
          final loading = b.picture(m);
          expect(identical(loading, b.picture(m)), isTrue);
          final rendition = await loading;
          if (size == 500000) {
            expect(await rendition.length(), size);
          } else {
            expect(await rendition.length(), lessThanOrEqualTo(180000));
            expect((await rendition.readAsBytes()).take(2), [255, 216]);
            expect((await b.picture(m)).path, rendition.path);
            final original = await b.cached(m);
            expect(original.path, isNot(rendition.path));
            expect(await original.readAsBytes(), await large.readAsBytes());
          }
        }
        final result = await b.call('forward', {
          'rooms': [room],
          'messages': [image['id'], b.messages.first['id']],
          'key': uid.v4(),
        });
        expect(result['sent'], 2);
        await waitUntil(
          () => a.messages.where((m) => m['sender'] == b.me).length == 2,
        );
        final forwarded = a.messages.last;
        expect(forwarded['expires'], image['expires']);
        expect(
          await (await a.cached(forwarded)).readAsBytes(),
          await shot.readAsBytes(),
        );
      } finally {
        await api.stop();
        for (final h in [a, b]) {
          await h.channel?.close();
          h.reconnect?.cancel();
          h.delayed?.cancel();
          h.client.close();
        }
      }
    },
    timeout: const Timeout(Duration(minutes: 3)),
    skip: Platform.environment['HUB_INTEGRATION'] != '1',
  );
}
