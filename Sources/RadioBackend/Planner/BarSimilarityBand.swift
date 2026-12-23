// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// Four bars on either side of a boundary read at most seven diagonals away.
/// Symmetric upper band: eight doubles per bar instead of N doubles per bar.
struct BarSimilarityBand: Sendable {
    let count: Int
    let values: [Double]
    init(rows: [[Double]]) {
        count = rows.count
        var band = Array(repeating: 0.0, count: rows.count * 8)
        for left in rows.indices {
            for right in left..<min(left + 8, rows.count) {
                var distance = 0.0
                for column in rows[left].indices {
                    let delta = rows[left][column] - rows[right][column]
                    distance += delta * delta
                }
                band[left * 8 + right - left] = exp(-sqrt(distance) / 2.4)
            }
        }
        values = band
    }
    subscript(_ left: Int, _ right: Int) -> Double {
        precondition(left >= 0 && right >= 0 && left < count && right < count && abs(left - right) < 8)
        return values[min(left, right) * 8 + abs(left - right)]
    }
}
