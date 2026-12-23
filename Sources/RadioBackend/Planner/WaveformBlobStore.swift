// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// Owned by the analysis database actor. Immutable content-addressed binary
/// plists keep raw waveform bytes out of JSON. Eviction loses only a waveform,
/// never a key, grid, phrase map or intelligence record. No live audio I/O.
enum WaveformBlobStore {
    static func isRegularFile(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return false }
        return values.isRegularFile == true && values.isSymbolicLink != true
    }
    static func boundedRead(_ url: URL, maximumBytes: Int) throws -> Data {
        guard isRegularFile(url),
              let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= maximumBytes else { throw CocoaError(.fileReadCorruptFile) }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maximumBytes + 1) ?? Data()
        guard data.count <= maximumBytes else { throw CocoaError(.fileReadCorruptFile) }
        return data
    }
}
