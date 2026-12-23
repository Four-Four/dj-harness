// Copyright (c) 2026 Robert J Williams.
// SPDX-License-Identifier: MIT

import Darwin
import Foundation

/// Metadata identity for the two materialized source files. Not a content hash
/// or a security attestation. Read away from the UI; unavailable means no reuse.
struct MixAuditionFiles: Equatable, Sendable {
    struct Stamp: Equatable, Sendable {
        let device: Int64
        let inode: UInt64
        let bytes: Int64
        let modifiedSeconds: Int64
        let modifiedNanos: Int64
        let changedSeconds: Int64
        let changedNanos: Int64

        static func read(_ url: URL) -> Self? {
            guard url.isFileURL else { return nil }
            var info = stat()
            let found = url.withUnsafeFileSystemRepresentation { path in
                guard let path else { return false }
                return Darwin.lstat(path, &info) == 0
            }
            guard found, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 else { return nil }
            return .init(device: Int64(info.st_dev), inode: UInt64(info.st_ino), bytes: Int64(info.st_size),
                modifiedSeconds: Int64(info.st_mtimespec.tv_sec), modifiedNanos: Int64(info.st_mtimespec.tv_nsec),
                changedSeconds: Int64(info.st_ctimespec.tv_sec), changedNanos: Int64(info.st_ctimespec.tv_nsec))
        }
    }
    let outgoing: Stamp
    let incoming: Stamp
    var stemFiles: [Stamp] = []
}
