import Foundation

/// Stores API credentials in an owner-only (`0600`) file under Application Support
/// to avoid repeated macOS Keychain password prompts on ad-hoc signed builds.
enum CredentialsStore {
    private struct Payload: Codable {
        var apiKey: String
    }

    private static var rootDir: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport.appendingPathComponent("AppleMusicLyricsTranslator", isDirectory: true)
    }

    private static var fileURL: URL {
        rootDir.appendingPathComponent("credentials.json")
    }

    static func loadAPIKey() -> String? {
        guard let data = try? Data(contentsOf: fileURL),
              let payload = try? JSONDecoder().decode(Payload.self, from: data) else {
            return nil
        }
        let trimmed = payload.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    @discardableResult
    static func saveAPIKey(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let fm = FileManager.default
        if trimmed.isEmpty {
            try? fm.removeItem(at: fileURL)
            return true
        }

        do {
            try fm.createDirectory(
                at: rootDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            let data = try JSONEncoder().encode(Payload(apiKey: trimmed))
            try data.write(to: fileURL, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            return true
        } catch {
            return false
        }
    }
}
