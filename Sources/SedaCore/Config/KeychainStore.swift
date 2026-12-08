import Foundation
import Security

public enum SecretKey: Sendable, Hashable {
    case elevenLabsAPIKey
    case llmAPIKey(LLMProviderKind)
    case googleClientSecret
    case googleRefreshToken(accountEmail: String)

    public var accountName: String {
        switch self {
        case .elevenLabsAPIKey:
            return "elevenlabs_api_key"
        case .llmAPIKey(let kind):
            return "llm_api_key_\(kind.rawValue)"
        case .googleClientSecret:
            return "google_oauth_client_secret"
        case .googleRefreshToken(let email):
            return "google_refresh_token_\(email.lowercased())"
        }
    }
}

public protocol SecretStore: Sendable {
    func get(_ key: SecretKey) throws -> String?
    func set(_ value: String, for key: SecretKey) throws
    func delete(_ key: SecretKey) throws
}

public enum KeychainError: Error, LocalizedError, Equatable {
    case unexpectedStatus(OSStatus)
    case invalidData

    public var errorDescription: String? {
        switch self {
        case .unexpectedStatus(let status):
            return "Keychain operation failed with status \(status)"
        case .invalidData:
            return "Keychain returned non-UTF8 data"
        }
    }
}

public struct KeychainStore: SecretStore {
    public let service: String

    public init(service: String = "com.aliirani.seda") {
        self.service = service
    }

    public func get(_ key: SecretKey) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key.accountName,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw KeychainError.unexpectedStatus(status)
        }
        guard let data = item as? Data, let string = String(data: data, encoding: .utf8) else {
            throw KeychainError.invalidData
        }
        return string
    }

    public func set(_ value: String, for key: SecretKey) throws {
        guard let data = value.data(using: .utf8) else {
            throw KeychainError.invalidData
        }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key.accountName
        ]

        let attributes: [String: Any] = [
            kSecValueData as String: data
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw KeychainError.unexpectedStatus(addStatus)
            }
        } else if updateStatus != errSecSuccess {
            throw KeychainError.unexpectedStatus(updateStatus)
        }
    }

    public func delete(_ key: SecretKey) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key.accountName
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.unexpectedStatus(status)
        }
    }
}

public final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]

    public init(initial: [SecretKey: String] = [:]) {
        for (k, v) in initial {
            values[k.accountName] = v
        }
    }

    public func get(_ key: SecretKey) throws -> String? {
        lock.withLock { values[key.accountName] }
    }

    public func set(_ value: String, for key: SecretKey) throws {
        lock.withLock { values[key.accountName] = value }
    }

    public func delete(_ key: SecretKey) throws {
        lock.withLock { _ = values.removeValue(forKey: key.accountName) }
    }
}
