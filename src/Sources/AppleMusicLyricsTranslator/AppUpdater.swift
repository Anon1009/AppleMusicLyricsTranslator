import Foundation
import AppKit
import CFNetwork
import CryptoKit
import Combine

struct UpdateManifest: Decodable, Sendable {
    let version: String
    let tag: String?
    let notes: String?
    let macos: PlatformSection?

    struct PlatformSection: Decodable, Sendable {
        let targetSha256: String?
        let iconSha256: String?
        let fullAsset: String
        let fullSha256: String?
        let fullSize: Int64?
        let deltas: [DeltaEntry]?
    }

    struct DeltaEntry: Decodable, Sendable {
        let fromVersion: String?
        let fromSha256: String
        let reuseIcon: Bool?
        let asset: String
        let sha256: String?
        let size: Int64?
        let format: String
    }
}

struct UpdatePlan: Equatable, Sendable {
    let remoteVersion: String
    let remoteTag: String
    let isDelta: Bool
    let deltaFormat: String
    let deltaAsset: String
    let deltaSha256: String
    let deltaSize: Int64
    let fullAsset: String
    let fullSha256: String
    let fullSize: Int64
    let targetSha256: String
    let fromSha256: String
    let reuseIcon: Bool

    static func components(_ version: String) -> [Int]? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        let numbers = parts.compactMap { Int($0) }
        guard (1...3).contains(parts.count), numbers.count == parts.count,
              parts.allSatisfy({ $0.allSatisfy { $0.isASCII && $0.isNumber } }),
              numbers.allSatisfy({ $0 >= 0 }) else { return nil }
        return numbers + Array(repeating: 0, count: 3 - numbers.count)
    }

    static func make(mac: UpdateManifest.PlatformSection, version: String, tag: String?,
                     localVersion: String, binaryHash: String, iconHash: String) -> UpdatePlan? {
        guard let local = components(localVersion), let remote = components(version),
              local.lexicographicallyPrecedes(remote) else { return nil }
        let target = (mac.targetSha256 ?? "").lowercased()
        if (!target.isEmpty && binaryHash == target) || (!version.isEmpty && version == localVersion) {
            return nil
        }

        // Legacy binary-only patches lack the exact signed plist and resource seal.
        let icon = (mac.iconSha256 ?? "").lowercased()
        let delta = mac.deltas?.first { entry in
            !binaryHash.isEmpty && entry.fromSha256.lowercased() == binaryHash &&
            (entry.format == "bundle-v1+bsdiff40" || entry.format == "bundle-v1+gzdelta-v1") &&
            (entry.reuseIcon != true || (!icon.isEmpty && iconHash == icon))
        }
        return UpdatePlan(
            remoteVersion: version, remoteTag: tag ?? "v\(version)",
            isDelta: delta != nil, deltaFormat: delta?.format ?? "", deltaAsset: delta?.asset ?? "",
            deltaSha256: (delta?.sha256 ?? "").lowercased(), deltaSize: delta?.size ?? 0,
            fullAsset: mac.fullAsset, fullSha256: (mac.fullSha256 ?? "").lowercased(),
            fullSize: mac.fullSize ?? 0, targetSha256: target, fromSha256: binaryHash,
            reuseIcon: delta?.reuseIcon == true
        )
    }

    var summaryBadge: String {
        if isDelta && deltaSize > 0 {
            return "增量包 \(Self.formatBytes(deltaSize))"
        }
        return fullSize > 0 ? "完整包 \(Self.formatBytes(fullSize))" : "完整包"
    }

    static func formatBytes(_ bytes: Int64) -> String {
        if bytes >= 1_048_576 {
            return String(format: "%.2f MB", Double(bytes) / 1_048_576.0)
        } else if bytes >= 1024 {
            return String(format: "%.1f KB", Double(bytes) / 1024.0)
        }
        return "\(bytes) B"
    }
}

@MainActor
final class AppUpdater: ObservableObject {
    enum State: Equatable {
        case idle
        case checking
        case upToDate(String)
        case available(UpdatePlan)
        case working(String)
        case error(String)
    }

    static let repoSlug = "Anon1009/AppleMusicLyricsTranslator"

    @Published var state: State = .idle

    var currentVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.4.3"
    }

    var isBusy: Bool {
        switch state {
        case .checking, .working:
            return true
        default:
            return false
        }
    }

    private static func makeSession(requestTimeout: TimeInterval, resourceTimeout: TimeInterval, useExplicitHTTPProxy: Bool = true) -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.httpCookieStorage = nil
        cfg.httpShouldSetCookies = false
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.waitsForConnectivity = false
        cfg.timeoutIntervalForRequest = requestTimeout
        cfg.timeoutIntervalForResource = resourceTimeout
        if useExplicitHTTPProxy,
           let sysProxy = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [AnyHashable: Any] {
            var proxyDict: [AnyHashable: Any] = [:]
            if (sysProxy[kCFNetworkProxiesHTTPSEnable] as? Int) == 1,
               let host = sysProxy[kCFNetworkProxiesHTTPSProxy] as? String, !host.isEmpty,
               let port = sysProxy[kCFNetworkProxiesHTTPSPort] as? Int, port > 0 {
                proxyDict[kCFNetworkProxiesHTTPSEnable] = 1
                proxyDict[kCFNetworkProxiesHTTPSProxy] = host
                proxyDict[kCFNetworkProxiesHTTPSPort] = port
            }
            if (sysProxy[kCFNetworkProxiesHTTPEnable] as? Int) == 1,
               let host = sysProxy[kCFNetworkProxiesHTTPProxy] as? String, !host.isEmpty,
               let port = sysProxy[kCFNetworkProxiesHTTPPort] as? Int, port > 0 {
                proxyDict[kCFNetworkProxiesHTTPEnable] = 1
                proxyDict[kCFNetworkProxiesHTTPProxy] = host
                proxyDict[kCFNetworkProxiesHTTPPort] = port
            }
            if !proxyDict.isEmpty {
                if let exceptions = sysProxy[kCFNetworkProxiesExceptionsList] {
                    proxyDict[kCFNetworkProxiesExceptionsList] = exceptions
                }
                cfg.connectionProxyDictionary = proxyDict
            }
        }
        return URLSession(configuration: cfg)
    }

    private static func makeRequest(_ url: URL, timeout: TimeInterval) -> URLRequest {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.assumesHTTP3Capable = false
        req.setValue("AppleMusicLyricsTranslator/\(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.4.3")", forHTTPHeaderField: "User-Agent")
        return req
    }

    private static func formatNetworkError(_ error: Error) -> String {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut:
                return "检查更新超时，请确认网络或代理可访问 GitHub"
            case .notConnectedToInternet, .networkConnectionLost:
                return "网络连接中断，请检查网络后重试"
            case .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed:
                return "无法连接 GitHub，请检查网络或代理设置"
            default:
                break
            }
        }
        return error.localizedDescription
    }

    func checkForUpdates() {
        guard !isBusy else { return }
        state = .checking
        let localVer = currentVersion
        let appURL = Bundle.main.bundleURL

        Task {
            do {
                let manifestURL = URL(string: "https://github.com/\(Self.repoSlug)/releases/latest/download/update-manifest.json")!
                let (data, resp) = try await fetchDataWithFallback(url: manifestURL, timeout: 10)
                if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
                    if http.statusCode == 404 {
                        self.state = .error("未找到更新清单，无法确认最新版本")
                        return
                    }
                    throw NSError(domain: "AppUpdater", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "检查更新失败 (HTTP \(http.statusCode))"])
                }
                let manifest = try JSONDecoder().decode(UpdateManifest.self, from: data)
                guard UpdatePlan.components(manifest.version) != nil, UpdatePlan.components(localVer) != nil else {
                    self.state = .error("无法识别更新版本号")
                    return
                }
                guard let mac = manifest.macos else {
                    self.state = .error("更新清单缺少 macOS 配置")
                    return
                }
                let binURL = appURL.appendingPathComponent("Contents/MacOS/AppleMusicLyricsTranslator")
                let iconURL = appURL.appendingPathComponent("Contents/Resources/AppIcon.icns")
                let localBinSha = (try? await Task.detached(priority: .utility) { try Self.sha256Hex(of: binURL) }.value) ?? ""
                let localIconSha = (try? await Task.detached(priority: .utility) { try Self.sha256Hex(of: iconURL) }.value) ?? ""

                if let plan = UpdatePlan.make(mac: mac, version: manifest.version, tag: manifest.tag,
                                              localVersion: localVer, binaryHash: localBinSha, iconHash: localIconSha) {
                    self.state = .available(plan)
                } else {
                    self.state = .upToDate(localVer)
                }
            } catch {
                self.state = .error(Self.formatNetworkError(error))
            }
        }
    }

    private func fetchDataWithFallback(url: URL, timeout: TimeInterval) async throws -> (Data, URLResponse) {
        let primarySession = Self.makeSession(requestTimeout: timeout, resourceTimeout: timeout + 4, useExplicitHTTPProxy: true)
        defer { primarySession.finishTasksAndInvalidate() }
        do {
            return try await primarySession.data(for: Self.makeRequest(url, timeout: timeout))
        } catch {
            // Retry once with default CFNetwork proxy routing (e.g. if proxy settings just switched or SOCKS/PAC is active)
            if error is URLError {
                let fallbackSession = Self.makeSession(requestTimeout: timeout, resourceTimeout: timeout + 4, useExplicitHTTPProxy: false)
                defer { fallbackSession.finishTasksAndInvalidate() }
                return try await fallbackSession.data(for: Self.makeRequest(url, timeout: timeout))
            }
            throw error
        }
    }

    func installAvailableUpdate() {
        guard case .available(let plan) = state else { return }
        let appURL = Bundle.main.bundleURL
        guard appURL.pathExtension == "app" else {
            state = .error("当前非 .app 打包运行，请使用命令行脚本更新")
            return
        }

        state = .working(plan.isDelta ? "正在下载\(plan.summaryBadge)…" : "正在下载完整包…")

        Task {
            let tmpDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("amlt-updater-\(UUID().uuidString)", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
                let stagedApp = tmpDir.appendingPathComponent("AppleMusicLyricsTranslator.app", isDirectory: true)
                let releaseBase = "https://github.com/\(Self.repoSlug)/releases/download/\(plan.remoteTag)"

                var deltaSucceeded = false
                if plan.isDelta && !plan.deltaAsset.isEmpty {
                    do {
                        let patchURL = tmpDir.appendingPathComponent("delta.zip")
                        try await downloadFile(from: URL(string: "\(releaseBase)/\(plan.deltaAsset)")!, to: patchURL)
                        self.state = .working("正在校验并应用增量补丁…")
                        let ok = try await Task.detached(priority: .userInitiated) {
                            try Self.stageDeltaApp(
                                currentApp: appURL,
                                patchURL: patchURL,
                                stagedApp: stagedApp,
                                tmpDir: tmpDir,
                                plan: plan
                            )
                        }.value
                        deltaSucceeded = ok
                    } catch {
                        try? FileManager.default.removeItem(at: stagedApp)
                        deltaSucceeded = false
                    }
                }

                if !deltaSucceeded {
                    self.state = .working("正在下载完整包 (\(UpdatePlan.formatBytes(plan.fullSize)))…")
                    let zipURL = tmpDir.appendingPathComponent("full.zip")
                    try await downloadFile(from: URL(string: "\(releaseBase)/\(plan.fullAsset)")!, to: zipURL)
                    self.state = .working("正在解压并校验完整包…")
                    try await Task.detached(priority: .userInitiated) {
                        try Self.stageFullApp(zipURL: zipURL, stagedApp: stagedApp, tmpDir: tmpDir, plan: plan)
                    }.value
                }

                self.state = .working("校验通过，正在替换并重启…")
                try Self.launchAtomicSwapAndRelaunch(stagedApp: stagedApp, targetApp: appURL, cleanupDir: tmpDir)
                NSApplication.shared.terminate(nil)
            } catch {
                try? FileManager.default.removeItem(at: tmpDir)
                self.state = .error("更新失败：\(Self.formatNetworkError(error))")
            }
        }
    }

    private func downloadFile(from url: URL, to dest: URL) async throws {
        let dlResult: (URL, URLResponse)
        let primarySession = Self.makeSession(requestTimeout: 20, resourceTimeout: 300, useExplicitHTTPProxy: true)
        defer { primarySession.finishTasksAndInvalidate() }
        do {
            dlResult = try await primarySession.download(for: Self.makeRequest(url, timeout: 20))
        } catch {
            if error is URLError {
                let fallbackSession = Self.makeSession(requestTimeout: 20, resourceTimeout: 300, useExplicitHTTPProxy: false)
                defer { fallbackSession.finishTasksAndInvalidate() }
                dlResult = try await fallbackSession.download(for: Self.makeRequest(url, timeout: 20))
            } else {
                throw error
            }
        }
        let (tempURL, resp) = dlResult
        if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
            throw NSError(domain: "AppUpdater", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "下载失败 (HTTP \(http.statusCode))"])
        }
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: tempURL, to: dest)
    }

    nonisolated private static func sha256Hex(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1_048_576) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    @discardableResult
    nonisolated private static func runProcess(_ executable: String, _ args: [String]) throws -> Int32 {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = args
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        proc.waitUntilExit()
        return proc.terminationStatus
    }

    nonisolated private static func verifyStagedApp(_ app: URL, targetSha256: String) throws {
        let bin = app.appendingPathComponent("Contents/MacOS/AppleMusicLyricsTranslator")
        guard FileManager.default.isExecutableFile(atPath: bin.path),
              try sha256Hex(of: bin) == targetSha256 else {
            throw NSError(domain: "AppUpdater", code: 5, userInfo: [NSLocalizedDescriptionKey: "应用可执行文件 SHA-256 校验失败"])
        }
        guard try runProcess("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path]) == 0 else {
            throw NSError(domain: "AppUpdater", code: 6, userInfo: [NSLocalizedDescriptionKey: "应用签名校验失败"])
        }
    }

    nonisolated static func stageDeltaApp(
        currentApp: URL,
        patchURL: URL,
        stagedApp: URL,
        tmpDir: URL,
        plan: UpdatePlan
    ) throws -> Bool {
        let oldBin = currentApp.appendingPathComponent("Contents/MacOS/AppleMusicLyricsTranslator")
        guard try sha256Hex(of: patchURL) == plan.deltaSha256,
              try sha256Hex(of: oldBin) == plan.fromSha256 else { return false }

        // Assemble from a clean directory so removed resources cannot survive an upgrade.
        let fm = FileManager.default
        let unpack = tmpDir.appendingPathComponent("delta", isDirectory: true)
        try fm.createDirectory(at: unpack, withIntermediateDirectories: false)
        guard try runProcess("/usr/bin/ditto", ["-x", "-k", patchURL.path, unpack.path]) == 0 else { return false }
        let patch = unpack.appendingPathComponent("binary.patch")
        let app = unpack.appendingPathComponent("AppleMusicLyricsTranslator.app", isDirectory: true)
        let bin = app.appendingPathComponent("Contents/MacOS/AppleMusicLyricsTranslator")
        try fm.createDirectory(at: bin.deletingLastPathComponent(), withIntermediateDirectories: true)
        if plan.reuseIcon {
            let path = "Contents/Resources/AppIcon.icns"
            let icon = app.appendingPathComponent(path)
            try fm.createDirectory(at: icon.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: currentApp.appendingPathComponent(path), to: icon)
        }
        switch plan.deltaFormat {
        case "bundle-v1+bsdiff40":
            guard try runProcess("/usr/bin/bspatch", [oldBin.path, bin.path, patch.path]) == 0 else { return false }
        case "bundle-v1+gzdelta-v1":
            try applyGzDelta(oldBin: oldBin, deltaURL: patch, outBin: bin)
        default:
            return false
        }
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.path)
        try verifyStagedApp(app, targetSha256: plan.targetSha256)
        try fm.moveItem(at: app, to: stagedApp)
        return true
    }

    nonisolated static func stageFullApp(
        zipURL: URL,
        stagedApp: URL,
        tmpDir: URL,
        plan: UpdatePlan
    ) throws {
        guard try sha256Hex(of: zipURL) == plan.fullSha256 else {
            throw NSError(domain: "AppUpdater", code: 2, userInfo: [NSLocalizedDescriptionKey: "完整包 SHA-256 校验失败"])
        }
        let unpackDir = tmpDir.appendingPathComponent("unpack", isDirectory: true)
        try FileManager.default.createDirectory(at: unpackDir, withIntermediateDirectories: true)
        let st = try runProcess("/usr/bin/ditto", ["-x", "-k", zipURL.path, unpackDir.path])
        guard st == 0 else {
            throw NSError(domain: "AppUpdater", code: 3, userInfo: [NSLocalizedDescriptionKey: "解压完整包失败"])
        }
        let extracted = unpackDir.appendingPathComponent("AppleMusicLyricsTranslator.app", isDirectory: true)
        guard FileManager.default.fileExists(atPath: extracted.path) else {
            throw NSError(domain: "AppUpdater", code: 4, userInfo: [NSLocalizedDescriptionKey: "压缩包缺少 .app 目录"])
        }
        try verifyStagedApp(extracted, targetSha256: plan.targetSha256)
        try FileManager.default.moveItem(at: extracted, to: stagedApp)
    }

    nonisolated private static func applyGzDelta(oldBin: URL, deltaURL: URL, outBin: URL) throws {
        // Decompress standard gzip stream via /usr/bin/gzip -dc into memory-bounded pipe
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        proc.arguments = ["-dc", deltaURL.path]
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = Pipe()
        try proc.run()

        let reader = outPipe.fileHandleForReading
        let oldHandle = try FileHandle(forReadingFrom: oldBin)
        defer { try? oldHandle.close() }

        FileManager.default.createFile(atPath: outBin.path, contents: nil)
        let outHandle = try FileHandle(forWritingTo: outBin)
        defer { try? outHandle.close() }

        func readExact(_ count: Int) throws -> Data {
            var buf = Data()
            buf.reserveCapacity(count)
            while buf.count < count {
                let chunk = try reader.read(upToCount: count - buf.count) ?? Data()
                if chunk.isEmpty {
                    throw NSError(domain: "AppUpdater", code: 10, userInfo: [NSLocalizedDescriptionKey: "增量流提前结束"])
                }
                buf.append(chunk)
            }
            return buf
        }

        let header = try readExact(16)
        guard header.prefix(8) == Data("GZDLTA01".utf8) else {
            throw NSError(domain: "AppUpdater", code: 11, userInfo: [NSLocalizedDescriptionKey: "无效的 gzdelta 文件头"])
        }
        let expectedSize = header.subdata(in: 8..<16).withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
        var written: UInt64 = 0

        while true {
            let opByte = try readExact(1)[0]
            if opByte == 0 {
                break
            } else if opByte == 1 {
                let meta = try readExact(12)
                let oldOff = meta.subdata(in: 0..<8).withUnsafeBytes { $0.loadUnaligned(as: UInt64.self) }
                let length = meta.subdata(in: 8..<12).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
                try oldHandle.seek(toOffset: oldOff)
                var rem = Int(length)
                while rem > 0 {
                    let chunk = try oldHandle.read(upToCount: min(rem, 1_048_576)) ?? Data()
                    if chunk.isEmpty {
                        throw NSError(domain: "AppUpdater", code: 12, userInfo: [NSLocalizedDescriptionKey: "COPY 越界"])
                    }
                    try outHandle.write(contentsOf: chunk)
                    written += UInt64(chunk.count)
                    rem -= chunk.count
                }
            } else if opByte == 2 {
                let meta = try readExact(4)
                let length = meta.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
                var rem = Int(length)
                while rem > 0 {
                    let chunk = try readExact(min(rem, 1_048_576))
                    try outHandle.write(contentsOf: chunk)
                    written += UInt64(chunk.count)
                    rem -= chunk.count
                }
            } else {
                throw NSError(domain: "AppUpdater", code: 13, userInfo: [NSLocalizedDescriptionKey: "未知增量指令: \(opByte)"])
            }
        }

        proc.waitUntilExit()
        guard proc.terminationStatus == 0, written == expectedSize else {
            throw NSError(domain: "AppUpdater", code: 14, userInfo: [NSLocalizedDescriptionKey: "增量还原长度校验失败"])
        }
    }

    nonisolated private static func launchAtomicSwapAndRelaunch(stagedApp: URL, targetApp: URL, cleanupDir: URL) throws {
        let pid = ProcessInfo.processInfo.processIdentifier
        let script = """
        PID="$1"
        STAGED="$2"
        TARGET="$3"
        CLEANUP="$4"
        for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
          kill -0 "$PID" 2>/dev/null || break
          sleep 0.2
        done
        PARENT="$(dirname "$TARGET")"
        BAK="$PARENT/.AppleMusicLyricsTranslator.app.bak.$$"
        rm -rf "$BAK"
        if mv "$TARGET" "$BAK"; then
          if mv "$STAGED" "$TARGET"; then
            touch "$TARGET"
            if open "$TARGET"; then
              rm -rf "$BAK"
            else
              mv "$TARGET" "$STAGED" && mv "$BAK" "$TARGET" && open "$TARGET"
            fi
            rm -rf "$CLEANUP"
            exit 0
          else
            mv "$BAK" "$TARGET" || true
          fi
        fi
        rm -rf "$CLEANUP"
        open "$TARGET"
        """
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", script, "amlt-swap", "\(pid)", stagedApp.path, targetApp.path, cleanupDir.path]
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
    }
}
