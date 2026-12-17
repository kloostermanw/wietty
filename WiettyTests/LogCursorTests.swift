import Testing
import WiettyCore
import WiettyShared
@testable import Wietty

/// The cursor of one subscriber in one log. Each test applies what the cursor returns
/// with the package's `LogLines`, as a client does, and compares that with the buffer.
@Suite struct LogCursorTests {
    private static let large = ControlProtocol.maxLogMessageSize

    /// A client: what it holds after every message the cursor returned so far.
    private struct Client {
        var cursor = LogCursor()
        var lines = LogLines()
        /// The messages of the last `catchUp`.
        var messages: [(first: Int, from: Int, lines: [String])] = []

        /// Takes messages until the cursor is up to date.
        mutating func catchUp(_ buffer: ProcessLogBuffer, budget: Int = large) {
            messages = []
            while let message = cursor.next(from: buffer, budget: budget) {
                messages.append(message)
                lines.apply(LogChunk(subscription: 1, first: message.first, from: message.from,
                                     lines: message.lines))
                // A cursor that never catches up would loop: a message per line is the most.
                guard messages.count <= buffer.lines.count + 1 else {
                    Issue.record("the cursor never caught up")
                    return
                }
            }
        }
    }

    private func expectSame(_ client: Client, _ buffer: ProcessLogBuffer,
                            sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(client.lines.first == buffer.firstLineNumber, sourceLocation: sourceLocation)
        #expect(client.lines.texts == buffer.lines, sourceLocation: sourceLocation)
    }

    @Test func theHistoryOfAnEmptyLogIsOneMessageWithNoLines() throws {
        let buffer = ProcessLogBuffer()
        var client = Client()
        client.catchUp(buffer)
        #expect(client.messages.count == 1)
        let message = try #require(client.messages.first)
        #expect(message.first == 0 && message.from == 0 && message.lines.isEmpty)
        expectSame(client, buffer)
    }

    @Test func theHistoryOfAFilledLogIsItsLinesFromFirst() throws {
        var buffer = ProcessLogBuffer()
        buffer.append("one\ntwo\nthr")
        var client = Client()
        client.catchUp(buffer)
        #expect(client.messages.count == 1)
        let message = try #require(client.messages.first)
        #expect(message.first == 0 && message.from == 0 && message.lines == ["one", "two", "thr"])
        expectSame(client, buffer)
    }

    @Test func anAppendSendsTheNewLinesOnly() throws {
        var buffer = ProcessLogBuffer()
        buffer.append("one\ntwo\n")
        var client = Client()
        client.catchUp(buffer)
        buffer.append("three\nfour\n")
        client.catchUp(buffer)
        #expect(client.messages.count == 1)
        let message = try #require(client.messages.first)
        #expect(message.from == 2 && message.lines == ["three", "four"])
        expectSame(client, buffer)
    }

    @Test func anOverwrittenOpenLineIsSentAgain() throws {
        var buffer = ProcessLogBuffer()
        buffer.append("done\nprogress 10%")
        var client = Client()
        client.catchUp(buffer)
        buffer.append("\rprogress 20%")
        client.catchUp(buffer)
        let message = try #require(client.messages.first)
        #expect(client.messages.count == 1)
        #expect(message.from == 1 && message.lines == ["progress 20%"])
        expectSame(client, buffer)

        // The open line settles, and the next line follows it.
        buffer.append("\rprogress 100%\nnext\n")
        client.catchUp(buffer)
        expectSame(client, buffer)
    }

    @Test func anUnchangedOpenLineIsNotSentAgain() {
        var buffer = ProcessLogBuffer()
        buffer.append("one\npart")
        var cursor = LogCursor()
        #expect(cursor.next(from: buffer, budget: Self.large) != nil)
        #expect(cursor.next(from: buffer, budget: Self.large) == nil)
        // Overwritten with the same text: still nothing new.
        buffer.append("\rpart")
        #expect(cursor.next(from: buffer, budget: Self.large) == nil)
    }

    @Test func anOpenLineThatSettlesUnchangedIsNotSentAgain() throws {
        var buffer = ProcessLogBuffer()
        buffer.append("one\npart")
        var client = Client()
        client.catchUp(buffer)
        buffer.append("\nnext\n")
        client.catchUp(buffer)
        let message = try #require(client.messages.first)
        #expect(message.from == 2 && message.lines == ["next"])
        expectSame(client, buffer)
    }

    @Test func aTrimPastTheCursorRaisesFromToTheFirstLine() throws {
        var buffer = ProcessLogBuffer(limit: 5)
        buffer.append("0\n1\n2\n")
        var client = Client()
        client.catchUp(buffer)
        // Ten more lines: the five kept start beyond what the client has.
        buffer.append((3..<13).map { "\($0)\n" }.joined())
        client.catchUp(buffer)
        let message = try #require(client.messages.first)
        #expect(message.first == 8 && message.from == 8)
        expectSame(client, buffer)
    }

    @Test func aTrimBehindTheCursorMovesFirstOnly() throws {
        var buffer = ProcessLogBuffer(limit: 5)
        buffer.append("0\n1\n2\n3\n4\n")
        var client = Client()
        client.catchUp(buffer)
        buffer.append("5\n")
        client.catchUp(buffer)
        let message = try #require(client.messages.first)
        #expect(message.first == 1 && message.from == 5 && message.lines == ["5"])
        expectSame(client, buffer)
    }

    @Test func aClearTellsTheNewFirstWithNoLines() throws {
        var buffer = ProcessLogBuffer()
        buffer.append("one\ntwo\nopen")
        var client = Client()
        client.catchUp(buffer)
        buffer.clear()
        client.catchUp(buffer)
        let message = try #require(client.messages.first)
        #expect(client.messages.count == 1)
        #expect(message.first == 3 && message.from == 3 && message.lines.isEmpty)
        expectSame(client, buffer)

        // And the log refills from the number after the last one.
        buffer.append("again\n")
        client.catchUp(buffer)
        expectSame(client, buffer)
        #expect(client.lines.first == 3)
    }

    @Test func aClearFollowedAtOnceByNewLinesIsOneMessage() throws {
        var buffer = ProcessLogBuffer()
        buffer.append("one\ntwo\nopen")
        var client = Client()
        client.catchUp(buffer)
        buffer.clear()
        buffer.append("three\nfour")
        client.catchUp(buffer)
        let message = try #require(client.messages.first)
        #expect(client.messages.count == 1)
        #expect(message.first == 3 && message.from == 3 && message.lines == ["three", "four"])
        expectSame(client, buffer)
    }

    @Test func aTrimPastTheCursorInTheMiddleOfAHistoryIsCaughtUp() throws {
        var buffer = ProcessLogBuffer(limit: 10)
        buffer.append((0..<10).map { "line\($0 + 10)\n" }.joined())
        // Three lines a message: each is 8 bytes of JSON and a separator.
        let budget = 27
        var client = Client()
        let next = client.cursor.next(from: buffer, budget: budget)
        let part = try #require(next)
        #expect(part.lines == ["line10", "line11", "line12"])
        client.lines.apply(LogChunk(subscription: 1, first: part.first, from: part.from, lines: part.lines))

        // Fifteen more: the ten kept start past the three lines sent.
        buffer.append((10..<25).map { "line\($0 + 10)\n" }.joined())
        client.catchUp(buffer, budget: budget)
        #expect(client.messages.first?.first == 15)
        #expect(client.messages.first?.from == 15)
        #expect(client.messages.allSatisfy { $0.lines.count <= 3 })
        expectSame(client, buffer)
    }

    @Test func aFullHistoryOfLongLinesComesInSeveralMessagesWithinTheBudget() {
        var buffer = ProcessLogBuffer()
        // A character JSON escapes, so a line's JSON is larger than its text.
        let line = String(repeating: "a\"", count: 4096)
        for _ in 0..<5000 { buffer.append(line + "\n") }
        #expect(buffer.lines.count == 5000)

        var client = Client()
        client.catchUp(buffer, budget: 1024 * 1024)
        #expect(client.messages.count > 1)
        for message in client.messages {
            let size = message.lines.reduce(0) { $0 + ControlCodec.jsonStringSize($1) + 1 }
            #expect(size <= 1024 * 1024)
        }
        #expect(client.messages.first?.from == 0)
        expectSame(client, buffer)
    }

    @Test func aLineLargerThanASmallBudgetIsSentAlone() {
        var buffer = ProcessLogBuffer()
        buffer.append("a long first line\nanother long line\nx\n")
        var client = Client()
        client.catchUp(buffer, budget: 4)
        #expect(client.messages.map(\.lines) == [["a long first line"], ["another long line"], ["x"]])
        expectSame(client, buffer)
    }
}
