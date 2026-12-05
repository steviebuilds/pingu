import Foundation

enum NewChatLink {
    static let url = URL(string: "pingu://new-chat?record=1")!

    struct Request: Equatable {
        var record: Bool
    }

    enum Start: Equatable {
        case none
        case fresh
        case resume
    }

    enum Plan: Equatable {
        case keepOtherTake
        case newChat(closeThread: Bool, start: Start)
    }

    static func parse(_ url: URL) -> Request? {
        guard url.scheme?.lowercased() == "pingu", url.host?.lowercased() == "new-chat" else { return nil }
        let record = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "record" }?.value
        return Request(record: record == "1" || record == "true")
    }

    static func startsWhenInFront(recorderReady: Bool, micJustAllowed: Bool) -> Bool {
        recorderReady && !micJustAllowed
    }

    static func plan(_ request: Request, newChatRecording: Bool, recorderHasTake: Bool, threadOpen: Bool) -> Plan {
        if newChatRecording {
            return .newChat(closeThread: threadOpen, start: request.record && !recorderHasTake ? .resume : .none)
        }
        if recorderHasTake { return .keepOtherTake }
        return .newChat(closeThread: threadOpen, start: request.record ? .fresh : .none)
    }
}
