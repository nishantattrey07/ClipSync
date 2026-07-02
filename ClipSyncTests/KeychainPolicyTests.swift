import XCTest
@testable import ClipSync

final class KeychainPolicyTests: XCTestCase {
    func testKeychainPolicyIsStableNamespacedAndThisDeviceOnly() {
        XCTAssertEqual(ClipSyncKeychainPolicy.service, "com.nishantattrey.ClipSync.credentials")
        XCTAssertTrue(ClipSyncKeychainPolicy.isThisDeviceOnly)
    }

    func testDeniedBatchWriteDoesNotCommitPartialCredentials() {
        let original = KeychainHelper.AppCredentials(
            supabaseURL: "https://old.example",
            publishableKey: "old-key",
            clipboardSecret: String(repeating: "A", count: 43)
        )
        var persisted = original

        XCTAssertThrowsError(
            try KeychainHelper.commitUpdate(
                current: original,
                persist: { _ in throw TestError.denied }
            ) { candidate in
                candidate.supabaseURL = "https://new.example"
                candidate.publishableKey = "new-key"
            }
        )
        XCTAssertEqual(persisted, original)

        let committed = try? KeychainHelper.commitUpdate(
            current: original,
            persist: { persisted = $0 }
        ) { candidate in
            candidate.supabaseURL = "https://new.example"
            candidate.publishableKey = "new-key"
        }
        XCTAssertEqual(persisted, committed)
    }

    func testLegacyMigrationPersistsBeforeDeletingExactReference() throws {
        let legacyData = Data("legacy credentials".utf8)
        let persistentReference = Data([0x01, 0x02, 0x03])
        var operations: [String] = []

        let migrated = try KeychainHelper.migrateLegacyData(
            legacyData,
            persistentReference: persistentReference,
            persistNamespaced: { data in
                XCTAssertEqual(data, legacyData)
                operations.append("persist")
            },
            deleteLegacyReference: { reference in
                XCTAssertEqual(reference, persistentReference)
                operations.append("delete")
            }
        )

        XCTAssertEqual(migrated, legacyData)
        XCTAssertEqual(operations, ["persist", "delete"])
    }

    func testLegacyMigrationNeverDeletesAfterFailedNamespacedWrite() {
        var deleteCalled = false

        XCTAssertThrowsError(
            try KeychainHelper.migrateLegacyData(
                Data("legacy credentials".utf8),
                persistentReference: Data([0x04]),
                persistNamespaced: { _ in throw TestError.denied },
                deleteLegacyReference: { _ in deleteCalled = true }
            )
        )

        XCTAssertFalse(deleteCalled)
    }

    private enum TestError: Error {
        case denied
    }
}
