import Foundation
import MachO

/// Which code this process runs, as the linker's UUIDs of the two frameworks an app
/// and its server share: `WiettyCore` and `WiettyShared`. A version number would not
/// do, since two development builds share one. A server reports its own in the
/// `settings` part and a window compares it with its own (issue #84, phase 5 step 2).
package enum BuildIdentity {
    /// What stands for an image that is not loaded as one of its own.
    package static let unknown = "unknown"

    /// `<uuid of WiettyCore>+<uuid of WiettyShared>`, with `unknown` for an image that
    /// is not loaded as one of its own.
    package static let current = joined([uuid(ofImage: "WiettyCore"), uuid(ofImage: "WiettyShared")])

    /// Whether an identity names both images. Two builds that each failed to find an
    /// image report equal identities, so one that is not known says nothing about the
    /// code behind it, and whoever compares two must leave such a pair alone.
    package static func isKnown(_ identity: String) -> Bool {
        let parts = identity.split(separator: "+", omittingEmptySubsequences: false)
        return parts.count == 2 && !parts.contains { $0.isEmpty || $0 == unknown }
    }

    package static func joined(_ parts: [String?]) -> String {
        parts.map { $0 ?? unknown }.joined(separator: "+")
    }

    /// A package product linked into more than one target is a framework named
    /// `<product>_<hash>_PackageProduct`, so a name also matches that form.
    private static func isImage(named name: String, path: String) -> Bool {
        let file = (path as NSString).lastPathComponent
        return file == name || (file.hasPrefix(name + "_") && file.hasSuffix("_PackageProduct"))
    }

    /// The `LC_UUID` of the loaded image whose file is named `name` (or the package
    /// product of that name), or nil.
    package static func uuid(ofImage name: String) -> String? {
        for index in 0..<_dyld_image_count() {
            guard let raw = _dyld_get_image_name(index),
                  isImage(named: name, path: String(cString: raw)),
                  let header = _dyld_get_image_header(index) else { continue }
            return uuid(of: header)
        }
        return nil
    }

    private static func uuid(of header: UnsafePointer<mach_header>) -> String? {
        guard header.pointee.magic == MH_MAGIC_64 else { return nil }
        var cursor = UnsafeRawPointer(header).advanced(by: MemoryLayout<mach_header_64>.size)
        for _ in 0..<header.pointee.ncmds {
            let command = cursor.assumingMemoryBound(to: load_command.self).pointee
            if command.cmd == UInt32(LC_UUID) {
                return UUID(uuid: cursor.assumingMemoryBound(to: uuid_command.self).pointee.uuid).uuidString
            }
            cursor = cursor.advanced(by: Int(command.cmdsize))
        }
        return nil
    }
}
