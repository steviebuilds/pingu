import Foundation

struct MicCheck: Equatable {
    enum Verdict: Equatable {
        case listening
        case live
        case dead
    }

    static let window = 12
    static let liveAverage: Float = -40
    static let livePeak: Float = -30
    static let traceLength = 40

    private(set) var verdict: Verdict = .listening
    private(set) var count = 0
    private(set) var minAverage: Float = 0
    private(set) var maxAverage: Float = -160
    private(set) var maxPeak: Float = -160
    private(set) var trace: [Int] = []
    private var sumAverage: Double = 0
    private var canProveDead = true

    var meanAverage: Float { count > 0 ? Float(sumAverage / Double(count)) : -160 }

    mutating func missedReadings() { canProveDead = false }

    @discardableResult
    mutating func add(average: Float, peak: Float) -> Verdict {
        let average = average.isFinite ? max(-160, average) : -160
        let peak = peak.isFinite ? max(-160, peak) : -160
        count += 1
        sumAverage += Double(average)
        minAverage = count == 1 ? average : min(minAverage, average)
        maxAverage = max(maxAverage, average)
        maxPeak = max(maxPeak, peak)
        if trace.count < Self.traceLength { trace.append(Int(average.rounded())) }
        if average >= Self.liveAverage || peak >= Self.livePeak {
            verdict = .live
        } else if verdict == .listening, count > Self.window, canProveDead {
            // external: the recorder's first meter reading is still ramping up from silence, so the window starts at the second.
            verdict = .dead
        }
        return verdict
    }
}
