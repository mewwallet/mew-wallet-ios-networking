import Foundation

/// The multi-line form of the clients' debug logs: a title between rules, then one field a line.
///
/// ```
///
/// ==========New network task:==========
///  URL: GET https://example.com/v1/items
///  Body: None
/// =====================================
/// ```
enum LogBlock {
  /// Header names whose values are never logged.
  private static let sensitiveHeaders: Set<String> = [
    "authorization",
    "proxy-authorization",
    "cookie",
    "set-cookie",
    "x-api-key",
    "api-key",
  ]

  /// A block that starts on a line of its own, so it reads the same after any log prefix.
  static func make(_ title: String, _ fields: KeyValuePairs<String, String>) -> String {
    let header = "==========\(title):=========="
    var lines = ["", header]
    for (name, value) in fields {
      lines.append(" \(name): \(value)")
    }
    lines.append(String(repeating: "=", count: header.count))
    return lines.joined(separator: "\n")
  }

  /// `headers` as text, with the values of credentials replaced.
  static func headers(_ headers: [AnyHashable: Any]) -> String {
    var result: [String: String] = [:]
    for (key, value) in headers {
      let name = "\(key)"
      result[name] = sensitiveHeaders.contains(name.lowercased()) ? "<redacted>" : "\(value)"
    }
    return result.description
  }

  static func headers(_ headers: [(name: String, value: String)]) -> String {
    self.headers(Dictionary(headers.map { ($0.name, $0.value) }) { first, _ in first } as [AnyHashable: Any])
  }

  /// `data` as UTF-8 text, or its size when it is not text.
  static func text(_ data: Data?) -> String {
    guard let data else { return "None" }
    return String(data: data, encoding: .utf8) ?? "\(data.count) bytes"
  }
}
