import Foundation
import Combine

@MainActor
public final class AppState: ObservableObject {
    public enum State: Equatable {
        case unconfigured
        case configured
        case connecting
        case error(String)
    }

    @Published public var state: State = .unconfigured
    /// Whether this Mac is registered on the current channel. Uploads are rejected until it is.
    @Published public private(set) var isDeviceRegistered = false
    private var configurationTask: Task<Void, Never>?
    @Published public var derivedKeys: DerivedKeys?
    @Published public var channelSecretWarning: String?

    public static let shared = AppState()
    
    private init() {
        guard !RuntimeEnvironment.isRunningTests else { return }
        checkConfiguration()
    }
    
    public func checkConfiguration() {
        AppLogger.shared.info("checkConfiguration() called", category: .general)
        do {
            _ = try DeviceIdentityStore.shared.requireIdentity()
        } catch {
            self.state = .error(error.localizedDescription)
            return
        }
        let credentials: KeychainHelper.AppCredentials
        do {
            credentials = try KeychainHelper.shared.readCredentials()
        } catch {
            self.state = .error(error.localizedDescription)
            return
        }
        if credentials.supabaseURL != nil,
           credentials.publishableKey != nil,
           let secret = credentials.clipboardSecret {
            let assessment = ChannelSecretPolicy.assess(secret)
            channelSecretWarning = assessment.isAccepted ? nil
                : "This existing channel uses a weak legacy secret. Rotate it by creating a new channel when practical."
            
            AppLogger.shared.info("Keychain credentials found. Validating...", category: .general)
            self.state = .connecting
            
            configurationTask?.cancel()
            configurationTask = Task { await connect(secret: secret) }
        } else {
            AppLogger.shared.info("Keychain credentials missing.", category: .general)
            self.state = .unconfigured
        }
    }

    /// Connects with saved credentials. A Mac that is offline stays configured: only a clear
    /// answer from the server asks for the user's attention.
    private func connect(secret: String) async {
        do {
            let connection = try SupabaseManager.shared.initialize()
            let validation = await SupabaseManager.shared.validate(connection)
            guard !Task.isCancelled else { return }

            let keys = try KeyDerivation.deriveKeys(from: secret)
            if derivedKeys?.channelId != keys.channelId { isDeviceRegistered = false }
            DeviceDirectoryStore.shared.configure(keys: keys)
            derivedKeys = keys

            if let failure = validation.definiteFailure {
                state = .error("Failed to connect: Supabase validation failed: \(failure).")
                return
            }
            state = .configured
            if !validation.isFullyValid {
                AppLogger.shared.warning(
                    "Supabase could not be fully checked; keeping the saved configuration and retrying",
                    category: .network
                )
            }
        } catch {
            AppLogger.shared.error("Error during initialization", category: .general, error: error)
            state = .error("Failed to connect: \(error.localizedDescription)")
            return
        }
        await registerUntilSuccessful()
    }

    private func registerUntilSuccessful() async {
        var attempt = 0
        while !Task.isCancelled {
            do {
                try await DeviceDirectoryStore.shared.registerCurrentDevice(
                    ownerName: Preferences.shared.deviceName
                )
                guard !Task.isCancelled else { return }
                isDeviceRegistered = true
                AppLogger.shared.info("Successfully configured and connected.", category: .general)
                return
            } catch {
                guard !Task.isCancelled else { return }
                AppLogger.shared.error("Device registration failed", category: .network, error: error)
                if SupabaseFailure.isDefinite(error) {
                    state = .error("Failed to connect: \(error.localizedDescription)")
                    return
                }
                attempt += 1
                try? await Task.sleep(for: .seconds(min(60, OutboundRetryPolicy.delay(forAttempt: attempt))))
            }
        }
    }

    /// Checks new connection details and saves them only once everything has succeeded.
    ///
    /// `state` does not change until then, because the setup form is shown only while ClipSync is
    /// unconfigured and must keep what the user typed.
    public func configure(url: String, key: String, secret: String, deviceName: String) async throws {
        _ = try DeviceIdentityStore.shared.requireIdentity()
        let assessment = ChannelSecretPolicy.assess(secret)
        guard assessment.isAccepted else {
            throw ChannelSecretPolicyError.rejected(assessment.message)
        }

        let connection = try SupabaseConnection(urlString: url, key: key)
        let validation = await SupabaseManager.shared.validate(connection)
        guard validation.isFullyValid else {
            throw NSError(
                domain: "ValidationFailed",
                code: 1,
                userInfo: [
                    NSLocalizedDescriptionKey: "Supabase validation failed: \(validation.failureDescription)."
                ]
            )
        }
        let keys = try KeyDerivation.deriveKeys(from: secret)
        let registration = try await DeviceDirectoryStore.register(
            ownerName: deviceName,
            keys: keys,
            repository: ClipboardRepository(client: connection.client)
        )

        try KeychainHelper.shared.batchUpdate { credentials in
            credentials.supabaseURL = url
            credentials.publishableKey = key
            credentials.clipboardSecret = secret
        }

        configurationTask?.cancel()
        SupabaseManager.shared.activate(connection)
        DeviceDirectoryStore.shared.configure(keys: keys)
        DeviceDirectoryStore.shared.adopt(registration)
        Preferences.shared.isConfigured = true
        channelSecretWarning = nil
        derivedKeys = keys
        isDeviceRegistered = true
        state = .configured
    }

    public func reset() throws {
        configurationTask?.cancel()
        configurationTask = nil
        try KeychainHelper.shared.batchUpdate { credentials in
            credentials.supabaseURL = nil
            credentials.publishableKey = nil
            credentials.clipboardSecret = nil
            credentials.cachedDerivedKeys = nil
        }
        
        Preferences.shared.isConfigured = false
        DeviceDirectoryStore.shared.resetConnection()
        SupabaseManager.shared.deactivate()
        self.derivedKeys = nil
        self.isDeviceRegistered = false
        self.channelSecretWarning = nil
        self.state = .unconfigured
    }

    public func createNewDeviceIdentityAfterFailure() throws {
        try DeviceIdentityStore.shared.createNewIdentityAfterFailure()
        isDeviceRegistered = false
        checkConfiguration()
    }

    public func retryDeviceIdentityAccess() throws {
        try DeviceIdentityStore.shared.retryKeychainAccess()
        checkConfiguration()
    }
}

private enum ChannelSecretPolicyError: LocalizedError {
    case rejected(String)

    var errorDescription: String? {
        switch self {
        case .rejected(let message): return message
        }
    }
}
