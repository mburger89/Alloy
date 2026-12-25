import AlloyCore
import Foundation
import Testing

@Suite struct LocatorTests {
    let home = "/home/me"

    @Test func locatorPrefersOverride() throws {
        let url = try ClaudeLocator.locate(override: "/custom/claude", loginShellLookup: { "/shell/claude" },
                                           isExecutable: { _ in true }, home: home)
        #expect(url.path == "/custom/claude")
    }

    @Test func locatorUsesLoginShellThenFallbacks() throws {
        let shell = try ClaudeLocator.locate(override: "/custom/claude", loginShellLookup: { "/shell/claude" },
                                             isExecutable: { $0 == "/shell/claude" }, home: home)
        #expect(shell.path == "/shell/claude")
        let local = try ClaudeLocator.locate(override: nil, loginShellLookup: { nil },
                                             isExecutable: { $0 == "/home/me/.local/bin/claude" || $0 == "/usr/local/bin/claude" }, home: home)
        #expect(local.path == "/home/me/.local/bin/claude")
        let brew = try ClaudeLocator.locate(override: nil, loginShellLookup: { nil },
                                            isExecutable: { $0 == "/opt/homebrew/bin/claude" || $0 == "/usr/local/bin/claude" }, home: home)
        #expect(brew.path == "/opt/homebrew/bin/claude")
        let usr = try ClaudeLocator.locate(override: nil, loginShellLookup: { nil },
                                           isExecutable: { $0 == "/usr/local/bin/claude" }, home: home)
        #expect(usr.path == "/usr/local/bin/claude")
    }

    @Test func locatorReportsEverythingTried() {
        #expect(throws: ClaudeNotFound(tried: ["/custom/claude", "/shell/claude", "/home/me/.local/bin/claude",
                                               "/opt/homebrew/bin/claude", "/usr/local/bin/claude"])) {
            try ClaudeLocator.locate(override: "/custom/claude", loginShellLookup: { "/shell/claude" },
                                     isExecutable: { _ in false }, home: home)
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["ALLOY_LIVE"] == "1"))
    func liveLoginShellLookup() {
        let r = ClaudeLocator.loginShellLookup()
        #expect(r == nil || r!.hasPrefix("/"))
    }

    @Test func parsesTheClaudePathAndPathFromBannerNoise() {
        let out = "Welcome back\n/home/me/.local/bin/claude\n\nALLOY_LOGIN_PATH=/opt/homebrew/bin:/usr/bin\n"
        #expect(ClaudeLocator.parseLoginShellOutput(out)
                == .init(claude: "/home/me/.local/bin/claude", path: "/opt/homebrew/bin:/usr/bin"))
        #expect(ClaudeLocator.parseLoginShellOutput("\nALLOY_LOGIN_PATH=/usr/bin\n") == .init(claude: nil, path: "/usr/bin"))
        #expect(ClaudeLocator.parseLoginShellOutput("") == .init(claude: nil, path: nil))
    }

    @Test func mergePATHPutsLoginEntriesFirstAndKeepsTheRest() {
        #expect(ClaudeLocator.mergePATH(login: "/opt/homebrew/bin:/usr/bin", existing: "/usr/bin:/bin:/sbin")
                == "/opt/homebrew/bin:/usr/bin:/bin:/sbin")
        #expect(ClaudeLocator.mergePATH(login: nil, existing: "/usr/bin") == "/usr/bin")
        #expect(ClaudeLocator.mergePATH(login: "", existing: "/usr/bin") == "/usr/bin")
        #expect(ClaudeLocator.mergePATH(login: "/a", existing: nil) == "/a")
    }

    // MARK: Linux servers (the `platform: .linux` branch runs everywhere; the real shells are in AlloyLinuxTests)

    /// A temp home with `claude` files at the given relative paths (executable).
    private func makeHome(_ files: [String]) throws -> (home: String, cleanup: () -> Void) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("locator-\(UUID().uuidString)")
        for rel in files {
            let url = dir.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("#!/bin/sh\n".utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
        return (dir.path, { try? FileManager.default.removeItem(at: dir) })
    }

    @Test func macOSArgvUnchanged() {
        #expect(ClaudeLocator.loginShellArgv(platform: .macOS) == ["/bin/zsh", "-lc"])
        #expect(ClaudeLocator.loginShellArgv(platform: .macOS, shell: "/bin/bash") == ["/bin/zsh", "-lc"])
    }

    @Test func linuxArgvIsTheUsersShellLoginInteractive() {
        #expect(ClaudeLocator.loginShellArgv(platform: .linux, shell: "/usr/bin/fish") == ["/usr/bin/fish", "-l", "-i", "-c"])
    }

    @Test func theShellComesFromTheEntryAndFallsBackToSh() {
        let ok: (String) -> Bool = { $0 == "/bin/bash" }
        #expect(ClaudeLocator.resolveLoginShell(entryShell: "/bin/bash", isExecutable: ok) == "/bin/bash")
        #expect(ClaudeLocator.resolveLoginShell(entryShell: "", isExecutable: ok) == "/bin/sh")
        #expect(ClaudeLocator.resolveLoginShell(entryShell: nil, isExecutable: ok) == "/bin/sh")
        #expect(ClaudeLocator.resolveLoginShell(entryShell: "/gone/zsh", isExecutable: ok) == "/bin/sh")
    }

    @Test func nvmNewestWins() throws {
        let (home, cleanup) = try makeHome([".nvm/versions/node/v18.0.0/bin/claude", ".nvm/versions/node/v22.1.0/bin/claude"])
        defer { cleanup() }
        let url = try ClaudeLocator.locate(override: nil, loginShellLookup: { nil },
                                           isExecutable: { FileManager.default.isExecutableFile(atPath: $0) }, home: home, platform: .linux)
        #expect(url.path == "\(home)/.nvm/versions/node/v22.1.0/bin/claude")
    }

    @Test func nvmFoldersComeInVersionOrder() throws {
        let names = ["v9.11.2", "v18.0.0", "v22.1.0", "v22.10.0", "v22.9.9", "notes", "v1x", "default", "v20", "v"]
        let (home, cleanup) = try makeHome(names.map { ".nvm/versions/node/\($0)/bin/x" })
        defer { cleanup() }
        let dirs = ClaudeLocator.fallbackDirectories(platform: .linux, home: home).filter { $0.contains("/.nvm/") }
        #expect(dirs.map { String($0.dropFirst("\(home)/.nvm/versions/node/".count).dropLast("/bin".count)) }
                == ["v22.10.0", "v22.9.9", "v22.1.0", "v20", "v18.0.0", "v9.11.2"])
    }

    @Test func linuxFallbacksFollowTheShellResultInTheDocumentedOrder() {
        let dirs = ClaudeLocator.fallbackDirectories(platform: .linux, home: "/home/me", listDirectory: { _ in ["v18.0.0", "v22.1.0"] })
        #expect(dirs == ["/home/me/.local/bin", "/home/me/.npm-global/bin", "/home/me/.nvm/versions/node/v22.1.0/bin",
                         "/home/me/.nvm/versions/node/v18.0.0/bin", "/home/me/.bun/bin", "/usr/local/bin", "/usr/bin"])
        #expect(ClaudeLocator.fallbackDirectories(platform: .macOS, home: "/home/me") == ["/home/me/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"])
        let shell = try? ClaudeLocator.locate(override: nil, loginShellLookup: { "/shell/claude" },
                                              isExecutable: { _ in true }, home: "/home/me", platform: .linux)
        #expect(shell?.path == "/shell/claude")
    }

    @Test func fallbackFolderIsOnTheLoginPATH() throws {
        let (home, cleanup) = try makeHome([".nvm/versions/node/v22.1.0/bin/node", ".local/bin/x"])
        defer { cleanup() }
        let exists: (String) -> Bool = { $0.hasPrefix("/usr") || FileManager.default.fileExists(atPath: $0) }
        let merged = ClaudeLocator.loginPATH(shellPATH: "/usr/bin:/bin", home: home, platform: .linux, isDirectory: exists)
        #expect(merged == "/usr/bin:/bin:\(home)/.local/bin:\(home)/.nvm/versions/node/v22.1.0/bin:/usr/local/bin")
        // The shell's own entries come first, a folder it already lists is not repeated, and a failed shell still answers.
        #expect(ClaudeLocator.loginPATH(shellPATH: "/usr/local/bin:/usr/bin", home: "/home/me", platform: .linux, isDirectory: { _ in true },
                                        listDirectory: { _ in [] })?.hasPrefix("/usr/local/bin:/usr/bin:/home/me/.local/bin") == true)
        #expect(ClaudeLocator.loginPATH(shellPATH: nil, home: home, platform: .linux, isDirectory: exists)?.hasSuffix("/usr/bin") == true)
        // macOS: nothing is added.
        #expect(ClaudeLocator.loginPATH(shellPATH: "/usr/bin", home: home, platform: .macOS) == "/usr/bin")
        #expect(ClaudeLocator.loginPATH(shellPATH: nil, home: home, platform: .macOS) == nil)
    }

    @Test func aCommandInstalledLaterIsFoundOnLinuxAndAMacKeepsItsCache() {
        func ask(_ platform: ClaudeLocator.Platform, _ answers: [String?]) -> [[String: String]] {
            let name = "later-\(UUID().uuidString.prefix(8))"
            var i = 0
            return answers.map { answer in
                defer { i += 1 }
                return CommandLocator.loginShellLookup(names: [name], platform: platform,
                                                       run: { _ in answer.map { "ALLOY_CMD \(name) \($0)\n" } }).mapValues { $0 }
            }
        }
        let linux = ask(.linux, [nil, "/x/cmd", nil])
        #expect(linux[0].isEmpty && linux[1].count == 1 && linux[2].count == 1)   // a miss is asked again; a hit is kept
        let mac = ask(.macOS, [nil, "/x/cmd"])
        #expect(mac[0].isEmpty && mac[1].isEmpty)   // unchanged on macOS: a miss stays cached
    }
}
