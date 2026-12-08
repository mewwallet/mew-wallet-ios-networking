//
//  NetworkProvider+Configuration.swift
//
//
//  Created by Mikhail Nikanorov on 3/6/24.
//

import Foundation
import mew_wallet_ios_extensions
import mew_wallet_ios_networking_websocket

extension NetworkProvider {
  public final class Configuration: Sendable {
    private let _baseURL = ThreadSafe<URL?>(nil)
    public var baseURL: URL? { _baseURL.value }

    private let _headers = ThreadSafe<Headers>([:])
    public var headers: Headers { _headers.value }

    private let _bodyTransformer = ThreadSafe<any BodyTransformer>(JSONTransformer())
    public var bodyTransformer: any BodyTransformer { _bodyTransformer.value }

    /// The client that sends REST requests. `RESTClient` over `URLSession.shared` unless set, for
    /// example to a mock in tests. Paths read it when they build a request.
    private let _client = ThreadSafe<any NetworkClient>(RESTClient(session: .shared))
    public var client: any NetworkClient { _client.value }

    /// A transport as registered, then as created on first use.
    private enum Transport: Sendable {
      case factory(@Sendable (Configuration) throws -> any Sendable)
      case instance(any Sendable)
    }

    /// Starts with the provider's own JSON-RPC socket client, which a registration can replace.
    private let _transports = ThreadSafe<[ObjectIdentifier: Transport]>([
      ObjectIdentifier(SocketNetworkClient.self): .factory { configuration in
        guard let baseURL = configuration.baseURL else { throw APINetworkPathError.badConfiguration }
        return SocketNetworkClient(url: baseURL, headers: configuration.headers, dataBuilder: SocketDataBuilderImpl())
      },
    ])
    /// Held while a transport is created, so each is created once. Recursive, so a factory can resolve another
    /// transport.
    private let creation = NSRecursiveLock()

    // MARK: - Configuration

    public func baseURL(_ url: URL) {
      _baseURL.value = url
    }

    public func headers(_ headers: Headers) {
      _headers.value = headers
    }

    public func bodyTransformer(_ transformer: any BodyTransformer) {
      _bodyTransformer.value = transformer
    }

    public func client(_ client: any NetworkClient) {
      _client.value = client
    }

    // MARK: - Transports

    /// Registers how to create the transport of type `T`: anything a path needs besides the REST `client`, such as a
    /// `SocketChannelClient` or a client of another protocol.
    ///
    /// `make` runs once, on the first `transport(_:)` call for `T`, with this configuration, so it can read `baseURL`
    /// and `headers` as they are by then, and resolve other transports. The instance lives as long as the
    /// configuration, which is as long as its provider. Registering `T` again replaces the factory and drops the
    /// instance made by the old one.
    ///
    /// `SocketNetworkClient` is registered from the start: the JSON-RPC client that paths with `isSocket` get,
    /// connected to `baseURL` with `headers`. Register it again for another URL, data builder, or configuration.
    public func transport<T: Sendable>(_ type: T.Type = T.self, _ make: @escaping @Sendable (Configuration) throws -> T) {
      _transports.write { $0[ObjectIdentifier(type)] = .factory(make) }
    }

    /// The transport of type `T`, created on the first call and shared by every path after that.
    /// - Throws: `APINetworkPathError.badConfiguration` when no transport of this type is registered, or the error
    ///   of its factory.
    public func transport<T: Sendable>(_ type: T.Type = T.self) throws -> T {
      if let existing: T = existingTransport() {
        return existing
      }
      creation.lock()
      defer { creation.unlock() }

      let key = ObjectIdentifier(type)
      switch _transports.value[key] {
      case .instance(let instance as T):
        // Another caller created it while this one waited.
        return instance
      case .factory(let make):
        guard let made = try make(self) as? T else {
          throw APINetworkPathError.badConfiguration
        }
        _transports.write { transports in
          // Unless the type was registered again meanwhile: then the new factory makes the next one.
          if case .factory = transports[key] {
            transports[key] = .instance(made)
          }
        }
        return made
      case .instance, .none:
        throw APINetworkPathError.badConfiguration
      }
    }

    /// The transport of type `T` when it was created already, without creating it.
    func existingTransport<T: Sendable>(_ type: T.Type = T.self) -> T? {
      guard case .instance(let instance as T) = _transports.value[ObjectIdentifier(type)] else {
        return nil
      }
      return instance
    }

    public static func with(_ baseURL: URL? = nil, headers: Headers = .empty, client: (any NetworkClient)? = nil) -> Configuration {
      let configuration = Configuration()
      if let baseURL {
        configuration.baseURL(baseURL)
      }

      configuration.headers(headers)
      if let client {
        configuration.client(client)
      }
      return configuration
    }
  }
}
