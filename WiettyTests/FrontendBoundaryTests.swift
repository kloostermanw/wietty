import Foundation
import Testing

/// The frontend takes the core in one place only: `ServerRuntime`, which makes the core
/// (`CoreRuntime`), starts it and stops it. Every other file of `Wietty/` reaches the
/// store's data over the local control channel (the local section's `WorkspaceStore`)
/// and a terminal over the stream's socket, so phase 5 can move the core into a process
/// of its own without touching a view.
///
/// The check reads the sources as text. A line names a core type when one of
/// `forbiddenNames` stands in its code part, which is what comes before the first `//`,
/// as a whole word (no letter, digit or underscore on either side, so `Name.member`
/// counts): `UnavailableTerminalService` does not name `TerminalService`. A
/// comment may name them: comments describe where a value comes from on the serving
/// side. Block comments (`/* */`) are not used in this code base, so they are not looked
/// for, and a line that holds `//` inside a string literal is cut there (a miss, never a
/// false alarm).
@Suite struct FrontendBoundaryTests {
    /// A line of a frontend file other than `ServerRuntime.swift` that names a core type.
    struct Violation: Equatable, CustomStringConvertible {
        /// The path below the directory that was read, such as `ContentView.swift`.
        let file: String
        /// One based.
        let line: Int
        /// The first of `forbiddenNames` the line names.
        let name: String
        let text: String

        var description: String {
            "\(file):\(line): \(name): \(text.trimmingCharacters(in: .whitespaces))"
        }
    }

    /// The core's types a frontend file may not name in code: the store, the core and
    /// its servers, the control channel's parts, the terminal stack and what it hands
    /// out. `RemoteServer` and `MCPServerHost` are not in it yet: Settings reads their
    /// `defaultPort` (`ServerSettingsEdits`), a constant that has still to move.
    static let forbiddenNames = ["ProjectStore", "CoreRuntime", "CoreServers", "GhosttyStack",
                                 "GhosttyService", "TerminalService", "PaneStreamHub",
                                 "ScreenStreaming", "SessionMonitoring", "LocalStreamServer",
                                 "LocalControlServer", "ControlDispatcher", "ControlStateSource",
                                 "ControlEventHub", "TerminalProfileKeeper", "GhosttyMonitor"]

    /// The only file allowed to name them in code.
    static let allowedFile = "ServerRuntime.swift"

    /// `Wietty/`, found from this file's own path: `WiettyTests/` and `Wietty/` are
    /// siblings at the repository's root.
    static var frontendDirectory: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Wietty", isDirectory: true)
    }

    /// Every `.swift` file under `directory`, read, with each line that names a core
    /// type outside a comment, in a file other than `allowedFile`. Also returns how many
    /// files were read, so a directory that is not there cannot pass as a clean one.
    static func violations(in directory: URL) throws -> (files: Int, found: [Violation]) {
        // Not `\b`: Swift's default word boundary does not break at a `.` between
        // letters, so `ProjectStore.member` would pass. Nor a lookbehind, which Swift's
        // `Regex` does not support: the character before is matched instead.
        let words = try forbiddenNames.map { name in
            (name, try Regex("(^|[^A-Za-z0-9_])\(name)([^A-Za-z0-9_]|$)"))
        }
        let base = directory.resolvingSymlinksInPath().path
        guard let walker = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil) else {
            return (0, [])
        }
        var files = 0
        var found: [Violation] = []
        let paths = walker.compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" }
            .map { $0.resolvingSymlinksInPath() }
            .sorted { $0.path < $1.path }
        for url in paths {
            files += 1
            let relative = String(url.path.dropFirst(base.count)).trimmingPrefix("/")
            // By its path below the directory, so a file of the same name in a
            // subdirectory is not exempt.
            guard relative != allowedFile else { continue }
            let source = try String(contentsOf: url, encoding: .utf8)
            for (index, line) in source.components(separatedBy: "\n").enumerated() {
                let code = line.components(separatedBy: "//").first ?? ""
                if let match = words.first(where: { code.contains($0.1) }) {
                    found.append(Violation(file: String(relative), line: index + 1, name: match.0, text: line))
                }
            }
        }
        return (files, found)
    }

    @Test func onlyTheServerRuntimeNamesACoreTypeInCode() throws {
        let result = try Self.violations(in: Self.frontendDirectory)
        // The frontend has well over a hundred files; a handful would mean the
        // directory was not the one meant.
        #expect(result.files > 50)
        #expect(result.found.isEmpty,
                "A core type is named outside ServerRuntime.swift: \(result.found.map(\.description))")
    }

    /// The check finds a line that names a core type, in a copy of a real source, by
    /// file, line and name, and passes a comment that names one, a longer word that
    /// holds one, and the same line in the one file allowed to.
    @Test func aLineNamingACoreTypeInAScratchCopyIsFound() throws {
        let scratch = TestScratch.root.appendingPathComponent("boundary-\(UUID().uuidString)", isDirectory: true)
        let nested = scratch.appendingPathComponent("Nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let original = try String(contentsOf: Self.frontendDirectory.appendingPathComponent("NavBarView.swift"),
                                  encoding: .utf8)
        let lines = original.components(separatedBy: "\n")
        let store = "    let store: ProjectStore"
        let core = "    let core = CoreRuntime()"
        let edited = (lines + [
            "// The store is a ProjectStore on the serving side.",
            "    /// Read from `ProjectStore.launch`.",
            "    let other: ProjectStoreLike",
            "    let unavailable: UnavailableTerminalService",
            store,
            core,
        ]).joined(separator: "\n")
        try edited.write(to: nested.appendingPathComponent("NavBarView.swift"), atomically: true, encoding: .utf8)
        try store.write(to: scratch.appendingPathComponent(Self.allowedFile), atomically: true, encoding: .utf8)
        // A file that is not Swift is not read.
        try store.write(to: scratch.appendingPathComponent("Notes.txt"), atomically: true, encoding: .utf8)

        let result = try Self.violations(in: scratch)

        #expect(result.files == 2)
        #expect(result.found == [
            Violation(file: "Nested/NavBarView.swift", line: lines.count + 5, name: "ProjectStore", text: store),
            Violation(file: "Nested/NavBarView.swift", line: lines.count + 6, name: "CoreRuntime", text: core),
        ])
    }

    /// Every name of the list is found, each as a whole word, in every form code names
    /// a type in, and not as a part of a longer word.
    @Test(arguments: forbiddenNames)
    func eachForbiddenNameIsFound(_ name: String) throws {
        let scratch = TestScratch.root.appendingPathComponent("boundary-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let found = [
            "    let value = \(name).member",
            "    let value = \(name)(path: \"x\")",
            "    let value: \(name)",
            "    let value: any \(name)",
            "    let values: [\(name)] = []",
        ]
        let passed = [
            "    let longer: \(name)Suffix",
            "    let longer: Prefix\(name)",
            "    let longer = \(name)_x",
        ]
        try (found + passed).joined(separator: "\n")
            .write(to: scratch.appendingPathComponent("View.swift"), atomically: true, encoding: .utf8)

        let result = try Self.violations(in: scratch)

        #expect(result.found == found.enumerated().map { index, line in
            Violation(file: "View.swift", line: index + 1, name: name, text: line)
        })
    }
}
