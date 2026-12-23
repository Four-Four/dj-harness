// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

enum PerformanceTouches: String, CaseIterable, Sendable {
    case none, subtle, more, cowbell

    var transitionSpacing: Int {
        switch self { case .none, .subtle: 4; case .more, .cowbell: 1 }
    }
    var rhythmicCuts: Int {
        switch self { case .none, .subtle: 0; case .more, .cowbell: 4 }
    }
}
