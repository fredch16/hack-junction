//
// ClaudeReplyParsingTests.swift
//
// Covers ClaudeClient.parseReply: how a Claude reply is split into the short lines shown
// on the glasses and the full text shown on the phone. No network involved.
//

@testable import BreadboardGlasses
import Foundation
import XCTest

final class ClaudeReplyParsingTests: XCTestCase {

  // MARK: - Separator handling

  func testSplitsAtSeparator() {
    let reply = "LED reversed\nNo ground on rail\n---\nThe board has a red LED.\n\nSecond paragraph."
    let parsed = ClaudeClient.parseReply(reply)

    XCTAssertEqual(parsed.glassesLines, ["LED reversed", "No ground on rail"])
    XCTAssertEqual(parsed.detail, "The board has a red LED.\n\nSecond paragraph.")
  }

  func testSeparatorMayBePaddedAndUseCRLF() {
    let parsed = ClaudeClient.parseReply("LED reversed\r\n  ---  \r\nFull answer.\r\n")

    XCTAssertEqual(parsed.glassesLines, ["LED reversed"])
    XCTAssertEqual(parsed.detail, "Full answer.")
  }

  func testOnlyFirstSeparatorSplits() {
    let parsed = ClaudeClient.parseReply("a\n---\nb\n---\nc")

    XCTAssertEqual(parsed.glassesLines, ["a"])
    XCTAssertEqual(parsed.detail, "b\n---\nc")
  }

  func testWithoutSeparatorUsesFirstLinesAndKeepsWholeReplyAsDetail() {
    let reply = "Line one\n\nLine two\nLine three\nLine four"
    let parsed = ClaudeClient.parseReply(reply)

    XCTAssertEqual(parsed.glassesLines, ["Line one", "Line two", "Line three"])
    XCTAssertEqual(parsed.detail, reply)
  }

  // MARK: - Glasses lines

  func testKeepsAtMostThreeNonEmptyLines() {
    let parsed = ClaudeClient.parseReply("\n\none\n\ntwo\nthree\nfour\n---\nrest")

    XCTAssertEqual(parsed.glassesLines, ["one", "two", "three"])
    XCTAssertEqual(parsed.detail, "rest")
  }

  func testStripsMarkdownButKeepsLeadingMinusSign() {
    let reply = "## **LED** reversed\n- Resistor `220R` ok\n-5V rail missing\n---\ndetail"
    let parsed = ClaudeClient.parseReply(reply)

    XCTAssertEqual(parsed.glassesLines, ["LED reversed", "Resistor 220R ok", "-5V rail missing"])
  }

  func testCapsLongLinesAtTwentyEightCharactersWithEllipsis() {
    let reply = "This line is definitely far longer than twenty-eight characters\n---\nd"
    let parsed = ClaudeClient.parseReply(reply)

    XCTAssertEqual(parsed.glassesLines, ["This line is definitely far…"])
    XCTAssertLessThanOrEqual(parsed.glassesLines[0].count, 28)
  }

  func testLineOfExactlyTwentyEightCharactersIsNotTruncated() {
    let line = "1234567890123456789012345678"
    let parsed = ClaudeClient.parseReply("\(line)\n---\nd")

    XCTAssertEqual(parsed.glassesLines, [line])
  }

  // MARK: - Degenerate replies

  func testEmptyReplyYieldsNothing() {
    let parsed = ClaudeClient.parseReply("  \n ")

    XCTAssertTrue(parsed.glassesLines.isEmpty)
    XCTAssertEqual(parsed.detail, "")
  }

  func testReplyOpeningWithSeparatorSummarizesFromDetail() {
    let parsed = ClaudeClient.parseReply("---\nFirst detail line\nSecond detail line")

    XCTAssertEqual(parsed.glassesLines, ["First detail line", "Second detail line"])
    XCTAssertEqual(parsed.detail, "First detail line\nSecond detail line")
  }

  func testReplyEndingAtSeparatorReusesSummaryAsDetail() {
    let parsed = ClaudeClient.parseReply("Only a summary\n---\n")

    XCTAssertEqual(parsed.glassesLines, ["Only a summary"])
    XCTAssertEqual(parsed.detail, "Only a summary")
  }

  func testNonEmptyReplyAlwaysYieldsAGlassesLine() {
    let parsed = ClaudeClient.parseReply("---")

    XCTAssertEqual(parsed.glassesLines.count, 1)
    XCTAssertFalse(parsed.detail.isEmpty)
  }
}
