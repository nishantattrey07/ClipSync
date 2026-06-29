import SwiftData

enum ClipSyncMigrationPlan: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] {
        [ClipSyncSchemaV1.self]
    }

    static var stages: [MigrationStage] {
        []
    }
}

enum ClipSyncSchema {
    static let currentVersion = ClipSyncSchemaV1.versionIdentifier
    static let currentVersionString = currentVersion.description

    static var current: Schema {
        Schema(versionedSchema: ClipSyncSchemaV1.self)
    }
}
