import 'dart:io';
import 'dart:ui' as ui;

import 'package:easy_localization/easy_localization.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../core/theme/app_colors.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/app_typography.dart';
import '../core/constants/raw_formats.dart';
import '../core/models/tethered_shot.dart';
import '../services/debug/error_log.dart';
import '../services/debug/file_facts.dart';
import '../state/providers.dart';
import '../widgets/app/file_name_text.dart';
import '../widgets/app/format_label.dart';
import '../widgets/app/page_bar.dart';

/// Picks a folder, then photos inside it. Lists only what [mode] would import.
Future<List<String>?> openFolderImport(NavigatorState navigator, ImportMode mode) async {
  final dir = await FilePicker.getDirectoryPath(
    dialogTitle: tr('folderImportPickDir'),
  );
  if (dir == null || dir.isEmpty || dir == '/') return null;

  return navigator.push<List<String>>(
    MaterialPageRoute(builder: (_) => _FolderImportScreen(dirPath: dir, mode: mode)),
  );
}

class _FolderImportScreen extends StatefulWidget {
  final String dirPath;
  final ImportMode mode;
  const _FolderImportScreen({required this.dirPath, required this.mode});

  @override
  State<_FolderImportScreen> createState() => _FolderImportScreenState();
}

class _FolderImportScreenState extends State<_FolderImportScreen> {
  List<String> _rawPaths = [];

  /// Number of photos not listed because of the import mode.
  int _hidden = 0;
  final Set<String> _selected = {};
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _scan();
  }

  Future<void> _scan() async {
    try {
      final dir = Directory(widget.dirPath);
      if (!await dir.exists()) {
        debugPrint('[Import] the folder is gone${unusualPath(widget.dirPath)}');
        setState(() {
          _error = tr('folderImportNotFound');
          _loading = false;
        });
        return;
      }
      final paths = <String>[];
      var files = 0;
      await for (final e in dir.list(recursive: false, followLinks: false)) {
        if (e is! File) continue;
        files++;
        if (RawFormats.isSupported(e.path)) paths.add(e.path);
      }
      paths.sort(
        (a, b) =>
            p.basename(a).toLowerCase().compareTo(p.basename(b).toLowerCase()),
      );
      if (!mounted) return;
      setState(() {
        _rawPaths = filterByImportMode(paths, widget.mode);
        _hidden = paths.length - _rawPaths.length;
        // Files may be gone after a refresh.
        _selected.retainAll(_rawPaths);
        _error = null;
        _loading = false;
      });
      debugPrint(
        '[Import] folder of $files files${unusualPath(widget.dirPath)}: ${paths.length} photos, '
        '$_hidden left out by ${widget.mode.name}',
      );
    } catch (e, st) {
      debugPrint('[Import] cannot list the folder: ${describeError(e, st)}');
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    }
  }

  /// Scans the folder again after pull-to-refresh.
  Future<void> _refresh() => _scan();

  void _toggle(String path) {
    setState(() {
      if (!_selected.remove(path)) _selected.add(path);
    });
  }

  void _selectAll() => setState(() => _selected.addAll(_rawPaths));
  void _selectNone() => setState(() => _selected.clear());

  @override
  Widget build(BuildContext context) {
    final allSelected =
        _rawPaths.isNotEmpty && _selected.length == _rawPaths.length;
    return Scaffold(
      backgroundColor: AppColors.surround,
      appBar: _buildAppBar(allSelected),
      body: _buildBody(),
      bottomNavigationBar: _buildBottomBar(),
    );
  }

  PreferredSizeWidget _buildAppBar(bool allSelected) {
    return PageBar(
      title: p.basename(widget.dirPath),
      actions: [
        if (_rawPaths.isNotEmpty)
          TextButton(
            onPressed: allSelected ? _selectNone : _selectAll,
            child: Text(
              allSelected ? tr('selectNone') : tr('selectAll'),
              style: AppTypography.label,
            ),
          ),
      ],
    );
  }

  Widget _buildBody() {
    if (_loading) {
      return const Center(child: CircularProgressIndicator(strokeWidth: 2));
    }
    final list = RefreshIndicator(
      onRefresh: _refresh,
      child: _error != null
          ? _buildScrollableMessage(
              Text(
                _error!,
                textAlign: TextAlign.center,
                style: const TextStyle(color: AppColors.error),
              ),
            )
          : _rawPaths.isEmpty
          ? _buildScrollableMessage(
              Text(
                tr('folderImportEmpty'),
                style: const TextStyle(color: AppColors.text3),
              ),
            )
          : _buildGrid(),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_hidden > 0 && _error == null)
          Padding(
            padding: const EdgeInsets.fromLTRB(AppSpacing.lg, 0, AppSpacing.lg, AppSpacing.xs),
            child: Text(
              widget.mode == ImportMode.rawOnly
                  ? tr('folderImportNotRaw', args: ['$_hidden'])
                  : tr('folderImportTwins', args: ['$_hidden']),
              style: AppTypography.label.copyWith(color: AppColors.text2),
            ),
          ),
        Expanded(child: list),
      ],
    );
  }

  Widget _buildGrid() {
    return GridView.builder(
      padding: const EdgeInsets.all(8),
      physics: const AlwaysScrollableScrollPhysics(),
      gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 160,
        childAspectRatio: 1.1,
        crossAxisSpacing: 6,
        mainAxisSpacing: 6,
      ),
      itemCount: _rawPaths.length,
      itemBuilder: (ctx, i) {
        final path = _rawPaths[i];
        return _RawGridTile(
          key: ValueKey(path),
          path: path,
          selected: _selected.contains(path),
          onTap: () => _toggle(path),
        );
      },
    );
  }

  /// Allows pull-to-refresh on empty and error messages too.
  Widget _buildScrollableMessage(Widget child) {
    return LayoutBuilder(
      builder: (context, constraints) {
        return SingleChildScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: constraints.maxHeight),
            child: Center(child: child),
          ),
        );
      },
    );
  }

  Widget? _buildBottomBar() {
    if (_selected.isEmpty) return null;
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: FilledButton(
          onPressed: () => Navigator.of(context).pop(_selected.toList()),
          child: Text(tr('folderImportConfirm', args: ['${_selected.length}'])),
        ),
      ),
    );
  }
}

class _RawGridTile extends StatefulWidget {
  final String path;
  final bool selected;
  final VoidCallback onTap;
  const _RawGridTile({
    super.key,
    required this.path,
    required this.selected,
    required this.onTap,
  });

  @override
  State<_RawGridTile> createState() => _RawGridTileState();
}

class _RawGridTileState extends State<_RawGridTile> {
  late final Future<({ui.Image? thumbnail, String? error})> _thumb;

  @override
  void initState() {
    super.initState();
    _thumb = TetheredShot.loadThumbnail(widget.path, width: 320);
  }

  @override
  void dispose() {
    _thumb.then((r) => r.thumbnail?.dispose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    return GestureDetector(
      onTap: widget.onTap,
      child: Stack(
        fit: StackFit.expand,
        children: [
          _buildThumbnail(),
          _buildBasenameLabel(),
          if (widget.selected) _buildSelectionOverlay(primary),
          _buildCheckCircle(widget.selected, primary),
          Positioned(left: 6, top: 6, child: FormatLabel(widget.path)),
        ],
      ),
    );
  }

  Widget _buildThumbnail() {
    return ClipRRect(
      borderRadius: BorderRadius.circular(6),
      child: Container(
        color: AppColors.hairline,
        child: FutureBuilder(
          future: _thumb,
          builder: (ctx, snap) {
            if (snap.connectionState != ConnectionState.done) {
              return const Center(
                child: SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 1.5),
                ),
              );
            }
            final image = snap.data?.thumbnail;
            if (image == null) {
              return const Center(
                child: Icon(
                  Icons.broken_image_outlined,
                  size: 20,
                  color: AppColors.text3,
                ),
              );
            }
            return RawImage(image: image, fit: BoxFit.cover);
          },
        ),
      ),
    );
  }

  Widget _buildBasenameLabel() {
    return Positioned(
      left: 0,
      right: 0,
      bottom: 0,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
        color: Colors.black.withValues(alpha: 0.5),
        child: FileNameText(p.basename(widget.path), style: AppTypography.caption.copyWith(color: AppColors.text)),
      ),
    );
  }

  Widget _buildSelectionOverlay(Color primary) {
    return Container(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: primary, width: 3),
        color: primary.withValues(alpha: 0.18),
      ),
    );
  }

  Widget _buildCheckCircle(bool selected, Color primary) {
    return Positioned(
      top: 6,
      right: 6,
      child: Container(
        width: 22,
        height: 22,
        decoration: BoxDecoration(
          color: selected ? primary : Colors.black.withValues(alpha: 0.5),
          shape: BoxShape.circle,
          border: Border.all(
            color: selected ? AppColors.text : AppColors.text2,
            width: 1.5,
          ),
        ),
        child: selected
            ? Icon(Icons.check, size: 14, color: Theme.of(context).colorScheme.onPrimary)
            : null,
      ),
    );
  }
}
