import AppKit

@main
@MainActor
enum GitScope {
    static func main() {
        let application = NSApplication.shared
        let arguments = CommandLine.arguments
        let verification = arguments.count > 1 && arguments[1] == "--verify-bundle"
        if !verification,
           let bundle = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: bundle).contains(where: {
               $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && !$0.isTerminated
           }) { return }
        let delegate = AppDelegate()
        application.delegate = delegate
        application.setActivationPolicy(verification ? .prohibited : .accessory)
        withExtendedLifetime(delegate) { application.run() }
    }
}
