import Foundation
import CryptoKit

struct ReleaseVersion: Comparable {
    private let parts: [Int]
    init?(_ version: String) {
        let value = version.hasPrefix("v") ? String(version.dropFirst()) : version
        let pieces = value.split(separator: ".", omittingEmptySubsequences: false)
        let ints = pieces.compactMap { part -> Int? in
            guard !part.isEmpty, part.utf8.allSatisfy({ (48...57).contains($0) }),
                  let value = Int(part), (0...999_999).contains(value) else { return nil }
            return value
        }
        guard pieces.count == 3, ints.count == 3 else { return nil }
        parts = ints
    }
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.parts.lexicographicallyPrecedes(rhs.parts) }
}

struct AppRelease: Decodable, Sendable {
    struct Asset: Decodable, Sendable {
        let name: String
        let size: Int
        let digest: String?
        let browser_download_url: String?
    }
    let tag_name: String
    let draft: Bool
    let prerelease: Bool
    let assets: [Asset]
    var asset: Asset? { assets.first { $0.name == AppUpdates.assetName } }
}

enum UpdateError: Error { case noGitHubCLI, commandFailed, invalidRelease, integrity, unavailable }

enum AppUpdates {
    static let repository = "iamakhnach/TokenStats"
    static let assetName = "TokenStats-macOS-universal.zip"
    static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.5.10"
    static let automaticKey = "automaticAppUpdateChecks"
    static let intervalKey = "appUpdateCheckIntervalHours"

    static func latest() throws -> AppRelease {
        let result: Data
        if let publicData = try? publicRelease() { result = publicData }
        else {
            result = try github(["api", "repos/\(repository)/releases/latest",
                                 "--jq", "{tag_name,draft,prerelease,assets:[.assets[]|{name,size,digest}]}"], timeout: 25)
        }
        let release = try JSONDecoder().decode(AppRelease.self, from: result)
        guard !release.draft, !release.prerelease, ReleaseVersion(release.tag_name) != nil,
              release.tag_name.hasPrefix("v"), let asset = release.asset,
              (1...50_000_000).contains(asset.size), checksum(asset.digest) != nil
        else { throw UpdateError.invalidRelease }
        return release
    }

    private static func checksum(_ value: String?) -> String? {
        guard let value, value.hasPrefix("sha256:"), value.utf8.count == 71 else { return nil }
        let hex = String(value.dropFirst(7)).lowercased()
        return hex.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } ? hex : nil
    }

    static func download(_ release: AppRelease, to destination: URL) throws {
        guard let asset = release.asset, let expected = checksum(asset.digest),
              (1...50_000_000).contains(asset.size), ReleaseVersion(release.tag_name) != nil,
              release.tag_name.hasPrefix("v") else { throw UpdateError.invalidRelease }
        let files = FileManager.default
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(".tokenstats-update-" + UUID().uuidString)
        try files.createDirectory(at: temporary, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: temporary) }
        let downloaded = temporary.appendingPathComponent(assetName)
        let publicURL = URL(string: "https://github.com/\(repository)/releases/download/\(release.tag_name)/\(assetName)")!
        if asset.browser_download_url == publicURL.absoluteString {
            try publicDownload(publicURL, to: downloaded)
        } else {
            _ = try github(["release", "download", release.tag_name, "--repo", repository,
                            "--pattern", assetName, "--dir", temporary.path], timeout: 120)
        }
        let attributes = try downloaded.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard attributes.isRegularFile == true, attributes.isSymbolicLink != true, attributes.fileSize == asset.size
        else { throw UpdateError.integrity }
        let source = try FileHandle(forReadingFrom: downloaded)
        defer { try? source.close() }
        var state = SHA256()
        while let block = try source.read(upToCount: 65_536), !block.isEmpty { state.update(data: block) }
        let hash = state.finalize().map { String(format: "%02x", $0) }.joined()
        guard hash == expected else { throw UpdateError.integrity }
        if files.fileExists(atPath: destination.path) { _ = try files.replaceItemAt(destination, withItemAt: downloaded) }
        else { try files.moveItem(at: downloaded, to: destination) }
    }

    private static func session(timeout: TimeInterval) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        return URLSession(configuration: config, delegate: ReleaseRedirect(), delegateQueue: nil)
    }

    private static func publicRelease() throws -> Data {
        let connection = session(timeout: 12)
        defer { connection.invalidateAndCancel() }
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let answer = NetworkResult<Data>()
        connection.dataTask(with: request) { data, response, _ in
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let data, data.count <= 1_000_000 else { answer.finish(.failure(UpdateError.unavailable)); return }
            answer.finish(.success(data))
        }.resume()
        return try answer.wait(seconds: 14)
    }

    private static func publicDownload(_ url: URL, to destination: URL) throws {
        let connection = session(timeout: 90)
        defer { connection.invalidateAndCancel() }
        let answer = NetworkResult<Void>()
        connection.downloadTask(with: url) { location, response, _ in
            guard let http = response as? HTTPURLResponse, http.statusCode == 200, let location
            else { answer.finish(.failure(UpdateError.unavailable)); return }
            answer.finish(Result { try FileManager.default.moveItem(at: location, to: destination) })
        }.resume()
        try answer.wait(seconds: 95)
    }

    private static func github(_ arguments: [String], timeout: TimeInterval) throws -> Data {
        guard let command = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"].first(where: {
            FileManager.default.isExecutableFile(atPath: $0)
        }) else { throw UpdateError.noGitHubCLI }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: command)
        task.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["GH_PROMPT_DISABLED"] = "1"
        environment["GH_NO_UPDATE_NOTIFIER"] = "1"
        environment["GH_NO_EXTENSION_UPDATE_NOTIFIER"] = "1"
        environment["GH_HOST"] = "github.com"
        environment.removeValue(forKey: "GH_DEBUG")
        task.environment = environment
        let stdout = Pipe()
        task.standardOutput = stdout
        task.standardError = FileHandle.nullDevice
        task.standardInput = FileHandle.nullDevice
        try task.run()
        let deadline = DispatchWorkItem { if task.isRunning { task.terminate() } }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: deadline)
        defer { deadline.cancel() }
        var output = Data()
        while let block = try stdout.fileHandleForReading.read(upToCount: 65_536), !block.isEmpty {
            output.append(block)
            if output.count > 1_000_000 {
                if task.isRunning { task.terminate() }
                break
            }
        }
        task.waitUntilExit()
        guard task.terminationStatus == 0, output.count <= 1_000_000 else { throw UpdateError.commandFailed }
        return output
    }
}


private final class ReleaseRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        let valid = request.url.map { url in
            url.scheme == "https" && url.user == nil && url.password == nil &&
                ["github.com", "api.github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"]
                    .contains(url.host ?? "")
        } ?? false
        completionHandler(valid ? request : nil)
    }
}

private final class NetworkResult<Value>: @unchecked Sendable {
    private let ready = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var result: Result<Value, Error>?

    func finish(_ value: Result<Value, Error>) {
        lock.lock()
        result = value
        lock.unlock()
        ready.signal()
    }

    func wait(seconds: TimeInterval) throws -> Value {
        guard ready.wait(timeout: .now() + seconds) == .success else { throw UpdateError.unavailable }
        lock.lock()
        defer { lock.unlock() }
        guard let result else { throw UpdateError.unavailable }
        return try result.get()
    }
}
