import 'dart:convert';
import 'dart:io';
import 'dart:ui' show Size;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:message_hub/main.dart';
import 'package:message_hub/hub.dart';
import 'package:path/path.dart' as p;

import 'layout_test.dart' show Sample;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory sandbox, support, install, selected;
  Future<Hub> launch() async {
    final h = Hub()..me = 'pc';
    await h.loadProfile(support, install: install);
    return h..ready = true;
  }

  setUp(() {
    sandbox = Directory.systemTemp.createTempSync('mh-storage-');
    support = Directory(p.join(sandbox.path, 'support'));
    install = Directory(p.join(sandbox.path, 'Message Hub'));
    selected = Directory(p.join(sandbox.path, '用户选择的目录'));
  });
  tearDown(() {
    if (p.equals(sandbox.parent.path, Directory.systemTemp.path) &&
        p.basename(sandbox.path).startsWith('mh-storage-')) {
      sandbox.deleteSync(recursive: true);
    }
  });

  test('upgrade legacy profile, switch, restart and restore with history and original downloads intact', () async {
    final old = Hub()
      ..me = 'pc'
      ..root = Directory(p.join(support.path, 'pc'))
      ..ready = true;
    old.root.createSync(recursive: true);
    old.aliases = {'k': 'K80'};
    old.messages.add({'text': '原来的消息'});
    old.save();
    final h = await launch();
    final s = h.desktopStorage!;
    expect(h.storageLabel, p.join(install.path, 'MessageHubData'));
    expect(h.messages.single['text'], '原来的消息');
    expect(File(p.join(old.root.path, 'state.json')).existsSync(), isTrue);
    final attachment = File(p.join(s.downloads(s.active!).path, '已下载.txt'))
      ..writeAsStringSync('保留');
    h.messages.add({'text': '切换前'});
    h.changeStorage(selected);
    expect(h.root.path, s.profile(selected).path);
    expect(s.downloads(selected).existsSync(), isTrue);
    expect(h.me, 'pc');
    expect(h.aliases['k'], 'K80');
    h.messages.add({'text': '切换后'});
    h.save();
    final next = await launch();
    expect(next.storageLabel, selected.path);
    expect(next.messages.length, 3);
    expect(next.aliases['k'], 'K80');
    next.changeStorage(null);
    final restored = await launch();
    expect(restored.storageLabel, s.preferred.path);
    expect(restored.messages.last['text'], '切换后');
    expect(attachment.readAsStringSync(), '保留');
    expect(
      jsonDecode(s.state(selected).readAsStringSync())['messages'].length,
      3,
    );
  }, skip: !Platform.isWindows);

  test('unwritable installation uses support, invalid or occupied destination keeps active profile', () async {
    File(install.path).writeAsStringSync('blocked');
    final h = await launch();
    final s = h.desktopStorage!;
    expect(h.storageLabel, s.fallback.path);
    expect(() => h.changeStorage(install), throwsA(isA<FileSystemException>()));
    expect(() => h.changeStorage(h.root), throwsException);
    s.profile(selected).createSync(recursive: true);
    s.state(selected).writeAsStringSync('existing');
    expect(() => h.changeStorage(selected), throwsException);
    expect(s.state(selected).readAsStringSync(), 'existing');
    expect((await launch()).storageLabel, s.fallback.path);
  }, skip: !Platform.isWindows);

  test(
    'missing selected drive cannot be silently replaced by a blank history',
    () async {
      final h = await launch();
      h.changeStorage(selected);
      final away = selected.renameSync(p.join(sandbox.path, 'offline'));
      await expectLater(launch(), throwsA(isA<FileSystemException>()));
      expect(selected.existsSync(), isFalse);
      away.renameSync(selected.path);
      expect((await launch()).storageLabel, selected.path);
    },
    skip: !Platform.isWindows,
  );

  test('folder picker cancellation preserves the Android selection, reset clears it', () async {
    final h = Hub()..me = 'phone';
    final bus =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var picks = 0;
    bus.setMockMethodCallHandler(Hub.filesBridge, (call) async {
      expect(call.arguments['device'], 'phone');
      if (call.method == 'resetFolder') return null;
      expect(call.method, 'pickFolder');
      return picks++ == 0 ? '内部存储 / 资料' : null;
    });
    addTearDown(() => bus.setMockMethodCallHandler(Hub.filesBridge, null));
    await h.setAndroidFolder();
    await h.setAndroidFolder();
    expect(h.androidFolder, '内部存储 / 资料');
    await h.setAndroidFolder(reset: true);
    expect(h.androidFolder, isNull);
  });

  testWidgets('settings exposes active directory, browse, choose and reset', (
    t,
  ) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(1160, 820);
    final h = Sample();
    final s = h.desktopStorage = DesktopStorage(
      install: install,
      support: support,
      device: h.me,
    );
    s.commit(selected, '{}');
    h.root = s.profile(selected);
    await t.pumpWidget(HubApp(h));
    await t.pumpAndSettle();
    await t.tap(find.text('我').last);
    await t.pumpAndSettle();
    await t.tap(find.text('存储目录'));
    await t.pumpAndSettle();
    expect(find.text('打开下载目录'), findsOneWidget);
    expect(find.text('选择目录'), findsOneWidget);
    expect(find.text(selected.path), findsWidgets);
    await t.tap(find.text('恢复默认'));
    await t.pumpAndSettle();
    expect(h.storageLabel, s.preferred.path);
    expect(t.takeException(), isNull);
  }, skip: !Platform.isWindows);
}
