//
//  RESTRequestBuilder.swift
//
//
//  Created by Mikhail Nikanorov on 9/6/22.
//

import Foundation

final class RESTRequestBuilder: NetworkRequestBuilder {
  enum BuilderError: Error {
    case invalidModel
    case invalidURL
  }

  func build(with config: NetworkRequestModel) async throws -> any NetworkRequest {
    guard let config = config as? RESTRequestModel else { throw BuilderError.invalidModel }

    var components = URLComponents()
    if let url = config.baseURL {
      guard let baseComponents = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw BuilderError.invalidURL }
      components = baseComponents
    }

    if let path = config.networkPath?.path, !path.isEmpty {
      components.path = Self.join(components.path, path)
    }

    // Query items of the base URL are kept; the path's items are added after them.
    if let queryItems = try config.networkPath?.query, !queryItems.isEmpty {
      let existing = components.percentEncodedQueryItems ?? []
      components.percentEncodedQueryItems = existing + queryItems.map(Self.percentEncoded)
    }

    guard let url = components.url else { throw BuilderError.invalidURL }
    var request = URLRequest(url: url)
    request.httpBody = config.body
    request.httpMethod = config.method.rawValue
    // Sorted, so the result does not depend on dictionary order if two keys differ only in case.
    for (key, value) in (config.headers ?? [:]).sorted(by: { $0.key < $1.key }) {
      request.setValue(value, forHTTPHeaderField: key)
    }
    return RESTRequest(request: request)
  }

  // MARK: - Private

  /// Joins two path segments with exactly one `/` between them.
  private static func join(_ base: String, _ path: String) -> String {
    var base = base
    while base.hasSuffix("/") {
      base.removeLast()
    }
    let path = path.drop(while: { $0 == "/" })
    return base + "/" + path
  }

  /// Characters left as they are in a query name or value. `URLComponents` keeps `+`, which servers read as a space,
  /// and `&`, `=`, `#`, which would split the query, so they are percent encoded here.
  private static let queryAllowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "+&=#"))

  private static func percentEncoded(_ item: URLQueryItem) -> URLQueryItem {
    URLQueryItem(
      name: item.name.addingPercentEncoding(withAllowedCharacters: queryAllowed) ?? item.name,
      value: item.value?.addingPercentEncoding(withAllowedCharacters: queryAllowed)
    )
  }
}
