import 'package:flutter/foundation.dart';

import '../net/log.dart';
import 'file_source.dart';

/// State of one file pane: a root folder with inline-expandable subfolders.
class PaneController extends ChangeNotifier {
  PaneController({this.onLog});

  final LogSink? onLog;
  FileSource? _source;
  String _path = '';
  final Map<String, List<FileItem>> _children = {};
  final Set<String> _expanded = {};
  final Map<String, FileItem> _selected = {};
  bool _loading = false;
  String? _error;
  int _generation = 0;
  bool _disposed = false;

  FileSource? get source => _source;
  String get path => _path;
  bool get loading => _loading;
  String? get error => _error;
  List<FileItem> get items => _children[_path] ?? const [];
  bool isExpanded(FileItem item) => _expanded.contains(item.path);
  bool isSelected(FileItem item) => _selected.containsKey(item.path);

  /// Selected items, leaving out those inside another selected folder.
  List<FileItem> get selection => [
    for (final item in _selected.values)
      if (!_selected.values.any(
        (other) =>
            other.isDirectory && _source!.isWithin(other.path, item.path),
      ))
        item,
  ];

  /// Visible rows with their indentation depth.
  List<(FileItem, int)> get rows {
    final result = <(FileItem, int)>[];
    void visit(String folder, int depth) {
      for (final item in _children[folder] ?? const <FileItem>[]) {
        result.add((item, depth));
        if (_expanded.contains(item.path)) visit(item.path, depth + 1);
      }
    }

    visit(_path, 0);
    return result;
  }

  Future<void> attach(FileSource source, String path) {
    detach();
    _source = source;
    return open(path);
  }

  void detach() {
    _generation++;
    _source = null;
    _path = '';
    _children.clear();
    _expanded.clear();
    _selected.clear();
    _loading = false;
    _error = null;
    _changed();
  }

  /// Makes [path] the root folder. On failure the current one stays open.
  Future<void> open(String path) => _load(path, () async {
    final items = await _source!.list(path);
    return () {
      _path = path;
      _children
        ..clear()
        ..[path] = items;
      _expanded.clear();
      _selected.clear();
    };
  });

  Future<void> up() => open(_source!.parent(_path));

  Future<void> refresh() => _load(_path, () async {
    final source = _source!;
    final root = _path;
    final loaded = {root: await source.list(root)};
    for (final folder in _expanded.toList()) {
      try {
        loaded[folder] = await source.list(folder);
      } on Object {
        // Removed or unreadable by now; shown collapsed.
      }
    }
    return () {
      _children
        ..clear()
        ..addAll(loaded);
      _expanded.retainAll(loaded.keys);
      final visible = {for (final (item, _) in rows) item.path: item};
      _selected.removeWhere((path, _) => !visible.containsKey(path));
      _selected.updateAll((path, _) => visible[path]!);
    };
  });

  Future<void> toggle(FileItem item) async {
    if (_expanded.remove(item.path)) {
      _selected.removeWhere((path, _) => _source!.isWithin(item.path, path));
      _changed();
      return;
    }
    await _load(item.path, () async {
      final items = await _source!.list(item.path);
      return () {
        _children[item.path] = items;
        _expanded.add(item.path);
      };
    });
  }

  void select(FileItem item, {bool additive = false}) {
    if (!additive) {
      _selected
        ..clear()
        ..[item.path] = item;
    } else if (_selected.remove(item.path) == null) {
      _selected[item.path] = item;
    }
    _changed();
  }

  void clearSelection() {
    if (_selected.isEmpty) return;
    _selected.clear();
    _changed();
  }

  Future<void> createFolder(String name) async {
    await _source!.createFolder(_source!.join(_path, name));
    await refresh();
  }

  /// Runs [action] and applies its result unless a newer load superseded it.
  /// Failures, such as protected system folders, are shown and logged.
  Future<void> _load(
    String path,
    Future<VoidCallback> Function() action,
  ) async {
    if (_source == null) return;
    final generation = ++_generation;
    _loading = true;
    _error = null;
    _changed();
    VoidCallback? apply;
    String? error;
    try {
      apply = await action();
    } on Object catch (e) {
      error = describeError(e);
    }
    if (generation != _generation) return;
    _loading = false;
    _error = error;
    if (error != null) onLog?.call(LogEntry('$path: $error', LogLevel.error));
    apply?.call();
    _changed();
  }

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
