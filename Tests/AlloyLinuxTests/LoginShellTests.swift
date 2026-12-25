#if os(Linux)
@testable import AlloyCore
import AlloyTestSupport
import Foundation
import Testing
@testable import AlloyHost

/// The login-shell lookup on a Linux server, with real shells in a temp HOME (never the machine's own dotfiles).
@Suite(.serialized) struct LoginShellTests {
    /// A home with Ubuntu's `.profile` (which sources `.bashrc`, as a login shell would on a real server), the given `.bashrc`,
    /// and an executable `fakebin/claude`.
    final class Home: @unchecked Sendable {
        let dir = TempDir("login-shell")
        var path: String { dir.url.path }
        init(bashrc: String, fakeClaude: Bool = true) throws {
            try Data("if [ -n \"$BASH_VERSION\" ]; then . \"$HOME/.bashrc\"; fi\n".utf8).write(to: dir.file(".profile"))
            try Data(bashrc.utf8).write(to: dir.file(".bashrc"))
            if fakeClaude { try addExecutable("fakebin/claude") }
        }
        @discardableResult func addExecutable(_ rel: String) throws -> String {
            let url = dir.file(rel)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("#!/bin/sh\n".utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return url.path
        }
        var environment: [String: String] { ["HOME": path, "PATH": "/usr/local/bin:/usr/bin:/bin", "USER": "me", "LOGNAME": "me", "TERM": "dumb"] }
    }

    /// The Ubuntu `.bashrc` shape: nothing below the early return runs in a non-interactive shell.
    static func ubuntuBashrc(_ rest: String) -> String {
        "case $- in\n    *i*) ;;\n      *) return;;\nesac\n\(rest)\n"
    }

    @Test func bashrcOnlyPathIsFound() throws {
        let home = try Home(bashrc: Self.ubuntuBashrc("export PATH=$HOME/fakebin:$PATH"))
        let info = ClaudeLocator.probeLoginShell(shell: "/bin/bash", environment: home.environment)
        #expect(info.claude == "\(home.path)/fakebin/claude")
        #expect(info.path?.hasPrefix("\(home.path)/fakebin:") == true)
        // The same through the locator: the shell's answer is the one used.
        let url = try ClaudeLocator.locate(override: nil, loginShellLookup: { info.claude },
                                           isExecutable: { FileManager.default.isExecutableFile(atPath: $0) }, home: "/home/me")
        #expect(url.path == "\(home.path)/fakebin/claude")
    }

    @Test func noisyInteractiveShellStillParses() throws {
        let home = try Home(bashrc: Self.ubuntuBashrc("echo 'Welcome to the server'; echo '/not/the/claude'\nstty -a; stty sane\nexport PATH=$HOME/fakebin:$PATH"))
        let info = ClaudeLocator.probeLoginShell(shell: "/bin/bash", environment: home.environment)
        #expect(info.claude == "\(home.path)/fakebin/claude")
        #expect(info.path?.hasPrefix("\(home.path)/fakebin:") == true)
    }

    @Test func fishStyleShellStillAnswers() throws {
        let home = try Home(bashrc: "")
        // Accepts only `-l -i -c <one command that starts with exec>`, as fish would; sets the environment, then runs it.
        let fake = home.dir.file("fish")
        try Data("""
            #!/bin/sh
            [ "$#" = 4 ] && [ "$1" = -l ] && [ "$2" = -i ] && [ "$3" = -c ] || { echo "bad argv: $*" >&2; exit 64; }
            case "$4" in "exec "*) ;; *) echo "not one exec command" >&2; exit 65;; esac
            PATH="$HOME/fakebin:$PATH"; export PATH
            eval "$4"

            """.utf8).write(to: fake)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        let info = ClaudeLocator.probeLoginShell(shell: fake.path, environment: home.environment)
        #expect(info.claude == "\(home.path)/fakebin/claude")
        #expect(info.path?.hasPrefix("\(home.path)/fakebin:") == true)
    }

    @Test func aliasDoesNotHideTheRealPath() throws {
        let home = try Home(bashrc: Self.ubuntuBashrc("alias claude='echo aliased'\nexport PATH=$HOME/fakebin:$PATH"))
        let info = ClaudeLocator.probeLoginShell(shell: "/bin/bash", environment: home.environment)
        #expect(info.claude == "\(home.path)/fakebin/claude")
        let named = CommandLocator.loginShellLookup(names: ["claude"], platform: .linux, run: {
            ClaudeLocator.runLoginScript($0, shell: "/bin/bash", environment: home.environment)
        })
        #expect(named["claude"] == "\(home.path)/fakebin/claude")
        CommandLocator.resetCache()
    }

    @Test func probeVariableDoesNotLeak() throws {
        let home = try Home(bashrc: "")
        let out = try #require(ClaudeLocator.runLoginScript("env", shell: "/bin/bash", environment: home.environment))
        #expect(out.contains("HOME=\(home.path)"))
        #expect(!out.contains("ALLOY_LOGIN_PROBE"), "the probe variable reached a program the probe ran")
        #expect(ProcessInfo.processInfo.environment["ALLOY_LOGIN_PROBE"] == nil)
    }

    @Test func stuckShellIsKilled() throws {
        // Interactive bash ignores SIGTERM; the rc leaves a grandchild that holds the output open.
        let home = try Home(bashrc: Self.ubuntuBashrc("echo $$ > \"$HOME/shell.pid\"\nsleep 100 &\necho $! > \"$HOME/sleep.pid\"\ntrap '' TERM HUP\nwait"))
        let started = ContinuousClock.now
        let out = ClaudeLocator.runLoginScript("echo hi", shell: "/bin/bash", environment: home.environment)
        let took = started.duration(to: .now)
        #expect(out == nil)
        #expect(took < .seconds(7), "took \(took)")
        func pid(_ name: String) -> pid_t? {
            (try? String(contentsOf: home.dir.file(name), encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
        let pids = try [#require(pid("shell.pid")), #require(pid("sleep.pid"))]
        for p in pids {
            var gone = false
            for _ in 0..<50 {
                if kill(p, 0) == -1, errno == ESRCH { gone = true; break }
                // A zombie waiting for its parent to reap it is dead too.
                if let stat = try? String(contentsOfFile: "/proc/\(p)/stat", encoding: .utf8), stat.contains(") Z") { gone = true; break }
                usleep(100_000)
            }
            #expect(gone, "process \(p) of the probe is still alive")
            if !gone { kill(p, SIGKILL) }
        }
    }

    @Test func aGrandchildHoldingThePipeDoesNotHangAFinishedShell() throws {
        let home = try Home(bashrc: Self.ubuntuBashrc("sleep 100 &\necho $! > \"$HOME/sleep.pid\"\ndisown\nexport PATH=$HOME/fakebin:$PATH"))
        let started = ContinuousClock.now
        let info = ClaudeLocator.probeLoginShell(shell: "/bin/bash", environment: home.environment)
        #expect(started.duration(to: .now) < .seconds(4))
        #expect(info.claude == "\(home.path)/fakebin/claude")
        if let text = try? String(contentsOf: home.dir.file("sleep.pid"), encoding: .utf8), let p = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
            usleep(200_000)
            kill(p, SIGKILL)   // the probe's own leftover, in case the group kill did not take it
        }
    }

    @Test func aChattyShellIsDrainedAndCappedAtOneMiB() throws {
        let home = try Home(bashrc: Self.ubuntuBashrc("yes xxxxxxxxxxxxxxxx | head -c 3000000\nexport PATH=$HOME/fakebin:$PATH"))
        let started = ContinuousClock.now
        let out = try #require(ClaudeLocator.runLoginScript("echo hi", shell: "/bin/bash", environment: home.environment))
        #expect(out.utf8.count <= 1 << 20)
        #expect(out.hasSuffix("hi\n"), "the tail is kept, where the script's own output is")
        #expect(started.duration(to: .now) < .seconds(5))
    }

    @Test func aShellThatEndsBeforeTheProbeIsAFailureNotAnAnswer() throws {
        let home = try Home(bashrc: Self.ubuntuBashrc("exec /bin/true"))
        let outcome = ClaudeLocator.probeLoginShellOutcome(shell: "/bin/bash", environment: home.environment)
        if case .answered(let info) = outcome { Issue.record("answered \(info)") }
    }

    @Test func nologinShellFallsBack() throws {
        let home = try Home(bashrc: "")
        for shell in ["/usr/sbin/nologin", "/bin/false"] {
            let started = ContinuousClock.now
            let info = ClaudeLocator.probeLoginShell(shell: shell, environment: home.environment)
            #expect(info == ClaudeLocator.LoginShellInfo(claude: nil, path: nil), "\(shell)")
            #expect(started.duration(to: .now) < .seconds(3))
        }
        // The fallback folders answer.
        try home.addExecutable(".local/bin/claude")
        let url = try ClaudeLocator.locate(override: nil, loginShellLookup: { nil },
                                           isExecutable: { FileManager.default.isExecutableFile(atPath: $0) }, home: home.path)
        #expect(url.path == "\(home.path)/.local/bin/claude")
    }

    @Test func aCommandInstalledLaterIsFound() throws {
        let home = try Home(bashrc: Self.ubuntuBashrc("export PATH=$HOME/fakebin:$PATH"), fakeClaude: false)
        let name = "latecmd\(UUID().uuidString.prefix(6).lowercased())"
        let run: (String) -> String? = { ClaudeLocator.runLoginScript($0, shell: "/bin/bash", environment: home.environment) }
        #expect(CommandLocator.loginShellLookup(names: [name], platform: .linux, run: run).isEmpty)
        try home.addExecutable("fakebin/\(name)")
        #expect(CommandLocator.loginShellLookup(names: [name], platform: .linux, run: run) == [name: "\(home.path)/fakebin/\(name)"])
        CommandLocator.resetCache()
    }

    @Test func theShellIsReadFromThePasswordEntryAlsoForPtys() {
        // One implementation: the pty service's entry is the core's.
        #expect(PtyService.passwordEntry() == PasswordEntry.current())
        #expect(PasswordEntry.current()?.shell.isEmpty == false)
    }
}
#endif
