import Foundation

/// The wire format of one server for `SocketChannelClient`: how to subscribe to a channel, and which channel an
/// incoming message belongs to.
///
/// A channel is whatever the server lets a client subscribe to, for example the trades of one market. The client
/// never looks inside a message, so the format can be anything that travels in WebSocket text or binary frames.
/// Only `subscribe(to:)` and `channel(of:)` are required.
///
/// Every method is called with the client's lock held or from its listener, so it must return quickly and must not
/// call the client. `handshake()` is the exception: it is awaited without the lock.
public protocol SocketChannelCodec<Channel>: Sendable {
  associatedtype Channel: Hashable & Sendable

  /// The messages sent first on every new connection, before any subscribe message, for example a login.
  /// Empty by default.
  func handshake() async -> [String]

  /// The message that subscribes to `channel`. It is sent again on every new connection.
  func subscribe(to channel: Channel) -> String

  /// The message that ends the subscription to `channel`, or `nil` when the server has none. `nil` by default.
  ///
  /// It is not sent when the last channel ends, because the connection closes instead.
  func unsubscribe(from channel: Channel) -> String?

  /// A message the server expects regularly to keep the connection open. `nil`, which is the default, sends none.
  var heartbeat: SocketChannelHeartbeat? { get }

  /// The channel `message` belongs to, or `nil` for a message of no channel, such as a confirmation or the answer to
  /// a heartbeat. Those are dropped.
  func channel(of message: Data) -> Channel?
}

extension SocketChannelCodec {
  public func handshake() async -> [String] {
    []
  }

  public func unsubscribe(from channel: Channel) -> String? {
    nil
  }

  public var heartbeat: SocketChannelHeartbeat? {
    nil
  }
}

/// A message sent every `interval` while the connection is open.
public struct SocketChannelHeartbeat: Sendable {
  public let message: String
  public let interval: Duration

  public init(message: String, interval: Duration) {
    self.message = message
    self.interval = interval
  }
}

/// What a subscription of `SocketChannelClient` receives.
public enum SocketChannelEvent: Sendable, Equatable {
  /// The connection is open and the subscribe message of the channel went out on it. It comes first, and again
  /// after every reconnect. Messages sent by the server in between are lost, so load them another way if needed.
  case connected
  /// A message of the channel, as the server sent it.
  case message(Data)
  /// The connection is lost. The client reconnects and subscribes again on its own.
  case disconnected
}
