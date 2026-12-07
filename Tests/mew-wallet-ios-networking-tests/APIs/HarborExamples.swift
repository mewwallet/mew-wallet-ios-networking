import Foundation
import mew_wallet_ios_extensions
import mew_wallet_ios_networking

// The examples of the README, kept here so they compile. Change both together.
//
// Harbor is a made up ferry tracking service with three interfaces: a REST API, a JSON-RPC socket, and a socket
// with channels.

// MARK: - Models

struct Ferry: Decodable, Sendable {
  let id: String
  let name: String
}

struct Position: Decodable, Sendable {
  let latitude: Double
  let longitude: Double
  let time: Date
}

struct Tide: Decodable, Sendable {
  struct Level: Decodable, Sendable {
    let meters: Double
  }

  let result: Level
}

/// Both the confirmation of a subscription (`result` is its id) and a notification (`params`).
struct DepartureMessage: Decodable, Sendable {
  struct Params: Decodable, Sendable {
    struct Departure: Decodable, Sendable {
      let ferry: String
      let pier: Int
    }

    let subscription: String
    let result: Departure
  }

  let result: String?
  let params: Params?
}

// MARK: - 1. REST

enum HarborREST: APINetworkPath {
  /// `GET v1/ferries`
  case ferries
  /// `GET v1/ferries/{ferry}/positions?limit=…`
  case positions(ferry: String, limit: Int)

  var isSocket: Bool { false }

  var path: String {
    switch self {
    case .ferries:                    return "v1/ferries"
    case .positions(let ferry, _):    return "v1/ferries/\(ferry)/positions"
    }
  }

  var query: [URLQueryItem]? {
    switch self {
    case .ferries:                    return nil
    case .positions(_, let limit):    return [URLQueryItem(name: "limit", value: "\(limit)")]
    }
  }

  private var mapper: any NetworkResponseMapper {
    switch self {
    case .ferries:                    return JSONMapper<[Ferry], Never>()
    case .positions:                  return JSONMapper<[Position], Never>()
    }
  }

  func task<API: APINetworkPath, R>(_ configuration: NetworkProvider<API>.Configuration, provider: any GenericNetworkProvider) throws -> APITask<R> {
    guard let baseURL = configuration.baseURL else {
      throw APINetworkPathError.badConfiguration
    }
    let request = RESTRequestModel(baseURL: baseURL, networkPath: self, method: .get, headers: configuration.headers)
    // The provider's client: `RESTClient` unless the configuration got another one, such as a mock.
    let config = NetworkRequestConfig(request: .rest(request), client: configuration.client)
      .mapping(.custom(mapper))

    return APITask<R>(path: self, provider: provider) {
      try await NetworkTask.run(config: config)
    }
  }

  // A REST only API leaves the socket requirements unimplemented.

  func task<API: APINetworkPath, R>(_ configuration: NetworkProvider<API>.Configuration, socketClient: SocketNetworkClient, provider: any GenericNetworkProvider) throws -> APITask<R> {
    throw APINetworkPathError.notImplemented
  }

  func taskDrySubscriptionResult<R: Sendable>(from subscriptionId: String?, provider: any GenericNetworkProvider) throws -> APITask<R> {
    throw APINetworkPathError.notImplemented
  }

  func taskSubscriptionId<R>(result: R) throws -> String? {
    throw APINetworkPathError.notImplemented
  }
}

func harborRESTExample() async throws {
  let provider = NetworkProvider<HarborREST>(with: .with(URL(string: "https://api.harbor.example")!, headers: .empty.with(contentType: .applicationJSON)))

  let task: APITask<[Position]> = try provider.call(.positions(ferry: "aurora", limit: 50))
  let positions = try await task.execute()
  _ = positions
}

// MARK: - 2. JSON-RPC socket

enum HarborRPC: APINetworkPath {
  typealias Departures = BroadcastAsyncStream<Result<(any Sendable)?, any Error>>

  /// A call: `{"jsonrpc":"2.0","id":…,"method":"harbor_tide","params":["<port>"]}`, answered once.
  case tide(port: String)
  /// A subscription: the confirmation carries its id, then notifications follow until the socket closes.
  case departures

  /// Sends the path to the provider's `SocketNetworkClient`.
  var isSocket: Bool { true }
  var path: String { "" }
  var query: [URLQueryItem]? { nil }

  private struct Body: Encodable, Sendable {
    var jsonrpc = "2.0"
    /// Every request needs an id of its own: the client matches the response by it.
    var id = UUID().uuidString
    let method: String
    let params: [String]
  }

  private var body: Body {
    switch self {
    case .tide(let port):   return Body(method: "harbor_tide", params: [port])
    case .departures:       return Body(method: "harbor_subscribe", params: ["departures"])
    }
  }

  private var mapper: any NetworkResponseMapper {
    switch self {
    case .tide:             return JSONMapper<Tide, Never>()
    case .departures:       return JSONMapper<DepartureMessage, Never>()
    }
  }

  private var isSubscription: Bool {
    switch self {
    case .tide:             return false
    case .departures:       return true
    }
  }

  func task<API: APINetworkPath, R>(_ configuration: NetworkProvider<API>.Configuration, socketClient: SocketNetworkClient, provider: any GenericNetworkProvider) throws -> APITask<R> {
    let request = try SocketRequestModel(
      subscription: isSubscription,
      body: configuration.bodyTransformer.map(body),
      // Subscriptions with the same publisher id share one stream, which also outlives a reconnect.
      publisherId: isSubscription ? "departures" : nil
    )
    let config = NetworkRequestConfig(request: .socket(request), client: socketClient)
      .mapping(.custom(mapper))

    return APITask<R>(path: self, provider: provider) {
      try await NetworkTask.run(config: config)
    }
  }

  /// The subscription id of a confirmation. The provider keeps it, and subscribes again when the connection drops.
  func taskSubscriptionId<R>(result: R) throws -> String? {
    (result as? DepartureMessage)?.result
  }

  /// Always subscribes for real instead of answering from the id the provider keeps.
  func taskDrySubscriptionResult<R: Sendable>(from subscriptionId: String?, provider: any GenericNetworkProvider) throws -> APITask<R> {
    throw APINetworkPathError.notImplemented
  }

  func task<API: APINetworkPath, R>(_ configuration: NetworkProvider<API>.Configuration, provider: any GenericNetworkProvider) throws -> APITask<R> {
    throw APINetworkPathError.notImplemented
  }
}

func harborRPCExample() async throws {
  // The socket client connects to the base URL on the first socket call.
  let provider = NetworkProvider<HarborRPC>(with: .with(URL(string: "wss://rpc.harbor.example")!))

  let call: APITask<Tide> = try provider.call(.tide(port: "north"))
  let tide = try await call.execute()
  _ = tide

  let subscription: APITask<HarborRPC.Departures> = try provider.call(.departures)
  for await message in try await subscription.execute() {
    switch message {
    case .success(let value):
      guard let departure = (value as? DepartureMessage)?.params?.result else {
        // The confirmation.
        continue
      }
      _ = departure
    case .failure(SocketClientError.noConnection), .failure(SocketClientError.connected):
      // The connection dropped or came back. The provider subscribes again into this stream.
      continue
    case .failure:
      continue
    }
  }
}

// MARK: - 3. Socket with channels

/// What a client can subscribe to on Harbor's stream.
enum HarborChannel: Hashable, Sendable {
  case positions(ferry: String)
  case alerts
}

/// Harbor's stream format:
/// - subscribe: `{"op":"subscribe","channel":"positions","ferry":"aurora"}`
/// - update: `{"type":"update","channel":"positions","ferry":"aurora","data":{…}}`
/// - keep alive: `{"op":"ping"}` at least once a minute, answered with `{"type":"pong"}`
struct HarborCodec: SocketChannelCodec {
  private struct Envelope: Decodable {
    let type: String
    let channel: String?
    let ferry: String?
  }

  let heartbeat: SocketChannelHeartbeat? = SocketChannelHeartbeat(message: #"{"op":"ping"}"#, interval: .seconds(30))

  func subscribe(to channel: HarborChannel) -> String {
    message(op: "subscribe", channel)
  }

  func unsubscribe(from channel: HarborChannel) -> String? {
    message(op: "unsubscribe", channel)
  }

  func channel(of message: Data) -> HarborChannel? {
    guard let envelope = try? JSONDecoder().decode(Envelope.self, from: message), envelope.type == "update" else {
      // A confirmation, a pong, or an error.
      return nil
    }
    switch (envelope.channel, envelope.ferry) {
    case ("positions", let ferry?):   return .positions(ferry: ferry)
    case ("alerts", _):               return .alerts
    default:                          return nil
    }
  }

  private func message(op: String, _ channel: HarborChannel) -> String {
    switch channel {
    case .positions(let ferry):       return #"{"op":"\#(op)","channel":"positions","ferry":"\#(ferry)"}"#
    case .alerts:                     return #"{"op":"\#(op)","channel":"alerts"}"#
    }
  }
}

enum HarborStream: APINetworkPath {
  typealias Client = SocketChannelClient<HarborCodec>
  typealias Events = AsyncStream<SocketChannelEvent>

  case positions(ferry: String)
  case alerts

  /// `false`: `isSocket` only selects the JSON-RPC client. This path takes its client from the configuration.
  var isSocket: Bool { false }
  var path: String { "" }
  var query: [URLQueryItem]? { nil }

  private var channel: HarborChannel {
    switch self {
    case .positions(let ferry):   return .positions(ferry: ferry)
    case .alerts:                 return .alerts
    }
  }

  func task<API: APINetworkPath, R>(_ configuration: NetworkProvider<API>.Configuration, provider: any GenericNetworkProvider) throws -> APITask<R> {
    guard R.self == Events.self else {
      throw APINetworkPathError.badResponse
    }
    let client = try configuration.transport(Client.self)
    let channel = channel

    return APITask<R>(path: self, provider: provider) {
      guard let events = client.subscribe(to: channel) as? R else {
        throw APINetworkPathError.badResponse
      }
      return events
    }
  }

  // Nothing here goes through the JSON-RPC client.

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

func harborStreamExample() async throws {
  let configuration = NetworkProvider<HarborStream>.Configuration.with(URL(string: "wss://stream.harbor.example/ws")!)
  // Created on the first call, then shared: every channel of the provider uses one connection.
  configuration.transport { configuration in
    guard let url = configuration.baseURL else { throw APINetworkPathError.badConfiguration }
    return HarborStream.Client(url: url, headers: configuration.headers, codec: HarborCodec())
  }
  let provider = NetworkProvider<HarborStream>(with: configuration)

  let task: APITask<HarborStream.Events> = try provider.call(.positions(ferry: "aurora"))
  // The subscription ends when the task running this loop is cancelled.
  for await event in try await task.execute() {
    switch event {
    case .connected:
      // Subscribed, also after a reconnect: load what was missed over REST.
      break
    case .message(let message):
      _ = message // Decode the update.
    case .disconnected:
      break
    }
  }
}
