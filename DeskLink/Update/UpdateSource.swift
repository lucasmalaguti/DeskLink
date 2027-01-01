import Foundation

/// The public releases on GitHub. Every address is built here. The server's answers are used
/// for two things only: the number of the latest version, and a file which proves nothing
/// until UpdatePackage has checked its signature.
class UpdateSource: NSObject {
    #if DESKLINK_REHEARSAL
    // Tests/rehearse-update.sh: a copy of the same pages on a local server.
    static let repository = Bundle.main.object(forInfoDictionaryKey: "DeskLinkRehearsal") as? String ?? ""
    #else
    static let repository = "https://github.com/lucasmalaguti/DeskLink"
    #endif
    static let maximumSize: Int64 = 100 * 1_024 * 1_024

    private let repository: String
    private var task: URLSessionTask?
    private var version: AppVersion?
    private var onProgress: ((Double) -> Void)?
    private var onLatest: ((Result<AppVersion, UpdateProblem>) -> Void)?
    private var onDownload: ((Result<URL, UpdateProblem>) -> Void)?
    private lazy var session: URLSession = {
        // No cookies, cache or identifiers, nor the user's language: GitHub sees an address
        // asking for a public page.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpAdditionalHeaders = ["User-Agent": "DeskLink", "Accept-Language": "en"]
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 900
        return URLSession(configuration: configuration, delegate: self, delegateQueue: .main)
    }()

    init(repository: String = UpdateSource.repository) { self.repository = repository }

    static func page(of version: AppVersion, in repository: String = repository) -> URL? {
        URL(string: "\(repository)/releases/tag/v\(version)")
    }

    static func package(of version: AppVersion, in repository: String = repository) -> URL? {
        URL(string: "\(repository)/releases/download/v\(version)/DeskLink-\(version).zip")
    }

    /// GitHub answers "latest" with the address of that release, whose last part is its tag.
    static func version(inAddress address: String?, of repository: String = repository) -> AppVersion? {
        let prefix = "\(repository)/releases/tag/v"
        guard let address, address.hasPrefix(prefix) else { return nil }
        return AppVersion(String(address.dropFirst(prefix.count)))
    }

    /// Main queue, like everything here. One request at a time; a new one replaces the last.
    func latest(_ completion: @escaping (Result<AppVersion, UpdateProblem>) -> Void) {
        cancel()
        guard let url = URL(string: "\(repository)/releases/latest") else { return completion(.failure(.offline)) }
        onLatest = completion
        task = session.dataTask(with: url)
        task?.resume()
    }

    /// The file is deleted when the completion returns, unless it was moved.
    func download(_ version: AppVersion, progress: @escaping (Double) -> Void,
                  completion: @escaping (Result<URL, UpdateProblem>) -> Void) {
        cancel()
        guard let url = Self.package(of: version, in: repository) else { return completion(.failure(.offline)) }
        onProgress = progress
        onDownload = completion
        task = session.downloadTask(with: url)
        task?.resume()
    }

    func cancel() {
        onLatest = nil; onDownload = nil; onProgress = nil
        task?.cancel()
        task = nil
    }

    private func finish(_ problem: UpdateProblem) {
        let latest = onLatest, download = onDownload
        cancel()
        latest?(.failure(problem))
        download?(.failure(problem))
    }
}

extension UpdateSource: URLSessionDataDelegate, URLSessionDownloadDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard task === self.task else { return completionHandler(nil) }
        guard let found = onLatest else { return completionHandler(request) } // GitHub keeps the files elsewhere.
        completionHandler(nil)
        let version = Self.version(inAddress: response.value(forHTTPHeaderField: "Location"), of: repository)
        cancel()
        found(version.map(Result.success) ?? .failure(.offline))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard downloadTask === task else { return }
        guard max(totalBytesWritten, totalBytesExpectedToWrite) <= Self.maximumSize else { return finish(.damaged) }
        if totalBytesExpectedToWrite > 0 { onProgress?(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard downloadTask === task, let completion = onDownload else { return }
        guard (downloadTask.response as? HTTPURLResponse)?.statusCode == 200 else { return finish(.offline) }
        cancel()
        completion(.success(location))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard task === self.task else { return } // Finished above, replaced or cancelled.
        if let error { DeskLinkLogger.shared.warning("Update: no answer from GitHub (\(error.localizedDescription)).") }
        finish(.offline)
    }
}
