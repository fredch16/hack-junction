//
// AnalysisFlowTests.swift
//
// Drives the analyze flow end to end on a mock device: a frame from the mock camera
// feed is sent to a stubbed Claude endpoint and the reply is published. No network
// and no API key are involved.
//

@testable import BreadboardGlasses
import Foundation
import MWDATCamera
import MWDATCore
import MWDATInputs
import MWDATMockDevice
import UIKit
import os
// ast-grep-ignore: swift-testing/swift/no-new-xctest
import XCTest

@MainActor
final class AnalysisFlowTests: XCTestCase {

  private var mockDevice: MockGlasses?
  private var viewModel: CameraViewModel?

  override func setUp() async throws {
    try await super.setUp()
    try? Wearables.configure()
    MockDeviceKit.shared.enable()

    let device = try MockDeviceKit.shared.pairGlasses(model: .metaRayBanDisplay)
    mockDevice = device
    device.powerOn()
    device.don()
    if let videoURL = Bundle.main.url(forResource: "plant", withExtension: "mp4") {
      device.services.camera.setCameraFeed(fileURL: videoURL)
    }
    StubURLProtocol.reset()

    try await Task.sleep(nanoseconds: 1_000_000_000)
  }

  override func tearDown() async throws {
    viewModel?.endSession()
    viewModel = nil
    await MockDeviceKit.shared.disable()
    mockDevice = nil
    try await super.tearDown()
  }

  func testAnalyzeSendsCurrentFrameAndPublishesReply() async throws {
    StubURLProtocol.respond(status: 200, body: Self.reply(text: "555 timer, 2 LEDs\nRails powered\n---\nA 555 timer drives two LEDs."))
    let viewModel = try await startStreamingViewModel()

    XCTAssertTrue(viewModel.canAnalyze)
    viewModel.analyze(trigger: .phoneButton)
    XCTAssertEqual(viewModel.analysisPhase, .sending)
    await waitUntil(timeout: 10) { viewModel.analysisPhase != .sending }

    XCTAssertEqual(viewModel.analysisPhase, .done)
    XCTAssertEqual(viewModel.analysis?.glassesLines, ["555 timer, 2 LEDs", "Rails powered"])
    XCTAssertEqual(viewModel.analysis?.detail, "A 555 timer drives two LEDs.")
    XCTAssertEqual(viewModel.lastTrigger, .phoneButton)
    XCTAssertNotNil(viewModel.analyzedFrame)

    // The request carried the frame as a JPEG followed by the fixed prompt.
    let request = try XCTUnwrap(StubURLProtocol.requests.first)
    XCTAssertEqual(request.url, "https://api.anthropic.com/v1/messages")
    XCTAssertEqual(request.headers["x-api-key"], "test-key")
    XCTAssertEqual(request.headers["anthropic-version"], "2026-10-21")
    let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.body) as? [String: Any])
    XCTAssertEqual(body["model"] as? String, ClaudeClient.model)
    let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
    let content = try XCTUnwrap(messages.first?["content"] as? [[String: Any]])
    XCTAssertEqual(content.count, 2)
    let source = try XCTUnwrap(content[0]["source"] as? [String: Any])
    XCTAssertEqual(source["media_type"] as? String, "image/jpeg")
    let jpeg = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(source["data"] as? String)))
    XCTAssertEqual(Array(jpeg.prefix(2)), [0xFF, 0xD8])
    XCTAssertNotNil(UIImage(data: jpeg))
    XCTAssertEqual(content[1]["text"] as? String, "Identify the electronic components and describe the breadboard state")
  }

  func testAnalyzeWithoutFrameFailsWithoutCallingTheAPI() async throws {
    let viewModel = makeViewModel()
    await waitUntil(timeout: 5) { viewModel.hasActiveDevice }

    XCTAssertFalse(viewModel.canAnalyze)
    viewModel.analyze(trigger: .phoneButton)

    XCTAssertEqual(viewModel.analysisPhase, .failed)
    XCTAssertNotNil(viewModel.analysisErrorMessage)
    XCTAssertTrue(StubURLProtocol.requests.isEmpty)
  }

  func testAPIErrorSurfacesInThePanel() async throws {
    StubURLProtocol.respond(
      status: 401,
      body: #"{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}}"#)
    let viewModel = try await startStreamingViewModel()

    viewModel.analyze(trigger: .phoneButton)
    await waitUntil(timeout: 10) { viewModel.analysisPhase != .sending }

    XCTAssertEqual(viewModel.analysisPhase, .failed)
    XCTAssertEqual(viewModel.analysisErrorMessage?.contains("invalid x-api-key"), true)
    XCTAssertNil(viewModel.analysis)
  }

  func testGlassesSelectTriggersAnalysis() async throws {
    StubURLProtocol.respond(status: 200, body: Self.reply(text: "LED reversed\n---\nThe LED is in backwards."))
    let device = try XCTUnwrap(mockDevice)
    let viewModel = try await startStreamingViewModel()

    // Inputs attaches when the session starts; events injected earlier are dropped.
    await waitUntil(timeout: 15) { viewModel.inputsState == .active }
    XCTAssertEqual(viewModel.inputsState, .active)

    // A touchpad double tap arrives as a select from the captouch source.
    device.services.input.select(source: .captouch)
    await waitUntil(timeout: 10) { viewModel.analysisPhase == .done }

    XCTAssertEqual(viewModel.lastTrigger, .touchpadSelect)
    XCTAssertEqual(viewModel.analysis?.glassesLines, ["LED reversed"])
    XCTAssertEqual(StubURLProtocol.requests.count, 1)
  }

  // MARK: - Helpers

  private func makeViewModel() -> CameraViewModel {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [StubURLProtocol.self]
    let claude = ClaudeClient(apiKey: "test-key", session: URLSession(configuration: configuration))
    let viewModel = CameraViewModel(wearables: Wearables.shared, claude: claude)
    self.viewModel = viewModel
    return viewModel
  }

  private func startStreamingViewModel() async throws -> CameraViewModel {
    let viewModel = makeViewModel()
    await waitUntil(timeout: 5) { viewModel.hasActiveDevice }
    viewModel.startSession()
    await waitUntil(timeout: 5) { viewModel.isSessionActive }
    await viewModel.startStreaming()
    await waitUntil(timeout: 10) { viewModel.isStreaming && viewModel.currentVideoFrame != nil }
    return viewModel
  }

  private static func reply(text: String) -> String {
    let payload: [String: Any] = [
      "id": "msg_test",
      "type": "message",
      "role": "assistant",
      "model": "claude-opus-5-5",
      "content": [["type": "thinking", "thinking": ""], ["type": "text", "text": text]],
      "stop_reason": "end_turn",
      "usage": ["input_tokens": 1200, "output_tokens": 40],
    ]
    // Force-try is fine: the payload is a literal.
    // swiftlint:disable:next force_try
    return String(decoding: try! JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
  }
}

/// Polls a main-actor condition until it holds or the timeout passes.
@MainActor
private func waitUntil(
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
private final class StubURLProtocol: URLProtocol, @unchecked Sendable {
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
