//
// StepCheck.swift
//
// One step check: the prompt that asks a vision model whether the current step is
// built right, and the parser that turns its JSON reply into a `StepVerdict`. Kept
// provider-neutral: any `VisionModel` that can follow a JSON instruction works.
//

import CoreGraphics
import Foundation

struct StepVerdict: Sendable, Equatable {
  enum Status: String, Sendable {
    /// The step is built correctly.
    case done
    /// Something on the board is wrong.
    case problem
    /// Not finished yet, nothing wrong so far.
    case inProgress = "in_progress"
    /// The board (or the part that matters) isn't visible enough to judge.
    case notVisible = "not_visible"
  }

  let status: Status
  /// Short headline for the glasses, e.g. "LED has no ground".
  let message: String
  /// Short fix, e.g. "Add black wire to −". Empty when there is nothing to fix.
  let fix: String
  /// Where to look, normalized to the frame (0...1, origin top-left): the problem when
  /// there is one, otherwise where this step's part goes. `nil` when the model gave none.
  let box: CGRect?
}

enum StepCheck {
  /// Character caps applied after parsing as well as asked for in the prompt: the
  /// glasses display cuts long lines silently.
  static let maxMessageCharacters = 28
  static let maxFixCharacters = 40

  static func prompt(circuit: TutorCircuit, stepIndex: Int) -> String {
    let step = circuit.steps[stepIndex]
    let done = circuit.steps[..<stepIndex].enumerated()
      .map { "\($0.offset + 1). \($0.element.detail)" }
      .joined(separator: "\n")
    let mistakes = step.commonMistakes.map { "- \($0)" }.joined(separator: "\n")

    return """
      You are a patient electronics tutor looking through a beginner's smart glasses. \
      The image is a frame from the glasses camera, pointed at their breadboard.

      The finished circuit: \(circuit.summary)

      Steps already completed:
      \(done.isEmpty ? "(none, this is the first step)" : done)

      Current step \(stepIndex + 1) of \(circuit.steps.count): \(step.detail)
      Correct result: \(step.expected)
      Common mistakes on this step:
      \(mistakes)

      Judge ONLY the current step (and anything from earlier steps that is now clearly \
      broken). Reply with a single JSON object and nothing else:
      {"status": "done" | "problem" | "in_progress" | "not_visible",
       "message": "at most \(maxMessageCharacters) characters, the one thing that matters",
       "fix": "at most \(maxFixCharacters) characters, what to do next; empty if done",
       "box": [x0, y0, x1, y1] or null}

      status: "done" if the current step is correct; "problem" if something is wrong; \
      "in_progress" if the step is not finished yet but nothing is wrong; "not_visible" \
      if you cannot see the relevant part well enough (then say how to point the camera).
      box: the region to look at, as fractions of the image width and height (0 to 1, \
      origin top-left): the mistake if there is one, otherwise where this step's part \
      or wire goes. Use null if the region is not in view.
      Write message and fix as plain words for a beginner, no markdown.
      """
  }

  enum ParseError: Error, LocalizedError {
    case noJSON
    case missingStatus

    var errorDescription: String? {
      switch self {
      case .noJSON: return "The model's reply had no JSON verdict."
      case .missingStatus: return "The model's verdict had no valid status."
      }
    }
  }

  /// Reads the first JSON object in `text`. Tolerates code fences and prose around it,
  /// unknown fields, and boxes given as 0-1000 or in [ymin, xmin, …] order by mistake
  /// (anything that is not a valid box becomes `nil`).
  static func parse(_ text: String) throws -> StepVerdict {
    guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start < end,
      let object = try? JSONSerialization.jsonObject(with: Data(text[start...end].utf8)) as? [String: Any]
    else {
      throw ParseError.noJSON
    }
    guard let rawStatus = (object["status"] as? String)?.lowercased().replacingOccurrences(of: " ", with: "_"),
      let status = StepVerdict.Status(rawValue: rawStatus)
    else {
      throw ParseError.missingStatus
    }
    let message = clean(object["message"] as? String, limit: maxMessageCharacters)
    let fix = clean(object["fix"] as? String, limit: maxFixCharacters)
    return StepVerdict(
      status: status,
      message: message.isEmpty ? defaultMessage(for: status) : message,
      fix: fix,
      box: box(from: object["box"]))
  }

  private static func defaultMessage(for status: StepVerdict.Status) -> String {
    switch status {
    case .done: return "Looks right"
    case .problem: return "Something's off"
    case .inProgress: return "Keep going"
    case .notVisible: return "Can't see the board"
    }
  }

  private static func clean(_ text: String?, limit: Int) -> String {
    let collapsed = (text ?? "")
      .replacingOccurrences(of: "**", with: "")
      .replacingOccurrences(of: "`", with: "")
      .split(whereSeparator: \.isWhitespace)
      .joined(separator: " ")
    guard collapsed.count > limit else { return collapsed }
    return collapsed.prefix(limit - 1).trimmingCharacters(in: .whitespaces) + "…"
  }

  private static func box(from value: Any?) -> CGRect? {
    guard let numbers = value as? [Any], numbers.count == 4 else { return nil }
    var values = numbers.compactMap { ($0 as? NSNumber)?.doubleValue }
    guard values.count == 4, values.allSatisfy({ $0.isFinite && $0 >= 0 }) else { return nil }
    // Some models answer in 0-1000 regardless of the instruction.
    if values.contains(where: { $0 > 1 }) {
      guard values.allSatisfy({ $0 <= 1000 }) else { return nil }
      values = values.map { $0 / 1000 }
    }
    let rect = CGRect(
      x: min(values[0], values[2]), y: min(values[1], values[3]),
      width: abs(values[2] - values[0]), height: abs(values[3] - values[1]))
    guard rect.width > 0.005, rect.height > 0.005 else { return nil }
    return rect.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
  }
}
