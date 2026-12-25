// Hands-on UX pass input driver (see README.md). Runs inside a terminal window that has Accessibility and Screen
// Recording permission (Ghostty is used), so this binary inherits both.
// Polls <dir>/q for *.cmd files (sorted by name), runs each line, writes .done / .err.
// Every input command (click, rclick, move, drag, key, type, scroll) is refused unless the
// target pid (set with `target PID`) is the frontmost app.
// Commands:
//   target PID               the app all input must go to
//   activate                 bring the target to the front
//   click X Y [count]        global top-left coordinates
//   rclick X Y | move X Y | drag X1 Y1 X2 Y2
//   scroll DY [DX]           pixel scroll at the current mouse position (negative DY = content up)
//   key NAME [cmd] [shift] [opt] [ctrl]
//   type TEXT...
//   sleep MS
//   wshot PATH               screenshot of the target's frontmost on-screen window only
//   wins PATH                writes the target's on-screen windows (id, bounds, title) as text
//   recstart PATH            starts a video of the target's front window region. It records a SCREEN REGION: never move,
//                            resize or uncover other windows while recording (it would capture them).
//   recstop
//   quit
import AppKit
import CoreGraphics

let dir = CommandLine.arguments[1]
let q = dir + "/q"
try? FileManager.default.createDirectory(atPath: q, withIntermediateDirectories: true)
let src = CGEventSource(stateID: .hidSystemState)
var target: pid_t = 0
var recorder: Process?
var recorderIn: Pipe?

let keyCodes: [String: CGKeyCode] = [
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14,
    "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "equal": 24, "9": 25, "7": 26,
    "minus": 27, "8": 28, "0": 29, "rbracket": 30, "o": 31, "u": 32, "lbracket": 33, "i": 34, "p": 35, "l": 37, "j": 38,
    "k": 40, "quote": 39, "semicolon": 41, "backslash": 42, "comma": 43, "slash": 44, "n": 45, "m": 46, "period": 47, "grave": 50,
    "return": 36, "tab": 48, "space": 49, "delete": 51, "escape": 53, "fdelete": 117, "home": 115, "end": 119,
    "pageup": 116, "pagedown": 121, "left": 123, "right": 124, "down": 125, "up": 126, "f2": 120,
]

struct DriveError: LocalizedError { let errorDescription: String? ; init(_ s: String) { errorDescription = s } }

func guardFront() throws {
    guard target != 0 else { throw DriveError("no target set") }
    RunLoop.current.run(until: Date())   // the main loop never spins: without this, frontmostApplication stays stale
    let front = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1
    guard front == target else {
        throw DriveError("refused: frontmost is \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?") (\(front)), not target \(target)")
    }
}

struct Win { let id: CGWindowID; let bounds: CGRect; let title: String; let layer: Int }
func targetWindows() -> [Win] {
    let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    return info.compactMap { w in
        guard (w[kCGWindowOwnerPID as String] as? Int).map(pid_t.init) == target,
              let id = w[kCGWindowNumber as String] as? Int,
              let b = w[kCGWindowBounds as String] as? [String: Double] else { return nil }
        let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
        guard r.width > 40, r.height > 40 else { return nil }
        return Win(id: CGWindowID(id), bounds: r, title: w[kCGWindowName as String] as? String ?? "", layer: w[kCGWindowLayer as String] as? Int ?? 0)
    }
}

func mouse(_ type: CGEventType, _ p: CGPoint, _ button: CGMouseButton = .left, clicks: Int = 1) {
    let e = CGEvent(mouseEventSource: src, mouseType: type, mouseCursorPosition: p, mouseButton: button)!
    e.setIntegerValueField(.mouseEventClickState, value: Int64(clicks)); e.flags = []
    e.post(tap: .cghidEventTap)
}
func click(_ p: CGPoint, count: Int) {
    mouse(.mouseMoved, p); usleep(30_000)
    for i in 1...count {
        mouse(.leftMouseDown, p, clicks: i); usleep(25_000)
        mouse(.leftMouseUp, p, clicks: i); usleep(60_000)
    }
}
func key(_ code: CGKeyCode, flags: CGEventFlags) {
    let d = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true)!; d.flags = flags; d.post(tap: .cghidEventTap)
    usleep(20_000)
    let u = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false)!; u.flags = flags; u.post(tap: .cghidEventTap)
    usleep(30_000)
}
// Real key codes for US layout: char -> (name, shift)
let charKeys: [Character: (String, Bool)] = {
    var m: [Character: (String, Bool)] = [:]
    for c in "abcdefghijklmnopqrstuvwxyz" { m[c] = (String(c), false); m[Character(c.uppercased())] = (String(c), true) }
    for c in "0123456789" { m[c] = (String(c), false) }
    let shifted: [Character: String] = ["!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8", "(": "9", ")": "0",
                                        "_": "minus", "+": "equal", "{": "lbracket", "}": "rbracket", "|": "backslash", ":": "semicolon",
                                        "<": "comma", ">": "period", "?": "slash", "~": "grave", "\"": "quote"]
    for (c, k) in shifted { m[c] = (k, true) }
    let plain: [Character: String] = [" ": "space", "-": "minus", "=": "equal", "[": "lbracket", "]": "rbracket", "\\": "backslash",
                                      ";": "semicolon", ",": "comma", ".": "period", "/": "slash", "`": "grave", "'": "quote"]
    for (c, k) in plain { m[c] = (k, false) }
    return m
}()
var fastTyping = false
/// Checked before every character, not once per command: if focus leaves the target mid-string, typing stops there.
func guardFrontLive() throws {
    RunLoop.current.run(until: Date())   // let NSWorkspace see an activation change that happened during typing
    try guardFront()
}
func typeKeys(_ s: String) throws {
    for ch in s {
        try guardFrontLive()
        if let (name, shift) = charKeys[ch], let code = keyCodes[name] {
            if fastTyping {
                let f: CGEventFlags = shift ? .maskShift : []
                let d = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true)!; d.flags = f; d.post(tap: .cghidEventTap)
                usleep(2_000)
                let u = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false)!; u.flags = f; u.post(tap: .cghidEventTap)
                usleep(6_000)
            } else { key(code, flags: shift ? .maskShift : []); usleep(15_000) }
        } else { try typeText(String(ch)) }
    }
}
func typeText(_ s: String) throws {
    for ch in s {
        try guardFrontLive()
        var units = Array(String(ch).utf16)
        let d = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true)!
        d.flags = []   // never inherit a held or stale modifier: a stray ⌘ turns letters into shortcuts
        d.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units); d.post(tap: .cghidEventTap)
        let u = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false)!
        u.flags = []
        u.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units); u.post(tap: .cghidEventTap)
        usleep(35_000)
    }
}
func shell(_ path: String, _ args: [String], wait: Bool = true) throws -> Process {
    let p = Process(); p.executableURL = URL(fileURLWithPath: path); p.arguments = args
    try p.run(); if wait { p.waitUntilExit() }; return p
}

func run(_ line: String) throws {
    let parts = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
    guard let cmd = parts.first else { return }
    func n(_ i: Int) throws -> Double {
        guard i < parts.count, let v = Double(parts[i]) else { throw DriveError("bad number in: \(line)") }
        return v
    }
    switch cmd {
    case "target": target = pid_t(try n(1))
    case "activate":
        NSRunningApplication(processIdentifier: target)?.activate(options: [.activateAllWindows])
        usleep(300_000)
    case "click": try guardFront(); click(CGPoint(x: try n(1), y: try n(2)), count: parts.count > 3 ? Int(try n(3)) : 1)
    case "rclick":
        try guardFront()
        let p = CGPoint(x: try n(1), y: try n(2)); mouse(.mouseMoved, p); usleep(30_000)
        mouse(.rightMouseDown, p, .right); usleep(25_000); mouse(.rightMouseUp, p, .right)
    case "move": try guardFront(); mouse(.mouseMoved, CGPoint(x: try n(1), y: try n(2)))
    case "drag":
        try guardFront()
        let a = CGPoint(x: try n(1), y: try n(2)), b = CGPoint(x: try n(3), y: try n(4))
        mouse(.mouseMoved, a); usleep(30_000); mouse(.leftMouseDown, a); usleep(40_000)
        for i in 1...20 { let t = Double(i) / 20; mouse(.leftMouseDragged, CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)); usleep(15_000) }
        mouse(.leftMouseUp, b)
    case "scroll":
        try guardFront()
        let dy = Int32(try n(1)), dx = parts.count > 2 ? Int32(try n(2)) : 0
        for _ in 0..<10 {
            let e = CGEvent(scrollWheelEvent2Source: src, units: .pixel, wheelCount: 2, wheel1: dy / 10, wheel2: dx / 10, wheel3: 0)!
            e.post(tap: .cghidEventTap); usleep(16_000)
        }
    case "key":
        try guardFront()
        guard parts.count > 1, let code = keyCodes[parts[1]] else { throw DriveError("unknown key in: \(line)") }
        var f: CGEventFlags = []
        for m in parts.dropFirst(2) {
            switch m { case "cmd": f.insert(.maskCommand); case "shift": f.insert(.maskShift)
            case "opt": f.insert(.maskAlternate); case "ctrl": f.insert(.maskControl); default: break }
        }
        key(code, flags: f)
    case "type": try guardFront(); try typeKeys(String(line.dropFirst(5)))
    case "ftype": try guardFront(); fastTyping = true; defer { fastTyping = false }; try typeKeys(String(line.dropFirst(6)))
    case "utype": try guardFront(); try typeText(String(line.dropFirst(6)))
    case "sleep": usleep(UInt32(try n(1) * 1000))
    case "wins":
        let text = targetWindows().map { "\($0.id) \(Int($0.bounds.minX)),\(Int($0.bounds.minY)) \(Int($0.bounds.width))x\(Int($0.bounds.height)) L\($0.layer) \($0.title)" }.joined(separator: "\n")
        try text.write(toFile: parts[1], atomically: true, encoding: .utf8)
    case "wshot":
        // Front-most target window at layer 0 (CGWindowList is front-to-back); popups/menus at higher layers are
        // composited by capturing the union rect of all target windows instead when present.
        let ws = targetWindows()
        guard let main = ws.first(where: { $0.layer == 0 }) else { throw DriveError("no target window on screen") }
        let others = ws.filter { $0.layer != 0 }
        // Each window by id only (never a screen region): main to PATH, popups to PATH-pop<N>.png
        _ = try shell("/usr/sbin/screencapture", ["-x", "-o", "-l", "\(main.id)", parts[1]])
        for (i, w) in others.enumerated() {
            let pop = parts[1].replacingOccurrences(of: ".png", with: "-pop\(i).png")
            _ = try shell("/usr/sbin/screencapture", ["-x", "-o", "-l", "\(w.id)", pop])
        }
    case "recstart":
        guard recorder == nil else { throw DriveError("already recording") }
        guard let main = targetWindows().first(where: { $0.layer == 0 }) else { throw DriveError("no target window on screen") }
        let b = main.bounds
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = ["-x", "-v", "-k", "-R", "\(Int(b.minX)),\(Int(b.minY)),\(Int(b.width)),\(Int(b.height))", parts[1]]
        let pipe = Pipe(); p.standardInput = pipe; try p.run(); recorder = p; recorderIn = pipe
        usleep(800_000)
    case "recstop":
        guard let r = recorder else { throw DriveError("not recording") }
        recorderIn?.fileHandleForWriting.write("q".data(using: .utf8)!)
        usleep(500_000); if r.isRunning { r.interrupt() }
        r.waitUntilExit(); recorder = nil; recorderIn = nil
    case "quit":
        if let r = recorder { recorderIn?.fileHandleForWriting.write("q".data(using: .utf8)!); usleep(500_000); if r.isRunning { r.interrupt() }; r.waitUntilExit() }
        exit(0)
    default: throw DriveError("unknown command \(cmd)")
    }
}

print("driver ready: \(q)")
while true {
    let files = ((try? FileManager.default.contentsOfDirectory(atPath: q)) ?? []).filter { $0.hasSuffix(".cmd") }.sorted()
    for f in files {
        let path = q + "/" + f
        let text = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        var err: String?
        for line in text.split(separator: "\n") where !line.trimmingCharacters(in: .whitespaces).isEmpty {
            do { try run(String(line)) } catch { err = "\(line): \(error.localizedDescription)"; break }
        }
        let out = path.replacingOccurrences(of: ".cmd", with: err == nil ? ".done" : ".err")
        try? (err ?? "ok").write(toFile: out, atomically: true, encoding: .utf8)
        try? FileManager.default.removeItem(atPath: path)
    }
    usleep(50_000)
}
