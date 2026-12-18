import Foundation
import Observation

enum DisplayDensity: String, CaseIterable, Identifiable {
    case icon = "仅图标"
    case compact = "紧凑"
    case full = "完整"
    var id: Self { self }
}

enum InterfaceTheme: String, CaseIterable, Identifiable {
    case system = "跟随系统"
    case light = "浅色"
    case dark = "深色"
    var id: Self { self }
}

enum ReadingSize: Int, CaseIterable {
    case normal, large, largest

    var title: CGFloat { [16, 18, 20][rawValue] }
    var meta: CGFloat { [13.5, 15, 17][rawValue] }
    var line: CGFloat { [78, 88, 100][rawValue] }
    var code: CGFloat { [14, 16, 18][rawValue] }
}

struct AppPresence: Equatable {
    var menuBar = true
    var dock = true
    var bothHidden: Bool { !menuBar && !dock }
}

@MainActor @Observable
final class Preferences {
    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored var onPresenceChange: ((AppPresence) -> Void)?
    @ObservationIgnored var onThemeChange: ((InterfaceTheme) -> Void)?
    var presence: AppPresence {
        didSet {
            guard presence != oldValue else { return }
            defaults?.set(presence.menuBar, forKey: "showMenuBar")
            defaults?.set(presence.dock, forKey: "showDock")
            onPresenceChange?(presence)
        }
    }
    var theme: InterfaceTheme {
        didSet {
            guard theme != oldValue else { return }
            defaults?.set(theme.rawValue, forKey: "interfaceTheme")
            onThemeChange?(theme)
        }
    }
    var readingSize: ReadingSize { didSet { defaults?.set(readingSize.rawValue, forKey: "readingSize") } }
    var density: DisplayDensity { didSet { defaults?.set(density.rawValue, forKey: "density") } }
    var verifyTitle: Bool { didSet { defaults?.set(verifyTitle, forKey: "verifyTitle") } }
    var diagnostics: Bool { didSet { defaults?.set(diagnostics, forKey: "diagnostics") } }

    init(_ defaults: UserDefaults? = .standard) {
        self.defaults = defaults
        presence = AppPresence(menuBar: defaults?.object(forKey: "showMenuBar") as? Bool ?? true,
                               dock: defaults?.object(forKey: "showDock") as? Bool ?? true)
        theme = defaults?.string(forKey: "interfaceTheme").flatMap(InterfaceTheme.init) ?? .system
        readingSize = ReadingSize(rawValue: defaults?.integer(forKey: "readingSize") ?? 0) ?? .normal
        density = defaults?.string(forKey: "density").flatMap(DisplayDensity.init) ?? .compact
        verifyTitle = defaults?.bool(forKey: "verifyTitle") ?? false
        diagnostics = defaults?.object(forKey: "diagnostics") as? Bool ?? true
    }
}
