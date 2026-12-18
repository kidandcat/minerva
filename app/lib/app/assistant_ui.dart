import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show GlobalKey;

import '../display/display.dart';
import '../presence/presence.dart';
import '../store/store.dart';

/// What the main screen needs from an assistant: the desktop [Assistant] that does all the
/// processing, or the phone's [RemoteAssistant] that only shows and plays what it is sent.
abstract interface class AssistantUi implements Listenable {
  /// Configured assistant name (default "Minerva").
  String get assistantName;

  DisplayController get display;
  PresenceSignal get presence;

  /// Wraps what Minerva shows, for snapshots.
  GlobalKey get screenKey;

  bool get ready;
  String? get error;

  /// Minerva is muted: nobody can hear the Mac (its output muted or at volume 0).
  bool get muted;

  /// Only the microphone is muted by the user: Minerva does not listen, but still speaks normally.
  bool get micMuted;

  /// Toggles [micMuted] (mic-only mute without silencing TTS output).
  void toggleMicMute();

  /// Automatic wake-word mode turned the orb blue after hearing a voice not recognized as the owner's.
  bool get foreignVoice;

  /// Asks the owner to confirm with fingerprint/biometric (or PIN) to exit blue mode and restore owner level 3.
  void confirmOwner();

  /// Whether an active/pending voice capture, confirmation, turn or automatic blue mode can be
  /// cancelled immediately via the red cancel button.
  bool get canCancelListening;

  /// Exits automatic wake-word (blue) mode and immediately discards any in-progress capture,
  /// pending confirmation, or active turn without executing what was just heard.
  void cancelListening();

  /// What the brain is doing right now ("Buscando en la web…"), or empty.
  String get activity;

  /// Last thing the user said.
  String get lastHeard;

  /// Background workers running.
  int get backgroundJobs;

  /// A short note about the desktop–phone link for the status bar, or empty.
  String get linkNote;

  /// The PIN asked for on screen to confirm an order is the owner's (no fingerprint to ask for, or
  /// the user chose the PIN), or null.
  PinPrompt? get pinPrompt;

  /// The PIN typed for [pinPrompt], or giving up on it.
  void submitPin(String pin);
  void cancelPin();

  /// The user tapped the home button under a view: the view goes away and the idle screen is
  /// back, as with the clear tool (the brain is not told; get_state shows the display empty).
  void goHome();

  /// Pending proactive task suggestions (up to 4) shown on the idle screen.
  ValueListenable<List<ProactiveProposal>> get pendingProposals;

  /// Atomically claims and launches the background worker for pending proposal [id].
  Future<void> launchProactiveProposal(int id);

  /// Marks pending proposal [id] as dismissed and removes it from the UI immediately.
  void dismissProactiveProposal(int id);

  /// Whether proactive task suggestions are currently being generated on demand or automatically.
  ValueListenable<bool> get generatingProactive;

  /// Canonical project name currently generating proactive task suggestions, or null when idle or
  /// generating globally across all projects.
  ValueListenable<String?> get generatingProactiveProject;

  /// Manually triggers proactive task suggestion generation immediately on demand, optionally
  /// scoped exclusively to a single [project].
  Future<void> triggerProactiveNow({String? project});

  /// Pending project view currently open on [display], or null when idle or showing a normal view.
  int? get activeProjectViewId;

  /// Opens pending project view [id] as a full Minerva `show` view on the main display.
  Future<void> openProjectView(int id);

  /// Marks pending project view [id] as dismissed so it disappears from its project card.
  void dismissProjectView(int id);

  /// Dismisses the currently open project view (if any) and returns to the idle screen.
  void dismissActiveProjectView();
}

/// A PIN asked for on screen ([AssistantUi.pinPrompt]); [seq] grows with every new one (a retry
/// after a wrong PIN too).
class PinPrompt {
  const PinPrompt({required this.seq, this.wrong = false});

  final int seq;

  /// The PIN typed before was wrong.
  final bool wrong;
}
