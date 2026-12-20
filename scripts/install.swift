import AppKit
import Darwin

private let identifier = "local.gitscope.app"
private let destination = URL(fileURLWithPath: "/Applications/GitScope.app", isDirectory: true)
private let files = FileManager.default
private let registrar = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

struct InstallError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

func run(_ tool: String, _ arguments: String...) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = arguments
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw InstallError("\(tool) failed (\(process.terminationStatus))") }
}

func validate(_ app: URL) throws {
    let plist = app.appendingPathComponent("Contents/Info.plist")
    guard app.resolvingSymlinksInPath().path == app.path,
          let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: plist), format: nil) as? [String: Any],
          info["CFBundleIdentifier"] as? String == identifier,
          info["CFBundleExecutable"] as? String == "GitScope",
          info["GitScopeRevision"] as? String != nil else {
        throw InstallError("Unexpected application at \(app.path)")
    }
    try run("/usr/bin/codesign", "--verify", "--strict", "--deep", app.path)
}

func running() -> [NSRunningApplication] {
    NSRunningApplication.runningApplications(withBundleIdentifier: identifier).filter { !$0.isTerminated }
}

func stop(_ apps: [NSRunningApplication]) throws {
    guard apps.allSatisfy({ $0.bundleURL?.path == destination.path }) else {
        throw InstallError("Another GitScope build is in use. Close it before updating.")
    }
    for app in apps {
        guard app.terminate() else { throw InstallError("GitScope declined to quit.") }
        for _ in 0..<100 where !app.isTerminated {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
        }
        guard app.isTerminated else { throw InstallError("GitScope did not quit in time.") }
    }
}

func activateInstallation(restart: Bool) throws {
    try run(registrar, "-f", destination.path)
    guard restart else { return }
    try run("/usr/bin/open", "-g", destination.path, "--args", "--background")
    for _ in 0..<100 {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
        if running().contains(where: { $0.bundleURL?.path == destination.path && $0.isFinishedLaunching }) { return }
    }
    throw InstallError("GitScope did not finish launching.")
}

func install(_ source: URL) throws {
    let existing = files.fileExists(atPath: destination.path)
    if existing { try validate(destination) }
    let scratch = destination.deletingLastPathComponent().appendingPathComponent(".GitScope-\(UUID()).noindex")
    try files.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    let staged = scratch.appendingPathComponent("GitScope.app")
    var keepPrevious = false
    defer {
        if keepPrevious { fputs("Previous build retained at \(staged.path)\n", stderr) }
        else {
            do { try files.removeItem(at: scratch) }
            catch { fputs("Cannot remove \(scratch.path): \(error.localizedDescription)\n", stderr) }
        }
    }
    try files.copyItem(at: source, to: staged)
    try validate(staged)
    let apps = running()
    try stop(apps)

    // Both paths are on the same volume. The old bundle stays intact until
    // registration and, for a running app, the background restart succeed.
    func swap() throws {
        guard renamex_np(staged.path, destination.path, UInt32(RENAME_SWAP)) == 0 else {
            throw InstallError("Cannot exchange GitScope bundles: \(String(cString: strerror(errno)))")
        }
    }
    do {
        if existing {
            try swap()
            keepPrevious = true
        } else {
            try files.moveItem(at: staged, to: destination)
        }
        try activateInstallation(restart: !apps.isEmpty)
        keepPrevious = false
    } catch {
        if keepPrevious {
            try stop(running())
            try swap()
            keepPrevious = false
        }
        if existing { try activateInstallation(restart: !apps.isEmpty) }
        throw error
    }
    print("Installed \(destination.path)" + (apps.isEmpty ? "" : " and restarted in the background"))
}

do {
    guard CommandLine.arguments.count == 2 else { throw InstallError("Expected a GitScope build path.") }
    try install(URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true).standardizedFileURL)
} catch {
    fputs("GitScope update failed: \(error.localizedDescription)\n", stderr)
    exit(1)
}
