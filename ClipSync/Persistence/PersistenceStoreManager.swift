import Foundation
import CryptoKit
import SwiftData

struct PersistenceStoreManager {
    struct Locations: Equatable {
        let rootDirectory: URL
        let dataDirectory: URL
        let storeURL: URL
        let stateURL: URL
        let recoveryDirectory: URL
        let migrationSnapshotDirectory: URL
        let legacyStoreURL: URL

        static func application(
            fileManager: FileManager = .default,
            bundleIdentifier: String = Bundle.main.bundleIdentifier ?? "com.nishantattrey.ClipSync"
        ) throws -> Locations {
            let applicationSupport = try fileManager.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
            return locations(
                rootDirectory: applicationSupport.appendingPathComponent(
                    bundleIdentifier,
                    isDirectory: true
                ),
                // `default.store` is shared by every app that used SwiftData's default
                // location, so a development build must never relocate it.
                legacyStoreURL: BuildIsolation.isDevelopmentBuild
                    ? applicationSupport
                        .appendingPathComponent(bundleIdentifier, isDirectory: true)
                        .appendingPathComponent("no-legacy.store")
                    : applicationSupport.appendingPathComponent("default.store")
            )
        }

        static func locations(rootDirectory: URL, legacyStoreURL: URL) -> Locations {
            let dataDirectory = rootDirectory.appendingPathComponent("Data", isDirectory: true)
            let recoveryDirectory = rootDirectory.appendingPathComponent("Recovery", isDirectory: true)
            return Locations(
                rootDirectory: rootDirectory,
                dataDirectory: dataDirectory,
                storeURL: dataDirectory.appendingPathComponent("ClipSync.store"),
                stateURL: dataDirectory.appendingPathComponent("store-state.json"),
                recoveryDirectory: recoveryDirectory,
                migrationSnapshotDirectory: recoveryDirectory.appendingPathComponent(
                    "MigrationSnapshot",
                    isDirectory: true
                ),
                legacyStoreURL: legacyStoreURL
            )
        }
    }

    struct OpenedStore {
        let container: ModelContainer
        let migrationSnapshotURL: URL?
        let relocatedLegacyStore: Bool
    }

    struct StoreState: Codable, Equatable {
        let schemaVersion: String
    }

    struct SnapshotManifest: Codable, Equatable {
        let sourceSchemaVersion: String
        let targetSchemaVersion: String
        let createdAt: Date
        let files: [SnapshotFile]
    }

    struct SnapshotFile: Codable, Equatable {
        let relativePath: String
        let byteCount: Int64
        let sha256: String
    }

    enum StoreError: LocalizedError {
        case incompleteDestination(URL)
        case missingStoreAfterRelocation(URL)
        case insufficientDiskSpace(required: Int64, available: Int64)

        var errorDescription: String? {
            switch self {
            case .incompleteDestination(let url):
                return "ClipSync found an incomplete persistence migration at \(url.path). No files were deleted."
            case .missingStoreAfterRelocation(let url):
                return "ClipSync could not create the relocated store at \(url.path). The original store was preserved."
            case .insufficientDiskSpace(let required, let available):
                return "ClipSync needs \(required) bytes of free space to protect and migrate clipboard history, but only \(available) bytes are available. No files were changed."
            }
        }
    }

    let locations: Locations
    let fileManager: FileManager
    private let availableCapacity: (URL) throws -> Int64?

    init(
        locations: Locations,
        fileManager: FileManager = .default,
        availableCapacity: @escaping (URL) throws -> Int64? = Self.volumeAvailableCapacity
    ) {
        self.locations = locations
        self.fileManager = fileManager
        self.availableCapacity = availableCapacity
    }

    static func application(fileManager: FileManager = .default) throws -> PersistenceStoreManager {
        PersistenceStoreManager(
            locations: try .application(fileManager: fileManager),
            fileManager: fileManager
        )
    }

    func openStore() throws -> OpenedStore {
        let preparation = try prepareStore()
        let schema = ClipSyncSchema.current
        let configuration = ModelConfiguration(
            "ClipSync",
            schema: schema,
            url: locations.storeURL,
            cloudKitDatabase: .none
        )

        do {
            let container = try ModelContainer(
                for: schema,
                migrationPlan: ClipSyncMigrationPlan.self,
                configurations: [configuration]
            )
            try writeStoreState()
            if preparation.relocatedLegacyStore {
                removeLegacyStoreFamilyAfterSuccessfulRelocation()
            }
            return OpenedStore(
                container: container,
                migrationSnapshotURL: preparation.snapshotURL,
                relocatedLegacyStore: preparation.relocatedLegacyStore
            )
        } catch {
            AppLogger.shared.error(
                "Persistent store could not be opened; all source and recovery files were preserved",
                category: .database,
                error: error
            )
            throw error
        }
    }

    static func makeInMemoryFallback() throws -> ModelContainer {
        let schema = ClipSyncSchema.current
        return try ModelContainer(
            for: schema,
            configurations: ModelConfiguration(
                "ClipSync-Recovery",
                schema: schema,
                isStoredInMemoryOnly: true,
                allowsSave: true,
                cloudKitDatabase: .none
            )
        )
    }

    private struct Preparation {
        let snapshotURL: URL?
        let relocatedLegacyStore: Bool
    }

    private func prepareStore() throws -> Preparation {
        try fileManager.createDirectory(
            at: locations.rootDirectory,
            withIntermediateDirectories: true
        )

        if fileManager.fileExists(atPath: locations.storeURL.path) {
            let snapshotURL = try snapshotIfSchemaTransitionIsRequired(
                storeURL: locations.storeURL
            )
            return Preparation(snapshotURL: snapshotURL, relocatedLegacyStore: false)
        }

        if fileManager.fileExists(atPath: locations.dataDirectory.path) {
            let contents = try fileManager.contentsOfDirectory(
                at: locations.dataDirectory,
                includingPropertiesForKeys: nil
            )
            if !contents.isEmpty {
                throw StoreError.incompleteDestination(locations.dataDirectory)
            }
        }

        guard fileManager.fileExists(atPath: locations.legacyStoreURL.path) else {
            try fileManager.createDirectory(
                at: locations.dataDirectory,
                withIntermediateDirectories: true
            )
            return Preparation(snapshotURL: nil, relocatedLegacyStore: false)
        }

        let snapshotURL = try createOrReuseMigrationSnapshot(
            storeURL: locations.legacyStoreURL,
            sourceVersion: "legacy-unversioned"
        )
        try relocateLegacyStore()
        guard fileManager.fileExists(atPath: locations.storeURL.path) else {
            throw StoreError.missingStoreAfterRelocation(locations.storeURL)
        }
        return Preparation(snapshotURL: snapshotURL, relocatedLegacyStore: true)
    }

    private func snapshotIfSchemaTransitionIsRequired(storeURL: URL) throws -> URL? {
        guard readStoreState()?.schemaVersion != ClipSyncSchema.currentVersionString else {
            return nil
        }
        let sourceVersion = readStoreState()?.schemaVersion ?? "unknown"
        return try createOrReuseMigrationSnapshot(
            storeURL: storeURL,
            sourceVersion: sourceVersion
        )
    }

    private func createOrReuseMigrationSnapshot(
        storeURL: URL,
        sourceVersion: String
    ) throws -> URL {
        let manifestURL = locations.migrationSnapshotDirectory.appendingPathComponent(
            "manifest.json"
        )
        if let manifest = readSnapshotManifest(at: manifestURL),
           manifest.targetSchemaVersion == ClipSyncSchema.currentVersionString,
           snapshotMatchesManifest(manifest) {
            return locations.migrationSnapshotDirectory
        }

        try ensureMigrationCapacity(for: storeURL)

        try fileManager.createDirectory(
            at: locations.recoveryDirectory,
            withIntermediateDirectories: true
        )
        let temporaryDirectory = locations.recoveryDirectory.appendingPathComponent(
            ".MigrationSnapshot-\(UUID().uuidString)",
            isDirectory: true
        )
        let snapshotStoreDirectory = temporaryDirectory.appendingPathComponent(
            "Store",
            isDirectory: true
        )
        try fileManager.createDirectory(
            at: snapshotStoreDirectory,
            withIntermediateDirectories: true
        )

        do {
            try copyStoreFamily(
                from: storeURL,
                to: snapshotStoreDirectory.appendingPathComponent(storeURL.lastPathComponent)
            )
            let files = try snapshotFiles(in: snapshotStoreDirectory)
            let manifest = SnapshotManifest(
                sourceSchemaVersion: sourceVersion,
                targetSchemaVersion: ClipSyncSchema.currentVersionString,
                createdAt: Date(),
                files: files
            )
            let manifestData = try JSONEncoder.clipSync.encode(manifest)
            try manifestData.write(
                to: temporaryDirectory.appendingPathComponent("manifest.json"),
                options: .atomic
            )

            if fileManager.fileExists(atPath: locations.migrationSnapshotDirectory.path) {
                try fileManager.removeItem(at: locations.migrationSnapshotDirectory)
            }
            try fileManager.moveItem(
                at: temporaryDirectory,
                to: locations.migrationSnapshotDirectory
            )
            return locations.migrationSnapshotDirectory
        } catch {
            try? fileManager.removeItem(at: temporaryDirectory)
            throw error
        }
    }

    private func relocateLegacyStore() throws {
        let stagingDirectory = locations.rootDirectory.appendingPathComponent(
            ".DataMigration-\(UUID().uuidString)",
            isDirectory: true
        )
        try fileManager.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)

        do {
            let stagingStoreURL = stagingDirectory.appendingPathComponent(
                locations.storeURL.lastPathComponent
            )
            try copyStoreFamily(from: locations.legacyStoreURL, to: stagingStoreURL)
            if fileManager.fileExists(atPath: locations.dataDirectory.path) {
                let contents = try fileManager.contentsOfDirectory(
                    at: locations.dataDirectory,
                    includingPropertiesForKeys: nil
                )
                guard contents.isEmpty else {
                    throw StoreError.incompleteDestination(locations.dataDirectory)
                }
                try fileManager.removeItem(at: locations.dataDirectory)
            }
            try fileManager.moveItem(at: stagingDirectory, to: locations.dataDirectory)
        } catch {
            try? fileManager.removeItem(at: stagingDirectory)
            throw error
        }
    }

    private func copyStoreFamily(from sourceStoreURL: URL, to destinationStoreURL: URL) throws {
        try fileManager.copyItem(at: sourceStoreURL, to: destinationStoreURL)

        // SQLite recreates -shm coordination state. Copying it produces an unstable,
        // unnecessary snapshot file; the database and WAL are the durable store family.
        for suffix in ["-wal"] {
            let source = URL(fileURLWithPath: sourceStoreURL.path + suffix)
            guard fileManager.fileExists(atPath: source.path) else { continue }
            try fileManager.copyItem(
                at: source,
                to: URL(fileURLWithPath: destinationStoreURL.path + suffix)
            )
        }

        let sourceSupport = supportDirectory(for: sourceStoreURL)
        if fileManager.fileExists(atPath: sourceSupport.path) {
            try fileManager.copyItem(
                at: sourceSupport,
                to: supportDirectory(for: destinationStoreURL)
            )
        }
    }

    private func removeLegacyStoreFamilyAfterSuccessfulRelocation() {
        let urls = [
            locations.legacyStoreURL,
            URL(fileURLWithPath: locations.legacyStoreURL.path + "-wal"),
            URL(fileURLWithPath: locations.legacyStoreURL.path + "-shm"),
            supportDirectory(for: locations.legacyStoreURL),
        ]
        for url in urls where fileManager.fileExists(atPath: url.path) {
            do {
                try fileManager.removeItem(at: url)
            } catch {
                AppLogger.shared.warning(
                    "Relocated store opened successfully, but legacy file could not be removed: \(url.path)",
                    category: .database
                )
            }
        }
    }

    private func writeStoreState() throws {
        let data = try JSONEncoder.clipSync.encode(
            StoreState(schemaVersion: ClipSyncSchema.currentVersionString)
        )
        try data.write(to: locations.stateURL, options: .atomic)
    }

    private func readStoreState() -> StoreState? {
        guard let data = try? Data(contentsOf: locations.stateURL) else { return nil }
        return try? JSONDecoder.clipSync.decode(StoreState.self, from: data)
    }

    private func readSnapshotManifest(at url: URL) -> SnapshotManifest? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder.clipSync.decode(SnapshotManifest.self, from: data)
    }

    private func snapshotFiles(in directory: URL) throws -> [SnapshotFile] {
        let resourceKeys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
        let baseComponents = directory.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        guard let enumerator = fileManager.enumerator(
            at: directory,
            includingPropertiesForKeys: Array(resourceKeys),
            options: []
        ) else {
            return []
        }
        var files: [SnapshotFile] = []
        for case let fileURL as URL in enumerator {
            let values = try fileURL.resourceValues(forKeys: resourceKeys)
            guard values.isRegularFile == true else { continue }
            let fileComponents = fileURL.resolvingSymlinksInPath().standardizedFileURL.pathComponents
            guard fileComponents.starts(with: baseComponents) else { continue }
            let relativePath = fileComponents.dropFirst(baseComponents.count)
                .joined(separator: "/")
            guard !relativePath.isEmpty else { continue }
            files.append(
                SnapshotFile(
                    relativePath: relativePath,
                    byteCount: Int64(values.fileSize ?? 0),
                    sha256: try sha256(of: fileURL)
                )
            )
        }
        return files.sorted { $0.relativePath < $1.relativePath }
    }

    private func snapshotMatchesManifest(_ manifest: SnapshotManifest) -> Bool {
        snapshotValidationIssue(manifest) == nil
    }

    private func snapshotValidationIssue(_ manifest: SnapshotManifest) -> String? {
        let storeDirectory = locations.migrationSnapshotDirectory.appendingPathComponent(
            "Store",
            isDirectory: true
        ).standardizedFileURL
        guard !manifest.files.isEmpty else { return "manifest contains no files" }
        for expected in manifest.files {
            let fileURL = storeDirectory.appendingPathComponent(expected.relativePath)
                .standardizedFileURL
            guard fileURL.path.hasPrefix(storeDirectory.path + "/") else {
                return "unsafe snapshot path: \(expected.relativePath)"
            }
            guard let values = try? fileURL.resourceValues(
                forKeys: [.isRegularFileKey, .fileSizeKey]
            ), values.isRegularFile == true else {
                return "missing snapshot file: \(expected.relativePath)"
            }
            let actualSize = Int64(values.fileSize ?? -1)
            guard actualSize == expected.byteCount else {
                return "snapshot size mismatch for \(expected.relativePath): expected \(expected.byteCount), got \(actualSize)"
            }
            guard let digest = try? sha256(of: fileURL) else {
                return "could not hash snapshot file: \(expected.relativePath)"
            }
            guard digest == expected.sha256 else {
                return "snapshot checksum mismatch for \(expected.relativePath)"
            }
        }
        return nil
    }

    private func ensureMigrationCapacity(for storeURL: URL) throws {
        guard let available = try availableCapacity(locations.recoveryDirectory) else { return }
        let sourceBytes = try storeFamilyByteCount(for: storeURL)
        let reserve: Int64 = 16 * 1_024 * 1_024
        let (copiesBytes, overflowed) = sourceBytes.multipliedReportingOverflow(by: 2)
        let (required, reserveOverflowed) = copiesBytes.addingReportingOverflow(reserve)
        guard !overflowed, !reserveOverflowed, available >= required else {
            throw StoreError.insufficientDiskSpace(
                required: overflowed || reserveOverflowed ? Int64.max : required,
                available: available
            )
        }
    }

    private func storeFamilyByteCount(for storeURL: URL) throws -> Int64 {
        var total: Int64 = 0
        let urls = [
            storeURL,
            URL(fileURLWithPath: storeURL.path + "-wal"),
            supportDirectory(for: storeURL),
        ]
        for url in urls where fileManager.fileExists(atPath: url.path) {
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
            if values.isDirectory == true {
                guard let enumerator = fileManager.enumerator(
                    at: url,
                    includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]
                ) else { continue }
                for case let fileURL as URL in enumerator {
                    let fileValues = try fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                    guard fileValues.isRegularFile == true else { continue }
                    total = try adding(Int64(fileValues.fileSize ?? 0), to: total)
                }
            } else {
                total = try adding(Int64(values.fileSize ?? 0), to: total)
            }
        }
        return total
    }

    private func adding(_ value: Int64, to total: Int64) throws -> Int64 {
        let (sum, overflowed) = total.addingReportingOverflow(value)
        guard !overflowed else {
            throw StoreError.insufficientDiskSpace(required: Int64.max, available: 0)
        }
        return sum
    }

    private func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    nonisolated private static func volumeAvailableCapacity(at url: URL) throws -> Int64? {
        try url.deletingLastPathComponent()
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
    }

    private func supportDirectory(for storeURL: URL) -> URL {
        let baseName = storeURL.deletingPathExtension().lastPathComponent
        return storeURL.deletingLastPathComponent().appendingPathComponent(
            ".\(baseName)_SUPPORT",
            isDirectory: true
        )
    }
}

private extension JSONEncoder {
    static var clipSync: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }
}

private extension JSONDecoder {
    static var clipSync: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
