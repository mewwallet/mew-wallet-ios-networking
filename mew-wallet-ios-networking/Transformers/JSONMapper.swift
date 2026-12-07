//
//  JSONMapper.swift
//
//
//  Created by Mikhail Nikanorov on 3/6/24.
//

import Foundation

public final class JSONMapper<R: Decodable & Sendable, E: Decodable & Sendable>: NetworkResponseMapper {
  public let decoder = JSONDecoder()

  public init() {}

  public func map(responseCode: NetworkResponseCode, headers: Headers?, response: any Sendable) async throws -> (any Sendable)? {
    guard let data = response as? Data else { throw MapperBase.Error.badInput }

    // `decoder` is shared by every call of this mapper, so the response code goes into a copy of it: setting it on
    // the shared decoder would race with concurrent calls.
    let decoder = Self.copy(of: decoder)
    decoder.userInfo[.networkResponseCode] = responseCode

    if E.self == Never.self || responseCode.isSuccess {
      return try decoder.decode(R.self, from: data)
    } else {
      return try decoder.decode(E.self, from: data)
    }
  }

  private static func copy(of decoder: JSONDecoder) -> JSONDecoder {
    let copy = JSONDecoder()
    copy.dateDecodingStrategy = decoder.dateDecodingStrategy
    copy.dataDecodingStrategy = decoder.dataDecodingStrategy
    copy.nonConformingFloatDecodingStrategy = decoder.nonConformingFloatDecodingStrategy
    copy.keyDecodingStrategy = decoder.keyDecodingStrategy
    copy.userInfo = decoder.userInfo
    copy.allowsJSON5 = decoder.allowsJSON5
    copy.assumesTopLevelDictionary = decoder.assumesTopLevelDictionary
    return copy
  }
}

// MARK: - Extensions

extension CodingUserInfoKey {
  public static let networkResponseCode = CodingUserInfoKey(rawValue: "_networkResponseCode")!
}
