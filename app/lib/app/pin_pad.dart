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
  const PinPad({super.key, required this.prompt, required this.onSubmit, required this.onCancel});

  final PinPrompt prompt;
  final void Function(String pin) onSubmit;
  final VoidCallback onCancel;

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
            Text(l.confirmIdentityPrompt, textAlign: TextAlign.center, style: t.bodySmall?.copyWith(color: Colors.white54)),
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

/// Sets, changes or removes the confirmation PIN (the Mac's status bar, the phone's settings).
Future<void> showVoicePinDialog(BuildContext context, AssistantSettings assistant) =>
    showDialog<void>(context: context, builder: (_) => _VoicePinDialog(assistant: assistant));

class _VoicePinDialog extends StatefulWidget {
  const _VoicePinDialog({required this.assistant});

  final AssistantSettings assistant;

  @override
  State<_VoicePinDialog> createState() => _VoicePinDialogState();
}

class _VoicePinDialogState extends State<_VoicePinDialog> {
  final _current = TextEditingController();
  final _pin = TextEditingController();
  final _repeat = TextEditingController();
  String? _error;
  bool _busy = false;

  @override
  void dispose() {
    _current.dispose();
    _pin.dispose();
    _repeat.dispose();
    super.dispose();
  }

  Future<void> _apply({required bool remove}) async {
    final l = AppLocalizations.of(context);
    if (!remove) {
      if (!VoicePin.valid(_pin.text)) return setState(() => _error = l.voicePinInvalid);
      if (_pin.text != _repeat.text) return setState(() => _error = l.voicePinMismatch);
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final has = widget.assistant.hasVoicePin;
    final ok = await widget.assistant.setVoicePin(current: has ? _current.text : null, pin: remove ? null : _pin.text);
    if (!mounted) return;
    if (ok) return Navigator.of(context).pop();
    setState(() {
      _busy = false;
      _error = l.voicePinRefused;
    });
  }

  Widget _field(TextEditingController c, String label, {bool autofocus = false}) => TextField(
        controller: c,
        autofocus: autofocus,
        obscureText: true,
        keyboardType: TextInputType.number,
        inputFormatters: [FilteringTextInputFormatter.digitsOnly],
        maxLength: VoicePin.maxLength,
        decoration: InputDecoration(labelText: label, counterText: ''),
      );

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final t = Theme.of(context).textTheme;
    final has = widget.assistant.hasVoicePin;
    return AlertDialog(
      title: Text(l.voicePinTitle),
      content: SizedBox(
        width: 320,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(l.voicePinIntro, style: t.bodySmall?.copyWith(color: Colors.white54)),
            if (has) _field(_current, l.voicePinCurrent, autofocus: true),
            _field(_pin, l.voicePinNew, autofocus: !has),
            _field(_repeat, l.voicePinRepeat),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: Text(_error!, style: t.bodySmall?.copyWith(color: Colors.redAccent)),
              ),
          ],
        ),
      ),
      actions: [
        if (has)
          TextButton(onPressed: _busy ? null : () => _apply(remove: true), child: Text(l.voicePinRemove)),
        TextButton(onPressed: _busy ? null : () => Navigator.of(context).pop(), child: Text(l.cancel)),
        FilledButton(onPressed: _busy ? null : () => _apply(remove: false), child: Text(l.save)),
      ],
    );
  }
}
