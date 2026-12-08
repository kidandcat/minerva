import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:path_provider/path_provider.dart';

import '../app/main_view.dart';
import '../app/settings.dart';

import '../l10n/l10n.dart';
import '../presence/presence.dart';
import '../usage/usage_rings.dart';
import 'phone_control.dart';
import 'phone_control_page.dart';
import 'pairing.dart';
import 'protocol.dart';
import 'remote_assistant.dart';
import 'remote_projects.dart';
import 'remote_settings.dart';

/// Minerva on a phone: the remote of a desktop that does all the processing. Its screens are in
/// the desktop's language setting, else the phone's.
class RemoteApp extends StatelessWidget {
  const RemoteApp({super.key});

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: Listenable.merge([languageSetting, assistantNameSetting]),
        builder: (context, _) {
          final language = languageSetting.value;
          return MaterialApp(
          title: assistantNameSetting.value,
          debugShowCheckedModeBanner: false,
          theme: minervaTheme(background: Colors.black),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          locale: language == null ? null : Locale(language),
          localeListResolutionCallback: (locales, _) => resolveLocale(locales),
          home: const RemoteHome(),
        );
        },
      );
}

class RemoteHome extends StatefulWidget {
  const RemoteHome({super.key});

  @override
  State<RemoteHome> createState() => _RemoteHomeState();
}

class _RemoteHomeState extends State<RemoteHome> with WidgetsBindingObserver {
  /// Pairing links opened from outside the app (minerva://pair?...), see MainActivity.
  static const _links = MethodChannel('minerva/link');

  /// Opened as the phone's assistant (long press on home), see AssistService.kt.
  static const _assist = MethodChannel('minerva/assist');

  RemoteAssistant? _assistant;
  bool _loaded = false;

  /// A pairing in progress: waiting for the user to allow this phone on the desktop.
  PairingClient? _pairing;

  /// An assist launch that came before the pairing was loaded.
  bool _assistPending = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _links.setMethodCallHandler((call) async {
      if (call.method == 'link' && call.arguments is String) _pair(call.arguments as String);
    });
    _assist.setMethodCallHandler((call) async {
      if (call.method == 'assist') _listenNow();
    });
    unawaited(_load());
  }

  Future<File> _pairingFile() async =>
      File('${(await getApplicationSupportDirectory()).path}/remote.json');

  Future<void> _load() async {
    try {
      if (await _assist.invokeMethod<bool>('initial') == true) _assistPending = true;
    } on MissingPluginException {
      // Not on Android.
    }
    try {
      final f = await _pairingFile();
      if (await f.exists()) {
        final m = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
        _connect(m['relay'] as String, m['key'] as String);
      }
    } catch (e) {
      debugPrint('could not read the pairing: $e');
    }
    if (mounted) setState(() => _loaded = true);
    String? initial;
    try {
      initial = await _links.invokeMethod<String>('initial');
    } on MissingPluginException {
      // No native link handler on this platform.
    }
    if (initial != null) {
      await WidgetsBinding.instance.endOfFrame;
      if (mounted) await _pair(initial);
    }
  }

  /// Pairs with the desktop in [link] (scanned here or opened from outside: any app or web page
  /// can open a minerva:// link) only once the user confirms it; false when it is not a pairing
  /// link. A link never replaces a pairing: unpair first.
  Future<bool> _pair(String link) async {
    final p = RemoteProtocol.parsePairingLink(link);
    if (p == null) return false;
    if (_assistant != null || _pairing != null) {
      if (_assistant?.key != p.key) _tell(AppLocalizations.of(context).pairWhilePaired);
      return true;
    }
    if (!await _confirmPairing(p.relay) || !mounted) return true;
    if (!p.once) {
      // A desktop from before one-time codes: its key is the room's.
      await _savePairing(p.relay, p.key);
      _connect(p.relay, p.key);
      return true;
    }
    String? deviceKey;
    final c = PairingClient(
      relay: p.relay,
      key: p.key,
      onPaired: (k) async {
        await _savePairing(p.relay, k);
        deviceKey = k;
      },
    );
    c.addListener(() {
      if (_pairing != c) return;
      switch (c.outcome) {
        case PairingOutcome.paired:
          _endPairing();
          _connect(p.relay, deviceKey!);
        case PairingOutcome.denied:
          _endPairing();
          if (mounted) _tell(AppLocalizations.of(context).pairDenied);
        case PairingOutcome.waiting:
          if (mounted) setState(() {});
      }
    });
    setState(() => _pairing = c);
    return true;
  }

  void _endPairing() {
    final c = _pairing;
    if (c == null) return;
    // Its last message (paired_ok) still has to go out.
    Timer(const Duration(milliseconds: 500), c.dispose);
    if (mounted) {
      setState(() => _pairing = null);
    } else {
      _pairing = null;
    }
  }

  Future<void> _savePairing(String relay, String key) async =>
      (await _pairingFile()).writeAsString(jsonEncode({'relay': relay, 'key': key}));

  Future<bool> _confirmPairing(String relay) async {
    final l = AppLocalizations.of(context);
    final t = Theme.of(context).textTheme;
    final ok = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        title: Text(l.pairConfirmTitle),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(l.pairConfirmBody),
            const SizedBox(height: 12),
            Text(l.pairConfirmRelay(RemoteProtocol.relayHost(relay)),
                style: t.bodySmall?.copyWith(fontFamily: 'monospace')),
            if (!RemoteProtocol.isDefaultRelay(relay)) ...[
              const SizedBox(height: 8),
              Text(l.pairConfirmForeignRelay, style: t.bodyMedium?.copyWith(color: Colors.orangeAccent)),
            ],
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: Text(l.cancel)),
          FilledButton(onPressed: () => Navigator.pop(context, true), child: Text(l.pairConfirmAction)),
        ],
      ),
    );
    return ok == true;
  }

  void _tell(String text) =>
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(text)));

  void _connect(String relay, String key) {
    _assistant?.dispose();
    final a = RemoteAssistant(relay: relay, key: key)
      ..onRekey = (newKey) async {
        // The desktop replaced a device key that was once shown on a screen.
        await _savePairing(relay, newKey);
        Timer(const Duration(milliseconds: 500), () {
          if (mounted && _assistant?.key == key) _connect(relay, newKey);
        });
      }
      ..start();
    if (_assistPending) {
      _assistPending = false;
      a.listenNow();
    }
    if (!mounted) return;
    setState(() {
      _assistant = a;
      _loaded = true;
    });
  }

  void _listenNow() {
    final a = _assistant;
    if (a == null) {
      _assistPending = true;
    } else {
      a.listenNow();
    }
  }

  Future<void> _unpair() async {
    final f = await _pairingFile();
    if (await f.exists()) await f.delete();
    _assistant?.dispose();
    setState(() => _assistant = null);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _assistant?.resumed();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _assistant?.dispose();
    _pairing?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final a = _assistant;
    return Scaffold(
      body: SafeArea(
        child: !_loaded
            ? const SizedBox.shrink()
            : _pairing != null
                ? _PairingWait(pairing: _pairing!, onCancel: _endPairing)
                : a == null
                ? _PairScreen(onCode: _pair)
                : ListenableBuilder(
                    listenable: Listenable.merge([a, a.display, a.projects]),
                    builder: (context, _) => LayoutBuilder(builder: (context, box) {
                      // The display is the screen minus the status bar.
                      a.setDisplaySize(Size(box.maxWidth, box.maxHeight - 52));
                      return MainView(
                        assistant: a,
                        compactOrb: 96,
                        orbTap: a.ready,
                        background: Colors.black,
                        leading: a.ready
                            ? Padding(
                                padding: const EdgeInsets.only(left: 8),
                                child: UsageRings(monitor: a.usage, dialSize: 34),
                              )
                            : null,
                        actions: [
                          _ProjectsButton(assistant: a),
                          IconButton(
                            tooltip: AppLocalizations.of(context).settings,
                            icon: const Icon(Icons.tune, color: Colors.white54),
                            onPressed: () => Navigator.of(context).push(
                              MaterialPageRoute<void>(builder: (_) => RemoteSettingsPage(assistant: a)),
                            ),
                          ),
                          PopupMenuButton<String>(
                            icon: const Icon(Icons.more_vert, color: Colors.white54),
                            onSelected: (v) {
                              if (v == 'unpair') _unpair();
                              if (v == 'control') {
                                Navigator.of(context).push(
                                  MaterialPageRoute<void>(builder: (_) => PhoneControlPage(assistant: a)),
                                );
                              }
                            },
                            itemBuilder: (context) => [
                              if (PhoneControl.supported)
                                PopupMenuItem(value: 'control', child: Text(AppLocalizations.of(context).phoneControl)),
                              PopupMenuItem(value: 'unpair', child: Text(AppLocalizations.of(context).unpair)),
                            ],
                          ),
                        ],
                      );
                    }),
                  ),
      ),
    );
  }
}

/// Opens the desktop's projects and workers ([RemoteProjectsPage]); its badge counts the workers
/// running now.
class _ProjectsButton extends StatelessWidget {
  const _ProjectsButton({required this.assistant});

  final RemoteAssistant assistant;

  @override
  Widget build(BuildContext context) {
    final a = assistant;
    // A desktop from before the projects board only says how many jobs run.
    final running = a.projects.known ? a.projects.runningCount : a.backgroundJobs;
    return IconButton(
      tooltip: AppLocalizations.of(context).projectsPage,
      icon: Badge(
        isLabelVisible: a.ready && running > 0,
        backgroundColor: kPresenceWorkerAccent,
        textColor: Colors.black,
        label: Text('$running'),
        child: Icon(Icons.folder_outlined, color: running > 0 && a.ready ? kPresenceWorkerAccent : Colors.white54),
      ),
      onPressed: () => Navigator.of(context).push(
        MaterialPageRoute<void>(builder: (_) => RemoteProjectsPage(assistant: a)),
      ),
    );
  }
}

/// Not paired yet: scan the QR code that Minerva shows on the desktop.
class _PairScreen extends StatefulWidget {
  const _PairScreen({required this.onCode});

  final Future<bool> Function(String link) onCode;

  @override
  State<_PairScreen> createState() => _PairScreenState();
}

class _PairScreenState extends State<_PairScreen> {
  bool _scanning = false;
  bool _busy = false;
  String? _note;

  Future<void> _onDetect(BarcodeCapture capture) async {
    if (_busy) return;
    for (final b in capture.barcodes) {
      final v = b.rawValue;
      if (v == null) continue;
      _busy = true;
      final ok = await widget.onCode(v);
      _busy = false;
      if (!mounted) return;
      // A pairing code stops the camera, whether the user confirmed it or not.
      setState(() => ok ? _scanning = false : _note = AppLocalizations.of(context).notMinervaCode);
      return;
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final l = AppLocalizations.of(context);
    return Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SizedBox(height: 24),
          Text('Minerva', textAlign: TextAlign.center,
              style: t.headlineMedium?.copyWith(color: kAccent, letterSpacing: 4)),
          const SizedBox(height: 16),
          Text(l.pairScreenInstructions,
              textAlign: TextAlign.center, style: t.bodyLarge),
          const SizedBox(height: 8),
          Text(l.pairScreenNote,
              textAlign: TextAlign.center, style: t.bodySmall?.copyWith(color: Colors.white54)),
          const SizedBox(height: 24),
          Expanded(
            child: _scanning
                ? ClipRRect(
                    borderRadius: BorderRadius.circular(16),
                    child: MobileScanner(onDetect: _onDetect),
                  )
                : Center(
                    child: FilledButton.icon(
                      onPressed: () => setState(() => _scanning = true),
                      icon: const Icon(Icons.qr_code_scanner),
                      label: Text(l.scanCode),
                    ),
                  ),
          ),
          if (_note != null) ...[
            const SizedBox(height: 12),
            Text(_note!, textAlign: TextAlign.center, style: t.bodyMedium?.copyWith(color: Colors.redAccent)),
          ],
        ],
      ),
    );
  }
}

/// Paired from a one-time code: waiting for the user to allow this phone on the desktop, with the
/// code both screens show.
class _PairingWait extends StatelessWidget {
  const _PairingWait({required this.pairing, required this.onCancel});

  final PairingClient pairing;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final l = AppLocalizations.of(context);
    return ListenableBuilder(
      listenable: pairing,
      builder: (context, _) {
        final code = pairing.code;
        return Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('Minerva', textAlign: TextAlign.center,
                  style: t.headlineMedium?.copyWith(color: kAccent, letterSpacing: 4)),
              const SizedBox(height: 32),
              if (code == null)
                Text(pairing.online ? l.remoteWaitingHost : l.remoteConnecting,
                    textAlign: TextAlign.center, style: t.bodyLarge)
              else ...[
                Text(l.pairWaitingCode, textAlign: TextAlign.center, style: t.bodyLarge),
                const SizedBox(height: 24),
                Text(code, textAlign: TextAlign.center,
                    style: t.displaySmall?.copyWith(fontFamily: 'monospace', letterSpacing: 4)),
              ],
              const SizedBox(height: 32),
              Center(child: TextButton(onPressed: onCancel, child: Text(l.cancel))),
            ],
          ),
        );
      },
    );
  }
}
