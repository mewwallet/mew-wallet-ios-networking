import Foundation
import mew_wallet_ios_networking
import os

/// A subscription against the local echo server: the server sends the subscribe request back, so its `result` reads
/// as the confirmed subscription id. Each request gets the next id, and the subscription id `0xsub<id>`, so a test can
/// tell a subscription made again from the first one.
enum SubscriptionWS: APINetworkPath {
  struct Confirmation: Decodable, Sendable, Equatable {
    let result: String?
  }

  case subscribe

  static let publisherId = "HEADS"
  private static let nextId = OSAllocatedUnfairLock<Int64>(initialState: 1)

  var isSocket: Bool { true }
  var path: String { "" }
  var query: [URLQueryItem]? { nil }

  func task<API: APINetworkPath, R>(_ configuration: NetworkProvider<API>.Configuration, socketClient: SocketNetworkClient, provider: any GenericNetworkProvider) throws -> APITask<R> {
    let id = Self.nextId.withLock { id in
      defer { id += 1 }
      return id
    }
    let body = Data(#"{"jsonrpc":"2.0","id":\#(id),"method":"eth_subscribe","result":"0xsub\#(id)"}"#.utf8)
    let request = SocketRequestModel(subscription: true, body: body, publisherId: Self.publisherId)
    let config = NetworkRequestConfig(request: .socket(request), client: socketClient)
      .mapping(.custom(JSONMapper<Confirmation, Never>()))

    return APITask<R>(path: self, provider: provider) {
      try await NetworkTask.run(config: config)
    }
  }

  func task<API: APINetworkPath, R>(_ configuration: NetworkProvider<API>.Configuration, provider: any GenericNetworkProvider) throws -> APITask<R> {
    throw APINetworkPathError.notImplemented
  }

  /// Always subscribes for real.
  func taskDrySubscriptionResult<R: Sendable>(from subscriptionId: String?, provider: any GenericNetworkProvider) throws -> APITask<R> {
    throw APINetworkPathError.notImplemented
  }

  func taskSubscriptionId<R>(result: R) throws -> String? {
    (result as? Confirmation)?.result
  }
}
