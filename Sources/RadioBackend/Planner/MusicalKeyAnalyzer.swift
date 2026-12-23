// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Accelerate
import AVFoundation
import Foundation

enum MusicalKeyAnalyzer {
    struct Accumulator {
        private let fftSize = 8_192
        private let transform: vDSP.DiscreteFourierTransform<Float>
        private var chroma = Array(repeating: 0.0, count: 12)
        private var windows = 0

        init() throws {
            do {
                transform = try vDSP.DiscreteFourierTransform(
                    count: fftSize,
                    direction: .forward,
                    transformType: .complexComplex,
                    ofType: Float.self
                )
            } catch {
                throw TrackAnalysisError.unsupportedAudio
            }
        }

        mutating func consume(_ buffer: AVAudioPCMBuffer) {
            let frameCount = Int(buffer.frameLength)
            let channelCount = max(Int(buffer.format.channelCount), 1)
            guard frameCount > 0, let channels = buffer.floatChannelData else { return }
            var input = Array(repeating: Float(0), count: fftSize)
            let usedFrames = min(frameCount, fftSize)
            for frame in 0..<usedFrames {
                var mono: Float = 0
                for channel in 0..<channelCount {
                    let sample = channels[channel][frame]
                    mono += sample.isFinite ? min(max(sample, -8), 8) : 0
                }
                mono /= Float(channelCount)
                let window = Float(0.5 - 0.5 * cos(2 * Double.pi * Double(frame) / Double(fftSize - 1)))
                input[frame] = mono * window
            }
            let inputImaginary = Array(repeating: Float(0), count: fftSize)
            var real = Array(repeating: Float(0), count: fftSize)
            var imaginary = Array(repeating: Float(0), count: fftSize)
            transform.transform(
                inputReal: input,
                inputImaginary: inputImaginary,
                outputReal: &real,
                outputImaginary: &imaginary
            )
            let sampleRate = buffer.format.sampleRate
            for bin in 1..<(fftSize / 2) {
                let frequency = Double(bin) * sampleRate / Double(fftSize)
                guard frequency >= 55, frequency <= 5_000 else { continue }
                let midi = 69 + 12 * log2(frequency / 440)
                let pitchClass = (Int(midi.rounded()) % 12 + 12) % 12
                let magnitude = Double(real[bin] * real[bin] + imaginary[bin] * imaginary[bin])
                chroma[pitchClass] += sqrt(magnitude) / sqrt(frequency)
            }
            windows += 1
        }

        func result() throws -> MusicalKeyAnalysis {
            try MusicalKeyAnalyzer.result(chroma: chroma, windows: windows)
        }
    }

    private nonisolated static func result(
        chroma sourceChroma: [Double],
        windows: Int
    ) throws -> MusicalKeyAnalysis {
        var chroma = sourceChroma
        guard windows > 0, let chromaPeak = chroma.max(), chromaPeak > 0 else {
            throw TrackAnalysisError.emptyTrack
        }
        chroma = chroma.map { $0 / chromaPeak }

        let majorProfile = [6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88]
        let minorProfile = [6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17]
        var candidates: [(root: Int, minor: Bool, score: Double)] = []
        for root in 0..<12 {
            for (minor, profile) in [(false, majorProfile), (true, minorProfile)] {
                var score = 0.0
                var profileEnergy = 0.0
                var chromaEnergy = 0.0
                for interval in 0..<12 {
                    let profileValue = profile[interval]
                    let chromaValue = chroma[(root + interval) % 12]
                    score += profileValue * chromaValue
                    profileEnergy += profileValue * profileValue
                    chromaEnergy += chromaValue * chromaValue
                }
                score /= max(sqrt(profileEnergy * chromaEnergy), 0.000_001)
                candidates.append((root, minor, score))
            }
        }
        let ranked = candidates.sorted { $0.score > $1.score }
        guard let best = ranked.first else { throw TrackAnalysisError.emptyTrack }
        let second = ranked.dropFirst().first?.score ?? 0
        let confidence = min(max((best.score - second) * 4 + 0.35, 0.20), 0.95)
        return analysis(root: best.root, minor: best.minor, confidence: confidence, method: nil)
    }

    static let noteNames = ["C", "C♯", "D", "E♭", "E", "F", "F♯", "G", "A♭", "A", "B♭", "B"]
    static let majorCamelot = ["8B", "3B", "10B", "5B", "12B", "7B", "2B", "9B", "4B", "11B", "6B", "1B"]
    static let minorCamelot = ["5A", "12A", "7A", "2A", "9A", "4A", "11A", "6A", "1A", "8A", "3A", "10A"]

    /// `root` is a pitch class with C = 0.
    nonisolated static func analysis(root: Int, minor: Bool, confidence: Double, method: String?) -> MusicalKeyAnalysis {
        let pitch = ((root % 12) + 12) % 12
        return MusicalKeyAnalysis(
            name: noteNames[pitch] + (minor ? "m" : ""),
            camelot: minor ? minorCamelot[pitch] : majorCamelot[pitch],
            confidence: confidence,
            method: method
        )
    }
}
