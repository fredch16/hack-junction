//
// GlassesDisplay.swift
//
// Drives the 600x600 display on Meta Ray-Ban Display glasses through the DAT Display
// capability. Attaches to an already-started DeviceSession owned by CameraViewModel
// and shows one glanceable `GlassesCard` at a time: a short header, one large
// headline, one line of detail, an optional status glyph and an optional image.
//
// This file deliberately does not import SwiftUI: the Display DSL's `Text`, `Button`
// and `Image` would collide with SwiftUI's.
//

import MWDATCore
import MWDATDisplay
import UIKit

/// Everything the glasses show, as plain data, so the tutor can build cards without
/// touching the Display DSL. Text is clipped to the display limits when shown.
struct GlassesCard: Equatable, Sendable {
  enum Glyph: Equatable, Sendable {
    case none, ok, problem, working, info, error, look
  }

  /// Small text at the top, e.g. "Step 3/6 · Sensor power".
  var header: String
  /// The one large line, e.g. "LED has no ground".
  var headline: String
  /// One body line under it, e.g. "Add black wire to −". Empty to omit.
  var detail: String = ""
  var glyph: Glyph = .none
  /// Shown between header and headline (magnifier crop, arrow).
  var image: UIImage?
  /// Whether a tap on the card is reported through `onTap`.
  var tappable: Bool = true
}

@MainActor
final class GlassesDisplay {
  // MARK: - Callbacks (all delivered on the main actor)

  /// The wearer tapped a tappable card on the glasses.
  var onTap: (() -> Void)?
  var onStateChange: ((DisplayState) -> Void)?
  /// Attach skipped (no display) / refused / send failed — for the session log.
  var onNote: ((String) -> Void)?

  var isAttached: Bool { display != nil }
  /// Mirrors `Display.state`; `nil` while detached.
  private(set) var state: DisplayState?

  // MARK: - Layout limits

  /// Characters per line before it is cut with an ellipsis. The SDK exposes no font
  /// metrics, so these are starting values to tune on the glasses.
  nonisolated static let maxHeaderCharacters = 34
  nonisolated static let maxHeadlineCharacters = 28
  nonisolated static let maxDetailCharacters = 40

  // MARK: - Private

  private typealias Screen = GlassesCard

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

  /// Replaces whatever the glasses show with `card`, clipped to the display limits.
  func show(_ card: GlassesCard) {
    var clipped = card
    clipped.header = Self.clip(card.header, to: Self.maxHeaderCharacters)
    clipped.headline = Self.clip(card.headline, to: Self.maxHeadlineCharacters)
    clipped.detail = Self.clip(card.detail, to: Self.maxDetailCharacters)
    request(clipped)
  }

  /// Collapses whitespace (including newlines) and cuts `text` to `limit` characters
  /// with an ellipsis.
  nonisolated static func clip(_ text: String, to limit: Int) -> String {
    let collapsed = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    guard collapsed.count > limit, limit > 1 else { return collapsed }
    return collapsed.prefix(limit - 1).trimmingCharacters(in: .whitespaces) + "…"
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
  private func view(for card: GlassesCard) -> FlexBox {
    let root = FlexBox(direction: .column, spacing: 12) {
      FlexBox(direction: .row, spacing: 10, crossAlignment: .center) {
        if let icon = Self.iconName(for: card.glyph) {
          Icon(name: icon, style: .filled)
        }
        Text(card.header, style: .meta, color: .secondary)
      }
      if let image = card.image {
        Image(image: image, sizePreset: .fill, cornerRadius: .medium)
      }
      Text(card.headline, style: .heading)
      if !card.detail.isEmpty {
        Text(card.detail, style: .body, color: .secondary)
      }
    }
    .padding(24)
    .background(.card)
    return card.tappable ? root.onTap(tapHandler) : root
  }

  private static func iconName(for glyph: GlassesCard.Glyph) -> IconName? {
    switch glyph {
    case .none: return nil
    case .ok: return .checkmarkCircle
    case .problem: return .exclamationTriangle
    case .working: return .eye
    case .info: return .iCircle
    case .error: return .x
    case .look: return .fourCornerFrame
    }
  }
}
