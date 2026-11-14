//
// GeminiClientTests.swift
//
// The Gemini `VisionModel` against a stubbed generateContent endpoint: the request it
// sends, how it reads replies and errors, and picking a provider from Secrets/flags.
//

@testable import BreadboardGlasses
import Foundation
// ast-grep-ignore: swift-testing/swift/no-new-xctest
import XCTest

final class GeminiClientTests: XCTestCase {

  override func setUp() {
    super.setUp()
    StubURLProtocol.reset()
  }

  private func client(model: String = "gemini-test") -> GeminiClient {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [StubURLProtocol.self]
    return GeminiClient(apiKey: "test-key", model: model, session: URLSession(configuration: configuration))
  }

  private func replyBody(_ parts: [[String: Any]], finishReason: String = "STOP") -> String {
    let payload: [String: Any] = [
      "candidates": [["content": ["role": "model", "parts": parts], "finishReason": finishReason]],
      "usageMetadata": ["promptTokenCount": 300, "candidatesTokenCount": 30, "thoughtsTokenCount": 12],
      "modelVersion": "gemini-test-001",
      "responseId": "resp_1",
    ]
    let data = try! JSONSerialization.data(withJSONObject: payload)
    return String(decoding: data, as: UTF8.self)
  }

  func testSendsImageThenPromptAndReadsTheAnswer() async throws {
    StubURLProtocol.respond(
      status: 200,
      body: replyBody([["text": "thinking out loud", "thought": true], ["text": #"{"status":"done"}"#]]))

    let reply = try await client().send(frame: Data([0xFF, 0xD8, 0xFF]), prompt: "Check step 1")

    XCTAssertEqual(reply.text, #"{"status":"done"}"#)
    XCTAssertEqual(reply.model, "gemini-test-001")
    XCTAssertEqual(reply.inputTokens, 300)
    XCTAssertEqual(reply.outputTokens, 42)
    XCTAssertEqual(reply.requestID, "resp_1")

    let request = try XCTUnwrap(StubURLProtocol.requests.first)
    XCTAssertEqual(
      request.url, "https://generativelanguage.googleapis.com/v1beta/models/gemini-test:generateContent")
    XCTAssertEqual(request.headers["x-goog-api-key"], "test-key")
    let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.body) as? [String: Any])
    let parts = try XCTUnwrap(((body["contents"] as? [[String: Any]])?.first?["parts"]) as? [[String: Any]])
    let image = try XCTUnwrap(parts[0]["inlineData"] as? [String: Any])
    XCTAssertEqual(image["mimeType"] as? String, "image/jpeg")
    XCTAssertEqual(image["data"] as? String, Data([0xFF, 0xD8, 0xFF]).base64EncodedString())
    XCTAssertEqual(parts[1]["text"] as? String, "Check step 1")
    let thinking = (body["generationConfig"] as? [String: Any])?["thinkingConfig"] as? [String: Any]
    XCTAssertEqual(thinking?["thinkingLevel"] as? String, "low")
    XCTAssertEqual(body["store"] as? Bool, false)
  }

  func testAPIErrorCarriesGooglesMessage() async {
    StubURLProtocol.respond(
      status: 400, body: #"{"error":{"code":400,"message":"API key not valid.","status":"INVALID_ARGUMENT"}}"#)
    do {
      _ = try await client().send(frame: Data([1]), prompt: "x")
      XCTFail("expected an error")
    } catch {
      XCTAssertEqual(error.localizedDescription, "Gemini API error 400: API key not valid.")
    }
    XCTAssertEqual(StubURLProtocol.requests.count, 1)
  }

  func testOverloadIsRetriedOnce() async {
    StubURLProtocol.respond(
      status: 503, body: #"{"error":{"code":503,"message":"The model is overloaded.","status":"UNAVAILABLE"}}"#)
    _ = try? await client().send(frame: Data([1]), prompt: "x")
    XCTAssertEqual(StubURLProtocol.requests.count, 2)
  }

  func testBlockedPromptAndEmptyReplyAreErrors() async {
    StubURLProtocol.respond(status: 200, body: #"{"promptFeedback":{"blockReason":"SAFETY"}}"#)
    do {
      _ = try await client().send(frame: Data([1]), prompt: "x")
      XCTFail("expected an error")
    } catch {
      XCTAssertEqual(error.localizedDescription, "Gemini blocked this request (SAFETY).")
    }

    StubURLProtocol.respond(status: 200, body: replyBody([], finishReason: "MAX_TOKENS"))
    do {
      _ = try await client().send(frame: Data([1]), prompt: "x")
      XCTFail("expected an error")
    } catch {
      XCTAssertTrue(error.localizedDescription.contains("MAX_TOKENS"))
    }
  }

  func testMissingKeyFailsBeforeSending() async {
    let client = GeminiClient(apiKey: "")
    do {
      _ = try await client.send(frame: Data([1]), prompt: "x")
      XCTFail("expected an error")
    } catch {
      XCTAssertEqual(error as? GeminiClientError, .missingAPIKey)
    }
  }

  func testModelFlagPicksTheProvider() {
    XCTAssertTrue(VisionModels.preferred(arguments: ["app", "--model", "gemini"]) is GeminiClient)
    XCTAssertTrue(VisionModels.preferred(arguments: ["app", "--model", "claude"]) is ClaudeClient)
  }
}
