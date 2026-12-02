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
}
