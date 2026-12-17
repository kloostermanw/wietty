import Foundation

/// Takes one viewer's answers to terminal queries out of its input, so the program
/// hears the terminal's model answer and no viewer's (issue 91).
///
/// Every emulator viewing a terminal (this Mac's pane, another Mac's, the iPad, a
/// browser) answers the queries it sees in the stream, as a terminal must, and the
/// model answers them on the server too. Without this the program read one answer
/// per viewer, plus the model's. `PaneStreamHub` keeps one filter per viewer and
/// hands its input through it before the pty.
///
/// **What is dropped**, the answers the model also gives, and nothing else:
/// device attributes (`CSI ? … c`, `CSI > … c`, `DCS ! | … ST`), the cursor position
/// (`CSI r ; c R` except `CSI 1 ; 2..16 R`, and `CSI ? r ; c (; p) R`), the status,
/// colour scheme, mode and keyboard reports (`CSI 0 n`, `CSI 3 n`, `CSI ? 997 ; n n`,
/// `CSI (?) … $ y`, `CSI ? … u`), the colours (`OSC 4`, `10`, `11`, `12`, and kitty's
/// `OSC 21`, with a value, ended by `BEL` or `ST`), XTVERSION (`DCS > | … ST`),
/// DECRQSS (`DCS 0|1 $ r … ST`), XTGETTCAP (`DCS 0|1 + r … ST`), kitty graphics
/// replies (`APC G … ST`, as `ESC _ G i=31 ; OK ESC \`) and the sizes
/// (`CSI 4`, `6`, `8`, `9`, `48 ; … t`).
///
/// **What passes**, byte for byte: keys, F3 with modifiers (`CSI 1 ; 2..16 R`,
/// which a cursor report at row 1 shares), mouse reports (SGR, and X10's `CSI M`
/// with its three bytes as a unit), focus (`CSI I`, `CSI O`), a clipboard reply
/// (`OSC 52`, which this Mac's pane gives its program), anything malformed, and
/// everything between the bracketed paste markers (`CSI 200 ~` and `CSI 201 ~`,
/// taken from this input and not from the terminal's mode 2004).
///
/// **An answer split across reads** is held from its `ESC` until it is complete, and
/// the hub hands what is held on unfiltered (`release`) once `holdLimit` has passed
/// with nothing more. Only what could still become an answer is held: a sequence
/// started by `ESC [`, `ESC ]`, `ESC P` or `ESC _`. A lone `ESC` at the end of a read is
/// the Escape key and goes at once. A sequence still not complete after `maxHeld` bytes
/// goes on as it is, and what follows it is scanned as ordinary input.
package struct ViewerAnswerFilter: Sendable {
    /// How long a proper prefix of an answer is held before it goes on as it is.
    package static let holdLimit: UInt64 = 50_000_000
    /// The longest sequence held; a longer one goes on as it is.
    package static let maxHeld = 4_096

    /// Whether the input is between the bracketed paste markers.
    package private(set) var inPaste = false
    /// The start of a sequence that is not complete yet.
    private var held: [UInt8] = []
    /// How many bytes of the paste's end marker the input has matched so far.
    private var pasteEndMatched = 0

    package init() {}

    /// What to hand on now, in order, and whether a prefix is held.
    package mutating func scan(_ bytes: [UInt8]) -> (passed: [UInt8], holding: Bool) {
        let input = held + bytes
        held = []
        var passed: [UInt8] = []
        passed.reserveCapacity(input.count)
        var index = 0
        while index < input.count {
            if inPaste {
                passed.append(input[index])
                notePasted(input[index])
                index += 1
                continue
            }
            guard input[index] == Self.esc else {
                passed.append(input[index])
                index += 1
                continue
            }
            switch Self.sequence(in: input, at: index) {
            case .incomplete where index == input.count - 1:
                // The Escape key: never held.
                passed.append(Self.esc)
                index += 1
            case .incomplete:
                held = Array(input[index...])
                index = input.count
            case let .pass(end):
                passed += input[index..<end]
                index = end
            case let .drop(end):
                index = end
            case let .pasteStart(end):
                passed += input[index..<end]
                index = end
                inPaste = true
                pasteEndMatched = 0
            }
        }
        return (passed, !held.isEmpty)
    }

    /// The hold limit passed: everything held, unfiltered.
    package mutating func release() -> [UInt8] {
        defer { held = [] }
        return held
    }

    // MARK: - Scanning

    private static let esc: UInt8 = 0x1B
    private static let bel: UInt8 = 0x07
    private static let pasteEnd: [UInt8] = Array("\u{1B}[201~".utf8)

    private enum Sequence {
        /// The input ends before the sequence does.
        case incomplete
        /// Hand on up to `end`, exclusive.
        case pass(Int)
        /// An answer, ending before `end`.
        case drop(Int)
        /// The bracketed paste's start marker, ending before `end`.
        case pasteStart(Int)
    }

    private mutating func notePasted(_ byte: UInt8) {
        if byte == Self.pasteEnd[pasteEndMatched] {
            pasteEndMatched += 1
            if pasteEndMatched == Self.pasteEnd.count {
                inPaste = false
                pasteEndMatched = 0
            }
        } else {
            pasteEndMatched = byte == Self.esc ? 1 : 0
        }
    }

    /// What the sequence at `start` (an `ESC`) is.
    private static func sequence(in input: [UInt8], at start: Int) -> Sequence {
        guard start + 1 < input.count else { return .incomplete }
        let found: Sequence = switch input[start + 1] {
        case UInt8(ascii: "["): controlSequence(in: input, at: start)
        case UInt8(ascii: "]"), UInt8(ascii: "P"), UInt8(ascii: "_"): controlString(in: input, at: start)
        // `ESC` and any other byte: no answer starts so. The `ESC` goes alone and
        // the byte after it is scanned on its own, so `ESC ESC [ A` keeps its arrow.
        default: .pass(start + 1)
        }
        if case .incomplete = found, input.count - start > maxHeld { return .pass(input.count) }
        return found
    }

    /// `ESC [`, parameters, intermediates and a final byte.
    private static func controlSequence(in input: [UInt8], at start: Int) -> Sequence {
        var index = start + 2
        while index < input.count, (0x30...0x3F).contains(input[index]) { index += 1 }
        let parameters = Array(input[(start + 2)..<index])
        let intermediatesStart = index
        while index < input.count, (0x20...0x2F).contains(input[index]) { index += 1 }
        guard index < input.count else { return .incomplete }
        let intermediates = Array(input[intermediatesStart..<index])
        let final = input[index]
        // Not a control sequence: what came before the stray byte goes as it is,
        // and the stray byte is scanned on its own.
        guard (0x40...0x7E).contains(final) else { return .pass(index) }
        let end = index + 1
        if final == UInt8(ascii: "M"), parameters.isEmpty, intermediates.isEmpty {
            // An X10 mouse report: three bytes of button and position follow.
            return end + 3 <= input.count ? .pass(end + 3) : .incomplete
        }
        if final == UInt8(ascii: "~"), intermediates.isEmpty, parameters == Array("200".utf8) {
            return .pasteStart(end)
        }
        return isAnswer(parameters: parameters, intermediates: intermediates, final: final)
            ? .drop(end) : .pass(end)
    }

    /// `ESC ]`, `ESC P` or `ESC _`, up to `ST` (or `BEL` for `ESC ]`).
    private static func controlString(in input: [UInt8], at start: Int) -> Sequence {
        let kind = input[start + 1]
        let osc = kind == UInt8(ascii: "]")
        let apc = kind == UInt8(ascii: "_")
        var index = start + 2
        while index < input.count {
            let byte = input[index]
            if osc, byte == bel {
                return classifyString(Array(input[(start + 2)..<index]), osc: osc, apc: apc, end: index + 1)
            }
            if byte == esc {
                guard index + 1 < input.count else { return .incomplete }
                // An `ESC` that is not `ST` ends nothing: the string was malformed,
                // and that `ESC` starts whatever comes next.
                guard input[index + 1] == UInt8(ascii: "\\") else { return .pass(index) }
                return classifyString(Array(input[(start + 2)..<index]), osc: osc, apc: apc, end: index + 2)
            }
            index += 1
        }
        return .incomplete
    }

    private static func classifyString(_ body: [UInt8], osc: Bool, apc: Bool, end: Int) -> Sequence {
        if apc {
            // A kitty graphics reply (`G`, its keys, `;`, then `OK` or an error); any
            // other application command is a program's and passes.
            return body.first == UInt8(ascii: "G") ? .drop(end) : .pass(end)
        }
        if osc {
            // A colour with a value, xterm's or kitty's (`OSC 21`); `OSC 52`, a
            // clipboard reply, passes.
            guard let separator = body.firstIndex(of: UInt8(ascii: ";")) else { return .pass(end) }
            let number = String(decoding: body[..<separator], as: UTF8.self)
            return ["4", "10", "11", "12", "21"].contains(number) ? .drop(end) : .pass(end)
        }
        // DA3 (`DCS ! |`), XTVERSION (`DCS > |`), DECRQSS (`DCS 0 $ r`, `DCS 1 $ r`)
        // and XTGETTCAP (`DCS 0 + r`, `DCS 1 + r`).
        let lead = String(decoding: body.prefix(3), as: UTF8.self)
        let answers = ["!|", ">|", "0$r", "1$r", "0+r", "1+r"]
        return answers.contains { lead.hasPrefix($0) } ? .drop(end) : .pass(end)
    }

    private static func isAnswer(parameters: [UInt8], intermediates: [UInt8], final: UInt8) -> Bool {
        let text = String(decoding: parameters, as: UTF8.self)
        let marked = text.hasPrefix("?")
        switch final {
        case UInt8(ascii: "c"):
            // Device attributes, primary and secondary.
            return intermediates.isEmpty && (marked || text.hasPrefix(">"))
        case UInt8(ascii: "R"):
            guard intermediates.isEmpty else { return false }
            if marked {
                // DECXCPR: row, column and an optional page.
                return numbers(text.dropFirst()).map { (2...3).contains($0.count) } ?? false
            }
            guard let fields = numbers(Substring(text)), fields.count == 2 else { return false }
            // F3 with a modifier has this shape; a key is never dropped.
            return !(fields[0] == 1 && (2...16).contains(fields[1]))
        case UInt8(ascii: "n"):
            // Device status, the operating status's "OK" and "malfunction", and
            // the colour scheme.
            return intermediates.isEmpty && (text == "0" || text == "3" || text.hasPrefix("?997;"))
        case UInt8(ascii: "y"):
            // A mode report, ANSI or private.
            return intermediates == Array("$".utf8)
        case UInt8(ascii: "u"):
            // The kitty keyboard flags; a kitty key has no `?`.
            return intermediates.isEmpty && marked
        case UInt8(ascii: "t"):
            guard intermediates.isEmpty, let fields = numbers(Substring(text)), fields.count >= 2 else {
                return false
            }
            return [4, 6, 8, 9, 48].contains(fields[0])
        default:
            return false
        }
    }

    /// The `;` separated decimal fields of `text`, or nil when one is empty or not
    /// a plain number (a colon's sub parameters included).
    private static func numbers(_ text: Substring) -> [Int]? {
        let fields = text.split(separator: ";", omittingEmptySubsequences: false)
        var values: [Int] = []
        for field in fields {
            guard !field.isEmpty, field.allSatisfy(\.isASCIIDigit), let value = Int(field) else { return nil }
            values.append(value)
        }
        return values
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}
