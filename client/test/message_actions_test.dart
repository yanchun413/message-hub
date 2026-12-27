import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:message_hub/main.dart';
import 'package:message_hub/hub.dart';

import 'layout_test.dart' show Sample;

Finder attachmentImage() => find.descendant(
  of: find.byType(FutureBuilder<File>),
  matching: find.byType(Image),
);

class Inbox extends Sample {
  Obj? sent;
  Inbox() {
    messages.add({
      'seq': 99,
      'id': 'shot',
      'room': 'r2',
      'sender': '2',
      'at': seconds(),
      'type': 'file',
      'text': 'Screenshot_2026.PNG',
      'file': 'sample',
      'size': 32718,
      'expires': seconds() + 1200,
      'acks': [me],
      'audience': [me, '2'],
    });
  }
  @override
  Future<File> cached(Obj m) async => File('../web/phone.png').absolute;
  @override
  Future<Obj> call(String path, [Obj? body, List<int>? binary]) async {
    expect(path, 'forward');
    sent = body;
    return {'sent': 4, 'pending': []};
  }

  @override
  Future<void> sync() async {}
}

class LargeInbox extends Inbox {
  int originals = 0;
  bool previewUnavailable = false;
  LargeInbox() {
    messages.last['size'] = 54000000;
  }
  @override
  Future<File> picture(Obj m) async {
    if (previewUnavailable) throw Exception('offline');
    return File('../web/phone.png').absolute;
  }

  @override
  Future<File> cached(Obj m) async {
    originals++;
    return File('../web/desktop.png').absolute;
  }
}

void main() {
  testWidgets('54 MB image requests the original only on explicit tap', (
    t,
  ) async {
    final h = LargeInbox();
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(360, 780);
    await t.pumpWidget(HubApp(h));
    await t.pumpAndSettle();
    await t.tap(find.text('K80'));
    await t.pumpAndSettle();
    final image = attachmentImage();
    final drag = await t.startGesture(t.getCenter(image));
    await drag.moveBy(const Offset(0, 45));
    await t.pump(const Duration(milliseconds: 350));
    await drag.up();
    await t.pumpAndSettle();
    expect(find.text('多选'), findsNothing);
    final hold = await t.startGesture(t.getCenter(image));
    await t.pump(const Duration(milliseconds: 240));
    expect(find.text('多选'), findsNothing);
    await t.pump(const Duration(milliseconds: 40));
    await t.pump();
    expect(find.text('多选'), findsOneWidget);
    await hold.up();
    await t.pumpAndSettle();
    await t.binding.handlePopRoute();
    await t.pumpAndSettle();
    await t.tap(image);
    await t.pumpAndSettle();
    expect(h.originals, 0);
    await t.tap(find.text('查看原图 54.0 MB'));
    await t.pumpAndSettle();
    expect(h.originals, 1);
    expect(find.text('原图  54.0 MB'), findsOneWidget);
    expect(t.takeException(), isNull);
  });
  testWidgets('preview errors must never trigger full downloads', (t) async {
    final h = LargeInbox()..previewUnavailable = true;
    await t.pumpWidget(HubApp(h));
    await t.pumpAndSettle();
    await t.tap(find.text('K80').first);
    await t.pumpAndSettle();
    await t.tap(find.text('点击重新预览'));
    await t.pumpAndSettle();
    expect(find.text('查看原图 54.0 MB'), findsOneWidget);
    expect(h.originals, 0);
  });
  testWidgets(
    'preview legacy screenshots, right click, select and forward in chronological order',
    (t) async {
      final h = Inbox();
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1160, 820);
      await t.pumpWidget(HubApp(h));
      await t.pumpAndSettle();
      Future<void> tap(Finder f) async {
        await t.tap(f);
        await t.pumpAndSettle();
      }

      await tap(find.text('K80').first);
      expect(attachmentImage(), findsOneWidget);
      await tap(attachmentImage());
      expect(find.byType(InteractiveViewer), findsOneWidget);
      await tap(find.byTooltip('关闭预览'));
      await t.tap(
        attachmentImage(),
        buttons: kSecondaryMouseButton,
        kind: PointerDeviceKind.mouse,
      );
      await t.pumpAndSettle();
      expect(find.text('复制'), findsOneWidget);
      await tap(find.text('多选'));
      expect(find.text('已选 1 条'), findsOneWidget);
      await tap(find.byType(Checkbox).last);
      expect(find.text('已选 2 条'), findsOneWidget);
      await tap(find.text('转发'));
      final targets = find.byType(CheckboxListTile);
      await tap(targets.first);
      await tap(targets.at(2));
      await tap(find.text('发送给 2 个会话'));
      expect(h.sent?['messages'], ['m3', 'shot']);
      expect(h.sent?['rooms'], ['r1', 'r3']);
      expect(find.text('已转发 4 条'), findsOneWidget);
      expect(t.takeException(), isNull);
    },
  );
  testWidgets(
    'compact long press, cancel selection, copy attachment through native channel',
    (t) async {
      final h = Inbox();
      h.messages.last['text'] = 'report.zip';
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(360, 780);
      final copied = <String>[];
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('net.messagehub/files'),
        (call) async {
          expect(call.method, 'copy');
          copied.add(call.arguments['path']);
          return null;
        },
      );
      await t.pumpWidget(HubApp(h));
      await t.pumpAndSettle();
      await t.tap(find.text('K80').first);
      await t.pumpAndSettle();
      await t.longPress(find.text('report.zip').last);
      await t.pumpAndSettle();
      await t.tap(find.text('复制'));
      await t.pumpAndSettle();
      expect(copied.single, endsWith('phone.png'));
      await t.tap(find.byTooltip('多选消息'));
      await t.pumpAndSettle();
      // In selection mode the row handles taps instead of the attachment.
      await t.tapAt(t.getCenter(find.text('report.zip').last));
      await t.pumpAndSettle();
      expect(find.text('已选 1 条'), findsOneWidget);
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      expect(find.byTooltip('多选消息'), findsOneWidget);
      expect(t.takeException(), isNull);
    },
  );
}
