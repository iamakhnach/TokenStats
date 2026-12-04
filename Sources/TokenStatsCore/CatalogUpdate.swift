import Foundation

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

public enum CatalogFiles {
    public static func read(_ url: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let limit = 4 * 1024 * 1024
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw FinanceError.invalidCatalog }
        return data
    }

    /// The caller chooses a trusted HTTPS endpoint serving TokenStats catalog format 1.
    public static func download(_ url: URL) async throws -> PriceCatalog {
        let data = try await downloadJSON(url, limit: 4 * 1024 * 1024)
        let catalog = try PriceCatalog.read(data)
        guard catalog.prices.allSatisfy({ $0.source != "local" }) else { throw FinanceError.downloadRejected }
        return catalog
    }

    static func downloadJSON(_ url: URL, limit: Int) async throws -> Data {
        guard secureCatalogURL(url) else { throw FinanceError.downloadRejected }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        let session = URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.expectedContentLength <= limit,
              http.mimeType == "application/json" else { throw FinanceError.downloadRejected }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw FinanceError.downloadRejected }
            data.append(byte)
        }
        return data
    }

    public static func save(_ catalog: PriceCatalog, to url: URL) throws {
        try catalog.validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(catalog)
        _ = try PriceCatalog.read(data)
        try data.write(to: url, options: .atomic)
    }
}
