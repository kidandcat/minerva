import '../brain/untrusted.dart';
import '../store/job_locks.dart';
import '../store/store.dart';
import 'workers.dart';

/// Summary of everything recovered at startup from dead-owner [JobLocks] and legacy running rows.
class StartupRecoveryReport {
  const StartupRecoveryReport({
    required this.workers,
    this.interruptedRoutines = const [],
    this.interruptedTurns = const [],
    this.pendingTelegram = const [],
    this.pendingWebhooks = const [],
    this.pendingDetachedReports = const [],
  });

  final WorkerRecoveryReport workers;
  final List<String> interruptedRoutines;
  final List<String> interruptedTurns;
  final List<String> pendingTelegram;
  final List<String> pendingWebhooks;
  final List<String> pendingDetachedReports;

  bool get hasItems =>
      workers.hasItems ||
      interruptedRoutines.isNotEmpty ||
      interruptedTurns.isNotEmpty ||
      pendingTelegram.isNotEmpty ||
      pendingWebhooks.isNotEmpty ||
      pendingDetachedReports.isNotEmpty;

  /// Formats one consolidated `[workers recovery]` notice for the main assistant.
  String formatNotice() {
    final lines = <String>[
      '[workers recovery] Minerva se reinició y detectó trabajos interrumpidos (los ya detenidos o en estado interrupted antes no se tocan).',
    ];
    if (workers.resumed.isNotEmpty) {
      lines.add('Workers reanudados:');
      for (final item in workers.resumed) {
        lines.add('- worker ${item.id} «${Untrusted.line(item.title, 80)}» (reanudado con comprobación previa)');
      }
    }
    if (workers.notResumed.isNotEmpty) {
      lines.add('Workers NO reanudados (siguen interrupted):');
      for (final item in workers.notResumed) {
        lines.add('- worker ${item.id} «${Untrusted.line(item.title, 80)}»: ${item.reason}');
      }
    }
    if (interruptedRoutines.isNotEmpty) {
      lines.add('Rutinas a medias (NO repetidas automáticamente):');
      for (final line in interruptedRoutines) {
        lines.add('- $line');
      }
    }
    if (interruptedTurns.isNotEmpty) {
      lines.add('Turnos de la conversación interrumpidos:');
      for (final line in interruptedTurns) {
        lines.add('- $line');
      }
    }
    if (pendingTelegram.isNotEmpty) {
      lines.add('Mensajes de Telegram pendientes sin contestar:');
      for (final line in pendingTelegram) {
        lines.add('- $line');
      }
    }
    if (pendingWebhooks.isNotEmpty) {
      lines.add('Webhooks pendientes sin procesar (NO repetidos automáticamente):');
      for (final line in pendingWebhooks) {
        lines.add('- $line');
      }
    }
    if (pendingDetachedReports.isNotEmpty) {
      lines.add('Resultados de turnos apartados sin entregar antes del reinicio:');
      for (final line in pendingDetachedReports) {
        lines.add('- $line');
      }
    }
    lines.add('(Avisa brevemente al usuario de qué se reanudó y qué quedó pendiente.)');
    return lines.join('\n');
  }
}

/// Coordinates startup recovery across workers, routine runs, main brain turns, Telegram messages
/// and webhook notices, emitting at most one consolidated notification.
abstract final class StartupRecovery {
  static Future<StartupRecoveryReport> recover({
    required Store store,
    required JobLocks locks,
    required Workers workers,
    required void Function(String text) notify,
    bool notifyAssistant = true,
  }) async {
    final workerReport = await workers.recoverInterrupted(notifyAssistant: false);

    final interruptedRoutines = <String>[];
    for (final lock in locks.takeClaimed(JobLocks.typeRoutineRun)) {
      await locks.terminateOrphanIfAlive(lock);
      final runId = int.tryParse(lock.id);
      if (runId != null) {
        store.db.execute(
          "UPDATE routine_runs SET result = coalesce(result, 'interrupted by restart') WHERE id = ?",
          [runId],
        );
      }
      final name = '${lock.meta['name'] ?? ''}'.trim();
      final phase = '${lock.meta['phase'] ?? ''}'.trim();
      final label = name.isEmpty ? 'run ${lock.id}' : 'run ${lock.id} «${Untrusted.line(name, 80)}»';
      final phaseNote = phase.isEmpty ? '' : ' (fase $phase)';
      interruptedRoutines.add('rutina $label$phaseNote; comprueba antes de repetir');
    }

    final interruptedTurns = <String>[];
    for (final lock in locks.takeClaimed(JobLocks.typeBrainTurn)) {
      await locks.terminateOrphanIfAlive(lock);
      final preview = Untrusted.line('${lock.meta['text'] ?? ''}', 180);
      final via = lock.meta['telegram'] == true ? ' (Telegram)' : '';
      interruptedTurns.add(preview.isEmpty ? 'turno principal interrumpido$via' : 'turno$via: "$preview"');
    }

    final pendingTelegram = <String>[];
    for (final lock in locks.takeClaimed(JobLocks.typeTelegramMessage)) {
      final preview = Untrusted.line('${lock.meta['text'] ?? ''}', 180);
      pendingTelegram.add(preview.isEmpty ? 'mensaje ${lock.id}' : '"$preview"');
    }

    final pendingWebhooks = <String>[];
    for (final lock in locks.takeClaimed(JobLocks.typeWebhookNotice)) {
      final name = Untrusted.line('${lock.meta['webhook'] ?? '?'}', 60);
      final method = Untrusted.line('${lock.meta['method'] ?? ''}', 16);
      final path = Untrusted.line('${lock.meta['path'] ?? ''}', 120);
      final file = '${lock.meta['file'] ?? ''}'.trim();
      final fileNote = file.isEmpty ? '' : ' (${Untrusted.line(file, 160)})';
      pendingWebhooks.add('webhook $name $method $path$fileNote'.trim());
    }

    final pendingDetachedReports = <String>[];
    for (final lock in locks.takeClaimed(JobLocks.typeDetachedReport)) {
      final title = Untrusted.line('${lock.meta['title'] ?? ''}', 80);
      final status = Untrusted.line('${lock.meta['status'] ?? 'terminado'}', 40);
      final label = title.isEmpty ? 'worker #${lock.id}' : 'worker #${lock.id} «$title»';
      pendingDetachedReports.add('$label ($status justo antes del reinicio; consulta worker_status ${lock.id} para contárselo al usuario)');
    }

    final report = StartupRecoveryReport(
      workers: workerReport,
      interruptedRoutines: interruptedRoutines,
      interruptedTurns: interruptedTurns,
      pendingTelegram: pendingTelegram,
      pendingWebhooks: pendingWebhooks,
      pendingDetachedReports: pendingDetachedReports,
    );
    if (notifyAssistant && report.hasItems) {
      notify(report.formatNotice());
    }
    return report;
  }
}
