import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:message_hub/main.dart';
import 'package:message_hub/hub.dart';
import 'package:message_hub/motion.dart';
import 'package:message_hub/ai_prompt.dart';

class Sample extends Hub {
  @override
  void save() {}
  Sample() {
    me = 'pc';
    deviceName = '公司电脑';
    ready = true;
    online = true;
    final names = ['公司电脑', '我的设备群', 'K80', '家里电脑', '小米18', 'vivo'];
    final ts = seconds();
    snapshot = {
      'rooms': [
        for (var i = 1; i < 6; i++)
          <String, dynamic>{
            'id': 'r$i',
            'title': names[i],
            'group': i == 1,
            'members': i == 1
                ? {me: 0, '2': 0, '3': 0, '4': 0}
                : {me: 0, '$i': 0},
            'invites': [],
          },
      ],
      'devices': <String, dynamic>{
        for (var i = 0; i < 6; i++)
          (i == 0 ? me : '$i'): <String, dynamic>{
            'name': names[i],
            'platform': i == 3 || i == 0 ? 'Windows' : 'Android',
            'online': i == 2 || i == 3,
          },
      },
    };
    void msg(
      String sender,
      String text,
      int ago, {
      String room = 'r1',
      bool file = false,
    }) {
      messages.add({
        'seq': messages.length + 1,
        'id': 'm${messages.length}',
        'room': room,
        'sender': sender,
        'text': text,
        'at': ts - ago,
        'type': file ? 'file' : 'text',
        'acks': ['2', '3', '4'],
        'audience': [me, '2', '3', '4'],
        if (file) ...{'file': 'demo', 'size': 2634750, 'expires': ts + 170000},
      });
    }

    msg('5', '上次传的照片还在吗？', 86000, room: 'r5');
    msg('4', '新版本安装成功', 4200, room: 'r4');
    msg('3', '文件已保存到下载目录', 2600, room: 'r3');
    msg('2', '收到，稍后在路上看。', 1880, room: 'r2');
    msg('2', '今天的方案整理好了吗？', 478);
    msg(me, '刚整理完，发到群里了。', 395);
    msg(me, '跨设备消息传输方案.pdf', 375, file: true);
    msg('3', '收到，电脑上可以打开。', 36);
    msg(me, '好，我再用手机看一下。', 21);
  }
}

class OfflineSample extends Sample {
  int retries = 0;

  @override
  Future<void> connect() async {
    retries++;
    online = true;
    notifyListeners();
  }
}

class MemberSample extends Sample {
  MemberSample() {
    room('r1')!['owner'] = '2';
    snapshot['rooms'].removeWhere((r) => r['id'] == 'r3' || r['id'] == 'r4');
    snapshot['relations'] = <Obj>[
      {
        'users': [me, '2'],
        'state': 'friend',
      },
      {
        'users': ['4', me],
        'state': 'pending',
        'group_title': '我的设备群',
      },
    ];
  }

  @override
  Future<Obj> action(String op, [Obj? data]) async {
    if (op == 'request') {
      expect(data, {'id': '3', 'via_group': 'r1'});
      snapshot['relations'].add(<String, dynamic>{
        'users': [me, '3'],
        'state': 'pending',
      });
    } else if (op == 'accept') {
      expect(data, {'id': '4'});
      snapshot['relations'][1]['state'] = 'friend';
    } else {
      expect(op, 'group_friend_requests');
      expect(data, {'id': 'r1', 'enabled': false});
      room('r1')!['allow_friend_requests'] = false;
    }
    notifyListeners();
    return {'ok': true};
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('Windows AI prompt copies instructions without credentials', (
    t,
  ) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(1160, 820);
    final h = Sample()..localToken = 'fake-secret-for-copy-test';
    final clipboard = <String>[];
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          clipboard.add(call.arguments['text']);
        }
        return null;
      },
    );
    addTearDown(
      () => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    await t.pumpWidget(HubApp(h));
    await t.pumpAndSettle();
    await t.tap(find.text('我').last);
    await t.pumpAndSettle();
    final prompt = find.widgetWithText(ListTile, '复制 AI 提示词');
    await t.ensureVisible(prompt);
    await t.pumpAndSettle();
    expect(t.widget<ListTile>(prompt).enabled, isFalse);
    h.api = LocalApi(h);
    h.sharingChanged();
    await t.pumpAndSettle();
    await t.ensureVisible(prompt);
    await t.pumpAndSettle();
    expect(t.widget<ListTile>(prompt).enabled, isTrue);
    expect(find.textContaining('先点下方会话设置收件名'), findsOneWidget);
    await t.tap(prompt);
    await t.pumpAndSettle();
    expect(clipboard, [messageHubPrompt]);
    for (final s in [
      '127.0.0.1:28761/v1',
      'MESSAGE_HUB_TOKEN',
      'X-AI-Tool',
      'X-AI-Session-ID',
      '/friends',
      '/groups',
      '/messages/send',
      '/files/send',
      '/images/send',
      '/tasks/{task_id}',
      '/connections',
    ]) {
      expect(clipboard.single, contains(s));
    }
    expect(clipboard.single, isNot(contains(h.localToken)));
    expect(find.textContaining('提示词已复制'), findsOneWidget);
    await t.pump(const Duration(seconds: 5));
    await t.pumpAndSettle();
    final token = find.widgetWithText(ListTile, '复制访问令牌');
    await t.ensureVisible(token);
    await t.pumpAndSettle();
    await t.tap(token);
    await t.pumpAndSettle();
    expect(clipboard, [messageHubPrompt, h.localToken]);
  }, skip: !Platform.isWindows);
  testWidgets('a tap jumps, a drag follows the finger, back restores context', (
    t,
  ) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(392, 820);
    await t.pumpWidget(HubApp(Sample()));
    await t.pumpAndSettle();
    Finder panel(int index) => find.byKey(ValueKey('panel-$index'));
    await t.tap(find.text('我').last);
    await t.pump();
    expect(panel(3), findsOneWidget);
    expect(panel(1), findsNothing);
    expect(panel(2), findsNothing);
    await t.tap(find.text('消息').last);
    await t.pumpAndSettle();
    final drag = await t.startGesture(const Offset(340, 552));
    await drag.moveBy(const Offset(-40, 0));
    await drag.moveBy(const Offset(-110, 0));
    await t.pump();
    expect(t.getTopLeft(panel(0)).dx, lessThan(-70));
    expect(t.getTopRight(panel(0)).dx, closeTo(t.getTopLeft(panel(1)).dx, .1));
    await drag.moveBy(const Offset(-150, 0));
    await drag.up();
    await t.pumpAndSettle();
    expect(
      t.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
      1,
    );
    await t.enterText(find.byType(TextField).first, 'K80');
    await t.pumpAndSettle();
    await t.tap(find.widgetWithText(InkWell, 'K80').last);
    await t.pump();
    expect(panel(1), findsNothing);
    expect(find.byType(BackButton), findsOneWidget);
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField), '保留草稿');
    await t.tap(find.byType(BackButton));
    await t.pumpAndSettle();
    expect(
      t.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
      1,
    );
    expect(
      t.widget<TextField>(find.byType(TextField).first).controller!.text,
      'K80',
    );
    await t.tap(find.text('消息').last);
    await t.pumpAndSettle();
    expect(
      t.widget<TextField>(find.byType(TextField).first).controller!.text,
      isEmpty,
    );
    await t.tap(find.text('K80').first);
    await t.pumpAndSettle();
    expect(find.text('保留草稿'), findsOneWidget);
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    expect(panel(0), findsOneWidget);
    expect(t.takeException(), isNull);
  });
  testWidgets(
    'no outgoing chat on rapid desktop changes, reduced motion is instant',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1160, 820);
      await t.pumpWidget(HubApp(Sample()));
      await t.pumpAndSettle();
      for (final label in ['K80', '家里电脑', '我的设备群', 'vivo']) {
        await t.tap(find.text(label).first);
        await t.pump(const Duration(milliseconds: 30));
        expect(find.byType(SurfaceEntrance), findsOneWidget);
        expect(find.byTooltip('会话详情'), findsOneWidget);
      }
      await t.pumpAndSettle();
      await t.pumpWidget(
        const MediaQuery(
          data: MediaQueryData(disableAnimations: true),
          child: SurfaceEntrance(child: SizedBox()),
        ),
      );
      expect(find.byType(Transform), findsNothing);
      expect(t.takeException(), isNull);
    },
  );
  for (final owner in [false, true]) {
    testWidgets('group details and friend request, owner=$owner', (t) async {
      final h = MemberSample();
      if (owner) h.room('r1')!['owner'] = h.me;
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = Size(owner ? 1160 : 360, 800);
      await t.pumpWidget(HubApp(h));
      await t.pumpAndSettle();
      Future<void> press(Finder target) async {
        await t.tap(target);
        await t.pumpAndSettle();
      }

      await press(find.text('我的设备群').first);
      await press(find.byTooltip('会话详情'));
      expect(find.text('加好友'), findsOneWidget);
      expect(find.text('接受申请'), findsOneWidget);
      if (owner) {
        await press(find.text('允许群成员互加好友'));
        expect(find.text('加好友'), findsNothing);
        expect(find.text('接受申请'), findsOneWidget);
      } else {
        expect(find.text('允许群成员互加好友'), findsNothing);
        await press(find.text('加好友'));
        await press(find.text('发送申请'));
        expect(find.textContaining('等待验证'), findsOneWidget);
        await press(find.text('接受申请'));
        await press(find.widgetWithText(FilledButton, '接受'));
        expect(find.textContaining('已是好友'), findsNWidgets(2));
      }
      await press(find.text('关闭'));
      expect(t.takeException(), isNull);
    });
  }
  testWidgets(
    'inline retry, top-aligned short messages and lazy long history',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(360, 800);
      final h = OfflineSample()..online = false;
      await t.pumpWidget(HubApp(h));
      await t.pumpAndSettle();
      final retry = find.byIcon(Icons.wifi_off_rounded);
      expect(retry, findsOneWidget);
      expect(find.text('重试'), findsNothing);
      final inboxPoint = t.getTopLeft(find.text('K80'));
      await t.tap(retry);
      await t.pumpAndSettle();
      expect(h.retries, 1);
      expect(retry, findsNothing);
      expect(t.getTopLeft(find.text('K80')), inboxPoint);
      await t.tap(find.text('K80'));
      await t.pumpAndSettle();
      final first = find.text('收到，稍后在路上看。');
      final point = t.getTopLeft(first);
      expect(point.dy, lessThan(145));
      h.online = false;
      h.sharingChanged();
      await t.pumpAndSettle();
      expect(find.text('在线'), findsNothing);
      expect(t.getTopLeft(first), point);
      await t.tap(retry);
      await t.pumpAndSettle();
      expect(h.retries, 2);
      expect(t.getTopLeft(first), point);
      final message = h.last('r2')!;
      for (var i = 1; i <= 300; i++) {
        h.messages.add({
          ...message,
          'text': '测试消息$i',
          'seq': 100 + i,
          'id': 'batch$i',
        });
      }
      h.cursor = 400;
      h.sharingChanged();
      await t.pumpAndSettle();
      final latest = find.text('测试消息300');
      expect(latest.hitTestable(), findsOneWidget);
      expect(first, findsNothing);
      expect(find.textContaining('测试消息').evaluate().length, lessThan(45));
      addTearDown(t.view.resetViewInsets);
      t.view.viewInsets = const FakeViewPadding(bottom: 300);
      await t.pumpAndSettle();
      expect(t.getBottomLeft(latest).dy, lessThan(500));
      expect(latest.hitTestable(), findsOneWidget);
      await t.drag(latest, const Offset(0, 320));
      await t.pumpAndSettle();
      expect(latest.hitTestable(), findsNothing);
    },
  );

  testWidgets('desktop and compact navigation', (t) async {
    final path = Platform.environment['HUB_SHOTS'];
    if (path != null) {
      await t.runAsync(() async {
        final data = await File('C:/Windows/Fonts/msyh.ttc').readAsBytes();
        await (FontLoader(
          'Microsoft YaHei UI',
        )..addFont(Future.value(ByteData.sublistView(data)))).load();
        final icons = await File(
          '${Platform.environment["FLUTTER_ROOT"]}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
        ).readAsBytes();
        await (FontLoader(
          'MaterialIcons',
        )..addFont(Future.value(ByteData.sublistView(icons)))).load();
      });
    }
    final key = GlobalKey();
    Future<void> capture(String name) async {
      if (path == null) return;
      await t.runAsync(() async {
        final img =
            await (key.currentContext!.findRenderObject()
                    as RenderRepaintBoundary)
                .toImage();
        final buf = await img.toByteData(format: ui.ImageByteFormat.png);
        await File('$path/$name.png').writeAsBytes(buf!.buffer.asUint8List());
        img.dispose();
      });
    }

    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(1160, 820);
    final h = Sample();
    await t.pumpWidget(RepaintBoundary(key: key, child: HubApp(h)));
    await t.pumpAndSettle();
    await t.tap(find.text('我的设备群').first);
    await t.pumpAndSettle();
    expect(find.text('跨设备消息传输方案.pdf'), findsOneWidget);
    await capture('desktop');
    t.view.physicalSize = const Size(392, 820);
    await t.pumpAndSettle();
    await capture('phone');
    await t.tap(find.byType(BackButton));
    await t.pumpAndSettle();
    await capture('inbox');
    h.online = false;
    h.sharingChanged();
    await t.pumpAndSettle();
    await capture('offline');
    await t.tap(find.text('家里电脑'));
    await t.pumpAndSettle();
    await capture('offline-chat');
    h.online = true;
    h.sharingChanged();
    await t.pumpAndSettle();
    await capture('short-chat');
    await t.tap(find.byType(BackButton));
    await t.pumpAndSettle();
    if (path != null) {
      final drag = await t.startGesture(const Offset(365, 554));
      await drag.moveBy(const Offset(-36, 0));
      await drag.moveBy(const Offset(-120, 0));
      await t.pump();
      await capture('swipe');
      await drag.up();
      await t.pumpAndSettle();
    }
    await t.tap(find.text('文件').last);
    await t.pumpAndSettle();
    expect(find.text('跨设备消息传输方案.pdf'), findsOneWidget);
    await t.tap(find.text('我').last);
    await t.pumpAndSettle();
    expect(find.text('我的 UUID'), findsOneWidget);
    if (!Platform.isWindows) return;
    h.me = '98b32e77-74be-4570-a369-2f080afde507';
    for (final room in h.rooms) {
      final members = room['members'] as Map;
      members[h.me] = members.remove('pc');
    }
    h.api = LocalApi(h);
    h.aliases = {'r2': 'K80', 'r1': '设备群'};
    final storage = h.desktopStorage = DesktopStorage(
      install: Directory(r'D:\Programs\Message Hub'),
      support: Directory.systemTemp,
      device: h.me,
    );
    storage.active = storage.preferred;
    t.view.physicalSize = const Size(1536, 790);
    await t.pumpAndSettle();
    expect(t.getTopLeft(find.text('我的 UUID')).dx, lessThan(200));
    expect(t.getTopLeft(find.text('本机 API')).dx, greaterThan(768));
    expect(find.text('存储目录').hitTestable(), findsOneWidget);
    expect(find.text('复制 AI 提示词').hitTestable(), findsOneWidget);
    await capture('account-wide');
    t.view.physicalSize = const Size(900, 660);
    storage.active = Directory(
      r'D:\Documents\个人资料\聊天记录\电脑和手机上的消息与附件\Message Hub\存储目录',
    );
    h.aliases['r1'] = '一个名字很长很长的家庭设备共享群聊';
    h.sharingChanged();
    await t.pumpAndSettle();
    expect(find.text('通用设置'), findsOneWidget);
    await capture('account-small');
    expect(find.byTooltip(h.aliases['r1']), findsOneWidget);
    final anchor = t.getTopLeft(find.text('存储目录'));
    await t.drag(find.text('允许发送的会话'), const Offset(0, -180));
    await t.pumpAndSettle();
    expect(t.getTopLeft(find.text('存储目录')), anchor);
    expect(find.text('vivo').hitTestable(), findsOneWidget);
    t.view.physicalSize = const Size(818, 690);
    await t.pumpAndSettle();
    expect(find.text('通用设置'), findsNothing);
    expect(find.text('存储目录').hitTestable(), findsOneWidget);
    await capture('account-compact');
    expect(t.takeException(), isNull);
  });
}
