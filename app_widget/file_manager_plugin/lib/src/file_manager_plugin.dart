import 'dart:async';
import 'dart:math' as math;

import 'package:app_locale/app_locale.dart';
import 'package:flutter/material.dart';
import 'package:terminal_core/terminal_core.dart';
import 'package:file_manager_plugin/src/navigation_breadcrumbs.dart';
import 'package:file_manager_plugin/src/navigation_stack.dart';

class FileManagerPlugin with Plugin {
  FileManagerPlugin({this.initialDirectory});

  final String? initialDirectory;
  late FileSystem fs;

  String? homePath;

  final currentPath = ValueNotifier<String?>(null);

  String? get currentDirectory =>
      currentPath.value == null ? null : fs.path.basename(currentPath.value!);

  final files = ValueNotifier(<FileSystemEntity>[]);

  late final navigationStack = NavigationStack<String>(onNavigate: _onNavigate);

  final _filesCache = <String, List<FileSystemEntity>>{};
  final error = ValueNotifier<Object?>(null);
  final loading = ValueNotifier<bool>(false);
  FileSystem? _ownedFileSystem;
  int _generation = 0;
  int _navigationGeneration = 0;

  Future<void> _fetchFiles() async {
    final fileSystem = _ownedFileSystem;
    final path = currentPath.value;
    if (fileSystem == null || path == null || !mounted || !connected) return;
    final generation = _generation;
    final navigation = ++_navigationGeneration;
    bool isCurrent() =>
        mounted &&
        connected &&
        generation == _generation &&
        navigation == _navigationGeneration;
    files.value = _filesCache[path] ?? [];
    error.value = null;
    loading.value = true;
    try {
      final result = await fileSystem.directory(path).list().toList();
      if (!isCurrent()) return;
      _filesCache[path] = result;
      files.value = result;
    } catch (exception) {
      if (isCurrent()) error.value = exception;
    } finally {
      if (isCurrent()) loading.value = false;
    }
  }

  Future<void> _onNavigate(String path) async {
    if (_ownedFileSystem == null || !mounted || !connected) return;
    currentPath.value = fs.path.normalize(path);
    title.value =
        currentDirectory == null ? null : currentDirectory! + fs.path.separator;
    await _fetchFiles();
  }

  Future<void> goto(String target) async {
    if (_ownedFileSystem == null || !mounted || !connected) return;
    final path = fs.path.isAbsolute(target)
        ? target
        : fs.path
            .normalize(fs.path.join(currentPath.value ?? homePath!, target));
    navigationStack.push(path);
  }

  List<String> get breadcrumbs {
    final path = currentPath.value;
    if (path == null) return [];
    final parts = fs.path.split(path);
    return parts;
  }

  bool get canGoUp => breadcrumbs.length > 1;

  Future<void> goUp() async {
    if (!canGoUp) return;
    await goto('..');
  }

  Future<void> goHome() async {
    if (homePath == null) return;
    await goto(homePath!);
  }

  @override
  void didMounted() {
    title.value = 'Files';
  }

  @override
  void didConnected() {
    unawaited(_connectFileSystem(++_generation));
  }

  Future<void> _connectFileSystem(int generation) async {
    loading.value = true;
    error.value = null;
    FileSystem? fileSystem;
    try {
      fileSystem = await host.connectFileSystem();
      if (!mounted || !connected || generation != _generation) {
        _closeFileSystem(fileSystem);
        return;
      }
      _ownedFileSystem = fileSystem;
      fs = fileSystem;
      final home = (await fileSystem.directory('.').absolute).path;
      if (!mounted || !connected || generation != _generation) return;
      homePath = home;
      await goto(initialDirectory ?? home);
    } catch (exception) {
      if (identical(_ownedFileSystem, fileSystem)) {
        _ownedFileSystem = null;
        if (fileSystem != null) _closeFileSystem(fileSystem);
      }
      if (mounted && connected && generation == _generation) {
        error.value = exception;
      }
    } finally {
      if (mounted &&
          connected &&
          generation == _generation &&
          currentPath.value == null) {
        loading.value = false;
      }
    }
  }

  @override
  Future<void> closeForAppExit() async {
    _generation++;
    _navigationGeneration++;
    final fileSystem = _ownedFileSystem;
    _ownedFileSystem = null;
    await fileSystem?.close();
  }

  void _closeFileSystem(FileSystem fileSystem) {
    unawaited(Future<void>.sync(fileSystem.close)
        .catchError((Object exception, StackTrace stack) {
      FlutterError.reportError(FlutterErrorDetails(
        exception: exception,
        stack: stack,
        library: 'file_manager_plugin',
      ));
    }));
  }

  void _releaseFileSystem() {
    _generation++;
    _navigationGeneration++;
    final fileSystem = _ownedFileSystem;
    _ownedFileSystem = null;
    if (fileSystem != null) _closeFileSystem(fileSystem);
    homePath = null;
    currentPath.value = null;
    files.value = [];
    _filesCache.clear();
    loading.value = false;
  }

  @override
  void didUnmounted() => _releaseFileSystem();

  @override
  void didDisconnected() => _releaseFileSystem();

  @override
  void onConnectionError(Object error) {
    if (!mounted) return;
    loading.value = false;
    this.error.value = error;
  }

  @override
  Widget build(BuildContext context) {
    return Material(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(height: 40, child: FileListToolbar(this)),
          ValueListenableBuilder(
            valueListenable: loading,
            builder: (context, loading, _) => loading
                ? const LinearProgressIndicator()
                : const SizedBox.shrink(),
          ),
          ValueListenableBuilder(
            valueListenable: error,
            builder: (context, error, _) => error == null
                ? const SizedBox.shrink()
                : Padding(
                    padding: const EdgeInsets.all(8),
                    child: Text('${context.l10n.error}: $error'),
                  ),
          ),
          Expanded(child: FileListView(this)),
          const Divider(),
          SizedBox(height: 30, child: FileListNavigator(this)),
        ],
      ),
    );
  }
}

class FileListToolbar extends StatelessWidget {
  const FileListToolbar(this.plugin, {super.key});

  final FileManagerPlugin plugin;

  NavigationStack<String> get stack => plugin.navigationStack;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder(
      valueListenable: plugin.currentPath,
      builder: (context, currentPath, _) => _buildToolbar(context),
    );
  }

  Widget _buildToolbar(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: Row(
        children: [
          IconButton(
            icon: Icon(Icons.adaptive.arrow_back),
            onPressed: stack.canGoBack ? stack.back : null,
          ),
          const SizedBox(width: 8),
          IconButton(
            icon: Icon(Icons.adaptive.arrow_forward),
            onPressed: stack.canGoForward ? stack.forward : null,
          ),
          const SizedBox(width: 8),
          IconButton(
            icon: const Icon(Icons.arrow_upward),
            onPressed: plugin.canGoUp ? plugin.goUp : null,
          ),
          const SizedBox(width: 8),
          IconButton(
            icon: const Icon(Icons.home),
            onPressed: plugin.homePath == null ? null : plugin.goHome,
          ),
          const SizedBox(width: 16),
          const VerticalDivider(),
          const SizedBox(width: 16),
          Expanded(child: Text(plugin.currentDirectory ?? '')),
          const SizedBox(width: 8),
          IconButton(
            icon: const Icon(Icons.refresh),
            onPressed: () => plugin._fetchFiles(),
          ),
        ],
      ),
    );
  }
}

class FileListNavigator extends StatelessWidget {
  const FileListNavigator(this.plugin, {super.key});

  final FileManagerPlugin plugin;

  NavigationStack<String> get stack => plugin.navigationStack;

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: ValueListenableBuilder(
        valueListenable: plugin.currentPath,
        builder: (context, currentPath, _) {
          return NavigationBreadcrumbs(
            breadcrumbs: plugin.breadcrumbs,
            onTap: (breadcrumbs) {
              plugin.goto(plugin.fs.path.joinAll(breadcrumbs));
            },
          );
        },
      ),
    );
  }
}

class FileListView extends StatefulWidget {
  const FileListView(this.plugin, {super.key});

  final FileManagerPlugin plugin;

  @override
  FileListViewState createState() => FileListViewState();
}

enum _FileSortColumn { name, date }

class FileListViewState extends State<FileListView> {
  FileManagerPlugin get plugin => widget.plugin;

  final TextEditingController _filterController = TextEditingController();
  _FileSortColumn? _sortColumn;
  bool _sortAscending = true;
  bool _showFilter = false;
  String _nameFilter = '';

  @override
  void dispose() {
    _filterController.dispose();
    super.dispose();
  }

  void _toggleSort(_FileSortColumn column) {
    setState(() {
      if (_sortColumn == column) {
        _sortAscending = !_sortAscending;
      } else {
        _sortColumn = column;
        _sortAscending = true;
      }
    });
  }

  void _toggleFilter() {
    setState(() {
      _showFilter = !_showFilter;
      if (!_showFilter) {
        _filterController.clear();
        _nameFilter = '';
      }
    });
  }

  List<FileSystemEntity> _visibleEntries(List<FileSystemEntity> files) {
    final query = _nameFilter.trim().toLowerCase();
    final entries = files.where((file) {
      final name = file.basename;
      if (name == '.' || name == '..') return false;
      if (query.isEmpty) return true;
      return name.toLowerCase().contains(query);
    }).toList();

    final sortColumn = _sortColumn;
    if (sortColumn != null) {
      entries.sort((first, second) {
        final comparison = switch (sortColumn) {
          _FileSortColumn.name =>
            _compareNames(first.basename, second.basename),
          _FileSortColumn.date => _compareDates(
              first.cachedStat?.modified,
              second.cachedStat?.modified,
            ),
        };
        return _sortAscending ? comparison : -comparison;
      });
    }
    return entries;
  }

  static int _compareNames(String first, String second) {
    final lower = first.toLowerCase().compareTo(second.toLowerCase());
    if (lower != 0) return lower;
    return first.compareTo(second);
  }

  static int _compareDates(DateTime? first, DateTime? second) {
    if (first == null && second == null) return 0;
    if (first == null) return -1;
    if (second == null) return 1;
    return first.compareTo(second);
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder(
      valueListenable: plugin.files,
      builder: (context, files, child) {
        return _buildTable(context, files);
      },
    );
  }

  Widget _buildTable(BuildContext context, List<FileSystemEntity> files) {
    final entries = _visibleEntries(files);
    final theme = Theme.of(context);
    final headerStyle = theme.textTheme.labelLarge;

    return LayoutBuilder(
      builder: (context, constraints) {
        final dateColumnWidth = math.min(210.0, constraints.maxWidth * 0.45);
        return Column(
          children: [
            SizedBox(
              height: 40,
              child: Row(
                children: [
                  Expanded(
                    child: Row(
                      children: [
                        Expanded(
                          child: _FileSortHeader(
                            label: 'Name',
                            style: headerStyle,
                            active: _sortColumn == _FileSortColumn.name,
                            ascending: _sortAscending,
                            onTap: () => _toggleSort(_FileSortColumn.name),
                          ),
                        ),
                        IconButton(
                          key: const ValueKey('file_list_filter_button'),
                          icon: Icon(
                            Icons.filter_list,
                            size: 18,
                            color: _showFilter || _nameFilter.isNotEmpty
                                ? theme.colorScheme.primary
                                : null,
                          ),
                          tooltip: 'Filter',
                          visualDensity: VisualDensity.compact,
                          onPressed: _toggleFilter,
                        ),
                      ],
                    ),
                  ),
                  SizedBox(
                    width: dateColumnWidth,
                    child: _FileSortHeader(
                      label: 'Date',
                      style: headerStyle,
                      active: _sortColumn == _FileSortColumn.date,
                      ascending: _sortAscending,
                      onTap: () => _toggleSort(_FileSortColumn.date),
                    ),
                  ),
                ],
              ),
            ),
            if (_showFilter)
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
                child: TextField(
                  key: const ValueKey('file_list_filter_field'),
                  controller: _filterController,
                  decoration: InputDecoration(
                    isDense: true,
                    prefixIcon: const Icon(Icons.search, size: 18),
                    hintText: 'Filter by name',
                    suffixIcon: _nameFilter.isNotEmpty
                        ? IconButton(
                            icon: const Icon(Icons.clear, size: 18),
                            onPressed: () {
                              _filterController.clear();
                              setState(() => _nameFilter = '');
                            },
                          )
                        : null,
                  ),
                  onChanged: (value) => setState(() => _nameFilter = value),
                ),
              ),
            const Divider(height: 1),
            Expanded(
              child: ListView.builder(
                itemCount: entries.length,
                itemBuilder: (context, index) {
                  final file = entries[index];
                  return _FileListRow(
                    file: file,
                    dateColumnWidth: dateColumnWidth,
                    onTap:
                        file is Directory ? () => plugin.goto(file.path) : null,
                  );
                },
              ),
            ),
          ],
        );
      },
    );
  }
}

class _FileSortHeader extends StatelessWidget {
  const _FileSortHeader({
    required this.label,
    required this.style,
    required this.active,
    required this.ascending,
    required this.onTap,
  });

  final String label;
  final TextStyle? style;
  final bool active;
  final bool ascending;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
        child: Row(
          children: [
            Flexible(
              child: Text(
                label,
                style: style,
                overflow: TextOverflow.ellipsis,
                maxLines: 1,
              ),
            ),
            if (active) ...[
              const SizedBox(width: 4),
              Icon(
                ascending ? Icons.arrow_upward : Icons.arrow_downward,
                size: 14,
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _FileListRow extends StatelessWidget {
  const _FileListRow({
    required this.file,
    required this.dateColumnWidth,
    this.onTap,
  });

  final FileSystemEntity file;
  final double dateColumnWidth;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final date = '${file.cachedStat?.modified ?? ''}';
    return InkWell(
      onTap: onTap,
      child: DecoratedBox(
        decoration: BoxDecoration(
          border: Border(
            bottom: BorderSide(
              color: Theme.of(context).dividerColor,
              width: 0.5,
            ),
          ),
        ),
        child: Row(
          children: [
            Expanded(
              child: Row(
                children: [
                  const SizedBox(width: 8),
                  Icon(
                    file is Directory ? Icons.folder : Icons.file_open,
                    size: 16,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 10),
                      child: Text(
                        file.basename,
                        overflow: TextOverflow.ellipsis,
                        maxLines: 1,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                ],
              ),
            ),
            SizedBox(
              width: dateColumnWidth,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 8,
                  vertical: 10,
                ),
                child: Text(
                  date,
                  overflow: TextOverflow.ellipsis,
                  maxLines: 1,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
