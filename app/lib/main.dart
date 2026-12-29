import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:qr_flutter/qr_flutter.dart';

import 'app/assistant.dart';
import 'app/desktop_window.dart';
import 'app/dev_env.dart';
import 'app/main_view.dart';
import 'app/model_picker.dart';
import 'app/overlay_shell.dart';
import 'app/proactive_proposals_panel.dart';
import 'app/projects_panel.dart';
import 'app/settings.dart';
import 'app/sigterm_handler.dart';
import 'app/wake_settings.dart';
import 'l10n/l10n.dart';
import 'store/legacy_data.dart';
import 'usage/usage_rings.dart';
import 'remote/pairing.dart';
import 'remote/remote_app.dart';
import 'voice/model_store.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  // On a phone Minerva is the remote of a desktop that does all the processing, held upright.
  if (Platform.isAndroid || Platform.isIOS) {
    unawaited(SystemChrome.setPreferredOrientations([DeviceOrientation.portraitUp]));
    runApp(const RemoteApp());
  } else {
    runApp(const MinervaApp());
  }
}

class MinervaApp extends StatefulWidget {
  const MinervaApp({super.key});

  @override
  State<MinervaApp> createState() => _MinervaAppState();
}

class _MinervaAppState extends State<MinervaApp> {
  final _window = DesktopWindow();
  final _models = ModelStore();
  final _assistant = ValueNotifier<Assistant?>(null);
  SigtermHandler? _sigterm;

  @override
  void initState() {
    super.initState();
    _sigterm = SigtermHandler.install(onShutdown: () {
      _assistant.value?.dispose();
      _models.dispose();
    });
    unawaited(_window.init());
    _boot();
  }

  Future<void> _boot() async {
    // Before anything creates the data folder: it may still be under the app's former name.
    if (DevEnv.get('MINERVA_DATA_DIR') == null) {
      await migrateLegacyData((await getApplicationSupportDirectory()).path);
    }
    await _models.ensure();
    if (!_models.ready) return;
    final a = Assistant(models: _models, window: _window);
    _assistant.value = a;
    await a.start();
  }

  @override
  void dispose() {
    unawaited(_sigterm?.dispose());
    _assistant.value?.dispose();
    _models.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: Listenable.merge([languageSetting, assistantNameSetting]),
        builder: (context, _) {
          final language = languageSetting.value;
          return MaterialApp(
          title: assistantNameSetting.value,
          debugShowCheckedModeBanner: false,
          theme: minervaTheme(),
          // The window covers the whole screen and is transparent: the app (its navigator, so
          // dialogs too) lives in the full view's panel, next to the orb.
          color: Colors.transparent,
          builder: (context, child) => OverlayShell(window: _window, assistant: _assistant, child: child!),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          locale: language == null ? null : Locale(language),
          localeListResolutionCallback: (_, _) => appLocale,
          home: HomePage(models: _models, assistant: _assistant),
        );
        },
      );
}

/// The full view's content: the first-run model download, then the main screen.
class HomePage extends StatelessWidget {
  const HomePage({super.key, required this.models, required this.assistant});

  final ModelStore models;
  final ValueListenable<Assistant?> assistant;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
        valueListenable: assistant,
        builder: (context, a, _) {
          if (a == null) {
            return Scaffold(
              body: ListenableBuilder(listenable: models, builder: (context, _) => _ModelsScreen(models: models)),
            );
          }
          return ListenableBuilder(
            listenable: Listenable.merge([a, a.display, a.window, a.window.panelShown]),
            builder: (context, _) => Scaffold(
              body: MainView(
                assistant: a,

                // Once the panel has become the orb, the display is not drawn (a view brings it back).
                showDisplay: a.window.panelShown.value,
                // The space bar mutes the mic only while the full view is open, not as the orb.
                micKeys: a.ready && a.window.panelShown.value,
                // Not in a narrow window, where the bar is full of buttons.
                leading: a.ready && MediaQuery.sizeOf(context).width >= 600 ? UsageRings(monitor: a.usage) : null,
                board: a.ready
                    ? ProjectsPanel(
                        workers: a.workers,
                        todos: a.todos,
                        projectViews: a.projectViews,
                        onOpenProjectView: (v) => unawaited(a.openProjectView(v.id)),
                        onDismissProjectView: (v) => a.dismissProjectView(v.id),
                        onTriggerProactive: (project) => unawaited(a.triggerProactiveNow(project: project)),
                        generatingProactive: a.generatingProactive,
                        generatingProactiveProject: a.generatingProactiveProject,
                      )
                    : null,
                reserveTopForWorkers: a.ready && a.workers.adHocBoard(limit: 1).isNotEmpty,
                actions: [
                  if (a.ready && a.phoneCallAvailable) _IncomingCallsButton(assistant: a),
                  if (a.ready) ProactiveTriggerButton(assistant: a),
                  if (a.ready) WakeSettingsButton(assistant: a),
                  if (a.ready) ModelButton(assistant: a),
                  if (a.ready) _LanguageButton(assistant: a),
                  if (a.ready) VoiceButton(assistant: a),
                  if (a.ready) _PhoneButton(assistant: a),
                ],
              ),
            ),
          );
        },
      );
}

/// First run: downloading the local voice models.
class _ModelsScreen extends StatelessWidget {
  const _ModelsScreen({required this.models});

  final ModelStore models;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final l = AppLocalizations.of(context);
    return Center(
      child: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('Minerva', style: t.headlineMedium?.copyWith(color: kAccent, letterSpacing: 4)),
            const SizedBox(height: 24),
            if (models.error != null) ...[
              Text(l.modelsDownloadFailed, style: t.bodyLarge),
              const SizedBox(height: 8),
              Text(models.error!, style: t.bodySmall?.copyWith(color: Colors.white54)),
            ] else ...[
              Text(models.status.isEmpty ? l.modelsPreparing : models.status, style: t.bodyMedium),
              const SizedBox(height: 12),
              LinearProgressIndicator(value: models.installing ? null : models.progress),
              const SizedBox(height: 8),
              Text(l.modelsFirstRunNote,
                  style: t.bodySmall?.copyWith(color: Colors.white38)),
            ],
          ],
        ),
      ),
    );
  }
}

/// Toggles automatic answering of incoming HFP phone calls (only shown when ESP32 HFP hardware is attached).
class _IncomingCallsButton extends StatelessWidget {
  const _IncomingCallsButton({required this.assistant});

  final Assistant assistant;

  @override
  Widget build(BuildContext context) {
    final on = assistant.incomingCallsEnabled;
    final l = AppLocalizations.of(context);
    return ExcludeFocus(
      child: IconButton(
        tooltip: on ? l.incomingCallsOn : l.incomingCallsOff,
        onPressed: () => assistant.setIncomingCallsEnabled(!on),
        icon: Icon(
          on ? Icons.phone_in_talk_outlined : Icons.phone_disabled_outlined,
          color: on ? kAccent : Colors.white38,
        ),
      ),
    );
  }
}

/// Opens the pairing code for the phone remote; lit while a phone is connected.
class _PhoneButton extends StatelessWidget {
  const _PhoneButton({required this.assistant});

  final Assistant assistant;

  @override
  Widget build(BuildContext context) {
    final on = assistant.onPhone;
    final l = AppLocalizations.of(context);
    return ExcludeFocus(
      child: IconButton(
        tooltip: on ? l.phoneConnected : l.phoneConnect,
        onPressed: () => showDialog<void>(context: context, builder: (_) => _PairingDialog(assistant: assistant)),
        icon: Icon(on ? Icons.phone_android : Icons.phonelink_setup_outlined,
            color: on ? kAccent : Colors.white54),
      ),
    );
  }
}

/// The QR code the Minerva app on the phone scans to pair with this Mac.
class _PairingDialog extends StatefulWidget {
  const _PairingDialog({required this.assistant});

  final Assistant assistant;

  @override
  State<_PairingDialog> createState() => _PairingDialogState();
}

class _PairingDialogState extends State<_PairingDialog> {
  /// The pairing room behind the QR code: open while this dialog is.
  late final PairingHost _host = widget.assistant.openPairing();

  @override
  void dispose() {
    unawaited(widget.assistant.closePairing());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final l = AppLocalizations.of(context);
    return ListenableBuilder(
      listenable: Listenable.merge([widget.assistant, _host]),
      builder: (context, _) {
        final a = widget.assistant;
        final request = _host.request;
        final device = a.phoneKeys.device;
        final status = a.onPhone
            ? l.pairingConnected
            : _host.state == PairingState.paired
                ? l.pairingAllowed
                : _host.online
                    ? l.pairingWaiting
                    : l.connectingToRelay;
        final asking = _host.state == PairingState.asking && request != null;
        return AlertDialog(
          title: Text(l.phoneConnect),
          content: SizedBox(
            width: 360,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (asking) ...[
                  Text(l.pairingAsk(request.platform.isEmpty ? '?' : request.platform),
                      style: t.bodyMedium, textAlign: TextAlign.center),
                  const SizedBox(height: 20),
                  Text(request.code,
                      style: t.displaySmall?.copyWith(fontFamily: 'Menlo', letterSpacing: 4, color: kAccent)),
                  const SizedBox(height: 20),
                ] else if (_host.state != PairingState.paired) ...[
                  Container(
                    color: Colors.white,
                    padding: const EdgeInsets.all(12),
                    child: QrImageView(data: _host.link, size: 260, backgroundColor: Colors.white),
                  ),
                  const SizedBox(height: 16),
                  Text(l.pairingInstructions, style: t.bodyMedium, textAlign: TextAlign.center),
                  const SizedBox(height: 12),
                ],
                Text(status, style: t.bodySmall?.copyWith(color: kAccent), textAlign: TextAlign.center),
                if (device != null && a.phoneKeys.key != null) ...[
                  const SizedBox(height: 8),
                  Text(
                    l.pairingPaired(device.platform.isEmpty ? '?' : device.platform,
                        MaterialLocalizations.of(context).formatMediumDate(device.since)),
                    style: t.bodySmall?.copyWith(color: Colors.white54),
                    textAlign: TextAlign.center,
                  ),
                ],
              ],
            ),
          ),
          actions: asking
              ? [
                  TextButton(onPressed: () => unawaited(_host.deny()), child: Text(l.pairingDeny)),
                  FilledButton(onPressed: () => unawaited(_host.allow()), child: Text(l.pairingAllow)),
                ]
              : [
                  if (a.phoneKeys.key != null)
                    TextButton(
                      onPressed: () => unawaited(a.forgetPhone()),
                      child: Text(l.pairingNewCode),
                    ),
                  FilledButton(onPressed: () => Navigator.pop(context), child: Text(l.close)),
                ],
        );
      },
    );
  }
}

/// Minerva's language: the system's, or one the app has.
class _LanguageButton extends StatelessWidget {
  const _LanguageButton({required this.assistant});

  final Assistant assistant;
  static const _system = 'system';

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final current = languageSetting.value;
    return ExcludeFocus(
      child: PopupMenuButton<String>(
        tooltip: l.language,
        icon: const Icon(Icons.translate, color: Colors.white54),
        onSelected: (v) => unawaited(assistant.setLanguage(v == _system ? null : v)),
        itemBuilder: (_) => [
          CheckedPopupMenuItem(value: _system, checked: current == null, child: Text(l.languageSystem)),
          for (final c in languageChoices)
            CheckedPopupMenuItem(value: c, checked: current == c, child: Text(languageNames[c] ?? c)),
        ],
      ),
    );
  }
}

/// The voice Minerva reads its replies with (Supertonic 3 F1–F5 / M1–M5).
class VoiceButton extends StatelessWidget {
  const VoiceButton({super.key, required this.assistant});

  final AssistantSettings assistant;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: assistant,
        builder: (context, _) {
          final l = AppLocalizations.of(context);
          return ExcludeFocus(
            child: PopupMenuButton<int>(
              tooltip: l.voice,
              icon: const Icon(Icons.graphic_eq, color: Colors.white54),
              onSelected: assistant.setVoice,
              itemBuilder: (_) => [
                for (var v = 0; v < voiceCount; v++)
                  CheckedPopupMenuItem(value: v, checked: assistant.voice == v, child: Text(voiceName(l, v))),
              ],
            ),
          );
        },
      );
}
