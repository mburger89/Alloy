import ArgumentParser
import BenchCore
import Foundation

struct HostIdleCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(commandName: "host-idle",
        abstract: "alloy-host on a Linux server: private/anonymous/file/resident memory and CPU of the idle daemon after one session.")

    @Option(help: "ssh alias of the server (BatchMode, key only)") var ssh: String
    @Option(help: "alloy-host built for the server (e.g. build/linux/aarch64/alloy-host); copied to a temp directory there and removed after") var binary: String
    @Option(help: "Runs; the median is recorded") var runs: Int = 3
    @Option(help: "Seconds of the idle window in which the CPU ticks must not change") var window: Int = 60
    @Option(help: "What this measurement is (goes into the perf-history line)") var scenario: String = "idle after one attach, watch and detach"
    @Option(help: "Build of the binary (goes into the perf-history line)") var build: String = "release"
    @Option(help: "Commit measured (default: git rev-parse --short HEAD)") var commit: String?
    @Option(help: "Directory of perf-history.jsonl (default: Bench/results of the enclosing repo)") var out: String?

    func run() async throws {
        let sshArgs = ["-o", "BatchMode=yes", ssh]
        let machine = try Self.capture("/usr/bin/ssh", sshArgs + ["uname -m"]).trimmingCharacters(in: .whitespacesAndNewlines)
        // The ELF header says which architecture the binary is for: e_machine at offset 18 (0xB7 aarch64, 0x3E x86_64).
        let header = try Data(contentsOf: URL(fileURLWithPath: binary), options: .mappedIfSafe).prefix(20)
        guard header.count == 20, header.prefix(4) == Data([0x7f, 0x45, 0x4c, 0x46]) else { throw ValidationError("\(binary) is not an ELF binary") }
        let binaryArch = header[18] == 0xB7 ? "aarch64" : header[18] == 0x3E ? "x86_64" : "unknown"
        let emulated = binaryArch != machine
        let remoteDir = try Self.capture("/usr/bin/ssh", sshArgs + ["mktemp -d /tmp/alloy-idle-bench.XXXXXX"]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard remoteDir.hasPrefix("/tmp/alloy-idle-bench.") else { throw ValidationError("unexpected temp directory '\(remoteDir)'") }
        defer { _ = try? Self.capture("/usr/bin/ssh", sshArgs + ["rm -rf '\(remoteDir)'"]) }
        _ = try Self.capture("/usr/bin/scp", ["-q", "-o", "BatchMode=yes", binary, "\(ssh):\(remoteDir)/alloy-host"])
        _ = try Self.capture("/usr/bin/ssh", sshArgs + ["chmod +x '\(remoteDir)/alloy-host'"])

        let output = try Self.capture("/usr/bin/ssh", sshArgs + ["python3 - '\(remoteDir)/alloy-host' \(runs) \(window)"], stdin: HostIdleDriver.script)
        let measured = output.split(separator: "\n").compactMap { HostIdleRun.fromDriverLine(String($0)) }
        guard measured.count == runs else { throw ValidationError("expected \(runs) runs, the server's driver gave \(measured.count): \(output.prefix(400))") }

        let sha = try commit ?? Self.capture("/usr/bin/git", ["rev-parse", "--short", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let platform = "linux-\(binaryArch)"
        let formatter = DateFormatter(); formatter.dateFormat = "yyyy-MM-dd"; formatter.locale = Locale(identifier: "en_US_POSIX")
        let line = HostIdleReport.perfHistoryLine(date: formatter.string(from: Date()), alloy: sha, platform: platform, emulated: emulated,
                                                  scenario: scenario, runs: measured, windowSeconds: window, build: build)
        let dir = out ?? BenchPaths.defaultDirectory("results", cwd: FileManager.default.currentDirectoryPath)
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let file = dir + "/perf-history.jsonl"
        if let handle = FileHandle(forWritingAtPath: file) {
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data((line + "\n").utf8))
        } else {
            try Data((line + "\n").utf8).write(to: URL(fileURLWithPath: file))
        }
        if let m = HostIdleRun.median(measured) {
            print("\(platform)\(emulated ? " (emulated on \(machine))" : ""): private \(m.privateKB) kB, rss \(m.rssKB) kB, anon \(m.anonKB) kB, file \(m.fileKB) kB, threads \(m.threads), cpu ticks over \(window) s: \(m.cpuTicksOverWindow) (median of \(runs))")
        }
        print("appended to \(file)")
    }

    /// Runs a tool and returns its stdout; throws with its stderr when it fails.
    static func capture(_ tool: String, _ arguments: [String], stdin: String? = nil) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = arguments
        let out = Pipe(), err = Pipe(), input = Pipe()
        p.standardOutput = out; p.standardError = err
        p.standardInput = stdin == nil ? FileHandle.nullDevice : input
        try p.run()
        if let stdin {
            try input.fileHandleForWriting.write(contentsOf: Data(stdin.utf8))
            try input.fileHandleForWriting.close()
        }
        // Read both pipes while the tool runs (a full pipe would stall it).
        nonisolated(unsafe) var errData = Data()
        let errReader = DispatchGroup()
        errReader.enter()
        DispatchQueue.global().async { errData = err.fileHandleForReading.readDataToEndOfFile(); errReader.leave() }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        errReader.wait()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw ValidationError("\(tool) \(arguments.first ?? "") failed (\(p.terminationStatus)): \(String(decoding: errData, as: UTF8.self).prefix(400))")
        }
        return String(decoding: data, as: UTF8.self)
    }
}
