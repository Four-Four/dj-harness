# Embedded SQLCipher

SQLCipher Community 4.19.0, independently compiled from Zetetic's official source.
Upstream: https://github.com/sqlcipher/sqlcipher/tree/v4.19.0
The exact commit, archive checksum, original amalgamation checksums and generated
file checksums are recorded in `manifest.json`.

This directory is third-party code, **not** licensed under the project
license. Retain `LICENSE.txt` (Zetetic BSD-3-Clause) and `SQLITE_LICENSE.md`.
Normal builds compile the committed amalgamation offline; no download, Homebrew,
Rekordbox binary, OpenSSL runtime or command-line tool is required by the app.

The source transformation prefixes C identifiers beginning with `sqlite3`,
`sqlcipher`, `fts5`, `Fts5` or `xoshiro_` with `ff_`. The public header enables codec API
declarations. Upstream comments and literals are unchanged. This prevents
symbol interposition with Apple's SQLite used by macOS. The
implementation uses Apple's CommonCrypto/Security provider and disables loadable
extensions. Compile settings live in `Package.swift`.
