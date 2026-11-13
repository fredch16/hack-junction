@testable import BreadboardGlasses
import Foundation
import XCTest

final class SessionLoggerTests: XCTestCase {

  private var directory: URL!

  override func setUp() async throws {
    try await super.setUp()
    directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("SessionLoggerTests-\(UUID().uuidString)", isDirectory: true)
  }

  override func tearDown() async throws {
    try? FileManager.default.removeItem(at: directory)
    try await super.tearDown()
  }

  // MARK: - Helpers

  /// Parses every line of an NDJSON log; a line that isn't a JSON object fails the test.
  private func records(at url: URL) throws -> [[String: Any]] {
    let text = try String(contentsOf: url, encoding: .utf8)
    return try text.split(separator: "\n").map { line in
      let object = try JSONSerialization.jsonObject(with: Data(line.utf8))
      return try XCTUnwrap(object as? [String: Any], "Record is not a JSON object: \(line)")
    }
  }

  private func data(of record: [String: Any]) throws -> [String: Any] {
    try XCTUnwrap(record["data"] as? [String: Any])
  }

  // MARK: - Record order and shape

  func testRecordsAreWrittenInOrderWithIncreasingSeq() async throws {
    let logger = SessionLogger(directory: directory)
    for index in 0..<50 {
      logger.log(.stream, "state", ["index": .int(index), "state": "streaming"])
    }
    await logger.flush()

    let records = try records(at: logger.currentLogURL)
    XCTAssertEqual(records.count, 51)
    XCTAssertEqual(logger.eventCount, 51)
    XCTAssertEqual(records.map { $0["seq"] as? Int }, Array(0..<51))

    // The first record describes the app and device the log came from.
    XCTAssertEqual(records[0]["cat"] as? String, "app")
    XCTAssertEqual(records[0]["event"] as? String, "log_started")
    let started = try data(of: records[0])
    XCTAssertNotNil(started["osVersion"])
    XCTAssertNotNil(started["deviceModel"])
    XCTAssertNotNil(started["timeZone"])
    XCTAssertEqual(started["logFile"] as? String, logger.currentLogURL.lastPathComponent)

    for (offset, record) in records.dropFirst().enumerated() {
      XCTAssertEqual(record["cat"] as? String, "stream")
      XCTAssertEqual(record["event"] as? String, "state")
      XCTAssertEqual(try data(of: record)["index"] as? Int, offset)
    }

    // `t` is monotonic; `ts` is ISO-8601 UTC with milliseconds.
    let elapsed = try records.map { try XCTUnwrap($0["t"] as? Double) }
    XCTAssertEqual(elapsed, elapsed.sorted())
    let timestamp = try XCTUnwrap(records[1]["ts"] as? String)
    XCTAssertNotNil(
      timestamp.wholeMatch(of: /\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z/),
      "Unexpected timestamp: \(timestamp)")
  }

  func testLogFileIsNamedAndListedNewestFirst() async throws {
    let first = SessionLogger(directory: directory, sessionName: "session-a")
    let second = SessionLogger(directory: directory, sessionName: "session-a")
    await first.flush()
    await second.flush()

    XCTAssertEqual(first.currentLogURL.lastPathComponent, "session-a.jsonl")
    // A second logger never appends to (or truncates) an existing session's file.
    XCTAssertEqual(second.currentLogURL.lastPathComponent, "session-a-2.jsonl")
    XCTAssertEqual(
      Set(SessionLogger.logs(in: directory).map(\.lastPathComponent)),
      ["session-a.jsonl", "session-a-2.jsonl"])

    let stamped = SessionLogger(directory: directory)
    XCTAssertNotNil(
      stamped.currentLogURL.lastPathComponent.wholeMatch(of: /session-\d{8}-\d{6}\.jsonl/),
      "Unexpected file name: \(stamped.currentLogURL.lastPathComponent)")
  }

  // MARK: - Concurrency

  func testConcurrentLoggingLosesNothing() async throws {
    let logger = SessionLogger(directory: directory)
    let taskCount = 20
    let perTask = 250

    await withTaskGroup(of: Void.self) { group in
      for task in 0..<taskCount {
        group.addTask {
          for index in 0..<perTask {
            if index.isMultiple(of: 2) {
              logger.log(.session, "tick", ["task": .int(task), "index": .int(index)])
            } else {
              logger.logFrame(index: index, ptsSeconds: Double(index) / 24, isKeyframe: false, byteCount: task)
            }
          }
        }
      }
    }
    await logger.flush()

    let records = try records(at: logger.currentLogURL)
    XCTAssertEqual(records.count, taskCount * perTask + 1)
    // File order is seq order: no gaps, no duplicates, no interleaved partial lines.
    XCTAssertEqual(records.map { $0["seq"] as? Int }, Array(0...(taskCount * perTask)))
  }

  // MARK: - Escaping

  func testEscapingRoundTripsThroughJSONSerialization() async throws {
    let logger = SessionLogger(directory: directory)
    let nasty = "quote \" backslash \\ newline \n return \r tab \t bell \u{07} null \u{00} unit \u{1F} é 🔧 \u{2028} </script>"
    let nastyKey = "key \"with\" \\ and \n"
    logger.log(.error, nasty, ["message": .string(nasty), nastyKey: .string("value")])
    await logger.flush()

    let record = try XCTUnwrap(try records(at: logger.currentLogURL).last)
    XCTAssertEqual(record["event"] as? String, nasty)
    let fields = try data(of: record)
    XCTAssertEqual(fields["message"] as? String, nasty)
    XCTAssertEqual(fields[nastyKey] as? String, "value")
  }

  func testValueKindsSerializeAsJSONScalars() async throws {
    let logger = SessionLogger(directory: directory)
    let missing: String? = nil
    let state = "paused"
    logger.log(
      .api, "response",
      [
        "latencyMs": 812,
        "seconds": 1.5,
        "ok": true,
        "requestID": LogValue(missing),
        "none": nil,
        "state": "state=\(state)",
        "infinite": .double(.infinity),
        "notANumber": .double(.nan),
        "negative": .double(-0.25),
        "describing": .describing(LogCategory.stream),
      ])
    await logger.flush()

    let fields = try data(of: try XCTUnwrap(try records(at: logger.currentLogURL).last))
    XCTAssertEqual(fields["latencyMs"] as? Int, 812)
    XCTAssertEqual(fields["seconds"] as? Double, 1.5)
    XCTAssertEqual(fields["ok"] as? Bool, true)
    XCTAssertTrue(fields["requestID"] is NSNull)
    XCTAssertTrue(fields["none"] is NSNull)
    XCTAssertEqual(fields["state"] as? String, "state=paused")
    // JSON has no infinity or NaN; they are logged as null instead of breaking the file.
    XCTAssertTrue(fields["infinite"] is NSNull)
    XCTAssertTrue(fields["notANumber"] is NSNull)
    XCTAssertEqual(fields["negative"] as? Double, -0.25)
    XCTAssertEqual(fields["describing"] as? String, "stream")
  }

  // MARK: - Frames

  func testLogFrameFields() async throws {
    let logger = SessionLogger(directory: directory)
    logger.logFrame(index: 7, ptsSeconds: 12.345678, isKeyframe: true, byteCount: 4096)
    logger.logFrame(index: 8, ptsSeconds: 0, isKeyframe: false, byteCount: 0)
    logger.logFrame(index: 9, ptsSeconds: .nan, isKeyframe: false, byteCount: 1)
    await logger.flush()

    let records = try records(at: logger.currentLogURL)
    let keyframe = records[1]
    XCTAssertEqual(keyframe["cat"] as? String, "frame")
    XCTAssertEqual(keyframe["event"] as? String, "frame")
    let fields = try data(of: keyframe)
    XCTAssertEqual(fields["index"] as? Int, 7)
    XCTAssertEqual(try XCTUnwrap(fields["pts"] as? Double), 12.345678, accuracy: 0.000_001)
    XCTAssertEqual(fields["key"] as? Bool, true)
    XCTAssertEqual(fields["bytes"] as? Int, 4096)

    let second = try data(of: records[2])
    XCTAssertEqual(second["key"] as? Bool, false)
    XCTAssertEqual(second["pts"] as? Double, 0)
    // An invalid presentation time is logged as null rather than as bad JSON.
    XCTAssertTrue(try data(of: records[3])["pts"] is NSNull)
  }

  // MARK: - Export

  func testExportProducesOneJSONDocument() async throws {
    let logger = SessionLogger(directory: directory)
    for index in 0..<2_000 {
      logger.logFrame(index: index, ptsSeconds: Double(index) / 24, isKeyframe: index % 48 == 0, byteCount: 9_000)
    }
    logger.log(.api, "response", ["latencyMs": 812, "model": "claude-opus-5-5"])

    // No explicit flush: export has to include what is still buffered.
    let exportURL = try await logger.exportJSON()
    defer { try? FileManager.default.removeItem(at: exportURL) }
    XCTAssertEqual(exportURL.pathExtension, "json")
    XCTAssertEqual(
      exportURL.deletingPathExtension().lastPathComponent,
      logger.currentLogURL.deletingPathExtension().lastPathComponent)

    let object = try JSONSerialization.jsonObject(with: Data(contentsOf: exportURL))
    let document = try XCTUnwrap(object as? [String: Any])
    let events = try XCTUnwrap(document["events"] as? [[String: Any]])
    let meta = try XCTUnwrap(document["meta"] as? [String: Any])

    XCTAssertEqual(events.count, 2_002)
    XCTAssertEqual(meta["eventCount"] as? Int, 2_002)
    XCTAssertEqual(meta["logFile"] as? String, logger.currentLogURL.lastPathComponent)
    XCTAssertNotNil(meta["exportedAt"] as? String)
    XCTAssertEqual(events.map { $0["seq"] as? Int }, Array(0..<2_002))
    XCTAssertEqual(events.first?["event"] as? String, "log_started")
    XCTAssertEqual(events.last?["event"] as? String, "response")

    // Exporting again later picks up what was logged in between.
    logger.log(.session, "state", ["state": "stopped"])
    let secondURL = try await logger.exportJSON()
    let second = try XCTUnwrap(
      try JSONSerialization.jsonObject(with: Data(contentsOf: secondURL)) as? [String: Any])
    XCTAssertEqual((second["events"] as? [[String: Any]])?.count, 2_003)
  }

  func testUnwritableDirectoryDegradesToNoOp() async throws {
    // A regular file where the log directory should be: the log file can't be created.
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let blocker = directory.appendingPathComponent("not-a-directory")
    try Data("x".utf8).write(to: blocker)

    let logger = SessionLogger(directory: blocker.appendingPathComponent("Logs"))
    logger.log(.error, "ignored")
    logger.logFrame(index: 0, ptsSeconds: 0, isKeyframe: true, byteCount: 1)
    await logger.flush()

    XCTAssertEqual(logger.eventCount, 3)
    do {
      _ = try await logger.exportJSON()
      XCTFail("Export should fail when there is no log file")
    } catch {
      XCTAssertTrue(error is SessionLoggerError)
    }
  }
}
