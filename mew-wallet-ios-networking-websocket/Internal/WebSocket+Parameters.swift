//
//  WebSocket+Parameters.swift
//

import Foundation
import Network

extension MW.WebSocket {
  /// Network parameters for a WebSocket connection to `endpoint`, shared by `WebSocket` and `Connectivity`.
  ///
  /// TLS follows `configuration.tls`, TCP gives up after 5 seconds, and the WebSocket protocol sits on top. TLS, TCP, and
  /// WebSocket options found in `options` are used instead of new ones.
  /// - Parameter skipHandshake: skips the WebSocket handshake, for a connection that only checks reachability.
  static func makeParameters(
    endpoint: NWEndpoint,
    options: [NWProtocolOptions],
    configuration: Configuration,
    skipHandshake: Bool
  ) -> NWParameters {
    var tlsOptions = options.first { $0 is NWProtocolTLS.Options } as? NWProtocolTLS.Options
    switch configuration.tls {
    case .disabled:
      break
    case .unpinned:
      tlsOptions = tlsOptions ?? NWProtocolTLS.Options()
    case .pinned(let domain, let allowSelfSigned):
      let pinnedOptions = tlsOptions ?? NWProtocolTLS.Options()
      TLSPinner.install(on: pinnedOptions, domain: domain, allowSelfSigned: allowSelfSigned, endpoint: endpoint)
      tlsOptions = pinnedOptions
    }

    let tcpOptions = options.first { $0 is NWProtocolTCP.Options } as? NWProtocolTCP.Options ?? NWProtocolTCP.Options()
    tcpOptions.connectionTimeout = 5
    tcpOptions.persistTimeout = 5

    let webSocketOptions = options.first { $0 is NWProtocolWebSocket.Options } as? NWProtocolWebSocket.Options ?? NWProtocolWebSocket.Options()
    webSocketOptions.autoReplyPing = configuration.autoReplyPing
    if skipHandshake {
      webSocketOptions.skipHandshake = true
    }

    let parameters = NWParameters(tls: tlsOptions, tcp: tcpOptions)
    parameters.defaultProtocolStack.applicationProtocols.insert(webSocketOptions, at: 0)
    return parameters
  }
}
