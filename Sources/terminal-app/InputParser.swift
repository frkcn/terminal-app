import CoreGraphics
import Foundation

/// Events parsed from the pane's terminal stdin (ctrl+q, focus ?1004, SGR pixel mouse ?1003/?1016,
/// and keys). The terminal only reports what the event tap let through: the press that focuses
/// the pane, and everything from a remote client (Rex on an iPhone or another Mac).
enum InputEvent {
    case quit
    case focus(Bool)
    case mouse(cb: Int, x: Int, y: Int, pressed: Bool)
    /// A key typed into the terminal: its key code, and the characters it types (nil for keys
    /// like return or the arrows, which are told by the key code).
    case key(code: CGKeyCode, text: String?)
}

final class InputParser {
    private var buf: [UInt8] = []
    /// Longest string sequence (a terminal's reply) waited for; past it the ESC is taken as a key.
    private let maxStringSequence = 8192

    /// Bytes are held back waiting for the rest of a sequence (a lone ESC, a split UTF-8 character).
    var hasPending: Bool { !buf.isEmpty }

    func feed(_ data: ArraySlice<UInt8>) -> [InputEvent] {
        buf.append(contentsOf: data)
        return parse(final: false)
    }

    /// Nothing more came after held-back bytes: a lone ESC is the Escape key, the rest is dropped.
    func flushPending() -> [InputEvent] {
        parse(final: true)
    }

    private func parse(final: Bool) -> [InputEvent] {
        var out: [InputEvent] = []
        var i = 0
        func escKey() { out.append(.key(code: 53, text: nil)); i += 1 }
        loop: while i < buf.count {
            let b = buf[i]
            if b == 0x11 { out.append(.quit); i += 1; continue }
            if b != 0x1b {
                if let special = Self.controlKeys[b] { out.append(.key(code: special, text: nil)); i += 1; continue }
                if b < 0x20 || (0x80...0xc1).contains(b) || b > 0xf4 { i += 1; continue }
                // UTF-8 text, one character at a time; a broken sequence is skipped a byte at a time.
                let len = b < 0x80 ? 1 : b >= 0xf0 ? 4 : b >= 0xe0 ? 3 : 2
                var have = 1
                while have < len, i + have < buf.count, buf[i + have] & 0xc0 == 0x80 { have += 1 }
                if have < len {
                    if i + have == buf.count, !final { break } // the rest hasn't come yet
                    i += 1
                    continue
                }
                let s = String(decoding: buf[i..<(i + len)], as: UTF8.self)
                out.append(.key(code: Self.keyCode(for: s), text: s))
                i += len
                continue
            }
            guard i + 1 < buf.count else {
                if final { escKey() }
                break
            }
            let next = buf[i + 1]
            // String sequences (the terminal's replies: kitty graphics APC, DCS, OSC, PM): skipped
            // whole. Unterminated for too long, or nothing more came: the ESC was a key.
            if [0x5f, 0x50, 0x5d, 0x5e].contains(next) {
                var j = i + 2
                var end: Int?
                while j < buf.count {
                    if buf[j] == 0x07, next == 0x5d { end = j + 1; break }
                    if buf[j] == 0x18 || buf[j] == 0x1a { end = j + 1; break } // CAN, SUB: cancelled
                    if buf[j] == 0x1b, j + 1 < buf.count, buf[j + 1] == 0x5c { end = j + 2; break }
                    j += 1
                }
                if let end { i = end; continue }
                // Nothing came after ESC and its introducer: typed keys (Escape, then the character).
                if final, buf.count - i == 2 { escKey(); continue }
                // A reply cut short or far too long: dropped whole, never typed into the app.
                if final || buf.count - i > maxStringSequence { i = buf.count; continue }
                break
            }
            // ESC O A..D: arrows in application cursor mode.
            if next == 0x4f {
                guard i + 2 < buf.count else {
                    if final { escKey(); continue } // Escape, then "O" as typed
                    break
                }
                if let code = Self.csiFinal[buf[i + 2]] { out.append(.key(code: code, text: nil)); i += 3 } else { escKey() }
                continue
            }
            guard next == 0x5b else { escKey(); continue } // esc, then whatever follows
            var j = i + 2
            while j < buf.count, (0x20...0x3f).contains(buf[j]) { j += 1 }
            guard j < buf.count else {
                if final { escKey(); continue } // Escape, then the rest as typed
                break
            }
            // Something other than a final byte (an ESC, ctrl+q) interrupts it: drop the
            // unfinished sequence and parse from there.
            guard (0x40...0x7e).contains(buf[j]) else { i = j; continue loop }
            let params = String(decoding: buf[(i + 2)..<j], as: UTF8.self)
            switch buf[j] {
            case 0x49 where params.isEmpty: out.append(.focus(true))
            case 0x4f where params.isEmpty: out.append(.focus(false))
            case 0x4d, 0x6d:
                let n = params.dropFirst().split(separator: ";").compactMap { Int($0) }
                if params.hasPrefix("<"), n.count == 3 {
                    out.append(.mouse(cb: n[0], x: n[1] - 1, y: n[2] - 1, pressed: buf[j] == 0x4d))
                }
            case 0x7e:
                if let first = params.split(separator: ";").first, let code = Self.tildeKeys[String(first)] {
                    out.append(.key(code: code, text: nil))
                }
            default:
                // Arrows, home, end: plain, or with a modifier (1;N), never another reply's params.
                if params.isEmpty || params.hasPrefix("1;"), let code = Self.csiFinal[buf[j]] {
                    out.append(.key(code: code, text: nil))
                }
            }
            i = j + 1
        }
        buf.removeFirst(min(i, buf.count))
        if final { buf.removeAll() }
        return out
    }

    /// return, tab, backspace (DEL and ^H).
    private static let controlKeys: [UInt8: CGKeyCode] = [0x0d: 36, 0x0a: 36, 0x09: 48, 0x7f: 51, 0x08: 51]
    /// CSI A..D (arrows), H/F (home/end).
    private static let csiFinal: [UInt8: CGKeyCode] = [0x41: 126, 0x42: 125, 0x43: 124, 0x44: 123, 0x48: 115, 0x46: 119]
    private static let tildeKeys: [String: CGKeyCode] = ["3": 117, "5": 116, "6": 121, "1": 115, "4": 119]

    /// The ANSI key code that types `s` (some apps look at the key code, most at the characters).
    static func keyCode(for s: String) -> CGKeyCode {
        guard let c = s.lowercased().first else { return 0 }
        return keyCodes[c] ?? 0
    }

    private static let keyCodes: [Character: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12,
        "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23,
        "=": 24, "+": 24, "9": 25, "7": 26, "-": 27, "_": 27, "8": 28, "*": 28, "0": 29, "o": 31, "u": 32,
        "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, " ": 49,
        "%": 23, "!": 18, "@": 19, "#": 20, "$": 21, "^": 22, "&": 26, "(": 25, ")": 29,
    ]
}
