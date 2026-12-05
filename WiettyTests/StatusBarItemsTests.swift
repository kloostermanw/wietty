import Foundation
import Testing
import WiettyCore
@testable import Wietty

/// The two status bar items beside the MCP one: how many terminals, agents, managed
/// processes and tests are running (`RunningCountsTests` counts them from the channel
/// state), and how much memory the app uses.
@Suite struct RunningProcessCountsPresentationTests {
    @Test func summaryCountsEveryKind() {
        #expect(RunningProcessCounts(terminals: 0, agents: 0, processes: 0, tests: 0).summary == "0 running")
        #expect(RunningProcessCounts(terminals: 2, agents: 1, processes: 2, tests: 1).summary == "6 running")
    }

    @Test func detailNamesEachKindAndPluralises() {
        #expect(RunningProcessCounts(terminals: 1, agents: 0, processes: 1, tests: 0).detail
                == "1 terminal, 0 agents, 1 process and 0 tests running")
        #expect(RunningProcessCounts(terminals: 2, agents: 1, processes: 2, tests: 1).detail
                == "2 terminals, 1 agent, 2 processes and 1 test running")
    }
}

@Suite struct AppMemoryTests {
    /// The real reading, from this very test process. Not a value, only that the
    /// call works and returns something plausible for a running process.
    @Test func theFootprintOfThisProcessIsReadable() throws {
        let bytes = try #require(AppMemory.footprintBytes())
        #expect(bytes > 1_000_000)
    }

    @Test func formatsInBinaryUnitsLikeActivityMonitor() {
        #expect(AppMemory.format(bytes: 0) == "0 MB")
        #expect(AppMemory.format(bytes: 512 * 1024 * 1024) == "512 MB")
        #expect(AppMemory.format(bytes: 1023 * 1024 * 1024 + 1024 * 1023) == "1023 MB")
        #expect(AppMemory.format(bytes: 1024 * 1024 * 1024) == "1.0 GB")
        #expect(AppMemory.format(bytes: 1536 * 1024 * 1024) == "1.5 GB")
    }
}
