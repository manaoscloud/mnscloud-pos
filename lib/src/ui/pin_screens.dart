import 'package:flutter/material.dart';

import '../security/seller_pin.dart';
import '../state/pos_controller.dart';
import 'access_shell.dart';
import 'strings.dart';

/// First sign-in of an operator on an installed app: the PIN that opens the register later.
class PinSetupView extends StatefulWidget {
  const PinSetupView({super.key, required this.controller});
  final PosController controller;

  @override
  State<PinSetupView> createState() => _PinSetupViewState();
}

class _PinSetupViewState extends State<PinSetupView> {
  final _pin = TextEditingController();
  final _confirm = TextEditingController();
  final _current = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _pin.dispose();
    _confirm.dispose();
    _current.dispose();
    super.dispose();
  }

  void _save() {
    final s = S.of(context);
    if (!SellerPin.valid(_pin.text)) {
      setState(() => _error = s.t('pinInvalid'));
    } else if (_pin.text != _confirm.text) {
      setState(() => _error = s.t('pinMismatch'));
    } else {
      widget.controller.changePin(_current.text, _pin.text);
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AccessHeading(eyebrow: s.t('app'), title: s.t('pinCreateTitle'), subtitle: s.t('pinCreateHelp')),
        _PinField(controller: _current, label: s.t('currentPin'), next: true),
        _PinField(key: const Key('pinNew'), controller: _pin, label: s.t('pinNew'), next: true),
        const SizedBox(height: 16),
        _PinField(
          key: const Key('pinConfirm'),
          controller: _confirm,
          label: s.t('pinConfirm'),
          onSubmitted: _save,
          error: _error,
        ),
        const SizedBox(height: 24),
        FilledButton(key: const Key('pinSave'), onPressed: widget.controller.busy ? null : _save, child: Text(s.t('pinSave'))),
      ],
    );
  }
}

class _PinField extends StatelessWidget {
  const _PinField({
    super.key,
    required this.controller,
    required this.label,
    this.onSubmitted,
    this.error,
    this.next = false,
  });
  final TextEditingController controller;
  final String label;
  final VoidCallback? onSubmitted;
  final String? error;
  final bool next;

  @override
  Widget build(BuildContext context) => TextField(
    controller: controller,
    decoration: InputDecoration(labelText: label, errorText: error),
    keyboardType: TextInputType.number,
    obscureText: true,
    enableSuggestions: false,
    autocorrect: false,
    maxLength: SellerPin.maxLength,
    textInputAction: next ? TextInputAction.next : TextInputAction.done,
    onSubmitted: onSubmitted == null ? null : (_) => onSubmitted!(),
  );
}
