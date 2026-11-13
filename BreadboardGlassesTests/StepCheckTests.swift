//
// StepCheckTests.swift
//
// The verdict parser, the step prompt, and the glasses cards built from tutor state.
// Pure functions; no device or network.
//

@testable import BreadboardGlasses
import CoreGraphics
import Foundation
// ast-grep-ignore: swift-testing/swift/no-new-xctest
import XCTest

final class StepCheckTests: XCTestCase {

  // MARK: - Parsing

  func testParsesAPlainVerdict() throws {
    let verdict = try StepCheck.parse(
      #"{"status":"problem","message":"LED has no ground","fix":"Add black wire to −","box":[0.2,0.3,0.4,0.6]}"#)
    XCTAssertEqual(verdict.status, .problem)
    XCTAssertEqual(verdict.message, "LED has no ground")
    XCTAssertEqual(verdict.fix, "Add black wire to −")
    let box = try XCTUnwrap(verdict.box)
    XCTAssertEqual(box.minX, 0.2, accuracy: 1e-9)
    XCTAssertEqual(box.minY, 0.3, accuracy: 1e-9)
    XCTAssertEqual(box.width, 0.2, accuracy: 1e-9)
    XCTAssertEqual(box.height, 0.3, accuracy: 1e-9)
  }

  func testToleratesCodeFencesAndProse() throws {
    let verdict = try StepCheck.parse(
      "Here you go:\n```json\n{\"status\": \"done\", \"message\": \"Rails wired\", \"fix\": \"\", \"box\": null}\n```")
    XCTAssertEqual(verdict.status, .done)
    XCTAssertEqual(verdict.message, "Rails wired")
    XCTAssertNil(verdict.box)
  }

  func testStatusSpellingsAndDefaults() throws {
    XCTAssertEqual(try StepCheck.parse(#"{"status":"In Progress"}"#).status, .inProgress)
    let notVisible = try StepCheck.parse(#"{"status":"not_visible"}"#)
    XCTAssertEqual(notVisible.message, "Can't see the board")
    XCTAssertEqual(notVisible.fix, "")
  }

  func testRejectsRepliesWithoutAVerdict() {
    XCTAssertThrowsError(try StepCheck.parse("The LED looks fine."))
    XCTAssertThrowsError(try StepCheck.parse(#"{"status":"great"}"#))
  }

  func testClipsLongTextForTheGlasses() throws {
    let verdict = try StepCheck.parse(
      #"{"status":"problem","message":"The sensor ground wire goes to the wrong rail entirely","fix":"Move the black wire from the red plus rail to the blue minus rail"}"#)
    XCTAssertEqual(verdict.message.count, StepCheck.maxMessageCharacters)
    XCTAssertTrue(verdict.message.hasSuffix("…"))
    XCTAssertEqual(verdict.fix.count, StepCheck.maxFixCharacters)
  }

  func testBoxesInThousandthsAreNormalizedAndBadBoxesDropped() throws {
    let box = try XCTUnwrap(try StepCheck.parse(#"{"status":"done","box":[100,200,500,800]}"#).box)
    XCTAssertEqual(box.minX, 0.1, accuracy: 1e-9)
    XCTAssertEqual(box.maxY, 0.8, accuracy: 1e-9)
    XCTAssertNil(try StepCheck.parse(#"{"status":"done","box":[0.1,0.2]}"#).box)
    XCTAssertNil(try StepCheck.parse(#"{"status":"done","box":[0.5,0.5,0.5,0.5]}"#).box)
    XCTAssertNil(try StepCheck.parse(#"{"status":"done","box":[-1,0,1,1]}"#).box)
  }

  // MARK: - Prompt

  func testPromptCarriesTheStepAndEarlierSteps() {
    let circuit = TutorCircuit.obstacleLED
    let prompt = StepCheck.prompt(circuit: circuit, stepIndex: 2)
    XCTAssertTrue(prompt.contains("Current step 3 of 6"))
    XCTAssertTrue(prompt.contains(circuit.steps[2].expected))
    XCTAssertTrue(prompt.contains(circuit.steps[0].detail))
    XCTAssertTrue(prompt.contains(circuit.steps[2].commonMistakes[0]))
    XCTAssertFalse(prompt.contains(circuit.steps[3].detail))
    XCTAssertTrue(StepCheck.prompt(circuit: circuit, stepIndex: 0).contains("this is the first step"))
  }

  // MARK: - Glasses cards

  private func state(
    step index: Int = 2,
    checking: Bool = false,
    verdict: StepVerdict? = nil,
    error: String? = nil
  ) -> TutorCards.State {
    let circuit = TutorCircuit.obstacleLED
    return TutorCards.State(
      stepIndex: index,
      stepCount: circuit.steps.count,
      step: index < circuit.steps.count ? circuit.steps[index] : nil,
      finishTitle: circuit.finishTitle,
      finishInstruction: circuit.finishInstruction,
      isChecking: checking,
      verdict: verdict,
      errorMessage: error)
  }

  func testCardsForEachTutorState() {
    let idle = TutorCards.card(for: state())
    XCTAssertEqual(idle.header, "Step 3/6 · Sensor power")
    XCTAssertEqual(idle.headline, "KY-032 + and GND to rails")
    XCTAssertEqual(idle.detail, "Tap when done")

    XCTAssertEqual(TutorCards.card(for: state(checking: true)).detail, "Checking…")

    let problem = TutorCards.card(
      for: state(verdict: StepVerdict(status: .problem, message: "GND on + rail", fix: "Swap the two wires", box: nil)))
    XCTAssertEqual(problem.headline, "GND on + rail")
    XCTAssertEqual(problem.detail, "Swap the two wires")
    XCTAssertEqual(problem.glyph, .problem)

    // Auto-check re-runs constantly; the last verdict stays up meanwhile.
    let done = TutorCards.card(
      for: state(checking: true, verdict: StepVerdict(status: .done, message: "Looks right", fix: "", box: nil)))
    XCTAssertEqual(done.headline, "Looks right")
    XCTAssertEqual(done.detail, "Tap for next step")
    XCTAssertEqual(done.glyph, .ok)

    let failed = TutorCards.card(for: state(error: "offline"))
    XCTAssertEqual(failed.glyph, .error)
    XCTAssertEqual(failed.detail, "Check failed: offline")

    let finished = TutorCards.card(for: state(step: 6))
    XCTAssertEqual(finished.headline, "Circuit complete")
    XCTAssertEqual(finished.glyph, .ok)
  }

  func testSpeechOnlyForThingsWorthSaying() {
    XCTAssertNil(TutorCards.speech(for: state()))
    XCTAssertEqual(
      TutorCards.speech(
        for: state(verdict: StepVerdict(status: .problem, message: "GND on + rail", fix: "Swap the two wires", box: nil))),
      "GND on + rail. Swap the two wires")
    XCTAssertNil(
      TutorCards.speech(for: state(verdict: StepVerdict(status: .inProgress, message: "Keep going", fix: "", box: nil))))
    XCTAssertEqual(TutorCards.speech(for: state(step: 6)), "Circuit complete. Upload sketch, wave a hand.")
  }

  func testCardTextIsClippedToTheDisplayLimits() {
    XCTAssertEqual(GlassesDisplay.clip("  one\ntwo  ", to: 28), "one two")
    let clipped = GlassesDisplay.clip(String(repeating: "a", count: 40), to: GlassesDisplay.maxHeadlineCharacters)
    XCTAssertEqual(clipped.count, GlassesDisplay.maxHeadlineCharacters)
    XCTAssertTrue(clipped.hasSuffix("…"))
  }
}
