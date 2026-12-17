import 'package:flutter/material.dart';

import '../app/main_view.dart';
import '../app/model_picker.dart';
import '../app/settings.dart';
import '../app/wake_settings.dart';
import '../brain/models.dart';
import '../l10n/l10n.dart';
import 'phone_control.dart';
import 'phone_control_page.dart';
import 'remote_assistant.dart';

/// The desktop's settings on the phone: the same ones its status bar has (the models and the
/// language), in one scrolling screen. Every change goes to the desktop, which applies it. On top,
/// this phone's own: letting Minerva use it, and choosing the primary Minerva for Android assist.
class RemoteSettingsPage extends StatelessWidget {
  const RemoteSettingsPage({
    super.key,
    required this.assistant,
    this.title,
    this.isPrimaryHost,
    this.primaryHostListenable,
    this.onSetPrimary,
  });

  static const primaryHostTileKey = ValueKey('settings-primary-host');
  static const telegramProactiveSwitchKey = ValueKey('settings-telegram-proactive');

  final RemoteAssistant assistant;
  final String? title;

  /// Whether this host is currently selected as the primary Minerva for Android assist.
  final bool Function()? isPrimaryHost;

  /// Optional notifier rebuilt whenever the primary host selection changes.
  final Listenable? primaryHostListenable;

  /// Marks this host as the primary Minerva on the phone.
  final Future<void> Function()? onSetPrimary;

  static const _system = 'system';

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final listenables = <Listenable>[
      assistant,
      assistant.phoneControl,
      ?primaryHostListenable,
    ];
    return Scaffold(
      appBar: AppBar(title: Text(title == null ? l.settings : '${l.settings} · $title'), backgroundColor: Theme.of(context).scaffoldBackgroundColor),
      body: ListenableBuilder(
        listenable: Listenable.merge(listenables),
        builder: (context, _) {
          final a = assistant;
          final t = Theme.of(context).textTheme;
          final on = a.ready && a.settingsKnown;
          final showPrimaryTile = onSetPrimary != null && isPrimaryHost != null;
          final primary = showPrimaryTile && isPrimaryHost!();
          return ListView(
            padding: const EdgeInsets.only(bottom: 24),
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                child: Text(on ? l.settingsAppliedOnComputer : l.settingsOffline,
                    style: t.bodySmall?.copyWith(color: on ? Colors.white54 : kAccent)),
              ),
              if (showPrimaryTile)
                ListTile(
                  key: primaryHostTileKey,
                  leading: Icon(
                    primary ? Icons.star_rounded : Icons.star_outline_rounded,
                    color: primary ? kAccent : Colors.white54,
                  ),
                  title: Text(l.remoteHostsPrimaryTitle),
                  subtitle: Text(
                    primary ? l.remoteHostsPrimaryActive : l.remoteHostsPrimarySetAction,
                    style: TextStyle(color: primary ? kAccent : Colors.white54),
                  ),
                  trailing: primary
                      ? const Icon(Icons.check_rounded, color: kAccent)
                      : const Icon(Icons.chevron_right),
                  onTap: primary ? null : () => onSetPrimary!(),
                ),
              if (PhoneControl.supported)
                ListTile(
                  leading: const Icon(Icons.touch_app_outlined),
                  title: Text(l.phoneControl),
                  subtitle: Text(
                    a.phoneControl.running ? l.phoneControlOn : l.phoneControlOff,
                    style: TextStyle(color: a.phoneControl.running ? Colors.white54 : kAccent),
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(builder: (_) => PhoneControlPage(assistant: a)),
                  ),
                ),
              if (showPrimaryTile || PhoneControl.supported)
                const Divider(height: 24, color: Colors.white12),
              _Section(l.modelTitle),
              _modelTile(context, l.modelConversation, a.brainModel, role: ModelRole.conversation, enabled: on),
              _modelTile(context, l.modelWorkers, a.workerModel, role: ModelRole.workers, enabled: on),
              _modelTile(context, l.modelComputer, a.computerModel, role: ModelRole.computer, enabled: on),
              const Divider(height: 24, color: Colors.white12),
              ListTile(
                enabled: on,
                leading: const Icon(Icons.record_voice_over_outlined),
                title: Text(l.wakeSettingsTitle),
                subtitle: Text(
                  '${a.assistantName} · ${wakeModeLabel(l, a.wakeMode)} · ${l.wakeAliasCount(a.wakeAliases.length)}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white54),
                ),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => showDialog<void>(
                  context: context,
                  builder: (_) => WakeSettingsDialog(assistant: a),
                ),
              ),
              _menuTile<int>(
                context,
                icon: Icons.graphic_eq,
                title: l.voice,
                value: a.voice,
                enabled: on,
                items: {for (var v = 0; v < voiceCount; v++) v: voiceName(l, v)},
                onChanged: a.setVoice,
              ),
              _menuTile<String>(
                context,
                icon: Icons.translate,
                title: l.language,
                value: languageSetting.value ?? _system,
                enabled: on,
                items: {_system: l.languageSystem, for (final c in languageChoices) c: languageNames[c] ?? c},
                onChanged: (v) => a.setLanguage(v == _system ? null : v),
              ),
              const Divider(height: 24, color: Colors.white12),
              SwitchListTile(
                key: telegramProactiveSwitchKey,
                secondary: const Icon(Icons.tips_and_updates_outlined),
                title: Text(l.proactiveTelegramTitle),
                subtitle: Text(l.proactiveTelegramHelp, style: const TextStyle(color: Colors.white54)),
                value: a.telegramProactive,
                onChanged: on ? a.setTelegramProactive : null,
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _modelTile(BuildContext context, String title, ModelChoice choice,
      {required ModelRole role, required bool enabled}) {
    final l = AppLocalizations.of(context);
    final model = assistant.catalogFor(choice.provider)?.find(choice.model);
    final effort = effortFor(model, choice.effort);
    return ListTile(
      enabled: enabled,
      leading: Icon(switch (role) {
        ModelRole.conversation => Icons.memory,
        ModelRole.workers => Icons.engineering_outlined,
        ModelRole.computer => Icons.mouse_outlined,
      }),
      title: Text(title),
      subtitle: Text(
        [
          choice.provider.label,
          model?.name ?? choice.model,
          if (effort != null) effortName(l, effort),
          if (choice.fast && (model?.fast ?? false)) l.speedFast,
        ].join(' · '),
        style: const TextStyle(color: Colors.white54),
      ),
      trailing: const Icon(Icons.chevron_right),
      onTap: () => showDialog<void>(
        context: context,
        builder: (_) => ModelPicker(assistant: assistant, role: role),
      ),
    );
  }

  Widget _menuTile<T>(
    BuildContext context, {
    required IconData icon,
    required String title,
    required T value,
    required bool enabled,
    required Map<T, String> items,
    required void Function(T) onChanged,
  }) =>
      ListTile(
        enabled: enabled,
        leading: Icon(icon),
        title: Text(title),
        trailing: DropdownButton<T>(
          value: items.containsKey(value) ? value : null,
          underline: const SizedBox(),
          items: [for (final e in items.entries) DropdownMenuItem(value: e.key, child: Text(e.value))],
          onChanged: enabled ? (v) => v == null ? null : onChanged(v) : null,
        ),
      );
}

class _Section extends StatelessWidget {
  const _Section(this.title);

  final String title;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 20, 16, 6),
        child: Text(title.toUpperCase(),
            style: Theme.of(context).textTheme.labelMedium?.copyWith(color: kAccent, letterSpacing: 1.2)),
      );
}
