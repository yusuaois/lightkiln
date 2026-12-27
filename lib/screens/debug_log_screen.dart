import 'dart:async';
import 'dart:io';

import 'package:easy_localization/easy_localization.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../core/theme/app_colors.dart';
import '../core/theme/app_typography.dart';
import '../persistence/new_file.dart';
import '../services/debug/debug_log_service.dart';
import '../services/feedback/feedback_log.dart';
import '../widgets/app/page_bar.dart';
import '../widgets/app/text_dialog.dart';

// ═══════════════════════════════════════════════════════════════════════════════
// Log message parsing
// ═══════════════════════════════════════════════════════════════════════════════

/// Parsed representation of a single log message.
class _ParsedLogEntry {
  final String? tag;
  final String message;
  final Color tagColor;
  final Color? semanticColor;
  final bool isError;

  const _ParsedLogEntry({
    required this.tag,
    required this.message,
    required this.tagColor,
    required this.semanticColor,
    required this.isError,
  });
}

/// Parses a raw log message (without timestamp) into structured parts.
///
/// Expected format: `[TagName] message` or plain `message` (no tag).
_ParsedLogEntry _parseLogMessage(String raw) {
  final match = RegExp(r'^\[([^\]]+)\]\s*(.*)$', dotAll: true).firstMatch(raw);

  if (match != null) {
    final tag = match.group(1)!;
    final message = match.group(2)!;
    return _ParsedLogEntry(
      tag: tag,
      message: message,
      tagColor: _tagColor(tag),
      semanticColor: _semanticColor(message),
      isError: _isError(message),
    );
  }

  return _ParsedLogEntry(
    tag: null,
    message: raw,
    tagColor: AppColors.debugSystem,
    semanticColor: _semanticColor(raw),
    isError: _isError(raw),
  );
}

Color _tagColor(String tag) {
  final t = tag.toLowerCase();

  if (t == 'rawbridge' || t == 'pipeline' || t == 'multipasspreview') {
    return AppColors.debugInfra;
  }
  if (t.startsWith('ai') ||
      t == 'sam' ||
      t == 'segmentation' ||
      t == 'smartregion' ||
      t == 'srpreview' ||
      t == 'srsection' ||
      t.startsWith('srservice')) {
    return AppColors.debugAi;
  }
  if (t == 'photo' ||
      t == 'import' ||
      t == 'sourceprobe' ||
      t.startsWith('imageloader') ||
      t.startsWith('imagenotifier') ||
      t.startsWith('imageutil') ||
      t == 'histogram') {
    return AppColors.debugImageIO;
  }
  if (t.startsWith('hdr') || t == 'rawmerge' || t == 'luttexturecache') {
    return AppColors.debugProcessing;
  }
  if (t == 'export' ||
      t == 'sidecar' ||
      t == 'lutlibrary' ||
      t == 'presetnotifier' ||
      t == 'lutlibrarystate') {
    return AppColors.debugExportIO;
  }
  return AppColors.debugSystem;
}

Color? _semanticColor(String message) {
  if (_isError(message)) return AppColors.error;
  final lower = message.toLowerCase();
  if (lower.contains('skip') ||
      lower.contains('skipping') ||
      lower.contains('give up') ||
      lower.contains('warn')) {
    return AppColors.warning;
  }
  if (lower.contains('done') ||
      lower.contains('complete') ||
      lower.contains('ready') ||
      lower.contains('initialized') ||
      lower.contains('imported') ||
      lower.contains('loaded')) {
    return AppColors.success;
  }
  return null;
}

bool _isError(String message) => DebugLogService.parseTagAndLevel(message).$2 == 'error';

// ═══════════════════════════════════════════════════════════════════════════════
// Log entry row widget
// ═══════════════════════════════════════════════════════════════════════════════

const _mono = TextStyle(
  fontFamily: 'monospace',
  fontSize: 11,
  height: 1.4,
  letterSpacing: 0.3,
);

/// An item of the grouped list.
sealed class _GroupItem {
  const _GroupItem();
}

class _GroupHeaderItem extends _GroupItem {
  final String tag;
  final Color color;
  final int count;
  final bool collapsed;

  const _GroupHeaderItem({
    required this.tag,
    required this.color,
    required this.count,
    required this.collapsed,
  });
}

class _GroupEntryItem extends _GroupItem {
  final LogEntry entry;
  final bool isAlt;

  const _GroupEntryItem(this.entry, {required this.isAlt});
}

/// Collapsible header of a group.
class _GroupHeader extends StatelessWidget {
  final String tag;
  final Color color;
  final int count;
  final bool collapsed;
  final VoidCallback onTap;

  const _GroupHeader({
    required this.tag,
    required this.color,
    required this.count,
    required this.collapsed,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          child: Row(
            children: [
              Icon(
                collapsed ? Icons.expand_more : Icons.expand_less,
                size: 16,
                color: AppColors.text3,
              ),
              const SizedBox(width: 6),
              _TagChip(label: tag, color: color),
              const SizedBox(width: 8),
              Text(
                '$count',
                style: _mono.copyWith(
                  color: AppColors.text3.withValues(alpha: 0.6),
                  fontSize: 10,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _LogEntryRow extends StatelessWidget {
  final LogEntry entry;
  final _ParsedLogEntry? parsed; // pre-parsed, avoid re-parsing
  final bool isAlt;
  final bool isExpanded;
  final VoidCallback? onTap;

  const _LogEntryRow({
    required this.entry,
    this.parsed,
    this.isAlt = false,
    this.isExpanded = false,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final parsed = this.parsed ?? _parseLogMessage(entry.message);
    final ts = _formatTimestamp(entry.time);

    Color? rowBg;
    Border? rowBorder;
    if (parsed.isError) {
      rowBg = AppColors.debugErrorBg;
      rowBorder = const Border(
        left: BorderSide(color: AppColors.debugErrorBorder, width: 2),
      );
    } else if (isAlt) {
      rowBg = AppColors.debugRowAlt;
    }

    final msgColor = parsed.semanticColor ?? AppColors.text;

    return GestureDetector(
      onTap: onTap,
      child: Container(
        decoration: BoxDecoration(color: rowBg, border: rowBorder),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(ts, style: _mono.copyWith(color: AppColors.debugTimestamp)),
            const SizedBox(width: 8),
            if (parsed.tag != null) ...[
              _TagChip(label: parsed.tag!, color: parsed.tagColor),
              const SizedBox(width: 8),
            ],
            Expanded(
              child: Text(
                parsed.message,
                style: _mono.copyWith(color: msgColor),
                maxLines: isExpanded ? null : 1,
                overflow: isExpanded ? null : TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
      ),
    );
  }

  String _formatTimestamp(DateTime t) {
    final now = DateTime.now();
    final isToday =
        t.year == now.year && t.month == now.month && t.day == now.day;
    if (isToday) {
      return '${t.hour.toString().padLeft(2, '0')}:'
          '${t.minute.toString().padLeft(2, '0')}:'
          '${t.second.toString().padLeft(2, '0')}';
    }
    return '${t.month.toString().padLeft(2, '0')}-'
        '${t.day.toString().padLeft(2, '0')} '
        '${t.hour.toString().padLeft(2, '0')}:'
        '${t.minute.toString().padLeft(2, '0')}:'
        '${t.second.toString().padLeft(2, '0')}';
  }
}

class _TagChip extends StatelessWidget {
  final String label;
  final Color color;

  const _TagChip({required this.label, required this.color});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(3),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontFamily: 'monospace',
          fontSize: 10,
          fontWeight: FontWeight.w600,
          color: color,
          letterSpacing: 0.2,
        ),
      ),
    );
  }
}

// ═══════════════════════════════════════════════════════════════════════════════
// Debug Log Screen
// ═══════════════════════════════════════════════════════════════════════════════

enum _Filter { all, errors, ai, pipeline, export }

enum _TimeRange { all, oneMin, fiveMin }

class DebugLogScreen extends StatefulWidget {
  const DebugLogScreen({super.key});

  @override
  State<DebugLogScreen> createState() => _DebugLogScreenState();
}

/// Puts the exported log [source] into [dir] under a free name: two exports within a minute have
/// the same one.
Future<File> saveExportedLog(String dir, File source) => NewFile.create(
  dir: dir,
  base: p.basenameWithoutExtension(source.path),
  extension: p.extension(source.path).substring(1),
  write: (file) => source.copy(file.path),
);

class _DebugLogScreenState extends State<DebugLogScreen> {
  final _service = DebugLogService.instance;
  final _expandedKeys = <String>{};
  final _searchCtrl = TextEditingController();
  String _searchQuery = '';
  _Filter _filter = _Filter.all;
  _TimeRange _timeRange = _TimeRange.all;
  DateTime? _timeFilterCutoff; // null = show all
  bool _groupByTag = false;
  final _collapsedTags = <String>{};
  Timer? _syncTimer;

  @override
  void initState() {
    super.initState();
    _service.logCount.addListener(_onNewLog);
    _syncTimer = Timer.periodic(
      const Duration(seconds: 3),
      (_) => _service.syncNewEntriesFromDisk(),
    );
  }

  @override
  void dispose() {
    _syncTimer?.cancel();
    _searchCtrl.dispose();
    _service.logCount.removeListener(_onNewLog);
    super.dispose();
  }

  void _onNewLog() {
    if (mounted) {
      setState(() {
        /* rebuild */
      });
    }
  }

  String _entryKey(LogEntry entry) =>
      '${entry.time.microsecondsSinceEpoch}_${entry.message.hashCode}';

  // ── Filter logic ──

  bool _matchesFilter(LogEntry entry, _ParsedLogEntry parsed) {
    if (_timeFilterCutoff != null) {
      if (entry.time.isBefore(_timeFilterCutoff!)) return false;
    }
    if (_searchQuery.isNotEmpty) {
      final inMsg = entry.message.toLowerCase().contains(_searchQuery);
      final inTag = parsed.tag?.toLowerCase().contains(_searchQuery) ?? false;
      if (!inMsg && !inTag) return false;
    }
    return _matchesFilterCategory(parsed, _filter);
  }

  static bool _matchesFilterCategory(_ParsedLogEntry parsed, _Filter filter) {
    if (filter == _Filter.all) return true;
    final tag = parsed.tag?.toLowerCase() ?? '';

    switch (filter) {
      case _Filter.errors:
        return parsed.isError;
      case _Filter.ai:
        return tag.startsWith('ai') ||
            tag == 'sam' ||
            tag == 'segmentation' ||
            tag == 'smartregion' ||
            tag.startsWith('sr');
      case _Filter.pipeline:
        return tag == 'pipeline' ||
            tag == 'multipasspreview' ||
            tag.startsWith('hdr') ||
            tag == 'rawmerge' ||
            tag == 'luttexturecache' ||
            tag == 'photo' ||
            tag == 'import' ||
            tag == 'sourceprobe' ||
            tag == 'imageloader' ||
            tag == 'rawbridge';
      case _Filter.export:
        return tag == 'export' ||
            tag == 'sidecar' ||
            tag == 'lutlibrary' ||
            tag == 'presetnotifier';
      case _Filter.all:
        return true;
    }
  }

  Map<_Filter, int> _computeFilterCounts(
    List<LogEntry> entries,
    Map<LogEntry, _ParsedLogEntry> parsedMap,
  ) {
    final counts = <_Filter, int>{for (final f in _Filter.values) f: 0};
    for (final entry in entries) {
      if (_timeFilterCutoff != null &&
          entry.time.isBefore(_timeFilterCutoff!)) {
        continue;
      }
      final parsed = parsedMap[entry]!;
      for (final f in _Filter.values) {
        if (f != _Filter.all && _matchesFilterCategory(parsed, f)) {
          counts[f] = counts[f]! + 1;
        }
      }
    }
    // The "All" count covers the selected time range.
    final timeFiltered = _timeFilterCutoff == null
        ? entries.length
        : entries.where((e) => !e.time.isBefore(_timeFilterCutoff!)).length;
    counts[_Filter.all] = timeFiltered;
    return counts;
  }

  // ── Floating card wrapper (matches DevelopScreen style) ──

  Widget _buildFloatingCard({required Widget child}) {
    return Container(
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(10),
      ),
      clipBehavior: Clip.antiAlias,
      child: child,
    );
  }

  // ── Build ──

  @override
  Widget build(BuildContext context) {
    final entries = _service.entries;
    final parsedMap = <LogEntry, _ParsedLogEntry>{
      for (final e in entries) e: _parseLogMessage(e.message),
    };
    final filtered = _applyFilters(entries, parsedMap);
    final filterCounts = _computeFilterCounts(entries, parsedMap);

    return Scaffold(
      backgroundColor: AppColors.surround,
      appBar: keyboardLeavesLittle(context)
          ? null
          : PageBar(title: tr('debugLog'), actions: _buildAppBarActions(filtered)),
      body: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          children: [
            if (entries.isNotEmpty)
              _buildSearchFilterCards(filtered, parsedMap, filterCounts),
            Expanded(
              child: filtered.isEmpty
                  ? _buildEmptyState()
                  : _buildFloatingCard(
                      child: _groupByTag
                          ? _buildGroupedList(filtered, parsedMap)
                          : _buildFlatList(filtered, parsedMap),
                    ),
            ),
          ],
        ),
      ),
    );
  }

  List<Widget> _buildAppBarActions(List<LogEntry> filtered) {
    if (_service.entries.isEmpty) return const [];
    return [
      IconButton(
        icon: Icon(
          _expandedKeys.length >= filtered.length
              ? Icons.unfold_less
              : Icons.unfold_more,
          size: 20,
        ),
        tooltip: _expandedKeys.length >= filtered.length
            ? tr('debugCollapseAll')
            : tr('debugExpandAll'),
        onPressed: () => _toggleExpandAll(filtered),
      ),
      IconButton(
        icon: const Icon(Icons.delete_outline, size: 20),
        tooltip: tr('debugClear'),
        onPressed: () => setState(() {
          _service.clear();
          _expandedKeys.clear();
        }),
      ),
      PopupMenuButton<String>(
        icon: const Icon(Icons.file_download_outlined, size: 20),
        tooltip: tr('debugExport'),
        itemBuilder: (_) => [
          PopupMenuItem(value: 'text', child: Text(tr('debugExportText'))),
          PopupMenuItem(value: 'json', child: Text(tr('debugExportJson'))),
        ],
        onSelected: (format) => _export(format),
      ),
    ];
  }

  void _toggleExpandAll(List<LogEntry> filtered) {
    setState(() {
      if (_expandedKeys.length >= filtered.length) {
        _expandedKeys.clear();
      } else {
        for (final e in filtered) {
          _expandedKeys.add(_entryKey(e));
        }
      }
    });
  }

  List<LogEntry> _applyFilters(
    List<LogEntry> entries,
    Map<LogEntry, _ParsedLogEntry> parsedMap,
  ) {
    if (_filter == _Filter.all &&
        _searchQuery.isEmpty &&
        _timeFilterCutoff == null) {
      return entries;
    }
    return entries.where((e) => _matchesFilter(e, parsedMap[e]!)).toList();
  }

  Widget _buildSearchFilterCards(
    List<LogEntry> filtered,
    Map<LogEntry, _ParsedLogEntry> parsedMap,
    Map<_Filter, int> filterCounts,
  ) {
    if (_service.entries.isEmpty) return const SizedBox.shrink();
    return Column(
      children: [
        _buildFloatingCard(child: _buildSearchBar()),
        const SizedBox(height: 12),
        if (!keyboardLeavesLittle(context)) ...[
          _buildFloatingCard(child: _buildFilterBar(filterCounts)),
          const SizedBox(height: 12),
        ],
      ],
    );
  }

  Widget _buildEmptyState() {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.article_outlined, size: 48, color: AppColors.text3),
          const SizedBox(height: 12),
          Text(
            _searchQuery.isNotEmpty ? tr('debugNoMatch') : tr('debugLogEmpty'),
            style: AppTypography.label.copyWith(
              color: AppColors.text3,
            ),
          ),
        ],
      ),
    );
  }

  // ── List builders ──

  Widget _buildEntryRow(LogEntry entry, _ParsedLogEntry? parsed, bool isAlt) {
    final key = _entryKey(entry);
    final isExpanded = _expandedKeys.contains(key);
    return _LogEntryRow(
      entry: entry,
      parsed: parsed,
      isAlt: isAlt,
      isExpanded: isExpanded,
      onTap: () {
        setState(() {
          isExpanded ? _expandedKeys.remove(key) : _expandedKeys.add(key);
        });
      },
    );
  }

  Widget _buildFlatList(
    List<LogEntry> filtered,
    Map<LogEntry, _ParsedLogEntry> parsedMap,
  ) {
    return ListView.builder(
      reverse: true,
      padding: const EdgeInsets.symmetric(vertical: 4),
      itemCount: filtered.length,
      itemBuilder: (_, i) {
        final entry = filtered[filtered.length - 1 - i];
        return _buildEntryRow(entry, parsedMap[entry], i.isOdd);
      },
    );
  }

  Widget _buildGroupedList(
    List<LogEntry> filtered,
    Map<LogEntry, _ParsedLogEntry> parsedMap,
  ) {
    final groups = <String, List<LogEntry>>{};
    for (final entry in filtered) {
      final parsed = parsedMap[entry]!;
      final tag = parsed.tag ?? tr('debugOtherGroup');
      groups.putIfAbsent(tag, () => []).add(entry);
    }

    // Groups with the latest entry come first.
    final sortedTags = groups.keys.toList()
      ..sort((a, b) {
        final aLast = groups[a]!.last.time;
        final bLast = groups[b]!.last.time;
        return bLast.compareTo(aLast);
      });

    final items = <_GroupItem>[];
    for (final tag in sortedTags) {
      final tagEntries = groups[tag]!;
      final parsed = parsedMap[tagEntries.first]!;
      final collapsed = _collapsedTags.contains(tag);
      items.add(
        _GroupHeaderItem(
          tag: tag,
          color: parsed.tagColor,
          count: tagEntries.length,
          collapsed: collapsed,
        ),
      );
      if (!collapsed) {
        for (var i = 0; i < tagEntries.length; i++) {
          items.add(_GroupEntryItem(tagEntries[i], isAlt: i.isOdd));
        }
      }
    }

    return ListView.builder(
      padding: const EdgeInsets.symmetric(vertical: 4),
      itemCount: items.length,
      itemBuilder: (_, i) {
        final item = items[i];
        switch (item) {
          case _GroupHeaderItem():
            return _GroupHeader(
              tag: item.tag,
              color: item.color,
              count: item.count,
              collapsed: item.collapsed,
              onTap: () {
                setState(() {
                  if (_collapsedTags.contains(item.tag)) {
                    _collapsedTags.remove(item.tag);
                  } else {
                    _collapsedTags.add(item.tag);
                  }
                });
              },
            );
          case _GroupEntryItem():
            return _buildEntryRow(
              item.entry,
              parsedMap[item.entry],
              item.isAlt,
            );
        }
      },
    );
  }

  // ── Search bar ──

  Widget _buildSearchBar() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
      child: SizedBox(
        height: 30,
        child: TextField(
          controller: _searchCtrl,
          style: const TextStyle(
            fontFamily: 'monospace',
            fontSize: 11,
            color: AppColors.text,
          ),
          decoration: InputDecoration(
            hintText: tr('debugSearchHint'),
            hintStyle: TextStyle(
              fontFamily: 'monospace',
              fontSize: 11,
              color: AppColors.text3.withValues(alpha: 0.5),
            ),
            prefixIcon: const Icon(
              Icons.search,
              size: 14,
              color: AppColors.text3,
            ),
            prefixIconConstraints: const BoxConstraints(
              minWidth: 28,
              minHeight: 30,
            ),
            suffixIcon: _searchQuery.isNotEmpty
                ? GestureDetector(
                    onTap: () {
                      _searchCtrl.clear();
                      setState(() => _searchQuery = '');
                    },
                    child: const Icon(
                      Icons.close,
                      size: 14,
                      color: AppColors.text3,
                    ),
                  )
                : null,
            suffixIconConstraints: const BoxConstraints(
              minWidth: 28,
              minHeight: 30,
            ),
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 8,
              vertical: 0,
            ),
            filled: true,
            fillColor: AppColors.inset,
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(8),
              borderSide: const BorderSide(color: AppColors.outline),
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(8),
              borderSide: const BorderSide(color: AppColors.outline),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(8),
              borderSide: BorderSide(
                color: AppColors.text.withValues(alpha: 0.4),
              ),
            ),
            isDense: true,
          ),
          onChanged: (v) => setState(() => _searchQuery = v.toLowerCase()),
        ),
      ),
    );
  }

  // ── Chip helpers ──

  Widget _buildChipBase({
    required bool selected,
    required Widget child,
    VoidCallback? onTap,
    double hPad = 12,
  }) {
    return Align(
      alignment: Alignment.center,
      child: GestureDetector(
        onTap: onTap,
        child: Container(
          padding: EdgeInsets.symmetric(horizontal: hPad, vertical: 5),
          decoration: BoxDecoration(
            color: selected ? AppColors.hairline : AppColors.hairline,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(
              color: selected ? AppColors.outline : AppColors.hairline,
              width: 0.6,
            ),
          ),
          child: child,
        ),
      ),
    );
  }

  // ── Filter bar ──

  Widget _buildFilterBar(Map<_Filter, int> counts) {
    return Container(
      height: 40,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      alignment: Alignment.centerLeft,
      child: ListView(
        scrollDirection: Axis.horizontal,
        children: [
          _buildFilterChip(
            _Filter.all,
            tr('debugFilterAll'),
            counts[_Filter.all] ?? 0,
          ),
          const SizedBox(width: 8),
          _buildFilterChip(
            _Filter.errors,
            tr('debugFilterErrors'),
            counts[_Filter.errors] ?? 0,
          ),
          const SizedBox(width: 8),
          _buildFilterChip(
            _Filter.ai,
            tr('debugFilterAI'),
            counts[_Filter.ai] ?? 0,
          ),
          const SizedBox(width: 8),
          _buildFilterChip(
            _Filter.pipeline,
            tr('debugFilterPipeline'),
            counts[_Filter.pipeline] ?? 0,
          ),
          const SizedBox(width: 8),
          _buildFilterChip(
            _Filter.export,
            tr('debugFilterExport'),
            counts[_Filter.export] ?? 0,
          ),
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 6),
            child: VerticalDivider(
              width: 1,
              color: AppColors.hairline,
              indent: 6,
              endIndent: 6,
            ),
          ),
          _buildTimeChip(_TimeRange.all, tr('debugTimeAll')),
          const SizedBox(width: 6),
          _buildTimeChip(_TimeRange.oneMin, tr('debugTime1m')),
          const SizedBox(width: 6),
          _buildTimeChip(_TimeRange.fiveMin, tr('debugTime5m')),
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 6),
            child: VerticalDivider(
              width: 1,
              color: AppColors.hairline,
              indent: 6,
              endIndent: 6,
            ),
          ),
          _buildGroupToggle(),
        ],
      ),
    );
  }

  Widget _buildFilterChip(_Filter value, String label, int count) {
    final selected = _filter == value;
    return _buildChipBase(
      selected: selected,
      onTap: () => setState(() {
        _filter = value;
        _expandedKeys.clear();
      }),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            label,
            style: AppTypography.label.copyWith(
              color: selected ? AppColors.text : AppColors.text3,
            ),
          ),
          if (count > 0) ...[
            const SizedBox(width: 5),
            Text(
              '$count',
              style: TextStyle(
                fontFamily: 'monospace',
                fontSize: 10,
                color: selected
                    ? AppColors.text3
                    : AppColors.text3.withValues(alpha: 0.6),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildTimeChip(_TimeRange value, String label) {
    final selected = _timeRange == value;
    return _buildChipBase(
      selected: selected,
      hPad: 10,
      onTap: () => setState(() {
        _timeRange = value;
        // The cutoff is fixed when a range is tapped, until another one is chosen.
        switch (value) {
          case _TimeRange.all:
            _timeFilterCutoff = null;
          case _TimeRange.oneMin:
            _timeFilterCutoff = DateTime.now().subtract(
              const Duration(minutes: 1),
            );
          case _TimeRange.fiveMin:
            _timeFilterCutoff = DateTime.now().subtract(
              const Duration(minutes: 5),
            );
        }
        _expandedKeys.clear();
      }),
      child: Text(
        label,
        style: AppTypography.label.copyWith(
          color: selected ? AppColors.text : AppColors.text3,
        ),
      ),
    );
  }

  Widget _buildGroupToggle() {
    return _buildChipBase(
      selected: _groupByTag,
      hPad: 10,
      onTap: () => setState(() {
        _groupByTag = !_groupByTag;
        _collapsedTags.clear();
      }),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.account_tree_outlined,
            size: 14,
            color: _groupByTag ? AppColors.text : AppColors.text3,
          ),
          const SizedBox(width: 4),
          Text(
            tr('debugGroupByTag'),
            style: AppTypography.label.copyWith(
              color: _groupByTag
                  ? AppColors.text
                  : AppColors.text3,
            ),
          ),
        ],
      ),
    );
  }

  // ── Export ──

  Future<void> _export(String format) async {
    try {
      final tempFile = await exportLog(json: format == 'json');
      final dir = await FilePicker.getDirectoryPath(
        dialogTitle: tr('debugExport'),
      );
      if (dir == null) return;
      final dest = await saveExportedLog(dir, tempFile);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(tr('debugExported', args: [dest.path])),
            behavior: SnackBarBehavior.floating,
            duration: const Duration(seconds: 3),
          ),
        );
      }
    } catch (e) {
      debugPrint('[DebugLog] cannot export the log: $e');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('debugExportFailed', args: ['$e']))),
        );
      }
    }
  }
}
