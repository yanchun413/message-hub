import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import 'hub.dart';
import 'motion.dart';

const _sky = Color(0xff026da9), _pale = Color(0xffe4f5ff);
String _clock(int t) {
  final d = DateTime.fromMillisecondsSinceEpoch(t * 1000);
  return '${d.month}月${d.day}日 ${d.hour.toString().padLeft(2, "0")}:${d.minute.toString().padLeft(2, "0")}';
}

String _peer(Hub h, Obj c) =>
    c['source_uuid'] == h.me ? c['target_uuid'] : c['source_uuid'];
String _name(Hub h, Obj c) => h.devices[_peer(h, c)]?['name'] ?? '设备';
String _state(Obj c) =>
    const {
      'requested': '等待手机确认',
      'ready': '等待验证',
      'connected': '已连接',
      'disconnected': '已断开',
    }[c['state']] ??
    '已关闭';

Future<void> openConnections(BuildContext context, Hub h) =>
    Navigator.push<void>(
      context,
      detailRoute<void>(context, (_) => ConnectionsPage(h)),
    );

class ConnectionBanner extends StatefulWidget {
  final Hub h;
  const ConnectionBanner(this.h, {super.key});
  @override
  State<ConnectionBanner> createState() => _BannerState();
}

class _BannerState extends State<ConnectionBanner> {
  final shown = <String>{};
  bool presenting = false;
  @override
  Widget build(BuildContext context) {
    final h = widget.h;
    if (!h.online || h.platformName != 'Android') {
      return const SizedBox.shrink();
    }
    final rows = h.sharing.connections.where(h.sharing.live).toList();
    final pending = rows.where((c) => c['state'] == 'requested').toList();
    final active = rows.where((c) => c['state'] == 'connected').length;
    final asking = pending.isNotEmpty;
    if (!asking && active == 0) return const SizedBox.shrink();
    final first = asking
        ? pending.first
        : rows.firstWhere((c) => c['state'] == 'connected');
    if (asking &&
        h.sharing.foreground &&
        h.sharing.loaded &&
        !presenting &&
        ModalRoute.of(context)?.isCurrent == true &&
        shown.add(first['connection_id'])) {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (!mounted ||
            presenting ||
            ModalRoute.of(context)?.isCurrent != true) {
          return;
        }
        presenting = true;
        final open = await showDialog<bool>(
          context: context,
          builder: (c) => AlertDialog(
            title: const Text('收到电脑连接申请'),
            content: Text(
              '${_name(h, first)} 的 ${first["ai_tool"]} 窗口申请连接这台手机。请核对设备和窗口，再选择共享范围。',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(c, false),
                child: const Text('稍后处理'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(c, true),
                child: const Text('查看申请'),
              ),
            ],
          ),
        );
        if (open == true && context.mounted) await openConnections(context, h);
        presenting = false;
      });
    }
    return Material(
      color: _pale,
      child: InkWell(
        onTap: () => openConnections(context, h),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          child: Row(
            children: [
              const Icon(Icons.phonelink_rounded, color: _sky, size: 20),
              const SizedBox(width: 9),
              Expanded(
                child: Text(
                  asking ? '${_name(h, first)} 申请连接手机' : '已连接 $active 个 AI 窗口',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              Text(
                asking ? '查看申请' : '管理连接',
                style: const TextStyle(
                  color: _sky,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class ConnectionsPage extends StatefulWidget {
  final Hub h;
  const ConnectionsPage(this.h, {super.key});
  @override
  State<ConnectionsPage> createState() => _ConnectionsState();
}

class _ConnectionsState extends State<ConnectionsPage> {
  Hub get h => widget.h;
  bool busy = false;
  late final Timer timer;
  @override
  void initState() {
    super.initState();
    timer = Timer.periodic(const Duration(seconds: 20), (_) {
      if (mounted) setState(() {});
    });
    unawaited(h.sync());
  }

  @override
  void dispose() {
    timer.cancel();
    super.dispose();
  }

  Future<void> act(Future<void> Function() fn) async {
    if (busy) return;
    setState(() => busy = true);
    try {
      await fn();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(e is AssistError ? e.message : '操作未完成，请检查连接或重新选择目录'),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<bool> confirm(String title, String text, String action) async =>
      await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: Text(title),
          content: Text(text),
          scrollable: true,
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(c, true),
              child: Text(action),
            ),
          ],
        ),
      ) ??
      false;
  Future<void> approve(Obj c, bool files) async {
    final id = c['connection_id'] as String;
    final folder = files ? await h.sharing.pick() : null;
    if (files && folder == null) return;
    final details = files
        ? '还可浏览并下载「${folder!["name"]}」及子目录中的文件。请求的文件会发到和该电脑的私聊，云端保存 48 小时。'
        : '不开放手机文件。';
    if (!mounted ||
        !await confirm(
          '允许 ${_name(h, c)} 连接？',
          '验证通过后，该窗口可以查询机型、系统版本、电量、内存和存储空间。$details\n\n授权 12 小时，可随时永久关闭。',
          '生成验证码',
        )) {
      if (folder != null) await h.sharing.abandon(id, folder);
      return;
    }
    await h.sharing.allow(id, folder);
  }

  Widget entry(Obj c) {
    final id = c['connection_id'] as String;
    final phone = c['target_uuid'] == h.me;
    final pending = c['state'] == 'requested';
    final pin = phone ? h.sharing.code(id) : null;
    final enabled = !busy && h.online;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  _name(h, c),
                  style: const TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              Text(_state(c), style: const TextStyle(color: _sky)),
            ],
          ),
          const SizedBox(height: 10),
          SelectableText(
            '设备  ${_peer(h, c)}\n${c["ai_tool"]} 窗口  ${c["session_id"]}\n连接 ID  $id',
            style: const TextStyle(
              fontSize: 13,
              height: 1.7,
              color: Color(0xff476479),
            ),
          ),
          const SizedBox(height: 10),
          if (pending)
            Text('申请截止  ${_clock(c["expires"])}')
          else ...[
            Text(
              '${c["files"] ? "状态与共享目录" : "仅运行状态"}${phone && h.sharing.folder(id) != null ? " · ${h.sharing.folder(id)}" : ""}',
            ),
            Text('有效期至 ${_clock(c["expires"])}，重连不延期。'),
          ],
          if (phone && !pending && pin != null) ...[
            const SizedBox(height: 12),
            Container(
              decoration: BoxDecoration(
                color: _pale,
                borderRadius: BorderRadius.circular(12),
              ),
              child: ListTile(
                title: SelectableText(
                  pin,
                  style: const TextStyle(
                    fontSize: 23,
                    letterSpacing: 3,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                subtitle: const Text('仅交给本次申请的 AI 窗口'),
                trailing: IconButton(
                  tooltip: '复制验证码',
                  icon: const Icon(Icons.copy),
                  onPressed: () async {
                    await Clipboard.setData(ClipboardData(text: pin));
                  },
                ),
              ),
            ),
          ],
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              if (phone && pending) ...[
                FilledButton(
                  onPressed: enabled && h.sharing.loaded
                      ? () => act(() => approve(c, true))
                      : null,
                  child: const Text('选择共享目录'),
                ),
                OutlinedButton(
                  onPressed: enabled && h.sharing.loaded
                      ? () => act(() => approve(c, false))
                      : null,
                  child: const Text('仅查看状态'),
                ),
              ],
              if (c['state'] == 'connected')
                OutlinedButton(
                  onPressed: enabled
                      ? () => act(() => h.sharing.close(id, false))
                      : null,
                  child: const Text('临时断开'),
                ),
              TextButton(
                onPressed: !busy
                    ? () => act(() async {
                        if (pending ||
                            await confirm(
                              '永久关闭此连接？',
                              '验证码将失效，再次使用需要重新申请。',
                              '永久关闭',
                            )) {
                          await h.sharing.close(id, true);
                        }
                      })
                    : null,
                child: Text(
                  pending ? (phone ? '拒绝' : '撤销申请') : '永久关闭',
                  style: const TextStyle(color: Color(0xffad302a)),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('手机连接'),
      actions: [
        IconButton(
          onPressed: h.sync,
          icon: const Icon(Icons.refresh),
          tooltip: '刷新',
        ),
      ],
    ),
    body: SafeArea(
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 680),
          child: AnimatedBuilder(
            animation: h,
            builder: (context, _) {
              final rows = h.sharing.connections.where(h.sharing.live).toList();
              return ListView(
                padding: const EdgeInsets.symmetric(
                  horizontal: 20,
                  vertical: 16,
                ),
                children: [
                  Text(
                    h.platformName == 'Android'
                        ? '请保持应用在前台。仅向可信电脑共享目录，连接期间可读取目录下的所有文件，不能修改或删除。'
                        : '在本机 API 中为手机好友设置收件名，再由 AI 申请连接。验证码只在手机端显示。',
                    style: const TextStyle(
                      height: 1.6,
                      color: Color(0xff476479),
                    ),
                  ),
                  if (!h.online) const Text('当前离线，请联网后刷新。'),
                  if (busy) const LinearProgressIndicator(),
                  if (rows.isEmpty)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 60),
                      child: Center(child: Text('暂无连接申请或有效连接')),
                    ),
                  for (final c in rows) ...[entry(c), const Divider()],
                ],
              );
            },
          ),
        ),
      ),
    ),
  );
}
