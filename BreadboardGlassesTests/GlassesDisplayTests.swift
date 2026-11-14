//
// GlassesDisplayTests.swift
//
// Display capability against Mock Device Kit: it attaches only to display-capable
// glasses, shows the tutor's card for each state, and a tap on the card advances the
// step. What the wearer would see is read back from the mock's rendered display.
//
// `testCardGallery` also saves each card's HTML. Set `TEST_RUNNER_GALLERY_DIR` on
// the xcodebuild command line to choose where they go.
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

  func testDisplayShowsTheStepThenTheVerdict() async throws {
    StubURLProtocol.respond(
      status: 200, body: claudeVerdictBody(status: "problem", message: "ESP32 not across gap", fix: "Straddle the center"))
    let device = try pair(.metaRayBanDisplay)
    let viewModel = try await startSession()

    await waitUntil(timeout: 15) { viewModel.isDisplayStarted }
    XCTAssertEqual(viewModel.displayDeviceId, device.deviceIdentifier)
    let probe = DisplayPreviewProbe(display: device.services.display)
    await probe.waitForText(["Step 1/6 · Seat the ESP32", "ESP32 across center gap", "Tap when done"])

    await viewModel.startStreaming()
    await waitUntil(timeout: 10) { viewModel.canCheck }
    viewModel.checkStep(trigger: .phoneButton)
    await waitUntil(timeout: 10) { viewModel.tutor.verdict != nil }
    await probe.waitForText(["ESP32 not across gap", "Straddle the center"])
  }

  func testTapOnTheCardAdvancesTheStep() async throws {
    let device = try pair(.metaRayBanDisplay)
    let viewModel = try await startSession()
    await waitUntil(timeout: 15) { viewModel.isDisplayStarted }
    let probe = DisplayPreviewProbe(display: device.services.display)
    await probe.waitForText(["Step 1/6"])

    let tapped = await probe.tapCard()
    XCTAssertTrue(tapped, "The step card should be tappable")
    await waitUntil(timeout: 10) { viewModel.tutor.stepIndex == 1 }
    XCTAssertEqual(viewModel.lastTrigger, .displayTap)
    await probe.waitForText(["Step 2/6 · Power rails"])
  }

  func testCheckFailureIsShownOnTheGlasses() async throws {
    StubURLProtocol.respond(
      status: 401,
      body: #"{"type":"error","error":{"type":"authentication_error","message":"invalid x-api-key"}}"#)
    let device = try pair(.metaRayBanDisplay)
    let viewModel = try await startSession()
    await waitUntil(timeout: 15) { viewModel.isDisplayStarted }
    let probe = DisplayPreviewProbe(display: device.services.display)
    await viewModel.startStreaming()
    await waitUntil(timeout: 10) { viewModel.canCheck }

    viewModel.checkStep(trigger: .phoneButton)
    await waitUntil(timeout: 10) { viewModel.tutor.errorMessage != nil }
    await probe.waitForText(["Check failed"])
  }

  func testGlassesWithoutDisplayRunPhoneOnly() async throws {
    StubURLProtocol.respond(status: 200, body: claudeVerdictBody(status: "done", message: "Looks right"))
    _ = try pair(.rayBanMeta)
    let viewModel = try await startSession()

    XCTAssertFalse(viewModel.hasDisplay)
    XCTAssertNil(viewModel.displayDeviceId)

    await viewModel.startStreaming()
    await waitUntil(timeout: 10) { viewModel.canCheck }
    viewModel.checkStep(trigger: .phoneButton)
    await waitUntil(timeout: 10) { viewModel.tutor.verdict != nil }
    XCTAssertEqual(viewModel.tutor.verdict?.status, .done)
    XCTAssertFalse(viewModel.hasDisplay)
  }

  /// Walks the tutor through its states and saves what the display shows for each.
  func testCardGallery() async throws {
    let device = try pair(.metaRayBanDisplay)
    let viewModel = try await startSession()
    let tutor = viewModel.tutor
    await waitUntil(timeout: 15) { viewModel.isDisplayStarted }
    let probe = DisplayPreviewProbe(display: device.services.display)
    await viewModel.startStreaming()
    await waitUntil(timeout: 10) { viewModel.canCheck }

    await probe.waitForText(["Step 1/6"])
    await save(probe, "1-step")

    tutor.next(); tutor.next(); tutor.next(); tutor.next()
    StubURLProtocol.respond(
      status: 200, body: claudeVerdictBody(status: "problem", message: "LED has no ground", fix: "Add black wire to − rail"))
    viewModel.checkStep(trigger: .phoneButton)
    await probe.waitForText(["LED has no ground"])
    await save(probe, "2-problem")

    StubURLProtocol.respond(status: 200, body: claudeVerdictBody(status: "done", message: "LED ground looks right"))
    viewModel.checkStep(trigger: .phoneButton)
    await probe.waitForText(["LED ground looks right"])
    await save(probe, "3-done")

    StubURLProtocol.respond(status: 200, body: claudeVerdictBody(status: "not_visible", message: "Can't see the LED", fix: "Look closer at the board"))
    viewModel.checkStep(trigger: .phoneButton)
    await probe.waitForText(["Can't see the LED"])
    await save(probe, "4-not-visible")

    StubURLProtocol.respond(status: 503, body: #"{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}"#)
    tutor.next()
    viewModel.checkStep(trigger: .phoneButton)
    await probe.waitForText(["Check failed"], timeout: 30)
    await save(probe, "5-error")

    tutor.next()
    await probe.waitForText(["Circuit complete"])
    await save(probe, "6-finished")
  }

  // MARK: - Helpers

  private func save(_ probe: DisplayPreviewProbe, _ name: String) async {
    guard let html = await probe.html() else {
      XCTFail("No HTML for \(name)")
      return
    }
    let attachment = XCTAttachment(string: html)
    attachment.name = "\(name).html"
    attachment.lifetime = .keepAlways
    add(attachment)
    if let dir = ProcessInfo.processInfo.environment["GALLERY_DIR"] {
      try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
      try? html.write(toFile: "\(dir)/\(name).html", atomically: true, encoding: .utf8)
    }
  }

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
    let viewModel = CameraViewModel(wearables: Wearables.shared, model: ClaudeClient.stubbed())
    viewModel.tutor.autoCheck = false
    self.viewModel = viewModel
    await waitUntil(timeout: 10) { viewModel.hasActiveDevice }
    viewModel.startSession()
    await waitUntil(timeout: 10) { viewModel.isSessionActive }
    return viewModel
  }
}
