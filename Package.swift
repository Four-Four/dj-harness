// swift-tools-version: 5.10
import PackageDescription

let testing = ["-F", "/Library/Developer/CommandLineTools/Library/Developer/Frameworks"]

let package = Package(
  name: "DJHarness",
  platforms: [.macOS(.v14)],
  products: [.executable(name: "DJHarness", targets: ["FourFourRadio"])],
  targets: [
    .target(name: "RadioAudioRouting"),
    .target(
        name: "FourFourSQLCipher",
        path: "Vendor/SQLCipher",
        exclude: ["README.md", "LICENSE.txt", "SQLITE_LICENSE.md", "manifest.json"],
        sources: ["sqlite3.c"],
        publicHeadersPath: "include",
        cSettings: [
            .define("SQLITE_HAS_CODEC"),
            .define("SQLCIPHER_CRYPTO_CC"),
            .define("SQLITE_EXTRA_INIT", to: "ff_sqlcipher_extra_init"),
            .define("SQLITE_EXTRA_SHUTDOWN", to: "ff_sqlcipher_extra_shutdown"),
            .define("SQLITE_TEMP_STORE", to: "2"),
            .define("SQLITE_THREADSAFE", to: "1"),
            // Keep system-header modules and SQLite's own assertions in
            // agreement even in SwiftPM debug builds of this C dependency.
            .define("NDEBUG", to: "1"),
            .define("SQLITE_OMIT_LOAD_EXTENSION"),
            // This amalgamation configures C macros before system includes;
            // textual headers avoid conflicting cached MIN/MAX/assert macros.
            .unsafeFlags(["-fno-modules"])
        ],
        linkerSettings: [.linkedFramework("Security")]
    ),
    .target(name: "RadioDatabase", dependencies: ["FourFourSQLCipher"]),
    .target(name: "RadioBackend", resources: [.copy("DemucsWorker.py")]),
    .executableTarget(name: "FourFourRadio", dependencies: ["RadioAudioRouting", "RadioBackend", "RadioDatabase"],
                      resources: [.copy("SetNotes")]),
    .testTarget(name: "FourFourRadioTests", dependencies: ["FourFourRadio", "RadioBackend", "RadioDatabase", "FourFourSQLCipher"],
                swiftSettings: [.unsafeFlags(testing)], linkerSettings: [.unsafeFlags(testing)])
  ]
)
