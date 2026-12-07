import Foundation
import mew_wallet_ios_logger
import os
import Testing
@testable import mew_wallet_ios_networking

@Suite("WebSocketClient tests", .externalService)
struct WebSocketClientTests {
  @Test("Test simple success")
  func succeed() async throws {
    try await withTimeout {
      let provider = NetworkProvider<EchoWS>(with: .with(URL(string: "wss://echo.websocket.org")!, headers: .empty.with(contentType: .applicationJSON)))

      let task: APITask<EchoBody> = try provider.call(.request)
      let response = try await task.execute()
      #expect(response == EchoBody())

      let task2: APITask<EchoBody> = try provider.call(.request)
      let response2 = try await task2.execute()
      #expect(response2 == EchoBody())
    }
  }
}
