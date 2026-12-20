import Testing
@testable import AlloyCLIProtocol

@Suite struct CLIArgumentsTests {
    let cwd = "/home/me/p"

    private func parse(_ argv: [String], existing: Set<String> = []) throws -> CLICommand {
        try CLIArguments.parse(argv, cwd: cwd, exists: { existing.contains($0) })
    }

    @Test func noArgumentsActivates() throws {
        #expect(try parse([]) == .activate)
    }

    @Test func helpAndVersion() throws {
        #expect(try parse(["-h"]) == .help)
        #expect(try parse(["--help"]) == .help)
        #expect(try parse(["-v"]) == .version)
        #expect(try parse(["--version"]) == .version)
    }

    @Test func numberedNameRetriesAsOneNumber() throws {
        // `file:12` exists but `file` doesn't: path `file:12`, line 5.
        let cmd = try parse(["file:12:5"], existing: ["/home/me/p/file:12"])
        #expect(cmd == .open([CLIOpenItem(path: "/home/me/p/file:12", line: 5, column: nil)], missing: []))
    }

    @Test func existingPathWithColonIsLiteral() throws {
        let cmd = try parse(["/home/me/p/notes:12.txt"], existing: ["/home/me/p/notes:12.txt", "/home/me/p/notes"])
        #expect(cmd == .open([CLIOpenItem(path: "/home/me/p/notes:12.txt", line: nil, column: nil)], missing: []))
    }

    @Test func lineAndColumn() throws {
        let ex: Set<String> = ["/home/me/p/a.swift"]
        #expect(try parse(["a.swift:12"], existing: ex)
            == .open([CLIOpenItem(path: "/home/me/p/a.swift", line: 12, column: nil)], missing: []))
        #expect(try parse(["a.swift:12:5"], existing: ex)
            == .open([CLIOpenItem(path: "/home/me/p/a.swift", line: 12, column: 5)], missing: []))
    }

    @Test func invalidPositionsAreMissing() throws {
        let ex: Set<String> = ["/home/me/p/a.swift"]
        #expect(try parse(["a.swift:0"], existing: ex) == .open([], missing: ["a.swift:0"]))
        #expect(try parse(["a.swift:x"], existing: ex) == .open([], missing: ["a.swift:x"]))
        #expect(try parse(["a.swift:3:0"], existing: ex) == .open([], missing: ["a.swift:3:0"]))
    }

    @Test func relativePathResolvesAgainstCwd() throws {
        let cmd = try parse(["sub/../b.txt"], existing: ["/home/me/p/b.txt"])
        #expect(cmd == .open([CLIOpenItem(path: "/home/me/p/b.txt", line: nil, column: nil)], missing: []))
    }

    @Test func doubleDashEndsFlags() throws {
        let cmd = try parse(["--", "-v"], existing: ["/home/me/p/-v"])
        #expect(cmd == .open([CLIOpenItem(path: "/home/me/p/-v", line: nil, column: nil)], missing: []))
    }

    @Test func unknownFlagThrows() {
        #expect(throws: CLIArgumentError.unknownFlag("--bogus")) { try parse(["--bogus"]) }
    }

    @Test func missingAndPresentMix() throws {
        let cmd = try parse(["missing.txt", "real.txt"], existing: ["/home/me/p/real.txt"])
        #expect(cmd == .open([CLIOpenItem(path: "/home/me/p/real.txt", line: nil, column: nil)], missing: ["missing.txt"]))
    }
}
