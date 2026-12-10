import Foundation

/// Where chats sit in the chat list. One whose agent is working keeps its place, whatever is said meanwhile, and moves
/// up when the agent finishes or waits for the user.
@MainActor
public final class ChatListOrder {
    /// The date each chat was last placed by.
    private var places: [String: Date] = [:]

    public init() {}

    /// The chats, newest first. `isWorking` says which must keep their place.
    public func sort(_ items: [ChatListItem], isWorking: (ChatListItem) -> Bool) -> [ChatListItem] {
        let placed = items.map { item in
            let date = isWorking(item) ? places[item.id] ?? item.updatedAt : item.updatedAt
            places[item.id] = date
            return (item, date)
        }
        return placed.sorted { $0.1 > $1.1 }.map(\.0)
    }
}
