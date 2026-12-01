import Cocoa
import QuartzCore

/// Where a computer-use worker acts in the background: a small violet pointer of Minerva's own
/// that glides to each target and pulses on a click, so the user sees the work without losing
/// their mouse (design §3.5 "Background input"). It is a click-through panel above every
/// window; screenshots leave it out (they leave out all of Minerva's windows). It fades out a
/// moment after the last action.
final class GhostCursor {
  static let shared = GhostCursor()

  private var panel: NSPanel?
  private var arrow: CAShapeLayer?
  private var hide: DispatchWorkItem?

  /// Size of the panel; the arrow's tip sits at [tip] inside it (top-left origin).
  private static let side: CGFloat = 44
  private static let tip = CGPoint(x: 14, y: 14)
  private static let color = NSColor(srgbRed: 0.55, green: 0.36, blue: 0.96, alpha: 1)

  /// Moves the ghost to [p] (global screen points, top-left origin) and pulses when [click].
  /// Safe from any thread.
  func show(at p: CGPoint, click: Bool = false) {
    DispatchQueue.main.async { self.place(p, click: click) }
  }

  private func place(_ p: CGPoint, click: Bool) {
    let panel = self.panel ?? make()
    // Cocoa's screen coordinates start at the bottom-left of the main display.
    let top = NSScreen.screens.first?.frame.maxY ?? 0
    let origin = NSPoint(x: p.x - Self.tip.x, y: top - p.y - (Self.side - Self.tip.y))
    let frame = NSRect(origin: origin, size: NSSize(width: Self.side, height: Self.side))
    let gliding = panel.isVisible && panel.alphaValue > 0.5
    if gliding {
      NSAnimationContext.runAnimationGroup { ctx in
        ctx.duration = 0.22
        ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        panel.animator().setFrame(frame, display: true)
      }
    } else {
      panel.setFrame(frame, display: true)
    }
    panel.alphaValue = 1
    panel.orderFrontRegardless()
    if click { pulse(after: gliding ? 0.22 : 0) }
    hide?.cancel()
    let work = DispatchWorkItem { [weak self] in
      guard let panel = self?.panel else { return }
      NSAnimationContext.runAnimationGroup({ $0.duration = 0.4; panel.animator().alphaValue = 0 }) {
        if panel.alphaValue == 0 { panel.orderOut(nil) }
      }
    }
    hide = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
  }

  /// A ring that grows from the tip and fades, as a click lands.
  private func pulse(after delay: TimeInterval) {
    guard let layer = panel?.contentView?.layer else { return }
    let ring = CAShapeLayer()
    let r: CGFloat = 12
    // Layer coordinates start at the bottom-left of the panel.
    let center = CGPoint(x: Self.tip.x, y: Self.side - Self.tip.y)
    ring.frame = CGRect(x: center.x - r, y: center.y - r, width: 2 * r, height: 2 * r)
    ring.path = CGPath(ellipseIn: CGRect(x: 0, y: 0, width: 2 * r, height: 2 * r), transform: nil)
    ring.fillColor = Self.color.withAlphaComponent(0.25).cgColor
    ring.strokeColor = Self.color.cgColor
    ring.lineWidth = 2
    ring.opacity = 0
    layer.insertSublayer(ring, below: arrow)
    let grow = CABasicAnimation(keyPath: "transform.scale")
    grow.fromValue = 0.3
    grow.toValue = 1.0
    let fade = CABasicAnimation(keyPath: "opacity")
    fade.fromValue = 1
    fade.toValue = 0
    let group = CAAnimationGroup()
    group.animations = [grow, fade]
    group.duration = 0.45
    group.beginTime = CACurrentMediaTime() + delay
    group.timingFunction = CAMediaTimingFunction(name: .easeOut)
    ring.add(group, forKey: "pulse")
    DispatchQueue.main.asyncAfter(deadline: .now() + delay + 0.5) { ring.removeFromSuperlayer() }
  }

  private func make() -> NSPanel {
    let panel = NSPanel(
      contentRect: NSRect(x: 0, y: 0, width: Self.side, height: Self.side),
      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    panel.isOpaque = false
    panel.backgroundColor = .clear
    panel.hasShadow = false
    panel.ignoresMouseEvents = true
    panel.level = .screenSaver
    panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    panel.isReleasedWhenClosed = false
    panel.hidesOnDeactivate = false
    let view = NSView(frame: NSRect(x: 0, y: 0, width: Self.side, height: Self.side))
    view.wantsLayer = true
    // The classic arrow, tip at [tip] (drawn in layer coordinates, y up).
    let t = CGPoint(x: Self.tip.x, y: Self.side - Self.tip.y)
    let path = CGMutablePath()
    path.move(to: t)
    path.addLine(to: CGPoint(x: t.x, y: t.y - 17))
    path.addLine(to: CGPoint(x: t.x + 4.2, y: t.y - 13.2))
    path.addLine(to: CGPoint(x: t.x + 7, y: t.y - 19.5))
    path.addLine(to: CGPoint(x: t.x + 9.6, y: t.y - 18.4))
    path.addLine(to: CGPoint(x: t.x + 6.9, y: t.y - 12.2))
    path.addLine(to: CGPoint(x: t.x + 12.2, y: t.y - 12.2))
    path.closeSubpath()
    let arrow = CAShapeLayer()
    arrow.path = path
    arrow.fillColor = Self.color.cgColor
    arrow.strokeColor = NSColor.white.cgColor
    arrow.lineWidth = 1.4
    arrow.lineJoin = .round
    arrow.shadowColor = NSColor.black.cgColor
    arrow.shadowOpacity = 0.35
    arrow.shadowRadius = 2
    arrow.shadowOffset = CGSize(width: 0, height: -1)
    view.layer?.addSublayer(arrow)
    panel.contentView = view
    self.panel = panel
    self.arrow = arrow
    return panel
  }
}
