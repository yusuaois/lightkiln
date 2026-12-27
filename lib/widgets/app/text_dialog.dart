import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';

/// Whether the keyboard leaves little more than room for one text field, as on a landscape phone.
bool keyboardLeavesLittle(BuildContext context) {
  final keyboard = MediaQuery.viewInsetsOf(context).bottom;
  return keyboard > 0 && MediaQuery.sizeOf(context).height - keyboard < 200;
}

/// An [AlertDialog] with a text field. When [keyboardLeavesLittle], its buttons scroll with the rest, as they would
/// take the place of the field.
class TextDialog extends StatelessWidget {
  const TextDialog({super.key, required this.title, required this.content, required this.actions});

  final Widget title;
  final Widget content;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final buttonsScroll = keyboardLeavesLittle(context);
    return AlertDialog(
      title: title,
      scrollable: true,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          content,
          if (buttonsScroll) OverflowBar(alignment: MainAxisAlignment.end, spacing: 8, children: actions),
        ],
      ),
      actions: buttonsScroll ? null : actions,
    );
  }
}

/// Asks for a name. Returns it without spaces around it, or null when cancelled.
Future<String?> showNameDialog(
  BuildContext context, {
  required String title,
  required String confirm,
  String name = '',
  String? hint,
}) => showDialog<String>(
  context: context,
  builder: (_) => _NameDialog(title: title, confirm: confirm, name: name, hint: hint),
);

class _NameDialog extends StatefulWidget {
  const _NameDialog({required this.title, required this.confirm, required this.name, required this.hint});

  final String title;
  final String confirm;
  final String name;
  final String? hint;

  @override
  State<_NameDialog> createState() => _NameDialogState();
}

class _NameDialogState extends State<_NameDialog> {
  late final _name = TextEditingController(text: widget.name);

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _done() => Navigator.pop(context, _name.text.trim());

  @override
  Widget build(BuildContext context) => TextDialog(
    title: Text(widget.title),
    content: TextField(
      controller: _name,
      autofocus: true,
      textInputAction: TextInputAction.done,
      decoration: InputDecoration(hintText: widget.hint),
      onSubmitted: (_) => _done(),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: Text(tr('cancel'))),
      TextButton(onPressed: _done, child: Text(widget.confirm)),
    ],
  );
}
