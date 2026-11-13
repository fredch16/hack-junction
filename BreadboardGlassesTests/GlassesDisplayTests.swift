//
// GlassesDisplayTests.swift
//
// Display capability against Mock Device Kit: it attaches only to display-capable
// glasses, follows the analysis phase, and a tap on the card asks for an analysis.
// What the wearer would see is read back from the mock's rendered display.
//

@testable import BreadboardGlasses
import Foundation
import MWDATCore
import MWDATDisplay
import MWDATMockDevice
import UIKit
// ast-grep-ignore: swift-testing/swift/no-new-xctest
import XCTest

@MainActor
final class GlassesDisplayTests: XCTestCase {

  private var viewModel: CameraViewModel?

  override func setUp() async throws {
    try await super.setUp()
    try? Wearables.configure()
    MockDeviceKit.shared.enable()
    StubURLProtocol.reset()
  }

  override func tearDown() async throws {
    viewModel?.endSession()
    viewModel = nil
    await MockDeviceKit.shared.disable()
    try await super.tearDown()
  }

  func testDisplayFollowsTheAnalysis() async throws {
    StubURLProtocol.respond(
      status: 200, body: claudeReplyBody(text: "555 timer, 2 LEDs\nRails powered\nLED 2 reversed\n---\nDetail."))
    let device = try pair(.metaRayBanDisplay)
    let viewModel = try await startSession()

    await waitUntil(timeout: 15) { viewModel.isDisplayStarted }
    XCTAssertEqual(viewModel.displayDeviceId, device.deviceIdentifier)
    let probe = DisplayPreviewProbe(display: device.services.display)
    await probe.waitForLines(["Breadboard", "Tap to analyze"])

    await viewModel.startStreaming()
    await waitUntil(timeout: 10) { viewModel.canAnalyze }
    viewModel.analyze(trigger: .phoneButton)
    await waitUntil(timeout: 10) { viewModel.analysisPhase == .done }

    // The glasses show the three short lines, nothing else.
    await probe.waitForLines(["555 timer, 2 LEDs", "Rails powered", "LED 2 reversed"])
  }

  func testTapOnTheCardTriggersAnalysis() async throws {
    StubURLProtocol.respond(status: 200, body: claudeReplyBody(text: "LED reversed\n---\nDetail."))
    let device = try pair(.metaRayBanDisplay)
    let viewModel = try await startSession()
    await waitUntil(timeout: 15) { viewModel.isDisplayStarted }
    let probe = DisplayPreviewProbe(display: device.services.display)
    await probe.waitForLines(["Breadboard", "Tap to analyze"])
    await viewModel.startStreaming()
    await waitUntil(timeout: 10) { viewModel.canAnalyze }

    let tapped = await probe.tapCard()
    XCTAssertTrue(tapped, "The ready card should be tappable")
    await waitUntil(timeout: 10) { viewModel.analysisPhase == .done }

    XCTAssertEqual(viewModel.lastTrigger, .displayTap)
    await probe.waitForLines(["LED reversed"])
  }

  func testAnalysisFailureIsShownOnTheGlasses() async throws {
    StubURLProtocol.respond(
      status: 401,
      body: #"{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}}"#)
    let device = try pair(.metaRayBanDisplay)
    let viewModel = try await startSession()
    await waitUntil(timeout: 15) { viewModel.isDisplayStarted }
    let probe = DisplayPreviewProbe(display: device.services.display)
    await viewModel.startStreaming()
    await waitUntil(timeout: 10) { viewModel.canAnalyze }

    viewModel.analyze(trigger: .phoneButton)
    await waitUntil(timeout: 10) { viewModel.analysisPhase == .failed }

    // The error screen replaces "Analyzing…" once its send lands.
    var lines: [String] = []
    let deadline = ContinuousClock.now + .seconds(10)
    while ContinuousClock.now < deadline {
      lines = await probe.lines()
      if lines.first == "Error" { break }
      try? await Task.sleep(for: .milliseconds(100))
    }
    XCTAssertEqual(lines.first, "Error")
    XCTAssertEqual(lines.count, 2)
  }

  func testGlassesWithoutDisplayRunPhoneOnly() async throws {
    StubURLProtocol.respond(status: 200, body: claudeReplyBody(text: "LED reversed\n---\nDetail."))
    _ = try pair(.rayBanMeta)
    let viewModel = try await startSession()

    XCTAssertFalse(viewModel.hasDisplay)
    XCTAssertNil(viewModel.displayDeviceId)

    await viewModel.startStreaming()
    await waitUntil(timeout: 10) { viewModel.canAnalyze }
    viewModel.analyze(trigger: .phoneButton)
    await waitUntil(timeout: 10) { viewModel.analysisPhase == .done }
    XCTAssertEqual(viewModel.analysis?.glassesLines, ["LED reversed"])
    XCTAssertFalse(viewModel.hasDisplay)
  }

  func testLayoutKeepsThreeShortLines() {
    XCTAssertEqual(
      GlassesDisplay.layoutLines(["  555 timer  ", "", "- 2 LEDs", "Rails powered", "extra"]),
      ["555 timer", "2 LEDs", "Rails powered"])
    let long = String(repeating: "x", count: 40)
    let clipped = GlassesDisplay.layoutLines([long])
    XCTAssertEqual(clipped.first?.count, GlassesDisplay.maxCharactersPerLine)
    XCTAssertEqual(clipped.first?.hasSuffix("…"), true)
    XCTAssertEqual(GlassesDisplay.layoutLines(["one\ntwo"]), ["one", "two"])
  }

  // MARK: - Helpers

  private func pair(_ model: GlassesModel) throws -> MockGlasses {
    let device = try MockDeviceKit.shared.pairGlasses(model: model)
    device.powerOn()
    device.don()
    if let videoURL = Bundle.main.url(forResource: "plant", withExtension: "mp4") {
      device.services.camera.setCameraFeed(fileURL: videoURL)
    }
    return device
  }

  private func startSession() async throws -> CameraViewModel {
    let viewModel = CameraViewModel(wearables: Wearables.shared, claude: .stubbed())
    self.viewModel = viewModel
    await waitUntil(timeout: 10) { viewModel.hasActiveDevice }
    viewModel.startSession()
    await waitUntil(timeout: 10) { viewModel.isSessionActive }
    return viewModel
  }
}
