//
// SessionLogger.swift
//
// Append-only session log: every device/session/stream state change, error, permission
// result, frame timestamp and API latency lands here as one JSON record per line, and
// `exportJSON()` turns the current file into a single .json document for AirDrop.
//

import Foundation
import os

#if canImport(UIKit)
import UIKit
#endif

// MARK: - LogCategory

enum LogCategory: String, Sendable {
  case app, registration, device, session, stream, frame, permission, inputs, display, capture, api, recording, error
}

// MARK: - LogValue

/// A JSON scalar for a record's `data` object. Literals convert implicitly, so call sites
/// read `["state": "streaming", "latencyMs": 812, "ok": true]`.
enum LogValue: Sendable, Equatable, Encodable,
  ExpressibleByStringInterpolation, ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral,
  ExpressibleByBooleanLiteral, ExpressibleByNilLiteral
{
  case string(String)
  case int(Int)
  case double(Double)
  case bool(Bool)
  case null

  init(stringLiteral value: String) { self = .string(value) }
  init(integerLiteral value: Int) { self = .int(value) }
  init(floatLiteral value: Double) { self = .double(value) }
  init(booleanLiteral value: Bool) { self = .bool(value) }
  init(nilLiteral: ()) { self = .null }

  init(_ value: String?) { self = value.map(LogValue.string) ?? .null }
  init(_ value: Int?) { self = value.map(LogValue.int) ?? .null }
  init(_ value: Double?) { self = value.map(LogValue.double) ?? .null }
  init(_ value: Bool?) { self = value.map(LogValue.bool) ?? .null }

  /// The value's `String(describing:)` — for SDK enums such as `StreamState` that have no
  /// `description` of their own.
  static func describing(_ value: Any) -> LogValue {
    .string(String(describing: value))
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .string(let value): try container.encode(value)
    case .int(let value): try container.encode(value)
    case .double(let value): try container.encode(value)
    case .bool(let value): try container.encode(value)
    case .null: try container.encodeNil()
    }
  }

  fileprivate func appendJSON(to json: inout String) {
    switch self {
    case .string(let value): JSONText.appendString(value, to: &json)
    case .int(let value): json += String(value)
    // Swift's shortest round-trip description is a valid JSON number for finite values.
    case .double(let value): json += value.isFinite ? "\(value)" : "null"
    case .bool(let value): json += value ? "true" : "false"
    case .null: json += "null"
    }
  }
}

// MARK: - SessionLoggerError

enum SessionLoggerError: LocalizedError {
  case logFileUnavailable

  var errorDescription: String? {
    switch self {
    case .logFileUnavailable: return "The session log file couldn't be opened, so there is nothing to export."
    }
  }
}

// MARK: - SessionLogger

/// Writes one NDJSON file per app launch (`session-<yyyyMMdd-HHmmss>.jsonl`). `log` and
/// `logFrame` are callable from any thread and only append to an in-memory buffer under an
/// `OSAllocatedUnfairLock`; a serial queue owns the file handle and does every disk write.
final class SessionLogger: Sendable {
  static let shared = SessionLogger(directory: SessionLogger.logsDirectory)

  /// `Documents/Logs` — visible in the Files app when file sharing is enabled.
  static var logsDirectory: URL {
    FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("Logs", isDirectory: true)
  }

  /// Every `.jsonl` log in `Documents/Logs`, newest first.
  static func existingLogs() -> [URL] {
    logs(in: logsDirectory)
  }

  /// Every `.jsonl` log in `directory`, newest first.
  static func logs(in directory: URL) -> [URL] {
    let keys: [URLResourceKey] = [.creationDateKey]
    let urls =
      (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)) ?? []
    var dated: [(url: URL, created: Date)] = []
    for url in urls where url.pathExtension == "jsonl" {
      let created = (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate
      dated.append((url, created ?? .distantPast))
    }
    dated.sort { lhs, rhs in
      if lhs.created == rhs.created {
        return lhs.url.lastPathComponent > rhs.url.lastPathComponent
      }
      return lhs.created > rhs.created
    }
    return dated.map(\.url)
  }

  let directory: URL
  let currentLogURL: URL
  /// What the `log_started` record carries; `exportJSON()` repeats it under `meta`.
  let meta: [String: LogValue]

  /// Number of records logged so far, including any still buffered.
  var eventCount: Int {
    state.withLock { $0.nextSeq }
  }

  private struct State {
    var nextSeq: Int = 0
    var buffer = Data()
    var timedFlushScheduled = false
    var sizeFlushScheduled = false
  }

  // Touched only on `ioQueue` (and in init/deinit), so the lock is never contended; it is
  // here to hold the non-Sendable handle and observer tokens.
  private struct IOState {
    var handle: FileHandle?
    var observers: [NSObjectProtocol] = []
  }

  private enum FlushRequest {
    case none, delayed, immediate
  }

  private static let flushThreshold = 32 * 1024
  private static let flushInterval: TimeInterval = 1.0
  private static let logger = Logger(subsystem: "com.fredcharbonnier.BreadboardGlasses", category: "SessionLog")

  private let state = OSAllocatedUnfairLock(initialState: State())
  private let io: OSAllocatedUnfairLock<IOState>
  private let ioQueue = DispatchQueue(label: "com.fredcharbonnier.BreadboardGlasses.SessionLogger", qos: .utility)
  private let startNanos: UInt64
  private let baseName: String

  // MARK: - Init

  /// Creates `directory` if needed and opens `<sessionName>.jsonl` there (default
  /// `session-<yyyyMMdd-HHmmss>`). If the file can't be opened the logger still accepts
  /// events but drops them.
  init(directory: URL, sessionName: String? = nil) {
    self.directory = directory
    self.startNanos = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)

    let fileManager = FileManager.default
    let requestedName = sessionName ?? "session-\(JSONText.localFileStamp())"
    var name = requestedName
    var suffix = 2
    while fileManager.fileExists(atPath: directory.appendingPathComponent("\(name).jsonl").path) {
      name = "\(requestedName)-\(suffix)"
      suffix += 1
    }
    self.baseName = name
    let url = directory.appendingPathComponent("\(name).jsonl")
    self.currentLogURL = url

    var handle: FileHandle?
    do {
      try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
      guard fileManager.createFile(atPath: url.path, contents: nil) else {
        throw CocoaError(.fileWriteUnknown)
      }
      handle = try FileHandle(forWritingTo: url)
    } catch {
      Self.logger.error("Session log disabled, couldn't open \(url.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
    }
    self.io = OSAllocatedUnfairLock(uncheckedState: IOState(handle: handle))

    var meta = Self.environmentMeta()
    meta["logFile"] = .string(url.lastPathComponent)
    self.meta = meta

    log(.app, "log_started", meta)
    observeAppLifecycle()
  }

  deinit {
    let observers = io.withLockUnchecked { $0.observers }
    observers.forEach(NotificationCenter.default.removeObserver)
    // Not `ioQueue.sync`: the last reference can be dropped by a closure running on that
    // queue, and nothing else can be draining once deinit has started.
    drain()
    io.withLockUnchecked { try? $0.handle?.close() }
  }

  // MARK: - Logging

  /// Appends one record. Never throws and never touches the disk on the calling thread.
  func log(_ category: LogCategory, _ event: String, _ fields: [String: LogValue] = [:]) {
    var tail = String()
    tail.reserveCapacity(192)
    appendHeader(category: category, to: &tail)
    JSONText.appendString(event, to: &tail)
    tail += ",\"data\":{"
    var isFirst = true
    // Sorted so the same event always serializes the same way.
    for (key, value) in fields.sorted(by: { $0.key < $1.key }) {
      if !isFirst { tail += "," }
      isFirst = false
      JSONText.appendString(key, to: &tail)
      tail += ":"
      value.appendJSON(to: &tail)
    }
    tail += "}}\n"
    append(tail)
  }

  /// Appends one frame record. Hot path — called for every video frame on the SDK's frame
  /// thread, so it avoids the dictionary and sort that `log` needs.
  func logFrame(index: Int, ptsSeconds: Double, isKeyframe: Bool, byteCount: Int) {
    var tail = String()
    tail.reserveCapacity(144)
    appendHeader(category: .frame, to: &tail)
    tail += "\"frame\",\"data\":{\"bytes\":"
    tail += String(byteCount)
    tail += ",\"index\":"
    tail += String(index)
    tail += isKeyframe ? ",\"key\":true,\"pts\":" : ",\"key\":false,\"pts\":"
    JSONText.appendFixed(ptsSeconds, decimals: 6, to: &tail)
    tail += "}}\n"
    append(tail)
  }

  /// Returns once everything logged before the call is on disk.
  func flush() async {
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      ioQueue.async {
        self.drain()
        continuation.resume()
      }
    }
  }

  // MARK: - Export

  /// Flushes, then writes `{"meta":{…},"events":[…]}` — one valid JSON document holding
  /// every record of the current file — to the temporary directory and returns its URL.
  func exportJSON() async throws -> URL {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
      ioQueue.async {
        do {
          continuation.resume(returning: try self.exportOnQueue())
        } catch {
          continuation.resume(throwing: error)
        }
      }
    }
  }

  private func exportOnQueue() throws -> URL {
    drain()
    guard io.withLockUnchecked({ $0.handle != nil }) else {
      throw SessionLoggerError.logFileUnavailable
    }

    // Runs on the same queue as every write, so the file can't grow between the two passes.
    var recordCount = 0
    try Self.forEachRecord(in: currentLogURL) { _ in recordCount += 1 }

    var exportMeta = meta
    exportMeta["eventCount"] = .int(recordCount)
    var exportedAt = String()
    JSONText.appendISOTimestamp(to: &exportedAt)
    exportMeta["exportedAt"] = .string(exportedAt)

    var head = "{\"meta\":{"
    var isFirstKey = true
    for (key, value) in exportMeta.sorted(by: { $0.key < $1.key }) {
      if !isFirstKey { head += "," }
      isFirstKey = false
      JSONText.appendString(key, to: &head)
      head += ":"
      value.appendJSON(to: &head)
    }
    head += "},\"events\":[\n"

    let outputURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(baseName).json")
    try? FileManager.default.removeItem(at: outputURL)
    guard FileManager.default.createFile(atPath: outputURL.path, contents: nil) else {
      throw CocoaError(.fileWriteUnknown)
    }
    let output = try FileHandle(forWritingTo: outputURL)
    defer { try? output.close() }

    // Records are copied through as bytes — the log is never parsed or held in memory whole.
    var pending = Data(head.utf8)
    var isFirstRecord = true
    try Self.forEachRecord(in: currentLogURL) { record in
      if !isFirstRecord { pending.append(contentsOf: [0x2C, 0x0A]) }
      isFirstRecord = false
      pending.append(record)
      if pending.count >= 64 * 1024 {
        try output.write(contentsOf: pending)
        pending.removeAll(keepingCapacity: true)
      }
    }
    pending.append(contentsOf: "\n]}\n".utf8)
    try output.write(contentsOf: pending)
    return outputURL
  }

  /// Calls `body` with each complete record line of an NDJSON file, reading it in chunks.
  /// A torn final line (a crash mid-write) is skipped rather than exported as bad JSON.
  private static func forEachRecord(in url: URL, _ body: (Data) throws -> Void) throws {
    let reader = try FileHandle(forReadingFrom: url)
    defer { try? reader.close() }

    func isRecord(_ line: Data) -> Bool {
      line.first == 0x7B && line.last == 0x7D
    }

    var carry = Data()
    while let chunk = try reader.read(upToCount: 64 * 1024), !chunk.isEmpty {
      carry.append(chunk)
      var lineStart = carry.startIndex
      while let newline = carry[lineStart...].firstIndex(of: 0x0A) {
        let line = carry[lineStart..<newline]
        if isRecord(line) { try body(line) }
        lineStart = carry.index(after: newline)
      }
      carry = Data(carry[lineStart...])
    }
    if isRecord(carry) { try body(carry) }
  }

  // MARK: - Buffering

  /// Writes the part every record shares, up to and including the `"event":` key.
  private func appendHeader(category: LogCategory, to tail: inout String) {
    tail += "\"ts\":\""
    JSONText.appendISOTimestamp(to: &tail)
    tail += "\",\"t\":"
    let elapsedNanos = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) &- startNanos
    JSONText.appendFixed(Double(elapsedNanos) / 1_000_000_000, decimals: 3, to: &tail)
    tail += ",\"cat\":\""
    tail += category.rawValue
    tail += "\",\"event\":"
  }

  /// Assigns the sequence number and appends under one lock hold, so the order of records
  /// in the file is the order of `seq` no matter which threads are logging.
  private func append(_ tail: String) {
    let request = state.withLock { state -> FlushRequest in
      let seq = state.nextSeq
      state.nextSeq += 1
      state.buffer.append(contentsOf: "{\"seq\":\(seq),".utf8)
      state.buffer.append(contentsOf: tail.utf8)
      if state.buffer.count >= Self.flushThreshold, !state.sizeFlushScheduled {
        state.sizeFlushScheduled = true
        return .immediate
      }
      if !state.timedFlushScheduled {
        state.timedFlushScheduled = true
        return .delayed
      }
      return .none
    }

    switch request {
    case .none:
      break
    case .immediate:
      ioQueue.async { [weak self] in self?.drain() }
    case .delayed:
      ioQueue.asyncAfter(deadline: .now() + Self.flushInterval) { [weak self] in self?.drain() }
    }
  }

  /// Moves the buffer to disk. Called on `ioQueue` (and once from deinit); the buffer is
  /// taken inside the I/O lock so chunks can never reach the file out of order.
  private func drain() {
    io.withLockUnchecked { io in
      let chunk = state.withLock { state -> Data in
        let chunk = state.buffer
        state.buffer = Data()
        state.timedFlushScheduled = false
        state.sizeFlushScheduled = false
        return chunk
      }
      // No handle means the file never opened: accept the events and drop them.
      guard !chunk.isEmpty, let handle = io.handle else { return }
      do {
        try handle.write(contentsOf: chunk)
      } catch {
        Self.logger.error("Session log write failed: \(error.localizedDescription, privacy: .public)")
      }
    }
  }

  // MARK: - App lifecycle

  /// Flushes when the app leaves the foreground, so a log pulled off the phone right after
  /// a run is complete even if iOS suspends the app before the next timed flush.
  private func observeAppLifecycle() {
    #if canImport(UIKit)
    let events: [(Notification.Name, String)] = [
      (UIApplication.willResignActiveNotification, "will_resign_active"),
      (UIApplication.didEnterBackgroundNotification, "did_enter_background"),
    ]
    let observers = events.map { name, event in
      NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
        self?.log(.app, event)
        self?.flushBeforeSuspension()
      }
    }
    io.withLockUnchecked { $0.observers = observers }
    #endif
  }

  #if canImport(UIKit)
  private func flushBeforeSuspension() {
    // Holds a background assertion for the duration of the write without blocking the
    // main thread, which is where these notifications are posted.
    ProcessInfo.processInfo.performExpiringActivity(withReason: "Flush session log") { [weak self] expired in
      guard !expired, let self else { return }
      self.ioQueue.sync { self.drain() }
    }
  }
  #endif

  // MARK: - Meta

  private static func environmentMeta() -> [String: LogValue] {
    let info = Bundle.main.infoDictionary ?? [:]
    let osVersion = ProcessInfo.processInfo.operatingSystemVersion
    let simulatorModel = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"]

    var systemInfo = utsname()
    uname(&systemInfo)
    let machine = withUnsafeBytes(of: &systemInfo.machine) { bytes in
      String(decoding: bytes.prefix(while: { $0 != 0 }), as: UTF8.self)
    }

    #if os(iOS)
    let osName = "iOS"
    #else
    let osName = "macOS"
    #endif

    return [
      "appVersion": LogValue(info["CFBundleShortVersionString"] as? String),
      "appBuild": LogValue(info["CFBundleVersion"] as? String),
      "bundleId": LogValue(Bundle.main.bundleIdentifier),
      "os": .string(osName),
      "osVersion": .string("\(osVersion.majorVersion).\(osVersion.minorVersion).\(osVersion.patchVersion)"),
      "deviceModel": .string(simulatorModel ?? machine),
      "simulator": .bool(simulatorModel != nil),
      "timeZone": .string(TimeZone.current.identifier),
      "utcOffsetSeconds": .int(TimeZone.current.secondsFromGMT()),
    ]
  }
}

// MARK: - JSON text helpers

/// Hand-built JSON fragments. Faster than `JSONEncoder` on the per-frame path, and the
/// output order is under our control.
private enum JSONText {
  /// Appends `value` as a quoted JSON string, escaping quotes, backslashes and control
  /// characters.
  static func appendString(_ value: String, to json: inout String) {
    json.append("\"")
    if !value.utf8.contains(where: { $0 < 0x20 || $0 == 0x22 || $0 == 0x5C }) {
      json += value
    } else {
      for scalar in value.unicodeScalars {
        switch scalar {
        case "\"": json += "\\\""
        case "\\": json += "\\\\"
        case "\n": json += "\\n"
        case "\r": json += "\\r"
        case "\t": json += "\\t"
        default:
          if scalar.value < 0x20 {
            json += scalar.value < 0x10 ? "\\u000" : "\\u00"
            json += String(scalar.value, radix: 16)
          } else {
            json.unicodeScalars.append(scalar)
          }
        }
      }
    }
    json.append("\"")
  }

  /// Appends a number with a fixed count of decimals (`4.812`); non-finite values become
  /// `null`, which is the only thing JSON has for them.
  static func appendFixed(_ value: Double, decimals: Int, to json: inout String) {
    guard value.isFinite else {
      json += "null"
      return
    }
    var scale = 1.0
    var integerScale: UInt64 = 1
    for _ in 0..<decimals {
      scale *= 10
      integerScale *= 10
    }
    let scaled = (abs(value) * scale).rounded()
    guard scaled < 9.0e15 else {
      json += "\(value)"
      return
    }
    let units = UInt64(scaled)
    if value < 0, units > 0 { json += "-" }
    json += String(units / integerScale)
    if decimals > 0 {
      json += "."
      appendPadded(Int(units % integerScale), width: decimals, to: &json)
    }
  }

  /// Appends the wall clock as ISO-8601 UTC with milliseconds: `2026-11-13T20:41:07.123Z`.
  static func appendISOTimestamp(to json: inout String) {
    var now = timespec()
    clock_gettime(CLOCK_REALTIME, &now)
    var seconds = now.tv_sec
    var parts = tm()
    gmtime_r(&seconds, &parts)
    appendPadded(Int(parts.tm_year) + 1900, width: 4, to: &json)
    json += "-"
    appendPadded(Int(parts.tm_mon) + 1, width: 2, to: &json)
    json += "-"
    appendPadded(Int(parts.tm_mday), width: 2, to: &json)
    json += "T"
    appendPadded(Int(parts.tm_hour), width: 2, to: &json)
    json += ":"
    appendPadded(Int(parts.tm_min), width: 2, to: &json)
    json += ":"
    appendPadded(Int(parts.tm_sec), width: 2, to: &json)
    json += "."
    appendPadded(Int(now.tv_nsec) / 1_000_000, width: 3, to: &json)
    json += "Z"
  }

  /// `yyyyMMdd-HHmmss` in local time, for file names the user reads on the phone.
  static func localFileStamp() -> String {
    var now = time(nil)
    var parts = tm()
    localtime_r(&now, &parts)
    var stamp = String()
    appendPadded(Int(parts.tm_year) + 1900, width: 4, to: &stamp)
    appendPadded(Int(parts.tm_mon) + 1, width: 2, to: &stamp)
    appendPadded(Int(parts.tm_mday), width: 2, to: &stamp)
    stamp += "-"
    appendPadded(Int(parts.tm_hour), width: 2, to: &stamp)
    appendPadded(Int(parts.tm_min), width: 2, to: &stamp)
    appendPadded(Int(parts.tm_sec), width: 2, to: &stamp)
    return stamp
  }

  private static func appendPadded(_ value: Int, width: Int, to json: inout String) {
    let digits = String(value)
    for _ in 0..<max(0, width - digits.count) { json.append("0") }
    json += digits
  }
}
