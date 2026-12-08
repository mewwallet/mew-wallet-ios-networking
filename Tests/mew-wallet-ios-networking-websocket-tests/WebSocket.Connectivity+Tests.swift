import Foundation
import mew_wallet_ios_logger
import mew_wallet_ios_networking_test_support
import os
import Testing
@testable import mew_wallet_ios_networking_websocket

/// Uses ports 8185 to 8192. "WebSocket tests" runs mock servers on 8085 to 8091 in parallel with this
/// suite, so sharing those ports made the tests that expect a closed port connect to a server instead.
@Suite("WebSocket.Connectivity tests")
struct ConnectivityTests {
  enum Configuration {
    case singleCheck
    case infiniteDelay
    case shortDelay
    case tlsAutoPinnedShortDelay
    case tlsUnpinnedShortDelay
    case tlsBadPinnedShortDelay

    var configuration: MW.WebSocket.Configuration {
      switch self {
      case .singleCheck:                return MW.WebSocket.Configuration(tls: .disabled, reconnectDelay: nil, autoReplyPing: true, pingInterval: 10)
      case .infiniteDelay:              return MW.WebSocket.Configuration(tls: .disabled, reconnectDelay: 100.0, autoReplyPing: true, pingInterval: 1000)
      case .shortDelay:                 return MW.WebSocket.Configuration(tls: .disabled, reconnectDelay: 1.0, autoReplyPing: true, pingInterval: 1.0)
      case .tlsAutoPinnedShortDelay:    return MW.WebSocket.Configuration(tls: .pinned(domain: nil, allowSelfSigned: false), reconnectDelay: 1.0, autoReplyPing: true, pingInterval: 1.0)
      case .tlsUnpinnedShortDelay:      return MW.WebSocket.Configuration(tls: .unpinned, reconnectDelay: 1.0, autoReplyPing: true, pingInterval: 1.0)
      case .tlsBadPinnedShortDelay:     return MW.WebSocket.Configuration(tls: .pinned(domain: "websocket2.org", allowSelfSigned: false), reconnectDelay: 1.0, autoReplyPing: true, pingInterval: 1.0)
      }
    }
  }

  init() {
//    Logger.System.connectivity.level(.trace)
  }

  @Test("Initial state", .tags(.general), arguments: [Configuration.singleCheck], [(URL(string: "ws://localhost:8185")!, UInt16(8185))])
  func initialState(configuration: Configuration, _ endpoint: (url: URL, port: UInt16)) throws {
    let connectivity = try MW.WebSocket.Connectivity(url: endpoint.url, configuration: configuration.configuration)
    #expect(connectivity.state == .idle)
  }

  @Test("Throws failed after single check", .tags(.general), arguments: [Configuration.singleCheck], [(URL(string: "ws://localhost:8186")!, UInt16(8186))])
  func throwsFailedAfterSingleCheck(configuration: Configuration, _ endpoint: (url: URL, port: UInt16)) async throws {
    let connectivity = try MW.WebSocket.Connectivity(url: endpoint.url, configuration: configuration.configuration)
    #expect(connectivity.state == .idle)
    await #expect(throws: MW.WebSocket.Connectivity.Error.failed) { try await connectivity.waitForConnectivity() }
    #expect(connectivity.state == .idle)
  }

  @Test("Throws cancelled", .tags(.general), arguments: [Configuration.infiniteDelay], [(URL(string: "ws://localhost:8187")!, UInt16(8187))])
  func throwsCancelled(configuration: Configuration, _ endpoint: (url: URL, port: UInt16)) async throws {
    let connectivity = try MW.WebSocket.Connectivity(url: endpoint.url, configuration: configuration.configuration)
    await withThrowingTaskGroup(of: Void.self) { group in
      group.addTask {
        await #expect(throws: MW.WebSocket.Connectivity.Error.cancelled) { try await connectivity.waitForConnectivity() }
        #expect(connectivity.state == .idle)
      }

      group.addTask {
        try await Task.sleep(nanoseconds: 1_000_000_000)
        connectivity.cancel()
      }
    }
  }

  @Test("Throws invalid", .tags(.general), arguments: [Configuration.shortDelay], [(URL(string: "ws://localhost:8188")!, UInt16(8188))])
  func throwsInvalidOnDoubleWait(configuration: Configuration, _ endpoint: (url: URL, port: UInt16)) async throws {
    let connectivity = try MW.WebSocket.Connectivity(url: endpoint.url, configuration: configuration.configuration)

    await withThrowingTaskGroup(of: Void.self) { group in
      group.addTask {
        #expect(connectivity.state == .idle)
        await #expect(throws: MW.WebSocket.Connectivity.Error.cancelled) { try await connectivity.waitForConnectivity() }
        #expect(connectivity.state == .idle)
      }
      group.addTask {
        try await Task.sleep(nanoseconds: 1_000_000_000)
        #expect(connectivity.state == .waiting)
        await #expect(throws: MW.WebSocket.Connectivity.Error.invalid) { try await connectivity.waitForConnectivity() }
        #expect(connectivity.state == .waiting)
        connectivity.cancel()
      }
    }
  }

  @Test("Succeed connectivity after fail and retry", .tags(.general), arguments: [Configuration.shortDelay], [(URL(string: "ws://localhost:8189")!, UInt16(8189))])
  func succeedConnectivityAfterFailAndRetry(configuration: Configuration, _ endpoint: (url: URL, port: UInt16)) async throws {
    let connectivity = try MW.WebSocket.Connectivity(url: endpoint.url, configuration: configuration.configuration)
    let server: MockWebSocketServer = try await MockWebSocketServer(port: endpoint.port)

    await withThrowingTaskGroup(of: Void.self) { group in
      group.addTask {
        await #expect(throws: Never.self) { try await connectivity.waitForConnectivity() }
        #expect(connectivity.state == .idle)
        await server.shutdown()
      }
      group.addTask {
        try await Task.sleep(nanoseconds: 5_000_000_000) // wait 5 seconds
        await #expect(throws: Never.self) {
          try await server.run()
        }
      }
    }
  }

  @Test("Succeed connectivity", .tags(.general), arguments: [Configuration.shortDelay], [(URL(string: "ws://localhost:8190")!, UInt16(8190))])
  func succeedConnectivity(configuration: Configuration, _ endpoint: (url: URL, port: UInt16)) async throws {
    let connectivity = try MW.WebSocket.Connectivity(url: endpoint.url, configuration: configuration.configuration)
    let server: MockWebSocketServer = try await MockWebSocketServer(port: endpoint.port)

    await withThrowingTaskGroup(of: Void.self) { group in
      group.addTask {
        try await Task.sleep(nanoseconds: 1_000_000_000) // wait 3 seconds
        await #expect(throws: Never.self) { try await connectivity.waitForConnectivity() }
        #expect(connectivity.state == .idle)
        await server.shutdown()
      }
      group.addTask {
        await #expect(throws: Never.self) {
          try await server.run()
        }
      }
    }
  }

  @Test("Cancel after restart", .tags(.general), arguments: [Configuration.shortDelay], [(URL(string: "ws://localhost:8191")!, UInt16(8191))])
  func cancelAfterRestart(configuration: Configuration, _ endpoint: (url: URL, port: UInt16)) async throws {
    let connectivity = try MW.WebSocket.Connectivity(url: endpoint.url, configuration: configuration.configuration)

    await withThrowingTaskGroup(of: Void.self) { group in
      group.addTask {
        await #expect(throws: MW.WebSocket.Connectivity.Error.cancelled) { try await connectivity.waitForConnectivity() }
        #expect(connectivity.state == .idle)
        try await Task.sleep(nanoseconds: 2_000_000_000) // wait 2 seconds
        await #expect(throws: MW.WebSocket.Connectivity.Error.cancelled) { try await connectivity.waitForConnectivity() }
        #expect(connectivity.state == .idle)
      }
      group.addTask {
        try await Task.sleep(nanoseconds: 1_000_000_000)
        connectivity.cancel()
        try await Task.sleep(nanoseconds: 3_000_000_000)
        connectivity.cancel()
      }
    }
  }

  @Test("Succeed connectivity after server restart", .tags(.general), arguments: [Configuration.shortDelay], [(URL(string: "ws://localhost:8192")!, UInt16(8192))])
  func succeedConnectivityAfterServerRestart(configuration: Configuration, _ endpoint: (url: URL, port: UInt16)) async throws {
    let connectivity = try MW.WebSocket.Connectivity(url: endpoint.url, configuration: configuration.configuration)
    let server: MockWebSocketServer = try await MockWebSocketServer(port: endpoint.port)

    await withThrowingTaskGroup(of: Void.self) { group in
      group.addTask {
        await #expect(throws: Never.self) { try await connectivity.waitForConnectivity() }
        #expect(connectivity.state == .idle)
        await server.shutdown()
        try await Task.sleep(nanoseconds: 1_000_000_000)
        await #expect(throws: Never.self) { try await connectivity.waitForConnectivity() }
        #expect(connectivity.state == .idle)
        await server.shutdown()
      }
      group.addTask {
        try await Task.sleep(nanoseconds: 1_000_000_000)
        await #expect(throws: Never.self) {
          try await server.run()
        }
        try await Task.sleep(nanoseconds: 3_000_000_000)
        await #expect(throws: Never.self) {
          try await server.run()
        }
      }
    }
  }

  @Test("TLS", .externalService, .tags(.general), .tags(.tls), arguments: [Configuration.shortDelay, .tlsAutoPinnedShortDelay, .tlsUnpinnedShortDelay, .tlsBadPinnedShortDelay], [(URL(string: "wss://echo.websocket.org")!, UInt16(0))])
  func tls(configuration: Configuration, _ endpoint: (url: URL, port: UInt16)) async throws {
    try await withTimeout {
      let connectivity = try MW.WebSocket.Connectivity(url: endpoint.url, configuration: configuration.configuration)

      switch configuration.configuration.tls {
      case .disabled:
        await #expect(throws: Never.self) { try await connectivity.waitForConnectivity() }
      case .unpinned:
        await #expect(throws: Never.self) { try await connectivity.waitForConnectivity() }
      case .pinned(let domain, _):
        if domain == "websocket2.org" {
          await #expect(throws: MW.WebSocket.Connectivity.Error.tls) { try await connectivity.waitForConnectivity() }
        } else {
          await #expect(throws: Never.self) { try await connectivity.waitForConnectivity() }
        }
      }

      #expect(connectivity.state == .idle)
    }
  }
}
