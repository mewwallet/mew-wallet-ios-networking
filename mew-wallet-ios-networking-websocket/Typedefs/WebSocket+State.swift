//
//  WebSocket+State.swift
//
//
//  Created by Mikhail Nikanorov on 3/5/24.
//

import Foundation

extension MW.WebSocket {
  public enum State: Sendable {
    case disconnected
    case pending
    case connected
  }
}
