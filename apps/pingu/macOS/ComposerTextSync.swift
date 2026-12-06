enum ComposerTextSync: Equatable {
    case leave
    case apply
    case discardMarkedTextAndApply

    static func decide(binding: String, lastSynced: String, shown: String, hasMarkedText: Bool) -> ComposerTextSync {
        if binding == shown { return .leave }
        if !hasMarkedText { return .apply }
        return binding == lastSynced ? .leave : .discardMarkedTextAndApply
    }

    static func viewEditMayWrite(binding: String, lastSynced: String) -> Bool {
        binding == lastSynced
    }
}
