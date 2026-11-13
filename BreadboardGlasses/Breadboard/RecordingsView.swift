//
// RecordingsView.swift
//
// Sheet listing the saved recordings of the glasses camera stream. Each row can be
// shared off the phone (AirDrop, Files, …) or deleted. The same files are what the
// debug Mock Device Kit menu offers under "Replay recording".
//

import SwiftUI

struct RecordingsView: View {
  @Environment(\.dismiss) private var dismiss
  @State private var recordings: [RecordingFile] = []

  init() {}

  var body: some View {
    NavigationStack {
      Group {
        if recordings.isEmpty {
          emptyState
        } else {
          List {
            ForEach(recordings) { recording in
              RecordingRow(recording: recording)
            }
            .onDelete(perform: delete)
          }
          .accessibilityIdentifier("recordings_list")
        }
      }
      .navigationTitle("Recordings")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("Done") { dismiss() }
            .accessibilityIdentifier("close_recordings_button")
        }
      }
    }
    .onAppear { recordings = RecordingStore.list() }
  }

  private var emptyState: some View {
    VStack(spacing: 12) {
      Image(systemName: "video.slash")
        .font(.system(size: 36))
        .foregroundStyle(.secondary)
      Text("No recordings yet")
        .font(.system(size: 20, weight: .semibold))
      Text("Record the glasses camera stream to save it here.")
        .font(.system(size: 15))
        .multilineTextAlignment(.center)
        .foregroundStyle(.secondary)
    }
    .padding(.horizontal, 24)
  }

  private func delete(at offsets: IndexSet) {
    for index in offsets {
      RecordingStore.delete(recordings[index])
    }
    recordings.remove(atOffsets: offsets)
  }
}

private struct RecordingRow: View {
  let recording: RecordingFile

  var body: some View {
    HStack(spacing: 12) {
      VStack(alignment: .leading, spacing: 4) {
        Text(recording.name)
          .font(.system(size: 15, weight: .medium))
          .lineLimit(1)
          .truncationMode(.middle)
        Text("\(recording.byteCount.formatted(.byteCount(style: .file))) · \(recording.createdAt.formatted(date: .abbreviated, time: .standard))")
          .font(.system(size: 12))
          .monospacedDigit()
          .foregroundStyle(.secondary)
      }

      Spacer(minLength: 0)

      ShareLink(item: recording.url) {
        Image(systemName: "square.and.arrow.up")
          .font(.system(size: 17, weight: .semibold))
          .frame(width: 44, height: 44)
      }
      // Keep the share tap from being swallowed by the row.
      .buttonStyle(.borderless)
      .accessibilityLabel("Share \(recording.name)")
    }
  }
}
