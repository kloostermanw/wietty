import Foundation
import WiettyShared

/// The folders of a folder on this Mac, for `fs.list`: what a client's folder browser
/// shows when it adds a workspace. Nothing is written, and nothing below the listed
/// folder is looked at except its entries: each is checked for being a folder, and each
/// one kept is checked for a `.git` and a `wietty.json` of its own and has its path
/// resolved (a few file system calls per entry, none of them reading a file or
/// listing a folder).
package enum DirectoryLister {
    /// The most entries an answer holds.
    package static let limit = 2000

    /// - Parameters:
    ///   - path: the folder, or nil for `home`. `~` and `~/…` are expanded against `home`.
    ///     A path that is not absolute after that is no folder.
    ///   - hidden: whether folders whose name starts with a dot are listed.
    ///   - home: the server user's home folder.
    ///   - workspaces: the workspaces' ids by their folder with every symlink resolved,
    ///     which is what `ProjectStore.workspacesByResolvedPath()` makes. The caller makes
    ///     it once per call and this resolves each kept entry's path once to look it up,
    ///     so an entry is marked when it is the same folder as a workspace added through
    ///     a symlink, as `ProjectStore.workspace(atFolder:)` finds it.
    /// - Returns: the answer's `path` is standardized (not resolved), `parent` is nil at
    ///   `/`. Only folders, a symlink to a folder counting as one, sorted by
    ///   `localizedStandardCompare`, at most `limit` with `truncated` when more exist.
    /// - Throws: `invalid` for a path that is no folder or does not exist, `failed` when
    ///   the folder cannot be read.
    package static func list(path: String?, hidden: Bool, home: String,
                             workspaces: [String: UUID],
                             fileManager: FileManager = .default) throws(ControlError) -> DirectoryListing {
        let notAFolder = ControlError(code: ControlErrorCode.invalid, message: "Not a folder.")
        let expanded = expand(path, home: home)
        guard expanded.hasPrefix("/") else { throw notAFolder }
        let folder = URL(fileURLWithPath: expanded).standardizedFileURL
        var isDirectory: ObjCBool = false
        // Follows a symlink, so a link to a folder is a folder.
        guard fileManager.fileExists(atPath: folder.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { throw notAFolder }
        let names: [String]
        do {
            names = try fileManager.contentsOfDirectory(atPath: folder.path)
        } catch {
            throw ControlError(code: ControlErrorCode.failed, message: "The folder could not be read.")
        }

        let folders = names.filter { name in
            guard hidden || !name.hasPrefix(".") else { return false }
            var isFolder: ObjCBool = false
            return fileManager.fileExists(atPath: folder.appendingPathComponent(name).path,
                                          isDirectory: &isFolder) && isFolder.boolValue
        }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }

        let entries = folders.prefix(limit).map { name -> DirectoryEntry in
            let url = folder.appendingPathComponent(name)
            var isFile: ObjCBool = false
            let config = fileManager.fileExists(atPath: url.appendingPathComponent("wietty.json").path,
                                                isDirectory: &isFile) && !isFile.boolValue
            return DirectoryEntry(
                name: name,
                git: fileManager.fileExists(atPath: url.appendingPathComponent(".git").path),
                config: config,
                workspace: workspaces[url.resolvingSymlinksInPath().path])
        }
        return DirectoryListing(path: folder.path, parent: folder.path == "/" ? nil : folder.deletingLastPathComponent().path,
                                entries: entries, truncated: folders.count > limit)
    }

    /// `~` and `~/…` against `home`, anything else as it is.
    package static func expand(_ path: String?, home: String) -> String {
        guard let path else { return home }
        if path == "~" { return home }
        if path.hasPrefix("~/") { return home + String(path.dropFirst(1)) }
        return path
    }
}
