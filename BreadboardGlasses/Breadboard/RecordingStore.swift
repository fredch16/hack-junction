//
// RecordingStore.swift
//
// Where recordings of the glasses camera stream are kept. Recordings live in
// Documents/Recordings so they survive app restarts, can be shared off the phone, and
// can be replayed later as a mock camera feed through the Mock Device Kit.
//

import Foundation

/// A saved recording of the glasses camera stream.
struct RecordingFile: Identifiable, Sendable, Equatable {
  let url: URL
  let name: String
  let byteCount: Int64
  let createdAt: Date

  var id: URL { url }
}

enum RecordingStore {
  /// `Documents/Recordings`, created on demand.
  static var directory: URL {
    let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    let directory = documents.appendingPathComponent("Recordings", isDirectory: true)
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
  }

  /// A fresh `glasses-<yyyyMMdd-HHmmss>.mov` URL in `directory`. The container stays
  /// `.mov` because that is what the recorder's passthrough writer produces.
  static func newRecordingURL() -> URL {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyyMMdd-HHmmss"
    let stamp = formatter.string(from: Date())

    let directory = directory
    var url = directory.appendingPathComponent("glasses-\(stamp).mov")
    // Two recordings can start within the same second (a quick stop → start).
    var suffix = 2
    while FileManager.default.fileExists(atPath: url.path) {
      url = directory.appendingPathComponent("glasses-\(stamp)-\(suffix).mov")
      suffix += 1
    }
    return url
  }

  /// Saved recordings, newest first.
  static func list() -> [RecordingFile] {
    let keys: [URLResourceKey] = [.fileSizeKey, .creationDateKey]
    let urls =
      (try? FileManager.default.contentsOfDirectory(
        at: directory,
        includingPropertiesForKeys: keys,
        options: [.skipsHiddenFiles]
      )) ?? []

    return
      urls
      .filter { $0.pathExtension.lowercased() == "mov" }
      .map { url in
        let values = try? url.resourceValues(forKeys: Set(keys))
        return RecordingFile(
          url: url,
          name: url.lastPathComponent,
          byteCount: Int64(values?.fileSize ?? 0),
          createdAt: values?.creationDate ?? .distantPast
        )
      }
      .sorted { $0.createdAt > $1.createdAt }
  }

  static func delete(_ file: RecordingFile) {
    try? FileManager.default.removeItem(at: file.url)
  }
}
