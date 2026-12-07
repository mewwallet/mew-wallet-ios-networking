import Foundation
import Testing

@Suite("withTimeout tests")
struct TimeoutTests {
  @Test("Fails an operation that never finishes")
  func failsAnOperationThatNeverFinishes() async {
    await #expect(throws: TimeoutError.self) {
      try await withTimeout(.milliseconds(200)) {
        // Never resumed and blind to cancellation, like a test stuck waiting for a service.
        await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in }
      }
    }
  }

  @Test("Returns the result of an operation that finishes in time")
  func returnsTheResult() async throws {
    let value = try await withTimeout { 42 }
    #expect(value == 42)
  }

  @Test("Passes on the error of an operation")
  func passesOnTheError() async {
    await #expect(throws: URLError.self) {
      try await withTimeout { throw URLError(.cannotFindHost) }
    }
  }
}
