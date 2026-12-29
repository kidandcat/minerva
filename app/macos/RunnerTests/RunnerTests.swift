import ApplicationServices
import Cocoa
import XCTest
@testable import Minerva

class RunnerTests: XCTestCase {

  func testStampSetsMonotonicUptimeAndPreservesPreset() {
    let samples = [
      CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: .zero, mouseButton: .left)!,
      CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: true)!,
      CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: -1, wheel2: 0, wheel3: 0)!,
    ]
    for e in samples {
      XCTAssertEqual(e.timestamp, 0)
      let before = DispatchTime.now().uptimeNanoseconds
      SkyLight.stamp(e)
      let after = DispatchTime.now().uptimeNanoseconds
      XCTAssertGreaterThanOrEqual(e.timestamp, before)
      XCTAssertLessThanOrEqual(e.timestamp, after)
      XCTAssertEqual(UInt64(bitPattern: e.getIntegerValueField(CGEventField(rawValue: 58)!)), e.timestamp)
      let nse = NSEvent(cgEvent: e)
      XCTAssertNotNil(nse)
      if let nse = nse {
        let uptime = ProcessInfo.processInfo.systemUptime
        XCTAssertLessThan(abs(nse.timestamp - uptime), 5.0)
        if uptime > 2.0 { XCTAssertGreaterThan(nse.timestamp, 1.0) }
      }
    }

    let preset: UInt64 = 123_456_789_000
    let kept = CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: true)!
    kept.timestamp = preset
    SkyLight.stamp(kept)
    XCTAssertEqual(kept.timestamp, preset)
  }

  func testMouseEventSetsMonotonicTimestampAndRoutingFields() throws {
    let win = ComputerControl.Win(pid: 4242, id: 9876, frame: CGRect(x: 100, y: 50, width: 800, height: 600))
    let src = CGEventSource(stateID: .hidSystemState)
    let before = DispatchTime.now().uptimeNanoseconds
    let e1 = try ComputerControl.mouseEvent(
      .leftMouseDown, at: CGPoint(x: 250, y: 180), in: win, button: .left, clickState: 1, phase: 3, source: src)
    let after = DispatchTime.now().uptimeNanoseconds

    XCTAssertGreaterThanOrEqual(e1.timestamp, before)
    XCTAssertLessThanOrEqual(e1.timestamp, after)
    XCTAssertEqual(UInt64(bitPattern: e1.getIntegerValueField(CGEventField(rawValue: 58)!)), e1.timestamp)
    XCTAssertEqual(e1.getIntegerValueField(CGEventField(rawValue: 40)!), 4242)
    XCTAssertEqual(e1.getIntegerValueField(CGEventField(rawValue: 51)!), 9876)
    XCTAssertEqual(e1.getIntegerValueField(CGEventField(rawValue: 91)!), 9876)
    XCTAssertEqual(e1.getIntegerValueField(CGEventField(rawValue: 92)!), 9876)
    XCTAssertEqual(e1.getIntegerValueField(CGEventField(rawValue: 1)!), 1)
    XCTAssertEqual(e1.getIntegerValueField(CGEventField(rawValue: 3)!), Int64(CGMouseButton.left.rawValue))
    XCTAssertEqual(e1.getIntegerValueField(CGEventField(rawValue: 7)!), 3)
    XCTAssertEqual(e1.getIntegerValueField(CGEventField(rawValue: 0)!), 3)
    XCTAssertEqual(e1.getIntegerValueField(.eventSourceUserData), ComputerControl.syntheticEventTag)

    usleep(2_000)
    let e2 = try ComputerControl.mouseEvent(
      .leftMouseUp, at: CGPoint(x: 250, y: 180), in: win, button: .left, clickState: 1, phase: 3, source: src)
    XCTAssertGreaterThan(e2.timestamp, e1.timestamp)
  }

  func testUserActivityMonitorFiltersSyntheticAndJitterAndTracksHumanInput() {
    let monitor = UserActivityMonitor()
    monitor.resetForTesting(monitorStart: 100.0)

    func tagSynthetic(_ e: CGEvent) -> CGEvent {
      e.setIntegerValueField(.eventSourceUserData, value: ComputerControl.syntheticEventTag)
      return e
    }

    let synthMove = tagSynthetic(
      CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: .zero, mouseButton: .left)!)
    synthMove.setIntegerValueField(.mouseEventDeltaX, value: 30)
    XCTAssertFalse(monitor.recordEvent(.mouseMoved, event: synthMove, now: 101.0))

    let synthClick = tagSynthetic(
      CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: .zero, mouseButton: .left)!)
    XCTAssertFalse(monitor.recordEvent(.leftMouseDown, event: synthClick, now: 101.1))

    let synthScroll = tagSynthetic(
      CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: -1, wheel2: 0, wheel3: 0)!)
    XCTAssertFalse(monitor.recordEvent(.scrollWheel, event: synthScroll, now: 101.2))

    let synthKey = tagSynthetic(CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: true)!)
    XCTAssertFalse(monitor.recordEvent(.keyDown, event: synthKey, now: 101.3))
    XCTAssertEqual(monitor.currentSeq(), 0)

    // Jitter below threshold ignored; accumulated >= 6 px triggers.
    let j1 = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: .zero, mouseButton: .left)!
    j1.setIntegerValueField(.mouseEventDeltaX, value: 2)
    XCTAssertFalse(monitor.recordEvent(.mouseMoved, event: j1, now: 102.0))
    let j2 = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: .zero, mouseButton: .left)!
    j2.setIntegerValueField(.mouseEventDeltaX, value: 2)
    XCTAssertFalse(monitor.recordEvent(.mouseMoved, event: j2, now: 102.1))
    let j3 = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: .zero, mouseButton: .left)!
    j3.setIntegerValueField(.mouseEventDeltaX, value: 2)
    XCTAssertTrue(monitor.recordEvent(.mouseMoved, event: j3, now: 102.2))

    let zeroScroll = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: 0, wheel2: 0, wheel3: 0)!
    XCTAssertFalse(monitor.recordEvent(.scrollWheel, event: zeroScroll, now: 102.5))

    let realScroll = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: -2, wheel2: 0, wheel3: 0)!
    XCTAssertTrue(monitor.recordEvent(.scrollWheel, event: realScroll, now: 102.6))

    let realKey = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)!
    XCTAssertTrue(monitor.recordEvent(.keyDown, event: realKey, now: 102.7))
    XCTAssertTrue(monitor.hasHumanActivity(since: 1))

    let snap = monitor.snapshot(sinceSeq: 1, now: 103.2)
    XCTAssertEqual(snap["kinds"] as? [String], ["scroll", "keyboard"])
    XCTAssertEqual(snap["idleMs"] as? Int, 500)

    // Pre-monitor HID idle seeds idleMs without bumping seq.
    monitor.resetForTesting(monitorStart: 200.0)
    XCTAssertFalse(monitor.applyHidIdle(kind: "keyboard", idleSeconds: 1.0, now: 200.0))
    XCTAssertEqual(monitor.currentSeq(), 0)
    XCTAssertEqual(monitor.snapshot(sinceSeq: 0, now: 200.5)["idleMs"] as? Int, 1500)

    // Own mouse/key windows suppress false HID fallback events.
    let base = ProcessInfo.processInfo.systemUptime
    monitor.resetForTesting(monitorStart: base - 5.0)
    monitor.withOwnMouse {
      XCTAssertFalse(monitor.applyHidIdle(kind: "mouse", idleSeconds: 0.0, now: ProcessInfo.processInfo.systemUptime))
    }
    let afterMouse = ProcessInfo.processInfo.systemUptime
    XCTAssertFalse(monitor.applyHidIdle(kind: "mouse", idleSeconds: 0.0, now: afterMouse + 0.1))
    XCTAssertTrue(monitor.applyHidIdle(kind: "mouse", idleSeconds: 0.0, now: afterMouse + 1.0))

    monitor.withOwnKey {
      XCTAssertFalse(monitor.applyHidIdle(kind: "keyboard", idleSeconds: 0.0, now: ProcessInfo.processInfo.systemUptime))
    }
    let afterKey = ProcessInfo.processInfo.systemUptime
    XCTAssertFalse(monitor.applyHidIdle(kind: "keyboard", idleSeconds: 0.0, now: afterKey + 0.1))
    XCTAssertTrue(monitor.applyHidIdle(kind: "keyboard", idleSeconds: 0.0, now: afterKey + 1.0))
  }
}
