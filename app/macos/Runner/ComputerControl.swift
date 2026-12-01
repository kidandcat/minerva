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
///   elementAt {x, y}                        -> {line, app, pid}  (nil when nothing is there)
///   click {index? | x, y, button, count, modifiers?} -> String  (button: left, right, middle; count 1-3)
///   move {index? | x, y}                    -> String
///   drag {x, y, toX, toY, modifiers?}       -> String
///   type {text, index?}                     -> String
///   key {combo, repeat?}                    -> String
///   scroll {dx, dy, x?, y?, modifiers?}     -> String
///   open {target}                           -> String
///   activate {pid}                          -> String
///
/// modifiers is a combo of modifier keys such as "cmd" or "cmd+shift", held during the action.
final class ComputerControl: NSObject {
  private let channel: FlutterMethodChannel?
  /// AX and event work runs here, off the main thread; it also guards [cache].
  private let queue = DispatchQueue(label: "minerva.computer")
  /// Elements of the last `tree`, by the index printed next to them.
  private var cache: [Int: AXUIElement] = [:]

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
    switch method {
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
      return try elementAt(CGPoint(x: x, y: y))
    case "click":
      let button: CGMouseButton = str("button") == "right" ? .right : str("button") == "middle" ? .center : .left
      let count = max(1, min(3, int("count") ?? 1))
      let flags = try modifiers(str("modifiers"))
      if let index = int("index") { return try click(index: index, button: button, count: count, flags: flags) }
      guard let x = num("x"), let y = num("y") else { throw ComputerError.badArgs("index or x,y is required") }
      return try click(at: CGPoint(x: x, y: y), button: button, count: count, flags: flags)
    case "move":
      if let index = int("index") { return try move(index: index) }
      guard let x = num("x"), let y = num("y") else { throw ComputerError.badArgs("index or x,y is required") }
      return try move(to: CGPoint(x: x, y: y))
    case "drag":
      guard let x = num("x"), let y = num("y"), let toX = num("toX"), let toY = num("toY") else {
        throw ComputerError.badArgs("x, y, toX and toY are required")
      }
      return try drag(from: CGPoint(x: x, y: y), to: CGPoint(x: toX, y: toY), flags: try modifiers(str("modifiers")))
    case "type":
      guard let text = str("text") else { throw ComputerError.badArgs("text is required") }
      return try type(text, index: int("index"))
    case "key":
      guard let combo = str("combo") else { throw ComputerError.badArgs("combo is required") }
      return try key(combo, repeat: max(1, min(50, int("repeat") ?? 1)))
    case "scroll":
      var at: CGPoint?
      if let x = num("x"), let y = num("y") { at = CGPoint(x: x, y: y) }
      return try scroll(dx: int("dx") ?? 0, dy: int("dy") ?? 0, at: at, flags: try modifiers(str("modifiers")))
    case "open":
      guard let target = str("target"), !target.isEmpty else { throw ComputerError.badArgs("target is required") }
      return try open(target)
    case "activate":
      guard let pid = int("pid") else { throw ComputerError.badArgs("pid is required") }
      return try activate(pid_t(pid))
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

  /// The app the user is working in: the frontmost one, or, when Minerva itself is in front, the
  /// owner of the topmost window of another regular app.
  private func targetPid() -> pid_t? {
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
    var lines = ["\(name) window \"\(Self.clip(top.title))\"" + (region == nil ? "" : ", region only")]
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

  func elementAt(_ p: CGPoint) throws -> [String: Any]? {
    try requireAccessibility()
    guard let found = element(at: p) else { return nil }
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
  /// first. Its window is raised when another window of the app is in front of it.
  private func aim(_ el: AXUIElement) throws -> (point: CGPoint?, web: Bool, ancestors: [AXUIElement]) {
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
        if AXUIElementCopyAttributeValue(current, kAXMainAttribute as CFString, &main) == .success,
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
  /// or one of its [ancestors], or when the AX API cannot tell).
  private func covering(_ el: AXUIElement, at p: CGPoint, ancestors: [AXUIElement]) -> AXUIElement? {
    guard let hit = element(at: p)?.0 else { return nil }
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

  // MARK: - Mouse

  /// Clicks element [index] of the last tree with a real click inside the part of it that shows,
  /// after bringing its app and window to the front, as a hand would. Web pages (Chrome, Safari,
  /// Electron apps) only run their handlers on real mouse events: AXPress there often reports
  /// success while nothing happens. Only a plain left click on a native button, link, checkbox…
  /// that something else covers (or that is out of sight) is an AXPress instead.
  func click(index: Int, button: CGMouseButton, count: Int, flags: CGEventFlags = []) throws -> String {
    try requireAccessibility()
    let el = try cached(index)
    let n = read(el)
    var pid: pid_t = 0
    AXUIElementGetPid(el, &pid)
    bringToFront(pid)
    let aimed = try aim(el)
    let blocker = aimed.point.flatMap { covering(el, at: $0, ancestors: aimed.ancestors) }
    if aimed.point == nil || blocker != nil, !aimed.web, button == .left, count == 1, flags.isEmpty,
      Self.pressableRoles.contains(n.role)
    {
      // Pressed directly, but the pointer still goes there first.
      if let p = aimed.point { try passingThroughOwnWindows { glide(to: p) } }
      if AXUIElementPerformAction(el, kAXPressAction as CFString) == .success {
        return "pressed [\(index)] \(Self.describe(n))"
      }
    }
    guard let p = aimed.point else { throw Self.outOfSight(index) }
    try postClick(at: p, button: button, count: count, flags: flags)
    // On a line of its own (labels never hold one), so Dart can pass it on after its own line.
    let on = blocker.map { "\n\(Self.describe(read($0))) was on top of it there" } ?? ""
    return "clicked [\(index)] \(Self.describe(n))\(on)"
  }

  func click(at p: CGPoint, button: CGMouseButton, count: Int, flags: CGEventFlags = []) throws -> String {
    try requireAccessibility()
    // A click on a background window often only activates it; bring its app to front first.
    let hit = element(at: p)
    if let pid = hit?.1 { bringToFront(pid) }
    // A few points off, as a hand lands, but never off the element there.
    let frame = hit.map { read($0.0).frame }
    try postClick(at: Self.landing(near: p, in: frame), button: button, count: count, flags: flags)
    return "clicked at (\(Int(p.x)),\(Int(p.y)))"
  }

  private func postClick(at p: CGPoint, button: CGMouseButton, count: Int, flags: CGEventFlags) throws {
    let src = CGEventSource(stateID: .combinedSessionState)
    let (down, up): (CGEventType, CGEventType) =
      switch button {
      case .right: (.rightMouseDown, .rightMouseUp)
      case .center: (.otherMouseDown, .otherMouseUp)
      default: (.leftMouseDown, .leftMouseUp)
      }
    try passingThroughOwnWindows {
      glide(to: p)
      usleep(UInt32.random(in: 30_000...70_000))
      try holding(flags) {
        for i in 1...count {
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

  /// Moves the pointer onto element [index] of the last tree and leaves it there.
  func move(index: Int) throws -> String {
    try requireAccessibility()
    let el = try cached(index)
    var pid: pid_t = 0
    AXUIElementGetPid(el, &pid)
    bringToFront(pid)
    let p = try target(el, index)
    try passingThroughOwnWindows { glide(to: p) }
    return "moved the pointer to [\(index)] \(Self.describe(read(el)))"
  }

  /// Moves the pointer there and leaves it (hover: tooltips, menus that open on hover).
  func move(to p: CGPoint) throws -> String {
    try requireAccessibility()
    try passingThroughOwnWindows { glide(to: p) }
    return "moved the pointer to (\(Int(p.x)),\(Int(p.y)))"
  }

  /// Presses the left button at [start], glides to [end] with it held, and lets go there.
  func drag(from start: CGPoint, to end: CGPoint, flags: CGEventFlags = []) throws -> String {
    try requireAccessibility()
    let src = CGEventSource(stateID: .combinedSessionState)
    func post(_ type: CGEventType, _ p: CGPoint) throws {
      guard let e = CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: p, mouseButton: .left)
      else { throw ComputerError(code: "event", message: "Could not create a mouse event") }
      e.flags = flags
      Self.post(e)
    }
    try passingThroughOwnWindows {
      glide(to: start)
      usleep(UInt32.random(in: 30_000...70_000))
      try holding(flags) {
        try post(.leftMouseDown, start)
        // Apps start a drag only once the pointer moves a little after the press.
        usleep(120_000)
        glide(to: end, dragging: flags)
        usleep(120_000)
        try post(.leftMouseUp, end)
      }
    }
    return "dragged from (\(Int(start.x)),\(Int(start.y))) to (\(Int(end.x)),\(Int(end.y)))"
  }

  /// Moves the pointer to [end] as a hand would instead of jumping there: along a slightly curved
  /// path (a quadratic Bézier with its control point off to a random side), speeding up and then
  /// slowing down, with a small wobble and uneven steps, in 150–400 ms depending on the distance.
  /// Runs inside [passingThroughOwnWindows], so the moves never reach Minerva's own windows. With
  /// [dragging] (the modifier flags held), the left button is down: the moves are drags.
  private func glide(to end: CGPoint, dragging: CGEventFlags? = nil) {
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
    guard distance >= 3 else { return move(to: end) }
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

  func scroll(dx: Int, dy: Int, at p: CGPoint?, flags: CGEventFlags = []) throws -> String {
    try requireAccessibility()
    let src = CGEventSource(stateID: .combinedSessionState)
    let over = p.map { p in Self.landing(near: p, in: element(at: p).map { read($0.0).frame }) }
    try passingThroughOwnWindows {
      if let over = over {
        glide(to: over)
        usleep(UInt32.random(in: 30_000...60_000))
      }
      try holding(flags) {
        // dy > 0 scrolls down (content moves up), dx > 0 scrolls right. Send it in small steps so
        // apps that ignore large deltas still move.
        let steps = max(abs(dx), abs(dy), 1)
        let sx = dx == 0 ? 0 : -dx.signum(), sy = dy == 0 ? 0 : -dy.signum()
        for i in 0..<steps {
          let wy = Int32(i < abs(dy) ? sy : 0), wx = Int32(i < abs(dx) ? sx : 0)
          guard let e = CGEvent(scrollWheelEvent2Source: src, units: .line, wheelCount: 2, wheel1: wy, wheel2: wx, wheel3: 0)
          else { throw ComputerError(code: "event", message: "Could not create a scroll event") }
          e.flags = flags
          Self.post(e)
          usleep(8_000)
        }
      }
    }
    return "scrolled dx=\(dx) dy=\(dy)" + (p.map { " at (\(Int($0.x)),\(Int($0.y)))" } ?? "")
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
  /// else by clicking it).
  func type(_ text: String, index: Int? = nil) throws -> String {
    try requireAccessibility()
    var prefix = ""
    if let index = index {
      let el = try cached(index)
      var pid: pid_t = 0
      AXUIElementGetPid(el, &pid)
      bringToFront(pid)
      let ok = AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success
      var focused: CFTypeRef?
      let isFocused = AXUIElementCopyAttributeValue(el, kAXFocusedAttribute as CFString, &focused) == .success
        && (focused as? Bool ?? false)
      if !ok || !isFocused { try postClick(at: try target(el, index), button: .left, count: 1, flags: []) }
      usleep(100_000)
      prefix = "focused [\(index)], "
    }
    let src = CGEventSource(stateID: .combinedSessionState)
    var chunk: [UniChar] = []
    func flush() {
      guard !chunk.isEmpty else { return }
      for down in [true, false] {
        let e = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: down)
        e?.flags = []
        chunk.withUnsafeBufferPointer { e?.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress) }
        Self.post(e)
      }
      chunk.removeAll()
      usleep(8_000)
    }
    for ch in text {
      if ch == "\n" || ch == "\r\n" {
        flush()
        try postKey(CGKeyCode(kVK_Return), flags: [])
        continue
      }
      let units = Array(String(ch).utf16)
      if chunk.count + units.count > 16 { flush() }
      chunk.append(contentsOf: units)
    }
    flush()
    return prefix + "typed \(text.count) characters"
  }

  func key(_ combo: String, repeat times: Int = 1) throws -> String {
    try requireAccessibility()
    let (code, flags) = try Self.parse(combo)
    guard let code = code else { throw ComputerError.badArgs("No key in \"\(combo)\"") }
    for i in 0..<times {
      if i > 0 { usleep(30_000) }
      try postKey(code, flags: flags)
    }
    return times == 1 ? "pressed \(combo)" : "pressed \(combo) \(times) times"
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
    for k in keys { post(k, down: true) }
    defer { for k in keys.reversed() { post(k, down: false) } }
    try body()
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

  func open(_ target: String) throws -> String {
    let ws = NSWorkspace.shared
    let t = target.trimmingCharacters(in: .whitespacesAndNewlines)
    if let url = URL(string: t), let scheme = url.scheme, scheme.count > 1, !t.hasPrefix("/") {
      guard ws.open(url) else { throw ComputerError(code: "open", message: "Nothing could open \(t)") }
      return "opened \(t)"
    }
    if t.hasPrefix("/") || t.hasPrefix("~") {
      let path = (t as NSString).expandingTildeInPath
      guard FileManager.default.fileExists(atPath: path) else {
        throw ComputerError(code: "not_found", message: "No such file: \(path)")
      }
      if path.hasSuffix(".app") { return try launch(URL(fileURLWithPath: path)) }
      guard ws.open(URL(fileURLWithPath: path)) else { throw ComputerError(code: "open", message: "Could not open \(path)") }
      return "opened \(path)"
    }
    if let url = ws.urlForApplication(withBundleIdentifier: t) { return try launch(url) }
    if let url = Self.findApp(named: t) { return try launch(url) }
    // A bare domain such as "elpais.com".
    if !t.contains(" "), t.contains("."), let url = URL(string: "https://" + t), url.host != nil {
      guard ws.open(url) else { throw ComputerError(code: "open", message: "Nothing could open \(t)") }
      return "opened https://\(t)"
    }
    throw ComputerError(code: "not_found", message: "No app, URL or file matches \"\(t)\"")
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

  private func launch(_ url: URL) throws -> String {
    let config = NSWorkspace.OpenConfiguration()
    config.activates = true
    let done = DispatchSemaphore(value: 0)
    var failure: Error?
    var name = url.deletingPathExtension().lastPathComponent
    NSWorkspace.shared.openApplication(at: url, configuration: config) { app, error in
      failure = error
      if let n = app?.localizedName { name = n }
      done.signal()
    }
    if done.wait(timeout: .now() + 15) == .timedOut { return "launching \(name)" }
    if let e = failure { throw ComputerError(code: "open", message: "Could not open \(name): \(e.localizedDescription)") }
    return "opened \(name)"
  }

  func activate(_ pid: pid_t) throws -> String {
    guard NSRunningApplication(processIdentifier: pid) != nil else {
      throw ComputerError(code: "not_found", message: "No running app with pid \(pid)")
    }
    bringToFront(pid)
    return "activated \(appName(pid))"
  }

  /// Makes [pid] the frontmost app (no-op when it already is, or when it is Minerva itself).
  private func bringToFront(_ pid: pid_t) {
    guard pid > 0, pid != Self.ownPid, NSWorkspace.shared.frontmostApplication?.processIdentifier != pid,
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

  static func badArgs(_ message: String) -> ComputerError { ComputerError(code: "bad_args", message: message) }
}
