// Opt-in verification of published manifests, both download routes and installed builds.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:message_hub/updater.dart';

void main() {
  test('public releases match the signed local files', () async {
    final client = http.Client();
    try {
      final local = jsonDecode(
        await File('../releases/packages.json').readAsString(),
      ) as List;
      for (final target in ['windows', 'android']) {
        final metadata = await client.get(
          Uri.https(updateHost, '/api/updates/$target'),
        );
        expect(metadata.statusCode, 200);
        final release = await Release.verified(
          jsonDecode(utf8.decode(metadata.bodyBytes)),
          target,
        );
        final expected = local.singleWhere((row) => row['platform'] == target);
        expect(release.build, expected['build']);
        expect(release.version, expected['version']);
        const updatedPlatform = String.fromEnvironment('RELEASE_PLATFORM');
        if (target == (updatedPlatform.isEmpty ? targetOS : updatedPlatform)) {
          expect(release.build, appBuild);
          expect(release.version, appVersion);
        }
        expect(release.newer, false);
        final name = target == 'windows'
            ? 'MessageHub-Setup.exe'
            : 'MessageHub.apk';
        final file = File('../releases/$name');
        expect(await release.matches(file), true);
        for (final address in [
          release.url,
          Uri.https(updateHost, '/downloads/$target'),
        ]) {
          final res = await client.get(
            address,
            headers: {'Range': 'bytes=0-255'},
          );
          expect(res.statusCode, 206);
          expect(res.headers['content-range'], 'bytes 0-255/${release.size}');
          expect(
            res.bodyBytes,
            await file.openRead(0, 256).expand((b) => b).toList(),
          );
        }
      }
    } finally {
      client.close();
    }
  }, skip: !const bool.fromEnvironment('LIVE_UPDATES'));
}
