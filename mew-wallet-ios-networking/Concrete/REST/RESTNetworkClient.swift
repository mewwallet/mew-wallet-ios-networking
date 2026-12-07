//
//  RESTNetworkClient.swift
//
//
//  Created by Mikhail Nikanorov on 9/6/22.
//

import Foundation
import mew_wallet_ios_logger
import os

public final class RESTClient: NetworkClient {
  enum NetworkClientError: Error {
    case invalidRequest
  }

  let session: URLSession

  public init(session: URLSession) {
    self.session = session
  }

  public func send(request: any NetworkRequest) async throws -> any Sendable {
    try await perform(request)
  }

  @discardableResult public func sendAndForget(request: NetworkRequest) async throws -> (any Sendable)? {
    try await perform(request)
  }

  // MARK: - Private

  private func perform(_ request: any NetworkRequest) async throws -> RESTResponse {
    guard let request = request.request as? URLRequest else { throw NetworkClientError.invalidRequest }
    let description = "\(request.httpMethod ?? "GET") \(request.url?.absoluteString ?? "Unknown")"

    Logger.debug(.restNetworkClient, LogBlock.make("New network task", [
      "URL": description,
      "Headers": LogBlock.headers(request.allHTTPHeaderFields ?? [:]),
      "Body": LogBlock.text(request.httpBody),
    ]))

    let data: Data?
    let response: URLResponse?
    do {
      (data, response) = try await session.safeData(for: request)
    } catch let error as URLError where error.code == .cancelled && Task.isCancelled {
      // The caller left, which cancelled the request: not a failure, so not an error in the log.
      Logger.info(.restNetworkClient, LogBlock.make("Network task was cancelled", [
        "Request": description,
      ]))
      throw error
    } catch {
      Logger.error(.restNetworkClient, LogBlock.make("Network task did finish", [
        "Request": description,
        "Error": error.localizedDescription,
      ]))
      throw error
    }

    guard let response = response as? HTTPURLResponse else {
      Logger.error(.restNetworkClient, LogBlock.make("Network task did finish", [
        "Request": description,
        "Error": "The response is not an HTTP response",
      ]))
      throw URLError(.badServerResponse)
    }

    Logger.debug(.restNetworkClient, LogBlock.make("Network task did finish", [
      "Code": "\(response.statusCode)",
      "Request": description,
      "Headers": LogBlock.headers(response.allHeaderFields),
      "Response": LogBlock.text(data),
    ]))
    return RESTResponse(response, data: data, statusCode: response.statusCode)
  }
}

extension URLSession {
  /// Sends `request` with a data task.
  ///
  /// It deliberately uses `dataTask(with:completionHandler:)` instead of `data(for:)`, which crashed inside Apple's
  /// code in the past. Cancelling the calling task cancels the data task, also when it happens before the task started,
  /// and then the call throws `URLError(.cancelled)`.
  func safeData(for request: URLRequest) async throws -> (Data?, URLResponse?) {
    let state = DataTaskState()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        let task = self.dataTask(with: request) { data, response, error in
          if let error {
            continuation.resume(throwing: error)
          } else {
            continuation.resume(returning: (data, response))
          }
        }
        state.start(task)
      }
    } onCancel: {
      state.cancel()
    }
  }
}

/// The data task of one `safeData(for:)` call and whether the calling task was cancelled.
private final class DataTaskState: Sendable {
  private let state = OSAllocatedUnfairLock<(task: URLSessionDataTask?, cancelled: Bool)>(initialState: (nil, false))

  func start(_ task: URLSessionDataTask) {
    let cancelled = state.withLock { state in
      state.task = task
      return state.cancelled
    }
    task.resume()
    if cancelled {
      task.cancel()
    }
  }

  func cancel() {
    let task = state.withLock { state in
      state.cancelled = true
      return state.task
    }
    task?.cancel()
  }
}
