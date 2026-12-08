import Foundation
import os

/// Thrown by `withTimeout(_:_:)` when the operation runs longer than its limit.
struct TimeoutError: Error, CustomStringConvertible {
  let duration: Duration

  var description: String {
    "The test did not finish within \(duration). The external service may be down or slow."
  }
}

/// Runs `operation` and throws `TimeoutError` when it runs longer than `duration`.
///
/// Tests that call an external service wrap their body in it, so an unreachable service fails the
/// test instead of hanging it. Swift Testing's `.timeLimit` takes whole minutes only, and it cannot
/// stop a test that waits on something ignoring cancellation. Here the operation runs in its own
/// task: on timeout that task is cancelled but not awaited, so the test ends even if it never does.
func withTimeout<T: Sendable>(
  _ duration: Duration = .seconds(10),
  _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
  let resumed = OSAllocatedUnfairLock(initialState: false)
  // Only the first of the operation and the timer resumes the continuation.
  let claim: @Sendable () -> Bool = {
    resumed.withLock { resumed in
      defer { resumed = true }
      return !resumed
    }
  }

  return try await withCheckedThrowingContinuation { continuation in
    let work = Task {
      do {
        let value = try await operation()
        guard claim() else { return }
        continuation.resume(returning: value)
      } catch {
        guard claim() else { return }
        continuation.resume(throwing: error)
      }
    }
    // After a success the timer just runs out without effect.
    Task {
      try? await Task.sleep(for: duration)
      guard claim() else { return }
      work.cancel()
      continuation.resume(throwing: TimeoutError(duration: duration))
    }
  }
}
