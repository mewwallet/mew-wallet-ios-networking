import Foundation
import os

/// Answers requests of `StubURLProtocol.session` without a network: each test registers a handler for its own host,
/// so tests running in parallel do not see each other's requests.
final class StubURLProtocol: URLProtocol, @unchecked Sendable {
  struct Response: Sendable {
    var status: Int
    var body: Data
  }

  /// Returns the response for a request, or `nil` to never answer, which keeps the request open until it is cancelled.
  typealias Handler = @Sendable (URLRequest) -> Response?

  private static let handlers = OSAllocatedUnfairLock<[String: Handler]>(initialState: [:])
  private static let stoppedHosts = OSAllocatedUnfairLock<Set<String>>(initialState: [])

  static let session: URLSession = {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [StubURLProtocol.self]
    return URLSession(configuration: configuration)
  }()

  static func register(host: String, _ handler: @escaping Handler) {
    handlers.withLock { $0[host] = handler }
  }

  /// Whether loading of a request to `host` was stopped, as it is when the data task is cancelled.
  static func wasStopped(host: String) -> Bool {
    stoppedHosts.withLock { $0.contains(host) }
  }

  // MARK: - URLProtocol

  override class func canInit(with request: URLRequest) -> Bool {
    true
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest {
    request
  }

  override func startLoading() {
    guard let url = request.url, let host = url.host(), let handler = Self.handlers.withLock({ $0[host] }) else {
      client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
      return
    }
    guard let response = handler(request) else { return }

    let httpResponse = HTTPURLResponse(url: url, statusCode: response.status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
    client?.urlProtocol(self, didReceive: httpResponse, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: response.body)
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {
    guard let host = request.url?.host() else { return }
    Self.stoppedHosts.withLock { _ = $0.insert(host) }
  }
}
