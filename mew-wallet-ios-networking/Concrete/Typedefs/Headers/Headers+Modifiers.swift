//
//  Headers+Modifiers.swift
//
//
//  Created by Mikhail Nikanorov on 3/9/24.
//

import Foundation

extension Headers {
  public func with(contentType: ContentType) -> Headers {
    return with(header: .contentType, value: contentType.rawValue)
  }

  public func with(accept: ContentType) -> Headers {
    return with(header: .accept, value: accept.rawValue)
  }

  public func with(userAgent: String) -> Headers {
    return with(header: .userAgent, value: userAgent)
  }

  public func with(origin: String) -> Headers {
    return with(header: .origin, value: origin)
  }

  public func with(header: Header, value: String) -> Headers {
    return with(key: header.rawValue, value: value)
  }

  /// Adds `headers`, replacing existing ones. Header names are case insensitive, so `content-type` replaces
  /// `Content-Type` instead of being added next to it.
  public func merge(headers: Headers) -> Headers {
    headers.reduce(self) { result, header in
      result.with(key: header.key, value: header.value)
    }
  }

  /// Sets `key` to `value`, replacing a header with the same name in any letter case.
  public func with(key: String, value: String) -> Headers {
    var result = filter { $0.key.caseInsensitiveCompare(key) != .orderedSame }
    result[key] = value
    return result
  }
}
