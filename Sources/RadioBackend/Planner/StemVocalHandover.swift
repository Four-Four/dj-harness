// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// Immutable, already-prepared playback assets. The loaded decks retain their
/// cache leases; this experiment never starts separation or replaces a transport.
struct StemVocalAssets: Equatable, Sendable {
    let original: URL
    let vocals: URL
    let instruments: URL
    let drums: URL
    let bass: URL
}

struct StemVocalHandover: Sendable {
    let outgoing: StemVocalAssets
    let incoming: StemVocalAssets
    let transfer: Double
    let fade: Double
    var fileStamps: [MixAuditionFiles.Stamp] = []

    func gains(at progress: Double) -> (outgoing: Float, incoming: Float) {
        VocalStemFade.gains(progress: progress, transfer: transfer, fade: fade)
    }
}
