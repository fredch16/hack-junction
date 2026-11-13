//
// TutorEngine.swift
//
// Walks the wearer through `TutorCircuit` one step at a time. Each check sends the
// latest camera frame and the step's prompt to the `VisionModel` and keeps the
// verdict. Steps advance only when the wearer asks (glasses tap / pinch); the model
// never skips ahead on its own. Optional auto-check re-checks the current step every
// few seconds while frames are flowing, so mistakes are caught hands-free.
//

import Foundation
import Observation
import UIKit

@Observable
@MainActor
final class TutorEngine {
  let circuit: TutorCircuit

  /// 0-based; equal to `circuit.steps.count` once the build is finished.
  private(set) var stepIndex: Int = 0
  /// The verdict for the current step, cleared whenever the step changes.
  private(set) var verdict: StepVerdict?
  /// The frame that produced `verdict` (for the phone thumbnail and the magnifier).
  private(set) var verdictFrame: UIImage?
  private(set) var lastReply: VisionReply?
  private(set) var isChecking: Bool = false
  /// The last check failed (network, API, unparseable reply). Cleared by the next check.
  private(set) var errorMessage: String?
  /// Re-check the current step every `autoCheckInterval` while frames are available.
  var autoCheck: Bool = true

  var isFinished: Bool { stepIndex >= circuit.steps.count }
  var currentStep: TutorStep? { isFinished ? nil : circuit.steps[stepIndex] }
  var stepCount: Int { circuit.steps.count }
  var modelName: String { model.name }

  /// Called after every change worth showing (step, verdict, checking, error), on the main actor.
  @ObservationIgnored var onChange: (() -> Void)?

  @ObservationIgnored private let model: VisionModel
  @ObservationIgnored private let log: SessionLogger
  @ObservationIgnored private let autoCheckInterval: Duration
  @ObservationIgnored private var autoCheckTask: Task<Void, Never>?
  /// Bumped on every step change, so a reply for an earlier step is dropped.
  @ObservationIgnored private var generation = 0

  init(
    circuit: TutorCircuit = .obstacleLED,
    model: VisionModel,
    log: SessionLogger = .shared,
    autoCheckInterval: Duration = .seconds(4)
  ) {
    self.circuit = circuit
    self.model = model
    self.log = log
    self.autoCheckInterval = autoCheckInterval
  }

  isolated deinit {
    autoCheckTask?.cancel()
  }

  // MARK: - Steps

  func next() {
    guard !isFinished else { return }
    go(to: stepIndex + 1, reason: "next")
  }

  func previous() {
    guard stepIndex > 0 else { return }
    go(to: stepIndex - 1, reason: "previous")
  }

  func restart() {
    go(to: 0, reason: "restart")
  }

  private func go(to index: Int, reason: String) {
    generation += 1
    stepIndex = index
    verdict = nil
    verdictFrame = nil
    errorMessage = nil
    isChecking = false
    log.log(.app, "tutor_step", ["step": .int(index + 1), "of": .int(stepCount), "reason": "\(reason)"])
    onChange?()
  }

  // MARK: - Checking

  /// Checks the current step against `frame`. Returns once the verdict (or error) is in.
  /// Ignored while another check is running or after the last step.
  func check(frame: UIImage, trigger: String) async {
    guard !isChecking, !isFinished else { return }
    guard let jpeg = ClaudeClient.jpegData(for: frame, maxLongEdge: 1600) else {
      fail("Couldn't encode the camera frame.")
      return
    }
    let requestGeneration = generation
    let stepNumber = stepIndex + 1
    isChecking = true
    errorMessage = nil
    onChange?()
    log.log(.api, "check_request", [
      "step": .int(stepNumber), "trigger": "\(trigger)", "model": "\(model.name)", "imageBytes": .int(jpeg.count),
    ])

    let prompt = StepCheck.prompt(circuit: circuit, stepIndex: stepIndex)
    let started = ContinuousClock.now
    let result: Result<(VisionReply, StepVerdict), Error>
    do {
      let reply = try await model.send(frame: jpeg, prompt: prompt)
      do {
        result = .success((reply, try StepCheck.parse(reply.text)))
      } catch {
        log.log(.api, "check_unparseable", ["text": "\(reply.text.prefix(500))"])
        result = .failure(error)
      }
    } catch {
      result = .failure(error)
    }

    // The wearer moved to another step while this was in flight.
    guard requestGeneration == generation else {
      log.log(.api, "check_discarded", ["step": .int(stepNumber)])
      return
    }
    isChecking = false
    switch result {
    case .success(let (reply, verdict)):
      lastReply = reply
      self.verdict = verdict
      verdictFrame = frame
      log.log(.api, "check_reply", [
        "step": .int(stepNumber),
        "status": "\(verdict.status.rawValue)",
        "message": "\(verdict.message)",
        "fix": "\(verdict.fix)",
        "hasBox": .bool(verdict.box != nil),
        "model": "\(reply.model)",
        "latencyMs": .int(reply.latencyMs),
        "inputTokens": LogValue(reply.inputTokens),
        "outputTokens": LogValue(reply.outputTokens),
        "requestId": LogValue(reply.requestID),
        "attempts": .int(reply.attempts),
      ])
      onChange?()
    case .failure(let error):
      let elapsed = ContinuousClock.now - started
      log.log(.api, "check_failed", [
        "step": .int(stepNumber),
        "latencyMs": .int(Int(elapsed / .milliseconds(1))),
        "message": "\(error.localizedDescription)",
      ])
      fail(error.localizedDescription)
    }
  }

  private func fail(_ message: String) {
    isChecking = false
    errorMessage = message
    onChange?()
  }

  // MARK: - Auto-check

  /// Starts re-checking the current step every `autoCheckInterval` (measured from the
  /// end of the previous check) whenever `autoCheck` is on and `frame()` has a frame.
  /// After a failed check it waits longer, so a dead network isn't hammered.
  func startAutoCheck(frame: @escaping @MainActor () -> UIImage?) {
    autoCheckTask?.cancel()
    let interval = autoCheckInterval
    autoCheckTask = Task { [weak self] in
      while !Task.isCancelled {
        let backoff = self?.errorMessage == nil ? interval : interval * 3
        try? await Task.sleep(for: backoff)
        guard !Task.isCancelled, let self else { return }
        guard self.autoCheck, !self.isChecking, !self.isFinished, let image = frame() else { continue }
        await self.check(frame: image, trigger: "auto")
      }
    }
  }

  func stopAutoCheck() {
    autoCheckTask?.cancel()
    autoCheckTask = nil
  }
}
