import Foundation
import Testing
@testable import mew_wallet_ios_networking

@Suite("LogBlock tests")
struct LogBlockTests {
  @Test("Writes a title between rules of the same width, then one field a line")
  func block() {
    let block = LogBlock.make("New network task", [
      "URL": "GET https://example.com/v1/items",
      "Body": "None",
    ])

    #expect(block == """

    ==========New network task:==========
     URL: GET https://example.com/v1/items
     Body: None
    =====================================
    """)
  }

  @Test("Replaces the values of credential headers, whatever their case")
  func redactedHeaders() {
    let headers = LogBlock.headers([(name: "Authorization", value: "Bearer secret"), (name: "Accept", value: "application/json")])

    #expect(!headers.contains("secret"))
    #expect(headers.contains(#""Authorization": "<redacted>""#))
    #expect(headers.contains(#""Accept": "application/json""#))
  }

  @Test("Shows a body as text, or its size when it is not text")
  func text() {
    #expect(LogBlock.text(nil) == "None")
    #expect(LogBlock.text(Data(#"{"a":1}"#.utf8)) == #"{"a":1}"#)
    #expect(LogBlock.text(Data([0xFF, 0xFE])) == "2 bytes")
  }
}
