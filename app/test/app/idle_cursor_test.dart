import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:minerva/app/idle_cursor.dart';

void main() {
  late int hidden, taps;

  Future<TestGesture> start(WidgetTester tester, {bool enabled = true}) async {
    hidden = 0;
    taps = 0;
    await tester.pumpWidget(Directionality(
      textDirection: TextDirection.ltr,
      child: Align(
        alignment: Alignment.topLeft,
        child: SizedBox(
          width: 200,
          height: 200,
          child: IdleCursorHider(
            enabled: enabled,
            onIdle: () => hidden++,
            child: GestureDetector(onTap: () => taps++, child: const ColoredBox(color: Colors.black)),
          ),
        ),
      ),
    ));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer(location: const Offset(400, 400));
    return mouse;
  }

  testWidgets('hides once after 3 s resting over it, again only after a move', (tester) async {
    final mouse = await start(tester);
    await mouse.moveTo(const Offset(50, 50));
    await tester.pump(const Duration(milliseconds: 2900));
    expect(hidden, 0);
    // A move starts the wait over.
    await mouse.moveTo(const Offset(60, 50));
    await tester.pump(const Duration(milliseconds: 2900));
    expect(hidden, 0);
    await tester.pump(const Duration(milliseconds: 200));
    expect(hidden, 1);
    await tester.pump(const Duration(seconds: 10));
    expect(hidden, 1);
    await mouse.moveTo(const Offset(70, 50));
    await tester.pump(const Duration(seconds: 3));
    expect(hidden, 2);
  });

  testWidgets('not once the cursor has left it', (tester) async {
    final mouse = await start(tester);
    await mouse.moveTo(const Offset(50, 50));
    await tester.pump(const Duration(seconds: 1));
    await mouse.moveTo(const Offset(300, 300));
    await tester.pump(const Duration(seconds: 5));
    expect(hidden, 0);
  });

  testWidgets('clicks go through, and a click starts the wait over', (tester) async {
    final mouse = await start(tester);
    await mouse.moveTo(const Offset(50, 50));
    await tester.pump(const Duration(seconds: 2));
    await mouse.down(const Offset(50, 50));
    await mouse.up();
    await tester.pump(const Duration(seconds: 2));
    expect(taps, 1);
    expect(hidden, 0);
    await tester.pump(const Duration(seconds: 1));
    expect(hidden, 1);
  });

  testWidgets('never while off (the orb, the morph)', (tester) async {
    final mouse = await start(tester, enabled: false);
    await mouse.moveTo(const Offset(50, 50));
    await tester.pump(const Duration(seconds: 5));
    expect(hidden, 0);
  });
}
