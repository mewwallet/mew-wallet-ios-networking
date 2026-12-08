import Foundation
import mew_wallet_ios_networking_test_support
import Network
import Testing
@testable import mew_wallet_ios_networking_websocket

/// Uses ports 8093 to 8097, next to the ranges of "WebSocket tests" and "WebSocket.Connectivity tests".
@Suite("WebSocket lifecycle tests")
struct WebSocketLifecycleTests {
  private func configuration(reconnectDelay: TimeInterval?) -> MW.WebSocket.Configuration {
    MW.WebSocket.Configuration(tls: .disabled, reconnectDelay: reconnectDelay, autoReplyPing: true, pingInterval: nil)
  }

  @Test("Reconnects after the server comes back", .tags(.general))
  func reconnectsAfterServerRestart() async throws {
    let server = try await MockWebSocketServer(port: 8093)
    try await server.run()
    let client = try MW.WebSocket(url: #require(URL(string: "ws://localhost:8093")), configuration: configuration(reconnectDelay: 0.5))

    let events = try await withTimeout {
      var events: [MW.WebSocket.Event] = []
      for await event in client.connect() where event == .connected || event == .disconnected {
        events.append(event)
        guard event == .connected else { continue }
        if events.count == 1 {
          await server.shutdown()
          try await Task.sleep(for: .seconds(1))
          try await server.run()
        } else {
          client.disconnect()
        }
      }
      return events
    }
    await server.shutdown()

    #expect(events == [.connected, .disconnected, .connected, .disconnected])
    #expect(client.state == .disconnected)
  }

  @Test("Ends the streams when the server goes away and there is no reconnect delay", .tags(.general))
  func endsWithoutReconnectDelay() async throws {
    let server = try await MockWebSocketServer(port: 8094)
    try await server.run()
    let client = try MW.WebSocket(url: #require(URL(string: "ws://localhost:8094")), configuration: configuration(reconnectDelay: nil))

    let events = try await withTimeout {
      var events: [MW.WebSocket.Event] = []
      for await event in client.connect() where event == .connected || event == .disconnected {
        events.append(event)
        if event == .connected {
          await server.shutdown()
        }
      }
      return events
    }

    #expect(events == [.connected, .disconnected])
    #expect(client.state == .disconnected)
  }

  @Test("Connects again after disconnect and echoes what it sends", .tags(.general))
  func reusableAfterDisconnect() async throws {
    let server = try await MockWebSocketServer(port: 8095)
    try await server.run()
    let client = try MW.WebSocket(url: #require(URL(string: "ws://localhost:8095")), configuration: configuration(reconnectDelay: 0.5))

    for round in 1 ... 2 {
      let events = try await withTimeout {
        var events: [MW.WebSocket.Event] = []
        for await event in client.connect() {
          switch event {
          case .connected:
            events.append(event)
            try await client.send("round \(round)")
          case .text:
            events.append(event)
            client.disconnect()
          case .disconnected:
            events.append(event)
          default:
            break
          }
        }
        return events
      }
      #expect(events == [.connected, .text("round \(round)"), .disconnected])
      #expect(client.state == .disconnected)
    }
    await server.shutdown()
  }

  @Test("Closes the connection when the last stream ends", .tags(.general))
  func closesWhenTheLastConsumerLeaves() async throws {
    let server = try await MockWebSocketServer(port: 8096)
    try await server.run()
    let client = try MW.WebSocket(url: #require(URL(string: "ws://localhost:8096")), configuration: configuration(reconnectDelay: 0.5))

    try await withTimeout {
      for await event in client.connect() where event == .connected {
        break
      }
      while client.state != .disconnected {
        try await Task.sleep(for: .milliseconds(50))
      }
    }
    await server.shutdown()

    #expect(client.state == .disconnected)
  }

  @Test("Fails a send while not connected", .tags(.general))
  func sendWhileDisconnected() async throws {
    let client = try MW.WebSocket(url: #require(URL(string: "ws://localhost:8097")), configuration: configuration(reconnectDelay: 0.5))

    await #expect(throws: MW.WebSocket.ConnectionError.notReachable) {
      try await client.send("hello")
    }
    #expect(client.state == .disconnected)
  }
}
