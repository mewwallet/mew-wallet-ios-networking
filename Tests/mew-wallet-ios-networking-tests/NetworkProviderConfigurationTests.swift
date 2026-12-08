import Foundation
import Testing
@testable import mew_wallet_ios_networking

@Suite struct NetworkProviderConfigurationTests {
  final class StubClient: NetworkClient {
    func send(request: any NetworkRequest) async throws -> any Sendable {
      throw URLError(.notConnectedToInternet)
    }

    func sendAndForget(request: any NetworkRequest) async throws -> (any Sendable)? {
      throw URLError(.notConnectedToInternet)
    }
  }

  @Test func defaultsToARESTClient() throws {
    let configuration = NetworkProvider<EchoREST>.Configuration.with(URL(string: "https://example.com")!)

    #expect(configuration.client is RESTClient)
  }

  @Test func keepsTheClientItIsGiven() throws {
    let client = StubClient()
    let configuration = NetworkProvider<EchoREST>.Configuration.with(URL(string: "https://example.com")!, client: client)

    #expect(configuration.client as? StubClient === client)
  }
}
