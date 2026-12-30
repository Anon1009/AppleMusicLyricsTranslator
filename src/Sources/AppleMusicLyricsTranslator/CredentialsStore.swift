import Foundation
import Darwin

/// Stores API credentials in an owner-only (`0600`) file under Application Support
/// to avoid repeated macOS Keychain password prompts on ad-hoc signed builds.
enum CredentialsStore {
    private static let ioLock = NSLock()

    private struct Payload: Codable {
        var keys: [String: String]?
        var apiKey: String?
        var appleMusicMediaUserToken: String?
    }

    private static var rootDir: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport.appendingPathComponent("AppleMusicLyricsTranslator", isDirectory: true)
    }

    private static var fileURL: URL {
        rootDir.appendingPathComponent("credentials.json")
    }

    private static func loadPayloadLocked(from url: URL) -> Payload {
        guard let data = try? Data(contentsOf: url),
              let payload = try? JSONDecoder().decode(Payload.self, from: data) else {
            return Payload(apiKey: nil, appleMusicMediaUserToken: nil)
        }
        return payload
    }

    /// Writes `data` atomically to `destination` with owner-only `0600` permissions from file creation,
    /// avoiding any transient world-readable window between `write(.atomic)` and `chmod`.
    private static func writeAtomicOwnerOnly(_ data: Data, to destination: URL) -> Bool {
        let dir = destination.deletingLastPathComponent()
        let fm = FileManager.default
        do {
            try fm.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        } catch {
            return false
        }

        let tmpURL = dir.appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = tmpURL.path.withCString { cPath in
            open(cPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
        }
        guard fd >= 0 else { return false }

        var writeOK = true
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var totalWritten = 0
            while totalWritten < rawBuf.count {
                let n = Darwin.write(fd, base.advanced(by: totalWritten), rawBuf.count - totalWritten)
                if n > 0 {
                    totalWritten += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    writeOK = false
                    break
                }
            }
        }
        if writeOK {
            _ = fchmod(fd, mode_t(0o600))
            _ = fsync(fd)
        }
        let closeOK = (Darwin.close(fd) == 0)
        guard writeOK && closeOK else {
            unlink(tmpURL.path)
            return false
        }

        let renamed = tmpURL.path.withCString { src in
            destination.path.withCString { dst in
                Darwin.rename(src, dst) == 0
            }
        }
        if !renamed {
            unlink(tmpURL.path)
            return false
        }
        return true
    }

    @discardableResult
    private static func savePayloadLocked(_ payload: Payload, to destination: URL) -> Bool {
        let fm = FileManager.default
        let cleanKey = payload.apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanMut = payload.appleMusicMediaUserToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = Payload(
            keys: payload.keys,
            apiKey: (cleanKey?.isEmpty == false) ? cleanKey : nil,
            appleMusicMediaUserToken: (cleanMut?.isEmpty == false) ? cleanMut : nil
        )
        if normalized.keys?.isEmpty != false && normalized.apiKey == nil && normalized.appleMusicMediaUserToken == nil {
            if fm.fileExists(atPath: destination.path) {
                try? fm.removeItem(at: destination)
            }
            return true
        }

        guard let data = try? JSONEncoder().encode(normalized) else {
            return false
        }
        return writeAtomicOwnerOnly(data, to: destination)
    }

    static func loadAPIKey(for service: String, fileURL customURL: URL? = nil) -> String? {
        ioLock.lock()
        defer { ioLock.unlock() }
        let target = customURL ?? fileURL
        let trimmed = loadPayloadLocked(from: target).keys?[service]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Migrates a legacy unscoped `apiKey` once into `keys[service]` when no scoped keys exist yet.
    /// Callers MUST only invoke this when the active endpoint matches an official default provider URL.
    @discardableResult
    static func migrateLegacyAPIKeyIfNeeded(to service: String, fileURL customURL: URL? = nil) -> String? {
        ioLock.lock()
        defer { ioLock.unlock() }
        let target = customURL ?? fileURL
        var payload = loadPayloadLocked(from: target)
        let existingScoped = payload.keys?[service]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !existingScoped.isEmpty {
            return existingScoped
        }
        let hasAnyScopedKey = (payload.keys ?? [:]).values.contains {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !hasAnyScopedKey else {
            return nil
        }
        let legacy = payload.apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !legacy.isEmpty else {
            return nil
        }
        payload.keys = [service: legacy]
        payload.apiKey = nil
        guard savePayloadLocked(payload, to: target) else {
            return nil
        }
        return legacy
    }

    @discardableResult
    static func saveAPIKey(_ value: String, for service: String, fileURL customURL: URL? = nil) -> Bool {
        ioLock.lock()
        defer { ioLock.unlock() }
        let target = customURL ?? fileURL
        var payload = loadPayloadLocked(from: target)
        var keys = payload.keys ?? [:]
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        keys[service] = trimmed.isEmpty ? nil : trimmed
        payload.keys = keys
        payload.apiKey = nil
        return savePayloadLocked(payload, to: target)
    }

    static func loadAppleMusicMediaUserToken(fileURL customURL: URL? = nil) -> String? {
        ioLock.lock()
        defer { ioLock.unlock() }
        let target = customURL ?? fileURL
        let trimmed = loadPayloadLocked(from: target).appleMusicMediaUserToken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    @discardableResult
    static func saveAppleMusicMediaUserToken(_ value: String, fileURL customURL: URL? = nil) -> Bool {
        ioLock.lock()
        defer { ioLock.unlock() }
        let target = customURL ?? fileURL
        var payload = loadPayloadLocked(from: target)
        payload.appleMusicMediaUserToken = value
        return savePayloadLocked(payload, to: target)
    }
}
