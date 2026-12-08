# mew-wallet-ios-networking

REST and WebSocket network clients: `NetworkProvider` with `APINetworkPath` APIs over a REST client, a JSON-RPC socket client, and a socket client with channels.

Requirements: iOS 16 or macOS 14, Swift 6 language mode. Depends on `mew-wallet-ios-extensions` (`BroadcastAsyncStream`, `Either`) and `mew-wallet-ios-logger`.

## Changes since 2.2.2

The internals were rewritten. The public API is the same apart from the additions below and the removal of `RESTRequestBuilder.BuilderError`; the iOS minimum is 16.

- REST: the request pipeline is one function instead of six task types, and cancelling the calling task cancels the `URLSessionDataTask`, which then throws `URLError(.cancelled)` and is logged at info level, not as an error. It still uses `dataTask` instead of `URLSession.data(for:)`, which crashed inside Apple's code before. Request and response logs redact `Authorization`, `Proxy-Authorization`, `Cookie`, `Set-Cookie`, `X-Api-Key` and `Api-Key`; the URL and the body are still logged at debug level. `JSONMapper` decodes with a copy of its decoder, so concurrent calls do not race. Header modifiers replace a key case-insensitively.
- WebSocket: all mutable state lives on the connection's serial queue. Every connection that sent `.connected` sends `.disconnected` exactly once, a server close or a lost connection reconnects after `reconnectDelay`, three unanswered pings count as a lost connection, and the instance can connect again after `disconnect()`.
- Socket client: one lock instead of an actor and unstructured tasks, so a call resumes exactly once. Calls fail with `SocketClientError.timeout` after 30 seconds, end when their task is cancelled, and fail with `.noConnection` when the connection drops. A request with an id that is already waiting is rejected with `.badFormat`.
- `NetworkProvider` subscribes again after a reconnect when the connection dropped during a subscription. A socket path without `baseURL` throws `APINetworkPathError.badConfiguration` instead of crashing.
- The WebSocket TLS check (`.pinned`) evaluates the certificate with the system SSL policy for `domain`, or for the endpoint's host, and rejects the connection with `NWError.tls` on any failure. Before, every certificate was accepted when `allowSelfSigned` was set. Now it only adds the server's leaf certificate as a trust anchor, so a self signed certificate (or one from a private CA) passes only when it:
  - names the host in its Subject Alternative Name (the Common Name is ignored),
  - has an Extended Key Usage with `serverAuth`,
  - is valid for at most 825 days, and is within its validity dates now,
  - uses an RSA key of at least 2048 bits (or an ECDSA key) and a SHA-2 signature.

  For an IP endpoint the certificate must name the IP address unless `domain` is set. A development certificate that passes:

  ```bash
  openssl req -x509 -newkey rsa:2048 -nodes -keyout key.pem -out cert.pem -days 365 -subj "/CN=localhost" \
    -addext "subjectAltName=DNS:localhost" -addext "extendedKeyUsage=serverAuth"
  ```

  These checks do not stop a man in the middle, so `allowSelfSigned` is for development only. Revocation is not checked, and the configuration has no place for public key hashes, so no key is pinned.
- `SocketChannelClient` is a subscription client for servers that do not speak JSON-RPC, next to `SocketNetworkClient`, which needs a JSON-RPC `id` in every request. A `SocketChannelCodec` writes the subscribe and unsubscribe messages, the optional handshake (such as a login) and heartbeat, and names the channel of every incoming message. The client only routes:
  - `subscribe(to:)` returns an `AsyncStream` of `.connected`, `.message(Data)`, and `.disconnected`. The subscription lasts until the task that iterates the stream is cancelled.
  - The first subscription opens the connection, and ending the last one closes it. Streams that share a channel subscribe the server once.
  - After a reconnect it sends the handshake and every subscribe message again, and the streams get `.connected`. Messages the server sent in between are lost.
  - The streams end on `disconnect()`, on a TLS failure, or when the socket has no `reconnectDelay`. Subscribing again opens a new connection.
  - Messages go out as text frames. It does not conform to `NetworkClient`: create it with the socket URL and a codec, or register it as a transport of a provider.
- `NetworkProvider.Configuration` keeps transports by type, for whatever a path needs besides the REST `client`. `transport(_:_:)` registers a factory, and `transport(_:)` gives the instance, created on first use with the configuration and shared by every path of the provider after that. So a path reaches a `SocketChannelClient`, or a client of any other protocol, from its ordinary `task(_:provider:)`, and `APINetworkPath` needs no method per kind of client. Such a path keeps `isSocket` `false`, which only selects the JSON-RPC socket client. `ChannelWS` in the tests is an example. The provider's JSON-RPC client is a transport too: `SocketNetworkClient` is registered from the start, connected to `baseURL` with `headers` as before, and registering it again gives paths with `isSocket` a client with another URL, data builder, or configuration.
- `NetworkProvider.Configuration` holds the REST `client` (`client(_:)` and `with(_:headers:client:)`), `RESTClient` over `URLSession.shared` by default, so paths can read it instead of creating one and tests can pass a mock.

## Tests

Run `swift test` from the package folder. Suites that call an external service (postman-echo.com, echo.websocket.org) are skipped when `CI` is `true`, unless `MEW_EXTERNAL_TESTS=1` is set. The WebSocket suites use a local server from the `mew-wallet-ios-networking-test-support` target.

## Examples

How to declare an API as an `APINetworkPath` for each of the three clients. Harbor is a made up ferry tracking service with a REST API, a JSON-RPC socket, and a socket with channels. The same code lives in [HarborExamples.swift](Tests/mew-wallet-ios-networking-tests/APIs/HarborExamples.swift), so it compiles with the tests: change both together.

An API is an enum with one case per request. `NetworkProvider<API>.call(_:)` turns a case into an `APITask`, and `execute()` runs it. The type of the task picks the result.

The models the examples decode:

```swift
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
```

### 1. REST

The path builds a `RESTRequestModel` and runs it on the configuration's `client`.

```swift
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
```

### 2. JSON-RPC socket (`SocketNetworkClient`)

`isSocket` is `true`, so the provider calls `task(_:socketClient:provider:)` with its JSON-RPC client. A call returns the mapped response. A subscription returns a `BroadcastAsyncStream` (from `mew-wallet-ios-extensions`) that gets the confirmation and then every notification.

```swift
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
```

To connect the JSON-RPC client somewhere else than `baseURL`, or with another `SocketDataBuilder`, register it again: `configuration.transport { _ in SocketNetworkClient(url: …, headers: …, dataBuilder: …) }`.

### 3. Socket with channels (`SocketChannelClient`)

For a server that does not speak JSON-RPC. A codec describes the format, the client is registered as a transport of the configuration, and the path takes it from there in its ordinary `task(_:provider:)`.

```swift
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
```
