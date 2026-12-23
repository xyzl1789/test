import CryptoKit
import Foundation

struct IshEnvironmentManifest: Codable, Equatable, Sendable {
    var version: String
    var archiveURL: String
    var sha256: String
    var softwareSource: String
    var installedAt: Date = Date()

    static func normalizedDigest(_ value: String) -> String? {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard text.count == 64, text.allSatisfy(\.isHexDigit) else { return nil }
        return text
    }
}

struct IshEnvironmentStatus: Equatable, Sendable {
    enum State: String, Sendable {
        case nativeUnavailable
        case notConfigured
        case downloading
        case rootfsNotImported
        case launchable
        case failed
        case reset
    }

    var state: State
    var version: String?
    var digest: String?
    var downloadedBytes: Int64 = 0
    var totalBytes: Int64?
    var message: String?

    var isLaunchable: Bool {
        state == .launchable
    }

    var userMessage: String {
        switch state {
        case .nativeUnavailable:
            return "iSH native runtime 尚未链接；当前 App 不能启动 guest。"
        case .notConfigured:
            return "请先配置 iSH 环境版本、下载地址和 SHA-256。"
        case .downloading:
            return "iSH rootfs 下载中。"
        case .rootfsNotImported:
            return "rootfs 归档已校验，但尚未导入 guest 数据目录。"
        case .launchable:
            return "iSH native runtime 和 rootfs 已就绪。"
        case .failed:
            return message ?? "iSH 环境不可用，请重试。"
        case .reset:
            return "iSH 环境已重置。"
        }
    }
}

enum IshEnvironmentError: LocalizedError {
    case notConfigured
    case invalidURL
    case invalidDigest
    case http(Int)
    case checksumMismatch(expected: String, actual: String)
    case cannotCreateDirectory

    var errorDescription: String? {
        switch self {
        case .notConfigured: "请先填写 iSH 环境版本、下载地址和 SHA-256。"
        case .invalidURL: "iSH 环境下载地址无效。"
        case .invalidDigest: "iSH 环境的 SHA-256 必须是 64 位十六进制值。"
        case let .http(status): "iSH 环境下载失败（HTTP \(status)）。"
        case let .checksumMismatch(expected, actual):
            "iSH 环境完整性校验失败。期望 \(expected)，实际 \(actual)。"
        case .cannotCreateDirectory: "无法创建 iSH 数据目录。"
        }
    }
}

/// iSH 环境的按需下载器。它只管理用户数据目录中的归档和小型 manifest，
/// 不执行归档，也不把未经验证的文件暴露给终端。
final class IshEnvironmentStore: @unchecked Sendable {
    typealias Progress = @Sendable (_ downloaded: Int64, _ total: Int64?) -> Void

    private let fileManager: FileManager
    private let root: URL
    private let manifestURL: URL
    private let downloadsURL: URL
    private let rootfsReadyMarker: URL

    init(dataFolder: DataFolder = .app, fileManager: FileManager = .default) {
        self.fileManager = fileManager
        root = dataFolder.ish
        manifestURL = dataFolder.ishManifest
        downloadsURL = dataFolder.ishDownloads
        rootfsReadyMarker = dataFolder.ishRootfsReadyMarker
    }

    func status() -> IshEnvironmentStatus {
        guard IshRuntimeNativeArtifactLinked() else {
            return IshEnvironmentStatus(
                state: .nativeUnavailable,
                message: "native artifact revision: \(String(cString: IshRuntimeNativeArtifactRevision()))"
            )
        }
        guard let data = try? Data(contentsOf: manifestURL),
              let manifest = try? JSONDecoder().decode(IshEnvironmentManifest.self, from: data)
        else { return IshEnvironmentStatus(state: .notConfigured) }
        guard let archive = archiveURL(for: manifest),
              fileManager.fileExists(atPath: archive.path)
        else {
            return IshEnvironmentStatus(
                state: .failed,
                version: manifest.version,
                digest: manifest.sha256,
                message: "已保存环境记录，但 rootfs 归档文件不存在，请重试下载。"
            )
        }
        guard fileManager.fileExists(atPath: rootfsReadyMarker.path) else {
            return IshEnvironmentStatus(
                state: .rootfsNotImported,
                version: manifest.version,
                digest: manifest.sha256,
                message: "rootfs 归档已校验，但尚未导入 guest 数据目录。"
            )
        }
        return IshEnvironmentStatus(state: .launchable, version: manifest.version, digest: manifest.sha256)
    }

    func install(_ manifest: IshEnvironmentManifest, progress: Progress? = nil) async throws -> IshEnvironmentManifest {
        guard let expected = IshEnvironmentManifest.normalizedDigest(manifest.sha256) else {
            throw IshEnvironmentError.invalidDigest
        }
        guard let url = URL(string: manifest.archiveURL), ["https", "http"].contains(url.scheme?.lowercased()) else {
            throw IshEnvironmentError.invalidURL
        }
        try makeDirectories()
        let temporary = downloadsURL.appendingPathComponent(".download-\(UUID().uuidString)")
        defer { try? fileManager.removeItem(at: temporary) }
        fileManager.createFile(atPath: temporary.path, contents: nil)

        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60 * 30)
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw IshEnvironmentError.invalidURL }
        guard (200 ... 299).contains(http.statusCode) else { throw IshEnvironmentError.http(http.statusCode) }
        let total = response.expectedContentLength >= 0 ? response.expectedContentLength : nil
        let handle = try FileHandle(forWritingTo: temporary)
        var hasher = SHA256()
        var downloaded: Int64 = 0
        do {
            for try await byte in bytes {
                let data = Data([byte])
                try handle.write(contentsOf: data)
                hasher.update(data: data)
                downloaded += 1
                if downloaded.isMultiple(of: 256 * 1024) { progress?(downloaded, total) }
            }
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        progress?(downloaded, total)
        let actual = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard actual == expected else {
            throw IshEnvironmentError.checksumMismatch(expected: expected, actual: actual)
        }

        let final = downloadsURL.appendingPathComponent(archiveName(for: manifest))
        try? fileManager.removeItem(at: final)
        try fileManager.moveItem(at: temporary, to: final)
        var saved = manifest
        saved.sha256 = expected
        saved.installedAt = Date()
        let data = try JSONEncoder().encode(saved)
        try data.write(to: manifestURL, options: .atomic)
        return saved
    }

    func reset() throws {
        guard root.path.hasSuffix("/ish") else { throw IshEnvironmentError.cannotCreateDirectory }
        if fileManager.fileExists(atPath: root.path) { try fileManager.removeItem(at: root) }
    }

    private func makeDirectories() throws {
        do {
            try fileManager.createDirectory(at: downloadsURL, withIntermediateDirectories: true)
        } catch {
            throw IshEnvironmentError.cannotCreateDirectory
        }
    }

    private func archiveURL(for manifest: IshEnvironmentManifest) -> URL? {
        let url = downloadsURL.appendingPathComponent(archiveName(for: manifest))
        return fileManager.fileExists(atPath: url.path) ? url : nil
    }

    private func archiveName(for manifest: IshEnvironmentManifest) -> String {
        let version = manifest.version.replacingOccurrences(of: "/", with: "_")
        return "alpine-\(version)-\(manifest.sha256.prefix(12)).archive"
    }
}
