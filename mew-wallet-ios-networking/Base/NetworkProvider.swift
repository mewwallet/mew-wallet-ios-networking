import Foundation
import mew_wallet_ios_extensions
import mew_wallet_ios_logger
import mew_wallet_ios_networking_websocket
import os

private enum Static {
  static let maxRetryAttempts = 3
}

public final class NetworkProvider<API: APINetworkPath>: GenericNetworkProvider, Sendable {
  public typealias APIPATH = API

  let uuid = UUID()
  private let _workTask = ThreadSafe<Task<Void, Never>?>(nil)
  private let _reconnectTask = ThreadSafe<Task<Void, Never>?>(nil)

  // MARK: - NetworkProvider

  public let configuration: Configuration

  /// The JSON-RPC socket client: the `SocketNetworkClient` transport of the configuration, created on first use.
  private func socketNetworkClient() throws -> SocketNetworkClient {
    try configuration.transport(SocketNetworkClient.self)
  }

  private let _newHeadsSubscriptionId = ThreadSafe<String?>(nil)
  public var newHeadsSubscriptionId: String? { _newHeadsSubscriptionId.value }
  /// Whether the connection dropped while a subscription was active, so it is renewed after the socket reconnects.
  private let _resubscribeOnReconnect = ThreadSafe(false)

  public init(with configuration: Configuration) {
    self.configuration = configuration
  }

  deinit {
    // The configuration can outlive the provider, and the socket must not.
    configuration.existingTransport(SocketNetworkClient.self)?.disconnect()
    _workTask.value?.cancel()
    _reconnectTask.value?.cancel()
  }

  // MARK: - Public

  public func call<R>(_ api: APIPATH) throws -> APITask<R> {
    guard api.isSocket else {
      return try api.task(configuration, provider: self)
    }
    do {
      return try api.taskDrySubscriptionResult(from: newHeadsSubscriptionId, provider: self)
    } catch {
      return try api.task(configuration, socketClient: socketNetworkClient(), provider: self)
    }
  }

  // MARK: - GenericNetworkProvider

  public func postProcess<R>(task: APITask<R>, result: R) {
    guard let publisher = result as? BroadcastAsyncStream<Result<(any Sendable)?, Error>> else { return }
    // The path, not the task: callers usually drop the task once `execute()` returns.
    let path = task.path

    _workTask.write { [weak self] workTask in
      guard workTask == nil else { return }

      workTask = Task { [weak self] in
        defer { self?._workTask.value = nil }
        for await value in publisher {
          guard !Task.isCancelled else { return }
          do {
            let result = try value.get()
            guard let id = try path.taskSubscriptionId(result: result) else { continue }
            self?._newHeadsSubscriptionId.write { current in
              if current == nil {
                current = id
              }
            }
          } catch SocketClientError.noConnection {
            // The server forgets subscriptions with the connection.
            if self?._newHeadsSubscriptionId.write({ id in defer { id = nil }; return id }) != nil {
              self?._resubscribeOnReconnect.value = true
            }
          } catch SocketClientError.connected {
            let resubscribe = self?._resubscribeOnReconnect.write { value in
              defer { value = false }
              return value
            } ?? false
            if resubscribe {
              self?.reconnectSubscription(path: path, resultType: R.self)
            }
          } catch {
            continue
          }
        }
      }
    }
  }

  private func reconnectSubscription<R: Sendable>(path: any APINetworkPath, resultType: R.Type, retryAttempt: Int = 0) {
    guard retryAttempt < Static.maxRetryAttempts else { return }

    _reconnectTask.write { [weak self] workTask in
      workTask?.cancel()
      workTask = Task { [weak self] in
        guard let self else { return }

        do {
          let task: APITask<R> = try path.task(configuration, socketClient: socketNetworkClient(), provider: self)
          _ = try await task.execute()
        } catch {
          do {
            try await Task.sleep(for: .seconds(1))
          } catch {
            return // Cancelled: a newer reconnect replaced this one.
          }
          reconnectSubscription(path: path, resultType: R.self, retryAttempt: retryAttempt + 1)
        }
      }
    }
  }
}
