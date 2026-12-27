part of 'main.dart';

bool imageName(String name) => const {
  '.png',
  '.jpg',
  '.jpeg',
  '.webp',
  '.gif',
  '.bmp',
  '.avif',
  '.heic',
  '.heif',
}.contains(p.extension(name).toLowerCase());

bool isPicture(Obj m) =>
    m['file'] != null && (m['type'] == 'image' || imageName(m['text']));
bool expiredFile(Obj m) => m['file'] != null && m['expires'] <= seconds();

class _PictureTile extends StatefulWidget {
  const _PictureTile({
    super.key,
    required this.h,
    required this.message,
    required this.open,
  });
  final Hub h;
  final Obj message;
  final VoidCallback open;
  @override
  State<_PictureTile> createState() => _PictureTileState();
}

class _PictureTileState extends State<_PictureTile> {
  late final request = widget.h.picture(widget.message);
  @override
  Widget build(BuildContext context) {
    final fallback = Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.broken_image_outlined, color: muted),
          const SizedBox(height: 6),
          Text(
            widget.message['text'],
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
          ),
          const Text('点击重新预览', style: TextStyle(color: blue, fontSize: 12)),
        ],
      ),
    );
    return Semantics(
      label: '预览图片 ${widget.message["text"]}',
      button: true,
      child: GestureDetector(
        onTap: widget.open,
        behavior: HitTestBehavior.opaque,
        child: ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: ColoredBox(
            color: const Color(0xffe7eff5),
            child: SizedBox(
              width: 195,
              height: 216,
              child: FutureBuilder<File>(
                future: request,
                builder: (ctx, snapshot) {
                  if (snapshot.hasError) return fallback;
                  if (!snapshot.hasData) {
                    return const Center(
                      child: SizedBox.square(
                        dimension: 20,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                    );
                  }
                  return Image.file(
                    snapshot.requireData,
                    cacheWidth: 480,
                    fit: BoxFit.cover,
                    alignment: Alignment.topCenter,
                    errorBuilder: (_, _, _) => fallback,
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );
  }
}

extension _MessageActions on _HomeState {
  Widget messageRow(Obj m, Obj room) {
    final child = bubble(m, room);
    if (!selecting) return child;
    final checked = selectedMessages.contains(m['id']);
    final expired = expiredFile(m);
    return InkWell(
      onTap: expired ? null : () => selectMessage(m),
      borderRadius: BorderRadius.circular(12),
      child: ColoredBox(
        color: checked ? pale : Colors.transparent,
        child: Row(
          children: [
            Checkbox(
              value: checked,
              onChanged: expired ? null : (_) => selectMessage(m),
            ),
            Expanded(child: IgnorePointer(child: child)),
          ],
        ),
      ),
    );
  }

  Widget selectionBar(List<Obj> rows) {
    final selected = rows.reversed
        .where((m) => selectedMessages.contains(m['id']))
        .toList();
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
      child: Row(
        children: [
          TextButton(onPressed: () => selectMessage(), child: const Text('取消')),
          Expanded(
            child: Text('已选 ${selected.length} 条', textAlign: TextAlign.center),
          ),
          FilledButton.icon(
            onPressed: selected.isEmpty
                ? null
                : () => forwardMessages(selected),
            icon: const Icon(Icons.shortcut_rounded, size: 19),
            label: const Text('转发'),
          ),
        ],
      ),
    );
  }

  Widget textMenu(BuildContext ctx, EditableTextState state, Obj m) {
    final selection = state.textEditingValue.selection;
    void run(VoidCallback action) {
      state.hideToolbar();
      action();
    }

    return AdaptiveTextSelectionToolbar.buttonItems(
      anchors: state.contextMenuAnchors,
      buttonItems: [
        ContextMenuButtonItem(
          label: '复制',
          onPressed: () => run(() => copy(m['text'])),
        ),
        if (selection.isValid && !selection.isCollapsed)
          ContextMenuButtonItem(
            label: '复制选中文字',
            onPressed: () => run(() => copy(selection.textInside(m['text']))),
          ),
        ContextMenuButtonItem(
          label: '转发',
          onPressed: () => run(() => forwardMessages([m])),
        ),
        ContextMenuButtonItem(
          label: '多选',
          onPressed: () => run(() => selectMessage(m)),
        ),
      ],
    );
  }

  Future<void> messageMenu(
    Obj m,
    Offset point, {
    bool allowSelect = true,
    bool viewing = false,
  }) async {
    if (selecting) return;
    final file = m['file'] != null;
    final expired = expiredFile(m);
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox;
    PopupMenuItem<String> entry(String op, IconData icon, String label) =>
        PopupMenuItem(
          value: op,
          height: 44,
          child: Row(
            children: [
              Icon(icon, size: 19, color: blue),
              const SizedBox(width: 12),
              Text(label),
            ],
          ),
        );
    final op = await showMenu<String>(
      context: context,
      popUpAnimationStyle: MediaQuery.disableAnimationsOf(context)
          ? AnimationStyle.noAnimation
          : const AnimationStyle(
              duration: Duration(milliseconds: 95),
              reverseDuration: Duration(milliseconds: 75),
            ),
      position: RelativeRect.fromSize(
        overlay.globalToLocal(point) & const Size(1, 1),
        overlay.size,
      ),
      items: [
        if (file && !expired && !viewing)
          entry('preview', Icons.visibility_outlined, '预览'),
        if (!expired) entry('copy', Icons.copy_rounded, '复制'),
        if (!expired) entry('forward', Icons.shortcut_rounded, '转发'),
        if (allowSelect && !expired)
          entry('multi', Icons.checklist_rounded, '多选'),
        if (file && !expired) entry('save', Icons.download_rounded, '保存文件'),
        if (file) entry('name', Icons.title_rounded, '复制文件名'),
      ],
    );
    if (!mounted || op == null) return;
    if (viewing && (op == 'forward' || op == 'save')) Navigator.pop(context);
    switch (op) {
      case 'preview':
        await previewFile(m);
      case 'copy':
        await copyMessage(m);
      case 'name':
        await copy(m['text']);
      case 'save':
        await receive(m);
      case 'forward':
        await forwardMessages([m]);
      case 'multi':
        focus.unfocus();
        selectMessage(m);
    }
  }

  Future<void> copyMessage(Obj m) => guard(() async {
    if (m['file'] == null) return copy(m['text']);
    if (expiredFile(m)) throw Exception('附件已过期');
    if ((m['size'] as int) > 5000000 &&
        !await confirm(
          '复制文件？',
          '将缓存 ${sizeOf(m["size"])} 的文件，再复制到剪贴板。',
          ok: '复制',
        )) {
      return;
    }
    final file = await h.cached(m);
    final args = <String, dynamic>{'path': file.path};
    if (Platform.isWindows && isPicture(m) && m['size'] <= 50000000) {
      try {
        final buffer = await ui.ImmutableBuffer.fromFilePath(file.path);
        try {
          final descriptor = await ui.ImageDescriptor.encoded(buffer);
          try {
            if (descriptor.width * descriptor.height <= 20000000) {
              final codec = await descriptor.instantiateCodec();
              try {
                final frame = await codec.getNextFrame();
                try {
                  final bytes = await frame.image.toByteData(
                    format: ui.ImageByteFormat.rawStraightRgba,
                  );
                  if (bytes != null) {
                    args.addAll({
                      'rgba': bytes.buffer.asUint8List(),
                      'width': frame.image.width,
                      'height': frame.image.height,
                    });
                  }
                } finally {
                  frame.image.dispose();
                }
              } finally {
                codec.dispose();
              }
            }
          } finally {
            descriptor.dispose();
          }
        } finally {
          buffer.dispose();
        }
      } catch (_) {
        /* File copy remains available for unsupported codecs. */
      }
    }
    try {
      await const MethodChannel('net.messagehub/files')
          .invokeMethod<void>('copy', args);
    } on PlatformException {
      throw Exception('剪贴板暂不可用，请重试');
    }
    toast(args.containsKey('rgba') ? '已复制图片和原文件' : '已复制文件');
  });

  Future<void> previewFile(Obj m) async {
    if (expiredFile(m)) return toast('文件已过期');
    final image = isPicture(m);
    if (image) {
      await showDialog<void>(
        context: context,
        useSafeArea: false,
        barrierColor: Colors.black,
        builder: (ctx) => _PictureViewer(
          hub: h,
          message: m,
          copy: () => copyMessage(m),
          forward: () {
            Navigator.pop(ctx);
            forwardMessages([m]);
          },
          save: () {
            Navigator.pop(ctx);
            receive(m);
          },
          menu: (point) =>
              messageMenu(m, point, viewing: true, allowSelect: false),
        ),
      );
      return;
    }
    final text = const {
      '.txt',
      '.log',
      '.csv',
      '.md',
      '.json',
      '.yaml',
      '.xml',
      '.dart',
      '.py',
      '.js',
      '.html',
      '.css',
    }.contains(p.extension(m['text']).toLowerCase());
    final supported = text && m['size'] <= 2000000;
    final content = supported ? h.cached(m) : null;
    Widget note(String value) => Center(
      child: Padding(
        padding: const EdgeInsets.all(22),
        child: Text(value, textAlign: TextAlign.center),
      ),
    );
    await showDialog<void>(
      context: context,
      builder: (ctx) => Dialog(
        insetPadding: EdgeInsets.all(wide ? 36 : 10),
        clipBehavior: Clip.antiAlias,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1020, maxHeight: 850),
          child: Column(
            children: [
              Row(
                children: [
                  const SizedBox(width: 16),
                  Expanded(
                    child: Text(
                      m['text'],
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                  ),
                  IconButton(
                    tooltip: '关闭预览',
                    onPressed: () => Navigator.pop(ctx),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
              const Divider(),
              Expanded(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onSecondaryTapUp: (_) => copyMessage(m),
                  child: content == null
                      ? note('此文件暂不支持内容预览，可保存到本机查看。')
                      : FutureBuilder<File>(
                          future: content,
                          builder: (context, snap) {
                            if (snap.hasError) {
                              return note('附件加载失败，请检查网络和文件有效期。');
                            }
                            if (!snap.hasData) {
                              return const Center(
                                child: CircularProgressIndicator(),
                              );
                            }
                            final f = snap.requireData;
                            return FutureBuilder<String>(
                              future: f.readAsString(
                                encoding: const Utf8Codec(allowMalformed: true),
                              ),
                              builder: (_, data) {
                                if (data.hasError) return note('无法读取文本');
                                if (!data.hasData) {
                                  return const Center(
                                    child: CircularProgressIndicator(),
                                  );
                                }
                                return SingleChildScrollView(
                                  padding: const EdgeInsets.all(18),
                                  child: SelectableText(data.requireData),
                                );
                              },
                            );
                          },
                        ),
                ),
              ),
              const Divider(),
              Row(
                children: [
                  const SizedBox(width: 14),
                  Expanded(
                    child: Text(
                      sizeOf(m['size']),
                      style: const TextStyle(color: muted, fontSize: 13),
                    ),
                  ),
                  TextButton(
                    onPressed: () => copyMessage(m),
                    child: const Text('复制'),
                  ),
                  TextButton(
                    onPressed: () {
                      Navigator.pop(ctx);
                      forwardMessages([m]);
                    },
                    child: const Text('转发'),
                  ),
                  TextButton(
                    onPressed: () {
                      Navigator.pop(ctx);
                      receive(m);
                    },
                    child: const Text('保存'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> forwardMessages(List<Obj> messages) => guard(() async {
    if (messages.any(expiredFile)) throw Exception('选中内容含已过期附件，请重新选择');
    final targets = <String>{};
    final rooms = h.rooms;
    final original = current;
    var query = '';
    final approval = messages.any((m) => (m['size'] ?? 0) > 500000000);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, update) {
          final choices = rooms
              .where(
                (r) =>
                    h.label(r).toLowerCase().contains(query) ||
                    (h.aliases[r['id']] ?? '')
                        .toString()
                        .toLowerCase()
                        .contains(query),
              )
              .toList();
          final total = targets.length * messages.length;
          return AlertDialog(
            insetPadding: const EdgeInsets.symmetric(
              horizontal: 16,
              vertical: 20,
            ),
            title: Text('转发 ${messages.length} 条消息'),
            content: SizedBox(
              width: 400,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  TextField(
                    decoration: const InputDecoration(
                      hintText: '搜索好友或群聊',
                      prefixIcon: Icon(Icons.search),
                    ),
                    onChanged: (v) =>
                        update(() => query = v.trim().toLowerCase()),
                  ),
                  const SizedBox(height: 10),
                  if (targets.isNotEmpty)
                    Text(
                      '已选 · ${rooms.where((r) => targets.contains(r["id"])).map(h.label).join("、")}',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: blue, fontSize: 13),
                    ),
                  Flexible(
                    child: SizedBox(
                      height: 320,
                      child: choices.isEmpty
                          ? const Center(child: Text('没有匹配的会话'))
                          : ListView.builder(
                              itemCount: choices.length,
                              itemBuilder: (ctx, i) {
                                final r = choices[i], id = r['id'] as String;
                                final peer = r['group']
                                    ? '群聊 · ${r["members"].length} 位成员'
                                    : '${h.devices[h.other(r)]?["platform"] ?? ""} · ${h.other(r).split("-").first}';
                                return CheckboxListTile(
                                  contentPadding: EdgeInsets.zero,
                                  secondary: avatar(r, size: 36),
                                  title: Text(
                                    h.label(r),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  subtitle: Text(
                                    [
                                      if (id == original) '当前会话',
                                      peer,
                                      if (h.aliases[id] != null) h.aliases[id],
                                    ].join(' · '),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  value: targets.contains(id),
                                  onChanged: (yes) => update(() {
                                    if (yes == true) {
                                      targets.add(id);
                                    } else {
                                      targets.remove(id);
                                    }
                                  }),
                                );
                              },
                            ),
                    ),
                  ),
                  if (messages.any((m) => m['file'] != null))
                    Text(
                      '附件沿用原到期时间。${approval ? "超过 500 MB 需重新审批。" : ""}',
                      style: const TextStyle(color: muted, fontSize: 12),
                    ),
                  if (total > 100)
                    const Text(
                      '每批最多发送 100 条，请减少所选消息或会话。',
                      style: TextStyle(color: Colors.red),
                    ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: total == 0 || total > 100
                    ? null
                    : () => Navigator.pop(ctx, true),
                child: Text(
                  targets.isEmpty ? '发送' : '发送给 ${targets.length} 个会话',
                ),
              ),
            ],
          );
        },
      ),
    );
    if (ok != true || !mounted) return;
    final result = await h.call('forward', {
      'key': uid.v4(),
      'rooms': targets.toList(),
      'messages': messages.map((m) => m['id']).toList(),
    });
    if (!mounted) return;
    final waiting = result['pending'].length;
    if (selecting && current == original) selectMessage();
    toast('已转发 ${result["sent"]} 条${waiting > 0 ? "，另有 $waiting 条待审批" : ""}');
    await h.sync();
  });
}
