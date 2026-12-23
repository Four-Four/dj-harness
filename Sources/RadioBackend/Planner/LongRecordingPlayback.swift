// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import AVFoundation

/// Long sets are playable audio, not single-tempo DJ tracks. Keep model work
/// and analysis-cache allocations out of their load path.
enum LongRecordingPlayback {
    static let fullAnalysisLimit: TimeInterval = 2 * 60 * 60
}
