import SwiftUI
import UniformTypeIdentifiers

/// A `ForEach` whose rows can be dragged to reorder them, for use inside a `Form`.
///
/// `.onMove` is the usual way to reorder a list, but it is a `List` affordance and
/// does not fire for a `ForEach` in a `Form` section, which is where the settings
/// lists live. So this drives the reorder by hand with `.onDrag`/`.onDrop`, which
/// work in any container: the row under the pointer moves the dragged row to its
/// place as the drag passes over it (`ReorderDropDelegate`).
///
/// Two ways to hear of it:
///
/// - `onMove` is called on every row passed, with the same `(IndexSet, Int)` an
///   `.onMove` would have used, so a caller can back it with `Array.move` or a store
///   that changes at once. The list follows `items`.
/// - `onDrop` is for a list whose order changes only when a request has answered. The
///   drag reorders an order of its own, drawn in place of `items`, and on the drop
///   `onDrop` is handed the dragged row, the order it was dropped in and the ids of
///   `items` as they are then. That order is drawn until `onDrop` returns, and then
///   `items` again: the state's order, the move's or the one before a refused move.
struct ReorderableForEach<Item: Identifiable, Content: View>: View {
    let items: [Item]
    private let onMove: ((IndexSet, Int) -> Void)?
    private let onDrop: (@MainActor (Item.ID, _ dropped: [Item.ID], _ current: [Item.ID]) async -> Void)?
    private let content: (Item) -> Content

    @State private var dragging: Item.ID?
    /// The order the drag has made, for `onDrop`. Nil while no drag is in progress.
    @State private var order: [Item.ID]?

    init(items: [Item], onMove: @escaping (IndexSet, Int) -> Void, @ViewBuilder content: @escaping (Item) -> Content) {
        self.items = items
        self.onMove = onMove
        self.onDrop = nil
        self.content = content
    }

    init(items: [Item], onDrop: @escaping @MainActor (Item.ID, _ dropped: [Item.ID], _ current: [Item.ID]) async -> Void,
         @ViewBuilder content: @escaping (Item) -> Content) {
        self.items = items
        self.onMove = nil
        self.onDrop = onDrop
        self.content = content
    }

    /// `items` in the drag's order while there is one: the rows the drag has not met
    /// (a row that arrived meanwhile) after it, a row that left dropped.
    private var shown: [Item] {
        guard let order else { return items }
        let byId = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let ordered = order.compactMap { byId[$0] }
        return ordered + items.filter { !order.contains($0.id) }
    }

    var body: some View {
        let rows = shown
        ForEach(rows) { item in
            content(item)
                // The dragged row dims so it reads as the one in flight while its
                // copy moves through the others.
                .opacity(dragging == item.id ? 0.5 : 1)
                .onDrag {
                    dragging = item.id
                    if onDrop != nil { order = items.map(\.id) }
                    // The payload is unused (the delegate reorders from `dragging`);
                    // a non-empty provider is what lets the drag begin.
                    return NSItemProvider(object: String(describing: item.id) as NSString)
                }
                .onDrop(of: [.text],
                        delegate: ReorderDropDelegate(item: item, items: rows, dragging: $dragging,
                                                      onMove: onMove, reorder: reorder, drop: drop))
        }
    }

    /// The drag passed a row: the dragged one takes its place in the drag's order.
    private func reorder(_ dragged: Item.ID, over target: Item.ID) {
        guard var now = order, let from = now.firstIndex(of: dragged),
              let to = now.firstIndex(of: target) else { return }
        now.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
        order = now
    }

    private func drop(_ dragged: Item.ID) {
        guard let onDrop, let dropped = order else { return }
        let current = items.map(\.id)
        Task { @MainActor in
            await onDrop(dragged, dropped, current)
            // A later drag has an order of its own by now; it is not this one's to drop.
            if order == dropped { order = nil }
        }
    }
}

/// Reorders as a dragged row passes over another: on entering a row's frame it moves
/// the dragged item to that row's index, so the list rearranges under the pointer and
/// the drop just settles it.
private struct ReorderDropDelegate<Item: Identifiable>: DropDelegate {
    let item: Item
    let items: [Item]
    @Binding var dragging: Item.ID?
    let onMove: ((IndexSet, Int) -> Void)?
    let reorder: (Item.ID, Item.ID) -> Void
    let drop: (Item.ID) -> Void

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }

    func dropEntered(info: DropInfo) {
        guard let dragging, dragging != item.id else { return }
        guard let onMove else {
            reorder(dragging, item.id)
            return
        }
        guard let from = items.firstIndex(where: { $0.id == dragging }),
              let to = items.firstIndex(where: { $0.id == item.id }) else { return }
        // `Array.move` inserts before `toOffset`, so a forward move targets the slot
        // after the row it passed.
        onMove(IndexSet(integer: from), to > from ? to + 1 : to)
    }

    func performDrop(info: DropInfo) -> Bool {
        if let dragged = dragging { drop(dragged) }
        dragging = nil
        return true
    }
}
