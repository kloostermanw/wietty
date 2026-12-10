import Foundation

/// A change to the server's settings, as the control channel asks for it. Every field
/// is optional and a nil one is left as it is. The three intervals are separate so a
/// client can move one tier without sending the others.
package struct SettingsChange: Equatable {
    package var scrollbackLines: Int?
    package var fast: Int?
    package var normal: Int?
    package var slow: Int?
    package var notificationSource: NotificationSource?
    package var remoteEnabled: Bool?
    package var remotePort: Int?
    package var mcpPort: Int?

    package init(scrollbackLines: Int? = nil, fast: Int? = nil, normal: Int? = nil, slow: Int? = nil,
                 notificationSource: NotificationSource? = nil, remoteEnabled: Bool? = nil,
                 remotePort: Int? = nil, mcpPort: Int? = nil) {
        self.scrollbackLines = scrollbackLines
        self.fast = fast
        self.normal = normal
        self.slow = slow
        self.notificationSource = notificationSource
        self.remoteEnabled = remoteEnabled
        self.remotePort = remotePort
        self.mcpPort = mcpPort
    }
}

/// Why a change to the settings or the agent list was refused. The dispatcher maps each
/// case to one error code and one message.
package enum SettingsEditError: Error, Equatable {
    /// The file could not be written, so nothing was kept.
    case writeFailed
    case unknownAgent
    case emptyName
    case emptyCommand
    /// A position outside the list.
    case badPosition
}
