// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Foundation

struct CamelotKey: Equatable, Hashable, Sendable {
    let number: Int
    let mode: Character

    init?(_ value: String) {
        let compact = value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
            .filter { !$0.isWhitespace }

        let digits = compact.prefix(while: \.isNumber)
        if let number = Int(digits), (1...12).contains(number), compact.count > digits.count {
            let modeIndex = compact.index(compact.startIndex, offsetBy: digits.count)
            let mode = compact[modeIndex]
            if mode == "A" || mode == "B" {
                self.number = number
                self.mode = mode
                return
            }
        }

        guard let notation = Self.noteToCamelot[Self.normalizedNote(compact)] else { return nil }
        self.number = notation.0
        self.mode = notation.1
    }

    var notation: String { "\(number)\(mode)" }

    func isCompatible(with other: CamelotKey) -> Bool {
        if self == other { return true }
        if number == other.number { return mode != other.mode }
        guard mode == other.mode else { return false }
        let distance = abs(number - other.number)
        return distance == 1 || distance == 11
    }

    private static func normalizedNote(_ value: String) -> String {
        value
            .replacingOccurrences(of: "MINOR", with: "M")
            .replacingOccurrences(of: "MAJOR", with: "")
            .replacingOccurrences(of: "MIN", with: "M")
            .replacingOccurrences(of: "MAJ", with: "")
            .replacingOccurrences(of: "SHARP", with: "#")
            .replacingOccurrences(of: "FLAT", with: "B")
            .replacingOccurrences(of: "♯", with: "#")
            .replacingOccurrences(of: "♭", with: "B")
            .filter { $0 != "-" && $0 != "_" && !$0.isWhitespace }
    }

    private static let noteToCamelot: [String: (Int, Character)] = [
        "G#M": (1, "A"), "ABM": (1, "A"), "B": (1, "B"),
        "D#M": (2, "A"), "EBM": (2, "A"), "F#": (2, "B"), "GB": (2, "B"),
        "A#M": (3, "A"), "BBM": (3, "A"), "C#": (3, "B"), "DB": (3, "B"),
        "FM": (4, "A"), "G#": (4, "B"), "AB": (4, "B"),
        "CM": (5, "A"), "D#": (5, "B"), "EB": (5, "B"),
        "GM": (6, "A"), "A#": (6, "B"), "BB": (6, "B"),
        "DM": (7, "A"), "F": (7, "B"),
        "AM": (8, "A"), "C": (8, "B"),
        "EM": (9, "A"), "G": (9, "B"),
        "BM": (10, "A"), "D": (10, "B"),
        "F#M": (11, "A"), "GBM": (11, "A"), "A": (11, "B"),
        "C#M": (12, "A"), "DBM": (12, "A"), "E": (12, "B")
    ]
}
