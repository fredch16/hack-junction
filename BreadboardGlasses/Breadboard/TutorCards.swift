//
// TutorCards.swift
//
// What the glasses show for each tutor state, as a pure function of that state, so
// the wording is tested without a display. Kept free of SwiftUI (see GlassesDisplay).
//

import Foundation

enum TutorCards {
  struct State: Equatable {
    var stepIndex: Int
    var stepCount: Int
    var step: TutorStep?
    var finishTitle: String
    var finishInstruction: String
    var isChecking: Bool
    var verdict: StepVerdict?
    var errorMessage: String?
  }

  @MainActor
  static func state(of tutor: TutorEngine) -> State {
    State(
      stepIndex: tutor.stepIndex,
      stepCount: tutor.stepCount,
      step: tutor.currentStep,
      finishTitle: tutor.circuit.finishTitle,
      finishInstruction: tutor.circuit.finishInstruction,
      isChecking: tutor.isChecking,
      verdict: tutor.verdict,
      errorMessage: tutor.errorMessage)
  }

  static func card(for state: State) -> GlassesCard {
    guard let step = state.step else {
      return GlassesCard(
        header: "All \(state.stepCount) steps done", headline: state.finishTitle,
        detail: state.finishInstruction, glyph: .ok)
    }
    let header = "Step \(state.stepIndex + 1)/\(state.stepCount) · \(step.title)"

    // A fresh verdict wins over "checking": auto-check re-runs constantly, and the
    // wearer should keep seeing the last answer until a new one replaces it.
    if let verdict = state.verdict {
      switch verdict.status {
      case .done:
        return GlassesCard(header: header, headline: verdict.message, detail: "Tap for next step", glyph: .ok)
      case .problem:
        return GlassesCard(header: header, headline: verdict.message, detail: verdict.fix, glyph: .problem)
      case .inProgress:
        return GlassesCard(
          header: header, headline: step.instruction,
          detail: verdict.fix.isEmpty ? verdict.message : verdict.fix, glyph: .info)
      case .notVisible:
        return GlassesCard(header: header, headline: verdict.message, detail: verdict.fix, glyph: .look)
      }
    }
    if state.isChecking {
      return GlassesCard(header: header, headline: step.instruction, detail: "Checking…", glyph: .working)
    }
    if let error = state.errorMessage {
      return GlassesCard(header: header, headline: step.instruction, detail: "Check failed: \(error)", glyph: .error)
    }
    return GlassesCard(header: header, headline: step.instruction, detail: "Tap when done")
  }

  /// What to read aloud for a new verdict, or `nil` when nothing new needs saying.
  static func speech(for state: State) -> String? {
    guard state.step != nil else {
      return "\(state.finishTitle). \(state.finishInstruction)."
    }
    guard let verdict = state.verdict else { return nil }
    switch verdict.status {
    case .done: return "\(verdict.message). Tap for the next step."
    case .problem, .notVisible: return [verdict.message, verdict.fix].filter { !$0.isEmpty }.joined(separator: ". ")
    case .inProgress: return verdict.fix.isEmpty ? nil : verdict.fix
    }
  }
}
