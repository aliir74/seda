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
    struct Operations: Sendable {
        let read: @Sendable (CFDictionary) -> (OSStatus, CFTypeRef?)
        let update: @Sendable (CFDictionary, CFDictionary) -> OSStatus
        let add: @Sendable (CFDictionary) -> OSStatus
        let delete: @Sendable (CFDictionary) -> OSStatus

        static let system = Operations(
            read: { query in
                var item: CFTypeRef?
                let status = SecItemCopyMatching(query, &item)
                return (status, item)
            },
            update: { SecItemUpdate($0, $1) },
            add: { SecItemAdd($0, nil) },
            delete: { SecItemDelete($0) })
    }

    public let service: String
    private let operations: Operations

    public init(service: String = "com.aliirani.seda") {
        self.init(service: service, operations: .system)
    }

    init(service: String, operations: Operations) {
        self.service = service
        self.operations = operations
    }

    private func query(for key: SecretKey) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key.accountName,
        ]
    }

    public func get(_ key: SecretKey) throws -> String? {
        var query = query(for: key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, item) = operations.read(query as CFDictionary)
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
        let data = Data(value.utf8)
        let query = query(for: key)
        let attributes: [String: Any] = [
            kSecValueData as String: data
        ]

        let updateStatus = operations.update(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            let addStatus = operations.add(addQuery as CFDictionary)
            guard addStatus == errSecSuccess else {
                throw KeychainError.unexpectedStatus(addStatus)
            }
        } else if updateStatus != errSecSuccess {
            throw KeychainError.unexpectedStatus(updateStatus)
        }
    }

    public func delete(_ key: SecretKey) throws {
        let status = operations.delete(query(for: key) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainError.unexpectedStatus(status)
        }
    }
}

public final class FileSecretStore: SecretStore, @unchecked Sendable {
    public let fileURL: URL
    private let lock = NSLock()
    private var cache: [String: String]?

    public init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            self.fileURL = appSupport.appendingPathComponent("Seda/secrets.json")
        }
    }

    public func get(_ key: SecretKey) throws -> String? {
        try lock.withLock {
            let map = try loadLocked()
            return map[key.accountName]
        }
    }

    public func set(_ value: String, for key: SecretKey) throws {
        try lock.withLock {
            var map = try loadLocked()
            map[key.accountName] = value
            try persistLocked(map)
        }
    }

    public func delete(_ key: SecretKey) throws {
        try lock.withLock {
            var map = try loadLocked()
            map.removeValue(forKey: key.accountName)
            try persistLocked(map)
        }
    }

    private func loadLocked() throws -> [String: String] {
        if let cache { return cache }
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            cache = [:]
            return [:]
        }
        let data = try Data(contentsOf: fileURL)
        let decoded = try JSONDecoder().decode([String: String].self, from: data)
        cache = decoded
        return decoded
    }

    private func persistLocked(_ map: [String: String]) throws {
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(map)
        try data.write(to: fileURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        cache = map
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
