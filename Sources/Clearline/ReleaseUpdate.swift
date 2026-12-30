import Foundation
import CryptoKit
import Darwin

enum UpdateError: String, LocalizedError {
    case busy = "连接状态正在变化，请稍后再试。"
    case relaunch = "无法启动更新助手，已停止安装。请重新打开应用后再试。"
    case restore = "原网络尚未恢复，已停止安装。请关闭此窗口并检查「去美国」的连接状态。"
    case localInvalid = "请选择包含「去美国」和配套网络组件的完整安装包。"
    case notNewer = "所选安装包的版本不高于当前版本。"
    case badVersion = "无法读取「去美国」的当前版本。"
    case unavailable = "无法获取正式版信息，请稍后重试或查看发布页。"
    case limited = "GitHub 暂时限制了访问频率，请稍后重试。"
    case invalid = "发布信息缺少匹配的完整安装包或校验值，请查看发布页。"
    case download = "下载未完成，请检查网络后重试。"
    case mismatch = "安装包校验失败，已停止更新。请重新下载。"
    case authorization = "未完成管理员授权或更新准备，已停止更新。"
    case installer = "无法完成更新，请稍后重试。"
    var errorDescription: String? { rawValue }
}

struct ReleaseUpdate: Equatable, Sendable {
    static let latest = URL(string: "https://api.github.com/repos/wenh09/clearline/releases/latest")!
    static let releases = URL(string: "https://github.com/wenh09/clearline/releases")!
    let build: Int
    let tag: String
    let size: Int64
    let sha256: String
    var filename: String { "去美国-第\(build)版.pkg" }
    // Keep the remote asset path compatible with previously shipped updaters.
    private static func assetName(_ build: Int) -> String { "Clearline-macOS-build\(build).pkg" }
    var page: URL { Self.releases.appendingPathComponent("tag/\(tag)") }
    var url: URL { Self.releases.appendingPathComponent("download/\(tag)/\(Self.assetName(build))") }

    private struct Release: Decodable {
        struct Asset: Decodable {
            let name, browser_download_url: String
            let size: Int64
            let digest: String?
        }
        let tag_name: String
        let draft, prerelease: Bool
        let assets: [Asset]
    }

    static func parse(_ data: Data, current: Int) throws -> Self? {
        guard current > 0 else { throw UpdateError.badVersion }
        guard let r = try? JSONDecoder().decode(Release.self, from: data),
              !r.draft, !r.prerelease,
              r.tag_name.range(of: #"^v[0-9]+\.[0-9]+\.[0-9]+-build[1-9][0-9]*\z"#,
                               options: .regularExpression) != nil,
              let build = Int(r.tag_name.components(separatedBy: "-build").last ?? "") else {
            throw UpdateError.invalid
        }
        guard build > current else { return nil }
        let assets = r.assets.filter { $0.name == Self.assetName(build) }
        guard assets.count == 1, let asset = assets.first, (1...268_435_456).contains(asset.size),
              let digest = asset.digest,
              digest.range(of: #"^sha256:[a-f0-9]{64}\z"#, options: .regularExpression) != nil else {
            throw UpdateError.invalid
        }
        let update = Self(build: build, tag: r.tag_name, size: asset.size, sha256: String(digest.dropFirst(7)))
        guard asset.browser_download_url == update.url.absoluteString else { throw UpdateError.invalid }
        return update
    }

    func verify(_ file: URL) throws {
        // Check the opened file itself. URL resource values may refer to an older cached download.
        let fd = Darwin.open(file.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw UpdateError.mismatch }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size == size
        else { throw UpdateError.mismatch }
        var hash = SHA256()
        while let block = try handle.read(upToCount: 256 * 1024), !block.isEmpty {
            try Task.checkCancellation()
            hash.update(data: block)
        }
        guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == sha256
        else { throw UpdateError.mismatch }
    }
}

// Use only the public, unauthenticated release API. Never send server settings or account data.
private final class ReleaseRedirects: NSObject, URLSessionTaskDelegate {
    static func permitted(_ url: URL) -> Bool {
        url.scheme == "https" && url.user == nil && url.password == nil && url.port == nil &&
        ["github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"].contains(url.host)
    }
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        let allow = task.originalRequest?.url?.host == "github.com" && request.url.map(Self.permitted) == true
        completionHandler(allow ? request : nil)
    }
}

struct ReleaseClient {
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 25
        config.timeoutIntervalForResource = 300
        config.httpAdditionalHeaders = ["User-Agent": "Clearline-macOS"]
        return URLSession(configuration: config, delegate: ReleaseRedirects(), delegateQueue: nil)
    }()

    static func check(current: Int) async throws -> ReleaseUpdate? {
        var request = URLRequest(url: ReleaseUpdate.latest)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode
        if code == 403 || code == 429 { throw UpdateError.limited }
        guard code == 200, response.url == ReleaseUpdate.latest else { throw UpdateError.unavailable }
        return try ReleaseUpdate.parse(data, current: current)
    }

    static func download(_ update: ReleaseUpdate, cache: URL? = nil) async throws -> URL {
        let fm = FileManager.default
        let folder = try cache ?? fm.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("org.clearline.client/Updates", isDirectory: true)
        let target = folder.appendingPathComponent(update.filename)
        if (try? update.verify(target)) != nil { return target }
        try Task.checkCancellation()
        let (file, response) = try await session.download(from: update.url)
        defer { try? FileManager.default.removeItem(at: file) }
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              response.url.map(ReleaseRedirects.permitted) == true else { throw UpdateError.download }
        try update.verify(file)
        try Task.checkCancellation()
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if fm.fileExists(atPath: target.path) {
            _ = try fm.replaceItemAt(target, withItemAt: file)
        } else {
            try fm.moveItem(at: file, to: target)
        }
        return target
    }

    static func recheck(_ update: ReleaseUpdate, file: URL) async throws {
        try update.verify(file)
    }
}
