import Foundation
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
                legacyStoreURL: applicationSupport.appendingPathComponent("default.store")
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
    }

    enum StoreError: LocalizedError {
        case incompleteDestination(URL)
        case missingStoreAfterRelocation(URL)

        var errorDescription: String? {
            switch self {
            case .incompleteDestination(let url):
                return "ClipSync found an incomplete persistence migration at \(url.path). No files were deleted."
            case .missingStoreAfterRelocation(let url):
                return "ClipSync could not create the relocated store at \(url.path). The original store was preserved."
            }
        }
    }

    let locations: Locations
    let fileManager: FileManager

    init(locations: Locations, fileManager: FileManager = .default) {
        self.locations = locations
        self.fileManager = fileManager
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
           manifest.targetSchemaVersion == ClipSyncSchema.currentVersionString {
            return locations.migrationSnapshotDirectory
        }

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

        for suffix in ["-wal", "-shm"] {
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
            let relativePath = String(fileURL.path.dropFirst(directory.path.count + 1))
            files.append(
                SnapshotFile(
                    relativePath: relativePath,
                    byteCount: Int64(values.fileSize ?? 0)
                )
            )
        }
        return files.sorted { $0.relativePath < $1.relativePath }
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
