import 'package:flutter/material.dart';

import '../state/pos_controller.dart';
import 'strings.dart';

class ActivationView extends StatefulWidget {
  const ActivationView({super.key, required this.controller});
  final PosController controller;
  @override
  State<ActivationView> createState() => _ActivationViewState();
}

class _ActivationViewState extends State<ActivationView> {
  final code = TextEditingController();
  final name = TextEditingController();
  @override
  void dispose() {
    code.dispose();
    name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      Text(S.of(context).t('activateRegister')),
      TextField(
        controller: code,
        decoration: InputDecoration(labelText: S.of(context).t('activationCode')),
      ),
      TextField(
        controller: name,
        decoration: InputDecoration(labelText: S.of(context).t('deviceName')),
      ),
      const SizedBox(height: 20),
      FilledButton(
        onPressed: widget.controller.busy ? null : () => widget.controller.activate(code.text, name.text),
        child: Text(S.of(context).t('activateRegister')),
      ),
    ],
  );
}

class SupervisorDialog extends StatefulWidget {
  const SupervisorDialog({super.key, required this.action});
  final String action;
  @override
  State<SupervisorDialog> createState() => _SupervisorDialogState();
}

class _SupervisorDialogState extends State<SupervisorDialog> {
  final code = TextEditingController();
  final pin = TextEditingController();
  @override
  void dispose() {
    code.dispose();
    pin.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(S.of(context).t('supervisor')),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        TextField(
          controller: code,
          keyboardType: TextInputType.number,
          decoration: InputDecoration(labelText: S.of(context).t('sellerCode')),
        ),
        TextField(
          controller: pin,
          keyboardType: TextInputType.number,
          obscureText: true,
          enableSuggestions: false,
          autocorrect: false,
          decoration: const InputDecoration(labelText: 'PIN'),
        ),
      ],
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: Text(S.of(context).t('cancel'))),
      FilledButton(
        onPressed: () => Navigator.pop(context, (code: code.text, pin: pin.text)),
        child: Text(S.of(context).t('authorize')),
      ),
    ],
  );
}
