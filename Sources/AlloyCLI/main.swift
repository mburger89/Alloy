import AppKit
import AlloyCLIProtocol

func fail(_ message: String) -> Never {
    // stderr-ok: the alloy CLI prints to the user's terminal
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

let argv = Array(CommandLine.arguments.dropFirst())
let command: CLICommand
do {
    command = try CLIArguments.parse(
        argv, cwd: FileManager.default.currentDirectoryPath,
        exists: { FileManager.default.fileExists(atPath: $0) })
} catch CLIArgumentError.unknownFlag(let flag) {
    fail("alloy: unknown option \(flag). Try --help.")
} catch {
    fail("alloy: \(error)")
}

guard let appURL = BundleLocator.appBundle(
    executablePath: Bundle.main.executablePath ?? CommandLine.arguments[0],
    environment: ProcessInfo.processInfo.environment,
    workspaceLookup: { NSWorkspace.shared.urlForApplication(withBundleIdentifier: CLIChannel.defaultBundleID) }
) else {
    if case .help = command { printUsage() }
    // stderr-ok: the alloy CLI prints to the user's terminal
    if case .version = command { print("alloy unknown"); exit(0) }
    fail("alloy: can't find Alloy.app")
}

func printUsage() -> Never {
    // stderr-ok: the alloy CLI prints to the user's terminal
    print("""
    Usage: alloy [options] [path[:line[:column]] ...]

    Opens files and folders in Alloy, launching it if needed.
    With no paths, brings Alloy forward.

    Options:
      -h, --help      Show this help
      -v, --version   Show the version
    """)
    exit(0)
}

func versionString(_ app: URL) -> String {
    let plist = app.appendingPathComponent("Contents/Info.plist")
    if let data = try? Data(contentsOf: plist),
       let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
       let v = dict["CFBundleShortVersionString"] as? String { return v }
    return "unknown"
}

var items: [CLIOpenItem] = []
var missing: [String] = []
switch command {
case .help: printUsage()
// stderr-ok: the alloy CLI prints to the user's terminal
case .version: print("alloy \(versionString(appURL))"); exit(0)
case .activate: break
case .open(let i, let m): items = i; missing = m
}
for arg in missing {
    // stderr-ok: the alloy CLI prints to the user's terminal
    FileHandle.standardError.write(Data("alloy: no such file or folder: \(arg)\n".utf8))
}
if items.isEmpty, !missing.isEmpty { exit(1) }

let bundleID = BundleLocator.bundleID(of: appURL)
let names = CLIChannel.names(bundleID: bundleID)
// Created on the main thread, whose run loop (kept spinning below) delivers the notifications.
let transport = DistributedNotificationTransport(listening: [names.pong, names.opened])
let client = CLIClient(
    transport: transport,
    launcher: WorkspaceLauncher(appURL: appURL, bundleID: bundleID),
    bundleID: bundleID,
    environment: ProcessInfo.processInfo.environment)
let hadMissing = !missing.isEmpty

Task {
    let result = await client.run(CLIOpenRequest(items: items))
    switch result {
    case .opened:
        exit(hadMissing ? 1 : 0)
    case .refused(let why):
        fail("alloy: \(why)")
    case .noAnswer:
        fail("alloy: Alloy did not answer")
    case .stillStarting:
        fail("alloy: Alloy is still starting; it will open shortly")
    case .launchFailed(let why):
        fail("alloy: couldn't launch Alloy: \(why)")
    }
}
RunLoop.main.run()
