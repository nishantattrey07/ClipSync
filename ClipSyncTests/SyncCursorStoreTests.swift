import Foundation
import XCTest
@testable import ClipSync

@MainActor
final class SyncCursorStoreTests: XCTestCase {
    func testLegacyCursorIsArchivedAndForcesFullReconciliation() throws {
        let fixture = makeDefaults()
        defer { fixture.cleanup() }
        let legacy = LegacyCursor(
            createdAt: Date(timeIntervalSince1970: 1_800_000_000),
            id: UUID()
        )
        fixture.defaults.set(try JSONEncoder().encode(legacy), forKey: "syncCursor")

        let store = SyncCursorStore(defaults: fixture.defaults)

        XCTAssertNil(store.load(channelId: String(repeating: "a", count: 64)))
        XCTAssertNil(fixture.defaults.data(forKey: "syncCursor"))
        XCTAssertNotNil(fixture.defaults.data(forKey: "syncCursor.legacy.v1"))
    }

    func testVersionedCursorsAreScopedByChannel() {
        let fixture = makeDefaults()
        defer { fixture.cleanup() }
        let store = SyncCursorStore(defaults: fixture.defaults)
        let channelA = String(repeating: "a", count: 64)
        let channelB = String(repeating: "b", count: 64)
        let cursorA = SyncCursor(
            channelId: channelA,
            createdAt: Date(timeIntervalSince1970: 1_800_000_000),
            id: UUID()
        )
        let cursorB = SyncCursor(
            channelId: channelB,
            createdAt: Date(timeIntervalSince1970: 1_800_000_001),
            id: UUID()
        )

        store.save(cursorA)
        store.save(cursorB)

        XCTAssertEqual(store.load(channelId: channelA), cursorA)
        XCTAssertEqual(store.load(channelId: channelB), cursorB)
    }

    func testServerTimestampPreservesMicrosecondCursorPrecision() {
        let date = Date(timeIntervalSince1970: 1_800_000_000.123456)

        XCTAssertEqual(ServerDate.encode(date), "2027-01-15T08:00:00.123456Z")
    }

    func testV2CursorMigratesToNormalizedV3AndArchivesSource() throws {
        let fixture = makeDefaults()
        defer { fixture.cleanup() }
        let channelId = String(repeating: "c", count: 64)
        let id = UUID(uuidString: "10000000-0000-0000-0000-000000000002")!
        let old = V2Cursor(
            formatVersion: 2,
            channelId: channelId,
            createdAt: Date(timeIntervalSince1970: 1_800_000_000.1234564),
            id: id
        )
        fixture.defaults.set(
            try JSONEncoder().encode(old),
            forKey: "syncCursor.v2.\(channelId)"
        )

        let migrated = try XCTUnwrap(SyncCursorStore(defaults: fixture.defaults).load(channelId: channelId))

        XCTAssertEqual(migrated.formatVersion, 3)
        XCTAssertEqual(
            migrated.createdAtMicroseconds,
            ServerDate.microseconds(since1970: old.createdAt)
        )
        XCTAssertEqual(migrated.id, id)
        XCTAssertNil(fixture.defaults.data(forKey: "syncCursor.v2.\(channelId)"))
        XCTAssertNotNil(fixture.defaults.data(forKey: "syncCursor.v2.archive.\(channelId)"))
        XCTAssertNotNil(fixture.defaults.data(forKey: "syncCursor.v3.\(channelId)"))
    }

    func testCatchUpBoundaryUsesMicrosecondsThenUUID() {
        let channelId = String(repeating: "d", count: 64)
        let cursorId = UUID(uuidString: "10000000-0000-0000-0000-000000000002")!
        let cursor = SyncCursor(
            channelId: channelId,
            createdAtMicroseconds: 1_800_000_000_123_456,
            id: cursorId
        )
        let sameServerMicrosecondWithFloatingPointDrift = Date(
            timeIntervalSince1970: 1_800_000_000.1234562
        )

        XCTAssertTrue(
            CatchUpManager.isNewer(
                timestamp: sameServerMicrosecondWithFloatingPointDrift,
                id: UUID(uuidString: "10000000-0000-0000-0000-000000000003")!,
                than: cursor
            )
        )
        XCTAssertFalse(
            CatchUpManager.isNewer(
                timestamp: sameServerMicrosecondWithFloatingPointDrift,
                id: cursorId,
                than: cursor
            )
        )
        XCTAssertFalse(
            CatchUpManager.isNewer(
                timestamp: sameServerMicrosecondWithFloatingPointDrift,
                id: UUID(uuidString: "10000000-0000-0000-0000-000000000001")!,
                than: cursor
            )
        )
    }

    private func makeDefaults() -> DefaultsFixture {
        let suiteName = "SyncCursorStoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return DefaultsFixture(defaults: defaults, suiteName: suiteName)
    }

    private struct DefaultsFixture {
        let defaults: UserDefaults
        let suiteName: String

        func cleanup() {
            defaults.removePersistentDomain(forName: suiteName)
        }
    }

    private struct LegacyCursor: Codable {
        let createdAt: Date
        let id: UUID
    }

    private struct V2Cursor: Codable {
        let formatVersion: Int
        let channelId: String
        let createdAt: Date
        let id: UUID
    }
}
