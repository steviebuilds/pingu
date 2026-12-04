import Foundation

struct NewChatFlow: Equatable {
    enum Stage: Equatable {
        case idle
        case recording
        case sending
        case sent(threadID: String?)
        case queued(String)
        case failed(String, willRetry: Bool)
    }

    private(set) var stage: Stage = .idle
    private(set) var requestID: String?

    mutating func record() -> Bool {
        guard stage != .recording else { return false }
        stage = .recording
        requestID = nil
        return true
    }

    mutating func cancel() {
        guard stage == .recording else { return }
        stage = .idle
    }

    mutating func send(requestID: String) {
        guard stage == .recording else { return }
        self.requestID = requestID
        stage = .sending
    }

    mutating func nothingRecorded() {
        guard stage == .recording else { return }
        stage = .failed("Nothing was recorded", willRetry: false)
    }

    @discardableResult
    mutating func update(_ status: VoiceDelivery.Status, requestID: String) -> Bool {
        guard requestID == self.requestID, stage != .recording else { return false }
        switch status {
        case .sending, .checking: stage = .sending
        case .sent(let threadID): stage = .sent(threadID: threadID)
        case .waitingForPhone: stage = .queued("Will send when it's nearby")
        case .unconfirmed: stage = .queued("No answer yet, will check again")
        case .retrying(let why): stage = .failed(why, willRetry: true)
        case .failed(let why): stage = .failed(why, willRetry: false)
        }
        return true
    }

    mutating func leave() {
        switch stage {
        case .sent, .queued, .failed: reset()
        case .idle, .recording, .sending: break
        }
    }

    mutating func reset() {
        guard stage != .recording else { return }
        stage = .idle
        requestID = nil
    }

    var threadID: String? {
        if case .sent(let threadID) = stage { threadID } else { nil }
    }
}
