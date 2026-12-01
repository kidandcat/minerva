import 'package:flutter/foundation.dart';

import '../brain/fallback.dart';
import '../brain/models.dart';
import '../l10n/l10n.dart';

/// Minerva's settings, as the status bar on the Mac and the settings screen on the phone change
/// them: the desktop [Assistant] applies them itself, the phone's [RemoteAssistant] sends them
/// to the desktop (see [RemoteProtocol]), which applies them and sends back what it now has. The
/// language is [languageSetting] on both.
abstract interface class AssistantSettings implements Listenable {
  /// The conversation's model (the main brain), the workers' and computer use's (the
  /// computer-use workers, which use the Mac's and the phone's screens).
  ModelChoice get brainModel;
  ModelChoice get workerModel;
  ModelChoice get computerModel;

  /// The models of [provider]'s installed agent (null until it first reported them).
  ModelCatalog? catalogFor(BrainProvider provider);

  /// Providers whose agent is not installed or not signed in.
  Set<BrainProvider> get unavailableProviders;

  /// Why Claude Code says fast mode can't be used on this account, else null.
  String? get fastUnavailable;

  void setBrainModel(ModelChoice choice);
  void setWorkerModel(ModelChoice choice);
  void setComputerModel(ModelChoice choice);

  /// Backups of the conversation's model, the workers' and computer use's, in order: when a provider hits its
  /// usage limit, Minerva goes on with the next one whose provider is not out, and back to the
  /// first once its limit is over (see lib/brain/fallback.dart).
  List<ModelChoice> get brainFallbacks;
  List<ModelChoice> get workerFallbacks;
  List<ModelChoice> get computerFallbacks;
  void setBrainFallbacks(List<ModelChoice> fallbacks);
  void setWorkerFallbacks(List<ModelChoice> fallbacks);
  void setComputerFallbacks(List<ModelChoice> fallbacks);

  /// What the conversation runs on now: [brainModel], or a backup while its provider is out.
  ModelChoice get activeBrainModel;

  /// Until when [provider] is out (usage limit, or signed out) and why; null when it can be used.
  ProviderOut? providerOut(BrainProvider provider);

  /// [code] one of [languageChoices], or null to follow the OS.
  Future<void> setLanguage(String? code);

}

/// Wake word mode: Minerva only takes what is said to her starting with "Minerva" (voice from the
/// Mac or the phone; not Telegram or the display), always, never, or for [defaultWakeTimeout]
/// minutes after a voice that is not the owner's ([WakeMode.auto]). Not a setting any more: the
/// store's `wake_mode` and `wake_timeout`, else these defaults, read at launch.
enum WakeMode { off, on, auto }

const defaultWakeMode = WakeMode.auto;

/// Minutes automatic wake word mode stays on after the last voice that is not the owner's; also
/// how long a voice counts as around when confirming the owner's voice ([VoiceGate.conversation]).
const defaultWakeTimeout = 1;

/// The owner's voice profile: loading the model, enrolling, ready, or unavailable (the model
/// failed: automatic mode and confirming then do nothing).
enum VoiceIdState { off, loading, enrolling, ready, failed }

/// How many voices there are: 0–4 are female (F1–F5), 5–9 male (M1–M5).
const voiceCount = 10;

/// The voice Minerva speaks with (F2): no longer a setting.
const defaultVoice = 1;
