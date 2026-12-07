//
//  WebSocket+Connectivity.swift
//
//
//  Created by Mikhail Nikanorov on 2/22/24.
//

import Foundation
import mew_wallet_ios_extensions
import mew_wallet_ios_logger
import Network
import os

extension MW.WebSocket.Connectivity {
  enum Error: Swift.Error {
    case cancelled
    case failed
    case invalid
    case tls
  }
}

extension MW.WebSocket.Connectivity {
  enum State {
    case idle
    case waiting
  }
}

extension MW.WebSocket {
  /// Waits until a WebSocket endpoint is reachable.
  ///
  /// `waitForConnectivity()` probes the endpoint with a connection that skips the WebSocket handshake. When the endpoint
  /// is not reachable, it probes again after `reconnectDelay` until it is, or fails at once when the delay is `nil`.
  public final class Connectivity: Sendable {
    /// Everything that changes, guarded by one lock.
    private struct Status {
      var state: State = .idle
      var continuation: CheckedContinuation<Void, any Swift.Error>?
      var probe: NWConnection?
      /// Increased for every probe, so callbacks of an older probe are ignored.
      var generation = 0
      var retry: DispatchWorkItem?
    }

    private let status = ThreadSafe(Status())

    /// Whether a `waitForConnectivity()` call is in progress.
    var state: State {
      status.value.state
    }

    private let configuration: MW.WebSocket.Configuration
    private let endpoint: NWEndpoint
    private let parameters: NWParameters
    private let queue = DispatchQueue(label: "mew-wallet-ios-networking-websocket.connectivity", qos: .utility)

    /// Sets up connectivity checks for `url`, adding `headers` to the WebSocket options.
    /// - Parameters:
    ///   - url: The URL of the WebSocket connection to monitor.
    ///   - headers: Extra headers for connection
    ///   - options: `WebSocket` protocol options; new ones are created when `nil`
    ///   - configuration: `WebSocket.Configuration` with connection settings
    public convenience init(url: URL, headers: [(name: String, value: String)], options: NWProtocolWebSocket.Options? = nil, configuration: MW.WebSocket.Configuration = .default) throws {
      let options = options ?? NWProtocolWebSocket.Options()
      if !headers.isEmpty {
        options.setAdditionalHeaders(headers)
      }
      try self.init(url: url, options: [options], configuration: configuration)
    }

    /// Sets up connectivity checks for `url`.
    /// - Parameters:
    ///   - url: The URL of the WebSocket connection to monitor.
    ///   - options: TLS, TCP, and `WebSocket` protocol options to use instead of new ones
    ///   - configuration: `WebSocket.Configuration` with connection settings
    public convenience init(url: URL, options: [NWProtocolOptions] = [], configuration: MW.WebSocket.Configuration = .default) throws {
      try self.init(endpoint: .url(url), options: options, configuration: configuration)
    }

    /// Sets up connectivity checks for `endpoint`.
    /// - Parameters:
    ///   - endpoint: The `NWEndpoint` of the WebSocket connection to monitor.
    ///   - options: TLS, TCP, and `WebSocket` protocol options to use instead of new ones
    ///   - configuration: `WebSocket.Configuration` with connection settings
    public init(endpoint: NWEndpoint, options: [NWProtocolOptions] = [], configuration: MW.WebSocket.Configuration = .default) throws {
      self.configuration = configuration
      self.endpoint = endpoint
      parameters = MW.WebSocket.makeParameters(endpoint: endpoint, options: options, configuration: configuration, skipHandshake: true)
      Logger.trace(.connectivity, "Initialized", metadata: [
        "endpoint": "\(endpoint)",
        "configuration": "\(configuration)",
      ])
    }

    deinit {
      // Nobody can call `cancel()` any more, so a waiting caller must not hang.
      let (continuation, probe, retry) = status.write { status in
        defer {
          status.continuation = nil
          status.probe = nil
          status.retry = nil
        }
        return (status.continuation, status.probe, status.retry)
      }
      retry?.cancel()
      probe?.cancel()
      continuation?.resume(throwing: Error.cancelled)
    }

    /// Waits until the endpoint is reachable.
    ///
    /// Throws:
    /// - `Error.cancelled`: `cancel()` was called, or the calling task was cancelled.
    /// - `Error.failed`: the endpoint is not reachable and `reconnectDelay` is `nil`.
    /// - `Error.tls`: the TLS handshake failed, which another attempt would not fix.
    /// - `Error.invalid`: another call is already waiting.
    public func waitForConnectivity() async throws {
      Logger.debug(.connectivity, "Waits for connectivity", metadata: ["endpoint": "\(endpoint)"])
      try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Swift.Error>) in
          let started = status.write { status in
            guard status.continuation == nil else { return false }
            status.continuation = continuation
            status.state = .waiting
            return true
          }
          guard started else {
            continuation.resume(throwing: Error.invalid)
            return
          }
          // A task cancelled before it got here already ran `onCancel`, when nothing was waiting yet.
          guard !Task.isCancelled else {
            finish(with: .failure(Error.cancelled))
            return
          }
          queue.async { [self] in
            startProbe()
          }
        }
      } onCancel: {
        cancel()
      }
      Logger.debug(.connectivity, "Connectivity reached", metadata: ["endpoint": "\(endpoint)"])
    }

    /// Ends the current `waitForConnectivity()` call with `Error.cancelled`.
    public func cancel() {
      Logger.debug(.connectivity, "Cancelled", metadata: ["endpoint": "\(endpoint)"])
      finish(with: .failure(Error.cancelled))
    }

    // MARK: - Private

    /// Opens a new probe connection, replacing the previous one. Runs on `queue`.
    private func startProbe() {
      let probe = NWConnection(to: endpoint, using: parameters)
      let generation: Int? = status.write { status in
        guard status.continuation != nil else { return nil }
        status.generation += 1
        status.probe?.cancel()
        status.probe = probe
        status.retry = nil
        return status.generation
      }
      guard let generation else { return }

      probe.stateUpdateHandler = { [weak self] state in
        self?.probeChanged(to: state, generation: generation)
      }
      probe.start(queue: queue)
    }

    /// Runs on `queue`.
    private func probeChanged(to state: NWConnection.State, generation: Int) {
      guard status.read({ $0.generation == generation && $0.continuation != nil }) else { return }
      Logger.debug(.connectivity, "State changed", metadata: [
        "endpoint": "\(endpoint)",
        "state": "\(state)",
      ])

      switch state {
      case .ready:
        finish(with: .success(()))
      case .waiting(let error), .failed(let error):
        if case .tls = error {
          finish(with: .failure(Error.tls))
        } else if let delay = configuration.reconnectDelay {
          scheduleRetry(after: delay, generation: generation)
        } else {
          finish(with: .failure(Error.failed))
        }
      default:
        break
      }
    }

    /// Probes again after `delay` nanoseconds, unless the wait ended or another probe started. Runs on `queue`.
    private func scheduleRetry(after delay: UInt64, generation: Int) {
      let retry = DispatchWorkItem { [weak self] in
        guard let self, status.read({ $0.generation == generation && $0.continuation != nil }) else { return }
        startProbe()
      }
      let previous = status.write { status in
        defer { status.retry = retry }
        return status.retry
      }
      previous?.cancel()
      queue.asyncAfter(deadline: .now() + .nanoseconds(Int(clamping: delay)), execute: retry)
    }

    /// Ends the wait with `result` and stops probing. Does nothing when no call is waiting.
    private func finish(with result: Result<Void, any Swift.Error>) {
      let (continuation, probe, retry) = status.write { status in
        defer {
          status.continuation = nil
          status.probe = nil
          status.retry = nil
          status.state = .idle
        }
        return (status.continuation, status.probe, status.retry)
      }
      retry?.cancel()
      probe?.cancel()
      continuation?.resume(with: result)
    }
  }
}
