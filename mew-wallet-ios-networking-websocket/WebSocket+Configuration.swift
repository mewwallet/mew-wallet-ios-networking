//
//  WebSocket+Configuration.swift
//
//
//  Created by Mikhail Nikanorov on 3/3/24.
//

import Foundation

extension MW.WebSocket {
  public struct Configuration: Sendable {
    public enum TLS: Sendable {
      /// No TLS, even for a `wss` URL.
      case disabled
      /// TLS with the system's default certificate check.
      case unpinned
      /// TLS with the system SSL policy for `domain`, or for the endpoint's host when `domain` is `nil`.
      ///
      /// `allowSelfSigned` also accepts a certificate that does not chain to a system root, such as a self signed one,
      /// for development only. Such a certificate must still name the host in its Subject Alternative Name, have the
      /// `serverAuth` Extended Key Usage, and be valid for at most 825 days. See `TLSPinner` for the full rules.
      case pinned(domain: String?, allowSelfSigned: Bool)
    }

    /// Enables SSL Certificate Pinning
    public let tls: TLS
    /// An optional UInt64 representing the delay before retrying a connection in nanoseconds.
    public let reconnectDelay: UInt64?
    /// Automatically handle ping-pong loop
    public let autoReplyPing: Bool
    /// Interval between ping messages
    public let pingInterval: TimeInterval?

    public static let `default` = MW.WebSocket.Configuration(
      tls: .pinned(domain: nil, allowSelfSigned: false),
      reconnectDelay: 5.0,
      autoReplyPing: true,
      pingInterval: 20.0
    )

    public static let defaultNoPinning = MW.WebSocket.Configuration(
      tls: .disabled,
      reconnectDelay: 5.0,
      autoReplyPing: true,
      pingInterval: 20.0
    )

    public init(tls: TLS, reconnectDelay: TimeInterval?, autoReplyPing: Bool, pingInterval: TimeInterval?) {
      self.tls = tls
      if let reconnectDelay {
        self.reconnectDelay = UInt64(max(0, reconnectDelay) * 1_000_000_000)
      } else {
        self.reconnectDelay = nil
      }
      self.autoReplyPing = autoReplyPing
      self.pingInterval = pingInterval
    }
  }
}
