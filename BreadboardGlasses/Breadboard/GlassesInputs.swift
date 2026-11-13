//
// GlassesInputs.swift
//
// Wraps the DAT Inputs capability (beta) so a gesture on the glasses can ask for an
// analysis. Attaches to an already-started DeviceSession owned by CameraViewModel,
// drains the event stream, and maps the interactions that mean "do it" onto an
// AnalysisTrigger. Everything it learns along the way (raw events, state changes,
// errors, attach problems) is surfaced through callbacks so the owner can log it.
//

import MWDATCore
import MWDATInputs

@MainActor
final class GlassesInputs {
  // MARK: - Callbacks (all delivered on the main actor)

  /// An interaction that should start an analysis. Not debounced here: a double
  /// press of the capture button arrives as `.shortPress` followed by `.doublePress`
  /// (known issue), and a select may race a Display tap, so the owner debounces.
  var onTrigger: ((AnalysisTrigger) -> Void)?
  /// Every raw input event, for the session log. `deviceTimestampMs` is the glasses'
  /// monotonic clock, not wall-clock time.
  var onEvent: ((_ description: String, _ deviceTimestampMs: Int64) -> Void)?
  var onStateChange: ((InputsState) -> Void)?
  var onError: ((InputsError) -> Void)?
  /// Attach refused / returned nil / revived — things worth a log line that are not
  /// SDK state changes or errors.
  var onNote: ((String) -> Void)?

  /// Mirrors `Inputs.state`; `.inactive` while detached.
  private(set) var state: InputsState = .inactive

  // MARK: - Configuration

  /// The surfaces we ask for. A select on the touchpad (double tap) or the Neural
  /// Band (tap), and the two physical buttons, are the "analyze now" gestures.
  /// `.neuralBandDrag` is left out so a continuous drag stream can't crowd the
  /// 64-event buffer. A single one-finger touchpad tap and tap-and-hold never reach
  /// the app regardless of this set: the glasses reserve them to pause/resume and
  /// stop the device session.
  static let sources: Set<InputSource> = [.captouch, .neuralBand, .captureButton, .actionButton]

  /// We have no back navigation, so Back keeps its system meaning.
  private static let configuration = InputsConfiguration(sources: sources, consumeBack: false)

  /// Re-attach attempts in one revival chain, and the delay before the first; the
  /// delay doubles per attempt (1 s, 2 s, 4 s, 8 s).
  private static let maxRevivalAttempts = 4
  private static let revivalBaseDelay: Duration = .seconds(1)
  /// How long the capability has to stay `.active` before a later drop starts a
  /// fresh revival chain. Keeps a flapping capability from being revived forever.
  private static let stableActiveDuration: Duration = .seconds(5)

  // MARK: - Private

  /// What the SDK's listener closures (arbitrary threads) funnel into one ordered
  /// stream, so state transitions are handled in the order they happened.
  private enum Signal: Sendable {
    case state(InputsState)
    case error(InputsError)
    case deviceState(DeviceState)
  }

  private var session: DeviceSession?
  private var inputs: Inputs?
  private var tokens = ListenerTokenBag()
  private var eventTask: Task<Void, Never>?
  private var signalTask: Task<Void, Never>?
  private var signalContinuation: AsyncStream<Signal>.Continuation?
  private var revivalTask: Task<Void, Never>?

  /// The attached instance has reported `.active` at least once. `.inactive` is
  /// also the state a capability is born in, so only one that was listening and
  /// then went quiet is revived.
  private var hasBeenActive = false
  /// The attached instance has reported `.activating` or `.active`.
  private var hasLeftInactive = false
  private var activeSince: ContinuousClock.Instant?
  private var revivalAttempts = 0
  /// Errors that re-adding cannot repair; set by the error stream, cleared per attach.
  private var hasUnrecoverableError = false
  private var lastDonState: DonState = .unknown

  isolated deinit {
    eventTask?.cancel()
    signalTask?.cancel()
    revivalTask?.cancel()
    signalContinuation?.finish()
  }

  // MARK: - Attach / detach

  /// Adds Inputs to a started session. Idempotent: calling it again for the same
  /// session is a no-op while the capability is alive, and re-attaches one that has
  /// gone quiet — so the owner can call it every time the session (re)enters
  /// `.started`, which is also the documented workaround for beta capabilities not
  /// resuming after a session pause.
  func attach(to session: DeviceSession) {
    if let current = self.session, current !== session {
      detach()
    }
    self.session = session

    if inputs != nil {
      // Alive, or still on its way up: leave it alone.
      guard hasLeftInactive, state == .inactive, revivalTask == nil else { return }
      revivalAttempts = 0
      scheduleRevival(reason: "attach requested while inactive")
      return
    }
    guard revivalTask == nil else { return }
    addCapability(to: session)
  }

  /// Cancels the event task, the listeners and any pending revival, and removes the
  /// capability from the session it was attached to.
  func detach() {
    revivalTask?.cancel()
    revivalTask = nil
    tearDownCapability()
    session = nil
    revivalAttempts = 0
  }

  // MARK: - Capability lifecycle

  /// One attempt at adding the capability. Returns whether it attached.
  @discardableResult
  private func addCapability(to session: DeviceSession) -> Bool {
    guard session.state == .started else {
      onNote?("inputs not attached: session is \(session.state.description), not started")
      return false
    }

    let attached: Inputs?
    do throws(DeviceSessionError) {
      attached = try session.addInputs(configuration: Self.configuration)
    } catch {
      onNote?("inputs not attached: \(error.description)")
      return false
    }
    guard let attached else {
      onNote?("inputs not attached: addInputs returned nil")
      return false
    }

    inputs = attached
    hasBeenActive = false
    hasLeftInactive = false
    hasUnrecoverableError = false
    activeSince = nil

    // Subscribe before anything can answer. The listeners only yield into the
    // stream; the single task below handles the signals in order on the main actor.
    let (signals, continuation) = AsyncStream.makeStream(of: Signal.self)
    signalContinuation = continuation
    let bag = ListenerTokenBag()
    tokens = bag
    attached.statePublisher.listen { state in
      continuation.yield(.state(state))
    }.store(in: bag)
    attached.errorPublisher.listen { error in
      continuation.yield(.error(error))
    }.store(in: bag)
    // Doffing and donning with Wear Detection on leaves Inputs dead (known issue);
    // watching the don state lets us re-add it when the glasses are worn again.
    if let device = session.device ?? Wearables.shared.deviceForIdentifier(session.deviceId) {
      lastDonState = device.donState
      device.addDeviceStateListener { deviceState in
        continuation.yield(.deviceState(deviceState))
      }.store(in: bag)
    }
    signalTask = Task { [weak self] in
      for await signal in signals {
        self?.handle(signal)
      }
    }

    // The event stream has room for one reader, so it is drained exactly once.
    let events = attached.events
    eventTask = Task { [weak self] in
      for await event in events {
        self?.handle(event)
      }
      // A stream that ends is not a gesture nobody made; say so in the log.
      if !Task.isCancelled {
        self?.onNote?("inputs event stream ended")
      }
    }

    update(state: attached.state)
    return true
  }

  /// Drops the current capability instance and its observers. Listener closures of
  /// the old instance keep yielding into a finished stream, which ignores them.
  private func tearDownCapability() {
    eventTask?.cancel()
    eventTask = nil
    signalTask?.cancel()
    signalTask = nil
    signalContinuation?.finish()
    signalContinuation = nil
    tokens.clear()

    if inputs != nil, let session {
      // A capability that has ended still holds its slot until it is removed, and a
      // second addInputs would throw.
      do throws(DeviceSessionError) {
        try session.removeInputs()
      } catch {
        onNote?("removeInputs failed: \(error.description)")
      }
    }
    inputs = nil
    hasBeenActive = false
    hasLeftInactive = false
    activeSince = nil
    update(state: .inactive)
  }

  private func update(state newState: InputsState) {
    guard state != newState else { return }
    state = newState
    onStateChange?(newState)
  }

  // MARK: - Signals

  private func handle(_ signal: Signal) {
    switch signal {
    case .state(let newState):
      handle(state: newState)
    case .error(let error):
      // A published error ends delivery but leaves the capability attached. These
      // three will keep failing until the underlying condition is repaired, so they
      // must not start a revival loop.
      switch error {
      case .permissionDenied, .capabilityUnavailable, .activationFailed:
        hasUnrecoverableError = true
      case .connectionClosed, .activationTimeout, .deviceDisconnected, .communicationError:
        break
      @unknown default:
        break
      }
      onError?(error)
    case .deviceState(let deviceState):
      handle(donState: deviceState.donState)
    }
  }

  private func handle(state newState: InputsState) {
    update(state: newState)
    switch newState {
    case .activating:
      hasLeftInactive = true
    case .active:
      hasLeftInactive = true
      hasBeenActive = true
      activeSince = ContinuousClock.now
    case .inactive:
      guard hasBeenActive else { break }
      // It was listening and went quiet under a running session (a photo transfer
      // or doff/don does this). A capability that had been stable gets a fresh
      // chain of attempts; one that keeps flapping runs out of them.
      if let activeSince, ContinuousClock.now - activeSince >= Self.stableActiveDuration {
        revivalAttempts = 0
      }
      scheduleRevival(reason: "went inactive after being active")
    case .deactivating:
      break
    @unknown default:
      break
    }
  }

  private func handle(donState: DonState) {
    let previous = lastDonState
    lastDonState = donState
    // Only a real transition back onto the wearer's face counts; the listener may
    // also report the current state right after it is added.
    guard donState == .donned, previous == .doffed else { return }
    guard inputs != nil, state == .inactive, revivalTask == nil else { return }
    revivalAttempts = 0
    scheduleRevival(reason: "glasses donned again")
  }

  // MARK: - Revival

  /// Removes the dead capability and adds a fresh one after a backoff delay. Unlike
  /// Display, Inputs has no `start()` of its own, so re-adding is the only way back.
  private func scheduleRevival(reason: String) {
    guard revivalTask == nil, let session else { return }
    guard !hasUnrecoverableError else {
      onNote?("inputs not revived (\(reason)): the last error is not recoverable by re-adding")
      return
    }
    guard session.state == .started else {
      // Paused or ending. The owner re-attaches when the session is started again.
      onNote?("inputs not revived (\(reason)): session is \(session.state.description)")
      return
    }
    guard revivalAttempts < Self.maxRevivalAttempts else {
      onNote?("inputs not revived (\(reason)): gave up after \(revivalAttempts) attempts")
      return
    }

    revivalAttempts += 1
    let attempt = revivalAttempts
    let delay = Self.revivalBaseDelay * (1 << (attempt - 1))
    onNote?("inputs revival \(attempt)/\(Self.maxRevivalAttempts) scheduled: \(reason)")

    revivalTask = Task { [weak self] in
      try? await Task.sleep(for: delay)
      guard let self, !Task.isCancelled else { return }
      self.revivalTask = nil
      self.tearDownCapability()
      guard let session = self.session else { return }
      if self.addCapability(to: session) {
        self.onNote?("inputs re-attached (attempt \(attempt))")
      } else {
        self.scheduleRevival(reason: "re-attach failed")
      }
    }
  }

  // MARK: - Events

  private func handle(_ event: InputEvent) {
    onEvent?(Self.describe(event), event.timestampMs)
    if let trigger = Self.trigger(for: event) {
      onTrigger?(trigger)
    }
  }

  /// Which interactions mean "analyze now". Navigation, back and drag are logged
  /// but never trigger; neither do the capture button's hold and double press.
  nonisolated static func trigger(for event: InputEvent) -> AnalysisTrigger? {
    switch event {
    case .select(let source, _):
      switch source {
      case .captouch: return .touchpadSelect
      case .neuralBand: return .neuralBandSelect
      case .captureButton, .actionButton, .neuralBandDrag, .unknown: return .otherInput
      }
    case .capture(let pressType, _, _):
      switch pressType {
      case .shortPress: return .captureButton
      case .hold, .doublePress: return nil
      }
    case .button(let button, _, _):
      switch button {
      case .action: return .actionButton
      }
    case .nav, .back, .drag:
      return nil
    @unknown default:
      return nil
    }
  }

  /// One log-friendly line per event, e.g. `select source=captouch`.
  nonisolated static func describe(_ event: InputEvent) -> String {
    let source = "source=\(event.source)"
    switch event {
    case .nav(let direction, _, _):
      return "nav direction=\(direction) \(source)"
    case .select:
      return "select \(source)"
    case .back:
      return "back \(source)"
    case .button(let button, _, _):
      return "button type=\(button) \(source)"
    case .capture(let pressType, _, _):
      return "capture press=\(pressType) \(source)"
    case .drag(let action, let x, let y, let dx, let dy, _, _):
      return "drag action=\(action) x=\(x) y=\(y) dx=\(dx) dy=\(dy) \(source)"
    @unknown default:
      return "unknown \(source)"
    }
  }
}
