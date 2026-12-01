import 'package:flutter/material.dart';

/// Password/PIN input with suggestions and autocorrection disabled.
class SecretField extends StatelessWidget {
  const SecretField({
    super.key,
    required this.controller,
    required this.label,
    this.enabled,
    this.keyboardType,
  });
  final TextEditingController controller;
  final String label;
  final bool? enabled;
  final TextInputType? keyboardType;

  @override
  Widget build(BuildContext context) => TextField(
    controller: controller,
    enabled: enabled,
    keyboardType: keyboardType,
    obscureText: true,
    autocorrect: false,
    enableSuggestions: false,
    decoration: InputDecoration(labelText: label),
  );
}

class FormError extends StatelessWidget {
  const FormError(this.message, {super.key});
  final String message;

  @override
  Widget build(BuildContext context) => Text(
    message,
    style: TextStyle(color: Theme.of(context).colorScheme.error),
  );
}
