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
    /// offering "Run" (run that check now) and "Open log" (its output in the pane).
    case checks
    /// Claude by name, offered exactly where there are no agent submenus: a section
    /// whose agent list is empty (a Mac of 2.0.0 sends none, a Mac with no agents
    /// sends an empty one), and a section with no agent action yet.
    case addClaude
    case addWorkspace
    case separator
    case editWorkspace
    case renameWorkspace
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
    /// gets the full menu, and one with only the six of the control channel gets the
    /// two things that channel can open.
    ///
    /// The two agent submenus are offered where the section has an agent action and
    /// its store has agents. Otherwise the menu offers Claude by name, and no submenus.
    ///
    /// - Parameters:
    ///   - actions: the section's. A workspace of another Mac is not this app's to
    ///     edit, rename or remove, and its section has no action for any of those.
    ///   - agents: the section store's `agents`.
    ///   - syncEnabled: whether this workspace already writes a `wietty.json`. Sync
    ///     can only be turned on, so the item is absent once it is.
    @MainActor
    static func items(actions: SectionActions, agents: [Agent], syncEnabled: Bool) -> [WorkspaceMenuItem] {
        // Everything that adds something first, then a separator, then everything
        // that acts on the workspace itself: "Remove" sitting among the four "add"
        // entries is how a click meant for one lands on the other.
        var items: [WorkspaceMenuItem] = [.addTerminal]
        if agents.isEmpty {
            // Claude by name only where there is no agent list to pick it from.
            items.append(.addClaude)
        } else {
            if actions.addAgent != nil { items.append(.addAgent) }
            if actions.addAgentWithArgs != nil { items.append(.addAgentWithArgs) }
            if actions.addAgent == nil && actions.addAgentWithArgs == nil {
                // Agents the section cannot start yet: Claude by name still.
                items.append(.addClaude)
            }
        }
        if actions.runCheck != nil { items.append(.checks) }
        if actions.addWorkspace != nil { items.append(.addWorkspace) }

        var own: [WorkspaceMenuItem] = []
        if actions.editWorkspace != nil { own.append(.editWorkspace) }
        if actions.renameWorkspace != nil { own.append(.renameWorkspace) }
        if actions.enableConfigSync != nil && !syncEnabled { own.append(.enableConfigSync) }
        if actions.removeWorkspace != nil { own.append(.removeWorkspace) }
        // No separator over nothing.
        if !own.isEmpty { items.append(.separator) }
        return items + own
    }
}
