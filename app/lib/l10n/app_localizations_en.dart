// ignore: unused_import
import 'package:intl/intl.dart' as intl;

import 'app_localizations.dart';

// ignore_for_file: type=lint

/// The translations for English (`en`).
class AppLocalizationsEn extends AppLocalizations {
  AppLocalizationsEn([String locale = 'en']) : super(locale);

  @override
  String get modelsDownloadFailed => 'Could not download the voice models.';

  @override
  String get modelsPreparing => 'Preparing…';

  @override
  String get modelsFirstRunNote =>
      'Only the first time. Everything is processed on this Mac.';

  @override
  String modelDownloading(String model) {
    return 'Downloading $model…';
  }

  @override
  String modelInstalling(String model) {
    return 'Installing $model…';
  }

  @override
  String get modelVad => 'Voice detector';

  @override
  String get modelStt => 'Speech recognition (Parakeet v3)';

  @override
  String get modelSttEs => 'Spanish speech recognition (FastConformer)';

  @override
  String get modelVoice => 'Voice (Supertonic 3)';

  @override
  String startFailed(String error) {
    return 'Could not start: $error';
  }

  @override
  String get loadingVoice => 'Loading the voice…';

  @override
  String backgroundJobs(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count workers working',
      one: '1 worker working',
    );
    return '$_temp0';
  }

  @override
  String get goHome => 'Back to home';

  @override
  String get micMuted => 'Muted · turn the Mac\'s volume up to hear her';

  @override
  String get micOff => 'Mic muted';

  @override
  String get micOffSpace => 'Mic muted · space to unmute';

  @override
  String get micOffTap => 'Mic muted · tap to unmute';

  @override
  String orbOverlayTooltip(String name) {
    return 'Click: mute or unmute the mic · Double-click: open $name · Right-click: menu';
  }

  @override
  String get linkNoteOnPhone => 'Phone connected · the Mac is silent';

  @override
  String get phoneConnected => 'Phone connected';

  @override
  String get phoneConnect => 'Connect the phone';

  @override
  String get pairingConnected =>
      'Phone connected. While it is, the Mac neither listens nor speaks.';

  @override
  String get pairingWaiting => 'Waiting for the phone…';

  @override
  String get connectingToRelay => 'Connecting to the relay…';

  @override
  String get pairingInstructions =>
      'Scan it with the Minerva app on the phone. The code works for one phone, only while this window is open, and you allow the phone here. The phone will be the microphone, the speaker and the screen; everything is still processed on this Mac.';

  @override
  String get pairingNewCode => 'Forget the phone';

  @override
  String get close => 'Close';

  @override
  String get webhooksHelperMissing =>
      'The minerva-webhooks helper is missing from the app.';

  @override
  String webhooksHelperCrashes(int code) {
    return 'The webhooks helper quits at startup (code $code).';
  }

  @override
  String webhooksHelperFailed(String error) {
    return 'Could not start minerva-webhooks: $error';
  }

  @override
  String get webhooksStarting => 'Starting…';

  @override
  String get webhooksRequestingCert => 'Requesting the certificate…';

  @override
  String webhooksNoCert(String error) {
    return 'No certificate yet: $error';
  }

  @override
  String get webhooksOn => 'Active';

  @override
  String get activityThinking => 'Thinking…';

  @override
  String get activityCompacting => 'Summarizing the conversation…';

  @override
  String get activityWebSearch => 'Searching the web…';

  @override
  String get activityWebFetch => 'Reading a page…';

  @override
  String get activityLookingAtScreen => 'Looking at the screen…';

  @override
  String get activityPreparingDisplay => 'Preparing the display…';

  @override
  String get activityRemembering => 'Remembering…';

  @override
  String get activitySearchingHistory => 'Searching the history…';

  @override
  String get activityReadingSkill => 'Going over how it\'s done…';

  @override
  String get activityStartingWorker => 'Starting a background job…';

  @override
  String get activityCheckingWorkers => 'Checking the running jobs…';

  @override
  String get activityScheduling => 'Scheduling…';

  @override
  String get activityWebhooks => 'Setting up webhooks…';

  @override
  String get activitySendingFile => 'Sending it on Telegram…';

  @override
  String get activityTakingPhoto => 'Taking a photo…';

  @override
  String get activityRunningCommand => 'Running a command…';

  @override
  String get activityReadingFiles => 'Reading files…';

  @override
  String get activityWritingFile => 'Writing a file…';

  @override
  String get activityReadingUi => 'Reading the interface…';

  @override
  String get activityUsingComputer => 'Using the computer…';

  @override
  String get activityCalling => 'Placing a phone call…';

  @override
  String get activityContacts => 'Checking contacts…';

  @override
  String get brainError =>
      'Something went wrong with the brain. Please try again.';

  @override
  String get reminderLead => 'Just a reminder';

  @override
  String get unpair => 'Unpair from the computer';

  @override
  String get notMinervaCode => 'That code is not from Minerva.';

  @override
  String get pairScreenInstructions =>
      'On the computer, press the phone button in the bottom bar and scan the code.';

  @override
  String get pairScreenNote =>
      'The phone will be the microphone, the speaker and the screen; everything is processed on the computer.';

  @override
  String get scanCode => 'Scan the code';

  @override
  String get remoteReplaced => 'Another phone is connected to this computer';

  @override
  String get remoteConnecting => 'Connecting…';

  @override
  String get remoteWaitingHost =>
      'Waiting for the computer… (open Minerva on it)';

  @override
  String micFailed(String error) {
    return 'Could not use the microphone: $error';
  }

  @override
  String get displaySubmit => 'Send';

  @override
  String get displaySubmitted => 'Sent';

  @override
  String get displayRequired => 'Required';

  @override
  String get displayPickDate => 'Pick a date';

  @override
  String get displayVideoError => 'Can\'t play the video';

  @override
  String get displayYes => 'Yes';

  @override
  String get displayNo => 'No';

  @override
  String vaultFormTitle(String name) {
    return 'Credential: $name';
  }

  @override
  String get vaultFormNote =>
      'Saved in Minerva\'s encrypted vault on this Mac. The assistant never sees what you type here.';

  @override
  String get vaultSave => 'Save';

  @override
  String get vaultSaved => 'Saved';

  @override
  String get cancel => 'Cancel';

  @override
  String get vaultShowSecret => 'Show';

  @override
  String get vaultHideSecret => 'Hide';

  @override
  String get language => 'Language';

  @override
  String get languageSystem => 'System language';

  @override
  String get modelTitle => 'Model';

  @override
  String get modelConversation => 'Conversation';

  @override
  String get modelWorkers => 'Workers';

  @override
  String get modelComputer => 'Computer';

  @override
  String get modelSearch => 'Search models';

  @override
  String get modelDefault => 'default';

  @override
  String modelPrevious(int count) {
    return 'Previous models ($count)';
  }

  @override
  String get modelNoMatch => 'No model matches';

  @override
  String modelLoading(String agent) {
    return 'Loading $agent\'s models…';
  }

  @override
  String modelUnavailable(String agent) {
    return '$agent is not installed or not signed in. Install it and sign in from a terminal (for Antigravity: run agy; for Codex: run codex login).';
  }

  @override
  String get modelProviderNote => 'Each provider keeps its own conversation.';

  @override
  String get modelEffort => 'Effort';

  @override
  String get effortLow => 'Low';

  @override
  String get effortMedium => 'Medium';

  @override
  String get effortHigh => 'High';

  @override
  String get effortXhigh => 'Very high';

  @override
  String get effortMax => 'Max';

  @override
  String get effortUltra => 'Ultra';

  @override
  String get modelSpeed => 'Speed';

  @override
  String get speedStandard => 'Standard';

  @override
  String get speedFast => 'Fast';

  @override
  String fastUnavailable(String reason) {
    return 'Fast mode is not available: $reason';
  }

  @override
  String get fastExtraUsageDisabled =>
      'extra usage is turned off on your Claude account';

  @override
  String get modelConversationNote =>
      'The conversation goes on with the new model.';

  @override
  String get modelWorkersNote => 'Applies to workers started from now on.';

  @override
  String get modelComputerNote =>
      'Computer use: the agent Minerva hands tasks on the Mac\'s and the phone\'s screens to (apps, browser). A fast model with medium effort works best. Applies from its next task.';

  @override
  String get modelProviders => 'Providers';

  @override
  String get providerReady => 'Ready';

  @override
  String get providerChecking => 'Checking…';

  @override
  String get providerUnavailable => 'Not installed or not signed in';

  @override
  String providerLimited(String time) {
    return 'Usage limit until $time';
  }

  @override
  String providerSignedOut(String time) {
    return 'Signed out: sign in again from a terminal (retrying at $time)';
  }

  @override
  String providerUsedBy(String uses) {
    return 'In use: $uses';
  }

  @override
  String get providersNote =>
      'Minerva runs on the subscriptions of the agents installed on this Mac: Claude Code (claude), Antigravity (agy) and Codex (codex login). Connect several and add backups: when one hits its usage limit, Minerva goes on with the next.';

  @override
  String get fallbacks => 'Backups, in order';

  @override
  String get fallbacksNote =>
      'When a provider hits its usage limit, Minerva goes on with the next backup, and back to the first choice once the limit is over.';

  @override
  String get fallbacksNone =>
      'No backups: if the provider is out, Minerva says so and waits.';

  @override
  String get fallbackAdd => 'Add backup';

  @override
  String get fallbackRemove => 'Remove';

  @override
  String get fallbackUp => 'Move up';

  @override
  String get fallbackDown => 'Move down';

  @override
  String modelOnBackup(String provider, String model) {
    return '$provider is out: the conversation is on $model until it is back.';
  }

  @override
  String providerFellBack(String from, String to) {
    return '$from can\'t answer right now. I\'ll go on with $to.';
  }

  @override
  String get settings => 'Settings';

  @override
  String get settingsOffline =>
      'Connect to the computer to change its settings.';

  @override
  String get settingsAppliedOnComputer =>
      'These are the computer\'s settings: changes apply to Minerva there.';

  @override
  String get voice => 'Voice';

  @override
  String voiceFemale(int n) {
    return 'Female $n';
  }

  @override
  String voiceMale(int n) {
    return 'Male $n';
  }

  @override
  String get activityUsingPhone => 'Using the phone…';

  @override
  String get phoneControl => 'Phone control';

  @override
  String get phoneControlOn => 'On: Minerva can use this phone\'s apps';

  @override
  String get phoneControlOff => 'Off: let Minerva use this phone\'s apps';

  @override
  String get phoneControlIntro =>
      'While you talk to Minerva from this phone, it can use the phone for you: read the screen of the app in front, tap, type, scroll, open apps and take screenshots. Everything else (memories, routines, webhooks, credentials, workers) keeps running on the computer.';

  @override
  String get phoneControlAccessibility => 'Accessibility service';

  @override
  String get phoneControlAccessibilityHelp =>
      'Lets Minerva read the screen and act on it. In the list that opens, tap Minerva (under downloaded or installed apps) and turn it on.';

  @override
  String get phoneControlAccessibilityStopped =>
      'Turned on, but Android has not started it: turn it off and on again.';

  @override
  String get phoneControlRestricted =>
      'If Android says the setting is restricted (Android 13 and later, for apps not installed from a store): open the app info, tap ⋮ > Allow restricted settings, and try again.';

  @override
  String get phoneControlScreenshots => 'Screenshots';

  @override
  String get phoneControlScreenshotsAuto =>
      'Included with the accessibility service on this Android version.';

  @override
  String get phoneControlScreenshotsAsk =>
      'The first time Minerva takes a screenshot, the phone asks you: tap Start now (and tick Don\'t show again if offered).';

  @override
  String get phoneControlScreenshotsReady => 'Allowed until Minerva closes.';

  @override
  String get statusOn => 'On';

  @override
  String get statusOff => 'Off';

  @override
  String get openSettings => 'Open settings';

  @override
  String get openAppInfo => 'App info';

  @override
  String get telegramInterrupted => '(cut short: the answer was interrupted)';

  @override
  String get telegramUnsupported =>
      'I can\'t take stickers or locations here yet. Write it to me, please.';

  @override
  String get telegramDownloadFailed =>
      'I couldn\'t download that from Telegram. Try sending it again.';

  @override
  String get telegramTranscribeFailed =>
      'I couldn\'t transcribe that audio. Try again, or write it to me.';

  @override
  String get telegramNoSpeech =>
      'I couldn\'t make out any speech in that audio.';

  @override
  String get telegramBadToken =>
      'Telegram rejected the bot token: save a valid one as the credential telegram (field token).';

  @override
  String get telegramConflict =>
      'This Telegram bot has a webhook set or another program reads it: Minerva needs a bot of its own.';

  @override
  String get usageSessionLimit => '5-hour limit';

  @override
  String get usageWeekLimit => 'Weekly limit';

  @override
  String usageOtherLimit(int hours) {
    return '$hours-hour limit';
  }

  @override
  String usageLeft(int percent) {
    return '$percent% left';
  }

  @override
  String usageResets(String when) {
    return 'resets $when';
  }

  @override
  String usageProjection(int percent) {
    return 'projected $percent% by the reset';
  }

  @override
  String usageRunsOutAt(String time) {
    return 'runs out around $time';
  }

  @override
  String usageRunsOutOn(String when) {
    return 'runs out around $when';
  }

  @override
  String get usageSpent => 'limit reached';

  @override
  String get workerRunning => 'Working';

  @override
  String get workerDone => 'Done';

  @override
  String get workerFailed => 'Failed';

  @override
  String get workerStopped => 'Stopped';

  @override
  String get workerInterrupted => 'Interrupted';

  @override
  String workerAsks(String question) {
    return 'Waiting for your answer: $question';
  }

  @override
  String get workerStarting => 'Getting started…';

  @override
  String workersMore(int count) {
    return '+$count more';
  }

  @override
  String get projectsPage => 'Projects and workers';

  @override
  String get projectsInProgress => 'In progress';

  @override
  String get projectsRecentWorkers => 'Recent workers';

  @override
  String get projectsAll => 'Projects';

  @override
  String get projectsNone => 'No projects or workers yet.';

  @override
  String get projectsUnknown =>
      'The computer has not sent its projects. Update Minerva on it to see them here.';

  @override
  String projectEdited(String when) {
    return 'Edited $when';
  }

  @override
  String get timeJustNow => 'just now';

  @override
  String timeMinutesAgo(int count) {
    return '$count min ago';
  }

  @override
  String timeHoursAgo(int count) {
    return '$count h ago';
  }

  @override
  String timeDaysAgo(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count days ago',
      one: 'yesterday',
    );
    return '$_temp0';
  }

  @override
  String get modelSpeaker => 'Voice identification (CAM++)';

  @override
  String get confirmIdentityActivity => 'Confirm it\'s you…';

  @override
  String get confirmIdentityTitle => 'Is it you?';

  @override
  String get confirmIdentityReason =>
      'confirm it\'s you before acting on what you said';

  @override
  String confirmIdentityPrompt(String name) {
    return '$name isn\'t sure it was your voice.';
  }

  @override
  String get confirmUsePin => 'Use PIN';

  @override
  String get identityNotConfirmed =>
      'I couldn\'t confirm it was you, so I\'m leaving it.';

  @override
  String get identityNoMethod =>
      'I can\'t confirm it\'s you: there\'s no fingerprint here and no PIN is set.';

  @override
  String get pinEnter => 'Type your PIN';

  @override
  String get pinWrong => 'Wrong PIN, try again';

  @override
  String get save => 'Save';

  @override
  String pairingAsk(String platform) {
    return 'A phone ($platform) wants to pair. Allow it only if your phone shows this same code:';
  }

  @override
  String get pairingAllow => 'Allow';

  @override
  String get pairingDeny => 'Refuse';

  @override
  String get pairingAllowed => 'Phone allowed. It connects in a moment.';

  @override
  String pairingPaired(String platform, String date) {
    return 'Paired phone: $platform, since $date.';
  }

  @override
  String get pairConfirmTitle => 'Pair with this computer?';

  @override
  String get pairConfirmBody =>
      'Pair only if you just scanned the code on your own computer. That computer will hear through this phone\'s microphone, can use its camera and, if you allow it, its screen.';

  @override
  String pairConfirmRelay(String host) {
    return 'Relay: $host';
  }

  @override
  String get pairConfirmForeignRelay =>
      'This is not Minerva\'s usual relay. Pair only if you run it yourself.';

  @override
  String get pairConfirmAction => 'Pair';

  @override
  String get pairWhilePaired =>
      'This phone is already paired. To pair it with another computer, unpair it first (menu ⋮).';

  @override
  String get pairWaitingCode =>
      'Check that the computer shows this same code and allow the phone there:';

  @override
  String get pairDenied => 'The computer refused the pairing.';

  @override
  String get wakeSettingsTitle => 'Name & wake word';

  @override
  String get assistantNameLabel => 'Assistant name / wake word';

  @override
  String get assistantNameHelp =>
      'Used to wake the assistant, in its prompt and window title.';

  @override
  String get wakeModeLabel => 'When to require the wake word';

  @override
  String get wakeModeAuto => 'Auto';

  @override
  String get wakeModeAlways => 'Always';

  @override
  String get wakeModeOff => 'Off';

  @override
  String get wakeModeAutoHelp =>
      'Turns on automatically when another voice is heard.';

  @override
  String get wakeModeAlwaysHelp =>
      'Always required — ideal when two assistants share a room.';

  @override
  String get wakeModeOffHelp => 'Never required; listens directly.';

  @override
  String get wakeAliasesLabel => 'Allowed aliases / variants';

  @override
  String get wakeAliasesHelp =>
      'Misrecognitions or synonyms that also trigger the wake word and boost local speech recognition. Separate several with commas.';

  @override
  String get wakeAliasesHint => 'e.g. Atena, Athena, Tenea';

  @override
  String get wakeAliasesAdd => 'Add';

  @override
  String get wakeAliasesReset => 'Restore defaults';

  @override
  String get wakeAliasesEmpty =>
      'No aliases yet — only the main name (and close spellings) will match.';

  @override
  String get wakeRecentHeard => 'Recently heard — tap to add';

  @override
  String wakeAliasCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count aliases',
      one: '1 alias',
      zero: 'no aliases',
    );
    return '$_temp0';
  }

  @override
  String get confirmOwnerButton => 'It\'s me';

  @override
  String get confirmOwnerTooltip =>
      'Confirm with fingerprint to return to owner mode';

  @override
  String get cancelListeningTooltip =>
      'Exit blue mode and discard what was just heard';

  @override
  String get incomingCallsOn => 'Auto-answer incoming calls: ON';

  @override
  String get incomingCallsOff => 'Auto-answer incoming calls: OFF';

  @override
  String get remoteHostsTitle => 'Computers';

  @override
  String get remoteHostsAdd => 'Add computer';

  @override
  String get remoteHostsAddQr => 'Scan QR code';

  @override
  String get remoteHostsAddLink => 'Paste pairing link';

  @override
  String get remoteHostsEditTitle => 'Edit computer';

  @override
  String get remoteHostsNameLabel => 'Name';

  @override
  String get remoteHostsNameHint => 'e.g. Home Mac, Office Mac';

  @override
  String get remoteHostsLinkLabel => 'Pairing link';

  @override
  String remoteHostsRemoveTitle(String name) {
    return 'Remove $name?';
  }

  @override
  String remoteHostsRemoveBody(String name) {
    return 'This phone will disconnect from $name and forget its pairing.';
  }

  @override
  String get remoteHostsAlreadyPaired => 'This computer is already paired.';

  @override
  String get remoteHostsConnected => 'Connected';

  @override
  String get remoteHostsOffline => 'Offline';

  @override
  String get remoteMultiLimits => 'Limits';

  @override
  String get remoteMultiLimitsNone => 'No usage limits reported yet.';

  @override
  String get remoteMultiAllOrbs => 'All';

  @override
  String get remoteMultiShowView => 'Open view';

  @override
  String get remoteMultiSpeaking => 'Speaking';

  @override
  String get remoteMultiQueued => 'Waiting';

  @override
  String get remoteMultiListening => 'Listening';

  @override
  String get remoteMultiSoloMic => 'Listen only to this one';

  @override
  String get remoteRemove => 'Remove';

  @override
  String get todosTitle => 'To-dos';

  @override
  String get todoMarkDone => 'Mark as done';

  @override
  String assistOpenApp(String name) {
    return 'Open $name';
  }

  @override
  String assistSayName(String name) {
    return 'Say \"$name\"…';
  }

  @override
  String get listeningNotificationActive => 'Listening…';

  @override
  String listeningNotificationWake(String name) {
    return 'Standby (say $name)…';
  }

  @override
  String get listeningNotificationWakeMulti => 'Standby (wake word)…';

  @override
  String get listeningNotificationMute => 'Mute';

  @override
  String get remoteHostsPrimaryBadge => 'Primary';

  @override
  String get remoteHostsPrimaryTitle => 'Primary Minerva';

  @override
  String get remoteHostsPrimaryHelp =>
      'The primary Minerva answers when you invoke the Android assistant.';

  @override
  String get remoteHostsPrimaryTooltip =>
      'Primary Minerva for Android assistant';

  @override
  String get remoteHostsSetPrimaryTooltip => 'Set as primary Minerva';

  @override
  String get remoteHostsPrimaryActive => 'Used by the Android assistant';

  @override
  String get remoteHostsPrimarySetAction =>
      'Tap to use this Minerva for the Android assistant';

  @override
  String get proactiveTelegramTitle => 'Proactive suggestions';

  @override
  String get proactiveTelegramHelp =>
      'Suggest up to 4 tasks in Minerva after 1 h idle when weekly limits are green';

  @override
  String get proactiveTriggerTooltip => 'Suggest tasks now';

  @override
  String get proactiveTriggerGenerating => 'Generating task suggestions…';

  @override
  String proactiveProjectTriggerTooltip(String project) {
    return 'Suggest tasks for $project';
  }

  @override
  String proactiveProjectTriggerGenerating(String project) {
    return 'Generating suggestions for $project…';
  }

  @override
  String get proactiveButtonLaunch => '🚀 Launch';

  @override
  String get proactiveButtonLaunched => '✅ Launched';

  @override
  String proactiveLaunchedToast(int id) {
    return 'Worker #$id launched';
  }

  @override
  String get proactiveAlreadyLaunched => 'Already launched';

  @override
  String get proactiveNotFound => 'This proposal is no longer available';

  @override
  String get proactiveProjectMissing => 'Project folder no longer exists';

  @override
  String get proactiveLaunchFailed => 'Could not launch the worker';

  @override
  String get proactiveCardLaunch => 'Launch';

  @override
  String get proactiveCardLaunchTooltip => 'Launch background worker';

  @override
  String get proactiveCardDismissTooltip => 'Dismiss suggestion';

  @override
  String get proactiveCardGenericProject => 'General';

  @override
  String get proactiveSectionTitle => 'Proactive suggestions';

  @override
  String get projectViewOpenTooltip => 'Open view';

  @override
  String get projectViewDismissTooltip => 'Dismiss';

  @override
  String get projectViewDismissAndCloseTooltip => 'Dismiss and close view';
}
