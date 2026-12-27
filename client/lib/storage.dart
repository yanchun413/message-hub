part of 'hub.dart';

/// Each Windows identity has a small location record in its original support
/// folder. Profile snapshots are committed before changing that record.
class DesktopStorage {
  DesktopStorage({
    required this.install,
    required this.support,
    required this.device,
  });
  final Directory install, support;
  final String device;

  Directory get legacy => Directory(paths.join(support.path, device));
  Directory get preferred =>
      Directory(paths.join(install.path, 'MessageHubData'));
  Directory get fallback =>
      Directory(paths.join(support.path, 'MessageHubData'));
  File get _record => File(paths.join(legacy.path, 'storage.json'));
  Directory profile(Directory base) =>
      Directory(paths.join(base.path, 'Profiles', device));
  Directory downloads(Directory base) =>
      Directory(paths.join(base.path, 'Downloads'));
  File state(Directory base) =>
      File(paths.join(profile(base).path, 'state.json'));
  final _known = <String>{};
  Directory? active;

  void _check(Directory dir) {
    dir.createSync(recursive: true);
    final probe = File(paths.join(dir.path, '.mh-${uid.v4()}.tmp'));
    probe.createSync(exclusive: true);
    try {
      probe.writeAsStringSync('ok', flush: true);
    } finally {
      probe.deleteSync();
    }
  }

  void prepare(Directory base) {
    if (!paths.isAbsolute(base.path)) throw Exception('请选择完整目录');
    for (final previous in _known) {
      final protected = paths.join(previous, 'Profiles');
      if (paths.equals(protected, base.path) ||
          paths.isWithin(protected, base.path)) {
        throw Exception('不能选择应用内部的个人资料或缓存目录');
      }
    }
    if (state(base).existsSync() &&
        !_known.any((path) => paths.equals(path, base.path))) {
      throw Exception('此目录已有其他存储记录，请选择新目录，原数据不会被覆盖');
    }
    _check(profile(base));
    _check(downloads(base));
  }

  Directory defaultBase() {
    try {
      prepare(preferred);
      return preferred;
    } on FileSystemException {
      prepare(fallback);
      return fallback;
    }
  }

  // Never replace a temporarily offline profile with an empty one.
  Directory? previous() {
    if (!_record.existsSync()) return null;
    final record = jsonDecode(_record.readAsStringSync());
    final base = Directory(record['base']);
    _known.addAll(List<String>.from(record['locations']));
    if (!_known.contains(base.path) || !state(base).existsSync()) {
      throw FileSystemException('找不到原存储目录', base.path);
    }
    prepare(base);
    active = base;
    return base;
  }

  void commit(Directory base, String snapshot) {
    legacy.createSync(recursive: true);
    prepare(base);
    final file = state(base);
    final locations = {..._known, base.path};
    _writeAtomic(file, snapshot, flush: true);
    _writeAtomic(
      _record,
      jsonEncode({'base': base.path, 'locations': locations.toList()}),
      flush: true,
    );
    _known.add(base.path);
    active = base;
  }

  bool ownsUpload(String file) {
    final parent = paths.dirname(file);
    return paths.equals(parent, legacy.path) ||
        _known.any(
          (path) => paths.equals(parent, profile(Directory(path)).path),
        );
  }
}

void _writeAtomic(File file, String data, {bool flush = false}) {
  final tmp = File('${file.path}.new');
  tmp.writeAsStringSync(data, flush: flush);
  tmp.renameSync(file.path);
}
