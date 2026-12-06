/// What the editor's find matches: set by the find bar's Aa, word and regex toggles. Case-insensitive by default, as in
/// VS Code and Zed. Kept per window for the session (on its ``Workspace``), never saved to settings.
public struct EditorFindOptions: Equatable, Sendable {
    public var caseSensitive: Bool
    public var wholeWord: Bool
    public var regex: Bool

    public init(caseSensitive: Bool = false, wholeWord: Bool = false, regex: Bool = false) {
        self.caseSensitive = caseSensitive
        self.wholeWord = wholeWord
        self.regex = regex
    }
}
