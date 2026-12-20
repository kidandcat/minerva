import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:intl/intl.dart' as intl;

import 'app_localizations_en.dart';
import 'app_localizations_es.dart';

// ignore_for_file: type=lint

/// Callers can lookup localized strings with an instance of AppLocalizations
/// returned by `AppLocalizations.of(context)`.
///
/// Applications need to include `AppLocalizations.delegate()` in their app's
/// `localizationDelegates` list, and the locales they support in the app's
/// `supportedLocales` list. For example:
///
/// ```dart
/// import 'l10n/app_localizations.dart';
///
/// return MaterialApp(
///   localizationsDelegates: AppLocalizations.localizationsDelegates,
///   supportedLocales: AppLocalizations.supportedLocales,
///   home: MyApplicationHome(),
/// );
/// ```
///
/// ## Update pubspec.yaml
///
/// Please make sure to update your pubspec.yaml to include the following
/// packages:
///
/// ```yaml
/// dependencies:
///   # Internationalization support.
///   flutter_localizations:
///     sdk: flutter
///   intl: any # Use the pinned version from flutter_localizations
///
///   # Rest of dependencies
/// ```
///
/// ## iOS Applications
///
/// iOS applications define key application metadata, including supported
/// locales, in an Info.plist file that is built into the application bundle.
/// To configure the locales supported by your app, you’ll need to edit this
/// file.
///
/// First, open your project’s ios/Runner.xcworkspace Xcode workspace file.
/// Then, in the Project Navigator, open the Info.plist file under the Runner
/// project’s Runner folder.
///
/// Next, select the Information Property List item, select Add Item from the
/// Editor menu, then select Localizations from the pop-up menu.
///
/// Select and expand the newly-created Localizations item then, for each
/// locale your application supports, add a new item and select the locale
/// you wish to add from the pop-up menu in the Value field. This list should
/// be consistent with the languages listed in the AppLocalizations.supportedLocales
/// property.
abstract class AppLocalizations {
  AppLocalizations(String locale)
    : localeName = intl.Intl.canonicalizedLocale(locale.toString());

  final String localeName;

  static AppLocalizations of(BuildContext context) {
    return Localizations.of<AppLocalizations>(context, AppLocalizations)!;
  }

  static const LocalizationsDelegate<AppLocalizations> delegate =
      _AppLocalizationsDelegate();

  /// A list of this localizations delegate along with the default localizations
  /// delegates.
  ///
  /// Returns a list of localizations delegates containing this delegate along with
  /// GlobalMaterialLocalizations.delegate, GlobalCupertinoLocalizations.delegate,
  /// and GlobalWidgetsLocalizations.delegate.
  ///
  /// Additional delegates can be added by appending to this list in
  /// MaterialApp. This list does not have to be used at all if a custom list
  /// of delegates is preferred or required.
  static const List<LocalizationsDelegate<dynamic>> localizationsDelegates =
      <LocalizationsDelegate<dynamic>>[
        delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
      ];

  /// A list of this localizations delegate's supported locales.
  static const List<Locale> supportedLocales = <Locale>[
    Locale('en'),
    Locale('es'),
  ];

  /// First run: the voice models failed to download.
  ///
  /// In en, this message translates to:
  /// **'Could not download the voice models.'**
  String get modelsDownloadFailed;

  /// First run: before the first download starts.
  ///
  /// In en, this message translates to:
  /// **'Preparing…'**
  String get modelsPreparing;

  /// First run: under the download progress.
  ///
  /// In en, this message translates to:
  /// **'Only the first time. Everything is processed on this Mac.'**
  String get modelsFirstRunNote;

  /// First run: a voice model is downloading.
  ///
  /// In en, this message translates to:
  /// **'Downloading {model}…'**
  String modelDownloading(String model);

  /// First run: a downloaded voice model is unpacking.
  ///
  /// In en, this message translates to:
  /// **'Installing {model}…'**
  String modelInstalling(String model);

  /// Name of the voice activity detection model.
  ///
  /// In en, this message translates to:
  /// **'Voice detector'**
  String get modelVad;

  /// Name of the speech recognition model.
  ///
  /// In en, this message translates to:
  /// **'Speech recognition (Parakeet v3)'**
  String get modelStt;

  /// Name of the Spanish speech recognition model.
  ///
  /// In en, this message translates to:
  /// **'Spanish speech recognition (FastConformer)'**
  String get modelSttEs;

  /// Name of the text-to-speech model.
  ///
  /// In en, this message translates to:
  /// **'Voice (Supertonic 3)'**
  String get modelVoice;

  /// The assistant failed to start.
  ///
  /// In en, this message translates to:
  /// **'Could not start: {error}'**
  String startFailed(String error);

  /// Status bar while the assistant starts.
  ///
  /// In en, this message translates to:
  /// **'Loading the voice…'**
  String get loadingVoice;

  /// Status bar: workers running in the background.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{1 worker working} other{{count} workers working}}'**
  String backgroundJobs(int count);

  /// Tooltip of the small home button under a view: clears it and shows the idle screen.
  ///
  /// In en, this message translates to:
  /// **'Back to home'**
  String get goHome;

  /// Status bar note while nobody can hear the Mac (output muted or at volume 0).
  ///
  /// In en, this message translates to:
  /// **'Muted · turn the Mac\'s volume up to hear her'**
  String get micMuted;

  /// Status bar note while only the microphone is muted (Minerva still speaks), on the phone.
  ///
  /// In en, this message translates to:
  /// **'Mic muted'**
  String get micOff;

  /// Status bar note on the Mac while only the microphone is muted (Minerva still speaks): the space bar unmutes it.
  ///
  /// In en, this message translates to:
  /// **'Mic muted · space to unmute'**
  String get micOffSpace;

  /// Status bar note on the phone while only the microphone is muted (Minerva still speaks): a tap on it or on the orb unmutes it.
  ///
  /// In en, this message translates to:
  /// **'Mic muted · tap to unmute'**
  String get micOffTap;

  /// Tooltip of the floating orb over the other apps (overlay): a click toggles the mic-only mute, a double click opens the full view, a right click shows the menu.
  ///
  /// In en, this message translates to:
  /// **'Click: mute or unmute the mic · Double-click: open {name} · Right-click: menu'**
  String orbOverlayTooltip(String name);

  /// Status bar on the Mac while the phone remote is connected.
  ///
  /// In en, this message translates to:
  /// **'Phone connected · the Mac is silent'**
  String get linkNoteOnPhone;

  /// Tooltip of the phone button while a phone is connected.
  ///
  /// In en, this message translates to:
  /// **'Phone connected'**
  String get phoneConnected;

  /// Tooltip of the phone button and title of the pairing dialog.
  ///
  /// In en, this message translates to:
  /// **'Connect the phone'**
  String get phoneConnect;

  /// Pairing dialog status.
  ///
  /// In en, this message translates to:
  /// **'Phone connected. While it is, the Mac neither listens nor speaks.'**
  String get pairingConnected;

  /// Pairing dialog status.
  ///
  /// In en, this message translates to:
  /// **'Waiting for the phone…'**
  String get pairingWaiting;

  /// Pairing and webhooks status: reaching the relay server.
  ///
  /// In en, this message translates to:
  /// **'Connecting to the relay…'**
  String get connectingToRelay;

  /// Pairing dialog, under the QR code.
  ///
  /// In en, this message translates to:
  /// **'Scan it with the Minerva app on the phone. The code works for one phone, only while this window is open, and you allow the phone here. The phone will be the microphone, the speaker and the screen; everything is still processed on this Mac.'**
  String get pairingInstructions;

  /// Pairing dialog button: forget the paired phone (it can no longer connect).
  ///
  /// In en, this message translates to:
  /// **'Forget the phone'**
  String get pairingNewCode;

  /// Dialog button.
  ///
  /// In en, this message translates to:
  /// **'Close'**
  String get close;

  /// Webhooks status.
  ///
  /// In en, this message translates to:
  /// **'The minerva-webhooks helper is missing from the app.'**
  String get webhooksHelperMissing;

  /// Webhooks status.
  ///
  /// In en, this message translates to:
  /// **'The webhooks helper quits at startup (code {code}).'**
  String webhooksHelperCrashes(int code);

  /// Webhooks status.
  ///
  /// In en, this message translates to:
  /// **'Could not start minerva-webhooks: {error}'**
  String webhooksHelperFailed(String error);

  /// Webhooks status.
  ///
  /// In en, this message translates to:
  /// **'Starting…'**
  String get webhooksStarting;

  /// Webhooks status.
  ///
  /// In en, this message translates to:
  /// **'Requesting the certificate…'**
  String get webhooksRequestingCert;

  /// Webhooks status.
  ///
  /// In en, this message translates to:
  /// **'No certificate yet: {error}'**
  String webhooksNoCert(String error);

  /// Webhooks status.
  ///
  /// In en, this message translates to:
  /// **'Active'**
  String get webhooksOn;

  /// What the assistant is doing (spoken aloud).
  ///
  /// In en, this message translates to:
  /// **'Thinking…'**
  String get activityThinking;

  /// What the assistant is doing (spoken aloud).
  ///
  /// In en, this message translates to:
  /// **'Summarizing the conversation…'**
  String get activityCompacting;

  /// What the assistant is doing (spoken aloud).
  ///
  /// In en, this message translates to:
  /// **'Searching the web…'**
  String get activityWebSearch;

  /// What the assistant is doing (spoken aloud).
  ///
  /// In en, this message translates to:
  /// **'Reading a page…'**
  String get activityWebFetch;

  /// What the assistant is doing (spoken aloud).
  ///
  /// In en, this message translates to:
  /// **'Looking at the screen…'**
  String get activityLookingAtScreen;

  /// What the assistant is doing (spoken aloud).
  ///
  /// In en, this message translates to:
  /// **'Preparing the display…'**
  String get activityPreparingDisplay;

  /// What the assistant is doing (spoken aloud).
  ///
  /// In en, this message translates to:
  /// **'Remembering…'**
  String get activityRemembering;

  /// What the assistant is doing (spoken aloud).
  ///
  /// In en, this message translates to:
  /// **'Searching the history…'**
  String get activitySearchingHistory;

  /// What the assistant is doing (spoken aloud).
  ///
  /// In en, this message translates to:
  /// **'Going over how it\'s done…'**
  String get activityReadingSkill;

  /// What the assistant is doing (spoken aloud).
  ///
  /// In en, this message translates to:
  /// **'Starting a background job…'**
  String get activityStartingWorker;

  /// What the assistant is doing (spoken aloud).
  ///
  /// In en, this message translates to:
  /// **'Checking the running jobs…'**
  String get activityCheckingWorkers;

  /// What the assistant is doing (spoken aloud).
  ///
  /// In en, this message translates to:
  /// **'Scheduling…'**
  String get activityScheduling;

  /// What the assistant is doing (spoken aloud).
  ///
  /// In en, this message translates to:
  /// **'Setting up webhooks…'**
  String get activityWebhooks;

  /// What the assistant is doing (spoken aloud).
  ///
  /// In en, this message translates to:
  /// **'Sending it on Telegram…'**
  String get activitySendingFile;

  /// What the assistant is doing (spoken aloud).
  ///
  /// In en, this message translates to:
  /// **'Taking a photo…'**
  String get activityTakingPhoto;

  /// What the assistant is doing (spoken aloud).
  ///
  /// In en, this message translates to:
  /// **'Running a command…'**
  String get activityRunningCommand;

  /// What the assistant is doing (spoken aloud).
  ///
  /// In en, this message translates to:
  /// **'Reading files…'**
  String get activityReadingFiles;

  /// What the assistant is doing (spoken aloud).
  ///
  /// In en, this message translates to:
  /// **'Writing a file…'**
  String get activityWritingFile;

  /// What the assistant is doing (spoken aloud).
  ///
  /// In en, this message translates to:
  /// **'Reading the interface…'**
  String get activityReadingUi;

  /// What the assistant is doing (spoken aloud).
  ///
  /// In en, this message translates to:
  /// **'Using the computer…'**
  String get activityUsingComputer;

  /// What the assistant is doing while placing a phone call.
  ///
  /// In en, this message translates to:
  /// **'Placing a phone call…'**
  String get activityCalling;

  /// What the assistant is doing while reading or updating the contacts directory.
  ///
  /// In en, this message translates to:
  /// **'Checking contacts…'**
  String get activityContacts;

  /// Spoken when the brain's turn fails.
  ///
  /// In en, this message translates to:
  /// **'Something went wrong with the brain. Please try again.'**
  String get brainError;

  /// How the assistant starts a reminder said aloud (the brain is told to use it).
  ///
  /// In en, this message translates to:
  /// **'Just a reminder'**
  String get reminderLead;

  /// Phone menu item.
  ///
  /// In en, this message translates to:
  /// **'Unpair from the computer'**
  String get unpair;

  /// Phone pairing screen: the scanned QR is not a pairing code.
  ///
  /// In en, this message translates to:
  /// **'That code is not from Minerva.'**
  String get notMinervaCode;

  /// Phone pairing screen.
  ///
  /// In en, this message translates to:
  /// **'On the computer, press the phone button in the bottom bar and scan the code.'**
  String get pairScreenInstructions;

  /// Phone pairing screen.
  ///
  /// In en, this message translates to:
  /// **'The phone will be the microphone, the speaker and the screen; everything is processed on the computer.'**
  String get pairScreenNote;

  /// Phone pairing screen button.
  ///
  /// In en, this message translates to:
  /// **'Scan the code'**
  String get scanCode;

  /// Phone status.
  ///
  /// In en, this message translates to:
  /// **'Another phone is connected to this computer'**
  String get remoteReplaced;

  /// Phone status.
  ///
  /// In en, this message translates to:
  /// **'Connecting…'**
  String get remoteConnecting;

  /// Phone status.
  ///
  /// In en, this message translates to:
  /// **'Waiting for the computer… (open Minerva on it)'**
  String get remoteWaitingHost;

  /// Phone error.
  ///
  /// In en, this message translates to:
  /// **'Could not use the microphone: {error}'**
  String micFailed(String error);

  /// Display form: default submit button.
  ///
  /// In en, this message translates to:
  /// **'Send'**
  String get displaySubmit;

  /// Display form: after submitting.
  ///
  /// In en, this message translates to:
  /// **'Sent'**
  String get displaySubmitted;

  /// Display form: required field.
  ///
  /// In en, this message translates to:
  /// **'Required'**
  String get displayRequired;

  /// Display form: empty date field.
  ///
  /// In en, this message translates to:
  /// **'Pick a date'**
  String get displayPickDate;

  /// Display: video failed.
  ///
  /// In en, this message translates to:
  /// **'Can\'t play the video'**
  String get displayVideoError;

  /// Display form: switch on.
  ///
  /// In en, this message translates to:
  /// **'Yes'**
  String get displayYes;

  /// Display form: switch off.
  ///
  /// In en, this message translates to:
  /// **'No'**
  String get displayNo;

  /// Title of the form that asks for a credential.
  ///
  /// In en, this message translates to:
  /// **'Credential: {name}'**
  String vaultFormTitle(String name);

  /// Note under the credential form's description.
  ///
  /// In en, this message translates to:
  /// **'Saved in Minerva\'s encrypted vault on this Mac. The assistant never sees what you type here.'**
  String get vaultFormNote;

  /// Credential form: submit button.
  ///
  /// In en, this message translates to:
  /// **'Save'**
  String get vaultSave;

  /// Credential form: after saving (followed by a check mark).
  ///
  /// In en, this message translates to:
  /// **'Saved'**
  String get vaultSaved;

  /// Cancel button.
  ///
  /// In en, this message translates to:
  /// **'Cancel'**
  String get cancel;

  /// Tooltip: reveal a secret field.
  ///
  /// In en, this message translates to:
  /// **'Show'**
  String get vaultShowSecret;

  /// Tooltip: hide a secret field.
  ///
  /// In en, this message translates to:
  /// **'Hide'**
  String get vaultHideSecret;

  /// Tooltip of the language button in the bottom bar.
  ///
  /// In en, this message translates to:
  /// **'Language'**
  String get language;

  /// Language menu item: follow the operating system's language.
  ///
  /// In en, this message translates to:
  /// **'System language'**
  String get languageSystem;

  /// Tooltip and title of the picker of the Claude model Minerva runs on.
  ///
  /// In en, this message translates to:
  /// **'Model'**
  String get modelTitle;

  /// No description provided for @modelConversation.
  ///
  /// In en, this message translates to:
  /// **'Conversation'**
  String get modelConversation;

  /// No description provided for @modelWorkers.
  ///
  /// In en, this message translates to:
  /// **'Workers'**
  String get modelWorkers;

  /// Tab of the model picker (and settings row) for computer use: the agent that uses the Mac's and the phone's screens.
  ///
  /// In en, this message translates to:
  /// **'Computer'**
  String get modelComputer;

  /// No description provided for @modelSearch.
  ///
  /// In en, this message translates to:
  /// **'Search models'**
  String get modelSearch;

  /// No description provided for @modelDefault.
  ///
  /// In en, this message translates to:
  /// **'default'**
  String get modelDefault;

  /// No description provided for @modelPrevious.
  ///
  /// In en, this message translates to:
  /// **'Previous models ({count})'**
  String modelPrevious(int count);

  /// No description provided for @modelNoMatch.
  ///
  /// In en, this message translates to:
  /// **'No model matches'**
  String get modelNoMatch;

  /// No description provided for @modelLoading.
  ///
  /// In en, this message translates to:
  /// **'Loading {agent}\'s models…'**
  String modelLoading(String agent);

  /// No description provided for @modelUnavailable.
  ///
  /// In en, this message translates to:
  /// **'{agent} is not installed or not signed in. Install it and sign in from a terminal (for Antigravity: run agy; for Codex: run codex login).'**
  String modelUnavailable(String agent);

  /// No description provided for @modelProviderNote.
  ///
  /// In en, this message translates to:
  /// **'Each provider keeps its own conversation.'**
  String get modelProviderNote;

  /// No description provided for @modelEffort.
  ///
  /// In en, this message translates to:
  /// **'Effort'**
  String get modelEffort;

  /// No description provided for @effortLow.
  ///
  /// In en, this message translates to:
  /// **'Low'**
  String get effortLow;

  /// No description provided for @effortMedium.
  ///
  /// In en, this message translates to:
  /// **'Medium'**
  String get effortMedium;

  /// No description provided for @effortHigh.
  ///
  /// In en, this message translates to:
  /// **'High'**
  String get effortHigh;

  /// No description provided for @effortXhigh.
  ///
  /// In en, this message translates to:
  /// **'Very high'**
  String get effortXhigh;

  /// No description provided for @effortMax.
  ///
  /// In en, this message translates to:
  /// **'Max'**
  String get effortMax;

  /// No description provided for @effortUltra.
  ///
  /// In en, this message translates to:
  /// **'Ultra'**
  String get effortUltra;

  /// No description provided for @modelSpeed.
  ///
  /// In en, this message translates to:
  /// **'Speed'**
  String get modelSpeed;

  /// No description provided for @speedStandard.
  ///
  /// In en, this message translates to:
  /// **'Standard'**
  String get speedStandard;

  /// No description provided for @speedFast.
  ///
  /// In en, this message translates to:
  /// **'Fast'**
  String get speedFast;

  /// No description provided for @fastUnavailable.
  ///
  /// In en, this message translates to:
  /// **'Fast mode is not available: {reason}'**
  String fastUnavailable(String reason);

  /// No description provided for @fastExtraUsageDisabled.
  ///
  /// In en, this message translates to:
  /// **'extra usage is turned off on your Claude account'**
  String get fastExtraUsageDisabled;

  /// No description provided for @modelConversationNote.
  ///
  /// In en, this message translates to:
  /// **'The conversation goes on with the new model.'**
  String get modelConversationNote;

  /// No description provided for @modelWorkersNote.
  ///
  /// In en, this message translates to:
  /// **'Applies to workers started from now on.'**
  String get modelWorkersNote;

  /// No description provided for @modelComputerNote.
  ///
  /// In en, this message translates to:
  /// **'Computer use: the agent Minerva hands tasks on the Mac\'s and the phone\'s screens to (apps, browser). A fast model with medium effort works best. Applies from its next task.'**
  String get modelComputerNote;

  /// Model picker tab: the AI providers (Claude, Antigravity, Codex) and their status.
  ///
  /// In en, this message translates to:
  /// **'Providers'**
  String get modelProviders;

  /// No description provided for @providerReady.
  ///
  /// In en, this message translates to:
  /// **'Ready'**
  String get providerReady;

  /// No description provided for @providerChecking.
  ///
  /// In en, this message translates to:
  /// **'Checking…'**
  String get providerChecking;

  /// No description provided for @providerUnavailable.
  ///
  /// In en, this message translates to:
  /// **'Not installed or not signed in'**
  String get providerUnavailable;

  /// No description provided for @providerLimited.
  ///
  /// In en, this message translates to:
  /// **'Usage limit until {time}'**
  String providerLimited(String time);

  /// No description provided for @providerSignedOut.
  ///
  /// In en, this message translates to:
  /// **'Signed out: sign in again from a terminal (retrying at {time})'**
  String providerSignedOut(String time);

  /// No description provided for @providerUsedBy.
  ///
  /// In en, this message translates to:
  /// **'In use: {uses}'**
  String providerUsedBy(String uses);

  /// No description provided for @providersNote.
  ///
  /// In en, this message translates to:
  /// **'Minerva runs on the subscriptions of the agents installed on this Mac: Claude Code (claude), Antigravity (agy) and Codex (codex login). Connect several and add backups: when one hits its usage limit, Minerva goes on with the next.'**
  String get providersNote;

  /// No description provided for @fallbacks.
  ///
  /// In en, this message translates to:
  /// **'Backups, in order'**
  String get fallbacks;

  /// No description provided for @fallbacksNote.
  ///
  /// In en, this message translates to:
  /// **'When a provider hits its usage limit, Minerva goes on with the next backup, and back to the first choice once the limit is over.'**
  String get fallbacksNote;

  /// No description provided for @fallbacksNone.
  ///
  /// In en, this message translates to:
  /// **'No backups: if the provider is out, Minerva says so and waits.'**
  String get fallbacksNone;

  /// No description provided for @fallbackAdd.
  ///
  /// In en, this message translates to:
  /// **'Add backup'**
  String get fallbackAdd;

  /// No description provided for @fallbackRemove.
  ///
  /// In en, this message translates to:
  /// **'Remove'**
  String get fallbackRemove;

  /// No description provided for @fallbackUp.
  ///
  /// In en, this message translates to:
  /// **'Move up'**
  String get fallbackUp;

  /// No description provided for @fallbackDown.
  ///
  /// In en, this message translates to:
  /// **'Move down'**
  String get fallbackDown;

  /// No description provided for @modelOnBackup.
  ///
  /// In en, this message translates to:
  /// **'{provider} is out: the conversation is on {model} until it is back.'**
  String modelOnBackup(String provider, String model);

  /// Spoken (or sent on Telegram) when the brain's provider hits its usage limit and Minerva moves to the next backup.
  ///
  /// In en, this message translates to:
  /// **'{from} can\'t answer right now. I\'ll go on with {to}.'**
  String providerFellBack(String from, String to);

  /// Phone: title of the settings screen and tooltip of its button.
  ///
  /// In en, this message translates to:
  /// **'Settings'**
  String get settings;

  /// Phone settings screen while the computer is not connected.
  ///
  /// In en, this message translates to:
  /// **'Connect to the computer to change its settings.'**
  String get settingsOffline;

  /// Phone settings screen: note at the top.
  ///
  /// In en, this message translates to:
  /// **'These are the computer\'s settings: changes apply to Minerva there.'**
  String get settingsAppliedOnComputer;

  /// Setting: the voice Minerva reads its replies with.
  ///
  /// In en, this message translates to:
  /// **'Voice'**
  String get voice;

  /// One of the female voices.
  ///
  /// In en, this message translates to:
  /// **'Female {n}'**
  String voiceFemale(int n);

  /// One of the male voices.
  ///
  /// In en, this message translates to:
  /// **'Male {n}'**
  String voiceMale(int n);

  /// What the assistant is doing (spoken aloud).
  ///
  /// In en, this message translates to:
  /// **'Using the phone…'**
  String get activityUsingPhone;

  /// Phone settings item: let Minerva use this phone's apps.
  ///
  /// In en, this message translates to:
  /// **'Phone control'**
  String get phoneControl;

  /// Phone control status line.
  ///
  /// In en, this message translates to:
  /// **'On: Minerva can use this phone\'s apps'**
  String get phoneControlOn;

  /// Phone control status line.
  ///
  /// In en, this message translates to:
  /// **'Off: let Minerva use this phone\'s apps'**
  String get phoneControlOff;

  /// Phone control page intro.
  ///
  /// In en, this message translates to:
  /// **'While you talk to Minerva from this phone, it can use the phone for you: read the screen of the app in front, tap, type, scroll, open apps and take screenshots. Everything else (memories, routines, webhooks, credentials, workers) keeps running on the computer.'**
  String get phoneControlIntro;

  /// Phone control step 1.
  ///
  /// In en, this message translates to:
  /// **'Accessibility service'**
  String get phoneControlAccessibility;

  /// Phone control step 1 help.
  ///
  /// In en, this message translates to:
  /// **'Lets Minerva read the screen and act on it. In the list that opens, tap Minerva (under downloaded or installed apps) and turn it on.'**
  String get phoneControlAccessibilityHelp;

  /// The service is enabled but not running.
  ///
  /// In en, this message translates to:
  /// **'Turned on, but Android has not started it: turn it off and on again.'**
  String get phoneControlAccessibilityStopped;

  /// Help for Android's restricted settings.
  ///
  /// In en, this message translates to:
  /// **'If Android says the setting is restricted (Android 13 and later, for apps not installed from a store): open the app info, tap ⋮ > Allow restricted settings, and try again.'**
  String get phoneControlRestricted;

  /// Phone control step 3.
  ///
  /// In en, this message translates to:
  /// **'Screenshots'**
  String get phoneControlScreenshots;

  /// Screenshots need nothing else (Android 11+).
  ///
  /// In en, this message translates to:
  /// **'Included with the accessibility service on this Android version.'**
  String get phoneControlScreenshotsAuto;

  /// Screenshots need the screen capture prompt (before Android 11).
  ///
  /// In en, this message translates to:
  /// **'The first time Minerva takes a screenshot, the phone asks you: tap Start now (and tick Don\'t show again if offered).'**
  String get phoneControlScreenshotsAsk;

  /// Screen capture allowed in this run.
  ///
  /// In en, this message translates to:
  /// **'Allowed until Minerva closes.'**
  String get phoneControlScreenshotsReady;

  /// A permission is granted.
  ///
  /// In en, this message translates to:
  /// **'On'**
  String get statusOn;

  /// A permission is not granted.
  ///
  /// In en, this message translates to:
  /// **'Off'**
  String get statusOff;

  /// Button: open the phone's settings for this permission.
  ///
  /// In en, this message translates to:
  /// **'Open settings'**
  String get openSettings;

  /// Button: open Minerva's app info in the phone's settings.
  ///
  /// In en, this message translates to:
  /// **'App info'**
  String get openAppInfo;

  /// Appended on Telegram to the part of an answer already written when the turn was interrupted (for instance by speaking to the Mac).
  ///
  /// In en, this message translates to:
  /// **'(cut short: the answer was interrupted)'**
  String get telegramInterrupted;

  /// Telegram reply to a message Minerva can't read.
  ///
  /// In en, this message translates to:
  /// **'I can\'t take stickers or locations here yet. Write it to me, please.'**
  String get telegramUnsupported;

  /// Telegram reply when a photo or file fails to download.
  ///
  /// In en, this message translates to:
  /// **'I couldn\'t download that from Telegram. Try sending it again.'**
  String get telegramDownloadFailed;

  /// Telegram reply when a voice note or audio file can't be decoded or transcribed.
  ///
  /// In en, this message translates to:
  /// **'I couldn\'t transcribe that audio. Try again, or write it to me.'**
  String get telegramTranscribeFailed;

  /// Telegram reply when a voice note or audio file has no recognizable speech.
  ///
  /// In en, this message translates to:
  /// **'I couldn\'t make out any speech in that audio.'**
  String get telegramNoSpeech;

  /// Telegram channel status.
  ///
  /// In en, this message translates to:
  /// **'Telegram rejected the bot token: save a valid one as the credential telegram (field token).'**
  String get telegramBadToken;

  /// Telegram channel status.
  ///
  /// In en, this message translates to:
  /// **'This Telegram bot has a webhook set or another program reads it: Minerva needs a bot of its own.'**
  String get telegramConflict;

  /// Usage rings tooltip (status bar): a provider's plan limit.
  ///
  /// In en, this message translates to:
  /// **'5-hour limit'**
  String get usageSessionLimit;

  /// Usage rings tooltip (status bar): a provider's plan limit.
  ///
  /// In en, this message translates to:
  /// **'Weekly limit'**
  String get usageWeekLimit;

  /// Usage rings tooltip (status bar): a provider's plan limit.
  ///
  /// In en, this message translates to:
  /// **'{hours}-hour limit'**
  String usageOtherLimit(int hours);

  /// Usage rings tooltip (status bar): a provider's plan limit.
  ///
  /// In en, this message translates to:
  /// **'{percent}% left'**
  String usageLeft(int percent);

  /// Usage rings tooltip (status bar): a provider's plan limit.
  ///
  /// In en, this message translates to:
  /// **'resets {when}'**
  String usageResets(String when);

  /// Usage card (status bar): a limit's projection at the current pace.
  ///
  /// In en, this message translates to:
  /// **'projected {percent}% by the reset'**
  String usageProjection(int percent);

  /// Usage card (status bar): a limit's projection at the current pace.
  ///
  /// In en, this message translates to:
  /// **'runs out around {time}'**
  String usageRunsOutAt(String time);

  /// Usage card (status bar): a limit's projection at the current pace.
  ///
  /// In en, this message translates to:
  /// **'runs out around {when}'**
  String usageRunsOutOn(String when);

  /// Usage card (status bar): a limit's projection at the current pace.
  ///
  /// In en, this message translates to:
  /// **'limit reached'**
  String get usageSpent;

  /// Workers panel: a worker's status while it runs.
  ///
  /// In en, this message translates to:
  /// **'Working'**
  String get workerRunning;

  /// Workers panel: a worker that finished.
  ///
  /// In en, this message translates to:
  /// **'Done'**
  String get workerDone;

  /// Workers panel: a worker that failed.
  ///
  /// In en, this message translates to:
  /// **'Failed'**
  String get workerFailed;

  /// Workers panel: a worker that was stopped.
  ///
  /// In en, this message translates to:
  /// **'Stopped'**
  String get workerStopped;

  /// Workers panel: a worker cut short when the app closed.
  ///
  /// In en, this message translates to:
  /// **'Interrupted'**
  String get workerInterrupted;

  /// A running worker's line on the board while its ask_user question waits for the user's answer.
  ///
  /// In en, this message translates to:
  /// **'Waiting for your answer: {question}'**
  String workerAsks(String question);

  /// Workers panel: a running worker with no progress note yet.
  ///
  /// In en, this message translates to:
  /// **'Getting started…'**
  String get workerStarting;

  /// Workers panel: workers that do not fit.
  ///
  /// In en, this message translates to:
  /// **'+{count} more'**
  String workersMore(int count);

  /// Phone: the page listing the computer's projects and workers, and its button's tooltip.
  ///
  /// In en, this message translates to:
  /// **'Projects and workers'**
  String get projectsPage;

  /// Phone projects page: the section of projects and workers with a worker running now.
  ///
  /// In en, this message translates to:
  /// **'In progress'**
  String get projectsInProgress;

  /// Phone projects page: workers outside any project that finished recently.
  ///
  /// In en, this message translates to:
  /// **'Recent workers'**
  String get projectsRecentWorkers;

  /// Phone projects page: the section of the other projects, most recently active first.
  ///
  /// In en, this message translates to:
  /// **'Projects'**
  String get projectsAll;

  /// Phone projects page: the computer has no projects and no recent workers.
  ///
  /// In en, this message translates to:
  /// **'No projects or workers yet.'**
  String get projectsNone;

  /// Phone projects page: connected to a computer whose Minerva is too old to send its projects (or not connected yet).
  ///
  /// In en, this message translates to:
  /// **'The computer has not sent its projects. Update Minerva on it to see them here.'**
  String get projectsUnknown;

  /// Projects panel (left of the orb): when a project's folder last changed, for a project no worker ran in.
  ///
  /// In en, this message translates to:
  /// **'Edited {when}'**
  String projectEdited(String when);

  /// Projects panel: something that happened less than a minute ago.
  ///
  /// In en, this message translates to:
  /// **'just now'**
  String get timeJustNow;

  /// Projects panel: something that happened minutes ago.
  ///
  /// In en, this message translates to:
  /// **'{count} min ago'**
  String timeMinutesAgo(int count);

  /// Projects panel: something that happened hours ago.
  ///
  /// In en, this message translates to:
  /// **'{count} h ago'**
  String timeHoursAgo(int count);

  /// Projects panel: something that happened days ago.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{yesterday} other{{count} days ago}}'**
  String timeDaysAgo(int count);

  /// Name of the speaker-embedding model.
  ///
  /// In en, this message translates to:
  /// **'Voice identification (CAM++)'**
  String get modelSpeaker;

  /// Status while Minerva waits for the owner's fingerprint or PIN (also spoken).
  ///
  /// In en, this message translates to:
  /// **'Confirm it\'s you…'**
  String get confirmIdentityActivity;

  /// Title of the fingerprint prompt and the PIN pad.
  ///
  /// In en, this message translates to:
  /// **'Is it you?'**
  String get confirmIdentityTitle;

  /// Touch ID dialog on the Mac, read after "Minerva is trying to".
  ///
  /// In en, this message translates to:
  /// **'confirm it\'s you before acting on what you said'**
  String get confirmIdentityReason;

  /// Subtitle of the phone's fingerprint prompt and of the PIN pad.
  ///
  /// In en, this message translates to:
  /// **'{name} isn\'t sure it was your voice.'**
  String confirmIdentityPrompt(String name);

  /// Button of the fingerprint prompt that types the PIN instead.
  ///
  /// In en, this message translates to:
  /// **'Use PIN'**
  String get confirmUsePin;

  /// Spoken: the order was dropped because the owner did not confirm.
  ///
  /// In en, this message translates to:
  /// **'I couldn\'t confirm it was you, so I\'m leaving it.'**
  String get identityNotConfirmed;

  /// Spoken: no way to confirm, the order was dropped.
  ///
  /// In en, this message translates to:
  /// **'I can\'t confirm it\'s you: there\'s no fingerprint here and no PIN is set.'**
  String get identityNoMethod;

  /// PIN pad: what to do.
  ///
  /// In en, this message translates to:
  /// **'Type your PIN'**
  String get pinEnter;

  /// PIN pad: the PIN typed before was wrong.
  ///
  /// In en, this message translates to:
  /// **'Wrong PIN, try again'**
  String get pinWrong;

  /// Button: save.
  ///
  /// In en, this message translates to:
  /// **'Save'**
  String get save;

  /// Pairing dialog on the Mac: a phone scanned the code and asks to pair.
  ///
  /// In en, this message translates to:
  /// **'A phone ({platform}) wants to pair. Allow it only if your phone shows this same code:'**
  String pairingAsk(String platform);

  /// Pairing dialog button on the Mac: allow the phone.
  ///
  /// In en, this message translates to:
  /// **'Allow'**
  String get pairingAllow;

  /// Pairing dialog button on the Mac: refuse the phone.
  ///
  /// In en, this message translates to:
  /// **'Refuse'**
  String get pairingDeny;

  /// Pairing dialog status after allowing a phone.
  ///
  /// In en, this message translates to:
  /// **'Phone allowed. It connects in a moment.'**
  String get pairingAllowed;

  /// Pairing dialog: the phone paired now.
  ///
  /// In en, this message translates to:
  /// **'Paired phone: {platform}, since {date}.'**
  String pairingPaired(String platform, String date);

  /// Phone: confirmation before pairing from a code or link.
  ///
  /// In en, this message translates to:
  /// **'Pair with this computer?'**
  String get pairConfirmTitle;

  /// Phone: confirmation before pairing.
  ///
  /// In en, this message translates to:
  /// **'Pair only if you just scanned the code on your own computer. That computer will hear through this phone\'s microphone, can use its camera and, if you allow it, its screen.'**
  String get pairConfirmBody;

  /// Phone: the relay server of the pairing link.
  ///
  /// In en, this message translates to:
  /// **'Relay: {host}'**
  String pairConfirmRelay(String host);

  /// Phone: warning when the pairing link uses another relay.
  ///
  /// In en, this message translates to:
  /// **'This is not Minerva\'s usual relay. Pair only if you run it yourself.'**
  String get pairConfirmForeignRelay;

  /// Phone: button that confirms the pairing.
  ///
  /// In en, this message translates to:
  /// **'Pair'**
  String get pairConfirmAction;

  /// Phone: a pairing link arrived while already paired; it is ignored.
  ///
  /// In en, this message translates to:
  /// **'This phone is already paired. To pair it with another computer, unpair it first (menu ⋮).'**
  String get pairWhilePaired;

  /// Phone: waiting for the user to allow the phone on the computer.
  ///
  /// In en, this message translates to:
  /// **'Check that the computer shows this same code and allow the phone there:'**
  String get pairWaitingCode;

  /// Phone: the user refused the phone on the computer.
  ///
  /// In en, this message translates to:
  /// **'The computer refused the pairing.'**
  String get pairDenied;

  /// Settings dialog title and status bar tooltip for assistant name and wake word.
  ///
  /// In en, this message translates to:
  /// **'Name & wake word'**
  String get wakeSettingsTitle;

  /// Text field label for the assistant's name and primary wake word.
  ///
  /// In en, this message translates to:
  /// **'Assistant name / wake word'**
  String get assistantNameLabel;

  /// Helper text below the assistant name field.
  ///
  /// In en, this message translates to:
  /// **'Used to wake the assistant, in its prompt and window title.'**
  String get assistantNameHelp;

  /// Section label for selecting wake word requirement mode.
  ///
  /// In en, this message translates to:
  /// **'When to require the wake word'**
  String get wakeModeLabel;

  /// Wake mode option: turns on automatically when another voice is heard.
  ///
  /// In en, this message translates to:
  /// **'Auto'**
  String get wakeModeAuto;

  /// Wake mode option: always require wake word.
  ///
  /// In en, this message translates to:
  /// **'Always'**
  String get wakeModeAlways;

  /// Wake mode option: never require wake word.
  ///
  /// In en, this message translates to:
  /// **'Off'**
  String get wakeModeOff;

  /// Explanation for Auto wake mode.
  ///
  /// In en, this message translates to:
  /// **'Turns on automatically when another voice is heard.'**
  String get wakeModeAutoHelp;

  /// Explanation for Always wake mode.
  ///
  /// In en, this message translates to:
  /// **'Always required — ideal when two assistants share a room.'**
  String get wakeModeAlwaysHelp;

  /// Explanation for Off wake mode.
  ///
  /// In en, this message translates to:
  /// **'Never required; listens directly.'**
  String get wakeModeOffHelp;

  /// Header for the editable list of wake word aliases and misrecognitions.
  ///
  /// In en, this message translates to:
  /// **'Allowed aliases / variants'**
  String get wakeAliasesLabel;

  /// Explanation under wake aliases header.
  ///
  /// In en, this message translates to:
  /// **'Misrecognitions or synonyms that also trigger the wake word and boost local speech recognition. Separate several with commas.'**
  String get wakeAliasesHelp;

  /// Hint text inside the alias input field.
  ///
  /// In en, this message translates to:
  /// **'e.g. Atena, Athena, Tenea'**
  String get wakeAliasesHint;

  /// Button to add the entered alias or comma-separated aliases.
  ///
  /// In en, this message translates to:
  /// **'Add'**
  String get wakeAliasesAdd;

  /// Button to restore Minerva's default wake word aliases.
  ///
  /// In en, this message translates to:
  /// **'Restore defaults'**
  String get wakeAliasesReset;

  /// Empty state shown when no aliases are configured.
  ///
  /// In en, this message translates to:
  /// **'No aliases yet — only the main name (and close spellings) will match.'**
  String get wakeAliasesEmpty;

  /// Header above recent short STT transcripts that can be tapped to add as aliases.
  ///
  /// In en, this message translates to:
  /// **'Recently heard — tap to add'**
  String get wakeRecentHeard;

  /// Summary count of configured wake word aliases.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =0{no aliases} =1{1 alias} other{{count} aliases}}'**
  String wakeAliasCount(int count);

  /// Pill button under the blue orb to confirm identity and return to owner mode.
  ///
  /// In en, this message translates to:
  /// **'It\'s me'**
  String get confirmOwnerButton;

  /// Tooltip for the blue-mode fingerprint unlock button.
  ///
  /// In en, this message translates to:
  /// **'Confirm with fingerprint to return to owner mode'**
  String get confirmOwnerTooltip;

  /// Tooltip for the red cancel button that exits blue mode and discards any in-progress capture or turn.
  ///
  /// In en, this message translates to:
  /// **'Exit blue mode and discard what was just heard'**
  String get cancelListeningTooltip;

  /// Tooltip for the status bar toggle when incoming HFP phone call auto-answer is active.
  ///
  /// In en, this message translates to:
  /// **'Auto-answer incoming calls: ON'**
  String get incomingCallsOn;

  /// Tooltip for the status bar toggle when incoming HFP phone call auto-answer is paused/disabled.
  ///
  /// In en, this message translates to:
  /// **'Auto-answer incoming calls: OFF'**
  String get incomingCallsOff;

  /// Phone: page and menu item to manage paired Minerva computers.
  ///
  /// In en, this message translates to:
  /// **'Computers'**
  String get remoteHostsTitle;

  /// Phone: button to add another Minerva computer.
  ///
  /// In en, this message translates to:
  /// **'Add computer'**
  String get remoteHostsAdd;

  /// Phone: add a computer by scanning its QR code.
  ///
  /// In en, this message translates to:
  /// **'Scan QR code'**
  String get remoteHostsAddQr;

  /// Phone: add a computer by pasting a minerva://pair link.
  ///
  /// In en, this message translates to:
  /// **'Paste pairing link'**
  String get remoteHostsAddLink;

  /// Phone: dialog title for renaming a paired computer.
  ///
  /// In en, this message translates to:
  /// **'Edit computer'**
  String get remoteHostsEditTitle;

  /// Phone: label for a paired computer's name field.
  ///
  /// In en, this message translates to:
  /// **'Name'**
  String get remoteHostsNameLabel;

  /// Phone: hint for a paired computer's name field.
  ///
  /// In en, this message translates to:
  /// **'e.g. Home Mac, Office Mac'**
  String get remoteHostsNameHint;

  /// Phone: label for pasting a minerva://pair link.
  ///
  /// In en, this message translates to:
  /// **'Pairing link'**
  String get remoteHostsLinkLabel;

  /// Phone: confirmation title before removing a paired computer.
  ///
  /// In en, this message translates to:
  /// **'Remove {name}?'**
  String remoteHostsRemoveTitle(String name);

  /// Phone: confirmation body before removing a paired computer.
  ///
  /// In en, this message translates to:
  /// **'This phone will disconnect from {name} and forget its pairing.'**
  String remoteHostsRemoveBody(String name);

  /// Phone: snackbar when scanning a computer that is already configured.
  ///
  /// In en, this message translates to:
  /// **'This computer is already paired.'**
  String get remoteHostsAlreadyPaired;

  /// Phone: status badge when a paired computer is online.
  ///
  /// In en, this message translates to:
  /// **'Connected'**
  String get remoteHostsConnected;

  /// Phone: status badge when a paired computer is disconnected.
  ///
  /// In en, this message translates to:
  /// **'Offline'**
  String get remoteHostsOffline;

  /// Phone multi-Minerva: button and page title for combined usage limits.
  ///
  /// In en, this message translates to:
  /// **'Limits'**
  String get remoteMultiLimits;

  /// Phone multi-Minerva: empty state in a computer's limits section.
  ///
  /// In en, this message translates to:
  /// **'No usage limits reported yet.'**
  String get remoteMultiLimitsNone;

  /// Phone multi-Minerva: button to return from a computer's display view to the multi-orb grid.
  ///
  /// In en, this message translates to:
  /// **'All'**
  String get remoteMultiAllOrbs;

  /// Phone multi-Minerva: chip on an orb tile when that computer has an active display view.
  ///
  /// In en, this message translates to:
  /// **'Open view'**
  String get remoteMultiShowView;

  /// Phone multi-Minerva: badge on the orb currently holding the audio floor.
  ///
  /// In en, this message translates to:
  /// **'Speaking'**
  String get remoteMultiSpeaking;

  /// Phone multi-Minerva: badge on an orb queued to speak next.
  ///
  /// In en, this message translates to:
  /// **'Waiting'**
  String get remoteMultiQueued;

  /// Phone multi-Minerva: badge on an orb whose microphone is active.
  ///
  /// In en, this message translates to:
  /// **'Listening'**
  String get remoteMultiListening;

  /// Phone multi-Minerva: tooltip to unmute one Minerva and mute the rest.
  ///
  /// In en, this message translates to:
  /// **'Listen only to this one'**
  String get remoteMultiSoloMic;

  /// Phone: button to remove a paired computer.
  ///
  /// In en, this message translates to:
  /// **'Remove'**
  String get remoteRemove;

  /// Title of the generic to-dos card or section.
  ///
  /// In en, this message translates to:
  /// **'To-dos'**
  String get todosTitle;

  /// Tooltip/accessibility label for a to-do checkbox.
  ///
  /// In en, this message translates to:
  /// **'Mark as done'**
  String get todoMarkDone;

  /// Tooltip or button in the Android assistant overlay to expand into the full app.
  ///
  /// In en, this message translates to:
  /// **'Open {name}'**
  String assistOpenApp(String name);

  /// Prompt shown in the Android assistant overlay when wake-word mode is active.
  ///
  /// In en, this message translates to:
  /// **'Say \"{name}\"…'**
  String assistSayName(String name);

  /// Android persistent notification body while Minerva is actively listening.
  ///
  /// In en, this message translates to:
  /// **'Listening…'**
  String get listeningNotificationActive;

  /// Android persistent notification body while Minerva is in wake-word (blue) standby mode.
  ///
  /// In en, this message translates to:
  /// **'Standby (say {name})…'**
  String listeningNotificationWake(String name);

  /// Android persistent notification body when multiple Minervas with different names are in wake-word standby mode.
  ///
  /// In en, this message translates to:
  /// **'Standby (wake word)…'**
  String get listeningNotificationWakeMulti;

  /// Quick action button on Android's persistent listening notification to mute the microphone.
  ///
  /// In en, this message translates to:
  /// **'Mute'**
  String get listeningNotificationMute;

  /// Phone: badge shown on the paired computer selected as primary for the Android assistant.
  ///
  /// In en, this message translates to:
  /// **'Primary'**
  String get remoteHostsPrimaryBadge;

  /// Phone: settings tile title for choosing the primary Minerva used by the Android assistant.
  ///
  /// In en, this message translates to:
  /// **'Primary Minerva'**
  String get remoteHostsPrimaryTitle;

  /// Phone: explanatory note in the paired computers screen about the primary Minerva.
  ///
  /// In en, this message translates to:
  /// **'The primary Minerva answers when you invoke the Android assistant.'**
  String get remoteHostsPrimaryHelp;

  /// Phone: tooltip on the star button for the computer already selected as primary.
  ///
  /// In en, this message translates to:
  /// **'Primary Minerva for Android assistant'**
  String get remoteHostsPrimaryTooltip;

  /// Phone: tooltip on the star button to mark a paired computer as primary.
  ///
  /// In en, this message translates to:
  /// **'Set as primary Minerva'**
  String get remoteHostsSetPrimaryTooltip;

  /// Phone: subtitle in settings when this computer is already the primary Minerva.
  ///
  /// In en, this message translates to:
  /// **'Used by the Android assistant'**
  String get remoteHostsPrimaryActive;

  /// Phone: subtitle in settings to make this computer the primary Minerva.
  ///
  /// In en, this message translates to:
  /// **'Tap to use this Minerva for the Android assistant'**
  String get remoteHostsPrimarySetAction;

  /// Settings switch title for automatic in-app proactive task suggestions.
  ///
  /// In en, this message translates to:
  /// **'Proactive suggestions'**
  String get proactiveTelegramTitle;

  /// Settings switch subtitle explaining when automatic proactive suggestions are generated inside Minerva.
  ///
  /// In en, this message translates to:
  /// **'Suggest up to 4 tasks in Minerva after 1 h idle when weekly limits are green'**
  String get proactiveTelegramHelp;

  /// Status bar lightbulb button tooltip to trigger proactive task suggestions on demand.
  ///
  /// In en, this message translates to:
  /// **'Suggest tasks now'**
  String get proactiveTriggerTooltip;

  /// Status bar lightbulb button tooltip while proactive task suggestions are being generated.
  ///
  /// In en, this message translates to:
  /// **'Generating task suggestions…'**
  String get proactiveTriggerGenerating;

  /// Project card lightbulb button tooltip to trigger proactive task suggestions exclusively for this project.
  ///
  /// In en, this message translates to:
  /// **'Suggest tasks for {project}'**
  String proactiveProjectTriggerTooltip(String project);

  /// Project card lightbulb button tooltip while proactive task suggestions are being generated for this project.
  ///
  /// In en, this message translates to:
  /// **'Generating suggestions for {project}…'**
  String proactiveProjectTriggerGenerating(String project);

  /// Telegram inline keyboard button label to launch a proactively suggested worker.
  ///
  /// In en, this message translates to:
  /// **'🚀 Launch'**
  String get proactiveButtonLaunch;

  /// Telegram inline keyboard button label after the suggested worker has been launched.
  ///
  /// In en, this message translates to:
  /// **'✅ Launched'**
  String get proactiveButtonLaunched;

  /// Telegram callback query toast shown when a proactive proposal launches a worker.
  ///
  /// In en, this message translates to:
  /// **'Worker #{id} launched'**
  String proactiveLaunchedToast(int id);

  /// Telegram callback query toast when clicking a proposal button that was already launched.
  ///
  /// In en, this message translates to:
  /// **'Already launched'**
  String get proactiveAlreadyLaunched;

  /// Telegram callback query toast when the proposal id is not found in the local database.
  ///
  /// In en, this message translates to:
  /// **'This proposal is no longer available'**
  String get proactiveNotFound;

  /// Telegram callback query toast when the suggested project folder cannot be resolved.
  ///
  /// In en, this message translates to:
  /// **'Project folder no longer exists'**
  String get proactiveProjectMissing;

  /// Telegram callback query alert when starting the worker for a proactive proposal fails.
  ///
  /// In en, this message translates to:
  /// **'Could not launch the worker'**
  String get proactiveLaunchFailed;

  /// Action button label on a proactive suggestion card in Minerva's main screen.
  ///
  /// In en, this message translates to:
  /// **'Launch'**
  String get proactiveCardLaunch;

  /// Tooltip for the launch button on a proactive suggestion card.
  ///
  /// In en, this message translates to:
  /// **'Launch background worker'**
  String get proactiveCardLaunchTooltip;

  /// Tooltip for the dismiss (×) button on a proactive suggestion card.
  ///
  /// In en, this message translates to:
  /// **'Dismiss suggestion'**
  String get proactiveCardDismissTooltip;

  /// Header label on a proactive suggestion card that does not belong to a specific project.
  ///
  /// In en, this message translates to:
  /// **'General'**
  String get proactiveCardGenericProject;

  /// Section heading for pending proactive suggestion cards in the mobile projects page.
  ///
  /// In en, this message translates to:
  /// **'Proactive suggestions'**
  String get proactiveSectionTitle;

  /// Tooltip for tapping a pending view/report entry on a project card.
  ///
  /// In en, this message translates to:
  /// **'Open view'**
  String get projectViewOpenTooltip;

  /// Tooltip for the discrete × button dismissing a pending view/report entry on a project card.
  ///
  /// In en, this message translates to:
  /// **'Dismiss'**
  String get projectViewDismissTooltip;

  /// Status bar button tooltip to dismiss the open project view and return to the idle screen.
  ///
  /// In en, this message translates to:
  /// **'Dismiss and close view'**
  String get projectViewDismissAndCloseTooltip;
}

class _AppLocalizationsDelegate
    extends LocalizationsDelegate<AppLocalizations> {
  const _AppLocalizationsDelegate();

  @override
  Future<AppLocalizations> load(Locale locale) {
    return SynchronousFuture<AppLocalizations>(lookupAppLocalizations(locale));
  }

  @override
  bool isSupported(Locale locale) =>
      <String>['en', 'es'].contains(locale.languageCode);

  @override
  bool shouldReload(_AppLocalizationsDelegate old) => false;
}

AppLocalizations lookupAppLocalizations(Locale locale) {
  // Lookup logic when only language code is specified.
  switch (locale.languageCode) {
    case 'en':
      return AppLocalizationsEn();
    case 'es':
      return AppLocalizationsEs();
  }

  throw FlutterError(
    'AppLocalizations.delegate failed to load unsupported locale "$locale". This is likely '
    'an issue with the localizations generation tool. Please file an issue '
    'on GitHub with a reproducible sample app and the gen-l10n configuration '
    'that was used.',
  );
}
