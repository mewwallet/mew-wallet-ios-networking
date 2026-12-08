import Foundation
import Testing

extension Trait where Self == ConditionTrait {
  /// Marks tests that call an external service: postman-echo.com or echo.websocket.org. CI skips them, so an outage
  /// of a service we do not own cannot fail a pull request. They run everywhere else, and in CI too with
  /// `MEW_EXTERNAL_TESTS=1`.
  static var externalService: Self {
    .disabled("Calls an external service, which CI skips. Set MEW_EXTERNAL_TESTS=1 to run it.") {
      let environment = ProcessInfo.processInfo.environment
      return environment["CI"] == "true" && environment["MEW_EXTERNAL_TESTS"] != "1"
    }
  }
}
