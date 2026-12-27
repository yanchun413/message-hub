import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as hash;
import 'package:cryptography/cryptography.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:window_manager/window_manager.dart';

import 'hub.dart';

const appVersion = '0.4.6', appBuild = 13;
const updateHost = 'message.example.com';
const releaseKey = 'dtNmrCmFTIt+5YnM95ZDOKPKK2HAVC3U9sE4wTft69c=';
String get targetOS => Platform.isWindows ? 'windows' : 'android';

class Release {
  final String platform, version, sha, notes;
  final int build, size;
  const Release(
    this.platform,
    this.version,
    this.build,
    this.size,
    this.sha,
    this.notes,
  );
  static Future<Release> verified(
    Obj json,
    String target, {
    String publicKey = releaseKey,
  }) async {
    final r = Release(
      json['platform'],
      json['version'],
      json['build'],
      json['size'],
      json['sha256'],
      json['notes'],
    );
    if (r.platform != target ||
        !['windows', 'android'].contains(target) ||
        !RegExp(r'^\d+\.\d+\.\d+$').hasMatch(r.version) ||
        r.build < 1 ||
        r.size < 1 ||
        r.size > 500000000 ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(r.sha) ||
        r.notes.length > 1000) {
      throw const FormatException();
    }
    final key = SimplePublicKey(
      base64Decode(publicKey),
      type: KeyPairType.ed25519,
    );
    final data = utf8.encode(
      [
        'MessageHub-v1',
        target,
        r.version,
        r.build,
        r.size,
        r.sha,
        r.notes,
      ].join('\n'),
    );
    if (!await Ed25519().verify(
      data,
      signature: Signature(base64Decode(json['signature']), publicKey: key),
    )) {
      throw const FormatException();
    }
    return r;
  }

  bool get newer => build > appBuild;
  String get fileName =>
      'MessageHub-$build.${platform == "windows" ? "exe" : "apk"}';
  File destination(Directory cache) =>
      File(p.join(cache.path, 'message_hub_updates', fileName));
  Uri get url => Uri.https(updateHost, '/downloads/$platform/$build');
  Future<bool> matches(File f) async =>
      await f.exists() &&
      await f.length() == size &&
      (await hash.sha256.bind(f.openRead()).first).toString() == sha;
}

Future<Release> checkVersion() async {
  final c = HttpClient()..connectionTimeout = const Duration(seconds: 8);
  try {
    final req = await c.getUrl(Uri.https(updateHost, '/api/updates/$targetOS'));
    req.followRedirects = false;
    final res = await req.close().timeout(const Duration(seconds: 10));
    if (res.statusCode != 200 || res.contentLength > 16384) {
      throw const HttpException('check');
    }
    final bytes = <int>[];
    await for (final block in res.timeout(const Duration(seconds: 10))) {
      if (bytes.length + block.length > 16384) {
        throw const FormatException();
      }
      bytes.addAll(block);
    }
    return await Release.verified(jsonDecode(utf8.decode(bytes)), targetOS);
  } finally {
    c.close(force: true);
  }
}

Future<Release>? _lastCheck;
void checkOnOpen() {
  _lastCheck ??= checkVersion();
  _lastCheck!.then<void>((_) {}, onError: (Object _) {});
}

class UpdateTile extends StatefulWidget {
  final Hub hub;
  const UpdateTile(this.hub, {super.key});
  @override
  State<UpdateTile> createState() => _UpdateTileState();
}

class _UpdateTileState extends State<UpdateTile> {
  bool busy = false;
  String? status;
  Future<void> check() async {
    setState(() {
      busy = true;
      status = null;
    });
    Release? release;
    try {
      release = await (_lastCheck = checkVersion());
      if (!release.newer) {
        status = '已是最新版本';
      }
    } catch (_) {
      status = '检查失败，请确认网络后重试';
    }
    if (!mounted) {
      return;
    }
    setState(() => busy = false);
    if (release != null && release.newer) {
      final item = release;
      await showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => UpdateDialog(item, widget.hub),
      );
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<Release>(
    future: _lastCheck,
    builder: (context, s) {
      final newer = s.data?.newer ?? false;
      return ListTile(
        leading: const Icon(Icons.system_update_alt_rounded),
        title: Text(newer ? '发现新版本 ${s.data!.version}' : '检查更新'),
        subtitle: Text(
          busy ? '正在检查最新版本…' : status ?? '当前版本 $appVersion · 手动下载安装',
        ),
        trailing: busy
            ? const SizedBox.square(
                dimension: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : const Icon(Icons.chevron_right_rounded),
        onTap: busy ? null : check,
      );
    },
  );
}

class UpdateDialog extends StatefulWidget {
  final Release release;
  final Hub hub;
  const UpdateDialog(this.release, this.hub, {super.key});
  @override
  State<UpdateDialog> createState() => _UpdateDialogState();
}

class _UpdateDialogState extends State<UpdateDialog> {
  Release get r => widget.release;
  File? ready;
  HttpClient? client;
  int received = 0;
  bool installing = false;
  bool offerLink = false;
  String? hint;
  @override
  void dispose() {
    client?.close(force: true);
    super.dispose();
  }

  Future<void> download() async {
    final c = HttpClient()..connectionTimeout = const Duration(seconds: 12);
    setState(() {
      client = c;
      received = 0;
      hint = null;
    });
    File? partial;
    try {
      final f = r.destination(await getTemporaryDirectory());
      await f.parent.create(recursive: true);
      if (await r.matches(f)) {
        ready = f;
        return;
      }
      final tmp = File('${f.path}.${uid.v4()}.part');
      partial = tmp;
      final req = await c.getUrl(r.url);
      req.followRedirects = false;
      final res = await req.close().timeout(const Duration(seconds: 20));
      if (res.statusCode != 200 || res.contentLength != r.size) {
        throw const HttpException('package');
      }
      final sink = tmp.openWrite();
      try {
        await sink.addStream(
          res.timeout(const Duration(seconds: 45)).map((chunk) {
            if (!mounted || received + chunk.length > r.size) {
              throw const FormatException();
            }
            setState(() => received += chunk.length);
            return chunk;
          }),
        );
      } finally {
        await sink.close();
      }
      if (!await r.matches(tmp)) {
        throw const FormatException();
      }
      if (!mounted) {
        return;
      }
      ready = await tmp.rename(f.path);
      partial = null;
    } on FormatException {
      hint = '安装包校验失败，已阻止安装。请重新下载。';
    } catch (_) {
      hint = '下载未完成，请检查网络和存储空间后重试。';
    } finally {
      c.close(force: true);
      if (partial != null) {
        try {
          await partial.delete();
        } on FileSystemException {
          /* already gone */
        }
      }
      if (mounted) {
        setState(() => client = null);
      }
    }
  }

  Future<void> install() async {
    final f = ready!;
    setState(() {
      installing = true;
      offerLink = false;
      hint = null;
    });
    try {
      if (!await r.matches(f)) {
        ready = null;
        hint = '安装包已变更，请重新下载。';
        return;
      }
      if (!mounted) {
        return;
      }
      if (Platform.isWindows) {
        if (widget.hub.downloads.isNotEmpty ||
            widget.hub.jobs.values.any((j) => j['status'] == 'uploading')) {
          hint = '文件正在传输，请在传输结束后安装。';
          return;
        }
        await Process.start(f.path, const [], mode: ProcessStartMode.detached);
        await windowManager.destroy();
      } else {
        final opened = await const MethodChannel('net.messagehub/updates')
            .invokeMethod<bool>('install', {'path': f.path});
        hint = opened == true ? '请在系统安装界面确认更新。' : '如需安装，请允许此来源，返回后再次点击安装。';
      }
    } on PlatformException catch (e) {
      if (e.code == 'path' || e.code == 'package') {
        ready = null;
        try {
          await f.delete();
        } on FileSystemException {
          // The OS may have already cleared the update cache.
        }
      }
      hint = e.message ?? '无法打开系统安装程序，请用浏览器下载并覆盖安装。';
      offerLink = Platform.isAndroid;
    } catch (_) {
      hint = '无法打开安装程序，请从官网下载安装。';
      offerLink = Platform.isAndroid;
    } finally {
      if (mounted) {
        setState(() => installing = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final busy = client != null;
    return PopScope(
      canPop: !installing,
      child: AlertDialog(
        title: Text('更新到 ${r.version}'),
        scrollable: true,
        content: SizedBox(
          width: 360,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '当前 $appVersion   ·   ${sizeOf(r.size)}',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: 16),
              Text(r.notes),
              if (busy) ...[
                const SizedBox(height: 20),
                LinearProgressIndicator(value: received / r.size),
                const SizedBox(height: 6),
                Text(
                  received == r.size
                      ? '正在校验安装包…'
                      : '${sizeOf(received)} / ${sizeOf(r.size)}',
                ),
              ],
              if (ready != null) ...[
                const SizedBox(height: 14),
                Text(
                  Platform.isWindows
                      ? '校验通过。安装时将退出 Message Hub，请先保存未发送的内容。'
                      : '校验通过。安装前还需在 Android 系统中确认。',
                ),
              ],
              if (hint != null) ...[const SizedBox(height: 12), Text(hint!)],
              if (offerLink)
                TextButton.icon(
                  icon: const Icon(Icons.link_rounded),
                  label: const Text('复制官方下载链接'),
                  onPressed: () async {
                    await Clipboard.setData(
                      ClipboardData(text: r.url.toString()),
                    );
                    if (mounted) {
                      setState(() => hint = '已复制。请在浏览器中打开，直接覆盖安装，保留原应用和数据。');
                    }
                  },
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: installing ? null : () => Navigator.pop(context),
            child: Text(busy ? '取消下载' : '暂不更新'),
          ),
          if (!busy)
            FilledButton(
              onPressed: installing
                  ? null
                  : ready == null
                  ? download
                  : install,
              child: Text(
                ready == null
                    ? '下载更新'
                    : Platform.isWindows
                    ? '退出并安装'
                    : '安装更新',
              ),
            ),
        ],
      ),
    );
  }
}
