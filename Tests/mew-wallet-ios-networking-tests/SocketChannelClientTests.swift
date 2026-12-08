import Foundation
import mew_wallet_ios_networking_test_support
import mew_wallet_ios_networking_websocket
import Testing
@testable import mew_wallet_ios_networking

/// Runs against the local echo server on ports 8393 to 8398. The server sends every message back, so a stream sees
/// what the client sent for its channel: `LineCodec` routes `sub:<channel>` to the channel itself.
@Suite("SocketChannelClient tests")
struct SocketChannelClientTests {
  private func client(port: UInt16, codec: LineCodec = LineCodec()) -> SocketChannelClient<LineCodec> {
    SocketChannelClient(
      url: URL(string: "ws://localhost:\(port)")!,
      headers: .empty,
      codec: codec,
      configuration: MW.WebSocket.Configuration(tls: .disabled, reconnectDelay: 0.3, autoReplyPing: true, pingInterval: nil)
    )
  }

  /// The next event of `stream`: `connected`, `disconnected`, or the text of a message. `nil` when the stream ended.
  private func next(of stream: AsyncStream<SocketChannelEvent>) async throws -> String? {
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

  @Test("Subscribes once the socket connects and routes messages by channel", .tags(.socket))
  func subscription() async throws {
    let server = try await MockWebSocketServer(port: 8393)
    try await server.run()
    let client = client(port: 8393)

    let stream = client.subscribe(to: "a")
    #expect(try await next(of: stream) == "connected")
    #expect(try await next(of: stream) == "sub:a")

    await server.broadcast(message: "tick:b")
    await server.broadcast(message: "not a line")
    await server.broadcast(message: "tick:a")
    #expect(try await next(of: stream) == "tick:a")

    client.disconnect()
    await server.shutdown()
  }

  @Test("Subscribes the server once for streams that share a channel", .tags(.socket))
  func sharedChannel() async throws {
    let server = try await MockWebSocketServer(port: 8394)
    try await server.run()
    let client = client(port: 8394)

    let first = client.subscribe(to: "a")
    #expect(try await next(of: first) == "connected")
    #expect(try await next(of: first) == "sub:a")

    let second = client.subscribe(to: "a")
    #expect(try await next(of: second) == "connected")
    // A second subscribe message would come back before the tick.
    try await Task.sleep(for: .milliseconds(200))
    await server.broadcast(message: "tick:a")
    #expect(try await next(of: first) == "tick:a")
    #expect(try await next(of: second) == "tick:a")

    client.disconnect()
    await server.shutdown()
  }

  @Test("Unsubscribes when the last stream of a channel ends", .tags(.socket))
  func unsubscribe() async throws {
    let server = try await MockWebSocketServer(port: 8395)
    try await server.run()
    let client = client(port: 8395)

    let control = client.subscribe(to: LineCodec.control)
    #expect(try await next(of: control) == "connected")
    #expect(try await next(of: control) == "sub:control")

    let stream = client.subscribe(to: "a")
    let consumer = Task {
      for await _ in stream {}
    }
    try await Task.sleep(for: .milliseconds(200))
    consumer.cancel()
    #expect(try await next(of: control) == "unsub:a")

    client.disconnect()
    await server.shutdown()
  }

  @Test("Subscribes again after the socket reconnects", .tags(.socket))
  func reconnect() async throws {
    let server = try await MockWebSocketServer(port: 8396)
    try await server.run()
    let client = client(port: 8396)

    let stream = client.subscribe(to: "a")
    #expect(try await next(of: stream) == "connected")
    #expect(try await next(of: stream) == "sub:a")

    await server.shutdown()
    #expect(try await next(of: stream) == "disconnected")

    try await server.run()
    #expect(try await next(of: stream) == "connected")
    #expect(try await next(of: stream) == "sub:a")

    client.disconnect()
    await server.shutdown()
  }

  @Test("Sends the handshake before the subscribe messages, then the heartbeat", .tags(.socket))
  func handshakeAndHeartbeat() async throws {
    let server = try await MockWebSocketServer(port: 8397)
    try await server.run()
    let codec = LineCodec(login: "login:me", heartbeat: SocketChannelHeartbeat(message: "ping:me", interval: .milliseconds(200)))
    let client = client(port: 8397, codec: codec)

    let control = client.subscribe(to: LineCodec.control)
    #expect(try await next(of: control) == "connected")
    #expect(try await next(of: control) == "login:me")
    #expect(try await next(of: control) == "sub:control")
    #expect(try await next(of: control) == "ping:me")
    #expect(try await next(of: control) == "ping:me")

    client.disconnect()
    await server.shutdown()
  }

  @Test("Ends every stream on disconnect and connects again for a new one", .tags(.socket))
  func disconnect() async throws {
    let server = try await MockWebSocketServer(port: 8398)
    try await server.run()
    let client = client(port: 8398)

    let stream = client.subscribe(to: "a")
    #expect(try await next(of: stream) == "connected")
    #expect(try await next(of: stream) == "sub:a")

    client.disconnect()
    #expect(try await next(of: stream) == "disconnected")
    #expect(try await next(of: stream) == nil)

    let again = client.subscribe(to: "a")
    #expect(try await next(of: again) == "connected")
    #expect(try await next(of: again) == "sub:a")

    client.disconnect()
    await server.shutdown()
  }
}
