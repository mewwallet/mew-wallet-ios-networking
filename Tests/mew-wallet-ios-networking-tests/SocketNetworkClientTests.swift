import Foundation
import mew_wallet_ios_networking_test_support
import mew_wallet_ios_networking_websocket
import Testing
import mew_wallet_ios_extensions
@testable import mew_wallet_ios_networking

/// Runs against the local echo server on ports 8293 to 8299: a call gets its own payload back as the response, which
/// carries the same id. Ports without a server stand for an unreachable endpoint.
@Suite("SocketNetworkClient tests")
struct SocketNetworkClientTests {
  private typealias Stream = BroadcastAsyncStream<Result<any NetworkResponse, any Error>>

  private func client(port: UInt16, requestTimeout: Duration = .seconds(5)) -> SocketNetworkClient {
    SocketNetworkClient(
      url: URL(string: "ws://localhost:\(port)")!,
      headers: .empty,
      dataBuilder: SocketDataBuilderImpl(),
      configuration: MW.WebSocket.Configuration(tls: .disabled, reconnectDelay: 0.3, autoReplyPing: true, pingInterval: nil),
      requestTimeout: requestTimeout
    )
  }

  private func request(_ json: String, subscription: Bool = false, publisherId: String? = nil) -> SocketRequest {
    var request = SocketRequest(request: Data(json.utf8))
    request.subscription = subscription
    request.publisherId = publisherId
    return request
  }

  private func text(of response: any Sendable) -> String? {
    guard let data = (response as? any NetworkResponse)?.data as? Data else { return nil }
    return String(data: data, encoding: .utf8)
  }

  private func isError(_ error: any Error, _ expected: SocketClientError) -> Bool {
    guard let error = error as? SocketClientError else { return false }
    return String(describing: error) == String(describing: expected)
  }

  /// The next value of `stream`, as the response text or the error.
  private func next(of stream: Stream) async throws -> Result<String?, any Error>? {
    try await withTimeout(.seconds(5)) {
      for await value in stream {
        return value.map { text(of: $0) }
      }
      return nil
    }
  }

  @Test("Sends a call made before the socket connects once it does", .tags(.socket))
  func callWaitsForTheConnection() async throws {
    let server = try await MockWebSocketServer(port: 8293)
    try await server.run()
    let client = client(port: 8293)

    let first = #"{"jsonrpc":"2.0","id":1,"method":"first"}"#
    let second = #"{"jsonrpc":"2.0","id":2,"method":"second"}"#
    #expect(try await text(of: client.send(request: request(first))) == first)
    #expect(try await text(of: client.send(request: request(second))) == second)

    client.disconnect()
    await server.shutdown()
  }

  @Test("Fails a call with timeout when no response arrives", .tags(.socket))
  func callTimesOut() async throws {
    let client = client(port: 8294, requestTimeout: .milliseconds(300))

    await #expect {
      _ = try await client.send(request: request(#"{"id":1}"#))
    } throws: { isError($0, .timeout) }
    client.disconnect()
  }

  @Test("Ends a call when its task is cancelled", .tags(.socket))
  func callIsCancelled() async throws {
    let client = client(port: 8295)

    let task = Task { try await client.send(request: request(#"{"id":1}"#)) }
    try await Task.sleep(for: .milliseconds(100))
    task.cancel()

    await #expect(throws: CancellationError.self) {
      _ = try await task.value
    }
    client.disconnect()
  }

  @Test("Rejects a call whose id is already waiting", .tags(.socket))
  func duplicateIdIsRejected() async throws {
    let client = client(port: 8296)

    let first = Task { try await client.send(request: request(#"{"id":1}"#)) }
    try await Task.sleep(for: .milliseconds(100))
    await #expect {
      _ = try await client.send(request: request(#"{"id":1}"#))
    } throws: { isError($0, .badFormat) }

    client.disconnect()
    await #expect {
      _ = try await first.value
    } throws: { isError($0, .noConnection) }
  }

  @Test("Routes the confirmation and notifications to the subscription stream", .tags(.socket))
  func subscription() async throws {
    let server = try await MockWebSocketServer(port: 8297)
    try await server.run()
    let client = client(port: 8297)

    let subscribe = #"{"jsonrpc":"2.0","id":7,"result":"0xabc"}"#
    let stream = try #require(try await client.send(request: request(subscribe, subscription: true)) as? Stream)
    #expect(try await next(of: stream)?.get() == subscribe)

    let notification = #"{"jsonrpc":"2.0","method":"eth_subscription","params":{"subscription":"0xabc","result":1}}"#
    await server.broadcast(message: notification)
    #expect(try await next(of: stream)?.get() == notification)

    client.disconnect()
    await server.shutdown()
  }

  @Test("Tells a shared stream about the lost connection and the reconnect", .tags(.socket))
  func sharedStreamAcrossReconnect() async throws {
    let server = try await MockWebSocketServer(port: 8298)
    try await server.run()
    let client = client(port: 8298)

    let subscribe = #"{"jsonrpc":"2.0","id":7,"result":"0xabc"}"#
    let stream = try #require(try await client.send(request: request(subscribe, subscription: true, publisherId: "SUB")) as? Stream)
    // The subscribe request went out with the first connection, so that connection does not announce itself.
    #expect(try await next(of: stream)?.get() == subscribe)

    await server.shutdown()
    let lost = try #require(await next(of: stream))
    #expect(throws: SocketClientError.self) { try lost.get() }
    #expect(isError(lost.failureError, .noConnection))

    try await server.run()
    let reconnected = try #require(await next(of: stream))
    #expect(isError(reconnected.failureError, .connected))

    // Subscribing again with the same publisher id reuses the stream.
    let again = try #require(try await client.send(request: request(#"{"id":8,"result":"0xdef"}"#, subscription: true, publisherId: "SUB")) as? Stream)
    #expect(again == stream)

    client.disconnect()
    await server.shutdown()
  }

  @Test("Fails everything with noConnection after disconnect", .tags(.socket))
  func disconnectEndsEverything() async throws {
    let client = client(port: 8299)
    let stream = try #require(try await client.send(request: request(#"{"id":1}"#, subscription: true)) as? Stream)
    let call = Task { try await client.send(request: request(#"{"id":2}"#)) }
    try await Task.sleep(for: .milliseconds(100))

    client.disconnect()

    await #expect {
      _ = try await call.value
    } throws: { isError($0, .noConnection) }
    #expect(try isError(#require(await next(of: stream)).failureError, .noConnection))
    #expect(try await next(of: stream) == nil)
    await #expect {
      _ = try await client.send(request: request(#"{"id":3}"#))
    } throws: { isError($0, .noConnection) }
  }
}

private extension Result {
  var failureError: any Error {
    guard case .failure(let error) = self else { return CancellationError() }
    return error
  }
}

extension Tag {
  @Tag static var socket: Self
}
