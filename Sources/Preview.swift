// Window pictures for the tooltip, taken with ScreenCaptureKit, and the
// settings the bar's menu changes.
//
// Pictures need the Screen Recording permission (Privacy & Security > Screen
// & System Audio Recording). Without it the tooltip shows the text only. A
// picture is taken when the pointer reaches an icon, kept in memory for the
// last few windows (a minimised window can't be taken, so its last picture
// is shown), and never written anywhere.

import AppKit
import ScreenCaptureKit

final class Previewer {
    /// The largest picture, in points.
    static let maxSize = NSSize(width: 280, height: 170)

    // Main thread only.
    private var cache: [CGWindowID: CGImage] = [:]
    private var cacheOrder: [CGWindowID] = []
    private var content: SCShareableContent?
    private var contentAt: UInt64 = 0
    private var latest = 0

    static var allowed: Bool { CGPreflightScreenCaptureAccess() }

    /// The picture size for a window of `frame`'s shape.
    static func size(for frame: CGRect) -> NSSize {
        guard frame.width > 0, frame.height > 0 else { return maxSize }
        let scale = min(maxSize.width / frame.width, maxSize.height / frame.height, 1)
        return NSSize(width: max(40, (frame.width * scale).rounded()), height: max(30, (frame.height * scale).rounded()))
    }

    func cached(_ id: CGWindowID) -> CGImage? { cache[id] }

    /// Takes a picture of the window and calls back on main. A newer
    /// request makes an older one's answer go unused.
    func capture(_ id: CGWindowID, size: NSSize, scale: CGFloat, _ done: @escaping (CGImage?) -> Void) {
        latest += 1
        let token = latest
        let start = uptimeNs()
        window(id) { [weak self] window in
            guard let self, token == self.latest else { return }
            guard let window else {
                Log.debug("preview", "#\(id): not in the shareable windows")
                done(nil)
                return
            }
            let config = SCStreamConfiguration()
            config.width = Int(size.width * scale)
            config.height = Int(size.height * scale)
            config.showsCursor = false
            config.ignoreShadowsSingleWindow = true
            SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: config) { image, error in
                DispatchQueue.main.async {
                    if let image {
                        self.keep(image, for: id)
                        Log.debug("preview", "#\(id) in \(ms(msSince(start)))")
                    } else {
                        Log.debug("preview", "#\(id): no picture (\((error as NSError?)?.code ?? 0))")
                    }
                    if token == self.latest { done(image) }
                }
            }
        }
    }

    /// Forgets pictures of windows that no longer exist.
    func prune(keeping existing: Set<CGWindowID>) {
        cache = cache.filter { existing.contains($0.key) }
        cacheOrder = cacheOrder.filter { existing.contains($0) }
    }

    private func keep(_ image: CGImage, for id: CGWindowID) {
        cache[id] = image
        cacheOrder.removeAll { $0 == id }
        cacheOrder.append(id)
        while cacheOrder.count > 16 { cache[cacheOrder.removeFirst()] = nil }
    }

    /// The window as ScreenCaptureKit knows it: from the last list (5 s),
    /// else from a fresh one.
    private func window(_ id: CGWindowID, _ done: @escaping (SCWindow?) -> Void) {
        if let content, msSince(contentAt) < 5_000, let w = content.windows.first(where: { $0.windowID == id }) {
            done(w)
            return
        }
        SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: false) { content, _ in
            DispatchQueue.main.async {
                if let content {
                    self.content = content
                    self.contentAt = uptimeNs()
                }
                done(content?.windows.first { $0.windowID == id })
            }
        }
    }
}

/// The bar's settings, changed from its menu (right-click the bar) or with
/// `defaults write dev.windowstrip <name> -bool true|false`. All on unless
/// turned off.
enum Setting: String, CaseIterable {
    /// Minimised windows and windows of hidden apps, faded.
    case showParked
    /// A browser window's site icons in place of the browser's icon.
    case siteIcons
    /// A picture of the window in the tooltip (needs Screen Recording).
    case previews
    /// A bar on displays without a notch too, at the left of their menu bar.
    case allDisplays

    var isOn: Bool { UserDefaults.standard.object(forKey: rawValue) as? Bool ?? true }

    func set(_ on: Bool) { UserDefaults.standard.set(on, forKey: rawValue) }

    var title: String {
        switch self {
        case .showParked: return "Show Minimised and Hidden Windows"
        case .siteIcons: return "Show Site Icons for Browser Windows"
        case .previews: return "Show Window Pictures in Tooltips"
        case .allDisplays: return "Show the Bar on Displays Without a Notch"
        }
    }
}
