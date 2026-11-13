//
// SessionLogView.swift
//
// Sheet for getting session logs off the phone: export the current log as one .json file
// and hand it to the share sheet (AirDrop), or share and delete earlier logs.
//

import SwiftUI

struct SessionLogView: View {
  private let logger: SessionLogger

  @Environment(\.dismiss) private var dismiss

  @State private var eventCount: Int = 0
  @State private var currentSize: Int = 0
  @State private var earlierLogs: [URL] = []
  @State private var exportedURL: URL?
  @State private var isExporting: Bool = false
  @State private var showError: Bool = false
  @State private var errorMessage: String = ""

  init(logger: SessionLogger = .shared) {
    self.logger = logger
  }

  var body: some View {
    NavigationStack {
      List {
        Section {
          currentLogRow
          exportRow
          if let exportedURL {
            shareRow(for: exportedURL)
          }
        } header: {
          Text("Current session")
        } footer: {
          Text("Export writes the whole session as one .json file. Share it to AirDrop it off the phone.")
        }

        if !earlierLogs.isEmpty {
          Section("Earlier sessions") {
            ForEach(earlierLogs, id: \.self) { url in
              earlierLogRow(for: url)
            }
            .onDelete(perform: deleteLogs)
          }
        }
      }
      .navigationTitle("Session log")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .topBarLeading) {
          Button {
            Task { await refresh() }
          } label: {
            Image(systemName: "arrow.clockwise")
          }
          .accessibilityIdentifier("refresh_log_button")
        }
        ToolbarItem(placement: .confirmationAction) {
          Button("Done") { dismiss() }
            .accessibilityIdentifier("close_log_button")
        }
      }
    }
    .preferredColorScheme(.dark)
    .task { await refresh() }
    .alert("Couldn't export the log", isPresented: $showError) {
      Button("OK") {}
    } message: {
      Text(errorMessage)
    }
  }

  // MARK: - Rows

  private var currentLogRow: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(logger.currentLogURL.lastPathComponent)
        .font(.system(size: 14, weight: .medium))
        .monospaced()
        .lineLimit(1)
        .minimumScaleFactor(0.7)
      Text("\(eventCount) events · \(Self.formattedSize(currentSize))")
        .font(.system(size: 13))
        .foregroundStyle(.secondary)
        .monospacedDigit()
        .accessibilityIdentifier("log_summary")
    }
    .padding(.vertical, 2)
  }

  private var exportRow: some View {
    CustomButton(
      title: isExporting ? "Exporting…" : "Export JSON",
      style: .primary,
      isDisabled: isExporting
    ) {
      Task { await export() }
    }
    .accessibilityIdentifier("export_log_button")
    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
    .listRowBackground(Color.clear)
  }

  /// Offers the exported snapshot. Logging carries on after an export, so export again
  /// for a file that includes what happened since.
  private func shareRow(for url: URL) -> some View {
    ShareLink(item: url, preview: SharePreview(url.lastPathComponent)) {
      HStack(spacing: 8) {
        Image(systemName: "square.and.arrow.up")
          .font(.system(size: 15, weight: .semibold))
        Text("Share \(url.lastPathComponent)")
          .font(.system(size: 15, weight: .semibold))
          .lineLimit(1)
          .minimumScaleFactor(0.7)
      }
      .foregroundStyle(.white)
      .frame(maxWidth: .infinity)
      .frame(height: 56)
      .background(.ultraThinMaterial)
      .clipShape(Capsule())
    }
    .accessibilityIdentifier("share_log_link")
    .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 8, trailing: 16))
    .listRowBackground(Color.clear)
  }

  private func earlierLogRow(for url: URL) -> some View {
    HStack(spacing: 12) {
      VStack(alignment: .leading, spacing: 4) {
        Text(url.lastPathComponent)
          .font(.system(size: 13, weight: .medium))
          .monospaced()
          .lineLimit(1)
          .minimumScaleFactor(0.7)
        Text(Self.formattedSize(Self.fileSize(of: url)))
          .font(.system(size: 12))
          .foregroundStyle(.secondary)
      }
      Spacer(minLength: 0)
      ShareLink(item: url, preview: SharePreview(url.lastPathComponent)) {
        Image(systemName: "square.and.arrow.up")
          .font(.system(size: 16, weight: .semibold))
      }
      .buttonStyle(.borderless)
      .accessibilityIdentifier("share_earlier_log_link")
    }
  }

  // MARK: - Actions

  private func refresh() async {
    // Flush first so the size on screen includes everything counted as an event.
    await logger.flush()
    eventCount = logger.eventCount
    currentSize = Self.fileSize(of: logger.currentLogURL)
    let currentName = logger.currentLogURL.lastPathComponent
    earlierLogs = SessionLogger.logs(in: logger.directory).filter { $0.lastPathComponent != currentName }
  }

  private func export() async {
    guard !isExporting else { return }
    isExporting = true
    defer { isExporting = false }
    do {
      let url = try await logger.exportJSON()
      exportedURL = url
      await refresh()
    } catch {
      errorMessage = error.localizedDescription
      showError = true
    }
  }

  private func deleteLogs(at offsets: IndexSet) {
    for index in offsets {
      try? FileManager.default.removeItem(at: earlierLogs[index])
    }
    earlierLogs.remove(atOffsets: offsets)
  }

  // MARK: - Formatting

  private static func fileSize(of url: URL) -> Int {
    (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
  }

  private static func formattedSize(_ bytes: Int) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
  }
}
