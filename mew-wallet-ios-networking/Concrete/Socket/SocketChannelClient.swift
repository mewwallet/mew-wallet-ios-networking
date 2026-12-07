import Foundation
import mew_wallet_ios_extensions
import mew_wallet_ios_logger
import mew_wallet_ios_networking_websocket
import Network

/// A subscription client over one WebSocket connection, for servers that do not speak JSON-RPC.
///
/// `SocketNetworkClient` matches responses to requests by a JSON-RPC `id`. This client knows nothing about the
/// format: a `SocketChannelCodec` writes the subscribe messages and names the channel of every incoming message, and
/// the client only routes.
///
/// `subscribe(to:)` returns a stream of the channel's events. The first subscription opens the connection, and
/// ending the last one closes it, so nothing stays connected while nobody listens. Any number of streams can share
/// a channel: the server is subscribed once, with the first, and unsubscribed with the last.
///
/// When the connection drops, every stream gets `.disconnected` and stays open. The socket reconnects, the client
/// sends the handshake and every subscribe message again, and the streams get `.connected`. The streams end when
/// `disconnect()` is called or the socket gives up, which it does on a TLS failure or without a `reconnectDelay`.
/// Subscribing again afterwards opens a new connection.
///
/// All bookkeeping and every send happen under one lock, so the server sees the handshake before any subscribe
/// message, and never an unsubscribe after the subscribe that follows it.
public final class SocketChannelClient<Codec: SocketChannelCodec>: Sendable {
  public typealias Channel = Codec.Channel
  private typealias Subscriber = AsyncStream<SocketChannelEvent>.Continuation

  /// One connection, from the first subscription until nobody listens or the socket gives up.
  ///
  /// Each session has a socket of its own, so events of an older session cannot reach a newer one.
  private struct Session {
    let id: UUID
    let socket: MW.WebSocket
    let listener: Task<Void, Never>
    var heartbeat: Task<Void, Never>?
    /// Whether the handshake and the subscribe messages went out on the current connection.
    var isConnected = false

    func stop() {
      listener.cancel()
      heartbeat?.cancel()
      socket.disconnect()
    }
  }

  private struct Registry {
    var session: Session?
    var subscribers: [Channel: [UUID: Subscriber]] = [:]

    var allSubscribers: [Subscriber] {
      subscribers.values.flatMap(\.values)
    }
  }

  private let url: URL
  private let headers: Headers
  private let codec: Codec
  private let configuration: MW.WebSocket.Configuration
  private let registry = ThreadSafe(Registry())

  /// Prepares a client for `url`, with certificate checks for wss. Nothing connects until the first subscription.
  public convenience init(url: URL, headers: Headers = .empty, codec: Codec) {
    let configuration: MW.WebSocket.Configuration = if url.scheme == "ws" || url.scheme == "http" {
      .defaultNoPinning
    } else {
      .default
    }
    self.init(url: url, headers: headers, codec: codec, configuration: configuration)
  }

  /// For tests: a socket configuration of their own.
  init(url: URL, headers: Headers, codec: Codec, configuration: MW.WebSocket.Configuration) {
    self.url = url
    self.headers = headers
    self.codec = codec
    self.configuration = configuration
  }

  deinit {
    disconnect()
  }

  // MARK: - Public

  /// Subscribes to `channel` and returns its events.
  ///
  /// The stream starts with `.connected` once the connection is open, at once when it already is. The subscription
  /// lasts until the task that iterates the stream is cancelled: leaving the loop with `break` does not end it.
  public func subscribe(to channel: Channel) -> AsyncStream<SocketChannelEvent> {
    let (stream, continuation) = AsyncStream.makeStream(of: SocketChannelEvent.self)
    let subscriber = UUID()
    continuation.onTermination = { [weak self] _ in
      self?.remove(subscriber, from: channel)
    }

    registry.write { registry in
      let isNewChannel = registry.subscribers[channel] == nil
      registry.subscribers[channel, default: [:]][subscriber] = continuation
      guard let session = registry.session else {
        registry.session = makeSession()
        return
      }
      guard session.isConnected else {
        // The subscribe message goes out with the others once the connection is open.
        return
      }
      if isNewChannel {
        send(codec.subscribe(to: channel), on: session.socket)
      }
      continuation.yield(.connected)
    }
    return stream
  }

  /// Closes the connection and ends every stream. Streams that got `.connected` get `.disconnected` first.
  public func disconnect() {
    end(session: nil)
  }

  // MARK: - Subscribers

  private func remove(_ subscriber: UUID, from channel: Channel) {
    let unused = registry.write { registry -> Session? in
      guard registry.subscribers[channel]?.removeValue(forKey: subscriber) != nil else {
        // The client ended the stream itself and forgot it already.
        return nil
      }
      guard registry.subscribers[channel]?.isEmpty == true else {
        return nil
      }
      registry.subscribers[channel] = nil
      guard registry.subscribers.isEmpty else {
        if let session = registry.session, session.isConnected, let message = codec.unsubscribe(from: channel) {
          send(message, on: session.socket)
        }
        return nil
      }
      defer { registry.session = nil }
      return registry.session
    }
    guard let unused else { return }
    Logger.debug(.socketChannelClient, ">>> closed: nobody listens")
    unused.stop()
  }

  /// Ends the session with `id`, or the current one when `id` is `nil`, and every stream with it.
  private func end(session id: UUID?) {
    let (session, subscribers) = registry.write { registry -> (Session?, [Subscriber]) in
      guard let session = registry.session, id == nil || session.id == id else {
        return (nil, [])
      }
      let subscribers = registry.allSubscribers
      registry = Registry()
      return (session, subscribers)
    }
    guard let session else { return }
    Logger.debug(.socketChannelClient, ">>> closed")
    session.stop()
    // Finishing a stream runs its `onTermination`, which takes the lock, so it happens outside of it.
    for subscriber in subscribers {
      if session.isConnected {
        subscriber.yield(.disconnected)
      }
      subscriber.finish()
    }
  }

  // MARK: - Session

  /// Opens a connection and listens to it. Called with the lock held.
  private func makeSession() -> Session {
    Logger.debug(.socketChannelClient, LogBlock.make("New socket client", [
      "URL": "\(url)",
      "Headers": LogBlock.headers(headers.array),
    ]))
    // `MW.WebSocket.init` declares `throws` for compatibility, but nothing in it can fail.
    // swiftlint:disable:next force_try
    let socket = try! MW.WebSocket(url: url, headers: headers.array, configuration: configuration)
    let events = socket.connect()
    let session = UUID()
    let listener = Task { [weak self] in
      for await event in events {
        guard let self else { return }
        await handle(event, session: session)
      }
      guard !Task.isCancelled else {
        // The client stopped the session itself.
        return
      }
      // The socket ended the stream: it gave up reconnecting.
      self?.end(session: session)
    }
    return Session(id: session, socket: socket, listener: listener)
  }

  private func handle(_ event: MW.WebSocket.Event, session: UUID) async {
    switch event {
    case .connected:
      await connected(session: session)
    case .disconnected:
      disconnected(session: session)
    case .text(let text):
      guard let text else { return }
      receive(Data(text.utf8), session: session)
    case .binary(let data):
      guard let data else { return }
      receive(data, session: session)
    case .error(let error):
      Logger.debug(.socketChannelClient, ">>> error: \(error.localizedDescription)")
      if case .tls = error {
        // The socket does not retry a TLS failure, so the streams would wait forever.
        end(session: session)
      }
    case .connectionError(let error):
      Logger.debug(.socketChannelClient, ">>> error: \(error.localizedDescription)")
    case .viabilityDidChange, .ping, .pong:
      break
    }
  }

  /// Sends the handshake and every subscribe message on the new connection, then tells the streams.
  private func connected(session id: UUID) async {
    let handshake = await codec.handshake()
    let subscribers = registry.write { registry -> [Subscriber] in
      guard let session = registry.session, session.id == id else {
        return []
      }
      if !handshake.isEmpty {
        // A handshake can carry credentials, so only its size is logged.
        Logger.debug(.socketChannelClient, ">>> handshake: \(handshake.count) message(s)")
      }
      for message in handshake {
        session.socket.send(message)
      }
      for channel in registry.subscribers.keys {
        send(codec.subscribe(to: channel), on: session.socket)
      }
      registry.session?.isConnected = true
      registry.session?.heartbeat?.cancel()
      registry.session?.heartbeat = makeHeartbeat(on: session.socket)
      return registry.allSubscribers
    }
    Logger.debug(.socketChannelClient, ">>> connected")
    for subscriber in subscribers {
      subscriber.yield(.connected)
    }
  }

  private func disconnected(session id: UUID) {
    let subscribers = registry.write { registry -> [Subscriber] in
      guard let session = registry.session, session.id == id, session.isConnected else {
        return []
      }
      registry.session?.isConnected = false
      registry.session?.heartbeat?.cancel()
      registry.session?.heartbeat = nil
      return registry.allSubscribers
    }
    Logger.debug(.socketChannelClient, ">>> disconnected")
    for subscriber in subscribers {
      subscriber.yield(.disconnected)
    }
  }

  private func receive(_ message: Data, session id: UUID) {
    Logger.debug(.socketChannelClient, LogBlock.make("New websocket message", [
      "Message": LogBlock.text(message),
    ]))
    guard let channel = codec.channel(of: message) else {
      // A confirmation or the answer to a heartbeat.
      return
    }
    let subscribers = registry.read { registry -> [Subscriber] in
      guard registry.session?.id == id, let subscribers = registry.subscribers[channel] else {
        return []
      }
      return Array(subscribers.values)
    }
    for subscriber in subscribers {
      subscriber.yield(.message(message))
    }
  }

  /// Sends a subscribe or unsubscribe message and logs it. Called with the lock held.
  private func send(_ message: String, on socket: MW.WebSocket) {
    Logger.debug(.socketChannelClient, LogBlock.make("New websocket task", [
      "Request": message,
    ]))
    socket.send(message)
  }

  /// Sends the codec's heartbeat on `socket` until cancelled. Called with the lock held.
  private func makeHeartbeat(on socket: MW.WebSocket) -> Task<Void, Never>? {
    guard let heartbeat = codec.heartbeat else {
      return nil
    }
    return Task { [weak socket] in
      while true {
        do {
          try await Task.sleep(for: heartbeat.interval)
        } catch {
          return
        }
        guard let socket else { return }
        // A failed send means the connection is going away, which arrives as `.disconnected`.
        try? await socket.send(heartbeat.message)
      }
    }
  }
}
