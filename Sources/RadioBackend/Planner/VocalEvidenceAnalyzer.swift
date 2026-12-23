// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import AVFoundation
import Foundation
import SoundAnalysis

/// Learned sound-event evidence, NOT stereo-centre energy or a source separator.
/// Runs only while decoding on a utility worker. No model work touches the live graph.
enum VocalEvidenceAnalyzer {
    static let unknown: Float = 0.20
    static let vocalClasses: Set<String> = ["speech", "singing", "choir_singing", "rapping",
        "humming", "yodeling", "shout", "yell", "whispering"]

    final class Accumulator: NSObject, SNResultsObserving {
        private let request: SNClassifySoundRequest
        private var analyzer: SNAudioStreamAnalyzer?
        private var position: AVAudioFramePosition = 0
        private let sampleRate: Double
        private let lock = NSLock()
        private var observations: [(start: Double, end: Double, score: Float)] = []
        private var failed = false

        init(sampleRate: Double) throws {
            self.sampleRate = sampleRate
            request = try SNClassifySoundRequest(classifierIdentifier: .version1)
            request.overlapFactor = 0.5
            super.init()
        }

        func consume(_ buffer: AVAudioPCMBuffer) {
            if analyzer == nil {
                let stream = SNAudioStreamAnalyzer(format: buffer.format)
                do { try stream.add(request, withObserver: self) }
                catch { lock.lock(); failed = true; lock.unlock(); return }
                analyzer = stream
            }
            analyzer?.analyze(buffer, atAudioFramePosition: position)
            position += AVAudioFramePosition(buffer.frameLength)
        }

        func request(_ request: SNRequest, didProduce result: SNResult) {
            guard let result = result as? SNClassificationResult else { return }
            // Classes overlap (a singing voice may also be "speech"). Summing
            // them fabricates certainty; use the strongest measured voice class.
            let score = result.classifications.filter { VocalEvidenceAnalyzer.vocalClasses.contains($0.identifier) }
                .map(\.confidence).max() ?? 0
            lock.lock()
            observations.append((result.timeRange.start.seconds,
                CMTimeRangeGetEnd(result.timeRange).seconds, Float(min(max(score, 0), 1))))
            lock.unlock()
        }

        func request(_ request: SNRequest, didFailWithError error: Error) {
            lock.lock(); failed = true; lock.unlock()
        }

        func result() -> (values: [Float], rate: Double) {
            analyzer?.completeAnalysis()
            // The analyzer drains requests before removal; no late callback can
            // mutate the envelope after we snapshot it.
            analyzer?.removeAllRequests()
            lock.lock(); let samples = observations; let unavailable = failed; lock.unlock()
            guard !unavailable, !samples.isEmpty else { return ([], 2) }
            let count = max(1, Int(ceil(Double(position) / sampleRate * 2)))
            var sum = [Float](repeating: 0, count: count)
            var weights = [Float](repeating: 0, count: count)
            for sample in samples {
                let lower = min(max(Int(floor(sample.start * 2)), 0), count)
                let upper = min(max(Int(ceil(sample.end * 2)), lower), count)
                for i in lower..<upper { sum[i] += sample.score; weights[i] += 1 }
            }
            return (sum.indices.map { weights[$0] > 0 ? sum[$0] / weights[$0] : VocalEvidenceAnalyzer.unknown }, 2)
        }
    }

    static func apply(_ evidence: (values: [Float], rate: Double), to rgb: inout [RGBWaveformSample], duration: Double) {
        for index in rgb.indices {
            let time = (Double(index) + 0.5) * duration / Double(rgb.count)
            rgb[index].vocal = evidence.values.isEmpty ? unknown
                : evidence.values[min(max(Int(time * evidence.rate), 0), evidence.values.count - 1)]
        }
    }
}
