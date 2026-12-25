import Foundation
import Testing

/// Runs the Linux cross-build scripts in a temp copy of the repo's scripts against fake `swiftly`, `ssh` and `rsync`
/// on PATH that record their argv. Nothing external runs: no compiler, no VM.
@Suite(.serialized) struct LinuxScriptsTests {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    final class Fixture {
        let fm = FileManager.default
        let tmp: URL, repo: URL, stubs: URL, log: URL
        init(icupkg: Bool = true) throws {
            tmp = fm.temporaryDirectory.appendingPathComponent("alloy-linux-scripts-\(UUID().uuidString)")
            repo = tmp.appendingPathComponent("repo"); stubs = tmp.appendingPathComponent("stubs")
            log = tmp.appendingPathComponent("calls.log")
            try fm.createDirectory(at: stubs, withIntermediateDirectories: true)
            try fm.createDirectory(at: repo.appendingPathComponent("Tests/AlloyRemoteTests/Support"), withIntermediateDirectories: true)
            try "#!/bin/sh\n".write(to: repo.appendingPathComponent("Tests/AlloyRemoteTests/Support/fake.sh"), atomically: true, encoding: .utf8)
            try fm.createDirectory(at: repo.appendingPathComponent("scripts"), withIntermediateDirectories: true)
            for name in ["linux-toolchain.env", "linux-setup.sh", "build-linux-host.sh", "linux-test.sh", "linux-icu-data.sh", "linux-icu-keep.txt"] {
                try fm.copyItem(at: LinuxScriptsTests.root.appendingPathComponent("scripts/\(name)"), to: repo.appendingPathComponent("scripts/\(name)"))
            }
            // The checkout and its sibling MetalUI are git repos: the sync copies what git knows. Untracked secrets and ignored
            // files sit in both, and a not-yet-added source file in the checkout.
            try fm.createDirectory(at: repo.appendingPathComponent("Sources"), withIntermediateDirectories: true)
            try "tracked\n".write(to: repo.appendingPathComponent("Sources/tracked.swift"), atomically: true, encoding: .utf8)
            try "new\n".write(to: repo.appendingPathComponent("Sources/new.swift"), atomically: true, encoding: .utf8)
            try "ignored.txt\n".write(to: repo.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
            try "x".write(to: repo.appendingPathComponent("ignored.txt"), atomically: true, encoding: .utf8)
            try "KEY=1\n".write(to: repo.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
            try "KEY=2\n".write(to: repo.appendingPathComponent("Sources/.env.local"), atomically: true, encoding: .utf8)
            let metalUI = tmp.appendingPathComponent("MetalUI")
            try fm.createDirectory(at: metalUI.appendingPathComponent("Sources"), withIntermediateDirectories: true)
            try "ui\n".write(to: metalUI.appendingPathComponent("Sources/ui.swift"), atomically: true, encoding: .utf8)
            try "KEY=3\n".write(to: metalUI.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
            for dir in [repo, metalUI] { try Fixture.git(["init", "-q"], in: dir) }
            try Fixture.git(["add", "scripts", "Tests", "Sources/tracked.swift", ".gitignore"], in: repo)
            try Fixture.git(["add", "Sources/ui.swift"], in: metalUI)
            // Tracked but deleted from disk, and a tracked link that points nowhere: neither can be copied, neither is listed.
            try "gone\n".write(to: repo.appendingPathComponent("Sources/removed.swift"), atomically: true, encoding: .utf8)
            try fm.createSymbolicLink(atPath: repo.appendingPathComponent("Sources/dangling").path, withDestinationPath: "../nowhere")
            try Fixture.git(["add", "Sources/removed.swift", "Sources/dangling"], in: repo)
            try fm.removeItem(at: repo.appendingPathComponent("Sources/removed.swift"))
            // Fake swiftly: logs argv and ALLOY_LINUX_HOST; `--show-bin-path` makes and prints a bin dir holding the product.
            try write("""
            #!/bin/sh
            echo "swiftly $* ALLOY_LINUX_HOST=${ALLOY_LINUX_HOST:-unset} ICU=${ALLOY_ICU_OBJECT:-unset}" >> '\(log.path)'
            case " $* " in
              *" --product "*) [ -n "${FAKE_BUILD_FAIL:-}" ] && { printf 'pruned' > Package.resolved; exit 1; } ;;
            esac
            case " $* " in
              *" --show-bin-path "*)
                dir='\(tmp.path)/bin'; mkdir -p "$dir"
                prev=""; product=AlloyPackageTests.xctest
                for a in "$@"; do [ "$prev" = "--product" ] && product="$a"; prev="$a"; done
                if [ -n "${FAKE_PRODUCT_BYTES:-}" ]; then head -c "$FAKE_PRODUCT_BYTES" /dev/zero > "$dir/$product"; else printf 'ELF' > "$dir/$product"; fi
                echo "$dir" ;;
            esac
            """, to: stubs.appendingPathComponent("swiftly"))
            // Fake ssh: logs its command and (NUL-separated) stdin; answers the remote file listing with FAKE_REMOTE_FILES; the
            // time-limited run prints FAKE_RUN_OUT and exits FAKE_RUN_STATUS (or, with FAKE_RUN_HANG, waits until the kill sweep).
            try write("""
            #!/bin/sh
            input=""
            [ -t 0 ] || input="$(cat | tr '\\0' ' ')"
            echo "ssh $* stdin=[$input]" >> '\(log.path)'
            case "$*" in
              *"linux-test-stall-state"*) echo "test runner 4242: 3 threads"; exit 0 ;;
              *"find ."*) printf '%b' "${FAKE_REMOTE_FILES:-}" ; exit 0 ;;
              *"kill -9"*) touch '\(tmp.path)/killed'; exit 0 ;;
              *"timeout -k"*)
                [ -z "${FAKE_RUN_OUT:-}" ] || echo "${FAKE_RUN_OUT}"
                if [ -n "${FAKE_RUN_HANG:-}" ]; then
                  touch '\(tmp.path)/running'
                  i=0; while [ $i -lt ${FAKE_RUN_HANG_TENTHS:-100} ] && [ ! -e '\(tmp.path)/killed' ]; do sleep 0.1; i=$((i+1)); done
                  exit 255
                fi
                exit "${FAKE_RUN_STATUS:-0}" ;;
            esac
            exit 0
            """, to: stubs.appendingPathComponent("ssh"))
            // Fake rsync: logs its command.
            try write("""
            #!/bin/sh
            echo "rsync $*" >> '\(log.path)'
            for a in "$@"; do case "$a" in --files-from=*) echo "rsync-files $(tr '\\0' ' ' < "${a#*=}")" >> '\(log.path)' ;; esac; done
            """, to: stubs.appendingPathComponent("rsync"))
            // The ICU data tools. A fake .dat is a text file, one item per line; the repackaged one carries the table-of-contents
            // prefix (`icudt76l/`) in front of every name, unless FAKE_ICU_NO_PREFIX says the repackaging lost it.
            let sdkArchive = tmp.appendingPathComponent("sdk/swift-6.4.2-RELEASE_static-linux-0.1.0.artifactbundle/swift-6.4.2-RELEASE_static-linux-0.1.0/swift-linux-musl/musl-1.2.5.sdk/aarch64/usr/lib/swift_static/linux-static")
            try fm.createDirectory(at: sdkArchive, withIntermediateDirectories: true)
            try "archive\n".write(to: sdkArchive.appendingPathComponent("lib_FoundationICU.a"), atomically: true, encoding: .utf8)
            let x86 = tmp.appendingPathComponent("sdk/swift-6.4.2-RELEASE_static-linux-0.1.0.artifactbundle/swift-6.4.2-RELEASE_static-linux-0.1.0/swift-linux-musl/musl-1.2.5.sdk/x86_64/usr/lib/swift_static/linux-static")
            try fm.createDirectory(at: x86, withIntermediateDirectories: true)
            try "archive\n".write(to: x86.appendingPathComponent("lib_FoundationICU.a"), atomically: true, encoding: .utf8)
            try write("""
            #!/bin/sh
            echo "llvm-ar $*" >> '\(log.path)'
            [ "$1" = x ] && printf '%s\\n' ${FAKE_ICU_ITEMS:-root.res en.res de.res ja.res res_index.res zoneinfo64.res coll/root.res coll/ucadata.icu coll/de.res brkitr/word.brk ibm-437.cnv translit/Latin_ASCII.res rbnf/de.res lang/de.res lang/en.res zone/en.res} > "$3"
            """, to: stubs.appendingPathComponent("llvm-ar"))
            try write("#!/bin/sh\necho '0000000000000000 R icudt76_dat'\n", to: stubs.appendingPathComponent("llvm-nm"))
            try write("#!/bin/sh\n# llvm-objcopy -O binary --only-section=.rodata IN OUT\ncp \"$4\" \"$5\"\n", to: stubs.appendingPathComponent("llvm-objcopy"))
            try write("""
            #!/bin/sh
            # clang -target T -c X.s -o X.o: the object is the .s file itself
            echo "clang $*" >> '\(log.path)'
            while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift 2 ;; -c) src="$2"; shift 2 ;; *) shift ;; esac; done
            cp "$src" "$out"
            """, to: stubs.appendingPathComponent("clang"))
            try write("#!/bin/sh\necho \"$FAKE_BREW_PREFIX\"\n", to: stubs.appendingPathComponent("brew"))
            if icupkg { try write(Fixture.icupkgScript(log: log), to: stubs.appendingPathComponent("icupkg")) }
        }

        static func icupkgScript(log: URL) -> String {
            """
            #!/bin/sh
            echo "icupkg $*" >> '\(log.path)'
            strip() { sed 's|^icudt76l/||' "$1"; }
            case "$1" in
              -l) strip "$2" ;;
              --auto_toc_prefix)
                # icupkg --auto_toc_prefix -r LIST IN OUT
                cp "$3" "$(dirname "$0")/../removed.list"
                strip "$4" | grep -vxF -f "$3" | { if [ -n "${FAKE_ICU_NO_PREFIX:-}" ]; then cat; else sed 's|^|icudt76l/|'; fi; } > "$5" ;;
            esac
            """
        }
        deinit { try? fm.removeItem(at: tmp) }

        static func git(_ args: [String], in dir: URL) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            p.arguments = ["git"] + args
            p.currentDirectoryURL = dir
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run()
            p.waitUntilExit()
        }

        func write(_ text: String, to url: URL) throws {
            try text.write(to: url, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }

        var calls: [String] { ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }

        func run(_ script: String, _ args: [String], env: [String: String] = [:]) throws -> (status: Int32, output: String) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/bash")
            p.arguments = [repo.appendingPathComponent("scripts/\(script)").path] + args
            p.currentDirectoryURL = repo
            var e = ProcessInfo.processInfo.environment
            e["PATH"] = stubs.path + ":" + (e["PATH"] ?? "/usr/bin:/bin")
            e["LLVM_STRIP"] = "/usr/bin/true"
            e.removeValue(forKey: "ALLOY_LINUX_HOST")
            e["LINUX_SDK_DIR"] = tmp.appendingPathComponent("sdk").path
            e["FAKE_BREW_PREFIX"] = tmp.appendingPathComponent("brewprefix").path
            for (k, v) in env { e[k] = v }
            p.environment = e
            let out = Pipe(); p.standardOutput = out; p.standardError = out
            try p.run()
            let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            p.waitUntilExit()
            return (p.terminationStatus, text)
        }
    }

    @Test func buildScriptRejectsUnknownArch() throws {
        let f = try Fixture()
        let r = try f.run("build-linux-host.sh", ["armv7"])
        #expect(r.status == 2)
        #expect(r.output.contains("unsupported arch"))
        #expect(f.calls.isEmpty)
    }

    @Test func buildScriptPassesPinnedToolchainAndSDK() throws {
        let f = try Fixture()
        let r = try f.run("build-linux-host.sh", ["aarch64", "--product", "AlloyLinuxSmoke"])
        #expect(r.status == 0, "\(r.output)")
        let build = try #require(f.calls.first { $0.hasPrefix("swiftly") && $0.contains(" build ") && !$0.contains("--show-bin-path") })
        #expect(build.contains("+6.4.2"))
        #expect(build.contains("--swift-sdk aarch64-swift-linux-musl"))
        #expect(build.contains("--scratch-path .build-linux"))
        #expect(build.contains("--product AlloyLinuxSmoke"))
        #expect(build.contains("ALLOY_LINUX_HOST=1"))
        let summary = r.output.split(separator: "\n").last.map(String.init) ?? ""
        #expect(summary.hasPrefix("aarch64 3 "), "\(summary)")
        #expect(FileManager.default.fileExists(atPath: f.repo.appendingPathComponent("build/linux/aarch64/AlloyLinuxSmoke").path))
    }

    @Test func buildScriptDebugFlagBuildsDebugIntoItsOwnDirectory() throws {
        let f = try Fixture()
        let r = try f.run("build-linux-host.sh", ["aarch64", "--debug"])
        #expect(r.status == 0, "\(r.output)")
        let build = try #require(f.calls.first { $0.hasPrefix("swiftly") && $0.contains(" build ") && !$0.contains("--show-bin-path") })
        #expect(build.contains("-c debug") && !build.contains("-c release"))
        #expect(build.contains("-Xswiftc -O"), "optimised: the host hashes its own binary at every start")
        #expect(FileManager.default.fileExists(atPath: f.repo.appendingPathComponent("build/linux/aarch64-debug/alloy-host").path))
        #expect(!FileManager.default.fileExists(atPath: f.repo.appendingPathComponent("build/linux/aarch64/alloy-host").path), "the release output is untouched")
    }

    // MARK: ICU data, size flags, size ceiling

    @Test func icuDataIsTrimmedToTheKeepListAndLinkedAsOurOwnObject() throws {
        let f = try Fixture()
        let r = try f.run("build-linux-host.sh", ["aarch64"])
        #expect(r.status == 0, "\(r.output)")
        let object = f.repo.appendingPathComponent(".build-linux/icu/aarch64")
        let built = try #require(try? FileManager.default.subpathsOfDirectory(atPath: object.path).first { $0.hasSuffix("icudt76_dat.o") }, "\(r.output)")
        // The build links exactly that object (an env var the manifest turns into a linker input).
        let build = try #require(f.calls.first { $0.contains("--product alloy-host") && !$0.contains("--show-bin-path") })
        #expect(build.contains("ICU=\(object.path)/\(built)"), "\(build)")
        // Kept: root and English locales, collation root, the zone tables. Removed: other locales, converters, break rules, rbnf, transliteration.
        let data = try String(contentsOf: object.appendingPathComponent(built).deletingLastPathComponent().appendingPathComponent("icudt76l.dat"), encoding: .utf8)
        let kept = Set(data.split(separator: "\n").map(String.init))
        for want in ["icudt76l/root.res", "icudt76l/en.res", "icudt76l/res_index.res", "icudt76l/zoneinfo64.res", "icudt76l/coll/root.res", "icudt76l/coll/ucadata.icu", "icudt76l/lang/en.res", "icudt76l/zone/en.res"] {
            #expect(kept.contains(want), "\(want) must stay")
        }
        for gone in ["de.res", "ja.res", "coll/de.res", "brkitr/word.brk", "ibm-437.cnv", "translit/Latin_ASCII.res", "rbnf/de.res", "lang/de.res"] {
            #expect(!kept.contains("icudt76l/\(gone)"), "\(gone) must go")
        }
        // The SDK's own archive was only read.
        #expect(f.calls.contains { $0.hasPrefix("llvm-ar x ") })
    }

    @Test func icuDataIsCachedBetweenBuilds() throws {
        let f = try Fixture()
        #expect(try f.run("build-linux-host.sh", ["aarch64"]).status == 0)
        #expect(try f.run("build-linux-host.sh", ["aarch64", "--debug"]).status == 0)
        #expect(f.calls.filter { $0.hasPrefix("icupkg --auto_toc_prefix") }.count == 1, "repackaged once, then reused")
        // A changed keep list is a different key: the data is made again, at another path.
        let keep = f.repo.appendingPathComponent("scripts/linux-icu-keep.txt")
        try (try String(contentsOf: keep, encoding: .utf8) + "\nextra.res\n").write(to: keep, atomically: true, encoding: .utf8)
        #expect(try f.run("build-linux-host.sh", ["aarch64"]).status == 0)
        #expect(f.calls.filter { $0.hasPrefix("icupkg --auto_toc_prefix") }.count == 2)
    }

    @Test func missingIcupkgFailsTheBuildWithOneLineAndNeverFallsBack() throws {
        let f = try Fixture(icupkg: false)
        let r = try f.run("build-linux-host.sh", ["aarch64"])
        #expect(r.status != 0)
        let lines = r.output.split(separator: "\n")
        #expect(lines.count == 1 && lines[0].contains("icupkg") && lines[0].contains("brew install icu4c"), "\(r.output)")
        #expect(!f.calls.contains { $0.hasPrefix("swiftly") && $0.contains("--product") }, "no build with the full or an empty data set")
    }

    @Test func icupkgIsFoundInAHomebrewKegOfAnyVersion() throws {
        let f = try Fixture(icupkg: false)
        let keg = f.tmp.appendingPathComponent("brewprefix/opt/icu4c@99/sbin")
        try f.fm.createDirectory(at: keg, withIntermediateDirectories: true)
        try f.write(Fixture.icupkgScript(log: f.log), to: keg.appendingPathComponent("icupkg"))
        let r = try f.run("build-linux-host.sh", ["aarch64"])
        #expect(r.status == 0, "\(r.output)")
        #expect(f.calls.contains { $0.hasPrefix("icupkg --auto_toc_prefix") })
    }

    @Test func repackagedDataWithoutItsTocPrefixFailsTheBuild() throws {
        let f = try Fixture()
        let r = try f.run("build-linux-host.sh", ["aarch64"], env: ["FAKE_ICU_NO_PREFIX": "1"])
        #expect(r.status != 0)
        #expect(r.output.contains("table of contents"), "\(r.output)")
        #expect(!f.calls.contains { $0.hasPrefix("swiftly") && $0.contains("--product") })
        #expect(!FileManager.default.fileExists(atPath: f.repo.appendingPathComponent("build/linux/aarch64/alloy-host").path))
    }

    @Test func trimmedDataMissingARequiredItemFailsTheBuild() throws {
        let f = try Fixture()
        let r = try f.run("build-linux-host.sh", ["aarch64"], env: ["FAKE_ICU_ITEMS": "root.res en.res res_index.res zoneinfo64.res de.res"])
        #expect(r.status != 0)
        #expect(r.output.contains("coll/root.res"), "names the missing item: \(r.output)")
        #expect(!f.calls.contains { $0.hasPrefix("swiftly") && $0.contains("--product") })
    }

    @Test func releaseBuildsSmallerCodeAndDebugKeepsO() throws {
        let f = try Fixture()
        #expect(try f.run("build-linux-host.sh", ["aarch64"]).status == 0)
        let release = try #require(f.calls.first { $0.contains("-c release") && !$0.contains("--show-bin-path") })
        #expect(release.contains("-Xswiftc -Osize") && release.contains("-Xlinker --icf=safe") && !release.contains("--icf=all"), "\(release)")
        #expect(release.contains("ICU=") && !release.contains("ICU=unset"))
        let before = f.calls.count
        #expect(try f.run("build-linux-host.sh", ["aarch64", "--debug"]).status == 0)
        let debug = try #require(f.calls.dropFirst(before).first { $0.contains("-c debug") && !$0.contains("--show-bin-path") })
        #expect(debug.contains("-Xswiftc -O") && !debug.contains("-Osize") && !debug.contains("--icf"), "\(debug)")
        #expect(debug.contains("ICU=") && !debug.contains("ICU=unset"), "the debug build links the trimmed data too: \(debug)")
    }

    @Test func releaseAlloyHostOverTheCeilingFailsWithSizeAndLimit() throws {
        let f = try Fixture()
        let over = try f.run("build-linux-host.sh", ["aarch64"], env: ["FAKE_PRODUCT_BYTES": "2000", "LINUX_HOST_SIZE_CEILING": "1999"])
        #expect(over.status != 0)
        #expect(over.output.contains("2000") && over.output.contains("1999") && over.output.contains("alloy-host"), "\(over.output)")
        let exact = try f.run("build-linux-host.sh", ["aarch64"], env: ["FAKE_PRODUCT_BYTES": "2000", "LINUX_HOST_SIZE_CEILING": "2000"])
        #expect(exact.status == 0, "\(exact.output)")
        // Debug builds and other products are exempt.
        let debug = try f.run("build-linux-host.sh", ["aarch64", "--debug"], env: ["FAKE_PRODUCT_BYTES": "2000", "LINUX_HOST_SIZE_CEILING": "10"])
        #expect(debug.status == 0, "\(debug.output)")
        let other = try f.run("build-linux-host.sh", ["aarch64", "--product", "AlloyLinuxSmoke"], env: ["FAKE_PRODUCT_BYTES": "2000", "LINUX_HOST_SIZE_CEILING": "10"])
        #expect(other.status == 0, "\(other.output)")
    }

    @Test func anOverCeilingBuildLeavesAnEarlierGoodBinaryAndNothingElse() throws {
        let f = try Fixture()
        let target = f.repo.appendingPathComponent("build/linux/aarch64")
        #expect(try f.run("build-linux-host.sh", ["aarch64"], env: ["FAKE_PRODUCT_BYTES": "100", "LINUX_HOST_SIZE_CEILING": "1000"]).status == 0)
        let good = try Data(contentsOf: target.appendingPathComponent("alloy-host"))
        #expect(good.count == 100)
        let over = try f.run("build-linux-host.sh", ["aarch64"], env: ["FAKE_PRODUCT_BYTES": "2000", "LINUX_HOST_SIZE_CEILING": "1000"])
        #expect(over.status != 0 && over.output.contains("2000") && over.output.contains("1000"), "\(over.output)")
        #expect(try Data(contentsOf: target.appendingPathComponent("alloy-host")) == good, "the earlier binary is untouched")
        #expect(try f.fm.contentsOfDirectory(atPath: target.path) == ["alloy-host"], "no temporary file is left")
        // The same when the build fails before the ceiling (the strip tool fails).
        let stripFails = try f.run("build-linux-host.sh", ["aarch64"], env: ["FAKE_PRODUCT_BYTES": "50", "LLVM_STRIP": "/usr/bin/false"])
        #expect(stripFails.status != 0)
        #expect(try Data(contentsOf: target.appendingPathComponent("alloy-host")) == good)
        #expect(try f.fm.contentsOfDirectory(atPath: target.path) == ["alloy-host"], "\(stripFails.output)")
    }

    @Test func aNonNumericCeilingFailsInsteadOfSkippingTheCheck() throws {
        let f = try Fixture()
        let r = try f.run("build-linux-host.sh", ["aarch64"], env: ["LINUX_HOST_SIZE_CEILING": "36e6"])
        #expect(r.status != 0)
        #expect(r.output.split(separator: "\n").count == 1 && r.output.contains("LINUX_HOST_SIZE_CEILING") && r.output.contains("36e6"), "\(r.output)")
        #expect(!f.calls.contains { $0.hasPrefix("swiftly") })
    }

    @Test func theSdkBundleOfThePinnedVersionIsTheOneUsed() throws {
        let f = try Fixture()
        // A newer-sorting bundle of another version, also holding the archive.
        let other = f.tmp.appendingPathComponent("sdk/swift-6.9.9-RELEASE_static-linux-0.2.0.artifactbundle/x/swift-linux-musl/musl-1.2.5.sdk/aarch64/usr/lib/swift_static/linux-static")
        try f.fm.createDirectory(at: other, withIntermediateDirectories: true)
        try "archive\n".write(to: other.appendingPathComponent("lib_FoundationICU.a"), atomically: true, encoding: .utf8)
        #expect(try f.run("build-linux-host.sh", ["aarch64"]).status == 0)
        let extract = try #require(f.calls.first { $0.hasPrefix("llvm-ar x ") })
        #expect(extract.contains("swift-6.4.2-RELEASE_static-linux-0.1.0.artifactbundle") && !extract.contains("6.9.9"), "\(extract)")
        // Only another version installed: the build fails and says which one is missing.
        let lone = try Fixture()
        try lone.fm.removeItem(at: lone.tmp.appendingPathComponent("sdk/swift-6.4.2-RELEASE_static-linux-0.1.0.artifactbundle"))
        try lone.fm.createDirectory(at: lone.tmp.appendingPathComponent("sdk/swift-6.9.9-RELEASE_static-linux-0.2.0.artifactbundle/x/swift-linux-musl/musl-1.2.5.sdk/aarch64/usr/lib/swift_static/linux-static"), withIntermediateDirectories: true)
        try "archive\n".write(to: lone.tmp.appendingPathComponent("sdk/swift-6.9.9-RELEASE_static-linux-0.2.0.artifactbundle/x/swift-linux-musl/musl-1.2.5.sdk/aarch64/usr/lib/swift_static/linux-static/lib_FoundationICU.a"), atomically: true, encoding: .utf8)
        let r = try lone.run("build-linux-host.sh", ["aarch64"])
        #expect(r.status != 0 && r.output.contains("swift-6.4.2-RELEASE"), "\(r.output)")
        #expect(!lone.calls.contains { $0.hasPrefix("swiftly") && $0.contains("--product") })
    }

    @Test func theIcuCacheIsMadeInAStagingFolderAndOtherRunsAreLeftAlone() throws {
        let f = try Fixture()
        let cache = f.repo.appendingPathComponent(".build-linux/icu/aarch64")
        try f.fm.createDirectory(at: cache.appendingPathComponent("0123456789ab"), withIntermediateDirectories: true)  // an older key: pruned
        try f.fm.createDirectory(at: cache.appendingPathComponent("ffffffffffff.tmp.4242"), withIntermediateDirectories: true)  // another run's staging: kept
        #expect(try f.run("build-linux-host.sh", ["aarch64"]).status == 0)
        let names = try f.fm.contentsOfDirectory(atPath: cache.path).sorted()
        #expect(names.count == 2 && names.contains("ffffffffffff.tmp.4242") && !names.contains("0123456789ab"), "\(names)")
        let finished = try #require(names.first { !$0.contains(".tmp.") })
        #expect(f.fm.fileExists(atPath: cache.appendingPathComponent("\(finished)/icudt76_dat.o").path))
        // The assembler is given the staging path, not the final one (the folder is renamed afterwards).
        let clang = try #require(f.calls.first { $0.hasPrefix("clang ") })
        #expect(clang.contains("\(finished).tmp."), "\(clang)")
    }

    @Test func theShippedCeilingIsSetAndTheKeepListExplainsItsGroups() throws {
        let env = try String(contentsOf: Self.root.appendingPathComponent("scripts/linux-toolchain.env"), encoding: .utf8)
        let line = try #require(env.split(separator: "\n").first { $0.contains("LINUX_HOST_SIZE_CEILING") && !$0.hasPrefix("#") })
        let digits = line.filter(\.isNumber)
        #expect(Int(digits).map { $0 > 10_000_000 && $0 < 62_000_000 } == true, "\(line)")
        let keep = try String(contentsOf: Self.root.appendingPathComponent("scripts/linux-icu-keep.txt"), encoding: .utf8)
        let lines = keep.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        // Groups are separated by blank lines; each opens with a comment that says what it is for.
        let groups = keep.components(separatedBy: "\n\n").map { $0.trimmingCharacters(in: .newlines) }.filter { !$0.isEmpty }
        for g in groups { #expect(g.hasPrefix("#"), "a group without a comment: \(g.prefix(60))") }
        #expect(groups.count >= 4)
    }

    @Test func linuxTestCleansRemoteDirOnFailure() throws {
        let f = try Fixture()
        let r = try f.run("linux-test.sh", ["--filter", "Foo"], env: ["FAKE_RUN_STATUS": "7"])
        #expect(r.status == 7, "\(r.output)")
        // The run's directory is removed (after killing leftovers) even though the tests failed, on the VM.
        let rm = try #require(f.calls.last { $0.contains("rm -rf /tmp/alloy-linux-test-") })
        #expect(rm.contains("alloy-linux"))
        #expect(rm.contains("kill -9"), "leftover processes of the run are killed first")
        let run = try #require(f.calls.first { $0.contains("swift test") })
        #expect(run.contains("--filter \"Foo\""))
        #expect(run.contains("ALLOY_LINUX_HOST=1"))
        #expect(run.contains("--scratch-path $HOME/alloy-linux-ci/build"), "the persistent build cache, apart from the run directory")
        // The musl alloy-host is staged for the tests that spawn it, and placed beside the test bundle.
        #expect(f.calls.contains { $0.hasPrefix("rsync") && $0.contains("build/linux/aarch64-debug/alloy-host") })
        #expect(run.contains("cp /tmp/alloy-linux-test-") && run.contains("\"$bin/alloy-host\""))
        // So is the smoke binary (linked with the same trimmed ICU data), which the ICU tests run.
        #expect(f.calls.contains { $0.hasPrefix("rsync") && $0.contains("build/linux/aarch64-debug/AlloyLinuxSmoke") })
        #expect(run.contains("\"$bin/AlloyLinuxSmoke\""))
        #expect(f.calls.contains { $0.hasPrefix("swiftly") && $0.contains("--product AlloyLinuxSmoke") && $0.contains("-c debug") })
        // The checkout and MetalUI are synced (from git's file lists), the second one being MetalUI.
        let syncs = f.calls.filter { $0.hasPrefix("rsync") && $0.contains("--files-from") }
        #expect(syncs.count == 2 && syncs.contains { $0.contains("/MetalUI/") })
        #expect(run.contains("timeout -k 20 1800 ") || f.calls.contains { $0.contains("timeout -k 20 1800 ") }, "the remote run is time-bounded (30 min by default)")
        // The musl host is cross-built locally first.
        let build = try #require(f.calls.first { $0.hasPrefix("swiftly") && $0.contains("--product alloy-host") })
        #expect(build.contains("ALLOY_LINUX_HOST=1"))
        #expect(build.contains("-c debug"), "the tests need the DEBUG-only test hooks of the daemon")
    }

    @Test func linuxTestArchSelectsTheProgramsItBuildsAndStages() throws {
        let f = try Fixture()
        let r = try f.run("linux-test.sh", ["--arch", "x86_64", "--filter", "Foo"])
        #expect(r.status == 0, "\(r.output)")
        #expect(r.output.contains("arch: x86_64"))
        #expect(f.calls.contains { $0.hasPrefix("swiftly") && $0.contains("--swift-sdk x86_64-swift-linux-musl") && $0.contains("--product alloy-host") && $0.contains("-c debug") })
        #expect(f.calls.contains { $0.hasPrefix("rsync") && $0.contains("build/linux/x86_64-debug/alloy-host") })
        #expect(f.calls.contains { $0.hasPrefix("rsync") && $0.contains("build/linux/x86_64-debug/AlloyLinuxSmoke") })
        #expect(!f.calls.contains { $0.hasPrefix("rsync") && $0.contains("aarch64-debug") }, "no aarch64 program is staged")
        // The default stays the VM's own architecture.
        let g = try Fixture()
        let d = try g.run("linux-test.sh", [])
        #expect(d.output.contains("arch: aarch64"))
        #expect(g.calls.contains { $0.hasPrefix("rsync") && $0.contains("build/linux/aarch64-debug/alloy-host") })
    }

    @Test func linuxTestRejectsAnUnknownArch() throws {
        let f = try Fixture()
        #expect(try f.run("linux-test.sh", ["--arch", "riscv64"]).status == 2)
        #expect(try f.run("linux-test.sh", ["--arch"]).status == 2)
    }

    @Test func linuxTestPassesJobsAndDefaultFilter() throws {
        let f = try Fixture()
        let r = try f.run("linux-test.sh", ["-j", "2"])
        #expect(r.status == 0, "\(r.output)")
        let run = try #require(f.calls.first { $0.contains("swift test") })
        #expect(run.contains("-j 2"))
        #expect(run.contains("--filter \"AlloyRemoteTests|AlloyACPTests|AlloyTerminalTests|AlloyLinuxTests\""))
    }

    @Test func linuxTestRunsUnderTheTimeLimitAndNamesTheLastTest() throws {
        let f = try Fixture()
        let r = try f.run("linux-test.sh", ["--time-limit", "2"], env: ["FAKE_RUN_STATUS": "124", "FAKE_RUN_OUT": "◇ Test hangsForever() started."])
        #expect(r.status == 124, "\(r.output)")
        let run = try #require(f.calls.first { $0.contains("swift test") })
        #expect(run.contains("timeout -k 20 120 "), "2 minutes, with a kill-after grace")
        #expect(r.output.contains("time limit") && r.output.contains("hangsForever()"), "\(r.output)")
        #expect(f.calls.contains { $0.contains("rm -rf /tmp/alloy-linux-test-") }, "the run's directory is still removed")
        // The limit is a whole number of minutes.
        #expect(try f.run("linux-test.sh", ["--time-limit", "soon"]).status == 2)
    }

    @Test func linuxTestStreamsLinesAndNamesATestThatRunsLong() throws {
        let f = try Fixture()
        // The fake run starts a test and never finishes it for 5 s; the watchdog reports every second.
        let r = try f.run("linux-test.sh", [], env: [
            "FAKE_RUN_OUT": "◇ Test quick() started.\n✔ Test quick() passed after 0.1 seconds.\n◇ Test slowOne() started.\n✘ Test slowOne() recorded an issue at X.swift:1:1: Expectation failed: a == b",
            "FAKE_RUN_HANG": "1", "FAKE_RUN_HANG_TENTHS": "50",
            "LINUX_TEST_STALL_SECONDS": "1", "LINUX_TEST_POLL_SECONDS": "0.2"])
        let run = try #require(f.calls.first { $0.contains("swift test") })
        #expect(run.contains("stdbuf -oL"), "the test output is line-buffered, not held back in a pipe")
        let lines = r.output.split(separator: "\n").map(String.init)
        let reports = lines.filter { $0.hasPrefix("linux-test: still running after") && $0.hasSuffix("slowOne()") }
        #expect(reports.count >= 2, "named again every interval: \(r.output)")
        #expect(!lines.contains { $0.hasPrefix("linux-test: still running") && $0.contains("quick()") }, "a finished test is not reported; an issue line with \"failed\" in it does not end the running one")
        #expect(lines.filter { $0.contains("test runner 4242") }.count == 1, "the runner's state is shown the first time only: \(r.output)")
        #expect(f.calls.filter { $0.contains("linux-test-stall-state") }.count == 1)
        // Observing only: the sole kill is the end-of-run sweep.
        #expect(f.calls.filter { $0.contains("kill -9") }.count == 1, "\(f.calls)")
    }

    @Test func linuxTestPassesSkipsAndPrintsThemAtStartAndEnd() throws {
        let f = try Fixture()
        let r = try f.run("linux-test.sh", ["--skip", "ownershipSurvivesDisconnect", "--skip", "HostPtyTests"])
        #expect(r.status == 0, "\(r.output)")
        let run = try #require(f.calls.first { $0.contains("swift test") })
        #expect(run.contains("--skip \"ownershipSurvivesDisconnect\" --skip \"HostPtyTests\""))
        let lines = r.output.split(separator: "\n").map(String.init)
        #expect(lines.contains { $0.contains("skipping: ownershipSurvivesDisconnect, HostPtyTests") }, "\(r.output)")
        #expect(lines.last?.contains("skipped: ownershipSurvivesDisconnect, HostPtyTests") == true, "\(r.output)")
        // A full run says so, at both ends.
        let g = try Fixture()
        let full = try g.run("linux-test.sh", [])
        #expect(full.output.contains("skipping: nothing (full run)") && full.output.contains("skipped: nothing (full run)"))
        #expect(!(try #require(g.calls.first { $0.contains("swift test") })).contains("--skip \""))
    }

    @Test func linuxTestInterruptStopsTheRemoteRunAndNothingElse() throws {
        let f = try Fixture()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = [f.repo.appendingPathComponent("scripts/linux-test.sh").path]
        p.currentDirectoryURL = f.repo
        var e = ProcessInfo.processInfo.environment
        e["PATH"] = f.stubs.path + ":" + (e["PATH"] ?? "/usr/bin:/bin")
        e["LLVM_STRIP"] = "/usr/bin/true"
        e["FAKE_RUN_HANG"] = "1"
        e.removeValue(forKey: "ALLOY_LINUX_HOST")
        p.environment = e
        let out = Pipe(); p.standardOutput = out; p.standardError = out
        try p.run()
        defer { if p.isRunning { p.terminate() } }
        // Wait for the remote run to be under way (the fake ssh drops a marker), then interrupt the script as Ctrl-C would.
        let running = f.tmp.appendingPathComponent("running")
        for _ in 0..<200 where !f.fm.fileExists(atPath: running.path) { Thread.sleep(forTimeInterval: 0.05) }
        #expect(f.fm.fileExists(atPath: running.path), "the remote run never started")
        p.interrupt()
        for _ in 0..<200 where p.isRunning { Thread.sleep(forTimeInterval: 0.05) }
        #expect(!p.isRunning, "the script must end on interrupt without waiting for the remote command")
        let text = String(decoding: out.fileHandleForReading.availableData, as: UTF8.self)
        #expect(p.terminationStatus == 130, "\(text)")
        // The sweep kills only processes carrying this run's TMPDIR, and removes only this run's directory.
        let sweep = try #require(f.calls.last { $0.contains("kill -9") })
        #expect(sweep.contains("TMPDIR=/tmp/alloy-linux-test-"), "only processes of this run (by its TMPDIR) are killed")
        #expect(sweep.contains("; rm -rf /tmp/alloy-linux-test-"))
        let run = try #require(f.calls.first { $0.contains("swift test") })
        #expect(run.hasPrefix("ssh ") && run.contains("export TMPDIR=/tmp/alloy-linux-test-"), "the build and the tests both run under the run's TMPDIR")
        #expect(text.contains("interrupted"))
    }

    @Test func linuxTestNeverSyncsSecretsOrIgnoredFilesAndDeletesWhatIsGone() throws {
        let f = try Fixture()
        let r = try f.run("linux-test.sh", [], env: ["FAKE_REMOTE_FILES": "Sources/tracked.swift\nSources/gone.swift\nold/dir/stale.swift\n"])
        #expect(r.status == 0, "\(r.output)")
        let lists = f.calls.filter { $0.hasPrefix("rsync-files ") }
        #expect(lists.count == 2)
        let checkout = try #require(lists.first { $0.contains("tracked.swift") })
        #expect(checkout.contains("Sources/new.swift"), "an uncommitted new source file still syncs: \(checkout)")
        #expect(checkout.contains("Sources/tracked.swift") && checkout.contains("scripts/linux-test.sh"))
        #expect(!checkout.contains("removed.swift") && !checkout.contains("dangling"), "unstaged deletions and dangling links are not listed: \(checkout)")
        for list in lists {
            #expect(!list.split(separator: " ").contains { $0.split(separator: "/").last?.hasPrefix(".env") == true },
                    "no .env file leaves the machine: \(list)")
            #expect(!list.contains("ignored.txt"), "ignored files stay: \(list)")
        }
        #expect(lists.contains { $0.contains("Sources/ui.swift") }, "MetalUI syncs from its own git list")
        // Files that are on the VM and no longer local are removed there, and only those.
        let rm = try #require(f.calls.first { $0.contains("xargs -0 rm") })
        #expect(rm.contains("Sources/gone.swift") && rm.contains("old/dir/stale.swift"), "\(rm)")
        #expect(!rm.contains("Sources/tracked.swift"))
    }

    @Test func linuxTestRestoresPackageResolvedWhenBuildFails() throws {
        let f = try Fixture()
        let resolved = f.repo.appendingPathComponent("Package.resolved")
        let original = Data("{\"pins\":[1,2,3]}\n".utf8)
        try original.write(to: resolved)
        let r = try f.run("linux-test.sh", [], env: ["FAKE_BUILD_FAIL": "1"])
        #expect(r.status != 0)
        #expect(try Data(contentsOf: resolved) == original)
        #expect(!f.calls.contains { $0.contains("rm -rf") }, "nothing was created on the VM yet")
        #expect(!f.calls.contains { $0.hasPrefix("rsync") }, "no sync after a failed build")
    }

    @Test func scriptsPrintHelp() throws {
        let f = try Fixture()
        for s in ["build-linux-host.sh", "linux-test.sh", "linux-setup.sh"] {
            let r = try f.run(s, ["--help"])
            #expect(r.status == 0, "\(s): \(r.output)")
            #expect(r.output.contains("Usage") || r.output.contains("Idempotent"))
        }
    }
}
