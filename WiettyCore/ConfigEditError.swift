import Foundation

/// Why a change to a workspace's config was refused. Thrown by the store's config
/// members, so a caller learns the reason from the store itself and no frontend or
/// dispatcher has to guess it from the state.
package enum ConfigEditError: Error, Equatable {
    case unknownWorkspace, unknownRow, unknownItem
    /// The item an edit replaces was renamed or removed meanwhile.
    case itemGone
    case syncOff, syncOn, approvalPending, unreadable
    case emptyName, nameTaken, emptySlot, slotTaken, badPosition
    /// The system's words for a file that could not be written.
    case writeFailed(String)
}
