import SwiftData

enum ClipSyncMigrationPlan: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] {
        [ClipSyncSchemaV1.self, ClipSyncSchemaV2.self]
    }

    static var stages: [MigrationStage] {
        [
            .lightweight(fromVersion: ClipSyncSchemaV1.self, toVersion: ClipSyncSchemaV2.self)
        ]
    }
}

enum ClipSyncSchema {
    static let currentVersion = ClipSyncSchemaV2.versionIdentifier
    static let currentVersionString = currentVersion.description

    static var current: Schema {
        Schema(versionedSchema: ClipSyncSchemaV2.self)
    }
}
