// The strip panel, the view that draws the icons, and the tooltip.
//
// One view draws every icon and tracks the pointer itself (a single tracking
// area with mouse-moved events), so hover and clicks always match the icon
// under the pointer, even right after the icons were re-laid out.
//
// What the drawing says:
// - the front window: a filled pill and a short white bar under it;
// - the icon under the pointer: a thin ring (around the whole icon, or around
//   one site icon of a browser window, since each opens its own tab);
// - a browser window's site icons share one faint pill, as one window; the
//   active tab's icon is at full strength, the others are lighter;
// - a minimised window, or a window of a hidden app: a faded icon;
// - "+3": windows the bar has no room for, listed on a click.

import AppKit

let stripLevel = NSWindow.Level(rawValue: 26)    // above MenuBarAgent (25) and the menu bar (24)
let tooltipLevel = NSWindow.Level(rawValue: 26)
let iconSize: CGFloat = 20
let slotWidth: CGFloat = 30
/// The narrowest an app icon's slot gets on a full bar: less padding, the
/// icon keeps its 20 pt.
let minSlotWidth: CGFloat = 24
let groupGap: CGFloat = 6
let leadingInset: CGFloat = 14
/// Browser windows show one site icon per site, smaller than app icons
/// (site icons fill their square; app icons have a margin built in), as many
/// as the bar has room for, up to `maxTabIcons`, and a "+5" for the tabs
/// left out.
let tabIconSize: CGFloat = 16
let tabIconGap: CGFloat = 3
let tabMoreWidth: CGFloat = 16
let maxTabIcons = 8
/// The "+3" button for the windows that don't fit, and the gap before it.
let overflowWidth: CGFloat = 30
let overflowGap: CGFloat = 4

/// The width of a browser pill with room for `places` site icons (the
/// "+5" takes one place).
func tabSlotWidth(_ places: Int) -> CGFloat {
    places <= 1 ? slotWidth : CGFloat(places) * tabIconSize + CGFloat(places - 1) * tabIconGap + 12
}

/// Why a window is drawn faded: it is minimised, or its app is hidden. A
/// click brings it back.
enum Parked: String { case minimized, hidden }

struct WinInfo: Equatable {
    let id: CGWindowID
    let pid: pid_t
    let appName: String
    let appKey: String
    let display: CGDirectDisplayID
    var parked: Parked? = nil
}

/// The tabs one of a browser window's site icons stands for.
struct TabRef: Equatable {
    /// The tab a click opens, 1-based, as in AppleScript.
    let index: Int
    /// Whether the active tab is among them.
    let active: Bool
    /// How many tabs share the icon; more than one draws a count on it.
    let count: Int
}

struct Slot {
    let info: WinInfo
    let frame: NSRect     // in the strip view
    /// The app's icon, or a browser window's site icons.
    let icons: [NSImage]
    /// One per icon when they are site icons; empty for an app icon.
    let tabs: [TabRef]
    /// How many tabs no icon stands for: drawn as "+5" after the icons,
    /// which lists the window's tabs. 0 for none.
    var moreTabs: Int = 0
    /// How many places a browser pill is wide enough for: its site icons
    /// and the "+5", if there is one.
    var places: Int = 0
    /// Changes whenever the icons do, so the view knows to redraw.
    let iconKey: String

    var isTabs: Bool { !tabs.isEmpty }
    /// The part number of the "+5", after the icons'.
    var morePart: Int? { moreTabs > 0 ? icons.count : nil }
    /// Whether hover and clicks tell the site icons apart.
    var hasParts: Bool { tabs.count > 1 || moreTabs > 0 }

    /// Where each icon is drawn, then the "+5" if there is one. A browser
    /// pill fills from its left; a single icon sits in the middle.
    var partRects: [NSRect] {
        let side = min(isTabs ? tabIconSize : iconSize, frame.width - 6)
        let count = CGFloat(icons.count)
        let more = moreTabs > 0 ? tabMoreWidth : 0
        let items = count + (moreTabs > 0 ? 1 : 0)
        let total = count * side + more + max(0, items - 1) * tabIconGap
        var x = isTabs && max(Int(items), places) > 1 ? frame.minX + 6 : frame.midX - total / 2
        var rects = icons.map { _ -> NSRect in
            defer { x += side + tabIconGap }
            return NSRect(x: x, y: frame.midY - side / 2, width: side, height: side)
        }
        if moreTabs > 0 { rects.append(NSRect(x: x, y: frame.midY - side / 2, width: more, height: side)) }
        return rects
    }

    var iconRects: [NSRect] { Array(partRects.prefix(icons.count)) }

    /// Which site icon (or the "+5") a point over the slot belongs to (the
    /// slot splits halfway between neighbours); nil for an app icon.
    func part(at x: CGFloat) -> Int? {
        guard hasParts else { return tabs.isEmpty ? nil : 0 }
        let rects = partRects
        for i in 0..<(rects.count - 1) where x < (rects[i].maxX + rects[i + 1].minX) / 2 { return i }
        return rects.count - 1
    }
}

/// What the pointer is over.
enum Target: Equatable {
    /// A window's icon; `part` is the site icon, for a browser window.
    case window(CGWindowID, part: Int?)
    /// The "+3" button.
    case overflow
}

final class StripPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

protocol StripViewDelegate: AnyObject {
    func hoverChanged(to target: Target?, in view: StripView)
    /// A press on an icon: the window comes forward at once.
    func clicked(_ slot: Slot, part: Int?, in view: StripView)
    /// The press ended without a drag: a tab switch happens now.
    func released(_ slot: Slot, part: Int?, in view: StripView)
    /// A click on the bar's empty part, before or after the icons.
    func emptyClicked(in view: StripView)
    /// The pointer left the bar.
    func pointerLeft(_ view: StripView)
    func overflowClicked(in view: StripView)
    /// A right-click or Control-click; `slot` is nil on the bar's empty part.
    func menuRequested(for slot: Slot?, part: Int?, in view: StripView)
    /// An icon was dragged: its app's icons go before `other`'s (nil: last).
    func moveApp(_ key: String, before other: String?, in view: StripView)
    func accessibilityLabel(for slot: Slot, part: Int?) -> String
}

final class StripView: NSView {
    weak var delegate: StripViewDelegate?
    let display: CGDirectDisplayID

    private(set) var slots: [Slot] = []
    private(set) var frontID: CGWindowID?
    private(set) var hovered: Target?
    /// The "+3" button: how many windows it lists, and where it is.
    private(set) var overflow: (count: Int, frame: NSRect)?

    var hoveredID: CGWindowID? {
        if case .window(let id, _)? = hovered { return id }
        return nil
    }

    /// The desktop-switch slide: layers over the drawing while it runs.
    private var slideLayers: [CALayer] = []
    private var slideSeq = 0

    /// Dragging an icon moves its app along the bar. The press still brings
    /// the window forward at once, as a click does.
    private struct Drag { let key: String; var dx: CGFloat; var before: String? }
    private var drag: Drag?
    private var press: (point: NSPoint, slot: Slot?)?

    /// One button per icon (per site icon for browser windows) for VoiceOver.
    private var axElements: [StripElement] = []

    init(frame: NSRect, display: CGDirectDisplayID) {
        self.display = display
        super.init(frame: frame)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError("not used") }

    /// `slide` is +1 or -1 when a desktop switch brought these slots (+1: the
    /// new desktop is further right). Returns whether the icons slid.
    @discardableResult
    func update(slots: [Slot], front: CGWindowID?, overflow: (count: Int, frame: NSRect)?, slide: Int = 0) -> Bool {
        let newWindows = slots.map(\.info.id) != self.slots.map(\.info.id)
        let changed = newWindows || slots.map(\.frame) != self.slots.map(\.frame) || front != frontID
            || slots.map(\.iconKey) != self.slots.map(\.iconKey) || slots.map(\.info.parked) != self.slots.map(\.info.parked)
            || overflow?.count != self.overflow?.count || overflow?.frame != self.overflow?.frame
        let before = slide != 0 && newWindows ? image() : nil
        self.slots = slots
        frontID = front
        self.overflow = overflow
        if let d = drag, !slots.contains(where: { $0.info.appKey == d.key }) { drag = nil }
        if changed {
            needsDisplay = true
            rebuildAccessibility()
        }
        followPointer()
        if let before { return slideIn(from: before, direction: slide) }
        // A change during a slide (the front window settling): show it in
        // the arriving icons.
        if changed, let arriving = slideLayers.last {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            arriving.contents = image()
            CATransaction.commit()
        }
        return false
    }

    /// The old icons drift toward the side the old desktop left by while
    /// the new ones fade in from the other side, in a quarter second (a
    /// plain crossfade with Reduce Motion). Two snapshots the window server
    /// animates: nothing here runs per frame.
    private func slideIn(from old: CGImage, direction: Int) -> Bool {
        endSlide()
        guard let host = layer, let new = image() else { return false }
        let scale = window?.backingScaleFactor ?? 2
        let shift = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 24 * CGFloat(direction)
        func plate(_ image: CGImage?, dx: CGFloat) -> CALayer {
            let l = CALayer()
            l.frame = host.bounds.offsetBy(dx: dx, dy: 0)
            l.contents = image
            l.contentsScale = scale
            l.backgroundColor = NSColor.black.cgColor
            return l
        }
        // The first plate hides the live drawing (already the new icons)
        // until the end; the old icons end up `shift` toward the old side.
        let layers = [plate(nil, dx: 0), plate(old, dx: -shift), plate(new, dx: 0)]
        slideSeq += 1
        let seq = slideSeq
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [weak self] in
            if self?.slideSeq == seq { self?.endSlide() }
        }
        layers.forEach(host.addSublayer)
        slideLayers = layers
        func animate(_ l: CALayer, _ key: String, from: CGFloat, to: CGFloat) {
            let a = CABasicAnimation(keyPath: key)
            a.fromValue = from
            a.toValue = to
            a.duration = 0.24
            a.timingFunction = CAMediaTimingFunction(name: .easeOut)
            l.add(a, forKey: key)
        }
        animate(layers[1], "position.x", from: host.bounds.midX, to: host.bounds.midX - shift)
        animate(layers[2], "position.x", from: host.bounds.midX + shift, to: host.bounds.midX)
        animate(layers[2], "opacity", from: 0, to: 1)
        CATransaction.commit()
        return true
    }

    private func endSlide() {
        guard !slideLayers.isEmpty else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        slideLayers.forEach { $0.removeFromSuperlayer() }
        CATransaction.commit()
        slideLayers = []
    }

    /// What the strip shows now, drawn into a bitmap; nil while it's hidden.
    private func image() -> CGImage? {
        guard let window, window.isVisible, window.alphaValue > 0, !bounds.isEmpty, let rep = bitmapImageRepForCachingDisplay(in: bounds) else { return nil }
        cacheDisplay(in: bounds, to: rep)
        return rep.cgImage
    }

    func setFront(_ id: CGWindowID?) {
        guard id != frontID else { return }
        frontID = id
        needsDisplay = true
    }

    /// Re-derives the hovered icon from where the pointer really is, so a
    /// re-layout under a resting pointer updates hover and tooltip at once.
    func followPointer() {
        guard drag == nil else { return }
        // A strip hidden for a full-screen app (or while the menus show) has
        // no hover: its tooltip would show over whatever is there.
        guard let window, window.isVisible, window.alphaValue > 0, !window.ignoresMouseEvents else { setHover(nil); return }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        setHover(bounds.contains(point) ? target(at: point) : nil)
    }

    func slot(at point: NSPoint) -> Slot? {
        slots.first { point.x >= $0.frame.minX && point.x < $0.frame.maxX }
    }

    func slot(_ id: CGWindowID) -> Slot? { slots.first { $0.info.id == id } }

    func target(at point: NSPoint) -> Target? {
        if let o = overflow, point.x >= o.frame.minX, point.x < o.frame.maxX { return .overflow }
        guard let slot = slot(at: point) else { return nil }
        return .window(slot.info.id, part: slot.part(at: point.x))
    }

    private func setHover(_ target: Target?) {
        guard target != hovered else { return }
        hovered = target
        needsDisplay = true
        delegate?.hoverChanged(to: target, in: self)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds,
                                       options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                                       owner: self))
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseEntered(with event: NSEvent) { if drag == nil { setHover(target(at: convert(event.locationInWindow, from: nil))) } }
    override func mouseMoved(with event: NSEvent) { if drag == nil { setHover(target(at: convert(event.locationInWindow, from: nil))) } }
    override func mouseExited(with event: NSEvent) {
        if drag == nil { setHover(nil) }
        delegate?.pointerLeft(self)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        Log.debug("click", "mouseDown at x=\(Int(point.x)) on display \(display)")
        if event.modifierFlags.contains(.control) { requestMenu(at: point); return }
        press = (point, slot(at: point))
        drag = nil
        switch target(at: point) {
        case .overflow?: delegate?.overflowClicked(in: self)
        case .window(_, let part)?: if let slot = press?.slot { delegate?.clicked(slot, part: part, in: self) }
        case nil:
            // Before the first icon or after the last: not the small gaps
            // between apps, where a click aimed at an icon can land.
            let start = slots.first?.frame.minX ?? .infinity
            let end = max(slots.last?.frame.maxX ?? 0, overflow?.frame.maxX ?? 0)
            if point.x < start || point.x >= end { delegate?.emptyClicked(in: self) }
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let press, let slot = press.slot else { return }
        let point = convert(event.locationInWindow, from: nil)
        if drag == nil {
            guard abs(point.x - press.point.x) > 5, Set(slots.map(\.info.appKey)).count > 1 else { return }
            drag = Drag(key: slot.info.appKey, dx: 0, before: nil)
            setHover(nil)
        }
        drag?.dx = point.x - press.point.x
        drag?.before = groups().filter { $0.key != slot.info.appKey }.first { $0.frame.midX > point.x }?.key
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        let pressed = press
        press = nil
        guard let d = drag else {
            if let p = pressed, let slot = p.slot, let now = self.slot(slot.info.id) {
                delegate?.released(now, part: now.part(at: p.point.x), in: self)
            }
            return
        }
        drag = nil
        needsDisplay = true
        delegate?.moveApp(d.key, before: d.before, in: self)
        followPointer()
    }

    override func rightMouseDown(with event: NSEvent) {
        requestMenu(at: convert(event.locationInWindow, from: nil))
    }

    private func requestMenu(at point: NSPoint) {
        let slot = slot(at: point)
        delegate?.menuRequested(for: slot, part: slot?.part(at: point.x), in: self)
    }

    /// The bar's apps in order, each with the frame around its icons.
    private func groups() -> [(key: String, frame: NSRect)] {
        var out: [(key: String, frame: NSRect)] = []
        for s in slots {
            if let last = out.last, last.key == s.info.appKey {
                out[out.count - 1].frame = last.frame.union(s.frame)
            } else {
                out.append((s.info.appKey, s.frame))
            }
        }
        return out
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        let start = uptimeNs()
        NSColor.black.setFill()
        bounds.fill()
        for slot in slots where slot.info.appKey != drag?.key { draw(slot, dx: 0, lifted: false) }
        if let o = overflow { drawOverflow(o) }
        if let d = drag {
            drawDropMarker(d)
            for slot in slots where slot.info.appKey == d.key { draw(slot, dx: d.dx, lifted: true) }
        }
        let took = msSince(start)
        if took >= 8 { Log.info("slow", "drawing \(slots.count) icons took \(ms(took))") }
    }

    private func draw(_ slot: Slot, dx: CGFloat, lifted: Bool) {
        let frame = slot.frame.offsetBy(dx: dx, dy: 0)
        let pill = frame.insetBy(dx: 2, dy: 3)
        let isFront = slot.info.id == frontID && slot.info.parked == nil
        let rects = slot.partRects.map { $0.offsetBy(dx: dx, dy: 0) }
        // In a pill of several sites, the active tab's site.
        let active = slot.tabs.count > 1 ? slot.tabs.firstIndex(where: \.active) : nil
        if isFront {
            // A browser pill stays darker, so its site icons (many drawn on
            // clear ground) keep their colour and contrast.
            NSColor.white.withAlphaComponent(slot.isTabs ? 0.1 : 0.22).setFill()
            NSBezierPath(roundedRect: pill, xRadius: 6, yRadius: 6).fill()
            // A short bar under the front window (under its active site, in
            // a browser pill), so it differs from the hovered icon by shape
            // and not only by shade.
            let mid = active.map { rects[$0].midX } ?? frame.midX
            NSColor.white.withAlphaComponent(0.9).setFill()
            NSBezierPath(roundedRect: NSRect(x: mid - 5, y: 0.5, width: 10, height: 2), xRadius: 1, yRadius: 1).fill()
        } else if slot.isTabs || lifted {
            NSColor.white.withAlphaComponent(0.06).setFill()
            NSBezierPath(roundedRect: pill, xRadius: 6, yRadius: 6).fill()
        }
        if let a = active, slot.info.parked == nil {
            // The active tab's site sits on its own backing, as a selected
            // tab does in a tab strip.
            let backing = NSRect(x: rects[a].midX - 10, y: rects[a].midY - 10, width: 20, height: 20)
            NSColor.white.withAlphaComponent(isFront ? 0.2 : 0.14).setFill()
            NSBezierPath(roundedRect: backing, xRadius: 4, yRadius: 4).fill()
        }
        if case .window(let id, let part)? = hovered, id == slot.info.id, !lifted {
            let onePart = slot.hasParts ? part : nil
            let ring = onePart.map { rects[$0].insetBy(dx: -3, dy: -3) } ?? pill
            let radius: CGFloat = onePart == nil ? 6 : 5
            let path = NSBezierPath(roundedRect: ring.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
            path.lineWidth = 1
            NSColor.white.withAlphaComponent(0.55).setStroke()
            path.stroke()
        }
        for (i, icon) in slot.icons.enumerated() {
            var alpha: CGFloat = 1
            // Site icons stay at full colour; the backing and the bar mark
            // the active one.
            if slot.info.parked != nil { alpha = 0.35 }
            if lifted { alpha *= 0.85 }
            if i < slot.tabs.count, slot.tabs[i].count > 1 {
                // Several tabs of one site: a small stack, inside the icon's
                // own square. The tooltip says how many.
                let r = rects[i]
                let back = NSBezierPath(roundedRect: NSRect(x: r.minX + 0.5, y: r.minY + 2.5, width: 13, height: 13), xRadius: 3, yRadius: 3)
                back.lineWidth = 1
                NSColor.white.withAlphaComponent(0.55 * alpha).setStroke()
                back.stroke()
                icon.draw(in: NSRect(x: r.minX + 2, y: r.minY, width: 14, height: 14), from: .zero, operation: .sourceOver, fraction: alpha)
            } else {
                icon.draw(in: rects[i], from: .zero, operation: .sourceOver, fraction: alpha)
            }
        }
        if let more = slot.morePart {
            let text = "+\(min(slot.moreTabs, 99))" as NSString
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 9, weight: .semibold),
                .foregroundColor: NSColor.white.withAlphaComponent(lifted ? 0.6 : 0.75),
            ]
            let size = text.size(withAttributes: attributes)
            let r = rects[more]
            text.draw(at: NSPoint(x: r.midX - size.width / 2, y: r.midY - size.height / 2), withAttributes: attributes)
        }
    }

    private func drawOverflow(_ o: (count: Int, frame: NSRect)) {
        let box = o.frame.insetBy(dx: 2, dy: 5)
        NSColor.white.withAlphaComponent(hovered == .overflow ? 0.28 : 0.15).setFill()
        NSBezierPath(roundedRect: box, xRadius: 5, yRadius: 5).fill()
        let text = "+\(min(o.count, 99))" as NSString
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.white.withAlphaComponent(0.92),
        ]
        let size = text.size(withAttributes: attributes)
        text.draw(at: NSPoint(x: box.midX - size.width / 2, y: box.midY - size.height / 2), withAttributes: attributes)
    }

    /// Where a dragged app would land.
    private func drawDropMarker(_ d: Drag) {
        let others = groups().filter { $0.key != d.key }
        guard let last = others.last else { return }
        let x = d.before.flatMap { key in others.first { $0.key == key } }.map { $0.frame.minX - groupGap / 2 } ?? (last.frame.maxX + groupGap / 2)
        NSColor.white.withAlphaComponent(0.85).setFill()
        NSBezierPath(roundedRect: NSRect(x: x - 1, y: 5, width: 2, height: bounds.height - 10), xRadius: 1, yRadius: 1).fill()
    }

    // MARK: - Accessibility

    private func rebuildAccessibility() {
        guard let delegate else { return }
        var list: [StripElement] = []
        for slot in slots {
            if slot.hasParts {
                for (i, rect) in slot.partRects.enumerated() {
                    list.append(StripElement(view: self, target: .window(slot.info.id, part: i), rect: rect.insetBy(dx: -2, dy: -4),
                                             label: delegate.accessibilityLabel(for: slot, part: i)))
                }
            } else {
                list.append(StripElement(view: self, target: .window(slot.info.id, part: slot.isTabs ? 0 : nil), rect: slot.frame,
                                         label: delegate.accessibilityLabel(for: slot, part: nil)))
            }
        }
        if let o = overflow {
            list.append(StripElement(view: self, target: .overflow, rect: o.frame, label: o.count == 1 ? "1 more window" : "\(o.count) more windows"))
        }
        axElements = list
        NSAccessibility.post(element: self, notification: .layoutChanged)
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { "WindowStrip, windows on this desktop" }
    override func accessibilityChildren() -> [Any]? { axElements }
    override func accessibilityHitTest(_ point: NSPoint) -> Any? {
        axElements.first { $0.accessibilityFrame().contains(point) } ?? self
    }
    override func accessibilityPerformShowMenu() -> Bool {
        delegate?.menuRequested(for: nil, part: nil, in: self)
        return true
    }

    func screenRect(_ rect: NSRect) -> NSRect {
        window?.convertToScreen(convert(rect, to: nil)) ?? .zero
    }

    /// VoiceOver's press: the same as a click.
    func press(_ target: Target) -> Bool {
        switch target {
        case .overflow:
            delegate?.overflowClicked(in: self)
        case .window(let id, let part):
            guard let slot = slot(id) else { return false }
            delegate?.clicked(slot, part: part, in: self)
            delegate?.released(slot, part: part, in: self)
        }
        return true
    }

    func showMenu(_ target: Target) -> Bool {
        guard case .window(let id, let part) = target, let slot = slot(id) else { return false }
        delegate?.menuRequested(for: slot, part: part, in: self)
        return true
    }
}

/// One of the bar's buttons, as VoiceOver sees it.
final class StripElement: NSAccessibilityElement {
    private weak var view: StripView?
    let target: Target
    private let rect: NSRect

    init(view: StripView, target: Target, rect: NSRect, label: String) {
        self.view = view
        self.target = target
        self.rect = rect
        super.init()
        setAccessibilityRole(.button)
        setAccessibilityLabel(label)
        setAccessibilityParent(view)
    }

    override func accessibilityFrame() -> NSRect { view?.screenRect(rect) ?? .zero }
    override func accessibilityPerformPress() -> Bool { view?.press(target) ?? false }
    override func accessibilityPerformShowMenu() -> Bool { view?.showMenu(target) ?? false }
}

/// A dark label below the strip, with a picture of the window under it when
/// Screen Recording is allowed. Drawn by hand so the live snapshot captures it.
final class Tooltip {
    private let panel: NSPanel
    private let view = TooltipView()
    private(set) var target: Target?
    /// When it was last hidden: moving on to the next icon shows its tooltip
    /// at once, while the first one waits for the pointer to rest.
    private(set) var hiddenAt: UInt64 = 0

    var windowID: CGWindowID? {
        if case .window(let id, _)? = target { return id }
        return nil
    }

    /// It stays on screen once shown and is only made transparent: showing
    /// it never orders a window in, which during a Space change could leave
    /// it on one desktop (Controller.applyFullScreen).
    var isVisible: Bool { panel.isVisible && panel.alphaValue > 0 }
    var text: String { view.text }
    var hasPreview: Bool { view.previewSize != nil }

    init() {
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.level = tooltipLevel
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        panel.contentView = view
    }

    /// Shows `text` just below `anchor` (a rect in AppKit screen coordinates).
    /// `preview` reserves room for a window picture of that size, filled at
    /// once with `image` or later by `setPreview`; `icon` stands in until then.
    func show(_ text: String, for target: Target, below anchor: NSRect, preview: NSSize?, image: CGImage?, icon: NSImage?) {
        if target != self.target { view.preview = nil }
        self.target = target
        view.text = text
        view.previewSize = preview
        if let image { view.preview = image }
        view.icon = icon
        let size = view.fittingSize
        var x = anchor.minX - 4
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(NSPoint(x: anchor.midX, y: anchor.midY)) }) {
            x = max(screen.frame.minX + 6, min(x, screen.frame.maxX - size.width - 6))
        }
        panel.setFrame(NSRect(x: x, y: anchor.minY - size.height - 5, width: size.width, height: size.height), display: true)
        view.needsDisplay = true
        if !panel.isVisible { panel.orderFrontRegardless() }
        panel.alphaValue = 1
    }

    func setPreview(_ image: CGImage?, for target: Target) {
        guard target == self.target, view.previewSize != nil, let image else { return }
        view.preview = image
        view.needsDisplay = true
    }

    /// The first call (when the panels are built) puts it on screen,
    /// transparent.
    func hide() {
        if isVisible { hiddenAt = uptimeNs() }
        target = nil
        panel.alphaValue = 0
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    func snapshot() -> NSBitmapImageRep? {
        guard isVisible, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }
}

final class TooltipView: NSView {
    var text = "" { didSet { needsDisplay = true } }
    var previewSize: NSSize?
    var preview: CGImage?
    var icon: NSImage?
    private let attributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 12, weight: .medium),
        .foregroundColor: NSColor.white,
    ]
    private let maxTextWidth: CGFloat = 460
    private let lineHeight: CGFloat = 24

    override var fittingSize: NSSize {
        let textWidth = min(maxTextWidth, ceil((text as NSString).size(withAttributes: attributes).width)) + 20
        guard let p = previewSize else { return NSSize(width: textWidth, height: lineHeight) }
        return NSSize(width: max(textWidth, p.width + 16), height: lineHeight + p.height + 8)
    }

    override func draw(_ dirtyRect: NSRect) {
        let box = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: box, xRadius: 7, yRadius: 7)
        NSColor(white: 0.13, alpha: 0.97).setFill()
        path.fill()
        NSColor(white: 1, alpha: 0.18).setStroke()
        path.lineWidth = 0.5
        path.stroke()
        let textHeight = (text as NSString).size(withAttributes: attributes).height
        let rect = NSRect(x: 10, y: bounds.height - lineHeight + (lineHeight - textHeight) / 2, width: bounds.width - 20, height: textHeight)
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        var attrs = attributes
        attrs[.paragraphStyle] = style
        (text as NSString).draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attrs)
        guard let p = previewSize else { return }
        let frame = NSRect(x: ((bounds.width - p.width) / 2).rounded(), y: 8, width: p.width, height: p.height)
        let clip = NSBezierPath(roundedRect: frame, xRadius: 4, yRadius: 4)
        if let preview, let context = NSGraphicsContext.current?.cgContext {
            NSGraphicsContext.saveGraphicsState()
            clip.addClip()
            context.interpolationQuality = .high
            context.draw(preview, in: frame)
            NSGraphicsContext.restoreGraphicsState()
        } else {
            // While the picture loads, or when it can't be taken.
            NSColor(white: 1, alpha: 0.06).setFill()
            clip.fill()
            if let icon {
                let side: CGFloat = min(40, p.height - 8)
                icon.draw(in: NSRect(x: frame.midX - side / 2, y: frame.midY - side / 2, width: side, height: side),
                          from: .zero, operation: .sourceOver, fraction: 0.5)
            }
        }
    }
}
