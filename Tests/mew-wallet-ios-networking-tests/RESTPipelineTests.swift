import Foundation
import os
import Testing
@testable import mew_wallet_ios_networking

/// The REST pipeline against `StubURLProtocol`, so these tests need no network.
@Suite("REST pipeline tests")
struct RESTPipelineTests {
  private struct Pong: Decodable, Sendable, Equatable {
    let ok: Bool
  }

  private struct Path: NetworkPath {
    var isSocket: Bool { false }
    var path: String
    var query: [URLQueryItem]?
  }

  private static func config(host: String, path: String = "ping", query: [URLQueryItem]? = nil, basePath: String = "") -> NetworkRequestConfig {
    let model = RESTRequestModel(
      baseURL: URL(string: "https://\(host)\(basePath)")!,
      networkPath: Path(path: path, query: query),
      method: .get
    )
    return NetworkRequestConfig(request: .rest(model), client: RESTClient(session: StubURLProtocol.session))
      .mapping(.custom(JSONMapper<Pong, Never>()))
  }

  @Test("Decodes a successful response")
  func decodesSuccess() async throws {
    StubURLProtocol.register(host: "success.test") { _ in .init(status: 200, body: Data(#"{"ok":true}"#.utf8)) }

    let pong: Pong = try await NetworkTask.run(config: Self.config(host: "success.test"))
    #expect(pong == Pong(ok: true))
  }

  @Test("Returns an HTTP error as its own case, not wrapped in .underlying")
  func returnsHTTPErrorUnwrapped() async {
    StubURLProtocol.register(host: "not-found.test") { _ in .init(status: 404, body: Data("missing".utf8)) }

    let result: Result<Pong, NetworkTask.TypedError<String>> = await NetworkTask.runResult(config: Self.config(host: "not-found.test"))
    #expect(result == .failure(.code_404_notFound(response: "missing")))
  }

  @Test("Fails with badIntermediateState when the caller asks for a type the mapper does not produce")
  func failsOnTypeMismatch() async {
    StubURLProtocol.register(host: "type-mismatch.test") { _ in .init(status: 200, body: Data(#"{"ok":true}"#.utf8)) }

    let result: Result<Int, NetworkTask.TypedError<String>> = await NetworkTask.runResult(config: Self.config(host: "type-mismatch.test"))
    #expect(result == .failure(.badIntermediateState))
  }

  @Test("Cancelling the calling task cancels the HTTP request")
  func cancellationCancelsTheRequest() async throws {
    // Never answers, so only cancellation can end the request.
    StubURLProtocol.register(host: "hanging.test") { _ in nil }

    let task = Task {
      let pong: Pong = try await NetworkTask.run(config: Self.config(host: "hanging.test"))
      return pong
    }
    try await Task.sleep(for: .milliseconds(200))
    task.cancel()

    await #expect(throws: URLError.self) { try await withTimeout(.seconds(2)) { try await task.value } }
    // The task fails as soon as it is cancelled, but URLSession stops the protocol a moment later on its own thread.
    let stopped = try await withTimeout(.seconds(2)) {
      while !StubURLProtocol.wasStopped(host: "hanging.test") {
        try await Task.sleep(for: .milliseconds(10))
      }
      return true
    }
    #expect(stopped)
  }

  @Test("Joins paths with one slash, keeps the base query, and encodes + in query values")
  func buildsTheURL() async throws {
    let seenURL = OSAllocatedUnfairLock<URL?>(initialState: nil)
    StubURLProtocol.register(host: "url.test") { request in
      seenURL.withLock { $0 = request.url }
      return .init(status: 200, body: Data(#"{"ok":true}"#.utf8))
    }

    let config = Self.config(
      host: "url.test",
      path: "/users",
      query: [URLQueryItem(name: "from", value: "2026-01-01T00:00:00+00:00")],
      basePath: "/v1/?key=1"
    )
    let _: Pong = try await NetworkTask.run(config: config)

    #expect(seenURL.withLock { $0 }?.absoluteString == "https://url.test/v1/users?key=1&from=2026-01-01T00:00:00%2B00:00")
  }

  @Test("Replaces a header that differs only in letter case")
  func headersAreCaseInsensitive() {
    let headers = Headers.empty
      .with(contentType: .applicationJSON)
      .merge(headers: ["content-type": "text/plain"])

    #expect(headers == ["content-type": "text/plain"])
  }
}
