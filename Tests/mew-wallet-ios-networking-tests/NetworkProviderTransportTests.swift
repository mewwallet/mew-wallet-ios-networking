import Foundation
import mew_wallet_ios_networking_test_support
import os
import Testing
import mew_wallet_ios_extensions
@testable import mew_wallet_ios_networking

/// Paths over a transport registered in the provider's configuration. Uses ports 8399 and 8400 next to the range of
/// "SocketChannelClient tests".
@Suite("NetworkProvider transport tests")
struct NetworkProviderTransportTests {
  private typealias Configuration = NetworkProvider<ChannelWS>.Configuration

  private static let url = URL(string: "ws://localhost:8399")!

  /// The next event of `stream`: `connected`, `disconnected`, or the text of a message. `nil` when the stream ended.
  private func next(of stream: ChannelWS.Events) async throws -> String? {
    try await withTimeout(.seconds(5)) {
      for await event in stream {
        switch event {
        case .connected:              return "connected"
        case .message(let message):   return String(decoding: message, as: UTF8.self)
        case .disconnected:           return "disconnected"
        }
      }
      return nil
    }
  }

  @Test("Calls a path over a socket channel client, which its paths share", .tags(.socket))
  func channelPath() async throws {
    let server = try await MockWebSocketServer(port: 8399)
    try await server.run()
    let configuration = Configuration.with(Self.url)
    // The client connects to the provider's base URL. A server with a socket path of its own appends it here.
    configuration.transport { configuration in
      guard let url = configuration.baseURL else { throw APINetworkPathError.badConfiguration }
      return ChannelWS.Client(url: url, headers: configuration.headers, codec: LineCodec())
    }
    let provider = NetworkProvider<ChannelWS>(with: configuration)

    let first: APITask<ChannelWS.Events> = try provider.call(.subscribe("a"))
    let a = try await first.execute()
    #expect(try await next(of: a) == "connected")
    #expect(try await next(of: a) == "sub:a")

    // Another path gets the same client, so its channel joins the open connection.
    let second: APITask<ChannelWS.Events> = try provider.call(.subscribe("b"))
    let b = try await second.execute()
    #expect(try await next(of: b) == "connected")
    #expect(try await next(of: b) == "sub:b")

    await server.broadcast(message: "tick:a")
    #expect(try await next(of: a) == "tick:a")

    try configuration.transport(ChannelWS.Client.self).disconnect()
    await server.shutdown()
  }

  @Test("Gives paths with isSocket the registered JSON-RPC socket client", .tags(.socket))
  func registeredSocketNetworkClient() async throws {
    let server = try await MockWebSocketServer(port: 8400)
    try await server.run()
    // The base URL has no server: only the registered client can reach one.
    let configuration = NetworkProvider<SubscriptionWS>.Configuration.with(URL(string: "ws://localhost:1")!)
    configuration.transport { _ in
      SocketNetworkClient(url: URL(string: "ws://localhost:8400")!, headers: .empty, dataBuilder: SocketDataBuilderImpl())
    }
    let provider = NetworkProvider<SubscriptionWS>(with: configuration)

    let task: APITask<BroadcastAsyncStream<Result<(any Sendable)?, any Error>>> = try provider.call(.subscribe)
    let stream = try await task.execute()
    try await withTimeout(.seconds(5)) {
      while provider.newHeadsSubscriptionId == nil {
        try await Task.sleep(for: .milliseconds(50))
      }
    }

    _ = stream
    await server.shutdown()
  }

  @Test("Creates a transport on first use, once")
  func transportIsLazyAndShared() throws {
    final class Transport: Sendable {}
    let made = OSAllocatedUnfairLock(initialState: 0)
    let configuration = Configuration.with(Self.url)
    configuration.transport { _ in
      made.withLock { $0 += 1 }
      return Transport()
    }
    #expect(made.withLock { $0 } == 0)

    let first = try configuration.transport(Transport.self)
    let second = try configuration.transport(Transport.self)
    #expect(first === second)
    #expect(made.withLock { $0 } == 1)
  }

  @Test("Fails a path whose transport is not registered")
  func missingTransport() throws {
    let provider = NetworkProvider<ChannelWS>(with: .with(Self.url))

    #expect(throws: APINetworkPathError.self) {
      let _: APITask<ChannelWS.Events> = try provider.call(.subscribe("a"))
    }
  }
}
