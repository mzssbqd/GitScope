import AppKit
import ApplicationServices
import CoreGraphics

struct WindowEvidence: Equatable, Sendable {
    let running: Bool
    let frontmost: Bool
    let count: Int?
    let title: String?
    let trusted: Bool

    init(running: Bool, frontmost: Bool, count: Int? = nil, title: String? = nil, trusted: Bool = false) {
        self.running = running
        self.frontmost = frontmost
        self.count = count
        self.title = title
        self.trusted = trusted
    }
}

struct SessionObservation: Equatable, Sendable {
    let signal: DesktopSignal
    let verified: Bool
    let reason: String

    static func uncertain(_ reason: String) -> Self {
        SessionObservation(signal: .uncertain(reason), verified: false, reason: reason)
    }
}

/// AX is opt-in. No screen capture, accessibility prompts, window activation or input events.
actor CodexWindow {
    private struct Client: Equatable, Sendable {
        let pids: Set<pid_t>
        let focused: pid_t?
    }

    @MainActor
    private static func client() -> Client {
        let bundle = "com.openai.codex"
        let app = NSWorkspace.shared.frontmostApplication
        let pids = Set(NSRunningApplication.runningApplications(withBundleIdentifier: bundle)
            .filter { !$0.isTerminated }.map(\.processIdentifier))
        return Client(pids: pids, focused: app?.bundleIdentifier == bundle ? app?.processIdentifier : nil)
    }

    func capture(verifyTitle: Bool) async -> WindowEvidence {
        let client = await Self.client()
        let trusted = verifyTitle && AXIsProcessTrusted()
        guard let pid = client.focused, client.pids.contains(pid) else {
            return WindowEvidence(running: !client.pids.isEmpty, frontmost: false, trusted: trusted)
        }
        // WindowServer and AX calls stay off MainActor. Only the focused Codex window
        // can supply a title. Geometry provides a conservative multi-window warning.
        let visible = Self.visibleWindows(of: client.pids)
        var count = visible
        var title: String?
        if trusted, (visible ?? 0) <= 1 {
            let evidence = Self.accessibleWindow(of: pid)
            count = evidence.count ?? visible
            title = evidence.title
        }
        let latest = await Self.client()
        guard latest == client else {
            return WindowEvidence(running: !latest.pids.isEmpty, frontmost: false, trusted: trusted)
        }
        return WindowEvidence(running: true, frontmost: true, count: count, title: title, trusted: trusted)
    }

    private static func visibleWindows(of pids: Set<pid_t>) -> Int? {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                   kCGNullWindowID) as? [NSDictionary] else { return nil }
        var count = 0
        for row in info {
            guard let pid = row[kCGWindowOwnerPID] as? pid_t, pids.contains(pid),
                  let layer = row[kCGWindowLayer] as? Int, let alpha = row[kCGWindowAlpha] as? Double,
                  let bounds = row[kCGWindowBounds] as? NSDictionary,
                  let width = bounds["Width"] as? Double, let height = bounds["Height"] as? Double,
                  isMainWindow(layer: layer, alpha: alpha, width: width, height: height) else { continue }
            count += 1
        }
        return count > 0 ? count : nil
    }

    static func isMainWindow(layer: Int, alpha: Double, width: Double, height: Double) -> Bool {
        // Exclude menus, shadows, tool palettes and small floating panels.
        layer == 0 && alpha > 0.1 && width >= 480 && height >= 340
    }

    private static func accessibleWindow(of pid: pid_t) -> (count: Int?, title: String?) {
        let app = AXUIElementCreateApplication(pid)
        guard AXUIElementSetMessagingTimeout(app, 0.06) == .success else { return (nil, nil) }
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return (nil, nil) }
        let window = focused as! AXUIElement
        guard AXUIElementSetMessagingTimeout(window, 0.06) == .success else { return (nil, nil) }
        var windows: CFTypeRef?
        var count: Int?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows) == .success,
           let elements = windows as? [AXUIElement], !elements.isEmpty {
            count = elements.count
            if elements.count > 1 { return (count, nil) }
        }
        var title: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &title) == .success,
              let value = title as? String, value.utf8.count <= 4096 else { return (count, nil) }
        return (count, value)
    }
}
