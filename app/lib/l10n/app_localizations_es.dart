// ignore: unused_import
import 'package:intl/intl.dart' as intl;

import 'app_localizations.dart';

// ignore_for_file: type=lint

/// The translations for Spanish Castilian (`es`).
class AppLocalizationsEs extends AppLocalizations {
  AppLocalizationsEs([String locale = 'es']) : super(locale);

  @override
  String get modelsDownloadFailed =>
      'No se pudieron descargar los modelos de voz.';

  @override
  String get modelsPreparing => 'Preparando…';

  @override
  String get modelsFirstRunNote =>
      'Solo la primera vez. Todo se procesa en este Mac.';

  @override
  String modelDownloading(String model) {
    return 'Descargando $model…';
  }

  @override
  String modelInstalling(String model) {
    return 'Instalando $model…';
  }

  @override
  String get modelVad => 'Detector de voz';

  @override
  String get modelStt => 'Reconocimiento de voz (Parakeet v3)';

  @override
  String get modelSttEs => 'Reconocimiento de voz en español (FastConformer)';

  @override
  String get modelVoice => 'Voz (Supertonic 3)';

  @override
  String startFailed(String error) {
    return 'No se pudo arrancar: $error';
  }

  @override
  String get loadingVoice => 'Cargando la voz…';

  @override
  String backgroundJobs(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count workers trabajando',
      one: '1 worker trabajando',
    );
    return '$_temp0';
  }

  @override
  String get goHome => 'Volver al inicio';

  @override
  String get micMuted => 'Silenciada · sube el volumen del Mac para oírla';

  @override
  String get micOff => 'Micro silenciado';

  @override
  String get micOffSpace => 'Micro silenciado · espacio para activarlo';

  @override
  String get micOffTap => 'Micro silenciado · toca para activarlo';

  @override
  String orbOverlayTooltip(String name) {
    return 'Clic: silenciar o activar el micro · Doble clic: abrir $name · Clic derecho: menú';
  }

  @override
  String get linkNoteOnPhone => 'Móvil conectado · el Mac está en silencio';

  @override
  String get phoneConnected => 'Móvil conectado';

  @override
  String get phoneConnect => 'Conectar el móvil';

  @override
  String get pairingConnected =>
      'Móvil conectado. Mientras lo esté, el Mac no escucha ni habla.';

  @override
  String get pairingWaiting => 'Esperando al móvil…';

  @override
  String get connectingToRelay => 'Conectando con el intermediario…';

  @override
  String get pairingInstructions =>
      'Escanéalo con la app Minerva del móvil. El código sirve para un móvil, solo mientras esta ventana esté abierta, y el móvil se permite aquí. El móvil será el micrófono, el altavoz y la pantalla; todo se sigue procesando en este Mac.';

  @override
  String get pairingNewCode => 'Olvidar el móvil';

  @override
  String get close => 'Cerrar';

  @override
  String get webhooksHelperMissing =>
      'Falta el ayudante minerva-webhooks en la app.';

  @override
  String webhooksHelperCrashes(int code) {
    return 'El ayudante de webhooks se cierra al arrancar (código $code).';
  }

  @override
  String webhooksHelperFailed(String error) {
    return 'No se pudo arrancar minerva-webhooks: $error';
  }

  @override
  String get webhooksStarting => 'Arrancando…';

  @override
  String get webhooksRequestingCert => 'Pidiendo el certificado…';

  @override
  String webhooksNoCert(String error) {
    return 'Sin certificado todavía: $error';
  }

  @override
  String get webhooksOn => 'Activo';

  @override
  String get activityThinking => 'Pensando…';

  @override
  String get activityCompacting => 'Resumiendo la conversación…';

  @override
  String get activityWebSearch => 'Buscando en la web…';

  @override
  String get activityWebFetch => 'Leyendo una página…';

  @override
  String get activityLookingAtScreen => 'Mirando la pantalla…';

  @override
  String get activityPreparingDisplay => 'Preparando la pantalla…';

  @override
  String get activityRemembering => 'Recordando…';

  @override
  String get activitySearchingHistory => 'Buscando en el historial…';

  @override
  String get activityReadingSkill => 'Repasando cómo se hace…';

  @override
  String get activityStartingWorker => 'Lanzando trabajo en segundo plano…';

  @override
  String get activityCheckingWorkers => 'Mirando los trabajos en curso…';

  @override
  String get activityScheduling => 'Programando…';

  @override
  String get activityWebhooks => 'Configurando webhooks…';

  @override
  String get activitySendingFile => 'Enviándolo por Telegram…';

  @override
  String get activityTakingPhoto => 'Sacando una foto…';

  @override
  String get activityRunningCommand => 'Ejecutando un comando…';

  @override
  String get activityReadingFiles => 'Leyendo ficheros…';

  @override
  String get activityWritingFile => 'Escribiendo un fichero…';

  @override
  String get activityReadingUi => 'Leyendo la interfaz…';

  @override
  String get activityUsingComputer => 'Usando el ordenador…';

  @override
  String get activityCalling => 'Haciendo una llamada…';

  @override
  String get activityContacts => 'Consultando contactos…';

  @override
  String get brainError =>
      'Ha habido un error con el cerebro. Vuelve a intentarlo.';

  @override
  String get reminderLead => 'Te recuerdo';

  @override
  String get unpair => 'Desvincular del ordenador';

  @override
  String get notMinervaCode => 'Ese código no es de Minerva.';

  @override
  String get pairScreenInstructions =>
      'En el ordenador, pulsa el botón del móvil en la barra de abajo y escanea el código.';

  @override
  String get pairScreenNote =>
      'El móvil será el micrófono, el altavoz y la pantalla; todo se procesa en el ordenador.';

  @override
  String get scanCode => 'Escanear el código';

  @override
  String get remoteReplaced => 'Otro móvil está conectado a este ordenador';

  @override
  String get remoteConnecting => 'Conectando…';

  @override
  String get remoteWaitingHost =>
      'Esperando al ordenador… (abre Minerva en él)';

  @override
  String micFailed(String error) {
    return 'No se pudo usar el micrófono: $error';
  }

  @override
  String get displaySubmit => 'Enviar';

  @override
  String get displaySubmitted => 'Enviado';

  @override
  String get displayRequired => 'Obligatorio';

  @override
  String get displayPickDate => 'Elegir fecha';

  @override
  String get displayVideoError => 'No se puede reproducir el vídeo';

  @override
  String get displayYes => 'Sí';

  @override
  String get displayNo => 'No';

  @override
  String vaultFormTitle(String name) {
    return 'Credencial: $name';
  }

  @override
  String get vaultFormNote =>
      'Se guarda en la caja fuerte cifrada de Minerva en este Mac. El asistente nunca ve lo que escribes aquí.';

  @override
  String get vaultSave => 'Guardar';

  @override
  String get vaultSaved => 'Guardado';

  @override
  String get cancel => 'Cancelar';

  @override
  String get vaultShowSecret => 'Mostrar';

  @override
  String get vaultHideSecret => 'Ocultar';

  @override
  String get language => 'Idioma';

  @override
  String get languageSystem => 'Idioma del sistema';

  @override
  String get modelTitle => 'Modelo';

  @override
  String get modelConversation => 'Conversación';

  @override
  String get modelWorkers => 'Workers';

  @override
  String get modelComputer => 'Ordenador';

  @override
  String get modelSearch => 'Buscar modelos';

  @override
  String get modelDefault => 'predeterminado';

  @override
  String modelPrevious(int count) {
    return 'Modelos anteriores ($count)';
  }

  @override
  String get modelNoMatch => 'Ningún modelo coincide';

  @override
  String modelLoading(String agent) {
    return 'Cargando los modelos de $agent…';
  }

  @override
  String modelUnavailable(String agent) {
    return '$agent no está instalado o no tiene la sesión iniciada. Instálalo e inicia sesión desde una terminal (para Antigravity: ejecuta agy; para Codex: ejecuta codex login).';
  }

  @override
  String get modelProviderNote =>
      'Cada proveedor tiene su propia conversación.';

  @override
  String get modelEffort => 'Esfuerzo';

  @override
  String get effortLow => 'Bajo';

  @override
  String get effortMedium => 'Medio';

  @override
  String get effortHigh => 'Alto';

  @override
  String get effortXhigh => 'Muy alto';

  @override
  String get effortMax => 'Máximo';

  @override
  String get effortUltra => 'Ultra';

  @override
  String get modelSpeed => 'Velocidad';

  @override
  String get speedStandard => 'Estándar';

  @override
  String get speedFast => 'Rápida';

  @override
  String fastUnavailable(String reason) {
    return 'El modo rápido no está disponible: $reason';
  }

  @override
  String get fastExtraUsageDisabled =>
      'el uso extra está desactivado en tu cuenta de Claude';

  @override
  String get modelConversationNote =>
      'La conversación sigue con el nuevo modelo.';

  @override
  String get modelWorkersNote =>
      'Se aplica a los workers que empiecen a partir de ahora.';

  @override
  String get modelComputerNote =>
      'Uso del ordenador: el agente al que Minerva pasa las tareas en las pantallas del Mac y del móvil (apps, navegador). Lo mejor es un modelo rápido con esfuerzo medio. Se aplica desde su próxima tarea.';

  @override
  String get modelProviders => 'Proveedores';

  @override
  String get providerReady => 'Listo';

  @override
  String get providerChecking => 'Comprobando…';

  @override
  String get providerUnavailable => 'No instalado o sin sesión iniciada';

  @override
  String providerLimited(String time) {
    return 'Límite de uso hasta las $time';
  }

  @override
  String providerSignedOut(String time) {
    return 'Sin sesión: vuelve a iniciarla desde una terminal (reintento a las $time)';
  }

  @override
  String providerUsedBy(String uses) {
    return 'En uso: $uses';
  }

  @override
  String get providersNote =>
      'Minerva usa las suscripciones de los agentes instalados en este Mac: Claude Code (claude), Antigravity (agy) y Codex (codex login). Conecta varios y añade respaldos: cuando uno llega a su límite de uso, Minerva sigue con el siguiente.';

  @override
  String get fallbacks => 'Respaldos, por orden';

  @override
  String get fallbacksNote =>
      'Cuando un proveedor llega a su límite de uso, Minerva sigue con el siguiente respaldo, y vuelve a la primera opción cuando el límite termina.';

  @override
  String get fallbacksNone =>
      'Sin respaldos: si el proveedor no está disponible, Minerva lo dice y espera.';

  @override
  String get fallbackAdd => 'Añadir respaldo';

  @override
  String get fallbackRemove => 'Quitar';

  @override
  String get fallbackUp => 'Subir';

  @override
  String get fallbackDown => 'Bajar';

  @override
  String modelOnBackup(String provider, String model) {
    return '$provider no está disponible: la conversación sigue con $model hasta que vuelva.';
  }

  @override
  String providerFellBack(String from, String to) {
    return '$from no puede responder ahora. Sigo con $to.';
  }

  @override
  String get settings => 'Ajustes';

  @override
  String get settingsOffline =>
      'Conecta con el ordenador para cambiar sus ajustes.';

  @override
  String get settingsAppliedOnComputer =>
      'Son los ajustes del ordenador: los cambios se aplican a Minerva allí.';

  @override
  String get voice => 'Voz';

  @override
  String voiceFemale(int n) {
    return 'Femenina $n';
  }

  @override
  String voiceMale(int n) {
    return 'Masculina $n';
  }

  @override
  String get activityUsingPhone => 'Usando el móvil…';

  @override
  String get phoneControl => 'Control del móvil';

  @override
  String get phoneControlOn =>
      'Activado: Minerva puede usar las apps de este móvil';

  @override
  String get phoneControlOff =>
      'Desactivado: deja que Minerva use las apps de este móvil';

  @override
  String get phoneControlIntro =>
      'Mientras hablas con Minerva desde este móvil, puede usarlo por ti: leer la pantalla de la app que tienes delante, tocar, escribir, desplazar, abrir apps y hacer capturas. Todo lo demás (recuerdos, rutinas, webhooks, credenciales, trabajadores) sigue funcionando en el ordenador.';

  @override
  String get phoneControlAccessibility => 'Servicio de accesibilidad';

  @override
  String get phoneControlAccessibilityHelp =>
      'Permite a Minerva leer la pantalla y actuar en ella. En la lista que se abre, toca Minerva (en apps descargadas o instaladas) y actívalo.';

  @override
  String get phoneControlAccessibilityStopped =>
      'Está activado, pero Android no lo ha arrancado: desactívalo y vuelve a activarlo.';

  @override
  String get phoneControlRestricted =>
      'Si Android dice que el ajuste está restringido (Android 13 o posterior, en apps que no vienen de una tienda): abre la información de la app, toca ⋮ > Permitir ajustes restringidos y vuelve a intentarlo.';

  @override
  String get phoneControlScreenshots => 'Capturas de pantalla';

  @override
  String get phoneControlScreenshotsAuto =>
      'Incluidas con el servicio de accesibilidad en esta versión de Android.';

  @override
  String get phoneControlScreenshotsAsk =>
      'La primera vez que Minerva haga una captura, el móvil te preguntará: toca Empezar ahora (y marca No volver a mostrar si aparece).';

  @override
  String get phoneControlScreenshotsReady =>
      'Permitidas hasta que Minerva se cierre.';

  @override
  String get statusOn => 'Activado';

  @override
  String get statusOff => 'Desactivado';

  @override
  String get openSettings => 'Abrir ajustes';

  @override
  String get openAppInfo => 'Info de la app';

  @override
  String get telegramInterrupted => '(cortado: la respuesta se interrumpió)';

  @override
  String get telegramUnsupported =>
      'Aquí todavía no puedo con stickers ni ubicaciones. Escríbemelo, por favor.';

  @override
  String get telegramDownloadFailed =>
      'No he podido descargar eso de Telegram. Prueba a enviarlo otra vez.';

  @override
  String get telegramTranscribeFailed =>
      'No he podido transcribir ese audio. Prueba otra vez o escríbemelo.';

  @override
  String get telegramNoSpeech => 'No he entendido ninguna voz en ese audio.';

  @override
  String get telegramBadToken =>
      'Telegram ha rechazado el token del bot: guarda uno válido como credencial telegram (campo token).';

  @override
  String get telegramConflict =>
      'Este bot de Telegram tiene un webhook o lo lee otro programa: Minerva necesita un bot propio.';

  @override
  String get usageSessionLimit => 'Límite de 5 horas';

  @override
  String get usageWeekLimit => 'Límite semanal';

  @override
  String usageOtherLimit(int hours) {
    return 'Límite de $hours horas';
  }

  @override
  String usageLeft(int percent) {
    return 'queda un $percent %';
  }

  @override
  String usageResets(String when) {
    return 'se reinicia $when';
  }

  @override
  String usageProjection(int percent) {
    return 'proyección: $percent % al reiniciarse';
  }

  @override
  String usageRunsOutAt(String time) {
    return 'se agota hacia las $time';
  }

  @override
  String usageRunsOutOn(String when) {
    return 'se agota hacia el $when';
  }

  @override
  String get usageSpent => 'límite alcanzado';

  @override
  String get workerRunning => 'Trabajando';

  @override
  String get workerDone => 'Terminado';

  @override
  String get workerFailed => 'Falló';

  @override
  String get workerStopped => 'Detenido';

  @override
  String get workerInterrupted => 'Interrumpido';

  @override
  String workerAsks(String question) {
    return 'Esperando tu respuesta: $question';
  }

  @override
  String get workerStarting => 'Empezando…';

  @override
  String workersMore(int count) {
    return '+$count más';
  }

  @override
  String get projectsPage => 'Proyectos y workers';

  @override
  String get projectsInProgress => 'En curso';

  @override
  String get projectsRecentWorkers => 'Workers recientes';

  @override
  String get projectsAll => 'Proyectos';

  @override
  String get projectsNone => 'Aún no hay proyectos ni workers.';

  @override
  String get projectsUnknown =>
      'El ordenador no ha enviado sus proyectos. Actualiza Minerva en él para verlos aquí.';

  @override
  String projectEdited(String when) {
    return 'Modificado $when';
  }

  @override
  String get timeJustNow => 'ahora mismo';

  @override
  String timeMinutesAgo(int count) {
    return 'hace $count min';
  }

  @override
  String timeHoursAgo(int count) {
    return 'hace $count h';
  }

  @override
  String timeDaysAgo(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: 'hace $count días',
      one: 'ayer',
    );
    return '$_temp0';
  }

  @override
  String get modelSpeaker => 'Identificación de voz (CAM++)';

  @override
  String get confirmIdentityActivity => 'Confirma que eres tú…';

  @override
  String get confirmIdentityTitle => '¿Eres tú?';

  @override
  String get confirmIdentityReason =>
      'confirmar que eres tú antes de hacer lo que has dicho';

  @override
  String confirmIdentityPrompt(String name) {
    return '$name no puede confirmar que fuera tu voz.';
  }

  @override
  String get confirmUsePin => 'Usar PIN';

  @override
  String get identityNotConfirmed =>
      'No he podido confirmar que eras tú, así que no lo hago.';

  @override
  String get identityNoMethod =>
      'No puedo confirmar que eres tú: aquí no hay huella y no hay PIN configurado.';

  @override
  String get pinEnter => 'Escribe tu PIN';

  @override
  String get pinWrong => 'PIN incorrecto, prueba otra vez';

  @override
  String get save => 'Guardar';

  @override
  String pairingAsk(String platform) {
    return 'Un móvil ($platform) quiere emparejarse. Permítelo solo si tu móvil muestra este mismo código:';
  }

  @override
  String get pairingAllow => 'Permitir';

  @override
  String get pairingDeny => 'Rechazar';

  @override
  String get pairingAllowed => 'Móvil permitido. Se conecta enseguida.';

  @override
  String pairingPaired(String platform, String date) {
    return 'Móvil emparejado: $platform, desde $date.';
  }

  @override
  String get pairConfirmTitle => '¿Emparejar con este ordenador?';

  @override
  String get pairConfirmBody =>
      'Empareja solo si acabas de escanear el código en tu propio ordenador. Ese ordenador oirá por el micrófono de este móvil, podrá usar su cámara y, si lo permites, su pantalla.';

  @override
  String pairConfirmRelay(String host) {
    return 'Intermediario: $host';
  }

  @override
  String get pairConfirmForeignRelay =>
      'Este no es el intermediario habitual de Minerva. Empareja solo si lo gestionas tú.';

  @override
  String get pairConfirmAction => 'Emparejar';

  @override
  String get pairWhilePaired =>
      'Este móvil ya está emparejado. Para emparejarlo con otro ordenador, desempareja primero (menú ⋮).';

  @override
  String get pairWaitingCode =>
      'Comprueba que el ordenador muestra este mismo código y permite el móvil allí:';

  @override
  String get pairDenied => 'El ordenador ha rechazado el emparejamiento.';

  @override
  String get wakeSettingsTitle => 'Nombre y palabra de activación';

  @override
  String get assistantNameLabel => 'Nombre / palabra de activación';

  @override
  String get assistantNameHelp =>
      'Se usa para activar al asistente, en su prompt y en el título.';

  @override
  String get wakeModeLabel => 'Cuándo exigir la palabra de activación';

  @override
  String get wakeModeAuto => 'Auto';

  @override
  String get wakeModeAlways => 'Siempre';

  @override
  String get wakeModeOff => 'Nunca';

  @override
  String get wakeModeAutoHelp =>
      'Se activa automáticamente cuando se oyen otras voces.';

  @override
  String get wakeModeAlwaysHelp =>
      'Siempre obligatoria: ideal con dos asistentes en la misma habitación.';

  @override
  String get wakeModeOffHelp => 'Nunca se exige; escucha directamente.';

  @override
  String get wakeAliasesLabel => 'Alias y variantes permitidas';

  @override
  String get wakeAliasesHelp =>
      'Variantes o sinónimos que también activan al asistente y refuerzan el STT local. Separa varios con comas.';

  @override
  String get wakeAliasesHint => 'ej. Atena, Athena, Tenea';

  @override
  String get wakeAliasesAdd => 'Añadir';

  @override
  String get wakeAliasesReset => 'Restaurar';

  @override
  String get wakeAliasesEmpty =>
      'Sin alias todavía: solo coincidirá el nombre principal (y variantes cercanas).';

  @override
  String get wakeRecentHeard => 'Escuchado recientemente — pulsa para añadir';

  @override
  String wakeAliasCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count alias',
      one: '1 alias',
      zero: 'sin alias',
    );
    return '$_temp0';
  }

  @override
  String get confirmOwnerButton => 'Soy yo';

  @override
  String get confirmOwnerTooltip =>
      'Confirmar con huella para volver al modo dueño';

  @override
  String get cancelListeningTooltip =>
      'Salir del modo azul y descartar lo escuchado';

  @override
  String get incomingCallsOn => 'Contestador de llamadas entrantes: activado';

  @override
  String get incomingCallsOff =>
      'Contestador de llamadas entrantes: desactivado';

  @override
  String get remoteHostsTitle => 'Ordenadores';

  @override
  String get remoteHostsAdd => 'Añadir ordenador';

  @override
  String get remoteHostsAddQr => 'Escanear código QR';

  @override
  String get remoteHostsAddLink => 'Pegar enlace de emparejamiento';

  @override
  String get remoteHostsEditTitle => 'Editar ordenador';

  @override
  String get remoteHostsNameLabel => 'Nombre';

  @override
  String get remoteHostsNameHint => 'p. ej. Mac Casa, Mac Oficina';

  @override
  String get remoteHostsLinkLabel => 'Enlace de emparejamiento';

  @override
  String remoteHostsRemoveTitle(String name) {
    return '¿Eliminar $name?';
  }

  @override
  String remoteHostsRemoveBody(String name) {
    return 'Este móvil se desconectará de $name y olvidará su emparejamiento.';
  }

  @override
  String get remoteHostsAlreadyPaired => 'Este ordenador ya está emparejado.';

  @override
  String get remoteHostsConnected => 'Conectado';

  @override
  String get remoteHostsOffline => 'Desconectado';

  @override
  String get remoteMultiLimits => 'Límites';

  @override
  String get remoteMultiLimitsNone => 'Todavía no hay datos de límites.';

  @override
  String get remoteMultiAllOrbs => 'Todas';

  @override
  String get remoteMultiShowView => 'Ver pantalla';

  @override
  String get remoteMultiSpeaking => 'Hablando';

  @override
  String get remoteMultiQueued => 'En espera';

  @override
  String get remoteMultiListening => 'Escuchando';

  @override
  String get remoteMultiSoloMic => 'Escuchar solo a esta';

  @override
  String get remoteRemove => 'Eliminar';

  @override
  String get todosTitle => 'Pendientes';

  @override
  String get todoMarkDone => 'Marcar como hecho';

  @override
  String assistOpenApp(String name) {
    return 'Abrir $name';
  }

  @override
  String assistSayName(String name) {
    return 'Di «$name»…';
  }

  @override
  String get listeningNotificationActive => 'Escuchando…';

  @override
  String listeningNotificationWake(String name) {
    return 'Modo espera (di $name)…';
  }

  @override
  String get listeningNotificationWakeMulti =>
      'Modo espera (palabra de activación)…';

  @override
  String get listeningNotificationMute => 'Silenciar';

  @override
  String get remoteHostsPrimaryBadge => 'Principal';

  @override
  String get remoteHostsPrimaryTitle => 'Minerva principal';

  @override
  String get remoteHostsPrimaryHelp =>
      'La Minerva principal responde al invocar el asistente de Android.';

  @override
  String get remoteHostsPrimaryTooltip =>
      'Minerva principal para el asistente de Android';

  @override
  String get remoteHostsSetPrimaryTooltip => 'Marcar como Minerva principal';

  @override
  String get remoteHostsPrimaryActive => 'Elegida para el asistente de Android';

  @override
  String get remoteHostsPrimarySetAction =>
      'Toca para usar esta Minerva en el asistente de Android';

  @override
  String get proactiveTelegramTitle => 'Sugerencias proactivas';

  @override
  String get proactiveTelegramHelp =>
      'Sugerir hasta 4 tareas en Minerva tras 1 h sin actividad si los límites semanales están en verde';

  @override
  String get proactiveTriggerTooltip => 'Sugerir tareas ahora';

  @override
  String get proactiveTriggerGenerating => 'Generando sugerencias de tareas…';

  @override
  String proactiveProjectTriggerTooltip(String project) {
    return 'Sugerir tareas para $project';
  }

  @override
  String proactiveProjectTriggerGenerating(String project) {
    return 'Generando sugerencias para $project…';
  }

  @override
  String get proactiveButtonLaunch => '🚀 Lanzar';

  @override
  String get proactiveButtonLaunched => '✅ Lanzada';

  @override
  String proactiveLaunchedToast(int id) {
    return 'Worker #$id lanzado';
  }

  @override
  String get proactiveAlreadyLaunched => 'Ya lanzada';

  @override
  String get proactiveNotFound => 'Esta propuesta ya no está disponible';

  @override
  String get proactiveProjectMissing => 'La carpeta del proyecto ya no existe';

  @override
  String get proactiveLaunchFailed => 'No se pudo lanzar el worker';

  @override
  String get proactiveCardLaunch => 'Lanzar';

  @override
  String get proactiveCardLaunchTooltip => 'Lanzar worker en segundo plano';

  @override
  String get proactiveCardDismissTooltip => 'Descartar sugerencia';

  @override
  String get proactiveCardGenericProject => 'General';

  @override
  String get proactiveSectionTitle => 'Sugerencias proactivas';

  @override
  String get projectViewOpenTooltip => 'Abrir vista';

  @override
  String get projectViewDismissTooltip => 'Descartar';

  @override
  String get projectViewDismissAndCloseTooltip => 'Descartar y cerrar vista';
}
