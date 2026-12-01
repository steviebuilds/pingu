import Foundation

enum VoiceSetup: String, CaseIterable {
    case voiceChat = "vc"
    case playAndRecord = "pr"
    case record = "rec"

    static func remembered(_ value: String?) -> VoiceSetup { value.flatMap(VoiceSetup.init(rawValue:)) ?? .voiceChat }

    var next: VoiceSetup {
        let all = Self.allCases
        return all[(all.firstIndex(of: self)! + 1) % all.count]
    }

    var tries: [VoiceSetup] { Array(sequence(first: self, next: \.next).prefix(Self.allCases.count)) }
}

struct LevelMeter {
    static let floor: Float = -160

    private var sumSquares: Double = 0
    private var count = 0
    private var peak: Float = 0

    mutating func add<C: Collection>(_ samples: C) where C.Element == Float {
        for sample in samples where sample.isFinite {
            sumSquares += Double(sample) * Double(sample)
            peak = max(peak, abs(sample))
            count += 1
        }
    }

    mutating func read() -> (average: Float, peak: Float) {
        guard count > 0 else { return (Self.floor, Self.floor) }
        let reading = (average: Self.decibels(Float((sumSquares / Double(count)).squareRoot())), peak: Self.decibels(peak))
        sumSquares = 0
        count = 0
        peak = 0
        return reading
    }

    static func decibels(_ amplitude: Float) -> Float { amplitude > 0 ? max(floor, 20 * log10(amplitude)) : floor }
}
