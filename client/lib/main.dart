import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter/gestures.dart';
import 'package:file_picker/file_picker.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart' as p;
import 'package:window_manager/window_manager.dart';
import 'package:tray_manager/tray_manager.dart';

import 'hub.dart';
import 'ai_prompt.dart';
import 'updater.dart';
import 'connections.dart';
import 'motion.dart';
part 'message_actions.dart';
part 'picture_viewer.dart';

const ink = Color(0xff142c40),
    muted = Color(0xff577086),
    blue = Color(0xff026da9),
    sky = Color(0xff38bdf8),
    wash = Color(0xfff3f7fa),
    line = Color(0xffe1eaf0),
    pale = Color(0xffdff3ff);
const names = ['消息', '通讯录', '文件', '我'];
const navIcons = [
  Icons.chat_bubble_outline_rounded,
  Icons.people_outline_rounded,
  Icons.folder_open_rounded,
  Icons.person_outline_rounded,
];
const activeIcons = [
  Icons.chat_bubble_rounded,
  Icons.people_rounded,
  Icons.folder_rounded,
  Icons.person_rounded,
];
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (Platform.isWindows) {
    await windowManager.ensureInitialized();
    await windowManager.setMinimumSize(const Size(820, 570));
    await windowManager.setTitle('Message Hub');
  }
  final h = Hub();
  runApp(HubApp(h));
  await h.init();
}

class HubApp extends StatelessWidget {
  final Hub h;
  const HubApp(this.h, {super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Message Hub',
    debugShowCheckedModeBanner: false,
    theme: ThemeData(
      useMaterial3: true,
      scaffoldBackgroundColor: Colors.white,
      colorScheme: ColorScheme.fromSeed(
        seedColor: sky,
        primary: blue,
        surface: Colors.white,
        onSurface: ink,
      ),
      fontFamily: Platform.isWindows ? 'Microsoft YaHei UI' : null,
      dividerColor: line,
      dividerTheme: const DividerThemeData(color: line, thickness: 1, space: 1),
      dialogTheme: const DialogThemeData(
        backgroundColor: Colors.white,
        surfaceTintColor: Colors.transparent,
      ),
      snackBarTheme: const SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        backgroundColor: ink,
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          minimumSize: const Size(72, 44),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(11),
          ),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: wash,
        hintStyle: const TextStyle(color: muted, fontSize: 14),
        border: OutlineInputBorder(
          borderSide: BorderSide.none,
          borderRadius: BorderRadius.circular(11),
        ),
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 14,
          vertical: 12,
        ),
      ),
    ),
    home: Home(h),
  );
}

class Mark extends StatelessWidget {
  final double size;
  const Mark({this.size = 42, super.key});
  @override
  Widget build(BuildContext context) => Image.asset(
    'assets/mark.png',
    width: size,
    height: size,
    filterQuality: FilterQuality.high,
    excludeFromSemantics: true,
  );
}

class DeviceAvatar extends StatelessWidget {
  final String label;
  final bool group;
  final double size;
  final String platform;
  final bool? online;
  const DeviceAvatar(
    this.label, {
    super.key,
    this.group = false,
    this.size = 44,
    this.platform = '',
    this.online,
  });
  @override
  Widget build(BuildContext context) {
    const colors = [
      Color(0xff006aa4),
      Color(0xff037c71),
      Color(0xff7553b9),
      Color(0xffa4562a),
      Color(0xff3964b6),
    ];
    final color = group
        ? blue
        : colors[label.runes.fold<int>(0, (a, b) => a + b) % colors.length];
    final pc = platform == 'Windows' || label.contains('电脑');
    return Stack(
      clipBehavior: Clip.none,
      children: [
        Container(
          width: size,
          height: size,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: color.withValues(alpha: .115),
            borderRadius: BorderRadius.circular(size * .32),
          ),
          child: Icon(
            group
                ? Icons.groups_rounded
                : pc
                ? Icons.desktop_windows_rounded
                : Icons.phone_android_rounded,
            size: size * .56,
            color: color,
          ),
        ),
        if (online == true)
          Positioned(
            right: -1,
            bottom: -1,
            child: Container(
              width: 13,
              height: 13,
              decoration: BoxDecoration(
                color: const Color(0xff16a77a),
                shape: BoxShape.circle,
                border: Border.all(color: Colors.white, width: 2),
              ),
            ),
          ),
      ],
    );
  }
}

class Home extends StatefulWidget {
  final Hub h;
  const Home(this.h, {super.key});
  @override
  State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home>
    with WindowListener, TrayListener, WidgetsBindingObserver {
  Hub get h => widget.h;
  int tab = 0;
  String? current;
  bool wide = false, dragging = false, sending = false;
  final input = TextEditingController();
  final filters = List.generate(3, (_) => TextEditingController());
  final scroll = ScrollController();
  final focus = FocusNode();
  int previous = -1;
  final drafts = <String, String>{};
  final selectedMessages = <String>{};
  bool selecting = false;
  void selectMessage([Obj? item]) {
    setState(() {
      if (item == null) {
        selecting = false;
        selectedMessages.clear();
      } else {
        selecting = true;
        final id = item['id'] as String;
        if (!selectedMessages.add(id)) selectedMessages.remove(id);
      }
    });
  }

  final latest = <String, Obj>{};
  final unread = <String, int>{};

  // Summarize once per snapshot rather than scanning history for each tile,
  // sort comparison and navigation badge while switching tabs.
  void indexConversations() {
    latest.clear();
    unread.clear();
    for (final message in h.messages) {
      final room = message['room'] as String;
      latest[room] = message;
      if (message['sender'] != h.me && message['seq'] > (h.reads[room] ?? 0)) {
        unread[room] = (unread[room] ?? 0) + 1;
      }
    }
  }

  @override
  void initState() {
    super.initState();
    indexConversations();
    h.addListener(refresh);
    WidgetsBinding.instance.addObserver(this);
    if (!const bool.fromEnvironment('PREVIEW')) checkOnOpen();
    if (Platform.isWindows && !const bool.fromEnvironment('PREVIEW')) tray();
  }

  Future<void> tray() async {
    try {
      windowManager.addListener(this);
      trayManager.addListener(this);
      await trayManager.setIcon('windows/runner/resources/app_icon.ico');
      await trayManager.setToolTip('Message Hub');
      await trayManager.setContextMenu(
        Menu(
          items: [
            MenuItem(key: 'show', label: '打开 Message Hub'),
            MenuItem(key: 'quit', label: '退出'),
          ],
        ),
      );
      await windowManager.setPreventClose(true);
    } catch (_) {}
  }

  @override
  void onWindowClose() {
    windowManager.hide();
  }

  @override
  void onTrayIconMouseDown() {
    windowManager.show();
    windowManager.focus();
  }

  @override
  void onTrayIconRightMouseDown() {
    trayManager.popUpContextMenu();
  }

  @override
  void onTrayMenuItemClick(MenuItem i) {
    if (i.key == 'quit') {
      windowManager.destroy();
    } else {
      onTrayIconMouseDown();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    h.sharing.foreground = state == AppLifecycleState.resumed;
    if (state == AppLifecycleState.resumed) {
      h.online ? h.sync() : h.connect();
    }
  }

  @override
  void dispose() {
    h.removeListener(refresh);
    WidgetsBinding.instance.removeObserver(this);
    input.dispose();
    for (final filter in filters) {
      filter.dispose();
    }
    scroll.dispose();
    focus.dispose();
    if (Platform.isWindows) {
      trayManager.removeListener(this);
      windowManager.removeListener(this);
    }
    super.dispose();
  }

  void refresh() {
    if (!mounted) return;
    final changed = h.cursor != previous;
    previous = h.cursor;
    setState(() {
      if (h.room(current) == null) {
        current = null;
        selecting = false;
        selectedMessages.clear();
      }
    });
    if (changed && current != null && tab < 2) {
      h.reads[current!] = h.last(current!)?['seq'] ?? 0;
      if (!scroll.hasClients || scroll.offset < 140) bottom();
    }
    indexConversations();
  }

  void bottom() => WidgetsBinding.instance.addPostFrameCallback((_) {
    if (scroll.hasClients) scroll.jumpTo(0);
  });
  void toast(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> guard(Future<void> Function() fn) async {
    try {
      await fn();
    } catch (e) {
      toast(e.toString().replaceFirst('Exception: ', ''));
    }
  }

  Future<void> copy(String s, {String feedback = '已复制'}) async {
    await Clipboard.setData(ClipboardData(text: s));
    toast(feedback);
  }

  Future<String?> ask(
    String title,
    String hint, {
    String initial = '',
    String ok = '确定',
  }) async {
    String value = initial;
    return showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: SizedBox(
          width: 386,
          child: TextFormField(
            initialValue: initial,
            autofocus: true,
            decoration: InputDecoration(hintText: hint),
            onChanged: (s) => value = s,
            onFieldSubmitted: (s) => Navigator.pop(ctx, s.trim()),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, value.trim()),
            child: Text(ok),
          ),
        ],
      ),
    );
  }

  Future<bool> confirm(String title, String body, {String ok = '确定'}) async =>
      await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: Text(title),
          content: Text(body),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(c, true),
              child: Text(ok),
            ),
          ],
        ),
      ) ??
      false;
  void open(Obj r) {
    if (selecting) selectMessage();
    if (!wide) FocusManager.instance.primaryFocus?.unfocus();
    if (current != null) drafts[current!] = input.text;
    setState(() {
      if (tab > 1) tab = 0;
      current = r['id'];
      final text = drafts[current] ?? '';
      input.value = TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
      );
    });
    h.read(current!);
    bottom();
    if (wide) focus.requestFocus();
  }

  void closeChat() {
    if (selecting) return selectMessage();
    if (current == null) return;
    drafts[current!] = input.text;
    focus.unfocus();
    setState(() => current = null);
  }

  void select(int i) {
    if (tab == i) return;
    if (selecting) selectMessage();
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      tab = i;
      if (!wide) current = null;
    });
  }

  Future<void> add([String? code]) => guard(() async {
    code ??= await ask('添加好友', '粘贴完整的设备 UUID', ok: '查找');
    if (code == null || code!.isEmpty) return;
    if (code == h.me) {
      toast('这是当前设备的 UUID');
      return;
    }
    if (!RegExp(r'^[0-9a-fA-F-]{36}$').hasMatch(code!)) {
      toast('请输入完整 UUID');
      return;
    }
    final d = await h.call('find/${code!.toLowerCase()}');
    if (!await confirm(
      '添加 ${d["name"]}？',
      '${d["platform"]}\n${d["id"]}',
      ok: '发送申请',
    )) {
      return;
    }
    await h.action('request', {'id': d['id']});
    toast('好友申请已发送');
  });
  Future<void> scan() async {
    bool done = false;
    final s = await Navigator.push<String>(
      context,
      detailRoute<String>(
        context,
        (c) => Scaffold(
          appBar: AppBar(title: const Text('扫描好友二维码')),
          body: MobileScanner(
            onDetect: (capture) {
              final v = capture.barcodes.firstOrNull?.rawValue;
              if (!done && v != null) {
                done = true;
                Navigator.pop(c, v);
              }
            },
          ),
        ),
      ),
    );
    if (s != null) await add(s);
  }

  Future<void> group([Obj? group]) => guard(() async {
    final choices = h.rooms
        .where(
          (r) =>
              !r['group'] &&
              (group == null ||
                  !group['members'].containsKey(h.other(r)) &&
                      !group['invites'].contains(h.other(r))),
        )
        .toList();
    if (choices.isEmpty) {
      toast(group == null ? '先添加好友再创建群聊' : '没有可邀请的好友');
      return;
    }
    final selected = <String>{};
    var title = '';
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c, update) => AlertDialog(
          title: Text(group == null ? '发起群聊' : '邀请好友'),
          content: SizedBox(
            width: 360,
            child: ListView(
              shrinkWrap: true,
              children: [
                if (group == null)
                  TextField(
                    decoration: const InputDecoration(hintText: '群聊名称'),
                    onChanged: (s) => update(() => title = s.trim()),
                  ),
                for (final r in choices)
                  CheckboxListTile(
                    title: Text(h.label(r)),
                    subtitle: Text(h.other(r).substring(0, 8)),
                    value: selected.contains(h.other(r)),
                    onChanged: (yes) => update(() {
                      yes == true
                          ? selected.add(h.other(r))
                          : selected.remove(h.other(r));
                    }),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: selected.isEmpty || group == null && title.isEmpty
                  ? null
                  : () => Navigator.pop(c, true),
              child: const Text('邀请'),
            ),
          ],
        ),
      ),
    );
    if (ok != true) return;
    final response = await h.action(group == null ? 'group' : 'invite', {
      'id': group?['id'],
      'title': title,
      'users': selected.toList(),
    });
    toast('邀请已发送，等待对方加入');
    if (h.room(response['room']) case final r?) open(r);
  });
  void qr() => showDialog(
    context: context,
    builder: (c) => AlertDialog(
      title: Text(h.deviceName),
      content: SizedBox(
        width: 285,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            QrImageView(data: h.me, size: 210),
            const SizedBox(height: 14),
            SelectableText(h.me, textAlign: TextAlign.center),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(c), child: const Text('关闭')),
        FilledButton(onPressed: () => copy(h.me), child: const Text('复制 UUID')),
      ],
    ),
  );
  Widget groupMembers(
    BuildContext context,
    Obj room,
    bool busy,
    Future<void> Function(String, Obj) submit,
  ) {
    final owner = room['owner'] == h.me;
    final enabled = room['allow_friend_requests'] != false;
    final relations = <String, Obj>{
      for (final rel in h.relations)
        rel['users'][0] == h.me ? rel['users'][1] : rel['users'][0]: rel,
    };
    Widget member(String id) {
      final device = h.devices[id];
      final rel = relations[id];
      final mine = id == h.me;
      final friend = rel?['state'] == 'friend';
      final incoming = rel?['state'] == 'pending' && rel?['users'][1] == h.me;
      final canAdd = !mine && rel == null && enabled;
      final sourceTitle = incoming ? (rel?['group_title']) : room['title'];
      final subtitle = [
        if (mine) '我',
        if (room['owner'] == id) '群主',
        device['platform'],
        if (friend) '已是好友',
        if (rel?['state'] == 'pending' && !incoming) '等待验证',
      ].join(' · ');
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(
          children: [
            Expanded(
              child: InkWell(
                onTap: mine || friend || enabled ? () => copy(id) : null,
                child: Row(
                  children: [
                    DeviceAvatar(
                      device['name'],
                      size: 36,
                      platform: device['platform'],
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            device['name'],
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          Text(
                            subtitle,
                            style: const TextStyle(fontSize: 12, color: muted),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
            if (canAdd || incoming)
              TextButton(
                onPressed: busy
                    ? null
                    : () async {
                        final yes = await confirm(
                          incoming
                              ? '接受 ${device["name"]} 的好友申请？'
                              : '添加 ${device["name"]}？',
                          [
                            if (sourceTitle != null) '来自群聊「$sourceTitle」',
                            '${device["platform"]} · $id',
                          ].join('\n'),
                          ok: incoming ? '接受' : '发送申请',
                        );
                        if (yes && context.mounted) {
                          await submit(incoming ? 'accept' : 'request', {
                            'id': id,
                            if (!incoming) 'via_group': room['id'],
                          });
                        }
                      },
                child: Text(incoming ? '接受申请' : '加好友'),
              ),
            if (owner && !mine)
              IconButton(
                tooltip: '移出群聊',
                onPressed: busy
                    ? null
                    : () => Navigator.pop(context, 'kick:$id'),
                icon: const Icon(
                  Icons.person_remove_outlined,
                  size: 20,
                  color: muted,
                ),
              ),
          ],
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (owner)
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('允许群成员互加好友', style: TextStyle(fontSize: 15)),
            subtitle: const Text(
              '仅影响从本群发起的新申请',
              style: TextStyle(fontSize: 12),
            ),
            value: enabled,
            onChanged: busy
                ? null
                : (value) => submit('group_friend_requests', {
                    'id': room['id'],
                    'enabled': value,
                  }),
          )
        else if (!enabled)
          const Padding(
            padding: EdgeInsets.only(bottom: 12),
            child: Text(
              '群主已关闭群内互加好友',
              style: TextStyle(fontSize: 13, color: muted),
            ),
          ),
        for (final id in room['members'].keys) member(id),
        const Divider(),
      ],
    );
  }

  Future<void> details(Obj r) async {
    final id = r['id'];
    var busy = false;
    String? error;
    final result = await showDialog<String>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c, refresh) {
          Future<void> submit(String op, Obj data) async {
            if (busy) return;
            refresh(() {
              busy = true;
              error = null;
            });
            try {
              await h.action(op, data);
            } catch (e) {
              error = e.toString().replaceFirst('Exception: ', '');
            } finally {
              if (c.mounted) refresh(() => busy = false);
            }
          }

          return ListenableBuilder(
            listenable: h,
            builder: (c, _) {
              final currentRoom = h.room(id);
              return AlertDialog(
                insetPadding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 24,
                ),
                title: Text(h.label(r)),
                content: SizedBox(
                  width: 380,
                  child: ListView(
                    shrinkWrap: true,
                    children: [
                      if (error != null)
                        Text(error!, style: const TextStyle(color: Colors.red)),
                      if (currentRoom == null)
                        const Text('你已不在此会话中')
                      else if (r['group'])
                        groupMembers(c, currentRoom, busy, submit)
                      else
                        for (final i in currentRoom['members'].keys)
                          ListTile(
                            contentPadding: EdgeInsets.zero,
                            leading: DeviceAvatar(
                              h.devices[i]['name'],
                              platform: h.devices[i]['platform'],
                            ),
                            title: Text(h.devices[i]['name']),
                            subtitle: Text(
                              i,
                              style: const TextStyle(fontSize: 11),
                            ),
                            onTap: () => copy(i),
                          ),
                      if (currentRoom != null && r['group'])
                        ListTile(
                          leading: const Icon(Icons.person_add_alt),
                          title: const Text('邀请好友'),
                          onTap: () => Navigator.pop(c, 'invite'),
                        ),
                      if (currentRoom != null && Platform.isWindows)
                        ListTile(
                          leading: const Icon(Icons.api),
                          title: const Text('本机 API 收件名'),
                          subtitle: Text(h.aliases[id] ?? '尚未授权'),
                          onTap: () => Navigator.pop(c, 'alias'),
                        ),
                      if (currentRoom != null &&
                          (!r['group'] || r['owner'] != h.me))
                        ListTile(
                          leading: const Icon(Icons.logout, color: Colors.red),
                          title: Text(r['group'] ? '退出群聊' : '删除好友'),
                          onTap: () => Navigator.pop(c, 'remove'),
                        ),
                    ],
                  ),
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(c),
                    child: const Text('关闭'),
                  ),
                ],
              );
            },
          );
        },
      ),
    );
    if (result == null || !mounted) return;
    if (result == 'invite') return group(h.room(id) ?? r);
    if (result == 'alias') return setAlias(r);
    if (await confirm(
      '确认操作',
      '确定要${result.startsWith("kick")
          ? "移出该成员"
          : r["group"]
          ? "退出群聊"
          : "删除好友"}吗？',
    )) {
      await guard(() async {
        await h.action(
          result.startsWith('kick:')
              ? 'kick'
              : r['group']
              ? 'leave'
              : 'remove',
          {'id': id, 'user': result.split(':').last},
        );
      });
    }
  }

  Future<void> setAlias(Obj r) async {
    final k = r['id'];
    final name = await ask(
      '授权本机 API 收件名',
      '清空可撤销授权',
      initial: h.aliases[k] ?? h.label(r),
    );
    if (name == null) return;
    if (h.aliases.entries.any((e) => e.value == name && e.key != k)) {
      toast('收件名重复，换一个名字');
      return;
    }
    if (name.isEmpty) {
      h.aliases.remove(k);
    } else {
      h.aliases[k] = name;
    }
    h.save();
    refresh();
    toast(name.isEmpty ? '已撤销授权' : '已授权 $name');
  }

  Future<void> send() async {
    final text = input.text.trim(), id = current;
    if (id == null || text.isEmpty || sending) return;
    setState(() => sending = true);
    await guard(() async {
      await h.send(id, text);
      if (id == current && input.text.trim() == text) {
        input.clear();
        bottom();
      } else if (drafts[id] == text) {
        drafts.remove(id);
      }
    });
    if (mounted) {
      setState(() => sending = false);
      if (wide) focus.requestFocus();
    }
  }

  Future<void> attach(String id, {bool image = false, List<String>? files}) =>
      guard(() async {
        files ??= (await FilePicker.platform.pickFiles(
          allowMultiple: true,
          type: image ? FileType.image : FileType.any,
        ))?.paths.whereType<String>().toList();
        if (files == null || files!.isEmpty) return;
        if (!await confirm(
          '发送给 ${h.label(h.room(id)!)}',
          files!.map(p.basename).take(6).join('\n') +
              (files!.length > 6 ? ' 等 ${files!.length} 个文件' : ''),
          ok: '发送',
        )) {
          return;
        }
        for (final file in files!) {
          await h.enqueue(id, File(file), image: image || imageName(file));
        }
        bottom();
      });
  Future<void> storageSettings() => guard(() async {
    final storage = h.desktopStorage;
    final desktop = Platform.isWindows;
    final op = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('存储目录'),
        content: SizedBox(
          width: 430,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  desktop ? '当前存储位置' : '附件保存位置',
                  style: const TextStyle(color: muted, fontSize: 13),
                ),
                const SizedBox(height: 6),
                SelectableText(
                  h.storageLabel,
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 14),
                Text(
                  desktop
                      ? '聊天记录、预览缓存和新保存的附件使用此目录。更换后聊天记录和设置会随迁，旧目录和已保存的附件保留在原处。请使用仅你能访问的文件夹。'
                      : '使用系统选择器指定保存图片和文件的位置。聊天记录、缓存和设备密钥保留在应用私有区。更换目录不会移动已保存的附件。',
                ),
                if (desktop) ...[
                  const SizedBox(height: 10),
                  const Text(
                    '默认优先使用安装目录下的 MessageHubData。若不可写，改用当前用户的应用数据目录。',
                    style: TextStyle(color: muted, fontSize: 13),
                  ),
                  if (storage?.active != null)
                    TextButton.icon(
                      onPressed: () => Navigator.pop(ctx, 'open'),
                      icon: const Icon(Icons.folder_open_rounded),
                      label: const Text('打开下载目录'),
                    ),
                ],
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'default'),
            child: const Text('恢复默认'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, 'change'),
            child: const Text('选择目录'),
          ),
        ],
      ),
    );
    if (op == null || !mounted) return;
    if (!desktop) {
      final old = h.androidFolder;
      try {
        await h.setAndroidFolder(reset: op == 'default');
      } on PlatformException catch (e) {
        throw Exception(e.message ?? '请重新选择可写目录');
      }
      if (old != h.androidFolder) toast('附件保存位置已更新');
      return;
    }
    if (storage == null || storage.active == null) return;
    if (op == 'open') {
      final downloads = await storage
          .downloads(storage.active!)
          .create(recursive: true);
      await Process.start('explorer.exe', [
        downloads.path,
      ], mode: ProcessStartMode.detached);
      return;
    }
    Directory? choice;
    if (op == 'change') {
      final path = await FilePicker.platform.getDirectoryPath(
        dialogTitle: '选择 Message Hub 存储目录',
        lockParentWindow: true,
        initialDirectory: storage.active!.existsSync()
            ? storage.active!.path
            : null,
      );
      if (path == null || !mounted) return;
      choice = Directory(p.normalize(path));
      if (p.equals(choice.path, h.storageLabel) && !h.storageProblem) return;
      if (!await confirm(
        '使用新存储目录？',
        '${choice.path}\n\n会在此创建 Profiles 和 Downloads，保留原目录中的文件。',
        ok: '使用此目录',
      )) {
        return;
      }
    }
    try {
      h.changeStorage(choice);
      toast('存储目录已更新为 ${h.storageLabel}');
    } on FileSystemException {
      toast('无法写入该目录，已保留原设置。请检查磁盘空间和权限。');
    }
  });

  Future<void> receive(Obj m) => guard(() async {
    final storage = h.desktopStorage;
    final dest =
        await (storage != null
                ? storage.downloads(storage.active!)
                : Directory(
                    p.join(
                      (await getTemporaryDirectory()).path,
                      'mh-saves',
                      h.me,
                    ),
                  ))
            .create(recursive: true);
    final f = await h.download(m, dest);
    if (!mounted) return;
    if (Platform.isWindows) {
      toast('已保存至 ${f.path}');
    } else {
      try {
        final label = await Hub.filesBridge.invokeMethod<String>('save', {
          'path': f.path,
          'name': m['text'],
          'device': h.me,
        });
        toast('已保存至 ${label ?? h.storageLabel}');
        try {
          await f.delete();
        } on FileSystemException {
          /* System cache. */
        }
      } on PlatformException catch (e) {
        throw Exception(e.message ?? '保存失败，请重新选择存储目录');
      }
    }
  });

  @override
  Widget build(BuildContext context) {
    wide = MediaQuery.sizeOf(context).width >= 800;
    final r = h.room(current);
    final focused = !wide && r != null && tab < 2;
    if (!h.ready) {
      return Scaffold(
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Mark(size: 72),
              const SizedBox(height: 16),
              Text(h.notice.isEmpty ? 'Message Hub' : h.notice),
              if (h.storageProblem)
                TextButton(
                  onPressed: () => h.init(),
                  child: const Text('重试读取存储目录'),
                ),
            ],
          ),
        ),
      );
    }
    return PopScope(
      canPop: !focused && !selecting,
      onPopInvokedWithResult: (did, _) {
        if (!did) closeChat();
      },
      child: Scaffold(
        bottomNavigationBar: wide || focused
            ? null
            : NavigationBar(
                height: 68,
                animationDuration: MediaQuery.disableAnimationsOf(context)
                    ? Duration.zero
                    : const Duration(milliseconds: 145),
                backgroundColor: Colors.white,
                indicatorColor: pale,
                selectedIndex: tab,
                onDestinationSelected: select,
                destinations: [
                  for (int i = 0; i < 4; i++)
                    NavigationDestination(
                      icon: nav(i, false),
                      selectedIcon: nav(i, true),
                      label: names[i],
                    ),
                ],
              ),
        body: SafeArea(
          child: Column(
            children: [
              ConnectionBanner(h),
              if (h.storageProblem)
                Material(
                  color: const Color(0xfffff2da),
                  child: ListTile(
                    title: const Text('本地记录未能保存，请检查存储目录'),
                    trailing: const Icon(Icons.folder_open),
                    onTap: storageSettings,
                  ),
                ),
              Expanded(
                child: wide
                    ? Row(
                        children: [
                          rail(),
                          const VerticalDivider(),
                          if (tab < 2) ...[
                            SizedBox(width: 294, child: panel(tab)),
                            const VerticalDivider(),
                            Expanded(
                              child: r == null ? welcome() : conversation(r),
                            ),
                          ] else
                            Expanded(child: panel(tab)),
                        ],
                      )
                    : focused
                    ? conversation(r)
                    : SurfaceEntrance(
                        returning: true,
                        child: TabPager(
                          index: tab,
                          count: names.length,
                          onChanged: select,
                          panel: panel,
                        ),
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget nav(int i, bool selected) {
    final count = i == 0
        ? h.rooms.fold<int>(0, (sum, r) => sum + (unread[r['id']] ?? 0))
        : i == 1
        ? h.pending.length + h.invites.length
        : 0;
    return Badge(
      isLabelVisible: count > 0,
      label: Text('$count'),
      child: Icon(
        selected ? activeIcons[i] : navIcons[i],
        color: selected ? blue : muted,
        size: 25,
      ),
    );
  }

  Widget retryConnection() => IconButton(
    tooltip: '未连接到服务器，点按重试',
    onPressed: h.connect,
    icon: const Icon(
      Icons.wifi_off_rounded,
      size: 19,
      color: Color(0xffad5511),
    ),
  );

  Widget rail() => Container(
    width: 77,
    color: const Color(0xfff6fbfe),
    padding: const EdgeInsets.only(top: 22, bottom: 6),
    child: Column(
      children: [
        const Mark(),
        const SizedBox(height: 34),
        for (int i = 0; i < 4; i++) ...[
          if (i == 3) const Spacer(),
          Tooltip(
            message: names[i],
            child: Material(
              color: tab == i ? const Color(0xffd7effe) : Colors.transparent,
              borderRadius: BorderRadius.circular(14),
              child: InkWell(
                onTap: () => select(i),
                borderRadius: BorderRadius.circular(14),
                child: SizedBox(
                  width: 53,
                  height: 61,
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      nav(i, tab == i),
                      const SizedBox(height: 4),
                      Text(
                        names[i],
                        style: TextStyle(
                          fontSize: 11,
                          color: tab == i ? blue : muted,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 11),
        ],
        SizedBox.square(
          dimension: 40,
          child: h.online
              ? const Tooltip(
                  message: '已连接',
                  child: Icon(Icons.circle, size: 8, color: Color(0xff16a77a)),
                )
              : retryConnection(),
        ),
      ],
    ),
  );
  Widget panel(int tab) {
    if (tab == 3 && splitAccount) {
      return KeyedSubtree(key: const ValueKey('panel-3'), child: account());
    }
    final filter = tab == 3 ? null : filters[tab];
    final search = filter?.text.trim().toLowerCase() ?? '';
    return Column(
      key: ValueKey('panel-$tab'),
      children: [
        Padding(
          padding: wide
              ? const EdgeInsets.fromLTRB(19, 12, 11, 9)
              : const EdgeInsets.fromLTRB(19, 3, 11, 4),
          child: Row(
            children: [
              Expanded(
                child: Row(
                  children: [
                    if (!wide && tab == 2) const SizedBox(height: 48),
                    Flexible(
                      child: Text(
                        names[tab],
                        style: const TextStyle(
                          fontSize: 22,
                          fontWeight: FontWeight.w700,
                          letterSpacing: -.4,
                        ),
                      ),
                    ),
                    if (!wide && !h.online) retryConnection(),
                  ],
                ),
              ),
              if (tab != 2)
                IconButton(
                  tooltip: '我的二维码',
                  onPressed: qr,
                  icon: const Icon(Icons.qr_code_rounded, color: muted),
                ),
              if (tab < 2)
                PopupMenuButton<String>(
                  tooltip: '新建',
                  icon: const Icon(Icons.add_circle, color: blue, size: 28),
                  onSelected: (v) {
                    if (v == 'add') add();
                    if (v == 'group') group();
                    if (v == 'scan') scan();
                  },
                  itemBuilder: (_) => [
                    const PopupMenuItem(value: 'add', child: Text('添加好友')),
                    const PopupMenuItem(value: 'group', child: Text('发起群聊')),
                    if (Platform.isAndroid)
                      const PopupMenuItem(value: 'scan', child: Text('扫一扫')),
                  ],
                ),
            ],
          ),
        ),
        if (tab != 3)
          Padding(
            padding: EdgeInsets.fromLTRB(14, 0, 14, wide ? 13 : 6),
            child: TextField(
              controller: filter,
              decoration: InputDecoration(
                isDense: true,
                hintText: ['搜索会话或消息', '搜索好友或群聊', '搜索文件名'][tab],
                prefixIcon: const Icon(Icons.search, size: 20, color: muted),
                prefixIconConstraints: const BoxConstraints(minWidth: 40),
                suffixIcon: search.isEmpty
                    ? null
                    : IconButton(
                        onPressed: () {
                          setState(() => filter!.clear());
                        },
                        icon: const Icon(Icons.close, size: 16),
                      ),
              ),
              onChanged: (_) => setState(() {}),
            ),
          ),
        Expanded(
          child: tab == 3
              ? account()
              : tab == 2
              ? files(search)
              : list(tab, search),
        ),
      ],
    );
  }

  Widget list(int tab, String search) {
    final matches = <String>{
      if (tab == 0 && search.isNotEmpty)
        for (final m in h.messages)
          if (m['text'].toString().toLowerCase().contains(search))
            m['room'] as String,
    };
    final rooms = h.rooms
        .where(
          (r) =>
              h.label(r).toLowerCase().contains(search) ||
              matches.contains(r['id']),
        )
        .toList();
    rooms.sort(
      (a, b) => tab == 1
          ? h.label(a).compareTo(h.label(b))
          : (latest[b['id']]?['seq'] ?? 0).compareTo(
              latest[a['id']]?['seq'] ?? 0,
            ),
    );
    return ListView(
      key: PageStorageKey('conversations-$tab'),
      padding: const EdgeInsets.symmetric(horizontal: 9),
      children: [
        if (tab == 1) ...[
          for (final pending in [...h.pending, ...h.invites]) request(pending),
          ListTile(
            onTap: add,
            leading: const Icon(Icons.person_add_alt_rounded, color: blue),
            title: const Text('添加好友'),
          ),
          ListTile(
            onTap: group,
            leading: const Icon(Icons.group_add_outlined, color: blue),
            title: const Text('发起群聊'),
          ),
          caption('好友和群聊 · ${rooms.length}'),
        ],
        if (rooms.isEmpty && tab == 0)
          Padding(
            padding: const EdgeInsets.only(top: 50),
            child: !wide && search.isEmpty
                ? welcome()
                : Column(
                    children: [
                      const Icon(Icons.forum_outlined, color: muted, size: 30),
                      const SizedBox(height: 10),
                      Text(
                        search.isEmpty ? '暂无会话' : '没有匹配的会话',
                        style: const TextStyle(color: muted),
                      ),
                      if (search.isEmpty)
                        TextButton(onPressed: add, child: const Text('添加好友')),
                    ],
                  ),
          ),
        for (final r in rooms) tile(r, tab),
      ],
    );
  }

  Widget request(Obj a) {
    final group = a.containsKey('title');
    final id = group ? a['id'] : a['users'][0];
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(13),
      decoration: BoxDecoration(
        color: pale,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            group ? '邀请加入 ${a["title"]}' : '好友申请 · ${h.devices[id]["name"]}',
            style: const TextStyle(fontWeight: FontWeight.w600),
          ),
          if (!group && a['group_title'] != null)
            Text(
              '来自群聊「${a["group_title"]}」',
              style: const TextStyle(fontSize: 13, color: muted),
            ),
          if (!group)
            SelectableText(
              id,
              style: const TextStyle(fontSize: 11, color: muted),
            ),
          Row(
            children: [
              for (final yes in [true, false])
                TextButton(
                  onPressed: () => guard(() async {
                    await h.action(
                      group
                          ? (yes ? 'join' : 'reject')
                          : (yes ? 'accept' : 'decline'),
                      {'id': id},
                    );
                  }),
                  child: Text(yes ? '接受' : '拒绝'),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget avatar(Obj r, {double size = 44}) => DeviceAvatar(
    h.label(r),
    group: r['group'],
    size: size,
    online: r['group'] || !h.online ? null : h.devices[h.other(r)]?['online'],
    platform: r['group'] ? '' : h.devices[h.other(r)]?['platform'] ?? '',
  );
  String preview(Obj? m) => m == null
      ? '开始对话'
      : isPicture(m)
      ? '[图片]'
      : m['type'] == 'file'
      ? '[文件] ${m["text"]}'
      : m['text'].toString().replaceAll('\n', ' ');
  Widget tile(Obj r, int tab) {
    final m = latest[r['id']], count = unread[r['id']] ?? 0;
    final selected = r['id'] == current;
    return Padding(
      padding: const EdgeInsets.only(bottom: 3),
      child: Material(
        color: selected ? pale : Colors.transparent,
        borderRadius: BorderRadius.circular(13),
        child: InkWell(
          onTap: () => open(r),
          borderRadius: BorderRadius.circular(13),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 14),
            child: Row(
              children: [
                avatar(r),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              h.label(r),
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontWeight: FontWeight.w600,
                                fontSize: 15,
                              ),
                            ),
                          ),
                          if (tab == 0)
                            Text(
                              fmt(m?['at']),
                              style: const TextStyle(
                                fontSize: 11,
                                color: muted,
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 5),
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              tab == 0
                                  ? preview(m)
                                  : r['group']
                                  ? '${r["members"].length} 位群成员'
                                  : h.devices[h.other(r)]['platform'],
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 13,
                                color: muted,
                              ),
                            ),
                          ),
                          if (count > 0) Badge(label: Text('$count')),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget welcome() => ColoredBox(
    color: wide ? wash : Colors.white,
    child: Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Mark(size: 70),
            const SizedBox(height: 20),
            Text(
              h.rooms.isEmpty ? '连接你的第一台设备' : '选择一个会话',
              textAlign: TextAlign.center,
              style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 22),
            ),
            const SizedBox(height: 10),
            Text(
              h.rooms.isEmpty
                  ? '用另一台设备扫描二维码，或粘贴 UUID 添加好友。'
                  : '从列表中选择设备或群聊，发送消息和文件。',
              textAlign: TextAlign.center,
              style: const TextStyle(color: muted, height: 1.6, fontSize: 14),
            ),
            const SizedBox(height: 24),
            Wrap(
              spacing: 10,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              children: [
                FilledButton.icon(
                  onPressed: add,
                  icon: const Icon(Icons.person_add_alt_rounded, size: 19),
                  label: const Text('添加好友'),
                ),
                OutlinedButton.icon(
                  onPressed: qr,
                  icon: const Icon(Icons.qr_code, size: 19),
                  label: const Text('我的二维码'),
                ),
              ],
            ),
          ],
        ),
      ),
    ),
  );
  Widget conversation(Obj r) => ClipRect(
    child: SurfaceEntrance(key: ValueKey(r['id']), child: chat(r)),
  );

  Widget chat(Obj r) {
    final id = r['id'];
    final rows = h.messages
        .where((m) => m['room'] == id)
        .toList()
        .reversed
        .toList();
    final tasks = h.transfers.where((j) => j['room'] == id).toList();
    final online = !r['group'] && h.devices[h.other(r)]?['online'] == true;
    return DropTarget(
      onDragEntered: (_) => setState(() => dragging = true),
      onDragExited: (_) => setState(() => dragging = false),
      onDragDone: (d) {
        setState(() => dragging = false);
        attach(id, files: d.files.map((e) => e.path).toList());
      },
      child: Stack(
        children: [
          Column(
            children: [
              Container(
                height: wide ? 76 : 54,
                padding: EdgeInsets.only(left: wide ? 24 : 0, right: 10),
                child: Row(
                  children: [
                    if (!wide) BackButton(onPressed: closeChat),
                    if (wide) ...[
                      avatar(r, size: 40),
                      const SizedBox(width: 12),
                    ],
                    Expanded(
                      child: GestureDetector(
                        onTap: () => details(r),
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              h.label(r),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 17,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            if (r['group'] || h.online)
                              Text(
                                r['group']
                                    ? '${r["members"].length} 位群成员'
                                    : online
                                    ? '在线'
                                    : '离线 · 上线后接收',
                                style: TextStyle(
                                  color: online
                                      ? const Color(0xff087463)
                                      : muted,
                                  fontSize: 12,
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                    if (!wide && !h.online) retryConnection(),
                    if (wide)
                      IconButton(
                        tooltip: '文件中心',
                        onPressed: () => select(2),
                        icon: const Icon(
                          Icons.folder_open_outlined,
                          color: muted,
                        ),
                      ),
                    if (!selecting)
                      IconButton(
                        tooltip: '多选消息',
                        onPressed: () {
                          focus.unfocus();
                          setState(() => selecting = true);
                        },
                        icon: const Icon(Icons.checklist_rounded, color: muted),
                      ),
                    IconButton(
                      tooltip: '会话详情',
                      onPressed: () => details(r),
                      icon: const Icon(Icons.more_horiz),
                    ),
                  ],
                ),
              ),
              const Divider(),
              Expanded(
                child: ColoredBox(
                  color: wash,
                  child: rows.isEmpty
                      ? const Center(
                          child: Text(
                            '还没有消息，发一句问候吧',
                            style: TextStyle(color: muted),
                          ),
                        )
                      // Keep offset zero at the latest message. A short viewport
                      // hugs the top while longer histories still fill the pane.
                      : Align(
                          alignment: Alignment.topCenter,
                          child: ListView.builder(
                            key: ValueKey(id),
                            controller: scroll,
                            reverse: true,
                            shrinkWrap: true,
                            padding: EdgeInsets.fromLTRB(
                              wide ? 26 : 13,
                              wide ? 12 : 7,
                              wide ? 26 : 13,
                              12,
                            ),
                            itemCount: rows.length,
                            itemBuilder: (ctx, i) {
                              final m = rows[i];
                              final stamp =
                                  i == rows.length - 1 ||
                                  m['at'] - rows[i + 1]['at'] > 300;
                              return Column(
                                children: [
                                  if (stamp)
                                    Padding(
                                      padding: const EdgeInsets.only(
                                        bottom: 12,
                                        top: 4,
                                      ),
                                      child: Text(
                                        fmt(m['at']),
                                        style: const TextStyle(
                                          fontSize: 12,
                                          color: muted,
                                        ),
                                      ),
                                    ),
                                  messageRow(m, r),
                                ],
                              );
                            },
                          ),
                        ),
                ),
              ),
              if (tasks.isNotEmpty) job(tasks.last),
              const Divider(),
              if (selecting) selectionBar(rows) else composer(r),
            ],
          ),
          if (dragging)
            Positioned.fill(
              child: ColoredBox(
                color: pale.withValues(alpha: .94),
                child: Center(
                  child: Text(
                    '松开发送至 ${h.label(r)}',
                    style: const TextStyle(fontSize: 22, color: blue),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget bubble(Obj m, Obj r) {
    final sent = m['sender'] == h.me;
    final from = h.devices[m['sender']];
    final num = m['acks'].length, total = m['audience'].length - 1;
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Row(
        mainAxisAlignment: sent
            ? MainAxisAlignment.end
            : MainAxisAlignment.start,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (!sent) ...[
            DeviceAvatar(
              from?['name'] ?? '设备',
              size: 34,
              platform: from?['platform'] ?? '',
            ),
            const SizedBox(width: 9),
          ],
          Flexible(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: wide ? 460 : MediaQuery.sizeOf(context).width * .73,
              ),
              child: Column(
                crossAxisAlignment: sent
                    ? CrossAxisAlignment.end
                    : CrossAxisAlignment.start,
                children: [
                  if (!sent && r['group'])
                    Padding(
                      padding: const EdgeInsets.only(bottom: 5),
                      child: Text(
                        from?['name'] ?? '设备',
                        style: const TextStyle(fontSize: 12, color: muted),
                      ),
                    ),
                  _MessagePress(
                    onMenu: (point) => messageMenu(m, point),
                    child: Material(
                      color: sent ? const Color(0xffbae6fd) : Colors.white,
                      borderRadius: BorderRadius.only(
                        topLeft: Radius.circular(sent ? 16 : 4),
                        topRight: Radius.circular(sent ? 4 : 16),
                        bottomLeft: const Radius.circular(16),
                        bottomRight: const Radius.circular(16),
                      ),
                      child: m['type'] == 'text'
                          ? Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 15,
                                vertical: 11,
                              ),
                              child: SelectableText(
                                m['text'],
                                contextMenuBuilder: (ctx, state) =>
                                    textMenu(ctx, state, m),
                                style: const TextStyle(
                                  fontSize: 15,
                                  height: 1.55,
                                  color: ink,
                                ),
                              ),
                            )
                          : attachment(m),
                    ),
                  ),
                  if (sent)
                    Padding(
                      padding: const EdgeInsets.only(top: 5, right: 3),
                      child: Text(
                        total < 1
                            ? '已发送'
                            : num == 0
                            ? '已发送'
                            : total == 1
                            ? '已送达'
                            : '已送达 $num/$total',
                        style: const TextStyle(fontSize: 11, color: muted),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget attachment(Obj m) {
    final expired = m['expires'] <= seconds(),
        image = isPicture(m),
        loading = h.downloads.containsKey(m['file']);
    final life = ((m['expires'] - seconds()) / 3600).ceil();
    if (image && !expired) {
      return _PictureTile(
        key: ValueKey(m['file']),
        h: h,
        message: m,
        open: () => previewFile(m),
      );
    }
    return InkWell(
      onTap: expired ? null : () => previewFile(m),
      child: Container(
        width: 283,
        padding: const EdgeInsets.all(13),
        child: Row(
          children: [
            Icon(
              image ? Icons.image_rounded : Icons.description_rounded,
              size: 36,
              color: blue,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    m['text'],
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '${sizeOf(m["size"])} · ${expired ? "已过期" : "剩余 $life 小时"}',
                    style: const TextStyle(
                      color: Color(0xff405a6d),
                      fontSize: 12,
                    ),
                  ),
                ],
              ),
            ),
            if (!expired)
              loading
                  ? const SizedBox.square(
                      dimension: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : IconButton(
                      tooltip: '保存文件',
                      onPressed: () => receive(m),
                      icon: const Icon(
                        Icons.download_rounded,
                        size: 20,
                        color: blue,
                      ),
                    ),
          ],
        ),
      ),
    );
  }

  Widget composer(Obj r) {
    final tools = [
      IconButton(
        tooltip: '发送图片',
        onPressed: () => attach(r['id'], image: true),
        icon: const Icon(Icons.image_outlined, color: muted),
      ),
      IconButton(
        tooltip: '发送文件',
        onPressed: () => attach(r['id']),
        icon: const Icon(Icons.attach_file_rounded, color: muted),
      ),
    ];
    final field = Focus(
      onKeyEvent: (_, e) {
        if (wide &&
            e is KeyDownEvent &&
            e.logicalKey == LogicalKeyboardKey.enter &&
            !HardwareKeyboard.instance.isShiftPressed &&
            input.value.composing.isCollapsed) {
          send();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: TextField(
        controller: input,
        focusNode: focus,
        minLines: wide ? 2 : 1,
        maxLines: 5,
        decoration: InputDecoration(
          hintText: '发送消息…',
          fillColor: wide ? Colors.white : wash,
        ),
      ),
    );
    final button = IconButton.filled(
      onPressed: sending ? null : send,
      tooltip: '发送',
      icon: const Icon(Icons.send_rounded, size: 20),
    );
    return Padding(
      padding: EdgeInsets.fromLTRB(
        wide ? 12 : 2,
        wide ? 4 : 9,
        wide ? 18 : 4,
        10,
      ),
      child: wide
          ? Column(
              children: [
                Row(children: tools),
                field,
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    const Text(
                      'Enter 发送  ·  Shift + Enter 换行',
                      style: TextStyle(fontSize: 12, color: muted),
                    ),
                    const SizedBox(width: 14),
                    FilledButton.icon(
                      onPressed: sending ? null : send,
                      label: const Text('发送'),
                      icon: const Icon(Icons.send_rounded, size: 17),
                    ),
                  ],
                ),
              ],
            )
          : Row(
              children: [
                ...tools,
                Expanded(child: field),
                button,
              ],
            ),
    );
  }

  Widget caption(String s) => Padding(
    padding: const EdgeInsets.fromLTRB(14, 22, 8, 9),
    child: Text(
      s,
      style: const TextStyle(
        fontWeight: FontWeight.w600,
        color: muted,
        fontSize: 13,
      ),
    ),
  );
  Widget job(Obj j) {
    final status =
        {
          'queued': '正在准备',
          'uploading': '上传中',
          'pending_approval': '等待管理员批准',
          'paused': '已暂停',
          'rejected': '审批未通过',
          'cancelled': '已取消',
        }[j['status']] ??
        j['status'];
    return ListTile(
      leading: const Icon(Icons.cloud_upload_outlined, color: blue),
      title: Text(
        j['name'] ?? '文件',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '$status · ${sizeOf(j["offset"] ?? 0)} / ${sizeOf(j["size"] ?? 0)}',
            style: const TextStyle(fontSize: 12),
          ),
          if (j['error'] != null) Text(j['error'], maxLines: 2),
          if (j['status'] == 'uploading')
            LinearProgressIndicator(
              value: j['size'] == 0 ? 0 : j['offset'] / j['size'],
            ),
        ],
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (j['status'] == 'paused')
            IconButton(
              onPressed: () => h.transfer(j),
              tooltip: '重试',
              icon: const Icon(Icons.refresh),
            ),
          IconButton(
            tooltip: '取消传输',
            icon: const Icon(Icons.close),
            onPressed: () => guard(() async {
              if (j['status'] != 'queued' && j['updated'] != null) {
                await h.call('files/${j["id"]}/cancel', {});
              }
              j['status'] = 'cancelled';
              h.save();
              refresh();
            }),
          ),
        ],
      ),
    );
  }

  Widget files(String search) {
    final rooms = {for (final room in h.rooms) room['id']: room};
    final ms = h.messages.reversed
        .where(
          (m) =>
              m['file'] != null &&
              rooms.containsKey(m['room']) &&
              m['text'].toString().toLowerCase().contains(search),
        )
        .toList();
    final tasks = h.transfers;
    return ListView(
      key: const PageStorageKey('files'),
      padding: const EdgeInsets.fromLTRB(14, 0, 14, 24),
      children: [
        if (tasks.isNotEmpty) ...[
          caption('传输任务'),
          for (final j in tasks) job(j),
        ],
        caption('会话文件 · 云端保留 48 小时'),
        if (ms.isEmpty)
          const Padding(
            padding: EdgeInsets.all(42),
            child: Center(
              child: Text('没有匹配的文件', style: TextStyle(color: muted)),
            ),
          ),
        for (final m in ms)
          _MessagePress(
            onMenu: (point) => messageMenu(m, point, allowSelect: false),
            child: ListTile(
              leading: Icon(
                isPicture(m)
                    ? Icons.image_outlined
                    : Icons.description_outlined,
                color: blue,
              ),
              title: Text(
                m['text'],
                overflow: TextOverflow.ellipsis,
                maxLines: 1,
              ),
              subtitle: Text(
                '${h.label(rooms[m["room"]]!)} · ${sizeOf(m["size"])} · ${fmt(m["at"])}',
              ),
              trailing: m['expires'] <= seconds()
                  ? const Text('已过期')
                  : IconButton(
                      tooltip: '保存文件',
                      onPressed: () => receive(m),
                      icon: const Icon(Icons.download_rounded),
                    ),
              onTap: m['expires'] <= seconds() ? null : () => previewFile(m),
            ),
          ),
      ],
    );
  }

  bool get splitAccount =>
      Platform.isWindows &&
      MediaQuery.sizeOf(context).width >=
          900 * MediaQuery.textScalerOf(context).scale(14).clamp(14, 19) / 14;

  Widget account() {
    final split = splitAccount;
    final profile = <Widget>[
      ListTile(
        leading: DeviceAvatar(
          h.deviceName,
          platform: Platform.isWindows ? 'Windows' : 'Android',
          size: 52,
        ),
        title: Text(
          h.deviceName,
          style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w600),
        ),
        subtitle: Text(
          h.online ? '在线' : '离线',
          style: split && h.online
              ? const TextStyle(color: Color(0xff067766))
              : null,
        ),
        trailing: const Icon(Icons.edit_outlined),
        onTap: () => guard(() async {
          final s = await ask('修改设备名称', '设备名', initial: h.deviceName);
          if (s != null && s.isNotEmpty) {
            await h.action('rename', {'name': s});
          }
        }),
      ),
      ListTile(
        title: const Text('我的 UUID'),
        subtitle: Text(h.me),
        trailing: const Icon(Icons.copy),
        onTap: () => copy(h.me),
      ),

      if (!split)
        ListTile(
          title: const Text('我的二维码'),
          trailing: const Icon(Icons.qr_code),
          onTap: qr,
        ),

      const Divider(),
      if (split) accountSection('通用设置'),
      ListTile(
        title: const Text('手机连接'),
        subtitle: Text(Platform.isAndroid ? '管理电脑申请和已共享的目录' : '查看 AI 窗口与手机的连接'),
        leading: const Icon(Icons.phonelink_rounded),
        trailing: const Icon(Icons.chevron_right_rounded),
        onTap: () => openConnections(context, h),
      ),
      if (!split) const Divider(),
      ListTile(
        leading: const Icon(Icons.folder_open_rounded),
        title: const Text('存储目录'),
        subtitle: Text(
          h.storageLabel,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        trailing: const Icon(Icons.chevron_right_rounded),
        onTap: storageSettings,
      ),
      if (!split) const Divider(),
      if (!split) caption('服务器'),
      ListTile(
        leading: split ? const Icon(Icons.dns_outlined) : null,
        title: split ? const Text("服务器") : Text(h.base),
        subtitle: split
            ? Text(h.base, maxLines: 2, overflow: TextOverflow.ellipsis)
            : const Text('切换服务器后重启生效，各服务器的身份独立保存'),
        trailing: Icon(
          split ? Icons.chevron_right_rounded : Icons.dns_outlined,
        ),
        onTap: () => guard(() async {
          final s = await ask(
            split ? '服务地址（重启生效）' : '服务地址',
            'https://message.example.com',
            initial: h.base,
          );
          if (s == null) return;
          final u = Uri.tryParse(s);
          if (u == null ||
              u.host.isEmpty ||
              u.userInfo.isNotEmpty ||
              u.hasQuery ||
              u.hasFragment ||
              u.path.length > 1 ||
              !(u.scheme == 'https' ||
                  u.scheme == 'http' &&
                      [
                        '127.0.0.1',
                        'localhost',
                        '10.0.2.2',
                      ].contains(u.host))) {
            throw Exception('请输入 HTTPS 地址或本机调试地址');
          }
          await vault.write(key: 'server', value: u.origin);
          toast('已保存，退出后重新打开生效');
        }),
      ),
      if (!split) const Divider(),
      if (!split) caption('版本更新'),
      UpdateTile(h),
    ];
    final ai = <Widget>[
      if (Platform.isWindows) ...[
        SwitchListTile(
          secondary: split
              ? const Icon(Icons.power_settings_new_rounded)
              : null,
          value: h.api != null,
          onChanged: (on) => guard(() async {
            if (on) {
              await h.enableApi();
            } else {
              await h.disableApi();
            }
          }),
          title: const Text('本机 API'),
          subtitle: const Text('127.0.0.1:28761 · 关闭后原令牌失效'),
        ),
        ListTile(
          enabled: h.api != null,
          leading: split ? const Icon(Icons.chat_bubble_outline_rounded) : null,
          title: const Text('复制 AI 提示词'),
          subtitle: Text(
            h.api == null
                ? '先开启本机 API，再复制给电脑上的 AI'
                : '粘贴给 Codex、DSH 或 ZCode，先查询收件名。提示词不含令牌。',
          ),
          trailing: const Icon(Icons.copy_rounded),
          iconColor: h.api != null ? blue : null,
          onTap: h.api == null
              ? null
              : () => guard(
                  () =>
                      copy(messageHubPrompt, feedback: '提示词已复制，粘贴到本机 AI 对话框即可'),
                ),
        ),
        if (h.api != null) ...[
          ListTile(
            leading: split ? const Icon(Icons.key_rounded) : null,
            title: const Text('复制访问令牌'),
            subtitle: const Text('仅在可信的本机密码输入框中使用，请勿粘贴到聊天里'),
            trailing: const Icon(Icons.copy),
            onTap: () => copy(h.localToken),
          ),
        ],
        if (split || h.api != null) ...[
          if (split) ...[
            const Divider(),
            accountSection('允许发送的会话', trailing: '收件名'),
          ] else
            caption('允许发送的会话 · 点击配置收件名'),
          if (split || h.aliases.isEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
              child: Text(
                h.rooms.isEmpty
                    ? '先添加好友或加入群聊，再为 AI 设置收件名。'
                    : h.api == null
                    ? '开启本机 API 后，可以为好友或群聊配置收件名。'
                    : h.aliases.isEmpty
                    ? '先点下方会话设置收件名，例如 K80。之后就可以对 AI 说「把这份文件发给 K80」。'
                    : '点击会话修改收件名，清空收件名即可撤销授权。',
                style: const TextStyle(fontSize: 13, color: muted),
              ),
            ),
          for (final r in h.rooms)
            ListTile(
              enabled: h.api != null,
              leading: avatar(r, size: split ? 36 : 44),
              title: Text(
                h.label(r),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth:
                      MediaQuery.sizeOf(context).width * (split ? .19 : .35),
                ),
                child: Tooltip(
                  message: h.aliases[r['id']] ?? '',
                  child: Text(
                    h.aliases[r['id']] ?? '未授权',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: split
                        ? TextStyle(
                            fontSize: 13,
                            color:
                                h.api != null && h.aliases.containsKey(r['id'])
                                ? blue
                                : muted,
                          )
                        : null,
                  ),
                ),
              ),
              onTap: h.api == null ? null : () => setAlias(r),
            ),
        ],
      ],
    ];
    final quit = <Widget>[
      if (Platform.isWindows) ...[
        const Divider(),
        ListTile(
          leading: Icon(
            split ? Icons.logout_rounded : Icons.power_settings_new,
          ),
          title: const Text('退出 Message Hub'),
          onTap: () => windowManager.destroy(),
        ),
      ],
    ];
    if (!split) {
      return ListView(
        key: const PageStorageKey('account'),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        children: [
          ...profile,
          if (Platform.isWindows) ...[
            const Divider(),
            caption('本机 AI'),
            ...ai,
            ...quit,
          ],
          const SizedBox(height: 24),
          const Center(
            child: Text(
              'Message Hub  $appVersion',
              style: TextStyle(fontSize: 12, color: muted),
            ),
          ),
        ],
      );
    }
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          flex: 46,
          child: accountPane(
            '我',
            [...profile, ...quit],
            action: TextButton.icon(
              onPressed: qr,
              icon: const Icon(Icons.qr_code_rounded, size: 20),
              label: const Text('我的二维码'),
            ),
          ),
        ),
        const VerticalDivider(),
        Expanded(flex: 54, child: accountPane('本机 AI', ai)),
      ],
    );
  }

  Widget accountSection(String title, {String? trailing}) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 23, 16, 8),
    child: Row(
      children: [
        Expanded(
          child: Text(
            title,
            style: const TextStyle(
              fontSize: 16,
              color: ink,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
        if (trailing != null)
          Text(trailing, style: const TextStyle(fontSize: 13, color: muted)),
      ],
    ),
  );

  Widget accountPane(String title, List<Widget> items, {Widget? action}) {
    final inset = (MediaQuery.sizeOf(context).width * .025).clamp(20.0, 48.0);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(inset, 14, inset - 8, 12),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  style: const TextStyle(
                    fontSize: 22,
                    fontWeight: FontWeight.w700,
                    letterSpacing: -.4,
                  ),
                ),
              ),
              SizedBox(height: 48, child: action),
            ],
          ),
        ),
        const Divider(),
        Expanded(
          child: ListTileTheme(
            data: const ListTileThemeData(
              iconColor: blue,
              titleTextStyle: TextStyle(
                fontFamily: 'Microsoft YaHei UI',
                fontSize: 15,
                fontWeight: FontWeight.w500,
                color: ink,
              ),
              subtitleTextStyle: TextStyle(
                fontFamily: 'Microsoft YaHei UI',
                fontSize: 13,
                color: muted,
                height: 1.55,
              ),
              contentPadding: EdgeInsets.symmetric(horizontal: 16, vertical: 4),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.all(Radius.circular(10)),
              ),
            ),
            child: ListView(
              primary: false,
              key: PageStorageKey('account-$title'),
              padding: EdgeInsets.fromLTRB(inset - 16, 12, inset - 16, 28),
              children: items,
            ),
          ),
        ),
      ],
    );
  }
}
