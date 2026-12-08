//
//  APITask.swift
//
//
//  Created by Mikhail Nikanorov on 9/8/22.
//

import Foundation

public final class APITask<T: Sendable>: Sendable {
  public typealias Call = @Sendable () async throws -> T

  let path: any APINetworkPath
  let provider: any GenericNetworkProvider
  let task: Call

  public init(path: any APINetworkPath, provider: GenericNetworkProvider, task: @escaping Call) {
    self.path = path
    self.provider = provider
    self.task = task
  }

  public func execute() async throws -> T {
    let result: T = try await task()
    provider.postProcess(task: self, result: result)
    return result
  }
}
