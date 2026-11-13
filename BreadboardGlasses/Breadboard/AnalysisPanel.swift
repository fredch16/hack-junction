//
// AnalysisPanel.swift
//
// Shows Claude's reply on the phone: the short lines that also go to the glasses,
// the full answer behind a tap, and how long the request took. Sits above the
// camera screen's bottom bar and collapses to nothing until there is something to say.
//

import SwiftUI
import UIKit

struct AnalysisPanel: View {
  var viewModel: CameraViewModel
  @State private var showsDetail: Bool = false

  var body: some View {
    Group {
      switch viewModel.analysisPhase {
      case .idle:
        EmptyView()
      case .sending:
        card { sending }
      case .failed:
        card { failure }
      case .done:
        if let analysis = viewModel.analysis {
          card { reply(analysis) }
        }
      }
    }
    .onChange(of: viewModel.analysis) {
      // A new reply starts collapsed so the preview stays visible.
      showsDetail = false
    }
  }

  private func card(@ViewBuilder content: () -> some View) -> some View {
    content()
      .padding(14)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(.ultraThinMaterial)
      .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("analysis_panel")
  }

  private var sending: some View {
    HStack(spacing: 12) {
      thumbnail
      ProgressView().tint(.white)
      Text("Asking Claude…")
        .font(.system(size: 15, weight: .semibold))
        .foregroundStyle(.white)
      Spacer(minLength: 0)
    }
  }

  private var failure: some View {
    HStack(alignment: .top, spacing: 12) {
      Image(systemName: "exclamationmark.triangle.fill")
        .foregroundStyle(Color.recordAccent)
      Text(viewModel.analysisErrorMessage ?? "The analysis failed.")
        .font(.system(size: 14))
        .foregroundStyle(.white)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier("analysis_error")
      Spacer(minLength: 0)
    }
  }

  private func reply(_ analysis: BreadboardAnalysis) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(alignment: .top, spacing: 12) {
        thumbnail
        // The same lines the glasses show.
        VStack(alignment: .leading, spacing: 2) {
          ForEach(Array(analysis.glassesLines.enumerated()), id: \.offset) { _, line in
            Text(line)
              .font(.system(size: 17, weight: .semibold))
              .foregroundStyle(.white)
          }
        }
        .accessibilityIdentifier("analysis_summary")
        Spacer(minLength: 0)
        Image(systemName: showsDetail ? "chevron.down" : "chevron.up")
          .font(.system(size: 13, weight: .semibold))
          .foregroundStyle(Color.white.opacity(0.7))
      }

      if showsDetail {
        ScrollView {
          Text(analysis.detail)
            .font(.system(size: 14))
            .foregroundStyle(Color.white.opacity(0.9))
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
        }
        .frame(maxHeight: 240)
        .accessibilityIdentifier("analysis_detail")
      }

      Text(footer(for: analysis))
        .font(.system(size: 11, weight: .medium))
        .monospaced()
        .foregroundStyle(Color.white.opacity(0.6))
    }
    .contentShape(Rectangle())
    .onTapGesture {
      withAnimation(.easeInOut(duration: 0.2)) { showsDetail.toggle() }
    }
  }

  @ViewBuilder
  private var thumbnail: some View {
    if let frame = viewModel.analyzedFrame {
      Image(uiImage: frame)
        .resizable()
        .aspectRatio(contentMode: .fill)
        .frame(width: 40, height: 56)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
  }

  private func footer(for analysis: BreadboardAnalysis) -> String {
    let seconds = String(format: "%.1f s", Double(analysis.latencyMs) / 1000)
    let trigger = viewModel.lastTrigger.map { " · \($0.rawValue)" } ?? ""
    return "\(analysis.model) · \(seconds)\(trigger)"
  }
}
