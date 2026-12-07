//
//  WebSocket.swift
//
//
//  Created by Mikhail Nikanorov on 2/21/24.
//

import Foundation
import mew_wallet_ios_extensions
import mew_wallet_ios_logger
import Network

/// A WebSocket connection, secure (wss) or not (ws), shared by any number of consumers.
///
/// Every `connect()` call returns a new stream of events. The first one opens the connection, and when the last one
/// ends the connection closes with `.goingAway`. `disconnect()` closes it and ends every stream. The instance can be
/// connected again afterwards.
///
/// When the connection is lost, the streams get `.disconnected` (if `.connected` was sent) and stay open: with a
/// `reconnectDelay` the socket waits for the endpoint to be reachable and connects again, otherwise the streams end.
/// A TLS failure is reported as `.error` and is not retried until the next `connect()`.
///
/// Everything that changes lives on `queue`, which is also the queue of the `NWConnection`, so the connection's
/// callbacks, sends, and the ping timer never race each other.
public extension MW {
  final class WebSocket: Sendable {
    private let id = UUID()

    private let _state = ThreadSafe<State>(.disconnected)

    /// The current state of the connection.
    public var state: State { _state.value }

    private let configuration: MW.WebSocket.Configuration
    private let endpoint: NWEndpoint
    private let parameters: NWParameters
    /// Options for the `Connectivity` that each reconnect waits on.
    private let connectivityOptions: [NWProtocolOptions]
    private let queue = DispatchQueue(label: "mew-wallet-ios-networking-websocket.connection", qos: .utility)

    /// The streams returned by `connect()`. Guarded by a lock, because `connect()` registers them on the caller's thread.
    private let consumers = ThreadSafe<[UUID: AsyncStream<Event>.Continuation]>([:])

    // MARK: Confined to `queue`

    /// The current connection: the one being opened, open, or `nil` between attempts.
    private nonisolated(unsafe) var connection: NWConnection?
    /// Increased whenever `connection` is replaced or dropped, so callbacks of an older connection are ignored.
    private nonisolated(unsafe) var generation = 0
    /// Whether consumers got `.connected` for the current connection and still wait for `.disconnected`.
    private nonisolated(unsafe) var announced = false
    /// Waits for connectivity before the next attempt.
    private nonisolated(unsafe) var reconnectTask: Task<Void, Never>?
    private nonisolated(unsafe) var pingTimer: (any DispatchSourceTimer)?
    /// Pings sent since anything was last received. The connection counts as lost after `maxUnansweredPings`.
    private nonisolated(unsafe) var unansweredPings = 0
    /// `send(_:) async` calls waiting for their data to be processed.
    private nonisolated(unsafe) var pendingSends: [UUID: CheckedContinuation<Void, any Error>] = [:]

    private static let maxUnansweredPings = 3

    // MARK: - Lifecycle

    /// Initializes a `WebSocket` connection using a URL and optional headers.
    /// - Parameters:
    ///   - url: The URL for the WebSocket connection.
    ///   - headers: Additional headers to include in the WebSocket handshake.
    ///   - configuration: Configuration settings for the WebSocket connection.
    public convenience init(
      url: URL,
      headers: [(name: String, value: String)],
      configuration: MW.WebSocket.Configuration = .default
    ) throws {
      let webSocketOptions = NWProtocolWebSocket.Options(.version13)
      let connectivityOptions = NWProtocolWebSocket.Options(.version13)
      if !headers.isEmpty {
        webSocketOptions.setAdditionalHeaders(headers)
      }

      try self.init(
        url: url,
        options: ([webSocketOptions], [connectivityOptions]),
        configuration: configuration
      )
    }

    /// Initializes a `WebSocket` connection using a URL, optional protocol options for WebSocket and connectivity, and configuration.
    /// - Parameters:
    ///   - url: The URL for the WebSocket connection.
    ///   - options: Optional protocol options for customizing the WebSocket and connectivity protocols.
    ///   - configuration: Configuration settings for the WebSocket connection.
    public convenience init(
      url: URL,
      options: (webSocket: [NWProtocolOptions], connectivity: [NWProtocolOptions])? = nil,
      configuration: MW.WebSocket.Configuration = .default
    ) throws {
      try self.init(endpoint: .url(url), options: options, configuration: configuration)
    }

    /// Initializes a `WebSocket` connection with detailed configuration including endpoint, protocol options, and connection settings.
    /// - Parameters:
    ///   - endpoint: The network endpoint (URL or host and port) to connect to.
    ///   - options: Optional tuple containing arrays of `NWProtocolOptions` for WebSocket and connectivity configuration.
    ///   - configuration: Configuration settings for the WebSocket connection, defining behavior like ping intervals, TLS settings, and more.
    public init(
      endpoint: NWEndpoint,
      options: (webSocket: [NWProtocolOptions], connectivity: [NWProtocolOptions])? = nil,
      configuration: MW.WebSocket.Configuration = .default
    ) throws {
      self.endpoint = endpoint
      self.configuration = configuration
      parameters = MW.WebSocket.makeParameters(endpoint: endpoint, options: options?.webSocket ?? [], configuration: configuration, skipHandshake: false)
      connectivityOptions = options?.connectivity ?? []

      Logger.trace(.webSocket, "Initialized", metadata: [
        "endpoint": "\(endpoint)",
        "parameters": "\(parameters)",
        "configuration": "\(configuration)",
        "id": "\(id)",
      ])
    }

    deinit {
      // Every block that touches the confined state holds `self`, so nothing else runs here now.
      reconnectTask?.cancel()
      pingTimer?.cancel()
      connection?.cancel()
      for continuation in pendingSends.values {
        continuation.resume(throwing: ConnectionError.notReachable)
      }
      let consumers = consumers.write { consumers in
        defer { consumers.removeAll() }
        return Array(consumers.values)
      }
      for consumer in consumers {
        consumer.finish()
      }
      Logger.trace(.webSocket, "Deinit", metadata: [
        "endpoint": "\(endpoint)",
        "id": "\(id)",
      ])
    }

    // MARK: - Connect

    /// Returns a new stream of events and opens the connection unless it is already open or opening.
    ///
    /// A stream that starts while the connection is open does not get `.connected`. Ending the last stream closes the
    /// connection.
    public func connect() -> AsyncStream<Event> {
      let (stream, continuation) = AsyncStream.makeStream(of: Event.self)
      let consumer = UUID()
      continuation.onTermination = { [weak self] _ in
        self?.remove(consumer: consumer)
      }

      _state.write { state in
        if state == .disconnected {
          state = .pending
        }
      }
      consumers.write { $0[consumer] = continuation }
      Logger.trace(.webSocket, "New consumer", metadata: [
        "endpoint": "\(endpoint)",
        "consumer": "\(consumer)",
        "id": "\(id)",
      ])

      queue.async { [self] in
        connectIfNeeded()
      }
      return stream
    }

    // MARK: - Send

    /// Sends a text message and waits until the connection has processed it.
    /// - Throws: `ConnectionError.notReachable` when the socket is not connected, or the `NWError` of the send.
    public func send(_ message: String) async throws {
      try await send(data: message.data(using: .utf8), opcode: .text)
    }

    /// Sends a text message without waiting for the result.
    public func send(_ message: String) {
      send(data: message.data(using: .utf8), opcode: .text)
    }

    /// Sends a binary message and waits until the connection has processed it.
    /// - Throws: `ConnectionError.notReachable` when the socket is not connected, or the `NWError` of the send.
    public func send(_ data: Data) async throws {
      try await send(data: data, opcode: .binary)
    }

    /// Sends a binary message without waiting for the result.
    public func send(_ data: Data) {
      send(data: data, opcode: .binary)
    }

    /// Sends a ping. The server's answer arrives as `.pong`.
    public func ping() {
      queue.async { [self] in
        sendPing()
      }
    }

    /// Sends a pong, for configurations that do not answer pings automatically.
    public func pong() {
      send(data: nil, opcode: .pong)
    }

    // MARK: - Disconnect

    /// Closes the connection with `closeCode` and ends every stream returned by `connect()`.
    ///
    /// The streams get `.disconnected` first when they got `.connected`.
    public func disconnect(_ closeCode: NWProtocolWebSocket.CloseCode = .protocolCode(.normalClosure)) {
      queue.async { [self] in
        close(with: closeCode)
      }
    }

    // MARK: - Private: sending

    private func send(data: Data?, opcode: NWProtocolWebSocket.Opcode) async throws {
      let context = Self.context(for: NWProtocolWebSocket.Metadata(opcode: opcode))
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
        queue.async { [self] in
          guard announced, let connection else {
            continuation.resume(throwing: ConnectionError.notReachable)
            return
          }
          let request = UUID()
          pendingSends[request] = continuation
          // The completion runs on `queue`. Losing the connection resumes the pending sends instead, so whichever
          // comes first takes the continuation out and the other finds nothing.
          connection.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { [weak self] error in
            guard let continuation = self?.pendingSends.removeValue(forKey: request) else { return }
            if let error {
              continuation.resume(throwing: error)
            } else {
              continuation.resume()
            }
          })
        }
      }
    }

    private func send(data: Data?, opcode: NWProtocolWebSocket.Opcode) {
      let context = Self.context(for: NWProtocolWebSocket.Metadata(opcode: opcode))
      queue.async { [self] in
        connection?.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
      }
    }

    /// Runs on `queue`.
    private func sendPing() {
      guard let connection else { return }
      let metadata = NWProtocolWebSocket.Metadata(opcode: .ping)
      let generation = generation
      metadata.setPongHandler(queue) { [weak self] error in
        guard let self, error == nil, self.generation == generation else { return }
        unansweredPings = 0
        broadcast(.pong)
      }
      connection.send(content: nil, contentContext: Self.context(for: metadata), isComplete: true, completion: .contentProcessed { _ in })
    }

    private static func context(for metadata: NWProtocolWebSocket.Metadata) -> NWConnection.ContentContext {
      NWConnection.ContentContext(identifier: "\(metadata.opcode)", metadata: [metadata])
    }

    // MARK: - Private: consumers

    private func broadcast(_ event: Event) {
      let consumers = consumers.read { Array($0.values) }
      for consumer in consumers {
        consumer.yield(event)
      }
    }

    private func remove(consumer: UUID) {
      let isEmpty = consumers.write { consumers in
        consumers.removeValue(forKey: consumer)
        return consumers.isEmpty
      }
      Logger.trace(.webSocket, "Consumer removed", metadata: [
        "endpoint": "\(endpoint)",
        "consumer": "\(consumer)",
        "id": "\(id)",
      ])
      guard isEmpty else { return }
      queue.async { [weak self] in
        self?.closeIfUnused()
      }
    }

    /// Ends every stream, sending `.disconnected` first when `announced`. Runs on `queue`.
    private func finishConsumers() {
      let consumers = consumers.write { consumers in
        defer { consumers.removeAll() }
        return Array(consumers.values)
      }
      for consumer in consumers {
        if announced {
          consumer.yield(.disconnected)
        }
        consumer.finish()
      }
      announced = false
    }

    // MARK: - Private: connection

    /// Opens a connection when somebody listens and nothing is open, opening, or waiting to reconnect. Runs on `queue`.
    private func connectIfNeeded() {
      guard connection == nil, reconnectTask == nil else { return }
      guard !consumers.value.isEmpty else {
        // Every stream ended before the connection started.
        _state.value = .disconnected
        return
      }
      openConnection()
    }

    /// Runs on `queue`.
    private func openConnection() {
      generation += 1
      let generation = generation
      let connection = NWConnection(to: endpoint, using: parameters)
      connection.stateUpdateHandler = { [weak self] state in
        self?.connectionChanged(to: state, generation: generation)
      }
      connection.viabilityUpdateHandler = { [weak self] isViable in
        guard let self, self.generation == generation else { return }
        Logger.trace(.webSocket, "Viability changed", metadata: [
          "endpoint": "\(endpoint)",
          "viable": "\(isViable)",
          "id": "\(id)",
        ])
        broadcast(.viabilityDidChange(isViable))
      }
      connection.betterPathUpdateHandler = { [weak self] isAvailable in
        guard let self else { return }
        Logger.trace(.webSocket, "Better path availability changed", metadata: [
          "endpoint": "\(endpoint)",
          "available": "\(isAvailable)",
          "id": "\(id)",
        ])
      }
      self.connection = connection
      _state.value = .pending
      connection.start(queue: queue)
    }

    /// Runs on `queue`.
    private func connectionChanged(to state: NWConnection.State, generation: Int) {
      guard generation == self.generation else { return }
      Logger.trace(.webSocket, "Connection state changed", metadata: [
        "endpoint": "\(endpoint)",
        "state": "\(state)",
        "id": "\(id)",
      ])

      switch state {
      case .ready:
        guard let connection else { return }
        _state.value = .connected
        announced = true
        broadcast(.connected)
        startPingTimer()
        receive(on: connection, generation: generation)
      case .waiting(let error), .failed(let error):
        connectionLost(error: error)
      case .cancelled:
        // Only somebody else can cancel it: this type stops listening to a connection before cancelling it.
        connectionLost(error: nil)
      default:
        break
      }
    }

    /// Drops the current connection after a failure, then reconnects or ends the streams. Runs on `queue`.
    private func connectionLost(error: NWError?) {
      guard let connection = drop() else { return }
      connection.cancel()

      if let error, Self.isReported(error) {
        Logger.error(.webSocket, "Connection failed", metadata: [
          "endpoint": "\(endpoint)",
          "error": "\(error)",
          "id": "\(id)",
        ])
        broadcast(.error(error))
      } else {
        Logger.notice(.webSocket, "Connection lost", metadata: [
          "endpoint": "\(endpoint)",
          "error": "\(String(describing: error))",
          "id": "\(id)",
        ])
      }
      if announced {
        announced = false
        broadcast(.disconnected)
      }

      if case .tls = error {
        // Another attempt would fail the same way. The next `connect()` tries again.
        _state.value = .pending
      } else if configuration.reconnectDelay != nil {
        _state.value = .pending
        scheduleReconnect()
      } else {
        _state.value = .disconnected
        finishConsumers()
      }
    }

    /// Closes the connection on purpose and ends the streams. Runs on `queue`.
    private func close(with closeCode: NWProtocolWebSocket.CloseCode) {
      Logger.trace(.webSocket, "Close", metadata: [
        "endpoint": "\(endpoint)",
        "code": "\(closeCode)",
        "id": "\(id)",
      ])
      let wasOpen = announced
      let connection = drop()
      reconnectTask?.cancel()
      reconnectTask = nil
      _state.value = .disconnected
      finishConsumers()

      guard let connection else { return }
      guard wasOpen else {
        connection.cancel()
        return
      }
      // Give the close frame a second to go out before the connection goes away.
      let metadata = NWProtocolWebSocket.Metadata(opcode: .close)
      metadata.closeCode = closeCode
      connection.send(content: nil, contentContext: Self.context(for: metadata), isComplete: true, completion: .contentProcessed { _ in
        connection.cancel()
      })
      queue.asyncAfter(deadline: .now() + 1) {
        connection.cancel()
      }
    }

    /// Closes the connection when the last stream ended and nobody new arrived since. Runs on `queue`.
    private func closeIfUnused() {
      guard consumers.value.isEmpty, connection != nil || reconnectTask != nil || _state.value != .disconnected else { return }
      close(with: .protocolCode(.goingAway))
    }

    /// Stops listening to the current connection and fails the sends waiting on it. Runs on `queue`.
    /// - Returns: The connection, which the caller cancels.
    private func drop() -> NWConnection? {
      generation += 1
      stopPingTimer()
      let pending = pendingSends.values
      pendingSends.removeAll()
      for continuation in pending {
        continuation.resume(throwing: ConnectionError.notReachable)
      }
      defer { connection = nil }
      return connection
    }

    /// Runs on `queue`.
    ///
    /// Every reconnect waits on its own `Connectivity`, so a cancelled wait that has not ended yet cannot make the next
    /// one fail with `.invalid`.
    private func scheduleReconnect() {
      let generation = generation
      let endpoint = endpoint
      let options = connectivityOptions
      let configuration = configuration
      reconnectTask = Task { [weak self] in
        do {
          let connectivity = try Connectivity(endpoint: endpoint, options: options, configuration: configuration)
          try await connectivity.waitForConnectivity()
          try await Task.sleep(for: .milliseconds(500))
        } catch {
          Logger.notice(.webSocket, "Reconnect stopped", metadata: ["error": "\(error)"])
          return
        }
        guard let self else { return }
        queue.async { [self] in
          guard self.generation == generation, reconnectTask != nil else { return }
          reconnectTask = nil
          connectIfNeeded()
        }
      }
    }

    /// Whether `error` goes to the streams as `.error`. Errors that only mean the connection is gone do not.
    private static func isReported(_ error: NWError) -> Bool {
      guard case .posix(let code) = error else { return true }
      switch code {
      case .ECONNREFUSED, .ETIMEDOUT, .ENOTCONN, .ENETDOWN, .ECONNABORTED, .ECONNRESET, .ECANCELED:
        return false
      default:
        return true
      }
    }

    // MARK: - Private: receiving

    /// Receives messages from `connection` until it fails or another connection replaces it. Runs on `queue`.
    private func receive(on connection: NWConnection, generation: Int) {
      connection.receiveMessage { [weak self] content, context, _, error in
        guard let self, self.generation == generation else { return }
        if let error {
          connectionLost(error: error)
          return
        }
        guard let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata else {
          if content == nil {
            // Nothing and no error: the server closed its side.
            connectionLost(error: nil)
          } else {
            receive(on: connection, generation: generation)
          }
          return
        }

        unansweredPings = 0
        switch metadata.opcode {
        case .text:
          let text = content.map { String(data: $0, encoding: .utf8) ?? "" }
          Logger.trace(.webSocket, "Incoming text", metadata: [
            "endpoint": "\(endpoint)",
            "size": "\(content?.count ?? .zero)",
            "id": "\(id)",
          ])
          broadcast(.text(text))
        case .binary:
          Logger.trace(.webSocket, "Incoming binary", metadata: [
            "endpoint": "\(endpoint)",
            "size": "\(content?.count ?? .zero)",
            "id": "\(id)",
          ])
          broadcast(.binary(content ?? Data()))
        case .ping:
          broadcast(.ping)
        case .pong:
          broadcast(.pong)
        case .close:
          Logger.notice(.webSocket, "Closed by server", metadata: [
            "endpoint": "\(endpoint)",
            "code": "\(metadata.closeCode)",
            "id": "\(id)",
          ])
          connectionLost(error: nil)
          return
        case .cont:
          break
        @unknown default:
          break
        }
        receive(on: connection, generation: generation)
      }
    }

    // MARK: - Private: ping

    /// Runs on `queue`.
    private func startPingTimer() {
      stopPingTimer()
      guard let interval = configuration.pingInterval, interval > 0 else { return }
      let timer = DispatchSource.makeTimerSource(queue: queue)
      timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(100))
      timer.setEventHandler { [weak self] in
        self?.pingTimerFired()
      }
      timer.resume()
      pingTimer = timer
    }

    /// Runs on `queue`.
    private func stopPingTimer() {
      pingTimer?.cancel()
      pingTimer = nil
      unansweredPings = 0
    }

    /// Runs on `queue`.
    private func pingTimerFired() {
      guard announced else { return }
      guard unansweredPings < Self.maxUnansweredPings else {
        Logger.notice(.webSocket, "No answer to pings", metadata: [
          "endpoint": "\(endpoint)",
          "pings": "\(unansweredPings)",
          "id": "\(id)",
        ])
        connectionLost(error: nil)
        return
      }
      unansweredPings += 1
      sendPing()
    }
  }
}
