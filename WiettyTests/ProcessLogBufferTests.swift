import Testing
import WiettyCore
@testable import Wietty

@Suite struct ProcessLogBufferTests {
    @Test func stripsAnsiEscapeSequences() {
        #expect(stripANSI("\u{1B}[31mred\u{1B}[0m") == "red")
        #expect(stripANSI("plain") == "plain")
        #expect(stripANSI("\u{1B}[2J\u{1B}[Hcleared") == "cleared")
    }

    @Test func splitsChunksIntoLines() {
        var buffer = ProcessLogBuffer(limit: 100)
        buffer.append("one\ntwo\n")
        buffer.append("three")
        #expect(buffer.lines == ["one", "two", "three"])
    }

    @Test func appendsToOpenTrailingLine() {
        var buffer = ProcessLogBuffer(limit: 100)
        buffer.append("par")
        buffer.append("tial\ndone\n")
        #expect(buffer.lines == ["partial", "done"])
    }

    @Test func capsAtLimitKeepingMostRecent() {
        var buffer = ProcessLogBuffer(limit: 3)
        buffer.append("1\n2\n3\n4\n5\n")
        #expect(buffer.lines == ["3", "4", "5"])
    }

    @Test func stripsAnsiOnAppendAndClears() {
        var buffer = ProcessLogBuffer(limit: 10)
        buffer.append("\u{1B}[32mok\u{1B}[0m\n")
        #expect(buffer.lines == ["ok"])
        buffer.clear()
        #expect(buffer.lines == [])
    }

    @Test func carriageReturnOverwritesFromLineStart() {
        var buffer = ProcessLogBuffer(limit: 100)
        buffer.append("aaaa\rbb")
        #expect(buffer.lines == ["bbaa"])
    }

    @Test func carriageReturnRewritesProgressLineInPlace() {
        var buffer = ProcessLogBuffer(limit: 100)
        buffer.append("progress 10%\rprogress 20%\rprogress 30%")
        #expect(buffer.lines == ["progress 30%"])
    }

    @Test func crlfSplitsIntoLinesWithinOneChunk() {
        var buffer = ProcessLogBuffer(limit: 100)
        buffer.append("line1\r\nline2\r\n")
        #expect(buffer.lines == ["line1", "line2"])
    }

    @Test func crlfSplitAcrossChunksStillBreaksTheLine() {
        var buffer = ProcessLogBuffer(limit: 100)
        buffer.append("line1\r")
        buffer.append("\nline2\n")
        #expect(buffer.lines == ["line1", "line2"])
    }

    @Test func carriageReturnCollapsesAcrossChunks() {
        var buffer = ProcessLogBuffer(limit: 100)
        buffer.append("10%\r")
        buffer.append("20%\n")
        #expect(buffer.lines == ["20%"])
    }

    @Test func progressBarDoesNotGrowUnbounded() {
        var buffer = ProcessLogBuffer(limit: 100, lineLimit: 64)
        for i in 0..<1000 { buffer.append("\rprogress \(i)%") }
        #expect(buffer.lines.count == 1)
        #expect((buffer.lines.first?.count ?? 0) <= 64)
    }

    @Test func capsLineLengthKeepingMostRecentOpenLine() {
        var buffer = ProcessLogBuffer(limit: 100, lineLimit: 5)
        buffer.append("abcdefgh")
        #expect(buffer.lines == ["defgh"])
    }

    @Test func capsLineLengthOnCompletedLine() {
        var buffer = ProcessLogBuffer(limit: 100, lineLimit: 5)
        buffer.append("abcdefgh\n")
        #expect(buffer.lines == ["defgh"])
    }

    @Test func identifiedLinesStartAtZeroAndMatchLines() {
        var buffer = ProcessLogBuffer(limit: 100)
        buffer.append("one\ntwo\nthree")
        let identified = Array(buffer.identifiedLines)
        #expect(identified.map(\.id) == [0, 1, 2])
        #expect(identified.map(\.text) == ["one", "two", "three"])
    }

    @Test func trimmingKeepsSurvivingLineIdentitiesStable() {
        var buffer = ProcessLogBuffer(limit: 3)
        buffer.append("1\n2\n3\n")
        // "3" is the newest surviving line; capture its id before any trim.
        let three = buffer.identifiedLines.first { $0.text == "3" }
        #expect(three?.id == 2)
        // Appending past the cap trims "1" and "2" from the front. "3" keeps its id.
        buffer.append("4\n5\n")
        #expect(buffer.lines == ["3", "4", "5"])
        let threeAfter = buffer.identifiedLines.first { $0.text == "3" }
        #expect(threeAfter?.id == 2)
    }

    @Test func identitiesAreStrictlyMonotonicAndUnique() {
        var buffer = ProcessLogBuffer(limit: 3)
        buffer.append("1\n2\n3\n4\n5\n")
        let ids = buffer.identifiedLines.map(\.id)
        #expect(ids == [2, 3, 4])
        #expect(Set(ids).count == ids.count)
    }

    @Test func openTrailingLineKeepsIdentityWhileOverwritten() {
        var buffer = ProcessLogBuffer(limit: 100)
        buffer.append("done\n")
        buffer.append("progress 10%")
        let before = buffer.identifiedLines.first { $0.text.hasPrefix("progress") }
        #expect(before?.id == 1)
        buffer.append("\rprogress 20%")
        let after = buffer.identifiedLines.first { $0.text.hasPrefix("progress") }
        #expect(after?.id == 1)
        #expect(after?.text == "progress 20%")
    }

    @Test func openTrailingLineKeepsIdentityWhenExtendedAcrossChunks() {
        var buffer = ProcessLogBuffer(limit: 100)
        buffer.append("par")
        let before = buffer.identifiedLines.first
        #expect(before?.id == 0)
        buffer.append("tial")
        let after = buffer.identifiedLines.first
        #expect(after?.id == 0)
        #expect(after?.text == "partial")
    }

    @Test func clearContinuesIdentitiesAfterTheLastLine() {
        // Trim first so `firstLineNumber` has advanced (to 2) before the clear.
        var buffer = ProcessLogBuffer(limit: 3)
        buffer.append("1\n2\n3\n4\n5\n")
        buffer.clear()
        buffer.append("fresh\n")
        #expect(buffer.identifiedLines.map(\.id) == [5])
    }

    @Test func clearWithAnOpenLineTakesItsNumberWithIt() {
        var buffer = ProcessLogBuffer(limit: 100)
        buffer.append("a\nb\nopen")
        buffer.clear()
        #expect(buffer.end == 3)
        buffer.append("next\n")
        #expect(buffer.identifiedLines.map(\.id) == [3])
    }

    @Test func endAndSettledEndOfAnEmptyBuffer() {
        let buffer = ProcessLogBuffer()
        #expect(buffer.end == 0)
        #expect(buffer.settledEnd == 0)
    }

    @Test func endAndSettledEndWithAClosedLastLine() {
        var buffer = ProcessLogBuffer()
        buffer.append("a\nb\n")
        #expect(buffer.end == 2)
        #expect(buffer.settledEnd == 2)
    }

    @Test func settledEndLeavesOutAnOpenLastLine() {
        var buffer = ProcessLogBuffer()
        buffer.append("a\nb")
        #expect(buffer.end == 2)
        #expect(buffer.settledEnd == 1)
    }

    @Test func endAndSettledEndAfterATrim() {
        var buffer = ProcessLogBuffer(limit: 3)
        buffer.append("1\n2\n3\n4\n5\n")
        #expect(buffer.end == 5)
        #expect(buffer.settledEnd == 5)
        buffer.append("six")
        #expect(buffer.end == 6)
        #expect(buffer.settledEnd == 5)
    }

    @Test func endAndSettledEndAfterAClear() {
        var buffer = ProcessLogBuffer()
        buffer.append("a\nb\nopen")
        buffer.clear()
        #expect(buffer.end == 3)
        #expect(buffer.settledEnd == 3)
        buffer.append("x\n")
        buffer.clear()
        #expect(buffer.end == 4)
        #expect(buffer.settledEnd == 4)
    }

    @Test func lineByNumberInAndOutOfRange() {
        var buffer = ProcessLogBuffer(limit: 3)
        #expect(buffer.line(0) == nil)
        buffer.append("1\n2\n3\n4\n5\n")
        #expect(buffer.line(1) == nil)  // trimmed
        #expect(buffer.line(2) == "3")
        #expect(buffer.line(4) == "5")
        #expect(buffer.line(5) == nil)  // not written yet
        #expect(buffer.line(-1) == nil)
        buffer.clear()
        #expect(buffer.line(4) == nil)  // cleared
        buffer.append("new\n")
        #expect(buffer.line(5) == "new")
    }

    @Test func completingOpenLineAndStartingANewOneInOneChunkKeepsIds() {
        var buffer = ProcessLogBuffer(limit: 100)
        buffer.append("par")
        // The same chunk closes the open line ("partial") and opens a new one
        // ("next"): the completed line must keep its id and the new one takes the
        // next id, not the other way around.
        buffer.append("tial\nnext")
        let identified = Array(buffer.identifiedLines)
        #expect(identified.map(\.id) == [0, 1])
        #expect(identified.map(\.text) == ["partial", "next"])
    }

    @Test func identifiedLinesIsEmptyForAFreshBuffer() {
        let buffer = ProcessLogBuffer(limit: 100)
        #expect(buffer.identifiedLines.count == 0)
        #expect(buffer.identifiedLines.isEmpty)
    }

    @Test func identifiedLinesSupportsDirectRandomAccess() {
        var buffer = ProcessLogBuffer(limit: 100)
        buffer.append("a\nb\nc\n")
        let identified = buffer.identifiedLines
        #expect(identified.count == 3)
        #expect(identified[1] == LogLine(id: 1, text: "b"))
        #expect(identified.last == LogLine(id: 2, text: "c"))
    }
}
