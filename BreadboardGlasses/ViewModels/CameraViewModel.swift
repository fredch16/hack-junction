/*
 * Copyright (c) Meta Platforms, Inc. and affiliates.
 * All rights reserved.
 *
 * This source code is licensed under the license found in the
 * LICENSE file in the root directory of this source tree.
 */

import AVFoundation
import MWDATCamera
import MWDATCore
import MWDATDisplay
import MWDATInputs
import Observation
import os
import SwiftUI
import UIKit

extension TimeInterval {
  /// Formats a duration as `mm:ss`.
  var formattedRecordingTime: String {
    let minutes = Int(self) / 60
    let seconds = Int(self) % 60
    return String(format: "%02d:%02d", minutes, seconds)
  }
}

/// A capture awaiting preview/share — a still photo or a recorded video file.
/// Drives a single `.sheet(item:)` so photo and video share one presentation.
enum CapturePreview: Identifiable {
  case photo(UIImage)
  case video(URL)

  var id: String {
    switch self {
    case .photo: return "photo"
    case .video(let url): return "video:\(url.absoluteString)"
    }
  }
}

/// Where the current Claude request stands. Drives the Analyze button and the result panel.
enum AnalysisPhase: Equatable {
  case idle
  case sending
  case done
  case failed
}

/// Drives the camera screen by exercising the SDK's camera lifecycle as explicit
/// steps: create/start a `DeviceSession`, add and start a `Stream`, capture or
/// record, stop the stream, end the session. Owns the screen-scoped pieces —
/// active-device monitoring, the `DeviceSession`, and its `Stream`. The UI binds to
/// the SDK's own `DeviceSessionState` / `StreamState` so the sample shows the real
/// state machine.
@Observable
@MainActor
final class CameraViewModel {
  // MARK: - Device

  /// Whether an eligible device is currently active. Drives the "Put on your
  /// glasses" placeholder. Sourced from the auto device selector.
  private(set) var hasActiveDevice: Bool = false

  // MARK: - Session state (bound directly to the SDK)

  /// The device session's state, mirrored from `DeviceSession.statePublisher`.
  /// `.idle`/`.stopped` mean no live session.
  var sessionState: DeviceSessionState = .idle

  // MARK: - Preview

  /// The latest decoded preview frame. Read only by the isolated `LivePreviewView`
  /// so the ~24fps updates don't re-render the whole screen.
  var currentVideoFrame: UIImage?
  var hasReceivedFirstFrame: Bool = false

  /// The stream's state, mirrored from `Stream.statePublisher`. `.stopped` means
  /// no live stream.
  var streamState: StreamState = .stopped

  // MARK: - Capture preview

  /// The capture currently shown in the preview/share sheet (photo or video).
  var activePreview: CapturePreview?
  var isCapturingPhoto: Bool = false

  // MARK: - Analysis

  var analysisPhase: AnalysisPhase = .idle
  /// The latest successful reply; stays on screen until the next one replaces it.
  var analysis: BreadboardAnalysis?
  var analysisErrorMessage: String?
  /// The frame that was sent for the current request, shown as a thumbnail.
  var analyzedFrame: UIImage?
  /// What asked for the current (or latest) analysis.
  var lastTrigger: AnalysisTrigger?
  /// The Inputs capability's state, mirrored from `GlassesInputs` for the status line.
  var inputsState: InputsState = .inactive
  /// The Display capability's state; `nil` when the glasses have no display (or no
  /// session is running), in which case the reply is shown on the phone only.
  var displayState: DisplayState?
  /// The device whose display is attached. Lets the DEBUG mock preview find the
  /// matching simulated glasses.
  var displayDeviceId: DeviceIdentifier?

  var hasDisplay: Bool { displayState != nil }
  var isDisplayStarted: Bool { displayState == .started }
  /// Human-readable display state for the status line. `DisplayState` has no
  /// `description`; "none" covers glasses without a display. Mapped here rather
  /// than in the view: importing MWDATDisplay next to SwiftUI makes `Text`,
  /// `Button` and `Image` ambiguous.
  var displayStateText: String {
    switch displayState {
    case .starting: return "starting"
    case .started: return "started"
    case .stopping: return "stopping"
    case .stopped: return "stopped"
    case nil: return "none"
    }
  }

  var isAnalyzing: Bool { analysisPhase == .sending }
  /// A frame is on hand to send: while streaming, or frozen on the last one while paused.
  var canAnalyze: Bool { currentVideoFrame != nil && !isAnalyzing }

  // MARK: - Video recording

  var isRecording: Bool = false
  /// Wall-clock start of the active recording (first written frame), mirrored from the
  /// recorder. Drives the isolated `RecordingTimerLabel`'s `TimelineView`, so the timer
  /// counts continuously — including through a stream pause. `nil` when not recording.
  var recordingStartDate: Date?
  /// Whether to record the glasses-microphone (Bluetooth HFP) audio into videos
  /// (sound-in-video). Toggled from the mic button shown while streaming.
  /// Off by default: replay through the Mock Device Kit uses video only, and the glasses
  /// mic path (Bluetooth HFP) is what crashes the simulator's audio engine.
  var includeAudioInStream: Bool = false
  /// Mic denied — iOS won't re-prompt. Drives the toggle's disabled look + tap-to-Settings.
  /// Still required for glasses audio: iOS gates HFP capture behind mic permission too.
  var micDenied: Bool { AVAudioApplication.shared.recordPermission == .denied }

  // MARK: - Errors

  /// Drives the single error alert. Uses the SDK's own `localizedDescription`
  /// rather than an app-maintained error map.
  var showError: Bool = false
  var errorMessage: String = ""

  /// Drives the confirm prompt shown before the camera-permission redirect to the
  /// Meta AI app — surfaced only when permission isn't already granted.
  var showCameraPermissionRedirectConfirm: Bool = false

  // MARK: - Derived session state

  var isSessionStarting: Bool { sessionState == .starting }
  var isSessionActive: Bool { sessionState == .started }
  /// A session exists and is connected (or connecting); a stream can be started.
  var hasSession: Bool {
    switch sessionState {
    case .starting, .started, .paused, .stopping: return true
    case .idle, .stopped: return false
    }
  }

  /// Human-readable session state for the status line.
  var sessionStateText: String { sessionState.description }

  // MARK: - Derived stream state

  var isStreaming: Bool { streamState == .streaming }
  /// A stream is attached (in any non-terminal state).
  var hasStream: Bool { streamState != .stopped }

  /// A session or stream start/stop is in flight. The UI shows a spinner and
  /// disables the controls until the SDK settles on a stable state, so transient
  /// states never need their own controls or labels.
  var isBusy: Bool {
    isSessionStarting || sessionState == .stopping
      || streamState == .starting || streamState == .waitingForDevice || streamState == .stopping
  }

  /// Human-readable stream state for the status line. `StreamState` has no
  /// `description`, so map it here.
  var streamStateText: String {
    switch streamState {
    case .streaming: return "streaming"
    case .starting: return "starting"
    case .waitingForDevice: return "waiting for device"
    case .stopping: return "stopping"
    case .stopped: return "stopped"
    case .paused: return "paused"
    }
  }

  /// The stream is paused (device-initiated, e.g. a single cap-touch tap). The
  /// last frame is retained, so the preview can stay on screen frozen.
  var isPaused: Bool { streamState == .paused }

  /// The preview surface (live frames, or the last held frame) should fill the
  /// screen: while streaming, while paused (frozen on the last frame), or while
  /// tearing down with a last frame so the stop loader overlays the preview.
  var showsLivePreview: Bool {
    isStreaming
      || ((streamState == .paused || streamState == .stopping) && currentVideoFrame != nil)
  }

  // MARK: - Private

  @ObservationIgnored private let wearables: WearablesInterface
  @ObservationIgnored private let deviceSelector: AutoDeviceSelector
  @ObservationIgnored private var deviceSession: DeviceSession?
  @ObservationIgnored private var camera: MWDATCamera.Camera?
  @ObservationIgnored private var isStoppingForBackground: Bool = false
  @ObservationIgnored private var backgroundStopSuppressionTask: Task<Void, Never>?

  @ObservationIgnored private let videoRecorder = VideoRecorder()
  // Decodes compressed hvc1 frames for on-screen preview. Not required for
  // recording — the passthrough writer handles compressed frames directly.
  @ObservationIgnored private let videoFrameDecoder = VideoFrameDecoder()

  @ObservationIgnored private var deviceMonitorTask: Task<Void, Never>?
  @ObservationIgnored private var appLifecycleTask: Task<Void, Never>?
  @ObservationIgnored private let sessionTokenBag = ListenerTokenBag()
  @ObservationIgnored private let streamTokenBag = ListenerTokenBag()

  @ObservationIgnored private let photoCaptureFailureMessage =
    "Couldn't capture photo. There may not be enough storage, or another capture is in progress. Try again in a few moments."
  @ObservationIgnored private let backgroundStopErrorSuppressionTimeout: Duration

  @ObservationIgnored private let claude: ClaudeClient
  @ObservationIgnored private let log: SessionLogger
  /// Frames seen on the current stream; the frame callback runs off the main actor.
  @ObservationIgnored private let frameCounter = OSAllocatedUnfairLock(initialState: 0)
  @ObservationIgnored private let glassesInputs = GlassesInputs()
  @ObservationIgnored private let glassesDisplay = GlassesDisplay()
  @ObservationIgnored private var analysisTask: Task<Void, Never>?
  @ObservationIgnored private var lastAcceptedTriggerAt: ContinuousClock.Instant?

  /// The frame sent to Claude is a video frame, not a photo capture: a still crosses
  /// on the file-transfer channel, which takes the session's other capabilities
  /// (Inputs, Display) down with it. So ask for the largest frames, and fewer of
  /// them — the SDK lowers resolution, then frame rate, on its own when Bluetooth
  /// bandwidth runs short. Tune here if frames arrive too compressed to read.
  private static let streamResolution: StreamingResolution = .high
  private static let streamFrameRate: UInt = 15

  /// Glasses gestures can arrive twice for one intent (a capture-button double press
  /// is delivered as a short press followed by a double press), so triggers closer
  /// together than this are treated as one.
  private static let triggerDebounce: Duration = .seconds(1)

  // MARK: - Init

  init(
    wearables: WearablesInterface,
    claude: ClaudeClient = ClaudeClient(),
    log: SessionLogger = .shared,
    backgroundStopErrorSuppressionTimeout: Duration = .seconds(5)
  ) {
    self.wearables = wearables
    self.claude = claude
    self.log = log
    self.deviceSelector = AutoDeviceSelector(wearables: wearables)
    self.backgroundStopErrorSuppressionTimeout = backgroundStopErrorSuppressionTimeout
    startDeviceMonitoring()
    startAppLifecycleMonitoring()
    configureGlassesInputs()
    configureGlassesDisplay()
  }

  isolated deinit {
    deviceMonitorTask?.cancel()
    appLifecycleTask?.cancel()
    backgroundStopSuppressionTask?.cancel()
    analysisTask?.cancel()
    deviceSession?.stop()
  }

  // MARK: - Lifecycle step 1: session

  /// Creates and starts a `DeviceSession` (no stream yet). This is the first
  /// explicit step — a session can stay connected with no active stream. The
  /// state observer drives `sessionState`; we only seed an optimistic
  /// `.starting` so the UI reflects the in-flight request immediately.
  func startSession() {
    guard !hasSession else { return }
    do throws(DeviceSessionError) {
      let session = try wearables.createSession(deviceSelector: deviceSelector)
      deviceSession = session
      log.log(.session, "session_created", ["deviceId": LogValue(session.deviceId)])
      // Subscribe before start() so no initial state transitions are missed.
      observeSession(session)
      // Reflect the in-flight request immediately; the observer drives it onward.
      sessionState = .starting
      try session.start()
    } catch {
      handleSessionError(error)
      sessionState = .idle
      cleanupSession()
    }
  }

  /// Stops the stream (if any) and ends the device session. `stop()` is terminal;
  /// the SDK cascades the stop to the stream and the state observers clean up
  /// when `.stopped` arrives.
  func endSession() {
    guard let session = deviceSession else { return }
    // Reflect the in-flight stop immediately so the controls disable at once; the
    // state observer drives it onward to `.stopped`.
    sessionState = .stopping
    log.log(.session, "session_stop_requested")
    // Remove Inputs and stop Display while the session can still answer; stop()
    // cascades to the rest.
    glassesInputs.detach()
    detachGlassesDisplay()
    session.stop()
  }

  // MARK: - Lifecycle step 2: stream

  /// Adds a `Stream` to the started session and starts it. Requires a session in
  /// `.started`. Camera permission is checked first (a query, no redirect); if it
  /// isn't already granted, the actual request — which redirects to the Meta AI
  /// app — is deferred to `confirmCameraPermissionRedirect()` so the app-switch is
  /// confirmed, not a surprise.
  func startStreaming() async {
    guard let session = deviceSession, session.state == .started else {
      showError("Start a session before previewing.")
      return
    }
    guard camera == nil else { return }

    do {
      let status = try await wearables.checkPermissionStatus(.camera)
      log.log(.permission, "camera_permission_checked", ["status": .describing(status)])
      if status == .granted {
        beginStream(on: session)
      } else {
        showCameraPermissionRedirectConfirm = true
      }
    } catch {
      log.log(.error, "camera_permission_check_failed", ["message": "\(error.localizedDescription)"])
      showError(error.localizedDescription)
    }
  }

  /// Confirmed from the permission prompt: requests camera access — this opens the
  /// Meta AI app and resumes when the user returns — then starts the stream if
  /// access was granted.
  func confirmCameraPermissionRedirect() async {
    showCameraPermissionRedirectConfirm = false
    guard let session = deviceSession, session.state == .started, camera == nil else { return }
    do {
      let status = try await wearables.requestPermission(.camera)
      log.log(.permission, "camera_permission_requested", ["status": .describing(status)])
      guard status == .granted else {
        showError("Camera permission denied")
        return
      }
    } catch {
      log.log(.error, "camera_permission_request_failed", ["message": "\(error.localizedDescription)"])
      showError(error.localizedDescription)
      return
    }
    beginStream(on: session)
  }

  /// Creates the camera `Stream` on the started session and starts it. Callers
  /// must have ensured camera permission is granted first.
  private func beginStream(on session: DeviceSession) {
    guard camera == nil else { return }
    // hvc1 (compressed HEVC) so frames can be written to file in passthrough mode.
    // Glasses-mic (Bluetooth HFP) audio for sound-in-video is captured app-side by
    // AudioCaptureHandler, so the SDK stream needs only the public video config (no audio codec).
    let config = StreamConfiguration(
      videoCodec: VideoCodec.hvc1,
      resolution: Self.streamResolution,
      frameRate: Self.streamFrameRate
    )

    do {
      // Add the consolidated `Camera` capability and stream through `camera.stream`.
      guard let newCamera = try session.addCamera(config: config) else {
        showError("Couldn't create the camera. Try again.")
        return
      }
      camera = newCamera
      frameCounter.withLock { $0 = 0 }
      log.log(.stream, "stream_requested", [
        "codec": "hvc1", "resolution": .describing(Self.streamResolution), "frameRate": .int(Int(Self.streamFrameRate)),
      ])
      // Subscribe before start() so no initial state transitions are missed.
      setupStreamListeners(for: newCamera.stream)
      // Reflect the in-flight request immediately; the observer drives it onward.
      streamState = .starting
      newCamera.stream.start()
    } catch {
      camera = nil
      showError(error.localizedDescription)
    }
  }

  /// Stops the camera stream but keeps the `DeviceSession` connected, so
  /// streaming can be started again without re-creating the session. The stream
  /// `.stopped` observer performs the teardown — we don't eagerly reset here.
  func stopStreaming() {
    guard let activeCamera = camera else { return }
    videoRecorder.prepareToStop()
    // Reflect the in-flight request immediately; the observer drives it onward.
    streamState = .stopping
    // Stopping the camera cascades to its stream child and detaches the camera from the
    // session, so streaming can be started again with a fresh `addCamera()`.
    activeCamera.stop()
  }

  // MARK: - Capture

  func capturePhoto() {
    guard !isCapturingPhoto, isStreaming else {
      showError(photoCaptureFailureMessage)
      return
    }
    isCapturingPhoto = true
    let success = camera?.stream.capturePhoto(format: .jpeg) ?? false
    if !success {
      isCapturingPhoto = false
      showError(photoCaptureFailureMessage)
    }
  }

  func toggleRecording() {
    if isRecording {
      Task { await stopVideoRecording() }
    } else {
      startVideoRecording()
    }
  }

  func startVideoRecording() {
    guard isStreaming, !isRecording else { return }
    // Flip the intent flag synchronously so the toggle and UI don't lag the
    // frame-driven recorder; the file starts on the next frame.
    isRecording = true
    log.log(.recording, "recording_requested", ["includeAudio": .bool(includeAudioInStream)])
    // If the glasses mic isn't available, flip the mic off so the button reflects that this
    // recording is video-only (the phone mic is never used). Left off afterward — the user can
    // re-tap the mic to turn it back on.
    videoRecorder.prepareToStart(includeAudio: includeAudioInStream) { [weak self] in
      Task { @MainActor in self?.includeAudioInStream = false }
    }
  }

  func stopVideoRecording() async {
    guard isRecording else { return }
    isRecording = false
    recordingStartDate = nil
    // The writer starts on the first frame after the shutter opens. If stop lands
    // before that frame arrives, wait briefly (shutter still open) so even a quick
    // recording finalizes to a file and reliably opens the preview.
    var elapsedNanos: UInt64 = 0
    while !videoRecorder.isRecording, elapsedNanos < 500_000_000 {
      try? await Task.sleep(nanoseconds: 25_000_000)
      elapsedNanos += 25_000_000
    }
    // Show a preview/share sheet (mirrors the photo flow) for the finalized file.
    switch await videoRecorder.stopRecording() {
    case .completed(let url):
      log.log(.recording, "recording_saved", ["file": "\(url.lastPathComponent)"])
      activePreview = .video(url)
    case .noRecording:
      log.log(.error, "recording_never_started")
      // Reached only after the intent guard + start wait, so while streaming this
      // means the recording never started (e.g. the writer failed to start).
      showError("Couldn't start recording. Try again.")
    case .failed:
      log.log(.error, "recording_failed")
      showError("Recording couldn't be saved. Try again.")
    }
  }

  // MARK: - Analysis

  /// Sends the latest camera frame to Claude and publishes the reply. Called by the
  /// Analyze button and by glasses gestures. One request at a time: a trigger that
  /// arrives while a request is in flight, or right on the heels of another, is dropped.
  func analyze(trigger: AnalysisTrigger) {
    guard !isAnalyzing else { return }
    let now = ContinuousClock.now
    if let last = lastAcceptedTriggerAt, now - last < Self.triggerDebounce { return }
    lastAcceptedTriggerAt = now
    lastTrigger = trigger
    log.log(.api, "analysis_triggered", ["trigger": "\(trigger.rawValue)"])

    // The last decoded frame is kept while the stream is paused, so a paused
    // (frozen) preview can still be analyzed.
    guard let frame = currentVideoFrame else {
      failAnalysis("No camera frame yet. Start the preview first.")
      return
    }
    guard let jpegData = ClaudeClient.jpegData(for: frame) else {
      failAnalysis("Couldn't encode the camera frame.")
      return
    }

    analyzedFrame = frame
    analysisErrorMessage = nil
    analysisPhase = .sending
    refreshGlassesDisplay()
    log.log(.api, "analysis_request", ["imageBytes": .int(jpegData.count), "model": "\(ClaudeClient.model)"])
    let startedAt = ContinuousClock.now
    analysisTask = Task { [weak self, claude] in
      do {
        let result = try await claude.analyze(jpegData: jpegData)
        self?.finishAnalysis(result)
      } catch {
        let elapsed = ContinuousClock.now - startedAt
        self?.log.log(.api, "analysis_failed", [
          "latencyMs": .int(Int(elapsed / .milliseconds(1))), "message": "\(error.localizedDescription)",
        ])
        self?.failAnalysis(error.localizedDescription)
      }
    }
  }

  private func finishAnalysis(_ result: BreadboardAnalysis) {
    log.log(.api, "analysis_reply", [
      "model": "\(result.model)",
      "latencyMs": .int(result.latencyMs),
      "httpStatus": .int(result.httpStatus),
      "inputTokens": LogValue(result.inputTokens),
      "outputTokens": LogValue(result.outputTokens),
      "stopReason": LogValue(result.stopReason),
      "requestId": LogValue(result.requestID),
      "attempts": .int(result.attempts),
      "glassesLines": "\(result.glassesLines.joined(separator: " / "))",
    ])
    analysis = result
    analysisErrorMessage = nil
    analysisPhase = .done
    refreshGlassesDisplay()
  }

  private func failAnalysis(_ message: String) {
    analysisErrorMessage = message
    analysisPhase = .failed
    refreshGlassesDisplay()
  }

  /// Routes glasses gestures (touchpad double tap, Neural Band tap, capture and
  /// action buttons) into `analyze(trigger:)`.
  private func configureGlassesInputs() {
    glassesInputs.onTrigger = { [weak self] trigger in
      self?.analyze(trigger: trigger)
    }
    glassesInputs.onStateChange = { [weak self] state in
      self?.inputsState = state
      self?.log.log(.inputs, "inputs_state", ["state": "\(state.description)"])
    }
    glassesInputs.onEvent = { [weak self] description, deviceTimestampMs in
      self?.log.log(.inputs, "input_event", ["event": "\(description)", "deviceTimestampMs": .int(Int(deviceTimestampMs))])
    }
    glassesInputs.onError = { [weak self] error in
      self?.log.log(.error, "inputs_error", ["message": "\(error.localizedDescription)"])
    }
    glassesInputs.onNote = { [weak self] note in
      self?.log.log(.inputs, "inputs_note", ["note": "\(note)"])
    }
  }

  // MARK: - Glasses display

  /// A tap on the card shown on the glasses asks for a fresh analysis.
  private func configureGlassesDisplay() {
    glassesDisplay.onTap = { [weak self] in
      self?.analyze(trigger: .displayTap)
    }
    glassesDisplay.onStateChange = { [weak self] state in
      self?.displayState = state
      self?.log.log(.display, "display_state", ["state": .describing(state)])
    }
    glassesDisplay.onNote = { [weak self] note in
      self?.log.log(.display, "display_note", ["note": "\(note)"])
    }
  }

  /// Adds the Display capability when the session's glasses have a display; other
  /// glasses simply run phone-only. Safe to call again for the same session.
  private func attachGlassesDisplay(to session: DeviceSession) {
    guard glassesDisplay.attach(to: session) else {
      displayState = nil
      displayDeviceId = nil
      return
    }
    displayDeviceId = session.deviceId
    displayState = glassesDisplay.state
    refreshGlassesDisplay()
  }

  private func detachGlassesDisplay() {
    glassesDisplay.detach()
    displayState = nil
    displayDeviceId = nil
  }

  /// Puts the screen matching the analysis phase on the glasses. Every send
  /// replaces the whole display, so this is called on each phase change and again
  /// when a paused session resumes.
  private func refreshGlassesDisplay() {
    guard glassesDisplay.isAttached else { return }
    switch analysisPhase {
    case .idle:
      glassesDisplay.showReady()
    case .sending:
      glassesDisplay.showWorking()
    case .done:
      glassesDisplay.showResult(lines: analysis?.glassesLines ?? [])
    case .failed:
      glassesDisplay.showError(analysisErrorMessage ?? "Analysis failed")
    }
  }

  // MARK: - Dismissers

  func dismissError() {
    showError = false
  }

  func dismissCapturePreview() {
    guard let preview = activePreview else { return }
    activePreview = nil
    discardPreview(preview)
  }

  /// Closing the preview keeps the file: recordings live in `RecordingStore` so they
  /// can be shared later or replayed through the Mock Device Kit. Photos are held in
  /// memory, so there's nothing on disk for them either.
  func discardPreview(_ preview: CapturePreview) {}

  // MARK: - Device monitoring

  /// Monitors device availability only — does NOT create sessions. Session
  /// creation is deferred to `startSession()` to avoid races.
  private func startDeviceMonitoring() {
    deviceMonitorTask = Task { [weak self] in
      guard let self else { return }
      for await deviceId in deviceSelector.activeDeviceStream() {
        hasActiveDevice = deviceId != nil
        log.log(.device, "active_device", ["deviceId": LogValue(deviceId)])
      }
    }
  }

  private func startAppLifecycleMonitoring() {
    appLifecycleTask = Task { [weak self] in
      guard let self else { return }
      for await _ in NotificationCenter.default.notifications(named: UIApplication.didEnterBackgroundNotification) {
        self.handleDidEnterBackground()
      }
    }
  }

  private func handleDidEnterBackground() {
    log.log(.app, "background_session_stop", ["hadStream": .bool(hasStream)])
    guard hasSession, hasStream, sessionState != .stopping else { return }

    beginBackgroundStopErrorSuppression()
    endSession()
  }

  private func beginBackgroundStopErrorSuppression() {
    isStoppingForBackground = true
    backgroundStopSuppressionTask?.cancel()
    let timeout = backgroundStopErrorSuppressionTimeout
    backgroundStopSuppressionTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: timeout)
      guard let self, !Task.isCancelled else { return }
      // Bound the suppression window so a stalled teardown cannot hide
      // unrelated later errors indefinitely.
      self.isStoppingForBackground = false
      self.backgroundStopSuppressionTask = nil
    }
  }

  private func endBackgroundStopErrorSuppression() {
    backgroundStopSuppressionTask?.cancel()
    backgroundStopSuppressionTask = nil
    isStoppingForBackground = false
  }

  // MARK: - Session observation

  private func observeSession(_ session: DeviceSession) {
    session.statePublisher.listen { [weak self] state in
      Task { @MainActor in self?.handleSessionStateChange(state) }
    }.store(in: sessionTokenBag)
    session.errorPublisher.listen { [weak self] error in
      Task { @MainActor in self?.handleSessionError(error) }
    }.store(in: sessionTokenBag)
  }

  private func handleSessionStateChange(_ state: DeviceSessionState) {
    sessionState = state
    log.log(.session, "session_state", ["state": "\(state.description)"])
    // Keep the phone awake while connected: locking it backgrounds the app, which
    // ends the session (see `handleDidEnterBackground`).
    UIApplication.shared.isIdleTimerDisabled = hasSession
    switch state {
    case .started:
      // Capabilities can only be added to a started session. Also runs when a paused
      // session resumes; attaching is a no-op for capabilities that are still alive.
      if let session = deviceSession {
        glassesInputs.attach(to: session)
        attachGlassesDisplay(to: session)
      }
    case .stopped:
      endBackgroundStopErrorSuppression()
      glassesInputs.detach()
      detachGlassesDisplay()
      cleanupSession()
    case .idle, .starting, .paused, .stopping:
      break
    }
  }

  private func handleSessionError(_ error: DeviceSessionError) {
    log.log(.error, "session_error", [
      "message": "\(error.localizedDescription)", "suppressed": .bool(isStoppingForBackground),
    ])
    // Backgrounding the app intentionally ends the preview session; the SDK can
    // still emit teardown errors while that stop converges, and surfacing those
    // would show a false "something went wrong" alert on return.
    guard !isStoppingForBackground else { return }
    // All session errors surface through the single alert, including
    // `datAppOnTheGlassesUpdateRequired`, which the SDK delivers as a one-shot event.
    showError(error.localizedDescription)
  }

  /// Terminal session cleanup — drop the reference and observers so the next
  /// `startSession()` creates a fresh session.
  private func cleanupSession() {
    sessionTokenBag.clear()
    deviceSession = nil
  }

  // MARK: - Stream observation

  private func setupStreamListeners(for stream: MWDATCamera.Stream) {
    stream.statePublisher.listen { [weak self] state in
      Task { @MainActor in self?.handleStreamStateChange(state) }
    }.store(in: streamTokenBag)

    stream.videoFramePublisher.listen { [weak self] frame in
      guard let self else { return }
      self.logFrame(frame)

      // Append to the recorder (no-op unless recording) off the main actor so it
      // keeps writing while the app is backgrounded.
      self.appendVideoFrame(frame)

      // Decode the compressed hvc1 frame for preview off the main actor.
      let previewImage = self.videoFrameDecoder.decode(frame.sampleBuffer)

      Task { @MainActor [weak self] in
        guard let self else { return }
        // Keep the live surface stable while a capture preview is onscreen.
        if UIApplication.shared.applicationState != .background,
          activePreview == nil,
          !isCapturingPhoto,
          let image = previewImage
        {
          self.currentVideoFrame = image
          if !self.hasReceivedFirstFrame {
            self.hasReceivedFirstFrame = true
          }
        }
        // Capture the actual recording start (first written frame) once, so the timer
        // anchors to the clip's start and matches its duration.
        if self.isRecording, self.recordingStartDate == nil {
          self.recordingStartDate = self.videoRecorder.recordingStartDate
        }
      }
    }.store(in: streamTokenBag)

    stream.errorPublisher.listen { [weak self] error in
      Task { @MainActor in self?.handleStreamError(error) }
    }.store(in: streamTokenBag)

    stream.photoDataPublisher.listen { [weak self] data in
      Task { @MainActor in self?.handlePhotoData(data) }
    }.store(in: streamTokenBag)
  }

  private func handleStreamStateChange(_ state: StreamState) {
    streamState = state
    log.log(.stream, "stream_state", ["state": .describing(state)])
    if state == .stopped {
      // Terminal — finalize any recording, then converge teardown. Covers both
      // user-initiated stop and SDK auto-stop (disconnect, error, session end).
      Task { await stopVideoRecording() }
      clearStreamResources()
    }
  }

  /// Single stream-teardown convergence point.
  private func clearStreamResources() {
    streamTokenBag.clear()
    // Detach the camera (idempotent) so a subsequent addCamera() can register a new one. On the
    // user-stop and session-end paths the camera is already stopped, so this is a no-op; it is
    // load-bearing only when the stream terminates on its own (a stream-level error while the
    // session stays connected), since teardown cascades parent->child but not child->parent.
    camera?.stop()
    camera = nil
    streamState = .stopped
    currentVideoFrame = nil
    hasReceivedFirstFrame = false
  }

  /// One log record per received frame: its index on this stream, presentation time,
  /// whether it is a keyframe, and its compressed size.
  nonisolated private func logFrame(_ frame: VideoFrame) {
    let buffer = frame.sampleBuffer
    let index = frameCounter.withLock { count -> Int in
      defer { count += 1 }
      return count
    }
    let pts = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
    var isKeyframe = true
    if let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as? [[CFString: Any]],
      let first = attachments.first
    {
      isKeyframe = !(first[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
    }
    log.logFrame(index: index, ptsSeconds: pts, isKeyframe: isKeyframe, byteCount: CMSampleBufferGetTotalSampleSize(buffer))
  }

  /// Appends a frame to the recorder. `nonisolated` so it keeps writing while the
  /// app is backgrounded (the recorder is thread-safe).
  nonisolated private func appendVideoFrame(_ frame: VideoFrame) {
    videoRecorder.appendVideoFrame(frame.sampleBuffer)
  }

  private func handleStreamError(_ error: StreamError) {
    log.log(.error, "stream_error", [
      "message": "\(error.localizedDescription)", "suppressed": .bool(isStoppingForBackground),
    ])
    // Same bounded suppression window as `handleSessionError`: hide only the
    // expected teardown noise from an intentional background-driven stop.
    guard !isStoppingForBackground else { return }
    showError(error.localizedDescription)
  }

  private func handlePhotoData(_ data: PhotoData) {
    isCapturingPhoto = false
    if let image = UIImage(data: data.data) {
      activePreview = .photo(image)
    }
  }

  private func showError(_ message: String) {
    log.log(.error, "error_alert", ["message": "\(message)"])
    errorMessage = message
    showError = true
  }
}
