//
// TestSupport.swift
//
// Helpers shared by the unit tests: a polling wait, a URLProtocol that stands in for
// the Claude API, and a probe that reads what Mock Device Kit rendered on the
// simulated glasses display.
//

@testable import BreadboardGlasses
import Foundation
import MWDATMockDevice
import UIKit
import WebKit
import os
// ast-grep-ignore: swift-testing/swift/no-new-xctest
import XCTest

extension ClaudeClient {
  /// A client whose requests are answered by `StubURLProtocol`.
  static func stubbed() -> ClaudeClient {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [StubURLProtocol.self]
    return ClaudeClient(apiKey: "test-key", session: URLSession(configuration: configuration))
  }
}

/// A Messages API success body whose single text block is `text`.
func claudeReplyBody(text: String) -> String {
  let payload: [String: Any] = [
    "id": "msg_test",
    "type": "message",
    "role": "assistant",
    "model": "claude-opus-5-5",
    "content": [["type": "thinking", "thinking": ""], ["type": "text", "text": text]],
    "stop_reason": "end_turn",
    "usage": ["input_tokens": 1200, "output_tokens": 40],
  ]
  guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return "{}" }
  return String(decoding: data, as: UTF8.self)
}

/// A Messages API success body carrying a step verdict as JSON text.
func claudeVerdictBody(status: String, message: String, fix: String = "", box: [Double]? = nil) -> String {
  var verdict: [String: Any] = ["status": status, "message": message, "fix": fix]
  verdict["box"] = box ?? NSNull()
  guard let data = try? JSONSerialization.data(withJSONObject: verdict) else { return "{}" }
  return claudeReplyBody(text: String(decoding: data, as: UTF8.self))
}

/// Hosts the mock glasses' display preview (a web view rendering the Display
/// capability's content at 600x600) so tests can read and tap what the wearer would see.
@MainActor
final class DisplayPreviewProbe {
  private let window: UIWindow
  private let preview: UIView

  init(display: any MockDisplayKit) {
    let frame = CGRect(x: 0, y: 0, width: 600, height: 600)
    preview = display.createPreviewView()
    preview.frame = frame
    window = UIWindow(frame: frame)
    window.addSubview(preview)
    window.isHidden = false
  }

  private var webView: WKWebView? {
    preview.subviews.compactMap { $0 as? WKWebView }.first
  }

  /// The text currently rendered on the simulated display, one line per component.
  func lines() async -> [String] {
    let script = "document.querySelector('.dat-preview-root')?.innerText ?? ''"
    let text = (try? await webView?.evaluateJavaScript(script)) as? String ?? ""
    return text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
  }

  /// Waits until every string in `fragments` appears somewhere on the display.
  func waitForText(_ fragments: [String], timeout: TimeInterval = 10, file: StaticString = #filePath, line: UInt = #line) async {
    let deadline = ContinuousClock.now + .seconds(timeout)
    var last: [String] = []
    while ContinuousClock.now < deadline {
      last = await lines()
      let text = last.joined(separator: "\n")
      if fragments.allSatisfy(text.contains) { return }
      try? await Task.sleep(for: .milliseconds(100))
    }
    XCTFail("Display shows \(last), expected \(fragments)", file: file, line: line)
  }

  /// The simulated display's page as self-contained HTML (styles inlined by the
  /// mock), for viewing a card outside the simulator.
  func html() async -> String? {
    let script = "document.documentElement.outerHTML"
    return (try? await webView?.evaluateJavaScript(script)) as? String
  }

  /// Taps the card, as a tap or pinch on the glasses would. Returns false when the
  /// card on screen is not interactive.
  @discardableResult
  func tapCard() async -> Bool {
    let script = """
      (() => {
        const card = document.querySelector('.dat-preview-root [role="button"]');
        if (!card) { return false; }
        card.click();
        return true;
      })()
      """
    return (try? await webView?.evaluateJavaScript(script)) as? Bool ?? false
  }
}

/// Polls a main-actor condition until it holds or the timeout passes.
@MainActor
func waitUntil(
  timeout: TimeInterval,
  file: StaticString = #filePath,
  line: UInt = #line,
  condition: () -> Bool
) async {
  let deadline = ContinuousClock.now + .seconds(timeout)
  while !condition() {
    guard ContinuousClock.now < deadline else {
      XCTFail("Condition not met within \(timeout) seconds", file: file, line: line)
      return
    }
    try? await Task.sleep(for: .milliseconds(50))
  }
}

/// Answers every request with one canned response and records what was sent.
final class StubURLProtocol: URLProtocol, @unchecked Sendable {
  struct Recorded: Sendable {
    let url: String
    let headers: [String: String]
    let body: Data
  }

  private struct State {
    var status = 200
    var body = Data()
    var requests: [Recorded] = []
  }

  private static let state = OSAllocatedUnfairLock(initialState: State())

  static var requests: [Recorded] { state.withLock { $0.requests } }

  static func reset() {
    state.withLock { $0 = State() }
  }

  static func respond(status: Int, body: String) {
    state.withLock {
      $0.status = status
      $0.body = Data(body.utf8)
    }
  }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    // URLSession hands the body to a URLProtocol as a stream, not as `httpBody`.
    var body = request.httpBody ?? Data()
    if let stream = request.httpBodyStream {
      stream.open()
      var buffer = [UInt8](repeating: 0, count: 64 * 1024)
      while stream.hasBytesAvailable {
        let read = stream.read(&buffer, maxLength: buffer.count)
        guard read > 0 else { break }
        body.append(buffer, count: read)
      }
      stream.close()
    }
    let recorded = Recorded(
      url: request.url?.absoluteString ?? "",
      headers: request.allHTTPHeaderFields ?? [:],
      body: body)
    let (status, responseBody) = Self.state.withLock { state -> (Int, Data) in
      state.requests.append(recorded)
      return (state.status, state.body)
    }

    guard let url = request.url,
      let response = HTTPURLResponse(
        url: url, statusCode: status, httpVersion: "HTTP/1.1",
        headerFields: ["content-type": "application/json", "request-id": "req_test"])
    else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: responseBody)
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}
