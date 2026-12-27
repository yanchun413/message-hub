import 'dart:io';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:message_hub/hub.dart';
import 'package:cryptography/cryptography.dart';
import 'package:http/http.dart' as http;

import 'relay_test.dart' show startTestApi, waitUntil;

class MockPhone extends Hub {
  @override
  String get platformName => 'Android';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // Use real loopback sockets with the mocked Android channel.
  HttpOverrides.global = null;
  test(
    'phone grant, status, directory, chat transfer and revocation',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      Future<Hub> join(Hub h, String name) async {
        h
          ..base = 'http://127.0.0.1:28762'
          ..me = uid.v4()
          ..deviceName = name
          ..ready = true;
        h.root = await Directory.systemTemp.createTemp('sharing-it-');
        h.kp = await Ed25519().newKeyPair();
        await h.connect();
        expect(h.online, isTrue);
        return h;
      }

      final a = await join(Hub(), 'Windows'),
          b = await join(MockPhone(), 'Android');
      final item = uid.v4();
      final file = await File('${b.root.path}/sample.txt')
          .writeAsString('Hello');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(Sharing.bridge, (call) async {
            switch (call.method) {
              case 'status':
                return {'battery_percent': 82, 'model': 'Test phone'};
              case 'list':
                return {
                  'items': [
                    {
                      'name': 'sample.txt',
                      'item': item,
                      'size': 5,
                      'folder': false,
                    },
                  ],
                };
              case 'copy':
                if (call.arguments['item'] != item ||
                    call.arguments['tree'] != 'test-saf') {
                  throw Exception();
                }
                return {'name': 'sample.txt', 'path': file.path};
              case 'release':
                return true;
              default:
                throw UnsupportedError(call.method);
            }
          });
      final api = LocalApi(a);
      try {
        await a.action('request', {'id': b.me});
        await waitUntil(() => b.pending.isNotEmpty);
        await b.action('accept', {'id': a.me});
        await waitUntil(() => a.rooms.isNotEmpty);
        a.aliases[a.rooms.first['id']] = 'K80';
        a.localToken = uid.v4();
        final port = await startTestApi(api);
        final headers = {
          'Authorization': 'Bearer ${a.localToken}',
          'X-AI-Tool': 'codex',
          'X-AI-Session-ID': 'test-window',
        };
        Uri url(String path) =>
            Uri.parse('http://127.0.0.1:$port/v1/connections$path');
        Future<Obj> post(String path, [Obj? payload]) async {
          final r = await http.post(
            url(path),
            headers: headers,
            body: utf8.encode(jsonEncode(payload ?? {})),
          );
          expect(
            r.statusCode,
            inInclusiveRange(200, 202),
            reason: '$path ${r.body}',
          );
          return jsonDecode(utf8.decode(r.bodyBytes));
        }

        final id = (await post('', {'to': 'K80'}))['connection_id'];
        await waitUntil(() => b.sharing.loaded && b.sharing.find(id) != null);
        await b.sharing.allow(id, {'tree': 'test-saf', 'name': 'Example'});
        final pin = {'verification_code': b.sharing.code(id)};
        final link = await post('/$id/connect', pin);
        expect(link['state'], 'connected');
        expect(
          (await http.get(
            url('/$id'),
            headers: {...headers, 'X-AI-Session-ID': 'other'},
          )).statusCode,
          404,
        );
        Future<Obj> task(String op, [Obj? data]) async {
          final k = (await post('/$id/$op', data))['task_id'];
          for (var i = 0; i < 80; i++) {
            final r = await http.get(url('/$id/tasks/$k'), headers: headers);
            expect(r.statusCode, 200, reason: r.body);
            final obj = jsonDecode(utf8.decode(r.bodyBytes));
            if (obj['status'] == 'complete') return obj;
            if (obj['status'] == 'failed') fail(r.body);
            await Future<void>.delayed(const Duration(milliseconds: 150));
          }
          fail('timeout $op');
        }

        expect((await task('status'))['result']['battery_percent'], 82);
        final f = (await task('files'))['result']['items'][0];
        expect(f['name'], 'sample.txt');
        final t = await task('download', {'item': f['item']});
        final path = url('/$id/tasks/${t['task_id']}/file');
        expect((await http.get(path, headers: headers)).body, 'Hello');
        expect(
          (await http.get(
            path,
            headers: {...headers, 'Range': 'bytes=2-'},
          )).body,
          'llo',
        );
        await waitUntil(() => a.messages.any((m) => m['type'] == 'file'));
        await post('/$id/disconnect');
        expect((await post('/$id/connect', pin))['expires'], link['expires']);
        await b.sharing.close(id, true);
        expect((await http.get(url('/$id'), headers: headers)).statusCode, 404);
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
    timeout: const Timeout(Duration(minutes: 2)),
    skip: Platform.environment['HUB_INTEGRATION'] != '1',
  );
}
