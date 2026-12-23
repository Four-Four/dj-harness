// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

/// One precedence rule for the deck, shortlist and performed-plan snapshot.
/// Imported metadata is a usable claim, not an acoustic measurement.
enum TrackKeyResolution {
    static func resolve(analyzed: MusicalKeyAnalysis?, imported: String?) -> MusicalKeyAnalysis? {
        let measured = analyzed.flatMap { AnalysisMetadataValidation.key($0) ? $0 : nil }
        if let measured, measured.confidence >= 0.72 { return measured }
        if let text = imported, let key = CamelotKey(text) {
            return MusicalKeyAnalysis(name: text, camelot: key.notation, confidence: 1, method: "library")
        }
        return measured
    }
}
