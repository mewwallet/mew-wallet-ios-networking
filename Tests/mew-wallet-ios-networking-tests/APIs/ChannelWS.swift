import Foundation
import mew_wallet_ios_networking

/// A text format of `<kind>:<channel>` lines for the local echo server, which sends every message back: a
/// `sub:<channel>` line belongs to the channel itself, so a stream sees its own subscribe message. `unsub`, `login`,
/// and `ping` lines belong to `control`, so a test that subscribes to it sees them echoed.
struct LineCodec: SocketChannelCodec {
  static let control = "control"

  var login: String?
  var heartbeat: SocketChannelHeartbeat?

  func handshake() async -> [String] {
    login.map { [$0] } ?? []
  }

  func subscribe(to channel: String) -> String {
    "sub:\(channel)"
  }

  func unsubscribe(from channel: String) -> String? {
    "unsub:\(channel)"
  }

  func channel(of message: Data) -> String? {
    let parts = String(decoding: message, as: UTF8.self).split(separator: ":")
    guard parts.count == 2 else { return nil }
    switch parts[0] {
    case "unsub", "login", "ping":
      return Self.control
    default:
      return String(parts[1])
    }
  }
}

/// A path over `SocketChannelClient`: `provider.call(.subscribe("a"))` gives a task whose result is the stream of
/// the channel's events.
///
/// The path takes the client from the provider's configuration, where it is registered as a transport, so every
/// path of the provider shares one connection. `isSocket` stays `false`: it sends a path to the provider's JSON-RPC
/// socket client.
enum ChannelWS: APINetworkPath {
  typealias Client = SocketChannelClient<LineCodec>
  typealias Events = AsyncStream<SocketChannelEvent>

  case subscribe(String)

  var isSocket: Bool { false }
  var path: String { "" }
  var query: [URLQueryItem]? { nil }

  func task<API: APINetworkPath, R>(_ configuration: NetworkProvider<API>.Configuration, provider: any GenericNetworkProvider) throws -> APITask<R> {
    guard R.self == Events.self else {
      throw APINetworkPathError.badResponse
    }
    let client = try configuration.transport(Client.self)

    return APITask<R>(path: self, provider: provider) {
      switch self {
      case .subscribe(let channel):
        guard let events = client.subscribe(to: channel) as? R else {
          throw APINetworkPathError.badResponse
        }
        return events
      }
    }
  }

  func task<API: APINetworkPath, R>(_ configuration: NetworkProvider<API>.Configuration, socketClient: SocketNetworkClient, provider: any GenericNetworkProvider) throws -> APITask<R> {
    throw APINetworkPathError.notImplemented
  }

  func taskDrySubscriptionResult<R: Sendable>(from subscriptionId: String?, provider: any GenericNetworkProvider) throws -> APITask<R> {
    throw APINetworkPathError.notImplemented
  }

  func taskSubscriptionId<R>(result: R) throws -> String? {
    nil
  }
}
