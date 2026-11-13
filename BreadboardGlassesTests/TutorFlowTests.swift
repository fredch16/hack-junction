//
// TutorFlowTests.swift
//
// Drives the tutor end to end on a mock device: a frame from the mock camera feed is
// checked against the current step through a stubbed Claude endpoint, glasses
// gestures advance the steps, and the session log records it all. No network and no
// API key are involved.
//

@testable import BreadboardGlasses
import Foundation
import MWDATCamera
import MWDATCore
import MWDATInputs
import MWDATMockDevice
import UIKit
// ast-grep-ignore: swift-testing/swift/no-new-xctest
import XCTest

@MainActor
final class TutorFlowTests: XCTestCase {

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

  func testCheckSendsFrameWithStepPromptAndPublishesVerdict() async throws {
    StubURLProtocol.respond(
      status: 200,
      body: claudeVerdictBody(status: "problem", message: "ESP32 not across gap", fix: "Move it to straddle", box: [0.1, 0.2, 0.6, 0.7]))
    let viewModel = try await startStreamingViewModel()
    let tutor = viewModel.tutor

    XCTAssertTrue(viewModel.canCheck)
    viewModel.checkStep(trigger: .phoneButton)
    await waitUntil(timeout: 10) { tutor.verdict != nil }

    XCTAssertEqual(tutor.verdict?.status, .problem)
    XCTAssertEqual(tutor.verdict?.message, "ESP32 not across gap")
    XCTAssertNotNil(tutor.verdict?.box)
    XCTAssertNotNil(tutor.verdictFrame)
    XCTAssertEqual(tutor.lastReply?.model, "claude-opus-5-5")

    // The request carried the frame as a JPEG followed by the step-1 prompt.
    let request = try XCTUnwrap(StubURLProtocol.requests.first)
    XCTAssertEqual(request.url, "https://api.anthropic.com/v1/messages")
    XCTAssertEqual(request.headers["x-api-key"], "test-key")
    XCTAssertEqual(request.headers["anthropic-version"], "2026-10-21")
    let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.body) as? [String: Any])
    XCTAssertEqual(body["model"] as? String, ClaudeClient.model)
    XCTAssertEqual((body["output_config"] as? [String: Any])?["effort"] as? String, "low")
    let messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
    let content = try XCTUnwrap(messages.first?["content"] as? [[String: Any]])
    XCTAssertEqual(content.count, 2)
    let source = try XCTUnwrap(content[0]["source"] as? [String: Any])
    XCTAssertEqual(source["media_type"] as? String, "image/jpeg")
    let jpeg = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(source["data"] as? String)))
    XCTAssertNotNil(UIImage(data: jpeg))
    let prompt = try XCTUnwrap(content[1]["text"] as? String)
    XCTAssertTrue(prompt.contains("Current step 1 of 6"))
  }

  func testGlassesSelectAdvancesAndClearsTheVerdict() async throws {
    StubURLProtocol.respond(status: 200, body: claudeVerdictBody(status: "done", message: "Looks right"))
    let device = try XCTUnwrap(mockDevice)
    let viewModel = try await startStreamingViewModel()
    let tutor = viewModel.tutor

    viewModel.checkStep(trigger: .phoneButton)
    await waitUntil(timeout: 10) { tutor.verdict?.status == .done }

    // Inputs attaches when the session starts; events injected earlier are dropped.
    await waitUntil(timeout: 15) { viewModel.inputsState == .active }
    // A touchpad double tap arrives as a select from the captouch source.
    device.services.input.select(source: .captouch)
    await waitUntil(timeout: 10) { tutor.stepIndex == 1 }

    XCTAssertEqual(viewModel.lastTrigger, .touchpadSelect)
    XCTAssertNil(tutor.verdict)

    // The next check asks about step 2.
    viewModel.checkStep(trigger: .phoneButton)
    await waitUntil(timeout: 10) { StubURLProtocol.requests.count == 2 }
    let body = try XCTUnwrap(JSONSerialization.jsonObject(with: StubURLProtocol.requests[1].body) as? [String: Any])
    let content = try XCTUnwrap((body["messages"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])
    XCTAssertTrue((content[1]["text"] as? String)?.contains("Current step 2 of 6") == true)
  }

  func testAPIErrorSurfacesWithoutLosingTheStep() async throws {
    StubURLProtocol.respond(
      status: 401,
      body: #"{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}}"#)
    let viewModel = try await startStreamingViewModel()
    let tutor = viewModel.tutor

    viewModel.checkStep(trigger: .phoneButton)
    await waitUntil(timeout: 10) { tutor.errorMessage != nil }

    XCTAssertEqual(tutor.errorMessage?.contains("invalid x-api-key"), true)
    XCTAssertNil(tutor.verdict)
    XCTAssertEqual(tutor.stepIndex, 0)
    XCTAssertFalse(tutor.isChecking)
  }

  func testUnparseableReplyIsAnError() async throws {
    StubURLProtocol.respond(status: 200, body: claudeReplyBody(text: "Looks like a breadboard."))
    let viewModel = try await startStreamingViewModel()

    viewModel.checkStep(trigger: .phoneButton)
    await waitUntil(timeout: 10) { viewModel.tutor.errorMessage != nil }
    XCTAssertNil(viewModel.tutor.verdict)
  }

  func testAutoCheckRunsWhileStreaming() async throws {
    StubURLProtocol.respond(status: 200, body: claudeVerdictBody(status: "in_progress", message: "Keep going"))
    let viewModel = try await startStreamingViewModel(autoCheck: true)

    await waitUntil(timeout: 15) { viewModel.tutor.verdict != nil }
    XCTAssertEqual(viewModel.tutor.verdict?.status, .inProgress)
    XCTAssertGreaterThanOrEqual(StubURLProtocol.requests.count, 1)
  }

  func testSessionLogRecordsStatesFramesAndLatency() async throws {
    StubURLProtocol.respond(status: 200, body: claudeVerdictBody(status: "done", message: "Looks right"))
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("log-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let log = SessionLogger(directory: directory)
    let viewModel = try await startStreamingViewModel(log: log)

    viewModel.checkStep(trigger: .phoneButton)
    await waitUntil(timeout: 10) { viewModel.tutor.verdict != nil }
    viewModel.advanceStep(trigger: .phoneButton)

    let url = try await log.exportJSON()
    let document = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    let events = try XCTUnwrap(document["events"] as? [[String: Any]])
    let names = Set(events.compactMap { $0["event"] as? String })
    for expected in [
      "session_created", "session_state", "camera_permission_checked", "stream_state", "frame",
      "trigger", "check_request", "check_reply", "tutor_step",
    ] {
      XCTAssertTrue(names.contains(expected), "missing \(expected)")
    }
    let reply = try XCTUnwrap(events.first { $0["event"] as? String == "check_reply" }?["data"] as? [String: Any])
    XCTAssertNotNil(reply["latencyMs"] as? Int)
    XCTAssertEqual(reply["status"] as? String, "done")
  }

  // MARK: - Helpers

  private func startStreamingViewModel(log: SessionLogger = .shared, autoCheck: Bool = false) async throws -> CameraViewModel {
    let viewModel = CameraViewModel(wearables: Wearables.shared, model: ClaudeClient.stubbed(), log: log)
    viewModel.tutor.autoCheck = autoCheck
    self.viewModel = viewModel
    await waitUntil(timeout: 5) { viewModel.hasActiveDevice }
    viewModel.startSession()
    await waitUntil(timeout: 5) { viewModel.isSessionActive }
    await viewModel.startStreaming()
    await waitUntil(timeout: 10) { viewModel.isStreaming && viewModel.currentVideoFrame != nil }
    return viewModel
  }
}
