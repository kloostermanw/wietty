import Foundation
import Testing

/// The frontend takes the core's `ProjectStore` in one place only: `ServerRuntime`, which
/// makes it and starts it. Every other file of `Wietty/` reaches the store's data over the
/// local control channel (the local section's `WorkspaceStore`), so phase 5 can move the
/// store into a process of its own without touching a view.
///
/// The check reads the sources as text. A line names the store when the word
/// `ProjectStore` stands in its code part, which is what comes before the first `//`. A
/// comment may name it: comments describe where a value comes from on the serving side.
/// Block comments (`/* */`) are not used in this code base, so they are not looked for,
/// and a line that holds `//` inside a string literal is cut there (a miss, never a false
/// alarm).
///
/// What it cannot see: a view that acts on the store without naming it, through
/// `ServerRuntime.servers` (`CoreServers`' dispatcher, source and event hub hold the
/// store). No view does, and a reviewer has to keep it so.
@Suite struct FrontendBoundaryTests {
    /// A line of a frontend file other than `ServerRuntime.swift` that names the store.
    struct Violation: Equatable, CustomStringConvertible {
        /// The path below the directory that was read, such as `ContentView.swift`.
        let file: String
        /// One based.
        let line: Int
        let text: String

        var description: String { "\(file):\(line): \(text.trimmingCharacters(in: .whitespaces))" }
    }

    /// The only file allowed to name the store in code.
    static let allowedFile = "ServerRuntime.swift"

    /// `Wietty/`, found from this file's own path: `WiettyTests/` and `Wietty/` are
    /// siblings at the repository's root.
    static var frontendDirectory: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Wietty", isDirectory: true)
    }

    /// Every `.swift` file under `directory`, read, with each line that names the store
    /// outside a comment, in a file other than `allowedFile`. Also returns how many files
    /// were read, so a directory that is not there cannot pass as a clean one.
    static func violations(in directory: URL) throws -> (files: Int, found: [Violation]) {
        let word = try Regex(#"\bProjectStore\b"#)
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
                if code.contains(word) {
                    found.append(Violation(file: String(relative), line: index + 1, text: line))
                }
            }
        }
        return (files, found)
    }

    @Test func onlyTheServerRuntimeNamesTheStoreInCode() throws {
        let result = try Self.violations(in: Self.frontendDirectory)
        // The frontend has well over a hundred files; a handful would mean the
        // directory was not the one meant.
        #expect(result.files > 50)
        #expect(result.found.isEmpty,
                "ProjectStore is named outside ServerRuntime.swift: \(result.found.map(\.description))")
    }

    /// The check finds a line that names the store, in a copy of a real source, by file
    /// and line, and passes a comment that names it and the same line in the one file
    /// allowed to.
    @Test func aLineNamingTheStoreInAScratchCopyIsFound() throws {
        let scratch = TestScratch.root.appendingPathComponent("boundary-\(UUID().uuidString)", isDirectory: true)
        let nested = scratch.appendingPathComponent("Nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let original = try String(contentsOf: Self.frontendDirectory.appendingPathComponent("NavBarView.swift"),
                                  encoding: .utf8)
        let lines = original.components(separatedBy: "\n")
        let added = "    let store: ProjectStore"
        let edited = (lines + [
            "// The store is a ProjectStore on the serving side.",
            "    /// Read from `ProjectStore.launch`.",
            "    let other: ProjectStoreLike",
            added,
        ]).joined(separator: "\n")
        try edited.write(to: nested.appendingPathComponent("NavBarView.swift"), atomically: true, encoding: .utf8)
        try added.write(to: scratch.appendingPathComponent(Self.allowedFile), atomically: true, encoding: .utf8)
        // A file that is not Swift is not read.
        try added.write(to: scratch.appendingPathComponent("Notes.txt"), atomically: true, encoding: .utf8)

        let result = try Self.violations(in: scratch)

        #expect(result.files == 2)
        #expect(result.found == [Violation(file: "Nested/NavBarView.swift", line: lines.count + 4, text: added)])
    }
}
