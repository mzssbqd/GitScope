import AppKit
import Foundation

/// Opt-in, nonactivating verification of the actual packaged binary. The companion
/// script owns the disposable database, repositories and support directory.
/// Normal launches never accept a path from the environment and never enter this mode.
@MainActor
final class BundleCheck {
    let model: ScopeModel
    private let directory: URL
    private var last = ProcessInfo.processInfo.systemUptime
    private var beats: [Double] = []
    private var pulse: Timer?

    init(arguments: [String]) throws {
        guard arguments.count == 3 else { throw CocoaError(.fileReadInvalidFileName) }
        let url = URL(fileURLWithPath: arguments[2], isDirectory: true).resolvingSymlinksInPath()
        guard ["/tmp","/private/tmp"].contains(url.deletingLastPathComponent().path),
              url.lastPathComponent.hasPrefix("GitScope-check-"),
              try Data(contentsOf: url.appendingPathComponent("fixture")) == Data("isolated-gitscope".utf8)
        else { throw CocoaError(.fileReadNoPermission) }
        directory = url
        let source = DesktopReader(home: url.appendingPathComponent("metadata"),
                                   windowOverride: WindowEvidence(running: true, frontmost: true, count: 1))
        model = ScopeModel(store: LocalStore(directory: url.appendingPathComponent("support")),
                           reader: source, preferences: Preferences(nil))
    }

    func run(_ app: AppDelegate) async {
        last = ProcessInfo.processInfo.systemUptime
        let timer = Timer(timeInterval: 0.016, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let now = ProcessInfo.processInfo.systemUptime
                if self.beats.count < 100_000 { self.beats.append((now - self.last) * 1000) }
                self.last = now
            }
        }
        pulse = timer
        RunLoop.main.add(timer, forMode: .common)
        emit(["ready": true, "revision": Bundle.main.infoDictionary?["GitScopeRevision"] as? String ?? ""])
        while let line = await Task.detached(priority: .utility, operation: { readLine() }).value {
            if line == "quit" { break }
            do {
                var output: [String: Any] = [:]
                let start = ProcessInfo.processInfo.systemUptime
                switch line {
                case "inspect": break
                case "refresh": model.poll(refresh: true)
                case "pin":
                    if let tree = model.focus.targets.first { model.pin(tree) }
                case "follow": model.unpin()
                case "choose":
                    if let tree = model.focus.candidates.first, let key = model.focus.session?.key {
                        model.bind([tree], key: key)
                    }
                case "group":
                    if let key = model.focus.session?.key {
                        model.bind(model.focus.candidates, key: key)
                    }
                case "overview": app.openOverview(model.focus.targets.first, page: .changes)
                case "history": app.openOverview(model.focus.targets.first, page: .history)
                case "related": app.openOverview(model.focus.targets.first, page: .worktrees)
                case "settings": model.settingsPage = 0; app.openSettings()
                case "scan-settings": model.settingsPage = 1; app.openSettings()
                case "binding-settings": model.settingsPage = 2; app.openSettings()
                case "diagnostics": model.settingsPage = 3; app.openSettings()
                case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
                case "light": NSApp.appearance = NSAppearance(named: .aqua)
                case "small": app.overviewWindow?.setContentSize(NSSize(width: 780, height: 545))
                case "wide": app.overviewWindow?.setContentSize(NSSize(width: 1100, height: 700))
                case "next":
                    if let tree = model.browsing, let snapshot = model.snapshots[tree], !snapshot.files.isEmpty {
                        let files = snapshot.files
                        let index = files.firstIndex { $0.id == app.browser.selectedFile } ?? 0
                        app.browser.selectedFile = files[(index + 1) % files.count].id
                    }
                case "close":
                    app.settingsWindow?.close()
                    app.overviewWindow?.close()
                case "popover":
                    guard let host = app.popover.contentViewController else { throw CocoaError(.coderInvalidValue) }
                    host.view.layoutSubtreeIfNeeded()
                    let size = host.view.fittingSize
                    host.view.setFrameSize(size)
                    host.view.layoutSubtreeIfNeeded()
                    output["popoverWidth"] = size.width
                    output["popoverHeight"] = size.height
                case "capture":
                    if let host = app.popover.contentViewController {
                        host.view.setFrameSize(host.view.fittingSize)
                        try render(host.view, name: "popover")
                    }
                    if let overview = app.overviewWindow?.contentView { try render(overview, name: "overview") }
                    if let settings = app.settingsWindow?.contentView { try render(settings, name: "settings") }
                case "metrics":
                    let sorted = beats.sorted()
                    output["samples"] = sorted.count
                    output["maxInterval"] = sorted.last ?? 0
                    output["p95Interval"] = sorted.isEmpty ? 0 : sorted[max(0, Int(ceil(0.95 * Double(sorted.count))) - 1)]
                    output["over50"] = sorted.filter { $0 > 50 }.count
                    output["over100"] = sorted.filter { $0 > 100 }.count
                    beats.removeAll(keepingCapacity: true)
                case "check":
                    let items = await model.inspect()
                    output["health"] = items.allSatisfy(\.ok)
                default: throw CocoaError(.coderInvalidValue)
                }
                if line != "inspect" {
                    app.overviewWindow?.contentView?.layoutSubtreeIfNeeded()
                    app.settingsWindow?.contentView?.layoutSubtreeIfNeeded()
                }
                output["elapsed"] = (ProcessInfo.processInfo.systemUptime - start) * 1000
                output["phase"] = String(describing: model.focus.phase)
                output["pinned"] = model.library.pinned != nil
                output["targets"] = model.focus.targets.map(\.name)
                output["candidates"] = model.focus.candidates.map(\.name)
                output["confirmed"] = model.focus.targets.compactMap { model.focusedSnapshot($0)?.tree.name }
                output["branches"] = model.focus.targets.compactMap { model.focusedSnapshot($0)?.branch }
                output["dirty"] = model.focus.targets.compactMap { model.focusedSnapshot($0)?.files.count }
                output["summaries"] = model.focus.targets.compactMap { model.summaries[$0]?.text }
                output["loading"] = model.loading.count
                output["visibleLabel"] = app.item.button?.title ?? ""
                output["errors"] = model.errors.count
                output["events"] = model.diagnostics.events.count
                output["watching"] = model.watcherWarning == nil
                output["overview"] = app.overviewWindow?.contentView != nil
                output["settings"] = app.settingsWindow?.contentView != nil
                output["commands"] = GitClient.commandCount
                output["activated"] = NSApp.isActive
                emit(output)
            } catch { emit(["failure": error.localizedDescription]) }
        }
        pulse?.invalidate()
        model.stop()
        emit(["quit": true])
        NSApp.terminate(nil)
    }

    private func render(_ view: NSView, name: String) throws {
        view.layoutSubtreeIfNeeded()
        guard view.bounds.width > 0, view.bounds.height > 0,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw CocoaError(.coderInvalidValue) }
        view.cacheDisplay(in: view.bounds, to: rep)
        guard let image = rep.cgImage, let context = CGContext(data: nil, width: Int(view.bounds.width),
            height: Int(view.bounds.height), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw CocoaError(.coderInvalidValue) }
        let rect = CGRect(origin: .zero, size: view.bounds.size)
        context.setFillColor(NSColor.windowBackgroundColor.cgColor)
        context.fill(rect)
        context.interpolationQuality = .high
        context.draw(image, in: rect)
        guard let output = context.makeImage(),
              let data = NSBitmapImageRep(cgImage: output).representation(using: .png, properties: [:])
        else { throw CocoaError(.fileWriteUnknown) }
        try data.write(to: directory.appendingPathComponent(name + ".png"), options: .atomic)
    }

    private func emit(_ payload: [String: Any]) {
        do {
            var data = try JSONSerialization.data(withJSONObject: payload)
            data.append(10)
            FileHandle.standardOutput.write(data)
        } catch { fatalError("Verification output could not be serialized.") }
    }
}
