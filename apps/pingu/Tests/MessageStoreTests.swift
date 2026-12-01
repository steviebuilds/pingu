// A list change re-renders a chat synchronously, inside `items`' willSet, and that render calls `messageList(_:)`.
import Foundation
import Observation

/// The parts of the app's ChatMessage that MessageStore uses.
struct ChatMessage: Equatable {
    let id: String
    var text: String
    var isBareNoReply: Bool { text == "NO_REPLY" }
}

/// Holds the store as AppStore does (a `var`, so this also compiles against the old struct).
@MainActor
final class Holder {
    var messages = MessageStore()
    func messageList(_ threadID: String) -> ThreadMessages { messages.list(threadID) }
}

@main
struct MessageStoreTests {
    @MainActor
    static func main() {
        let only = Set(CommandLine.arguments.dropFirst())
        let cases: [(String, (Holder) -> Void, (Holder) -> Bool)] = [
            ("upsert", { $0.messages["t"] = [ChatMessage(id: "a", text: "hi"), ChatMessage(id: "b", text: "new")] },
             { $0.messages["t"]?.map(\.id) == ["a", "b"] }),
            ("new-list", { $0.messages["fresh"] = [ChatMessage(id: "x", text: "first")] },
             { $0.messages["fresh"]?.count == 1 }),
            ("default-append", { $0.messages["t", default: []].append(ChatMessage(id: "local", text: "sending")) },
             { $0.messages["t"]?.last?.id == "local" }),
            ("optional-remove", { $0.messages["t"]?.removeAll { $0.id == "a" } },
             { $0.messages["t"]?.isEmpty == true }),
            ("set-nil", { $0.messages["t"] = nil },
             { $0.messages["t"] == nil && $0.messageList("t").items.isEmpty }),
            ("remove-all", { $0.messages.removeAll() },
             { $0.messages["t"] == nil && $0.messages["other"] == nil }),
        ]
        var failed = 0
        for (name, change, check) in cases where only.isEmpty || only.contains(name) {
            let holder = Holder()
            holder.messages["t"] = [ChatMessage(id: "a", text: "hi")]
            holder.messages["other"] = [ChatMessage(id: "o", text: "elsewhere")]
            // Watch every list the change can touch, and re-enter the store when one changes, as a chat's body does.
            var fired = 0
            withObservationTracking {
                for id in ["t", "fresh", "other"] { _ = holder.messageList(id).items }
            } onChange: {
                MainActor.assumeIsolated {
                    fired += 1
                    _ = holder.messageList("t").items
                    _ = holder.messageList("added-during-change").items
                    _ = holder.messages["other"]
                }
            }
            change(holder)
            let ok = fired == 1 && check(holder)
            if !ok { failed += 1 }
            print("\(ok ? "PASS" : "FAIL") \(name) (observer re-entered \(fired)x)")
        }
        if failed > 0 { print("\(failed) failed"); exit(1) }
        print("all passed")
    }
}
