import AlloyCore
import Foundation
import MetalUICodeBuffer

/// The editor's find: the matches of a query under the find bar's options, and what Replace puts in place of one.
/// Everything is O(text): run it when the query, the options or the text change, never per frame.
enum EditorFind {
    /// What a search found: the matches (at most the limit), whether more were left out, or that the pattern is invalid.
    enum Outcome: Equatable {
        case matches([Range<Int>], truncated: Bool)
        case invalid
    }

    /// The letters, digits and underscore a whole-word regex match must not touch (as `.wholeWord` does for plain text).
    private static let wordClass = "[\\p{L}\\p{N}_]"

    /// The compiled pattern of `query` under `options`, or nil when it is not a valid pattern. Plain queries are escaped.
    static func expression(_ query: String, _ options: EditorFindOptions) -> NSRegularExpression? {
        var pattern = options.regex ? query : NSRegularExpression.escapedPattern(for: query)
        if options.wholeWord { pattern = "(?<!\(wordClass))(?:\(pattern))(?!\(wordClass))" }
        return try? NSRegularExpression(pattern: pattern, options: options.caseSensitive ? [.anchorsMatchLines] : [.caseInsensitive, .anchorsMatchLines])
    }

    /// The matches of `query` in `snapshot`, left to right and not overlapping, at most `limit` of them. A regex that matches
    /// no text (the empty string) finds nothing at that spot.
    static func search(_ snapshot: CodeSnapshot, query: String, options: EditorFindOptions, limit: Int?) -> Outcome {
        guard options.regex else {
            var flags: CodeFindOptions = options.caseSensitive ? [] : [.caseInsensitive]
            if options.wholeWord { flags.insert(.wholeWord) }
            let found = snapshot.ranges(of: query, options: flags, limit: limit.map { $0 + 1 })
            guard let limit, found.count > limit else { return .matches(found, truncated: false) }
            return .matches(Array(found.prefix(limit)), truncated: true)
        }
        guard let expression = expression(query, options) else { return .invalid }
        let text = snapshot.text
        var found: [Range<Int>] = []
        var truncated = false
        let whole = NSRange(location: 0, length: (text as NSString).length)
        expression.enumerateMatches(in: text, options: [], range: whole) { result, _, stop in
            guard let result, result.range.length > 0 else { return }
            if let limit, found.count >= limit { truncated = true; stop.pointee = true; return }
            let lower = snapshot.utf8Offset(ofUTF16: result.range.location)
            let upper = snapshot.utf8Offset(ofUTF16: result.range.location + result.range.length)
            found.append(lower..<upper)
        }
        return .matches(found, truncated: truncated)
    }

    /// The edits Replace makes for `template`: one per match, or with `selected` only the one that is selected, else the first
    /// at or after it (wrapping). A plain query puts the template as typed; a regex fills `$1` style group references (and the
    /// `\$`, `\\` escapes) in from each match. The pattern is compiled and the text built once, and every replacement comes
    /// from the same pass that found its match, so the cost is one search however many matches there are.
    static func replacements(_ snapshot: CodeSnapshot, query: String, options: EditorFindOptions, template: String,
                             selected: Range<Int>?) -> [(range: Range<Int>, text: String)] {
        guard options.regex else {
            guard case .matches(let ranges, _) = search(snapshot, query: query, options: options, limit: nil), !ranges.isEmpty
            else { return [] }
            guard let selected else { return ranges.map { ($0, template) } }
            return [(pick(ranges, selected), template)]
        }
        guard let expression = expression(query, options) else { return [] }
        let text = snapshot.text
        var found: [(range: Range<Int>, result: NSTextCheckingResult)] = []
        expression.enumerateMatches(in: text, options: [], range: NSRange(location: 0, length: (text as NSString).length)) { result, _, _ in
            guard let result, result.range.length > 0 else { return }
            let lower = snapshot.utf8Offset(ofUTF16: result.range.location)
            let upper = snapshot.utf8Offset(ofUTF16: result.range.location + result.range.length)
            found.append((lower..<upper, result))
        }
        guard !found.isEmpty else { return [] }
        func edit(_ match: (range: Range<Int>, result: NSTextCheckingResult)) -> (range: Range<Int>, text: String) {
            (match.range, expression.replacementString(for: match.result, in: text, offset: 0, template: template))
        }
        guard let selected else { return found.map(edit) }
        let ranges = found.map(\.range)
        let chosen = pick(ranges, selected)
        return found.first { $0.range == chosen }.map { [edit($0)] } ?? []
    }

    /// The match Replace takes: the selected one, else the first at or after the selection's start, else the first.
    private static func pick(_ ranges: [Range<Int>], _ selected: Range<Int>) -> Range<Int> {
        ranges.first { $0 == selected } ?? ranges.first { $0.lowerBound >= selected.lowerBound } ?? ranges[0]
    }
}
