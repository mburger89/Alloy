import Foundation

// Test-only: proves the static Linux cross-build links and runs, and that the host's trimmed ICU data loads and answers.
// The checks are the calls the host's modules make that need ICU data (see Tests/AlloyLinuxTests/HostOnLinuxTests.swift,
// which runs this binary under several LANG values). Every expected value is written here; a mismatch exits 1.
var info = utsname()
uname(&info)
let machine = withUnsafeBytes(of: &info.machine) { raw in
    String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
}
// stderr-ok: the smoke binary prints its result on standard output, read by the Linux test runner
print("alloy-linux-smoke ok \(machine)")

let epoch = Date(timeIntervalSince1970: 0)
let enUS = Locale(identifier: "en_US")
let posix = Locale(identifier: "en_US_POSIX")

func dateFormat(_ format: String, zone: String) -> String {
    let f = DateFormatter()
    f.locale = posix
    f.timeZone = TimeZone(identifier: zone)
    f.dateFormat = format
    return f.string(from: epoch)
}

let checks: [(name: String, got: () -> String, want: String)] = [
    ("ISO8601DateFormatter.string", { ISO8601DateFormatter().string(from: epoch) }, "1970-01-01T00:00:00Z"),
    ("ISO8601DateFormatter.date", { ISO8601DateFormatter().date(from: "2026-01-02T03:04:05Z").map { "\($0.timeIntervalSince1970)" } ?? "nil" }, "1767323045.0"),
    ("DateFormatter en_US_POSIX America/New_York", { dateFormat("yyyy-MM-dd HH:mm:ss zzz", zone: "America/New_York") }, "1969-12-31 19:00:00 EST"),
    ("DateFormatter en_US_POSIX Asia/Kolkata", { dateFormat("yyyy-MM-dd HH:mm xxx", zone: "Asia/Kolkata") }, "1970-01-01 05:30 +05:30"),
    ("Int.formatted(.number) en_US", { 1_234_567.formatted(.number.locale(enUS)) }, "1,234,567"),
    ("Double.formatted(.number.precision) en_US", { 3.14159.formatted(.number.precision(.fractionLength(0...1)).locale(enUS)) }, "3.1"),
    ("Date.formatted(.iso8601)", { epoch.formatted(.iso8601) }, "1970-01-01T00:00:00Z"),
    ("Date.formatted(date:time:) is not empty", { epoch.formatted(date: .abbreviated, time: .shortened).isEmpty ? "empty" : "text" }, "text"),
    ("range(of:options:.regularExpression)", {
        let text = "x p_abc123_y"
        return text.range(of: "(?<![a-z0-9])p_[0-9a-f]{6}_", options: .regularExpression).map { String(text[$0]) } ?? "nil"
    }, "p_abc123_"),
    ("localizedCaseInsensitiveCompare equal", { "\("a".localizedCaseInsensitiveCompare("A").rawValue)" }, "0"),
    // Only a loaded collator gives these: plain code-point order would sort ["A", "B", "a", "b"] and put "ä" after "b".
    ("localizedCompare sorts case-insensitively first, lower case before upper", { ["b", "A", "B", "a"].sorted { $0.localizedCompare($1) == .orderedAscending }.joined(separator: " ") }, "a A b B"),
    ("localizedCompare puts a-umlaut before b", { "\("ä".localizedCompare("b").rawValue)" }, "-1"),
]

// What the host asks of the current locale and zone (ImageEncoding's number text, ScratchFolder's calendar, Foundation's own
// TimeZone.current). The answer depends on LANG and TZ, which the test sets, so these are printed and the test holds the
// exact expected line per LANG (root or English output where the trimmed data has no locale of its own).
let sample = Date(timeIntervalSince1970: 1_700_000_000)
let parts = Calendar.current.dateComponents([.year, .month, .day, .hour, .weekday], from: sample)
// stderr-ok: standard output, read by the Linux test runner
print("alloy-linux-smoke current number=\(1234.5678.formatted(.number.precision(.fractionLength(0...1))))")
// stderr-ok: standard output, read by the Linux test runner
print("alloy-linux-smoke current calendar=\(parts.year ?? -1)-\(parts.month ?? -1)-\(parts.day ?? -1) hour \(parts.hour ?? -1) weekday \(parts.weekday ?? -1)")
// stderr-ok: standard output, read by the Linux test runner
print("alloy-linux-smoke current timezone=\(TimeZone.current.identifier) offset \(TimeZone.current.secondsFromGMT(for: sample))")

// The locales the trimmed data does not carry: German and Japanese numbers come out in the root locale's form (the full SDK data
// would give "1.234,6" for de_DE). Written down here as the expected output: nothing crashes and nothing comes out empty.
let number = 1234.5678.formatted(.number.precision(.fractionLength(0...1)).locale(Locale(identifier: "de_DE")))
let japanese = 1234.5678.formatted(.number.precision(.fractionLength(0...1)).locale(Locale(identifier: "ja_JP")))
// stderr-ok: standard output, read by the Linux test runner
print("alloy-linux-smoke current locale=\(Locale.current.identifier) de_DE number=\(number) ja_JP number=\(japanese)")

var failed = false
for check in checks {
    let got = check.got()
    if got != check.want {
        failed = true
        FileHandle.standardError.write(Data("alloy-linux-smoke icu FAIL \(check.name): got \(got), want \(check.want)\n".utf8))  // stderr-ok: the smoke binary's own diagnostics
    }
}
if failed { exit(1) }
// stderr-ok: standard output, read by the Linux test runner
print("alloy-linux-smoke icu ok (\(checks.count) checks)")
