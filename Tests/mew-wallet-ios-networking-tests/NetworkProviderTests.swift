import Foundation
import mew_wallet_ios_networking_test_support
import Testing
import mew_wallet_ios_extensions
@testable import mew_wallet_ios_networking

/// Uses port 8292 next to the range of "SocketNetworkClient tests".
@Suite("NetworkProvider tests")
struct NetworkProviderTests {
  private static let url = URL(string: "ws://localhost:8292")!

  /// Waits until `condition` holds, failing after `duration` instead of hanging.
  private func wait(_ duration: Duration, until condition: @escaping @Sendable () -> Bool) async throws {
    try await withTimeout(duration) {
      while !condition() {
        try await Task.sleep(for: .milliseconds(50))
      }
    }
  }

  @Test("Subscribes again after the socket reconnects", .tags(.socket))
  func resubscribesAfterReconnect() async throws {
    let server = try await MockWebSocketServer(port: 8292)
    try await server.run()
    let provider = NetworkProvider<SubscriptionWS>(with: .with(Self.url))

    let task: APITask<BroadcastAsyncStream<Result<(any Sendable)?, any Error>>> = try provider.call(.subscribe)
    let stream = try await task.execute()
    try await wait(.seconds(5)) { provider.newHeadsSubscriptionId != nil }
    let first = try #require(provider.newHeadsSubscriptionId)

    // The server forgets the subscription with the connection.
    await server.shutdown()
    try await wait(.seconds(5)) { provider.newHeadsSubscriptionId == nil }

    // The socket waits `reconnectDelay` (5 seconds by default) between attempts, then the provider subscribes again
    // into the same stream, which gets a new subscription id.
    try await server.run()
    try await wait(.seconds(15)) { provider.newHeadsSubscriptionId != nil }
    let second = try #require(provider.newHeadsSubscriptionId)
    #expect(second != first)

    _ = stream
    await server.shutdown()
  }
}
