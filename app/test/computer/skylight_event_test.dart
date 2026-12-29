import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'SkyLight.stamp and ComputerControl.mouseEvent set real monotonic timestamps',
    () async {
      final runnerDir = _findRunnerDir();
      expect(runnerDir, isNotNull, reason: 'Could not locate app/macos/Runner');

      final tmp = Directory.systemTemp.createTempSync('minerva_skylight_test_');
      addTearDown(() => tmp.deleteSync(recursive: true));

      final stubSwift = File('${tmp.path}/FlutterMacOS.swift')
        ..writeAsStringSync('''
import Foundation

public protocol FlutterBinaryMessenger {}

public typealias FlutterResult = (Any?) -> Void

public final class FlutterMethodCall {
  public let method: String = ""
  public let arguments: Any? = nil
}

public final class FlutterMethodChannel {
  public init(name: String, binaryMessenger: FlutterBinaryMessenger) {}
  public func setMethodCallHandler(_ handler: ((FlutterMethodCall, @escaping FlutterResult) -> Void)?) {}
}

public final class FlutterError: NSObject {
  public init(code: String, message: String?, details: Any?) {}
}

public final class FlutterStandardTypedData: NSObject {
  public init(bytes: Data) {}
}
''');

      final windowStubSwift = File('${tmp.path}/MainFlutterWindowStub.swift')
        ..writeAsStringSync('''
import Cocoa

final class MainFlutterWindow: NSWindow {
  var passThroughHolds = 0
  func updateMousePassThrough() {}
}
''');

      final mainSwift = File('${tmp.path}/main.swift')
        ..writeAsStringSync(r'''
import Cocoa

func check(_ cond: @autoclosure () -> Bool, _ msg: String) {
  if !cond() {
    fputs("FAIL: \(msg)\n", stderr)
    exit(1)
  }
}

func assertValidStamp(_ e: CGEvent, before: UInt64, after: UInt64, label: String) {
  check(e.timestamp != 0, "\(label): timestamp must not be 0")
  check(e.timestamp >= before && e.timestamp <= after, "\(label): timestamp \(e.timestamp) outside [\(before), \(after)]")
  let raw58 = UInt64(bitPattern: e.getIntegerValueField(CGEventField(rawValue: 58)!))
  check(raw58 == e.timestamp, "\(label): raw field 58 (\(raw58)) != timestamp (\(e.timestamp))")
  let nse = NSEvent(cgEvent: e)
  check(nse != nil, "\(label): NSEvent(cgEvent:) returned nil")
  if let nse = nse {
    let uptime = ProcessInfo.processInfo.systemUptime
    check(abs(nse.timestamp - uptime) < 5.0, "\(label): NSEvent.timestamp (\(nse.timestamp)) far from uptime (\(uptime))")
    if uptime > 2.0 {
      check(nse.timestamp > 1.0, "\(label): NSEvent.timestamp (\(nse.timestamp)) looks truncated modulo 1s")
    }
  }
}

// 1. SkyLight.stamp stamps mouse, keyboard, and scroll wheel events with monotonic uptime.
let samples: [(String, CGEvent)] = [
  ("mouse", CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: CGPoint(x: 10, y: 20), mouseButton: .left)!),
  ("key", CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: true)!),
  ("scroll", CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: -1, wheel2: 0, wheel3: 0)!),
]
for (name, e) in samples {
  check(e.timestamp == 0, "\(name): expected zero initial timestamp")
  let before = DispatchTime.now().uptimeNanoseconds
  SkyLight.stamp(e)
  let after = DispatchTime.now().uptimeNanoseconds
  assertValidStamp(e, before: before, after: after, label: "stamp(\(name))")
}

// 2. SkyLight.stamp preserves an existing non-zero timestamp.
let preset: UInt64 = 123_456_789_000
let kept = CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: true)!
kept.timestamp = preset
SkyLight.stamp(kept)
check(kept.timestamp == preset, "stamp overwrote preset timestamp")

// 3. ComputerControl.mouseEvent stamps field 58 with uptime and preserves routing fields.
let win = ComputerControl.Win(pid: 4242, id: 9876, frame: CGRect(x: 100, y: 50, width: 800, height: 600))
let src = CGEventSource(stateID: .hidSystemState)
let beforeMouse = DispatchTime.now().uptimeNanoseconds
let e1 = try ComputerControl.mouseEvent(
  .leftMouseDown, at: CGPoint(x: 250, y: 180), in: win, button: .left, clickState: 1, phase: 3, source: src)
let afterMouse = DispatchTime.now().uptimeNanoseconds
assertValidStamp(e1, before: beforeMouse, after: afterMouse, label: "mouseEvent")

check(e1.getIntegerValueField(CGEventField(rawValue: 40)!) == 4242, "targetPid mismatch")
for f: UInt32 in [51, 91, 92] {
  check(e1.getIntegerValueField(CGEventField(rawValue: f)!) == 9876, "window field \(f) mismatch")
}
check(e1.getIntegerValueField(CGEventField(rawValue: 1)!) == 1, "clickState mismatch")
check(e1.getIntegerValueField(CGEventField(rawValue: 3)!) == Int64(CGMouseButton.left.rawValue), "buttonNumber mismatch")
check(e1.getIntegerValueField(CGEventField(rawValue: 7)!) == 3, "subtype mismatch")
check(e1.getIntegerValueField(CGEventField(rawValue: 0)!) == 3, "mouseNumber mismatch")
check(e1.getIntegerValueField(.eventSourceUserData) == ComputerControl.syntheticEventTag, "syntheticEventTag mismatch")

// 4. Sequential mouse events have strictly increasing timestamps.
usleep(2_000)
let e2 = try ComputerControl.mouseEvent(
  .leftMouseUp, at: CGPoint(x: 250, y: 180), in: win, button: .left, clickState: 1, phase: 3, source: src)
check(e2.timestamp > e1.timestamp, "expected e2.timestamp (\(e2.timestamp)) > e1.timestamp (\(e1.timestamp))")

// 5. UserActivityMonitor filters synthetic events and mouse jitter, tracks human input and HID windows.
let monitor = UserActivityMonitor()
monitor.resetForTesting(monitorStart: 100.0)

func tagSynthetic(_ e: CGEvent) -> CGEvent {
  e.setIntegerValueField(.eventSourceUserData, value: ComputerControl.syntheticEventTag)
  return e
}

let synthMouse = tagSynthetic(
  CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: 50, y: 50), mouseButton: .left)!)
synthMouse.setIntegerValueField(.mouseEventDeltaX, value: 40)
check(!monitor.recordEvent(.mouseMoved, event: synthMouse, now: 101.0), "synthetic mouseMove must be ignored")

let synthClick = tagSynthetic(
  CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: CGPoint(x: 50, y: 50), mouseButton: .left)!)
check(!monitor.recordEvent(.leftMouseDown, event: synthClick, now: 101.1), "synthetic click must be ignored")

let synthDrag = tagSynthetic(
  CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged, mouseCursorPosition: CGPoint(x: 70, y: 70), mouseButton: .left)!)
check(!monitor.recordEvent(.leftMouseDragged, event: synthDrag, now: 101.2), "synthetic drag must be ignored")

let synthScroll = tagSynthetic(
  CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: -2, wheel2: 0, wheel3: 0)!)
check(!monitor.recordEvent(.scrollWheel, event: synthScroll, now: 101.3), "synthetic scroll must be ignored")

let synthKey = tagSynthetic(CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: true)!)
check(!monitor.recordEvent(.keyDown, event: synthKey, now: 101.4), "synthetic key must be ignored")
check(monitor.currentSeq() == 0, "synthetic events must not bump seq")

// Zero-delta mouse move and tiny jitter (<4 px step, <6 px net, <10 px path) ignored.
let zeroMove = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: .zero, mouseButton: .left)!
check(!monitor.recordEvent(.mouseMoved, event: zeroMove, now: 102.0), "zero-delta move ignored")

let jitter1 = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: .zero, mouseButton: .left)!
jitter1.setIntegerValueField(.mouseEventDeltaX, value: 2)
check(!monitor.recordEvent(.mouseMoved, event: jitter1, now: 102.1), "2px move should be ignored as jitter")

// Accumulated small movements (>=6px net) trigger.
let jitter2 = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: .zero, mouseButton: .left)!
jitter2.setIntegerValueField(.mouseEventDeltaX, value: 2)
check(!monitor.recordEvent(.mouseMoved, event: jitter2, now: 102.2), "4px net should still wait")
let jitter3 = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: .zero, mouseButton: .left)!
jitter3.setIntegerValueField(.mouseEventDeltaX, value: 2)
check(monitor.recordEvent(.mouseMoved, event: jitter3, now: 102.3), "6px accumulated move must trigger")
let s1 = monitor.snapshot(sinceSeq: 0, now: 102.8)
check((s1["seq"] as? Int) == 1, "expected seq 1 after accumulated move")
check((s1["idleMs"] as? Int) == 500, "expected idleMs 500")
check((s1["kinds"] as? [String]) == ["mouse"], "expected kinds [mouse]")

// Single >= 4px step triggers immediately.
let bigMove = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: .zero, mouseButton: .left)!
bigMove.setIntegerValueField(.mouseEventDeltaY, value: 5)
check(monitor.recordEvent(.mouseMoved, event: bigMove, now: 103.0), "5px step must trigger")

// Zero-delta scroll ignored, non-zero scroll recorded.
let zeroScroll = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: 0, wheel2: 0, wheel3: 0)!
check(!monitor.recordEvent(.scrollWheel, event: zeroScroll, now: 103.1), "zero scroll must be ignored")
let realScroll = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: -1, wheel2: 0, wheel3: 0)!
check(monitor.recordEvent(.scrollWheel, event: realScroll, now: 103.2), "real scroll must trigger")

// Click, drag and keyboard recorded immediately.
let realClick = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: .zero, mouseButton: .left)!
check(monitor.recordEvent(.leftMouseDown, event: realClick, now: 103.3), "real click must trigger")
let realDrag = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged, mouseCursorPosition: .zero, mouseButton: .left)!
check(monitor.recordEvent(.leftMouseDragged, event: realDrag, now: 103.4), "real drag must trigger")
let realKey = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)!
check(monitor.recordEvent(.keyDown, event: realKey, now: 103.5), "real key must trigger")
check(monitor.hasHumanActivity(since: 1), "hasHumanActivity(since: 1) must be true")
let sAll = monitor.snapshot(sinceSeq: 1, now: 104.0)
check((sAll["kinds"] as? [String]) == ["mouse", "click", "scroll", "keyboard"], "expected all kinds")

// Pre-monitor HID idle seeds idleMs without bumping seq.
monitor.resetForTesting(monitorStart: 200.0)
check(!monitor.applyHidIdle(kind: "keyboard", idleSeconds: 1.0, now: 200.0), "pre-monitor HID must not bump seq")
check(monitor.currentSeq() == 0, "pre-monitor HID kept seq at 0")
let seeded = monitor.snapshot(sinceSeq: 0, now: 200.5)
check((seeded["idleMs"] as? Int) == 1500, "seeded idleMs expected 1500, got \(String(describing: seeded["idleMs"]))")

// withOwnMouse / withOwnKey suppress HID fallback during synthetic window, allow genuine input after.
let tStart = ProcessInfo.processInfo.systemUptime
monitor.resetForTesting(monitorStart: tStart - 5.0)
monitor.withOwnMouse {
  let mid = ProcessInfo.processInfo.systemUptime
  check(!monitor.applyHidIdle(kind: "mouse", idleSeconds: 0.0, now: mid), "HID mouse during ownMouse suppressed")
}
let afterOwnMouse = ProcessInfo.processInfo.systemUptime
check(!monitor.applyHidIdle(kind: "mouse", idleSeconds: 0.0, now: afterOwnMouse + 0.1), "HID mouse inside 0.35s tail suppressed")
check(monitor.applyHidIdle(kind: "mouse", idleSeconds: 0.0, now: afterOwnMouse + 1.0), "HID mouse after tail triggers")

monitor.withOwnKey {
  let mid = ProcessInfo.processInfo.systemUptime
  check(!monitor.applyHidIdle(kind: "keyboard", idleSeconds: 0.0, now: mid), "HID key during ownKey suppressed")
}
let afterOwnKey = ProcessInfo.processInfo.systemUptime
check(!monitor.applyHidIdle(kind: "keyboard", idleSeconds: 0.0, now: afterOwnKey + 0.1), "HID key inside 0.35s tail suppressed")
check(monitor.applyHidIdle(kind: "keyboard", idleSeconds: 0.0, now: afterOwnKey + 1.0), "HID key after tail triggers")

print("OK")
''');

      // Compile stub FlutterMacOS module so real Runner Swift sources import it unmodified.
      final modBuild = await Process.run('swiftc', [
        '-emit-module',
        '-emit-object',
        '-parse-as-library',
        '-module-name',
        'FlutterMacOS',
        '-emit-module-path',
        '${tmp.path}/FlutterMacOS.swiftmodule',
        '-o',
        '${tmp.path}/FlutterMacOS.o',
        stubSwift.path,
      ]);
      expect(modBuild.exitCode, 0, reason: 'FlutterMacOS stub compile failed:\n${modBuild.stderr}');

      final bin = '${tmp.path}/skylight_test';
      final testBuild = await Process.run('swiftc', [
        '-I',
        tmp.path,
        '-o',
        bin,
        '${tmp.path}/FlutterMacOS.o',
        '$runnerDir/SkyLight.swift',
        '$runnerDir/GhostCursor.swift',
        '$runnerDir/ComputerControl.swift',
        windowStubSwift.path,
        mainSwift.path,
      ]);
      expect(testBuild.exitCode, 0, reason: 'Swift test compile failed:\n${testBuild.stderr}');

      final run = await Process.run(bin, []);
      expect(run.exitCode, 0, reason: 'Swift test failed:\nstdout: ${run.stdout}\nstderr: ${run.stderr}');
      expect((run.stdout as String).trim(), 'OK');
    },
    skip: Platform.isMacOS ? false : 'macOS only',
  );
}

String? _findRunnerDir() {
  var dir = Directory.current;
  for (var i = 0; i < 6; i++) {
    for (final candidate in ['${dir.path}/macos/Runner', '${dir.path}/app/macos/Runner']) {
      if (File('$candidate/SkyLight.swift').existsSync()) return candidate;
    }
    final parent = dir.parent;
    if (parent.path == dir.path) break;
    dir = parent;
  }
  return null;
}
