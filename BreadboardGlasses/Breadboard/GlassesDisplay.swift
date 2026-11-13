//
// GlassesDisplay.swift
//
// Drives the 600x600 display on Meta Ray-Ban Display glasses through the DAT Display
// capability. Attaches to an already-started DeviceSession owned by CameraViewModel
// and shows one of four glanceable screens: ready, working, result, error.
//
// This file deliberately does not import SwiftUI: the Display DSL's `Text`, `Button`
// and `Image` would collide with SwiftUI's.
//

import MWDATCore
import MWDATDisplay

@MainActor
final class GlassesDisplay {
  // MARK: - Callbacks (all delivered on the main actor)

  /// The wearer tapped the card on the glasses (ready, result and error screens).
  var onTap: (() -> Void)?
  var onStateChange: ((DisplayState) -> Void)?
  /// Attach skipped (no display) / refused / send failed — for the session log.
  var onNote: ((String) -> Void)?

  var isAttached: Bool { display != nil }
  /// Mirrors `Display.state`; `nil` while detached.
  private(set) var state: DisplayState?

  // MARK: - Layout limits

  /// The user's brief: short text only, about three lines, large font.
  nonisolated static let maxLines = 3
  /// Characters per heading line before it is cut with an ellipsis. The SDK exposes
  /// no font metrics, so this is a starting value to tune on the glasses.
  nonisolated static let maxCharactersPerLine = 28
  /// The error detail is body-sized text, so it gets a little more room.
  nonisolated static let maxErrorCharacters = 40

  // MARK: - Private

  private enum Screen: Equatable {
    case ready
    case working
    case result([String])
    case error(String)
  }

  private var display: Display?
  /// Identity only, to keep `attach(to:)` idempotent; the view model owns the session.
  private weak var session: DeviceSession?
  private var tokens = ListenerTokenBag()
  private var stateTask: Task<Void, Never>?
  private var stateContinuation: AsyncStream<DisplayState>.Continuation?

  /// The screen the glasses should be showing; re-sent if the display restarts.
  private var currentScreen: Screen?
  /// The latest requested screen that has not been sent yet. A newer request
  /// overwrites it, so stale screens are never queued.
  private var pendingScreen: Screen?
  /// The single sender. Each `send` replaces the whole display, so two in flight at
  /// once could land out of order.
  private var sendTask: Task<Void, Never>?
  /// The display went down since the last send, so `currentScreen` is gone from the
  /// glasses and has to be sent again once it is back up.
  private var needsResend = false
  /// `start()` was called and no state change has been reported since.
  private var startRequested = false

  isolated deinit {
    stateTask?.cancel()
    sendTask?.cancel()
    stateContinuation?.finish()
    display?.stop()
  }

  // MARK: - Attach / detach

  /// Adds and starts the Display capability on a started session. Returns `false`
  /// when the session's device has no display or the capability would not attach;
  /// the app then simply runs phone-only. Idempotent for the same session.
  @discardableResult
  func attach(to session: DeviceSession) -> Bool {
    if display != nil {
      if self.session === session { return true }
      detach()
    }

    // Most glasses have no display, which is a fact about the hardware and not a
    // failure. Ask the device before asking the session.
    guard let device = session.device ?? Wearables.shared.deviceForIdentifier(session.deviceId) else {
      onNote?("display not attached: device \(session.deviceId) could not be resolved")
      return false
    }
    guard device.supportsDisplay() else {
      onNote?("display not attached: \(device.nameOrId()) has no display")
      return false
    }

    let capability: Display
    do throws(DeviceSessionError) {
      capability = try session.addDisplay()
    } catch {
      onNote?("display not attached: \(error.description)")
      return false
    }

    display = capability
    self.session = session
    currentScreen = nil
    pendingScreen = nil
    needsResend = false

    // Subscribe before start() so no transition is missed. The listener (arbitrary
    // thread) only yields; one task handles the states in order on the main actor.
    let (states, continuation) = AsyncStream.makeStream(of: DisplayState.self)
    stateContinuation = continuation
    let bag = ListenerTokenBag()
    tokens = bag
    capability.statePublisher.listen { state in
      continuation.yield(state)
    }.store(in: bag)
    stateTask = Task { [weak self] in
      for await state in states {
        self?.handle(state: state)
      }
    }

    update(state: capability.state)
    // `start()` returns nothing; `.started` on the publisher is the only sign that
    // the panel came up.
    startRequested = true
    capability.start()
    return true
  }

  /// Stops the display and drops its observers. Call before stopping the session.
  func detach() {
    sendTask?.cancel()
    sendTask = nil
    stateTask?.cancel()
    stateTask = nil
    stateContinuation?.finish()
    stateContinuation = nil
    tokens.clear()

    display?.stop()
    display = nil
    session = nil
    currentScreen = nil
    pendingScreen = nil
    needsResend = false
    startRequested = false
    state = nil
  }

  // MARK: - Screens

  /// Idle card: tells the wearer what a tap does.
  func showReady() {
    request(.ready)
  }

  func showWorking() {
    request(.working)
  }

  /// Shows the reply, clipped to three short heading lines.
  func showResult(lines: [String]) {
    request(.result(Self.layoutLines(lines)))
  }

  func showError(_ message: String) {
    let line = Self.layoutLines([message], maxLines: 1, maxCharacters: Self.maxErrorCharacters).first
    request(.error(line ?? "Something went wrong"))
  }

  /// Pure layout rule for text headed to the glasses: split embedded newlines, trim,
  /// strip list bullets, collapse whitespace, drop empties, then cap at three lines
  /// of about 28 characters each (cut with an ellipsis).
  nonisolated static func layoutLines(_ lines: [String]) -> [String] {
    layoutLines(lines, maxLines: maxLines, maxCharacters: maxCharactersPerLine)
  }

  nonisolated private static func layoutLines(
    _ lines: [String],
    maxLines: Int,
    maxCharacters: Int
  ) -> [String] {
    var result: [String] = []
    for line in lines.flatMap({ $0.split(whereSeparator: \.isNewline) }) {
      var words = line.split(whereSeparator: \.isWhitespace)
      // "- 555 timer", "• LED", "* 10k resistor" -> drop the list marker.
      if let first = words.first, first == "-" || first == "•" || first == "*" {
        words.removeFirst()
      }
      let text = words.joined(separator: " ")
      guard !text.isEmpty else { continue }
      result.append(clip(text, to: maxCharacters))
      if result.count == maxLines { break }
    }
    return result
  }

  nonisolated private static func clip(_ text: String, to limit: Int) -> String {
    guard text.count > limit, limit > 1 else { return text }
    let head = text.prefix(limit - 1)
    return head.trimmingSuffixWhitespace() + "…"
  }

  // MARK: - Sending

  /// Records the latest wanted screen and gets it onto the glasses as soon as the
  /// display can take it. Ignored while no display is attached.
  private func request(_ screen: Screen) {
    guard display != nil else { return }
    currentScreen = screen
    pendingScreen = screen
    pump()
  }

  /// Starts the sender if there is something to send and the display is up. If the
  /// display was stopped under us, restart it first; the `.started` transition
  /// comes back through here.
  private func pump() {
    guard let display, pendingScreen != nil, sendTask == nil else { return }
    switch state {
    case .started:
      sendTask = Task { [weak self] in
        await self?.drain(on: display)
      }
    case .stopped:
      // `start()` is only honoured on a stopped display, so ask once per stop.
      guard !startRequested else { return }
      startRequested = true
      display.start()
    case .starting, .stopping, nil:
      break
    }
  }

  /// Sends pending screens one at a time until there is nothing newer to send.
  private func drain(on display: Display) async {
    while self.display === display, state == .started, let screen = pendingScreen {
      pendingScreen = nil
      do {
        try await display.send(view(for: screen))
      } catch {
        // Teardown cancels this task; a send that dies with it is not worth a line.
        guard !Task.isCancelled, self.display === display else { return }
        let reason = (error as? DisplayError)?.description ?? error.localizedDescription
        onNote?("display send failed: \(reason)")
        // No retry loop: if the display went down, the screen is re-sent when it
        // comes back up; otherwise the next request replaces it.
        if pendingScreen == nil {
          needsResend = true
        }
      }
    }
    // Only clear our own slot: after a detach and re-attach the slot belongs to the
    // new display's sender.
    if self.display === display {
      sendTask = nil
    }
  }

  // MARK: - State

  private func update(state newState: DisplayState) {
    guard state != newState else { return }
    state = newState
    onStateChange?(newState)
  }

  private func handle(state newState: DisplayState) {
    startRequested = false
    update(state: newState)
    switch newState {
    case .started:
      if needsResend {
        needsResend = false
        pendingScreen = pendingScreen ?? currentScreen
      }
      pump()
    case .starting, .stopping, .stopped:
      // Whatever was on the glasses is gone. After a stop it comes back with the
      // next request, which restarts the display.
      needsResend = currentScreen != nil
    }
  }

  // MARK: - Views

  /// Hops to the main actor; the SDK calls tap handlers from its own threads. The
  /// handler belongs to the most recently sent view.
  private var tapHandler: @Sendable () -> Void {
    { [weak self] in
      Task { @MainActor in
        self?.onTap?()
      }
    }
  }

  /// Exactly one root FlexBox per send; each send replaces the whole display.
  private func view(for screen: Screen) -> FlexBox {
    switch screen {
    case .ready:
      return FlexBox(direction: .column, spacing: 12) {
        Text("Breadboard", style: .heading)
        Text("Tap to analyze", style: .body, color: .secondary)
      }
      .padding(24)
      .background(.card)
      .onTap(tapHandler)

    case .working:
      // No tap handler: an analysis is already in flight.
      return FlexBox(direction: .row, spacing: 12, crossAlignment: .center) {
        Icon(name: .eye, style: .filled)
        Text("Analyzing…", style: .heading)
      }
      .padding(24)
      .background(.card)

    case .result(let lines):
      return FlexBox(direction: .column, spacing: 12) {
        if lines.isEmpty {
          Text("No answer", style: .heading)
        } else {
          for line in lines {
            Text(line, style: .heading)
          }
        }
      }
      .padding(24)
      .background(.card)
      .onTap(tapHandler)

    case .error(let message):
      return FlexBox(direction: .column, spacing: 12) {
        Text("Error", style: .heading)
        Text(message, style: .body, color: .secondary)
      }
      .padding(24)
      .background(.card)
      .onTap(tapHandler)
    }
  }
}

extension Substring {
  /// The substring without trailing whitespace, as a `String`.
  fileprivate func trimmingSuffixWhitespace() -> String {
    var end = endIndex
    while end > startIndex, self[index(before: end)].isWhitespace {
      end = index(before: end)
    }
    return String(self[startIndex..<end])
  }
}
