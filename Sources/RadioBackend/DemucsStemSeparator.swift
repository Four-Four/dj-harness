// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation
import AVFoundation

enum StemKind: String, CaseIterable {
    case vocals, instruments, drums, bass
}

/// A dedicated child process owns MLX/Metal. It never touches the audio engine,
/// live player files, preferences, network or the native HPSS cache.
enum DemucsStemSeparator {
    static let cacheVersion = "demucs-mlx-1.4.6-htdemucs-339d267a-safe-v2-four-stem"
    static let gate = StemWorkerGate()
    static let maximumFrames = 90_000_000
    static let maximumDuration: Double = 1_800

    enum Failure: LocalizedError {
        case unavailable, unsupportedSource, invalidOutput, timeout, workerFailed
        var errorDescription: String? {
            switch self {
            case .unavailable: "Set up Demucs for Apple Silicon on macOS 15 or later."
            case .unsupportedSource: "Demucs supports mono/stereo tracks up to 30 minutes, 96 kHz and 90 million frames."
            case .invalidOutput: "Demucs output failed its timing or signal check. Original audio remains available."
            case .timeout: "Demucs preparation timed out. Original audio remains available."
            case .workerFailed: "Demucs preparation failed. Original audio remains available."
            }
        }
    }

    struct Runtime: Sendable {
        let root: URL
        let script: URL
        var python: URL { root.appendingPathComponent("python/bin/python3") }
        var model: URL { root.appendingPathComponent("model") }
        var isAvailable: Bool {
            Self.check(root) && FileManager.default.isReadableFile(atPath: script.path)
        }
        static func check(_ folder: URL) -> Bool {
            let python = folder.appendingPathComponent("python/bin/python3")
            return folder.isFileURL && FileManager.default.isExecutableFile(atPath: python.path)
                && ["htdemucs.safetensors", "htdemucs_config.json"].allSatisfy {
                    FileManager.default.isReadableFile(atPath: folder.appendingPathComponent("model/" + $0).path)
                }
        }
        static var installed: Self? {
            #if arch(arm64)
            guard #available(macOS 15, *) else { return nil }
            let folder: URL
            if let configured = ProcessInfo.processInfo.environment["DJ_HARNESS_DEMUCS"] {
                guard configured.hasPrefix("/") else { return nil }
                folder = URL(fileURLWithPath: configured, isDirectory: true)
            } else if let selected = UserDefaults.standard.url(forKey: "demucsRuntime"), selected.isFileURL {
                folder = selected
            } else {
                folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("DJ Harness/Demucs", isDirectory: true)
            }
            let script: URL?
            if Bundle.main.bundleURL.pathExtension == "app" {
                script = Bundle.main.url(forResource: "DemucsWorker", withExtension: "py")
            } else {
                script = Bundle.module.url(forResource: "DemucsWorker", withExtension: "py")
            }
            guard let script else { return nil }
            let runtime = Self(root: folder, script: script)
            return runtime.isAvailable ? runtime : nil
            #else
            return nil
            #endif
        }
    }

    struct Request: Codable, Sendable {
        var version = cacheVersion
        let sampleRate: Int
        let frames: Int
        var isValid: Bool {
            version == cacheVersion && (8_000...96_000).contains(sampleRate)
                && frames > 0 && frames <= maximumFrames
                && Double(frames) / Double(sampleRate) <= maximumDuration
        }
    }
    struct Result: Decodable {
        let version: String
        let sampleRate: Int
        let frames: Int
        let seconds: Double
        let peaks: [String: Double]
        let gpuPeakBytes: Int
        func validates(_ request: Request) -> Bool {
            version == request.version && sampleRate == request.sampleRate && frames == request.frames
                && seconds.isFinite && seconds >= 0 && gpuPeakBytes >= 0
                && StemKind.allCases.allSatisfy { kind in
                    guard let peak = peaks[kind.rawValue] else { return false }
                    return peak.isFinite && (0...16).contains(peak)
                }
        }
    }

    static func separate(sourceURL: URL, outputDirectory: URL,
                         runtime: Runtime? = Runtime.installed) throws {
        guard let runtime, runtime.isAvailable else { throw Failure.unavailable }
        try gate.withPermit {
            let job = outputDirectory.appendingPathComponent("helper-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: job, withIntermediateDirectories: false,
                                                   attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: job) }
            let request = try decodeSource(sourceURL, to: job)
            try JSONEncoder().encode(request).write(to: job.appendingPathComponent("request.json"), options: .atomic)
            try StemHelperProcess.run(executable: runtime.python,
                                      arguments: ["-I", "-B", runtime.script.path, job.path, runtime.model.path],
                                      directory: job, timeout: 900)
            let resultURL = job.appendingPathComponent("result.json")
            guard ((try? resultURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? Int.max) <= 4_096,
                  let data = try? Data(contentsOf: resultURL),
                  let result = try? JSONDecoder().decode(Result.self, from: data),
                  result.validates(request) else { throw Failure.invalidOutput }
            try importStems(from: job, request: request, into: outputDirectory)
            // Small, local per-track provenance. No titles or source paths.
            try data.write(to: outputDirectory.appendingPathComponent("demucs-result.json"), options: .atomic)
        }
    }

    /// AVAudioFile is also the playback decoder: MP3 priming/trimming has one
    /// source of truth. Only canonical PCM, never a second MP3 decode, crosses
    /// the helper boundary. Mono is duplicated, stereo remains independent.
    static func decodeSource(_ source: URL, to job: URL) throws -> Request {
        let file = try AVAudioFile(forReading: source, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        let roundedRate = format.sampleRate.rounded()
        guard roundedRate.isFinite, (8_000...96_000).contains(roundedRate),
              abs(roundedRate - format.sampleRate) < 0.01, (1...2).contains(format.channelCount),
              file.length > 0, file.length <= maximumFrames else { throw Failure.unsupportedSource }
        let request = Request(sampleRate: Int(roundedRate), frames: Int(file.length))
        guard request.isValid,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32_768) else {
            throw Failure.unsupportedSource
        }
        let rawURL = job.appendingPathComponent("source.f32")
        guard FileManager.default.createFile(atPath: rawURL.path, contents: nil) else { throw Failure.invalidOutput }
        let output = try FileHandle(forWritingTo: rawURL)
        defer { try? output.close() }
        var decoded = 0
        var spaceMonitor = AudioPreparationSpaceMonitor()
        while decoded < request.frames {
            try Task.checkCancellation()
            try spaceMonitor.check(at: job)
            try file.read(into: buffer, frameCount: AVAudioFrameCount(min(32_768, request.frames - decoded)))
            let count = Int(buffer.frameLength)
            guard count > 0, let channels = buffer.floatChannelData else { throw Failure.invalidOutput }
            var interleaved = [Float](repeating: 0, count: count * 2)
            let right = format.channelCount == 1 ? 0 : 1
            for frame in 0..<count {
                interleaved[frame * 2] = channels[0][frame]
                interleaved[frame * 2 + 1] = channels[right][frame]
            }
            guard interleaved.allSatisfy({ $0.isFinite && abs($0) <= 16 }) else { throw Failure.invalidOutput }
            try interleaved.withUnsafeBytes { try output.write(contentsOf: $0) }
            decoded += count
        }
        return request
    }

    /// Stream-validate every sample before publishing the completion marker.
    /// Four neutral stems must sum to the original within float32 roundoff.
    static func importStems(from job: URL, request: Request, into output: URL) throws {
        guard request.isValid else { throw Failure.invalidOutput }
        let names = ["source"] + StemKind.allCases.map(\.rawValue)
        let urls = names.map { job.appendingPathComponent($0 + ".f32") }
        let expectedBytes = request.frames * 2 * MemoryLayout<Float>.size
        guard urls.allSatisfy({ (try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) == expectedBytes }),
              let format = AVAudioFormat(standardFormatWithSampleRate: Double(request.sampleRate), channels: 2),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32_768) else {
            throw Failure.invalidOutput
        }
        var inputs: [FileHandle] = []
        defer { inputs.forEach { try? $0.close() } }
        for url in urls { inputs.append(try FileHandle(forReadingFrom: url)) }
        let outputs = try StemKind.allCases.map { kind in
            try AVAudioFile(forWriting: output.appendingPathComponent(kind.rawValue + ".caf"),
                            settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        }
        var position = 0
        var spaceMonitor = AudioPreparationSpaceMonitor()
        while position < request.frames {
            try Task.checkCancellation()
            try spaceMonitor.check(at: output)
            let count = min(32_768, request.frames - position)
            let chunks = try inputs.map { input -> [Float] in
                guard let data = try input.read(upToCount: count * 8), data.count == count * 8 else {
                    throw Failure.invalidOutput
                }
                var values = [Float](repeating: 0, count: count * 2)
                _ = values.withUnsafeMutableBytes { data.copyBytes(to: $0) }
                return values
            }
            guard chunks.allSatisfy({ $0.allSatisfy { $0.isFinite && abs($0) <= 16 } }) else {
                throw Failure.invalidOutput
            }
            for sample in 0..<(count * 2) {
                let sum = chunks.dropFirst().reduce(Float(0)) { $0 + $1[sample] }
                guard abs(sum - chunks[0][sample]) < 0.000_01 else { throw Failure.invalidOutput }
            }
            buffer.frameLength = AVAudioFrameCount(count)
            for stem in outputs.indices {
                for frame in 0..<count {
                    buffer.floatChannelData![0][frame] = chunks[stem + 1][frame * 2]
                    buffer.floatChannelData![1][frame] = chunks[stem + 1][frame * 2 + 1]
                }
                try outputs[stem].write(from: buffer)
            }
            position += count
        }
    }
}

/// Utility workers may wait here, never the main actor/cache actor/audio thread.
/// A cancelled queued job does not consume a GPU slot or start a helper.
final class StemWorkerGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var busy = false
    func withPermit<T>(_ operation: () throws -> T) throws -> T {
        condition.lock()
        while busy {
            if Task.isCancelled { condition.unlock(); throw CancellationError() }
            _ = condition.wait(until: Date(timeIntervalSinceNow: 0.1))
        }
        if Task.isCancelled { condition.unlock(); throw CancellationError() }
        busy = true
        condition.unlock()
        defer { condition.lock(); busy = false; condition.broadcast(); condition.unlock() }
        return try operation()
    }
}

enum StemHelperProcess {
    static func run(executable: URL, arguments: [String], directory: URL, timeout: TimeInterval) throws {
        try Task.checkCancellation()
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.qualityOfService = .utility
        // Isolated Python ignores user packages, Python startup hooks and
        // environment overrides. Do not inherit DYLD injection or credentials.
        process.environment = ["PATH": "/usr/bin:/bin", "TMPDIR": directory.path,
                               "OMP_NUM_THREADS": "1", "VECLIB_MAXIMUM_THREADS": "2"]
        let logURL = directory.appendingPathComponent("helper.log")
        guard FileManager.default.createFile(atPath: logURL.path, contents: nil) else {
            throw DemucsStemSeparator.Failure.workerFailed
        }
        let log = try FileHandle(forWritingTo: logURL)
        defer { try? log.close() }
        process.standardOutput = log
        process.standardError = log
        process.standardInput = FileHandle.nullDevice
        let completed = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in completed.signal() }
        try process.run()
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var spaceMonitor = AudioPreparationSpaceMonitor()
        while completed.wait(timeout: .now() + 0.05) == .timedOut {
            let cancelled = Task.isCancelled
            let expired = ProcessInfo.processInfo.systemUptime >= deadline
            let excessiveLog = ((try? logURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > 65_536
            var storageFailure: Error?
            do { try spaceMonitor.check(at: directory) } catch { storageFailure = error }
            if cancelled || expired || excessiveLog || storageFailure != nil {
                process.terminate()
                if completed.wait(timeout: .now() + 1) == .timedOut {
                    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                    _ = completed.wait(timeout: .now() + 2)
                }
                if cancelled { throw CancellationError() }
                if let storageFailure { throw storageFailure }
                throw expired ? DemucsStemSeparator.Failure.timeout : DemucsStemSeparator.Failure.workerFailed
            }
        }
        try Task.checkCancellation()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw DemucsStemSeparator.Failure.workerFailed
        }
    }
}

/// Re-check during lengthy work: a recording or another application may use
/// space after admission. Never called from a render callback or MainActor.
struct AudioPreparationSpaceMonitor {
    private var nextCheck = 0.0
    mutating func check(at directory: URL) throws {
        let now = ProcessInfo.processInfo.systemUptime
        guard now >= nextCheck else { return }
        nextCheck = now + 1
        let values = try FileManager.default.attributesOfFileSystem(forPath: directory.path)
        guard let free = values[.systemFreeSize] as? NSNumber,
              free.int64Value >= 2_147_483_648 else {
            throw NSError(domain: "DJHarness.AudioStorage", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Audio preparation stopped to keep disk space available for recording. Free some space and try again."
            ])
        }
    }
}
