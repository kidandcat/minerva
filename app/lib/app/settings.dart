import 'package:flutter/foundation.dart';

import '../brain/fallback.dart';
import '../brain/models.dart';
import '../l10n/l10n.dart';
import '../voice/wake_word.dart';

/// Default assistant name and wake word.
const String defaultAssistantName = WakeWord.defaultName;

/// Current assistant name for top-level app titles and shell chrome.
final assistantNameSetting = ValueNotifier<String>(defaultAssistantName);

/// Minerva's settings, as the status bar on the Mac and the settings screen on the phone change
/// them: the desktop [Assistant] applies them itself, the phone's [RemoteAssistant] sends them
/// to the desktop (see [RemoteProtocol]), which applies them and sends back what it now has. The
/// language is [languageSetting] on both.
abstract interface class AssistantSettings implements Listenable {
  /// Configured assistant name and primary wake word (default "Minerva").
  String get assistantName;

  /// Allowed wake-word aliases / variants boosted in local STT and matched at the start of speech.
  List<String> get wakeAliases;

  /// When wake-word matching is required for mic input.
  WakeMode get wakeMode;

  /// Recent short STT transcripts heard by the desktop, for quick alias adding.
  List<String> get recentHeard;

  /// Updates the assistant name / primary wake word and its allowed aliases.
  Future<void> setWakeIdentity({required String name, required List<String> aliases});

  /// Updates when the wake word is required (`auto`, `on`, or `off`).
  void setWakeMode(WakeMode mode);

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

  /// The Supertonic 3 speaker the replies are read with, 0 to [voiceCount] - 1.
  int get voice;
  void setVoice(int voice);

  /// Whether Minerva proactively sends task suggestions with launch buttons on Telegram when idle
  /// and weekly usage limits are green (default `true`).
  bool get telegramProactive;
  void setTelegramProactive(bool enabled);
}

/// Wake word mode: the assistant only takes what is said starting with its wake word (voice from
/// the Mac or the phone; not Telegram or the display), always, never, or for [defaultWakeTimeout]
/// minutes after a voice that is not the owner's ([WakeMode.auto]). Configurable in settings
/// (`kv.wake_mode`) and persisted across restarts alongside `kv.wake_timeout`.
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

/// The voice Minerva speaks with until the user picks another (F2).
const defaultVoice = 1;

/// [voice] if it is one, else null.
int? validVoice(int? voice) => voice != null && voice >= 0 && voice < voiceCount ? voice : null;

/// A voice by name, as the voice menus show it.
String voiceName(AppLocalizations l, int voice) => voice < 5 ? l.voiceFemale(voice + 1) : l.voiceMale(voice - 4);
