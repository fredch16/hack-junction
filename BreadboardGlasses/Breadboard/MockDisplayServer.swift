//
// MockDisplayServer.swift
//
// Debug-only helpers for working without glasses:
//
// - `MockDisplayServer` serves the mock glasses display at http://127.0.0.1:9000/
//   through Mock Device Kit's test server. Open that URL in Chrome with the Meta
//   Ray-Ban Display Simulator extension to see and click the display at full size.
//   Only works while the app runs in the iOS Simulator.
// - `DemoSetup` (launch argument `--demo`) pairs a mock Meta Ray-Ban Display, powers
//   it on, puts it on, feeds it a video, starts the display server, then starts the
//   session and the stream, so the app opens straight into a running tutor.
//

#if DEBUG

import Foundation
import MWDATMockDevice

@MainActor
enum MockDisplayServer {
  static let port: UInt16 = 9000
  private(set) static var url: URL?
  private static var starting = false

  /// Starts the server once; later calls do nothing.
  static func start() {
    guard url == nil, !starting else { return }
    starting = true
    Task {
      do {
        let actual = try await MockDeviceKit.shared.startTestServer(port: port)
        url = URL(string: "http://127.0.0.1:\(actual)/")
        NSLog("[BreadboardGlasses] Mock display preview at http://127.0.0.1:\(actual)/")
      } catch {
        NSLog("[BreadboardGlasses] Mock display server failed: \(error)")
      }
      starting = false
    }
  }
}

@MainActor
enum DemoSetup {
  static var isRequested: Bool { ProcessInfo.processInfo.arguments.contains("--demo") }

  /// Pairs and wears a display mock fed with `video` (default: the bundled clip).
  /// Returns the device so the debug menu can show it.
  static func run(video: URL? = nil) -> MockGlasses? {
    MockDeviceKit.shared.enable()
    let device: MockGlasses
    do {
      device = try MockDeviceKit.shared.pairGlasses(model: .metaRayBanDisplay)
    } catch {
      NSLog("[BreadboardGlasses] Demo pairing failed: \(error)")
      return nil
    }
    device.powerOn()
    device.don()
    if let video = video ?? demoVideo() {
      device.services.camera.setCameraFeed(fileURL: video)
    }
    MockDisplayServer.start()
    return device
  }

  private static var didAutostart = false

  /// In `--demo`, starts the session and the stream once the mock is connected, so
  /// the tutor is running without touching the phone.
  static func autostart(_ viewModel: CameraViewModel) async {
    guard isRequested, !didAutostart else { return }
    didAutostart = true
    while !viewModel.hasActiveDevice {
      try? await Task.sleep(for: .milliseconds(200))
    }
    viewModel.startSession()
    while !viewModel.isSessionActive {
      try? await Task.sleep(for: .milliseconds(200))
    }
    await viewModel.startStreaming()
  }

  /// The newest saved recording, else the clip that ships with the app.
  private static func demoVideo() -> URL? {
    RecordingStore.list().first?.url ?? Bundle.main.url(forResource: "plant", withExtension: "mp4")
  }
}

#endif
