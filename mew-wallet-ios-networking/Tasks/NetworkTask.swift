//
//  NetworkTask.swift
//
//
//  Created by Mikhail Nikanorov on 9/6/22.
//

import Foundation
import mew_wallet_ios_extensions
import mew_wallet_ios_logger

public final class NetworkTask: Sendable {
  public typealias Error = NetworkTask.TypedError<String>

  public enum TypedError<T: Sendable & Equatable>: Sendable, LocalizedError, Equatable {
    case aborted
    case badIntermediateState
    case code_400_badRequest(response: T?)
    case code_403_forbidden(response: T?)
    case code_404_notFound(response: T?)
    case code_406_notAcceptable(response: T?)
    case code_409_conflict(response: T?)
    case code_423_locked(response: T?)
    case code_424_failedDependency(response: T?)
    case code_426_upgradeRequired(response: T?)
    case code_429_awsTooManyRequests(response: T?)
    case badCode(code: Int, response: T?)
    case underlying(any Swift.Error)

    init(code: Int, response: T?) {
      switch code {
      case NetworkResponseCode.badRequest.code:                 self = .code_400_badRequest(response: response)
      case NetworkResponseCode.forbidden.code:                  self = .code_403_forbidden(response: response)
      case NetworkResponseCode.notFound.code:                   self = .code_404_notFound(response: response)
      case NetworkResponseCode.notAcceptable.code:              self = .code_406_notAcceptable(response: response)
      case NetworkResponseCode.conflict.code:                   self = .code_409_conflict(response: response)
      case NetworkResponseCode.locked.code:                     self = .code_423_locked(response: response)
      case NetworkResponseCode.failedDependency.code:           self = .code_424_failedDependency(response: response)
      case NetworkResponseCode.upgradeRequired.code:            self = .code_426_upgradeRequired(response: response)
      case NetworkResponseCode.aws_tooManyRequests.code:        self = .code_429_awsTooManyRequests(response: response)
      default:                                                  self = .badCode(code: code, response: response)
      }
    }

    public var errorDescription: String? {
      switch self {
      case .aborted:                                            return "Aborted"
      case .badIntermediateState:                               return "Bad intermediate state"
      case .badCode(let code, let description):                 return "\(code): \(String(describing: description))"
      case .code_400_badRequest(let response):                  return "400: \(String(describing: response))"
      case .code_403_forbidden(response: let response):         return "403: \(String(describing: response))"
      case .code_404_notFound(let response):                    return "404: \(String(describing: response))"
      case .code_406_notAcceptable(let response):               return "406: \(String(describing: response))"
      case .code_409_conflict(let response):                    return "409: \(String(describing: response))"
      case .code_423_locked(let response):                      return "423: \(String(describing: response))"
      case .code_424_failedDependency(let response):            return "424: \(String(describing: response))"
      case .code_426_upgradeRequired(response: let response):   return "426: \(String(describing: response))"
      case .code_429_awsTooManyRequests(let response):          return "429: \(String(describing: response))"
      case .underlying(let error):                              return "Underlying: \(error)"
      }
    }

    public static func == (lhs: TypedError<T>, rhs: TypedError<T>) -> Bool {
      switch (lhs, rhs) {
      case (.aborted,                             .aborted):                                return true
      case (.badIntermediateState,                .badIntermediateState):                   return true
      case (.code_400_badRequest(let l),          .code_400_badRequest(let r)):             return l == r
      case (.code_403_forbidden(let l),           .code_403_forbidden(let r)):              return l == r
      case (.code_404_notFound(let l),            .code_404_notFound(let r)):               return l == r
      case (.code_406_notAcceptable(let l),       .code_406_notAcceptable(let r)):          return l == r
      case (.code_409_conflict(let l),            .code_409_conflict(let r)):               return l == r
      case (.code_423_locked(let l),              .code_423_locked(let r)):                 return l == r
      case (.code_424_failedDependency(let l),    .code_424_failedDependency(let r)):       return l == r
      case (.code_426_upgradeRequired(let l),     .code_426_upgradeRequired(let r)):        return l == r
      case (.code_429_awsTooManyRequests(let l),  .code_429_awsTooManyRequests(let r)):     return l == r
      case (.badCode(let lCode, let lResponse),   .badCode(let rCode, let rResponse)):      return lCode == rCode && lResponse == rResponse
      case (.underlying,                          .underlying):                             return false // Cannot compare arbitrary errors
      default:
        return false
      }
    }
  }

  public static func run<R: Sendable, E: Sendable & Equatable>(config: NetworkRequestConfig) async throws(TypedError<E>) -> R {
    let result: Result<R, TypedError<E>> = await _run(config: config)
    return try result.get()
  }

  public static func runResult<R: Sendable, E: Sendable & Equatable>(config: NetworkRequestConfig) async -> Result<R, TypedError<E>> {
    return await _run(config: config)
  }

  public static func run<R: Sendable>(config: NetworkRequestConfig) async throws -> R {
    do {
      let result: Result<R, NetworkTask.Error> = await _run(config: config)
      return try result.get()
    } catch {
      switch error {
      case .underlying(let error):
        throw error
      default:
        throw error
      }
    }
  }

  // MARK: - Private

  private static func _run<R: Sendable, E: Sendable & Equatable>(config: NetworkRequestConfig) async -> Result<R, TypedError<E>> {
    do throws(TypedError<E>) {
      let result: R = try await perform(config: config, errorType: E.self)
      return .success(result)
    } catch {
      return .failure(error)
    }
  }

  /// Builds the request, sends it, and runs the response through the configured stages.
  private static func perform<R: Sendable, E: Sendable & Equatable>(config: NetworkRequestConfig, errorType: E.Type) async throws(TypedError<E>) -> R {
    let model = config.request.model
    let request = try await wrapping(E.self) {
      switch config.request {
      case .rest:   try await RESTRequestBuilder().build(with: model)
      case .socket: try await SocketRequestBuilder().build(with: model)
      }
    }

    if R.self == Void.self {
      let response = try await wrapping(E.self) { try await config.client.sendAndForget(request: request) }
      if let response {
        guard let response = response as? NetworkResponse else { throw .badIntermediateState }
        try await checkForError(networkResponse: response, config: config, errorType: E.self)
      }
      return try cast((), errorType: E.self)
    }

    let response = try await wrapping(E.self) { try await config.client.send(request: request) }
    switch response {
    case let publisher as BroadcastAsyncStream<Result<any NetworkResponse, any Swift.Error>>:
      let mapped = publisher.mapValues { response -> (any Sendable)? in
        let response = try response.get()
        let result: (any Sendable)? = try await process(networkResponse: response, config: config, errorType: E.self)
        return result
      }
      return try cast(mapped, errorType: E.self)
    case let response as NetworkResponse:
      return try await process(networkResponse: response, config: config, errorType: E.self)
    case let publisher as BroadcastAsyncStream<(IDWrapper, Data)>:
      return try cast(publisher, errorType: E.self)
    default:
      throw .badIntermediateState
    }
  }

  /// Throws the typed error for a response with a non 2xx status code.
  private static func checkForError<E: Sendable & Equatable>(networkResponse: NetworkResponse, config: NetworkRequestConfig, errorType: E.Type) async throws(TypedError<E>) {
    guard !networkResponse.statusCode.isSuccess else { return }

    guard let body = networkResponse.data as? Data else {
      throw TypedError(code: networkResponse.statusCode.code, response: nil)
    }

    switch errorType {
    case is String.Type:
      let errorString = String(data: body, encoding: .utf8) ?? "Unknown error"
      throw TypedError(code: networkResponse.statusCode.code, response: errorString as? E)

    case is Never.Type:
      // `Never` cannot carry the body, so the `String` error is passed on inside `.underlying`, as before.
      do throws(TypedError<String>) {
        try await checkForError(networkResponse: networkResponse, config: config, errorType: String.self)
      } catch {
        throw .underlying(error)
      }

    default:
      let result: E
      switch config.mapping {
      case .disable:
        result = try cast(body, errorType: E.self)
      case .custom(let mapper):
        let mapped = try await wrapping(E.self) {
          try await mapper.map(
            responseCode: networkResponse.statusCode,
            headers: networkResponse.response?.allHeaderFields as? Headers,
            response: body
          )
        }
        result = try cast(mapped, errorType: E.self)
      }
      throw TypedError(code: networkResponse.statusCode.code, response: result)
    }
  }

  /// Runs the deserialization, validation, conversion, and mapping stages on a successful response.
  private static func process<R, E: Sendable & Equatable>(networkResponse: NetworkResponse, config: NetworkRequestConfig, errorType: E.Type) async throws(TypedError<E>) -> R {
    try await checkForError(networkResponse: networkResponse, config: config, errorType: E.self)

    let deserialized: any Sendable
    switch config.deserialization {
    case .disable:
      guard let data = networkResponse.data else { throw .badIntermediateState }
      deserialized = data
    case .custom(let deserializer):
      deserialized = try await wrapping(E.self) { try await deserializer.deserialize(networkResponse) }
    }

    if case .custom(let validator) = config.validation {
      try await wrapping(E.self) { try await validator.validate(deserialized) }
    }

    let converted: (any Sendable)? = switch config.conversion {
    case .disable:
      deserialized
    case .custom(let converter):
      try await wrapping(E.self) { try await converter.convert(deserialized) }
    }

    switch config.mapping {
    case .disable:
      return try cast(converted, errorType: E.self)
    case .custom(let mapper):
      guard let converted else { throw .badIntermediateState }
      let mapped = try await wrapping(E.self) {
        try await mapper.map(
          responseCode: networkResponse.statusCode,
          headers: networkResponse.response?.allHeaderFields as? Headers,
          response: converted
        )
      }
      return try cast(mapped, errorType: E.self)
    }
  }

  /// Runs `body`, passing on a `TypedError<E>` as it is and wrapping any other error into `.underlying`.
  private static func wrapping<T, E: Sendable & Equatable>(_ errorType: E.Type, _ body: () async throws -> T) async throws(TypedError<E>) -> T {
    do {
      return try await body()
    } catch let error as TypedError<E> {
      throw error
    } catch {
      throw .underlying(error)
    }
  }

  /// Casts a value of the pipeline to the type the caller asked for. A mismatch means the endpoint asks for a type
  /// its mapper does not produce: that is reported as `.badIntermediateState`, not a crash.
  private static func cast<V, R, E: Sendable & Equatable>(_ value: V, errorType: E.Type) throws(TypedError<E>) -> R {
    guard let result = value as? R else {
      Logger.error(.networkTask, "Expected \(R.self), got \(type(of: value))")
      throw .badIntermediateState
    }
    return result
  }
}

extension Logger.System {
  static let networkTask = Logger.System.with(subsystem: "com.myetherwallet.mew-wallet-ios-networking", category: "Network task")
}
