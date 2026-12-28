import 'dart:async';
import 'dart:io';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/theme/app_colors.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/app_typography.dart';
import '../services/app/user_error.dart';
import '../services/debug/error_log.dart';
import '../services/debug/file_facts.dart';
import '../services/files/folder_access.dart';
import '../state/providers.dart';
import '../widgets/app/delayed_progress.dart';
import '../widgets/app/file_name_text.dart';
import '../widgets/photos/album_card.dart';
import '../widgets/photos/photo_copy_dialog.dart';
import '../widgets/photos/photo_layout.dart';
import '../widgets/photos/photo_picture.dart';
import '../widgets/photos/photo_tray.dart';
import '../widgets/photos/scroll_handle.dart';
import '../widgets/photos/thumbnail_loader.dart';

/// Lets the user pick photos from the albums of the phone or from a folder. Returns their files, null when nothing was
/// picked.
Future<List<String>?> pickPhotos(NavigatorState navigator) =>
    navigator.push(MaterialPageRoute(builder: (_) => const PhotoPickerScreen()));

/// Why no photos are shown.
enum _Problem { noAccess, unreadable }

/// The photos fill the page, with the buttons floating above them.
class PhotoPickerScreen extends ConsumerStatefulWidget {
  const PhotoPickerScreen({super.key});

  @override
  ConsumerState<PhotoPickerScreen> createState() => _PhotoPickerScreenState();
}

class _PhotoPickerScreenState extends ConsumerState<PhotoPickerScreen> {
  static const _folderSource = 'folder:';

  /// Space for the buttons at the top, and for the tray at the bottom.
  static const _barHeight = 64.0, _trayHeight = 88.0;

  late final PhotoLibrary _library = ref.read(photoLibraryProvider);
  late final _thumbnails = ThumbnailLoader(
    _library,
    hurried: () => _scroll.hasClients && _scroll.position.recommendDeferredLoading(context),
  );
  late final AppLifecycleListener _lifecycle;

  /// Empty until they are read, and when the system cannot list the photos.
  List<PhotoAlbum> _albums = const [];

  /// What is shown: one of [_albums] or a folder. Null until it is read.
  PhotoAlbum? _album;
  bool _isFolder = false;

  /// Index of the first photo of each day. Empty for a folder, where the photos are sorted by name.
  List<int> _days = const [];

  _Problem? _problem;

  /// Whether the photos in the albums can be read. Without this the page only shows folders, if at all.
  bool _allowed = false;

  /// Number of the last call of [_load], the only one that counts.
  int _run = 0;

  /// By id, in the order of choosing.
  final _chosen = <String, LibraryPhoto>{};

  bool _choosesAlbum = false;

  /// Ratios that the library does not know, by id. The new ones are not in the rows yet.
  final _ratios = <String, double>{}, _newRatios = <String, double>{};

  final _scroll = ScrollController();
  final _grid = GlobalKey();

  /// What the rows on the page were made from.
  ({PhotoAlbum album, int ratios, TextScaler text, PhotoLayout layout})? _placed;

  /// The photo that new rows keep in place until the page is scrolled from [offset].
  ({LibraryPhoto photo, double offset})? _kept;

  /// Whether the photos move, or did a moment ago.
  final _moving = ValueNotifier(false);
  Timer? _still;

  /// The day at the top of the page while the photos move.
  final _day = ValueNotifier<String?>(null);

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onResume: _load);
    _scroll.addListener(_updateDay);
    _moving.addListener(() {
      _updateDay();
      _useNewRatios();
    });
    unawaited(_load());
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _still?.cancel();
    _thumbnails.dispose();
    _scroll.dispose();
    _moving.dispose();
    _day.dispose();
    super.dispose();
  }

  // ---------------------------------------------------------------------------------------------- the photos

  /// Reads the photos, again when the user comes back to the app or pulls down.
  Future<void> _load() async {
    final run = ++_run;
    var albums = const <PhotoAlbum>[];
    try {
      final allowed = await _library.access();
      if (!mounted || run != _run) return;
      _allowed = allowed;
      if (!allowed && _library.foldersNeedAccess) {
        setState(() => _problem = _Problem.noAccess);
        return;
      }
      final watch = Stopwatch()..start();
      albums = await _library.albums();
      debugPrint(
        '[Import] ${albums.first.photos.length} photos in ${albums.length - 1} albums, '
        '${watch.elapsedMilliseconds} ms${_leftOut(albums.first)}',
      );
    } catch (e, stack) {
      debugPrint('[Import] cannot list the photos: ${describeError(e, stack)}');
    }
    if (!mounted || run != _run) return;
    // A folder can be shown without the albums.
    final folder = await _readFolder();
    late final listed = {for (final photo in albums.first.photos) photo.id};
    final gone = {
      for (final MapEntry(key: id, value: LibraryPhoto(:path)) in [..._chosen.entries])
        if (path == null ? albums.isNotEmpty && !listed.contains(id) : !await File(path).exists()) id,
    };
    if (!mounted || run != _run) return;
    // The user may have opened an album in the meantime.
    final source = ref.read(photoSourceProvider), isFolder = source.startsWith(_folderSource);
    if (isFolder && folder == null) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('folderImportNotFound'))));
      unawaited(ref.read(photoSourceProvider.notifier).set(''));
    }
    setState(() {
      _albums = albums;
      _choosesAlbum &= albums.isNotEmpty;
      gone.forEach(_chosen.remove);
      final shown = isFolder ? folder : albums.where((album) => album.id == source).firstOrNull;
      final album = shown ?? albums.firstOrNull;
      _problem = album == null ? _Problem.unreadable : null;
      if (album != null) _show(album, isFolder: isFolder && shown != null);
    });
  }

  /// The folder that was picked last. Null when an album was, or when the folder cannot be read, for example because
  /// the card was taken out.
  Future<PhotoAlbum?> _readFolder() async {
    final source = ref.read(photoSourceProvider);
    if (!source.startsWith(_folderSource)) return null;
    var path = source.substring(_folderSource.length);
    try {
      path = await reopenFolder(path) ?? path;
      final folder = await _library.folder(path);
      debugPrint('[Import] folder${unusualPath(path)}: ${folder.photos.length} photos${_leftOut(folder)}');
      return folder;
    } catch (e, stack) {
      debugPrint('[Import] cannot list the folder${unusualPath(path)}: ${describeError(e, stack)}');
      return null;
    }
  }

  String _leftOut(PhotoAlbum album) {
    final skipped = [for (final MapEntry(key: why, value: count) in album.skipped.entries) '$count ${why.name}'];
    return skipped.isEmpty ? '' : ', left out: ${skipped.join(', ')}';
  }

  void _show(PhotoAlbum album, {required bool isFolder}) {
    if (_scroll.hasClients && (album.id != _album?.id || isFolder != _isFolder)) _scroll.jumpTo(0);
    _problem = _allowed || isFolder ? null : _Problem.noAccess;
    _album = album;
    _isFolder = isFolder;
    _days = isFolder ? const [] : _startsOfDays(album.photos);
    unawaited(_readRatios(album));
  }

  /// [photos] are sorted by time, so the date is needed only where a day ends.
  static List<int> _startsOfDays(List<LibraryPhoto> photos) {
    final starts = <int>[];
    int? midnight;
    for (final (i, photo) in photos.indexed) {
      if (midnight != null && photo.time >= midnight) continue;
      starts.add(i);
      midnight = DateUtils.dateOnly(DateTime.fromMillisecondsSinceEpoch(photo.time)).millisecondsSinceEpoch;
    }
    return starts;
  }

  /// Reads the ratios that the library does not know, from the top of the page.
  Future<void> _readRatios(PhotoAlbum album) async {
    final unknown = [
      for (final photo in album.photos)
        if (photo.ratio == null && !_ratios.containsKey(photo.id)) photo,
    ];
    final watch = Stopwatch();
    for (var i = 0; i < unknown.length; i += 4) {
      final some = unknown.sublist(i, (i + 4).clamp(0, unknown.length));
      final ratios = await Future.wait(some.map(_library.ratio));
      if (!mounted || album != _album) return;
      for (final (j, photo) in some.indexed) {
        _newRatios[photo.id] = ratios[j] ?? 1.5;
      }
      // At once for the first ones, then not too often.
      if (i + 4 < unknown.length && (watch.isRunning ? watch.elapsedMilliseconds < 300 : i < 24)) continue;
      watch
        ..reset()
        ..start();
      _useNewRatios();
    }
  }

  /// New rows while the photos move would look like a jump.
  void _useNewRatios() {
    if (_moving.value || _newRatios.isEmpty) return;
    setState(() {
      _ratios.addAll(_newRatios);
      _newRatios.clear();
    });
  }

  Future<void> _pickFolder() async {
    setState(() => _choosesAlbum = false);
    final path = await pickFolder(title: tr('folderImportPickDir'));
    if (path == null || !mounted) return;
    // Not awaited: an earlier call of [_load] that is still running must not take this folder for the one it read.
    unawaited(ref.read(photoSourceProvider.notifier).set('$_folderSource$path'));
    await _load();
  }

  void _pickAlbum(PhotoAlbum album) {
    setState(() {
      _choosesAlbum = false;
      _show(album, isFolder: false);
    });
    unawaited(ref.read(photoSourceProvider.notifier).set(album.id));
  }

  // ---------------------------------------------------------------------------------------------- choosing

  bool _allChosen(Iterable<LibraryPhoto> photos) => photos.every((photo) => _chosen.containsKey(photo.id));

  void _toggle(Iterable<LibraryPhoto> photos) => setState(() {
    if (_allChosen(photos)) {
      for (final photo in photos) {
        _chosen.remove(photo.id);
      }
    } else {
      for (final photo in photos) {
        _chosen.putIfAbsent(photo.id, () => photo);
      }
    }
  });

  Future<void> _import() async {
    final messenger = ScaffoldMessenger.of(context);
    final List<String?>? files;
    try {
      files = await copyPhotos(context, _library, [..._chosen.values]);
    } catch (e, stack) {
      debugPrint('[Import] cannot copy the photos: ${describeError(e, stack)}');
      messenger.showSnackBar(SnackBar(content: Text(userErrorText(e))));
      return;
    }
    if (files == null) return;
    final found = [for (final file in files) ?file];
    if (found.length < files.length) {
      final missing = _number(files.length - found.length);
      messenger.showSnackBar(SnackBar(content: Text(tr('photosNotCopied', args: [missing]))));
    }
    if (mounted && found.isNotEmpty) Navigator.pop(context, found);
  }

  Future<void> _changeLimited() async {
    await _library.changeLimited();
    if (mounted) await _load();
  }

  // ---------------------------------------------------------------------------------------------- moving

  bool _onScroll(ScrollNotification notification) {
    if (notification.depth > 0) return false;
    if (notification is ScrollStartNotification) {
      _still?.cancel();
      // Not at once: when the phone is turned, this comes during the layout.
      scheduleMicrotask(() {
        if (mounted) _moving.value = true;
      });
    } else if (notification is ScrollEndNotification) {
      _still?.cancel();
      _still = Timer(const Duration(milliseconds: 800), () => _moving.value = false);
      _thumbnails.resume();
    }
    return false;
  }

  /// The first photo below the buttons.
  LibraryPhoto? get _first {
    final placed = _placed;
    if (placed == null || placed.album.photos.isEmpty || !_scroll.hasClients) return null;
    // How far the photos are above the lower edge of the buttons.
    final grid = _grid.currentContext!.findRenderObject()! as RenderSliver;
    final above =
        _scroll.offset + MediaQuery.paddingOf(context).top + _barHeight - grid.constraints.precedingScrollExtent;
    return placed.album.photos[placed.layout.photoAt(above)];
  }

  void _updateDay() {
    final photo = _moving.value && _days.isNotEmpty ? _first : null;
    _day.value = photo == null ? null : _nameOfDay(photo.time);
  }

  /// The rows for [width].
  PhotoLayout _place(double width) {
    final album = _album!, last = _placed, text = MediaQuery.textScalerOf(context);
    if (last != null &&
        last.album == album &&
        last.ratios == _ratios.length &&
        last.text == text &&
        last.layout.width == width) {
      return last.layout;
    }
    final layout = PhotoLayout(
      width: width,
      ratios: [for (final photo in album.photos) photo.ratio ?? _ratios[photo.id] ?? 1.5],
      starts: _days,
      rowHeight: width > 600 ? 120 : 104,
      headingHeight: 28 + text.scale(20),
      captionHeight: _isFolder ? 4 + text.scale(14) : 0,
    );
    // At the top, new photos should be seen.
    if (last != null && last.album.id == album.id && _scroll.hasClients && _scroll.offset > 0) {
      final kept = _kept?.offset == _scroll.offset ? _kept!.photo : _first;
      double? topIn(PhotoAlbum album, PhotoLayout layout) {
        final photo = album.photos.indexWhere((photo) => photo.id == kept?.id);
        return photo < 0 ? null : layout.topOf(layout.childOf(photo));
      }

      if ((topIn(last.album, last.layout), topIn(album, layout)) case (final before?, final now?)) {
        final offset = _scroll.offset + now - before;
        _scroll.position.correctPixels(offset);
        _kept = (photo: kept!, offset: offset);
      }
    }
    _placed = (album: album, ratios: _ratios.length, text: text, layout: layout);
    return layout;
  }

  // ---------------------------------------------------------------------------------------------- the page

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final top = media.padding.top + _barHeight;
    final wide = media.size.width > 600;
    return PopScope(
      canPop: !_choosesAlbum,
      onPopInvokedWithResult: (popped, _) {
        if (!popped) setState(() => _choosesAlbum = false);
      },
      child: Scaffold(
        backgroundColor: AppColors.surround,
        body: Stack(
          children: [
            Positioned.fill(child: _photos(media.padding)),
            Positioned(left: 0, right: 0, top: 0, height: top + AppSpacing.xxl, child: _shade()),
            Positioned(
              right: media.padding.right,
              top: top,
              bottom: media.padding.bottom + _trayHeight,
              child: ScrollHandle(controller: _scroll, moving: _moving, label: _labelOfHandle),
            ),
            Positioned.fill(
              child: IgnorePointer(
                ignoring: !_choosesAlbum,
                child: AnimatedOpacity(
                  duration: const Duration(milliseconds: 180),
                  opacity: _choosesAlbum ? 1 : 0,
                  child: ModalBarrier(
                    color: const Color(0xB3000000),
                    onDismiss: () => setState(() => _choosesAlbum = false),
                  ),
                ),
              ),
            ),
            Positioned(
              left: AppSpacing.md + media.padding.left,
              right: AppSpacing.md + media.padding.right,
              top: media.padding.top + AppSpacing.sm,
              child: _bar(),
            ),
            Positioned(
              left: AppSpacing.md + media.padding.left,
              right: AppSpacing.md + media.padding.right,
              top: top,
              bottom: media.padding.bottom + AppSpacing.md,
              child: Align(
                alignment: Alignment.topCenter,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 460),
                  child: AnimatedSwitcher(
                    duration: const Duration(milliseconds: 220),
                    switchInCurve: Curves.easeOutCubic,
                    switchOutCurve: Curves.easeInCubic,
                    transitionBuilder: (child, animation) => FadeTransition(
                      opacity: animation,
                      child: ScaleTransition(
                        alignment: Alignment.topCenter,
                        scale: Tween(begin: 0.92, end: 1.0).animate(animation),
                        child: child,
                      ),
                    ),
                    child: _choosesAlbum
                        ? AlbumCard(
                            albums: _albums,
                            current: _isFolder ? null : _album,
                            loader: _thumbnails,
                            onSelected: _pickAlbum,
                          )
                        : const SizedBox(),
                  ),
                ),
              ),
            ),
            Positioned(
              left: wide ? null : AppSpacing.md,
              right: AppSpacing.md + media.padding.right,
              width: wide ? 380 : null,
              bottom: media.padding.bottom + AppSpacing.md,
              child: AnimatedSlide(
                duration: const Duration(milliseconds: 220),
                curve: Curves.easeOutCubic,
                offset: _chosen.isEmpty || _choosesAlbum ? const Offset(0, 1.6) : Offset.zero,
                child: _chosen.isEmpty
                    ? const SizedBox(height: 64)
                    : PhotoTray(
                        photos: _chosen.values,
                        loader: _thumbnails,
                        onClear: () => setState(_chosen.clear),
                        onImport: _import,
                      ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Keeps the buttons readable on the photos.
  Widget _shade() => IgnorePointer(
    child: DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            for (final alpha in [0.92, 0.72, 0.0]) AppColors.surround.withValues(alpha: alpha),
          ],
          stops: const [0, 0.5, 1],
        ),
      ),
    ),
  );

  Widget _bar() => Row(
    spacing: AppSpacing.sm,
    children: [
      _button(Icons.arrow_back, MaterialLocalizations.of(context).backButtonTooltip, () => Navigator.maybePop(context)),
      Expanded(child: Center(child: _problem != null || _album == null ? null : _title(_album!))),
      _button(Icons.folder_open, tr('photosPickFolder'), _canPickFolder ? _pickFolder : null),
    ],
  );

  bool get _canPickFolder => _problem != _Problem.noAccess || !_library.foldersNeedAccess;

  Widget _button(IconData icon, String tooltip, VoidCallback? onPressed) => IconButton(
    style: IconButton.styleFrom(
      backgroundColor: AppColors.raised,
      disabledBackgroundColor: AppColors.raised,
      foregroundColor: AppColors.text,
      side: BorderSide(color: AppColors.subtleBorder),
      fixedSize: const Size.square(AppSpacing.hitTouch),
    ),
    icon: Icon(icon, size: 22),
    tooltip: tooltip,
    onPressed: onPressed,
  );

  /// Names the album. Opens the list of them.
  Widget _title(PhotoAlbum album) => Material(
    color: AppColors.raised,
    shape: StadiumBorder(side: BorderSide(color: AppColors.subtleBorder)),
    clipBehavior: Clip.antiAlias,
    child: InkWell(
      onTap: _albums.isEmpty ? null : () => setState(() => _choosesAlbum = !_choosesAlbum),
      child: Container(
        constraints: const BoxConstraints(minHeight: AppSpacing.hitTouch),
        padding: const EdgeInsets.only(left: AppSpacing.xl, right: AppSpacing.md),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: AppSpacing.xs,
          children: [
            Flexible(
              child: ValueListenableBuilder(
                valueListenable: _day,
                builder: (_, day, _) => Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      album.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: day == null ? AppTypography.headline : AppTypography.title,
                    ),
                    if (day != null) Text(day, style: AppTypography.caption.copyWith(color: AppColors.text2)),
                  ],
                ),
              ),
            ),
            if (_albums.isNotEmpty)
              Icon(
                _choosesAlbum ? Icons.keyboard_arrow_up : Icons.keyboard_arrow_down,
                size: 20,
                color: AppColors.text2,
              ),
          ],
        ),
      ),
    ),
  );

  Widget _photos(EdgeInsets padding) {
    final album = _album;
    if (_problem != null || album == null) {
      return Center(
        child: switch (_problem) {
          _Problem.noAccess => _message(
            Icons.photo_library_outlined,
            tr(_library.foldersNeedAccess ? 'folderAccessNeeded' : 'photosAccessNeeded'),
            tr('tourAllow'),
            _askAccess,
          ),
          _Problem.unreadable => _message(
            Icons.broken_image_outlined,
            tr('photosUnreadable'),
            tr('updateRetry'),
            _load,
          ),
          null => const DelayedProgress(),
        },
      );
    }
    final top = padding.top + _barHeight;
    return NotificationListener(
      onNotification: _onScroll,
      child: RefreshIndicator(
        edgeOffset: top,
        onRefresh: _load,
        child: LayoutBuilder(
          builder: (context, box) {
            final sides = EdgeInsets.only(left: padding.left + PhotoLayout.gap, right: padding.right + PhotoLayout.gap);
            final layout = _place(box.maxWidth - sides.horizontal);
            return CustomScrollView(
              controller: _scroll,
              physics: const AlwaysScrollableScrollPhysics(),
              slivers: [
                SliverToBoxAdapter(child: SizedBox(height: top)),
                SliverPadding(
                  padding: sides,
                  sliver: SliverToBoxAdapter(child: _summary(album)),
                ),
                if (album.photos.isEmpty)
                  SliverFillRemaining(
                    hasScrollBody: false,
                    child: Center(
                      child: Text(
                        _isFolder ? tr('folderImportEmpty') : tr('photosEmpty'),
                        style: AppTypography.body.copyWith(color: AppColors.text3),
                      ),
                    ),
                  )
                else
                  SliverPadding(
                    padding: sides,
                    sliver: SliverGrid(
                      key: _grid,
                      gridDelegate: PhotoLayoutDelegate(layout),
                      delegate: SliverChildBuilderDelegate((_, i) => _cell(layout, i), childCount: layout.count),
                    ),
                  ),
                SliverToBoxAdapter(child: SizedBox(height: padding.bottom + _trayHeight)),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _cell(PhotoLayout layout, int child) {
    final (:group, :photo) = layout.itemAt(child);
    return photo == null ? _heading(group) : _photo(_album!.photos[photo], layout.sizeOf(child), layout.captionHeight);
  }

  Widget _photo(LibraryPhoto photo, Size size, double caption) {
    final chosen = _chosen.containsKey(photo.id);
    final picture = PhotoPicture(
      photo,
      Size(size.width, size.height - caption),
      loader: _thumbnails,
      chosen: chosen,
      showFormat: true,
    );
    return Semantics(
      key: ValueKey(photo.id),
      selected: chosen,
      label: caption > 0 ? null : photo.name,
      child: GestureDetector(
        onTap: () => _toggle([photo]),
        child: caption == 0
            ? picture
            : Column(
                children: [
                  picture,
                  Expanded(
                    child: Align(
                      alignment: Alignment.bottomLeft,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 3),
                        child: FileNameText(
                          photo.name ?? '',
                          style: AppTypography.caption.copyWith(color: chosen ? AppColors.text : AppColors.text2),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
      ),
    );
  }

  /// The day of a group, with a circle that chooses all its photos.
  Widget _heading(int group) {
    final photos = _album!.photos;
    final day = photos.getRange(_days[group], group + 1 < _days.length ? _days[group + 1] : photos.length);
    final name = _nameOfDay(day.first.time);
    final chosen = _allChosen(day);
    return Padding(
      padding: const EdgeInsets.only(left: AppSpacing.sm),
      child: Row(
        spacing: AppSpacing.sm,
        children: [
          Expanded(
            child: Text.rich(
              TextSpan(
                text: '$name  ',
                style: AppTypography.headline,
                children: [
                  TextSpan(
                    text: _count(day.length),
                    style: AppTypography.value.copyWith(color: AppColors.text3),
                  ),
                ],
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          Semantics(
            button: true,
            selected: chosen,
            label: name,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              // The photos are imported in the order in which they were taken.
              onTap: () => _toggle(day.toList().reversed),
              child: SizedBox.square(
                dimension: AppSpacing.hitTouch,
                child: Center(
                  child: CustomPaint(
                    size: const Size.square(CheckPainter.size),
                    painter: CheckPainter(on: chosen, scheme: Theme.of(context).colorScheme),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// How many photos there are, and which ones are left out.
  Widget _summary(PhotoAlbum album) {
    final style = AppTypography.label.copyWith(color: AppColors.text2);
    final single = album.id.isNotEmpty && album.photos.isNotEmpty;
    final limited = album.id.isEmpty && _library.isLimited;
    return Padding(
      padding: const EdgeInsets.only(left: AppSpacing.sm),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (single) Text(_count(album.photos.length), style: style),
                if (limited) Text(tr('photosLimited'), style: style),
                for (final MapEntry(key: why, value: count) in album.skipped.entries)
                  Text(switch (why) {
                    ImportSkip.rawTwin => tr('folderImportTwins', args: [_number(count)]),
                    ImportSkip.notRaw => tr('folderImportNotRaw', args: [_number(count)]),
                    ImportSkip.unsupported => tr('photosUnsupported', args: [_number(count)]),
                  }, style: style),
              ],
            ),
          ),
          if (single)
            TextButton(
              onPressed: () => _toggle(_isFolder ? album.photos : album.photos.reversed),
              child: Text(_allChosen(album.photos) ? tr('selectNone') : tr('selectAll'), style: AppTypography.label),
            ),
          if (limited)
            TextButton(
              onPressed: _changeLimited,
              child: Text(tr('photosChangeLimited'), style: AppTypography.label),
            ),
        ],
      ),
    );
  }

  Widget _message(IconData icon, String text, String button, VoidCallback onPressed) => Padding(
    padding: const EdgeInsets.all(AppSpacing.xxl),
    child: Column(
      mainAxisSize: MainAxisSize.min,
      spacing: AppSpacing.lg,
      children: [
        Icon(icon, size: 40, color: AppColors.text3),
        Text(
          text,
          textAlign: TextAlign.center,
          style: AppTypography.body.copyWith(color: AppColors.text2),
        ),
        FilledButton(onPressed: onPressed, child: Text(button)),
      ],
    ),
  );

  Future<void> _askAccess() async {
    if (await _library.access(ask: true)) await _load();
  }

  // ---------------------------------------------------------------------------------------------- texts

  String _number(int n) => MaterialLocalizations.of(context).formatDecimal(n);

  String _count(int n) => tr('photosCount', args: [_number(n)]);

  String _nameOfDay(int time) {
    final day = DateUtils.dateOnly(DateTime.fromMillisecondsSinceEpoch(time));
    final today = DateUtils.dateOnly(DateTime.now());
    if (day == today) return tr('photosToday');
    if (day == DateUtils.addDaysToDate(today, -1)) return tr('photosYesterday');
    final text = MaterialLocalizations.of(context);
    return day.year == today.year ? text.formatMediumDate(day) : text.formatShortDate(day);
  }

  /// Where the page is: the month, or the name of the file in a folder.
  String _labelOfHandle() {
    final photo = _first;
    if (photo == null) return '';
    return _isFolder
        ? photo.name ?? ''
        : MaterialLocalizations.of(context).formatMonthYear(DateTime.fromMillisecondsSinceEpoch(photo.time));
  }
}
