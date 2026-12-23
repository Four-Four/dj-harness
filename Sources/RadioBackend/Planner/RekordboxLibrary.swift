// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

struct RekordboxTrack: Hashable, Sendable {
    let id: String
    let title: String
    let artist: String
    let album: String
    let genre: String
    let key: String
    let bpm: Double?
    let duration: TimeInterval
    let filePath: String
    var hotCues: [DeckHotCue] = []
    var memoryCues: [DeckMemoryCue] = []
}
