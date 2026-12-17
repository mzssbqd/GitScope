import Foundation
import Observation

enum DisplayDensity: String, CaseIterable, Identifiable {
    case icon = "仅图标"
    case compact = "紧凑"
    case full = "完整"
    var id: Self { self }
}

@MainActor @Observable
final class Preferences {
    @ObservationIgnored private let defaults: UserDefaults?
    var density: DisplayDensity { didSet { defaults?.set(density.rawValue, forKey: "density") } }
    var verifyTitle: Bool { didSet { defaults?.set(verifyTitle, forKey: "verifyTitle") } }
    var diagnostics: Bool { didSet { defaults?.set(diagnostics, forKey: "diagnostics") } }

    init(_ defaults: UserDefaults? = .standard) {
        self.defaults = defaults
        density = defaults?.string(forKey: "density").flatMap(DisplayDensity.init) ?? .compact
        verifyTitle = defaults?.bool(forKey: "verifyTitle") ?? false
        diagnostics = defaults?.object(forKey: "diagnostics") as? Bool ?? true
    }
}
