import AlloyCore
import AlloyTestSupport
import Foundation
import Testing

@Suite struct RemoteTargetTests {
    @Test func remoteArgumentRoundTripsOddPaths() throws {
        let paths = ["/home/me/My Project", "/a/it's \"quoted\"", "/h\u{E9}llo/\u{65E5}\u{672C}/\u{1F600}", "/a#b", "/100%/x%20y", "/what?x=1&y=2",
                     "/-rf", "/", "/a b/-c/ d ", "/tab\there"]
        for path in paths {
            let target = RemoteTarget(alias: "my-server", path: path)
            let parsed = try #require(RemoteTarget(argument: target.argument), "\(path)")
            #expect(parsed == target)
            #expect(!target.argument.contains(" ") && !target.argument.contains("#") && !target.argument.contains("?"))
        }
        let odd = RemoteTarget(alias: "user@host.example:22", path: "/p")
        #expect(RemoteTarget(argument: odd.argument) == odd)
    }

    @Test func remoteArgumentRejectsMalformedText() {
        #expect(RemoteTarget(argument: "/home/me") == nil)
        #expect(RemoteTarget(argument: "alloy-remote://") == nil)
        #expect(RemoteTarget(argument: "alloy-remote://host") == nil)          // no path
        #expect(RemoteTarget(argument: "alloy-remote:///path") == nil)         // no alias
        #expect(RemoteTarget(argument: "alloy-remote://-oProxyCommand=x/p") == nil)
        #expect(RemoteTarget(argument: "alloy-remote://a%20b/p") == nil)
        #expect(RemoteTarget(argument: "alloy-remote://host/p%00") == nil)
        #expect(RemoteTarget(argument: "alloy-remote://host/%zz") == nil)
    }

    @Test func aliasValidator() {
        for good in ["mini", "user@host", "my-server.tailnet.ts.net", "host_1", "a-b", "[::1]", "host:22"] { #expect(RemoteTarget.isValidAlias(good), "\(good)") }
        // Exactly `SSHTarget`'s whitelist: anything else (a non-ASCII letter, a slash, a quote) is refused here too.
        for bad in ["", "-oProxyCommand=x", "-", "a b", " a", "a ", "a\tb", "a\nb", "a\u{0}b", "a\u{7F}b", "a\u{A0}b",
                    "h\u{E9}st", "a/b", "a'b", "a;b", "a$b"] { #expect(!RemoteTarget.isValidAlias(bad), "\(bad.debugDescription)") }
    }

    @Test func terminalScriptQuotesTheAlias() throws {
        #expect(RemoteTarget.sshCommandScript(alias: "-x") == nil)
        #expect(RemoteTarget.sshCommandScript(alias: "a b") == nil)
        #expect(try #require(RemoteTarget.sshCommandScript(alias: "mini")) == "#!/bin/sh\nexec ssh -- 'mini'\n")
        // A quote, a semicolon or a dollar sign is outside ssh's alias whitelist: refused before any quoting.
        #expect(RemoteTarget.sshCommandScript(alias: "x';rm$IFS-rf$IFS~;'") == nil)
        #expect(try #require(RemoteTarget.sshCommandScript(alias: "me@[::1]")) == "#!/bin/sh\nexec ssh -- 'me@[::1]'\n")
        // The quoting itself, kept as defence in depth: one shell word whatever the text.
        #expect(RemoteTarget.shellQuoted("x';rm$IFS-rf$IFS~;'") == "'x'\\'';rm$IFS-rf$IFS~;'\\'''")
        #expect(RemoteTarget.shellQuoted("") == "''")
        #expect(RemoteTarget.shellQuoted("a b") == "'a b'")
    }

    @Test func projectChoiceParsesRemoteArgument() {
        let target = RemoteTarget(alias: "mini", path: "/home/me/My Project")
        let result = ProjectChoice.resolveDetailed(arguments: [target.argument], settings: AlloySettings(lastProjectPath: "/work"),
                                                   isDirectory: { _ in false }, home: "/home/me", cwd: "/work",
                                                   resolveSymlinks: { $0 }, fileExists: { _ in false })
        #expect(result.choice == .openRemote(target))
        let bad = ProjectChoice.resolveDetailed(arguments: ["alloy-remote://-x/p"], settings: AlloySettings(lastProjectPath: "/work"),
                                                isDirectory: { _ in true }, home: "/home/me", cwd: "/work",
                                                resolveSymlinks: { $0 }, fileExists: { _ in true })
        #expect(bad.choice == .askUser)
        #expect(bad.reason != nil)
    }

    @Test func sshConfigParsesHostsSkipsWildcards() {
        let text = """
        # my servers
        Host mini
            HostName 10.0.0.2
        host  work  work-alt   # trailing comment
        Host=eq
        Host *
        Host *.internal !bad prod-?
        Host dup
        Host dup
        Match host foo
        Hostname notahost
        HostKeyAlgorithms ssh-ed25519
        Include other/*
        \tHost\ttabbed
        Host -oProxyCommand=x
        """
        #expect(SSHConfigHosts.parse(text) == ["mini", "work", "work-alt", "eq", "dup", "tabbed"])
        #expect(SSHConfigHosts.parse("").isEmpty)
    }

    @Test func sshConfigHandlesQuotedPatterns() {
        #expect(SSHConfigHosts.parse("Host \"my box\" ok\"x\" \"plain\"\nHost \"unterminated one") == ["okx", "plain"])
        #expect(SSHConfigHosts.parse("Host \"*\" \"a b\"").isEmpty)
    }

    @Test func aliasIsEncodedFullyAndASlashIsRefused() throws {
        let target = RemoteTarget(alias: "user@host/x", path: "/p/q")
        #expect(target.argument == "alloy-remote://user%40host%2Fx/p/q")
        // A slash is not in ssh's alias whitelist, so the argument does not parse.
        #expect(RemoteTarget(argument: target.argument) == nil)
        let plain = RemoteTarget(alias: "user@host", path: "/p/q")
        #expect(try #require(RemoteTarget(argument: plain.argument)) == plain)
    }

    @Test func sshConfigLoadsFromAFileSeam() throws {
        let dir = TempFiles.directory("ssh-config")
        defer { TempFiles.remove(dir) }
        let file = dir.appendingPathComponent("config")
        try "Host a\nHost b\n".write(to: file, atomically: true, encoding: .utf8)
        #expect(SSHConfigHosts.load(from: file) == ["a", "b"])
        #expect(SSHConfigHosts.load(from: dir.appendingPathComponent("missing")).isEmpty)
    }

    @Test func recentsCapAndOrder() throws {
        var s = AlloySettings()
        for i in 0..<15 { s.recordRecent(RecentProject(local: "/p\(i)", opened: Date(timeIntervalSince1970: Double(i)))) }
        #expect(s.recentProjects.count == 12)
        #expect(s.recentProjects.first?.local == "/p14")
        #expect(s.recentProjects.last?.local == "/p3")
        let remote = RemoteTarget(alias: "mini", path: "/x")
        s.recordRecent(RecentProject(remote: remote))
        s.recordRecent(RecentProject(local: "/p10"))       // moves to the front, no duplicate
        #expect(s.recentProjects.map { $0.local ?? $0.remote?.alias ?? "" }.prefix(3) == ["/p10", "mini", "/p14"])
        #expect(s.recentProjects.filter { $0.local == "/p10" }.count == 1)
        let decoded = try JSONDecoder().decode(AlloySettings.self, from: JSONEncoder().encode(s))
        #expect(decoded.recentProjects == s.recentProjects)
    }

    @Test func settingsWithoutRecentsStillDecode() throws {
        let old = try JSONDecoder().decode(AlloySettings.self, from: Data(#"{"lastProjectPath":"/work","theme":"dracula"}"#.utf8))
        #expect(old.recentProjects.isEmpty && old.lastProjectPath == "/work")
        let mixed = try JSONDecoder().decode(AlloySettings.self, from: Data(#"{"recentProjects":[{"local":"/a","opened":0},{"bogus":1},{"remote":{"alias":"m","path":"/p"},"opened":5}]}"#.utf8))
        #expect(mixed.recentProjects.count == 2)
    }
}
