import XCTest
@testable import ClipSync

@MainActor
final class ClipboardRepositoryContractTests: XCTestCase {
    func testStoragePathsAcceptOnlyUUIDEncryptedObjects() throws {
        let id = UUID()
        let path = ClipboardStoragePath.make(for: id)

        XCTAssertEqual(path, "\(id.uuidString).enc")
        XCTAssertNoThrow(try ClipboardStoragePath.validate(path))

        for invalid in [
            "../\(path)",
            "folder/\(path)",
            "\(id.uuidString).png",
            "not-a-uuid.enc",
            "\(id.uuidString).enc/other"
        ] {
            XCTAssertThrowsError(try ClipboardStoragePath.validate(invalid), invalid)
        }
    }

    func testFetchAfterRequestUsesExactRPCKeysAndMicroseconds() throws {
        let id = UUID()
        let timestamp: Int64 = 1_800_000_000_123_456
        let parameters = ClipboardRepositoryContract.FetchAfterParameters(
            p_channel_id: String(repeating: "a", count: 64),
            p_limit: 50,
            p_after_timestamp: ServerDate.encode(timestamp),
            p_after_id: id
        )

        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(parameters)) as? [String: Any]
        )
        XCTAssertEqual(Set(object.keys), [
            "p_channel_id", "p_limit", "p_after_timestamp", "p_after_id"
        ])
        XCTAssertEqual(object["p_after_timestamp"] as? String, "2027-01-15T08:00:00.123456Z")
        XCTAssertEqual(object["p_after_id"] as? String, id.uuidString)
    }

    func testInsertRequestPreservesAllSecuritySensitiveRPCKeys() throws {
        let parameters = ClipboardRepositoryContract.InsertItemParameters(
            p_id: UUID(),
            p_channel_id: String(repeating: "b", count: 64),
            p_device_id: UUID(),
            p_device_secret: String(repeating: "A", count: 43),
            p_kind: "image",
            p_payload_version: 1,
            p_ciphertext: nil,
            p_image_path: ClipboardStoragePath.make(for: UUID()),
            p_thumbnail_ciphertext: "thumbnail",
            p_mime_type: "image/png"
        )

        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(parameters)) as? [String: Any]
        )
        XCTAssertEqual(Set(object.keys), [
            "p_id", "p_channel_id", "p_device_id", "p_device_secret", "p_kind",
            "p_payload_version", "p_image_path", "p_thumbnail_ciphertext", "p_mime_type"
        ])
        XCTAssertEqual(object["p_kind"] as? String, "image")
        XCTAssertEqual(object["p_payload_version"] as? Int, 1)
    }

    func testRepositoryResponseDecodingRejectsUnknownAndMalformedData() throws {
        XCTAssertEqual(
            try ClipboardRepositoryContract.decodeInsertResult(Data(#"{"status":"inserted"}"#.utf8)),
            .inserted
        )
        XCTAssertThrowsError(
            try ClipboardRepositoryContract.decodeInsertResult(Data(#"{"status":"unexpected"}"#.utf8))
        )
        XCTAssertThrowsError(try ClipboardRepositoryContract.decodeItems(Data(#"[{"id":1}]"#.utf8)))
    }

    func testCatchUpManagerUsesInjectedRepositoryAndValidatesOrdering() async throws {
        let channelId = String(repeating: "c", count: 64)
        let first = record(channelId: channelId, createdAt: Date(timeIntervalSince1970: 10))
        let second = record(channelId: channelId, createdAt: Date(timeIntervalSince1970: 11))
        let repository = CatchUpRepositoryStub(records: [first, second])
        let manager = CatchUpManager(repository: repository)

        let result = try await manager.nextPage(channelId: channelId, after: nil)
        XCTAssertEqual(result.map(\.id), [first.id, second.id])
        let requestedChannelId = await repository.requestedChannelId
        let requestedLimit = await repository.requestedLimit
        XCTAssertEqual(requestedChannelId, channelId)
        XCTAssertEqual(requestedLimit, 50)

        await repository.setRecords([second, first])
        await XCTAssertThrowsErrorAsync {
            _ = try await manager.nextPage(channelId: channelId, after: nil)
        }
    }

    private func record(channelId: String, createdAt: Date) -> ClipboardItemRecord {
        ClipboardItemRecord(
            id: UUID(),
            channelId: channelId,
            deviceId: UUID(),
            kind: "text",
            ciphertext: "ciphertext",
            createdAt: createdAt
        )
    }
}

@MainActor
private final class CatchUpRepositoryStub: CatchUpRepositoryProtocol {
    var records: [ClipboardItemRecord]
    var requestedChannelId: String?
    var requestedLimit: Int?

    init(records: [ClipboardItemRecord]) {
        self.records = records
    }

    func setRecords(_ records: [ClipboardItemRecord]) {
        self.records = records
    }

    func fetchCloudItemsAfter(
        channelId: String,
        limit: Int,
        afterTimestampMicroseconds: Int64?,
        afterId: UUID?
    ) async throws -> [ClipboardItemRecord] {
        requestedChannelId = channelId
        requestedLimit = limit
        return records
    }
}

private extension XCTestCase {
    func XCTAssertThrowsErrorAsync(
        _ expression: () async throws -> Void,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            try await expression()
            XCTFail("Expected expression to throw", file: file, line: line)
        } catch {
            // Expected.
        }
    }
}
