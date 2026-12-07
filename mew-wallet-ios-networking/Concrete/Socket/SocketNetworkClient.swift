import Foundation
import mew_wallet_ios_extensions
import mew_wallet_ios_logger
import mew_wallet_ios_networking_websocket
import os

/// A JSON-RPC client over one WebSocket connection.
///
/// `send(request:)` returns the response to a call, or for a subscription a stream that gets the confirmation and then
/// every notification. Requests made before the socket is connected wait for it, and a call fails with
/// `SocketClientError.timeout` when no response arrives in time.
///
/// When the connection drops, pending calls fail and every subscription stream gets `.failure(.noConnection)`: the
/// server forgets subscriptions with the connection. After the socket connects again, streams shared through a
/// `publisherId` get `.failure(.connected)`, so the owner can subscribe again into the same stream.
///
/// All bookkeeping happens under one lock, so a response, a timeout, a cancellation, and a dropped connection cannot
/// resume the same call twice.
public final class SocketNetworkClient: NetworkClient {
  private typealias Stream = BroadcastAsyncStream<Result<any NetworkResponse, any Error>>

  private struct Call {
    let token: UUID
    let continuation: CheckedContinuation<any Sendable, any Error>
  }

  /// A payload waiting for the connection.
  private struct Queued {
    enum Kind {
      case call(token: UUID)
      case subscription(id: IDWrapper)
      case message
    }

    let kind: Kind
    let payload: Data
  }

  private struct Registry {
    /// Whether `.connected` arrived and no `.disconnected` since.
    var isConnected = false
    /// Set by `disconnect()` or when the socket gives up: nothing is sent any more.
    var isClosed = false
    /// Calls waiting for their response, by request id.
    var calls: [IDWrapper: Call] = [:]
    /// Subscribe requests waiting for their confirmation, by request id.
    var confirming: [IDWrapper: Stream] = [:]
    /// Confirmed subscriptions, by subscription id.
    var subscriptions: [IDWrapper: Stream] = [:]
    /// Streams shared by every subscription with the same `publisherId`. They outlive the connection.
    var shared: [String: Stream] = [:]
    var queue: [Queued] = []
  }

  private static let defaultRequestTimeout: Duration = .seconds(30)

  private let url: URL
  private let dataBuilder: any SocketDataBuilder
  private let requestTimeout: Duration
  private let socket: MW.WebSocket
  private let registry = ThreadSafe(Registry())
  private let listener = ThreadSafe<Task<Void, Never>?>(nil)

  /// Connects to `url` with certificate checks for wss, and gives every call 30 seconds to get its response.
  public init(url: URL, headers: Headers, dataBuilder: SocketDataBuilder) {
    let configuration: MW.WebSocket.Configuration = if url.scheme == "ws" || url.scheme == "http" {
      .defaultNoPinning
    } else {
      .default
    }
    self.url = url
    self.dataBuilder = dataBuilder
    requestTimeout = Self.defaultRequestTimeout
    socket = Self.makeSocket(url: url, headers: headers, configuration: configuration)
    listen()
  }

  /// For tests: a socket configuration and call timeout of their own.
  init(url: URL, headers: Headers, dataBuilder: any SocketDataBuilder, configuration: MW.WebSocket.Configuration, requestTimeout: Duration) {
    self.url = url
    self.dataBuilder = dataBuilder
    self.requestTimeout = requestTimeout
    socket = Self.makeSocket(url: url, headers: headers, configuration: configuration)
    listen()
  }

  private static func makeSocket(url: URL, headers: Headers, configuration: MW.WebSocket.Configuration) -> MW.WebSocket {
    Logger.debug(.socketNetworkClient, LogBlock.make("New socket client", [
      "URL": "\(url)",
      "Headers": LogBlock.headers(headers.array),
    ]))
    // `MW.WebSocket.init` declares `throws` for compatibility, but nothing in it can fail.
    // swiftlint:disable:next force_try
    return try! MW.WebSocket(url: url, headers: headers.array, configuration: configuration)
  }

  deinit {
    disconnect()
  }

  // MARK: - NetworkClient

  public func send(request: NetworkRequest) async throws -> any Sendable {
    guard let request = request as? SocketRequest else {
      throw SocketClientError.badFormat
    }
    let (id, payload) = try dataBuilder.unwrap(request: request)
    Logger.debug(.socketNetworkClient, LogBlock.make("New socket task", [
      "Subscription": "\(request.subscription)",
      "PublisherId": request.publisherId ?? "<none>",
      "Request": LogBlock.text(payload),
    ]))

    if request.subscription {
      return try subscribe(id: id, payload: payload, publisherId: request.publisherId)
    }
    return try await call(id: id, payload: payload)
  }

  @discardableResult
  public func sendAndForget(request: NetworkRequest) async throws -> (any Sendable)? {
    guard let request = request as? SocketRequest else {
      throw SocketClientError.badFormat
    }
    let (_, payload) = try dataBuilder.unwrap(request: request)
    Logger.debug(.socketNetworkClient, LogBlock.make("New sync websocket task", [
      "Request": LogBlock.text(payload),
    ]))

    let sendNow = try registry.write { registry in
      guard !registry.isClosed else { throw SocketClientError.noConnection }
      guard !registry.isConnected else { return true }
      registry.queue.append(Queued(kind: .message, payload: payload))
      return false
    }
    if sendNow {
      try await socket.send(payload)
    }
    return nil
  }

  /// Closes the socket and ends everything waiting on it with `SocketClientError.noConnection`.
  func disconnect() {
    listener.write { listener in
      listener?.cancel()
      listener = nil
    }
    socket.disconnect()
    close()
  }

  // MARK: - Calls

  private func call(id: IDWrapper, payload: Data) async throws -> any Sendable {
    let token = UUID()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<any Sendable, any Error>) in
        let sendNow: Bool
        do {
          sendNow = try registry.write { registry in
            guard !registry.isClosed else { throw SocketClientError.noConnection }
            // Another request with this id would get this one's response.
            guard registry.calls[id] == nil, registry.confirming[id] == nil else { throw SocketClientError.badFormat }
            registry.calls[id] = Call(token: token, continuation: continuation)
            guard !registry.isConnected else { return true }
            registry.queue.append(Queued(kind: .call(token: token), payload: payload))
            return false
          }
        } catch {
          continuation.resume(throwing: error)
          return
        }

        if sendNow {
          socket.send(payload)
        }
        scheduleTimeout(id: id, token: token)
        // A task cancelled before it got here already ran `onCancel`, when nothing was registered yet.
        if Task.isCancelled {
          finishCall(id: id, token: token, with: .failure(CancellationError()))
        }
      }
    } onCancel: {
      finishCall(id: id, token: token, with: .failure(CancellationError()))
    }
  }

  private func scheduleTimeout(id: IDWrapper, token: UUID) {
    let (seconds, attoseconds) = requestTimeout.components
    let delay = Double(seconds) + Double(attoseconds) / 1e18
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) { [weak self] in
      self?.finishCall(id: id, token: token, with: .failure(SocketClientError.timeout))
    }
  }

  /// Resumes the call with `result` unless something else already did.
  private func finishCall(id: IDWrapper, token: UUID, with result: Result<any Sendable, any Error>) {
    let call = registry.write { registry -> Call? in
      guard let call = registry.calls[id], call.token == token else { return nil }
      registry.calls[id] = nil
      registry.queue.removeAll {
        if case .call(token) = $0.kind {
          return true
        }
        return false
      }
      return call
    }
    call?.continuation.resume(with: result)
  }

  // MARK: - Subscriptions

  private func subscribe(id: IDWrapper, payload: Data, publisherId: String?) throws -> Stream {
    let (stream, sendNow) = try registry.write { registry -> (Stream, Bool) in
      guard !registry.isClosed else { throw SocketClientError.noConnection }
      guard registry.calls[id] == nil else { throw SocketClientError.badFormat }

      let stream = publisherId.flatMap { registry.shared[$0] } ?? registry.confirming[id] ?? Stream()
      if let publisherId, registry.shared[publisherId] == nil {
        registry.shared[publisherId] = stream
      }
      registry.confirming[id] = stream
      guard !registry.isConnected else { return (stream, true) }
      registry.queue.append(Queued(kind: .subscription(id: id), payload: payload))
      return (stream, false)
    }
    if sendNow {
      socket.send(payload)
    }
    return stream
  }

  // MARK: - Socket events

  private func listen() {
    let events = socket.connect()
    let task = Task { [weak self] in
      for await event in events {
        guard let self else { return }
        handle(event)
      }
      // The socket ended the stream: it was disconnected or gave up reconnecting.
      self?.close()
    }
    listener.value = task
  }

  private func handle(_ event: MW.WebSocket.Event) {
    switch event {
    case .connected:
      Logger.debug(.socketNetworkClient, ">>> connected")
      connected()
    case .disconnected:
      Logger.debug(.socketNetworkClient, ">>> disconnected")
      disconnected()
    case .text(let text):
      guard let text else { return }
      receive(text)
    case .binary(let data):
      guard let data, let text = String(data: data, encoding: .utf8) else { return }
      receive(text)
    case .error(let error):
      Logger.debug(.socketNetworkClient, ">>> error: \(error.localizedDescription)")
    case .connectionError(let error):
      Logger.debug(.socketNetworkClient, ">>> error: \(error.localizedDescription)")
    case .viabilityDidChange, .ping, .pong:
      break
    }
  }

  /// Sends what waited for the connection, then tells shared streams that they can subscribe again.
  private func connected() {
    let (payloads, reconnected) = registry.write { registry -> ([Data], [Stream]) in
      registry.isConnected = true
      let payloads = registry.queue.map(\.payload)
      registry.queue.removeAll()
      // A stream whose subscribe request was just sent from the queue is subscribing again already.
      let subscribing = Set(registry.confirming.values)
      let reconnected = Set(registry.shared.values).subtracting(subscribing)
      return (payloads, Array(reconnected))
    }
    for payload in payloads {
      socket.send(payload)
    }
    for stream in reconnected {
      stream.yield(.failure(SocketClientError.connected))
    }
  }

  /// Fails the calls sent on the lost connection and tells every subscription stream that it ended.
  private func disconnected() {
    let (calls, streams) = registry.write { registry -> ([Call], Set<Stream>) in
      registry.isConnected = false
      // Calls and subscriptions still in the queue were never sent, so they wait for the next connection.
      var queuedCalls = Set<UUID>()
      var queuedSubscriptions = Set<IDWrapper>()
      for queued in registry.queue {
        switch queued.kind {
        case .call(let token):        queuedCalls.insert(token)
        case .subscription(let id):   queuedSubscriptions.insert(id)
        case .message:                break
        }
      }

      let lost = registry.calls.filter { !queuedCalls.contains($0.value.token) }
      for id in lost.keys {
        registry.calls[id] = nil
      }
      let streams = Set(registry.subscriptions.values)
        .union(registry.confirming.filter { !queuedSubscriptions.contains($0.key) }.values)
        .union(registry.shared.values)
      registry.subscriptions.removeAll()
      registry.confirming = registry.confirming.filter { queuedSubscriptions.contains($0.key) }
      return (Array(lost.values), streams)
    }
    for call in calls {
      call.continuation.resume(throwing: SocketClientError.noConnection)
    }
    for stream in streams {
      stream.yield(.failure(SocketClientError.noConnection))
    }
  }

  /// Ends everything for good. Does nothing the second time.
  private func close() {
    let (calls, streams) = registry.write { registry -> ([Call], Set<Stream>) in
      guard !registry.isClosed else { return ([], []) }
      registry.isClosed = true
      registry.isConnected = false
      let calls = Array(registry.calls.values)
      let streams = Set(registry.subscriptions.values)
        .union(registry.confirming.values)
        .union(registry.shared.values)
      registry = Registry(isClosed: true)
      return (calls, streams)
    }
    for call in calls {
      call.continuation.resume(throwing: SocketClientError.noConnection)
    }
    for stream in streams {
      stream.yield(.failure(SocketClientError.noConnection))
      stream.finish()
    }
  }

  /// Routes a message to the call or subscription it belongs to.
  private func receive(_ text: String) {
    Logger.debug(.socketNetworkClient, LogBlock.make("New websocket message", [
      "Message": text,
    ]))
    let id: IDWrapper?
    let subscriptionId: IDWrapper?
    let data: Data
    do {
      (id, subscriptionId, data) = try dataBuilder.unwrap(response: text)
    } catch {
      Logger.debug(.socketNetworkClient, LogBlock.make("New websocket task error", [
        "Error": "\(error)",
      ]))
      return
    }

    enum Route {
      case call(Call)
      case stream(Stream)
      case none
    }
    let route = registry.write { registry -> Route in
      if let id {
        // A response: to a call, or the confirmation of a subscription.
        if let call = registry.calls.removeValue(forKey: id) {
          return .call(call)
        }
        if let stream = registry.confirming.removeValue(forKey: id) {
          if let subscriptionId {
            registry.subscriptions[subscriptionId] = stream
          }
          return .stream(stream)
        }
        return .none
      }
      // A notification of a subscription.
      if let subscriptionId, let stream = registry.subscriptions[subscriptionId] {
        return .stream(stream)
      }
      return .none
    }

    let response = RESTResponse(nil, data: data, statusCode: 200)
    switch route {
    case .call(let call):
      call.continuation.resume(returning: response)
    case .stream(let stream):
      stream.yield(.success(response))
    case .none:
      Logger.debug(.socketNetworkClient, "Message for nobody", metadata: [
        "id": "\(String(describing: id))",
        "subscriptionId": "\(String(describing: subscriptionId))",
      ])
    }
  }
}
