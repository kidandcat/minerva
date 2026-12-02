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
