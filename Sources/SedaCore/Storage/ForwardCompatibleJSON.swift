import Foundation

/// Keeps a JSON file's top-level keys that this build does not know when it rewrites the file.
///
/// `Codable` drops unknown keys on decode, so an older Seda build (a stale dev checkout, a
/// rolled-back release) that loads and re-saves `config.json` or a meeting file silently deletes
/// every setting added after it was built. On 2026-12-10 a Dec 8 debug build did exactly that
/// and wiped `meetingAutomation`. Every writer of a shared JSON file goes through here.
public enum ForwardCompatibleJSON {
    /// Returns `encoded`, plus each top-level key of the file at `url` that is not in `knownKeys`.
    /// A known key missing from `encoded` (a nil optional) stays missing, so clearing a setting
    /// still clears it. With nothing to carry over, `encoded` is returned byte for byte.
    public static func preservingUnknownKeys(
        encoded: Data,
        existingFileAt url: URL,
        knownKeys: Set<String>,
        validateExisting: (Data) throws -> Void = { _ in }
    ) throws -> Data {
        // Only a missing file is a first save. Never overwrite data we could not read or parse.
        let existingData: Data
        do {
            existingData = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return encoded
        }
        // A known key may have a value only a newer build understands.
        // Validate the same bytes we merge, even when the caller has a cached record.
        let existing: [String: Any]
        do {
            existing = try object(existingData)
            try validateExisting(existingData)
        } catch {
            throw CocoaError(
                .fileReadCorruptFile,
                userInfo: [
                    NSFilePathErrorKey: url.path, NSUnderlyingErrorKey: error,
                ])
        }
        let unknown = existing.filter { !knownKeys.contains($0.key) }
        guard !unknown.isEmpty else { return encoded }
        var merged = try object(encoded)

        for (key, value) in unknown where merged[key] == nil {
            merged[key] = value
        }
        return try JSONSerialization.data(withJSONObject: merged, options: [.prettyPrinted, .sortedKeys])
    }

    private static func object(_ data: Data) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return object
    }
}
