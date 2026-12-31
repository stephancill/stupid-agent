import Foundation

/// Where chats sit in the chat list. One whose agent is working takes the first new date it shows, which is the
/// message that started the work, then keeps its place, whatever is said meanwhile, and moves up when the agent
/// finishes or waits for the user. A computer says a chat is working before its new date arrives, so the date can't
/// be taken only when the work starts.
@MainActor
public final class ChatListOrder {
    private struct Place {
        /// The date the chat is placed by.
        var date: Date
        /// Whether it has taken a new date since it started working.
        var moved = false
    }

    private var places: [String: Place] = [:]

    public init() {}

    /// The chats, newest first. `isWorking` says which must keep their place.
    public func sort(_ items: [ChatListItem], isWorking: (ChatListItem) -> Bool) -> [ChatListItem] {
        let placed = items.map { item in
            var place = places[item.id] ?? Place(date: item.updatedAt)
            if !isWorking(item) {
                place = Place(date: item.updatedAt)
            } else if !place.moved, item.updatedAt > place.date {
                place = Place(date: item.updatedAt, moved: true)
            }
            places[item.id] = place
            return (item, place.date)
        }
        return placed.sorted { $0.1 > $1.1 }.map(\.0)
    }
}
