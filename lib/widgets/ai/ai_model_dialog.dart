import 'dart:async';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/app_typography.dart';
import '../../services/ai/ai_providers.dart';
import '../app/text_dialog.dart';

/// Lists the models that a provider offers. Closes with the id of the one that is picked.
class AIModelDialog extends StatefulWidget {
  const AIModelDialog({super.key, required this.selected, required this.fetch});

  /// Id of the current model.
  final String selected;

  /// Asks the provider. The request ends early when the future that it gets completes.
  final Future<List<AIModelOption>> Function(Future<void> abort) fetch;

  @override
  State<AIModelDialog> createState() => _AIModelDialogState();
}

class _AIModelDialogState extends State<AIModelDialog> {
  final _search = TextEditingController();
  final _closed = Completer<void>();
  late Future<List<AIModelOption>> _models;

  /// More models than this can be searched.
  static const _short = 10;

  @override
  void initState() {
    super.initState();
    _ask();
  }

  void _ask() {
    // The builder listens from the next frame on. A failure before that would count as uncaught.
    _models = widget.fetch(_closed.future)..ignore();
  }

  @override
  void dispose() {
    _closed.complete();
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: _models,
    builder: (context, snapshot) {
      final waiting = snapshot.connectionState != ConnectionState.done;
      final models = waiting ? null : snapshot.data;
      final failed = !waiting && snapshot.hasError;
      final long = models != null && models.length > _short;
      final small = keyboardLeavesLittle(context);
      return AlertDialog(
        title: small ? null : Text(tr('aiSelectModel')),
        contentPadding: const EdgeInsets.symmetric(vertical: AppSpacing.lg),
        content: SizedBox(
          width: 460,
          // The search field stays where it is while the number of results changes.
          height: long ? 480 : null,
          // The highlight of a row that is partly hidden ends where the list ends.
          child: Material(
            type: MaterialType.transparency,
            child: CustomScrollView(
              shrinkWrap: !long,
              slivers: [
                if (waiting)
                  const SliverToBoxAdapter(
                    child: SizedBox(height: 96, child: Center(child: CircularProgressIndicator())),
                  ),
                if (failed) _line('${snapshot.error}', AppColors.error),
                if (long)
                  PinnedHeaderSliver(
                    child: ColoredBox(color: AppColors.raised, child: _searchField()),
                  ),
                if (models != null) ..._list(models),
              ],
            ),
          ),
        ),
        actions: small
            ? null
            : [
                TextButton(onPressed: () => Navigator.pop(context), child: Text(tr('cancel'))),
                if (failed) TextButton(onPressed: () => setState(_ask), child: Text(tr('updateRetry'))),
              ],
      );
    },
  );

  Widget _searchField() => Padding(
    padding: const EdgeInsets.fromLTRB(AppSpacing.xxl, 0, AppSpacing.xxl, AppSpacing.sm),
    child: TextField(
      controller: _search,
      // On a touch screen the keyboard would cover the list.
      autofocus: AppSpacing.hitFor(defaultTargetPlatform) == AppSpacing.hitPointer,
      autocorrect: false,
      decoration: InputDecoration(
        hintText: tr('aiModelSearchHint'),
        prefixIcon: const Icon(Icons.search, size: 18),
        isDense: true,
        border: const OutlineInputBorder(),
        contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
      ),
      style: AppTypography.label,
      onChanged: (_) => setState(() {}),
    ),
  );

  List<Widget> _list(List<AIModelOption> models) {
    final words = _search.text.toLowerCase().split(' ');
    final found = [
      for (final m in models)
        if (words.every('${m.label} ${m.id}'.toLowerCase().contains)) m,
    ];
    return [
      if (found.isEmpty) _line(tr('aiNoModels'), AppColors.text3),
      SliverList.builder(itemCount: found.length, itemBuilder: (_, i) => _row(found[i])),
    ];
  }

  Widget _row(AIModelOption model) {
    final selected = model.id == widget.selected;
    return ListTile(
      dense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: AppSpacing.xxl),
      selected: selected,
      title: Text(model.label, style: AppTypography.body),
      subtitle: model.label == model.id
          ? null
          : Text(model.id, style: AppTypography.label.copyWith(color: AppColors.text3)),
      trailing: selected ? const Icon(Icons.check, size: 18) : null,
      onTap: () => Navigator.pop(context, model.id),
    );
  }

  Widget _line(String text, Color color) => SliverToBoxAdapter(
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: AppSpacing.xxl, vertical: AppSpacing.sm),
      child: Text(text, style: AppTypography.body.copyWith(color: color)),
    ),
  );
}
