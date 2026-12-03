import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../l10n/l10n.dart';
import '../voice/voice_pin.dart';
import 'assistant_ui.dart';
import 'main_view.dart';
import 'settings.dart';

/// The PIN asked for over the orb to confirm an order is the owner's ([AssistantUi.pinPrompt]),
/// on the Mac and on the phone.
class PinPad extends StatefulWidget {
  const PinPad({
    super.key,
    required this.prompt,
    required this.onSubmit,
    required this.onCancel,
    this.assistantName = defaultAssistantName,
  });

  final PinPrompt prompt;
  final void Function(String pin) onSubmit;
  final VoidCallback onCancel;
  final String assistantName;

  @override
  State<PinPad> createState() => _PinPadState();
}

class _PinPadState extends State<PinPad> {
  final _field = TextEditingController();

  @override
  void didUpdateWidget(PinPad old) {
    super.didUpdateWidget(old);
    if (old.prompt.seq != widget.prompt.seq) _field.clear();
  }

  @override
  void dispose() {
    _field.dispose();
    super.dispose();
  }

  void _submit() {
    final pin = _field.text;
    if (pin.isEmpty) return;
    _field.clear();
    widget.onSubmit(pin);
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final t = Theme.of(context).textTheme;
    return CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.escape): widget.onCancel},
      child: Container(
        width: 320,
        padding: const EdgeInsets.fromLTRB(24, 20, 24, 12),
        decoration: BoxDecoration(
          color: const Color(0xF0120C1C),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: kAccent.withValues(alpha: 0.45)),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.lock_outline, color: kAccent),
            const SizedBox(height: 8),
            Text(l.confirmIdentityTitle, style: t.titleMedium?.copyWith(color: kAccent)),
            const SizedBox(height: 4),
            Text(l.confirmIdentityPrompt(widget.assistantName), textAlign: TextAlign.center, style: t.bodySmall?.copyWith(color: Colors.white54)),
            const SizedBox(height: 12),
            TextField(
              key: const ValueKey('pin-pad-field'),
              controller: _field,
              autofocus: true,
              obscureText: true,
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              maxLength: VoicePin.maxLength,
              textAlign: TextAlign.center,
              style: t.headlineSmall?.copyWith(letterSpacing: 8),
              decoration: InputDecoration(
                counterText: '',
                hintText: l.pinEnter,
                hintStyle: t.bodyMedium?.copyWith(color: Colors.white38, letterSpacing: 0),
                errorText: widget.prompt.wrong ? l.pinWrong : null,
              ),
              onSubmitted: (_) => _submit(),
            ),
            const SizedBox(height: 8),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(onPressed: widget.onCancel, child: Text(l.cancel)),
                FilledButton(onPressed: _submit, child: const Text('OK')),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
