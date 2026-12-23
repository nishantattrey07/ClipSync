import Foundation
import Combine

public struct KnownDevice: Codable, Identifiable, Equatable {
    public let id: UUID
    public var profile: DeviceProfile?
    public var profileVersion: Int16
    public var updatedAt: Date
}

@MainActor
public final class DeviceDirectoryStore: ObservableObject {
    public static let shared = DeviceDirectoryStore()

    @Published public private(set) var devices: [UUID: KnownDevice] = [:]
    @Published public private(set) var aliases: [UUID: String] = [:]
    @Published public private(set) var lastError: String?

    private let cacheKeyPrefix = "deviceDirectory.cache.v1"
    private let aliasesKey = "deviceDirectory.aliases.v1"
    private let defaults: UserDefaults
    private let repository: ClipboardRepository
    private var keys: DerivedKeys?
    private var channelId: String?

    public init(defaults: UserDefaults = .standard, repository: ClipboardRepository? = nil) {
        self.defaults = defaults
        self.repository = repository ?? .shared
        loadLocalState()
    }

    public var knownDeviceIds: [UUID] {
        devices.keys.sorted { displayName(for: $0) < displayName(for: $1) }
    }

    public func configure(keys: DerivedKeys) {
        self.keys = keys
        self.channelId = keys.channelId
        devices = decode([UUID: KnownDevice].self, key: cacheKey(for: keys.channelId)) ?? [:]
    }

    public func resetConnection() {
        keys = nil
        channelId = nil
        lastError = nil
    }

    public func registerCurrentDevice(ownerName: String) async throws {
        guard let keys else { throw DeviceDirectoryError.notConfigured }
        let registration = try await Self.register(ownerName: ownerName, keys: keys, repository: repository)
        // The connection may have been removed or replaced while waiting.
        guard channelId == keys.channelId else { throw CancellationError() }
        adopt(registration)
    }

    struct Registration {
        let record: ClipboardDeviceRecord
        let profile: DeviceProfile
        let ownerName: String
    }

    /// Registers this Mac on a channel without changing any local state.
    static func register(
        ownerName: String,
        keys: DerivedKeys,
        repository: ClipboardRepository
    ) async throws -> Registration {
        let cleanName = try DeviceNamePolicy.validate(ownerName)
        let profile = DeviceProfile.current(ownerName: cleanName)
        let ciphertext = try profile.encrypted(using: keys)
        let identity = try DeviceIdentityStore.shared.requireIdentity()

        let record = try await repository.registerDevice(
            channelId: keys.channelId,
            deviceId: identity.deviceId,
            encryptedProfile: ciphertext,
            profileVersion: DeviceProfile.currentVersion,
            deviceSecret: identity.secret
        )
        return Registration(record: record, profile: profile, ownerName: cleanName)
    }

    func adopt(_ registration: Registration) {
        merge(registration.record, profile: registration.profile)
        Preferences.shared.deviceName = registration.ownerName
    }

    public func refresh() async throws {
        guard let keys, let channelId else { throw DeviceDirectoryError.notConfigured }
        let records = try await repository.fetchDevices(channelId: channelId)
        guard self.channelId == channelId else { throw CancellationError() }
        var updatedDevices: [UUID: KnownDevice] = [:]
        for record in records {
            let profile: DeviceProfile?
            do {
                if record.profileVersion == DeviceProfile.currentVersion {
                    profile = try DeviceProfile.decrypt(record.profileCiphertext, using: keys)
                } else {
                    profile = nil
                }
            } catch {
                AppLogger.shared.warning("Could not decrypt device profile \(record.deviceId)", category: .general)
                profile = nil
            }
            updatedDevices[record.deviceId] = KnownDevice(
                id: record.deviceId,
                profile: profile,
                profileVersion: record.profileVersion,
                updatedAt: record.updatedAt
            )
        }
        self.devices = updatedDevices
        persist(devices, key: cacheKey(for: channelId))
        lastError = nil
    }

    public func applyRealtime(_ record: ClipboardDeviceRecord) {
        guard record.channelId == channelId, let keys else { return }
        merge(record, keys: keys)
    }

    public func setOwnerName(_ ownerName: String) async throws {
        try await registerCurrentDevice(ownerName: ownerName)
    }

    public func setAlias(_ alias: String?, for deviceId: UUID) {
        guard deviceId != DeviceIdentityStore.shared.deviceId else { return }
        let clean = alias?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if clean.isEmpty {
            aliases.removeValue(forKey: deviceId)
        } else {
            aliases[deviceId] = clean
        }
        persist(aliases, key: aliasesKey)
    }

    public func displayName(for deviceId: UUID) -> String {
        Self.resolveDisplayName(
            deviceId: deviceId,
            currentDeviceId: DeviceIdentityStore.shared.deviceId,
            alias: aliases[deviceId],
            profile: devices[deviceId]?.profile
        )
    }

    static func resolveDisplayName(
        deviceId: UUID,
        currentDeviceId: UUID?,
        alias: String?,
        profile: DeviceProfile?
    ) -> String {
        if deviceId == currentDeviceId { return "This Mac" }
        if let alias, !alias.isEmpty { return alias }
        if let ownerName = profile?.ownerName, !ownerName.isEmpty { return ownerName }
        return "\(profile?.platform ?? "Device") \(deviceId.uuidString.prefix(6))"
    }

    public func publishedName(for deviceId: UUID) -> String? {
        devices[deviceId]?.profile?.ownerName
    }

    private func merge(_ record: ClipboardDeviceRecord, keys: DerivedKeys) {
        do {
            guard record.profileVersion == DeviceProfile.currentVersion else {
                merge(record, profile: nil)
                return
            }
            merge(record, profile: try DeviceProfile.decrypt(record.profileCiphertext, using: keys))
        } catch {
            AppLogger.shared.warning("Could not decrypt device profile \(record.deviceId)", category: .general)
            merge(record, profile: nil)
        }
    }

    private func merge(_ record: ClipboardDeviceRecord, profile: DeviceProfile?) {
        devices[record.deviceId] = KnownDevice(
            id: record.deviceId,
            profile: profile,
            profileVersion: record.profileVersion,
            updatedAt: record.updatedAt
        )
        guard let channelId else { return }
        persist(devices, key: cacheKey(for: channelId))
    }

    private func loadLocalState() {
        aliases = decode([UUID: String].self, key: aliasesKey) ?? [:]
    }

    private func cacheKey(for channelId: String) -> String {
        "\(cacheKeyPrefix).\(channelId)"
    }

    private func persist<T: Encodable>(_ value: T, key: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        defaults.set(data, forKey: key)
    }

    private func decode<T: Decodable>(_ type: T.Type, key: String) -> T? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}

public enum DeviceDirectoryError: LocalizedError {
    case notConfigured

    public var errorDescription: String? {
        switch self {
        case .notConfigured: return "The device directory is not configured."
        }
    }
}
