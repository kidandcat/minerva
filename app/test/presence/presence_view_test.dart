import 'dart:math' as math;
import 'dart:typed_data';

import 'package:minerva/presence/presence.dart';
import 'package:minerva/presence/presence_fallback_painter.dart';
import 'package:flutter/rendering.dart' show PaintingContextCallback;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

Float32List _tone(int n) => Float32List.fromList(
  List.generate(n, (i) => 0.4 * math.sin(2 * math.pi * 440 * i / 16000)),
);

Widget _host(PresenceSignal signal, {required bool compact}) => Directionality(
  textDirection: TextDirection.ltr,
  child: Center(
    child: SizedBox(
      width: 800,
      height: 500,
      child: compact
          ? Align(child: PresenceView(signal: signal, compact: true))
          : PresenceView(signal: signal),
    ),
  ),
);

/// Runs every mode with some audio for a handful of frames, then background
/// workers starting and ending.
Future<void> _exercise(WidgetTester tester, PresenceSignal signal) async {
  for (final mode in PresenceMode.values) {
    signal.mode = mode;
    if (mode == PresenceMode.thinking) signal.bumpActivity();
    // The voice gauge of an utterance, over every mode.
    signal.showVoice(mode.index / PresenceMode.values.length);
    for (var i = 0; i < 6; i++) {
      signal.addAudio(_tone(512), 16000);
      await tester.pump(const Duration(milliseconds: 16));
    }
  }
  for (final running in [
    [1, 2, 3],
    [for (var id = 1; id <= PresenceSignal.maxWorkers + 1; id++) id],
    [2],
    <int>[],
  ]) {
    signal.workers = running;
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
  }
}

void main() {
  tearDown(() {
    PresenceView.debugProgramLoader = null;
    PresenceView.debugResetProgramCache();
  });

  group('fallback (shader fails to load)', () {
    setUp(() {
      PresenceView.debugResetProgramCache();
      PresenceView.debugProgramLoader = () async =>
          throw Exception('no shader in tests');
    });

    for (final compact in [false, true]) {
      testWidgets('compact=$compact renders the Canvas fallback', (
        tester,
      ) async {
        final signal = PresenceSignal();
        await tester.pumpWidget(_host(signal, compact: compact));
        await tester.pump(); // let the failed load resolve
        final paint = tester.widget<CustomPaint>(
          find.descendant(
            of: find.byType(PresenceView),
            matching: find.byType(CustomPaint),
          ),
        );
        expect(paint.painter, isA<PresenceFallbackPainter>());
        await _exercise(tester, signal);
        if (compact) {
          expect(tester.getSize(find.byType(PresenceView)), const Size(36, 36));
        }
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
        signal.dispose();
      });
    }
  });

  group('frame loop', () {
    setUp(() {
      PresenceView.debugResetProgramCache();
      PresenceView.debugProgramLoader = () async =>
          throw Exception('no shader in tests');
    });

    /// Frames the view draws in half a second of 5 ms display refreshes.
    Future<int> framesInHalfSecond(WidgetTester tester) async {
      final painter =
          tester
                  .widget<CustomPaint>(
                    find.descendant(
                      of: find.byType(PresenceView),
                      matching: find.byType(CustomPaint),
                    ),
                  )
                  .painter!
              as PresenceFallbackPainter;
      var frames = 0;
      void count() => frames++;
      painter.frame.addListener(count);
      for (var i = 0; i < 100; i++) {
        await tester.pump(const Duration(milliseconds: 5));
      }
      painter.frame.removeListener(count);
      return frames;
    }

    testWidgets('draws at the calm rate at rest and the active rate when busy', (
      tester,
    ) async {
      final signal = PresenceSignal();
      await tester.pumpWidget(_host(signal, compact: false));
      await tester.pump();

      // Idle and settled: about calmFps, whatever the display's refresh rate.
      final calm = await framesInHalfSecond(tester);
      expect(calm, inInclusiveRange(13, PresenceView.calmFps ~/ 2 + 2));

      signal.mode = PresenceMode.thinking;
      final busy = await framesInHalfSecond(tester);
      expect(busy, inInclusiveRange(26, PresenceView.activeFps ~/ 2 + 4));

      await tester.pumpWidget(const SizedBox());
      signal.dispose();
    });

    testWidgets('the wake word cue flashes the orb at once and fades within a second', (tester) async {
      final signal = PresenceSignal();
      await tester.pumpWidget(_host(signal, compact: false));
      await tester.pump();
      final frame = (tester
              .widget<CustomPaint>(find.descendant(of: find.byType(PresenceView), matching: find.byType(CustomPaint)))
              .painter! as PresenceFallbackPainter)
          .frame;
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      final calm = frame.tint2;
      expect(frame.cue, 0);
      signal.cue();
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pump(const Duration(milliseconds: 16));
      expect(frame.cue, greaterThan(0.8));
      expect(frame.level, greaterThan(0.4));
      expect(frame.tint2, isNot(calm));
      for (var i = 0; i < 100; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(frame.cue, 0);
      expect(frame.tint2, calm);
      await tester.pumpWidget(const SizedBox());
      signal.dispose();
    });

    testWidgets('micMuted smoothly eases frame.micMuted 0 -> 1 -> 0', (tester) async {
      final signal = PresenceSignal();
      await tester.pumpWidget(_host(signal, compact: false));
      await tester.pump();
      final frame = (tester
              .widget<CustomPaint>(find.descendant(of: find.byType(PresenceView), matching: find.byType(CustomPaint)))
              .painter! as PresenceFallbackPainter)
          .frame;
      expect(frame.micMuted, 0);

      signal.micMuted = true;
      await tester.pump(const Duration(milliseconds: 200));
      expect(frame.micMuted, inExclusiveRange(0.0, 1.0));
      for (var i = 0; i < 60; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(frame.micMuted, 1.0);

      signal.micMuted = false;
      await tester.pump(const Duration(milliseconds: 200));
      expect(frame.micMuted, inExclusiveRange(0.0, 1.0));
      for (var i = 0; i < 60; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(frame.micMuted, 0.0);
      await tester.pumpWidget(const SizedBox());
      signal.dispose();
    });

    testWidgets('stops while tickers are muted and resumes after', (
      tester,
    ) async {
      final signal = PresenceSignal();
      final enabled = ValueNotifier(false);
      await tester.pumpWidget(
        ValueListenableBuilder<bool>(
          valueListenable: enabled,
          builder: (context, value, _) => TickerMode(
            enabled: value,
            child: _host(signal, compact: false),
          ),
        ),
      );
      await tester.pump();
      expect(await framesInHalfSecond(tester), 0);
      expect(tester.binding.transientCallbackCount, 0);

      enabled.value = true;
      await tester.pump();
      expect(await framesInHalfSecond(tester), greaterThan(10));

      enabled.value = false;
      await tester.pump();
      expect(await framesInHalfSecond(tester), 0);

      await tester.pumpWidget(const SizedBox());
      signal.dispose();
      enabled.dispose();
    });
  });

  group('PresenceFrame', () {
    test('keeps every plane a valid projection as time and spin advance', () {
      final frame = PresenceFrame();
      for (var step = 0; step < 400; step++) {
        frame.advance(0.37, 1 + (step % 17).toDouble());
        final r = frame.rotation;
        // The shell's rotation stays orthonormal.
        for (var a = 0; a < 3; a++) {
          for (var b = 0; b < 3; b++) {
            var dot = 0.0;
            for (var k = 0; k < 3; k++) {
              dot += r[a * 3 + k] * r[b * 3 + k];
            }
            expect(dot, closeTo(a == b ? 1 : 0, 1e-9));
          }
        }
        for (var k = 0; k < PresenceFrame.workerRings; k++) {
          final b = frame.workerBasis, m = frame.workerInverse;
          final u = [b[k * 6], b[k * 6 + 1], b[k * 6 + 2]];
          final v = [b[k * 6 + 3], b[k * 6 + 4], b[k * 6 + 5]];
          // An orthonormal pair, never seen edge-on.
          expect(u[0] * u[0] + u[1] * u[1] + u[2] * u[2], closeTo(1, 1e-9));
          expect(v[0] * v[0] + v[1] * v[1] + v[2] * v[2], closeTo(1, 1e-9));
          expect(u[0] * v[0] + u[1] * v[1] + u[2] * v[2], closeTo(0, 1e-9));
          expect((u[0] * v[1] - u[1] * v[0]).abs(), greaterThan(0.3));
          const a = -0.6, c = 0.45;
          final x = a * u[0] + c * v[0], y = a * u[1] + c * v[1];
          expect(m[k * 4] * x + m[k * 4 + 1] * y, closeTo(a, 1e-9));
          expect(m[k * 4 + 2] * x + m[k * 4 + 3] * y, closeTo(c, 1e-9));
        }
        for (final v in frame.hudInverse) {
          expect(v.isFinite, isTrue);
        }
        expect(frame.time, inInclusiveRange(0, PresenceFrame.wrap));
        expect(frame.spin, inInclusiveRange(0, PresenceFrame.wrap));
      }
      frame.dispose();
    });

    test('worker rings point every way and spread between the shell and the bars', () {
      final frame = PresenceFrame()..advance(3.7, 2);
      // Where each ring's ellipse points on screen (its axis, modulo a half
      // turn), and how far it tilts from the screen.
      final axes = <double>[];
      final tilts = <double>[];
      for (var k = 0; k < PresenceFrame.workerRings; k++) {
        final b = frame.workerBasis;
        final ux = b[k * 6], uy = b[k * 6 + 1], uz = b[k * 6 + 2];
        final vx = b[k * 6 + 3], vy = b[k * 6 + 4], vz = b[k * 6 + 5];
        final nx = uy * vz - uz * vy, ny = uz * vx - ux * vz;
        axes.add(math.atan2(ny, nx) % math.pi);
        tilts.add(math.acos((ux * vy - uy * vx).abs()));
      }
      // However many rings are lit (the first n), no two point the same way.
      for (var n = 2; n <= PresenceFrame.workerRings; n++) {
        var closest = double.infinity;
        for (var a = 0; a < n; a++) {
          for (var b = a + 1; b < n; b++) {
            final d = (axes[a] - axes[b]).abs() % math.pi;
            closest = math.min(closest, math.min(d, math.pi - d));
          }
        }
        expect(closest, greaterThan(0.18 * math.pi / n), reason: '$n rings');
      }
      expect(tilts.reduce(math.min), lessThan(0.75));
      expect(tilts.reduce(math.max), greaterThan(1.0));
      for (final compact in [false, true]) {
        final radii = [
          for (var k = 0; k < PresenceFrame.workerRings; k++) PresenceFrame.workerRadius(k, compact: compact),
        ];
        // Inside the spectrum bars, outside the shell, all different.
        expect(radii.reduce(math.min), greaterThan(1.05));
        expect(radii.reduce(math.max), lessThan(compact ? 1.45 : 1.6));
        expect(radii.toSet().length, radii.length);
      }
      // Satellites go both ways.
      expect({for (var k = 0; k < PresenceFrame.workerRings; k++) PresenceFrame.workerDirection(k)}, {1.0, -1.0});
      frame.dispose();
    });

    test('the voice gauge is coloured by verdict: owner, unsure, another voice', () {
      expect(PresenceFrame.voiceColorFor(1), kPresenceVoiceOwner);
      expect(PresenceFrame.voiceColorFor(2 / 3), kPresenceVoiceOwner);
      expect(PresenceFrame.voiceColorFor(0.5), kPresenceVoiceUnsure);
      expect(PresenceFrame.voiceColorFor(1 / 3), kPresenceVoiceUnsure);
      expect(PresenceFrame.voiceColorFor(0.2), kPresenceVoiceForeign);
    });

    test('the full orb is painted in a centered square, the compact one fills', () {
      const size = Size(800, 500);
      final full = PresenceView.orbRect(size, compact: false);
      expect(full.center, const Offset(400, 250));
      expect(full.width, 500 * PresenceView.fullExtent);
      expect(full.height, full.width);
      expect(
        PresenceView.orbRect(const Size(122, 122), compact: true),
        const Rect.fromLTWH(0, 0, 122, 122),
      );
    });

    test('tint and tint2 apply micMuted palette over wake and yield to output muted', () {
      final frame = PresenceFrame();
      expect(frame.tint(kPresenceAccent), kPresenceAccent);
      expect(frame.tint2, kPresenceAccent2);

      frame
        ..wake = 1
        ..micMuted = 1;
      expect(frame.tint(kPresenceAccent), kPresenceMicMutedAccent);
      expect(frame.tint2, kPresenceMicMutedAccent2);

      frame.muted = 1;
      expect(frame.tint(kPresenceAccent), kPresenceMutedAccent);
      expect(frame.tint2, kPresenceMutedAccent2);
      frame.dispose();
    });

    test('mic-only mute is amber, clearly apart from the output-muted reds and the normal accents', () {
      double hue(Color c) => HSVColor.fromColor(c).hue;
      double apart(Color a, Color b) {
        final d = (hue(a) - hue(b)).abs() % 360;
        return math.min(d, 360 - d);
      }

      // Amber/gold: between orange and yellow.
      expect(hue(kPresenceMicMutedAccent), inInclusiveRange(35, 50));
      expect(hue(kPresenceMicMutedNote), inInclusiveRange(35, 50));
      for (final c in [kPresenceMicMutedAccent, kPresenceMicMutedNote]) {
        expect(apart(c, kPresenceMutedAccent), greaterThanOrEqualTo(30), reason: 'vs output-muted red');
        expect(apart(c, kPresenceMutedAccent2), greaterThanOrEqualTo(25), reason: 'vs output-muted orange-red');
        expect(apart(c, kPresenceAccent), greaterThanOrEqualTo(90), reason: 'vs violet');
        expect(apart(c, kPresenceAccent2), greaterThanOrEqualTo(90), reason: 'vs ice blue');
      }
      // The input aura stays warm, not red.
      expect(apart(kPresenceMicMutedAccent2, kPresenceMutedAccent), greaterThanOrEqualTo(30));
    });
  });

  group('worker rings', () {
    setUp(() {
      PresenceView.debugResetProgramCache();
      PresenceView.debugProgramLoader = () async => throw Exception('no shader in tests');
    });

    testWidgets('one per worker: grows in, flares and fades out', (tester) async {
      final signal = PresenceSignal()..workers = [5];
      await tester.pumpWidget(_host(signal, compact: false));
      await tester.pump();
      final frame =
          (tester
                      .widget<CustomPaint>(
                        find.descendant(of: find.byType(PresenceView), matching: find.byType(CustomPaint)),
                      )
                      .painter!
                  as PresenceFallbackPainter)
              .frame;
      Future<void> wait(int ms) async {
        for (var t = 0; t < ms; t += 16) {
          await tester.pump(const Duration(milliseconds: 16));
        }
      }

      List<bool> lit() => [for (var k = 0; k < PresenceFrame.workerRings; k++) frame.work[k] + frame.done[k] > 0];

      // A worker already running when the view opens: its ring is there.
      expect(frame.work[0], 1);
      expect(frame.workerScale[0], 1);
      expect(lit().where((x) => x).length, 1);

      // A new worker: a second ring grows out of the shell.
      signal.workers = [5, 6];
      await wait(48);
      expect(frame.work[1], inExclusiveRange(0, 1));
      expect(frame.workerScale[1], lessThan(1));
      await wait(3000);
      expect(frame.work[1], 1);
      expect(frame.workerScale[1], 1);

      // As many rings as workers, up to the cap.
      signal.workers = [for (var id = 5; id < 5 + PresenceSignal.maxWorkers + 2; id++) id];
      await wait(2000);
      expect(lit(), everyElement(isTrue));

      // A worker ends: its ring flares, widens and is gone.
      signal.workers = [6];
      await wait(32);
      expect(frame.done[0], greaterThan(0.8));
      expect(frame.workerScale[0], greaterThan(1));
      await wait(5000);
      expect(lit(), [false, true, for (var k = 2; k < PresenceFrame.workerRings; k++) false]);

      // No workers, no rings.
      signal.workers = [];
      await wait(5000);
      expect(lit(), everyElement(isFalse));
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      signal.dispose();
    });
  });

  group('rings around the shell', () {
    /// The fallback painter's ellipses: it draws every ring around the shell, and nothing else, as
    /// an oval.
    Matcher rings(int n) => paintsExactlyCountTimes(#drawOval, n);

    PaintingContextCallback paint(PresenceFrame frame, {required bool compact}) =>
        (context, offset) => PresenceFallbackPainter(frame: frame, accent: kPresenceAccent, compact: compact)
            .paint(context.canvas, const Size(400, 400));

    for (final compact in [false, true]) {
      test('compact=$compact: none without workers, one per running or just-ended worker', () {
        final frame = PresenceFrame();
        for (final mode in [0, 1, 2, 3]) {
          frame.state
            ..fillRange(0, 4, 0)
            ..[mode] = 1;
          frame
            ..level = 0.8
            ..advance(1.3, 4);
          expect(paint(frame, compact: compact), rings(0), reason: 'mode $mode, no worker');
        }
        frame.work[0] = 1;
        frame.work[3] = 1;
        expect(paint(frame, compact: compact), rings(2));
        // A worker that just ended flares its ring for a moment, then it is gone.
        frame
          ..work[3] = 0
          ..done[3] = 0.6;
        expect(paint(frame, compact: compact), rings(2));
        frame.done[3] = 0;
        expect(paint(frame, compact: compact), rings(1));
        frame.dispose();
      });
    }

    testWidgets('the view of a signal with no workers keeps every ring off', (tester) async {
      PresenceView.debugResetProgramCache();
      PresenceView.debugProgramLoader = () async => throw Exception('no shader in tests');
      final signal = PresenceSignal()..mode = PresenceMode.thinking;
      await tester.pumpWidget(_host(signal, compact: false));
      await tester.pump();
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      final frame = (tester
              .widget<CustomPaint>(find.descendant(of: find.byType(PresenceView), matching: find.byType(CustomPaint)))
              .painter! as PresenceFallbackPainter)
          .frame;
      expect(frame.work, everyElement(0));
      expect(frame.done, everyElement(0));
      expect(paint(frame, compact: false), rings(0));
      await tester.pumpWidget(const SizedBox());
      signal.dispose();
    });
  });

  group('transparent full orb', () {
    test('skips solid backdrop fill when background is Colors.transparent', () {
      final frame = PresenceFrame();
      PaintingContextCallback paintTransparent() => (context, offset) => PresenceFallbackPainter(
            frame: frame,
            accent: kPresenceAccent,
            compact: false,
            background: const Color(0x00000000),
          ).paint(context.canvas, const Size(240, 240));
      expect(paintTransparent(), paintsExactlyCountTimes(#drawRect, 0));
      frame.dispose();
    });
  });

  group('default loader', () {
    for (final compact in [false, true]) {
      testWidgets('compact=$compact pumps without throwing', (tester) async {
        final signal = PresenceSignal();
        await tester.pumpWidget(_host(signal, compact: compact));
        // Give the real asset load a chance to finish (or fail) off the fake clock.
        await tester.runAsync(() async {
          try {
            await PresenceView.loadProgram();
          } catch (_) {}
        });
        await tester.pump();
        await _exercise(tester, signal);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
        signal.dispose();
      });
    }
  });
}
