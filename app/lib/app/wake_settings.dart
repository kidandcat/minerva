import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../voice/wake_word.dart';
import 'main_view.dart';
import 'settings.dart';

/// Localized label for a [WakeMode].
String wakeModeLabel(AppLocalizations l, WakeMode mode) => switch (mode) {
      WakeMode.auto => l.wakeModeAuto,
      WakeMode.on => l.wakeModeAlways,
      WakeMode.off => l.wakeModeOff,
    };

/// Status bar button showing the configured assistant name; opens [WakeSettingsDialog].
class WakeSettingsButton extends StatelessWidget {
  const WakeSettingsButton({super.key, required this.assistant});

  final AssistantSettings assistant;

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final narrow = MediaQuery.sizeOf(context).width < 600;
    void open() => showDialog<void>(
          context: context,
          barrierColor: Colors.black26,
          builder: (_) => WakeSettingsDialog(assistant: assistant),
        );
    return ExcludeFocus(
      child: ListenableBuilder(
        listenable: assistant,
        builder: (context, _) {
          final color = assistant.wakeMode == WakeMode.on ? kAccent : Colors.white54;
          if (narrow) {
            return IconButton(
              tooltip: l.wakeSettingsTitle,
              onPressed: open,
              icon: Icon(Icons.record_voice_over_outlined, color: color),
            );
          }
          return Tooltip(
            message: l.wakeSettingsTitle,
            child: TextButton.icon(
              style: TextButton.styleFrom(foregroundColor: color),
              onPressed: open,
              icon: const Icon(Icons.record_voice_over_outlined, size: 18),
              label: Text(assistant.assistantName),
            ),
          );
        },
      ),
    );
  }
}

/// Dialog for configuring the assistant name / primary wake word, wake word mode, and allowed
/// aliases/variants (used from both the desktop status bar and the phone settings screen).
class WakeSettingsDialog extends StatefulWidget {
  const WakeSettingsDialog({super.key, required this.assistant});

  final AssistantSettings assistant;

  @override
  State<WakeSettingsDialog> createState() => _WakeSettingsDialogState();
}

class _WakeSettingsDialogState extends State<WakeSettingsDialog> {
  late final TextEditingController _nameCtrl =
      TextEditingController(text: widget.assistant.assistantName);
  final TextEditingController _aliasCtrl = TextEditingController();
  late List<String> _aliases = [...widget.assistant.wakeAliases];
  late WakeMode _mode = widget.assistant.wakeMode;
  late bool _wasMinerva = WakeWord.isDefaultName(widget.assistant.assistantName);

  @override
  void dispose() {
    _nameCtrl.dispose();
    _aliasCtrl.dispose();
    super.dispose();
  }

  bool _isDefaultMinervaAliases() {
    final current = {for (final a in _aliases) WakeWord.fold(a)};
    final defaults = {for (final a in WakeWord.defaultMinervaAliases) WakeWord.fold(a)};
    return current.length == defaults.length && current.containsAll(defaults);
  }

  void _onNameChanged(String value) {
    final trimmed = value.trim();
    final isMinerva = trimmed.isNotEmpty && WakeWord.isDefaultName(trimmed);
    setState(() {
      if (_wasMinerva && !isMinerva && _isDefaultMinervaAliases()) {
        _aliases = [];
      } else if (!_wasMinerva && isMinerva && _aliases.isEmpty) {
        _aliases = [...WakeWord.defaultMinervaAliases];
      }
      _wasMinerva = isMinerva;
    });
  }

  void _addAliases(Iterable<String> raw) {
    final trimmed = _nameCtrl.text.trim();
    final merged = WakeWord.normalizeAliases(
      [..._aliases, ...raw],
      excludeName: trimmed.isEmpty ? null : trimmed,
    );
    setState(() => _aliases = merged);
  }

  void _addFromInput() {
    final parsed = WakeWord.parseAliases(_aliasCtrl.text);
    if (parsed.isEmpty) return;
    _aliasCtrl.clear();
    _addAliases(parsed);
  }

  void _restoreDefaults() => setState(() => _aliases = [...WakeWord.defaultMinervaAliases]);

  void _save() {
    final pending = WakeWord.parseAliases(_aliasCtrl.text);
    final nextName = WakeWord.normalizeName(_nameCtrl.text);
    final nextAliases = WakeWord.normalizeAliases(
      [..._aliases, ...pending],
      excludeName: nextName,
    );
    widget.assistant.setWakeMode(_mode);
    unawaited(widget.assistant.setWakeIdentity(name: nextName, aliases: nextAliases));
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final t = Theme.of(context).textTheme;
    final media = MediaQuery.of(context);
    final narrow = media.size.width < 600;
    final padding = narrow
        ? EdgeInsets.fromLTRB(8, media.padding.top + 8, 8, media.viewInsets.bottom + media.padding.bottom + 8)
        : const EdgeInsets.only(right: 12, bottom: 56);
    final maxHeight = math.max(240.0, media.size.height - padding.vertical - 16);
    final isMinervaName = _nameCtrl.text.trim().isNotEmpty && WakeWord.isDefaultName(_nameCtrl.text);
    final modeHelp = switch (_mode) {
      WakeMode.auto => l.wakeModeAutoHelp,
      WakeMode.on => l.wakeModeAlwaysHelp,
      WakeMode.off => l.wakeModeOffHelp,
    };

    return Align(
      alignment: narrow ? Alignment.center : Alignment.bottomRight,
      child: Padding(
        padding: padding,
        child: Material(
          color: const Color(0xFF15111C),
          elevation: 12,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: const BorderSide(color: Colors.white12),
          ),
          clipBehavior: Clip.antiAlias,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: narrow ? double.infinity : 440,
              maxHeight: maxHeight,
            ),
            child: SizedBox(
              width: narrow ? double.infinity : 440,
              child: SingleChildScrollView(
                padding: EdgeInsets.fromLTRB(16, narrow ? 8 : 14, 16, 12),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(l.wakeSettingsTitle, style: t.titleMedium),
                        ),
                        if (narrow)
                          IconButton(
                            tooltip: l.close,
                            icon: const Icon(Icons.close, color: Colors.white54),
                            onPressed: () => Navigator.pop(context),
                          ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      key: const ValueKey('wake-name-field'),
                      controller: _nameCtrl,
                      maxLength: WakeWord.maxEntryLength,
                      textInputAction: TextInputAction.next,
                      onChanged: _onNameChanged,
                      decoration: InputDecoration(
                        isDense: true,
                        counterText: '',
                        labelText: l.assistantNameLabel,
                        hintText: defaultAssistantName,
                        helperText: l.assistantNameHelp,
                        helperMaxLines: 2,
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                      ),
                    ),
                    const SizedBox(height: 14),
                    Text(l.wakeModeLabel, style: t.labelMedium?.copyWith(color: Colors.white70)),
                    const SizedBox(height: 6),
                    SegmentedButton<WakeMode>(
                      showSelectedIcon: false,
                      segments: [
                        ButtonSegment(
                          value: WakeMode.auto,
                          label: Text(l.wakeModeAuto, maxLines: 1, softWrap: false, overflow: TextOverflow.ellipsis),
                        ),
                        ButtonSegment(
                          value: WakeMode.on,
                          label: Text(l.wakeModeAlways, maxLines: 1, softWrap: false, overflow: TextOverflow.ellipsis),
                        ),
                        ButtonSegment(
                          value: WakeMode.off,
                          label: Text(l.wakeModeOff, maxLines: 1, softWrap: false, overflow: TextOverflow.ellipsis),
                        ),
                      ],
                      selected: {_mode},
                      onSelectionChanged: (s) => setState(() => _mode = s.first),
                    ),
                    const SizedBox(height: 6),
                    Text(modeHelp, style: t.bodySmall?.copyWith(color: Colors.white54)),
                    const SizedBox(height: 14),
                    Row(
                      children: [
                        Expanded(
                          child: Text(l.wakeAliasesLabel, style: t.labelMedium?.copyWith(color: Colors.white70)),
                        ),
                        if (isMinervaName && !_isDefaultMinervaAliases())
                          TextButton(
                            onPressed: _restoreDefaults,
                            style: TextButton.styleFrom(
                              padding: const EdgeInsets.symmetric(horizontal: 8),
                              minimumSize: Size.zero,
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            ),
                            child: Text(l.wakeAliasesReset),
                          ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(l.wakeAliasesHelp, style: t.bodySmall?.copyWith(color: Colors.white54)),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            key: const ValueKey('wake-alias-input'),
                            controller: _aliasCtrl,
                            onSubmitted: (_) => _addFromInput(),
                            decoration: InputDecoration(
                              isDense: true,
                              hintText: l.wakeAliasesHint,
                              border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        FilledButton.tonal(
                          key: const ValueKey('wake-alias-add'),
                          onPressed: _addFromInput,
                          child: Text(l.wakeAliasesAdd),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    if (_aliases.isEmpty)
                      Text(
                        l.wakeAliasesEmpty,
                        style: t.bodySmall?.copyWith(color: Colors.white38, fontStyle: FontStyle.italic),
                      )
                    else
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxHeight: 140),
                        child: SingleChildScrollView(
                          child: Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            children: [
                              for (final alias in _aliases)
                                InputChip(
                                  label: Text(alias),
                                  visualDensity: VisualDensity.compact,
                                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                  onDeleted: () => setState(() => _aliases.remove(alias)),
                                ),
                            ],
                          ),
                        ),
                      ),
                    ListenableBuilder(
                      listenable: widget.assistant,
                      builder: (context, _) {
                        final rawName = _nameCtrl.text.trim();
                        final currentNameFold =
                            rawName.isEmpty ? '' : WakeWord.fold(WakeWord.normalizeName(rawName));
                        final aliasFolds = {for (final a in _aliases) WakeWord.fold(a)};
                        final suggestions = [
                          for (final item in widget.assistant.recentHeard)
                            if (WakeWord.fold(item) != currentNameFold && !aliasFolds.contains(WakeWord.fold(item)))
                              item,
                        ];
                        if (suggestions.isEmpty) return const SizedBox.shrink();
                        return Padding(
                          padding: const EdgeInsets.only(top: 12),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Text(l.wakeRecentHeard, style: t.bodySmall?.copyWith(color: Colors.white54)),
                              const SizedBox(height: 6),
                              Wrap(
                                spacing: 6,
                                runSpacing: 6,
                                children: [
                                  for (final item in suggestions)
                                    ActionChip(
                                      avatar: const Icon(Icons.add, size: 14),
                                      label: Text(item),
                                      visualDensity: VisualDensity.compact,
                                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                      onPressed: () => _addAliases([item]),
                                    ),
                                ],
                              ),
                            ],
                          ),
                        );
                      },
                    ),
                    const SizedBox(height: 16),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        TextButton(onPressed: () => Navigator.pop(context), child: Text(l.cancel)),
                        const SizedBox(width: 8),
                        FilledButton(
                          key: const ValueKey('wake-settings-save'),
                          onPressed: _save,
                          child: Text(l.save),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
