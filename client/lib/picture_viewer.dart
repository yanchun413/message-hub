part of 'main.dart';

/// Participate in Flutter's gesture arena so a drag still scrolls, and a hold
/// cancels the underlying tap before the user releases the finger.
class _MessagePress extends StatelessWidget {
  const _MessagePress({required this.onMenu, required this.child});
  final ValueChanged<Offset> onMenu;
  final Widget child;
  @override
  Widget build(BuildContext context) => GestureDetector(
    onSecondaryTapUp: (d) => onMenu(d.globalPosition),
    child: RawGestureDetector(
      behavior: HitTestBehavior.opaque,
      gestures: {
        LongPressGestureRecognizer:
            GestureRecognizerFactoryWithHandlers<LongPressGestureRecognizer>(
              () => LongPressGestureRecognizer(
                duration: const Duration(milliseconds: 260),
              ),
              (recognizer) {
                recognizer.onLongPressStart = (d) => onMenu(d.globalPosition);
              },
            ),
      },
      child: child,
    ),
  );
}

class _PictureViewer extends StatefulWidget {
  const _PictureViewer({
    required this.hub,
    required this.message,
    required this.save,
    required this.copy,
    required this.forward,
    required this.menu,
  });
  final Hub hub;
  final Obj message;
  final VoidCallback save, copy, forward;
  final ValueChanged<Offset> menu;
  @override
  State<_PictureViewer> createState() => _PictureViewerState();
}

class _PictureViewerState extends State<_PictureViewer> {
  Obj get message => widget.message;
  late Future<File> source = widget.hub.picture(message);
  bool busy = false, failed = false;
  late bool original = message['size'] <= picturePreviewThreshold;
  Future<void> loadOriginal() async {
    if (busy) return;
    if (message['size'] > 128000000) {
      final save = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('保存原图后查看？'),
          content: Text('原图为 ${sizeOf(message["size"])}，请保存到本机后用相册查看。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('保存原图'),
            ),
          ],
        ),
      );
      if (save == true && mounted) widget.save();
      return;
    }
    setState(() {
      busy = true;
      failed = false;
    });
    try {
      final file = await widget.hub.cached(message);
      if (!mounted) return;
      setState(() {
        source = Future.value(file);
        original = true;
      });
    } catch (_) {
      if (mounted) setState(() => failed = true);
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Widget loadError() => Center(
    child: TextButton.icon(
      style: TextButton.styleFrom(foregroundColor: Colors.white),
      icon: const Icon(Icons.refresh_rounded),
      label: Text(original ? '图片无法显示，可保存原文件' : '预览加载失败，点按重试'),
      onPressed: original
          ? widget.save
          : () => setState(() {
              source = widget.hub.picture(message);
            }),
    ),
  );

  Widget originalButton() => ValueListenableBuilder<Map<String, double>>(
    valueListenable: widget.hub.originalProgress,
    builder: (_, values, child) {
      final fraction = values[message['file']] ?? 0.0;
      return TextButton(
        style: TextButton.styleFrom(
          backgroundColor: const Color(0xff303034),
          foregroundColor: Colors.white,
          disabledForegroundColor: Colors.white70,
          minimumSize: const Size(0, 38),
          padding: const EdgeInsets.symmetric(horizontal: 14),
        ),
        onPressed: busy ? null : loadOriginal,
        child: Text(
          busy
              ? '下载中 ${(fraction * 100).round()}%'
              : failed
              ? '重试原图'
              : '查看原图 ${sizeOf(message["size"])}',
          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
        ),
      );
    },
  );

  @override
  Widget build(BuildContext context) => Material(
    color: Colors.black,
    child: SafeArea(
      child: Column(
        children: [
          Align(
            alignment: Alignment.centerLeft,
            child: IconButton(
              tooltip: '关闭预览',
              color: Colors.white,
              onPressed: () => Navigator.pop(context),
              icon: const Icon(Icons.close_rounded),
            ),
          ),
          Expanded(
            child: _MessagePress(
              onMenu: widget.menu,
              child: FutureBuilder<File>(
                future: source,
                builder: (_, snap) {
                  if (snap.hasError) return loadError();
                  if (!snap.hasData) {
                    return const Center(
                      child: CircularProgressIndicator(color: Colors.white),
                    );
                  }
                  final file = snap.requireData;
                  return InteractiveViewer(
                    maxScale: 8,
                    child: Center(
                      child: Image(
                        image: ResizeImage(
                          FileImage(file),
                          width: 4096,
                          height: 4096,
                          policy: ResizeImagePolicy.fit,
                        ),
                        fit: BoxFit.contain,
                        gaplessPlayback: true,
                        errorBuilder: (_, _, _) => loadError(),
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 8, 8, 10),
            child: Row(
              children: [
                Expanded(
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: original
                        ? Text(
                            '原图  ${sizeOf(message["size"])}',
                            style: const TextStyle(
                              color: Colors.white70,
                              fontSize: 13,
                            ),
                          )
                        : originalButton(),
                  ),
                ),
                IconButton(
                  tooltip: '转发',
                  onPressed: widget.forward,
                  icon: const Icon(Icons.shortcut_rounded, color: Colors.white),
                ),
                IconButton(
                  tooltip: '保存原图',
                  onPressed: busy ? null : widget.save,
                  icon: Icon(
                    Icons.file_download_outlined,
                    color: busy ? Colors.white38 : Colors.white,
                  ),
                ),
                IconButton(
                  tooltip: '复制',
                  onPressed: widget.copy,
                  icon: const Icon(
                    Icons.copy_rounded,
                    color: Colors.white,
                    size: 21,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    ),
  );
}
