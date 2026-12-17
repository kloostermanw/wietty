import AppKit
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
///   A drag that ends anywhere else sends nothing and its order goes too: dropped on a
///   list that holds no drag of its own, which refuses it (`onForeignDrop`, so the page
///   ends every list's drag), when the page says a drag ended (`ends` changes), and when
///   a state arrives (`stateMark` changes) with no mouse button down (`RowDragEnd`).
struct ReorderableForEach<Item: Identifiable, Content: View>: View {
    let items: [Item]
    private let onMove: ((IndexSet, Int) -> Void)?
    private let onDrop: (@MainActor (Item.ID, _ dropped: [Item.ID], _ current: [Item.ID]) async -> Void)?
    private let onForeignDrop: () -> Void
    private let ends: Int
    private let stateMark: Int
    private let content: (Item) -> Content

    @State private var dragging: Item.ID?
    /// The order the drag has made, for `onDrop`. Nil while no drag is in progress.
    @State private var order: [Item.ID]?

    init(items: [Item], onMove: @escaping (IndexSet, Int) -> Void, @ViewBuilder content: @escaping (Item) -> Content) {
        self.items = items
        self.onMove = onMove
        self.onDrop = nil
        self.onForeignDrop = {}
        self.ends = 0
        self.stateMark = 0
        self.content = content
    }

    /// - Parameter onForeignDrop: a row of another list was dropped here, which this list
    ///   refuses; the page ends every list's drag (`ends`).
    /// - Parameter ends: changed by the page when a drag ended somewhere no list saw.
    /// - Parameter stateMark: changed by the page with every state of the list's rows.
    init(items: [Item], ends: Int, stateMark: Int, onForeignDrop: @escaping () -> Void,
         onDrop: @escaping @MainActor (Item.ID, _ dropped: [Item.ID], _ current: [Item.ID]) async -> Void,
         @ViewBuilder content: @escaping (Item) -> Content) {
        self.items = items
        self.onMove = nil
        self.onDrop = onDrop
        self.onForeignDrop = onForeignDrop
        self.ends = ends
        self.stateMark = stateMark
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
                                                      onMove: onMove, reorder: reorder, drop: drop,
                                                      foreign: onForeignDrop))
        }
        .onChange(of: ends) { endDrag() }
        .onChange(of: stateMark) {
            if RowDragEnd.endsOnState(holdsOrder: order != nil, buttonDown: NSEvent.pressedMouseButtons != 0) {
                endDrag()
            }
        }
    }

    /// The drag is over without a move: the list is `items` again.
    private func endDrag() {
        order = nil
        dragging = nil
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
    /// A row this list does not hold was dropped here.
    let foreign: () -> Void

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
        guard RowDragEnd.accepts(holdsDrag: dragging != nil), let dragged = dragging else {
            // Another list's row, or something else: refused, so it snaps back.
            foreign()
            return false
        }
        drop(dragged)
        dragging = nil
        return true
    }
}

/// When a list's dragged order ends without a move.
enum RowDragEnd {
    /// A list takes a drop only of a drag of its own.
    static func accepts(holdsDrag: Bool) -> Bool { holdsDrag }

    /// A state that arrives while a list still holds a dragged order and no mouse button
    /// is down: the drag ended where no list saw it (outside the window, or cancelled), so
    /// its order goes. While a button is down the drag goes on.
    static func endsOnState(holdsOrder: Bool, buttonDown: Bool) -> Bool { holdsOrder && !buttonDown }
}
