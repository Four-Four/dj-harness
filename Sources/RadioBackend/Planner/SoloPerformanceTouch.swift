// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

enum SoloTouchPlanner {

    /// Session-salted rather than re-rolled on every monitor tick. A rejected
    /// moment stays rejected; waiting longer never forces an effect onto it.
    static func roll(identity: String, beat: Int, seed: UInt64) -> Double {
        var hash = seed ^ 14_695_981_039_346_656_037
        for byte in identity.utf8 { hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211 }
        hash = (hash ^ UInt64(max(beat, 0))) &* 1_099_511_628_211
        hash ^= hash >> 30
        hash &*= 0xbf58_476d_1ce4_e5b9
        hash ^= hash >> 27
        hash &*= 0x94d0_49bb_1331_11eb
        hash ^= hash >> 31
        return Double(hash >> 11) / 9_007_199_254_740_992
    }
}
