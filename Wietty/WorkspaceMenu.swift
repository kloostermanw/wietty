import Foundation
import WiettyShared

/// One entry in a workspace card's context menu.
///
/// Values rather than closures, so the menu's shape can be asserted without a card
/// and without a click. `WorkspaceCardView` maps each one onto the action it stands
/// for, which is the part that needs the card.
enum WorkspaceMenuItem: Equatable, Identifiable {
    case addTerminal
    /// A submenu over the configured agents, each starting one with its default
    /// arguments.
    case addAgent
    /// The same list, each entry first asking what to run the agent with.
    case addAgentWithArgs
    /// A submenu over the workspace's configured `checks`, each a submenu of its own
    /// offering "Run" (run that check now), "Stop" (while it runs), "Open log" (its
    /// output in the pane) and "Clear log". Offered where the section has jobs
    /// (`SectionActions.jobs`): a store with a `jobs` part, this Mac's or another's.
    case checks
    /// Claude by name, offered exactly where there are no agent submenus: a section
    /// whose agent list is empty (a Mac of 2.0.0 sends none, a Mac with no agents
    /// sends an empty one).
    case addClaude
    case addWorkspace
    case separator
    case editWorkspace
    case renameWorkspace
    /// Gives a renamed workspace back its own name. Offered only for one that has a
    /// name of its own (`WorkspaceCardActions.canResetName`).
    case resetWorkspaceName
    /// A submenu over the section's groups, None, and New group….
    case workspaceGroup
    case enableConfigSync
    case removeWorkspace

    var id: String { String(describing: self) }

    /// The item's label, and empty for the separator, which has none.
    var title: String {
        switch self {
        case .addTerminal: return "Add Terminal"
        case .addAgent: return "Add Agent"
        case .addAgentWithArgs: return "Add Agent with args"
        case .checks: return "Checks"
        case .addClaude: return "Claude"
        case .addWorkspace: return "Add workspace…"
        case .separator: return ""
        case .editWorkspace: return "Edit workspace…"
        case .renameWorkspace: return "Rename workspace…"
        case .resetWorkspaceName: return "Reset name"
        case .workspaceGroup: return "Group"
        case .enableConfigSync: return "Enable config sync"
        case .removeWorkspace: return "Remove"
        }
    }

    /// Whether this item is a submenu built from the agent list, so an agent added
    /// in Settings appears under both without either being rebuilt.
    var isAgentSubmenu: Bool { self == .addAgent || self == .addAgentWithArgs }
}

/// The menu itself: which items a card offers and in what order.
enum WorkspaceMenu {
    /// What an empty `Checks` submenu says, disabled. Checks are defined in the
    /// workspace's `wietty.json` rather than in Settings, so unlike `noAgents` it
    /// points there instead.
    static let noChecks = "No checks configured. Add them in wietty.json."

    /// The items follow from what the section can do (`SectionActions`): an item is
    /// offered when its action exists, and not otherwise. A section with every action
    /// gets the full menu, and one with only the requests of the control channel gets
    /// the things that channel can open.
    ///
    /// Rename, Reset name, Group and Remove manage the workspace on the section's
    /// store, and are offered only where that store manages (`card.canManage`): in
    /// every section of a Mac that sends a `groups` part, this Mac's own and
    /// another's, and in none of a Mac of 2.1.0 (D7).
    ///
    /// The two submenus are offered where the section's store has agents, and "Claude"
    /// by name where it has none, local and remote alike. "Add Agent" is a request
    /// every section has. "Add Agent with args" needs the window's dialog
    /// (`askAgentArguments`).
    ///
    /// - Parameters:
    ///   - actions: the section's. Edit workspace… follows `config.edit`, and Enable
    ///     config sync needs `config`.
    ///   - agents: the section store's `agents`.
    ///   - config: what the card knows of the workspace's `config` entry. Enable
    ///     config sync is offered only for an entry that says sync is off, so not
    ///     where there is none (a Mac of 2.3.0) and not for a file that exists and
    ///     cannot be read. Sync can only be turned on, so the item is absent once it is.
    ///   - card: what the section's store says of the workspace's management.
    @MainActor
    static func items(actions: SectionActions, agents: [Agent], config: CardConfig?,
                      card: WorkspaceCardActions = .unmanaged) -> [WorkspaceMenuItem] {
        // Everything that adds something first, then a separator, then everything
        // that acts on the workspace itself: "Remove" sitting among the four "add"
        // entries is how a click meant for one lands on the other.
        var items: [WorkspaceMenuItem] = [.addTerminal]
        if agents.isEmpty {
            // Claude by name only where there is no agent list to pick it from.
            items.append(.addClaude)
        } else {
            items.append(.addAgent)
            if actions.askAgentArguments != nil { items.append(.addAgentWithArgs) }
        }
        if actions.jobs != nil { items.append(.checks) }
        if actions.addWorkspace != nil { items.append(.addWorkspace) }

        let manages = card.canManage
        var own: [WorkspaceMenuItem] = []
        if actions.config?.edit != nil { own.append(.editWorkspace) }
        if manages && actions.renameWorkspace != nil { own.append(.renameWorkspace) }
        if manages && card.canResetName && actions.resetWorkspaceName != nil {
            own.append(.resetWorkspaceName)
        }
        if manages && actions.setWorkspaceGroup != nil { own.append(.workspaceGroup) }
        if actions.config != nil && config?.sync == false { own.append(.enableConfigSync) }
        if manages && actions.removeWorkspace != nil { own.append(.removeWorkspace) }
        // No separator over nothing.
        if !own.isEmpty { items.append(.separator) }
        return items + own
    }
}

/// What a card's menu offers, from the section's store. Pure, so it is tested.
///
/// Compared by the card (`WorkspaceCardView.Compared`): a group added, renamed or
/// removed on the serving Mac, or a workspace renamed or moved to another group, is
/// drawn in the menu the next time it opens.
struct WorkspaceCardActions: Equatable, Sendable {
    var canManage: Bool            // store.supportsManagement
    var canResetName: Bool         // workspace.customName
    var groups: [GroupItem]
    var currentGroup: UUID?

    /// A card of a store that does not manage: no item of management.
    static let unmanaged = WorkspaceCardActions(canManage: false, canResetName: false,
                                                groups: [], currentGroup: nil)

    @MainActor
    static func make(store: WorkspaceStore, workspace: Workspace) -> WorkspaceCardActions {
        WorkspaceCardActions(canManage: store.supportsManagement,
                             canResetName: workspace.customName,
                             groups: store.groups?.groups ?? [],
                             currentGroup: workspace.group)
    }
}
