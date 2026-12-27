import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as hash;
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:message_hub/hub.dart';
import 'package:message_hub/updater.dart';

void main() {
  test(
    'verify signed metadata before using the pinned download endpoint',
    () async {
      final alg = Ed25519(), bytes = utf8.encode("installer");
      final kp = await alg.newKeyPair();
      final pub = base64Encode((await kp.extractPublicKey()).bytes);
      final digest = hash.sha256.convert(bytes).toString();
      final doc = <String, dynamic>{
        'platform': 'android',
        'version': '0.2.1',
        'build': appBuild + 1,
        'sha256': digest,
        'notes': '可选更新',
        'size': bytes.length,
      };
      final payload = utf8.encode(
        [
          'MessageHub-v1',
          'android',
          '0.2.1',
          appBuild + 1,
          bytes.length,
          digest,
          '可选更新',
        ].join('\n'),
      );
      doc['signature'] = base64Encode(
        (await alg.sign(payload, keyPair: kp)).bytes,
      );
      final r = await Release.verified(doc, 'android', publicKey: pub);
      expect(r.newer, isTrue);
      expect(r.url.host, 'message.example.com');
      expect(r.url.path, '/downloads/android/${appBuild + 1}');
      await expectLater(
        Release.verified(doc, 'windows', publicKey: pub),
        throwsFormatException,
      );
      await expectLater(
        Release.verified({...doc, 'notes': '篡改'}, 'android', publicKey: pub),
        throwsFormatException,
      );
      await expectLater(
        Release.verified(doc, 'android'),
        throwsFormatException,
      );
      final dir = await Directory.systemTemp.createTemp('mh-test');
      try {
        final f = await File('${dir.path}/test.apk').writeAsBytes(bytes);
        expect(await r.matches(f), isTrue);
        await f.writeAsBytes(List.filled(bytes.length, 0));
        expect(await r.matches(f), isFalse);
      } finally {
        await dir.delete(recursive: true);
      }
    },
  );
  test(
    'downloaded APK passes native directory guard and FileProvider mapping',
    () {
      const release = Release('android', '0.4.3', 10, 1, '', '');
      final apk = release.destination(Directory.systemTemp);
      expect(apk.uri.pathSegments.last, 'MessageHub-10.apk');
      final folder = apk.parent.uri.pathSegments
          .where((s) => s.isNotEmpty)
          .last;
      const root = 'android/app/src/main';
      final activity = File(
        '$root/kotlin/net/messagehub/message_hub/MainActivity.kt',
      ).readAsStringSync();
      final guard = RegExp(
        r'file\.parentFile\s*==\s*File\(cacheDir,\s*"([^"]+)"\)\.canonicalFile',
      ).firstMatch(activity);
      expect(
        guard?.group(1),
        folder,
        reason:
            'Android must allow the exact cache folder that Flutter writes.',
      );
      final paths = File('$root/res/xml/update_paths.xml').readAsStringSync();
      expect(paths, contains('<cache-path name="updates" path="$folder/"'));
      expect(activity, contains('Intent.FLAG_GRANT_READ_URI_PERMISSION'));
    },
  );

  test('release version matches pubspec', () {
    expect(
      File('pubspec.yaml').readAsStringSync(),
      contains('version: $appVersion+$appBuild'),
    );
    expect(
      const Release('android', appVersion, appBuild, 1, '', '').newer,
      isFalse,
    );
  });
  testWidgets('later dismisses update without a download', (tester) async {
    final h = Hub();
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => showDialog<void>(
                context: context,
                builder: (_) => UpdateDialog(
                  const Release('android', '0.2.1', 3, 10000000, '', '可选更新'),
                  h,
                ),
              ),
              child: const Text('检查更新'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('检查更新'));
    await tester.pumpAndSettle();
    expect(find.text('下载更新'), findsOneWidget);
    await tester.tap(find.text('暂不更新'));
    await tester.pumpAndSettle();
    expect(find.byType(UpdateDialog), findsNothing);
  });
}
