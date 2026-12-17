import Foundation
import Testing
import WiettyCore

/// `ViewerAnswerFilter` takes a viewer's answers to terminal queries out of its
/// input, and nothing else: keys, mouse, focus, a clipboard reply and a paste pass
/// byte for byte. The model is the one answerer (issue 91).
@Suite struct ViewerAnswerFilterTests {
    private static func bytes(_ text: String) -> [UInt8] { Array(text.utf8) }
    private static let esc = "\u{1B}"
    private static let st = "\u{1B}\\"
    private static let bel = "\u{07}"

    /// One of each answer shape the model also gives.
    static let answers: [String] = [
        // Device attributes.
        "\(esc)[?62;22c", "\(esc)[?1;2c", "\(esc)[>1;10;0c", "\(esc)P!|00000000\(st)",
        // Cursor position, with the rows and columns no key has.
        "\(esc)[12;40R", "\(esc)[1;1R", "\(esc)[1;17R", "\(esc)[2;5R", "\(esc)[?12;40R", "\(esc)[?12;40;1R",
        // Status, colour scheme, modes, keyboard flags.
        "\(esc)[0n", "\(esc)[3n", "\(esc)[?997;1n", "\(esc)[?997;2n",
        "\(esc)[?2004;1$y", "\(esc)[4;2$y", "\(esc)[?1u", "\(esc)[?0u",
        // Colours, ended either way.
        "\(esc)]10;rgb:ffff/ffff/ffff\(bel)", "\(esc)]11;rgb:0000/0000/0000\(st)",
        "\(esc)]12;rgb:aaaa/bbbb/cccc\(st)", "\(esc)]4;1;rgb:cccc/0000/0000\(bel)",
        // Kitty's colours.
        "\(esc)]21;foreground=rgb:ff/ff/ff;background=rgb:28/2c/34\(st)", "\(esc)]21;cursor=\(bel)",
        // XTVERSION.
        "\(esc)P>|ghostty 1.2.0\(st)",
        // DECRQSS, a setting known and one not.
        "\(esc)P1$r0m\(st)", "\(esc)P1$r1;24r\(st)", "\(esc)P0$r\(st)",
        // XTGETTCAP, a capability known and one not.
        "\(esc)P1+r524742=38\(st)", "\(esc)P0+r78\(st)",
        // Kitty graphics replies, ended by ST: success and an error.
        "\(esc)_Gi=31;OK\(st)", "\(esc)_Gi=31;EINVAL: bad image\(st)",
        // Sizes.
        "\(esc)[4;600;800t", "\(esc)[6;17;8t", "\(esc)[8;24;80t", "\(esc)[9;50;200t",
        "\(esc)[48;24;80;600;800t",
    ]

    @Test(arguments: answers)
    func anAnswerIsDropped(_ answer: String) {
        var filter = ViewerAnswerFilter()
        let result = filter.scan(Self.bytes(answer))
        #expect(result.passed.isEmpty)
        #expect(!result.holding)
    }

    /// Typed input that looks like an escape sequence but is no answer.
    static let kept: [String] = [
        "\(esc)[A", "\(esc)[B", "\(esc)[1;5C", "\(esc)OP", "\(esc)[15~",
        // F3 with modifiers, the shape of a cursor report at row 1.
        "\(esc)[1;2R", "\(esc)[1;5R", "\(esc)[1;16R",
        // Kitty keyboard, with and without an event type.
        "\(esc)[97;5u", "\(esc)[1;5:3R",
        // SGR mouse, press and release, and an X10 report with its three bytes.
        "\(esc)[<0;10;5M", "\(esc)[<0;10;5m", "\(esc)[M !!",
        // Focus.
        "\(esc)[I", "\(esc)[O",
        // A clipboard reply: the program asked this Mac's pane for it.
        "\(esc)]52;c;aGVsbG8=\(st)", "\(esc)]52;c;aGVsbG8=\(bel)",
        // A DCS that is no answer (sixel), and a DECRQSS query, which only a program sends.
        "\(esc)Pq#0;2;0;0;0\(st)", "\(esc)P$qm\(st)",
        // An APC that is no kitty graphics reply.
        "\(esc)_Xhello\(st)", "\(esc)_\(st)",
        // Alt with a key, and a key behind it.
        "\(esc)x", "\(esc)\(esc)[A",
        // Text.
        "ls -la\r", "héllo",
    ]

    @Test(arguments: kept)
    func typedInputPasses(_ input: String) {
        var filter = ViewerAnswerFilter()
        let result = filter.scan(Self.bytes(input))
        #expect(result.passed == Self.bytes(input))
        #expect(!result.holding)
    }

    /// Answers among keys go, and the keys around them stay in order.
    @Test func onlyTheAnswersAmongKeysAreTakenOut() {
        var filter = ViewerAnswerFilter()
        let input = "a\(Self.esc)[?62;22cb\(Self.esc)[12;40R\(Self.esc)[Ac"
        let result = filter.scan(Self.bytes(input))
        #expect(result.passed == Self.bytes("ab\(Self.esc)[Ac"))
    }

    @Test func anAnswerSplitOverTwoScansIsDroppedWhole() {
        var filter = ViewerAnswerFilter()
        let first = filter.scan(Self.bytes("x\(Self.esc)[?62;"))
        #expect(first.passed == Self.bytes("x"))
        #expect(first.holding)
        let second = filter.scan(Self.bytes("22cy"))
        #expect(second.passed == Self.bytes("y"))
        #expect(!second.holding)
    }

    @Test func aColourAnswerSplitInItsTerminatorIsDroppedWhole() {
        var filter = ViewerAnswerFilter()
        #expect(filter.scan(Self.bytes("\(Self.esc)]11;rgb:0000/0000/0000\(Self.esc)")).holding)
        let second = filter.scan(Self.bytes("\\"))
        #expect(second.passed.isEmpty)
        #expect(!second.holding)
    }

    /// The hold limit passed: what was held goes on as it is, and the rest of the
    /// answer arriving afterwards is ordinary input.
    @Test func aSplitPrefixReleasedAfterTheLimitComesBackUnchanged() {
        var filter = ViewerAnswerFilter()
        let prefix = Self.bytes("\(Self.esc)[?62;")
        #expect(filter.scan(prefix) == (passed: [], holding: true))
        #expect(filter.release() == prefix)
        #expect(filter.release().isEmpty)
        #expect(filter.scan(Self.bytes("22c")) == (passed: Self.bytes("22c"), holding: false))
    }

    @Test func aKittyGraphicsReplySplitOverTwoScansIsDroppedWhole() {
        var filter = ViewerAnswerFilter()
        #expect(filter.scan(Self.bytes("\(Self.esc)_Gi=31;O")) == (passed: [], holding: true))
        #expect(filter.scan(Self.bytes("K\(Self.st)x")) == (passed: Self.bytes("x"), holding: false))
    }

    @Test func aNonGraphicsApcSplitOverTwoScansPassesWhole() {
        var filter = ViewerAnswerFilter()
        #expect(filter.scan(Self.bytes("\(Self.esc)_Xhe")).holding)
        let rest = filter.scan(Self.bytes("llo\(Self.st)"))
        #expect(rest.passed == Self.bytes("\(Self.esc)_Xhello\(Self.st)"))
        #expect(!rest.holding)
    }

    @Test func aKittyGraphicsReplyInsideAPastePasses() {
        var filter = ViewerAnswerFilter()
        let paste = "\(Self.esc)[200~\(Self.esc)_Gi=31;OK\(Self.st)\(Self.esc)[201~"
        #expect(filter.scan(Self.bytes(paste)).passed == Self.bytes(paste))
    }

    @Test func anIncompleteApcIsReleasedUnfilteredAfterTheLimit() {
        var filter = ViewerAnswerFilter()
        let prefix = Self.bytes("\(Self.esc)_Gi=31;OK")
        #expect(filter.scan(prefix) == (passed: [], holding: true))
        #expect(filter.release() == prefix)
        #expect(filter.scan(Self.bytes("\(Self.st)")).passed == Self.bytes(Self.st))
    }

    @Test func aPasteBetweenMarkersPassesByteForByte() {
        var filter = ViewerAnswerFilter()
        let paste = "\(Self.esc)[200~echo \(Self.esc)[?62;22c \(Self.esc)]11;rgb:0/0/0\(Self.bel)\(Self.esc)[201~"
        let result = filter.scan(Self.bytes(paste))
        #expect(result.passed == Self.bytes(paste))
        #expect(!result.holding)
        #expect(!filter.inPaste)
        // After the paste, answers go again.
        #expect(filter.scan(Self.bytes("\(Self.esc)[?62;22c")).passed.isEmpty)
    }

    /// A paste spread over reads, its end marker split too: nothing in it is held
    /// or dropped, and the filter knows where the paste ended.
    @Test func aPasteOverSeveralScansIsNeverHeld() {
        var filter = ViewerAnswerFilter()
        let reads = ["\(Self.esc)[200~a\(Self.esc)[?6", "2;22c\(Self.esc)[20", "1~"]
        var passed: [UInt8] = []
        for (index, read) in reads.enumerated() {
            let result = filter.scan(Self.bytes(read))
            #expect(!result.holding)
            passed += result.passed
            #expect(filter.inPaste == (index < 2))
        }
        #expect(passed == Self.bytes(reads.joined()))
    }

    /// The Escape key: a lone `ESC` at the end of a read goes at once.
    @Test func aLoneEscapePassesAtOnce() {
        var filter = ViewerAnswerFilter()
        #expect(filter.scan([0x1B]) == (passed: [0x1B], holding: false))
        #expect(filter.scan(Self.bytes("ab\(Self.esc)")) == (passed: Self.bytes("ab\(Self.esc)"), holding: false))
    }

    static let prefixes = ["\(esc)[", "\(esc)]", "\(esc)P", "\(esc)[?", "\(esc)]11;rgb:", "\(esc)[M!", "\(esc)_", "\(esc)_Gi=31;"]

    @Test(arguments: prefixes)
    func aPrefixIsHeldAndReleased(_ prefix: String) {
        var filter = ViewerAnswerFilter()
        #expect(filter.scan(Self.bytes(prefix)) == (passed: [], holding: true))
        #expect(filter.release() == Self.bytes(prefix))
        #expect(filter.scan(Self.bytes("z")) == (passed: Self.bytes("z"), holding: false))
    }

    /// A held prefix that turns out to be a key goes on with it.
    @Test func aHeldPrefixThatBecomesAKeyPasses() {
        var filter = ViewerAnswerFilter()
        #expect(filter.scan(Self.bytes("\(Self.esc)[")).holding)
        #expect(filter.scan(Self.bytes("A")) == (passed: Self.bytes("\(Self.esc)[A"), holding: false))
    }

    @Test func aSequencePastTheLongestHeldPasses() {
        var filter = ViewerAnswerFilter()
        let long = Self.bytes("\(Self.esc)]11;" + String(repeating: "f", count: ViewerAnswerFilter.maxHeld))
        let result = filter.scan(long)
        #expect(result.passed == long)
        #expect(!result.holding)
        // Its end, later, is ordinary input.
        #expect(filter.scan(Self.bytes(Self.st)).passed == Self.bytes(Self.st))
    }

    @Test func theLongestHeldIsHeld() {
        var filter = ViewerAnswerFilter()
        let long = Self.bytes("\(Self.esc)]11;" + String(repeating: "f", count: ViewerAnswerFilter.maxHeld - 5))
        #expect(long.count == ViewerAnswerFilter.maxHeld)
        #expect(filter.scan(long) == (passed: [], holding: true))
        #expect(filter.scan(Self.bytes(Self.bel)) == (passed: [], holding: false))
    }
}
