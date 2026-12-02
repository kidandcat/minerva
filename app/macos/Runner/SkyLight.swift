import ApplicationServices
import Cocoa

/// Input to an app that is not in front, without the real pointer or the user's keyboard focus:
/// the private SkyLight calls that cua-driver (trycua/cua, MIT, `libs/cua-driver`
/// `input/skylight.rs` and `input/mouse.rs`) uses, which in turn takes the focus records from
/// yabai (MIT). Every symbol is looked up at run time; when one is missing (a future macOS), the
/// callers fall back to the public `CGEventPostToPid`, or to the visible path (design §3.5
/// "Background input").
///
/// - `SLEventPostToPid` posts an event to one process. Unlike the public `CGEventPostToPid` it
///   goes through `CGSTickleActivityMonitor`, which is why Chromium takes its clicks as real input.
/// - Keyboard events carry an `SLSEventAuthenticationMessage` (macOS 14+): Chromium drops keys
///   without one. Not for shortcuts that a menu answers: with the message the event skips the
///   path AppKit's menus listen on.
/// - The focus record (`SLPSPostEventRecordTo`, 248 bytes) tells an app that one of its windows
///   is key without raising it or taking the keyboard from the user's app.
enum SkyLight {
  private static let skyLight: UnsafeMutableRawPointer? = dlopen(
    "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
  /// dlsym's RTLD_DEFAULT: every image loaded in the process.
  private static let anyImage = UnsafeMutableRawPointer(bitPattern: -2)

  private static func symbol<T>(_ name: String, as _: T.Type) -> T? {
    guard let p = (skyLight.flatMap { dlsym($0, name) }) ?? dlsym(anyImage, name) else { return nil }
    return unsafeBitCast(p, to: T.self)
  }

  private typealias PostToPid = @convention(c) (pid_t, UnsafeMutableRawPointer) -> Void
  private typealias SetAuthMessage = @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer) -> Void
  private typealias SetWindowLocation = @convention(c) (UnsafeMutableRawPointer, CGPoint) -> Void
  private typealias SetIntegerField = @convention(c) (UnsafeMutableRawPointer, UInt32, Int64) -> Void
  private typealias MainConnection = @convention(c) () -> UInt32
  private typealias WindowOwner = @convention(c) (UInt32, UInt32, UnsafeMutablePointer<UInt32>) -> Int32
  private typealias ConnectionPSN = @convention(c) (UInt32, UnsafeMutableRawPointer) -> Int32
  private typealias PostEventRecord = @convention(c) (UnsafeRawPointer, UnsafePointer<UInt8>) -> Int32
  private typealias FrontProcess = @convention(c) (UnsafeMutableRawPointer) -> Int32
  private typealias ProcessForPid = @convention(c) (pid_t, UnsafeMutableRawPointer) -> Int32
  private typealias KeyFocusProcess = @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer) -> Int32
  private typealias ProcessPid = @convention(c) (UnsafeRawPointer, UnsafeMutablePointer<pid_t>) -> Int32
  private typealias AuthFactory = @convention(c) (
    UnsafeRawPointer, UnsafeRawPointer, UnsafeMutableRawPointer, Int32, UInt32
  ) -> UnsafeMutableRawPointer?
  private typealias AXWindowNumber = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError

  private static let postToPid = symbol("SLEventPostToPid", as: PostToPid.self)
  private static let setAuthMessage = symbol("SLEventSetAuthenticationMessage", as: SetAuthMessage.self)
  private static let setWindowLocation = symbol("CGEventSetWindowLocation", as: SetWindowLocation.self)
  private static let setIntegerField = symbol("SLEventSetIntegerValueField", as: SetIntegerField.self)
  private static let mainConnection = symbol("CGSMainConnectionID", as: MainConnection.self)
  private static let windowOwner = symbol("SLSGetWindowOwner", as: WindowOwner.self)
  private static let connectionPSN = symbol("SLSGetConnectionPSN", as: ConnectionPSN.self)
  private static let postEventRecord = symbol("SLPSPostEventRecordTo", as: PostEventRecord.self)
  private static let frontProcess = symbol("_SLPSGetFrontProcess", as: FrontProcess.self)
  private static let processForPid = symbol("GetProcessForPID", as: ProcessForPid.self)
  private static let keyFocusProcess = symbol("SLPSGetKeyFocusProcess", as: KeyFocusProcess.self)
  private static let processPid = symbol("GetProcessPID", as: ProcessPid.self)
  private static let msgSend = symbol("objc_msgSend", as: AuthFactory.self)
  private static let axWindowNumber = symbol("_AXUIElementGetWindow", as: AXWindowNumber.self)

  /// Whether events reach a process through SkyLight (else the public, weaker CGEventPostToPid).
  static var canPost: Bool { postToPid != nil }

  /// Whether an app can be told one of its windows is key without raising it.
  static var canFocus: Bool {
    postEventRecord != nil && (processForPid != nil || (mainConnection != nil && windowOwner != nil && connectionPSN != nil))
  }

  // MARK: - Events

  /// Raw CGEvent fields that have no public name (and Swift's `CGEventField` cannot hold).
  /// Field 58 is `kCGEventTimestamp` (`CGEvent.timestamp`) and must never be overwritten with a
  /// synthetic ID.
  enum Field: UInt32 {
    case mouseNumber = 0, clickState = 1, buttonNumber = 3, subtype = 7
    /// The target pid: Chromium's filter for synthetic events.
    case targetPid = 40
    case windowNumber = 51
    case windowUnderPointer = 91, windowThatCanHandle = 92
  }

  static func set(_ e: CGEvent, _ field: Field, _ value: Int64) {
    if let set = setIntegerField {
      set(Unmanaged.passUnretained(e).toOpaque(), field.rawValue, value)
    } else if let f = CGEventField(rawValue: field.rawValue) {
      e.setIntegerValueField(f, value: value)
    }
  }

  /// The point inside its window a real click carries (window-local, top-left origin).
  static func setWindowLocation(_ e: CGEvent, _ p: CGPoint) {
    setWindowLocation?(Unmanaged.passUnretained(e).toOpaque(), p)
  }

  /// Stamps [e] with the current monotonic uptime (nanoseconds since boot, matching
  /// `NSEvent.timestamp` and Chromium's `base::TimeTicks`) when it has no timestamp yet.
  /// Events posted directly to a pid bypass HID timestamping; a zero or truncated timestamp
  /// (such as writing a synthetic id to field 58, which is `kCGEventTimestamp`) fails
  /// Chromium's `SoftNavigationHeuristics` `CHECK_GT(user_interaction_timestamp, time_origin)`
  /// and crashes the renderer with SIGTRAP ("Aw, Snap! Error code: 5") on SPA navigations
  /// (trycua/cua #7292).
  static func stamp(_ e: CGEvent) {
    if e.timestamp == 0 { e.timestamp = DispatchTime.now().uptimeNanoseconds }
  }

  /// Posts [e] to [pid] alone. [authenticated]: with the message Chromium wants on key events.
  static func post(_ e: CGEvent, to pid: pid_t, authenticated: Bool = false) {
    stamp(e)
    guard let post = postToPid else {
      e.postToPid(pid)
      return
    }
    let raw = Unmanaged.passUnretained(e).toOpaque()
    if authenticated { attachAuthMessage(raw, pid) }
    post(pid, raw)
  }

  private static func attachAuthMessage(_ event: UnsafeMutableRawPointer, _ pid: pid_t) {
    // The class is on macOS 14, its factory only from 15: ask before sending (cua-driver #1503).
    guard let set = setAuthMessage, let send = msgSend, let cls = NSClassFromString("SLSEventAuthenticationMessage")
    else { return }
    let sel = NSSelectorFromString("messageWithEventRecord:pid:version:")
    guard (cls as AnyObject).responds(to: sel) else { return }
    // __CGEvent is {CFRuntimeBase, uint32_t, SLSEventRecord *}: the record sits at 24 on 64-bit.
    var record: UnsafeMutableRawPointer?
    for offset in [24, 32, 16] {
      if let p = event.load(fromByteOffset: offset, as: UnsafeMutableRawPointer?.self) {
        record = p
        break
      }
    }
    guard let record = record else { return }
    autoreleasepool {
      let clsPtr = UnsafeRawPointer(Unmanaged.passUnretained(cls as AnyObject).toOpaque())
      let selPtr = unsafeBitCast(sel, to: UnsafeRawPointer.self)
      if let message = send(clsPtr, selPtr, record, pid, 0) { set(event, message) }
    }
  }

  // MARK: - Focus without raising

  /// The 8-byte process serial number of the owner of [window] (or of [pid]).
  private static func psn(window: CGWindowID, pid: pid_t) -> [UInt8]? {
    var out = [UInt8](repeating: 0, count: 8)
    if let main = mainConnection, let owner = windowOwner, let toPSN = connectionPSN {
      var cid: UInt32 = 0
      if owner(main(), window, &cid) == 0, cid != 0, out.withUnsafeMutableBytes({ toPSN(cid, $0.baseAddress!) }) == 0 {
        return out
      }
    }
    if let forPid = processForPid, out.withUnsafeMutableBytes({ forPid(pid, $0.baseAddress!) }) == 0 { return out }
    return nil
  }

  /// The focus (or defocus) record for [window].
  private static func record(_ window: CGWindowID, focus: Bool) -> [UInt8] {
    var r = [UInt8](repeating: 0, count: 0xF8)
    r[0x04] = 0xF8
    r[0x08] = 0x0D
    withUnsafeBytes(of: window.littleEndian) { for (i, b) in $0.enumerated() { r[0x3C + i] = b } }
    r[0x8A] = focus ? 0x01 : 0x02
    return r
  }

  private static func send(_ record: [UInt8], to psn: [UInt8]) -> Bool {
    guard let post = postEventRecord else { return false }
    return psn.withUnsafeBytes { p in record.withUnsafeBufferPointer { post(p.baseAddress!, $0.baseAddress!) } } == 0
  }

  /// Tells [pid] that its [window] is key, without raising it, activating the app, or taking key
  /// status from the user's window (only the focus record to the target: the defocus record to
  /// the front app made the user's window drop their typing, cua-driver found).
  @discardableResult
  static func focusWithoutRaise(pid: pid_t, window: CGWindowID) -> Bool {
    guard let target = psn(window: window, pid: pid) else { return false }
    return send(record(window, focus: true), to: target)
  }

  /// Undoes [focusWithoutRaise] once the input is delivered: [window] of [pid] loses focus and
  /// the user's [userWindow] of [userPid] gets it back.
  @discardableResult
  static func giveFocusBack(pid: pid_t, window: CGWindowID, userPid: pid_t, userWindow: CGWindowID) -> Bool {
    guard let target = psn(window: window, pid: pid), let user = psn(window: userWindow, pid: userPid) else {
      return false
    }
    let a = send(record(window, focus: false), to: target)
    let b = send(record(userWindow, focus: true), to: user)
    return a && b
  }

  /// The pid WindowServer sends the keyboard to (normally the front app's).
  static func keyFocusPid() -> pid_t? {
    guard let get = keyFocusProcess, let toPid = processPid else { return nil }
    var psn = [UInt8](repeating: 0, count: 8)
    var other = [UInt64](repeating: 0, count: 2)
    let err = psn.withUnsafeMutableBytes { p in other.withUnsafeMutableBytes { get(p.baseAddress!, $0.baseAddress!) } }
    guard err == 0, psn.contains(where: { $0 != 0 }) else { return nil }
    var pid: pid_t = 0
    guard psn.withUnsafeBytes({ toPid($0.baseAddress!, &pid) }) == 0, pid > 0 else { return nil }
    return pid
  }

  /// The front process as WindowServer has it. NSWorkspace's frontmostApplication can lag behind
  /// (or miss) an app that activates itself while Minerva's thread waits.
  static func frontPid() -> pid_t? {
    guard let get = frontProcess, let toPid = processPid else { return nil }
    var psn = [UInt8](repeating: 0, count: 8)
    guard psn.withUnsafeMutableBytes({ get($0.baseAddress!) }) == 0, psn.contains(where: { $0 != 0 }) else { return nil }
    var pid: pid_t = 0
    guard psn.withUnsafeBytes({ toPid($0.baseAddress!, &pid) }) == 0, pid > 0 else { return nil }
    return pid
  }

  /// The WindowServer number of an AX window.
  static func windowNumber(_ window: AXUIElement) -> CGWindowID? {
    guard let get = axWindowNumber else { return nil }
    var id: CGWindowID = 0
    return get(window, &id) == .success && id != 0 ? id : nil
  }
}
