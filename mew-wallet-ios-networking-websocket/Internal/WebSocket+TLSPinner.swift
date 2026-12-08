//
//  WebSocket+TLSPinner.swift
//
//
//  Created by Mikhail Nikanorov on 3/5/24.
//

import Foundation
import mew_wallet_ios_logger
import Network
import os

extension MW.WebSocket {
  /// Verifies the server certificate of a `.pinned` TLS connection.
  ///
  /// The certificate is evaluated with the system SSL policy for the host: the `domain` of the configuration, or the
  /// endpoint's host when it is `nil`. For an IP endpoint that host is the address, so the certificate must name the
  /// IP address unless `domain` is set. Anything that fails, including an evaluation error, rejects the connection,
  /// which then fails with `NWError.tls`.
  ///
  /// With `allowSelfSigned`, the server's leaf certificate is added as a trust anchor next to the system ones. That
  /// accepts a self signed certificate, and also a leaf issued by a private CA, but every other rule of the SSL policy
  /// still applies. A certificate passes only when it:
  /// - names the host in its Subject Alternative Name (the Common Name is ignored),
  /// - has an Extended Key Usage with `serverAuth`,
  /// - is valid for at most 825 days, and is within its validity dates now,
  /// - uses an RSA key of at least 2048 bits (or an ECDSA key) and a SHA-2 signature.
  ///
  /// A quick development certificate such as `openssl req -x509 -subj "/CN=localhost" -days 3650` fails three of these.
  /// One that passes:
  /// ```
  /// openssl req -x509 -newkey rsa:2048 -nodes -keyout key.pem -out cert.pem -days 365 -subj "/CN=localhost" \
  ///   -addext "subjectAltName=DNS:localhost" -addext "extendedKeyUsage=serverAuth"
  /// ```
  /// The strict checks do not stop a man in the middle, who can make a certificate that passes them, so
  /// `allowSelfSigned` is for development only.
  ///
  /// Revocation is not checked, as with the system default. The configuration has no place for public key hashes, so
  /// this checks the chain and the host name: it does not pin a specific key.
  enum TLSPinner {
    /// Trust evaluation can fetch missing intermediate certificates, so it runs here instead of on a connection queue.
    private static let queue = DispatchQueue(label: "mew-wallet-ios-networking-websocket.tls", qos: .userInitiated)

    static func install(on options: NWProtocolTLS.Options, domain: String?, allowSelfSigned: Bool, endpoint: NWEndpoint) {
      let host = domain ?? Self.host(of: endpoint)

      // The block captures plain values only, so it works for as long as the connection lives.
      sec_protocol_options_set_verify_block(options.securityProtocolOptions, { _, secTrust, complete in
        let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()
        SecTrustSetPolicies(trust, SecPolicyCreateSSL(true, host as CFString?))

        if allowSelfSigned, let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first {
          // The leaf becomes an extra anchor next to the system ones, so a self signed certificate can be trusted
          // while the host and dates are still checked.
          SecTrustSetAnchorCertificates(trust, [leaf] as CFArray)
          SecTrustSetAnchorCertificatesOnly(trust, false)
        }

        let evaluated = SecTrustEvaluateAsyncWithError(trust, queue) { _, trusted, error in
          if !trusted {
            Logger.error(.tlsPinner, "Server certificate rejected", metadata: [
              "host": "\(host ?? "unknown")",
              "error": "\(error.map { "\($0)" } ?? "none")",
            ])
          }
          complete(trusted)
        }
        if evaluated != errSecSuccess {
          Logger.error(.tlsPinner, "Server certificate evaluation failed to start", metadata: ["status": "\(evaluated)"])
          complete(false)
        }
      }, queue)
    }

    /// The host name to check the certificate against, or `nil` when the endpoint has none.
    private static func host(of endpoint: NWEndpoint) -> String? {
      switch endpoint {
      case .hostPort(let host, _):
        switch host {
        case .name(let name, _):  return name
        case .ipv4(let address):  return "\(address)"
        case .ipv6(let address):  return "\(address)"
        @unknown default:         return nil
        }
      case .url(let url):
        return url.host()
      default:
        return nil
      }
    }
  }
}
