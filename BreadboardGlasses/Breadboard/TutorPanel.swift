//
// TutorPanel.swift
//
// The tutor on the phone: the current step and its full instruction, the latest
// verdict, and Back / Check / Next controls that mirror the glasses gestures. Sits
// above the camera screen's bottom bar while a session is running.
//

import SwiftUI
import UIKit

struct TutorPanel: View {
  var viewModel: CameraViewModel
  @Bindable var tutor: TutorEngine

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      header
      if let step = tutor.currentStep {
        Text(step.detail)
          .font(.system(size: 14))
          .foregroundStyle(Color.white.opacity(0.85))
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("tutor_step_detail")
      } else {
        Text("\(tutor.circuit.finishTitle). \(tutor.circuit.finishInstruction).")
          .font(.system(size: 14))
          .foregroundStyle(Color.white.opacity(0.85))
      }
      status
      controls
    }
    .padding(14)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(.ultraThinMaterial)
    .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("tutor_panel")
  }

  private var header: some View {
    HStack(spacing: 8) {
      Text(tutor.isFinished ? "Done" : "Step \(tutor.stepIndex + 1)/\(tutor.stepCount)")
        .font(.system(size: 13, weight: .semibold))
        .monospacedDigit()
        .foregroundStyle(Color.white.opacity(0.7))
      Text(tutor.currentStep?.title ?? tutor.circuit.name)
        .font(.system(size: 17, weight: .semibold))
        .foregroundStyle(.white)
        .accessibilityIdentifier("tutor_step_title")
      Spacer(minLength: 0)
      Toggle("Auto", isOn: $tutor.autoCheck)
        .toggleStyle(.button)
        .font(.system(size: 12, weight: .semibold))
        .tint(.white)
        .accessibilityIdentifier("auto_check_toggle")
    }
  }

  @ViewBuilder
  private var status: some View {
    if let verdict = tutor.verdict {
      HStack(alignment: .top, spacing: 10) {
        if let frame = tutor.verdictFrame {
          Image(uiImage: frame)
            .resizable()
            .aspectRatio(contentMode: .fill)
            .frame(width: 40, height: 56)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        Image(systemName: Self.symbol(for: verdict.status))
          .foregroundStyle(Self.color(for: verdict.status))
        VStack(alignment: .leading, spacing: 2) {
          Text(verdict.message)
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(.white)
            .accessibilityIdentifier("tutor_verdict")
          if !verdict.fix.isEmpty {
            Text(verdict.fix)
              .font(.system(size: 14))
              .foregroundStyle(Color.white.opacity(0.85))
          }
          if let reply = tutor.lastReply {
            Text("\(reply.model) · \(String(format: "%.1f s", Double(reply.latencyMs) / 1000))")
              .font(.system(size: 11, weight: .medium))
              .monospaced()
              .foregroundStyle(Color.white.opacity(0.55))
          }
        }
        Spacer(minLength: 0)
        if tutor.isChecking {
          ProgressView().tint(.white)
        }
      }
    } else if tutor.isChecking {
      HStack(spacing: 10) {
        ProgressView().tint(.white)
        Text("Checking with \(tutor.modelName)…")
          .font(.system(size: 14, weight: .semibold))
          .foregroundStyle(.white)
      }
    }
    if let error = tutor.errorMessage {
      HStack(alignment: .top, spacing: 8) {
        Image(systemName: "exclamationmark.triangle.fill")
          .foregroundStyle(Color.recordAccent)
        Text(error)
          .font(.system(size: 13))
          .foregroundStyle(.white)
          .fixedSize(horizontal: false, vertical: true)
          .accessibilityIdentifier("tutor_error")
      }
    }
  }

  private var controls: some View {
    HStack(spacing: 10) {
      pill("Back", icon: "chevron.left", id: "tutor_back_button", disabled: tutor.stepIndex == 0) {
        tutor.previous()
      }
      pill("Check", icon: "sparkles", id: "check_step_button", disabled: !viewModel.canCheck) {
        viewModel.checkStep(trigger: .phoneButton)
      }
      pill(tutor.isFinished ? "Restart" : "Next", icon: "chevron.right", id: "tutor_next_button", disabled: false) {
        if tutor.isFinished {
          tutor.restart()
        } else {
          tutor.next()
        }
      }
    }
  }

  private func pill(_ title: String, icon: String, id: String, disabled: Bool, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      HStack(spacing: 6) {
        Image(systemName: icon)
          .font(.system(size: 13, weight: .semibold))
        Text(title)
          .font(.system(size: 14, weight: .semibold))
      }
      .foregroundStyle(.white)
      .frame(maxWidth: .infinity)
      .frame(height: 40)
      .background(Color.white.opacity(0.12))
      .clipShape(Capsule())
    }
    .accessibilityIdentifier(id)
    .disabled(disabled)
    .opacity(disabled ? 0.4 : 1)
  }

  private static func symbol(for status: StepVerdict.Status) -> String {
    switch status {
    case .done: return "checkmark.circle.fill"
    case .problem: return "exclamationmark.triangle.fill"
    case .inProgress: return "hourglass"
    case .notVisible: return "eye.slash"
    }
  }

  private static func color(for status: StepVerdict.Status) -> Color {
    switch status {
    case .done: return .green
    case .problem: return Color.recordAccent
    case .inProgress: return .yellow
    case .notVisible: return .gray
    }
  }
}
