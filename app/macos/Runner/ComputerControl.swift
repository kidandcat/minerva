import ApplicationServices
import Carbon.HIToolbox
import Cocoa
import FlutterMacOS
import ScreenCaptureKit

/// Computer use for the computer-use workers: see the screen or zoom into part of it, read the
/// accessibility tree of a window (ui_tree, `[n]` per element), move the pointer, click, drag,
/// type, press keys, scroll, open and activate apps. Elements of the last tree are targeted by
/// index (a real click inside the part that shows); anything else by screen point. The AX API
/// also names the element under a click (elementAt), so the result can confirm the target.
///
/// Input goes in the background by default: mouse and key events are posted to the target app's
/// process through SkyLight (SkyLight.swift), its window is told it is key without being raised,
/// and the user's pointer, front app and keyboard stay theirs; Minerva's ghost pointer
/// (GhostCursor.swift) shows where it acts. `visible: true` is the old way, a hand on the real
/// mouse: the app comes to the front and the real pointer glides there. Drags, clicks with
/// modifiers and right/middle clicks on web pages are always visible (they do not work in the
/// background), and so is everything when SkyLight's calls are missing.
///
/// All coordinates are global screen points with the origin at the top-left of the main display
/// (the space used by CGEvent, CGWindowList and the AX API).
///
/// Method channel `minerva/computer`:
///   permissions / requestPermissions        -> {accessibility, screen}
///   apps                                    -> [{name, pid, bundleId, active}]
///   windows                                 -> [{id, pid, app, title, x, y, w, h}]
///   screenshot {windowId?, region?}         -> {jpeg, width, height, originX, originY, scale}
///                                              (region: [x, y, w, h], a zoom into that part)
///   tree {pid?, maxNodes, region?}          -> {text, count, app, pid}  (region: [x, y, w, h])
///   elementAt {x, y, windowId?}             -> {line, app, pid}  (nil when nothing is there)
///   click {index? | x, y, windowId?, button, count, modifiers?, visible?} -> String
///                                              (button: left, right, middle; count 1-3)
///   move {index? | x, y, windowId?, visible?} -> String
///   drag {x, y, toX, toY, modifiers?}       -> String  (always visible)
///   type {text, index?, visible?}           -> String
///   key {combo, repeat?, visible?}          -> String
///   scroll {dx, dy, x?, y?, windowId?, modifiers?, visible?} -> String
///   open {target, visible?}                 -> String
///   activate {pid, visible?}                -> String
///   startActivityMonitor                    -> {seq, idleMs, kinds, monitoring, mode}
///   stopActivityMonitor                     -> nil
///   userActivity {sinceSeq?}                -> {seq, idleMs, kinds, monitoring, mode}
///
/// modifiers is a combo of modifier keys such as "cmd" or "cmd+shift", held during the action.
/// windowId is the window a point belongs to (the last screenshot's, when it was of a window):
/// in the background the events go to it even when other windows cover the point.
final class ComputerControl: NSObject {
  private let channel: FlutterMethodChannel?
  /// AX and event work runs here, off the main thread; it also guards [cache].
  private let queue = DispatchQueue(label: "minerva.computer")
  /// Elements of the last `tree`, by the index printed next to them.
  private var cache: [Int: AXUIElement] = [:]
  /// The app the worker works in: the last one it read, clicked, opened or activated. Keys,
  /// scrolls without a point and ui_tree without a pid go to it while it runs.
  private var workApp: pid_t?
  /// Tracks real human input so computer-use workers yield immediately and resume after idle.
  let activityMonitor = UserActivityMonitor()

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "minerva/computer", binaryMessenger: messenger)
    super.init()
    channel?.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result)
    }
  }

  /// For standalone use (verification scripts) without Flutter.
  override init() {
    channel = nil
    super.init()
  }

  deinit {
    activityMonitor.stop(force: true)
  }

  // MARK: - Dispatch

  private func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    let reply: (Any?) -> Void = { value in DispatchQueue.main.async { result(value) } }
    if call.method == "screenshot" {
      var region: CGRect?
      if let r = args["region"] as? [NSNumber], r.count == 4 {
        region = CGRect(x: r[0].doubleValue, y: r[1].doubleValue, width: r[2].doubleValue, height: r[3].doubleValue)
      }
      screenshot(windowId: (args["windowId"] as? NSNumber)?.uint32Value, region: region) { reply($0) }
      return
    }
    if call.method == "startActivityMonitor" || call.method == "stopActivityMonitor"
      || call.method == "userActivity"
    {
      DispatchQueue.global(qos: .userInitiated).async { [weak self] in
        guard let self = self else {
          reply(nil)
          return
        }
        switch call.method {
        case "startActivityMonitor":
          reply(self.activityMonitor.start())
        case "stopActivityMonitor":
          self.activityMonitor.stop()
          reply(nil)
        default:
          let since = (args["sinceSeq"] as? NSNumber)?.uint64Value
          reply(self.activityMonitor.snapshot(sinceSeq: since))
        }
      }
      return
    }
    queue.async { [weak self] in
      guard let self = self else { return }
      do {
        reply(try self.run(call.method, args))
      } catch let e as ComputerError {
        reply(FlutterError(code: e.code, message: e.message, details: nil))
      } catch {
        reply(FlutterError(code: "failed", message: "\(error)", details: nil))
      }
    }
  }

  /// Runs a synchronous method on the caller's thread. Throws [ComputerError].
  func run(_ method: String, _ args: [String: Any]) throws -> Any? {
    func num(_ k: String) -> Double? { (args[k] as? NSNumber)?.doubleValue }
    func int(_ k: String) -> Int? { (args[k] as? NSNumber)?.intValue }
    func str(_ k: String) -> String? { args[k] as? String }
    let visible = args["visible"] as? Bool ?? false
    let windowId = (args["windowId"] as? NSNumber)?.uint32Value
    let baselineSeq = (args["baselineSeq"] as? NSNumber)?.uint64Value
    switch method {
    case "startActivityMonitor":
      return activityMonitor.start()
    case "stopActivityMonitor":
      activityMonitor.stop()
      return nil
    case "userActivity":
      return activityMonitor.snapshot(sinceSeq: (args["sinceSeq"] as? NSNumber)?.uint64Value)
    case "permissions":
      return permissions()
    case "requestPermissions":
      return requestPermissions()
    case "apps":
      return apps()
    case "windows":
      return windows()
    case "tree":
      var region: CGRect?
      if let r = args["region"] as? [NSNumber], r.count == 4 {
        region = CGRect(x: r[0].doubleValue, y: r[1].doubleValue, width: r[2].doubleValue, height: r[3].doubleValue)
      }
      return try tree(pid: int("pid").map { pid_t($0) }, maxNodes: int("maxNodes") ?? 200, region: region)
    case "elementAt":
      guard let x = num("x"), let y = num("y") else { throw ComputerError.badArgs("x and y are required") }
      return try elementAt(CGPoint(x: x, y: y), windowId: windowId)
    case "click":
      let button: CGMouseButton = str("button") == "right" ? .right : str("button") == "middle" ? .center : .left
      let count = max(1, min(3, int("count") ?? 1))
      let flags = try modifiers(str("modifiers"))
      if let index = int("index") {
        return try click(
          index: index, button: button, count: count, flags: flags, visible: visible, baselineSeq: baselineSeq)
      }
      guard let x = num("x"), let y = num("y") else { throw ComputerError.badArgs("index or x,y is required") }
      return try click(
        at: CGPoint(x: x, y: y), windowId: windowId, button: button, count: count, flags: flags, visible: visible,
        baselineSeq: baselineSeq)
    case "move":
      if let index = int("index") { return try move(index: index, visible: visible, baselineSeq: baselineSeq) }
      guard let x = num("x"), let y = num("y") else { throw ComputerError.badArgs("index or x,y is required") }
      return try move(to: CGPoint(x: x, y: y), windowId: windowId, visible: visible, baselineSeq: baselineSeq)
    case "drag":
      guard let x = num("x"), let y = num("y"), let toX = num("toX"), let toY = num("toY") else {
        throw ComputerError.badArgs("x, y, toX and toY are required")
      }
      return try drag(
        from: CGPoint(x: x, y: y), to: CGPoint(x: toX, y: toY), flags: try modifiers(str("modifiers")),
        baselineSeq: baselineSeq)
    case "type":
      guard let text = str("text") else { throw ComputerError.badArgs("text is required") }
      return try type(text, index: int("index"), visible: visible, baselineSeq: baselineSeq)
    case "key":
      guard let combo = str("combo") else { throw ComputerError.badArgs("combo is required") }
      return try key(
        combo, repeat: max(1, min(50, int("repeat") ?? 1)), visible: visible, baselineSeq: baselineSeq)
    case "scroll":
      var at: CGPoint?
      if let x = num("x"), let y = num("y") { at = CGPoint(x: x, y: y) }
      return try scroll(
        dx: int("dx") ?? 0, dy: int("dy") ?? 0, at: at, windowId: windowId, flags: try modifiers(str("modifiers")),
        visible: visible, baselineSeq: baselineSeq)
    case "open":
      guard let target = str("target"), !target.isEmpty else { throw ComputerError.badArgs("target is required") }
      return try open(target, visible: visible, baselineSeq: baselineSeq)
    case "activate":
      guard let pid = int("pid") else { throw ComputerError.badArgs("pid is required") }
      return try activate(pid_t(pid), visible: visible, baselineSeq: baselineSeq)
    default:
      throw ComputerError(code: "not_implemented", message: "unknown method \(method)")
    }
  }

  // MARK: - Permissions

  func permissions() -> [String: Bool] {
    ["accessibility": AXIsProcessTrusted(), "screen": CGPreflightScreenCaptureAccess()]
  }

  func requestPermissions() -> [String: Bool] {
    let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
    let ax = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    var screen = CGPreflightScreenCaptureAccess()
    if !screen { screen = CGRequestScreenCaptureAccess() }
    return ["accessibility": ax, "screen": screen]
  }

  private func requireAccessibility() throws {
    if !AXIsProcessTrusted() { throw ComputerError.noAccessibility }
  }

  // MARK: - Apps and windows

  private static let ownPid = ProcessInfo.processInfo.processIdentifier

  func apps() -> [[String: Any]] {
    NSWorkspace.shared.runningApplications
      .filter { $0.activationPolicy == .regular && $0.processIdentifier != Self.ownPid }
      .map {
        [
          "name": $0.localizedName ?? "",
          "pid": Int($0.processIdentifier),
          "bundleId": $0.bundleIdentifier ?? "",
          "active": $0.isActive,
        ]
      }
  }

  /// On-screen windows of regular apps, front to back.
  func windows() -> [[String: Any]] {
    let regular = Dictionary(
      NSWorkspace.shared.runningApplications
        .filter { $0.activationPolicy == .regular && $0.processIdentifier != Self.ownPid }
        .map { ($0.processIdentifier, $0.localizedName ?? "") },
      uniquingKeysWith: { a, _ in a })
    guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
      as? [[String: Any]]
    else { return [] }
    var out: [[String: Any]] = []
    for w in info {
      guard let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, let app = regular[pid],
        (w[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
        let id = (w[kCGWindowNumber as String] as? NSNumber)?.intValue,
        let bounds = w[kCGWindowBounds as String] as? NSDictionary,
        let rect = CGRect(dictionaryRepresentation: bounds),
        rect.width >= 80, rect.height >= 50
      else { continue }
      if let alpha = (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue, alpha < 0.05 { continue }
      out.append([
        "id": id, "pid": Int(pid), "app": app, "title": w[kCGWindowName as String] as? String ?? "",
        "x": Int(rect.minX), "y": Int(rect.minY), "w": Int(rect.width), "h": Int(rect.height),
      ])
    }
    return out
  }

  /// The app to act on: the worker's [workApp] while it runs, else the one the user is working
  /// in: the frontmost, or, when Minerva itself is in front, the owner of the topmost window of
  /// another regular app.
  private func targetPid() -> pid_t? {
    if let t = workApp, let app = NSRunningApplication(processIdentifier: t), !app.isTerminated { return t }
    if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != Self.ownPid {
      return front.processIdentifier
    }
    return (windows().first?["pid"] as? Int).map { pid_t($0) }
  }

  private func appName(_ pid: pid_t) -> String {
    NSRunningApplication(processIdentifier: pid)?.localizedName ?? "pid \(pid)"
  }

  // MARK: - Screenshot

  func screenshot(windowId: UInt32?, region: CGRect? = nil, done: @escaping (Any?) -> Void) {
    guard CGPreflightScreenCaptureAccess() else {
      let e = ComputerError.noScreen
      done(FlutterError(code: e.code, message: e.message, details: nil))
      return
    }
    guard #available(macOS 14.0, *) else {
      done(FlutterError(code: "unsupported", message: "Screenshots need macOS 14 or later", details: nil))
      return
    }
    Task {
      do {
        done(try await Self.capture(windowId: windowId, region: region))
      } catch let e as ComputerError {
        done(FlutterError(code: e.code, message: e.message, details: nil))
      } catch {
        done(FlutterError(code: "screenshot", message: "\(error.localizedDescription)", details: nil))
      }
    }
  }

  /// Longest side of the returned image, in pixels. The model pays for pixels (about w×h/750
  /// tokens a screenshot), and every screenshot stays in the conversation until it is compacted:
  /// 1024 still reads UI text (a 1512-point MacBook display at 0.68 px a point) for ~900 tokens,
  /// where 1280 took ~1,400.
  static let maxImageSide: CGFloat = 1024

  /// JPEG quality of the screenshots: a third of the PNG's bytes, text still crisp.
  static let jpegQuality: CGFloat = 0.8

  /// Most image pixels a zoom spends on a screen point: a small region is enlarged until its text
  /// reads easily, but not beyond this (more pixels would only cost tokens).
  static let maxZoomPixelsPerPoint: CGFloat = 4

  /// The main display, or one window, as a JPEG of at most [maxImageSide] a side. With [region]
  /// (global screen points), only that part of it, enlarged to fit [maxImageSide] (a zoom: up to
  /// [maxZoomPixelsPerPoint], so small text shows at the screen's full detail or more).
  @available(macOS 14.0, *)
  static func capture(windowId: UInt32?, region: CGRect? = nil) async throws -> [String: Any] {
    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    let filter: SCContentFilter
    let frame: CGRect
    if let windowId = windowId {
      guard let window = content.windows.first(where: { $0.windowID == windowId }) else {
        throw ComputerError(code: "not_found", message: "No on-screen window with id \(windowId)")
      }
      filter = SCContentFilter(desktopIndependentWindow: window)
      frame = window.frame
    } else {
      let mainId = CGMainDisplayID()
      guard let display = content.displays.first(where: { $0.displayID == mainId }) ?? content.displays.first else {
        throw ComputerError(code: "not_found", message: "No display to capture")
      }
      // Without Minerva's own windows (the orb), so the model sees only the Mac.
      let own = content.windows.filter { $0.owningApplication?.processID == ownPid }
      filter = SCContentFilter(display: display, excludingWindows: own)
      frame = CGDisplayBounds(display.displayID)
    }
    let config = SCStreamConfiguration()
    var area = frame
    var scale: CGFloat  // screen points per image pixel
    if let region = region {
      area = region.intersection(frame)
      guard !area.isNull, area.width >= 1, area.height >= 1 else {
        throw ComputerError(code: "bad_args", message: "The region is outside the captured area")
      }
      // sourceRect is in points of the captured display or window.
      config.sourceRect = area.offsetBy(dx: -frame.minX, dy: -frame.minY)
      scale = max(max(area.width, area.height) / maxImageSide, 1 / maxZoomPixelsPerPoint)
    } else {
      let longest = max(frame.width, frame.height)
      guard longest > 0 else { throw ComputerError(code: "not_found", message: "Empty capture area") }
      scale = longest / min(maxImageSide, (longest * CGFloat(filter.pointPixelScale)).rounded(.down))
    }
    config.width = max(1, Int((area.width / scale).rounded()))
    config.height = max(1, Int((area.height / scale).rounded()))
    config.showsCursor = false
    let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    guard let jpeg = NSBitmapImageRep(cgImage: image).representation(
      using: .jpeg, properties: [.compressionFactor: jpegQuality])
    else {
      throw ComputerError(code: "screenshot", message: "JPEG encoding failed")
    }
    // The image may come back at a slightly different size; derive the scale from what we got.
    let realScale = area.width / CGFloat(image.width)
    return [
      "jpeg": FlutterStandardTypedData(bytes: jpeg),
      "width": image.width, "height": image.height,
      "originX": Double(area.minX), "originY": Double(area.minY),
      "scale": Double(realScale),
    ]
  }

  // MARK: - The element under a point (to describe what a click hit)

  private static let interactiveRoles: Set<String> = [
    "AXButton", "AXLink", "AXTextField", "AXTextArea", "AXSearchField", "AXCheckBox", "AXRadioButton",
    "AXPopUpButton", "AXMenuButton", "AXComboBox", "AXSlider", "AXMenuItem", "AXDisclosureTriangle",
    "AXIncrementor", "AXColorWell", "AXTab", "AXSwitch", "AXSegmentedControl", "AXDateField",
  ]
  /// Roles pressed with AXPress when a real click cannot reach them (covered or out of sight).
  private static let pressableRoles: Set<String> = [
    "AXButton", "AXLink", "AXCheckBox", "AXRadioButton", "AXMenuItem", "AXPopUpButton", "AXMenuButton",
    "AXDisclosureTriangle", "AXTab", "AXSwitch",
  ]
  /// Subtrees that are noise for the model.
  private static let skippedRoles: Set<String> = ["AXScrollBar", "AXGrowArea", "AXValueIndicator", "AXSplitter"]
  /// Roles that only hold others: not printed when nothing inside them is.
  private static let containerRoles: Set<String> = [
    "AXGroup", "AXScrollArea", "AXSplitGroup", "AXLayoutArea", "AXLayoutItem", "AXToolbar", "AXList", "AXOutline",
    "AXTable", "AXRow", "AXColumn", "AXCell", "AXTabGroup", "AXWebArea", "AXBrowser", "AXUnknown", "",
  ]
  /// Roles whose frame is a viewport: what lies outside it is scrolled away.
  private static let viewportRoles: Set<String> = ["AXScrollArea", "AXWebArea"]
  /// Short role names (others lose their "AX" and are lowercased).
  private static let roleNames: [String: String] = [
    "AXTextField": "field", "AXTextArea": "textarea", "AXSearchField": "search", "AXPopUpButton": "popup",
    "AXMenuButton": "menubutton", "AXCheckBox": "checkbox", "AXRadioButton": "radio", "AXDisclosureTriangle": "disclosure",
    "AXIncrementor": "stepper", "AXColorWell": "color", "AXSegmentedControl": "segmented", "AXDateField": "date",
    "AXProgressIndicator": "progress", "AXScrollArea": "scroll", "AXTabGroup": "tabs", "AXStaticText": "text",
  ]
  /// Roles whose value 0/1/2 is a state, printed as a word.
  private static let toggleRoles: Set<String> = ["AXCheckBox", "AXRadioButton", "AXSwitch", "AXMenuItem"]
  private static let valueRoles: Set<String> = [
    "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXCheckBox", "AXRadioButton", "AXSlider",
    "AXPopUpButton", "AXIncrementor", "AXSwitch", "AXDateField", "AXStaticText",
  ]

  private struct Node {
    var role = ""
    var title = ""
    var desc = ""
    var value = ""
    var placeholder = ""
    var help = ""
    var subrole = ""
    var frame = CGRect.null
    var enabled = true
    var children: [AXUIElement] = []
  }

  private static let nodeAttributes = [
    kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute,
    kAXPlaceholderValueAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXEnabledAttribute,
    kAXHelpAttribute, kAXSubroleAttribute,
  ] as CFArray
  private static let nodeAttributesWithChildren = [
    kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute,
    kAXPlaceholderValueAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXEnabledAttribute,
    kAXHelpAttribute, kAXSubroleAttribute, kAXChildrenAttribute,
  ] as CFArray

  private func read(_ el: AXUIElement, children: Bool = false) -> Node {
    var n = Node()
    var raw: CFArray?
    let attributes = children ? Self.nodeAttributesWithChildren : Self.nodeAttributes
    guard AXUIElementCopyMultipleAttributeValues(el, attributes, AXCopyMultipleAttributeOptions(rawValue: 0), &raw)
      == .success, let values = raw as? [AnyObject], values.count == (children ? 11 : 10)
    else { return n }
    n.role = Self.string(values[0])
    n.title = Self.string(values[1])
    n.desc = Self.string(values[2])
    n.value = Self.string(values[3])
    n.placeholder = Self.string(values[4])
    if let p = Self.point(values[5]), let s = Self.size(values[6]) {
      n.frame = CGRect(origin: p, size: s)
    }
    if let e = values[7] as? NSNumber, CFGetTypeID(e) == CFBooleanGetTypeID() { n.enabled = e.boolValue }
    n.help = Self.string(values[8])
    n.subrole = Self.string(values[9])
    if children, CFGetTypeID(values[10]) == CFArrayGetTypeID() {
      // Force-cast: the array holds AXUIElements (a CF type, so `as?` cannot check it).
      n.children = (values[10] as! [AnyObject]).filter { CFGetTypeID($0) == AXUIElementGetTypeID() }
        .map { $0 as! AXUIElement }
    }
    return n
  }

  private static func string(_ v: AnyObject?) -> String {
    guard let v = v else { return "" }
    if CFGetTypeID(v) == AXValueGetTypeID() { return "" }  // errors and geometry
    if let s = v as? String { return s }
    if let a = v as? NSAttributedString { return a.string }
    if let n = v as? NSNumber { return n.stringValue }
    return ""
  }

  private static func point(_ v: AnyObject?) -> CGPoint? {
    guard let v = v, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
    var out = CGPoint.zero
    return AXValueGetValue(v as! AXValue, .cgPoint, &out) ? out : nil
  }

  private static func size(_ v: AnyObject?) -> CGSize? {
    guard let v = v, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
    var out = CGSize.zero
    return AXValueGetValue(v as! AXValue, .cgSize, &out) ? out : nil
  }

  private static func clip(_ s: String, _ n: Int = 50) -> String {
    let flat = s.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\"", with: "'")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return flat.count > n ? String(flat.prefix(n - 1)) + "…" : flat
  }

  private static func label(_ n: Node) -> String {
    // The tooltip only names otherwise unlabeled controls (icon buttons): elsewhere it is long prose.
    let help = interactiveRoles.contains(n.role) ? n.help : ""
    for s in [n.title, n.desc, n.role == "AXStaticText" ? n.value : "", n.placeholder, subroleNames[n.subrole] ?? "", help] {
      // Chrome's bookmarks bar: "Unnamed bookmark for https://x.com/home" -> "x.com/home".
      let c = clip(s.hasPrefix("Unnamed bookmark for ") ? bareURL(String(s.dropFirst(21))) : s)
      if !c.isEmpty { return c }
    }
    return ""
  }

  /// Labels for unlabeled window buttons.
  private static let subroleNames = [
    "AXCloseButton": "close window", "AXMinimizeButton": "minimize window", "AXFullScreenButton": "full screen",
    "AXZoomButton": "zoom window",
  ]

  private static func bareURL(_ s: String) -> String {
    var u = Substring(s)
    for p in ["https://", "http://", "www."] where u.hasPrefix(p) { u = u.dropFirst(p.count) }
    return String(u)
  }

  private static func roleName(_ role: String) -> String {
    if let short = roleNames[role] { return short }
    if role.isEmpty { return "unknown" }
    return role.hasPrefix("AX") ? String(role.dropFirst(2)).lowercased() : role
  }

  /// One line: `button "Send"`, `field "To" = "ana@x.com"`, `checkbox "Remember" checked`, or just
  /// `"Some text"` for a static text.
  private static func describe(_ n: Node) -> String {
    let l = label(n)
    var line = n.role == "AXStaticText" && !l.isEmpty ? "\"\(l)\"" : roleName(n.role)
    if n.role != "AXStaticText", !l.isEmpty { line += " \"\(l)\"" }
    let v = clip(n.value)
    if toggleRoles.contains(n.role), ["0", "1", "2"].contains(v) {
      if v != "0" { line += v == "1" ? (n.role == "AXRadioButton" ? " selected" : " checked") : " mixed" }
    } else if valueRoles.contains(n.role), n.role != "AXStaticText", !v.isEmpty, v != l {
      line += " = \"\(v)\""
    }
    if !n.enabled { line += " disabled" }
    return line
  }

  /// The accessibility tree of [pid]'s focused window as compact lines, `[n]` before each element
  /// that click/type take by index. Only what can be seen is listed: elements outside the window,
  /// scrolled out of their scroll area or web page, outside [region] (screen points), or smaller
  /// than 2 points are left out, and containers (groups, lists, toolbars…) only when something
  /// inside them is listed.
  func tree(pid: pid_t?, maxNodes: Int, region: CGRect? = nil) throws -> [String: Any] {
    try requireAccessibility()
    guard let pid = pid ?? targetPid() else { throw ComputerError(code: "not_found", message: "No app in front") }
    if pid != Self.ownPid { workApp = pid }
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 2)
    // Chromium and Electron only build their web accessibility tree when asked to.
    AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)

    var root: AXUIElement?
    for attr in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
      var v: CFTypeRef?
      if AXUIElementCopyAttributeValue(app, attr as CFString, &v) == .success, let v = v,
        CFGetTypeID(v) == AXUIElementGetTypeID()
      {
        root = (v as! AXUIElement)
        break
      }
    }
    if root == nil {
      var v: CFTypeRef?
      if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &v) == .success,
        let list = v as? [AnyObject], let first = list.first
      {
        root = (first as! AXUIElement)
      }
    }
    let name = appName(pid)
    guard let window = root else {
      cache = [:]
      return ["text": "\(name): no window", "count": 0, "app": name, "pid": Int(pid)]
    }

    let top = read(window, children: true)
    var view = Self.hasArea(top.frame) ? top.frame : CGRect.infinite
    if let region = region { view = view.intersection(region) }
    // The window's number: `screen window_id` sees it even when other windows cover it.
    let number = SkyLight.windowNumber(window).map { " (window \($0))" } ?? ""
    var lines = ["\(name) window \"\(Self.clip(top.title))\"\(number)" + (region == nil ? "" : ", region only")]
    var elements: [Int: AXUIElement] = [:]
    var count = 0
    var visited = 0
    let maxVisited = max(maxNodes * 20, 2000)
    var truncated = false

    /// [parentText] is the full title/description of the nearest printed ancestor: static texts it
    /// already contains (button captions, row summaries) are not printed again, nor groups that
    /// only repeat it. [clip] is the part of the screen that shows inside the ancestors' viewports.
    func walk(_ el: AXUIElement, _ node: Node, depth: Int, parentText: String, clip: CGRect) {
      for child in node.children {
        if count >= maxNodes || visited >= maxVisited {
          truncated = true
          return
        }
        visited += 1
        let n = read(child, children: true)
        if Self.skippedRoles.contains(n.role) { continue }
        var inner = clip
        if !n.frame.isNull {
          if n.frame.width < 2 || n.frame.height < 2 {
            // Collapsed (or a hairline): only its children may still show.
            if n.children.isEmpty { continue }
          } else {
            // Off-window, scrolled away or outside the region: skip the whole subtree.
            let seen = n.frame.intersection(clip)
            if seen.isNull || seen.width < 1 || seen.height < 1 { continue }
            if Self.viewportRoles.contains(n.role) { inner = seen }
          }
        }
        let l = Self.label(n)
        let text = n.value.trimmingCharacters(in: .whitespacesAndNewlines)
        let duplicate = !parentText.isEmpty
          && (n.role == "AXStaticText"
            ? (text.isEmpty ? l.isEmpty || parentText.contains(l) : parentText.contains(text))
            : n.role == "AXGroup" && !l.isEmpty && parentText.contains(n.title + n.desc))
        let show = !duplicate && !(n.role == "AXImage" && l.isEmpty)
          && (!l.isEmpty || Self.interactiveRoles.contains(n.role) || !Self.clip(n.value).isEmpty && Self.valueRoles.contains(n.role))
        if show {
          count += 1
          elements[count] = child
          lines.append(String(repeating: " ", count: depth) + "[\(count)] " + Self.describe(n))
          let before = count
          walk(child, n, depth: depth + 1, parentText: n.title + " " + n.desc, clip: inner)
          // A container with nothing listed inside says nothing the model can use.
          if count == before, Self.containerRoles.contains(n.role) {
            lines.removeLast()
            elements[count] = nil
            count -= 1
          }
        } else {
          walk(child, n, depth: depth, parentText: parentText, clip: inner)
        }
      }
    }
    walk(window, top, depth: 0, parentText: top.title, clip: view)
    if truncated {
      lines.append("… stopped at \(count) elements, more not listed: pass region (part of the last screen) to read one part")
    }
    cache = elements
    return ["text": lines.joined(separator: "\n"), "count": count, "app": name, "pid": Int(pid)]
  }

  func elementAt(_ p: CGPoint, windowId: CGWindowID? = nil) throws -> [String: Any]? {
    try requireAccessibility()
    // A window's own element there, even when another window covers the point.
    let owner = windowId.flatMap { Self.window($0) }?.pid
    guard let found = owner.flatMap({ element(at: p, in: $0) }) ?? element(at: p) else { return nil }
    let (hit, pid) = found
    return ["line": Self.describe(read(hit)), "app": appName(pid), "pid": Int(pid)]
  }

  /// The element of another app at [p], and its app.
  private func element(at p: CGPoint) -> (AXUIElement, pid_t)? {
    var el: AXUIElement?
    guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(p.x), Float(p.y), &el) == .success,
      var hit = el
    else { return nil }
    var pid: pid_t = 0
    AXUIElementGetPid(hit, &pid)
    if pid == Self.ownPid {
      // Minerva's own orb is on top there: ask the app whose window is below it.
      guard let below = Self.otherWindowOwner(at: p) else { return nil }
      el = nil
      guard AXUIElementCopyElementAtPosition(AXUIElementCreateApplication(below), Float(p.x), Float(p.y), &el)
        == .success, let other = el
      else { return nil }
      hit = other
      AXUIElementGetPid(hit, &pid)
      if pid == Self.ownPid { return nil }
    }
    return (hit, pid)
  }

  /// The element of [pid] at [p], whatever other app's window covers it there.
  private func element(at p: CGPoint, in pid: pid_t) -> (AXUIElement, pid_t)? {
    var el: AXUIElement?
    guard AXUIElementCopyElementAtPosition(AXUIElementCreateApplication(pid), Float(p.x), Float(p.y), &el) == .success,
      let hit = el
    else { return nil }
    return (hit, pid)
  }

  /// The owner of the topmost on-screen window at [p] that is not Minerva's.
  private static func otherWindowOwner(at p: CGPoint) -> pid_t? {
    guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
      as? [[String: Any]]
    else { return nil }
    for w in info {
      guard let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, pid != ownPid,
        let bounds = w[kCGWindowBounds as String] as? NSDictionary,
        let rect = CGRect(dictionaryRepresentation: bounds), rect.contains(p)
      else { continue }
      if let alpha = (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue, alpha < 0.05 { continue }
      return pid
    }
    return nil
  }

  private func cached(_ index: Int) throws -> AXUIElement {
    guard let el = cache[index] else {
      throw ComputerError(code: "bad_index", message: "Unknown element [\(index)]: call ui_tree again")
    }
    return el
  }

  /// Where a click on [el] lands: a few points off the middle of the part of it that shows (its
  /// frame cut to the scroll areas, web areas and window around it; nil when it is out of sight
  /// even after AXScrollToVisible), whether it sits in a web page, and its ancestors, nearest
  /// first. With [raise] (visible input), its window is raised when another window of the app is
  /// in front of it.
  private func aim(_ el: AXUIElement, raise: Bool = true) throws
    -> (point: CGPoint?, web: Bool, ancestors: [AXUIElement])
  {
    var frame = read(el).frame
    guard Self.hasArea(frame) else {
      throw ComputerError(code: "gone", message: "The element is no longer on screen: call ui_tree again")
    }
    var ancestors: [(AXUIElement, Node)] = []
    var current = el
    while ancestors.count < 100 {
      var v: CFTypeRef?
      guard AXUIElementCopyAttributeValue(current, kAXParentAttribute as CFString, &v) == .success, let v = v,
        CFGetTypeID(v) == AXUIElementGetTypeID()
      else { break }
      current = v as! AXUIElement
      let n = read(current)
      if n.role == "AXApplication" { break }
      ancestors.append((current, n))
      if n.role == "AXWindow" {
        var main: CFTypeRef?
        if raise, AXUIElementCopyAttributeValue(current, kAXMainAttribute as CFString, &main) == .success,
          (main as? Bool) == false
        {
          AXUIElementPerformAction(current, kAXRaiseAction as CFString)
          usleep(150_000)
        }
        break
      }
    }
    let web = ancestors.contains { $0.1.role == "AXWebArea" }
    func shown() -> CGRect {
      var r = frame
      for (_, n) in ancestors where Self.viewportRoles.contains(n.role) || n.role == "AXWindow" {
        if Self.hasArea(n.frame) { r = r.intersection(n.frame) }
      }
      return r.isNull || r.width < 1 || r.height < 1 ? .null : r
    }
    var seen = shown()
    if seen.isNull, AXUIElementPerformAction(el, "AXScrollToVisible" as CFString) == .success {
      usleep(250_000)
      frame = read(el).frame
      // The viewports stay where they are; only the element moved.
      seen = Self.hasArea(frame) ? shown() : .null
    }
    let point = seen.isNull ? nil : Self.landing(near: CGPoint(x: seen.midX, y: seen.midY), in: seen)
    return (point, web, ancestors.map { $0.0 })
  }

  /// What a click at [p] would hit instead of [el] (nil when it reaches [el], something inside it,
  /// or one of its [ancestors], or when the AX API cannot tell). With [pid] (background input,
  /// which goes to that app's window whatever covers it on screen), only that app's own
  /// elements count.
  private func covering(_ el: AXUIElement, at p: CGPoint, ancestors: [AXUIElement], in pid: pid_t? = nil)
    -> AXUIElement?
  {
    guard let hit = (pid.map { element(at: p, in: $0) } ?? element(at: p))?.0 else { return nil }
    if ancestors.contains(where: { CFEqual($0, hit) }) { return nil }
    var current = hit
    for _ in 0..<100 {
      if CFEqual(current, el) { return nil }
      var v: CFTypeRef?
      guard AXUIElementCopyAttributeValue(current, kAXParentAttribute as CFString, &v) == .success, let v = v,
        CFGetTypeID(v) == AXUIElementGetTypeID()
      else { break }
      current = v as! AXUIElement
    }
    return hit
  }

  /// [aim]'s point, or an error when the element is out of sight.
  private func target(_ el: AXUIElement, _ index: Int) throws -> CGPoint {
    guard let p = try aim(el).point else { throw Self.outOfSight(index) }
    return p
  }

  private static func outOfSight(_ index: Int) -> ComputerError {
    ComputerError(code: "hidden", message: "[\(index)] is out of sight: scroll to it, then call ui_tree again")
  }

  private static func hasArea(_ r: CGRect) -> Bool { !r.isNull && r.width > 0 && r.height > 0 }

  // MARK: - Background input (design §3.5 "Background input")

  /// An app window that background input goes to: its owner, WindowServer number and frame
  /// (screen points, top-left origin).
  struct Win {
    let pid: pid_t
    let id: CGWindowID
    let frame: CGRect
  }

  private static func win(_ w: [String: Any]) -> Win? {
    guard let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
      let id = (w[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
      let bounds = w[kCGWindowBounds as String] as? NSDictionary,
      let frame = CGRect(dictionaryRepresentation: bounds)
    else { return nil }
    return Win(pid: pid, id: id, frame: frame)
  }

  /// Window [id], when it still exists and is not Minerva's.
  static func window(_ id: CGWindowID) -> Win? {
    guard let info = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]],
      let w = info.first.flatMap(win), w.pid != ownPid
    else { return nil }
    return w
  }

  /// The topmost window at [p] that is not Minerva's, when it is an app's normal window (not the
  /// Dock, the menu bar, a menu or a popup: those are left to visible input).
  private static func window(at p: CGPoint) -> Win? {
    guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
      as? [[String: Any]]
    else { return nil }
    for w in info {
      guard let found = win(w), found.pid != ownPid, found.frame.contains(p) else { continue }
      if let alpha = (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue, alpha < 0.05 { continue }
      return (w[kCGWindowLayer as String] as? NSNumber)?.intValue == 0 ? found : nil
    }
    return nil
  }

  /// The frontmost normal window of [pid].
  private static func frontWindow(of pid: pid_t) -> Win? {
    guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
      as? [[String: Any]]
    else { return nil }
    for w in info where (w[kCGWindowLayer as String] as? NSNumber)?.intValue == 0 {
      if let found = win(w), found.pid == pid, found.frame.width >= 50, found.frame.height >= 50 { return found }
    }
    return nil
  }

  /// The window an element of the last tree is in (its AXWindow ancestor), else its app's
  /// focused window, else its frontmost one.
  private func window(of el: AXUIElement?, ancestors: [AXUIElement] = [], pid: pid_t) -> Win? {
    var candidates = ancestors.filter { read($0).role == "AXWindow" }
    if let el = el, ancestors.isEmpty {
      var current = el
      for _ in 0..<100 {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(current, kAXParentAttribute as CFString, &v) == .success, let v = v,
          CFGetTypeID(v) == AXUIElementGetTypeID()
        else { break }
        current = v as! AXUIElement
        if read(current).role == "AXWindow" {
          candidates.append(current)
          break
        }
      }
    }
    var focused: CFTypeRef?
    if AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute as CFString, &focused)
      == .success, let f = focused, CFGetTypeID(f) == AXUIElementGetTypeID()
    {
      candidates.append(f as! AXUIElement)
    }
    for c in candidates {
      if let id = SkyLight.windowNumber(c), let w = Self.window(id), w.pid == pid { return w }
    }
    return Self.frontWindow(of: pid)
  }

  /// Whether input can go in the background at all (SkyLight's calls are there).
  private static var background: Bool { SkyLight.canPost }

  /// What the user has before a background action: their front app, the app WindowServer sends
  /// the keyboard to, and its front window.
  private struct UserFocus {
    let front: pid_t?
    let key: pid_t?
    let window: CGWindowID?
  }

  /// The front app's pid, as WindowServer has it.
  private static func frontPid() -> pid_t? {
    SkyLight.frontPid() ?? NSWorkspace.shared.frontmostApplication?.processIdentifier
  }

  private func userFocus() -> UserFocus {
    let front = Self.frontPid()
    let key = SkyLight.keyFocusPid() ?? front
    return UserFocus(front: front, key: key, window: key.flatMap { Self.frontWindow(of: $0)?.id })
  }

  /// Runs [body] against window [w] in the background: its app is told the window is key
  /// without raising it (only when the user is in another app), and afterwards the user gets
  /// back whatever moved: their front app if the target activated itself, the keyboard if it
  /// went to the target.
  private func checkNotInterrupted(since baseline: UInt64?) throws {
    if let b = baseline, activityMonitor.hasHumanActivity(since: b) {
      throw ComputerError.userActive
    }
  }

  private func effectiveBaseline(_ baselineSeq: UInt64?) -> UInt64? {
    baselineSeq ?? (activityMonitor.isMonitoring ? activityMonitor.currentSeq() : nil)
  }

  private func inBackground<T>(
    _ w: Win, focus: Bool = true, baseline: UInt64? = nil, _ body: () throws -> T
  ) rethrows -> T {
    let user = userFocus()
    workApp = w.pid
    if focus, user.front != w.pid, SkyLight.canFocus {
      SkyLight.focusWithoutRaise(pid: w.pid, window: w.id)
      // Lets AppKit update its key window before the events arrive (cua-driver: 50 ms).
      usleep(50_000)
    }
    defer { giveBack(user, from: w, baseline: baseline) }
    return try body()
  }

  /// [watch]: how long to keep watching for the target coming to the front by itself (it does
  /// so a moment after the input). Stops immediately if the user started interacting so focus is
  /// never yanked back from them.
  private func giveBack(_ user: UserFocus, from w: Win, watch: TimeInterval = 0.2, baseline: UInt64? = nil) {
    guard user.front != w.pid else { return }
    if let b = baseline, activityMonitor.hasHumanActivity(since: b) { return }
    let until = Date().addingTimeInterval(watch)
    while Date() < until {
      usleep(50_000)
      if let b = baseline, activityMonitor.hasHumanActivity(since: b) { return }
      if Self.frontPid() == w.pid { giveBackFront(user.front) }
    }
    if let b = baseline, activityMonitor.hasHumanActivity(since: b) { return }
    if let key = user.key, let window = user.window, let now = SkyLight.keyFocusPid(), now != key {
      SkyLight.giveFocusBack(pid: w.pid, window: w.id, userPid: key, userWindow: window)
    }
  }

  /// Brings the user's app [pid] back to the front after the worker's app took it.
  private func giveBackFront(_ pid: pid_t?) {
    guard let pid = pid, pid != Self.ownPid, let app = NSRunningApplication(processIdentifier: pid) else { return }
    app.activate(options: [])
    AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid), kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    usleep(100_000)
  }

  /// A mouse event for background input: the point it carries on screen and inside [w], the
  /// target pid (Chromium's filter for synthetic events), the window fields and a real monotonic
  /// timestamp.
  static func mouseEvent(
    _ type: CGEventType, at p: CGPoint, in w: Win, button: CGMouseButton = .left, local: CGPoint? = nil,
    clickState: Int64 = 0, phase: Int64? = nil, source: CGEventSource?
  ) throws -> CGEvent {
    guard let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: button)
    else { throw ComputerError(code: "event", message: "Could not create a mouse event") }
    if let phase = phase { SkyLight.set(e, .mouseNumber, phase) }
    SkyLight.set(e, .clickState, clickState)
    SkyLight.set(e, .buttonNumber, Int64(button.rawValue))
    // NSEventSubtypeTouch, as cua-driver sends.
    SkyLight.set(e, .subtype, 3)
    SkyLight.set(e, .targetPid, Int64(w.pid))
    for f in [SkyLight.Field.windowNumber, .windowUnderPointer, .windowThatCanHandle] { SkyLight.set(e, f, Int64(w.id)) }
    SkyLight.stamp(e)
    SkyLight.setWindowLocation(e, local ?? CGPoint(x: p.x - w.frame.minX, y: p.y - w.frame.minY))
    e.flags = []
    e.setIntegerValueField(.eventSourceUserData, value: syntheticEventTag)
    return e
  }

  /// cua-driver's background click (`click_at_xy_chromium`): a move to the point, a click
  /// off-screen at (-1,-1) that wakes Chromium's user-activation gate without hitting the page,
  /// then the real down/up pairs, all posted to [w]'s app. Right and middle clicks: the move and
  /// one down/up.
  private func backgroundClick(
    at p: CGPoint, in w: Win, button: CGMouseButton, count: Int, baseline: UInt64? = nil
  ) throws {
    let src = CGEventSource(stateID: .hidSystemState)
    func send(_ type: CGEventType, at q: CGPoint, local: CGPoint? = nil, state: Int64, phase: Int64?) throws {
      let e = try Self.mouseEvent(
        type, at: q, in: w, button: button, local: local, clickState: state, phase: phase, source: src)
      SkyLight.post(e, to: w.pid)
    }
    try inBackground(w, baseline: baseline) {
      try checkNotInterrupted(since: baseline)
      try activityMonitor.withOwnMouse {
        GhostCursor.shared.show(at: p, click: true)
        try send(.mouseMoved, at: p, state: 0, phase: 2)
        usleep(15_000)
        try checkNotInterrupted(since: baseline)
        guard button == .left else {
          let (down, up): (CGEventType, CGEventType) =
            button == .right ? (.rightMouseDown, .rightMouseUp) : (.otherMouseDown, .otherMouseUp)
          try send(down, at: p, state: 1, phase: nil)
          usleep(28_000)
          try send(up, at: p, state: 1, phase: nil)
          return
        }
        let off = CGPoint(x: -1, y: -1)
        try send(.leftMouseDown, at: off, local: off, state: 1, phase: 1)
        usleep(1_000)
        try send(.leftMouseUp, at: off, local: off, state: 1, phase: 2)
        usleep(100_000)
        for i in 1...count {
          try checkNotInterrupted(since: baseline)
          try send(.leftMouseDown, at: p, state: Int64(i), phase: 3)
          usleep(1_000)
          try send(.leftMouseUp, at: p, state: Int64(i), phase: 3)
          if i < count { usleep(80_000) }
        }
      }
      // The page handles the click before the focus goes back.
      usleep(60_000)
    }
  }

  /// Whether [el] sits in a web page (Chrome, Safari, Electron).
  private func inWebArea(_ el: AXUIElement) -> Bool {
    var current = el
    for _ in 0..<100 {
      let role = read(current).role
      if role == "AXWebArea" { return true }
      if role == "AXWindow" || role == "AXApplication" { return false }
      var v: CFTypeRef?
      guard AXUIElementCopyAttributeValue(current, kAXParentAttribute as CFString, &v) == .success, let v = v,
        CFGetTypeID(v) == AXUIElementGetTypeID()
      else { return false }
      current = v as! AXUIElement
    }
    return false
  }

  // MARK: - Mouse

  /// Clicks element [index] of the last tree with a click inside the part of it that shows.
  /// Web pages (Chrome, Safari, Electron apps) only run their handlers on real mouse events: AXPress
  /// there often reports success while nothing happens, so there it is always a click.
  ///
  /// In the background the click goes to the element's window wherever it is (covered or not);
  /// a plain left click on a native button, link, checkbox… is an AXPress. [visible]: its app
  /// and window come to the front and the real pointer glides there, as a hand would; only a
  /// native pressable that something covers (or that is out of sight) is an AXPress then.
  func click(
    index: Int, button: CGMouseButton, count: Int, flags: CGEventFlags = [], visible: Bool = false,
    baselineSeq: UInt64? = nil
  ) throws -> String {
    try requireAccessibility()
    try checkNotInterrupted(since: baselineSeq)
    let activeBaseline = effectiveBaseline(baselineSeq)
    let el = try cached(index)
    let n = read(el)
    var pid: pid_t = 0
    AXUIElementGetPid(el, &pid)
    // Modifier clicks only reach a page through the real keyboard state.
    var visible = visible || !flags.isEmpty || !Self.background
    let aimed = try aim(el, raise: visible)
    // Chromium turns a synthetic right or middle click into a left one.
    if button != .left, aimed.web { visible = true }
    let plain = !aimed.web && button == .left && count == 1 && flags.isEmpty && Self.pressableRoles.contains(n.role)
    if !visible {
      if plain {
        if let p = aimed.point { GhostCursor.shared.show(at: p, click: true) }
        if AXUIElementPerformAction(el, kAXPressAction as CFString) == .success {
          workApp = pid
          return "pressed [\(index)] \(Self.describe(n))"
        }
      }
      if let p = aimed.point, let w = window(of: el, ancestors: aimed.ancestors, pid: pid) {
        let blocker = covering(el, at: p, ancestors: aimed.ancestors, in: pid)
        try backgroundClick(at: p, in: w, button: button, count: count, baseline: activeBaseline)
        let on = blocker.map { "\n\(Self.describe(read($0))) was on top of it there" } ?? ""
        return "clicked [\(index)] \(Self.describe(n))\(on)"
      }
      guard aimed.point != nil else { throw Self.outOfSight(index) }
      // No window to send it to: a hand on the mouse instead.
    }
    try checkNotInterrupted(since: activeBaseline)
    bringToFront(pid)
    try checkNotInterrupted(since: activeBaseline)
    let shown = try aim(el)
    let blocker = shown.point.flatMap { covering(el, at: $0, ancestors: shown.ancestors) }
    if shown.point == nil || blocker != nil, plain {
      // Pressed directly, but the pointer still goes there first.
      if let p = shown.point {
        try activityMonitor.withOwnMouse {
          try passingThroughOwnWindows { try glide(to: p, baseline: activeBaseline) }
        }
      }
      try checkNotInterrupted(since: activeBaseline)
      if AXUIElementPerformAction(el, kAXPressAction as CFString) == .success {
        return "pressed [\(index)] \(Self.describe(n))"
      }
    }
    guard let p = shown.point else { throw Self.outOfSight(index) }
    try postClick(at: p, button: button, count: count, flags: flags, baseline: activeBaseline)
    // On a line of its own (labels never hold one), so Dart can pass it on after its own line.
    let on = blocker.map { "\n\(Self.describe(read($0))) was on top of it there" } ?? ""
    return "clicked [\(index)] \(Self.describe(n))\(on)"
  }

  /// Clicks the screen point [p]. In the background the click goes to window [windowId] (the
  /// last screenshot's) when the point is in it, else to the app window on top there.
  func click(
    at p: CGPoint, windowId: CGWindowID? = nil, button: CGMouseButton, count: Int, flags: CGEventFlags = [],
    visible: Bool = false, baselineSeq: UInt64? = nil
  ) throws -> String {
    try requireAccessibility()
    try checkNotInterrupted(since: baselineSeq)
    let activeBaseline = effectiveBaseline(baselineSeq)
    if !visible, flags.isEmpty, Self.background,
      let w = windowId.flatMap(Self.window).flatMap({ $0.frame.contains(p) ? $0 : nil }) ?? Self.window(at: p)
    {
      let hit = element(at: p, in: w.pid)
      if button == .left || !(hit.map { inWebArea($0.0) } ?? false) {
        // A few points off, as a hand lands, but never off the element there.
        let at = Self.landing(near: p, in: hit.map { read($0.0).frame })
        try backgroundClick(at: at, in: w, button: button, count: count, baseline: activeBaseline)
        return "clicked at (\(Int(p.x)),\(Int(p.y))) in \(appName(w.pid))"
      }
    }
    // A click on a background window often only activates it; bring its app to front first.
    let hit = element(at: p)
    try checkNotInterrupted(since: activeBaseline)
    if let pid = hit?.1 { bringToFront(pid) }
    try checkNotInterrupted(since: activeBaseline)
    let frame = hit.map { read($0.0).frame }
    try postClick(
      at: Self.landing(near: p, in: frame), button: button, count: count, flags: flags, baseline: activeBaseline)
    return "clicked at (\(Int(p.x)),\(Int(p.y)))"
  }

  private func postClick(
    at p: CGPoint, button: CGMouseButton, count: Int, flags: CGEventFlags, baseline: UInt64? = nil
  ) throws {
    let src = CGEventSource(stateID: .combinedSessionState)
    let (down, up): (CGEventType, CGEventType) =
      switch button {
      case .right: (.rightMouseDown, .rightMouseUp)
      case .center: (.otherMouseDown, .otherMouseUp)
      default: (.leftMouseDown, .leftMouseUp)
      }
    try activityMonitor.withOwnMouse {
      try passingThroughOwnWindows {
        try glide(to: p, baseline: baseline)
        try checkNotInterrupted(since: baseline)
        usleep(UInt32.random(in: 30_000...70_000))
        try holding(flags) {
          for i in 1...count {
            try checkNotInterrupted(since: baseline)
            for type in [down, up] {
              guard let e = CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: p, mouseButton: button)
              else { throw ComputerError(code: "event", message: "Could not create a mouse event") }
              e.setIntegerValueField(.mouseEventClickState, value: Int64(i))
              e.flags = flags
              Self.post(e)
              // Held a moment, as a finger does; short enough for a double click.
              usleep(UInt32.random(in: type == down ? 25_000...60_000 : 20_000...45_000))
            }
          }
        }
      }
    }
  }

  /// Hovers element [index] of the last tree: in the background a pointer move posted to its
  /// window; [visible]: the real pointer goes there and stays.
  func move(index: Int, visible: Bool = false, baselineSeq: UInt64? = nil) throws -> String {
    try requireAccessibility()
    try checkNotInterrupted(since: baselineSeq)
    let activeBaseline = effectiveBaseline(baselineSeq)
    let el = try cached(index)
    var pid: pid_t = 0
    AXUIElementGetPid(el, &pid)
    let line = Self.describe(read(el))
    if !visible, Self.background {
      let aimed = try aim(el, raise: false)
      guard let p = aimed.point else { throw Self.outOfSight(index) }
      if let w = window(of: el, ancestors: aimed.ancestors, pid: pid) {
        try checkNotInterrupted(since: activeBaseline)
        try backgroundMove(to: p, in: w)
        return "hovered [\(index)] \(line)"
      }
    }
    try checkNotInterrupted(since: activeBaseline)
    bringToFront(pid)
    let p = try target(el, index)
    try activityMonitor.withOwnMouse {
      try passingThroughOwnWindows { try glide(to: p, baseline: activeBaseline) }
    }
    return "moved the pointer to [\(index)] \(line)"
  }

  /// Hovers the screen point [p] (tooltips, menus that open on hover), like [click(at:)].
  func move(
    to p: CGPoint, windowId: CGWindowID? = nil, visible: Bool = false, baselineSeq: UInt64? = nil
  ) throws -> String {
    try requireAccessibility()
    try checkNotInterrupted(since: baselineSeq)
    let activeBaseline = effectiveBaseline(baselineSeq)
    if !visible, Self.background,
      let w = windowId.flatMap(Self.window).flatMap({ $0.frame.contains(p) ? $0 : nil }) ?? Self.window(at: p)
    {
      try backgroundMove(to: p, in: w)
      return "hovered (\(Int(p.x)),\(Int(p.y))) in \(appName(w.pid))"
    }
    try activityMonitor.withOwnMouse {
      try passingThroughOwnWindows { try glide(to: p, baseline: activeBaseline) }
    }
    return "moved the pointer to (\(Int(p.x)),\(Int(p.y)))"
  }

  private func backgroundMove(to p: CGPoint, in w: Win) throws {
    GhostCursor.shared.show(at: p)
    let e = try Self.mouseEvent(.mouseMoved, at: p, in: w, source: CGEventSource(stateID: .hidSystemState))
    workApp = w.pid
    // Best effort: Chrome seems to show hover states only while the real pointer is over its
    // window (it worked live only then), so hover menus may need visible: true.
    activityMonitor.withOwnMouse {
      SkyLight.post(e, to: w.pid)
      e.postToPid(w.pid)
    }
  }

  /// Presses the left button at [start], glides to [end] with it held, and lets go there. Always
  /// with the real pointer: Chromium reads the real buttons' state during a drag.
  func drag(
    from start: CGPoint, to end: CGPoint, flags: CGEventFlags = [], baselineSeq: UInt64? = nil
  ) throws -> String {
    try requireAccessibility()
    try checkNotInterrupted(since: baselineSeq)
    let activeBaseline = effectiveBaseline(baselineSeq)
    let src = CGEventSource(stateID: .combinedSessionState)
    func post(_ type: CGEventType, _ p: CGPoint) throws {
      guard let e = CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: p, mouseButton: .left)
      else { throw ComputerError(code: "event", message: "Could not create a mouse event") }
      e.flags = flags
      Self.post(e)
    }
    if let pid = element(at: start)?.1 { bringToFront(pid) }
    try checkNotInterrupted(since: activeBaseline)
    try activityMonitor.withOwnMouse {
      try passingThroughOwnWindows {
        try glide(to: start, baseline: activeBaseline)
        try checkNotInterrupted(since: activeBaseline)
        usleep(UInt32.random(in: 30_000...70_000))
        try checkNotInterrupted(since: activeBaseline)
        try holding(flags) {
          try post(.leftMouseDown, start)
          // Apps start a drag only once the pointer moves a little after the press.
          usleep(120_000)
          do {
            try glide(to: end, dragging: flags, baseline: activeBaseline)
            usleep(120_000)
            try post(.leftMouseUp, end)
          } catch {
            // Never leave the left mouse button stuck down when yielding mid-drag.
            let releaseAt = CGEvent(source: nil)?.location ?? start
            try? post(.leftMouseUp, releaseAt)
            throw error
          }
        }
      }
    }
    return "dragged from (\(Int(start.x)),\(Int(start.y))) to (\(Int(end.x)),\(Int(end.y)))"
  }

  /// Moves the pointer to [end] as a hand would instead of jumping there: along a slightly curved
  /// path (a quadratic Bézier with its control point off to a random side), speeding up and then
  /// slowing down, with a small wobble and uneven steps, in 150–400 ms depending on the distance.
  /// Runs inside [passingThroughOwnWindows], so the moves never reach Minerva's own windows. With
  /// [dragging] (the modifier flags held), the left button is down: the moves are drags.
  private func glide(to end: CGPoint, dragging: CGEventFlags? = nil, baseline: UInt64? = nil) throws {
    let src = CGEventSource(stateID: .combinedSessionState)
    var last = CGEvent(source: nil)?.location ?? end
    func move(to p: CGPoint) {
      let type: CGEventType = dragging == nil ? .mouseMoved : .leftMouseDragged
      let e = CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: p, mouseButton: .left)
      if let flags = dragging { e?.flags = flags }
      e?.setIntegerValueField(.mouseEventDeltaX, value: Int64((p.x - last.x).rounded()))
      e?.setIntegerValueField(.mouseEventDeltaY, value: Int64((p.y - last.y).rounded()))
      Self.post(e)
      last = p
    }
    let start = last
    let dx = end.x - start.x, dy = end.y - start.y
    let distance = hypot(dx, dy)
    guard distance >= 3 else {
      try checkNotInterrupted(since: baseline)
      return move(to: end)
    }
    let duration = min(0.4, max(0.15, (0.15 + distance / 6000) * Double.random(in: 0.9...1.1)))
    // The unit normal of the straight line: the side the path bends and wobbles to.
    let nx = -dy / distance, ny = dx / distance
    let bend = min(distance * Double.random(in: 0.05...0.18), 120) * (Bool.random() ? 1 : -1)
    let control = CGPoint(x: (start.x + end.x) / 2 + nx * bend, y: (start.y + end.y) / 2 + ny * bend)
    let wobble = min(1.5, distance / 150) * Double.random(in: 0.5...1)
    let frequency = Double.random(in: 1.5...3), phase = Double.random(in: 0..<(2 * .pi))
    var elapsed = 0.0
    while elapsed < duration {
      let step = min(Double.random(in: 0.006...0.016), duration - elapsed)
      usleep(UInt32(step * 1_000_000))
      try checkNotInterrupted(since: baseline)
      elapsed += step
      let t = elapsed / duration
      guard t < 1 else { break }
      // Ease in and out (cubic), then the point on the curve at that progress.
      let s = t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
      let a = (1 - s) * (1 - s), b = 2 * (1 - s) * s, c = s * s
      // The wobble fades out at both ends, so the path still starts and ends where it should.
      let w = sin(.pi * t) * (wobble * sin(2 * .pi * frequency * t + phase) + Double.random(in: -0.3...0.3))
      move(to: CGPoint(
        x: a * start.x + b * control.x + c * end.x + nx * w,
        y: a * start.y + b * control.y + c * end.y + ny * w))
    }
    try checkNotInterrupted(since: baseline)
    move(to: end)
  }

  /// Where a hand lands aiming at [p]: a few points off it, at random, but inside [frame] (the
  /// target element's, when known) so the click still hits it.
  private static func landing(near p: CGPoint, in frame: CGRect?) -> CGPoint {
    func off() -> CGPoint {
      let angle = Double.random(in: 0..<(2 * .pi)), r = Double.random(in: 1.5...4)
      return CGPoint(x: p.x + r * cos(angle), y: p.y + r * sin(angle))
    }
    guard let f = frame, hasArea(f) else { return off() }
    let inside = f.insetBy(dx: 1, dy: 1)
    guard inside.contains(p) else { return p }
    for _ in 0..<8 {
      let q = off()
      if inside.contains(q) { return q }
    }
    return p
  }

  /// Scrolls by lines (dy > 0 down, dx > 0 right) at [p], or at the middle of the worker's app
  /// window when nil. In the background the wheel goes to window [windowId] (the last
  /// screenshot's) or to the app window on top at the point; [visible] or modifiers: the real
  /// pointer goes there first.
  func scroll(
    dx: Int, dy: Int, at p: CGPoint?, windowId: CGWindowID? = nil, flags: CGEventFlags = [], visible: Bool = false,
    baselineSeq: UInt64? = nil
  ) throws -> String {
    try requireAccessibility()
    try checkNotInterrupted(since: baselineSeq)
    let activeBaseline = effectiveBaseline(baselineSeq)
    let said = "scrolled dx=\(dx) dy=\(dy)" + (p.map { " at (\(Int($0.x)),\(Int($0.y)))" } ?? "")
    if !visible, flags.isEmpty, Self.background {
      let shot = windowId.flatMap(Self.window)
      var w: Win?
      if let p = p {
        w = shot.flatMap { $0.frame.contains(p) ? $0 : nil } ?? Self.window(at: p)
      } else {
        w = shot ?? targetPid().flatMap { window(of: nil, pid: $0) }
      }
      if let w = w {
        let at = p ?? CGPoint(x: w.frame.midX, y: w.frame.midY)
        try backgroundScroll(dx: dx, dy: dy, at: at, in: w, baseline: activeBaseline)
        return said + " in \(appName(w.pid))"
      }
    }
    let src = CGEventSource(stateID: .combinedSessionState)
    let over = p.map { p in Self.landing(near: p, in: element(at: p).map { read($0.0).frame }) }
    try activityMonitor.withOwnMouse {
      try passingThroughOwnWindows {
        if let over = over {
          try glide(to: over, baseline: activeBaseline)
          try checkNotInterrupted(since: activeBaseline)
          usleep(UInt32.random(in: 30_000...60_000))
        }
        try holding(flags) {
          for (wy, wx) in Self.wheelSteps(dx: dx, dy: dy) {
            try checkNotInterrupted(since: activeBaseline)
            guard let e = CGEvent(scrollWheelEvent2Source: src, units: .line, wheelCount: 2, wheel1: wy, wheel2: wx, wheel3: 0)
            else { throw ComputerError(code: "event", message: "Could not create a scroll event") }
            e.flags = flags
            Self.post(e)
            usleep(8_000)
          }
        }
      }
    }
    return said
  }

  /// dy > 0 scrolls down (content moves up), dx > 0 scrolls right, in steps of one line so apps
  /// that ignore large deltas still move: the (wheel1, wheel2) of each event.
  private static func wheelSteps(dx: Int, dy: Int) -> [(Int32, Int32)] {
    let steps = max(abs(dx), abs(dy), 1)
    let sx = dx == 0 ? 0 : -dx.signum(), sy = dy == 0 ? 0 : -dy.signum()
    return (0..<steps).map { i in (Int32(i < abs(dy) ? sy : 0), Int32(i < abs(dx) ? sx : 0)) }
  }

  /// cua-driver's background wheel (`scroll_wheel_at_xy`): a pointer move to prime the hit test,
  /// then wheel events anchored at [p], posted to [w]'s app.
  private func backgroundScroll(dx: Int, dy: Int, at p: CGPoint, in w: Win, baseline: UInt64? = nil) throws {
    workApp = w.pid
    GhostCursor.shared.show(at: p)
    try activityMonitor.withOwnMouse {
      try checkNotInterrupted(since: baseline)
      let move = try Self.mouseEvent(.mouseMoved, at: p, in: w, source: CGEventSource(stateID: .hidSystemState))
      SkyLight.post(move, to: w.pid)
      usleep(15_000)
      let local = CGPoint(x: p.x - w.frame.minX, y: p.y - w.frame.minY)
      for (wy, wx) in Self.wheelSteps(dx: dx, dy: dy) {
        try checkNotInterrupted(since: baseline)
        guard
          let e = CGEvent(
            scrollWheelEvent2Source: CGEventSource(stateID: .hidSystemState), units: .line, wheelCount: 2, wheel1: wy,
            wheel2: wx, wheel3: 0)
        else { throw ComputerError(code: "event", message: "Could not create a scroll event") }
        e.location = p
        SkyLight.setWindowLocation(e, local)
        for f in [SkyLight.Field.windowNumber, .windowUnderPointer, .windowThatCanHandle] {
          SkyLight.set(e, f, Int64(w.id))
        }
        SkyLight.set(e, .targetPid, Int64(w.pid))
        e.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
        SkyLight.post(e, to: w.pid)
        usleep(30_000)
      }
    }
  }

  /// Marks the mouse and key events Minerva posts (eventSourceUserData), so its own window (and
  /// the space bar's mute toggle) can tell them from the user's and never act on them.
  static let syntheticEventTag: Int64 = 0x4D49_4E45_5256

  private static func post(_ e: CGEvent?) {
    guard let e = e else { return }
    e.setIntegerValueField(.eventSourceUserData, value: syntheticEventTag)
    e.post(tap: .cghidEventTap)
  }

  /// Runs [body] with Minerva's own windows (the overlay with the orb and the widgets) letting
  /// the mouse through, so the synthetic clicks and scrolls reach the app below and never
  /// Minerva. The user's real mouse reaches them again right after.
  private func passingThroughOwnWindows(_ body: () throws -> Void) throws {
    let onMain = { (work: () -> [NSWindow]) -> [NSWindow] in
      Thread.isMainThread ? work() : DispatchQueue.main.sync(execute: work)
    }
    let own = onMain {
      let shown = (NSApp?.windows ?? []).filter { $0.isVisible && ($0 is MainFlutterWindow || !$0.ignoresMouseEvents) }
      for w in shown {
        // The overlay checks the cursor against its widgets on every frame: hold it open.
        (w as? MainFlutterWindow)?.passThroughHolds += 1
        w.ignoresMouseEvents = true
      }
      return shown
    }
    if own.isEmpty { return try body() }
    usleep(20_000)
    defer {
      // The window server routes the posted events asynchronously: let the last ones land first.
      usleep(80_000)
      _ = onMain {
        for w in own {
          if let main = w as? MainFlutterWindow {
            main.passThroughHolds -= 1
            main.updateMousePassThrough()
          } else {
            w.ignoresMouseEvents = false
          }
        }
        return own
      }
    }
    try body()
  }

  // MARK: - Keyboard

  /// Types [text] at the keyboard focus, focusing element [index] of the last tree first (by AX,
  /// else by clicking it). In the background the text goes to the worker's app (or the
  /// element's) without its window coming to the front; [visible]: to the front app, as a hand
  /// on the keyboard.
  func type(
    _ text: String, index: Int? = nil, visible: Bool = false, baselineSeq: UInt64? = nil
  ) throws -> String {
    try requireAccessibility()
    try checkNotInterrupted(since: baselineSeq)
    let activeBaseline = effectiveBaseline(baselineSeq)
    var prefix = ""
    var el: AXUIElement?
    var pid: pid_t = 0
    if let index = index {
      el = try cached(index)
      AXUIElementGetPid(el!, &pid)
    } else if let t = targetPid() {
      pid = t
    }
    let background = !visible && Self.background && pid > 0 && pid != Self.ownPid
    let w = background ? window(of: el, pid: pid) : nil
    if !activityMonitor.isMonitoring {
      try waitForUserToStopTyping()
    } else {
      try checkNotInterrupted(since: activeBaseline)
    }
    if let w = w { try refuseUserWindow(w) }
    if let el = el, let index = index {
      try checkNotInterrupted(since: activeBaseline)
      if !background { bringToFront(pid) }
      try checkNotInterrupted(since: activeBaseline)
      let ok = AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
      var focused: CFTypeRef?
      let isFocused = AXUIElementCopyAttributeValue(el, kAXFocusedAttribute as CFString, &focused) == .success
        && (focused as? Bool ?? false)
      if !ok || !isFocused {
        if let w = w {
          let aimed = try aim(el, raise: false)
          guard let p = aimed.point else { throw Self.outOfSight(index) }
          try backgroundClick(at: p, in: w, button: .left, count: 1, baseline: activeBaseline)
        } else {
          try postClick(at: try target(el, index), button: .left, count: 1, flags: [], baseline: activeBaseline)
        }
      } else if let w = w, let p = try? aim(el, raise: false).point, w.frame.contains(p) {
        GhostCursor.shared.show(at: p)
      }
      usleep(60_000)
      prefix = "focused [\(index)], "
    }
    let send: (CGEvent) -> Void = { e in
      if let w = w { SkyLight.post(e, to: w.pid, authenticated: true) } else { Self.post(e) }
    }
    let run: () throws -> Void = {
      try self.activityMonitor.withOwnKey {
        let src = CGEventSource(stateID: w == nil ? .combinedSessionState : .hidSystemState)
        var chunk: [UniChar] = []
        func flush() throws {
          guard !chunk.isEmpty else { return }
          try self.checkNotInterrupted(since: activeBaseline)
          for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: down) else { continue }
            // No flags: Chrome reads them as held modifiers ("E" would be shift+e for the next key).
            e.flags = []
            chunk.withUnsafeBufferPointer {
              e.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress)
            }
            e.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
            send(e)
            usleep(w == nil ? 0 : 2_000)
          }
          chunk.removeAll()
          usleep(4_000)
        }
        for ch in text {
          // Return and Tab are real keys: typed as text, Chrome's address bar ignores a newline.
          let control: Int? = ch == "\n" || ch == "\r\n" || ch == "\r" ? kVK_Return : ch == "\t" ? kVK_Tab : nil
          if let code = control {
            try flush()
            try self.checkNotInterrupted(since: activeBaseline)
            for down in [true, false] {
              guard let e = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(code), keyDown: down) else {
                continue
              }
              e.flags = []
              e.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
              send(e)
              usleep(10_000)
            }
            continue
          }
          let units = Array(String(ch).utf16)
          if chunk.count + units.count > 16 { try flush() }
          chunk.append(contentsOf: units)
        }
        try flush()
      }
    }
    if let w = w {
      // AX focus may be enough for the field, not for the app: tell it its window is key.
      try inBackground(w, baseline: activeBaseline) { try run() }
      ownKeys = Date()
      return prefix + "typed \(text.count) characters into \(appName(w.pid))"
    }
    try run()
    ownKeys = Date()
    return prefix + "typed \(text.count) characters"
  }

  /// Presses a combo [times] times. In the background it goes to the worker's app: a combo with
  /// cmd that is a menu item's shortcut presses that menu item through AX (background keys never
  /// reach an app's menus); other keys are posted to the app. [visible]: to the front app.
  func key(
    _ combo: String, repeat times: Int = 1, visible: Bool = false, baselineSeq: UInt64? = nil
  ) throws -> String {
    try requireAccessibility()
    try checkNotInterrupted(since: baselineSeq)
    let activeBaseline = effectiveBaseline(baselineSeq)
    let (code, flags) = try Self.parse(combo)
    guard let code = code else { throw ComputerError.badArgs("No key in \"\(combo)\"") }
    let said = times == 1 ? "pressed \(combo)" : "pressed \(combo) \(times) times"
    if !activityMonitor.isMonitoring {
      try waitForUserToStopTyping()
    } else {
      try checkNotInterrupted(since: activeBaseline)
    }
    if !visible, Self.background, let pid = targetPid(), pid != Self.ownPid, let w = window(of: nil, pid: pid) {
      if flags.contains(.maskCommand), let item = menuItem(pid: pid, combo: combo, flags: flags) {
        let user = userFocus()
        for i in 0..<times {
          try checkNotInterrupted(since: activeBaseline)
          if i > 0 { usleep(150_000) }
          AXUIElementPerformAction(item.0, kAXPressAction as CFString)
        }
        // Menu commands such as Chrome's New Tab bring the app forward, even a second later.
        giveBack(user, from: w, watch: 1.2, baseline: activeBaseline)
        workApp = pid
        return said + " (menu \(item.1)) in \(appName(pid))"
      }
      try refuseUserWindow(w)
      try inBackground(w, baseline: activeBaseline) {
        try activityMonitor.withOwnKey {
          let src = CGEventSource(stateID: .hidSystemState)
          for i in 0..<times {
            try checkNotInterrupted(since: activeBaseline)
            if i > 0 { usleep(30_000) }
            for down in [true, false] {
              guard let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down) else { continue }
              // The key-up without cmd: an app not in front can drop it and repeat the key (cua-driver).
              e.flags = down ? flags : flags.subtracting(.maskCommand)
              e.setIntegerValueField(.eventSourceUserData, value: Self.syntheticEventTag)
              // Without the signature when cmd is held: with it the event skips AppKit's shortcut path.
              SkyLight.post(e, to: pid, authenticated: !flags.contains(.maskCommand))
              usleep(10_000)
            }
          }
        }
      }
      ownKeys = Date()
      return said + " in \(appName(pid))"
    }
    try activityMonitor.withOwnKey {
      for i in 0..<times {
        try checkNotInterrupted(since: activeBaseline)
        if i > 0 { usleep(30_000) }
        try postKey(code, flags: flags)
      }
    }
    ownKeys = Date()
    return said
  }

  /// When Minerva last sent keys, so its own keys are not taken for the user typing.
  private var ownKeys = Date.distantPast

  /// Waits while the user is typing (a key in the last 1.5 s that was not Minerva's), up to 3 s;
  /// then refuses, so keys never mix with the user's.
  private func waitForUserToStopTyping() throws {
    let deadline = Date().addingTimeInterval(3)
    while true {
      let idle = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown)
      let ours = abs(idle - Date().timeIntervalSince(ownKeys)) < 0.3
      if idle >= 1.5 || ours { return }
      if Date() >= deadline {
        throw ComputerError(code: "busy", message: "The user is typing right now: try again in a few seconds")
      }
      usleep(200_000)
    }
  }

  /// Background keys go to the app's key window: when the user is in that same app with another
  /// of its windows in front, they would land in the user's window instead.
  private func refuseUserWindow(_ w: Win) throws {
    guard Self.frontPid() == w.pid,
      let front = Self.frontWindow(of: w.pid), front.id != w.id
    else { return }
    throw ComputerError(
      code: "busy",
      message: "The user is working in another \(appName(w.pid)) window: wait, or use visible: true")
  }

  /// The enabled menu item of [pid] whose shortcut is [flags] + the key of [combo], and its
  /// title.
  private func menuItem(pid: pid_t, combo: String, flags: CGEventFlags) -> (AXUIElement, String)? {
    guard let key = combo.split(separator: "+", omittingEmptySubsequences: false).last.map(String.init),
      key.count == 1 || key.isEmpty
    else { return nil }
    let char = (key.isEmpty ? "+" : key).uppercased()
    // AXMenuItemCmdModifiers: shift 1, option 2, control 4, no command 8.
    var mods = 0
    if flags.contains(.maskShift) { mods |= 1 }
    if flags.contains(.maskAlternate) { mods |= 2 }
    if flags.contains(.maskControl) { mods |= 4 }
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 1)
    var bar: CFTypeRef?
    guard AXUIElementCopyAttributeValue(app, kAXMenuBarAttribute as CFString, &bar) == .success, let bar = bar,
      CFGetTypeID(bar) == AXUIElementGetTypeID()
    else { return nil }
    let attrs = [kAXChildrenAttribute, "AXMenuItemCmdChar", "AXMenuItemCmdModifiers", kAXEnabledAttribute, kAXTitleAttribute]
      as CFArray
    var seen = 0
    func find(_ el: AXUIElement, depth: Int) -> (AXUIElement, String)? {
      var kids: CFTypeRef?
      guard depth < 6, AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &kids) == .success,
        let list = kids as? [AnyObject]
      else { return nil }
      for case let child as AXUIElement in list.filter({ CFGetTypeID($0) == AXUIElementGetTypeID() }) {
        seen += 1
        if seen > 3000 { return nil }
        // One round trip for all of an item's attributes (menus such as Bookmarks are long).
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(child, attrs, [], &values) == .success,
          let v = values as? [AnyObject], v.count == 5
        else { continue }
        if (v[1] as? String)?.uppercased() == char, ((v[2] as? NSNumber)?.intValue ?? 0) == mods,
          v[3] as? Bool ?? false
        {
          return (child, v[4] as? String ?? "")
        }
        if (v[0] as? [AnyObject])?.isEmpty == false, let hit = find(child, depth: depth + 1) { return hit }
      }
      return nil
    }
    return find(bar as! AXUIElement, depth: 0)
  }

  /// Modifier keys alone ("cmd", "cmd+shift") for a click, drag or scroll; [] when nil or empty.
  func modifiers(_ combo: String?) throws -> CGEventFlags {
    guard let combo = combo, !combo.trimmingCharacters(in: .whitespaces).isEmpty else { return [] }
    let (code, flags) = try Self.parse(combo)
    if code != nil { throw ComputerError.badArgs("modifiers takes modifier keys only (cmd, shift, alt, ctrl, fn): \"\(combo)\"") }
    return flags
  }

  /// A combo such as "cmd+shift+4": its key (nil when it is only modifiers) and modifier flags.
  private static func parse(_ combo: String) throws -> (CGKeyCode?, CGEventFlags) {
    var flags: CGEventFlags = []
    var code: CGKeyCode?
    // "cmd++" means cmd and the plus key.
    var parts = combo.lowercased().split(separator: "+", omittingEmptySubsequences: false).map {
      $0.trimmingCharacters(in: .whitespaces)
    }
    if parts.count > 1, parts.last == "", parts[parts.count - 2] == "" { parts.removeLast(2); parts.append("+") }
    for p in parts where !p.isEmpty {
      switch p {
      case "cmd", "command", "⌘", "meta", "super": flags.insert(.maskCommand)
      case "shift", "⇧": flags.insert(.maskShift)
      case "alt", "option", "opt", "⌥": flags.insert(.maskAlternate)
      case "ctrl", "control", "⌃": flags.insert(.maskControl)
      case "fn": flags.insert(.maskSecondaryFn)
      default:
        guard code == nil, let c = keyCode(p) else {
          throw ComputerError.badArgs("Unknown key \"\(p)\" in \"\(combo)\"")
        }
        code = c
      }
    }
    return (code, flags)
  }

  private static let modifierKeys: [(CGEventFlags, Int)] = [
    (.maskCommand, kVK_Command), (.maskShift, kVK_Shift), (.maskAlternate, kVK_Option), (.maskControl, kVK_Control),
    (.maskSecondaryFn, kVK_Function),
  ]

  /// Runs [body] with the modifier keys of [flags] held down, as a hand holds cmd to cmd-click:
  /// apps that read the keyboard's state instead of the event's flags see them too.
  private func holding(_ flags: CGEventFlags, _ body: () throws -> Void) throws {
    let keys = Self.modifierKeys.filter { flags.contains($0.0) }
    if keys.isEmpty { return try body() }
    let src = CGEventSource(stateID: .combinedSessionState)
    var held: CGEventFlags = []
    func post(_ key: (CGEventFlags, Int), down: Bool) {
      if down { held.insert(key.0) } else { held.remove(key.0) }
      let e = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(key.1), keyDown: down)
      e?.type = .flagsChanged
      e?.flags = held
      Self.post(e)
      usleep(15_000)
    }
    try activityMonitor.withOwnKey {
      for k in keys { post(k, down: true) }
      defer { for k in keys.reversed() { post(k, down: false) } }
      try body()
    }
  }

  private func postKey(_ code: CGKeyCode, flags: CGEventFlags) throws {
    let src = CGEventSource(stateID: .combinedSessionState)
    for down in [true, false] {
      guard let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down) else {
        throw ComputerError(code: "event", message: "Could not create a key event")
      }
      e.flags = flags
      Self.post(e)
      usleep(10_000)
    }
  }

  private static let namedKeys: [String: Int] = [
    "return": kVK_Return, "enter": kVK_Return, "tab": kVK_Tab, "space": kVK_Space,
    "delete": kVK_Delete, "backspace": kVK_Delete, "forwarddelete": kVK_ForwardDelete, "del": kVK_ForwardDelete,
    "escape": kVK_Escape, "esc": kVK_Escape, "left": kVK_LeftArrow, "right": kVK_RightArrow,
    "up": kVK_UpArrow, "down": kVK_DownArrow, "home": kVK_Home, "end": kVK_End, "pageup": kVK_PageUp,
    "pagedown": kVK_PageDown, "f1": kVK_F1, "f2": kVK_F2, "f3": kVK_F3, "f4": kVK_F4, "f5": kVK_F5,
    "f6": kVK_F6, "f7": kVK_F7, "f8": kVK_F8, "f9": kVK_F9, "f10": kVK_F10, "f11": kVK_F11, "f12": kVK_F12,
    "plus": kVK_ANSI_Equal, "minus": kVK_ANSI_Minus, "comma": kVK_ANSI_Comma, "period": kVK_ANSI_Period,
    "slash": kVK_ANSI_Slash,
  ]

  /// Fallback for characters when the current layout cannot produce them (US positions).
  private static let ansiKeys: [Character: Int] = [
    "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E, "f": kVK_ANSI_F,
    "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L,
    "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O, "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R,
    "s": kVK_ANSI_S, "t": kVK_ANSI_T, "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X,
    "y": kVK_ANSI_Y, "z": kVK_ANSI_Z, "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3,
    "4": kVK_ANSI_4, "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9,
    "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket,
    ";": kVK_ANSI_Semicolon, "'": kVK_ANSI_Quote, ",": kVK_ANSI_Comma, ".": kVK_ANSI_Period,
    "/": kVK_ANSI_Slash, "\\": kVK_ANSI_Backslash, "`": kVK_ANSI_Grave,
  ]

  static func keyCode(_ name: String) -> CGKeyCode? {
    if let c = namedKeys[name] { return CGKeyCode(c) }
    guard name.count == 1, let ch = name.first else { return nil }
    if let c = layoutKeys()[ch] { return c }
    return ansiKeys[ch].map { CGKeyCode($0) }
  }

  /// Character -> key code for the current keyboard layout (unshifted), so "cmd+," or "cmd+z"
  /// hit the right key on non-US layouts.
  private static func layoutKeys() -> [Character: CGKeyCode] {
    // Text Input Sources must be used on the main thread.
    let build = { () -> [Character: CGKeyCode] in
      guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
        let ptr = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
      else { return [:] }
      let data = Unmanaged<CFData>.fromOpaque(ptr).takeUnretainedValue() as Data
      var map: [Character: CGKeyCode] = [:]
      data.withUnsafeBytes { raw in
        guard let layout = raw.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return }
        for code in 0..<128 {
          var dead: UInt32 = 0
          var chars = [UniChar](repeating: 0, count: 4)
          var len = 0
          let status = UCKeyTranslate(
            layout, UInt16(code), UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
            OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, chars.count, &len, &chars)
          guard status == noErr, len == 1, let ch = String(utf16CodeUnits: chars, count: len).lowercased().first
          else { continue }
          if map[ch] == nil { map[ch] = CGKeyCode(code) }
        }
      }
      return map
    }
    return Thread.isMainThread ? build() : DispatchQueue.main.sync(execute: build)
  }

  // MARK: - Apps

  /// Opens an app (name or bundle id), a URL or a file. In the background the app does not come
  /// to the front (and is sent back if it comes anyway) and becomes the worker's app.
  func open(_ target: String, visible: Bool = false, baselineSeq: UInt64? = nil) throws -> String {
    try checkNotInterrupted(since: baselineSeq)
    let activeBaseline = effectiveBaseline(baselineSeq)
    let ws = NSWorkspace.shared
    let t = target.trimmingCharacters(in: .whitespacesAndNewlines)
    var url: URL?
    var app: URL?
    if let u = URL(string: t), let scheme = u.scheme, scheme.count > 1, !t.hasPrefix("/") {
      url = u
    } else if t.hasPrefix("/") || t.hasPrefix("~") {
      let path = (t as NSString).expandingTildeInPath
      guard FileManager.default.fileExists(atPath: path) else {
        throw ComputerError(code: "not_found", message: "No such file: \(path)")
      }
      if path.hasSuffix(".app") { app = URL(fileURLWithPath: path) } else { url = URL(fileURLWithPath: path) }
    } else if let a = ws.urlForApplication(withBundleIdentifier: t) ?? Self.findApp(named: t) {
      app = a
    } else if !t.contains(" "), t.contains("."), let u = URL(string: "https://" + t), u.host != nil {
      // A bare domain such as "elpais.com".
      url = u
    } else {
      throw ComputerError(code: "not_found", message: "No app, URL or file matches \"\(t)\"")
    }
    let what = url.map { $0.isFileURL ? $0.path : $0.absoluteString }
    guard let handler = app ?? url.flatMap({ ws.urlForApplication(toOpen: $0) }) else {
      throw ComputerError(code: "open", message: "Nothing could open \(what ?? t)")
    }
    let user = Self.frontPid()
    let config = NSWorkspace.OpenConfiguration()
    config.activates = visible
    let done = DispatchSemaphore(value: 0)
    var failure: Error?
    var opened: NSRunningApplication?
    let finish = { (a: NSRunningApplication?, e: Error?) in
      opened = a
      failure = e
      done.signal()
    }
    if let url = url {
      ws.open([url], withApplicationAt: handler, configuration: config, completionHandler: finish)
    } else {
      ws.openApplication(at: handler, configuration: config, completionHandler: finish)
    }
    var name = opened?.localizedName ?? handler.deletingPathExtension().lastPathComponent
    if done.wait(timeout: .now() + 15) == .timedOut { return "launching \(name)" }
    name = opened?.localizedName ?? name
    if let e = failure {
      throw ComputerError(code: "open", message: "Could not open \(what ?? name): \(e.localizedDescription)")
    }
    let said = what.map { "opened \($0) in \(name)" } ?? "opened \(name)"
    guard let pid = opened?.processIdentifier, pid != Self.ownPid else { return said }
    workApp = pid
    if visible { return said }
    // Some apps (Chrome opening a URL) come to the front anyway: give the user theirs back
    // unless the user started interacting meanwhile.
    for _ in 0..<8 {
      usleep(100_000)
      if let b = activeBaseline, activityMonitor.hasHumanActivity(since: b) { break }
      if Self.frontPid() == pid, user != pid {
        giveBackFront(user)
        break
      }
    }
    return said + " in the background"
  }

  private static func findApp(named name: String) -> URL? {
    let wanted = name.lowercased().replacingOccurrences(of: ".app", with: "")
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    let dirs = [
      "/Applications", "/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities",
      "\(home)/Applications", "/System/Library/CoreServices/Applications",
    ]
    for dir in dirs {
      guard let items = try? FileManager.default.contentsOfDirectory(atPath: dir) else { continue }
      if let hit = items.first(where: { $0.lowercased() == wanted + ".app" }) {
        return URL(fileURLWithPath: dir).appendingPathComponent(hit)
      }
    }
    // A running app by its localized name (e.g. "Calendario").
    if let app = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName?.lowercased() == wanted }) {
      return app.bundleURL
    }
    return nil
  }

  /// Makes [pid] the worker's app; [visible]: also brings it to the front.
  func activate(_ pid: pid_t, visible: Bool = false, baselineSeq: UInt64? = nil) throws -> String {
    try checkNotInterrupted(since: baselineSeq)
    guard NSRunningApplication(processIdentifier: pid) != nil else {
      throw ComputerError(code: "not_found", message: "No running app with pid \(pid)")
    }
    if pid != Self.ownPid { workApp = pid }
    if visible || !Self.background {
      bringToFront(pid)
      return "activated \(appName(pid))"
    }
    return "working in \(appName(pid)) in the background"
  }

  /// Makes [pid] the frontmost app (no-op when it already is, or when it is Minerva itself).
  private func bringToFront(_ pid: pid_t) {
    guard pid > 0, pid != Self.ownPid, Self.frontPid() != pid,
      let app = NSRunningApplication(processIdentifier: pid)
    else { return }
    app.activate(options: [.activateAllWindows])
    // Cooperative activation may refuse the request; AX frontmost is honoured with Accessibility.
    AXUIElementSetAttributeValue(AXUIElementCreateApplication(pid), kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    usleep(200_000)
  }
}

struct ComputerError: Error {
  let code: String
  let message: String

  static let noAccessibility = ComputerError(
    code: "no_accessibility",
    message: "Accessibility permission missing: enable Minerva in System Settings > Privacy & Security > Accessibility")
  static let noScreen = ComputerError(
    code: "no_screen",
    message: "Screen Recording permission missing: enable Minerva in System Settings > Privacy & Security > "
      + "Screen & System Audio Recording, then restart Minerva")

  static let userActive = ComputerError(
    code: "user_active",
    message: "The user is interacting with the screen")

  static func badArgs(_ message: String) -> ComputerError { ComputerError(code: "bad_args", message: message) }
}

// MARK: - User Activity Monitoring

/// Watches real human input (mouse movement, clicks, drags, scrolls and keyboard events) while a
/// computer-use worker runs, filtering out Minerva's own synthetic events via
/// [ComputerControl.syntheticEventTag] (and own-action windows when falling back to HID idle
/// polling). Never triggers an unexpected Input Monitoring TCC prompt:
///   1. With Input Monitoring granted -> passive `.listenOnly` session tap over all events.
///   2. Without Input Monitoring, with Accessibility -> tries `.defaultTap`, then mouse-only
///      `.listenOnly`, supplementing keyboard events with HID idle polling.
///   3. Without either -> pure HID idle polling fallback.
final class UserActivityMonitor {
  private static let maxIdleSeconds: Double = 3600
  private static let unknownIdleMs = 86_400_000

  private final class TapContext {
    weak var monitor: UserActivityMonitor?
    var tapPort: CFMachPort?

    init(monitor: UserActivityMonitor) {
      self.monitor = monitor
    }
  }

  private let lock = NSLock()
  private var seq: UInt64 = 0
  private var lastHumanUptime: TimeInterval = -1
  private var mouseMoveSeq: UInt64 = 0
  private var clickSeq: UInt64 = 0
  private var scrollSeq: UInt64 = 0
  private var keyboardSeq: UInt64 = 0
  private var monitorStartUptime: TimeInterval = 0

  private var refCount = 0
  private var running = false
  private var tapMode = "stopped"
  private var tapRunLoop: CFRunLoop?
  private var tapPort: CFMachPort?

  // Mouse-move jitter filter state (suppresses 1–2 px optical sensor noise).
  private var moveWindowStart: TimeInterval = 0
  private var moveAccumX: Double = 0
  private var moveAccumY: Double = 0
  private var moveAccumPath: Double = 0

  // Synthetic action windows used to suppress self-triggering in HID idle fallback mode.
  private var ownMouseInFlight = 0
  private var ownMouseStart: TimeInterval = -1
  private var ownMouseEnd: TimeInterval = -1
  private var lastHidMouseTime: TimeInterval = -1

  private var ownKeyInFlight = 0
  private var ownKeyStart: TimeInterval = -1
  private var ownKeyEnd: TimeInterval = -1
  private var lastHidKeyTime: TimeInterval = -1

  var isMonitoring: Bool {
    lock.lock()
    defer { lock.unlock() }
    return running
  }

  var mode: String {
    lock.lock()
    defer { lock.unlock() }
    return tapMode
  }

  /// Marks [body] as posting Minerva's own synthetic mouse/scroll events.
  func withOwnMouse<T>(_ body: () throws -> T) rethrows -> T {
    lock.lock()
    ownMouseInFlight += 1
    if ownMouseInFlight == 1 {
      ownMouseStart = ProcessInfo.processInfo.systemUptime
    }
    resetMoveAccumulatorLocked()
    lock.unlock()
    defer {
      lock.lock()
      ownMouseInFlight -= 1
      ownMouseEnd = ProcessInfo.processInfo.systemUptime
      resetMoveAccumulatorLocked()
      lock.unlock()
    }
    return try body()
  }

  /// Marks [body] as posting Minerva's own synthetic keyboard/modifier events.
  func withOwnKey<T>(_ body: () throws -> T) rethrows -> T {
    lock.lock()
    ownKeyInFlight += 1
    if ownKeyInFlight == 1 {
      ownKeyStart = ProcessInfo.processInfo.systemUptime
    }
    lock.unlock()
    defer {
      lock.lock()
      ownKeyInFlight -= 1
      ownKeyEnd = ProcessInfo.processInfo.systemUptime
      lock.unlock()
    }
    return try body()
  }

  @discardableResult
  func start() -> [String: Any] {
    let now = ProcessInfo.processInfo.systemUptime
    var needThread = false
    lock.lock()
    refCount += 1
    if refCount == 1 {
      running = true
      monitorStartUptime = now
      tapMode = "starting"
      resetMoveAccumulatorLocked()
      needThread = true
    }
    lock.unlock()

    if needThread {
      seedInitialHidIdle(now: now)
      let ready = DispatchSemaphore(value: 0)
      let thread = Thread { [weak self] in
        self?.runTapThread(ready: ready)
      }
      thread.name = "minerva.user_activity"
      thread.qualityOfService = .userInteractive
      thread.start()
      _ = ready.wait(timeout: .now() + 0.5)
    }
    return snapshot(sinceSeq: nil)
  }

  func stop(force: Bool = false) {
    var portToDisable: CFMachPort?
    var loopToStop: CFRunLoop?
    lock.lock()
    if force {
      refCount = 0
    } else if refCount > 0 {
      refCount -= 1
    }
    if refCount == 0 && running {
      running = false
      tapMode = "stopped"
      portToDisable = tapPort
      loopToStop = tapRunLoop
      tapPort = nil
      tapRunLoop = nil
    }
    lock.unlock()

    if let port = portToDisable {
      CGEvent.tapEnable(tap: port, enable: false)
    }
    if let loop = loopToStop {
      CFRunLoopStop(loop)
    }
  }

  func currentSeq() -> UInt64 {
    lock.lock()
    defer { lock.unlock() }
    return seq
  }

  func hasHumanActivity(since baseline: UInt64) -> Bool {
    pollHidFallbackIfNeeded()
    lock.lock()
    defer { lock.unlock() }
    return seq > baseline
  }

  func snapshot(sinceSeq: UInt64?, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> [String: Any] {
    pollHidFallbackIfNeeded(now: now)
    lock.lock()
    defer { lock.unlock() }
    let idleMs: Int
    if lastHumanUptime < 0 {
      idleMs = Self.unknownIdleMs
    } else {
      idleMs = max(0, Int(((now - lastHumanUptime) * 1000).rounded()))
    }
    let threshold = sinceSeq ?? 0
    var kinds: [String] = []
    if mouseMoveSeq > threshold { kinds.append("mouse") }
    if clickSeq > threshold { kinds.append("click") }
    if scrollSeq > threshold { kinds.append("scroll") }
    if keyboardSeq > threshold { kinds.append("keyboard") }
    return [
      "seq": Int(seq),
      "idleMs": idleMs,
      "kinds": kinds,
      "monitoring": running,
      "mode": tapMode,
    ]
  }

  /// Classifies a CGEvent and records real human input. Returns true when a human event was recorded.
  @discardableResult
  func recordEvent(
    _ type: CGEventType, event: CGEvent, now: TimeInterval = ProcessInfo.processInfo.systemUptime
  ) -> Bool {
    if event.getIntegerValueField(.eventSourceUserData) == ComputerControl.syntheticEventTag {
      return false
    }
    switch type {
    case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
      .otherMouseDown, .otherMouseUp, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
      recordHumanLockedWrapper("click", at: now)
      return true
    case .scrollWheel:
      let d1 = event.getIntegerValueField(.scrollWheelEventDeltaAxis1)
      let d2 = event.getIntegerValueField(.scrollWheelEventDeltaAxis2)
      let p1 = event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1)
      let p2 = event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2)
      let phase = event.getIntegerValueField(.scrollWheelEventScrollPhase)
      let momentum = event.getIntegerValueField(.scrollWheelEventMomentumPhase)
      if d1 == 0 && d2 == 0 && p1 == 0 && p2 == 0 && phase == 0 && momentum == 0 {
        return false
      }
      recordHumanLockedWrapper("scroll", at: now)
      return true
    case .keyDown, .keyUp, .flagsChanged:
      recordHumanLockedWrapper("keyboard", at: now)
      return true
    case .mouseMoved:
      let dx = Double(event.getIntegerValueField(.mouseEventDeltaX))
      let dy = Double(event.getIntegerValueField(.mouseEventDeltaY))
      if dx == 0 && dy == 0 { return false }
      let stepDist = hypot(dx, dy)
      lock.lock()
      if moveWindowStart == 0 || now - moveWindowStart > 0.45 {
        moveWindowStart = now
        moveAccumX = 0
        moveAccumY = 0
        moveAccumPath = 0
      }
      moveAccumX += dx
      moveAccumY += dy
      moveAccumPath += stepDist
      let triggered = stepDist >= 4.0 || hypot(moveAccumX, moveAccumY) >= 6.0 || moveAccumPath >= 10.0
      if triggered {
        resetMoveAccumulatorLocked()
        recordHumanLocked("mouse", at: now)
      }
      lock.unlock()
      return triggered
    default:
      return false
    }
  }

  /// Applies a HID idle sample for [kind]. Pre-session activity seeds `idleMs` without bumping `seq`.
  @discardableResult
  func applyHidIdle(kind: String, idleSeconds: Double, now: TimeInterval) -> Bool {
    guard idleSeconds.isFinite, idleSeconds >= 0, idleSeconds <= Self.maxIdleSeconds else { return false }
    let eventTime = now - idleSeconds
    lock.lock()
    defer { lock.unlock() }
    if kind == "keyboard" {
      if ownKeyInFlight > 0 { return false }
      if ownKeyStart >= 0 && eventTime >= ownKeyStart - 0.15 && eventTime <= ownKeyEnd + 0.35 {
        return false
      }
      if eventTime <= lastHidKeyTime + 0.02 { return false }
      lastHidKeyTime = eventTime
    } else {
      if ownMouseInFlight > 0 { return false }
      if ownMouseStart >= 0 && eventTime >= ownMouseStart - 0.15 && eventTime <= ownMouseEnd + 0.35 {
        return false
      }
      if eventTime <= lastHidMouseTime + 0.02 { return false }
      lastHidMouseTime = eventTime
    }
    if eventTime <= monitorStartUptime {
      if eventTime > lastHumanUptime { lastHumanUptime = eventTime }
      return false
    }
    recordHumanLocked(kind, at: eventTime)
    return true
  }

  /// Resets start time for deterministic unit tests.
  func resetForTesting(monitorStart: TimeInterval) {
    lock.lock()
    defer { lock.unlock() }
    seq = 0
    lastHumanUptime = -1
    mouseMoveSeq = 0
    clickSeq = 0
    scrollSeq = 0
    keyboardSeq = 0
    monitorStartUptime = monitorStart
    resetMoveAccumulatorLocked()
    ownMouseInFlight = 0
    ownMouseStart = -1
    ownMouseEnd = -1
    lastHidMouseTime = -1
    ownKeyInFlight = 0
    ownKeyStart = -1
    ownKeyEnd = -1
    lastHidKeyTime = -1
  }

  private func recordHumanLockedWrapper(_ kind: String, at now: TimeInterval) {
    lock.lock()
    recordHumanLocked(kind, at: now)
    lock.unlock()
  }

  private func recordHumanLocked(_ kind: String, at timestamp: TimeInterval) {
    seq &+= 1
    if timestamp > lastHumanUptime {
      lastHumanUptime = timestamp
    }
    switch kind {
    case "mouse": mouseMoveSeq = seq
    case "click": clickSeq = seq
    case "scroll": scrollSeq = seq
    case "keyboard": keyboardSeq = seq
    default: break
    }
  }

  private func resetMoveAccumulatorLocked() {
    moveWindowStart = 0
    moveAccumX = 0
    moveAccumY = 0
    moveAccumPath = 0
  }

  private func seedInitialHidIdle(now: TimeInterval) {
    let pairs: [(CGEventType, String)] = [
      (.keyDown, "keyboard"),
      (.flagsChanged, "keyboard"),
      (.mouseMoved, "mouse"),
      (.leftMouseDown, "click"),
      (.rightMouseDown, "click"),
      (.otherMouseDown, "click"),
      (.scrollWheel, "scroll"),
    ]
    for (type, kind) in pairs {
      let idle = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: type)
      applyHidIdle(kind: kind, idleSeconds: idle, now: now)
    }
  }

  private func pollHidFallbackIfNeeded(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
    lock.lock()
    let active = running
    let currentMode = tapMode
    lock.unlock()
    guard active else { return }

    if currentMode == "listenOnly" { return }
    if currentMode == "defaultTap" || currentMode == "mouseOnly" {
      for type in [CGEventType.keyDown, .flagsChanged] {
        let idle = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: type)
        applyHidIdle(kind: "keyboard", idleSeconds: idle, now: now)
      }
      if currentMode == "defaultTap" { return }
    }
    let mousePairs: [(CGEventType, String)] = [
      (.mouseMoved, "mouse"),
      (.leftMouseDown, "click"),
      (.rightMouseDown, "click"),
      (.otherMouseDown, "click"),
      (.scrollWheel, "scroll"),
    ]
    for (type, kind) in mousePairs {
      let idle = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: type)
      applyHidIdle(kind: kind, idleSeconds: idle, now: now)
    }
    if currentMode == "hidFallback" {
      for type in [CGEventType.keyDown, .flagsChanged] {
        let idle = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: type)
        applyHidIdle(kind: "keyboard", idleSeconds: idle, now: now)
      }
    }
  }

  private static func eventMask(_ types: [CGEventType]) -> CGEventMask {
    types.reduce(CGEventMask(0)) { mask, t in mask | (CGEventMask(1) << t.rawValue) }
  }

  private func createTap() -> (CFMachPort?, String, Unmanaged<TapContext>?) {
    let mouseTypes: [CGEventType] = [
      .mouseMoved, .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
      .otherMouseDown, .otherMouseUp, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
      .scrollWheel,
    ]
    let allTypes = mouseTypes + [.keyDown, .keyUp, .flagsChanged]
    let allMask = Self.eventMask(allTypes)
    let mouseMask = Self.eventMask(mouseTypes)

    let ctx = TapContext(monitor: self)
    let retained = Unmanaged.passRetained(ctx)
    let callback: CGEventTapCallBack = { _, type, event, refcon in
      guard let refcon = refcon else { return Unmanaged.passUnretained(event) }
      let ctx = Unmanaged<TapContext>.fromOpaque(refcon).takeUnretainedValue()
      if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let port = ctx.tapPort {
          CGEvent.tapEnable(tap: port, enable: true)
        }
        return Unmanaged.passUnretained(event)
      }
      ctx.monitor?.recordEvent(type, event: event)
      return Unmanaged.passUnretained(event)
    }

    var port: CFMachPort?
    var chosenMode = "hidFallback"
    if CGPreflightListenEventAccess() {
      port = CGEvent.tapCreate(
        tap: .cgSessionEventTap,
        place: .tailAppendEventTap,
        options: .listenOnly,
        eventsOfInterest: allMask,
        callback: callback,
        userInfo: retained.toOpaque()
      )
      if port != nil { chosenMode = "listenOnly" }
    } else if AXIsProcessTrusted() {
      port = CGEvent.tapCreate(
        tap: .cgSessionEventTap,
        place: .tailAppendEventTap,
        options: .defaultTap,
        eventsOfInterest: allMask,
        callback: callback,
        userInfo: retained.toOpaque()
      )
      if port != nil {
        chosenMode = "defaultTap"
      } else {
        port = CGEvent.tapCreate(
          tap: .cgSessionEventTap,
          place: .tailAppendEventTap,
          options: .listenOnly,
          eventsOfInterest: mouseMask,
          callback: callback,
          userInfo: retained.toOpaque()
        )
        if port != nil { chosenMode = "mouseOnly" }
      }
    }

    if let port = port {
      ctx.tapPort = port
      return (port, chosenMode, retained)
    }
    retained.release()
    return (nil, "hidFallback", nil)
  }

  private func runTapThread(ready: DispatchSemaphore) {
    let (createdPort, chosenMode, retainedCtx) = createTap()
    guard let port = createdPort, let retained = retainedCtx else {
      lock.lock()
      if running { tapMode = "hidFallback" }
      lock.unlock()
      ready.signal()
      return
    }

    let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
    let runLoop = CFRunLoopGetCurrent()
    var shouldRun = false
    lock.lock()
    if running && refCount > 0 {
      tapPort = port
      tapRunLoop = runLoop
      tapMode = chosenMode
      shouldRun = true
    }
    lock.unlock()

    guard shouldRun, let source = source else {
      CGEvent.tapEnable(tap: port, enable: false)
      CFMachPortInvalidate(port)
      retained.takeUnretainedValue().tapPort = nil
      retained.release()
      ready.signal()
      return
    }

    CFRunLoopAddSource(runLoop, source, .commonModes)
    CGEvent.tapEnable(tap: port, enable: true)
    ready.signal()

    CFRunLoopRun()

    CGEvent.tapEnable(tap: port, enable: false)
    CFRunLoopRemoveSource(runLoop, source, .commonModes)
    CFMachPortInvalidate(port)
    retained.takeUnretainedValue().tapPort = nil
    retained.release()
    lock.lock()
    if let existing = tapPort, CFEqual(existing, port) { tapPort = nil }
    if let existing = tapRunLoop, CFEqual(existing, runLoop) { tapRunLoop = nil }
    lock.unlock()
  }
}
